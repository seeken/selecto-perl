package RefusedOnLoad;
use 5.034;
use strict;
use warnings;
use Scalar::Util qw(blessed);
use Selecto::Domain ();

# An unsafe domain does not load, and the limits that hold when a query runs stay as a
# second line behind that. These build such a domain for the tests of the second line,
# the way the library builds a part of a loaded domain, and die unless loading refuses
# it with this code. Without a code the domain is safe and loads as any other.

sub parse {
    my ( $code, $document, %options ) = @_;
    return Selecto::Domain->parse( $document, %options ) unless defined $code;
    _refuses( $code, sub { Selecto::Domain->parse( $document, %options ) } );
    return Selecto::Domain->_parse_part( $document, %options );
}

# For tests that make many domains from one description: a part where loading refuses
# the domain, the loaded domain otherwise.
sub any {
    my ( $document, %options ) = @_;
    my $domain = eval { Selecto::Domain->parse( $document, %options ) };
    return $domain if $domain;
    my $error = $@;
    die $error
      unless blessed($error) && $error->isa('Selecto::Error') && $error->code =~ /\A(?:shared_to_tenant|invalid_tenant_field|foreign_key_tenant_scope_undeclared|invalid_relationship_ownership|invalid_relationship_bounds)\z/;
    return Selecto::Domain->_parse_part( $document, %options );
}

sub new {
    my ( $code, @args ) = @_;
    _refuses( $code, sub { Selecto::Domain->new(@args) } );
    return Selecto::Domain->_new_part(@args);
}

sub _refuses {
    my ( $code, $load ) = @_;
    die "an unsafe domain loads\n" if eval { $load->(); 1 };
    my $error = $@;
    die $error unless blessed($error) && $error->isa('Selecto::Error') && $error->code eq $code;
    return;
}

1;
