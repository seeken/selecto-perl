package Selecto::SQL::AssociationAggregate;
use 5.034;
use strict;
use warnings;
use Selecto::Error;
use Selecto::Expression;

# All identifiers and ASTs were admitted by Domain. Keep the correlation in
# this scalar scope; none of these joins may escape into the owner query.
sub compile {
    my ( $class, $sql, $domain, $path, $spec, $params ) = @_;
    Selecto::Error->throw( 'unsupported_feature',
        'association_aggregate requires PostgreSQL, SQLite or DuckDB' )
      unless $sql->name =~ /\A(?:postgresql|sqlite|duckdb)\z/;
    my $name  = $spec->{association};
    my $edge  = $domain->associations->{$name};
    my $alias = 'aa_' . $name;
    my $outer = $sql->_root_alias;
    local $sql->{_join_aliases} =
      { %{ $sql->{_join_aliases} // {} }, $name => $alias };
    local $sql->{_selecto_field_prefix};
    local $sql->{_exists_base_path} = $name;
    $sql->_own_tenant( $edge, $outer, $alias );
    local $sql->{_selecto_pair_parent_types} =
        $sql->_exact_identity_compare
      ? $sql->_association_parent_types( $domain, $name )
      : undef;
    my $from =
        $sql->_association_source_sql( $edge, $name ) . ' AS '
      . $sql->_sql_name($alias);
    my ( @where, @joins, $bridge_pair );
    my $bridge = $edge->through;

    if ($bridge) {
        my $ba = 'aat_' . $name;
        my @on = (
            $sql->_qualified( $ba, $bridge->{related_key} ) . ' = '
              . $sql->_join_target_key(
                $sql->_qualified( $alias, $edge->related_key ),
                $bridge->{target_key_cast}
              )
        );
        if ( defined $bridge->{source_scope_key} ) {
            my $exact = $sql->_association_identity_exact( $edge,
                $bridge->{target_scope_key}, undef );
            push @on,
              $sql->_identity_equal_sql(
                $sql->_qualified( $ba,    $bridge->{through_scope_key} ),
                $sql->_qualified( $alias, $bridge->{target_scope_key} ),
                $exact );
        }
        push @on,
          $sql->_constant_join_predicates( $alias, $edge->_pins, $params,
            $edge->fields );
        if ( ref( $edge->v3_where ) eq 'ARRAY' && @{ $edge->v3_where } ) {
            my ( $w_only, $w_corr ) =
              $sql->_compile_v3_assoc_where( $domain, $edge->v3_where, $alias,
                $outer, $params,
                $sql->_v3_table_columns( $domain, $edge->queryable ) );
            push @on, @$w_only, @$w_corr;
        }
        push @on, $sql->_tenant_bound_sql( $edge, $alias, $params );
        ( my $bridge_bound, $bridge_pair ) =
          $sql->_bridge_bound_sql( $domain, $name, $ba, $outer, $alias,
            $params );
        push @on, @$bridge_bound;
        if ( ref( $bridge->{v3_where} ) eq 'ARRAY' && @{ $bridge->{v3_where} } )
        {
            my ( $b_only, $b_corr ) =
              $sql->_compile_v3_assoc_where( $domain, $bridge->{v3_where}, $ba,
                $outer, $params,
                $sql->_v3_table_columns( $domain, $bridge->{schema} ) );
            push @on, @$b_only, @$b_corr;
        }
        $from =
            $sql->_physical_source_sql( $bridge->{table} ) . ' AS '
          . $sql->_sql_name($ba)
          . ' INNER JOIN '
          . $from . ' ON '
          . join( ' AND ', @on );
    }
    my $raw_where = $spec->{where};
    if (   ref($raw_where) eq 'ARRAY'
        && @$raw_where
        && ref( $raw_where->[0] ) eq 'ARRAY' )
    {
        $raw_where = @$raw_where == 1 ? $raw_where->[0] : [ 'and', $raw_where ];
    }
    my $condition =
      defined($raw_where)
      ? Selecto::SQL::_prefix_fields(
        Selecto::Expression->from_filter_ast($raw_where), "$name." )
      : undef;

    # _prefix_fields is a plain recursive function, not an adapter method.
    # Build every to-one path required by the filter before binding WHERE.
    my $anchor = $sql->_tenant_anchor( "${alias}_anchor", $alias );
    local $sql->{_selecto_tenant_anchor} = $anchor;
    my %paths;
    $paths{$_} =
      1
      for $condition
      ? $sql->_expression_associations( $condition, $domain )
      : ();
    delete $paths{$name};
    for my $p (
        sort {
            scalar( split /\./, $a ) <=> scalar( split /\./, $b ) || $a cmp $b
        } keys %paths
      )
    {
        my $nested = $domain->resolve_association($p)->{association};
        Selecto::Error->throw( 'invalid_domain',
            'aggregate filters require direct left or inner to-one joins' )
          if $nested->through
          || $nested->cardinality ne 'one'
          || $nested->join_type !~ /\A(?:left|inner)\z/;
        my $na = 'aa_' . ( $p =~ s/\./_/gr );
        $sql->{_join_aliases}{$p} = $na;
        $anchor->{inner}{$na}     = 1 if $anchor;
        my $parent = $p =~ s/\.[^.]+$//r;
        my $pa     = $sql->{_join_aliases}{$parent};
        local $sql->{_selecto_pair_parent_types} =
            $sql->_exact_identity_compare
          ? $sql->_association_parent_types( $domain, $p )
          : undef;
        my @on = (
            $sql->_qualified( $na, $nested->related_key ) . ' = '
              . $sql->_association_owner_sql( $domain, $p, $params, $pa ),
            $sql->_join_condition_sql( $nested, $pa, $na )
        );

        if ( defined $nested->source_scope_key ) {
            push @on,
              $sql->_identity_equal_sql(
                $sql->_qualified( $pa, $nested->source_scope_key ),
                $sql->_qualified( $na, $nested->target_scope_key ),
                $sql->_association_identity_exact(
                    $nested, $nested->target_scope_key,
                    $nested->source_scope_key
                )
              );
        }
        push @on,
          $sql->_constant_join_predicates( $na, $nested->_pins, $params,
            $nested->fields );
        if ( ref( $nested->v3_where ) eq 'ARRAY' && @{ $nested->v3_where } ) {
            my ( $nw_only, $nw_corr ) =
              $sql->_compile_v3_assoc_where( $domain, $nested->v3_where, $na,
                $pa, $params,
                $sql->_v3_table_columns( $domain, $nested->queryable ) );
            push @on, @$nw_only, @$nw_corr;
        }
        push @on,
          $sql->_tenant_pair_sql( $nested, $pa, $na, $params ),
          $sql->_tenant_bound_sql( $nested, $na, $params ),
          $sql->_v3_extra_scope_pairs_sql( $nested, $pa, $na ),
          $sql->_v3_unbound_scopes_sql( $nested, $na, $params );
        push @joins,
            ( $nested->join_type eq 'inner' ? ' INNER JOIN ' : ' LEFT JOIN ' )
          . $sql->_association_source_sql( $nested, $p ) . ' AS '
          . $sql->_sql_name($na) . ' ON '
          . join( ' AND ', @on );
    }
    $sql->{_selecto_tenant_anchor} = undef;
    my $anchor_sql = $sql->_tenant_anchor_sql($anchor);
    $from = "$anchor_sql CROSS JOIN $from" if defined $anchor_sql;
    if ($bridge) {
        my $ba = 'aat_' . $name;
        push @where,
          $sql->_qualified( $ba, $bridge->{owner_key} ) . ' = '
          . $sql->_association_owner_sql( $domain, $name, $params, $outer );
        if ( defined $bridge->{source_scope_key} ) {
            push @where,
              $sql->_identity_equal_sql(
                $sql->_qualified( $ba,    $bridge->{through_scope_key} ),
                $sql->_qualified( $outer, $bridge->{source_scope_key} ),
                $sql->_association_identity_exact(
                    $edge, $bridge->{target_scope_key}, undef
                )
              );
        }
        push @where,
          $sql->_constant_join_predicates( $ba, $bridge->{where}, $params ),
          map { $_->($params) } @$bridge_pair;
    }
    else {
        push @where,
          $sql->_qualified( $alias, $edge->related_key ) . ' = '
          . $sql->_association_owner_sql( $domain, $name, $params, $outer ),
          $sql->_join_condition_sql( $edge, $outer, $alias );
        if ( defined $edge->source_scope_key ) {
            push @where,
              $sql->_identity_equal_sql(
                $sql->_qualified( $outer, $edge->source_scope_key ),
                $sql->_qualified( $alias, $edge->target_scope_key ),
                $sql->_association_identity_exact(
                    $edge, $edge->target_scope_key, $edge->source_scope_key
                )
              );
        }
        push @where,
          $sql->_constant_join_predicates( $alias, $edge->_pins, $params,
            $edge->fields );
        if ( ref( $edge->v3_where ) eq 'ARRAY' && @{ $edge->v3_where } ) {
            my ( $w_only, $w_corr ) =
              $sql->_compile_v3_assoc_where( $domain, $edge->v3_where, $alias,
                $outer, $params,
                $sql->_v3_table_columns( $domain, $edge->queryable ) );
            push @where, @$w_only, @$w_corr;
        }
        push @where, $sql->_tenant_bound_sql( $edge, $alias, $params );
    }
    push @where, $sql->_tenant_pair_sql( $edge, $outer, $alias, $params ),
      $sql->_v3_extra_scope_pairs_sql( $edge, $outer, $alias ),
      $sql->_v3_unbound_scopes_sql( $edge, $alias, $params );
    push @where,
      $sql->_compile_v3_many_required( $domain, $name, $alias, $params );

    # In brackets: an OR in the condition must not lift the owner or the tenant.
    push @where,
      '(' . $sql->_compile_expression( $domain, $condition, $params ) . ')'
      if $condition;
    my $value = uc( $spec->{function} ) . '('
      . $sql->_qualified( $alias, $spec->{field} ) . ')';
    $value = 'CASE WHEN COUNT(*) = 0 THEN NULL ELSE ' . $value . ' END'
      if $spec->{function} eq 'count'
      && ( exists $spec->{default}
        || $domain->isa('Selecto::Domain::Publication') );
    my $result =
        '(SELECT '
      . $value
      . ' FROM '
      . $from
      . join( '', @joins )
      . ' WHERE '
      . join( ' AND ', @where ) . ')';
    if ( exists $spec->{default} ) {
        push @$params, $spec->{default};
        $result =
            'COALESCE('
          . $result . ', '
          . $sql->placeholder( scalar @$params ) . ')';
    }
    return $result;
}
1;
