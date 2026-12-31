use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use Scalar::Util qw(blessed);
use lib 't/lib';
use Selecto;
use Selecto::API::EngineHandler ();
use Selecto::Write::Operation ();

plan skip_all => 'DBD::DuckDB is not installed' unless eval { require DBI; require DBD::DuckDB; 1 };
my $dbh = DBI->connect('dbi:DuckDB:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0});
$dbh->do('CREATE TABLE sv_duck_panels (id INTEGER PRIMARY KEY, owner_id INTEGER, name VARCHAR UNIQUE, version INTEGER)');
$dbh->do("INSERT INTO sv_duck_panels VALUES (1, 11, 'original', 1)");
my $adapter = Selecto->adapter(duckdb => (dbh => $dbh));
my $handler = Selecto::API::EngineHandler->new(bounded_results => 0);

sub declaration {
    return {
        schema_version => 3,
        name => 'DuckPanels',
        source => {
            source_table => 'sv_duck_panels',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id owner_id name version)],
            columns => {
                id => {
                    type => 'integer',
                    write => ['insert'],
                },
                owner_id => {
                    type => 'integer',
                    write => ['insert', 'update'],
                },
                name => {
                    type => 'string',
                    write => ['insert', 'update'],
                },
                version => {
                    type => 'integer',
                    write => ['insert', 'update'],
                },
            },
        },
        writes => {insert => {}, update => {returning => ['id']}, delete => {},
            upsert => {conflict_targets => [['id']]}},
    };
}
sub command {
    my ($operation) = @_;
    return Selecto::Write::Command->new(operation => $operation, relation => 'sv_duck_panels',
        assignments => $operation eq 'delete' ? {} : $operation eq 'update' ? {name => 'changed'} : {id => 2, name => 'new', version => 1},
        $operation =~ /\A(?:update|delete)\z/ ? (predicate => Selecto::Expression->eq('id', 1)) : (),
        $operation eq 'upsert' ? (metadata => {conflict_target => ['id'], upsert_update_fields => ['name']}) : ());
}
sub refused {
    my ($work, $missing, $label) = @_;
    my ($error, $statements);
    {
        no warnings 'redefine';
        my $execute = $adapter->can('_execute_statement');
        local *Selecto::DuckDB::_execute_statement = sub { ++$statements; $execute->(@_) };
        eval { $work->(); 1 } or $error = $@;
    }
    ok(blessed($error) && $error->isa('Selecto::Error'), "$label: typed refusal");
    is(blessed($error) ? $error->code : 'untyped', 'write_capability_missing', "$label: named capability error");
    like(blessed($error) ? $error->message : '', qr/DuckDB does not support writes/, "$label: backend limitation is explicit");
    is_deeply(blessed($error) ? $error->details : {}, {adapter => 'duckdb', missing => $missing}, "$label: declarations identified");
    is($statements // 0, 0, "$label: no statements execute");
}

subtest 'empty binding declarations are refused at load' => sub {
    my $raw = declaration();
    $raw->{writes}{host_bound_fields} = {};
    eval { Selecto::Domain->parse($raw) };
    like("$@", qr{unknown_domain_key at /writes/host_bound_fields}, 'legacy binding key is not a v3 policy');
    delete $raw->{writes}{host_bound_fields};
    $raw->{source}{columns}{owner_id} = {type => 'integer', value_from => {}};
    eval { Selecto::Domain->parse($raw) };
    like("$@", qr{invalid_domain at /source/columns/owner_id/value_from}, 'v3 host binding needs a value source');
};

for my $case (
    ['column revision', {row_revision => {columns => ['version']}}, ['row_revision']],
    ['required computed revision', {row_revision => {columns => ['name'], required => JSON::PP::true}}, ['row_revision']],
    ['host binding without context', {owner_id => {context => 'user_id'}}, ['host_bound_fields']],
    ['database timestamp binding', {version => {clock => 'now', on => ['insert','update']}}, ['host_bound_fields']],
    ['both declarations', {row_revision => {columns => ['name']}, owner_id => {context => 'user_id'}}, [qw(row_revision host_bound_fields)]],
) {
    my ($label, $features, $missing) = @$case;
    subtest $label => sub {
        my $raw = declaration();
        $raw->{source}{row_revision} = $features->{row_revision} if $features->{row_revision};
        for my $field (grep { exists $features->{$_} } qw(owner_id version)) {
            my $col = $raw->{source}{columns}{$field};
            delete $col->{write};
            $col->{value_from} = $features->{$field};
            $col->{type} = 'utc_datetime' if $features->{$field}{clock};
        }
        my $engine = Selecto::Engine->new(adapter => $adapter, domain => Selecto::Domain->parse($raw));
        my $result = $engine->all($engine->query->select(qw(id name)));
        is_deeply($result->{rows}, [[1, 'original']], 'engine construction and ordinary reads work');
        is(exists($result->{row_revisions}) ? 1 : 0, exists($features->{row_revision}) ? 1 : 0, 'revision read metadata remains available');
        is($handler->resource($engine, {id => 1, fields => ['name']})->{name}, 'original', 'resource read works');
        refused(sub { $engine->execute_write(command($_)) }, $missing, $_) for qw(insert update delete upsert);
        refused(sub { $engine->preview_write(command('update')) }, $missing, 'preview');
        refused(sub { $engine->write->update->assignments(name => 'changed')->filter(['id', 1])->execute }, $missing, 'fluent');
        my $intent = Selecto::Write::Operation->new($raw)->update({name => 'changed'})->filter(['id', 1]);
        $intent = $intent->row_revision($result->{row_revisions}[0]) if exists $features->{row_revision};
        my $compiled = $intent->compile(context => {user_id => 11});
        refused(sub { $engine->execute_write($compiled->{command}) }, $missing, 'portable command');
        refused(sub { $engine->execute_batch(Selecto::Write::Batch->new(command('update'))) }, $missing, 'batch');
        refused(sub { $handler->write($engine, {operation => 'update', assignments => {name => 'changed'},
            filters => [{field => 'id', op => 'eq', value => 1}]}) }, $missing, 'API');
        is_deeply($dbh->selectall_arrayref('SELECT id, owner_id, name, version FROM sv_duck_panels'),
            [[1, 11, 'original', 1]], 'all refused attempts leave storage unchanged');
    };
}

subtest 'nested graph domain cannot bypass the refusal' => sub {
    my $root = declaration();
    my $child = declaration();
    $child->{source}{source_table} = 'sv_duck_links';
    my $links = $child->{source};
    push @{$links->{field_order}}, 'parent_id';
    $links->{columns}{parent_id} = {type => 'integer'};
    $links->{columns}{owner_id} = {type => 'integer', value_from => {context => 'user_id'}};
    $root->{schemas}{links} = $links;
    $root->{source}{associations}{links} = {to => 'links', on => {id => 'parent_id'},
        cardinality => 'many', join => 'left', owned => JSON::PP::true, write => ['insert']};
    my $engine = Selecto::Engine->new(adapter => $adapter, domain => Selecto::Domain->parse($root));
    my $graph = Selecto::Write::Graph->new(nodes => [
        {id => 'root', command => command('update')},
        {id => 'child', command => Selecto::Write::Command->new(operation => 'insert', relation => 'sv_duck_links',
            assignments => {id => 2, name => 'link'}), bindings => [{from => 'root', key => 'id', field => 'parent_id'}]},
    ]);
    refused(sub { $engine->execute_graph($graph) }, ['host_bound_fields'], 'nested domain');
    is($dbh->selectrow_array('SELECT name FROM sv_duck_panels WHERE id=1'), 'original', 'root is not changed before child refusal');
};

subtest 'ordinary DuckDB writes keep unique conflict mapping' => sub {
    my $raw = declaration();
    $raw->{source}{unique_keys} = {panel_name => ['name']};
    my $engine = Selecto::Engine->new(adapter => $adapter, domain => Selecto::Domain->parse($raw));
    is($engine->execute_write(command('insert'))->affected_rows, 1, 'ordinary governed insert still works');
    my $error;
    eval { $engine->execute_write(Selecto::Write::Command->new(operation => 'insert', relation => 'sv_duck_panels',
        assignments => {id => 3, name => 'original', version => 1})); 1 } or $error = $@;
    is(blessed($error) ? $error->code : 'untyped', 'database_unique_violation', 'unique error remains normalized');
    is_deeply($error->details->{fields}, ['name'], 'native conflict identifies its fields');
    is($error->details->{key}, 'panel_name', 'declared key name remains available');
};
$dbh->disconnect;
done_testing;
