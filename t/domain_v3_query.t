use strict;
use warnings;
use Test::More;
use DBI;
use JSON::PP ();
use Selecto::Domain;
use Selecto::Engine;
use Selecto::Expression;
use Selecto::SQLite;

my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, AutoCommit => 1 } );
my $adapter = Selecto::SQLite->new( dbh => $dbh );

# Create test tables
$dbh->do('CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, site_id INTEGER, customer_id INTEGER, status TEXT, total REAL, margin REAL, ordered_on TEXT, tags_json TEXT, internal_blob TEXT)');
$dbh->do('CREATE TABLE customers (id INTEGER PRIMARY KEY, tenant_id INTEGER, site_id INTEGER, name TEXT, secret_note TEXT)');
$dbh->do('CREATE TABLE order_tags (id INTEGER PRIMARY KEY, tenant_id INTEGER, order_id INTEGER, name TEXT, live INTEGER)');
$dbh->do('CREATE TABLE order_lines (id INTEGER PRIMARY KEY, order_id INTEGER, amount REAL)');
$dbh->do('CREATE TABLE prices (product_key TEXT, org_id INTEGER, amount REAL, valid_from TEXT, valid_to TEXT)');
$dbh->do('CREATE TABLE categories (id INTEGER PRIMARY KEY, tenant_id INTEGER, parent_id INTEGER, name TEXT)');

# Seed data across 2 tenants & 2 sites
$dbh->do("INSERT INTO customers VALUES (1, 10, 1, 'Acme', 'top-secret'), (2, 10, 2, 'Beta', 's2'), (3, 20, 1, 'OtherTenant', 'no')");
$dbh->do("INSERT INTO orders VALUES
  (100, 10, 1, 1, 'open', 50.0, 12.5, '2026-03-15', '[\"vip\",\"rush\"]', 'x'),
  (101, 10, 1, 1, 'closed', 90.0, 25.0, '2026-03-20', '[\"std\"]', 'x'),
  (102, 10, 2, 2, 'open', 30.0, 5.0, '2026-03-21', '[]', 'x'),
  (200, 20, 1, 3, 'open', 999.0, 100.0, '2026-03-15', '[\"other\"]', 'x')");
$dbh->do("INSERT INTO order_tags VALUES
  (1, 10, 100, 'priority', 1),
  (2, 10, 100, 'urgent', 1),
  (3, 10, 100, 'retired', 0),
  (4, 10, 101, 'only-dead', 0),
  (5, 20, 200, 'other-live', 1)");
$dbh->do("INSERT INTO order_lines VALUES (1, 100, 20.0), (2, 100, 30.0), (3, 101, 90.0)");
$dbh->do("INSERT INTO prices VALUES ('open', 10, 100.0, '2026-01-01', '2026-03-18'), ('open', 10, 150.0, '2026-03-18', '2026-12-31')");
$dbh->do("INSERT INTO categories VALUES (1, 10, NULL, 'Root'), (2, 10, 1, 'Child'), (3, 10, 2, 'Grandchild'), (4, 20, NULL, 'OtherRoot')");

# 1. Core visibility, column flags, required_filters on to-many, derived tables, composite keys + v3_where
my $orders_domain = Selecto::Domain->parse({
    schema_version => 3,
    name => 'orders',
    source => {
        source_table => 'orders',
        primary_key => 'id',
        rows => { tenant => 'tenant_id' },
        columns => {
            id => {
                type => 'bigint',
                aggregatable => JSON::PP::false,
            },
            tenant_id => {
                type => 'bigint',
            },
            site_id => {
                type => 'bigint',
            },
            customer_id => {
                type => 'bigint',
            },
            status => {
                type => 'string',
                sortable => JSON::PP::false,
                comparators => [ 'eq', 'ne', 'in', 'not_in' ],
            },
            total => {
                type => 'decimal',
                aggregate_functions => [ 'sum', 'avg' ],
            },
            margin => {
                type => 'decimal',
                hidden => JSON::PP::true,
            },
            ordered_on => {
                type => 'date',
                groupable => JSON::PP::false,
            },
            tags_json => {
                type => 'array',
                items => 'string',
            },
            internal_blob => {
                type => 'string',
                selectable => JSON::PP::false,
            },
        },
        associations => {
            customer => {
                on          => { customer_id => 'id' },
                cardinality => 'one',
                join        => 'left',
                to          => {
                    source_table => 'customers',
                    primary_key  => 'id',
                    rows         => { tenant => 'tenant_id' },
                    columns      => {
                        id          => { type => 'bigint' },
                        tenant_id   => { type => 'bigint' },
                        name        => { type => 'string' },
                        secret_note => { type => 'string' },
                    },
                },
            },
            secret_customer => {
                to => {
                    source_table => 'customers',
                    primary_key  => 'id',
                    rows         => { tenant => 'tenant_id' },
                    columns      => {
                        id        => { type => 'bigint' },
                        tenant_id => { type => 'bigint' },
                        name      => { type => 'string' },
                    },
                },
                on => { customer_id => 'id' },
                join => 'left',
                cardinality => 'one',
                hidden => JSON::PP::true,
            },
            tags => {
                on          => { id => 'order_id' },
                cardinality => 'many',
                join        => 'left',
                to          => {
                    source_table => 'order_tags',
                    primary_key  => 'id',
                    rows         => { tenant => 'tenant_id' },
                    columns      => {
                        id        => { type => 'bigint' },
                        tenant_id => { type => 'bigint' },
                        order_id  => { type => 'bigint' },
                        name      => { type => 'string' },
                        live      => { type => 'integer' },
                    },
                },
            },
            lines => {
                to => 'order_lines',
                on => { id => 'order_id' },
                join => 'left',
                cardinality => 'many',
                owned => JSON::PP::true,
            },
            line_totals => {
                to => 'order_line_totals',
                on => { id => 'order_id' },
                join => 'left',
                cardinality => 'one',
                owned => JSON::PP::true,
            },
            active_price => {
                on          => { tenant_id => 'org_id', status => 'product_key' },
                cardinality => 'one',
                join        => 'left',
                where       => [
                    [ 'lte', 'valid_from', [ 'this', 'ordered_on' ] ],
                    [ 'gt',  'valid_to',   [ 'this', 'ordered_on' ] ],
                ],
                to => {
                    source_table => 'prices',
                    primary_key  => [ 'org_id', 'product_key', 'valid_from' ],
                    rows         => 'shared',
                    columns      => {
                        org_id      => { type => 'bigint' },
                        product_key => { type => 'string' },
                        amount      => { type => 'decimal' },
                        valid_from  => { type => 'date' },
                        valid_to    => { type => 'date' },
                    },
                },
            },
            tag_entries => {
                on          => { id => 'id' },
                cardinality => 'many',
                join        => 'left',
                to          => 'order_tag_entries',
            },
        },
    },
    schemas => {
        order_lines => {
            source_table => 'order_lines',
            primary_key => 'id',
            rows => 'owned',
            columns => {
                id => {
                    type => 'bigint',
                },
                order_id => {
                    type => 'bigint',
                },
                amount => {
                    type => 'decimal',
                },
            },
        },
        order_line_totals => {
            query => {
                from     => 'order_lines',
                group_by => ['order_id'],
                select   => [
                    'order_id',
                    { aggregate => 'sum',   field => 'amount', as => 'line_total' },
                    { aggregate => 'count', as    => 'line_count' },
                ],
            },
            primary_key => 'order_id',
            columns => {
                order_id => {
                    type => 'bigint',
                },
                line_total => {
                    type => 'decimal',
                },
                line_count => {
                    type => 'bigint',
                },
            },
        },
        order_tag_entries => {
            entries => {
                from     => 'source',
                field    => 'tags_json',
                value    => 'tag',
                position => 'pos',
            },
            primary_key => [ 'id', 'pos' ],
            columns => {
                id => {
                    type => 'bigint',
                },
                tenant_id => {
                    type => 'bigint',
                },
                tag => {
                    type => 'string',
                },
                pos => {
                    type => 'bigint',
                },
            },
        },
    },
    hidden_paths => ['customer.secret_note'],
});

my $engine = Selecto::Engine->new(
    domain  => $orders_domain,
    adapter => $adapter,
    scope   => { tenant => 10 },
);

# Test visibility & flag enforcement in core
for my $case (
    [ 'hidden column',         sub { $engine->query->select('margin') }, 'hidden_field' ],
    [ 'hidden_paths column',   sub { $engine->query->select('customer.secret_note') }, 'hidden_field' ],
    [ 'hidden association',    sub { $engine->query->select('secret_customer.name') }, 'hidden_association' ],
    [ 'hidden assoc exists',   sub { $engine->query->select('id')->where(Selecto::Expression->exists('secret_customer')) }, 'hidden_association' ],
    [ 'selectable: false',     sub { $engine->query->select('internal_blob') }, 'invalid_query' ],
    [ 'sortable: false',       sub { $engine->query->select('id')->order_by('status', 'asc') }, 'invalid_query' ],
    [ 'groupable: false',      sub { $engine->query->select('ordered_on')->group_by('ordered_on') }, 'invalid_query' ],
    [ 'aggregatable: false',   sub { $engine->query->select(Selecto::Expression->sum('id')) }, 'invalid_query' ],
    [ 'aggregate_functions',   sub { $engine->query->select(Selecto::Expression->min('total')) }, 'invalid_query' ],
    [ 'comparators allowlist', sub { $engine->query->select('id')->where(Selecto::Expression->starts_with('status', 'op')) }, 'invalid_query' ],
) {
    my ( $label, $mk, $code ) = @$case;
    eval { $engine->all( $mk->() ) };
    my $err = $@;
    ok( $err && $err->code eq $code, "core enforces $label ($code)" )
      or diag( "got: " . ( $err ? $err->code . ' ' . $err->message : 'no error' ) );
}

# Allowed comparator `not_in` works!
my $rows = $engine->all(
    $engine->query->select('id', 'status')
      ->where( Selecto::Expression->not_in( 'status', ['closed'] ) )
      ->order_by( 'id', 'asc' )
)->{rows};
is_deeply( [ map { $_->[0] } @$rows ], [ 100, 102 ], 'not_in filters tenant 10 orders' );

# Composite `on` + `v3_where` with `["this", "ordered_on"]`
my $price_rows = $engine->all(
    $engine->query->select( 'id', 'active_price.amount' )
      ->where( Selecto::Expression->eq( 'status', 'open' ) )
      ->order_by( 'id', 'asc' )
)->{rows};
is_deeply(
    $price_rows,
    [ [ 100, 100 ], [ 102, 150 ] ],
    'composite on + v3_where with this picks effective-dated price per order'
);

# Derived `query` table with group_by
my $tot_rows = $engine->all(
    $engine->query->select( 'id', 'line_totals.line_total', 'line_totals.line_count' )
      ->where( Selecto::Expression->eq( 'id', 100 ) )
)->{rows};
is( $tot_rows->[0][1], 50, 'derived query table sum works' );
is( $tot_rows->[0][2], 2,  'derived query table count works' );

# Derived `entries` table (SQLite json_each)
my $ent_rows = $engine->all(
    $engine->query->select( 'id', 'tag_entries.tag' )
      ->where( Selecto::Expression->eq( 'id', 100 ) )
      ->order_by( 'tag_entries.tag', 'asc' )
)->{rows};
is_deeply(
    [ map { $_->[1] } @$ent_rows ],
    [ 'rush', 'vip' ],
    'derived entries table unnests array elements'
);

# 2. required_filters on cardinality: many association (NO root duplication + filters shown tags)
my ( $live_orders_domain ) = $orders_domain->compose({
    required_filters => [ [ 'eq', 'tags.live', 1 ] ],
});
my $live_engine = Selecto::Engine->new(
    domain  => $live_orders_domain,
    adapter => $adapter,
    scope   => { tenant => 10 },
);
my $live_root = $live_engine->all( $live_engine->query->select('id', 'total')->order_by('id', 'asc') )->{rows};
is_deeply(
    [ map { $_->[0] } @$live_root ],
    [100],
    'required_filters on cardinality:many uses EXISTS so order 100 (with 2 live tags) is NOT duplicated'
);
my $live_tags = $live_engine->all(
    $live_engine->query->select( 'id', 'tags.name' )->order_by( 'tags.name', 'asc' )
)->{rows};
is_deeply(
    [ map { $_->[1] } @$live_tags ],
    [ 'priority', 'urgent' ],
    'joining tags under required_filters shows only live tags (excludes retired)'
);

# 3. Multi-scope `rows` (tenant + site)
my $multi_scope_domain = Selecto::Domain->parse({
    schema_version => 3,
    name => 'site_orders',
    source => {
        source_table => 'orders',
        primary_key => 'id',
        rows => { tenant => 'tenant_id', site => 'site_id' },
        columns => {
            id => {
                type => 'bigint',
            },
            tenant_id => {
                type => 'bigint',
            },
            site_id => {
                type => 'bigint',
            },
            customer_id => {
                type => 'bigint',
            },
        },
        associations => {
            customer => {
                on          => { customer_id => 'id' },
                cardinality => 'one',
                join        => 'left',
                to          => {
                    source_table => 'customers',
                    primary_key  => 'id',
                    rows         => { tenant => 'tenant_id', site => 'site_id' },
                    columns      => {
                        id        => { type => 'bigint' },
                        tenant_id => { type => 'bigint' },
                        site_id   => { type => 'bigint' },
                        name      => { type => 'string' },
                    },
                },
            },
        },
    },
});

# Missing `site` scope is refused
my $bad_multi = Selecto::Engine->new( domain => $multi_scope_domain, adapter => $adapter, scope => { tenant => 10 } );
eval { $bad_multi->all( $bad_multi->query->select('id') ) };
ok( $@ && $@->code eq 'missing_tenant_scope', 'multi-scope domain refuses missing site scope' );

my $good_multi = Selecto::Engine->new(
    domain  => $multi_scope_domain,
    adapter => $adapter,
    scope   => { tenant => 10, site => 2 },
);
my $s2_rows = $good_multi->all( $good_multi->query->select( 'id', 'customer.name' ) )->{rows};
is_deeply( $s2_rows, [ [ 102, 'Beta' ] ], 'multi-scope filters root and pairs both scopes on join' );

# 4. tenants: "all"
my $all_t_domain = Selecto::Domain->parse({
    schema_version => 3,
    name => 'all_orders',
    tenants => 'all',
    source => {
        source_table => 'orders',
        primary_key => 'id',
        rows => { tenant => 'tenant_id' },
        columns => {
            id => {
                type => 'bigint',
            },
            tenant_id => {
                type => 'bigint',
            },
        },
    },
});
eval {
    Selecto::Engine->new( domain => $all_t_domain, adapter => $adapter, scope => { tenant => 10 } );
};
ok( $@ && $@->code eq 'invalid_tenant_context', 'tenants: all refuses caller tenant scope' );

my $all_t_engine = Selecto::Engine->new( domain => $all_t_domain, adapter => $adapter );
my $all_rows = $all_t_engine->all( $all_t_engine->query->select('id')->order_by('id', 'asc') )->{rows};
is_deeply( [ map { $_->[0] } @$all_rows ], [ 100, 101, 102, 200 ], 'tenants: all reads across all tenants' );
eval { $all_t_engine->assert_tenant_boundary( access => 'read' ) };
ok( $@ && $@->code eq 'missing_tenant_scope', 'tenants: all refused on public route without opt-in' );

# 5. Derived `repeat` recursive CTE
my $cat_domain = Selecto::Domain->parse({
    schema_version => 3,
    name => 'categories',
    source => {
        source_table => 'categories',
        primary_key => 'id',
        rows => { tenant => 'tenant_id' },
        columns => {
            id => {
                type => 'bigint',
            },
            tenant_id => {
                type => 'bigint',
            },
            parent_id => {
                type => 'bigint',
            },
            name => {
                type => 'string',
            },
        },
        associations => {
            tree => {
                on          => { id => 'id' },
                cardinality => 'one',
                join        => 'left',
                to          => 'category_tree',
            },
        },
    },
    schemas => {
        category_tree => {
            query => {
                from  => 'source',
                where => [ [ 'is_null', 'parent_id' ] ],
                select => [
                    'id',
                    'tenant_id',
                    'name',
                    { value => [ 'literal', 1 ], as => 'depth' },
                ],
                repeat => {
                    max_depth => 5,
                    on        => { id => 'parent_id' },
                    select    => [
                        'id',
                        'tenant_id',
                        'name',
                        { value => [ 'add', [ 'previous', 'depth' ], [ 'literal', 1 ] ], as => 'depth' },
                    ],
                },
            },
            primary_key => 'id',
            columns => {
                id => {
                    type => 'bigint',
                },
                tenant_id => {
                    type => 'bigint',
                },
                name => {
                    type => 'string',
                },
                depth => {
                    type => 'integer',
                },
            },
        },
    },
});
my $cat_engine = Selecto::Engine->new( domain => $cat_domain, adapter => $adapter, scope => { tenant => 10 } );
my $tree_rows = $cat_engine->all( $cat_engine->query->select( 'id', 'name', 'tree.depth' )->order_by( 'id', 'asc' ) )->{rows};
is_deeply(
    [ map { [ $_->[0], $_->[2] ] } @$tree_rows ],
    [ [ 1, 1 ], [ 2, 2 ], [ 3, 3 ] ],
    'derived repeat recursive CTE computes depth within tenant'
);

subtest 'round in computed values' => sub {
    $dbh->do('CREATE TABLE prices_to_round (id INTEGER PRIMARY KEY, price NUMERIC)');
    $dbh->do('INSERT INTO prices_to_round VALUES (1,2.345),(2,-2.345),(3,19.99),(4,NULL)');
    my $domain = Selecto::Domain->parse({
        schema_version => 3, name => 'prices_to_round',
        schemas => {
            amounts => {
                primary_key => 'id',
                query => { from => 'source', select => [ 'id',
                    { value => [ 'round', [ 'field', 'price' ], 2 ], as => 'cents' } ] },
                columns => { id => { type => 'bigint' }, cents => { type => 'decimal' } },
            },
        },
        source => {
            source_table => 'prices_to_round', rows => 'shared', primary_key => 'id',
            associations => {
                amounts => { to => 'amounts', on => { id => 'id' }, join => 'left', cardinality => 'one' },
            },
            columns => {
                id => { type => 'bigint' }, price => { type => 'decimal' },
                cents => { type => 'decimal', computed => { kind => 'expression',
                    expression => [ 'round', [ 'field', 'price' ], 2 ] } },
                tax => { type => 'decimal', computed => { kind => 'expression',
                    expression => [ 'round', [ 'multiply', [ 'field', 'price' ], [ 'literal', '0.075', 'decimal' ] ], 2 ] } },
            },
        },
    });
    my $engine = Selecto::Engine->new( domain => $domain, adapter => $adapter );
    my $q = $engine->query->select( 'cents', 'tax' )->order_by('id');
    is_deeply( $engine->all($q)->{rows},
        [ [ 2.35, 0.18 ], [ -2.35, -0.18 ], [ 19.99, 1.5 ], [ undef, undef ] ],
        'halves go away from zero, expressions round after multiplication and NULL stays NULL' );
    is_deeply( $engine->all( $engine->query->select('amounts.cents')->order_by('id') )->{rows},
        [ [ 2.35 ], [ -2.35 ], [ 19.99 ], [ undef ] ], 'derived query values use the same rounding' );
    my $value = Selecto::ValueExpression->parse([ 'round', [ 'field', 'price' ], 20 ]);
    is_deeply( [ Selecto::ValueExpression->dependencies($value) ], ['price'], 'places is not a dependency' );
    is( Selecto::ValueExpression->infer( $value, resolve => sub { 'bigint' } ), 'decimal', 'round returns decimal' );
    ok( !eval { Selecto::ValueExpression->infer( $value, resolve => sub { 'float' } ); 1 }, 'float needs an explicit cast' );
    my $product = Selecto::ValueExpression->parse(
        [ 'round', [ 'multiply', [ 'field', 'rate' ], [ 'literal', 3, 'bigint' ] ], 0 ] );
    ok( !eval { Selecto::ValueExpression->infer( $product, resolve => sub { 'float' } ); 1 },
        'float arithmetic also requires a cast' );
    for my $bad ( -1, 21, 1.5, '2', [ 'field', 'id' ] ) {
        ok( !eval { Selecto::ValueExpression->parse([ 'round', [ 'field', 'price' ], $bad ]); 1 },
            'round requires fixed integer places in range' );
    }
};

done_testing;
