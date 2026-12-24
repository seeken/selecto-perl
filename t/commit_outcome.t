use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use JSON::PP ();
use Scalar::Util qw(blessed refaddr);
use lib 't/lib';
use CommitOutcomeCases ();
use Selecto ();
use Selecto::API ();
use Selecto::Error ();

# What a caller learns when the COMMIT of a write fails. This file needs no
# server: SQLite and DuckDB run in memory, and a commit callback stands in for a
# lost answer. t/commit_outcome_live.t loses the answer of real servers.
plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

*caught = \&CommitOutcomeCases::caught;
my $UNKNOWN = 'transaction_outcome_unknown';

sub sqlite {
    my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    $dbh->do($_) for 'PRAGMA foreign_keys = ON',
        'CREATE TABLE co_kinds (id INTEGER PRIMARY KEY)', 'INSERT INTO co_kinds VALUES (1)',
        'CREATE TABLE co_items (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL,
            kind_id INTEGER REFERENCES co_kinds (id) DEFERRABLE INITIALLY DEFERRED, code INTEGER, name TEXT)',
        'CREATE TABLE co_notes (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, item_id INTEGER)';
    return $dbh;
}

subtest 'the answer over HTTP is the same from every host' => sub {
    my $error = Selecto::Error->new(code => $UNKNOWN, message => 'INSERT INTO secret', details => {
        transaction_state => 'unknown', connection_closed => JSON::PP::true, sqlstate => '08000', sql => 'INSERT INTO secret'});
    is(Selecto::API::error_status($UNKNOWN), 500, 'the status is 500');
    ok($error->is_known_code, 'the code is in the catalog');
    for my $host ({}, {status => 422}, {status => 503, retryable => 1}, {debug_sql => 1}) {
        my ($status, $body, $bytes) = CommitOutcomeCases::answer($error, %$host);
        is($status, 500, 'HTTP 500');
        is_deeply($body, {code => $UNKNOWN, message => $CommitOutcomeCases::MESSAGE,
            details => {transaction_state => 'unknown'}}, 'the exact body');
        unlike($bytes, qr/retryable|secret|08000/, 'without retryable, SQL or driver state');
    }
};

subtest 'other codes keep their status, a failed read among them' => sub {
    my %status = (query_error => 422, transaction_state_unsafe => 422, query_budget_restore_failed => 422,
        query_budget_exceeded => 422, database_foreign_key_violation => 422, database_unique_violation => 422,
        database_deadlock_detected => 503, database_lock_timeout => 503, hidden_field => 403, missing_tenant_scope => 403,
        resource_not_found => 404, invalid_connection => 500);
    is(Selecto::API::error_status($_), $status{$_}, "$_ is $status{$_}") for sort keys %status;

    # A read that loses its connection carries transaction_state natively.
    my $read = Selecto::Error->new(code => 'query_error', message => 'Execution failed',
        details => {transaction_state => 'unknown', connection_closed => JSON::PP::true});
    my ($status, $body) = CommitOutcomeCases::answer($read);
    is($status, 422, 'its status stays');
    is_deeply($body, {code => 'query_error', message => 'Canonical API operation rejected', details => {}}, 'and its body');
};

subtest 'a COMMIT without an answer' => sub {
    my %ways = CommitOutcomeCases::ways();
    my $host = bless {}, 'CommitOutcome::Timeout';
    for my $case (['a driver error', "DBD::SQLite::db commit failed: disk I/O error\n"], ['a host timeout', $host]) {
        my ($label, $cause) = @$case;
        for my $way (sort keys %ways) {
            my $dbh = sqlite();
            my $commits = 0;
            $dbh->{Callbacks} = {commit => sub {
                $commits++;
                { local $_[0]->{Callbacks} = {}; $_[0]->commit }
                die $cause;
            }};
            my $after = 0;
            my $error = caught(sub { $ways{$way}->(CommitOutcomeCases::engine(Selecto->adapter(sqlite => (dbh => $dbh)))); $after++ });
            is(eval { $error->code }, $UNKNOWN, "$label, $way: $UNKNOWN") or diag explain $error;
            is($error->message, $CommitOutcomeCases::MESSAGE, 'the fixed message');
            is($error->details->{transaction_state}, 'unknown', 'transaction_state is readable');
            ok($error->details->{connection_closed}, 'connection_closed is readable');
            ref($cause) ? is(refaddr($error->cause), refaddr($cause), 'the cause is the host exception')
                : like($error->cause, qr/disk I\/O error/, 'the cause is the driver error');
            unlike(JSON::PP->new->allow_blessed->convert_blessed->encode($error->to_hash), qr/disk/, 'which to_hash leaves out');
            is($commits, 1, 'one COMMIT');
            is($after, 0, 'nothing after the write runs');
            ok(!$dbh->{Active}, 'the connection is closed');
            my $again = caught(sub { $ways{'a write'}->(CommitOutcomeCases::engine(Selecto->adapter(sqlite => (dbh => $dbh)))) });
            is(eval { $again->code }, 'transaction_state_unsafe', 'and refuses more work');
        }
    }
    my $dbh = sqlite();
    $dbh->{Callbacks} = {commit => sub { die "lost\n" if delete $dbh->{private_lose}; return }};
    my $error = caught(sub { CommitOutcomeCases::engine(Selecto->adapter(sqlite => (dbh => $dbh)))->execute_write(
        CommitOutcomeCases::insert()) });
    is($error, undef, 'a callback that does not fail changes nothing');
};

subtest 'SQLite refuses a COMMIT' => sub {
    my $dbh = sqlite();
    my $engine = CommitOutcomeCases::engine(Selecto->adapter(sqlite => (dbh => $dbh)));
    my $insert = CommitOutcomeCases::insert(kind_id => 5);
    for my $case (['a write', sub { $engine->execute_write($insert) }],
        ['a transaction', sub { $engine->transaction(sub { $_[0]->execute_write($insert) }) }]) {
        my ($way, $work) = @$case;
        my $error = caught($work);
        is(eval { $error->code }, 'database_foreign_key_violation', "a deferred foreign key, $way: its own code");
        is($error->details->{commit_state}, $way eq 'a write' ? undef : 'rolled_back', 'and commit_state');
        my ($status, $body) = CommitOutcomeCases::answer($error);
        is($status, 422, 'HTTP 422');
        is_deeply($body->{details}, {constraint => 'foreign_key'}, 'with the details of a statement');
        ok($dbh->{Active} && $dbh->sqlite_get_autocommit, 'the connection stays, without a transaction');
        is($dbh->selectrow_array('SELECT count(*) FROM co_items'), 0, 'nothing is stored');
    }

    # SQLite reports SQLITE_BUSY and leaves the transaction open.
    $dbh->{Callbacks} = {commit => sub { die "DBD::SQLite::db commit failed: database is locked\n" }};
    my $error = caught(sub { $engine->execute_write(CommitOutcomeCases::insert()) });
    is(eval { $error->code }, 'query_error', 'a busy database: the code of a busy statement');
    $dbh->{Callbacks} = {};
    ok($dbh->{Active} && $dbh->sqlite_get_autocommit, 'the transaction is rolled back');
    is($dbh->selectrow_array('SELECT count(*) FROM co_items'), 0, 'nothing is stored');
};

subtest 'DuckDB refuses a COMMIT' => sub {
    plan skip_all => 'DBD::DuckDB is not installed' unless eval { require DBD::DuckDB; 1 };
    my $dbh = DBI->connect('dbi:DuckDB:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    $dbh->do('CREATE TABLE co_items (id INTEGER PRIMARY KEY, tenant_id INTEGER, kind_id INTEGER, code INTEGER, name VARCHAR)');
    $dbh->do(q{INSERT INTO co_items VALUES (1, 7, 1, 1, 'old')});
    my $engine = CommitOutcomeCases::engine(Selecto->adapter(duckdb => (dbh => $dbh)));
    my $error = caught(sub { $engine->transaction(sub {
        $dbh->do(q{UPDATE co_items SET name = 'new'});
        eval { $dbh->do('INSERT INTO co_items VALUES (1, 7, 1, 1, NULL)') };
    }) });
    is(eval { $error->code }, 'query_error', 'a failed transaction is not committed, though DuckDB reports success') or diag explain $error;
    is($error->details->{commit_state}, 'rolled_back', 'commit_state says so');
    is($dbh->selectrow_array('SELECT name FROM co_items'), 'old', 'nothing is stored');
    my %refused = (
        'TransactionContext Error: Failed to commit: PRIMARY KEY or UNIQUE constraint violation: duplicate key "1"' => 'database_unique_violation',
        'TransactionContext Error: Transaction conflict: cannot update a table that has been altered!' => 'query_error',
        'TransactionContext Error: Failed to commit: IO Error: Could not write file' => $UNKNOWN,
        'IO Error: Could not write file' => $UNKNOWN,
    );
    for my $text (sort keys %refused) {
        my $own = DBI->connect('dbi:DuckDB:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
        my $error = Selecto->adapter(duckdb => (dbh => $own))->_commit_failure("DBD::DuckDB::db do failed: $text");
        is($error->code, $refused{$text}, "$text: $refused{$text}");
    }
};

subtest 'an adapter that cannot tell reports the outcome as unknown' => sub {
    for my $backend (qw(postgresql mysql mariadb)) {
        my %state = ('' => $UNKNOWN, '08006' => $UNKNOWN, '40003' => $UNKNOWN, '57P01' => $UNKNOWN, '58030' => $UNKNOWN, '53100' => $UNKNOWN,
            '40001' => 'query_error', ($backend eq 'postgresql' ? ('40P01' => 'query_error') : ()));
        for my $state (sort keys %state) {
            my $dbh = bless {state => $state, Active => 1}, 'CommitOutcome::Handle';
            my $error = Selecto->adapter($backend => (dbh => $dbh))->_commit_failure("DBD::X::db do failed: database\n");
            is($error->code, $state{$state}, "$backend, SQLSTATE '$state': $state{$state}");
            is($dbh->{Active}, $state{$state} eq $UNKNOWN ? 0 : 1, 'the connection is closed only then');
        }
    }
};

{
    package CommitOutcome::Handle;
    sub state { return $_[0]{state} }
    sub err { return undef }
    sub errstr { return undef }
    sub disconnect { $_[0]{Active} = 0; return 1 }
    package CommitOutcome::Timeout;
}

done_testing;
