use 5.034;
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use TestChildCondition ();

# What t/child_condition_cases.t leaves out: a graph that does not name its
# relationship, limits that cannot be compared, the size of a collection, and the
# result and the statements of the write.

my @backends = grep { /\A(?:sqlite|postgresql)\z/ } TestChildCondition->backends;
plan skip_all => 'neither DBD::SQLite nor a configured PostgreSQL is available' unless @backends;

sub case_of {
    my ( $domain, $relationship, @children ) = @_;
    return { domain => $domain, write => { relationship => $relationship,
        parent => { op => 'update', table => 'orders', id => 1, set => { name => 'changed' } }, children => \@children } };
}
my $update = sub { { op => 'update', id => $_[0], set => { body => 'x', @_[ 1 .. $#_ ] } } };

for my $kind (@backends) {
    subtest $kind => sub {
        my $test = TestChildCondition->new($kind);

        # Without a name.
        is $test->attempt( case_of( 'open_lines', 'open_lines', $update->(11) ), 'graph', unnamed => 1, unbounded => 1 ),
            'cardinality_mismatch', 'one relationship fits: it holds';
        is $test->attempt( case_of( 'both', 'open_lines', $update->(11) ), 'graph', unnamed => 1, unbounded => 1 ),
            'stored', 'two fit, and one takes every line';
        my $two = sub {
            my ($contract) = @_;
            my $edges = $contract->{writes}{relationships};
            my $names = $contract->{source}{associations};
            $names->{lines}{where} = { status => 'closed' };
        };
        is $test->attempt( case_of( 'both', 'open_lines', $update->(11) ), 'graph', unnamed => 1, unbounded => 1, change => $two ),
            'write_relation_mismatch', 'two fit, and each takes others: the graph must say which';
        ok $test->unchanged, 'and nothing is stored';
        is $test->attempt( case_of( 'both', 'lines', $update->(11) ), 'graph', unbounded => 1, change => $two ),
            'stored', 'with its name it is written';

        # What cannot be compared.
        my $unequal = sub { $_[0]{source}{associations}{open_lines}{where} = { status => [ 'ne', [ 'field', 'kind' ] ] } };
        is $test->attempt( case_of( 'open_lines', 'open_lines', $update->(10) ), 'graph', unbounded => 1, change => $unequal ),
            'query_rule_not_evaluable', 'a stored row whose association compares two of its fields';
        my $insert = sub { { op => 'insert', set => { id => 100, status => $_[0], kind => $_[1] } } };
        is $test->attempt( case_of( 'open_lines', 'open_lines', $insert->( 'a', 'b' ) ), 'graph', unbounded => 1, change => $unequal ),
            'stored', 'a new row is compared';
        is $test->attempt( case_of( 'open_lines', 'open_lines', $insert->( 'a', 'a' ) ), 'graph', unbounded => 1, change => $unequal ),
            'cardinality_mismatch', 'and refused where they are equal';
        my $undeclared = sub {
            my $child = $_[0]{writes}{relationships}{open_lines}{domain};
            delete $_->{status} for $child->{source}{columns}, $child->{writes}{fields};
            @{ $child->{source}{fields} } = grep { $_ ne 'status' } @{ $child->{source}{fields} };
        };
        is $test->attempt( case_of( 'open_lines', 'open_lines', $update->(10) ), 'graph', unbounded => 1, change => $undeclared ),
            'query_rule_not_evaluable', 'a compared field that the domain of the lines does not declare';

        # Order 1 has four lines and one of them is open.
        my $size = sub { $_[0]{writes}{relationships}{open_lines}{max_items} = $_[1] };
        for my $max ( 2, 1 ) {
            is $test->attempt( case_of( 'open_lines', 'open_lines', $insert->('open') ), 'graph', change => sub { $size->( $_[0], $max ) } ),
                $max == 2 ? 'stored' : 'invalid_graph', "at most $max open lines: only open lines are counted";
        }

        # The keys and values that only the check needs stay out of the result.
        $test->create( {} );
        my $engine = $test->engine( 'open_lines', unbounded => 1 );
        my $case   = case_of( 'open_lines', 'open_lines', map { { op => 'insert', set => { id => 100 + $_, status => 'open' } } } 1 .. 20 );
        my $result = $engine->execute_graph( $test->graph( $case->{write}, 'graph' ) );
        is_deeply [ sort keys %{ $result->nodes->{n1}->values } ], ['id'], 'the result has what the caller asked for';
        my $kinds = case_of( 'same_kind', 'kind_lines', { op => 'insert', set => { id => 200, kind => 'a' } } );
        $result = $test->engine( 'same_kind', unbounded => 1 )->execute_graph( $test->graph( $kinds->{write}, 'graph' ) );
        is_deeply $result->root->values, { id => 1 }, 'and not the field of the parent that was compared';
        $test->drop;
    };
}

done_testing;
