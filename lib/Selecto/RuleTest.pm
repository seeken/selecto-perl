package Selecto::RuleTest;
use 5.034;
use strict;
use warnings;
use JSON::PP           ();
use Cpanel::JSON::XS   ();
use Math::BigRat       ();
use Math::BigFloat     ();
use Selecto::ExactMath ();
use Scalar::Util       qw(blessed reftype);
use B                  ();
use bytes              ();
use POSIX              ();
use Selecto::Error     ();
use Selecto::Pattern   ();

# Closed, driver-free portable AST. Work is shared by every binding, logical
# branch, normalizer and exact arithmetic operation in one evaluation.
sub _fail { Selecto::Error->throw(@_) }
my $NATIVE_DECIMALS;
our $_HAS_NATIVE_DECIMALS = 0;

# Only native write preparation opens this private scope after physical scalar
# projection. Public rule requests have no option for admitting binary floats.
sub _with_projected_decimals {
    my ( $class, $domain, $subject, $work ) = @_;
    my %fields;
    for my $field ( keys %$subject ) {
        next unless ( $domain->fields->{$field} // '' ) eq 'decimal';
        my $value = $subject->{$field};
        next unless defined($value) && !ref($value);
        my $flags = B::svref_2object( \$value )->FLAGS;
        $fields{$field} = pack( 'F', $value )
          if ( $flags & B::SVf_NOK() )
          && !( $flags & ( B::SVf_POK() | B::SVf_IOK() ) );
    }
    my $previous = $NATIVE_DECIMALS;
    $NATIVE_DECIMALS      = { fields => \%fields };
    $_HAS_NATIVE_DECIMALS = 1;
    my $scope = bless {
        restore => sub {
            $NATIVE_DECIMALS      = $previous;
            $_HAS_NATIVE_DECIMALS = defined($previous) ? 1 : 0;
        }
      },
      'Selecto::RuleTest::_NativeDecimalScope';
    return $work->();
}

sub spend {
    my ( $limits, $work, $amount ) = @_;
    $$work += $amount // 1;
    _fail( 'evaluation_limit', 'portable rule work budget exceeded' )
      if $$work > $limits->get('max_rule_work');
}

my $KIND_JSON = Cpanel::JSON::XS->new->allow_nonref;

sub kind {
    my ($value) = @_;
    return 'null' unless defined $value;
    my $r = ref($value);
    if ($r) {
        return 'collection' if $r eq 'ARRAY';
        return 'object'     if $r eq 'HASH';
        return 'boolean'    if JSON::PP::is_bool($value);
        return 'unsupported';
    }
    return 'boolean' if JSON::PP::is_bool($value);
    my $wire = $KIND_JSON->encode($value);
    return substr( $wire, 0, 1 ) eq '"' ? 'text' : 'number';
}

sub text {
    my ( $value, $limits, $work, $code ) = @_;
    check_text( $value, $code );
    spend(
        $limits, $work,
        do { use bytes; length($value) }
          + 1
    );
    return $value;
}

sub check_text {
    my ( $value, $code ) = @_;
    _fail( $code // 'invalid_type', 'rule requires text' )
      unless kind($value) eq 'text';
    _fail( 'evaluation_limit', 'rule text exceeds its byte limit' )
      if do { use bytes; length($value) }
      > 4096;
    _fail( 'invalid_data_rules_contract', 'invalid Unicode scalar text' )
      if $value =~ /[\x{D800}-\x{DFFF}]/;
    return $value;
}

sub number {
    my ( $value, $limits, $work, $literal ) = @_;
    return undef
      if !defined($value)
      || defined( reftype($value) )
      || JSON::PP::is_bool($value);

    # Capture delivered native identity before kind/byte checks stringify the
    # scalar. Exact IV/UV integers need no floating interoperability limit;
    # decimal text remains valid even after a caller's numeric observation.
    my $flags = B::svref_2object( \$value )->FLAGS;
    return undef unless ( $flags & B::SVp_POK() ) || ( $flags & B::SVp_IOK() );
    my $kind    = kind($value);
    my $maximum = $limits->get('max_rule_numeric_digits');
    if (  !$literal
        && $kind eq 'number'
        && "$value" =~
        /\A(-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?)[eE]([+-]?[0-9]+)\z/ )
    {
        _fail( 'evaluation_limit',
            'native number exponent exceeds its digit limit' )
          if do { use bytes; length($value) }
          > $maximum + 2 || length($2) > 5 || abs($2) > $maximum;
        $value = Selecto::ExactMath->decimal_text($value);
    }
    _fail( $literal ? 'invalid_data_rules_contract' : 'evaluation_limit',
        'rule number exceeds its digit limit' )
      if do { use bytes; length($value) }
      > $maximum + 2 || ( $value =~ tr/0-9/0-9/ ) > $maximum;
    return undef unless "$value" =~ /\A-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?\z/;
    spend(
        $limits, $work,
        do { use bytes; length($value) }
          + 1
    );
    my $number = Selecto::ExactMath->rational($value);
    if ( $literal && !( $flags & B::SVp_POK() ) ) {
        _fail( 'invalid_data_rules_contract',
            'native numeric operands must be delivered integers' )
          unless ( $flags & B::SVp_IOK() )
          && "$value" =~ /\A-?(?:0|[1-9][0-9]*)\z/;
    }
    return $number;
}

sub check_value {
    my ( $value, $limits, $work, $depth ) = @_;
    $depth //= 0;
    spend( $limits, $work );
    _fail( 'evaluation_limit', 'rule value exceeds its depth limit' )
      if $depth > 32;
    my $kind = kind($value);
    if    ( $kind eq 'text' ) { text( $value, $limits, $work ) }
    elsif ( $kind eq 'number' ) {
        _fail( 'evaluation_limit', 'rule number exceeds its digit limit' )
          if do { use bytes; length($value) }
          > $limits->get('max_rule_numeric_digits') + 2;
    }
    elsif ( $kind eq 'collection' || $kind eq 'object' ) {
        my $size = $kind eq 'collection' ? @$value : keys %$value;
        _fail( 'evaluation_limit', 'rule collection exceeds its bound' )
          if $size > 1000;
        if ( $kind eq 'collection' ) {
            check_value( $_, $limits, $work, $depth + 1 ) for @$value;
        }
        else {
            for my $key ( keys %$value ) {
                text( $key, $limits, $work );
                check_value( $value->{$key}, $limits, $work, $depth + 1 );
            }
        }
    }
    elsif ( $kind eq 'unsupported' ) {
        _fail( 'invalid_data_rules_contract', 'unsupported rule value' );
    }
}

sub _keys {
    my ( $test, @keys ) = @_;
    _fail( 'invalid_data_rules_contract', 'rule test must be an object' )
      unless ref($test) eq 'HASH';
    my %allowed = map { ( $_ => 1 ) } @keys;
    _fail( 'unknown_rule_option', 'unknown rule option' )
      if grep { !$allowed{$_} } keys %$test;
}

sub _path {
    my ( $path, $location ) = @_;
    if ( ref($path) eq 'ARRAY' ) {
        for my $index ( 0 .. $#$path ) {
            _fail(
                'invalid_data_rules_contract',
                'invalid semantic path element',
                { relative_path => [ @{ $location // [] }, $index ] }
              )
              unless defined( $path->[$index] )
              && !ref( $path->[$index] )
              && kind( $path->[$index] ) eq 'text'
              && length( $path->[$index] );
        }
    }
    _fail( 'invalid_data_rules_contract', 'invalid semantic path' )
      unless ref($path) eq 'ARRAY'
      && @$path;
    return [@$path];
}

sub _operand {
    my ( $value, $limits, $work ) = @_;
    my $number = number( $value, $limits, $work, 1 );
    _fail( 'invalid_data_rules_contract', 'invalid exact numeric operand' )
      unless defined $number;
    return $number;
}

sub _bounds {
    my ( $test, $limits, $work, $count ) = @_;
    my %bounds;
    for my $key (qw(exact min max)) {
        next unless exists $test->{$key};
        my $bound = $test->{$key};
        my $n     = _operand( $bound, $limits, $work );
        _fail( 'invalid_data_rules_contract', 'invalid count bound' )
          if $count
          && ( $n->is_neg
            || !$n->is_int
            || "$bound" !~ /\A(?:0|[1-9][0-9]*)\z/ );
        $bounds{$key} = $n;
    }
    _fail( 'invalid_data_rules_contract', 'invalid rule bounds' )
      if !keys(%bounds)
      || exists( $bounds{exact} ) && keys(%bounds) != 1
      || exists( $bounds{min} )
      && exists( $bounds{max} )
      && $bounds{min}->bcmp( $bounds{max} ) > 0;
    return \%bounds;
}

sub _literal {
    my ( $value, $limits, $work, $depth ) = @_;
    check_value( $value, $limits, $work, $depth );
    my $kind = kind($value);
    if    ( $kind eq 'number' ) { _operand( $value, $limits, $work ) }
    elsif ( $kind eq 'collection' ) {
        _literal( $_, $limits, $work, $depth + 1 ) for @$value;
    }
    elsif ( $kind eq 'object' ) {
        _literal( $_, $limits, $work, $depth + 1 ) for values %$value;
    }
}

# The text of an authored operand, read from a private copy. Stringifying the
# caller's scalar in place would cache a string slot (SVp_POK) on a native
# integer or float, and every later reader (JSON encoders, the scalar-kind
# classifier, FieldValidators' binary-operand check) would then take the
# delivered number for text.
sub _private_text {
    my ($copy) = @_;
    return "$copy";
}

sub compile {
    my ( $class, $test, $limits, $depth, $work, $location ) = @_;
    $location //= [];
    $depth    //= 0;
    $work     //= \( my $counter = 0 );
    _fail( 'invalid_data_rules_contract', 'logical rule depth exceeds 16' )
      if $depth > 16;
    spend( $limits, $work );
    _fail( 'invalid_data_rules_contract', 'rule test must be an object' )
      unless ref($test) eq 'HASH';
    my $op       = $test->{op} // '';
    my $prepared = { op => $op, test => $test };

    if ( $op =~
/\A(?:presence\.(?:required|non_null|absent)|text\.nonblank|number\.integer)\z/
      )
    {
        _keys( $test, 'op' );
    }
    elsif ( $op eq 'type.is' ) {
        _keys( $test, qw(op type) );
        _fail( 'invalid_data_rules_contract', 'invalid portable type' )
          unless ( $test->{type} // '' ) =~
          /\A(?:boolean|integer|decimal|text|string|collection|object)\z/;
    }
    elsif ($op eq 'text.length'
        || $op eq 'collection.count'
        || $op eq 'collection.sum' )
    {
        _keys(
            $test,
            qw(op exact min max),
            $op eq 'text.length'      ? 'unit'
            : $op eq 'collection.sum' ? 'path'
            :                           ()
        );
        _fail( 'invalid_data_rules_contract', 'invalid text length unit' )
          if exists( $test->{unit} ) && $test->{unit} ne 'unicode_scalar';
        $prepared->{bounds} =
          _bounds( $test, $limits, $work, $op ne 'collection.sum' );
        if ( $op ne 'collection.sum' ) {
            my %bi;
            my $all_small = 1;
            for my $k ( keys %{ $prepared->{bounds} } ) {
                my $raw = _private_text( $test->{$k} );
                if ( $raw =~ /\A(?:0|[1-9][0-9]{0,14})\z/ ) {
                    $bi{$k} = 0 + $raw;
                }
                else {
                    $all_small = 0;
                    last;
                }
            }
            $prepared->{bounds_int} = \%bi if $all_small;
        }
        $prepared->{path} = _path( $test->{path}, [ @$location, 'path' ] )
          if $op eq 'collection.sum';
    }
    elsif ( $op eq 'text.pattern' ) {
        _keys( $test, qw(op profile pattern match flags) );
        _fail( 'invalid_text_pattern', 'invalid ascii_v1 pattern options' )
          unless ( $test->{profile} // '' ) eq 'ascii_v1'
          && ( $test->{match} // '' ) =~ /\A(?:full|search)\z/
          && (!exists( $test->{flags} )
            || ref( $test->{flags} ) eq 'ARRAY' && !@{ $test->{flags} } );
        $prepared->{pattern} =
          Selecto::Pattern->compile( $test->{pattern}, limits => $limits );
    }
    elsif ( $op =~ /\Atext\.(?:prefix|suffix|contains)\z/ ) {
        _keys( $test, qw(op text) );
        text( $test->{text}, $limits, $work, 'invalid_data_rules_contract' );
    }
    elsif ( $op =~ /\Anumber\.(?:gt|gte|lt|lte)\z/ ) {
        _keys( $test, qw(op bound) );
        $prepared->{bound} = _operand( $test->{bound}, $limits, $work );
        my $raw = _private_text( $test->{bound} );
        $prepared->{bound_i} = 0 + $raw
          if $raw =~ /\A-?(?:0|[1-9][0-9]{0,14})\z/;
    }
    elsif ( $op eq 'number.range' ) {
        _keys( $test, qw(op min max include_min include_max) );
        $prepared->{$_} = _operand( $test->{$_}, $limits, $work )
          for qw(min max);
        _fail( 'invalid_data_rules_contract', 'reversed range' )
          if $prepared->{min}->bcmp( $prepared->{max} ) > 0;
        for (qw(include_min include_max)) {
            _fail(
                'invalid_data_rules_contract',
                'range inclusion must be Boolean'
            ) if exists( $test->{$_} ) && !JSON::PP::is_bool( $test->{$_} );
        }
        my ( $rmin, $rmax ) =
          ( _private_text( $test->{min} ), _private_text( $test->{max} ) );
        if (   $rmin =~ /\A-?(?:0|[1-9][0-9]{0,14})\z/
            && $rmax =~ /\A-?(?:0|[1-9][0-9]{0,14})\z/ )
        {
            $prepared->{min_i} = 0 + $rmin;
            $prepared->{max_i} = 0 + $rmax;
        }
    }
    elsif ( $op eq 'number.multiple_of' ) {
        _keys( $test, qw(op factor) );
        $prepared->{factor} = _operand( $test->{factor}, $limits, $work );
        _fail( 'invalid_data_rules_contract', 'zero multiple factor' )
          if $prepared->{factor}->is_zero;
    }
    elsif ( $op eq 'membership.in' || $op eq 'membership.not_in' ) {
        _keys( $test, qw(op values) );
        _fail(
            'invalid_data_rules_contract',
            'membership requires bounded values'
          )
          unless ref( $test->{values} ) eq 'ARRAY'
          && @{ $test->{values} }
          && @{ $test->{values} } <= 1000;
        _literal( $_, $limits, $work, 0 ) for @{ $test->{values} };
    }
    elsif ( $op eq 'value.eq' || $op eq 'value.neq' ) {
        _keys( $test, qw(op value) );
        _fail( 'invalid_data_rules_contract', 'equality requires a literal' )
          unless exists $test->{value};
        _literal( $test->{value}, $limits, $work, 0 );
    }
    elsif ( $op eq 'path.test' ) {
        _keys( $test, qw(op path test) );
        $prepared->{path}     = _path( $test->{path}, [ @$location, 'path' ] );
        $prepared->{children} = [
            $class->compile(
                $test->{test}, $limits,
                $depth + 1,    $work,
                [ @$location, 'test' ]
            )
        ];
    }
    elsif ( $op eq 'value.compare_path' ) {
        _keys( $test, qw(op comparison path) );
        _fail( 'invalid_related_value_rule',
'related comparison requires gt/gte/lt/lte/eq/neq and a semantic path'
          )
          unless defined( $test->{comparison} )
          && !ref( $test->{comparison} )
          && $test->{comparison} =~ /\A(?:gt|gte|lt|lte|eq|neq)\z/;
        $prepared->{path} = _path( $test->{path}, [ @$location, 'path' ] );
    }
    elsif ( $op eq 'collection.unique_by' ) {
        _keys( $test, qw(op paths) );
        _fail( 'invalid_data_rules_contract',
            'unique_by requires bounded paths' )
          unless ref( $test->{paths} ) eq 'ARRAY'
          && @{ $test->{paths} }
          && @{ $test->{paths} } <= 1000;
        my %seen;
        for my $index ( 0 .. $#{ $test->{paths} } ) {
            my $path =
              _path( $test->{paths}[$index], [ @$location, 'paths', $index ] );
            my $key = Cpanel::JSON::XS->new->allow_nonref(1)->encode($path);
            _fail( 'invalid_data_rules_contract', 'duplicate unique_by path' )
              if $seen{$key}++;
        }
    }
    elsif ( $op eq 'all' || $op eq 'any' ) {
        _keys( $test, qw(op rules) );
        _fail( 'invalid_data_rules_contract',
            'logical rule requires bounded children' )
          unless ref( $test->{rules} ) eq 'ARRAY'
          && @{ $test->{rules} }
          && @{ $test->{rules} } <= 1000;
        $prepared->{children} = [
            map {
                $class->compile( $test->{rules}[$_],
                    $limits, $depth + 1, $work, [ @$location, 'rules', $_ ] )
            } 0 .. $#{ $test->{rules} }
        ];
    }
    elsif ( $op eq 'not' ) {
        _keys( $test, qw(op rule) );
        $prepared->{children} = [
            $class->compile(
                $test->{rule}, $limits,
                $depth + 1,    $work,
                [ @$location, 'rule' ]
            )
        ];
    }
    else {
        _fail(
            'unsupported_rule_operator',
            'unsupported portable rule operator',
            { relative_path => [ @$location, 'op' ] }
        );
    }
    return $prepared;
}

sub at {
    my ( $value, $path ) = @_;
    for (@$path) {
        return ( undef, 0 ) unless ref($value) eq 'HASH' && exists $value->{$_};
        $value = $value->{$_};
    }
    return ( $value, 1 );
}

sub preflight {
    my ( $class, $prepared, $value, $present, $limits, $root, $work ) = @_;
    my $op = $prepared->{op};
    spend( $limits, $work ) if $work;
    if ( $op eq 'path.test' ) {
        my ( $related, $found ) = _related_at( $root // {},
            $prepared->{path}, $limits, $work // \( my $local = 0 ) );
        check_value( $related, $limits, $work ) if $work;
        $class->preflight( $prepared->{children}[0],
            $related, $found, $limits, $root, $work );
        return;
    }
    if ( $op =~ /\Anumber\./ && $present && defined($value) && !ref($value) ) {
        _fail( 'evaluation_limit', 'rule number exceeds its digit limit' )
          if do { use bytes; length($value) }
          > $limits->get('max_rule_numeric_digits') + 2
          || ( $value =~ tr/0-9/0-9/ ) >
          $limits->get('max_rule_numeric_digits');
    }
    if ( $op eq 'collection.sum' && ref($value) eq 'ARRAY' ) {
        for (@$value) {
            my ( $part, $found ) = _related_at( $_, $prepared->{path}, $limits,
                $work // \( my $local = 0 ) );
            $class->preflight( { op => 'number.gt' },
                $part, $found, $limits, $root, $work );
        }
    }
    if ( $op eq 'value.compare_path' ) {
        my ( $related, $found ) = _related_at( $root // {},
            $prepared->{path}, $limits, $work // \( my $local = 0 ) );
        check_value( $related, $limits, $work ) if $work;
        if ( $prepared->{test}{comparison} !~ /\A(?:eq|neq)\z/
            && _numeric_order( $value, $related ) )
        {
            $class->preflight( { op => 'number.gt' },
                $value, $present, $limits, $root, $work );
            $class->preflight( { op => 'number.gt' },
                $related, $found, $limits, $root, $work );
        }
    }
    $class->preflight( $_, $value, $present, $limits, $root, $work )
      for @{ $prepared->{children} // [] };
}

# Only exact-number candidates enter numeric admission. Ordinary text ordering
# is governed by the text limit, even if one string happens to look numeric.
sub _numeric_order {
    for (@_) {
        return 0
          unless defined($_)
          && !ref($_)
          && !JSON::PP::is_bool($_)
          && ( kind($_) eq 'number' || /\A-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?\z/ );
    }
    return 1;
}

sub equal {
    my ( $left, $right, $limits, $work ) = @_;
    spend( $limits, $work );
    my ( $a, $b ) = ( kind($left), kind($right) );
    return 0 unless $a eq $b;
    return 1 if $a eq 'null';
    return ( $left ? 1 : 0 ) == ( $right ? 1 : 0 ) if $a eq 'boolean';
    if ( $a eq 'number' ) {
        my ( $x, $y ) =
          map { number( $_, $limits, $work, 0 ) } ( $left, $right );
        return defined($x) && defined($y) && $x->bcmp($y) == 0;
    }
    if ( $a eq 'text' ) {
        spend(
            $limits, $work,
            do { use bytes; length($left) }
              + do { use bytes; length($right) }
        );
        return $left eq $right;
    }
    if ( $a eq 'collection' ) {
        return 0 unless @$left == @$right;
        my $same = 1;
        for ( 0 .. $#$left ) {
            $same &= equal( $left->[$_], $right->[$_], $limits, $work );
        }
        return $same;
    }
    if ( $a eq 'object' ) {
        return 0 unless keys(%$left) == keys(%$right);
        my $same = 1;
        for ( keys %$left ) {
            $same &= exists( $right->{$_} )
              && equal( $left->{$_}, $right->{$_}, $limits, $work );
        }
        return $same;
    }
    return 0;
}

sub _within {
    my ( $bounds, $value ) = @_;
    return ( !exists( $bounds->{exact} )
          || $value->bcmp( $bounds->{exact} ) == 0 )
      && ( !exists( $bounds->{min} ) || $value->bcmp( $bounds->{min} ) >= 0 )
      && ( !exists( $bounds->{max} ) || $value->bcmp( $bounds->{max} ) <= 0 );
}

sub evaluate {
    my ( $class, $prepared, $value, $present, $limits, $work, $root,
        $subject_path )
      = @_;
    spend( $limits, $work );
    my ( $op, $test ) = @{$prepared}{qw(op test)};
    if ( $op eq 'all' || $op eq 'any' ) {
        my ( $passed, $failure ) = ( 0, undef );
        for my $child ( @{ $prepared->{children} } ) {
            my ( $ok, $code ) =
              $class->evaluate( $child, $value, $present, $limits, $work,
                $root, $subject_path );
            $passed ||= $ok;
            $failure //= $code unless $ok;
        }
        return $op eq 'all'
          ? ( !defined($failure), $failure )
          : ( $passed, $passed ? undef : 'no_rule_matched' );
    }
    if ( $op eq 'not' ) {
        my ($ok) = $class->evaluate( $prepared->{children}[0],
            $value, $present, $limits, $work, $root, $subject_path );
        return ( !$ok, $ok ? 'negated_rule_matched' : undef );
    }
    if ( $op eq 'path.test' ) {
        my ( $related, $found ) =
          _related_at( $root // {}, $prepared->{path}, $limits, $work );
        return $class->evaluate( $prepared->{children}[0],
            $related, $found, $limits, $work, $root, $prepared->{path} );
    }
    return ( $present, $present ? undef : 'required' )
      if $op eq 'presence.required';
    return ( $present && defined($value),
        $present && defined($value) ? undef : 'null' )
      if $op eq 'presence.non_null';
    return ( !$present, $present ? 'forbidden' : undef )
      if $op eq 'presence.absent';
    return ( 0, 'invalid_type' ) unless $present;
    if ( $op eq 'value.compare_path' ) {
        my ( $related, $found ) =
          _related_at( $root // {}, $prepared->{path}, $limits, $work );
        return ( 0, 'missing_related_value' ) unless $found;
        my $comparison = $test->{comparison};
        my $ok;
        if ( $comparison eq 'eq' || $comparison eq 'neq' ) {
            my $same = equal( $value, $related, $limits, $work );
            $ok = $comparison eq 'eq' ? $same : !$same;
        }
        else {
            my $numeric = _numeric_order( $value, $related );
            my $left =
              $numeric
              ? _related_number( $value, $limits, $work, $subject_path, $root )
              : undef;
            my $right =
              $numeric
              ? _related_number( $related, $limits, $work, $prepared->{path},
                $root )
              : undef;
            my $order;
            if ( defined($left) && defined($right) ) {
                $order = $left->bcmp($right);
            }
            elsif ( kind($value) eq 'text' && kind($related) eq 'text' ) {
                text( $value,   $limits, $work );
                text( $related, $limits, $work );
                $order = $value cmp $related;
            }
            else { return ( 0, 'invalid_related_value_type' ) }
            $ok =
                $comparison eq 'gt'  ? $order > 0
              : $comparison eq 'gte' ? $order >= 0
              : $comparison eq 'lt'  ? $order < 0
              :                        $order <= 0;
        }
        return ( $ok ? 1 : 0, $ok ? undef : 'related_value_comparison' );
    }
    if ( $op eq 'value.eq' || $op eq 'value.neq' ) {
        my $same = equal( $value, $test->{value}, $limits, $work );
        return $op eq 'value.eq'
          ? ( $same, $same  ? undef               : 'not_equal' )
          : ( !$same, $same ? 'equal_to_excluded' : undef );
    }
    if ( $op eq 'membership.in' || $op eq 'membership.not_in' ) {
        my $same = 0;
        for ( @{ $test->{values} } ) {
            $same |= equal( $value, $_, $limits, $work );
        }
        return $op eq 'membership.in'
          ? ( $same, $same  ? undef      : 'not_included' )
          : ( !$same, $same ? 'excluded' : undef );
    }
    return ( 0, 'invalid_type' ) unless defined $value;
    my $kind = kind($value);
    if ( $op eq 'type.is' ) {
        my $type = $test->{type};
        $type = 'text' if $type eq 'string';
        my $numeric =
          ( $type eq 'decimal' || $kind eq 'number' && $type eq 'integer' )
          ? _related_number( $value, $limits, $work, $subject_path, $root )
          : undef;
        my $ok =
            $type eq 'integer' ? defined($numeric) && $numeric->is_int
          : $type eq 'decimal' ? defined($numeric)
          :                      $kind eq $type;
        return ( $ok, $ok ? undef : 'invalid_type' );
    }
    if ( $op =~ /\Atext\./ ) {
        return ( 0, 'invalid_type' ) unless $kind eq 'text';
        text( $value, $limits, $work );
        my ( $ok, $code );
        if ( $op eq 'text.nonblank' ) {
            $ok =
              $value !~ /[^\x00-\x7f]/
              ? ( $value =~ /[^ \t\r\n\f\x0b]/ )
              : ( $value =~ /[^\p{White_Space}]/ );
            $code = 'blank';
        }
        elsif ( $op eq 'text.length' ) {
            my $len = length($value);
            if ( my $bi = $prepared->{bounds_int} ) {
                $ok =
                     ( !exists( $bi->{exact} ) || $len == $bi->{exact} )
                  && ( !exists( $bi->{min} ) || $len >= $bi->{min} )
                  && ( !exists( $bi->{max} ) || $len <= $bi->{max} );
            }
            else {
                $ok = _within( $prepared->{bounds},
                    Selecto::ExactMath->rational($len) );
            }
            $code = 'invalid_text_length';
        }
        elsif ( $op eq 'text.pattern' ) {
            my ( $match, $error ) = $prepared->{pattern}->matches(
                $value,
                match    => $test->{match},
                limits   => $limits,
                work_ref => $work
            );
            _fail( 'evaluation_limit', 'portable pattern budget exceeded' )
              if defined($error) && $error eq 'evaluation_limit';
            return ( $match,
                $error // ( $match ? undef : 'pattern_mismatch' ) );
        }
        else {
            my $needle = $test->{text};
            $code = 'text_mismatch';
            $ok =
                $op eq 'text.prefix' ? index( $value, $needle ) == 0
              : $op eq 'text.suffix' ? length($needle) <= length($value)
              && substr( $value, length($value) - length($needle) ) eq $needle
              : index( $value, $needle ) >= 0;
        }
        return ( $ok ? 1 : 0, $ok ? undef : $code );
    }
    if ( $op =~ /\Anumber\./ ) {
        if (
               !ref($value)
            && !JSON::PP::is_bool($value)
            && (   $op eq 'number.integer'
                || defined( $prepared->{bound_i} )
                || ( $op eq 'number.range' && defined( $prepared->{min_i} ) ) )
          )
        {
            my $flags = B::svref_2object( \$value )->FLAGS;
            if ( ( ( $flags & B::SVf_POK() ) || ( $flags & B::SVf_IOK() ) )
                && "$value" =~ /\A-?(?:0|[1-9][0-9]{0,14})\z/ )
            {
                my $blen = do { use bytes; length($value) };
                if ( $blen <= $limits->get('max_rule_numeric_digits') ) {
                    spend( $limits, $work, $blen + 1 );
                    my $iv = 0 + $value;
                    if ( $op eq 'number.integer' ) {
                        return ( 1, undef );
                    }
                    if ( $op eq 'number.range' ) {
                        my $ok = (
                            !exists( $test->{include_min} )
                              || $test->{include_min}
                            ? $iv >= $prepared->{min_i}
                            : $iv > $prepared->{min_i}
                          )
                          && (
                            !exists( $test->{include_max} )
                            || $test->{include_max} ? $iv <= $prepared->{max_i}
                            : $iv < $prepared->{max_i}
                          );
                        return ( $ok ? 1 : 0, $ok ? undef : 'numeric_range' );
                    }
                    my $b = $prepared->{bound_i};
                    my $ok =
                        $op eq 'number.gt'  ? $iv > $b
                      : $op eq 'number.gte' ? $iv >= $b
                      : $op eq 'number.lt'  ? $iv < $b
                      :                       $iv <= $b;
                    return ( $ok ? 1 : 0, $ok ? undef : 'numeric_bound' );
                }
            }
        }
        my $number =
          _related_number( $value, $limits, $work, $subject_path, $root );
        return ( 0, 'invalid_type' ) unless defined $number;
        my ( $ok, $code );
        if ( $op eq 'number.integer' ) {
            $ok   = $number->is_int;
            $code = 'not_integer';
        }
        elsif ( $op eq 'number.range' ) {
            my ( $min, $max ) = (
                $number->bcmp( $prepared->{min} ),
                $number->bcmp( $prepared->{max} )
            );
            $ok =
              ( !exists( $test->{include_min} )
                  || $test->{include_min} ? $min >= 0 : $min > 0 )
              && ( !exists( $test->{include_max} )
                || $test->{include_max} ? $max <= 0 : $max < 0 );
            $code = 'numeric_range';
        }
        elsif ( $op eq 'number.multiple_of' ) {
            my $factor = $prepared->{factor};
            spend(
                $limits, $work,
                (
                    length( $number->numerator->bstr ) +
                      length( $number->denominator->bstr )
                ) * (
                    length( $factor->numerator->bstr ) +
                      length( $factor->denominator->bstr )
                )
            );
            $ok   = $number->copy->bdiv($factor)->is_int;
            $code = 'not_multiple';
        }
        else {
            my $cmp = $number->bcmp( $prepared->{bound} );
            $code = 'numeric_bound';
            $ok =
                $op eq 'number.gt'  ? $cmp > 0
              : $op eq 'number.gte' ? $cmp >= 0
              : $op eq 'number.lt'  ? $cmp < 0
              :                       $cmp <= 0;
        }
        return ( $ok ? 1 : 0, $ok ? undef : $code );
    }
    return ( 0, 'invalid_type' ) unless $kind eq 'collection';
    if ( $op eq 'collection.count' ) {
        my $cnt = scalar @$value;
        my $ok;
        if ( my $bi = $prepared->{bounds_int} ) {
            $ok =
                 ( !exists( $bi->{exact} ) || $cnt == $bi->{exact} )
              && ( !exists( $bi->{min} ) || $cnt >= $bi->{min} )
              && ( !exists( $bi->{max} ) || $cnt <= $bi->{max} );
        }
        else {
            $ok = _within( $prepared->{bounds},
                Selecto::ExactMath->rational($cnt) );
        }
        return ( $ok ? 1 : 0, $ok ? undef : 'invalid_collection_count' );
    }
    if ( $op eq 'collection.sum' ) {
        my $total = Selecto::ExactMath->rational(0);
        for (@$value) {
            my ( $part, $found ) = at( $_, $prepared->{path} );
            return ( 0, 'missing_sum_field' ) unless $found;
            my $number = number( $part, $limits, $work, 0 );
            return ( 0, 'invalid_type' ) unless defined $number;
            spend( $limits, $work,
                length( $total->numerator->bstr ) +
                  length( $total->denominator->bstr ) +
                  length( $number->numerator->bstr ) +
                  length( $number->denominator->bstr ) );
            $total->badd($number);
        }
        my $ok = _within( $prepared->{bounds}, $total );
        return ( $ok, $ok ? undef : 'invalid_collection_sum' );
    }

    # Each part keeps its exact number beside it. Inside native write
    # preparation (after physical projection) a native float, as SQLite
    # returns a stored fractional decimal, is compared by the shortest
    # decimal that reads back as the same double: equal exactly when the
    # stored values are. Any other number without an exact decimal is
    # refused, as collection.sum refuses it.
    my @seen;
    for my $row (@$value) {
        return ( 0, 'invalid_collection_item' ) unless ref($row) eq 'HASH';
        my @tuple;
        for my $path ( @{ $test->{paths} } ) {
            my ( $part, $found ) = at( $row, $path );
            return ( 0, 'missing_unique_field' ) unless $found;
            my $number;
            if ( kind($part) eq 'number' ) {
                $number = number( $part, $limits, $work, 0 ) // (
                    $NATIVE_DECIMALS
                    ? _native_decimal( $part, $limits, $work )
                    : undef
                );
                return ( 0, 'invalid_type' ) unless defined $number;
            }
            push @tuple, [ $part, $number ];
        }
        for my $prior (@seen) {
            spend( $limits, $work );
            my $same = 1;
            for ( 0 .. $#tuple ) {
                my ( $left, $right ) = ( $tuple[$_], $prior->[$_] );
                $same &&=
                     defined( $left->[1] )
                  && defined( $right->[1] )
                  ? $left->[1]->bcmp( $right->[1] ) == 0
                  : equal( $left->[0], $right->[0], $limits, $work );
            }
            return ( 0, 'duplicate_collection_value' ) if $same;
        }
        push @seen, \@tuple;
    }
    return ( 1, undef );
}

sub dependencies {
    my ( $class, $prepared ) = @_;
    my $op = $prepared->{op};
    my @paths;
    if ( $op eq 'path.test' ) {
        push @paths, [ { root => 1 }, @{ $prepared->{path} } ];
        for my $path ( @{ $class->dependencies( $prepared->{children}[0] ) } ) {
            push @paths,
              ref( $path->[0] ) eq 'HASH' && $path->[0]{root}
              ? $path
              : [ { root => 1 }, @{ $prepared->{path} }, @$path ];
        }
        return \@paths;
    }
    if ( $op eq 'collection.sum' ) {
        push @paths, [ { each => 1 }, @{ $prepared->{path} } ];
    }
    elsif ( $op eq 'collection.unique_by' ) {
        push @paths, [ { each => 1 }, @$_ ] for @{ $prepared->{test}{paths} };
    }
    elsif ( $op eq 'value.compare_path' ) {
        push @paths, [ { root => 1 }, @{ $prepared->{path} } ];
    }
    elsif ( $op =~ /\A(?:value\.|membership\.)/ ) {
        push @paths, [ { complete => 1 } ];
    }
    push @paths, @{ $class->dependencies($_) }
      for @{ $prepared->{children} // [] };
    return \@paths;
}

sub _related_at {
    my ( $root, $path, $limits, $work ) = @_;
    my $value = $root;
    for my $segment (@$path) {
        spend( $limits, $work,
            ref($value) eq 'HASH' ? scalar( keys %$value ) + 1 : 1 );
        return ( undef, 0 )
          unless ref($value) eq 'HASH' && exists( $value->{$segment} );
        $value = $value->{$segment};
    }
    return ( $value, 1 );
}

sub _related_number {
    my ( $value, $limits, $work, $path, $root ) = @_;
    return
         if !defined($value)
      || defined( reftype($value) )
      || JSON::PP::is_bool($value);
    my $flags = B::svref_2object( \$value )->FLAGS;
    unless ( ( $flags & B::SVf_POK() ) || ( $flags & B::SVf_IOK() ) ) {
        return
             unless $NATIVE_DECIMALS
          && ref($path) eq 'ARRAY'
          && @$path == 1
          && exists( $NATIVE_DECIMALS->{fields}{ $path->[0] } )
          && ref($root) eq 'HASH'
          && exists( $root->{ $path->[0] } )
          && !defined( reftype( $root->{ $path->[0] } ) )
          && pack( 'F', $value ) eq $NATIVE_DECIMALS->{fields}{ $path->[0] }
          && pack( 'F', $root->{ $path->[0] } ) eq
          $NATIVE_DECIMALS->{fields}{ $path->[0] };
        return _native_decimal( $value, $limits, $work );
    }
    return number( $value, $limits, $work, 0 );
}

# The exact number of a native double: the shortest decimal that reads back
# as the same double. undef for infinities and NaN.
sub _native_decimal {
    my ( $value, $limits, $work ) = @_;
    my $decimal;
    for my $precision ( 1 .. 17 ) {
        spend( $limits, $work );
        my $text = sprintf( '%.*g', $precision, $value );
        if ( pack( 'F', 0 + $text ) eq pack( 'F', $value ) ) {
            $decimal = $text;
            last;
        }
    }
    return unless defined $decimal;
    spend(
        $limits, $work,
        do { use bytes; length($decimal) }
          + 1
    );
    _fail( 'evaluation_limit',
        'native decimal exponent exceeds its digit limit' )
      if $decimal =~ /[eE]([+-]?[0-9]+)\z/
      && abs($1) > $limits->get('max_rule_numeric_digits');
    $decimal = Selecto::ExactMath->decimal_text($decimal) if $decimal =~ /[eE]/;
    return number( $decimal, $limits, $work, 0 );
}

package Selecto::RuleTest::_NativeDecimalScope;
sub DESTROY { $_[0]{restore}->() }
1;
