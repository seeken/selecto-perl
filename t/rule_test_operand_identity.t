use 5.034;
use strict;
use warnings;
use B ();
use Test::More;
use JSON::PP ();
use Selecto::Limits ();
use Selecto::RuleTest ();
use Selecto::Write::FieldValidators ();

# Compiling a rule test reads its operands' text for the small-integer fast
# paths. It must read a private copy: stringifying the caller's own scalar
# caches a string slot (SVp_POK) on a delivered native integer, after which
# JSON encoders, the portable scalar-kind classifier and FieldValidators'
# binary-operand check all took the number for text (t/write_field_validators.t
# failed on its "exact numeric scalar" checks in XS and pure-Perl modes).

my $FLAGS = B::SVf_IOK() | B::SVf_NOK() | B::SVf_POK() | B::SVp_IOK() | B::SVp_NOK() | B::SVp_POK() | B::SVf_IVisUV();
sub flags { return B::svref_2object(\$_[0])->FLAGS & $FLAGS }

my @wires = ('0', '7', '-7', '123456789012345', '9007199254740992', '9223372036854775807', '-9223372036854775808',
    '18446744073709551615');

for my $wire (@wires) {
    my $negative = $wire =~ /\A-/;
    my @cases = (
        (map { [{op => "number.$_", bound => JSON::PP->new->decode($wire)}, 'bound'] } qw(gt gte lt lte)),
        [{op => 'number.range', min => JSON::PP->new->decode($wire), max => JSON::PP->new->decode($wire)}, 'min', 'max'],
        ($negative ? () : (
            [{op => 'text.length', min => JSON::PP->new->decode($wire)}, 'min'],
            [{op => 'text.length', max => JSON::PP->new->decode($wire)}, 'max'],
            [{op => 'collection.count', exact => JSON::PP->new->decode($wire)}, 'exact'],
        )),
    );
    for my $case (@cases) {
        my ($test, @keys) = @$case;
        my %before = map { $_ => flags($test->{$_}) } @keys;
        Selecto::RuleTest->compile($test, Selecto::Limits->new, 0, undef);
        for my $key (@keys) {
            is(flags($test->{$key}), $before{$key}, "$test->{op} $key $wire keeps its scalar flags");
            is(JSON::PP->new->allow_nonref->encode($test->{$key}), $wire, "$test->{op} $key $wire still encodes as a number");
        }
    }
}

subtest 'compiled field validators hand back exact numeric operands' => sub {
    my $FV = 'Selecto::Write::FieldValidators';
    for my $wire (@wires) {
        my $value = JSON::PP->new->decode($wire);
        my $compiled = $FV->compile([['number', [[greater_than_or_equal_to => $value]]]]);
        is(JSON::PP->new->canonical->encode($compiled->[0]{bound}), $wire, "number bound $wire");
        is(JSON::PP->new->encode([$value]), "[$wire]", "the caller's own $wire is untouched");
    }
};

subtest 'text operands keep their text' => sub {
    my $test = {op => 'number.gte', bound => '12'};
    Selecto::RuleTest->compile($test, Selecto::Limits->new, 0, undef);
    is(JSON::PP->new->allow_nonref->encode($test->{bound}), '"12"', 'a decimal string bound stays a string');
};

done_testing;
