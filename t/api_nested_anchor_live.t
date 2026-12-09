use 5.034;
use strict;
use warnings;
use Test::More;
use Selecto::PostgreSQL ();
use lib 't/lib';
use TestPostgreSQL ();
use NestedAnchorStorageCases ();

# Read anchors on every kind of storage (a rule-less anchor is accepted on
# a trigger, view, partitioned, inherited, generated-column or cascade-
# referenced table), their normalized rules and a stored child under their
# collection rule. PostgreSQL, session-temporary tables. A required
# PostgreSQL control in ci/verify.

plan skip_all => 'API PostgreSQL database is not configured'
  unless TestPostgreSQL->configured;
my $dbh = TestPostgreSQL->connect;
$dbh->do('SET client_min_messages = warning');
NestedAnchorStorageCases->run(
    kind    => 'postgresql',
    dbh     => $dbh,
    adapter => Selecto::PostgreSQL->new( temporary_relations => 1, dbh => $dbh ),
);
$dbh->disconnect;
done_testing;
