package Selecto::Telemetry::HTTP;
use strict;
use warnings;
use Selecto::Telemetry ();
use Encode             ();
use JSON::PP           ();

# The host supplies only a registry-selected route template. Never derive it
# from the raw path. An existing host SERVER span may be supplied for reuse.
sub request {
    my ( $class, $t, $o, $work ) = @_;
    return $work->() unless $t;
    my $parent = Selecto::Telemetry->extract( $o->{headers} // {} );
    return $t->scope(
        { surface => $o->{surface} // 'api' },
        sub {
            my $serve = sub {
                my ($s) = @_;
                local $Selecto::Telemetry::SCOPE = {
                    %{ $Selecto::Telemetry::SCOPE // {} },
                    http_server_span => $s
                };
                my $r = $o->{operation_kind}
                  ? $t->operation(
                    { operation_kind => $o->{operation_kind} },
                    sub {
                        my ($op) = @_;
                        my $response =
                          $t->scope( { reuse_operation => 1 }, $work );
                        if ( ref($response) eq 'HASH' ) {
                            if ( ( $response->{status} // 500 ) >= 400 ) {
                                my $body = eval {
                                    JSON::PP->new->utf8->decode(
                                        $response->{body} );
                                };
                                my $code =
                                     ref($body) eq 'HASH'
                                  && ref( $body->{error} ) eq 'HASH'
                                  ? $body->{error}{code}
                                  : undef;
                                my $f = $op->{child_failure} // {
                                    outcome => (
                                        $response->{status} >= 500 ? 'error'
                                        : 'rejected'
                                    ),
                                    category => (
                                        $response->{status} >= 500 ? 'internal'
                                        : 'validation'
                                    ),
                                    type => (
                                        $response->{status} >= 500 ? 'internal'
                                        : 'validation'
                                    ),
                                    refusal => 'other'
                                };
                                if ($code) {
                                    my $bounded =
                                      Selecto::Telemetry->error_attributes(
                                        bless(
                                            { code => $code },
                                            'Selecto::Telemetry::HTTP::Failure'
                                        ),
                                        'operation'
                                      );
                                    $f = $bounded
                                      if $bounded->{outcome} eq 'rejected';
                                }
                                $op->fail(%$f);
                            }
                            else {
                                my $bytes =
                                  defined( $response->{body} )
                                  && !ref( $response->{body} )
                                  ? length(
                                    utf8::is_utf8( $response->{body} )
                                    ? Encode::encode( 'UTF-8',
                                        $response->{body} )
                                    : $response->{body}
                                  )
                                  : undef;
                                $op->delivered( $op->{delivery_rows}, $bytes );
                            }
                        }
                        my $a = $op->{record}{attributes};
                        $s->domain( $a->{'selecto.domain'},
                            $a->{'selecto.domain.fingerprint'} )
                          if exists $a->{'selecto.domain'};
                        $s->shape( $a->{'selecto.query.shape'} )
                          if exists $a->{'selecto.query.shape'};
                        return $response;
                    }
                  )
                  : $work->();
                if ( ref($r) eq 'HASH' ) {
                    $s->http_status( $r->{status} );
                    if (   !$o->{operation_kind}
                        && defined( $r->{body} )
                        && !ref( $r->{body} ) )
                    {
                        my $bytes =
                            utf8::is_utf8( $r->{body} )
                          ? Encode::encode( 'UTF-8', $r->{body} )
                          : $r->{body};
                        $s->delivered( undef, length($bytes) );
                    }
                }
                return $r;
            };
            return $o->{server_span}->activate($serve) if $o->{server_span};
            return $t->run( http_server => { %$o, parent => $parent }, $serve );
        }
    );
}
1;

package Selecto::Telemetry::HTTP::Failure;
sub code { $_[0]{code} }
1;
