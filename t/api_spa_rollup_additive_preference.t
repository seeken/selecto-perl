use 5.034;
use strict;
use warnings;
use feature qw(signatures);
no warnings qw(experimental::signatures);

use Test::More;
use DBI ();
use JSON::PP ();
use Selecto ();
use Selecto::Adapter ();
use Selecto::API::Spa ();
use Selecto::Domain ();
use Selecto::DuckDB ();
use Selecto::Engine ();
use Selecto::PostgreSQL ();
use Selecto::SQLite ();
use lib 't/lib';
use TestPostgreSQL ();
use TestSelecto;

plan skip_all => 'DBD::SQLite is not installed'
  unless eval { require DBD::SQLite; 1 };

{
    package OrdersSpyPGAdapter;
    use Mojo::Base 'Selecto::PostgreSQL', -signatures;
    has query_log     => sub { [] };
    has sqlite_engine => undef;
    has last_query    => undef;

    sub supports ( $self, $feature ) {
        return 1 if "$feature" eq 'canonical_values';
        return $self->SUPER::supports($feature);
    }

    sub compile ( $self, $domain, $query, %options ) {
        $self->last_query($query);
        return $self->SUPER::compile( $domain, $query, %options );
    }

    sub execute_query ( $self, $statement, %options ) {
        push @{ $self->query_log }, $statement->sql;
        return $self->sqlite_engine->all( $self->last_query, %options );
    }

    sub reset_log ($self) { $self->query_log( [] ) }
    BEGIN { $INC{'OrdersSpyPGAdapter.pm'} = __FILE__ }
}

{
    package OrdersNativeRollupPGAdapter;
    use Mojo::Base 'OrdersSpyPGAdapter', -signatures;
    sub prefers_additive_rollup ($self) { return 0; }
}

{
    package OrdersSpyDuckDBAdapter;
    use Mojo::Base 'Selecto::DuckDB', -signatures;
    has query_log     => sub { [] };
    has sqlite_engine => undef;
    has last_query    => undef;

    sub supports ( $self, $feature ) {
        return 1 if "$feature" eq 'canonical_values';
        return $self->SUPER::supports($feature);
    }

    sub compile ( $self, $domain, $query, %options ) {
        $self->last_query($query);
        return $self->SUPER::compile( $domain, $query, %options );
    }

    sub execute_query ( $self, $statement, %options ) {
        push @{ $self->query_log }, $statement->sql;
        return $self->sqlite_engine->all( $self->last_query, %options );
    }

    sub reset_log ($self) { $self->query_log( [] ) }
}

my $domain = Selecto::Domain->parse(
    {
        schema_version => 3,
        domain_version => '1.0.0',
        name => 'Orders',
        source => {
            source_table => 'orders',
            rows => 'shared',
            primary_key => 'id',
            field_order => [
                qw(id status channel tier item_count subtotal discount expedited ordered_on customer_code)
            ],
            columns => {
                id => {
                    type => 'integer',
                },
                status => {
                    type => 'string',
                },
                channel => {
                    type => 'string',
                },
                tier => {
                    type => 'string',
                },
                item_count => {
                    type => 'integer',
                },
                subtotal => {
                    type => 'decimal',
                },
                discount => {
                    type => 'integer',
                },
                expedited => {
                    type => 'boolean',
                },
                ordered_on => {
                    type => 'date',
                },
                customer_code => {
                    type => 'string',
                },
            },
        },
    }
);

my $dbh = DBI->connect(
    'dbi:SQLite:dbname=:memory:',
    '', '',
    { RaiseError => 1, PrintError => 0, AutoCommit => 1 }
);
$dbh->do(<<'SQL');
CREATE TABLE orders (
    id INTEGER PRIMARY KEY,
    status TEXT,
    channel TEXT,
    tier TEXT,
    item_count INTEGER,
    subtotal NUMERIC,
    discount INTEGER,
    expedited INTEGER,
    ordered_on TEXT,
    customer_code TEXT
)
SQL

# Synthetic orders covering NULL group values at every level, overlapping
# customer_code values across groups, nullable numeric columns, and exact
# decimal additions.
my @seed_rows = (
    [ 1,  'paid',     'web',    'gold',   2, '10.10', 5,     1, '2026-01-05', 'C01' ],
    [ 2,  'paid',     'web',    'gold',   3, '20.20', undef, 0, '2026-01-06', 'C01' ],
    [ 3,  'paid',     'web',    'silver', 1, '5.50',  2,     1, '2026-01-12', 'C02' ],
    [ 4,  'paid',     'mobile', 'gold',   4, '40.00', 10,    1, '2026-01-18', 'C03' ],
    [ 5,  'paid',     undef,    'silver', 2, '12.25', undef, 0, '2026-02-01', 'C02' ],
    [ 6,  'pending',  'web',    undef,    5, '30.00', 0,     1, '2026-02-04', 'C01' ],
    [ 7,  'pending',  'store',  'silver', 1, '8.75',  1,     0, '2026-02-09', 'C04' ],
    [ 8,  'canceled', 'web',    'gold',   6, '15.00', undef, 0, '2026-02-14', 'C03' ],
    [ 9,  undef,      'web',    'gold',   2, '7.20',  3,     1, '2026-02-19', 'C05' ],
    [ 10, undef,      undef,    undef,    3, undef,   undef, 0, '2026-02-22', 'C01' ],
);
$dbh->do(
    'INSERT INTO orders VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
    undef, @$_
) for @seed_rows;

my @ops = qw(equals not_equals greater_than less_than in is_null is_not_null);
sub field_spec ( $id, $label, $type, @aggs ) {
    return {
        id                 => $id,
        label              => $label,
        type               => $type,
        selectable         => JSON::PP::true,
        sortable           => JSON::PP::true,
        groupable          => JSON::PP::true,
        aggregatable       => JSON::PP::true,
        filterOperators    => [@ops],
        aggregateFunctions => \@aggs,
    };
}

my $descriptor = {
    schema        => 'selecto.spa.domain-descriptor/v1',
    schemaVersion => 1,
    id            => 'orders',
    name          => 'Orders',
    source        => 'orders',
    primaryKey    => 'id',
    fields        => [
        field_spec( 'source.id',            'ID',       'integer', qw(count count_distinct sum avg min max) ),
        field_spec( 'source.status',        'Status',   'text',    qw(count count_distinct min max) ),
        field_spec( 'source.channel',       'Channel',  'text',    qw(count count_distinct min max) ),
        field_spec( 'source.tier',          'Tier',     'text',    qw(count count_distinct min max) ),
        field_spec( 'source.item_count',    'Items',    'integer', qw(count count_distinct sum avg min max) ),
        field_spec( 'source.subtotal',      'Subtotal', 'decimal', qw(count count_distinct sum avg min max) ),
        field_spec( 'source.discount',      'Discount', 'integer', qw(count count_distinct sum avg min max) ),
        field_spec( 'source.expedited',     'Fast',     'boolean', qw(count true_count false_count true_percentage) ),
        field_spec( 'source.ordered_on',    'Ordered',  'date',    qw(count min max) ),
        field_spec( 'source.customer_code', 'Customer', 'text',    qw(count count_distinct min max) ),
    ],
};

sub make_spa ( $adapter, %spa_opts ) {
    my $engine = Selecto::Engine->new( domain => $domain, adapter => $adapter );
    return Selecto::API::Spa->new(
        domains => [ { descriptor => $descriptor, engine => $engine } ],
        limits  => { aggregates => 12, %{ $spa_opts{limits} // {} } },
    );
}

my $sqlite_backend = Selecto::Engine->new(
    domain  => $domain,
    adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ),
);

my $pg_spy = OrdersSpyPGAdapter->new(
    dbh           => TestSelecto::DBH->new,
    sqlite_engine => $sqlite_backend,
);
my $native_pg_spy = OrdersNativeRollupPGAdapter->new(
    dbh           => TestSelecto::DBH->new,
    sqlite_engine => $sqlite_backend,
);
my $duckdb_spy = OrdersSpyDuckDBAdapter->new(
    dbh           => TestSelecto::DBH->new,
    sqlite_engine => $sqlite_backend,
);

my $pg_spa        = make_spa($pg_spy);
my $native_pg_spa = make_spa($native_pg_spy);
my $duckdb_spa    = make_spa($duckdb_spy);

sub req ( $state, %extra ) {
    return {
        schema   => 'selecto.spa.query-request/v1',
        domainId => 'orders',
        view     => 'aggregate',
        state    => $state,
        filters  => { conjunction => 'and', items => [] },
        page     => { number => 1, size => 100 },
        %extra,
    };
}

sub post ( $spa, $body ) {
    return $spa->request( { method => 'POST', path => '/api/selecto/query', body => $body } );
}

subtest 'adapter prefers_additive_rollup hook defaults and overrides' => sub {
    ok( Selecto::Adapter->prefers_additive_rollup,
        'Selecto::Adapter defaults prefers_additive_rollup to true' );
    ok( Selecto::PostgreSQL->new( dbh => TestSelecto::DBH->new )->prefers_additive_rollup,
        'Selecto::PostgreSQL answers true to prefers_additive_rollup' );
    ok( Selecto::SQLite->new( dbh => $dbh )->prefers_additive_rollup,
        'Selecto::SQLite inherits true for prefers_additive_rollup' );
    ok( !Selecto::DuckDB->new( dbh => TestSelecto::DBH->new )->prefers_additive_rollup,
        'Selecto::DuckDB answers false to prefers_additive_rollup' );
    ok( !$native_pg_spy->prefers_additive_rollup,
        'custom adapter override answers false to prefers_additive_rollup' );
};

subtest 'PostgreSQL prefers single plain GROUP BY for 1, 2 and 3 groups with exact parity' => sub {
    my @additive_aggs = (
        { field => 'source.id',         function => 'count',       alias => 'order_count' },
        { field => 'source.item_count', function => 'sum',         alias => 'items_sum' },
        { field => 'source.subtotal',   function => 'sum',         alias => 'subtotal_sum' },
        { field => 'source.discount',   function => 'sum',         alias => 'discount_sum' },
        { field => 'source.discount',   function => 'sum',         alias => 'discount_nz', ignoreNulls => JSON::PP::true },
        { field => 'source.item_count', function => 'min',         alias => 'items_min' },
        { field => 'source.item_count', function => 'max',         alias => 'items_max' },
        { field => 'source.expedited',  function => 'true_count',  alias => 'fast_count' },
        { field => 'source.expedited',  function => 'false_count', alias => 'std_count' },
    );

    my @group_cases = (
        [ '1 group',  ['source.status'] ],
        [ '2 groups', [ 'source.status', 'source.channel' ] ],
        [ '3 groups', [ 'source.status', 'source.channel', 'source.tier' ] ],
    );

    for my $case (@group_cases) {
        my ( $label, $groups ) = @$case;
        my $state = {
            groupBy    => $groups,
            rollup     => JSON::PP::true,
            aggregates => \@additive_aggs,
        };

        $pg_spy->reset_log;
        my $pg_res = post( $pg_spa, req($state) );
        is $pg_res->{status}, 200, "PG $label all-additive rollup succeeds";
        is scalar( @{ $pg_spy->query_log } ), 1, "PG $label executes exactly 1 query";
        like $pg_spy->query_log->[0], qr/\bGROUP BY\b/i, "PG $label SQL contains GROUP BY";
        unlike $pg_spy->query_log->[0], qr/\bROLLUP\b/i, "PG $label SQL has no ROLLUP";
        unlike $pg_spy->query_log->[0], qr/\bGROUPING\s*\(/i, "PG $label SQL has no GROUPING()";

        $native_pg_spy->reset_log;
        my $native_res = post( $native_pg_spa, req($state) );
        is $native_res->{status}, 200, "Native $label all-additive rollup succeeds";
        is scalar( @{ $native_pg_spy->query_log } ), 1, "Native $label executes exactly 1 query";
        like $native_pg_spy->query_log->[0], qr/\bGROUP BY ROLLUP\s*\(/i,
            "Native $label SQL uses GROUP BY ROLLUP";

        is_deeply $pg_res->{json}, $native_res->{json},
            "$label: PG additive path returns identical payload to native ROLLUP path";

        # Verify NULL group values are distinct from subtotal and grand total rows.
        my $rows = $pg_res->{json}{rows};
        my $meta = $pg_res->{json}{rowMeta};
        my $n    = scalar @$groups;
        is $meta->[0]{rollupLevel}, $n, "$label: leading real-NULL row is detail level $n";
        is $meta->[0]{rollupKind}, 'detail', "$label: leading real-NULL row has kind detail";
        is $rows->[0]{'source.status'}, undef, "$label: leading detail row preserves NULL status";
        is $meta->[-1]{rollupLevel}, 0, "$label: last row is grand total level 0";
        is $meta->[-1]{rollupKind}, 'total', "$label: last row has kind total";
        is $rows->[-1]{order_count}, 10, "$label: grand total count is 10";
        is $rows->[-1]{items_sum}, 29, "$label: grand total items_sum is 29";
        is $rows->[-1]{subtotal_sum}, '149', "$label: grand total decimal subtotal_sum is exact 149";
        is $rows->[-1]{discount_sum}, 21, "$label: grand total discount_sum is 21";
        is $rows->[-1]{items_min}, 1, "$label: grand total items_min is 1";
        is $rows->[-1]{items_max}, 6, "$label: grand total items_max is 6";
        is $rows->[-1]{fast_count}, 5, "$label: grand total true_count is 5";
        is $rows->[-1]{std_count}, 5, "$label: grand total false_count is 5";
    }
};

subtest 'PostgreSQL keeps single-query native ROLLUP for avg and count_distinct' => sub {
    for my $case (
        [ 'avg',            { field => 'source.item_count',    function => 'avg',            alias => 'avg_items' } ],
        [ 'count_distinct', { field => 'source.customer_code', function => 'count_distinct', alias => 'uniq_customers' } ],
        [ 'true_percentage',{ field => 'source.expedited',     function => 'true_percentage',alias => 'fast_pct' } ],
      )
    {
        my ( $label, $non_additive ) = @$case;
        my $state = {
            groupBy    => [ 'source.status', 'source.channel' ],
            rollup     => JSON::PP::true,
            aggregates => [
                { field => 'source.id', function => 'count', alias => 'order_count' },
                $non_additive,
            ],
        };

        $pg_spy->reset_log;
        my $res = post( $pg_spa, req($state) );
        is $res->{status}, 200, "PG rollup with $label succeeds";
        is scalar( @{ $pg_spy->query_log } ), 1, "PG rollup with $label runs 1 query";
        like $pg_spy->query_log->[0], qr/\bGROUP BY ROLLUP\s*\(/i,
            "PG rollup with $label emits native GROUP BY ROLLUP";
        like $pg_spy->query_log->[0], qr/\bGROUPING\s*\(/i,
            "PG rollup with $label emits GROUPING()";
    }
};

subtest 'adapters answering no to prefers_additive_rollup keep native ROLLUP (including DuckDB)' => sub {
    my $state = {
        groupBy    => [ 'source.status', 'source.channel' ],
        rollup     => JSON::PP::true,
        aggregates => [
            { field => 'source.id',         function => 'count', alias => 'order_count' },
            { field => 'source.item_count', function => 'sum',   alias => 'items_sum' },
            { field => 'source.subtotal',   function => 'sum',   alias => 'subtotal_sum' },
        ],
    };

    $pg_spy->reset_log;
    my $pg_res = post( $pg_spa, req($state) );

    $duckdb_spy->reset_log;
    my $duck_res = post( $duckdb_spa, req($state) );
    is $duck_res->{status}, 200, 'DuckDB all-additive rollup succeeds';
    is scalar( @{ $duckdb_spy->query_log } ), 1, 'DuckDB all-additive rollup runs 1 query';
    like $duckdb_spy->query_log->[0], qr/\bGROUP BY ROLLUP\s*\(/i,
        'DuckDB keeps native GROUP BY ROLLUP for all-additive rollup';
    like $duckdb_spy->query_log->[0], qr/\bGROUPING\s*\(/i,
        'DuckDB emits GROUPING() marker for all-additive rollup';
    is_deeply $duck_res->{json}, $pg_res->{json},
        'DuckDB native ROLLUP matches PostgreSQL additive rollup identically';

    $native_pg_spy->reset_log;
    my $native_res = post( $native_pg_spa, req($state) );
    is scalar( @{ $native_pg_spy->query_log } ), 1, 'native-preferring PG override runs 1 query';
    like $native_pg_spy->query_log->[0], qr/\bGROUP BY ROLLUP\s*\(/i,
        'native-preferring PG override keeps native GROUP BY ROLLUP';
    is_deeply $native_res->{json}, $pg_res->{json},
        'native-preferring PG override matches default PG additive rollup identically';
};

subtest 'equivalence on empty result set and at the groups limit' => sub {
    my $empty_filter = {
        conjunction => 'and',
        items       => [ { field => 'source.id', operator => 'equals', value => -1 } ],
    };
    my $empty_state = {
        groupBy    => [ 'source.status', 'source.channel', 'source.tier' ],
        rollup     => JSON::PP::true,
        aggregates => [
            { field => 'source.id',         function => 'count',       alias => 'n' },
            { field => 'source.item_count', function => 'sum',         alias => 'items_sum' },
            { field => 'source.discount',   function => 'sum',         alias => 'discount_nz', ignoreNulls => JSON::PP::true },
            { field => 'source.item_count', function => 'min',         alias => 'items_min' },
            { field => 'source.item_count', function => 'max',         alias => 'items_max' },
            { field => 'source.expedited',  function => 'true_count',  alias => 'fast_n' },
            { field => 'source.expedited',  function => 'false_count', alias => 'std_n' },
        ],
    };

    $pg_spy->reset_log;
    my $pg_empty = post( $pg_spa, req( $empty_state, filters => $empty_filter ) );
    $native_pg_spy->reset_log;
    my $native_empty = post( $native_pg_spa, req( $empty_state, filters => $empty_filter ) );

    is $pg_empty->{status}, 200, 'PG empty additive rollup succeeds';
    is scalar( @{ $pg_spy->query_log } ), 1, 'PG empty additive rollup runs 1 query';
    unlike $pg_spy->query_log->[0], qr/\bROLLUP\b/i, 'PG empty additive rollup omits ROLLUP';
    like $native_pg_spy->query_log->[0], qr/\bGROUP BY ROLLUP\s*\(/i, 'Native empty rollup uses ROLLUP';
    is_deeply $pg_empty->{json}, $native_empty->{json},
        'empty result rollup matches identically between additive and native paths';
    is_deeply $pg_empty->{json}{rows}, [
        {
            'source.status'  => undef,
            'source.channel' => undef,
            'source.tier'    => undef,
            n                => 0,
            items_sum        => undef,
            discount_nz      => undef,
            items_min        => undef,
            items_max        => undef,
            fast_n           => 0,
            std_n            => 0,
        }
    ], 'empty result emits 0 for counts and undef for sum/min/max';
    is_deeply $pg_empty->{json}{rowMeta},
        [ { rollupLevel => 0, rollupKind => 'total', drilldowns => [] } ],
        'empty result rowMeta is level 0 total';

    # (status, channel) has 8 detail groups + 4 status subtotals + 1 grand total = 13 rows.
    my $limit_state = {
        groupBy    => [ 'source.status', 'source.channel' ],
        rollup     => JSON::PP::true,
        aggregates => [ { field => 'source.id', function => 'count', alias => 'n' } ],
    };
    my $pg_at_limit     = make_spa( $pg_spy,        limits => { groups => 13 } );
    my $native_at_limit = make_spa( $native_pg_spy, limits => { groups => 13 } );

    $pg_spy->reset_log;
    my $pg_ok = post( $pg_at_limit, req($limit_state) );
    $native_pg_spy->reset_log;
    my $native_ok = post( $native_at_limit, req($limit_state) );
    is $pg_ok->{status}, 200, 'PG additive rollup succeeds at exact groups limit (13)';
    is $pg_ok->{json}{page}{totalRows}, 13, 'returns all 13 rollup rows at exact limit';
    unlike $pg_spy->query_log->[0], qr/\bROLLUP\b/i, 'at-limit PG query omits ROLLUP';
    is_deeply $pg_ok->{json}, $native_ok->{json}, 'exact groups limit produces identical payload';

    # Limit = 12: detail rows (8) fit, but subtotals + grand total (13) exceed limit.
    my $pg_under     = make_spa( $pg_spy,        limits => { groups => 12 } );
    my $native_under = make_spa( $native_pg_spy, limits => { groups => 12 } );
    my $pg_refused     = post( $pg_under,     req($limit_state) );
    my $native_refused = post( $native_under, req($limit_state) );
    is $pg_refused->{status}, 422, 'PG additive rollup refuses 13 rollup rows at limit 12';
    is $native_refused->{status}, 422, 'Native rollup refuses 13 rollup rows at limit 12';
    is $pg_refused->{json}{error}{code}, 'too_many_groups', 'wire error code is too_many_groups';
    is $pg_refused->{json}{error}{details}{limit}, 12, 'wire error details carries limit 12';
    like $pg_refused->{json}{error}{message}, qr/more than 12 groups/, 'wire message names the group limit';
    is_deeply $pg_refused->{json}, $native_refused->{json},
        'Too many groups refusal payload is identical across additive and native paths';

    my $pg_err = do { local $@; eval { $pg_under->query( req($limit_state) ) }; $@ };
    my $nat_err = do { local $@; eval { $native_under->query( req($limit_state) ) }; $@ };
    is $pg_err->code,    'spa_wire', 'additive direct query throws typed spa_wire refusal';
    is $pg_err->details->{code}, 'too_many_groups', 'additive direct query refusal code is too_many_groups';
    like $pg_err->message, qr/more than 12 groups/, 'additive direct query message names the limit';
    is $nat_err->code,    $pg_err->code,      'native direct query error code matches';
    is $nat_err->message, $pg_err->message,   'native direct query message matches';

    # Limit = 7: detail rows (8) already exceed limit.
    my $pg_detail_under     = make_spa( $pg_spy,        limits => { groups => 7 } );
    my $native_detail_under = make_spa( $native_pg_spy, limits => { groups => 7 } );
    my $pg_d_ref     = post( $pg_detail_under,     req($limit_state) );
    my $native_d_ref = post( $native_detail_under, req($limit_state) );
    is $pg_d_ref->{status}, 422, 'PG additive rollup refuses when detail groups exceed limit';
    is_deeply $pg_d_ref->{json}, $native_d_ref->{json},
        'detail-level Too many groups refusal is identical across both paths';
};

subtest 'live PostgreSQL additive preference and exact native parity on orders' => sub {
    plan skip_all => 'SELECTO_PERL_TEST_POSTGRES_URL not configured'
      unless TestPostgreSQL->configured && eval { require DBD::Pg; 1 };

    my $pg_dbh = TestPostgreSQL->connect;
    my $schema = 'selecto_spa_orders_rollup_' . $$ . '_' . int( rand(1_000_000) );
    $pg_dbh->do(qq{CREATE SCHEMA "$schema"});
    $pg_dbh->do(qq{SET search_path TO "$schema"});

    my $ok = eval {
        $pg_dbh->do(<<'SQL');
CREATE TABLE orders (
    id INTEGER PRIMARY KEY,
    status TEXT,
    channel TEXT,
    tier TEXT,
    item_count INTEGER,
    subtotal NUMERIC(10, 2),
    discount INTEGER,
    expedited BOOLEAN,
    ordered_on DATE,
    customer_code TEXT
)
SQL
        for my $r (@seed_rows) {
            my @vals = @$r;
            $vals[7] = $vals[7] ? 't' : 'f';
            $pg_dbh->do(
                'INSERT INTO orders VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
                undef, @vals
            );
        }

        {
            package LiveOrdersPGAdapter;
            use Mojo::Base 'Selecto::PostgreSQL', -signatures;
            has query_log => sub { [] };
            sub supports ( $self, $feature ) {
                return 1 if "$feature" eq 'canonical_values';
                return $self->SUPER::supports($feature);
            }
            sub execute_query ( $self, $statement, @rest ) {
                push @{ $self->query_log }, $statement->sql;
                return $self->SUPER::execute_query( $statement, @rest );
            }
            sub reset_log ($self) { $self->query_log( [] ) }
            BEGIN { $INC{'LiveOrdersPGAdapter.pm'} = __FILE__ }
        }
        {
            package LiveOrdersNativePGAdapter;
            use Mojo::Base 'LiveOrdersPGAdapter', -signatures;
            sub prefers_additive_rollup ($self) { return 0; }
        }

        my $live_add_adapter = LiveOrdersPGAdapter->new( dbh => $pg_dbh );
        my $live_nat_adapter = LiveOrdersNativePGAdapter->new( dbh => $pg_dbh );
        my $live_add_spa     = make_spa($live_add_adapter);
        my $live_nat_spa     = make_spa($live_nat_adapter);

        my @additive_aggs = (
            { field => 'source.id',         function => 'count',       alias => 'order_count' },
            { field => 'source.item_count', function => 'sum',         alias => 'items_sum' },
            { field => 'source.subtotal',   function => 'sum',         alias => 'subtotal_sum' },
            { field => 'source.discount',   function => 'sum',         alias => 'discount_sum' },
            { field => 'source.discount',   function => 'sum',         alias => 'discount_nz', ignoreNulls => JSON::PP::true },
            { field => 'source.item_count', function => 'min',         alias => 'items_min' },
            { field => 'source.item_count', function => 'max',         alias => 'items_max' },
            { field => 'source.expedited',  function => 'true_count',  alias => 'fast_count' },
            { field => 'source.expedited',  function => 'false_count', alias => 'std_count' },
        );

        for my $case (
            [ '1 group',  ['source.status'] ],
            [ '2 groups', [ 'source.status', 'source.channel' ] ],
            [ '3 groups', [ 'source.status', 'source.channel', 'source.tier' ] ],
          )
        {
            my ( $label, $groups ) = @$case;
            my $state = {
                groupBy    => $groups,
                rollup     => JSON::PP::true,
                aggregates => \@additive_aggs,
            };

            $live_add_adapter->reset_log;
            my $add_res = post( $live_add_spa, req($state) );
            is $add_res->{status}, 200, "live PG $label additive rollup succeeds";
            is scalar( @{ $live_add_adapter->query_log } ), 1, "live PG $label additive runs 1 query";
            like $live_add_adapter->query_log->[0], qr/\bGROUP BY\b/i, "live PG $label emits GROUP BY";
            unlike $live_add_adapter->query_log->[0], qr/\bROLLUP\b/i, "live PG $label omits ROLLUP";

            $live_nat_adapter->reset_log;
            my $nat_res = post( $live_nat_spa, req($state) );
            is $nat_res->{status}, 200, "live PG $label native ROLLUP succeeds";
            like $live_nat_adapter->query_log->[0], qr/\bGROUP BY ROLLUP\s*\(/i,
                "live PG $label native override emits GROUP BY ROLLUP";

            is_deeply $add_res->{json}, $nat_res->{json},
                "live PG $label: additive and native ROLLUP produce identical payloads";
        }

        # Non-additive still uses native ROLLUP on live PostgreSQL.
        $live_add_adapter->reset_log;
        my $nonadd_res = post(
            $live_add_spa,
            req(
                {
                    groupBy    => [ 'source.status', 'source.channel' ],
                    rollup     => JSON::PP::true,
                    aggregates => [
                        { field => 'source.id',            function => 'count',          alias => 'n' },
                        { field => 'source.item_count',    function => 'avg',            alias => 'avg_items' },
                        { field => 'source.customer_code', function => 'count_distinct', alias => 'uniq_cust' },
                    ],
                }
            )
        );
        is $nonadd_res->{status}, 200, 'live PG non-additive rollup succeeds';
        is scalar( @{ $live_add_adapter->query_log } ), 1, 'live PG non-additive rollup runs 1 query';
        like $live_add_adapter->query_log->[0], qr/\bGROUP BY ROLLUP\s*\(/i,
            'live PG non-additive rollup keeps native GROUP BY ROLLUP';
        is $nonadd_res->{json}{rows}[-1]{uniq_cust}, 5, 'live PG grand total count_distinct is 5';

        # Empty result parity on live PostgreSQL.
        my $empty_req = req(
            {
                groupBy    => [ 'source.status', 'source.channel' ],
                rollup     => JSON::PP::true,
                aggregates => \@additive_aggs,
            },
            filters => {
                conjunction => 'and',
                items       => [ { field => 'source.id', operator => 'equals', value => -1 } ],
            },
        );
        $live_add_adapter->reset_log;
        my $live_add_empty = post( $live_add_spa, $empty_req );
        $live_nat_adapter->reset_log;
        my $live_nat_empty = post( $live_nat_spa, $empty_req );
        unlike $live_add_adapter->query_log->[0], qr/\bROLLUP\b/i,
            'live PG empty all-additive rollup omits ROLLUP';
        like $live_nat_adapter->query_log->[0], qr/\bGROUP BY ROLLUP\s*\(/i,
            'live PG empty native rollup uses ROLLUP';
        is_deeply $live_add_empty->{json}, $live_nat_empty->{json},
            'live PG empty result matches identically between additive and native paths';

        # Groups limit parity on live PostgreSQL (13 rows total).
        my $limit_state = {
            groupBy    => [ 'source.status', 'source.channel' ],
            rollup     => JSON::PP::true,
            aggregates => [ { field => 'source.id', function => 'count', alias => 'n' } ],
        };
        my $live_add_13 = make_spa( $live_add_adapter, limits => { groups => 13 } );
        my $live_nat_13 = make_spa( $live_nat_adapter, limits => { groups => 13 } );
        is_deeply post( $live_add_13, req($limit_state) )->{json},
            post( $live_nat_13, req($limit_state) )->{json},
            'live PG exact groups limit (13) matches identically';

        my $live_add_12 = make_spa( $live_add_adapter, limits => { groups => 12 } );
        my $live_nat_12 = make_spa( $live_nat_adapter, limits => { groups => 12 } );
        my $r_add = post( $live_add_12, req($limit_state) );
        my $r_nat = post( $live_nat_12, req($limit_state) );
        is $r_add->{status}, 422, 'live PG additive refuses at limit 12';
        is_deeply $r_add->{json}, $r_nat->{json},
            'live PG Too many groups refusal matches identically';

        1;
    };
    my $err = $@;
    eval { $pg_dbh->do(qq{DROP SCHEMA IF EXISTS "$schema" CASCADE}) };
    $pg_dbh->disconnect;
    die $err unless $ok;
};

done_testing;
