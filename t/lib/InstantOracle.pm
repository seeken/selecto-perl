package InstantOracle;
use 5.034;
use strict;
use warnings;
use DateTime;
use DateTime::TimeZone;
use DBI;

# The rows and the meaning of times for t/instant_comparisons.t, worked out
# with DateTime and never by a database.

# Around noon on 10 June in UTC, Denver and Kolkata; the hour that repeats in
# Denver on 1 November; and the hour that it skips on 8 March.
our @AT = map { instant( $_, 'UTC' ) } (
    '2026-06-10 05:30:00', '2026-06-10 06:30:00', '2026-06-10 07:30:00', '2026-06-10 11:59:59',
    '2026-06-10 12:00:00', '2026-06-10 13:00:00', '2026-06-10 17:00:00', '2026-06-10 18:00:00',
    '2026-06-10 19:00:00', '2026-06-09 18:30:00', '2026-06-10 00:00:00', '2026-06-10 06:00:00',
    '2026-11-01 06:30:00', '2026-11-01 07:30:00', '2026-11-01 08:30:00', '2026-11-01 09:30:00',
    '2026-03-08 08:30:00', '2026-03-08 09:00:00', '2026-03-08 09:30:00', '2026-03-08 10:00:00',
);

our @VALUES = (
    '2026-06-10T12:00:00Z', '2026-06-10T12:00:00-06:00', '2026-06-10 17:30:00+05:30',
    '2026-06-10 12:00:00',  '2026-06-10T12:00',          '2026-06-10',
    '2026-11-01 01:30:00',  '2026-11-01T01:30:00-06:00', '2026-11-01T01:30:00-07:00',
    '2026-03-08 02:30:00',  '2026-03-08T09:30:00Z',
);

# The instant that a text names, read in $zone if it names none itself. An hour
# that repeats is its second one; one that was skipped goes by the time before.
sub instant { state %known; return $known{"@_"} //= _instant(@_); }

sub _instant {
    my ( $text, $zone ) = @_;
    my ( $year, $month, $day, $hour, $minute, $second, $offset ) =
      $text =~ /\A(\d+)-(\d+)-(\d+)(?:[T ](\d+):(\d+)(?::(\d+))?(Z|[+-]\d+:\d+)?)?\z/
      or die "not a time: $text";
    my %time = (
        year => $year, month => $month, day => $day,
        hour => $hour // 0, minute => $minute // 0, second => $second // 0
    );
    $zone = $offset eq 'Z' ? 'UTC' : $offset =~ s/://r if $offset;
    my $time = eval { DateTime->new( %time, time_zone => $zone ) };
    return $time->epoch if $time;
    my $before = DateTime->new( %time, time_zone => 'UTC' )->subtract( days => 1 );
    my $rule   = DateTime::TimeZone->new( name => $zone );
    return DateTime->new( %time, time_zone => 'UTC' )->epoch - $rule->offset_for_datetime($before);
}

sub shown {
    my ( $epoch, $zone ) = @_;
    state %known;
    return $known{"@_"} //= DateTime->from_epoch( epoch => $epoch, time_zone => $zone )->strftime('%Y-%m-%d %H:%M:%S');
}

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

1;
