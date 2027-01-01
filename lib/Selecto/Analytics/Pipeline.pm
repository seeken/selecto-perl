package Selecto::Analytics::Pipeline;

use 5.034;
use strict;
use warnings;

use List::Util                            qw(min max sum);
use Selecto::Analytics::TransformRegistry ();
use Selecto::Error                        ();
use Selecto::XS                           ();

my %OP_CODE = (
    percent_of_total           => 1,
    percent_change             => 2,
    percentage_point_change    => 3,
    index_to_first             => 4,
    cumulative                 => 5,
    moving_average             => 6,
    exponential_moving_average => 7,
    min_max                    => 8,
    z_score                    => 9,
);

sub apply {
    my ( $class, $values, $transforms, $unit, $behavior ) = @_;
    my $series = $class->apply_series( $values, $transforms, $unit, $behavior );
    my $raw    = $series->{raw_values};
    my $current    = $series->{values};
    my $derivation = $series->{transforms};
    return {
        unit       => $series->{unit},
        transforms => $derivation,
        points     => [
            map {
                +{
                    raw_value  => $raw->[$_],
                    value      => $current->[$_],
                    derivation => [
                        map {
                            +{ %$_, parameters => { %{ $_->{parameters} } } }
                        } @$derivation
                    ],
                }
            } 0 .. $#$raw
        ],
    };
}

sub apply_series {
    my ( $class, $values, $transforms, $unit, $behavior ) = @_;
    Selecto::Error->throw( 'invalid_analytics',
        'analytical values must be an array' )
      unless ref($values) eq 'ARRAY';
    return _apply_source( $values, -1, $transforms, $unit, $behavior );
}

sub apply_column {
    my ( $class, $rows, $col_index, $transforms, $unit, $behavior ) = @_;
    Selecto::Error->throw( 'invalid_analytics',
        'analytical values must be an array' )
      unless ref($rows) eq 'ARRAY';
    Selecto::Error->throw( 'invalid_analytics',
        'analytical column index must be a non-negative integer' )
      unless defined($col_index)
      && !ref($col_index)
      && "$col_index" =~ /\A\d+\z/;
    return _apply_source( $rows, 0 + $col_index, $transforms, $unit,
        $behavior );
}

sub _apply_source {
    my ( $source, $col_index, $transforms, $unit, $behavior ) = @_;
    $transforms //= [];
    Selecto::Error->throw( 'invalid_analytics',
        'analytical transforms must be an array' )
      unless ref($transforms) eq 'ARRAY';
    Selecto::Error->throw( 'invalid_analytics',
        'too many analytical transforms' )
      if @$transforms > 8;

    my $current_unit = $unit;
    my @derivation;
    my @ops;
    my @specs;
    for my $requested (@$transforms) {
        my $spec = _normalize_transform($requested);
        my $type = $spec->{type};
        my $output_unit =
          Selecto::Analytics::TransformRegistry->result_unit( $type,
            $current_unit, $behavior, );
        my $param =
          $type eq 'moving_average'
          ? _integer_parameter( $spec, 'window', 2, 365 )
          : $type eq 'exponential_moving_average'
          ? _decimal_parameter( $spec, 'alpha', 0, 1, 1 )
          : 0;
        push @specs, $spec;
        push @ops,   [ $OP_CODE{$type} // 0, $param ];
        push @derivation,
          {
            type        => $type,
            parameters  => { %{ $spec->{parameters} } },
            input_unit  => $current_unit,
            output_unit => $output_unit,
          };
        $current_unit = $output_unit;
        $behavior     = undef
          unless $type eq 'moving_average'
          || $type eq 'exponential_moving_average';
    }

    if ( Selecto::XS->available ) {
        my $pair =
          $col_index < 0
          ? Selecto::XS::analytics_series( $source, \@ops )
          : Selecto::XS::analytics_column( $source, $col_index, \@ops );
        if ( defined $pair ) {
            return {
                unit       => $current_unit,
                transforms => \@derivation,
                raw_values => $pair->[0],
                values     => $pair->[1],
            };
        }
    }

    my @raw =
      $col_index < 0
      ? map { _number_or_undef($_) } @$source
      : map {
        Selecto::Error->throw( 'invalid_analytics',
            'analytical values must be an array' )
          unless ref($_) eq 'ARRAY';
        _number_or_undef( $_->[$col_index] );
      } @$source;
    my $current = \@raw;
    for my $i ( 0 .. $#specs ) {
        $current = _transform( $specs[$i]{type}, $current, $specs[$i] );
    }

    return {
        unit       => $current_unit,
        transforms => \@derivation,
        raw_values => \@raw,
        values     => $current == \@raw ? [@raw] : $current,
    };
}

sub _normalize_transform {
    my ($requested) = @_;
    $requested = { type => $requested }
      if defined($requested) && !ref($requested);
    Selecto::Error->throw( 'invalid_analytics',
        'analytical transform must be an object' )
      unless ref($requested) eq 'HASH';
    my $type = $requested->{type};
    Selecto::Error->throw( 'invalid_analytics',
        'analytical transform type is required' )
      unless defined($type) && !ref($type) && "$type" ne '';
    Selecto::Error->throw(
        'invalid_analytics',
        'analytical transform is not available',
        { transform => "$type" },
    ) unless Selecto::Analytics::TransformRegistry->has_transform("$type");
    my $parameters =
      ref( $requested->{parameters} ) eq 'HASH'
      ? { %{ $requested->{parameters} } }
      : {};
    return { type => "$type", parameters => $parameters };
}

sub _transform {
    my ( $type, $values, $spec ) = @_;
    return _percent_of_total($values)     if $type eq 'percent_of_total';
    return _previous_change( $values, 1 ) if $type eq 'percent_change';
    return _previous_change( $values, 0 ) if $type eq 'percentage_point_change';
    return _index_to_first($values)       if $type eq 'index_to_first';
    return _cumulative($values)           if $type eq 'cumulative';
    return _moving_average( $values,
        _integer_parameter( $spec, 'window', 2, 365 ) )
      if $type eq 'moving_average';
    return _exponential_moving_average( $values,
        _decimal_parameter( $spec, 'alpha', 0, 1, 1 ),
    ) if $type eq 'exponential_moving_average';
    return _min_max($values) if $type eq 'min_max';
    return _z_score($values) if $type eq 'z_score';
    Selecto::Error->throw(
        'invalid_analytics',
        'analytical transform execution is not available',
        { transform => $type },
    );
}

sub _percent_of_total {
    my ($values) = @_;
    my $total = sum( grep { defined } @$values ) // 0;
    return [ map { defined($_) && $total != 0 ? ( $_ / $total ) * 100 : undef }
          @$values ];
}

sub _previous_change {
    my ( $values, $percent ) = @_;
    my @result;
    for my $index ( 0 .. $#$values ) {
        my $value    = $values->[$index];
        my $previous = $index ? $values->[ $index - 1 ] : undef;
        push @result, !defined($value)
          || !defined($previous)
          || ( $percent && $previous == 0 ) ? undef
          : $percent ? ( ( $value - $previous ) / $previous ) * 100
          :            $value - $previous;
    }
    return \@result;
}

sub _index_to_first {
    my ($values)   = @_;
    my ($baseline) = grep { defined($_) && $_ != 0 } @$values;
    return [
        map {
            defined($_) && defined($baseline) ? ( $_ / $baseline ) * 100 : undef
        } @$values
    ];
}

sub _cumulative {
    my ($values) = @_;
    my ( $running, @result ) = (0);
    for my $value (@$values) {
        if ( defined $value ) {
            $running += $value;
            push @result, $running;
        }
        else {
            push @result, undef;
        }
    }
    return \@result;
}

sub _moving_average {
    my ( $values, $window ) = @_;
    my $n = scalar @$values;
    return [] unless $n;
    my ( @prefix_sum, @prefix_cnt, @suffix_sum, @suffix_cnt );
    for ( my $b = 0 ; $b < $n ; $b += $window ) {
        my $end = $b + $window;
        $end = $n if $end > $n;
        my ( $s, $c ) = ( 0, 0 );
        for ( my $j = $b ; $j < $end ; $j++ ) {
            my $v = $values->[$j];
            if ( defined $v ) {
                $s += $v;
                $c++;
            }
            $prefix_sum[$j] = $s;
            $prefix_cnt[$j] = $c;
        }
        ( $s, $c ) = ( 0, 0 );
        for ( my $j = $end - 1 ; $j >= $b ; $j-- ) {
            my $v = $values->[$j];
            if ( defined $v ) {
                $s += $v;
                $c++;
            }
            $suffix_sum[$j] = $s;
            $suffix_cnt[$j] = $c;
        }
    }
    my @result;
    $#result = $n - 1;
    for my $index ( 0 .. $n - 1 ) {
        if ( !defined( $values->[$index] ) ) {
            $result[$index] = undef;
            next;
        }
        my $start = $index - $window + 1;
        $start = 0 if $start < 0;
        my ( $total, $cnt );
        if ( int( $start / $window ) == int( $index / $window ) ) {
            $total = $prefix_sum[$index];
            $cnt   = $prefix_cnt[$index];
        }
        else {
            $total = $suffix_sum[$start] + $prefix_sum[$index];
            $cnt   = $suffix_cnt[$start] + $prefix_cnt[$index];
        }
        $result[$index] = $cnt ? $total / $cnt : undef;
    }
    return \@result;
}

sub _exponential_moving_average {
    my ( $values, $alpha ) = @_;
    my ( $previous, @result );
    for my $value (@$values) {
        if ( !defined $value ) {
            push @result, undef;
            next;
        }
        $previous =
          defined($previous)
          ? ( $alpha * $value ) + ( ( 1 - $alpha ) * $previous )
          : $value;
        push @result, $previous;
    }
    return \@result;
}

sub _min_max {
    my ($values) = @_;
    my @defined = grep { defined } @$values;
    return [ map { undef } @$values ] unless @defined;
    my ( $minimum, $maximum ) = ( min(@defined), max(@defined) );
    my $span = $maximum - $minimum;
    return [
        map {
            defined($_)
              && $span != 0
              ? ( ( $_ - $minimum ) / $span ) * 100
              : undef
        } @$values
    ];
}

sub _z_score {
    my ($values) = @_;
    my @defined = grep { defined } @$values;
    return [ map { undef } @$values ] unless @defined;
    my $mean      = sum(@defined) / @defined;
    my $variance  = sum( map { ( $_ - $mean )**2 } @defined ) / @defined;
    my $deviation = sqrt($variance);
    return [
        map {
            defined($_) && $deviation != 0 ? ( $_ - $mean ) / $deviation : undef
        } @$values
    ];
}

sub _integer_parameter {
    my ( $spec, $name, $minimum, $maximum ) = @_;
    my $value = $spec->{parameters}{$name};
    Selecto::Error->throw( 'invalid_analytics',
        "$name must be an integer from $minimum through $maximum",
      )
      unless defined($value)
      && !ref($value)
      && "$value" =~ /\A\d+\z/
      && $value >= $minimum
      && $value <= $maximum;
    return 0 + $value;
}

sub _decimal_parameter {
    my ( $spec, $name, $minimum, $maximum, $exclusive_minimum ) = @_;
    my $value = $spec->{parameters}{$name};
    Selecto::Error->throw( 'invalid_analytics',
        "$name must be a bounded number" )
      unless defined($value)
      && !ref($value)
      && "$value" =~ /\A-?(?:\d+(?:\.\d*)?|\.\d+)\z/
      && ( $exclusive_minimum ? $value > $minimum : $value >= $minimum )
      && $value <= $maximum;
    return 0 + $value;
}

sub _number_or_undef {
    my ($value) = @_;
    return undef unless defined $value;
    Selecto::Error->throw( 'invalid_analytics',
        'analytical series contains a non-numeric value' )
      if ref($value) || "$value" !~ /\A-?(?:\d+(?:\.\d*)?|\.\d+)\z/;
    return 0 + $value;
}

1;

__END__

=head1 NAME

Selecto::Analytics::Pipeline - apply allowlisted analytics transforms to an aggregate series

=head1 DESCRIPTION

Applies the transforms catalogued by L<Selecto::Analytics::TransformRegistry>
to a bounded, ordered aggregate series after database execution, keeping raw
values, units and derivation metadata. See F<docs/analytics-units.md> in the
distribution.

This module is an internal part of the L<Selecto> distribution. Its interface
may change without notice; applications should use the public entry points
listed in L<Selecto>.

=head1 SEE ALSO

L<Selecto>, L<Selecto::Analytics::TransformRegistry>, L<Selecto::Analytics::UnitRegistry>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
