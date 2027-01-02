package Selecto::Error;

use 5.034;
use strict;
use warnings;
use Exporter qw(import);
use overload '""' => 'as_string', bool => sub { 1 }, fallback => 1;

# The native code vocabulary is data, not a closed validation rule: an adapter
# may supply a future code and new()/to_hash() preserve it unchanged. Constants
# and the known-code predicate are derived from this one catalog.
my %KNOWN;

BEGIN {
    %KNOWN = map { $_ => 1 } qw(
      action_capability_denied
      action_capability_mismatch
      action_capability_not_declared
      action_cardinality_mismatch
      action_confirmation_outdated
      action_confirmation_unsupported
      action_execution_case_not_found
      action_field_not_writable
      action_grant_invalid
      action_grant_mismatch
      action_needs_confirmation
      action_operation_not_enabled
      action_plan_mismatch
      action_policy_mismatch
      action_precondition_field_not_found
      action_preconditions_unsupported_operation
      action_refused
      action_scope_mismatch
      action_variant_not_found
      ad_hoc_join_forbidden
      ad_hoc_source_forbidden
      adapter_contract_mismatch
      adapter_failure
      ambiguous_action_execution_case
      ambiguous_action_variant
      ambiguous_foreign_key_tenant_field
      api_result_limit_exceeded
      audit_failed
      batch_context_conflict
      batch_graph_strategy_unsupported
      batch_result_count_mismatch
      batch_result_type_mismatch
      batch_rule_strategy_unsupported
      bulk_action_operation_not_enabled
      cancelled
      canonical_api_requires_domain_contract
      canonical_api_requires_domain_identity
      cardinality_mismatch
      catalog_baseline_missing
      catalog_database_forbidden
      catalog_domain_refused
      catalog_id_missing
      catalog_pin_unavailable
      catalog_source_failed
      change_not_shown
      choice_membership_invalid
      choice_membership_resolver_required
      choice_source_not_found
      compiled_input_mismatch
      compiled_upsert_mismatch
      configured_selecto_required
      conflict
      conflict_target_not_declared
      conflicting_trusted_tenant_context
      conflicting_write_scope
      count_unavailable
      db_context_mismatch
      db_context_refused
      db_context_required
      db_context_role_refused
      db_context_tenant_mismatch
      invalid_db_context
      data_rule_failed
      database_check_violation
      database_data_violation
      database_deadlock_detected
      database_foreign_key_violation
      database_lock_timeout
      database_not_null_violation
      database_unique_violation
      declared_fingerprint_dropped
      domain_input_too_deep
      domain_input_too_large
      domain_string_too_long
      missing_field_description
      shared_to_tenant
      unused_join
      unused_schema
      domain_composition_collision
      domain_fingerprint_computed
      domain_forbidden
      domain_modified_after_configuration
      domain_not_found
      domain_publication_denied
      domain_registry_failed
      domain_registry_mismatch
      domain_schema_deprecated
      duplicate_adapter
      duplicate_assignment_identifier
      duplicate_batch_operation_name
      duplicate_domain
      duplicate_filter_identifier
      duplicate_returning_identifier
      edit_handle_expired
      evaluation_limit
      expected_cardinality_policy_violation
      expected_version_required
      export_busy
      export_limit_exceeded
      extension_not_installed
      field_choice_source_not_bound
      field_not_found
      field_not_public
      foreign_key_source_mismatch
      foreign_key_tenant_scope_undeclared
      generated_value_missing
      handle_owned_by_stream
      handler_failed
      hidden_field
      host_bound_field
      host_bound_upsert_unsupported
      if_match_not_supported
      immutable_domain
      immutable_revision
      import_action_input_missing
      import_action_input_not_enabled
      import_action_not_enabled
      import_action_requires_match
      import_cell_limit_exceeded
      import_column_limit_exceeded
      import_column_missing
      import_configuration_limit_exceeded
      import_decoded_limit_exceeded
      import_domain_changed
      import_field_not_enabled
      import_file_empty
      import_file_limit_exceeded
      import_idempotency_not_supported
      import_invalid_action_input
      import_key_ambiguous
      import_key_incomplete
      import_key_set_not_found
      import_no_operation
      import_not_enabled
      import_parser_error
      import_preview_limit_exceeded
      import_required_value_missing
      import_row_limit_exceeded
      import_source_not_allowed
      import_total_cell_limit_exceeded
      import_transform_failed
      import_transform_not_allowed
      internal_failure
      invalid_action_changes
      invalid_action_collection_patch
      invalid_action_confirmation
      invalid_action_contract
      invalid_action_engine
      invalid_action_execution_cases
      invalid_action_grant
      invalid_action_groups
      invalid_action_input
      invalid_action_inputs
      invalid_action_intent
      invalid_action_phase
      invalid_action_plan
      invalid_action_precondition
      invalid_action_precondition_comparator
      invalid_action_precondition_field
      invalid_action_precondition_value
      invalid_action_preconditions
      invalid_action_target
      invalid_action_transition
      invalid_action_variant
      invalid_action_variants
      invalid_adapter
      invalid_analytics
      invalid_api_handler
      invalid_api_host
      invalid_api_query
      invalid_api_result
      invalid_api_write
      invalid_argument
      invalid_authorization_surface
      invalid_canned_page
      invalid_canonical_api_path
      invalid_capability_decision
      invalid_capability_policy
      invalid_catalog
      invalid_catalog_pin
      invalid_catalog_source
      invalid_choice_field
      invalid_choice_request
      invalid_choice_resolver
      invalid_choice_result
      invalid_choice_sources
      invalid_co_domain
      invalid_co_domain_lookup
      invalid_co_domain_result
      invalid_connection
      invalid_data_rules_contract
      invalid_data_rules_request
      invalid_document_plan
      invalid_domain
      invalid_domain_contract
      invalid_domain_id
      invalid_domain_overlay
      invalid_domain_projection
      invalid_domain_ref
      invalid_domain_registry
      invalid_domain_schema
      invalid_edit_handle
      invalid_expected_cardinality
      invalid_field
      invalid_field_policy
      invalid_foreign_key
      invalid_graph
      invalid_handler_result
      invalid_handlers
      invalid_identifier
      invalid_if_match
      invalid_import
      invalid_import_configuration
      invalid_import_contract
      invalid_import_file
      invalid_import_host
      invalid_importer
      invalid_join_conditions
      invalid_limits
      invalid_operation
      invalid_options_request_target
      invalid_planned_operation
      invalid_predicate
      invalid_predicate_value
      invalid_query
      invalid_query_budget
      invalid_query_contract
      invalid_query_enforcement
      invalid_query_library
      invalid_query_member
      invalid_query_members
      invalid_query_policy
      invalid_registered_domain
      invalid_relationship_bounds
      invalid_registry_context
      invalid_registry_result
      invalid_related_value_rule
      invalid_relationship_ownership
      invalid_request
      invalid_resource_value
      invalid_response_filename
      invalid_response_format
      invalid_result
      invalid_returning_policy
      invalid_row_revision
      invalid_rule_version
      invalid_schema_version
      invalid_scope_policy
      invalid_shape_release
      invalid_source_relationships
      invalid_spa_host
      invalid_spa_query
      invalid_static_filter
      invalid_stream
      invalid_tenant_context
      invalid_tenant_field
      invalid_tenant_scope
      invalid_text_pattern
      invalid_transaction
      invalid_value
      invalid_value_expression
      invalid_write
      invalid_write_builder
      invalid_write_capabilities
      invalid_write_context
      invalid_write_contract
      invalid_write_filter
      invalid_write_graph
      invalid_write_identifier
      invalid_write_operation
      invalid_write_policy
      malformed_request
      missing_action_input
      missing_adapter
      missing_capability_resolver
      missing_domain_contract
      missing_foreign_key
      missing_foreign_key_context
      missing_host_context
      missing_optional_feature
      missing_predicate
      missing_required_write_fields
      missing_tenant_scope
      mixed_query_domains
      mixed_query_policies
      mixed_tenant_scopes
      non_canonical_value
      not_found
      opaque_planned_operation
      operation_forbidden
      operation_not_implemented
      operation_rejected
      operation_unsupported
      overlay_collision
      overlay_fields_not_columns
      overlay_schema_version
      ownership_storage_not_evaluable
      query_budget_busy
      query_budget_exceeded
      query_budget_restore_failed
      query_budget_unavailable
      query_budget_unsupported
      query_enforcement_requires_filter
      query_enforcement_unsupported_operation
      query_enforcement_unsupported_query
      query_error
      query_field_not_found
      query_library_cycle
      query_rule_not_evaluable
      query_rule_unsupported_field
      query_rule_unsupported_predicate
      query_rule_violation
      query_source_mismatch
      quota_exceeded
      raw_sql_forbidden
      related_collection_limit_exceeded
      required_data_rule_pending
      resource_limit_exceeded
      resource_not_found
      response_encoding_failed
      response_format_not_acceptable
      result_limit_exceeded
      retarget_not_allowed
      returning_policy_violation
      retry_key_reused
      revision_not_found
      route_not_found
      row_revision_mismatch
      row_revision_required
      row_revision_requires_identity
      schema_version_inferred
      source_relationship_not_found
      stale_domain_fingerprint
      stale_explorer_features
      stale_nested_detail_context
      stale_revision
      storage_error
      stream_busy
      stream_cleanup_failed
      tenant_context_mismatch
      tenant_field_removed
      tenant_mismatch
      tenant_not_declared
      tenant_prefix_mismatch
      tenant_required
      tenant_scope_ambiguous
      tenant_scope_conflict_target
      tenant_scope_mismatch
      tenant_scope_missing
      transaction_outcome_unknown
      transaction_state_unsafe
      transaction_unavailable
      undeclared_write_identifier
      ungoverned_write
      unknown_action_input
      unknown_adapter
      unknown_association
      unknown_co_domain
      unknown_domain_key
      unknown_field
      unknown_foreign_key_tenant_field
      unknown_query_library_definition
      unknown_query_member
      unknown_rule_option
      unresolved_rule_reference
      unsupported
      unsupported_action_cardinality
      unsupported_action_collection_patch
      unsupported_action_executor
      unsupported_action_operation
      unsupported_document_action
      unsupported_feature
      unsupported_media_type
      unsupported_operation
      unsupported_precision
      unsupported_protocol_version
      unsupported_query_member
      unsupported_rule_operator
      unsupported_schema_version
      unsupported_scope_predicate
      unsupported_tenant_scope_source
      unsupported_upsert_conflict_target
      unsupported_write_rule
      write_capability_missing
      write_field_not_writable
      write_foreign_key_violation
      write_operation_not_enabled
      write_policy_missing
      write_protocol_mismatch
      write_relation_mismatch
      write_returning_missing
      writes_scope_tenant_removed
    );
    require constant;
    constant->import( { map { uc($_) => $_ } keys %KNOWN } );
}

our @EXPORT_OK   = map { uc } sort keys %KNOWN;
our %EXPORT_TAGS = ( codes => \@EXPORT_OK );

sub known_codes { return [ sort keys %KNOWN ]; }

sub is_known_code {
    my ( $invocant, $code ) = @_;
    $code = $invocant->code if @_ == 1 && ref($invocant);
    return defined($code) && !ref($code) && exists( $KNOWN{$code} ) ? 1 : 0;
}

sub new {
    my ( $class, %args ) = @_;
    return bless {
        code    => "$args{code}",
        message => "$args{message}",
        details => $args{details}
          && ref( $args{details} ) eq 'HASH' ? { %{ $args{details} } } : {},
        exists( $args{cause} ) ? ( cause => $args{cause} ) : (),
    }, $class;
}

sub throw {
    my ( $class, $code, $message, $details ) = @_;
    die $class->new(
        code    => $code,
        message => $message,
        details => $details // {}
    );
}

sub code    { return $_[0]->{code}; }
sub message { return $_[0]->{message}; }
sub details { return { %{ $_[0]->{details} } }; }
sub cause   { return $_[0]->{cause}; }

sub to_hash {
    my ($self) = @_;
    return {
        type    => $self->{code},
        message => $self->{message},
        details => { %{ $self->{details} } },
    };
}

sub as_string { return $_[0]->{message}; }

1;

__END__

=head1 NAME

Selecto::Error - structured exceptions with stable codes

=head1 SYNOPSIS

  use Selecto::Error qw(CARDINALITY_MISMATCH);
  use Scalar::Util qw(blessed);

  my $ok = eval { $engine->execute_write($command); 1 };
  if (!$ok) {
      my $error = $@;
      die $error unless blessed($error) && $error->isa('Selecto::Error');
      if ($error->code eq CARDINALITY_MISMATCH) { ... }
      warn $error->message;           # also what "$error" stringifies to
      my $details = $error->details;  # e.g. {expected => 1}
      my $json    = $error->to_hash;  # {type => ..., message => ..., details => {...}}
  }

  Selecto::Error->throw('my_code', 'Something failed', {field => 'name'});

=head1 DESCRIPTION

Selecto refusals are C<Selecto::Error> exceptions. Match on C<code>:
codes are stable and shared with the other Selecto implementations, while
messages are meant for people and may change. Plain DBI driver failures are
sanitized as C<query_error> or a C<database_*_violation> code for supported
constraint failures, without connection strings, credentials or raw driver
messages. Safe SQLSTATE/category details may be retained. Host-supplied messages
and details remain the host's responsibility.

Concrete DBI adapters preserve blessed host exceptions, including cancellation
objects, after cleanup. Those exceptions need not implement C<code>; check the
exception class before handling a Selecto refusal and rethrow other objects
unchanged, as in the synopsis. An earlier operation exception takes precedence
over a later cleanup failure. An exception that interrupts a C<COMMIT> of Selecto
does not say whether the write was saved: it becomes the L</cause> of
C<transaction_outcome_unknown>.

The object stringifies to its message and is always true in boolean context.
Constants use uppercase code names and can be imported individually or together:

  use Selecto::Error qw(MISSING_TENANT_SCOPE);
  # Or: use Selecto::Error qw(:codes);
  if ($error->code eq MISSING_TENANT_SCOPE) { ... }

Nothing is exported by default. Fully qualified constants such as
C<Selecto::Error::MISSING_TENANT_SCOPE()> remain available.
The published catalog includes native refusal and contract diagnostic codes.
It does not restrict adapters to those codes: unknown codes remain exact strings
in C<code> and C<to_hash>.

=head1 METHODS

=head2 is_known_code

  Selecto::Error->is_known_code($code);
  $error->is_known_code;

Returns a boolean identifying a code in this version's native catalog. Unknown
codes are valid errors; handle them using C<code> rather than matching a message.

=head2 known_codes

Returns a detached, sorted array reference containing the published code strings.
For each code, the uppercase constant returns that exact wire spelling.

=head2 new

  my $error = Selecto::Error->new(code => $code, message => $message, details => \%details);

=head2 throw

  Selecto::Error->throw($code, $message, \%details);

Constructs an error and C<die>s with it.

=head2 code, message, details

Accessors. C<details> returns a shallow copy.

=head2 cause

What the driver or the host raised, where Selecto keeps it: today only with
C<transaction_outcome_unknown>. Otherwise C<undef>. It may hold SQL or values,
so it is for the host's own log; C<to_hash> and C<as_string> leave it out.

=head2 to_hash

Returns C<< {type => $code, message => $message, details => {...}} >>, the
shape used in canonical API error responses.

=head2 as_string

Returns the message.

=head1 SEE ALSO

L<Selecto>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
