use 5.034;
use strict;
use warnings;
use Test::More;
use DBI          ();
use Scalar::Util qw(blessed);
use lib 't/lib';
use Selecto;
use Selecto::API::EngineHandler ();
use Selecto::Domain;
use Selecto::Engine;
use Selecto::Expression;
use Selecto::Query;
use Selecto::RowRevision ();
use TestSelecto;

# SQL shape, refusals and governance of docs/query-features.md. The rows are
# in query_features_live.t and query_features_catalog_live.t.

my $E = 'Selecto::Expression';

sub code_of {
    my ($code) = @_;
    return 'ok' if eval { $code->(); 1 };
    my $error = $@;
    return blessed($error) && $error->isa('Selecto::Error') ? $error->code : "died: $error";
}
sub message_of {
    my ($code) = @_;
    return eval { $code->(); 1 } ? 'ok' : ref($@) ? $@->message : $@;
}
sub adapter {
    my ($name) = @_;
    return Selecto->adapter( $name => ( dbh => TestSelecto::DBH->new ) );
}

my %orders = (
    id => 'integer', tenant_id => 'integer', status => 'string', total => 'decimal', ref => 'uuid',
    placed => 'utc_datetime', seen => 'epoch_datetime', local_at => 'naive_datetime', day => 'date',
    open => 'boolean', doc => 'jsonb',
);
my $lines = {
    table => 'lines', fields => { id => 'integer', order_id => 'integer', sku => 'string', price => 'decimal' },
    owner_key => 'id', related_key => 'order_id', cardinality => 'many', target_primary_key => 'id',
};
my $orders = Selecto::Domain->new( name => 'orders', table => 'orders', fields => \%orders,
    associations => { lines => $lines } );
my $people = Selecto::Domain->new( name => 'people', table => 'people',
    fields => { id => 'integer', name => 'string', score => 'decimal', born => 'date',
        joined => 'utc_datetime', seen => 'epoch_datetime', key => 'uuid', profile => 'json' } );
my $pg     = adapter('postgresql');
my $engine = Selecto::Engine->new( domain => $orders, adapter => $pg );
my $other  = Selecto::Engine->new( domain => $people, adapter => $pg );

sub sql {
    my ($query) = @_;
    my $statement = $engine->compile($query);
    return $statement->sql . ' [' . join( ',', @{ $statement->params } ) . ']';
}
sub from   { return $engine->query->select(@_) }
sub person { return $other->query->select(@_) }

subtest 'set operations across domains' => sub {
    my $left  = from(qw(id status))->where( $E->eq( 'status', 'open' ) );
    my $right = person(qw(id name))->where( $E->eq( 'name', 'Ann' ) );
    is( sql( $left->union( $people, $right )->order_by('id')->limit(5) ),
        'SELECT s0.id, s0.status FROM orders AS s0 WHERE s0.status = $1 UNION '
          . 'SELECT s0.id, s0."name" FROM people AS s0 WHERE s0."name" = $2 ORDER BY 1 ASC LIMIT 5 [open,Ann]',
        'each operand compiles on its own domain' );
    is( sql( $left->union_all( sub { $right } ) ), sql( $left->union( $people, $right, all => 1 ) ),
        'a callback and union_all say the same' );
    like( sql( $left->intersect( $people, $right, all => 1 ) ), qr/ INTERSECT ALL /, 'INTERSECT ALL' );
    like( sql( $left->except( $people, $right, all => 1 ) ),    qr/ EXCEPT ALL /,    'EXCEPT ALL' );
    like( sql( from('id')->except( $people, person('id')->union( $orders, from('id') ) ) ),
        qr/EXCEPT SELECT \* FROM \(SELECT s0\.id FROM people AS s0 UNION SELECT s0\.id FROM orders AS s0\) AS __selecto_set_right_1/,
        'a nested operand keeps its grouping and its domains' );

    # A CTE of one operand must not hide another operand's table.
    my $named = person('id')->with_cte( 'orders', $people, person('id') );
    like( sql( from('id')->union( $people, $named ) ),
        qr/\ASELECT s0\.id FROM orders AS s0 UNION SELECT \* FROM \(WITH .*\) AS __selecto_set_right_1 /,
        'the WITH clause of a right operand stays inside it' );
    like( sql( from('id')->with_cte( 'people', $orders, from('id') )->union( $people, person('id') ) ),
        qr/\ASELECT \* FROM \(WITH .*\) AS __selecto_set_left_1 UNION SELECT s0\.id FROM people AS s0 /,
        'the WITH clause of the first operand stays inside it' );

    is( code_of( sub { $engine->compile( $left->union( $people, person('id') ) ) } ), 'invalid_query', 'unequal widths' );
    for my $case (
        [ 'status', 'id' ], [ 'id', 'name' ], [ 'day', 'joined' ], [ 'ref', 'name' ], [ 'open', 'id' ],
        [ 'local_at', 'joined' ], [ 'doc', 'name' ],
        [ $E->count, 'name' ], [ $E->min('placed'), 'name' ], [ $E->cast( 'id', 'string' ), 'id' ] )
    {
        my ( $mine, $theirs ) = @$case;
        my $query = from($mine)->union( $people, person($theirs) );
        is( message_of( sub { $engine->compile($query) } ),
            'set operation operands must select compatible types',
            ( ref($mine) ? $mine->kind : $mine ) . " with $theirs is refused" );
    }
    for my $case ( [ 'total', 'id' ], [ 'ref', 'key' ], [ 'placed', 'seen' ], [ 'doc', 'profile' ],
        [ $E->cast( 'id', 'string' ), 'name' ], [ $E->max('day'), 'born' ], [ $E->date_trunc( 'day', 'placed' ), 'joined' ] )
    {
        my ( $mine, $theirs ) = @$case;
        is( code_of( sub { $engine->compile( from($mine)->union( $people, person($theirs) ) ) } ), 'ok',
            ( ref($mine) ? $mine->kind : $mine ) . " with $theirs" );
    }
    is( code_of( sub { $left->union($people) } ), 'invalid_query', 'a domain needs its query' );
    is( code_of( sub { $left->union( sub { 'SELECT 1' } ) } ), 'invalid_query', 'a callback returns a configured query' );
    is( code_of( sub { $left->union( sub { Selecto::Query->new->select('id') } ) } ), 'invalid_query',
        'a callback query without an engine is refused' );
    is( code_of( sub { $left->union( $people, $right, raw => 1 ) } ), 'invalid_query', 'unknown options' );
    is( code_of( sub { $left->union( $people, $right->order_by('id') ) } ), 'invalid_query', 'an ordered operand' );
    is( code_of( sub { $left->union( $people, $right->limit(1) ) } ), 'invalid_query', 'a limited operand' );
    is( code_of( sub { $left->union($right) } ), 'mixed_query_domains',
        'the one-argument form still takes only this domain' );
    for my $name (qw(sqlite)) {
        is( code_of( sub { adapter($name)->compile( $orders, from('id')->$_( $people, person('id'), all => 1 ) ) } ),
            'unsupported_feature', "$name refuses \U$_\E ALL" )
          for qw(intersect except);
    }
};

subtest 'date_trunc' => sub {
    my $hour = $E->date_trunc( 'hour', 'placed', timezone => 'America/Denver' );
    is( sql( from( $hour->as('h'), $E->count->as('n') )->where( $E->gt( $hour, '2026-01-01 05:00' ) )
              ->group_by($hour)->order_by($hour) ),
        q{SELECT DATE_TRUNC('hour', s0.placed, $1) AS h, COUNT(*) AS n FROM orders AS s0 }
          . q{WHERE DATE_TRUNC('hour', s0.placed, $1) > (CAST($2 AS TIMESTAMP) AT TIME ZONE $3) }
          . q{GROUP BY DATE_TRUNC('hour', s0.placed, $1) ORDER BY DATE_TRUNC('hour', s0.placed, $1) ASC}
          . ' [America/Denver,2026-01-01 05:00,America/Denver]',
        'a literal is read in the zone that truncates; repeated expressions share their parameter' );
    like( sql( from( $E->date_trunc( 'day', 'placed' )->as('d') )->use_timezone('Asia/Tokyo') ),
        qr/DATE_TRUNC\('day', s0\.placed, \$1\) AS d .*\[Asia\/Tokyo\]/, 'no zone means the zone of the read' );
    like( sql( from( $E->date_trunc( 'week', 'seen' )->as('w') ) ),
        qr/DATE_TRUNC\('week', TO_TIMESTAMP\(s0\.seen\), \$1\)/, 'epoch fields are instants' );
    is( sql( from( $E->date_trunc( 'year', 'local_at' )->as('a'), $E->date_trunc( 'month', 'day' )->as('b') ) ),
        q{SELECT DATE_TRUNC('year', s0.local_at) AS a, DATE_TRUNC('month', CAST(s0."day" AS TIMESTAMP)) AS b }
          . 'FROM orders AS s0 []', 'naive timestamps and dates take no zone' );
    for my $case (
        [ 'an unknown unit',       sub { $E->date_trunc( 'decade', 'placed' ) } ],
        [ 'an SQL unit',           sub { $E->date_trunc( q{day', now()) --}, 'placed' ) } ],
        [ 'an unknown zone',       sub { $E->date_trunc( 'day', 'placed', timezone => 'Mars/Base' ) } ],
        [ 'an unknown option',     sub { $E->date_trunc( 'day', 'placed', zone => 'UTC' ) } ],
        [ 'a text field',          sub { $engine->compile( from( $E->date_trunc( 'day', 'status' ) ) ) } ],
        [ 'a literal',             sub { $engine->compile( from( $E->date_trunc( 'day', $E->literal('2026-01-01') ) ) ) } ],
        [ 'a zone on a naive field', sub { $engine->compile( from( $E->date_trunc( 'day', 'local_at', timezone => 'UTC' ) ) ) } ],
        [ 'a zone on a date',      sub { $engine->compile( from( $E->date_trunc( 'week', 'day', timezone => 'UTC' ) ) ) } ],
        [ 'an hour of a date',     sub { $engine->compile( from( $E->date_trunc( 'hour', 'day' ) ) ) } ],
        [ 'an instant against a date', sub { $engine->compile( from('id')->where(
              $E->eq( $E->date_trunc( 'day', 'placed' ), $E->field('day') ) ) ) } ],
      )
    {
        is( code_of( $case->[1] ), 'invalid_query', "$case->[0] is refused" );
    }
    is( code_of( sub { adapter('sqlite')->compile( $orders, from( $E->date_trunc( 'day', 'placed' ) ) ) } ),
        'unsupported_feature', 'SQLite has no timestamp type to return' );
};

subtest 'statistics' => sub {
    is( sql( from( $E->stddev('total')->as('a'), $E->variance('total')->as('b'),
                $E->stddev_pop('total')->as('c'), $E->var_pop('total')->as('d') ) ),
        'SELECT STDDEV_SAMP(s0.total) AS a, VAR_SAMP(s0.total) AS b, STDDEV_POP(s0.total) AS c, '
          . 'VAR_POP(s0.total) AS d FROM orders AS s0 []', 'the short names are the sample forms' );
    like( sql( from( 'id', $E->window( 'stddev', ['total'], partition_by => ['status'] )->as('w') ) ),
        qr/STDDEV_SAMP\(s0\.total\) OVER \(PARTITION BY s0\.status\) AS w/, 'as a window function' );
    is( code_of( sub { $engine->compile( from( $E->window( 'var_pop', [ 'total', 'id' ] )->as('w') ) ) } ),
        'invalid_query', 'one argument only' );
    is( code_of( sub { adapter('sqlite')->compile( $orders, from( $E->stddev('total') ) ) } ),
        'unsupported_feature', 'SQLite refuses' );
};

subtest 'quantified comparisons' => sub {
    my %sign = ( eq => '=', ne => '<>', gt => '>', gte => '>=', lt => '<', lte => '<=' );
    like( sql( from('id')->where( $E->compare_any( $_, 'total', $people, person('score') ) ) ),
        qr/ WHERE s0\.total \Q$sign{$_}\E ANY \(SELECT s0\.score FROM people AS s0\)/, $_ )
      for sort keys %sign;
    is( sql( from('id')->where( $E->all(
                $E->eq( 'status', 'x' ),
                $E->compare_all( 'gt', 'total', sub { person('score')->where( $E->eq( 'name', 'y' ) ) } ),
                $E->eq( 'id', 3 ) ) ) ),
        'SELECT s0.id FROM orders AS s0 WHERE (s0.status = $1) AND (s0.total > ALL (SELECT s0.score FROM people AS s0 '
          . 'WHERE s0."name" = $2)) AND (s0.id = $3) [x,y,3]', 'parameters keep the order of the text' );
    like( sql( from('id')->where( $E->compare_all( 'gt', 'placed', $people, person( $E->max('joined') ) ) )
              ->use_timezone('Asia/Tokyo') ),
        qr/ WHERE s0\.placed > ALL \(SELECT MAX\(s0\.joined\) FROM people AS s0\) \[\]/,
        'instants compare as instants, not as local text' );
    my @flags = map { $E->compare_any( 'eq', 'id', $people, person('id')->where( $E->eq( 'name', $_ ) ) ) } qw(p q);
    like( sql( from( $E->count->as('n') )->group_by(@flags) ),
        qr/ GROUP BY .*s0\."name" = \$1\), .*s0\."name" = \$2\) \[p,q\]/,
        'two comparisons that differ only in their subqueries stay two' );

    my $fails = sub {
        my ( $label, $expected, $build ) = @_;
        is( code_of( sub { $engine->compile( from('id')->where( $build->() ) ) } ), $expected, $label );
    };
    $fails->( 'an unknown operator', 'invalid_query', sub { $E->compare_any( '=', 'id', $people, person('id') ) } );
    $fails->( 'two columns', 'invalid_query', sub { $E->compare_any( 'eq', 'id', $people, person(qw(id score)) ) } );
    $fails->( 'no column',   'invalid_query', sub { $E->compare_any( 'eq', 'id', $people, $other->query ) } );
    $fails->( 'unlike types', 'invalid_query', sub { $E->compare_any( 'eq', 'id', $people, person('name') ) } );
    $fails->( 'an instant with a date', 'invalid_query', sub { $E->compare_any( 'eq', 'placed', $people, person('born') ) } );
    $fails->( 'raw SQL', 'invalid_query', sub { $E->compare_any( 'eq', 'id', 'SELECT 1' ) } );
    $fails->( 'a domain without a query', 'invalid_query', sub { $E->compare_any( 'eq', 'id', $people ) } );
    $fails->( 'a field outside the subquery domain', 'unknown_field',
        sub { $E->compare_any( 'eq', 'id', $people, person('id')->where( $E->eq( 'status', 'x' ) ) ) } );
    is( code_of( sub { adapter('sqlite')->compile( $orders,
                from('id')->where( $E->compare_any( 'eq', 'id', $people, person('id') ) ) ) } ),
        'unsupported_feature', 'SQLite refuses' );
    is( code_of( sub { $orders->with_required_predicate( $E->compare_any( 'eq', 'id', $people, person('id') ) ) } ),
        'invalid_domain', 'a domain cannot require a subquery' );
    is_deeply( [ $E->field_references( $E->compare_any( 'eq', 'id', $people, person('score') ) ) ], ['id'],
        'field references name this domain\'s field, not the subquery\'s' );
    is( code_of( sub { $E->validate_references( $orders, $E->compare_any( 'eq', 'id', $people, person('id') ), public => 1 ) } ),
        'invalid_query', 'public filter checks refuse a subquery they cannot check' );
};

subtest 'json_exists' => sub {
    is( sql( from('id')->where( $E->json_exists( 'doc', [ 'a', 0 ] ) ) ),
        'SELECT s0.id FROM orders AS s0 WHERE JSONB_EXTRACT_PATH(CAST(s0.doc AS JSONB), $1, $2) IS NOT NULL [a,0]',
        'the path is bound' );
    is_deeply( [ $E->field_references( $E->json_exists( 'doc', ['a'] ) ) ], ['doc'], 'it reports its field' );
    my $fails = sub {
        my ( $label, $field, $path, $expected ) = @_;
        is( code_of( sub { $engine->compile( from('id')->where( $E->json_exists( $field, $path ) ) ) } ),
            $expected, $label );
    };
    $fails->( 'no segments',            'doc',    [],             'invalid_value_expression' );
    $fails->( 'a path as text',         'doc',    '$.a',          'invalid_value_expression' );
    $fails->( 'path syntax in a segment', 'doc',  ['a.b'],        'invalid_value_expression' );
    $fails->( 'a quote in a segment',   'doc',    [q{a" ? (@)}],  'invalid_value_expression' );
    $fails->( 'a field that is not JSON', 'status', ['a'],        'invalid_query' );
    $fails->( 'an unknown field',       'nope',   ['a'],          'unknown_field' );
};

subtest 'uncorrelated lateral joins' => sub {
    my $count = person( $E->count->as('n') )->where( $E->eq( 'name', 'y' ) );
    my $join  = sub {
        return sql( from( 'id', $E->field('c.n')->as('n') )->where( $E->eq( 'id', 1 ) )
              ->lateral_join( 'c', $people, $count, @_ ) );
    };
    my $child = '(SELECT COUNT(*) AS n FROM people AS l_c WHERE l_c."name" = $1) AS c (n)';
    is( $join->(), "SELECT s0.id, c.n AS n FROM orders AS s0 LEFT JOIN LATERAL $child ON TRUE WHERE s0.id = \$2 [y,1]",
        'left' );
    like( $join->( type => 'inner' ), qr/ INNER JOIN LATERAL \Q$child\E ON TRUE /, 'inner' );
    like( $join->( type => 'cross' ), qr/ CROSS JOIN LATERAL \Q$child\E WHERE /,   'cross' );
    is( code_of( sub { $join->( correlations => {} ) } ), 'invalid_query',
        'correlations given but empty are still a mistake' );
    is( message_of( sub { $engine->compile( from('id')->lateral_join( 'c', $orders, from('id')->union( from('id') ),
                    correlations => { id => 'id' } ) ) } ),
        'a correlated lateral query cannot contain set operations', 'an operand is never dropped' );
};

subtest 'related_values' => sub {
    is( sql( from( $E->related_values( 'lines', 'sku', order_by => [ [ 'id', 'desc' ] ] )->as('v') ) ) =~ s/\s+/ /gr,
        sql( from( $E->related_collection( 'lines', ['sku'], order_by => [ [ 'id', 'desc' ] ] )->as('v') ) )
          =~ s/JSON_BUILD_OBJECT\('sku', ([^()]+)\)/$1/r =~ s/\s+/ /gr,
        'the SQL of a collection, with the value in place of the record' );
    is_deeply( [ $E->field_references( $E->related_values( 'lines', 'sku', filters => [ [ 'price', 1 ] ] ) ) ],
        [ 'lines.sku', 'lines.price' ], 'it reports its fields' );
    is( code_of( sub { $E->related_values( 'lines', ['sku'] ) } ), 'invalid_query', 'one scalar field only' );
    is( code_of( sub { $E->related_values( 'lines', 'sku', aggregate => {} ) } ), 'invalid_query', 'no aggregate' );
    is( code_of( sub { $engine->compile( from( $E->related_values( 'lines', 'nope' )->as('v') ) ) } ),
        code_of( sub { $engine->compile( from( $E->related_collection( 'lines', ['nope'] )->as('v') ) ) } ),
        'an unknown field is refused as in a collection' );
};

subtest 'typed helpers build the value AST' => sub {
    my $same = sub {
        my ( $label, $helper, $ast ) = @_;
        is_deeply( $helper, $E->value($ast), $label );
    };
    $same->( 'coalesce', $E->coalesce( 'status', $E->literal('none') ), [ 'coalesce', [ 'field', 'status' ], [ 'literal', 'none' ] ] );
    $same->( 'cast',      $E->cast( 'id', 'string' ), [ 'cast', [ 'field', 'id' ], 'string' ] );
    $same->( 'json_text', $E->json_text( 'doc', [qw(a b)] ), [ 'json_text', 'doc', [qw(a b)] ] );
    $same->( 'case', $E->case( [ $E->gt( 'id', 5 ), 'status' ], [ [ 'is_null', 'total' ], $E->literal('x') ], else => $E->literal('y') ),
        [ 'case', [ [ 'gt', 'id', 5 ], [ 'field', 'status' ] ], [ [ 'is_null', 'total' ], [ 'literal', 'x' ] ], [ 'else', [ 'literal', 'y' ] ] ] );
    $same->( $_, $E->$_( 'id', $E->add( 'id', $E->literal(1) ) ),
        [ $_, [ 'field', 'id' ], [ 'add', [ 'field', 'id' ], [ 'literal', 1 ] ] ] )
      for qw(add subtract multiply divide);
    like( sql( from( $E->nullif( 'status', $E->literal('x') )->as('v') ) ),
        qr/\(CASE WHEN s0\.status <> \$1 THEN s0\.status END\) AS v/, 'nullif is a CASE' );
    is( code_of( sub { $E->nullif( $E->literal(1), 'id' ) } ), 'invalid_value_expression', 'nullif of a literal' );
    is( code_of( sub { $E->case( else => 'id' ) } ), 'invalid_value_expression', 'case without a branch' );
    is( code_of( sub { $E->case( [ $E->compare_any( 'eq', 'id', $people, person('id') ), 'id' ] ) } ),
        'invalid_value_expression', 'a subquery is not a case condition' );
    is( code_of( sub { $E->coalesce( 'id', $E->count ) } ), 'invalid_value_expression', 'an aggregate is not a value operand' );
    is( code_of( sub { $E->cast( 'id', 'regclass' ) } ), 'invalid_value_expression', 'cast keeps its closed type list' );
};

subtest 'governance of operands and subqueries' => sub {
    my $tenant_domain = sub {
        my ($name) = @_;
        return Selecto::Domain->new( name => $name, table => $name, tenant_field => 'tenant_id',
            fields => { id => 'integer', tenant_id => 'integer', note => 'string' } );
    };
    my ( $mine, $theirs ) = map { $tenant_domain->($_) } qw(invoices credits);
    my $scoped = sub {
        my ( $domain, $tenant, %options ) = @_;
        return Selecto::Engine->new( domain => $domain, adapter => $pg, %options,
            ( defined($tenant) ? ( scope => { tenant => $tenant } ) : () ) );
    };
    my %use = (
        'set operand' => sub { my ( $root, @source ) = @_; $root->query->select('id')->union(@source) },
        'quantified subquery' => sub { my ( $root, @source ) = @_;
            $root->query->select('id')->where( $E->compare_any( 'eq', 'id', @source ) ) },
        'set operand in a CTE' => sub { my ( $root, @source ) = @_;
            $root->query->select('id')->with_cte( 'c', $root->read_domain, $root->query->select('id')->union(@source) ) },
        'quantified subquery in a set operand' => sub { my ( $root, @source ) = @_;
            $root->query->select('id')->union( $root->query->select('id')
                  ->where( $E->compare_any( 'eq', 'id', @source ) ) ) },
        'quantified subquery in a CTE' => sub { my ( $root, @source ) = @_;
            $root->query->select('id')->with_cte( 'c', $root->read_domain,
                $root->query->select('id')->where( $E->compare_any( 'eq', 'id', @source ) ) ) },
        'quantified subquery in a selection' => sub { my ( $root, @source ) = @_;
            $root->query->select( $E->not( $E->compare_any( 'eq', 'id', @source ) )->as('x') ) },
        'an order' => sub { my ( $root, @source ) = @_;
            $root->query->select('id')->order_by( $E->compare_any( 'eq', 'id', @source ) ) },
        'a group' => sub { my ( $root, @source ) = @_;
            $root->query->select( $E->count('id')->as('n') )->group_by( $E->compare_any( 'eq', 'id', @source ) ) },
    );
    for my $name ( sort keys %use ) {
        my $build = $use{$name};
        my $root  = $scoped->( $mine, 7 );
        my $same  = $scoped->( $theirs, 7 )->query->select('id');
        my $compile = sub {
            my ( $on, @source ) = @_;
            return $on->compile( $build->( $on, @source ) );
        };
        my $bound = eval { $compile->( $root, sub { $same } ) };
        ok( $bound, "$name: an operand of the same tenant compiles" ) or diag ref($@) ? $@->message : $@;
        my ($credits) = ( $bound ? $bound->sql : '' ) =~ /(FROM credits AS s0 WHERE [^)]*)/;
        like( $credits // '', qr/tenant_id = \$\d+/, "$name: it reads only that tenant" );
        ok( !( grep { $_ ne '7' } @{ $bound->params } ), "$name: with the engine's tenant" ) if $bound;
        isnt( code_of( sub { $compile->( $root, sub { $scoped->( $theirs, 8 )->query->select('id') } ) } ), 'ok',
            "$name: another tenant's query is refused" );
        isnt( code_of( sub { $compile->( $root, sub { $scoped->($theirs)->query->select('id') } ) } ), 'ok',
            "$name: an unscoped engine's query is refused" );
        my @bare = ( $theirs, Selecto::Query->new->select('id') );
        like( message_of( sub { $compile->( $root, @bare ) } ),
            qr/domain credits is not limited on its tenant field.*Limit it on/,
            "$name: a query without a tenant is refused, and the error names its domain" );
        my ( $seven, $eight ) =
          map { $theirs->with_required_predicate( $E->eq( 'tenant_id', $_ ) ) } 7, 8;
        is( code_of( sub { $compile->( $root, $seven, $bare[1] ) } ), 'ok',
            "$name: a domain that requires the same tenant is accepted" );
        is( code_of( sub { $compile->( $root, $eight, $bare[1] ) } ), 'mixed_tenant_scopes',
            "$name: one that requires another is refused" );
        my $demanding = $scoped->( Selecto::Domain->new( name => 'invoices', table => 'invoices',
                tenant_field => 'tenant_id', tenant_required => 1,
                fields => { id => 'integer', tenant_id => 'integer' } ), 7 );
        is( code_of( sub { $compile->( $demanding, $people, Selecto::Query->new->select('id') ) } ),
            'mixed_tenant_scopes', "$name: but not where the domain requires a tenant" );

        # An engine carries the same tenant, whatever its domain calls the field.
        my $accounts = Selecto::Domain->new( name => 'ledgers', table => 'ledgers', tenant_field => 'account_id',
            fields => { id => 'integer', account_id => 'integer' } );
        my %engines = ( 7 => 'ok', 8 => 'mixed_tenant_scopes' );
        for my $tenant ( sort keys %engines ) {
            my $of = $scoped->( $accounts, $tenant );
            is( code_of( sub { $compile->( $root, $of->read_domain, $of->query->select('id') ) } ),
                $engines{$tenant}, "$name: an engine of account $tenant under tenant 7" );
        }
        my $ledger = $scoped->( $accounts, 7 );
        like( $compile->( $root, $ledger->read_domain, $ledger->query->select('id') )->sql,
            qr/FROM ledgers AS \w+ WHERE [^)]*account_id = \$\d/, "$name: and it reads that account only" );

        # A root limited only by a required predicate is limited all the same,
        # and the tenant field of the nested domain may have another name.
        my $required = $scoped->( $mine->with_required_predicate( $E->eq( 'tenant_id', 7 ) ) );
        my $renamed  = Selecto::Domain->new( name => 'ledgers', table => 'ledgers', tenant_field => 'account_id',
            fields => { id => 'integer', account_id => 'integer' } );
        my %want = ( 7 => 'ok', 8 => 'mixed_tenant_scopes' );
        for my $tenant ( sort keys %want ) {
            is( code_of( sub { $compile->( $required,
                        $renamed->with_required_predicate( $E->eq( 'account_id', $tenant ) ), $bare[1] ) } ),
                $want{$tenant}, "$name: account $tenant under a required tenant 7" );
        }
        is( code_of( sub { $compile->( $required, $renamed, $bare[1] ) } ), 'missing_tenant_scope',
            "$name: no account under a required tenant 7" );

        # Nothing says that the two have one tenant. The parts of a union stand beside nothing.
        is( code_of( sub { $compile->( $scoped->($mine), @bare ) } ),
            $name =~ /group|order|quantified/ ? 'missing_tenant_scope' : 'ok',
            "$name: beside a query without a tenant" );

        my $policy = $people->with_required_predicate( $E->eq( 'name', 'visible' ) );
        my $open   = $scoped->($orders);
        my $hidden = eval { $compile->( $open, $policy, Selecto::Query->new->select('id') ) };
        like( $hidden ? $hidden->sql : '', qr/FROM people AS s0 WHERE s0\."name" = \$\d/,
            "$name: the operand keeps its own required filter" ) or diag ref($@) ? $@->message : $@;

        my $strict = $scoped->( $orders, undef, mode => 'strict' );
        is( code_of( sub { $compile->( $strict, $people, Selecto::Query->new->select('id') ) } ),
            'ad_hoc_source_forbidden', "$name: strict mode refuses it" );
    }
    my $strict = $scoped->( $people, undef, mode => 'strict' )->query->select('id');
    is( code_of( sub { from('id')->union( sub { $strict } ) } ), 'ad_hoc_source_forbidden',
        'a strict query does not become an operand of a permissive one' );
    is( code_of( sub { from('id')->where( $E->compare_any( 'eq', 'id', sub { $strict } ) ) } ), 'ad_hoc_source_forbidden',
        'nor a quantified subquery' );

    # A callback gets the engine of the query it is added to, as in with_cte.
    my $owner = $scoped->( $people, undef );
    my @given;
    my $callback = sub { push @given, @_; return $owner->query->select('id') };
    my $matches = $owner->query->select('id')->where(
        $E->any( $E->not( $E->compare_any( 'eq', 'id', $callback ) ), $E->compare_all( 'gt', 'id', $callback ) ) );
    is_deeply( [ map { $_ == $owner ? 'owner' : $_ } @given ], [qw(owner owner)], 'a quantified callback gets the engine' );
    like( $owner->compile($matches)->sql, qr/NOT .*= ANY .* OR .*> ALL /, 'and its query is the subquery' );
    my $direct = Selecto::Query->new->select('id')->union( $people, Selecto::Query->new->select('id') );
    is( code_of( sub { $scoped->( $orders, undef, mode => 'strict' )->compile($direct) } ), 'ad_hoc_source_forbidden',
        'a query built away from the engine is checked when it compiles' );
    # Inside a source query that has no engine, only the compiler knows whose
    # scope the subquery must match.
    my $seven = $scoped->( $mine, 7 );
    my $loose = Selecto::Query->new->select('id')->where( $E->compare_any( 'eq', 'id',
            sub { $scoped->( $theirs, 8 )->query->select('id') } ) );
    is( code_of( sub { $seven->compile( $seven->query->select('id')->with_cte( 'c',
                    $mine->with_required_predicate( $E->eq( 'tenant_id', 7 ) ), $loose ) ) } ),
        'mixed_tenant_scopes', 'another tenant is refused below a query without an engine' );
    # A shared table has no tenant to compare; its engine's policy still counts.
    for my $case ( [ 7, 'ok' ], [ 8, 'mixed_tenant_scopes' ] ) {
        my $shared = Selecto::Query->new->select('id')->where( $E->compare_any( 'eq', 'id',
                sub { $scoped->( $people, $case->[0] )->query->select('id') } ) );
        is( code_of( sub { $seven->compile( $seven->query->select('id')->with_cte( 'c', $people, $shared ) ) } ),
            $case->[1], "an engine of tenant $case->[0] on a shared table below a query without an engine" );
    }

    # A shared table between the two does not lose the outer tenant.
    for my $root ( $seven, $scoped->( $mine->with_required_predicate( $E->eq( 'tenant_id', 7 ) ) ) ) {
        my $through = sub { Selecto::Query->new->select('id')->where( $E->compare_any( 'eq', 'id', $_[0],
                    Selecto::Query->new->select('id') ) ) };
        my $nest = sub { $root->compile( $root->query->select('id')->with_cte( 'c', $people, $through->( $_[0] ) ) ) };
        is( code_of( sub { $nest->($theirs) } ), 'missing_tenant_scope', 'two levels down without a tenant' );
        is( code_of( sub { $nest->( $theirs->with_required_predicate( $E->eq( 'tenant_id', 8 ) ) ) } ),
            'mixed_tenant_scopes', 'two levels down with another tenant' );
        is( code_of( sub { $nest->( $theirs->with_required_predicate( $E->eq( 'tenant_id', 7 ) ) ) } ),
            'ok', 'two levels down with the same tenant' );
    }
    my $same = $seven->compile( $seven->query->select('id')->union( Selecto::Query->new->select('id') ) );
    is_deeply( $same->params, [ 7, 7 ], 'an operand on the same bound domain reads the same tenant' );

    # The limit may also begin below the top: here only the CTE has a tenant.
    my $open  = $scoped->($orders);
    my $bound = $mine->with_required_predicate( $E->eq( 'tenant_id', 7 ) );
    my $ids   = sub { Selecto::Query->new->select('id') };
    my $among = sub { my ( $domain, $query ) = @_; $ids->()->where( $E->compare_any( 'eq', 'id', $domain, $query ) ) };
    my %below = (
        'subqueries' => sub { $among->( $people, $among->( $_[0], $ids->() ) ) },
        'set operands' => sub { $ids->()->union( $people, $ids->()->union( $_[0], $ids->() ) ) },
    );
    for my $kind ( sort keys %below ) {
        for my $case ( [ missing_tenant_scope => $theirs ],
            [ mixed_tenant_scopes => $theirs->with_required_predicate( $E->eq( 'tenant_id', 8 ) ) ],
            [ ok => $theirs->with_required_predicate( $E->eq( 'tenant_id', 7 ) ) ] )
        {
            is( code_of( sub { $open->compile( $open->query->select('id')
                          ->with_cte( 'c', $bound, $below{$kind}->( $case->[1] ) ) ) } ),
                $case->[0], "$kind below a CTE with a tenant: $case->[0]" );
        }
    }
    is( code_of( sub { $seven->query->where( $E->compare_any( 'eq', 'id', $theirs, Selecto::Query->new->select('id') ) ) } ),
        'missing_tenant_scope', 'a subquery is refused when it is added to a query that has a tenant' );

    # A member builder's query is first seen by the compiler.
    my $declared = Selecto::Domain->parse( { schema_version => 1, name => 'Declared',
        source => { source_table => 'orders', primary_key => 'id', fields => ['id'],
            columns => { id => { type => 'integer' } }, associations => {} },
        schemas => {}, joins => {},
        query_members => { ctes => { built => { query => { kind => 'declared_callback' } } } } } );
    for my $mode (qw(permissive strict)) {
        my $host = Selecto::Engine->new( domain => $declared, adapter => $pg, mode => $mode,
            member_builders => { 'ctes:built' => sub { $_[0]->query->select('id')->where(
                $E->compare_any( 'eq', 'id', $people, Selecto::Query->new->select('id') ) ) } } );
        is( code_of( sub { $host->compile( $host->query->with_cte('built')->select('id') ) } ),
            $mode eq 'strict' ? 'ad_hoc_source_forbidden' : 'ok', "a member builder under $mode mode" );
    }
    my $limited = Selecto::Engine->new( domain => $orders, adapter => $pg,
        limits => Selecto::Limits->new( max_generated_parameters => 2 ) );
    my $many = $limited->query->select('id')->union( $people,
        Selecto::Query->new->select('id')->where( $E->in( 'id', [ 1, 2, 3 ] ) ) );
    isnt( code_of( sub { $limited->compile($many) } ), 'ok', 'operand parameters count against the budget' );
};

subtest 'the compile cache tells the new nodes apart' => sub {
    plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };
    for my $build (
        sub { $E->json_exists( 'doc', [ $_[0] ] ) },
        sub { $E->compare_any( 'eq', 'id', $people, person('id')->where( $E->eq( 'name', $_[0] ) ) ) },
        sub { $E->gt( $E->date_trunc( $_[0] eq 'a' ? 'day' : 'year', 'placed' ), '2026-01-01' ) },
      )
    {
        my @seen = map { my $value = $_; map { sql( from('id')->where( $build->($value) ) ) } 1, 2 } qw(a b);
        is( $seen[0], $seen[1], 'the same query compiles the same twice' );
        isnt( $seen[0], $seen[2], 'a different node compiles differently' );
    }
    my @unions = map { sql( from('id')->union( $_, Selecto::Query->new->select('id') ) ) } $people, $orders;
    isnt( $unions[0], $unions[1], 'an operand on another domain compiles differently' );
    isnt( sql( from( $E->stddev('total') ) ), sql( from( $E->stddev_pop('total') ) ), 'statistics differ' );
};

subtest 'public requests cannot reach the new nodes' => sub {
    my $handler = Selecto::API::EngineHandler->new( aggregate_selections => 1, filter_groups => 1 );
    my $refused = sub {
        my ( $label, $body ) = @_;
        isnt( code_of( sub { $handler->query( $engine, $body, validate_only => 1 ) } ), 'ok', $label );
        ok( !@{ $pg->dbh->prepared }, "$label: nothing was prepared" );
    };
    for my $function (qw(stddev stddev_samp stddev_pop variance var_samp var_pop date_trunc compare_any related_values)) {
        $refused->( "aggregate $function",
            { select => [ { aggregate => $function, field => 'total', alias => 'x' } ] } );
        $refused->( "filter operator $function",
            { select => ['id'], filters => [ { field => 'total', op => $function, value => 1 } ] } );
        is( code_of( sub { $E->from_filter_ast( [ $function, 'total', 1 ] ) } ), 'invalid_query',
            "the filter AST has no $function" );
        is( code_of( sub { $E->value( [ $function, [ 'field', 'total' ] ] ) } ), 'invalid_value_expression',
            "the value AST has no $function" );
    }
    $refused->( 'filter operator json_exists', { select => ['id'],
        filters => [ { field => 'doc', op => 'json_exists', value => ['a'] } ] } );
    is( code_of( sub { $E->from_filter_ast( [ 'json_exists', 'doc', ['a'] ] ) } ), 'invalid_query',
        'the filter AST has no json_exists' );
    $refused->( "a request with $_", { select => ['id'], $_ => [] } )
      for qw(union intersect except set_operations lateral_joins ctes);
};

done_testing;
