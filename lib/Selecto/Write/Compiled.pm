package Selecto::Write::Compiled;

use 5.034;
use strict;
use warnings;
use Hash::Util::FieldHash qw(fieldhash);

# What the portable compiler knows of a command and the engine must be able to
# trust: {tenant, filters}. It is kept beside the command, never in its
# metadata, so only the compiler can say it. Copies of the command keep it.
fieldhash my %COMPILED;

sub record {
    my ( $class, $command, %facts ) = @_;
    $COMPILED{$command} = \%facts;
    return $command;
}

sub of { return ref( $_[1] ) ? $COMPILED{ $_[1] } : undef; }

sub inherit {
    my ( $class, $old, $new ) = @_;
    my $facts = $COMPILED{$old};
    $COMPILED{$new} = $facts if $facts;
    return $new;
}

1;

__END__

=head1 NAME

Selecto::Write::Compiled - what a compiled portable command must not lose

=head1 DESCRIPTION

Internal. L<Selecto::Write::PortableCommand> records for each command that it
compiles the tenant of the trusted context (C<tenant>) and the conditions that
bound only the rows before an update (C<filters>). L<Selecto::Engine> reads the
record when it governs the command. Command metadata cannot supply it, and a
command built from the parts of a compiled one does not have it.

=cut
