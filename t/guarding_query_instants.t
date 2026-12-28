use strict;
use warnings;
use Test::More;
use DBI;
use JSON::PP     ();
use Scalar::Util qw(blessed refaddr);
use Selecto;
use Selecto::Domain           ();
use Selecto::Engine           ();
use Selecto::Expression       ();
use Selecto::Query            ();
use Selecto::QueryEnforcement ();
use Selecto::Write            ();
use Selecto::Write::Operation ();

# A write guarded by a query changes the rows that the query returns, also
# where its filter names a time: in the query's zone, the adapter's default
# zone or the connection's, with and without an offset, in repeated and
# skipped hours, and for each way a column stores an instant.
my $E   = 'Selecto::Expression';
my $yes = JSON::PP::true;

sub connect_to {
    my ($kind) = @_;
    my %native = ( sqlite => 'SQLite', duckdb => 'DuckDB' );
    if ( my $driver = $native{$kind} ) {
        return unless eval "require DBD::$driver; 1";
        return DBI->connect( "dbi:$driver:dbname=:memory:", '', '', { RaiseError => 1, PrintError => 0 } );
    }
    my $postgres = $kind eq 'postgresql';
    my $url = $ENV{ 'SELECTO_PERL_TEST_' . ( $postgres ? 'POSTGRES' : uc $kind ) . '_URL' } or return;
    require Selecto::Certification;
    my $dbh = DBI->connect(
        Selecto::Certification::_connection_parts( $url, $postgres ? () : $kind ),
        { RaiseError => 1, PrintError => 0, $postgres ? () : ( mariadb_client_found_rows => 1 ) }
    );
    $dbh->do( $postgres ? 'SET client_min_messages TO warning' : q{SET time_zone = '+00:00'} );
    return $dbh;
}

# Every third hour of a plain day and of those on which New York changes its clocks
# in 2026, with half hours around the changes.
my @EPOCHS = (
    (
        map {
            my $start = $_;
            map { $start + 3600 * 3 * $_ } 0 .. 9
        } ( 1768262400, 1772928000, 1793491200 )
    ),
    ( map { 1772928000 + 1800 * $_ } 13, 15 ), ( map { 1793491200 + 1800 * $_ } 11, 13 ),
);

sub utc {
    my ($epoch) = @_;
    my ( $second, $minute, $hour, $day, $month, $year ) = gmtime $epoch;
    return sprintf '%04d-%02d-%02d %02d:%02d:%02d', $year + 1900, $month + 1, $day, $hour, $minute, $second;
}

sub document {
    my ($storage) = @_;
    return {
        schema_version => 3,
        name => 'Visits',
        source => {
            source_table => 'gqi_visits',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id due epoch val)],
            columns => {
                id => {
                    type => 'integer',
                    write => ['insert'],
                },
                due => {
                    type => 'utc_datetime',
                    $storage ? ( storage => $storage ) : (),
                    write => [qw(insert update)],
                },
                epoch => {
                    type => 'epoch_datetime',
                    write => [qw(insert update)],
                },
                val => {
                    type => 'integer',
                    write => [qw(insert update)],
                },
            },
        },
        writes => {
            insert => {},
            update => { bulk => $yes, expected_cardinality => 'many' },
            delete => { bulk => $yes, expected_cardinality => 'many' },
        },
    };
}

sub outcome {
    my ($run) = @_;
    my $result = eval { $run->() };
    return $result if defined $result;
    my $error = $@;
    return blessed($error) && $error->isa('Selecto::Error') ? $error->code : "died: $error";
}

# Midnight, noon, the hour that New York skips and the one it has twice.
my @LOCAL = (
    '2026-01-13',          '2026-01-13 12:00:00', '2026-03-08 02:30:00', '2026-03-08 03:00:00',
    '2026-11-01 01:00:00', '2026-11-01 01:30:00', '2026-11-01 02:00:00',
);
my @OFFSET  = ( '2026-01-13T12:00:00Z', '2026-01-13T12:00:00+05:30', '2026-11-01T01:30:00-04:00' );
my %FILTERS = (
    ( map { my $kind = $_; ( $kind => sub { $E->$kind(@_) } ) } qw(eq ne gt gte lt lte) ),
    in        => sub { $E->in( $_[0], [ $_[1], '2026-01-14 00:00:00' ] ) },
    'not in'  => sub { $E->not( $E->in( $_[0], [ $_[1], '2026-01-14 00:00:00' ] ) ) },
    'a range' => sub { $E->all( $E->gte(@_), $E->lt( $_[0], '2026-11-01 12:00:00' ) ) },
    'an or'   => sub { $E->any( $E->lt(@_), $E->eq( 'id', 5 ) ) },
);

for my $kind (qw(sqlite duckdb postgresql mysql mariadb)) {
    subtest $kind => sub {
        my $dbh     = connect_to($kind) or plan skip_all => "no $kind";
        my $zoned   = $kind eq 'postgresql' || $kind eq 'duckdb';
        my $session = sub {
            $dbh->do( $kind eq 'duckdb' ? "SET TimeZone = '$_[0]'" : "SET TIME ZONE '$_[0]'" ) if $zoned;
        };
        my $seed = sub {
            my ($zone) = @_;
            $session->('UTC');
            $dbh->do('DELETE FROM gqi_visits');
            $dbh->do('INSERT INTO gqi_visits SELECT * FROM gqi_seed');
            $session->($zone);
        };
        my @table;
        my $create = sub {
            my ( $type, $text ) = @table = @_;
            $session->('UTC');
            for my $table (qw(gqi_visits gqi_seed)) {
                $dbh->do("DROP TABLE IF EXISTS $table");
                $dbh->do("CREATE TABLE $table (id INTEGER PRIMARY KEY, due $type NULL, epoch BIGINT, val INTEGER)");
            }
            my $id = 0;
            $dbh->do( 'INSERT INTO gqi_seed VALUES ' . join ', ',
                map { my $at = utc($_); $at =~ s/ (.*)/T$1Z/ if $text; ++$id; "($id, '$at', $_, 0)" } @EPOCHS );
            $dbh->do('INSERT INTO gqi_seed VALUES (999, NULL, NULL, 0)');
        };

        # DuckDB takes a guarded write only of rows that the command names.
        my @ids = ( 1 .. @EPOCHS, 999 );

        # Compares each way to guard a write with the query's own rows.
        my $checks = 0;
        my $same   = sub {
            my ( $name, $document, $session_zone, $default, $zone, $filter ) = @_;

            # A DuckDB in memory keeps the space of deleted rows.
            if ( $kind eq 'duckdb' && !( ++$checks % 10 ) ) {
                $dbh->disconnect;
                $dbh = connect_to($kind);
                $create->(@table);
            }
            my $engine = Selecto::Engine->new(
                adapter => Selecto->adapter( $kind => ( dbh => $dbh, $default ? ( default_timezone => $default ) : () ) ),
                domain  => Selecto::Domain->parse($document)
            );
            my $query = sub {
                my $query = $engine->query->select('id')->where($filter);
                return $zone ? $query->use_timezone($zone) : $query;
            };
            my $command = sub {
                my ($operation) = @_;
                return Selecto::Write::Command->new( operation => $operation, relation => 'gqi_visits',
                    assignments => $operation eq 'update' ? { val => 1 } : {}, predicate => $E->in( 'id', \@ids ), expected_count => undef );
            };
            $seed->($session_zone);
            my $ids  = sub { join ' ', sort { $a <=> $b } @_ };
            my $read = outcome( sub { $ids->( map { $_->[0] } @{ $engine->all( $query->() )->{rows} } ) } );
            my %ways = (
                update   => sub { $engine->execute_write( $engine->enforce_query( $command->('update'), $query->() ) ) },
                delete   => sub { $engine->execute_write( $engine->enforce_query( $command->('delete'), $query->() ) ) },
                captured => sub {
                    my $evidence = Selecto::QueryEnforcement->capture( $engine->domain, $query->() );
                    $session->( $session_zone eq 'UTC' ? 'Asia/Tokyo' : 'UTC' )
                      if $name =~ /\A(?:TIMESTAMPTZ|TIMESTAMP naive_utc)/;
                    $engine->execute_write( $engine->enforce_query_evidence( $command->('update'), $evidence ) );
                },
                portable => sub {
                    $engine->execute_write(
                        Selecto::Write::Operation->new($document)->update( { val => 1 } )->filter( [ 'id', 'in', \@ids ] )
                          ->expected_cardinality('many')->enforce_query( $query->() )
                          ->compile( storage_backend => $kind )->{command}
                    );
                },
            );
            my @wrong;
            for my $way ( sort keys %ways ) {
                $seed->($session_zone);
                my $changed = outcome(
                    sub {
                        $ways{$way}->();
                        $ids->( @{ $dbh->selectcol_arrayref(
                            'SELECT s.id FROM gqi_seed s LEFT JOIN gqi_visits v ON v.id = s.id WHERE v.id IS NULL OR v.val = 1') } );
                    }
                );
                push @wrong, "$way: $changed\n  read: $read" if $changed ne $read;
            }
            ok( !@wrong && $read =~ /\A[0-9 ]*\z/, $name ) or diag substr join( "\n", @wrong, $read ), 0, 600;
            return $read;
        };

        my @columns =
          $zoned              ? ( [ 'TIMESTAMPTZ', undef ], [ 'TIMESTAMP', undef ], [ 'TIMESTAMP', 'naive_utc' ] )
          : $kind eq 'sqlite' ? ( [ 'TEXT', undef ], [ 'TEXT', undef, 'with T and Z' ], [ 'TEXT', 'naive_utc' ] )
          :                     ( [ 'TIMESTAMP', undef ], [ 'DATETIME', undef ], [ 'DATETIME', 'naive_utc' ] );
        my @zones =
          $zoned
          ? ( [ 'America/Denver', undef, 'Asia/Tokyo' ], [ 'America/Denver', undef, undef ],
            [ 'UTC', undef, 'America/New_York' ], [ 'Asia/Tokyo', 'America/New_York', undef ],
            [ 'UTC', 'Asia/Tokyo', 'America/New_York' ] )
          : ( [ 'UTC', undef, undef ], [ 'UTC', undef, 'UTC' ] );
        for my $column (@columns) {
            my ( $type, $storage, $text ) = @$column;
            $create->( $type, $text );
            my $document = document($storage);
            for my $zones ( $type eq 'TIMESTAMP' && $zoned ? @zones[ 0, 3 ] : @zones ) {
                my ( $session_zone, $default, $zone ) = @$zones;
                my $name = join ' ', grep { defined } $type, $storage, $text, "session $session_zone",
                  $default && "default $default", $zone && "query $zone";
                for my $field (qw(due epoch)) {
                    next if $field eq 'epoch' && ( $storage || $type eq 'TIMESTAMP' );
                    for my $value ( @LOCAL, $kind eq 'sqlite' && $field eq 'due' ? () : @OFFSET ) {
                        my @kinds = $value =~ /\A2026-(?:01-13 12|11-01 01:30)/ ? sort keys %FILTERS : qw(gte lt);
                        $same->( "$name: $field $_ $value", $document, @$zones, $FILTERS{$_}->( $field, $value ) ) for @kinds;
                    }
                    $same->( "$name: $field $_", $document, @$zones, $E->$_($field) ) for qw(is_null not_null);
                }
            }
        }

        my $first = sub { ( split / /, $_[0] )[0] };
        if ($zoned) {

            # What these zones mean, so that read and write are not wrong alike.
            $create->('TIMESTAMPTZ');
            my %start = ( 'Asia/Tokyo' => '2026-01-13T09:00:00', 'America/New_York' => '2026-01-12T19:00:00' );
            for my $zone ( sort keys %start ) {
                my $read = $same->( "noon less three in $zone", document(), 'UTC', undef, $zone, $E->gt( 'due', $start{$zone} ) );
                is( $first->($read), 2, "$start{$zone} in $zone is midnight UTC" );
            }

            # The zone of two guards of one write is each query's own.
            my $engine = Selecto::Engine->new( adapter => Selecto->adapter( $kind => ( dbh => $dbh ) ), domain => Selecto::Domain->parse( document() ) );
            my @queries = (
                $engine->query->where( $E->gte( 'due', '2026-01-13 09:00:00' ) )->use_timezone('Asia/Tokyo'),
                $engine->query->where( $E->lte( 'due', '2026-01-12 22:00:00' ) )->use_timezone('America/New_York'),
            );
            my $operation = Selecto::Write::Operation->new( document() )->update( { val => 1 } )->filter( [ 'id', 'in', \@ids ] )->expected_cardinality('many');
            my $command = Selecto::Write::Command->new( operation => 'update', relation => 'gqi_visits', assignments => { val => 1 }, predicate => $E->in( 'id', \@ids ), expected_count => undef );
            $operation = $operation->enforce_query($_) for @queries;
            $command = $engine->enforce_query( $command, $_ ) for @queries;
            my %twice = ( portable => $operation->compile( storage_backend => $kind )->{command}, engine => $command );
            for my $way ( sort keys %twice ) {
                $seed->('UTC');
                $engine->execute_write( $twice{$way} );
                is( join( ' ', sort { $a <=> $b } @{ $dbh->selectcol_arrayref('SELECT id FROM gqi_visits WHERE val = 1') } ), '1 2', "$way: two guards, two zones" );
            }
        }
        else {
            my $engine = Selecto::Engine->new( adapter => Selecto->adapter( $kind => ( dbh => $dbh ) ), domain => Selecto::Domain->parse( document() ) );
            my $command = Selecto::Write::Command->new( operation => 'delete', relation => 'gqi_visits', assignments => {}, predicate => $E->in( 'id', \@ids ), expected_count => undef );
            for my $filter ( $E->gte( 'due', '2026-01-13' ), $E->is_null('due') ) {
                my $query = $engine->query->where($filter)->use_timezone('Asia/Tokyo');
                is( outcome( sub { $engine->enforce_query( $command, $query ) } ), 'unsupported_feature', 'a zone that the reads refuse is refused' );
            }
        }
        if ( $kind eq 'sqlite' ) {

            # A read of SQLite may compare text with a T or an offset as it is
            # with DATETIME(due), and miss rows of its day. The write takes it
            # for the time that it names.
            for my $text ( undef, 'with T and Z' ) {
                $create->( 'TEXT', $text );
                for my $value ( '2026-01-13T12:00:00Z', '2026-01-13T12:00:00', '2026-01-13T17:30:00+05:30', '2026-01-13 12:00:00' ) {
                    $seed->('UTC');
                    my $engine = Selecto::Engine->new( adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ), domain => Selecto::Domain->parse( document() ) );
                    $engine->execute_write( $engine->enforce_query(
                            Selecto::Write::Command->new( operation => 'update', relation => 'gqi_visits', assignments => { val => 1 }, predicate => $E->in( 'id', \@ids ), expected_count => undef ),
                            $engine->query->where( $E->gte( 'due', $value ) ) ) );
                    is( $dbh->selectrow_array('SELECT MIN(id) FROM gqi_visits WHERE val = 1'), 5, "$value is noon" );
                }
            }
        }
        $dbh->do("DROP TABLE IF EXISTS $_") for qw(gqi_visits gqi_seed);
        $dbh->disconnect;
    };
}

subtest 'a query without an engine' => sub {
    my $domain = Selecto::Domain->parse( document() );
    my $query  = Selecto::Query->new->use_timezone('Asia/Tokyo');
    my $local  = $query->where( $E->gte( 'due', '2026-01-13 09:00:00' ) );
    ok( !eval { Selecto::QueryEnforcement->capture( $domain, $local ); 1 }, 'no adapter says what the zone makes of its time' );
    is( $@->code, 'query_enforcement_unsupported_query', 'its code' );
    is_deeply( $@->details, { part => 'timezone', name => 'Asia/Tokyo' }, 'its details' );
    my $instant = $E->gte( 'due', '2026-01-13T00:00:00Z' );
    ok( Selecto::QueryEnforcement->capture( $domain, $query->where($instant) ), 'a time with an offset needs no zone' );
};

subtest 'a filter without times' => sub {
    my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1 } );
    my $plain  = $E->all( $E->eq( 'id', 1 ), $E->not( $E->eq( 'val', 2 ) ) );
    my $engine = Selecto::Engine->new( adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ), domain => Selecto::Domain->parse( document() ) );
    my $query  = $engine->query->where($plain);
    my ($read) = Selecto::QueryEnforcement::as_read( $engine->domain, $query, undef, $plain );
    is( refaddr($read), refaddr($plain), 'stays the same object' );
};

done_testing;
