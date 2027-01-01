package Selecto::Domain::Identity;

use 5.034;
use strict;
use warnings;
use JSON::PP                     ();
use Scalar::Util                 qw(blessed);
use Selecto::Domain::V3::Decode  ();
use Selecto::Domain::V3::Check   ();
use Selecto::Domain::V3::Overlay ();

# Domain v3 metadata identity, validation, and overlay composition.

sub normalize {
    my ( $class, $input ) = @_;
    $input = $input->as_document
      if blessed($input) && $input->isa('Selecto::Domain');
    my $doc = eval { Selecto::Domain::V3::Decode->decode($input) };
    if ( !$doc ) {
        my $err  = $@;
        my $code = blessed($err)
          && $err->isa('Selecto::Error') ? $err->code : 'invalid_domain';
        return {
            ok          => JSON::PP::false,
            normalized  => undef,
            diagnostics => {
                schema_version => undef,
                errors         =>
                  [ { code => $code, pointer => '', message => "$err" } ],
                warnings => [],
            },
        };
    }
    my $check = Selecto::Domain::V3::Check->check($doc);
    my $query_proj;
    if ( $check->{valid} ) {
        require Selecto::Domain::Projection;
        $query_proj = eval {
            Selecto::Domain::Projection->project( $doc, 'query_contract' );
        };
    }
    return {
        ok         => $check->{valid},
        normalized => $check->{valid}
        ? {
            schema_version     => 3,
            domain_version     => $doc->{domain_version},
            domain_fingerprint => $check->{fingerprint},
            authored_domain    => Selecto::Domain::V3::Decode->copy($doc),
            domain             => Selecto::Domain::V3::Decode->copy($doc),
            query   => $query_proj // Selecto::Domain::V3::Decode->copy($doc),
            source  => Selecto::Domain::V3::Decode->copy( $doc->{source} ),
            schemas =>
              Selecto::Domain::V3::Decode->copy( $doc->{schemas} // {} ),
          }
        : undef,
        diagnostics => {
            schema_version => $check->{valid} ? 3 : undef,
            errors         => $check->{errors},
            warnings       => $check->{warnings},
        },
    };
}

sub validate {
    my ( $class, $input ) = @_;
    return $class->normalize($input);
}

sub compose {
    my ( $class, $base, $overlays ) = @_;
    $base = $base->as_document
      if blessed($base) && $base->isa('Selecto::Domain');
    $overlays = [] unless defined $overlays;
    $overlays = [$overlays] if ref($overlays) eq 'HASH';
    return {
        ok          => JSON::PP::false,
        normalized  => undef,
        diagnostics => {
            schema_version => undef,
            errors         => [
                {
                    code    => 'invalid_domain_overlay',
                    pointer => '',
                    message => 'overlays must be a list'
                }
            ],
            warnings => [],
        },
      }
      unless ref($overlays) eq 'ARRAY';

    my ( $doc, $findings ) =
      Selecto::Domain::V3::Overlay->compose( $base, @$overlays );
    if (@$findings) {
        return {
            ok          => JSON::PP::false,
            normalized  => undef,
            diagnostics => {
                schema_version => undef,
                errors         => $findings,
                warnings       => [],
            },
        };
    }
    return $class->normalize($doc);
}

sub query_identity {
    my ( $class, $input ) = @_;
    my $res = $class->normalize($input);
    return $res unless $res->{ok};
    my $doc     = $res->{normalized}{domain};
    my $source  = $doc->{source}     // {};
    my $columns = $source->{columns} // {};
    $res->{identity} = {
        name        => $doc->{name},
        fingerprint => $res->{normalized}{domain_fingerprint},
        source      => {
            source_table => $source->{source_table},
            primary_key  =>
              Selecto::Domain::V3::Decode->copy( $source->{primary_key} ),
        },
        fields => [
            map { { id => $_, type => $columns->{$_}{type} } }
            sort keys %$columns
        ],
    };
    return $res;
}

1;
