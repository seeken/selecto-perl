package Selecto::ExactMath;

use 5.034;
use strict;
use warnings;
use Math::BigInt   ();
use Math::BigFloat ();
use Math::BigRat   ();

# Math::BigInt and Math::BigFloat keep class-wide settings in package
# variables a host may set (Math::BigInt->accuracy(5), "use bignum",
# Math::BigFloat->config(trap_nan => 1)). Every one below changes the value or
# class of an exact number Selecto builds: accuracy and precision round each
# new value and result (an int64 bound 9223372036854775807 read as
# 9223400000000000000), upgrade and downgrade retype them
# (Math::BigInt->new('1.5') a Math::BigFloat rather than NaN), and the traps
# turn a refusal into a die. Math::BigRat->new parses through both classes,
# so it rounds as well (a downgrade to Math::BigInt under its accuracy).
# Selecto clears them, for its own dynamic scope only, with local: the host's
# settings are back when the call returns or dies. (div_scale and round_mode
# apply only to inexact division and to rounding these clear.)

# Runs $code->(@args) in the caller's context with the settings cleared.
sub run {
    my $code = shift;
    local (
        $Math::BigInt::accuracy,    $Math::BigInt::precision,
        $Math::BigInt::upgrade,     $Math::BigInt::downgrade,
        $Math::BigInt::_trap_nan,   $Math::BigInt::_trap_inf,
        $Math::BigFloat::accuracy,  $Math::BigFloat::precision,
        $Math::BigFloat::upgrade,   $Math::BigFloat::downgrade,
        $Math::BigFloat::_trap_nan, $Math::BigFloat::_trap_inf,
    );
    return $code->(@_);
}

# The exact base-10 text of a decimal or integer literal (Math::BigFloat's
# bstr: 1.5e3 is 1500, 10.50 is 10.5), whatever the host's settings.
sub decimal_text {
    my ( undef, $text ) = @_;
    local (
        $Math::BigInt::accuracy,    $Math::BigInt::precision,
        $Math::BigInt::upgrade,     $Math::BigInt::downgrade,
        $Math::BigInt::_trap_nan,   $Math::BigInt::_trap_inf,
        $Math::BigFloat::accuracy,  $Math::BigFloat::precision,
        $Math::BigFloat::upgrade,   $Math::BigFloat::downgrade,
        $Math::BigFloat::_trap_nan, $Math::BigFloat::_trap_inf,
    );
    return Math::BigFloat->new("$text")->bstr;
}

# The exact Math::BigRat of a decimal or integer literal, whatever the host's
# settings.
sub rational {
    my ( undef, $text ) = @_;
    local (
        $Math::BigInt::accuracy,    $Math::BigInt::precision,
        $Math::BigInt::upgrade,     $Math::BigInt::downgrade,
        $Math::BigInt::_trap_nan,   $Math::BigInt::_trap_inf,
        $Math::BigFloat::accuracy,  $Math::BigFloat::precision,
        $Math::BigFloat::upgrade,   $Math::BigFloat::downgrade,
        $Math::BigFloat::_trap_nan, $Math::BigFloat::_trap_inf,
    );
    return Math::BigRat->new("$text");
}

1;

__END__

=head1 NAME

Selecto::ExactMath - exact Math::BigInt, Math::BigFloat and Math::BigRat
numbers, isolated from the host's class-wide settings

=head1 SYNOPSIS

  my $text  = Selecto::ExactMath->decimal_text('1.5e3');    # '1500'
  my $order = Selecto::ExactMath::run(
      sub { Math::BigFloat->new($x)->bcmp( Math::BigFloat->new($y) ) } );

=head1 DESCRIPTION

Every Selecto use of L<Math::BigInt>, L<Math::BigFloat> or L<Math::BigRat>
that builds a number from text or a native value runs inside this scope (or
localizes the variables it reads itself, as L<Selecto::QueryEnforcement> does), so a host's C<accuracy>, C<precision>, C<upgrade>, C<downgrade> or
NaN/infinity traps never round, retype or refuse Selecto's exact values. The
settings are cleared with C<local>, so the host's own values are restored
when the call returns or dies, and calls made inside the scope (callbacks
included) see them cleared too.

=head2 run

  my @result = Selecto::ExactMath::run( $code, @args );

Calls C<< $code->(@args) >> in the caller's context with the settings cleared.

=head2 decimal_text

  my $text = Selecto::ExactMath->decimal_text($literal);

C<< Math::BigFloat->new($literal)->bstr >> with the settings cleared.

=head2 rational

  my $number = Selecto::ExactMath->rational($literal);

C<< Math::BigRat->new($literal) >> with the settings cleared. Arithmetic and
comparison between Math::BigRat objects keep their exact values; a native or
text operand is objectified through C<new>, so pass it through C<rational>
first.

=cut
