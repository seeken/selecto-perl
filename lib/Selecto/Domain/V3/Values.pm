package Selecto::Domain::V3::Values;

use 5.034;
use strict;
use warnings;
no overloading;

use DateTime                    ();
use Math::BigInt                ();
use Math::BigRat                ();
use MIME::Base64                ();
use Selecto::Domain::V3::Decode ();

# Largest whole number that every JSON reader keeps exactly (2^53 - 1).
use constant MAX_EXACT => 9_007_199_254_740_991;

my $DECIMAL_TEXT = qr/\A-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?\z/;
my $UUID_TEXT    = qr/\A[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}\z/;
my $TIME_TEXT    = qr/\A([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.[0-9]{1,6})?\z/;
my $ZONE_TEXT    = qr/\A(.*)(Z|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])\z/;
my $EXPONENT     = qr/[eE][+-]?0*([0-9]*)\z/;

my %SHORTCUTS = map { $_ => 1 } qw(
  today yesterday tomorrow this_week last_week next_week this_month last_month next_month
  mtd mtd_all_years this_quarter last_quarter next_quarter qtd qtd_all_years this_year last_year next_year ytd
  ytd_all_years last_7_days last_14_days last_30_days last_90_days last_3_months this_and_last_month
  this_and_last_year next_7_days next_30_days
);

my %NUMBERS = ( integer => 1, bigint => 1, decimal => 2, float => 3 );

sub is_number_type { return ( $NUMBERS{ $_[0] // '' } // 0 ) > 0 ? 1 : 0 }
sub is_text_type   { my $k = $_[0] // ''; return ( $k eq 'string' || $k eq 'citext' ) ? 1 : 0 }
sub is_day_type    { my $k = $_[0] // ''; return ( $k eq 'date' || $k =~ /_datetime\z/ ) ? 1 : 0 }
sub is_array_type  { my $k = $_[0] // ''; return ( index( $k, 'array' ) == 0 ) ? 1 : 0 }
sub is_json_type   { return ( ( $_[0] // '' ) eq 'json' ) ? 1 : 0 }

sub has_order {
    my ($k) = @_;
    $k //= '';
    return $k ne 'unknown' && !is_json_type($k) && !is_array_type($k) ? 1 : 0;
}

sub is_written {
    my ($k) = @_;
    return has_order($k) && ( $k // '' ) ne 'binary' ? 1 : 0;
}

sub key_kind {
    my ($k) = @_;
    $k //= '';
    return 'integer' if $k eq 'integer' || $k eq 'bigint';
    return $k;
}

sub stands_for {
    my ( $kind, $meant ) = @_;
    $kind  //= '';
    $meant //= '';
    return 1 if $kind eq '' || $meant eq '' || $kind eq $meant;
    return 1 if is_text_type($kind) && is_text_type($meant);
    return 1 if is_number_type($kind) && is_number_type($meant) && $NUMBERS{$kind} <= $NUMBERS{$meant};
    return 0;
}

sub taken_as {
    my ( $column, $kind ) = @_;
    $column //= '';
    $kind   //= '';
    return 1 if $kind eq 'unknown';
    return 1 if key_kind($column) eq key_kind($kind);
    return 1 if is_text_type($column) && is_text_type($kind);
    return 0;
}

sub kind_of {
    my ($col) = @_;
    return '' unless ref($col) eq 'HASH';
    my $t = defined( $col->{type} ) && !ref( $col->{type} ) ? "$col->{type}" : '';
    if ( $t eq 'array' ) {
        my $items = defined( $col->{items} ) && !ref( $col->{items} ) ? "$col->{items}" : '';
        return "array of $items";
    }
    return $t;
}

our %OPERATIONS = (
    add                     => { takes => \&is_number_type, what => 'numbers',                         gives => '' },
    subtract                => { takes => \&is_number_type, what => 'numbers',                         gives => '' },
    multiply                => { takes => \&is_number_type, what => 'numbers',                         gives => '' },
    round                   => { takes => sub { is_number_type( $_[0] ) && $_[0] ne 'float' },
                                 what => 'integer, bigint or decimal', gives => 'decimal' },
    divide                  => { takes => \&is_number_type, what => 'numbers',                         gives => 'decimal' },
    lower                   => { takes => \&is_text_type,   what => 'a text',                          gives => 'string' },
    upper                   => { takes => \&is_text_type,   what => 'a text',                          gives => 'string' },
    concat                  => { takes => \&is_written,     what => 'what has one form as a text',     gives => 'string' },
    cast                    => { takes => \&is_written,     what => 'what has one form as a text',     gives => '' },
    days_between            => { takes => \&is_day_type,    what => 'dates, with a time or without',   gives => 'integer' },
    hours_between           => { takes => \&is_day_type,    what => 'dates, with a time or without',   gives => 'decimal' },
    fractional_days_between => { takes => \&is_day_type,    what => 'dates, with a time or without',   gives => 'decimal' },
    bucket                  => { takes => \&is_number_type, what => 'a number',                        gives => 'string' },
    count                   => { takes => undef,            what => '',                                gives => 'bigint' },
    count_distinct          => { takes => \&has_order,      what => 'a type that has an order',        gives => 'bigint' },
    min                     => { takes => \&has_order,      what => 'a type that has an order',        gives => '' },
    max                     => { takes => \&has_order,      what => 'a type that has an order',        gives => '' },
    sum                     => { takes => \&is_number_type, what => 'numbers',                         gives => '' },
    avg                     => { takes => \&is_number_type, what => 'numbers',                         gives => '' },
    starts_with             => { takes => \&is_text_type,   what => 'a text',                          gives => '' },
    ends_with               => { takes => \&is_text_type,   what => 'a text',                          gives => '' },
    text_contains           => { takes => \&is_text_type,   what => 'a text',                          gives => '' },
    on                      => { takes => \&is_day_type,    what => 'a date, with a time or without',  gives => '' },
    date_shortcut           => { takes => \&is_day_type,    what => 'a date, with a time or without',  gives => '' },
    array_contains          => { takes => \&is_array_type,  what => 'an array',                        gives => '' },
    array_contained         => { takes => \&is_array_type,  what => 'an array',                        gives => '' },
    array_overlap           => { takes => \&is_array_type,  what => 'an array',                        gives => '' },
    json_contains           => { takes => \&is_json_type,   what => 'json',                            gives => '' },
);

our %UNITS = (
    day            => 'days_between',
    hour           => 'hours_between',
    fractional_day => 'fractional_days_between',
);

sub suits {
    my ( $word, $kind ) = @_;
    $word //= '';
    $kind //= '';
    ( my $base = $word ) =~ s/_ci\z//;
    my $op = $OPERATIONS{$base};
    if ( !$op || !$op->{takes} ) {
        return ( '', has_order($kind) );
    }
    return ( $op->{what}, ( $kind eq '' || $op->{takes}->($kind) ) ? 1 : 0 );
}

sub exact_rat {
    my ($word) = @_;
    return undef unless defined($word) && !ref($word);
    my $s = Selecto::Domain::V3::Decode::is_number($word)
      ? ( Selecto::Domain::V3::Decode::is_integer_sv($word)
          ? sprintf( '%d', $word )
          : Selecto::Domain::V3::Decode::_jcs_number($word) )
      : "$word";
    return undef if length($s) > 4096 || index( $s, '/' ) >= 0;
    if ( $s =~ $EXPONENT ) {
        return undef if length($1) > 3;
    }
    return undef unless $s =~ /\A[+-]?(?:[0-9]+(?:\.[0-9]+)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?\z/;
    my $r = eval { Math::BigRat->new($s) };
    return ( !$@ && defined($r) && !$r->is_nan && !$r->is_inf ) ? $r : undef;
}

sub less {
    my ( $left, $right ) = @_;
    return 0 if !defined($left) || !defined($right);
    my $x = exact_rat($left);
    my $y = exact_rat($right);
    return 0 unless defined($x) && defined($y);
    return $x->bcmp($y) < 0 ? 1 : 0;
}

sub day_valid {
    my ($word) = @_;
    return 0 unless defined($word) && $word =~ /\A([0-9]{4})-([0-9]{2})-([0-9]{2})\z/;
    my ( $y, $m, $d ) = ( 0 + $1, 0 + $2, 0 + $3 );
    return 0 if $y < 1 || $m < 1 || $m > 12 || $d < 1 || $d > 31;
    my $ok = eval { DateTime->new( year => $y, month => $m, day => $d ); 1 };
    return $ok ? 1 : 0;
}

sub moment_valid {
    my ($word) = @_;
    return 0 unless defined($word);
    my ( $d, $t ) = split /T/, $word, 2;
    return 0 unless defined($d) && defined($t);
    return day_valid($d) && $t =~ $TIME_TEXT ? 1 : 0;
}

sub is_period {
    my ($word) = @_;
    return 0 unless defined($word);
    my $len = length($word);
    return 0 unless $len == 4 || $len == 7 || $len == 10 || $len == 13 || $len == 16;
    my $whole = '0001-01-01T00:00:00';
    ( my $padded = $word ) =~ s/ /T/;
    $padded .= substr( $whole, $len );
    return moment_valid($padded);
}

sub trim_fraction {
    my ($word) = @_;
    if ( index( $word, '.' ) >= 0 ) {
        $word =~ s/0+\z//;
        $word =~ s/\.\z//;
    }
    return $word;
}

sub _parse_int64 {
    my ($word) = @_;
    return undef unless defined($word) && $word =~ /\A-?(?:0|[1-9][0-9]*)\z/;
    return undef if length($word) > 20;
    my $bi = Math::BigInt->new($word);
    return undef if $bi->is_nan;
    my $min = Math::BigInt->new('-9223372036854775808');
    my $max = Math::BigInt->new('9223372036854775807');
    return undef if $bi->bcmp($min) < 0 || $bi->bcmp($max) > 0;
    return $bi->bstr;
}

# Returns ($canonical_value, $error_message). Empty $error_message means valid.
sub written {
    my ( $kind, $value ) = @_;
    $kind //= '';
    my $is_bool   = Selecto::Domain::V3::Decode::is_bool($value);
    my $is_num    = !$is_bool && Selecto::Domain::V3::Decode::is_number($value);
    my $is_text   = !$is_bool && !ref($value) && defined($value) && !$is_num;
    my $word      = $is_text ? "$value" : '';

    my $whole = 0;
    my $whole_str;
    if ($is_num && Selecto::Domain::V3::Decode::is_finite_number($value)) {
        if ( Selecto::Domain::V3::Decode::is_integer_sv($value) ) {
            if ( abs($value) <= MAX_EXACT ) {
                $whole     = 1;
                $whole_str = sprintf( '%d', $value );
            }
        }
        else {
            my $r = exact_rat($value);
            if ( defined($r) && $r->is_int && abs($value) <= MAX_EXACT ) {
                $whole     = 1;
                $whole_str = $r->bstr;
            }
        }
    }

    if ( $kind eq '' ) {
        if ( ref($value) eq 'ARRAY' || ref($value) eq 'HASH' ) {
            return ( undef, 'a list or an object needs a type' );
        }
        if ( $is_num && !$whole ) {
            return ( undef, 'a number with a fraction, or beyond 2^53, needs a type' );
        }
        return ( $value, '' );
    }
    if ( $kind eq 'string' || $kind eq 'citext' ) {
        return $is_text ? ( $word, '' ) : ( undef, 'it is text' );
    }
    if ( $kind eq 'boolean' ) {
        return $is_bool ? ( ( $$value ? JSON::PP::true : JSON::PP::false ), '' ) : ( undef, 'it is true or false' );
    }
    if ( $kind eq 'integer' || $kind eq 'bigint' ) {
        return ( $whole_str, '' ) if $whole;
        if ($is_text) {
            my $large = _parse_int64($word);
            return ( $large, '' ) if defined $large;
        }
        return ( undef, 'it is a whole number of 64 bits, and beyond 2^53 it is written as text' );
    }
    if ( $kind eq 'decimal' ) {
        return ( $whole_str, '' ) if $whole;
        if ( $is_text && $word =~ $DECIMAL_TEXT ) {
            my $norm = trim_fraction($word);
            $norm = '0' if $norm eq '-0';
            return ( $norm, '' );
        }
        return ( undef, 'with a fraction it is written as text, such as "19.90"' );
    }
    if ( $kind eq 'float' || $kind eq 'epoch_datetime' ) {
        if ( $is_num && Selecto::Domain::V3::Decode::is_finite_number($value) ) {
            return ( Selecto::Domain::V3::Decode::_jcs_number($value), '' );
        }
        return ( undef, 'it is a number' );
    }
    if ( $kind eq 'uuid' ) {
        return ( lc($word), '' ) if $is_text && $word =~ $UUID_TEXT;
        return ( undef, 'it is a UUID with hyphens' );
    }
    if ( $kind eq 'date' ) {
        return ( $word, '' ) if $is_text && day_valid($word);
        return ( undef, 'it is a day, such as "2026-12-26"' );
    }
    if ( $kind eq 'time' ) {
        return ( trim_fraction($word), '' ) if $is_text && $word =~ $TIME_TEXT;
        return ( undef, 'it is a time, such as "17:30:00", with at most six digits after the point' );
    }
    if ( $kind eq 'naive_datetime' ) {
        return ( trim_fraction($word), '' ) if $is_text && moment_valid($word);
        return ( undef, 'it is a day and a time without a zone, such as "2026-12-26T17:30:00", with at most six digits after the point' );
    }
    if ( $kind eq 'utc_datetime' ) {
        if ( $is_text && $word =~ $ZONE_TEXT ) {
            my ( $local, $zone ) = ( $1, $2 );
            if ( moment_valid($local) ) {
                my ( $d, $t ) = split /T/, $local, 2;
                my ( $y, $mo, $da ) = split /-/, $d;
                my ( $h, $mi, $sec_part ) = split /:/, $t;
                my ( $s, $frac ) = split /\./, $sec_part, 2;
                my $ns = defined($frac) ? 0 + ( $frac . ( '0' x ( 9 - length($frac) ) ) ) : 0;
                my $tz = $zone eq 'Z' ? 'UTC' : $zone;
                my $dt = eval {
                    my $obj = DateTime->new(
                        year       => 0 + $y,
                        month      => 0 + $mo,
                        day        => 0 + $da,
                        hour       => 0 + $h,
                        minute     => 0 + $mi,
                        second     => 0 + $s,
                        nanosecond => $ns,
                        time_zone  => $tz,
                    );
                    $obj->set_time_zone('UTC');
                    $obj;
                };
                if ( $dt && $dt->year >= 1 && $dt->year <= 9999 ) {
                    my $out = sprintf(
                        '%04d-%02d-%02dT%02d:%02d:%02d',
                        $dt->year, $dt->month, $dt->day, $dt->hour, $dt->minute, $dt->second
                    );
                    if ( $dt->nanosecond ) {
                        my $f = sprintf( '%09d', $dt->nanosecond );
                        $f =~ s/0+\z//;
                        $out .= ".$f";
                    }
                    return ( $out . 'Z', '' );
                }
            }
        }
        return ( undef, 'it is a day and a time with Z or an offset, such as "2026-12-26T17:30:00Z", with at most six digits after the point' );
    }
    if ( $kind eq 'binary' ) {
        if ( $is_text && $word !~ /[\r\n]/ && ( length($word) % 4 ) == 0 && $word =~ /\A(?:[A-Za-z0-9+\/]{4})*(?:[A-Za-z0-9+\/]{2}==|[A-Za-z0-9+\/]{3}=)?\z/ ) {
            my $decoded = MIME::Base64::decode_base64($word);
            my $reencoded = MIME::Base64::encode_base64( $decoded, '' );
            return ( $word, '' ) if $reencoded eq $word;
        }
        return ( undef, 'it is written in base64' );
    }
    if ( $kind eq 'date_shortcut' ) {
        return ( $word, '' ) if $is_text && $SHORTCUTS{$word};
        return ( undef, 'it is a word for a period, such as this_month' );
    }
    if ( $kind eq 'period' || $kind eq 'days' ) {
        if ( $is_text && is_period($word) && ( $kind eq 'period' || length($word) <= 10 ) ) {
            return ( $word, '' );
        }
        return ( undef, 'it is a year, a month or a day, such as "2026-12", and an hour or a minute only of a time' );
    }
    if ( $kind eq 'array' || $kind eq 'object' || $kind eq 'collection' ) {
        return ( undef, 'one value is no list or object' );
    }
    return ( $value, '' );    # json takes any value, unknown has its own refusal
}

sub keyed {
    my ( $kind, $key ) = @_;
    $kind //= '';
    if ( $kind eq 'boolean' && ( $key eq 'true' || $key eq 'false' ) ) {
        return $key eq 'true' ? JSON::PP::true : JSON::PP::false;
    }
    if ( $kind eq 'float' || $kind eq 'epoch_datetime' ) {
        return 0.0 + $key if $key =~ /\A-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?\z/;
    }
    return $key;
}

sub alike {
    my ( $kind, $left, $right ) = @_;
    my ( $a, $wa ) = written( $kind, $left );
    my ( $b, $wb ) = written( $kind, $right );
    return 0 if $wa ne '' || $wb ne '';
    return Selecto::Domain::V3::JSONSchema::_equal( $a, $b );
}

1;
