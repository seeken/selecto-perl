use 5.034;
use strict;
use warnings;
use Test::More;
use Scalar::Util qw(blessed refaddr);
use DBI ();
use Selecto;
use Selecto::QueryBudget ();
use lib 't/lib';
use TestPostgreSQL ();

{
    package BudgetCleanup::Interrupt;
    use overload 'bool' => sub { 0 }, '""' => sub { 'synthetic deadline interruption' }, fallback => 1;
}

sub caught {
    my ($work) = @_;
    return eval { $work->(); 1 } ? undef : $@;
}

sub causes {
    return (bless({}, 'BudgetCleanup::Interrupt'),
        Selecto::Error->new(code => 'future_budget_refusal', message => 'synthetic refusal'));
}

subtest 'SQLite budget admission restores settings before preserving its native exception' => sub {
    plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };
    for my $cause (causes()) {
        my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0});
        $dbh->sqlite_busy_timeout(1234);
        my @events;
        my $interrupted;
        $dbh->{Callbacks} = {sqlite_busy_timeout => sub {
            my ($handle, @value) = @_;
            return unless @value;
            push @events, 'busy';
            unless ($interrupted++) {
                local $handle->{Callbacks} = {};
                $handle->sqlite_busy_timeout(@value);
                die $cause;
            }
            return;
        }};
        my $adapter = Selecto->adapter(sqlite => (dbh => $dbh));
        my $error = caught(sub { $adapter->begin_query_budget(timeout_ms => 50) });
        is refaddr($error), refaddr($cause), 'admission retains the exact native exception or unknown refusal';
        $dbh->{Callbacks} = {};
        is $dbh->sqlite_busy_timeout, 1234, 'admission restores the changed busy timeout';
        ok $dbh->{Active}, 'successful cleanup retains the host connection';
        is_deeply \@events, [qw(busy busy)], 'cleanup completes before returning the error';
        my $next = $adapter->begin_query_budget(timeout_ms => 1000);
        $next->close;
        pass 'failed admission releases the active budget registration';
        $dbh->disconnect;
    }
};

subtest 'SQLite failed restoration attempts both settings and quarantines its connection' => sub {
    plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };
    for my $cause (causes(), 'synthetic driver restoration failure') {
        my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0});
        $dbh->sqlite_busy_timeout(1234);
        my $guard = Selecto->adapter(sqlite => (dbh => $dbh))->begin_query_budget(timeout_ms => 50);
        my @events;
        $dbh->{Callbacks} = {
            sqlite_progress_handler => sub { push @events, 'progress'; die $cause; },
            sqlite_busy_timeout => sub { push @events, 'busy'; return; },
            disconnect => sub { push @events, 'disconnect'; return; },
        };
        my $error = caught(sub { $guard->close });
        if (defined blessed($cause)) {
            is refaddr($error), refaddr($cause), 'restoration retains the exact blessed error';
        } else {
            is $error->code, 'query_budget_restore_failed', 'driver-string restoration keeps its refusal code';
        }
        is_deeply \@events, [qw(progress busy disconnect)], 'both settings are attempted before quarantine';
        ok !$dbh->{Active}, 'uncertain deadline settings cannot be reused by ordinary reads';
        $guard->close;
        is_deeply \@events, [qw(progress busy disconnect)], 'failed close releases and quarantines exactly once';
    }
};

subtest 'a failed admission retains its primary error after failed restoration' => sub {
    plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };
    for my $cause (causes()) {
        my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0});
        my $cleanup = bless {}, 'BudgetCleanup::Interrupt';
        my $interrupted;
        my @events;
        $dbh->{Callbacks} = {
            sqlite_busy_timeout => sub {
                my ($handle, @value) = @_;
                return unless @value;
                push @events, 'busy';
                die $cause unless $interrupted++;
                return;
            },
            sqlite_progress_handler => sub { push @events, 'progress'; die $cleanup; },
            disconnect => sub { push @events, 'disconnect'; return; },
        };
        my $error = caught(sub { Selecto->adapter(sqlite => (dbh => $dbh))->begin_query_budget(timeout_ms => 50) });
        is refaddr($error), refaddr($cause), 'the failed admission keeps its original exception';
        is_deeply \@events, [qw(busy progress busy disconnect)], 'failed secondary cleanup finishes and disconnects before propagation';
        ok !$dbh->{Active}, 'failed admission cannot release a connection with uncertain settings';
    }
};

subtest 'PostgreSQL admission, refresh and restoration preserve native exceptions' => sub {
    plan skip_all => 'SELECTO_PERL_TEST_POSTGRES_URL is not set' unless TestPostgreSQL->configured;
    plan skip_all => 'DBD::Pg is not installed' unless eval { require DBD::Pg; 1 };
    for my $phase (qw(admission transaction_admission savepoint_admission refresh restoration)) {
        for my $cause (causes()) {
            my $dbh = TestPostgreSQL->connect(PrintWarn => 0);
            $dbh->do(q{SET statement_timeout = '2s'});
            $dbh->begin_work if $phase =~ /\A(?:transaction|savepoint)_admission\z/;
            my $adapter = Selecto->adapter(postgresql => (dbh => $dbh));
            my $guard = $phase =~ /\A(?:refresh|restoration)\z/
                ? $adapter->begin_query_budget(timeout_ms => 1000) : undef;
            my @events;
            my $interrupted;
            my $method = $phase eq 'transaction_admission' ? 'selectrow_array' : 'do';
            $dbh->{Callbacks} = {$method => sub {
                my ($handle, @args) = @_;
                push @events, 'statement';
                unless ($interrupted++) {
                    local $handle->{Callbacks} = {};
                    $handle->$method(@args);
                    die $cause;
                }
                return;
            }, disconnect => sub { push @events, 'disconnect'; return; }};
            my $error = caught(sub {
                if ($phase eq 'refresh') { $guard->check; }
                elsif ($phase eq 'restoration') { $guard->close; }
                else {
                    $adapter->begin_query_budget(timeout_ms => 1000,
                        $phase eq 'savepoint_admission' ? (savepoint => 1) : ());
                }
            });
            is refaddr($error), refaddr($cause), "$phase retains the exact native exception or unknown refusal";
            $dbh->{Callbacks} = {};
            if ($phase eq 'transaction_admission' || $phase eq 'restoration') {
                ok !$dbh->{Active}, "$phase discards a connection whose deadline state is uncertain";
                is scalar(grep { $_ eq 'disconnect' } @events), 1, "$phase quarantines exactly once";
            } else {
                $guard->close if $guard;
                ok $dbh->{Active}, "$phase retains a connection after complete cleanup";
                is $dbh->selectrow_array('SHOW statement_timeout'), '2s', "$phase restores the host timeout";
                my $next = $adapter->begin_query_budget(timeout_ms => 1000);
                $next->close;
                pass "$phase releases the budget registration";
                $dbh->rollback unless $dbh->{AutoCommit};
                $dbh->disconnect;
            }
        }
    }
};

subtest 'known transaction-local PostgreSQL budgets leave an aborted host transaction with its host' => sub {
    plan skip_all => 'SELECTO_PERL_TEST_POSTGRES_URL is not set' unless TestPostgreSQL->configured;
    plan skip_all => 'DBD::Pg is not installed' unless eval { require DBD::Pg; 1 };
    for my $cause (undef, causes()) {
        my $dbh = TestPostgreSQL->connect(PrintWarn => 0);
        $dbh->do(q{SET statement_timeout = '2s'});
        $dbh->begin_work;
        my $adapter = Selecto->adapter(postgresql => (dbh => $dbh));
        my $guard = $adapter->begin_query_budget(timeout_ms => 1000);
        caught(sub { $dbh->do('SELECT 1/0') });
        is $dbh->pg_ping, 4, 'the database error leaves the host transaction aborted';
        $dbh->{Callbacks} = {do => sub { die $cause }} if defined $cause;
        my $error = caught(sub { $guard->close });
        if (defined $cause) {
            is refaddr($error), refaddr($cause), 'failed local restoration preserves the exact native error';
        } else {
            is $error->code, 'query_budget_restore_failed', 'failed local restoration retains its driver-string refusal';
        }
        ok $dbh->{Active} && !$dbh->{AutoCommit}, 'the known aborted transaction remains owned by the host';
        ok $dbh->{private_selecto_query_budget_poisoned}, 'later budgets require deliberate host recovery';
        next unless $dbh->{Active};
        $dbh->{Callbacks} = {};
        $guard->close;
        $dbh->rollback;
        is $dbh->selectrow_array('SHOW statement_timeout'), '2s', 'host rollback removes the local timeout without changing the session ceiling';
        is $dbh->selectrow_array('SELECT 7'), 7, 'ordinary reads can safely reuse the connection after host rollback';
        delete $dbh->{private_selecto_query_budget_poisoned};
        my $next = $adapter->begin_query_budget(timeout_ms => 1000);
        $next->close;
        is $dbh->selectrow_array('SHOW statement_timeout'), '2s', 'explicitly recovered budget ownership restores the same host timeout';
        $dbh->disconnect;
    }
};

{
    package BudgetCleanup::FamilyHandle;
    sub isa { return $_[1] eq 'DBI::db' ? 1 : UNIVERSAL::isa(@_); }
    sub selectrow_array { return 2000; }
    sub do {
        my ($self, $sql) = @_;
        push @{$self->{events}}, 'setting';
        if (defined $self->{failure}) {
            my $failure = delete $self->{failure};
            die $failure;
        }
        return '0E0';
    }
    sub disconnect { push @{$_[0]{events}}, 'disconnect'; $_[0]{Active} = 0; return 1; }
    package BudgetCleanup::FamilyAdapter;
    sub new { my ($class, %args) = @_; return bless \%args, $class; }
    sub name { return $_[0]{name}; }
    sub dbh { return $_[0]{dbh}; }
    sub native_query_budget_supported { return undef; }
    sub configure_query_budget { return 0; }
    sub normalize_error { return $_[1] if defined Scalar::Util::blessed($_[1]); return Selecto::Error->new(code => 'query_error', message => 'synthetic driver failure'); }
    sub _forbid_reconnect { push @{$_[0]{dbh}{events}}, 'forbid_reconnect'; return; }
}

subtest 'MySQL-family deadline restoration does not retry a native interruption' => sub {
    for my $name (qw(mysql mariadb)) {
        for my $phase (qw(admission restoration)) {
            for my $cause (causes()) {
                my $dbh = bless {Active => 1, events => []}, 'BudgetCleanup::FamilyHandle';
                my $adapter = BudgetCleanup::FamilyAdapter->new(name => $name, dbh => $dbh);
                my $guard;
                $guard = Selecto::QueryBudget->begin($adapter, timeout_ms => 1000) if $phase eq 'restoration';
                $dbh->{failure} = $cause;
                my $error = caught(sub {
                    $phase eq 'admission' ? Selecto::QueryBudget->begin($adapter, timeout_ms => 1000) : $guard->close;
                });
                is refaddr($error), refaddr($cause), "$name $phase retains the exact exception";
                if ($phase eq 'restoration') {
                    ok !$dbh->{Active}, "$name failed restore disconnects";
                    is_deeply $dbh->{events}, [qw(setting setting forbid_reconnect disconnect)],
                        "$name native restore is attempted once before reconnect is disabled and the connection discarded";
                } else {
                    ok $dbh->{Active}, "$name admission cleanup restores its connection";
                    is_deeply $dbh->{events}, [qw(setting setting)], "$name restores after interrupted admission";
                }
            }
        }
    }
    for my $name (qw(mysql mariadb)) {
        my $dbh = bless {Active => 1, events => []}, 'BudgetCleanup::FamilyHandle';
        my $adapter = BudgetCleanup::FamilyAdapter->new(name => $name, dbh => $dbh);
        my $guard = Selecto::QueryBudget->begin($adapter, timeout_ms => 1000);
        $dbh->{failure} = 'synthetic driver restore interruption';
        my $error = caught(sub { $guard->close });
        ok !defined $error, "$name an ordinary driver restore interruption retains its bounded retry behavior";
        is_deeply $dbh->{events}, [qw(setting setting setting)], "$name retries a driver-string restoration";
        ok $dbh->{Active}, "$name successful driver recovery retains the host connection";
    }
};

done_testing;
