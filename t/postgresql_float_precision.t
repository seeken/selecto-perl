use 5.034;
use strict;
use warnings;
use B ();
use Test::More;
use JSON::PP ();
use Selecto::PostgreSQL ();

# DBD::Pg 3 fetches real and double precision cells as binary doubles (strtod
# of the server text). Their canonical value is the shortest decimal string
# that reads back as the same double: Perl's own "$value" stops at 15
# significant digits and used to lose the rest.

my $adapter = bless {}, 'Selecto::PostgreSQL';

# A double as DBD::Pg hands it over: a pure NV made from the server's text.
sub driver_double { my ($text) = @_; return unpack('d', pack('d', $text)) }

sub same_double { return pack('d', 0 + $_[0]) eq pack('d', $_[1]) }

sub pure_string {
    my ($value) = @_;
    my $flags = B::svref_2object(\$value)->FLAGS;
    return ($flags & B::SVf_POK()) && !($flags & (B::SVp_IOK() | B::SVp_NOK())) ? 1 : 0;
}

subtest 'every double keeps all of its bits, as the shortest round-trip text' => sub {
    my @cases = (
        ['0.30000000000000004'     => '0.30000000000000004'],
        ['0.1'                     => '0.1'],
        ['1.5'                     => '1.5'],
        ['100'                     => '100'],
        ['1e20'                    => '1e+20'],
        ['1e-7'                    => '1e-07'],
        ['1e15'                    => '1e+15'],
        ['1e16'                    => '1e+16'],
        ['123456.789'              => '123456.789'],
        ['9007199254740992'        => '9.007199254740992e+15'],
        ['9007199254740993'        => '9.007199254740992e+15'],    # nearest double is 2**53
        ['1234567890123456.7'      => '1.2345678901234568e+15'],
        ['1.7976931348623157e308'  => '1.7976931348623157e+308'],
        ['-1.7976931348623157e308' => '-1.7976931348623157e+308'],
        ['2.2250738585072014e-308' => '2.2250738585072014e-308'],
        ['4.9e-324'                => '4.94065645841247e-324'],
        ['0.1000000000000000055511151231257827' => '0.1'],
        ['3.141592653589793'       => '3.141592653589793'],
        ['-2.718281828459045'      => '-2.718281828459045'],
        ['1152921504606846976'     => '1.152921504606847e+18'],
        ['-0'                      => '0'],
        ['0'                       => '0'],
        ['Infinity'                => 'Inf'],
        ['-Infinity'               => '-Inf'],
        ['NaN'                     => 'NaN'],
    );
    for my $case (@cases) {
        my ($server, $want) = @$case;
        for my $type (qw(float8 float4)) {
            my $got = $adapter->_decode(driver_double($server), $type);
            is($got, $want, "$type $server");
            ok(pure_string($got), "$type $server is a pure string (a JSON string)");
            ok(same_double($got, driver_double($server)), "$type $server reads back as the same double")
                unless $server =~ /NaN/ || $server eq '-0';    # -0 is canonically 0
        }
    }
};

subtest 'float4 cells, widened to doubles by the driver, keep the server text' => sub {
    # extra_float_digits >= 1 (the default since PostgreSQL 12) sends a real's
    # shortest text; 3 (older clients) sends nine significant digits.
    for my $server ('0.1', '3.4028235e+38', '1.4e-45', '16777216', '-7.25', '0.100000001', '1.17549435e-38') {
        my $got = $adapter->_decode(driver_double($server), 'float4');
        ok(same_double($got, driver_double($server)), "$server reads back exactly");
        is(0 + $got, 0 + $server, "$server numeric value");
        cmp_ok(length($got =~ s/e.*//r =~ tr/0-9//cdr), '<=', length($server =~ s/e.*//r =~ tr/0-9//cdr),
            "$server is written with no more digits than the server sent");
    }
};

subtest 'values Perl already wrote exactly are unchanged' => sub {
    for my $value (0.5, 1.5, 100, 1e10, 1e20, 123456.789, 0.1, 2.5e-5, -3.25, 1e-300, 7, -42) {
        my $previous = "$value";
        $previous =~ s/(\.\d*?)0+\z/$1/;
        $previous =~ s/\.\z//;
        is($adapter->_decode($value, 'float8'), $previous, "$value as before");
    }
};

subtest 'driver text (not a number) is only trimmed, as before' => sub {
    is($adapter->_decode('0.10000', 'float8'), '0.1', 'trailing zeros');
    is($adapter->_decode('-1.0', 'float8'), '-1', 'trailing point');
    is($adapter->_decode('-0', 'float4'), '0', 'negative zero');
    is($adapter->_decode('0.30000000000000004', 'float8'), '0.30000000000000004', 'exact text kept');
    is($adapter->_decode('Infinity', 'float4'), 'Infinity', 'server infinity text');
    is($adapter->_decode('1.00000000000000000001', 'numeric'), '1.00000000000000000001', 'numeric text is untouched');
    is($adapter->_decode('12.500', 'numeric'), '12.5', 'numeric still trims');
};

subtest 'random doubles round-trip in both decode paths' => sub {
    srand(20261213);
    my (@rows, @expected, $bad);
    for (1 .. 20_000) {
        my $bits = pack('Q', (int(rand(2**32)) << 32) | int(rand(2**32)));
        my $value = unpack('d', $bits);
        next if $value != $value;
        my $text = $adapter->_decode($value, 'float8');
        $bad++ unless $value == 9**9**9 || $value == -9**9**9 || same_double($text, $value) || $value == 0;
        my ($mantissa) = $text =~ /\A-?([0-9.]+)/;
        my $digits = $mantissa =~ tr/0-9//cdr =~ s/\A0+//r =~ s/0+\z//r;
        $bad++ if length($digits) > 17;
        push @rows, [$value];
        push @expected, [$text];
    }
    ok(!$bad, 'every double reads back from at most 17 significant digits');
    $adapter->_decode_rows(\@rows, ['float8']);
    is_deeply(\@rows, \@expected, 'column-wise decode equals per-cell decode');
};

subtest 'canonical rows encode doubles as exact JSON strings' => sub {
    my @rows = ([0.1 + 0.2, 1.5, undef, 2**53 + 0.0]);
    $adapter->_decode_rows(\@rows, [qw(float8 float4 float8 float8)]);
    is(JSON::PP->new->canonical->encode($rows[0]), '["0.30000000000000004","1.5",null,"9.007199254740992e+15"]',
        'JSON strings with every digit');
};

subtest 'export scalars decode floats the same way' => sub {
    my $export = bless {_selecto_export_scalars => 1}, 'Selecto::PostgreSQL';
    is($export->_decode(0.1 + 0.2, 'float8'), '0.30000000000000004', 'export float8');
    my @rows = ([0.1 + 0.2]);
    $export->_decode_rows(\@rows, ['float8']);
    is($rows[0][0], '0.30000000000000004', 'export float8 column-wise');
};

subtest 'raw values are not decoded' => sub {
    my $raw = bless {_selecto_raw_values => 1}, 'Selecto::PostgreSQL';
    my $double = 0.1 + 0.2;
    my @rows = ([$double]);
    $raw->_decode_rows(\@rows, ['float8']);
    ok(same_double($rows[0][0], $double) && !pure_string($rows[0][0]), 'the driver NV is kept');
};

done_testing;
