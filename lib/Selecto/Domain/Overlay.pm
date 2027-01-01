package Selecto::Domain::Overlay;

use 5.034;
use strict;
use warnings;
use Scalar::Util                 qw(blessed);
use Selecto::Domain              ();
use Selecto::Domain::Check       ();
use Selecto::Domain::V3::Check   ();
use Selecto::Domain::V3::Decode  ();
use Selecto::Domain::V3::Overlay ();
use Selecto::Error               ();

sub compose {
    my ( $class, $base, @overlays ) = @_;
    @overlays = @{ $overlays[0] }
      if @overlays == 1 && ref( $overlays[0] ) eq 'ARRAY';

    my $base_doc;
    if ( blessed($base) && $base->isa('Selecto::Domain') ) {
        $base_doc = $base->as_document;
    }
    elsif ( !ref($base) ) {
        $base_doc = Selecto::Domain::V3::Decode->decode($base);
    }
    elsif ( ref($base) eq 'HASH' ) {
        $base_doc = Selecto::Domain::V3::Decode->copy($base);
    }
    else {
        Selecto::Error->throw( 'invalid_domain',
            'base domain must be a Selecto::Domain, hash, or JSON string' );
    }

    my @ov_docs;
    for my $i ( 0 .. $#overlays ) {
        my $ov = $overlays[$i];
        $ov = $ov->overlay if blessed($ov) && $ov->can('overlay');
        $ov = Selecto::Domain::V3::Decode->decode($ov)
          if defined($ov) && !ref($ov);
        Selecto::Error->throw(
            'invalid_domain_overlay',
            'Selecto domain overlays must be objects',
            { overlay_index => $i }
        ) unless ref($ov) eq 'HASH';
        push @ov_docs, $ov;
    }

    my ( $composed, $findings ) =
      Selecto::Domain::V3::Overlay->compose( $base_doc, @ov_docs );
    if (@$findings) {
        my $first = $findings->[0];
        Selecto::Error->throw(
            $first->{code},
            $first->{message} // "domain overlay failed: $first->{code}",
            {
                code    => $first->{code},
                reason  => $first->{code},
                pointer => $first->{pointer},
                path    =>
                  Selecto::Domain::Check::_pointer_to_path( $first->{pointer} ),
                errors => $findings,
            }
        );
    }

    my $domain      = Selecto::Domain->parse($composed);
    my $warnings    = Selecto::Domain::V3::Check->warnings($composed);
    my $diagnostics = {
        errors        => [],
        warnings      => $warnings,
        overlay_count => scalar(@ov_docs),
    };
    return wantarray ? ( $domain, $diagnostics ) : $domain;
}

sub merge_contracts {
    my ( $class, $base, @overlays ) = @_;
    my ( $domain, $diagnostics ) = $class->compose( $base, @overlays );
    my $doc = $domain->as_document;
    return wantarray ? ( $doc, $diagnostics ) : $doc;
}

1;
