package Selecto::Retarget;

use 5.034;
use strict;
use warnings;
use Scalar::Util          qw(blessed);
use Storable              qw(dclone);
use Selecto::TenantLimits ();
use Selecto::Error        ();

# Retarget moves a query's row grain from the domain root to the relation at
# an association path. The query's earlier predicate becomes the context: an
# ordinary query on the original domain that selects the target's primary key
# through the full path, so every hop keeps its declared join semantics and
# the root's required (host and tenant) predicate always applies. The rest of
# the query compiles on a domain rooted at the target relation.
#
#   retarget => {
#       targets => {'attendees.orders' => {label => 'Orders', default_selected => ['id']}},
#   }
#
# Without `targets`, any association path may be a target.

my %CONFIG_KEYS = map { $_ => 1 } qw(targets);
my %TARGET_KEYS = map { $_ => 1 } qw(label default_selected);

# Validates a domain's retarget section against the parsed domain.
sub validate_config {
    my ( $class, $domain, $config, %options ) = @_;
    return unless defined $config;
    my $strict = exists( $options{strict} ) ? $options{strict} : 1;
    _fail('retarget must be an object') unless ref($config) eq 'HASH';
    if ($strict) {
        my @unknown = sort grep { !$CONFIG_KEYS{$_} } keys %$config;
        _fail( 'retarget contains unsupported keys', { keys => \@unknown } )
          if @unknown;
    }
    my $targets = $config->{targets};
    if ( defined $targets ) {
        _fail('retarget targets must be an object')
          unless ref($targets) eq 'HASH';
        for my $path ( sort keys %$targets ) {
            my $spec = $targets->{$path};
            _fail("retarget target $path must be an object")
              unless ref($spec) eq 'HASH';
            if ($strict) {
                my @unknown = sort grep { !$TARGET_KEYS{$_} } keys %$spec;
                _fail( "retarget target $path contains unsupported keys",
                    { keys => \@unknown } )
                  if @unknown;
            }
            _fail("retarget target $path label must be a string")
              if exists( $spec->{label} )
              && ( !defined( $spec->{label} ) || ref( $spec->{label} ) );
            _target_relation( $domain, $path, "retarget target $path",
                'invalid_domain' );
            if ( exists $spec->{default_selected} ) {
                my $selected = $spec->{default_selected};
                _fail(
"retarget target $path default_selected must be a non-empty array of fields"
                  )
                  unless ref($selected) eq 'ARRAY'
                  && @$selected
                  && !grep { !defined($_) || ref($_) } @$selected;
                $domain->resolve("$path.$_") for @$selected;
            }
        }
    }
    return 1;
}

# The resolved target for a query's retarget path, after the domain's
# governance and the target requirements are checked.
sub target {
    my ( $class, $domain, $path ) = @_;
    my $config = $domain->retarget_config;
    if ( ref($config) eq 'HASH' && ref( $config->{targets} ) eq 'HASH' ) {
        Selecto::Error->throw(
            'retarget_not_allowed',
            "retarget to $path is not allowed by the domain",
            { path => "$path" },
        ) unless exists $config->{targets}{$path};
    }
    return _target_relation( $domain, $path, "retarget to $path",
        'invalid_query' );
}

# A domain rooted at the target relation, for compiling. Its required
# predicate carries the root's trusted tenant boundary (its tenant conditions,
# and the trusted engine tenant when given) onto the target's tenant_field,
# failing closed when a scoped root's boundary cannot be carried.
#
# The rebuilt domain also carries the root's limits: its own hops are compiled
# apart from the context, so an untenanted target (a shared bin) or a site_id
# target would otherwise lose them for later tenant joins, collections and
# inline sources.
sub target_domain {
    my ( $class, $domain, $target, %options ) = @_;
    my $relation_domain = $class->relation_domain( $domain, $target );
    my $relation        = _contract_relation( $domain, $target );
    return $relation_domain unless $relation;
    my $limits =
      Selecto::TenantLimits->carried( $domain, @options{qw(tenant bound)} );
    $relation_domain =
      $relation_domain->_derive_metadata( _tenant_carry => $limits )
      if @$limits;

    # The target of a two-column root may be tenanted on a column the root is
    # not limited on. Its rows are still only those that pair by name with rows
    # of the root, which the context selects under the root's own limits.
    return Selecto::TenantLimits->bind_source(
        $domain, $relation_domain,
        own   => 1,
        label => "retarget to $target->{path}",
        %options,
        target => 1
    );
}

# The target relation as an unscoped domain: its fields, associations, and
# metadata, for catalogs and field resolution. Never compile against it; the
# context and target scope come from target_domain.
sub relation_domain {
    my ( $class, $domain, $target ) = @_;
    my $path        = $target->{path};
    my $association = $target->{association};
    require Selecto::Domain;
    my $tables    = $domain->{v3_tables} // {};
    my $queryable = $association->queryable;
    if ( defined($queryable) && ref( $tables->{$queryable} ) eq 'HASH' ) {
        my $v3_doc     = $domain->as_document;
        my $target_tbl = $tables->{$queryable};

        # Build a clean Domain v3 document rooted at the target table.
        my $build_table = sub {
            my ($t) = @_;
            my %out = (
                source_table => $t->{source_table},
                primary_key  =>
                  Selecto::Domain::V3::Decode->copy( $t->{primary_key} ),
                rows    => Selecto::Domain::V3::Decode->copy( $t->{rows} ),
                columns => Selecto::Domain::V3::Decode->copy( $t->{columns} ),
            );
            $out{field_order} =
              Selecto::Domain::V3::Decode->copy( $t->{field_order} )
              if ref( $t->{field_order} ) eq 'ARRAY';
            if ( ref( $t->{associations} ) eq 'HASH'
                && keys %{ $t->{associations} } )
            {
                my %assocs;
                for my $aname ( sort keys %{ $t->{associations} } ) {
                    my $a     = $t->{associations}{$aname};
                    my %ac    = %{ Selecto::Domain::V3::Decode->copy($a) };
                    my $to_sn = delete $ac{to_schema};
                    delete $ac{to_id};
                    delete $ac{associations};
                    $ac{to} = $to_sn;
                    if ( ref( $ac{through} ) eq 'HASH'
                        && defined $ac{through}{schema_name} )
                    {
                        $ac{through}{schema} = delete $ac{through}{schema_name};
                    }
                    $assocs{$aname} = \%ac;
                }
                $out{associations} = \%assocs;
            }
            return \%out;
        };

        my $root_spec = $build_table->($target_tbl);

        # An owned target table becomes shared/tenanted from the context's rows
        my $owned_to_shared = 0;
        if ( !ref( $root_spec->{rows} ) && $root_spec->{rows} eq 'owned' ) {
            $root_spec->{rows} = 'shared';
            $owned_to_shared = 1;
        }

        my %schemas;
        for my $sn ( sort keys %$tables ) {
            next if $sn eq 'source' || $sn eq $queryable;
            my $t = $tables->{$sn};
            if ( $t->{is_derived} ) {
                my %dt = (
                    primary_key =>
                      Selecto::Domain::V3::Decode->copy( $t->{primary_key} ),
                    columns =>
                      Selecto::Domain::V3::Decode->copy( $t->{columns} ),
                );
                $dt{rows} = Selecto::Domain::V3::Decode->copy( $t->{rows} )
                  unless ( $t->{derived}{kind} // '' ) eq 'values';
                $dt{query} =
                  Selecto::Domain::V3::Decode->copy( $t->{derived}{query} )
                  if defined $t->{derived}{query};
                $dt{values} =
                  Selecto::Domain::V3::Decode->copy( $t->{derived}{values} )
                  if defined $t->{derived}{values};
                $dt{entries} =
                  Selecto::Domain::V3::Decode->copy( $t->{derived}{entries} )
                  if defined $t->{derived}{entries};
                $schemas{$sn} = \%dt;
            }
            else {
                $schemas{$sn} = $build_table->($t);
            }
        }

        # Keep only schemas reachable from $root_spec so unreachable ancestor
        # tables (which may own $queryable or other tables) do not trigger
        # ownership_contradiction in the retargeted document.
        my %reachable;
        my @bfs = ($root_spec);
        while ( my $cur = shift @bfs ) {
            my $assocs =
              ref( $cur->{associations} ) eq 'HASH' ? $cur->{associations} : {};
            for my $a ( values %$assocs ) {
                next unless ref($a) eq 'HASH';
                for my $ref_sn (
                    $a->{to},
                    (
                        ref( $a->{through} ) eq 'HASH'
                        ? $a->{through}{schema}
                        : ()
                    )
                  )
                {
                    next unless defined($ref_sn) && !ref($ref_sn);
                    next if $reachable{$ref_sn}++;
                    if ( $ref_sn eq $queryable ) {
                        my $copy = $build_table->($target_tbl);
                        $copy->{rows} = 'shared' if $owned_to_shared;
                        $schemas{$queryable} = $copy;
                    }
                    push @bfs, $schemas{$ref_sn} if exists $schemas{$ref_sn};
                }
            }
        }
        %schemas = map { exists( $schemas{$_} ) ? ( $_ => $schemas{$_} ) : () }
          keys %reachable;

        my %owned_turned_shared;
        if ($owned_to_shared) {

# Owned children under an owned target also become shared during retargeting
# so Check.pm does not reject shared-parent -> owned-child or owned-child -> tenant.
            $owned_turned_shared{source} = 1;
            my @queue = ($root_spec);
            my %visited;
            while ( my $cur = shift @queue ) {
                my $assocs =
                  ref( $cur->{associations} ) eq 'HASH'
                  ? $cur->{associations}
                  : {};
                for my $a ( values %$assocs ) {
                    next
                      unless ref($a) eq 'HASH'
                      && Selecto::Domain::V3::Decode::is_bool( $a->{owned} )
                      && ${ $a->{owned} };
                    my $child_sn = $a->{to} // next;
                    next if $visited{$child_sn}++;
                    my $child_tbl = $schemas{$child_sn} // next;
                    if ( !ref( $child_tbl->{rows} )
                        && ( $child_tbl->{rows} // '' ) eq 'owned' )
                    {
                        $child_tbl->{rows} = 'shared';
                        $owned_turned_shared{$child_sn} = 1;
                        push @queue, $child_tbl;
                    }
                }
            }
        }

        my %document = (
            schema_version => 3,
            name           => $domain->name,
            source         => $root_spec,
            ( keys(%schemas) ? ( schemas => \%schemas ) : () ),
            (
                ref( $v3_doc->{capabilities} ) eq 'HASH'
                  && keys %{ $v3_doc->{capabilities} }
                ? (
                    capabilities => Selecto::Domain::V3::Decode->copy(
                        $v3_doc->{capabilities}
                    )
                  )
                : ()
            ),
            (
                $domain->all_tenants
                  && ref( $root_spec->{rows} ) eq 'HASH' ? ( tenants => 'all' )
                : ()
            ),
        );

        my @nested_hidden;
        for my $hp (
            @{
                ref( $v3_doc->{hidden_paths} ) eq 'ARRAY'
                ? $v3_doc->{hidden_paths}
                : []
            }
          )
        {
            next
              unless defined($hp) && !ref($hp) && index( $hp, "$path." ) == 0;
            my $rel_path = substr( $hp, length($path) + 1 );
            if ( index( $rel_path, '.' ) < 0 ) {
                if (   ref( $root_spec->{columns} ) eq 'HASH'
                    && ref( $root_spec->{columns}{$rel_path} ) eq 'HASH' )
                {
                    $root_spec->{columns}{$rel_path}{hidden} = JSON::PP::true;
                }
            }
            else {
                push @nested_hidden, $rel_path;
            }
        }
        $document{hidden_paths} = \@nested_hidden if @nested_hidden;

        local $Selecto::Domain::DERIVED_TENANT_FAMILY = $domain->tenant_family;
        local $Selecto::Domain::V3::Check::RETARGET_OWNED_ROOT =
          $owned_to_shared ? \%owned_turned_shared : 0;
        my $parsed = Selecto::Domain->_parse_part( \%document );
        if ( $owned_to_shared && !$domain->all_tenants ) {
            $parsed = $parsed->_with_metadata( all_tenants => 0 );
        }
        my $caller_caps = $domain->caller_capabilities;
        if ( ref($caller_caps) eq 'ARRAY' && @$caller_caps ) {
            $parsed = $parsed->with_capabilities($caller_caps);
        }
        return $parsed;
    }

    my $fallback = Selecto::Domain->new(
        name  => $domain->name,
        table => $association->table,
        rows  => $association->target_shared ? 'shared'
        : (
            keys( %{ $association->target_scopes } )
            ? $association->target_scopes
            : 'shared'
        ),
        fields      => $association->fields,
        primary_key => $target->{primary_key},
    );
    my $caller_caps = $domain->caller_capabilities;
    if ( ref($caller_caps) eq 'ARRAY' && @$caller_caps ) {
        $fallback = $fallback->with_capabilities($caller_caps);
    }
    return $fallback;
}

# Keep root filters as the context, then reroot output intent. Used by the
# canonical Explorer after public-field/role admission on the original domain.
sub reroot_query {
    my ( $class, $domain, $query, $path ) = @_;
    $class->target( $domain, $path );
    my $out =
      $query->retarget($path)
      ->select( map { _reroot_expression( $_, $path ) }
          @{ $query->selections } );
    $out =
      $out->group_by( map { _reroot_expression( $_, $path ) }
          @{ $query->groups } )
      if @{ $query->groups };
    $out = $out->order_by( _reroot_expression( $_->[0], $path ), $_->[1] )
      for @{ $query->orders };
    $out =
      $out->_with_joined( map { _reroot_expression( $_, $path ) }
          @{ $query->_joined } )
      if @{ $query->_joined };
    return $out;
}

sub _reroot_expression {
    my ( $value, $path ) = @_;
    if ( blessed($value) && $value->isa('Selecto::Expression') ) {
        if ( $value->kind eq 'field' ) {
            my $field = $value->arguments->[0];
            Selecto::Error->throw( 'invalid_query',
                'field is outside the retarget target' )
              unless index( $field, "$path." ) == 0;
            my $out =
              Selecto::Expression->field( substr( $field, length($path) + 1 ) );
            return
              defined( $value->alias_name )
              ? $out->as( $value->alias_name )
              : $out;
        }
        if ( $value->kind eq 'exists' ) {
            my ( $association, @predicate ) = @{ $value->arguments };
            Selecto::Error->throw( 'invalid_query',
                'exists is outside the retarget target' )
              unless index( $association, "$path." ) == 0;
            return Selecto::Expression->exists(
                substr( $association, length($path) + 1 ), @predicate );
        }
        my $out = Selecto::Expression->new( $value->kind,
            map { _reroot_expression( $_, $path ) } @{ $value->arguments } );
        return
          defined( $value->alias_name ) ? $out->as( $value->alias_name ) : $out;
    }
    return [ map { _reroot_expression( $_, $path ) } @$value ]
      if ref($value) eq 'ARRAY';
    return {
        map { ( $_ => _reroot_expression( $value->{$_}, $path ) ) }
          keys %$value
      }
      if ref($value) eq 'HASH';
    return $value;
}

sub _contract_relation {
    my ( $domain, $target ) = @_;
    my $contract  = $domain->contract;
    my $queryable = $target->{association}->queryable;
    return undef
      unless ref($contract) eq 'HASH'
      && ref( $contract->{schemas} ) eq 'HASH'
      && defined($queryable);
    my $relation = $contract->{schemas}{$queryable};
    return ref($relation) eq 'HASH' ? $relation : undef;
}

sub _target_relation {
    my ( $domain, $path, $label, $code ) = @_;
    Selecto::Error->throw( $code, "$label requires an association path" )
      unless defined($path)
      && !ref($path)
      && "$path" =~ /\A[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*\z/;
    my $resolved    = $domain->resolve_association($path);
    my $association = $resolved->{association};
    if ( $domain->association_is_hidden($path) ) {
        Selecto::Error->throw(
            'hidden_association',
            "association $path is hidden",
            { association => "$path" },
        );
    }
    Selecto::Error->throw(
        'unsupported_feature',
        "$label: retarget targets must be table-backed relations",
        { path => "$path" },
    ) if defined $association->values;
    my $fields      = $association->fields;
    my $primary_key = $association->target_primary_key
      // ( exists( $fields->{id} ) ? 'id' : undef );
    Selecto::Error->throw(
        $code,
        "$label: the target relation must have a primary key of one field",
        { path => "$path" },
      )
      unless defined($primary_key)
      && !ref($primary_key)
      && exists( $fields->{$primary_key} );
    return {
        path        => "$path",
        association => $association,
        primary_key => $primary_key
    };
}

# The joins tree below $path, re-rooted at the target. Flat dotted keys win
# over nested entries, as they do when the original domain resolves a join.
sub _rerooted_joins {
    my ( $joins, $path ) = @_;
    my %rerooted;
    my $node = { joins => $joins };
    for my $segment ( split /\./, $path ) {
        $node =
          ref( $node->{joins} ) eq 'HASH' ? $node->{joins}{$segment} : undef;
        last unless ref($node) eq 'HASH';
    }
    %rerooted = %{ dclone( $node->{joins} ) }
      if ref($node) eq 'HASH' && ref( $node->{joins} ) eq 'HASH';
    for my $key ( grep { index( $_, "$path." ) == 0 } keys %$joins ) {
        my $child = substr( $key, length($path) + 1 );
        my $flat  = dclone( $joins->{$key} );
        $flat->{joins} //= $rerooted{$child}{joins}
          if ref($flat) eq 'HASH'
          && ref( $rerooted{$child} ) eq 'HASH'
          && defined $rerooted{$child}{joins};
        $rerooted{$child} = $flat;
    }
    return \%rerooted;
}

sub _fail {
    my ( $message, $details ) = @_;
    Selecto::Error->throw( 'invalid_domain', $message, $details // {} );
}

1;
