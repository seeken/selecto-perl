use 5.034;
use strict;
use warnings;
use Test::More;
use File::Temp ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::BoundedQuery ();
use Selecto::Statement    ();
use lib 't/lib';
use TestPostgreSQL ();

# With AutoCommit on, a PostgreSQL query budget opens a transaction of its own:
# its timeout, everything it guards and its end run in that one transaction, so
# a transaction-mode connection pooler (PgBouncer, Supavisor) keeps them on one
# server backend, and no statement of the budget's changes the session.

plan skip_all => 'SELECTO_PERL_TEST_POSTGRES_URL is not set' unless TestPostgreSQL->configured;
plan skip_all => 'DBD::Pg is not installed' unless eval { require DBD::Pg; 1 };

sub code {
    my ($run) = @_;
    my $ok = eval { $run->(); 1 };
    return $ok ? 'ok' : blessed($@) && $@->can('code') ? $@->code : "$@";
}

sub statement {
    my ($sql, $columns) = @_;
    return Selecto::Statement->new(sql => $sql, params => [], columns => $columns // ['n'],
        adapter_name => 'postgresql');
}

# libpq's trace of $work: each server round trip as [statement, transaction
# status after it] (ReadyForQuery: I idle, T in a transaction, E failed).
sub trips {
    my ($dbh, $work) = @_;
    my ($fh, $path) = File::Temp::tempfile(UNLINK => 1);
    $dbh->pg_server_trace($fh);
    my $ok = eval { $work->(); 1 };
    my $error = $@;
    $dbh->pg_server_untrace;
    close $fh;
    die $error unless $ok;
    open my $read, '<', $path or die $!;
    my (@trips, $sql);
    while (my $line = <$read>) {
        if ($line =~ /\tF\t\d+\tQuery\t "(.*)"$/) { $sql = $1 }
        elsif ($line =~ /\tF\t\d+\tParse\t "[^"]*" "(.*)"/) { $sql = $1 }
        elsif ($line =~ /\tB\t\d+\tReadyForQuery\t ([ITE])$/) {
            push @trips, [$sql // '(prepared)', $1];
            undef $sql;
        }
    }
    plan skip_all => 'this libpq does not trace in the expected format' unless @trips;
    return \@trips;
}

sub pings { grep { $_->[0] =~ /\A\/\* DBD::Pg ping test/ } @{$_[0]} }

# The budget's statements, from its opening BEGIN to its COMMIT, all inside one
# transaction, and none of them a session-level setting.
sub one_transaction {
    my ($trips, $label) = @_;
    my @rest = grep { $_->[0] !~ /\A\/\* DBD::Pg ping test/ } @$trips;
    like $rest[0][0], qr/\ABEGIN; SELECT .*pg_catalog\.set_config\('statement_timeout', .*, true\)/s,
        "$label: the budget opens its transaction with its timeout, in one round trip";
    is $rest[-1][0], 'COMMIT', "$label: and its close ends it";
    is $rest[-1][1], 'I', "$label: leaving the connection idle";
    my @inside = map { $_->[1] } @rest[0 .. $#rest - 1];
    ok !grep({ $_ eq 'I' } @inside), "$label: every statement between ran inside that transaction"
        or diag explain \@rest;
    ok !grep({ $_->[0] =~ /set_config\('statement_timeout'[^;]*,\s*false\s*\)/ } @$trips),
        "$label: nothing sets the session's statement_timeout";
}

sub connect_pg {
    my $dbh = TestPostgreSQL->connect(PrintWarn => 0);
    $dbh->do('SET client_min_messages TO warning');
    return ($dbh, Selecto->adapter(postgresql => (temporary_relations => 1, default_timezone => 'UTC', dbh => $dbh)));
}

sub show { ($_[0]->selectrow_array('SHOW statement_timeout'))[0] }

sub back_in_autocommit {
    my ($dbh, $timeout, $label) = @_;
    is show($dbh), $timeout, "$label: the session timeout is unchanged";
    ok $dbh->{Active} && $dbh->{AutoCommit}, "$label: the handle is back in autocommit";
    is $dbh->pg_ping, 1, "$label: with no transaction open";
    ok !$dbh->{private_selecto_query_budget_poisoned}, "$label: and needs no recovery";
}

subtest 'setup, guarded statements and end share one transaction' => sub {
    my ($dbh, $adapter) = connect_pg();
    $dbh->do(q{SET statement_timeout = '3s'});
    my (@seen, $guard);
    my $trips = trips($dbh, sub {
        $guard = $adapter->begin_query_budget(timeout_ms => 1500);
        push @seen, [$dbh->selectrow_array(
            q{SELECT current_setting('statement_timeout'), CAST(transaction_timestamp() AS text)})];
        $dbh->do('SELECT pg_sleep(0.02)');
        $guard->check;
        push @seen, [$dbh->selectrow_array(
            q{SELECT current_setting('statement_timeout'), CAST(transaction_timestamp() AS text)})];
        $guard->close;
    });
    one_transaction($trips, 'guarded statements');
    is $seen[0][0], '1500ms', 'the guarded statement sees the budget timeout';
    like $seen[1][0], qr/\A\d+ms\z/, 'the re-armed timeout is in force after a check';
    cmp_ok +($seen[1][0] =~ /(\d+)/)[0], '<', 1500, 'with the time left';
    is $seen[1][1], $seen[0][1], 'both guarded statements ran in the same transaction';
    isnt +($dbh->selectrow_array('SELECT CAST(transaction_timestamp() AS text)'))[0], $seen[0][1],
        'which ended with the budget';
    back_in_autocommit($dbh, '3s', 'after a budget');
    $dbh->disconnect;
};

subtest 'the stricter host ceiling still wins' => sub {
    my ($dbh, $adapter) = connect_pg();
    $dbh->do(q{SET statement_timeout = '40ms'});
    my $guard = $adapter->begin_query_budget(timeout_ms => 5000);
    is show($dbh), '40ms', 'a stricter session timeout is kept inside the budget';
    isnt code(sub { $dbh->do('SELECT pg_sleep(0.3)') }), 'ok', 'and interrupts a statement';
    $guard->close;
    back_in_autocommit($dbh, '40ms', 'after the host ceiling interrupted');
    $dbh->do('SET statement_timeout = 0');
    $guard = $adapter->begin_query_budget(timeout_ms => 60);
    is show($dbh), '60ms', 'without one, the budget sets the timeout';
    $guard->close;
    back_in_autocommit($dbh, '0', 'after an unbounded session');
    $dbh->disconnect;
};

subtest 'a timeout and a guarded error end the transaction too' => sub {
    my ($dbh, $adapter) = connect_pg();
    my ($observer) = connect_pg();
    $dbh->do('CREATE TABLE IF NOT EXISTS budget_txn_writes (id integer)');
    $dbh->do('TRUNCATE budget_txn_writes');
    $dbh->do(q{SET statement_timeout = '3s'});
    my $guard;
    my $trips = trips($dbh, sub {
        $guard = $adapter->begin_query_budget(timeout_ms => 100);
        my $ok = eval { $dbh->do('SELECT pg_sleep(1)'); 1 };
        ok !$ok, 'the budget interrupts a long statement';
        is $dbh->state, '57014', 'as a statement timeout';
        $guard->close;
    });
    one_transaction($trips, 'after a timeout');
    is $trips->[-2][1], 'E', 'the interrupted statement failed the transaction, which the COMMIT rolls back';
    back_in_autocommit($dbh, '3s', 'after a timeout');

    $trips = trips($dbh, sub {
        $guard = $adapter->begin_query_budget(timeout_ms => 1000);
        $dbh->do('INSERT INTO budget_txn_writes VALUES (1)');
        isnt code(sub { $dbh->do('SELECT 1/0') }), 'ok', 'a guarded statement fails';
        $guard->close;
    });
    one_transaction($trips, 'after a guarded error');
    back_in_autocommit($dbh, '3s', 'after a guarded error');
    is $observer->selectrow_array('SELECT count(*) FROM budget_txn_writes'), 0,
        'a write before the error is rolled back with the transaction';

    $guard = $adapter->begin_query_budget(timeout_ms => 1000);
    $dbh->do('INSERT INTO budget_txn_writes VALUES (2)');
    is $observer->selectrow_array('SELECT count(*) FROM budget_txn_writes'), 0,
        'a guarded write is not visible before the budget closes';
    $guard->close;
    is $observer->selectrow_array('SELECT count(*) FROM budget_txn_writes'), 1,
        'and is committed when it closes';
    back_in_autocommit($dbh, '3s', 'after a guarded write');
    $dbh->do('DROP TABLE budget_txn_writes');
    $_->disconnect for $dbh, $observer;
};

subtest 'an open transaction keeps the budget inside it' => sub {
    my ($dbh, $adapter) = connect_pg();
    $dbh->do(q{SET statement_timeout = '3s'});

    # A raw BEGIN leaves AutoCommit on, but the transaction is the host's.
    $dbh->do('BEGIN');
    my $trips = trips($dbh, sub {
        my $guard = $adapter->begin_query_budget(timeout_ms => 500);
        is show($dbh), '500ms', 'the budget applies in the host transaction';
        $guard->close;
    });
    ok !grep({ $_->[0] =~ /\A(?:BEGIN|COMMIT|ROLLBACK)\b/ } @$trips), 'without beginning or ending it';
    ok !grep({ $_->[1] ne 'T' } @$trips), 'every statement ran in it';
    is show($dbh), '3s', 'closing restores the timeout transaction-locally';
    is $dbh->pg_ping, 3, 'and leaves the transaction open for its host';
    $dbh->do('ROLLBACK');
    is show($dbh), '3s', 'the session timeout never changed';

    # A failed host transaction is refused before anything is sent.
    $dbh->do('BEGIN');
    isnt code(sub { $dbh->do('SELECT 1/0') }), 'ok', 'the host transaction fails';
    is code(sub { $adapter->begin_query_budget(timeout_ms => 500) }), 'transaction_state_unsafe',
        'a budget refuses the failed transaction';
    is $dbh->pg_ping, 4, 'which is left for its host';
    $dbh->do('ROLLBACK');
    back_in_autocommit($dbh, '3s', 'after the host rolled back');

    # A host begin_work inside the budget makes the transaction DBI's.
    $dbh->do('CREATE TEMP TABLE budget_txn_host (id integer)');
    my $guard = $adapter->begin_query_budget(timeout_ms => 500);
    $dbh->begin_work;
    $dbh->do('INSERT INTO budget_txn_host VALUES (1)');
    $guard->close;
    ok !$dbh->{AutoCommit} && $dbh->pg_ping == 3, 'closing leaves that transaction to the host';
    is show($dbh), '3s', 'with the timeout restored in it';
    $dbh->commit;
    is $dbh->selectrow_array('SELECT count(*) FROM budget_txn_host'), 1, 'and the host commits it';
    back_in_autocommit($dbh, '3s', 'after the host committed');
    $dbh->disconnect;
};

subtest 'bounded streams run under a savepoint of the budget transaction' => sub {
    my ($dbh, $adapter) = connect_pg();
    $dbh->do(q{SET statement_timeout = '3s'});
    $dbh->do('CREATE TEMP TABLE budget_txn_stream (id integer)');
    my (@rows, $refused, $after, $guard);
    my $trips = trips($dbh, sub {
        $guard = $adapter->begin_query_budget(timeout_ms => 2000);
        my $stream = $adapter->stream_query(statement('SELECT n FROM generate_series(1, 5) n ORDER BY n'),
            bounded => 1, fetch_size => 2);
        while (my $row = $stream->next) {
            push @rows, $row->[0];
            $guard->check(defer_rearm => 1);
            $refused //= code(sub { $adapter->execute_query(statement('SELECT 1 AS n')) });
        }
        $stream->close;
        $after = ($dbh->selectrow_array('SELECT 7'))[0];
        $guard->close;
    });
    is_deeply \@rows, [1 .. 5], 'the stream returns every row';
    is $refused, 'handle_owned_by_stream', 'the handle stays the stream\'s until it closes';
    is $after, 7, 'the budget transaction is usable after the stream';
    one_transaction($trips, 'a bounded stream');
    ok scalar(grep { $_->[0] =~ /\ASAVEPOINT (selecto_stream\w+); SET TRANSACTION READ ONLY\z/ } @$trips),
        'the stream takes a read-only savepoint';
    ok scalar(grep { $_->[0] =~ /\AROLLBACK TO SAVEPOINT (selecto_stream\w+); RELEASE SAVEPOINT \1\z/ } @$trips),
        'and rolls back to it at its close';
    ok !grep({ $_->[0] =~ /\A(?:begin|BEGIN READ ONLY|ROLLBACK)\z/ } @$trips), 'without a transaction of its own';
    back_in_autocommit($dbh, '3s', 'after a stream');

    # A hand-built write fails as read-only, and only its savepoint is lost.
    $guard = $adapter->begin_query_budget(timeout_ms => 2000);
    isnt code(sub {
        my $stream = $adapter->stream_query(statement(
            'WITH w AS (INSERT INTO budget_txn_stream VALUES (1) RETURNING id) SELECT id AS n FROM w'),
            bounded => 1);
        $stream->next;
        $stream->close;
    }), 'ok', 'a stream that writes is refused';
    is_deeply [$dbh->selectrow_array('SELECT 8')], [8], 'the budget transaction stays usable';
    $guard->close;
    is $dbh->selectrow_array('SELECT count(*) FROM budget_txn_stream'), 0, 'nothing was written';
    back_in_autocommit($dbh, '3s', 'after a refused stream');

    # A stream past its budget stops, and the budget still ends cleanly.
    $guard = $adapter->begin_query_budget(timeout_ms => 150);
    my $stream = $adapter->stream_query(statement(
        'SELECT n FROM generate_series(1, 40) n WHERE pg_sleep(0.03) IS NOT NULL'), bounded => 1, fetch_size => 1);
    my $failed = eval { while ($stream->next) { $guard->check(defer_rearm => 1) } 1 } ? undef : $@;
    my $stopped = blessed($failed) && $failed->can('code')
        ? ($failed->code eq 'query_error' ? $failed->details->{category} // '' : $failed->code) : "$failed";
    like $stopped, qr/\A(?:query_budget_exceeded|query_canceled)\z/, "the stream stops at its deadline ($stopped)";
    ok $stream->closed, 'and closes';
    eval { $guard->close };
    back_in_autocommit($dbh, '3s', 'after a stream timed out');
    $dbh->disconnect;
};

# The deadline can pass while the caller holds a row, so that check finds it and
# not the next FETCH. The stream ends then too.
subtest 'a deadline that check finds first' => sub {
    for my $host (0, 1) {
        my $where = $host ? 'in a host transaction' : 'in autocommit';
        my ($dbh, $adapter) = connect_pg();
        $dbh->begin_work if $host;
        my $guard = $adapter->begin_query_budget(timeout_ms => 50);
        my $stream = $adapter->stream_query(statement('SELECT n FROM generate_series(1, 3) n'),
            bounded => 1, fetch_size => 1);
        is_deeply $stream->next, [1], "a row arrives $where";
        select undef, undef, undef, 0.1;
        is code(sub { $guard->check(defer_rearm => 1) }), 'query_budget_exceeded', 'check finds the deadline';
        ok $stream->closed, 'the stream is closed';
        $guard->close;
        is code(sub { $adapter->execute_query(statement('SELECT 1 AS n')) }), 'ok', 'the handle reads again';
        is code(sub { $stream->close }), 'ok', 'closing the stream again does nothing';
        is $dbh->selectrow_array('SELECT pg_catalog.count(*) FROM pg_catalog.pg_cursors'), 0, 'no cursor is left';
        $dbh->rollback if $host;
        $dbh->disconnect;
    }
};

subtest 'Selecto::BoundedQuery in autocommit' => sub {
    my ($dbh, $adapter) = connect_pg();
    $dbh->do(q{SET statement_timeout = '3s'});
    $dbh->do('CREATE TEMP TABLE budget_txn_rows (id integer primary key, label text)');
    $dbh->do(q{INSERT INTO budget_txn_rows SELECT n, 'row ' || n FROM generate_series(1, 150) n});
    $dbh->do('CREATE TEMP VIEW budget_txn_slow AS SELECT id, label FROM budget_txn_rows WHERE pg_sleep(0.02) IS NOT NULL');
    my $engine = Selecto::Engine->new(adapter => $adapter,
        domain => Selecto::Domain->new(
    name => 'Rows',
    rows => 'shared',
    table => 'budget_txn_rows',
    primary_key => 'id',
    fields => {id => 'integer', label => 'string'},
));
    my $result;
    my $trips = trips($dbh, sub {
        $result = Selecto::BoundedQuery->all($engine, $engine->query->select('id', 'label')->order_by('id'),
            max_rows => 10_000, timeout_ms => 2000);
    });
    is scalar(@{$result->{rows}}), 150, 'the result comes back whole';
    is_deeply $result->{rows}[0], [1, 'row 1'], 'in order';
    one_transaction($trips, 'a bounded query');
    ok scalar(grep { $_->[0] =~ /\ADECLARE selecto_stream/ } @$trips), 'through a cursor';
    back_in_autocommit($dbh, '3s', 'after a bounded query');

    my $slow = Selecto::Engine->new(adapter => $adapter,
        domain => Selecto::Domain->new(
    name => 'Slow_rows',
    label => 'Slow rows',
    table => 'budget_txn_slow',
    rows => 'shared',
    primary_key => 'id',
    fields => {id => 'integer', label => 'string'},
));
    isnt code(sub { Selecto::BoundedQuery->all($slow, $slow->query->select('id')->order_by('id'),
        max_rows => 10_000, timeout_ms => 100) }), 'ok', 'a bounded query past its budget fails';
    back_in_autocommit($dbh, '3s', 'after a bounded query timed out');
    is_deeply [$dbh->selectrow_array('SELECT 1')], [1], 'and the handle is usable';
    $dbh->disconnect;
};

done_testing;
