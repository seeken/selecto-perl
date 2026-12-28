use 5.034;
use strict;
use warnings;
use Test::More;
use Scalar::Util qw(blessed);
use lib 't/lib';
use InstantOracle ();
use Selecto;
use Selecto::Domain       ();
use Selecto::Engine       ();
use Selecto::Expression   ();
use Selecto::QueryLibrary ();

# The rule of t/instant_comparisons.t where a time comes from somewhere else
# than a row: a saved segment, a limit of the host, inline values, a recursive
# query, a set operation, the default of lag, and a TIMESTAMP column without a
# declared storage.
my $E     = 'Selecto::Expression';
my @AT    = @InstantOracle::AT;
my @IDS   = 1 .. @AT;
my $NOON  = '2026-06-10 12:00:00';
my %TIMES = ( noon => $NOON, noon_z => '2026-06-10T12:00:00Z', noon_offset => '2026-06-10T12:00:00-06:00' );
my %STATIC_TIMES = ( noon_z => '2026-06-10T12:00:00Z', noon_offset => '2026-06-10T12:00:00-06:00' );

my @CELLS = ( '2026-06-10T12:00:00-06:00', '2026-06-10T12:00:00Z', '2026-06-10T18:00:00+06:00', '2026-11-01T01:30:00Z' );

my $DOMAIN = Selecto::Domain->parse(
    {
        schema_version => 3,
        name => 'Events',
        schemas => {
            given => {
                values => [ map { { id => $_, moment => $CELLS[ $_ - 1 ] } } 1 .. @CELLS ],
                primary_key => 'id',
                field_order => [qw(id moment)],
                columns => {
                    id => {
                        type => 'integer',
                    },
                    moment => {
                        type => 'utc_datetime',
                    },
                },
            },
        },
        source => {
            source_table => 'ivs_events',
            rows => 'shared',
            primary_key => 'id',
            associations => {
                given => {
                    to => 'given',
                    on => { id => 'id' },
                    join => 'left',
                    cardinality => 'one',
                },
            },
            field_order => [qw(id seen naive undeclared picked)],
            columns => {
                id => {
                    type => 'integer',
                },
                seen => {
                    type => 'utc_datetime',
                },
                naive => {
                    type => 'utc_datetime',
                    storage => 'naive_utc',
                },
                undeclared => {
                    type => 'utc_datetime',
                },
                picked => {
                    type => 'utc_datetime',
                    computed => { kind => 'expression', expression => [ 'coalesce', [ 'field', 'seen' ], [ 'field', 'seen' ] ] },
                },
            },
        },
        query_library => {
            segments => {
                ( map { ( $_ => { filters => [ [ 'gte', 'picked', $STATIC_TIMES{$_} ] ] } ) } keys %STATIC_TIMES ),
                since => { parameters => { from => { type => 'utc_datetime' } }, filters => [ [ 'gte', 'picked', [ 'param', 'from' ] ] ] },
            },
        },
    }
);

sub outcome {
    my ($run) = @_;
    my $result = eval { $run->() };
    return $result if defined $result;
    my $error = $@;
    return blessed($error) && $error->isa('Selecto::Error') ? $error->code . ': ' . $error->message : "died: $error";
}

for my $kind (qw(postgresql duckdb sqlite mysql mariadb)) {
    subtest $kind => sub {
        my $dbh   = InstantOracle::connect_to($kind) or plan skip_all => "no $kind";
        my $zoned = $kind eq 'postgresql' || $kind eq 'duckdb';
        my ( $aware, $naive ) = $zoned ? qw(TIMESTAMPTZ TIMESTAMP) : $kind eq 'sqlite' ? qw(TEXT TEXT) : qw(DATETIME DATETIME);
        my $session = sub { $dbh->do( $kind eq 'duckdb' ? "SET TimeZone = '$_[0]'" : "SET TIME ZONE '$_[0]'" ) if $zoned };
        $session->('UTC');
        $dbh->do('DROP TABLE IF EXISTS ivs_events');
        $dbh->do("CREATE TABLE ivs_events (id INTEGER PRIMARY KEY, seen $aware, naive $naive, undeclared $naive)");
        $dbh->do( 'INSERT INTO ivs_events VALUES ' . join ', ', map { my $at = InstantOracle::shown( $AT[ $_ - 1 ], 'UTC' ); "($_, '$at', '$at', '$at')" } @IDS );

        for my $zones ( $zoned ? ( [ 'America/Denver', undef, undef ], [ 'UTC', 'Asia/Kolkata', undef ], [ 'America/Denver', undef, 'Asia/Kolkata' ] ) : ( [ 'UTC', undef, undef ] ) ) {
            my ( $connection, $asked, $default ) = @$zones;
            my $read = $asked // $default // $connection;
            my $name = join ' ', $connection, ( $asked ? "query $asked" : () ), ( $default ? "host $default" : () );
            $session->($connection);
            my $adapter = Selecto->adapter( $kind => ( dbh => $dbh, $default ? ( default_timezone => $default ) : () ) );
            my $engine  = Selecto::Engine->new( domain => $DOMAIN, adapter => $adapter );
            my $rows = sub {
                my ( $build, $by ) = @_;
                $by //= $engine;
                return outcome( sub {
                    my $query = $by->query;
                    $query = $query->use_timezone($asked) if $asked;
                    join ' ', map { $_->[0] } @{ $by->all( $build->($query) )->{rows} };
                } );
            };
            my $at    = sub { InstantOracle::instant( $_[0], $read ) };
            my $since = sub { my ($bound) = @_; join ' ', grep { $AT[ $_ - 1 ] >= $bound } @IDS };

            for my $time ( sort keys %TIMES ) {
                my $right = $since->( $at->( $TIMES{$time} ) );
                is $rows->( sub { Selecto::QueryLibrary->apply_segment( $DOMAIN, $_[0]->select('id')->order_by( 'id', 'asc' ), $time ) } ), $right, "$name: a saved segment, $time"
                  if exists $STATIC_TIMES{$time};
                is $rows->( sub { Selecto::QueryLibrary->apply_segment( $DOMAIN, $_[0]->select('id')->order_by( 'id', 'asc' ), 'since', { from => $TIMES{$time} } ) } ), $right,
                  "$name: a saved segment with a parameter, $time";
                my $limited = Selecto::Engine->new( domain => $DOMAIN->with_required_predicate( $E->gte( 'picked', $TIMES{$time} ) ), adapter => $adapter );
                is $rows->( sub { $_[0]->select('id')->order_by( 'id', 'asc' ) }, $limited ), $right, "$name: a limit of the host, $time";
            }

            # Inline values: each text of a utc_datetime column is an instant.
            for my $value ( $NOON, '2026-06-10T12:00:00Z' ) {
                my $right = join ' ', grep { $at->( $CELLS[ $_ - 1 ] ) == $at->($value) } 1 .. @CELLS;
                is $rows->( sub { $_[0]->select('id')->where( $E->eq( 'given.moment', $value ) )->order_by( 'id', 'asc' ) } ), $right, "$name: inline values, $value";
            }

            # A recursive query that keeps an instant, from another storage.
            my $noon = $at->($NOON);
            is $rows->( sub { $_[0]->with_recursive_cte( 'steps', $DOMAIN,
                Selecto::Query->new->select( 'id', $E->field('seen')->as('moment') )->where( $E->lte( 'id', 20 ) ),
                Selecto::Query->new->select( 'id', $E->field('naive')->as('moment') )->where( $E->lt( 'id', 0 ) ),
                columns => [qw(id moment)], join => { owner_key => 'id', related_key => 'id' },
                recursive_join => { owner_key => 'id', related_key => 'id', type => 'inner' } )
                  ->select('id')->where( $E->gte( 'steps.moment', $NOON ) )->order_by( 'id', 'asc' ) } ), $since->($noon), "$name: a recursive query";

            # Rows of two storages are the same instants, so one set of them.
            is $rows->( sub { my ($query) = @_; my $count = $engine->query->select( 'id', 'naive' );
                $query->select( 'id', 'seen' )->intersect($count)->order_by( 'id', 'asc' ) } ), "@IDS", "$name: a set operation of two storages";

            # The default of lag is an instant beside the column's own.
            my $lag = outcome( sub {
                my $query = $engine->query; $query = $query->use_timezone($asked) if $asked;
                my $first = $E->window( 'lag', [ 'seen', 1, '2026-06-10T12:00:00Z' ], order_by => [ [ 'id', 'asc' ] ] )->as('before');
                $engine->all( $query->select( 'id', $first )->order_by( 'id', 'asc' ) )->{rows}[0][1];
            } );
            is $lag =~ s/T/ /r, $kind eq 'mariadb' ? 'unsupported_feature: MariaDB LAG and LEAD do not accept a default argument' : InstantOracle::shown( InstantOracle::instant( '2026-06-10T12:00:00Z', 'UTC' ), $read ), "$name: the default of lag";

            # A TIMESTAMP that is not declared UTC is a time of the session.
            my $held = sub { InstantOracle::instant( InstantOracle::shown( $AT[ $_[0] - 1 ], 'UTC' ), $connection ) };
            for my $value ( $NOON, '2026-06-10T12:00:00Z', '2026-06-10T12:00:00-06:00' ) {
                my $bound = $at->($value);
                is $rows->( sub { $_[0]->select('id')->where( $E->eq( 'undeclared', $value ) )->order_by( 'id', 'asc' ) } ),
                  join( ' ', grep { $held->($_) == $bound } @IDS ), "$name: a column without a storage, $value";
                is $rows->( sub { $_[0]->select('id')->where( $E->eq( $E->coalesce( $E->field('undeclared'), $E->field('undeclared') ), $value ) )->order_by( 'id', 'asc' ) } ),
                  join( ' ', grep { $held->($_) == $bound } @IDS ), "$name: a coalesce of it, $value";
            }
        }
        $session->('UTC');
        $dbh->do('DROP TABLE ivs_events');
        $dbh->disconnect;
    };
}

done_testing;
