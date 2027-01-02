package Selecto::Domain::V3::Decode;

use 5.034;
use strict;
use warnings;
no overloading;

use B                ();
use Cpanel::JSON::XS ();
use Digest::SHA      ();
use Encode           qw(encode encode_utf8);
use JSON::PP         ();
use Scalar::Util     qw(blessed reftype refaddr);
use Selecto::Error   ();

use constant MAX_BYTES  => 16_777_216;
use constant MAX_DEPTH  => 64;
use constant MAX_STRING => 65_536;

my $STR_DECODER = Cpanel::JSON::XS->new->allow_nonref(1)->utf8(0);
my $TREE_ENCODER =
  Cpanel::JSON::XS->new->utf8(1)->allow_nonref(1)->canonical(1);

sub is_bool {
    my ($value) = @_;
    return 0 unless defined $value;
    my $ref = ref($value);
    return
         $ref eq 'JSON::PP::Boolean'
      || $ref eq 'Types::Serialiser::Boolean'
      || $ref eq 'JSON::XS::Boolean'
      || $ref eq 'Cpanel::JSON::XS::Boolean';
}

sub is_number {
    my ($value) = @_;
    return 0 if !defined($value) || defined( reftype($value) );
    my $flags = B::svref_2object( \$value )->FLAGS;
    return ( $flags & ( B::SVp_IOK() | B::SVp_NOK() ) )
      && !( $flags & B::SVp_POK() ) ? 1 : 0;
}

sub is_integer_sv {
    my ($value) = @_;
    return 0 if !defined($value) || defined( reftype($value) );
    my $flags = B::svref_2object( \$value )->FLAGS;
    return ( $flags & B::SVp_IOK() )
      && !( $flags & ( B::SVp_NOK() | B::SVp_POK() ) ) ? 1 : 0;
}

sub is_string {
    my ($value) = @_;
    return 0 if !defined($value) || defined( reftype($value) );
    my $flags = B::svref_2object( \$value )->FLAGS;
    return ( $flags & B::SVp_POK() ) ? 1 : 0;
}

sub is_finite_number {
    my ($value) = @_;
    return 0 unless is_number($value);
    return 0 if $value != $value || $value == 9**9**9 || $value == -9**9**9;
    return 1;
}

sub escape_pointer {
    my ($token) = @_;
    $token = "$token";
    $token =~ s/~/~0/g;
    $token =~ s!/!~1!g;
    return $token;
}

# Scan raw JSON text for duplicate keys in any object before decoding, and
# optionally collect JSON numbers outside /annotations that are not exact IEEE-754 doubles.
sub _scan_json {
    my ( $text, $check_doubles ) = @_;
    my @non_doubles;
    my @stack
      ; # entries: ['{', \%seen, $expect, $path] or ['[', $index, $expect, $path]
      # $expect for '{': 'key_or_end' | 'colon' | 'val' | 'comma_or_end' | 'key'
      # $expect for '[': 'val_or_end' | 'comma_or_end' | 'val'
    pos($text) = 0;
    my $len = length($text);

    while (1) {
        $text =~ /\G[ \t\r\n]*/gc;
        last if pos($text) >= $len;

        my $ch  = substr( $text, pos($text), 1 );
        my $top = @stack ? $stack[-1] : undef;

        if (   $top
            && $top->[0] eq '{'
            && ( $top->[2] eq 'key_or_end' || $top->[2] eq 'key' ) )
        {
            if ( $ch eq '}' ) {
                return \@non_doubles
                  if $top->[2] eq
                  'key';    # let JSON decoder reject trailing comma
                pop @stack;
                pos($text) += 1;
                if (@stack) {
                    $stack[-1][2] = 'comma_or_end';
                }
                next;
            }
            if ( $ch eq '"' ) {
                return \@non_doubles unless $text =~ /\G("(?:\\.|[^"\\])*")/gc;
                my $raw_key = $1;
                my $key;
                if ( index( $raw_key, '\\' ) >= 0 ) {
                    $key = eval { $STR_DECODER->decode($raw_key) };
                    return \@non_doubles if $@;
                }
                else {
                    $key = substr( $raw_key, 1, length($raw_key) - 2 );
                }
                if ( !$check_doubles && $top->[1]{$key}++ ) {
                    my $ptr = $top->[3] . '/' . escape_pointer($key);
                    Selecto::Error->throw(
                        'invalid_domain',
                        "$ptr stands there twice",
                        {
                            pointer => $ptr,
                            path    => [ grep { length } split m{/}, $ptr ]
                        }
                    );
                }
                $top->[4] = $key;
                $top->[2] = 'colon';
                next;
            }
            return \@non_doubles;    # malformed; let Cpanel::JSON::XS report it
        }

        if ( $top && $top->[0] eq '{' && $top->[2] eq 'colon' ) {
            return \@non_doubles unless $ch eq ':';
            pos($text) += 1;
            $top->[2] = 'val';
            next;
        }

        if ( $top && $top->[2] eq 'comma_or_end' ) {
            if ( $ch eq ',' ) {
                pos($text) += 1;
                if ( $top->[0] eq '{' ) {
                    $top->[2] = 'key';
                }
                else {
                    $top->[1]++;
                    $top->[2] = 'val';
                }
                next;
            }
            if (   ( $top->[0] eq '{' && $ch eq '}' )
                || ( $top->[0] eq '[' && $ch eq ']' ) )
            {
                pop @stack;
                pos($text) += 1;
                if (@stack) {
                    $stack[-1][2] = 'comma_or_end';
                }
                next;
            }
            return \@non_doubles;
        }

        if (   $top
            && $top->[0] eq '['
            && $top->[2] eq 'val_or_end'
            && $ch eq ']' )
        {
            pop @stack;
            pos($text) += 1;
            if (@stack) {
                $stack[-1][2] = 'comma_or_end';
            }
            next;
        }

        # Expecting a value (top-level, object value, or array element).
        my $val_path = '';
        if ($top) {
            $val_path =
                $top->[0] eq '{'
              ? $top->[3] . '/' . escape_pointer( $top->[4] )
              : $top->[3] . '/' . $top->[1];
        }

        if ( $ch eq '{' ) {
            pos($text) += 1;
            if ( !$check_doubles && @stack >= MAX_DEPTH ) {
                Selecto::Error->throw(
                    'invalid_domain',
                    'domain exceeds maximum nesting depth',
                    { pointer => '', path => [] }
                );
            }
            push @stack, [ '{', {}, 'key_or_end', $val_path, undef ];
            next;
        }
        if ( $ch eq '[' ) {
            pos($text) += 1;
            if ( !$check_doubles && @stack >= MAX_DEPTH ) {
                Selecto::Error->throw(
                    'invalid_domain',
                    'domain exceeds maximum nesting depth',
                    { pointer => '', path => [] }
                );
            }
            push @stack, [ '[', 0, 'val_or_end', $val_path ];
            next;
        }
        if ( $ch eq '"' ) {
            return \@non_doubles unless $text =~ /\G"(?:\\.|[^"\\])*"/gc;
            $top->[2] = 'comma_or_end' if $top;
            next;
        }
        if ( $text =~ /\G(?:true|false|null)/gc ) {
            $top->[2] = 'comma_or_end' if $top;
            next;
        }
        if ( $text =~
            /\G(-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?)/gc )
        {
            my $raw_num = $1;
            if (   $check_doubles
                && $val_path !~ m{\A/annotations(?:/|\z)}
                && !is_exact_double($raw_num) )
            {
                push @non_doubles, [ $val_path, $raw_num ];
            }
            $top->[2] = 'comma_or_end' if $top;
            next;
        }
        return \@non_doubles;    # malformed token; let JSON decoder fail
    }
    return \@non_doubles;
}

sub _check_duplicate_keys {
    my ($text) = @_;
    _scan_json( $text, 0 );
    return;
}

sub scan_non_doubles {
    my ( $class, $text ) = @_;
    return [] if !defined($text) || ref($text);
    return _scan_json( $text, 1 );
}

sub _norm_decimal_parts {
    my ($s) = @_;
    return
      unless defined($s)
      && $s =~ /\A(-?)(0|[1-9][0-9]*)(?:\.([0-9]+))?(?:[eE]([+-]?[0-9]+))?\z/;
    my ( $sign, $int, $frac, $exp ) =
      ( $1, $2, $3 // '', defined($4) ? $4 : '0' );
    my $all = $int . $frac;
    return ( '', '0', 0 ) if $all =~ /\A0+\z/;
    $all =~ s/\A0+//;
    my $tz = 0;
    if ( $all =~ s/(0+)\z// ) {
        $tz = length($1);
    }
    return if length($exp) > 10;
    my $e = ( 0 + $exp ) - length($frac) + $tz;
    return ( $sign, $all, $e );
}

sub is_exact_double {
    my ($raw_num) = @_;
    return 0 unless defined($raw_num) && !ref($raw_num);
    my $s = "$raw_num";
    return 0
      unless $s =~ /\A-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?\z/;
    my $d        = unpack( 'd', pack( 'd', 0.0 + $s ) );
    my $finite   = !( $d != $d || $d == 9**9**9 || $d == -9**9**9 );
    my ($digits) = split /[eE]/, $s, 2;
    return 1 if $finite && $d == 0 && $digits !~ /[1-9]/;
    return 0 unless $finite && $d != 0;
    my @p1 = _norm_decimal_parts($s);
    return 0 unless @p1 == 3;
    my $again = _jcs_float($d);
    my @p2    = _norm_decimal_parts($again);
    return 0 unless @p2 == 3;
    return ( $p1[0] eq $p2[0] && $p1[1] eq $p2[1] && $p1[2] == $p2[2] ) ? 1 : 0;
}

sub _check_tree {
    my ( $value, $measure_bytes ) = @_;
    my ( $bytes, %active, @path ) = (0);
    my $walk;
    $walk = sub {
        my ($node) = @_;
        # Container depth counts the root, just as for text input.
        if ( @path > MAX_DEPTH || ( @path == MAX_DEPTH &&
            ( ref($node) eq 'HASH' || ref($node) eq 'ARRAY' ) ) ) {
            Selecto::Error->throw(
                'invalid_domain',
                'domain exceeds maximum nesting depth',
                { pointer => '', path => [] }
            );
        }
        if ( !defined($node) ) {
            $bytes += 4 if $measure_bytes;
            return;
        }
        if ( is_bool($node) ) {
            $bytes += ( $$node ? 4 : 5 ) if $measure_bytes;
            return;
        }
        my $ref = ref($node);
        if ( !$ref ) {
            my $copy  = $node;
            my $flags = B::svref_2object( \$copy )->FLAGS;
            if ( ( $flags & B::SVp_POK() )
                && !( $flags & ( B::SVp_IOK() | B::SVp_NOK() ) ) )
            {
                if (   length($copy) > 16_384
                    && length( encode_utf8($copy) ) > MAX_STRING )
                {
                    Selecto::Error->throw(
                        'invalid_domain',
                        'domain string exceeds 65536 bytes',
                        { pointer => '', path => [] }
                    );
                }
                if ($measure_bytes) {
                    if ( ( $copy =~ tr/\x20\x21\x23-\x5b\x5d-\x7f//c ) == 0 ) {
                        $bytes += length($copy) + 2;
                    }
                    else {
                        $bytes += length( $TREE_ENCODER->encode($copy) );
                    }
                }
            }
            elsif ( is_number($copy) ) {
                if ( !is_finite_number($copy) ) {
                    Selecto::Error->throw(
                        'invalid_domain',
                        'domain contains non-finite number',
                        { pointer => '', path => [@path] }
                    );
                }
                $bytes += length( $TREE_ENCODER->encode($copy) )
                  if $measure_bytes;
            }
            else {
                # Dualvar or stringified scalar: check string byte length.
                if (   length("$copy") > 16_384
                    && length( encode_utf8("$copy") ) > MAX_STRING )
                {
                    Selecto::Error->throw(
                        'invalid_domain',
                        'domain string exceeds 65536 bytes',
                        { pointer => '', path => [] }
                    );
                }
                $bytes += length( $TREE_ENCODER->encode($copy) )
                  if $measure_bytes;
            }
            if ( $measure_bytes && $bytes > MAX_BYTES ) {
                Selecto::Error->throw(
                    'invalid_domain',
                    'domain exceeds 16777216 bytes',
                    { pointer => '', path => [] }
                );
            }
            return;
        }
        if ( defined( blessed($node) )
            || ( $ref ne 'HASH' && $ref ne 'ARRAY' ) )
        {
            Selecto::Error->throw(
                'invalid_domain',
                'domain must contain plain JSON values only',
                {
                    pointer =>
                      join( '', map { '/' . escape_pointer($_) } @path ),
                    path => [@path]
                }
            );
        }
        my $id = refaddr($node);
        if ( $active{$id} ) {
            Selecto::Error->throw(
                'invalid_domain',
                'domain contains a cyclic reference',
                {
                    pointer =>
                      join( '', map { '/' . escape_pointer($_) } @path ),
                    path => [@path]
                }
            );
        }
        $active{$id} = 1;
        my $count = $ref eq 'HASH' ? scalar( keys %$node ) : scalar(@$node);
        $bytes += 2 + ( $count ? $count - 1 : 0 ) if $measure_bytes;
        if ( $ref eq 'HASH' ) {
            for my $key ( sort keys %$node ) {
                if (   length($key) > 16_384
                    && length( encode_utf8($key) ) > MAX_STRING )
                {
                    Selecto::Error->throw(
                        'invalid_domain',
                        'domain object key exceeds 65536 bytes',
                        { pointer => '', path => [] }
                    );
                }
                if ($measure_bytes) {
                    if ( ( $key =~ tr/\x20\x21\x23-\x5b\x5d-\x7f//c ) == 0 ) {
                        $bytes += length($key) + 3;
                    }
                    else {
                        $bytes += length( $TREE_ENCODER->encode($key) ) + 1;
                    }
                }
                push @path, $key;
                $walk->( $node->{$key} );
                pop @path;
            }
        }
        else {
            for ( my $i = 0 ; $i < @$node ; ++$i ) {
                push @path, $i;
                $walk->( $node->[$i] );
                pop @path;
            }
        }
        delete $active{$id};
        if ( $measure_bytes && $bytes > MAX_BYTES ) {
            Selecto::Error->throw(
                'invalid_domain',
                'domain exceeds 16777216 bytes',
                { pointer => '', path => [] }
            );
        }
    };
    my $ok  = eval { $walk->($value); 1 };
    my $err = $@;
    undef $walk;
    die $err unless $ok;
}

sub decode {
    my ( $class, $input ) = @_;
    my $text_input = !ref($input);
    my $doc;
    if ($text_input) {
        Selecto::Error->throw(
            'invalid_domain',
            'domain JSON is malformed',
            { pointer => '', path => [] }
        ) unless defined $input;
        my $byte_len = length( encode_utf8($input) );
        if ( $byte_len > MAX_BYTES ) {
            Selecto::Error->throw(
                'invalid_domain',
                'domain exceeds 16777216 bytes',
                { pointer => '', path => [] }
            );
        }
        _check_duplicate_keys($input);
        my $ok = eval {
            $doc =
              Cpanel::JSON::XS->new->allow_nonref(0)
              ->utf8(0)
              ->max_depth( MAX_DEPTH + 1 )
              ->decode($input);
            1;
        };
        Selecto::Error->throw(
            'invalid_domain',
            'domain JSON is malformed',
            { pointer => '', path => [] }
        ) unless $ok;
    }
    else {
        $doc = $input;
    }
    _check_tree( $doc, !$text_input );
    Selecto::Error->throw(
        'invalid_domain',
        'domain must be an object',
        { pointer => '', path => [] }
    ) unless ref($doc) eq 'HASH';
    return $doc;
}

# Plain deep copy preserving exact Perl number vs string vs boolean flags.
sub copy {
    my ( $class, $value ) = @_;
    return _copy($value);
}

sub _copy {
    my ($value) = @_;
    return undef unless defined $value;
    if ( is_bool($value) ) {
        my $v = $$value ? 1 : 0;
        return bless \$v, 'JSON::PP::Boolean';
    }
    my $ref = ref($value);
    if ( !$ref ) {
        return "$value" unless is_number($value);
        return is_integer_sv($value)
          ? ( 0 + $value )
          : unpack( 'F', pack( 'F', $value ) );
    }
    return [ map { _copy($_) } @$value ] if $ref eq 'ARRAY';
    return { map { $_ => _copy( $value->{$_} ) } keys %$value }
      if $ref eq 'HASH';
    return $value;
}

# ------------------------------------------------------------------ RFC 8785 JCS

my %ESCAPE = (
    '"'  => '\\"',
    '\\' => '\\\\',
    "\b" => '\\b',
    "\f" => '\\f',
    "\n" => '\\n',
    "\r" => '\\r',
    "\t" => '\\t',
);

sub _jcs_float {
    my ($value) = @_;
    $value = unpack( 'd', pack( 'd', $value ) );
    die "JCS has no representation for NaN or Infinity\n"
      if $value != $value || $value == 9**9**9 || $value == -9**9**9;
    return '0' if $value == 0;
    my $abs = abs($value);
    my ( $digits, $exponent );
    for my $precision ( 1 .. 17 ) {
        my $text = sprintf( '%.*e', $precision - 1, $abs );
        next unless unpack( 'd', pack( 'd', $text + 0 ) ) == $abs;
        my ( $mantissa, $exp ) = $text =~ /\A([0-9.]+)e([-+][0-9]+)\z/
          or die "unexpected float form $text\n";
        ( $digits = $mantissa ) =~ s/\.//;
        $digits =~ s/0+\z//;
        $digits   = '0' if $digits eq '';
        $exponent = $exp + 1;
        last;
    }
    my $sign = $value < 0 ? '-' : '';
    my ( $k, $n ) = ( length($digits), $exponent );
    return $sign . $digits . ( '0' x ( $n - $k ) ) if $k <= $n && $n <= 21;
    return $sign . substr( $digits, 0, $n ) . '.' . substr( $digits, $n )
      if 0 < $n && $n <= 21;
    return $sign . '0.' . ( '0' x -$n ) . $digits if -6 < $n && $n <= 0;
    my $e = $n - 1;
    my $mantissa =
      substr( $digits, 0, 1 ) . ( $k > 1 ? '.' . substr( $digits, 1 ) : '' );
    return $sign . $mantissa . 'e' . ( $e >= 0 ? '+' : '-' ) . abs($e);
}

sub _jcs_number {
    my ($value) = @_;
    if ( is_integer_sv($value) ) {
        my $flags = B::svref_2object( \$value )->FLAGS;
        return ( $flags & B::SVf_IVisUV() )
          ? sprintf( '%u', $value )
          : sprintf( '%d', $value );
    }
    return _jcs_float($value);
}

sub _jcs_string {
    my ($value) = @_;
    ( my $text = "$value" ) =~
      s{(["\\\x00-\x1f])}{ $ESCAPE{$1} // sprintf('\\u%04x', ord($1)) }ge;
    return qq{"$text"};
}

sub _utf16 { return encode( 'UTF-16BE', $_[0] ) }

sub jcs {
    my ( $class, $value ) = @_;
    return _jcs($value);
}

sub _jcs {
    my ($value) = @_;
    return 'null' unless defined $value;
    if ( is_bool($value) ) { return $$value ? 'true' : 'false' }
    my $type = reftype($value);
    if ( !defined $type ) {
        return is_number($value) ? _jcs_number($value) : _jcs_string($value);
    }
    if ( $type eq 'ARRAY' ) {
        return '[' . join( ',', map { _jcs($_) } @$value ) . ']';
    }
    if ( $type eq 'HASH' ) {
        my @keys = sort { _utf16($a) cmp _utf16($b) } keys %$value;
        return '{'
          . join( ',',
            map { _jcs_string($_) . ':' . _jcs( $value->{$_} ) } @keys ) . '}';
    }
    die "not a JSON value\n";
}

# Domain v3 fingerprint: SHA-256 of RFC 8785 JCS without `annotations`, lowercase hex.
sub fingerprint {
    my ( $class, $document ) = @_;
    my %body = %$document;
    delete $body{annotations};
    my $json = eval { _jcs( \%body ) };
    Selecto::Error->throw(
        'invalid_domain',
        'domain fingerprint cannot represent submitted JSON',
        { pointer => '', path => [] }
    ) if $@;
    return Digest::SHA::sha256_hex( encode_utf8($json) );
}

1;
