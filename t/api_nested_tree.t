use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Selecto;
use lib 't/lib';
use NestedTreeCases ();

# Nested inserts into a tree-shaped table (one table, parent and child), on SQLite (an
# in-memory database). t/api_nested_tree_live.t runs the same cases on
# PostgreSQL.

my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
    { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
$dbh->do('PRAGMA foreign_keys = ON');
NestedTreeCases->run(
    kind    => 'sqlite',
    dbh     => $dbh,
    adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ),
);
$dbh->disconnect;
done_testing;
