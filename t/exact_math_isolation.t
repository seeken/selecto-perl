use 5.034;
use strict;
use warnings;
use Test::More;
use DBI;
use Math::BigInt ();
use Math::BigFloat ();
use Selecto;
use Selecto::ExactMath ();
use Selecto::Document::Integer ();
use Selecto::RowRevision ();
use Selecto::SQL ();
use Selecto::API::Explorer ();
use Selecto::API::NestedDetail ();
use Selecto::API::RemoteQuery ();
use Selecto::Action::Planner ();
use Selecto::Write::FieldValidators ();

# A host may set Math::BigInt / Math::BigFloat class-wide state (accuracy,
# precision, bignum's upgrade and downgrade, NaN traps). None of it may round,
# retype or refuse Selecto's exact values, and Selecto must hand the host's
# settings back unchanged.

# Runs $code under hostile host settings and checks they survive.
sub hostile {
    my ($code) = @_;
    local $Math::BigInt::accuracy    = 5;
    local $Math::BigFloat::accuracy  = 5;
    local $Math::BigInt::upgrade     = 'Math::BigFloat';
    local $Math::BigFloat::downgrade = 'Math::BigInt';
    local $Math::BigInt::_trap_nan   = 1;
    local $Math::BigFloat::_trap_nan = 1;
    my @result = $code->();
    is_deeply(
        [$Math::BigInt::accuracy, $Math::BigFloat::accuracy, $Math::BigInt::upgrade, $Math::BigFloat::downgrade,
            $Math::BigInt::_trap_nan, $Math::BigFloat::_trap_nan],
        [5, 5, 'Math::BigFloat', 'Math::BigInt', 1, 1], 'the host settings are back afterwards');
    return wantarray ? @result : $result[0];
}

# The same with precision instead of accuracy (they are mutually exclusive).
sub hostile_precision {
    my ($code) = @_;
    local $Math::BigInt::precision   = 3;
    local $Math::BigFloat::precision = -2;
    my @result = $code->();
    is_deeply([$Math::BigInt::precision, $Math::BigFloat::precision], [3, -2], 'host precision is back afterwards');
    return wantarray ? @result : $result[0];
}

subtest 'the hostile settings really do corrupt unguarded arithmetic' => sub {
    hostile(sub {
        is(Math::BigInt->new('9223372036854775807')->bstr, '9223400000000000000', 'accuracy rounds an int64');
        is(ref(Math::BigInt->new('1.5')), 'Math::BigFloat', 'upgrade retypes a fraction');
        ok(!eval { Math::BigInt->new('x'); 1 }, 'trap_nan dies');
    });
    hostile_precision(sub {
        is(Math::BigFloat->new('123.456789')->bstr, '123.46', 'precision rounds a decimal');
    });
};

subtest 'Selecto::ExactMath clears the settings for its scope only' => sub {
    hostile(sub {
        is(Selecto::ExactMath->decimal_text('9223372036854775807.000000000000000001'),
            '9223372036854775807.000000000000000001', 'decimal_text is exact');
        is(Selecto::ExactMath->decimal_text('1.5e3'), '1500', 'exponent expanded exactly');
        is(Selecto::ExactMath::run(sub { Math::BigInt->new('9223372036854775807')->bstr }),
            '9223372036854775807', 'run is exact');
        is_deeply([Selecto::ExactMath::run(sub { (@_, wantarray ? 'list' : 'scalar') }, 1, 2)],
            [1, 2, 'list'], 'arguments and list context pass through');
        is(scalar(Selecto::ExactMath::run(sub { wantarray ? 'list' : 'scalar' })), 'scalar', 'scalar context');
        ok(Selecto::ExactMath::run(sub { Math::BigInt->new('1.5')->is_nan }), 'no upgrade: a fraction is NaN');
        ok(!eval { Selecto::ExactMath::run(sub { die "inside\n" }); 1 }, 'a die propagates');
        is($@, "inside\n", 'with its error');
        is($Math::BigInt::accuracy, 5, 'and the settings are restored after a die');
        Selecto::ExactMath::run(sub {
            is($Math::BigInt::accuracy, undef, 'cleared inside');
            Selecto::ExactMath::run(sub { is($Math::BigFloat::accuracy, undef, 'nested scopes stay cleared') });
            is($Math::BigInt::upgrade, undef, 'still cleared after a nested scope');
        });
    });
    hostile_precision(sub {
        is(Selecto::ExactMath->decimal_text('123.456789'), '123.456789', 'decimal_text ignores precision');
    });
};

subtest 'signed 64-bit document integers' => sub {
    for my $run (\&hostile, \&hostile_precision) {
        $run->(sub {
            is(Selecto::Document::Integer->new('9223372036854775807')->value, '9223372036854775807', 'int64 max exact');
            is(Selecto::Document::Integer->new('-9223372036854775808')->value, '-9223372036854775808', 'int64 min exact');
            is(Selecto::Document::Integer->new('12345678901')->value, '12345678901', 'ordinary value exact');
            my $error = eval { Selecto::Document::Integer->new('9223372036854775808'); 1 } ? undef : $@;
            ok($error, 'one past max refused');
            is(ref($error) ? $error->code : undef, 'invalid_predicate_value', 'typed refusal');
        });
    }
};

subtest 'row revision tokens' => sub {
    my $spec = {columns => [qw(a b)]};
    my @values = (['123456.789012345', '9223372036854775807'], ['decimal', 'integer']);
    my $clean = Selecto::RowRevision->token($spec, @values);
    is(hostile(sub { Selecto::RowRevision->token($spec, @values) }), $clean, 'same token under host accuracy');
    is(hostile_precision(sub { Selecto::RowRevision->token($spec, @values) }), $clean, 'same token under host precision');
    isnt(hostile(sub { Selecto::RowRevision->token($spec, ['123456.789012346', '9223372036854775807'], $values[1]) }),
        $clean, 'neighbouring decimals still differ');
};

subtest 'epoch bounds' => sub {
    my $instant = {type => 'epoch_datetime'};
    for my $run (\&hostile, \&hostile_precision) {
        $run->(sub {
            is(Selecto::SQL::_numeric_instant_bound($instant, '1700000000.123456789'), '1700000000.123456789',
                'fractional epoch exact');
            is(Selecto::SQL::_numeric_instant_bound($instant, '1700000123'), 1700000123, 'integral epoch exact');
            ok(!eval { Selecto::SQL::_numeric_instant_bound($instant, '9223372036854775808'); 1 },
                'out of signed 64-bit range refused');
        });
    }
};

subtest 'API scalars' => sub {
    hostile(sub {
        is(Selecto::API::Explorer::_pivot_value_key({type => 'decimal'}, '123456.789012345678901'),
            '123456.789012345678901', 'pivot key exact');
        is(Selecto::API::Explorer::_compare_value('1.0000001', '1.0000002', 'decimal'), -1, 'decimal order exact');
        is(Selecto::API::Explorer::_compare_value('9223372036854775807', '9223372036854775806', 'integer'), 1,
            'integer order exact');
        is(Selecto::API::Explorer::_wire('1.23456789e2', 'decimal'), '123.456789', 'exponent decimal wire exact');
        is(Selecto::API::Explorer::_wire('9007199254740993', 'integer'), '9007199254740993', 'unsafe integer stays text');
        is(Selecto::API::NestedDetail::_integer_cmp('9007199254740992', '9007199254740991', 1), 1,
            'nested detail magnitude order exact');
        is(Selecto::API::NestedDetail::_integer_cmp('-9223372036854775808', '-9223372036854775808'), 0,
            'nested detail int64 min exact');
    });
    {
        local $Math::BigInt::accuracy = 15;    # 9007199254740992 would round to ...990
        is(Selecto::API::RemoteQuery::_exceeds_js_safe_integer('09007199254740992'), 1,
            'JavaScript safe-integer check exact');
        is(Selecto::API::RemoteQuery::_exceeds_js_safe_integer('09007199254740991'), 0, 'its boundary exact');
    }
};

subtest 'action integer targets from bignum decoders' => sub {
    my $unsafe = Math::BigFloat->new('9007199254740993');
    my $int64 = Math::BigInt->new('9223372036854775807');
    my $past = Math::BigInt->new('9223372036854775808');
    hostile(sub {
        ok(!eval { Selecto::Action::Planner::_integer_target($unsafe); 1 }, 'a float-form value past 2**53-1 refused');
        is(Selecto::Action::Planner::_integer_target($int64), 9223372036854775807, 'int64 max accepted exactly');
        ok(!eval { Selecto::Action::Planner::_integer_target($past); 1 }, 'past int64 refused');
    });
};

subtest 'field validators keep exact operands' => sub {
    my $FV = 'Selecto::Write::FieldValidators';
    my $bound = 9223372036854775807;
    hostile(sub {
        ok(!eval { $FV->validate_values({value => {validators => [['number', [[greater_than_or_equal_to => $bound]]]]}},
            {value => 9223372036854775806}); 1 }, 'one below the int64 bound fails');
        is_deeply($FV->validate_values({value => {validators => [['number', [[greater_than_or_equal_to => $bound]]]]}},
            {value => $bound}), {value => $bound}, 'the bound itself passes');
    });
};

subtest 'rule numbers ignore a Math::BigFloat downgrade under Math::BigInt accuracy' => sub {
    # Math::BigRat->new parses through Math::BigFloat: with its downgrade on and
    # a Math::BigInt accuracy, 9223372036854775807 became 9223400000000000000.
    local $Math::BigInt::accuracy    = 5;
    local $Math::BigFloat::downgrade = 'Math::BigInt';
    my $FV = 'Selecto::Write::FieldValidators';
    my $specs = {value => {validators => [['number', [[greater_than_or_equal_to => 9223372036854775807]]]]}};
    ok(!eval { $FV->validate_values($specs, {value => 9223372036854775806}); 1 }, 'one below the bound fails');
    is(eval { $FV->validate_values($specs, {value => '9223372036854775807'}) }->{value}, '9223372036854775807',
        'the bound itself passes');
    is(Selecto::ExactMath->rational('9223372036854775807')->bstr, '9223372036854775807', 'rational is exact');
};

subtest 'SQLite JSON functions decode exact numbers' => sub {
    plan skip_all => 'DBD::SQLite unavailable' unless eval { require DBD::SQLite; 1 };
    my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0});
    my $adapter = Selecto->adapter(sqlite => dbh => $dbh);
    ok($adapter->_json_available, 'JSON functions registered');
    my $equal = sub { ($dbh->selectrow_array('SELECT selecto_json_equal(?, ?)', undef, @_))[0] };
    my $contains = sub { ($dbh->selectrow_array('SELECT selecto_json_contains(?, ?)', undef, @_))[0] };
    for my $run (\&hostile, \&hostile_precision) {
        $run->(sub {
            is($equal->('{"a":0.30000000000000004}', '{"a":0.3}'), 0, 'doubles one ulp apart differ');
            is($equal->('[1.00000000000000000001]', '[1]'), 0, 'high-precision decimals differ');
            is($equal->('[18446744073709551616]', '["18446744073709551616"]'), 0, 'a wide number is not its text');
            is($equal->('[18446744073709551617]', '[18446744073709551616]'), 0, 'adjacent wide integers differ');
            is($equal->('{"a":1.23456789}', '{"a":1.23457}'), 0, 'host rounding does not merge decimals');
            is($equal->('{"b":[1.0,{"c":null}],"a":"x"}', '{"a":"x","b":[1,{"c":null}]}'), 1,
                'equal documents: key order free, 1.0 equals 1');
            is($equal->('[1,2]', '[2,1]'), 0, 'array order matters');
            is($equal->('{"a":1}', '{"a":1,"b":2}'), 0, 'extra keys differ');
            is($equal->('[true]', '[1]'), 0, 'a boolean is not a number');
            is($equal->('[18446744073709551616]', '[18446744073709551616.0]'), 1, 'exact numeric equality');
            is($contains->('[1.23456789, 2]', '[1.23457]'), 0, 'containment is exact under host rounding');
            is($contains->('{"a":[18446744073709551616]}', '{"a":[18446744073709551616]}'), 1, 'wide member contained');
            is($contains->('{"a":[18446744073709551617]}', '{"a":[18446744073709551616]}'), 0, 'neighbour not contained');
        });
    }
};

subtest 'MySQL JSON containment needles are exact' => sub {
    my $dbh = bless {}, 'Local::NoDBH';
    my $mysql = Selecto->adapter(mysql => dbh => $dbh);
    my $compile = sub {
        my ($needle) = @_;
        my @params = ($needle);
        $mysql->_compile_json_contains('`doc`', '?', \@params);
        return [grep { /\A-?[0-9]/ } @params];
    };
    is_deeply($compile->('{"a":18446744073709551616}'), ['18446744073709551616'], 'a 20-digit integer stays exact');
    is_deeply($compile->('[-9223372036854775809]'), ['-9223372036854775809'], 'below int64 stays exact');
    is_deeply(hostile(sub { $compile->('[1.23456789]') }), ['1.23456789'], 'decimal exact under host accuracy');
    is_deeply(hostile_precision(sub { $compile->('[1.23456789]') }), ['1.23456789'], 'decimal exact under host precision');
};

done_testing;
