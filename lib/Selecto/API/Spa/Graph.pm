package Selecto::API::Spa::Graph;

use utf8;
use 5.034;
use Mojo::Base -base, -signatures;
use JSON::PP ();
use Digest::SHA qw(sha256_hex);
use Selecto::Analytics::Pipeline ();
use Selecto::Analytics::UnitRegistry ();
use Selecto::Analytics::TransformRegistry ();
use Selecto::API::Spa::Wire ();
my $JSON = JSON::PP->new->canonical->utf8;

sub _invalid () { Selecto::API::Spa::Wire->refuse(422, 'invalid_query', 'Graph settings are invalid.') }
sub _unit ($field, $function) {
    return {kind => 'count'} if $function =~ /\A(?:count|count_distinct|true_count|false_count)\z/;
    return {kind => 'percentage', scale => 'whole'} if $function eq 'true_percentage';
    return $field->{unit};
}
sub decorate ($class, $d) {
    for my $f (@{$d->{fields}}) {
        my %transforms;
        for my $fn (@{$f->{aggregateFunctions} // []}) {
            my $unit = _unit($f, $fn);
            next unless $unit;
            $transforms{$fn} = [map { $_->{id} } @{Selecto::Analytics::TransformRegistry->catalog($unit, $f->{behavior})}];
        }
        $f->{graphTransforms} = \%transforms if keys %transforms;
    }
    my $catalog = Selecto::Analytics::TransformRegistry->catalog({kind => 'count'}, 'flow');
    $d->{graphTransforms} = [map {
        my $t = $_;
        +{id => $t->{id}, label => $t->{label}, result => $t->{result},
            requiresOrderedAxis => $t->{requires_ordered_axis} ? JSON::PP::true : JSON::PP::false,
            parameters => $t->{parameters} // {}}
    } @$catalog];
}

sub shape ($class, $entry, $request, $result) {
    my $s = $request->{state};
    my $graph = $s->{graph} // {};
    _invalid() unless ref($graph) eq 'HASH';
    my $chart = $graph->{chartType} // 'bar';
    _invalid() unless !ref($chart) && $chart =~ /\A(?:bar|horizontal_bar|stacked_bar|line|area|pie|doughnut|scatter)\z/;
    _invalid() if exists($graph->{showTable}) && !JSON::PP::is_bool($graph->{showTable});
    my @groups = @{$s->{groupBy} // []};
    my $breakout = $graph->{seriesGroup};
    $breakout //= $graph->{series} if @groups == 2;
    _invalid() if defined($breakout) && (ref($breakout) || !grep { $_ eq $breakout } @groups);
    my @label_fields = grep { !defined($breakout) || $_ ne $breakout } @groups;
    my $settings = $graph->{measures} // [];
    _invalid() unless ref($settings) eq 'ARRAY' && @$settings <= @{$s->{aggregates} // []};
    my (@keys, @labels, @breaks, %label_seen, %break_seen, %index);
    my $rows = $result->{rows};
    for my $i (0 .. $#$rows) {
        my $r = $rows->[$i];
        my @label_values = map { $r->{$_} } @label_fields;
        my $key = $JSON->encode(\@label_values);
        unless ($label_seen{$key}++) {
            push @keys, $key;
            push @labels, @label_values ? join(' · ', map { defined($_) ? "$_" : '(null)' } @label_values) : 'Total';
        }
        my $group = defined($breakout) ? $r->{$breakout} : undef;
        my $gkey = $JSON->encode($group);
        push @breaks, $group unless $break_seen{$gkey}++;
        $index{$key}{$gkey} = $i;
    }
    @breaks = (undef) if !@breaks && !defined($breakout);
    my (@series, %ids);
    for my $i (0 .. $#{$s->{aggregates} // []}) {
        my $a = $s->{aggregates}[$i];
        my $setting = $settings->[$i] // {};
        _invalid() unless ref($setting) eq 'HASH';
        my $id = $setting->{seriesId} // 'series_' . ($i + 1);
        _invalid() unless !ref($id) && $id =~ /\A[a-z][a-z0-9_]{0,63}\z/ && !$ids{$id}++;
        my $style = $setting->{chartType} // 'auto';
        my $axis = $setting->{axis} // 'auto';
        _invalid() unless !ref($style) && $style =~ /\A(?:auto|bar|line|area)\z/ && !ref($axis) && $axis =~ /\A(?:auto|left|right)\z/;
        _invalid() if defined($setting->{color}) && (ref($setting->{color}) || $setting->{color} !~ /\A#[0-9a-fA-F]{6}\z/);
        _invalid() if defined($setting->{stack}) && (ref($setting->{stack}) || $setting->{stack} !~ /\A(?:[a-z][a-z0-9_]{0,31})?\z/);
        my $column = $result->{columns}[@groups + $i];
        my $field = $entry->{fields}{$a->{field}};
        my $unit = _unit($field, $a->{function});
        for my $group (@breaks) {
            my $gkey = $JSON->encode($group);
            my @indexes = map { $index{$_}{$gkey} } @keys;
            my @raw = map { defined($_) ? $rows->[$_]{$column->{id}} : undef } @indexes;
            my ($values, $output, $transform) = (\@raw, $unit, undef);
            if (my $t = $setting->{transform}) {
                _invalid() unless ref($t) eq 'HASH' && defined($t->{type});
                my %parameters = map { exists($t->{$_}) ? ($_ => $t->{$_}) : () } qw(window alpha);
                $parameters{window} //= 3 if $t->{type} eq 'moving_average';
                $transform = {type => $t->{type}, parameters => \%parameters};
                my $applied = eval { Selecto::Analytics::Pipeline->apply(\@raw, [$transform], $unit, $field->{behavior}) };
                _invalid() unless $applied;
                $values = [map { $_->{value} } @{$applied->{points}}];
                $output = $applied->{unit};
            }
            push @series, {id => defined($breakout) ? $id . '__' . substr(sha256_hex($gkey), 0, 12) : $id,
                measure => $column->{id}, name => $column->{label} . (defined($breakout) ? ' · ' . ($group // '(null)') : ''),
                chartType => $style eq 'auto' ? ($chart =~ /\A(?:line|area)\z/ ? $chart : 'bar') : $style,
                axis => $axis, values => $values, rawValues => \@raw, rows => \@indexes,
                (defined($breakout) ? (groupValue => $group) : ()),
                ($unit ? (rawUnit => $unit) : ()), ($output ? (unit => $output) : ()),
                ($transform ? (transform => $transform) : ()),
                map { defined($setting->{$_}) && length($setting->{$_}) ? ($_ => $setting->{$_}) : () } qw(color stack)};
        }
    }
    _invalid() if @series > 12;
    my %axis_units;
    my $signature = sub ($s) { $JSON->encode($s->{unit}) };
    for my $s (grep { $_->{axis} ne 'auto' } @series) {
        my $key = $s->{axis};
        _invalid() if exists($axis_units{$key}) && $axis_units{$key} ne $signature->($s);
        $axis_units{$key} = $signature->($s);
    }
    for my $s (grep { $_->{axis} eq 'auto' } @series) {
        my ($axis) = grep { exists($axis_units{$_}) && $axis_units{$_} eq $signature->($s) } qw(left right);
        ($axis) = grep { !exists($axis_units{$_}) } qw(left right) unless $axis;
        _invalid() unless $axis;
        $axis_units{$axis} = $signature->($s);
        $s->{axis} = $axis;
    }
    my @axes = map { my $axis = $_; my ($s) = grep { $_->{axis} eq $axis } @series;
        $s ? ({id => $axis, $s->{unit} ? (unit => $s->{unit}) : ()}) : () } qw(left right);
    $result->{chart} = {labels => \@labels, series => [map { +{name => $_->{name}, values => [map { defined($_) ? 0 + $_ : 0 } @{$_->{rawValues}}]} } @series]};
    $result->{graph} = {chartType => $chart, showTable => $graph->{showTable} ? JSON::PP::true : JSON::PP::false,
        labels => \@labels, labelFields => \@label_fields, axes => \@axes, series => \@series,
        defined($breakout) ? (seriesGroup => {field => $breakout, label => $entry->{fields}{$breakout}{label}, values => \@breaks}) : ()};
}
1;

=head1 NAME

Selecto::API::Spa::Graph - internal SPA graph shaping

=head1 DESCRIPTION

Decorates descriptors and shapes native analytical results for
L<Selecto::API::Spa>. Hosts use that public API rather than this helper.

=cut
