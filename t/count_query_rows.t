# A count reads the rows of its query: with the same joins and the same limits.
use 5.034;
use strict;
use warnings;
use feature qw(signatures);
no warnings qw(experimental::signatures);

use Test::More;
use DBI      ();
use JSON::PP ();
use Selecto;
use Selecto::Domain     ();
use Selecto::Engine     ();
use Selecto::Expression ();

my $E = 'Selecto::Expression';
my $T = JSON::PP::true;

my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } );

# Order 2 of tenant 7 has no product, and order 1 has two lines. Tenant 8 orders product 1 too.
$dbh->do($_)
  for
  'CREATE TABLE products (id INTEGER PRIMARY KEY, name TEXT)',
  'CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, product_id INTEGER)',
  'CREATE TABLE order_lines (id INTEGER PRIMARY KEY, tenant_id INTEGER, order_id INTEGER, qty INTEGER)',
  q{INSERT INTO products VALUES (1, 'cup'), (2, 'pen')},
  'INSERT INTO orders VALUES (1, 7, 1), (2, 7, NULL), (3, 7, 2), (4, 7, 1), (5, 8, 1)',
  'INSERT INTO order_lines VALUES (1, 7, 1, 5), (2, 7, 1, 6), (3, 7, 3, 7), (4, 8, 5, 9)';

sub relation ( $table, $columns, %more ) {
    return {
        source_table => $table, primary_key => 'id', fields => [ sort keys %$columns ],
        columns      => { map { ( $_ => { type => $columns->{$_}, nullable => $T } ) } keys %$columns },
        associations => {}, %more,
    };
}

sub engine ( $tenant, %policy ) {
    my %line = ( id => 'integer', tenant_id => 'integer', order_id => 'integer', qty => 'integer' );
    return Selecto::Engine->new(
        domain => Selecto::Domain->parse(
            {
                schema_version     => 1,
                domain_version     => '1.0.0',
                domain_fingerprint => 'sha256:count-rows',
                name               => 'Orders',
                source             => relation(
                    'orders',
                    { id => 'integer', tenant_id => 'integer', product_id => 'integer' },
                    tenant_field => 'tenant_id',
                    associations => {
                        product => { queryable => 'products', owner_key => 'product_id', related_key => 'id',       cardinality => 'one' },
                        lines   => { queryable => 'lines',    owner_key => 'id',         related_key => 'order_id', cardinality => 'many' },
                    },
                ),
                schemas => {
                    products => relation( 'products', { id => 'integer', name => 'string' } ),
                    lines    => relation( 'order_lines', \%line, tenant_field => 'tenant_id' ),
                },
                joins => { product => { type => 'inner' }, lines => { type => 'left' } },
                %policy,
            }
        ),
        adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ),
        defined($tenant) ? ( scope => { tenant => $tenant } ) : (),
    );
}

sub counted ( $engine, $query ) {
    return $engine->all( $query->count_query( $E->count->as('n') ) )->{rows}[0][0];
}

my $lines = $E->related_collection( 'lines', ['qty'] )->as('lines');
my %rows  = (
    'a selected inner join'      => [ sub ($q) { $q->select( 'id', 'product.name' ) },                  3, 1 ],
    'an order by an inner join'  => [ sub ($q) { $q->select('id')->order_by('product.name') },          3, 1 ],
    'a selected to-many join'    => [ sub ($q) { $q->select( 'id', 'lines.qty' ) },                     5, 1 ],
    'an order by a to-many join' => [ sub ($q) { $q->select('id')->order_by('lines.qty') },             5, 1 ],
    'an aggregate of a join'     => [ sub ($q) { $q->select( 'id', $E->max('lines.qty')->as('m') )->group_by('id')->order_by( $E->max('lines.qty') ) }, 4, 1 ],
    'a filter and a join'        => [ sub ($q) { $q->select('product.name')->where( $E->gt( 'id', 1 ) ) }, 2, 1 ],
    'a related collection'       => [ sub ($q) { $q->select( 'id', $lines ) },                          4, 1 ],
    'no join'                    => [ sub ($q) { $q->select('id')->order_by('id') },                    4, 1 ],
);
for my $name ( sort keys %rows ) {
    my ( $build, @wanted ) = @{ $rows{$name} };
    for my $tenant ( 7, 8 ) {
        my $engine = engine($tenant);
        my $query  = $build->( $engine->query );
        my $wanted = shift @wanted;
        is scalar( @{ $engine->all($query)->{rows} } ), $wanted, "$name: the rows of tenant $tenant";
        my $count = $query->limit(1)->offset(1)->count_query;
        is scalar( @{ $engine->all($count)->{rows} } ), $wanted, "$name: as many without the page";
        next if $name =~ /aggregate/;
        is counted( $engine, $query->limit(1) ),               $wanted, "$name: the count";
        is counted( $engine, $query->count_query('id') ), $wanted, "$name: the count of a count";
    }
}

# What the domain itself selects and orders by.
for my $policy (
    { default_selected  => [ 'id', 'product.name' ] },
    { required_selected => ['product.name'] },
    { required_order_by => [ [ 'product.name', 'asc' ] ] }
  )
{
    my ($key)  = keys %$policy;
    my $engine = engine( 7, %$policy );
    my $query  = $key eq 'default_selected' ? $engine->query : $engine->query->select('id');
    is scalar( @{ $engine->all($query)->{rows} } ), 3, "$key: the rows";
    is counted( $engine, $query ), 3, "$key: the count";
}
my $defaults = engine( 7, default_selected => [ 'id', 'product.name' ] );
is counted( $defaults, $defaults->query->select('id') ), 4, 'a query with a selection of its own has no joins of the default one';

# A host's filter limits products, which name no tenant. So a list of their orders
# is refused, and so is its count.
my $shared = Selecto::Engine->new(
    domain => Selecto::Domain->parse(
        {
            schema_version     => 1,
            domain_version     => '1.0.0',
            domain_fingerprint => 'sha256:count-products',
            name               => 'Products',
            source             => relation(
                'products',
                { id => 'integer', name => 'string' },
                associations => { orders => { queryable => 'orders', owner_key => 'id', related_key => 'product_id', cardinality => 'many' } },
            ),
            schemas => {
                orders => relation( 'orders', { id => 'integer', tenant_id => 'integer', product_id => 'integer' }, tenant_field => 'tenant_id' ),
            },
            joins            => { orders => { type => 'left' } },
            required_filters => [ [ 'name', 'cup' ] ],
        }
    ),
    adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ),
);
for my $selected ( $E->related_collection( 'orders', ['id'] )->as('orders'), 'orders.id' ) {
    my $query = $shared->query->select( 'id', $selected );
    for my $refused ( $query, $query->count_query( $E->count->as('n') ) ) {
        my $rows = eval { $shared->all($refused) };
        is $rows ? 'rows' : $@->code, 'missing_tenant_scope', 'no tenant: refused';
    }
}

done_testing;
