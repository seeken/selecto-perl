use 5.034;
use strict;
use warnings;
use Test::More;
use DBI          ();
use JSON::PP     ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Domain     ();
use Selecto::Engine     ();
use Selecto::Expression ();
use Selecto::Write      ();

# A write graph of a domain that bounds a collection, on DuckDB: the collection is
# counted and the graph is written in one transaction. Synthetic data only.

plan skip_all => 'DBD::DuckDB is not installed'
  unless eval { require DBD::DuckDB; 1 };

my $T = JSON::PP::true;
my $E = 'Selecto::Expression';

sub relation {
    my ( $table, %columns ) = @_;
    return { source_table => $table, primary_key => 'id', fields => [ sort keys %columns ], associations => {},
        columns => { map { ( $_ => { type => $columns{$_} } ) } keys %columns } };
}

sub boards {
    my %operations = ( operations => { map { ( $_ => { enabled => $T } ) } qw(insert update delete) } );
    return Selecto::Domain->parse( {
        schema_version => 1, name => 'boards', schemas => {}, joins => {},
        source => relation( 'gb_boards', id => 'integer', title => 'string' ),
        writes => { %operations, fields => { title => { updatable => $T } },
            relationships => { cards => {
                writable => $T, ownership => 'owned', cardinality => 'many', table => 'gb_cards', child_key => 'board_id',
                parent_key => 'id', identity_fields => ['id'], allowed_ops => [qw(insert update delete)],
                min_items => 1, max_items => 3,
                domain => { schema_version => 1, name => 'cards', schemas => {}, joins => {},
                    source => relation( 'gb_cards', id => 'integer', board_id => 'integer', label => 'string' ),
                    writes => { %operations,
                        fields => { map { ( $_ => { insertable => $T, updatable => $T } ) } qw(id board_id label) } } } } } },
    } );
}

sub card {
    my ( $id, $operation, %assignments ) = @_;
    return { id => "card$id", bindings => [ { field => 'board_id', from => 'board', key => 'id' } ],
        command => Selecto::Write::Command->new( operation => $operation, relation => 'gb_cards',
            assignments => { ( $operation eq 'insert' ? ( id => $id ) : () ), %assignments }, expected_count => 1,
            ( $operation eq 'insert' ? () : ( predicate => $E->eq( id => $id ) ) ),
            metadata => { returning => ['id'] } ) };
}

my $db = DBI->connect( 'dbi:DuckDB:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
$db->do($_) for
  'CREATE TABLE gb_boards (id integer PRIMARY KEY, title varchar)',
  q{CREATE TABLE gb_cards (id integer PRIMARY KEY, board_id integer NOT NULL, label varchar CHECK (label <> 'bad'))};

sub adapter { return Selecto->adapter( duckdb => ( dbh => $db, @_ ) ); }

sub attempt {
    my ( $adapter, @cards ) = @_;
    $db->do($_) for 'DELETE FROM gb_cards', 'DELETE FROM gb_boards', q{INSERT INTO gb_boards VALUES (1, 'ours'), (2, 'theirs')},
      q{INSERT INTO gb_cards VALUES (1, 1, 'one'), (2, 1, 'two'), (3, 2, 'theirs')};
    my $graph = Selecto::Write::Graph->new( nodes => [
        { id => 'board', command => Selecto::Write::Command->new( operation => 'update', relation => 'gb_boards',
            assignments => { title => 'touched' }, predicate => $E->eq( id => 1 ), expected_count => 1, metadata => { returning => ['id'] } ) },
        @cards ] );
    my $code = 'stored';
    eval { Selecto::Engine->new( domain => boards(), adapter => $adapter )->execute_graph($graph); 1 }
      or $code = blessed($@) && $@->isa('Selecto::Error') ? $@->code : "$@";
    return ( $code, join ' ', map { join ':', @$_ } @{ $db->selectall_arrayref(
        q{SELECT id, board_id, label FROM gb_cards UNION ALL SELECT 0, id, title FROM gb_boards WHERE id = 1 ORDER BY 1} ) } );
}

my $BEFORE = '0:1:ours 1:1:one 2:1:two 3:2:theirs';
for my $case (
    [ 'a new card', 'stored', '0:1:touched 1:1:one 2:1:two 3:2:theirs 4:1:new', card( 4, insert => label => 'new' ) ],
    [ 'a changed card', 'stored', '0:1:touched 1:1:x 2:1:two 3:2:theirs', card( 1, update => label => 'x' ) ],
    [ 'a deleted card', 'stored', '0:1:touched 1:1:one 3:2:theirs', card( 2, 'delete' ) ],
    [ 'one for another', 'stored', '0:1:touched 2:1:two 3:2:theirs 4:1:new 5:1:newer',
        card( 1, 'delete' ), card( 4, insert => label => 'new' ), card( 5, insert => label => 'newer' ) ],
    [ 'more cards than allowed', qr/\A(?!stored|query_error)/, $BEFORE, map { card( $_, insert => label => 'new' ) } 4, 5 ],
    [ 'fewer cards than required', qr/\A(?!stored|query_error)/, $BEFORE, map { card( $_, 'delete' ) } 1, 2 ],
    [ 'a card of another board', 'ambiguous_candidate_identity', $BEFORE, card( 3, update => label => 'x' ) ],
    [ 'a card that the table refuses', qr/\A(?!stored)/, $BEFORE, card( 4, insert => label => 'new' ), card( 5, insert => label => 'bad' ), card( 1, 'delete' ) ],
  )
{
    my ( $name, $code, $rows, @cards ) = @$case;
    my @got = attempt( adapter(), @cards );
    ref($code) ? like( $got[0], $code, "$name: refused" ) : is( $got[0], $code, "$name: $code" );
    is $got[1], $rows, "$name: the rows";
}

subtest 'a write that joins the transaction and fails is never committed' => sub {
    my $adapter = adapter();
    $db->do('DELETE FROM gb_cards');
    my $done = eval {
        $adapter->_transaction( sub {
            $db->do(q{INSERT INTO gb_cards VALUES (1, 1, 'outer')});
            eval { $adapter->_transaction( sub { die "inner\n" } ) };
            return 1;
        } );
    };
    is $@, "inner\n", 'the failure stands';
    ok !$done, 'the outer work is not reported as done';
    is $db->selectrow_array('SELECT COUNT(*) FROM gb_cards'), 0, 'and nothing of it is stored';
    is $adapter->_transaction( sub { $adapter->_transaction( sub { 7 } ) } ), 7, 'the next one is not affected';
};

subtest 'in a transaction of the host' => sub {
    my $adapter = adapter( transaction_mode => 'external' );
    $db->begin_work;
    my $graph = Selecto::Write::Graph->new( nodes => [
        { id => 'board', command => Selecto::Write::Command->new( operation => 'update', relation => 'gb_boards',
            assignments => { title => 'host' }, predicate => $E->eq( id => 1 ), expected_count => 1, metadata => { returning => ['id'] } ) },
        card( 9, insert => label => 'new' ) ] );
    ok !eval { Selecto::Engine->new( domain => boards(), adapter => $adapter )->execute_graph($graph); 1 }, 'refused';
    is $@->code, 'transaction_unavailable', 'because it could not be undone alone';
    is $@->details->{reason}, 'no_savepoints', 'with the reason';
    is $db->selectrow_array('SELECT COUNT(*) FROM gb_cards'), 0, 'nothing is written';
    $db->rollback;
};

$db->disconnect;
done_testing;
