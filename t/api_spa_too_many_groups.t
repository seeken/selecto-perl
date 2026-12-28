use 5.034;
use strict;
use warnings;
use feature qw(signatures);
no warnings qw(experimental::signatures);

use Test::More;
use DBI ();
use JSON::PP ();
use Selecto ();
use Selecto::API::Spa ();
use Selecto::Domain ();
use Selecto::Engine ();
use Selecto::PostgreSQL ();
use Selecto::SQLite ();
use lib 't/lib';
use TestSelecto;

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

{
    # PostgreSQL SQL compiler backed by local SQLite execution so native
    # single-query ROLLUP is exercised without an external server.
    package OrdersNativeRollupAdapter;
    use Mojo::Base 'Selecto::PostgreSQL', -signatures;
    has sqlite_engine => undef;
    has last_query    => undef;

    sub prefers_additive_rollup ($self) { return 0 }

    sub supports ( $self, $feature ) {
        return 1 if "$feature" eq 'canonical_values';
        return $self->SUPER::supports($feature);
    }

    sub compile ( $self, $domain, $query, %options ) {
        $self->last_query($query);
        return $self->SUPER::compile( $domain, $query, %options );
    }

    sub execute_query ( $self, $statement, %options ) {
        return $self->sqlite_engine->all( $self->last_query, %options );
    }
}

my $domain = Selecto::Domain->parse({
    schema_version => 3,
    domain_version => '1.0.0',
    name => 'Orders',
    source => {
        source_table => 'orders',
        rows => 'shared',
        primary_key => 'id',
        field_order => [qw(id customer_id product_id status quantity total_cents internal_margin)],
        columns => {
            id => {
                type => 'integer',
            },
            customer_id => {
                type => 'integer',
            },
            product_id => {
                type => 'integer',
            },
            status => {
                type => 'string',
            },
            quantity => {
                type => 'integer',
            },
            total_cents => {
                type => 'integer',
            },
            internal_margin => {
                type => 'integer',
                hidden => JSON::PP::true,
            },
        },
        associations => {
            customer => {
                to => 'customers',
                on => { customer_id => 'id' },
                join => 'left',
                cardinality => 'one',
            },
            product => {
                to => 'products',
                on => { product_id => 'id' },
                join => 'left',
                cardinality => 'one',
            },
        },
    },
    schemas => {
        customers => {
            source_table => 'customers',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id name region)],
            columns => {
                id => {
                    type => 'integer',
                },
                name => {
                    type => 'string',
                },
                region => {
                    type => 'string',
                },
            },
        },
        products => {
            source_table => 'products',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id name category)],
            columns => {
                id => {
                    type => 'integer',
                },
                name => {
                    type => 'string',
                },
                category => {
                    type => 'string',
                },
            },
        },
    },
});

my $dbh = DBI->connect(
    'dbi:SQLite:dbname=:memory:',
    '', '',
    { RaiseError => 1, PrintError => 0, AutoCommit => 1 }
);
$dbh->do($_) for (
    'CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT NOT NULL, region TEXT NOT NULL)',
    'CREATE TABLE products (id INTEGER PRIMARY KEY, name TEXT NOT NULL, category TEXT NOT NULL)',
    'CREATE TABLE orders (id INTEGER PRIMARY KEY, customer_id INTEGER, product_id INTEGER, status TEXT, quantity INTEGER, total_cents INTEGER, internal_margin INTEGER)',
);

# Small fixture: 4 customers x 3 products = 12 (customer.name, product.name) detail groups.
# With rollup: 12 detail + 4 customer subtotals + 1 grand total = 17 rollup rows.
$dbh->do( 'INSERT INTO customers VALUES (?, ?, ?)', undef, $_, "Customer $_", $_ <= 2 ? 'North' : 'South' ) for 1 .. 4;
$dbh->do( 'INSERT INTO products VALUES (?, ?, ?)',  undef, $_, "Product $_",  $_ <= 2 ? 'Hardware' : 'Supplies' ) for 1 .. 3;
my $oid = 1;
for my $c ( 1 .. 4 ) {
    for my $p ( 1 .. 3 ) {
        $dbh->do(
            'INSERT INTO orders VALUES (?, ?, ?, ?, ?, ?, ?)',
            undef, $oid++, $c, $p, ( $c % 2 ? 'paid' : 'open' ), $c + $p, ( $c * 100 ) + ( $p * 10 ), 999
        );
    }
}

my @ops = qw(equals not_equals greater_than less_than in not_in contains);
sub field_spec ( $id, $label, $type, %extra ) {
    return {
        id                 => $id,
        label              => $label,
        type               => $type,
        selectable         => JSON::PP::true,
        sortable           => JSON::PP::true,
        groupable          => JSON::PP::true,
        aggregatable       => JSON::PP::true,
        filterOperators    => [@ops],
        aggregateFunctions => $type eq 'integer' ? [qw(count count_distinct sum avg min max)] : [qw(count count_distinct min max)],
        %extra,
    };
}

my $descriptor = {
    schema        => 'selecto.spa.domain-descriptor/v1',
    schemaVersion => 1,
    id            => 'orders',
    name          => 'Orders',
    source        => 'orders',
    primaryKey    => 'id',
    capabilities  => [qw(detail aggregate graph aggregate_grid)],
    fields        => [
        field_spec( 'source.id',          'Order ID',    'integer' ),
        field_spec( 'customer.name',      'Customer',    'text' ),
        field_spec( 'customer.region',    'Region',      'text' ),
        field_spec( 'product.name',       'Product',     'text' ),
        field_spec( 'product.category',   'Category',    'text' ),
        field_spec( 'source.status',      'Status',      'text' ),
        field_spec( 'source.quantity',    'Quantity',    'integer' ),
        field_spec( 'source.total_cents', 'Total cents', 'integer' ),
    ],
};

my $sqlite_engine = Selecto::Engine->new( domain => $domain, adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ) );
my $native_engine = Selecto::Engine->new(
    domain  => $domain,
    adapter => OrdersNativeRollupAdapter->new( dbh => TestSelecto::DBH->new, sqlite_engine => $sqlite_engine ),
);

sub make_spa ( $engine, %limits ) {
    return Selecto::API::Spa->new(
        domains => [ { descriptor => $descriptor, engine => $engine } ],
        ( %limits ? ( limits => \%limits ) : () ),
    );
}

sub agg_req ( %opts ) {
    return {
        schema   => 'selecto.spa.query-request/v1',
        domainId => 'orders',
        view     => $opts{view} // 'aggregate',
        state    => {
            groupBy    => $opts{groupBy}    // [ 'customer.name', 'product.name' ],
            rollup     => exists( $opts{rollup} ) ? $opts{rollup} : JSON::PP::false,
            aggregates => $opts{aggregates} // [ { field => 'source.total_cents', function => 'sum', alias => 'revenue' } ],
            %{ $opts{state_extra} // {} },
        },
        filters => $opts{filters} // { conjunction => 'and', items => [] },
        page    => $opts{page}    // { number => 1, size => 50 },
    };
}

sub post ( $spa, $body, $path = '/api/selecto/query' ) {
    return $spa->request( { method => 'POST', path => $path, body => $body } );
}

sub assert_safe_too_many_groups ( $res, $limit, $label, %opts ) {
    is $res->{status}, 422, "$label: HTTP 422";
    is $res->{json}{schema}, 'selecto.spa.error/v1', "$label: SPA error schema";
    my $err = $res->{json}{error};
    is $err->{code}, 'too_many_groups', "$label: code is too_many_groups";
    is $err->{details}{limit}, $limit, "$label: error.details.limit is $limit";
    if ( defined $opts{exact_groups} ) {
        is $err->{details}{groups}, $opts{exact_groups}, "$label: exact error.details.groups reported";
    }
    else {
        ok !exists( $err->{details}{groups} ), "$label: omits groups count when unknown";
    }
    like $err->{message}, qr/Add a filter|fewer fields/i, "$label: actionable user message";
    unlike $err->{message}, qr/\b(?:SELECT|FROM|GROUP\s+BY|JOIN|ROLLUP)\b/,
      "$label: message contains no SQL clauses";
    unlike $err->{message}, qr/\b(?:orders|customers|products|internal_margin)\b/i,
      "$label: message contains no table or hidden field names";
    unlike JSON::PP::encode_json( $res->{json} ), qr/\b(?:SELECT|FROM|GROUP\s+BY|JOIN|ROLLUP)\b|(?i:internal_margin)/,
      "$label: full JSON payload leaks no SQL or hidden fields";
}

subtest 'plain aggregate over limit (rollup off)' => sub {
    my $spa = make_spa( $sqlite_engine, groups => 10 );
    my $res = post( $spa, agg_req( rollup => JSON::PP::false ) );
    assert_safe_too_many_groups( $res, 10, 'plain grouped aggregate (12 > 10)' );
    like $res->{json}{error}{message}, qr/more than 10 groups/, 'plain message names limit 10';
};

subtest 'additive in-memory rollup over limit (detail overflow and subtotal overflow)' => sub {
    my $spa_detail = make_spa( $sqlite_engine, groups => 10 );
    my $res_detail = post( $spa_detail, agg_req( rollup => JSON::PP::true ) );
    assert_safe_too_many_groups( $res_detail, 10, 'additive rollup detail overflow (12 > 10)' );

    my $spa_sub = make_spa( $sqlite_engine, groups => 14 );
    my $res_sub = post( $spa_sub, agg_req( rollup => JSON::PP::true ) );
    assert_safe_too_many_groups( $res_sub, 14, 'additive rollup subtotal fold overflow (17 > 14)' );
};

subtest 'native single-query ROLLUP over limit (additive and non-additive)' => sub {
    my $spa = make_spa( $native_engine, groups => 14 );
    my $res_add = post( $spa, agg_req( rollup => JSON::PP::true ) );
    assert_safe_too_many_groups( $res_add, 14, 'native rollup additive (17 > 14)' );

    my $res_nonadd = post(
        $spa,
        agg_req(
            rollup     => JSON::PP::true,
            aggregates => [ { field => 'source.total_cents', function => 'avg', alias => 'avg_rev' } ],
        )
    );
    assert_safe_too_many_groups( $res_nonadd, 14, 'native rollup non-additive avg (17 > 14)' );
};

subtest 'per-level fallback rollup over limit (SQLite + non-additive avg)' => sub {
    my $nonadd_aggs = [ { field => 'source.total_cents', function => 'avg', alias => 'avg_rev' } ];

    # Detail level has 12 groups > limit 10 (has_more = 1 -> exact count unknown)
    my $spa_detail = make_spa( $sqlite_engine, groups => 10 );
    my $res_detail = post( $spa_detail, agg_req( rollup => JSON::PP::true, aggregates => $nonadd_aggs ) );
    assert_safe_too_many_groups( $res_detail, 10, 'per-level rollup detail overflow (12 > 10)' );

    # Detail (12) + subtotals (4) = 16 fit in 16, grand total (1) pushes to 17 on final level -> exact count known!
    my $spa_final = make_spa( $sqlite_engine, groups => 16 );
    my $res_final = post( $spa_final, agg_req( rollup => JSON::PP::true, aggregates => $nonadd_aggs ) );
    assert_safe_too_many_groups(
        $res_final, 16, 'per-level rollup final-level exact overflow (17 > 16)',
        exact_groups => 17,
    );
    like $res_final->{json}{error}{message}, qr/has 17 groups.*limit of 16/, 'exact count message includes found count and limit';
};

subtest 'under limit is unchanged (plain, additive rollup, native rollup, filtered)' => sub {
    my $spa_plain = make_spa( $sqlite_engine, groups => 12 );
    my $plain = post( $spa_plain, agg_req( rollup => JSON::PP::false ) );
    is $plain->{status}, 200, 'plain aggregate at exact limit 12 succeeds';
    is $plain->{json}{page}{totalRows}, 12, 'plain aggregate returns 12 groups';

    my $spa_rollup = make_spa( $sqlite_engine, groups => 17 );
    my $add = post( $spa_rollup, agg_req( rollup => JSON::PP::true ) );
    is $add->{status}, 200, 'additive rollup at exact limit 17 succeeds';
    is $add->{json}{page}{totalRows}, 17, 'additive rollup returns 17 rows';

    my $spa_native = make_spa( $native_engine, groups => 17 );
    my $nat = post( $spa_native, agg_req( rollup => JSON::PP::true ) );
    is $nat->{status}, 200, 'native rollup at exact limit 17 succeeds';
    is_deeply $nat->{json}, $add->{json}, 'native and additive under-limit responses match';

    # Adding a filter narrows 12 groups down to 6 so limit 10 now succeeds.
    my $spa_narrow = make_spa( $sqlite_engine, groups => 10 );
    my $filtered = post(
        $spa_narrow,
        agg_req(
            rollup  => JSON::PP::false,
            filters => {
                conjunction => 'and',
                items       => [ { field => 'customer.region', operator => 'equals', value => 'North' } ],
            },
        )
    );
    is $filtered->{status}, 200, 'filtered aggregate under limit succeeds';
    is $filtered->{json}{page}{totalRows}, 6, 'filtered aggregate returns 6 groups';
};

subtest 'default 1,000-group limit formats thousands separator cleanly' => sub {
    my $big_dbh = DBI->connect(
        'dbi:SQLite:dbname=:memory:',
        '', '',
        { RaiseError => 1, PrintError => 0, AutoCommit => 1 }
    );
    $big_dbh->do($_) for (
        'CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT NOT NULL, region TEXT NOT NULL)',
        'CREATE TABLE products (id INTEGER PRIMARY KEY, name TEXT NOT NULL, category TEXT NOT NULL)',
        'CREATE TABLE orders (id INTEGER PRIMARY KEY, customer_id INTEGER, product_id INTEGER, status TEXT, quantity INTEGER, total_cents INTEGER, internal_margin INTEGER)',
    );
    $big_dbh->begin_work;
    my $c_sth = $big_dbh->prepare('INSERT INTO customers VALUES (?, ?, ?)');
    $c_sth->execute( $_, sprintf( 'Cust-%03d', $_ ), 'North' ) for 1 .. 50;
    my $p_sth = $big_dbh->prepare('INSERT INTO products VALUES (?, ?, ?)');
    $p_sth->execute( $_, sprintf( 'Prod-%03d', $_ ), 'Goods' ) for 1 .. 25;
    my $o_sth = $big_dbh->prepare('INSERT INTO orders VALUES (?, ?, ?, ?, ?, ?, ?)');
    my $id    = 1;
    for my $c ( 1 .. 50 ) {
        for my $p ( 1 .. 25 ) {
            $o_sth->execute( $id++, $c, $p, 'paid', 1, 100, 42 );
        }
    }
    $big_dbh->commit;

    my $big_engine = Selecto::Engine->new( domain => $domain, adapter => Selecto->adapter( sqlite => ( dbh => $big_dbh ) ) );
    my $big_spa    = make_spa($big_engine);    # default groups => 1000
    my $res        = post( $big_spa, agg_req( rollup => JSON::PP::false ) );
    assert_safe_too_many_groups( $res, 1000, 'default 1,000 limit on 1,250 groups' );
    is $res->{json}{error}{message},
      'This summary has more than 1,000 groups. Add a filter, or group by fewer fields.',
      'exact default 1,000-group message';
};

subtest 'other safe typed refusals vs generic invalid_query and hidden_field' => sub {
    my $spa = make_spa(
        $sqlite_engine,
        selected     => 2,
        group_by     => 2,
        aggregates   => 2,
        order_by     => 1,
        filter_rules => 2,
        in_values    => 2,
        text         => 5,
        page_size    => 10,
        page_number  => 5,
        groups       => 10,
    );

    my $detail = sub ( $state, %extra ) {
        return {
            schema   => 'selecto.spa.query-request/v1',
            domainId => 'orders',
            view     => 'detail',
            state    => { selected => ['source.id'], %$state },
            filters  => { conjunction => 'and', items => [] },
            page     => { number => 1, size => 10 },
            %extra,
        };
    };

    my $r_cols = post( $spa, $detail->( { selected => [ 'source.id', 'customer.name', 'product.name' ] } ) );
    is $r_cols->{status}, 422, 'too_many_columns status';
    is $r_cols->{json}{error}{code}, 'too_many_columns', 'too_many_columns code';
    is $r_cols->{json}{error}{details}{limit}, 2, 'too_many_columns limit';

    my $r_sorts = post( $spa, $detail->( { orderBy => [ { field => 'source.id' }, { field => 'customer.name' } ] } ) );
    is $r_sorts->{json}{error}{code}, 'too_many_sorts', 'too_many_sorts code';
    is $r_sorts->{json}{error}{details}{limit}, 1, 'too_many_sorts limit';

    my $r_grp = post( $spa, agg_req( groupBy => [ 'customer.name', 'product.name', 'source.status' ], page => { number => 1, size => 10 } ) );
    is $r_grp->{json}{error}{code}, 'too_many_group_by_fields', 'too_many_group_by_fields code';
    is $r_grp->{json}{error}{details}{limit}, 2, 'too_many_group_by_fields limit';

    my $r_agg = post(
        $spa,
        agg_req(
            groupBy    => ['customer.region'],
            page       => { number => 1, size => 10 },
            aggregates => [
                { field => 'source.id',          function => 'count', alias => 'c1' },
                { field => 'source.quantity',    function => 'sum',   alias => 's1' },
                { field => 'source.total_cents', function => 'sum',   alias => 's2' },
            ],
        )
    );
    is $r_agg->{json}{error}{code}, 'too_many_aggregates', 'too_many_aggregates code';
    is $r_agg->{json}{error}{details}{limit}, 2, 'too_many_aggregates limit';

    my $r_flt = post(
        $spa,
        $detail->(
            {},
            filters => {
                conjunction => 'and',
                items       => [
                    { field => 'source.status', operator => 'equals', value => 'paid' },
                    { field => 'customer.region', operator => 'equals', value => 'North' },
                    { field => 'product.category', operator => 'equals', value => 'Tools' },
                ],
            },
        )
    );
    is $r_flt->{json}{error}{code}, 'too_many_filters', 'too_many_filters code';
    is $r_flt->{json}{error}{details}{limit}, 2, 'too_many_filters limit';

    my $r_in = post(
        $spa,
        $detail->(
            {},
            filters => {
                conjunction => 'and',
                items       => [ { field => 'source.status', operator => 'in', value => [ 'a', 'b', 'c' ] } ],
            },
        )
    );
    is $r_in->{json}{error}{code}, 'too_many_filter_values', 'too_many_filter_values code';
    is $r_in->{json}{error}{details}{limit}, 2, 'too_many_filter_values limit';

    my $r_len = post(
        $spa,
        $detail->(
            {},
            filters => {
                conjunction => 'and',
                items       => [ { field => 'source.status', operator => 'equals', value => 'toolong' } ],
            },
        )
    );
    is $r_len->{json}{error}{code}, 'filter_value_too_long', 'filter_value_too_long code';
    is $r_len->{json}{error}{details}{limit}, 5, 'filter_value_too_long limit';

    my $r_psize = post( $spa, $detail->( {}, page => { number => 1, size => 11 } ) );
    is $r_psize->{json}{error}{code}, 'page_limit_exceeded', 'page size over limit uses page_limit_exceeded';
    is $r_psize->{json}{error}{details}{limit}, 10, 'page size limit in details';

    my $r_pnum = post( $spa, $detail->( {}, page => { number => 6, size => 1 } ) );
    is $r_pnum->{json}{error}{code}, 'page_limit_exceeded', 'page number over limit uses page_limit_exceeded';
    is $r_pnum->{json}{error}{details}{limit}, 5, 'page number limit in details';

    my $r_dc = post( $spa, agg_req( groupBy => ['customer.region'], page => { number => 1, size => 10 } ), '/api/selecto/query/count' );
    is $r_dc->{json}{error}{code}, 'unsupported_deferred_count', 'deferred count on aggregate refuses with typed code';

    # Structural/invalid inputs still stay generic invalid_query; hidden fields still return 403 hidden_field.
    my $r_bad = post( $spa, $detail->( {}, page => { number => 0, size => 10 } ) );
    is $r_bad->{json}{error}{code}, 'invalid_query', 'malformed page 0 stays generic invalid_query';
    is $r_bad->{json}{error}{message}, 'Unsupported or invalid query', 'malformed page message stays generic';

    my $r_hidden = post( $spa, agg_req( groupBy => [ 'source.internal_margin', 'customer.name', 'product.name' ] ) );
    is $r_hidden->{status}, 403, 'hidden field still fails closed before limit checks';
    is $r_hidden->{json}{error}{code}, 'hidden_field', 'hidden field code is hidden_field';
};

done_testing;
