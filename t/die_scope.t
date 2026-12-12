use 5.034;
use strict;
use warnings;
use Test::More;
use Scalar::Util qw(refaddr blessed);
use DBI ();
use Selecto;
use lib 't/lib';
use TestSelecto;
use TestPostgreSQL;
use Selecto::QueryBudget ();
use Selecto::DuckDB ();

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };
{
    package DieScope::Wrapper;
    use overload '""' => sub { $_[0]{message} }, fallback => 1;
    sub new { bless {message => $_[1]}, $_[0] }
    sub message { $_[0]{message} }
    package DieScope::Host;
}
sub caught { my ($work) = @_; return eval { $work->(); 1 } ? undef : $@ }
sub statement {
    Selecto::Statement->new(sql => $_[0], columns => ['id'], adapter_name => 'sqlite');
}
sub connection {
    DBI->connect('dbi:SQLite:dbname=:memory:', '', '',
        {RaiseError => $_[0], ShowErrorStatement => $_[1], PrintError => 0, AutoCommit => 1});
}
sub engine {
    Selecto::Engine->new(adapter => $_[0], domain => TestSelecto::writable_domain(
        name => 'Items', table => 'items', fields => {id => 'integer', name => 'string'}));
}
sub insert {
    Selecto::Write::Command->new(operation => 'insert', relation => 'items',
        assignments => {id => $_[0], name => 'synthetic'});
}
my @wrappers = ('DieScope::Wrapper');
push @wrappers, 'Mojo::Exception' if eval { require Mojo::Exception; 1 };
for my $wrapper (@wrappers) {
    for my $raise (0, 1) {
        for my $show (0, 1) {
            subtest "$wrapper RaiseError=$raise ShowErrorStatement=$show real SQLite" => sub {
                my $dbh = connection($raise, $show);
                $dbh->do('CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT UNIQUE)');
                $dbh->do("INSERT INTO items VALUES (1, 'synthetic')");
                my $adapter = Selecto->adapter(sqlite => (dbh => $dbh));
                my $engine = engine($adapter);
                my @seen;
                my $hook = sub { push @seen, $_[0]; die ref($_[0]) ? $_[0] : $wrapper->new($_[0]) };
                local $SIG{__DIE__} = $hook;
                for my $work (
                    sub { $adapter->execute_write_unsafe(insert(2)) },
                    sub { $engine->execute_write(insert(2)) },
                ) {
                    my $e = caught($work);
                    is eval { $e->code }, 'database_unique_violation', 'execute constraint keeps stable code';
                    ok $dbh->{AutoCommit} && $dbh->sqlite_get_autocommit, 'transaction clean after constraint';
                }
                my $e = caught(sub { $adapter->execute_query(statement('SELECT id FROM absent_items')) });
                is eval { $e->code }, 'query_error', 'prepare missing table keeps stable code';
                is $dbh->selectrow_array('PRAGMA query_only'), 0, 'read guard restored';
                $e = caught(sub { $adapter->stream_query(statement('SELECT id FROM absent_items')) });
                is eval { $e->code }, 'query_error', 'stream preparation keeps stable code';
                is $dbh->selectrow_array('PRAGMA query_only'), 0, 'stream guard restored';
                is scalar(@seen), 0, 'Selecto and DBI failures never reach host die hook';
                is refaddr($SIG{__DIE__}), refaddr($hook), 'entry restores exact host hook';
                for my $host ("synthetic host failure\n", bless({}, 'DieScope::Host')) {
                    $e = caught(sub { $engine->transaction(sub { die $host }) });
                    if (ref $host) { is refaddr($e), refaddr($host), 'host object retains identity' }
                    else { isa_ok $e, $wrapper, 'host string receives host wrapper' }
                    ok $dbh->{AutoCommit} && $dbh->sqlite_get_autocommit, 'host failure rolls back cleanly';
                }
                my $nested_hook;
                $e = caught(sub { $engine->transaction(sub {
                    my ($tx) = @_;
                    $nested_hook = $SIG{__DIE__};
                    my $inner = caught(sub { $tx->all($tx->query->select('id')) });
                    is $inner, undef, 'nested engine read succeeds';
                    my $failure = caught(sub { $adapter->execute_query(statement('SELECT id FROM absent_items')) });
                    is eval { $failure->code }, 'query_error', 'nested adapter failure is normalized';
                    die "nested host failure\n";
                }) });
                is refaddr($nested_hook), refaddr($hook), 'callback sees original hook';
                isa_ok $e, $wrapper, 'nested return restores host string behavior';
                ok $dbh->{AutoCommit} && $dbh->sqlite_get_autocommit, 'nested transaction cleaned';
                $dbh->disconnect;
            };
        }
    }
}

subtest 'db handle do, begin_work, commit and cleanup failures' => sub {
    for my $method (qw(do begin_work commit)) {
        my $dbh = connection(1, 1);
        $dbh->do('CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT UNIQUE)');
        my $adapter = Selecto->adapter(sqlite => (dbh => $dbh));
        my $engine = engine($adapter);
        my $native = DBI::db->can($method);
        my $called = 0;
        no warnings 'redefine';
        no strict 'refs';
        local *{"DBI::db::$method"} = sub {
            my ($handle, @args) = @_;
            if (!$called++ && ($method ne 'do' || $args[0] eq 'PRAGMA query_only = ON')) {
                # A real native db-handle failure, not hand-formatted driver text.
                return DBI::db::do($handle, 'SELECT * FROM absent_items') if $method ne 'do';
                return $native->($handle, 'SELECT * FROM absent_items');
            }
            return $native->($handle, @args);
        };
        my @seen;
        local $SIG{__DIE__} = sub { push @seen, $_[0]; die ref($_[0]) ? $_[0] : DieScope::Wrapper->new($_[0]) };
        my $e = caught(sub {
            $method eq 'do' ? $adapter->execute_query(statement('SELECT 1')) : $engine->transaction(sub { 7 });
        });
        is eval { $e->code }, 'query_error', "$method failure is typed";
        is scalar @seen, 0, "$method driver failure never reaches host hook";
        ok $dbh->{AutoCommit} && $dbh->sqlite_get_autocommit, "$method leaves no transaction";
    }
};

subtest 'host callbacks supplied directly to a stream' => sub {
    my $dbh = connection(1, 0);
    my $sth = $dbh->prepare('SELECT 1'); $sth->execute;
    my $host = bless {}, 'DieScope::Host';
    local $SIG{__DIE__} = sub { die ref($_[0]) ? $_[0] : DieScope::Wrapper->new($_[0]) };
    my $stream = Selecto::Stream->new(sth => $sth, dbh => $dbh, columns => ['id'], types => ['integer'],
        decode => sub { die "decoder failure\n" }, normalize_error => sub { $_[0] });
    my $e = caught(sub { $stream->next });
    isa_ok $e, 'DieScope::Wrapper', 'host decoder receives its hook';
    ok $stream->closed, 'stream closed after host exception';
};

subtest 'MySQL-family admission and DuckDB aborted probe through public reads' => sub {
    {
        package DieScope::DBH;
        our @ISA = ('TestSelecto::DBH');
        sub selectrow_array {
            my ($self, $sql) = @_;
            return ++$self->{txid} if $sql eq 'SELECT txid_current()' && $self->{cleanup};
            if ($sql eq 'SELECT VERSION()') { $self->{errno} = $self->{errstr} = ''; return '11.4.5-MariaDB' }
            if ($self->{session_probe_failure} && TestSelecto::DBH::session_query($sql)) {
                $self->{errno} = 1193;
                $self->{errstr} = 'Unknown system variable';
                die "DBD::MariaDB::db selectrow_array failed: Unknown system variable\n";
            }
            die "DBD::DuckDB::db selectrow_array failed: Current transaction is aborted\n"
                if $sql eq 'SELECT txid_current()';
            return 1 if $sql eq 'SELECT @@SESSION.autocommit LIMIT 1';
            return $self->SUPER::selectrow_array($sql);
        }
        sub do {
            my ($self, $sql) = @_;
            die "DBD::$self->{Driver}{Name}::db do failed: synthetic rollback failure\n"
                if $self->{cleanup} && $sql =~ /\AROLLBACK/;
            if (!$self->{cleanup} && $sql =~ /\ASET TRANSACTION READ/) {
                $self->{errno} = 1568;
                die "DBD::$self->{Driver}{Name}::db do failed: Transaction characteristics can't be changed while a transaction is in progress\n";
            }
            return $self->SUPER::do($sql);
        }
        sub prepare {
            my ($self, $sql) = @_;
            my $sth = $self->SUPER::prepare($sql);
            $sth->{NUM_OF_FIELDS} = 1;
            return $sth;
        }
        sub err { $_[0]{errno} }
        sub disconnect { $_[0]{disconnected}++; $_[0]{Active} = 0; 1 }
    }
    local $SIG{__DIE__} = sub { die ref($_[0]) ? $_[0] : DieScope::Wrapper->new($_[0]) };
    for my $backend (qw(mysql mariadb duckdb)) {
        for my $driver ($backend eq 'mysql' ? ('mysql', 'MariaDB') : $backend eq 'mariadb' ? ('MariaDB') : ('DuckDB')) {
            my $dbh = DieScope::DBH->new({rows => [[$backend eq 'duckdb' ? {kind => 'INTEGER', exact => undef, native => 7} : 7]]});
            $dbh->{AutoCommit} = 1;
            $dbh->{Driver} = {Name => $driver};
            my $adapter = Selecto->adapter($backend => (dbh => $dbh));
            my $result;
            my $e = caught(sub { $result = $adapter->execute_query(Selecto::Statement->new(
                sql => 'SELECT 7', columns => ['id'], adapter_name => $backend)) });
            is $e, undef, "$backend/$driver recognizes host transaction probe";
            is_deeply $result->{rows}, [[7]], 'public read completed';
            ok !$dbh->{disconnected}, 'healthy host session was not disconnected';
            is_deeply $dbh->events, [], 'host transaction was not ended';
        }
    }
};

subtest 'synthetic family and DuckDB cleanup, and cleared MariaDB diagnostics' => sub {
    local $SIG{__DIE__} = sub { die ref($_[0]) ? $_[0] : DieScope::Wrapper->new($_[0]) };
    for my $backend (qw(mysql mariadb duckdb)) {
        my $value = $backend eq 'duckdb' ? {kind => 'INTEGER', exact => undef, native => 7} : 7;
        my $dbh = DieScope::DBH->new({rows => [[$value]]});
        @{$dbh}{qw(AutoCommit Active cleanup)} = (1, 1, 1);
        $dbh->{Driver} = {Name => $backend eq 'duckdb' ? 'DuckDB' : 'MariaDB'};
        my $adapter = Selecto->adapter($backend => (dbh => $dbh));
        my $e = caught(sub { $adapter->execute_query(Selecto::Statement->new(
            sql => 'SELECT 7', columns => ['id'], adapter_name => $backend)) });
        is eval { $e->code }, $backend eq 'duckdb' ? 'query_error' : 'transaction_state_unsafe',
            "$backend cleanup uses its stable boundary";
        ok $dbh->{disconnected} && !$dbh->{Active}, 'failed cleanup closes the uncertain connection';
    }
    my $dbh = DieScope::DBH->new;
    @{$dbh}{qw(AutoCommit Active session_probe_failure)} = (1, 1, 1);
    $dbh->{Driver} = {Name => 'MariaDB'};
    my $adapter = Selecto->adapter(mariadb => (dbh => $dbh));
    my $engine = engine($adapter);
    my $e = caught(sub { $engine->all($engine->query->select('id')) });
    is eval { $e->code }, 'query_error', 'session failure normalizes after version probe clears diagnostics';
    is $dbh->err, '', 'the fixture actually cleared driver diagnostics';
};

subtest 'plain stream finish failure remains cleanup error under host hook' => sub {
    {
        package DieScope::Finish;
        sub finish { die "DBD::SQLite::st finish failed: synthetic driver failure\n" }
        package DieScope::Connection;
        sub disconnect { $_[0]{Active} = 0; 1 }
    }
    my $dbh = bless {Active => 1}, 'DieScope::Connection';
    my $stream = Selecto::Stream->new(sth => bless({}, 'DieScope::Finish'), dbh => $dbh,
        columns => ['id'], types => ['integer'], decode => sub { $_[0] }, normalize_error => sub { $_[0] });
    local $SIG{__DIE__} = sub { die ref($_[0]) ? $_[0] : DieScope::Wrapper->new($_[0]) };
    my $e = caught(sub { $stream->close });
    is eval { $e->code }, 'stream_cleanup_failed', 'finish failure uses cleanup boundary';
    ok $stream->closed && !$dbh->{Active}, 'uncertain connection closed once';
};


subtest 'transaction handler restores host hook and reenters library work' => sub {
    my $dbh = connection(1, 1);
    $dbh->do('CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT UNIQUE)');
    $dbh->do("INSERT INTO items VALUES (1, 'synthetic')");
    my $hook = sub { die ref($_[0]) ? $_[0] : DieScope::Wrapper->new($_[0]) };
    local $SIG{__DIE__} = $hook;
    my $seen;
    my $adapter = Selecto->adapter(sqlite => (dbh => $dbh, transaction_handler => sub {
        my ($work) = @_;
        $seen = $SIG{__DIE__};
        $dbh->begin_work;
        my $e = caught($work);
        $dbh->rollback;
        die $e if defined $e;
    }));
    my $e = caught(sub { $adapter->execute_write_unsafe(insert(2)) });
    is eval { $e->code }, 'database_unique_violation', 'handler work executes with Selecto hook scope';
    is refaddr($seen), refaddr($hook), 'handler sees original host hook';
    ok $dbh->{AutoCommit} && $dbh->sqlite_get_autocommit, 'handler ends its own transaction';
};

subtest 'PostgreSQL guarded read, unjoined transaction, budget and cursor cleanup' => sub {
    plan skip_all => 'task RAM PostgreSQL is not configured' unless TestPostgreSQL->configured;
    my $dbh = TestPostgreSQL->connect;
    $dbh->do('CREATE TEMP TABLE items (id INTEGER PRIMARY KEY, name TEXT UNIQUE)');
    $dbh->do("INSERT INTO items VALUES (1, 'synthetic')");
    my $adapter = Selecto->adapter(postgresql => (dbh => $dbh));
    my $engine = engine($adapter);
    my $hook = sub { die ref($_[0]) ? $_[0] : DieScope::Wrapper->new($_[0]) };
    local $SIG{__DIE__} = $hook;
    for my $raise (0, 1) {
        local $dbh->{RaiseError} = $raise;
        local $dbh->{ShowErrorStatement} = 1;
        my $e = caught(sub { $engine->execute_write(insert(2)) });
        is eval { $e->code }, 'database_unique_violation', "Pg RaiseError=$raise constraint";
        is $adapter->_pg_transaction_status, 0, 'write rolled back cleanly';
        $e = caught(sub { $adapter->execute_query(Selecto::Statement->new(
            sql => 'SELECT id FROM absent_items', columns => ['id'], adapter_name => 'postgresql')) });
        is eval { $e->code }, 'query_error', 'guarded read retains stable missing-table code';
        is $adapter->_pg_transaction_status, 0, 'guarded read rolled back';
    }
    # Native selectrow_array failure before the managed transaction is joined.
    # Inject through the DBI method, preserving its native error and diagnostics.
    # Hide pg_transaction_status locally so the unjoined BEGIN_OR_JOIN path is
    # exercised on both stock DBD::Pg 3.21.2 and DBD::Pg 3.22.0+.
    {
        package DieScope::LegacyPg;
        our @ISA = ('DBI::db');
        sub can {
            return undef if $_[1] eq 'pg_transaction_status';
            return shift->SUPER::can(@_);
        }
    }
    {
        no warnings 'redefine';
        my $orig_class = ref $dbh;
        bless $dbh, 'DieScope::LegacyPg';
        my $join_adapter = Selecto->adapter(postgresql => (dbh => $dbh));
        my $native = DBI::db->can('selectrow_array');
        local *DBI::db::selectrow_array = sub {
            my ($db, $sql, @args) = @_;
            return $native->($db, 'SELECT * FROM absent_items') if $sql =~ /\ABEGIN\b/;
            return $native->($db, $sql, @args);
        };
        my $e = caught(sub { $join_adapter->execute_write_unsafe(insert(2)) });
        bless $dbh, $orig_class;
        is eval { $e->code }, 'query_error', 'unjoined transaction failure is normalized';
        ok $dbh->{Active}, 'idle unjoined failure keeps healthy connection';
        is $adapter->_pg_transaction_status, 0, 'unjoined transaction remains idle';
    }
    {
        no warnings 'redefine';
        # The budget's own transaction opens with its timeout in one round
        # trip; a failure there is rolled back and leaves the handle idle.
        my $native = DBI::db->can('selectrow_array');
        local *DBI::db::selectrow_array = sub {
            my ($db, $sql, @args) = @_;
            return $native->($db, 'BEGIN; SELECT * FROM absent_items') if $sql =~ /\ABEGIN; .*pg_catalog.set_config\('statement_timeout'/s;
            return $native->($db, $sql, @args);
        };
        my $e = caught(sub { $adapter->begin_query_budget(timeout_ms => 1000) });
        is eval { $e->code }, 'query_budget_unavailable', 'budget configuration failure retains budget code';
        is $adapter->_pg_transaction_status, 0, 'failed budget leaves idle state';
    }
    {
        my $budget = $adapter->begin_query_budget(timeout_ms => 40);
        my $e = caught(sub { $adapter->execute_query(Selecto::Statement->new(
            sql => 'SELECT pg_sleep(0.2)', columns => ['sleep'], adapter_name => 'postgresql')) });
        $budget->close;
        is eval { $e->code }, 'query_error', 'real cancellation keeps native query code';
        is eval { $e->details->{sqlstate} }, '57014', 'real cancellation retains SQLSTATE after cleanup';
        is $adapter->_pg_transaction_status, 0, 'cancelled read cleaned its owned transaction';
    }
    my $stream = $engine->stream($engine->query->select('id'), bounded => 1, fetch_size => 1);
    is_deeply $stream->next, [1], 'public bounded cursor fetch succeeds';
    {
        no warnings 'redefine';
        my $native_do = DBI::db->can('do');
        local *DBI::db::rollback = sub { $native_do->($_[0], 'SELECT * FROM absent_items') };
        my $e = caught(sub { $stream->close });
        is eval { $e->code }, 'stream_cleanup_failed', 'cursor cleanup failure retains cleanup code';
        ok $stream->closed, 'failed cursor close marks stream closed';
    }
    # The stream owns the transaction; its failure either rolled back or closed
    # the connection rather than returning an open transaction to the host.
    ok !$dbh->{Active} || $adapter->_pg_transaction_status == 0, 'cursor failure leaves no live transaction';
};



subtest 'DBI-owned host hooks keep their hook, identity and attribute edits' => sub {
    my $hook = sub { die ref($_[0]) ? $_[0] : DieScope::Wrapper->new($_[0]) };
    local $SIG{__DIE__} = $hook;
    for my $attribute (qw(Callbacks HandleError HandleSetErr)) {
        for my $failure ("host DBI hook\n", bless({}, 'DieScope::Host')) {
            my $dbh = connection(1, 1);
            my $adapter = Selecto->adapter(sqlite => (dbh => $dbh));
            my $seen;
            my $callback = sub { $seen = $SIG{__DIE__}; die $failure };
            my $original = $attribute eq 'Callbacks' ? {prepare => $callback} : $callback;
            $dbh->{$attribute} = $original;
            my $e = caught(sub { $adapter->execute_query(statement('SELECT id FROM absent_items')) });
            is refaddr($seen), refaddr($hook), "$attribute sees original die hook";
            if (ref $failure) { is refaddr($e), refaddr($failure), 'host object retains identity' }
            else { isa_ok $e, 'DieScope::Wrapper', 'host string receives its hook' }
            is refaddr($dbh->{$attribute}), refaddr($original), 'original host attribute restored';
            $dbh->{$attribute} = $attribute eq 'Callbacks' ? {} : undef;
        }
    }
    my $dbh = connection(1, 1);
    my $adapter = Selecto->adapter(sqlite => (dbh => $dbh));
    my $original = {prepare => sub { return }};
    my $seen;
    my $replacement = {prepare => sub { $seen = $SIG{__DIE__}; return }};
    my $handler = sub { return 0 };
    $dbh->{Callbacks} = $original;
    my @value = $adapter->with_db_context(undef, sub {
        is refaddr($dbh->{Callbacks}), refaddr($original), 'host sees original table during callback';
        $dbh->{Callbacks} = $replacement;
        $dbh->{HandleError} = $handler;
        $adapter->execute_query(statement('SELECT 1'));
        return (3, 5);
    });
    is_deeply \@value, [3, 5], 'host callback preserves list context';
    is refaddr($seen), refaddr($hook), 'nested driver callback sees the original hook';
    is refaddr($dbh->{Callbacks}), refaddr($replacement), 'replacement callback table persists';
    is refaddr($dbh->{HandleError}), refaddr($handler), 'replacement error handler persists';
    $adapter->with_db_context(undef, sub {
        $dbh->{Callbacks}{prepare} = sub { die "replacement callback\n" };
    });
    my $e = caught(sub { $adapter->execute_query(statement('SELECT 1')) });
    isa_ok $e, 'DieScope::Wrapper', 'in-place callback edits persist with host behavior';
    $dbh->{Callbacks} = {};
    $dbh->{HandleError} = undef;
};

subtest 'direct stream statement callbacks receive the host hook' => sub {
    local $SIG{__DIE__} = sub { die ref($_[0]) ? $_[0] : DieScope::Wrapper->new($_[0]) };
    for my $method (qw(fetchrow_array finish)) {
        my $dbh = connection(1, 1);
        my $sth = $dbh->prepare('SELECT 1'); $sth->execute;
        my $callback = sub { die "host statement callback\n" };
        my $callbacks = {$method => $callback};
        $sth->{Callbacks} = $callbacks;
        my $stream = Selecto::Stream->new(sth => $sth, dbh => $dbh, columns => ['id'], types => ['integer'],
            decode => sub { $_[0] }, normalize_error => sub { $_[0] });
        my $e = caught(sub { $method eq 'finish' ? $stream->close : $stream->next });
        isa_ok $e, 'DieScope::Wrapper', "$method callback retains host string behavior";
        is refaddr($sth->{Callbacks}), refaddr($callbacks), 'statement callback table restored';
        ok $stream->closed, 'stream is closed after callback failure';
        $sth->{Callbacks} = {};
    }
};

subtest 'native deferred-constraint COMMIT failure is normalized and rolled back' => sub {
    for my $raise (0, 1) {
        my $dbh = connection($raise, 1);
        $dbh->do('PRAGMA foreign_keys = ON');
        $dbh->do('CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT UNIQUE)');
        $dbh->do('CREATE TABLE parents (id INTEGER PRIMARY KEY)');
        $dbh->do('CREATE TABLE children (parent_id INTEGER REFERENCES parents(id) DEFERRABLE INITIALLY DEFERRED)');
        my $engine = engine(Selecto->adapter(sqlite => (dbh => $dbh)));
        my @seen;
        local $SIG{__DIE__} = sub { push @seen, $_[0]; die ref($_[0]) ? $_[0] : DieScope::Wrapper->new($_[0]) };
        my $e = caught(sub { $engine->transaction(sub { $dbh->do('INSERT INTO children VALUES (7)') }) });
        is eval { $e->code }, 'database_foreign_key_violation', "RaiseError=$raise native COMMIT constraint is a foreign-key violation";
        is scalar(@seen), 0, 'native COMMIT error never reached the host hook';
        ok $dbh->{AutoCommit} && $dbh->sqlite_get_autocommit, 'failed deferred COMMIT rolled back';
        is $dbh->selectrow_array('SELECT COUNT(*) FROM children'), 0, 'deferred write did not persist';
    }
};

subtest 'host callback hook assignments stay local without an initial hook' => sub {
    my $dbh = connection(1, 0);
    my $adapter = Selecto->adapter(sqlite => (dbh => $dbh));
    local $SIG{__DIE__};
    my $value = $adapter->with_db_context(undef, sub {
        $SIG{__DIE__} = sub { die ref($_[0]) ? $_[0] : DieScope::Wrapper->new($_[0]) };
        return 7;
    });
    is $value, 7, 'normal callback result survives';
    is $SIG{__DIE__}, undef, 'normal callback assignment does not escape';
    $SIG{__DIE__} = undef;
    my $e = caught(sub { $adapter->with_db_context(undef, sub {
        $SIG{__DIE__} = sub { die ref($_[0]) ? $_[0] : DieScope::Wrapper->new($_[0]) };
        die "host callback failure\n";
    }) });
    isa_ok $e, 'DieScope::Wrapper', 'callback-installed hook sees the host exception';
    is $SIG{__DIE__}, undef, 'exceptional callback assignment does not escape';
};

done_testing;
