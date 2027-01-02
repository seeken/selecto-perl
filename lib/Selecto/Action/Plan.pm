package Selecto::Action::Plan;

use 5.034;
use Mojo::Base -base, -signatures;

has [
    qw(
      action type operation scope capability target filters changes expected_cardinality
      transition preconditions inputs variant execution_case collection_patches conflict_target system_values
      v3_action_grant v3_may_leave v3_if_filters v3_input_refs v3_first_value v3_host v3_events row_revision expected_version
    )
];

sub to_hash ($self) {
    require Selecto::Action::Planner;
    Selecto::Action::Planner->_admit_provenance_tree($self);
    return Selecto::Action::Planner->_copy_values(
        {
            action               => $self->action,
            type                 => $self->type,
            operation            => $self->operation,
            scope                => $self->scope,
            capability           => $self->capability,
            target               => $self->target,
            filters              => $self->filters,
            changes              => $self->changes,
            expected_cardinality => $self->expected_cardinality,
            transition           => $self->transition,
            preconditions        => $self->preconditions,
            inputs               => $self->inputs,
            variant              => $self->variant,
            execution_case       => $self->execution_case,
            collection_patches   => $self->collection_patches,
            conflict_target      => $self->conflict_target,
            system_values        => $self->system_values,
            (
                exists( $self->{row_revision} )
                ? ( row_revision => $self->row_revision )
                : ()
            ),
            (
                exists( $self->{expected_version} )
                ? ( expected_version => $self->expected_version )
                : ()
            ),
        },
        code => 'invalid_action_plan'
    );
}

1;

__END__

=head1 NAME

Selecto::Action::Plan - a constrained write intent produced by action planning

=head1 SYNOPSIS

  my $plan = $engine->plan_action({action => 'archive', target => 7});

  $plan->operation;              # 'update'
  $plan->filters;                # [['id', 7], ['state', 'done']]
  $plan->changes;                # {state => 'archived'}
  $plan->expected_cardinality;   # ['exactly', 1]
  my $data = $plan->to_hash;

=head1 DESCRIPTION

Plans are returned by L<Selecto::Action/plan> and
L<Selecto::Engine/plan_action> and consumed by the engine's
C<preview_action>, C<execute_action> and C<grant_action>. Treat them as
read-only values; build a new plan instead of changing one.

=head1 ACCESSORS

=over 4

=item C<action>, C<type>, C<operation>, C<scope>, C<capability>

The declared action and its resolved operation and scope (C<row> or
C<bulk>).

=item C<target>

The normalized target: a scalar primary-key value, a compound row identity
object naming every primary-key field, or C<< {ids => [...]} >> for a scalar
bulk target.

=item C<filters>

Field-first filters, C<[field, value]> for equality or
C<[field, comparator, value]>, combining the target, transition source state
and declared preconditions.

=item C<changes>

The assignments the action makes, after input substitution.

=item C<conflict_target>

The exact ordered conflict target resolved from the selected upsert execution,
including any variant or case. Execution checks it against the domain allowlist.

=item C<system_values>

Planner-produced provenance for authored system assignments (currently a map
from temporal field names to C<now>). C<changes> keeps the display value
C<['system','now']>; only this separate map gives it instruction semantics.
Request input never supplies this map. Both fields are included in C<to_hash>
and therefore the action grant digest. Treat serialized plans as host-owned
values; accept request intents through the planner, never as arbitrary plans.

=item C<expected_cardinality>

C<['exactly', $n]>.

=item C<transition>, C<preconditions>, C<inputs>, C<variant>,
C<execution_case>, C<collection_patches>

Planning details for resolvers, audit records and host executors.

=back

=head2 to_hash

Returns a deep copy of all fields as a plain hash.

=head1 SEE ALSO

L<Selecto>, L<Selecto::Action>, L<Selecto::Engine/ACTIONS>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
