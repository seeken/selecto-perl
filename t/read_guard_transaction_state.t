use 5.034;
use strict;
use warnings;
use Test::More;
use Scalar::Util ();
use DBI;
use Selecto;
use Selecto::BoundedQuery;
use lib 't/lib';
use TestSelecto;

# Read guards (bounded streams and savepoint query budgets) and managed
# writes never start on a connection whose transaction they cannot account
# for, and never roll back anything they cannot prove is their own: an
# aborted host transaction stays aborted, a pending host result stays the
# host's, and a transaction the host took over is left alone. Inside the
# host's transaction a stream's statements are the host's like any other.

sub code_of {
    my ($run) = @_;
    return 'ok' if eval { $run->(); 1 };
    my $error = $@;
    return Scalar::Util::blessed($error) && $error->isa('Selecto::Error') ? $error->code : "$error";
}
sub statement {
    my ($sql, $columns) = @_;
    return Selecto::Statement->new(sql => $sql, params => [], columns => $columns // ['n'],
        adapter_name => 'postgresql');
}

subtest 'SQLite: write savepoints are uniquely named' => sub {
    plan skip_all => 'DBD::SQLite unavailable' unless eval { require DBD::SQLite; 1 };
    my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    $dbh->do('CREATE TABLE guard_items (id integer primary key, name text not null)');
    my $domain = TestSelecto::writable_domain(name => 'Items', table => 'guard_items',
        fields => {id => 'integer', name => 'string'});
    my $engine = Selecto::Engine->new(domain => $domain, adapter => Selecto->adapter(sqlite => (dbh => $dbh)));
    my @savepoints;
    $dbh->sqlite_trace(sub { push @savepoints, $1 if $_[0] =~ /\ASAVEPOINT (\S+)/ });
    $dbh->begin_work;
    for my $id (1, 2) {
        $engine->execute_write(Selecto::Write::Command->new(operation => 'insert', relation => 'guard_items',
            assignments => {id => $id, name => "item $id"}, expected_count => 1));
    }
    is(scalar(@savepoints), 2, 'each write inside the host transaction takes a savepoint');
    isnt($savepoints[0], $savepoints[1], 'no two guards share a savepoint name');
    like($_, qr/\Aselecto_write_[0-9a-f]+_[0-9a-f]{8}\z/, 'savepoint names stay recognizable') for @savepoints;
    $dbh->rollback;
    is($dbh->selectrow_array('SELECT COUNT(*) FROM guard_items'), 0, 'the host still owns the outcome');
};

my $url = $ENV{SELECTO_PERL_TEST_POSTGRES_URL};
my ($user, $host, $port, $db) = defined($url) ? $url =~ m{\Apostgres(?:ql)?://([^:@/]+)\@([^:/]+):(\d+)/([^?]+)} : ();
unless ($db && eval { require DBD::Pg; DBD::Pg->import(':async'); 1 }) {
    done_testing;
    exit 0;
}

my $connect = sub {
    return DBI->connect("dbi:Pg:dbname=$db;host=$host;port=$port", $user, '',
        {RaiseError => 1, PrintError => 0, AutoCommit => 1, @_});
};
my $dbh = $connect->();
my $observer = $connect->();
$dbh->do('SET client_min_messages TO warning');
my $table = 'selecto_perl_test_guard_items';
my $domain = TestSelecto::writable_domain(name => 'Items', table => $table,
    fields => {id => 'integer', name => 'string'});
my $adapter = Selecto->adapter(postgresql => (dbh => $dbh));
my $engine = Selecto::Engine->new(domain => $domain, adapter => $adapter);
my $page = $engine->query->select('id')->order_by('id')->limit(5);
my $committed = sub { [map { $_->[0] } @{$observer->selectall_arrayref("SELECT id FROM $table ORDER BY id")}] };
my $insert = sub { $dbh->do("INSERT INTO $table VALUES ($_[0], 'host $_[0]')") };
my $fail = sub { eval { $dbh->do('SELECT 1/0') }; };
my $stream = sub { $adapter->stream_query(statement('SELECT n FROM generate_series(1,5) n'), bounded => 1, @_) };
my $write = sub {
    $engine->execute_write(Selecto::Write::Command->new(operation => 'insert', relation => $table,
        assignments => {id => $_[0], name => "selecto $_[0]"}, expected_count => 1));
};
my $reset = sub {
    eval { $dbh->pg_result } if $dbh->{pg_async_status};
    $dbh->rollback unless $dbh->{AutoCommit};
    $dbh->do('ROLLBACK') if $dbh->pg_ping >= 3;
    delete $dbh->{private_selecto_query_budget_poisoned};
    delete $dbh->{private_selecto_bounded_stream_poisoned};
    $dbh->do("DROP TABLE IF EXISTS $table");
    $dbh->do("CREATE TABLE $table (id integer primary key, name text not null)");
    $dbh->do("INSERT INTO $table VALUES (100, 'baseline')");
};
my $healthy = sub {
    my ($label) = @_;
    ok(!$dbh->{private_selecto_query_budget_poisoned} && !$dbh->{private_selecto_bounded_stream_poisoned},
        "$label: no guard was left poisoned");
    my $rows = eval { Selecto::BoundedQuery->all($engine, $page)->{rows} } // "$@";
    is_deeply($rows, [map { [$_] } @{$committed->()}], "$label: a later bounded read works");
};

subtest 'PostgreSQL 18d: a pending host result refuses every guard before anything is sent' => sub {
    for my $raw (1, 0) {
        my $how = $raw ? 'raw BEGIN' : 'begin_work';
        for my $guard (
            [stream => sub { $stream->() }],
            [bounded_read => sub { Selecto::BoundedQuery->all($engine, $page) }],
            [savepoint_budget => sub { $adapter->begin_query_budget(timeout_ms => 1000, savepoint => 1) }],
            [managed_write => sub { $write->(7) }],
        ) {
            $reset->();
            $raw ? $dbh->do('BEGIN') : $dbh->begin_work;
            $insert->(1);
            $dbh->do("SELECT pg_sleep(0.05); INSERT INTO $table VALUES (2, 'host async')", {pg_async => DBD::Pg::PG_ASYNC()});
            is(code_of($guard->[1]), 'transaction_state_unsafe', "$how, $guard->[0]: refused with a typed error");
            ok($dbh->{pg_async_status}, "$how, $guard->[0]: the host's result is still pending");
            $dbh->pg_result;
            $insert->(3);
            $raw ? $dbh->do('COMMIT') : $dbh->commit;
            is_deeply($committed->(), [1, 2, 3, 100], "$how, $guard->[0]: every host write commits, in one transaction");
            ok($dbh->{AutoCommit} && $dbh->pg_ping == 1, "$how, $guard->[0]: the connection is idle afterwards");
        }
    }
    $reset->();
    $dbh->do("SELECT pg_sleep(0.05)", {pg_async => DBD::Pg::PG_ASYNC()});
    is(code_of(sub { $stream->() }), 'transaction_state_unsafe', 'an idle handle with a pending result is refused too');
    $dbh->pg_result;
    $healthy->('after a pending result');
};

subtest 'PostgreSQL 18c: an aborted host transaction is never reopened by a guard' => sub {
    for my $guard (
        [stream => sub { $stream->() }],
        [bounded_read => sub { Selecto::BoundedQuery->all($engine, $page) }],
        [savepoint_budget => sub { $adapter->begin_query_budget(timeout_ms => 1000, savepoint => 1) }],
    ) {
        $reset->();
        $dbh->begin_work;
        $insert->(1);
        $fail->();
        is(code_of($guard->[1]), 'transaction_state_unsafe', "$guard->[0]: refused with a typed error");
        is($dbh->pg_ping, 4, "$guard->[0]: the host transaction is still aborted");
        ok(!eval { $insert->(2); 1 }, "$guard->[0]: the host's next write still fails");
        $dbh->commit;
        is_deeply($committed->(), [100], "$guard->[0]: nothing of the failed transaction commits");
        $healthy->($guard->[0]);
    }
};

subtest 'PostgreSQL 18b/18e: a host failure mid-stream is never rolled back by the stream' => sub {
    for my $case (
        [sync_next => sub { $fail->() }, sub { $_[0]->next }],
        [sync_close => sub { $fail->() }, sub { $_[0]->close }],
        [async_next => sub { $dbh->do('SELECT 1/0', {pg_async => DBD::Pg::PG_ASYNC()}) }, sub { $_[0]->next }],
        [async_close => sub { $dbh->do('SELECT 1/0', {pg_async => DBD::Pg::PG_ASYNC()}) }, sub { $_[0]->close }],
    ) {
        my ($name, $host_failure, $stream_step) = @$case;
        $reset->();
        $dbh->begin_work;
        $insert->(1);
        my $open = $stream->();
        is_deeply($open->next, [1], "$name: the stream reads inside the host transaction");
        $insert->(2);
        $host_failure->();
        is(code_of(sub { $stream_step->($open) }), 'transaction_state_unsafe', "$name: the stream fails with a typed error");
        ok($open->closed, "$name: the stream is closed");
        if ($dbh->{pg_async_status}) {
            ok(!eval { $dbh->pg_result; 1 }, "$name: the host still receives its own error");
        }
        is($dbh->pg_ping, 4, "$name: the host transaction stays aborted");
        ok(!eval { $insert->(3); 1 }, "$name: the host's later write fails");
        $dbh->commit;
        is_deeply($committed->(), [100], "$name: none of the failed transaction commits");
        $healthy->($name);
    }

    $reset->();
    $dbh->begin_work;
    $insert->(1);
    my @warnings;
    {
        local $SIG{__WARN__} = sub { push @warnings, @_ };
        my $abandoned = $stream->();
        $abandoned->next;
        $fail->();
    }
    like("@warnings", qr/bounded stream abandoned: the host transaction has already failed/, 'abandoning it warns instead of looking clean');
    is($dbh->pg_ping, 4, 'an abandoned stream leaves the aborted host transaction aborted');
    $dbh->commit;
    is_deeply($committed->(), [100], 'and nothing of it commits');
};

subtest 'PostgreSQL 18f: a transaction the host took over is never rolled back' => sub {
    for my $takeover (
        [dbi => sub { $dbh->rollback; $dbh->begin_work; $insert->(5) }, sub { $dbh->commit }],
        [raw => sub { $dbh->do('ROLLBACK'); $dbh->do('BEGIN'); $insert->(5) }, sub { $dbh->do('COMMIT') }],
    ) {
        my ($name, $take, $commit) = @$takeover;
        $reset->();
        my $open = $stream->();
        is_deeply($open->next, [1], "$name: the stream reads in its own transaction");
        # (The host's own DBI calls are not intercepted: taking the handle over is the
        # host's misuse, and the stream must not roll the new transaction back.)
        $take->();
        is(code_of(sub { $open->close }), 'transaction_state_unsafe', "$name: the stream sees the takeover");
        ok($open->closed, "$name: the stream is closed");
        is($dbh->pg_ping, 3, "$name: the host's transaction is left alone");
        $commit->();
        is_deeply($committed->(), [5, 100], "$name: and the host's write commits");
        $dbh->{AutoCommit} = 1 if $name eq 'raw' && !$dbh->{AutoCommit};
        $healthy->($name);
    }
};

subtest "PostgreSQL 18g: a stream's own failure in the host's transaction is the host's to roll back" => sub {
    no warnings 'redefine';
    my $native = \&DBD::Pg::db::do;
    my $timing_out = sub {
        my ($times) = @_;
        return sub {
            my ($handle, $sql) = @_;
            return $native->(@_) unless defined($sql) && $sql =~ /\ACLOSE / && $times-- > 0;
            $native->($handle, q{SET LOCAL statement_timeout = '20ms'});
            return $native->($handle, 'SELECT pg_sleep(0.2)');
        };
    };
    $reset->();
    $dbh->begin_work;
    $insert->(1);
    my $open = $stream->();
    $open->next;
    {
        local *DBD::Pg::db::do = $timing_out->(1);
        is(code_of(sub { $open->close }), 'query_error', 'a close-time timeout is reported');
    }
    is($dbh->pg_ping, 4, 'and the host transaction is left aborted, as any failed statement leaves it');
    $dbh->rollback;
    is_deeply($committed->(), [100], 'which the host rolls back');

    # Its own transaction that cannot be rolled back: the connection goes, so that a
    # COMMIT fails rather than reports success.
    for my $abandon (0, 1) {
        $reset->();
        my $own = $connect->();
        my $own_adapter = Selecto::PostgreSQL->new(dbh => $own);
        my $held = $own_adapter->stream_query(statement('SELECT n FROM generate_series(1,5) n'), bounded => 1);
        $held->next;
        my @warnings;
        my $how = $abandon ? 'abandoned' : 'closed';
        {
            local $SIG{__WARN__} = sub { push @warnings, @_ };
            local *DBD::Pg::db::rollback = sub { die "rollback refused\n" };
            if ($abandon) {
                undef $held;
            } else {
                is(code_of(sub { $held->close }), 'stream_cleanup_failed', 'close raises a typed error');
            }
        }
        like("@warnings", qr/bounded stream abandoned/, "$how: abandonment warns") if $abandon;
        ok(!$own->{Active}, "$how: the connection is closed");
        ok(!eval { $own->do('SELECT 1'); 1 }, "$how: the host's next statement fails");
    }
    $reset->();
};

subtest 'PostgreSQL: nested guards each own a unique savepoint' => sub {
    $reset->();
    $dbh->begin_work;
    $insert->(1);
    my $outer = $stream->();
    is_deeply($outer->next, [1], 'a stream holds a savepoint in the host transaction');
    is_deeply(Selecto::BoundedQuery->all($engine, $page)->{rows}, [[1], [100]],
        'a bounded read nested inside it takes and releases its own savepoint');
    is_deeply($outer->next, [2], 'the stream is undisturbed');
    $fail->();
    is(code_of(sub { Selecto::BoundedQuery->all($engine, $page) }), 'transaction_state_unsafe',
        'after the host fails, a nested guard refuses instead of rolling back to any savepoint');
    is(code_of(sub { $outer->close }), 'transaction_state_unsafe', 'and the stream leaves its savepoint to the host');
    is($dbh->pg_ping, 4, 'the host transaction is still aborted');
    $dbh->commit;
    is_deeply($committed->(), [100], 'nothing of it commits');
    $healthy->('nested guards');
};

subtest 'PostgreSQL: healthy guards behave as before' => sub {
    $reset->();
    my $own = $stream->();
    ok(!$dbh->{AutoCommit}, 'an idle handle gets the stream\'s own transaction');
    {
        # (Looked at as the stream itself: the handle is the stream's until it closes.)
        no warnings 'once';
        local $Selecto::PostgreSQL::Stream::PASS = 1;
        is(($dbh->selectrow_array('SHOW transaction_read_only'))[0], 'on', 'which is read only');
    }
    is_deeply([map { $own->next } 1 .. 5], [[1], [2], [3], [4], [5]], 'every row');
    is($own->next, undef, 'exhaustion closes it');
    ok($dbh->{AutoCommit} && $dbh->pg_ping == 1, 'and rolls its own transaction back');
    $own = $stream->();
    $own->close;
    ok($dbh->{AutoCommit} && $dbh->pg_ping == 1, 'an early close does too');

    for my $raw (0, 1) {
        $raw ? $dbh->do('BEGIN') : $dbh->begin_work;
        $insert->(1);
        my $open = $stream->();
        $open->next;
        $open->close;
        $insert->(2);
        is_deeply(Selecto::BoundedQuery->all($engine, $page)->{rows}, [[1], [2], [100]],
            ($raw ? 'raw BEGIN' : 'begin_work') . ': guards inside the host transaction release their savepoints');
        $write->(3);
        $raw ? $dbh->do('COMMIT') : $dbh->commit;
        is_deeply($committed->(), [1, 2, 3, 100], ($raw ? 'raw BEGIN' : 'begin_work') . ': the host commits all of it');
        $dbh->do("DELETE FROM $table WHERE id < 100");
    }

    # The stream's own failure inside the host transaction is the host's, as any
    # failed statement is: the transaction is left aborted for the host.
    $dbh->begin_work;
    $insert->(1);
    $dbh->do(q{SET LOCAL statement_timeout = '50ms'});
    my $slow = $adapter->stream_query(statement('SELECT pg_sleep(0.3)'), bounded => 1);
    is(code_of(sub { $slow->next }), 'query_error', 'the stream\'s own timeout is its own error');
    is($dbh->pg_ping, 4, 'and it leaves the host transaction aborted, never rolled back');
    $dbh->rollback;
    is_deeply($committed->(), [100], 'the host rolls it back');

    $dbh->do(q{SET statement_timeout = '50ms'});
    $slow = $adapter->stream_query(statement('SELECT pg_sleep(0.3)'), bounded => 1);
    is(code_of(sub { $slow->next }), 'query_error', 'a timeout in the stream\'s own transaction');
    ok($dbh->{AutoCommit} && $dbh->pg_ping == 1, 'rolls back its own transaction');
    $dbh->do(q{SET statement_timeout = 0});
    $healthy->('healthy guards');
};

subtest 'PostgreSQL: a bounded read never ends or changes a raw host transaction' => sub {
    # The read is the first thing in the transaction, or follows a host write.
    for my $before (0, 1) {
        my $name = $before ? 'after a host write' : 'first in the transaction';
        $reset->();
        $dbh->do('BEGIN');
        $insert->(1) if $before;
        is_deeply(Selecto::BoundedQuery->all($engine, $page)->{rows}, [$before ? [1] : (), [100]], "$name: the read runs");
        is($dbh->pg_ping, 3, "$name: the host transaction is still open");
        is(($dbh->selectrow_array('SHOW transaction_read_only'))[0], 'off', "$name: and still writable");
        $insert->(2);
        $dbh->do('COMMIT');
        is_deeply($committed->(), [$before ? 1 : (), 2, 100], "$name: every host write commits");
    }

    # Reads in a row, with a host write before, between and after them.
    require Selecto::API::Explorer;
    my $explorer = Selecto::API::Explorer->new(id => 'items', publication => 'guard', clock => '2026-12-01T00:00:00Z');
    my %read = (
        bounded  => sub { scalar @{Selecto::BoundedQuery->all($engine, $page)->{rows}} },
        all      => sub { scalar @{$engine->all($page)->{rows}} },
        stream   => sub { my $open = $engine->stream($page); my $count = 0; $count++ while $open->next; $count },
        explorer => sub {
            my $answer = $explorer->request($engine, {method => 'POST', path => '/api/v1/selecto/explorer-query',
                content_type => 'application/json', body => {format => 'selecto.explorer-query', format_version => 1, query => {select => ['id']}}});
            scalar @{JSON::PP->new->decode($answer->{body})->{data}{rows} // die $answer->{body}};
        },
    );
    for my $begin ('BEGIN', 'begin_work') {
        for my $name (sort keys %read) {
            $reset->();
            $begin eq 'BEGIN' ? $dbh->do('BEGIN') : $dbh->begin_work;
            my @seen;
            for my $write (1, 2) {
                $insert->($write);
                push @seen, eval { $read{$name}->() } // "$@";
            }
            $insert->(3);
            $begin eq 'BEGIN' ? $dbh->do('COMMIT') : $dbh->commit;
            is_deeply(\@seen, [2, 3], "$begin, $name: both reads see the writes before them");
            is_deeply($committed->(), [1, 2, 3, 100], "$begin, $name: every write commits");
        }
    }

    # Its own transaction is read only.
    $reset->();
    my $native = \&DBD::Pg::db::selectrow_array;
    my $mode;
    {
        no warnings qw(redefine once);
        local *Selecto::PostgreSQL::execute_query = sub { $mode = ($native->($dbh, 'SHOW transaction_read_only'))[0]; die "seen\n" };
        eval { $adapter->_bounded_direct_own_query(statement('SELECT 1'), timeout_ms => 1000, dispatch => sub { $adapter->execute_query }) };
    }
    is($mode, 'on', 'a read on an idle handle is in a READ ONLY transaction') unless $dbh->can('pg_transaction_status');
    is($dbh->pg_ping, 1, 'which ends with it');

    # The probe itself fails and cannot say whose transaction is open.
    $reset->();
    my $own = $connect->();
    my $own_engine = Selecto::Engine->new(domain => $domain, adapter => Selecto->adapter(postgresql => (dbh => $own)));
    $own->do('BEGIN');
    $own->do("INSERT INTO $table VALUES (1, 'host 1')");
    my @sent;
    {
        no warnings qw(redefine once);
        my $do = \&DBD::Pg::db::do;
        local *DBD::Pg::db::do = sub { push @sent, $_[1]; $do->(@_) };
        local *DBD::Pg::db::selectrow_array = sub { $native->($_[0], 'SELECT 1/0') };
        isnt(code_of(sub { Selecto::BoundedQuery->all($own_engine, $page) }), 'ok', 'a failed probe refuses the read');
    }
    is_deeply([grep { /ROLLBACK/ } @sent], [], 'it rolls nothing back');
    ok(!eval { $own->do('COMMIT'); 1 }, 'and a later COMMIT fails instead of reporting success');
    is_deeply($committed->(), [100], 'with nothing committed');
};

$dbh->do("DROP TABLE IF EXISTS $table");
done_testing;
