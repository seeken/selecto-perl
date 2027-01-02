package Selecto::Domain::V3::QueryGuard;

use 5.034;
use strict;
use warnings;
use JSON::PP            ();
use Scalar::Util        qw(blessed);
use Selecto::Error      ();
use Selecto::Expression ();

# Enforces Domain v3 visibility and per-column usage flags inside the core
# for ALL callers (including host code), per "One strict core":
#   - hidden columns, hidden_paths, hidden associations
#   - selectable, filterable, sortable, groupable, aggregatable
#   - comparators, aggregate_functions
#
# Domain-authored required_filters and computed column definitions are NOT
# passed here (they are allowed to read hidden columns and associations).

my %AGG_KIND = (
    count_field     => 'count',
    count_distinct  => 'count_distinct',
    sum             => 'sum',
    sum_zero        => 'sum',
    avg             => 'avg',
    min             => 'min',
    max             => 'max',
    stddev_samp     => 'stddev_samp',
    stddev_pop      => 'stddev_pop',
    var_samp        => 'var_samp',
    var_pop         => 'var_pop',
    true_count      => 'count',
    false_count     => 'count',
    true_percentage => 'avg',
);

my %COMP_ALIASES = (
    eq               => [qw(eq)],
    ne               => [qw(ne neq)],
    gt               => [qw(gt)],
    gte              => [qw(gte)],
    lt               => [qw(lt)],
    lte              => [qw(lte)],
    between          => [qw(between)],
    in               => [qw(in)],
    not_in           => [qw(not_in)],
    is_null          => [qw(is_null)],
    not_null         => [qw(not_null)],
    on               => [qw(on)],
    date_shortcut    => [qw(date_shortcut)],
    starts_with      => [qw(starts_with)],
    starts_with_ci   => [qw(starts_with_ci starts_with)],
    text_contains    => [qw(text_contains contains)],
    text_contains_ci => [qw(text_contains_ci text_contains contains)],
    ends_with        => [qw(ends_with)],
    ends_with_ci     => [qw(ends_with_ci ends_with)],
    json_contains    => [qw(json_contains)],
    json_exists      => [qw(json_exists)],
    array_contains   => [qw(array_contains)],
    array_contained  => [qw(array_contained)],
    array_overlap    => [qw(array_overlap)],
);

sub _flag_false {
    my ( $meta, $key ) = @_;
    return 0 unless ref($meta) eq 'HASH' && exists $meta->{$key};
    my $v = $meta->{$key};
    return ( JSON::PP::is_bool($v) && !$$v )
      || ( defined($v) && !ref($v) && "$v" eq '0' ) ? 1 : 0;
}

sub _check_capability {
    my ( $domain, $path, $caps ) = @_;
    return unless defined($path) && !ref($path);
    my $meta = eval { $domain->_field_metadata_view($path) };
    return
         unless ref($meta) eq 'HASH'
      && defined( $meta->{capability} )
      && !ref( $meta->{capability} )
      && length( $meta->{capability} );
    return if $caps && $caps->{ $meta->{capability} };
    Selecto::Error->throw(
        'hidden_field',
        "field $path requires capability $meta->{capability}",
        { field => $path, capability => $meta->{capability} }
    );
}

sub _check_field_access {
    my ( $domain, $path, $query_sources, $caps ) = @_;
    return unless defined($path) && !ref($path);
    if (   $path =~ /\A([^.]+)\.[^.]+\z/
        && $query_sources
        && exists $query_sources->{$1} )
    {
        return;
    }
    if ( $path =~ /\A(.+)\.[^.]+\z/ ) {
        my $ap = $1;
        if ( $domain->association_is_hidden($ap) ) {
            Selecto::Error->throw(
                'hidden_association',
                "association $ap is hidden",
                { association => $ap, field => $path }
            );
        }
    }
    if ( $domain->field_is_authored_hidden($path) ) {
        Selecto::Error->throw(
            'hidden_field',
            "field $path is hidden",
            { field => $path }
        );
    }
    _check_capability( $domain, $path, $caps );
}

sub _check_visible {
    my ( $domain, $expr, $query_sources, $caps, $prefix ) = @_;
    return unless defined $expr;
    $prefix //= '';

    if ( blessed($expr) && $expr->isa('Selecto::Expression') ) {
        return if $expr->{_domain_authored};
        my $kind = $expr->kind;
        my $args = $expr->arguments;
        if ( $kind eq 'and' || $kind eq 'or' ) {
            _check_visible( $domain, $_, $query_sources, $caps, $prefix )
              for @{ $args->[0] // [] };
            return;
        }
        if ( $kind eq 'not' ) {
            _check_visible( $domain, $args->[0], $query_sources, $caps,
                $prefix );
            return;
        }
        if ( $kind eq 'exists' ) {
            my ( $ap, $sub ) = @$args;
            my $full_ap = length($prefix) ? "$prefix$ap" : "$ap";
            if ( $domain->association_is_hidden($full_ap) ) {
                Selecto::Error->throw(
                    'hidden_association',
                    "association $full_ap is hidden",
                    { association => $full_ap }
                );
            }
            _check_visible( $domain, $sub, $query_sources, $caps, "$full_ap." )
              if defined $sub;
            return;
        }
    }

    for my $ap ( Selecto::Expression->association_references($expr) ) {
        my $full_ap = length($prefix) ? "$prefix$ap" : "$ap";
        if ( $domain->association_is_hidden($full_ap) ) {
            Selecto::Error->throw(
                'hidden_association',
                "association $full_ap is hidden",
                { association => $full_ap }
            );
        }
    }

    for my $path ( Selecto::Expression->field_references($expr) ) {
        my $full = length($prefix) ? "$prefix$path" : "$path";
        _check_field_access( $domain, $full, $query_sources, $caps );
    }
}

sub _check_selectable {
    my ( $domain, $path, $query_sources ) = @_;
    return
         if $path =~ /\A([^.]+)\.[^.]+\z/
      && $query_sources
      && exists $query_sources->{$1};
    my $meta = eval { $domain->_field_metadata_view($path) };
    Selecto::Error->throw(
        'invalid_query',
        "field $path is not selectable",
        { field => $path, reason => 'not_selectable' }
    ) if _flag_false( $meta, 'selectable' );
}

sub _check_filterable_op {
    my ( $domain, $path, $op, $query_sources ) = @_;
    return
         if $path =~ /\A([^.]+)\.[^.]+\z/
      && $query_sources
      && exists $query_sources->{$1};
    my $meta = eval { $domain->_field_metadata_view($path) };
    Selecto::Error->throw(
        'invalid_query',
        "field $path is not filterable",
        { field => $path, reason => 'not_filterable' }
    ) if _flag_false( $meta, 'filterable' );
    if ( defined($op) && exists( $COMP_ALIASES{$op} ) && ref( $meta->{comparators} ) eq 'ARRAY' ) {
        my %allowed = map  { $_ => 1 } @{ $meta->{comparators} };
        my $ok      = grep { $allowed{$_} } @{ $COMP_ALIASES{$op} };
        Selecto::Error->throw(
            'invalid_query',
            "comparator $op is not allowed on field $path",
            {
                field      => $path,
                comparator => $op,
                reason     => 'comparator_not_allowed'
            }
        ) unless $ok;
    }
}

sub _check_sortable {
    my ( $domain, $path, $query_sources ) = @_;
    return
         if $path =~ /\A([^.]+)\.[^.]+\z/
      && $query_sources
      && exists $query_sources->{$1};
    my $meta = eval { $domain->_field_metadata_view($path) };
    Selecto::Error->throw(
        'invalid_query',
        "field $path is not sortable",
        { field => $path, reason => 'not_sortable' }
    ) if _flag_false( $meta, 'sortable' );
}

sub _check_aggregatable {
    my ( $domain, $path, $fn, $query_sources ) = @_;
    return
         if $path =~ /\A([^.]+)\.[^.]+\z/
      && $query_sources
      && exists $query_sources->{$1};
    my $meta = eval { $domain->_field_metadata_view($path) };
    Selecto::Error->throw(
        'invalid_query',
        "field $path is not aggregatable",
        { field => $path, reason => 'not_aggregatable' }
    ) if _flag_false( $meta, 'aggregatable' );
    if ( defined($fn) && ref( $meta->{aggregate_functions} ) eq 'ARRAY' ) {
        my %allowed = map { $_ => 1 } @{ $meta->{aggregate_functions} };
        Selecto::Error->throw(
            'invalid_query',
            "aggregate function $fn is not allowed on field $path",
            {
                field    => $path,
                function => $fn,
                reason   => 'aggregate_function_not_allowed'
            }
        ) unless $allowed{$fn};
    }
}

sub _is_v3_domain {
    my ($domain) = @_;
    return $domain
      && $domain->can('schema_version')
      && ( $domain->schema_version // 0 ) == 3 ? 1 : 0;
}

sub _check_selection {
    my ( $domain, $expr, $query_sources, $caps, $prefix ) = @_;
    return unless blessed($expr) && $expr->isa('Selecto::Expression');
    return if $expr->{_domain_authored};
    $prefix //= '';
    my $is_v3 = _is_v3_domain($domain);

    my $kind = $expr->kind;
    my $args = $expr->arguments;
    if ( $kind eq 'related_collection' || $kind eq 'related_rows' ) {
        my $ap     = length($prefix) ? "$prefix$args->[0]" : "$args->[0]";
        my $fields = $args->[1] // [];
        my $opts   = ref( $args->[2] ) eq 'HASH' ? $args->[2] : {};
        if ( $domain->association_is_hidden($ap) ) {
            Selecto::Error->throw(
                'hidden_association',
                "association $ap is hidden",
                { association => $ap }
            );
        }
        for my $entry (@$fields) {
            if ( ref($entry) eq 'HASH' && blessed( $entry->{expression} ) ) {
                my $sub_prefix =
                  ( $entry->{expression}->kind eq 'related_collection'
                      || $entry->{expression}->kind eq 'related_rows' )
                  ? "$ap."
                  : '';
                _check_selection( $domain, $entry->{expression},
                    $query_sources, $caps, $sub_prefix );
            }
            elsif ( defined($entry) && !ref($entry) ) {
                _check_field_access( $domain, "$ap.$entry", $query_sources,
                    $caps );
                _check_selectable( $domain, "$ap.$entry", $query_sources )
                  if $is_v3;
            }
        }
        for my $f ( @{ $opts->{filters} // [] } ) {
            if ( blessed($f) && $f->isa('Selecto::Expression') ) {
                if ($is_v3) {
                    _check_predicate( $domain, $f, $query_sources, $caps,
                        "$ap." );
                }
                else {
                    _check_visible( $domain, $f, $query_sources, $caps,
                        "$ap." );
                }
            }
            elsif (ref($f) eq 'ARRAY'
                && defined( $f->[0] )
                && !ref( $f->[0] ) )
            {
                my $fpath = "$ap.$f->[0]";
                _check_field_access( $domain, $fpath, $query_sources, $caps );
                if ($is_v3) {
                    my $op =
                        @$f == 2 ? ( defined( $f->[1] ) ? 'eq' : 'is_null' )
                      : @$f >= 3 && defined( $f->[1] ) && !ref( $f->[1] )
                      ? (
                          $f->[1] eq '!=' || $f->[1] eq '<>' || $f->[1] eq 'neq'
                          ? 'ne'
                          : $f->[1] eq '=' ? 'eq'
                          :                  $f->[1]
                        )
                      : undef;
                    _check_filterable_op( $domain, $fpath, $op,
                        $query_sources );
                }
            }
        }
        if ( !$expr->{_internal_order_by} ) {
            for my $o ( @{ $opts->{order_by} // [] } ) {
                if (   ref($o) eq 'ARRAY'
                    && defined( $o->[0] )
                    && !ref( $o->[0] ) )
                {
                    _check_field_access( $domain, "$ap.$o->[0]",
                        $query_sources, $caps );
                    _check_sortable( $domain, "$ap.$o->[0]", $query_sources )
                      if $is_v3;
                }
                elsif ( ref($o) eq 'ARRAY' && blessed( $o->[0] ) ) {
                    _check_visible( $domain, $o->[0], $query_sources, $caps,
                        "$ap." );
                    if ($is_v3) {
                        for my $op (
                            Selecto::Expression->field_references( $o->[0] ) )
                        {
                            _check_sortable( $domain, "$ap.$op",
                                $query_sources );
                        }
                    }
                }
                elsif ( defined($o) && !ref($o) ) {
                    _check_field_access( $domain, "$ap.$o", $query_sources,
                        $caps );
                    _check_sortable( $domain, "$ap.$o", $query_sources )
                      if $is_v3;
                }
            }
        }
        if (   ref( $opts->{aggregate} ) eq 'HASH'
            && defined( $opts->{aggregate}{field} )
            && !ref( $opts->{aggregate}{field} ) )
        {
            my $apath = "$ap.$opts->{aggregate}{field}";
            _check_field_access( $domain, $apath, $query_sources, $caps );
            if ($is_v3) {
                my $afn =
                  $opts->{aggregate}{function} // $opts->{aggregate}{op};
                $afn = $AGG_KIND{$afn}
                  if defined($afn) && exists( $AGG_KIND{$afn} );
                _check_aggregatable( $domain, $apath, $afn, $query_sources );
            }
        }
        return;
    }

    _check_visible( $domain, $expr, $query_sources, $caps, $prefix );

    if ( $kind eq 'field' ) {
        my $raw  = $args->[0];
        my $path = length($prefix) ? "$prefix$raw" : "$raw";
        _check_selectable( $domain, $path, $query_sources );
    }
    elsif ( exists $AGG_KIND{$kind} ) {
        my $fn = $AGG_KIND{$kind};
        for my $raw ( Selecto::Expression->field_references($expr) ) {
            my $path = length($prefix) ? "$prefix$raw" : "$raw";
            _check_aggregatable( $domain, $path, $fn, $query_sources );
        }
    }
    else {
        for my $a (@$args) {
            if ( blessed($a) && $a->isa('Selecto::Expression') ) {
                _check_selection( $domain, $a, $query_sources, $caps, $prefix );
            }
            elsif ( ref($a) eq 'ARRAY' ) {
                _check_selection( $domain, $_, $query_sources, $caps, $prefix )
                  for grep { blessed($_) } @$a;
            }
        }
    }
}

sub _check_predicate {
    my ( $domain, $expr, $query_sources, $caps, $prefix ) = @_;
    return unless blessed($expr) && $expr->isa('Selecto::Expression');
    return if $expr->{_domain_authored};
    $prefix //= '';

    my $kind = $expr->kind;
    my $args = $expr->arguments;
    if ( $kind eq 'and' || $kind eq 'or' ) {
        _check_predicate( $domain, $_, $query_sources, $caps, $prefix )
          for @{ $args->[0] // [] };
        return;
    }
    if ( $kind eq 'not' ) {
        _check_predicate( $domain, $args->[0], $query_sources, $caps, $prefix );
        return;
    }
    if ( $kind eq 'exists' ) {
        my ( $ap, $sub ) = @$args;
        my $full_ap = length($prefix) ? "$prefix$ap" : "$ap";
        if ( $domain->association_is_hidden($full_ap) ) {
            Selecto::Error->throw(
                'hidden_association',
                "association $full_ap is hidden",
                { association => $full_ap }
            );
        }
        _check_predicate( $domain, $sub, $query_sources, $caps, "$full_ap." )
          if defined $sub;
        return;
    }
    _check_visible( $domain, $expr, $query_sources, $caps, $prefix );
    if ( exists $COMP_ALIASES{$kind} ) {
        my $lhs = $args->[0];
        if (   blessed($lhs)
            && $lhs->isa('Selecto::Expression')
            && $lhs->kind eq 'field' )
        {
            my $raw_path = $lhs->arguments->[0];
            my $path     = length($prefix) ? "$prefix$raw_path" : "$raw_path";
            return
                 if $path =~ /\A([^.]+)\.[^.]+\z/
              && $query_sources
              && exists $query_sources->{$1};
            my $meta = $domain->_field_metadata_view($path);
            Selecto::Error->throw(
                'invalid_query',
                "field $path is not filterable",
                { field => $path, reason => 'not_filterable' }
            ) if _flag_false( $meta, 'filterable' );
            if ( ref( $meta->{comparators} ) eq 'ARRAY' ) {
                my %allowed = map  { $_ => 1 } @{ $meta->{comparators} };
                my $ok      = grep { $allowed{$_} } @{ $COMP_ALIASES{$kind} };
                Selecto::Error->throw(
                    'invalid_query',
                    "comparator $kind is not allowed on field $path",
                    {
                        field      => $path,
                        comparator => $kind,
                        reason     => 'comparator_not_allowed'
                    }
                ) unless $ok;
            }
        }
    }
}

our $INTERNAL = 0;

sub _way_to {
    my ($path) = @_;
    return '' unless defined($path) && !ref($path);
    my $idx = rindex( $path, '.' );
    return $idx > 0 ? substr( $path, 0, $idx ) : '';
}

sub _traverses_many {
    my ( $domain, $path ) = @_;
    return 0 unless defined($path) && !ref($path) && index( $path, '.' ) >= 0;
    my @parts = split /\./, $path;
    pop @parts;
    my $assocs = $domain->associations // {};
    my $prefix = '';
    for my $step (@parts) {
        $prefix = $prefix ne '' ? "$prefix.$step" : $step;
        my $assoc = $assocs->{$prefix};
        return 1
          if blessed($assoc)
          && $assoc->can('cardinality')
          && ( $assoc->cardinality // '' ) eq 'many';
        return 1
          if ref($assoc) eq 'HASH' && ( $assoc->{cardinality} // '' ) eq 'many';
    }
    return 0;
}

sub enforce {
    my ( $class, $domain, $query, $query_sources, $capabilities ) = @_;
    return if $INTERNAL;
    return unless blessed($domain) && $domain->isa('Selecto::Domain');
    my $eff_caps =
      defined($capabilities) ? $capabilities
      : (
        $domain->can('caller_capabilities') ? $domain->caller_capabilities
        : []
      );
    my %caps =
        ref($eff_caps) eq 'HASH'  ? %$eff_caps
      : ref($eff_caps) eq 'ARRAY' ? map { $_ => 1 } @$eff_caps
      :                             ();

    for my $sel ( @{ $query->selections // [] } ) {
        _check_selection( $domain, $sel, $query_sources, \%caps );
    }

    if ( defined( my $pred = $query->predicate ) ) {
        _check_predicate( $domain, $pred, $query_sources, \%caps );
    }

    for my $grp ( @{ $query->groups // [] } ) {
        _check_visible( $domain, $grp, $query_sources, \%caps );
        if (   blessed($grp)
            && $grp->isa('Selecto::Expression')
            && $grp->kind eq 'field' )
        {
            my $path = $grp->arguments->[0];
            next
              if $path =~ /\A([^.]+)\.[^.]+\z/
              && $query_sources
              && exists $query_sources->{$1};
            my $meta = $domain->_field_metadata_view($path);
            Selecto::Error->throw(
                'invalid_query',
                "field $path is not groupable",
                { field => $path, reason => 'not_groupable' }
            ) if _flag_false( $meta, 'groupable' );
            Selecto::Error->throw(
                'invalid_query',
                "field $path is not selectable",
                { field => $path, reason => 'not_selectable' }
            ) if _flag_false( $meta, 'selectable' );
        }
    }

    my $has_groups = @{ $query->groups // [] } ? 1 : 0;
    my %shown_ways;
    if ( !$has_groups ) {
        for my $sel ( @{ $query->selections // [] } ) {
            next unless blessed($sel) && $sel->isa('Selecto::Expression');
            next
              if $sel->kind eq 'related_collection'
              || $sel->kind eq 'related_rows';
            for my $sp ( Selecto::Expression->field_references($sel) ) {
                $shown_ways{ _way_to($sp) } = 1;
            }
        }
    }

    for my $ord ( @{ $query->orders // [] } ) {
        my $expr = $ord->[0];
        if (   blessed($expr)
            && $expr->isa('Selecto::Expression')
            && $expr->kind eq 'field' )
        {
            my $path = $expr->arguments->[0];
            if (
                !$has_groups
                && !(
                       $path =~ /\A([^.]+)\.[^.]+\z/
                    && $query_sources
                    && exists $query_sources->{$1}
                )
                && _traverses_many( $domain, $path )
                && !$shown_ways{ _way_to($path) }
              )
            {
                Selecto::Error->throw(
                    'invalid_query',
"ordering by $path along a many association requires selecting a field of that association",
                    { field => $path, reason => 'order_many' }
                );
            }
        }
        next if blessed($expr) && $expr->{_domain_authored};
        _check_visible( $domain, $expr, $query_sources, \%caps );
        if (   blessed($expr)
            && $expr->isa('Selecto::Expression')
            && $expr->kind eq 'field' )
        {
            _check_sortable( $domain, $expr->arguments->[0], $query_sources );
        }
        elsif ( _is_v3_domain($domain)
            && blessed($expr)
            && $expr->isa('Selecto::Expression') )
        {
            for my $path ( Selecto::Expression->field_references($expr) ) {
                _check_sortable( $domain, $path, $query_sources );
            }
        }
    }

    return 1;
}

1;
