use 5.034;
use strict;
use warnings;

use Test::More;
use Cpanel::JSON::XS            ();
use Selecto::Domain::V3::Decode ();
use Selecto::Domain::V3::Check  ();
use Selecto::Domain::V3::JSONSchema ();

use FindBin;
use File::Spec;

my $CASES_PATH = $ENV{SELECTO_DOMAIN_V3_CASES}
  || File::Spec->catfile( $FindBin::Bin, 'fixtures', 'domain-v3', 'domain.cases.json' );

plan skip_all => "Domain v3 cases file not found: $CASES_PATH"
  unless -f $CASES_PATH;

open my $fh, '<:raw', $CASES_PATH or die "cannot open $CASES_PATH: $!";
local $/;
my $raw = <$fh>;
close $fh;

my $fixture = Cpanel::JSON::XS->new->utf8(1)->decode($raw);
my $base    = $fixture->{base};

sub merge_patch {
    my ( $target, $patch ) = @_;
    return Selecto::Domain::V3::Decode->copy($patch) unless ref($patch) eq 'HASH';
    my %out = ref($target) eq 'HASH' ? %{ Selecto::Domain::V3::Decode->copy($target) } : ();
    for my $k ( keys %$patch ) {
        if ( !defined $patch->{$k} ) {
            delete $out{$k};
        }
        elsif ( ref( $patch->{$k} ) eq 'HASH' ) {
            $out{$k} = merge_patch( $out{$k}, $patch->{$k} );
        }
        else {
            $out{$k} = Selecto::Domain::V3::Decode->copy( $patch->{$k} );
        }
    }
    return \%out;
}

sub norm_findings {
    my ($list) = @_;
    return [ map { { code => $_->{code}, pointer => $_->{pointer} } } @{ $list // [] } ];
}

sub fmt_findings {
    my ($list) = @_;
    return Cpanel::JSON::XS->new->canonical(1)->encode( norm_findings($list) );
}

# 1. Accepted cases
for my $case ( @{ $fixture->{accepted} } ) {
    my $doc = merge_patch( $base, $case->{change} // {} );
    my $err = Selecto::Domain::V3::Check->check_raw($doc);
    is( fmt_findings($err), '[]', "accepted:$case->{id} has no errors" )
      or diag("  why: $case->{why}\n  got: " . Cpanel::JSON::XS->new->canonical(1)->encode($err));
    if ( !@$err ) {
        my $warn     = Selecto::Domain::V3::Check->warnings($doc);
        my $expected = $case->{warnings} // [];
        is( fmt_findings($warn), fmt_findings($expected), "accepted:$case->{id} warnings match" );
    }
}

# 2. Refused cases
for my $case ( @{ $fixture->{refused} } ) {
    my $doc      = merge_patch( $base, $case->{change} // {} );
    my $err      = Selecto::Domain::V3::Check->check_raw($doc);
    my $expected = $case->{findings} // [];
    is( fmt_findings($err), fmt_findings($expected), "refused:$case->{id} findings match" )
      or diag(
        "  why: $case->{why}\n  got: "
          . Cpanel::JSON::XS->new->canonical(1)->encode($err)
          . "\n  exp: "
          . fmt_findings($expected)
      );
}

# 3. Explorer cases
for my $case ( @{ $fixture->{explorer} } ) {
    my $doc = merge_patch( $base, $case->{change} // {} );
    $doc->{annotations} = { %{ $doc->{annotations} // {} }, explorer => Selecto::Domain::V3::Decode->copy( $case->{settings} ) };
    my $err      = Selecto::Domain::V3::Check->check_explorer($doc);
    my $expected = $case->{findings} // [];
    is( fmt_findings($err), fmt_findings($expected), "explorer:$case->{id} findings match" )
      or diag(
        "  why: $case->{why}\n  got: "
          . Cpanel::JSON::XS->new->canonical(1)->encode($err)
          . "\n  exp: "
          . fmt_findings($expected)
      );
}

# 4. Overlay cases
my $ov_base = $fixture->{overlays}{base};
for my $case ( @{ $fixture->{overlays}{cases} } ) {
    my $b = $case->{base_change} ? merge_patch( $ov_base, $case->{base_change} ) : Selecto::Domain::V3::Decode->copy($ov_base);
    my ( $res, $err ) = Selecto::Domain::V3::Check->compose( $b, @{ $case->{overlays} } );
    if ( $case->{findings} ) {
        is( fmt_findings($err), fmt_findings( $case->{findings} ), "overlay:$case->{id} findings match" )
          or diag(
            "  why: $case->{why}\n  got: "
              . Cpanel::JSON::XS->new->canonical(1)->encode($err)
              . "\n  exp: "
              . fmt_findings( $case->{findings} )
          );
    }
    else {
        is( fmt_findings($err), '[]', "overlay:$case->{id} accepted" )
          or diag( "  why: $case->{why}\n  got: " . Cpanel::JSON::XS->new->canonical(1)->encode($err) );
        if ( !@$err && exists $case->{result} ) {
            ok(
                Selecto::Domain::V3::JSONSchema::_equal( $res, $case->{result} ),
                "overlay:$case->{id} composed result matches"
              )
              or diag(
                "  got: " . Selecto::Domain::V3::Decode->jcs($res)
                . "\n  exp: " . Selecto::Domain::V3::Decode->jcs( $case->{result} )
              );
        }
    }
}

# 5. Beside (lookup.domain cross-domain warning) cases
if ( ref( $fixture->{beside} ) eq 'HASH' ) {
    my $other_base = $fixture->{beside}{other};
    for my $case ( @{ $fixture->{beside}{cases} // [] } ) {
        my $doc = merge_patch( $base, $case->{change} // {} );
        my @others = map { merge_patch( $other_base, $_ ) } @{ $case->{others} // [] };
        for my $each ( $doc, @others ) {
            my $err = Selecto::Domain::V3::Check->check_raw($each);
            is( fmt_findings($err), '[]', "beside:$case->{id} ($each->{name}) valid on its own" )
              or diag( "  got: " . Cpanel::JSON::XS->new->canonical(1)->encode($err) );
        }
        my $warn     = Selecto::Domain::V3::Check->beside( $doc, @others );
        my $expected = $case->{warnings} // [];
        is( fmt_findings($warn), fmt_findings($expected), "beside:$case->{id} warnings match" )
          or diag(
            "  why: $case->{why}\n  got: "
              . Cpanel::JSON::XS->new->canonical(1)->encode($warn)
              . "\n  exp: "
              . fmt_findings($expected)
          );
    }
}

# 6. Duplicate JSON keys & bounds
{
    my $dup = '{"schema_version":3,"name":"orders","name":"orders","source":{"source_table":"orders","primary_key":"id","rows":"shared","columns":{"id":{"type":"bigint"}}}}';
    my $res = Selecto::Domain::V3::Check->check($dup);
    ok( !$res->{valid}, 'duplicate top-level JSON key refused' );
    is( $res->{errors}[0]{code}, 'invalid_domain', 'duplicate JSON key gives invalid_domain' );

    my $nested_dup = '{"schema_version":3,"name":"orders","source":{"source_table":"orders","primary_key":"id","rows":"shared","columns":{"id":{"type":"bigint","hidden":true,"hidden":false}}}}';
    my $nres = Selecto::Domain::V3::Check->check($nested_dup);
    ok( !$nres->{valid}, 'duplicate nested JSON key refused' );
    is( $nres->{errors}[0]{code}, 'invalid_domain', 'duplicate nested JSON key gives invalid_domain' );
}

# 7. Raw-JSON exact IEEE-754 double check
{
    for my $num ( '0.100000000000000005', '1e500', '1e-400', '9007199254740993' ) {
        my $json = qq({"schema_version":3,"name":"orders","source":{"source_table":"orders","primary_key":"id","rows":"shared","columns":{"id":{"type":"bigint"},"rate":{"type":"float","default":$num}}}});
        my $res  = Selecto::Domain::V3::Check->check($json);
        ok( !$res->{valid}, "raw JSON non-double $num refused" );
        is( $res->{errors}[0]{code}, 'invalid_domain', "raw JSON non-double $num gives invalid_domain" );
        ok( !eval { Selecto::Domain->parse($json); 1 }, "Domain->parse refuses raw JSON non-double $num" );
    }
    my $ann_json = '{"schema_version":3,"name":"orders","annotations":{"raw":0.100000000000000005,"seed":12345678901234567891},"source":{"source_table":"orders","primary_key":"id","rows":"shared","columns":{"id":{"type":"bigint"},"rate":{"type":"float","default":0.1}}}}';
    my $ares = Selecto::Domain::V3::Check->check($ann_json);
    ok( $ares->{valid}, 'non-doubles inside annotations and exact double 0.1 accepted' );
}

# 6. Fingerprint excludes annotations
{
    my $d1 = Selecto::Domain::V3::Decode->copy($base);
    my $d2 = Selecto::Domain::V3::Decode->copy($base);
    $d2->{annotations} = { explorer => { editors => {} }, custom => [ 1, 2, 3 ] };
    my $r1 = Selecto::Domain::V3::Check->check($d1);
    my $r2 = Selecto::Domain::V3::Check->check($d2);
    ok( $r1->{valid} && $r2->{valid}, 'base with and without annotations valid' );
    is( $r1->{fingerprint}, $r2->{fingerprint}, 'RFC 8785 fingerprint ignores annotations' );
    like( $r1->{fingerprint}, qr/\A[0-9a-f]{64}\z/, 'fingerprint is 64 lowercase hex chars' );
}

done_testing;
