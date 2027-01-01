package Selecto::API::Spa::Graph;

use utf8;
use 5.034;
use Mojo::Base -base, -signatures;
use B                                     ();
use JSON::PP                              ();
use POSIX                                 ();
use Digest::SHA                           qw(sha256_hex);
use Selecto::Analytics::Pipeline          ();
use Selecto::Analytics::UnitRegistry      ();
use Selecto::Analytics::TransformRegistry ();
use Selecto::API::Spa::Wire               ();
my $JSON          = JSON::PP->new->canonical->utf8;
my %REF_LINE_KEYS = map { $_ => 1 } qw(value label color axis);

sub _invalid () {
    Selecto::API::Spa::Wire->refuse( 422, 'invalid_query',
        'Graph settings are invalid.' );
}

sub _is_string ($value) {
    return
         defined($value)
      && !ref($value)
      && ( B::svref_2object( \$value )->FLAGS & B::SVf_POK );
}

sub _is_finite_number ($value) {
    return 0 unless defined($value) && !ref($value) && !_is_string($value);
    my $flags = B::svref_2object( \$value )->FLAGS;
    return 0 unless $flags & ( B::SVf_IOK | B::SVf_NOK );
    return POSIX::isfinite($value) ? 1 : 0;
}

sub _text_length ($value) {
    return length($value) + ( $value =~ tr/\x{10000}-\x{10FFFF}// );
}

sub _in_groups ( $target, $groups ) {
    return scalar grep { defined($_) && !ref($_) && $_ eq $target } @$groups;
}

sub _unit ( $field, $function ) {
    return { kind => 'count' }
      if $function =~ /\A(?:count|count_distinct|true_count|false_count)\z/;
    return { kind => 'percentage', scale => 'whole' }
      if $function eq 'true_percentage';
    return $field->{unit};
}

sub decorate ( $class, $d ) {
    for my $f ( @{ $d->{fields} } ) {
        my %transforms;
        for my $fn ( @{ $f->{aggregateFunctions} // [] } ) {
            my $unit = _unit( $f, $fn );
            next unless $unit;
            $transforms{$fn} = [
                map { $_->{id} }
                  @{ Selecto::Analytics::TransformRegistry->catalog( $unit,
                        $f->{behavior} )
                  }
            ];
        }
        $f->{graphTransforms} = \%transforms if keys %transforms;
    }
    my $catalog =
      Selecto::Analytics::TransformRegistry->catalog( { kind => 'count' },
        'flow' );
    $d->{graphTransforms} = [
        map {
            my $t = $_;
            +{
                id                  => $t->{id},
                label               => $t->{label},
                result              => $t->{result},
                requiresOrderedAxis => $t->{requires_ordered_axis}
                ? JSON::PP::true
                : JSON::PP::false,
                parameters => $t->{parameters} // {}
            }
        } @$catalog
    ];
}

sub validate ( $class, $s, $max_series = 12, $descriptor = undef ) {
    my $graph = $s->{graph} // {};
    _invalid() unless ref($graph) eq 'HASH';
    my $palette_name;
    if ( exists( $graph->{palette} ) && defined( $graph->{palette} ) ) {
        _invalid()
          unless _is_string( $graph->{palette} )
          && $graph->{palette} =~ /\A[a-z][a-z0-9_-]{0,31}\z/;
        if (   ref($descriptor) eq 'HASH'
            && ref( $descriptor->{graphPalettes} ) eq 'HASH' )
        {
            _invalid()
              unless exists $descriptor->{graphPalettes}{ $graph->{palette} };
        }
        $palette_name = $graph->{palette};
    }
    my $chart = exists( $graph->{chartType} ) ? $graph->{chartType} : 'bar';
    _invalid()
      unless _is_string($chart)
      && $chart =~
/\A(?:bar|horizontal_bar|stacked_bar|line|area|pie|doughnut|scatter|dumbbell)\z/;
    _invalid()
      if exists( $graph->{showTable} )
      && !JSON::PP::is_bool( $graph->{showTable} );
    my $value_scale;
    if ( exists( $graph->{valueScale} ) ) {
        _invalid()
          unless _is_string( $graph->{valueScale} )
          && $graph->{valueScale} =~ /\A(?:linear|log)\z/;
        $value_scale = $graph->{valueScale};
    }
    my $x_scale;
    if ( exists( $graph->{xScale} ) ) {
        _invalid()
          unless _is_string( $graph->{xScale} )
          && $graph->{xScale} =~ /\A(?:linear|log)\z/;
        $x_scale = $graph->{xScale};
    }
    my $show_values;
    if ( exists( $graph->{showValues} ) ) {
        _invalid() unless JSON::PP::is_bool( $graph->{showValues} );
        $show_values = $graph->{showValues} ? JSON::PP::true : JSON::PP::false;
    }
    my $relative_multiplier;
    if ( exists( $graph->{relativeMultiplier} )
        && defined( $graph->{relativeMultiplier} ) )
    {
        _invalid()
          unless _is_string( $graph->{relativeMultiplier} )
          && $graph->{relativeMultiplier} =~ /\A(?:min|max)\z/;
        $relative_multiplier = $graph->{relativeMultiplier};
    }
    my @groups = ref( $s->{groupBy} ) eq 'ARRAY'  ? @{ $s->{groupBy} }    : ();
    my @aggs = ref( $s->{aggregates} ) eq 'ARRAY' ? @{ $s->{aggregates} } : ();
    my $breakout = $graph->{seriesGroup};
    $breakout //= $graph->{series} if @groups == 2;
    _invalid()
      if defined($breakout)
      && ( !_is_string($breakout) || !_in_groups( $breakout, \@groups ) );
    my $color_by;
    if ( exists( $graph->{colorBy} ) ) {
        _invalid()
          unless _is_string( $graph->{colorBy} )
          && _in_groups( $graph->{colorBy}, \@groups )
          && ( !defined($breakout) || $graph->{colorBy} ne $breakout );
        $color_by = $graph->{colorBy};
    }
    my $pattern_by;
    if ( exists( $graph->{patternBy} ) ) {
        _invalid()
          unless _is_string( $graph->{patternBy} )
          && _in_groups( $graph->{patternBy}, \@groups )
          && ( !defined($breakout) || $graph->{patternBy} ne $breakout );
        $pattern_by = $graph->{patternBy};
    }
    my $color_palette;
    if ( exists( $graph->{colorPalette} ) ) {
        my $palette = $graph->{colorPalette};
        _invalid()
          unless ref($palette) eq 'HASH' && scalar( keys %$palette ) <= 64;
        for my $k ( keys %$palette ) {
            my $v = $palette->{$k};
            _invalid()
              unless _text_length($k) <= 80
              && $k !~ /[\x00-\x1f\x7f]/
              && _is_string($v)
              && $v =~ /\A#[0-9a-fA-F]{6}\z/;
        }
        $color_palette = $palette;
    }
    my $reference_lines;
    if ( exists( $graph->{referenceLines} ) ) {
        my $refs = $graph->{referenceLines};
        _invalid() unless ref($refs) eq 'ARRAY' && @$refs <= 8;
        my @clean;
        for my $r (@$refs) {
            _invalid()
              unless ref($r) eq 'HASH'
              && !grep { !$REF_LINE_KEYS{$_} } keys %$r;
            _invalid()
              unless exists( $r->{value} ) && _is_finite_number( $r->{value} );
            _invalid()
              if exists( $r->{label} )
              && (!_is_string( $r->{label} )
                || _text_length( $r->{label} ) > 128
                || $r->{label} =~ /[\x00-\x1f\x7f]/ );
            _invalid()
              if exists( $r->{axis} )
              && ( !_is_string( $r->{axis} )
                || $r->{axis} !~ /\A(?:left|right)\z/ );
            _invalid()
              if exists( $r->{color} )
              && (!_is_string( $r->{color} )
                || _text_length( $r->{color} ) > 64
                || $r->{color} =~ /[\x00-\x1f\x7f]/ );
            push @clean,
              {
                value => 0 + $r->{value},
                ( exists( $r->{label} ) ? ( label => $r->{label} ) : () ),
                ( exists( $r->{color} ) ? ( color => $r->{color} ) : () ),
                ( exists( $r->{axis} )  ? ( axis  => $r->{axis} )  : () ),
              };
        }
        $reference_lines = \@clean;
    }
    my $settings = exists( $graph->{measures} ) ? $graph->{measures} : [];
    _invalid()
      unless ref($settings) eq 'ARRAY'
      && @$settings <= @aggs
      && @$settings <= $max_series;
    my %ids;
    for my $i ( 0 .. $#$settings ) {
        my $setting = $settings->[$i];
        _invalid() unless ref($setting) eq 'HASH';
        my $id =
          defined( $setting->{seriesId} )
          ? $setting->{seriesId}
          : 'series_' . ( $i + 1 );
        _invalid()
          unless _is_string($id)
          && $id =~ /\A[a-z][a-z0-9_]{0,63}\z/
          && !$ids{$id}++;
        my $style =
          defined( $setting->{chartType} ) ? $setting->{chartType} : 'auto';
        my $axis = defined( $setting->{axis} ) ? $setting->{axis} : 'auto';
        _invalid()
          unless _is_string($style)
          && $style =~ /\A(?:auto|bar|line|area|tail)\z/
          && _is_string($axis)
          && $axis =~ /\A(?:auto|left|right)\z/;
        _invalid()
          if defined( $setting->{color} )
          && ( !_is_string( $setting->{color} )
            || $setting->{color} !~ /\A#[0-9a-fA-F]{6}\z/ );
        _invalid()
          if defined( $setting->{stack} )
          && ( !_is_string( $setting->{stack} )
            || $setting->{stack} !~ /\A(?:[a-z][a-z0-9_]{0,31})?\z/ );

        if ( defined( my $t = $setting->{transform} ) ) {
            _invalid()
              unless ref($t) eq 'HASH'
              && defined( $t->{type} )
              && _is_string( $t->{type} );
        }
    }
    return {
        graph               => $graph,
        chart               => $chart,
        groups              => \@groups,
        breakout            => $breakout,
        settings            => $settings,
        value_scale         => $value_scale,
        x_scale             => $x_scale,
        show_values         => $show_values,
        relative_multiplier => $relative_multiplier,
        color_by            => $color_by,
        pattern_by          => $pattern_by,
        color_palette       => $color_palette,
        palette             => $palette_name,
        reference_lines     => $reference_lines,
    };
}

sub shape ( $class, $entry, $request, $result, $max_series = 12 ) {
    my $s = $request->{state};
    my $v = $class->validate( $s, $max_series, $entry->{descriptor} );
    my ( $graph, $chart, $breakout, $settings ) =
      @{$v}{qw(graph chart breakout settings)};
    my ( $color_by, $pattern_by, $color_palette ) =
      @{$v}{qw(color_by pattern_by color_palette)};
    my @groups  = @{ $v->{groups} };
    my %styling = map { $_ => 1 } grep { defined } ( $color_by, $pattern_by );
    my @non_breakout = grep { !defined($breakout) || $_ ne $breakout } @groups;
    my @axis_fields  = grep { !$styling{$_} } @non_breakout;
    my @label_fields = @axis_fields ? @axis_fields : @non_breakout;
    my ( @keys, @labels, @axis_rows, @breaks, %label_seen, %break_seen,
        %index );
    my $rows = $result->{rows};

    for my $i ( 0 .. $#$rows ) {
        my $r            = $rows->[$i];
        my @label_values = map { $r->{$_} } @label_fields;
        my $key          = $JSON->encode( \@label_values );
        unless ( $label_seen{$key}++ ) {
            push @keys,      $key;
            push @axis_rows, $r;
            push @labels,
              @label_values
              ? join( ' · ',
                map { defined($_) ? "$_" : '(null)' } @label_values )
              : 'Total';
        }
        my $group = defined($breakout) ? $r->{$breakout} : undef;
        my $gkey  = $JSON->encode($group);
        push @breaks, $group unless $break_seen{$gkey}++;
        $index{$key}{$gkey} = $i;
    }
    @breaks = (undef) if !@breaks && !defined($breakout);
    my ( @series, %ids );
    for my $i ( 0 .. $#{ $s->{aggregates} // [] } ) {
        my $a       = $s->{aggregates}[$i];
        my $setting = $settings->[$i] // {};
        my $id =
          defined( $setting->{seriesId} )
          ? $setting->{seriesId}
          : 'series_' . ( $i + 1 );
        _invalid() if $ids{$id}++;
        my $style =
          defined( $setting->{chartType} ) ? $setting->{chartType} : 'auto';
        my $axis   = defined( $setting->{axis} ) ? $setting->{axis} : 'auto';
        my $column = $result->{columns}[ @groups + $i ];
        my $field  = $entry->{fields}{ $a->{field} };
        my $unit   = _unit( $field, $a->{function} );

        for my $group (@breaks) {
            my $gkey    = $JSON->encode($group);
            my @indexes = map { $index{$_}{$gkey} } @keys;
            my @raw = map { defined($_) ? $rows->[$_]{ $column->{id} } : undef }
              @indexes;
            my ( $values, $output, $transform ) = ( \@raw, $unit, undef );
            if ( my $t = $setting->{transform} ) {
                my %parameters =
                  map { exists( $t->{$_} ) ? ( $_ => $t->{$_} ) : () }
                  qw(window alpha);
                $parameters{window} //= 3 if $t->{type} eq 'moving_average';
                $transform = { type => $t->{type}, parameters => \%parameters };
                my $applied = eval {
                    Selecto::Analytics::Pipeline->apply( \@raw, [$transform],
                        $unit, $field->{behavior} );
                };
                _invalid() unless $applied;
                $values = [ map { $_->{value} } @{ $applied->{points} } ];
                $output = $applied->{unit};
            }
            push @series, {
                id => defined($breakout)
                ? $id . '__' . substr( sha256_hex($gkey), 0, 12 )
                : $id,
                measure => $column->{id},
                name    => $column->{label}
                  . (
                    defined($breakout) ? ' · ' . ( $group // '(null)' ) : ''
                  ),
                chartType => $style eq 'auto'
                ? ( $chart =~ /\A(?:line|area)\z/ ? $chart : 'bar' )
                : $style,
                axis      => $axis,
                values    => $values,
                rawValues => \@raw,
                rows      => \@indexes,
                ( defined($breakout) ? ( groupValue => $group )     : () ),
                ( $unit              ? ( rawUnit    => $unit )      : () ),
                ( $output            ? ( unit       => $output )    : () ),
                ( $transform         ? ( transform  => $transform ) : () ),
                map {
                    defined( $setting->{$_} )
                      && length( $setting->{$_} )
                      ? ( $_ => $setting->{$_} )
                      : ()
                } qw(color stack)
            };
        }
    }
    _invalid() if @series > $max_series;
    my %axis_units;
    my $signature = sub ($s) { $JSON->encode( $s->{unit} ) };
    for my $s ( grep { $_->{axis} ne 'auto' } @series ) {
        my $key = $s->{axis};
        _invalid()
          if exists( $axis_units{$key} )
          && $axis_units{$key} ne $signature->($s);
        $axis_units{$key} = $signature->($s);
    }
    for my $s ( grep { $_->{axis} eq 'auto' } @series ) {
        my ($axis) = grep {
            exists( $axis_units{$_} ) && $axis_units{$_} eq $signature->($s)
        } qw(left right);
        ($axis) = grep { !exists( $axis_units{$_} ) } qw(left right)
          unless $axis;
        _invalid() unless $axis;
        $axis_units{$axis} = $signature->($s);
        $s->{axis} = $axis;
    }
    my @axes = map {
        my $axis = $_;
        my ($s) = grep { $_->{axis} eq $axis } @series;
        $s ? ( { id => $axis, $s->{unit} ? ( unit => $s->{unit} ) : () } ) : ()
    } qw(left right);
    my @point_colors;
    if ( defined($color_by) ) {
        for my $r (@axis_rows) {
            my $raw = $r->{$color_by};
            if ( !defined($raw) ) {
                push @point_colors, undef;
                next;
            }
            my $key =
              JSON::PP::is_bool($raw) ? ( $raw ? 'true' : 'false' ) : "$raw";
            if ( $color_palette && defined( $color_palette->{$key} ) ) {
                push @point_colors, $color_palette->{$key};
            }
            elsif ( $key =~ /\A#[0-9a-fA-F]{6}\z/ ) {
                push @point_colors, $key;
            }
            else {
                push @point_colors, undef;
            }
        }
    }
    my @point_patterns;
    if ( defined($pattern_by) ) {
        for my $r (@axis_rows) {
            my $raw   = $r->{$pattern_by};
            my $hatch = defined($raw)
              && ( ( JSON::PP::is_bool($raw) && $raw )
                || ( !ref($raw) && ( "$raw" eq '1' || "$raw" eq 'true' ) ) );
            push @point_patterns, $hatch ? 'hatch' : undef;
        }
    }
    my $palette_name = $v->{palette};
    my $palette_colors =
      defined($palette_name)
      && ref( $entry->{descriptor}{graphPalettes} ) eq 'HASH'
      ? $entry->{descriptor}{graphPalettes}{$palette_name}
      : undef;
    if ( ref($palette_colors) eq 'ARRAY' && @$palette_colors ) {
        for my $idx ( 0 .. $#series ) {
            next
              if defined( $series[$idx]{color} )
              && length( $series[$idx]{color} );
            $series[$idx]{color} = $palette_colors->[ $idx % @$palette_colors ];
        }
    }
    $result->{chart} = {
        labels => \@labels,
        series => [
            map {
                +{
                    name   => $_->{name},
                    values =>
                      [ map { defined($_) ? 0 + $_ : 0 } @{ $_->{rawValues} } ]
                }
            } @series
        ]
    };
    $result->{graph} = {
        chartType   => $chart,
        showTable   => $graph->{showTable} ? JSON::PP::true : JSON::PP::false,
        labels      => \@labels,
        labelFields => \@label_fields,
        axes        => \@axes,
        series      => \@series,
        ( defined($palette_name) ? ( palette => $palette_name ) : () ),
        (
            defined($breakout)
            ? (
                seriesGroup => {
                    field  => $breakout,
                    label  => $entry->{fields}{$breakout}{label},
                    values => \@breaks
                }
              )
            : ()
        ),
        (
            defined( $v->{value_scale} ) ? ( valueScale => $v->{value_scale} )
            : ()
        ),
        ( defined( $v->{x_scale} ) ? ( xScale => $v->{x_scale} ) : () ),
        (
            defined( $v->{show_values} ) ? ( showValues => $v->{show_values} )
            : ()
        ),
        (
            defined( $v->{relative_multiplier} )
            ? ( relativeMultiplier => $v->{relative_multiplier} )
            : ()
        ),
        (
            defined($color_by)
            ? ( colorBy => $color_by, pointColors => \@point_colors )
            : ()
        ),
        (
            defined($pattern_by)
            ? ( patternBy => $pattern_by, pointPatterns => \@point_patterns )
            : ()
        ),
        (
            defined( $v->{reference_lines} )
            ? ( referenceLines => $v->{reference_lines} )
            : ()
        )
    };
}
1;

=head1 NAME

Selecto::API::Spa::Graph - internal SPA graph shaping

=head1 DESCRIPTION

Decorates descriptors and shapes native analytical results for
L<Selecto::API::Spa>. Hosts use that public API rather than this helper.

=cut
