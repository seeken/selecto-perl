use strict;
use warnings;
use Test::More;
use DBI;
use JSON::PP ();
use Selecto::Domain;
use Selecto::Engine;
use Selecto::Expression;
use Selecto::SQLite;
use Selecto::Write;

my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, AutoCommit => 1 } );
my $adapter = Selecto::SQLite->new( dbh => $dbh );

$dbh->do('CREATE TABLE staff (id INTEGER PRIMARY KEY, tenant_id INTEGER, name TEXT, active INTEGER)');
$dbh->do('CREATE TABLE tasks (id INTEGER PRIMARY KEY, tenant_id INTEGER, title TEXT, status TEXT, assigned_to INTEGER, close_reason TEXT, closed_by TEXT, closed_at TEXT)');
$dbh->do('CREATE TABLE task_items (id INTEGER PRIMARY KEY, task_id INTEGER, label TEXT, archived INTEGER)');

$dbh->do("INSERT INTO staff VALUES (1, 10, 'Alice', 1), (2, 10, 'Bob', 0), (3, 20, 'Eve', 1)");
$dbh->do("INSERT INTO tasks VALUES (100, 10, 'Ship v3', 'open', 1, NULL, NULL, NULL), (101, 10, 'Archive me', 'open', 1, NULL, NULL, NULL), (200, 20, 'Other', 'open', 3, NULL, NULL, NULL)");
$dbh->do("INSERT INTO task_items VALUES (1, 100, 'Step 1', 0), (2, 101, 'Hidden Step', 1)");

# 1. Domain with writes + refers_to.where + owned children without delete permission
my $tasks_domain = Selecto::Domain->parse({
    schema_version => 3,
    name => 'tasks',
    source => {
        source_table => 'tasks',
        primary_key => 'id',
        rows => { tenant => 'tenant_id' },
        columns => {
            id => {
                type => 'bigint',
                write => ['insert'],
            },
            tenant_id => {
                type => 'bigint',
            },
            title => {
                type => 'string',
                write => [ 'insert', 'update' ],
                required => JSON::PP::true,
            },
            status => {
                type => 'string',
                write => [ 'insert', 'update' ],
                default => 'open',
            },
            assigned_to => {
                type => 'bigint',
                write => [ 'insert', 'update' ],
                refers_to => { schema => 'staff', where => [ [ 'eq', 'active', 1 ] ] },
            },
            close_reason => {
                type => 'string',
            },
            closed_by => {
                type => 'string',
            },
            closed_at => {
                type => 'utc_datetime',
            },
        },
        associations => {
            items => {
                to => {
                    source_table => 'task_items',
                    primary_key  => 'id',
                    rows         => 'owned',
                    columns      => {
                        id       => { type => 'bigint' },
                        task_id  => { type => 'bigint' },
                        label    => { type => 'string', write => [ 'insert', 'update' ] },
                        archived => { type => 'integer', write => [ 'insert', 'update' ] },
                    },
                },
                on => { id => 'task_id' },
                join => 'left',
                cardinality => 'many',
                owned => JSON::PP::true,
                write => [ 'insert', 'update' ],
            },
        },
    },
    schemas => {
        staff => {
            source_table => 'staff',
            primary_key => 'id',
            rows => { tenant => 'tenant_id' },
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
                active => {
                    type => 'integer',
                },
            },
        },
    },
    writes => {
        insert => {},
        update => {},
        delete => {},
    },
});

my $engine = Selecto::Engine->new(
    domain  => $tasks_domain,
    adapter => $adapter,
    scope   => { tenant => 10 },
);

# refers_to.where: active staff (id=1) succeeds
my $ins_ok = $engine->execute_write(
    Selecto::Write::Command->new(
        operation   => 'insert',
        relation    => 'tasks',
        assignments => { id => 105, title => 'Assigned to Alice', assigned_to => 1 },
    )
);
is( $ins_ok->{affected_rows}, 1, 'insert with active staff (meeting refers_to.where) succeeds' );

# refers_to.where: inactive staff (id=2) refused!
eval {
    $engine->execute_write(
        Selecto::Write::Command->new(
            operation   => 'insert',
            relation    => 'tasks',
            assignments => { id => 106, title => 'Assigned to inactive Bob', assigned_to => 2 },
        )
    );
};
ok( $@, 'insert with inactive staff (failing refers_to.where) is refused' );

# refers_to: cross-tenant staff (id=3) refused!
eval {
    $engine->execute_write(
        Selecto::Write::Command->new(
            operation   => 'insert',
            relation    => 'tasks',
            assignments => { id => 107, title => 'Cross tenant Eve', assigned_to => 3 },
        )
    );
};
ok( $@, 'insert with cross-tenant staff is refused' );

# Deleting task 100 (which has owned task_items, without `delete` on items) is REFUSED!
eval {
    $engine->execute_write(
        Selecto::Write::Command->new(
            operation => 'delete',
            relation  => 'tasks',
            predicate => Selecto::Expression->eq( 'id', 100 ),
        )
    );
};
my $err = $@;
ok( $err && $err->code eq 'owned_children_prevent_delete',
    'delete parent refused when owned child association lacks delete permission' )
  or diag( "got: " . ( $err ? $err->code . ' ' . $err->message : 'no error' ) );

# Deleting task 105 (which has NO child items) succeeds!
my $del_empty = $engine->execute_write(
    Selecto::Write::Command->new(
        operation => 'delete',
        relation  => 'tasks',
        predicate => Selecto::Expression->eq( 'id', 105 ),
    )
);
is( $del_empty->{affected_rows}, 1, 'delete parent with no owned children succeeds' );

# With `delete` allowed on items + `where: [eq archived 0]`, deleting task 101 (has archived=1 item) is REFUSED,
# while deleting task 100 (only archived=0 item) cascades and deletes both!
my $del_domain = Selecto::Domain->parse({
    %{ $tasks_domain->as_document },
    source => {
        %{ $tasks_domain->as_document->{source} },
        associations => {
            items => {
                %{ $tasks_domain->as_document->{source}{associations}{items} },
                write => [ 'insert', 'update', 'delete' ],
                where => [ [ 'eq', 'archived', 0 ] ],
            },
        },
    },
});
my $del_engine = Selecto::Engine->new( domain => $del_domain, adapter => $adapter, scope => { tenant => 10 } );

eval {
    $del_engine->execute_write(
        Selecto::Write::Command->new(
            operation => 'delete',
            relation  => 'tasks',
            predicate => Selecto::Expression->eq( 'id', 101 ),
        )
    );
};
$err = $@;
ok( $err && $err->code eq 'owned_children_prevent_delete',
    'delete parent refused when owned association where withholds a child row' );

my $del_cascade = $del_engine->execute_write(
    Selecto::Write::Command->new(
        operation => 'delete',
        relation  => 'tasks',
        predicate => Selecto::Expression->eq( 'id', 100 ),
    )
);
is( $del_cascade->{affected_rows}, 1, 'delete parent cascades when all owned children visible and deletable' );
my ($remaining_items) = $dbh->selectrow_array('SELECT COUNT(*) FROM task_items WHERE task_id = 100');
is( $remaining_items, 0, 'cascaded owned child rows deleted in same transaction' );

# 2. Action opens its own write (NO top-level `writes` at all, NO column `write`!)
# Also tests `required_filters` + per-action `may_leave`, `if`, `context`, `now`, `cases`, `refers_to` on input, and `host` action!
my $action_only_domain = Selecto::Domain->parse({
    schema_version => 3,
    name => 'open_tasks',
    required_filters => [ [ 'eq', 'status', 'open' ] ],
    source => {
        source_table => 'tasks',
        primary_key => 'id',
        rows => { tenant => 'tenant_id' },
        associations => {
            assignee => { to => 'staff', on => { assigned_to => 'id' }, cardinality => 'one', join => 'left',
                where => [ [ 'eq', 'active', 1 ] ] },
        },
        columns => {
            id => {
                type => 'bigint',
            },
            tenant_id => {
                type => 'bigint',
            },
            title => {
                type => 'string',
            },
            status => {
                type => 'string',
            },

        # NO write!
            assigned_to => {
                type => 'bigint',
            },

        # NO write!
            close_reason => {
                type => 'string',
            },

        # NO write!
            closed_by => {
                type => 'string',
            },

        # NO write!
            closed_at => {
                type => 'utc_datetime',
            },

  # NO write!
        
        
        },
    },
    schemas => {
        staff => {
            source_table => 'staff',
            primary_key => 'id',
            rows => { tenant => 'tenant_id' },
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
                active => {
                    type => 'integer',
                },
            },
        },
    },


    # Notice: NO `writes` section at all!
    actions => {
        close => {
            if        => [ [ 'eq', 'status', 'open' ] ],
            may_leave => ['status'],
            inputs    => {
                reason   => { type => 'string', required => JSON::PP::true, normalize => ['trim'], rules => [ { nonblank => JSON::PP::true } ] },
                reviewer => { type => 'bigint', refers_to => { schema => 'staff', where => [ [ 'eq', 'active', 1 ] ] } },
            },
            update => {
                status       => 'closed',
                close_reason => [ 'input', 'reason' ],
                closed_by    => [ 'context', 'actor_id' ],
                closed_at    => ['now'],
            },
        },
        approve => {
            if => [
                [ 'ne', 'assigned_to', [ 'context', 'reviewer' ] ],
                [ 'ne', 'assigned_to', [ 'field', 'id' ] ],
                [ 'exists', 'assignee', [ 'eq', 'name', [ 'context', 'assignee_name' ] ] ],
            ],
            update => { title => 'approved' },
        },
        triage => {
            inputs => {
                mode => { type => 'string', required => JSON::PP::true },
            },
            cases => [
                {
                    id     => 'urgent',
                    when   => { mode => 'urgent' },
                    update => { title => 'URGENT' },
                },
                {
                    id     => 'normal',
                    when   => { mode => 'normal' },
                    update => { title => 'NORMAL' },
                },
            ],
        },
        notify_host => {
            inputs => {
                message => { type => 'string', required => JSON::PP::true },
            },
            host => { command => 'send_notification' },
        },
    },
});

my $act_engine = Selecto::Engine->new(
    domain  => $action_only_domain,
    adapter => $adapter,
    scope   => { tenant => 10 },
    context => { actor_id => 'user_42' },
);

# Direct write MUST still fail (no top-level writes!)
eval {
    $act_engine->execute_write(
        Selecto::Write::Command->new(
            operation   => 'update',
            relation    => 'tasks',
            assignments => { status => 'closed' },
            predicate   => Selecto::Expression->eq( 'id', 101 ),
        )
    );
};
ok( $@ && $@->code eq 'write_operation_not_enabled',
    'direct write refused when domain has no writes section' );

# Action input refers_to.where blocks inactive reviewer (id=2)
eval {
    my $plan = $act_engine->plan_action({
        action => 'close',
        target => 101,
        inputs => { reason => 'Done', reviewer => 2 },
    });
    $act_engine->execute_action($plan);
};
ok( $@ && $@->code eq 'foreign_key_violation',
    'action input refers_to.where blocks inactive staff before write' );

subtest 'action conditions use the stored row, caller and visible association' => sub {
    my $intent = { action => 'approve', target => 101, inputs => {} };
    my $engine = sub {
        return Selecto::Engine->new( domain => $action_only_domain, adapter => $adapter,
            scope => { tenant => 10 }, context => { @_ } );
    };
    for my $context ( {}, { reviewer => 1, assignee_name => 'Alice' }, { reviewer => 2, assignee_name => 'Bob' } ) {
        my $e = $engine->(%$context);
        my $plan = $e->plan_action($intent);
        for my $method (qw(preview_action execute_action)) {
            eval { $e->$method($plan) };
            is( ref($@) && $@->code, %$context ? 'action_cardinality_mismatch' : 'missing_context',
                "$method refuses a missing or false guard" );
        }
    }
    my $e = $engine->(reviewer => 2, assignee_name => 'Alice');
    my $plan = $e->plan_action($intent);
    ok( $e->preview_action($plan), 'preview accepts the same guard' );
    is( $dbh->selectrow_array('SELECT title FROM tasks WHERE id=101'), 'Archive me', 'preview changes nothing' );
    $dbh->do('UPDATE staff SET active=0 WHERE id=1');
    eval { $e->execute_action($plan) };
    is( ref($@) && $@->code, 'action_cardinality_mismatch', 'execution rechecks association where after preview' );
    $dbh->do('UPDATE staff SET active=1 WHERE id=1');
    $e->execute_action($plan);
    is( $dbh->selectrow_array('SELECT title FROM tasks WHERE id=101'), 'approved', 'matching condition permits update' );
};

# Action `triage` with `cases` dispatches exact matching case
my $triage_plan = $act_engine->plan_action({
    action => 'triage',
    target => 101,
    inputs => { mode => 'urgent' },
});
is( $triage_plan->execution_case, 'urgent', 'cases selects matching case' );
$act_engine->execute_action($triage_plan);
my ($new_title) = $dbh->selectrow_array('SELECT title FROM tasks WHERE id = 101');
is( $new_title, 'URGENT', 'cases action opens its own write and updates title' );

# Action `close` opens its own write, trims input, fills context + now, and leaves required_filters via may_leave!
my $close_plan = $act_engine->plan_action({
    action => 'close',
    target => 101,
    inputs => { reason => '  All tests pass  ', reviewer => 1 },
});
my $close_res = $act_engine->execute_action($close_plan);
is( $close_res->{result}{affected_rows}, 1, 'v3 action opens its own write + may_leave succeeds' );
my ( $st, $cr, $cb, $ca ) = $dbh->selectrow_array('SELECT status, close_reason, closed_by, closed_at FROM tasks WHERE id = 101');
is( $st, 'closed', 'action updated status without column write' );
is( $cr, 'All tests pass', 'action normalized input reason' );
is( $cb, 'user_42', 'action filled context actor_id' );
ok( defined($ca) && length($ca), 'action filled DB clock now' );

# Host action refuses with unsupported_feature without a handler, and executes with command_handler
my $host_plan = $act_engine->plan_action({
    action => 'notify_host',
    inputs => { message => 'Hello' },
});
eval { $act_engine->execute_action($host_plan) };
ok( $@ && $@->code eq 'unsupported_feature', 'host action without command_handler refuses with unsupported_feature' );
my $host_res = $act_engine->execute_action(
    $host_plan,
    command_handler => sub {
        my ( $eng, $req ) = @_;
        return { sent => $req->{inputs}{message} };
    },
);
is( $host_res->{result}{kind}, 'host', 'host action executes cleanly with command_handler' );
is( $host_res->{result}{host}{command}, 'send_notification', 'host command returned' );
is( $host_res->{result}{outcome}{sent}, 'Hello', 'command_handler outcome returned' );

subtest 'through join table guards both ends and between row (and lookup needs refers_to or on)' => sub {
    require Selecto::Lookup;
    require Selecto::Write::Operation;

    my $jdbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
    my $jadapter = Selecto::SQLite->new( dbh => $jdbh );

    $jdbh->do('CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, title TEXT, buyer_id INTEGER)');
    $jdbh->do('CREATE TABLE customers (id INTEGER PRIMARY KEY, tenant_id INTEGER, name TEXT, region_id INTEGER)');
    $jdbh->do('CREATE TABLE products (id INTEGER PRIMARY KEY, tenant_id INTEGER, name TEXT)');
    $jdbh->do('CREATE TABLE regions (id INTEGER PRIMARY KEY, name TEXT)');
    $jdbh->do('CREATE TABLE order_links (id INTEGER PRIMARY KEY, tenant_id INTEGER, order_id INTEGER, customer_id INTEGER, product_id INTEGER)');

    $jdbh->do("INSERT INTO regions VALUES (1, 'West'), (2, 'East')");
    $jdbh->do("INSERT INTO customers VALUES (10, 1, 'Acme', 1), (20, 2, 'Rival', 2)");
    $jdbh->do("INSERT INTO products VALUES (100, 1, 'Widget'), (200, 2, 'OtherWidget')");
    $jdbh->do("INSERT INTO orders VALUES (1, 1, 'First', 10), (2, 2, 'OtherOrder', 20)");

    my $join_doc = {
        schema_version => 3,
        name           => 'orders_with_links',
        source         => {
            source_table => 'orders',
            primary_key  => 'id',
            rows         => { tenant => 'tenant_id' },
            columns      => {
                id        => { type => 'bigint', write => ['insert'] },
                tenant_id => { type => 'bigint' },
                title     => { type => 'string', write => [ 'insert', 'update' ] },
                buyer_id  => { type => 'bigint', write => [ 'insert', 'update' ] },
            },
            associations => {
                links => {
                    to          => 'links',
                    on          => { id => 'order_id' },
                    cardinality => 'many',
                    join        => 'left',
                    owned       => JSON::PP::true,
                    write       => [ 'insert', 'update' ],
                },
                buyer_region => {
                    to          => 'regions',
                    cardinality => 'one',
                    join        => 'left',
                    through     => {
                        schema => 'customers',
                        from   => { buyer_id  => 'id' },
                        to     => { region_id => 'id' },
                    },
                },
            },
        },
        schemas => {
            links => {
                source_table => 'order_links',
                primary_key  => 'id',
                rows         => { tenant => 'tenant_id' },
                columns      => {
                    id          => { type => 'bigint', write => ['insert'] },
                    tenant_id   => { type => 'bigint' },
                    order_id    => { type => 'bigint' },
                    customer_id => { type => 'bigint', write => [ 'insert', 'update' ] },
                    product_id  => { type => 'bigint', write => [ 'insert', 'update' ] },
                },
            },
            customers => {
                source_table => 'customers',
                primary_key  => 'id',
                label_field  => 'name',
                lookup       => {},
                rows         => { tenant => 'tenant_id' },
                columns      => {
                    id        => { type => 'bigint' },
                    tenant_id => { type => 'bigint' },
                    name      => { type => 'string' },
                    region_id => { type => 'bigint' },
                },
                associations => {
                    products => {
                        to          => 'products',
                        cardinality => 'many',
                        join        => 'left',
                        through     => {
                            schema => 'links',
                            from   => { id         => 'customer_id' },
                            to     => { product_id => 'id' },
                        },
                    },
                },
            },
            products => {
                source_table => 'products',
                primary_key  => 'id',
                rows         => { tenant => 'tenant_id' },
                columns      => {
                    id        => { type => 'bigint' },
                    tenant_id => { type => 'bigint' },
                    name      => { type => 'string' },
                },
            },
            regions => {
                source_table => 'regions',
                primary_key  => 'id',
                rows         => 'shared',
                columns      => {
                    id   => { type => 'bigint' },
                    name => { type => 'string' },
                },
            },
        },
        writes => {
            insert => {},
            update => {},
        },
    };

    my $jdomain = Selecto::Domain->parse($join_doc);
    my $jctx    = { tenant_id => 1 };
    my $jengine = Selecto::Engine->new(
        domain        => $jdomain,
        adapter       => $jadapter,
        scope         => { tenant => 1 },
        write_context => $jctx,
    );

    # 1. Nested write to join table `links`: valid near end (customer 10) and far end (product 100) succeeds
    my $ok_op = Selecto::Write::Operation->new($join_doc)->update(
        {
            title => 'First updated',
            links => { create => [ { id => 501, customer_id => 10, product_id => 100 } ] },
        }
    )->filter( [ 'id', 1 ] );
    $jengine->execute_graph( $ok_op->compile( context => $jctx )->{command} );
    my ($link_count) = $jdbh->selectrow_array('SELECT COUNT(*) FROM order_links WHERE id = 501');
    is( $link_count, 1, 'join-table nested insert with valid near and far ends succeeds' );

    # 2. Join-table near-end guard: missing customer 99 refused
    eval {
        my $op = Selecto::Write::Operation->new($join_doc)->update(
            {
                title => 'Bad near missing',
                links => { create => [ { id => 502, customer_id => 99, product_id => 100 } ] },
            }
        )->filter( [ 'id', 1 ] );
        $jengine->execute_graph( $op->compile( context => $jctx )->{command} );
    };
    is( ref($@) && $@->code, 'cardinality_mismatch', 'join-table nested insert refuses missing near-end customer' );

    # 3. Join-table near-end guard: other tenant customer 20 refused
    eval {
        my $op = Selecto::Write::Operation->new($join_doc)->update(
            {
                title => 'Bad near tenant',
                links => { create => [ { id => 503, customer_id => 20, product_id => 100 } ] },
            }
        )->filter( [ 'id', 1 ] );
        $jengine->execute_graph( $op->compile( context => $jctx )->{command} );
    };
    is( ref($@) && $@->code, 'cardinality_mismatch', 'join-table nested insert refuses other-tenant near-end customer' );

    # 4. Join-table far-end guard: missing product 999 refused
    eval {
        my $op = Selecto::Write::Operation->new($join_doc)->update(
            {
                title => 'Bad far missing',
                links => { create => [ { id => 504, customer_id => 10, product_id => 999 } ] },
            }
        )->filter( [ 'id', 1 ] );
        $jengine->execute_graph( $op->compile( context => $jctx )->{command} );
    };
    is( ref($@) && $@->code, 'cardinality_mismatch', 'join-table nested insert refuses missing far-end product' );

    # 5. Join-table far-end guard: other tenant product 200 refused
    eval {
        my $op = Selecto::Write::Operation->new($join_doc)->update(
            {
                title => 'Bad far tenant',
                links => { create => [ { id => 505, customer_id => 10, product_id => 200 } ] },
            }
        )->filter( [ 'id', 1 ] );
        $jengine->execute_graph( $op->compile( context => $jctx )->{command} );
    };
    is( ref($@) && $@->code, 'cardinality_mismatch', 'join-table nested insert refuses other-tenant far-end product' );

    # 6. `between` guard on root write: buyer_id must be a customer of caller's tenant
    my $ok_between = $jengine->write->update
      ->assignments( buyer_id => 10 )
      ->filter( Selecto::Expression->eq( 'id', 1 ) )
      ->expected_cardinality( [ 'exactly', 1 ] )
      ->execute;
    is( $ok_between->{affected_rows}, 1, 'root update accepts caller-tenant between-row customer via through.from' );

    eval {
        $jengine->write->update
          ->assignments( buyer_id => 99 )
          ->filter( Selecto::Expression->eq( 'id', 1 ) )
          ->expected_cardinality( [ 'exactly', 1 ] )
          ->execute;
    };
    is( ref($@) && $@->code, 'cardinality_mismatch', 'root update refuses missing between-row customer via through.from' );

    eval {
        $jengine->write->update
          ->assignments( buyer_id => 20 )
          ->filter( Selecto::Expression->eq( 'id', 1 ) )
          ->expected_cardinality( [ 'exactly', 1 ] )
          ->execute;
    };
    is( ref($@) && $@->code, 'cardinality_mismatch', 'root update refuses other-tenant between-row customer via through.from' );

    # 7. Direct write starting on the join table itself still guards both ends
    my $direct_join_doc = {
        schema_version => 3,
        name           => 'direct_order_links',
        source         => {
            source_table => 'order_links',
            primary_key  => 'id',
            rows         => { tenant => 'tenant_id' },
            columns      => {
                id          => { type => 'bigint', write => ['insert'] },
                tenant_id   => { type => 'bigint' },
                order_id    => { type => 'bigint', write => ['insert'] },
                customer_id => { type => 'bigint', write => [ 'insert', 'update' ] },
                product_id  => { type => 'bigint', write => [ 'insert', 'update' ] },
            },
        },
        schemas => {
            links     => $join_doc->{schemas}{links},
            customers => $join_doc->{schemas}{customers},
            products  => $join_doc->{schemas}{products},
        },
        writes => { insert => {}, update => {} },
    };
    my $direct_jengine = Selecto::Engine->new(
        domain        => Selecto::Domain->parse($direct_join_doc),
        adapter       => $jadapter,
        scope         => { tenant => 1 },
        write_context => $jctx,
    );
    my $direct_ok = $direct_jengine->write->insert
      ->assignments( id => 510, order_id => 1, customer_id => 10, product_id => 100 )
      ->execute;
    is( $direct_ok->{affected_rows}, 1, 'direct insert into join table with valid near and far ends succeeds' );

    eval {
        $direct_jengine->write->insert
          ->assignments( id => 511, order_id => 1, customer_id => 20, product_id => 100 )
          ->execute;
    };
    is( ref($@) && $@->code, 'cardinality_mismatch', 'direct insert into join table refuses other-tenant near-end customer' );

    eval {
        $direct_jengine->write->insert
          ->assignments( id => 512, order_id => 1, customer_id => 10, product_id => 200 )
          ->execute;
    };
    is( ref($@) && $@->code, 'cardinality_mismatch', 'direct insert into join table refuses other-tenant far-end product' );

    # 8. Lookup for `buyer_id` requires refers_to or direct `on`, NOT `through` alone
    my $desc_without_ref = Selecto::Lookup->describe( $jengine, { column => 'buyer_id' } );
    is( $desc_without_ref, undef, 'lookup is not opened by through alone' );

    my $with_ref_doc = Selecto::Domain::V3::Decode->copy($join_doc);
    $with_ref_doc->{source}{columns}{buyer_id}{refers_to} = 'customers';
    my $with_ref_domain = Selecto::Domain->parse($with_ref_doc);
    my $desc_with_ref   = Selecto::Lookup->describe(
        $with_ref_domain,
        { column => 'buyer_id' },
        tenant => 1,
    );
    ok( ref($desc_with_ref) eq 'HASH' && ref( $desc_with_ref->{lookup} ) eq 'HASH',
        'lookup opens when refers_to stands beside through' );
};

subtest 'an action input rule must apply to the declared operation' => sub {
    my $rule = { nonblank => JSON::PP::true, on => ['insert'] };
    my $raw = {
        schema_version => 3, name => 'orders',
        source => {
            source_table => 'orders', primary_key => 'id', rows => 'shared',
            columns => { id => { type => 'integer' } },
        },
        writes => { delete => {} },
        actions => {
            cancel => {
                targets => { min => 1, max => 1 }, delete => JSON::PP::true,
                inputs => { note => { type => 'string', rules => [$rule] } },
            },
        },
    };
    my $report = Selecto::Domain::V3::Check->check($raw);
    is $report->{errors}[0]{code}, 'invalid_rules', 'portable check preserves its diagnostic';
    ok !exists $report->{errors}[0]{cause}, 'portable check keeps its original report shape';
    my $ok = eval { Selecto::Domain->parse($raw, strict => 1); 1 };
    my $err = $@;
    ok !$ok, 'a delete cannot apply an insert-only rule';
    is $err->code, 'rule_never_applies', 'parser retains the specific authoring refusal';
    is $err->details->{reason}, 'invalid_rules', 'parser retains the portable reason';
    is $err->details->{pointer}, '/actions/cancel/inputs/note/rules/0', 'parser identifies the exact input rule';
    $rule->{on} = ['delete'];
    ok( Selecto::Domain->parse($raw, strict => 1), 'applicable rule accepted' );
};

done_testing;
