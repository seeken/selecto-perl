use 5.034;
use strict;
use warnings;
use Test::More;
use Selecto::PostgreSQL ();
use lib 't/lib';
use TestPostgreSQL ();
use NestedLiftCases ();

# Nested inserts the stored-rule admission no longer refuses, on PostgreSQL,
# with session-temporary tables. A required PostgreSQL control in ci/verify.

plan skip_all => 'API PostgreSQL database is not configured'
  unless TestPostgreSQL->configured;
my $dbh = TestPostgreSQL->connect;
$dbh->do(q{SET TIME ZONE 'UTC'});
$dbh->do('SET client_min_messages = warning');
NestedLiftCases->run(
    kind    => 'postgresql',
    dbh     => $dbh,
    adapter => Selecto::PostgreSQL->new( temporary_relations => 1, dbh => $dbh ),
);
$dbh->disconnect;
done_testing;
