use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use DBI;
use Selecto;
use Selecto::Domain::Publication ();
use Selecto::API::EngineHandler ();

my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1 });
$dbh->do('CREATE TABLE tenants (id INTEGER PRIMARY KEY, tenant_id INTEGER)');
$dbh->do('INSERT INTO tenants VALUES (1,7),(2,8)');
my $adapter = Selecto->adapter(sqlite => dbh => $dbh);
my $columns = { id => {type => 'integer'}, tenant_id => {type => 'integer'} };
my $source = { source_table => 'tenants', primary_key => 'id', columns => $columns };
my $writes = { operations => { delete => {enabled => JSON::PP::true} } };
my $legacy = {
    writes => $writes,
    schema_version => 1, name => 'TwoTenants', schemas => {}, joins => {},
    source => { %$source, tenant_field => 'tenant_id', fields => [qw(id tenant_id)] },
};
my $current = {
    writes => { delete => {} }, schema_version => 3, name => 'TwoTenants',
    source => { %$source, rows => { tenant => 'tenant_id' } },
};
my $v3 = Selecto::Domain->parse($current, strict => 1);
my $optional = Selecto::Domain::Publication->parse($legacy, strict => 1);
my $required = Selecto::Domain::Publication->parse(
    { %$legacy, tenant_required => JSON::PP::true }, strict => 1);
my $v2 = Selecto::Domain::Publication->parse({
    writes => $writes, schema_version => 2, name => 'TwoTenants', schemas => {}, joins => {},
    tenant => { field => 'tenant_id' },
    source => { %$source, field_order => [qw(id tenant_id)] },
}, strict => 1);
my $handler = Selecto::API::EngineHandler->new;
sub observe {
    my ($code) = @_;
    my $result = eval { $code->() };
    my $error = $@;
    return $result unless $error;
    die $error unless ref($error) && $error->isa('Selecto::Error');
    return $error->code;
}
sub read_ids {
    my ($engine) = @_;
    return $engine->all($engine->query->select('id')->order_by('id'))->{rows};
}
for my $entry (['v3', $v3], ['v2', $v2], ['required v1', $required], ['optional v1', $optional]) {
    my ($name, $domain) = @$entry;
    my $engine = Selecto::Engine->new(domain => $domain, adapter => $adapter);
    is_deeply(observe(sub { read_ids($engine) }),
        $domain == $optional ? [[1],[2]] : $domain == $required ? 'tenant_scope_missing' : 'missing_tenant_scope', "$name trusted host read");
    is_deeply(read_ids($engine->with_scope(tenant => 7)), [[1]], "$name trusted scope confines rows");
    is(observe(sub { $handler->query($engine, {select => ['id'],
        filters => [{field => 'tenant_id', op => 'eq', value => 7}]}) }),
        'missing_tenant_scope', "$name caller filter cannot grant read authority");
    is(observe(sub { $engine->assert_tenant_boundary(access => 'write') }),
        'missing_tenant_scope', "$name public writes require trusted scope");
    is(observe(sub { $handler->write($engine, {operation => 'delete', filters => [{field => 'id', op => 'eq', value => 2}]}) }),
        'missing_tenant_scope', "$name public delete is refused before execution");
}
is_deeply($dbh->selectall_arrayref('SELECT id, tenant_id FROM tenants ORDER BY id'),
    [[1,7],[2,8]], 'every refused public delete preserved both rows');
my $shared = Selecto::Domain::Publication->parse({
    %$legacy, source => {%$source, fields => [qw(id tenant_id)]},
}, strict => 1);
my $root = Selecto::Engine->new(domain => $shared, adapter => $adapter);
my $public = $root->assert_tenant_boundary(access => 'read');
is(observe(sub { read_ids($public->_graph_engine($optional)) }), 'missing_tenant_scope',
    'shared public graph root grants no child read authority');
my $tenant_root = $root->with_scope(tenant => 7)->assert_tenant_boundary(access => 'read');
is_deeply(read_ids($tenant_root->_graph_engine($optional)), [[1]],
    'trusted scope is preserved in the child of a shared public root');
my $outer = Selecto::Engine->new(domain => $optional, adapter => $adapter);
for my $nested ($required, $v2, $v3) {
    my $name = 'nested format ' . $nested->schema_version;
    ok($outer->_unbounded_read($nested), "$name keeps its own mandatory tenant");
    my $query = sub { $_[0]->query->subquery_join('other', $_[1],
        Selecto::Query->new->select('id'),
        on => [{left => 'id', right => 'id'}], type => 'left')->select('id', 'other.id') };
    is(observe(sub { $outer->all($query->($outer, $nested)) }), 'missing_tenant_scope',
        "$name refuses an optional parent without a trusted tenant");
    my $scoped = $outer->with_scope(tenant => 7);
    my $body = $nested->with_required_predicate(Selecto::Expression->eq('tenant_id', 7));
    is_deeply($scoped->all($query->($scoped, $body))->{rows}, [[1,1]],
        "$name joined read confines rows to the host tenant");
}
my $bounded = $optional->with_required_predicate(Selecto::Expression->eq('tenant_id', 7));
my $engine = Selecto::Engine->new(domain => $bounded, adapter => $adapter);
is_deeply($handler->query($engine, {select => ['id']})->{rows}, [[1]],
    'trusted host predicate bounds a publication read');
is(observe(sub { $handler->query($engine, {select => ['id'], ordering => 'named', order_by => []}) }),
    'invalid_api_query', 'a v1 ordering is exclusive with explicit order_by');
my $partial = $optional->with_required_predicate(Selecto::Expression->eq('id', 1));
my $incomplete = Selecto::Engine->new(domain => $partial, adapter => $adapter);
is(observe(sub { read_ids($incomplete) }), 'missing_tenant_scope',
    'a host predicate on another column cannot attest tenant authority');
# Unlike v3 COUNT, a format 1 aggregate with no matches is null unless
# its declaration explicitly supplies a default.
$dbh->do('CREATE TABLE entries (id INTEGER PRIMARY KEY, account_id INTEGER)');
$dbh->do('INSERT INTO entries VALUES (101,1),(102,1)');
my $count = {kind => 'association_aggregate', association => 'entries',
    function => 'count', field => 'id'};
my $summary = Selecto::Domain::Publication->parse({
    schema_version => 1, name => 'Summary',
    source => {
        source_table => 'tenants', primary_key => 'id', fields => [qw(id n zero)],
        columns => {id => {type => 'integer'},
            n => {type => 'integer', computed => {%$count}},
            zero => {type => 'integer', computed => {%$count, default => 0}}},
        associations => {entries => {queryable => 'entries', cardinality => 'many',
            owner_key => 'id', related_key => 'account_id'}},
    },
    joins => {entries => {type => 'left'}},
    schemas => {entries => {source_table => 'entries', primary_key => 'id',
        fields => [qw(id account_id)], associations => {},
        columns => {id => {type => 'integer'}, account_id => {type => 'integer'}}}},
}, strict => 1);
my $reader = Selecto::Engine->new(domain => $summary, adapter => $adapter);
is_deeply($reader->all($reader->query->select(qw(id n zero))->order_by('id'))->{rows},
    [[1,2,2],[2,undef,0]], 'v1 empty count honors its declared default');
my $library = {projections => {
    leaf => {fields => ['id']},
    middle => {fields => ['tenant_id'], projections => ['leaf']},
    outer => {fields => ['tenant_id'], projections => [qw(middle leaf)]},
}};
for my $entry (['v1', 'Selecto::Domain::Publication', $legacy, [qw(id tenant_id)], [1,7]],
               ['v3', 'Selecto::Domain', $current, [qw(tenant_id id)], [7,1]]) {
    my ($edition, $class, $raw, $fields, $row) = @$entry;
    my $d = $class->parse({%$raw, query_library => $library}, strict => 1);
    is_deeply(Selecto::QueryLibrary->projection_fields($d, 'outer'), $fields,
        "$edition transitive projection order and deduplication");
    my $engine = Selecto::Engine->new(domain => $d, adapter => $adapter, scope => {tenant => 7});
    my $query = Selecto::QueryLibrary->apply_projection($d, $engine->query, 'outer');
    is_deeply($engine->all($query)->{rows}, [$row], "$edition projected SQL respects field order");
    is_deeply($d->query_library->{projections}{outer}{fields}, ['tenant_id'],
        "$edition authored fields remain unchanged");
}
done_testing;
