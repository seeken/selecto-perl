package Selecto::QueryPolicy;

use 5.034;
use strict;
use warnings;
use Cpanel::JSON::XS         ();
use Scalar::Util             qw(blessed);
use Selecto::Error           ();
use Selecto::Expression      ();
use Selecto::OperationBudget ();

sub _caller_has_capability {
    my ( $domain, $field, $caps_set ) = @_;
    return 1 unless defined($field) && !ref($field);
    my $meta = eval { $domain->_field_metadata_view($field) };
    return 1 unless ref($meta) eq 'HASH' && defined( $meta->{capability} );
    return $caps_set->{ $meta->{capability} } ? 1 : 0;
}

# Required clauses are installed at compilation, so replacing optional query
# intent after applying a named view cannot remove the authored obligations.
sub apply {
    my ( $class, $domain, $query, $limits, %options ) = @_;
    my $contract = $domain->_contract_view // {};
    return $query
      unless grep { exists $contract->{$_} }
      qw(default_selected required_selected required_order_by required_group_by);
    my $caps =
      defined( $options{capabilities} ) ? $options{capabilities}
      : (
        $domain->can('caller_capabilities') ? $domain->caller_capabilities
        : []
      );
    my %caps_set = map { $_ => 1 } @$caps;
    Selecto::OperationBudget->new(
        limits => $limits,
        code   => 'invalid_domain'
    )->check_tree(
        {
            map { exists( $contract->{$_} ) ? ( $_ => $contract->{$_} ) : () }
              qw(default_selected required_selected required_order_by required_group_by)
        },
        label => 'required query policy'
    );
    if ( my $retarget = $query->retarget_spec ) {
        my $tpath =
          ref($retarget) eq 'HASH' ? ( $retarget->{path} // '' ) : "$retarget";
        my ( @r_selected, @r_groups, @r_orders );
        if ( length $tpath ) {
            my $prefix = "$tpath.";
            for my $raw ( @{ _list( $contract, 'required_selected' ) } ) {
                next
                  unless defined($raw)
                  && !ref($raw)
                  && index( $raw, $prefix ) == 0;
                my $rel = substr( $raw, length($prefix) );
                next unless _caller_has_capability( $domain, $raw, \%caps_set );
                push @r_selected, Selecto::Expression->field($rel);
            }
            for my $raw ( @{ _list( $contract, 'required_group_by' ) } ) {
                next
                  unless defined($raw)
                  && !ref($raw)
                  && index( $raw, $prefix ) == 0;
                my $rel = substr( $raw, length($prefix) );
                Selecto::Error->throw(
                    'operation_forbidden',
                    "required_group_by field $rel requires capability",
                    { field => $rel }
                ) unless _caller_has_capability( $domain, $raw, \%caps_set );
                push @r_groups, Selecto::Expression->field($rel);
            }
            for my $raw ( @{ _list( $contract, 'required_order_by' ) } ) {
                next
                  unless ref($raw) eq 'ARRAY'
                  && @$raw == 2
                  && !ref( $raw->[0] )
                  && defined( $raw->[1] )
                  && !ref( $raw->[1] );
                next unless index( $raw->[0], $prefix ) == 0;
                my $rel  = substr( $raw->[0], length($prefix) );
                my $expr = Selecto::Expression->field($rel);
                $expr->{_domain_authored} = 1;
                push @r_orders, [ $expr, $raw->[1] ];
            }
        }
        return $query unless @r_selected || @r_groups || @r_orders;
        my %seen;
        my @groups =
          grep { !$seen{ _key($_) }++ } ( @r_groups, @{ $query->groups } );
        my @selected = @{ $query->selections };
        if ( @groups || grep { _aggregates($_) } @selected ) {
            my %grouped = map { ( _field_path($_) // '' ) => 1 } @groups;
            delete $grouped{''};
            @r_selected = grep { $grouped{ _field_path($_) } } @r_selected;
            @r_orders   = grep { $grouped{ _field_path( $_->[0] ) } } @r_orders;
        }
        %seen     = ();
        @selected = grep { !$seen{ _key($_) }++ } ( @r_selected, @selected );
        %seen     = ();
        my @merged_orders = grep { !$seen{ _key( $_->[0] ) }++ }
          ( @r_orders, @{ $query->orders } );
        return $query->_copy(
            selections => \@selected,
            groups     => \@groups,
            orders     => \@merged_orders,
        );
    }
    my @selected = @{ $query->selections };
    if ( !@selected && exists $contract->{default_selected} ) {
        @selected = map { _field( $domain, $_ ) }
          grep { _caller_has_capability( $domain, $_, \%caps_set ) }
          @{ _list( $contract, 'default_selected' ) };
    }
    my @required = map { _field( $domain, $_ ) }
      grep { _caller_has_capability( $domain, $_, \%caps_set ) }
      @{ _list( $contract, 'required_selected' ) };
    my @orders;
    for my $raw ( @{ _list( $contract, 'required_order_by' ) } ) {
        Selecto::Error->throw( 'invalid_domain',
            'required ordering must contain a field and direction' )
          unless ref($raw) eq 'ARRAY'
          && @$raw == 2
          && defined( $raw->[1] )
          && !ref( $raw->[1] )
          && $raw->[1] =~ /\A(?:asc|desc)(?:_nulls_(?:first|last))?\z/;
        my $expr = _field( $domain, $raw->[0] );
        $expr->{_domain_authored} = 1 if blessed($expr);
        push @orders, [ $expr, $raw->[1] ];
    }
    my @groups;
    for my $raw ( @{ _list( $contract, 'required_group_by' ) } ) {
        Selecto::Error->throw(
            'operation_forbidden',
            "required_group_by field $raw requires capability",
            { field => $raw }
        ) unless _caller_has_capability( $domain, $raw, \%caps_set );
        push @groups, _field( $domain, $raw );
    }
    my %seen;
    @groups = grep { !$seen{ _key($_) }++ } ( @groups, @{ $query->groups } );

    # A count has the joins of its rows, also of the fields that are added here.
    my @joined = @{ $query->_joined };
    push @joined,
      (
        $query->_counts eq 'defaults'
        ? map { _field( $domain, $_ ) }
          grep { _caller_has_capability( $domain, $_, \%caps_set ) }
          @{ _list( $contract, 'default_selected' ) }
        : ()
      ),
      @required, map { $_->[0] } @orders
      if $query->_counts && !@groups && !grep { _aggregates($_) } @joined;

    # Required selected fields and orderings are per-row obligations. An
    # aggregate result has no single row value for an ungrouped field, so
    # adding one would be invalid SQL on PostgreSQL (and an arbitrary value on
    # SQLite). In an aggregate query they apply only to grouping keys.
    if ( @groups || grep { _aggregates($_) } @selected ) {
        if (@groups) {
            for my $raw ( @{ _list( $contract, 'required_selected' ) } ) {
                next unless defined($raw) && !ref($raw);
                next if _caller_has_capability( $domain, $raw, \%caps_set );
                my $meta = eval { $domain->_field_metadata_view($raw) };
                Selecto::Error->throw(
                    'hidden_field',
                    "required_selected field $raw requires capability",
                    {
                        field => $raw,
                        (
                            ref($meta) eq 'HASH'
                              && defined( $meta->{capability} )
                            ? ( capability => $meta->{capability} )
                            : ()
                        ),
                    }
                );
            }
        }
        my %grouped = map { ( _field_path($_) // '' ) => 1 } @groups;
        delete $grouped{''};
        @required = grep { $grouped{ _field_path($_) } } @required;
        @orders   = grep { $grouped{ _field_path( $_->[0] ) } } @orders;
    }
    %seen     = ();
    @selected = grep { !$seen{ _key($_) }++ } ( @required, @selected );
    if ( $query->grouping_mode eq 'rollup' && @groups ) {
        my %req_dir = map { ( _key( $_->[0] ) => $_->[1] ) } @orders;
        my %q_dir = map { ( _key( $_->[0] ) => $_->[1] ) } @{ $query->orders };
        @orders = map {
            my $k   = _key($_);
            my $dir = $req_dir{$k} // $q_dir{$k} // 'asc';
            [ $_, $dir ];
        } @groups;
    }
    else {
        %seen = ();
        @orders =
          grep { !$seen{ _key( $_->[0] ) }++ } ( @orders, @{ $query->orders } );
    }
    return $query->_copy(
        selections => \@selected,
        orders     => \@orders,
        groups     => \@groups,
        joined     => \@joined
    );
}

my %AGGREGATE = map { $_ => 1 } qw(
  count count_field count_distinct sum sum_zero avg min max
  stddev_samp stddev_pop var_samp var_pop
  true_count false_count true_percentage ratio_of_sums count_bucket grouping dimension_display group_spelling
);

# True when an expression aggregates rows outside a window or correlated
# collection (whose aggregation is local to that expression).
sub _aggregates {
    my ($node) = @_;
    if ( blessed($node) && $node->isa('Selecto::Expression') ) {
        my $kind = $node->kind;
        return 1 if $AGGREGATE{$kind};
        return 0
          if $kind eq 'window'
          || $kind eq 'related_collection'
          || $kind eq 'related_rows';
        return _aggregates( $node->arguments );
    }
    return scalar grep { _aggregates($_) } @$node if ref($node) eq 'ARRAY';
    return scalar grep { _aggregates($_) } values %$node
      if ref($node) eq 'HASH';
    return 0;
}

sub _field_path {
    my ($expression) = @_;
    return undef
      unless blessed($expression)
      && $expression->isa('Selecto::Expression')
      && $expression->kind eq 'field';
    my $path = $expression->arguments->[0];
    return defined($path) && !ref($path) ? "$path" : undef;
}

sub filters {
    my ( $class, $domain, $query, $limits ) = @_;
    Selecto::Error->throw( 'invalid_query',
        'filter inspection requires a Selecto::Query' )
      unless blessed($query) && $query->isa('Selecto::Query');
    Selecto::OperationBudget->new( limits => $limits, code => 'invalid_query' )
      ->check_tree(
        $query,
        label           => 'query filters',
        allowed_classes => [
            qw(Selecto::Query Selecto::Expression Selecto::Domain Selecto::Domain::Association)
        ],
        allowed_base_classes => ['Selecto::Query']
      );
    my @filters;
    for my $predicate ( grep { defined } $domain->required_predicate,
        $query->predicate )
    {
        push @filters, @{ _top_filters($predicate) };
    }
    return \@filters;
}

sub _top_filters {
    my ($expression) = @_;
    return [ map { @{ _top_filters($_) } } @{ $expression->arguments->[0] } ]
      if $expression->kind eq 'and' && $expression->{_query_filter_list};
    return [ _portable($expression) ];
}

sub _portable {
    my ($expression) = @_;
    my ( $kind, $args ) = ( $expression->kind, $expression->arguments );
    return $args->[0] if $kind eq 'field' || $kind eq 'literal';
    return [ $kind, [ map { _portable($_) } @{ $args->[0] } ] ]
      if $kind eq 'and' || $kind eq 'or';
    return [ 'not', _portable( $args->[0] ) ] if $kind eq 'not';
    if (   $kind =~ /\A(?:eq|ne|gt|gte|lt|lte)\z/
        && $args->[0]->kind eq 'field'
        && $args->[1]->kind eq 'literal' )
    {
        my ( $field, $value ) = map { _portable($_) } @$args;
        return [ $field,
              $kind eq 'eq'
            ? $value
            : [ $kind eq 'ne' ? 'neq' : $kind, $value ] ];
    }

    # The subquery is not a filter of this domain and is not portable data.
    return [ "compare_$args->[2]", $args->[1], _portable( $args->[0] ) ]
      if $kind eq 'quantified';
    return [
        $kind,
        map {
            blessed($_) && $_->isa('Selecto::Expression') ? _portable($_) : $_
        } @$args
    ];
}

sub _list {
    my ( $contract, $key ) = @_;
    return [] unless exists $contract->{$key};
    Selecto::Error->throw( 'invalid_domain', "$key must be an array" )
      unless ref( $contract->{$key} ) eq 'ARRAY';
    return $contract->{$key};
}

sub _field {
    my ( $domain, $name ) = @_;
    Selecto::Error->throw( 'invalid_domain',
        'required query clauses must contain governed field paths' )
      unless defined($name) && !ref($name);
    $domain->resolve($name);
    return Selecto::Expression->field($name);
}

sub _key {
    my ($expression) = @_;
    if ( $expression->kind eq 'field' ) {
        my $arguments = $expression->arguments;
        my $alias     = $expression->alias_name // '';

        # An explicit alias equal to the field's own name is the same output
        # as the unaliased required field. Other aliases remain distinct.
        $alias = '' if $alias eq $arguments->[0];
        return
            $expression->kind . '\0'
          . $alias . '\0'
          . Cpanel::JSON::XS->new->allow_nonref(1)
          ->canonical->encode($arguments);
    }

    # Other expressions remain separate optional selections. Required policy
    # currently accepts governed field paths only, so it cannot erase them.
    return 'optional:' . Scalar::Util::refaddr($expression);
}

1;

=head1 NAME

Selecto::QueryPolicy - required query clauses and public filter inspection

=head1 METHODS

C<apply($domain, $query)> installs declared default selections when absent and
preserves required selected fields, orderings, and grouping fields at SQL
compilation. This bounded port accepts governed field paths for these clauses;
unsupported expression declarations fail closed. Required filters are retained
by the domain and combined with optional query predicates by the SQL compiler.
C<filters> returns a portable description of those actual expression trees.

=cut
