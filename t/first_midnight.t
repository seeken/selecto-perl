use 5.034;
use strict;
use warnings;
use Test::More;
use Mojo::URL;
use Selecto;
use Selecto::DateShortcut;

# Clocks in Havana went back at 01:00 on 2 November 2025, so that day had two
# midnights: 04:00Z and 05:00Z. It started at the first and lasted 25 hours.
is( Selecto::DateShortcut->first_midnight( '2025-11-02', 'America/Havana' ),
    '2025-11-02T04:00:00Z', 'a repeated midnight' );
is( Selecto::DateShortcut->first_midnight( $_->[1], $_->[0] ), undef, "$_->[0] $_->[1] needs no help" )
  for [ 'America/Havana', '2025-11-01' ], [ 'America/Havana', '2025-11-03' ],
  [ 'America/Havana', '2025-03-09' ], [ 'America/Denver',  '2025-11-02' ],
  [ 'Pacific/Apia',   '2011-12-30' ], [ 'Pacific/Apia', '2011-12-31' ],
  [ 'UTC', '2025-11-02' ], [ 'America/Havana', '2025-11-02 00:00:00' ],
  [ 'America/Havana', '2025-02-30' ];

my $E = 'Selecto::Expression';

sub engine {
    my ( $adapter, $zone ) = @_;
    my %delta = ( type => 'decimal' );
    my $between = sub {
        my ( $from, $to, $unit ) = @_;
        return { %delta, computed => { kind => 'temporal_delta', from => $from, to => $to, unit => $unit } };
    };
    my $domain = Selecto::Domain->parse(
        {
            schema_version => 3,
            name => 'Spans',
            source => {
                source_table => 'first_midnight_spans',
                rows => 'shared',
                primary_key => 'id',
                field_order => [qw(id starts ends wall moment hours fraction past)],
                columns => {
                    id => {
                        type => 'integer',
                    },
                    starts => {
                        type => 'date',
                    },
                    ends => {
                        type => 'date',
                    },
                    wall => {
                        type => 'naive_datetime',
                    },
                    moment => {
                        type => 'utc_datetime',
                    },
                    hours => $between->( 'starts', 'ends',   'hour' ),
                    fraction => $between->( 'starts', 'ends',   'fractional_day' ),
                    past => $between->( 'starts', 'moment', 'hour' ),
                },
            },
        }
    );
    return Selecto::Engine->new( domain => $domain, adapter => $adapter );
}

sub rows {
    my ( $engine, $query, $zone ) = @_;
    my $rows = eval { $engine->all( $query->use_timezone($zone)->order_by('id') )->{rows} };
    return ref($@) ? $@->code . ' ' . $@->message : "$@" unless $rows;
    return join ' ', map { join ',', map { defined ? 0 + $_ : 'null' } @$_ } @$rows;
}

for my $backend (qw(postgresql duckdb)) {
    subtest $backend => sub {
        my $driver = { postgresql => 'Pg', duckdb => 'DuckDB' }->{$backend};
        eval "require DBD::$driver; 1" or plan skip_all => "DBD::$driver is not installed";
        my $dbh;
        if ( $backend eq 'postgresql' ) {
            my $url = $ENV{SELECTO_PERL_TEST_POSTGRES_URL}
              or plan skip_all => 'SELECTO_PERL_TEST_POSTGRES_URL is not set';
            my $u = Mojo::URL->new($url);
            $dbh = DBI->connect( 'dbi:Pg:dbname=' . substr( $u->path, 1 ) . ';host=' . $u->host . ';port=' . $u->port,
                $u->username, $u->password, { RaiseError => 1, PrintError => 0 } );
        }
        else { $dbh = DBI->connect( 'dbi:DuckDB:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } ) }
        my $temp = $backend eq 'postgresql' ? 'TEMP ' : '';
        for my $session ( 'America/Denver', 'Asia/Tokyo' ) {
        $dbh->do( $temp ? "SET TIME ZONE '$session'" : "SET TimeZone = '$session'" );
        $dbh->do('DROP TABLE IF EXISTS first_midnight_spans');
        $dbh->do("CREATE ${temp}TABLE first_midnight_spans
            (id INTEGER, starts DATE, ends DATE, wall TIMESTAMP, moment TIMESTAMPTZ)");
        $dbh->do(q{INSERT INTO first_midnight_spans VALUES
            (1,'2025-11-01','2025-11-02','2025-11-02 00:30:00','2025-11-02T03:59:59Z'),
            (2,'2025-11-02','2025-11-03','2025-11-02 00:30:00','2025-11-02T04:30:00Z'),
            (3,'2025-11-03','2025-11-04','2025-11-02 00:30:00','2025-11-02T05:30:00Z'),
            (4,'2025-03-09','2025-03-10',NULL,NULL),
            (5,'2011-12-29','2011-12-31',NULL,NULL),
            (6,NULL,'2025-11-02',NULL,NULL)});
        my $engine = engine( Selecto->adapter( $backend => ( dbh => $dbh ) ) );
        my $q      = sub { $engine->query->select(@_) };

        is rows( $engine, $q->( 'id', 'hours' ), 'America/Havana' ),
          '1,24 2,25 3,24 4,23 5,48 6,null', 'hours of each day in Havana';
        like rows( $engine, $q->('fraction')->where( $E->eq( 'id', 2 ) ), 'America/Havana' ),
          qr/\A1\.0416/, 'a day of 25 hours as a fraction';
        is rows( $engine, $q->( 'id', 'hours' ), 'Pacific/Apia' ),
          '1,24 2,24 3,24 4,24 5,24 6,null', 'Samoa had no 30 December 2011';
        is rows( $engine, $q->( 'id', 'hours' ), 'America/Denver' ),
          '1,24 2,25 3,24 4,23 5,48 6,null', 'Denver changes its clock at two';
        is rows( $engine, $q->('past')->where( $E->eq( 'id', 2 ) ), 'America/Havana' ),
          '0.5', 'from the start of the day to an instant in its first hour';

        # A date beside an instant, as a value and as a column.
        my $day = sub {
            my ( $op, $value ) = @_;
            return rows( $engine, $q->('id')->where( $E->$op( 'moment', $value ) ), 'America/Havana' );
        };
        is $day->( gte => '2025-11-02' ), '2 3', 'at or after a day';
        is $day->( lt => '2025-11-02' ), '1', 'before a day';
        is $day->( gte => '2025-11-01' ), '1 2 3', 'at or after the day before';
        is $day->( gte => '2025-11-02 00:00:00' ), '3', 'a time of day is read as before';
        is rows( $engine, $q->('id')->where( $E->gte( 'moment', $E->field('starts') ) ), 'America/Havana' ),
          '1 2', 'an instant and a date column';
        }
        $dbh->disconnect;
    };
}

done_testing;
