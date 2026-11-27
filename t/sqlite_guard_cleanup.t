use 5.034;
use strict;
use warnings;
use Test::More;
use Scalar::Util qw(refaddr);
use DBI ();
use Selecto;

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

{
    package GuardCleanup::Interrupt;
    use overload 'bool' => sub { 0 }, '""' => sub { 'synthetic guard interruption' }, fallback => 1;
    package GuardCleanup::Decoder;
    use Mojo::Base 'Selecto::SQLite';
    sub _decode { die $_[0]{primary} if exists $_[0]{primary}; return $_[1]; }
}

sub caught {
    my ($work) = @_;
    return eval { $work->(); 1 } ? undef : $@;
}
sub connection {
    return DBI->connect('dbi:SQLite:dbname=:memory:', '', '',
        {RaiseError => 1, PrintError => 0, AutoCommit => 1});
}
sub statement {
    return Selecto::Statement->new(sql => 'SELECT 7', params => [], columns => ['id'], adapter_name => 'sqlite');
}

subtest 'read and stream guard restoration preserve native exceptions after disconnect' => sub {
    for my $streaming (0, 1) {
        for my $cleanup (bless({}, 'GuardCleanup::Interrupt'),
            Selecto::Error->new(code => 'future_guard_refusal', message => 'synthetic refusal'),
            'synthetic driver guard failure') {
            for my $primary (undef, bless({}, 'GuardCleanup::Interrupt')) {
                my $dbh = connection();
                my @events;
                $dbh->{Callbacks} = {
                    do => sub {
                        push @events, 'restore' if $_[1] eq 'PRAGMA query_only = OFF';
                        die $cleanup if $_[1] eq 'PRAGMA query_only = OFF';
                        return;
                    },
                    disconnect => sub {
                        push @events, 'disconnect';
                        is $_[0]{ActiveKids}, 0, 'the statement is finished before disconnect';
                        return;
                    },
                };
                my $adapter = GuardCleanup::Decoder->new(dbh => $dbh,
                    defined($primary) ? (primary => $primary) : ());
                my $stream;
                my $error = caught(sub {
                    if ($streaming) {
                        $stream = $adapter->stream_query(statement());
                        defined($primary) ? $stream->next : $stream->close;
                    } else {
                        $adapter->execute_query(statement());
                    }
                });
                if (defined $primary) {
                    is refaddr($error), refaddr($primary), 'a primary decode exception takes precedence';
                } elsif (ref $cleanup) {
                    is refaddr($error), refaddr($cleanup), 'a blessed restoration exception retains exact identity';
                } else {
                    is eval { $error->code }, 'query_error', 'a plain driver restoration failure stays typed';
                    is eval { $error->message }, 'SQLite read-only state could not be restored',
                        'the existing sanitized driver boundary is unchanged';
                }
                ok !$dbh->{Active}, 'uncertain guard state disconnects before returning the error';
                is_deeply \@events, [qw(restore disconnect)], 'restore and quarantine run once in order';
                if ($streaming) {
                    ok $stream->closed, 'the stream remains closed after guard failure';
                    $stream->close;
                    is_deeply \@events, [qw(restore disconnect)], 'another close never repeats cleanup';
                }
            }
        }
    }
};

subtest 'interrupted stream guard acquisition restores state before returning ownership' => sub {
    for my $after_enable (0, 1) {
        my $dbh = connection();
        my $host = bless {}, 'GuardCleanup::Interrupt';
        my @events;
        $dbh->{Callbacks} = {
            do => sub {
                my ($handle, $sql) = @_;
                if ($sql eq 'PRAGMA query_only = ON') {
                    push @events, 'enable';
                    if ($after_enable) {
                        local $handle->{Callbacks} = {};
                        $handle->do($sql);
                    }
                    die $host;
                }
                push @events, 'restore' if $sql eq 'PRAGMA query_only = OFF';
                return;
            },
            prepare => sub { push @events, 'prepare' if $_[1] eq 'SELECT 7'; return; },
        };
        my $adapter = Selecto::SQLite->new(dbh => $dbh);
        my $error = caught(sub { $adapter->stream_query(statement()) });
        is refaddr($error), refaddr($host), 'guard admission preserves a native interruption';
        is $dbh->selectrow_array('PRAGMA query_only'), 0, 'the original guard is restored even if enabling took effect';
        is_deeply \@events, [qw(enable restore)], 'no query is prepared after interrupted admission';
        is $dbh->{ActiveKids}, 0, 'interrupted admission leaves no statement';
        $dbh->{Callbacks} = {};
        is $adapter->execute_query(statement())->{rows}[0][0], 7, 'the connection is reusable after cleanup';
        my $stream = $adapter->stream_query(statement());
        $stream->close;
        is $dbh->selectrow_array('PRAGMA query_only'), 0, 'later streams own and release a fresh guard';
        $dbh->disconnect;
    }
};

done_testing;
