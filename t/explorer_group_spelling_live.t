use 5.034;
use strict;
use warnings;
use Test::More;
use DBI      ();
use JSON::PP ();
use Selecto;
use Selecto::API::Explorer ();
use Selecto::Domain        ();
use Selecto::Engine        ();

# The groups of a pivot and of a rollup are matched by the least spelling of their
# text. MariaDB 11.4 answers NULL if a function is taken of the window that finds it,
# beside a COUNT(DISTINCT). The groups would have no name and the cells be empty.
my @urls = grep { $ENV{ $_->[1] } }
  ( [ mysql => 'SELECTO_PERL_TEST_MYSQL_URL' ], [ mariadb => 'SELECTO_PERL_TEST_MARIADB_URL' ] );
plan skip_all => 'a MySQL or MariaDB URL is required' unless @urls;
plan skip_all => 'Selecto::Certification is not installed'
  unless eval { require Selecto::Certification; 1 };

my $T = JSON::PP::true;
my $J = JSON::PP->new->utf8->canonical->allow_nonref;
my ( $orders, $products ) = map { "selecto_spelling_${_}_$$" } qw(orders products);

sub same { my ( $got, $expected, $about ) = @_; return is $J->encode($got), $J->encode($expected), $about }

sub relation {
    my ( $table, $columns, %more ) = @_;
    return {
        source_table => $table, primary_key => 'id', fields => [ sort keys %$columns ],
        columns      => { map { ( $_ => { type => $columns->{$_}, nullable => $T } ) } keys %$columns },
        associations => {}, %more,
    };
}
my $domain = Selecto::Domain->parse(
    {
        schema_version     => 1,
        domain_version     => '1.0.0',
        domain_fingerprint => 'sha256:group-spelling',
        name               => 'Orders',
        source             => relation(
            $orders, { id => 'integer', tenant_id => 'integer', product_id => 'integer', size => 'integer', shop => 'string' },
            tenant_field => 'tenant_id',
            associations => { product => { queryable => 'products', owner_key => 'product_id', related_key => 'id', cardinality => 'one' } },
        ),
        schemas => { products => relation( $products, { id => 'integer', name => 'string' } ) },
        joins   => { product => { type => 'left' } },
    }
);

for my $server (@urls) {
    my ( $name, $variable ) = @$server;
    subtest $name => sub {
        my $dbh = DBI->connect( Selecto::Certification::_connection_parts( $ENV{$variable}, $name ),
            { RaiseError => 1, PrintError => 0 } );

        # Both tenants order products 1 and 2. Order 5 has no product.
        $dbh->do($_)
          for "CREATE TABLE $products (id INTEGER PRIMARY KEY, name VARCHAR(40))",
          "CREATE TABLE $orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, product_id INTEGER, size INTEGER, shop VARCHAR(40))",
          "INSERT INTO $products VALUES (1, 'pen'), (2, 'PEN'), (3, 'cup')",
          "INSERT INTO $orders VALUES (1, 7, 1, 1, 'east'), (2, 7, 2, 2, 'East'), (3, 7, 3, 1, 'west'),
            (4, 7, 1, 1, 'west'), (5, 7, NULL, 1, 'west'), (6, 8, 1, 1, 'east'), (7, 8, 2, 2, 'south')";
        my $engine = Selecto::Engine->new( domain => $domain, adapter => Selecto->adapter( $name => ( dbh => $dbh ) ), scope => { tenant => 7 } );
        my $explorer = Selecto::API::Explorer->new( base_path => '/x', id => 'x', publication => 'p', clock => '2026-05-10T02:00:00Z' );
        my $rows = sub {
            my ( $groups, %more ) = @_;
            my $of = delete $more{of} // 'id';
            my $response = $explorer->request(
                $engine,
                {
                    method => 'POST', path => '/x/explorer-query', content_type => 'application/json',
                    body   => {
                        format => 'selecto.explorer-query', format_version => 1,
                        query  => {
                            group_by => $groups,
                            select   => [ @$groups, { aggregate => 'count_distinct', field => $of, alias => 'n' } ], %more
                        },
                    },
                }
            );
            my $body = $J->decode( $response->{body} );
            return $response->{status} == 200 ? $body->{data}{rows} : $body;
        };
        same $rows->( [ 'product.name', 'size' ], pivot => { column => 'size', values => [ 1, 2 ], totals => $T } ),
          [ [ undef, 1, undef, 1 ], [ 'PEN', 2, 1, 3 ], [ 'cup', 1, undef, 1 ] ], 'a pivot has its cells';
        same $rows->( [ 'size', 'product.name' ], pivot => { column => 'product.name', values => [ 'pen', 'cup' ], totals => $T } ),
          [ [ 1, 2, 1, 3 ], [ 2, 1, undef, 1 ] ], 'also with the text as its column';
        same $rows->( [ 'shop', 'product.name' ], of => 'product_id', pivot => { column => 'product.name', values => [ 'pen', 'cup' ], totals => $T } ),
          [ [ 'East', 2, undef, 2 ], [ 'west', 1, 1, 2 ] ], 'and with a text in its rows too';
        same $rows->( [ 'product.name', 'size' ], rollup => $T, filters => [ { field => 'product.name', op => 'not_null' } ] ),
          [ [ 'PEN', 1, 2 ], [ 'PEN', 2, 1 ], [ 'PEN', undef, 3 ], [ 'cup', 1, 1 ], [ 'cup', undef, 1 ], [ undef, undef, 4 ] ],
          'a rollup names each group';
        my @pages = map { @{ $rows->( ['product.name'], limit => 1, offset => $_ ) } } 0 .. 2;
        same \@pages, [ [ undef, 1 ], [ 'PEN', 3 ], [ 'cup', 1 ] ], 'each group is on one page';
        $dbh->do("DROP TABLE $_") for $orders, $products;
    };
}

done_testing;
