use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Selecto;
use Selecto::Domain;
use Selecto::Engine;
use Selecto::Expression;

# A numeric segment of a JSON path is an array index or an object key, whichever
# the value has, and json_text and json_exists agree on it in every database.

my $E = 'Selecto::Expression';
my @backends;
push @backends, [ sqlite => 'dbi:SQLite:dbname=:memory:', '', '' ] if eval { require DBD::SQLite; 1 };
push @backends, [ duckdb => 'dbi:DuckDB:dbname=:memory:', '', '' ] if eval { require DBD::DuckDB; 1 };
for my $server ( [ postgresql => 'POSTGRES', 'DBD::Pg' ], [ mysql => 'MYSQL', 'DBD::MariaDB' ], [ mariadb => 'MARIADB', 'DBD::MariaDB' ] ) {
    my ( $kind, $name, $driver ) = @$server;
    my $url = $ENV{"SELECTO_PERL_TEST_${name}_URL"} or next;
    push @backends, [ $kind => Selecto::Certification::_connection_parts( $url, $kind ) ]
      if eval "require $driver; require Selecto::Certification; 1";
}
plan skip_all => 'no database driver is installed' unless @backends;

my @docs = (
    '{"a":5}', '{"a":{"0":7}}', '{"a":[9,8]}', '{"a":"s"}', '{"a":null}', '{"a":[null,true]}',
    '[3,{"0":6}]', '5', '{"0":"x","00":"y"}', '{"a":[[4]]}', '{"a":{"0":[2]}}', '{"a":[{"0":1.5}]}', undef
);
my $many = join( '', map { "[$_," } 1 .. 4 ) . '5' . ']' x 4;

# [segments, document => text]. No other document has a value there.
my @paths = (
    [ [qw(a 0)],   1 => undef, 2 => 7, 3 => 9 ],
    [ [qw(a 1)],   3 => 8, 6 => 'true' ],
    [ [qw(a 00)],  3 => 9 ],
    [ [0],         7 => 3, 9 => 'x' ],
    [ ['00'],      7 => 3, 9 => 'y' ],
    [ [qw(1 0)],   7 => 6 ],
    [ [qw(a 0 0)], 10 => 4, 11 => 2, 12 => 1.5 ],
    [ [qw(a 7)] ],
);

# Values json_text reads as NULL, or as an object or an array.
my %found = ( 'a 0' => [ 2, 3, 6, 10, 11, 12 ], 'a 00' => [ 3, 6, 10, 12 ], 'a 1' => [ 3, 6 ] );

for my $backend (@backends) {
    my ( $kind, @source ) = @$backend;
    subtest $kind => sub {
        my $dbh = DBI->connect( @source, { RaiseError => 1, PrintError => 0, PrintWarn => 0 } );
        $dbh->do('DROP TABLE IF EXISTS jts_docs');
        $dbh->do( 'CREATE TABLE jts_docs (id INTEGER PRIMARY KEY, doc ' . ( $kind eq 'postgresql' ? 'JSONB' : $kind eq 'sqlite' ? 'TEXT' : 'JSON' ) . ')' );
        my $id = 0;
        $dbh->do( 'INSERT INTO jts_docs VALUES (' . ++$id . ', ' . ( defined ? "'$_'" : 'NULL' ) . ')' ) for @docs, $many;
        my $engine = Selecto::Engine->new(
            adapter => Selecto->adapter( $kind => ( dbh => $dbh ) ),
            domain  => Selecto::Domain->new(
    name => 'docs',
    rows => 'shared',
    table => 'jts_docs',
    primary_key => 'id',
    fields => { id => 'integer', doc => 'json' },
)
        );
        my $read = sub {
            my ($segments) = @_;
            return { map { ( $_->[0] => $_->[1] ) } @{ $engine->all( $engine->query->select( 'id', $E->json_text( 'doc', $segments )->as('v') ) )->{rows} } };
        };
        my $ids = sub {
            my ($predicate) = @_;
            return join ' ', map { $_->[0] } @{ $engine->all( $engine->query->select('id')->where( $E->all( $predicate, $E->lt( 'id', 14 ) ) )->order_by('id') )->{rows} };
        };
        for my $path (@paths) {
            my ( $segments, %want ) = @$path;
            my $name = "@$segments";
            my $text = $read->($segments);
            my $has  = $found{$name} // [ sort { $a <=> $b } grep { defined $want{$_} } keys %want ];
            for my $doc ( 1 .. 13 ) {
                next if !defined $want{$doc} && grep { $_ == $doc } @$has;    # null, an object or an array
                is( $text->{$doc}, $want{$doc}, "$name of " . ( $docs[ $doc - 1 ] // 'NULL' ) );
            }
            is( $ids->( $E->json_exists( 'doc', $segments ) ), "@$has", "$name exists in the same documents" );
        }
        is( $ids->( $E->eq( $E->json_text( 'doc', [qw(a 0)] ), '7' ) ), '2', 'a condition finds the key' );
        is( $ids->( $E->eq( $E->json_text( 'doc', [qw(a 0)] ), '9' ) ), '3', 'and the element' );
        return if $kind eq 'postgresql';
        is( $read->( [ 1, 1, 1, 1 ] )->{14}, '5', 'four numeric segments' );
        for my $helper (qw(json_text json_exists)) {
            my $value = $E->$helper( 'doc', [ (1) x 5 ] );
            ok( !eval { $engine->compile( $engine->query->select( $value->as('v') ) ); 1 } && $@->code eq 'unsupported_feature', "$helper: five are refused" );
        }
        $dbh->do('DROP TABLE jts_docs');
    };
}

done_testing;
