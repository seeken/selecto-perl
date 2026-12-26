use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Mojo::URL ();
use lib 't/lib';
use TestWait ();
use CommitOutcomeCases ();
use CommitProxy ();
use Selecto ();
use Selecto::API::EngineHandler ();
use Selecto::Expression ();

# Needs servers: PostgreSQL at SELECTO_PERL_TEST_POSTGRES_URL, MySQL at
# SELECTO_PERL_TEST_MYSQL_URL and MariaDB at SELECTO_PERL_TEST_MARIADB_URL, each
# skipped without its URL. A proxy loses the answer of the real server to COMMIT.

*caught = \&CommitOutcomeCases::caught;
my $UNKNOWN = 'transaction_outcome_unknown';
my %URL = (postgresql => 'SELECTO_PERL_TEST_POSTGRES_URL', mysql => 'SELECTO_PERL_TEST_MYSQL_URL',
    mariadb => 'SELECTO_PERL_TEST_MARIADB_URL');
my %DRIVER = (postgresql => 'Pg', mysql => 'MariaDB', mariadb => 'MariaDB');
my %CREATED;

for my $backend (qw(postgresql mysql mariadb)) {
    subtest $backend => sub {
        plan skip_all => "$URL{$backend} is not set" unless length($ENV{$URL{$backend}} // '');
        plan skip_all => "DBD::$DRIVER{$backend} is not installed" unless eval "require DBD::$DRIVER{$backend}; 1";
        my $url = Mojo::URL->new($ENV{$URL{$backend}});
        my $postgresql = $backend eq 'postgresql';
        my $connect = sub {
            my ($port, %more) = @_;
            my $dsn = ($postgresql ? 'dbi:Pg:sslmode=disable;dbname=' : 'dbi:MariaDB:database=') . ($url->path->to_string =~ s{\A/}{}r)
                . ';host=' . (defined $port ? '127.0.0.1' : $url->host) . ';port=' . ($port // $url->port);
            # MariaDB Connector/C 3.4 insists on TLS otherwise, which the proxy cannot read.
            local $ENV{MARIADB_TLS_DISABLE_PEER_VERIFICATION} = 1 if defined $port;
            my $dbh = DBI->connect($dsn, $url->username, $url->password // '',
                {RaiseError => 1, PrintError => 0, PrintWarn => 0, AutoCommit => 1, %more});
            $dbh->do(q{SET SESSION time_zone = '+00:00', sql_mode = 'STRICT_TRANS_TABLES', NAMES utf8mb4}) unless $postgresql;
            return $dbh;
        };
        my $lose = sub { return CommitProxy->new(host => $url->host, port => $url->port, plain => !$postgresql, cut => @_) };
        my $admin = $connect->();
        # The names are fixed, so a second run of this file waits for the first.
        $postgresql ? $admin->do('SELECT pg_advisory_lock(7110)') : $admin->do(q{DO GET_LOCK('selecto_commit_outcome', 120)});
        my $engine_kind = $postgresql ? '' : ' ENGINE=InnoDB';
        my $deferred = $postgresql ? ' DEFERRABLE INITIALLY DEFERRED' : '';
        $admin->do("DROP TABLE IF EXISTS $_") for qw(co_notes co_items co_kinds);
        $CREATED{$backend} = $admin;
        $admin->do($_) for "CREATE TABLE co_kinds (id int PRIMARY KEY)$engine_kind", 'INSERT INTO co_kinds VALUES (1)',
            "CREATE TABLE co_items (id int PRIMARY KEY, tenant_id int NOT NULL, kind_id int, code int, name varchar(40),
                CONSTRAINT co_kind FOREIGN KEY (kind_id) REFERENCES co_kinds (id)$deferred, CONSTRAINT co_code UNIQUE (code)$deferred)$engine_kind",
            "CREATE TABLE co_notes (id int PRIMARY KEY, tenant_id int NOT NULL, item_id int)$engine_kind",
            q{INSERT INTO co_items VALUES (1, 7, 1, 1, 'first'), (2, 8, 1, 2, 'of tenant 8')};
        my $stored = sub { return scalar $admin->selectrow_array('SELECT count(*) FROM co_items WHERE id >= 90') };
        my $clean = sub { $admin->do('DELETE FROM co_notes'); $admin->do('DELETE FROM co_items WHERE id >= 90') };
        my $adapter = sub { return Selecto->adapter($backend => (dbh => $_[0])) };
        my %ways = CommitOutcomeCases::ways();

        for my $way (sort keys %ways) {
            for my $reconnect ($postgresql || $way ne 'a write' ? 0 : (0, 1)) {
                $clean->();
                my $proxy = $lose->(qr/\bCOMMIT\b/i);
                my $dbh = $connect->($proxy->port);
                $dbh->{mariadb_auto_reconnect} = 1 if $reconnect;
                my $engine = CommitOutcomeCases::engine($adapter->($dbh));
                my $error = caught(sub { $ways{$way}->($engine) });
                my $label = $way . ($reconnect ? ' with auto_reconnect' : '');
                is(eval { $error->code }, $UNKNOWN, "lost COMMIT, $label: $UNKNOWN") or diag explain $error;
                next unless eval { $error->isa('Selecto::Error') };
                is($error->details->{transaction_state}, 'unknown', 'transaction_state natively');
                ok($error->details->{connection_closed}, 'connection_closed natively');
                ok(length($error->cause // ''), 'with the driver error as cause');
                ok(!$error->details->{retryable}, 'not retryable');
                my ($status, $body, $bytes) = CommitOutcomeCases::answer($error);
                is($status, 500, 'HTTP 500');
                is_deeply($body, {code => $UNKNOWN, message => $CommitOutcomeCases::MESSAGE,
                    details => {transaction_state => 'unknown'}}, 'the exact body');
                unlike($bytes, qr/retryable/, 'without retryable');
                is($stored->(), $way eq 'a batch' ? 2 : 1, 'the server did store it, once');
                ok(!$dbh->{Active}, 'the connection is closed');
                is(eval { caught(sub { $ways{'a write'}->($engine) })->code }, 'transaction_state_unsafe', 'and not used again');
            }
        }

        subtest 'a connection lost before COMMIT' => sub {
            $clean->();
            my $proxy = $lose->(qr/INSERT INTO/, when => 'before');
            my $error = caught(sub { $ways{'a write'}->(CommitOutcomeCases::engine($adapter->($connect->($proxy->port)))) });
            is(eval { $error->code }, 'query_error', 'keeps its answer') or diag explain $error;
            my ($status, $body) = CommitOutcomeCases::answer($error);
            is($status, 422, 'and its status');
            is_deeply($body, {code => 'query_error', message => 'Canonical API operation rejected', details => {}}, 'and its body');
            is($stored->(), 0, 'nothing is stored');
        };

        subtest 'a lost read' => sub {
            for my $cut (qr/SELECT.*co_items/s, qr/\bROLLBACK\b/) {
                my $proxy = $lose->($cut);
                my $engine = CommitOutcomeCases::engine($adapter->($connect->($proxy->port)));
                my $error = caught(sub { Selecto::API::EngineHandler->new->query($engine, {select => ['id']}) });
                isnt(eval { $error->code } // '', $UNKNOWN, "cut at $cut: never an unknown write");
                next unless $error;
                my ($status, $body) = CommitOutcomeCases::answer($error);
                is($status, 422, 'HTTP 422');
                is_deeply($body->{details}, {}, 'and no details');
            }
        };

        subtest 'a transaction of the host' => sub {
            $clean->();
            my $proxy = $lose->(qr/\bRELEASE SAVEPOINT\b/);
            my $dbh = $connect->($proxy->port);
            $dbh->begin_work;
            my $error = caught(sub { $ways{'a write'}->(CommitOutcomeCases::engine($adapter->($dbh))) });
            is(eval { $error->code }, 'query_error', 'a lost RELEASE is an ordinary connection error') or diag explain $error;
            is($stored->(), 0, 'nothing is stored');
        };

        postgresql_refusals($admin, $connect, $adapter, $stored, $clean, $lose) if $postgresql;
    };
}

sub postgresql_refusals {
    my ($admin, $connect, $adapter, $stored, $clean, $lose) = @_;
    $admin->do(q{CREATE OR REPLACE FUNCTION co_raise() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN
        IF NEW.name ~ '^[0-9A-Z]{5}$' THEN RAISE EXCEPTION 'refused' USING ERRCODE = NEW.name; END IF; RETURN NULL; END $$});
    $admin->do('CREATE CONSTRAINT TRIGGER co_late AFTER INSERT ON co_items DEFERRABLE INITIALLY DEFERRED
        FOR EACH ROW EXECUTE FUNCTION co_raise()');

    subtest 'a refusal at COMMIT answers as at the statement' => sub {
        my $dbh = $connect->();
        my $engine = CommitOutcomeCases::engine($adapter->($dbh));
        for my $case (['deferred foreign key', {kind_id => 5}, 'database_foreign_key_violation', {constraint => 'foreign_key'}],
            ['deferred unique key', {code => 1}, 'database_unique_violation'],
            ['check', {name => '23514'}, 'database_check_violation', {constraint => 'check'}],
            ['serialization failure', {name => '40001'}, 'query_error', {}], ['deadlock', {name => '40P01'}, 'query_error', {}],
            ['trigger refusal', {name => 'P0001'}, 'query_error', {}]) {
            my ($label, $set, $code, $details) = @$case;
            my $insert = CommitOutcomeCases::insert(%$set);
            my %answers;
            for my $when ('at COMMIT', 'at the statement') {
                $clean->();
                # An immediate constraint raises the same fault at the statement.
                my $work = $when eq 'at COMMIT' ? sub { $engine->execute_write($insert) }
                    : sub { $dbh->begin_work; $dbh->do('SET CONSTRAINTS ALL IMMEDIATE'); $engine->execute_write($insert) };
                my $error = caught($work);
                $dbh->rollback unless $dbh->{AutoCommit};
                is(eval { $error->code }, $code, "$label $when: $code") or diag explain $error;
                $answers{$when} = [CommitOutcomeCases::answer($error)];
                is($answers{$when}[0], 422, 'HTTP 422');
                is_deeply($answers{$when}[1]{details}, $details, 'details') if $details;
                is($stored->(), 0, 'nothing is stored');
                ok($dbh->{Active} && $dbh->pg_ping == 1, 'the connection stays, and is idle');
            }
            is($answers{'at COMMIT'}[2], $answers{'at the statement'}[2], "$label: the same body");
            my $error = caught(sub { $engine->transaction(sub { $_[0]->execute_write($insert) }) });
            is($error->code, $code, "$label in a transaction");
            is($error->details->{commit_state}, 'rolled_back', 'commit_state says that nothing was saved');
        }
    };

    subtest 'a COMMIT that the server answers with ROLLBACK' => sub {
        for my $hooked (0, 1) {
            $clean->();
            my $dbh = $connect->();
            my $commits = 0;
            $dbh->{Callbacks} = {commit => sub { $commits++; return }} if $hooked;
            my $engine = CommitOutcomeCases::engine($adapter->($dbh));
            my $error = caught(sub { $engine->transaction(sub {
                $_[0]->execute_write(CommitOutcomeCases::insert());
                eval { $dbh->do('SELECT 1/0') };
            }) });
            is(eval { $error->code }, 'query_error', 'is a failure') or diag explain $error;
            is($error->details->{sqlstate}, '25P02', 'the transaction had failed');
            is($error->details->{commit_state}, 'rolled_back', 'commit_state says that nothing was saved');
            is($stored->(), 0, 'nothing is stored');
            ok($dbh->{AutoCommit} && $dbh->pg_ping == 1, 'the connection is idle');
            is(caught(sub { $engine->transaction(sub { $_[0]->execute_write(CommitOutcomeCases::insert()) }) }), undef, 'and usable');
            is($stored->(), 1, 'the next write is stored');
            is($commits, $hooked, 'a commit callback of the host still runs');
        }

        # The single write that sends BEGIN and COMMIT as text.
        $clean->();
        my $dbh = $connect->();
        my $own = $adapter->($dbh);
        $own->{_selecto_pg_own_transaction} = 1;
        $dbh->do('BEGIN');
        eval { $dbh->do('SELECT 1/0') };
        my $error = caught(sub { $own->_commit_transaction });
        is(eval { $error->details->{sqlstate} }, '25P02', 'and for a COMMIT sent as text');
    };

    subtest 'a server that ends the session at COMMIT' => sub {
        $clean->();
        my $dbh = $connect->();
        my $engine = CommitOutcomeCases::engine($adapter->($dbh));
        my $error = caught(sub { $engine->transaction(sub {
            $_[0]->execute_write(CommitOutcomeCases::insert());
            $admin->do("SELECT pg_terminate_backend($dbh->{pg_pid})");
            ok(TestWait::gone($admin, $dbh->{pg_pid}), 'the terminated session has gone');
        }) });
        is(eval { $error->code }, $UNKNOWN, 'leaves the outcome open');
        is($error->details->{commit_state}, 'unknown', 'commit_state too');
    };

    subtest 'a write under a query budget is saved when the budget closes' => sub {
        my $update = Selecto::Write::Command->new(operation => 'update', relation => 'co_items', expected_count => 1,
            assignments => {name => 'new'}, predicate => Selecto::Expression->eq('id', 1));
        my $name = sub { return scalar $admin->selectrow_array('SELECT name FROM co_items WHERE id = 1') };
        my $budgeted = sub {
            my ($port, $then) = @_;
            $admin->do(q{UPDATE co_items SET name = 'first' WHERE id = 1});
            my $dbh = $connect->($port);
            my $adapter = $adapter->($dbh);
            my $guard = $adapter->begin_query_budget(timeout_ms => 5000);
            my $error = caught(sub { CommitOutcomeCases::engine($adapter)->execute_write($update) });
            is($error, undef, 'the write succeeds');
            $then->($dbh) if $then;
            return caught(sub { $guard->close });
        };
        is($budgeted->(), undef, 'the budget commits it');
        is($name->(), 'new', 'it is stored');
        my $proxy = $lose->(qr/\bCOMMIT\b/);
        is(eval { $budgeted->($proxy->port)->code }, $UNKNOWN, 'a lost COMMIT is unknown');
        is(eval { $budgeted->(undef, sub { eval { $_[0]->do('SELECT 1/0') } })->details->{sqlstate} }, '25P02',
            'a COMMIT answered with ROLLBACK is a failure');
        is($name->(), 'first', 'nothing is stored');

        # A budget around a read answers as before.
        $proxy = $lose->(qr/\bCOMMIT\b/);
        my $adapter = $adapter->($connect->($proxy->port));
        my $guard = $adapter->begin_query_budget(timeout_ms => 5000);
        CommitOutcomeCases::engine($adapter)->all(CommitOutcomeCases::engine($adapter)->query->select('id'));
        is(eval { caught(sub { $guard->close })->code }, 'query_budget_restore_failed', 'a read keeps its answer');
    };
}

END {
    local $?;
    for my $dbh (grep { defined } values %CREATED) {
        eval { $dbh->do("DROP TABLE IF EXISTS $_") } for qw(co_notes co_items co_kinds);
        eval { $dbh->do('DROP FUNCTION IF EXISTS co_raise()') } if $dbh->{Driver}{Name} eq 'Pg';
        $dbh->disconnect;
    }
}

done_testing;
