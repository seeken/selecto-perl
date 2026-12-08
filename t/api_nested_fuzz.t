use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Selecto;
use lib 't/lib';
use NestedRulesFuzz ();

# Random graphs on SQLite (in memory), two fixed seeds, checked against the
# rows they store (see t/lib/NestedRulesFuzz.pm; t/api_nested_fuzz_live.t
# runs PostgreSQL). SELECTO_TEST_FUZZ_TRIALS sets the trials per seed
# (default 150). A slice of a longer run follows.

my $trials = $ENV{SELECTO_TEST_FUZZ_TRIALS} // 150;
my $fuzz = sub {
    my (%o) = @_;
    my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
        { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
    $dbh->do('PRAGMA foreign_keys = ON');
    NestedRulesFuzz->run( kind => 'sqlite', dbh => $dbh,
        adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ), %o );
    $dbh->disconnect;
};
for my $seed ( 11, 12 ) {
    subtest "seed $seed" => sub { $fuzz->( trials => $trials, seed => $seed ) };
}

# Trials of a longer run (1500 a seed) that stored two equal fractional
# decimals under collection.unique_by before SQLite's floats compared exactly.
my %slice = ( 12 => [595], 13 => [871] );
for my $seed ( sort keys %slice ) {
    subtest "seed $seed, chosen trials" => sub { $fuzz->( trials => 1500, seed => $seed, only => $slice{$seed} ) };
}
done_testing;
