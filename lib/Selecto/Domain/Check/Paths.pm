package Selecto::Domain::Check::Paths;

use 5.034;
use strict;
use warnings;
use JSON::PP           ();
use List::Util          qw(first);
use Scalar::Util        qw(refaddr);
use Selecto::Domain     ();
use Selecto::Identifier ();

# Warnings about the tables that an authored domain leads to, and about keys that
# nothing reads. Joins go from a tenant's table to shared tables, never from a
# shared table to a tenant's. Only Selecto::Domain->check loads this module: it
# reads the document as written, refuses nothing and changes nothing.

my %CODE = map { ( $_ => 1 ) } qw(possible_tenant_field shared_to_tenant invalid_relationship_ownership
  invalid_tenant_field foreign_key_tenant_scope_undeclared unknown_domain_key);

# Whether a warning with this code is from here.
sub reports { return $CODE{ $_[1] } // 0 }

my $FULL_KEY =
    'Use a direct association from a tenant or owned parent. Match its whole primary key'
  . ' with owner_key, scope keys and tenant columns, or remove ownership.';

# The keys that the core or the Explorer, the API or the MCP server reads.
my %KNOWN = (
    column => _set(
        qw(type items storage label name description synonyms unit behavior format html_format
          text_case nullable internal hidden redacted selectable filterable sortable groupable
          aggregatable detail_selectable query_filterable computed write capability
          capability_target choice_source reference presentation options link identifier
          classification value_order aggregate_functions aggregates comparators operators
          default_aggregate default_grouping precision scale),
        # The query contract also reads these with a question mark.
        map { "$_?" } qw(selectable detail_selectable filterable query_filterable sortable
          groupable aggregatable)
    ),
    writes => _set(
        qw(version operations fields scope scopes relationships constraints transitions
          validations hooks row_revision host_bound_fields unique_keys)
    ),
    scope  => _set(qw(tenant may_leave shared)),
    tenant => _set(qw(field tenant_field required satisfied_by sources)),
    field  => _set(
        qw(type label insertable updatable required immutable write_once server_managed
          required_on forbidden_on rules normalize validators constraints default
          default_provider foreign_key)
    ),
    operation => _set(
        qw(enabled bulk require_filter returning expected_cardinality conflict_targets fields)
    ),
    relationship => _set(
        qw(enabled writable cardinality allowed_ops ownership domain child_key parent_key
          tenant_field strategy identity_fields client_identity delete_missing foreign_key required min_items
          max_items unique_by orphan_strategy cascade_delete cascade_update rules
          host_persisted path_id read write capabilities tenant_scope ordering conflict
          idempotency offline validation assurance output)
    ),
    constraints => _set(qw(foreign_keys optimistic_lock)),
    foreign_key => _set(qw(source references required where error_code)),
    reference   => _set(qw(relation field tenant_field)),
);

sub _set { return { map { ( $_ => 1 ) } @_ } }

# The findings of a plain document, as {code, path, reason, fix}.
sub findings {
    my ( $class, $document ) = @_;
    my $self = bless {
        findings => [], references => [], children => {},
        tables   => {}, owned      => {}, shared   => {},
        marked_shared => {}, unscoped => [],
        names => _set(qw(tenant_id org_id organization_id account_id company_id workspace_id)),
    }, $class;
    $self->_document( $document, [] );
    # Names and explicit shared declarations can come from a later domain.
    for my $table ( @{ $self->{unscoped} } ) {
        next if _same_table( $self->{marked_shared}, $table->{name} );
        for my $column ( keys %{ _hash( $table->{relation}{columns} ) } ) {
            next unless $self->{names}{$column};
            $self->_warn(
                'possible_tenant_field', [ @{ $table->{path} }, 'columns', $column ],
                ['This column looks like a tenant column.'],
                "Declare this column as the table's tenant_field or mark the table as shared."
            );
        }
    }
    for my $reference ( @{ $self->{references} } ) {
        my ( $from, $table, $column, $path ) = @$reference;
        my @known = _same_table( $self->{tables}, $table );
        next if @known && !_differs( $column, @known );
        $self->_warn(
            'invalid_tenant_field',
            $path,
            [
                'the foreign key from %s to %s names %s. Declare that tenant column on the referenced table.',
                $from, $table, $column
            ],
            "Declare \"tenant_field\": \"$column\" on every schema for $table."
              . ' Use tenant.field on a version 2 root.'
        );
    }

    # Without any tenant there is nobody whose rows a wrong owner could show.
    return $self->{tenants}
      ? $self->{findings}
      : [ grep { $_->{code} ne 'invalid_relationship_ownership' } @{ $self->{findings} } ];
}

sub _hash { return ref( $_[0] ) eq 'HASH' ? $_[0] : {} }

# A table or column name, or '' for anything else, such as an explicit false.
sub _name {
    my ($value) = @_;
    return defined($value)
      && !ref($value)
      && $value =~ /\A[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*\z/ ? "$value" : '';
}

# One long name in many findings must not make a small document a large report.
sub _short { return length( $_[0] ) > 512 ? substr( $_[0], 0, 511 ) . "\x{2026}" : $_[0] }

sub _warn {
    my ( $self, $code, $path, $reason, $fix ) = @_;
    my ( $format, @names ) = @$reason;
    push @{ $self->{findings} },
      { code => $code, path => $path, reason => sprintf( $format, map { _short($_) } @names ), fix => _short($fix) };
    return;
}

# An index of tables under the names that Selecto::Identifier::same_table takes
# for one table: orders may be sales.orders, but archive.orders is not. An entry
# keeps two tables at most, with different tenant columns: that is enough to
# tell that they differ, and a table with many schemas needs no comparison of
# each with each.
sub _add {
    my ( $index, $table ) = @_;
    return if $table->{name} eq '';
    my ( $schema, $bare ) = Selecto::Identifier::_table_words( $table->{name} );
    for my $key ( "$schema.$bare", "*.$bare" ) {
        my $known = $index->{$key} //= [];
        push @$known, $table
          if !@$known || @$known == 1 && $known->[0]{tenant} ne $table->{tenant};
    }
    return;
}

sub _same_table {
    my ( $index, $name ) = @_;
    my ( $schema, $bare ) = Selecto::Identifier::_table_words($name);
    return map { @{ $index->{"$_.$bare"} // [] } } $schema eq '' ? '*' : ( $schema, '' );
}

sub _differs {
    my ( $column, @tables ) = @_;
    return first { $_->{tenant} ne $column } @tables;
}

# Scope keys can also pair non-tenant columns. Only learn a join column
# when one end of the association pairs it with a declared tenant column.
sub _tenant_names {
    my ( $self, $table, $schemas ) = @_;
    my @fields = grep { defined && length } @{$table}{qw(tenant second)};
    push @{ $self->{unscoped} }, $table unless @fields;
    $self->{names}{$_} = 1 for @fields;

    for my $edge ( values %{ _hash( $table->{relation}{associations} ) } ) {
        next unless ref($edge) eq 'HASH';
        my $through = _hash( $edge->{through} );
        my $column  = _name( $through->{through_scope_key} );
        next if $column eq '';
        my $source = _name( $through->{source_scope_key} );
        my $target = $schemas->{ _name( $edge->{queryable} ) };
        $self->{names}{$column} = 1
          if ( grep { $_ eq $source } @fields )
          || ( $target && $target->{tenant} ne '' && $target->{tenant} eq _name( $through->{target_scope_key} ) );
    }
    return;
}

sub _document {
    my ( $self, $document, $at ) = @_;
    my $version2 = ( Selecto::Domain::Check->version($document) // 0 ) == 2;
    my $writes   = _hash( $document->{writes} );
    my $scope    = ref( $writes->{scope} ) eq 'HASH' ? $writes->{scope} : _hash( $writes->{scopes} );
    my $given    = _hash( $document->{schemas} );
    my ( %schemas, %local, $root );
    for my $place ( ['source'], map { [ 'schemas', $_ ] } sort keys %$given ) {
        my $relation = @$place == 1 ? $document->{source} : $given->{ $place->[1] };
        next unless ref($relation) eq 'HASH';
        my $table = {
            name     => _name( $relation->{source_table} ),
            tenant   => _name( $relation->{tenant_field} ),
            relation => $relation,
            path     => [ @$at, @$place ],
        };
        my @tenant_at = ( @{ $table->{path} }, 'tenant_field' );
        if ( @$place == 1 ) {
            $root = $table;
            my $tenant = _hash( $version2 ? $document->{tenant} : $scope->{tenant} );
            if ($version2) {
                $table->{tenant} = _name( $tenant->{field} );
                @tenant_at = ( @$at, 'tenant', 'field' );
            }

            # The second tenant column of a root, which only writes and joins use.
            $table->{second} =
              $version2 ? _name( $tenant->{write_field} ) : _name( $tenant->{field} ) || _name( $tenant->{tenant_field} );
        }
        else { $schemas{ $place->[1] } = $table }
        $self->{tenants} = 1 if $table->{tenant} ne '';
        $table->{label} = $table->{name} ne '' ? $table->{name} : $place->[-1];
        $self->_columns($table);
        if ( my $other = _differs( $table->{tenant}, _same_table( $self->{tables}, $table->{name} ) ) ) {
            $self->_warn(
                'invalid_tenant_field',
                \@tenant_at,
                [
                    '%s and %s at "%s" disagree about the tenant column. Make both definitions agree.',
                    $table->{name}, $other->{name}, join( '.', '$', @{ $other->{path} } )
                ],
                'Declare the same tenant column on both tables. Use tenant.field on a version 2 root and tenant_field elsewhere.'
            );
        }
        _add( $_, $table ) for $self->{tables}, \%local;
    }
    my $columns = _hash( $document->{columns} );
    $self->_unknown( $columns->{$_}, [ @$at, 'columns', $_ ], 'column' ) for sort keys %$columns;
    $self->_writes( $writes, [ @$at, 'writes' ] );
    $self->_tenant_names( $_, \%schemas ) for values %schemas;
    return unless $root;
    $self->_tenant_names( $root, \%schemas );
    _add( $self->{marked_shared}, $root ) if JSON::PP::is_bool( $scope->{shared} ) && $scope->{shared};

    my $keys = _hash( _hash( $writes->{constraints} )->{foreign_keys} );
    for my $key ( sort keys %$keys ) {
        my $reference = _hash( _hash( $keys->{$key} )->{references} );
        my $column    = _name( $reference->{tenant_field} );
        next if $column eq '';
        $self->{tenants} = 1;
        my $table = _name( $reference->{relation} );
        my $path  = [ @$at, qw(writes constraints foreign_keys), $key, qw(references tenant_field) ];
        if ( $table eq '' ) {
            $self->_warn(
                'invalid_tenant_field', $path,
                ['the tenant table of the foreign key is unknown.'],
                'Name the referenced table in references.relation and declare its tenant column.'
            );
            next;
        }
        push @{ $self->{references} }, [ $root->{label}, $table, $column, $path ];
    }
    $self->_walk( $document, $at, $root, \%schemas, \%local );

    my $relationships = _hash( $writes->{relationships} );
    my $associations  = _hash( $root->{relation}{associations} );
    for my $nested (
        ( map { [ $relationships->{$_}, 'writes', 'relationships', $_ ] } sort keys %$relationships ),
        ( map { [ _hash( $associations->{$_} )->{write}, 'source', 'associations', $_, 'write' ] } sort keys %$associations )
      )
    {
        my ( $setting, @place ) = @$nested;
        my $child = _hash($setting)->{domain};
        next unless ref($child) eq 'HASH';

        # A write relationship may have no association beside it to follow.
        $self->{children}{ refaddr $child } = 1
          if !$associations->{ $place[-1] }
          && _owned($setting)
          && ( $root->{tenant} ne '' || $self->{children}{ refaddr $document } )
          && _whole_key( $root, $setting->{parent_key} );
        $self->_document( $child, [ @$at, @place, 'domain' ] );
    }
    return;
}

# Follow every association from the root, used by a join or not. One schema may be
# reached as a child of its parent and as shared data, so a step is a table, that
# mark, and the domain whose write relationships speak of the table, if one does.
sub _walk {
    my ( $self, $document, $at, $root, $schemas, $local ) = @_;
    my $child = $root->{tenant} eq '' && $self->{children}{ refaddr $document };
    $self->_belongs( $root->{path}, $root, $root, $child ) if $root->{tenant} eq '';
    $self->_members( $document, $at, $root, $schemas ) if $root->{tenant} eq '' && !$child;
    my ( %seen, @steps );
    my $visit = sub {
        my ( $table, $child, $domain, $route ) = @_;
        push @steps, [@_]
          unless $seen{ join ' ', refaddr($table), $child ? 1 : 0, $domain ? refaddr($domain) : 0 }++;
    };
    $visit->( $root, $child, $document, '' );
    while ( my $step = shift @steps ) {
        my ( $from, $child, $domain, $before ) = @$step;
        my $shared       = $from->{tenant} eq '' && !$child;
        my $associations = _hash( $from->{relation}{associations} );
        my $links        = $shared ? {} : _owned_links( $from, $domain, $schemas );
        for my $name ( sort keys %$associations ) {
            my $association = _hash( $associations->{$name} );
            my $path        = [ @{ $from->{path} }, 'associations', $name ];
            my $route       = _short( $before eq '' ? $name : "$before.$name" );
            my ( $left, $left_shared ) = ( $from->{label}, $shared );

            my $bridge = _name( _hash( $association->{through} )->{table} );
            if ( $bridge ne '' ) {
                my @known  = _same_table( $local, $bridge );
                my $tenant = _differs( '', @known );
                my $unsure = !@known || _differs( $known[0]{tenant}, @known );
                my $place  = [ @$path, 'through', 'table' ];
                $self->_warn(
                    'foreign_key_tenant_scope_undeclared', $place,
                    [ 'the join from %s uses %s without a consistent table definition.', $from->{label}, $bridge ],
                    'Add a schema for the join table and declare its tenant_field if it has one.'
                ) if $unsure;
                $self->_shared_step( $place, $route, $from->{label}, $bridge ) if $shared && $tenant;
                ( $left, $left_shared ) = ( $bridge, !$tenant || $unsure );

                # A row's own children may be its join table: a line of the order
                # links it to a tag. The next table is still judged as for any join table.
                $self->_belongs( $place, $from, { name => $bridge, label => $bridge, tenant => '' }, 0 )
                  if $left_shared
                  && ( $unsure || !$links->{ _bridge_key( $bridge, $association ) } );
            }

            my $target = $association->{queryable};
            my $to     = defined($target) && !ref($target) ? $schemas->{$target} : undef;
            next unless $to;    # The loader refuses an unknown queryable.
            $self->_shared_step( $path, $route, $left, $to->{label} )
              if $left_shared
              && _is_tenants($to);

            my @writes = _write_settings( $domain, $name, $association, $to );
            my $owned  = grep { _owned($_) } $association, @writes;
            my $valid = $owned && !$shared && _matches_whole_key( $from, $to, $association );
            $self->_warn( 'invalid_relationship_ownership', $path,
                [ '%s cannot own %s on this path.', $from->{label}, $to->{label} ], $FULL_KEY )
              if $owned && !$valid;
            my $is_child = $valid && $to->{tenant} eq '';
            $self->_belongs( $path, $from, $to, $is_child ) if $to->{tenant} eq '';

            # A nested domain speaks of this table only if it starts on it.
            my @nested = grep { ref($_) eq 'HASH' } map { $_->{domain} } @writes;
            $self->{children}{ refaddr $_ } = 1 for $is_child ? @nested : ();
            @nested = grep { _is_table( $to, _hash( $_->{source} )->{source_table} ) } @nested;
            $visit->( $to, $is_child, $_, $route ) for @nested ? @nested : undef;
        }
    }
    return;
}

# A tenant column that the table does not list is an error already.
sub _is_tenants {
    my ($table) = @_;
    return $table->{tenant} ne '' && defined _hash( $table->{relation}{columns} )->{ $table->{tenant} };
}

# A query member reads a schema beside a shared root, without an association.
sub _members {
    my ( $self, $document, $at, $root, $schemas ) = @_;
    my $members = _hash( $document->{query_members} );
    for my $group (qw(ctes laterals subqueries)) {
        my $entries = _hash( $members->{$group} );
        for my $name ( sort keys %$entries ) {
            my $source = _hash( $entries->{$name} )->{source};
            my $table  = defined($source) && !ref($source) ? $schemas->{$source} : undef;
            next unless $table && _is_tenants($table);
            $self->_shared_step( [ @$at, 'query_members', $group, $name, 'source' ],
                $name, $root->{label}, $table->{label} );
        }
    }
    return;
}

# The owned children of a table, by their names and the columns that join them.
sub _owned_links {
    my ( $from, $domain, $schemas ) = @_;
    my %links;
    my $associations = _hash( $from->{relation}{associations} );
    for my $name ( keys %$associations ) {
        my $edge   = _hash( $associations->{$name} );
        my $target = $edge->{queryable};
        my $to     = defined($target) && !ref($target) ? $schemas->{$target} : undef;
        next unless $to && $to->{tenant} eq '' && _name( $edge->{related_key} ) ne '';
        next unless grep { _owned($_) } $edge, _write_settings( $domain, $name, $edge, $to );
        next unless _matches_whole_key( $from, $to, $edge );
        $links{ _link_key( $to->{name}, map { $edge->{$_} } qw(owner_key related_key source_scope_key target_scope_key) ) } = 1;
    }
    return \%links;
}

sub _bridge_key {
    my ( $table, $edge ) = @_;
    my $through = _hash( $edge->{through} );
    return _link_key( $table, $edge->{owner_key},
        map { $through->{$_} } qw(owner_key source_scope_key through_scope_key) );
}

# The callers copy the values: a hash slice as an argument adds its keys to the document.
sub _link_key {
    my ( $table, @columns ) = @_;
    return join ' ', lc $table, map { _name($_) } @columns;
}

# What a domain says about writing the association $name of its root. In a nested
# domain the same name can stand for a different child.
sub _write_settings {
    my ( $domain, $name, $edge, $to ) = @_;
    return unless $domain;
    my $own = _hash( _hash( $domain->{source} )->{associations} )->{$name};
    if ( ref($own) eq 'HASH' && $own != $edge ) {
        my $target = $own->{queryable};
        my $schema = defined($target) && !ref($target) ? _hash( $domain->{schemas} )->{$target} : undef;
        return unless _is_table( $to, _hash($schema)->{source_table} );
        return if grep { _name( $own->{$_} ) ne _name( $edge->{$_} ) } qw(owner_key related_key);
    }
    my $declared = _hash( _hash( $domain->{writes} )->{relationships} )->{$name};
    my $beside   = _hash($own)->{write};
    return grep { ref($_) eq 'HASH' } $declared, $beside;
}

sub _is_table {
    my ( $table, $name ) = @_;
    return $table->{name} ne '' && lc $table->{name} eq lc _name($name);
}

sub _owned {
    return ( Selecto::Domain::_ownership( _hash( $_[0] )->{ownership} ) // '' ) eq 'composition';
}

# Whether each row at the end of the association belongs to one row of its parent.
sub _matches_whole_key {
    my ( $from, $to, $association ) = @_;
    return 0 if ref( $association->{through} ) eq 'HASH';
    my $columns = _hash( $to->{relation}{columns} );
    my @pairs;
    push @pairs, $association->{source_scope_key}
      if defined $columns->{ _name( $association->{target_scope_key} ) };
    push @pairs, ( $from->{second} // '' ) eq $to->{tenant} ? $from->{second} : $from->{tenant}
      if $to->{tenant} ne '' && defined $columns->{ $to->{tenant} };
    return _whole_key( $from, $association->{owner_key}, @pairs );
}

sub _whole_key {
    my ( $table, @columns ) = @_;
    return Selecto::Domain::_whole_key( $table->{relation}{primary_key} // 'id', @columns );
}

# A table cannot belong to a parent in one place and be shared in another.
sub _belongs {
    my ( $self, $path, $from, $to, $child ) = @_;
    return if $to->{name} eq '';
    my ( $same, $opposite ) = @{$self}{ $child ? qw(owned shared) : qw(shared owned) };
    $self->_warn(
        'invalid_relationship_ownership', $path,
        [ 'the path from %s to %s treats the same table as both owned and shared.', $from->{label}, $to->{label} ],
        'Declare ownership consistently or remove the shared path.'
    ) if _same_table( $opposite, $to->{name} );
    _add( $same, $to );
    return;
}

sub _shared_step {
    my ( $self, $path, $route, $from, $to ) = @_;
    $self->_warn(
        'shared_to_tenant', $path,
        [
            'path "%s" leads from shared table %s to tenant table %s. Start from %s, declare the tenant column of %s, or declare it owned if it belongs to its parent.',
            $route, $from, $to, $to, $from
        ],
        'Use tenant.field on a version 2 root, tenant_field on a schema, or "ownership": "owned" on a direct parent association.'
    );
    return;
}

sub _unknown {
    my ( $self, $value, $path, $kind ) = @_;
    $self->_warn( 'unknown_domain_key', [ @$path, $_ ],
        ['Selecto does not read this key.'], 'Correct the spelling or remove the key.' )
      for grep { !$KNOWN{$kind}{$_} } sort keys %{ _hash($value) };
    return;
}

sub _columns {
    my ( $self, $table ) = @_;
    my ( $columns, $associations ) = map { _hash( $table->{relation}{$_} ) } qw(columns associations);
    for my $name ( sort keys %$columns ) {
        my $path = [ @{ $table->{path} }, 'columns', $name ];
        $self->_unknown( $columns->{$name}, $path, 'column' );
        $self->_unknown( _hash( $columns->{$name} )->{write}, [ @$path, 'write' ], 'field' );
    }
    $self->_unknown( _hash( $associations->{$_} )->{write},
        [ @{ $table->{path} }, 'associations', $_, 'write' ], 'relationship' )
      for sort keys %$associations;
    return;
}

sub _writes {
    my ( $self, $writes, $at ) = @_;
    $self->_unknown( $writes, $at, 'writes' );
    for my $name (qw(scope scopes)) {
        my $scope = _hash( $writes->{$name} );
        $self->_unknown( $scope,           [ @$at, $name ],           'scope' );
        $self->_unknown( $scope->{tenant}, [ @$at, $name, 'tenant' ], 'tenant' );
    }
    for my $group ( [ fields => 'field' ], [ operations => 'operation' ], [ relationships => 'relationship' ] ) {
        my ( $section, $kind ) = @$group;
        my $entries = _hash( $writes->{$section} );
        $self->_unknown( $entries->{$_}, [ @$at, $section, $_ ], $kind ) for sort keys %$entries;
    }
    my $constraints = _hash( $writes->{constraints} );
    $self->_unknown( $constraints, [ @$at, 'constraints' ], 'constraints' );
    my $keys = _hash( $constraints->{foreign_keys} );
    for my $key ( sort keys %$keys ) {
        my $path = [ @$at, 'constraints', 'foreign_keys', $key ];
        $self->_unknown( $keys->{$key}, $path, 'foreign_key' );
        $self->_unknown( _hash( $keys->{$key} )->{references}, [ @$path, 'references' ], 'reference' );
    }
    return;
}

1;
