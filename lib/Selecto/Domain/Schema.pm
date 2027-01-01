package Selecto::Domain::Schema;

use 5.034;
use strict;
use warnings;
no overloading;
use JSON::PP                    ();
use Selecto::Domain::Check      ();
use Selecto::Domain::V3::Check  ();
use Selecto::Domain::V3::Decode ();

sub metadata_errors {
    my ( $class, $raw ) = @_;
    return [] unless ref($raw) eq 'HASH';
    my $errors = Selecto::Domain::V3::Check->check_raw($raw);
    return [
        map {
            {
                code => $_->{code},
                path => Selecto::Domain::Check::_pointer_to_path(
                    $_->{pointer} // ''
                ),
                pointer => $_->{pointer} // '',
                message => $_->{message}
                  // "invalid domain declaration: $_->{code}",
            }
        } @$errors
    ];
}

sub metadata_error {
    my ( $class, $raw ) = @_;
    return $class->metadata_errors($raw)->[0];
}

sub validate {
    my ( $class, $given ) = @_;
    require Selecto::Domain::Check;
    my $res = Selecto::Domain::Check->check( 'Selecto::Domain', $given );
    my $valid =
      ( ref( $res->{valid} ) ? ${ $res->{valid} } : $res->{valid} ) ? 1 : 0;
    return {
        valid              => bless( \$valid, 'JSON::PP::Boolean' ),
        errors             => $res->{errors}   // [],
        warnings           => $res->{warnings} // [],
        validated_sections => [qw(domain_v3)],
    };
}

1;
