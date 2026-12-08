use 5.034;
use strict;
use warnings;
use Test::More;
use Selecto::PostgreSQL ();
use lib 't/lib';
use TestPostgreSQL ();
use NestedRulesFuzz ();

# Random graphs on PostgreSQL, two fixed seeds, checked against the rows
# they store (see t/lib/NestedRulesFuzz.pm). SELECTO_TEST_FUZZ_TRIALS sets
# the trials per seed (default 150). A slice of a longer run follows.

plan skip_all => 'API PostgreSQL database is not configured'
  unless TestPostgreSQL->configured;
my $trials = $ENV{SELECTO_TEST_FUZZ_TRIALS} // 150;
my $dbh = TestPostgreSQL->connect;
$dbh->do('SET client_min_messages = warning');
my $adapter = Selecto::PostgreSQL->new( temporary_relations => 1, dbh => $dbh );
for my $seed ( 11, 12 ) {
    subtest "seed $seed" => sub {
        NestedRulesFuzz->run( kind => 'postgresql', dbh => $dbh, adapter => $adapter, trials => $trials, seed => $seed );
    };
}
# Trials of a longer run (1500 a seed) that stored rows breaking a rule
# before child rows without rules were projected; they run in full here.
my %slice = ( 11 => [ 388, 513, 705, 876 ], 12 => [ 624, 775, 830 ], 13 => [ 456, 537, 640, 644, 675, 790 ], 14 => [ 79, 551, 664 ] );
for my $seed ( sort keys %slice ) {
    subtest "seed $seed, chosen trials" => sub {
        NestedRulesFuzz->run( kind => 'postgresql', dbh => $dbh, adapter => $adapter, trials => 1500, seed => $seed, only => $slice{$seed} );
    };
}
$dbh->disconnect;
done_testing;
