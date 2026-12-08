use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Selecto;
use lib 't/lib';
use NestedProjectionCases ();

# What graph rules read is the stored value, also for a child without rules;
# read anchors keep their empty update. SQLite (in memory);
# t/api_nested_projection_live.t runs the same cases on PostgreSQL.

my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
    { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
$dbh->do('PRAGMA foreign_keys = ON');
NestedProjectionCases->run(
    kind    => 'sqlite',
    dbh     => $dbh,
    adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ),
);
$dbh->disconnect;
done_testing;
