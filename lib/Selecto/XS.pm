package Selecto::XS;

use 5.034;
use strict;
use warnings;

our $VERSION = '0.6.0';

my $AVAILABLE = 0;

if (   !$ENV{SELECTO_PERL_NO_XS}
    && !( defined $ENV{SELECTO_XS} && !$ENV{SELECTO_XS} ) )
{
    $AVAILABLE = eval {
        require XSLoader;
        XSLoader::load( 'Selecto', $VERSION );
        1;
    } ? 1 : 0;

    if ( !$AVAILABLE ) {

      # In source checkouts where only lib/ is on @INC, probe sibling blib/arch.
        require File::Spec;
        my $abs = File::Spec->rel2abs(__FILE__);
        if ( $abs =~ s{[/\\]lib[/\\]Selecto[/\\]XS\.pm\z}{/blib/arch}
            && -d $abs )
        {
            local @INC = ( $abs, @INC );
            $AVAILABLE = eval {
                require DynaLoader;
                local @Selecto::ISA = ('DynaLoader');
                DynaLoader::bootstrap( 'Selecto', $VERSION );
                1;
            } ? 1 : 0;
        }
    }
}

sub available {
    return $AVAILABLE;
}

1;

__END__

=head1 NAME

Selecto::XS - optional XS acceleration kernels for Selecto

=head1 DESCRIPTION

Loads the compiled C/XS acceleration kernels for L<Selecto::Analytics::Pipeline>,
L<Selecto::API::ResultFormatter>, L<Selecto::API::ResponsePolicy>,
L<Selecto::OperationBudget>, L<Selecto::BoundedQuery>,
L<Selecto::API::RemoteQuery>, and L<Selecto::DataRules> when available. When
the XS library is not compiled (or C<SELECTO_PERL_NO_XS=1> / C<SELECTO_XS=0>
is set), C<available()> returns C<0> and callers transparently use the
pure-Perl implementations.

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
