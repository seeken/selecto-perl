package Selecto::Telemetry::OpenTelemetry;
use Selecto::DieScope ();
use 5.034;
use strict;
use warnings;

# This module alone loads the optional CPAN API. Core never requires it.
use OpenTelemetry ();
use OpenTelemetry::Constants
  qw(SPAN_KIND_INTERNAL SPAN_KIND_CLIENT SPAN_KIND_SERVER SPAN_STATUS_ERROR);
use OpenTelemetry::Context            ();
use OpenTelemetry::Trace              ();
use OpenTelemetry::Trace::SpanContext ();
our $RECORD;

sub new {
    my ( $class, %o ) = @_;
    my $provider = $o{provider} // OpenTelemetry->tracer_provider;
    return bless {
        tracer       => $provider->tracer( name => 'selecto.telemetry.v1' ),
        metric       => $o{metric},
        spans        => {},
        contexts     => {},
        attributes   => {},
        root_context => OpenTelemetry::Context->new
    }, $class;
}

sub observer {
    my ($self) = @_;
    return sub { $self->observe( $_[0] ) }
}

sub _context {
    my ( $trace, $span ) = @_;
    return OpenTelemetry::Context->new unless defined $span;
    my $c = OpenTelemetry::Trace::SpanContext->new(
        trace_id    => pack( 'H*', $trace ),
        span_id     => pack( 'H*', $span ),
        trace_flags =>
          OpenTelemetry::Propagator::TraceContext::TraceFlags->new(1),
        remote => 1
    );
    return OpenTelemetry::Trace->context_with_span(
        OpenTelemetry::Trace->non_recording_span($c),
        OpenTelemetry::Context->new );
}

sub observe {
    my ( $self, $r ) = @_;
    if ( $r->record_type eq 'metric' ) {
        Selecto::DieScope::host( $self->{metric}, $r ) if $self->{metric};
        return;
    }
    return unless $r->record_type eq 'span';
    $r = $r->to_hash;

    # SDK 0.102 rejects referenced attribute values, including JSON booleans.
    # Logical coercion preserves a native Perl boolean without a reference.
    my $attributes = $r->{attributes};
    $attributes->{'selecto.budget.exhausted'} =
      !!$attributes->{'selecto.budget.exhausted'}
      if ref( $attributes->{'selecto.budget.exhausted'} );
    my $id   = $r->{span_id};
    my $span = $self->{spans}{$id};
    unless ($span) {
        local $RECORD = $r;
        my $parent_id = $r->{parent_span_id};
        my $parent =
          !defined($parent_id)         ? $self->{root_context}
          : $self->{spans}{$parent_id} ? (
            $self->{contexts}{$parent_id} //=
              OpenTelemetry::Trace->context_with_span(
                $self->{spans}{$parent_id},
                $self->{root_context}
              )
          )
          : _context( $r->{trace_id}, $parent_id );
        my %k = (
            INTERNAL => SPAN_KIND_INTERNAL,
            CLIENT   => SPAN_KIND_CLIENT,
            SERVER   => SPAN_KIND_SERVER
        );
        $span = $self->{spans}{$id} = $self->{tracer}->create_span(
            name       => $r->{name},
            kind       => $k{ $r->{kind} },
            start      => $r->{start_time_unix_seconds},
            parent     => $parent,
            attributes => $r->{attributes},
            links      => [
                map {
                    {
                        context => OpenTelemetry::Trace::SpanContext->new(
                            trace_id => pack( 'H*', $_->{trace_id} ),
                            span_id  => pack( 'H*', $_->{span_id} ),
                            remote   => 1
                        )
                    }
                } @{ $r->{links} }
            ]
        );
        $self->{attributes}{$id} = $r->{attributes};
    }
    return if $r->{state} eq 'open';
    my $before  = $self->{attributes}{$id};
    my $after   = $r->{attributes};
    my @changed = map {
        exists( $before->{$_} )
          && "$before->{$_}" eq "$after->{$_}"
          ? ()
          : ( $_, $after->{$_} )
    } keys %$after;
    $span->set_attribute(@changed) if @changed;
    for my $event ( @{ $r->{events} } ) {
        $span->add_event(
            name       => $event->{name},
            attributes => { %{ $event->{attributes} } },
            timestamp  => $r->{start_time_unix_seconds}
        );
    }
    $span->set_status(SPAN_STATUS_ERROR) if $r->{status} eq 'ERROR';
    $span->end( $r->{start_time_unix_seconds} + $r->{duration_seconds} );
    delete $self->{spans}{$id};
    delete $self->{contexts}{$id};
    delete $self->{attributes}{$id};
}

# Configure a dedicated host SDK provider with this id_generator. This uses
# its documented extension seam and preserves canonical IDs, including roots.
package Selecto::Telemetry::OpenTelemetry::IDs;

sub generate_trace_id {
    die 'Selecto bridge ID used outside observer'
      unless $Selecto::Telemetry::OpenTelemetry::RECORD;
    pack( 'H*', $Selecto::Telemetry::OpenTelemetry::RECORD->{trace_id} );
}

sub generate_span_id {
    die 'Selecto bridge ID used outside observer'
      unless $Selecto::Telemetry::OpenTelemetry::RECORD;
    pack( 'H*', $Selecto::Telemetry::OpenTelemetry::RECORD->{span_id} );
}
1;
