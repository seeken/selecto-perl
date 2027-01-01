use lib 't/lib';
use TestSelecto;
use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Selecto::Domain;
use Selecto::DuckDB;
use Selecto::Engine;
use Selecto::Expression;
use Selecto::PostgreSQL;
use Selecto::SQLite;
use TestPostgreSQL;

# An order groups other orders, and owns legs through them. leg_link is the
# join table; the order that heads a group is linked to itself, and self_gap,
# which no database column stores, tells that link from the others.
my $x = 'Selecto::Expression';

sub contract {
    my $link = sub {
        my (@where) = @_;
        return {
            to          => 'legs',
            join        => 'left',
            cardinality => 'many',
            through     => {
                schema => 'leg_link',
                from   => { id => 'parent_id' },
                to     => { id => 'order_id' },
                where  => \@where,
            },
        };
    };
    my $total = sub {
        my ( $association, $function, $field, @more ) = @_;
        return {
            type     => 'integer',
            computed => {
                kind        => 'association_aggregate',
                association => $association,
                function    => $function,
                field       => $field,
                @more,
            },
        };
    };
    return {
        schema_version => 3,
        name           => 'grouped_orders',
        source         => {
            source_table => 'orders',
            rows         => 'shared',
            primary_key  => 'id',
            columns      => {
                id           => { type => 'integer' },
                leg_total    => $total->( 'group_legs', 'sum',   'amount', default => 0 ),
                leg_count    => $total->( 'group_legs', 'count', 'id' ),
                paired_total => $total->( 'paired_legs', 'sum',  'amount', default => 0 ),
                large_total  => $total->( 'large_legs', 'sum',   'amount', default => 0 ),
                own_large    => $total->( 'own_large_legs', 'sum', 'amount', default => 0 ),
                priced_total => $total->(
                    'own_legs', 'sum', 'amount',
                    default => 0,
                    where   => [ [ 'eq', 'dear_quote.id', 1 ] ],
                ),
            },
            associations => {
                group_legs  => $link->( [ 'ne', 'self_gap', 0 ] ),
                paired_legs => {
                    to => 'legs', join => 'left', cardinality => 'many', on => { id => 'order_id' },
                    where => [ [ 'gte', 'doubled', 20 ], [ 'lt', 'quote_id', [ 'this', 'id' ] ] ],
                },
                large_legs => {
                    %{ $link->( [ 'ne', 'self_gap', 0 ] ) },
                    where => [ [ 'gte', 'doubled', 20 ] ],
                },
                own_legs => {
                    to => 'legs', join => 'left', cardinality => 'many', on => { id => 'order_id' },
                },
                own_large_legs => {
                    to => 'legs', join => 'left', cardinality => 'many', on => { id => 'order_id' },
                    where => [ [ 'gte', 'doubled', 20 ] ],
                },
            },
        },
        schemas => {
            leg_link => {
                source_table => 'orders',
                rows         => 'shared',
                primary_key  => 'id',
                columns      => {
                    id        => { type => 'integer' },
                    parent_id => { type => 'integer' },
                    self_gap  => {
                        type     => 'integer',
                        computed => {
                            kind       => 'expression',
                            expression => [
                                'coalesce',
                                [ 'subtract', [ 'field', 'id' ], [ 'field', 'parent_id' ] ],
                                [ 'literal', 1 ],
                            ],
                        },
                    },
                },
            },
            legs => {
                source_table => 'legs',
                rows         => 'shared',
                primary_key  => 'id',
                columns      => {
                    id       => { type => 'integer' },
                    order_id => { type => 'integer' },
                    quote_id => { type => 'integer' },
                    amount   => { type => 'integer' },
                    doubled  => {
                        type     => 'integer',
                        computed => {
                            kind       => 'expression',
                            expression => [ 'multiply', [ 'field', 'amount' ], [ 'literal', 2 ] ],
                        },
                    },
                },
                associations => {
                    dear_quote => {
                        to => 'quotes', join => 'left', cardinality => 'one', on => { quote_id => 'id' },
                        where => [ [ 'gte', 'with_fee', 50 ] ],
                    },
                },
            },
            quotes => {
                source_table => 'quotes',
                rows         => 'shared',
                primary_key  => 'id',
                columns      => {
                    id       => { type => 'integer' },
                    price    => { type => 'integer' },
                    with_fee => {
                        type     => 'integer',
                        computed => {
                            kind       => 'expression',
                            expression => [ 'add', [ 'field', 'price' ], [ 'literal', 10 ] ],
                        },
                    },
                },
            },
        },
    };
}

sub numbers {
    my ($value) = @_;
    return [ map { numbers($_) } @$value ] if ref($value) eq 'ARRAY';
    return { map { $_ => numbers( $value->{$_} ) } keys %$value } if ref($value) eq 'HASH';
    return defined($value) ? 0 + $value : undef;
}

my %connect = (
    sqlite => sub {
        return DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } );
    },
    postgresql => sub { return TestPostgreSQL->connect },
    duckdb     => sub {
        return DBI->connect( 'dbi:DuckDB:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } );
    },
);
my %missing = (
    ( TestPostgreSQL->configured ? () : ( postgresql => 'SELECTO_PERL_TEST_POSTGRES_URL is not set' ) ),
    ( eval { require DBD::DuckDB; 1 } ? () : ( duckdb => 'DBD::DuckDB is not installed' ) ),
);
my %adapter = ( sqlite => 'Selecto::SQLite', postgresql => 'Selecto::PostgreSQL', duckdb => 'Selecto::DuckDB' );

for my $backend (qw(sqlite postgresql duckdb)) {
    subtest $backend => sub {
        plan skip_all => $missing{$backend} if $missing{$backend};
        my $dbh = $connect{$backend}->();
        $dbh->do($_) for (
            'CREATE TEMP TABLE orders (id INTEGER, parent_id INTEGER)',
            'CREATE TEMP TABLE legs (id INTEGER, order_id INTEGER, quote_id INTEGER, amount INTEGER)',
            'CREATE TEMP TABLE quotes (id INTEGER, price INTEGER)',
            'INSERT INTO orders VALUES (1, 1), (2, 1), (3, 1), (4, NULL), (5, 4)',
            'INSERT INTO legs VALUES (11, 1, 1, 100), (12, 2, 1, 10), (13, 3, 2, 5), (14, 5, 2, 7), (15, 4, NULL, 900)',
            'INSERT INTO quotes VALUES (1, 40), (2, 39)',
        );
        my $engine = Selecto::Engine->new(
            domain  => Selecto::Domain->parse( contract(), strict => 1 ),
            adapter => $adapter{$backend}->new( dbh => $dbh, temporary_relations => 1 ),
        );
        my $rows = sub {
            my ($query) = @_;
            my $result = eval { $engine->all($query) };
            diag $@ unless $result;
            return $result ? numbers( $result->{rows} ) : undef;
        };

        is_deeply $rows->( $engine->query->select( 'id', 'leg_total' )->order_by('id') ),
          [ [ 1, 15 ], [ 2, 0 ], [ 3, 0 ], [ 4, 7 ], [ 5, 0 ] ],
          'SUM leaves out the leg of the order itself';
        is_deeply $rows->( $engine->query->select( 'id', 'leg_count' )->order_by('id') ),
          [ [ 1, 2 ], [ 2, 0 ], [ 3, 0 ], [ 4, 1 ], [ 5, 0 ] ],
          'COUNT leaves it out too';
        is_deeply $rows->( $engine->query->select( 'id', 'paired_total' )->order_by('id') ),
          [ [ 1, 0 ], [ 2, 10 ], [ 3, 0 ], [ 4, 0 ], [ 5, 0 ] ],
          'a computed column stands beside a comparison with the owner';
        is_deeply $rows->( $engine->query->select( 'id', 'large_total' )->order_by('id') ),
          [ [ 1, 10 ], [ 2, 0 ], [ 3, 0 ], [ 4, 0 ], [ 5, 0 ] ],
          'computed columns of the join table and of its target work together';
        is_deeply $rows->( $engine->query->select( 'id', 'own_large' )->order_by('id') ),
          [ [ 1, 100 ], [ 2, 10 ], [ 3, 0 ], [ 4, 900 ], [ 5, 0 ] ],
          'an aggregate over a direct association reads a computed column in where';
        is_deeply $rows->( $engine->query->select( 'id', 'priced_total' )->order_by('id') ),
          [ [ 1, 100 ], [ 2, 10 ], [ 3, 0 ], [ 4, 0 ], [ 5, 0 ] ],
          'so does a join inside the aggregate';
        is_deeply $rows->( $engine->query->select( $x->sum('leg_total'), $x->sum('leg_count') ) ),
          [ [ 22, 3 ] ], 'totals over all orders agree';
        is_deeply $rows->( $engine->query->select('id')->where( $x->gt( 'leg_total', 0 ) )->order_by('id') ),
          [ [1], [4] ], 'the total can be filtered';

        is_deeply $rows->( $engine->query->select( 'id', 'group_legs.id' )->order_by('id')->order_by('group_legs.id') ),
          [ [ 1, 12 ], [ 1, 13 ], [ 2, undef ], [ 3, undef ], [ 4, 14 ], [ 5, undef ] ],
          'a join reaches the same legs';
        # DuckDB refuses a collection with an order, so the test sorts there.
        my @order = $backend eq 'duckdb' ? () : ( order_by => [ [ 'id', 'asc' ] ], limit => 10 );
        my $collected = $rows->(
            $engine->query->select( 'id', $x->related_collection( 'group_legs', ['id'], @order )->as('legs') )
              ->order_by('id')
        );
        if ( !@order ) {
            $_->[1] = [ sort { $a->{id} <=> $b->{id} } @{ $_->[1] } ] for @{ $collected // [] };
        }
        is_deeply $collected,
          [ [ 1, [ { id => 12 }, { id => 13 } ] ], [ 2, [] ], [ 3, [] ], [ 4, [ { id => 14 } ] ], [ 5, [] ] ],
          'a collection holds the same legs';
        is_deeply $rows->(
            $engine->query->select('id')->where( $x->from_filter_ast( [ 'exists', 'group_legs' ] ) )->order_by('id')
          ),
          [ [1], [4] ], 'EXISTS finds the orders that have such a leg';
        is_deeply $rows->(
            $engine->query->select('id')
              ->where( $x->from_filter_ast( [ 'exists', 'group_legs', [ 'gte', 'amount', 100 ] ] ) )
          ),
          [], 'EXISTS does not see the leg of the order itself';
        $dbh->disconnect;
    };
}

# The SQL for PostgreSQL needs no server: no path may name the computed column
# as if the table stored it.
{
    my $engine = Selecto::Engine->new(
        domain  => Selecto::Domain->parse( contract(), strict => 1 ),
        adapter => Selecto::PostgreSQL->new( dbh => TestSelecto::DBH->new ),
    );
    my %query = (
        sum        => $engine->query->select('leg_total'),
        count      => $engine->query->select('leg_count'),
        join       => $engine->query->select( 'id', 'group_legs.id' ),
        collection => $engine->query->select( $x->related_collection( 'group_legs', ['id'], order_by => [ [ 'id', 'asc' ] ], limit => 5 )->as('legs') ),
        exists     => $engine->query->select('id')->where( $x->from_filter_ast( [ 'exists', 'group_legs' ] ) ),
    );
    for my $name ( sort keys %query ) {
        my $compiled = eval { $engine->compile( $query{$name} ) };
        ok $compiled, "$name compiles for PostgreSQL" or diag $@;
        next unless $compiled;
        unlike $compiled->{sql}, qr/self_gap/, "$name names no computed column";
        like $compiled->{sql}, qr/COALESCE/i, "$name writes its expression";
    }
}

done_testing;
