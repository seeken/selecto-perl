package Selecto::QueryLibrary;

use 5.034;
use strict;
use warnings;
use JSON::PP                 ();
use Cpanel::JSON::XS         ();
use Scalar::Util             qw(blessed looks_like_number reftype);
use Storable                 qw(dclone);
use POSIX                    qw(isfinite);
use Selecto::Error           ();
use Selecto::Expression      ();
use Selecto::Limits          ();
use Selecto::OperationBudget ();

my @REGISTRIES = qw(segments projections orderings views);

sub validate {
    require Selecto::QueryLibrary::Contract;
    return Selecto::QueryLibrary::Contract->validate( $_[1], $_[2] );
}

sub library {
    my ( $class, $domain ) = @_;
    Selecto::Error->throw( 'invalid_domain',
        'query library requires a Selecto::Domain' )
      unless blessed($domain) && $domain->isa('Selecto::Domain');
    my $raw = $domain->query_library;
    return {
        ( map { $_ => dclone( $raw->{$_} // {} ) } @REGISTRIES ),
        segment_picker_groups => dclone( $raw->{segment_picker_groups} // {} ),
    };
}

sub segment_picker_groups {
    my ( $class, $domain ) = @_;
    my $library = $class->library($domain);
    my $groups  = $library->{segment_picker_groups};
    Selecto::Error->throw( 'invalid_query_library',
        'segment picker groups must be an object' )
      unless ref($groups) eq 'HASH';
    my %used;
    my @result;
    for my $id ( sort keys %$groups ) {
        Selecto::Error->throw( 'invalid_query_library',
            'segment picker group ID must use letters, digits, or underscores' )
          unless $id =~ /\A[A-Za-z][A-Za-z0-9_]*\z/;
        my $group = $groups->{$id};
        Selecto::Error->throw( 'invalid_query_library',
            "segment picker group $id must be an object" )
          unless ref($group) eq 'HASH';
        my $label = $group->{label};
        Selecto::Error->throw( 'invalid_query_library',
            "segment picker group $id needs a label" )
          unless defined($label) && !ref($label) && "$label" =~ /\S/;
        my $choices = $group->{choices};
        Selecto::Error->throw( 'invalid_query_library',
            "segment picker group $id needs at least two choices" )
          unless ref($choices) eq 'ARRAY' && @$choices >= 2;
        my @choices;

        for my $choice (@$choices) {
            Selecto::Error->throw( 'invalid_query_library',
                "segment picker group $id choices must be objects" )
              unless ref($choice) eq 'HASH';
            my $segment = _id( $choice->{segment}, 'segment picker choice' );
            _definition( $library->{segments}, 'segments', $segment );
            Selecto::Error->throw( 'invalid_query_library',
                "segment $segment is in more than one picker group" )
              if $used{$segment}++;
            my $choice_label = $choice->{label};
            Selecto::Error->throw( 'invalid_query_library',
                "segment picker choice $segment needs a label" )
              unless defined($choice_label)
              && !ref($choice_label)
              && "$choice_label" =~ /\S/;
            push @choices, { segment => $segment, label => "$choice_label" };
        }
        my $off_label = $group->{off_label} // 'Off';
        Selecto::Error->throw( 'invalid_query_library',
            "segment picker group $id needs an off label" )
          unless !ref($off_label) && "$off_label" =~ /\S/;
        push @result,
          {
            id          => $id,
            label       => "$label",
            description => $group->{description} // '',
            off_label   => "$off_label",
            choices     => \@choices,
            (
                exists( $group->{default} ) ? ( default => $group->{default} )
                : ()
            ),
            (
                exists( $group->{default_views} )
                ? ( default_views => dclone( $group->{default_views} ) )
                : ()
            ),
          };
    }
    return \@result;
}

# Shared by Explorer and the HTTP-neutral API. An explicit empty choice is Off.
sub resolve_segment_choices {
    my ( $class, $domain, $segments, $choices, $view ) = @_;
    $choices //= {};
    Selecto::Error->throw( 'invalid_query_library',
        'segment_choices must be an object' )
      unless ref($choices) eq 'HASH';
    my @segments = @$segments;
    my ( %effective, %defaults, %known );
    for my $group ( @{ $class->segment_picker_groups($domain) } ) {
        my $id = $group->{id};
        $known{$id} = 1;
        my %allowed  = map  { $_->{segment} => 1 } @{ $group->{choices} };
        my @selected = grep { $allowed{$_} } @segments;
        if ( exists $choices->{$id} ) {
            my $choice = $choices->{$id};
            Selecto::Error->throw(
                'invalid_query_library',
                'invalid segment-group choice',
                { group => $id }
              )
              unless defined($choice)
              && !ref($choice)
              && ( $choice eq '' || $allowed{$choice} );
            @segments = grep { !$allowed{$_} } @segments;
            push @segments, $choice if length $choice;
            @selected = length($choice) ? ($choice) : ();
        }
        elsif (
               !@selected
            && exists( $group->{default} )
            && (  !exists( $group->{default_views} )
                || grep { $_ eq ( $view // 'detail' ) }
                @{ $group->{default_views} } )
          )
        {
            push @segments, $group->{default};
            @selected = ( $group->{default} );
            $defaults{ $group->{default} } = 1;
        }
        Selecto::Error->throw(
            'invalid_query_library',
            'segment picker group allows only one choice',
            { group => $id }
        ) if @selected > 1;
        $defaults{ $group->{default} } = 1
          if @selected == 1
          && exists( $group->{default} )
          && $selected[0] eq $group->{default}
          && (!exists( $group->{default_views} )
            || grep { $_ eq ( $view // 'detail' ) }
            @{ $group->{default_views} } );
        $effective{$id} = $selected[0] // '';
    }
    Selecto::Error->throw( 'invalid_query_library',
        'unknown segment picker group' )
      if grep { !$known{$_} } keys %$choices;
    my %seen;
    return {
        segments => [ grep { !$seen{$_}++ } @segments ],
        choices  => \%effective,
        defaults => \%defaults
    };
}

sub definitions {
    my ( $class, $domain, $registry ) = @_;
    Selecto::Error->throw( 'invalid_query_library',
        'unknown query library registry' )
      unless grep { $_ eq "$registry" } @REGISTRIES;
    return $class->library($domain)->{$registry};
}

sub definition {
    my ( $class, $domain, $registry, $id ) = @_;
    return dclone(
        _definition(
            $class->definitions( $domain, $registry ), $registry, $id
        )
    );
}

sub view_segments {
    my ( $class, $domain, $view_id ) = @_;
    my $view     = $class->definition( $domain, 'views', $view_id );
    my $segments = $view->{segments} // [];
    _array( $segments, 'view segments' );
    return [ map { _id( $_, 'segment' ) } @$segments ];
}

sub parameter_specs {
    my ( $class, $domain, %selection ) = @_;
    my $context = _resolution( $selection{limits} );
    my $names   = $selection{segments} // [];
    _names( $context, $names, 'segment selection' );
    my @segments = @$names;
    push @segments, @{ $class->view_segments( $domain, $selection{view} ) }
      if defined( $selection{view} ) && "$selection{view}" ne '';
    my $library = $class->library($domain);
    my ( %specs, %visiting );
    _names( $context, \@segments, 'segment selection' );
    _collect_segment_parameters( $library, $_, \%specs, \%visiting, $context,
        0 )
      for @segments;
    $context->{work}
      ->check_tree( \%specs, label => 'returned parameter definitions' );
    return dclone( \%specs );
}

sub normalize_parameters_for_selection {
    my ( $class, $domain, $selection, $params, $limits ) = @_;
    $selection //= {};
    $params    //= {};
    Selecto::Error->throw( 'invalid_query_library',
        'query-library selection must be an object' )
      unless ref($selection) eq 'HASH';
    Selecto::Error->throw( 'invalid_query_library',
        'query-library parameters must be an object' )
      unless ref($params) eq 'HASH';
    my $specs = $class->parameter_specs(
        $domain,
        view     => $selection->{view},
        segments => $selection->{segments} // [],
        limits   => $limits,
    );
    return _normalize_parameters( $specs, $params, $limits );
}

sub projection_fields {
    my ( $class, $domain, $projection_ids, $limits, %options ) = @_;
    my $context = _resolution($limits, $domain);
    _names( $context, $projection_ids, 'projection selection' )
      if ref($projection_ids) eq 'ARRAY';
    my @ids =
      ref($projection_ids) eq 'ARRAY' ? @$projection_ids : ($projection_ids);
    Selecto::Error->throw( 'invalid_query_library',
        'projection names must not be empty' )
      unless @ids;
    my $library = $class->library($domain);
    my ( %seen, @fields );
    for my $id (@ids) {
        my $resolved = _resolve_projection( $library, $id, [], $context );
        Selecto::Error->throw( 'unsupported_feature',
            'association projections require a collection profile' )
          if $options{scalar_only} && @{ $resolved->{associations} };
        _work( $context, scalar( @{ $resolved->{fields} } ) );
        push @fields, grep { !$seen{$_}++ } @{ $resolved->{fields} };
    }
    return \@fields;
}

sub ordering_entries {
    my ( $class, $domain, $ordering_id ) = @_;
    my $spec   = $class->definition( $domain, 'orderings', $ordering_id );
    my $orders = $spec->{order_by} // [];
    _array( $orders, 'ordering order_by' );
    return [ map { _order($_) } @$orders ];
}

sub apply_segment {
    my ( $class, $domain, $query, $segment_id, $params, $limits ) = @_;
    return $class->apply_segments( $domain, $query, [$segment_id],
        $params // {}, $limits );
}

sub apply_segments {
    my ( $class, $domain, $query, $segment_ids, $params, $limits ) = @_;
    $limits //= Selecto::Limits->new;
    Selecto::Error->throw( 'invalid_limits',
        'query library limits must be a Selecto::Limits' )
      unless blessed($limits) && $limits->isa('Selecto::Limits');
    _query($query);
    $params //= {};
    _array( $segment_ids, 'query-library segments' );
    Selecto::Error->throw( 'invalid_query_library',
        'segment parameters must be an object' )
      unless ref($params) eq 'HASH';
    my $library  = $class->library($domain);
    my $resolved = { filters => [], parameters => {}, ids => [] };
    my $context  = _resolution($limits);
    _names( $context, $segment_ids, 'segment selection' );
    _merge_segment( $resolved, _resolve_segment( $library, $_, [], $context ),
        $context )
      for @$segment_ids;
    my %selected = map { $_ => 1 } (
        @{ $query->applied_query_library->{segments} // [] },
        @{ $resolved->{ids} },
    );

    for my $group ( @{ $class->segment_picker_groups($domain) } ) {
        my @chosen = grep { $selected{ $_->{segment} } } @{ $group->{choices} };
        Selecto::Error->throw(
            'invalid_query_library',
            "segment picker group $group->{label} allows only one choice",
            {
                group    => $group->{id},
                segments => [ map { $_->{segment} } @chosen ]
            },
        ) if @chosen > 1;
    }
    my $values =
      _normalize_parameters( $resolved->{parameters}, $params, $limits );
    my @predicates;
    for my $raw ( @{ $resolved->{filters} } ) {
        my $expr    = _filter_expression( $raw, $values, $limits );
        my @pfields = _parameterized_filter_fields($raw);
        $expr->{_domain_authored} = 1 unless @pfields;
        push @predicates, $expr;
    }
    my $predicate =
        @predicates == 1 ? $predicates[0]
      : @predicates      ? Selecto::Expression->all( \@predicates )
      :                    undef;
    $predicate->{_query_filter_list} = 1 if @predicates > 1;
    if ($predicate) {
        my $existing = $query->predicate;
        if ($existing) {
            $predicate = Selecto::Expression->all( [ $existing, $predicate ] );
            $predicate->{_query_filter_list} = 1;
        }
        $query = $query->replace_where($predicate);
    }
    my $applied = $query->applied_query_library;
    _append_unique( $applied->{segments}, $_, $context )
      for @{ $resolved->{ids} };
    return $query->with_applied_query_library($applied);
}

# The fields that segments compare with caller parameters: every field a
# filter names when its value or end takes a parameter. A segment's fixed
# filters are the domain author's own, so only these let a caller probe a value.
sub parameterized_fields {
    my ( $class, $domain, $segment_ids, $limits ) = @_;
    $limits //= Selecto::Limits->new;
    _array( $segment_ids, 'query-library segments' );
    my $library = $class->library($domain);
    my $context = _resolution($limits);
    _names( $context, $segment_ids, 'segment selection' );
    my ( %seen, @fields );
    for my $id (@$segment_ids) {
        for my $filter (
            @{ _resolve_segment( $library, $id, [], $context )->{filters} } )
        {
            push @fields,
              grep { !$seen{$_}++ } _parameterized_filter_fields($filter);
        }
    }
    return \@fields;
}

# The filters of a segment and of those that it takes in, before parameters.
sub segment_filters {
    my ( $class, $domain, $id ) = @_;
    return _resolve_segment( $class->library($domain), $id, [], _resolution() )
      ->{filters};
}

sub _parameterized_filter_fields {
    my ($filter) = @_;
    return () unless ref($filter) eq 'ARRAY' && @$filter;
    my ( $operator, @args ) = @$filter;
    $operator = lc("$operator");
    if ( $operator eq 'and' || $operator eq 'or' || $operator eq 'not' ) {
        my $items =
            $operator eq 'not'                       ? [ $args[0] ]
          : @args == 1 && ref( $args[0] ) eq 'ARRAY' ? $args[0]
          :                                            \@args;
        return map { _parameterized_filter_fields($_) } @$items;
    }
    if ( $operator eq 'exists' ) {
        return map { "$args[0].$_" } _parameterized_filter_fields( $args[1] );
    }
    my ( $field, @values ) = @args;
    return () unless grep { _takes_parameter($_) } @values;
    return defined($field) && !ref($field) ? ("$field") : ();
}

sub _takes_parameter {
    my ($value) = @_;
    return 1
      if ref($value) eq 'ARRAY' && @$value == 2 && "$value->[0]" eq 'param';
    return scalar( grep { _takes_parameter($_) } @$value )
      if ref($value) eq 'ARRAY';
    return scalar( grep { _takes_parameter($_) } values %$value )
      if ref($value) eq 'HASH';
    return 0;
}

sub apply_projection {
    my ( $class, $domain, $query, $projection_ids, $limits ) = @_;
    _query($query);
    my $context = _resolution($limits, $domain);
    _names( $context, $projection_ids, 'projection selection' )
      if ref($projection_ids) eq 'ARRAY';
    my @ids =
      ref($projection_ids) eq 'ARRAY' ? @$projection_ids : ($projection_ids);
    my $library = $class->library($domain);
    my ( %seen, @fields, @applied_ids, @associations );
    for my $id (@ids) {
        my $resolved = _resolve_projection( $library, $id, [], $context );
        _work( $context, scalar( @{ $resolved->{root_fields} } ) );
        push @fields, grep { !$seen{$_}++ } @{ $resolved->{root_fields} };
        _merge_associations( \@associations, $resolved->{associations},
            $context );
        _append_unique( \@applied_ids, $_, $context ) for @{ $resolved->{ids} };
    }
    my $contract = $domain->contract // {};
    my @required =
      ref( $contract->{required_selected} ) eq 'ARRAY'
      ? @{ $contract->{required_selected} }
      : ();
    @fields = grep { !$seen{"required\0$_"}++ } ( @required, @fields );
    Selecto::Error->throw( 'invalid_query_library',
        'projection does not select any fields' )
      unless @fields || @associations;
    $domain->resolve($_) for @fields;
    my @selections = ( map { Selecto::Expression->field($_) } @fields );
    push @selections,
      map { _association_expression( $domain, $_ ) } @associations;
    $query = $query->replace_selections( \@selections );
    my $applied = $query->applied_query_library;
    _append_unique( $applied->{projections}, $_, $context ) for @applied_ids;
    $applied->{projection} = "$ids[-1]";
    return $query->with_applied_query_library($applied);
}

sub apply_ordering {
    my ( $class, $domain, $query, $ordering_id ) = @_;
    _query($query);

    # QueryPolicy installs required orders first at compilation, including
    # their group and retarget rules. Keep earlier optional expressions intact.
    my %seen = map { $_->[0]->arguments->[0] => 1 }
      grep { $_->[0]->kind eq 'field' } @{ $query->orders };
    for my $order ( @{ $class->ordering_entries( $domain, $ordering_id ) } ) {
        $domain->resolve( $order->[0] );
        $query = $query->order_by(@$order) unless $seen{ $order->[0] }++;
    }
    my $applied = $query->applied_query_library;
    $applied->{ordering} = "$ordering_id";
    return $query->with_applied_query_library($applied);
}

sub apply_view {
    my ( $class, $domain, $query, $view_id, $params, $limits ) = @_;
    my $view     = $class->definition( $domain, 'views', $view_id );
    my @segments = @{ $view->{segments} // [] };
    $query = $class->apply_segments( $domain, $query, \@segments, $params // {},
        $limits );
    $query =
      $class->apply_projection( $domain, $query, $view->{projection}, $limits )
      if defined( $view->{projection} ) && "$view->{projection}" ne '';
    $query = $class->apply_ordering( $domain, $query, $view->{ordering} )
      if defined( $view->{ordering} ) && "$view->{ordering}" ne '';
    my $applied = $query->applied_query_library;
    _append_unique( $applied->{views}, "$view_id" );
    return $query->with_applied_query_library($applied);
}

sub _resolve_segment {
    my ( $library, $id, $stack, $context ) = @_;
    $context //= _resolution();
    _work( $context, 1 );
    $context->{limits}->check_count(
        'max_expression_depth',  scalar(@$stack),
        'invalid_query_library', 'segment reference depth'
    );
    my $key = _id( $id, 'segment' );
    Selecto::Error->throw( 'query_library_cycle',
        'query-library segment cycle detected' )
      if grep { $_ eq $key } @$stack;
    return $context->{segments}{$key} if exists $context->{segments}{$key};
    my $spec     = _definition( $library->{segments}, 'segments', $key );
    my $resolved = { filters => [], parameters => {}, ids => [] };

    for my $child ( @{ $spec->{segments} // [] } ) {
        _merge_segment( $resolved,
            _resolve_segment( $library, $child, [ @$stack, $key ], $context ),
            $context );
    }
    for my $group ( @{ $spec->{segment_groups} // [] } ) {
        _merge_segment( $resolved,
            _resolve_group( $library, $group, [ @$stack, $key ], $context ),
            $context );
    }
    _emit( $context, $resolved->{filters}, $spec->{filters} // [] );
    push @{ $resolved->{filters} }, @{ $spec->{filters} // [] };
    for my $name ( keys %{ $spec->{parameters} // {} } ) {
        _work( $context, 1 );
        my $parameter_key = _id( $name, 'parameter' );
        my $candidate     = $spec->{parameters}{$name};
        if (
            exists( $resolved->{parameters}{$parameter_key} )
            && _different_parameters(
                $context, $resolved->{parameters}{$parameter_key},
                $candidate
            )
          )
        {
            Selecto::Error->throw( 'invalid_query_library',
                "conflicting segment parameter $parameter_key" );
        }
        $resolved->{parameters}{$parameter_key} =
          _copy_parameter( $context, $candidate );
    }
    _append_unique( $resolved->{ids}, $key, $context );
    return $context->{segments}{$key} = $resolved;
}

sub _resolve_group {
    my ( $library, $group, $stack, $context ) = @_;
    Selecto::Error->throw( 'invalid_query_library',
        'segment group must be an object' )
      unless ref($group) eq 'HASH';
    my $operator = lc( $group->{operator} // '' );
    my $ids      = $group->{segments} // [];
    _array( $ids, 'segment group segments' );
    $context->{limits}->check_count(
        'max_expression_arity',  scalar(@$ids),
        'invalid_query_library', 'segment group references'
    );
    my @parts =
      map { _resolve_segment( $library, $_, $stack, $context ) } @$ids;
    my $merged = { filters => [], parameters => {}, ids => [] };
    _merge_segment( $merged, $_, $context, $operator eq 'and' ) for @parts;
    my $predicate;

    if ( $operator eq 'and' ) {
        return $merged;
    }
    elsif ( $operator eq 'or' ) {
        if ( !@parts || grep { !@{ $_->{filters} } } @parts ) {
            $merged->{filters} = [];
            return $merged;
        }
        my @operands = map { _filters_operand( $_->{filters} ) } @parts;
        $predicate = [ 'or', \@operands ];
    }
    elsif ( $operator eq 'not' ) {
        my @operands = map { _filters_operand( $_->{filters} ) } @parts;
        Selecto::Error->throw( 'invalid_query_library',
            'not segment groups require one segment' )
          unless @operands == 1;
        $predicate = [ 'not', $operands[0] ];
    }
    elsif ( $operator eq 'nor' ) {
        my @operands = map { _filters_operand( $_->{filters} ) } @parts;
        $predicate = [ 'not', [ 'or', \@operands ] ];
    }
    elsif ( $operator eq 'xor' ) {
        my @operands = map { _filters_operand( $_->{filters} ) } @parts;
        Selecto::Error->throw( 'invalid_query_library',
            'xor segment groups require two segments' )
          unless @operands == 2;
        $predicate = [ 'and',
            [ [ 'or', \@operands ], [ 'not', [ 'and', \@operands ] ], ] ];
    }
    else {
        Selecto::Error->throw( 'invalid_query_library',
            'unsupported segment group operator' );
    }
    _emit( $context, [], [$predicate] );
    $merged->{filters} = [$predicate];
    return $merged;
}

sub _resolve_projection {
    my ( $library, $id, $stack, $context ) = @_;
    $context //= _resolution();
    _work( $context, 1 );
    $context->{limits}->check_count(
        'max_expression_depth',  scalar(@$stack),
        'invalid_query_library', 'projection reference depth'
    );
    my $key = _id( $id, 'projection' );
    Selecto::Error->throw( 'query_library_cycle',
        'query-library projection cycle detected' )
      if grep { $_ eq $key } @$stack;
    return $context->{projections}{$key}
      if exists $context->{projections}{$key};
    my $spec = _definition( $library->{projections}, 'projections', $key );
    my ( %seen, %root_seen, @fields, @root_fields, @associations, @ids );

    # The original publication grammar composes included projections first.
    # Resolve each reference through the usual budget, cycle and identity checks.
    my $append_local = sub {
        _work( $context, 2 * scalar( @{ $spec->{fields} // [] } ) );
        push @fields, grep { !$seen{$_}++ } map { "$_" } @{ $spec->{fields} // [] };
        push @root_fields,
          grep { !$root_seen{$_}++ } map { "$_" } @{ $spec->{fields} // [] };
        for my $association ( @{ $spec->{associations} // [] } ) {
            my $part = _association_fields( $association, undef, $context, 0 );
            _work( $context, scalar(@$part) );
            push @fields, grep { !$seen{$_}++ } @$part;
        }
        _merge_associations( \@associations, $spec->{associations} // [],
            $context );
    };
    $append_local->() unless $context->{includes_first};
    for my $child ( @{ $spec->{projections} // [] } ) {
        my $part =
          _resolve_projection( $library, $child, [ @$stack, $key ], $context );
        _work( $context,
            scalar( @{ $part->{fields} } ) +
              scalar( @{ $part->{root_fields} } ) );
        push @fields,      grep { !$seen{$_}++ } @{ $part->{fields} };
        push @root_fields, grep { !$root_seen{$_}++ } @{ $part->{root_fields} };
        _merge_associations( \@associations, $part->{associations}, $context );
        _append_unique( \@ids, $_, $context ) for @{ $part->{ids} };
    }
    $append_local->() if $context->{includes_first};
    _append_unique( \@ids, $key, $context );
    return $context->{projections}{$key} = {
        fields       => \@fields,
        root_fields  => \@root_fields,
        associations => \@associations,
        ids          => \@ids
    };
}

sub _merge_associations {
    my ( $target, $incoming, $context, $depth ) = @_;
    $depth //= 0;
    $context->{limits}
      ->check_count( 'max_expression_depth', $depth, 'invalid_query_library',
        'association merge depth' );
    _array( $incoming, 'projection associations' );
    for my $entry (@$incoming) {
        _work( $context, 1 + scalar(@$target) );
        Selecto::Error->throw( 'invalid_query_library',
            'projection association must be an object' )
          unless ref($entry) eq 'HASH';
        my $name = _id( $entry->{name}, 'association' );
        _array( $entry->{fields} // [], 'association fields' );
        my ($existing) = grep { $_->{name} eq $name } @$target;
        unless ($existing) {
            $existing = { name => $name, fields => [], associations => [] };
            push @$target, $existing;
        }
        _append_unique( $existing->{fields}, $_, $context )
          for @{ $entry->{fields} // [] };
        _merge_associations(
            $existing->{associations},
            $entry->{associations} // [],
            $context, $depth + 1
        );
    }
}

sub _association_expression {
    my ( $domain, $association ) = @_;
    Selecto::Error->throw( 'unsupported_feature',
        'nested library collections require a separately bounded profile' )
      if @{ $association->{associations} };
    my $name     = $association->{name};
    my $resolved = $domain->resolve_association($name)->{association};
    Selecto::Error->throw( 'invalid_query_library',
        'library collections require a to-many association' )
      unless $resolved->cardinality eq 'many';
    $domain->resolve("$name.$_") for @{ $association->{fields} };
    return Selecto::Expression->related_collection( $name,
        $association->{fields} )->as($name);
}

sub _association_fields {
    my ( $association, $parent, $context, $depth ) = @_;
    Selecto::Error->throw( 'invalid_query_library',
        'projection association must be an object' )
      unless ref($association) eq 'HASH';
    _work( $context, 1 + scalar( @{ $association->{fields} // [] } ) );
    $context->{limits}
      ->check_count( 'max_expression_depth', $depth, 'invalid_query_library',
        'association projection depth' );
    my $name   = _id( $association->{name}, 'association' );
    my $path   = defined($parent) ? "$parent.$name" : $name;
    my @fields = map { "$path.$_" } @{ $association->{fields} // [] };
    for my $child ( @{ $association->{associations} // [] } ) {
        my $part = _association_fields( $child, $path, $context, $depth + 1 );
        _work( $context, scalar(@$part) );
        push @fields, @$part;
    }
    return \@fields;
}

sub _collect_segment_parameters {
    my ( $library, $id, $specs, $visiting, $context, $depth ) = @_;
    _work( $context, 1 );
    $context->{limits}
      ->check_count( 'max_expression_depth', $depth, 'invalid_query_library',
        'parameter reference depth' );
    my $key = _id( $id, 'segment' );
    Selecto::Error->throw( 'query_library_cycle',
        'query-library segment cycle detected' )
      if $visiting->{$key};
    return if $context->{parameters}{$key};
    local $visiting->{$key} = 1;
    my $segment = _definition( $library->{segments}, 'segments', $key );

    for my $name ( keys %{ $segment->{parameters} // {} } ) {
        _work( $context, 1 );
        my $parameter_key = _id( $name, 'parameter' );
        my $candidate     = $segment->{parameters}{$name};
        Selecto::Error->throw( 'invalid_query_library',
            "conflicting segment parameter $parameter_key" )
          if exists( $specs->{$parameter_key} )
          && _different_parameters( $context, $specs->{$parameter_key},
            $candidate );
        $specs->{$parameter_key} = _copy_parameter( $context, $candidate );
    }
    _collect_segment_parameters( $library, $_, $specs, $visiting, $context,
        $depth + 1 )
      for @{ $segment->{segments} // [] };
    for my $group ( @{ $segment->{segment_groups} // [] } ) {
        next
          unless ref($group) eq 'HASH' && ref( $group->{segments} ) eq 'ARRAY';
        _collect_segment_parameters( $library, $_, $specs, $visiting, $context,
            $depth + 1 )
          for @{ $group->{segments} };
    }
    $context->{parameters}{$key} = 1;
}

sub _normalize_parameters {
    my ( $specs, $params, $limits ) = @_;
    require Selecto::ConfiguredDomain;
    Selecto::ConfiguredDomain->admit_library($params);
    $limits //= Selecto::Limits->new;
    Selecto::Error->throw( 'invalid_limits',
        'query library limits must be a Selecto::Limits' )
      unless blessed($limits) && $limits->isa('Selecto::Limits');
    my %known   = map       { $_ => 1 } keys %$specs;
    my @unknown = sort grep { !$known{$_} } keys %$params;
    Selecto::Error->throw(
        'invalid_query_library',
        'unknown segment parameters',
        { names => \@unknown }
    ) if @unknown;
    my %values;

    for my $id ( keys %$specs ) {
        my $spec = $specs->{$id};
        Selecto::Error->throw( 'invalid_query_library',
            "segment parameter $id must be an object" )
          unless ref($spec) eq 'HASH';
        my $present = exists( $params->{$id} );
        my $value   = $present ? $params->{$id} : $spec->{default};
        if ( ref($value) eq 'ARRAY' ) {
            _bounded_members( $value, $limits );
        }
        elsif ( !ref($value) ) {
            $limits->check_bytes( 'max_parameter_bytes', $value,
                'invalid_query_library', 'segment parameter' );
        }
        if ( !defined($value)
            && ( $spec->{required} // !exists( $spec->{default} ) ) )
        {
            Selecto::Error->throw( 'invalid_query_library',
                "missing required segment parameter $id" );
        }
        $values{$id} =
          defined($value)
          ? _cast_parameter( $id, $spec->{type}, $value )
          : undef;
    }
    return \%values;
}

sub _cast_parameter {
    my ( $id, $type, $value ) = @_;
    $type = lc( defined($type) && !ref($type) ? "$type" : '' );
    if ( $type eq 'string' ) {
        Selecto::Error->throw( 'invalid_query_library',
            "segment parameter $id must be string" )
          if ref($value);
        return "$value";
    }
    if ( $type eq 'integer' ) {
        Selecto::Error->throw( 'invalid_query_library',
            "segment parameter $id must be integer" )
          unless !ref($value) && "$value" =~ /\A[+-]?[0-9]+\z/;
        my $digits   = "$value";
        my $negative = $digits =~ s/\A-//;
        $digits =~ s/\A\+//;
        $digits =~ s/\A0+(?=[0-9])//;
        my $bound = $negative ? '9223372036854775808' : '9223372036854775807';
        Selecto::Error->throw( 'invalid_query_library',
            "segment parameter $id exceeds signed 64-bit integer range" )
          if length($digits) > length($bound)
          || ( length($digits) == length($bound) && $digits gt $bound );
        return 0 + ( $negative ? "-$digits" : $digits );
    }
    if ( $type eq 'float' || $type eq 'decimal' ) {
        Selecto::Error->throw( 'invalid_query_library',
            "segment parameter $id must be $type" )
          unless !ref($value)
          && looks_like_number($value)
          && isfinite( 0 + $value );
        return 0 + $value;
    }
    if ( $type eq 'boolean' ) {
        return $value ? 1 : 0 if JSON::PP::is_bool($value);
        return 1 if !ref($value) && "$value" =~ /\A(?:1|true|yes|on)\z/i;
        return 0 if !ref($value) && "$value" =~ /\A(?:0|false|no|off)\z/i;
        Selecto::Error->throw( 'invalid_query_library',
            "segment parameter $id must be boolean" );
    }
    if ( $type eq 'date' ) {
        Selecto::Error->throw( 'invalid_query_library',
            "segment parameter $id must be date" )
          unless !ref($value) && "$value" =~ /\A\d{4}-\d{2}-\d{2}\z/;
    }
    if ( $type =~ /\A(?:datetime|naive_datetime|utc_datetime)\z/ ) {
        Selecto::Error->throw( 'invalid_query_library',
            "segment parameter $id must be $type" )
          unless !ref($value)
          && "$value" =~ /\A\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}/;
    }
    if ( $type eq 'uuid' ) {
        Selecto::Error->throw( 'invalid_query_library',
            "segment parameter $id must be uuid" )
          unless !ref($value)
          && "$value" =~
/\A[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i;
    }
    Selecto::Error->throw( 'invalid_query_library',
        'segment parameter type must be a non-empty string' )
      unless length($type);
    return $value;
}

sub _filter_expression {
    my ( $filter, $values, $limits ) = @_;
    Selecto::Error->throw( 'invalid_query_library',
        'segment filters must be arrays' )
      unless ref($filter) eq 'ARRAY' && @$filter;
    my ( $operator, @args ) = @$filter;
    $operator = lc("$operator");
    if ( $operator eq 'and' || $operator eq 'or' ) {
        my $items =
          @args == 1 && ref( $args[0] ) eq 'ARRAY' ? $args[0] : \@args;
        my @expressions =
          map { _filter_expression( $_, $values, $limits ) } @$items;
        return $operator eq 'and'
          ? Selecto::Expression->all( \@expressions )
          : Selecto::Expression->any( \@expressions );
    }
    return Selecto::Expression->not(
        _filter_expression( $args[0], $values, $limits ) )
      if $operator eq 'not';
    if ( $operator eq 'exists' ) {
        Selecto::Error->throw( 'invalid_query',
            'exists requires a path and optional filter' )
          unless @args == 1 || @args == 2;
        return Selecto::Expression->exists( $args[0],
            @args == 2
            ? _filter_expression( $args[1], $values, $limits )
            : () );
    }
    my ( $field, $raw_value, $raw_end ) = @args;
    my $value = _substitute( $raw_value, $values );
    return Selecto::Expression->is_null($field)  if $operator eq 'is_null';
    return Selecto::Expression->not_null($field) if $operator eq 'not_null';
    if ( $operator eq 'in' ) {
        _bounded_members( $value, $limits );
        return Selecto::Expression->in( $field, $value );
    }
    if ( $operator eq 'csv_in' ) {
        Selecto::Error->throw( 'invalid_query_library',
            'csv_in requires a scalar value' )
          if ref($value);
        $limits->check_bytes(
            'max_parameter_bytes',   $value,
            'invalid_query_library', 'csv_in input'
        );
        my @values;

        # Input bytes are bounded before tokenization, and list growth stops at
        # the first excess member instead of materializing a full split.
        my $text = defined($value) ? "$value" : '';
        while ( $text =~ /([^,]*)(?:,|\z)/g ) {
            my $item = $1;
            $item =~ s/\A\s+|\s+\z//g;
            next unless length $item;
            $limits->check_bytes( 'max_value_bytes', $item,
                'invalid_query_library', 'csv_in item' );
            $limits->check_count(
                'max_filter_values',     @values + 1,
                'invalid_query_library', 'csv_in values'
            );
            push @values, $item;
        }
        Selecto::Error->throw( 'invalid_query_library',
            'csv_in requires at least one value' )
          unless @values;
        return Selecto::Expression->in( $field, \@values );
    }
    return Selecto::Expression->between( $field, $value,
        _substitute( $raw_end, $values ) )
      if $operator eq 'between';
    return Selecto::Expression->starts_with( $field, $value )
      if $operator eq 'starts_with';
    Selecto::Error->throw( 'invalid_query_library',
        "unsupported segment filter operator $operator" )
      unless $operator =~ /\A(?:eq|ne|gt|gte|lt|lte)\z/;
    return Selecto::Expression->can($operator)
      ->( 'Selecto::Expression', $field, $value );
}

sub _bounded_members {
    my ( $values, $limits ) = @_;
    Selecto::Error->throw( 'invalid_query_library',
        'in requires a non-empty scalar list' )
      unless ref($values) eq 'ARRAY' && @$values;
    $limits->check_count(
        'max_filter_values',     scalar(@$values),
        'invalid_query_library', 'in values'
    );
    my $total = 0;
    for my $value (@$values) {
        $total +=
          $limits->check_bytes( 'max_value_bytes',
            JSON::PP::is_bool($value) ? ( $value ? 1 : 0 ) : $value,
            'invalid_query_library', 'in item' );
        $limits->check_count(
            'max_parameter_bytes',   $total,
            'invalid_query_library', 'in bytes'
        );
    }
}

sub _substitute {
    my ( $value, $params ) = @_;
    if ( ref($value) eq 'ARRAY' && @$value == 2 && "$value->[0]" eq 'param' ) {
        my $id = "$value->[1]";
        Selecto::Error->throw( 'invalid_query_library',
            "missing resolved segment parameter $id" )
          unless exists( $params->{$id} );
        return $params->{$id};
    }
    if ( ref($value) eq 'ARRAY' && @$value == 2 && "$value->[0]" eq 'field' ) {
        my $field = "$value->[1]";
        Selecto::Error->throw( 'invalid_query_library',
            'field references require a non-empty field name' )
          unless length($field);
        return Selecto::Expression->field($field);
    }
    return [ map { _substitute( $_, $params ) } @$value ]
      if ref($value) eq 'ARRAY';
    return {
        map { ( $_ => _substitute( $value->{$_}, $params ) ) }
          keys %$value
      }
      if ref($value) eq 'HASH';
    return $value;
}

sub _filters_operand {
    my ($filters) = @_;
    Selecto::Error->throw( 'invalid_query_library',
        'boolean segment references an unconstrained segment' )
      unless @$filters;
    return $filters->[0] if @$filters == 1;
    return [ 'and', [@$filters] ];
}

sub _merge_segment {
    my ( $target, $source, $context, $include_filters ) = @_;
    $include_filters //= 1;
    if ($include_filters) {
        _emit( $context, $target->{filters}, $source->{filters} );
        push @{ $target->{filters} }, @{ $source->{filters} };
    }
    _work( $context, scalar( keys %{ $source->{parameters} } ) );
    for my $name ( keys %{ $source->{parameters} } ) {
        Selecto::Error->throw( 'invalid_query_library',
            "conflicting segment parameter $name" )
          if exists( $target->{parameters}{$name} )
          && _different_parameters(
            $context,
            $target->{parameters}{$name},
            $source->{parameters}{$name}
          );
        $target->{parameters}{$name} =
          _copy_parameter( $context, $source->{parameters}{$name} );
    }
    _append_unique( $target->{ids}, $_, $context ) for @{ $source->{ids} };
}

sub _definition {
    my ( $registry, $kind, $id ) = @_;
    my $key    = _id( $id, $kind );
    my $stored = exists( $registry->{$key} ) ? $key : undef;
    Selecto::Error->throw(
        'unknown_query_library_definition',
        "unknown query-library $kind $key"
    ) unless defined($stored) && ref( $registry->{$stored} ) eq 'HASH';
    return $registry->{$stored};
}

sub _order {
    my ($order) = @_;
    Selecto::Error->throw( 'invalid_query_library',
        'ordering entries must contain field and direction' )
      unless ref($order) eq 'ARRAY' && @$order == 2;
    my ( $field, $direction ) = @$order;
    $direction = lc("$direction");
    Selecto::Error->throw( 'invalid_query_library',
'ordering direction must be asc, desc, asc_nulls_first, asc_nulls_last, desc_nulls_first, or desc_nulls_last'
    ) unless $direction =~ /\A(?:asc|desc)(?:_nulls_(?:first|last))?\z/;
    return [ "$field", $direction ];
}

sub _query {
    my ($query) = @_;
    Selecto::Error->throw( 'invalid_query',
        'query-library application requires a Selecto::Query' )
      unless blessed($query) && $query->isa('Selecto::Query');
}

sub _array {
    my ( $value, $label ) = @_;
    Selecto::Error->throw( 'invalid_query_library', "$label must be an array" )
      unless ref($value) eq 'ARRAY';
}

sub _id {
    my ( $value, $kind ) = @_;
    Selecto::Error->throw( 'invalid_query_library',
        "$kind name must be a non-empty string" )
      if !defined($value) || defined( reftype($value) ) || "$value" eq '';
    return "$value";
}

sub _append_unique {
    my ( $values, $value, $context ) = @_;
    _work( $context, 1 + scalar(@$values) ) if $context;
    push @$values, "$value" unless grep { $_ eq "$value" } @$values;
}

sub _resolution {
    my ($limits, $domain) = @_;
    $limits //= Selecto::Limits->new;
    Selecto::Error->throw( 'invalid_limits',
        'query-library resolution requires trusted limits' )
      unless blessed($limits) && $limits->isa('Selecto::Limits');
    return {
        includes_first => ref($domain) eq 'Selecto::Domain::Publication'
          && $domain->schema_version == 1,
        limits      => $limits,
        segments    => {},
        projections => {},
        parameters  => {},
        work        => Selecto::OperationBudget->new(
            limits => $limits,
            code   => 'invalid_query_library'
        ),
        emitted => Selecto::OperationBudget->new(
            limits => $limits,
            code   => 'invalid_query_library'
        )
    };
}

sub _names {
    my ( $context, $names, $label ) = @_;
    _array( $names, $label );
    $context->{limits}->check_count(
        'max_expression_arity',  scalar(@$names),
        'invalid_query_library', $label
    );
}

sub _work {
    my ( $context, $count ) = @_;
    $context->{work}->consume_count( 'max_expression_nodes', $count,
        label => 'query-library resolution work' );
}

sub _emit {
    my ( $context, $existing, $incoming ) = @_;
    $context->{limits}->check_count(
        'max_expression_arity',  scalar(@$existing) + scalar(@$incoming),
        'invalid_query_library', 'emitted segment filters'
    );

    # Admission precedes growth. Shared cached fragments are charged once for
    # every emitted occurrence, preserving authored repeated-filter semantics.
    $context->{emitted}
      ->check_tree( $incoming, label => 'emitted segment filters' );
}

sub _copy_parameter {
    my ( $context, $candidate ) = @_;
    $context->{work}
      ->check_tree( $candidate, label => 'cloned parameter definition' );
    return dclone($candidate);
}

sub _different_parameters {
    my ( $context, $left, $right ) = @_;
    $context->{work}
      ->check_tree( $left, label => 'compared parameter definition' );
    $context->{work}
      ->check_tree( $right, label => 'compared parameter definition' );
    return _canonical($left) ne _canonical($right);
}

sub _canonical {
    my ($value) = @_;
    require JSON::PP;
    return Cpanel::JSON::XS->new->allow_nonref(1)->canonical(1)->encode($value);
}

1;

__END__

=head1 NAME

Selecto::QueryLibrary - named segments, projections, orderings and views

=head1 SYNOPSIS

  my $domain = Selecto::Domain->new(
      name   => 'Products',
      table  => 'products',
      fields => {id => 'integer', name => 'string', stock => 'integer'},
      query_library => {
          segments => {
              low_stock => {
                  filters    => [['lt', 'stock', ['param', 'threshold']]],
                  parameters => {threshold => {type => 'integer'}},
              },
          },
          projections => {summary => {fields => [qw(id name stock)]}},
          orderings   => {stock_first => {order_by => [['stock', 'asc']]}},
          views       => {
              replenishment => {
                  segments   => ['low_stock'],
                  projection => 'summary',
                  ordering   => 'stock_first',
              },
          },
      },
  );
  my $engine = Selecto::Engine->new(domain => $domain, adapter => $adapter);

  my $query = $engine->apply_view($engine->query, 'replenishment', {threshold => '8'});
  my $rows  = $engine->all($query)->{rows};
  my $applied = $query->applied_query_library;
  # {segments => ['low_stock'], projection => 'summary', ordering => 'stock_first',
  #  views => ['replenishment'], projections => ['summary']}

=head1 DESCRIPTION

A domain can own reusable query intent under C<query_library>. Definitions
are data, not SQL: segments use the portable filter AST, parameters are
typed and always bound, and every field is resolved against the domain.
Applying definitions records their names on the query
(C<applied_query_library>) so saved views and API responses can report what
was used.

Query-library C<capability> values are descriptive metadata only; they do
not replace application authorization or database row-level security.

The engine methods C<apply_segment>, C<apply_segments>,
C<apply_projection>, C<apply_ordering> and C<apply_view> delegate to the
class methods below with the engine's domain.

=head1 DEFINITIONS

=over 4

=item C<segments>

  segments => {
      active    => {filters => [['eq', 'status', 'A']]},
      named     => {filters => [['starts_with', 'name', ['param', 'prefix']]],
                    parameters => {prefix => {type => 'string'}}},
      active_or_new => {segment_groups => [{operator => 'or', segments => ['active', 'new']}]},
      composite => {segments => ['active', 'named']},
  }

C<filters> is a list of filter ASTs (see
L<Selecto::Expression/from_filter_ast>), ANDed together, where
C<['param', NAME]> stands for a parameter value. C<segments> includes other
segments. C<segment_groups> combine segments with C<and>, C<or>, C<not> (one
segment), C<nor> or C<xor> (exactly two). Cycles are rejected.

Parameter types C<string>, C<integer>, C<decimal>, C<float>, C<boolean>,
C<date>, C<datetime>, C<naive_datetime>, C<utc_datetime> and C<uuid> are
validated; other type names pass values through for the host to interpret.
Parameters are required unless they declare a C<default>.

=item C<projections>

C<< {fields => [...], projections => [...], associations => [{name => 'customer', fields => [...]}]} >>.
Associations expand to dotted field paths. The domain's
C<required_selected> fields are always included.

=item C<orderings>

C<< {order_by => [['field', 'asc'], ...]} >>, after the domain's
C<required_order_by>.

=item C<views>

C<< {segments => [...], projection => ..., ordering => ...} >>.

=item C<segment_picker_groups>

  segment_picker_groups => {
      pdf_sent => {label => 'PDF sent', off_label => 'Either',
          choices => [{segment => 'pdf_sent', label => 'Yes'},
                      {segment => 'pdf_not_sent', label => 'No'}]},
  }

Mutually exclusive segments for user interfaces. At most one choice of a
group may be applied, including through views.

=back

=head1 CLASS METHODS

All take the domain as their first argument.

=over 4

=item C<library($domain)>

The four registries plus C<segment_picker_groups>, as copies.

=item C<definitions($domain, $registry)>, C<definition($domain, $registry, $id)>

One registry (C<segments>, C<projections>, C<orderings> or C<views>), or one
definition. Unknown names throw C<invalid_query_library>.

Picker groups may declare C<< default => 'segment_id' >>, which must name a
choice, and C<< default_views => [qw(aggregate graph)] >>. Without
C<default_views>, the default applies to every view. Explicit empty choices
suppress defaults. The API accepts C<< segment_choices => {group_id => ''} >>
for Off; otherwise selected segments take precedence over defaults. API
C<group_by> requests use the aggregate view, other requests use Detail.

=item C<segment_picker_groups($domain)>

The validated picker groups as a sorted list.

=item C<apply_segment($domain, $query, $id, \%params)>, C<apply_segments($domain, $query, \@ids, \%params)>

AND the segments' filters into the query's predicate. The combined parameter
contract is validated before the query changes.

=item C<parameterized_fields($domain, \@ids)>

The fields the named segments (and the segments they reference) compare with
a caller parameter: each filter's field when its value or end takes a
C<['param', ...]>. A host that withholds fields uses
this to let segments filter on them with fixed values while refusing a
parameter that could probe them.

=item C<apply_projection($domain, $query, $id_or_ids)>

Replace the selections.

=item C<apply_ordering($domain, $query, $id)>

Append the named ordering after existing orders. The first direction for a field wins.

=item C<apply_view($domain, $query, $id, \%params)>

Apply a view's segments, projection and ordering.

=item C<view_segments>, C<parameter_specs>, C<normalize_parameters_for_selection>, C<projection_fields>, C<ordering_entries>

Introspection helpers for user interfaces and API handlers.

=back

=head1 RESOLUTION BUDGETS

Each segment/projection/parameter resolution memoizes completed declarations.
Shared acyclic references consume cumulative merge/reference work under trusted
C<max_expression_nodes>, with C<max_expression_depth> and root/reference arity
limits. Every emitted segment-filter occurrence consumes a cumulative structural
node/byte budget before append; C<max_expression_arity> bounds each merged filter
list. Repeated filters retain their authored occurrences until a typed
C<invalid_query_library> resource refusal. Memoization does not deduplicate their
semantics. Public parameter/projection introspection uses the same admission.

=head1 ERRORS

C<invalid_query_library> and C<query_library_cycle>.

=head1 SEE ALSO

L<Selecto>, L<Selecto::Engine>, L<Selecto::API::EngineHandler>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut


=head1 QUERY-LIBRARY ADMISSION AND COLLECTIONS

Domains validate named declarations before SQL and expose structured errors
through C<validate> and C<< $domain->validate_query_library >>. The public
C<< $domain->query_contract >> returns an isolated projection of query sections.
C<apply_projection> merges declared direct to-many association fields into one
related collection per association, preserving definition provenance and parent
row identity. Use C<Selecto::BoundedQuery> to execute these projections with
finite child counts, result transfer guards and database deadlines. Deeper
collection nesting needs a separately bounded profile and is refused here.

C<integer> parameters accept ASCII signed 64-bit integers; C<float> and
C<decimal> parameters use finite native numeric bindings. Application-specific
types retain their existing portable value behavior. Missing and unknown
parameters are refused. Required filters remain part of the domain predicate.
Required selected fields, ordering and grouping are also installed at SQL
compilation, so later optional query replacement cannot remove them. This
policy port accepts governed field paths; retargeting such root clauses is
refused until its independent policy profile is implemented.

=cut
