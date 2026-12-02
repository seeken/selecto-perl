use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use FindBin qw($Bin);
use Selecto::Domain;
open my $fh, '<', "$Bin/fixtures/data_rules/authoring-guide.cases.json" or die $!;
my $fixture = JSON::PP->new->utf8->decode(do { local $/; <$fh> });
is(scalar @{$fixture->{cases}}, 15, 'all fifteen guide scenarios');
for my $scenario (@{$fixture->{cases}}) {
    subtest "$scenario->{id}: $scenario->{title}" => sub {
        my $domain = Selecto::Domain->parse($scenario->{domain}, strict => 1);
        ok($domain->rules, 'public Domain load compiles short form');
        for my $case (@{$scenario->{cases}}) {
            subtest $case->{id} => sub {
                my %request = map { exists $case->{$_} ? ($_ => $case->{$_}) : () }
                  qw(stage operation action subject authoritative_stage);
                my $result = $domain->rules->evaluate(%request);
                my $expected = $case->{expected};
                is($result->{schema}, 'selecto.rule_evaluation_result.v1', 'portable result');
                is($result->{disposition}, $expected->{disposition}, 'disposition');
                if (my $outcome = $expected->{outcome}) {
                    my @matches = grep { defined($_->{code}) && $_->{code} eq $outcome->{code}
                      && JSON::PP->new->canonical->encode($_->{path}) eq JSON::PP->new->canonical->encode($outcome->{path}) } @{$result->{outcomes}};
                    is(scalar @matches, 1, 'expected failure code and semantic path');
                    for my $key (keys %$outcome) { is_deeply($matches[0]{$key}, $outcome->{$key}, $key) }
                }
                if (my $obligation = $expected->{obligation}) {
                    is(scalar @{$result->{obligations}}, 1, 'one pending obligation');
                    for my $key (keys %$obligation) { is_deeply($result->{obligations}[0]{$key}, $obligation->{$key}, $key) }
                }
                is_deeply($result->{values}, $case->{values}, 'normalized values') if exists $case->{values};
            };
        }
    };
}
done_testing;
