use strict;
use warnings;
use Test::More;
use DateTime;
use DBI;
use JSON::PP     ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Domain           ();
use Selecto::Engine           ();
use Selecto::Expression       ();
use Selecto::Write            ();
use Selecto::Write::Operation ();

# The filter of an update or a delete means what it means in a query: a time is
# read in the adapter's default zone, else in the connection's, unless it has an
# offset. The rows that are right are worked out here, not by the database, so
# that a read and a write are not wrong alike.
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

# Every third hour around 13 January, and the half hours around the end of
# summer time in Denver.
my @EPOCHS = ( ( map { 1768262400 + 3600 * 3 * $_ } -4 .. 12 ), ( map { 1793512800 + 1800 * $_ } 0 .. 10 ) );
my @IDS = 1 .. @EPOCHS;

sub utc { return DateTime->from_epoch( epoch => $_[0] )->strftime('%Y-%m-%d %H:%M:%S') }

# The instant that a text names in $zone.
sub instant {
    my ( $text, $zone ) = @_;
    my ( $year, $month, $day, $hour, $minute, undef, $offset ) =
      $text =~ /\A(\d+)-(\d+)-(\d+)(?:[T ](\d+):(\d+)(:\d+)?(Z|[+-]\d+:\d+)?)?\z/;
    $zone = $offset eq 'Z' ? 'UTC' : $offset =~ s/://r if $offset;
    return DateTime->new(
        year => $year, month => $month, day => $day, hour => $hour // 0, minute => $minute // 0, time_zone => $zone
    )->epoch;
}

sub document {
    my ( $storage, %also ) = @_;
    return {
        schema_version => 3,
        name => 'Visits',
        source => {
            source_table => 'wfi_visits',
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
                    write => ['insert', 'update'],
                    $storage ? ( storage => $storage ) : (),
                },
                epoch => {
                    type => 'epoch_datetime',
                    write => ['insert', 'update'],
                },
                val => {
                    type => 'integer',
                    write => ['insert', 'update'],
                },
            },
        },
        writes => {
            insert => {},
            update => { bulk => $yes, expected_cardinality => 'many' },
            delete => { bulk => $yes, expected_cardinality => 'many' },
        },
        %also,
    };
}

sub outcome {
    my ($run) = @_;
    my $result = eval { $run->() };
    return $result if defined $result;
    my $error = $@;
    return blessed($error) && $error->isa('Selecto::Error') ? $error->code : "died: $error";
}

my $LATER   = '2026-01-14 00:00:00';
my %FILTERS = (
    ( map { my $kind = $_; ( $kind => sub { $E->$kind(@_) } ) } qw(eq ne gt gte lt lte) ),
    in       => sub { $E->in( $_[0], [ $_[1], $LATER ] ) },
    'not in' => sub { $E->not( $E->in( $_[0], [ $_[1], $LATER ] ) ) },
    'not lt' => sub { $E->not( $E->lt(@_) ) },
    'a range' => sub { $E->all( $E->gte(@_), $E->lt( $_[0], $LATER ) ) },
);
my %RIGHT = (
    eq       => sub { $_[0] == $_[1] },
    ne       => sub { $_[0] != $_[1] },
    gt       => sub { $_[0] > $_[1] },
    gte      => sub { $_[0] >= $_[1] },
    lt       => sub { $_[0] < $_[1] },
    lte      => sub { $_[0] <= $_[1] },
    in       => sub { $_[0] == $_[1] || $_[0] == $_[2] },
    'not in' => sub { $_[0] != $_[1] && $_[0] != $_[2] },
    'not lt' => sub { $_[0] >= $_[1] },
    'a range' => sub { $_[0] >= $_[1] && $_[0] < $_[2] },
);

for my $kind (qw(sqlite duckdb postgresql mysql mariadb)) {
    subtest $kind => sub {
        my $dbh     = connect_to($kind) or plan skip_all => "no $kind";
        my $zoned   = $kind eq 'postgresql' || $kind eq 'duckdb';
        my $session = sub {
            $dbh->do( $kind eq 'duckdb' ? "SET TimeZone = '$_[0]'" : "SET TIME ZONE '$_[0]'" ) if $zoned;
        };
        my ( $type, $text );
        my $create = sub {
            $session->('UTC');
            $dbh->do('DROP TABLE IF EXISTS wfi_visits');
            $dbh->do("CREATE TABLE wfi_visits (id INTEGER PRIMARY KEY, due $type NULL, epoch BIGINT, val INTEGER)");
        };
        my $seeds = 0;
        my $seed  = sub {
            my ($zone) = @_;

            # A DuckDB in memory keeps the space of deleted rows.
            if ( $kind eq 'duckdb' && !( ++$seeds % 50 ) ) {
                $dbh->disconnect;
                $dbh = connect_to($kind);
                $create->();
            }
            $session->('UTC');
            $dbh->do('DELETE FROM wfi_visits');
            my $id = 0;
            $dbh->do( 'INSERT INTO wfi_visits VALUES ' . join ', ',
                map { my $at = utc($_); $at =~ s/ (.*)/T$1Z/ if $text; ++$id; "($id, '$at', $_, 0)" } @EPOCHS );
            $session->($zone);
        };
        my $adapter = sub {
            return Selecto->adapter( $kind => ( dbh => $dbh, $_[0] ? ( default_timezone => $_[0] ) : () ) );
        };
        my $command = sub {
            my ( $operation, %parts ) = @_;
            my $ids = $E->in( 'id', \@IDS );
            return Selecto::Write::Command->new(
                operation => $operation, relation => 'wfi_visits', expected_count => undef,
                assignments => $operation eq 'update' ? { val => 1 } : {},
                predicate   => $parts{filter} ? $E->all( $ids, $parts{filter} ) : $ids,
                scope_predicate => $parts{scope},
            );
        };
        my $changed = sub {
            my %same = map { ( $_ => 1 ) } @{ $dbh->selectcol_arrayref('SELECT id FROM wfi_visits WHERE val = 0') };
            return join ' ', grep { !$same{$_} } @IDS;
        };

        my @columns =
          $zoned              ? ( [ 'TIMESTAMPTZ', undef ], [ 'TIMESTAMP', undef ], [ 'TIMESTAMP', 'naive_utc' ] )
          : $kind eq 'sqlite' ? ( [ 'TEXT', undef ], [ 'TEXT', undef, 'with T and Z' ], [ 'TEXT', 'naive_utc' ] )
          :                     ( [ 'TIMESTAMP', undef ], [ 'DATETIME', undef ], [ 'DATETIME', 'naive_utc' ] );
        my @zones =
          $zoned
          ? ( ['UTC'], ['America/Denver'], ['Asia/Tokyo'], [ 'UTC', 'Asia/Tokyo' ], [ 'Asia/Tokyo', 'America/Denver' ] )
          : ( ['UTC'], [ 'UTC', 'UTC' ] );
        for my $column (@columns) {
            ( $type, my $storage, $text ) = @$column;
            $create->();
            for my $zones (@zones) {
                my ( $connection, $default ) = @$zones;

                # What a TIMESTAMP without a declared storage holds in another zone
                # is the database's to say; there a write is only like a query.
                my $open = $type eq 'TIMESTAMP' && $zoned && !$storage && $connection ne 'UTC';
                my $engine = sub {
                    my (%also) = @_;
                    return Selecto::Engine->new(
                        adapter => $adapter->($default),
                        domain  => Selecto::Domain->parse( document( $storage, %also ) )
                    );
                };
                my $check = sub {
                    my ( $field, $name, $value, @ways ) = @_;
                    my $filter = $FILTERS{$name}->( $field, $value );
                    my @bounds = map { instant( $_, $default // $connection ) } $value, $LATER;
                    my $right  = join ' ', grep { $RIGHT{$name}->( $EPOCHS[ $_ - 1 ], @bounds ) } @IDS;
                    my %ways   = (
                        query => sub {
                            return join ' ', sort { $a <=> $b }
                              map { $_->[0] } @{ $engine->()->all( $engine->()->query->select('id')->where($filter) )->{rows} };
                        },
                        limit => sub {
                            my $domain  = Selecto::Domain->parse( document($storage) )->with_required_predicate($filter);
                            my $limited = Selecto::Engine->new( adapter => $adapter->($default), domain => $domain );
                            return join ' ', sort { $a <=> $b } map { $_->[0] } @{ $limited->all( $limited->query->select('id') )->{rows} };
                        },
                        update => sub { $engine->()->execute_write( $command->( 'update', filter => $filter ) ) },
                        delete => sub { $engine->()->execute_write( $command->( 'delete', filter => $filter ) ) },
                        scope  => sub { $engine->()->execute_write( $command->( 'update', scope => $filter ) ) },
                        required => sub {
                            my $domain = Selecto::Domain->parse( document($storage) )->with_required_predicate($filter);
                            Selecto::Engine->new( adapter => $adapter->($default), domain => $domain )
                              ->execute_write( $command->('delete') );
                        },
                        fluent => sub {
                            $engine->()->write->update->assignments( { val => 1 } )
                              ->filter( $E->all( $E->in( 'id', \@IDS ), $filter ) )->expected_cardinality('many')->execute;
                        },
                        portable => sub {
                            $engine->()->execute_write(
                                Selecto::Write::Operation->new( document($storage) )->delete->filter( [ 'id', 'in', \@IDS ] )
                                  ->filter( [ $field, $name, $value ] )->expected_cardinality('many')
                                  ->compile( storage_backend => $kind )->{command}
                            );
                        },
                    );
                    my @wrong;
                    if ($open) {
                        $seed->($connection);
                        ( $right, @ways ) = ( $ways{query}->(), grep { $_ ne 'limit' } @ways );
                    }
                    for my $way (@ways) {
                        $seed->($connection);
                        my $ids = outcome( sub { my $result = $ways{$way}->(); ref($result) ? $changed->() : $result } );
                        push @wrong, "$way: $ids" if $ids ne $right;
                    }
                    ok( !@wrong, join ' ', grep { defined } $type, $storage, $text, $connection, $default && "default $default", $field, $name, $value )
                      or diag join "\n", "right: $right", @wrong;
                };
                for my $value ( '2026-01-13 12:00:00', '2026-01-13T21:00:00+09:00' ) {
                    $check->( 'due', $_, $value, 'query', 'limit', 'update', 'delete', 'required', 'fluent', $kind eq 'duckdb' ? () : 'scope' ) for $value =~ /Z|\+/ ? ( 'eq', 'lt', 'gte', 'not in' ) : sort keys %FILTERS;
                    $check->( 'due', $_, $value, 'portable' ) for qw(eq lt gte);
                }
                for my $value ( '2026-01-13', '2026-01-13T12:00', '2026-01-13T12:00:00', '2026-01-13T12:00:00Z', '2026-11-01 01:30:00', '2026-11-01T01:30:00-06:00' ) {
                    $check->( 'due', $_, $value, qw(query update) ) for qw(eq gt lte);
                }
                next if $open;
                $check->( 'epoch', $_, '2026-01-13 12:00:00', qw(query update delete) ) for qw(eq lt gte);
            }
        }

        # A value that a query refuses is refused, and nothing is written.
        $seed->('UTC');
        my $engine = Selecto::Engine->new( adapter => $adapter->(), domain => Selecto::Domain->parse( document( $columns[-1][1] ) ) );
        for my $value ( '2026-01-13+05:00', '2026-13-13 12:00:00', '2026-01-13T12:00:00 Asia/Tokyo' ) {
            my $filter = $E->lt( 'due', $value );
            is( outcome( sub { $engine->execute_write( $command->( 'delete', filter => $filter ) ) } ), 'invalid_query', "refused: $value" );
            is( outcome( sub { $engine->all( $engine->query->select('id')->where($filter) ) } ), 'invalid_query', 'as by a query' );
        }
        is( $changed->(), '', 'nothing is written' );

        # Governing a command again, after a preview or by a host, changes nothing.
        my $written = $command->( 'update', filter => $E->lt( 'due', '2026-01-13T21:00:00+09:00' ) );
        my $first   = $engine->preview_write( $engine->governed_write($written) )->{statement};
        is_deeply( $first, $engine->preview_write($written)->{statement}, 'governed twice' );

        if ( $kind eq 'sqlite' ) {
            my $a = $engine->adapter;
            is( $a->_stored_instant( { type => 'utc_datetime' }, '2026-01-13T12:00:00.000Z' ),
                '2026-01-13 12:00:00', 'sqlite drops all-zero fractional seconds' );
            is( $a->_stored_instant( { type => 'utc_datetime' }, '2026-01-13T12:00:00.500Z' ),
                '2026-01-13 12:00:00.5', 'sqlite trims trailing zeros on fractional seconds' );
            is( $a->_stored_instant( { type => 'utc_datetime' }, '2026-01-13T12:00:00.050Z' ),
                '2026-01-13 12:00:00.05', 'sqlite preserves significant fractional digits' );
        }

        # A batch, and a graph with the filter on its root and on its child.
        # Root 9 is of noon, root 10 and child 900 are of 15:00 in UTC.
        my $noon  = $E->lte( 'due', '2026-01-13T21:00:00+09:00' );
        my $one   = sub {
            my ( $relation, $id ) = @_;
            return Selecto::Write::Command->new( operation => 'update', relation => $relation, expected_count => 1,
                assignments => { val => 1 }, predicate => $E->all( $E->eq( 'id', $id ), $noon ) );
        };
        my $batch = sub { $engine->execute_batch( Selecto::Write::Batch->new( map { $one->( 'wfi_visits', $_ ) } @_ ) ) };
        ok( ref( outcome( sub { $batch->( 8, 9 ) } ) ), 'a batch within the filter' );
        is( outcome( sub { $batch->( 8, 10 ) } ), 'cardinality_mismatch', 'and one that leaves it' );
        if ( $kind ne 'duckdb' ) {
            $dbh->do('DROP TABLE IF EXISTS wfi_notes');
            $dbh->do("CREATE TABLE wfi_notes (id INTEGER PRIMARY KEY, visit_id INTEGER, due $type NULL, val INTEGER)");
            my $at = utc( $EPOCHS[9] );
            $at =~ s/ (.*)/T$1Z/ if $text;
            $dbh->do("INSERT INTO wfi_notes VALUES (900, 9, '$at', 0)");
            my $root  = document( $columns[-1][1] );
            delete $root->{writes}{update}{expected_cardinality};
            $root->{source}{associations}{notes} = {
                to => {
                    source_table => 'wfi_notes',
                    rows         => 'shared',
                    primary_key  => 'id',
                    field_order  => [qw(id visit_id due val)],
                    columns      => {
                        id       => { type => 'integer' },
                        visit_id => { type => 'integer' },
                        due      => { type => 'utc_datetime', write => ['update'], ( $columns[-1][1] ? ( storage => $columns[-1][1] ) : () ) },
                        val      => { type => 'integer', write => ['update'] },
                    },
                },
                on          => { id => 'visit_id' },
                join        => 'left',
                cardinality => 'many',
                owned       => $yes,
                write       => ['update'],
            };
            my $graphs = Selecto::Engine->new( adapter => $adapter->(), domain => Selecto::Domain->parse($root) );
            my $graph  = sub {
                my ($id) = @_;
                my $note = Selecto::Write::Command->new( operation => 'update', relation => 'wfi_notes', expected_count => 1,
                    assignments => { val => 1 }, predicate => $E->all( $E->eq( 'id', 900 ), $_[1] ) );
                return $graphs->execute_graph( Selecto::Write::Graph->new( nodes => [
                    { id => 'visit', command => $one->( 'wfi_visits', $id ) },
                    { id => 'note', command => $note, bindings => [ { from => 'visit', key => 'id', field => 'visit_id' } ] },
                ] ) );
            };
            my $later = $E->lte( 'due', '2026-01-14T00:00:00+09:00' );
            ok( ref( outcome( sub { $graph->( 9, $later ) } ) ), 'a graph within both filters' );
            is( outcome( sub { $graph->( 9, $noon ) } ), 'cardinality_mismatch', 'its child leaves one' );
            is( outcome( sub { $graph->( 10, $later ) } ), 'cardinality_mismatch', 'its root leaves one' );
            $dbh->do('DROP TABLE wfi_notes');
        }
        $dbh->do('DROP TABLE IF EXISTS wfi_visits');
        $dbh->disconnect;
    };
}

done_testing;
