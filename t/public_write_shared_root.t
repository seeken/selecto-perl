use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use JSON::PP ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::API::EngineHandler ();
use Selecto::Engine ();
use Selecto::Expression ();

# In Domain v3, a shared root table cannot associate with a tenant-scoped table at all
# (refused at parse time with shared_to_tenant). Writes on a shared root alone need no
# tenant, and computed fields cannot be assigned or returned by writes.

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

my $E   = 'Selecto::Expression';
my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0});
$dbh->do($_) for 'CREATE TABLE products (id INTEGER PRIMARY KEY, name TEXT)',
    'CREATE TABLE orders (id INTEGER PRIMARY KEY, product_id INTEGER, tenant_id INTEGER, total INTEGER)',
    "INSERT INTO products VALUES (1, 'widget'), (2, 'gadget')", 'INSERT INTO orders VALUES (1, 1, 7, 10), (2, 2, 8, 9999)';

sub raw {
    my (%extra) = @_;
    my $orders_rows = delete($extra{orders_rows}) // { tenant => 'tenant_id' };
    my $column = sub { return {type => $_[0], computed => {@_[1 .. $#_]}} };
    return {
        schema_version => 3,
        name => 'Products',
        source => {
            source_table => 'products',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id name sold any)],
            columns => {
                id => {
                    type => 'integer',
                },
                name => {
                    type => 'string',
                    write => ['update'],
                },
                sold => $column->('integer', kind => 'association_aggregate', association => 'orders', function => 'sum', field => 'total'),
                any => $column->('boolean', kind => 'predicate', expression => ['exists', 'orders']),
            },
            associations => {
                orders => {
                    to => 'orders',
                    on => { id => 'product_id' },
                    join => 'left',
                    cardinality => 'many',
                },
            },
        },
        schemas => {
            orders => {
                source_table => 'orders',
                primary_key => 'id',
                rows => $orders_rows,
                field_order => [qw(id product_id tenant_id total)],
                columns => {
                    map { ($_ => {type => 'integer'}) } qw(id product_id tenant_id total),
                },
            },
        },
        writes => {
            update => { returning => 'all' },
            delete => { returning => 'all' },
        },
        %extra,
    };
}

# Domain v3 unconditionally refuses a shared root associating to a tenant-scoped table.
ok !eval { Selecto::Domain->parse(raw()); 1 }, 'shared root associating to tenant-scoped table does not load';
my $err = $@;
is(blessed($err) && $err->can('code') ? $err->code : "$err", 'invalid_domain', 'refused with invalid_domain');
is($err->details->{reason}, 'shared_to_tenant', 'reason is shared_to_tenant');

my $handler = Selecto::API::EngineHandler->new;
my $shared = Selecto::Domain->parse(raw(orders_rows => 'shared'));
my $engine = Selecto::Engine->new(domain => $shared, adapter => Selecto->adapter(sqlite => (dbh => $dbh)));
is(eval { $handler->write($engine, {operation => 'update', assignments => {name => 'x'}, filters => [{field => 'id', op => 'eq', value => 2}]}); 'ok' } // "$@",
    'ok', 'a write of the shared table alone needs no tenant');

# A computed field has no column whose value a write can assign or return.
my %row = (relation => 'products', predicate => $E->eq('id', 2), expected_count => 1);
for my $field (qw(sold any)) {
    my %ways = (
        assigned => {%row, operation => 'update', assignments => {name => Selecto::Write::Expression->field($field)}},
        updated  => {%row, operation => 'update', assignments => {name => 'x'}, metadata => {returning => [$field]}},
        deleted  => {%row, operation => 'delete', assignments => {}, metadata => {returning => [$field]}},
    );
    for my $way (sort keys %ways) {
        eval { $engine->execute_write(Selecto::Write::Command->new(%{ $ways{$way} })); 1 };
        my $want = $way eq 'assigned' ? 'unknown_field' : 'write_capability_missing';
        is blessed($@) && $@->can('code') ? $@->code : "$@", $want, "$field $way";
    }
}

done_testing;
