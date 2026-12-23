use 5.034;
use strict;
use warnings;
use Test::More;
use Scalar::Util qw(blessed refaddr);
use Time::HiRes qw(alarm sleep);
use DBI ();
use Selecto;
use Selecto::Stream ();
use Selecto::PostgreSQL ();
use Selecto::SQLite ();
use Selecto::MySQL ();
use Selecto::MariaDB ();
use Selecto::DuckDB ();
use lib 't/lib';
use TestSelecto;
use TestPostgreSQL ();

{
    package Lifecycle::HostInterrupt;
    use overload '""' => sub { 'synthetic host interruption' }, fallback => 1;
}
sub caught {
    my ($work) = @_;
    return eval { $work->(); 1 } ? undef : $@;
}
sub alarm_during {
    my ($work, $error, $after) = @_;
    local $SIG{ALRM} = sub { die $error };
    alarm($after // 0.03);
    my $failure = caught($work);
    alarm(0);
    return $failure;
}
sub statement {
    my ($backend, $sql) = @_;
    return Selecto::Statement->new(sql => $sql, params => [], columns => ['id'], adapter_name => $backend);
}

subtest 'native host errors and cleanup failure precedence' => sub {
    my $host = bless {}, 'Lifecycle::HostInterrupt';
    { package Lifecycle::FalseInterrupt; use overload 'bool' => sub { 0 }, '""' => sub { 'false host interruption' }, fallback => 1; }
    my $false_host = bless {}, 'Lifecycle::FalseInterrupt';
    my $zero_class = bless {}, '0';
    for my $class (qw(Selecto::PostgreSQL Selecto::SQLite Selecto::MySQL Selecto::MariaDB Selecto::DuckDB)) {
        my $adapter = $class->new(dbh => TestSelecto::DBH->new);
        is refaddr($adapter->normalize_error($host)), refaddr($host), "$class preserves a host exception";
        is refaddr($adapter->normalize_error($false_host)), refaddr($false_host), "$class preserves a false-valued host exception";
        is refaddr($adapter->normalize_error($zero_class)), refaddr($zero_class), "$class preserves an unusual blessed package name";
        my $future = Selecto::Error->new(code => 'future_refusal', message => 'refused');
        is refaddr($adapter->normalize_error($future)), refaddr($future), "$class preserves unknown blessed refusals";
    }
    {
        package Lifecycle::Connection;
        sub disconnect { push @{$_[0]{events}}, 'disconnect'; $_[0]{Active} = 0; return 1; }
        package Lifecycle::Statement;
        sub fetchrow_array { return 7; }
        sub finish { push @{$_[0]{events}}, 'finish'; die($_[0]{finish_error} // 'synthetic finish failure'); }
    }
    for my $primary (undef, $host, Selecto::Error->new(code => 'future_refusal', message => 'refused')) {
        my @events;
        my $dbh = bless {Active => 1, events => \@events}, 'Lifecycle::Connection';
        my $sth = bless {events => \@events}, 'Lifecycle::Statement';
        my $stream = Selecto::Stream->new(sth => $sth, dbh => $dbh, columns => ['id'], types => ['integer'],
            decode => sub { die $primary if defined $primary; return $_[0] },
            normalize_error => sub { return $_[0] });
        my $failure = caught(sub { defined($primary) ? $stream->next : $stream->close });
        if (defined $primary) {
            is refaddr($failure), refaddr($primary), 'primary exception takes precedence after cleanup';
        } else {
            is eval { $failure->code }, 'stream_cleanup_failed', 'explicit finish failure is typed';
            ok $failure->details->{connection_closed}, 'cleanup refusal reports successful connection quarantine';
        }
        is_deeply \@events, [qw(finish disconnect)], 'statement completion precedes quarantining the connection';
        ok $stream->closed && !$dbh->{Active}, 'a failed finish cannot return a reusable connection';
        $stream->close;
        is_deeply \@events, [qw(finish disconnect)], 'cleanup and quarantine happen exactly once';
    }
    for my $finish_error ($false_host, Selecto::Error->new(code => 'unknown_finish_refusal', message => 'refused')) {
        my @events;
        my $dbh = bless {Active => 1, events => \@events}, 'Lifecycle::Connection';
        my $sth = bless {events => \@events, finish_error => $finish_error}, 'Lifecycle::Statement';
        my $stream = Selecto::Stream->new(sth => $sth, dbh => $dbh, columns => ['id'], types => ['integer'],
            decode => sub { return $_[0] }, normalize_error => sub { return $_[0] });
        my $failure = caught(sub { $stream->close });
        is refaddr($failure), refaddr($finish_error), 'a blessed cleanup exception retains exact identity, even with false boolean overload';
        ok $stream->closed && !$dbh->{Active}, 'blessed finish failure still quarantines the connection';
        is_deeply \@events, [qw(finish disconnect)], 'blessed close errors are thrown only after disconnect';
    }
    done_testing;
};

subtest 'PostgreSQL control and read cleanup retain false-valued host exceptions' => sub {
    {
        package Lifecycle::InjectedPgHandle;
        our @ISA = ('TestSelecto::DBH');
        sub do {
            my ($self, $sql) = @_;
            push @{$self->{events}}, $sql;
            die $self->{failure} if $sql eq ($self->{fail_sql} // '');
            return '0E0';
        }
        sub selectrow_array { die $_[0]{failure}; }
        sub state { return $_[0]{state}; }
        sub disconnect { push @{$_[0]{events}}, 'disconnect'; $_[0]{Active} = 0; return 1; }
        package Lifecycle::InjectedPipelineHandle;
        our @ISA = ('Lifecycle::InjectedPgHandle');
        sub pg_pipeline { push @{$_[0]{events}}, 'pipeline'; die $_[0]{failure}; }
        package Lifecycle::InjectedPg;
        use Mojo::Base 'Selecto::PostgreSQL';
        sub _pg_session_checked { return 1; }
        sub _refuse_pending_result { return; }
        sub _pg_transaction_status { return $_[0]{transaction_status} // 0; }
        sub _read_guard_scope { return 'own'; }
        sub _pg_require_utf8 { return; }
        sub _reads_unasked { return 0; }
        sub _pg_pipeline_available { return $_[0]{pipeline} ? 1 : 0; }
    }
    my $host = bless {}, 'Lifecycle::FalseInterrupt';
    for my $phase ('begin', 'commit') {
        my $dbh = Lifecycle::InjectedPgHandle->new;
        $dbh->{AutoCommit} = 1;
        $dbh->{failure} = $host;
        $dbh->{fail_sql} = $phase eq 'begin' ? 'BEGIN ISOLATION LEVEL READ COMMITTED' : 'COMMIT';
        my $adapter = Lifecycle::InjectedPg->new(dbh => $dbh);
        $adapter->{_selecto_library_transaction} = 1;
        $adapter->{_selecto_pg_own_transaction} = $phase eq 'commit' ? 1 : 0;
        my $method = '_' . $phase . '_transaction';
        my $error = caught(sub { $adapter->$method });
        is refaddr($error), refaddr($host), "$phase retains the exact false-valued interruption";
        is_deeply $dbh->events, [$dbh->{fail_sql}], "$phase is attempted once without replay";
    }
    for my $status (0 .. 4) {
        my $dbh = Lifecycle::InjectedPgHandle->new;
        $dbh->{AutoCommit} = 1;
        $dbh->{Active} = 1;
        $dbh->{failure} = $host;
        my $adapter = Lifecycle::InjectedPg->new(dbh => $dbh, transaction_status => $status);
        $adapter->{_selecto_library_transaction} = 1;
        my $runs = 0;
        my $error = caught(sub { $adapter->_managed_transaction(sub { ++$runs }) });
        is refaddr($error), refaddr($host), "legacy BEGIN status $status retains the exact false-valued interruption";
        is $runs, 0, "legacy BEGIN status $status never runs transaction work after interruption";
        is scalar(grep { $_ eq 'disconnect' } @{$dbh->events}), $status ? 1 : 0,
            "legacy BEGIN status $status quarantines non-idle connections exactly once";
        is $dbh->{Active}, $status ? 0 : 1, "legacy BEGIN status $status returns ownership only after cleanup";
    }
    {
        my $dbh = Lifecycle::InjectedPgHandle->new;
        $dbh->{AutoCommit} = 1;
        $dbh->{failure} = $host;
        $dbh->{state} = '25P02';
        my $adapter = Lifecycle::InjectedPg->new(dbh => $dbh, transaction_status => 3);
        $adapter->{_selecto_library_transaction} = 1;
        my $runs = 0;
        my $error = caught(sub { $adapter->_managed_transaction(sub { ++$runs }) });
        is refaddr($error), refaddr($host), 'an aborted host transaction retains its original interruption';
        is $runs, 0, 'an aborted host transaction never replays interrupted work';
        is_deeply $dbh->events, [], 'the already aborted host transaction remains owned by its host';
    }
    {
        my $dbh = Lifecycle::InjectedPgHandle->new;
        $dbh->{AutoCommit} = 1;
        $dbh->{failure} = 'synthetic driver BEGIN failure';
        my $adapter = Lifecycle::InjectedPg->new(dbh => $dbh, transaction_status => 4);
        $adapter->{_selecto_library_transaction} = 1;
        my $runs = 0;
        my $value = $adapter->_managed_transaction(sub { ++$runs; return 'driver fallback'; });
        is $value, 'driver fallback', 'a raw driver-string failure retains the legacy fallback';
        is $runs, 1, 'the raw-driver fallback still runs its work once';
    }

    for my $pipeline (0, 1) {
        my $dbh = ($pipeline ? 'Lifecycle::InjectedPipelineHandle' : 'Lifecycle::InjectedPgHandle')->new(
            {rows => [[7]], types => ['integer']});
        $dbh->{Active} = 1;
        $dbh->{failure} = $host;
        $dbh->{fail_sql} = 'ROLLBACK';
        my $adapter = Lifecycle::InjectedPg->new(dbh => $dbh, pipeline => $pipeline);
        my $error = caught(sub { $adapter->execute_query(statement('postgresql', 'SELECT 7')) });
        is refaddr($error), refaddr($host), ($pipeline ? 'pipeline primary' : 'read rollback') . ' retains its false-valued host exception';
        is scalar(grep { $_ eq 'disconnect' } @{$dbh->events}), 1, 'uncertain read cleanup disconnects exactly once';
        ok !$dbh->{Active}, 'the exception is returned after quarantining the connection';
    }
    done_testing;
};

subtest 'bounded execution preserves primary and cleanup exceptions independently of boolean value' => sub {
    require Selecto::BoundedQuery;
    {
        package Lifecycle::BoundedDeadline;
        sub check { return; }
        sub close {
            my ($self) = @_;
            push @{$self->{events}}, 'deadline';
            die $self->{error} if exists $self->{error};
            return;
        }
        package Lifecycle::BoundedStream;
        sub next {
            my ($self) = @_;
            die $self->{error} if exists $self->{error};
            return $self->{read}++ ? undef : [7, 0];
        }
        sub close {
            my ($self) = @_;
            push @{$self->{events}}, 'stream';
            die $self->{close_error} if exists $self->{close_error};
            return;
        }
        package Lifecycle::BoundedAdapter;
        use Mojo::Base 'Selecto::SQLite';
        sub bounded_stream_supported { return 1; }
        sub query_budget_supported { return 1; }
        sub bounded_direct_supported { return $_[0]{direct} ? 1 : 0; }
        sub bounded_result_statement { return $_[1]; }
        sub begin_query_budget { return $_[0]{deadline}; }
        sub stream_query { return $_[0]{stream}; }
        sub execute_query {
            my ($self) = @_;
            die $self->{error} if exists $self->{error};
            return {columns => ['id', 'guard'], rows => [[7, 0]]};
        }
    }
    my $host = bless {}, 'Lifecycle::FalseInterrupt';
    my $secondary = Selecto::Error->new(code => 'future_cleanup_refusal', message => 'synthetic cleanup refusal');
    my @cases = (
        ['primary before stream cleanup', 0, $host, $secondary, undef],
        ['primary before deadline cleanup', 0, $host, undef, $secondary],
        ['stream cleanup alone', 0, undef, $host, undef],
        ['deadline cleanup alone', 0, undef, undef, $host],
        ['first cleanup before later cleanup', 0, undef, $host, $secondary],
        ['direct primary before cleanup', 1, $host, undef, $secondary],
        ['direct cleanup alone', 1, undef, undef, $host],
    );
    for my $case (@cases) {
        my ($name, $direct, $primary, $stream_error, $deadline_error) = @$case;
        my @events;
        my $deadline = bless {events => \@events, defined($deadline_error) ? (error => $deadline_error) : ()}, 'Lifecycle::BoundedDeadline';
        my $stream = bless {events => \@events, defined($primary) ? (error => $primary) : (),
            defined($stream_error) ? (close_error => $stream_error) : ()}, 'Lifecycle::BoundedStream';
        my $adapter = Lifecycle::BoundedAdapter->new(dbh => TestSelecto::DBH->new, deadline => $deadline,
            stream => $stream, direct => $direct, defined($primary) ? (error => $primary) : ());
        my $engine = Selecto::Engine->new(domain => TestSelecto::people_domain(), adapter => $adapter);
        my $error = caught(sub { Selecto::BoundedQuery->execute($engine, statement('sqlite', 'SELECT 7'), max_rows => 1) });
        is refaddr($error), refaddr($host), "$name: preserves the exact false-valued exception";
        is_deeply \@events, $direct ? ['deadline'] : ['stream', 'deadline'], "$name: all cleanup runs once in ownership order";
    }
    done_testing;
};

subtest 'SQLite signals, decoding and transactions use one connection scope' => sub {
    plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };
    my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    $dbh->do('PRAGMA temp_store=MEMORY');
    $dbh->do('CREATE TABLE records (id INTEGER PRIMARY KEY, label TEXT)');
    $dbh->do(q{INSERT INTO records VALUES (1, 'first'), (2, 'second'), (3, 'third')});
    my $adapter = Selecto::SQLite->new(dbh => $dbh);
    my $host = bless {}, 'Lifecycle::HostInterrupt';
    my $entered = 0;

    # The functions start the short alarm themselves, so that it always finds
    # the statement running. It ends the sleep, however late it comes. The first alarm only ends a test that hangs.
    $dbh->sqlite_create_function('selecto_lifecycle_pause', 1, sub { ++$entered; alarm(0.03); sleep(10); return $_[0] });
    my $error = alarm_during(sub { $adapter->execute_query(statement('sqlite', 'SELECT selecto_lifecycle_pause(1)')) }, $host, 30);
    ok $entered && blessed($error), 'a signal during real SQLite execution produces a blessed refusal';
    is eval { $error->code }, 'query_error', 'a callback exception converted to text by DBD::SQLite is normalized';
    is $dbh->{ActiveKids}, 0, 'interrupted query has finished its statement before returning';
    is $dbh->selectrow_array('PRAGMA query_only'), 0, 'interrupted query restores host read-only state';
    is $adapter->execute_query(statement('sqlite', 'SELECT 4'))->{rows}[0][0], 4, 'connection is reusable after interrupted query cleanup';

    my $slow_second = 0;
    $dbh->sqlite_create_function('selecto_lifecycle_fetch', 1, sub {
        if ($_[0] == 2) { ++$slow_second; alarm(0.03); sleep(10) }
        return $_[0];
    });
    my $stream = $adapter->stream_query(statement('sqlite', 'SELECT selecto_lifecycle_fetch(id) FROM records'), bounded => 1);
    $error = alarm_during(sub { 1 while $stream->next }, $host, 30);
    ok $slow_second && blessed($error), 'a signal interrupts actual SQLite streaming work';
    ok $stream->closed, 'interrupted SQLite stream is closed before returning';
    is $dbh->{ActiveKids}, 0, 'interrupted stream releases its statement';
    is $dbh->selectrow_array('PRAGMA query_only'), 0, 'interrupted stream restores its connection guard';
    is $adapter->execute_query(statement('sqlite', 'SELECT 5'))->{rows}[0][0], 5, 'connection is reusable after stream interruption';

    {
        package Lifecycle::DecodeSQLite;
        use Mojo::Base 'Selecto::SQLite';
        sub _decode { die $_[0]{host_error}; }
    }
    my $decoder = Lifecycle::DecodeSQLite->new(dbh => $dbh, host_error => $host);
    $error = caught(sub { $decoder->execute_query(statement('sqlite', 'SELECT 1')) });
    is refaddr($error), refaddr($host), 'host decoder exception retains exact identity';
    is $dbh->{ActiveKids}, 0, 'decoder failure has finished its statement';
    $stream = $decoder->stream_query(statement('sqlite', 'SELECT id FROM records'));
    $error = caught(sub { $stream->next });
    is refaddr($error), refaddr($host), 'stream decoder exception retains exact identity';
    ok $stream->closed && $dbh->{ActiveKids} == 0, 'decoder failure finishes stream before handle reuse';

    my $domain = TestSelecto::writable_domain(name => 'Records', table => 'records', fields => {id => 'integer', label => 'string'});
    my $engine = Selecto::Engine->new(domain => $domain, adapter => $adapter);
    $error = alarm_during(sub { $engine->transaction(sub {
        my ($tx) = @_;
        $tx->write->insert->assignments({id => 10, label => 'pending'})->execute;
        sleep(10);
    }) }, $host);
    is refaddr($error), refaddr($host), 'signal inside a transaction preserves its native object';
    ok $dbh->{AutoCommit}, 'transaction interruption completes rollback before returning';
    is $dbh->selectrow_array('SELECT COUNT(*) FROM records WHERE id = 10'), 0, 'interrupted transaction is rolled back';
    is $engine->all($engine->query->select('id')->where(Selecto::Expression->eq('id', 1)))->{rows}[0][0], 1,
        'the connection is reusable after transaction cleanup';

    $error = caught(sub { $engine->transaction(sub {
        my ($tx) = @_;
        $tx->write->insert->assignments({id => 11, label => 'must roll back'})->execute;
        eval { $tx->all($tx->query->select('missing_field')) };
        return 'ignored failure';
    }) });
    is eval { $error->code }, 'unknown_field', 'an ignored failed read poisons its transaction';
    is $dbh->selectrow_array('SELECT COUNT(*) FROM records WHERE id = 11'), 0, 'poisoned read transaction never commits';

    my $nested_runs = 0;
    $error = caught(sub { $engine->transaction(sub {
        my ($outer) = @_;
        $outer->write->insert->assignments({id => 15, label => 'outer pending'})->execute;
        eval { $outer->transaction(sub {
            my ($inner) = @_;
            ++$nested_runs;
            $inner->write->insert->assignments({id => 16, label => 'inner pending'})->execute;
            die $host;
        }) };
        return 'swallowed nested transaction failure';
    }) });
    is refaddr($error), refaddr($host), 'a caught nested transaction failure poisons the outer scope with its original exception';
    is $nested_runs, 1, 'nested transaction callbacks are never replayed';
    is $dbh->selectrow_array('SELECT COUNT(*) FROM records WHERE id IN (15, 16)'), 0, 'both inner and outer pending writes roll back';

    my $left_open;
    $engine->transaction(sub {
        my ($tx) = @_;
        $left_open = $tx->stream($tx->query->select('id'));
        return 'leave stream to its transaction scope';
    });
    ok $left_open->closed, 'a stream left open by its callback closes before transaction completion';
    ok $dbh->{AutoCommit} && $dbh->{ActiveKids} == 0, 'transaction-owned stream cleanup precedes connection reuse';
    is $dbh->selectrow_array('PRAGMA query_only'), 0, 'transaction stream cleanup restores the SQLite guard';

    my $failing_engine = Selecto::Engine->new(domain => $domain, adapter => $decoder);
    $error = caught(sub { $failing_engine->transaction(sub {
        my ($tx) = @_;
        $tx->write->insert->assignments({id => 13, label => 'must roll back'})->execute;
        my $failing_stream = $tx->stream($tx->query->select('id'));
        eval { $failing_stream->next };
        return 'ignored decoder failure';
    }) });
    is refaddr($error), refaddr($host), 'a swallowed stream decoder failure poisons its transaction with the original exception';
    is $dbh->selectrow_array('SELECT COUNT(*) FROM records WHERE id = 13'), 0, 'a caught stream failure cannot commit earlier writes';

    {
        package Lifecycle::CloseAfterCleanup;
        use Mojo::Base 'Selecto::SQLite::Stream';
        sub close {
            my ($self) = @_;
            $self->SUPER::close;
            Selecto::Error->throw('secondary_close_failure', 'synthetic post-cleanup failure');
        }
    }
    my ($prior, $closing_stream);
    $error = caught(sub { $engine->transaction(sub {
        my ($tx) = @_;
        $tx->write->insert->assignments({id => 14, label => 'must roll back'})->execute;
        $closing_stream = $tx->stream($tx->query->select('id'));
        bless $closing_stream, 'Lifecycle::CloseAfterCleanup';
        $prior = caught(sub { $tx->all($tx->query->select('missing_field')) });
        return 'swallowed primary and left a stream';
    }) });
    is refaddr($error), refaddr($prior), 'a prior swallowed primary stays primary when owned-stream close also fails';
    ok $closing_stream->closed && $dbh->{AutoCommit}, 'secondary close failure still finishes the stream and rolls back';
    is $dbh->selectrow_array('SELECT COUNT(*) FROM records WHERE id = 14'), 0, 'primary-plus-cleanup failure never commits earlier writes';

    my $unsafe_dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '',
        {RaiseError => 1, PrintError => 0, PrintWarn => 0, AutoCommit => 1});
    my $unsafe_adapter = Selecto::SQLite->new(dbh => $unsafe_dbh);
    my $unsafe_stream = $unsafe_adapter->stream_query(statement('sqlite', 'SELECT 1'));
    # Deterministic failure injection is scoped to this actual DBI statement.
    $unsafe_stream->{sth}{Callbacks} = {finish => sub { die 'synthetic DBI finish failure' }};
    $error = caught(sub { $unsafe_stream->close });
    is eval { $error->code }, 'stream_cleanup_failed', 'a real DBI finish failure is typed';
    ok $unsafe_stream->closed && !$unsafe_dbh->{Active}, 'a real DBI finish failure discards its connection';

    {
        package Lifecycle::CommitSQLite;
        use Mojo::Base 'Selecto::SQLite';
        sub _commit_transaction {
            my ($self) = @_;
            ++$self->{commit_calls};
            $self->SUPER::_commit_transaction;
            Selecto::Error->throw('future_commit_signal', 'synthetic loss of commit acknowledgement');
        }
    }
    my $uncertain = Lifecycle::CommitSQLite->new(dbh => $dbh);
    my $uncertain_engine = Selecto::Engine->new(domain => $domain, adapter => $uncertain);
    my $runs = 0;
    { local $dbh->{PrintWarn} = 0;
      $error = caught(sub { $uncertain_engine->transaction(sub {
          ++$runs;
          $_[0]->write->insert->assignments({id => 12, label => 'commit acknowledgement lost'})->execute;
      }) });
    }
    is eval { $error->code }, 'future_commit_signal', 'uncertain commit retains unknown code';
    is eval { $error->details->{commit_state} }, 'unknown', 'commit acknowledgement failure reports uncertainty';
    ok !$error->details->{retryable}, 'uncertain commit is not a retry authorization';
    is $runs, 1, 'uncertain transaction callback is never replayed';
    is $uncertain->{commit_calls}, 1, 'COMMIT is attempted only once';
    is $dbh->selectrow_array('SELECT COUNT(*) FROM records WHERE id = 12'), 1, 'the proof covers a commit that actually took effect';
    $dbh->disconnect;
    done_testing;
};

subtest 'fluent dispatch failures poison transactions before adapter execution' => sub {
    plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };
    my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '',
        {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    $dbh->do('CREATE TABLE records (id INTEGER PRIMARY KEY, label TEXT)');
    my $contract = TestSelecto::writable_domain(name => 'Dispatch lifecycle', table => 'records',
        fields => {id => 'integer', label => 'string'})->contract;
    $contract->{actions} = {relabel => {type => 'bulk_action', scope => 'bulk',
        inputs => {reason => {type => 'string', required => JSON::PP::true}},
        execution => {kind => 'updato', operation => 'update', set => {label => ['input', 'reason']}}}};
    my $domain = Selecto::Domain->parse($contract);
    my $engine = Selecto::Engine->new(domain => $domain, adapter => Selecto::SQLite->new(dbh => $dbh));
    my @failures = (
        ['scalar admission', 'undeclared_write_identifier', sub {
            $_[0]->write->insert->assignments({missing_field => 'refused'})->execute;
        }],
        ['action planning', 'missing_action_input', sub { $_[0]->action('relabel')->target({ids => [1]})->execute }],
        ['scalar dispatch options', 'invalid_write_builder', sub {
            $_[0]->write->insert->assignments({id => 100, label => 'refused'})->execute(unexpected => 1);
        }],
        ['consumed builder', 'invalid_write_builder', sub {
            my $builder = $_[0]->write->insert->assignments({id => 100, label => 'also pending'});
            $builder->execute;
            $builder->execute;
        }],
        ['preview admission', 'undeclared_write_identifier', sub {
            $_[0]->write->insert->assignments({missing_field => 'refused'})->preview;
        }],
    );
    my $id = 1;
    for my $failure (@failures) {
        my ($name, $code, $fail) = @$failure;
        subtest $name => sub {
            my $primary;
            my $error = caught(sub { $engine->transaction(sub {
                my ($tx) = @_;
                $tx->write->insert->assignments({id => $id, label => 'must roll back'})->execute;
                $primary = caught(sub { $fail->($tx) });
                return 'swallowed fluent dispatch failure';
            }) });
            is eval { $primary->code }, $code, 'dispatch preserves its native refusal';
            is refaddr($error), refaddr($primary), 'the transaction raises the same swallowed error';
            is $dbh->selectrow_array('SELECT COUNT(*) FROM records'), 0,
                'all earlier writes roll back before the connection returns';
            ok $dbh->{AutoCommit}, 'rollback ends the transaction before reuse';
            ++$id;
            done_testing;
        };
    }
    my $saved;
    $engine->transaction(sub { $saved = $_[0]->write->insert->assignments({id => 200, label => 'expired'}) });
    my $error = caught(sub { $saved->execute });
    is eval { $error->code }, 'edit_handle_expired', 'a saved builder cannot dispatch after its callback';
    is $dbh->selectrow_array('SELECT COUNT(*) FROM records'), 0, 'an expired builder never writes';
    $dbh->disconnect;
    done_testing;
};

subtest 'public engine derivations retain transaction failure and stream ownership' => sub {
    plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };
    {
        package Lifecycle::DerivationSQLite;
        use Mojo::Base 'Selecto::SQLite';
        sub _commit_transaction {
            my ($self) = @_;
            my $stream = delete $self->{watch_stream};
            $self->{stream_closed_at_commit} = $stream->closed if $stream;
            return $self->SUPER::_commit_transaction;
        }
    }
    my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '',
        {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    $dbh->do('CREATE TABLE records (id INTEGER PRIMARY KEY, tenant_id INTEGER, label TEXT)');
    $dbh->do(q{INSERT INTO records VALUES (1, 7, 'ready')});
    my $contract = TestSelecto::writable_domain(name => 'Derived lifecycle', table => 'records',
        tenant_field => 'tenant_id', fields => {id => 'integer', tenant_id => 'integer', label => 'string'})->contract;
    $contract->{actions} = {finish => {label => 'Finish', type => 'bulk_action', scope => 'bulk',
        preconditions => [['label', 'ready']],
        execution => {kind => 'updato', operation => 'update', set => {label => 'done'}}}};
    my $domain = Selecto::Domain->parse($contract);
    my $adapter = Lifecycle::DerivationSQLite->new(dbh => $dbh);
    my $engine = Selecto::Engine->new(domain => $domain, adapter => $adapter)->with_tenant(7);
    my @derivations = (
        ['with_limits', sub { $_[0]->with_limits($_[0]->limits) }],
        ['with_scope', sub { $_[0]->with_scope(tenant => 7) }],
        ['with_read_context', sub { $_[0]->with_read_context({tenant_id => 7}) }],
        ['require_tenant_filter', sub { $_[0]->require_tenant_filter('tenant_id', 7) }],
        ['without_action_prerequisites', sub { $_[0]->without_action_prerequisites('finish') }],
        ['with_write_context', sub { $_[0]->with_write_context({tenant_id => 7}) }],
        ['with_tenant', sub { $_[0]->with_tenant(7) }],
        ['apply_tenant_scope', sub { $_[0]->with_read_context({tenant_id => 7})->apply_tenant_scope }],
    );
    my $id = 10;
    for my $derivation (@derivations) {
        my ($name, $derive) = @$derivation;
        subtest $name => sub {
            my ($derived, $primary);
            my $error = caught(sub { $engine->transaction(sub {
                my ($tx) = @_;
                $derived = $derive->($tx);
                isnt refaddr($derived), refaddr($tx), 'the public method makes an engine copy';
                $tx->write->insert->assignments({id => $id, label => 'must roll back'})->execute;
                $primary = caught(sub { $derived->all($derived->query->select('missing_field')) });
                return 'ignored derived-engine failure';
            }) });
            is eval { $primary->code }, 'unknown_field', 'the derived read fails before execution';
            is refaddr($error), refaddr($primary), 'a swallowed derived failure poisons the transaction with its original error';
            is $dbh->selectrow_array('SELECT COUNT(*) FROM records WHERE id = ?', undef, $id), 0,
                'earlier pending writes are rolled back';
            ok $dbh->{AutoCommit}, 'rollback completes before the host regains its connection';

            my $stream;
            delete $adapter->{stream_closed_at_commit};
            $engine->transaction(sub {
                my ($tx) = @_;
                $derived = $derive->($tx);
                $stream = $derived->stream($derived->query->select('id')->where(Selecto::Expression->eq('id', 1)));
                is_deeply $stream->next, [1], 'a derived engine reads through the active transaction';
                $adapter->{watch_stream} = $stream;
                return 'leave the derived stream to its transaction';
            });
            ok $adapter->{stream_closed_at_commit}, 'the derived stream is already closed when COMMIT starts';
            ok $stream->closed && $dbh->{ActiveKids} == 0 && $dbh->{AutoCommit},
                'transaction completion releases all derived-stream statement work';
            $error = caught(sub { $derived->all($derived->query->select('id')) });
            is eval { $error->code }, 'edit_handle_expired', 'a saved derived engine cannot execute after its callback';
            my $later = $derived->with_limits($derived->limits);
            $error = caught(sub { $later->compile($later->query->select('id')) });
            is eval { $error->code }, 'edit_handle_expired', 'another copy cannot revive an expired transaction';
            ++$id;
            done_testing;
        };
    }
    $dbh->disconnect;
    done_testing;
};

subtest 'DuckDB inactive statements survive refusal, exhaustion and reuse' => sub {
    plan skip_all => 'DBD::DuckDB is not installed' unless eval { require DBD::DuckDB; 1 };
    my $dbh = DBI->connect('dbi:DuckDB:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    my $adapter = Selecto::DuckDB->new(dbh => $dbh);
    for my $round (1 .. 3) {
        # DBD::DuckDB 0.16 finish() can segfault if execute never created its
        # result. An inactive failed statement has no pending rows to finish.
        my $error = caught(sub { $adapter->execute_query(statement('duckdb', q{SELECT CAST('not an integer' AS INTEGER)})) });
        ok blessed($error) && $error->isa('Selecto::Error'), "round $round: actual driver refusal stays blessed";
        is $adapter->execute_query(statement('duckdb', 'SELECT 7'))->{rows}[0][0], 7,
            "round $round: connection is reusable after inactive execution failure";
        my $stream = $adapter->stream_query(statement('duckdb', 'SELECT 1 UNION ALL SELECT 2'));
        is_deeply $stream->next, [1], "round $round: stream fetches a row";
        $stream->close;
        ok $stream->closed, "round $round: early close ends the SDK stream";
        ok !exists($stream->{sth}), "round $round: close releases the SDK's statement reference";
        is $stream->next, undef, "round $round: closed stream remains exhausted";
        $stream = $adapter->stream_query(statement('duckdb', 'SELECT 1 UNION ALL SELECT 2'));
        is_deeply [map { $stream->next } 1 .. 3], [[1], [2], undef],
            "round $round: normal exhaustion closes the statement scope";
        ok $stream->closed, "round $round: exhausted stream is closed";
        ok !exists($stream->{sth}), "round $round: exhaustion releases the SDK's statement reference";
    }
    $dbh->disconnect;
    done_testing;
};

subtest 'PostgreSQL deadlines clean query, cursor and transaction scopes' => sub {
    plan skip_all => 'SELECTO_PERL_TEST_POSTGRES_URL is not set' unless TestPostgreSQL->configured;
    plan skip_all => 'DBD::Pg is not installed' unless eval { require DBD::Pg; 1 };
    my $dbh = TestPostgreSQL->connect;
    my $marker = 'selecto_lifecycle_' . $$ . '_' . int(rand(1_000_000));
    $dbh->do('SET client_min_messages TO error');
    $dbh->do('CREATE TEMP TABLE ' . $marker . ' (id INTEGER PRIMARY KEY, label TEXT)');
    my $adapter = Selecto::PostgreSQL->new(dbh => $dbh, temporary_relations => 1);
    $dbh->do(q{SET statement_timeout = '30ms'});
    my $error = caught(sub { $adapter->execute_query(statement('postgresql', 'SELECT pg_sleep(10)')) });
    is eval { $error->code }, 'query_error', 'query deadline remains a typed driver refusal';
    is eval { $error->details->{sqlstate} }, '57014', 'query deadline retains native SQLSTATE';
    ok $dbh->{AutoCommit} && $dbh->{ActiveKids} == 0, 'query timeout finishes its statement and owned transaction';
    is $adapter->execute_query(statement('postgresql', 'SELECT 7'))->{rows}[0][0], 7, 'query-timeout connection can be reused';

    my $stream = $adapter->stream_query(statement('postgresql', 'SELECT pg_sleep(10)'), bounded => 1);
    $error = caught(sub { $stream->next });
    is eval { $error->details->{sqlstate} }, '57014', 'mid-stream timeout retains native SQLSTATE';
    ok $stream->closed && $dbh->{AutoCommit}, 'timed-out stream rolls back before returning ownership';
    is $dbh->selectrow_array(q{SELECT COUNT(*) FROM pg_cursors WHERE name LIKE 'selecto_stream_%'}), 0,
        'timed-out stream leaves no server cursor';
    is $adapter->execute_query(statement('postgresql', 'SELECT 8'))->{rows}[0][0], 8, 'stream-timeout connection can be reused';

    my $domain = TestSelecto::writable_domain(name => 'Lifecycle', table => $marker, fields => {id => 'integer', label => 'string'});
    my $engine = Selecto::Engine->new(domain => $domain, adapter => $adapter);
    $error = caught(sub { $engine->transaction(sub {
        my ($tx) = @_;
        $tx->write->insert->assignments({id => 1, label => 'pending'})->execute;
        $adapter->execute_query(statement('postgresql', 'SELECT pg_sleep(10)'));
    }) });
    is eval { $error->details->{sqlstate} }, '57014', 'mid-transaction query deadline remains identifiable';
    ok $dbh->{AutoCommit}, 'transaction deadline completes rollback before connection reuse';
    is $dbh->selectrow_array('SELECT COUNT(*) FROM ' . $marker), 0, 'transaction timeout rolls back earlier writes';
    is $adapter->execute_query(statement('postgresql', 'SELECT 9'))->{rows}[0][0], 9, 'transaction-timeout connection can be reused';
    $dbh->disconnect;
    done_testing;
};

done_testing;
