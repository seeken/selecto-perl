package TestReadClockOracle;
use 5.034;
use strict;
use warnings;
use JSON::PP ();

# Compiles every statement that was kept without a clock again under other
# clocks: it must be the same for each. To check every read the suite makes:
#
#   PERL5OPT='-It/lib -MTestReadClockOracle' prove -lr t
#
# A test file that compiles a read this catches then fails.
my @CLOCKS = (['Asia/Tokyo', '2026-03-15'], ['America/Denver', '2028-02-29'], ['Pacific/Kiritimati', '1999-12-31']);
my $json   = JSON::PP->new->canonical->allow_nonref->allow_blessed->allow_unknown;
my ($installed, $mismatches);

# Gets each difference.
our $REPORT = sub {
    ++$mismatches;
    print STDERR "# a statement kept without a clock differs under $_[0]\n";
};

# Everything a statement carries, including what decodes its rows.
sub shape {return $json->encode({%{$_[0]}})}

# Wraps Selecto::SQL::_compile_without_clock.
sub checked {
    my ($compile) = @_;
    return sub {
        my ($self, @read) = @_;
        my $statement = $compile->($self, @read) // return;
        my $expected  = shape($statement);
        for my $clock (@CLOCKS) {
            local $self->{_selecto_read_clock} = {timezone => $clock->[0], today => $clock->[1]};
            local $self->{_selecto_clock_probe};
            local $self->{_source_budget} = Selecto::OperationBudget->new(
                limits => $self->{_selecto_compile_limits}, code => 'invalid_query');
            local $@;
            my $again = eval {shape($self->_compile_with_clock(@read))} // "refused: $@";
            $REPORT->("@$clock\n  $expected\n  $again") if $again ne $expected;
        }
        return $statement;
    };
}

sub import {
    return if $installed++;
    require Selecto::SQL;
    no warnings 'redefine';
    *Selecto::SQL::_compile_without_clock = checked(Selecto::SQL->can('_compile_without_clock'));
    return;
}
END {$? ||= 1 if $mismatches}
1;
