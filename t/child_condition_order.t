use 5.034;
use strict;
use warnings;
use Test::More;
use POSIX ();
use lib 't/lib';
use TestChildCondition ();
use TestPostgreSQL     ();

# A write of a line through its association (t/child_condition_cases.t) that waits for
# another session: it compares what that session leaves. Synthetic data only.

plan skip_all => 'PostgreSQL is not configured' unless TestPostgreSQL->configured;

my $schema  = 'selecto_children_' . $$ . '_' . int( rand(1_000_000) );
my $connect = sub {
    my $dbh = TestPostgreSQL->connect;
    $dbh->do($_) for 'SET client_min_messages = warning', "SET search_path TO $schema";
    return $dbh;
};
my $other = $connect->();
$other->do("CREATE SCHEMA $schema");
my $test = TestChildCondition->new( 'postgresql', dbh => $connect->() );
my ( $orders, $lines ) = map { TestChildCondition::table($_) } qw(orders lines);

sub case_of {
    my ( $domain, $relationship, $child, $set ) = @_;
    return { domain => $domain, write => { relationship => $relationship, children => [$child],
        parent => { op => 'update', table => 'orders', id => 1, set => $set // { name => 'changed' } } } };
}

sub race {
    my ( $case, $change, $end ) = @_;
    $test->create($case);
    $other->begin_work;
    $other->do($change);
    pipe my $answer, my $child or die "pipe: $!";
    my $pid = fork // die "fork: $!";
    if ( !$pid ) {
        $_->{InactiveDestroy} = 1 for $other, $test->dbh;
        my $own = TestChildCondition->new( 'postgresql', dbh => $connect->() );
        syswrite $child, $own->attempt( $case, 'graph', keep => 1, unbounded => 1 );
        $own->dbh->disconnect;
        POSIX::_exit(0);
    }
    close $child;
    my $waits;
    for ( 1 .. 500 ) {
        ($waits) = $other->selectrow_array('SELECT count(*) FROM pg_locks WHERE NOT granted AND pg_backend_pid() = ANY (pg_blocking_pids(pid))');
        last if $waits;
        select undef, undef, undef, 0.01;
    }
    $other->$end;
    my $code = join '', <$answer>;
    waitpid $pid, 0;
    ok $waits, '(it waited)';
    return $code;
}

my $close  = "UPDATE $lines SET status = 'closed' WHERE id = 10";
my $rename = "UPDATE $orders SET kind = 'b' WHERE id = 1";
my $update = { op => 'update', id => 10, set => { body => 'x' } };
my $upsert = { op => 'upsert', id => 10, set => { body => 'x', status => 'open' }, conflict => [qw(tenant_id id)], update_fields => [qw(body status)] };
for my $row (
    [ 'an update of a line that closes', case_of( 'open_lines', 'open_lines', $update ), $close ],
    [ 'a delete of a line that closes', case_of( 'open_lines', 'open_lines', { op => 'delete', id => 10 } ), $close ],
    [ 'an upsert that would open it again', case_of( 'open_lines', 'open_lines', $upsert ), $close ],
    [ 'a new line of an order that changes its kind', case_of( 'same_kind', 'kind_lines', { op => 'insert', set => { id => 100, kind => 'a' } } ), $rename ],
    [ 'an update of a line of that order', case_of( 'same_kind', 'kind_lines', $update ), $rename ],
) {
    my ( $name, $case, $change ) = @$row;
    is race( $case, $change, 'commit' ), 'cardinality_mismatch', $name;
    is race( $case, $change, 'rollback' ), 'stored', "$name, and is rolled back";
}
$other->do("DROP SCHEMA $schema CASCADE");
done_testing;
