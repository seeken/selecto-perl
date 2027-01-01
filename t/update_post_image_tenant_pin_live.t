use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use JSON::PP ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Engine;
use Selecto::Domain;
use Selecto::Expression;
use Selecto::Write ();

# A required filter (contract required_filters, write_context required_filters
# or with_required_predicate) holds the row after an update too. One on the
# domain's declared tenant field (source.tenant_field or
# writes.scope.tenant.field) is checked after every update on every database:
# a BEFORE UPDATE trigger that moves the row to another tenant is refused and
# rolled back. Domain v3 required_filters also check the stored row for a
# non-tenant column. Host-only filters need a native RETURNING check to see
# a trigger change to a column the command did not assign. A
# field in writes.scope.may_leave may be left: open -> closed applies.
my $x = 'Selecto::Expression';
my @backends = (['sqlite', sub {
    DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1})
}]);
if (my $url = $ENV{SELECTO_PERL_TEST_POSTGRES_URL}) {
    push @backends, ['postgresql', sub {
        require Selecto::Certification;
        my ($dsn, $user, $password) = Selecto::Certification::_connection_parts($url);
        my $dbh = DBI->connect($dsn, $user, $password, {RaiseError => 1, PrintError => 0, AutoCommit => 1});
        $dbh->do('SET client_min_messages TO warning');
        return $dbh;
    }] if eval { require DBD::Pg; 1 };
}
for my $spec (['mysql', 'SELECTO_PERL_TEST_MYSQL_URL'], ['mariadb', 'SELECTO_PERL_TEST_MARIADB_URL']) {
    my ($kind, $env) = @$spec;
    next unless defined($ENV{$env}) && $ENV{$env} ne '' && eval { require DBD::MariaDB; require Selecto::Certification; 1 };
    push @backends, [$kind, sub {
        my ($dsn, $user, $password) = Selecto::Certification::_connection_parts($ENV{$env}, $kind);
        my $dbh = DBI->connect($dsn, $user, $password, {RaiseError => 1, PrintError => 0, AutoCommit => 1,
            mariadb_client_found_rows => 1});
        $dbh->do(q{SET time_zone = '+00:00'});
        return $dbh;
    }];
}

sub relation {
    my ($table, %columns) = @_;
    return {
        source_table => $table,
        rows => 'shared',
        primary_key => 'id',
        field_order => [sort keys %columns],
        columns => {
            map { ($_ => {type => $columns{$_}}) } keys %columns,
        },
    };
}

sub document {
    my (%o) = @_;
    my $tenanted = $o{tenant_field} || $o{scope};
    my $src = relation('selecto_pin_rows', id => 'integer', org_key => 'string', status => 'string', title => 'string');
    $src->{rows} = $tenanted ? { tenant => 'org_key' } : 'shared';
    $src->{columns}{id}{write}     = ['insert'];
    $src->{columns}{org_key}{write} = ['insert', 'update'] unless $tenanted;
    $src->{columns}{status}{write} = ['insert', 'update'];
    $src->{columns}{title}{write}  = ['insert', 'update'];
    return {
        schema_version => 3,
        name => 'TenantPin',
        source => $src,
        writes => {
            update => {
                bulk => JSON::PP::true,
                expected_cardinality => 'many',
                returning => ['id'],
                ($o{may_leave} ? (may_leave => $o{may_leave}) : ()),
            },
        },
        ($o{required} ? (required_filters => $o{required}) : ()),
    };
}

for my $backend (@backends) {
    my ($name, $connect) = @$backend;
    my $dbh = $connect->();
    my $pg = $name eq 'postgresql';
    my $lite = $name eq 'sqlite';
    my $reset = sub {
        my ($trigger) = @_;
        $dbh->do('DROP TABLE IF EXISTS selecto_pin_rows');
        $dbh->do('CREATE TABLE selecto_pin_rows (id INT NOT NULL PRIMARY KEY, org_key VARCHAR(16), status VARCHAR(16), title VARCHAR(16))'
            . ($pg || $lite ? '' : ' ENGINE=InnoDB'));
        $dbh->do(q{INSERT INTO selecto_pin_rows VALUES (1, 't1', 'open', 'a'), (2, 't2', 'open', 'a')});
        return unless $trigger;
        if ($pg) {
            $dbh->do(q{CREATE OR REPLACE FUNCTION selecto_pin_move() RETURNS trigger LANGUAGE plpgsql AS
                $$ BEGIN IF NEW.title = 'evil' THEN NEW.org_key := 't2'; END IF; RETURN NEW; END $$});
            $dbh->do('CREATE TRIGGER selecto_pin_move BEFORE UPDATE ON selecto_pin_rows FOR EACH ROW EXECUTE FUNCTION selecto_pin_move()');
        } else {
            $dbh->do(q{CREATE TRIGGER selecto_pin_move BEFORE UPDATE ON selecto_pin_rows FOR EACH ROW
                BEGIN IF NEW.title = 'evil' THEN SET NEW.org_key = 't2'; END IF; END});
        }
    };
    my $state = sub { join ' ', map { join ':', @$_ }
        @{$dbh->selectall_arrayref('SELECT id, org_key, status, title FROM selecto_pin_rows ORDER BY id')} };
    my $adapter = Selecto->adapter($name => (dbh => $dbh));
    my %pins = (
        'contract required_filters' => sub {
            my (%o) = @_;
            Selecto::Engine->new(adapter => $adapter, domain => Selecto::Domain->parse(document(%o, required => [['eq', 'org_key', 't1']])),
                ($o{tenant_field} ? (scope => {tenant => 't1'}) : ()))
        },
        'write_context required_filters' => sub {
            my (%o) = @_;
            Selecto::Engine->new(adapter => $adapter, domain => Selecto::Domain->parse(document(%o)),
                write_context => {required_filters => [['org_key', 't1']]},
                ($o{tenant_field} ? (scope => {tenant => 't1'}) : ()))
        },
        'with_required_predicate' => sub {
            my (%o) = @_;
            Selecto::Engine->new(adapter => $adapter,
                domain => Selecto::Domain->parse(document(%o))->with_required_predicate($x->eq('org_key', 't1')),
                ($o{tenant_field} ? (scope => {tenant => 't1'}) : ()))
        },
    );
    my $run = sub {
        my ($engine, $path, $assignments, %options) = @_;
        my $command = Selecto::Write::Command->new(operation => 'update', relation => 'selecto_pin_rows',
            assignments => $assignments, predicate => $x->eq('id', 1),
            ($options{returning} ? (metadata => {returning => ['id']}) : ()));
        my $error = eval {
            $path eq 'batch' ? $engine->execute_batch(Selecto::Write::Batch->new($command))
                : $path eq 'graph' ? $engine->execute_graph(Selecto::Write::Graph->new(nodes => [{id => 'root', command => $command}]))
                : $engine->execute_write($command);
            1;
        } ? undef : $@;
        return blessed($error) ? $error->code : defined($error) ? "died: $error" : 'applied';
    };
    for my $source (sort keys %pins) {
        for my $path (qw(single batch graph returning)) {
            next if $path eq 'returning' && $lite;
            my $label = "$name $source ($path)";
            my %options = (returning => $path eq 'returning');
            unless ($lite) {
                # SQLite refuses governed writes on tables with triggers.
                $reset->(1);
                is($run->($pins{$source}->(tenant_field => 1), $path, {title => 'evil'}, %options), 'query_rule_violation',
                    "$label: a trigger moving the row off the tenant pin is refused");
                is($state->(), '1:t1:open:a 2:t2:open:a', "$label: and nothing changed");
                my $contract = $source eq 'contract required_filters';
                my $expected = $pg ? 'query_rule_violation' : $contract ? 'write_scope_violation' : 'applied';
                is($run->($pins{$source}->(), $path, {title => 'evil'}, %options), $expected,
                    "$label: trigger outcome without a declared tenant field");
                is($state->(), $pg || $contract ? '1:t1:open:a 2:t2:open:a' : '1:t2:open:evil 2:t2:open:a',
                    "$label: as the answer says");
                $reset->(1);
                is($run->($pins{$source}->(), $path, {title => 'ok'}, %options), 'applied',
                    "$label: a permitted update on the same trigger table applies");
                is($state->(), '1:t1:open:ok 2:t2:open:a', "$label: only the admitted row changed");
            }
            $reset->(0);
            is($run->($pins{$source}->(tenant_field => 1), $path, {title => 'ok'}, %options), 'applied',
                "$label: an ordinary update under the tenant pin applies");
            is($state->(), '1:t1:open:ok 2:t2:open:a', "$label: to the pinned row only");
        }
    }

    unless ($lite) {
        $reset->(1);
        my $engine = $pins{'contract required_filters'}->();
        my $batch = Selecto::Write::Batch->new(map {
            Selecto::Write::Command->new(operation => 'update', relation => 'selecto_pin_rows',
                assignments => {title => $_}, predicate => $x->eq('id', 1))
        } qw(ok evil));
        my $error = eval { $engine->execute_batch($batch); 1 } ? undef : $@;
        is(blessed($error) && $error->code, $pg ? 'query_rule_violation' : 'write_scope_violation',
            "$name: a later batch update cannot leave a required domain filter");
        is($state->(), '1:t1:open:a 2:t2:open:a', "$name: the earlier update rolls back too");
    }

    # Detection fails closed: every spelling of a required conjunct that
    # reads the tenant column joins the post-image scope.
    unless ($lite) {
        my %spellings = (
            'an OR with one arm' => $x->any($x->eq('org_key', 't1')),
            'NOT(<>)' => $x->not($x->ne('org_key', 't1')),
            '>= AND <=' => $x->all($x->gte('org_key', 't1'), $x->lte('org_key', 't1')),
            'IN with one value' => $x->in('org_key', ['t1']),
            'nested ANDs' => $x->all($x->all($x->eq('status', 'open'), $x->all($x->eq('org_key', 't1')))),
            'an OR mixing columns' => $x->any($x->eq('org_key', 't1'), $x->eq('status', 'never')),
        );
        for my $spelling (sort keys %spellings) {
            for my $path (qw(single batch graph returning)) {
                $reset->(1);
                my $engine = Selecto::Engine->new(adapter => $adapter, scope => {tenant => 't1'},
                    domain => Selecto::Domain->parse(document(tenant_field => 1))->with_required_predicate($spellings{$spelling}));
                is($run->($engine, $path, {title => 'evil'}, returning => $path eq 'returning'), 'query_rule_violation',
                    "$name tenant pin spelled as $spelling ($path): a trigger moving the row is refused");
                is($state->(), '1:t1:open:a 2:t2:open:a', "$name tenant pin spelled as $spelling ($path): and nothing changed");
            }
        }
        # The same spellings on another column bind unless it may be left.
        for my $filter ($x->not($x->ne('status', 'open')), $x->any($x->eq('status', 'open')), $x->in('status', ['open'])) {
            for my $may_leave (undef, ['status']) {
                $reset->(0);
                my $engine = Selecto::Engine->new(adapter => $adapter, scope => {tenant => 't1'},
                    domain => Selecto::Domain->parse(document(tenant_field => 1,
                        ($may_leave ? (required => [['eq', 'status', 'open']], may_leave => $may_leave) : ())))->with_required_predicate(
                        $x->all($x->eq('org_key', 't1'), $filter)));
                my $label = "$name a " . $filter->kind . ' status filter' . ($may_leave ? ' that may be left' : '');
                is($run->($engine, 'single', {status => 'closed'}), $may_leave ? 'applied' : 'query_rule_violation', "$label: open -> closed");
                is($state->(), $may_leave ? '1:t1:closed:a 2:t2:open:a' : '1:t1:open:a 2:t2:open:a', "$label: as the answer says");
            }
        }
    }

    # A required filter on another column, alone or beside the tenant pin:
    # status 'open' -> 'closed' applies only when the status may be left.
    for my $case (
        ['a status filter', [['eq', 'status', 'open']]],
        ['a status filter beside the tenant pin', [['eq', 'org_key', 't1'], ['eq', 'status', 'open']]],
    ) {
        for my $may_leave (undef, ['status']) {
            my ($label, $required) = @$case;
            $label .= ' that may be left' if $may_leave;
            my $code = $may_leave ? 'applied' : 'query_rule_violation';
            my $rows = $may_leave ? '1:t1:closed:a 2:t2:open:a' : '1:t1:open:a 2:t2:open:a';
            for my $path (qw(single batch graph)) {
                $reset->(0);
                my $engine = Selecto::Engine->new(adapter => $adapter, scope => {tenant => 't1'},
                    domain => Selecto::Domain->parse(document(tenant_field => 1, required => $required, may_leave => $may_leave)));
                is($run->($engine, $path, {status => 'closed'}), $code, "$name $label ($path): open -> closed");
                is($state->(), $rows, "$name $label ($path): as the answer says");
            }
            $reset->(0);
            my $engine = Selecto::Engine->new(adapter => $adapter,
                domain => Selecto::Domain->parse(document(required => $required, may_leave => $may_leave)),
                write_context => {required_filters => [['status', 'open']]});
            is($run->($engine, 'single', {status => 'closed'}), $code, "$name $label + write_context status filter: open -> closed");
        }
    }

    # writes.scope.tenant on the pinned column, under the engine tenant.
    unless ($lite) {
        $reset->(1);
        my $engine = Selecto::Engine->new(adapter => $adapter, scope => {tenant => 't1'},
            domain => Selecto::Domain->parse(document(scope => 1, required => [['eq', 'org_key', 't1']])));
        is($run->($engine, 'single', {title => 'evil'}), 'query_rule_violation',
            "$name writes.scope.tenant + required pin: a trigger moving the row is refused");
        is($state->(), '1:t1:open:a 2:t2:open:a', "$name writes.scope.tenant + required pin: and nothing changed");
    }

    # A nested graph child whose own domain declares the tenant field and
    # pins it through required_filters.
    unless ($lite) {
        $reset->(1);
        $dbh->do('DROP TABLE IF EXISTS selecto_pin_parent');
        $dbh->do('CREATE TABLE selecto_pin_parent (id INT NOT NULL PRIMARY KEY, org_key VARCHAR(16), title VARCHAR(16))' . ($pg ? '' : ' ENGINE=InnoDB'));
        $dbh->do(q{INSERT INTO selecto_pin_parent VALUES (1, 't1', 'p')});
        $dbh->do('ALTER TABLE selecto_pin_rows ADD COLUMN parent_id INT');
        $dbh->do('UPDATE selecto_pin_rows SET parent_id = 1');
        my $child = relation('selecto_pin_rows', id => 'integer', parent_id => 'integer', org_key => 'string', status => 'string', title => 'string');
        $child->{rows} = { tenant => 'org_key' };
        $child->{columns}{title}{write} = ['insert', 'update'];
        my $parent_src = relation('selecto_pin_parent', id => 'integer', org_key => 'string', title => 'string');
        $parent_src->{rows} = { tenant => 'org_key' };
        $parent_src->{columns}{title}{write} = ['insert', 'update'];
        $parent_src->{associations} = {
            rows => {
                to => 'pin_rows',
                on => { id => 'parent_id' },
                join => 'left',
                cardinality => 'many',
                owned => JSON::PP::true,
                write => ['update'],
                where => [['eq', 'org_key', 't1']],
            },
        };
        my $parent = Selecto::Domain->parse({
            schema_version => 3,
            name => 'PinParent',
            source => $parent_src,
            schemas => { pin_rows => $child },
            writes => {
                update => {},
            },
        });
        my $engine = Selecto::Engine->new(adapter => $adapter, domain => $parent, scope => {tenant => 't1'});
        my $graph = sub {
            my ($title) = @_;
            Selecto::Write::Graph->new(nodes => [
                {id => 'parent', command => Selecto::Write::Command->new(operation => 'update', relation => 'selecto_pin_parent',
                    assignments => {title => 'q'}, predicate => $x->eq('id', 1))},
                {id => 'row', command => Selecto::Write::Command->new(operation => 'update', relation => 'selecto_pin_rows',
                    assignments => {title => $title}, predicate => $x->eq('id', 1)),
                    bindings => [{field => 'parent_id', from => 'parent', key => 'id'}]},
            ]);
        };
        my $code = eval { $engine->execute_graph($graph->('evil')); 'applied' } // (blessed($@) ? $@->code : "died: $@");
        is($code, 'query_rule_violation', "$name nested graph child: a trigger moving the child off its tenant pin is refused");
        is($state->(), '1:t1:open:a 2:t2:open:a', "$name nested graph child: and nothing changed");
        is_deeply($dbh->selectall_arrayref('SELECT title FROM selecto_pin_parent'), [['p']], "$name nested graph child: the parent rolled back");
        $code = eval { $engine->execute_graph($graph->('ok')); 'applied' } // (blessed($@) ? $@->code : "died: $@");
        is($code, 'applied', "$name nested graph child: an ordinary child update applies");
        is($state->(), '1:t1:open:ok 2:t2:open:a', "$name nested graph child: to the pinned row");
        $dbh->do('DROP TABLE IF EXISTS selecto_pin_parent');
    }
    $dbh->do('DROP TABLE IF EXISTS selecto_pin_rows');
    $dbh->do('DROP FUNCTION IF EXISTS selecto_pin_move()') if $pg;
}

done_testing;
