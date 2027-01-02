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

    # retry_key refused when unconfigured (no auto-created table!)
    is(
        err_code {
            $plain_handler->write(
                $eng,
                {
                    operation   => 'insert',
                    retry_key   => 'rk-1',
                    assignments => { id => 10, code => 'A-10', status => 'open', amount => 10 },
                    returning   => ['id'],
                }
            );
        },
        'unsupported_feature',
        'retry_key refused when retry_key_table is unconfigured'
    );

    # retry_key with host-configured table stores in same tx, replays same request, refuses conflict
    my $rk_handler = Selecto::API::EngineHandler->new( retry_key_table => 'host_retry_keys' );
    my $req = {
        operation   => 'insert',
        retry_key   => 'rk-1',
        assignments => { id => 10, code => 'A-10', status => 'open', amount => 10 },
        returning   => ['id'],
    };
    my $first = $rk_handler->write( $eng, $req );
    my $again = $rk_handler->write( $eng, $req );
    is_deeply( $again, $first, 'same retry_key replays stored answer without duplicate insert' );
    is( $dbh->selectrow_array('SELECT COUNT(*) FROM orders WHERE id = 10'), 1, 'row inserted only once' );
    is(
        err_code {
            $rk_handler->write(
                $eng,
                {
                    operation   => 'insert',
                    retry_key   => 'rk-1',
                    assignments => { id => 11, code => 'A-11', status => 'open', amount => 20 },
                    returning   => ['id'],
                }
            );
        },
        'retry_key_conflict',
        'same retry_key with different payload refused with retry_key_conflict'
    );

    # Host command refusal rolls back DB writes and throws action_refused with domain message
    my $plan = $eng->plan_action( { action => 'reserve', inputs => { qty => 99 } } );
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
    my $api = Selecto::API->new( domain => $dom );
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

done_testing;
