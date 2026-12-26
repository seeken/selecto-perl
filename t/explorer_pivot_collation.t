# A pivot and a rollup take the texts as equal that their column does.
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
use Selecto::Domain        ();
use Selecto::Engine        ();

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

my $T    = JSON::PP::true;
my $J    = JSON::PP->new->utf8->canonical->allow_nonref;
my %int  = ( type => 'integer', nullable => $T );
my %text = ( type => 'string',  nullable => $T );

# Tenant 7 has pen, Pen and cup, tenant 8 has pen.
my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', undef, undef, { RaiseError => 1, PrintError => 0 } );
$dbh->do($_)
  for
  'CREATE TABLE items (id INTEGER PRIMARY KEY, tenant_id INTEGER, size INTEGER, name TEXT COLLATE NOCASE, code TEXT)',
  q{INSERT INTO items VALUES (1, 7, 1, 'pen', 'pen'), (2, 7, 1, 'Pen', 'Pen'), (3, 7, 2, 'cup', 'cup'), (4, 8, 1, 'pen', 'pen')};

my $engine = Selecto::Engine->new(
    domain => Selecto::Domain->parse(
        {
            schema_version     => 1,
            domain_version     => '1.0.0',
            domain_fingerprint => 'sha256:pivot-collation',
            name               => 'Items',
            source             => {
                source_table => 'items',
                primary_key  => 'id',
                tenant_field => 'tenant_id',
                fields       => [qw(id tenant_id size name code)],
                columns      => { ( map { ( $_ => {%int} ) } qw(id tenant_id size) ), map { ( $_ => {%text} ) } qw(name code) },
                associations => {},
            },
            schemas => {},
            joins   => {},
        }
    ),
    adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ),
    scope   => { tenant => 7 },
);

sub rows ( $column, $values, $other = 0, $rollup = 0 ) {
    return $J->encode(
        ask(
            {
                group_by => [ 'size', $column ],
                select   => [ 'size', $column, { aggregate => 'count', field => 'id', alias => 'n' } ],
                ( $rollup ? ( rollup => $T ) : () ),
                pivot => { column => $column, values => $values, other => $other ? $T : JSON::PP::false },
            }
        )
    );
}

sub ask ( $query, %host ) {
    my $explorer = Selecto::API::Explorer->new( base_path => '/x', id => 'x', publication => 'p', clock => '2026-05-10T02:00:00Z', %host );
    my $features = $J->decode( $explorer->request( $engine, { method => 'GET', path => '/x/explorer-features' } )->{body} );
    my $response = $explorer->request(
        $engine,
        {
            method => 'POST', path => '/x/explorer-query', content_type => 'application/json',
            body   => {
                format   => 'selecto.explorer-query', format_version => 1, request_id => 'r',
                domain   => { fingerprint => $features->{domain}{fingerprint} },
                features => { revision => $features->{revision} },
                query    => $query,
            },
        }
    );
    my $body = $J->decode( $response->{body} );
    is $response->{status}, 200, 'an answer' or diag explain $body;
    return $body->{data}{rows};
}

is rows( 'name', ['PEN'] ), '[[1,2,2]]', 'the collation of the column decides';
is rows( 'name', ['PEN'], 1 ), '[[1,2,null,2],[2,null,1,1]]', 'and the other rows are the rest';
is rows( 'name', [qw(PEN hat)], 0, 1 ), '[[1,2,null,2],[null,2,null,2]]', 'a value that no row has leaves its cells empty, also in the grand total';
is rows( 'code', ['Pen'] ), '[[1,1,1]]', 'a column without a collation tells the spellings apart';
is rows( 'code', ['PEN'] ), '[]', 'also where no row has the value';

# pen, Pen and PEN are one group, also with a trailing space in code, and so are
# both NULLs. The other tenant has the same names.
$dbh->do($_)
  for
  'DROP TABLE items',
  'CREATE TABLE items (id INTEGER PRIMARY KEY, tenant_id INTEGER, size INTEGER, name TEXT COLLATE NOCASE, code TEXT COLLATE RTRIM)',
  q{INSERT INTO items VALUES (10, 7, 1, 'pen', 'pen'), (20, 7, 2, 'Pen', 'pen '), (40, 7, 2, 'PEN', 'pen  '),
    (5, 7, NULL, 'pen', 'pen '), (1, 7, 1, 'Cup', 'Cup'), (3, 7, 1, NULL, NULL), (6, 7, 2, NULL, NULL),
    (900, 8, 1, 'pen', 'pen'), (901, 8, 2, NULL, NULL)};

# Which spelling a group shows is not asked here.
sub marks ( $groups, $aggregate, $field, %more ) {
    return [
        map {
            [
                map { !defined($_) ? undef : /\A[\d.]+\z/ ? 0 + sprintf( '%.4f', $_ ) : lc(s/ +\z//r) } @$_
            ]
        } @{ ask( { group_by => $groups, select => [ @$groups, { aggregate => $aggregate, field => $field, alias => 'm' } ], %more } ) }
    ];
}

for my $column (qw(name code)) {
    my %pivot = ( pivot => { column => 'size', values => [ 1, 2, undef ], totals => $T } );
    my $pen   = sub ( $aggregate, $field ) { marks( [ $column, 'size' ], $aggregate, $field, %pivot )->[2] };
    is_deeply marks( [ $column, 'size' ], 'count', 'id', %pivot ), [ [ undef, 1, 1, undef, 2 ], [ 'cup', 1, undef, undef, 1 ], [ 'pen', 1, 2, 1, 4 ] ],
      "$column: a group of several spellings has its cells";
    is_deeply $pen->( 'count_distinct', $column ), [ 'pen', 1,  1,  1, 1 ],     'distinct values';
    is_deeply $pen->( 'avg',            'id' ),    [ 'pen', 10, 30, 5, 18.75 ], 'the average';
    is_deeply $pen->( 'min',            'id' ),    [ 'pen', 10, 20, 5, 5 ],     'the least';
    is_deeply $pen->( 'max',            'id' ),    [ 'pen', 10, 40, 5, 40 ],    'the greatest';
    is_deeply marks( [ $column, 'size' ], 'sum', 'id', %pivot, rollup => $T ),
      [ [ undef, 3, 6, undef, 9 ], [ 'cup', 1, undef, undef, 1 ], [ 'pen', 10, 60, 5, 75 ], [ undef, 14, 66, 5, 85 ] ], 'the sum, with a grand total';
    is_deeply marks( [ 'size', $column ], 'sum', 'id', pivot => { column => $column, values => [ 'pen', undef ], other => $T, totals => $T } ),
      [ [ undef, 5, undef, undef, 5 ], [ 1, 10, 3, 1, 14 ], [ 2, 60, 6, undef, 66 ] ], 'a column has the rows of all spellings, and one is NULL';
    is_deeply marks( [ $column, 'size' ], 'sum', 'id', rollup => $T, filters => [ { field => $column, op => 'not_null' } ] ),
      [ [ 'cup', 1, 1 ], [ 'cup', undef, 1 ], [ 'pen', undef, 5 ], [ 'pen', 1, 10 ], [ 'pen', 2, 60 ], [ 'pen', undef, 75 ], [ undef, undef, 76 ] ],
      'a subtotal follows the rows of its group';
}

# Pages agree on the order of the groups, so each shows its least spelling: "pen"
# stands behind "Pie", "PEN" before it.
$dbh->do(q{INSERT INTO items VALUES (50, 7, 1, 'Pie', 'Pie')});
my %group = ( group_by => ['name'], select => [ 'name', { aggregate => 'count', field => 'id', alias => 'n' } ] );
my @pages = map { @{ ask( { %group, limit => 1, offset => $_ } ) } } 0 .. 3;
is_deeply \@pages, [ [ undef, 2 ], [ 'Cup', 1 ], [ 'PEN', 4 ], [ 'Pie', 1 ] ], 'no group is missing from two pages or doubled on them';
is_deeply ask( \%group, default_limit => 3 ), [ @pages[ 0 .. 2 ] ], 'also without a limit in the request';

done_testing;
