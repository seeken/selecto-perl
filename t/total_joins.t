# A total covers the rows that it stands below. An inner join to products leaves out
# the order without a product, also where the total itself needs nothing of products.
use 5.034;
use strict;
use warnings;
use feature qw(signatures);
no warnings qw(experimental::signatures);

use Test::More;
use DBI      ();
use JSON::PP ();
use Selecto;
use Selecto::API::Explorer ();
use Selecto::API::Spa      ();
use Selecto::Domain        ();
use Selecto::Engine        ();
use Selecto::Expression    ();
use lib 't/lib';
use TestPostgreSQL ();

my $E = 'Selecto::Expression';
my $T = JSON::PP::true;
my $J = JSON::PP->new->utf8->canonical->allow_nonref;

# Tenant 7 has the orders 1 to 4, and order 2 has no product. Tenant 8 orders product 1 too.
my @setup = (
    'CREATE TABLE tj_products (id INTEGER PRIMARY KEY, name TEXT)',
    'CREATE TABLE tj_orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, product_id INTEGER, size INTEGER)',
    q{INSERT INTO tj_products VALUES (1, 'cup'), (2, 'pen')},
    'INSERT INTO tj_orders VALUES (1, 7, 1, 1), (2, 7, NULL, 1), (3, 7, 2, 2), (4, 7, 1, 2), (5, 8, 1, 1)',
);

sub domain ($join) {
    my %int = ( type => 'integer', nullable => $T );
    return Selecto::Domain->parse(
        {
            schema_version => 3,
            domain_version => '1.0.0',
            name => 'Orders',
            source => {
                source_table => 'tj_orders',
                primary_key => 'id',
                rows => { tenant => 'tenant_id' },
                field_order => [qw(id tenant_id product_id size)],
                columns => {
                    map { ( $_ => {%int} ) } qw(id tenant_id product_id size),
                },
                associations => {
                    product => {
                        to => 'products',
                        on => { product_id => 'id' },
                        join => $join,
                        cardinality => 'one',
                    },
                },
            },
            schemas => {
                products => {
                    source_table => 'tj_products',
                    rows => 'shared',
                    primary_key => 'id',
                    field_order => [qw(id name)],
                    columns => {
                        id => {
                            %int,
                        },
                        name => {
                            type => 'string',
                            nullable => $T,
                        },
                    },
                },
            },
        }
    );
}

sub flat ($rows) {
    return join ' ', sort map { $J->encode( [ map { defined($_) && /\A-?\d+\z/ ? 0 + $_ : $_ } @$_ ] ) } @$rows;
}

sub engine ( $adapter, $join, $tenant ) {
    return Selecto::Engine->new(
        domain  => domain($join),
        adapter => $adapter,
        defined($tenant) ? ( scope => { tenant => $tenant } ) : (),
    );
}

sub explore ( $engine, $query ) {
    my $explorer = Selecto::API::Explorer->new( base_path => '/x', id => 'x', publication => 'p', count_exact => 1, clock => '2026-05-10T02:00:00Z' );
    my $features = $J->decode( $explorer->request( $engine, { method => 'GET', path => '/x/explorer-features' } )->{body} );
    my $response = $explorer->request(
        $engine,
        {
            method => 'POST', path => '/x/explorer-query', content_type => 'application/json',
            body   => {
                format   => 'selecto.explorer-query', format_version => 1, request_id => 'r', query => $query,
                domain   => { fingerprint => $features->{domain}{fingerprint} },
                features => { revision => $features->{revision} },
            },
        }
    );
    my $body = $J->decode( $response->{body} );
    die "refused: $body->{error}{code}\n" unless $response->{status} == 200;
    return $body->{data};
}

my @count   = ( { aggregate => 'count', field => 'id', alias => 'n' } );
my $grouped = sub ( $groups, %extra ) { return { group_by => $groups, select => [ @$groups, @count ], %extra } };

sub spa ($engine) {
    my @fields = map {
        +{
            id         => $_->[0], label => $_->[0], type => $_->[1], selector => $_->[0],
            selectable => $T, sortable => $T, groupable => $T, aggregatable => $T,
            filterOperators => ['equals'], aggregateFunctions => [qw(count count_distinct)],
        }
    } [ 'id', 'integer' ], [ 'size', 'integer' ], [ 'product.name', 'text' ];
    return Selecto::API::Spa->new(
        domains => [ {
            engine     => $engine,
            descriptor => {
                schema => 'selecto.spa.domain-descriptor/v1', schemaVersion => 1, id => 'orders',
                name   => 'Orders', source => 'orders', primaryKey => 'id', fields => \@fields,
            },
        } ]
    );
}

sub ask ( $spa, $way, $view, $state ) {
    return $spa->$way(
        {
            schema => 'selecto.spa.query-request/v1', domainId => 'orders', view => $view, state => $state,
            filters => { conjunction => 'and', items => [] }, page => { number => 1, size => 20 },
        }
    );
}

sub check ($adapter) {
    for my $join (qw(inner right)) {
        my $engine = engine( $adapter, $join, 7 );
        my $rows   = sub { flat( explore( $engine, @_ )->{rows} ) };
        is $rows->( $grouped->( ['product.id'], rollup => $T ) ), '[1,2] [2,1] [null,3]', "$join: the total of a rollup";
        is $rows->( $grouped->( [ 'size', 'product.id' ], rollup => $T ) ),
          '[1,1,1] [1,null,1] [2,1,1] [2,2,1] [2,null,2] [null,null,3]', "$join: subtotals of two groups";
        is $rows->( $grouped->( [ 'size', 'product.id' ], cube => $T ) ),
          '[1,1,1] [1,null,1] [2,1,1] [2,2,1] [2,null,2] [null,1,2] [null,2,1] [null,null,3]', "$join: cube";
        is $rows->( $grouped->( [ 'size', 'product.id' ], grouping_sets => [ [0], [1] ] ) ),
          '[1,null,1] [2,null,2] [null,1,2] [null,2,1]', "$join: grouping sets";
        is $rows->( $grouped->( [ 'size', 'product.id' ], rollup => $T, filters => [ { field => 'size', op => 'eq', value => 1 } ] ) ),
          '[1,1,1] [1,null,1] [null,null,1]', "$join: with a filter";
        is $rows->( $grouped->( [ 'size', 'product.id' ], pivot => { column => 'product.id', totals => $T } ) ),
          '[1,1,null,1] [2,1,1,2]', "$join: the row totals of a pivot";
        for my $detail (
            { select => [ 'id', 'product.name' ] },
            { select => ['id'], order_by => [ { field => 'product.name' } ] }
          )
        {
            my $data = explore( $engine, { %$detail, count => 'exact' } );
            is scalar( @{ $data->{rows} } ), 3, "$join: three rows";
            is $data->{total_count}, 3, "$join: and an exact count of three";
        }
        is explore( $engine, { select => ['id'], count => 'exact' } )->{total_count}, 4, "$join: no join, no row less";
    }

    my $left = engine( $adapter, 'left', 7 );
    is flat( explore( $left, $grouped->( ['product.id'], rollup => $T ) )->{rows} ), '[1,2] [2,1] [null,1] [null,4]',
      'a left join keeps the order without a product';
    is flat( explore( engine( $adapter, 'inner', 8 ), $grouped->( ['product.id'], rollup => $T ) )->{rows} ),
      '[1,1] [null,1]', 'another tenant: the total of its own rows';
    ok !eval { explore( engine( $adapter, 'inner', undef ), $grouped->( ['product.id'], rollup => $T ) ); 1 }, 'no tenant: no rows';

    my $engine = engine( $adapter, 'inner', 7 );
    my $host   = sub ($query) { return flat( $engine->all($query)->{rows} ) };
    my $base   = $engine->query;
    my $n      = $E->count_field('id')->as('n');
    is $host->( $base->select($n)->group_by_rollup('product.id') ), '[1] [2] [3]', 'host: a rollup by a field it does not select';
    is $host->( $base->select( 'size', $n )->group_by_cube( 'size', 'product.id' ) ),
      '[1,1] [1,1] [2,1] [2,1] [2,2] [null,1] [null,2] [null,3]', 'host: a cube that selects one of two groups';
    for my $way (qw(group_by_cube group_by_rollup)) {
        is $host->( $base->select( 'product.id', $n )->$way('product.id')->count_query( $E->count->as('n') ) ),
          '[1] [2] [3]', "host: the row count of $way";
    }
    is $host->( $base->select( 'size', $n )->group_by_grouping_sets( [ 'size', 'product.id' ], [] )->count_query( $E->count->as('n') ) ),
      '[1] [1] [1] [3]', 'host: the row count of grouping sets';

    my $spa   = spa($engine);
    my %state = ( selected => [ 'id', 'product.name' ], orderBy => [] );
    is ask( $spa, 'query', 'detail', \%state )->{page}{totalRows}, 3, 'components: the total of a page';
    is ask( $spa, 'count', 'detail', \%state )->{totalRows},       3, 'components: the separate count';
    is ask( $spa, 'query', 'detail', { selected => ['id'], orderBy => [ { field => 'product.name' } ] } )->{page}{totalRows}, 3,
      'components: sorted by a joined field';
    is ask( $spa, 'query', 'detail', { selected => ['id'], orderBy => [] } )->{page}{totalRows}, 4, 'components: no join, no row less';
    my $answer = ask( $spa, 'query', 'aggregate',
        {
            groupBy    => [ 'size', 'product.name' ], rollup => $T,
            aggregates => [ { field => 'id', function => 'count_distinct', alias => 'n' } ],
        }
    );
    is flat( [ map { [ @$_{ 'size', 'product.name', 'n' } ] } @{ $answer->{rows} } ] ),
      flat( [ [ 1, 'cup', 1 ], [ 1, undef, 1 ], [ 2, 'cup', 1 ], [ 2, 'pen', 1 ], [ 2, undef, 2 ], [ undef, undef, 3 ] ] ),
      'components: a rollup of a measure that cannot be added up';
}

subtest SQLite => sub {
    plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };
    my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', undef, undef, { RaiseError => 1, PrintError => 0 } );
    $dbh->do($_) for @setup;
    check( Selecto->adapter( sqlite => ( dbh => $dbh, compile_cache => $_ ) ) ) for 0, 1;
};

subtest DuckDB => sub {
    plan skip_all => 'DBD::DuckDB is not installed' unless eval { require DBD::DuckDB; 1 };
    my $dbh = DBI->connect( 'dbi:DuckDB:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } );
    $dbh->do($_) for @setup;
    check( Selecto->adapter( duckdb => ( dbh => $dbh ) ) );
};

subtest PostgreSQL => sub {
    plan skip_all => 'SELECTO_PERL_TEST_POSTGRES_URL is not set' unless TestPostgreSQL->configured;
    my $dbh = TestPostgreSQL->connect;
    $dbh->do("SET client_min_messages = 'warning'");
    $dbh->do('DROP TABLE IF EXISTS tj_orders, tj_products');
    $dbh->do($_) for @setup;
    check( Selecto->adapter( postgresql => ( dbh => $dbh ) ) );
    $dbh->do('DROP TABLE tj_orders, tj_products');
};

done_testing;
