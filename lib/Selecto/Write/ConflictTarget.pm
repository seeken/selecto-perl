package Selecto::Write::ConflictTarget;

use 5.034;
use strict;
use warnings;
use Selecto::Error ();

# Field order is part of the declared portable identity. Never infer an
# allowed conflict target from the set of fields a caller may insert. Both the
# domain and the caller may leave out the scope columns, such as the tenant.
sub validate {
    my ( $class, $writes, $target, $fields ) = @_;
    my $upsert =
      ref($writes) eq 'HASH' && ref( $writes->{operations} ) eq 'HASH'
      ? $writes->{operations}{upsert}
      : undef;
    my $declared = ref($upsert) eq 'HASH' ? $upsert->{conflict_targets} : undef;
    my $scope = ref($writes) eq 'HASH' ? $writes->{scope} : undef;
    my @scopes = map { ref($_) eq 'HASH' ? $_->{field} // () : () }
      ref($scope) eq 'HASH' ? values %$scope : ();
    my $valid = _fields( $target, $fields );
    $valid &&= ref($declared) eq 'ARRAY' && grep {
        _fields( $_, $fields )
          && ( _same( $_, $target )
            || _same( $class->with_scopes( $_, \@scopes ), $target ) )
    } @$declared;
    Selecto::Error->throw( 'conflict_target_not_declared',
        'upsert conflict target must exactly match a declared conflict target' )
      unless $valid;
    return [ map { "$_" } @$target ];
}

sub with_scopes {
    my ( $class, $target, $scopes ) = @_;
    my %named = map { ( $_ => 1 ) } @$target;
    return [ ( grep { !$named{$_}++ } sort @$scopes ), @$target ];
}

sub _same { return join( "\0", @{ $_[0] } ) eq join( "\0", @{ $_[1] } ) }

sub _fields {
    my ( $target, $fields ) = @_;
    return 0 unless ref($target) eq 'ARRAY' && @$target;
    my %seen;
    for my $field (@$target) {
        return 0
          unless defined($field)
          && !ref($field)
          && "$field" =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/
          && !$seen{"$field"}++
          && ref($fields) eq 'HASH'
          && exists( $fields->{$field} );
    }
    return 1;
}

1;
