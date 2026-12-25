package Selecto::API::ColumnLimits;

use 5.034;
use strict;
use warnings;

# What the metadata of a column permits to public requests. Every function takes
# the metadata of Selecto::Domain, which must not be modified. Host code is not
# held to these limits.

# Other names of a comparator, in the document or in a request.
my %COMPARATOR = (
    ne                    => 'neq',
    equals                => 'eq',
    not_equals            => 'neq',
    greater_than          => 'gt',
    greater_than_or_equal => 'gte',
    less_than             => 'lt',
    less_than_or_equal    => 'lte',
    is_not_null           => 'not_null',
    on                    => 'between',
    date_shortcut         => 'between',
);

# These return the number of the rows with a value, or a share of them.
my %COUNT = map { ( $_ => 1 ) }
  qw(true_count false_count true_percentage count_where bucket_count);

# The values of the column may be returned.
sub selectable {
    my ($metadata) = @_;
    return _allowed( $metadata,
        qw(selectable selectable? detail_selectable detail_selectable?) );
}

# A filter may compare the column with this operator. A day or a date shortcut
# is a range: it needs between, or gte with lt or lte.
sub comparable {
    my ( $metadata, $operator ) = @_;
    for my $listed ( _lists( $metadata, qw(comparators operators) ) ) {
        my %listed = map { ( _comparator($_) => 1 ) } @$listed;
        next if $listed{ _comparator($operator) };
        next
          if $operator =~ /\A(?:on|date_shortcut)\z/
          && $listed{gte}
          && ( $listed{lt} || $listed{lte} );
        return 0;
    }
    return 1;
}

# The aggregate may read the column.
sub aggregatable {
    my ( $metadata, $function ) = @_;
    return 0 unless _allowed( $metadata, qw(aggregatable aggregatable?) );
    for my $listed ( _lists( $metadata, qw(aggregate_functions aggregates) ) ) {
        return 0
          unless grep { $_ eq $function || $COUNT{$function} && $_ eq 'count' }
          @$listed;
    }
    return 1;
}

sub _comparator {
    my ($name) = @_;
    $name = $COMPARATOR{$name} // $name;
    return $name =~ s/\Atext_//r =~ s/_ci\z//r;
}

sub _allowed {
    my ( $metadata, @flags ) = @_;
    return !grep { exists( $metadata->{$_} ) && !$metadata->{$_} } @flags;
}

# The lists that the column declares. What is no list permits nothing.
sub _lists {
    my ( $metadata, @keys ) = @_;
    return map {
        ref($_) eq 'ARRAY' ? [ grep { defined($_) && !ref($_) } @$_ ] : []
    } grep { defined } @{$metadata}{@keys};
}

1;

__END__

=head1 NAME

Selecto::API::ColumnLimits - what a column permits to public requests

=head1 DESCRIPTION

Internal to the public routes. A column of a domain may declare
C<detail_selectable> (or C<selectable>), C<aggregatable>,
C<aggregate_functions> (or C<aggregates>) and C<comparators> (or
C<operators>). See "Limits of a column" in F<docs/http-api.md>.

=head1 SEE ALSO

L<Selecto::API::EngineHandler>, L<Selecto::API::Explorer>, L<Selecto::API::Spa>

=cut
