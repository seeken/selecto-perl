use 5.034;
use strict;
use warnings;
use Test::More;
use Cpanel::JSON::XS ();
use JSON::PP         ();
use B                ();
use Math::BigFloat   ();
use Math::BigInt     ();
use Scalar::Util     qw(blessed);
use Selecto;

# Integer action targets (certification D082 and D083): every attempt is
# planned from decoded JSON, so numbers and strings arrive as a host's decoder
# delivers them, and nothing reaches a database.

sub contract {
    my (%source) = @_;
    return {
        schema_version => 1,
        name           => 'Action Target Items',
        source         => {
            source_table => 'action_target_items',
            primary_key  => 'id',
            fields       => [qw(id state)],
            columns      => { id => { type => 'integer' }, state => { type => 'string' } },
            associations => {},
            %source,
        },
        schemas => {},
        joins   => {},
        writes  => {
            operations  => { update => { enabled => 1, require_filter => 1, bulk => 1 } },
            fields      => { state  => { updatable => 1 } },
            transitions => { state  => { done => ['archived'] } },
        },
        actions => {
            archive => {
                type       => 'transition',
                scope      => 'row',
                transition => { field => 'state', from => 'done', to => 'archived' },
                execution  => { kind => 'updato', operation => 'update', set => { state => 'archived' } },
            },
            bulk_archive => {
                type      => 'bulk_action',
                scope     => 'bulk',
                execution => { kind => 'updato', operation => 'update', set => { state => 'archived' } },
            },
        },
        capabilities => {},
    };
}

my $domain = Selecto::Domain->parse( contract(), strict => 1 );

sub plan_target {
    my ( $domain, $action, $target ) = @_;
    return Selecto::Action->plan( $domain, { action => $action, target => $target } );
}

sub refusal {
    my ($code) = @_;
    my $ok = eval { $code->(); 1 };
    return 'unexpected_success' if $ok;
    my $error = $@;
    die $error unless blessed($error) && $error->isa('Selecto::Error');
    return $error->code;
}

sub planned_ids {
    my ($plan) = @_;
    my $target = $plan->target;
    return ref($target) eq 'HASH' ? $target->{ids} : [$target];
}

# Each accepted attempt: [name, action, JSON target, planned ids].
my @accepted = (
    [ integer            => archive      => '42'                      => ['42'] ],
    [ integer_string     => archive      => '"42"'                    => ['42'] ],
    [ integral_number    => archive      => '2.0'                     => ['2'] ],
    [ negative           => archive      => '-5'                      => ['-5'] ],
    [ zero_string        => archive      => '"0"'                     => ['0'] ],
    [ wrapped_string     => archive      => '{"id":"7"}'              => ['7'] ],
    [ beyond_safe_string => archive      => '"9007199254740993"'      => ['9007199254740993'] ],
    [ max_string         => archive      => '"9223372036854775807"'   => ['9223372036854775807'] ],
    [ min_string         => archive      => '"-9223372036854775808"'  => ['-9223372036854775808'] ],
    [ bulk_mixed         => bulk_archive => '{"ids":["3",2,5.0]}'     => [ '3', '2', '5' ] ],
);

my $invalid = 'invalid_action_target';

# Each refused attempt: [name, action, JSON target, refusal code].
my @refused = (
    [ fractional_number         => archive      => '1.5'                     => $invalid ],
    [ fractional_string         => archive      => '"1.5"'                   => $invalid ],
    [ non_numeric_string        => archive      => '"abc"'                   => $invalid ],
    [ empty_string              => archive      => '""'                      => $invalid ],
    [ padded_string             => archive      => '" 1"'                    => $invalid ],
    [ plus_string               => archive      => '"+1"'                    => $invalid ],
    [ leading_zero_string       => archive      => '"01"'                    => $invalid ],
    [ exponent_string           => archive      => '"1e3"'                   => $invalid ],
    [ overflow_string           => archive      => '"9223372036854775808"'   => $invalid ],
    [ underflow_string          => archive      => '"-9223372036854775809"'  => $invalid ],
    [ overflow_number           => archive      => '9223372036854775808'     => $invalid ],
    [ exponent_number           => archive      => '1.0e20'                  => $invalid ],
    [ unsafe_float              => archive      => '9.007199254740992e15'    => $invalid ],
    [ boolean_true              => archive      => 'true'                    => $invalid ],
    [ boolean_false_wrapped     => archive      => '{"id":false}'            => $invalid ],
    [ array_wrapped             => archive      => '{"id":[7]}'              => $invalid ],
    [ null_bare                 => archive      => 'null'                    => 'action_scope_mismatch' ],
    [ null_wrapped              => archive      => '{"id":null}'             => 'action_scope_mismatch' ],
    [ row_bulk_without_metadata => archive      => '{"ids":[1]}'             => 'action_scope_mismatch' ],
    [ bulk_null                 => bulk_archive => '{"ids":[1,null]}'        => $invalid ],
    [ bulk_boolean              => bulk_archive => '{"ids":[1,true]}'        => $invalid ],
    [ bulk_fraction             => bulk_archive => '{"ids":[1,"1.5"]}'       => $invalid ],
    [ bulk_normalized_duplicate => bulk_archive => '{"ids":[2,"2"]}'         => $invalid ],
);

for my $decoder (
    [ 'JSON::PP'         => JSON::PP->new->allow_nonref ],
    [ 'Cpanel::JSON::XS' => Cpanel::JSON::XS->new->allow_nonref ],
  )
{
    my ( $label, $json ) = @$decoder;
    subtest "accepted targets normalize ($label)" => sub {
        for my $attempt (@accepted) {
            my ( $name, $action, $text, $ids ) = @$attempt;
            my $plan = plan_target( $domain, $action, $json->decode($text) );
            is_deeply( [ map {"$_"} @{ planned_ids($plan) } ], $ids, "$name plans its ids" );
            ok( !ref($_) && $_ == int($_), "$name normalizes to a native integer" )
              for @{ planned_ids($plan) };
        }
    };
    subtest "invalid targets fail closed ($label)" => sub {
        for my $attempt (@refused) {
            my ( $name, $action, $text, $code ) = @$attempt;
            my $target = $json->decode($text);
            is( refusal( sub { plan_target( $domain, $action, $target ) } ), $code, "$name is refused as $code" );
        }
    };
}

subtest 'plan target, filter and duplicate detection use the normalized integer' => sub {
    my $row = plan_target( $domain, archive => '42' );
    is_deeply( $row->filters, [ [ 'id', 42 ], [ 'state', 'done' ] ], 'the filter carries the integer' );
    my $flags = B::svref_2object( \( $row->target ) )->FLAGS;
    ok( !( $flags & B::SVf_POK ), 'the normalized target is a number, not the submitted string' );
    my $bulk = plan_target( $domain, bulk_archive => { ids => [ '3', 2.0, -0.0 ] } );
    is_deeply( $bulk->filters->[0], [ 'id', 'in', [ 3, 2, 0 ] ], 'bulk filters carry integers' );
    is( refusal( sub { plan_target( $domain, bulk_archive => { ids => [ 0, -0.0 ] } ) } ),
        $invalid, 'negative zero is zero' );
    is( refusal( sub { plan_target( $domain, bulk_archive => { ids => [ 7, '7', 7.0 ] } ) } ),
        $invalid, 'a number, its string and its float form are one row' );
    is( plan_target( $domain, archive => '-0' )->target, 0, 'a canonical "-0" is zero' );
};

subtest 'native Perl values' => sub {
  SKIP: {
        skip 'core booleans need Perl 5.36', 4 unless defined &builtin::true;
        no warnings;
        my ( $true, $false ) = ( builtin::true(), builtin::false() );
        is( refusal( sub { plan_target( $domain, archive => $true ) } ),  $invalid, 'core true is not a key' );
        is( refusal( sub { plan_target( $domain, archive => $false ) } ), $invalid, 'core false is not a key' );
        is( refusal( sub { plan_target( $domain, archive => { id => $true } ) } ), $invalid, 'wrapped core true' );
        is( refusal( sub { plan_target( $domain, bulk_archive => { ids => [ 1, $true ] } ) } ),
            $invalid, 'core true inside bulk ids' );
    }
    is( refusal( sub { plan_target( $domain, archive => JSON::PP::true ) } ), $invalid, 'JSON::PP true' );
    is( refusal( sub { plan_target( $domain, archive => [7] ) } ), $invalid, 'a bare array is not a key' );
    is( refusal( sub { plan_target( $domain, archive => { id => { id => 7 } } ) } ),
        $invalid, 'a nested object is not a key' );
    is( refusal( sub { plan_target( $domain, archive => "7\n" ) } ), $invalid, 'a trailing newline is not canonical' );
    is( refusal( sub { plan_target( $domain, archive => "\x{0663}" ) } ), $invalid, 'non-ASCII digits are refused' );
    is( refusal( sub { plan_target( $domain, archive => 9**9**9 ) } ),  $invalid, 'infinity is refused' );
    is( refusal( sub { plan_target( $domain, archive => -9**9**9 ) } ), $invalid, 'negative infinity is refused' );
    my $nan = 9**9**9 / 9**9**9;
    is( refusal( sub { plan_target( $domain, archive => $nan ) } ), $invalid, 'NaN is refused' );
    is( plan_target( $domain, archive => 9007199254740991.0 )->target, 9007199254740991, 'the largest safe float' );
    is( refusal( sub { plan_target( $domain, archive => 9007199254740992.0 ) } ),
        $invalid, 'a float beyond 2**53 is refused as a number' );
    is( plan_target( $domain, archive => 9007199254740991 )->target, '9007199254740991',
        'a native integer at 2**53-1 is accepted' );
    is( plan_target( $domain, archive => -9007199254740991 )->target, '-9007199254740991',
        'a native integer at -(2**53-1) is accepted' );

    # Flags do not say how a number was written: beyond 2**53-1 send a string.
    for my $number ( 9007199254740992, -9007199254740992, 9007199254740993, 9223372036854775807,
        -9223372036854775808 )
    {
        is( refusal( sub { plan_target( $domain, archive => $number ) } ),
            $invalid, "a native integer $number beyond 2**53-1 is refused" );
        is( refusal( sub { plan_target( $domain, bulk_archive => { ids => [ 1, $number ] } ) } ),
            $invalid, "a native integer $number beyond 2**53-1 is refused in bulk ids" );
    }
    is( refusal( sub { plan_target( $domain, archive => 18446744073709551615 ) } ),
        $invalid, 'an unsigned native integer beyond the signed range is refused' );
    my $printed = 2.0;
    my $text    = "$printed";
    is( plan_target( $domain, archive => $printed )->target, 2, 'a printed float is still a number' );
};

subtest 'exact numbers from bignum decoders' => sub {
    for my $decoder (
        [ 'JSON::PP'         => JSON::PP->new->allow_nonref->allow_bignum ],
        [ 'Cpanel::JSON::XS' => Cpanel::JSON::XS->new->allow_nonref->allow_bignum ],
      )
    {
        my ( $label, $json ) = @$decoder;
        for my $attempt (@accepted) {
            my ( $name, $action, $text, $ids ) = @$attempt;
            my $plan = plan_target( $domain, $action, $json->decode($text) );
            is_deeply( [ map {"$_"} @{ planned_ids($plan) } ], $ids, "$label: $name plans its ids" );
            ok( !ref($_), "$label: $name normalizes to a native integer" ) for @{ planned_ids($plan) };
        }
        for my $attempt (@refused) {
            my ( $name, $action, $text, $code ) = @$attempt;
            my $target = $json->decode($text);
            is( refusal( sub { plan_target( $domain, $action, $target ) } ), $code, "$label: $name is refused" );
        }
    }
    my %objects = (
        'Math::BigFloat 2.0' => [ Math::BigFloat->new('2.0'), 2 ],
        'Math::BigInt max'   => [ Math::BigInt->new('9223372036854775807'), '9223372036854775807' ],
        'Math::BigInt min'   => [ Math::BigInt->new('-9223372036854775808'), '-9223372036854775808' ],
    );
    for my $name ( sort keys %objects ) {
        my ( $object, $expected ) = @{ $objects{$name} };
        is( plan_target( $domain, archive => $object )->target, $expected, "$name is exact" );
        ok( !ref( plan_target( $domain, bulk_archive => { ids => [$object] } )->target->{ids}[0] ),
            "$name in bulk ids normalizes to a native integer" );
    }
    for my $object (
        Math::BigInt->new('9223372036854775808'), Math::BigInt->new('-9223372036854775809'),
        Math::BigFloat->new('1.5'),               Math::BigInt->bnan,
        Math::BigInt->binf,                       Math::BigFloat->new( '1' . ( '0' x 5000 ) ),
      )
    {
        is( refusal( sub { plan_target( $domain, archive => $object ) } ), $invalid, "$object is refused" );
        is( refusal( sub { plan_target( $domain, bulk_archive => { ids => [$object] } ) } ),
            $invalid, "$object is refused in bulk ids" );
    }
    is( refusal( sub { plan_target( $domain, bulk_archive => { ids => [ 2, Math::BigFloat->new('2.0') ] } ) } ),
        $invalid, 'an exact number and its native integer are one row' );
};

# Whether a decoder handed over a native number (not a string or an object).
sub native_number {
    my ($value) = @_;
    return 0 if ref($value);
    return !( B::svref_2object( \$value )->FLAGS & B::SVf_POK );
}

subtest 'numbers are bounded to 2**53-1 unless a string or an exact BigInt carries them' => sub {
    my %accepted = (
        '9007199254740991'      => '9007199254740991',
        '-9007199254740991'     => '-9007199254740991',
        '9007199254740991.0'    => '9007199254740991',
        '-9.007199254740991e15' => '-9007199254740991',
    );

    # 9007199254740993.0 reads as ...992 as a float: it must not act on that row.
    # JSON::PP reads 9007199254740993e0 as the plain integer 9007199254740992
    # and 1e17 as a plain integer, so a native number's flags cannot be trusted
    # beyond 2**53-1.
    my @refused = qw(9007199254740992.0 9.007199254740992e15 -9007199254740992.0
      9007199254740993.0 9223372036854775807.0 9.223372036854775807e18
      9007199254740993e0 1e17 -1e17 9.007199254740993e15);

    # Digits-only numbers beyond 2**53-1: exact when the decoder hands over a
    # string or a Math::BigInt (JSON::PP above 18 digits), refused when it
    # hands over a native number.
    my %digits = (
        '9007199254740992'     => '9007199254740992',
        '9007199254740993'     => '9007199254740993',
        '-9007199254740993'    => '-9007199254740993',
        '9223372036854775807'  => '9223372036854775807',
        '-9223372036854775808' => '-9223372036854775808',
    );
    for my $decoder (
        [ 'JSON::PP'                      => JSON::PP->new->allow_nonref ],
        [ 'Cpanel::JSON::XS'              => Cpanel::JSON::XS->new->allow_nonref ],
        [ 'JSON::PP allow_bignum'         => JSON::PP->new->allow_nonref->allow_bignum ],
        [ 'Cpanel::JSON::XS allow_bignum' => Cpanel::JSON::XS->new->allow_nonref->allow_bignum ],
      )
    {
        my ( $label, $json ) = @$decoder;
        for my $text ( sort keys %accepted ) {
            my $plan = plan_target( $domain, archive => $json->decode($text) );
            is( "@{[ $plan->target ]}", $accepted{$text}, "$label: $text is exact" );
            ok( !ref( $plan->target ), "$label: $text normalizes to a native integer" );
            is_deeply(
                [ map {"$_"} @{ planned_ids( plan_target( $domain, bulk_archive => $json->decode(qq({"ids":[1,$text]})) ) ) } ],
                [ 1, $accepted{$text} ],
                "$label: $text in bulk ids"
            );
        }
        for my $text (@refused) {
            my $target = $json->decode($text);
            is( refusal( sub { plan_target( $domain, archive => $target ) } ), $invalid, "$label: $text is refused" );
            is( refusal( sub { plan_target( $domain, archive => { id => $target } ) } ),
                $invalid, "$label: wrapped $text is refused" );
            is( refusal( sub { plan_target( $domain, bulk_archive => { ids => [ 1, $target ] } ) } ),
                $invalid, "$label: $text is refused in bulk ids" );
        }
        for my $text ( sort keys %digits ) {
            my $target = $json->decode($text);
            if ( native_number($target) ) {
                is( refusal( sub { plan_target( $domain, archive => $target ) } ),
                    $invalid, "$label: $text as a native number is refused" );
                is( refusal( sub { plan_target( $domain, bulk_archive => { ids => [ 1, $target ] } ) } ),
                    $invalid, "$label: $text as a native number is refused in bulk ids" );
            }
            else {
                is( "@{[ plan_target( $domain, archive => $target )->target ]}",
                    $digits{$text}, "$label: $text as @{[ ref($target) || 'a string' ]} is exact" );
            }
        }
    }
    is( plan_target( $domain, archive => Math::BigFloat->new('9007199254740991') )->target,
        9007199254740991, 'a BigFloat at 2**53-1 is accepted' );
    is( plan_target( $domain, archive => Math::BigFloat->new('-9007199254740991') )->target,
        -9007199254740991, 'a BigFloat at -(2**53-1) is accepted' );
    for my $object ( Math::BigFloat->new('9007199254740992'), Math::BigFloat->new('-9007199254740992') ) {
        is( refusal( sub { plan_target( $domain, archive => $object ) } ), $invalid, "BigFloat $object is refused" );
    }
    is( plan_target( $domain, archive => Math::BigInt->new('9007199254740993') )->target,
        '9007199254740993', 'a BigInt beyond 2**53 keeps its exact value' );
    is( refusal( sub { plan_target( $domain, archive => -9007199254740992.0 ) } ),
        $invalid, 'a native float below -(2**53-1) is refused' );
};

subtest 'other key types keep their behaviour' => sub {
    my $string_key = Selecto::Domain->parse(
        contract(
            primary_key => 'code',
            fields      => [qw(code state)],
            columns     => { code => { type => 'string' }, state => { type => 'string' } },
        ),
        strict => 1
    );
    is( plan_target( $string_key, archive => 'abc' )->target, 'abc', 'a string key takes any string' );
    is( plan_target( $string_key, archive => ' 1' )->target, ' 1', 'a string key is not trimmed' );
    is( refusal( sub { plan_target( $string_key, archive => JSON::PP::true ) } ),
        'action_scope_mismatch', 'a bare boolean is still no string key target' );
    is( refusal( sub { plan_target( $string_key, bulk_archive => { ids => [ Math::BigInt->new(7) ] } ) } ),
        $invalid, 'a string key refuses numeric objects' );
    my $untyped = contract();
    delete $untyped->{source}{columns}{id};
    is( plan_target( $untyped, archive => 'abc' )->target, 'abc', 'a raw contract without a key type is not checked' );

    # Digit strings stay strings on keys that are not integers.
    my $uuid_key = Selecto::Domain->parse(
        contract(
            primary_key => 'code',
            fields      => [qw(code state)],
            columns     => { code => { type => 'uuid' }, state => { type => 'string' } },
        ),
        strict => 1
    );
    for my $case ( [ 'string key' => $string_key ], [ 'uuid key' => $uuid_key ], [ 'untyped key' => $untyped ] ) {
        my ( $label, $keyed ) = @$case;
        for my $text ( '007', '7', '-0', "7\n", "\x{0667}", "\x{0663}" ) {
            my $plan = plan_target( $keyed, archive => $text );
            is( $plan->target, $text, "$label keeps the string as sent" );
            ok( B::svref_2object( \( $plan->target ) )->FLAGS & B::SVf_POK, "$label target is still a string" );
            is_deeply( $plan->filters->[0], [ ( $label eq 'untyped key' ? 'id' : 'code' ), $text ],
                "$label filter keeps the string" );
        }
        my $bulk = plan_target( $keyed, bulk_archive => { ids => [ '007', '7' ] } );
        is_deeply( $bulk->target->{ids}, [ '007', '7' ], "$label: ['007', '7'] names two rows" );
        is( refusal( sub { plan_target( $keyed, bulk_archive => { ids => [ '7', '7' ] } ) } ),
            $invalid, "$label: an exact repeat is still a duplicate" );
        is( plan_target( $keyed, archive => 7.0 )->target, 7, "$label: an integral number is still an integer" );
    }
};

subtest 'integer type spellings come from the scalar type classifier' => sub {
    my @integer = (
        qw(integer int int2 int4 int8 int64 smallint bigint tinyint mediumint serial serial2 serial4 serial8
          smallserial bigserial id hugeint utinyint usmallint uinteger ubigint uhugeint),
        'BIGINT', ' Integer ', 'int(11)', 'BIGINT(20)', 'bigint unsigned', 'INT(10) UNSIGNED',
        'int unsigned zerofill', 'tinyint(1)', 'int(10) unsigned zerofill', 'INT(10) ZEROFILL UNSIGNED',
        'bigint signed', 'INT(11) SIGNED', 'Serial2', 'ID', 'INT64',
    );
    for my $type (@integer) {
        ok( Selecto::QueryEnforcement::classify_type($type)->{integer}, "the classifier treats '$type' as an integer" );
        my $raw = contract();
        $raw->{source}{columns}{id}{type} = $type;
        my $typed = Selecto::Domain->parse( $raw, strict => 1 );
        is( refusal( sub { plan_target( $typed, archive => '01' ) } ), $invalid, "'$type' is checked" );
        is( refusal( sub { plan_target( $typed, archive => JSON::PP::true ) } ), $invalid, "'$type' refuses true" );
        is( plan_target( $typed, archive => '7' )->target, 7, "'$type' normalizes" );
        is( plan_target( $typed, archive => '9223372036854775807' )->target,
            '9223372036854775807', "'$type' keeps the signed 64-bit range" );
        is( refusal( sub { plan_target( $typed, archive => '9223372036854775808' ) } ),
            $invalid, "'$type' does not widen beyond signed 64 bits" );
    }
    for my $type ( 'string', 'uuid', 'decimal', 'numeric(10,0)', 'text', 'int(abc)', undef ) {
        my $label = $type // 'undeclared';
        ok( !Selecto::QueryEnforcement::classify_type($type)->{integer}, "'$label' is not an integer type" );
    }
    is( Selecto::QueryEnforcement::classify_type('bigint unsigned')->{class},
        'identity', 'scalar admission still compares an unsigned bigint as an identity' );
};

subtest 'compound keys check their integer members' => sub {
    my $raw = contract(
        primary_key => [qw(tenant_id id)],
        fields      => [qw(tenant_id id state)],
        columns     => {
            tenant_id => { type => 'string' },
            id        => { type => 'integer' },
            state     => { type => 'string' },
        },
    );
    delete $raw->{actions}{bulk_archive};
    my $compound = Selecto::Domain->parse( $raw, strict => 1 );
    my $plan = plan_target( $compound, archive => { tenant_id => '01', id => '7' } );
    is_deeply( $plan->target, { tenant_id => '01', id => 7 }, 'integer member normalizes, string member is kept' );
    is_deeply( $plan->filters->[1], [ 'id', 7 ], 'the identity filter uses the normalized integer' );
    is( refusal( sub { plan_target( $compound, archive => { tenant_id => 'a', id => '07' } ) } ),
        $invalid, 'a non-canonical integer member is refused' );

    # Exact numbers from bignum decoders are accepted as for a single key.
    for my $decoder (
        [ 'JSON::PP allow_bignum'         => JSON::PP->new->allow_bignum ],
        [ 'Cpanel::JSON::XS allow_bignum' => Cpanel::JSON::XS->new->allow_bignum ],
      )
    {
        my ( $label, $json ) = @$decoder;
        my %accepted = (
            '{"id":2.0,"tenant_id":"x"}'                 => 2,
            '{"id":-3.0e0,"tenant_id":"x"}'              => -3,
        );
        for my $text ( sort keys %accepted ) {
            my $plan = plan_target( $compound, archive => $json->decode($text) );
            is( "@{[ $plan->target->{id} ]}", $accepted{$text}, "$label: $text plans" );
            ok( !ref( $plan->target->{id} ), "$label: $text normalizes to a native integer" );
        }
        for my $text ( '{"id":1.5,"tenant_id":"x"}', '{"id":9007199254740992.0,"tenant_id":"x"}',
            '{"id":9223372036854775808,"tenant_id":"x"}' )
        {
            my $target = $json->decode($text);
            is( refusal( sub { plan_target( $compound, archive => $target ) } ), $invalid, "$label: $text is refused" );
        }
    }
    is( plan_target( $compound, archive => { tenant_id => 'x', id => Math::BigInt->new(7) } )->target->{id},
        7, 'a Math::BigInt integer member is exact' );
    is( "@{[ plan_target( $compound, archive => { tenant_id => 'x', id => Math::BigInt->new('9223372036854775807') } )->target->{id} ]}",
        '9223372036854775807', 'a Math::BigInt integer member keeps the 64-bit range' );
    for my $target ( { tenant_id => Math::BigInt->new(7), id => 7 }, { tenant_id => 'x', id => JSON::PP::true },
        { tenant_id => 'x', id => undef }, { tenant_id => 'x', id => [7] } )
    {
        is( refusal( sub { plan_target( $compound, archive => $target ) } ),
            $invalid, 'a reference, boolean or null member is refused' );
    }
};

subtest 'both planning refusals are HTTP 422' => sub {
    require Selecto::API;
    is( Selecto::API::error_status($_), 422, "$_ is a 422 semantic refusal" )
      for qw(invalid_action_target action_scope_mismatch);
};

done_testing;
