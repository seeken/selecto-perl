use 5.034;
use strict;
use warnings;
use Test::More;
use POSIX        ();
use Scalar::Util qw(blessed);
use lib 't/lib';
use Selecto::Engine     ();
use Selecto::Expression ();
use Selecto::Write      ();
use TestParentType      ();
use TestPostgreSQL      ();

# When the check of a parent that a field of the row chooses (t/parent_type_choice.t)
# reads the parents: after a wait for the row, and after an update that changes parents
# and children together. Synthetic data only.

my $E     = 'Selecto::Expression';
my $NOTES = TestParentType::table('notes');
sub code_of {
    my ($code) = @_;
    return 'stored' if eval { $code->(); 1 };
    my $e = $@;
    return blessed($e) && $e->isa('Selecto::Error') ? $e->code : "died: $e";
}

sub update {
    my ( $set, $predicate, %o ) = @_;
    return Selecto::Write::Command->new( operation => 'update', relation => $NOTES, assignments => $set,
        predicate => $predicate, expected_count => 1, %o );
}

subtest 'an update that waits for its row' => sub {
    plan skip_all => 'PostgreSQL is not configured' unless TestPostgreSQL->configured;
    my $schema  = 'selecto_parents_' . $$ . '_' . int( rand(1_000_000) );
    my $connect = sub {
        my $dbh = TestPostgreSQL->connect;
        $dbh->do($_) for 'SET client_min_messages = warning', "SET search_path TO $schema";
        return $dbh;
    };
    my $other = $connect->();
    $other->do("CREATE SCHEMA $schema");
    my $test = TestParentType->new( 'postgresql', dbh => $connect->() );

    # The other session holds note 10 and changes a parent; meanwhile $write waits.
    my $race = sub {
        my ( $write, $change ) = @_;
        $test->fill;
        $other->do("UPDATE $NOTES SET parent_id = 1, parent_type = 'customer', weight = 1 WHERE id IN (10, 13)");
        $other->do( 'INSERT INTO ' . TestParentType::table('vendors') . " (id, tenant_id, kind) VALUES (1, 7, 'vendor') ON CONFLICT DO NOTHING" );
        $other->do( 'UPDATE ' . TestParentType::table('vendors') . " SET kind = 'vendor' WHERE id = 1" );
        $other->begin_work;
        $other->do("UPDATE $NOTES SET body = 'held' WHERE id = 10");
        pipe my $answer, my $child or die "pipe: $!";
        my $pid = fork // die "fork: $!";
        if ( !$pid ) {
            $_->{InactiveDestroy} = 1 for $other, $test->dbh;
            my $own  = TestParentType->new( 'postgresql', dbh => $connect->(), keep => 1 );
            syswrite $child, code_of( sub { $write->($own) } );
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
        $other->do($change);
        $other->commit;
        my $code = join '', <$answer>;
        waitpid $pid, 0;
        ok $waits, '(it waited)';
        my ($type) = $other->selectrow_array("SELECT parent_type FROM $NOTES WHERE id = 10");
        is $type, $code eq 'stored' ? 'vendor' : 'customer', '(and the note says so)';
        return $code;
    };
    my $vendors = TestParentType::table('vendors');
    my $many    = sub { $_[0]{writes}{update}{expected_cardinality} = 'many' };
    my $set     = { parent_type => 'vendor' };
    my %write = (
        'one note'       => sub { $_[0]->engine( 'choice', 'notes' )->execute_write( update( $set, $E->eq( id => 10 ) ) ) },
        'any count'      => sub { $_[0]->engine( 'choice', 'notes', change => $many )->execute_write( update( $set, $E->in( id => [ 10, 13 ] ), expected_count => undef ) ) },
        'not by its key' => sub { $_[0]->engine( 'choice', 'notes', change => $many )->execute_write( update( $set, $E->eq( parent_id => 1 ), expected_count => undef ) ) },
        'a batch'        => sub { $_[0]->engine( 'choice', 'notes' )->execute_batch( Selecto::Write::Batch->new( [ update( $set, $E->eq( id => 10 ) ) ] ) ) },
    );
    for my $name ( sort keys %write ) {
        is $race->( $write{$name}, "UPDATE $vendors SET kind = 'x' WHERE id = 1" ), 'cardinality_mismatch', "$name: the parent that would fit is changed";
        is $race->( $write{$name}, "DELETE FROM $vendors WHERE id = 1" ), 'cardinality_mismatch', "$name: it is deleted";
        is $race->( $write{$name}, "UPDATE $vendors SET kind = 'x' WHERE id <> 1" ), 'stored', "$name: other parents are changed";
    }

    # Children by another key than the one that the field chooses a parent for: the
    # graph holds no row that it refers to. PostgreSQL 17 writes two of them together.
    my $by_weight = sub {
        my ($contract) = @_;
        my $edge = $contract->{source}{associations}{notes};
        $edge->{on} = { id => 'weight' };
        delete $edge->{max_items};
        delete $contract->{schemas}{notes}{columns}{weight}{write};
        $contract->{schemas}{notes}{columns}{parent_id}{write} = [qw(insert update)];
    };
    my $strategy = $other->{pg_server_version} >= 170000 ? 'merge' : 'own';
    for my $ids ( [10], [ 10, 13 ] ) {
        my $children = sub {
            my ($own) = @_;
            my $engine = $own->engine( 'choice', 'customers', change => $by_weight );
            my $result = $engine->execute_graph( Selecto::Write::Graph->new( nodes => [
                { id => 'p', command => Selecto::Write::Command->new( operation => 'update', relation => TestParentType::table('customers'),
                    assignments => { name => 'changed' }, predicate => $E->eq( id => 1 ), expected_count => 1, metadata => { returning => ['id'] } ) },
                map { { id => "c$_", bindings => [ { field => 'weight', from => 'p', key => 'id' } ], command => update( $set, $E->eq( id => $_ ) ) } } @$ids ] ) );
            my $got = $result->nodes->{c10}->metadata->{strategy} // 'own';
            die "$got\n" if @$ids > 1 && $got ne $strategy;
        };
        is $race->( $children, "UPDATE $vendors SET kind = 'x' WHERE id = 1" ), 'cardinality_mismatch', "children @$ids: the parent that would fit is changed";
        is $race->( $children, "UPDATE $vendors SET kind = 'x' WHERE id <> 1" ), 'stored', "children @$ids: other parents are changed";
    }

    $test->create(1);
    my $upsert = sub {
        $_[0]->engine( 'choice', 'notes' )->execute_write( Selecto::Write::Command->new( operation => 'upsert', relation => $NOTES,
            assignments => { id => 10, tenant_id => 7, parent_type => 'vendor' }, expected_count => 1,
            metadata => { conflict_target => [qw(tenant_id id)], upsert_update_fields => ['parent_type'] } ) );
    };
    is $race->( $upsert, "UPDATE $vendors SET kind = 'x' WHERE id = 1" ), 'cardinality_mismatch', 'an upsert that finds the note';
    is $race->( $upsert, "UPDATE $vendors SET kind = 'x' WHERE id <> 1" ), 'stored', 'and one whose parent stays';
    $test->dbh->disconnect;
    $other->do("DROP SCHEMA $schema CASCADE");
};

# Notes whose parent is another note or a customer: parent_type is compared with the
# parent's body, or its kind.
for my $kind ( TestParentType->backends ) {
    subtest "$kind: parents and children in one update" => sub {
        my $test   = TestParentType->new($kind);
        my $dbh    = $test->dbh;
        my $engine = $test->engine( 'choice', 'notes', change => sub {
            my ($contract) = @_;
            $contract->{source}{associations}{vendor} = { to => 'note', on => { parent_id => 'id' }, join => 'left',
                cardinality => 'one', where => [ [ 'eq', 'body', [ 'this', 'parent_type' ] ] ] };
            $contract->{schemas}{note} = JSON::PP->new->decode( JSON::PP->new->encode( $contract->{source} ) );
            $contract->{schemas}{note}{associations} = {};
            delete $_->{write} for values %{ $contract->{schemas}{note}{columns} };
            $contract->{writes}{update}{expected_cardinality} = 'many';
        } );

        # Each note hangs on the one before it, and the first one on itself.
        my $run = sub {
            my ( $ids, $set, $updated, %o ) = @_;
            $test->fill;
            $dbh->do("DELETE FROM $NOTES");
            my $parent = $ids->[0];
            for my $id (@$ids) {
                $dbh->do( "INSERT INTO $NOTES (id, tenant_id, parent_id, parent_type, body) VALUES (?, 7, ?, 'a', 'a')", undef, $id, $parent );
                $parent = $id;
            }
            my $before = $test->snapshot;
            my $code   = code_of( sub { $engine->execute_write( update( $set, $E->in( id => $updated ), expected_count => scalar @$updated, %o ) ) } );
            is_deeply $test->snapshot, $before, '(nothing is stored)' if $code ne 'stored';
            is $dbh->selectrow_array("SELECT count(*) FROM $NOTES WHERE parent_type = '$set->{parent_type}'"), scalar @$updated, '(all are stored)' if $code eq 'stored';
            return $code;
        };
        my $both = { parent_type => 'b', body => 'b' };
        for my $ids ( [ 1001, 1002, 1003 ], [ 1003, 1002, 1001 ] ) {
            my ( $first, @rest ) = @$ids;
            for my $o ( [ 'an exact count' ], [ 'any count', expected_count => undef ] ) {
                my ( $name, %o ) = @$o;
                is $run->( $ids, $both, $ids, %o ), 'stored', "$name, @$ids: all notes";
                is $run->( $ids, $both, [$first], %o ), 'stored', "$name, @$ids: the note that is its own parent";
                is $run->( $ids, $both, \@rest, %o ), 'cardinality_mismatch', "$name, @$ids: not without the first parent";
                is $run->( $ids, { parent_type => 'a', body => 'b' }, $ids, %o ), 'cardinality_mismatch', "$name, @$ids: parents that no longer fit";
                is $run->( $ids, { parent_type => 'b' }, \@rest, %o ), 'cardinality_mismatch', "$name, @$ids: a type that no parent has";
            }
        }
        $test->drop;
    };
}

done_testing;
