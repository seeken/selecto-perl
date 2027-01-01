package Selecto::InsertAdmission;

use 5.034;
use strict;
use warnings;
use Scalar::Util   qw(blessed looks_like_number reftype);
use Selecto::Error ();

# The standalone QueryEnforcement scalar evaluator has a portable, untyped
# contract. Governed insert admission instead validates domain-typed scalars,
# then asks an adapter to compare a prospective row using actual storage types.
sub prepare {
    my ( $class, $predicate, $assignments, $types ) = @_;
    my ( %values, %used );
    my @pending = ($predicate);
    while ( my $expression = pop @pending ) {
        _unsupported()
          unless blessed($expression)
          && $expression->isa('Selecto::Expression');
        my $kind = $expression->kind;
        my $args = $expression->arguments;
        if ( $kind eq 'and' || $kind eq 'or' ) {
            _unsupported()
              unless ref( $args->[0] ) eq 'ARRAY' && @{ $args->[0] };
            push @pending, @{ $args->[0] };
            next;
        }
        if ( $kind eq 'not' ) { push @pending, $args->[0]; next; }
        _unsupported()
          unless $kind =~
          /\A(?:eq|ne|gt|gte|lt|lte|in|not_in|is_null|not_null)\z/;
        my $operand = $args->[0];
        _unsupported() unless blessed($operand) && $operand->kind eq 'field';
        my $field = $operand->arguments->[0];
        _unsupported() unless exists( $types->{$field} ) && $field !~ /\./;
        my $type = lc( $types->{$field} // '' );
        $type = 'string'  if $type eq 'text' || $type eq 'citext';
        $type = 'integer' if $type eq 'bigint';
        $type = 'decimal' if $type eq 'float';
        _unsupported()
          unless $type =~ /\A(?:integer|decimal|string|boolean|uuid)\z/;
        Selecto::Error->throw(
            'query_rule_not_evaluable',
            "the insert sets no $field, which the insert policy limits: set it,"
              . ' or give the engine the tenant if it is the tenant column',
            { field => $field }
        ) unless exists $assignments->{$field};
        my $value = $assignments->{$field};

        if ( blessed($value) && $value->isa('Selecto::Write::Expression') ) {
            _not_evaluable($field) unless $value->kind eq 'literal';
            $value = $value->arguments->[0];
        }
        $values{$field} = _candidate_value( $type, $value, $field );
        $used{$field}   = $type;
        next if $kind eq 'is_null' || $kind eq 'not_null';
        my @expected;
        if ( $kind eq 'in' || $kind eq 'not_in' ) {
            _unsupported()
              unless ref( $args->[1] ) eq 'ARRAY' && @{ $args->[1] };
            @expected = @{ $args->[1] };
        }
        else {
            _unsupported()
              unless blessed( $args->[1] ) && $args->[1]->kind eq 'literal';
            @expected = ( $args->[1]->arguments->[0] );
        }
        _value( $type, $_, $field ) for @expected;
    }
    return { values => \%values, types => \%used };
}

# A candidate is bound to the storage check exactly as given. An integer
# candidate may carry a sign or leading zeros ('010', '+10'): it is the same
# integer (query_enforced_scalar v2), checked for range in its plain form.
# A value that the type cannot hold is refused as such; one that it can, in a
# form that the check does not compare, is left to _not_evaluable.
sub _candidate_value {
    my ( $type, $value, $field ) = @_;
    _invalid_value( $field, $type )
      unless !defined($value) || _holds( $type, $value );
    if (   $type eq 'integer'
        && defined($value)
        && !ref($value)
        && "$value" =~ /\A([+-]?)0*([0-9]+)\z/ )
    {
        my $plain = ( $1 eq '-' && $2 ne '0' ? '-' : '' ) . $2;
        _value( $type, $plain, $field );
        return $value;
    }
    return _value( $type, $value, $field );
}

# Refuses a value that is assigned to a column of a type that cannot hold it, for
# any write. No condition reads the column here, so a number that only some
# databases read (another base, not finite) is refused as well.
sub check_assigned {
    my ( $class, $type, $value, $field ) = @_;
    if ( blessed($value) && $value->isa('Selecto::Write::Expression') ) {
        my $kind = $value->kind;
        $class->check_assigned( $type, $_, $field )
          for $kind eq 'literal' ? @{ $value->arguments }
          : $kind eq 'coalesce'  ? @{ $value->arguments->[0] }
          :                        ();
        return;
    }
    return
      if !defined($value)
      || blessed($value) && $value->isa('Selecto::Expression');
    $type = lc( $type // '' );
    $type = 'string'  if $type eq 'text' || $type eq 'citext';
    $type = 'integer' if $type eq 'bigint';
    $type = 'decimal' if $type eq 'float';
    _invalid_value( $field, $type )
      if $type =~ /\A(?:integer|decimal|string|boolean|uuid)\z/
      ? !_holds( $type, $value )
      || $type =~ /\A(?:integer|decimal)\z/ && "$value" =~ /[xob_n]/i
      : $type =~ /\A(?:date|time|utc_datetime|naive_datetime)\z/
      && !_holds_moment( $type, $value );
    return;
}

# A date of the calendar, a time, or both. A moment may leave out its time, its
# seconds and its zone.
sub _holds_moment {
    my ( $type, $value ) = @_;
    return 0 if ref $value;
    my $clock = qr/([0-9]{1,2}):([0-9]{2})(?::([0-9]{2})(?:\.[0-9]+)?)?/;
    my $zone  = qr/ ?(?:Z|[+-][0-9]{2}(?::?[0-9]{2}(?::?[0-9]{2})?)?)/i;
    my ( $year, $month, $day, @clock );
    if ( $type eq 'time' ) {
        return 0 unless @clock = "$value" =~ /\A\s*$clock(?:$zone)?\s*\z/;
    }
    else {
        my $rest = $type eq 'date' ? '' : "(?:[T ]$clock(?:$zone)?)?";
        ( $year, $month, $day, @clock ) =
          "$value" =~ /\A\s*([0-9]{4,6})-([0-9]{2})-([0-9]{2})$rest\s*\z/
          or return 0;
        my @days = ( 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 );
        $days[1] = 29
          if $year % 4 == 0 && ( $year % 100 != 0 || $year % 400 == 0 );
        return 0
          if $month < 1
          || $month > 12
          || $day < 1
          || $day > $days[ $month - 1 ];
    }
    my ( $hour, $minute, $second ) = map { $_ // 0 } @clock[ 0 .. 2 ];
    return $hour <= 24 && $minute <= 59 && $second <= 60 ? 1 : 0;
}

# Whether a value is one of the type, in whatever form: a number with spaces or
# leading zeros, in another base or not finite, a boolean as a word, a uuid in
# another spelling. No two parts of a pattern that repeat take the same characters.
sub _holds {
    my ( $type, $value ) = @_;
    return $type eq 'boolean' && ( blessed($value) // '' ) =~ /::Boolean\z/
      ? 1
      : 0
      if ref $value;
    my $text  = "$value";
    my $based = qr/0x[0-9a-f_]+|0o[0-7_]+|0b[01_]+/i;
    if ( $type eq 'integer' ) {
        return 1 if $text     =~ /\A\s*[+-]?$based\s*\z/;
        return 0 unless $text =~ /\A\s*([+-]?)([0-9]+)\s*\z/;
        my ( $sign, $digits ) = ( $1, $2 );
        $digits =~ s/\A0+(?=[0-9])//;
        my $maximum =
          $sign eq '-' ? '9223372036854775808' : '9223372036854775807';
        return length($digits) < length($maximum)
          || length($digits) == length($maximum) && $digits le $maximum ? 1 : 0;
    }
    if ( $type eq 'decimal' ) {
        my $plain = qr/(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:e[+-]?[0-9]+)?/i;
        return $text =~ /\A\s*[+-]?(?:$plain|$based|inf(?:inity)?|nan)\s*\z/i
          ? 1
          : 0;
    }
    return $text =~ /\A(?:[01]|true|false)\z/i ? 1 : 0 if $type eq 'boolean';
    return _uuid_text($text)                           if $type eq 'uuid';
    return 1;
}

# Text that PostgreSQL reads as a uuid.
sub _uuid_text {
    my ($text) = @_;
    my $uuid = qr/[0-9a-f]{4}(?:-?[0-9a-f]{4}){7}/i;
    return $text =~ /\A(?:$uuid|\{$uuid\})\z/ ? 1 : 0;
}

sub _value {
    my ( $type, $value, $field ) = @_;
    return undef unless defined $value;
    if ( defined( reftype($value) ) ) {

        # Read only the canonical Boolean scalar, without overload or tied
        # callbacks. Other domain types still require ordinary scalar values.
        my $class = blessed($value) // '';
        _not_evaluable($field)
          unless $type eq 'boolean'
          && $class =~
/\A(?:JSON::PP::Boolean|JSON::XS::Boolean|Types::Serialiser::Boolean)\z/
          && ( reftype($value) // '' ) eq 'SCALAR';
        $value = $$value;
        _not_evaluable($field)
          unless defined($value) && !defined( reftype($value) );
    }
    my $text = "$value";
    if ( $type eq 'integer' ) {
        _not_evaluable($field) unless $text =~ /\A-?(?:0|[1-9][0-9]*)\z/;
        my $digits = $text;
        $digits =~ s/^-//;
        my $maximum =
          $text =~ /^-/ ? '9223372036854775808' : '9223372036854775807';
        _not_evaluable($field)
          if length($digits) > length($maximum)
          || ( length($digits) == length($maximum) && $digits gt $maximum );
    }
    elsif ( $type eq 'decimal' ) {
        _not_evaluable($field)
          unless $text =~
          /\A-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?\z/;
    }
    elsif ( $type eq 'boolean' ) {
        _not_evaluable($field) unless $text =~ /\A[01]\z/;
    }
    elsif ( $type eq 'uuid' ) {

        # Canonical text only (lower-case, hyphenated), as stored.
        _not_evaluable($field)
          unless $text =~
          /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/;
    }
    elsif ( looks_like_number($value) ) {

        # Preserve the existing portable refusal of native/non-finite scalars.
        _not_evaluable($field)
          unless $text =~
/\A[ \t\r\n\f\x0b]*[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?[ \t\r\n\f\x0b]*\z/;
    }
    return $value;
}

sub _invalid_value {
    my ( $field, $type ) = @_;
    Selecto::Error->throw(
        'invalid_value',
        "the assigned value is no value of type $type",
        { field => $field, type => $type }
    );
}

sub _not_evaluable {
    my ($field) = @_;
    Selecto::Error->throw(
        'query_rule_not_evaluable',
        'insert policy requires an explicit canonical typed scalar',
        { field => $field }
    );
}

sub _unsupported {
    Selecto::Error->throw( 'query_rule_unsupported_predicate',
        'insert policy is outside the supported typed storage subset' );
}

1;
