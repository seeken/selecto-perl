use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use Scalar::Util qw(blessed);
use lib 't/lib';
use TestDatabases ();
use Selecto;
use Selecto::DataRules ();
use Selecto::Write ();
use Selecto::Write::Operation ();

# An upsert follows the data rules that name insert, update or upsert, and
# those that name no operation. A rule that names only delete does not apply.
my $true = JSON::PP::true;

sub contract {
    my (%bindings) = @_;
    return {schema => 'selecto.data_rules.v1',
        definitions => {
            nonblank => {version => 1, test => {op => 'text.nonblank'}},
            short    => {version => 1, test => {op => 'text.length', unit => 'unicode_scalar', max => 5}},
            some     => {version => 1, test => {op => 'collection.count', min => 1}}},
        normalizers => {trim => {version => 1, steps => [{op => 'text.trim', profile => 'ascii_v1'}]}},
        bindings => \%bindings};
}
sub binding {
    my ($stage, $operations, %more) = @_;
    my $rule = delete($more{rule}) // 'nonblank';
    return {subject => {scope => $stage, path => [delete($more{path}) // 'name'],
            ($stage eq 'action_input' ? (action => 'save') : ())},
        ($operations ? (operations => $operations) : ()), rule => {id => $rule, version => 1}, %more};
}

# The evaluator answers alike with the compiled kernel and without it: a
# replaced normalizer step makes it take the Perl path.
my $steps = \&Selecto::DataRules::_normalize;
sub in_perl {
    my ($code) = @_;
    no warnings 'redefine';
    local *Selecto::DataRules::_normalize = sub { $steps->(@_) };
    return $code->();
}

subtest 'the evaluator selects the rules of an upsert' => sub {
    my %applies = (
        insert => [ ['insert'], 1 ], update => [ ['update'], 1 ], upsert => [ ['upsert'], 1 ],
        both => [ [qw(insert update)], 1 ], all => [ [qw(insert update upsert delete)], 1 ],
        some => [ [qw(delete update)], 1 ], empty => [ [], 1 ], none => [ undef, 1 ],
        delete => [ ['delete'], 0 ] );
    for my $stage (qw(input candidate transaction evidence)) {
        my $rules = Selecto::DataRules->parse(contract(
            map { ($_ => binding($stage, $applies{$_}[0])) } keys %applies));
        my @expected = sort grep { $applies{$_}[1] } keys %applies;
        my %request = (stage => $stage, operation => 'upsert', subject => {name => 'a'}, authoritative_stage => $stage);
        my $ids = sub { [map { $_->{binding_id} } @{$rules->evaluate(%request)->{outcomes}}] };
        is_deeply($ids->(), \@expected, "$stage: each applicable rule runs once, in order");
        is_deeply(in_perl($ids), \@expected, "$stage: the same without the compiled kernel");
        is(scalar @{$rules->applicable_paths($stage, 'upsert')}, scalar(@expected), "$stage: so do the dependency lists");
        is(scalar @{$rules->consumed_paths($stage, 'upsert')}, scalar(@expected), "$stage: and the consumed paths");
        delete $request{authoritative_stage};
        if ($stage eq 'transaction' || $stage eq 'evidence') {
            my $pending = sub { [map { $_->{binding_id} } @{$rules->evaluate(%request)->{obligations}}] };
            is_deeply($pending->(), \@expected, "$stage: and the obligations");
            is_deeply(in_perl($pending), \@expected, "$stage: also without the compiled kernel");
        }
        for my $operation (qw(insert update delete)) {
            my @named = sort grep { my $on = $applies{$_}[0]; !$on || !@$on || grep { $_ eq $operation } @$on } keys %applies;
            my $only = sub { [map { $_->{binding_id} } @{$rules->evaluate(%request, operation => $operation,
                authoritative_stage => $stage)->{outcomes}}] };
            is_deeply($only->(), \@named, "$stage: $operation keeps to the rules that name it");
            is_deeply(in_perl($only), \@named, "$stage: $operation the same without the compiled kernel");
        }
        my $unnamed = sub { [map { $_->{binding_id} } @{$rules->evaluate(stage => $stage, subject => {name => 'a'},
            authoritative_stage => $stage)->{outcomes}}] };
        is_deeply($unnamed->(), [qw(empty none)], "$stage: without an operation only unfiltered rules run");
        is_deeply(in_perl($unnamed), [qw(empty none)], "$stage: also without the compiled kernel");
    }
    my $action = Selecto::DataRules->parse(contract(
        map { ($_ => binding('action_input', $applies{$_}[0])) } keys %applies));
    my $ids = sub { [map { $_->{binding_id} } @{$action->evaluate(stage => 'action_input', action => 'save',
        operation => 'upsert', subject => {name => 'a'})->{outcomes}}] };
    is_deeply($ids->(), [qw(all empty none upsert)], 'an action input rule keeps to the operation it names');
    is_deeply(in_perl($ids), [qw(all empty none upsert)], 'also without the compiled kernel');
};

subtest 'conditions and normalizers of such a rule apply' => sub {
    for my $operation (qw(insert update)) {
        my $rules = Selecto::DataRules->parse(contract(
            trimmed => binding('candidate', [$operation], normalizer => {id => 'trim', version => 1}),
            guarded => binding('candidate', [$operation], rule => 'short',
                condition => {op => 'path.test', path => ['kind'], test => {op => 'value.eq', value => 'x'}})));
        for my $case ([{name => ' ab ', kind => 'x'}, 'passed', 'ab'], [{name => '  ', kind => 'x'}, 'failed', ''],
            [{name => ' abcdefgh ', kind => 'x'}, 'failed', 'abcdefgh'], [{name => 'abcdefgh', kind => 'y'}, 'passed', 'abcdefgh'])
        {
            my ($subject, $disposition, $name) = @$case;
            my $run = sub { $rules->evaluate(stage => 'candidate', operation => 'upsert', subject => $subject) };
            my $seen = $run->();
            is($seen->{disposition}, $disposition, "$operation rule on '$subject->{name}' of kind $subject->{kind}: $disposition");
            is($seen->{values}{name}, $name, 'its normalizer ran');
            is_deeply(in_perl($run), $seen, 'the same answer without the compiled kernel');
        }
    }
};

# Orders belong to a tenant. A list and its entries are shared by all tenants: an
# engine with a tenant does not take an upsert for the child of a graph.
my %table = (order => 'selecto_upr_orders', list => 'selecto_upr_lists', entry => 'selecto_upr_entries');
sub entry_table {
    my (%more) = @_;
    my $rules = delete $more{rules};
    my $uks   = delete $more{unique_keys};
    return {
        source_table => $table{entry},
        primary_key  => 'id',
        rows         => 'shared',
        field_order  => [qw(id name list_id note)],
        columns      => {
            id      => { type => 'integer', write => ['insert'] },
            name    => { type => 'string',  write => [ 'insert', 'update' ] },
            list_id => { type => 'integer' },
            note    => { type => 'string',  write => [ 'insert', 'update' ] },
        },
        ( $rules ? ( rules => $rules ) : () ),
        ( $uks   ? ( unique_keys => $uks ) : () ),
    };
}

sub document {
    my ($kind, %more) = @_;
    my @fields = ('id', ($kind eq 'order' ? 'org_id' : ()), 'name', ($kind eq 'entry' ? 'list_id' : ()), ($kind eq 'list' ? () : 'note'));
    my $child  = delete $more{child};
    my $rules  = delete $more{rules};
    my @target = $kind eq 'order' ? qw(org_id id) : ('id');
    my %cols;
    for my $f (@fields) {
        my %col = ( type => ( $f =~ /id\z/ ? 'integer' : 'string' ) );
        if ( $f eq 'id' ) {
            $col{write} = ['insert'];
        }
        elsif ( $f ne 'org_id' && $f ne 'list_id' ) {
            $col{write} = [ 'insert', 'update' ];
        }
        $cols{$f} = \%col;
    }
    my %source = (
        source_table => $table{$kind},
        primary_key  => 'id',
        rows         => ( $kind eq 'order' ? { tenant => 'org_id' } : 'shared' ),
        field_order  => [@fields],
        columns      => \%cols,
        ( $rules ? ( rules => $rules ) : () ),
    );
    my %schemas;
    if ($child) {
        $source{associations}{entries} = {
            to          => 'entry',
            on          => { id => 'list_id' },
            join        => 'left',
            cardinality => 'many',
            owned       => $true,
            write       => [qw(insert update)],
        };
        $schemas{entry} = $child;
    }
    return {
        schema_version => 3,
        name           => "Upsert_$kind",
        source         => \%source,
        ( %schemas ? ( schemas => \%schemas ) : () ),
        writes         => {
            insert => { returning => ['id'] },
            update => { returning => ['id'] },
            delete => {},
            upsert => { returning => ['id'], conflict_targets => [ [@target] ] },
        },
        actions => {
            save => {
                conflict_target => [@target],
                inputs          => { id => { type => 'integer' }, name => { type => 'string' } },
                upsert          => { id => [ 'input', 'id' ], name => [ 'input', 'name' ] },
            },
        },
        %more,
    };
}
sub command {
    my ($operation, $kind, $values, %more) = @_;
    return Selecto::Write::Command->new(operation => $operation, relation => $table{$kind}, assignments => $values,
        ($operation eq 'upsert' ? (metadata => {conflict_target => [$kind eq 'order' ? qw(org_id id) : 'id'],
            upsert_update_fields => [grep { !/id\z/ } sort keys %$values]}) : ()), %more);
}

# The codes with which an adapter refuses an upsert that it cannot do.
my %cannot = (
    duckdb => qr/\A(?:query_rule_not_evaluable|invalid_write_graph)\z/,
    map { ($_ => qr/\A(?:unsupported_scope_predicate|invalid_write_graph)\z/) } qw(mysql mariadb),
);
for my $name (TestDatabases::names()) {
    subtest $name => sub {
        my $dbh = TestDatabases::connect_to($name);
        $dbh->do("DROP TABLE IF EXISTS $table{$_}") for sort keys %table;
        $dbh->do("CREATE TABLE $table{order} (id INTEGER NOT NULL, org_id INTEGER NOT NULL, name VARCHAR(40), note VARCHAR(40), PRIMARY KEY (org_id, id), UNIQUE (org_id, name))");
        $dbh->do("CREATE TABLE $table{list} (id INTEGER PRIMARY KEY, name VARCHAR(40))");
        $dbh->do("CREATE TABLE $table{entry} (id INTEGER PRIMARY KEY, name VARCHAR(40), list_id INTEGER, note VARCHAR(40), UNIQUE (name))");
        my $adapter = Selecto->adapter($name => (dbh => $dbh));
        my $engine = sub { Selecto::Engine->new(domain => Selecto::Domain->parse($_[0]), adapter => $adapter,
            (ref($_[0]{source}{rows}) eq 'HASH' ? (scope => {tenant => 7}) : ())) };
        my $reset = sub {
            $dbh->do("DELETE FROM $table{$_}") for sort keys %table;
            $dbh->do("INSERT INTO $table{order} (id, org_id, name) VALUES (1, 7, 'old'), (1, 8, 'other')");
            $dbh->do("INSERT INTO $table{list} VALUES (1, 'old')");
            $dbh->do("INSERT INTO $table{entry} (id, name, list_id) VALUES (1, 'old', 1)");
        };
        my $rows = sub { +{map { ($_ => $dbh->selectall_arrayref("SELECT * FROM $table{$_} ORDER BY 1, 2")) } sort keys %table} };
        my $refused = sub {
            my ($label, $code, $run) = @_;
            $reset->();
            my $before = $rows->();
            my $ok = eval { $run->(); 1 }; my $error = $@;
            my $answer = $ok ? 'stored' : blessed($error) && $error->can('code') ? $error->code : "$error";
            $code = $answer if $answer eq 'unsupported_scope_predicate' && $cannot{$name};
            is($answer, $code, $label);
            is_deeply($rows->(), $before, "$label: nothing is stored");
        };
        my $stored = sub {
            my ($label, $kind, $id, $value, $run) = @_;
            $reset->();
            my $before = $rows->();
            my $ok = eval { $run->(); 1 }; my $error = $@;
            my $code = blessed($error) && $error->can('code') ? $error->code : '';
            # DuckDB refuses an upsert if it cannot tell how it will store the row, MySQL and
            # MariaDB refuse one for a tenant.
            return is_deeply($rows->(), $before, "$label: the adapter cannot do it, and nothing is stored")
                if !$ok && $cannot{$name} && $code =~ $cannot{$name};
            ok($ok, "$label is stored") or diag($code ? "$code: " . $error->message : $error);
            is($dbh->selectrow_array("SELECT name FROM $table{$kind} WHERE id = $id" . ($kind eq 'order' ? ' AND org_id = 7' : '')), $value, "$label has its value");
        };
        my $graph = sub {
            my ($root, $child) = @_;
            return Selecto::Write::Graph->new(nodes => [{id => 'root', command => $root},
                {id => 'entry', command => $child, bindings => [{from => 'root', key => 'id', field => 'list_id'}]}]);
        };
        # Every way to write one upsert with this name: the new row 5 and the stored row 1.
        my $ways = sub {
            my ($rules, $value) = @_;
            my $with = {rules => $rules};
            my $e = $engine->(document('order', %$with));
            my $nested = $engine->(document('list', child => entry_table(%$with)));
            my @ways;
            for my $id (5, 1) {
                my $row = $id == 1 ? 'a stored row' : 'a new row';
                my $up = sub { command('upsert', $_[0], {id => $id, ($_[0] eq 'order' ? (org_id => 7) : ()), name => $value}) };
                push @ways, ["a single write of $row", 'order', $id, 'write_capability_missing', sub { $e->execute_write($up->('order')) }],
                    ["a preview of $row", undef, $id, 'write_capability_missing', sub { $e->preview_write($up->('order')) }],
                    ["a batch with $row", 'order', $id, 'required_data_rule_pending', sub { $e->execute_batch(Selecto::Write::Batch->new(
                        command('upsert', 'order', {id => 6, org_id => 7, name => 'fine'}), $up->('order'))) }],
                    ["an action on $row", 'order', $id, 'write_capability_missing', sub {
                        $e->execute_action($e->plan_action({action => 'save', inputs => {id => $id, name => $value}})) }],
                    ["the root of a graph, $row", 'list', $id, 'required_data_rule_pending', sub {
                        $engine->(document('list', %$with, child => entry_table()))->execute_graph($graph->($up->('list'),
                            command('insert', 'entry', {id => 9, name => 'entry'}))) }],
                    ["a child in a graph, $row", 'entry', $id, 'required_data_rule_pending', sub {
                        $nested->execute_graph($graph->(command('update', 'list', {name => 'root'},
                            predicate => Selecto::Expression->eq('id', 1), expected_count => 1), $up->('entry'))) }];
            }
            push @ways, ['a compiled operation', 'order', 5, 'write_capability_missing', sub {
                my $raw = document('order', %$with);
                $e->execute_write(Selecto::Write::Operation->new($raw)
                    ->upsert({id => 5, name => $value})->conflict_target([qw(org_id id)])->compile(context => {tenant_id => 7})->{command}) }];
            return @ways;
        };

        for my $operations (['insert'], ['update'], [qw(insert update)], ['upsert'], undef) {
            my $names = $operations ? join('+', @$operations) : 'no operation';
            my $rules = contract(name => binding('input', $operations, normalizer => {id => 'trim', version => 1}));
            $refused->("input rule for $names: $_->[0]", 'data_rule_failed', $_->[4]) for $ways->($rules, '  ');
            $stored->("input rule for $names: $_->[0]", @$_[1, 2], 'ok', $_->[4]) for grep { $_->[1] } $ways->($rules, ' ok ');
            my $guarded = contract(name => binding('input', $operations, rule => 'short',
                condition => {op => 'path.test', path => ['name'], test => {op => 'text.prefix', text => 'long'}}));
            $refused->("conditional input rule for $names: $_->[0]", 'data_rule_failed', $_->[4]) for $ways->($guarded, 'long name');
            $stored->("conditional input rule for $names: $_->[0]", @$_[1, 2], 'free name', $_->[4])
                for grep { $_->[1] } $ways->($guarded, 'free name');
        }
        # No adapter shows an upsert the row that it would store, so a rule about
        # that row refuses the upsert, whatever the values are.
        for my $stage (qw(candidate transaction evidence)) {
            for my $operations (['insert'], ['update'], ['upsert'], undef) {
                for my $enforcement (qw(required advisory)) {
                    my $names = $operations ? join('+', @$operations) : 'no operation';
                    my $rules = contract(name => binding($stage, $operations, enforcement => $enforcement));
                    $refused->("$enforcement $stage rule for $names: $_->[0]", $_->[3], $_->[4]) for $ways->($rules, 'fine');
                }
            }
        }
        for my $stage (qw(input candidate transaction evidence)) {
            my $rules = contract(name => binding($stage, ['delete']));
            $stored->("$stage rule for delete: $_->[0]", @$_[1, 2], '', $_->[4]) for grep { $_->[1] } $ways->($rules, '');
        }

        # A rule beside the field, with `on`.
        for my $on (['insert'], ['update']) {
            my $raw = document('order');
            $raw->{source}{columns}{name}{rules} = [{nonblank => $true, stage => 'input', on => $on}];
            my $bad = command('upsert', 'order', {id => 5, org_id => 7, name => ''});
            $refused->("a field rule on @$on", 'data_rule_failed', sub { $engine->($raw)->execute_write($bad) });
            $raw = document('order');
            $raw->{source}{columns}{name}{rules} = [{nonblank => $true, on => $on}];
            $refused->("a candidate field rule on @$on", 'write_capability_missing', sub { $engine->($raw)->execute_write($bad) });
        }

        # A parent's rule about its collection.
        for my $operations (['insert'], ['update'], ['upsert'], undef) {
            my $names = $operations ? "@$operations" : 'no operation';
            for my $stage (qw(candidate transaction evidence)) {
                my $e = $engine->(document('list', child => entry_table(),
                    rules => contract(entries => binding($stage, $operations, path => 'entries', rule => 'some'))));
                for my $id (5, 1) {
                    my $root = command('upsert', 'list', {id => $id, name => 'root'});
                    $refused->("$stage collection rule for $names, upsert of $id", 'write_capability_missing', sub { $e->execute_write($root) });
                    $refused->("$stage collection rule for $names, graph on $id", 'required_data_rule_pending', sub {
                        $e->execute_graph($graph->($root, command('insert', 'entry', {id => 9, name => 'entry'}))) });
                }
            }
        }

        # A host that supplies the row gets every rule that applies.
        my $e = $engine->(document('order', rules => contract(
            new => binding('candidate', ['insert'], normalizer => {id => 'trim', version => 1}),
            old => binding('candidate', ['update'], rule => 'short'), gone => binding('candidate', ['delete'], rule => 'short'),
            tx => binding('transaction', ['insert']))));
        my $host = $e->write_command(operation => 'upsert', assignments => {id => 5, org_id => 7, name => ' ab '},
            metadata => {conflict_target => [qw(org_id id)], upsert_update_fields => ['name']});
        is_deeply(Selecto::WriteRules->pending_rule_stages($host), [qw(candidate transaction)], 'the host is told which stages wait');
        my $row = {id => 5, org_id => 7, name => ' ab '};
        my $seen = $e->evaluate_host_candidate(command => $host, candidate => $row, in_transaction => 1);
        is($seen->{values}{name}, 'ab', 'the normalizer of an insert rule runs on the row of the host');
        is_deeply([map { $_->{binding_id} } @{$seen->{outcomes}}], [qw(new old tx)], 'the rules of both operations, once each');
        my $ok = eval { $e->evaluate_host_candidate(command => $host, candidate => {%$row, name => 'much too long'}, in_transaction => 1); 1 };
        is($ok ? 'passed' : $@->code, 'data_rule_failed', 'an update rule refuses the row of the host');

        # A normalizer of a later stage may not change the key that the host looked
        # up, nor a field that the upsert leaves alone on a stored row.
        my $keyed = sub {
            my ($field, $stage, $operations) = @_;
            my $raw = document('order', rules => contract(tidy => binding($stage, $operations, path => $field,
                normalizer => {id => 'trim', version => 1})));
            $raw->{writes}{upsert}{conflict_targets} = [[qw(org_id name)]];
            $raw->{actions}{save}{conflict_target}   = [qw(org_id name)];
            return $engine->($raw);
        };
        my $judge = sub {
            my ($field, $stage, $operations, $updates, %values) = @_;
            my $e = $keyed->($field, $stage, $operations);
            my $command = $e->write_command(operation => 'upsert', assignments => {id => '5', org_id => 7, name => 'a', note => 'b', %values},
                metadata => {conflict_target => [qw(org_id name)], upsert_update_fields => $updates});
            my $seen = eval { $e->evaluate_host_candidate(command => $command, in_transaction => 1,
                candidate => {id => '5', org_id => 7, name => 'a', note => 'b', %values}) };
            return $seen ? "$seen->{disposition}: $seen->{values}{$field}" : $@->code;
        };
        for my $stage (qw(candidate transaction)) {
            for my $operations (['insert'], ['update'], ['upsert'], undef) {
                my $names = $operations ? "@$operations" : 'no operation';
                is($judge->('name', $stage, $operations, ['note'], name => ' a '), 'required_data_rule_pending',
                    "$stage rule for $names: a changed conflict field refuses the upsert of the host");
                is($judge->('note', $stage, $operations, ['name'], note => ' b '), 'required_data_rule_pending',
                    "$stage rule for $names: so does a changed field that is not updated");
                is($judge->('note', $stage, $operations, ['note'], note => ' b '), 'passed: b',
                    "$stage rule for $names: a changed field that is updated passes");
                is($judge->('name', $stage, $operations, ['note']), 'passed: a',
                    "$stage rule for $names: and so does a normalizer that changes nothing");
                $refused->("$stage normalizer for $names on a conflict field", 'write_capability_missing', sub {
                    $keyed->('name', $stage, $operations)->execute_write(Selecto::Write::Command->new(operation => 'upsert',
                        relation => $table{order}, assignments => {id => 6, org_id => 7, name => ' old ', note => 'n'},
                        metadata => {conflict_target => [qw(org_id name)], upsert_update_fields => ['note']})) });
            }
        }

        # The rest is about upserts for a tenant that are stored.
        if ($cannot{$name}) { $dbh->disconnect; return }

        # A normalizer of the input runs before anything is looked up or written.
        $reset->();
        $keyed->('name', 'input', ['insert'])->execute_write(Selecto::Write::Command->new(operation => 'upsert',
            relation => $table{order}, assignments => {id => 6, org_id => 7, name => ' old ', note => 'n'},
            metadata => {conflict_target => [qw(org_id name)], upsert_update_fields => ['note']}));
        is_deeply($dbh->selectall_arrayref("SELECT id, org_id, name, note FROM $table{order} ORDER BY org_id"),
            [[1, 7, 'old', 'n'], [1, 8, 'other', undef]], 'the stored row of the normalized key is updated');
        $reset->();
        my $entry = entry_table(
            rules       => contract(tidy => binding('input', ['update'], normalizer => {id => 'trim', version => 1})),
            unique_keys => { by_name => ['name'] },
        );
        my $list = document('list', child => $entry);
        $list->{source}{associations}{entries}{max_items} = 1;
        my $bounded = sub {
            $engine->($list)->execute_graph($graph->(command('update', 'list', {name => 'root'},
                predicate => Selecto::Expression->eq('id', 1), expected_count => 1),
                Selecto::Write::Command->new(operation => 'upsert', relation => $table{entry}, assignments => {id => 1, name => $_[0]},
                    metadata => {conflict_target => ['name'], upsert_update_fields => ['note']})));
        };
        ok(eval { $bounded->(' old '); 1 }, 'a bounded collection finds the stored child by its normalized key')
            or diag(blessed($@) ? $@->code . ': ' . $@->message : $@);
        is_deeply($dbh->selectall_arrayref("SELECT id, name, list_id FROM $table{entry}"), [[1, 'old', 1]], 'and updates it');

        # The keys ' a' and 'a' are both stored. The normalizer of the input turns the
        # first into the second, and that row must be the one checked and written.
        my $twins = sub {
            $dbh->do("DELETE FROM $table{$_}") for sort keys %table;
            $dbh->do("INSERT INTO $table{list} VALUES (1, 'old')");
            $dbh->do("INSERT INTO $table{entry} VALUES (1, ' a', 1, 'x'), (2, 'a', 1, 'y')");
            $dbh->do("INSERT INTO $table{order} VALUES (1, 7, ' a', 'x'), (2, 7, 'a', 'y')");
        };
        my $tidy = sub { (tidy => binding('input', $_[0], normalizer => {id => 'trim', version => 1})) };
        for my $operations (['insert'], ['update'], ['upsert'], undef) {
            my $names = $operations ? "@$operations" : 'no operation';
            for my $bound ('a rule', 'max_items', 'unique_by') {
                my $child = entry_table(
                    rules       => contract($tidy->($operations)),
                    unique_keys => { by_name => ['name'] },
                );
                my $rules = contract(notes => binding('candidate', ['update'], path => 'entries', rule => 'distinct'));
                $rules->{definitions}{distinct} = {version => 1, test => {op => 'collection.unique_by', paths => [['note']]}};
                my $list = document('list', child => $child, ($bound eq 'a rule' ? (rules => $rules) : ()));
                $list->{source}{associations}{entries}{max_items} = 2 if $bound eq 'max_items';
                $list->{source}{associations}{entries}{unique_by} = [['note']] if $bound eq 'unique_by';
                my $write = sub {
                    my (%values) = @_;
                    $twins->();
                    my $ok = eval { $engine->($list)->execute_graph($graph->(command('update', 'list', {name => 'root'},
                        predicate => Selecto::Expression->eq('id', 1), expected_count => 1),
                        Selecto::Write::Command->new(operation => 'upsert', relation => $table{entry}, assignments => \%values,
                            metadata => {conflict_target => ['name'], upsert_update_fields => ['note']}))); 1 };
                    return [$ok ? 'stored' : blessed($@) && $@->can('code') ? $@->code : "$@",
                        map { join('|', @$_) } @{$dbh->selectall_arrayref("SELECT id, name, note FROM $table{entry} ORDER BY id")}];
                };
                my $label = "child upsert, input rule for $names, $bound";
                is_deeply($write->(id => 2, name => ' a', note => 'z'), ['stored', '1| a|x', '2|a|z'], "$label: the row of the normalized key is written");
                my $same = $write->(id => 2, name => ' a', note => 'x');
                if ($bound eq 'max_items') { is_deeply($same, ['stored', '1| a|x', '2|a|x'], "$label: a third row is not counted") }
                else {
                    isnt($same->[0], 'stored', "$label: and that row is the one checked");
                    is_deeply([@$same[1, 2]], ['1| a|x', '2|a|y'], "$label: nothing is stored");
                }
                my $new = $write->(id => 9, name => ' b', note => 'z');
                if ($bound eq 'max_items') { isnt($new->[0], 'stored', "$label: a new row counts") }
                else { is_deeply($new, ['stored', '1| a|x', '2|a|y', '9|b|z'], "$label: a new row has the normalized key") }
            }
            $twins->();
            $keyed->('name', 'input', $operations)->execute_write(Selecto::Write::Command->new(operation => 'upsert',
                relation => $table{order}, assignments => {id => 9, org_id => 7, name => ' a', note => 'z'},
                metadata => {conflict_target => [qw(org_id name)], upsert_update_fields => ['note']}));
            is_deeply([map { join('|', @$_) } @{$dbh->selectall_arrayref("SELECT id, name, note FROM $table{order} ORDER BY id")}],
                ['1| a|x', '2|a|z'], "single upsert, input rule for $names: the row of the normalized key is written");
        }

        # Rows are checked against what is stored before the graph. An upsert that
        # would meet the row of another node, once that is written, is refused.
        my $family = sub {
            my ($bound, $root, @children) = @_;
            my $child = entry_table(
                unique_keys => {
                    by_name      => ['name'],
                    by_list_note => [qw(list_id note)],
                    by_list_name => [qw(list_id name)],
                },
            );
            my $rules = contract(notes => binding('candidate', undef, path => 'entries', rule => 'some'));
            my $list = document('list', child => $child, ($bound eq 'a rule' ? (rules => $rules) : ()));
            $list->{source}{associations}{entries}{max_items} = 9 if $bound eq 'max_items';
            my $n = 0;
            return sub { $engine->($list)->execute_graph(Selecto::Write::Graph->new(nodes => [{id => 'root', command => $root},
                map { {id => 'entry' . ++$n, command => $_, bindings => [{from => 'root', key => 'id', field => 'list_id'}]} } @children])) };
        };
        my $entry_upsert = sub {
            my ($target, $updates, %values) = @_;
            return Selecto::Write::Command->new(operation => 'upsert', relation => $table{entry}, assignments => \%values,
                metadata => {conflict_target => $target, upsert_update_fields => $updates});
        };
        my $stored_list = command('update', 'list', {name => 'root'}, predicate => Selecto::Expression->eq('id', 1), expected_count => 1);
        my $first = $entry_upsert->(['name'], ['note'], id => 8, name => 'n', note => 'x');
        my $second = $entry_upsert->(['name'], ['note'], id => 9, name => 'n', note => 'z');
        my $rename = sub { command('update', 'entry', {name => $_[0]}, predicate => Selecto::Expression->eq('id', 1), expected_count => 1) };
        for my $bound ('a rule', 'max_items') {
            my $pending = 'required_data_rule_pending';
            for my $case (
                ['two upserts of one new key', 'invalid_write_graph', $first, $second],
                ['two upserts of one new key by different targets', $pending, $first,
                    $entry_upsert->([qw(list_id note)], ['name'], id => 9, name => 'm', note => 'x')],
                ['an insert and an upsert of its key', $pending, command('insert', 'entry', {id => 8, name => 'n', note => 'x'}), $second],
                ['an upsert and an insert of its key', $pending, $second, command('insert', 'entry', {id => 8, name => 'n', note => 'x'})],
                ['a renamed row and an upsert of its new name', $pending, $rename->('n'), $second],
                ['a renamed row and an upsert of its old name', 'invalid_write_graph', $rename->('n'),
                    $entry_upsert->(['name'], ['note'], id => 9, name => 'old', note => 'z')])
            {
                my ($label, $code, @children) = @$case;
                $refused->("$bound: $label", $code, $family->($bound, $stored_list, @children));
            }
            my $new_list = command('insert', 'list', {id => 4, name => 'root'});
            $refused->("$bound: under a new parent, an insert and an upsert of its key", $pending, $family->($bound, $new_list,
                command('insert', 'entry', {id => 8, name => 'n'}), $entry_upsert->([qw(list_id name)], ['note'], id => 9, name => 'n', note => 'z')));
            $reset->();
            ok(eval { $family->($bound, $stored_list, $first, $rename->('kept'),
                $entry_upsert->(['name'], ['note'], id => 9, name => 'm', note => 'z'))->(); 1 }, "$bound: different keys are stored")
                or diag(blessed($@) ? $@->code . ': ' . $@->message : $@);
            is_deeply([map { join('|', map { $_ // '' } @$_) } @{$dbh->selectall_arrayref("SELECT id, name, note FROM $table{entry} ORDER BY id")}],
                ['1|kept|', '8|n|x', '9|m|z'], "$bound: each as it was checked");
        }

        $dbh->do("DROP TABLE $table{$_}") for sort keys %table;
        $dbh->disconnect;
    };
}

done_testing;
