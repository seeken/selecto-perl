package CommitProxy;

use 5.034;
use strict;
use warnings;
use IO::Select ();
use IO::Socket::INET ();
use POSIX ();

# A TCP proxy on 127.0.0.1 for one database connection, in a child process. It
# cuts the connection at the first message that matches $cut: before that message
# is sent on, or ('answer') when the server's answer to it arrives. plain => 1
# takes the TLS flag out of a MySQL greeting, so that the proxy can read along.
sub new {
    my ($class, %args) = @_;
    my $listen = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 1, Proto => 'tcp')
        or die "proxy cannot listen: $!";
    my $port = $listen->sockport;
    my $pid = fork() // die "proxy cannot fork: $!";
    return bless {port => $port, pid => $pid, owner => $$}, $class if $pid;
    alarm(60);
    eval { _serve($listen, %args) };
    POSIX::_exit(0);
}

sub _serve {
    my ($listen, %args) = @_;
    my $client = $listen->accept or return;
    my $server = IO::Socket::INET->new(PeerAddr => $args{host}, PeerPort => $args{port}, Proto => 'tcp') or return;
    if ($args{plain}) {
        sysread($server, my $greeting, 65536) or return;
        my $flags = index($greeting, "\0", 5) + 1 + 4 + 8 + 1;    # thread id, scramble, filler
        substr($greeting, $flags, 2) = pack 'v', unpack('v', substr $greeting, $flags, 2) & ~0x0800;
        syswrite($client, $greeting) or return;
    }
    my ($select, $cut) = (IO::Select->new($client, $server), 0);
    while (1) {
        for my $from ($select->can_read) {
            sysread($from, my $data, 65536) or return;
            return if $cut && $from == $server;
            if ($from == $client && $data =~ $args{cut}) {
                return if ($args{when} // 'answer') eq 'before';
                $cut = 1;
            }
            my $to = $from == $client ? $server : $client;
            while (length $data) { substr($data, 0, syswrite($to, $data) // return) = '' }
        }
    }
}

sub port { return $_[0]{port} }

sub DESTROY {
    my ($self) = @_;
    return unless $self->{owner} == $$;
    local ($?, $!);
    kill TERM => $self->{pid};
    waitpid($self->{pid}, 0);
}

1;
