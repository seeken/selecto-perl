use 5.034;
use strict;
use warnings;
use Test::More;
use Scalar::Util qw(refaddr);
use DBI ();
use Selecto;
use Selecto::DuckDB ();

plan skip_all => 'DBD::DuckDB is not installed' unless eval { require DBD::DuckDB; 1 };

{
    package DuckCleanup::Interrupt;
    use overload 'bool' => sub { 0 }, '""' => sub { 'synthetic read interruption' }, fallback => 1;
    package DuckCleanup::AbortedInterrupt;
    use overload 'bool' => sub { 0 }, '""' => sub { 'Current transaction is aborted: synthetic host interruption' }, fallback => 1;
}
sub caught {
    my ($work) = @_;
    return eval { $work->(); 1 } ? undef : $@;
}
sub connection {
    my ($auto_commit) = @_;
    return DBI->connect('dbi:DuckDB:dbname=:memory:', '', '',
        {RaiseError => 1, PrintError => 0, AutoCommit => $auto_commit // 1});
}
sub statement {
    return Selecto::Statement->new(sql => 'SELECT 7', params => [], columns => ['id'], adapter_name => 'duckdb');
}
sub read_value {
    my ($adapter, $streaming) = @_;
    return $streaming ? $adapter->stream_query(statement()) : $adapter->execute_query(statement());
}

subtest 'failed owned read rollback closes statements and disconnects before returning' => sub {
    for my $streaming (0, 1) {
        for my $cleanup (bless({}, 'DuckCleanup::Interrupt'),
            Selecto::Error->new(code => 'future_duck_cleanup_refusal', message => 'synthetic refusal'),
            'synthetic driver rollback failure') {
            for my $primary (undef, bless({}, 'DuckCleanup::Interrupt')) {
                my $dbh = connection();
                my @events;
                $dbh->{Callbacks} = {
                    do => sub {
                        if ($_[1] eq 'ROLLBACK') { push @events, 'rollback'; die $cleanup; }
                        return;
                    },
                    prepare => sub { die $primary if defined($primary) && $_[1] =~ /\bSELECT 7\b/; return; },
                    disconnect => sub {
                        push @events, 'disconnect';
                        is $_[0]{ActiveKids}, 0, 'unreturned statements finish before quarantine';
                        return;
                    },
                };
                my $adapter = Selecto::DuckDB->new(dbh => $dbh);
                my $error = caught(sub { read_value($adapter, $streaming) });
                if (defined $primary) {
                    is refaddr($error), refaddr($primary), 'primary read failure takes precedence over rollback failure';
                } elsif (ref $cleanup) {
                    is refaddr($error), refaddr($cleanup), 'blessed rollback error retains exact identity';
                } else {
                    is eval { $error->code }, 'query_error', 'driver rollback failure keeps its typed boundary';
                    unlike "$error", qr/synthetic driver/, 'driver diagnostic stays sanitized';
                }
                ok !$dbh->{Active}, 'owned rollback failure cannot return a reusable connection';
                is_deeply \@events, [qw(rollback disconnect)], 'failed rollback is never replayed';
            }
        }
    }
};

subtest 'interrupted read BEGIN ends only the transaction it acquired' => sub {
    for my $streaming (0, 1) {
        for my $after_begin (0, 1) {
            for my $rollback_failure (0, 1) {
                next if $rollback_failure && !$after_begin;
                for my $cause (bless({}, 'DuckCleanup::Interrupt'),
                    Selecto::Error->new(code => 'future_duck_begin_refusal', message => 'synthetic refusal')) {
                    my $dbh = connection();
                    my @events;
                    $dbh->{Callbacks} = {
                        do => sub {
                            my ($handle, $sql) = @_;
                            if ($sql eq 'BEGIN TRANSACTION READ ONLY') {
                                push @events, 'begin';
                                if ($after_begin) { local $handle->{Callbacks} = {}; $handle->do($sql); }
                                die $cause;
                            }
                            if ($sql eq 'ROLLBACK') {
                                push @events, 'rollback';
                                die bless({}, 'DuckCleanup::Interrupt') if $rollback_failure;
                            }
                            return;
                        },
                        prepare => sub { push @events, 'query' if $_[1] =~ /\bSELECT 7\b/; return; },
                        disconnect => sub { push @events, 'disconnect'; return; },
                    };
                    my $adapter = Selecto::DuckDB->new(dbh => $dbh);
                    my $error = caught(sub { read_value($adapter, $streaming) });
                    is refaddr($error), refaddr($cause), 'interrupted BEGIN preserves its primary exception';
                    if ($rollback_failure) {
                        ok !$dbh->{Active}, 'uncertain admission disconnects before return';
                        is_deeply \@events, [qw(begin rollback disconnect)], 'admission cleanup runs once and never queries';
                    } else {
                        ok $dbh->{Active}, 'successful cleanup keeps the connection reusable';
                        is_deeply \@events, [$after_begin ? (qw(begin rollback)) : ('begin')],
                            'only a transaction that began is rolled back';
                        $dbh->{Callbacks} = {};
                        my @ids = map { $dbh->selectrow_array('SELECT txid_current()') } 1, 2;
                        isnt $ids[0], $ids[1], 'no transaction remains after interrupted admission';
                        is $adapter->execute_query(statement())->{rows}[0][0], 7, 'later read succeeds on an idle connection';
                    }
                    $dbh->{Callbacks} = {} if $dbh->{Active};
                    $dbh->disconnect if $dbh->{Active};
                }
            }
        }
    }
};

subtest 'host-owned transactions remain host-owned after read failure' => sub {
    for my $streaming (0, 1) {
      for my $raw (0, 1) {
        my $dbh = connection($raw ? 1 : 0);
        $dbh->do('BEGIN') if $raw;
        my $identity = $dbh->selectrow_array('SELECT txid_current()');
        my $cause = bless {}, 'DuckCleanup::Interrupt';
        my @events;
        $dbh->{Callbacks} = {
            prepare => sub { die $cause if $_[1] =~ /\bSELECT 7\b/; return; },
            do => sub { push @events, $_[1]; return; },
            disconnect => sub { push @events, 'disconnect'; return; },
        };
        my $error = caught(sub { read_value(Selecto::DuckDB->new(dbh => $dbh), $streaming) });
        is refaddr($error), refaddr($cause), 'host transaction keeps its read exception';
        ok $dbh->{Active}, 'read failure does not disconnect a host transaction';
        is_deeply [grep { !/\ASET autoinstall_known_extensions/ } @events], [], 'read failure neither rolls back nor closes host ownership';
        $dbh->{Callbacks} = {};
        is $dbh->selectrow_array('SELECT txid_current()'), $identity, 'the host still owns the original transaction';
        $raw ? $dbh->do('ROLLBACK') : $dbh->rollback;
        $dbh->disconnect;
      }
    }
};

subtest 'native transaction-discovery errors cannot masquerade as driver status' => sub {
    for my $streaming (0, 1) {
        for my $cause (bless({}, 'DuckCleanup::AbortedInterrupt'),
            Selecto::Error->new(code => 'future_duck_status_refusal', message => 'Current transaction is aborted: synthetic refusal')) {
            my $dbh = connection();
            my @events;
            $dbh->{Callbacks} = {
                selectrow_array => sub { die $cause if $_[1] eq 'SELECT txid_current()'; return; },
                do => sub { push @events, $_[1]; return; },
                prepare => sub { push @events, 'query' if $_[1] =~ /\bSELECT 7\b/; return; },
                disconnect => sub { push @events, 'disconnect'; return; },
            };
            my $error = caught(sub { read_value(Selecto::DuckDB->new(dbh => $dbh), $streaming) });
            is refaddr($error), refaddr($cause), 'a driver-like native exception keeps exact identity';
            is_deeply \@events, [], 'failed transaction discovery never runs the read or claims ownership';
            ok $dbh->{Active}, 'unowned connection remains with its host';
            $dbh->{Callbacks} = {};
            $dbh->disconnect;
        }
    }
};

done_testing;
