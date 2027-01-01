package Selecto::NestedRows;

use 5.034;
use strict;
use warnings;
use Scalar::Util          qw(blessed);
use Selecto::Error        ();
use Selecto::Expression   ();
use Selecto::Identifier   ();
use Selecto::QueryPolicy  ();
use Selecto::TenantLimits ();

# Whose rows a query in another query reads: those of a CTE, a joined subquery, a
# lateral, a quantified comparison or an operand of a set operation. The host's own
# condition joins or compares them with the rows around them.
#
# Selecto::TenantLimits holds a table with a tenant column to the tenant. A table
# whose rows belong to a tenant's row may have no such column: the lines of an order.
# The association says so with its ownership. They are held here.

# Refuses the statement if a query in it reads such a table, unless each of its rows
# is the child of the row beside it. $sql is the compiler of the statement, @around
# are the domains of the queries around $query.
#
# Two tables with a tenant stand beside each other only within one tenant, or where the
# condition compares their tenants.
sub hold {
    my ( $class, $sql, $domain, $query, @around ) = @_;
    $query = $sql->_expand_query( $domain, $query );
    _hold_operands( $sql, $domain, $query )
      or _hold_tenants( $sql, $domain, $query );
    my @sides = _sides( $domain, $query );
    push @around, map { $_->[0] } @sides;
    if ( @{ $query->set_operations } ) {
        my ( $first, @others ) = @sides;
        $class->hold( $sql, $_->[0], $_->[1], @around ) for @sides;
        for my $index ( 0 .. $#others ) {
            my ( $call, $other ) = @{ $others[$index] }[ 2, 1 ];
            _hold_side(
                $domain,
                $call,
                $others[$index],
                [ $call eq 'union' ? () : _by_position( $first->[1], $other ) ],
                @around
            );
        }
        _hold_side( $domain, $others[0][2], $first, [], @around );
        return;
    }
    my $spec  = $query->retarget_spec;
    my $outer = $domain;
    if ($spec) {
        require Selecto::Retarget;
        $outer =
          Selecto::Retarget->relation_domain( $domain,
            Selecto::Retarget->target( $domain, $spec->{path} ) );
        $class->_hold_nested( $sql, $domain, [ _compared( $spec->{context} ) ],
            @around );
    }
    $class->_hold_nested( $sql, $outer, [ _sources($query) ], @around );
    return;
}

sub _hold_nested {
    my ( $class, $sql, $outer, $nested, @around ) = @_;
    for my $source (@$nested) {
        my ( $call, $domain, $query, $pairs ) = @$source;
        $query = $sql->_expand_query( $domain, $query );
        _hold_side( $outer, $call, $_, [ $pairs->( $_->[1] ) ], @around )
          for _sides( $domain, $query );
        $class->hold( $sql, $domain, $query, @around );
    }
    return;
}

# The operands of a set operation in their order, or the query itself:
# [ domain, query, operation ].
sub _sides {
    my ( $domain, $query, $call ) = @_;
    my $operations = $query->set_operations;
    return [ $domain, $query, $call ] unless @$operations;
    return (
        [ $domain, $query->_set_base_query, $call ],
        map { _sides( $_->{domain} // $domain, $_->{query}, $_->{operation} ) }
          @$operations
    );
}

# A read of a table with a tenant: its domain, the limits on it, and whether its
# fields can be compared by name. A query that was retargeted to a table that all
# tenants share shows which of its rows the tenants of its first table have.
sub _read {
    my ( $sql, $domain, $query ) = @_;
    my @engine = $sql->_engine_tenant;
    my $spec   = $query->retarget_spec;
    my $origin = $domain;
    if ($spec) {
        require Selecto::Retarget;
        $domain = Selecto::Retarget->target_domain( $domain,
            Selecto::Retarget->target( $domain, $spec->{path} ), @engine );
    }
    my $named = Selecto::TenantLimits->tenanted($domain);
    return
      unless $named || $spec && Selecto::TenantLimits->tenanted($origin);
    my %engine = @engine;
    return {
        domain => $named ? $domain : $origin,
        limits =>
          [ Selecto::TenantLimits->of( $domain, @engine{qw(tenant bound)} ) ],
        named  => $named,
        prefix => $origin->{_read_prefix},
        query  => $query,

  # The rows of a target are those of the limited rows that it was reached from.
        $spec && Selecto::TenantLimits->tenanted($origin)
        ? (
            from => {
                domain => $origin,
                limits => [
                    Selecto::TenantLimits->of(
                        $origin, @engine{qw(tenant bound)}
                    )
                ]
            }
          )
        : (),

   # A target that is reached from a table that all tenants share has the limits
   # of the queries around it.
        given => $spec && !Selecto::TenantLimits->tenanted($origin)
    };
}

# The reads that count beside the rows around a query: its own, or on a table that all
# tenants share those that decide which of its rows it has.
sub _reads {
    my ( $sql, $domain, $query ) = @_;
    my $own = _read( $sql, $domain, $query );
    return $own if $own;
    return map { @{ $_->{reads} } } _nested_reads( $sql, $domain, $query );
}

# What a query nests and reads tenants' rows with: { call, reads, pairs }. Not a member
# that the domain declares, nor an answer that is the same beside every row.
sub _nested_reads {
    my ( $sql, $domain, $query ) = @_;
    my ( %seen, @nested );
    my $spec = $query->retarget_spec;
    for my $source ( $spec ? _compared( $spec->{context} ) : (),
        _sources($query) )
    {
        my ( $call, $inner, $nested, $pairs, $correlated, $apart ) = @$source;
        next if $apart || $inner->{_declared_source} || $seen{$nested}++;
        $nested = $sql->_expand_query( $inner, $nested );
        for my $side ( _sides( $inner, $nested ) ) {
            next if !$correlated && _total( $side->[1] );
            my @reads = _reads( $sql, @{$side}[ 0, 1 ] ) or next;
            push @nested,
              {
                call  => $call,
                reads => \@reads,
                pairs => $reads[0]{query} == $side->[1]
                ? [ $pairs->( $side->[1] ) ]
                : []
              };
        }
    }
    return @nested;
}

sub _hold_tenants {
    my ( $sql, $domain, $query ) = @_;
    _hold_steps( $sql, $query );
    my @nested = _nested_reads( $sql, $domain, $query ) or return;
    if ( my $root = _read( $sql, $domain, $query ) ) {
        for my $nested (@nested) {
            _hold_pair( $root, $_, @{$nested}{qw(pairs call)} )
              for @{ $nested->{reads} };
        }
        return;
    }

# Under a table that all tenants share, the queries beside each other are paired
# by it.
    my @beside;
    for my $nested (@nested) {
        for my $read ( @{ $nested->{reads} } ) {
            _hold_pair( $_, $read, [], $nested->{call} ) for @beside;
        }
        push @beside, @{ $nested->{reads} };
    }
    return;
}

# The step of a recursive query joins the rows found before it.
sub _hold_steps {
    my ( $sql, $query ) = @_;
    for my $cte ( grep { $_->{recursive} && !$_->{domain}{_declared_source} }
        @{ $query->ctes } )
    {
        my $domain = $cte->{domain};
        my $join   = $cte->{recursive_join};
        my ( $anchor, $step ) =
          map { $sql->_expand_query( $domain, $_ ) }
          @{$cte}{qw(anchor recursive_query)};
        for my $side ( _sides( $domain, $anchor ) ) {
            my @pairs = _projected( $side->[1], $cte->{columns},
                [ $join->{related_key}, $join->{owner_key} ] );
            for my $next ( _reads( $sql, $domain, $step ) ) {
                _hold_pair(
                    $next,
                    $_,
                    $next->{query} == $step
                      && $_->{query} == $side->[1] ? \@pairs : [],
                    "the step of with_recursive_cte $cte->{name}"
                ) for _reads( $sql, @{$side}[ 0, 1 ] );
            }
        }
    }
    return;
}

# INTERSECT and EXCEPT compare the rows of an operand with those of each before it.
sub _hold_operands {
    my ( $sql, $domain, $query ) = @_;
    my $operations = $query->set_operations;
    return 0 unless @$operations;
    my @before = [ $domain, $query->_set_base_query ];
    for my $operation (@$operations) {
        my @other = ( $operation->{domain} // $domain, $operation->{query} );
        my @sides = _sides(@other);
        _hold_operands( $sql, @other );
        if ( $operation->{operation} ne 'union' ) {
            for my $left (@before) {
                my $root = _read( $sql, @{$left}[ 0, 1 ] ) or next;
                for my $side (@sides) {
                    _hold_pair(
                        $root,
                        $_,
                        $_->{query} == $side->[1]
                        ? [ _by_position( $left->[1], $side->[1] ) ]
                        : [],
                        $operation->{operation}
                    ) for _reads( $sql, @{$side}[ 0, 1 ] );
                }
            }
        }
        push @before, @sides;
    }
    return 1;
}

# $pairs are the equalities [ field of $read, field of $root ].
sub _hold_pair {
    my ( $root, $read, $pairs, $call ) = @_;

    # A tenant with tables of its own has them on both sides.
    return
         if defined( $root->{prefix} )
      && defined( $read->{prefix} )
      && "$root->{prefix}" eq "$read->{prefix}";
    for my $outer ( $root, $root->{from} // () ) {
        for
          my $inner ( $read, $read->{from} // (), $read->{given} ? $outer : () )
        {
            return
              unless grep { !$_->[2] }
              Selecto::TenantLimits->beside( $outer, $inner );
        }
    }
    my %given = map { ( join( "\0", @$_ ) => 1 ) } @$pairs;
    for my $column ( Selecto::TenantLimits->beside( $root, $read ) ) {
        my ( $outer, $own, $one ) = @$column;
        next
          if $one
          || $root->{named} && $read->{named} && $given{"$own\0$outer"};
        my $name = $read->{domain}->name;
        Selecto::Error->throw(
            'missing_tenant_scope',
"$call reads the domain $name, which is not held to the $outer of the row that it"
              . ' is joined to or compared with: limit both to one tenant, or select'
              . " $own in it and compare it with $outer too",
            { call => $call, source => $name, field => $own }
        );
    }
    return;
}

# The positions in which a set operation compares the tenants of its operands, unless
# each is limited to one. $right is the operand that is added to $before.
sub compared_tenants {
    my ( $class, $sql, $before, $right ) = @_;
    my @sides = ( ( map { _sides(@$_) } @$before ), _sides(@$right) );
    my @reads = map { _read( $sql, @{$_}[ 0, 1 ] ) // return } @sides;
    return unless !grep { !$_->{named} } @reads;
    return grep {
        my $index  = $_;
        my @fields = map { _field( $_->[1]->selections->[$index] ) } @sides;
        !grep {
            !Selecto::TenantLimits->names( $reads[$_]{domain}, $fields[$_] )
          } 0 .. $#reads
          and grep { !Selecto::TenantLimits->one( $reads[$_], $fields[$_] ) }
          0 .. $#reads
          and grep { _text( $sql, $reads[$_]{domain}, $fields[$_] ) }
          0 .. $#reads;
    } 0 .. $#{ $sides[0][1]->selections };
}

# Whether a quantified comparison is one of tenants, any of several.
sub compares_tenants {
    my ( $class, $sql, $outer, $left, $domain, $query ) = @_;
    my $field = _field($left) // return 0;
    return 0 unless Selecto::TenantLimits->names( $outer, $field );
    return scalar grep {
        my $own  = _field( $_->[1]->selections->[0] );
        my $read = _read( $sql, @{$_}[ 0, 1 ] );
             $read
          && $read->{named}
          && Selecto::TenantLimits->names( $read->{domain}, $own )
          && !Selecto::TenantLimits->one( $read, $own )
          && ( _text( $sql, $outer, $field )
            || _text( $sql, $read->{domain}, $own ) );
    } _sides( $domain, $query );
}

# Whether the tenants in a field can be alike to the database and are two.
sub _text {
    my ( $sql, $domain, $field ) = @_;
    return $sql->_exact_identity_compare
      && $sql->_identity_type(
        Selecto::TenantLimits->field_type( $domain, $field ) );
}

# Whether a query has one row, whatever stands beside it.
sub _total {
    my ($query) = @_;
    my $selections = $query->selections;
    return
         @$selections
      && !@{ $query->groups }
      && !grep { !Selecto::QueryPolicy::_aggregates($_) || _apart($_) }
      @$selections;
}

# Whether an expression has a field that is in none of its aggregates.
sub _apart {
    my ($node) = @_;
    return scalar grep { _apart($_) } @$node        if ref($node) eq 'ARRAY';
    return scalar grep { _apart($_) } values %$node if ref($node) eq 'HASH';
    return 0 unless blessed($node) && $node->isa('Selecto::Expression');
    my $kind = $node->kind;
    return 0 if $kind eq 'literal';
    return 1 if $kind eq 'field' || $kind eq 'window' || $kind =~ /\Arelated_/;
    return 0
      if Selecto::QueryPolicy::_aggregates($node)
      && !Selecto::QueryPolicy::_aggregates( $node->arguments );
    return _apart( $node->arguments );
}

# What a query nests itself: [ call, domain, query, pairs, correlated, apart ]. pairs
# gives, for one of its operands, the equalities [ its field, outer field ] that hold
# for its rows. correlated says that it names a field of the outer query, apart that
# nothing joins it.
sub _sources {
    my ($query) = @_;
    my @sources;
    for my $cte ( @{ $query->ctes } ) {
        my $join = $cte->{join};
        push @sources, map {
            [
                "with_recursive_cte $cte->{name}",
                $cte->{domain}, $_, sub { return },
                0, !$join
            ]
          }
          grep { defined } @{$cte}{qw(anchor recursive_query)};
        push @sources, [
            "with_cte $cte->{name}",
            $cte->{domain},
            $cte->{query},
            sub {
                return $join
                  ? _projected( $_[0], $cte->{columns},
                    [ $join->{related_key}, $join->{owner_key} ] )
                  : ();
            },
            0,
            !$join
          ]
          if defined $cte->{query};
    }
    for my $lateral ( @{ $query->lateral_joins } ) {
        my $correlations = $lateral->{correlations} // {};
        push @sources, [
            "lateral_join $lateral->{name}",
            @{$lateral}{qw(domain query)},
            sub {
                return map { [ $_, $correlations->{$_} ] } keys %$correlations;
            },
            scalar %$correlations
        ];
    }
    for my $joined ( @{ $query->subqueries } ) {
        push @sources, [
            "subquery_join $joined->{name}",
            @{$joined}{qw(domain query)},
            sub {
                return _projected( $_[0], $joined->{columns},
                    map { [ $_->{right}, $_->{left} ] }
                      @{ $joined->{on} // [] } );
            }
        ];
    }
    return ( @sources,
        _compared( @{$query}{qw(selections predicate groups orders)} ) );
}

# The quantified comparisons in an expression tree.
sub _compared {
    my @pending = @_;
    my @sources;
    while (@pending) {
        my $node = pop @pending;
        my $type = ref($node) or next;
        if ( $type eq 'ARRAY' ) {
            push @pending, grep { ref } @$node;
        }
        elsif ( $type eq 'HASH' ) { push @pending, values %$node }
        elsif ( blessed($node) && $node->isa('Selecto::Expression') ) {
            next if $node->kind eq 'field' || $node->kind eq 'literal';
            my $arguments = $node->{arguments};
            if ( $node->kind eq 'quantified' ) {
                my ( $left, $operator, $quantifier, $source ) = @$arguments;
                my $field = _field($left);
                my $equal = $operator eq ( $quantifier eq 'any' ? 'eq' : 'ne' )
                  && defined($field);
                push @sources, [
                    "compare_$quantifier",
                    @{$source}{qw(domain query)},
                    sub {
                        my $own = _field( $_[0]->selections->[0] );
                        return $equal && defined($own) ? [ $own, $field ] : ();
                    }
                ];
            }
            push @pending, @$arguments;
        }
    }
    return @sources;
}

# Pairs whose first name is one of $columns, with the field that $query selects there.
sub _projected {
    my ( $query, $columns, @pairs ) = @_;
    my $selections = $query->selections;
    my %fields =
      map { ( $columns->[$_] => _field( $selections->[$_] ) ) } 0 .. $#$columns;
    return map { [ $fields{ $_->[0] }, $_->[1] ] }
      grep { defined $fields{ $_->[0] } } @pairs;
}

# The fields that a set operation compares.
sub _by_position {
    my ( $left,   $right ) = @_;
    my ( $theirs, $own )   = ( $left->selections, $right->selections );
    return grep { defined( $_->[0] ) && defined( $_->[1] ) }
      map { [ _field( $own->[$_] ), _field( $theirs->[$_] ) ] } 0 .. $#$own;
}

sub _field {
    my ($expression) = @_;
    return undef
      unless blessed($expression)
      && $expression->isa('Selecto::Expression')
      && $expression->kind eq 'field';
    return "$expression->{arguments}[0]";
}

sub _hold_side {
    my ( $outer, $call, $side, $pairs, @around ) = @_;
    my ( $domain, $query ) = @$side;
    return if defined $domain->tenant_field;

    # A tenant with tables of its own has them on both sides.
    my ($prefix) = grep { defined } map { $_->{_read_prefix} } @around;
    return
         if defined($prefix)
      && defined( $domain->{_read_prefix} )
      && "$prefix" eq "$domain->{_read_prefix}";
    my $table = $domain->table;
    my @declared =
      grep { Selecto::Identifier::same_table( $_->{table}, $table ) }
      map { @{ $_->_derived( owned_rows => \&_children ) } } @around, $domain;
    return
      if !@declared
      || !defined( $query->retarget_spec )
      && grep { _reaches_parent( $outer, $_, $pairs ) } @declared;
    my ( $parent, $keys ) = @{ $declared[-1] }{qw(parent keys)};
    Selecto::Error->throw(
        'missing_tenant_scope',
"$call reads $table, whose rows have the tenant of their row of $parent, and"
          . ' nothing holds them to it: join the parent inside the query, that is,'
          . " start the query on $parent with its tenant and reach $table from there,"
          . " or compare $keys->[0][1] of $parent with $keys->[0][0]",
        { source => $table, call => $call, parent => $parent }
    );
}

# Whether the pairs compare the whole key of a child with that of one row of its
# parent.
sub _reaches_parent {
    my ( $outer, $child, $pairs ) = @_;
    my %given = map { ( join( "\0", @$_ ) => 1 ) } @$pairs;
    for my $pair (@$pairs) {
        my ($path) = $pair->[1] =~ /\A(.*\.)?/s;
        $path //= '';
        my $table = $outer->table;
        if ( length $path ) {

           # A column of another source that the query joins has no association.
            my $resolved = eval { $outer->resolve( $pair->[1] ) } or next;
            $table = $resolved->{association}->table;
        }
        next unless Selecto::Identifier::same_table( $table, $child->{parent} );
        return 1
          unless grep { !$given{ join "\0", $_->[0], $path . $_->[1] } }
          @{ $child->{keys} };
    }
    return 0;
}

# What a domain declares as owned below a table with a tenant, at any depth, where the
# child has no tenant column.
sub _children {
    my ($domain) = @_;
    my $contract = $domain->{contract};
    unless ( ref($contract) eq 'HASH' && ref( $contract->{source} ) eq 'HASH' )
    {
        return [] unless defined $domain->tenant_field;
        my $associations = $domain->associations;
        return [
            map {
                my $edge = $associations->{$_};
                $domain->_owns_child($_)
                  && !defined( $edge->through )
                  && !defined( $edge->target_tenant_field )
                  ? {
                    parent => $domain->table,
                    table  => $edge->table,
                    keys   => _keys(
                        map { $edge->$_ }
                          qw(related_key owner_key target_scope_key source_scope_key)
                    )
                  }
                  : ()
            } sort keys %$associations
        ];
    }
    my $schemas = _map( $contract->{schemas} );
    my $written = _map( _map( $contract->{writes} )->{relationships} );
    my ( @children, %seen );
    my @pending = map { [ $_, {} ] }
      grep { defined( _map($_)->{tenant_field} ) } values %$schemas;
    push @pending, [ $contract->{source}, $written ]
      if defined $domain->tenant_field;
    while ( my $entry = shift @pending ) {
        my ( $relation, $relationships ) = @$entry;
        next if $seen{$relation}++;
        my $edges = _map( $relation->{associations} );
        for my $name ( sort keys %$edges ) {
            my $edge  = _map( $edges->{$name} );
            my $child = _map( $schemas->{ $edge->{queryable} // '' } );
            my $word  = $edge->{ownership}
              // _map( $relationships->{$name} )->{ownership};
            next
              if ( Selecto::Domain::_ownership($word) // '' ) ne 'composition'
              || defined( $edge->{through} // $edge->{join_through} )
              || !defined( $child->{source_table} )
              || defined( $child->{tenant_field} );
            push @children,
              {
                parent => $relation->{source_table},
                table  => $child->{source_table},
                keys   => _keys(
                    @{$edge}{
                        qw(related_key owner_key target_scope_key source_scope_key)
                    }
                )
              };
            push @pending, [ $child, {} ];
        }
    }
    return \@children;
}

sub _keys {
    my ( $own, $parent, $own_scope, $parent_scope ) = @_;
    return [
        [ $own, $parent ],
        defined($own_scope)
          && defined($parent_scope)
        ? [ $own_scope, $parent_scope ]
        : ()
    ];
}

sub _map { return ref( $_[0] ) eq 'HASH' ? $_[0] : {} }

1;
