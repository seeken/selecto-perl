use 5.034;
use strict;
use warnings;
use Test::More;
use Scalar::Util qw(blessed);
use lib 't/lib';
use InstantOracle ();
use Selecto;
use Selecto::Domain     ();
use Selecto::Engine     ();
use Selecto::Expression ();
use Selecto::Query      ();
use RefusedOnLoad ();

# One tenant rule for a whole statement. Where the host limits any query in it
# to a tenant, every other query in it that reads a tenant relation must be
# limited to that tenant itself: beside it, below it or in another operand. And
# where nothing says that two of them have one tenant, their rows never stand
# beside each other. The labels are shared and lead back to items, which is
# refused on load too. Nothing takes a tenant over from another part.
my $E = 'Selecto::Expression';
my $Q = 'Selecto::Query';

sub relation {
    my ( $table, %options ) = @_;
    my %columns = $table eq 'stl_items' ? map { ( $_ => 'integer' ) } qw(id tenant_id label_id) : ( id => 'integer' );
    $columns{name} = 'string';
    return { source_table => $table, primary_key => 'id', fields => [ sort keys %columns ], associations => {},
        columns => { map { ( $_ => { type => $columns{$_} } ) } keys %columns }, %options };
}
my $label   = { label => { queryable => 'label', owner_key => 'label_id', related_key => 'id' } };
my $items   = { items => { queryable => 'item', owner_key => 'id', related_key => 'label_id', cardinality => 'many' } };
my %schemas = (
    item  => relation( 'stl_items', tenant_field => 'tenant_id' ),
    label => relation( 'stl_labels', associations => $items ),
);
my %members = (
    query_members => { ctes => { declared => { source => 'item', query => { select => [qw(id name)] },
        join => { owner_key => 'id', related_key => 'id', type => 'left' } } } }
);
my %domain = (
    items => RefusedOnLoad::parse( shared_to_tenant => { schema_version => 1, name => 'items', schemas => \%schemas, %members,
        source => relation( 'stl_items', tenant_field => 'tenant_id', associations => $label ),
        joins => { label => { type => 'left', joins => { items => { type => 'left' } } } } } ),
    labels => RefusedOnLoad::parse( shared_to_tenant => { schema_version => 1, name => 'labels', schemas => \%schemas,
        source => relation( 'stl_labels', associations => $items ), joins => { items => { type => 'left' } } } ),
);

# A domain that the host limited to tenants, or did not: items(10), labels().
sub items {
    my @tenants = @_;
    return $domain{items} unless @tenants;
    return $domain{items}->with_required_predicate( ref( $tenants[0] ) ? $tenants[0] : @tenants > 1 ? $E->in( 'tenant_id', \@tenants ) : $E->eq( 'tenant_id', @tenants ) );
}
sub labels { return $domain{labels} }
sub body   { return $Q->new->select( 'id', 'name' ) }

my $MISSING = 'missing_tenant_scope';
my $MIXED   = 'mixed_tenant_scopes';

for my $kind (qw(sqlite postgresql duckdb mysql mariadb)) {
    subtest $kind => sub {
        my $dbh     = InstantOracle::connect_to($kind) or plan skip_all => "no $kind";
        my $adapter = Selecto->adapter( $kind => ( dbh => $dbh ) );
        $dbh->do("DROP TABLE IF EXISTS $_") for qw(stl_items stl_labels);
        $dbh->do($_) for 'CREATE TABLE stl_items (id INTEGER PRIMARY KEY, tenant_id INTEGER, label_id INTEGER, name VARCHAR(20))',
          'CREATE TABLE stl_labels (id INTEGER PRIMARY KEY, name VARCHAR(20))',
          q{INSERT INTO stl_items VALUES (1, 10, 1, 'a'), (2, 10, 2, 'b'), (3, 20, 1, 'c'), (4, 20, 2, 'd')},
          q{INSERT INTO stl_labels VALUES (1, 'l1'), (2, 'l2'), (3, 'l3'), (4, 'l4')};

        # Rows as 1|a|-, or the code of the refusal. A refused read sends nothing.
        my $read = sub {
            my ( $domain, $build, %engine ) = @_;
            my $engine = Selecto::Engine->new( domain => $domain, adapter => $adapter, %engine );
            my $rows   = eval { $engine->all( $build->( $engine->query, $engine ) )->{rows} };
            return join ' ', sort map { join '|', map { $_ // '-' } @$_ } @$rows if $rows;
            return blessed($@) && $@->can('code') ? $@->code : "died: $@";
        };

        my %nest = (
            with_cte => sub { my ( $query, $name, $domain, $body ) = @_;
                return $query->with_cte( $name, $domain, $body // body(), join => { owner_key => 'id', related_key => 'id', type => 'left' } ) },
            subquery_join => sub { my ( $query, $name, $domain, $body ) = @_;
                return $query->subquery_join( $name, $domain, $body // body(), on => [ { left => 'id', right => 'id' } ], type => 'left' ) },
            with_recursive_cte => sub { my ( $query, $name, $domain, $body ) = @_;
                $body //= body();
                return $query->with_recursive_cte( $name, $domain, $body, body()->where( $E->lt( 'id', 0 ) ), columns => [qw(id name)],
                    join => { owner_key => 'id', related_key => 'id', type => 'left' }, recursive_join => { owner_key => 'id', related_key => 'id', type => 'inner' } ) },
        );
        $nest{lateral_join} = sub { my ( $query, $name, $domain, $body ) = @_;
            return $query->lateral_join( $name, $domain, $body // body(), correlations => { id => 'id' }, type => 'left' ) }
          if $adapter->supports('lateral_join');

        for my $first ( sort keys %nest ) {
            for my $second ( sort keys %nest ) {
                my $two = sub { my ( $left, $right ) = @_;
                    return sub { $nest{$second}->( $nest{$first}->( $_[0], 'a', items(@$left) ), 'b', items(@$right) )->select( 'id', 'a.name', 'b.name' ) } };
                for my $outer ( [ items => items() ], [ labels => labels() ] ) {
                    my $name = "$outer->[0], $first and $second";
                    is $read->( $outer->[1], $two->( [10], [] ) ),   $MISSING, "$name: tenant 10 and none";
                    is $read->( $outer->[1], $two->( [],   [10] ) ), $MISSING, "$name: none and tenant 10";
                    is $read->( $outer->[1], $two->( [10], [20] ) ), $MIXED,   "$name: tenants 10 and 20";
                    is $read->( $outer->[1], $two->( [10], [ 10, 20 ] ) ), $MIXED, "$name: tenant 10 and both";
                    is $read->( $outer->[1], $two->( [10], [10] ) ), $outer->[0] eq 'labels' ? '1|a|a 2|b|b 3|-|- 4|-|-' : $MISSING, "$name: tenant 10 in each";
                    is $read->( $outer->[1], $two->( [],   [] ) ),   $MISSING, "$name: no tenant at all";
                }
                is $read->( items(10), $two->( [10], [10] ) ), '1|a|a 2|b|b', "items of tenant 10, $first and $second";
            }

            my $one = sub { my ( $query, @tenants ) = @_; return $nest{$first}->( $query, 'a', items(@tenants) ) };
            is $read->( items(), sub { $one->( $_[0], 10 )->select( 'id', 'a.name' ) } ), $MISSING, "$first: a limited body beside an open root";
            is $read->( items(), sub { $one->( $_[0], $E->gt( 'tenant_id', 10 ) )->select( 'id', 'a.name' ) } ), $MISSING, "$first: also a body limited by a range"
              if $kind ne 'duckdb';    # it cannot run a range on a tenant field, nested or not
            is $read->( items(10), sub { $nest{$first}->( $one->( $_[0], 10 ), 'b', labels() )->select( 'id', 'a.name', 'b.name' ) } ),
              '1|a|l1 2|b|l2', "$first: a table without a tenant needs none";

            # Two levels down.
            my $deep = sub { my ( $query, $around, @tenants ) = @_;
                return $nest{$first}->( $query, 'a', $around, $nest{$first}->( $Q->new, 'z', items(@tenants) )->select( 'id', 'z.name' ), ) };
            if ( $first ne 'with_recursive_cte' && !( $kind eq 'mariadb' && $first eq 'lateral_join' ) ) {
                my $names = sub { $_[0]->select( 'id', 'b.name' ) };
                is $read->( labels(), sub { $names->( $nest{$first}->( $deep->( $_[0], labels(), 10 ), 'b', items() ) ) } ), $MISSING, "$first: tenant 10 two levels down, none beside";
                is $read->( labels(), sub { $names->( $nest{$first}->( $deep->( $_[0], labels() ), 'b', items(10) ) ) } ), $MISSING, "$first: none two levels down, tenant 10 beside";
                is $read->( labels(), sub { $names->( $nest{$first}->( $deep->( $_[0], labels(), 10 ), 'b', items(10) ) ) } ), '1|a 2|b 3|- 4|-', "$first: tenant 10 in both";
                is $read->( labels(), sub { $deep->( $_[0], items(), 10 )->select('id') } ), $MISSING, "$first: a nested query without the tenant of what it nests";
                is $read->( labels(), sub { $deep->( $_[0], items(10), 10 )->select('id') } ), '1 2 3 4', "$first: and with it";
            }

            # Operands: what one nests binds the others, and not its own root.
            my $operand = sub { my ( $domain, @tenants ) = @_; return ( $domain, $one->( $Q->new, @tenants )->select('a.name') ) };
            my $plain   = sub { return ( $_[0], $Q->new->select('name') ) };
            is $read->( labels(), sub { $one->( $_[0], 10 )->select('a.name')->union( $plain->( items() ) ) } ), $MISSING, "$first in the first operand, a free second";
            is $read->( items(), sub { $_[0]->select('name')->union( $operand->( labels(), 10 ) ) } ), $MISSING, "$first in the second operand, a free first";
            is $read->( labels(), sub { $one->( $_[0], 10 )->select('a.name')->union( $operand->( labels() ) ) } ), $MISSING, "$first in both operands, the second free";
            is $read->( labels(), sub { $one->( $_[0] )->select('a.name')->union( $operand->( labels(), 10 ) ) } ), $MISSING, "$first in both operands, the first free";
            is $read->( labels(), sub { $one->( $_[0], 10 )->select('a.name')->union( $operand->( labels(), 20 ) ) } ), $MIXED, "$first in both operands, of two tenants";
            is $read->( labels(), sub { $one->( $_[0], 10 )->select('a.name')->union( $plain->( items(10) ) ) } ), '- a b', "$first in the first operand, a second of its tenant";
            is $read->( items(), sub { $one->( $_[0], 10 )->select('a.name')->union( $plain->( labels() ) ) } ), $MISSING, "$first: the root of the operand that nests it is open";
            is $read->( items(), sub { my ( $query, $engine ) = @_; $one->( $query, 10 )->select('a.name')->union( $engine->query->select('name') ) } ), $MISSING, "$first: an operand on the same domain";
            is $read->( items(), sub { my ( $query, $engine ) = @_; $query->select('name')->union( $one->( $engine->query, 10 )->select('a.name') ) } ), $MISSING, "$first: and in the other order";
            is $read->( labels(), sub { $_[0]->select('name')->union( labels(), $Q->new->select('name')->union( $operand->( labels(), 10 ) ) )->union( $plain->( items() ) ) } ),
              $MISSING, "$first in an operand of an operand";

            # A relation that is reached past a table without a tenant.
            is $read->( labels(), sub { $one->( $_[0], 10 )->select( 'id', 'items.name' ) } ), $MISSING, "$first: a joined relation of the root, free";
            is $read->( labels(), sub { $one->( $_[0], 10 )->select('id')->where( $E->exists( 'items', $E->eq( 'name', 'c' ) ) ) } ), $MISSING, "$first: exists";
            is $read->( items(), sub { $one->( $_[0], 10 )->select( 'id', 'label.items.name' ) } ), $MISSING, "$first: past the label of a free root";
            is $read->( items(10), sub { $one->( $_[0], 10 )->select( 'id', 'label.items.name' ) } ), '1|a 2|b', "$first: past the label of a limited one";
            is $read->( labels(), sub { $one->( $_[0], 10 )->select( 'id', 'items.name' ) }, scope => { tenant => 10 } ), '1|a 2|b 3|- 4|-', "$first: with the tenant of the engine";
            is $read->( labels(), sub { $nest{$first}->( $_[0], 'b', labels(), $Q->new->select( 'id', $E->field('items.name')->as('name') ) )->select( 'id', 'b.name' ) } ) =~ s/ //gr, '1|a1|c2|b2|d3|-4|-', "$first: no tenant anywhere"
              if $first ne 'with_recursive_cte' && $first ne 'lateral_join';
            is $read->( labels(), sub { $nest{$first}->( $one->( $_[0], 10 ), 'b', labels(), $Q->new->select( 'id', $E->field('items.name')->as('name') ) )->select( 'id', 'b.name' ) } ), $MISSING, "$first: joined inside another body"
              if $first ne 'with_recursive_cte';

            # A member that the domain declares takes the tenant in force.
            is $read->( items(10), sub { $one->( $_[0], 10 )->with_member('declared')->select( 'id', 'declared.name' ) } ), '1|a 2|b', "$first: a declared member";

            # A filter of the caller is no limit.
            is $read->( items(), sub { $nest{$first}->( $nest{$first}->( $_[0], 'a', items(), body()->where( $E->eq( 'tenant_id', 10 ) ) ), 'b', items() )->select( 'id', 'a.name', 'b.name' ) } ),
              $MISSING, "$first: a filter on the tenant column binds nothing"
              if $first ne 'with_recursive_cte';
        }

        # Quantified subqueries, wherever they stand. SQLite has none.
        my $quantified = $adapter->supports('quantified_comparison');
        my $names = sub { return $E->compare_any( 'eq', 'name', items(@_), $Q->new->select('name') ) };
        for my $outer ( [ items => items() ], [ labels => labels() ] ) {
            last unless $quantified;
            is $read->( $outer->[1], sub { $_[0]->select('id')->where( $E->all( $names->(10), $names->() ) ) } ), $MISSING, "$outer->[0]: two quantified subqueries, one free";
            is $read->( $outer->[1], sub { $nest{with_cte}->( $_[0], 'a', items() )->select('id')->where( $names->(10) ) } ), $MISSING, "$outer->[0]: one beside a free CTE";
            is $read->( $outer->[1], sub { $nest{with_cte}->( $_[0], 'a', items(10) )->select('id')->where( $names->() ) } ), $MISSING, "$outer->[0]: a free one beside a CTE";
        }
        is $read->( items(), sub { $_[0]->select('id')->where( $names->(10) ) } ), $MISSING, 'a quantified subquery of one tenant beside an open root' if $quantified;
        is $read->( items(10), sub { $nest{with_cte}->( $_[0], 'a', items(10) )->select( 'id', 'a.name' )->where( $names->(10) ) } ), '1|a 2|b', 'and with a CTE of its tenant' if $quantified;

        # Plain operands.
        for my $case ( [ [10], [], $MISSING ], [ [], [10], $MISSING ], [ [10], [20], $MIXED ], [ [10], [10], 'a b' ], [ [], [], 'a b c d' ] ) {
            my ( $left, $right, $expected ) = @$case;
            is $read->( items(@$left), sub { $_[0]->select('name')->union( items(@$right), $Q->new->select('name') ) } ), $expected, "operands (@$left) and (@$right)";
        }
        $dbh->do("DROP TABLE $_") for qw(stl_items stl_labels);
        $dbh->disconnect;
    };
}

done_testing;
