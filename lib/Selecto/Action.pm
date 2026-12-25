package Selecto::Action;

use 5.034;
use strict;
use warnings;
use Selecto::Action::Capability ();
use Selecto::Action::Planner    ();
use Selecto::Error              ();

sub plan {
    my ( $class, $domain, $intent, %options ) = @_;
    return Selecto::Action::Planner->plan( $domain, $intent, %options );
}

# An opaque handle for a genuine planned action is deliberately not a portable
# authored Operation. Execute an accepted plan through the native action path.
sub planned_operation {
    my ( $class, $domain, $intent, %options ) = @_;
    require Scalar::Util;
    require Selecto::Domain::QueryContract;
    require Selecto::ConfiguredDomain;
    require Selecto::OperationBudget;
    my $plain_intent =
      Selecto::Domain::QueryContract->copy_declaration($intent);
    if ( ( Scalar::Util::blessed($domain) // '' ) eq 'Selecto::Domain' ) {
        Selecto::ConfiguredDomain->digest( $domain, {} );
    }
    else {
        $domain = Selecto::Domain::QueryContract->copy_declaration($domain);
    }
    Selecto::Error->throw( 'invalid_argument',
        'unknown planned operation option' )
      if grep { $_ ne 'limits' } keys %options;
    Selecto::Action::Planner->_admit_provenance_tree( \%options, 1 );
    my $plan = $class->plan( $domain, $plain_intent, %options );
    require Selecto::Write::PlannedOperation;
    return Selecto::Write::PlannedOperation->_from_plan($plan);
}

sub validate_provenance {
    my ( $class, $plan ) = @_;
    return Selecto::Action::Planner->validate_provenance($plan);
}

sub authorize_and_issue {
    my ( $class, $plan, $phase, %options ) = @_;

    # Provenance comes before resolver lookup or invocation, including for an
    # unregistered plan whose authored fields otherwise look legitimate.
    $class->validate_provenance($plan);
    my $engine   = delete $options{engine};
    my $resolver = delete $options{resolver};
    require Scalar::Util;
    Selecto::Error->throw( 'invalid_action_engine',
        'issuing an action grant requires a configured native engine' )
      unless ( Scalar::Util::blessed($engine) // '' ) eq 'Selecto::Engine';
    Selecto::Error->throw( 'invalid_argument',
        'unknown planned action authorization option' )
      if grep { $_ ne 'context' && $_ ne 'expires_in' } keys %options;
    require Selecto::Domain::QueryContract;
    my $plain = Selecto::Domain::QueryContract->copy_declaration(
        { phase => $phase, options => \%options } );
    Selecto::Error->throw( 'invalid_action_phase',
        'action phase must be preview or execute' )
      unless defined( $plain->{phase} )
      && !ref( $plain->{phase} )
      && $plain->{phase} =~ /\A(?:preview|execute)\z/;
    Selecto::Error->throw( 'invalid_capability_decision',
        'capability resolver must be explicit host code' )
      if defined($resolver) && ref($resolver) ne 'CODE';
    return $engine->grant_action(
        $plan,
        phase    => $plain->{phase},
        resolver => $resolver,
        %{ $plain->{options} }
    );
}

# Resolve conditional input specifications without requiring a write executor
# or a complete submission. Hosts use this for forms and lookup discovery;
# execution must still go through plan/authorize/execute.
sub input_form {
    my ( $class, $action, $inputs ) = @_;
    return Selecto::Action::Planner->input_form( $action, $inputs );
}

# The row-state guards of a declared action, without a target or inputs.
sub prerequisites {
    my ( $class, $domain, $action_id ) = @_;
    my $contract = Selecto::Action::Planner::_contract($domain);
    my $action =
      ref( $contract->{actions} ) eq 'HASH'
      ? $contract->{actions}{$action_id}
      : undef;
    Selecto::Error->throw(
        'invalid_action_intent',
        'action is not exposed by this domain contract',
        { action => $action_id }
    ) unless ref($action) eq 'HASH';
    return Selecto::Action::Planner->prerequisites( $contract, $action );
}

sub authorize {
    my ( $class, $plan, $phase, %options ) = @_;
    return Selecto::Action::Capability->authorize( $plan, $phase, %options );
}

sub capability_request {
    my ( $class, $plan, $phase ) = @_;
    return Selecto::Action::Capability->request( $plan, $phase );
}

1;

__END__

=head1 NAME

Selecto::Action - plan and authorize declared domain actions

=head1 SYNOPSIS

  # In the domain contract:
  actions => {
      archive => {
          type       => 'transition',
          scope      => 'row',                        # or bulk
          capability => 'work_items.archive',
          transition => {field => 'state', from => 'done', to => 'archived'},
          inputs     => {reason => {type => 'string', required => 1}},
          execution  => {kind => 'updato', operation => 'update',
                         set  => {state => 'archived', archive_reason => ['input', 'reason']}},
      },
  },
  capabilities => {
      'work_items.archive' => {operations => ['action', 'update'], action => 'archive'},
  },

  # In the host:
  my $plan = Selecto::Action->plan($domain, {
      action => 'archive', target => 42, inputs => {reason => 'completed'},
  });
  my $decision = Selecto::Action->authorize($plan, 'preview',
      resolver => sub { my ($request, $context) = @_; return 'enabled' });

  # Or let the engine plan, authorize and execute in one governed path:
  my $done = $engine->execute_action($engine->plan_action($intent),
      resolver => $policy, context => {actor => {id => $user_id}});

=head1 DESCRIPTION

An action is a named state change the domain declares, such as "archive",
"approve" or "restock". Callers supply only the action name, a target and
declared inputs; the domain fixes the operation, the assignments, the
transition and any preconditions. The result of planning is a
L<Selecto::Action::Plan>: a constrained write intent with an exact expected
cardinality.

Authorization is a separate step. Every action with a C<capability> must be
approved by a host I<resolver> for each phase (C<preview> and C<execute>).
Missing resolvers and C<hidden> or C<disabled> decisions fail closed.

L<Selecto::Engine/ACTIONS> is the usual way to run a plan: it
authorizes, builds the write command from the plan and executes it through
the same governance and tenant scope as any other write.

=head1 CLASS METHODS

=head2 plan

  my $plan = Selecto::Action->plan($domain_or_contract, {
      action => 'archive',
      target => 42,                   # row scope: one primary key
      # target => {ids => [3, 4, 5]}, # bulk scope: exact ids
      inputs => {reason => 'completed'},
  });

Validates the intent against the declared action and returns a
L<Selecto::Action::Plan>. Row targets have cardinality exactly one; bulk
targets have cardinality equal to the number of ids and need C<bulk> on the
write operation (a row action accepts C<ids> only with
C<< bulk => {enabled => 1} >>). Transitions add a
source-state filter and must be allowed by C<writes.transitions>. Declared
C<preconditions> are added as filters (see F<docs/action-preconditions.md>).

When the primary key's declared column type is an integer type, as the
scalar type classifier (L<Selecto::QueryEnforcement> C<classify_type>)
decides (C<int(11)>, C<bigint unsigned>, C<int8>, C<int64>, C<serial2>, C<serial8>, C<id>,
C<hugeint> and the DuckDB unsigned types included), every target
value (bare, C<< {id => ...} >> or an element of C<ids>) must be a
canonical base-10 string or an exact C<Math::BigInt> in the signed 64-bit
range (C<"42">, not C<"042">, C<"+42"> or C<" 42">), or a native integral
number (C<2.0> is 2) within +/-(2**53-1). It is normalized to a native integer before the plan
is built, so C<[2, "2"]> is a duplicate. Booleans, fractions, other strings,
references and out-of-range values are refused with C<invalid_action_target>
before any SQL. A number written with a fraction or exponent part beyond
2**53-1 (C<9007199254740992.0>, C<9.007199254740992e15>) may already have been
rounded to a neighbouring row id by a float-based reader, so it is refused,
including as an exact C<Math::BigFloat> from a decoder with C<allow_bignum>.
A native integer beyond 2**53-1 is refused too: its flags do not say how it
was written, and JSON::PP decodes C<9007199254740993e0> and C<1e17> as plain
integers. Pass such an integer as its canonical string. Exact
C<Math::BigInt> values keep the 64-bit range. The check does not apply to
other key types.

Common errors: C<invalid_action_intent> (unknown action),
C<action_scope_mismatch> (wrong target shape or a missing target),
C<invalid_action_target> (an invalid key value, an empty or duplicate C<ids>
list), C<unknown_action_input>, C<missing_action_input>,
C<action_operation_not_enabled>, C<unsupported_action_executor>.

Bulk plans always have a finite target ceiling: 1,000 raw ID occurrences by
default, reduced by C<selection.max_rows> when smaller. Standalone planning
accepts C<< limits => Selecto::Limits->new(max_action_targets => 100) >> as
trusted host configuration. IDs are counted before normalization or copying;
duplicates are rejected after normalization. Request data must not supply
limit overrides. Larger jobs should use bounded batches.

=head2 authorize

  my $decision = Selecto::Action->authorize($plan, $phase,
      resolver => $resolver, context => \%context);
  # {status => 'enabled', capability => 'work_items.archive'}

Calls C<< $resolver->($request, $context, \%options) >>, where C<$request>
is L</capability_request>. The resolver returns C<enabled>, C<disabled>,
C<hidden>, or a hash C<< {status => ..., reason => ..., code => ...} >>.
Anything but C<enabled> throws (C<action_capability_denied> by default, or
the decision's C<code>). An action without a capability is always enabled.
Without a resolver, C<missing_capability_resolver> is thrown with
C<< status => 'hidden' >> in its details.

=head2 capability_request

  my $request = Selecto::Action->capability_request($plan, 'execute');

The data a resolver receives: C<phase>, C<capability>, C<action>,
C<operation>, C<scope>, C<target>, C<filters>, C<transition> and
C<preconditions>.

=head2 prerequisites

  my $guards = Selecto::Action->prerequisites($domain, 'archive');
  # [{type => 'filter', field => 'priority', comparator => 'lte', value => 3, ...},
  #  {type => 'field_equals', field => 'state', comparator => 'eq', value => 'done', ...}]

The row state the action requires, without a target or inputs: its normalized
C<preconditions>, then its transition source state. Domains build their
C<can_E<lt>actionE<gt>> columns from these (see
L<Selecto::Domain/Action prerequisite columns>). C<plan> still checks the
operation and the full transition. Throws C<invalid_action_intent> for an
unknown action and the precondition errors of C<plan> for malformed guards.

=head2 planned_operation / validate_provenance / authorize_and_issue

C<planned_operation($domain, $intent)> creates an opaque handle by actual public
planning. It cannot be passed to the portable authored-operation compiler.
C<validate_provenance($plan)> requires the exact accepted planning object and
unchanged content. C<authorize_and_issue($plan, $phase, engine =E<gt> $engine,
resolver =E<gt> $resolver, context =E<gt> $context)> validates that provenance
before delegating to the engine's native, context-bound, expiring single-use
action grant. Serialized or caller-constructed lookalikes are refused.

=head2 input_form

  my $form = Selecto::Action->input_form($domain->actions->{check_in}, {
      documents_complete => 'false',
  });
  # {variant => 'missing_documents', inputs => {...effective specs...}, execution => {...}}

Resolves which variant a partial submission selects and returns the
effective input specifications, for building forms. It does not authorize
or execute anything; C<plan> still validates the complete submission.

=head1 DECLARING ACTIONS

=over 4

=item C<type>, C<scope>

C<scope> is C<row> or C<bulk>. C<type> is descriptive (for example
C<transition>, C<row_action>, C<bulk_action>).

=item C<execution>

C<< {kind => 'updato', operation => 'update', set => {...}} >>. C<kind> must
be C<updato>, the portable executor. C<operation> is C<insert>, C<update>,
C<upsert> or C<delete> and must be enabled in C<writes.operations>. C<set>
values may be literals, C<['input', 'name']> references, or
C<['system', 'now']> for the current timestamp. Upserts may name a
C<conflict_target> declared under C<writes.operations.upsert.conflict_targets>.
C<cases> selects one of several executions by input values.

=item C<inputs>

A map (or list with C<id>s) of input specifications with C<type>
(C<boolean> and C<collection> are normalized), C<required>, C<default> and
labels for user interfaces.

=item C<variants>

A list of C<< {id => ..., when => {input => value}, inputs => {...},
execution => {...}} >>; exactly one must match the normalized base inputs.

=item C<transition>

C<< {field => 'state', from => 'done', to => 'archived'} >>.

=item C<preconditions>

Extra guards such as C<[['eligible', 1], ['<=', 'priority', 3]]>; update and
delete only.

=item C<prerequisite_column>

Defaults to true: an action with preconditions or a transition gets a boolean
C<can_E<lt>actionE<gt>> column and Yes/No filter that tell which rows meet
them (see L<Selecto::Domain/Action prerequisite columns>). Set it false to
leave the column out.

=item C<selection>

For C<ids> targets: C<< {mode => 'rows', min_rows => 1, max_rows => 50,
presentation => 'toolbar'} >>. The planner enforces the row bounds
(C<action_cardinality_mismatch>);
C<presentation> (C<toolbar>, C<row_dialog>, C<row_inline>) is a hint for user
interfaces, and row presentations require C<< max_rows => 1 >>.

=item C<capability>

The key of an entry in C<capabilities> whose C<operations> include
C<action> and the action's operation.

=item C<confirmation>

C<< {required => 1, message => 'Pay this order?', show => ['number', 'total']} >>:
the engine runs the action only when the host names the person who confirmed
it, and only if it still is what they were shown. See F<docs/confirmation.md>.

=back

=head1 SEE ALSO

L<Selecto>, L<Selecto::Engine/ACTIONS>, L<Selecto::Action::Plan>,
L<Selecto::Action::Grant>, F<docs/action-preconditions.md>,
F<docs/confirmation.md>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
