package Selecto::Telemetry::Stream;
use strict;
use warnings;
use Selecto::Telemetry ();

sub attach {
    my ( $class, $stream, $op ) = @_;
    $stream->{_telemetry_parent} = $op;
    return $stream;
}

sub next {
    my ( $class, $self, $work ) = @_;
    return $work->() if $self->{closed};
    my $op   = $self->{_telemetry_parent};
    my $span = $self->{_telemetry_stream} //=
      $op->{telemetry}->start( stream => { parent => $op->context } );
    $span->publish unless $self->{_telemetry_started}++;
    my ( $row, $ok, $err );
    local $self->{_telemetry_in_next} = 1;
    $span->activate(
        sub {
            $ok  = eval { $row = $work->(); 1 };
            $err = $@;
        }
    );
    if ( !$ok ) {
        $span->fail(
            %{ Selecto::Telemetry->error_attributes( $err, 'stream' ) } );
        $span->{audit_intent} = $op->{audit_intent};
        $span->{audit_host}   = $op->{audit_host};
        $span->{termination}  = 'exception';
        $span->finish;
        die $err;
    }
    if ( defined $row ) { $span->delivered( 1, undef ) }
    else {
        $span->{audit_intent} = $op->{audit_intent};
        $span->{audit_host}   = $op->{audit_host};
        $span->finish( stream_result => 'completed' );
    }
    return $row;
}

sub close {
    my ( $class, $self, $work ) = @_;
    my ( $result, $ok, $err );
    $ok  = eval { $result = $work->(); 1 };
    $err = $@;
    my $s = $self->{_telemetry_stream};
    if ( $s && !$self->{_telemetry_in_next} && !$self->{_telemetry_abandoning} )
    {
        my $op = $self->{_telemetry_parent};
        $s->{audit_intent} = $op->{audit_intent};
        $s->{audit_host}   = $op->{audit_host};
        if ($ok) {
            $s->_writable if $s->{snapshot_guard};
            $s->{record}{attributes}{'selecto.outcome'} = 'cancelled';
            $s->finish( stream_result => 'cancelled' );
        }
        else {
            $s->fail(
                %{ Selecto::Telemetry->error_attributes( $err, 'stream' ) } );
            $s->finish;
        }
    }
    die $err unless $ok;
    return $result;
}
1;
