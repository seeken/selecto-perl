use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Selecto;
use Selecto::Domain;
use Selecto::Engine;
use Selecto::Expression;

# Elapsed time from or to a date or a time without a zone depends on the zone of
# the query. MySQL and MariaDB refuse it in any zone other than UTC.
my @urls = grep { $ENV{ $_->[1] } }
  ( [ mysql => 'SELECTO_PERL_TEST_MYSQL_URL' ], [ mariadb => 'SELECTO_PERL_TEST_MARIADB_URL' ] );
plan skip_all => 'a MySQL or MariaDB URL is required' unless @urls;
plan skip_all => 'Selecto::Certification is not installed'
  unless eval { require Selecto::Certification; 1 };

my $E     = 'Selecto::Expression';
my $table = "selecto_elapsed_zone_$$";
my %type  = ( day => 'date', wall => 'naive_datetime', moment => 'utc_datetime' );
my @fields = map { ( "${_}_1", "${_}_2" ) } sort keys %type;
my $domain = Selecto::Domain->parse(
    {
        schema_version => 1,
        name           => 'Spans',
        source         => {
            source_table => $table,
            primary_key  => 'id',
            fields       => [ 'id', @fields, 'hours' ],
            columns      => {
                id => { type => 'integer' },
                ( map { ( $_ => { type => $type{ ( split /_/ )[0] } } ) } @fields ),
                hours => {
                    type     => 'decimal',
                    computed => { kind => 'temporal_delta', from => 'day_1', to => 'day_2', unit => 'hour' }
                },
            },
            associations => {}
        },
        schemas => {},
        joins   => {}
    }
);

for my $server (@urls) {
    my ( $name, $variable ) = @$server;
    subtest $name => sub {
        my $dbh = DBI->connect( Selecto::Certification::_connection_parts( $ENV{$variable}, $name ),
            { RaiseError => 1, PrintError => 0 } );
        $dbh->do("CREATE TABLE $table (id INTEGER PRIMARY KEY, day_1 DATE, day_2 DATE,
            wall_1 DATETIME, wall_2 DATETIME, moment_1 DATETIME, moment_2 DATETIME)");
        $dbh->do("INSERT INTO $table VALUES (1, '2026-03-08', '2026-03-09', '2026-03-08 00:00:00',
            '2026-03-09 00:00:00', '2026-03-08 07:00:00', '2026-03-09 06:00:00')");
        my $engine = Selecto::Engine->new( domain => $domain, adapter => Selecto->adapter( $name => ( dbh => $dbh ) ) );
        my $answer = sub {
            my ( $value, $zone ) = @_;
            my $value_of = eval {
                my $query = $engine->query->select( ref $value ? $E->value($value)->as('v') : $value );
                $query = $query->use_timezone($zone) if $zone;
                0 + $engine->all($query)->{rows}[0][0];
            };
            return $value_of // ( ref $@ ? $@->code : $@ );
        };
        my $between = sub { return [ $_[0], [ field => $_[1] ], [ field => $_[2] ] ] };

        for my $zone ( undef, 'UTC' ) {
            my $label = $zone // 'no zone';
            is $answer->( $between->( 'hours_between', 'day_1',    'day_2' ),    $zone ), 24,   "dates, $label";
            is $answer->( $between->( 'hours_between', 'wall_1',   'wall_2' ),   $zone ), 24,   "times without a zone, $label";
            is $answer->( $between->( 'hours_between', 'day_1',    'moment_2' ), $zone ), 30,   "a date and an instant, $label";
            is $answer->( $between->( 'hours_between', 'moment_1', 'moment_2' ), $zone ), 23,   "instants, $label";
            is $answer->( 'hours', $zone ), 24, "a computed column, $label";
        }
        my $zone = 'America/Denver';
        for my $function (qw(hours_between fractional_days_between)) {
            is $answer->( $between->( $function, @$_ ), $zone ), 'unsupported_feature', "$function of @$_ in $zone"
              for [qw(day_1 day_2)], [qw(wall_1 wall_2)], [qw(day_1 moment_2)], [qw(moment_1 wall_2)];
        }
        is $answer->( [ 'hours_between', [ 'temporal_coalesce', [ field => 'day_1' ], [ field => 'moment_1' ] ],
            [ field => 'moment_2' ] ], $zone ), 'unsupported_feature', 'a date inside another value';
        is $answer->( 'hours', $zone ), 'unsupported_feature', 'a computed column of two dates';
        is $answer->( $between->( 'hours_between', 'moment_1', 'moment_2' ), $zone ), 23,
          'instants are as far apart in every zone';
        is $answer->( $between->( 'days_between', 'day_1', 'day_2' ), $zone ), 1, 'the days from a date to a date';
        $dbh->do("DROP TABLE $table");
        $dbh->disconnect;
    };
}

done_testing;
