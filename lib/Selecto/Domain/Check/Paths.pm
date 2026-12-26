package Selecto::Domain::Check::Paths;

use 5.034;
use strict;
use warnings;
use B                      ();
use JSON::PP               ();
use List::Util             qw(first);
use Scalar::Util           qw(refaddr);
use Selecto::Domain        ();
use Selecto::Domain::Check ();
use Selecto::Error         ();
use Selecto::Identifier    ();

# What is wrong with the tables that an authored domain leads to, and the keys that
# nothing reads. Joins go from a tenant's table to shared tables, never from a
# shared table to a tenant's. Loading refuses the findings that are marked as
# refused; Selecto::Domain->check reports these as errors and the others as
# warnings. The document is read as written and never changed.

my %CODE = map { ( $_ => 1 ) } qw(possible_tenant_field shared_to_tenant invalid_relationship_ownership
  invalid_tenant_field foreign_key_tenant_scope_undeclared unknown_domain_key
  invalid_expected_cardinality invalid_relationship_bounds conflicting_write_scope
  owner_key_compare_undeclared owner_key_types_differ tenant_undeclared);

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
        # Selecto writes this on the column that it derives for an action.
        'action_prerequisites',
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
          idempotency offline validation assurance output max_rows)
    ),
    constraints => _set(qw(foreign_keys optimistic_lock)),
    foreign_key => _set(qw(source references required where error_code)),
    reference   => _set(qw(relation field tenant_field)),
);

my %THROUGH = %{ _set(
    qw(table owner_key related_key source_scope_key through_scope_key target_scope_key where target_key_cast)
) };

# Keys of write settings that another runtime reads and Perl does not. A domain with
# one loads, so that it loads everywhere, and the check says that it does nothing here.
my %ELSEWHERE = (
    writes       => _set('audit'),
    field        => _set(qw(coercion document_actions returning)),
    relationship => _set(
        qw(allowed_strategies child_identity delete_policy physical_provenance
          relationships strategies table target)
    ),
);

sub _set { return { map { ( $_ => 1 ) } @_ } }

my %FIRST = ( invalid_domain => 0, shared_to_tenant => 1 );

# Refuses a domain that is not safe to load, with everything that is wrong in the
# details. A path between tenants comes first, since the others often follow from
# it. $place gives the path that the caller wrote, where that is not the document's.
sub refuse {
    my ( $class, $document, $place, %options ) = @_;
    my @refused = grep { $_->{refused} } @{ $class->findings( $document, keys => 0, %options ) } or return;
    @refused = map {
        my %finding = %$_;
        delete @finding{qw(refused always)};
        $finding{path} = $place->( $finding{path} ) if $place;
        \%finding;
      } sort { ( $FIRST{ $a->{code} } // 2 ) <=> ( $FIRST{ $b->{code} } // 2 ) } @refused;
    my $first = $refused[0];
    return Selecto::Error->throw(
        $first->{code},
        join( '.', @{ $first->{path} } ) . ": $first->{reason} $first->{fix}",
        { path => $first->{path}, errors => \@refused }
    );
}

# The findings of a plain document, as {code, path, reason, fix, refused}. The
# advice about unknown keys is only for the check: loading leaves it out.
sub findings {
    my ( $class, $document, %options ) = @_;
    my $self = bless {
        findings => [], references => [], children => {},
        tables   => {}, owned      => {}, shared   => {}, keys => $options{keys} // 1,
        marked_shared => {}, unscoped => [], text => $options{text},
        names => _set(qw(tenant_id org_id organization_id account_id company_id workspace_id)),
    }, $class;
    $self->_document( $document, [] );
    ${ $options{tenants} } = $self->{tenants} ? 1 : 0 if $options{tenants};
    for my $table ( @{ $self->{all_tenants} } ) {
        next unless _same_table( $self->{owned}, $table->{name} );
        $self->_refuse(
            'invalid_tenant_field', [ @{ $table->{path} }, 'tenant_field' ],
            [ '"tenant_field": false says that all tenants share %s, but the domain says that its rows belong to a parent.', $table->{label} ],
            'Remove the tenant_field here, or the ownership.'
        );
    }

    # Names and explicit shared declarations can come from a later domain.
    my $said = {};
    for my $table ( @{ $self->{unscoped} } ) {
        next if _same_table( $self->{marked_shared}, $table->{name} );
        for my $column ( keys %{ _hash( $table->{relation}{columns} ) } ) {
            next unless $self->{names}{$column};
            $self->_warn(
                'possible_tenant_field', [ @{ $table->{path} }, 'columns', $column ],
                ['This column looks like a tenant column.'],
                "Declare this column as the table's tenant_field or mark the table as shared."
            );
            _add( $said, $table );
        }
    }
    $self->_undeclared($said) if $self->{keys};
    for my $unlisted ( @{ $self->{unlisted} } ) {
        my ( $table, $path ) = @$unlisted;
        $self->_refuse(
            'invalid_tenant_field', $path,
            [ '%s does not list its tenant column %s.', $table->{label}, $table->{tenant} ],
            'List the column in the fields and columns of the table.'
        );
    }
    for my $reference ( @{ $self->{references} } ) {
        my ( $from, $table, $column, $path ) = @$reference;
        my @known = _same_table( $self->{tables}, $table );
        next if @known && !_differs( $column, @known );

        # Declared nowhere, or left out by a definition, which would then read the table
        # for every tenant. A table with two tenant columns may be named by the other.
        my $report = !@known || grep( { $_->{tenant} eq '' } @known ) ? '_refuse' : '_warn';
        $self->$report(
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

    # Without any tenant there is nobody whose rows a wrong owner or a join table
    # could show.
    return $self->{findings} if $self->{tenants};
    my @findings = grep { $_->{always} || $_->{code} ne 'invalid_relationship_ownership' } @{ $self->{findings} };
    $_->{refused} = 0 for grep { !$_->{always} } @findings;
    return \@findings;
}

sub _hash { return ref( $_[0] ) eq 'HASH' ? $_[0] : {} }

# A table or column name, or '' for anything else.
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
      { code => $code, path => $path, reason => sprintf( $format, map { _short($_) } @names ), fix => _short($fix), refused => 0 };
    return;
}

# What is unsafe or unclear: such a domain does not load.
sub _refuse {
    my ( $self, @finding ) = @_;
    $self->_warn(@finding);
    $self->{findings}[-1]{refused} = 1;
    return;
}

# What is unclear in a domain without any tenant too.
sub _refuse_always {
    my ( $self, @finding ) = @_;
    $self->_refuse(@finding);
    $self->{findings}[-1]{always} = 1;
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

# Whether a joined table says with "tenant_field": false that all tenants share it. What
# that means for the table that a domain starts on is not decided, so it is refused there.
sub _all_tenants {
    my ( $table, $place ) = @_;
    my $field = $table->{relation}{tenant_field};
    return @$place == 2 && JSON::PP::is_bool($field) && !$field;
}

# Lists each table that a tenant's rows lead to and that does not say whose rows it
# holds. It counts as shared, which may be wrong.
sub _undeclared {
    my ( $self, $said ) = @_;
    my $order = sub { join "\0", @{ $_[0]{path} } };
    for my $table ( sort { $order->($a) cmp $order->($b) } @{ $self->{reached} } ) {
        next if $table->{name} eq '' || grep { defined $table->{relation}{$_} } qw(values tenant_field);
        next if grep { _same_table( $_, $table->{name} ) } $said, @{$self}{qw(marked_shared owned)};
        next if _differs( '', _same_table( $self->{tables}, $table->{name} ) );
        $self->_warn(
            'tenant_undeclared', $table->{path},
            [ 'the domain does not say whose rows %s holds, so it counts as shared by all tenants.', $table->{label} ],
            'Write its tenant column in tenant_field, or "tenant_field": false if all tenants share it.'
              . ' If each row belongs to its parent, write "ownership": "owned" on the association.'
        );
        _add( $said, $table );
    }
    return;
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

# The columns by which a table owns rows, in {held} with the names of the two tables.
my @KEYS = qw(owner_key related_key source_scope_key target_scope_key);

sub _document {
    my ( $self, $document, $at ) = @_;
    my $version2 = ( Selecto::Domain::Check->version($document) // 0 ) == 2;
    my $writes   = _hash( $document->{writes} );
    my $scope    = ref( $writes->{scope} ) eq 'HASH' ? $writes->{scope} : _hash( $writes->{scopes} );
    my $given    = _hash( $document->{schemas} );
    my ( %schemas, %local, $root );

    # An association to a table that does not list its tenant column is refused itself.
    my %joined = map { ( _name( _hash($_)->{queryable} ) => 1 ) }
      map { values %{ _hash( _hash($_)->{associations} ) } } $document->{source}, values %$given;
    for my $place ( ['source'], map { [ 'schemas', $_ ] } sort keys %$given ) {
        my $relation = @$place == 1 ? $document->{source} : $given->{ $place->[1] };
        next unless ref($relation) eq 'HASH';

        # Version 2 has no fields, and its own error says so.
        $relation = { %$relation, fields => undef } if $version2;
        my $table = {
            name     => _name( $relation->{source_table} ),
            tenant   => _name( $relation->{tenant_field} ),
            relation => $relation,
            path     => [ @$at, @$place ],
        };
        my @tenant_at = ( @{ $table->{path} }, 'tenant_field' );
        $self->_refuse_always(
            'invalid_tenant_field', \@tenant_at,
            [ 'the tenant_field of %s names no column.', $table->{name} || $place->[-1] ],
            @$place == 1
            ? 'Write the name of the tenant column, or remove the key if all tenants share the table.'
            : 'Write the name of the tenant column, or false if all tenants share the table.'
        ) if defined $relation->{tenant_field} && _name( $relation->{tenant_field} ) eq '' && !_all_tenants( $table, $place );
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
        if ( _all_tenants( $table, $place ) ) {
            push @{ $self->{all_tenants} }, $table;
            _add( $self->{marked_shared}, $table );
        }
        $self->_columns($table);
        $self->_steps( $table, $given );
        push @{ $self->{unlisted} }, [ $table, \@tenant_at ]
          unless _lists_tenant($table) || @$place == 2 && $joined{ $place->[1] };
        if ( my $other = _differs( $table->{tenant}, _same_table( $self->{tables}, $table->{name} ) ) ) {
            $self->_refuse(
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
    if ( $self->{keys} ) {
        my $columns = _hash( $document->{columns} );
        $self->_unknown( $columns->{$_}, [ @$at, 'columns', $_ ], 'column' ) for sort keys %$columns;
    }
    $self->_writes( $writes, [ @$at, 'writes' ] );
    $self->_refuse_always(
        'conflicting_write_scope',
        [ @$at, qw(writes scopes) ],
        ['tenant and writes.scopes.tenant both limit the writes of the domain.'],
        'Keep tenant and remove writes.scopes.tenant.'
    ) if $version2 && !defined $writes->{scope} && defined _hash( $writes->{scopes} )->{tenant} && defined $document->{tenant};
    $self->_refuse_always(
        'conflicting_write_scope',
        [ @$at, qw(writes scopes) ],
        ['writes.scope and writes.scopes both limit the writes of the domain.'],
        'Keep writes.scope and remove writes.scopes.'
    ) if defined $writes->{scope} && defined $writes->{scopes};
    $self->_tenant_names( $_, \%schemas ) for $self->{keys} ? values %schemas : ();
    return unless $root;
    $self->_tenant_names( $root, \%schemas ) if $self->{keys};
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
            $self->_refuse(
                'invalid_tenant_field', $path,
                ['the tenant table of the foreign key is unknown.'],
                'Name the referenced table in references.relation and declare its tenant column.'
            );
            next;
        }
        push @{ $self->{references} }, [ $root->{label}, $table, $column, $path ];
    }
    $self->_walk( $document, $at, $root, \%schemas, \%local );
    $self->_key_compare($_) for $root, map { $schemas{$_} } sort keys %schemas;

    my $relationships = _hash( $writes->{relationships} );
    my $associations  = _hash( $root->{relation}{associations} );
    for my $nested (
        ( map { [ $relationships->{$_}, 'writes', 'relationships', $_ ] } sort keys %$relationships ),
        ( map { [ _hash( $associations->{$_} )->{write}, 'source', 'associations', $_, 'write' ] } sort keys %$associations )
      )
    {
        my ( $setting, @place ) = @$nested;
        my $name  = $place[-1] eq 'write' ? $place[-2] : $place[-1];
        my $limit = $root->{tenant} ne '' || $self->{children}{ refaddr $document };
        $self->_says_whose( $name, $associations, $setting, [ @$at, @place ] );
        $self->_link_table( $name, $setting, $schemas{ _name( _hash( $associations->{$name} )->{queryable} ) },
            $limit, [ @$at, @place ] );
        my $child = _hash($setting)->{domain};
        next unless ref($child) eq 'HASH';

        # A write relationship may have no association beside it to follow.
        if ( !$associations->{ $place[-1] }
            && _owned($setting)
            && ( $root->{tenant} ne '' || $self->{children}{ refaddr $document } )
            && _whole_key( $root, $setting->{parent_key} ) )
        {
            $self->{children}{ refaddr $child } = 1;
            my $source = _hash( $child->{source} );
            my $two    = ( Selecto::Domain::Check->version($child) // 0 ) == 2;
            if ( _name( $two ? _hash( $child->{tenant} )->{field} : $source->{tenant_field} ) eq '' ) {
                my $name = _name( $source->{source_table} );
                my $keys = { owner_key => $setting->{parent_key}, related_key => $setting->{child_key} };
                $self->_owner_key( [ @$at, @place ], $root, { label => $name, relation => $source }, $keys );
                $self->{held}{ _link_key( "$root->{name} $name", map { $keys->{$_} } @KEYS ) } = 1;
            }
        }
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
    my $limited = $root->{tenant} ne '' || $child;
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
                $self->_refuse(
                    'foreign_key_tenant_scope_undeclared', $place,
                    [ 'the join from %s uses %s without a consistent table definition.', $from->{label}, $bridge ],
                    'Add a schema for the join table and declare its tenant_field if it has one.'
                ) if $unsure;
                $self->_shared_step( $place, $route, $from->{label}, $bridge ) if $shared && $tenant;

                # Rows that the parent owns, joined by the same columns, are the parent's here
                # too: a line of the order leads to its item. Any others are shared.
                $left        = $bridge;
                $left_shared = $unsure || !$tenant && !$links->{ _bridge_key( $bridge, $association ) };
                $self->_belongs( $place, $from, { name => $bridge, label => $bridge, tenant => '' }, 0 )
                  if $left_shared;
                push @{ $self->{reached} }, $known[0] if $limited && $left_shared && !$unsure && !$tenant;
            }

            my $target = $association->{queryable};
            my $to     = defined($target) && !ref($target) ? $schemas->{$target} : undef;
            next unless $to;    # The loader refuses an unknown queryable.
            $self->_shared_step( $path, $route, $left, $to->{label} )
              if $left_shared
              && _is_tenants($to);

            my @writes = _write_settings( $domain, $name, $association, $to );
            my $owned  = grep { _owned($_) } $association, @writes;
            $self->{written}{ refaddr $association } = 1 if $owned;
            my $valid = $owned && !$shared && _matches_whole_key( $from, $to, $association );
            $self->_refuse( 'invalid_relationship_ownership', $path,
                [ '%s cannot own %s on this path.', $from->{label}, $to->{label} ], $FULL_KEY )
              if $owned && !$valid;
            my $is_child = $valid && $to->{tenant} eq '';
            if ($is_child) {
                $self->_owner_key( $path, $from, $to, $association );
                $self->{held}{ _link_key( "$from->{name} $to->{name}", map { $association->{$_} } @KEYS ) } = 1;
            }

            # A step back over the columns of the ownership leads to the owner of the row.
            elsif ( $child && $to->{tenant} eq '' && ref( $association->{through} ) ne 'HASH' ) {
                $is_child = $self->{held}{ _link_key( "$to->{name} $from->{name}", map { $association->{$_} } @KEYS[ 1, 0, 3, 2 ] ) };
            }
            $self->_belongs( $path, $from, $to, $is_child ) if $to->{tenant} eq '';
            push @{ $self->{reached} }, $to if $limited && !$owned && !$is_child && $to->{tenant} eq '';

            # A nested domain speaks of this table only if it starts on it.
            my @nested = grep { ref($_) eq 'HASH' } map { $_->{domain} } @writes;
            $self->{children}{ refaddr $_ } = 1 for $is_child ? @nested : ();
            @nested = grep { _is_table( $to, _hash( $_->{source} )->{source_table} ) } @nested;
            $visit->( $to, $is_child, $_, $route ) for @nested ? @nested : undef;
        }
    }
    return;
}

# The declared types whose values are the same in every column of the type, and first the
# integers, which are of one kind. Any other type is a text, or may be one. The lists are
# the same in every runtime.
my $INTEGERS = _set( split /,/,
    'id,integer,int,int2,int4,int8,bigint,smallint,tinyint,mediumint,serial,bigserial,smallserial' );
my $PLAIN_KEY_TYPES = _set( split /,/,
    'decimal,numeric,number,float,float4,float8,double,double precision,real,money,boolean,bool,bit,'
      . 'date,time,timetz,time_usec,datetime,timestamp,timestamptz,timestamp with time zone,timestamp without time zone,'
      . 'time with time zone,time without time zone,year,interval,naive_datetime,naive_datetime_usec,utc_datetime,'
      . 'utc_datetime_usec,epoch_datetime,json,jsonb,map,object,array,binary,varbinary,bytes,bytea,blob,tinyblob,'
      . 'mediumblob,longblob,uuid,binary_id,uniqueidentifier' );

# All integers are of one kind and so are all texts; any other type is its own.
sub _key_kind {
    my ( $table, $column ) = @_;
    my $type = _hash( _hash( $table->{relation}{columns} )->{$column} )->{type};
    return 'text' unless defined $type;
    return 'other' if ref $type;
    my $name = lc $type;
    $name =~ s/\s+(?:unsigned|zerofill)\b//g;
    $name =~ s/\s+(?:character\s+set|charset|collate)\s.*\z//s;
    $name =~ s/\s*\(.*\z//s;
    $name = join ' ', split ' ', $name;
    return 'integer' if $INTEGERS->{$name};
    return $PLAIN_KEY_TYPES->{$name} ? $name : 'text';
}

# Owned rows without a tenant column are their parent's by the key alone: a column that
# takes a for A gives a row to the parents of two tenants.
sub _owner_key {
    my ( $self, $path, $from, $to, $association ) = @_;
    my $text;
    for my $pair ( [qw(owner_key related_key)], [qw(source_scope_key target_scope_key)] ) {
        my ( $owner, $related ) = map { _name( $association->{$_} ) } @$pair;
        next if $owner eq '' || $related eq '';
        my $one = _key_kind( $from, $owner );
        if ( $one ne _key_kind( $to, $related ) ) {
            $self->_refuse(
                'owner_key_types_differ', $path,
                [ '%s.%s and %s.%s say whose the rows are, and they are not of one kind.', $from->{label}, $owner, $to->{label}, $related ],
                'Give both columns the same type, or declare tenant_field on the owned rows.'
            );
            return;
        }
        $text ||= $one eq 'text';
    }
    $self->_refuse(
        'owner_key_compare_undeclared', $path,
        [ 'only a text key says whose the rows of %s are, and the domain does not say how its two columns compare.', $to->{label} ],
        'Write "key_compare": "same" on the association if both columns compare text in the same way, or declare tenant_field on the owned rows. A write relationship without an association needs one of its name for that.'
    ) if $text && !exists $association->{key_compare};    # Another word is refused already.
    return;
}

# Refuses a key_compare that says nothing: another word than "same", or on an association
# that owns no rows.
sub _key_compare {
    my ( $self, $table ) = @_;
    my $associations = _hash( $table->{relation}{associations} );
    for my $name ( sort keys %$associations ) {
        my $edge = _hash( $associations->{$name} );
        next unless exists $edge->{key_compare};
        my $word = $edge->{key_compare};
        next
          if defined($word) && !ref($word) && $word eq 'same'
          && !defined $edge->{through}
          && ( _owned($edge) || $self->{written}{ refaddr $edge } );
        $self->_refuse_always(
            'invalid_domain', [ @{ $table->{path} }, 'associations', $name, 'key_compare' ],
            [ 'the key_compare of %s is not "same", or the association owns no rows.', $name ],
            'Write "key_compare": "same" on an association with "ownership": "owned", or remove the key.'
        );
    }
    return;
}

# The settings of the joins of a table, and the tables that they lead to.
sub _steps {
    my ( $self, $table, $schemas ) = @_;
    my $associations = _hash( $table->{relation}{associations} );
    for my $name ( sort keys %$associations ) {
        my $through = _hash( _hash( $associations->{$name} )->{through} );
        for my $key ( grep { !$THROUGH{$_} } sort keys %$through ) {
            $self->_refuse_always(
                'unknown_domain_key',
                [ @{ $table->{path} }, 'associations', $name, 'through', $key ],
                ['this key of a join table is not known.'],
                'Correct the spelling or remove the key.'
            );
        }
        my $target   = _name( _hash( $associations->{$name} )->{queryable} );
        my $relation = _hash( $schemas->{$target} );
        my $tenant   = _name( $relation->{tenant_field} );
        next if _lists_tenant( { tenant => $tenant, relation => $relation } );
        $self->_refuse(
            'foreign_key_tenant_scope_undeclared',
            [ @{ $table->{path} }, 'associations', $name ],
            [ '%s does not list its tenant column %s.', $target, $tenant ],
            'List the column in the fields and columns of that table.'
        );
    }
    return;
}

# Whether a table that names its tenant column also lists it.
sub _lists_tenant {
    my ($table) = @_;
    my ( $tenant, $relation ) = @{$table}{qw(tenant relation)};
    return 1 if $tenant eq '';
    my $fields = $relation->{fields};
    return defined _hash( $relation->{columns} )->{$tenant}
      && ( ref($fields) ne 'ARRAY' || grep { defined && $_ eq $tenant } @$fields );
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

# What a write relationship may say about its rows, in the words of every runtime.
my %LINK_WORD     = map { ( $_ => 1 ) } qw(join_only join_association);
my %RELATION_WORD = (
    %LINK_WORD,
    map { ( $_ => 1 ) } qw(owned composition shared_reference shared_association derived deferred)
);

# A write relationship says whose rows it writes, or its association does.
sub _says_whose {
    my ( $self, $name, $associations, $setting, $path ) = @_;
    return unless ref($setting) eq 'HASH';
    my $word = $setting->{ownership};
    return if defined($word) && $RELATION_WORD{$word};
    my $said = exists $setting->{ownership};
    return if !$said && _owned( $associations->{$name} );

    # An unknown word has no meaning, with tenants or without.
    my $refuse = $said ? '_refuse_always' : '_refuse';
    $self->$refuse(
        'invalid_relationship_ownership', $path,
        [ 'the write relationship %s does not say whose rows it writes.', $name ],
        'Add "ownership": "owned" if each row belongs to its parent, "join_only" for the rows of a join table, or "shared_reference" for rows that it only names.'
    );
    return;
}

# A relationship that writes the rows of a join table needs one: linking and unlinking
# would insert and delete the rows that all tenants share.
sub _link_table {
    my ( $self, $name, $setting, $schema, $limit, $path ) = @_;
    my $word = _name( _hash($setting)->{ownership} );
    return unless $LINK_WORD{$word};
    my $nested  = _hash( $setting->{domain} );
    my $writes  = _hash( $nested->{writes} );
    my $child   = ref( $nested->{source} ) eq 'HASH' ? $nested->{source} : _hash( $schema->{relation} );
    my $primary = $child->{primary_key} // 'id';
    $primary = @$primary == 1 ? $primary->[0] : '' if ref($primary) eq 'ARRAY';
    my $key = _name( $setting->{child_key} ) || _name( $setting->{foreign_key} );
    my $why =
      $limit && _hash( $writes->{scope} // $writes->{scopes} )->{shared}
      ? [ 'the relationship %s is a %s, and its table is marked as shared by all tenants.', $name, $word ]
      : $key ne '' && $key eq $primary
      ? [
        'the relationship %s is a %s, and its child_key %s is the primary key of the child, so each row could have one link only.',
        $name, $word, $key
      ]
      : return;
    $self->_refuse( 'invalid_relationship_ownership', $path, $why,
        'Describe the join table itself as the child, or say "shared_reference".' );
    return;
}

# A table cannot belong to a parent in one place and be shared in another.
sub _belongs {
    my ( $self, $path, $from, $to, $child ) = @_;
    return if $to->{name} eq '';
    my ( $same, $opposite ) = @{$self}{ $child ? qw(owned shared) : qw(shared owned) };
    $self->_refuse(
        'invalid_relationship_ownership', $path,
        [ 'the path from %s to %s treats the same table as both owned and shared.', $from->{label}, $to->{label} ],
        'Declare ownership consistently or remove the shared path.'
    ) if _same_table( $opposite, $to->{name} );
    _add( $same, $to );
    return;
}

sub _shared_step {
    my ( $self, $path, $route, $from, $to ) = @_;
    $self->_refuse(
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
      for grep { !$KNOWN{$kind}{$_} && !/\Ax-/ } sort keys %{ _hash($value) };
    return;
}

# A misspelt limit would lift the limit without a word. Keys that begin with x- belong
# to the host.
sub _setting {
    my ( $self, $value, $path, $kind ) = @_;
    for my $key ( sort keys %{ _hash($value) } ) {
        next if $KNOWN{$kind}{$key} || $key =~ /\Ax-/;
        if ( !$ELSEWHERE{$kind}{$key} ) {
            $self->_refuse_always(
                'unknown_domain_key', [ @$path, $key ],
                ['this key of the write settings is not known.'],
                'Correct the spelling or remove the key. Begin a key of your own with "x-".'
            );
        }
        elsif ( $self->{keys} ) {
            $self->_warn( 'unknown_domain_key', [ @$path, $key ],
                ['Perl does not read this key.'], 'Do not rely on it here, or remove the key.' );
        }
    }
    return;
}

# A count of rows that runtimes could read differently. Perl data has no booleans of its
# own and may hold a number as text, so 1, 0 and "2" are odd in JSON text only.
sub _counts {
    my ( $self, $operation, $path ) = @_;
    my $refuse = sub { $self->_refuse_always( 'invalid_expected_cardinality', [ @$path, $_[0] ], [ $_[1] ], $_[2] ) };
    if ( exists $operation->{bulk} ) {
        my $bulk = $operation->{bulk};
        $refuse->( 'bulk', 'bulk is neither true nor false.', 'Write true or false.' )
          unless JSON::PP::is_bool($bulk) || !$self->{text} && defined($bulk) && !ref($bulk) && $bulk =~ /\A[01]?\z/;
    }
    $refuse->(
        'expected_cardinality',
        'this is no count of rows.',
        'Write "many", ["exactly", 1], ["at_most", 1], ["at_least", 1] or ["between", 1, 2], with whole numbers up to 999999999, or remove the key for one row.'
    ) if exists $operation->{expected_cardinality} && !$self->_count( $operation->{expected_cardinality} );
    return;
}

sub _count {
    my ( $self, $value ) = @_;
    return defined($value) && $value eq 'many' unless ref($value);
    return 0 unless ref($value) eq 'ARRAY';
    my ( $kind, @counts ) = @$value;
    return 0 if grep { !defined($_) || ref($_) || !/\A[0-9]{1,9}\z/ || $self->{text} && _is_text($_) } @counts;
    $kind //= '';
    return @counts == 2 && $counts[0] <= $counts[1] if $kind eq 'between';
    return @counts == 1 && ( $kind eq 'exactly' ? $counts[0] > 0 : $kind =~ /\Aat_(?:most|least)\z/ );
}

# How many rows a relationship may have or take, beside its write or in it. A value that
# cannot be read would be no limit. What is odd in JSON text only: see _counts.
sub _bounds {
    my ( $self, $relationship, $path ) = @_;
    my $write  = _hash( $relationship->{write} );
    my $refuse = sub { $self->_refuse_always( 'invalid_relationship_bounds', [ @$path, @{ $_[0] } ], [ $_[1] ], $_[2] ) };
    my %known;
    for my $bound (
        ( map { my $key = $_; map { [ $relationship, 0, @$_ ], [ $write, 0, 'write', @$_ ] } [$key] } qw(min_items max_items) ),
        [ $relationship, 1, 'max_rows' ], [ $write, 1, 'write', 'max_mutations' ] )
    {
        my ( $from, $least, @at ) = @$bound;
        next unless exists $from->{ $at[-1] };
        my $value = $from->{ $at[-1] };
        if ( defined($value) && !ref($value) && $value =~ /\A[0-9]{1,9}\z/ && $value >= $least && !( $self->{text} && _is_text($value) ) ) {
            $known{ $at[-1] } = [ $value, \@at ];
            next;
        }
        $refuse->( \@at, "$at[-1] is no count of rows.",
            "Write a whole number from $least to 999999999, or remove the key where there is no limit." );
    }
    $refuse->( [qw(write max_rows)], 'nothing reads max_rows in write.', 'Write it beside write.' ) if exists $write->{max_rows};
    $refuse->( $known{max_items}[1], 'max_items is less than min_items.', 'Correct one of them.' )
      if $known{min_items} && $known{max_items} && $known{max_items}[0] < $known{min_items}[0];
    return;
}

sub _is_text { return B::svref_2object( \$_[0] )->FLAGS & B::SVf_POK() }

sub _columns {
    my ( $self, $table ) = @_;
    my ( $columns, $associations ) = map { _hash( $table->{relation}{$_} ) } qw(columns associations);
    for my $name ( sort keys %$columns ) {
        my $path = [ @{ $table->{path} }, 'columns', $name ];
        $self->_unknown( $columns->{$name}, $path, 'column' ) if $self->{keys};
        $self->_setting( _hash( $columns->{$name} )->{write}, [ @$path, 'write' ], 'field' );
    }
    $self->_setting( _hash( $associations->{$_} )->{write},
        [ @{ $table->{path} }, 'associations', $_, 'write' ], 'relationship' ),
      $self->_bounds( _hash( _hash( $associations->{$_} )->{write} ), [ @{ $table->{path} }, 'associations', $_, 'write' ] )
      for sort keys %$associations;
    return;
}

sub _writes {
    my ( $self, $writes, $at ) = @_;
    $self->_setting( $writes, $at, 'writes' );
    for my $name (qw(scope scopes)) {
        my $scope = _hash( $writes->{$name} );
        $self->_setting( $scope,           [ @$at, $name ],           'scope' );
        $self->_setting( $scope->{tenant}, [ @$at, $name, 'tenant' ], 'tenant' );
    }
    for my $group ( [ fields => 'field' ], [ operations => 'operation' ], [ relationships => 'relationship' ] ) {
        my ( $section, $kind ) = @$group;
        my $entries = _hash( $writes->{$section} );
        $self->_setting( $entries->{$_}, [ @$at, $section, $_ ], $kind ) for sort keys %$entries;
    }
    my $operations = _hash( $writes->{operations} );
    $self->_counts( _hash( $operations->{$_} ), [ @$at, 'operations', $_ ] ) for sort keys %$operations;
    my $relationships = _hash( $writes->{relationships} );
    $self->_bounds( _hash( $relationships->{$_} ), [ @$at, 'relationships', $_ ] ) for sort keys %$relationships;
    my $constraints = _hash( $writes->{constraints} );
    $self->_setting( $constraints, [ @$at, 'constraints' ], 'constraints' );
    my $keys = _hash( $constraints->{foreign_keys} );
    for my $key ( sort keys %$keys ) {
        my $path = [ @$at, 'constraints', 'foreign_keys', $key ];
        $self->_setting( $keys->{$key}, $path, 'foreign_key' );
        $self->_setting( _hash( $keys->{$key} )->{references}, [ @$path, 'references' ], 'reference' );
    }
    return;
}

1;
