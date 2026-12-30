use 5.034; use strict; use warnings;
use Test::More; use DBI; use JSON::PP;
use Selecto; use Selecto::Domain; use Selecto::Engine; use Selecto::API::EngineHandler;
use lib 't/lib';

# A condition with OR on top stays below the limits that it is joined to.
plan skip_all => 'DBD::SQLite is required' unless eval { require DBD::SQLite; 1 };
my $E = 'Selecto::Expression';
my $either = ['or', [['eq', 'kind', 'a'], ['eq', 'kind', 'b']]];
my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1 });
$dbh->do($_) for
    'CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, line_id INTEGER)',
    'CREATE TABLE lines (id INTEGER PRIMARY KEY, order_id INTEGER, tenant_id INTEGER, qty INTEGER, kind TEXT)',
    'CREATE TABLE picks (id INTEGER PRIMARY KEY, order_id INTEGER, line_id INTEGER, tenant_id INTEGER)',
    'INSERT INTO orders VALUES (1, 7, 1), (2, 7, 2), (3, 8, 3)',
    # Line 3 is another tenant's; line 4 is another tenant's and names order 1.
    "INSERT INTO lines VALUES (1, 1, 7, 1, 'a'), (2, 2, 7, 10, 'b'), (3, 3, 8, 100, 'b'), (4, 1, 8, 1000, 'b')",
    'INSERT INTO picks VALUES (1, 1, 1, 7), (2, 2, 2, 7), (3, 3, 3, 8), (4, 1, 4, 8)';

sub int_columns { return map { $_ => { type => 'integer' } } @_ }
my %sum = (kind => 'association_aggregate', function => 'sum', field => 'qty', where => [$either]);
my $domain = Selecto::Domain->parse({
    schema_version => 3,
    name => 'Orders',
    source => {
        source_table => 'orders',
        primary_key => 'id',
        rows => { tenant => 'tenant_id' },
        field_order => [qw(id tenant_id line_id direct through)],
        columns => {
            int_columns(qw(id tenant_id line_id)),
            direct => {
                type => 'integer',
                computed => { %sum, association => 'lines' },
            },
            through => {
                type => 'integer',
                computed => { %sum, association => 'picked' },
            },
        },
        associations => {
            lines => {
                to => 'line',
                on => { id => 'order_id' },
                join => 'left',
                cardinality => 'many',
            },
            picked => {
                to => 'line',
                join => 'left',
                cardinality => 'many',
                through => { schema => 'pick', from => { id => 'order_id' }, to => { line_id => 'id' } },
            },
        },
    },
    schemas => {
        line => {
            source_table => 'lines',
            primary_key => 'id',
            rows => { tenant => 'tenant_id' },
            field_order => [qw(id order_id tenant_id qty kind)],
            columns => {
                int_columns(qw(id order_id tenant_id qty)),
                kind => {
                    type => 'string',
                },
            },
        },
        pick => {
            source_table => 'picks',
            primary_key => 'id',
            rows => { tenant => 'tenant_id' },
            field_order => [qw(id order_id line_id tenant_id)],
            columns => {
                int_columns(qw(id order_id line_id tenant_id)),
            },
        },
    },
});

my $rows = sub { [ map { [ map { $_ + 0 } @$_ ] } sort { $a->[0] <=> $b->[0] } @{ $_[0] } ] };
my $adapter = Selecto->adapter(sqlite => (dbh => $dbh));
my $bound = Selecto::Engine->new(domain => $domain, adapter => $adapter, scope => { tenant => 7 });
my $host  = Selecto::Engine->new(domain => Selecto::Domain->parse({ %{ $domain->as_document }, tenants => 'all' }), adapter => $adapter);
for my $total (qw(direct through)) {
    is_deeply $rows->($bound->all($bound->query->select('id', $total))->{rows}), [ [ 1, 1 ], [ 2, 10 ] ],
        "$total total of a tenant";
    is_deeply $rows->(Selecto::API::EngineHandler->new->query($bound, { select => [ 'id', $total ] })->{rows}),
        [ [ 1, 1 ], [ 2, 10 ] ], "$total total on the query route";
    is_deeply $rows->($host->all($host->query->select('id', $total))->{rows}), [ [ 1, 1 ], [ 2, 10 ], [ 3, 100 ] ],
        "$total total of a report over all tenants";
    is_deeply $rows->($bound->all($bound->query->select('id')->where($E->eq($total, 111)))->{rows}), [],
        "a filter on the $total total";
}
is_deeply $rows->($bound->all($bound->query->select('id')->where($E->any($E->eq('id', 2), $E->eq('id', 3))))->{rows}),
    [ [2] ], 'a filter';
is_deeply $rows->(Selecto::API::EngineHandler->new->query($bound, { select => ['id'],
        filters => [ [ 'or', [ [ 'eq', 'id', 2 ], [ 'eq', 'id', 3 ] ] ] ] })->{rows}), [ [2] ], 'a filter on the query route';
my $limited = Selecto::Engine->new(adapter => $adapter, scope => { tenant => 7 },
    domain => $domain->with_required_predicate($E->any($E->eq('id', 2), $E->eq('id', 3))));
is_deeply $rows->($limited->all($limited->query->select('id')->where($E->any($E->eq('id', 1), $E->eq('id', 2))))->{rows}),
    [ [2] ], 'a required predicate beside a filter';

# The guard of a reference beside an OR in the predicate of an update: line 9 does not exist.
my $command = Selecto::Write::Command->new(operation => 'update', relation => 'orders',
    assignments => { line_id => 9 }, predicate => $E->any($E->eq('id', 1), $E->eq('id', 2)),
    foreign_key_guards => [ { field => 'line_id', relation => 'lines', target_field => 'id', value => 9 } ]);
my $compiled = $adapter->_compile_write($command);
is $dbh->do($compiled->{sql}, undef, @{ $compiled->{params} }) + 0, 0, 'the guard holds for every row of an update';

done_testing;
