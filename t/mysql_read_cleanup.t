use 5.034;
use strict;
use warnings;
use Test::More;
use Scalar::Util qw(refaddr);
use DBI ();
use Mojo::URL;
use Selecto;
use lib 't/lib';
use TestSelecto;

{
    package MySQLCleanup::Interrupt;
    use overload 'bool' => sub { 0 }, '""' => sub { $_[0]{message} // 'synthetic host interruption' }, fallback => 1;

    package MySQLCleanup::Attributes;
    sub TIEHASH { return bless $_[1], $_[0]; }
    sub FETCH { return $_[0]{$_[1]}; }
    sub STORE {
        my ($self, $key, $value) = @_;
        die $self->{failure} if $key eq 'AutoCommit' && $value;
        $self->{$key} = $value;
        return;
    }

    package MySQLCleanup::Handle;
    sub do { push @{ tied(%{$_[0]})->{events} }, $_[1]; return 1; }
    sub disconnect { $_[0]{Active} = 0; push @{ tied(%{$_[0]})->{events} }, 'disconnect'; return 1; }
}

sub caught {
    my ($work) = @_;
    return eval { $work->(); 1 } ? undef : $@;
}
sub causes {
    return (bless({}, 'MySQLCleanup::Interrupt'),
        Selecto::Error->new(code => 'future_mysql_cleanup_refusal', message => 'synthetic refusal'));
}
sub statement {
    my ($backend) = @_;
    return Selecto::Statement->new(sql => 'SELECT 7', params => [], columns => ['id'], adapter_name => $backend);
}
sub read_value {
    my ($adapter, $streaming) = @_;
    return $streaming ? $adapter->stream_query(statement($adapter->name)) : $adapter->execute_query(statement($adapter->name));
}

subtest 'native session-restoration failures are reported after quarantine' => sub {
    for my $operation (qw(_commit_transaction rollback_transaction)) {
        for my $cause (causes()) {
            my @events;
            tie my %attributes, 'MySQLCleanup::Attributes', {
                AutoCommit => 0, BegunWork => 1, Active => 1, failure => $cause, events => \@events,
            };
            my $dbh = bless \%attributes, 'MySQLCleanup::Handle';
            my $adapter = Selecto->adapter(mysql => (dbh => $dbh));
            my $error = caught(sub { $adapter->$operation() });
            is refaddr($error), refaddr($cause), "$operation preserves its native restoration exception";
            ok !$dbh->{Active}, "$operation closes the uncertain session before returning";
            is_deeply \@events, [$operation eq '_commit_transaction' ? 'COMMIT AND NO CHAIN NO RELEASE'
                : 'ROLLBACK AND NO CHAIN NO RELEASE', 'disconnect'], 'transaction control is not replayed';
        }
    }
};

for my $spec (['mysql', 'SELECTO_PERL_TEST_MYSQL_URL'], ['mariadb', 'SELECTO_PERL_TEST_MARIADB_URL']) {
    my ($backend, $environment) = @$spec;
    subtest "$backend native read and admission cleanup" => sub {
        plan skip_all => "$environment is not configured" unless defined($ENV{$environment}) && length($ENV{$environment});
        plan skip_all => 'DBD::MariaDB is required' unless eval { require DBD::MariaDB; 1 };
        my $url = Mojo::URL->new($ENV{$environment});
        my $connection = sub {
            my ($user, $password) = split /:/, $url->userinfo // '', 2;
            my $database = $url->path->to_string =~ s{\A/}{}r;
            my $dbh = DBI->connect("dbi:MariaDB:database=$database;host=" . $url->host . ';port=' . $url->port,
                $user, $password, {RaiseError => 1, PrintError => 0, AutoCommit => 1});
            $dbh->do(q{SET SESSION time_zone = '+00:00', sql_mode = 'STRICT_TRANS_TABLES', NAMES utf8mb4});
            return $dbh;
        };

        subtest 'interrupted read claim cannot be mistaken for driver transaction status' => sub {
            for my $streaming (0, 1) {
                for my $after_claim (0, 1) {
                    for my $cause (bless({message => q{Transaction characteristics can't be changed: host interruption}}, 'MySQLCleanup::Interrupt'),
                        Selecto::Error->new(code => 'future_mysql_claim_refusal', message => q{Transaction characteristics can't be changed: refusal})) {
                        my $dbh = $connection->();
                        my @events;
                        $dbh->{Callbacks} = {
                            do => sub {
                                my ($handle, $sql) = @_;
                                if ($sql eq 'SET TRANSACTION READ ONLY') {
                                    push @events, 'claim';
                                    if ($after_claim) { local $handle->{Callbacks} = {}; $handle->do($sql); }
                                    die $cause;
                                }
                                push @events, $sql;
                                return;
                            },
                            prepare => sub { push @events, 'query' if $_[1] eq 'SELECT 7'; return; },
                            disconnect => sub { push @events, 'disconnect'; return; },
                        };
                        my $error = caught(sub { read_value(Selecto->adapter($backend => (dbh => $dbh)), $streaming) });
                        is refaddr($error), refaddr($cause), 'driver-like native claim failure retains exact identity';
                        ok !$dbh->{Active}, 'possibly armed READ ONLY state is quarantined';
                        is_deeply \@events, [qw(claim disconnect)], 'uncertain claim never runs work or rolls back a possible host transaction';
                        $dbh->{Callbacks} = {};
                        $dbh->disconnect if $dbh->{Active};
                    }
                }
            }
        };

        subtest 'stale driver errno cannot replace a native BEGIN interruption' => sub {
            for my $after_begin (0, 1) {
                for my $cause (causes()) {
                    my $dbh = $connection->();
                    my $worked = 0;
                    $dbh->{Callbacks} = {begin_work => sub {
                        my ($handle) = @_;
                        if ($after_begin) { local $handle->{Callbacks} = {}; $handle->begin_work; }
                        { local $handle->{RaiseError} = 0; $handle->set_err(1062, 'synthetic stale driver diagnostic', '23000'); }
                        die $cause;
                    }};
                    my $adapter = Selecto->adapter($backend => (dbh => $dbh));
                    my $engine = Selecto::Engine->new(adapter => $adapter,
                        domain => TestSelecto::writable_domain(name => 'Cleanup', table => 'selecto_mysql_cleanup', fields => {id => 'integer'}));
                    my $error = caught(sub { $engine->transaction(sub { ++$worked }) });
                    is refaddr($error), refaddr($cause), 'BEGIN preserves its native primary failure despite stale DBI status';
                    is $worked, 0, 'interrupted BEGIN never calls transaction work';
                    ok $dbh->{Active} && $dbh->{AutoCommit}, 'successful recovery returns an idle connection';
                    $dbh->{Callbacks} = {};
                    is $adapter->execute_query(statement($backend))->{rows}[0][0], 7, 'recovered session can perform a later read';
                    $dbh->disconnect;
                }
            }
        };

        subtest 'owned read cleanup preserves the primary failure and closes unpublished streams' => sub {
            for my $streaming (0, 1) {
                for my $control ('ROLLBACK AND NO CHAIN NO RELEASE', 'SET autocommit = 1') {
                    for my $cleanup (causes(), 'synthetic foreign driver failure') {
                        for my $primary (undef, bless({}, 'MySQLCleanup::Interrupt')) {
                            my $dbh = $connection->();
                            my @events;
                            $dbh->{Callbacks} = {
                                do => sub { if ($_[1] eq $control) { push @events, 'cleanup'; die $cleanup; } return; },
                                prepare => sub { die $primary if defined($primary) && $_[1] eq 'SELECT 7'; return; },
                                disconnect => sub {
                                    push @events, 'disconnect';
                                    is $_[0]{ActiveKids}, 0, 'unpublished statements finish before quarantine';
                                    return;
                                },
                            };
                            my $error = caught(sub { read_value(Selecto->adapter($backend => (dbh => $dbh)), $streaming) });
                            if (defined $primary) {
                                is refaddr($error), refaddr($primary), 'primary read exception takes precedence over cleanup failure';
                            } elsif (ref $cleanup) {
                                is refaddr($error), refaddr($cleanup), 'native cleanup-only failure retains exact identity';
                            } else {
                                is eval { $error->code }, 'transaction_state_unsafe', 'foreign cleanup failure keeps its sanitized refusal';
                                unlike "$error", qr/synthetic foreign/, 'foreign driver diagnostic stays private';
                            }
                            ok !$dbh->{Active}, 'failed read cleanup cannot return a reusable connection';
                            is_deeply \@events, [qw(cleanup disconnect)], 'failed cleanup and disconnect each run once';
                            $dbh->{Callbacks} = {};
                            $dbh->disconnect if $dbh->{Active};
                        }
                    }
                }
            }
        };

        subtest 'a stream finish failure does not repeat quarantine or replace the earlier control failure' => sub {
            for my $cleanup (causes()) {
                for my $finish (causes()) {
                    my $dbh = $connection->();
                    my @events;
                    $dbh->{Callbacks} = {
                        do => sub { if ($_[1] eq 'ROLLBACK AND NO CHAIN NO RELEASE') { push @events, 'control'; die $cleanup; } return; },
                        ChildCallbacks => {finish => sub {
                            if (($_[0]{Statement} // '') eq 'SELECT 7') { push @events, 'finish'; die $finish; }
                            return;
                        }},
                        disconnect => sub { push @events, 'disconnect'; return; },
                    };
                    my $error = caught(sub { read_value(Selecto->adapter($backend => (dbh => $dbh)), 1) });
                    is refaddr($error), refaddr($cleanup), 'the earlier native transaction-control failure retains exact identity';
                    ok !$dbh->{Active}, 'failed stream finish quarantines before returning';
                    is_deeply \@events, [qw(control finish disconnect)], 'teardown disconnects exactly once even when finish fails';
                    $dbh->{Callbacks} = {};
                }
            }
        };

        subtest 'ordinary read failures leave host-owned transactions with their host' => sub {
            for my $streaming (0, 1) {
                for my $raw (0, 1) {
                    my $dbh = $connection->();
                    $raw ? $dbh->do('START TRANSACTION') : $dbh->begin_work;
                    my $cause = bless {}, 'MySQLCleanup::Interrupt';
                    my @events;
                    $dbh->{Callbacks} = {
                        prepare => sub { die $cause if $_[1] eq 'SELECT 7'; return; },
                        do => sub { push @events, $_[1] unless $_[1] eq 'SET TRANSACTION READ ONLY'; return; },
                        disconnect => sub { push @events, 'disconnect'; return; },
                    };
                    my $error = caught(sub { read_value(Selecto->adapter($backend => (dbh => $dbh)), $streaming) });
                    is refaddr($error), refaddr($cause), 'host transaction keeps its read exception';
                    ok $dbh->{Active}, 'read failure does not close a host transaction';
                    is_deeply \@events, [], 'read failure does not end host ownership';
                    $dbh->{Callbacks} = {};
                    $raw ? $dbh->do('ROLLBACK') : $dbh->rollback;
                    $dbh->disconnect;
                }
            }
        };
    };
}

done_testing;
