use 5.034;
use strict;
use warnings;
use Test::More;
use DBI          ();
use JSON::PP     ();
use Scalar::Util qw(blessed);
use lib 't/lib';
use Selecto;
use Selecto::Domain            ();
use Selecto::Engine            ();
use Selecto::Expression        ();
use Selecto::PostgreSQL::Merge ();
use Selecto::Write             ();
use TestPostgreSQL             ();

# On PostgreSQL 17 and later a run of child rows of one relation goes out as
# one MERGE. Its results and the stored rows must be those of the ordered
# statements an older server gets; a run that MERGE would answer differently
# is sent as ordered statements. Synthetic data only.

plan skip_all => 'a disposable PostgreSQL is not configured' unless TestPostgreSQL->configured;

my $T = JSON::PP::true;
my $E = 'Selecto::Expression';

sub relation {
    my ( $table, %columns ) = @_;
    return { source_table => $table, primary_key => 'id', tenant_field => 'tenant_id',
        fields => [ sort keys %columns ], columns => { map { ( $_ => { type => $columns{$_} } ) } keys %columns },
        associations => {} };
}

my $SCOPE = { tenant => { required => $T, field => 'tenant_id', satisfied_by => ['trusted_context'] } };

# %o: unique (a declared unique key), parent (a declared reference to a card).
sub cards {
    my (%o) = @_;
    my $source = relation( 'merge_cards', id => 'integer', board_id => 'integer', tenant_id => 'integer',
        status => 'string', ref => 'string', code => 'string', label => 'string', qty => 'integer', vendor_id => 'integer',
        parent_id => 'integer', due_at => 'naive_datetime', weight => 'float' );
    $source->{associations} = { vendor => { queryable => 'vendors', owner_key => 'vendor_id', related_key => 'id',
        cardinality => 'one', where => { active => $T } } };
    $source->{associations}{parent} = { queryable => 'cards', owner_key => 'parent_id', related_key => 'id', cardinality => 'one' }
      if $o{parent};
    return {
        schema_version => 1, domain_version => '1.0.0', name => 'Cards', source => $source, joins => {},
        schemas => { vendors => relation( 'merge_vendors', id => 'integer', tenant_id => 'integer', active => 'boolean' ),
            cards => relation( 'merge_cards', id => 'integer', tenant_id => 'integer' ) },
        writes => {
            ( $o{unique} ? ( unique_keys => { card_code => [qw(board_id code)] } ) : () ),
            operations => { map { ( $_ => { enabled => $T } ) } qw(insert update delete) }, scope => $SCOPE,
            fields => {
                map( { ( $_ => { insertable => $T, immutable => $T } ) } qw(board_id tenant_id) ),
                map { ( $_ => { insertable => $T, updatable => $T } ) } qw(id status ref code label qty vendor_id parent_id due_at weight),
            },
        },
    };
}

sub boards {
    return Selecto::Domain->parse( {
    schema_version => 1, domain_version => '1.0.0', name => 'Boards', schemas => {}, joins => {},
    source => relation( 'merge_boards', id => 'integer', tenant_id => 'integer', title => 'string' ),
    writes => {
        operations => { update => { enabled => $T } }, scope => $SCOPE,
        fields => { title => { updatable => $T } },
        relationships => { cards => { writable => $T, ownership => 'owned', cardinality => 'many', table => 'merge_cards',
            allowed_ops => [qw(insert update delete)], child_key => 'board_id', parent_key => 'id',
            identity_fields => ['id'], domain => cards(@_) } },
    },
} );
}
our $boards = boards();

sub insert { return [ insert => {@_} ] }
sub update { my ( $where, %set ) = @_; return [ update => \%set, $where ] }
sub remove { return [ delete => {}, $_[0] ] }

sub graph {
    my (@rows) = @_;
    my $n = 0;
    return Selecto::Write::Graph->new( nodes => [
        { id => 'board', command => Selecto::Write::Command->new( operation => 'update', relation => 'merge_boards',
            assignments => { title => 'touched' }, predicate => $E->eq( id => 1 ), expected_count => 1,
            metadata => { returning => ['id'] } ) },
        map {
            my ( $operation, $assignments, $where ) = @$_;
            { id => 'row' . ++$n, bindings => [ { field => 'board_id', from => 'board', key => 'id' } ],
              command => Selecto::Write::Command->new( operation => $operation, relation => 'merge_cards',
                assignments => $assignments, expected_count => 1,
                ( $where ? ( predicate => ref($where) ? $where : $E->eq( id => $where ) ) : () ),
                ( $operation eq 'delete' ? () : ( metadata => { returning => [qw(id status ref code label qty vendor_id due_at weight)] } ) ) ) };
        } @rows
    ] );
}

my $dbh    = TestPostgreSQL->connect;
my $schema = "selecto_merge_parity_$$";
my $owner  = $$;
my $drop   = sub {
    return unless $dbh && $$ == $owner;
    delete $dbh->{Callbacks};
    $dbh->rollback unless $dbh->{AutoCommit};
    $dbh->do('SET client_min_messages = warning');
    $dbh->do("DROP SCHEMA IF EXISTS $schema CASCADE");
};
END { $drop->() if $drop }

$drop->();
$dbh->do($_) for "CREATE SCHEMA $schema", "SET search_path TO $schema",
  q{SET TIME ZONE 'America/Denver'}, q{CREATE TYPE card_status AS ENUM ('open', 'closed', 'done')},
  'CREATE TABLE merge_vendors (id integer PRIMARY KEY, tenant_id integer NOT NULL, active boolean NOT NULL)',
  'CREATE TABLE merge_boards (id integer PRIMARY KEY, tenant_id integer NOT NULL, title text NOT NULL)',
  q{CREATE TABLE merge_cards (id serial PRIMARY KEY, board_id integer NOT NULL REFERENCES merge_boards(id),
    tenant_id integer NOT NULL, status card_status NOT NULL DEFAULT 'open', ref uuid, code varchar(8), label text,
    qty integer, vendor_id integer REFERENCES merge_vendors(id), due_at timestamptz, weight numeric,
    parent_id integer REFERENCES merge_cards(id), UNIQUE (board_id, code))};
my ($major) = $dbh->selectrow_array(q{SELECT current_setting('server_version_num')::int / 10000});
plan skip_all => "PostgreSQL $major has no MERGE with RETURNING" if $major < 17;

my @UUID = map { "00000000-0000-4000-8000-00000000000$_" } 0 .. 9;
our $reset = sub {
    $dbh->do('TRUNCATE merge_cards, merge_boards, merge_vendors RESTART IDENTITY');
    $dbh->do($_) for 'INSERT INTO merge_vendors VALUES (1, 7, true), (2, 7, false), (3, 9, true)',
      q{INSERT INTO merge_boards VALUES (1, 7, 'ours'), (2, 9, 'theirs')},
      qq{INSERT INTO merge_cards (board_id, tenant_id, status, ref, code, label, qty) VALUES
        (1, 7, 'open', '$UUID[1]', 'a', 'one', 1), (1, 7, 'open', '$UUID[2]', 'b', 'two', 2),
        (1, 7, 'open', '$UUID[3]', 'c', 'three', 3), (2, 9, 'open', '$UUID[4]', 'd', 'theirs', 4)};
};

# What a graph answers and leaves behind, and the statements that wrote cards.
my $run = sub {
    my ( $version, @rows ) = @_;
    $reset->();
    my $adapter = Selecto->adapter( postgresql => ( dbh => $dbh ) );
    $adapter->{pg_server_major} = $version;
    my $engine = Selecto::Engine->new( domain => $boards, adapter => $adapter, scope => { tenant => 7 } );
    my @sql;
    $dbh->{Callbacks} = { prepare => sub { push @sql, $_[1] if $_[1] =~ /\A(?:INSERT|UPDATE|DELETE|MERGE)\b.*?\bmerge_cards\b/s; return } };
    my $result = eval { $engine->execute_graph( graph(@rows) ) };
    my $error  = $@;
    delete $dbh->{Callbacks};
    my $answer = $result
      ? { map { my $r = $result->nodes->{$_}; ( $_ => [ $r->operation, $r->affected_rows, $r->values ] ) } keys %{ $result->nodes } }
      : blessed($error) && $error->isa('Selecto::Error') ? $error->code : "died: $error";
    return { answer => $answer, rows => $dbh->selectall_arrayref('SELECT * FROM merge_cards ORDER BY id'),
        boards => $dbh->selectall_arrayref('SELECT * FROM merge_boards ORDER BY id') }, scalar( grep { /\AMERGE/ } @sql ), scalar(@sql);
};

# Runs @rows both ways. $merged: whether PostgreSQL 17 sends one MERGE.
sub same {
    my ( $name, $merged, @rows ) = @_;
    my ($ordered) = $run->( 16, @rows );
    my ( $batched, $merges, $statements ) = $run->( $major, @rows );
    is_deeply $batched, $ordered, "$name: the answer and the rows are those of ordered statements";
    is $merges, $merged ? 1 : 0, $merged ? "$name: in one MERGE" : "$name: without MERGE";
    is $statements, 1, "$name: and no other statement" if $merged;
    return $ordered;
}

my $got = same( 'ordinary rows', 1, insert( label => 'new', qty => 9 ), update( 1, qty => 5 ), update( 2, label => 'x' ), remove(3) );
is_deeply [ map { "$_->[0]:$_->[6]:$_->[7]" } @{ $got->{rows} } ], [ '1:one:5', '2:x:2', '4:theirs:4', '5:new:9' ], 'ordinary rows are stored';

subtest 'guarded references' => sub {
    for my $case ( [ 'an update', update( 1, vendor_id => 3 ) ], [ 'an insert', insert( label => 'n', vendor_id => 3 ) ] ) {
        my ( $name, $row ) = @$case;
        my $got = same( "$name naming another tenant's vendor", 0, $row, update( 2, qty => 8 ) );
        is $got->{answer}, 'cardinality_mismatch', 'it is refused';
        is scalar( grep { defined $_->[8] } @{ $got->{rows} } ), 0, 'and not stored';
    }
    my $got = same( 'a vendor of this tenant that the condition leaves out', 0, update( 1, vendor_id => 2 ), update( 2, vendor_id => 1 ) );
    is_deeply [ map { $_->[8] } @{ $got->{rows} } ], [ 2, 1, undef, undef ], 'is accepted';
};

subtest 'a field both matched and assigned' => sub {
    my $where = sub { $E->all( $E->eq( id => $_[0] ), $E->eq( $_[1] => $_[2] ) ) };
    my $got = same( 'every row', 0, map { update( $where->( $_, qty => $_ ), qty => $_ + 10 ) } 1, 2 );
    is_deeply [ map { $_->[7] } @{ $got->{rows} } ], [ 11, 12, 3, 4 ], 'the new values are stored';
    $got = same( 'an enum', 0, map { update( $where->( $_, status => 'open' ), status => 'closed' ) } 1, 2 );
    is_deeply [ map { $_->[3] } @{ $got->{rows} } ], [qw(closed closed open open)], 'the new status is stored';
    $got = same( 'a field one row matches and another assigns', 1, update( $where->( 1, qty => 1 ), label => 'm' ),
        remove( $where->( 2, qty => 2 ) ) );
    $got = same( 'matched by one row, assigned by the next', 0, remove( $where->( 1, qty => 1 ) ), update( $where->( 2, label => 'two' ), qty => 7 ) );
};

subtest 'columns of another type than declared' => sub {
    same( 'an enum assigned', 1, update( 1, status => 'closed' ), update( 2, status => 'done' ) );
    same( 'a uuid assigned', 1, update( 1, ref => $UUID[5] ), update( 2, ref => undef ) );
    same( 'both inserted', 1, map { insert( status => 'done', ref => $UUID[$_], label => "n$_" ) } 5, 6 );
    same( 'an enum and a uuid matched', 1,
        map { remove( $E->all( $E->eq( id => $_ ), $E->eq( ref => $UUID[$_] ), $E->eq( status => 'open' ) ) ) } 1, 2 );
    same( 'an instant with its offset over timestamptz', 1, update( 1, due_at => '2026-01-02T03:04:05Z' ), update( 2, qty => 8 ) );
    same( 'a float over numeric', 1, update( 1, weight => '0.12345678901234567891' ), update( 2, qty => 8 ) );
    same( 'a value the enum lacks', 1, update( 1, status => 'nope' ), update( 2, status => 'done' ) );
    same( 'a value too long for varchar', 1, update( 1, code => 'x' x 9 ), update( 2, code => 'y' ) );
    same( 'rows that set different fields', 1, update( 1, status => 'closed' ), update( 2, label => 'l' ), insert( code => 'z' ) );
};

subtest 'one row twice' => sub {
    my $got = same( 'two updates', 0, update( 1, qty => 5 ), update( 1, label => 'again' ) );
    is_deeply [ @{ $got->{rows}[0] }[ 6, 7 ] ], [ 'again', 5 ], 'both are stored';
    same( 'the last value wins', 0, update( 1, qty => 5 ), update( 1, qty => 6 ) );
    same( 'an update and a delete', 0, update( 1, qty => 5 ), remove(1) );
    same( 'a delete and an update', 0, remove(1), update( 1, qty => 5 ) );
    same( 'two deletes',            0, remove(1), remove(1) );
    same( 'an insert and an update of its key', 0, insert( id => 50, label => 'i' ), update( 50, qty => 6 ) );
    same( 'an insert and a delete of its key', 0, insert( id => 50, label => 'i' ), remove(50) );
    same( 'a delete and an insert of its key', 0, remove(1), insert( id => 1, label => 'i' ) );
    same( 'an insert and an update by another field', 0, insert( label => 'i' ), update( $E->eq( label => 'i' ), qty => 6 ) );
    same( 'an insert with a key of its own', 1, insert( id => 50, label => 'i' ), update( 1, qty => 6 ) );
    same( 'another spelling of the key', 0, update( 1, qty => 5 ), update( '01', qty => 6 ) );
};

subtest 'rows whose order counts' => sub {
    # The plan decides the order in which MERGE changes rows. A hash join takes
    # them as they are stored.
    $dbh->do('SET enable_nestloop = off');
    my @pass = ( update( 2, code => 'free' ), update( 1, code => 'b' ) );
    local $boards = boards( unique => 1 );
    my $got = same( 'a unique value one row gives up and another takes', 0, @pass );
    is_deeply [ map { $_->[5] } @{ $got->{rows} } ], [qw(b free c d)], 'is passed on';
    same( 'a unique value of a deleted row', 0, remove(2), update( 1, code => 'b' ) );
    same( 'a unique value one row gives up and an insert takes', 0, update( 2, code => 'free' ), insert( code => 'b' ) );
    same( 'updates of other fields', 1, update( 2, qty => 7 ), update( 1, label => 'l' ) );
    same( 'inserts and deletes', 1, remove(2), insert( code => 'b' ) );
    $dbh->do('RESET enable_nestloop');

    $boards = boards( parent => 1 );
    my $seed = $reset;
    local $reset = sub { $seed->(); $dbh->do('UPDATE merge_cards SET parent_id = 1 WHERE id = 2') };
    for my $case ( [ 'and that sibling', remove(2) ], [ 'and a change of that sibling', update( 2, parent_id => undef ) ] ) {
        my $got = same( "a delete of a row that a sibling refers to, $case->[0]", 0, remove(1), $case->[1] );
        isnt ref( $got->{answer} ), 'HASH', 'it is refused';
        is scalar( @{ $got->{rows} } ), 4, 'and every row is there';
    }
    same( 'the sibling first', 0, remove(2), remove(1) );
    same( 'updates that touch no reference', 1, update( 1, qty => 5 ), update( 2, qty => 6 ) );
};

subtest 'an insert and its own condition' => sub {
    same( 'met', 1, insert( label => 'a', qty => 1 ), [ insert => { label => 'b', qty => 2 }, $E->eq( qty => 2 ) ] );
    my $got = same( 'not met', 0, insert( label => 'a', qty => 1 ), [ insert => { label => 'b', qty => 2 }, $E->eq( qty => 3 ) ] );
    is $got->{answer}, 'query_rule_violation', 'it is refused';
    same( 'another tenant', 0, insert( label => 'a' ), insert( label => 'b', tenant_id => 9 ) );
};

done_testing;
