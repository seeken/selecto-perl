package Selecto::QueryBinding;

use Selecto::ReadScope ();
use 5.034;
use strict;
use warnings;
no overloading;
use Scalar::Util              qw(blessed refaddr reftype);
use Hash::Util::FieldHash     qw(fieldhash);
use Selecto::ConfiguredDomain ();
use Selecto::Error            ();
use Selecto::Expression       ();
use Selecto::QueryMember      ();

# Internal lifecycle evidence. Neither the query record nor its public cached
# domain fingerprint can supply policy or tenant authority.
fieldhash my %OWNER;
fieldhash my %BUILDERS;
fieldhash my %INPUT_PARENT;

# One token for an engine and all engines derived from it.
fieldhash my %FAMILY;

# Where a prepared read or a derived read domain comes from: the domain and the
# family of its engine. The engine itself, and its connection, are not kept.
fieldhash my %ORIGIN;

my $SCOPED_SOURCE =
    'the engine of the outer query has a read context or required filters, which'
  . ' a nested query of no engine does not have: build the nested query with'
  . ' an engine that has the same tenant as its scope'
  . ' (scope => {tenant => ...}) and the same other filters';

# The _source_scope rest of an engine that has no scope but a tenant.
my $NO_SCOPE = Selecto::ConfiguredDomain->digest( {}, [ {}, {}, [] ] );

sub configure_engine {
    my ( $class, $engine, $given ) = @_;
    $given //= {};
    Selecto::Error->throw( 'invalid_query_members',
        'member_builders must be a plain object' )
      unless ref($given) eq 'HASH';
    my %builders;
    for my $key ( keys %$given ) {
        Selecto::Error->throw( 'invalid_query_members',
            'member builder must be an explicit host callback' )
          unless $key =~ /\A(?:ctes|subqueries):[A-Za-z_][A-Za-z0-9_]*\z/
          && ref( $given->{$key} ) eq 'CODE';
        $builders{$key} = $given->{$key};
    }
    $BUILDERS{$engine} = \%builders;
    return $engine;
}

sub inherit_engine {
    my ( $class, $from, $to, %options ) = @_;
    $BUILDERS{$to}     = $BUILDERS{$from} // {};
    $INPUT_PARENT{$to} = $from if $options{flat_input};
    $FAMILY{$to}       = $FAMILY{$from} //= {};
    require Selecto::Write::Session;
    Selecto::Write::Session->inherit( $from, $to );
    return $to;
}
sub bind { $OWNER{ $_[2] } = $_[1]; return $_[2] }

sub inherit {
    $OWNER{ $_[2] } = $OWNER{ $_[1] } if exists $OWNER{ $_[1] };
    return $_[2];
}
sub owner { return $OWNER{ $_[1] } }

sub _identity {
    my ($engine) = @_;
    $engine->assert_domain_identity;
    my @caps = sort @{ $engine->capabilities };
    return {
        mode  => $engine->query_mode,
        scope => Selecto::ConfiguredDomain->digest(
            {},
            [
                $engine->scope, $engine->tenant_context,
                $engine->required_filters,
                ( @caps ? ( \@caps ) : () ),
            ]
        ),
    };
}

sub compatible {
    my ( $class, $left, $right, %options ) = @_;
    if ( refaddr($left) == refaddr($right) ) {
        $left->assert_domain_identity;
        return 1;
    }
    return _compatible_source( $left, $right, $options{proved} )
      if $options{source};
    my ( $a, $b ) = map { _identity($_) } ( $left, $right );
    _refuse_policies() unless $a->{mode} eq $b->{mode};
    _refuse_scopes()   unless $a->{scope} eq $b->{scope};
    return 1 if _same_domain( $left->domain, $right->domain );
    _refuse_domain( $left->domain, $right->domain ) if $options{execution};
    Selecto::Error->throw( 'mixed_query_domains',
        'set operands have different configured domains' );
}

sub _same_domain { return Selecto::ConfiguredDomain->same(@_) }

sub _refuse_domain {
    my ( $domain, $origin ) = @_;
    my ( $name,   $other )  = map { $_->name } ( $domain, $origin );
    Selecto::Error->throw(
        'mixed_query_domains',
        (
            $name eq $other
            ? "the query was built for another definition of the domain $name"
              . ' than the one it is to run on'
            : "the query was built for the domain $other and cannot run on the"
              . " domain $name"
          )
          . ': build it with the query method of the engine that runs it, or'
          . ' run it on an engine of its own domain'
    );
}

sub _refuse_policies {
    Selecto::Error->throw( 'mixed_query_policies',
        'composed queries have different query policies' );
}

sub _refuse_scopes {
    Selecto::Error->throw( 'mixed_tenant_scopes',
        'composed queries have different tenant scopes or required filters' );
}

# A source query's engine reads its own domain, so its tenant may be bound by
# other means and on a column of another name. Tenants are compared as such,
# unless the source is already $proved to be limited to the outer tenant (see
# assert_nested_tenant). What else the hosts attached to the engines must be
# the same. Each domain enforces its own required predicate; without a common
# tenant the two predicates must be the same too.
sub _compatible_source {
    my ( $left, $right, $proved ) = @_;
    my ( $a, $b ) = map { _source_scope($_) } ( $left, $right );
    _refuse_policies() unless $left->query_mode eq $right->query_mode;
    my $common = $proved
      || length( $a->{tenants} ) && $a->{tenants} eq $b->{tenants};
    _refuse_scopes()
      unless $a->{attached} eq $b->{attached}
      && ( $common || $a->{tenants} eq $b->{tenants} && $a->{domain} eq $b->{domain} );
    return 1;
}

# An engine's trusted tenants, what else is attached to it, and the other
# required filters of its domain.
sub _source_scope {
    my ($engine) = @_;
    $engine->assert_domain_identity;
    my $domain  = $engine->domain;
    my $scope   = $engine->scope;
    my $context = $engine->tenant_context;
    my $field   = $context->{tenant_field} // $domain->tenant_field;
    my @attached = @{ $engine->{tenant_required_filters} // [] };
    my $type =
      defined($field)
      ? Selecto::TenantLimits->field_type( $domain, $field )
      : undef;
    my @tenants;
    my $other_filters = sub {
        my ($filters) = @_;
        my @others;
        for my $filter (@$filters) {
            if (   defined($field)
                && defined( $filter->[0] )
                && !ref( $filter->[0] )
                && $filter->[0] eq "$field"
                && defined( $filter->[1] )
                && !ref( $filter->[1] ) )
            {
                push @tenants, $filter->[1];
            }
            else { push @others, $filter }
        }
        return \@others;
    };
    push @tenants, grep { defined } delete $scope->{tenant},
      delete $context->{tenant_id};
    delete @{$context}{qw(tenant_field required)};
    $context->{required_filters} =
      $other_filters->( $context->{required_filters} // [] );
    delete $context->{required_filters} unless @{ $context->{required_filters} };
    my $attached = $other_filters->( \@attached );
    my $filters  = $other_filters->( $engine->required_filters );
    my %keys     = map { ( Selecto::TenantLimits->tenant_key( $_, $type ) => 1 ) }
      @tenants;

    # A tenant named in another way: with in, or with more conditions.
    if ( !%keys && defined( $domain->tenant_field ) ) {
        %keys = map { ( $_ => 1 ) } Selecto::TenantLimits->listed($domain);
    }
    my @caps = sort @{ $engine->capabilities };
    return {
        tenants  => join( "\0", sort keys %keys ),
        attached => Selecto::ConfiguredDomain->digest(
            {}, [ $scope, $context, $attached, ( @caps ? ( \@caps ) : () ) ]
        ),
        domain => Selecto::ConfiguredDomain->digest( {}, $filters ),
    };
}

sub compose {
    my ( $class, $left, $right ) = @_;
    my ( $a, $b ) = @OWNER{ $left, $right };
    return $class->compatible( $a, $b ) if $a && $b;
    Selecto::Error->throw( 'mixed_query_policies',
        'strict set operands must retain configured query authority' )
      if ( $a && $a->query_mode eq 'strict' )
      || ( $b && $b->query_mode eq 'strict' );
    return 1;
}

sub guard_source {
    my ( $class, $query, $code ) = @_;
    my $owner = $OWNER{$query};
    Selecto::Error->throw( $code,
        'ad-hoc source is forbidden by the configured query policy' )
      if $owner && $owner->query_mode eq 'strict';
    return;
}

sub source_domain {
    my ( $class, $left, $domain, $child, $label ) = @_;
    my $a = defined($left) ? $OWNER{$left} : undef;
    my $b = $OWNER{$child};
    my $proved =
      $a ? $class->assert_nested_tenant( $a, $domain, $child, $label ) : 0;
    $class->compatible( $a, $b, source => 1, proved => $proved ) if $a && $b;
    if ($b) {
        Selecto::Error->throw( 'mixed_query_domains',
            'source domain differs from its configured query' )
          unless _same_domain( $domain, $b->domain )
          || _same_domain( $domain, $b->read_domain );
        return $b->read_domain;
    }
    Selecto::Error->throw( 'mixed_tenant_scopes',
        $SCOPED_SOURCE )
      if $a
      && $a->_has_read_tenant_policy
      && !( $proved && _tenant_is_whole_policy($a) );
    return $domain;
}

# The same for the two queries of a recursive source, which read one domain.
sub recursive_domain {
    my ( $class, $left, $domain, $anchor, $step, $label ) = @_;
    my ( $a, $b ) = @OWNER{ $anchor, $step };
    $class->compatible( $a, $b ) if $a && $b;
    my @read =
      map { $class->source_domain( $left, $domain, $_, $label ) } $anchor, $step;
    return $a ? $read[0] : $read[1];
}

sub _flat_intent {
    my ($query) = @_;
    return 0 if defined $query->{retarget};
    return 0
      if grep { @{ $query->{$_} // [] } }
      qw(ctes lateral_joins values_sources function_laterals json_rowsets array_rowsets subqueries members set_operations);
    my $library = $query->{applied_query_library} // {};
    return 0
      if grep { ref($_) eq 'ARRAY' ? @$_ : defined($_) } values %$library;
    return 1;
}

# $named is the domain that the source around $query names for it, where that
# source has no engine of its own. Without it a query reads the engine's domain.
sub _execution {
    my ( $class, $engine, $owner, $query, $named ) = @_;
    $class->_admit_execution( $engine, $owner, $query, $named );
    _refuse_domain( $named, $owner->domain )
      if $named && !_is_domain_of( $named, $owner );
    return 1;
}

sub _admit_execution {
    my ( $class, $engine, $owner, $query, $named ) = @_;
    return $class->compatible( $engine, $owner )
      if refaddr($engine) == refaddr($owner);
    if ( _flat_intent($query) ) {
        my ( $target, $origin ) = map { _identity($_) } ( $engine, $owner );
        if ( $target->{mode} eq $origin->{mode} ) {

            # Without limits on either side, scalar query intent may move
            # between engines of one domain, or of one family: a derived engine
            # may hide prerequisite columns of the domain they share.
            my $same = _same_domain( $engine->domain, $owner->domain );
            if (
                (
                    $named
                    ? _is_domain_of( $named, $owner )
                    : $same || _one_family( @FAMILY{ $engine, $owner } )
                )
                && $target->{scope} eq $origin->{scope}
                && !$owner->_has_read_tenant_policy
                && !$engine->_has_read_tenant_policy
                && !defined( $owner->domain->required_predicate )
                && !@{ $owner->required_filters }
              )
            {
                return 1;
            }

            # Only approved initial read-context attachment, additive scope/
            # filter or budget transitions may consume ancestor flat intent.
            # Sources and set branches retain exact configured policy/scope
            # matching; no reverse transfer.
            if ($same) {
                my $ancestor = $engine;
                while ( $ancestor = $INPUT_PARENT{$ancestor} ) {
                    $ancestor->assert_domain_identity;
                    return 1 if refaddr($ancestor) == refaddr($owner);
                }

                # Engines scoped from one configured family to different
                # trusted tenants (base->with_scope(tenant => A) and
                # base->with_scope(tenant => B)) may share flat intent: the
                # target compiles it under its own trusted tenant and every
                # other read obligation is identical, so nothing is dropped.
                return 1 if _trusted_tenant_siblings( $engine, $owner );
            }
        }
    }
    return $class->compatible( $engine, $owner, execution => 1 );
}

sub _one_family {
    my ( $left, $right ) = @_;
    return $left && $right && refaddr($left) == refaddr($right);
}

# Marks what $engine made, a prepared read or the domain that it reads.
sub mark_origin {
    my ( $class, $engine, $made ) = @_;
    $ORIGIN{$made} =
      { domain => $engine->domain, family => $FAMILY{$engine} //= {} };
    return $made;
}

# Refuses a query of another domain before anything reads its fields on the
# domain of $engine. Compiling it checks the limits too.
sub assert_domain {
    my ( $class, $engine, $query ) = @_;
    my $owner = blessed($query) ? $OWNER{$query} : undef;
    return if !$owner || _same_domain( $engine->domain, $owner->domain );
    $class->_execution( $engine, $owner, $query );
    return;
}

# The same for a prepared read, which holds the SQL of the engine that made it.
# A copy of the record is known by its query alone.
sub assert_prepared_domain {
    my ( $class, $engine, $prepared ) = @_;
    my $query  = $prepared->{query};
    my $owner  = blessed($query) ? $OWNER{$query} : undef;
    my $origin = $ORIGIN{$prepared}
      // ( $owner && { domain => $owner->domain, family => $FAMILY{$owner} } );
    return
         if !$origin
      || _same_domain( $engine->domain, $origin->{domain} )
      || _one_family( $FAMILY{$engine}, $origin->{family} );
    _refuse_domain( $engine->domain, $origin->{domain} );
}

# Whether $domain is the one that queries of $owner are built for: its own, or
# as an engine of its family reads it.
sub _is_domain_of {
    my ( $domain, $owner ) = @_;
    return 1 if _same_domain( $domain, $owner->domain );
    my $origin = $ORIGIN{$domain};
    return 1
      if $origin
      && ( _same_domain( $origin->{domain}, $owner->domain )
        || _one_family( $origin->{family}, $FAMILY{$owner} ) );
    return _same_domain( $domain, $owner->read_domain );
}

# An adapter that compiles without an engine is given the domain by its caller.
sub assert_direct_domain {
    my ( $class, $domain, $query ) = @_;
    my $owner = $OWNER{$query};
    _refuse_domain( $domain, $owner->domain )
      if $owner && !_is_domain_of( $domain, $owner );
    _assert_operand_domains( $domain, $query );
    return;
}

# An operand without a domain of its own reads the domain of the query around
# it. A query that has no engine takes any operand, so what it nests is compared
# once its domain is known, at every depth.
sub _assert_operand_domains {
    my ( $domain, $query ) = @_;
    for my $op ( @{ $query->{set_operations} // [] } ) {
        my $owner = $OWNER{ $op->{query} };
        _refuse_domain( $domain, $owner->domain )
          if $owner && !$op->{domain} && !_is_domain_of( $domain, $owner );
        _assert_operand_domains( $op->{domain} // $domain, $op->{query} );
    }
    for my $source ( map { @{ $query->{$_} // [] } }
        qw(ctes lateral_joins subqueries) )
    {
        # Copied first: a slice in a loop would add missing keys to the plan.
        my @nested = @{$source}{qw(query anchor recursive_query)};
        _assert_operand_domains( $source->{domain}, $_ )
          for grep { defined } @nested;
    }
    _assert_operand_domains( @{$_}[ 0, 1 ] ) for $query->_quantified_sources;
    return;
}

sub _flat_ancestors {
    my ($engine) = @_;
    my @chain;
    while ( $engine = $INPUT_PARENT{$engine} ) {
        $engine->assert_domain_identity;
        push @chain, $engine;
    }
    return @chain;
}

sub _trusted_tenant_siblings {
    my ( $engine, $owner ) = @_;
    my %owner_ancestors = map { ( refaddr($_) => 1 ) } _flat_ancestors($owner);

    # A shared proper ancestor of both; an ancestor/descendant pair is either
    # the approved forward transition above or a refused reverse transfer.
    return 0 if $owner_ancestors{ refaddr($engine) };
    return 0
      unless grep { $owner_ancestors{ refaddr($_) } } _flat_ancestors($engine);
    my ( $target, $origin ) = map { $_->scope->{tenant} } ( $engine, $owner );
    return 0 unless defined($target) && defined($origin);
    my ( $a, $b ) = map {
        my $scope = $_->scope;
        delete $scope->{tenant};
        Selecto::ConfiguredDomain->digest( {},
            [ $scope, $_->tenant_context, $_->{tenant_required_filters} // [] ]
        );
    } ( $engine, $owner );
    return $a eq $b ? 1 : 0;
}

sub validate {
    my ( $class, $engine, $query, $named ) = @_;
    my $owner = $OWNER{$query};
    $class->_execution( $engine, $owner, $query, $named ) if $owner;
    if ( $engine->query_mode eq 'strict' ) {
        Selecto::Error->throw( 'ad_hoc_source_forbidden',
            'strict queries require declared source activation' )
          if grep { @{ $query->{$_} // [] } }
          qw(ctes lateral_joins values_sources function_laterals json_rowsets array_rowsets);
        Selecto::Error->throw( 'ad_hoc_join_forbidden',
            'strict queries require declared joins' )
          if @{ $query->{subqueries} // [] };
    }
    $query->_validate_source_plans;
    for my $op ( @{ $query->set_operations } ) {
        if ( defined $op->{domain} ) {
            $class->validate_operand( $engine, $op->{domain}, $op->{query},
                "$op->{operation} operand" );
            next;
        }
        $class->compose( $query, $op->{query} );
        $class->validate( $engine, $op->{query}, $named );
    }
    $class->validate_operand( $engine, @$_ )
      for $query->_quantified_sources;
    for my $entry (
        (
            map {
                [ $_->{recursive} ? 'with_recursive_cte' : 'with_cte', $_ ]
            } @{ $query->ctes }
        ),
        ( map { [ 'lateral_join',  $_ ] } @{ $query->lateral_joins } ),
        ( map { [ 'subquery_join', $_ ] } @{ $query->subqueries } )
      )
    {
        my ( $call, $source ) = @$entry;
        Selecto::Error->throw( 'invalid_query',
            'advanced source plan is incomplete' )
          unless defined( $source->{name} )
          && !defined( reftype( $source->{name} ) )
          && $source->{name} =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/
          && blessed( $source->{domain} )
          && UNIVERSAL::isa( $source->{domain}, 'Selecto::Domain' )
          && ref( $source->{columns} ) eq 'ARRAY'
          && @{ $source->{columns} }
          && (
            (
                   $source->{recursive}
                && blessed( $source->{anchor} )
                && blessed( $source->{recursive_query} )
            )
            || blessed( $source->{query} )
          );
        for my $child ( grep { defined }
            @{$source}{qw(query anchor recursive_query)} )
        {
            Selecto::Error->throw( 'invalid_query',
                'advanced source requires a Selecto query' )
              unless UNIVERSAL::isa( $child, 'Selecto::Query' );
            $class->_validate_source( $engine, $source->{domain}, $child,
                "$call $source->{name}" );
            _assert_operand_domains( $source->{domain}, $child );
        }
    }
    return 1;
}

# Refuses nested sources, each a [domain, query, call], without the tenant of
# the query they are added to, as far as that is known.
sub guard_nested {
    my ( $class, $left, @sources ) = @_;
    my $engine = $OWNER{$left} or return;
    $class->assert_nested_tenant( $engine, @$_ ) for @sources;
    return;
}

# A nested query on a tenant-scoped domain must already be limited to the
# tenant of the query it joins. The compiler asks again (see
# Selecto::SQL::_bounded_source_domain), since that tenant may be set later.
# An engine that limits a domain without a tenant field refuses right away.
# True when both are limited to a tenant and the nested query's is the outer's.
sub assert_nested_tenant {
    my ( $class, $engine, $domain, $child, $label ) = @_;
    return 0 unless Selecto::TenantLimits->tenanted($domain);
    my $root = $engine->read_domain;
    return 0 if defined $root->{_read_prefix};
    my $owner  = $OWNER{$child};
    my $source = $owner ? $owner->read_domain : $domain;
    my $tenant = $engine->scope->{tenant};
    Selecto::TenantLimits->bind_source(
        $root, $source,
        label  => $label,
        tenant => $tenant,
        inline => 1,
        early  => !$root->{_tenant_carry}
    );
    return Selecto::TenantLimits->limits($source)
      && ( defined($tenant) || Selecto::TenantLimits->limits($root) )
      ? 1
      : 0;
}

# Whether an engine's read scope is one tenant and nothing else, so that a
# nested query limited to that tenant is held to all of it.
sub _tenant_is_whole_policy {
    my ($engine) = @_;
    return _source_scope($engine)->{attached} eq $NO_SCOPE;
}

# A source query read by $engine's query belongs to an engine with the same
# policy and scope, on that engine's own domain.
sub _validate_source {
    my ( $class, $engine, $domain, $child, $label ) = @_;
    my $other = $OWNER{$child};
    my $proved =
      $class->assert_nested_tenant( $engine, $domain, $child, $label );
    if ($other) {
        $class->compatible( $engine, $other, source => 1, proved => $proved );
        Selecto::Error->throw( 'mixed_query_domains',
            'source domain differs from its configured query' )
          unless _same_domain( $domain, $other->read_domain );
    }
    elsif ( $engine->_has_read_tenant_policy
        && !( $proved && _tenant_is_whole_policy($engine) ) )
    {
        Selecto::Error->throw( 'mixed_tenant_scopes',
            $SCOPED_SOURCE );
    }
    return;
}

# A set operand or quantified subquery on a domain of its own. The compiler
# asks again for each one it reaches, so one inside a source query or a
# declared member is held to the engine's policy too.
sub validate_operand {
    my ( $class, $engine, $domain, $child, $label ) = @_;
    Selecto::Error->throw( 'ad_hoc_source_forbidden',
        'strict queries require declared source activation' )
      if $engine->query_mode eq 'strict';
    $class->_validate_source( $engine, $domain, $child, $label );
    my $owner = $OWNER{$child};
    return $class->validate( $owner // $engine,
        $child, $owner ? undef : $domain );
}

sub builder {
    my ( $class, $engine, $group, $name ) = @_;
    my $builder = ( $BUILDERS{$engine} // {} )->{"$group:$name"};
    Selecto::Error->throw(
        'unsupported_query_member',
        'portable callback markers require an explicit host member builder',
        { member => $name, group => $group }
    ) unless $builder;
    my $query = Selecto::ReadScope::host($builder, $engine);
    Selecto::Error->throw( 'invalid_query_members',
        'host member builder must return a configured Selecto query' )
      unless blessed($query)
      && UNIVERSAL::isa( $query, 'Selecto::Query' )
      && $OWNER{$query};
    $class->compatible( $engine, $OWNER{$query}, source => 1 );
    return ( $OWNER{$query}->read_domain, $query );
}
1;

=head1 NAME

Selecto::QueryBinding - internal configured query lifecycle evidence

=head1 DESCRIPTION

This private helper preserves engine-owned query policy, tenant identity and
explicit host member builders through approved immutable builder transitions.
Its functions are internal lifecycle operations, not a public way to establish
or replace configured authority. Use L<Selecto::Engine> and L<Selecto::Query>.

=cut
