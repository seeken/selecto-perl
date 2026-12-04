package Selecto::AsOf;

use 5.034;
use strict;
use warnings;
use DateTime              ();
use Selecto::Error        ();
use Selecto::DateShortcut ();

my @TOKENS = qw(yesterday end_of_last_week end_of_last_month
  end_of_last_quarter end_of_last_year);
my %TOKENS = map { $_ => 1 } @TOKENS;

sub tokens { return [@TOKENS]; }

sub is_token {
    my ( $class, $value ) = @_;
    return defined($value) && !ref($value) && exists $TOKENS{$value};
}

# ISO calendar dates, full timestamps and the closed token set. Never pass
# unchecked text to a database parser (which may normalize bad dates).
sub validate {
    my ( $class, $value ) = @_;
    return "$value" if $class->is_token($value);
    $class->_parse($value);
    return "$value";
}

# Resolve once at the read boundary, then carry the date through every branch.
# The optional clock is trusted host input, never a request member. A dated
# clock (as supplied by older hosts) already names its local calendar day.
sub resolve {
    my ( $class, $value, $timezone, $clock ) = @_;
    $class->validate($value);
    return "$value" unless $class->is_token($value);
    my ( $now, $is_date ) = $class->_parse( $clock // $class->_now );
    $now->set_time_zone( $timezone // 'UTC' ) unless $is_date;
    my ($day) = $class->_parse( $now->ymd );
    if ( $value eq 'end_of_last_week' ) {
        $day->subtract( days => $day->day_of_week );
    }
    else {
        $day->set( day   => 1 ) unless $value eq 'yesterday';
        $day->set( month => 1 + 3 * int( ( $day->month - 1 ) / 3 ) )
          if $value eq 'end_of_last_quarter';
        $day->set( month => 1 ) if $value eq 'end_of_last_year';
        $day->subtract( days => 1 );
    }
    return $class->validate( $day->ymd );
}

sub _now { return DateTime->now( time_zone => 'UTC' )->iso8601 . 'Z'; }

sub _parse {
    my ( $class, $value ) = @_;
    my $bad = sub {
        Selecto::Error->throw( 'invalid_query',
'as_of must be a valid ISO date (YYYY-MM-DD) or timestamp (YYYY-MM-DDTHH:MM:SS, optional Z or +/-HH:MM), or supported symbolic token'
        );
    };
    $bad->() if !defined($value) || ref($value) || length($value) > 45;
    $bad->()
      unless "$value" =~
/\A(\d{4}-\d{2}-\d{2})(?:T(\d{2}):(\d{2}):(\d{2})(\.\d{1,9})?(Z|[+-]\d{2}:\d{2})?)?\z/;
    my ( $date, $hour, $minute, $second, $fraction, $zone ) =
      ( $1, $2, $3, $4, $5, $6 );
    $bad->()
      unless Selecto::DateShortcut->valid_date($date)
      && substr( $date, 0, 4 ) ne '0000';
    my $is_date = !defined $hour;
    my $offset  = 0;
    if ( defined($zone) && $zone ne 'Z' ) {
        my ( $sign, $h, $m ) = $zone =~ /([+-])(\d{2}):(\d{2})/;
        $bad->() if $h > 23 || $m > 59;
        $offset = ( $h * 60 + $m ) * 60 * ( $sign eq '-' ? -1 : 1 );
    }
    $bad->() if !$is_date && ( $hour > 23 || $minute > 59 || $second > 59 );
    my ( $year, $month, $day ) = split /-/, $date;
    my $dt = eval {
        DateTime->new(
            year       => $year,
            month      => $month,
            day        => $day,
            hour       => $hour   // 0,
            minute     => $minute // 0,
            second     => $second // 0,
            nanosecond => defined($fraction)
            ? int( $fraction * 1_000_000_000 + 0.5 )
            : 0,
            time_zone => 'UTC'
        );
    };
    $bad->() unless $dt;
    $dt->subtract( seconds => $offset ) if $offset;
    return ( $dt, $is_date, $fraction // '' );
}

sub date {
    my ( $class, $value, $timezone ) = @_;
    $value = $class->resolve( $value, $timezone ) if $class->is_token($value);
    my ( $dt, $is_date ) = $class->_parse($value);
    $dt->set_time_zone($timezone) if !$is_date && defined $timezone;
    return $dt->ymd;
}

sub timestamp {
    my ( $class, $value, $timezone ) = @_;
    $value = $class->resolve( $value, $timezone ) if $class->is_token($value);
    my ( $dt, $is_date, $fraction ) = $class->_parse($value);
    if ( $is_date && defined $timezone ) {
        ($dt) = $class->_parse(
            Selecto::DateShortcut->day_start_instant( $value, $timezone ) );
    }

    # UTC wall time also works on dialects with naive timestamp storage.
    return $dt->strftime('%Y-%m-%d %H:%M:%S') . $fraction . '+00:00';
}

1;

__END__

=head1 NAME

Selecto::AsOf - validated read clock values

=head1 DESCRIPTION

Read-clock admission and normalization for
L<Selecto::Query/as_of>. Date clocks retain their calendar day; timestamp
clocks normalize offsets to UTC and derive dates in the query timezone.
No system clock or database parser is used to validate input.

=head1 METHODS

C<tokens> returns a fresh array reference containing C<yesterday>,
C<end_of_last_week>, C<end_of_last_month>, C<end_of_last_quarter> and
C<end_of_last_year>. C<validate($value)> preserves an admitted ISO value or
token; C<is_token($value)> recognizes only the exact lowercase token set.

  my $date = Selecto::AsOf->resolve(
      'end_of_last_week', 'America/Los_Angeles', '2026-04-01T00:30:00Z');

C<resolve($value, $timezone, $trusted_clock)> returns an ISO input unchanged
or resolves a token to C<YYYY-MM-DD>. The optional trusted clock is an ISO
instant or host-provided local date; absent it, the application server's
current instant is used. This standalone helper defaults to UTC; read entry
points instead pass the effective timezone and the sampled or trusted date.
Weeks start Monday,
so the last week's end is the preceding Sunday. Other period ends are the
last day of the previous calendar month, quarter or year; yesterday is the
preceding calendar day. Resolve once before compiling a multi-part read
and carry the returned date through all branches.

C<date> and C<timestamp> also accept tokens, using the default host clock.
Pass an already resolved value when several conversions belong to one read.

=head1 COPYRIGHT AND LICENSE

Copyright (c) 2026 Chris Rohlfs. This is free software under the Artistic
License 2.0 (GPL Compatible).

=cut
