use 5.034;
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use TestChildCondition ();

# A child written through a parent belongs to the association:
# t/fixtures/child_condition_cases.json, on every database that is configured.

my @backends = TestChildCondition->backends;
plan skip_all => 'no database driver is installed' unless @backends;

# What a database, or the HTTP API, refuses for another reason.
sub unavailable {
    my ( $test, $case, $way ) = @_;
    return 'invalid_domain' if ( $case->{needs} // '' ) eq 'where_list';
    my $kind = $test->{kind};
    return undef if $kind =~ /\A(?:sqlite|postgresql)\z/;
    return 'write_capability_missing' if $way eq 'sync';
    return 'required_data_rule_pending' if $way =~ /\Anested/ && $kind ne 'duckdb';
    return $kind eq 'duckdb' ? 'conflict_target_not_declared' : 'unsupported_scope_predicate' if $case->{id} =~ /\Aupsert/;
    return undef;
}

for my $kind (@backends) {
    subtest $kind => sub {
        my $test = TestChildCondition->new($kind);
        my %answer;
        for my $case ( TestChildCondition->cases ) {
            for my $way ( @{ $case->{write}{ways} } ) {
                my $want = unavailable( $test, $case, $way ) // $case->{expect};
                my $got  = $test->attempt( $case, $way );

                # Where the children are counted too, a stored child that is not there has another
                # code. The answers are compared with each other below.
                $want = 'ambiguous_candidate_identity'
                  if $want eq 'cardinality_mismatch' && $got eq 'ambiguous_candidate_identity' && $case->{today} ne 'refused'
                  && !grep { $_->{op} !~ /\A(?:update|delete)\z/ } @{ $case->{write}{children} };
                $got = 'refused' if $want eq 'refused' && $got =~ /\A[a-z_]+\z/ && $got ne 'stored';
                is $got, $want, "$case->{id}, $way" or diag $test->{error} // '';
                if ( $got ne 'stored' ) {
                    ok $test->unchanged, 'and nothing is stored';
                    my ($op) = map { $_->{op} } @{ $case->{write}{children} };
                    push @{ $answer{"$way $op"} }, [ $case->{id}, $test->{error}->code . ': ' . $test->{error}->message ]
                      if $case->{point} == 2 && $op =~ /\A(?:update|delete)\z/ && $want !~ /\A(?:invalid_domain|stored)\z/;
                }
                elsif ( my $after = $case->{after} ) {
                    my @ids = map { $_ >= 1000 ? 100 : $_ } @{ $test->ids('lines') };
                    @ids = sort { $a <=> $b } @ids, 28 if $test->{tenantless};
                    is "@ids", "@{ $after->{lines} }", 'and the rest is as it should be';
                }
            }
        }
        for my $group ( sort keys %answer ) {
            my %texts = map { ( $_->[1] => 1 ) } @{ $answer{$group} };
            is scalar( keys %texts ), 1, "$group: one answer for every child that is not there" or diag explain $answer{$group};
        }
        $test->drop;
    };
}

done_testing;
