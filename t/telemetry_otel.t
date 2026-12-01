use 5.034;
use strict;
use warnings;
use Test::More;

BEGIN {
    plan skip_all => 'optional CPAN OpenTelemetry API/SDK absent' unless eval {
        require OpenTelemetry;
        require OpenTelemetry::SDK::Trace::TracerProvider;
        require Object::Pad;
        1;
    }
}
use Selecto::Telemetry;
use Selecto::Telemetry::OpenTelemetry;

# Local in-memory processor; never configure an exporter or network transport.
my $source = q{
use Object::Pad;
class SelectoTelemetryTestProcessor :does(OpenTelemetry::Trace::Span::Processor) {
 field @ended;
 method on_start ($span,$context) { }
 method process ($item) { }
 method on_end ($span) {push @ended,$span->snapshot}
 method shutdown ($timeout=undef) {Future->done(0)}
 method force_flush ($timeout=undef) {Future->done(0)}
 method ended { [@ended] }
}
};
eval $source;
die $@ if $@;
my $provider = OpenTelemetry::SDK::Trace::TracerProvider->new(
    id_generator => 'Selecto::Telemetry::OpenTelemetry::IDs' );
my $processor = SelectoTelemetryTestProcessor->new;
$provider->add_span_processor($processor);
my @metrics;
my $bridge = Selecto::Telemetry::OpenTelemetry->new(
    provider => $provider,
    metric   => sub { push @metrics, $_[0] }
);
my $t = Selecto::Telemetry->new( observer => $bridge->observer );
my ( $trace, $id );
$t->operation(
    {},
    sub {
        my ($s) = @_;
        ( $trace, $id ) = @{ $s->{record} }{qw(trace_id span_id)};
        $t->run( execute => {}, sub { } );
        $s->delivered( 2, undef );
    }
);
my $ended = $processor->ended;
is( scalar @$ended,             2,      'real SDK records two ended spans' );
is( $ended->[-1]->hex_trace_id, $trace, 'SDK retains canonical trace ID' );
is( $ended->[-1]->hex_span_id,  $id,    'SDK retains canonical span ID' );
is(
    $ended->[0]->parent_span_id,
    pack( 'H*', $id ),
    'SDK child parent preserved'
);
ok( @metrics >= 3, 'safe metrics handed to host metrics API callback' );
ok(
    !exists( $INC{'OpenTelemetry/Exporter/OTLP.pm'} ),
    'bridge does not load network exporter'
);
done_testing;
