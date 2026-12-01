package Selecto::Telemetry::OpenTelemetry;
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
        tracer => $provider->tracer( name => 'selecto.telemetry.v1' ),
        metric => $o{metric},
        spans  => {}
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
    if ( $r->{record_type} eq 'metric' ) {
        $self->{metric}->($r) if $self->{metric};
        return;
    }
    return unless $r->{record_type} eq 'span';
    my $id   = $r->{span_id};
    my $span = $self->{spans}{$id};
    unless ($span) {
        local $RECORD = $r;
        my $parent = _context( $r->{trace_id}, $r->{parent_span_id} );
        my %k      = (
            INTERNAL => SPAN_KIND_INTERNAL,
            CLIENT   => SPAN_KIND_CLIENT,
            SERVER   => SPAN_KIND_SERVER
        );
        $span = $self->{spans}{$id} = $self->{tracer}->create_span(
            name       => $r->{name},
            kind       => $k{ $r->{kind} },
            start      => $r->{start_time_unix_seconds},
            parent     => $parent,
            attributes => { %{ $r->{attributes} } },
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
    }
    return if $r->{state} eq 'open';
    $span->set_attribute( %{ $r->{attributes} } );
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
