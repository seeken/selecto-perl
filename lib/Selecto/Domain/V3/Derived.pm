package Selecto::Domain::V3::Derived;

use 5.034;
use strict;
use warnings;
use Scalar::Util        qw(blessed);
use Selecto::Error      ();
use Selecto::Expression ();

# Compiles Domain v3 derived tables (`query`, `entries`, and recursive `repeat`)
# referenced via associations into CTEs prepended to the query's WITH clause.
# `values` derived tables continue to be compiled by SQL::_append_values_ctes.
#
# Invariant: every derived table applies the scopes and required_filters of its
# `from` table INSIDE the derived table, before grouping, limiting, or repeating.

sub append_derived_ctes {
    my ( $class, $sql_compiler, $with_sql, $params, $domain, $paths, $read ) =
      @_;
    my $tables = $domain->{v3_tables} // {};

    my ( @ordered, %seen, %visiting );
    my $visit;
    $visit = sub {
        my ($sname) = @_;
        return if $seen{$sname};
        my $tbl = $tables->{$sname} or return;
        return unless $tbl->{is_derived};
        return
          if $tbl->{derived}{kind} eq 'values'; # handled by _append_values_ctes
        Selecto::Error->throw( 'invalid_domain',
            "derived table cycle at $sname" )
          if $visiting{$sname};
        $visiting{$sname} = 1;
        my $from_sn = $tbl->{derived}{from_schema} // '';
        $visit->($from_sn)
          if length($from_sn)
          && $tables->{$from_sn}
          && $tables->{$from_sn}{is_derived};
        delete $visiting{$sname};
        $seen{$sname} = 1;
        push @ordered, $tbl;
    };

    my %exact_groups;
    for my $path ( @$read,
        grep { !$class->one_row( $sql_compiler, $domain, $_ ) } @$paths )
    {
        my $assoc = $domain->resolve_association($path)->{association};
        next unless defined $assoc->derived;
        $visit->( $assoc->queryable );
        my $prefix = $path =~ /^(.*[.])/ ? $1 : '';
        $exact_groups{ $assoc->queryable } = 1
          if grep { $sql_compiler->_derived_key_exact( $domain, $prefix . $_ ) }
          @{ $assoc->owner_keys };
    }

    return $with_sql unless @ordered;

    Selecto::Error->throw( 'unsupported_feature',
        'adapter does not support derived tables (CTE)' )
      unless $sql_compiler->supports('cte');

    my $needs_recursive = 0;
    my @entries;
    for my $tbl (@ordered) {
        my $d = $tbl->{derived};
        if ( $d->{kind} eq 'query' ) {
            my ( $cte_sql, $rec ) =
              _compile_query_derived( $sql_compiler, $domain, $tbl, $params,
                $exact_groups{ $tbl->{schema_name} } );
            $needs_recursive = 1 if $rec;
            push @entries, $cte_sql;
        }
        elsif ( $d->{kind} eq 'entries' ) {
            push @entries,
              _compile_entries_derived( $sql_compiler, $domain, $tbl, $params );
        }
    }

    return $with_sql unless @entries;
    my $prefix = $needs_recursive ? 'WITH RECURSIVE ' : 'WITH ';
    if ( length $with_sql ) {
        $with_sql =~ s/\s+\z//;
        if ( $needs_recursive && $with_sql !~ /\AWITH\s+RECURSIVE\b/i ) {
            $with_sql =~ s/\AWITH\s+/WITH RECURSIVE /i;
        }
        return $with_sql . ', ' . join( ', ', @entries ) . ' ';
    }
    return $prefix . join( ', ', @entries ) . ' ';
}

# How a to-one join reads a derived table that keeps the first row for each key
# of per, if it can read that row alone: undef, or what goes into the query that
# finds it. That needs every column of per to have one value there. Conditions on
# these columns choose among the groups, so they may stand inside. Any other
# condition asks about the chosen row and stays in ON: inside it would let another
# row be chosen. The tenant stays in ON in any case.
sub one_row {
    my ( $class, $sql_compiler, $domain, $path ) = @_;
    return
      if !$sql_compiler->_reads_one_row
      || $sql_compiler->{_exists_condition_joins};
    my $edge = $domain->resolve_association($path)->{association};
    my $tbl  = ( $domain->{v3_tables} // {} )->{ $edge->queryable // '' };
    return
         if !$tbl
      || !$tbl->{is_derived}
      || $tbl->{derived}{kind} ne 'query'
      || $edge->through
      || $edge->cardinality ne 'one'
      || $edge->join_type !~ /\A(?:left|inner)\z/;
    my $query    = $tbl->{derived}{query};
    my $from_tbl = $domain->{v3_tables}{ $tbl->{derived}{from_schema} };
    my %plain    = map { $_ => 1 } qw(from select where per order_by limit);
    return if $from_tbl->{is_derived} || grep { !$plain{$_} } keys %$query;

    my @per    = @{ $query->{per} // [] };
    my @order  = map { $_->[0] } @{ $query->{order_by} // [] };
    my @select = @{ $query->{select} };
    return
         if !@per
      || !@order
      || ( $query->{limit} // 0 ) != 1
      || grep { ref($_) && exists $_->{aggregate} } @select;

    # Here per and order_by name columns of from, never one that select makes.
    my %made     = map { $_->{as} => 1 } grep { ref } @select;
    my %selected = map { $_       => 1 } grep { !ref } @select;
    my $columns  = $from_tbl->{columns};
    return
      if grep { ref || $made{$_} } @per, @order;
    return if grep { ref( $columns->{$_}{computed} ) } @per;

    my %per  = map { $_ => 1 } @per;
    my @keys = @{ $edge->related_keys };
    my %plan = (
        table => $tbl,
        keys  => { map { $_ => 1 } grep { $per{ $keys[$_] } } 0 .. $#keys },
        where => [],
        after => [],
    );

    for my $filter ( @{ $edge->v3_where // [] } ) {
        my $column = _fixed_column( $filter, $columns );
        my $inside = defined($column) && $per{$column} && $selected{$column};
        push @{ $plan{ $inside ? 'where' : 'after' } }, $filter;
    }
    my %fixed = map { $_ => 1 } (
        @keys[ keys %{ $plan{keys} } ],
        ( map { $_->[1] } @{ $plan{where} } ),
        ( map { $_->[0] } _bound_scopes( $sql_compiler, $domain, $from_tbl ) ),
        grep { defined }
          map { _fixed_column( $_, $columns ) } @{ $query->{where} // [] },
    );
    my ( $own, $their ) =
      ( $edge->source_tenant_field, $edge->target_tenant_field );
    if ( defined($own) && defined($their) && $per{$their} && !$fixed{$their} ) {
        $plan{tenant} = [ $own, $their ];
        $fixed{$their} = 1;
    }
    return if grep { !$fixed{$_} } @per;
    return \%plan;
}

# The column that a filter holds to one value: ['eq', column, value]. A moment is
# left out, since it may be compared by more than its stored value.
sub _fixed_column {
    my ( $filter, $columns ) = @_;
    return
         if ref($filter) ne 'ARRAY'
      || @$filter != 3
      || ref( $filter->[0] )
      || $filter->[0] ne 'eq';
    my ( undef, $column, $value ) = @$filter;
    return if !defined($column) || ref($column) || !defined($value);
    return
      if ref($value)
      && !( ref($value) eq 'ARRAY'
        && @$value == 2
        && $value->[0] =~ /\A(?:context|this)\z/ );
    my $known = $columns->{$column};
    return
         if ref($known) ne 'HASH'
      || ref( $known->{computed} )
      || ( $known->{type} // '' ) =~ /datetime|timestamp/;
    return $column;
}

# That row as a source for the join. $inside writes the conditions of the plan
# for the alias of the table below.
sub one_row_sql {
    my ( $class, $sql_compiler, $domain, $plan, $params, $inside ) = @_;
    return 'LATERAL ('
      . _compile_query_derived( $sql_compiler, $domain, $plan->{table},
        $params, 0, $inside ) . ')';
}

sub _from_sql {
    my ( $sql_compiler, $domain, $from_tbl ) = @_;
    return $sql_compiler->_sql_name( $from_tbl->{schema_name} )
      if $from_tbl->{is_derived};
    return $sql_compiler->_physical_source_sql( $from_tbl->{source_table} );
}

# What stands behind FROM for the table in from. No database stores its computed
# columns, so those that the query reads are worked out in a query below it, and
# every clause names them like stored ones. Without any the table stands alone.
# The caller compiles this between its select list and its conditions, because
# some adapters bind parameters by their place in the text.
sub _rows_sql {
    my ( $sql_compiler, $domain, $from_tbl, $alias, $params, $read ) = @_;
    my $columns = $from_tbl->{columns} // {};
    my $from    = _from_sql( $sql_compiler, $domain, $from_tbl ) . ' AS ';
    my @computed =
      grep {
             ref( $columns->{$_} ) eq 'HASH'
          && ref( $columns->{$_}{computed} ) eq 'HASH'
      } sort keys %$read;
    return $from . $sql_compiler->_sql_name($alias) unless @computed;

    _assert_own_row( $from_tbl, $_, {} ) for @computed;
    my %named = %$read;
    _strings( $from_tbl->{$_}, \%named )
      for qw(scopes primary_key associations);
    my $row = '__drv_row';
    my @list =
      map {
            $sql_compiler->_qualified( $row, $_ ) . ' AS '
          . $sql_compiler->_sql_name($_)
      }
      grep { ref( $columns->{$_} ) eq 'HASH' && !$columns->{$_}{computed} }
      sort keys %named;
    local $sql_compiler->{_v3_local_alias}         = $row;
    local $sql_compiler->{_v3_local_columns}       = $columns;
    local $sql_compiler->{_v3_local_computed_seen} = {};
    push @list, map {
            $sql_compiler->_field_sql( $domain, $_, $params ) . ' AS '
          . $sql_compiler->_sql_name($_)
    } @computed;
    return
        '(SELECT '
      . join( ', ', @list )
      . " FROM $from"
      . $sql_compiler->_sql_name($row) . ') AS '
      . $sql_compiler->_sql_name($alias);
}

# Inside a derived table a computed column is worked out from its own row. One
# that needs an association is refused: nothing joins it there with its limits.
sub _assert_own_row {
    my ( $tbl, $name, $seen ) = @_;
    my $column = $tbl->{columns}{$name};
    return
         if ref($column) ne 'HASH'
      || ref( $column->{computed} ) ne 'HASH'
      || $seen->{$name}++;
    my $computed = $column->{computed};
    my $kind     = $computed->{kind} // '';
    my ( %read, $beyond );
    if ( $kind eq 'expression' ) {
        _value_fields( $computed->{expression}, \%read, \$beyond );
    }
    elsif ( $kind eq 'predicate' ) {
        _filter_fields( $computed->{expression}, \%read, \$beyond );
    }
    elsif ( $kind eq 'bucket' ) {
        $read{ $computed->{field} } = 1;
    }
    elsif ( $kind eq 'temporal_delta' ) {
        $read{$_} = 1
          for grep { defined && $_ ne 'now' } @$computed{qw(from to)};
    }
    else {
        $beyond = 1;
    }
    Selecto::Error->throw(
        'unsupported_feature',
"a derived table cannot use the computed column $name, which needs more than its own row",
        { field => $name }
    ) if $beyond || grep { /[.]/ } keys %read;
    _assert_own_row( $tbl, $_, $seen ) for sort keys %read;
    return;
}

sub _value_fields {
    my ( $value, $read, $beyond ) = @_;
    require Selecto::Domain::V3::Check;
    Selecto::Domain::V3::Check::_walk_value(
        $value,
        sub { $read->{ $_[0] } = 1 },
        sub { $$beyond = 1 if $beyond }
    );
    return;
}

sub _filter_fields {
    my ( $filter, $read, $beyond ) = @_;
    require Selecto::Domain::V3::Check;
    my $found = sub { $read->{ $_[0] } = 1 };
    Selecto::Domain::V3::Check::_walk_filter(
        $filter, $found,
        sub { $found->( $_[1] ) if $_[0] eq 'field' },
        sub { $$beyond = 1 if $beyond }
    );
    return;
}

# The columns of from that a query names, in every clause.
sub _columns_read {
    my ( $domain, $query, $from_tbl ) = @_;
    my $repeat = ref( $query->{repeat} ) eq 'HASH' ? $query->{repeat} : {};
    my ( %read, %selected );
    for my $item ( @{ $query->{select} // [] }, @{ $repeat->{select} // [] } ) {
        if ( !ref($item) ) {
            $read{$item} = 1;
            next;
        }
        $selected{ $item->{as} } = 1;
        $read{ $item->{field} }  = 1 if defined $item->{field};
        _value_fields( $item->{value}, \%read );
    }
    _filter_fields( $_, \%read )
      for @{ $query->{where} // [] }, @{ $repeat->{where} // [] };
    my @keys = (
        @{ $query->{group_by}   // [] },
        @{ $query->{per}        // [] },
        values %{ $repeat->{on} // {} },
        grep { !$selected{$_} } map { $_->[0] } @{ $query->{order_by} // [] },
    );
    @read{@keys} = (1) x @keys;
    return _required_fields( $domain, $from_tbl, \%read );
}

sub _required_fields {
    my ( $domain, $from_tbl, $read ) = @_;
    my $required =
        $from_tbl->{schema_name} eq 'source'
      ? $domain->required_predicate
      : undef;
    if ( defined $required ) {
        $read->{$_} = 1
          for Selecto::Domain::_field_refs_outside_exists($required);
    }
    return $read;
}

sub _strings {
    my ( $node, $found ) = @_;
    if    ( ref($node) eq 'HASH' )  { _strings( $_, $found ) for %$node }
    elsif ( ref($node) eq 'ARRAY' ) { _strings( $_, $found ) for @$node }
    elsif ( defined($node) && !ref($node) ) { $found->{$node} = 1 }
    return;
}

# The scope columns of a table that the caller has a value for, with the value.
sub _bound_scopes {
    my ( $sql_compiler, $domain, $from_tbl ) = @_;
    return if $domain->all_tenants;
    my $scopes        = $from_tbl->{scopes}              // {};
    my $engine_scopes = $sql_compiler->{_selecto_scopes} // {};
    my %engine_tenant = $sql_compiler->_engine_tenant;
    my @bound;
    if ( defined $scopes->{tenant} ) {
        my $tval =
          exists( $engine_scopes->{tenant} )
          ? $engine_scopes->{tenant}
          : $engine_tenant{tenant};
        push @bound, [ $scopes->{tenant}, $tval ] if defined $tval;
    }
    push @bound, map { [ $scopes->{$_}, $engine_scopes->{$_} ] }
      grep { $_ ne 'tenant' && exists $engine_scopes->{$_} } sort keys %$scopes;
    return @bound;
}

# Build scope & root required_filters WHERE terms for the `from` table inside a derived table.
sub _base_where_terms {
    my ( $sql_compiler, $domain, $from_tbl, $alias, $params ) = @_;
    my @where;

    for my $scope ( _bound_scopes( $sql_compiler, $domain, $from_tbl ) ) {
        my ( $column, $value ) = @$scope;
        push @$params, $value;
        push @where,
          $sql_compiler->_qualified( $alias, $column ) . ' = '
          . $sql_compiler->placeholder( scalar @$params );
    }

    # If `from` is `source`, apply source's root required_filters inside!
    if ( $from_tbl->{schema_name} eq 'source'
        && defined $domain->required_predicate )
    {
        my $pred = $domain->required_predicate;
        local $sql_compiler->{_v3_local_alias} = $alias;
        local $sql_compiler->{_root_alias}     = $alias;
        push @where, '('
          . $sql_compiler->_compile_expression( $domain, $pred, $params ) . ')';
    }

    return @where;
}

sub _compile_select_item {
    my ( $sql_compiler, $domain, $item, $alias, $params, $prev_alias ) = @_;
    if ( !ref($item) ) {
        return ( $item,
                $sql_compiler->_qualified( $alias, $item ) . ' AS '
              . $sql_compiler->_sql_name($item) );
    }
    if ( exists $item->{aggregate} ) {
        my $agg = $item->{aggregate};
        my $as  = $item->{as};
        my $col = $item->{field};
        my $expr;
        if ( $agg eq 'count' ) {
            $expr =
              defined($col)
              ? 'COUNT(' . $sql_compiler->_qualified( $alias, $col ) . ')'
              : 'COUNT(*)';
        }
        elsif ( $agg eq 'count_distinct' ) {
            $expr = 'COUNT(DISTINCT '
              . $sql_compiler->_qualified( $alias, $col ) . ')';
        }
        else {
            $expr =
              uc($agg) . '(' . $sql_compiler->_qualified( $alias, $col ) . ')';
        }
        return ( $as, "$expr AS " . $sql_compiler->_sql_name($as) );
    }
    if ( exists $item->{value} ) {
        my $as = $item->{as};
        my $expr =
          _compile_value_node( $sql_compiler, $domain, $item->{value}, $alias,
            $params, $prev_alias );
        return ( $as, "$expr AS " . $sql_compiler->_sql_name($as) );
    }
    Selecto::Error->throw( 'invalid_domain',
        'invalid derived table select item' );
}

sub _compile_value_node {
    my ( $sql_compiler, $domain, $node, $alias, $params, $prev_alias ) = @_;
    if ( !ref($node) ) {
        return $sql_compiler->_qualified( $alias, $node );
    }
    Selecto::Error->throw( 'invalid_domain',
        'invalid derived table expression' )
      unless ref($node) eq 'ARRAY' && @$node;
    my ( $op, @args ) = @$node;

    if ( $op eq 'field' ) {
        return $sql_compiler->_qualified( $alias, $args[0] );
    }
    if ( $op eq 'previous' ) {
        Selecto::Error->throw( 'invalid_domain',
            'previous is only valid inside repeat.select' )
          unless defined $prev_alias;
        return $sql_compiler->_qualified( $prev_alias, $args[0] );
    }
    if ( $op eq 'literal' ) {
        return 'NULL' unless defined $args[0];
        push @$params, $args[0];
        my $ph = $sql_compiler->placeholder( scalar @$params );
        my $t =
          defined( $args[1] ) && !ref( $args[1] ) ? lc( $args[1] ) : undef;
        if ( !$t && $sql_compiler->name eq 'postgresql' && !ref( $args[0] ) ) {
            require B;
            my $flags = B::svref_2object( \$args[0] )->FLAGS;
            if ( !( $flags & B::SVf_POK() ) ) {
                $t =
                    ( $flags & B::SVf_IOK() ) ? 'integer'
                  : ( $flags & B::SVf_NOK() ) ? 'float'
                  :                             undef;
            }
        }
        if ( defined $t ) {
            my $sql_t =
                $t eq 'integer' ? 'INTEGER'
              : $t eq 'bigint'  ? 'BIGINT'
              : $t eq 'decimal' ? 'DECIMAL'
              : $t eq 'float'   ? 'DOUBLE PRECISION'
              : $t eq 'boolean' ? 'BOOLEAN'
              : $t eq 'date'    ? 'DATE'
              :                   'TEXT';
            return "CAST($ph AS $sql_t)";
        }
        return $ph;
    }
    if ( $op eq 'context' ) {
        my $ctx = $sql_compiler->{_selecto_context} // {};
        Selecto::Error->throw(
            'missing_context',
            "missing context value $args[0]",
            { name => $args[0] }
        ) unless exists $ctx->{ $args[0] };
        push @$params, $ctx->{ $args[0] };
        return $sql_compiler->placeholder( scalar @$params );
    }
    if ( $op eq 'now' ) {
        my $ts = $sql_compiler->_server_timestamp;
        push @$params, $ts;
        return $sql_compiler->placeholder( scalar @$params );
    }
    if ( $op =~ /\A(?:lower|upper)\z/ ) {
        return
          uc($op) . '('
          . _compile_value_node( $sql_compiler, $domain, $args[0], $alias,
            $params, $prev_alias ) . ')';
    }
    if ( $op eq 'coalesce' ) {
        return 'COALESCE(' . join(
            ', ',
            map {
                _compile_value_node( $sql_compiler, $domain, $_, $alias,
                    $params, $prev_alias )
            } @args
        ) . ')';
    }
    if ( $op eq 'concat' ) {
        my @parts = map {
            _compile_value_node( $sql_compiler, $domain, $_, $alias, $params,
                $prev_alias )
        } @args;
        return $sql_compiler->name eq 'sqlite'
          ? '(' . join( ' || ', @parts ) . ')'
          : 'CONCAT(' . join( ', ', @parts ) . ')';
    }
    if (   $op eq 'add'
        || $op eq 'subtract'
        || $op eq 'multiply'
        || $op eq 'divide' )
    {
        my %sym =
          ( add => '+', subtract => '-', multiply => '*', divide => '/' );
        my @parts = map {
            _compile_value_node( $sql_compiler, $domain, $_, $alias, $params,
                $prev_alias )
        } @args;
        return '(' . join( " $sym{$op} ", @parts ) . ')';
    }
    if ( $op eq 'round' ) {
        my $value =
          _compile_value_node( $sql_compiler, $domain, $args[0], $alias,
            $params, $prev_alias );
        return $sql_compiler->_round_sql( $value, $args[1] );
    }
    if ( $op eq 'cast' ) {
        my $inner =
          _compile_value_node( $sql_compiler, $domain, $args[0], $alias,
            $params, $prev_alias );
        my $t = lc( $args[1] // 'string' );
        my $sql_t =
            $t eq 'integer' || $t eq 'bigint' ? 'BIGINT'
          : $t eq 'decimal'                   ? 'DECIMAL'
          : $t eq 'float'                     ? 'DOUBLE PRECISION'
          : $t eq 'boolean'                   ? 'BOOLEAN'
          : $t eq 'date'                      ? 'DATE'
          :                                     'TEXT';
        return "CAST($inner AS $sql_t)";
    }
    if ( $op eq 'case' ) {
        my @branches;
        my $else_sql;
        for my $b (@args) {
            if (   ref($b) eq 'ARRAY'
                && @$b == 2
                && !ref( $b->[0] )
                && $b->[0] eq 'else' )
            {
                $else_sql =
                  _compile_value_node( $sql_compiler, $domain, $b->[1], $alias,
                    $params, $prev_alias );
            }
            elsif ( ref($b) eq 'ARRAY' && @$b == 2 ) {
                local $sql_compiler->{_v3_local_alias} = $alias;
                my $cond = $sql_compiler->_compile_expression( $domain,
                    Selecto::Expression->from_filter_ast( $b->[0] ), $params );
                my $val =
                  _compile_value_node( $sql_compiler, $domain, $b->[1], $alias,
                    $params, $prev_alias );
                push @branches, "WHEN $cond THEN $val";
            }
        }
        return
            '(CASE '
          . join( ' ', @branches )
          . ( defined($else_sql) ? " ELSE $else_sql" : '' ) . ' END)';
    }

    Selecto::Error->throw( 'unsupported_feature',
        "unsupported derived expression operator $op" );
}

sub _compile_order_list {
    my ( $sql_compiler, $orders, $alias, $made ) = @_;
    my @parts;
    for my $o (@$orders) {
        my ( $col, $dir ) = @$o;
        my $col_sql =
            $made && $made->{$col}
          ? $sql_compiler->_sql_name($col)
          : $sql_compiler->_qualified( $alias, $col );
        my $dir_sql =
            $dir eq 'asc'              ? 'ASC'
          : $dir eq 'desc'             ? 'DESC'
          : $dir eq 'asc_nulls_first'  ? 'ASC NULLS FIRST'
          : $dir eq 'asc_nulls_last'   ? 'ASC NULLS LAST'
          : $dir eq 'desc_nulls_first' ? 'DESC NULLS FIRST'
          : $dir eq 'desc_nulls_last'  ? 'DESC NULLS LAST'
          :                              'ASC';
        push @parts, "$col_sql $dir_sql";
    }
    return join( ', ', @parts );
}

sub _compile_query_derived {
    my ( $sql_compiler, $domain, $tbl, $params, $exact_group, $inside ) = @_;
    my $q          = $tbl->{derived}{query};
    my $sname      = $tbl->{schema_name};
    my $from_sn    = $tbl->{derived}{from_schema};
    my $from_tbl   = $domain->{v3_tables}{$from_sn};
    my $base_alias = '__drv_base';

    my ( @select_cols, @select_sql );
    for my $item ( @{ $q->{select} // [] } ) {
        my ( $cname, $csql ) =
          _compile_select_item( $sql_compiler, $domain, $item, $base_alias,
            $params );
        push @select_cols, $cname;
        push @select_sql,  $csql;
    }

    my $read = _columns_read( $domain, $q, $from_tbl );
    my $rows_sql =
      _rows_sql( $sql_compiler, $domain, $from_tbl, $base_alias, $params,
        $read );

    my @where =
      _base_where_terms( $sql_compiler, $domain, $from_tbl, $base_alias,
        $params );
    if ( ref( $q->{where} ) eq 'ARRAY' ) {
        local $sql_compiler->{_v3_local_alias} = $base_alias;
        for my $w ( @{ $q->{where} } ) {
            my $expr = Selecto::Expression->from_filter_ast($w);
            push @where,
                '('
              . $sql_compiler->_compile_expression( $domain, $expr, $params )
              . ')';
        }
    }

    # The one row that a join looks for (see one_row)
    if ($inside) {
        return
            'SELECT '
          . join( ', ', @select_sql )
          . " FROM $rows_sql WHERE "
          . join( ' AND ', @where, $inside->($base_alias) )
          . ' ORDER BY '
          . _compile_order_list( $sql_compiler, $q->{order_by}, $base_alias )
          . ' LIMIT 1';
    }

    # Recursive CTE (`repeat`)
    if ( ref( $q->{repeat} ) eq 'HASH' ) {
        Selecto::Error->throw( 'unsupported_feature',
            'adapter does not support recursive CTEs' )
          unless $sql_compiler->supports('recursive_cte');
        my $rep        = $q->{repeat};
        my $max_depth  = 0 + ( $rep->{max_depth} // 10 );
        my $step_alias = '__drv_step';
        my $prev_alias = '__drv_prev';
        my $depth_col  = '__drv_depth';

        my $seed_sql =
            'SELECT '
          . join( ', ', @select_sql, "1 AS $depth_col" )
          . " FROM $rows_sql";
        $seed_sql .= ' WHERE ' . join( ' AND ', @where ) if @where;

        my @step_sel_sql;
        for my $item ( @{ $rep->{select} // [] } ) {
            my ( undef, $csql ) =
              _compile_select_item( $sql_compiler, $domain, $item, $step_alias,
                $params, $prev_alias );
            push @step_sel_sql, $csql;
        }
        push @step_sel_sql,
            '('
          . $sql_compiler->_qualified( $prev_alias, $depth_col )
          . " + 1) AS $depth_col";
        my $step_rows_sql =
          _rows_sql( $sql_compiler, $domain, $from_tbl, $step_alias, $params,
            $read );

        my @on_terms;
        for my $pcol ( sort keys %{ $rep->{on} // {} } ) {
            push @on_terms,
              $sql_compiler->_qualified( $prev_alias, $pcol ) . ' = '
              . $sql_compiler->_qualified( $step_alias, $rep->{on}{$pcol} );
        }
        for my $sc ( sort keys %{ $from_tbl->{scopes} // {} } ) {
            my $col = $from_tbl->{scopes}{$sc};
            push @on_terms,
              $sql_compiler->_qualified( $prev_alias, $col ) . ' = '
              . $sql_compiler->_qualified( $step_alias, $col )
              if grep { $_ eq $col } @select_cols;
        }

        my @step_where =
          _base_where_terms( $sql_compiler, $domain, $from_tbl, $step_alias,
            $params );
        push @step_where,
          $sql_compiler->_qualified( $prev_alias, $depth_col )
          . " < $max_depth";
        if ( ref( $rep->{where} ) eq 'ARRAY' ) {
            local $sql_compiler->{_v3_local_alias} = $step_alias;
            local $sql_compiler->{_v3_this_alias}  = $prev_alias;
            for my $w ( @{ $rep->{where} } ) {
                my $expr = Selecto::Expression->from_filter_ast($w);
                push @step_where,
                  '('
                  . $sql_compiler->_compile_expression( $domain, $expr,
                    $params ) . ')';
            }
        }

        my $rec_sql =
            'SELECT '
          . join( ', ', @step_sel_sql )
          . ' FROM '
          . $sql_compiler->_sql_name($sname) . ' AS '
          . $sql_compiler->_sql_name($prev_alias)
          . " INNER JOIN $step_rows_sql ON "
          . join( ' AND ', @on_terms );
        $rec_sql .= ' WHERE ' . join( ' AND ', @step_where ) if @step_where;

        my $col_hdr = join( ', ',
            ( map { $sql_compiler->_sql_name($_) } @select_cols ), $depth_col );
        return (
            $sql_compiler->_sql_name($sname)
              . " ($col_hdr) AS ($seed_sql UNION ALL $rec_sql)",
            1
        );
    }

   # The window below stands around this query and sees its output only. A key
   # of per or order_by that is not selected goes along under a name of its own.
    my $windowed = ref( $q->{per} ) eq 'ARRAY' && @{ $q->{per} };
    my %inner    = map { $_ => $_ } @select_cols;
    if ($windowed) {
        for
          my $key ( @{ $q->{per} }, map { $_->[0] } @{ $q->{order_by} // [] } )
        {
            next if exists $inner{$key};
            $inner{$key} = '__drv_k' . ( keys(%inner) - @select_cols );
            push @select_sql,
              $sql_compiler->_qualified( $base_alias, $key ) . ' AS '
              . $sql_compiler->_sql_name( $inner{$key} );
        }
    }

    my $core_sql = 'SELECT ' . join( ', ', @select_sql ) . " FROM $rows_sql";
    $core_sql .= ' WHERE ' . join( ' AND ', @where ) if @where;

    if ( ref( $q->{group_by} ) eq 'ARRAY' && @{ $q->{group_by} } ) {
        my @keys = map { $sql_compiler->_qualified( $base_alias, $_ ) }
          @{ $q->{group_by} };
        @keys = map { $sql_compiler->_derived_group_sql($_) } @keys
          if $exact_group;
        $core_sql .= ' GROUP BY ' . join( ', ', @keys );
    }

    # Windowed top-N per partition (`per` + `limit` + `order_by`)
    if ($windowed) {
        Selecto::Error->throw( 'unsupported_feature',
            'adapter does not support window functions for derived per/limit' )
          unless $sql_compiler->supports('window_functions');
        my $part_sql = join( ', ',
            map { $sql_compiler->_qualified( '__drv_w', $inner{$_} ) }
              @{ $q->{per} } );
        my $ord_sql = _compile_order_list(
            $sql_compiler,
            [
                map { [ $inner{ $_->[0] }, $_->[1] ] } @{ $q->{order_by} // [] }
            ],
            '__drv_w'
        );
        my $rn_expr = "ROW_NUMBER() OVER (PARTITION BY $part_sql"
          . ( length($ord_sql) ? " ORDER BY $ord_sql" : '' ) . ')';
        my $cols_list =
          join( ', ', map { $sql_compiler->_sql_name($_) } @select_cols );
        my $lim = 0 + ( $q->{limit} // 1 );
        $core_sql =
            "SELECT $cols_list FROM ("
          . 'SELECT '
          . join( ', ',
            map { $sql_compiler->_qualified( '__drv_w', $_ ) } @select_cols )
          . ", $rn_expr AS __drv_rn FROM ($core_sql) AS __drv_w"
          . ") AS __drv_lim WHERE __drv_rn <= $lim";
    }
    else {
        if ( ref( $q->{order_by} ) eq 'ARRAY' && @{ $q->{order_by} } ) {

            # An aggregate or a value has its name from this query, not from
            # the table below.
            my %made = map { $_->{as} => 1 } grep { ref } @{ $q->{select} };
            $core_sql .= ' ORDER BY '
              . _compile_order_list( $sql_compiler, $q->{order_by},
                $base_alias, \%made );
        }
        if ( defined $q->{limit} ) {
            $core_sql .= ' LIMIT ' . ( 0 + $q->{limit} );
        }
    }

    return ( $sql_compiler->_sql_name($sname) . " AS ($core_sql)", 0 );
}

sub _compile_entries_derived {
    my ( $sql_compiler, $domain, $tbl, $params ) = @_;
    my $e          = $tbl->{derived}{entries};
    my $sname      = $tbl->{schema_name};
    my $from_sn    = $tbl->{derived}{from_schema};
    my $from_tbl   = $domain->{v3_tables}{$from_sn};
    my $base_alias = '__drv_ent';

    my $arr_col = $e->{field};
    my $val_col = $e->{value};
    my $pos_col = $e->{position};
    my $adapter = $sql_compiler->name;

    my @carry_cols = grep { $_ ne $val_col && $_ ne $pos_col }
      sort keys %{ $tbl->{columns} // {} };

    my $from_sql = _rows_sql(
        $sql_compiler,
        $domain,
        $from_tbl,
        $base_alias,
        $params,
        _required_fields(
            $domain, $from_tbl, { map { $_ => 1 } $arr_col, @carry_cols }
        )
    );
    my @where =
      _base_where_terms( $sql_compiler, $domain, $from_tbl, $base_alias,
        $params );
    my $arr_sql = $sql_compiler->_qualified( $base_alias, $arr_col );

    my ( $join_sql, $val_expr, $pos_expr );
    if ( $adapter eq 'postgresql' ) {
        $join_sql =
"CROSS JOIN LATERAL unnest($arr_sql) WITH ORDINALITY AS __drv_u(__v, __ord)";
        $val_expr = '__drv_u.__v';
        $pos_expr = '__drv_u.__ord';
    }
    elsif ( $adapter eq 'sqlite' ) {
        $join_sql = "JOIN json_each($arr_sql) AS __drv_u";
        $val_expr = '__drv_u.value';
        $pos_expr = '(__drv_u.key + 1)';
    }
    elsif ( $adapter eq 'duckdb' ) {
        $join_sql = "CROSS JOIN UNNEST($arr_sql) AS __drv_u(__v)";
        $val_expr = '__drv_u.__v';
        $pos_expr = '1';
    }
    else {
        Selecto::Error->throw( 'unsupported_feature',
            "adapter $adapter does not support entries derived tables" );
    }

    my @sel = (
        (
            map {
                    $sql_compiler->_qualified( $base_alias, $_ ) . ' AS '
                  . $sql_compiler->_sql_name($_)
            } @carry_cols
        ),
        "$val_expr AS " . $sql_compiler->_sql_name($val_col),
        "$pos_expr AS " . $sql_compiler->_sql_name($pos_col),
    );

    my $sql = 'SELECT ' . join( ', ', @sel ) . " FROM $from_sql $join_sql";
    $sql .= ' WHERE ' . join( ' AND ', @where ) if @where;
    return $sql_compiler->_sql_name($sname) . " AS ($sql)";
}

1;
