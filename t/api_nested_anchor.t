use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Selecto;
use lib 't/lib';
use NestedAnchorStorageCases ();

# Read anchors on every kind of storage, their normalized rules and a
# stored child under their collection rule. SQLite (in memory);
# t/api_nested_anchor_live.t runs PostgreSQL.

my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
    { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
$dbh->do('PRAGMA foreign_keys = ON');
NestedAnchorStorageCases->run( kind => 'sqlite', dbh => $dbh,
    adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ) );
$dbh->disconnect;
done_testing;
