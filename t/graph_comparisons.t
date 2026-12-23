use 5.034;
use strict;
use warnings;
use Test::More;
use DBI          ();
use JSON::PP     ();
use Scalar::Util qw(blessed);
use lib 't/lib';
use Selecto;
use Selecto::Domain     ();
use Selecto::Engine     ();
use Selecto::Expression ();
use Selecto::Write      ();
use TestSavedViews      ();

# A stored child of a write graph may have to meet a value of its parent beside the
# parent key: comparisons of Selecto::Write::Graph. Synthetic data only.

my $T = JSON::PP::true;
my $E = 'Selecto::Expression';

sub relation {
    my ( $table, %columns ) = @_;
    return { source_table => $table, primary_key => 'id', fields => [ sort keys %columns ], associations => {},
        columns => { map { ( $_ => { type => $columns{$_} } ) } keys %columns } };
}

# %o: the write rules of the collection, such as max_items.
sub boards {
    my (%o) = @_;
    my %operations = ( operations => { map { ( $_ => { enabled => $T } ) } qw(insert update delete) } );
    my %cards = ( id => 'integer', board_id => 'integer', kind => 'string', size => 'integer', label => 'string' );
    my $source = relation( 'gc_boards', id => 'integer', title => 'string', kind => 'string', room => 'integer' );
    $source->{columns}{kind}{hidden} = $T;
    return Selecto::Domain->parse( {
        schema_version => 1, name => 'boards', schemas => {}, joins => {}, source => $source,
        writes => { %operations, fields => { map { ( $_ => { updatable => $T } ) } qw(title kind room) },
            relationships => { cards => {
                writable => $T, ownership => 'owned', cardinality => 'many', table => 'gc_cards', child_key => 'board_id',
                parent_key => 'id', identity_fields => ['id'], allowed_ops => [qw(insert update delete)], %o,
                domain => { schema_version => 1, name => 'cards', schemas => {}, joins => {}, source => relation( 'gc_cards', %cards ),
                    writes => { %operations, fields => { map { ( $_ => { insertable => $T, updatable => $T } ) } keys %cards } } } } } },
    } );
}

sub board {
    my ( $id, %set ) = @_;
    return { id => 'board', ( %set ? () : ( reference_only => 1 ) ),
        command => Selecto::Write::Command->new( operation => 'update', relation => 'gc_boards', assignments => \%set,
            predicate => $E->eq( id => $id ), expected_count => 1, ( %set ? () : ( metadata => { returning => ['id'] } ) ) ) };
}

sub card {
    my ( $id, $operation, $comparisons, %set ) = @_;
    return { id => "card$id", bindings => [ { field => 'board_id', from => 'board', key => 'id' } ],
        ( $comparisons ? ( comparisons => $comparisons ) : () ),
        command => Selecto::Write::Command->new( operation => $operation, relation => 'gc_cards', assignments => \%set,
            expected_count => 1, ( $operation eq 'insert' ? () : ( predicate => $E->eq( id => $id ) ) ),
            metadata => { ( $operation eq 'delete' ? () : ( returning => ['id'] ) ) } ) };
}
sub compare { my ( $field, $op, $key, @open ) = @_; return { field => $field, op => $op, from => 'board', key => $key, @open } }
my $KIND = compare( kind => eq => 'kind' );

sub code {
    my ($work) = @_;
    return 'stored' if eval { $work->(); 1 };
    return blessed($@) && $@->isa('Selecto::Error') ? $@->code : "died: $@";
}

subtest 'what a graph takes' => sub {
    for my $case (
        [ 'an insert',            card( 9, insert => [$KIND], label => 'n' ) ],
        [ 'no array',             card( 1, update => $KIND, label => 'x' ) ],
        [ 'another key',          card( 1, update => [ { %$KIND, value => 1 } ], label => 'x' ) ],
        [ 'an unknown op',        card( 1, update => [ { %$KIND, op => 'like' } ], label => 'x' ) ],
        [ 'an unknown parent',    card( 1, update => [ { %$KIND, from => 'other' } ], label => 'x' ) ],
        [ 'no field',             card( 1, update => [ { %$KIND, field => undef } ], label => 'x' ) ],
        [ 'a name with a space',  card( 1, update => [ { %$KIND, key => 'a b' } ], label => 'x' ) ],
        [ 'an open equality',     card( 1, update => [ { %$KIND, open => 1 } ], label => 'x' ) ],
      )
    {
        my ( $name, $node ) = @$case;
        is code( sub { Selecto::Write::Graph->new( nodes => [ board( 1, title => 't' ), $node ] ) } ), 'invalid_write_graph', $name;
    }
    my $graph = Selecto::Write::Graph->new( nodes => [ board( 1, title => 't' ), card( 1, update => [$KIND], label => 'x' ) ] );
    $graph->nodes->[1]{comparisons}[0]{op} = 'ne';
    is $graph->nodes->[1]{comparisons}[0]{op}, 'eq', 'the graph keeps its own';
};

my @backends = TestSavedViews->backends;
push @backends, [ duckdb => sub {
    return DBI->connect( 'dbi:DuckDB:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
} ] if eval { require DBD::DuckDB; 1 };

for my $backend (@backends) {
    my ( $kind, $connect ) = @$backend;
    subtest $kind => sub {
        my $db    = $connect->();
        my $clear = sub { $db->do("DROP TABLE IF EXISTS $_") for qw(gc_cards gc_boards) };
        $clear->();
        $db->do($_) for
          'CREATE TABLE gc_boards (id integer NOT NULL PRIMARY KEY, title varchar(40), kind varchar(40), room integer)',
          'CREATE TABLE gc_cards (id integer NOT NULL PRIMARY KEY, board_id integer NOT NULL, kind varchar(40), size integer, label varchar(40))';
        my $domain = boards();
        my $engine = sub { return Selecto::Engine->new( domain => $_[0], adapter => Selecto->adapter( $kind => ( dbh => $db ) ) ) };
        my $write = sub {
            my ( $with, @nodes ) = @_;
            $db->do($_) for 'DELETE FROM gc_cards', 'DELETE FROM gc_boards',
              q{INSERT INTO gc_boards VALUES (1, 'one', 'a', 5), (2, 'two', NULL, NULL)},
              q{INSERT INTO gc_cards VALUES (1, 1, 'a', 5, 'l'), (2, 1, 'b', 9, 'l'), (3, 1, 'A', 1, 'l'), (4, 1, NULL, NULL, 'l'), (5, 2, NULL, NULL, 'l')};
            my $result;
            my $code = code( sub { $result = $engine->($with)->execute_graph( Selecto::Write::Graph->new( nodes => \@nodes ) ) } );
            return ( $code, $result );
        };
        my $left = sub { join ' ', map { "$_->[0]$_->[1]" } @{ $db->selectall_arrayref('SELECT id, label FROM gc_cards ORDER BY id') } };

        for my $case (
            [ 'eq',         '1',       $KIND ],
            [ 'ne',         '2 3',     compare( kind => ne  => 'kind' ) ],
            [ 'lt',         '3',       compare( size => lt  => 'room' ) ],
            [ 'lte',        '1 3',     compare( size => lte => 'room' ) ],
            [ 'gt',         '2',       compare( size => gt  => 'room' ) ],
            [ 'gte',        '1 2',     compare( size => gte => 'room' ) ],
            [ 'gt or NULL', '2 4 5',   compare( size => gt  => 'room', open => $T ) ],
            [ 'two',        '1',       $KIND, compare( size => gte => 'room' ) ],
          )
        {
            my ( $name, $want, @comparisons ) = @$case;
            for my $way ( [ update => { label => 'x' } ], [ delete => {} ] ) {
                my ( $operation, $set ) = @$way;
                for my $parent ( {}, { title => 't' } ) {
                    my @met = grep {
                        my ($code) = $write->( $domain, board( $_ == 5 ? 2 : 1, %$parent ), card( $_, $operation, \@comparisons, %$set ) );
                        fail "$name: $_ is $code" if $code ne 'stored' && ( $code ne 'cardinality_mismatch' || $left->() ne '1l 2l 3l 4l 5l' );
                        $code eq 'stored';
                    } 1 .. 5;
                    is "@met", $want, "$name, $operation, " . ( %$parent ? 'the board changes too' : 'the board stays' );
                }
            }
        }

        my ( $code, $result ) = $write->( $domain, board( 1, title => 't' ), card( 1, update => [$KIND], label => 'x' ) );
        ok !exists $result->root->values->{kind}, 'a hidden value of the board is compared, not returned';
        is $result->root->values->{id}, 1, 'the key is returned as before';
        ($code) = $write->( $domain, board( 1, kind => 'b' ), card( 2, update => [$KIND], label => 'x' ) );
        is $code, 'stored', 'the value that the board gets counts';
        ($code) = $write->( $domain, board( 1, kind => 'b' ), card( 1, update => [$KIND], label => 'x' ) );
        is $code, 'cardinality_mismatch', 'not the one that it had';
        ($code) = $write->( $domain, board(1), map { card( $_, update => [$KIND], label => 'x' ) } 1, 2 );
        is $code, 'cardinality_mismatch', 'one of two cards';
        is $left->(), '1l 2l 3l 4l 5l', 'and nothing is written';
        for my $comparison ( compare( kind => eq => 'colour' ), compare( colour => eq => 'kind' ) ) {
            ($code) = $write->( $domain, board(1), card( 1, update => [$comparison], label => 'x' ) );
            is $code, 'unknown_field', "$comparison->{field} and $comparison->{key}";
        }

        # A collection with rules reads its rows before the write, where the server can hold them.
        if ( $kind !~ /\A(?:mysql|mariadb)\z/ ) {
            my $ruled = boards( max_items => 9 );
            for my $case ( [ 1, 'stored' ], [ 2, qr/\A(?:cardinality_mismatch|ambiguous_candidate_identity)\z/ ] ) {
                ($code) = $write->( $ruled, board( 1, title => 't' ), card( $case->[0], update => [$KIND], label => 'x' ) );
                ref( $case->[1] ) ? like( $code, $case->[1], 'with a limit on the cards: refused' ) : is( $code, $case->[1], 'with a limit on the cards' );
            }
        }
        $clear->();
        $db->disconnect;
    };
}

done_testing;
