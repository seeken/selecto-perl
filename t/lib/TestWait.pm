package TestWait;
use 5.034;
use strict;
use warnings;
use IO::Select ();
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC sleep);

sub until_true {
    my ($check) = @_;
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + 5;
    while (clock_gettime(CLOCK_MONOTONIC) < $deadline) {
        return 1 if $check->();
        sleep 0.01;
    }
    return 0;
}

sub announce {
    my ($writer, $dbh) = @_;
    my $id = $dbh->{Driver}{Name} eq 'Pg' ? $dbh->{pg_pid}
        : $dbh->selectrow_array('SELECT CONNECTION_ID()');
    syswrite($writer, "$id\n") or die "session pipe: $!";
    close $writer;
}

# The child announces its session just before its only competing statement.
sub blocked {
    my ($reader, $holder) = @_;
    return 0 unless IO::Select->new($reader)->can_read(5);
    my $id = <$reader>;
    return 0 unless defined $id && $id =~ /\A[0-9]+\n\z/;
    chomp $id;
    return until_true(sub { _waits_for_lock($holder, $id) });
}

sub _waits_for_lock {
    my ($holder, $id) = @_;
    return scalar $holder->selectrow_array(
        q{SELECT 1 FROM pg_locks WHERE NOT granted AND pid = ?
            AND pg_backend_pid() = ANY(pg_blocking_pids(pid))}, undef, $id)
        if $holder->{Driver}{Name} eq 'Pg';
    # information_schema.innodb_trx is a copy that the server renews only if nobody
    # has read it for 0.1 seconds. The status is read from the transactions themselves.
    my $status = ($holder->selectrow_array('SHOW ENGINE INNODB STATUS'))[2];
    return scalar grep { /^LOCK WAIT /m && /thread id \Q$id\E,/ }
        split /^---TRANSACTION /m, $status;
}

sub gone {
    my ($admin, $pid) = @_;
    return until_true(sub {
        !$admin->selectrow_array('SELECT 1 FROM pg_stat_activity WHERE pid = ?', undef, $pid);
    });
}

1;
