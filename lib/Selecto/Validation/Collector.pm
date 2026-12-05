package Selecto::Validation::Collector;
use 5.034;
use strict;
use warnings;

# One dynamically scoped collector owns a complete check, including nested
# native validators. Ordinary load calls have no collector and throw normally.
our $CURRENT;
sub current { $CURRENT }
sub new     { bless { findings => $_[1], relations => {}, path => [] }, $_[0] }
sub count   { scalar @{ $_[0]{findings} } }
sub errors  { $_[0]{findings} }
sub path    { $_[0]{path} }
sub relations { $_[0]{relations} }

sub scope {
    my ( $class, $findings, $translate, $run ) = @_;
    local $CURRENT = $class->new($findings);
    $CURRENT->{translate} = $translate;
    return $run->();
}

sub capture {
    my ( $class, $run, $path ) = @_;
    return $run->() unless $CURRENT;
    local $CURRENT->{path} = $path // $CURRENT->{path};
    my $value = eval { $run->() };
    if ( my $error = $@ ) {
        push @{ $CURRENT->{findings} },
          @{ $CURRENT->{translate}->( $error, $CURRENT->{path} ) };
    }
    return $value;
}
1;

=head1 NAME

Selecto::Validation::Collector - scoped collection for shared admission stages

=head1 INTERFACE

C<capture($callback, $path)> runs a validation stage. With no current collector,
it propagates the native exception.
C<scope($findings, $translate, $callback)> owns the dynamic scope for one
complete check. The caller supplies exception translation. Within that scope,
independent failures append to the collector, and failed prerequisites can be
detected with C<count>. The collector neither chooses diagnostic codes nor
depends on domain validation. Relations and paths are per-check metadata, never retained on
the domain or included in fingerprints.

=cut
