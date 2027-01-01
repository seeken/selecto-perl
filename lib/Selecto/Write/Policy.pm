package Selecto::Write::Policy;

use 5.034;
use strict;
use warnings;
no overloading;
use Scalar::Util                   qw(blessed reftype);
use JSON::PP                       ();
use Math::BigRat                   ();
use Selecto::ExactMath             ();
use Selecto::Error                 ();
use Selecto::Domain::QueryContract ();
use Selecto::Expression            ();
use Selecto::QueryEnforcement      ();

sub _fail {
    my ( $code, $message, %details ) = @_;
    Selecto::Error->throw( $code, $message, { code => $code, %details } );
}

sub _plain {
    return Selecto::Domain::QueryContract->copy_declaration(
        { value => $_[0] } )->{value};
}

sub _true {
    my ($value) = @_;
    return $$value == 1
      if ( reftype($value) // '' ) eq 'SCALAR' && JSON::PP::is_bool($value);
    return defined($value) && !defined( reftype($value) ) && $value eq '1';
}

sub normalize_cardinality {
    my ( $class, $raw ) = @_;
    my $value = _plain($raw);
    return 'many' if defined($value) && !ref($value) && $value eq 'many';
    if ( ref($value) eq 'ARRAY' ) {
        my ( $kind, @counts ) = @$value;
        if ( defined($kind) && !ref($kind) ) {
            my $arity =
                $kind eq 'between'                          ? 2
              : $kind =~ /\A(?:exactly|at_most|at_least)\z/ ? 1
              :                                               0;
            if (   $arity
                && @counts == $arity
                && !grep { !defined($_) || ref($_) || !/\A\d{1,9}\z/ } @counts )
            {
                @counts = map { 0 + $_ } @counts;
                return [ $kind, @counts ]
                  if ( $kind ne 'exactly' || $counts[0] > 0 )
                  && ( $kind ne 'between' || $counts[1] >= $counts[0] );
            }
        }
    }
    _fail( 'invalid_expected_cardinality',
        'invalid expected write cardinality' );
}

sub cardinality_bounds {
    my ( $class, $value ) = @_;
    $value = $class->normalize_cardinality($value);
    return [ 0, undef ] if !ref($value);
    return [ $value->[1], $value->[1] ] if $value->[0] eq 'exactly';
    return [ 0, $value->[1] ] if $value->[0] eq 'at_most';
    return [ $value->[1], undef ] if $value->[0] eq 'at_least';
    return [ $value->[1], $value->[2] ];
}

sub resolve_cardinality {
    my ( $class, $spec, $requested ) = @_;
    my $input = _plain( { spec => $spec, requested => $requested } );
    ( $spec, $requested ) = @{$input}{qw(spec requested)};
    _fail( 'invalid_write_policy', 'write operation policy must be an object' )
      unless ref($spec) eq 'HASH';
    my $ceiling =
      exists( $spec->{expected_cardinality} ) ? $spec->{expected_cardinality}
      : defined($requested)
      && _true( $spec->{bulk} ) ? 'many'
      : [ 'exactly', 1 ];
    $ceiling = $class->normalize_cardinality($ceiling);
    return $ceiling unless defined $requested;
    $requested = $class->normalize_cardinality($requested);
    my ( $want, $allow ) = (
        $class->cardinality_bounds($requested),
        $class->cardinality_bounds($ceiling)
    );
    _fail(
        'expected_cardinality_policy_violation',
        'caller cardinality cannot weaken domain policy',
        domain_expected_cardinality    => $ceiling,
        requested_expected_cardinality => $requested
      )
      unless $want->[0] >= $allow->[0]
      && (!defined( $allow->[1] )
        || defined( $want->[1] ) && $want->[1] <= $allow->[1] );
    return $requested;
}

sub normalize_returning {
    my ( $class, $raw ) = @_;
    my $value = _plain($raw);
    return 'none' unless defined $value;
    return $$value ? 'all' : 'none' if JSON::PP::is_bool($value);
    if ( !ref($value) ) {
        return 'none' if $value =~ /\A(?:0|minimal|count|none)\z/;
        return 'all'  if $value =~ /\A(?:1|all|record|records)\z/;
    }
    return $value
      if ref($value) eq 'ARRAY'
      && !grep { !defined($_) || ref($_) || !/\A[A-Za-z_][A-Za-z0-9_]*\z/ }
      @$value;
    _fail( 'invalid_returning_policy', 'invalid write returning policy' );
}

sub resolve_returning {
    my ( $class, $spec, $requested, $fields, %options ) = @_;
    my $input =
      _plain( { spec => $spec, requested => $requested, fields => $fields } );
    ( $spec, $requested, $fields ) = @{$input}{qw(spec requested fields)};
    _fail( 'invalid_write_policy',
        'write operation policy and field registry must be objects' )
      unless ref($spec) eq 'HASH' && ref($fields) eq 'HASH';
    my %caps_set = map { $_ => 1 } @{ $options{capabilities} // [] };
    my $ceiling  = $class->normalize_returning( $spec->{returning} );
    $ceiling = 'all'
      if ref($requested) eq 'ARRAY' && !exists( $spec->{returning} );
    my $value =
      defined($requested) ? $class->normalize_returning($requested) : $ceiling;
    my $subset =
      !ref($value) && $value eq 'none' || !ref($ceiling) && $ceiling eq 'all';

    if ( ref($value) eq 'ARRAY' && ref($ceiling) eq 'ARRAY' ) {
        my %allowed = map { $_ => 1 } @$ceiling;
        $subset = !grep { !$allowed{$_} } @$value;
    }
    _fail(
        'returning_policy_violation',
        'caller returning policy exceeds domain policy',
        domain_returning    => $ceiling,
        requested_returning => $value
    ) unless $subset;
    my $stored = sub {
        !( ( ref( $fields->{ $_[0] } ) eq 'HASH' )
            && ref( $fields->{ $_[0] }{computed} ) eq 'HASH' );
    };
    my $lacks_cap = sub {
        my $meta =
          ref( $fields->{ $_[0] } ) eq 'HASH' ? $fields->{ $_[0] } : {};
        return
             unless defined( $meta->{capability} )
          && !ref( $meta->{capability} )
          && length( $meta->{capability} );
        return $caps_set{ $meta->{capability} } ? undef : "$meta->{capability}";
    };
    my $readable = sub {
        my $meta =
          ref( $fields->{ $_[0] } ) eq 'HASH' ? $fields->{ $_[0] } : {};
        return 0 if _true( $meta->{hidden} ) || _true( $meta->{write_only} );
        return 0
          if exists( $meta->{selectable} ) && !_true( $meta->{selectable} );
        return 0 if defined $lacks_cap->( $_[0] );
        return 1;
    };
    my @returned =
        !ref($value)
      ? $value eq 'all'
          ? sort grep { $stored->($_) && $readable->($_) } keys %$fields
          : ()
      : @$value;
    my %seen;
    for my $field (@returned) {
        _fail(
            'duplicate_returning_identifier',
            'returning identifiers must be distinct',
            field => $field
        ) if $seen{$field}++;
        _fail(
            'undeclared_write_identifier',
            'returning field must be declared on the write source',
            field           => $field,
            identifier_kind => 'returning'
        ) unless exists $fields->{$field};
        _fail(
            'write_capability_missing',
            'write returning requires stored root fields',
            field => $field
        ) unless $stored->($field);
        Selecto::Error->throw( 'invalid_field', 'Field is unavailable.' )
          if ref( $fields->{$field} ) eq 'HASH'
          && _true( $fields->{$field}{write_only} );
        my $cap = $lacks_cap->($field);
        _fail(
            'hidden_field',
"write returning cannot expose field $field without capability $cap",
            field      => $field,
            capability => $cap,
        ) if defined $cap;
        _fail(
            'hidden_field',
            "write returning cannot expose unreadable field $field",
            field => $field
        ) unless $readable->($field);
    }
    return \@returned;
}

sub _has_write_once_guard {
    my ( $predicate, $field ) = @_;
    return 0
      unless blessed($predicate) && ref($predicate) eq 'Selecto::Expression';
    if ( $predicate->kind eq 'and' ) {
        return
          scalar( grep { _has_write_once_guard( $_, $field ) }
              @{ $predicate->arguments->[0] } );
    }
    return 0 unless $predicate->kind eq 'is_null';
    my $operand = $predicate->arguments->[0];
    return
         blessed($operand)
      && ref($operand) eq 'Selecto::Expression'
      && $operand->kind eq 'field'
      && $operand->arguments->[0] eq $field;
}

sub required_for {
    my ( $class, $spec, $operation ) = @_;
    return 0 if $operation eq 'delete';
    return 1
      if ( $operation eq 'insert' || $operation eq 'upsert' )
      && _true( $spec->{required} );
    return scalar grep {
             $_ eq $operation
          || $operation eq 'upsert' && ( $_ eq 'insert' || $_ eq 'update' )
    } @{ $spec->{required_on} // [] };
}

sub forbidden_for {
    my ( $class, $spec, $operation ) = @_;
    return
      scalar
      grep { $_ eq $operation || $operation eq 'upsert' && $_ eq 'insert' }
      @{ $spec->{forbidden_on} // [] };
}

# Whether a relationship needs a row: `required` stands beside its `write` or in
# it. Two values that differ are undef.
sub _relationship_required {
    my ($spec) = @_;
    my $write  = ref( $spec->{write} ) eq 'HASH' ? $spec->{write} : {};
    my @stated = map { _true( $_->{required} ) ? 1 : 0 }
      grep { defined $_->{required} } $spec, $write;
    return @stated == 2 && $stated[0] != $stated[1] ? undef : $stated[0] // 0;
}

sub relationship_required {
    my ( $class, $spec ) = @_;
    return _relationship_required($spec) // _fail(
        'invalid_domain',
        'a relationship states required twice, with two values',
        code => 'relationship_required_conflict'
    );
}

sub has_collection_flags {
    my ( $class, $relationships ) = @_;
    return scalar grep {
        my $s = $relationships->{$_};
        ref($s) eq 'HASH'
          && !_true( $s->{host_persisted} )
          && ( ( _relationship_required($s) // 1 )
            || grep { exists $s->{$_} || exists( ( $s->{write} // {} )->{$_} ) }
            qw(min_items max_items unique_by) )
    } keys %{ $relationships // {} };
}

sub flat_relationships {
    my ( $class, $writes, $operation ) = @_;
    return unless $operation eq 'insert' || $operation eq 'upsert';
    for my $spec ( values %{ $writes->{relationships} // {} } ) {
        next unless ref($spec) eq 'HASH';
        next if _true( $spec->{host_persisted} );
        Selecto::Write::Limits->refuse_unreadable_bounds($spec);
        _fail( 'invalid_graph',
            'creation requires its declared child collection' )
          if $class->relationship_required($spec)
          || (
            (
                ( $spec->{write} // {} )->{min_items} // $spec->{min_items} // 0
            ) > 0
          );
    }
}

sub collection {
    my ( $class, $spec, $rows, $domain ) = @_;
    Selecto::Write::Limits->refuse_unreadable_bounds($spec);
    my $min = ( $spec->{write} // {} )->{min_items} // $spec->{min_items} // 0;
    $min = 1 if $class->relationship_required($spec) && $min < 1;
    my $max = ( $spec->{write} // {} )->{max_items} // $spec->{max_items};
    _fail( 'invalid_graph', 'final collection violates its item bounds' )
      if @$rows < $min || defined($max) && @$rows > $max;
    for my $group (
        @{ ( $spec->{write} // {} )->{unique_by} // $spec->{unique_by} // [] } )
    {
        my %seen;
        for my $row (@$rows) {
            _fail( 'required_data_rule_pending',
                'unique collection fields must be known' )
              if grep {
                    !exists $row->{$_}
                  || ref( $row->{$_} )
                  && !JSON::PP::is_bool( $row->{$_} )
              } @$group;
            my $key = JSON::PP->new->canonical->encode(
                [
                    map {
                        my $type  = $domain->fields->{$_} // 'string';
                        my $value = $row->{$_};
                        if ( defined($value)
                            && $type =~ /\A(?:integer|decimal|number|float)\z/ )
                        {
                            _fail(
                                'required_data_rule_pending',
                                'unique numeric value must be exact'
                              )
                              if ref($value)
                              || length("$value") > 4096
                              || "$value" !~
/\A[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]{1,4})?\z/;
                            $value = Selecto::ExactMath->rational($value)->bstr;
                        }
                        elsif ( defined($value) && $type eq 'boolean' ) {
                            $value =
                              JSON::PP::is_bool($value)
                              ? ( $$value ? '1' : '0' )
                              : "$value";
                            _fail(
                                'required_data_rule_pending',
                                'unique boolean value must be known'
                            ) unless $value =~ /\A[01]\z/;
                        }
                        defined($value) ? [ $type, "$value" ] : ['null']
                    } @$group
                ]
            );
            _fail( 'invalid_graph', 'final collection violates unique_by' )
              if $seen{$key}++;
        }
    }
}

sub _is_null_assignment {
    my ($value) = @_;
    if ( blessed($value) && ref($value) eq 'Selecto::Write::Expression' ) {
        return 0 unless $value->kind eq 'literal';
        $value = $value->arguments->[0];
    }
    return !defined($value) ? 1 : 0;
}

sub _missing {
    my ( $assignments, $field, $trusted ) = @_;
    return 1 unless exists $assignments->{$field};
    my $value = $assignments->{$field};
    if ( blessed($value) && ref($value) eq 'Selecto::Write::Expression' ) {
        return 0 if $trusted && $value->kind eq 'current_timestamp';
        return 1 unless $value->kind eq 'literal';
        $value = $value->arguments->[0];
    }
    return !defined($value) || !ref($value) && $value !~ /\S/;
}

# Native governance calls this after authoritative tenant scoping and before
# authorization. Policy copies must be retained by the caller, because
# write-once guards and normalized result/cardinality metadata are executable.
sub apply {
    my ( $class, $command, $raw_writes, $fields, %options ) = @_;
    return $class->_apply( $command, _plain( $raw_writes // {} ), $fields,
        %options );
}

# Engine governance has admitted the domain's write contract already. Read
# that contract in place; copies retained on commands are still independent.
# Public apply continues to admit/copy arbitrary caller declarations above.
sub _apply {
    my ( $class, $command, $writes, $fields, %options ) = @_;
    _fail( 'invalid_domain', 'writes must be an object' )
      unless ref($writes) eq 'HASH';
    my $operation = $command->operation;
    my $spec =
      ref( $writes->{operations} ) eq 'HASH'
      ? $writes->{operations}{$operation}
      : undef;

    # Missing operation grants are diagnosed by governance; field constraints
    # still apply to children whose operation grant comes from their edge.
    $spec = {} unless ref($spec) eq 'HASH';
    my $metadata = $command->metadata;

    # Asked before a write-once guard joins the command's own filter.
    my $filtered = _true( $spec->{require_filter} )
      && ( $options{filtered} // _caller_filtered($command) );
    if (   exists( $spec->{expected_cardinality} )
        || exists( $metadata->{expected_cardinality} ) )
    {
        my $requested    = $metadata->{expected_cardinality};
        my $legacy_count = $command->expected_count;
        _fail( 'invalid_write',
            'legacy write count must be a finite nonnegative integer' )
          if defined($legacy_count)
          && ( ref($legacy_count) || $legacy_count !~ /\A\d{1,9}\z/ );
        if ( exists( $metadata->{expected_cardinality} )
            && defined( $command->expected_count ) )
        {
            my ( $minimum, $maximum ) =
              @{ $class->cardinality_bounds($requested) };
            _fail( 'invalid_expected_cardinality',
                'legacy exact count conflicts with declared write cardinality' )
              if ref($legacy_count)
              || $legacy_count !~ /\A\d{1,9}\z/
              || $legacy_count < $minimum
              || defined($maximum) && $legacy_count > $maximum;

            # The old exact count is an additional caller constraint, not a
            # default that governance may discard when a range is also given.
            $requested =
              $legacy_count == 0
              ? [ 'between', 0, 0 ]
              : [ 'exactly', 0 + $legacy_count ];
        }
        $requested =
          $legacy_count == 0
          ? [ 'between', 0, 0 ]
          : [ 'exactly', $legacy_count ]
          if !defined($requested) && defined($legacy_count);
        $requested //= 'many';
        my $resolved = $class->resolve_cardinality( $spec, $requested );
        $metadata->{expected_cardinality} = $resolved;
        $command = $command->_with(
              expected_count => defined($legacy_count) ? $legacy_count
            : ref($resolved) && $resolved->[0] eq 'exactly' ? $resolved->[1]
            :                                                 undef
        );
    }

   # A limit that nobody declares is one row, and any number with bulk. The rows
   # that a complete set leaves out are not counted.
    elsif ( $operation =~ /\A(?:update|delete)\z/
        && !$options{any_count}
        && !_true( $spec->{bulk} ) )
    {
        my $count = $command->expected_count;
        _fail(
            'expected_cardinality_policy_violation',
            'a write of more than one row needs bulk on the operation',
            domain_expected_cardinality    => [ 'exactly', 1 ],
            requested_expected_cardinality => $count // 'many'
        ) unless defined($count) && !ref($count) && "$count" =~ /\A0*[01]\z/;
    }
    if ( !$options{reference_only}
        && ( exists $spec->{returning} || defined $metadata->{returning} ) )
    {
        my $had_request = defined $metadata->{returning};
        my $requested   = $metadata->{returning};
        $requested = 'none'
          if !defined($requested) || ref($requested) eq 'ARRAY' && !@$requested;
        my $resolved = $class->resolve_returning( $spec, $requested, $fields,
            capabilities => $options{capabilities}, );
        if ( $had_request || @$resolved ) {
            $metadata->{returning} = $resolved;
        }
        else {
            delete $metadata->{returning};
        }
    }
    my $assignments = $command->assignments;
    my $field_specs =
      ref( $writes->{fields} ) eq 'HASH' ? $writes->{fields} : {};
    my $updates = [];
    if ( $operation eq 'upsert' ) {
        $updates = _plain( $metadata->{upsert_update_fields} // [] );
        _fail( 'invalid_write',
            'upsert update fields must be an array of field identifiers' )
          unless ref($updates) eq 'ARRAY'
          && !grep { !defined($_) || ref($_) || !/\A[A-Za-z_][A-Za-z0-9_]*\z/ }
          @$updates;
    }
    my %updates = map { $_ => 1 } @$updates;
    if ( $operation ne 'delete' && !$options{reference_only} ) {
        my @missing = sort grep {
            my $field_spec = $field_specs->{$_};
            my $required   = ref($field_spec) eq 'HASH'
              && $class->required_for( $field_spec, $operation );
            my $field = $_;
            my $update_emptied =
                 $operation eq 'update'
              && ref($field_spec) eq 'HASH'
              && _true( $field_spec->{required} )
              && exists( $assignments->{$field} )
              && _is_null_assignment( $assignments->{$field} );
            $update_emptied
              || $required
              && (
                $operation eq 'upsert'
                && grep( { $_ eq 'update' }
                    @{ $field_spec->{required_on} // [] } )
                && !$updates{$field}
                || !grep( { $_ eq $field } @{ $options{bound_fields} // [] } )
                && _missing(
                    $assignments,
                    $field,
                    scalar grep { $_ eq $field }
                      _trusted_fields( $options{trusted_field} )
                )
              );
        } keys %$field_specs;
        _fail(
            'missing_required_write_fields',
            'required write fields are missing',
            fields => \@missing
        ) if @missing;
    }
    if ( $operation eq 'upsert' ) {
        for my $field (@$updates) {
            my $field_spec = $field_specs->{$field};
            next unless ref($field_spec) eq 'HASH';
            my ($reason) = grep { _true( $field_spec->{$_} ) }
              qw(immutable write_once server_managed);
            $reason //= 'forbidden_on'
              if $class->forbidden_for( $field_spec, 'update' );
            _fail(
                'write_field_not_writable',
                'upsert conflict branch cannot rewrite a protected field',
                field  => $field,
                reason => $reason
            ) if defined $reason;
        }
    }
    if ( $operation ne 'delete' ) {
        for my $field ( sort keys %$assignments ) {
            my $field_spec = $field_specs->{$field};
            next unless ref($field_spec) eq 'HASH';
            next
              if grep { $field eq $_ }
              _trusted_fields( $options{trusted_field} );
            _fail(
                'write_field_not_writable',
                'field is forbidden for this operation',
                field  => $field,
                reason => 'forbidden_on'
            ) if $class->forbidden_for( $field_spec, $operation );
            _fail(
                'write_field_not_writable',
                'server-managed fields cannot be assigned',
                field  => $field,
                reason => 'server_managed'
            ) if _true( $field_spec->{server_managed} );
            if ( $operation eq 'update' && _true( $field_spec->{immutable} ) ) {
                _fail(
                    'write_field_not_writable',
                    'immutable fields cannot be updated',
                    field  => $field,
                    reason => 'immutable'
                );
            }
            if (   $operation eq 'update'
                && _true( $field_spec->{write_once} )
                && !_has_write_once_guard( $command->predicate, $field ) )
            {
                $command = $command->_with(
                    predicate => Selecto::QueryEnforcement::combine(
                        $command->predicate,
                        Selecto::Expression->is_null($field)
                    )
                );
            }
        }
    }
    if ( _true( $spec->{require_filter} )
        && ( $operation eq 'update' || $operation eq 'delete' ) )
    {
        _fail( 'missing_predicate',
            'write operation requires a filter from the caller' )
          unless $filtered;
    }
    return $command->with_metadata($metadata);
}

# Whether the caller chose the rows: with a filter of the command, or with one
# of the query that guards it. The tenant, the scope and the domain's required
# filters are the host's and do not count.
sub _caller_filtered {
    my ($command) = @_;
    return 1 if Selecto::QueryEnforcement::_conjuncts( $command->predicate );
    my $guard = $command->query_enforcement // return 0;
    my %host =
      map {
        ( Selecto::QueryEnforcement::predicate_fingerprint_value($_) => 1 )
      }
      map { Selecto::QueryEnforcement::_conjuncts($_) } @{ $guard->{required} };
    return scalar grep {
        !$host{ Selecto::QueryEnforcement::predicate_fingerprint_value($_) }
    } Selecto::QueryEnforcement::_conjuncts( $guard->{query_predicate} );
}

# The fields the engine assigns from trusted scope: one name or a list.
sub _trusted_fields {
    my ($trusted) = @_;
    return
      grep { defined } ( ref($trusted) eq 'ARRAY' ? @$trusted : ($trusted) );
}

1;

__END__

=head1 NAME

Selecto::Write::Policy - domain bounds for native write intent

=head1 DESCRIPTION

Resolves returning fields and cardinality as subsets of explicit domain policy.
Native governance applies required insert fields, immutable/server-managed
assignments and atomic write-once predicates before dispatch. The adapter must
enforce resolved cardinality in the transaction. Metadata alone grants no writes.

=cut
