use 5.034;
use strict;
use warnings;
use Test::More;
use Selecto::PostgreSQL ();
use lib 't/lib';
use TestPostgreSQL ();
use NestedTreeCases ();

# Nested inserts into a tree-shaped table (one table, parent and child), on PostgreSQL,
# with session-temporary tables. A required PostgreSQL control in ci/verify.

plan skip_all => 'API PostgreSQL database is not configured'
  unless TestPostgreSQL->configured;
my $dbh = TestPostgreSQL->connect;
$dbh->do('SET client_min_messages = warning');
NestedTreeCases->run(
    kind    => 'postgresql',
    dbh     => $dbh,
    adapter => Selecto::PostgreSQL->new( temporary_relations => 1, dbh => $dbh ),
);
$dbh->disconnect;
done_testing;
