package Selecto::Action::Planner;

use 5.034;
use strict;
use warnings;
use B                              ();
use bytes                          ();
use JSON::PP                       ();
use Cpanel::JSON::XS               ();
use Scalar::Util                   qw(blessed);
use Selecto::Action::Plan          ();
use Selecto::Domain                ();
use Selecto::Error                 ();
use Selecto::Limits                ();
use Selecto::OperationBudget       ();
use Selecto::QueryEnforcement      ();
use Selecto::Write::ConflictTarget ();
use Selecto::Write::Expression     ();
use Selecto::Write::Limits         ();
use Selecto::WriteRules            ();
use Selecto::DataRules             ();
use Selecto::ExactMath             ();
use Selecto::Action::Grant         ();
use Hash::Util::FieldHash          qw(fieldhash);

# Object identity owns accepted planning evidence. Serialized plans and caller
# hash fields cannot assert that ACTION_INPUT has already been normalized.
fieldhash my %ACCEPTED_PLANS;
fieldhash my %DOMAIN_CACHE;
my $CANONICAL_JSON = Cpanel::JSON::XS->new->allow_nonref(1)->canonical(1);

# Genuine plans contain display values rather than executable template
# instructions. Preserve those submitted scalars before any serialization.
# Legacy native expression records remain a narrowly admitted first-party
# case, with no constructor, subclass or caller method invoked while copying.
sub _copy_values {
    my ( $class, $value, %options ) = @_;
    my $limits = _limits( $options{limits} );
    my $code   = $options{code} // 'invalid_action_input';
    my $copy   = eval {
        Selecto::DataRules::_copy_plain( $value, $limits, $code,
            'action values' );
    };
    return $copy unless $@;
    my $error = $@;
    die $error
      unless ref($error) eq 'Selecto::Error'
      && $error->message eq 'action values contains an unsupported reference';
    $class->_admit_provenance_tree($value);
    Selecto::OperationBudget->new( limits => $limits, code => $code )
      ->check_tree(
        $value,
        label           => 'action values',
        allowed_classes => ['Selecto::Write::Expression']
      );
    no overloading;
    my $clone;
    $clone = sub {
        my ($node) = @_;
        my $type = Scalar::Util::reftype($node);
        return Selecto::DataRules::_copy_plain( $node, $limits, $code,
            'action scalar' )
          if !defined($type)
          || ( Scalar::Util::blessed($node) // '' ) eq 'JSON::PP::Boolean';
        return [ map { $clone->($_) } @$node ] if $type eq 'ARRAY';
        my $result = { map { $_ => $clone->( $node->{$_} ) } keys %$node };
        return ( Scalar::Util::blessed($node) // '' ) eq
          'Selecto::Write::Expression'
          ? bless( $result, 'Selecto::Write::Expression' )
          : $result;
    };
    return $clone->($value);
}

sub _contract_json {
    my ($input) = @_;
    if ( blessed($input) && $input->isa('Selecto::Domain') ) {
        my $entry = $DOMAIN_CACHE{$input} //= {};
        return $entry->{json} if exists $entry->{json};
        return $entry->{json} = $CANONICAL_JSON->encode( _contract($input) );
    }
    return $CANONICAL_JSON->encode( _contract($input) );
}

sub plan {
    my ( $class, $input, $intent, %options ) = @_;
    my ( $plan, $work ) = Selecto::DataRules->_measure_proof_work(
        sub {
            my $plan = $class->_plan( $input, $intent, %options );
            $plan->$_( $intent->{$_} )
              for grep { exists $intent->{$_} } qw(row_revision expected_version);
            return $plan;
        },
        limits => _limits( $options{limits} )
    );
    $ACCEPTED_PLANS{$plan} = {
        contract => _contract_json($input),
        digest   => Selecto::Action::Grant->plan_digest($plan),
        work     => $work,
    };
    return $plan;
}

sub _accepted_plan {
    my ( $class, $domain, $plan ) = @_;
    my $record = $ACCEPTED_PLANS{$plan};
    return 0 unless $record;
    Selecto::Error->throw( 'action_plan_mismatch',
        'plan differs from accepted planning evidence' )
      unless $record->{contract} eq _contract_json($domain)
      && $record->{digest} eq Selecto::Action::Grant->plan_digest($plan);
    return 1;
}

# Native accepted plans can contain fixed first-party expression objects, so
# the plain metadata copier is not their admission boundary. Check every tie
# and slot before fetching, then bound occurrences, depth and bytes before any
# cloning or digest method. Keep this new boundary local to action provenance.
sub _admit_provenance_tree {
    my ( $class,  $tree, $allow_limits ) = @_;
    my ( $nodes,  $bytes ) = ( 1, 0 );
    my ( %active, @stack );
    push @stack, [ $tree, 0, undef ];
    my $fail = sub {
        Selecto::Error->throw(
            'invalid_planned_operation',
'accepted action plan contains unsupported or excessive native data',
            { code => 'invalid_planned_operation' }
        );
    };
    while (@stack) {
        my ( $node, $depth, $leave ) = @{ pop @stack };
        if ( defined $leave ) { delete $active{$leave}; next }
        $fail->() if $depth > 64 || $nodes > 10_000 || $bytes > 131_072;
        my $type = Scalar::Util::reftype($node);
        if ( !defined $type ) {
            $bytes += defined($node) ? do { use bytes; length($node) } : 0;
            $fail->() if $bytes > 131_072;
            next;
        }
        my $native_class = Scalar::Util::blessed($node);
        if ( defined($native_class) && $native_class eq 'JSON::PP::Boolean' ) {
            $fail->() unless $type eq 'SCALAR';
            my $value = $$node;
            $fail->()
              unless defined($value)
              && !defined( Scalar::Util::reftype($value) )
              && ( $value eq '0' || $value eq '1' );
            ++$bytes;
            $fail->() if $bytes > 131_072;
            next;
        }
        $fail->()
          if defined($native_class)
          && $native_class ne 'Selecto::Action::Plan'
          && $native_class ne 'Selecto::Write::Expression'
          && !( $allow_limits && $native_class eq 'Selecto::Limits' );
        $fail->() unless $type eq 'HASH' || $type eq 'ARRAY';
        $fail->() if defined($native_class) && $type ne 'HASH';
        my $id = Scalar::Util::refaddr($node);
        $fail->() if $active{$id};
        $active{$id} = 1;
        push @stack, [ undef, 0, $id ];
        my $count = $type eq 'HASH' ? scalar( keys %$node ) : scalar(@$node);
        $nodes += $count;
        $fail->() if $nodes > 10_000;

        if ( $type eq 'HASH' ) {
            for my $key ( keys %$node ) {
                $bytes += do { use bytes; length($key) };
                $fail->() if $bytes > 131_072;
                push @stack, [ $node->{$key}, $depth + 1, undef ];
            }
        }
        else {
            for my $index ( 0 .. $#$node ) {
                push @stack, [ $node->[$index], $depth + 1, undef ];
            }
        }
    }
    return 1;
}

# Public provenance boundary for a previously accepted planning result. A
# caller may inspect or serialize a plan, but cannot manufacture planning proof.
sub validate_provenance {
    my ( $class, $plan ) = @_;
    Selecto::Error->throw(
        'invalid_planned_operation',
        'an original accepted action plan is required',
        { code => 'invalid_planned_operation' }
      )
      unless ( Scalar::Util::blessed($plan) // '' ) eq 'Selecto::Action::Plan'
      && ( Scalar::Util::reftype($plan) // '' ) eq 'HASH'
      && exists( $ACCEPTED_PLANS{$plan} );
    $class->_admit_provenance_tree($plan);
    my $record = $ACCEPTED_PLANS{$plan};
    Selecto::Error->throw(
        'action_policy_mismatch',
        'action plan differs from its accepted planning evidence',
        {
            code        => 'action_policy_mismatch',
            native_code => 'action_plan_mismatch'
        }
    ) unless $record->{digest} eq Selecto::Action::Grant->plan_digest($plan);
    return 1;
}

sub _accepted_proof_work {
    my ( $class, $plan ) = @_;
    my $record = blessed($plan)
      && $plan->isa('Selecto::Action::Plan') ? $ACCEPTED_PLANS{$plan} : undef;
    return $record ? $record->{work} : undef;
}

sub _plan {
    my ( $class, $input, $intent, %options ) = @_;
    my $contract = _contract($input);
    _object( $intent, 'action intent' );
    Selecto::Error->throw( 'unsupported_feature',
        'an action has no record of the retry_key of a request' )
      if exists $intent->{retry_key};
    my @unknown =
      grep { !/\A(?:action|target|inputs|row_revision|expected_version)\z/ } sort keys %$intent;
    Selecto::Error->throw(
        'invalid_action_intent',
        'action intent has unknown members',
        { members => \@unknown }
    ) if @unknown;
    my $action_id = _id( $intent->{action} );
    Selecto::Error->throw( 'invalid_action_intent',
        'action intent must include an action id' )
      if $action_id eq '';

    my $actions = $contract->{actions} // {};
    _object( $actions, 'domain actions' );
    my $action = $actions->{$action_id};
    Selecto::Error->throw(
        'invalid_action_intent',
        'action is not exposed by this domain contract',
        { action => $action_id }
    ) unless ref($action) eq 'HASH';
    my $limits = _limits( $options{limits} );

    require Selecto::Action::V3;
    if ( Selecto::Action::V3->is_v3_action($action) ) {
        my $v3_input = blessed($input)
          && $input->isa('Selecto::Domain') ? $input : $contract;
        return Selecto::Action::V3->plan( $v3_input, $action_id, $action,
            $intent, %options );
    }

    _check_target_limit( $action, $intent->{target}, $limits );

    my ( $inputs, $variant, $execution ) =
      _select_variant( $action, $intent->{inputs} );
    my ( $execution_case, $selected_execution ) =
      _select_execution_case( $execution, $inputs );
    $execution = $selected_execution;
    _object( $execution, 'action execution' );

    # Document mutation declarations carry their own release, path, version
    # and idempotency authority. This native protocol cannot compile them;
    # never drop the declaration and execute only its ordinary assignments.
    Selecto::Error->throw( 'unsupported_document_action',
        'document action compilation is not supported' )
      if exists $execution->{document};
    Selecto::Error->throw( 'unsupported_action_executor',
        'action execution must use the updato executor' )
      unless _id( $execution->{kind} ) eq 'updato';
    my $operation = _id( $execution->{operation} );
    Selecto::Error->throw( 'unsupported_action_operation',
        'action operation is not portable' )
      unless $operation =~ /\A(?:insert|update|upsert|delete)\z/;

    my $writes         = $contract->{writes} // {};
    my $operation_spec = _lookup( $writes, 'operations', $operation );
    Selecto::Error->throw( 'action_operation_not_enabled',
        'action operation is not enabled by the write contract' )
      unless ref($operation_spec) eq 'HASH' && $operation_spec->{enabled};

    # The public write projection represents an absent rule registry as {}.
    # It carries no definitions or bindings. Nonempty declarations retain the
    # strict versioned native data-rules parser and its actual evaluation.
    my $rules;
    if ( blessed($input) && $input->isa('Selecto::Domain') ) {
        my $entry = $DOMAIN_CACHE{$input} //= {};
        if ( exists $entry->{rules} ) {
            $rules = $entry->{rules};
        }
        else {
            my $raw_rules = $contract->{rules};
            $rules =
              defined($raw_rules)
              && !( ref($raw_rules) eq 'HASH' && !keys(%$raw_rules) )
              ? Selecto::DataRules->parse($raw_rules)
              : undef;
            $entry->{rules} = $rules;
        }
    }
    else {
        my $raw_rules = $contract->{rules};
        $rules =
          defined($raw_rules)
          && !( ref($raw_rules) eq 'HASH' && !keys(%$raw_rules) )
          ? Selecto::DataRules->parse($raw_rules)
          : undef;
    }
    if ($rules) {
        my $display = _display_values($inputs);
        my $normalized =
          Selecto::WriteRules->evaluate( $rules, 'action_input', $operation,
            $inputs, action => $action_id );
        $inputs->{$_} = $normalized->{$_}
          for grep { !_same_value( $normalized->{$_}, $display->{$_} ) }
          keys %$normalized;
    }
    my $changes = _resolve_template( $execution->{set} // {}, $inputs );
    _object( $changes, 'action changes' );
    my %system_values;
    for my $field ( keys %$changes ) {
        my $value = $changes->{$field};
        my $type  = _lookup( $contract, 'source', 'columns', $field, 'type' )
          // '';
        if (   blessed($value)
            && $value->isa('Selecto::Write::Expression')
            && $value->kind eq 'current_timestamp' )
        {
            Selecto::Error->throw(
                'invalid_action_changes',
                'system-now requires a temporal field',
                { field => $field }
              )
              unless $type =~
              /\A(?:utc_datetime|naive_datetime|datetime|timestamp|date)\z/;
            $system_values{$field} = 'now';
            $changes->{$field} = [ 'system', 'now' ];
        }
        elsif ( ref($value) && !JSON::PP::is_bool($value) ) {
            Selecto::Error->throw(
                'invalid_action_changes',
                'structured input requires a JSON field',
                { field => $field }
              )
              unless $type =~ /\A(?:json|jsonb|map)\z/
              || $rules && grep { $_->[0] eq $field } @{
                $rules->applicable_paths( 'action_input', $operation,
                    $action_id )
              };
        }
    }
    _validate_changes( $writes, $changes, $operation,
        ref( $execution->{collection_patches} ) eq 'HASH'
          && keys %{ $execution->{collection_patches} } );
    my $collection_patches = _collection_patches( $execution, $inputs );

    # Guards cannot apply to a create; report that before the target shape.
    _declared_preconditions( $contract, $action, $operation )
      if $operation eq 'insert' || $operation eq 'upsert';
    my ( $scope, $filters, $expected, $target ) =
      $operation eq 'insert' || $operation eq 'upsert'
      ? _create_target( $action, $intent->{target} )
      : _target( $contract, $action, $operation_spec, $intent->{target},
        $limits );
    my ( $transition, $preconditions ) =
      _transition( $writes, $action, $changes );
    $preconditions = [
        @{ _declared_preconditions( $contract, $action, $operation ) },
        @$preconditions
    ];
    push @$filters, map {
            ( $_->{comparator} // 'eq' ) eq 'eq'
          ? [ $_->{field}, $_->{value} ]
          : [ $_->{field}, $_->{comparator}, $_->{value} ]
    } @$preconditions;

    my $capability =
      defined( $action->{capability} ) ? "$action->{capability}" : undef;
    _validate_capability( $contract, $capability, $action_id, $operation );

    my $conflict_target;
    if ( $operation eq 'upsert' ) {
        my $declared = $operation_spec->{conflict_targets};
        my $target   = $execution->{conflict_target};
        $target //= $declared->[0]
          if ref($declared) eq 'ARRAY' && @$declared == 1;
        $conflict_target =
          Selecto::Write::ConflictTarget->validate( $writes, $target,
            $contract->{source}{columns} );
    }

    return Selecto::Action::Plan->new(
        action               => $action_id,
        type                 => _id( $action->{type} ),
        operation            => $operation,
        scope                => $scope,
        capability           => $capability,
        target               => $target,
        filters              => $filters,
        changes              => $changes,
        expected_cardinality => $expected,
        transition           => $transition,
        preconditions        => $preconditions,
        inputs               => _display_values($inputs),
        variant              => $variant,
        execution_case       => $execution_case,
        collection_patches   => $collection_patches,
        conflict_target      => $conflict_target,
        system_values        => \%system_values,
    );
}

sub _limits {
    my ($limits) = @_;
    $limits //= Selecto::Limits->new;
    Selecto::Error->throw( 'invalid_limits',
        'action limits must be a Selecto::Limits object' )
      unless blessed($limits) && $limits->isa('Selecto::Limits');
    return $limits;
}

sub _maximum_targets {
    my ( $action, $limits ) = @_;
    my $maximum = $limits->get('max_action_targets');
    my $selection =
      ref( $action->{selection} ) eq 'HASH' ? $action->{selection} : {};
    if ( exists( $selection->{max_rows} ) ) {
        my $declared = $selection->{max_rows};
        Selecto::Error->throw( 'invalid_action_contract',
            'selection.max_rows must be a positive bounded integer' )
          unless defined($declared)
          && !ref($declared)
          && "$declared" =~ /\A[1-9][0-9]{0,8}\z/;
        $maximum = $declared if $declared < $maximum;
    }
    return $maximum;
}

sub _check_target_limit {
    my ( $action, $target, $limits ) = @_;
    my $maximum = _maximum_targets( $action, $limits );

    # Count occurrences before normalizing, copying, hashing or deduplicating.
    if ( ref($target) eq 'HASH' && ref( $target->{ids} ) eq 'ARRAY' ) {
        Selecto::Error->throw(
            'action_cardinality_mismatch',
            "action permits at most $maximum target rows",
            {
                maximum => 0 + $maximum,
                actual  => scalar( @{ $target->{ids} } )
            },
        ) if @{ $target->{ids} } > $maximum;
        for my $id ( @{ $target->{ids} } ) {

            # An exact big number is bounded by value at the key check.
            next if _big_number($id);
            Selecto::Error->throw( 'invalid_action_target',
                'target IDs must be nonempty scalars' )
              unless defined($id) && !ref($id) && length("$id");
            $limits->check_bytes( 'max_value_bytes', $id,
                'invalid_action_target', 'target ID' );
        }
    }
    return $maximum;
}

# Plans are mutable host objects. Recheck their raw target and count before
# authorization serializes them or invokes a host callback.
sub validate_plan_limits {
    my ( $class, $input, $plan, %options ) = @_;
    Selecto::Error->throw( 'invalid_action_plan', 'action plan is required' )
      unless blessed($plan) && $plan->isa('Selecto::Action::Plan');
    my $contract = _contract($input);
    my $action   = _lookup( $contract, 'actions', $plan->action );
    Selecto::Error->throw( 'invalid_action_plan',
        'action plan belongs to a different domain' )
      unless ref($action) eq 'HASH';
    my $limits = _limits( $options{limits} );
    my $target = $plan->target;
    if ( ref( $contract->{source}{primary_key} ) eq 'ARRAY'
        && defined($target) )
    {
        _target( $contract, $action, {}, $target, $limits );
    }
    else {
        Selecto::Error->throw( 'invalid_action_plan',
            'plan bulk target must contain only an ids list' )
          if ref($target) eq 'HASH'
          && ( keys(%$target) != 1 || ref( $target->{ids} ) ne 'ARRAY' );
    }
    my $maximum = _check_target_limit( $action, $target, $limits );
    $limits->check_bytes( 'max_value_bytes', $target, 'invalid_action_target',
        'target ID' )
      if defined($target) && !ref($target);
    my ( $kind, $count ) =
      ref( $plan->expected_cardinality ) eq 'ARRAY'
      ? @{ $plan->expected_cardinality }
      : ();
    my $allow_zero = ( $plan->operation // '' ) =~ /\A(?:host|events)\z/;
    Selecto::Error->throw( 'invalid_action_plan',
        'action cardinality must be a positive exact count' )
      unless defined($kind)
      && $kind eq 'exactly'
      && defined($count)
      && !ref($count)
      && (
        $allow_zero
        ? "$count" =~ /\A(?:0|[1-9][0-9]*)\z/
        : "$count" =~ /\A[1-9][0-9]*\z/
      );
    Selecto::Error->throw(
        'action_cardinality_mismatch',
        'action exceeds its target limit',
        { maximum => 0 + $maximum }
    ) if $count > $maximum;
    my $filters = $plan->filters // [];
    Selecto::Error->throw( 'invalid_action_plan',
        'action filters must be an array' )
      unless ref($filters) eq 'ARRAY';
    $limits->check_count(
        'max_expression_nodes',        scalar(@$filters),
        'action_cardinality_mismatch', 'action filters'
    );

    for my $filter (@$filters) {
        next
          unless ref($filter) eq 'ARRAY'
          && @$filter == 3
          && ( $filter->[1] // '' ) eq 'in'
          && ref( $filter->[2] ) eq 'ARRAY';
        Selecto::Error->throw(
            'action_cardinality_mismatch',
            'action filter exceeds its target limit',
            { maximum => 0 + $maximum }
        ) if @{ $filter->[2] } > $maximum;
    }
    return $plan;
}

# The row state an action requires, independent of target and inputs: its
# declared preconditions, then its transition's source state. Domains derive
# their action prerequisite columns from these; plan() still enforces them,
# with its operation and transition checks, on every run.
sub prerequisites {
    my ( $class, $contract, $action ) = @_;
    _object( $contract, 'domain contract' );
    _object( $action,   'domain action' );
    if ( ref( $action->{if} ) eq 'ARRAY'
        && !defined( $action->{preconditions} ) )
    {
        my @guards;
        for my $cond ( @{ $action->{if} } ) {
            my $guard = _v3_if_prerequisite($cond);
            push @guards, $guard if defined $guard;
        }
        return \@guards;
    }
    my $guards     = _declared_preconditions( $contract, $action );
    my $transition = $action->{transition};
    return $guards unless defined $transition;
    _object( $transition, 'action transition' );
    my ( $field, $from ) =
      map { defined($_) ? "$_" : '' } @{$transition}{qw(field from)};
    Selecto::Error->throw( 'invalid_action_transition',
        'transition must declare field, from, and to' )
      if $field eq '' || $from eq '';
    my $columns = $contract->{source}{columns} // {};
    Selecto::Error->throw(
        'action_precondition_field_not_found',
        'field must be a direct source column'
      )
      if $field =~ /\./
      || ref($columns) ne 'HASH'
      || !exists( $columns->{$field} );
    push @$guards,
      {
        type       => 'field_equals',
        field      => $field,
        comparator => 'eq',
        value      => $from,
        reason     => 'transition_from'
      };
    return $guards;
}

sub _v3_if_prerequisite {
    my ($cond) = @_;
    return unless ref($cond) eq 'ARRAY' && @$cond >= 2 && !ref( $cond->[0] );
    my $op = $cond->[0];
    if ( $op eq 'and' || $op eq 'or' ) {
        return unless ref( $cond->[1] ) eq 'ARRAY';
        my @subs = grep { defined } map { scalar _v3_if_prerequisite($_) } @{ $cond->[1] };
        return @subs ? { type => $op, conditions => \@subs } : ();
    }
    if ( $op eq 'not' ) {
        my $sub = _v3_if_prerequisite( $cond->[1] );
        return defined($sub) ? { type => 'not', condition => $sub } : ();
    }
    if ( $op eq 'exists' ) {
        return if ref( $cond->[1] );
        my $sub = @$cond >= 3 && defined( $cond->[2] ) ? _v3_if_prerequisite( $cond->[2] ) : undef;
        return {
            type        => 'exists',
            association => $cond->[1],
            ( defined($sub) ? ( condition => $sub ) : () ),
        };
    }
    my $lhs = $cond->[1];
    my $field;
    if ( !ref($lhs) ) {
        $field = $lhs;
    }
    elsif ( ref($lhs) eq 'ARRAY' && @$lhs == 2 && !ref( $lhs->[0] ) && $lhs->[0] eq 'field' && !ref( $lhs->[1] ) ) {
        $field = $lhs->[1];
    }
    else {
        return;
    }
    my $comp = $op eq 'ne' ? 'neq' : $op;
    if (   @$cond >= 3
        && ref( $cond->[2] ) eq 'ARRAY'
        && @{ $cond->[2] } == 2
        && !ref( $cond->[2][0] )
        && $cond->[2][0] eq 'field'
        && !ref( $cond->[2][1] ) )
    {
        return {
            type        => 'field_comparison',
            field       => $field,
            comparator  => $comp,
            right_field => $cond->[2][1],
            value       => [ 'field', $cond->[2][1] ],
        };
    }
    return {
        type       => 'field_equals',
        field      => $field,
        comparator => $comp,
        ( @$cond >= 3 ? ( value => $cond->[2] ) : () ),
    };
}

# Without an operation (prerequisites), the update/delete restriction is left
# to plan().
sub _declared_preconditions {
    my ( $contract, $action, $operation ) = @_;
    my $raw = $action->{preconditions};
    return [] unless defined $raw;
    Selecto::Error->throw( 'invalid_action_preconditions',
        'action preconditions must be a list' )
      unless ref($raw) eq 'ARRAY';
    Selecto::Error->throw(
        'action_preconditions_unsupported_operation',
        'action preconditions require update or delete'
      )
      if @$raw
      && defined($operation)
      && $operation ne 'update'
      && $operation ne 'delete';
    my %aliases = (
        eq   => 'eq',
        '='  => 'eq',
        neq  => 'neq',
        '!=' => 'neq',
        '<>' => 'neq',
        gt   => 'gt',
        '>'  => 'gt',
        gte  => 'gte',
        '>=' => 'gte',
        lt   => 'lt',
        '<'  => 'lt',
        lte  => 'lte',
        '<=' => 'lte',
        in   => 'in'
    );
    my $columns = $contract->{source}{columns} // {};
    _object( $columns, 'source columns' );
    my @result;

    for my $item (@$raw) {
        my ( $field, $comparator, $value );
        if ( ref($item) eq 'HASH' ) {
            ( $field, $comparator, $value ) = (
                $item->{field},
                $item->{comparator} // $item->{operator} // $item->{op} // 'eq',
                $item->{value}
            );
        }
        elsif ( ref($item) eq 'ARRAY' && @$item == 2 ) {
            ( $field, $value ) = @$item;
            $comparator = 'eq';
        }
        elsif ( ref($item) eq 'ARRAY' && @$item == 3 ) {
            ( $comparator, $field, $value ) = @$item;
        }
        else {
            Selecto::Error->throw(
                'invalid_action_precondition',
                'invalid action precondition shape'
            );
        }
        Selecto::Error->throw(
            'invalid_action_precondition_field',
            'field must be a non-empty scalar identifier'
        ) if !defined($field) || ref($field) || $field eq '';
        Selecto::Error->throw(
            'action_precondition_field_not_found',
            'field must be a direct source column'
        ) if $field =~ /\./ || !exists( $columns->{$field} );
        Selecto::Error->throw(
            'invalid_action_precondition_comparator',
            'unsupported action comparator'
          )
          if !defined($comparator)
          || ref($comparator)
          || !exists( $aliases{$comparator} );
        $comparator = $aliases{$comparator};
        Selecto::Error->throw(
            'invalid_action_precondition_value',
            'IN requires a non-empty list'
        ) if $comparator eq 'in' && ( ref($value) ne 'ARRAY' || !@$value );
        push @result,
          {
            type       => 'filter',
            field      => $field,
            comparator => $comparator,
            value      => _clone($value),
            reason     => 'action_precondition'
          };
    }
    return \@result;
}

sub _select_variant {
    my ( $action, $submitted ) = @_;
    my $form = __PACKAGE__->input_form( $action, $submitted );
    return ( _normalize_inputs( $form->{inputs}, $submitted // {}, 0 ),
        $form->{variant}, $form->{execution} );
}

sub input_form {
    my ( $class, $action, $submitted ) = @_;
    _object( $action, 'action' );
    $submitted //= {};
    _object( $submitted, 'action inputs' );

    my $base_specs = _input_specs( $action->{inputs} );
    my $variants   = $action->{variants};
    return {
        inputs    => $base_specs,
        variant   => undef,
        execution => _clone( $action->{execution} )
      }
      unless defined $variants;
    Selecto::Error->throw( 'invalid_action_variants',
        'action variants must be a non-empty list' )
      unless ref($variants) eq 'ARRAY' && @$variants;

    my ( %selectors, %seen );
    for my $variant (@$variants) {
        _object( $variant, 'action variant' );
        my $id = _id( $variant->{id} );
        Selecto::Error->throw( 'invalid_action_variant',
            'action variants require unique ids' )
          if $id eq '' || $seen{$id}++;
        _object( $variant->{when}, 'action selection condition' );
        for my $field ( keys %{ $variant->{when} } ) {
            Selecto::Error->throw( 'invalid_action_variant',
                'variant conditions must reference base inputs' )
              unless exists $base_specs->{$field};
            $selectors{$field} = $base_specs->{$field};
        }
    }

    # Other required fields may be empty while choosing a variant, and a
    # variant can override their requirements. Only selectors are needed here.
    my $base_inputs = _normalize_inputs( \%selectors, $submitted, 1 );
    my @matches =
      grep { _condition_matches( $_->{when}, $base_inputs ) } @$variants;
    Selecto::Error->throw( 'action_variant_not_found',
        'normalized action inputs do not select an action variant' )
      unless @matches;
    Selecto::Error->throw( 'ambiguous_action_variant',
        'normalized action inputs select multiple action variants' )
      unless @matches == 1;

    my $variant = $matches[0];
    _object( $variant, 'action variant' );
    my $variant_id = _id( $variant->{id} );
    Selecto::Error->throw( 'invalid_action_variant',
        'action variant must include an id' )
      if $variant_id eq '';
    my $specs = { %$base_specs, %{ _input_specs( $variant->{inputs} ) } };
    for my $field ( keys %selectors ) {
        Selecto::Error->throw( 'invalid_action_variant',
            'a variant cannot override its selector input' )
          unless _same_value( $specs->{$field}, $base_specs->{$field} );
    }
    return {
        inputs    => $specs,
        variant   => $variant_id,
        execution => _clone( $variant->{execution} // $action->{execution} )
    };
}

sub _select_execution_case {
    my ( $execution, $inputs ) = @_;
    _object( $execution, 'action execution' );
    my $cases = $execution->{cases};
    return ( undef, _clone($execution) ) unless defined $cases;
    Selecto::Error->throw( 'invalid_action_execution_cases',
        'action execution cases must be a non-empty list' )
      unless ref($cases) eq 'ARRAY' && @$cases;

    my @matches = grep {
        !exists( $_->{when} )
          || _condition_matches( $_->{when}, $inputs )
    } @$cases;
    Selecto::Error->throw( 'action_execution_case_not_found',
        'normalized action inputs do not select an execution case' )
      unless @matches;
    Selecto::Error->throw( 'ambiguous_action_execution_case',
        'normalized action inputs select multiple execution cases' )
      unless @matches == 1;

    my $index;
    for my $candidate ( 0 .. $#$cases ) {
        if ( $cases->[$candidate] == $matches[0] ) {
            $index = $candidate;
            last;
        }
    }
    my $selected = _clone($execution);
    delete $selected->{cases};
    my $case = _clone( $matches[0] );
    delete $case->{when};
    $selected->{$_} = $case->{$_} for keys %$case;
    return ( defined( $matches[0]{id} ) ? _id( $matches[0]{id} ) : $index,
        $selected );
}

sub _input_specs {
    my ($value) = @_;
    return {} unless defined $value;
    return _clone($value) if ref($value) eq 'HASH';
    if ( ref($value) eq 'ARRAY' ) {
        my %specs;
        for my $spec (@$value) {
            _object( $spec, 'action input specification' );
            my $id = _id( $spec->{id} );
            Selecto::Error->throw( 'invalid_action_input',
                'action input specification must include an id' )
              if $id eq '';
            my $copy = _clone($spec);
            delete $copy->{id};
            $specs{$id} = $copy;
        }
        return \%specs;
    }
    Selecto::Error->throw( 'invalid_action_inputs',
        'action input specifications must be an object or list' );
}

sub _normalize_inputs {
    my ( $specs, $submitted, $allow_unknown ) = @_;
    _object( $specs,     'action input specifications' );
    _object( $submitted, 'action inputs' );
    unless ($allow_unknown) {
        my @unknown = sort grep { !exists $specs->{$_} } keys %$submitted;
        Selecto::Error->throw(
            'unknown_action_input',
            'action inputs contain undeclared fields',
            { fields => \@unknown }
        ) if @unknown;
    }

    my %normalized;
    for my $id ( sort keys %$specs ) {
        my $spec = $specs->{$id};
        _object( $spec, 'action input specification' );
        if ( exists $submitted->{$id} ) {
            $normalized{$id} =
              _normalize_input_value( $submitted->{$id}, $spec, $id );
        }
        elsif ( exists $spec->{default} ) {
            $normalized{$id} = _resolve_default( $spec->{default} );
        }
        elsif ( $spec->{required} ) {
            Selecto::Error->throw(
                'missing_action_input',
                'required action input is missing',
                { input => $id }
            );
        }
    }
    return \%normalized;
}

sub _normalize_input_value {
    my ( $value, $spec, $id ) = @_;
    my $type = _id( $spec->{type} );
    if ( $type eq 'boolean' ) {
        return JSON::PP::true if !ref($value) && "$value" =~ /\A(?:true|1)\z/i;
        return JSON::PP::false
          if !ref($value) && "$value" =~ /\A(?:false|0)\z/i;
        if ( JSON::PP::is_bool($value) ) {
            return $value ? JSON::PP::true : JSON::PP::false;
        }
        Selecto::Error->throw(
            'invalid_action_input',
            'boolean action input is invalid',
            { input => $id }
        );
    }
    if ( $type eq 'collection' ) {
        Selecto::Error->throw(
            'invalid_action_input',
            'collection action input must be a list',
            { input => $id }
        ) unless ref($value) eq 'ARRAY';
        my $minimum =
          defined( $spec->{min_items} ) ? int( $spec->{min_items} ) : 0;
        Selecto::Error->throw(
            'invalid_action_input',
            'collection action input has too few entries',
            { input => $id }
        ) if @$value < $minimum;
        return _clone($value);
    }
    if ( $type eq 'json' || $type eq 'jsonb' || $type eq 'map' ) {

        # The submitted subtree is literal data. Never recurse through it as
        # a template, even if one of its arrays resembles an instruction.
        Selecto::Error->throw(
            'invalid_action_input',
            'JSON action input must contain only JSON values',
            { input => $id }
        ) unless _json_value($value);
        return _clone($value);
    }
    Selecto::Error->throw(
        'invalid_action_input',
        'scalar action input must be a scalar',
        { input => $id }
    ) if ref($value);
    return $value;
}

sub _json_value {
    my ($value) = @_;
    return 1 unless ref($value);
    return 1 if JSON::PP::is_bool($value);
    return !grep { !_json_value($_) } @$value        if ref($value) eq 'ARRAY';
    return !grep { !_json_value($_) } values %$value if ref($value) eq 'HASH';
    return 0;
}

sub _display_values {
    my ($value) = @_;
    return [ 'system', 'now' ]
      if blessed($value)
      && $value->isa('Selecto::Write::Expression')
      && $value->kind eq 'current_timestamp';
    return [ map { _display_values($_) } @$value ] if ref($value) eq 'ARRAY';
    return { map { $_ => _display_values( $value->{$_} ) } keys %$value }
      if ref($value) eq 'HASH';
    return $value;
}

sub _resolve_default {
    my ($value) = @_;
    return _resolve_template( $value, {} );
}

sub _condition_matches {
    my ( $condition, $inputs ) = @_;
    _object( $condition, 'action selection condition' );
    for my $field ( keys %$condition ) {
        return 0 unless exists $inputs->{$field};
        return 0 unless _same_value( $inputs->{$field}, $condition->{$field} );
    }
    return 1;
}

sub _same_value {
    my ( $left, $right ) = @_;
    return Cpanel::JSON::XS->new->canonical(1)->allow_nonref(1)->encode($left)
      eq Cpanel::JSON::XS->new->canonical(1)->allow_nonref(1)->encode($right);
}

sub _resolve_template {
    my ( $value, $inputs ) = @_;
    if ( ref($value) eq 'ARRAY' ) {
        if ( @$value == 2 && _id( $value->[0] ) eq 'input' ) {
            my $id = _id( $value->[1] );
            Selecto::Error->throw(
                'missing_action_input',
                'action execution references a missing input',
                { input => $id }
            ) unless exists $inputs->{$id};
            return _clone( $inputs->{$id} );
        }

        # Only walking an authored template/default may construct this
        # internal instruction. Returned input subtrees are never walked.
        return Selecto::Write::Expression->current_timestamp
          if @$value == 2
          && _id( $value->[0] ) eq 'system'
          && _id( $value->[1] ) eq 'now';
        return [ map { _resolve_template( $_, $inputs ) } @$value ];
    }
    if ( ref($value) eq 'HASH' ) {
        return {
            map { $_ => _resolve_template( $value->{$_}, $inputs ) }
              keys %$value
        };
    }
    return $value;
}

sub _collection_patches {
    my ( $execution, $inputs ) = @_;
    my $specs = $execution->{collection_patches};
    return {} unless defined $specs;
    _object( $specs, 'action collection patches' );
    my %patches;
    for my $id ( sort keys %$specs ) {
        my $spec = $specs->{$id};
        _object( $spec, 'action collection patch' );
        my $input_id = _id( $spec->{from_input} ) || $id;
        Selecto::Error->throw(
            'missing_action_input',
            'collection patch references a missing input',
            { input => $input_id }
        ) unless exists $inputs->{$input_id};
        my $entries = $inputs->{$input_id};
        Selecto::Error->throw(
            'invalid_action_collection_patch',
            'collection patch input must be a list'
        ) unless ref($entries) eq 'ARRAY';

        # The list of all rows below, unless its entries say what each changes.
        my $full = $spec->{full_list} && !grep {
            ref($_) eq 'HASH' && exists( $_->{op} )
        } @$entries;
        for my $entry (@$entries) {
            Selecto::Error->throw(
                'invalid_action_collection_patch',
                'collection patch entries must be objects'
            ) unless ref($entry) eq 'HASH';
            next if $full;
            Selecto::Error->throw( 'invalid_action_collection_patch',
                'collection patch entry must include an operation' )
              if _id( $entry->{op} ) eq '';
        }
        $patches{$id} = {
            target      => _clone( $spec->{target} ),
            strategy    => _id( $spec->{strategy} ),
            identity    => _id( $spec->{identity} ),
            order_field => _id( $spec->{order_field} ),
            entries     => _clone($entries),
            ( $full ? ( full_list => 1 ) : () ),
        };
    }
    return \%patches;
}

sub _contract {
    my ($input) = @_;
    if ( blessed($input) && $input->isa('Selecto::Domain') ) {
        my $entry = $DOMAIN_CACHE{$input};
        return $entry->{contract} if $entry && exists $entry->{contract};

        # Planning only reads the admitted contract. Selected templates and
        # values are copied at their existing mutation/return boundaries.
        my $contract = $input->_contract_view;
        Selecto::Error->throw( 'missing_domain_contract',
            'canonical domain contract is required for actions' )
          unless ref($contract) eq 'HASH';
        my $raw = Selecto::Domain::Loaded::_raw_read_view($contract);
        ( $DOMAIN_CACHE{$input} //= {} )->{contract} = $raw;
        return $raw;
    }
    _object( $input, 'domain contract' );
    require Selecto::FieldRules;
    my $raw = Selecto::Domain::_clone_with_rules($input);
    delete $raw->{rules}
      if ref( $raw->{rules} ) eq 'HASH' && !keys %{ $raw->{rules} };
    my ($lowered) = Selecto::FieldRules->lower($raw);
    return $lowered;
}

# Insert and upsert actions create one row from their changes; they name no
# existing row, so a submitted target is refused rather than ignored.
sub _create_target {
    my ( $action, $target ) = @_;
    Selecto::Error->throw( 'action_scope_mismatch',
        'insert and upsert actions take no target' )
      if defined($target) && !( ref($target) eq 'HASH' && !keys %$target );
    Selecto::Error->throw( 'action_scope_mismatch',
        'insert and upsert actions cannot be bulk actions' )
      if _id( $action->{scope} ) eq 'bulk'
      || _id( $action->{type} ) eq 'bulk_action';
    return ( 'create', [], [ 'exactly', 1 ], undef );
}

sub _target {
    my ( $contract, $action, $operation_spec, $target, $limits ) = @_;
    my $primary_key = $contract->{source}{primary_key} // 'id';
    if ( ref($primary_key) eq 'ARRAY' ) {
        Selecto::Error->throw( 'action_scope_mismatch',
            'compound-key row action requires an exact identity object' )
          unless ref($target) eq 'HASH';
        Selecto::Error->throw( 'action_scope_mismatch',
            'compound bulk action targets are not supported' )
          if _id( $action->{scope} ) eq 'bulk'
          || _id( $action->{type} ) eq 'bulk_action';
        my %keys = map { ( $_ => 1 ) } @$primary_key;
        Selecto::Error->throw( 'invalid_action_target',
'compound target must contain every primary-key field and no other fields'
          )
          if keys(%$target) != @$primary_key
          || grep { !$keys{$_} } keys %$target;
        my %integer =
          map { ( $_ => _integer_key( $contract, $_ ) ) } @$primary_key;
        for my $key (@$primary_key) {
            my $value = $target->{$key};

            # An exact big number is bounded by value at the key check, as
            # for a single key.
            next if $integer{$key} && _big_number($value);
            Selecto::Error->throw( 'invalid_action_target',
                'compound identity values must be non-null scalars' )
              unless defined($value) && !ref($value) && length("$value");
            $limits->check_bytes(
                'max_value_bytes',       $value,
                'invalid_action_target', 'target ID'
            );
        }
        my %identity = map {
            (
                $_ => $integer{$_}
                ? _integer_target( $target->{$_} )
                : $target->{$_}
            )
        } @$primary_key;
        return (
            'row',
            [ map { [ $_, $identity{$_} ] } @$primary_key ],
            [ 'exactly', 1 ], \%identity
        );
    }
    $primary_key = 'id' if $primary_key eq '';
    my $integer        = _integer_key( $contract, $primary_key );
    my $declared_scope = _id( $action->{scope} )
      || ( _id( $action->{type} ) eq 'bulk_action' ? 'bulk' : 'row' );

    if ( ref($target) eq 'HASH' && exists( $target->{ids} ) ) {
        my $ids = $target->{ids};
        Selecto::Error->throw( 'invalid_action_target',
            'bulk target ids must be a non-empty list' )
          unless ref($ids) eq 'ARRAY' && @$ids;
        my $maximum = _check_target_limit( $action, $target, $limits );
        Selecto::Error->throw( 'action_scope_mismatch',
            'row action cannot target a bulk selection' )
          unless $declared_scope eq 'bulk'
          || ( ref( $action->{bulk} ) eq 'HASH' && $action->{bulk}{enabled} );
        Selecto::Error->throw( 'bulk_action_operation_not_enabled',
            'bulk action requires a bulk-enabled write operation' )
          unless $operation_spec->{bulk};
        my @normalized = map { _target_value( $integer, $_ ) } @$ids;

        # Compare normalized keys: [2, "2"] names one row twice.
        my %seen;
        Selecto::Error->throw( 'invalid_action_target',
            'bulk target ids must not contain duplicates' )
          if grep { $seen{"$_"}++ } @normalized;
        my $selection =
          ref( $action->{selection} ) eq 'HASH' ? $action->{selection} : {};
        my $minimum = $selection->{min_rows} // 1;
        Selecto::Error->throw(
            'action_cardinality_mismatch',
            $minimum == 1
            ? 'action requires at least one target row'
            : "action requires at least $minimum target rows",
            { minimum => 0 + $minimum, actual => scalar(@normalized) },
        ) if @normalized < $minimum;
        Selecto::Error->throw(
            'action_cardinality_mismatch',
            $maximum == 1
            ? 'action requires exactly one target row'
            : "action permits at most $maximum target rows",
            { maximum => 0 + $maximum, actual => scalar(@normalized) },
        ) if defined($maximum) && @normalized > $maximum;
        return (
            'bulk',
            [ [ $primary_key, 'in', \@normalized ] ],
            [ 'exactly', scalar @normalized ],
            { ids => \@normalized }
        );
    }

    # A bare scalar is the key value. So is any other bare value for an
    # integer key (a JSON boolean or array), which the key check refuses.
    my $value;
    if ( ref($target) eq 'HASH' ) {
        $value =
          exists( $target->{$primary_key} )
          ? $target->{$primary_key}
          : $target->{id};
    }
    elsif ( !ref($target) || $integer ) {
        $value = $target;
    }
    Selecto::Error->throw( 'action_scope_mismatch',
        'row action requires a concrete target' )
      unless defined($value);
    Selecto::Error->throw( 'action_scope_mismatch',
        'bulk action requires a concrete ids selection' )
      if $declared_scope eq 'bulk';
    $value = _target_value( $integer, $value );
    return ( 'row', [ [ $primary_key, $value ] ], [ 'exactly', 1 ], $value );
}

# Whether $field's declared column type is an integer type, as the scalar
# type classifier decides (int(11), bigint unsigned, serial8, hugeint ...).
# Its targets are checked as signed 64-bit integers: the range does not
# narrow or widen with the declared width, and the database still decides
# whether such a row exists.
sub _integer_key {
    my ( $contract, $field ) = @_;
    my $column = _lookup( $contract, 'source', 'columns', $field );
    my $type   = ref($column) eq 'HASH' ? $column->{type} : $column;
    return Selecto::QueryEnforcement::classify_type($type)->{integer} ? 1 : 0;
}

my $INTEGER_TEXT = qr/\A(-?)(0|[1-9][0-9]*)\z/;
my $SAFE_INTEGER = 9_007_199_254_740_991;

# One primary-key value of an integer key, normalized to a native integer or
# refused before any SQL. Accepts a canonical base-10 string or an exact
# Math::BigInt in the signed 64-bit range, or a native integral number (2.0 is
# 2) or Math::BigFloat within +/-(2**53-1). Refuses booleans, fractions,
# non-canonical strings, out-of-range values and other references.
#
# A native number beyond 2**53-1 is refused whatever its flags: a decoder may
# already have rounded it to a neighbouring row id, and its flags do not say
# how it was written (JSON::PP decodes 9007199254740993e0 and 1e17 as plain
# integers). A float-form number read exactly (a Math::BigFloat) is refused
# there too. Its canonical string is accepted.
sub _integer_target {
    my ($value) = @_;
    my $text;
    if ( _big_number($value) ) {

        # A BigFloat is a number written with a fraction or exponent part.
        # Compare the magnitude before printing, so the text stays short.
        my $limit =
            $value->isa('Math::BigFloat')
          ? $SAFE_INTEGER
          : '9223372036854775808';

        # The limit is objectified by Math::BigInt, so the host's rounding
        # settings would otherwise round it (and admit a larger value).
        $text = Selecto::ExactMath::run(
            sub {
                return $value->is_int && $value->bacmp($limit) <= 0
                  ? $value->as_int->bstr
                  : undef;
            }
        );
    }
    elsif ( defined($value) && !ref($value) && !JSON::PP::is_bool($value) ) {

        # A decoded JSON string keeps its public string flag and a number
        # has only numeric flags: since Perl 5.36, printing a number no longer
        # sets the string flag. On older Perls a printed number is checked by
        # its printed text, which is canonical for integers below 1e15.
        my $flags = B::svref_2object( \$value )->FLAGS;
        if ( $flags & B::SVf_POK ) {
            $text = $value;
        }
        elsif ( $flags & B::SVf_NOK ) {
            $text = sprintf '%.0f', $value
              if $value == int($value) && abs($value) <= $SAFE_INTEGER;
        }
        elsif ( $flags & B::SVf_IOK ) {
            $text = "$value"
              if $value <= $SAFE_INTEGER && $value >= -$SAFE_INTEGER;
        }
    }
    my ( $sign, $digits ) =
      defined($text) ? $text =~ $INTEGER_TEXT : ();
    Selecto::Error->throw( 'invalid_action_target',
        'integer key target must be an integer or canonical integer string' )
      unless defined($digits)
      && ( length($digits) < 19
        || length($digits) == 19
        && $digits le( $sign ? '9223372036854775808' : '9223372036854775807' )
      );
    return $digits eq '0' ? 0 : 0 + $text;
}

# An exact number from a decoder with allow_bignum: JSON::PP decodes every
# fraction this way, 2.0 included.
sub _big_number {
    my ($value) = @_;
    return blessed($value)
      && ( $value->isa('Math::BigInt') || $value->isa('Math::BigFloat') );
}

sub _transition {
    my ( $writes, $action, $changes ) = @_;
    return ( undef, [] ) unless ref( $action->{transition} ) eq 'HASH';
    my $transition = _clone( $action->{transition} );
    my ( $field, $from, $to ) =
      map { defined($_) ? "$_" : '' } @{$transition}{qw(field from to)};
    Selecto::Error->throw( 'invalid_action_transition',
        'transition must declare field, from, and to' )
      if grep { $_ eq '' } ( $field, $from, $to );
    Selecto::Error->throw( 'invalid_action_transition',
        'transition output does not match action changes' )
      unless exists( $changes->{$field} ) && "$changes->{$field}" eq $to;
    my $allowed = _lookup( $writes, 'transitions', $field, $from );
    Selecto::Error->throw( 'invalid_action_transition',
        'transition is not allowed by the write contract' )
      unless ref($allowed) eq 'ARRAY' && grep { "$_" eq $to } @$allowed;
    return (
        $transition,
        [
            {
                type       => 'field_equals',
                field      => $field,
                value      => $from,
                reason     => 'transition_from',
                transition => _clone($transition),
            }
        ]
    );
}

sub _validate_changes {
    my ( $writes, $changes, $operation, $collections ) = @_;
    return if $operation eq 'delete';
    Selecto::Error->throw( 'invalid_action_changes',
        'action changes must not be empty' )
      unless keys %$changes || $operation eq 'update' && $collections;
    for my $field ( keys %$changes ) {
        my $field_spec = _lookup( $writes, 'fields', $field );
        my $permission = $operation eq 'insert'
          || $operation eq 'upsert' ? 'insertable' : 'updatable';
        Selecto::Error->throw(
            'action_field_not_writable',
            'action changes an undeclared write field',
            { field => $field }
          )
          unless ref($field_spec) eq 'HASH'
          && $field_spec->{$permission}
          && Selecto::Write::Limits->lists_field( $writes->{operations},
            $operation, $field );
    }
}

sub _validate_capability {
    my ( $contract, $capability, $action, $operation ) = @_;
    return unless defined $capability;
    my $spec = _lookup( $contract, 'capabilities', $capability );
    Selecto::Error->throw( 'action_capability_not_declared',
        'action capability is not declared' )
      unless ref($spec) eq 'HASH';
    my $declared_operations =
      ref( $spec->{operations} ) eq 'ARRAY' ? $spec->{operations} : [];
    my %operations;
    $operations{"$_"} = 1 for @$declared_operations;
    Selecto::Error->throw( 'action_capability_mismatch',
        'capability does not permit this action operation' )
      unless $operations{action} && $operations{$operation};
    Selecto::Error->throw( 'action_capability_mismatch',
        'capability names a different action' )
      if defined( $spec->{action} ) && "$spec->{action}" ne $action;
}

sub _lookup {
    my ( $value, @path ) = @_;
    for my $key (@path) {
        return undef unless ref($value) eq 'HASH';
        $value = $value->{$key};
    }
    return $value;
}

# One primary-key value of a row or bulk target. Integer keys take the
# action-target check. Other keys keep a string exactly as sent, so "007" is
# not 7 and ["007", "7"] names two rows; an integral native number is still
# written as an integer.
sub _target_value {
    my ( $integer, $value ) = @_;
    return _integer_target($value) if $integer;
    Selecto::Error->throw( 'invalid_action_target',
        'only an integer key takes a numeric object target' )
      if _big_number($value);
    return $value
      if !defined($value)
      || ref($value)
      || B::svref_2object( \$value )->FLAGS & B::SVf_POK;
    return "$value" =~ /\A-?[0-9]+\z/ ? int($value) : $value;
}

sub _clone {
    my ($value) = @_;
    return __PACKAGE__->_copy_values($value);
}

sub _object {
    my ( $value, $label ) = @_;
    Selecto::Error->throw( 'invalid_action_contract',
        "$label must be an object" )
      unless ref($value) eq 'HASH';
}

sub _id {
    my ($value) = @_;
    return '' unless defined($value) && !ref($value);
    return "$value";
}

1;

__END__



=head1 NAME



Selecto::Action::Planner - turn a domain action and caller intent into a constrained plan



=head1 DESCRIPTION



Implements L<Selecto::Action/plan> and L<Selecto::Action/input_form>: variant

and execution-case selection, input normalization, targets, transitions and

declared preconditions.



This module is an internal part of the L<Selecto> distribution. Its interface

may change without notice; applications should use the public entry points

listed in L<Selecto>.



=head1 SEE ALSO



L<Selecto>, L<Selecto::Action>, L<Selecto::Action::Plan>



=head1 AUTHOR



Chris Rohlfs <seeken@gmail.com>



=head1 COPYRIGHT AND LICENSE



This software is Copyright (c) 2026 by Chris Rohlfs.



This is free software, licensed under:



  The Artistic License 2.0 (GPL Compatible)



=cut
