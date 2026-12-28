use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use lib 't/lib';
use Selecto;
use Selecto::Domain     ();
use Selecto::Engine     ();
use Selecto::Expression ();
use Selecto::Write      ();
use TestPostgreSQL      ();

# The new rows of a graph take the keys that PostgreSQL generates in the order of
# the graph, also beside changes of stored rows. Synthetic data only.

plan skip_all => 'a disposable PostgreSQL is not configured' unless TestPostgreSQL->configured;

my $T = JSON::PP::true;

sub relation {
    my ( $table, %columns ) = @_;
    return {
        source_table => $table,
        rows => 'shared',
        primary_key => 'id',
        field_order => [ sort keys %columns ],
        columns => {
            map { ( $_ => { type => $columns{$_} } ) } keys %columns,
        },
    };
}

sub boards {
    my (%o) = @_;
    return Selecto::Domain->parse( {
        schema_version => 3,
        name           => 'boards',
        source         => {
            source_table => 'ko_boards',
            rows         => 'shared',
            primary_key  => 'id',
            field_order  => [qw(id title)],
            columns      => {
                id    => { type => 'integer', write => ['insert'] },
                title => { type => 'string',  write => [ 'insert', 'update' ] },
            },
            associations => {
                cards => {
                    to => {
                        source_table => 'ko_cards',
                        rows         => 'shared',
                        primary_key  => 'id',
                        field_order  => [qw(id board_id label)],
                        columns      => {
                            id       => { type => 'integer', write => ['insert'] },
                            board_id => { type => 'integer' },
                            label    => { type => 'string',  write => [ 'insert', 'update' ] },
                        },
                    },
                    on          => { id => 'board_id' },
                    join        => 'left',
                    cardinality => 'many',
                    owned       => $T,
                    write       => [qw(insert update delete)],
                    ( $o{delete_missing} ? ( left_out => 'delete', identity => ['id'] ) : () ),
                },
            },
        },
        writes => {
            insert => { returning => 'all' },
            update => { returning => 'all' },
            delete => { returning => 'all' },
        },
    } );
}

my $dbh    = TestPostgreSQL->connect;
my $schema = "selecto_key_order_$$";
my $owner  = $$;
END {
    if ( $dbh && $$ == $owner ) {
        delete $dbh->{Callbacks};
        $dbh->do('SET client_min_messages = warning');
        $dbh->do("DROP SCHEMA IF EXISTS $schema CASCADE");
    }
}
$dbh->do($_) for "CREATE SCHEMA $schema", "SET search_path TO $schema",
  'CREATE TABLE ko_boards (id integer PRIMARY KEY, title text)',
  'CREATE TABLE ko_cards (id serial PRIMARY KEY, board_id integer NOT NULL, label text)',
  q{INSERT INTO ko_boards VALUES (1, 'ours')};
my ($major) = $dbh->selectrow_array(q{SELECT current_setting('server_version_num')::int / 10000});

sub node {
    my ( $n, $operation, $id, %assignments ) = @_;
    return { id => "row$n", bindings => [ { field => 'board_id', from => 'board', key => 'id' } ],
        command => Selecto::Write::Command->new( operation => $operation, relation => 'ko_cards', assignments => \%assignments,
            expected_count => 1, ( defined($id) ? ( predicate => Selecto::Expression->eq( id => $id ) ) : () ),
            metadata => { returning => ['id'] } ) };
}

# The number of rows that are inserted, changed and deleted, whether the new ones
# bring their keys, and the statements that a server with MERGE gets.
for my $case (
    [ 2,  4,  0, 0, 'MERGE MERGE' ],
    [ 3,  0,  1, 0, 'MERGE DELETE' ],
    [ 20, 20, 2, 0, 'MERGE MERGE' ],
    [ 2,  1,  0, 0, 'MERGE UPDATE' ],
    [ 3,  0,  0, 0, 'MERGE' ],

    # Beside many stored rows the planner chooses other joins.
    [ 20, 0,  0, 0, 'MERGE',       5000 ],
    [ 20, 20, 0, 0, 'MERGE MERGE', 5000 ],
    [ 20, 20, 5, 0, 'MERGE MERGE', 5000 ],

    # One new row, or keys that the rows bring, leave no order to keep.
    [ 1,  20, 2, 0, 'MERGE' ],
    [ 20, 20, 2, 1, 'MERGE' ],
  )
{
    my ( $inserts, $updates, $deletes, $assigned, $statements, $stored ) = ( @$case, 25 );
    my $name = "$inserts new, $updates changed, $deletes deleted" . ( $assigned ? ', with keys' : '' ) . " beside $stored";
    $dbh->do($_) for 'TRUNCATE ko_cards RESTART IDENTITY',
      qq{INSERT INTO ko_cards (board_id, label) SELECT 1, 'old' FROM generate_series(1, $stored)}, 'ANALYZE ko_cards';
    my @rows = map { [ insert => undef, ( $assigned ? ( id => 9000 - $_ ) : () ), label => "new $_" ] } 1 .. $inserts;
    splice @rows, ( 2 * $_ > @rows ? scalar @rows : 2 * $_ ), 0, [ update => $_ + 1, label => "changed $_" ] for 0 .. $updates - 1;
    push @rows, [ delete => $stored - $_ ] for 0 .. $deletes - 1;
    my $n     = 0;
    my $graph = Selecto::Write::Graph->new( nodes => [
        { id => 'board', command => Selecto::Write::Command->new( operation => 'update', relation => 'ko_boards',
            assignments => { title => 'touched' }, predicate => Selecto::Expression->eq( id => 1 ), expected_count => 1,
            metadata => { returning => ['id'] } ) },
        map { node( ++$n, @$_ ) } @rows ] );
    my @sent;
    $dbh->{Callbacks} = { prepare => sub { push @sent, $1 if $_[1] =~ /\A(INSERT|UPDATE|DELETE|MERGE)\b.*?\bko_cards\b/s; return } };
    my $result = Selecto::Engine->new( domain => boards(), adapter => Selecto->adapter( postgresql => ( dbh => $dbh ) ) )
      ->execute_graph($graph);
    delete $dbh->{Callbacks};
    is_deeply [ map { @$_ } @{ $dbh->selectall_arrayref(
        q{SELECT label FROM ko_cards WHERE label LIKE 'new%' ORDER BY } . ( $assigned ? 'id DESC' : 'id' ) ) } ],
      [ map { "new $_" } 1 .. $inserts ], "$name: the keys follow the graph";
    is_deeply [ map { $dbh->selectrow_array( 'SELECT label FROM ko_cards WHERE id = ?', undef,
        $result->nodes->{ 'row' . ( $_ + 1 ) }->values->{id} ) } grep { $rows[$_][0] ne 'delete' } 0 .. $#rows ],
      [ map { $_->[-1] } grep { $_->[0] ne 'delete' } @rows ], "$name: each node has the key of its row";
    is $dbh->selectrow_array('SELECT COUNT(*) FROM ko_cards'), $stored + $inserts - $deletes, "$name: the rows";
    is scalar( @{ $dbh->selectall_arrayref(q{SELECT 1 FROM ko_cards WHERE label LIKE 'changed%'}) } ), $updates, "$name: the changes";
    is "@sent", $statements, "$name: the statements" if $major >= 17;
}

# An owned sync deletes the stored rows that the graph leaves out, in a statement of
# its own.
for my $case ( [ 3, 0, 'MERGE DELETE' ], [ 20, 0, 'MERGE DELETE' ], [ 3, 4, 'MERGE MERGE DELETE' ],
    [ 20, 0, 'MERGE DELETE', 5000 ], [ 20, 20, 'MERGE MERGE DELETE', 5000 ] ) {
    my ( $inserts, $updates, $statements, $stored ) = ( @$case, 25 );
    my $name = "sync, $inserts new, $updates kept beside $stored";
    $dbh->do($_) for 'TRUNCATE ko_cards RESTART IDENTITY',
      qq{INSERT INTO ko_cards (board_id, label) SELECT CASE WHEN i > 24 THEN 2 ELSE 1 END, 'old' FROM generate_series(1, $stored) i}, 'ANALYZE ko_cards';
    my @rows = ( ( map { [ insert => undef, label => "new $_" ] } 1 .. $inserts ), map { [ update => $_, label => "changed $_" ] } 1 .. $updates );
    my $n    = 0;
    my @nodes = map { node( ++$n, @$_ ) } @rows;
    my @sent;
    $dbh->{Callbacks} = { prepare => sub { push @sent, $1 if $_[1] =~ /\A(INSERT|UPDATE|DELETE|MERGE)\b.*?\bko_cards\b/s; return } };
    Selecto::Engine->new( domain => boards( strategy => 'sync', delete_missing => $T ),
        adapter => Selecto->adapter( postgresql => ( dbh => $dbh ) ) )->execute_graph( Selecto::Write::Graph->new(
        nodes => [ { id => 'board', command => Selecto::Write::Command->new( operation => 'update', relation => 'ko_boards',
            assignments => { title => 'touched' }, predicate => Selecto::Expression->eq( id => 1 ), expected_count => 1,
            metadata => { returning => ['id'] } ) }, @nodes ],
        owned_sets => [ { parent => 'board', relationship => 'cards', nodes => [ map { $_->{id} } @nodes ], delete_missing => $T } ] ) );
    delete $dbh->{Callbacks};
    is_deeply $dbh->selectall_arrayref('SELECT id, label FROM ko_cards ORDER BY id'),
      [ ( map { [ $_, "changed $_" ] } 1 .. $updates ), ( map { [ $_, 'old' ] } 25 .. $stored ), map { [ $stored + $_, "new $_" ] } 1 .. $inserts ],
      "$name: the new rows in order, and the others of the board are gone";
    is "@sent", $statements, "$name: the statements" if $major >= 17;
}

done_testing;
