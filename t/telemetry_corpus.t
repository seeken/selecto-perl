use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP    ();
use Digest::SHA qw(sha256_hex);
use Storable    qw(dclone);
use lib 'script/lib';
use Selecto::Telemetry::Corpus;
my $dir = $ENV{SELECTO_PROTOCOL_DIR} // '../selecto-protocol';
open my $fh, '<:raw', "$dir/spec/fixtures/telemetry/cases.v1.json"
  or plan skip_all => 'protocol telemetry corpus unavailable';
local $/;
my $corpus = JSON::PP->new->utf8->decode(<$fh>);
close $fh;

for my $case ( @{ $corpus->{cases} } ) {
    subtest $case->{id} => sub {
        my ( $observed, $baseline ) = ( {}, {} );
        my $o = Selecto::Telemetry::Corpus->observe(
            { id => $case->{id}, scenario => $case->{scenario} }, $observed );
        my $disabled = dclone( $case->{scenario} );
        @{ $disabled->{config} }{qw(observer sdk audit)} = ( 0, 0, 0 );
        Selecto::Telemetry::Corpus->observe(
            { id => $case->{id}, scenario => $disabled }, $baseline );
        ok( delete( $observed->{restored} ),
            'active context restored at operation and outer boundaries' );
        ok( delete( $baseline->{restored} ),
            'uninstrumented baseline context restored' );
        is_deeply( $observed, $baseline,
            'caller result, failure and stream delivery match disabled baseline'
        );
        like( $o->{evidence}{result}{instrumented},
            qr/\Asha256:[0-9a-f]{64}\z/,
            'caller outcome is represented only by a SHA-256 digest' );
        is(
            $o->{evidence}{result}{instrumented},
            $o->{evidence}{result}{uninstrumented},
            'paired disabled baseline digest matches'
        );

        if ( $case->{id} eq 'T001' ) {
            is(
                $o->{evidence}{result}{instrumented},
                'sha256:'
                  . sha256_hex(
'{"kind":"result","value":{"returns":[{"failure":"","result":{"bytes":20,"rows":2}}]}}'
                  ),
'success digest commits to the independently specified caller outcome'
            );
        }
        ok( @{ $o->{evidence}{context} }, 'context evidence emitted' );
        for my $c ( @{ $o->{evidence}{context} } ) {
            is_deeply( $c->{after}, $c->{before},
                'restored context: ' . $c->{path} );
        }
        ok( @{ $o->{evidence}{lifecycles} },
            'start hooks capture lifecycles regardless of sampling' );
        for my $l ( @{ $o->{evidence}{lifecycles} } ) {
            ok( $l->{end_offset_s} >= $l->{start_offset_s},
                'monotonic hook interval' )
              if exists $l->{end_offset_s};
        }
        if ( $case->{id} eq 'T034' ) {
            is( scalar @{ $o->{spans} }, 0, 'unsampled case exports no spans' );
            is( scalar @{ $o->{evidence}{lifecycles} },
                5, 'unsampled hooks capture five closed lifecycles' );
        }
        if ( $case->{id} eq 'T018' ) {
            my ($stream) =
              grep { $_->{role} eq 'stream' } @{ $o->{evidence}{lifecycles} };
            ok(
                !exists $stream->{end_offset_s},
                'abandoned lifecycle remains open'
            );
        }
        my $e = $case->{expected};
        is(
            scalar @{ $o->{spans} },
            scalar @{ $e->{spans} },
            'exact role count'
        );
        is_deeply(
            [ sort map { $_->{role} } @{ $o->{spans} } ],
            [ sort map { $_->{role} } @{ $e->{spans} } ],
            'role multiset'
        );
        is(
            scalar @{ $o->{audit_records} },
            $e->{audit}{count},
            'audit attempt count'
        );
        my $text = JSON::PP->new->canonical->encode($o);

        for my $canary ( values %{ $corpus->{privacy}{canaries} } ) {
            unlike( $text, qr/\Q$canary\E/i, 'source canary absent' );
        }
        my %sum;
        for ( @{ $o->{metrics} } ) {
            $sum{ $_->{name} } += $_->{value} if $_->{instrument} eq 'Counter';
        }
        for ( @{ $e->{metrics} } ) {
            next unless $_->{instrument} eq 'Counter';
            is( $sum{ $_->{name} } // 0,
                $_->{value}, $_->{name} . ' accounting' );
        }
        for my $s ( @{ $o->{spans} } ) {
            ok(
                $s->{trace_id} =~ /\A[0-9a-f]{32}\z/
                  && $s->{trace_id} ne '0' x 32,
                'valid trace'
            );
            if ( $s->{state} eq 'ended' ) {
                ok(
                    defined( $s->{duration_seconds} )
                      && $s->{duration_seconds} >= 0,
                    'monotonic duration'
                );
            }
            else {
                ok(
                    !exists( $s->{duration_seconds} ),
                    'no invented abandoned duration'
                );
            }
        }
    }
}
done_testing;
