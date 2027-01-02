package Selecto::Engine;

use Selecto::DieScope  ();
use Selecto::ReadScope ();
use 5.034;
use strict;
use warnings;
use JSON::PP                        ();
use Cpanel::JSON::XS                ();
use Time::HiRes                     ();
use B                               ();
use Scalar::Util                    qw(blessed refaddr reftype);
use Hash::Util::FieldHash           qw(fieldhash);
use Selecto::Domain                 ();
use Selecto::Domain::Ref            ();
use Selecto::Domain::Registry       ();
use Selecto::Domain::Synthetic      ();
use Selecto::Error                  ();
use Selecto::Identifier             ();
use Selecto::Query                  ();
use Selecto::QueryEnforcement       ();
use Selecto::TenantLimits           ();
use Selecto::QueryLibrary           ();
use Selecto::Write                  ();
use Selecto::Write::ParentTenant    ();
use Selecto::Write::Expression      ();
use Selecto::Write::Scope           ();
use Selecto::Write::Limits          ();
use Selecto::Write::Authorization   ();
use Selecto::Write::Capabilities    ();
use Selecto::Write::Policy          ();
use Selecto::Write::Context         ();
use Selecto::Write::FieldValidators ();
use Selecto::Action::Capability     ();
use Selecto::Action::Confirmation   ();
use Selecto::Action::Grant          ();
use Selecto::Action::Planner        ();
use Selecto::Limits                 ();
use Selecto::OperationBudget        ();
use Selecto::Write::ConflictTarget  ();
use Selecto::WriteRules             ();
use Selecto::Write::PortableCommand ();
use Selecto::DataRules              ();
use Selecto::Action::Graph          ();
use Selecto::ConfiguredDomain       ();
use Selecto::Tenant::Context        ();
use Selecto::QueryBinding           ();
use Selecto::PathAliases            ();
use Selecto::Telemetry              ();

fieldhash my %ACTION_COMMAND_WORK;
fieldhash my %CONFIGURED_DOMAIN;
my $_JSON_CANONICAL = Cpanel::JSON::XS->new->allow_nonref(1)->canonical(1);

sub _govern_graph_root {
    my ( $self, $node ) = @_;
    return $self->_governed_write( $node->{command}, _graph_node => $node );
}

# The field expression of each tenant column a write compares with the
# engine's trusted tenant, per domain object (see _tenant_comparison).
fieldhash my %TENANT_FIELDS;
fieldhash my %V3_DEFAULT_FILLS;
fieldhash my %V3_ADDED_REQUIRED;

sub _carry_v3_defaults {
    my ( $from, $to ) = @_;
    return $to unless defined($from) && defined($to) && ref($from) && ref($to);
    $V3_DEFAULT_FILLS{$to} = { %{ $V3_DEFAULT_FILLS{$from} } }
      if ref( $V3_DEFAULT_FILLS{$from} ) eq 'HASH'
      && %{ $V3_DEFAULT_FILLS{$from} };
    $V3_ADDED_REQUIRED{$to} = { %{ $V3_ADDED_REQUIRED{$from} } }
      if ref( $V3_ADDED_REQUIRED{$from} ) eq 'HASH'
      && %{ $V3_ADDED_REQUIRED{$from} };
    return $to;
}

sub _read_authority {
    my ($self) = @_;
    return [
        $self->{scope},          $self->{write_context},
        $self->{tenant_context}, $self->{tenant_required_filters},
        $self->{query_mode},     $self->{capabilities}
    ];
}

# A configured engine: one made by new or a checked transition. The domain and its
# trusted scope are the host's own objects; changing them after configuration is the
# host's business, as with any object it holds.
my $seal_domain = sub {
    my ($self) = @_;
    $CONFIGURED_DOMAIN{$self} = {};
    return $self;
};

sub assert_domain_identity {
    my ($self) = @_;
    Selecto::Error->throw(
        'domain_modified_after_configuration',
        'configured domain identity has changed',
        { path => [] }
    ) unless $CONFIGURED_DOMAIN{$self};
    return $self;
}

# The domain's write contract and this engine's limits are fixed once the engine exists,
# and admitting the contract (a full validating copy and walk of every validator) took
# most of a governed write. A successful admission is remembered for the exact domain
# and limits objects it covered; a failure is never remembered, so an invalid contract is
# refused on every command.
sub _admit_write_contract {
    my ($self) = @_;

# The memo holds the admitted objects themselves, so a freed object's address can
# never be mistaken for a new one.
    my $memo = $self->{_admitted_write_contract};
    return $self
      if $memo
      && refaddr( $memo->[0] ) == refaddr( $self->{domain} )
      && refaddr( $memo->[1] ) == refaddr( $self->{limits} );
    my $writes =
      Selecto::Domain::Loaded::_raw_read_view( $self->{domain}->_writes_view );
    if ( ref( $self->{_v3_action_writes_override} ) eq 'HASH' ) {
        $writes =
          _merge_v3_action_writes( $writes, $self->{_v3_action_writes_override},
            $self->{domain} );
    }
    Selecto::Write::FieldValidators->admit_domain( { writes => $writes },
        limits => $self->{limits} );
    $self->_validate_adapter_write_domain($writes);
    $self->{_admitted_write_contract} = [ $self->{domain}, $self->{limits} ];
    return $self;
}

# A declaration-level capability refusal is pure and precedes trusted fills,
# including portable compilation in a fluent builder and nested graph domains.
sub _validate_adapter_write_domain {
    my ( $self, $writes ) = @_;
    return $self unless $self->{adapter}->can('_validate_write_domain');
    $writes //= $self->{domain}->_writes_view;
    my $ok = eval { $self->{adapter}->_validate_write_domain($writes); 1 };
    if ( !$ok ) {
        my $error = $@;
        die $error if blessed($error) && $error->isa('Selecto::Error');
        Selecto::Error->throw( 'invalid_write_capabilities',
            'write adapter domain validation failed' );
    }
    return $self;
}

sub _action_command_digest {
    my ( $self, $command ) = @_;
    my $metadata = $command->{metadata};
    my $state    = {
        (
            map { ( $_ => $command->{$_} ) }
              qw(operation relation assignments predicate scope_predicate
              query_enforcement expected_count foreign_key_guards)
        ),
        metadata => {
            map { exists( $metadata->{$_} ) ? ( $_ => $metadata->{$_} ) : () }
              qw(returning conflict_target upsert_update_fields)
        },
    };
    Selecto::OperationBudget->new(
        limits => $self->{limits},
        code   => 'invalid_write'
    )->check_tree(
        $state,
        label           => 'accepted action command',
        allowed_classes => [
            qw(Selecto::Expression Selecto::Write::Expression Selecto::QueryEnforcement)
        ]
    );

    # Serializing the live records with Storable can add an integer cache to
    # a delivered NV (notably 1.0), changing later legacy-rule admission.
    # This bounded identity inspects native records without rewriting them.
    my $digest =
      eval { Selecto::Write::PortableCommand::_receipt_digest($state) };
    if ( my $error = $@ ) {
        Selecto::Error->throw( 'invalid_write',
            'accepted action command identity is invalid' )
          if ref($error) eq 'Selecto::Error'
          && $error->code eq 'compiled_input_mismatch';
        die $error;
    }
    return $digest;
}

sub _accepted_command_work {
    my ( $self, $command, $domain ) = @_;
    return undef
      unless blessed($command) && $command->isa('Selecto::Write::Command');
    my $record = $ACTION_COMMAND_WORK{$command};
    return undef unless $record;
    $domain //= $self->{domain};
    Selecto::Error->throw( 'action_plan_mismatch',
        'action command differs from accepted planning evidence' )
      unless $record->{contract} eq
      $_JSON_CANONICAL->encode( $domain->contract )
      && $record->{digest} eq $self->_action_command_digest($command);
    return $record->{work};
}

sub _retain_command_work {
    my ( $self, $command, $work ) = @_;
    $ACTION_COMMAND_WORK{$command} = {
        contract => $_JSON_CANONICAL->encode( $self->{domain}->contract ),
        digest   => $self->_action_command_digest($command),
        work     => $work,
      }
      if defined $work;
    return $command;
}

# Run the same declaration admission used by engines and governed writes,
# without compiling a statement or asking the adapter to inspect storage.
sub admit_domain {
    my ( $class, %args ) = @_;
    my $engine = $class->new(%args);
    $engine->_admit_write_contract;
    return $engine;
}

sub new {
    my ( $class, %args ) = @_;
    Selecto::Error->throw( 'invalid_domain', 'engine requires a domain' )
      unless blessed( $args{domain} )
      && UNIVERSAL::isa( $args{domain}, 'Selecto::Domain' );
    Selecto::Error->throw( 'invalid_adapter',
        'engine requires a Selecto database adapter' )
      unless blessed( $args{adapter} )
      && $args{adapter}->isa('Selecto::Adapter');
    Selecto::Error->throw( 'invalid_domain_ref',
        'engine domain_ref must be a Selecto domain reference' )
      if defined( $args{domain_ref} )
      && !( blessed( $args{domain_ref} )
        && $args{domain_ref}->isa('Selecto::Domain::Ref') );
    Selecto::Error->throw( 'invalid_query', 'compile_cache must be 0 or 1' )
      if exists( $args{compile_cache} )
      && (!defined( $args{compile_cache} )
        || ref( $args{compile_cache} )
        || $args{compile_cache} !~ /\A[01]\z/ );
    Selecto::Error->throw( 'invalid_query',
        'compile_cache_size must be a positive integer' )
      if exists( $args{compile_cache_size} )
      && (!defined( $args{compile_cache_size} )
        || ref( $args{compile_cache_size} )
        || $args{compile_cache_size} !~ /\A[1-9][0-9]*\z/ );
    my $scope         = _trusted_scope( $args{scope}, $args{domain} );
    my $write_context = Selecto::Write::Context->resolve(
        {},
        {
            context => $args{write_context} // {},
            (
                defined( $scope->{tenant} )
                ? ( tenant_id => $scope->{tenant} )
                : ()
            )
        }
    );
    $scope->{tenant} = $write_context->{tenant_id}
      if defined $write_context->{tenant_id};

    if ( $args{domain}->all_tenants ) {
        Selecto::Error->throw(
            'invalid_tenant_context',
            'all-tenants domain does not accept a tenant scope',
            { all_tenants => 1 }
          )
          if defined( $scope->{tenant} )
          || defined( $write_context->{tenant_id} );
    }
    my $limits = $args{limits} // Selecto::Limits->new;
    Selecto::Error->throw( 'invalid_limits',
        'engine limits must be a Selecto::Limits object' )
      unless blessed($limits) && $limits->isa('Selecto::Limits');
    $args{adapter}->assert_contract;
    $args{domain}->validate_query_library($limits);

    # Contradictory reference declarations are refused at admission, before
    # any query or write. A malformed foreign-key section stays a write error.
    if ( my $references = eval { _domain_references( $args{domain} ) } ) {
        _assert_reference_agreement($references);
    }
    _assert_unique_parent_keys( $args{domain}, $scope );
    _assert_lookups_public( $args{domain} );
    my $mode = $args{mode} // 'permissive';
    Selecto::Error->throw( 'invalid_query_policy',
        'mode must be strict or permissive' )
      unless !defined( reftype($mode) )
      && ( $mode eq 'strict' || $mode eq 'permissive' );
    my $domain = $args{domain};
    if ( exists $args{capabilities} ) {
        Selecto::Error->throw( 'invalid_domain',
            'capabilities must be a list of non-empty names' )
          unless ref( $args{capabilities} ) eq 'ARRAY';
        my %seen;
        my @wanted;
        for my $name ( @{ $args{capabilities} } ) {
            Selecto::Error->throw( 'invalid_domain',
                'capabilities must be a list of non-empty names' )
              if !defined($name) || ref($name) || "$name" eq '';
            push @wanted, "$name" unless $seen{"$name"}++;
        }
        @wanted = sort @wanted;
        my @have =
          $domain->can('caller_capabilities')
          ? @{ $domain->caller_capabilities }
          : ();
        if ( join( "\0", @wanted ) ne join( "\0", @have ) ) {
            $domain = $domain->with_capabilities( \@wanted );
        }
    }
    my $capabilities =
      $domain->can('caller_capabilities') ? $domain->caller_capabilities : [];
    my $self = bless {
        query_mode => $mode,
        (
            map { exists( $args{$_} ) ? ( $_ => $args{$_} ) : () }
              qw(compile_cache compile_cache_size telemetry telemetry_domain telemetry_audit allow_all_tenants_public command_handler event_handler)
        ),
        domain       => $domain,
        adapter      => $args{adapter},
        domain_ref   => $args{domain_ref},
        scope        => $scope,
        capabilities => $capabilities,
        context      => ref( $args{context} ) eq 'HASH'
        ? { %{ $args{context} } }
        : {},
        write_context => $write_context,
        write_policy  => _write_policy( $args{write_policy} ),
        limits        => $limits,
    }, $class;
    Selecto::QueryBinding->configure_engine( $self, $args{member_builders} );
    return $seal_domain->($self);
}

# Trusted scope comes from the host that built the engine (for example from an
# authenticated request), never from a write command or an action intent.
sub _trusted_scope {
    my ( $scope, $domain ) = @_;
    return {} unless defined $scope;
    $scope =
      Selecto::Domain::QueryContract->copy_declaration( { scope => $scope } )
      ->{scope};
    Selecto::Error->throw( 'invalid_tenant_scope',
        'engine scope must be an object' )
      unless ref($scope) eq 'HASH';
    my %allowed = ( tenant => 1 );
    if ( blessed($domain) && $domain->can('v3_tables') ) {
        for my $t ( values %{ $domain->v3_tables } ) {
            next unless ref($t) eq 'HASH' && ref( $t->{scopes} ) eq 'HASH';
            $allowed{$_} = 1 for keys %{ $t->{scopes} };
        }
    }
    if ( blessed($domain) && $domain->can('scopes') ) {
        $allowed{$_} = 1 for keys %{ $domain->scopes };
    }
    my @unknown = sort grep { !$allowed{$_} } keys %$scope;
    Selecto::Error->throw(
        'invalid_tenant_scope',
        'engine scope contains unsupported keys',
        { keys => \@unknown }
    ) if @unknown;
    my %out;
    for my $k ( sort keys %$scope ) {
        Selecto::Tenant::Context::undefined_tenant( 'invalid_tenant_scope', $k )
          if exists( $scope->{$k} ) && !defined( $scope->{$k} );
        my $val = Selecto::Write::Scope->trusted_tenant( $scope->{$k} );
        $out{$k} = $val if defined $val;
    }
    return \%out;
}

# strict is the only write policy: a domain must declare writes.operations,
# and writes.fields for anything but deletes, before this engine writes it.
# The argument remains so callers may name strict explicitly; every other
# value, including the removed permissive policy, fails closed.
sub _write_policy {
    my ($policy) = @_;
    $policy //= 'strict';
    Selecto::Error->throw(
        'invalid_write_policy',
        'write_policy must be strict; the permissive write policy was removed',
    ) unless !ref($policy) && $policy eq 'strict';
    return $policy;
}

sub write_policy { return $_[0]->{write_policy}; }
sub limits       { return $_[0]->{limits}; }

sub scope        { return { %{ $_[0]->{scope} } }; }
sub capabilities { return [ @{ $_[0]->{capabilities} // [] } ]; }

sub with_capabilities {
    my ( $self, @args ) = @_;
    $self->assert_domain_identity;
    my $domain = $self->{domain}->with_capabilities(@args);
    my $copy   = bless {
        %$self,
        domain       => $domain,
        capabilities => $domain->caller_capabilities,
      },
      ref($self);
    delete $copy->{_read_domain};
    delete $copy->{_admitted_write_contract};
    return $seal_domain->(
        Selecto::QueryBinding->inherit_engine( $self, $copy, flat_input => 0 )
    );
}

sub write_context {
    my ($self) = @_;
    $self->assert_domain_identity;
    return Selecto::Domain::QueryContract->copy_declaration(
        { context => $self->{write_context} } )->{context};
}

sub with_write_context {
    my ( $self, $context ) = @_;
    $self->assert_domain_identity;
    my $next = Selecto::Write::Context->resolve(
        { opts    => { context => $self->{write_context} } },
        { context => $context } );
    my $read = $self->{tenant_context} // {};
    Selecto::Error->throw( 'tenant_context_mismatch',
        'trusted write context conflicts with attached read context' )
      if defined( $read->{tenant_id} )
      && defined( $next->{tenant_id} )
      && "$read->{tenant_id}" ne "$next->{tenant_id}";
    my $copy = bless {
        %$self,
        write_context => $next,
        scope         => { %{ $self->{scope} } }
      },
      ref($self);
    $copy->{scope}{tenant} = $next->{tenant_id} if defined $next->{tenant_id};
    delete $copy->{_read_domain};
    return $seal_domain->(
        Selecto::QueryBinding->inherit_engine( $self, $copy, flat_input => 1 )
    );
}

sub with_tenant {
    my ( $self, @args ) = @_;
    $self->assert_domain_identity;
    Selecto::Error->throw( 'invalid_tenant_context',
        'with_tenant requires one tenant identity' )
      unless @args == 1;
    my $value =
      Selecto::Domain::QueryContract->copy_declaration( { tenant => $args[0] } )
      ->{tenant};

    # Preserve the existing structured read-context API without promoting its
    # identity/prefix/filters into trusted write authority.
    return $self->with_read_context($value)
      if ref($value) eq 'HASH' || ref($value) eq 'ARRAY';
    Selecto::Error->throw( 'invalid_tenant_context',
        'trusted tenant must be a nonblank scalar' )
      unless defined($value) && !ref($value) && $value =~ /\S/;
    Selecto::Error->throw( 'invalid_tenant_context',
        'all-tenants domain does not accept a tenant scope' )
      if $self->{domain}->all_tenants;
    Selecto::Error->throw( 'tenant_not_declared',
        'with_tenant requires a domain-declared tenant field' )
      unless defined $self->{domain}->tenant_field;
    $self->_ensure_write_context;
    my $copy = $self->with_write_context( { tenant_id => $value } );
    $copy->_assert_engine_tenant_agrees;
    return $copy;
}

# Explicit legacy read context. Attaching it never grants write authority;
# applying row obligations remains a separate operation.
sub with_read_context {
    my ( $self, $given ) = @_;
    $self->assert_domain_identity;
    my $context = Selecto::Tenant::Context->normalize( $given,
        $self->{domain}->tenant_field );
    my $old_context = $self->{tenant_context} // {};
    for my $key (qw(tenant_id tenant_field prefix)) {
        my $old = $old_context->{$key};
        Selecto::Error->throw( 'tenant_context_mismatch',
            'read tenant context cannot replace an attached identity' )
          if defined($old)
          && ( !defined( $context->{$key} ) || "$old" ne "$context->{$key}" );
    }
    if ( defined( $context->{tenant_id} ) ) {
        $self->{domain}->resolve( $context->{tenant_field} );
        Selecto::Error->throw( 'tenant_context_mismatch',
            'read context conflicts with trusted engine scope' )
          if defined( $self->{scope}{tenant} )
          && "$self->{scope}{tenant}" ne "$context->{tenant_id}";
    }
    my $copy = bless { %$self, tenant_context => $context }, ref($self);
    delete $copy->{_read_domain};

    # Initial attachment may consume this engine's existing flat intent. The
    # target still enforces its required scope; attached-context rewrites do
    # not establish another input lineage.
    return $seal_domain->(
        Selecto::QueryBinding->inherit_engine(
            $self, $copy, flat_input => !keys(%$old_context)
        )
    );
}

sub tenant_context {
    my ($self) = @_;
    $self->assert_domain_identity;
    require Selecto::Domain::QueryContract;
    return Selecto::Domain::QueryContract->copy_declaration(
        $self->{tenant_context} // {} );
}

sub require_tenant_filter {
    my ( $self, $field, $value ) = @_;
    $self->assert_domain_identity;
    my $filter = Selecto::Tenant::Context->filter( $field, $value );
    $self->{domain}->resolve( $filter->[0] );
    my $filters = Selecto::Tenant::Context->unique_filters(
        [ @{ $self->{tenant_required_filters} // [] }, $filter ] );
    my $copy = bless { %$self, tenant_required_filters => $filters },
      ref($self);
    $copy->_assert_engine_tenant_agrees;
    delete $copy->{_read_domain};
    return $seal_domain->(
        Selecto::QueryBinding->inherit_engine( $self, $copy, flat_input => 1 )
    );
}

sub validate_tenant_scope {
    my ($self) = @_;
    $self->assert_domain_identity;
    require Selecto::QueryPolicy;
    my $filters = $self->required_filters;
    return Selecto::Tenant::Context->report(
        $self->{domain}->tenant_required,
        $self->{tenant_context} // {},
        $filters, $self->{domain}
    );
}

sub required_filters {
    my ($self) = @_;
    $self->assert_domain_identity;
    require Selecto::QueryPolicy;

    # Only the host's required predicate contributes here. Constructing and
    # admitting an empty optional query repeats unrelated query work on every
    # scope check; lower the same required expression directly instead.
    my $required = $self->{domain}->required_predicate;
    my $filters =
      defined($required) ? Selecto::QueryPolicy::_top_filters($required) : [];
    push @$filters, @{ $self->{tenant_required_filters} // [] };
    my $read_field = $self->{domain}->tenant_field;
    push @$filters, [ $read_field, $self->{scope}{tenant} ]
      if defined($read_field) && defined( $self->{scope}{tenant} );
    require Selecto::Domain::QueryContract;
    return Selecto::Domain::QueryContract->copy_declaration(
        { filters => $filters } )->{filters};
}

sub apply_tenant_scope {
    my ( $self, %options ) = @_;
    $self->assert_domain_identity;
    Selecto::Error->throw( 'invalid_tenant_context',
'scope application takes its attached context; overrides are unsupported'
    ) if keys %options;
    my $report = $self->validate_tenant_scope;
    Selecto::Error->throw(
        $report->{error}{code},
        'attached tenant context conflicts with required query filters',
        $report->{error}
      )
      if !$report->{valid} && $report->{error}{code} ne 'tenant_scope_missing';
    my $copy    = $self;
    my $context = $self->{tenant_context} // {};
    $copy = $copy->require_tenant_filter(@$_)
      for @{ $context->{required_filters} // [] };
    $copy = $copy->require_tenant_filter( $context->{tenant_field},
        $context->{tenant_id} )
      if defined $context->{tenant_id};
    return $copy;
}

sub merge_execution_options {
    my ( $self, %options ) = @_;
    $self->assert_domain_identity;
    Selecto::Error->throw( 'invalid_tenant_context',
        'read execution options only support prefix' )
      if grep { $_ ne 'prefix' } keys %options;
    my $attached = ( $self->{tenant_context} // {} )->{prefix};
    if ( exists $options{prefix} ) {
        require Selecto::Domain::QueryContract;
        my $copy = Selecto::Domain::QueryContract->copy_declaration(
            { prefix => $options{prefix} } );
        $options{prefix} = Selecto::Identifier::checked( $copy->{prefix} );
    }
    Selecto::Error->throw( 'tenant_prefix_mismatch',
        'execution prefix conflicts with attached tenant context' )
      if defined($attached)
      && exists( $options{prefix} )
      && $options{prefix} ne $attached;
    $options{prefix} = $attached if defined $attached;
    return \%options;
}

sub _check_read_execution_options {
    my ( $self, $options ) = @_;
    $self->assert_domain_identity;
    return unless exists $options->{prefix};
    $self->merge_execution_options( prefix => $options->{prefix} );
    Selecto::Error->throw( 'invalid_tenant_context',
        'execution prefix requires an attached read context' )
      unless defined( ( $self->{tenant_context} // {} )->{prefix} );
}

sub _ensure_write_context {
    my ($self) = @_;
    $self->assert_domain_identity;
    Selecto::Error->throw( 'unsupported_feature',
        'read tenant context does not authorize writes' )
      if keys %{ $self->{tenant_context} // {} }
      || @{ $self->{tenant_required_filters} // [] };
}

sub _ensure_read_scope {
    my ($self) = @_;
    return if $self->{_read_scope_checked};
    $self->_assert_engine_tenant_agrees;
    my $report = $self->validate_tenant_scope;
    Selecto::Error->throw(
        $report->{error}{code},
        'required read tenant scope is missing or inconsistent',
        $report->{error}
    ) unless $report->{valid};

    # A v3 row declaration always requires a tenant, including trusted
    # host reads. In an explicit format 1 publication required tenant scope
    # is checked by validate_tenant_scope above. Public requests must also
    # pass assert_tenant_boundary regardless of the publication format.
    my $domain = $self->{domain};
    return if $self->_optional_publication_scope;
    my $field  = $domain->tenant_field;
    _refuse_missing_tenant($field)
      if defined($field)
      && !$domain->all_tenants
      && !$self->_host_names_scope( 'tenant', $field );
    return;
}

# every read of a tenant_field domain under a trusted engine
# tenant is bound to it, intersected with the required predicate and any
# required tenant filter. One whose tenant condition excludes the engine
# tenant is refused with tenant_mismatch before any read path runs, rather
# than reported as an ambiguous scope or read as an empty result.
sub _assert_engine_tenant_agrees {
    my ($self) = @_;
    my $tenant = $self->{scope}{tenant};
    my $field  = $self->{domain}->tenant_field;
    return unless defined($tenant) && defined($field);
    my $domain = $self->{domain};
    Selecto::Error->throw(
        'tenant_mismatch',
        'required predicate excludes the engine tenant',
        { tenant_field => "$field" }
      )
      if _excludes_tenant( $domain->required_predicate, $field, $tenant,
        $domain )
      || grep {
        $_->[0] eq "$field"
          && _excludes_tenant( Selecto::Expression->eq(@$_),
            $field, $tenant, $domain )
      } @{ $self->{tenant_required_filters} // [] };
    return;
}

sub _has_read_tenant_policy {
    my ($self) = @_;
    $self->assert_domain_identity;
    return
         $self->{domain}->tenant_required
      || keys( %{ $self->{tenant_context} // {} } )
      || @{ $self->{tenant_required_filters} // [] };
}

# The configured digest, computed on first use and kept.
sub _read_policy_identity {
    my ($self) = @_;
    $self->assert_domain_identity;
    return $CONFIGURED_DOMAIN{$self}{domain} //=
      Selecto::ConfiguredDomain->digest( $self->{domain},
        $self->_read_authority );
}

# Trusted hosts may tighten a request's budget without reconfiguring its
# domain. Preserve the already checked private evidence on the new engine.
sub with_limits {
    my ( $self, $limits ) = @_;
    $self->assert_domain_identity;
    my $copy = bless { %$self, limits => $self->{limits}->intersect($limits) },
      ref($self);
    $CONFIGURED_DOMAIN{$copy} = { %{ $CONFIGURED_DOMAIN{$self} } };
    return Selecto::QueryBinding->inherit_engine( $self, $copy,
        flat_input => 1 );
}

# A copy of this engine bound to trusted scope. An engine that already holds a
# tenant cannot be re-scoped to a different one.
sub with_scope {
    my ( $self, %scope ) = @_;
    $self->assert_domain_identity;
    my $next         = _trusted_scope( \%scope, $self->{domain} );
    my $read_context = $self->{tenant_context} // {};
    Selecto::Error->throw( 'tenant_context_mismatch',
        'trusted engine scope conflicts with attached read context' )
      if defined( $read_context->{tenant_id} )
      && defined( $next->{tenant} )
      && "$read_context->{tenant_id}" ne "$next->{tenant}";
    for my $k ( sort keys %$next ) {
        my $current = $self->{scope}{$k};
        Selecto::Error->throw( 'tenant_mismatch',
            'engine is already scoped to a different tenant' )
          if defined($current)
          && defined( $next->{$k} )
          && "$current" ne "$next->{$k}";
    }
    my $copy = bless {%$self}, ref($self);
    $copy->{scope}         = { %{ $self->{scope} }, %$next };
    $copy->{write_context} = Selecto::Write::Context->resolve(
        {},
        {
            context => $self->{write_context},
            (
                defined( $copy->{scope}{tenant} )
                ? ( tenant_id => $copy->{scope}{tenant} )
                : ()
            )
        }
    );
    delete $copy->{_read_domain};
    return $seal_domain->(
        Selecto::QueryBinding->inherit_engine( $self, $copy, flat_input => 1 )
    );
}

# A copy of this engine whose domain omits the prerequisite columns of the
# named actions; see Selecto::Domain::without_action_prerequisites.
sub without_action_prerequisites {
    my ( $self, @action_ids ) = @_;
    $self->assert_domain_identity;
    my $domain = $self->{domain}->without_action_prerequisites(@action_ids);
    return $self if $domain == $self->{domain};
    Selecto::QueryBinding->mark_origin( $self, $domain );
    my $copy = bless {%$self}, ref($self);
    $copy->{domain} = $domain;
    delete $copy->{_read_domain};
    return $seal_domain->(
        Selecto::QueryBinding->inherit_engine( $self, $copy ) );
}

sub from_registry {
    my ( $class, %args ) = @_;
    my $subject  = $args{domain};
    my $registry = $args{registry};
    Selecto::Error->throw( 'invalid_adapter',
        'engine requires a Selecto database adapter' )
      unless blessed( $args{adapter} )
      && $args{adapter}->isa('Selecto::Adapter');
    if ( blessed($subject) && $subject->isa('Selecto::Domain::Ref') ) {
        $registry //= $subject->registry;
    }
    Selecto::Error->throw( 'invalid_domain_registry',
        'registered engine requires a domain registry' )
      unless blessed($registry) && $registry->isa('Selecto::Domain::Registry');
    my ( $domain, $ref ) =
      blessed($subject)
      && $subject->isa('Selecto::Domain::Ref')
      ? $registry->resolve_ref( $subject, $args{context} )
      : $registry->resolve( $subject, $args{context} );
    return $class->new(
        domain     => $domain,
        domain_ref => $ref,
        adapter    => $args{adapter},
        ( defined( $args{scope} ) ? ( scope => $args{scope} ) : () ),
        (
            defined( $args{write_context} )
            ? ( write_context => $args{write_context} )
            : ()
        ),
        (
            defined( $args{write_policy} )
            ? ( write_policy => $args{write_policy} )
            : ()
        ),
        ( defined( $args{limits} ) ? ( limits => $args{limits} ) : () ),
        ( defined( $args{mode} )   ? ( mode   => $args{mode} )   : () ),
        (
            defined( $args{member_builders} )
            ? ( member_builders => $args{member_builders} )
            : ()
        ),
    );
}

sub domain     { $_[0]->assert_domain_identity; return $_[0]->{domain}; }
sub adapter    { return $_[0]->{adapter}; }
sub domain_ref { return $_[0]->{domain_ref}; }
sub query_mode { $_[0]->assert_domain_identity; return $_[0]->{query_mode}; }

sub query {
    $_[0]->assert_domain_identity;
    return Selecto::QueryBinding->bind( $_[0], Selecto::Query->new );
}

sub write {
    my ( $self, @args ) = @_;
    $self->assert_domain_identity;
    Selecto::Error->throw( 'invalid_write_builder',
        'write takes no arguments; select an operation on its builder' )
      if @args;
    require Selecto::Write::Builder;
    return Selecto::Write::Builder->new($self);
}

sub action {
    my ( $self, @args ) = @_;
    return $self->write->action(@args);
}

sub transaction {
    my $self = shift;
    return $self->_attempt_operation( '_transaction_operation', @_ );
}

sub _transaction_operation {
    my ( $self, @args ) = @_;
    require Selecto::Write::Session;
    return Selecto::Write::Session->run( $self, @args );
}

sub validate_query {
    my ( $self, $query ) = @_;
    my $t = $self->{telemetry} // Selecto::Telemetry->current_telemetry;
    return $self->_validate_query_unobserved($query) unless $t && $t->enabled;
    return $t->operation(
        { operation_kind => 'validate' },
        sub {
            my ($op) = @_;
            $op->domain( $self->{telemetry_domain} // $self->{domain}{name},
                $self->{domain}->fingerprint );
            my $result = $self->_validate_query_unobserved($query);
            require Selecto::Telemetry::Projection;
            $op->shape(
                Selecto::Telemetry::Projection->query(
                    $self->{domain}, $query
                )->{shape}
            );
            return $result;
        }
    );
}

sub _validate_query_unobserved {
    my ( $self, $query ) = @_;
    $self->assert_domain_identity;
    $self->_ensure_read_scope;
    $query =
      Selecto::PathAliases->request( $self->{domain}, $query, $self->{limits} );
    Selecto::OperationBudget->new(
        limits => $self->{limits},
        code   => 'invalid_query'
    )->check_tree(
        $query,
        label           => 'query',
        allowed_classes => [
            qw(Selecto::Query Selecto::Expression Selecto::Domain Selecto::Domain::Association),
            (
                $self->{domain}->isa('Selecto::Domain::Publication')
                ? qw(Selecto::Domain::Publication Selecto::Domain::Publication::Association)
                : ()
            )
        ],
        allowed_base_classes => ['Selecto::Query']
    );
    Selecto::QueryBinding->validate( $self, $query );
    return 1;
}

sub query_filters {
    my ( $self, $query ) = @_;
    $query =
      Selecto::PathAliases->request( $self->{domain}, $query, $self->{limits} );
    require Selecto::QueryPolicy;
    return Selecto::QueryPolicy->filters( $self->read_domain, $query,
        $self->{limits} );
}

# All database entry points share transaction failure ownership. Pure metadata
# getters/builders keep their existing surface and do not acquire a connection.
sub _attempt_operation {
    return Selecto::DieScope::selecto(
        \&_attempt_operation,
        [
                 ref( $_[0] )
              && $_[0]{adapter}
              && exists( $_[0]{adapter}{dbh} ) ? $_[0]{adapter}{dbh} : ()
        ],
        @_
    ) if $SIG{__DIE__};
    my ( $self, $method, @args ) = @_;
    return $self->_attempt_operation_unscoped( $method, @args )
      unless $method =~
/\A_(?:all|stream|projection_sum|execute_write|execute_batch|execute_graph|execute_action|preview_write|preview_action|transaction)_operation\z/;
    my $offset  = $method eq '_projection_sum_operation' ? 2 : 1;
    my $context = $self->adapter->{_selecto_db_context};
    for ( my $i = $offset ; $i + 1 < @args ; $i += 2 ) {
        Selecto::Error->throw( 'invalid_query',
            'execution option names must be defined' )
          unless defined( $args[$i] );
        next if ref( $args[$i] ) || $args[$i] ne 'db_context';
        $context = $args[ $i + 1 ];
        splice @args, $i, 2;
        $i -= 2;
    }
    require Selecto::DBContext;
    $context = Selecto::DBContext->validate( $self->adapter, $context );
    Selecto::DBContext->bind_tenant( $self->adapter, $context,
        $self->{scope}{tenant}
          // ( $self->{tenant_context} // {} )->{tenant_id} );
    local $self->adapter->{_selecto_db_context} = $context;
    local $self->adapter->{_selecto_db_tenant}  = $self->{scope}{tenant}
      // ( $self->{tenant_context} // {} )->{tenant_id};
    return $self->_attempt_operation_unscoped( $method, @args );
}

sub _attempt_operation_unscoped {
    my ( $self, $method, @args ) = @_;
    require Selecto::Write::Session;
    local $Selecto::ReadScope::READ =
      Selecto::ReadScope::frame( $self->adapter );
    if ( $self->{telemetry} || $Selecto::Telemetry::SCOPE ) {
        require Selecto::Telemetry::Engine;
        return Selecto::Telemetry::Engine->attempt(
            $self, $method,
            \@args,
            sub {
                Selecto::Write::Session->attempt(
                    $self,
                    sub {
                        $self->adapter->_assert_connection_usable;
                        $self->$method(@args);
                    }
                );
            }
        );
    }
    return Selecto::Write::Session->attempt(
        $self,
        sub {
            $self->adapter->_assert_connection_usable;
            $self->$method(@args);
        }
    );
}

sub _telemetry_dispatch {
    my ( $self, $operation, $work ) = @_;
    return $work->()
      unless $self->{telemetry} || Selecto::Telemetry->current_telemetry;
    require Selecto::Telemetry::Engine;
    return Selecto::Telemetry::Engine->dispatch( $self, $operation, $work );
}

sub _telemetry_transform {
    my ( $self, $work ) = @_;
    return $work->()
      unless $self->{telemetry} || Selecto::Telemetry->current_telemetry;
    require Selecto::Telemetry::Engine;
    return Selecto::Telemetry::Engine->transform($work);
}

sub compile {
    my $self = shift;
    return $self->_attempt_operation( '_compile_operation', @_ );
}

sub _compile_operation {
    my ( $self, $query, %options ) = @_;
    Selecto::Error->throw( 'invalid_query', 'invalid compilation options' )
      if grep { $_ ne 'driver_values' } keys %options;
    Selecto::Error->throw( 'invalid_query', 'driver_values must be a boolean' )
      if exists( $options{driver_values} )
      && (!defined( $options{driver_values} )
        || ref( $options{driver_values} )
        || "$options{driver_values}" !~ /\A[01]\z/ );
    local $self->adapter->{_selecto_driver_values} =
      exists( $options{driver_values} )
      ? $options{driver_values}
      : $self->adapter->{_selecto_driver_values};
    $self->assert_domain_identity;
    $self->_ensure_read_scope;
    $query =
      Selecto::PathAliases->request( $self->{domain}, $query, $self->{limits} );

    # read_domain below is part of this same synchronous compile. Keep scope
    # validation per call, without repeating it when obtaining that domain.
    local $self->{_read_scope_checked} = 1;
    my $host_calls = $Selecto::DieScope::HOST_CALLS;
    my $bytes      = Selecto::OperationBudget->new(
        limits => $self->{limits},
        code   => 'invalid_query'
    )->check_tree(
        $query,
        label           => 'query',
        allowed_classes => [
            qw(Selecto::Query Selecto::Expression Selecto::Domain Selecto::Domain::Association),
            (
                $self->{domain}->isa('Selecto::Domain::Publication')
                ? qw(Selecto::Domain::Publication Selecto::Domain::Publication::Association)
                : ()
            )
        ],
        allowed_base_classes => ['Selecto::Query']
    );
    Selecto::QueryBinding->validate( $self, $query );
    if ( ( $self->{telemetry} || $Selecto::Telemetry::SCOPE )
        && !$self->{_telemetry_compiling} )
    {
        require Selecto::Telemetry::Engine;
        return Selecto::Telemetry::Engine->compile(
            $self, $query,
            sub {
                local $self->{_telemetry_compiling} = 1;
                $self->_compile_admitted_query( $query, $bytes, $host_calls );
            }
        ) if Selecto::Telemetry->current_span;
    }
    return $self->_compile_admitted_query( $query, $bytes, $host_calls );
}

# Called only after the live scope, tree budget and query binding admission
# above. Telemetry wraps this body without re-entering and repeating admission.
sub _compile_admitted_query {
    my ( $self, $query, $bytes, $host_calls ) = @_;
    if ( ( $query->row_lock // '' ) eq 'update' ) {
        require Selecto::Write::Session;
        Selecto::Write::Session->require_live($self);
    }
    if ( defined( ( $self->{tenant_context} // {} )->{prefix} ) ) {
        Selecto::Error->throw( 'unsupported_feature',
            'prefix read contexts do not support retargeted queries' )
          if $query->retarget_spec;
    }
    local $self->{adapter}{_selecto_compile_cache} = $self->{compile_cache};
    local $self->{adapter}{_selecto_compile_cache_size} =
      $self->{compile_cache_size};
    local $self->{adapter}{_selecto_caller_capabilities} =
      $self->{capabilities};
    local $self->{adapter}{_selecto_compile_engine} = $self;
    local $self->{adapter}{_selecto_compile_limits} = $self->{limits};
    local $self->{adapter}{_selecto_scopes}         = $self->{scope};
    local $self->{adapter}{_selecto_context}        = {
        %{ $self->{write_context} // {} },
        %{ $self->{context}       // {} },
        ( map { $_ => $self->{scope}{$_} } keys %{ $self->{scope} // {} } ),
    };

    # This query was just admitted under these limits, and its parameters are
    # admitted below under them too, so the SQL adapter skips repeating the
    # identical checks for this exact query (nested queries are still checked).
    local $self->{adapter}{_selecto_admitted_query} = $query;
    local $self->{adapter}{_selecto_admitted_size}  = [ $bytes, $host_calls ];

# Selecto::SQL checks what a read without a tenant reaches while it compiles. Of the
# plan of another adapter nothing is known, so what the domain can reach
# counts.
    if ( $self->_unbounded_read && !$self->{adapter}->isa('Selecto::SQL') ) {
        my $tables = Selecto::TenantLimits->tenant_tables( $self->{domain} );
        my ($table) = sort keys %$tables;
        _refuse_missing_tenant( $tables->{$table} ) if defined $table;
    }
    local $self->{adapter}{_selecto_params_admitted} = undef;
    my $statement = $self->{adapter}->compile( $self->read_domain, $query );
    $statement->{_selecto_public_read} = 1 if $self->{_public_caller};
    my $already_admitted = $self->{adapter}{_selecto_params_admitted};
    $self->{adapter}->admit_parameters(
        Selecto::OperationBudget->new(
            limits => $self->{limits},
            code   => 'invalid_query'
        ),
        $statement->params,
        label => 'statement parameter'
      )
      unless defined($already_admitted)
      && refaddr($already_admitted) == refaddr($statement);
    $self->assert_domain_identity;
    return $statement;
}

sub execute { my $self = shift; return $self->all(@_); }

sub all {
    my $self = shift;
    return $self->_attempt_operation( '_all_operation', @_ );
}

# Validate before opening a read frame; sample only inside the frame that
# will execute the admitted statement. A validation clock never reaches SQL.
sub _with_read_compilation {
    my ( $self, $query, $work ) = @_;
    my $statement;
    {
        local $self->adapter->{_selecto_read_clock} = {
            timezone => $query->timezone // $self->adapter->default_timezone
              // 'UTC',
            today => '2000-01-01'
        };
        $statement = $self->compile($query);
    }
    return $self->adapter->_guarded_read( $statement, $work );
}

sub _all_operation {
    my ( $self, $query, %options ) = @_;
    $query =
      Selecto::PathAliases->request( $self->{domain}, $query, $self->{limits} );
    return $self->_with_read_compilation( $query,
        sub { $self->_all_operation( $query, %options ) } )
      if $self->adapter->can('_read_clock_scope_needed')
      && $self->adapter->_read_clock_scope_needed($query);

    local $self->adapter->{_selecto_read_clock} =
      $self->adapter->{_selecto_read_clock} // {};
    $self->_check_read_execution_options( \%options );
    my %decode = ( collection_json => delete $options{collection_json} );
    require Selecto::RowRevision;
    my $revision;
    ( $query, $revision ) = Selecto::RowRevision->prepare_read( $self, $query );
    my $statement = $self->compile($query);
    $self->assert_domain_identity;

    unless ( $options{export_scalars} ) {
        my %canonical = $self->_canonical_option(%options);
        return Selecto::RowRevision->finish_read(
            $self->_decode_collections(
                $statement,
                $self->{adapter}->execute_query( $statement, %canonical ),
                %decode, %canonical
            ),
            $revision
        ) unless $self->{telemetry} || $Selecto::Telemetry::SCOPE;
        my $result = $self->_telemetry_dispatch(
            'SELECT',
            sub {
                $self->{adapter}->execute_query( $statement, %canonical );
            }
        );
        return $self->_telemetry_transform(
            sub {
                Selecto::RowRevision->finish_read(
                    $self->_decode_collections(
                        $statement, $result, %decode, %canonical
                    ),
                    $revision
                );
            }
        );
    }

    # Export scalars are opt-in: only adapters that provide them may be asked.
    Selecto::Error->throw( 'unsupported_feature',
        'configured adapter does not provide export scalars' )
      unless $self->{adapter}->supports('export_scalars');
    my $result = $self->_telemetry_dispatch(
        'SELECT',
        sub {
            $self->{adapter}->execute_query( $statement, export_scalars => 1 );
        }
    );
    return $self->_telemetry_transform(
        sub {
            Selecto::RowRevision->finish_read(
                $self->_decode_collections(
                    $statement, $result, %decode, export_scalars => 1
                ),
                $revision
            );
        }
    );
}

# Related collection cells become array references of hash references (see
# Selecto::CollectionValues), decoded in place, unless the caller asked for
# the database's JSON text (collection_json => 1).
sub _decode_collections {
    my ( $self, $statement, $result, %options ) = @_;
    return $result
      if delete $options{collection_json}
      || ref( $statement->{_selecto_collections} ) ne 'ARRAY'
      || ref($result) ne 'HASH'
      || ref( $result->{rows} ) ne 'ARRAY';
    require Selecto::CollectionValues;
    Selecto::CollectionValues->decode_rows( $statement, $result->{rows},
        Selecto::CollectionValues->mode( $self->{adapter}, %options ) );
    return $result;
}

# The domain reads compile against. An engine holding a trusted tenant scopes
# every read of a domain with a tenant column to that tenant, as it already scopes
# writes, so a read path that forgets with_required_predicate cannot see other
# tenants' rows. Query members inherit the added condition through the
# required predicate. A required predicate whose tenant condition excludes the
# trusted tenant is a host error rather than an empty result. On a two-column
# root (writes.scope.tenant on another column) reads bind tenant_field only; relations tenanted on the write-scope column pair with the
# root by name and are never bound to the engine value.
sub read_domain {
    return Selecto::DieScope::selecto(
        \&read_domain,
        [
                 ref( $_[0] )
              && $_[0]{adapter}
              && exists( $_[0]{adapter}{dbh} ) ? $_[0]{adapter}{dbh} : ()
        ],
        @_
    ) if $SIG{__DIE__};
    my ($self) = @_;
    $self->assert_domain_identity;
    $self->_ensure_read_scope;
    return $self->{_read_domain} if exists $self->{_read_domain};
    my $read = do {
        my $domain = $self->{domain};
        my $tenant = $self->{scope}{tenant};
        my $field  = $self->{domain}->tenant_field;
        if ( defined($tenant) && defined($field) ) {
            my $required = $domain->required_predicate;
            Selecto::Error->throw(
                'tenant_mismatch',
                'required predicate excludes the engine tenant',
                { tenant_field => "$field" },
            ) if _excludes_tenant( $required, $field, $tenant, $domain );
            my $trusted = Selecto::Expression->eq( $field, $tenant );
            $trusted->{_source_scope} = 1 if $domain->{_preserves_targets};
            $domain = $domain->with_required_predicate(
                defined($required)
                ? Selecto::Expression->all( $required, $trusted )
                : $trusted
            );
        }

        # A report over all tenants still needs each non-tenant scope.
        {
            my $dscopes = $domain->scopes;
            for my $sname ( sort keys %$dscopes ) {
                next if $sname eq 'tenant';
                my $scol = $dscopes->{$sname};
                my $sval = $self->{scope}{$sname};
                if ( !defined $sval ) {
                    next if $self->_host_names_scope( $sname, $scol );
                    Selecto::Error->throw(
                        'missing_tenant_scope',
                        "required scope $sname is missing",
                        { scope => $sname, column => $scol }
                    );
                }
                my $required = $domain->required_predicate;
                my $trusted  = Selecto::Expression->eq( $scol, $sval );
                $trusted->{_source_scope} = 1 if $domain->{_preserves_targets};
                $domain = $domain->with_required_predicate(
                    defined($required)
                    ? Selecto::Expression->all( $required, $trusted )
                    : $trusted
                );
            }
        }
        if ( defined( my $condition = $self->{_host_condition} ) ) {
            my $required = $domain->required_predicate;
            $domain = $domain->with_required_predicate(
                defined($required)
                ? Selecto::Expression->all( $required, $condition )
                : $condition
            );
        }
        if ( @{ $self->{tenant_required_filters} // [] } ) {
            my @required = map { Selecto::Expression->eq(@$_) }
              @{ $self->{tenant_required_filters} };
            unshift @required, $domain->required_predicate
              if defined $domain->required_predicate;
            my $predicate = Selecto::Expression->all(@required);
            $predicate->{_query_filter_list} = 1;
            $domain = $domain->with_required_predicate($predicate);

            # The host limited this read to a tenant. On a domain that declares
            # no tenant field nothing says which condition names it, so every
            # tenant-scoped relation the read reaches is refused.
            $domain = $domain->_derive_metadata(
                _tenant_carry => [ Selecto::TenantLimits->undeclared($domain) ]
            ) unless defined $domain->tenant_field;
        }
        my $prefix = ( $self->{tenant_context} // {} )->{prefix};
        if ( defined $prefix ) {
            $domain = $domain->_derive_metadata( _read_prefix => $prefix );
        }
        $domain;
    };
    Selecto::QueryBinding->mark_origin( $self, $read )
      if refaddr($read) != refaddr( $self->{domain} );
    $self->{_read_domain} = $read;
    return $read;
}

# The tenant boundary public surfaces (the API write and query handlers,
# canned pages, co-domain lookups) require on a domain with a tenant column. Either the
# engine holds a trusted tenant (which every write binds on tenant_field), or the trusted host scope has a positive tenant conjunct: the required predicate ANDed with any host
# predicate the surface accepts. Any other host predicate, such as a status
# filter, is not a boundary. Engine::all itself stays available for trusted
# host reads that deliberately span tenants.
sub assert_tenant_boundary {
    my ( $self, %args ) = @_;
    my $bounded = $self->_assert_tenant_boundary(%args);
    return $args{access} eq 'read' ? $bounded->_for_public_caller : $bounded;
}

sub _assert_tenant_boundary {
    my ( $self, %args ) = @_;
    $self->assert_domain_identity;
    my $access = $args{access} // '';
    Selecto::Error->throw( 'invalid_tenant_scope',
        'tenant boundary access must be read or write' )
      unless $access eq 'read' || $access eq 'write';
    Selecto::Error->throw(
        'missing_tenant_scope',
        'all-tenants domain requires explicit host opt-in for public access',
        { all_tenants => 1 }
    ) if $self->{domain}->all_tenants && !$self->{allow_all_tenants_public};
    my $field = $self->{domain}->tenant_field;

    # A root that all tenants share asks nothing by itself. What the read joins
    # or nests may have a tenant: only its plan tells (_unbounded_read).
    return $access eq 'write' || defined( $self->{scope}{tenant} )
      ? $self
      : $self->_for_public_reads
      unless defined $field;
    my $column = $self->_write_tenant_column;
    if (   $access eq 'write'
        && defined( $self->{scope}{tenant} )
        && defined($column) )
    {
        # an engine tenant bounds every write; a host boundary
        # that excludes it is a host error, refused before any write.
        Selecto::Error->throw(
            'tenant_mismatch',
            'required predicate excludes the engine tenant',
            { tenant_field => "$column" }
          )
          if grep { _excludes_tenant( $_, $column, $self->{scope}{tenant} ) }
          grep    { defined } $self->_host_required_predicate,
          $args{host_predicate};
    }
    return $self
      if $access eq 'write'
      ? $self->_scopes_tenant_field($field)
      : defined( $self->{scope}{tenant} );

    # The trusted filters of the engine limit its reads and no write.
    return $self
      if $access eq 'read' && $self->_host_names_scope( 'tenant', $field )
      || grep { _has_tenant_conjunct( $_, $field ) }
      _predicates_of_host( $self->{domain} );
    my $given = $args{host_predicate};
    _refuse_missing_tenant($field)
      unless defined($given) && _has_tenant_conjunct( $given, $field );
    return $access eq 'read' ? $self->_limited_by_host($given) : $self;
}

# A copy whose reads all have this condition, with which the host names the tenant.
sub _limited_by_host {
    my ( $self, $condition ) = @_;
    my $copy = bless { %$self, _host_condition => $condition }, ref($self);
    delete $copy->{_read_domain};
    $CONFIGURED_DOMAIN{$copy} = { %{ $CONFIGURED_DOMAIN{$self} } };
    return Selecto::QueryBinding->inherit_engine( $self, $copy,
        flat_input => 1 );
}

# A copy whose reads answer a public route: without a trusted tenant it refuses
# a statement that reaches a relation with a tenant field.
sub _for_public_reads {
    my ($self) = @_;
    return $self if $self->{_public_reads};
    my $copy = bless { %$self, _public_reads => 1 }, ref($self);
    $CONFIGURED_DOMAIN{$copy} = { %{ $CONFIGURED_DOMAIN{$self} } };
    return Selecto::QueryBinding->inherit_engine( $self, $copy,
        flat_input => 1 );
}

# A copy whose reads end at the adapter's time limit for a public caller, where it has
# one.
sub _for_public_caller {
    my ($self) = @_;
    return $self
      if $self->{_public_caller}
      || !$self->{adapter}->can('public_read_timeout_ms')
      || !$self->{adapter}->public_read_timeout_ms;
    my $copy = bless { %$self, _public_caller => 1 }, ref($self);
    $CONFIGURED_DOMAIN{$copy} = { %{ $CONFIGURED_DOMAIN{$self} } };
    return Selecto::QueryBinding->inherit_engine( $self, $copy,
        flat_input => 1 );
}

sub _optional_publication_scope {
    my ( $self, $domain ) = @_;
    $domain //= $self->{domain};
    return $domain->isa('Selecto::Domain::Publication')
      && $domain->schema_version == 1
      && defined($domain->tenant_field)
      && !$domain->tenant_required
      && !$domain->required_predicate
      && !$self->{_public_reads}
      && !$self->{_public_caller};
}

# Whether a table with a tenant that this engine's reads reach may be anybody's. Only a
# domain that says itself that it is a report over all tenants may show them: this one, or
# the one of the nested query that is asked about. A host that named the tenants of the
# root bounds what the read reaches from there, also after a retarget.
sub _unbounded_read {
    my ( $self, $domain ) = @_;
    return 0 if defined $self->{scope}{tenant};
    return 1 if $self->{_public_reads};
    # Both the host and the domain being read must allow this. A nested
    # query cannot inherit optional tenant scope from a v1 root.
    return 0
      if $self->_optional_publication_scope
      && $self->_optional_publication_scope($domain);
    return 0 if ( $domain // $self->{domain} )->all_tenants;
    my $field = $self->{domain}->tenant_field;
    return
      defined($field) && $self->_host_names_scope( 'tenant', $field ) ? 0 : 1;
}

# Whether the host said which value a scope column of this domain has, or which values:
# in the engine's scope, with require_tenant_filter, in a required predicate that it gave
# the domain or in the condition that it gave with a read. "Not empty" and "not tenant 8"
# name nobody, and what the document itself requires comes from its author, who knows no
# caller.
sub _host_names_scope {
    my ( $self, $name, $field ) = @_;
    return 1 if defined $self->{scope}{$name};
    return 1
      if grep { _has_tenant_conjunct( $_, $field ) }
      map     { Selecto::Expression->eq(@$_) }
      @{ $self->{tenant_required_filters} // [] };
    return 1
      if grep { _has_tenant_conjunct( $_, $field ) }
      grep    { defined } $self->{_host_condition},
      _predicates_of_host( $self->{domain} );
    return 0;
}

# The conditions of the required predicate that the document does not have. A host that
# adds one to those of the document hands these over with it.
sub _predicates_of_host {
    my ($domain) = @_;
    return () unless $domain->{_host_required_predicate};
    require Selecto::CanonicalJSON;
    my $text = sub {
        Selecto::CanonicalJSON->encode(
            Selecto::Domain::_expression_value( $_[0] ) );
    };
    my %authored;
    $authored{ $text->($_) }++
      for map { _conjuncts( $_->{expression} ) }
      @{ $domain->{v3_required_filters} // [] };
    return grep {
        ( $authored{ $text->($_) } // 0 ) < 1 || !$authored{ $text->($_) }--
    } _conjuncts( $domain->required_predicate );
}

sub _refuse_missing_tenant {
    my ($field) = @_;
    return Selecto::Error->throw(
        'missing_tenant_scope',
        'trusted tenant scope is required',
        { tenant_field => "$field" }
    );
}

# True when a top-level positive tenant conjunct (eq or in over literals) on
# the field cannot match the trusted tenant. Values compare as text, or as the
# column's declared type in $domain compares them.
sub _excludes_tenant {
    my ( $expression, $field, $tenant, $domain ) = @_;
    return 0
      unless blessed($expression) && $expression->isa('Selecto::Expression');
    my $kind = $expression->kind;
    if ( $kind eq 'and' ) {
        for my $conjunct ( @{ $expression->arguments->[0] // [] } ) {
            return 1 if _excludes_tenant( $conjunct, $field, $tenant, $domain );
        }
        return 0;
    }
    return 0
      unless ( $kind eq 'eq' || $kind eq 'in' )
      && _is_tenant_comparison( $expression, $field );
    my $value   = $expression->arguments->[1];
    my @allowed = $kind eq 'eq' ? ( $value->arguments->[0] ) : @$value;
    return !grep {
        $domain
          ? Selecto::TenantLimits->same_tenant( $domain, $field, $_, $tenant )
          : "$_" eq "$tenant"
    } @allowed;
}

sub projection_sum {
    my $self = shift;
    return $self->_attempt_operation( '_projection_sum_operation', @_ );
}

sub _projection_sum_operation {
    my ( $self, $query, $column, %options ) = @_;
    $query =
      Selecto::PathAliases->request( $self->{domain}, $query, $self->{limits} );
    return $self->_with_read_compilation( $query,
        sub { $self->_projection_sum_operation( $query, $column, %options ) } )
      if $self->adapter->can('_read_clock_scope_needed')
      && $self->adapter->_read_clock_scope_needed($query);

    local $self->adapter->{_selecto_read_clock} =
      $self->adapter->{_selecto_read_clock} // {};
    Selecto::Error->throw( 'unsupported_feature',
        'configured adapter does not support projection sums' )
      unless $self->{adapter}->supports('projection_sum')
      && $self->{adapter}->can('projection_sum_statement');
    my $statement = $self->{adapter}
      ->projection_sum_statement( $self->compile($query), $column );
    my $result = $self->{adapter}
      ->execute_query( $statement, $self->_canonical_option(%options) );
    my $rows = $result->{rows};
    Selecto::Error->throw( 'invalid_query',
        'projection sum returned an invalid result' )
      unless ref($rows) eq 'ARRAY'
      && @$rows == 1
      && ref( $rows->[0] ) eq 'ARRAY'
      && @{ $rows->[0] } == 1
      && defined( $rows->[0][0] );
    return $rows->[0][0];
}

sub stream {
    my $self = shift;
    return $self->_attempt_operation( '_stream_operation', @_ );
}

sub _stream_operation {
    my ( $self, $query, %options ) = @_;
    $query =
      Selecto::PathAliases->request( $self->{domain}, $query, $self->{limits} );
    return $self->_with_read_compilation( $query,
        sub { $self->_stream_operation( $query, %options ) } )
      if !$options{bounded}
      && $self->adapter->can('_read_clock_scope_needed')
      && $self->adapter->_read_clock_scope_needed($query);

    local $self->adapter->{_selecto_read_clock} =
      $self->adapter->{_selecto_read_clock} // {};
    $self->_check_read_execution_options( \%options );
    my $collection_json = delete $options{collection_json};
    Selecto::Error->throw( 'unsupported_feature',
        'configured adapter does not support streaming' )
      unless $self->{adapter}->supports('stream')
      && $self->{adapter}->can('stream_query');
    my %canonical = $self->_canonical_option(%options);
    delete $options{canonical_values};
    my $statement;
    my $deferred =
         $options{bounded}
      && $self->adapter->can('_read_clock_scope_needed')
      && !defined( $self->adapter->{_selecto_read_clock}{today} );

    if ($deferred) {
        local $self->adapter->{_selecto_read_clock} = {
            timezone => $query->timezone // $self->adapter->default_timezone
              // 'UTC',
            today => '2000-01-01'
        };
        $statement = $self->compile($query);
    }
    else { $statement = $self->compile($query); }
    local $self->adapter->{_selecto_stream_compile} =
      $deferred ? sub { $self->compile($query) } : undef;
    $self->assert_domain_identity;
    my $stream = $self->_telemetry_dispatch(
        'SELECT',
        sub {
            $self->{adapter}->stream_query( $statement, %options, %canonical );
        }
    );
    $stream->{on_failure} =
      sub { Selecto::Write::Session->poison( $self, $_[0] ); };
    if ( !$collection_json
        && ref( $statement->{_selecto_collections} ) eq 'ARRAY' )
    {
        require Selecto::CollectionValues;
        $stream->{_selecto_collections} = [
            $statement,
            Selecto::CollectionValues->mode(
                $self->{adapter}, %options, %canonical
            )
        ];
    }
    return Selecto::Write::Session->own_stream( $self, $stream );
}

# canonical_values reaches only adapters that choose between driver and
# canonical values (supports('canonical_values')); the others always return
# their canonical values and keep their execute_query signatures.
sub _canonical_option {
    my ( $self, %options ) = @_;
    return ()
      unless exists( $options{canonical_values} )
      && $self->{adapter}->supports('canonical_values');
    return ( canonical_values => $options{canonical_values} ? 1 : 0 );
}

sub preview_write {
    my $self = shift;
    return $self->_attempt_operation( '_preview_write_operation', @_ );
}

sub _preview_write_operation {
    my ( $self, $command ) = @_;
    $self->assert_domain_identity;
    Selecto::Write::Capabilities->requirements($command);
    return Selecto::Write::FieldValidators->with_budget(
        sub {
            return Selecto::DataRules->_with_proof_budget(
                sub { $self->_preview_write($command) },
                accepted_work => $self->_accepted_command_work($command),
                limits        => $self->{limits}
            );
        },
        limits => $self->{limits}
    );
}

sub _preview_write {
    my ( $self, $command ) = @_;
    my $accepted_input =
      Selecto::Write::PortableCommand->_accepted_input($command);
    my $accepted_upsert =
      Selecto::Write::PortableCommand->_accepted_protected_upsert($command);
    my $input = Selecto::WriteRules->literal_input($command);
    $command = $self->governed_write($command);
    $command = Selecto::WriteRules->prepare_submitted(
        $self, $command,
        input          => $input,
        accepted_input => $accepted_input
    );
    $self->preflight_write($command);
    Selecto::Telemetry->validated_shape('detail')
      if $Selecto::Telemetry::ACTIVE;
    return $self->{adapter}->preview_write($command)
      unless Selecto::WriteRules->has_stored_rules( $self->{domain},
        $command->operation );
    return $self->_rules_transaction(
        sub {
            return $self->{adapter}->preview_write(
                Selecto::WriteRules->govern(
                    $self, $command,
                    input_prepared  => 1,
                    accepted_upsert => $accepted_upsert
                )
            );
        }
    );
}

sub execute_write {
    my $self = shift;
    return $self->_attempt_operation( '_execute_write_operation', @_ );
}

sub _execute_write_operation {
    my ( $self, $command ) = @_;
    $self->assert_domain_identity;
    Selecto::Write::Capabilities->requirements($command);
    return Selecto::Write::FieldValidators->with_budget(
        sub {
            return Selecto::DataRules->_with_proof_budget(
                sub { $self->_execute_write($command) },
                accepted_work => $self->_accepted_command_work($command),
                limits        => $self->{limits}
            );
        },
        limits => $self->{limits}
    );
}

sub _execute_write {
    my ( $self, $command ) = @_;
    my $accepted_input =
      Selecto::Write::PortableCommand->_accepted_input($command);
    my $accepted_upsert =
      Selecto::Write::PortableCommand->_accepted_protected_upsert($command);
    my $input = Selecto::WriteRules->literal_input($command);
    $command = $self->governed_write($command);
    $command = Selecto::WriteRules->prepare_submitted(
        $self, $command,
        input          => $input,
        accepted_input => $accepted_input
    );
    $self->preflight_write($command);

    my $owned_guards =
      $command->operation eq 'delete'
      ? ( $self->{domain}->_writes_view // {} )->{owned_delete_guards}
      : undef;
    my $has_owned_delete_guards =
      ref($owned_guards) eq 'HASH' && keys %$owned_guards;

    my $fill_fields =
      $command->operation eq 'upsert'
      ? ( $self->{domain}->_writes_view // {} )->{fill_fields}
      : undef;
    my $has_fill_upsert = ref($fill_fields) eq 'HASH'
      && grep { exists $fill_fields->{$_} && defined $command->assignments->{$_} }
      keys %{ $command->assignments // {} };

    my $has_v3_rf = $self->_has_v3_required_filters();

    my $transitions =
      ( $command->operation eq 'update' || $command->operation eq 'upsert' )
      ? ( $self->{domain}->_writes_view // {} )->{transitions}
      : undef;
    my $has_transitions = ref($transitions) eq 'HASH'
      && grep { exists $transitions->{$_} }
      keys %{ $command->assignments // {} };

    # This exact object was preflighted on the line above.
    return $self->_execute_governed( execute_write => $command, 1 )
      unless $has_owned_delete_guards
      || $has_fill_upsert
      || $has_v3_rf
      || $has_transitions
      || Selecto::WriteRules->has_stored_rules( $self->{domain},
        $command->operation );
    return $self->_rules_transaction(
        sub {
            my $rf_pks =
                $has_v3_rf
              ? $self->_enforce_v3_required_filters_pre($command)
              : undef;
            my $fill_post =
                $has_fill_upsert
              ? $self->_enforce_v3_fill_upsert_guard( $command, $fill_fields )
              : undef;
            my $final_cmd =
              Selecto::WriteRules->has_stored_rules( $self->{domain},
                $command->operation )
              ? Selecto::WriteRules->govern(
                $self, $command,
                input_prepared  => 1,
                accepted_upsert => $accepted_upsert
              )
              : $command;
            $self->_enforce_v3_transitions( $final_cmd, $transitions )
              if $has_transitions;
            $self->_enforce_v3_owned_delete_guards( $final_cmd, $owned_guards )
              if $has_owned_delete_guards;
            my @injected_pks;
            my $exec_cmd = $final_cmd;
            if (   $has_v3_rf
                && $final_cmd->operation eq 'insert'
                && ( $self->{adapter}->write_capabilities // {} )->{returning} )
            {
                my $cur_ret = $final_cmd->metadata->{returning};
                my %has_ret =
                  ref($cur_ret) eq 'ARRAY' ? map { ( $_ => 1 ) } @$cur_ret : ();
                for my $pk ( @{ $self->{domain}->primary_keys } ) {
                    if ( !defined( $final_cmd->assignments->{$pk} )
                        && !$has_ret{$pk} )
                    {
                        push @injected_pks, $pk;
                    }
                }
                if (@injected_pks) {
                    my @new_ret = (
                        ( ref($cur_ret) eq 'ARRAY' ? @$cur_ret : () ),
                        @injected_pks
                    );
                    $exec_cmd = $final_cmd->with_metadata(
                        {
                            %{ $final_cmd->metadata // {} },
                            returning => \@new_ret
                        }
                    );
                }
            }
            my $res = $self->_execute_governed( execute_write => $exec_cmd );
            $fill_post->($res) if $fill_post;
            my $rf_status =
              ( $has_v3_rf && $command->operation ne 'delete' )
              ? $self->_enforce_v3_required_filters_post( $command, $res,
                $rf_pks, undef )
              : undef;
            if ( defined($rf_status) && $rf_status eq 'left' && $res && $res->can('values') ) {
                $res = Selecto::Write::Result->new(
                    operation     => $res->operation,
                    affected_rows => $res->affected_rows,
                    values        => {},
                    metadata      => $res->metadata,
                );
                $res->{_selecto_row_left} = 1;
            }
            if ( @injected_pks && $res && $res->can('values') ) {
                my $orig_ret   = $final_cmd->metadata->{returning};
                my %clean_vals = %{ $res->values // {} };
                delete @clean_vals{@injected_pks};
                $res = Selecto::Write::Result->new(
                    operation     => $res->operation,
                    affected_rows => $res->affected_rows,
                    values        => (
                        ref($orig_ret) && @$orig_ret ? \%clean_vals : {}
                    ),
                    metadata => $res->metadata,
                );
            }
            return $res;
        }
    );
}

sub _upsert_conflict_predicate {
    my ( $self, $command ) = @_;
    my $target = $command->metadata->{conflict_target};
    return unless ref($target) eq 'ARRAY' && @$target;
    my $assignments = $command->assignments // {};
    my $scopes      = $self->{domain}->can('scopes') ? ( $self->{domain}->scopes // {} ) : {};
    my %col_to_scope = map { ( $scopes->{$_} => $_ ) } keys %$scopes;
    my @terms;
    for my $col (@$target) {
        my $val;
        if ( exists $assignments->{$col} ) {
            $val = $assignments->{$col};
        }
        elsif ( defined( $col_to_scope{$col} )
            && defined( ( $self->{scope} // {} )->{ $col_to_scope{$col} } ) )
        {
            $val = $self->{scope}{ $col_to_scope{$col} };
        }
        else {
            return;
        }
        if (   blessed($val)
            && $val->isa('Selecto::Write::Expression')
            && $val->kind eq 'literal' )
        {
            $val = $val->arguments->[0];
        }
        return if !defined($val) || ( ref($val) && !JSON::PP::is_bool($val) );
        $val = $$val ? 1 : 0 if JSON::PP::is_bool($val);
        push @terms, Selecto::Expression->eq( $col, $val );
    }
    return Selecto::QueryEnforcement::combine( @terms, $command->scope_predicate );
}

sub _enforce_v3_transitions {
    my ( $self, $command, $transitions ) = @_;
    my $adapter = $self->{adapter};
    return unless $adapter->can('dbh') && $adapter->dbh;
    my $assignments = $command->assignments // {};
    my @cols = sort grep { exists $transitions->{$_} } keys %$assignments;
    if ( $command->operation eq 'upsert' ) {
        my $uuf = $command->metadata->{upsert_update_fields};
        if ( ref($uuf) eq 'ARRAY' ) {
            my %allowed = map { ( $_ => 1 ) } @$uuf;
            @cols = grep { $allowed{$_} } @cols;
        }
        else {
            my %ct = map { ( $_ => 1 ) } @{ $command->metadata->{conflict_target} // [] };
            @cols = grep { !$ct{$_} } @cols;
        }
    }
    return unless @cols;
    my $pred =
      $command->operation eq 'upsert'
      ? $self->_upsert_conflict_predicate($command)
      : Selecto::WriteRules::_predicate($command);
    return unless defined $pred;
    my $rows = Selecto::WriteRules->rows(
        $self, $pred, 1000,
        raw     => 1,
        trusted => [ Selecto::SQL::_host_scope($command) ],
    );
    return unless @$rows;
    require Selecto::Domain::V3::Values;
    my $domain = $self->{domain};

    for my $row (@$rows) {
        for my $col (@cols) {
            my $cur  = $row->{$col};
            my $next = $assignments->{$col};
            if (   blessed($next)
                && $next->isa('Selecto::Write::Expression')
                && $next->kind eq 'literal' )
            {
                $next = $next->arguments->[0];
            }
            my $kind = $domain->fields->{$col} // 'string';

            # The value that is there already is no step.
            if ( !defined($cur) && !defined($next) ) {
                next;
            }
            if (   defined($cur)
                && defined($next)
                && Selecto::Domain::V3::Values::alike( $kind, $cur, $next ) )
            {
                next;
            }
            my $allowed_map = $transitions->{$col};
            my $ok          = 0;
            if ( !defined($cur) && defined($next) ) {
                my $is_action =
                  ref( $self->{_v3_action_writes_override} ) eq 'HASH' ? 1 : 0;
                my $fmeta = ( ( $self->{domain}->_writes_view // {} )->{fields}
                      // {} )->{$col};
                my $has_fill =
                  ref($fmeta) eq 'HASH' && $fmeta->{write_once} ? 1 : 0;
                $ok = 1 if $is_action || $has_fill;
            }
            elsif ( defined($cur)
                && defined($next)
                && ref($allowed_map) eq 'HASH' )
            {
                for my $from_key ( keys %$allowed_map ) {
                    my $from_val =
                      Selecto::Domain::V3::Values::keyed( $kind, $from_key );
                    if (
                        Selecto::Domain::V3::Values::alike(
                            $kind, $from_val, $cur
                        )
                      )
                    {
                        my $targets = $allowed_map->{$from_key};
                        if (
                            ref($targets) eq 'ARRAY'
                            && grep {
                                Selecto::Domain::V3::Values::alike( $kind, $_,
                                    $next )
                            } @$targets
                          )
                        {
                            $ok = 1;
                            last;
                        }
                    }
                }
            }
            Selecto::Error->throw(
                'invalid_action_transition',
                "transition on $col is not declared",
                { field => $col, from => $cur, to => $next }
            ) unless $ok;
        }
    }
    return;
}

sub _has_v3_required_filters {
    my ($self) = @_;
    my $v3 =
        $self->{domain}->can('as_document')
      ? $self->{domain}->as_document
      : undef;
    return ( ref($v3) eq 'HASH'
          && ref( $v3->{required_filters} ) eq 'ARRAY'
          && @{ $v3->{required_filters} } ) ? 1 : 0;
}

sub _v3_expr_is_simple_root {
    my ( $domain, $expr ) = @_;
    return 1 unless defined $expr;
    return 0 unless blessed($expr) && $expr->isa('Selecto::Expression');
    my ( $kind, $args ) = ( $expr->kind, $expr->arguments );
    if ( $kind eq 'and' || $kind eq 'or' ) {
        my $items = $args->[0];
        return 0 unless ref($items) eq 'ARRAY' && @$items;
        return !grep { !_v3_expr_is_simple_root( $domain, $_ ) } @$items;
    }
    if ( $kind eq 'not' ) {
        return _v3_expr_is_simple_root( $domain, $args->[0] );
    }
    my $is_stored_root = sub {
        my ($node) = @_;
        return 0
          unless blessed($node)
          && $node->isa('Selecto::Expression')
          && $node->kind eq 'field';
        my $f = $node->arguments->[0];
        return 0 if !defined($f) || ref($f) || index( $f, '.' ) >= 0;
        my $m = eval { $domain->_field_metadata_view($f) };
        return 0 if ref($m) eq 'HASH' && ref( $m->{computed} ) eq 'HASH';
        return 1;
    };
    if ( $kind =~ /\A(?:eq|ne|gt|gte|lt|lte)\z/ ) {
        return
             $is_stored_root->( $args->[0] )
          && blessed( $args->[1] )
          && $args->[1]->isa('Selecto::Expression')
          && $args->[1]->kind eq 'literal' ? 1 : 0;
    }
    if ( $kind eq 'is_null' || $kind eq 'not_null' ) {
        return $is_stored_root->( $args->[0] );
    }
    if ( $kind eq 'in' ) {
        return 0 unless $is_stored_root->( $args->[0] );
        my $vals = $args->[1];
        return 0 unless ref($vals) eq 'ARRAY' && @$vals;
        return !grep { blessed($_) } @$vals;
    }
    return 0;
}

sub _pk_tuple_predicate {
    my ( $pks, $tuples ) = @_;
    return unless ref($pks) eq 'ARRAY' && @$pks && ref($tuples) eq 'ARRAY' && @$tuples;
    if ( @$pks == 1 ) {
        return Selecto::Expression->in( $pks->[0], [ map { $_->[0] } @$tuples ] );
    }
    my @ors;
    for my $t (@$tuples) {
        my @eqs = map { Selecto::Expression->eq( $pks->[$_], $t->[$_] ) } 0 .. $#$pks;
        push @ors, @eqs == 1 ? $eqs[0] : Selecto::Expression->all( \@eqs );
    }
    return @ors == 1 ? $ors[0] : Selecto::Expression->any( \@ors );
}

sub _pk_tuple_key {
    my ($tuple) = @_;
    return join( "\0", map { defined($_) ? "$_" : "\x01NULL\x01" } @$tuple );
}

sub _enforce_v3_required_filters_pre {
    my ( $self, $command ) = @_;
    my $adapter = $self->{adapter};
    my $domain  = $self->{domain};
    $domain->_require_held_filters() if $domain->can('_require_held_filters');
    my $op = $command->operation;
    return unless $op eq 'update' || $op eq 'delete' || $op eq 'upsert';
    return unless $adapter->can('dbh') && $adapter->dbh;

    my $pks = $domain->primary_keys;
    return unless ref($pks) eq 'ARRAY' && @$pks;

    local $adapter->{_selecto_scopes}  = $self->{scope};
    local $adapter->{_selecto_context} = {
        %{ $self->{write_context} // {} },
        %{ $self->{context}       // {} },
        ( map { $_ => $self->{scope}{$_} } keys %{ $self->{scope} // {} } ),
    };

    if ( $op eq 'upsert' ) {
        my $conflict_pred = $self->_upsert_conflict_predicate($command);
        Selecto::Error->throw(
            'write_scope_violation',
            'upsert under required_filters requires literal conflict_target values',
            { operation => 'upsert' }
        ) unless defined $conflict_pred;

        my $q_vis = Selecto::Query->new->select(@$pks)->where($conflict_pred);
        my $stmt_vis = do {
            local $Selecto::Domain::V3::QueryGuard::INTERNAL = 1;
            $adapter->compile( $domain, $q_vis );
        };
        my $vis_rows = $adapter->execute_query($stmt_vis)->{rows} // [];

        my $bare_dom = $domain->with_required_predicate(undef);
        my $q_raw    = Selecto::Query->new->select(@$pks)->where($conflict_pred);
        my $stmt_raw = do {
            local $Selecto::Domain::V3::QueryGuard::INTERNAL = 1;
            $adapter->compile( $bare_dom, $q_raw );
        };
        my $raw_rows = $adapter->execute_query($stmt_raw)->{rows} // [];

        if ( @$raw_rows && !@$vis_rows ) {
            Selecto::Error->throw(
                'database_unique_violation',
                'upsert conflicts with an inaccessible row',
                { constraint => 'unique' }
            );
        }
        return {
            op            => 'upsert',
            existed       => ( @$vis_rows ? 1 : 0 ),
            conflict_pred => $conflict_pred,
            pks           => $vis_rows,
        };
    }

    require Selecto::Domain::V3::Check;
    my $v3    = $domain->as_document;
    my $parts = Selecto::Domain::V3::Check::_apart( $v3->{required_filters} );
    my $has_complex = grep {
        !_v3_expr_is_simple_root( $domain,
            Selecto::Expression->from_filter_ast($_) )
    } @$parts;

    my $base_pred = Selecto::QueryEnforcement::combine(
        $command->predicate,
        $command->scope_predicate,
        defined( $command->query_enforcement )
        ? $command->query_enforcement->predicate
        : undef,
    );

# Find target rows visible under ALL domain required_filters (including associations/exists/computed)
    my $q_vis = Selecto::Query->new->select(@$pks);
    $q_vis = $q_vis->where($base_pred) if defined $base_pred;
    my $stmt_vis = do {
        local $Selecto::Domain::V3::QueryGuard::INTERNAL = 1;
        $adapter->compile( $domain, $q_vis );
    };
    my $vis_rows = $adapter->execute_query($stmt_vis)->{rows} // [];
    my %vis_set  = map { ( _pk_tuple_key($_) => 1 ) } @$vis_rows;

    # Also find target rows matched by command without complex required_filters
    if ($has_complex) {
        my $bare_dom = $domain->with_required_predicate(undef);
        my $q_raw    = Selecto::Query->new->select(@$pks);
        $q_raw = $q_raw->where($base_pred) if defined $base_pred;
        my $stmt_raw = do {
            local $Selecto::Domain::V3::QueryGuard::INTERNAL = 1;
            $adapter->compile( $bare_dom, $q_raw );
        };
        my $raw_rows = $adapter->execute_query($stmt_raw)->{rows} // [];
        my @blocked  = grep { !$vis_set{ _pk_tuple_key($_) } } @$raw_rows;
        if (@blocked) {
            _guard_mismatch($command);
        }
    }
    return [ @$vis_rows ];
}

sub _enforce_v3_required_filters_post {
    my ( $self, $command, $res, $pre_pks, $written_tables, $extra_root_values )
      = @_;
    my $adapter = $self->{adapter};
    my $domain  = $self->{domain};
    $domain->_require_held_filters() if $domain->can('_require_held_filters');
    return unless $adapter->can('dbh') && $adapter->dbh;
    my $v3 = $domain->as_document;
    return
         unless ref($v3) eq 'HASH'
      && ref( $v3->{required_filters} ) eq 'ARRAY'
      && @{ $v3->{required_filters} };

    my $pks = $domain->primary_keys;
    return unless ref($pks) eq 'ARRAY' && @$pks;

    my $op = $command->operation;
    my ( $row_pred, $expected_count );
    my $is_upsert_existing = 0;

    if ( $op eq 'upsert' ) {
        my $conflict_pred =
          ref($pre_pks) eq 'HASH' && defined( $pre_pks->{conflict_pred} )
          ? $pre_pks->{conflict_pred}
          : $self->_upsert_conflict_predicate($command);
        $is_upsert_existing = 1
          if ref($pre_pks) eq 'HASH' && $pre_pks->{existed};
        Selecto::Error->throw(
            'write_scope_violation',
            'cannot verify required_filters for upsert without conflict identity',
            { operation => 'upsert' }
        ) unless defined $conflict_pred;
        $row_pred       = $conflict_pred;
        $expected_count = 1;
    }
    elsif ( $op eq 'update' && ref($pre_pks) eq 'ARRAY' && @$pre_pks ) {
        $row_pred       = _pk_tuple_predicate( $pks, $pre_pks );
        $expected_count = scalar(@$pre_pks);
    }
    else {
        my $res_vals =
          $res && $res->can('values') && ref( $res->values ) eq 'HASH'
          ? $res->values
          : {};
        my $extra_vals =
          ref($extra_root_values) eq 'HASH' ? $extra_root_values : {};
        my $assign = $command->assignments // {};
        my $scopes = $domain->can('scopes') ? ( $domain->scopes // {} ) : {};
        my %col_to_scope = map { ( $scopes->{$_} => $_ ) } keys %$scopes;
        my @tuple;
        my $all_found = 1;
        for my $pk (@$pks) {
            my $v =
                defined( $res_vals->{$pk} )   ? $res_vals->{$pk}
              : defined( $extra_vals->{$pk} ) ? $extra_vals->{$pk}
              : defined( $assign->{$pk} )     ? $assign->{$pk}
              : (
                  defined( $col_to_scope{$pk} )
                    && defined( ( $self->{scope} // {} )->{ $col_to_scope{$pk} } )
                  ? $self->{scope}{ $col_to_scope{$pk} }
                  : undef
              );
            if (   blessed($v)
                && $v->isa('Selecto::Write::Expression')
                && $v->kind eq 'literal' )
            {
                $v = $v->arguments->[0];
            }
            if ( !defined($v) || ( ref($v) && !JSON::PP::is_bool($v) ) ) {
                $all_found = 0;
                last;
            }
            push @tuple, $v;
        }
        if ( !$all_found ) {
            if ( $op eq 'insert' ) {
                Selecto::Error->throw(
                    'write_scope_violation',
                    'inserted row identity unavailable to verify required_filters',
                    { operation => $op }
                );
            }
            return;
        }
        $row_pred       = _pk_tuple_predicate( $pks, [ \@tuple ] );
        $expected_count = 1;
    }
    return unless defined $row_pred && $expected_count;

    require Selecto::Domain::V3::Check;
    my $d = Selecto::Domain::V3::Check->_new_state($v3);
    $d->_read();
    my $v3_parts =
      Selecto::Domain::V3::Check::_apart( $v3->{required_filters} );
    my @staying_asts;

    if ( $op eq 'update' ) {
        my $may_leave = $self->{_may_leave}
          // { map { ( $_ => 1 ) } @{ $domain->write_may_leave } };
        my @leaves = sort keys %$may_leave;
        my $sets   = $d->_given_by(undef);
        push @{ $sets->{source} }, sort keys %{ $command->assignments // {} };
        if ( ref($written_tables) eq 'HASH' ) {
            $sets->{$_} = ['*'] for keys %$written_tables;
        }
        for my $f (@$v3_parts) {
            next if $d->_lifted( $f, \@leaves, $sets );
            push @staying_asts, $f;
        }
    }
    else {
        @staying_asts = @$v3_parts;
    }
    if (@staying_asts) {
        my @exprs = map { Selecto::Expression->from_filter_ast($_) } @staying_asts;
        my $rf_pred   = @exprs == 1 ? $exprs[0] : Selecto::Expression->all(@exprs);
        my $check_dom = $domain->with_required_predicate($rf_pred);

        local $adapter->{_selecto_scopes}  = $self->{scope};
        local $adapter->{_selecto_context} = {
            %{ $self->{write_context} // {} },
            %{ $self->{context}       // {} },
            ( map { $_ => $self->{scope}{$_} } keys %{ $self->{scope} // {} } ),
        };
        my $q = Selecto::Query->new->select( $pks->[0] )->where($row_pred);
        my $stmt = do {
            local $Selecto::Domain::V3::QueryGuard::INTERNAL = 1;
            $adapter->compile( $check_dom, $q );
        };
        my $ok_rows = $adapter->execute_query($stmt)->{rows} // [];
        if ( scalar(@$ok_rows) < $expected_count ) {
            Selecto::Error->throw(
                'write_scope_violation',
                'written row leaves domain required_filters',
                {
                    operation => $op,
                    expected  => $expected_count,
                    matched   => scalar(@$ok_rows),
                }
            );
        }
    }

    # If may_leave lifted any required_filter on update, check whether the
    # updated row(s) actually left the domain's required_filters so returning
    # can omit leaving rows.
    if ( $op eq 'update' && @staying_asts < @$v3_parts ) {
        my @all_exprs = map { Selecto::Expression->from_filter_ast($_) } @$v3_parts;
        my $all_pred  = @all_exprs == 1 ? $all_exprs[0] : Selecto::Expression->all(@all_exprs);
        my $all_dom   = $domain->with_required_predicate($all_pred);
        local $adapter->{_selecto_scopes}  = $self->{scope};
        local $adapter->{_selecto_context} = {
            %{ $self->{write_context} // {} },
            %{ $self->{context}       // {} },
            ( map { $_ => $self->{scope}{$_} } keys %{ $self->{scope} // {} } ),
        };
        my $q = Selecto::Query->new->select( $pks->[0] )->where($row_pred);
        my $stmt = do {
            local $Selecto::Domain::V3::QueryGuard::INTERNAL = 1;
            $adapter->compile( $all_dom, $q );
        };
        my $vis_rows = $adapter->execute_query($stmt)->{rows} // [];
        return 'left' if scalar(@$vis_rows) < $expected_count;
    }
    return;
}

# A failed single-row guard has the same answer whether checked here or
# by the adapter's affected-row count. Do not disclose the stored value.
sub _guard_mismatch {
    my ($command) = @_;
    Selecto::Error->throw(
        'cardinality_mismatch',
        'write affected an unexpected number of rows',
        {
            expected => $command->metadata->{expected_cardinality}
              // [ 'exactly', 1 ]
        }
    );
}

sub _enforce_v3_fill_upsert_guard {
    my ( $self, $command, $fill_fields ) = @_;
    my $adapter = $self->{adapter};
    return unless $adapter->can('dbh') && $adapter->dbh;
    my $dbh    = $adapter->dbh;
    my $domain = $self->{domain};
    my $meta   = $command->metadata // {};
    my $conflict =
      ref( $meta->{conflict_target} ) eq 'ARRAY'
      ? $meta->{conflict_target}
      : return;
    return unless @$conflict;

    my $assign = $command->assignments // {};
    my @assigned_fills =
      grep { exists $fill_fields->{$_} && defined $assign->{$_} }
      sort keys %$assign;
    return unless @assigned_fills;

    my @where;
    my @bind;
    for my $ck (@$conflict) {
        return unless exists $assign->{$ck} && defined $assign->{$ck};
        push @where,
          $adapter->_identity_values_sql(
            $adapter->_sql_name($ck),
            [ $assign->{$ck} ],
            \@bind, $adapter->_exact_identity_compare,
          );
    }
    my $dom_scopes  = $domain->can('scopes') ? ( $domain->scopes // {} ) : {};
    my %in_conflict = map { $_ => 1 } @$conflict;
    for my $sname ( sort keys %$dom_scopes ) {
        my $scol = $dom_scopes->{$sname};
        next if $in_conflict{$scol};
        my $sval =
          exists( $assign->{$scol} )
          ? $assign->{$scol}
          : ( $self->{scope} // {} )->{$sname};
        next unless defined $sval;
        push @where,
          $adapter->_identity_values_sql(
            $adapter->_sql_name($scol),
            [$sval], \@bind, $adapter->_exact_identity_compare,
          );
    }

    my $tbl_sql = $adapter->_relation_sql( undef, $domain->table );
    my $sel_sql = join( ', ', map { $adapter->_sql_name($_) } @assigned_fills );
    my $w_sql   = join( ' AND ', @where );
    my $existing = $dbh->selectrow_arrayref(
        "SELECT $sel_sql FROM $tbl_sql WHERE $w_sql LIMIT 1",
        {}, @bind );
    return unless $existing;

    my @to_fill;
    for my $i ( 0 .. $#assigned_fills ) {
        my $col   = $assigned_fills[$i];
        my $cur   = $existing->[$i];
        my $in    = $assign->{$col};
        my $wonly = Selecto::Domain::V3::Decode::is_bool(
            $fill_fields->{$col}{write_only} )
          && ${ $fill_fields->{$col}{write_only} };
        if ( defined $cur ) {
            _guard_mismatch($command) if $wonly || "$cur" ne "$in";
        }
        else {
            push @to_fill, [ $col, $in ];
        }
    }

    return unless @to_fill;
    return sub {
        my @sets;
        my @ubind;
        for my $pair (@to_fill) {
            push @ubind, $pair->[1];
            push @sets,
              $adapter->_sql_name( $pair->[0] ) . ' = '
              . $adapter->placeholder( scalar @ubind );
        }
        my @uwhere;
        for my $ck (@$conflict) {
            push @uwhere,
              $adapter->_identity_values_sql(
                $adapter->_sql_name($ck),
                [ $assign->{$ck} ],
                \@ubind, $adapter->_exact_identity_compare,
              );
        }
        for my $sname ( sort keys %$dom_scopes ) {
            my $scol = $dom_scopes->{$sname};
            next if $in_conflict{$scol};
            my $sval =
              exists( $assign->{$scol} )
              ? $assign->{$scol}
              : ( $self->{scope} // {} )->{$sname};
            next unless defined $sval;
            push @uwhere,
              $adapter->_identity_values_sql(
                $adapter->_sql_name($scol),
                [$sval], \@ubind, $adapter->_exact_identity_compare,
              );
        }
        for my $pair (@to_fill) {
            push @uwhere, $adapter->_sql_name( $pair->[0] ) . ' IS NULL';
        }
        $dbh->do(
            "UPDATE $tbl_sql SET "
              . join( ', ', @sets )
              . ' WHERE '
              . join( ' AND ', @uwhere ),
            {}, @ubind
        );
    };
}

sub _enforce_v3_owned_delete_guards {
    my ( $self, $command, $guards ) = @_;
    my $adapter = $self->{adapter};
    return unless $adapter->can('dbh') && $adapter->dbh;
    my $dbh        = $adapter->dbh;
    my $domain     = $self->{domain};
    my $pks        = $domain->primary_keys;
    my $dom_scopes = $domain->can('scopes') ? ( $domain->scopes // {} ) : {};

    # Select PK columns + all declared scope columns of the parent domain
    my @select_cols = @$pks;
    my %sel_seen    = map { $_ => 1 } @select_cols;
    for my $scol ( sort values %$dom_scopes ) {
        push @select_cols, $scol unless $sel_seen{$scol}++;
    }
    my %col_idx = map { $select_cols[$_] => $_ } 0 .. $#select_cols;

    # Find matching parent rows that will be deleted
    my $pred = Selecto::QueryEnforcement::combine(
        $command->predicate,
        $command->scope_predicate,
        defined( $command->query_enforcement )
        ? $command->query_enforcement->predicate
        : undef,
    );
    my $q = Selecto::Query->new->select(@select_cols);
    $q = $q->where($pred) if defined $pred;
    local $adapter->{_selecto_scopes}  = $self->{scope};
    local $adapter->{_selecto_context} = {
        %{ $self->{write_context} // {} },
        %{ $self->{context}       // {} },
        ( map { $_ => $self->{scope}{$_} } keys %{ $self->{scope} // {} } ),
    };
    my $stmt = do {
        local $Selecto::Domain::V3::QueryGuard::INTERNAL = 1;
        $adapter->compile( $domain, $q );
    };
    my $parent_rows =
      $dbh->selectall_arrayref( $stmt->sql, {}, @{ $stmt->params } );
    return unless $parent_rows && @$parent_rows;

# Phase 1: check EVERY owned association across ALL rows BEFORE deleting any child row.
# Held rows are matched by `on` key alone (any tenant, any scope, any `where`);
# if any held row exists that the caller cannot delete or is outside caller scopes / `where`,
# refuse the parent delete.
    my @pending_deletes;
    my %pk_set = map { ( $_ => 1 ) } @$pks;
    for my $aname ( sort keys %$guards ) {
        my $g            = $guards->{$aname};
        my $on           = $g->{on} // {};
        my @parent_cols  = sort keys %$on;
        my @child_cols   = map { $on->{$_} } @parent_cols;
        my $child_scopes = ref( $g->{scopes} ) eq 'HASH' ? $g->{scopes} : {};
        my %on_p_seen    = map { ( $_ => 1 ) } @parent_cols;

# Domain v3: when a shared scope column is part of the parent's composite primary_key,
# the scope counts as matched in the owner key (so another tenant's row with the same
# local id does not share this parent's primary key).
        for my $sname ( sort keys %$child_scopes ) {
            my $p_col = $dom_scopes->{$sname};
            my $c_col = $child_scopes->{$sname};
            next
              unless defined($p_col)
              && defined($c_col)
              && $pk_set{$p_col}
              && !$on_p_seen{$p_col};
            push @parent_cols, $p_col;
            push @child_cols,  $c_col;
            $on_p_seen{$p_col} = 1;
        }
        my $tbl_sql = $adapter->_relation_sql( undef, $g->{source_table} );

        for my $prow (@$parent_rows) {
            my @key_bind;
            my @key_conds;
            for my $i ( 0 .. $#parent_cols ) {
                my $idx = $col_idx{ $parent_cols[$i] };
                next unless defined $idx;
                push @key_conds,
                  $adapter->_identity_values_sql(
                    $adapter->_sql_name( $child_cols[$i] ),
                    [ $prow->[$idx] ],
                    \@key_bind, $adapter->_exact_identity_compare,
                  );
            }
            next unless @key_conds;

            my $key_where = join( ' AND ', @key_conds );
            my ($held_total) = $dbh->selectrow_array(
                "SELECT COUNT(*) FROM $tbl_sql WHERE $key_where",
                {}, @key_bind );
            next unless $held_total && $held_total > 0;

            if ( !$g->{can_delete} ) {
                Selecto::Error->throw(
                    'owned_children_prevent_delete',
                    "cannot delete parent with existing owned $aname rows",
                    { association => $aname }
                );
            }

            my @adm_bind  = @key_bind;
            my @adm_conds = @key_conds;
            for my $sname ( sort keys %$child_scopes ) {
                my $c_col = $child_scopes->{$sname};
                my $sval;
                my $has_val = 0;
                my $p_col   = $dom_scopes->{$sname};
                if ( defined($p_col) && exists $col_idx{$p_col} ) {
                    $sval    = $prow->[ $col_idx{$p_col} ];
                    $has_val = defined $sval;
                }
                elsif ( ref( $self->{scope} ) eq 'HASH'
                    && defined( $self->{scope}{$sname} ) )
                {
                    $sval    = $self->{scope}{$sname};
                    $has_val = 1;
                }
                elsif ( ref( $self->{write_context} ) eq 'HASH'
                    && defined( $self->{write_context}{$c_col} ) )
                {
                    $sval    = $self->{write_context}{$c_col};
                    $has_val = 1;
                }
                Selecto::Error->throw(
                    'missing_tenant_scope',
"owned child delete requires trusted $sname scope for $aname",
                    { association => $aname, scope => $sname, field => $c_col }
                ) unless $has_val;
                push @adm_conds,
                  $adapter->_identity_values_sql(
                    $adapter->_sql_name($c_col),
                    [$sval], \@adm_bind, $adapter->_exact_identity_compare,
                  );
            }

            if ( ref( $g->{v3_where} ) eq 'ARRAY' && @{ $g->{v3_where} } ) {
                my ( $w_only, $w_corr ) =
                  $adapter->_compile_v3_assoc_where( $domain, $g->{v3_where},
                    $g->{source_table}, undef, \@adm_bind, undef,
                    $g->{source_table} );
                push @adm_conds, @$w_only, @$w_corr;
            }

            my $adm_where = join( ' AND ', @adm_conds );
            my ($admitted) = $dbh->selectrow_array(
                "SELECT COUNT(*) FROM $tbl_sql WHERE $adm_where",
                {}, @adm_bind );
            if ( ( $admitted // 0 ) < $held_total ) {
                Selecto::Error->throw(
                    'owned_children_prevent_delete',
                    "cannot delete parent with existing owned $aname rows",
                    { association => $aname }
                );
            }

            push @pending_deletes,
              [ "DELETE FROM $tbl_sql WHERE $adm_where", \@adm_bind ];
        }
    }

# Phase 2: all owned associations admitted every held child row; cascade-delete them now.
    for my $del (@pending_deletes) {
        $dbh->do( $del->[0], {}, @{ $del->[1] } );
    }
    return;
}

# Hands a governed write object to the adapter with the engine's single-use
# authorization for it.
sub _execute_governed {
    my ( $self, $method, $subject, $preflighted ) = @_;
    $self->assert_domain_identity;
    $self->_ensure_write_context;
    $self->preflight_write($subject)
      unless $preflighted || $method eq 'execute_transaction';
    Selecto::Telemetry->validated_shape('detail')
      if $Selecto::Telemetry::ACTIVE;
    local $self->{adapter}{_selecto_scopes}  = $self->{scope};
    local $self->{adapter}{_selecto_context} = {
        %{ $self->{write_context} // {} },
        %{ $self->{context}       // {} },
        ( map { $_ => $self->{scope}{$_} } keys %{ $self->{scope} // {} } ),
    };
    return $self->{adapter}
      ->$method( $subject, Selecto::Write::Authorization->_issue($subject) )
      unless $self->{telemetry} || $Selecto::Telemetry::SCOPE;
    my $op = eval { uc( $subject->operation ) } // 'OTHER';
    return $self->_telemetry_dispatch(
        $op,
        sub {
            $self->{adapter}->$method( $subject,
                Selecto::Write::Authorization->_issue($subject) );
        }
    );
}

# Capability discovery belongs to real dispatch, not adapter-neutral domain
# governance/portable compilation. Admit the write before invoking a provider.
sub preflight_write {
    return Selecto::DieScope::selecto(
        \&preflight_write,
        [
                 ref( $_[0] )
              && $_[0]{adapter}
              && exists( $_[0]{adapter}{dbh} ) ? $_[0]{adapter}{dbh} : ()
        ],
        @_
    ) if $SIG{__DIE__};
    my ( $self, $write ) = @_;
    return Selecto::Write::Capabilities->preflight( $self->{adapter}, $write );
}

sub _rules_transaction {
    my ( $self, $work ) = @_;
    Selecto::Error->throw( 'required_data_rule_pending',
        'adapter cannot protect stored candidates' )
      unless $self->{adapter}->can('execute_transaction');
    my $protected_work = $work;
    my $request        = bless {
        work => sub {
            Selecto::DataRules->_with_proof_budget( $protected_work,
                limits => $self->{limits} );
        }
      },
      'Selecto::Write::Transaction';
    return $self->_execute_governed( execute_transaction => $request );
}

sub execute_batch {
    my $self = shift;
    return $self->_attempt_operation( '_execute_batch_operation', @_ );
}

sub _execute_batch_operation {
    my ( $self, $batch, @options ) = @_;
    $self->assert_domain_identity;
    Selecto::Write::Capabilities->requirements($batch);
    Selecto::Error->throw( 'invalid_write',
        'execute_batch requires a Selecto::Write::Batch' )
      unless blessed($batch) && $batch->isa('Selecto::Write::Batch');
    my $engines  = $self->_batch_engines( $batch, \@options );
    my $commands = $batch->commands;
    my @work = map { $engines->[$_]->_accepted_command_work( $commands->[$_] ) }
      0 .. $#$commands;
    return Selecto::Write::FieldValidators->with_budget(
        sub {
            return Selecto::DataRules->_with_proof_budget(
                sub { $self->_execute_batch( $batch, $engines ) },
                accepted_work => \@work,
                limits        => $self->{limits}
            );
        },
        limits => $self->{limits}
    );
}

sub _batch_engines {
    my ( $self, $batch, $options ) = @_;
    $self->_ensure_write_context;
    Selecto::Error->throw( 'invalid_write',
        'batch options require key/value pairs' )
      if @$options % 2;
    return [ map { $self } @{ $batch->commands } ] unless @$options;
    Selecto::Error->throw( 'invalid_write',
        'batch accepts only one trusted engines option' )
      unless @$options == 2
      && !defined( reftype( $options->[0] ) )
      && defined( $options->[0] )
      && $options->[0] eq 'engines';
    my $engines = $options->[1];
    Selecto::Error->throw( 'invalid_write',
        'batch engines must match every command' )
      unless ref($engines) eq 'ARRAY' && @$engines == @{ $batch->commands };
    Selecto::OperationBudget->new(
        limits => $self->{limits},
        code   => 'invalid_write'
      )
      ->consume_count( 'max_expression_nodes', scalar(@$engines),
        label => 'configured batch engines' );
    my $context = $_JSON_CANONICAL->encode( $self->{write_context} );

    for my $index ( 0 .. $#$engines ) {
        my $engine = $engines->[$index];
        Selecto::Error->throw( 'invalid_write',
            'batch requires genuinely configured engines' )
          unless ref($engine) eq 'Selecto::Engine'
          && $CONFIGURED_DOMAIN{$engine};
        $engine->assert_domain_identity;
        $engine->_ensure_write_context;
        Selecto::Error->throw( 'invalid_write',
            'batch engines must use the identical adapter' )
          unless refaddr( $engine->{adapter} ) == refaddr( $self->{adapter} );
        Selecto::Error->throw( 'tenant_mismatch',
            'batch engines must agree on trusted write context' )
          unless $_JSON_CANONICAL->encode( $engine->{write_context} ) eq
          $context;
    }
    return [@$engines];
}

sub _execute_batch {
    my ( $self, $batch, $engines ) = @_;
    Selecto::Error->throw( 'invalid_write',
        'execute_batch requires a Selecto::Write::Batch' )
      unless blessed($batch) && $batch->isa('Selecto::Write::Batch');
    my @input =
      map { Selecto::WriteRules->literal_input($_) } @{ $batch->commands };
    my @accepted_input =
      map { Selecto::Write::PortableCommand->_accepted_input($_) }
      @{ $batch->commands };
    $engines //= [ map { $self } @{ $batch->commands } ];
    my $original = $batch->commands;
    my @commands = map { $engines->[$_]->governed_write( $original->[$_] ) }
      0 .. $#$original;
    @commands = map {
        Selecto::WriteRules->prepare_submitted(
            $engines->[$_], $commands[$_],
            input          => $input[$_],
            accepted_input => $accepted_input[$_]
        )
    } 0 .. $#commands;
    my $prepared = Selecto::Write::Batch->new(@commands);
    $self->preflight_write($prepared);
    my @owned_deletes;
    for my $i ( 0 .. $#commands ) {
        next unless $commands[$i]->operation eq 'delete';
        my $g =
          ( $engines->[$i]->domain->_writes_view // {} )->{owned_delete_guards};
        push @owned_deletes, [ $i, $g ] if ref($g) eq 'HASH' && keys %$g;
    }
    my $has_stored = grep {
        Selecto::WriteRules->has_stored_rules( $engines->[$_]->domain,
            $commands[$_]->operation )
    } 0 .. $#commands;
    return $self->_dispatch_batch( $prepared, $engines )
      unless $has_stored || @owned_deletes;
    if ( !$has_stored && @owned_deletes ) {
        return $self->_rules_transaction(
            sub {
                for my $od (@owned_deletes) {
                    my ( $i, $g ) = @$od;
                    $engines->[$i]
                      ->_enforce_v3_owned_delete_guards( $commands[$i], $g );
                }
                return $self->_dispatch_batch( $prepared, $engines );
            }
        );
    }
    return $self->_rules_transaction(
        sub {
           # Stored UPDATE/DELETE deltas may overlap or depend on earlier
           # mutations; they need a prospective whole-plan provider. Protected
           # UPSERTs project their own native branch and the adapter proves each
           # one independent of every other command before the first DML.
           # Protected INSERTs keep their insert-only batches.
            my $upserts = $self->{adapter}->can('rule_upsert_validate_plan');
            my ( $protected_insert, $other_delta );
            for my $index ( 0 .. $#commands ) {
                my $operation = $commands[$index]->operation;
                my $stored    = Selecto::WriteRules->has_stored_rules(
                    $engines->[$index]->domain, $operation );
                Selecto::Error->throw( 'required_data_rule_pending',
'protected stored batch deltas require a whole-plan candidate provider'
                  )
                  if $operation ne 'insert'
                  && (
                      $stored
                    ? $operation ne 'upsert' || !$upserts
                    : !$upserts
                  );
                $protected_insert ||= $stored  && $operation eq 'insert';
                $other_delta      ||= !$stored && $operation ne 'insert';
            }
            Selecto::Error->throw( 'required_data_rule_pending',
'protected stored batch deltas require a whole-plan candidate provider'
            ) if $protected_insert && $other_delta;
            for my $od (@owned_deletes) {
                my ( $i, $g ) = @$od;
                $engines->[$i]
                  ->_enforce_v3_owned_delete_guards( $commands[$i], $g );
            }
            my $admitted = Selecto::WriteRules->_with_stored_failure_deferral(
                sub {
                    my @admitted = map {
                        Selecto::WriteRules->govern( $engines->[$_],
                            $commands[$_], input_prepared => 1 )
                    } 0 .. $#commands;
                    return Selecto::Write::Batch->new(@admitted);
                }
            );
            return $self->_dispatch_batch( $admitted, $engines );
        }
    );
}

# SQL executes the whole batch in one transaction. Carry the configured
# engines only for this exact batch, so each update uses its own domain
# and a nested batch cannot inherit another command's checks.
sub _dispatch_batch {
    my ( $self, $batch, $engines ) = @_;
    my $commands = $batch->commands;
    my @checks = map {
             $commands->[$_]->operation eq 'update'
          && $engines->[$_]->_has_v3_required_filters
          ? $engines->[$_]
          : undef
    } 0 .. $#$commands;
    local $self->{adapter}{_selecto_batch_checks} =
      { refaddr($batch) => \@checks };
    return $self->_execute_governed( execute_batch => $batch );
}

sub preview_graph {
    my $self = shift;
    return $self->_attempt_operation( '_preview_graph_operation', @_ );
}

sub _preview_graph_operation {
    my ( $self, $graph ) = @_;
    return Selecto::Write::FieldValidators->with_budget(
        sub {
            return Selecto::DataRules->_with_proof_budget(
                sub {
                    $self->assert_domain_identity;
                    Selecto::Write::Capabilities->requirements($graph);
                    require Selecto::Action::Graph;
                    return Selecto::Action::Graph->preview( $self, $graph );
                },
                limits => $self->{limits}
            );
        },
        limits => $self->{limits}
    );
}

sub execute_graph {
    my $self = shift;
    return $self->_attempt_operation( '_execute_graph_operation', @_ );
}

sub _execute_graph_operation {
    my ( $self, $graph ) = @_;
    return Selecto::Write::FieldValidators->with_budget(
        sub {
            return Selecto::DataRules->_with_proof_budget(
                sub { $self->_execute_graph($graph) },
                limits => $self->{limits} );
        },
        limits => $self->{limits}
    );
}

sub _execute_graph {
    my ( $self, $graph ) = @_;
    $self->assert_domain_identity;
    Selecto::Write::Capabilities->requirements($graph);
    my ( $prepared, $contexts ) = $self->_prepared_graph($graph);
    $self->preflight_write($prepared);

    # The root row of a child delta, when it is written and has no stored
    # rules of its own: its collections are checked again after the write.
    my $root = $prepared->{nodes}[0];
    my $delta_root =
         $prepared->{_requires_rules}
      && Selecto::Write::Graph::_is_update_delta($graph)
      && !$root->{reference_only}
      && $root->{command}->operation eq 'update'
      && !Selecto::WriteRules->has_stored_rules( $self->{domain}, 'update' )
      ? {}
      : undef;
    my $has_v3_rf = $self->_has_v3_required_filters();
    my @transition_nodes;
    for my $n ( @{ $prepared->{nodes} // [] } ) {
        next
          if $n->{reference_only}
          || ( $n->{command}->operation ne 'update'
            && $n->{command}->operation ne 'upsert' );
        my $ctx   = $contexts->{ $n->{id} } or next;
        my $trans = ( $ctx->{writes} // {} )->{transitions};
        next unless ref($trans) eq 'HASH' && keys %$trans;
        next
          unless grep { exists $trans->{$_} }
          keys %{ $n->{command}->assignments // {} };
        push @transition_nodes, [ $n, $ctx, $trans ];
    }
    my %written_child_tables;
    if ($has_v3_rf) {
        for my $n ( @{ $prepared->{nodes} // [] } ) {
            next if $n->{id} eq $root->{id};
            my $ctx = $contexts->{ $n->{id} } or next;
            my $sn  = $ctx->{domain}->name;
            $written_child_tables{$sn} = 1 if defined $sn && $sn ne '';
        }
        for my $os ( @{ $prepared->{owned_sets} // [] } ) {
            my $rels = ( $self->{domain}->_writes_view // {} )->{relationships}
              // {};
            my $rspec = $rels->{ $os->{relationship} };
            $written_child_tables{ $rspec->{schema} } = 1
              if ref($rspec) eq 'HASH' && defined $rspec->{schema};
        }
    }
    my $work = sub {
        my $rf_pks =
            $has_v3_rf
          ? $self->_enforce_v3_required_filters_pre( $root->{command} )
          : undef;
        $self->adapter->_protect_collection_candidates( $self, $prepared, $contexts )
          if $prepared->{_requires_collection_flags}
          && $self->adapter->can('_protect_collection_candidates');
        $prepared =
          Selecto::WriteRules->admit_graph( $self, $prepared, $contexts,
            delta_root => $delta_root )
          if $prepared->{_requires_rules};
        for my $tn (@transition_nodes) {
            my ( $n, $ctx, $trans ) = @$tn;
            my $eng =
                $n->{id} eq $root->{id}
              ? $self
              : $self->_graph_engine( $ctx->{domain} );
            $eng->_enforce_v3_transitions( $n->{command}, $trans );
        }
        if (   $has_v3_rf
            && $root->{command}->operation eq 'insert'
            && ( $self->{adapter}->write_capabilities // {} )->{returning} )
        {
            my $cur_ret = $root->{command}->metadata->{returning};
            my %has_ret =
              ref($cur_ret) eq 'ARRAY' ? map { ( $_ => 1 ) } @$cur_ret : ();
            my @missing_pks = grep {
                !defined( $root->{command}->assignments->{$_} ) && !$has_ret{$_}
            } @{ $self->{domain}->primary_keys };
            if (@missing_pks) {
                my @new_ret = (
                    ( ref($cur_ret) eq 'ARRAY' ? @$cur_ret : () ),
                    @missing_pks
                );
                $root->{command} = $root->{command}->with_metadata(
                    {
                        %{ $root->{command}->metadata // {} },
                        returning => \@new_ret
                    }
                );
            }
        }
        my $result = $self->_execute_governed( execute_graph => $prepared );
        Selecto::WriteRules->recheck_delta_root( $self, $contexts,
            $root->{id}, $delta_root, $result )
          if $delta_root;
        if ( $has_v3_rf && $root->{command}->operation ne 'delete' ) {
            my $root_res = $result
              && $result->can('node') ? $result->node( $root->{id} ) : undef;
            $self->_enforce_v3_required_filters_post(
                $root->{command}, $root_res, $rf_pks, \%written_child_tables,
                $result->{_selecto_root_raw_values}
            );
        }
        return $result;
    };
    my @accepted = map {
        $self->_accepted_command_work( $_->{command},
            $contexts->{ $_->{id} }{domain} )
    } @{ $graph->nodes };
    return Selecto::DataRules->_with_proof_budget(
        sub {
            return $self->_rules_transaction($work)
              if $prepared->{_requires_rules}
              || $has_v3_rf
              || @transition_nodes;
            return $work->();
        },
        accepted_work => \@accepted,
        limits        => $self->{limits}
    );
}

sub _prepared_graph {
    my ( $self, $graph, %options ) = @_;
    return Selecto::Write::FieldValidators->with_budget(
        sub { $self->_prepare_graph( $graph, %options ) },
        limits => $self->{limits} );
}

sub _prepare_graph {
    my ( $self, $graph, %options ) = @_;
    Selecto::Error->throw( 'invalid_write_graph',
        'execute_graph requires a Selecto::Write::Graph' )
      unless blessed($graph) && $graph->isa('Selecto::Write::Graph');
    my $accepted_inputs =
      Selecto::Write::PortableCommand->_accepted_graph_inputs($graph);
    my @nodes = @{ $graph->nodes };
    _require_guard_tenant( $self, $_->{command} )
      for @nodes > 1 || @{ $graph->owned_sets } ? @nodes : ();
    my $root_limit =
      _command_limit( $self->_without_own_tenant( $nodes[0]{command} ) );

    # The constructor materializes downstream keys for execution, but result
    # policy governs only the caller's public returning intent. Re-derive the
    # internal keys after every node has passed its actual domain policy.
    for my $node (@nodes) {
        my $metadata  = $node->{command}->metadata;
        my $returning = $graph->public_returning( $node->{id} );
        if ( defined $returning ) { $metadata->{returning} = $returning }
        else                      { delete $metadata->{returning} }
        $node->{command} = $node->{command}->with_metadata($metadata);
    }
    my %submitted         = map { $_->{id} => $_->{command} } @nodes;
    my $relationship_work = Selecto::OperationBudget->new(
        limits => $self->{limits},
        code   => 'invalid_write_graph'
    );
    my %rule_inputs = map {
        ( $_->{id} => Selecto::WriteRules->literal_input( $_->{command} ) )
    } @nodes;
    $nodes[0]{command} =
      $self->_govern_graph_root( $nodes[0] );
    my $writes   = _checked_writes( $self->{domain}->_writes_view );
    my %contexts = (
        $nodes[0]{id} => {
            table         => $self->{domain}->table,
            primary_key   => $self->{domain}->primary_key,
            fields        => $self->{domain}->fields,
            fields_known  => 1,
            writes        => $writes,
            relationships => $writes->{relationships},
            tenant_scope  => $self->{domain}->_write_limit_scope,
            domain        => $self->{domain},
            rule_input    => $rule_inputs{ $nodes[0]{id} },
            operation     => $nodes[0]{command}->operation,
            limit         => $root_limit,
            tenant_held   => $self->_has_tenant_column,
            tenanted      => $self->_has_tenant_column,
        }
    );
    my $root_scope = $self->{domain}->_write_limit_scope;
    my $tenants =
      $self->_trusted_tenant_sets( $self->_host_required_predicate );
    my $govern = sub {
        my ($node)   = @_;
        my $bindings = $node->{bindings};
        my %limits   = map { ( Scalar::Util::refaddr($_) => $_ ) }
          grep { defined }
          map  { exists $contexts{$_} ? $contexts{$_}{limit} : undef }
          map  { $_->{from} } @$bindings;
        my $limit =
          @$bindings
          ? Selecto::QueryEnforcement::combine( @limits{ sort keys %limits } )
          : _command_limit( $submitted{ $node->{id} } );
        local $self->{_graph_limit} = @$bindings ? $limit : undef;
        ( $contexts{ $node->{id} }, $node->{command} ) =
          $self->_validate_graph_node( $node, \%contexts, $root_scope,
            $self->_graph_tenant_sets($tenants),
            $graph->owned_sets, $relationship_work );

        # What the host requires of this node holds for what is below it too.
        $contexts{ $node->{id} }{limit} =
          @$bindings
          ? Selecto::QueryEnforcement::combine( $limit,
            _command_limit( $submitted{ $node->{id} } ) )
          : $limit;
        $contexts{ $node->{id} }{rule_input} = $rule_inputs{ $node->{id} };
    };
    $govern->($_) for @nodes[ 1 .. $#nodes ];
    _check_row_bounds( \@nodes, \%contexts, $graph->owned_sets );
    for my $node ( $options{submitted_prepared} ? () : @nodes ) {
        next if $node->{reference_only};
        my $engine = $self->_graph_engine( $contexts{ $node->{id} }{domain} );
        my $normalized = Selecto::WriteRules->_prepare_submitted(
            $engine, $node->{command},
            input          => $rule_inputs{ $node->{id} },
            accepted_input => $accepted_inputs->{ $node->{id} }
        );
        next if refaddr($normalized) == refaddr( $node->{command} );

        # Rebuild from submitted scope, not previously derived pre-image guards.
        $node->{command} = $submitted{ $node->{id} }
          ->with_assignments( $normalized->assignments );
        if ( $node->{id} eq $nodes[0]{id} ) {
            $node->{command} = $self->_govern_graph_root($node);
        }
        else {
            $govern->($node);
        }
    }
    my $prepared = Selecto::Write::Graph->new(
        nodes      => \@nodes,
        owned_sets => $graph->owned_sets,
        metadata   => $graph->metadata
    );
    my $sets =
      $self->_govern_owned_sets( $graph->owned_sets, $prepared->{nodes},
        \%contexts, $relationship_work, $tenants );
    _mark_graph_bound( $prepared->{nodes}, $sets );
    $prepared->{_governed_owned_sets} = $sets;
    _return_checked_keys( $prepared, \%contexts );
    $prepared->{_reference_domains} =
      { map { ( $_ => $contexts{$_}{domain} ) } keys %contexts };
    $prepared->{_requires_rules} = scalar(
        grep {
            $contexts{ $_->{id} }{domain}
              && Selecto::WriteRules->has_stored_rules(
                $contexts{ $_->{id} }{domain},
                $_->{command}->operation )
        } @nodes
    );
    $prepared->{_requires_collection_flags} = scalar grep {
        Selecto::Write::Policy->has_collection_flags(
            $contexts{$_}{relationships} )
    } keys %contexts;
    $prepared->{_requires_rules} ||= $prepared->{_requires_collection_flags};
    for my $set ( @{ $graph->owned_sets } ) {
        my $edge =
          $contexts{ $set->{parent} }{relationships}{ $set->{relationship} };
        $prepared->{_requires_rules} ||= Selecto::WriteRules->has_stored_rules(
            _native_relationship_domain( $edge->{domain}, $contexts{ $set->{parent} }{domain} ), 'delete' );
    }
    return ( $prepared, \%contexts );
}

# max_rows and max_mutations of the relationships that the nodes are written through. A
# new parent and an owned set name every row of the parent.
sub _check_row_bounds {
    my ( $nodes, $contexts, $sets ) = @_;
    my %group;
    for my $node (@$nodes) {
        my $from = ( $node->{bindings}[0] // next )->{from};
        push @{ $group{$from}{$_} },
          { operation => $node->{command}->operation }
          for @{ $contexts->{ $node->{id} }{through} // [] };
    }
    my %all =
      map { ( "$_->{parent}/$_->{relationship}" => 1 ) } @{ $sets // [] };
    for my $from ( sort keys %group ) {
        for my $name ( sort keys %{ $group{$from} } ) {
            Selecto::Write::Limits->check_row_bounds(
                $contexts->{$from}{relationships}{$name},
                $group{$from}{$name},
                $all{"$from/$name"}
                  || ( $contexts->{$from}{operation} // '' ) eq 'insert',
                sub {
                    Selecto::Error->throw( 'invalid_graph', $_[0],
                        { relationship => $name, %{ $_[1] // {} } } );
                }
            );
        }
    }
    return;
}

# A child that its association limits is read again by its key once it is stored, so
# its write returns the key; so does its parent the values that an owned set
# compares. The result shows neither unless the caller asked for it.
sub _return_checked_keys {
    my ( $graph, $contexts ) = @_;
    my %nodes = map { ( $_->{id} => $_ ) } @{ $graph->{nodes} };
    my %owned_identities;
    for my $set ( @{ $graph->{_governed_owned_sets} // [] } ) {
        for my $nid ( @{ $set->{nodes} // [] } ) {
            $owned_identities{$nid}{$_} = 1
              for @{ $set->{identity_fields} // [] };
        }
    }
    my $add = sub {
        my ( $node, @fields ) = @_;
        my $metadata = $node->{command}->metadata;
        my %returned = map { ( $_ => 1 ) } @{ $metadata->{returning} // [] };
        for my $field ( grep { !$returned{$_}++ } @fields ) {
            push @{ $metadata->{returning} }, $field;
            $graph->{_compared}{ $node->{id} }{$field} = 1
              unless $owned_identities{ $node->{id} }{$field};
        }
        $node->{command} = $node->{command}->with_metadata($metadata);
    };
    for my $node ( @{ $graph->{nodes} } ) {
        next
          if $node->{reference_only} || $node->{command}->operation eq 'delete';
        $add->( $node, @{ $contexts->{ $node->{id} }{domain}->primary_keys } )
          if Selecto::SQL::_checks_association($node);
    }
    for my $node ( @{ $graph->{nodes} } ) {
        $add->( $nodes{ $_->{from} }, $_->{key} )
          for Selecto::Write::ParentTenant->of( $node->{command} );
    }
    for my $set ( @{ $graph->{_governed_owned_sets} } ) {
        $add->(
            $nodes{ $set->{parent} },
            map { $_->{key} } @{ $set->{limits}{comparisons} }
        ) if $set->{limits} && @{ $set->{limits}{comparisons} };
        $add->(
            $nodes{ $set->{parent} },
            map { $_->{key} } @{ $set->{tenants} }
        );
    }
    return;
}

# Items 33/33a: when any node of a graph is under a bound scope (engine
# tenant, trusted pin, host scope: a post-image scope; or query
# enforcement), every node and every owned-set cleanup is marked bound, so a
# descendant delete or update runs the bound-scope target contract even when
# its own table has no tenant column (child rows, join tables, depth-2
# grandchildren). Marking all nodes, not only the bound node's descendants,
# fails closed. Set only here, after governance; never taken from a caller.
sub _mark_graph_bound {
    my ( $nodes, $sets ) = @_;
    my $bound = grep {
        blessed( $_->{command}->metadata->{__selecto_post_image_scope} )
          || defined( $_->{command}->query_enforcement )
    } @$nodes;
    for my $node (@$nodes) {
        my %metadata = %{ $node->{command}->metadata };
        delete $metadata{__selecto_graph_bound};
        $metadata{__selecto_graph_bound} = 1 if $bound;
        $node->{command} = $node->{command}->with_metadata( \%metadata );
    }
    for my $set ( @{ $sets // [] } ) {
        next unless blessed( $set->{cleanup} );
        my %metadata = %{ $set->{cleanup}->metadata };
        delete $metadata{__selecto_graph_bound};
        $metadata{__selecto_graph_bound} = 1 if $bound;
        $set->{cleanup} = $set->{cleanup}->with_metadata( \%metadata );
    }
    return;
}

sub _govern_owned_sets {
    my ( $self, $sets, $nodes, $contexts, $relationship_work, $tenants ) = @_;
    return [] unless @$sets;
    my %nodes    = map { ( $_->{id}         => $_ ) } @$nodes;
    my %position = map { ( $nodes->[$_]{id} => $_ ) } 0 .. $#$nodes;
    my %physical;
    my @prepared;
    for my $set (@$sets) {
        my $parent = $contexts->{ $set->{parent} };
        my $edge   = $parent->{relationships}{ $set->{relationship} };
        my $policy = _relationship_policy( $edge, $relationship_work );
        Selecto::Write::Limits->refuse_unreadable_bounds($edge);
        Selecto::Error->throw( 'write_relation_mismatch',
            'owned sync requires a declared writable relationship' )
          unless $policy->{writable} && ref( $edge->{domain} ) eq 'HASH';
        Selecto::Error->throw( 'write_operation_not_enabled',
            'relationship does not grant owned sync cleanup' )
          unless $policy->{owned_sync}
          || ( $set->{reject_missing}
            && ( $edge->{omission} // '' ) eq 'reject_missing' );
        my $child      = _native_relationship_domain( $edge->{domain}, $parent->{domain} );
        my $parent_key = $edge->{parent_key} // $parent->{primary_key};
        my $child_key  = $edge->{child_key}  // $edge->{foreign_key};
        my $identity   = $edge->{identity_fields};
        my %identity;
        Selecto::Error->throw( 'invalid_domain',
'owned sync requires exact declared stored identity and binding keys'
          )
          unless defined($parent_key)
          && exists( $parent->{fields}{$parent_key} )
          && ref(
            $parent->{domain}->_field_metadata_view($parent_key)->{computed} )
          ne 'HASH'
          && defined($child_key)
          && exists( $child->fields->{$child_key} )
          && ref( $child->_field_metadata_view($child_key)->{computed} ) ne
          'HASH'
          && ref($identity) eq 'ARRAY'
          && @$identity
          && !grep {
                !defined($_)
              || ref($_)
              || $identity{$_}++
              || !exists( $child->fields->{$_} )
              || ref( $child->_field_metadata_view($_)->{computed} ) eq 'HASH'
          } @$identity;
        $self->_require_own_parent_key( $parent, $parent_key, $edge,
            relationship => $set->{relationship} );
        Selecto::Error->throw( 'invalid_write_graph',
            'owned set duplicates a physical relationship' )
          if $physical{
            join( '/', $set->{parent}, $child->table, $parent_key, $child_key )
          }++;
        Selecto::Error->throw( 'invalid_write_graph',
            'owned sync parent must affect exactly one row' )
          unless defined( $nodes{ $set->{parent} }{command}->expected_count )
          && $nodes{ $set->{parent} }{command}->expected_count == 1
          && $nodes{ $set->{parent} }{command}->operation ne 'delete';
        my %members = map { ( $_ => 1 ) } @{ $set->{nodes} };
        for my $node (@$nodes) {
            $relationship_work->consume_count( 'max_expression_nodes', 1,
                label => 'owned relationship work' )
              if $relationship_work;
            my @matches = grep {
                     $_->{from} eq $set->{parent}
                  && $_->{field} eq $child_key
                  && $_->{key} eq $parent_key
            } @{ $node->{bindings} };
            next
              unless $members{ $node->{id} }
              || ( @matches && $node->{command}->relation eq $child->table );
            Selecto::Error->throw( 'invalid_write_graph',
'owned set must include every row on its exact relationship edge'
              )
              unless $members{ $node->{id} }
              && @matches == 1
              && @{ $node->{bindings} } == 1
              && $node->{command}->relation eq $child->table
              && defined( $node->{command}->expected_count )
              && $node->{command}->expected_count == 1;
            my $metadata = $node->{command}->metadata;
            $metadata->{returning} =
              [ @{ $metadata->{returning} // [] }, @$identity ];
            my %seen;
            $metadata->{returning} =
              [ grep { !$seen{$_}++ } @{ $metadata->{returning} } ];
            $node->{command} = $node->{command}->with_metadata($metadata);
        }
        my $root_metadata = $nodes{ $set->{parent} }{command}->metadata;
        $root_metadata->{returning} =
          [ @{ $root_metadata->{returning} // [] }, $parent_key ];
        my %returned;
        $root_metadata->{returning} =
          [ grep { !$returned{$_}++ } @{ $root_metadata->{returning} } ];
        $nodes{ $set->{parent} }{command} =
          $nodes{ $set->{parent} }{command}->with_metadata($root_metadata);

        # Cleanup deletes only rows the root's tenant boundary admits.
        local $self->{_graph_limit} = $contexts->{ $set->{parent} }{limit};
        my $child_engine = $self->_graph_engine($child);

        # Cleanup is limited to owned rows. Its exact parent key is supplied
        # from the root's actual RETURNING result during graph execution; this
        # necessary ownership condition survives alongside that later binding.
        # A tenant ownership key instead receives Scope's trusted equality.
        my $child_scope = $child->_write_limit_scope;

        # A row that the association leaves out is not in the set.
        my $limits =
          $self->_association_limits( $parent->{domain},
            $set->{relationship}, $child, $parent_key, $child_key,
            owned_set => $set->{relationship} );
        my $ownership_scope = Selecto::QueryEnforcement::combine(
            (
                $child_scope && $child_scope->{field} eq $child_key ? undef
                : Selecto::Expression->not_null($child_key)
            ),
            $limits
            ? _stored_limits( $limits, owned_set => $set->{relationship} )
            : undef
        );

        # The parent row and the kept rows choose what is deleted, so the
        # child's require_filter and its limit of one row do not apply.
        my $cleanup = $child_engine->_governed_write(
            Selecto::Write::Command->new(
                operation       => 'delete',
                relation        => $child->table,
                expected_count  => $set->{reject_missing} ? 0 : undef,
                scope_predicate => $ownership_scope
            ),
            _owned_set => 1
        );
        ($cleanup) = $self->_confine_child_tenants(
            $cleanup, $self->_graph_tenant_sets($tenants),
            $child,   owned_set => $set->{relationship}
        ) unless $child_scope;
        $child_engine->_require_write_tenant( $cleanup, undef,
            owned_set => $set->{relationship} );
        $child_engine->_child_tenant_held( $cleanup, [$parent],
            owned_set => $set->{relationship} );
        push @prepared,
          {
            %$set,
            parent_key      => $parent_key,
            child_key       => $child_key,
            identity_fields => [@$identity],
            cleanup         => $cleanup,
            tenants => [ $self->_parent_tenants( $parent->{domain}, $child ) ],
            ( $limits ? ( limits => $limits ) : () )
          };
    }
    return [ sort { $position{ $a->{parent} } <=> $position{ $b->{parent} } }
          @prepared ];
}

# A write command bound to this engine's domain, checked now for earlier
# feedback. Execution governs it again: this check is advice, not authority.
#
#   my $command = $engine->write_command(
#       operation => 'update', assignments => {title => 'x'},
#       filter => ['eq', 'id', 42],       # filter AST, or predicate => Selecto::Expression
#   );
sub write_command {
    my ( $self, %args ) = @_;
    my @unknown = sort grep {
        !/\A(?:operation|assignments|filter|predicate|expected_count|metadata)\z/
    } keys %args;
    Selecto::Error->throw(
        'invalid_write',
        'write_command received unsupported arguments',
        { keys => \@unknown }
    ) if @unknown;
    Selecto::Error->throw( 'invalid_write',
        'write_command takes filter or predicate, not both' )
      if exists( $args{filter} ) && exists( $args{predicate} );
    my $predicate =
      exists( $args{filter} )
      ? Selecto::Expression->from_filter_ast( $args{filter} )
      : $args{predicate};
    my $command = Selecto::Write::Command->new(
        operation   => $args{operation},
        relation    => $self->{domain}->table,
        assignments => $args{assignments} // {},
        ( defined($predicate) ? ( predicate => $predicate ) : () ),
        (
            exists( $args{expected_count} )
            ? ( expected_count => $args{expected_count} )
            : ()
        ),
        metadata => $args{metadata} // {},
    );
    return $self->_prepare_write_command($command);
}

sub _prepare_write_command {
    my ( $self, $command ) = @_;
    $self->assert_domain_identity;
    my $original_input = Selecto::WriteRules->literal_input($command);
    my $governed       = $self->governed_write($command);
    my ( $prepared, $ticket ) = Selecto::DataRules->_measure_proof_work(
        sub {
            Selecto::WriteRules->prepare_submitted( $self, $governed,
                input => $original_input );
        },
        limits => $self->{limits}
    );
    if ( refaddr($prepared) != refaddr($governed) ) {
        my $gov_assign  = $governed->assignments;
        my $prep_assign = $prepared->assignments;
        my $cmd_assign  = $command->assignments;
        my $changed     = 0;
        for my $field ( keys %$prep_assign ) {
            my $is_new = !exists( $gov_assign->{$field} );
            next unless $is_new || exists( $cmd_assign->{$field} );
            if (
                $is_new
                || Selecto::WriteRules::_changed(
                    $prep_assign->{$field},
                    $gov_assign->{$field}
                )
              )
            {
                $cmd_assign->{$field} = $prep_assign->{$field};
                $changed = 1;
            }
        }
        if ($changed) {
            $command = $command->with_assignments(
                $self->{domain}->normalize_write_assignments($cmd_assign) );
            $self->governed_write($command);
        }
    }
    my @pending =
      Selecto::WriteRules->stored_stages( $self->{domain},
        $command->operation );
    return Selecto::WriteRules->stamp_write_command(
        $self, $command,
        pending_stages => \@pending,
        measured_work  => $ticket
    );
}

sub evaluate_host_candidate {
    my ( $self, %args ) = @_;
    my @unknown =
      sort grep { !/\A(?:command|candidate|in_transaction)\z/ } keys %args;
    Selecto::Error->throw(
        'invalid_write',
        'evaluate_host_candidate received unsupported arguments',
        { keys => \@unknown }
    ) if @unknown;
    my $in_transaction = 0;
    if ( exists $args{in_transaction} ) {
        my $flag = $args{in_transaction};
        Selecto::Error->throw( 'invalid_write',
            'in_transaction must be a boolean' )
          unless defined($flag)
          && ( JSON::PP::is_bool($flag)
            || ( !ref($flag) && "$flag" =~ /\A[01]\z/ ) );
        $in_transaction = $flag ? 1 : 0;
    }
    $self->assert_domain_identity;
    my $receipt =
      Selecto::WriteRules->verify_write_command( $self, $args{command} );
    $self->governed_write( $args{command} );
    return Selecto::WriteRules->evaluate_host_candidate(
        $self,
        $args{command},
        $args{candidate},
        in_transaction => $in_transaction,
        measured_work  => $receipt->{measured_work},
    );
}

# The single path from a caller's command to the command an adapter receives:
# normalize assignments, apply the domain's tenant scope with the engine's
# trusted tenant and the domain's required predicate, then validate against
# the domain contract.
# What an updated row must still meet, as it is stored: the tenant of the engine,
# the command's scope, and every condition that the host requires, in the domain
# ($required), in the context or operation that a portable command was compiled
# with, or in the engine of a guarding query. A required condition that reads
# only fields of the domain's writes.scope.may_leave chooses rows and no more.
# What the host added to the scope of a compiled command ($added) is its scope,
# and binds as such. @bound names fields that a graph sets later.
sub _post_image_scope {
    my ( $self, $command, $required, $added, @bound ) = @_;
    my $compiled = Selecto::Write::Compiled->of($command);
    my @scope    = $compiled ? @$added : $command->scope_predicate;
    my $limit =
      $compiled
      ? _command_limit($command)
      : Selecto::QueryEnforcement::combine(
        @{ ( $command->query_enforcement // {} )->{read_limits} // [] } );
    my $added_req =
      ref( $V3_ADDED_REQUIRED{$command} ) eq 'HASH'
      ? $V3_ADDED_REQUIRED{$command}
      : undef;
    my @scope_clean = map {
        grep { !$added_req || !$added_req->{ refaddr($_) } }
          Selecto::SQL::_top_conjuncts($_)
    } grep { defined } @scope;
    my @bounds = ( @scope_clean, $self->_write_tenant_conditions );
    my %seen =
      map { ( refaddr($_) => 1 ) } Selecto::SQL::_top_conjuncts(@bounds);
    return Selecto::QueryEnforcement::combine( @bounds,
        grep { !$seen{ refaddr($_) }++ }
          $self->_staying_conditions( $command, \@bound, $required, $limit ) );
}

# The required conditions that hold a row after an update too. Where the stored
# row can only be checked by reading it again, a condition that is not on a
# tenant column is left out while the update assigns nothing that it reads.
sub _staying_conditions {
    my ( $self, $command, $bound, @required ) = @_;
    my %tenant = map { ( $_ => 1 ) } @{
        _root_tenant_fields(
            $self->{domain}->tenant_field,
            $self->{domain}->_write_limit_scope
        )
    };
    my ( @staying, @other );
    for my $condition (
        Selecto::SQL::_top_conjuncts( grep { defined } @required ) )
    {
        my @fields = Selecto::Expression->field_references($condition);
        if ( grep { $tenant{$_} } @fields ) {
            push @staying, $condition;
        }
        else { push @other, [ $condition, @fields ] }
    }
    return @staying unless @other && $command->operation eq 'update';
    my $may_leave = $self->{_may_leave}
      // { map { ( $_ => 1 ) } @{ $self->{domain}->write_may_leave } };
    my $adapter  = $self->{adapter};
    my %assigned = map { ( $_ => 1 ) } keys %{ $command->assignments }, @$bound;
    my $checked  = $adapter->can('_checks_written_rows')
      && $adapter->_checks_written_rows;

# Domain v3 exact may_leave semantics (fa7b864):
# A required filter entry is lifted ONLY if the write sets a field named in
# may_leave outside an exists, AND sets no other field of the filter not in may_leave.
    my $v3_doc =
        $self->{domain}->can('as_document')
      ? $self->{domain}->as_document
      : undef;
    if (   ref($v3_doc) eq 'HASH'
        && ref( $v3_doc->{required_filters} ) eq 'ARRAY'
        && @{ $v3_doc->{required_filters} } )
    {
        require Selecto::Domain::V3::Check;
        my $d = Selecto::Domain::V3::Check->_new_state($v3_doc);
        $d->_read();
        my $sets = $d->_given_by(undef);
        push @{ $sets->{source} }, sort keys %assigned;
        if ( ref( $self->{_v3_written_tables} ) eq 'HASH' ) {
            $sets->{$_} = ['*'] for keys %{ $self->{_v3_written_tables} };
        }
        my @leaves = sort keys %$may_leave;
        my $v3_parts =
          Selecto::Domain::V3::Check::_apart( $v3_doc->{required_filters} );
        my %dom_lifted;
        my @dom_exprs =
          map { Selecto::Expression->from_filter_ast($_) } @$v3_parts;
        my $cjson = Cpanel::JSON::XS->new->canonical(1)->allow_nonref(1);
        for my $i ( 0 .. $#$v3_parts ) {
            if ( $d->_lifted( $v3_parts->[$i], \@leaves, $sets ) ) {
                my $k = eval { $cjson->encode( $dom_exprs[$i]->to_hash ) };
                $dom_lifted{$k} = 1 if defined $k;
            }
        }
        for (@other) {
            my ( $condition, @fields ) = @$_;
            my $ck = eval { $cjson->encode( $condition->to_hash ) };
            if ( defined($ck) && $dom_lifted{$ck} ) {
                next;
            }

            # Non-domain host predicates fall back to simple may_leave check
            my $is_dom_filter = grep {
                my $ek = eval { $cjson->encode( $_->to_hash ) };
                defined($ek) && defined($ck) && $ek eq $ck
            } @dom_exprs;
            if ( !$is_dom_filter ) {
                next if @fields && !grep { !$may_leave->{$_} } @fields;
            }
            my $touches = $checked
              || grep { $assigned{$_} || $d->_sets( $sets, 'source', $_ ) }
              @fields;

            # Also check if any exists in condition touches a written table
            if ( !$touches ) {
                for my $ap (
                    Selecto::Expression->association_references($condition) )
                {
                    $touches = 1 if $d->_sets( $sets, 'source', "$ap." );
                }
            }
            push @staying, $condition if $touches;
        }
        return @staying;
    }

    for (@other) {
        my ( $condition, @fields ) = @$_;
        next if @fields && !grep { !$may_leave->{$_} } @fields;
        push @staying, $condition
          if $checked || grep { $assigned{$_} } @fields;
    }
    return @staying;
}

# The conditions that the host added to the scope of a compiled command.
sub _added_scope {
    my ( $self, $command ) = @_;
    my $compiled = Selecto::Write::Compiled->of($command) or return [];
    my %own      = map { ( refaddr($_) => 1 ) } @{ $compiled->{filters} };
    return [
        map {
            $command->operation eq 'update'
              ? Selecto::QueryEnforcement::filter_as_read( $self->{domain},
                $self->{adapter}, $_ )
              : $_
        }
        grep { !$own{ refaddr($_) } }
          Selecto::SQL::_top_conjuncts( $command->scope_predicate )
    ];
}

# $command without the metadata keys that only governance sets. A caller's copy
# of one says nothing.
sub _without_governed_metadata {
    my ($command) = @_;
    return $command
      unless grep { /\A__selecto_/ } keys %{ $command->{metadata} };
    my $metadata = $command->metadata;
    delete @{$metadata}{ grep { /\A__selecto_/ } keys %$metadata };
    return $command->with_metadata($metadata);
}

# A command compiled for a tenant runs only where something holds it to that
# tenant: the tenant of the engine, or a limit of the host ($required) that
# names exactly this one. The command cannot say it alone when its domain has no
# writes.scope.tenant.
sub _require_compiled_tenant {
    my ( $self, $command, $required, %where ) = @_;
    my $compiled = Selecto::Write::Compiled->of($command) or return;
    my $tenant   = $compiled->{tenant} // return;
    my $domain   = $self->{domain};
    %where = ( relation => $command->relation, %where );
    my @held =
      defined( $self->{scope}{tenant} )
      ? [ $self->{scope}{tenant} ]
      : grep { defined } map {
        _pin_set(
            Selecto::QueryEnforcement::combine(
                $required, _command_limit($command)
            ),
            $_
        )
      } $domain->tenant_field
      // @{ _root_tenant_fields( undef, $domain->_write_limit_scope ) };
    Selecto::Error->throw(
        'missing_tenant_scope',
        'the command was compiled for a tenant, and this engine has none: run'
          . ' it on an engine with that tenant, or with the context that'
          . ' compile returned',
        \%where
    ) unless @held && @{ $held[0] } == 1;
    Selecto::Error->throw( 'tenant_mismatch',
        'the command was compiled for another tenant', \%where )
      if "$held[0][0]" ne "$tenant";
    return;
}

sub governed_write {
    return Selecto::DieScope::selecto(
        \&governed_write,
        [
                 ref( $_[0] )
              && $_[0]{adapter}
              && exists( $_[0]{adapter}{dbh} ) ? $_[0]{adapter}{dbh} : ()
        ],
        @_
    ) if $SIG{__DIE__};
    my ( $self, $command, %details ) = @_;
    Selecto::Error->throw( 'invalid_write',
        'graph governance is derived from a graph' )
      if grep { exists $details{$_} }
      qw(graph_node bound_fields reference_only candidate_state_provider protection hydration_results _graph_node _owned_set);
    return $self->_governed_write( $command, %details );
}

# A domain whose source is read-only (Selecto::Domain->source_readonly)
# refuses every write: a root or flat write here, a graph child node in
# _validate_graph_node. Nothing has been normalised or sent by then.
sub _refuse_readonly_source {
    my ( $self, $command, %details ) = @_;
    return unless $self->{domain}->source_readonly;
    Selecto::Error->throw(
        'write_operation_not_enabled',
        'Domain source is read-only.',
        {
            relation  => $command->relation,
            operation => $command->operation,
            readonly  => JSON::PP::true,
            %details
        },
    );
}

sub _governed_write {
    my ( $self, $command, %details ) = @_;
    my $graph_node = delete $details{_graph_node};
    my $owned_set  = delete $details{_owned_set};
    $details{graph_node} = $graph_node->{id} if $graph_node;
    $self->assert_domain_identity;
    $self->_ensure_write_context;
    Selecto::Error->throw( 'invalid_write', 'write command required' )
      unless blessed($command) && $command->isa('Selecto::Write::Command');
    my $writes =
      Selecto::Domain::Loaded::_raw_read_view( $self->{domain}->_writes_view );

    if ( ref( $self->{_v3_action_writes_override} ) eq 'HASH' ) {
        $writes =
          _merge_v3_action_writes( $writes, $self->{_v3_action_writes_override},
            $self->{domain} );
    }
    Selecto::Write::Policy->flat_relationships( $writes, $command->operation )
      unless $graph_node;
    my $accepted_work = $self->_accepted_command_work($command);
    $command = $self->_without_own_tenant($command);

    # This write's tenant comparisons, each built once (see _tenant_comparison).
    local $self->{_tenant_comparisons} = [ refaddr($self), {} ];
    Selecto::OperationBudget->new(
        limits => $self->{limits},
        code   => 'invalid_write'
    )->check_tree(
        {
            assignments       => $command->{assignments},
            predicate         => $command->{predicate},
            scope_predicate   => $command->{scope_predicate},
            query_enforcement => $command->{query_enforcement}
        },
        label           => 'write',
        allowed_classes => [
            qw(Selecto::Expression Selecto::Write::Expression Selecto::QueryEnforcement)
        ]
    );

    # Command admission owns write-shape errors. Inspect the sealed trusted
    # policy only after that boundary, before normalization or any provider.
    $self->_admit_write_contract;
    $self->_refuse_readonly_source($command);
    $self->{domain}->_require_held_filters()
      if $self->{domain}->can('_require_held_filters');
    $self->{domain}->_check_write_scopes;
    Selecto::Error->throw(
        'write_relation_mismatch',
        'write relation must be the domain table',
        { relation => $command->relation, expected => $self->{domain}->table },
    ) unless $command->relation eq $self->{domain}->table;
    Selecto::Write::PortableCommand->_require_protected_upsert_host( $command,
        $self );
    my $prior_v3_defaults = $V3_DEFAULT_FILLS{$command};
    my $prior_added_req   = $V3_ADDED_REQUIRED{$command};
    $command = _without_governed_metadata($command);
    $self->_require_guard_tenant( $command, %details );
    my $added = $self->_added_scope($command);
    require Selecto::Write::HostFields;
    $command = Selecto::Write::HostFields->apply( $command, $writes,
        $self->{write_context} );
    $command = $self->_materialize_write_context($command);
    $command = $self->_normalize_write_command($command);
    $command = $self->_filters_as_read($command);
    my $required = $self->_required_as_read(
        $command->operation,
        $self->required_write_guard(
            $command->operation, %details,
            _conflict_target => $command->metadata->{conflict_target}
        )
    );
    my $trusted;
    ( $command, $trusted ) =
      $self->_apply_write_tenant( $command, $required, %details );

    # A graph child is checked once the limits of its root are in place too.
    $self->_require_write_tenant( $command, $required, %details )
      unless $self->{_graph_root};
    $self->_require_compiled_tenant( $command, $required, %details );
    $trusted = [
        Selecto::Write::Policy::_trusted_fields($trusted),
        keys %{ $writes->{host_bound_fields} // {} }
    ];

    # The tenant, the command's scope and what the host requires hold the rows
    # that an update leaves behind too; the caller's filters only choose them.
    $V3_ADDED_REQUIRED{$command} = $prior_added_req
      if ref($prior_added_req) eq 'HASH' && %$prior_added_req;
    my $post_image_scope =
      $self->_post_image_scope( $command, $required, $added );

    # The required predicate is host-authored, so it joins the scope after
    # writes.scope.tenant has checked the caller's own tenant references;
    # both boundaries then hold in the same statement.
    my $new_added_req =
      ref($prior_added_req) eq 'HASH' ? { %$prior_added_req } : {};
    if ( defined $required ) {
        my $existing = $command->scope_predicate;
        unless (
            _has_conjunct( $existing, $required )
            || (
                defined( $command->query_enforcement )
                && _has_conjunct(
                    $command->query_enforcement->host_predicate, $required
                )
            )
          )
        {
            $command = $command->with_scope_predicate(
                Selecto::QueryEnforcement::combine( $existing, $required ) );
            $new_added_req->{ refaddr($_) } = 1
              for Selecto::SQL::_top_conjuncts($required);
        }
    }
    my $references = _domain_references( $self->{domain} );
    ( $command, my @defaults ) = _with_default_choices( $references, $command );
    push @$trusted, @defaults;
    my $v3_filled_defaults;
    if ( $self->{domain}->schema_version == 3 ) {
        my $v3_defaults;
        ( $command, $v3_defaults, $v3_filled_defaults ) =
          _with_v3_column_defaults( $self->{domain}, $writes, $command,
            $prior_v3_defaults );
        push @$trusted, @{ $v3_defaults // [] };
    }

    # Refuse caller write predicates or mutation expressions reading hidden
    # or write_only columns (authored action `if` predicates stay permitted).
    if (   $self->{domain}->schema_version == 3
        && !ref( $self->{_v3_action_writes_override} )
        && $self->{domain}->can('field_is_authored_hidden') )
    {
        my %pk_set = map { ( $_ => 1 ) } @{ $self->{domain}->primary_keys };
        for my $field (
            ( grep { !$pk_set{$_} } _caller_predicate_fields($command) ),
            (
                $command->operation ne 'delete'
                ? _mutation_reference_fields( $command->assignments )
                : ()
            )
          )
        {
            Selecto::Error->throw(
                'hidden_field',
                "write cannot read hidden field $field",
                { field => $field }
            ) if $self->{domain}->field_is_authored_hidden($field);
        }
    }

   # Refuse caller write predicates, mutation expressions, or written columns
   # whose capability this caller lacks (before Write::Policy adds host guards).
    if ( $self->{domain}->can('lacked_capability') ) {
        my %pk_set      = map { ( $_ => 1 ) } @{ $self->{domain}->primary_keys };
        my %trusted_set = map { ( $_ => 1 ) } @$trusted;
        for my $field (
            ( grep { !$pk_set{$_} } _caller_predicate_fields($command) ),
            (
                $command->operation ne 'delete'
                ? _mutation_reference_fields( $command->assignments )
                : ()
            )
          )
        {
            my $cap = $self->{domain}->lacked_capability($field);
            Selecto::Error->throw(
                'hidden_field',
                "write cannot read field $field without capability $cap",
                { field => $field, capability => $cap }
            ) if defined $cap;
        }
        if ( $command->operation ne 'delete' ) {
            for my $field (
                grep { !$trusted_set{$_} }
                sort keys %{ $command->assignments // {} }
              )
            {
                my $cap =
                  $self->{domain}
                  ->lacked_capability( $field, $command->operation );
                Selecto::Error->throw(
                    'hidden_field',
                    "write cannot access field $field without capability $cap",
                    { field => $field, capability => $cap }
                ) if defined $cap;
            }
        }
    }
    # Format 1 validates identifiers before applying a returning policy.
    my $returning = $command->metadata->{returning};
    if ( $self->{domain}->isa('Selecto::Domain::Publication')
        && $self->{domain}->schema_version == 1
        && ref($returning) eq 'ARRAY' )
    {
        my $declared = _field_types( $self->{domain} );
        for my $field (@$returning) {
            next if !defined($field) || ref($field) || exists $declared->{$field};
            Selecto::Error->throw( 'unknown_field',
                'returning field is not declared', { field => $field } );
        }
    }
    $command = Selecto::Write::Policy->_apply(
        $command,
        $writes,
        _returning_fields( $self->{domain} ),
        capabilities   => $self->{capabilities},
        trusted_field  => $trusted,
        filtered       => $owned_set,
        any_count      => $owned_set,
        reference_only => $graph_node && $graph_node->{reference_only}
    );
    $self->_validate_write_command(
        $command,
        trusted_field  => $trusted,
        reference_only => $graph_node && $graph_node->{reference_only}
    );
    $self->_require_tenant_column( $command, %details );
    $self->_check_required_tenant_assignment( $command, $required, %details );
    $command = $self->_keep_stored_tenant( $command, %details );

    # Adapter bounded-write preflight must use the governing domain identity,
    # never a key supplied by the caller's command metadata.
    $command = $command->with_metadata(
        {
            %{ $command->metadata },
            __selecto_primary_key => $self->{domain}->primary_key,
            $self->_tenant_fields_metadata,
            (
                defined($post_image_scope)
                ? ( __selecto_post_image_scope => $post_image_scope )
                : ()
            ),

            __selecto_self_references =>
              _self_reference_fields( _domain_references( $self->{domain} ) ),

            # Command construction copies metadata, so the shared memo is
            # never handed out.
            __selecto_insert_types => _field_types( $self->{domain} ),
            __selecto_limits       => $self->{limits},
            __selecto_write_limit  => $self->{limits}->get('max_action_targets')
        }
    );

    # Set on every governed command, replacing any a caller supplied.
    my $guards = _foreign_key_guards(
        $references,
        $command,
        $self->_reference_tenant_sets(
            $self->_trusted_tenant_sets($required), $required
        ),
        $self->_reference_limit(
            Selecto::QueryEnforcement::combine(
                $required, _command_limit($command)
            )
        ),
        engine_scopes => $self->{scope},
        %details,
    );
    $self->_require_parent_choices( $guards, %details );
    $command = $command->with_foreign_key_guards($guards);
    require Selecto::RowRevision;
    $command = Selecto::RowRevision->govern( $command, $writes,
        $self->{domain}->primary_key, $self->{domain}->schema_version );
    $command = $command->with_metadata(
        {
            %{ $command->metadata },
            __selecto_unique_keys =>
              $self->{domain}->_writes_view->{unique_keys} // {}
        }
    );
    my $governed = $self->_retain_command_work( $command, $accepted_work );
    $V3_DEFAULT_FILLS{$governed} = $v3_filled_defaults
      if ref($v3_filled_defaults) eq 'HASH' && %$v3_filled_defaults;
    $V3_ADDED_REQUIRED{$governed} = $new_added_req
      if ref($new_added_req) eq 'HASH' && %$new_added_req;
    return $governed;
}

# An update or delete with the times in its filter, its host scope and its
# evidence as a read of this engine compares them.
sub _filters_as_read {
    my ( $self, $command ) = @_;
    return $command unless $command->operation =~ /\A(?:update|delete)\z/;
    my ( $domain, $adapter ) = @{$self}{qw(domain adapter)};
    my %read;
    for my $part (qw(predicate scope_predicate)) {
        my $filter = $command->$part // next;
        my $read =
          Selecto::QueryEnforcement::filter_as_read( $domain, $adapter,
            $filter );
        $read{$part} = $read if refaddr($read) != refaddr($filter);
    }
    return %read ? $command->_with(%read) : $command;
}

# The same for the host's required predicate.
sub _required_as_read {
    my ( $self, $operation, $required ) = @_;
    return $required
      unless defined($required) && $operation =~ /\A(?:update|delete)\z/;
    return Selecto::QueryEnforcement::filter_as_read( $self->{domain},
        $self->{adapter}, $required );
}

# Every required predicate guards engine writes, beyond the shared protocol's
# earlier rule that required predicates are read scopes. Returns the domain's
# required predicate (undef when it has none) after refusing what it cannot
# guard: a predicate that reaches into an association has no portable write
# form, so every write on the domain fails closed; and an upsert conflict can
# resolve to a row outside the predicate, so upsert is refused. Updates and
# deletes then match only rows inside the predicate, and the adapter checks
# insert candidates against it before the transaction opens.
sub required_write_guard {
    my ( $self, $operation, %details ) = @_;
    my $target   = delete $details{_conflict_target};
    my $required = $self->_host_required_predicate;
    return undef unless defined $required;
    my $relation = $self->{domain}->table;
    my @paths    = _association_paths($required);
    Selecto::Error->throw(
        'query_rule_unsupported_field',
        'association fields are not portable write guards',
        { relation => $relation, fields => \@paths, %details },
    ) if @paths;
    if (   ( $operation // '' ) eq 'upsert'
        && !$self->_only_names_second_tenant( $required, $target ) )
    {
        if ( !$self->{domain}{_host_required_predicate}
            && $self->_has_v3_required_filters )
        {
            my $none;
            return $none;
        }
        Selecto::Error->throw(
            'query_enforcement_unsupported_operation',
            'upsert is not supported on a domain with a required predicate',
            { relation => $relation, %details },
        );
    }
    return $required;
}

# Whether the predicate only says which value the second tenant column has, and an
# upsert resolves its conflicts on that column: the row that it finds then has the
# value of the new row, which is checked. The adapter checks this once more
# (Selecto::SQL, _refuse_unbounded_scoped_upsert).
sub _only_names_second_tenant {
    my ( $self, $required, $target ) = @_;
    my $scope = $self->{domain}->_write_limit_scope // return 0;
    my ( $first, $second ) = ( $self->{domain}->tenant_field, $scope->{field} );
    return 0
      unless defined($first)
      && $first ne $second
      && ref($target) eq 'ARRAY'
      && grep { defined($_) && !ref($_) && $_ eq $second } @$target;
    return !grep { $_->kind ne 'eq' || !_is_tenant_comparison( $_, $second ) }
      _conjuncts($required);
}

# The host-authored write boundary: the domain's required predicate ANDed
# with the trusted write context's required filters.
sub _host_required_predicate {
    my ($self) = @_;

# A batch member is held to the domain of the engine that runs the batch too.
# Complex Domain v3 required_filters (associations, exists, computed columns)
# cannot be pushed directly into flat SQL UPDATE/DELETE WHERE clauses and are
# enforced transactionally via Selecto::Query in _enforce_v3_required_filters_*.
    my $raw_req = $self->{domain}->required_predicate;
    my $required;
    if ( defined $raw_req ) {
        if (  !$self->{domain}{_host_required_predicate}
            && $self->_has_v3_required_filters )
        {
            my @simple = grep { _v3_expr_is_simple_root( $self->{domain}, $_ ) }
              Selecto::SQL::_top_conjuncts($raw_req);
            $required =
              @simple ? Selecto::QueryEnforcement::combine(@simple) : undef;
        }
        else {
            $required = $raw_req;
        }
    }
    $required =
      Selecto::QueryEnforcement::combine( $required, $self->{_host_limit} )
      if $self->{_host_limit};

    return $self->_with_write_context_filters($required);
}

sub _with_write_context_filters {
    my ( $self, $required ) = @_;

    # resolve() omits required_filters when none were supplied. The domain
    # and context are already admitted; no filter means nothing to lower.
    return $required unless exists $self->{write_context}{required_filters};
    my $contract = $self->{domain}->_contract_view // {};
    my $source   = $contract->{source}
      // { fields => [ sort keys %{ $self->{domain}->fields } ] };
    return Selecto::QueryEnforcement::combine(
        $required,
        Selecto::Write::Context->required_predicate(
            { source => $source },
            $self->{write_context}
        )
    );
}

# how a trusted engine tenant governs writes of this engine's
# domain. bind is the column it binds: source.tenant_field, else the
# writes.scope.tenant field (legacy when writes.scope.tenant names it, and
# Selecto::Write::Scope applies it). On a two-column domain (writes.scope.tenant
# on another column than tenant_field) the engine value means tenant_field on
# writes as on reads (41c), and the scope column is pinned: never bound to
# the engine value. A graph child (an engine made by _graph_engine) never
# binds a column the root pins, and binds its own tenant_field only when it
# pairs by name with the root's bound column or the root has none; a
# child's own writes.scope.tenant on another column keeps binding it. On a child
# with two columns the one that is not bound is pinned: to the engine value if it
# is the root's bound column, and to what the host requires of it.
sub _write_tenant_rules {
    my ($self) = @_;
    my $domain = $self->{domain};
    my $scope  = $domain->_write_limit_scope;
    my $field  = $domain->tenant_field;
    my ( %rules, @pinned );
    my $column = $scope ? $scope->{field} : $field;
    if ( $scope && defined($field) && $scope->{field} ne $field ) {
        ( $column, @pinned ) = ( $field, $scope->{field} );
    }
    elsif ($scope) {
        $rules{legacy} = 1;
    }
    if ( ( my $root = $self->{_graph_root} ) && defined $column ) {
        if ( exists $root->{pinned}{$column} ) {
            unshift @pinned, $column;
            ( $column, $rules{legacy} ) = ( undef, 0 );
        }
        elsif ( !$rules{legacy}
            && defined( $root->{bind} )
            && $column ne $root->{bind} )
        {
            unshift @pinned, $column if @pinned && $self->_tenant_pins($column);
            $column = undef;
        }
    }
    return { %rules, bind => $column, pinned => \@pinned };
}
sub _write_tenant_column { return $_[0]->_write_tenant_rules->{bind}; }

# The columns whose conjuncts bound a write to its tenant: the domain's
# tenant_field, its writes.scope.tenant field, pinned columns and any root
# tenant columns a graph child stores. Adapters that re-read written rows
# (MySQL-family RETURNING) keep exactly these conjuncts of the write scope.
# The metadata pair for adapters that re-read written rows (MySQL family) or
# compare those columns exactly (SQLite, DuckDB); every other adapter gets none, so
# governed writes there pay nothing. A caller-supplied copy never survives: the
# key is replaced or absent.
sub _tenant_fields_metadata {
    my ( $self, @extra ) = @_;
    my $adapter = $self->{adapter};
    return ( __selecto_tenant_fields => $self->_write_tenant_columns(@extra) )
      if $adapter->can('_rereads_written_rows')
      && $adapter->_rereads_written_rows
      || $adapter->can('_writes_exact_tenants')
      && $adapter->_writes_exact_tenants;
    return ();
}

sub _write_tenant_columns {
    my ( $self, @extra ) = @_;
    my $domain = $self->{domain};
    my $scope  = $domain->_write_limit_scope;
    my %seen;
    return [
        grep { defined($_) && !$seen{$_}++ } $domain->tenant_field,
        ( $scope ? $scope->{field} : undef ),
        @{ $self->_write_tenant_rules->{pinned} },
        @extra
    ];
}

# column = the engine's trusted tenant, the comparison a governed write puts
# in its scope and its post-image scope. The tenant is read from this engine
# every time and bound as a parameter (a literal); it is never cached. What is
# kept is the column's field expression, per domain object: never shared
# across domains, freed with the domain, and a changed domain is a new object
# (configured domains are sealed, assert_domain_identity). Within one governed
# write the comparison is built once and shared (expressions are immutable
# records); outside one, and in an engine copied from this one meanwhile
# (with_scope copies are shallow), it is built on every call.
sub _tenant_comparison {
    my ( $self, $column ) = @_;
    my $memo  = $self->{_tenant_comparisons};
    my $write = $memo && $memo->[0] == refaddr($self) ? $memo->[1] : undef;
    return $write->{$column} if $write && $write->{$column};
    my $fields = $TENANT_FIELDS{ $self->{domain} } //= {};
    my $comparison =
      Selecto::Expression->eq( $fields->{$column} //=
          Selecto::Expression->field($column),
        $self->{scope}{tenant} );
    $write->{$column} = $comparison if $write;
    return $comparison;
}

# The tenant conditions a stored row of this engine's domain must meet to be
# one this engine's writes may reach: the bound column equal to the engine
# tenant, and each pinned column inside its pin. Empty without an engine
# tenant.
sub _write_tenant_conditions {
    my ($self) = @_;
    my $tenant = $self->{scope}{tenant};
    return () unless defined $tenant;
    my $rules = $self->_write_tenant_rules;
    my @conditions =
      defined( $rules->{bind} )
      ? ( $self->_tenant_comparison( $rules->{bind} ) )
      : ();
    for my $column ( @{ $rules->{pinned} } ) {
        my $pins = $self->_tenant_pins($column) or next;
        push @conditions,
          @$pins == 1
          ? Selecto::Expression->eq( $column, $pins->[0] )
          : Selecto::Expression->in( $column, [@$pins] );
    }
    push @conditions,
      map { $self->_inherited_conditions($_) } @{ $rules->{pinned} };
    return @conditions;
}

# A graph child is held to the root's other conditions on a pinned column too.
sub _inherited_conditions {
    my ( $self, $column, %where ) = @_;
    my $root = $self->{_graph_root};
    return () unless $root && exists $root->{pinned}{$column};
    return _child_conditions(
        $root->{required}, $column,
        $root->{pinned}{$column}, $self->{domain}->fields, $root->{tenants},
        field => $column,
        %where
    );
}

# a trusted engine tenant limits every write of a domain with a
# tenant column, with or without writes.scope.tenant. Any top-level eq/in
# conjunct on that column, in the host's required predicate or trusted
# context filters, the caller's predicate or scope, or query evidence, must
# admit the tenant (an IN list is intersected with it) or the write is
# refused with tenant_mismatch before any DML. A writes.scope.tenant on that
# column is applied by Selecto::Write::Scope as before; otherwise updates and
# deletes match only rows of the tenant, inserts and upserts carry it
# (filled when absent, tenant_mismatch when another value is given), an
# upsert must resolve conflicts on a target including the column
# (tenant_scope_conflict_target). Returns the command and the fields the
# engine assigns from trusted scope.
sub _apply_write_tenant {
    my ( $self, $command, $required, %details ) = @_;
    my $tenant = $self->{scope}{tenant};
    my $scope  = $self->{domain}->_write_limit_scope;
    my $rules  = $self->_write_tenant_rules;
    my $column = $rules->{bind};
    my @trusted;
    if ( $rules->{legacy} ) {
        $command = Selecto::Write::Scope->apply(
            $command, $scope, $tenant,
            label             => $command->relation,
            details           => \%details,
            tenant_comparison => sub { $self->_tenant_comparison( $_[0] ) },
        );
        push @trusted, $scope->{field};
    }
    elsif ($scope) {

        # A two-column (or root-pinned) writes.scope.tenant still requires a
        # trusted tenant, but the engine value never binds its column.
        Selecto::Write::Scope->require_trusted(
            $scope, $tenant,
            label   => $command->relation,
            details => \%details
        );
    }
    if ( defined $tenant ) {
        $self->_require_child_tenants(
            $rules,
            relation => $command->relation,
            %details
        );
        if ( defined $column ) {
            my %where =
              ( relation => $command->relation, field => "$column", %details );
            for my $expression (
                grep { defined } $required,
                $command->predicate,
                $command->scope_predicate,
                defined( $command->query_enforcement )
                ? $command->query_enforcement->predicate
                : undef
              )
            {
                Selecto::Error->throw( 'tenant_mismatch',
                    'tenant value must match the trusted tenant scope',
                    \%where )
                  if _excludes_tenant( $expression, $column, $tenant );
            }
            unless ( $rules->{legacy} ) {
                push @trusted, $column;
                $command = _bind_write_tenant( $command, $column, $tenant,
                    sub { $self->_tenant_comparison($column) }, %where );
            }
        }
        for my $pinned ( @{ $rules->{pinned} } ) {
            my $set;
            ( $command, $set ) =
              $self->_pin_write_tenant( $command, $pinned, %details );
            push @trusted, $pinned if $set;
        }
    }

    # Every non-tenant scope (e.g. site) holds on writes too, even when
    # "tenants": "all" omits the tenant scope.
    if ( defined($tenant) || $self->{domain}->all_tenants ) {
        my $dscopes =
          $self->{domain}->can('scopes')
          ? ( $self->{domain}->scopes // {} )
          : {};
        for my $sname ( sort keys %$dscopes ) {
            next if $sname eq 'tenant';
            my $scol = $dscopes->{$sname};
            my $sval =
              ref( $self->{scope} ) eq 'HASH' ? $self->{scope}{$sname} : undef;
            if ( !defined $sval ) {

                # Only a host limit on this column can supply a missing
                # scope. Neither a document filter nor a caller filter can.
                my @host = (
                    _predicates_of_host( $self->{domain} ),
                    $self->_with_write_context_filters( $self->{_host_limit} ),
                    _command_limit($command)
                );
                Selecto::Error->throw(
                    'missing_tenant_scope',
                    "required scope $sname is missing",
                    {
                        relation => $command->relation,
                        field    => $scol,
                        scope    => $sname,
                        %details
                    }
                ) unless grep { _pin_set( $_, $scol ) } @host;
                my $set;
                ( $command, $set ) =
                  $self->_pin_write_tenant( $command, $scol, %details );
                push @trusted, $scol if $set;
                next;
            }
            my %swhere =
              ( relation => $command->relation, field => "$scol", %details );
            for my $expression (
                grep { defined } $required,
                $command->predicate,
                $command->scope_predicate,
                defined( $command->query_enforcement )
                ? $command->query_enforcement->predicate
                : undef
              )
            {
                Selecto::Error->throw( 'tenant_mismatch',
                    "$sname value must match the trusted $sname scope",
                    \%swhere )
                  if _excludes_tenant( $expression, $scol, $sval );
            }
            push @trusted, $scol;
            $command = _bind_write_tenant( $command, $scol, $sval,
                sub { Selecto::Expression->eq( $scol, $sval ) }, %swhere );
        }
    }
    return ( $command, \@trusted );
}

# under an engine tenant, a write that sets a pinned column
# (the site_id of a two-column domain, or a graph child column the root
# pins) is refused with missing_tenant_scope unless a host trusted-scope or
# required predicate pins the allowed values (a positive top-level eq/IN
# conjunct; host and required pins, and a child's and its root's, are
# intersected). The value must be a literal inside the pin
# (tenant_mismatch). An insert or upsert omitting the column is assigned
# the pin when exactly one value is pinned and refused otherwise. Without
# this, once writes bind tenant_id only (47a), tenant 7 could relabel its
# own row to tenant 8's site and then read tenant 8's site rows through
# by-name site pairing (41c). Updates and deletes keep matching only rows
# inside a pin; a write that does not set the column is otherwise
# unaffected. Returns the command and whether the column was set.
sub _pin_write_tenant {
    my ( $self, $command, $column, %details ) = @_;
    my $operation = $command->operation;
    my %where =
      ( relation => $command->relation, field => "$column", %details );
    my $assignments = $command->assignments;
    my $sets        = $operation ne 'delete' && exists $assignments->{$column};
    my $inserts     = $operation eq 'insert' || $operation eq 'upsert';
    my $pins        = $self->_tenant_pins($column);
    Selecto::Error->throw( 'tenant_mismatch',
        'host and required pins admit no value', \%where )
      if $pins && !@$pins;

    if ( $sets || $inserts ) {
        Selecto::Error->throw(
            'missing_tenant_scope',
'a write setting a pinned tenant column requires a host or required pin',
            \%where
        ) unless $pins && $self->_host_pins($column);
        if ($sets) {
            my $value = _literal_value( $assignments->{$column} );
            Selecto::Error->throw( 'tenant_mismatch',
                'tenant value must match the trusted tenant scope', \%where )
              unless defined($value)
              && !ref($value)
              && grep { "$_" eq "$value" } @$pins;
        }
        else {
            Selecto::Error->throw(
                'missing_tenant_scope',
'an insert omitting a pinned tenant column requires exactly one pinned value',
                \%where
            ) unless @$pins == 1;
            $command = $command->with_assignments(
                { %$assignments, $column => $pins->[0] } );
        }
    }

  # The tenant of the engine says nothing of the site, which the domain requires
  # too. A host scope on the command alone holds the rows as well as a pin does.
    Selecto::Error->throw(
        'missing_tenant_scope',
"the domain requires a $column, and this write has none: name it with eq"
          . ' or in in a limit of the host',
        \%where
      )
      if !$pins
      && $operation =~ /\A(?:update|delete)\z/
      && !$self->{_graph_root}
      && !_pin_set( _command_limit($command), $column );
    if ( $pins && ( $operation eq 'update' || $operation eq 'delete' ) ) {
        my $guard =
          @$pins == 1
          ? Selecto::Expression->eq( $column, $pins->[0] )
          : Selecto::Expression->in( $column, [@$pins] );
        $command = $command->with_scope_predicate(
            Selecto::QueryEnforcement::combine(
                $command->scope_predicate, $guard
            )
          )
          unless grep {
                 $_->kind eq $guard->kind
              && _is_tenant_comparison( $_, $column )
              && $_JSON_CANONICAL->encode( [ _comparison_values($_) ] ) eq
              $_JSON_CANONICAL->encode( [ _comparison_values($guard) ] )
          } _conjuncts( $command->scope_predicate );
    }
    if ( my @open = $self->_inherited_conditions( $column, %where ) ) {
        $command = $command->with_scope_predicate(
            Selecto::QueryEnforcement::combine(
                $command->scope_predicate, @open
            )
        );
    }
    return ( $command, $sets || $inserts );
}

sub _comparison_values {
    my ($expression) = @_;
    my $argument = $expression->arguments->[1];
    return
      map { "$_" }
      $expression->kind eq 'eq' ? ( $argument->arguments->[0] ) : @$argument;
}

sub _bind_write_tenant {
    my ( $command, $column, $tenant, $comparison, %where ) = @_;
    my $operation = $command->operation;
    return _scope_tenant( $command, $column, $tenant, $comparison )
      if $operation eq 'delete';
    my $assignments = $command->assignments;
    if ( exists $assignments->{$column} ) {
        my $value = _literal_value( $assignments->{$column} );
        Selecto::Error->throw( 'tenant_mismatch',
            'tenant value must match the trusted tenant scope', \%where )
          unless defined($value) && !ref($value) && "$value" eq "$tenant";
    }
    elsif ( $operation eq 'insert' || $operation eq 'upsert' ) {
        $assignments->{$column} = $tenant;
    }
    if ( $operation eq 'upsert' ) {
        my $target = $command->metadata->{conflict_target};
        Selecto::Error->throw(
            'tenant_scope_conflict_target',
'tenant-scoped upsert must resolve conflicts on a target that includes the tenant field',
            \%where,
          )
          unless ref($target) eq 'ARRAY'
          && grep { defined($_) && !ref($_) && "$_" eq $column } @$target;
    }
    return _scope_tenant( $command->with_assignments($assignments),
        $column, $tenant, $comparison );
}

# ANDs column = tenant into the command's scope once; $comparison, when
# given, builds that comparison.
sub _scope_tenant {
    my ( $command, $column, $tenant, $comparison ) = @_;
    my $existing = $command->scope_predicate;
    return $command if grep {
             $_->kind eq 'eq'
          && _is_tenant_comparison( $_, $column )
          && "${\$_->arguments->[1]->arguments->[0]}" eq "$tenant"
    } _conjuncts($existing);
    my $guard =
        $comparison
      ? $comparison->()
      : Selecto::Expression->eq( $column, $tenant );
    return $command->with_scope_predicate(
        defined($existing)
        ? Selecto::Expression->all( $existing, $guard )
        : $guard
    );
}

# The top-level conjuncts of an expression, through nested ANDs.
sub _conjuncts {
    my ($expression) = @_;
    return ()
      unless blessed($expression) && $expression->isa('Selecto::Expression');
    return ($expression) unless $expression->kind eq 'and';
    return map { _conjuncts($_) } @{ $expression->arguments->[0] // [] };
}

sub _literal_value {
    my ($value) = @_;
    return $value
      unless blessed($value) && $value->isa('Selecto::Write::Expression');
    return $value->kind eq 'literal' ? $value->arguments->[0] : undef;
}

# An engine for another domain that keeps what the host gave this one: the
# adapter, the trusted tenant and context, the write policy and the limits. Every
# engine that this library makes from an engine is made here. What the host
# requires in this engine's own domain is not part of it: _graph_engine and
# _member_engine say how that reaches the other domain.
sub _derive_engine {
    my ( $self, $domain, $class ) = @_;
    return ( $class // ref($self) )->new(
        domain => $domain,
        map { ( $_ => $self->{$_} ) }
          qw(adapter scope write_context write_policy limits)
    );
}

# An engine for one command of a batch, whose domain is not this engine's. It
# keeps this engine's limits, and what the host requires in the domain of this
# engine holds for the command too, or the command is refused.
sub _member_engine {
    my ( $self, $domain, $command ) = @_;
    my $engine = $self->_derive_engine( $domain, __PACKAGE__ );
    my $host   = $self->{domain};
    my $same   = $domain->table eq $host->table;
    if ($same) {
        $self->_refuse_readonly_source($command);
        my $host_writes = $host->_writes_view // {};
        my $host_ops =
          ref( $host_writes->{operations} ) eq 'HASH'
          ? $host_writes->{operations}
          : {};
        my $host_acts =
          $host->can('v3_actions') ? ( $host->v3_actions // {} ) : {};
        if ( !keys(%$host_ops) && !keys(%$host_acts) ) {
            Selecto::Error->throw(
                'write_operation_not_enabled',
                'Domain source is read-only.',
                {
                    relation  => $command->relation,
                    operation => $command->operation,
                    readonly  => JSON::PP::true
                },
            );
        }
        my $host_hb =
          ref( $host_writes->{host_bound_fields} ) eq 'HASH'
          ? $host_writes->{host_bound_fields}
          : {};
        if ( keys %$host_hb ) {
            my $vals = $command->assignments // {};
            for my $f ( sort keys %$host_hb ) {
                Selecto::Error->throw(
                    'host_bound_field',
                    'a host-bound field cannot be assigned by a command',
                    { field => $f }
                ) if exists $vals->{$f};
            }
        }
    }
    $self->_require_write_tenant( $command, $host->required_predicate );
    my @limits =
        $same
      ? $self->_same_relation_limits($engine)
      : $self->_other_relation_limits($engine);
    $engine->{_host_limit} = Selecto::QueryEnforcement::combine(@limits)
      if @limits;
    $engine->{_may_leave} = $self->_member_may_leave($engine) if $same;
    return $engine;
}

# What a member on this engine's relation may leave: the fields that its own
# domain lists, and for one that this engine requires a condition on,
# that this engine's domain lists too. A second domain cannot loosen a condition.
sub _member_may_leave {
    my ( $self, $engine ) = @_;
    my %ours     = map { ( $_ => 1 ) } @{ $self->{domain}->write_may_leave };
    my %required = map { ( $_ => 1 ) }
      map { Selecto::Expression->field_references($_) }
      _conjuncts( $self->_host_required_predicate );
    return {
        map  { ( $_ => 1 ) }
        grep { $ours{$_} || !$required{$_} }
          @{ $engine->{domain}->write_may_leave }
    };
}

# The required conditions of this engine's domain that $engine's own domain does
# not have.
sub _missing_requirements {
    my ( $self, $engine ) = @_;
    my $print = \&Selecto::QueryEnforcement::predicate_fingerprint_value;
    my %own   = map { ( $print->($_) => 1 ) }
      _conjuncts( $engine->{domain}->required_predicate );
    return
      grep { !$own{ $print->($_) } }
      _conjuncts( $self->{domain}->required_predicate );
}

# For a member on this engine's relation: the same conditions, on the same
# columns. The member's domain must know the tenant and owner columns as such,
# or a row could leave them.
sub _same_relation_limits {
    my ( $self, $engine ) = @_;
    my ( $host, $domain ) = ( $self->{domain}, $engine->{domain} );
    my @required = _conjuncts( $host->required_predicate );
    my %limited  = map { ( $_ => 1 ) }
      map { Selecto::Expression->field_references($_) } @required;
    my %member = map { ( $_ => 1 ) } @{
        _root_tenant_fields( $domain->tenant_field,
            $domain->_write_limit_scope )
    };
    my $bound =
      defined( $self->{scope}{tenant} ) ? $self->_write_tenant_column : undef;
    for my $field (
        @{
            _root_tenant_fields( $host->tenant_field,
                $host->_write_limit_scope )
        }
      )
    {
        my $binds = defined($bound) && $field eq $bound;
        next unless $binds || $limited{$field};
        Selecto::Error->throw(
            'missing_tenant_scope',
"the engine limits its writes to a tenant by $field, which the domain"
              . ' of this operation does not declare as its tenant column',
            { relation => $domain->table, field => $field }
          )
          unless $member{$field}
          && ( !$binds || ( $engine->_write_tenant_column // '' ) eq $field );
    }
    my ( $ours, $theirs ) =
      map { $_->_writes_view->{host_bound_fields} // {} } $host, $domain;
    for my $field ( sort keys %$ours ) {
        next unless ( $ours->{$field}{mode} // '' ) eq 'owner';
        Selecto::Error->throw(
            'host_bound_field',
            'the engine limits its writes to an owner that the domain of this'
              . ' operation does not declare',
            { relation => $domain->table, field => $field }
        ) unless _same_data( $ours->{$field}, $theirs->{$field} );
    }
    for my $field ( grep { !/\./ } sort keys %limited ) {
        _refuse_requirement( $host, $domain, $field )
          unless exists $domain->fields->{$field};
        Selecto::QueryEnforcement::require_definition( $field,
            map { $_->_field_metadata_view($field) } $host, $domain );
    }
    return $self->_missing_requirements($engine);
}

# For a member on another relation: a condition on a tenant column of this
# engine's domain holds for the column of that name, or for the one that the
# member's domain declares as its tenant_field, where it has none. A condition on
# any other column says nothing of the other relation's rows.
sub _other_relation_limits {
    my ( $self, $engine ) = @_;
    my ( $host, $domain ) = ( $self->{domain}, $engine->{domain} );
    my %tenant =
      map { ( $_ => 1 ) }
      @{ _root_tenant_fields( $host->tenant_field, $host->_write_limit_scope )
      };
    my %member = map { ( $_ => 1 ) } @{
        _root_tenant_fields( $domain->tenant_field,
            $domain->_write_limit_scope )
    };
    my $tenant = $self->{scope}{tenant};
    my @limits;
    for my $condition ( $self->_missing_requirements($engine) ) {
        my @fields = Selecto::Expression->field_references($condition);
        _refuse_requirement( $host, $domain, '' ) unless @fields;
        for my $field (@fields) {
            _refuse_requirement( $host, $domain, $field )
              unless $tenant{$field};
        }
        my $field  = $fields[0];
        my $column = $domain->tenant_field // '';
        if ( !grep { !$member{$_} } @fields ) {
            $column = $field;
        }
        else {
            # One list of tenants can be asked of a column of another name.
            _refuse_requirement( $host, $domain, $field )
              unless length($column)
              && $field eq ( $host->tenant_field // '' )
              && !exists $domain->fields->{$field}
              && $condition->kind =~ /\A(?:eq|in)\z/
              && _is_tenant_comparison( $condition, $field );
            $condition =
              Selecto::Expression->in( $column,
                _pin_set( $condition, $field ) );
        }

        # The tenant of the engine already holds the member to one of them.
        next
          if defined($tenant)
          && $column eq ( $engine->_write_tenant_column // '' )
          && grep { "$_" eq "$tenant" }
          @{ _pin_set( $condition, $column ) // [] };
        push @limits, $condition;
    }
    return @limits;
}

sub _refuse_requirement {
    my ( $host, $domain, $field ) = @_;
    Selecto::Error->throw(
        'query_rule_unsupported_field',
"the engine's domain requires a condition on $field that cannot be asked"
          . ' of the relation of this operation: require it in the domain of the'
          . ' operation too, or run the operation on an engine of its own',
        {
            relation => $domain->table,
            required => $host->table,
            field    => $field
        }
    );
}

sub _same_data {
    return $_JSON_CANONICAL->encode( [ $_[0] ] ) eq
      $_JSON_CANONICAL->encode( [ $_[1] ] );
}

# An engine for a graph child or owned-sync relation of this engine's graph,
# carrying the root's tenant columns so the child binds only the columns
# that pair with them.
sub _graph_engine {
    my ( $self, $domain ) = @_;
    my %allowed_scopes = ( tenant => 1 );
    if ( blessed($domain) && $domain->can('v3_tables') ) {
        for my $t ( values %{ $domain->v3_tables } ) {
            next unless ref($t) eq 'HASH' && ref( $t->{scopes} ) eq 'HASH';
            $allowed_scopes{$_} = 1 for keys %{ $t->{scopes} };
        }
    }
    if ( blessed($domain) && $domain->can('scopes') ) {
        $allowed_scopes{$_} = 1 for keys %{ $domain->scopes };
    }
    my $filtered_scope =
      ref( $self->{scope} ) eq 'HASH'
      ? {
        map { $allowed_scopes{$_} ? ( $_ => $self->{scope}{$_} ) : () }
          keys %{ $self->{scope} }
      }
      : $self->{scope};
    my $engine = __PACKAGE__->new(
        domain => $domain,
        scope  => $filtered_scope,
        map { ( $_ => $self->{$_} ) }
          qw(adapter write_context write_policy limits capabilities context)
    );
    # A shared public root does not grant an optional-tenant child the
    # privileges of trusted host code.
    $engine->{_public_reads}  = 1 if $self->{_public_reads};
    $engine->{_public_caller} = 1 if $self->{_public_caller};
    $engine->{_graph_root} = $self->{_graph_root} // do {
        my $rules    = $self->_write_tenant_rules;
        my $required = $self->_graph_required_predicate;
        {
            bind   => $rules->{bind},
            pinned => {
                map { ( $_ => _pin_set( $required, $_ ) ) }
                  @{ $rules->{pinned} }
            },
            required => $required,
            host     => $self->_host_required_predicate,
            tenants  => _root_tenant_fields(
                $self->{domain}->tenant_field,
                $self->{domain}->_write_limit_scope
            ),
        };
    };
    return $engine;
}

# The values a predicate's top-level eq/in conjuncts on $column admit,
# intersected (possibly none); undef when no conjunct names the column.
sub _pin_set {
    my ( $predicate, $column ) = @_;
    my $values;
    for my $conjunct ( _conjuncts($predicate) ) {
        next
          unless ( $conjunct->kind eq 'eq' || $conjunct->kind eq 'in' )
          && _is_tenant_comparison( $conjunct, $column );
        my $argument = $conjunct->arguments->[1];
        my @allowed =
          $conjunct->kind eq 'eq' ? ( $argument->arguments->[0] ) : @$argument;
        my %allowed = map { ( "$_" => 1 ) } @allowed;
        $values = $values ? [ grep { $allowed{"$_"} } @$values ] : [@allowed];
    }
    return $values;
}

# The site values a write of this engine's domain may store in a pinned
# column: the host's required and trusted-context conjuncts on it. For a graph
# child they are intersected with the root's pin, with the engine tenant if the
# root binds that column, or with what the host requires of the root there. Undef
# when nothing pins it.
sub _tenant_pins {
    my ( $self, $column ) = @_;
    my @sets = _pin_set( $self->_host_required_predicate, $column );
    if ( my $root = $self->{_graph_root} ) {
        push @sets,
          exists $root->{pinned}{$column} ? $root->{pinned}{$column}
          : ( $root->{bind} // '' ) eq $column
          ? [ $self->{scope}{tenant} // () ]
          : _pin_set( $root->{required}, $column );
    }
    my ( $pins, @more ) = grep { defined } @sets;
    for my $set (@more) {
        my %also = map { ( "$_" => 1 ) } @$set;
        $pins = [ grep { $also{"$_"} } @$pins ];
    }
    return $pins;
}

# True if the host pins $column for this write: in the required predicate of its
# own domain, or of the root of its graph. The limit of one command or guard
# holds rows, but does not say which tenant a row may be given to.
sub _host_pins {
    my ( $self, $column ) = @_;
    my $root = $self->{_graph_root} or return 1;
    return _pin_set( $self->_host_required_predicate, $column ) // (
        exists $root->{pinned}{$column}
        ? _pin_set( $root->{host}, $column )
        : undef
    );
}

# What a host can do about a child whose tenant column $column nothing limits.
sub _limit_remedy {
    my ($column) = @_;
    return
        " Limit $column with eq or in: in with_required_predicate on the root's"
      . ' domain, or in required_filters of the nested domain. Or declare the'
      . " root's tenant column on the child";
}

# Refuses a write of a graph child with writes.scope.tenant that nothing holds to
# the tenant of the engine. That tenant belongs to the column that the root
# binds. Every other tenant column that the child declares needs a limit of the
# host, unless the root's column is the only one that it declares.
sub _require_child_tenants {
    my ( $self, $rules, %where ) = @_;
    my $root  = $self->{_graph_root}                or return;
    my $scope = $self->{domain}->_write_limit_scope or return;
    my $bind  = $root->{bind}  // '';
    my $bound = $rules->{bind} // '';
    my @columns =
      @{ _root_tenant_fields( $self->{domain}->tenant_field, $scope ) };
    for my $column ( grep { $_ ne $bind && !exists $root->{pinned}{$_} }
        @columns )
    {
        $self->_require_within_limit(
            $root->{required},
            $column,
            $column eq $bound
            ? [ $self->{scope}{tenant} ]
            : $self->_tenant_pins($column),
            %where
        );
    }
    for my $column ( grep { $_ ne $bound && $_ ne $bind } @columns ) {
        next
          if $self->_tenant_pins($column)
          || $self->_inherited_conditions( $column, %where );
        Selecto::Error->throw(
            'missing_tenant_scope',
            "nothing says which $column this graph child may have: the engine's"
              . ' tenant belongs to another column, or to none.'
              . _limit_remedy($column),
            { %where, field => $column }
        );
    }
    return;
}

# Context-owned fields are checked as authored literal values before native
# type normalization. Other native mutation expressions keep their ordinary
# meaning; none can supply a context-owned identity.
sub _materialize_write_context {
    my ( $self, $command, @bound ) = @_;
    my $keys  = _declared_foreign_keys( $self->{domain}->_writes_view );
    my %bound = map { ( $_ => 1 ) } @bound;
    return $command unless keys %$keys;
    my $assignments = $command->assignments;
    my ( %context_keys, %plain );
    for my $field ( sort keys %$keys ) {
        my $spec = $keys->{$field};
        Selecto::Error->throw( 'invalid_domain',
            'foreign key must have a declaration' )
          unless ref($spec) eq 'HASH';
        my $source  = $spec->{source};
        my $context = ref($source) eq 'ARRAY' || ref($source) eq 'HASH';
        if ( !$context ) {
            Selecto::Error->throw(
                'missing_foreign_key',
                'required foreign-key value is missing',
                { field => $field }
              )
              if $command->operation ne 'delete'
              && $spec->{required}
              && !$bound{$field}
              && (
                exists( $assignments->{$field} )
                ? _is_null( $assignments->{$field} )
                : $command->operation ne 'update'
              );
            next;
        }
        $context_keys{$field} = $spec;
        next unless exists $assignments->{$field};
        my $value = $assignments->{$field};
        if (   blessed($value)
            && ref($value) eq 'Selecto::Write::Expression'
            && $value->kind eq 'literal' )
        {
            $value = $value->arguments->[0];
        }
        Selecto::Error->throw(
            'foreign_key_source_mismatch',
            'context-owned foreign key must be a literal',
            { field => $field }
        ) if ref($value) && !JSON::PP::is_bool($value);
        $plain{$field} = $value;
    }
    my $values = Selecto::Write::Context->materialize(
        { constraints => { foreign_keys => \%context_keys } },
        \%plain,
        $command->operation,
        $self->{write_context},
        undef,
        Selecto::Write::Compiled->filled($command)
    );
    return Selecto::Write::Compiled->fill(
        $command->with_assignments( { %$assignments, %$values } ), $values );
}

sub _is_null {
    my ($value) = @_;
    return 1 unless defined $value;
    return
         ref($value) eq 'Selecto::Write::Expression'
      && $value->kind eq 'literal'
      && !defined( $value->arguments->[0] );
}

# The required predicate limits the rows an update matches, not the values it
# writes. When it carries the tenant boundary, an update may set the tenant
# field only to a literal tenant the boundary admits, so it cannot move a row
# to another tenant. Inserts are checked as candidates against the predicate.
sub _check_required_tenant_assignment {
    my ( $self, $command, $required, %details ) = @_;
    return unless defined($required) && $command->operation eq 'update';
    my $domain = $self->{domain};

    # Every root tenant column, the writes.scope.tenant column included.
    for my $field (
        @{
            _root_tenant_fields( $domain->tenant_field,
                $domain->_write_limit_scope )
        }
      )
    {
        next
          unless exists( $command->assignments->{$field} )
          && _has_tenant_conjunct( $required, $field );
        my $value = _literal_value( $command->assignments->{$field} );
        Selecto::Error->throw(
            'tenant_mismatch',
            'tenant value must match the trusted tenant scope',
            { relation => $command->relation, field => "$field", %details },
          )
          if !defined($value)
          || ref($value)
          || _excludes_tenant( $required, $field, $value );
    }
}

# Holds a write that gives a stored row its tenant to the rows that have that tenant
# already. A row never moves to another one: a form may send the tenant back, and a
# real move finds no row. A database may take two tenants for one, such as acme and ACME,
# so a filter of the caller and the conflict target of an upsert do not say it. The
# adapter puts the condition of an upsert on its update part.
sub _keep_stored_tenant {
    my ( $self, $command, %details ) = @_;
    my $operation = $command->operation;
    return $command unless $operation =~ /\A(?:update|upsert)\z/;
    my $domain      = $self->{domain};
    my $field       = $domain->tenant_field;
    my $assignments = $command->assignments;
    my $metadata    = $command->metadata;
    my %kept        = defined($field) ? ( $field => 1 ) : ();

    if ( $operation eq 'upsert' ) {
        my %updated =
          map { ( $_ => 1 ) } @{ $metadata->{upsert_update_fields} // [] };
        my %target =
          map { ( $_ => 1 ) } @{ $metadata->{conflict_target} // [] };
        %kept =
          map  { ( $_ => 1 ) }
          grep { $target{$_} || $kept{$_} && $updated{$_} }
          @{ _root_tenant_fields( $field, $domain->_write_limit_scope ) };
        return $command unless %updated;
    }
    my @fields = grep { exists $assignments->{$_} } sort keys %kept;
    return $command unless @fields;
    for (@fields) {
        Selecto::Error->throw(
            'tenant_mismatch',
            'a tenant is assigned as a plain value',
            { relation => $command->relation, field => $_, %details }
        ) unless _known_assignment( $assignments->{$_} );
    }
    $command =
      $command->with_metadata(
        { %$metadata, __selecto_stored_tenants => \@fields } );
    return $command if $operation eq 'upsert';

    # One tenant is the one that the write gives, as checked before.
    my $ids = $self->_required_tenants( $command->scope_predicate, $field );
    return $command if $ids && @$ids == 1;
    my $value = _literal_value( $assignments->{$field} );
    return _scope_tenant( $command, $field, $value ) if defined $value;

    # A row of no tenant stays one.
    return $command->with_scope_predicate(
        Selecto::QueryEnforcement::combine(
            $command->scope_predicate, Selecto::Expression->is_null($field)
        )
    );
}

# TW-05: the trusted tenants a write is confined to: the engine tenant, or
# the tenant values of the domain's required tenant predicate. Undef when the
# write has no tenant boundary.
sub _trusted_write_tenants {
    my ( $self, $required ) = @_;
    return [ $self->{scope}{tenant} ] if defined $self->{scope}{tenant};
    return $self->_required_tenants( $required, $self->{domain}->tenant_field );
}

# The tenants a required predicate's top-level eq/in conjuncts on $field
# admit, intersected (possibly none); undef when none bounds the field.
sub _required_tenants {
    my ( $self, $required, $field ) = @_;
    return undef unless defined($field) && defined($required);
    return Selecto::TenantLimits->ids_on( $self->{domain}, $required, $field );
}

# What a graph child is held to: the limits of this engine and, while a graph
# is prepared, the limit the host put on the command of the child's root.
sub _graph_required_predicate {
    my ($self) = @_;
    return Selecto::QueryEnforcement::combine( $self->_host_required_predicate,
        $self->{_graph_limit} );
}

sub _graph_tenant_sets {
    my ( $self, $sets ) = @_;
    return $sets unless defined $self->{_graph_limit};
    return $self->_trusted_tenant_sets( $self->_graph_required_predicate );
}

# A domain with tenant_required takes a write only as it takes a read: with the
# tenant of the engine, or one named by eq in a limit of the host. The filter of
# the command and of a guarding query is the caller's and does not count.
sub _require_write_tenant {
    my ( $self, $command, $required, %where ) = @_;
    my $domain = $self->{domain};
    return unless $domain->tenant_required;
    return
      if defined( $self->{scope}{tenant} )
      && defined( $self->_write_tenant_column );
    my $scope = $domain->_write_limit_scope;
    my $field = $domain->tenant_field
      // ( $scope ? $scope->{field} : 'tenant_id' );
    return
      if grep { $_->kind eq 'eq' && _is_tenant_comparison( $_, $field ) }
      map { _conjuncts($_) } $required, _command_limit($command);
    Selecto::Error->throw(
        'missing_tenant_scope',
        'the domain requires a tenant, and this write has none: give the engine'
          . " its tenant, or name one $field with eq in a limit of the host",
        { relation => $command->relation, field => $field, %where }
    );
}

# The limit a host puts on one command: its scope, and the limits of the
# engine that the query guarding it came from.
sub _command_limit {
    my ($command) = @_;
    my $guard = $command->query_enforcement;
    return Selecto::QueryEnforcement::combine( $command->scope_predicate,
        $guard ? @{ $guard->{read_limits} // [] } : () );
}

# An engine's tenant limits the tenant column of the written domain. Where the
# domain declares none, the write is refused, as the tenant would limit nothing,
# unless the domain says that all tenants share its table. For a graph child see
# _child_tenant_held.
sub _require_tenant_column {
    my ( $self, $command, %where ) = @_;
    return
         if !defined( $self->{scope}{tenant} )
      || $self->{_graph_root}
      || $self->_has_tenant_column
      || $self->{domain}->write_shared;
    return _refuse_unplaced_tenant( 'this engine has a tenant', $command,
        %where );
}

sub _has_tenant_column {
    my ($self) = @_;
    return defined( $self->{domain}->tenant_field )
      || $self->{domain}->_write_limit_scope ? 1 : 0;
}

# True if a graph child is held to the engine's tenant: by its own column or, as
# its key holds it to them, by one of its parents ($parents, their contexts). A
# child below a shared table that nothing holds is refused, unless its own domain
# is shared too.
sub _child_tenant_held {
    my ( $self, $command, $parents, %where ) = @_;
    return 1
      if $self->_has_tenant_column || grep { $_->{tenant_held} } @$parents;
    _refuse_unplaced_tenant(
'this engine has a tenant, the parent of this graph child is shared by all',
        $command,
        %where
    ) if defined( $self->{scope}{tenant} ) && !$self->{domain}->write_shared;
    return 0;
}

# The same for the tenant of the engine that a guarding query came from. A graph
# child may be guarded by a query of its own tenant's engine.
sub _require_guard_tenant {
    my ( $self, $command, %where ) = @_;
    my $guard  = $command->query_enforcement or return;
    my $tenant = $guard->{unplaced_tenant} // return;
    return
      if defined( $self->{scope}{tenant} )
      && "$self->{scope}{tenant}" eq "$tenant";
    Selecto::Error->throw(
        'missing_tenant_scope',
'the engine of the guarding query has a tenant, and this engine has not:'
          . ' write with an engine of that tenant',
        { relation => $command->relation, %where }
    ) if $self->{domain}->write_shared;
    return _refuse_unplaced_tenant(
        'the engine of the guarding query has a tenant',
        $command, %where );
}

sub _refuse_unplaced_tenant {
    my ( $why, $command, %where ) = @_;
    Selecto::Error->throw(
        'missing_tenant_scope',
        "$why, and the written domain declares no tenant column: declare its"
          . ' tenant_field or, if all tenants share the table, writes.scope.shared',
        {
            relation => $command->relation,
            reason   => 'tenant_field_not_on_root',
            %where
        }
    );
}

# The host's conditions on a column that are not eq or in (<>, NOT, a range, an
# OR): an id list beside them admits more than they do.
sub _open_conditions {
    my ( $required, $column ) = @_;
    return grep {
        !( ( $_->kind eq 'eq' || $_->kind eq 'in' )
            && _is_tenant_comparison( $_, $column ) )
        && grep { defined($_) && !ref($_) && $_ eq $column }
          Selecto::Expression->field_references($_)
    } _conjuncts($required);
}

# Those conditions, for a graph child's rows. One that names a column which is
# not a tenant column of the root says nothing of a child's row: it is left out
# where the lists ($set) leave one tenant, and otherwise refused.
sub _child_conditions {
    my ( $required, $column, $set, $fields, $tenants, %where ) = @_;
    my %tenant = map { ( $_ => 1 ) } @$tenants;
    my $mixed  = sub {
        return
          grep { !$tenant{$_} || !exists $fields->{$_} }
          Selecto::Expression->field_references( $_[0] );
    };
    my @conditions = _open_conditions( $required, $column );
    return grep { !$mixed->($_) } @conditions if $set && @$set == 1;
    Selecto::Error->throw(
        'missing_tenant_scope',
        "the tenants that a graph child may be written for cannot be told from"
          . " the conditions on $column: limit $column with eq or in, apart from"
          . ' other conditions',
        \%where
    ) if grep { $mixed->($_) } @conditions;
    return @conditions;
}

# A graph child or owned-sync row is confined to the tenants the root is
# limited to, whether the engine's tenant, the root's required predicate or the
# root command's scope names them: an update or delete matches only rows inside
# the set, an insert must land inside it (the adapter admits insert candidates
# against the scope), an assignment to the column must be one of the set's
# literal values (tenant_mismatch), and an upsert is refused, as on a root with
# a required predicate. $sets is _trusted_tenant_sets' answer for the root.
#
# A root tenant column reaches the column that the child declares as its
# tenant_field, whatever its name, and where it declares none the child's column of
# the root's name. Where the host also limits a root column of that name, the
# child's tenants must lie within it (_require_within_limit). A column of the root's
# name beside a declared one is an ordinary column. A child that declares its own
# writes.scope.tenant is governed by that scope instead, and is not passed here.
sub _confine_child_tenants {
    my ( $self, $command, $sets, $child, %details ) = @_;
    my $fields = $child->fields;
    my $roots  = _root_tenant_fields( $self->{domain}->tenant_field,
        $self->{domain}->_write_limit_scope );
    my %columns =
      ref($sets) eq 'HASH'
      ? %{ $sets->{columns} }
      : map { ( $_ => $sets ) } @$roots;
    my $required = $self->_graph_required_predicate;
    my $own      = $child->tenant_field;

    # The root column that is its tenant, under the child's own name for it.
    my $role = $self->{domain}->tenant_field // $roots->[0];
    my $renamed =
         defined($own)
      && defined($role)
      && !exists( $columns{$own} ) ? $role : undef;

    # a child insert omitting the column the engine tenant binds
    # on the root carries the tenant, as a root insert does.
    my $tenant = $self->{scope}{tenant};
    my $bound  = defined($tenant) ? $self->_write_tenant_column : undef;
    my ( @scopes, @filled, %held );
    my @held =
      map { [ $_, defined($renamed) && $_ eq $renamed ? $own : $_ ] }
      sort keys %columns;
    for my $pair (@held) {
        my ( $root, $column ) = @$pair;
        my $set = $columns{$root};
        next unless exists $fields->{$column};
        my %where =
          ( relation => $command->relation, field => $column, %details );
        my $by_engine = defined($bound) && $root eq $bound;
        my @open =
          $by_engine
          ? ()
          : map { $column eq $root ? $_ : _renamed_field( $_, $root, $column ) }
          _child_conditions( $required, $root, $set,
            { %$fields, $root => $fields->{$column} },
            $roots, %where );
        next unless $set || @open;
        $held{$column} = $set if $set;
        Selecto::Error->throw(
            'tenant_mismatch',
            'the domain is limited to no tenant that a graph child could have',
            \%where
        ) if $set && !@$set;
        Selecto::Error->throw(
            'query_enforcement_unsupported_operation',
            'upsert is not supported on a graph child confined to a tenant set',
            \%where
        ) if $command->operation eq 'upsert';

        if ( $command->operation ne 'delete'
            && exists $command->assignments->{$column} )
        {
            my $value = _literal_value( $command->assignments->{$column} );
            Selecto::Error->throw( 'tenant_mismatch',
                'tenant value must match the trusted tenant scope', \%where )
              if !defined($value)
              || ref($value)
              || $set && !grep { "$_" eq "$value" } @$set;
        }
        elsif ( $command->operation eq 'insert' && $by_engine ) {
            $command = $command->with_assignments(
                { %{ $command->assignments }, $column => $tenant } );
            push @filled, $column;
        }
        push @scopes, @$set == 1
          ? Selecto::Expression->eq( $column, $set->[0] )
          : Selecto::Expression->in( $column, [@$set] )
          if $set;
        push @scopes, @open;
    }
    $self->_require_within_limit(
        $required, $own,
        $held{$own} // ( @$roots || !defined($tenant) ? undef : [$tenant] ),
        relation => $command->relation,
        %details
    ) if defined($own) && !exists( $columns{$own} );
    Selecto::Error->throw(
        'missing_tenant_scope',
"the graph is limited to a tenant, but nothing says which $own this child"
          . ' may have.'
          . _limit_remedy($own),
        { relation => $command->relation, field => $own, %details }
      )
      if !@scopes
      && defined($own)
      && exists( $columns{$own} )
      && (
        grep { $columns{$_} || _open_conditions( $required, $_ ) }
        keys %columns
      )
      && !$self->_graph_engine($child)->_tenant_pins($own);
    return ( $command, \@filled ) unless @scopes;
    return (
        $command->with_scope_predicate(
            Selecto::QueryEnforcement::combine(
                $command->scope_predicate, @scopes
            )
        ),
        \@filled
    );
}

# What a write in this graph holds an existing child row to, for the checks that
# read the children which the parent has already.
sub _stored_child_conditions {
    my ( $self, $child_engine, %where ) = @_;
    my $child = $child_engine->{domain};
    my $tenants =
      $self->_trusted_tenant_sets( $self->_graph_required_predicate );
    if ( my $scope = $child->_write_limit_scope ) {
        if ( defined $self->{scope}{tenant} ) {
            $child_engine->_require_child_tenants(
                $child_engine->_write_tenant_rules, %where );
            return $child_engine->_write_tenant_conditions;
        }
        my $set = ref($tenants) eq 'HASH' ? $tenants->{any} : $tenants;
        Selecto::Error->throw( 'required_data_rule_pending',
            'stored child candidate requires trusted tenant scope' )
          unless $set && @$set;
        return Selecto::Expression->in( $scope->{field}, $set );
    }
    my ($held) = $self->_confine_child_tenants(
        Selecto::Write::Command->new(
            operation => 'delete',
            relation  => $child->table
        ),
        $tenants, $child, %where
    );
    return ( $child_engine->_write_tenant_conditions, $held->scope_predicate );
}

# The host limits the root on $column, which the root does not declare as its
# tenant but the child does. The child is refused unless $set, what it is held
# to on that column, is seen to lie within that limit.
sub _require_within_limit {
    my ( $self, $required, $column, $set, %where ) = @_;
    return
      unless grep { defined($_) && !ref($_) && $_ eq $column }
      map { Selecto::Expression->field_references($_) } $required // ();
    my $limit =
      Selecto::TenantLimits->ids_on( $self->{domain}, $required, $column );
    my %limit = map { ( "$_" => 1 ) } @{ $limit // [] };
    return
         if $set
      && $limit
      && !_open_conditions( $required, $column )
      && !grep { !$limit{"$_"} } @$set;
    Selecto::Error->throw(
        'missing_tenant_scope',
        "the host limits $column, the tenant of this graph child, but the root"
          . " does not declare $column as its tenant: declare it as the"
          . ' tenant_field of the root',
        { field => $column, %where }
    );
}

# $expression with the field $from read as $to.
sub _renamed_field {
    my ( $expression, $from, $to ) = @_;
    return [ map { _renamed_field( $_, $from, $to ) } @$expression ]
      if ref($expression) eq 'ARRAY';
    return $expression
      unless blessed($expression) && $expression->isa('Selecto::Expression');
    my $arguments = $expression->arguments;
    return $arguments->[0] eq $from
      ? Selecto::Expression->field($to)
      : $expression
      if $expression->kind eq 'field';
    return Selecto::Expression->new( $expression->kind,
        map { _renamed_field( $_, $from, $to ) } @$arguments );
}

# the admitted tenants of each root tenant column, for reference
# guards. On a root with at most one tenant column every guard keeps the one
# trusted set (_trusted_write_tenants). On a two-column root
# (writes.scope.tenant on one column, source.tenant_field on another) each
# column has its own set: the engine tenant bounds only the tenant_field
# column (as on reads), and the write-scope column is bounded
# only by the required predicate's conjuncts on it (host trusted-context
# filters included), never by the engine value. A guard then takes the set
# of the root column it pairs with (see _tenant_pairs).
sub _trusted_tenant_sets {
    my ( $self, $required ) = @_;
    my $tenants = $self->_trusted_write_tenants($required);
    my $scope   = $self->{domain}->_write_limit_scope;
    my $field   = $self->{domain}->tenant_field;
    return $tenants
      unless $scope && defined($field) && $scope->{field} ne $field;
    return {
        any     => $tenants,
        columns => {
            $scope->{field} =>
              $self->_required_tenants( $required, $scope->{field} ),
            $field => defined( $self->{scope}{tenant} )
            ? [ $self->{scope}{tenant} ]
            : $self->_required_tenants( $required, $field ),
        },
    };
}

# The same sets for reference guards, which hold a referenced row to an id list:
# an empty set where the host's other conditions leave the tenants undecided. One
# tenant in the list settles them.
sub _reference_tenant_sets {
    my ( $self, $sets, $required ) = @_;
    my $tenant = $self->{scope}{tenant};
    my $field  = $self->{domain}->tenant_field;
    if ( ref($sets) eq 'HASH' ) {
        my %columns = %{ $sets->{columns} };
        for my $column ( keys %columns ) {
            next if defined($tenant) && $column eq $field;
            $columns{$column} = []
              if @{ $columns{$column} // [] } != 1
              && _open_conditions( $required, $column );
        }
        return { %$sets, columns => \%columns };
    }
    return $sets
      if defined($tenant) || !defined($field) || $sets && @$sets == 1;
    return _open_conditions( $required, $field ) ? [] : $sets;
}

# The references a relation declares, for the foreign-key tenant guard:
# writes.constraints.foreign_keys and its direct to-one associations, with
# what the domain records about each referenced relation's tenancy.
# The references description depends on the loaded domain alone, so it is
# built once per domain (see Selecto::Domain::_derived); it is only read.
# What the host requires of the rows of one write, as the tenants that a row
# which they reference may have. Returns a function of the tenants that the
# trusted scope allows (undef when it names none), the referenced column and the
# root column that it pairs with, the tenant column of $root by default. Where the
# scope keys of the domain pair them, the referenced column means only that one,
# whatever its name. It gives these tenants without those outside the host's
# limits on any of these columns: none if that cannot be told, undef where nothing
# limits them.
sub _reference_limit {
    my ( $self, $predicate, $root ) = @_;
    my $domain = $self->{domain};
    $root //= $domain;
    my $tenant_field = $root->tenant_field
      // _root_tenant_fields( undef, $root->_write_limit_scope )->[0];
    return sub {
        my ( $set, $column, $pair, $authored ) = @_;
        return $set unless defined $predicate;

        # The written row itself is held to the limits on its own columns, so
        # one tenant that they leave needs no list.
        my %own = map { ( $_ => 1 ) } grep { defined } $pair // $tenant_field;
        for my $name (
            sort keys %{ { %own, $authored ? () : ( $column => 1 ) } } )
        {
            return []
              if !( $own{$name} && $set && @$set == 1 )
              && _open_conditions( $predicate, $name );
            my $ids =
              Selecto::TenantLimits->ids_on( $domain, $predicate, $name )
              // next;
            $set =
              $set
              ? Selecto::TenantLimits->common( $set, $ids,
                Selecto::TenantLimits->field_type( $domain, $name ) )
              : $ids;
        }
        return $set;
    };
}

sub _domain_references {
    my ($domain) = @_;
    return $domain->_derived( engine_references => \&_build_domain_references );
}

# Read-only {field => type} and {field => metadata view} of the domain's root
# fields, for engine code that reads them on every write.
sub _field_types {
    return $_[0]->_derived( field_types => sub { $_[0]->fields } );
}

sub _returning_fields {
    return $_[0]->_derived(
        returning_fields => sub {
            my ($domain) = @_;
            return {
                map { ( $_ => $domain->_field_metadata_view($_) ) }
                  keys %{ _field_types($domain) }
            };
        }
    );
}

sub _build_domain_references {
    my ($domain) = @_;

    # Read-only: the description below copies what it keeps, and its
    # foreign_keys entry is only read by _foreign_key_guards.
    my $contract = $domain->_contract_view // {};
    my $schemas =
      ref( $contract->{schemas} ) eq 'HASH' ? $contract->{schemas} : {};
    my $associations = $domain->associations;
    my $scope        = $domain->_write_limit_scope;
    return _with_parent_choices(
        {
            table        => $domain->table,
            primary_key  => $domain->primary_key,
            tenant_field => $scope ? $scope->{field} : $domain->tenant_field,
            tenant_data  => $scope || defined( $domain->tenant_field ) ? 1 : 0,
            root_tenant_fields =>
              _root_tenant_fields( $domain->tenant_field, $scope ),
            shared_tables  => $domain->_shared_table_names,
            foreign_keys   => _declared_foreign_keys( $contract->{writes} ),
            composite_keys =>
              ( ( $contract->{writes} // {} )->{constraints} // {} )
              ->{composite_keys} // [],
            defaults     => _declared_defaults( $contract->{writes} ),
            schemas      => _schema_tenancy($schemas),
            types        => $domain->fields,
            associations => [
                map {
                    my $association = $associations->{$_};
                    my $target =
                      defined( $association->queryable )
                      ? $schemas->{ $association->queryable }
                      : undef;
                    my $conditional =
                         keys( %{ $association->where // {} } )
                      || $association->conditions
                      || ( ref( $association->v3_where ) eq 'ARRAY'
                        && @{ $association->v3_where } )
                      ? 1
                      : 0;
                    {
                        name  => $_,
                        owned => Selecto::Domain::_owned_rows(
                            $association->ownership, $contract, $_
                        ),
                        owner_key   => $association->owner_key,
                        related_key => $association->related_key,
                        on          => $association->on,
                        cardinality => $association->cardinality,
                        table       => $association->table,
                        static      => defined( $association->values )
                          || ( ref($target) eq 'HASH'
                            && defined( $target->{values} ) ) ? 1 : 0,
                        derived => (
                            $association->can('derived')
                              && defined( $association->derived )
                        ) ? 1 : 0,
                        through     => defined( $association->through ) ? 1 : 0,
                        conditional => $conditional,
                        filtered => Selecto::Write::Context::_filtered_lookup(
                            $conditional,
                            $association->related_key,
                            $association->target_primary_key,
                            ref($target) eq 'HASH'
                            ? $target->{tenant_field}
                            : undef
                        ),
                        source_scope_key => $association->source_scope_key,
                        target_scope_key => $association->target_scope_key,
                        authored_scope   => defined(
                            ( $contract->{source}{associations}{$_} // {} )
                            ->{target_scope_key}
                        ) ? 1 : 0,
                        target_tenant_field => (
                                 ref($target) eq 'HASH'
                              && defined( $target->{tenant_field} )
                              && !ref( $target->{tenant_field} )
                        ) ? $target->{tenant_field} : undef,
                        target_shared => (
                            $association->target_shared
                              || (
                                ref($target) eq 'HASH'
                                && Selecto::Domain::V3::Decode::is_bool(
                                    $target->{tenant_field}
                                )
                                && !${ $target->{tenant_field} }
                              )
                        ) ? 1 : 0,
                        target_primary_key => $association->target_primary_key,
                        conditions         => $association->conditions,
                    }
                } sort keys %$associations
            ],
        }
    );
}

# The same description from a raw contract, for a graph child's nested domain.
sub _contract_references {
    my ( $contract, $table ) = @_;
    $contract = {} unless ref($contract) eq 'HASH';
    my $source =
      ref( $contract->{source} ) eq 'HASH' ? $contract->{source} : {};
    my $schemas =
      ref( $contract->{schemas} ) eq 'HASH' ? $contract->{schemas} : {};
    my $scope = Selecto::Write::Scope->parse_tenant( $contract->{writes},
        tenant_field => $source->{tenant_field} );
    my $associations =
      ref( $source->{associations} ) eq 'HASH' ? $source->{associations} : {};
    return _with_parent_choices(
        {
            table        => $source->{source_table} // $table,
            primary_key  => $source->{primary_key}  // 'id',
            tenant_field => $scope ? $scope->{field} : $source->{tenant_field},
            tenant_data => $scope || defined( $source->{tenant_field} ) ? 1 : 0,
            root_tenant_fields =>
              _root_tenant_fields( $source->{tenant_field}, $scope ),
            foreign_keys   => _declared_foreign_keys( $contract->{writes} ),
            composite_keys =>
              ( ( $contract->{writes} // {} )->{constraints} // {} )
              ->{composite_keys} // [],
            defaults     => _declared_defaults( $contract->{writes} ),
            schemas      => _schema_tenancy($schemas),
            types        => _column_types($source),
            associations => [
                map {
                    my $spec = $associations->{$_};
                    my $target =
                      ref($spec) eq 'HASH' && defined( $spec->{queryable} )
                      ? $schemas->{ $spec->{queryable} }
                      : undef;
                    my $conditional = ref($spec) eq 'HASH'
                      && ( ref( $spec->{where} ) eq 'HASH'
                        && keys( %{ $spec->{where} } )
                        || ref( $spec->{conditions} ) eq 'ARRAY'
                        && @{ $spec->{conditions} }
                        || ref( $spec->{v3_where} ) eq 'ARRAY'
                        && @{ $spec->{v3_where} } ) ? 1 : 0;
                    ref($spec) eq 'HASH'
                      ? {
                        name  => $_,
                        owned => Selecto::Domain::_owned_rows(
                            $spec->{ownership}, $contract, $_
                        ),
                        owner_key   => $spec->{owner_key},
                        related_key => $spec->{related_key},
                        on          => $spec->{on},
                        cardinality => lc( $spec->{cardinality} // 'one' ),
                        table       => ref($target) eq 'HASH'
                        ? $target->{source_table}
                        : $spec->{table},
                        static => ref($target) eq 'HASH'
                          && defined( $target->{values} ) ? 1 : 0,
                        derived     => defined( $spec->{derived} ) ? 1 : 0,
                        through     => defined( $spec->{through} ) ? 1 : 0,
                        conditional => $conditional,
                        filtered => Selecto::Write::Context::_filtered_lookup(
                            $conditional,
                            $spec->{related_key},
                            ref($target) eq 'HASH'
                            ? @{$target}{qw(primary_key tenant_field)}
                            : ()
                        ),
                        source_scope_key => $spec->{source_scope_key},
                        target_scope_key => $spec->{target_scope_key},
                        authored_scope   => defined( $spec->{target_scope_key} )
                        ? 1
                        : 0,
                        target_tenant_field => (
                                 ref($target) eq 'HASH'
                              && defined( $target->{tenant_field} )
                              && !ref( $target->{tenant_field} )
                        ) ? $target->{tenant_field} : undef,
                        target_shared => (
                            ref($target) eq 'HASH'
                              && Selecto::Domain::V3::Decode::is_bool(
                                $target->{tenant_field}
                              )
                              && !${ $target->{tenant_field} }
                        ) ? 1 : 0,
                        target_primary_key => ref($target) eq 'HASH'
                        ? $target->{primary_key}
                        : undef,
                        conditions => $spec->{conditions},
                      }
                      : ()
                } sort keys %$associations
            ],
        }
    );
}

# Adds parent_choices to a references description: the keys that conditions take
# to different tables, as with a note that belongs to a customer or to a vendor
# by its type, each with the to-one associations between it and the primary key
# of their target. A key that leads to one table is no choice, whatever its
# conditions, and a where reads no field of the row. The table of a declared foreign
# key counts too.
sub _with_parent_choices {
    my ($references) = @_;
    my @associations = @{ $references->{associations} };
    my %chosen =
      map { ( $_->{owner_key} => 1 ) }
      grep {
        defined( $_->{owner_key} )
          && ( @{ $_->{conditions} // [] }
            || _foreign_key_target( $references, $_->{owner_key} ) )
      } @associations;
    my @choices;
    for my $field ( sort keys %chosen ) {
        my @parents = grep {
                 ( $_->{owner_key} // '' ) eq $field
              && $_->{cardinality} eq 'one'
              && !$_->{through}
              && !$_->{static}
              && defined( $_->{table} )
              && !Selecto::Write::Context::_filtered_lookup(
                1,
                $_->{related_key} // $_->{target_primary_key} // 'id',
                @{$_}{qw(target_primary_key target_tenant_field)}
              )
        } @associations;
        my %tables = map { ( $_->{table} => 1 ) } @parents;
        my $target = _foreign_key_target( $references, $field );
        $tables{ $target->{relation} } = 1
          if $target
          && !
          grep { Selecto::Identifier::same_table( $_, $target->{relation} ) }
          keys %tables;
        push @choices, { field => $field, parents => \@parents }
          if @parents
          && keys(%tables) > 1
          && ( $target || grep { @{ $_->{conditions} // [] } } @parents );
    }
    $references->{parent_choices} = \@choices;
    return $references;
}

# The root's tenant columns: source.tenant_field and writes.scope.tenant.field.
# Two distinct columns make a two-column root.
sub _root_tenant_fields {
    my ( $tenant_field, $scope ) = @_;
    my %fields =
      map { ( defined($_) && !ref($_) ? ( "$_" => 1 ) : () ) } $tenant_field,
      $scope ? $scope->{field} : undef;
    return [ sort keys %fields ];
}

sub _declared_foreign_keys {
    my ($writes) = @_;
    my $constraints = ref($writes) eq 'HASH' ? $writes->{constraints} : undef;
    return {}
      unless ref($constraints) eq 'HASH'
      && defined( $constraints->{foreign_keys} );
    Selecto::Error->throw( 'invalid_domain',
        'writes.constraints.foreign_keys must be an object' )
      unless ref( $constraints->{foreign_keys} ) eq 'HASH';
    return $constraints->{foreign_keys};
}

# {field => constant} of the declared defaults of the written fields.
sub _declared_defaults {
    my ($writes) = @_;
    my $fields = ref($writes) eq 'HASH' ? $writes->{fields} : undef;
    return {} unless ref($fields) eq 'HASH';
    return {
        map { ( $_ => $fields->{$_}{default} ) }
        grep {
            my $default =
              ref( $fields->{$_} ) eq 'HASH' ? $fields->{$_}{default} : undef;
            defined($default)
              && ( !ref($default) || JSON::PP::is_bool($default) )
        } keys %$fields
    };
}

# {column => declared type} of a contract relation (types left out when a
# column declares none).
sub _column_types {
    my ($relation) = @_;
    my $columns = ref($relation) eq 'HASH'
      && ref( $relation->{columns} ) eq 'HASH' ? $relation->{columns} : {};
    return {
        map {
            my $type =
              ref( $columns->{$_} ) eq 'HASH'
              ? $columns->{$_}{type}
              : $columns->{$_};
            defined($type) && !ref($type) ? ( "$_" => "$type" ) : ()
        } keys %$columns
    };
}

# The declared types a referenced relation gives a guarded column: from the
# written relation itself when it references its own table, and from every
# schema of that table. A reference guard compares the column with the
# trusted tenants by its own type, never by the written relation's.
sub _referenced_column_types {
    my ( $references, $relation, $column ) = @_;
    my @types =
      map  { defined( $_->{types}{$column} ) ? ( $_->{types}{$column} ) : () }
      grep { Selecto::Identifier::same_table( $_->{table}, $relation ) }
      @{ $references->{schemas} // [] };
    push @types, $references->{types}{$column}
      if Selecto::Identifier::same_table( $relation, $references->{table} )
      && defined( ( $references->{types} // {} )->{$column} );
    return @types;
}

sub _schema_tenancy {
    my ($schemas) = @_;
    return [
        map {
            my $schema = $schemas->{$_};
            ref($schema) eq 'HASH'
              ? {
                table        => $schema->{source_table} // $_,
                tenant_field => (
                    defined( $schema->{tenant_field} )
                      && !ref( $schema->{tenant_field} )
                  )
                ? $schema->{tenant_field}
                : undef,
                static => defined( $schema->{values} ) ? 1 : 0,
                types  => _column_types($schema),
                stores => {
                    map { ( defined($_) && !ref($_) ? ( "$_" => 1 ) : () ) } (
                        ref( $schema->{fields} ) eq 'ARRAY'
                        ? @{ $schema->{fields} }
                        : ()
                    ),
                    (
                        ref( $schema->{columns} ) eq 'HASH'
                        ? keys %{ $schema->{columns} }
                        : ()
                    )
                },
              }
              : ()
        } sort keys %$schemas
    ];
}

sub _null_value {
    my ($value) = @_;
    return 1 unless defined $value;
    return
         ref($value) eq 'Selecto::Write::Expression'
      && $value->kind eq 'literal'
      && !defined $value->arguments->[0] ? 1 : 0;
}

# TW-05: on a write with trusted tenants, every assigned reference to tenant
# data gets a guard: the adapter writes only when the referenced row exists
# in one of those tenants, inside the same statement, so another tenant's
# parent and a missing one are refused alike. A reference to a table that all tenants
# share, or in a domain without tenants, needs an existing row. References are declared by
# writes.constraints.foreign_keys (its references.tenant_field names the
# referenced tenant column, or false for a relation every tenant shares) or
# by the owner key of a direct to-one association. A tenant-scoped write that
# assigns a reference whose tenancy the domain does not record fails closed,
# as in the Elixir core (foreign_key_tenant_scope_undeclared).
#
# "sources" names, for each field that a graph binds, the table and the column
# that its value comes from. That row is one the same graph has just held to its
# limits; the field's references to other tables are guarded, by a guard marked
# "bound" whose value the graph sets later (Selecto::SQL::_with_bound_guards).
# "below" names them for an update too, which finds its rows by them.
#
# A row of a graph without a tenant column belongs to the tenant of the rows above
# it, "tenanted" says so. "graph" is the domain of the root.
sub _foreign_key_guards {
    my ( $references, $command, $sets, $limit, %details ) = @_;
    my $sources       = delete( $details{sources} ) // {};
    my $below         = delete( $details{below} )   // {};
    my $graph         = delete $details{graph};
    my $above         = delete $details{tenanted};
    my $lineage       = delete $details{lineage};
    my $engine_scopes = delete $details{engine_scopes} // {};
    _assert_reference_agreement( $references, undef, %details );
    return [] if $command->operation eq 'delete';

    # One trusted set, or (on a two-column root) a set per root tenant column.
    my $columns       = ref($sets) eq 'HASH' ? $sets->{columns} : undef;
    my $tenants       = ref($sets) eq 'HASH' ? $sets->{any}     : $sets;
    my $assignments   = $command->assignments;
    my $tenant_scoped = $references->{tenant_data} || $above;
    my $relation      = $command->relation;
    my ( @candidates, %declared );
    my $work   = Selecto::OperationBudget->new( code => 'invalid_domain' );
    my $output = Selecto::OperationBudget->new( code => 'invalid_write' );
    my $foreign_keys = $references->{foreign_keys};

    for my $choice ( @{ $references->{parent_choices} } ) {
        my $source = $below->{ $choice->{field} };
        _require_known_choice(
            $references, $choice, $command, $source,
            relation => $relation,
            %details
        ) if _held_choice( $references, $choice, $source, $tenant_scoped );
    }

# A host may admit several tenants, or any. The references of a row are then held to
# the tenant of that row.
    my $any = _any_tenant( $references, $columns, $tenants, $limit, $lineage );
    if ($any) {
        my $limited = $limit;
        $limit = sub { return $limited->(@_) // $any };
    }
    my $rows = _row_tenants(
        $references, $command, $columns, $tenants,
        $limit,      $lineage, \%details
    );

# A column that a reference compares with a scope of the other table has the value
# of the engine's scope.
    my $scopes_agree = sub {
        my ($target) = @_;
        return unless ref( $target->{on_scopes} ) eq 'HASH';
        my $tscopes =
          ref( $target->{scopes} ) eq 'HASH' ? $target->{scopes} : {};
        my %col_to_scope = map { $tscopes->{$_} => $_ } keys %$tscopes;
        for my $local_col ( sort keys %{ $target->{on_scopes} } ) {
            next unless exists $assignments->{$local_col};
            my $tcol  = $target->{on_scopes}{$local_col};
            my $sname = $col_to_scope{$tcol};
            next unless defined $sname;
            my $want_val =
              $sname eq 'tenant'
              ? ( $tenants ? $tenants->[0] : $engine_scopes->{tenant} )
              : $engine_scopes->{$sname};
            next unless defined $want_val;
            my $got_val = $assignments->{$local_col};
            _guard_mismatch($command)
              if !defined($got_val) || "$got_val" ne "$want_val";
        }
        return;
    };
    for my $field ( sort keys %$foreign_keys ) {
        $work->consume_count( 'max_expression_nodes', 1,
            label => 'foreign-key work' );
        $declared{$field} = 1;
        next unless exists( $assignments->{$field} ) || $sources->{$field};
        $work->consume_count(
            'max_expression_nodes',
            scalar( @{ $references->{schemas} } ),
            label => 'foreign-key work'
        );
        my $spec   = $foreign_keys->{$field};
        my $target = ref($spec) eq 'HASH' ? $spec->{references} : undef;
        Selecto::Write::Limits->refuse_conditional_reference( $field, $spec,
            %details )
          if $sources->{$field} || !_null_value( $assignments->{$field} );
        Selecto::Error->throw(
            'invalid_domain',
            'foreign key references must name a relation and field',
            {
                code     => 'invalid_foreign_key',
                field    => $field,
                relation => $relation,
                %details
            },
          )
          unless ref($target) eq 'HASH'
          && grep(
            {        defined( $target->{$_} )
                  && !ref( $target->{$_} )
                  && "$target->{$_}" =~ /\A[A-Za-z_][A-Za-z0-9_.]*\z/ }
            qw(relation field) ) == 2;
        my $candidate = {
            field         => $field,
            relation      => "$target->{relation}",
            target_field  => "$target->{field}",
            declared      => 1,
            tenancy       => _declared_tenancy( $references, $target, $graph ),
            context_owned => ref( $spec->{source} ) ? 1 : 0,
            (
                ref( $target->{scopes} ) eq 'HASH'
                ? ( target_scopes => $target->{scopes} )
                : ()
            ),
            (
                ref( $spec->{v3_where} ) eq 'ARRAY'
                ? ( v3_where => $spec->{v3_where} )
                : ()
            ),
        };
        $scopes_agree->($target);
        my ($matched_assoc) = grep {
            $_->{owner_key} eq $field
              && Selecto::Identifier::same_table( $_->{table},
                $candidate->{relation} )
              && defined( $_->{source_scope_key} )
              && defined( $_->{target_scope_key} )
              && $_->{source_scope_key} ne $_->{target_scope_key}
        } _guarded_associations($references);
        $candidate->{association} = $matched_assoc if $matched_assoc;

        # An association that pairs the tenant of the root with a column of that
        # table says that the table has tenants.
        $candidate->{tenancy} = [ 'error', 'foreign_key_tenant_field_conflict' ]
          if $candidate->{tenancy}[0] eq 'shared'
          && grep {
            my $own = $_->{source_scope_key};
            $_->{authored_scope}
              && defined($own)
              && defined( $_->{table} )
              && Selecto::Identifier::same_table( $_->{table},
                $candidate->{relation} )
              && grep { $_ eq $own }
              @{ $references->{root_tenant_fields} // [] }
          } @{ $references->{associations} };

        # A foreign key that records no tenancy of its own does not drop the
        # Tenancy an association on the same owner key records:
        # its context-owned existence-only exemption applies only when
        # nothing declares the target's tenancy.
        if ( $candidate->{tenancy}[0] eq 'undeclared' ) {
            my ($association) = grep {
                $_->{owner_key} eq $field
                  && Selecto::Identifier::same_table( $_->{table},
                    $candidate->{relation} )
            } _guarded_associations($references);
            my $tenancy =
              $association
              ? _association_tenancy( $references, $association )
              : undef;
            @{$candidate}{qw(tenancy association)} = ( $tenancy, $association )
              if $tenancy && $tenancy->[0] eq 'tenant';
        }
        push @candidates, $candidate;
    }
    my %conditional_choice = map { ( $_->{field} => 1 ) } grep {
        @{ $_->{parents} // [] }
          && !grep {
              !grep { defined( $_->{right_literal} ) } @{ $_->{conditions} // [] }
          } @{ $_->{parents} }
    } @{ $references->{parent_choices} // [] };
    for my $association ( _guarded_associations($references) ) {
        $work->consume_count( 'max_expression_nodes', 1,
            label => 'foreign-key work' );
        my $field = $association->{owner_key};
        next if $conditional_choice{$field} && $association->{conditional};
        next
          if $declared{$field}
          || !exists( $assignments->{$field} ) && !$sources->{$field};
        my $tenancy = _association_tenancy( $references, $association );

# The association names the row by another field than its key, and no foreign key
# is declared: there may be none. One of another tenant is refused.
        my $optional = defined( $association->{related_key} )
          && $association->{related_key} ne
          ( $association->{target_primary_key} // 'id' );
        next
          if $optional
          && ( $tenancy->[0] eq 'shared'
            || _keyed_per_tenant( $references, $association ) );
        push @candidates,
          {
            field        => $field,
            relation     => $association->{table},
            target_field => $association->{related_key}
              // $association->{target_primary_key} // 'id',
            tenancy     => $tenancy,
            association => $association,
            ( $optional ? ( outside => 1, optional => 1 ) : () ),
          };
    }

    # The key of the row itself may be the key of another tenant's row too.
    for my $association ( _key_associations($references) ) {
        $work->consume_count( 'max_expression_nodes', 1,
            label => 'foreign-key work' );
        my $field = $association->{owner_key};
        next
          if (
            $declared{$field}
            && (
                (
                    exists( $assignments->{$field} )
                    && !_null_value( $assignments->{$field} )
                )
                || $sources->{$field}
            )
          )
          || $command->operation eq 'update'
          && ( !exists( $assignments->{$field} )
            || _names_same_row( $references, $command ) );
        my $tenancy = _association_tenancy( $references, $association );
        _unsaid_owner(
            $association,
            field    => $field,
            relation => $relation,
            %details
          )
          if $tenancy->[0] eq 'undeclared'
          && $tenant_scoped
          && !$association->{owned}
          && _unrecorded_tenancy( $references, $association->{table} )->[0] eq
          'undeclared';
        next unless $tenancy->[0] eq 'tenant';
        push @candidates,
          {
            field        => $field,
            relation     => $association->{table},
            target_field => $association->{related_key},
            tenancy      => $tenancy,
            association  => $association,
            outside      => 1,
          };
    }

    $_->{tenancy} = _unrecorded_tenancy( $references, $_->{relation} )
      for grep { $_->{tenancy}[0] eq 'undeclared' } @candidates;
    my @composite;
    for my $spec ( @{ $references->{composite_keys} // [] } ) {
        $work->consume_count(
            'max_expression_nodes',
            scalar( @{ $spec->{keys} } ),
            label => 'foreign-key work'
        );
        my $candidate =
          _composite_candidate( $references, $command, $spec, $sources, $graph,
            %details ) // next;
        $scopes_agree->( $spec->{references} );
        push @composite, $candidate;
    }

    # A bound value names the row that it comes from. Beside a declaration of
    # that reference, an association with conditions is another reading of the
    # field (a customer's or a vendor's note), which this row does not have.
    my %own_source;
    for my $candidate (@candidates) {
        my $source = $sources->{ $candidate->{field} } // next;
        $candidate->{own_source} = $own_source{ $candidate->{field} } = 1
          if $candidate->{relation} eq $source->{relation}
          && $candidate->{target_field} eq $source->{key};
    }
    @candidates = grep {
        !$_->{own_source}
          && !( $own_source{ $_->{field} }
            && ( $_->{association} // {} )->{conditional} )
    } @candidates;
    push @candidates, @composite;

    # Without a trusted tenant only a limit of the host on one of the
    # tenant columns holds the referenced row.
    my $bounded = sub {
        my ($tenant_field) = @_;
        return $tenants || grep { defined $limit->( undef, $_ ) } $tenant_field,
          $columns ? keys %$columns : ();
    };

    # Each guarded column of the referenced row and the set it must lie
    # in: the one trusted set, or on a two-column root the set of the root
    # column it pairs with. A column whose root column no set bounds refuses the
    # write: the referenced row may be another tenant's.
    my $held = sub {
        my ($candidate) = @_;
        my ( $kind, $tenant_field ) = @{ $candidate->{tenancy} };
        my %where =
          ( field => $candidate->{field}, relation => $relation, %details );

        # Scope keys on a tenant column of the writing domain (in Domain v3,
        # both refers_to and associations pair rows.tenant by role name).
        my $association = $candidate->{association} // {};
        my $authored =
          ( $association->{authored_scope}
              && grep { $_ eq ( $association->{source_scope_key} // '' ) }
              @{ $references->{root_tenant_fields} // [] } )
          || ( $candidate->{declared}
            && ref( $candidate->{target_scopes} ) eq 'HASH'
            && defined( $candidate->{target_scopes}{tenant} )
            && @{ $references->{root_tenant_fields} // [] } );
        my @conditions =
          $kind ne 'tenant'
          ? ()
          : !$columns ? (
            map { defined( $_->[1] ) ? $_ : () } [
                $tenant_field,
                $limit->(
                    $tenants,                 $tenant_field,
                    $candidate->{tenancy}[2], $authored
                ),
                _own_tenant(
                    $references, $tenant_field, $candidate->{tenancy}[2]
                )
            ]
          )
          : map {
            my $set = $limit->( $columns->{ $_->[1] }, @$_, $authored );
            Selecto::Error->throw(
                'missing_tenant_scope',
'a referenced table with two tenant columns needs a value for each',
                {
                    %where,
                    referenced   => $candidate->{relation},
                    tenant_field => $_->[0]
                },
            ) unless $set;
            [ $_->[0], $set, $_->[1] ]
          } _tenant_pairs( $references, $candidate, [ sort keys %$columns ],
            %where );
        Selecto::Error->throw(
            'missing_tenant_scope',
'no trusted tenant set bounds the root tenant column this reference pairs with',
            {
                %where,
                referenced   => $candidate->{relation},
                tenant_field => $tenant_field
            },
        ) if $kind eq 'tenant' && !@conditions;
        Selecto::Error->throw(
            'missing_tenant_scope',
            'the tenants that this reference may name cannot be told from the'
              . " domain's conditions: limit its tenant column with eq or in",
            {
                %where,
                referenced   => $candidate->{relation},
                tenant_field => $tenant_field
            },
        ) if grep { !@{ $_->[1] } } @conditions;
        return @conditions;
    };

    # One of them as a guard names it, with the referenced column's declared
    # type, when every declaration of it agrees; adapters compare an undeclared
    # or text column exactly.
    my $within = sub {
        my ( $candidate, $condition ) = @_;
        my $type =
          _agreed_type( $references, $candidate->{relation}, $condition->[0] );
        return {
            tenant_field => $condition->[0],
            tenants      => [ @{ $condition->[1] } ],
            ( defined($type) ? ( tenant_type => $type ) : () )
        };
    };

 # A new row may refer to itself, as a manager who has no other one: there is no
 # stored row to look for, and it has its own tenant.
    my $value_is_own = sub {
        my ( $candidate, $value ) = @_;
        my $key = $candidate->{target_field};
        return 0
          if $command->operation eq 'update'
          || $candidate->{more_keys} && $command->operation ne 'insert'
          || grep( {
                my $own = $assignments->{ $_->{target_field} };
                !defined( $_->{value} )
                  || !_known_assignment($own)
                  || ( _literal_value($own) // '' ) ne "$_->{value}"
          } @{ $candidate->{more_keys} // [] } )
          || $candidate->{outside}
          || ref($value)
          || !defined($value)
          || !Selecto::Identifier::same_table(
            $candidate->{relation},
            $references->{table}
          )
          || ( $candidate->{association} // {} )->{conditional}
          || !_known_assignment( $assignments->{$key} );
        my $own = _literal_value( $assignments->{$key} );
        return 0 if !defined($own) || ref($own) || "$own" ne "$value";
        my $paired = $candidate->{tenancy}[2];
        return 0
          if $candidate->{tenancy}[0] eq 'tenant'
          && defined($paired)
          && $paired ne $candidate->{tenancy}[1];
        return $command->operation eq 'insert'
          || grep { $_ eq $key }
          @{ $command->metadata->{conflict_target} // [] };
    };
    my ( %seen, @guards );
    for my $candidate (@candidates) {
        $work->consume_count( 'max_expression_nodes', 1,
            label => 'foreign-key work' );
        my ( $kind, $tenant_field ) = @{ $candidate->{tenancy} };
        my $bound = $sources->{ $candidate->{field} } ? 1 : 0;
        my $value = $assignments->{ $candidate->{field} };
        $value = $value->kind eq 'literal' ? $value->arguments->[0] : $value
          if blessed($value) && $value->isa('Selecto::Write::Expression');
        $value = undef if $bound;

        # The database makes the key of a new row that names none: it is
        # checked when the row is written.
        my $generated =
             $candidate->{outside}
          && !$candidate->{optional}
          && !$bound
          && $command->operation ne 'update'
          && ( !defined($value) || ref($value) && $value->kind eq 'default' )
          ? 1
          : 0;
        $value = undef if $generated;

        # A null reference names no parent.
        next unless defined($value) || $bound || $generated;
        my %where =
          ( field => $candidate->{field}, relation => $relation, %details );
        Selecto::Error->throw(
            'invalid_domain',
            'foreign-key tenant scope is invalid',
            {
                %where,
                code       => $tenant_field,
                referenced => $candidate->{relation}
            },
        ) if $kind eq 'error';
        if ( $kind eq 'undeclared' ) {
            _undeclared_reference( $candidate, %where )
              if $tenant_scoped && !$candidate->{context_owned};

            # Without a tenant an association with conditions stays unchecked.
            next if ( $candidate->{association} // {} )->{conditional};
        }
        if ( $kind eq 'tenant' && !$tenants ) {
            Selecto::Error->throw(
                'missing_tenant_scope',
'a foreign key to a tenant-scoped relation requires a trusted tenant',
                {
                    %where,
                    referenced   => $candidate->{relation},
                    tenant_field => $tenant_field
                },
            ) if $candidate->{declared} && !$bounded->($tenant_field);

            next unless $bounded->($tenant_field);
        }

        # The value is to be checked, so every association on its field must
        # name the same relation, those with conditions too.
        _assert_reference_agreement( $references, $candidate->{field},
            %details )
          unless $candidate->{more_keys};
        Selecto::Error->throw( 'invalid_write',
            'a reference must be given as a literal value', \%where, )
          if ref($value);

        my @conditions = $held->($candidate);
        my $tscopes    = $candidate->{target_scopes};
        if ( ref($tscopes) eq 'HASH' && keys %$tscopes > 1 ) {
            my %have_col = map { $_->[0] => 1 } @conditions;
            for my $sname ( sort keys %$tscopes ) {
                next if $sname eq 'tenant';
                my $scol = $tscopes->{$sname};
                next if $have_col{$scol};
                if ( defined( my $sval = $engine_scopes->{$sname} ) ) {
                    push @conditions, [ $scol, [$sval] ];
                    $have_col{$scol} = 1;
                }
                elsif ( my $pin_vals = $limit->( undef, $scol ) ) {
                    push @conditions, [ $scol, $pin_vals ];
                    $have_col{$scol} = 1;
                }
            }
        }
        my $itself = $value_is_own->( $candidate, $value );
        my $key    = join "\0", @{$candidate}{qw(field relation target_field)},
          $candidate->{outside} // 0, ( map { $_->[0] } @conditions ),
          map { @{$_}{qw(field target_field)} }
          @{ $candidate->{more_keys} // [] };
        next if $seen{$key}++;
        if ( grep { @{ $_->[1] } > 1 } @conditions ) {
            Selecto::Error->throw(
                'missing_tenant_scope',
                'a reference by several columns needs one tenant',
                { %where, referenced => $candidate->{relation} }
            ) if $candidate->{more_keys};
            my @of_row = $rows->{guard}->( $candidate, \@conditions, $within );
            next if $itself;
            $output->check_tree( $_, label => 'foreign-key guards' )
              for @of_row;
            push @guards, @of_row;
            next
              if @of_row && !$candidate->{outside} && !grep { $_->{conflict} }
              @of_row;
            @conditions =
              grep { !$any || $_->[1] != $any } $rows->{given}->(@conditions);
            next unless @conditions;
        }
        next if $itself;
        my ( $first, @more ) = @conditions;

        my $guard = {
            field        => $candidate->{field},
            relation     => $candidate->{relation},
            target_field => $candidate->{target_field},
            value        => $value,
            (
                $candidate->{more_keys}
                ? ( more_keys => $candidate->{more_keys} )
                : ()
            ),
            ( $candidate->{outside}  ? ( outside   => 1 ) : () ),
            ( $candidate->{optional} ? ( optional  => 1 ) : () ),
            ( $generated             ? ( generated => 1 ) : () ),
            ( $bound                 ? ( bound     => 1 ) : () ),
            (
                ref( $candidate->{v3_where} ) eq 'ARRAY'
                ? ( v3_where => $candidate->{v3_where} )
                : ()
            ),
            ( $first ? %{ $within->( $candidate, $first ) } : () ),
            (
                @more
                ? ( more_tenant_fields =>
                      [ map { $within->( $candidate, $_ ) } @more ] )
                : ()
            ),
        };
        $output->check_tree( $guard, label => 'foreign-key guards' );
        push @guards, $guard;
    }
    for my $guard (
        @{ $references->{parent_choices} }
        ? _parent_choice_guards( $references, $command, $below, $bounded,
            $held, $within,
            $tenant_scoped ? { relation => $relation, %details } : undef,
            $rows )
        : (),
        $rows->{below}->()
      )
    {
        $output->check_tree( $guard, label => 'foreign-key guards' );
        push @guards, $guard;
    }
    return \@guards;
}

# The reference by several columns that a write gives, undef where it gives none: a column
# that is empty names no row. An update may leave some of them as they are stored. A new
# row, and one that an upsert may find, needs all: what the database would put there is
# not known.
sub _composite_candidate {
    my ( $references, $command, $spec, $sources, $graph, %details ) = @_;
    my $assignments = $command->assignments;
    my @keys        = @{ $spec->{keys} };
    my @given =
      grep { exists( $assignments->{ $_->[0] } ) || $sources->{ $_->[0] } }
      @keys;
    return
      if !@given
      || grep {
        !$sources->{ $_->[0] }
          && _null_value( $assignments->{ $_->[0] } )
      } @given;
    my $target = $spec->{references};
    my %where  = (
        relation   => $command->relation,
        fields     => [ map { $_->[0] } @keys ],
        referenced => $target->{relation},
        %details
    );
    Selecto::Error->throw(
        'unsupported_feature',
'these columns lead to several tables, and nothing says which one is meant',
        \%where
    ) if $spec->{tables} > 1;
    my $operation = $command->operation;

    if ( $operation ne 'update' ) {
        my %updated = map { ( $_ => 1 ) }
          @{ $command->metadata->{upsert_update_fields} // [] };
        my $changed = grep { $updated{ $_->[0] } } @keys;
        Selecto::Error->throw(
            'invalid_write',
'a reference by several columns is given with all of them, or with an empty one',
            \%where
          )
          if @given < @keys
          || $operation eq 'upsert' && $changed && $changed < @keys;
    }
    my %given = map { ( $_->[0] => 1 ) } @given;
    my @parts = map {
        my ( $field, $there ) = @$_;
        my $value = $assignments->{$field};
        my $known = $given{$field} && !$sources->{$field};
        Selecto::Error->throw(
            'invalid_write',
            'a reference must be given as a literal value',
            { %where, field => $field }
        ) if $known && !_known_assignment($value);
        {
            field        => $field,
            target_field => $there,
            (
                  $sources->{$field} ? ( bound => 1 )
                : $known             ? ( value => _literal_value($value) )
                :                      ( stored => $command->relation )
            )
        }
    } @keys;

    # The guard is named by a column that the write gives, a bound one first.
    my ($first) =
      ( ( grep { $_->{bound} } @parts ), ( grep { !$_->{stored} } @parts ) );
    return {
        field        => $first->{field},
        relation     => "$target->{relation}",
        target_field => $first->{target_field},
        declared     => 1,
        tenancy      => _declared_tenancy( $references, $target, $graph ),
        (
            ref( $target->{scopes} ) eq 'HASH'
            ? ( target_scopes => $target->{scopes} )
            : ()
        ),
        more_keys => [ grep { $_ != $first } @parts ],
    };
}

# The tenant column of the writing relation that a referenced tenant column is compared
# with: the one that its declaration pairs, else that of the same name, else the only one.
sub _own_tenant {
    my ( $references, $column, $paired ) = @_;
    my @own   = @{ $references->{root_tenant_fields} // [] };
    my ($own) = grep { defined($paired) && $_ eq $paired } @own;
    ($own) = grep { $_ eq $column } @own unless defined $own;
    return $own // ( @own == 1 ? $own[0] : undef );
}

# The set of a tenant column that nothing limits, for a row that belongs to a tenant: it
# has no values, and counts as several. Undefined where the host names any tenant.
sub _any_tenant {
    my ( $references, $columns, $tenants, $limit, $lineage ) = @_;
    my @own = @{ $references->{root_tenant_fields} // [] };
    return if !@own && !@{ ( $lineage // {} )->{columns} // [] };
    return
      if $tenants
      || grep { defined $limit->( $columns ? $columns->{$_} : undef, $_ ) }
      @own;
    return [ undef, undef ];
}

# What the guards of a write need of the tenant of the row that it writes, where the
# host admits several:
#   given    conditions on referenced tenant columns, with the one tenant that the write
#            gives to a new row
#   guard    the guards that compare a referenced row with the row itself
#   below    those that hold a row of a graph to the tenant of the row above it
#   lineage  the way up to a row with a tenant, for a row without a tenant column
sub _row_tenants {
    my ( $references, $command, $columns, $tenants, $limit, $lineage, $details )
      = @_;
    my $assignments = $command->assignments;
    my $operation   = $command->operation;
    my @own         = @{ $references->{root_tenant_fields} // [] };
    my $edge        = $lineage;
    $lineage = undef if @own;
    my %updated =
      map { ( $_ => 1 ) } $operation eq 'update' ? keys %$assignments
      : $operation eq 'upsert' ? grep { !ref }
      @{ $command->metadata->{upsert_update_fields} // [] }
      : ();
    my %several = map {
        my $set = $limit->( $columns ? $columns->{$_} : $tenants, $_ );
        $set && @$set != 1 ? ( $_ => $set ) : ()
    } @own;
    my $refuse = sub {
        my ( $relation, $column ) = @_;
        Selecto::Error->throw(
            'missing_tenant_scope',
'the write must name the tenant of this row: what it refers to may be of another one',
            {
                %$details,
                relation     => $references->{table},
                referenced   => $relation,
                tenant_field => $column
            }
        );
    };
    my $literal = sub {
        my $value = $assignments->{ $_[0] };
        $value = $value->arguments->[0]
          if blessed($value)
          && $value->isa('Selecto::Write::Expression')
          && $value->kind eq 'literal';
        return defined($value) && !ref($value) ? $value : undef;
    };
    my $own = sub {
        my ( $candidate, $condition, @known ) = @_;
        my $column = $condition->[2];
        undef $column
          if defined($column) && @known && !grep { $_ && $_->{$column} } @known;
        return $column // $refuse->( $candidate->{relation}, $condition->[0] );
    };
    my $above = sub {
        my ( $candidate, @conditions ) = @_;
        return map {
            my $column = $_->[0];
            my $of = _own_tenant( { root_tenant_fields => $lineage->{columns} },
                $column ) // $refuse->( $candidate->{relation}, $column );
            {
                column => $of,
                target => $column,
                steps  => $lineage->{steps},
                type   =>
                  _agreed_type( $references, $candidate->{relation}, $column )
            }
        } @conditions;
    };

    # A new row has the tenant that the write gives it.
    my $value = sub {
        my ( $candidate, $condition ) = @_;
        my $column = $own->( $candidate, $condition );
        return $literal->($column)
          // $refuse->( $candidate->{relation}, $condition->[0] );
    };
    my %rows = (
        own     => $own,
        above   => $above,
        lineage => $lineage,
    );
    $rows{given} = sub {
        return map {
            @{ $_->[1] } == 1 ? $_
              : $_->[2] && defined( $literal->( $_->[2] ) )
              ? [ $_->[0], [ $literal->( $_->[2] ) ], $_->[2] ]
              : $_
        } @_;
    };
    $rows{guard} = sub {
        my ( $candidate, $conditions, $within ) = @_;
        my @one     = grep { @{ $_->[1] } == 1 } @$conditions;
        my @several = grep { @{ $_->[1] } > 1 } @$conditions;
        my @above   = $lineage ? $above->( $candidate, @several ) : ();
        my $guard   = sub {
            my ( $new, %flags ) = @_;
            return {
                field => $candidate->{field},
                %flags,
                ( $candidate->{outside} ? ( may_be_absent => 1 ) : () ),
                parents => [
                    {
                        relation => $candidate->{relation},
                        key      => $candidate->{target_field},
                        tenants => [ map { $within->( $candidate, $_ ) } @one ],
                        ( @above ? ( above => \@above ) : () ),
                        conditions => [
                            $lineage ? () : map {
                                my $column = $own->( $candidate, $_ );
                                my $given  = $new || $updated{$column};
                                $value->( $candidate, $_ ) if $given;
                                my $type =
                                  _agreed_type( $references,
                                    $candidate->{relation},
                                    $_->[0] );
                                {
                                    from   => $given ? 'given' : 'stored',
                                    left   => $column,
                                    right  => $_->[0],
                                    op     => 'eq',
                                    open   => 0,
                                    tenant => 1,
                                    ( defined($type) ? ( type => $type ) : () ),
                                }
                            } @several
                        ],
                    }
                ],
            };
        };
        return $guard->( 0, new_key => 1 )
          if $operation eq 'update'
          && ( $lineage
            || grep { !$updated{ $own->( $candidate, $_ ) } } @several );
        if ($lineage) {
            return $guard->( 1, new_key => 1 ) if $operation eq 'insert';
            return (
                $guard->( 1, new_key => 1 ),
                $updated{ $candidate->{field} }
                ? $guard->( 0, conflict => 1, new_key => 1 )
                : ()
            );
        }
        $value->( $candidate, $_ ) for @several;
        return () if $operation ne 'upsert' || !$updated{ $candidate->{field} };
        return $guard->( 0, conflict => 1, new_key => 1 );
    };

    # A row with a tenant column below another one has the tenant of that one.
    $rows{below} = sub {
        my @held =
          grep { $several{$_} && ( $operation ne 'update' || $updated{$_} ) }
          @own;
        return () unless $edge && @held;

        # Nothing limits the write, and the row above belongs to no tenant.
        return ()
          if !@{ $edge->{columns} } && !grep { defined }
          map { @{ $several{$_} } } @held;
        my $step  = $edge->{steps}[0];
        my $guard = sub {
            my ( $given, %flags ) = @_;
            return {
                field => $step->{child_key},
                %flags,
                parents => [
                    {
                        relation   => $step->{relation},
                        key        => $step->{key},
                        tenants    => [],
                        conditions => [
                            map {
                                my $of =
                                  @{ $edge->{steps} } == 1
                                  ? _own_tenant(
                                    { root_tenant_fields => $edge->{columns} },
                                    $_
                                  )
                                  : undef;
                                $refuse->( $step->{relation}, $_ )
                                  if !defined($of)
                                  || $given->{$_} && !defined( $literal->($_) );
                                {
                                    from   => $given->{$_} ? 'given' : 'stored',
                                    left   => $_,
                                    right  => $of,
                                    op     => 'eq',
                                    open   => 0,
                                    tenant => 1
                                }
                            } @held
                        ],
                    }
                ],
            };
        };
        return $guard->( \%updated ) if $operation eq 'update';
        return (
            $guard->( { map { ( $_ => 1 ) } @own }, new_key => 1 ),
            $operation eq 'upsert' ? $guard->( \%updated, conflict => 1 ) : ()
        );
    };
    return \%rows;
}

# The referenced row may be another tenant's, and nothing can tell.
sub _undeclared_reference {
    my ( $candidate, %where ) = @_;
    Selecto::Error->throw(
        'invalid_domain',
'a reference on a tenant-scoped write must declare the referenced relation\'s tenant field',
        {
            %where,
            field      => $candidate->{field},
            code       => 'foreign_key_tenant_scope_undeclared',
            referenced => $candidate->{relation},
            required   => [ 'references', 'tenant_field' ]
        },
    );
}

# The row's key may be that of another tenant's row in a table with the same key.
sub _unsaid_owner {
    my ( $association, %where ) = @_;
    Selecto::Error->throw(
        'invalid_domain',
'another table has the same primary key, and the domain does not say whose its rows are: '
          . 'write "ownership": "owned" on the association if each belongs to the written row, tenant_field if the table has one, '
          . 'or a foreign key with "tenant_field": false if all tenants share it (its row must then exist before this one)',
        {
            %where,
            code       => 'foreign_key_tenant_scope_undeclared',
            referenced => $association->{table},
        },
    );
}

# The declared type that every declaration of a referenced column agrees on.
sub _agreed_type {
    my %types =
      map { ( lc($_) => 1 ) } _referenced_column_types(@_);
    return keys(%types) == 1 ? ( keys %types )[0] : undef;
}

# Guards of a key that conditions take to different tables (_with_parent_choices),
# as with a note that belongs to a customer or to a vendor by its type. The row of
# the parent decides, so the statement compares it with the row as it will be:
#  - Below a parent the key is that of the row that the graph names, which has
#    to meet the conditions of an association to its table.
#  - A write of the row alone that gives a field of the conditions and not the key
#    needs a row of any of the tables that has the stored key and fits. A key of
#    NULL names no parent, and a primary key that the tables share may be the key
#    of no other row.
#  - A write of the row alone that gives a declared foreign key needs such a row too,
#    with the key that it gives. The guards above ask for a row of the key's own
#    table only, and the conditions may take the same value to another one.
# Any other key that is given is held to the guards above. A write that gives neither
# such a key nor a field of the conditions is not checked. A write that is held to a
# tenant has to tell the tables apart (_require_known_choice). Else a value that is not
# known before the write (left out of a new row, or an expression) leaves its condition
# out.
#
# "parents" lists the associations: any one is enough. Each of their conditions says
# whether its value is assigned or that of the stored row. "conflict" marks the guard
# of the row that an upsert changes. "scoped" has the error details of a write that
# belongs to a tenant: its parent may be in no table without a declared tenant.
sub _parent_choice_guards {
    my ( $references, $command, $below, $bounded, $held, $within, $scoped,
        $rows )
      = @_;
    my $assignments = $command->assignments;
    my $operation   = $command->operation;
    my @own         = @{ $references->{root_tenant_fields} // [] };
    my %known       = map { ( $_ => 1 ) }
      grep { _known_assignment( $assignments->{$_} ) } keys %$assignments;
    my @guards;
    for my $choice ( @{ $references->{parent_choices} } ) {
        my $field   = $choice->{field};
        my $source  = $below->{$field};
        my @parents = grep {
                !$source
              || $_->{table} eq $source->{relation}
              && ( $_->{related_key} // $_->{target_primary_key} // 'id' ) eq
              $source->{key}
        } @{ $choice->{parents} };
        my @read =
          map { $_->{left} } map { @{ $_->{conditions} // [] } } @parents;
        my $add = sub {
            my ( $stored, $given, %flags ) = @_;
            return unless $flags{new_key} || grep { $given->{$_} } @read;

       # A row that an association without conditions finds says nothing of the
       # others: which table the new values name is not known, as for a new key.
            my $own_key = $field eq ( $references->{primary_key} // '' );
            if (
                   !$source
                && !$own_key
                && ( grep { !@{ $_->{conditions} // [] } } @parents )
                && (
                    $scoped
                    || grep { $_->[0] eq 'tenant' && $bounded->( $_->[1] ) }
                    map { _parent_tenancy( $references, $field, $_ ) } @parents
                )
              )
            {
                _assert_reference_agreement( $references, $field,
                    %{ $scoped // {} } );
                _refuse_unconditional_parent( $references, $field, \@parents,
                    %{ $scoped // {} } );
            }
            return unless grep { @{ $_->{conditions} // [] } } @parents;
            my $guard = {
                field => $field,
                %flags,
                parents => [
                    map {
                        _parent_of_choice(
                            $references,                           $field,
                            $_,                                    $stored,
                            $given,                                $bounded,
                            $held,                                 $within,
                            $source || $own_key ? undef : $scoped, $rows
                        )
                    } @parents
                ],
                $own_key && !$source
                ? ( may_be_absent => 1 )
                : (),
            };

         # Without a known value of its conditions an association would take any
         # row that has the key.
            return if $flags{new_key} && grep {
                my @conditions = @{ $_->{conditions} // [] };
                @conditions && !grep {
                    $given->{ $_->{left} } || $stored && $stored->{ $_->{left} }
                } @conditions
            } @parents;
            push @guards, $guard;
        };

        # A declared foreign key (or conditional polymorphic reference with
        # constant target discriminators) to which the write gives a value.
        my $all_conditional =
          @parents
          && !grep {
              !grep { defined( $_->{right_literal} ) } @{ $_->{conditions} // [] }
          } @parents;
        my $new_key =
          !$source
          && (
               _given_key( $references, $field, $assignments )
            || (   $all_conditional
                && exists( $assignments->{$field} )
                && $field ne ( $references->{primary_key} // '' )
                && _known_assignment( $assignments->{$field} )
                && !_null_value( $assignments->{$field} ) )
          );
        if ( $operation ne 'update' ) {
            my %given = ( %known, map { ( $_ => 1 ) } keys %$below );
            $add->( undef, \%given, $new_key ? ( new_key => 1 ) : () )
              if $source || $new_key;
            next if $operation eq 'insert';
            my %updated =
              map  { ( $_ => 1 ) }
              grep { !ref }
              @{ $command->metadata->{upsert_update_fields} // [] };
            $add->(
                { map { ( $_ => 1 ) } grep { !$updated{$_} } @read, @own },
                { map { ( $_ => 1 ) } grep { $updated{$_} } keys %known },
                conflict => 1,
                $new_key && $updated{$field} ? ( new_key => 1 ) : ()
            ) if $new_key || !$updated{$field};
        }
        elsif ( $new_key || !exists $assignments->{$field} ) {
            $add->(
                {
                    map { ( $_ => 1 ) }
                      grep { !exists $assignments->{$_} } @read,
                    @own
                },
                \%known,
                $new_key ? ( new_key => 1 ) : ()
            );
        }
    }
    return @guards;
}

# The fields that the conditions of a key's associations read, in their order. A tenant
# column has its value from the tenant.
sub _choice_fields {
    my ( $references, $choice ) = @_;
    my %seen = map { ( $_ => 1 ) } @{ $references->{root_tenant_fields} // [] };
    return grep { !$seen{$_}++ }
      map { $_->{left} }
      map { @{ $_->{conditions} // [] } } @{ $choice->{parents} };
}

# Whether the conditions choose the row of a key in a write that is held to a tenant.
# An association without any that names the parent of a graph takes it by its key alone.
sub _held_choice {
    my ( $references, $choice, $source, $scoped ) = @_;
    return 0
      unless $scoped
      || grep {
        _parent_tenancy( $references, $choice->{field}, $_ )->[0] eq 'tenant'
      } @{ $choice->{parents} };
    return 1 unless $source;
    my @named = grep {
        $_->{table} eq $source->{relation}
          && ( $_->{related_key} // $_->{target_primary_key} // 'id' ) eq
          $source->{key}
    } @{ $choice->{parents} };
    return @named && !grep { !@{ $_->{conditions} // [] } } @named;
}

# Whether the value of an assignment is known before the write.
sub _known_assignment {
    my ($value) = @_;
    return
         !ref($value)
      || JSON::PP::is_bool($value)
      || blessed($value)
      && $value->isa('Selecto::Write::Expression')
      && $value->kind eq 'literal';
}

# A new row that names a parent without the field that says of which table takes the
# declared constant default of that field. An upsert does not write it to the row that
# it finds. Returns the command and the names of the fields that it filled.
sub _with_default_choices {
    my ( $references, $command, $below, $above ) = @_;
    my $defaults = $references->{defaults} // {};
    return $command
      unless %$defaults
      && @{ $references->{parent_choices} }
      && $command->operation =~ /\A(?:insert|upsert)\z/;
    my $assignments = $command->assignments;
    my %filled;
    for my $choice ( @{ $references->{parent_choices} } ) {
        my $source = ( $below // {} )->{ $choice->{field} };
        next
          unless _held_choice( $references, $choice, $source,
            $references->{tenant_data} || $above )
          && ( $source
            || _given_key( $references, $choice->{field}, $assignments ) );
        for my $field ( grep { defined $defaults->{$_} }
            _choice_fields( $references, $choice ) )
        {
            my $value = $assignments->{$field};
            next
              if exists( $assignments->{$field} )
              && !( blessed($value)
                && $value->isa('Selecto::Write::Expression')
                && $value->kind eq 'default' );
            $filled{$field} = $defaults->{$field};
        }
    }
    return $command unless %filled;
    return ( $command->with_assignments( { %$assignments, %filled } ),
        sort keys %filled );
}

# Domain v3 stored column defaults on insert (or upsert for a new row).
sub _with_v3_column_defaults {
    my ( $domain, $writes, $command, $prior_filled ) = @_;
    return $command
      unless $command->operation =~ /\A(?:insert|upsert)\z/;
    my $fields = ref($writes) eq 'HASH' && ref( $writes->{fields} ) eq 'HASH'
      ? $writes->{fields}
      : {};
    return $command unless %$fields;
    my $assignments = $command->assignments // {};
    my %scope_cols =
      $domain->can('scopes') ? map { ( $_ => 1 ) } values %{ $domain->scopes // {} } : ();
    my %filled;
    my %kept;
    for my $col ( sort keys %$fields ) {
        next if $scope_cols{$col};
        my $fspec = $fields->{$col};
        next unless ref($fspec) eq 'HASH' && exists $fspec->{default};
        my $def = $fspec->{default};
        next unless defined($def) && ( !ref($def) || JSON::PP::is_bool($def) );
        if ( exists $assignments->{$col} ) {
            my $cur = $assignments->{$col};
            if (   ref($prior_filled) eq 'HASH'
                && exists $prior_filled->{$col}
                && defined($cur)
                && ( !ref($cur) || JSON::PP::is_bool($cur) ) )
            {
                my $cur_s = JSON::PP::is_bool($cur) ? ( $$cur ? '1' : '0' ) : "$cur";
                my $def_s = JSON::PP::is_bool($def) ? ( $$def ? '1' : '0' ) : "$def";
                if ( $cur_s eq $def_s ) {
                    $kept{$col} = $def;
                    next;
                }
            }
            next
              unless blessed($cur)
              && $cur->isa('Selecto::Write::Expression')
              && $cur->kind eq 'default';
        }
        $filled{$col} = $def;
    }
    my %all_filled = ( %kept, %filled );
    return $command unless %all_filled;
    my $next = %filled
      ? $command->with_assignments( { %$assignments, %filled } )
      : $command;
    return ( $next, [ sort keys %all_filled ], \%all_filled );
}

# Whether a write gives a declared foreign key a value of its own. NULL names no parent.
sub _given_key {
    my ( $references, $field, $assignments ) = @_;
    return
         exists( $assignments->{$field} )
      && $field ne ( $references->{primary_key} // '' )
      && exists( ( $references->{foreign_keys} // {} )->{$field} )
      && _known_assignment( $assignments->{$field} )
      && !_null_value( $assignments->{$field} );
}

# A write that is held to a tenant says to which table the key leads: each field that the
# conditions compare is given as a value, or an update leaves it as it is stored. A key of
# NULL names no row. The new row of a primary key that the tables share is held to the
# guard of each table.
sub _require_known_choice {
    my ( $references, $choice, $command, $source, %details ) = @_;
    my $field       = $choice->{field};
    my $assignments = $command->assignments;
    return
         if !$source
      && exists( $assignments->{$field} )
      && _null_value( $assignments->{$field} );
    my $operation = $command->operation;
    my @fields    = _choice_fields( $references, $choice );
    if (  !$source
        && $field eq ( $references->{primary_key} // '' )
        && $operation ne 'update' )
    {
        my %updated = map { ( $_ => 1 ) }
          grep { !ref } @{ $command->metadata->{upsert_update_fields} // [] };
        @fields = grep { $operation eq 'upsert' && $updated{$_} } @fields;
    }
    my $new_row =
      $operation ne 'update' && ( $source || exists $assignments->{$field} );
    my ($missing) = grep {
        exists( $assignments->{$_} )
          ? !_known_assignment( $assignments->{$_} )
          : $new_row
    } @fields;
    Selecto::Error->throw(
        'invalid_domain',
        "give $missing as a value: it says which table $field refers to",
        {
            %details,
            code    => 'foreign_key_condition_unknown',
            field   => $field,
            missing => $missing
        }
    ) if defined $missing;
    return;
}

# Where the schema of an association says nothing, the declared foreign key to the same
# table says which tenant that has, or that all tenants share it.
sub _parent_tenancy {
    my ( $references, $field, $association ) = @_;
    my $tenancy = _association_tenancy( $references, $association );
    my $target  = _foreign_key_target( $references, $field );
    return $tenancy
      unless $tenancy->[0] eq 'undeclared'
      && $target
      && Selecto::Identifier::same_table( $association->{table},
        $target->{relation} );
    my $declared = _declared_tenancy( $references, $target );
    return $declared->[0] eq 'tenant'
      ? [ @$declared, _paired_root( $references, $declared->[1] ) ]
      : $declared->[0] eq 'shared' ? $declared
      :                              $tenancy;
}

# What a declared foreign key references, when it names a table.
sub _foreign_key_target {
    my ( $references, $field ) = @_;
    my $spec   = ( $references->{foreign_keys} // {} )->{$field};
    my $target = ref($spec) eq 'HASH' ? $spec->{references} : undef;
    return
         ref($target) eq 'HASH'
      && defined( $target->{relation} )
      && !ref( $target->{relation} ) ? $target : undef;
}

# An association without conditions takes every row that has the key, so beside one
# with conditions that leads to another table it says nothing of the row's parent.
# The key's own declaration does not say either which table a row means.
sub _refuse_unconditional_parent {
    my ( $references, $field, $parents, %details ) = @_;
    my $target = _foreign_key_target( $references, $field );
    my %tables = map { ( $_ => 1 ) } $target ? "$target->{relation}" : (),
      grep {
        !$target || !Selecto::Identifier::same_table( $_, $target->{relation} )
      }
      map { $_->{table} } @$parents;
    return if keys(%tables) < 2;
    Selecto::Error->throw(
        'invalid_domain',
'a reference with conditions names several relations; declare conditions for each association',
        {
            code       => 'foreign_key_tenant_scope_undeclared',
            field      => $field,
            reason     => 'different_relations',
            relation   => $references->{table},
            referenced => [ sort keys %tables ],
            %details
        }
    );
}

# One association of such a guard: its table and key, the tenants of the row, and
# the conditions whose value is known. Without a trusted tenant the row's own tenant
# holds its parent, as in the join of a read.
sub _parent_of_choice {
    my (
        $references, $field, $association, $stored, $given,
        $bounded,    $held,  $within,      $scoped, $rows
    ) = @_;
    my $candidate = {
        field       => $field,
        relation    => $association->{table},
        tenancy     => _parent_tenancy( $references, $field, $association ),
        association => $association,
    };
    $candidate->{tenancy} =
      _unrecorded_tenancy( $references, $association->{table} )
      if $candidate->{tenancy}[0] eq 'undeclared';
    my ( $kind, $tenant_field, $root ) = @{ $candidate->{tenancy} };
    _undeclared_reference( $candidate, %$scoped )
      if $scoped && $kind eq 'undeclared';
    my @conditions = @{ $association->{conditions} // [] };
    my ( @tenants, @above );
    if ( $kind eq 'tenant' ) {
        if ( $bounded->($tenant_field) ) {
            @tenants = $held->($candidate);
            my @several = grep { @{ $_->[1] } > 1 } @tenants;
            @tenants = grep { @{ $_->[1] } == 1 } @tenants;
            unshift @conditions, map {
                {
                    left   => $rows->{own}->( $candidate, $_, $stored, $given ),
                    op     => 'eq',
                    right  => $_->[0],
                    tenant => 1
                }
              } @several
              if @several && !$rows->{lineage};
            @above = $rows->{above}->( $candidate, @several )
              if @several && $rows->{lineage};
        }
        elsif ( defined $root ) {
            unshift @conditions,
              {
                left   => $root,
                op     => 'eq',
                right  => $tenant_field,
                tenant => 1
              };
        }
    }
    return {
        relation => $association->{table},
        key      => $association->{related_key}
          // $association->{target_primary_key} // 'id',
        tenants => [ map { $within->( $candidate, $_ ) } @tenants ],
        (
            _keyed_per_tenant( $references, $association )
              || ref( $association->{target_primary_key} )
            ? ( per_tenant => 1 )
            : ()
        ),
        ( @above ? ( above => \@above ) : () ),
        conditions => [
            map {
                my ( $left, $right ) = @{$_}{qw(left right)};
                my $from =
                    $stored && $stored->{$left} ? 'stored'
                  : $given->{$left}             ? 'given'
                  :                               undef;
                my $type =
                  _agreed_type( $references, $association->{table}, $right );
                $from
                  ? {
                    from  => $from,
                    left  => $left,
                    right => $right,
                    op    => $_->{op},
                    open  => $_->{open} ? 1 : 0,
                    ( $_->{tenant} ? ( tenant => 1 ) : () ),
                    (
                        exists( $_->{right_literal} )
                        ? ( right_literal => $_->{right_literal} )
                        : ()
                    ),
                    ( defined($type) ? ( type => $type ) : () ),
                  }
                  : ()
            } @conditions
        ],
    };
}

# An adapter of another kind than Selecto::SQL may not know these guards.
sub _require_parent_choices {
    my ( $self, $guards, %details ) = @_;
    Selecto::Error->throw( 'write_capability_missing',
        'adapter cannot check a parent that a field of the row chooses',
        \%details )
      if ( grep { $_->{parents} } @$guards )
      && !$self->{adapter}->can('_parent_choice_sql');
    return;
}

# The fields of a relation that refer to its own rows, by a declared foreign
# key or an association: the order of writes to such rows matters.
sub _self_reference_fields {
    my ($references) = @_;
    my $table        = $references->{table}        // '';
    my $foreign_keys = $references->{foreign_keys} // {};
    my %fields;
    for my $field ( keys %$foreign_keys ) {
        my $target =
          ref( $foreign_keys->{$field} ) eq 'HASH'
          ? $foreign_keys->{$field}{references}
          : undef;
        $fields{$field} = 1
          if ref($target) eq 'HASH' && ( $target->{relation} // '' ) eq $table;
    }
    for my $association ( @{ $references->{associations} } ) {
        next
          if $association->{through}
          || $association->{static}
          || ( $association->{table} // '' ) ne $table;
        my $field = $association->{
            $association->{cardinality} eq 'one'
            ? 'owner_key'
            : 'related_key'
        };
        $fields{$field} = 1 if defined $field;
    }
    return [ sort keys %fields ];
}

# Direct to-one associations whose owner key references another row: not the
# row's own key, a to-many or bridged association, or a static value list,
# nor a filtered lookup (Selecto::Write::Context), which picks one of the rows matching
# the owner key rather than the row it identifies. The guard does not check an
# association's own where or conditions. Where a foreign key declares the owner
# key, only the declaration applies, not a conditional association on it.
sub _guarded_associations {
    my ($references) = @_;
    return grep {
        my $field = $_->{owner_key};
        defined($field)
          && !$_->{owned}
          && $field ne ( $references->{primary_key} // '' )
          && $_->{cardinality} eq 'one'
          && !$_->{through}
          && !$_->{static}
          && !$_->{derived}
          && !$_->{filtered}
          && !( $_->{conditional}
            && exists( ( $references->{foreign_keys} // {} )->{$field} ) )
          && defined( $_->{table} )
    } @{ $references->{associations} };
}

# Direct to-one associations between the row's own primary key and the primary key
# of another relation: two rows with one key belong together. The row may exist
# alone, so the guard asks only that no row outside the host's limit has the key.
# This includes a parent written before its optional, owned to-one child.
# A key of several columns is not one of them, nor is one that the association
# declares per tenant: its authored scope keys pair a tenant column of the root
# with the tenant_field of the target. A pair inferred from the two tenant
# fields does not say so.
sub _key_associations {
    my ($references) = @_;
    my $primary = $references->{primary_key};
    return () if !defined($primary) || ref($primary);
    return grep {
             ( $_->{owner_key} // '' ) eq $primary
          && ( !$_->{owned} || ( $_->{cardinality} // '' ) eq 'one' )
          && !$_->{through}
          && !$_->{static}
          && !$_->{derived}
          && defined( $_->{table} )
          && $_->{table} ne $references->{table}
          && !ref( $_->{target_primary_key} )
          && ( $_->{related_key} // '' ) eq ( $_->{target_primary_key} // 'id' )
          && !_keyed_per_tenant( $references, $_ )
    } @{ $references->{associations} };
}

# Whether an update gives the row the key that its filter names. A text may be stored in
# another spelling than the filter's, so only a number or a declared uuid is the same key.
sub _names_same_row {
    my ( $references, $command ) = @_;
    my $key   = $references->{primary_key};
    my $value = _literal_value( $command->assignments->{$key} );
    return 0
      if !defined($value)
      || ref($value)
      || lc( ( $references->{types} // {} )->{$key} // '' ) !~
      /\A(?:integer|int|bigint|smallint|id|uuid)\z/;
    for my $condition ( _conjuncts( $command->predicate ) ) {
        next
          unless $condition->kind =~ /\A(?:eq|in)\z/
          && _is_tenant_comparison( $condition, $key );
        my $named = $condition->arguments->[1];
        my @named = map { blessed($_) ? $_->arguments->[0] : $_ }
          ref($named) eq 'ARRAY' ? @$named : $named;
        return 1
          if @named == 1
          && defined( $named[0] )
          && !ref( $named[0] )
          && "$named[0]" eq "$value";
    }
    return 0;
}

sub _keyed_per_tenant {
    my ( $references, $association ) = @_;
    return 0
      unless $association->{authored_scope}
      && defined( $association->{target_tenant_field} )
      && defined( $association->{target_scope_key} )
      && $association->{target_scope_key} eq $association->{target_tenant_field}
      && grep { $_ eq ( $association->{source_scope_key} // '' ) }
      @{ $references->{root_tenant_fields} // [] };

  # In Domain v3, source_scope_key/target_scope_key is inferred from rows.tenant
  # on every tenanted association; only an explicit tenant column in `on` or a
  # compound primary key declares per-tenant keys.
    my $on = $association->{on};
    if ( ref($on) eq 'HASH' ) {
        my $sk = $association->{source_scope_key};
        my $tk = $association->{target_scope_key};
        return ( defined($sk)
              && exists( $on->{$sk} )
              && ( $on->{$sk} // '' ) eq $tk ) ? 1 : 0;
    }
    return 1;
}

# The tenant column an association guards on its target, and the root tenant
# column it pairs that column with. A source_scope_key that is not a root
# tenant column (such as region_id) relates rows within a tenant; it never
# makes its target_scope_key a guard column for the tenant set. On a
# single-column root such an association is guarded by the target's declared
# tenancy, and refused when the target declares none; on a two-column root
# it is refused outright ('refuse' tenancies fail domain admission).
sub _association_tenancy {
    my ( $references, $association ) = @_;
    my @roots  = @{ $references->{root_tenant_fields} // [] };
    my $source = $association->{source_scope_key};
    my $self   = $association->{table} eq $references->{table}
      && defined( $references->{tenant_field} );
    if ( defined($source) && !grep { $_ eq $source } @roots ) {
        return [ 'refuse', 'non_tenant_scope_key_on_two_column_root' ]
          if @roots > 1;
        my $declared = $association->{target_tenant_field};
        return [ 'tenant', "$declared", $references->{tenant_field} ]
          if defined($declared)
          && !ref($declared)
          && "$declared" =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
        return [
            'tenant', $references->{tenant_field},
            $references->{tenant_field}
          ]
          if $self;
        return @roots
          ? [ 'refuse', 'non_tenant_scope_key_target_undeclared' ]
          : ['undeclared'];
    }
    my $root = defined($source) ? $source : $references->{tenant_field};
    return
      defined( $association->{target_scope_key} )
      ? [ 'tenant', $association->{target_scope_key}, $root ]
      : defined( $association->{target_tenant_field} )
      ? [ 'tenant', $association->{target_tenant_field}, $root ]
      : $association->{target_shared} ? ['shared']
      : $self ? [ 'tenant', $references->{tenant_field}, $root ]
      :         ['undeclared'];
}

# on a two-column root, the root tenant column each guarded
# column of a referenced row pairs with, as [guard column, root column].
#  - A target that is the root's own table or stores both root columns is
#    guarded on each root column by name, each with its own set.
#  - An association whose source_scope_key is a root tenant column pairs its
#    target_scope_key with that column, whatever the target column is named
#    (tenant_id -> warehouse.site_id guards site_id with the tenant_id set).
#  - Any other tenant column (a declared tenant_field, references.tenant_field)
#    pairs with the root column of its own name.
# Anything else is refused with invalid_domain rather than guessed: scope
# keys that disagree with the target's declared tenant_field, an authored
# pair crossing names on a target storing both root columns, a column two
# pairings would give different sets, and a column pairing with no root
# column.
sub _tenant_pairs {
    my ( $references, $candidate, $roots, %where ) = @_;
    my $refuse = sub {
        Selecto::Error->throw(
            'invalid_domain',
            $_[0],
            {
                %where,
                code       => 'foreign_key_tenant_scope_undeclared',
                reason     => $_[1],
                referenced => $candidate->{relation}
            }
        );
    };
    my %root  = map { ( $_ => 1 ) } @$roots;
    my $guard = $candidate->{tenancy}[1];
    my $both  = Selecto::Identifier::same_table( $candidate->{relation},
        $references->{table} )
      || grep {
        Selecto::Identifier::same_table( $_->{table}, $candidate->{relation} )
          && !grep { !$_ }
          @{ $_->{stores} }{@$roots}
      } @{ $references->{schemas} };
    my ( %pairs, @pairs );
    my $add = sub {
        my ( $column, $root ) = @_;
        $refuse->(
            'a referenced tenant column pairs with two root tenant columns',
            'conflicting_tenant_pairings'
        ) if exists( $pairs{$column} ) && $pairs{$column} ne $root;
        push @pairs, [ $column, $root ] unless exists $pairs{$column};
        $pairs{$column} = $root;
    };
    if ($both) { $add->( $_, $_ ) for @$roots; }
    my $association = $candidate->{association} // {};
    my ( $source, $target ) =
      @{$association}{qw(source_scope_key target_scope_key)};
    if ( defined($source) && $root{$source} ) {
        my $declared = $association->{target_tenant_field};
        if ($both) {
            $refuse->(
'an authored scope pair crosses root tenant column names on a target storing both',
                'crossed_scope_pair'
            ) if $root{$target} && $target ne $source;
        }
        else {
            $refuse->(
'a reference\'s scope keys disagree with the referenced tenant field',
                'scope_keys_disagree'
            ) if defined($declared) && $declared ne $target;
            $refuse->(
                'a referenced tenant column pairs with two root tenant columns',
                'conflicting_tenant_pairings'
            ) if defined($declared) && $root{$target} && $target ne $source;
        }
        $add->( $target, $source );
        return @pairs;
    }
    return @pairs if $both && $root{$guard};
    $refuse->(
        'a referenced tenant column pairs with no root tenant column',
        'unpaired_tenant_column'
    ) unless $root{$guard};
    $add->( $guard, $guard );
    return @pairs;
}

# a choice source or co-domain lookup hands back the value, label
# and description fields its declaration names. A declaration that would
# expose a redacted (or internal or hidden) field is refused when the engine
# is built, with invalid_domain: details code choice_source_redacted_field
# or co_domain_redacted_field. Fields of another domain are checked where
# this contract describes it (a schema backed by that relation, or this
# domain itself); a co-domain lookup also refuses non-public fields of its
# target engine's domain at lookup time.
sub _assert_lookups_public {
    my ($domain) = @_;
    my $contract = $domain->_contract_view;
    return unless ref($contract) eq 'HASH';
    my $schemas =
      ref( $contract->{schemas} ) eq 'HASH' ? $contract->{schemas} : {};
    my $work = Selecto::OperationBudget->new( code => 'invalid_domain' );

    # True when $path names a field this contract withholds.
    my $withheld = sub {
        my ($path) = @_;
        return 0 unless defined($path) && !ref($path) && length("$path");
        return 1
          if $domain->can('field_is_authored_hidden')
          ? $domain->field_is_authored_hidden("$path")
          : !$domain->field_is_public("$path");
        my ( $schema, $field ) = "$path" =~ /\A([^.]+)\.([^.]+)\z/ or return 0;
        my $spec = $schemas->{$schema};
        return 0 unless ref($spec) eq 'HASH';
        return 1 if Selecto::Domain::_redacted( $spec, $field );
        my $column =
          ref( $spec->{columns} ) eq 'HASH' ? $spec->{columns}{$field} : undef;
        return ref($column) eq 'HASH'
          && ( $column->{internal} || $column->{hidden} || $column->{redacted} )
          ? 1
          : 0;
    };

   # The relations this contract describes as another domain: this domain
   # itself, or schemas keyed or backed by that name, whose table may be written
   # with its database schema.
    my $targets = sub {
        my ($name) = @_;
        return () unless defined($name) && !ref($name);
        return ('')
          if defined( $contract->{name} ) && "$name" eq "$contract->{name}";
        return map { "$_." } grep {
            ref( $schemas->{$_} ) eq 'HASH'
              && ( $_ eq "$name"
                || ( $schemas->{$_}{source_table} // '' ) =~
                /(?:\A|\.)["`]?\Q$name\E["`]?\z/ )
        } sort keys %$schemas;
    };
    my $refuse = sub {
        my ( $code, %details ) = @_;
        Selecto::Error->throw(
            'invalid_domain',
            'a lookup declaration exposes a redacted field',
            { code => $code, %details }
        );
    };
    my $sources =
      ref( $contract->{choice_sources} ) eq 'HASH'
      ? $contract->{choice_sources}
      : {};
    for my $id ( sort keys %$sources ) {
        my $spec = $sources->{$id};
        next unless ref($spec) eq 'HASH';
        for my $key (qw(value_source caption_source description_source)) {
            $work->consume_count( 'max_expression_nodes', 1,
                label => 'lookup redaction work' );
            $refuse->(
                'choice_source_redacted_field',
                choice_source => $id,
                key           => $key,
                field         => "$spec->{$key}"
            ) if $withheld->( $spec->{$key} );
        }
        for my $prefix ( $targets->( $spec->{domain} ) ) {
            for my $key (qw(value_field label_field description_field)) {
                $work->consume_count( 'max_expression_nodes', 1,
                    label => 'lookup redaction work' );
                my $field = $spec->{$key};
                next unless defined($field) && !ref($field);
                $refuse->(
                    'choice_source_redacted_field',
                    choice_source => $id,
                    key           => $key,
                    field         => "$field"
                ) if $withheld->( $prefix . $field );
            }
        }
    }
    my @columns = (
        [
            ref( $contract->{source} ) eq 'HASH'
            ? $contract->{source}{columns}
            : undef,
            ''
        ]
    );
    push @columns, map { [ $schemas->{$_}{columns}, "$_." ] }
      grep { ref( $schemas->{$_} ) eq 'HASH' } sort keys %$schemas;
    for my $group (@columns) {
        my ( $columns, $prefix ) = @$group;
        next unless ref($columns) eq 'HASH';
        for my $name ( sort keys %$columns ) {
            my $reference =
              ref( $columns->{$name} ) eq 'HASH'
              ? $columns->{$name}{reference}
              : undef;
            next unless ref($reference) eq 'HASH';
            for my $key (qw(value_source caption_source caption_field)) {
                $work->consume_count( 'max_expression_nodes', 1,
                    label => 'lookup redaction work' );
                $refuse->(
                    'choice_source_redacted_field',
                    field  => "$prefix$name",
                    key    => "reference.$key",
                    source => "$reference->{$key}"
                ) if $withheld->( $reference->{$key} );
            }
        }
    }
    my $co_domains = $domain->co_domains;
    for my $id ( sort keys %$co_domains ) {
        my $definition = $co_domains->{$id};
        next unless ref($definition) eq 'HASH';
        my $result =
          ref( $definition->{result} ) eq 'HASH' ? $definition->{result} : {};
        my $search =
          ref( $definition->{search} ) eq 'HASH' ? $definition->{search} : {};
        for my $prefix ( $targets->( $definition->{domain} ) ) {
            for my $field (
                $result->{value_field},
                $result->{label_field},
                @{ $result->{description_fields} // [] },
                @{ $search->{fields}             // [] }
              )
            {
                $work->consume_count( 'max_expression_nodes', 1,
                    label => 'lookup redaction work' );
                $refuse->(
                    'co_domain_redacted_field',
                    co_domain => $id,
                    field     => "$field"
                  )
                  if defined($field)
                  && !ref($field)
                  && $withheld->( $prefix . $field );
            }
        }
    }
    return;
}

# A tenant paired by both sides is already fixed by the write scope.
sub _matches_parent_key {
    my ( $primary, $key, $tenant, $child_tenant ) = @_;
    return 0 unless defined($key) && !ref($key);
    my @keys = _key_fields($primary);
    @keys = grep { $_ ne $tenant } @keys
      if @keys > 1
      && defined($tenant)
      && defined($child_tenant)
      && !ref($child_tenant);
    return @keys == 1 && defined( $keys[0] ) && $keys[0] eq $key;
}

# Under a tenant-bounded root, a graph or sync relationship's
# parent_key must identify one parent row: the parent's primary key, or
# exactly a single-column upsert conflict target the parent declares. A
# non-unique key (a code two tenants' items share) would bind a child, and
# its children, under every parent with that value, another tenant's
# included. A composite conflict target (tenant_id, code) or a sync identity
# (unique only per owner) does not count. A reference the other way (the
# parent row holds the child's id, as a truck holds its trailer's) binds at
# most one child, so any parent_key may name it when child_key is the child's
# primary key and the child domain is tenant-bounded itself (tenant_field or
# writes.scope.tenant), which keeps another tenant's row out of reach.
# Checked for every hop of nested relationship domains, when the engine is
# built.
sub _assert_unique_parent_keys {
    my ( $domain, $scope ) = @_;
    my $bounded =
         defined( $scope->{tenant} )
      || defined( $domain->tenant_field )
      || $domain->write_tenant_scope
      || defined( $domain->required_predicate );
    return unless $bounded;
    my $writes = $domain->_writes_view;
    return unless ref($writes) eq 'HASH';
    my $work    = Selecto::OperationBudget->new( code => 'invalid_domain' );
    my @pending = (
        [
            $domain->table,        $domain->primary_key,
            $domain->tenant_field, $writes,
            []
        ]
    );
    while ( my $entry = shift @pending ) {
        my ( $table, $primary_key, $parent_tenant, $parent_writes, $path ) =
          @$entry;
        my $relationships =
          ref($parent_writes) eq 'HASH'
          ? $parent_writes->{relationships}
          : undef;
        next unless ref($relationships) eq 'HASH';
        my $upsert =
          ref( $parent_writes->{operations} ) eq 'HASH'
          ? $parent_writes->{operations}{upsert}
          : undef;
        my $targets =
          ref($upsert) eq 'HASH' ? $upsert->{conflict_targets} : undef;
        my %unique = map { ( "$_->[0]" => 1 ) }
          grep {
                 ref($_) eq 'ARRAY'
              && @$_ == 1
              && defined( $_->[0] )
              && !ref( $_->[0] )
          } ( ref($targets) eq 'ARRAY' ? @$targets : () );
        for my $name ( sort keys %$relationships ) {
            $work->consume_count( 'max_expression_nodes', 1,
                label => 'relationship work' );
            my $spec = $relationships->{$name};
            next unless ref($spec) eq 'HASH';
            my $parent_key = $spec->{parent_key};
            my $child      = $spec->{domain};
            my $child_source =
              ref($child) eq 'HASH' && ref( $child->{source} ) eq 'HASH'
              ? $child->{source}
              : {};
            my $child_tenant =
              defined( $child_source->{tenant_field} )
              ? $child_source->{tenant_field}
              : (
                ref( $child_source->{rows} ) eq 'HASH'
                ? $child_source->{rows}{tenant}
                : undef
              );
            Selecto::Error->throw(
                'invalid_domain',
'a relationship\'s parent_key must be its parent\'s primary key or a single-column upsert conflict target',
                {
                    code         => 'foreign_key_tenant_scope_undeclared',
                    relationship => join( '.', @$path, $name ),
                    relation     => $table,
                    parent_key   => "$parent_key"
                },
              )
              if defined($parent_key)
              && !ref($parent_key)
              && !_matches_parent_key( $primary_key, $parent_key,
                $parent_tenant, $child_tenant )
              && !$unique{"$parent_key"}
              && !_references_bounded_child($spec);
            next unless ref($child) eq 'HASH';
            push @pending,
              [
                $child_source->{source_table} // $spec->{table},
                $child_source->{primary_key}  // 'id',
                $child_tenant,
                $child->{writes},
                [ @$path, $name ]
              ];
        }
    }
    return;
}

# The rows of a relationship are found by its parent_key. A declared conflict target
# does not make that key unique among the rows that a limit hides, so where a tenant,
# a required filter or the host limits the rows, two parents may have the same value
# and the children of the hidden one would be changed. Such a write is refused, unless
# the parent holds the primary key of its one child.
sub _require_own_parent_key {
    my ( $self, $parent, $parent_key, $spec, %where ) = @_;
    return
      if _matches_parent_key(
        $parent->{primary_key},
        $parent_key,
        $parent->{domain}->tenant_field,
        $spec->{domain}{source}{tenant_field}
      ) || _references_bounded_child($spec);
    return
         unless defined( $self->{scope}{tenant} )
      || defined( $self->_graph_required_predicate )
      || grep {
             defined( $_->tenant_field )
          || $_->write_tenant_scope
          || defined( $_->required_predicate )
      } grep { defined } $self->{domain}, $parent->{domain};
    Selecto::Error->throw(
        'invalid_domain',
'a nested write under a tenant or a required filter needs the primary key'
          . ' of the parent as its parent_key',
        {
            code       => 'foreign_key_tenant_scope_undeclared',
            reason     => 'parent_key_not_the_primary_key',
            relation   => $parent->{table},
            parent_key => "$parent_key",
            %where
        }
    );
}

# Whether relationship $spec binds its child by the child's own primary key
# (child_key) and the child domain is tenant-bounded (see
# _assert_unique_parent_keys).
sub _references_bounded_child {
    my ($spec) = @_;
    my $child = $spec->{domain};
    return 0
      unless ref($child) eq 'HASH'
      && defined( $spec->{child_key} )
      && !ref( $spec->{child_key} );
    my $source = ref( $child->{source} ) eq 'HASH' ? $child->{source} : {};
    return 0 unless "$spec->{child_key}" eq ( $source->{primary_key} // 'id' );
    my $scope =
         ref( $child->{writes} ) eq 'HASH'
      && ref( $child->{writes}{scope} ) eq 'HASH'
      ? $child->{writes}{scope}
      : {};
    return defined( $source->{tenant_field} )
      || ref( $scope->{tenant} ) eq 'HASH' ? 1 : 0;
}

# The root tenant column that a referenced tenant column pairs with by itself: on a
# root with two, the one of the same name (_tenant_pairs).
sub _paired_root {
    my ( $references, $column ) = @_;
    my @roots = @{ $references->{root_tenant_fields} // [] };
    return $column if @roots > 1 && grep { $_ eq $column } @roots;
    return $references->{tenant_field};
}

# A declared foreign key and the associations on the same owner key must
# describe one reference: the same relation, and the same target tenant
# column paired with the same root tenant column. Otherwise whichever
# declaration won would silently drop the other's tenant guard, so the
# contradictory domain is refused before any query or write. An explicit
# shared foreign key (references.tenant_field false) is authoritative and
# agrees with any tenancy the association records for the same relation.
# Associations with conditions may share an owner key for different relations
# (a customer or a vendor), which reads may use: they count only for the
# $guarded field, one whose assigned value a write is about to check.
sub _assert_reference_agreement {
    my ( $references, $guarded, %details ) = @_;
    my %by_key;
    my $foreign_keys = $references->{foreign_keys} // {};
    for my $field ( sort keys %$foreign_keys ) {
        my $target =
          ref( $foreign_keys->{$field} ) eq 'HASH'
          ? $foreign_keys->{$field}{references}
          : undef;
        next
          unless ref($target) eq 'HASH'
          && defined( $target->{relation} )
          && !ref( $target->{relation} );
        my $tenancy = _declared_tenancy( $references, $target );
        push @{ $by_key{$field} },
          {
            relation => "$target->{relation}",
            tenancy  => $tenancy->[0] eq 'tenant'
            ? [ @$tenancy, _paired_root( $references, $tenancy->[1] ) ]
            : $tenancy
          };
    }
    for my $association ( _guarded_associations($references) ) {
        next
          if $association->{conditional}
          && $association->{owner_key} ne ( $guarded // '' );
        my $tenancy = _association_tenancy( $references, $association );
        Selecto::Error->throw(
            'invalid_domain',
'an association scope key that is not a root tenant column cannot guard its target',
            {
                code        => 'foreign_key_tenant_scope_undeclared',
                field       => $association->{owner_key},
                association => $association->{name},
                reason      => $tenancy->[1],
                relation    => $references->{table},
                referenced  => $association->{table},
                required    => [ 'schemas', 'tenant_field' ],
                %details
            },
        ) if $tenancy->[0] eq 'refuse';
        push @{ $by_key{ $association->{owner_key} } },
          {
            relation    => $association->{table},
            tenancy     => $tenancy,
            association => $association
          };
    }

    # on a two-column root every tenant-guarded reference must
    # pair each guarded column with one root tenant column, at admission.
    my @roots = @{ $references->{root_tenant_fields} // [] };
    if ( @roots > 1 ) {
        for my $field ( sort keys %by_key ) {
            for my $declared ( @{ $by_key{$field} } ) {
                next unless $declared->{tenancy}[0] eq 'tenant';
                _tenant_pairs(
                    $references,
                    {
                        relation    => $declared->{relation},
                        tenancy     => $declared->{tenancy},
                        association => $declared->{association}
                    },
                    \@roots,
                    field    => $field,
                    relation => $references->{table},
                    %details
                );
            }
        }
    }
    for my $field ( sort keys %by_key ) {
        my @declared = @{ $by_key{$field} };
        for my $i ( 0 .. $#declared - 1 ) {
            for my $other ( @declared[ $i + 1 .. $#declared ] ) {
                my ( $one, $two ) =
                  ( $declared[$i]{tenancy}, $other->{tenancy} );
                my $reason =
                  $declared[$i]{relation} ne $other->{relation}
                  ? 'different_relations'
                  : _named_tenant($one) ne ''
                  && _named_tenant($two) ne ''
                  && ( _named_tenant($one) ne _named_tenant($two)
                    || $one->[0] eq 'tenant'
                    && $two->[0] eq 'tenant'
                    && ( $one->[2] // '' ) ne ( $two->[2] // '' ) )
                  ? 'different_tenant_columns'
                  : undef;
                next unless defined $reason;
                Selecto::Error->throw(
                    'invalid_domain',
'declarations of one reference disagree on its relation or tenant columns',
                    {
                        code       => 'foreign_key_tenant_scope_undeclared',
                        field      => $field,
                        reason     => $reason,
                        relation   => $references->{table},
                        referenced => [
                            sort( $declared[$i]{relation}, $other->{relation} )
                        ],
                        %details
                    }
                );
            }
        }
    }
    return;
}

# The tenant column that a tenancy names, also one that the domain contradicts.
sub _named_tenant {
    my ($tenancy) = @_;
    return
        $tenancy->[0] eq 'tenant' ? $tenancy->[1]
      : $tenancy->[0] eq 'error'  ? $tenancy->[2] // ''
      :                             '';
}

# references.tenant_field when declared: a field, or false for a relation that all
# tenants share, which the domain may not contradict. Otherwise (null declares
# nothing) the tenant field the domain records for the referenced relation: the
# root for a self-reference, or its schemas.
sub _declared_tenancy {
    my ( $references, $target, $graph ) = @_;
    my $relation   = "$target->{relation}";
    my @candidates = (
        (
            Selecto::Identifier::same_table( $relation, $references->{table} )
            ? (
                {
                    table        => $relation,
                    tenant_field => $references->{tenant_field}
                }
              )
            : ()
        ),
        grep { Selecto::Identifier::same_table( $_->{table}, $relation ) }
          @{ $references->{schemas} },
    );
    my %fields = map { ( "$_->{tenant_field}" => 1 ) }
      grep { defined( $_->{tenant_field} ) && !ref( $_->{tenant_field} ) }
      @candidates;
    if ( defined( my $field = $target->{tenant_field} ) ) {

        # Another domain of the graph may say that the table has tenants.
        %fields = map { ( $_->[1] => 1 ) }
          grep { Selecto::Identifier::same_table( $_->[0], $relation ) }
          @{ $graph->_derived( graph_tenants => \&_graph_tenants ) }
          if $graph && !%fields;
        return %fields
          ? [ 'error', 'foreign_key_tenant_field_conflict' ]
          : ['shared']
          if JSON::PP::is_bool($field) && !$field;
        return [ 'error', 'invalid_foreign_key_tenant_field' ]
          if ref($field) || "$field" !~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
        return [ 'error', 'foreign_key_tenant_field_conflict', "$field" ]
          if %fields && !$fields{"$field"};
        return [ 'tenant', "$field" ];
    }
    my @fields = sort keys %fields;
    return ['undeclared'] unless @fields;
    return [ 'error',  'ambiguous_foreign_key_tenant_field' ] if @fields > 1;
    return [ 'tenant', $fields[0] ];
}

# The tenancy of a table for which neither the domain nor the reference names a tenant.
# "tenant_field": false on the table, in any domain of the write, says as much as on the
# reference. A domain in which another one gives that table a tenant does not load.
sub _unrecorded_tenancy {
    my ( $references, $table ) = @_;
    return [
        (
            grep { Selecto::Identifier::same_table( $_, $table ) }
              @{ $references->{shared_tables} // [] }
        ) ? 'shared' : 'undeclared'
    ];
}

# The tenant columns that a domain and those of the relationships below it declare,
# as [table, column].
sub _graph_tenants {
    my ($domain) = @_;
    my @contracts = ( $domain->_contract_view // {} );
    my @tenants;
    while ( my $contract = shift @contracts ) {
        my $references = _contract_references($contract);
        push @tenants,
          map { [ $references->{table}, $_ ] }
          @{ $references->{root_tenant_fields} }
          if defined $references->{table};
        push @tenants, map { [ $_->{table}, "$_->{tenant_field}" ] }
          grep { defined( $_->{tenant_field} ) && !ref( $_->{tenant_field} ) }
          @{ $references->{schemas} };
        my $relationships = ( $contract->{writes} // {} )->{relationships};
        push @contracts, grep { ref eq 'HASH' }
          map  { $_->{domain} }
          grep { ref eq 'HASH' }
          ref($relationships) eq 'HASH' ? values %$relationships : ();
    }
    return \@tenants;
}

# Dotted (association) field paths an expression reads anywhere in its tree,
# including beneath AND, OR and NOT; sorted and unique.
sub _association_paths {
    my %paths;
    my @pending = grep { defined } @_;
    while (@pending) {
        my $node = shift @pending;
        if ( ref($node) eq 'ARRAY' ) {
            push @pending, @$node;
            next;
        }
        next unless blessed($node) && $node->isa('Selecto::Expression');
        my $kind      = $node->kind;
        my $arguments = $node->arguments;
        if ( $kind eq 'value' ) {
            $paths{$_} = 1
              for Selecto::Expression->association_references($node);
        }
        if ( $kind eq 'exists' ) {
            $paths{ $arguments->[0] } = 1;
            next;
        }
        if ( $kind eq 'field' ) {
            $paths{"$arguments->[0]"} = 1 if "$arguments->[0]" =~ /\./;
            next;
        }
        push @pending, @$arguments;
    }
    my @paths = sort keys %paths;
    return @paths;
}

# True when $target is $expression itself or a conjunct of its top-level AND
# tree, compared by identity.
sub _has_conjunct {
    my ( $expression, $target ) = @_;
    return 0
      unless blessed($expression) && $expression->isa('Selecto::Expression');
    return 1 if refaddr($expression) == refaddr($target);
    return 0 unless $expression->kind eq 'and';
    for my $conjunct ( @{ $expression->arguments->[0] // [] } ) {
        return 1 if _has_conjunct( $conjunct, $target );
    }
    return 0;
}

# ---------------------------------------------------------------------------
# Domain actions: plan -> authorize -> governed write.
#
# preview_action and execute_action authorize the plan through the same
# capability path with their own phase, then build the command from the plan
# exactly once, so preview shows the statement execute would run.

sub plan_action {
    return Selecto::DieScope::selecto(
        \&plan_action,
        [
                 ref( $_[0] )
              && $_[0]{adapter}
              && exists( $_[0]{adapter}{dbh} ) ? $_[0]{adapter}{dbh} : ()
        ],
        @_
    ) if $SIG{__DIE__};
    my ( $self, $intent ) = @_;
    $self->assert_domain_identity;
    return Selecto::Write::FieldValidators->with_budget(
        sub {
            return Selecto::Action::Planner->plan(
                $self->{domain},
                $intent,
                limits  => $self->{limits},
                context => {
                    %{ $self->{write_context} // {} },
                    %{ $self->{context}       // {} },
                    (
                        map { $_ => $self->{scope}{$_} }
                          keys %{ $self->{scope} // {} }
                    ),
                },
            );
        },
        limits => $self->{limits}
    );
}

my %ACTION_COMPARATOR = (
    eq  => 'eq',
    neq => 'ne',
    gt  => 'gt',
    gte => 'gte',
    lt  => 'lt',
    lte => 'lte'
);

# The write command for an action plan, before tenant scope. Plan filters
# already carry the target, transition source state, and declared
# preconditions; the planned cardinality becomes the expected row count.
sub action_command {
    return Selecto::DieScope::selecto(
        \&action_command,
        [
                 ref( $_[0] )
              && $_[0]{adapter}
              && exists( $_[0]{adapter}{dbh} ) ? $_[0]{adapter}{dbh} : ()
        ],
        @_
    ) if $SIG{__DIE__};
    my ( $self, $plan, %options ) = @_;
    return Selecto::Write::FieldValidators->with_budget(
        sub {
            return $self->_action_command_with_work( $plan, %options );
        },
        limits => $self->{limits}
    );
}

sub _action_command_with_work {
    my ( $self, $plan, %options ) = @_;
    $self->assert_domain_identity;
    my $command = $self->_action_command( $plan, %options );
    my $work    = Selecto::Action::Planner->_accepted_proof_work($plan);
    if (
        defined($work)
        || $self->{domain}->rules && @{
            $self->{domain}
              ->rules->applicable_paths( 'action_input', $plan->operation,
                $plan->action )
        }
      )
    {
        $self->_validate_selected_action($plan);
    }
    return $self->_retain_command_work( $command, $work );
}

sub _action_command {
    my ( $self, $plan, %options ) = @_;
    Selecto::Action::Planner->validate_plan_limits( $self->{domain}, $plan,
        limits => $self->{limits} );
    Selecto::Error->throw( 'invalid_action_plan', 'action plan is required' )
      unless blessed($plan) && $plan->isa('Selecto::Action::Plan');
    Selecto::Error->throw( 'invalid_action_plan',
        'action plan belongs to a different domain' )
      unless ref( $self->{domain}->_actions_view ) eq 'HASH'
      && $self->{domain}->_actions_view->{ $plan->action };
    my $operation = $plan->operation // '';
    Selecto::Error->throw(
        'unsupported_action_operation',
'core action execution supports insert, update, upsert, and delete plans',
        { operation => $operation },
    ) unless $operation =~ /\A(?:insert|update|upsert|delete)\z/;
    Selecto::Error->throw(
        'unsupported_action_collection_patch',
        'collection patches require a host executor',
      )
      if ref( $plan->collection_patches ) eq 'ARRAY'
      && @{ $plan->collection_patches }
      || ref( $plan->collection_patches ) eq 'HASH'
      && keys %{ $plan->collection_patches };
    my ( $kind, $count ) = @{ $plan->expected_cardinality // [] };
    Selecto::Error->throw(
        'unsupported_action_cardinality',
        'action plans must declare an exact cardinality',
      )
      unless defined($kind)
      && $kind eq 'exactly'
      && defined($count)
      && "$count" =~ /\A[1-9][0-9]*\z/;

    if ( $operation eq 'insert' || $operation eq 'upsert' ) {
        Selecto::Error->throw( 'invalid_action_plan',
            'insert and upsert plans create exactly one row' )
          unless $count == 1 && !@{ $plan->filters // [] };
        return Selecto::Write::Command->new(
            operation      => $operation,
            relation       => $self->{domain}->table,
            assignments    => _action_assignments( $plan, $self->{domain} ),
            expected_count => 1,
            metadata       => {
                (
                      $operation eq 'upsert'
                    ? $self->_action_upsert_metadata($plan)
                    : ()
                ),
                (
                    $options{returning}
                    ? ( returning => [ @{ $options{returning} } ] )
                    : ()
                ),
            },
        );
    }
    my @filters = map { _action_filter($_) } @{ $plan->filters // [] };
    if ( $plan->can('v3_if_filters') && ref( $plan->v3_if_filters ) eq 'ARRAY' )
    {
        push @filters,
          map { Selecto::Expression->from_filter_ast($_) }
          @{ $plan->v3_if_filters };
    }
    Selecto::Error->throw( 'invalid_action_plan',
        'action plans must filter their target' )
      unless @filters;
    my $returning = $options{returning} // (
        ref( $plan->v3_action_grant ) eq 'HASH'
        ? $plan->v3_action_grant->{returning}
        : undef
    );
    return Selecto::Write::Command->new(
        operation   => $operation,
        relation    => $self->{domain}->table,
        assignments => $operation eq 'delete'
        ? {}
        : _action_assignments( $plan, $self->{domain} ),
        predicate => @filters == 1 ? $filters[0]
        : Selecto::Expression->all(@filters),
        expected_count => 0 + $count,
        metadata       => {
            defined($returning)
            ? (
                returning => ref($returning) eq 'ARRAY'
                ? [@$returning]
                : $returning
              )
            : ()
        },
    );
}

sub _merge_v3_action_writes {
    my ( $base_writes, $grant, $domain ) = @_;
    my %w  = %{ Selecto::Domain::V3::Decode->copy( $base_writes // {} ) };
    my $op = $grant->{operation};
    $w{operations}{$op} = {
        %{ $w{operations}{$op} // {} },
        enabled              => JSON::PP::true,
        bulk                 => JSON::PP::true,
        expected_cardinality => 'many',
        (
            defined( $grant->{returning} )
            ? ( returning => $grant->{returning} )
            : ()
        ),
        (
            ref( $grant->{conflict_target} ) eq 'ARRAY'
            ? ( conflict_targets => [ $grant->{conflict_target} ] )
            : ()
        ),
    };
    for my $col ( @{ $grant->{fields} // [] } ) {
        $w{fields}{$col} = {
            %{ $w{fields}{$col} // {} },
            insertable => JSON::PP::true,
            updatable  => JSON::PP::true,
        };
        delete $w{fields}{$col}{immutable};
        delete $w{fields}{$col}{server_managed};
    }
    return \%w;
}

sub _check_v3_action_input_refs {
    my ( $self, $plan ) = @_;
    return
         unless $plan->can('v3_input_refs')
      && ref( $plan->v3_input_refs ) eq 'ARRAY'
      && @{ $plan->v3_input_refs };
    my $adapter = $self->{adapter};
    return unless $adapter->can('dbh') && $adapter->dbh;
    my $dbh    = $adapter->dbh;
    my $tables = $self->{domain}{v3_tables} // {};

    for my $iref ( @{ $plan->v3_input_refs } ) {
        my ( $target_id, $limited ) =
          Selecto::Domain::V3::Check::_referred( $iref->{refers_to} );
        my $tbl          = $tables->{$target_id} or next;
        my @pk_no_scopes = grep {
            my $c = $_;
            !grep { $_ eq $c } values %{ $tbl->{scopes} // {} }
        } (
            ref( $tbl->{primary_key} ) eq 'ARRAY'
            ? @{ $tbl->{primary_key} }
            : ( $tbl->{primary_key} )
        );
        my $pk_col = $pk_no_scopes[0] // next;

        my @bind = ( $iref->{value} );
        my @conds =
          ( $adapter->_sql_name($pk_col) . ' = ' . $adapter->placeholder(1) );
        for my $sc ( sort keys %{ $tbl->{scopes} // {} } ) {
            next if $sc eq 'tenant' && $self->{domain}->all_tenants;
            my $sval = $self->{scope}{$sc};
            next unless defined $sval;
            push @bind, $sval;
            push @conds,
              $adapter->_sql_name( $tbl->{scopes}{$sc} ) . ' = '
              . $adapter->placeholder( scalar @bind );
        }
        if (   $limited
            && ref( $limited->{where} ) eq 'ARRAY'
            && @{ $limited->{where} } )
        {
            my ( $w_only, $w_corr ) =
              $adapter->_compile_v3_assoc_where( $self->{domain},
                $limited->{where}, $tbl->{source_table}, undef, \@bind,
                $tbl->{columns}, $tbl->{source_table} );
            push @conds, @$w_only, @$w_corr;
        }
        my $tbl_sql = $adapter->_relation_sql( undef, $tbl->{source_table} );
        my ($found) = $dbh->selectrow_array(
            "SELECT 1 FROM $tbl_sql WHERE "
              . join( ' AND ', @conds )
              . ' LIMIT 1',
            {}, @bind
        );
        Selecto::Error->throw(
            'foreign_key_violation',
"action input $iref->{input} references a missing or disallowed row",
            { input => $iref->{input} }
        ) unless $found;
    }
    return;
}

# An upsert action resolves conflicts on a target the domain declares under
# writes.operations.upsert.conflict_targets: the action's execution.conflict_target,
# or the only declared target. DO UPDATE sets the changed fields the write
# contract marks updatable, never the conflict keys.
sub _action_upsert_metadata {
    my ( $self, $plan ) = @_;
    my $writes = _checked_writes( $self->{domain}->_writes_view );
    my $target = Selecto::Write::ConflictTarget->validate( $writes,
        $plan->conflict_target, $self->{domain}->fields );
    my %key     = map { ( "$_" => 1 ) } @$target;
    my $fields  = ref( $writes->{fields} ) eq 'HASH' ? $writes->{fields} : {};
    my @updates = sort grep {
             !$key{$_}
          && ref( $fields->{$_} ) eq 'HASH'
          && $fields->{$_}{updatable}
          && !Selecto::Write::Policy->forbidden_for( $fields->{$_}, 'update' )
          && !grep { $_ }
          @{ $fields->{$_} }{qw(immutable write_once server_managed)}
    } keys %{ $plan->changes // {} };
    Selecto::Error->throw(
        'invalid_action_plan',
        'upsert actions need at least one updatable change',
        { action => $plan->action }
    ) unless @updates || $self->_admits_empty_upsert_mask;
    return (
        conflict_target      => [ map { "$_" } @$target ],
        upsert_update_fields => \@updates
    );
}
sub _admits_empty_upsert_mask { return 0 }

sub preview_action {
    my $self = shift;
    return $self->_attempt_operation( '_preview_action_operation', @_ );
}

sub _preview_action_operation {
    my ( $self, $plan, %options ) = @_;
    return Selecto::Write::FieldValidators->with_budget(
        sub {
            return $self->_preview_action( $plan, %options );
        },
        limits => $self->{limits}
    );
}

# Context, field comparisons and EXISTS need the read compiler. Check them
# against the same scoped targets before any graph nodes or assignments run.
# Keep simple literals in the write predicate as well as the target keys.
sub _with_action_conditions {
    my ( $self, $plan, $execute, $work ) = @_;
    my $action = ( $self->{domain}{v3_actions} // {} )->{ $plan->action } // {};
    my $conditions = $action->{if}                                        // [];
    my $complex    = 0;
    for my $one (@$conditions) {
        Selecto::Domain::V3::Check::_walk_filter(
            $one, sub { },
            sub { $complex = 1 },
            sub { $complex = 1 }
        );
    }
    return $work->() unless $complex;

    my $check = sub {
        my ($engine) = @_;
        my @target   = map { _action_filter($_) } @{ $plan->filters };
        my $expected = $plan->expected_cardinality->[1];
        my $guard =
          Selecto::Expression->from_filter_ast( [ 'and', $conditions ] );
        {
            local $Selecto::Domain::V3::QueryGuard::INTERNAL = 1;
            my $query =
              Selecto::Query->new->select( @{ $engine->domain->primary_keys } )
              ->where( Selecto::Expression->all(@target) );
            if ( $execute && $engine->adapter->name ne 'sqlite' ) {

                # Lock first so that a concurrent write through the owner
                # cannot change its children between this check and the DML.
                $engine->all( $query->_copy( row_lock => 'update' ) );
            }
            my $rows    = $engine->all( $query->where($guard) )->{rows};
            my %matched = map { $_JSON_CANONICAL->encode($_) => 1 } @$rows;
            Selecto::Error->throw( 'action_cardinality_mismatch',
                'action conditions did not hold for every target' )
              unless keys(%matched) == $expected;
        }

        # Only the command built for this checked execution may omit the
        # additional read predicates. Standalone plans retain their guards.
        local $plan->{v3_if_filters} = [];
        return $work->();
    };
    return $execute ? $self->transaction($check) : $check->($self);
}

sub _preview_action {
    my ( $self, $plan, %options ) = @_;
    $self->assert_domain_identity;
    $self->_validate_selected_action($plan) unless exists( $options{grant} );
    my $review   = $self->_confirmation( 'preview', $plan, \%options );
    my $decision = $self->_authorize_action( $plan, 'preview', %options );
    $self->_validate_selected_action($plan) if exists( $options{grant} );
    return $self->_with_action_conditions(
        $plan, 0,
        sub {
            $self->_preview_checked_action( $plan, $decision, $review,
                %options );
        }
    );
}

sub _preview_checked_action {
    my ( $self, $plan, $decision, $review, %options ) = @_;
    return Selecto::DataRules->_with_proof_budget(
        sub {
            $self->_check_v3_action_input_refs($plan);
            if ( $plan->operation eq 'host' || $plan->operation eq 'events' ) {
                return {
                    phase    => 'preview',
                    action   => $plan->action,
                    decision => $decision,
                    plan     => $plan->to_hash,
                    ( $plan->v3_host   ? ( host   => $plan->v3_host )   : () ),
                    ( $plan->v3_events ? ( events => $plan->v3_events ) : () ),
                };
            }
            local $self->{_v3_action_writes_override} = $plan->v3_action_grant
              if $plan->can('v3_action_grant')
              && ref( $plan->v3_action_grant ) eq 'HASH';
            local $self->{_may_leave} =
              { map { $_ => 1 } @{ $plan->v3_may_leave } }
              if $plan->can('v3_may_leave')
              && ref( $plan->v3_may_leave ) eq 'ARRAY';
            if ( ref( $plan->collection_patches ) eq 'HASH'
                && keys %{ $plan->collection_patches } )
            {
                my ($graph) =
                  Selecto::Action::Graph->build( $self, $plan, %options );
                return {
                    phase     => 'preview',
                    action    => $plan->action,
                    decision  => $decision,
                    statement => $self->_rules_transaction(
                        sub { Selecto::Action::Graph->preview( $self, $graph ) }
                    )
                };
            }
            my $command = $self->action_command( $plan, %options );
            return {
                phase     => 'preview',
                action    => $plan->action,
                decision  => $decision,
                statement => $self->preview_write($command),
                (
                    $review
                    ? (
                        review => Selecto::Action::Confirmation->review(
                            $self, $plan, $command
                        )
                      )
                    : ()
                ),
            };
        },
        accepted_work => Selecto::Action::Planner->_accepted_proof_work($plan),
        limits        => $self->{limits}
    );
}

# A person's part in one phase of an action, checked before any authorization
# is used up: whether a preview shows a review, or what an execution has to
# compare. False when no person is asked.
sub _confirmation {
    my ( $self, $phase, $plan, $options ) = @_;
    Selecto::Action::Planner->validate_plan_limits( $self->{domain}, $plan,
        limits => $self->{limits} );
    Selecto::Action::Confirmation->check_options( $phase, $plan, $options );
    return Selecto::Action::Confirmation->confirmed( $self, $plan,
        $options->{confirmed} )
      if $phase eq 'execute';
    return ( $options->{review}
          || Selecto::Action::Confirmation->required( $self->{domain}, $plan ) )
      && Selecto::Action::Confirmation->reviewed( $self, $plan );
}

sub execute_action {
    my $self = shift;
    return $self->_attempt_operation( '_execute_action_operation', @_ );
}

sub _execute_action_operation {
    my ( $self, $plan, %options ) = @_;
    return Selecto::Write::FieldValidators->with_budget(
        sub {
            return $self->_execute_action( $plan, %options );
        },
        limits => $self->{limits}
    );
}

sub _execute_action {
    my ( $self, $plan, %options ) = @_;
    $self->assert_domain_identity;
    $self->_validate_selected_action($plan) unless exists( $options{grant} );
    my $confirmed = $self->_confirmation( 'execute', $plan, \%options );
    my $decision  = $self->_authorize_action( $plan, 'execute', %options );
    $self->_validate_selected_action($plan) if exists( $options{grant} );
    return $self->_with_action_conditions(
        $plan, 1,
        sub {
            $self->_execute_checked_action( $plan, $decision, $confirmed,
                %options );
        }
    );
}

sub _v3_values_match {
    my ( $kind, $left, $right ) = @_;
    return 1 if !defined($left) && !defined($right);
    return 0 unless defined($left) && defined($right);
    my $k = lc( $kind // 'string' );
    require Selecto::Domain::V3::Values;
    return 1 if Selecto::Domain::V3::Values::alike( $k, $left, $right );
    if ( $k eq 'uuid' || $k eq 'citext' ) {
        return !ref($left) && !ref($right) && lc("$left") eq lc("$right") ? 1 : 0;
    }
    if ( $k eq 'integer' || $k eq 'bigint' ) {
        if (   !ref($left)
            && !ref($right)
            && "$left" =~ /\A-?(?:0|[1-9][0-9]*)\z/
            && "$right" =~ /\A-?(?:0|[1-9][0-9]*)\z/ )
        {
            return "$left" eq "$right" ? 1 : 0;
        }
    }
    if ( $k eq 'boolean' ) {
        my $b = sub {
            my ($v) = @_;
            return ${$v} ? 1 : 0 if JSON::PP::is_bool($v);
            return ( "$v" eq '0' || lc("$v") eq 'f' || lc("$v") eq 'false' || !length("$v") ) ? 0 : 1;
        };
        return $b->($left) == $b->($right) ? 1 : 0;
    }
    return !ref($left) && !ref($right) && "$left" eq "$right" ? 1 : 0;
}

sub _verify_v3_host_row_rules_and_refs {
    my ( $self, $domain, $adapter, $plan, $counts_as, $after, $changed ) = @_;
    return unless ref($after) eq 'HASH' && ref($changed) eq 'HASH' && %$changed;

    # 1. Enforce Data Rules on every column set/changed by the host command.
    if ( my $rules = $domain->rules ) {
        my $fields = $domain->fields // {};
        my $coerce = sub {
            my ( $col, $v ) = @_;
            return unless defined $v;
            my $t = lc( $fields->{$col} // 'string' );
            if ( $t eq 'boolean' ) {
                return JSON::PP::is_bool($v)
                  ? $v
                  : ( ( "$v" eq '0' || lc("$v") eq 'f' || lc("$v") eq 'false' || !length("$v") )
                    ? JSON::PP::false
                    : JSON::PP::true );
            }
            if ( ( $t eq 'integer' || $t eq 'bigint' )
                && !ref($v)
                && "$v" =~ /\A-?(?:0|[1-9][0-9]*)\z/
                && length("$v") <= 15 )
            {
                return 0 + $v;
            }
            if ( $t eq 'float'
                && !ref($v)
                && "$v" =~ /\A-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?\z/ )
            {
                return 0 + $v;
            }
            return $v;
        };
        my %cand =
          map { ( $_ => scalar( $coerce->( $_, $after->{$_} ) ) ) } keys %$after;
        my %chg_vals =
          map { ( $_ => scalar( $coerce->( $_, $changed->{$_} ) ) ) }
          keys %$changed;
        my %written_set = map { ( $_ => 1 ) } keys %$changed;

        require Selecto::WriteRules;
        if ( @{ $rules->applicable_paths( 'input', $counts_as ) } ) {
            Selecto::WriteRules->evaluate(
                $rules, 'input', $counts_as, \%chg_vals,
                domain => $domain,
            );
        }
        for my $stage (qw(candidate transaction)) {
            next
              unless @{
                $rules->applicable_paths( $stage, $counts_as, undef,
                    \%written_set )
              };
            Selecto::WriteRules->evaluate(
                $rules, $stage, $counts_as, \%cand,
                domain                    => $domain,
                authoritative_transaction => 1,
                written_fields            => \%written_set,
            );
        }
    }

    # 2. Enforce refers_to foreign-key & scope guards on set/changed columns.
    my $fk_op  = $counts_as eq 'upsert' ? 'update' : $counts_as;
    my $fk_cmd = Selecto::Write::Command->new(
        operation   => $fk_op,
        relation    => $domain->table,
        assignments => { %$changed },
    );
    my $fk_req = eval { $self->required_write_guard($fk_op) };
    my $guards = _foreign_key_guards(
        _domain_references($domain),
        $fk_cmd,
        $self->_reference_tenant_sets(
            $self->_trusted_tenant_sets($fk_req), $fk_req
        ),
        $self->_reference_limit($fk_req),
        engine_scopes => $self->{scope},
    );
    if ( ref($guards) eq 'ARRAY' && @$guards ) {
        my @params;
        my $guard_sql = $adapter->_compile_foreign_key_guards(
            $fk_cmd->with_foreign_key_guards($guards), \@params );
        if ( defined $guard_sql ) {
            my $held;
            my $ok = eval {
                ($held) = $adapter->dbh->selectrow_array(
                    "SELECT CASE WHEN $guard_sql THEN 1 ELSE 0 END",
                    {}, @params
                );
                1;
            };
            die $adapter->normalize_error($@) unless $ok;
            Selecto::Error->throw(
                'database_foreign_key_violation',
                'host command wrote a reference outside caller scope',
                { action => $plan->action }
            ) unless $held;
        }
    }
    return;
}

sub _execute_checked_action {
    my ( $self, $plan, $decision, $confirmed, %options ) = @_;
    return Selecto::DataRules->_with_proof_budget(
        sub {
            $self->_check_v3_action_input_refs($plan);
            if ( $plan->operation eq 'host' || $plan->operation eq 'events' ) {
                my $cb =
                  $plan->operation eq 'host'
                  ? ( $options{command_handler} // $self->{command_handler} )
                  : ( $options{event_handler}   // $self->{event_handler} );
                my $spec =
                  $plan->operation eq 'host' ? $plan->v3_host : $plan->v3_events;
                Selecto::Error->throw(
                    'unsupported_feature',
                    $plan->operation eq 'host'
                    ? 'host command handler is not configured for this action'
                    : 'event store handler is not configured for this action',
                    {
                        action  => $plan->action,
                        feature => $plan->operation eq 'host'
                        ? 'host_command'
                        : 'events',
                    }
                ) unless ref($cb) eq 'CODE';

                $self->assert_tenant_boundary( access => 'write' );
                my $domain = $self->{domain};
                my $scopes = $domain->can('scopes') ? ( $domain->scopes // {} ) : {};
                for my $sname ( sort keys %$scopes ) {
                    next if $sname eq 'tenant';
                    Selecto::Error->throw(
                        'missing_tenant_scope',
                        "required scope $sname is missing",
                        { scope => $sname, column => $scopes->{$sname} }
                    ) unless defined( ( $self->{scope} // {} )->{$sname} );
                }

                my $refusals =
                  ref($spec) eq 'HASH' && ref( $spec->{refusals} ) eq 'HASH'
                  ? $spec->{refusals}
                  : {};
                my $counts_as =
                  $plan->operation eq 'host' && ref($spec) eq 'HASH'
                  ? $spec->{counts_as}
                  : undef;
                my $pks    = $domain->primary_keys;
                my $v3_doc = $domain->can('as_document') ? $domain->as_document : {};
                my $act_def =
                  ref($v3_doc) eq 'HASH' && ref( $v3_doc->{actions} ) eq 'HASH'
                  ? ( $v3_doc->{actions}{ $plan->action } // {} )
                  : {};
                my $if_list =
                  ref( $act_def->{if} ) eq 'ARRAY' ? $act_def->{if} : [];

                my @target_tuples;
                my $raw_target = $plan->target;
                if ( defined $raw_target ) {
                    my @items;
                    if ( ref($raw_target) eq 'HASH'
                        && ref( $raw_target->{ids} ) eq 'ARRAY' )
                    {
                        @items = @{ $raw_target->{ids} };
                    }
                    elsif ( ref($raw_target) eq 'ARRAY' ) {
                        @items = @$raw_target;
                    }
                    else {
                        @items = ($raw_target);
                    }
                    for my $it (@items) {
                        if ( ref($it) eq 'HASH' ) {
                            my @t;
                            for my $pk (@$pks) {
                                my $v = $it->{$pk};
                                if ( !defined($v) ) {
                                    for my $sn ( keys %$scopes ) {
                                        if ( $scopes->{$sn} eq $pk ) {
                                            $v = ( $self->{scope} // {} )->{$sn};
                                            last;
                                        }
                                    }
                                }
                                Selecto::Error->throw( 'cardinality_mismatch',
                                    'action target missing primary key column' )
                                  unless defined $v;
                                push @t, $v;
                            }
                            push @target_tuples, \@t;
                        }
                        else {
                            Selecto::Error->throw( 'cardinality_mismatch',
                                'composite primary key target requires object' )
                              unless @$pks == 1;
                            push @target_tuples, [$it];
                        }
                    }
                }
                elsif ( defined($counts_as)
                    && ( $counts_as eq 'update' || $counts_as eq 'delete' ) )
                {
                    Selecto::Error->throw( 'cardinality_mismatch',
                        "action $plan->{action} requires at least one target" );
                }

                my $run_cb = sub {
                    my $adapter = $self->{adapter};
                    my $has_dbh = $adapter->can('dbh') && $adapter->dbh ? 1 : 0;
                    my @stored_cols = sort grep {
                        ref( $domain->_field_metadata_view($_)->{computed} ) ne
                          'HASH'
                    } keys %{ $domain->fields };
                    my %before_by_key;

                    if ( @target_tuples && $has_dbh ) {
                        local $adapter->{_selecto_scopes}  = $self->{scope};
                        local $adapter->{_selecto_context} = {
                            %{ $self->{write_context} // {} },
                            %{ $self->{context}       // {} },
                            (
                                map { $_ => $self->{scope}{$_} }
                                  keys %{ $self->{scope} // {} }
                            ),
                        };
                        my $pk_pred = _pk_tuple_predicate( $pks, \@target_tuples );
                        my @conds   = ($pk_pred);
                        for my $sn ( sort keys %$scopes ) {
                            next if $sn eq 'tenant' && $domain->all_tenants;
                            my $scol = $scopes->{$sn};
                            my $sval = ( $self->{scope} // {} )->{$sn};
                            push @conds, Selecto::Expression->eq( $scol, $sval )
                              if defined $sval;
                        }
                        for my $ic (@$if_list) {
                            push @conds,
                              Selecto::Expression->from_filter_ast($ic);
                        }
                        my $where =
                          @conds == 1
                          ? $conds[0]
                          : Selecto::Expression->all( \@conds );
                        my $q =
                          Selecto::Query->new->select(@stored_cols)->where($where);
                        my $stmt = do {
                            local $Selecto::Domain::V3::QueryGuard::INTERNAL = 1;
                            $adapter->compile( $domain, $q );
                        };
                        if ( $adapter->name eq 'postgresql' ) {
                            $stmt = Selecto::Statement->new(
                                sql => $stmt->sql
                                  . ' FOR UPDATE OF '
                                  . $adapter->_sql_name('s0'),
                                params       => $stmt->params,
                                columns      => $stmt->columns,
                                adapter_name => $stmt->adapter_name,
                            );
                        }
                        my $rows = $adapter->execute_query($stmt)->{rows} // [];
                        if ( scalar(@$rows) != scalar(@target_tuples) ) {
                            Selecto::Error->throw(
                                'cardinality_mismatch',
                                'action targets did not match visible eligible rows',
                                {
                                    action   => $plan->action,
                                    expected => scalar(@target_tuples),
                                    matched  => scalar(@$rows),
                                }
                            );
                        }
                        for my $r (@$rows) {
                            my %h =
                              map { ( $stored_cols[$_] => $r->[$_] ) }
                              0 .. $#stored_cols;
                            my $k = _pk_tuple_key( [ map { $h{$_} } @$pks ] );
                            $before_by_key{$k} = \%h;
                        }
                    }

                    my $res = $cb->(
                        $self,
                        {
                            action  => $plan->action,
                            kind    => $plan->operation,
                            inputs  => $plan->inputs,
                            target  => $plan->target,
                            scope   => $self->{scope},
                            context => $self->{context},
                            ( $plan->v3_host   ? ( host   => $plan->v3_host )   : () ),
                            ( $plan->v3_events ? ( events => $plan->v3_events ) : () ),
                        }
                    );
                    if (   ref($res) eq 'HASH'
                        && defined( $res->{refuse} )
                        && !ref( $res->{refuse} ) )
                    {
                        my $code = "$res->{refuse}";
                        Selecto::Error->throw(
                            'internal_failure',
                            "undeclared action refusal $code",
                            { action => $plan->action, reason => $code }
                        ) unless exists $refusals->{$code};
                        my $rdef = $refusals->{$code};
                        my $msg =
                            ref($rdef) eq 'HASH' && defined( $rdef->{message} )
                          ? "$rdef->{message}"
                          : defined($rdef) && !ref($rdef)
                          ? "$rdef"
                          : $code;
                        Selecto::Error->throw(
                            'action_refused',
                            $msg,
                            {
                                action => $plan->action,
                                reason => $code,
                            }
                        );
                    }

                    # Post-execution counts_as verification inside the same transaction
                    if ( defined($counts_as) && $has_dbh ) {
                        local $adapter->{_selecto_scopes}  = $self->{scope};
                        local $adapter->{_selecto_context} = {
                            %{ $self->{write_context} // {} },
                            %{ $self->{context}       // {} },
                            (
                                map { $_ => $self->{scope}{$_} }
                                  keys %{ $self->{scope} // {} }
                            ),
                        };
                        my $bare_dom = $domain->with_required_predicate(undef);
                        if ( $counts_as eq 'delete' ) {
                            my $pk_pred = _pk_tuple_predicate( $pks, \@target_tuples );
                            my $q = Selecto::Query->new->select( $pks->[0] )->where($pk_pred);
                            my $stmt = do {
                                local $Selecto::Domain::V3::QueryGuard::INTERNAL = 1;
                                $adapter->compile( $bare_dom, $q );
                            };
                            my $left = $adapter->execute_query($stmt)->{rows} // [];
                            Selecto::Error->throw(
                                'internal_failure',
                                'host command with counts_as delete left target rows behind',
                                { action => $plan->action }
                            ) if @$left;
                        }
                        elsif ( $counts_as eq 'update' ) {
                            my $pk_pred = _pk_tuple_predicate( $pks, \@target_tuples );
                            my $q_raw = Selecto::Query->new->select(@stored_cols)->where($pk_pred);
                            my $stmt_raw = do {
                                local $Selecto::Domain::V3::QueryGuard::INTERNAL = 1;
                                $adapter->compile( $bare_dom, $q_raw );
                            };
                            my $after_rows = $adapter->execute_query($stmt_raw)->{rows} // [];
                            Selecto::Error->throw(
                                'internal_failure',
                                'host command with counts_as update lost or moved target rows',
                                { action => $plan->action }
                            ) unless scalar(@$after_rows) == scalar(@target_tuples);

                            my $writes_view = $domain->_writes_view // {};
                            my $transitions = $writes_view->{transitions} // {};
                            my $fspecs      = $writes_view->{fields}      // {};
                            require Selecto::Domain::V3::Values;
                            my %changed_cols;

                            for my $r (@$after_rows) {
                                my %after =
                                  map { ( $stored_cols[$_] => $r->[$_] ) }
                                  0 .. $#stored_cols;
                                for my $sn ( sort keys %$scopes ) {
                                    my $scol = $scopes->{$sn};
                                    my $want = ( $self->{scope} // {} )->{$sn};
                                    next unless defined $want;
                                    my $got  = $after{$scol};
                                    my $skind = $domain->fields->{$scol} // 'string';
                                    Selecto::Error->throw(
                                        'internal_failure',
                                        "host command moved row outside scope $sn",
                                        { action => $plan->action, scope => $sn }
                                    ) unless defined($got)
                                      && _v3_values_match( $skind, $got, $want );
                                }
                                my $k      = _pk_tuple_key( [ map { $after{$_} } @$pks ] );
                                my $before = $before_by_key{$k};
                                Selecto::Error->throw(
                                    'internal_failure',
                                    'host command changed target primary key',
                                    { action => $plan->action }
                                ) unless ref($before) eq 'HASH';

                                my %row_changed;
                                for my $col (@stored_cols) {
                                    my $kind = $domain->fields->{$col} // 'string';
                                    my ( $b, $a ) = ( $before->{$col}, $after{$col} );
                                    my $same = _v3_values_match( $kind, $b, $a );
                                    next if $same;
                                    $changed_cols{$col} = 1;
                                    $row_changed{$col}  = $a;
                                    if ( ref( $fspecs->{$col} ) eq 'HASH'
                                        && $fspecs->{$col}{required}
                                        && !defined($a) )
                                    {
                                        Selecto::Error->throw(
                                            'missing_required_write_fields',
                                            "host command emptied required field $col",
                                            { fields => [$col] }
                                        );
                                    }
                                    if ( exists $transitions->{$col} ) {
                                        my $allowed_map = $transitions->{$col};
                                        my $ok          = 0;
                                        if ( !defined($b) && defined($a) ) {
                                            $ok = 1; # actions may set first transition value
                                        }
                                        elsif ( defined($b)
                                            && defined($a)
                                            && ref($allowed_map) eq 'HASH' )
                                        {
                                            for my $fk ( keys %$allowed_map ) {
                                                my $fv =
                                                  Selecto::Domain::V3::Values::keyed( $kind, $fk );
                                                next
                                                  unless Selecto::Domain::V3::Values::alike(
                                                    $kind, $fv, $b );
                                                my $tlist = $allowed_map->{$fk};
                                                if (
                                                    ref($tlist) eq 'ARRAY'
                                                    && grep {
                                                        Selecto::Domain::V3::Values::alike(
                                                            $kind, $_, $a )
                                                    } @$tlist
                                                  )
                                                {
                                                    $ok = 1;
                                                    last;
                                                }
                                            }
                                        }
                                        Selecto::Error->throw(
                                            'invalid_action_transition',
                                            "host command violated transition on $col",
                                            { field => $col, from => $b, to => $a }
                                        ) unless $ok;
                                    }
                                }
                                $self->_verify_v3_host_row_rules_and_refs(
                                    $domain, $adapter, $plan, 'update',
                                    \%after, \%row_changed
                                ) if keys %row_changed;
                            }

                            if ( $self->_has_v3_required_filters ) {
                                local $self->{_may_leave} =
                                  { map { $_ => 1 } @{ $plan->v3_may_leave // [] } }
                                  if $plan->can('v3_may_leave')
                                  && ref( $plan->v3_may_leave ) eq 'ARRAY';
                                my $dummy_cmd = Selecto::Write::Command->new(
                                    operation   => 'update',
                                    relation    => $domain->table,
                                    assignments => \%changed_cols,
                                );
                                $self->_enforce_v3_required_filters_post(
                                    $dummy_cmd, undef, \@target_tuples, undef
                                );
                            }
                        }
                        elsif ( $counts_as eq 'insert' || $counts_as eq 'upsert' ) {
                            Selecto::Error->throw(
                                'internal_failure',
                                "host command with counts_as $counts_as must return a hash with rows/keys",
                                { action => $plan->action }
                            ) unless ref($res) eq 'HASH';

                            my $raw_list;
                            my $has_explicit_list = 0;
                            for my $k (qw(rows keys ids targets)) {
                                next unless exists $res->{$k};
                                Selecto::Error->throw(
                                    'internal_failure',
                                    "host command with counts_as $counts_as must return an array for $k",
                                    { action => $plan->action }
                                ) unless ref( $res->{$k} ) eq 'ARRAY';
                                $raw_list          = $res->{$k};
                                $has_explicit_list = 1;
                                last;
                            }
                            if ( !$has_explicit_list && exists $res->{values} ) {
                                Selecto::Error->throw(
                                    'internal_failure',
                                    "host command with counts_as $counts_as must return a hash for values",
                                    { action => $plan->action }
                                ) unless ref( $res->{values} ) eq 'HASH';
                                $raw_list          = [ $res->{values} ];
                                $has_explicit_list = 1;
                            }
                            Selecto::Error->throw(
                                'internal_failure',
                                "host command with counts_as $counts_as must report written rows or keys",
                                { action => $plan->action }
                            ) unless $has_explicit_list;

                            my @out_tuples;
                            for my $it (@$raw_list) {
                                if ( ref($it) eq 'HASH' ) {
                                    my @t;
                                    for my $pk (@$pks) {
                                        my $v = $it->{$pk};
                                        if ( !defined($v) ) {
                                            for my $sn ( keys %$scopes ) {
                                                $v = ( $self->{scope} // {} )->{$sn}
                                                  if $scopes->{$sn} eq $pk;
                                            }
                                        }
                                        Selecto::Error->throw(
                                            'internal_failure',
                                            "host command with counts_as $counts_as returned incomplete primary key ($pk)",
                                            { action => $plan->action, field => $pk }
                                        ) unless defined($v)
                                          && ( !ref($v) || JSON::PP::is_bool($v) );
                                        push @t, $v;
                                    }
                                    push @out_tuples, \@t;
                                }
                                elsif ( defined($it) && !ref($it) && @$pks == 1 ) {
                                    push @out_tuples, [$it];
                                }
                                else {
                                    Selecto::Error->throw(
                                        'internal_failure',
                                        "host command with counts_as $counts_as returned invalid primary key entry",
                                        { action => $plan->action }
                                    );
                                }
                            }
                            Selecto::Error->throw(
                                'internal_failure',
                                "host command with counts_as $counts_as reported affected_rows without keys",
                                { action => $plan->action }
                            ) if !@out_tuples && ( $res->{affected_rows} // 0 ) > 0;

                            if (@out_tuples) {
                                my $pk_pred = _pk_tuple_predicate( $pks, \@out_tuples );
                                my $q_raw   = Selecto::Query->new->select(@stored_cols)->where($pk_pred);
                                my $stmt_raw = do {
                                    local $Selecto::Domain::V3::QueryGuard::INTERNAL = 1;
                                    $adapter->compile( $bare_dom, $q_raw );
                                };
                                my $rows = $adapter->execute_query($stmt_raw)->{rows} // [];
                                Selecto::Error->throw(
                                    'internal_failure',
                                    "host command with counts_as $counts_as reported missing row",
                                    { action => $plan->action }
                                ) unless scalar(@$rows) == scalar(@out_tuples);
                                my $writes_view = $domain->_writes_view // {};
                                my $fspecs      = $writes_view->{fields} // {};
                                require Selecto::Domain::V3::Values;
                                for my $r (@$rows) {
                                    my %after =
                                      map { ( $stored_cols[$_] => $r->[$_] ) }
                                      0 .. $#stored_cols;
                                    for my $sn ( sort keys %$scopes ) {
                                        my $scol = $scopes->{$sn};
                                        my $want = ( $self->{scope} // {} )->{$sn};
                                        next unless defined $want;
                                        my $got   = $after{$scol};
                                        my $skind = $domain->fields->{$scol} // 'string';
                                        Selecto::Error->throw(
                                            'internal_failure',
                                            "host command wrote row outside scope $sn",
                                            { action => $plan->action, scope => $sn }
                                        ) unless defined($got)
                                          && _v3_values_match( $skind, $got, $want );
                                    }
                                    for my $col (@stored_cols) {
                                        if ( ref( $fspecs->{$col} ) eq 'HASH'
                                            && $fspecs->{$col}{required}
                                            && !defined( $after{$col} ) )
                                        {
                                            Selecto::Error->throw(
                                                'missing_required_write_fields',
                                                "host command left required field $col null",
                                                { fields => [$col] }
                                            );
                                        }
                                    }
                                    $self->_verify_v3_host_row_rules_and_refs(
                                        $domain, $adapter, $plan, $counts_as,
                                        \%after, \%after
                                    );
                                }
                                if ( $self->_has_v3_required_filters ) {
                                    my $q_vis = Selecto::Query->new->select( $pks->[0] )->where($pk_pred);
                                    my $stmt_vis = do {
                                        local $Selecto::Domain::V3::QueryGuard::INTERNAL = 1;
                                        $adapter->compile( $domain, $q_vis );
                                    };
                                    my $vis = $adapter->execute_query($stmt_vis)->{rows} // [];
                                    Selecto::Error->throw(
                                        'write_scope_violation',
                                        'host command wrote row outside domain required_filters',
                                        { action => $plan->action }
                                    ) if scalar(@$vis) < scalar(@out_tuples);
                                }
                            }
                        }
                    }

                    return $res;
                };
                my $host_out =
                  $self->{adapter}->can('dbh') && $self->{adapter}->dbh
                  ? $self->transaction($run_cb)
                  : $run_cb->();
                return {
                    phase    => 'execute',
                    action   => $plan->action,
                    decision => $decision,
                    result   => {
                        kind   => $plan->operation,
                        action => $plan->action,
                        inputs => $plan->inputs,
                        target => $plan->target,
                        ( $plan->v3_host   ? ( host   => $plan->v3_host )   : () ),
                        ( $plan->v3_events ? ( events => $plan->v3_events ) : () ),
                        ( defined($host_out) ? ( outcome => $host_out ) : () ),
                    },
                };
            }
            local $self->{_v3_action_writes_override} = $plan->v3_action_grant
              if $plan->can('v3_action_grant')
              && ref( $plan->v3_action_grant ) eq 'HASH';
            local $self->{_may_leave} =
              { map { $_ => 1 } @{ $plan->v3_may_leave } }
              if $plan->can('v3_may_leave')
              && ref( $plan->v3_may_leave ) eq 'ARRAY';
            if ( ref( $plan->collection_patches ) eq 'HASH'
                && keys %{ $plan->collection_patches } )
            {
                my ( $graph, $clients ) =
                  Selecto::Action::Graph->build( $self, $plan, %options );
                return {
                    phase    => 'execute',
                    action   => $plan->action,
                    decision => $decision,
                    result   => $self->_rules_transaction(
                        sub {
                            Selecto::Action::Graph->result(
                                $self->execute_graph($graph), $clients );
                        }
                    )
                };
            }
            my $command = $self->action_command( $plan, %options );
            return {
                phase    => 'execute',
                action   => $plan->action,
                decision => $decision,
                $confirmed
                ? (
                    result => Selecto::Action::Confirmation->execute(
                        $self, $plan, $command, $confirmed
                    ),
                    confirmed_by => $confirmed->{by},
                  )
                : ( result => $self->execute_write($command) ),
            };
        },
        accepted_work => Selecto::Action::Planner->_accepted_proof_work($plan),
        limits        => $self->{limits}
    );
}

# Issues a single-use grant for one phase of $plan after the host's resolver
# enables it. The grant is bound to the phase, the plan's content, this
# engine's domain and trusted tenant, and the actor in the context.
sub _validate_selected_action {
    my ( $self, $plan ) = @_;
    Selecto::Error->throw( 'invalid_action_plan', 'action plan required' )
      unless blessed($plan) && $plan->isa('Selecto::Action::Plan');
    Selecto::Action::Planner->validate_plan_limits( $self->{domain}, $plan,
        limits => $self->{limits} );
    Selecto::Write::FieldValidators->admit(
        $self->{domain}->_writes_view->{fields} // {},
        fields => [ sort keys %{ $plan->changes // {} } ],
        limits => $self->{limits}
    );
    return 1
      if Selecto::Action::Planner->_accepted_plan( $self->{domain}, $plan );
    Selecto::Error->throw( 'required_data_rule_pending',
        'ACTION_INPUT requires an original accepted plan' )
      if $self->{domain}->rules && @{
        $self->{domain}
          ->rules->applicable_paths( 'action_input', $plan->operation,
            $plan->action )
      };
    my $inputs = Selecto::Action::Planner->_copy_values(
        $plan->inputs // {},
        limits => $self->limits,
        code   => 'invalid_action_plan'
    );
    my $action = $self->domain->_actions_view->{ $plan->action };

    for my $declared ( $action->{inputs} // {},
        Selecto::Action::Planner->input_form( $action, $inputs )->{inputs} )
    {
        for my $name ( keys %$inputs ) {
            my $value = $inputs->{$name};
            my $default =
              ref( $declared->{$name} ) eq 'HASH'
              ? $declared->{$name}{default}
              : undef;
            delete $inputs->{$name}
              if ref($value) eq 'ARRAY'
              && @$value == 2
              && ( $value->[0] // '' ) eq 'system'
              && ( $value->[1] // '' ) eq 'now'
              && ref($default) eq 'ARRAY'
              && @$default == 2
              && ( $default->[0] // '' ) eq 'system'
              && ( $default->[1] // '' ) eq 'now';
        }
    }
    my $selected = $self->plan_action(
        { action => $plan->action, target => $plan->target, inputs => $inputs }
    );
    Selecto::Error->throw( 'action_plan_mismatch',
        'plan differs from the selected declared action' )
      unless Selecto::Action::Grant->plan_digest($selected) eq
      Selecto::Action::Grant->plan_digest($plan);
    return 1;
}

sub grant_action {
    return Selecto::DieScope::selecto(
        \&grant_action,
        [
                 ref( $_[0] )
              && $_[0]{adapter}
              && exists( $_[0]{adapter}{dbh} ) ? $_[0]{adapter}{dbh} : ()
        ],
        @_
    ) if $SIG{__DIE__};
    my ( $self, $plan, %options ) = @_;
    return Selecto::Write::FieldValidators->with_budget(
        sub {
            return $self->_grant_action( $plan, %options );
        },
        limits => $self->{limits}
    );
}

sub _grant_action {
    my ( $self, $plan, %options ) = @_;
    $self->assert_domain_identity;
    $self->_validate_selected_action($plan);
    Selecto::Action::Planner->validate_plan_limits( $self->{domain}, $plan,
        limits => $self->{limits} );
    my $phase    = $options{phase} // 'execute';
    my $decision = Selecto::Action::Capability->authorize(
        $plan, $phase,
        resolver => $options{resolver},
        context  => $options{context} // {},
    );

    # Every grant expires. A grant bridges a confirmation step, so it defaults
    # to the five minutes (and at most the hour) the Elixir planned operation
    # allows a confirmation.
    my $expires_in = $options{expires_in} // 300;
    Selecto::Error->throw( 'invalid_action_grant',
        'expires_in must be a positive number of seconds up to 3600' )
      unless $expires_in =~ /\A\d+(?:\.\d+)?\z/
      && $expires_in > 0
      && $expires_in <= 3600;
    return Selecto::Action::Grant->_issue(
        $self->_grant_binding( $plan, $phase, $options{context} ),
        decision   => $decision,
        expires_at => Time::HiRes::time() + $expires_in,
    );
}

sub _grant_binding {
    my ( $self, $plan, $phase, $context ) = @_;
    my $actor = ref($context) eq 'HASH' ? $context->{actor} : undef;
    $actor = $actor->{id} if ref($actor) eq 'HASH';
    return (
        phase  => "$phase",
        plan   => Selecto::Action::Grant->plan_digest($plan),
        domain => $self->{domain}->fingerprint,
        tenant => $self->{scope}{tenant},
        actor  => defined($actor) && !ref($actor) ? "$actor" : undef,
    );
}

# With grant => $grant the phase consumes that grant; otherwise it asks the
# resolver directly, which is the same as issuing and consuming a grant.
sub _authorize_action {
    my ( $self, $plan, $phase, %options ) = @_;
    Selecto::Action::Planner->validate_plan_limits( $self->{domain}, $plan,
        limits => $self->{limits} );
    Selecto::Error->throw( 'invalid_action_plan', 'action plan is required' )
      unless blessed($plan) && $plan->isa('Selecto::Action::Plan');
    return Selecto::Action::Grant->consume( $options{grant},
        $self->_grant_binding( $plan, $phase, $options{context} ),
    ) if exists $options{grant};
    return Selecto::Action::Capability->authorize(
        $plan, $phase,
        resolver => $options{resolver},
        context  => $options{context} // {},
    );
}

# Plan filters are field-first: [field, value] or [field, comparator, value].
sub _action_filter {
    my ($filter) = @_;
    Selecto::Error->throw( 'invalid_action_plan',
        'action filters must be arrays' )
      unless ref($filter) eq 'ARRAY' && ( @$filter == 2 || @$filter == 3 );
    my ( $field, @rest ) = @$filter;
    return Selecto::Expression->eq( $field, $rest[0] ) if @rest == 1;
    my ( $comparator, $value ) = @rest;
    return Selecto::Expression->in( $field, $value ) if $comparator eq 'in';
    my $method = $ACTION_COMPARATOR{$comparator} // Selecto::Error->throw(
        'invalid_action_plan',
        'unsupported action filter comparator',
        { comparator => $comparator }
    );
    return Selecto::Expression->$method( $field, $value );
}

# Only the planner's separate authored-instruction map grants executable
# meaning. A literal JSON array with the same display value stays literal.
sub _action_assignments {
    my ( $plan, $domain ) = @_;
    my $changes = $plan->changes;
    my $system  = $plan->system_values // {};
    Selecto::Error->throw( 'invalid_action_changes',
        'system values must be an object' )
      unless ref($system) eq 'HASH';
    my %assignments;
    for my $field ( keys %{ $changes // {} } ) {
        my $value = $changes->{$field};
        my $type  = $domain->fields->{$field} // '';
        if ( exists( $system->{$field} ) ) {
            Selecto::Error->throw(
                'invalid_action_changes',
                'action change value is not portable',
                { field => $field }
              )
              unless defined( $system->{$field} )
              && !ref( $system->{$field} )
              && $system->{$field} eq 'now'
              && ref($value) eq 'ARRAY'
              && @$value == 2
              && ( $value->[0] // '' ) eq 'system'
              && ( $value->[1] // '' ) eq 'now'
              && $type =~
              /\A(?:utc_datetime|naive_datetime|datetime|timestamp|date)\z/;
            $value = Selecto::Write::Expression->current_timestamp;
        }
        elsif ( ref($value) && !JSON::PP::is_bool($value) ) {
            Selecto::Error->throw(
                'invalid_action_changes',
                'structured input requires a JSON field',
                { field => $field }
            ) unless $type =~ /\A(?:json|jsonb|map)\z/;
            my $encoded = eval { $_JSON_CANONICAL->encode($value); };
            Selecto::Error->throw(
                'invalid_action_changes',
                'action JSON value is not portable',
                { field => $field }
            ) if $@;
            $value = $encoded;
        }
        $assignments{$field} = $value;
    }
    return \%assignments;
}

sub _normalize_write_command {
    my ( $self, $command ) = @_;
    return $command
      unless blessed($command)
      && $command->isa('Selecto::Write::Command')
      && $command->relation eq $self->{domain}->table
      && $command->operation ne 'delete';
    return $command->with_assignments(
        $self->{domain}->normalize_write_assignments( $command->assignments ),
    );
}

sub query_library {
    my ($self) = @_;
    return Selecto::QueryLibrary->library( $self->domain );
}

sub apply_segment {
    my ( $self, $query, $id, $params ) = @_;
    return Selecto::QueryLibrary->apply_segment( $self->domain, $query, $id,
        $params // {},
        $self->{limits} );
}

sub apply_segments {
    my ( $self, $query, $ids, $params ) = @_;
    return Selecto::QueryLibrary->apply_segments( $self->domain, $query, $ids,
        $params // {},
        $self->{limits} );
}

sub apply_projection {
    my ( $self, $query, $ids ) = @_;
    return Selecto::QueryLibrary->apply_projection( $self->domain, $query,
        $ids, $self->{limits} );
}

sub apply_ordering {
    my ( $self, $query, $id ) = @_;
    return Selecto::QueryLibrary->apply_ordering( $self->domain, $query, $id );
}

sub apply_view {
    my ( $self, $query, $id, $params ) = @_;
    return Selecto::QueryLibrary->apply_view( $self->domain, $query, $id,
        $params // {},
        $self->{limits} );
}

sub enforce_query {
    my ( $self, $command, $query ) = @_;
    return $self->enforce_query_evidence(
        $command,
        Selecto::QueryEnforcement->capture(
            $self->domain, $query, $self->adapter
        ),
    );
}

sub enforce_query_evidence {
    my ( $self, $command, $evidence ) = @_;
    Selecto::Error->throw(
        'query_enforcement_unsupported_operation',
        'query-enforced upsert is not supported'
    ) if $command->operation eq 'upsert';
    Selecto::QueryEnforcement::validate_source( $self->domain,
        $command->relation, $evidence );
    my $tenant_field = $self->domain->tenant_field;
    Selecto::Error->throw( 'missing_tenant_scope',
        'trusted tenant scope is required' )
      if defined($tenant_field)
      && !_has_tenant_conjunct( $command->scope_predicate, $tenant_field )
      && !$self->_scopes_tenant_field($tenant_field);
    return $command->with_query_enforcement($evidence);
}

# $command without the tenant in its guard that this engine holds it to anyway.
# Only the engine that runs it knows: another one may have made it.
sub _without_own_tenant {
    my ( $self, $command ) = @_;
    my $guard   = $command->query_enforcement // return $command;
    my $limited = $guard->limited_for( $self->{domain}->tenant_field,
        $self->{scope}{tenant} );
    return $command if refaddr($limited) == refaddr($guard);
    return $command->_with( query_enforcement => $limited );
}

# True when execution will add the trusted tenant for this field itself.
sub _scopes_tenant_field {
    my ( $self, $field ) = @_;

    # Public write authority is explicit (TB007): the engine tenant authorizes a
    # public write only when the domain declares writes.scope.tenant (a schema 2
    # tenant always does). The write binder still confines every write to it.
    my $scope  = $self->{domain}->_write_limit_scope;
    my $column = $self->_write_tenant_column;
    return
         $scope
      && defined($column)
      && $column eq $field
      && defined( $self->{scope}{tenant} );
}

# A scope counts as tenant-scoped only when a positive conjunct (eq or in over
# literals) constrains the tenant field at the top level of the AND tree.
# Negations and OR branches never satisfy the requirement.
sub _has_tenant_conjunct {
    my ( $expression, $field ) = @_;
    return 0
      unless blessed($expression) && $expression->isa('Selecto::Expression');
    my $kind = $expression->kind;
    return _is_tenant_comparison( $expression, $field )
      if $kind eq 'eq' || $kind eq 'in';
    return 0 unless $kind eq 'and';
    for my $conjunct ( @{ $expression->arguments->[0] // [] } ) {
        return 1 if _has_tenant_conjunct( $conjunct, $field );
    }
    return 0;
}

sub _is_tenant_comparison {
    my ( $expression, $field ) = @_;
    my @arguments = @{ $expression->arguments };
    return 0 unless @arguments >= 2;
    my $operand = $arguments[0];
    return 0 unless blessed($operand) && $operand->isa('Selecto::Expression');
    return 0 unless $operand->kind eq 'field';
    return 0 unless $operand->arguments->[0] eq $field;
    my $value = $arguments[1];

    if ( $expression->kind eq 'eq' ) {
        return 0
          unless blessed($value)
          && $value->isa('Selecto::Expression')
          && $value->kind eq 'literal';
        my $literal = $value->arguments->[0];
        return defined($literal) && !ref($literal);
    }
    return 0 unless ref($value) eq 'ARRAY' && @$value;

    # Selecto::Expression->in stores raw scalar list elements; each is bound
    # as a parameter downstream, so only defined non-references qualify.
    for my $element (@$value) {
        return 0 if !defined($element) || ref($element);
    }
    return 1;
}

# Writes are governed by the engine's domain by default: commands must target
# the domain table, assignment fields must be declared root fields, and when
# the contract declares a writes section its per-operation switches and
# per-field permissions are enforced. enforce_query remains the row-guard.
sub _validate_write_command {
    my ( $self, $command, %options ) = @_;
    Selecto::Error->throw( 'invalid_write', 'write command required' )
      unless blessed($command) && $command->isa('Selecto::Write::Command');
    Selecto::Error->throw(
        'write_relation_mismatch',
        'write relation must be the domain table',
        { relation => $command->relation, expected => $self->{domain}->table },
    ) unless $command->relation eq $self->{domain}->table;
    if ( defined $command->query_enforcement ) {
        Selecto::QueryEnforcement::validate_source( $self->{domain},
            $command->relation, $command->query_enforcement );
        my $tenant_field = $self->{domain}->tenant_field;
        Selecto::Error->throw( 'missing_tenant_scope',
            'trusted tenant scope is required' )
          if defined($tenant_field)
          && !_has_tenant_conjunct( $command->scope_predicate, $tenant_field );
    }

    # Computed fields are derived by the adapter; they never have storage.
    for my $field ( sort keys %{ $command->assignments } ) {
        Selecto::Error->throw(
            'write_field_not_writable',
            'computed fields are read-only',
            { field => $field },
          )
          if ref( $self->{domain}->_field_metadata_view($field)->{computed} )
          eq 'HASH';
    }
    my $effective_writes = _checked_writes( $self->{domain}->_writes_view );
    my $effective_cols =
      ( ( $self->{domain}->_contract_view // {} )->{source} // {} )->{columns};
    if ( ref( $self->{_v3_action_writes_override} ) eq 'HASH' ) {
        $effective_writes =
          _merge_v3_action_writes( $effective_writes,
            $self->{_v3_action_writes_override},
            $self->{domain} );
        $effective_cols =
          {};    # Action opens its own write for its named stored columns
    }
    return $self->_validate_command_against_contract(
        $command,
        fields       => _field_types( $self->{domain} ),
        types        => _field_types( $self->{domain} ),
        input_fields => _input_fields( $self->{domain}, $command->operation ),
        columns      => $effective_cols,
        writes       => $effective_writes,
        values_foreign_keys => $self->{domain}->_values_foreign_keys_view,
        allowed_ops         => undef,
        reference_only      => $options{reference_only},
        label               => $command->relation,
        trusted_field       => $options{trusted_field},
        empty_upsert_mask   => $self->_admits_empty_upsert_mask,
        computed            => sub {
            ref( $self->{domain}->_field_metadata_view( $_[0] )->{computed} )
              eq 'HASH';
        },
    );
}

# The storage check of an insert judges the values that its conditions read, with
# codes of its own (Selecto::InsertAdmission). Every other value is judged here. One
# that an input rule reads is judged after the rule, which may normalize or refuse it
# (Selecto::WriteRules, _prepare_submitted).
sub _check_input_values {
    my ( $self, $command ) = @_;
    my $domain = $self->{domain};
    my $only   = _input_fields( $domain, $command->operation );
    my $given  = $command->assignments;
    return _check_assigned_values(
        $command,
        { map { $_ => $given->{$_} } grep { $only->{$_} } keys %$given },
        {
            types   => _field_types($domain),
            columns =>
              ( ( $domain->_contract_view // {} )->{source} // {} )->{columns}
        }
    );
}

sub _input_fields {
    my ( $domain, $operation ) = @_;
    my $rules = $domain->rules or return {};
    return { map { ( $_->[0] => 1 ) }
          @{ $rules->applicable_paths( 'input', $operation ) } };
}

sub _check_assigned_values {
    my ( $command, $assignments, $context ) = @_;
    my %judged;
    if ( $command->operation =~ /\A(?:insert|upsert)\z/ ) {
        my $query = $command->query_enforcement;
        $judged{$_} = 1
          for _predicate_fields( $command->predicate,
            $command->scope_predicate, $query ? $query->predicate : undef );
    }
    require Selecto::InsertAdmission;
    for my $field ( sort keys %$assignments ) {
        next
          if $judged{$field}
          || $context->{input_fields}{$field}
          || defined( ( $context->{columns}{$field} // {} )->{storage} );
        Selecto::InsertAdmission->check_assigned( $context->{types}{$field},
            $assignments->{$field}, $field );
    }
    return;
}

# Present-but-malformed write sections fail closed; absent sections stay optional.
sub _checked_writes {
    my ($writes) = @_;
    return {} unless defined($writes);
    Selecto::Error->throw( 'invalid_domain',
        'writes section must be an object' )
      unless ref($writes) eq 'HASH';
    for my $key (qw(operations fields relationships)) {
        next unless exists( $writes->{$key} ) && defined( $writes->{$key} );
        Selecto::Error->throw( 'invalid_domain',
            "writes.$key must be an object" )
          unless ref( $writes->{$key} ) eq 'HASH';
    }
    return $writes;
}

sub _validate_command_against_contract {
    my ( $self, $command, %context ) = @_;
    my $operation = $command->operation;
    my $label     = $context{label} // $command->relation;
    if ( $context{allowed_ops} ) {
        my %allowed = map { ( "$_" => 1 ) } @{ $context{allowed_ops} };
        Selecto::Error->throw( 'write_operation_not_enabled',
            "operation $operation is not allowed for this relationship",
        ) unless $allowed{$operation};
    }
    my $writes = _checked_writes( $context{writes} );
    my $fields_spec =
      ref( $writes->{fields} ) eq 'HASH' ? $writes->{fields} : undef;

    # An engine writes only what a domain explicitly grants. A graph edge
    # grants its operations through the relationship's allowed_ops.
    Selecto::Error->throw(
        'write_policy_missing',
        "the $label write contract declares no writes.operations",
        {
            relation  => $context{label} // $command->relation,
            operation => $operation
        },
      )
      unless ref( $writes->{operations} ) eq 'HASH'
      || ( ref( $context{allowed_ops} ) eq 'ARRAY'
        && @{ $context{allowed_ops} } );
    Selecto::Error->throw(
        'write_policy_missing',
        "the $label write contract declares no writes.fields",
        {
            relation  => $context{label} // $command->relation,
            operation => $operation
        },
    ) unless defined($fields_spec) || $operation eq 'delete';
    if ( ref( $writes->{operations} ) eq 'HASH' ) {
        my $op_spec = $writes->{operations}{$operation};
        Selecto::Error->throw( 'write_operation_not_enabled',
            "operation $operation is not enabled by the write contract",
        ) unless ref($op_spec) eq 'HASH' && $op_spec->{enabled};
    }
    Selecto::Write::Limits->refuse_other_cardinality( $writes, $operation );
    my $domain_fields = $context{fields};
    my $permission    = $operation eq 'insert'
      || $operation eq 'upsert' ? 'insertable' : 'updatable';

    # assignments() returns an owned copy. Reuse this validation's snapshot,
    # especially while checking many required fields, instead of copying the
    # whole command once for every field. No snapshot survives this call.
    my $assignments = $operation eq 'delete' ? {} : $command->assignments;
    if (   defined($fields_spec)
        && !$context{reference_only}
        && ( $operation eq 'insert' || $operation eq 'upsert' ) )
    {
        my @missing = sort grep {
            my $field = $_;
            my $spec  = $fields_spec->{$field};
            ref($spec) eq 'HASH'
              && $spec->{required}
              && !grep( { $_ eq $field } @{ $context{bound_fields} // [] } )
              && _required_write_value_missing( $assignments, $_ )
        } keys %$fields_spec;
        Selecto::Error->throw(
            'missing_required_write_fields',
            "$operation is missing required fields: " . join( ', ', @missing ),
            {
                operation      => $operation,
                fields         => \@missing,
                missing_fields => \@missing
            },
        ) if @missing;
    }
    if ( $domain_fields && $operation ne 'delete' ) {
        for my $field ( sort keys %{$assignments} ) {
            Selecto::Error->throw(
                'unknown_field',
                "write field is not declared by $label",
                { field => $field }
            ) unless exists $domain_fields->{$field};
            next unless defined($fields_spec);

            # The trusted tenant is assigned by scope, not granted to callers.
            next
              if ( $permission eq 'insertable'
                || ref( $writes->{host_bound_fields} ) eq 'HASH'
                && exists( $writes->{host_bound_fields}{$field} ) )
              && grep { $field eq $_ }
              Selecto::Write::Policy::_trusted_fields(
                $context{trusted_field} );
            my $spec = $fields_spec->{$field};
            Selecto::Error->throw(
                'write_field_not_writable',
                "field is not writable per the $label write contract",
                { field => $field },
              )
              unless ref($spec) eq 'HASH'
              && $spec->{$permission}
              && Selecto::Write::Limits->field_allowed( $writes,
                $context{columns}, $operation, $field );
        }
        for my $field ( _mutation_reference_fields($assignments) ) {
            Selecto::Error->throw(
                'unknown_field',
                "mutation expression field is not a stored field of $label",
                { field => $field },
              )
              unless exists( $domain_fields->{$field} )
              && !( $context{computed} && $context{computed}->($field) );
        }
    }
    _check_assigned_values( $command, $assignments, \%context )
      if $domain_fields && $operation ne 'delete';
    if ($domain_fields) {
        for my $field (
            _predicate_fields( $command->predicate, $command->scope_predicate )
          )
        {
            Selecto::Error->throw(
                'unknown_field',
                "write predicate field is not a stored field of $label",
                { field => $field },
              )
              unless exists( $domain_fields->{$field} )
              && !( $context{computed} && $context{computed}->($field) );
        }
    }
    _validate_values_foreign_keys( $assignments,
        $context{values_foreign_keys}, $label, )
      if $operation ne 'delete';
    if ( !$domain_fields ) {
        Selecto::Write::ConflictTarget->validate( $writes,
            $command->metadata->{conflict_target}, undef )
          if $operation eq 'upsert';
        return $self;
    }

    # Metadata is validated for every operation, deletes included.
    my $metadata = $command->metadata;
    for my $key (qw(conflict_target returning)) {
        my $value = $metadata->{$key};
        next unless exists( $metadata->{$key} ) && defined($value);
        Selecto::Error->throw( 'invalid_write',
            "$key must be an array of field names" )
          unless ref($value) eq 'ARRAY';
        for my $field (@$value) {
            Selecto::Error->throw( 'invalid_write',
                "$key entries must be field names" )
              if ref($field);
            Selecto::Error->throw(
                'unknown_field',
                "$key field is not a stored field of $label",
                { field => "$field" }
              )
              unless exists( $domain_fields->{"$field"} )
              && !( $context{computed} && $context{computed}->("$field") );
        }
    }
    if ( $operation eq 'upsert' ) {
        Selecto::Write::ConflictTarget->validate( $writes,
            $metadata->{conflict_target},
            $domain_fields );
        my $updates = $metadata->{upsert_update_fields};
        Selecto::Error->throw( 'invalid_write',
            'upsert requires declared update fields' )
          unless ref($updates) eq 'ARRAY'
          && ( @$updates || $context{empty_upsert_mask} );
        for my $field (@$updates) {
            Selecto::Error->throw( 'invalid_write',
                'upsert update fields must be field names' )
              if ref($field);
            Selecto::Error->throw(
                'unknown_field',
                "upsert update field is not declared by $label",
                { field => "$field" }
            ) unless exists $domain_fields->{"$field"};
            next unless defined($fields_spec);
            my $spec = $fields_spec->{"$field"};
            Selecto::Error->throw(
                'write_field_not_writable',
                "upsert cannot update this field per the $label write contract",
                { field => "$field" },
              )
              unless ref($spec) eq 'HASH'
              && $spec->{updatable}
              && Selecto::Write::Limits->field_allowed( $writes,
                $context{columns}, 'update', "$field" );
        }
    }
    return $self;
}

sub _validate_values_foreign_keys {
    my ( $assignments, $foreign_keys, $label ) = @_;
    return unless ref($foreign_keys) eq 'HASH';
    for my $field ( sort keys %$foreign_keys ) {
        next unless exists $assignments->{$field};
        my $value = $assignments->{$field};
        next unless defined $value;
        next if blessed($value) && $value->isa('Selecto::Write::Expression');
        my $spec = $foreign_keys->{$field};
        next unless ref($spec) eq 'HASH' && ref( $spec->{values} ) eq 'ARRAY';
        next
          if grep { defined($_) && !ref($_) && "$_" eq "$value" }
          @{ $spec->{values} };
        my $display_name = $spec->{display_name} // $spec->{association}
          // $field;
        Selecto::Error->throw(
            'write_foreign_key_violation',
            "field $field must reference an available $display_name value",
            {
                field          => $field,
                relation       => $label,
                association    => $spec->{association},
                value          => "$value",
                allowed_values => [ @{ $spec->{values} } ],
            },
        );
    }
}

# Every governed field a write predicate reads. Write predicates address the
# written relation only, so association paths never resolve.
sub _caller_predicate_fields {
    my ($command) = @_;
    return () unless blessed($command) && defined( $command->predicate );
    my %host_fp;
    if ( my $guard = $command->query_enforcement ) {
        if ( my $hp = $guard->host_predicate ) {
            $host_fp{ Selecto::QueryEnforcement::predicate_fingerprint_value($_) }
              = 1
              for Selecto::QueryEnforcement::_conjuncts($hp);
        }
    }
    my @caller_conjuncts = grep {
        !$_->{_domain_authored}
          && !(
            %host_fp
            && $host_fp{
                Selecto::QueryEnforcement::predicate_fingerprint_value($_)
            }
          )
    } Selecto::QueryEnforcement::_conjuncts( $command->predicate );
    return _predicate_fields(@caller_conjuncts);
}

sub _predicate_fields {
    my %fields;
    my @pending = grep { defined } @_;
    while (@pending) {
        my $node = shift @pending;
        if ( ref($node) eq 'ARRAY' ) {
            push @pending, @$node;
            next;
        }
        next unless blessed($node) && $node->isa('Selecto::Expression');
        if ( $node->kind eq 'field' ) {
            $fields{ $node->arguments->[0] } = 1;
            next;
        }
        push @pending, @{ $node->arguments };
    }
    my @fields = sort keys %fields;
    return @fields;
}

sub _required_write_value_missing {
    my ( $assignments, $field ) = @_;
    return 1 unless exists $assignments->{$field};
    my $value = $assignments->{$field};
    return 1 unless defined $value;
    return 1 if !ref($value) && "$value" =~ /\A\s*\z/;
    return 0;
}

sub _mutation_reference_fields {
    my ($assignments) = @_;
    my %fields;
    for my $value ( values %$assignments ) {
        next
          unless blessed($value) && $value->isa('Selecto::Write::Expression');
        $fields{$_} = 1 for @{ $value->referenced_fields };
    }
    my @fields = sort keys %fields;
    return @fields;
}

# Bound graph children must follow a declared writable relationship. An
# independent row can use only the actual root relation and root governance;
# absence of a binding never infers a grant from another table's shape.
sub _validate_graph_node {
    my ( $self, $node, $contexts, $root_scope, $tenants, $owned_sets,
        $relationship_work )
      = @_;
    my $command = $node->{command};
    Selecto::Error->throw( 'invalid_write_graph',
        'graph node requires a write command' )
      unless blessed($command) && $command->isa('Selecto::Write::Command');
    Selecto::OperationBudget->new(
        limits => $self->{limits},
        code   => 'invalid_write'
    )->check_tree(
        {
            assignments       => $command->{assignments},
            predicate         => $command->{predicate},
            scope_predicate   => $command->{scope_predicate},
            query_enforcement => $command->{query_enforcement}
        },
        label           => 'write',
        allowed_classes => [
            qw(Selecto::Expression Selecto::Write::Expression Selecto::QueryEnforcement)
        ]
    );
    my $bindings = $node->{bindings} // [];
    unless (@$bindings) {
        Selecto::Error->throw( 'write_relation_mismatch',
            'independent graph row must use the root domain relation' )
          unless $command->relation eq $self->{domain}->table;
        $command = $self->_govern_graph_root($node);
        my $writes = _checked_writes( $self->{domain}->_writes_view );
        return (
            {
                table         => $self->{domain}->table,
                primary_key   => $self->{domain}->primary_key,
                fields        => $self->{domain}->fields,
                fields_known  => 1,
                writes        => $writes,
                relationships => $writes->{relationships},
                tenant_scope  => $self->{domain}->_write_limit_scope,
                domain        => $self->{domain},
                operation     => $command->operation,
                tenant_held   => $self->_has_tenant_column
            },
            $command
        );
    }
    my $edge;
    my $edge_id;
    for my $binding (@$bindings) {
        Selecto::Error->throw( 'invalid_write_graph',
            'graph binding scope field must match its relationship field' )
          if defined( $binding->{scope_field} )
          && $binding->{scope_field} ne $binding->{field};
        my $parent = $contexts->{ $binding->{from} };
        Selecto::Error->throw( 'invalid_write_graph',
            "graph binding references unavailable node $binding->{from}" )
          unless $parent;

        # A node the core nested write compiled names its relationship, so
        # several declarations of one physical edge stay distinguishable.
        my $named = eval { $command->metadata->{nested_graph}{relationship} };
        my $found =
          $self->_match_relationship( $parent, $binding, $command->relation,
            $relationship_work,
            defined($named) && !ref($named) ? "$named" : undef );
        Selecto::Error->throw(
            'write_relation_mismatch',
'graph binding does not match a declared writable relationship of its parent',
            { relation => $command->relation, parent => $binding->{from} },
        ) unless $found;

        # Every binding on the node must resolve to the same declared
        # relationship; mixing edges lets binding order pick the contract.
        if ( defined($edge_id) ) {
            Selecto::Error->throw(
                'write_relation_mismatch',
                'graph node binds through conflicting relationships',
                { relation => $command->relation, parent => $binding->{from} },
            ) unless $found->{edge_id} eq $edge_id;
        }
        else {
            $edge    = $found;
            $edge_id = $found->{edge_id};
        }
    }

    # Without a nested domain no predicate, returning, or conflict field of
    # the child can be checked, so the engine refuses the edge.
    Selecto::Error->throw(
        'write_policy_missing',
        'nested writes must declare their relationship domain',
        { relation => $command->relation, graph_node => $node->{id} },
    ) unless $edge->{fields_known};
    my $node_mode =
      eval { $command->metadata->{nested_graph}{mutation_mode} } // '';
    if (
        (
            $edge->{relationship_policy}{requires_owned_set}
            || (   $edge->{relationship_policy}{owned_sync}
                && $node_mode eq 'full_set' )
        )
        && ( $contexts->{ $bindings->[0]{from} }{operation} // '' ) eq 'update'
      )
    {
        # A full-set omission request has an actual owned-set operation. An
        # informational command mode cannot replace that cleanup structure.
        my $binding = $bindings->[0];
        my $parent  = $contexts->{ $binding->{from} };
        my $matched = 0;
        for my $set ( @{ $owned_sets // [] } ) {
            $relationship_work->consume_count( 'max_expression_nodes', 1,
                label => 'owned relationship work' )
              if $relationship_work;
            next unless $set->{parent} eq $binding->{from};
            my $spec = $parent->{relationships}{ $set->{relationship} };
            next unless ref($spec) eq 'HASH';
            my $table = $spec->{table} // (
                ref( $spec->{domain} ) eq 'HASH'
                  && ref( $spec->{domain}{source} ) eq 'HASH'
                ? $spec->{domain}{source}{source_table}
                : undef
            );
            $matched = 1
              if defined($table)
              && $table eq $command->relation
              && ( $spec->{child_key} // $spec->{foreign_key} // '' ) eq
              $binding->{field}
              && ( $spec->{parent_key} // $parent->{primary_key} ) eq
              $binding->{key};
        }
        Selecto::Error->throw( 'invalid_write_graph',
            'declared full-set omission requires its actual owned-set operation'
        ) unless $matched;
    }
    my $scope         = $edge->{tenant_scope};
    my $nested_domain = _native_relationship_domain( $edge->{contract}, $contexts->{ $bindings->[0]{from} }{domain} );
    my $nested_engine = $self->_graph_engine($nested_domain);
    my $limits =
      $self->_node_limits( $node, $contexts->{ $bindings->[0]{from} },
        $edge, $nested_domain, $owned_sets );
    if ( $limits && @{ $limits->{comparisons} } ) {
        my %seen;
        $node->{comparisons} = [
            grep {
                !$seen{
                    join "\0",
                    map { $_ // '' } @{$_}{qw(field op from key open)}
                }++
            } @{ $node->{comparisons} // [] },
            map {
                { %$_, from => $bindings->[0]{from} }
            } @{ $limits->{comparisons} }
        ];
    }
    my @tenants = map {
        my $from = $_->{from};
        map {
            { %$_, from => $from }
        } $self->_parent_tenants( $contexts->{$from}{domain}, $nested_domain )
    } @$bindings;
    for my $comparison ( @{ $node->{comparisons} // [] } ) {
        for (
            [ $nested_domain, $comparison->{field} ],
            [ $contexts->{ $comparison->{from} }{domain}, $comparison->{key} ]
          )
        {
            my ( $domain, $field ) = @$_;
            Selecto::Error->throw(
                'unknown_field',
                "graph comparison requires a stored field: $field",
                { field => $field, graph_node => $node->{id} }
              )
              if !exists $domain->fields->{$field}
              || ref( $domain->_field_metadata_view($field)->{computed} ) eq
              'HASH';
        }
    }
    $nested_engine->_refuse_readonly_source( $command,
        graph_node => $node->{id} );
    $nested_engine->_validate_adapter_write_domain;
    $nested_domain->_check_write_scopes;
    require Selecto::Write::HostFields;
    my $host_fields = $nested_domain->_writes_view->{host_bound_fields} // {};
    Selecto::Error->throw( 'host_bound_field',
        'a graph binding cannot assign a host-bound field' )
      if grep { exists( $host_fields->{ $_->{field} } ) } @$bindings;
    my $prior_v3_defaults = $V3_DEFAULT_FILLS{$command};
    $command = _without_governed_metadata($command);
    my $added = $nested_engine->_added_scope($command);
    $command = Selecto::Write::HostFields->apply(
        $command,
        $nested_domain->_writes_view,
        $nested_engine->write_context
    );

    # The parent fills the fields that bind a row to it.
    $command = $nested_engine->_materialize_write_context( $command,
        map { $_->{field} } @$bindings );
    $command = $command->with_assignments(
        $nested_domain->normalize_write_assignments( $command->assignments ) );
    $command = $nested_engine->_filters_as_read($command);

    if ( !$scope && $root_scope ) {

        # A tenant-scoped graph cannot reach a node whose tenant it cannot see.
        Selecto::Error->throw(
            'missing_tenant_scope',
'nested writes under a tenant-scoped domain must declare their domain',
            { relation => $command->relation, graph_node => $node->{id} },
        ) unless $edge->{fields_known};
        Selecto::Error->throw(
            'missing_tenant_scope',
'nested domain stores the tenant field but declares no writes.scope.tenant',
            {
                relation   => $command->relation,
                graph_node => $node->{id},
                field      => $root_scope->{field}
            },
        ) if exists $edge->{fields}{ $root_scope->{field} };
    }
    my $required = $nested_engine->_required_as_read(
        $command->operation,
        $nested_engine->required_write_guard(
            $command->operation,
            graph_node       => $node->{id},
            _conflict_target => $command->metadata->{conflict_target}
        )
    );
    my ( $trusted, $filled );
    ( $command, $trusted ) =
      $nested_engine->_apply_write_tenant( $command, $required,
        graph_node => $node->{id} );

    # As for the root, and so does the confinement below.
    my $post_image_scope =
      $nested_engine->_post_image_scope( $command, $required, $added,
        map { $_->{field} } @$bindings );
    $command = $command->with_scope_predicate(
        Selecto::QueryEnforcement::combine(
            $command->scope_predicate, $required
        )
    ) if defined $required;
    my $before_confine = $command->scope_predicate;
    ( $command, $filled ) =
      $self->_confine_child_tenants( $command, $tenants, $nested_domain,
        graph_node => $node->{id} )
      unless $scope;
    $nested_engine->_require_write_tenant( $command, $required,
        graph_node => $node->{id} );
    my $tenant_held = $nested_engine->_child_tenant_held(
        $command,
        [ map { $contexts->{ $_->{from} } } @$bindings ],
        graph_node => $node->{id}
    );
    $nested_engine->_require_compiled_tenant(
        $command,
        $self->_graph_required_predicate,
        graph_node => $node->{id}
    );
    my %prior = map { ( Scalar::Util::refaddr($_) => 1 ) }
      Selecto::SQL::_top_conjuncts($before_confine);
    $post_image_scope = Selecto::QueryEnforcement::combine( $post_image_scope,
        grep { !$prior{ Scalar::Util::refaddr($_) } }
          Selecto::SQL::_top_conjuncts( $command->scope_predicate ) );
    _stored_limits( $limits, graph_node => $node->{id} )
      if $limits && $command->operation =~ /\A(?:update|delete)\z/;
    $trusted = [ @$trusted, @{ $filled // [] }, keys %$host_fields ];
    my %nested_fields = %{ $edge->{fields} // {} };
    my %returning_fields =
      map { ( $_ => $nested_domain->_field_metadata_view($_) ) }
      keys %nested_fields;

    # A bound field takes its value from a row that this graph wrote, so it is
    # guarded only where it refers to another table too.
    my $references = _contract_references( $edge->{contract}, $edge->{table} );
    $references->{shared_tables} = $self->{domain}->_shared_table_names;
    my %below = map {
        (
            $_->{field} => {
                relation => $contexts->{ $_->{from} }{table},
                key      => $_->{key}
            }
        )
    } @$bindings;
    my $tenanted = grep { $contexts->{ $_->{from} }{tenanted} } @$bindings;
    ( $command, my @defaults ) =
      _with_default_choices( $references, $command, \%below, $tenanted );
    push @$trusted, @defaults;
    if ( $self->{domain}->schema_version == 3 ) {
        my ($next_cmd, $v3_defaults) =
          _with_v3_column_defaults( $nested_domain, $edge->{writes}, $command );
        $command = $next_cmd;
        push @$trusted, @{ $v3_defaults // [] };
    }
    if ( $nested_domain->can('lacked_capability')
        && $command->operation ne 'delete' )
    {
        my %trusted_set =
          map { ( $_ => 1 ) } @$trusted, map { $_->{field} } @$bindings;
        for my $field (
            grep { !$trusted_set{$_} }
            sort keys %{ $command->assignments // {} }
          )
        {
            my $cap =
              $nested_domain->lacked_capability( $field, $command->operation );
            Selecto::Error->throw(
                'hidden_field',
                "write cannot access field $field without capability $cap",
                { field => $field, capability => $cap, graph_node => $node->{id} }
            ) if defined $cap;
        }
    }
    $command = Selecto::Write::Policy->apply(
        $command, $edge->{writes},
        \%returning_fields,
        trusted_field => $trusted,
        bound_fields  => [ map { $_->{field} } @$bindings ],
        capabilities  => $self->{capabilities}
    );
    $self->_validate_command_against_contract(
        $command,
        (
            $edge->{fields_known}
            ? ( fields => \%nested_fields )
            : ( fields => undef )
        ),
        types         => _field_types($nested_domain),
        input_fields  => _input_fields( $nested_domain, $command->operation ),
        columns       => ( $edge->{contract}{source} // {} )->{columns},
        writes        => $edge->{writes},
        bound_fields  => [ map { $_->{field} } @$bindings ],
        allowed_ops   => $edge->{allowed_ops},
        label         => $command->relation,
        trusted_field => $trusted,
    );

    # The way from this row up to one that has a tenant column.
    my $parent  = $contexts->{ $bindings->[0]{from} };
    my $lineage = {
        columns => $parent->{lineage}
        ? $parent->{lineage}{columns}
        : _root_tenant_fields(
            $parent->{domain}->tenant_field,
            $parent->{domain}->_write_limit_scope
        ),
        steps => [
            {
                relation  => $parent->{table},
                key       => $bindings->[0]{key},
                child_key => $bindings->[0]{field}
            },
            @{ ( $parent->{lineage} // {} )->{steps} // [] }
        ],
    };

    $command = $nested_engine->_keep_stored_tenant( $command,
        graph_node => $node->{id} );
    my $guards = _foreign_key_guards(
        $references,
        $command,
        $self->_reference_tenant_sets(
            $tenants, $self->_graph_required_predicate
        ),
        $nested_engine->_reference_limit(
            Selecto::QueryEnforcement::combine(
                $self->_graph_required_predicate,
                _command_limit($command)
            ),
            $self->{domain}
        ),
        graph_node    => $node->{id},
        graph         => $self->{domain},
        tenanted      => $tenanted,
        below         => \%below,
        lineage       => $lineage,
        engine_scopes => $self->{scope},
        (
            $command->operation =~ /\A(?:insert|upsert)\z/
            ? ( sources => \%below )
            : ()
        ),
    );
    $self->_require_parent_choices( $guards, graph_node => $node->{id} );
    $command = $command->with_foreign_key_guards($guards);
    require Selecto::RowRevision;
    $command =
      Selecto::RowRevision->govern( $command, $nested_domain->_writes_view,
        $edge->{primary_key}, $nested_domain->schema_version );
    $command = $command->with_metadata(
        {
            %{ $command->metadata },
            __selecto_primary_key => $edge->{primary_key},
            __selecto_unique_keys => $nested_domain->_writes_view->{unique_keys}
              // {},
            (
                defined($post_image_scope)
                ? ( __selecto_post_image_scope => $post_image_scope )
                : ()
            ),
            ( $limits  ? ( __selecto_association_limits => $limits )   : () ),
            ( @tenants ? ( __selecto_parent_tenants     => \@tenants ) : () ),
            $nested_engine->_tenant_fields_metadata(
                grep { exists $edge->{fields}{$_} } @{
                    _root_tenant_fields(
                        $self->{domain}->tenant_field,
                        $self->{domain}->_write_limit_scope
                    )
                }
            ),
            __selecto_self_references => _self_reference_fields($references),
            __selecto_insert_types    => $edge->{field_types},
            __selecto_limits          => $self->{limits},
            __selecto_write_limit => $self->{limits}->get('max_action_targets')
        }
    );
    return (
        {
            table         => $edge->{table},
            primary_key   => $edge->{primary_key},
            fields_known  => $edge->{fields_known},
            fields        => $edge->{fields},
            writes        => $edge->{writes},
            relationships => $edge->{relationships},
            tenant_scope  => $scope,
            domain        => $nested_domain,
            operation     => $command->operation,
            tenant_held   => $tenant_held,
            tenanted      => $tenanted || $references->{tenant_data},
            lineage       => @{ $references->{root_tenant_fields} }
            ? { columns => $references->{root_tenant_fields}, steps => [] }
            : $lineage,
            through => $edge->{names},
        },
        $command
    );
}

# Portable relationship domains do not require a display name. The native
# parser's name is descriptive only; take it from the actual declared source
# without modifying the authored domain or inventing a relation/grant.
sub _native_relationship_domain {
    my ($raw, $parent) = @_;
    # Child documents are governed by the already admitted parent grammar.
    # A v3 graph never accepts a legacy child on the strength of its header.
    my $publication = blessed($parent) && $parent->isa('Selecto::Domain::Publication');
    my $parse = sub {
        return $publication
          ? Selecto::Domain::Publication->parse($_[0], strict => 1)
          : Selecto::Domain->_parse_part($_[0]);
    };
    return $parse->($raw)
      if ref($raw) eq 'HASH' && exists( $raw->{name} );
    my $copy =
      Selecto::Domain::QueryContract->copy_declaration( { domain => $raw } )
      ->{domain};
    Selecto::Error->throw( 'invalid_domain',
        'relationship domain must declare its native source relation' )
      unless ref($copy) eq 'HASH'
      && ref( $copy->{source} ) eq 'HASH'
      && defined( $copy->{source}{source_table} )
      && !ref( $copy->{source}{source_table} );
    $copy->{name} =
      Selecto::Identifier::checked( $copy->{source}{source_table} );
    return $parse->($copy);
}

sub _match_relationship {
    my ( $self, $parent_context, $binding, $relation, $relationship_work,
        $named )
      = @_;
    my $relationships = $parent_context->{relationships};
    return undef   unless ref($relationships) eq 'HASH';
    $named = undef unless defined($named) && exists $relationships->{$named};
    my ( $chosen, @names );
    for my $name ( sort keys %$relationships ) {
        next if defined($named) && $name ne $named;
        my $spec = $relationships->{$name};
        next unless ref($spec) eq 'HASH';
        my $policy = _relationship_policy( $spec, $relationship_work );
        next unless $policy->{writable};
        my $table =
          defined( $spec->{table} ) ? "$spec->{table}"
          : ref( $spec->{domain} ) eq 'HASH'
          && ref( $spec->{domain}{source} ) eq 'HASH'
          ? "$spec->{domain}{source}{source_table}"
          : undef;
        next unless defined($table) && $table eq $relation;
        my $child_key =
            defined( $spec->{child_key} )   ? "$spec->{child_key}"
          : defined( $spec->{foreign_key} ) ? "$spec->{foreign_key}"
          :                                   undef;
        next unless defined($child_key) && "$binding->{field}" eq $child_key;
        my $parent_key =
          defined( $spec->{parent_key} )
          ? "$spec->{parent_key}"
          : $parent_context->{primary_key};
        next unless defined($parent_key) && "$binding->{key}" eq $parent_key;
        Selecto::Write::Limits->refuse_unreadable_bounds($spec);
        $self->_require_own_parent_key( $parent_context, $parent_key, $spec,
            relationship => $name );
        Selecto::Error->throw( 'write_operation_not_enabled',
'nested parent insert requires declared relationship create permission'
          )
          if $policy->{modern}
          && ( $parent_context->{operation} // '' ) eq 'insert'
          && !$policy->{semantic}{create};
        my $candidate = _relationship_context( $spec, $table,
            "$parent_context->{table}>$table/$child_key/$parent_key", $policy );
        Selecto::Error->throw(
            'unknown_field',
            'relationship parent_key is not declared by its parent domain',
            { relationship => $name, field => $parent_key },
          )
          if $parent_context->{fields_known}
          && !exists( $parent_context->{fields}{$parent_key} );
        Selecto::Error->throw(
            'invalid_domain',
            'relationship child_key is not declared by its nested domain',
            { relationship => $name, field => $child_key },
          )
          if $candidate->{fields_known}
          && !exists( $candidate->{fields}{$child_key} );

        # Duplicate declarations of one physical edge must not let naming
        # order pick the governing policy (a named node considers only its
        # own relationship).
        if ($chosen) {
            Selecto::Error->throw(
                'invalid_domain',
'conflicting duplicate relationship declarations for one physical edge',
                { relation => $relation, parent => $parent_context->{table} },
            ) unless _same_contract( $chosen, $candidate );
        }
        else {
            $chosen = $candidate;
        }
        push @names, $name;
    }
    $chosen->{names} = \@names if $chosen;
    return $chosen;
}

# What the association of a relationship asks of its children beside the key, by
# its where and its conditions, as {predicate, read, comparisons, fields}; undef
# where it asks nothing. The association has the name of the relationship and
# leads by the same key to the same table.
my %FROM_CHILD = (
    eq  => 'eq',
    ne  => 'ne',
    lt  => 'gt',
    lte => 'gte',
    gt  => 'lt',
    gte => 'lte'
);

sub _association_limits {
    my ( $self, $owner, $name, $child, $parent_key, $child_key, %details ) = @_;
    my $association = $owner->{associations}{$name} // return;
    return
         if defined( $association->through )
      || $association->table ne $child->table
      || !grep { !ref && defined && $_ eq $parent_key }
      _key_fields( $association->owner_key );
    return
      unless grep { !ref && defined && $_ eq $child_key }
      _key_fields( $association->related_key );
    my $where      = $association->where;
    my $v3_where   = $association->v3_where;
    my $conditions = $association->conditions // [];
    my @v3_child;

    if ( ref($v3_where) eq 'ARRAY' && @$v3_where ) {
        for my $raw (@$v3_where) {
            next if Selecto::Domain::V3::Compile::_ast_uses_this($raw);
            push @v3_child, $raw;
        }
    }
    return unless keys(%$where) || @v3_child || @$conditions;
    my ( %fields, @met, $unstated );
    for my $field ( sort keys %$where ) {
        my $value = $where->{$field};
        my $other = ref($value) eq 'ARRAY' ? $value->[1][1] : undef;
        $fields{$_} = 1 for $field, $other // ();
        $unstated //= $field if defined $other;
        push @met,
          defined($other)
          ? Selecto::Expression->ne( $field,
            Selecto::Expression->field($other) )
          : defined($value) ? Selecto::Expression->eq( $field, $value )
          :                   Selecto::Expression->is_null($field);
    }
    for my $raw (@v3_child) {
        my $expr = Selecto::Expression->from_filter_ast($raw);
        for my $f ( Selecto::Expression->field_references($expr) ) {
            $fields{$f} = 1;
        }
        if (   ref($raw) eq 'ARRAY'
            && @$raw == 3
            && ref( $raw->[2] ) eq 'ARRAY'
            && @{ $raw->[2] } == 2
            && !ref( $raw->[2][0] )
            && $raw->[2][0] eq 'field' )
        {
            $unstated //= $raw->[1];
        }
        push @met, $expr;
    }
    my @comparisons = map {
        $fields{ $_->{right} } = 1;
        {
            field => $_->{right},
            op    => $FROM_CHILD{ $_->{op} },
            key   => $_->{left},
            ( $_->{open} ? ( open => 1 ) : () )
        }
    } @$conditions;
    for my $field ( sort keys %fields ) {
        Selecto::Error->throw(
            'query_rule_not_evaluable',
"the association $name compares $field, which the domain of its children does not store",
            { relationship => $name, field => $field, %details }
          )
          if !exists $child->fields->{$field}
          || ref( $child->_field_metadata_view($field)->{computed} ) eq 'HASH';
    }
    my $read = Selecto::QueryEnforcement::combine(@met);
    return {
        name      => $name,
        read      => $read,
        predicate => defined($unstated)
        ? undef
        : Selecto::QueryEnforcement::filter_as_read(
            $child, $self->{adapter}, $read
        ),
        unstated    => $unstated,
        comparisons => \@comparisons,
        fields      => \%fields,
    };
}

# The tenant columns by which a child is held to its parent's row
# (Selecto::Write::ParentTenant). Where each has one only, the tenant of this engine
# holds both.
sub _parent_tenants {
    my ( $self, $parent, $child ) = @_;
    my $tenant = defined( $self->{scope}{tenant} );
    my @pairs =
      Selecto::Write::ParentTenant->pairs( $self->{domain}, $parent, $child,
        $tenant && !grep { !defined $_->tenant_field } $parent, $child );
    return
         if $tenant
      && @pairs == 1
      && @{ Selecto::Write::ParentTenant::_columns($parent) } == 1
      && @{ Selecto::Write::ParentTenant::_columns($child) } == 1;
    return @pairs;
}

# These limits as the condition of a write on stored rows, which cannot compare two
# fields of the row.
sub _stored_limits {
    my ( $limits, %details ) = @_;
    Selecto::Error->throw(
        'query_rule_not_evaluable',
"the association $limits->{name} compares $limits->{unstated} with another field of the same row,"
          . ' so its stored rows cannot be written through their parent',
        {
            relationship => $limits->{name},
            field        => $limits->{unstated},
            %details
        }
    ) if defined $limits->{unstated};
    return $limits->{predicate};
}

sub _key_fields { return ref( $_[0] ) eq 'ARRAY' ? @{ $_[0] } : ( $_[0] ); }

# The limits of the association that a bound graph node writes through. A node that
# does not name its relationship may use every one that fits its key.
sub _node_limits {
    my ( $self, $node, $parent, $edge, $child, $owned_sets ) = @_;
    my $binding = $node->{bindings}[0];
    my @names   = @{ $edge->{names} };
    if ( @names > 1 ) {
        my ($set) = grep {
            my $set = $_;
            $set->{parent} eq $binding->{from} && grep { $_ eq $node->{id} }
              @{ $set->{nodes} }
        } @{ $owned_sets // [] };
        @names = ( $set->{relationship} ) if $set;
    }
    my @limits;
    for my $name (@names) {
        my $limits =
          $self->_association_limits( $parent->{domain}, $name, $child,
            $binding->{key}, $binding->{field}, graph_node => $node->{id} );
        return unless $limits;
        push @limits, $limits;
    }
    Selecto::Error->throw(
        'write_relation_mismatch',
'graph node must name its relationship: several lead to its table with different conditions',
        {
            relation      => $node->{command}->relation,
            graph_node    => $node->{id},
            relationships => \@names
        }
    ) if @limits > 1;
    return $limits[0];
}

sub _same_contract {
    my ( $a, $b ) = @_;
    return $_JSON_CANONICAL->encode(
        { map { ( $_ => $a->{$_} ) } grep { $_ ne 'edge_id' } sort keys %$a } )
      eq $_JSON_CANONICAL->encode(
        { map { ( $_ => $b->{$_} ) } grep { $_ ne 'edge_id' } sort keys %$b } );
}

sub _relationship_context {
    my ( $spec, $table, $edge_id, $policy ) = @_;
    $spec //= {};
    if ( exists( $spec->{allowed_ops} ) && defined( $spec->{allowed_ops} ) ) {
        Selecto::Error->throw( 'invalid_domain',
            'relationship allowed_ops must be an array of operation names' )
          unless ref( $spec->{allowed_ops} ) eq 'ARRAY'
          && !grep {
                !defined($_)
              || ref($_)
              || "$_" !~ /\A(?:insert|update|upsert|delete)\z/
          } @{ $spec->{allowed_ops} };
    }
    my $nested = ref( $spec->{domain} ) eq 'HASH' ? $spec->{domain} : {};
    Selecto::Error->throw( 'write_relation_mismatch',
        'relationship domain must own its actual native relation' )
      if ref( $nested->{source} ) eq 'HASH'
      && defined( $nested->{source}{source_table} )
      && $nested->{source}{source_table} ne $table;
    $policy //= _relationship_policy($spec);
    my $nested_writes = _checked_writes( $nested->{writes} );
    my $fields_known  = ref( $nested->{source} ) eq 'HASH'
      && ref( $nested->{source}{fields} ) eq 'ARRAY';
    my $tenant_scope = Selecto::Write::Limits->tenant_scope(
        $nested->{writes},
        (
            $fields_known
            ? ( fields =>
                  { map { ( "$_" => 1 ) } @{ $nested->{source}{fields} } } )
            : ()
        ),
        tenant_field => ref( $nested->{source} ) eq 'HASH'
        ? $nested->{source}{tenant_field}
        : undef,
    );
    return {
        ( $edge_id ? ( edge_id => $edge_id ) : () ),
        ( $table   ? ( table   => $table )   : () ),
        contract => $nested,
        (
            $fields_known
            ? (
                fields => {
                    map { ( "$_" => 1 ) }
                    map { "$_" } @{ $nested->{source}{fields} }
                },
                field_types => {
                    map  { ( $_ => $nested->{source}{columns}{$_}{type} ) }
                    grep { ref( $nested->{source}{columns}{$_} ) eq 'HASH' }
                      @{ $nested->{source}{fields} }
                },
                primary_key => $nested->{source}{primary_key} // 'id',
              )
            : ()
        ),
        fields_known        => $fields_known,
        writes              => $nested_writes,
        relationships       => $nested_writes->{relationships},
        allowed_ops         => $policy->{allowed_ops},
        relationship_policy => $policy,
        ( $tenant_scope ? ( tenant_scope => $tenant_scope ) : () ),
    };
}

sub _relationship_flag {
    my ($value) = @_;
    return 0 unless defined $value;
    return $$value ? 1 : 0 if JSON::PP::is_bool($value);
    Selecto::Error->throw( 'invalid_domain',
        'relationship write grants must be explicit Booleans' )
      if defined( reftype($value) )
      || !( B::svref_2object( \$value )->FLAGS & B::SVf_IOK() )
      || ( $value != 0 && $value != 1 );
    return $value == 1 ? 1 : 0;
}

# This is a bridge from authored host declarations to physical operations,
# not a grant carried by the compiled graph's informational metadata.
sub _relationship_policy {
    my ( $spec, $work ) = @_;
    Selecto::Error->throw( 'invalid_domain', 'relationship must be an object' )
      unless ref($spec) eq 'HASH';
    ( $work // Selecto::OperationBudget->new( code => 'invalid_domain' ) )
      ->check_tree(
        {
            map { exists( $spec->{$_} ) ? ( $_ => $spec->{$_} ) : () }
              qw(allowed_ops writable enabled ownership cardinality strategy delete_missing write host_persisted)
        },
        label => 'relationship policy work'
      );
    my $legacy = $spec->{allowed_ops} // [];
    Selecto::Error->throw( 'invalid_domain',
        'relationship allowed_ops must name native operations' )
      unless ref($legacy) eq 'ARRAY' && !grep {
        !defined($_) || ref($_) || $_ !~ /\A(?:insert|update|delete|upsert)\z/
      } @$legacy;
    if ( _relationship_flag( $spec->{host_persisted} ) ) {
        return {
            modern      => 0,
            writable    => 0,
            allowed_ops => [],
            owned_sync  => 0,
        };
    }
    my %legacy = map { $_ => 1 } @$legacy;
    my $write  = $spec->{write};
    Selecto::Error->throw( 'invalid_domain',
        'relationship ownership and cardinality must be scalar names' )
      if defined( reftype( $spec->{ownership} ) )
      || defined( reftype( $spec->{cardinality} ) );
    my $ownership = $spec->{ownership} // '';
    $ownership = {
        owned            => 'composition',
        shared_reference => 'shared_association',
        join_only        => 'join_association'
    }->{$ownership} // $ownership;
    unless ( defined $write ) {

        # Only rows that belong to the parent are written, and link rows added
        # and removed. A relationship may still leave its ownership unsaid.
        delete @legacy{qw(update upsert)} if $ownership eq 'join_association';
        %legacy = ()
          unless $ownership =~ /\A(?:|composition|join_association)\z/;
        return {
            modern   => 0,
            writable => Selecto::Write::Limits->writes_rows(
                $spec, \&_relationship_flag
            ),
            allowed_ops => [ sort keys %legacy ],
            owned_sync  => (
                     $ownership eq 'composition'
                  && !defined( reftype( $spec->{strategy} ) )
                  && ( $spec->{strategy} // '' ) eq 'sync'
                  && _relationship_flag( $spec->{delete_missing} )
                  && $legacy{delete}
            ) ? 1 : 0
        };
    }
    Selecto::Error->throw( 'invalid_domain',
        'relationship write policy must be an object' )
      unless ref($write) eq 'HASH';
    my $modes = $write->{modes} // [];
    Selecto::Error->throw( 'invalid_domain',
        'relationship mutation modes must be a declared list' )
      unless ref($modes) eq 'ARRAY' && !grep {
            !defined($_)
          || ref($_)
          || $_ !~ /\A(?:append_only|delta|full_set|replace_one|link_delta)\z/
      } @$modes;
    my %modes = map { $_ => 1 } @$modes;
    Selecto::Error->throw( 'invalid_domain',
        'native relationship needs declared writable ownership and cardinality'
      )
      unless $ownership =~
      /\A(?:composition|shared_association|join_association)\z/
      && ( $spec->{cardinality} // '' ) =~ /\A(?:one|many)\z/;
    my $granted =
      Selecto::Write::Limits->row_operations( $spec, \&_relationship_flag );
    my %semantic = map { $_ => $granted->{$_} // 0 }
      qw(create update delete reorder link unlink);
    my $shared = $ownership ne 'composition';
    Selecto::Error->throw( 'invalid_domain',
        'relationship ownership cannot grant this mutation mode' )
      if $shared ? grep { $_ ne 'link_delta' } keys %modes : $modes{link_delta};
    Selecto::Error->throw( 'invalid_domain',
        'shared association policy cannot mutate target rows' )
      if $shared && grep { $semantic{$_} } qw(create update delete reorder);
    Selecto::Error->throw( 'invalid_domain',
        'composition policy cannot grant link mutations' )
      if !$shared && ( $semantic{link} || $semantic{unlink} );
    Selecto::Error->throw( 'invalid_domain',
        'relationship cardinality is incompatible with its mutation mode' )
      if ( $spec->{cardinality} eq 'one'
        && ( $modes{append_only} || $modes{full_set} ) )
      || ( $spec->{cardinality} eq 'many' && $modes{replace_one} );
    my %physical;

    if ( $ownership eq 'join_association' ) {
        $physical{insert} = 1 if $semantic{link};
        $physical{delete} = 1 if $semantic{unlink};
    }
    elsif ( !$shared ) {
        $physical{insert} = 1 if $semantic{create};
        $physical{update} = 1
          if $semantic{update}
          && (!%modes
            || $modes{delta}
            || $modes{full_set}
            || $modes{replace_one} );
        $physical{delete} = 1
          if $semantic{delete}
          && ( !%modes || $modes{delta} || $modes{replace_one} );
        $physical{upsert} = 1 if $granted->{upsert};
    }
    my $delete_missing = ( $write->{omission} // '' ) eq 'delete_missing'
      || _relationship_flag( $spec->{delete_missing} );
    my $full =
      $modes{full_set} || !%modes && ( $spec->{strategy} // '' ) eq 'sync';
    my $owned_sync = !$shared && $full && $delete_missing && $semantic{delete};
    return {
        modern   => 1,
        writable => Selecto::Write::Limits->writes_rows(
            $spec, \&_relationship_flag, $modes
        ),
        allowed_ops        => [ sort keys %physical ],
        semantic           => \%semantic,
        ownership          => $ownership,
        modes              => [ sort keys %modes ],
        owned_sync         => $owned_sync ? 1 : 0,
        requires_owned_set =>
          ( $owned_sync && keys(%modes) == 1 && $modes{full_set} ) ? 1 : 0
    };
}

# Loaded here and not by the operation that needs them first: an exception of
# the host, as from its signal handler, that lands in a load leaves the module
# unusable for the rest of the process. At the end of the file, since some of
# them use this package.
require Selecto::Analytics::UnitRegistry;
require Selecto::CollectionValues;
require Selecto::CompileCache;
require Selecto::DBContext;
require Selecto::Action::V3;
require Selecto::Domain::CapabilityPolicy;
require Selecto::Domain::Check;
require Selecto::Domain::Identity;
require Selecto::Domain::Projection;
require Selecto::Domain::Publication;
require Selecto::Domain::Publication::Check;
require Selecto::Domain::Publication::Check::Paths;
require Selecto::Domain::Publication::ChoiceSources;
require Selecto::Domain::Publication::Overlay;
require Selecto::Domain::Publication::Schema;
require Selecto::Domain::Publication::SchemaV2;
require Selecto::Domain::Publication::SourceRelationships;
require Selecto::Domain::QueryMembers;
require Selecto::Domain::Schema;
require Selecto::Domain::Synthetic;
require Selecto::Domain::V3::Derived;
require Selecto::Domain::V3::QueryGuard;
require Selecto::Lookup;
require Selecto::FieldRules;
require Selecto::NestedRows;
require Selecto::QueryBudget;
require Selecto::QueryLibrary::Contract;
require Selecto::RatioMeasures;
require Selecto::Retarget;
require Selecto::RowRevision;
require Selecto::SQL::AssociationAggregate;
require Selecto::Telemetry::Engine;
require Selecto::Telemetry::Stream;
require Selecto::Write::Builder;
require Selecto::Write::Editable;
require Selecto::Write::HostFields;
require Selecto::Write::LockedQuery;
require Selecto::Write::NestedGraph;
require Selecto::Write::PlannedOperation;
require Selecto::Write::Session;

1;

__END__

=head1 NAME

Selecto::Engine - run governed queries, writes and actions for one domain

=head1 SYNOPSIS

  my $engine = Selecto::Engine->new(
      domain  => $domain,
      adapter => Selecto->adapter(postgresql => (dbh => $dbh)),
      scope   => {tenant => $session->tenant_id},   # trusted, from your auth layer
  );

  # Reads
  my $result = $engine->all($engine->query->select('id', 'name')->order_by('id'));
  my $stream = $engine->stream($query, fetch_size => 500);
  my $sql    = $engine->compile($query);            # Selecto::Statement

  # Writes
  my $command = $engine->write_command(
      operation   => 'update',
      assignments => {status => 'closed'},
      filter      => ['eq', 'id', 42],
  );
  my $preview = $engine->preview_write($command);   # {sql => ..., params => [...]}
  my $written = $engine->execute_write($command);   # Selecto::Write::Result

  # Actions
  my $plan = $engine->plan_action({action => 'archive', target => 42});
  my $done = $engine->execute_action($plan, resolver => $policy, context => $ctx);

=head1 DESCRIPTION

An engine binds one L<Selecto::Domain> to one L<Selecto::Adapter> and is the
object applications use. It compiles queries against the domain, applies
the domain's required predicate and the engine's trusted tenant to every
read, guards every write with the same required predicate (see
L</REQUIRED PREDICATES>), and validates every write against the domain's
C<writes> contract before handing it to the adapter with a single-use
L<Selecto::Write::Authorization>.

Engines are cheap. Build one per request with the tenant taken from your
authenticated session, and never accept the tenant, the domain or the adapter
from a client.

=head1 CONSTRUCTORS

=head2 new

  my $engine = Selecto::Engine->new(
      domain       => $domain,          # required, a Selecto::Domain
      adapter      => $adapter,         # required, a Selecto::Adapter
      scope        => {tenant => 42},   # optional trusted scope
      write_context => {tenant_id => 42, account_id => 7}, # optional trusted host values
      write_policy => 'strict',         # optional; strict is the only write policy
      mode         => 'strict',         # optional read policy; default permissive
      domain_ref   => $ref,             # optional Selecto::Domain::Ref
  );

C<scope> accepts only a C<tenant> key. When the domain has a C<tenant_field>,
reads are restricted to that tenant, inserts receive it, and updates and
deletes are confined to it (see L</TENANT SCOPE>). An engine with a tenant writes
no root that declares no C<tenant_field>
(C<missing_tenant_scope>), unless the domain says with C<writes.scope.shared> that
all tenants share the table (L<Selecto::Domain/write_shared>). A graph child
without such a column is written where its own domain says so too, or where a
parent is limited to the tenant.

C<write_context> supplies bounded plain trusted values independently of write
commands. Its tenant must agree with C<scope>; context-owned foreign keys are
materialized and checked before normalization and field policy validation.
The engine's private identity seals the entire context. C<write_context()>
returns an independent snapshot; C<with_write_context($values)> creates a
copy that can add equal or new obligations but cannot replace an identity.
Trusted required filters become native write guards. A compiler's context or
command metadata cannot supply this execution authority.

C<write_policy> is always C<strict>: a domain must declare
C<writes.operations> (with the operation enabled) and, for everything except
deletes, C<writes.fields> before anything is written; otherwise writes fail
with C<write_policy_missing>. A graph edge must declare its relationship
domain and grants its operations through C<allowed_ops> or explicit modern
C<write> grants and mutation modes. Composition and membership operations are
checked against their actual ownership, child relation and native operation;
informational graph metadata grants nothing. The rows of a C<join_association>
are links, which may only be added and removed. A C<shared_association> permits
no write at all, and neither does a relationship with a false C<enabled>, also
with C<writable> or C<modes>. The argument may be
omitted or given as C<strict>; any other value, including the removed
C<permissive> policy, throws C<invalid_write_policy>. There is no mode that
writes a domain without a declared write policy.

Ordinary C<execute_batch($batch)> keeps this engine's single-domain boundary.
A trusted host may use C<execute_batch($batch, engines =E<gt> \@engines)> for
multiple configured domains. Each member requires its own real engine, the
identical adapter and equal canonical write context. Every member is governed
before capability discovery or mutation, then the complete native batch is
authorized once. Protected stored deltas still require a whole-plan candidate
provider and fail closed when one is unavailable.

C<mode> is C<permissive> by default. C<strict> admits declared associations and
named query members, and refuses ad-hoc row sources before dispatch. It does
not change write grants. Query copies retain private configured-domain, mode
and tenant provenance; set operands with different modes or scopes refuse.
C<validate_query($query)> checks that public composition boundary without
executing SQL. The private binding helper is internal lifecycle machinery.

C<member_builders> is an explicit trusted-host registry keyed by
C<ctes:member_id> or C<subqueries:member_id>. Each CODE callback receives the
configured engine and must return a query made by a compatible configured
engine. This registry is outside portable metadata. Inert
C<{kind =E<gt> 'declared_callback'}> declarations never execute themselves.
Scope mismatches, changed configured domains and unconfigured scoped children
are refused. A read that a builder runs itself is separate from the one being
built and has its own zone, today and C<as_of>. Hosts remain responsible for
effects inside callbacks they supply.

Throws C<invalid_domain>, C<invalid_adapter>, C<invalid_tenant_scope> or
C<invalid_write_policy>.

=head2 from_registry

  my $engine = Selecto::Engine->from_registry(
      domain   => 'orders',       # an id, or a Selecto::Domain::Ref
      registry => $registry,      # optional when domain is a Ref
      context  => \%context,      # passed to registry providers
      adapter  => $adapter,
      scope    => {tenant => 42},
  );

Resolves the domain through a L<Selecto::Domain::Registry> and records the
provenance reference as C<domain_ref>. See also
L<Selecto/engine_registered>.

=head1 READING

=head2 query

Returns a new empty L<Selecto::Query>, bound to this engine's domain.

It runs on engines of that domain only: this one, one derived from it, or one
on another connection. Domains are compared by definition, so the same document
parsed twice is one domain; another table, field, type, tenant field or policy
makes it another one. Any other engine throws C<mixed_query_domains>, or
C<mixed_tenant_scopes> where the limits differ, before any SQL is made. A query
from C<< Selecto::Query->new >> has no domain and reads the one of the engine
that runs it. To read two domains in one query, name the second with its query:
see L<Selecto::Query/SET OPERATIONS>.

=head2 all

  my $result = $engine->all($query);
  # {columns => ['id', 'name'], rows => [[1, 'Anvil'], ...]}

  my $result = $engine->all($query, canonical_values => 1);

Compiles and executes the query and returns every row. With the PostgreSQL
adapter, values are the driver's own (DBD::Pg) unless canonical values are
asked for, per call with C<< canonical_values => 1 >> or for the whole
adapter with its C<canonical_values> attribute; canonical values are
integers as numbers, booleans as C<1> or C<0>, exact decimals and floats
without trailing zeros, and timestamps in ISO form (see
L<Selecto::PostgreSQL/RESULT VALUES>). C<< canonical_values => 0 >> asks for
the driver's values even when the adapter's default is canonical. The other
adapters always normalize, as before, and ignore the option.

With C<< export_scalars => 1 >> (C<< $engine->all($query, export_scalars => 1) >>)
the rows hold canonical export scalars instead: exact decimals keep the
column's scale as the database writes them (C<533.10>, C<7152.00>,
C<0.0000>), booleans are L<JSON::PP> booleans, and JSON columns are decoded
JSON values. Integers, text, dates (C<YYYY-MM-DD>) and timestamps
(C<YYYY-MM-DDTHH:MM:SS>) are canonical values, as with
C<< canonical_values => 1 >>. Exports (L<Selecto::API::ResultFormatter>) use
these values. Only adapters that support C<export_scalars> accept it (the
PostgreSQL adapter does); others throw C<unsupported_feature>.

A related collection column (L<Selecto::Expression/RELATED COLLECTIONS>)
holds an array reference of hash references, one per child, with values
typed as top-level columns of the same declared type (integers as numbers,
decimals as exact strings, booleans as C<1> or C<0>, or JSON booleans for
export scalars); nested collections are decoded too and a parent without
children has C<[]> (see L<Selecto::CollectionValues>). Before 0.6.0 the cell
was the database's JSON text; C<< collection_json => 1 >> still returns that
text, for a host that measures or forwards it before decoding.

C<all> applies the domain's required predicate and the engine's tenant, but
an explicit C<tenant_required> domain or attached read context also requires
valid read scope. A read of a domain with a tenant column is
refused with C<missing_tenant_scope> unless the host names the tenant: in
C<scope>, with C<with_tenant> or C<require_tenant_filter>, or with a condition
C<eq> or C<in> on that column in C<with_required_predicate>. The same holds for
each further scope in the C<rows> of the domain. The C<required_filters> of the
document do not count: its author knows no caller. A domain with
C<< "tenants": "all" >> omits only the tenant. The host must still supply
each further scope, such as C<site>. Public surfaces also call
L</assert_tenant_boundary>.

=head2 with_tenant, write, action

  my $bound = $engine->with_tenant(7);
  my $result = $bound->write->insert->assignments(name => 'Test')->execute;
  my $action = $bound->action('archive')->target(42)->inputs(reason => 'Closed');

The scalar tenant call returns a trusted engine copy. The domain must declare
C<source.tenant_field>; no field name or matching required predicate is needed.
A domain without one, such as one on a table that all tenants share, refuses with
C<tenant_not_declared>.
Reads, writes, actions and transaction callback engines inherit the binding.
Missing insert tenant assignments are supplied before validation. Conflicting
identities or required predicates refuse; the original engine is unchanged.
C<write()> returns a fresh L<Selecto::Write::Builder>; C<action($name)> selects
its named action mode. Existing explicit constructors remain supported.

Migration: scalar C<with_tenant> now binds trusted read/write context. Use
C<with_read_context> for the old scalar read-only attachment. Structured
C<with_tenant({...})> remains a compatibility alias for read-only context and
never grants write authority. An attached read context cannot be promoted by
calling scalar C<with_tenant>.

=head2 admit_domain

  Selecto::Engine->admit_domain(domain => $domain, adapter => $adapter);

Runs constructor admission, query-library validation, write-field validator
admission and the adapter's static write-domain check. Returns the configured
engine. It performs no SQL, query compilation or storage introspection; it
cannot prove that tables exist or that runtime operations will succeed.

=head2 with_read_context, apply_tenant_scope, validate_tenant_scope

  my $attached = $engine->with_read_context({tenant_id => 'tenant-a'});
  my $scoped = $attached->apply_tenant_scope;
  my $report = $scoped->validate_tenant_scope; # {valid => JSON boolean, ...}

Attaches bounded plain read context without silently applying row scope.
Explicit application adds required field/value obligations; ordinary query
filters cannot satisfy them. Context supports C<tenant_id> (alias C<id>),
C<tenant_field> (default: the domain's C<tenant_field>, else C<tenant_id>), C<prefix>, boolean C<required>
(alias C<require_tenant>) and scalar-pair C<required_filters>. Callback/tied/
cyclic inputs are refused before copying. An attached identity cannot be
replaced. Domain C<tenant_required> (alias C<require_tenant>) fails closed;
a context's false flag cannot weaken a required configured domain.

Row scope requires a matching single trusted required value. Missing,
contradictory and ambiguous scope produce typed errors before compilation or
execution. C<require_tenant_filter($field, $value)> adds an obligation through
an approved copy. C<required_filters> and C<tenant_context> return isolated
plain metadata copies.

Neither names the tenant column of a domain that declares no C<tenant_field>.
On such a domain, a read limited this way refuses every tenant-scoped relation
it joins or nests with C<missing_tenant_scope>: declare the C<tenant_field>,
or construct the engine with C<< scope => {tenant => ...} >>.

A prefix names a separately quoted schema identifier. Prefix/compound reads
support declared associations, native CTEs/subqueries and set operations.
Every physical relation uses the separately quoted attached prefix; local
VALUES/CTE names remain local. Retargeted prefix queries still fail closed. Execution options cannot substitute the attached prefix.
C<merge_execution_options(prefix =E<gt> ...)> checks that identity; C<all>,
C<stream> and bounded execution enforce the same check. The attached read
context does not authorize writes; all engine write dispatch refuses it.
Existing C<with_scope> and declared C<writes.scope.tenant> remain the separate
trusted write-authority lifecycle. This API does not execute declared UDFs or
portable callback markers. Explicit host member builders use the separate
constructor registry above.

=head2 stream

  my $stream = $engine->stream($query, fetch_size => 500);
  while (my $row = $stream->next) { ... }
  $stream->close;

Returns a L<Selecto::Stream> that decodes one row at a time. Requires the
adapter's C<stream> capability. Server-side cursor behavior is up to the
DBI driver. Rows hold the same values as C<all>: pass
C<< canonical_values => 1 >> for canonical values from PostgreSQL. Related
collections are decoded as each row is handed out (C<< collection_json => 1 >>
keeps their JSON text).

=head2 assert_domain_identity

Throws C<domain_modified_after_configuration> (C<path> C<[]>) unless this engine
was made by C<new> or a checked transition: a raw copy of an engine is not one.
The domain and trusted scope are the host's own objects; changing them after
configuration is not detected. Raw adapter tooling has its own independent
contract.

C<with_scope>, C<without_action_prerequisites> and C<with_limits> are checked
host transitions. C<with_limits> intersects a trusted C<Selecto::Limits> with
current ceilings and preserves existing private domain evidence. There is no
public reseal operation. Configured identity does not implement unsupported
filter/function policy metadata or establish native catalog authority.

=head2 compile

Returns the L<Selecto::Statement> the adapter would execute for a query. Its
SQL is for inspection: do not send it to the database yourself, see
L<Selecto::Statement/DESCRIPTION>. Execute the statement through
C<< $engine->adapter->execute_query >>, or use L</all> or L</stream>.

C<< $engine->compile($query, driver_values => 1) >> keeps plain
C<utc_datetime> projections and group keys in their native driver type, with
their offset and fractional precision. Use this when a typed consumer owns
instant normalization. Explicit calendar formats still use the effective
timezone. Compile inside the read transaction after installing C<db_context>.

=head2 projection_sum

  my $total = $engine->projection_sum($query, 'total');
  my $total = $engine->projection_sum($query, 'total', canonical_values => 1);

Wraps the compiled query and returns the sum of one selected result column
over the rows it returns (zero when there are none), as the driver's value
or, with C<< canonical_values => 1 >>, as a canonical value. Requires the adapter's
C<projection_sum> capability (PostgreSQL); remove C<limit> and C<offset>
first to sum the whole result.

=head2 read_domain

The domain reads compile against: the engine's domain with the trusted
tenant added to its required predicate. Throws C<tenant_mismatch> if the
domain's own required predicate excludes the engine's tenant.

=head2 assert_tenant_boundary

  $engine->assert_tenant_boundary(access => 'read', host_predicate => $predicate);

Throws C<missing_tenant_scope> unless a domain with a C<tenant_field> has a
tenant boundary: a trusted engine tenant, or a positive C<eq>/C<in> conjunct
on the tenant field in the required predicate that the host gave the domain or
in C<host_predicate>. The C<required_filters> of the document do not count. With
C<< access => 'write' >> a trusted tenant counts when every write binds it
to the tenant field, and a required predicate, trusted
C<write_context> filter or C<host_predicate> excluding it is refused with
C<tenant_mismatch>.

Returns the engine to read with. If C<host_predicate> names the tenant, every read
of that engine has the condition. Where the domain has no such column and
the engine no trusted tenant, it is a copy for the reads of a public surface:
it reads what all tenants share, and throws C<missing_tenant_scope>, before any
SQL is sent, for a statement that reaches a relation with a C<tenant_field>, in
any clause and at any depth. The engine it was asked of reads on as before.

=head1 WRITING

=head2 write_command

  my $command = $engine->write_command(
      operation      => 'insert',          # insert, update, upsert, delete
      assignments    => {name => 'Anvil'},
      filter         => ['eq', 'id', 42],  # filter AST, or
      predicate      => $expression,       # a Selecto::Expression, not both
      expected_count => 1,                 # default 1; undef: any number, needs bulk
      metadata       => {returning => ['id']},
  );

Builds a L<Selecto::Write::Command> for the domain's table and validates it
immediately, so forms and APIs get early errors. Applicable C<input>-stage
Data Rules and normalizers run through the same path as L</execute_write>
(refusing with C<data_rule_failed>, C<required_data_rule_pending>, or
C<evaluation_limit> as appropriate). Any applicable stored-stage rules
(C<candidate>, C<transaction>, C<evidence>) cannot run before persistence and
remain pending on the returned command (inspectable via
C<< $command->pending_rule_stages >> and C<< $command->has_pending_rules >>).
Validation is advice: execution validates again.

=head2 evaluate_host_candidate

  my $result = $engine->evaluate_host_candidate(
      command        => $command,       # from write_command for this domain
      candidate      => {
          %stored_row,
          %{$command->assignments},
          items => \@complete_prospective_children,
      },
      in_transaction => 1,              # optional; required for transaction-stage rules
  );

Evaluates stored-stage Data Rules (C<candidate>, C<transaction>, and
C<evidence>) for a host that persists the write inside its own transaction.
C<command> must be an unmodified command produced by C<write_command> (on
L<Selecto::Engine> or L<Selecto::API::EngineHandler>) for this domain; forged,
mutated, or cross-domain commands are refused with C<invalid_write>.

The host asserts that C<candidate> holds the complete prospective row and any
complete child collections after applying its delta; Selecto evaluates that
candidate with the same normalizers, conditions, stages, and messages as native
execution, and returns a C<selecto.rule_evaluation_result.v1> hashref whose
C<values> carry any normalized fields. Required rule failures throw
C<data_rule_failed>. C<transaction>-stage rules require C<< in_transaction => 1 >>
and otherwise stay pending; C<evidence>-stage obligations always stay pending
(refusing with C<required_data_rule_pending> when required).

Later-stage normalization is followed by the same final candidate recheck as
native execution. Normalizer assignments are governed again to preserve field
and scope grants. The result does not evaluate child-domain rules; use a child
engine for each child command.

A passing evaluation never grants write access, does not authorize adapter
dispatch, and does not protect against concurrent writers. Command construction
retains the caller's command shape: hosts must retain C<governed_write>'s trusted
assignments and predicates when persisting, read the row under that scope, and
enforce cardinality and persistence obligations. The host owns its pre-image,
storage representation, transaction isolation, locking, and persistence;
C<in_transaction> is the host's assertion, not a connection check.

=head2 preview_write

Validates the command and returns C<< {sql => $sql, params => \@params} >>
without executing anything. The SQL is for inspection only: it is not safe to
run. Its operators are unqualified and none of the write guards, session
checks or post-image checks of L</execute_write> apply to it.

Every governed upsert requires a nonempty, duplicate-free C<conflict_target>
that exactly matches one ordered entry in
C<writes.operations.upsert.conflict_targets>. Omitting the allowlist refuses
upserts. The check is shared by direct writes, actions, batches and nested
graph domains. MySQL and MariaDB refuse target-specific upserts with
C<unsupported_upsert_conflict_target> because their native syntax cannot
guarantee this identity when another unique key collides.

=head2 execute_write

Validates and executes a command in a transaction, returning a
L<Selecto::Write::Result>. The affected-row count must equal
C<expected_count> or the transaction rolls back with C<cardinality_mismatch>.

An update under a bound scope (the engine tenant, C<writes.scope>, a host
scope predicate, or a required filter that pins the declared tenant field)
keeps the rows it updates inside that scope: they are locked by an enforced
unique key, which the update may not assign, and re-read after the
statement, when every non-deferred row trigger has run. An update that moved
a row out of scope rolls back with C<query_rule_violation>. A plain required
predicate and query enforcement bound the rows an update finds, not the rows
it leaves. An upsert keeps a scope only as equalities on its conflict-target
columns; otherwise it is refused with C<unsupported_scope_predicate>.

Refused before any DML:

=over 4

=item * every write into a domain whose source is read-only
(L<Selecto::Domain/source_readonly>): C<write_operation_not_enabled>, message
C<Domain source is read-only.> (no table name), with C<details.readonly>
true, C<relation> and C<operation>. The same refusal
covers C<preview_write>, C<execute_batch>, the root and each child node of
C<execute_graph> (with C<details.graph_node>), owned-set cleanup deletes and
actions. Only the adapter's C<*_unsafe> methods, which skip governance
altogether, do not check it;

=item * updates through views, or on PostgreSQL relations with rules,
non-partition inheritance children, or statement-level update triggers on
the relation or below it, and bound-scope deletes with statement-level
delete triggers or delete rules;

=item * on PostgreSQL, any bound-scope update while an enabled deferrable
constraint trigger exists anywhere in the database (checked again after the
statement), and any guarded write outside READ COMMITTED
(C<query_rule_not_evaluable>, reason C<isolation_level>);

=item * bound-scope updates on adapters that do not re-read the rows
(DuckDB, SQL Server), and MySQL/MariaDB inserts or upserts with C<RETURNING>
on tables with C<BEFORE INSERT> triggers (C<write_capability_missing>).

=back

B<Triggers that modify other rows are the schema owner's responsibility.>
Row-level triggers stay allowed (an C<updated_at> or audit trigger keeps
working), and Selecto verifies only the rows the write itself names: what a
row-level trigger does to I<other> rows (another tenant's, another table's)
is outside every scope guarantee above and is never checked. A schema owner
who installs such triggers on governed tables must make them respect the
tenant boundary themselves.

The same holds for a trigger's (or a domain view function's) other side
effects: settings, role changes, writes to unrelated tables, and DDL. They
are host-owned schema behaviour and the schema owner's responsibility. On
PostgreSQL, Selecto's statements run under the host's session; see
L<Selecto::PostgreSQL/WHAT THE HOST MUST PROVIDE>.

=head2 execute_batch

  my $results = $engine->execute_batch(Selecto::Write::Batch->new(@commands));

Validates every command, then runs them in one transaction.

=head2 execute_graph

  my $result = $engine->execute_graph($graph);   # Selecto::Write::Graph

Runs an ordered multi-table write graph in one transaction, checking each
child node against the writable relationship and nested domain its parent
declares. See L<Selecto::Write/WRITE GRAPHS>.

=head2 governed_write

The single path from a caller's command to what the adapter receives:
normalizes assignments, applies tenant scope and the required-predicate
guard (L</REQUIRED PREDICATES>), then validates against the contract.
Returns the governed command. Used by the methods above; call it directly
only to inspect the result.

=head2 required_write_guard

  my $predicate = $engine->required_write_guard($operation);

Returns the domain's required predicate, or C<undef> when it has none, after
refusing what it cannot guard: C<query_rule_unsupported_field> when the
predicate reads an association field (for every operation), and
C<query_enforcement_unsupported_operation> for C<upsert>, unless the predicate only
names the value of a second tenant column that is in the conflict target.
L</governed_write> calls it for every write; public surfaces call it for early feedback.

=head2 enforce_query

  my $eligible = $engine->query->where(Selecto::Expression->all(
      Selecto::Expression->eq('id', 42), Selecto::Expression->eq('status', 'active')));
  my $guarded = $engine->enforce_query($command, $eligible);
  $engine->execute_write($guarded);

Attaches the predicate of a read query to a write so the database applies
it again in the same statement. For inserts canonical typed values are checked
before dispatch, then the candidate is compared using verified actual column
storage inside the write transaction, before its INSERT. Preview compilation
does not establish that live storage check. Upserts and
predicates that reach into associations are rejected, and on a tenant-field
domain the command must be tenant-scoped (C<missing_tenant_scope>).

Only the filter is applied. C<limit>, C<offset> and the order are not: a query
for one page guards every row of its filter. A query in which something else
chooses the rows is refused with C<query_enforcement_unsupported_query>, whose
details name the C<part>: an inner or cross joined CTE, VALUES list, subquery,
lateral query, table function, rowset or query member, an association that is
selected or ordered by and not left joined, a set operation, grouping other
than by the primary key, or an aggregate. What the domain adds to each query,
such as C<required_selected>, counts too. Called again on the guarded command,
the write is held to both queries.

=head2 enforce_query_evidence

  my $guarded = $engine->enforce_query_evidence($command, $evidence);

Like L</enforce_query>, with evidence captured earlier by
C<< Selecto::QueryEnforcement->capture($domain, $query) >>.

=head1 ACTIONS

See L<Selecto::Action> for how actions are declared.

=head2 plan_action

  my $plan = $engine->plan_action({action => 'archive', target => 42, inputs => {...}});

Returns a L<Selecto::Action::Plan>. C<target> is a primary-key value for row
actions or C<< {ids => [...]} >> for bulk actions.

=head2 preview_action, execute_action

  my $preview = $engine->preview_action($plan, resolver => $policy, context => $ctx);
  # {phase => 'preview', action => 'archive', decision => {...}, statement => {sql, params}}

  my $done = $engine->execute_action($plan, resolver => $policy, context => $ctx);
  # {phase => 'execute', action => 'archive', decision => {...}, result => Selecto::Write::Result}

Both authorize the plan through the capability resolver (or a C<grant>, see
below), then build the write command from the plan: the plan's filters
(target, transition source state, declared preconditions) become the
predicate, its changes become assignments and its cardinality becomes
C<expected_count>. Only a timestamp authored in the selected template or
default, recorded in the plan's separate C<system_values> provenance, becomes
the current timestamp. Scalar caller inputs reject references; structured
JSON values remain bound literals even when they contain C<['system','now']>.
The command
then passes through the same governance and tenant scope as any other write.
Pass C<< returning => [...] >> to request values back.

The resolver is called as C<< $resolver->($request, $context, \%options) >>
and returns C<enabled>, C<disabled>, C<hidden> or a hash with a C<status>. A
missing resolver fails with C<missing_capability_resolver>; a denial fails
with C<action_capability_denied>. Insert and upsert actions create one row;
upserts resolve conflicts on a target declared under
C<writes.operations.upsert.conflict_targets>. Collection patches require a
host executor (C<unsupported_action_collection_patch>).

The engine accepts a trusted C<Selecto::Limits> object in its constructor's
C<limits> option and exposes it through C<limits>. Action planning, grant
issuance, preview and execution recheck its finite C<max_action_targets>
ceiling before invoking capability resolvers. The default is 1,000; an action's
C<selection.max_rows> can reduce it. The selected conflict target and system
instruction provenance are included in the grant digest, so changing either
invalidates an issued grant.

An action whose domain declares C<< confirmation => {required => 1} >> needs a
person as well, also with a C<grant>. The preview has a C<review>
(C<< {row => {...}, token => $token} >>, or C<rows> for a list), and the
execution takes C<< confirmed => {by => $user, token => $token} >> and answers
with C<confirmed_by>. C<< review => 1 >> asks for a review of any other action.
See F<docs/confirmation.md>.

=head2 grant_action

  my $grant = $engine->grant_action($plan, phase => 'execute',
      resolver => $policy, context => $ctx, expires_in => 300);
  # later:
  my $done = $engine->execute_action($plan, grant => $grant, context => $ctx);

Authorizes now and returns a single-use L<Selecto::Action::Grant> bound to
the phase, the plan's content, the domain fingerprint, the engine's tenant
and C<< $context->{actor} >>. It expires after C<expires_in> seconds (default
300, at most 3600). A mismatched use fails with
C<action_grant_mismatch> and revokes the grant; a used, expired, revoked or
forged grant fails with C<action_grant_invalid>.

=head2 action_command

Returns the L<Selecto::Write::Command> an action plan would execute, before
tenant scope, without authorizing it. C<execute_write> runs it as an ordinary
write: it asks neither for the capability nor for a confirmation.

=head1 QUERY LIBRARY

C<query_library>, C<apply_segment($query, $id, \%params)>,
C<apply_segments($query, \@ids, \%params)>,
C<apply_projection($query, $id_or_ids)>, C<apply_ordering($query, $id)> and
C<apply_view($query, $id, \%params)> apply the domain's named definitions to
a query. See L<Selecto::QueryLibrary>.

=head1 ACCESSORS

C<domain>, C<adapter>, C<domain_ref>, C<write_policy>, and C<scope> (a copy
of the trusted scope).

=head2 with_scope

  my $scoped = $engine->with_scope(tenant => 42);

Returns a copy bound to a trusted tenant. An engine that already has a
different tenant throws C<tenant_mismatch>.

=head2 without_action_prerequisites

  my $for_user = $engine->without_action_prerequisites(@hidden_action_ids);

Returns a copy whose domain omits the C<can_E<lt>actionE<gt>> prerequisite
columns of the named actions (see
L<Selecto::Domain/without_action_prerequisites>), or the engine itself when
none of them has one.

=head1 TENANT SCOPE

A domain that declares C<writes.scope.tenant> cannot be written without a
trusted tenant. For every command, batch member and graph node:

=over 4

=item *

updates and deletes add C<< tenant_field = tenant >> to their predicate;

=item *

inserts and upserts are assigned the tenant (the field needs no
C<insertable> grant);

=item *

restating the same tenant is allowed; naming another tenant, or comparing the
tenant field in any other way, fails with C<tenant_mismatch>;

=item *

upserts must use a conflict target that includes the tenant field
(C<tenant_scope_conflict_target>);

=item *

an engine without a tenant fails with C<missing_tenant_scope>, as does a
graph whose nested domain stores the tenant field without declaring its own
C<writes.scope.tenant>.

=back

A trusted engine tenant limits every write of a domain with a
C<source.tenant_field> whether or not it declares C<writes.scope.tenant>
: updates, deletes, upserts, batch members, graph roots,
owned-sync cleanup, actions and query-enforced writes add
C<< tenant_field = tenant >> to their scope; inserts and upserts carry the
tenant (filled when absent, C<tenant_mismatch> for another value); an
update may not re-tag a row; upserts must resolve conflicts on a target
including the tenant field (C<tenant_scope_conflict_target>). A required
predicate, trusted C<write_context> C<required_filters>, caller predicate or
query evidence whose top-level C<eq>/C<in> conjunct on the tenant field
excludes the engine tenant is refused with C<tenant_mismatch> before any
DML; one that admits it (C<IN (7, 8)>) is intersected with it. A graph child
binds the engine tenant only onto a column that pairs by name with the
root's. Every update of a root tenant column must keep a value the required
and host conjuncts on it admit.

For a version 3 domain with C<< rows => { tenant => 'org_id', site => 'site_no' } >>,
give the engine C<< scope => { tenant => 7, site => 10 } >>. Every write needs
both limits, including an update or delete by primary key. A caller filter
or a filter in the document cannot supply a missing limit.

On a two-column domain (C<source.tenant_field> C<tenant_id>,
C<writes.scope.tenant> C<site_id>) the engine tenant means C<tenant_id> on
writes as on reads: writes bind C<tenant_id> by the rules
above, and C<site_id> is never bound to the engine value. It is pinned only
by a positive top-level C<eq>/C<in> conjunct of the required predicate or a
trusted C<write_context> filter. The C<writes.scope.tenant> declaration still
requires a trusted tenant. A graph child never binds the engine value onto
a column the root pins, such as a child tenanted on C<site_id>.

Under an engine tenant, a write that sets the pinned C<site_id> (insert,
update, upsert, batch member, graph root or child, owned-sync row) is
refused with C<missing_tenant_scope> unless such a pin exists.
Host and required pins count alike and are intersected (with the root's
pin for a graph child); a set they leave empty is C<tenant_mismatch>. The
value must be a literal inside the pin (C<tenant_mismatch>). An insert
omitting C<site_id> is assigned the pin when exactly one site is pinned,
and refused otherwise. Updates and deletes of a graph child match only
rows inside a pin. An update or delete that names no site, also of a graph
root, is refused with C<missing_tenant_scope> unless a pin or the scope of the
command limits it to one or more sites.

Reads of a domain with a C<tenant_field> are always restricted to the
engine's tenant. Domains that rely on a required predicate as their tenant
boundary are described under L<Selecto::Domain/with_required_predicate>.

=head2 References to other tenants' rows

A write with trusted tenants (the engine tenant, or the tenant values of a
required tenant predicate, where an C<in> list allows each of its tenants)
may only point a reference at a parent row of one of those tenants. A
reference is a field declared under C<writes.constraints.foreign_keys>:

  writes => {constraints => {foreign_keys => {
      customer_id => {source => 'input',
          references => {relation => 'customers', field => 'id', tenant_field => 'site_id'}},
      country_id  => {source => 'input',
          references => {relation => 'countries', field => 'id', tenant_field => JSON::PP::false}},
  }}}

or the owner key of a direct to-one association (not the row's primary key,
a C<through> or values-backed association, nor one with C<where> or
C<conditions> whose C<related_key> is not the target's primary key: that is a
lookup among several rows). The guard checks that the row exists and its
tenant, never the association's own C<where> or C<conditions>. Where a
C<foreign_keys> entry declares the field, only the entry applies, not an
association with C<where> or C<conditions> on it. Without an entry, a value that
would be checked, for a field whose associations name different relations, is
refused with C<invalid_domain>. The referenced tenant column is C<references.tenant_field> (C<false>: a relation every tenant
shares, where the row has only to exist), else the association's C<target_scope_key>, else
the C<tenant_field> of the domain relation backed by the referenced table
(the root's for a self-reference). Every assigned, non-null reference to
tenant data is compiled into the write statement as
C<EXISTS (SELECT 1 FROM parent AS selecto_fk_parent WHERE ... = ? AND tenant = ?)>:
inserts and upserts insert through a C<SELECT ... WHERE> (C<FROM DUAL> on
MySQL and MariaDB), updates add it to their C<WHERE>, and SQL Server's
C<MERGE> adds it to both branches. A refused write affects no row and fails
with C<cardinality_mismatch>, even without an C<expected_count>, exactly
like one naming a parent that does not exist. A batch or graph child may
reference a row written earlier in the same transaction. A graph child's
bound field is not checked against the row that it takes its value from, which
the graph has just written, but its references to other tables are. Where an
association names that row, one with C<where> or C<conditions> on the same field
to another table is taken for another use of the field and is not checked.

=head2 A row refers to its own tenant

Each row refers only to rows of its own tenant: a row of tenant 7 never to one of
tenant 8. With one tenant for the write, that follows from the limit. A host may also
limit a write to several tenants, such as C<tenant_id> in 7 and 8, or set no limit.
Then the row itself says its tenant:

=over 4

=item *

A new row has the tenant that the write gives it.

=item *

An update compares the tenant column of the stored row in the statement. One update
may change rows of both tenants, each with a reference of its own.

=item *

A child without a tenant column has the tenant of the nearest row above it that has
one. A child with a tenant column must have the tenant of its parent.

=back

A reference to a row of another tenant is refused with C<cardinality_mismatch>, like
one to a row that does not exist. If nothing says which tenant a row has, the write is
refused with C<missing_tenant_scope>.

A table that all tenants share has no tenant column, so a reference to it needs only
an existing row. Rows of such a table have no tenant either: without a limit of the
host, the tenant of their references is not checked.

=head2 A parent that another field chooses

Associations with C<conditions> may take one key to different tables, as the
parent of a note:

  customer => {queryable => 'customer', owner_key => 'parent_id', related_key => 'id',
      cardinality => 'one', conditions => [{left => 'parent_type', op => 'eq', right => 'kind'}]},
  vendor   => {queryable => 'vendor', owner_key => 'parent_id', related_key => 'id',
      cardinality => 'one', conditions => [{left => 'parent_type', op => 'eq', right => 'kind'}]},

A row that is written with one part of that choice has to fit the other part, in
the tenant of the write, or the write fails with C<cardinality_mismatch>:

=over 4

=item *

A child of a write graph, a nested write or an owned sync, whose key comes from
the parent row: that row has to meet the conditions of an association that names
its table, with the values that the child has after the write.

=item *

An update, or an upsert that changes a stored row, of a field that a condition
reads, without the key: at least one of the associations has to find a row with
the stored key. If one row of an update does not fit, no row is changed. A row
without a key, and a write of other fields, is not checked. Where the key is
the primary key of the row, its other row may still be missing.

=back

Conditions are compared as a read compares them; the C<where> of an association is
not. Associations with C<conditions> to one table only, and those whose
C<related_key> is not the primary key of the target, are not checked. A write of
the key and the field together is checked as a reference, as described above. A
computed value, and one that a new row leaves to the database, is not known
before the write, so its condition is left out. An adapter that cannot make the check refuses such a write with
C<write_capability_missing>.

A row's primary key may also be the primary key of another table, as with a user
and its profile, joined by an association, whatever its C<cardinality>. Either row may come first, so
the other need not exist; if it does, the write's limits must admit it, or the
write is refused with C<cardinality_mismatch>. A key that the database makes is
checked with one more statement after the insert, in the same transaction, which
is undone if the key is another tenant's; a preview does not show it. On
PostgreSQL such a write also takes an advisory lock on the key until its
transaction ends, so that two writes of one key in the two tables see each
other. Both have to go through Selecto, each domain needs its association, and a
transaction of the host has to be C<READ COMMITTED>: a stricter one still reads
its first snapshot. SQLite has one writer at a time. DuckDB, MySQL and MariaDB
take no such lock. Where each tenant numbers its rows itself, give the
association a C<source_scope_key> and C<target_scope_key> on the two tenant
columns: the keys are then not compared. An update that sends back the key that its
filter names is not checked, nor is an upsert that finds a stored row by its key.

If the domain declares no tenant for the other table, its row of that key may be
another tenant's. A new row, or another key for a stored one, is then refused
with C<invalid_domain> (details C<code> C<foreign_key_tenant_scope_undeclared>),
unless the domain says whose the rows are:

=over 4

=item *

C<< ownership => 'owned' >> on the association, or on the write relationship of
that name: each row of the other table belongs to the written row. This is for a
table without a tenant column. If the table declares its tenant, its rows say
whose they are: C<owned> changes nothing then, and the key of another tenant's
row is refused.

=item *

C<tenant_field> on the schema of the other table: it has a tenant column.

=item *

A foreign key on the primary key with a false C<tenant_field>: all tenants
share the other table, and its row must exist before this one.

=back

On a write to tenant data, a reference whose tenancy the domain does not
record fails closed with C<invalid_domain> (details C<code>
C<foreign_key_tenant_scope_undeclared>); declare
C<references.tenant_field>, a C<tenant_field> on the target schema (either may be
C<false>: all tenants share it), or
association scope keys. A declared foreign key to tenant data without
trusted tenants fails with C<missing_tenant_scope>, and a computed reference
value cannot be guarded (C<invalid_write>).

On a two-column root (C<writes.scope.tenant> on one column,
C<source.tenant_field> on another) each root column has its own admitted
set: the engine tenant bounds the C<tenant_field> column, and
the required predicate's and trusted C<write_context> filters' C<eq>/C<in>
conjuncts bound (pin) the write-scope column; the engine value never does. A
reference guard takes the set of the root column it pairs with. An
association whose C<source_scope_key> is a root tenant column pairs its
C<target_scope_key> with that column, whatever the target column is named
(C<tenant_id -E<gt> warehouses.site_id> guards C<site_id> with the
C<tenant_id> set); a target that is the root's table or stores both root
columns is guarded on each of them by name, in one C<EXISTS>; any other
tenant column pairs with the root column of its own name. Scope keys that
disagree with the target's C<tenant_field>, a column two pairings would give
different sets, an authored pair crossing names on a target storing both
root columns, and a tenant column pairing with no root column are refused
with C<invalid_domain> (C<foreign_key_tenant_scope_undeclared>) when the
engine is built. A reference whose paired root column no set bounds fails
with C<missing_tenant_scope>.

A graph child or owned-sync row that stores a root tenant column, and
declares no C<writes.scope.tenant> of its own, is confined to that column's
admitted tenants as the root is, also when only the root's required
predicate bounds them: its updates, deletes and sync cleanup match only rows
inside the set, its inserts must land inside it, an assignment to the column
outside it fails with C<tenant_mismatch>, and an upsert is refused.

Under a tenant-bounded root (an engine tenant, a C<tenant_field>,
C<writes.scope.tenant> or a required predicate) every graph or sync
relationship's C<parent_key>, at every hop, must be its parent's primary key.
Another key is refused with C<invalid_domain>
(C<foreign_key_tenant_scope_undeclared>): by the engine, or, if it is a
single-column upsert conflict target that the parent declares, by the nested
write. It would bind children under every parent sharing the value, a hidden one
and another tenant's included. A parent that holds the primary key of its one
child, whose domain declares a tenant, may bind it by any field.

=head1 REQUIRED PREDICATES

Every required predicate (L<Selecto::Domain/with_required_predicate>) guards
writes as well as reads, whether or not the domain has a C<tenant_field>.
This deliberately goes beyond the shared protocol's earlier rule that
required predicates are read scopes. It applies to L</execute_write>,
L</preview_write>, L</write_command>, every member of L</execute_batch>, the
root node of L</execute_graph> (children are confined to their parent row),
L</"preview_action, execute_action"> (the preview shows the guarded
statement), and L<Selecto::API::EngineHandler> writes:

=over 4

=item *

a predicate over root fields is ANDed into update and delete scope, so they
match only rows inside it and C<expected_count> counts only those rows;
inserted rows must satisfy it (C<query_rule_violation>,
C<query_rule_not_evaluable> when a value it reads is not assigned or cannot be
compared, or C<invalid_value> when it is no value of its field's type);

=item *

an updated row must still meet it as it is stored, or the write is refused with
C<query_rule_violation> and rolled back; a condition whose value is unknown
(NULL) is not met. A condition that reads only fields of the domain's
C<writes.scope.may_leave> (L<Selecto::Domain/write_may_leave>) chooses the rows
and no more. PostgreSQL and SQLite check every update in the statement itself.
On MySQL and MariaDB the row is read again, and only when the update assigns a
field that the condition reads: a trigger that changes such a field by itself is
not seen there. A condition on the declared tenant column is always checked, so
declare it. DuckDB cannot check a stored row and refuses such an update with
C<write_capability_missing>;

=item *

upserts are refused with C<query_enforcement_unsupported_operation>;

=item *

a predicate that reads any association field refuses every write with
C<query_rule_unsupported_field> (details: C<relation> and the sorted
association C<fields> paths); reads are unaffected;

=item *

C<writes.scope.tenant> still applies, and both conditions must hold. The
predicate is added once: a command that already carries it as a conjunct of
its scope or query enforcement is not guarded twice.

=item *

Guarded insert admission currently verifies ordinary PostgreSQL and SQLite
tables with integer, decimal, string/text or boolean policy fields. Each
guarded field requires an explicit canonical value (or literal assignment).
The database applies actual precision/scale and collation to the prospective
row. Only TRUE admits it; FALSE or UNKNOWN produces C<query_rule_violation>.
Malformed numeric values, unverified adapters or storage, generated policy
columns, defaults, user triggers/rules and unsupported table forms fail closed.
Pure L<Selecto::QueryEnforcement> scalar comparison remains a separate contract.
This check applies through common single, batch, graph and action execution;
earlier commands in a transaction may already have run when a later one fails.

=back

=head1 ERRORS

All failures are L<Selecto::Error> exceptions. Codes you are likely to
handle: C<unknown_field>, C<invalid_query>, C<unsupported_feature>,
C<query_error> (database failure, message withheld),
C<transaction_outcome_unknown> (no answer to the C<COMMIT> of a write, which may
have been saved: never repeat it blindly), C<write_policy_missing>,
C<write_operation_not_enabled>, C<write_field_not_writable>,
C<write_relation_mismatch>, C<missing_required_write_fields>,
C<cardinality_mismatch>, C<tenant_mismatch>, C<missing_tenant_scope>,
C<query_rule_violation>, C<query_rule_unsupported_field>,
C<query_enforcement_unsupported_operation>,
C<action_capability_denied>, C<missing_capability_resolver>.

=head1 SEE ALSO

L<Selecto>, L<Selecto::Domain>, L<Selecto::Query>, L<Selecto::Write>,
L<Selecto::Action>, L<Selecto::Adapter>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
