package Selecto::Action::V3;

use 5.034;
use strict;
use warnings;
use JSON::PP                       ();
use Scalar::Util                   qw(blessed);
use Selecto::Action::Plan          ();
use Selecto::DataRules             ();
use Selecto::Domain::V3::Decode    ();
use Selecto::Domain::V3::Values    ();
use Selecto::Error                 ();
use Selecto::Expression            ();
use Selecto::Write::ConflictTarget ();
use Selecto::Write::Expression     ();
use Selecto::WriteRules            ();

# Plans a native Domain v3 action.
# Per Philosophy of Writes & Actions #10 ("Action opens its own write"):
# an action may run in a domain without top-level `writes` and may set stored
# columns that carry no `write` declaration, while still obeying:
#   - tenant / scopes (never setting columns of `rows`)
#   - PK & owner-key immutability on update
#   - required_filters (unless listed in the action's own `may_leave`)
#   - transitions, rules, required, and refers_to (including input refers_to!)

sub is_v3_action {
    my ( $class, $action ) = @_;
    return 0 unless ref($action) eq 'HASH';
    return 1 if $action->{v3};
    return 1
      if !exists( $action->{execution} )
      && grep { exists $action->{$_} }
      qw(insert update upsert delete host events cases);
    return 0;
}

sub plan {
    my ( $class, $domain_or_contract, $action_id, $action, $intent, %options )
      = @_;
    my $contract =
      blessed($domain_or_contract)
      && $domain_or_contract->isa('Selecto::Domain')
      ? $domain_or_contract->contract
      : $domain_or_contract;

    my $source  = $contract->{source} // {};
    my $columns = $source->{columns}  // {};
    my $writes  = $contract->{writes} // {};
    my $scopes  = $source->{scopes}   // {};
    my $context = $options{context}   // {};

    my ($operation) =
      grep { exists $action->{$_} } qw(insert update upsert delete host events);
    if (  !defined($operation)
        && ref( $action->{cases} ) eq 'ARRAY'
        && @{ $action->{cases} } )
    {
        ($operation) = grep { exists $action->{cases}[0]{$_} }
          qw(insert update upsert delete host events);
    }
    Selecto::Error->throw( 'invalid_action_intent',
        "action $action_id has no operation" )
      unless defined $operation;

    # 1. Gather top-level inputs + apply defaults & DataRules normalization
    require Selecto::Domain::QueryContract;
    my $raw_inputs =
      ref( $intent->{inputs} ) eq 'HASH'
      ? Selecto::Domain::QueryContract->copy_declaration( $intent->{inputs} )
      : {};
    my $base_input_specs =
      ref( $action->{inputs} ) eq 'HASH' ? $action->{inputs} : {};
    my %all_declared_inputs = %$base_input_specs;
    if ( ref( $action->{cases} ) eq 'ARRAY' ) {
        for my $c ( @{ $action->{cases} } ) {
            next unless ref($c) eq 'HASH' && ref( $c->{inputs} ) eq 'HASH';
            $all_declared_inputs{$_} //= $c->{inputs}{$_}
              for keys %{ $c->{inputs} };
        }
    }
    my $inputs =
      _prepare_inputs( $action_id, $operation, $base_input_specs, $raw_inputs,
        $contract, \%all_declared_inputs );

 # 2. Match `cases` if declared (array of case objects; exactly one MUST match!)
    my $case_name;
    my $case_spec;
    if ( ref( $action->{cases} ) eq 'ARRAY' && @{ $action->{cases} } ) {
        my @matched;
        for my $i ( 0 .. $#{ $action->{cases} } ) {
            my $c = $action->{cases}[$i];
            next unless ref($c) eq 'HASH' && ref( $c->{when} ) eq 'HASH';
            my $cname = $c->{id} // "case_$i";
            my $ok    = 1;
            for my $k ( keys %{ $c->{when} } ) {
                my $want = $c->{when}{$k};
                my $got  = exists( $inputs->{$k} ) ? $inputs->{$k} : undef;
                if ( !defined($want) ) {
                    $ok = 0 if defined $got;
                }
                elsif ( !defined($got) ) {
                    $ok = 0;
                }
                elsif ( JSON::PP::is_bool($want) || JSON::PP::is_bool($got) ) {
                    my $wb =
                      JSON::PP::is_bool($want)
                      ? ( $$want ? 1 : 0 )
                      : ( $want  ? 1 : 0 );
                    my $gb =
                      JSON::PP::is_bool($got)
                      ? ( $$got ? 1 : 0 )
                      : ( $got  ? 1 : 0 );
                    $ok = 0 unless $wb == $gb;
                }
                elsif ( "$got" ne "$want" ) {
                    $ok = 0;
                }
                last unless $ok;
            }
            push @matched, [ $cname, $c ] if $ok;
        }
        Selecto::Error->throw(
            'action_case_mismatch',
            "action $action_id requires exactly one matching case (matched "
              . scalar(@matched) . ')',
            { action => $action_id, matched => [ map { $_->[0] } @matched ] }
        ) unless @matched == 1;
        ( $case_name, $case_spec ) = @{ $matched[0] };

# Merge case-specific inputs if any (and strictly enforce unknown inputs for matched case)
        my $combined_specs = {
            %$base_input_specs,
            (
                ref( $case_spec->{inputs} ) eq 'HASH'
                ? %{ $case_spec->{inputs} }
                : ()
            ),
        };
        $inputs = _prepare_inputs( $action_id, $operation, $combined_specs,
            $raw_inputs, $contract );
    }

    # Check required inputs (from base + matched case)
    my $all_input_specs = {
        %$base_input_specs,
        (
            $case_spec && ref( $case_spec->{inputs} ) eq 'HASH'
            ? %{ $case_spec->{inputs} }
            : ()
        ),
    };
    for my $iname ( sort keys %$all_input_specs ) {
        my $ispec = $all_input_specs->{$iname};
        next unless ref($ispec) eq 'HASH';
        if ( Selecto::Domain::V3::Decode::is_bool( $ispec->{required} )
            && ${ $ispec->{required} } )
        {
            Selecto::Error->throw(
                'missing_action_input',
                "action $action_id requires input $iname",
                { action => $action_id, input => $iname }
              )
              unless exists( $inputs->{$iname} )
              && defined( $inputs->{$iname} );
        }
    }

    # Collect any `refers_to` guards declared on inputs
    my @input_refs;
    for my $iname ( sort keys %$all_input_specs ) {
        my $ispec = $all_input_specs->{$iname};
        next unless ref($ispec) eq 'HASH'       && exists $ispec->{refers_to};
        next unless exists( $inputs->{$iname} ) && defined( $inputs->{$iname} );
        push @input_refs,
          {
            input     => $iname,
            value     => $inputs->{$iname},
            refers_to =>
              Selecto::Domain::V3::Decode->copy( $ispec->{refers_to} ),
          };
    }

    # 3. Resolve target & expected cardinality
    my ( $scope_kind, $filters, $expected, $target ) =
      _resolve_target( $contract, $action_id, $action, $operation,
        $intent->{target}, $options{limits} );

# 4. Keep raw v3 `if` filter ASTs (plain data so Action::Plan stays serializable)
    my @if_filters;
    if ( ref( $action->{if} ) eq 'ARRAY' && @{ $action->{if} } ) {
        for my $cond ( @{ Selecto::Domain::V3::Decode->copy( $action->{if} ) } )
        {
            if (   ref($cond) eq 'ARRAY'
                && @$cond == 3
                && !ref( $cond->[0] )
                && $cond->[0] eq 'eq'
                && !ref( $cond->[1] )
                && index( $cond->[1], '.' ) < 0
                && !ref( $cond->[2] ) )
            {
                push @$filters, [ $cond->[1], $cond->[2] ];
            }
            else {
                push @if_filters, $cond;
            }
        }
    }

    # 5. Resolve `set` template for insert/update/upsert
    my $changes       = {};
    my %system_values = ();
    my $conflict_target;
    if (   $operation eq 'insert'
        || $operation eq 'update'
        || $operation eq 'upsert' )
    {
        my $tpl =
          $operation eq 'upsert'
          ? (
            ref( $action->{upsert} ) eq 'HASH'
            ? ( $action->{upsert}{set} // $action->{upsert} )
            : {}
          )
          : (
            ref( $action->{$operation} ) eq 'HASH'
            ? $action->{$operation}
            : {}
          );
        my %merged_tpl = %$tpl;
        delete @merged_tpl{qw(conflict_target)} if $operation eq 'upsert';
        if ( $case_spec && ref( $case_spec->{$operation} ) eq 'HASH' ) {
            my $ctpl = $case_spec->{$operation};
            for my $col ( keys %$ctpl ) {
                next if $operation eq 'upsert' && $col eq 'conflict_target';
                $merged_tpl{$col} = $ctpl->{$col};
            }
        }
        for my $col ( sort keys %merged_tpl ) {
            my $raw_v = $merged_tpl{$col};
            if (   ref($raw_v) eq 'ARRAY'
                && @$raw_v == 2
                && !ref( $raw_v->[0] )
                && $raw_v->[0] eq 'input'
                && !ref( $raw_v->[1] )
                && !exists( $inputs->{ $raw_v->[1] } ) )
            {
                # Optional input omitted without default leaves the column alone.
                next;
            }
            my ( $val, $sys ) =
              _resolve_v3_value( $raw_v, $inputs, $context, $action_id, $col );
            $changes->{$col} = $val;
            $system_values{$col} = $sys if defined $sys;
        }
        if ( $operation eq 'upsert' ) {
            $conflict_target =
              ( $case_spec ? $case_spec->{conflict_target} : undef )
              // $action->{conflict_target} // (
                  $case_spec && ref( $case_spec->{upsert} ) eq 'HASH'
                ? $case_spec->{upsert}{conflict_target}
                : undef
              ) // (
                ref( $action->{upsert} ) eq 'HASH'
                ? $action->{upsert}{conflict_target}
                : undef
              );
            if ( !$conflict_target ) {
                my $ct =
                  ( $writes->{operations} // {} )->{upsert}{conflict_targets};
                $conflict_target = Selecto::Domain::V3::Decode->copy( $ct->[0] )
                  if ref($ct) eq 'ARRAY' && @$ct == 1;
            }
        }
    }

    # Collect action `if` preconditions (and transition guards)
    my $transition;
    my @preconditions;
    my $if_conds =
      ( $case_spec && ref( $case_spec->{if} ) eq 'ARRAY' )
      ? $case_spec->{if}
      : $action->{if};
    if ( ref($if_conds) eq 'ARRAY' ) {
        for my $cond (@$if_conds) {
            next
              unless ref($cond) eq 'ARRAY'
              && @$cond >= 2
              && !ref( $cond->[0] )
              && !ref( $cond->[1] );
            my $op  = $cond->[0] eq 'neq' ? 'ne' : $cond->[0];
            my %pre = (
                field      => $cond->[1],
                comparator => $op,
            );
            $pre{value} = Selecto::Domain::V3::Decode->copy( $cond->[2] )
              if @$cond >= 3;
            push @preconditions, \%pre;
        }
    }
    my $trans_map =
      ref( $writes->{transitions} ) eq 'HASH' ? $writes->{transitions} : {};
    for my $col ( sort keys %$changes ) {
        next unless ref( $trans_map->{$col} ) eq 'HASH';
        my $to = $changes->{$col};
        next if !defined($to) || ref($to);
        my @froms = grep {
            my $allowed = $trans_map->{$col}{$_};
            ref($allowed) eq 'ARRAY' && grep { "$_" eq "$to" } @$allowed;
        } sort keys %{ $trans_map->{$col} };
        if (@froms) {
            $transition = { field => $col, from => \@froms, to => $to };
            my $tpre =
              @froms == 1
              ? { field => $col, comparator => 'eq', value => $froms[0] }
              : { field => $col, comparator => 'in', value => \@froms };
            # Keep the transition visible to capability checks. The engine
            # combines ordinary filters with any remaining raw if predicates.
            push @preconditions, $tpre
              unless grep { $_->{field} eq $col && Selecto::Action::Planner::_same_value( $_, $tpre ) }
              @preconditions;
            if ( @froms == 1 ) {
                my $filter = [ $col, $froms[0] ];
                push @$filters, $filter
                  unless grep { @$_ == 2 && $_->[0] eq $col && Selecto::Action::Planner::_same_value( $_, $filter ) }
                  @$filters;
            }
            else {
                my $guard = [ 'in', $col, \@froms ];
                @if_filters = grep { !Selecto::Action::Planner::_same_value( $_, $guard ) } @if_filters;
                push @$filters, [ $col, 'in', \@froms ];
            }
        }
    }

    # Collection patches
    my $patches_spec = (
          $case_spec && exists( $case_spec->{collection_patches} )
        ? $case_spec->{collection_patches}
        : undef
    ) // $action->{collection_patches};
    my $collection_patches = {};
    if ( ref($patches_spec) eq 'HASH' && keys %$patches_spec ) {
        my %normalized_specs;
        for my $rel ( sort keys %$patches_spec ) {
            my $ps = $patches_spec->{$rel};
            if ( ref($ps) eq 'HASH' ) {
                my %copy = %$ps;
                $copy{from_input} = delete $copy{input}
                  if !exists( $copy{from_input} ) && exists( $copy{input} );
                $copy{target} = [ 'relationship', $copy{target} ]
                  if defined( $copy{target} ) && !ref( $copy{target} );
                $copy{target} //= [ 'relationship', $rel ];
                $normalized_specs{$rel} = \%copy;
            }
            elsif ( ref($ps) eq 'ARRAY' && @$ps == 2 && $ps->[0] eq 'input' ) {
                $normalized_specs{$rel} = {
                    target     => [ 'relationship', $rel ],
                    from_input => $ps->[1],
                };
            }
        }
        $collection_patches = Selecto::Action::Planner::_collection_patches(
            { collection_patches => \%normalized_specs }, $inputs, );
    }

    my $returning = (
          $case_spec && exists( $case_spec->{returning} )
        ? $case_spec->{returning}
        : undef
    ) // $action->{returning};

    my $may_leave =
      ref( $action->{may_leave} ) eq 'ARRAY'
      ? [ @{ $action->{may_leave} } ]
      : undef;

    my $capability =
      defined( $action->{capability} ) ? "$action->{capability}" : undef;

    return Selecto::Action::Plan->new(
        action               => $action_id,
        type                 => 'v3_action',
        operation            => $operation,
        scope                => $scope_kind,
        capability           => $capability,
        target               => $target,
        filters              => $filters,
        changes              => $changes,
        expected_cardinality => $expected,
        transition           => $transition,
        preconditions        => \@preconditions,
        inputs               => $inputs,
        variant              => undef,
        execution_case       => $case_name,
        collection_patches   => $collection_patches,
        conflict_target      => $conflict_target,
        system_values        => \%system_values,
        v3_action_grant      => {
            operation       => $operation,
            fields          => [ sort keys %$changes ],
            returning       => $returning,
            conflict_target => $conflict_target,
        },
        v3_may_leave  => $may_leave,
        v3_if_filters => \@if_filters,
        v3_input_refs => \@input_refs,
        v3_host       => $operation eq 'host'
        ? Selecto::Domain::V3::Decode->copy( $action->{host} )
        : undef,
        v3_events => $operation eq 'events'
        ? Selecto::Domain::V3::Decode->copy( $action->{events} )
        : undef,
    );
}

sub _prepare_inputs {
    my ( $action_id, $operation, $specs, $raw_inputs, $contract,
        $allowed_for_unknown )
      = @_;
    my %inputs        = %$raw_inputs;
    my $check_allowed = $allowed_for_unknown // $specs;

    # Refuse unknown inputs
    for my $k ( sort keys %inputs ) {
        Selecto::Error->throw(
            'unknown_action_input',
            "action $action_id does not accept input $k",
            { action => $action_id, input => $k }
        ) unless exists $check_allowed->{$k};
    }

    # Apply defaults & validate scalar vs structured input shapes
    for my $iname ( sort keys %$specs ) {
        my $ispec = $specs->{$iname};
        next unless ref($ispec) eq 'HASH';
        if ( !exists( $inputs{$iname} ) && exists( $ispec->{default} ) ) {
            $inputs{$iname} =
              Selecto::Domain::V3::Decode->copy( $ispec->{default} );
        }
        next unless exists( $inputs{$iname} ) && defined( $inputs{$iname} );
        my $itype = $ispec->{type} // '';
        my $val   = $inputs{$iname};
        if ( $itype eq 'json' || $itype eq 'map' ) {
            require Selecto::Action::Planner;
            Selecto::Error->throw(
                'invalid_action_input',
                "JSON action input $iname must contain only JSON values",
                { input => $iname }
            ) unless Selecto::Action::Planner::_json_value($val);
        }
        elsif ( $itype eq 'array' || $itype eq 'collection' ) {
            Selecto::Error->throw(
                'invalid_action_input',
                "array action input $iname must be a list",
                { input => $iname }
            ) unless ref($val) eq 'ARRAY';
        }
        elsif ( $itype eq 'boolean' ) {
            if ( JSON::PP::is_bool($val) ) {

                # valid boolean
            }
            elsif (!ref($val) && lc("$val") eq 'true'
                || !ref($val) && "$val" eq '1' )
            {
                $inputs{$iname} = JSON::PP::true;
            }
            elsif (!ref($val) && lc("$val") eq 'false'
                || !ref($val) && "$val" eq '0' )
            {
                $inputs{$iname} = JSON::PP::false;
            }
            else {
                Selecto::Error->throw(
                    'invalid_action_input',
                    "boolean action input $iname is invalid",
                    { input => $iname }
                );
            }
        }
        elsif ( ref($val) ) {
            Selecto::Error->throw(
                'invalid_action_input',
                "scalar action input $iname must be a scalar",
                { input => $iname }
            );
        }
    }

    # Run DataRules normalization + validation for `action_input` stage
    my $raw_rules =
      ( ref( $contract->{rules} ) eq 'HASH' && keys %{ $contract->{rules} } )
      ? $contract->{rules}
      : (    ref( $contract->{source} ) eq 'HASH'
          && ref( $contract->{source}{rules} ) eq 'HASH'
          && keys %{ $contract->{source}{rules} } ) ? $contract->{source}{rules}
      : undef;
    if ($raw_rules) {
        my $rules   = Selecto::DataRules->parse($raw_rules);
        my $display = Selecto::Action::Planner::_display_values( \%inputs );
        my $normalized =
          Selecto::WriteRules->evaluate( $rules, 'action_input', $operation,
            \%inputs, action => $action_id );
        for my $k ( keys %$normalized ) {
            $inputs{$k} = $normalized->{$k}
              unless Selecto::Action::Planner::_same_value( $normalized->{$k},
                $display->{$k} );
        }
    }
    return \%inputs;
}

sub _resolve_v3_value {
    my ( $raw, $inputs, $context, $action_id, $col ) = @_;
    if ( ref($raw) eq 'ARRAY' && @$raw ) {
        my $tag = $raw->[0];
        if ( $tag eq 'input' ) {
            my $iname = $raw->[1];
            return ( $inputs->{$iname}, undef );
        }
        if ( $tag eq 'context' ) {
            my $cname = $raw->[1];
            Selecto::Error->throw(
                'missing_context',
                "action $action_id requires context value $cname",
                { action => $action_id, context => $cname }
            ) unless exists $context->{$cname};
            return ( $context->{$cname}, undef );
        }
        if ( $tag eq 'now' ) {
            return ( [ 'system', 'now' ], 'now' );
        }
        if ( $tag eq 'null' ) {
            return ( undef, undef );
        }
        if ( $tag eq 'literal' ) {
            return ( $raw->[1], undef );
        }
    }
    return ( Selecto::Domain::V3::Decode->copy($raw), undef );
}

sub _resolve_target {
    my ( $contract, $action_id, $action, $operation, $raw_target, $limits ) =
      @_;
    require Selecto::Action::Planner;
    $limits //= Selecto::Limits->new;

    if ( $operation eq 'insert' || $operation eq 'upsert' ) {
        return Selecto::Action::Planner::_create_target( {}, $raw_target );
    }

    if ( $operation eq 'host' || $operation eq 'events' ) {
        my $tcfg =
          ref( $action->{targets} ) eq 'HASH' ? $action->{targets} : undef;
        if ( !$tcfg ) {
            return ( 'none', [], [ 'exactly', 0 ], undef )
              unless defined $raw_target;
        }
    }

    my $tcfg =
      ref( $action->{targets} ) eq 'HASH'
      ? $action->{targets}
      : { min => 1, max => 1 };
    my $min = $tcfg->{min} // 1;
    my $max = $tcfg->{max} // 1;

    my $is_bulk       = $max > 1 ? 1 : 0;
    my $compat_action = {
        scope => (
            $is_bulk
              && ( ref($raw_target) eq 'HASH' && exists $raw_target->{ids}
                || $min > 1 ) ? 'bulk' : $is_bulk ? 'bulk' : 'row'
        ),
        (
            $is_bulk
            ? (
                bulk      => { enabled  => 1,    max_targets => $max },
                selection => { min_rows => $min, max_rows    => $max },
              )
            : ()
        ),
    };

    # Allow single-row target on an action with min == 1 && max > 1
    if (   $is_bulk
        && $min == 1
        && !( ref($raw_target) eq 'HASH' && exists $raw_target->{ids} )
        && defined $raw_target )
    {
        $compat_action->{scope} = 'row';
    }
    my $op_spec = { bulk => $is_bulk };
    return Selecto::Action::Planner::_target( $contract, $compat_action,
        $op_spec, $raw_target, $limits );
}

1;
