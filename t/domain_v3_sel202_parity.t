use 5.034;
use strict;
use warnings;
use Test::More;
use DBI        ();
use JSON::PP   ();
use Scalar::Util qw(blessed);
use Selecto::Action             ();
use Selecto::API                ();
use Selecto::API::EngineHandler ();
use Selecto::Domain             ();
use Selecto::Engine             ();
use Selecto::Expression         ();
use Selecto::Query              ();
use Selecto::SQLite             ();
use Selecto::Write              ();

my $T = JSON::PP::true;
my $F = JSON::PP::false;
my $E = 'Selecto::Expression';

sub err_code (&) {
    my ($fn) = @_;
    return 'ok' if eval { $fn->(); 1 };
    my $e = $@;
    return blessed($e) && $e->isa('Selecto::Error') ? $e->code : "died: $e";
}

# 1. write_only behaves identically to hidden in reads, while staying writable
subtest 'write_only behaves like hidden in reads and stays writable' => sub {
    my $dbh     = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1 } );
    my $adapter = Selecto::SQLite->new( dbh => $dbh );
    $dbh->do('CREATE TABLE users (id INTEGER PRIMARY KEY, tenant_id INTEGER, name TEXT, secret TEXT, pin TEXT)');
    $dbh->do("INSERT INTO users VALUES (1, 10, 'Ada', 'top', '4711')");

    my $dom = Selecto::Domain->parse(
        {
            schema_version => 3,
            name           => 'users_wo',
            source         => {
                source_table => 'users',
                primary_key  => 'id',
                rows         => { tenant => 'tenant_id' },
                columns      => {
                    id        => { type => 'bigint', write => ['insert'] },
                    tenant_id => { type => 'bigint' },
                    name      => { type => 'string', write => [ 'insert', 'update' ] },
                    secret    => { type => 'string', hidden => $T },
                    pin       => { type => 'string', write_only => $T, write => [ 'insert', 'update' ] },
                },
            },
            writes => {
                insert => { returning => 'all' },
                update => { returning => 'all' },
            },
        }
    );

    ok( !$dom->field_is_public('secret'), 'hidden field_is_public is false' );
    ok( !$dom->field_is_public('pin'),    'write_only field_is_public is false' );
    ok( $dom->field_is_authored_hidden('pin'), 'write_only field_is_authored_hidden is true' );

    my $eng = Selecto::Engine->new( domain => $dom, adapter => $adapter, scope => { tenant => 10 } );
    for my $col (qw(secret pin)) {
        is( err_code { $eng->all( $eng->query->select($col) ) }, 'hidden_field', "select $col -> hidden_field" );
        is( err_code { $eng->all( $eng->query->select('name')->where( $E->eq( $col, 'x' ) ) ) },
            'hidden_field', "filter $col -> hidden_field" );
        is( err_code { $eng->all( $eng->query->select('name')->order_by( $col, 'asc' ) ) },
            'hidden_field', "order_by $col -> hidden_field" );
        is( err_code { $eng->all( $eng->query->select($col)->group_by($col) ) },
            'hidden_field', "group_by $col -> hidden_field" );
        is( err_code { $eng->all( $eng->query->select( $E->count_field($col) ) ) },
            'hidden_field', "aggregate $col -> hidden_field" );
    }

    # EngineHandler write CAN write pin (write_only), returns all without pin, refuses returning => ['pin']
    my $handler = Selecto::API::EngineHandler->new;
    my $upd = $handler->write(
        $eng,
        {
            operation   => 'update',
            assignments => { pin => '9999' },
            filters     => [ { field => 'id', op => 'eq', value => 1 } ],
            returning   => ['name'],
        }
    );
    is( $upd->{affected_rows}, 1, 'API write accepts write_only assignment' );
    is( $dbh->selectrow_array('SELECT pin FROM users WHERE id = 1'), '9999', 'write_only value stored' );
    is(
        err_code {
            $handler->write(
                $eng,
                {
                    operation   => 'update',
                    assignments => { name => 'Ada2' },
                    filters     => [ { field => 'id', op => 'eq', value => 1 } ],
                    returning   => ['pin'],
                }
            );
        },
        'field_not_public',
        'API write refuses returning write_only field'
    );
};

# 2. Selecto::Action->prerequisites retains nested and/or/not/exists and column-to-column comparisons
subtest 'Selecto::Action->prerequisites preserves nested conditions and column-to-column comparisons' => sub {
    my $dom = Selecto::Domain->parse(
        {
            schema_version => 3,
            name           => 'orders_prereq',
            source         => {
                source_table => 'orders',
                primary_key  => 'id',
                rows         => 'shared',
                columns      => {
                    id     => { type => 'bigint' },
                    status => { type => 'string' },
                    total  => { type => 'integer' },
                    limit  => { type => 'integer' },
                    locked => { type => 'boolean' },
                },
            },
            actions => {
                approve => {
                    if => [
                        [ 'eq', 'status', 'open' ],
                        [ 'gt', 'total', [ 'field', 'limit' ] ],
                        [ 'or', [ [ 'eq', 'locked', $F ], [ 'is_null', 'locked' ] ] ],
                        [ 'not', [ 'eq', 'status', 'void' ] ],
                    ],
                    update => { status => 'approved' },
                },
            },
        }
    );

    my $prereqs = Selecto::Action->prerequisites( $dom, 'approve' );
    is( scalar(@$prereqs), 4, 'all 4 if clauses preserved (none dropped)' );
    is( $prereqs->[0]{type}, 'field_equals',     'simple eq preserved' );
    is( $prereqs->[1]{type}, 'field_comparison', 'column-to-column comparison preserved' );
    is( $prereqs->[1]{right_field}, 'limit',     'column-to-column right_field preserved' );
    is( $prereqs->[2]{type}, 'or',               'nested or preserved' );
    is( scalar( @{ $prereqs->[2]{conditions} } ), 2, 'nested or children preserved' );
    is( $prereqs->[3]{type}, 'not',              'nested not preserved' );
    is( $prereqs->[3]{condition}{field}, 'status', 'nested not inner condition preserved' );
    ok( exists $dom->fields->{can_approve}, 'derived can_approve column generated' );
};

# 3. Compiled writes.scope lists ALL declared scopes (not tenant only)
subtest 'compiled writes.scope includes all declared scopes' => sub {
    my $dom = Selecto::Domain->parse(
        {
            schema_version => 3,
            name           => 'scoped_items',
            source         => {
                source_table => 'items',
                primary_key  => 'id',
                rows         => { tenant => 'org_id', site => 'site_no', region => 'reg_id' },
                columns      => {
                    id      => { type => 'bigint', write => ['insert'] },
                    org_id  => { type => 'bigint' },
                    site_no => { type => 'bigint' },
                    reg_id  => { type => 'string' },
                    name    => { type => 'string', write => [ 'insert', 'update' ] },
                },
            },
            writes => { insert => {}, update => {} },
        }
    );
    my $wscope = $dom->contract->{writes}{scope};
    is( $wscope->{tenant}{field}, 'org_id',  'writes.scope.tenant present' );
    is( $wscope->{site}{field},   'site_no', 'writes.scope.site present' );
    is( $wscope->{region}{field}, 'reg_id',  'writes.scope.region present' );
};

# 4. QueryGuard enforces flags inside related collections & expression orders
subtest 'QueryGuard enforces flags in related collections and expression orders' => sub {
    my $dbh     = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1 } );
    my $adapter = Selecto::SQLite->new( dbh => $dbh );
    $dbh->do('CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, score INTEGER, secret_score INTEGER)');
    $dbh->do('CREATE TABLE lines (id INTEGER PRIMARY KEY, tenant_id INTEGER, order_id INTEGER, sku TEXT, cost INTEGER, secret_note TEXT)');
    $dbh->do('INSERT INTO orders VALUES (1, 10, 50, 99)');
    $dbh->do("INSERT INTO lines VALUES (1, 10, 1, 'A', 20, 'x')");

    my $dom = Selecto::Domain->parse(
        {
            schema_version => 3,
            name           => 'qg_orders',
            capabilities   => { view_secret => { operations => ['select'] } },
            source         => {
                source_table => 'orders',
                primary_key  => 'id',
                rows         => { tenant => 'tenant_id' },
                columns      => {
                    id           => { type => 'bigint' },
                    tenant_id    => { type => 'bigint' },
                    score        => { type => 'integer', sortable => $F },
                    secret_score => { type => 'integer', capability => 'view_secret' },
                },
                associations => {
                    lines => {
                        on          => { id => 'order_id' },
                        cardinality => 'many',
                        join        => 'left',
                        to          => {
                            source_table => 'lines',
                            primary_key  => 'id',
                            rows         => { tenant => 'tenant_id' },
                            columns      => {
                                id          => { type => 'bigint' },
                                tenant_id   => { type => 'bigint' },
                                order_id    => { type => 'bigint' },
                                sku         => { type => 'string', selectable => $F, filterable => $F, sortable => $F },
                                cost        => { type => 'integer', comparators => ['eq'], aggregate_functions => ['sum'] },
                                secret_note => { type => 'string', capability => 'view_secret' },
                            },
                        },
                    },
                },
            },
        }
    );

    my $eng = Selecto::Engine->new( domain => $dom, adapter => $adapter, scope => { tenant => 10 } );

    # Related collection checks: selectable, filterable, comparators, sortable, capability
    is(
        err_code { $eng->all( $eng->query->select( 'id', $E->related_collection( 'lines', ['sku'] ) ) ) },
        'invalid_query',
        'related_collection refuses selectable: false field'
    );
    is(
        err_code {
            $eng->all(
                $eng->query->select( 'id', $E->related_collection( 'lines', ['id'], filters => [ $E->eq( 'sku', 'A' ) ] ) )
            );
        },
        'invalid_query',
        'related_collection refuses filterable: false field in filters'
    );
    is(
        err_code {
            $eng->all(
                $eng->query->select( 'id', $E->related_collection( 'lines', ['id'], filters => [ $E->gt( 'cost', 10 ) ] ) )
            );
        },
        'invalid_query',
        'related_collection refuses disallowed comparator in filters'
    );
    is(
        err_code {
            $eng->all(
                $eng->query->select( 'id', $E->related_collection( 'lines', ['id'], order_by => [ [ 'sku', 'asc' ] ] ) )
            );
        },
        'invalid_query',
        'related_collection refuses sortable: false field in order_by'
    );
    is(
        err_code { $eng->all( $eng->query->select( 'id', $E->related_collection( 'lines', ['secret_note'] ) ) ) },
        'hidden_field',
        'related_collection refuses capability-gated field'
    );

    # Orders by expressions over sortable: false and capability-gated columns
    is(
        err_code {
            $eng->all( $eng->query->select('id')->order_by( $E->coalesce( $E->field('score'), $E->literal(0) ), 'asc' ) );
        },
        'invalid_query',
        'order_by expression over sortable: false column refused'
    );
    is(
        err_code {
            $eng->all( $eng->query->select('id')->order_by( $E->coalesce( $E->field('secret_score'), $E->literal(0) ), 'asc' ) );
        },
        'hidden_field',
        'order_by expression over capability-gated column refused'
    );
};

# 5. Optional action input omitted without default + transitions (action sets first value from NULL)
subtest 'optional action input omitted leaves column alone; action transitions from NULL' => sub {
    my $dbh     = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1 } );
    my $adapter = Selecto::SQLite->new( dbh => $dbh );
    $dbh->do('CREATE TABLE items (id INTEGER PRIMARY KEY, tenant_id INTEGER, status TEXT, amount INTEGER, note TEXT)');
    $dbh->do("INSERT INTO items VALUES (1, 10, NULL, 50, 'init')");

    my $dom = Selecto::Domain->parse(
        {
            schema_version => 3,
            name           => 'items_act',
            source         => {
                source_table => 'items',
                primary_key  => 'id',
                rows         => { tenant => 'tenant_id' },
                columns      => {
                    id        => { type => 'bigint', write => ['insert'] },
                    tenant_id => { type => 'bigint' },
                    status    => {
                        type        => 'string',
                        write       => [ 'insert', 'update' ],
                        transitions => { open => ['closed'], closed => [] },
                    },
                    amount => { type => 'integer', write => [ 'insert', 'update' ], default => 100 },
                    note   => { type => 'string',  write => [ 'insert', 'update' ] },
                },
            },
            writes  => { insert => {}, update => {} },
            actions => {
                revise => {
                    inputs => {
                        note   => { type => 'string', required => $T },
                        amount => { type => 'integer' },    # optional, NO default
                    },
                    update => {
                        note   => [ 'input', 'note' ],
                        amount => [ 'input', 'amount' ],
                    },
                },
                open_item => {
                    update => { status => 'open' },
                },
                create_item => {
                    inputs => {
                        id     => { type => 'bigint', required => $T },
                        amount => { type => 'integer' },
                    },
                    insert => {
                        id     => [ 'input', 'id' ],
                        amount => [ 'input', 'amount' ],
                    },
                },
            },
        }
    );

    my $eng = Selecto::Engine->new( domain => $dom, adapter => $adapter, scope => { tenant => 10 } );

    # Omitting optional input `amount` leaves 50 intact
    my $plan = $eng->plan_action( { action => 'revise', target => 1, inputs => { note => 'updated' } } );
    $eng->execute_action($plan);
    my ( $note, $amt ) = $dbh->selectrow_array('SELECT note, amount FROM items WHERE id = 1');
    is( $note, 'updated', 'required input applied' );
    is( $amt,  50,        'omitted optional input leaves column untouched (not nulled or refused)' );

    # Sending explicit undef empties `amount`
    my $plan_null = $eng->plan_action( { action => 'revise', target => 1, inputs => { note => 'cleared', amount => undef } } );
    $eng->execute_action($plan_null);
    ($amt) = $dbh->selectrow_array('SELECT amount FROM items WHERE id = 1');
    is( $amt, undef, 'explicit null input empties column' );

    # On insert, omitted optional input lets stored column default (100) apply
    my $ins_plan = $eng->plan_action( { action => 'create_item', inputs => { id => 2 } } );
    $eng->execute_action($ins_plan);
    ($amt) = $dbh->selectrow_array('SELECT amount FROM items WHERE id = 2');
    is( $amt, 100, 'insert action with omitted optional input receives stored column default' );

    # Ordinary update cannot step from NULL to 'open'
    is(
        err_code {
            $eng->write->update->assignments( status => 'open' )->filter( $E->eq( 'id', 1 ) )->execute;
        },
        'invalid_action_transition',
        'ordinary update refuses NULL -> open transition'
    );

    # Action CAN set first value from NULL to 'open'
    my $open_plan = $eng->plan_action( { action => 'open_item', target => 1 } );
    $eng->execute_action($open_plan);
    is( $dbh->selectrow_array('SELECT status FROM items WHERE id = 1'), 'open', 'action sets first transition value from NULL' );
};

# 6. Multi-hop exists withheld-row leak check + count of 0 rows + round
subtest 'multi-hop exists does not leak withheld rows; count of 0 returns 0; round' => sub {
    my $dbh     = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1 } );
    my $adapter = Selecto::SQLite->new( dbh => $dbh );
    $dbh->do('CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, price REAL)');
    $dbh->do('CREATE TABLE lines (id INTEGER PRIMARY KEY, tenant_id INTEGER, order_id INTEGER, buyer_id INTEGER)');
    $dbh->do('CREATE TABLE buyers (id INTEGER PRIMARY KEY, tenant_id INTEGER, name TEXT)');
    $dbh->do('CREATE TABLE visits (id INTEGER PRIMARY KEY, tenant_id INTEGER, buyer_id INTEGER, kind TEXT)');

    $dbh->do('INSERT INTO orders VALUES (1, 10, 19.99), (2, 10, 10.00)');
    $dbh->do('INSERT INTO buyers VALUES (1, 10, "Acme")');
    $dbh->do('INSERT INTO lines VALUES (1, 10, 1, 1)');
    $dbh->do("INSERT INTO visits VALUES (1, 10, 1, 'open'), (2, 10, 1, 'secret')");

    my $dom = Selecto::Domain->parse(
        {
            schema_version   => 3,
            name             => 'orders_exists_check',
            required_filters => [ [ 'eq', 'lines.buyer.visits.kind', 'open' ] ],
            source           => {
                source_table => 'orders',
                primary_key  => 'id',
                rows         => { tenant => 'tenant_id' },
                columns      => {
                    id        => { type => 'bigint' },
                    tenant_id => { type => 'bigint' },
                    price     => { type => 'decimal' },
                    tax       => {
                        type     => 'decimal',
                        computed => {
                            kind       => 'expression',
                            expression => [ 'round', [ 'multiply', [ 'field', 'price' ], [ 'literal', '0.075', 'decimal' ] ], 2 ],
                        },
                    },
                    line_count => {
                        type     => 'integer',
                        computed => {
                            kind        => 'association_aggregate',
                            association => 'lines',
                            function    => 'count',
                            field       => 'id',
                        },
                    },
                },
                associations => {
                    lines => {
                        to          => 'lines',
                        on          => { id => 'order_id' },
                        cardinality => 'many',
                        join        => 'left',
                    },
                },
            },
            schemas => {
                lines => {
                    source_table => 'lines',
                    primary_key  => 'id',
                    rows         => { tenant => 'tenant_id' },
                    columns      => {
                        id        => { type => 'bigint' },
                        tenant_id => { type => 'bigint' },
                        order_id  => { type => 'bigint' },
                        buyer_id  => { type => 'bigint' },
                    },
                    associations => {
                        buyer => {
                            to          => 'buyers',
                            on          => { buyer_id => 'id' },
                            cardinality => 'one',
                            join        => 'left',
                        },
                    },
                },
                buyers => {
                    source_table => 'buyers',
                    primary_key  => 'id',
                    rows         => { tenant => 'tenant_id' },
                    columns      => {
                        id        => { type => 'bigint' },
                        tenant_id => { type => 'bigint' },
                        name      => { type => 'string' },
                    },
                    associations => {
                        visits => {
                            to          => 'visits',
                            on          => { id => 'buyer_id' },
                            cardinality => 'many',
                            join        => 'left',
                        },
                    },
                },
                visits => {
                    source_table => 'visits',
                    primary_key  => 'id',
                    rows         => { tenant => 'tenant_id' },
                    columns      => {
                        id        => { type => 'bigint' },
                        tenant_id => { type => 'bigint' },
                        buyer_id  => { type => 'bigint' },
                        kind      => { type => 'string' },
                    },
                },
            },
        }
    );

    my $eng = Selecto::Engine->new( domain => $dom, adapter => $adapter, scope => { tenant => 10 } );

    # Caller asking exists lines where buyer.visits.kind = 'secret' MUST NOT see the withheld visit!
    my $secret = $eng->all(
        $eng->query->select('id')->where( $E->exists( 'lines', $E->eq( 'buyer.visits.kind', 'secret' ) ) )
    )->{rows};
    is_deeply( $secret, [], 'exists does not leak withheld visit row two many-hops away' );

    my $open = $eng->all(
        $eng->query->select( 'id', 'tax' )->where( $E->exists( 'lines', $E->eq( 'buyer.visits.kind', 'open' ) ) )
    )->{rows};
    is( scalar(@$open), 1, 'exists still finds visible open visit' );
    is( $open->[0][1] + 0, 1.5, '["round", value, 2] rounds 19.99 * 0.075 to 1.5' );

    # Count of 0 rows returns 0 (not NULL)
    my $no_rf_doc = $dom->as_document;
    delete $no_rf_doc->{required_filters};
    my $eng_plain = Selecto::Engine->new(
        domain  => Selecto::Domain->parse($no_rf_doc),
        adapter => $adapter,
        scope   => { tenant => 10 },
    );
    my $counts = $eng_plain->all( $eng_plain->query->select( 'id', 'line_count' )->order_by( 'id', 'asc' ) )->{rows};
    is_deeply( $counts, [ [ 1, 1 ], [ 2, 0 ] ], 'association_aggregate count of 0 rows returns 0 (not NULL)' );
};

# 7. Write filter groups (all/any/not), retry_key (unconfigured refused, configured replays/conflicts), host action_refused
subtest 'write filter groups, retry_key transactional storage, and host action_refused' => sub {
    my $dbh     = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1 } );
    my $adapter = Selecto::SQLite->new( dbh => $dbh );
    $dbh->do('CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, code TEXT, status TEXT, amount INTEGER)');
    $dbh->do('CREATE TABLE host_retry_keys (scope_key TEXT NOT NULL, retry_key TEXT NOT NULL, request_hash TEXT NOT NULL, response_json TEXT NOT NULL, PRIMARY KEY (scope_key, retry_key))');
    $dbh->do("INSERT INTO orders VALUES (1, 10, 'A-1', 'open', 50), (2, 10, 'B-2', 'open', 100), (3, 10, 'A-3', 'closed', 200)");

    my $dom = Selecto::Domain->parse(
        {
            schema_version => 3,
            name           => 'orders_wf',
            source         => {
                source_table => 'orders',
                primary_key  => 'id',
                rows         => { tenant => 'tenant_id' },
                columns      => {
                    id        => { type => 'bigint', write => ['insert'] },
                    tenant_id => { type => 'bigint' },
                    code      => { type => 'string', write => [ 'insert', 'update' ] },
                    status    => { type => 'string', write => [ 'insert', 'update' ] },
                    amount    => { type => 'integer', write => [ 'insert', 'update' ] },
                },
            },
            writes => {
                insert => { returning => 'all' },
                update => { bulk => $T, expected_cardinality => [ 'between', 1, 10 ] },
            },
            actions => {
                reserve => {
                    inputs => { qty => { type => 'integer', required => $T } },
                    host   => {
                        command  => 'reserve_stock',
                        refusals => { out_of_stock => 'Not enough stock available' },
                    },
                },
            },
        }
    );

    my $eng = Selecto::Engine->new( domain => $dom, adapter => $adapter, scope => { tenant => 10 } );

    # Write filter groups (any + not + starts_with + between) without bulk: true (expected_cardinality alone!)
    my $plain_handler = Selecto::API::EngineHandler->new;
    my $upd = $plain_handler->write(
        $eng,
        {
            operation      => 'update',
            assignments    => { status => 'checked' },
            expected_count => 2,
            filters        => [
                {
                    any => [
                        { field => 'code', op => 'starts_with', value => 'A-' },
                        { all => [ { field => 'amount', op => 'between', value => 90, end => 110 }, { not => { field => 'status', op => 'eq', value => 'closed' } } ] },
                    ]
                },
                { not => { field => 'status', op => 'eq', value => 'closed' } },
            ],
        }
    );
    is( $upd->{affected_rows}, 2, 'write filter groups (all/any/not/starts_with/between) + expected_cardinality without bulk works' );

    # Empty not_in refused; empty in under not refused
    is(
        err_code {
            $plain_handler->write(
                $eng,
                {
                    operation   => 'update',
                    assignments => { status => 'x' },
                    filters     => [ { field => 'code', op => 'not_in', value => [] } ],
                }
            );
        },
        'invalid_api_write',
        'not_in with empty list refused'
    );
    is(
        err_code {
            $plain_handler->write(
                $eng,
                {
                    operation   => 'update',
                    assignments => { status => 'x' },
                    filters     => [ { not => { field => 'code', op => 'in', value => [] } } ],
                }
            );
        },
        'invalid_api_write',
        'not around in with empty list refused'
    );

    # retry_key length validation (< 16 chars refused) and unconfigured table -> unsupported_feature
    my $rk1 = '5f0c9b1e-6a53-4a0e-9d0f-2f6b7d1c8a44';
    is(
        err_code {
            $plain_handler->write(
                $eng,
                {
                    operation   => 'insert',
                    retry_key   => 'short-key',
                    assignments => { id => 10, code => 'A-10', status => 'open', amount => 10 },
                    returning   => ['id'],
                }
            );
        },
        'invalid_api_write',
        'retry_key shorter than 16 chars refused with invalid_api_write'
    );
    is(
        err_code {
            $plain_handler->write(
                $eng,
                {
                    operation   => 'insert',
                    retry_key   => $rk1,
                    assignments => { id => 10, code => 'A-10', status => 'open', amount => 10 },
                    returning   => ['id'],
                }
            );
        },
        'unsupported_feature',
        'retry_key refused when retry_key_table is unconfigured'
    );

    # retry_key with host-configured table: repeated: true, live re-read, actor isolation, retry_key_reused (422)
    my $rk_handler = Selecto::API::EngineHandler->new( retry_key_table => 'host_retry_keys' );
    my $eng_alice = Selecto::Engine->new(
        domain  => $dom,
        adapter => $adapter,
        scope   => { tenant => 10 },
        context => { actor => 'alice' },
    );
    my $eng_bob = Selecto::Engine->new(
        domain  => $dom,
        adapter => $adapter,
        scope   => { tenant => 10 },
        context => { actor => 'bob' },
    );
    my $req = {
        operation   => 'insert',
        retry_key   => $rk1,
        assignments => { id => 10, code => 'A-10', status => 'open', amount => 10 },
        returning   => [ 'id', 'status' ],
    };
    my $first = $rk_handler->write( $eng_alice, $req );
    ok( !$first->{repeated}, 'first write does not set repeated' );
    $dbh->do("UPDATE orders SET status = 'updated_live' WHERE id = 10");
    my $again = $rk_handler->write( $eng_alice, $req );
    ok( $again->{repeated}, 'same retry_key sets repeated => true' );
    is( $again->{values}{status}, 'updated_live', 'retry_key replay re-reads live row values instead of stale cache' );
    is( $dbh->selectrow_array('SELECT COUNT(*) FROM orders WHERE id = 10'), 1, 'row inserted only once' );

    # Different actor (bob) with same retry_key runs his own write (does NOT get alice answer!)
    my $bob_req = {
        operation   => 'insert',
        retry_key   => $rk1,
        assignments => { id => 11, code => 'A-11', status => 'open', amount => 20 },
        returning   => ['id'],
    };
    my $bob_res = $rk_handler->write( $eng_bob, $bob_req );
    ok( !$bob_res->{repeated}, 'bob using alice retry_key executes his own write' );
    is( $bob_res->{values}{id}, 11, 'bob gets his own inserted row id' );

    # Alice reusing retry_key with different body -> retry_key_reused (422)
    is(
        err_code {
            $rk_handler->write(
                $eng_alice,
                {
                    operation   => 'insert',
                    retry_key   => $rk1,
                    assignments => { id => 12, code => 'A-12', status => 'open', amount => 30 },
                    returning   => ['id'],
                }
            );
        },
        'retry_key_reused',
        'same retry_key with different payload refused with retry_key_reused'
    );

    # API maps retry_key_reused to HTTP 422
    my $api = Selecto::API->new( domain => $dom );
    my $rk_http = $api->request(
        { method => 'POST', path => $api->base_path . '/write', body => {} },
        { write => sub { [ error => { code => 'retry_key_reused', message => 'reused', details => {} } ] } }
    );
    is( $rk_http->{status}, 422, 'retry_key_reused maps to HTTP 422' );

    # Host command refusal rolls back DB writes and throws action_refused with domain message
    my $plan = $eng->plan_action( { action => 'reserve', inputs => { qty => 99 } } );
    is(
        err_code { $eng->execute_action($plan) },
        'unsupported_feature',
        'host action without command_handler refuses with unsupported_feature'
    );
    eval {
        $eng->execute_action(
            $plan,
            command_handler => sub {
                $dbh->do("INSERT INTO orders VALUES (99, 10, 'TMP', 'open', 1)");
                return { refuse => 'out_of_stock' };
            },
        );
    };
    my $err = $@;
    is( ref($err) && $err->code, 'action_refused', 'host refusal throws action_refused' );
    is( $err->message, 'Not enough stock available', 'action_refused carries domain-declared refusal text' );
    is( $dbh->selectrow_array('SELECT COUNT(*) FROM orders WHERE id = 99'), 0, 'host refusal rolls back writes in same tx' );

    # API surface returns 422 with message + reason for action_refused, and retryable: false for DB-omitted 422
    my $ref_resp = $api->request(
        { method => 'POST', path => $api->base_path . '/write', body => {} },
        { write => sub { [ error => { code => 'action_refused', message => $err->message, details => $err->details } ] } }
    );
    is( $ref_resp->{status}, 422, 'action_refused maps to HTTP 422' );
    like( $ref_resp->{body}, qr/Not enough stock available/, 'action_refused HTTP body includes declared text' );
    like( $ref_resp->{body}, qr/"reason":"out_of_stock"/, 'action_refused HTTP body includes reason' );

    my $db_omit = $api->request(
        { method => 'POST', path => $api->base_path . '/write', body => {} },
        {
            write => sub {
                [
                    error => {
                        code    => 'cardinality_mismatch',
                        message => 'omitted by database trigger',
                        details => { expected => 1, db_omitted => 1, retryable => $F },
                    }
                ];
            }
        }
    );
    is( $db_omit->{status}, 422, 'DB-omitted write maps to HTTP 422' );
    like( $db_omit->{body}, qr/"retryable":false/, 'proven DB-omitted 422 write includes retryable: false' );
};

# ---------------------------------------------------------------------------
# 8. Adversarial review regressions (all 12 Claude SEL-202 findings)
# ---------------------------------------------------------------------------
subtest 'adversarial review regressions: upsert RF/transitions, host target/counts_as, Format 1/2 QueryGuard, can_<action> 3VL, site scopes, assoc RF, generated-PK child insert, filter types & hidden write filters' => sub {
    my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
    my $adapter = Selecto::SQLite->new( dbh => $dbh );

    # 8a. Upsert required_filters (single & composite PK) + upsert transitions + native hidden/write_only filter refusal + write filter type checks
    $dbh->do('CREATE TABLE items_rf (tenant_id INTEGER NOT NULL, id INTEGER NOT NULL, code TEXT NOT NULL, live INTEGER NOT NULL, status TEXT, memo TEXT, secret TEXT, pin TEXT, PRIMARY KEY (tenant_id, id), UNIQUE (tenant_id, code))');
    $dbh->do("INSERT INTO items_rf VALUES (1, 1, 'HIDDEN', 0, 'open', 'top-secret-memo', 's1', '1234')");
    $dbh->do("INSERT INTO items_rf VALUES (1, 2, 'SHOWN', 1, 'closed', 'visible-memo', 's2', '5678')");

    my $dom_rf = Selecto::Domain->parse(
        {
            schema_version => 3,
            name           => 'items_rf',
            required_filters => [ [ 'eq', 'live', 1 ] ],
            source         => {
                source_table => 'items_rf',
                primary_key  => [ 'tenant_id', 'id' ],
                rows         => { tenant => 'tenant_id' },
                columns      => {
                    tenant_id => { type => 'bigint' },
                    id        => { type => 'bigint', write => ['insert'] },
                    code      => { type => 'string', write => ['insert'] },
                    live      => { type => 'integer', write => [ 'insert', 'update' ] },
                    status    => {
                        type        => 'string',
                        write       => [ 'insert', 'update' ],
                        transitions => { open => ['closed'], closed => [] },
                    },
                    memo   => { type => 'string', write => [ 'insert', 'update' ] },
                    secret => { type => 'string', hidden => $T },
                    pin    => { type => 'string', write => [ 'insert', 'update' ], write_only => $T },
                },
            },
            writes => {
                insert => { returning => 'all' },
                update => { returning => 'all' },
                upsert => { conflict_targets => [ ['code'], [ 'tenant_id', 'code' ] ], returning => 'all' },
            },
        }
    );
    my $eng_rf = Selecto::Engine->new( domain => $dom_rf, adapter => $adapter, scope => { tenant => 1 } );
    my $h_rf   = Selecto::API::EngineHandler->new;

    # Upsert cannot touch/revive hidden row OR leak its memo on composite PK!
    is(
        err_code {
            $h_rf->write(
                $eng_rf,
                {
                    operation       => 'upsert',
                    conflict_target => ['code'],
                    assignments     => { id => 99, code => 'HIDDEN', live => 1, status => 'open' },
                    returning       => ['memo'],
                }
            );
        },
        'database_unique_violation',
        'composite-PK upsert refuses hidden conflicting row with database_unique_violation (no memo leak)'
    );
    is( $dbh->selectrow_array("SELECT live FROM items_rf WHERE code = 'HIDDEN'"), 0, 'hidden row unchanged after refused upsert' );

    # Upsert cannot insert a new hidden row (even without returning!)
    is(
        err_code {
            $h_rf->write(
                $eng_rf,
                {
                    operation       => 'upsert',
                    conflict_target => ['code'],
                    assignments     => { id => 3, code => 'NEW-HIDDEN', live => 0, status => 'open' },
                }
            );
        },
        'write_scope_violation',
        'composite-PK upsert refuses inserting new row outside required_filters without returning'
    );
    is( $dbh->selectrow_array("SELECT COUNT(*) FROM items_rf WHERE code = 'NEW-HIDDEN'"), 0, 'new hidden row rolled back' );

    # Upsert cannot move a shown row out of required_filters
    is(
        err_code {
            $h_rf->write(
                $eng_rf,
                {
                    operation       => 'upsert',
                    conflict_target => ['code'],
                    assignments     => { id => 2, code => 'SHOWN', live => 0, status => 'closed' },
                }
            );
        },
        'write_scope_violation',
        'composite-PK upsert refuses moving shown row out of required_filters'
    );
    is( $dbh->selectrow_array("SELECT live FROM items_rf WHERE code = 'SHOWN'"), 1, 'shown row stayed live=1' );

    # Upsert enforces transitions (closed -> open refused!)
    is(
        err_code {
            $h_rf->write(
                $eng_rf,
                {
                    operation       => 'upsert',
                    conflict_target => ['code'],
                    assignments     => { id => 2, code => 'SHOWN', live => 1, status => 'open' },
                }
            );
        },
        'invalid_action_transition',
        'upsert enforces transitions (closed -> open refused)'
    );
    is( $dbh->selectrow_array("SELECT status FROM items_rf WHERE code = 'SHOWN'"), 'closed', 'status stayed closed' );

    # Native write refuses filtering by hidden or write_only column
    is(
        err_code {
            my $cmd = $eng_rf->write_command(
                operation   => 'update',
                assignments => { memo => 'x' },
                predicate   => $E->eq( 'secret', 's2' ),
            );
            $eng_rf->execute_write($cmd);
        },
        'hidden_field',
        'native write refuses filter on hidden column'
    );
    is(
        err_code {
            my $cmd = $eng_rf->write_command(
                operation   => 'update',
                assignments => { memo => 'x' },
                predicate   => $E->eq( 'pin', '5678' ),
            );
            $eng_rf->execute_write($cmd);
        },
        'hidden_field',
        'native write refuses filter on write_only column'
    );

    # Write filter type validation (starts_with on bigint, between text on bigint)
    is(
        err_code {
            $h_rf->write(
                $eng_rf,
                {
                    operation   => 'update',
                    assignments => { memo => 'x' },
                    filters     => [ { field => 'id', op => 'starts_with', value => '2' } ],
                }
            );
        },
        'invalid_api_write',
        'write filter refuses starts_with on bigint'
    );
    is(
        err_code {
            $h_rf->write(
                $eng_rf,
                {
                    operation   => 'update',
                    assignments => { memo => 'x' },
                    filters     => [ { field => 'id', op => 'between', value => 'abc', end => 5 } ],
                }
            );
        },
        'invalid_api_write',
        'write filter refuses text bound in between on bigint'
    );

    # 8b. command_handler & event_handler enforce target/tenant/site/if/required_filters/counts_as
    $dbh->do('CREATE TABLE jobs (id INTEGER PRIMARY KEY, tenant_id INTEGER, site_id INTEGER, live INTEGER, status TEXT, hold TEXT)');
    $dbh->do("INSERT INTO jobs VALUES (1, 1, 1, 1, 'open', NULL), (2, 2, 1, 1, 'open', 'ok'), (3, 1, 2, 1, 'open', 'ok'), (4, 1, 1, 0, 'open', 'ok'), (5, 1, 1, 1, 'closed', 'ok'), (6, 1, 1, 1, 'open', 'x'), (7, 1, 1, 1, 'open', 'ok')");

    my $dom_jobs = Selecto::Domain->parse(
        {
            schema_version   => 3,
            name             => 'jobs',
            required_filters => [ [ 'eq', 'live', 1 ] ],
            source           => {
                source_table => 'jobs',
                primary_key  => 'id',
                rows         => { tenant => 'tenant_id', site => 'site_id' },
                columns      => {
                    id        => { type => 'integer' },
                    tenant_id => { type => 'integer' },
                    site_id   => { type => 'integer' },
                    live      => { type => 'integer' },
                    status    => { type => 'string', transitions => { open => ['closed'], closed => [] } },
                    hold      => { type => 'string' },
                },
            },
            actions => {
                run_job => {
                    targets => { max => 1 },
                    if      => [ [ 'eq', 'status', 'open' ], [ 'not', [ 'eq', 'hold', 'x' ] ] ],
                    host    => { command => 'jobs.run', counts_as => 'update' },
                },
            },
        }
    );
    my $called = 0;
    my $eng_jobs = Selecto::Engine->new(
        domain          => $dom_jobs,
        adapter         => $adapter,
        scope           => { tenant => 1, site => 1 },
        command_handler => sub { $called++; return { ok => 1 } },
    );

    # can_run_job 3VL NULL check: row 1 has hold = NULL -> NOT(NULL = 'x') is UNKNOWN -> FALSE (0)!
    my $can_rows = $eng_jobs->all( $eng_jobs->query->select( 'id', 'can_run_job' )->order_by('id') )->{rows};
    my %can_map  = map { ( $_->[0] => ( $_->[1] ? 1 : 0 ) ) } @$can_rows;
    is( $can_map{1}, 0, 'can_<action> is 0 (false) for NOT(hold = x) when hold IS NULL (3VL)' );
    is( $can_map{6}, 0, 'can_<action> is 0 when hold = x' );
    is( $can_map{7}, 1, 'can_<action> is 1 when status=open and hold=ok' );

    for my $bad (
        [ 2,   'other tenant' ],
        [ 3,   'other site' ],
        [ 4,   'outside required_filters' ],
        [ 5,   'failing if (closed)' ],
        [ 1,   'failing if (NULL under NOT)' ],
        [ 999, 'non-existent target' ],
      )
    {
        my ( $tid, $label ) = @$bad;
        $called = 0;
        my $p = $eng_jobs->plan_action( { action => 'run_job', target => $tid } );
        is( err_code { $eng_jobs->execute_action($p) }, 'cardinality_mismatch', "host command refuses $label" );
        is( $called, 0, "command_handler NOT invoked for $label" );
    }

    # counts_as update post-check rolls back if handler moves row outside required_filters
    my $p_ok = $eng_jobs->plan_action( { action => 'run_job', target => 7 } );
    is(
        err_code {
            $eng_jobs->execute_action(
                $p_ok,
                command_handler => sub {
                    $dbh->do('UPDATE jobs SET live = 0 WHERE id = 7');
                    return { ok => 1 };
                },
            );
        },
        'write_scope_violation',
        'counts_as update rolls back when handler moves row outside required_filters'
    );
    is( $dbh->selectrow_array('SELECT live FROM jobs WHERE id = 7'), 1, 'rolled back live=1' );

    # 8c. Format 1/2 QueryGuard backwards compatibility
    require Selecto::Domain::Publication;
    my $dom_v1 = Selecto::Domain::Publication->parse(
        {
            schema_version => 2,
            name           => 'legacy_orders',
            source         => {
                source_table => 'leg_orders',
                primary_key  => 'id',
                columns      => {
                    id    => { type => 'integer' },
                    label => { type => 'string', sortable => $F },
                },
                associations => {
                    lines => {
                        queryable => 'lines',
                        field     => 'lines',
                        owner_key => 'id',
                        related_key => 'order_id',
                    },
                },
            },
            schemas => {
                lines => {
                    source_table => 'leg_lines',
                    primary_key  => 'id',
                    columns      => {
                        id       => { type => 'integer' },
                        order_id => { type => 'integer' },
                        qty      => { type => 'integer', selectable => $F, filterable => $F, sortable => $F },
                        note     => { type => 'string' },
                    },
                },
            },
            joins => {
                lines => { type => 'left' },
            },
        }
    );
    $dbh->do('CREATE TABLE leg_orders (id INTEGER PRIMARY KEY, label TEXT)');
    $dbh->do('CREATE TABLE leg_lines (id INTEGER PRIMARY KEY, order_id INTEGER, qty INTEGER, note TEXT)');
    $dbh->do("INSERT INTO leg_orders VALUES (1, 'L1')");
    $dbh->do("INSERT INTO leg_lines VALUES (10, 1, 5, 'n')");
    my $eng_v1 = Selecto::Engine->new( domain => $dom_v1, adapter => $adapter );
    my $q_v1 = $eng_v1->query
      ->select( 'id', $E->related_collection( 'lines', ['qty'], filters => [ [ 'qty', 5 ] ], order_by => [ [ 'qty', 'asc' ] ] ) )
      ->order_by( $E->coalesce( $E->field('label'), $E->literal('') ) );
    is( err_code { $eng_v1->all($q_v1) }, 'ok', 'Format 1/2 domain keeps backwards-compatible related_collection & order_by(coalesce)' );

    # 8d. tenants: "all" + secondary scope site:1 in related_collection & association_aggregate + assoc required_filters
    $dbh->do('CREATE TABLE sites_orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, site_id INTEGER)');
    $dbh->do('CREATE TABLE sites_lines (id INTEGER PRIMARY KEY, tenant_id INTEGER, site_id INTEGER, order_id INTEGER, amt INTEGER, active INTEGER)');
    $dbh->do('INSERT INTO sites_orders VALUES (1, 10, 1)');
    $dbh->do('INSERT INTO sites_lines VALUES (1, 10, 1, 1, 1, 1), (2, 10, 2, 1, 10, 1), (3, 10, 1, 1, 100, 0)');

    my $dom_sites = Selecto::Domain->parse(
        {
            schema_version   => 3,
            name             => 'sites_orders',
            tenants          => 'all',
            required_filters => [ [ 'eq', 'lines.active', 1 ] ],
            source           => {
                source_table => 'sites_orders',
                primary_key  => 'id',
                rows         => { tenant => 'tenant_id', site => 'site_id' },
                columns      => {
                    id        => { type => 'integer' },
                    tenant_id => { type => 'integer' },
                    site_id   => { type => 'integer' },
                    line_sum  => {
                        type     => 'integer',
                        computed => { kind => 'association_aggregate', association => 'lines', function => 'sum', field => 'amt' },
                    },
                },
                associations => {
                    lines => {
                        to          => 'lines',
                        on          => { id => 'order_id' },
                        join        => 'left',
                        cardinality => 'many',
                    },
                },
            },
            schemas => {
                lines => {
                    source_table => 'sites_lines',
                    primary_key  => 'id',
                    rows         => { tenant => 'tenant_id', site => 'site_id' },
                    columns      => {
                        id        => { type => 'integer' },
                        tenant_id => { type => 'integer' },
                        site_id   => { type => 'integer' },
                        order_id  => { type => 'integer' },
                        amt       => { type => 'integer' },
                        active    => { type => 'integer' },
                    },
                },
            },
        }
    );
    my $eng_sites = Selecto::Engine->new( domain => $dom_sites, adapter => $adapter, scope => { site => 1 } );
    my $sres = $eng_sites->all(
        $eng_sites->query->select( 'id', 'line_sum', $E->related_collection( 'lines', ['amt'] ) )
    )->{rows};
    is( $sres->[0][1], 1, 'association_aggregate under tenants:all + site:1 + assoc required_filter returns sum=1 (not 11 or 101)' );
    my $col_items = ref( $sres->[0][2] ) eq 'ARRAY' ? $sres->[0][2] : JSON::PP::decode_json( $sres->[0][2] );
    is_deeply( $col_items, [ { amt => 1 } ], 'related_collection under tenants:all + site:1 + assoc required_filter excludes site 2 and active=0' );

    # 8e. Generated-PK insert with child rows (rows below) enforces post-write required_filters and rolls back both!
    $dbh->do('CREATE TABLE gen_parents (id INTEGER PRIMARY KEY AUTOINCREMENT, tenant_id INTEGER, live INTEGER)');
    $dbh->do('CREATE TABLE gen_children (id INTEGER PRIMARY KEY AUTOINCREMENT, parent_id INTEGER, label TEXT)');
    my $dom_gen = Selecto::Domain->parse(
        {
            schema_version   => 3,
            name             => 'gen_parents',
            required_filters => [ [ 'eq', 'live', 1 ], [ 'exists', 'children', [ 'eq', 'label', 'kept' ] ] ],
            source           => {
                source_table => 'gen_parents',
                primary_key  => 'id',
                rows         => { tenant => 'tenant_id' },
                columns      => {
                    id        => { type => 'integer' },
                    tenant_id => { type => 'integer' },
                    live      => { type => 'integer', write => ['insert'] },
                },
                associations => {
                    children => {
                        to          => 'children',
                        on          => { id => 'parent_id' },
                        join        => 'left',
                        cardinality => 'many',
                        owned       => $T,
                        write       => ['insert'],
                        max_items   => 10,
                    },
                },
            },
            schemas => {
                children => {
                    source_table => 'gen_children',
                    primary_key  => 'id',
                    rows         => 'owned',
                    columns      => {
                        id        => { type => 'integer' },
                        parent_id => { type => 'integer' },
                        label     => { type => 'string', write => ['insert'] },
                    },
                },
            },
            writes => { insert => {} },
        }
    );
    my $eng_gen = Selecto::Engine->new( domain => $dom_gen, adapter => $adapter, scope => { tenant => 1 } );
    like(
        err_code {
            $h_rf->write(
                $eng_gen,
                {
                    operation   => 'insert',
                    assignments => { live => 0, children => [ { label => 'kept' } ] },
                }
            );
        },
        qr/\A(?:query_rule_violation|write_scope_violation)\z/,
        'generated-PK insert with child rows violating root required_filters refused'
    );
    is( $dbh->selectrow_array('SELECT COUNT(*) FROM gen_parents'),  0, 'parent row rolled back (root RF)' );
    is( $dbh->selectrow_array('SELECT COUNT(*) FROM gen_children'), 0, 'child row rolled back (root RF)' );
    is(
        err_code {
            $h_rf->write(
                $eng_gen,
                {
                    operation   => 'insert',
                    assignments => { live => 1, children => [ { label => 'orphan' } ] },
                }
            );
        },
        'write_scope_violation',
        'generated-PK insert with child rows violating exists required_filters refused post-write'
    );
    is( $dbh->selectrow_array('SELECT COUNT(*) FROM gen_parents'),  0, 'parent row rolled back (exists RF)' );
    is( $dbh->selectrow_array('SELECT COUNT(*) FROM gen_children'), 0, 'child row rolled back (exists RF)' );
    is(
        err_code {
            $h_rf->write(
                $eng_gen,
                {
                    operation   => 'insert',
                    assignments => { live => 1, children => [ { label => 'kept' } ] },
                }
            );
        },
        'ok',
        'generated-PK insert with child rows satisfying required_filters succeeds'
    );
    is( $dbh->selectrow_array('SELECT COUNT(*) FROM gen_parents'),  1, 'valid parent row committed' );
    is( $dbh->selectrow_array('SELECT COUNT(*) FROM gen_children'), 1, 'valid child row committed' );

    # 8f. Re-review findings: host counts_as insert/upsert key list, post-host rules & refers_to,
    #     citext/varchar write filters, retry_key update filter-change replay & error propagation,
    #     and can_<action> 3VL NULL for starts_with / between / col-to-col eq.
    $dbh->do('CREATE TABLE hc_customers (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, name TEXT)');
    $dbh->do("INSERT INTO hc_customers VALUES (1, 1, 'T1 Cust'), (2, 2, 'T2 Cust')");
    $dbh->do('CREATE TABLE hc_orders (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, customer_id INTEGER, qty INTEGER, lim INTEGER, code TEXT, st TEXT)');
    $dbh->do("INSERT INTO hc_orders VALUES (1, 1, 1, 10, NULL, NULL, 'open'), (2, 1, 1, NULL, 5, 'ab', 'open'), (3, 1, 1, 5, 5, 'ab', 'open')");

    my $dom_hc = Selecto::Domain->parse(
        {
            schema_version => 3,
            name           => 'hc_orders',
            source         => {
                source_table => 'hc_orders',
                primary_key  => 'id',
                rows         => { tenant => 'tenant_id' },
                columns      => {
                    id          => { type => 'integer', write => ['insert'] },
                    tenant_id   => { type => 'integer' },
                    customer_id => { type => 'integer', write => [ 'insert', 'update' ], refers_to => 'customers' },
                    qty         => {
                        type  => 'integer',
                        write => [ 'insert', 'update' ],
                        rules => [ { when => { not_null => $T }, between => { min => 1, max => 100 }, message => 'qty 1..100' } ],
                    },
                    lim  => { type => 'integer', write => [ 'insert', 'update' ] },
                    code => { type => 'citext',  write => [ 'insert', 'update' ] },
                    st   => { type => 'string',  write => [ 'insert', 'update' ] },
                },
            },
            schemas => {
                customers => {
                    source_table => 'hc_customers',
                    primary_key  => 'id',
                    rows         => { tenant => 'tenant_id' },
                    columns      => {
                        id        => { type => 'integer' },
                        tenant_id => { type => 'integer' },
                        name      => { type => 'string' },
                    },
                },
            },
            writes => {
                update => { returning => [ 'code', 'st' ] },
            },
            actions => {
                make_order => {
                    host => { command => 'orders.make', counts_as => 'insert' },
                },
                upsert_order => {
                    host => { command => 'orders.upsert', counts_as => 'upsert' },
                },
                edit_order => {
                    targets => { max => 1 },
                    host    => { command => 'orders.edit', counts_as => 'update' },
                },
                act_starts  => { targets => { max => 1 }, if => [ [ 'starts_with', 'code', 'a' ] ], update => { st => 'done' } },
                act_between => { targets => { max => 1 }, if => [ [ 'between', 'qty', 1, 20 ] ],   update => { st => 'done' } },
                act_colcmp  => { targets => { max => 1 }, if => [ [ 'eq', 'qty', [ 'field', 'lim' ] ] ], update => { st => 'done' } },
            },
        }
    );
    my $eng_hc = Selecto::Engine->new( domain => $dom_hc, adapter => $adapter, scope => { tenant => 1 }, context => { actor => 'alice' } );

    # 8f-1. Host counts_as insert/upsert MUST explicitly report complete PKs
    for my $bad_ret (
        [ 'undef',             sub { undef } ],
        [ 'empty hash {}',     sub { +{} } ],
        [ 'incomplete PK row', sub { +{ rows => [ { st => 'open' } ] } } ],
      )
    {
        my ( $lbl, $ret_fn ) = @$bad_ret;
        for my $aname (qw(make_order upsert_order)) {
            my $p = $eng_hc->plan_action( { action => $aname } );
            is(
                err_code {
                    $eng_hc->execute_action(
                        $p,
                        command_handler => sub {
                            $dbh->do("INSERT INTO hc_orders VALUES (99, 2, 2, 5, 5, 'x', 'open')");
                            return $ret_fn->();
                        },
                    );
                },
                'internal_failure',
                "host $aname returning $lbl refused with internal_failure"
            );
            is( $dbh->selectrow_array('SELECT COUNT(*) FROM hc_orders WHERE id = 99'), 0, "host $aname rolled back t2 row on $lbl" );
        }
    }
    # Explicit empty list [] is allowed for insert/upsert when 0 rows written
    is(
        err_code {
            $eng_hc->execute_action(
                $eng_hc->plan_action( { action => 'make_order' } ),
                command_handler => sub { return { rows => [] } },
            );
        },
        'ok',
        'host counts_as insert with explicit empty rows:[] succeeds'
    );

    # 8f-2. Post-host-command column rules (qty=-3) and refers_to (t2 customer_id=2)
    is(
        err_code {
            $eng_hc->execute_action(
                $eng_hc->plan_action( { action => 'make_order' } ),
                command_handler => sub {
                    $dbh->do("INSERT INTO hc_orders VALUES (91, 1, 1, -3, 5, 'x', 'open')");
                    return { rows => [ { id => 91 } ] };
                },
            );
        },
        'data_rule_failed',
        'host counts_as insert refuses column rule violation (qty=-3)'
    );
    is( $dbh->selectrow_array('SELECT COUNT(*) FROM hc_orders WHERE id = 91'), 0, 'rolled back qty=-3 insert' );

    is(
        err_code {
            $eng_hc->execute_action(
                $eng_hc->plan_action( { action => 'make_order' } ),
                command_handler => sub {
                    $dbh->do("INSERT INTO hc_orders VALUES (92, 1, 2, 5, 5, 'x', 'open')");
                    return { rows => [ { id => 92 } ] };
                },
            );
        },
        'database_foreign_key_violation',
        'host counts_as insert refuses cross-tenant refers_to (customer_id=2 of t2)'
    );
    is( $dbh->selectrow_array('SELECT COUNT(*) FROM hc_orders WHERE id = 92'), 0, 'rolled back cross-tenant insert' );

    is(
        err_code {
            $eng_hc->execute_action(
                $eng_hc->plan_action( { action => 'edit_order', target => 1 } ),
                command_handler => sub {
                    $dbh->do('UPDATE hc_orders SET qty = -3 WHERE id = 1');
                    return { ok => 1 };
                },
            );
        },
        'data_rule_failed',
        'host counts_as update refuses column rule violation (qty=-3)'
    );
    is( $dbh->selectrow_array('SELECT qty FROM hc_orders WHERE id = 1'), 10, 'rolled back qty=-3 update' );

    is(
        err_code {
            $eng_hc->execute_action(
                $eng_hc->plan_action( { action => 'edit_order', target => 1 } ),
                command_handler => sub {
                    $dbh->do('UPDATE hc_orders SET customer_id = 2 WHERE id = 1');
                    return { ok => 1 };
                },
            );
        },
        'database_foreign_key_violation',
        'host counts_as update refuses cross-tenant refers_to (customer_id=2 of t2)'
    );
    is( $dbh->selectrow_array('SELECT customer_id FROM hc_orders WHERE id = 1'), 1, 'rolled back cross-tenant update' );

    # 8f-3. Write filter text operators accepted on citext (Format 3) and varchar (Format 2)
    is(
        err_code {
            $h_rf->write(
                $eng_hc,
                {
                    operation   => 'update',
                    assignments => { st => 'checked' },
                    filters     => [
                        { field => 'id',   op => 'eq',          value => 3 },
                        { field => 'code', op => 'starts_with', value => 'a' },
                    ],
                }
            );
        },
        'ok',
        'Format 3 write filter accepts starts_with on citext column'
    );
    $dbh->do("UPDATE hc_orders SET st = 'open' WHERE id = 3");

    my $dom_v2_vc = Selecto::Domain::Publication->parse(
        {
            schema_version => 2,
            name           => 'v2_vc',
            source         => {
                source_table => 'v2_vc',
                primary_key  => 'id',
                columns      => {
                    id   => { type => 'integer' },
                    name => { type => 'varchar', write => ['update'] },
                    note => { type => 'string',  write => ['update'] },
                },
            },
            writes => {
                operations => { update => { enabled => $T, require_filter => $T } },
                fields     => { note => { updatable => $T }, name => { updatable => $T } },
            },
        }
    );
    $dbh->do('CREATE TABLE v2_vc (id INTEGER PRIMARY KEY, name TEXT, note TEXT)');
    $dbh->do("INSERT INTO v2_vc VALUES (1, 'alpha', 'old')");
    my $eng_v2_vc = Selecto::Engine->new( domain => $dom_v2_vc, adapter => $adapter );
    is(
        err_code {
            $h_rf->write(
                $eng_v2_vc,
                {
                    operation   => 'update',
                    assignments => { note => 'new' },
                    filters     => [
                        { field => 'id',   op => 'eq',          value => 1 },
                        { field => 'name', op => 'starts_with', value => 'al' },
                    ],
                }
            );
        },
        'ok',
        'Format 2 write filter accepts starts_with on varchar column'
    );

    # 8f-4. retry_key replay on update whose filter no longer matches + error propagation on replay read failure
    $dbh->do('CREATE TABLE hc_retry_keys (scope_key TEXT NOT NULL, retry_key TEXT NOT NULL, request_hash TEXT NOT NULL, response_json TEXT NOT NULL, PRIMARY KEY (scope_key, retry_key))');
    my $h_rk = Selecto::API::EngineHandler->new( retry_key_table => 'hc_retry_keys' );
    my $rk_upd_req = {
        operation   => 'update',
        retry_key   => 'update-filter-change-key-01',
        assignments => { st => 'closed' },
        filters     => [
            { field => 'id', op => 'eq', value => 3 },
            { field => 'st', op => 'eq', value => 'open' },
        ],
        returning => [ 'code', 'st' ],
    };
    my $r_first = $h_rk->write( $eng_hc, Selecto::Domain::V3::Decode->copy($rk_upd_req) );
    ok( !$r_first->{repeated}, 'first update with retry_key succeeds' );
    is_deeply( $r_first->{values}, { code => 'ab', st => 'closed' }, 'first update returns code & st' );
    my $r_again = $h_rk->write( $eng_hc, Selecto::Domain::V3::Decode->copy($rk_upd_req) );
    ok( $r_again->{repeated}, 'replay of filter-mutating update sets repeated=true' );
    is_deeply( $r_again->{values}, { code => 'ab', st => 'closed' }, 'replay returns live updated row even though st=open no longer matches and PK omitted from returning' );
    is_deeply( $r_again->{rows}, [ { code => 'ab', st => 'closed' } ], 'replay rows array populated' );

    # Replay read DB error must propagate (not be swallowed into rows:[])
    $dbh->do('DROP TABLE hc_orders');
    my $replay_err = err_code { $h_rk->write( $eng_hc, Selecto::Domain::V3::Decode->copy($rk_upd_req) ) };
    isnt( $replay_err, 'ok', 'retry_key replay propagates DB error instead of swallowing into rows:[]' );

    # 8f-5. can_<action> 3VL NULL for starts_with, between, and col-to-col eq
    $dbh->do('CREATE TABLE hc_orders (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, customer_id INTEGER, qty INTEGER, lim INTEGER, code TEXT, st TEXT)');
    $dbh->do("INSERT INTO hc_orders VALUES (1, 1, 1, 10, NULL, NULL, 'open'), (2, 1, 1, NULL, 5, 'ab', 'open'), (3, 1, 1, 5, 5, 'ab', 'open')");
    my $can_q = $eng_hc->all(
        $eng_hc->query->select( 'id', 'can_act_starts', 'can_act_between', 'can_act_colcmp' )->order_by('id')
    )->{rows};
    # Row 1: code=NULL, qty=10, lim=NULL -> starts=0, between=1, colcmp=0 (never undef!)
    ok( defined( $can_q->[0][1] ) && !$can_q->[0][1], 'can_<action> starts_with on NULL code is defined false (0)' );
    ok( defined( $can_q->[0][2] ) &&  $can_q->[0][2], 'can_<action> between on qty=10 is true (1)' );
    ok( defined( $can_q->[0][3] ) && !$can_q->[0][3], 'can_<action> col-to-col eq with lim=NULL is defined false (0)' );
    # Row 2: code='ab', qty=NULL, lim=5 -> starts=1, between=0, colcmp=0
    ok( defined( $can_q->[1][1] ) &&  $can_q->[1][1], 'can_<action> starts_with on code=ab is true (1)' );
    ok( defined( $can_q->[1][2] ) && !$can_q->[1][2], 'can_<action> between on qty=NULL is defined false (0)' );
    ok( defined( $can_q->[1][3] ) && !$can_q->[1][3], 'can_<action> col-to-col eq with qty=NULL is defined false (0)' );
    # Row 3: code='ab', qty=5, lim=5 -> all 1
    ok( $can_q->[2][1] && $can_q->[2][2] && $can_q->[2][3], 'can_<action> all true when non-null and matching' );
};

# ---------------------------------------------------------------------------
# 9. Live PostgreSQL adversarial suite (when SELECTO_PERL_TEST_POSTGRES_URL set)
# ---------------------------------------------------------------------------
if ( $ENV{SELECTO_PERL_TEST_POSTGRES_URL} ) {
    subtest 'live PostgreSQL: upsert required_filters, concurrent retry_key race, FOR UPDATE host action & generated-PK child insert' => sub {
        require Selecto::PostgreSQL;
        require IO::Pipe;
        my $url = $ENV{SELECTO_PERL_TEST_POSTGRES_URL};
        my $connect_pg = sub {
            my $u = $url;
            $u =~ s{\Apostgres(?:ql)?://}{} or die "bad pg url";
            my ( $auth, $rest ) = split( /\@/, $u, 2 );
            my ( $user, $pass ) = split( /:/, $auth // '', 2 );
            my ( $hp,   $db )   = split( m{/}, $rest // '', 2 );
            $db =~ s/\?.*// if defined $db;
            my ( $host, $port ) = split( /:/, $hp // '127.0.0.1', 2 );
            $port ||= 5432;
            my $dsn = "dbi:Pg:dbname=$db;host=$host;port=$port";
            return DBI->connect( $dsn, $user, $pass, { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
        };

        my $dbh = $connect_pg->();
        my $schema = 'sel202_pg_' . $$ . '_' . int( rand(100000) );
        $dbh->do("CREATE SCHEMA $schema");
        $dbh->do("SET search_path TO $schema");
        my $cleanup = sub {
            eval { $dbh->do("DROP SCHEMA IF EXISTS $schema CASCADE") };
        };
        my $adapter = Selecto::PostgreSQL->new( dbh => $dbh );
        my $h       = Selecto::API::EngineHandler->new( retry_key_table => 'selecto_retry_keys' );

        # 9a. Composite-PK upsert with required_filters + transitions on PG
        $dbh->do("CREATE TABLE $schema.pg_items (tenant_id INT NOT NULL, id INT NOT NULL, code TEXT NOT NULL, live INT NOT NULL, status TEXT, memo TEXT, PRIMARY KEY (tenant_id, id), UNIQUE (tenant_id, code))");
        $dbh->do("INSERT INTO $schema.pg_items VALUES (1, 1, 'HIDDEN', 0, 'open', 'secret-pg-memo'), (1, 2, 'SHOWN', 1, 'closed', 'ok-memo')");
        my $dom_pg = Selecto::Domain->parse(
            {
                schema_version   => 3,
                name             => 'pg_items',
                required_filters => [ [ 'eq', 'live', 1 ] ],
                source           => {
                    source_table => 'pg_items',
                    primary_key  => [ 'tenant_id', 'id' ],
                    rows         => { tenant => 'tenant_id' },
                    columns      => {
                        tenant_id => { type => 'integer' },
                        id        => { type => 'integer', write => ['insert'] },
                        code      => { type => 'string',  write => ['insert'] },
                        live      => { type => 'integer', write => [ 'insert', 'update' ] },
                        status    => { type => 'string',  write => [ 'insert', 'update' ], transitions => { open => ['closed'], closed => [] } },
                        memo      => { type => 'string',  write => [ 'insert', 'update' ] },
                    },
                },
                writes => {
                    insert => { returning => 'all' },
                    update => { returning => 'all' },
                    upsert => { conflict_targets => [ ['code'] ], returning => 'all' },
                },
            }
        );
        my $eng_pg = Selecto::Engine->new( domain => $dom_pg, adapter => $adapter, scope => { tenant => 1 }, context => { actor => 'alice' } );
        is(
            err_code {
                $h->write( $eng_pg, { operation => 'upsert', conflict_target => ['code'], assignments => { id => 99, code => 'HIDDEN', live => 1, status => 'open' }, returning => ['memo'] } );
            },
            'database_unique_violation',
            'PG composite-PK upsert refuses hidden conflicting row without memo leak'
        );
        is( $dbh->selectrow_array("SELECT live FROM $schema.pg_items WHERE code = 'HIDDEN'"), 0, 'PG hidden row unchanged' );
        is(
            err_code {
                $h->write( $eng_pg, { operation => 'upsert', conflict_target => ['code'], assignments => { id => 3, code => 'NEW-H', live => 0, status => 'open' } } );
            },
            'write_scope_violation',
            'PG composite-PK upsert refuses new row outside required_filters without returning'
        );
        is( $dbh->selectrow_array("SELECT COUNT(*) FROM $schema.pg_items WHERE code = 'NEW-H'"), 0, 'PG new hidden row rolled back' );
        is(
            err_code {
                $h->write( $eng_pg, { operation => 'upsert', conflict_target => ['code'], assignments => { id => 2, code => 'SHOWN', live => 1, status => 'open' } } );
            },
            'invalid_action_transition',
            'PG upsert enforces transitions (closed -> open refused)'
        );

        # 9b. Concurrent 2-process retry_key race on PG (pg_advisory_xact_lock serialization!)
        $dbh->do("CREATE TABLE $schema.selecto_retry_keys (scope_key TEXT NOT NULL, retry_key TEXT NOT NULL, request_hash TEXT NOT NULL, response_json TEXT NOT NULL, PRIMARY KEY (scope_key, retry_key))");
        $dbh->do("CREATE TABLE $schema.pg_rk_items (id INT GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY, tenant_id INT NOT NULL, note TEXT NOT NULL)");
        my $dom_rk = Selecto::Domain->parse(
            {
                schema_version => 3,
                name           => 'pg_rk_items',
                source         => {
                    source_table => 'pg_rk_items',
                    primary_key  => 'id',
                    rows         => { tenant => 'tenant_id' },
                    columns      => {
                        id        => { type => 'integer' },
                        tenant_id => { type => 'integer' },
                        note      => { type => 'string', write => ['insert'] },
                    },
                },
                writes => { insert => { returning => [ 'id', 'note' ] } },
            }
        );

        my $rk_val = 'pg-concurrent-retry-key-0001';
        my @pipes;
        my @pids;
        my $go_pipe = IO::Pipe->new;
        for my $worker ( 1, 2 ) {
            my $out = IO::Pipe->new;
            my $pid = fork();
            die "fork failed: $!" unless defined $pid;
            if ( $pid == 0 ) {
                $dbh->{InactiveDestroy} = 1;
                $out->writer;
                $go_pipe->reader;
                my $c_dbh = $connect_pg->();
                $c_dbh->do("SET search_path TO $schema");
                my $c_ad  = Selecto::PostgreSQL->new( dbh => $c_dbh );
                my $c_eng = Selecto::Engine->new(
                    domain  => $dom_rk,
                    adapter => $c_ad,
                    scope   => { tenant => 1 },
                    context => { actor => 'alice' },
                );
                my $c_h = Selecto::API::EngineHandler->new( retry_key_table => 'selecto_retry_keys' );
                # Wait for parent go signal so both hit PG simultaneously
                my $sig = <$go_pipe>;
                my $res = eval {
                    $c_h->write(
                        $c_eng,
                        {
                            operation   => 'insert',
                            retry_key   => $rk_val,
                            assignments => { note => 'race-once' },
                            returning   => [ 'id', 'note' ],
                        }
                    );
                };
                my $err = $@;
                my $payload = $err
                  ? { error => ( blessed($err) && $err->can('code') ? $err->code : "$err" ), msg => "$err" }
                  : { ok => 1, repeated => ( $res->{repeated} ? 1 : 0 ), id => $res->{values}{id} };
                print $out Cpanel::JSON::XS->new->encode($payload) . "\n";
                $c_dbh->disconnect;
                exit 0;
            }
            $out->reader;
            push @pipes, $out;
            push @pids,  $pid;
        }
        $go_pipe->writer;
        print $go_pipe "GO\nGO\n";
        close $go_pipe;

        my @results;
        for my $i ( 0 .. $#pipes ) {
            my $line = readline( $pipes[$i] );
            close $pipes[$i];
            waitpid( $pids[$i], 0 );
            push @results, Cpanel::JSON::XS->new->decode($line);
        }
        is( scalar( grep { $_->{ok} } @results ), 2, 'PG concurrent retry_key: both workers succeed with zero raw unique violations' )
          or diag( Cpanel::JSON::XS->new->encode( \@results ) );
        is( scalar( grep { $_->{repeated} } @results ), 1, 'PG concurrent retry_key: exactly one worker got repeated=true' );
        is( $results[0]{id}, $results[1]{id}, 'PG concurrent retry_key: both workers got the same created row id' );
        is( $dbh->selectrow_array("SELECT COUNT(*) FROM $schema.pg_rk_items"), 1, 'PG concurrent retry_key: exactly 1 row inserted (no duplicate!)' );

        # Actor isolation on PG: bob using same retry_key inserts his own row!
        my $eng_bob = Selecto::Engine->new( domain => $dom_rk, adapter => $adapter, scope => { tenant => 1 }, context => { actor => 'bob' } );
        my $bob_res = $h->write(
            $eng_bob,
            { operation => 'insert', retry_key => $rk_val, assignments => { note => 'race-once' }, returning => [ 'id', 'note' ] }
        );
        ok( !$bob_res->{repeated}, 'PG retry_key: bob is isolated from alice and executes his own write' );
        is( $dbh->selectrow_array("SELECT COUNT(*) FROM $schema.pg_rk_items"), 2, 'PG retry_key: bob inserted second row' );

        # 9c. Generated-PK insert with child rows violating exists required_filters on PG
        $dbh->do("CREATE TABLE $schema.pg_gp (id INT GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY, tenant_id INT NOT NULL, live INT NOT NULL)");
        $dbh->do("CREATE TABLE $schema.pg_gc (id INT GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY, parent_id INT NOT NULL REFERENCES $schema.pg_gp(id), label TEXT NOT NULL)");
        my $dom_pgp = Selecto::Domain->parse(
            {
                schema_version   => 3,
                name             => 'pg_gp',
                required_filters => [ [ 'eq', 'live', 1 ], [ 'exists', 'children', [ 'eq', 'label', 'kept' ] ] ],
                source           => {
                    source_table => 'pg_gp',
                    primary_key  => 'id',
                    rows         => { tenant => 'tenant_id' },
                    columns      => {
                        id        => { type => 'integer' },
                        tenant_id => { type => 'integer' },
                        live      => { type => 'integer', write => ['insert'] },
                    },
                    associations => {
                        children => { to => 'children', on => { id => 'parent_id' }, join => 'left', cardinality => 'many', owned => $T, write => ['insert'], max_items => 10 },
                    },
                },
                schemas => {
                    children => {
                        source_table => 'pg_gc',
                        primary_key  => 'id',
                        rows         => 'owned',
                        columns      => { id => { type => 'integer' }, parent_id => { type => 'integer' }, label => { type => 'string', write => ['insert'] } },
                    },
                },
                writes => { insert => {} },
            }
        );
        my $eng_pgp = Selecto::Engine->new( domain => $dom_pgp, adapter => $adapter, scope => { tenant => 1 } );
        is(
            err_code { $h->write( $eng_pgp, { operation => 'insert', assignments => { live => 1, children => [ { label => 'orphan' } ] } } ) },
            'write_scope_violation',
            'PG generated-PK child insert violating exists required_filters refused'
        );
        is( $dbh->selectrow_array("SELECT COUNT(*) FROM $schema.pg_gp"), 0, 'PG parent rolled back' );
        is( $dbh->selectrow_array("SELECT COUNT(*) FROM $schema.pg_gc"), 0, 'PG child rolled back' );

        # 9d. PostgreSQL host-action regressions: uppercase UUID tenant scope + LEFT JOIN required_filters (FOR UPDATE OF s0) + post-host rules & refers_to
        my $t1_uuid = '11111111-2222-3333-4444-555555555555';
        my $t2_uuid = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee';
        $dbh->do("CREATE TABLE $schema.pg_custs (id INT PRIMARY KEY, tenant_id UUID NOT NULL, vip INT)");
        $dbh->do("INSERT INTO $schema.pg_custs VALUES (1, '$t1_uuid', 1), (2, '$t2_uuid', 1)");
        $dbh->do("CREATE TABLE $schema.pg_jobs (id INT PRIMARY KEY, tenant_id UUID NOT NULL, customer_id INT, qty INT NOT NULL, status TEXT NOT NULL)");
        $dbh->do("INSERT INTO $schema.pg_jobs VALUES (1, '$t1_uuid', 1, 10, 'open'), (2, '$t1_uuid', NULL, 20, 'open')");

        my $dom_pg_ha = Selecto::Domain->parse(
            {
                schema_version   => 3,
                name             => 'pg_jobs',
                required_filters => [ [ 'or', [ [ 'is_null', 'customer.vip' ], [ 'eq', 'customer.vip', 1 ] ] ] ],
                source           => {
                    source_table => 'pg_jobs',
                    primary_key  => 'id',
                    rows         => { tenant => 'tenant_id' },
                    columns      => {
                        id          => { type => 'integer', write => ['insert'] },
                        tenant_id   => { type => 'uuid' },
                        customer_id => { type => 'integer', write => [ 'insert', 'update' ] },
                        qty         => {
                            type  => 'integer',
                            write => [ 'insert', 'update' ],
                            rules => [ { when => { not_null => $T }, between => { min => 1, max => 100 }, message => 'qty 1..100' } ],
                        },
                        status => { type => 'string', write => [ 'insert', 'update' ] },
                    },
                    associations => {
                        customer => { to => 'custs', on => { customer_id => 'id' }, join => 'left', cardinality => 'one' },
                    },
                },
                schemas => {
                    custs => {
                        source_table => 'pg_custs',
                        primary_key  => 'id',
                        rows         => { tenant => 'tenant_id' },
                        columns      => { id => { type => 'integer' }, tenant_id => { type => 'uuid' }, vip => { type => 'integer' } },
                    },
                },
                actions => {
                    edit_job => { targets => { max => 1 }, host => { command => 'pg_jobs.edit', counts_as => 'update' } },
                    add_job  => { host => { command => 'pg_jobs.add', counts_as => 'insert' } },
                },
            }
        );
        my $eng_pg_ha = Selecto::Engine->new(
            domain  => $dom_pg_ha,
            adapter => $adapter,
            scope   => { tenant => uc($t1_uuid) },
        );
        # Uppercase UUID scope + LEFT JOIN required_filters + FOR UPDATE OF s0!
        is(
            err_code {
                $eng_pg_ha->execute_action(
                    $eng_pg_ha->plan_action( { action => 'edit_job', target => 2 } ),
                    command_handler => sub {
                        $dbh->do("UPDATE $schema.pg_jobs SET status = 'done' WHERE id = 2");
                        return { ok => 1 };
                    },
                );
            },
            'ok',
            'PG host action succeeds with uppercase UUID tenant scope AND LEFT JOIN required_filters (FOR UPDATE OF s0)'
        );
        is( $dbh->selectrow_array("SELECT status FROM $schema.pg_jobs WHERE id = 2"), 'done', 'PG host update committed' );

        # PG host insert with uppercase UUID scope succeeds with explicit key list
        is(
            err_code {
                $eng_pg_ha->execute_action(
                    $eng_pg_ha->plan_action( { action => 'add_job' } ),
                    command_handler => sub {
                        $dbh->do("INSERT INTO $schema.pg_jobs VALUES (3, '$t1_uuid', 1, 50, 'open')");
                        return { rows => [ { id => 3 } ] };
                    },
                );
            },
            'ok',
            'PG host counts_as insert succeeds with uppercase UUID tenant scope and explicit rows list'
        );

        # PG host insert refuses column rule violation (qty=-3) and cross-tenant refers_to (customer_id=2)
        is(
            err_code {
                $eng_pg_ha->execute_action(
                    $eng_pg_ha->plan_action( { action => 'add_job' } ),
                    command_handler => sub {
                        $dbh->do("INSERT INTO $schema.pg_jobs VALUES (4, '$t1_uuid', 1, -3, 'open')");
                        return { rows => [ { id => 4 } ] };
                    },
                );
            },
            'data_rule_failed',
            'PG host counts_as insert refuses qty=-3 rule violation'
        );
        is( $dbh->selectrow_array("SELECT COUNT(*) FROM $schema.pg_jobs WHERE id = 4"), 0, 'PG qty=-3 rolled back' );

        is(
            err_code {
                $eng_pg_ha->execute_action(
                    $eng_pg_ha->plan_action( { action => 'edit_job', target => 1 } ),
                    command_handler => sub {
                        $dbh->do("UPDATE $schema.pg_jobs SET customer_id = 2 WHERE id = 1");
                        return { ok => 1 };
                    },
                );
            },
            'database_foreign_key_violation',
            'PG host counts_as update refuses cross-tenant refers_to'
        );
        is( $dbh->selectrow_array("SELECT customer_id FROM $schema.pg_jobs WHERE id = 1"), 1, 'PG cross-tenant update rolled back' );

        $cleanup->();
        $dbh->disconnect;
    };
}

done_testing;
