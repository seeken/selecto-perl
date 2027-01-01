use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP     ();
use Scalar::Util qw(blessed);
use Storable     qw(dclone);
use Selecto;
use Selecto::API::EngineHandler ();
use Selecto::Domain             ();
use Selecto::Engine             ();
use Selecto::Expression         ();
use Selecto::PostgreSQL         ();
use Selecto::Write              ();
use lib 't/lib';
use TestPostgreSQL ();

# PostgreSQL: a graph that only inserts new rows is not refused because a
# foreign key with a referential action (CASCADE, SET NULL, SET DEFAULT)
# references one of its tables: such an action runs only for a DELETE or a
# key UPDATE of the referenced row. Any other node anywhere in the graph
# (a one-node graph that updates, deletes or upserts included), an owned set,
# an action over a read anchor, a batch or a scalar write under stored rules
# keeps the refusal, and so does every other storage limit. (An action with an
# insert root is refused today by an older bug; once that is fixed it builds
# an insert-only graph and is lifted like one.) Synthetic data,
# session-temporary tables, except one case on ordinary tables inside a
# transaction that is rolled back. A required PostgreSQL control in ci/verify.

plan skip_all => 'API PostgreSQL database is not configured'
  unless TestPostgreSQL->configured;
my $dbh = TestPostgreSQL->connect;
$dbh->do('SET client_min_messages = warning');
my $adapter = Selecto::PostgreSQL->new( temporary_relations => 1, dbh => $dbh );
my $handler = Selecto::API::EngineHandler->new;
my $T       = JSON::PP::true;

# --- storage -----------------------------------------------------------

# Creates the tables afresh. %o: items, marks, parent => the action clause of
# that foreign key; also => further statements, run after the tables exist;
# orders => the whole definition of cl_orders.
sub storage {
    my (%o) = @_;
    $dbh->do("DROP TABLE IF EXISTS pg_temp.$_ CASCADE") for qw(cl_third cl_marks cl_items cl_orders cl_base);
    $dbh->do( $o{orders} // 'CREATE TEMP TABLE cl_orders (id SERIAL PRIMARY KEY, reference TEXT, total INTEGER,'
        . ' parent_id INTEGER REFERENCES cl_orders(id) ' . ( $o{parent} // '' ) . ')' );
    $dbh->do( 'CREATE TEMP TABLE cl_items (id SERIAL PRIMARY KEY,'
        . ' order_id INTEGER NOT NULL REFERENCES cl_orders(id) ' . ( $o{items} // '' ) . ','
        . ' position INTEGER, qty INTEGER CHECK (qty < 1000), UNIQUE (order_id, position))' );
    $dbh->do( 'CREATE TEMP TABLE cl_marks (id SERIAL PRIMARY KEY,'
        . ' item_id INTEGER NOT NULL REFERENCES cl_items(id) ' . ( $o{marks} // '' ) . ','
        . ' n INTEGER, UNIQUE (item_id, n))' );
    $dbh->do($_) for @{ $o{also} // [] };
    return;
}

sub third {
    my ( $table, $action ) = @_;
    return "CREATE TEMP TABLE cl_third (id SERIAL PRIMARY KEY, ref INTEGER DEFAULT NULL REFERENCES $table(id) $action)";
}

sub rows {
    return { map { ( $_ => $dbh->selectall_arrayref("SELECT * FROM $_ ORDER BY id") ) } qw(cl_orders cl_items cl_marks) };
}

sub seed {
    $dbh->do(q{INSERT INTO cl_orders (id, reference, total) VALUES (900, 'seed', 1)});
    $dbh->do('INSERT INTO cl_items (id, order_id, position, qty) VALUES (901, 900, 1, 5)');
    $dbh->do('INSERT INTO cl_marks (id, item_id, n) VALUES (902, 901, 1)');
    return;
}

# --- domains -----------------------------------------------------------

sub table_spec {
    my ( $table, $fields, %o ) = @_;
    my %columns  = ( id => 'integer', %$fields );
    my %writable = map { ( $_ => 1 ) } @{ $o{writable} // [] };
    my %spec     = (
        source_table => $table,
        rows         => 'shared',
        primary_key  => 'id',
        field_order  => [ sort keys %columns ],
        columns      => {
            map {
                (
                    $_ => {
                        type => $columns{$_},
                        ( $writable{$_} ? ( write => [ 'insert', 'update' ] ) : () ),
                    }
                )
            } keys %columns,
        },
    );
    $spec{unique_keys}  = { conflict => $o{conflict} } if $o{conflict};
    $spec{rules}        = $o{rules}                    if $o{rules};
    $spec{associations} = $o{associations}             if $o{associations};
    return \%spec;
}

sub domain {
    my ( $name, $table, $fields, %o ) = @_;
    my $doc = {
        schema_version => 3,
        domain_version => '1.0.0',
        name           => $name,
        source         => table_spec( $table, $fields, %o ),
        writes         => {
            insert => { returning => 'all' },
            update => { returning => 'all' },
            delete => { returning => 'all' },
            ( $o{conflict} ? ( upsert => { conflict_targets => [ $o{conflict} ], returning => 'all' } ) : () ),
        },
    };
    $doc->{actions} = $o{actions} if $o{actions};
    return $doc;
}

sub edge {
    my ( $key, $table, %more ) = @_;
    return {
        to          => $table,
        on          => { id => $key },
        join        => 'left',
        cardinality => 'many',
        owned       => $T,
        write       => [qw(insert update delete)],
        max_items   => 5,
        %more,
    };
}

# A required candidate rule: the field stays below the bound.
sub below {
    my ( $field, $bound ) = @_;
    return { schema => 'selecto.data_rules.v1', normalizers => {},
        definitions => { below => { version => 1, test => { op => 'number.lt', bound => "$bound" } } },
        bindings => { below => { subject => { scope => 'candidate', path => [$field] },
            rule => { id => 'below', version => 1 } } } };
}

sub marks {
    return table_spec( 'cl_marks', { item_id => 'integer', n => 'integer' },
        writable => [ 'n', ( $_[0] ? 'item_id' : () ) ], conflict => [qw(item_id n)] );
}

sub items {
    my (%o) = @_;
    my %opts = (
        writable => [ qw(position qty), ( $o{scalar} ? 'order_id' : () ) ],
        conflict => [qw(order_id position)],
        ( $o{rules}  ? ( rules => $o{rules} ) : () ),
        ( $o{scalar} ? () : ( associations => { marks => edge( item_id => marks() ) } ) ),
    );
    return $o{scalar}
      ? domain( 'Items', 'cl_items', { order_id => 'integer', position => 'integer', qty => 'integer' }, %opts )
      : table_spec( 'cl_items', { order_id => 'integer', position => 'integer', qty => 'integer' }, %opts );
}

sub orders {
    my (%o) = @_;
    return domain( 'Orders', 'cl_orders', { reference => 'string', total => 'integer' },
        writable => [qw(reference total)], ( $o{conflict} ? ( conflict => $o{conflict} ) : () ),
        ( $o{rules} ? ( rules => $o{rules} ) : () ), ( $o{actions} ? ( actions => $o{actions} ) : () ),
        ( $o{scalar} ? () : ( associations => {
            items => edge( order_id => items( rules => $o{item_rules} ), %{ $o{edge} // {} } ) } ) ) );
}

# --- running -----------------------------------------------------------

sub engine { Selecto::Engine->new( domain => Selecto::Domain->parse( $_[0] ), adapter => $adapter ) }

sub answer {
    my ($run) = @_;
    return undef if eval { $run->(); 1 };
    my $error = $@;
    return blessed($error) && $error->isa('Selecto::Error') ? $error
      : Selecto::Error->new( code => 'untyped', message => "$error" );
}

sub show {
    my ($error) = @_;
    return 'accepted' unless $error;
    my %d = %{ $error->details // {} };
    delete @d{qw(outcomes obligations)};
    return join ' | ', $error->code, $error->message, JSON::PP->new->canonical->allow_blessed->encode( \%d );
}

sub nested {
    my ( $doc, $assignments ) = @_;
    return answer( sub { $handler->write( engine($doc), { operation => 'insert', assignments => $assignments } ) } );
}

sub command {
    my ( $operation, $table, $assignments, %o ) = @_;
    return Selecto::Write::Command->new( operation => $operation, relation => $table, assignments => $assignments,
        ( defined $o{id} ? ( predicate => Selecto::Expression->eq( 'id', $o{id} ), expected_count => 1 ) : () ),
        metadata => { ( $operation eq 'delete' ? () : ( returning => ['id'] ) ),
            ( $o{on} ? ( conflict_target => $o{on}, upsert_update_fields => $o{set} ) : () ) } );
}

# nodes: [ id, command, parent id, key field, anchor ]
sub graph {
    my ( $doc, $nodes, @sets ) = @_;
    return answer( sub {
        engine($doc)->execute_graph( Selecto::Write::Graph->new(
            nodes => [ map { {
                id => $_->[0], command => $_->[1], ( $_->[4] ? ( reference_only => 1 ) : () ),
                ( $_->[2] ? ( bindings => [ { field => $_->[3], from => $_->[2], key => 'id' } ] ) : () ),
            } } @$nodes ],
            ( @sets ? ( owned_sets => \@sets ) : () ) ) );
    } );
}

# Refused by the storage check (not for another reason), nothing written.
sub refused_storage {
    my ( $error, $before, $label ) = @_;
    is( $error && $error->code, 'required_data_rule_pending', "$label: refused" ) or diag show($error);
    is( $error && ( $error->details->{reason} // $error->details->{issue} ),
        $error && exists $error->details->{issue} ? 'nested_rule_storage_unsupported' : 'storage',
        "$label: by the storage check" ) or diag show($error);
    is_deeply( rows(), $before, "$label: nothing written" );
    return;
}

my %body = ( reference => 'r', total => 3,
    items => [ { position => 1, qty => 2 }, { position => 2, qty => 4 } ] );

# The rows separate scalar inserts store for %body, on plain tables.
storage();
ok( !nested( orders( scalar => 1 ), { reference => 'r', total => 3 } ), 'scalar root insert' );
ok( !nested( items( scalar => 1 ), { order_id => 1, %$_ } ), 'scalar item insert' ) for @{ $body{items} };
my $want = rows();
is( scalar @{ $want->{cl_items} }, 2, 'the reference has both items' );

# --- accepted ----------------------------------------------------------

my $both = 'ON DELETE CASCADE ON UPDATE CASCADE';
my @lifted = (
    [ 'child key ON DELETE CASCADE', items => 'ON DELETE CASCADE' ],
    [ 'child key ON UPDATE CASCADE', items => 'ON UPDATE CASCADE' ],
    [ 'child key ON DELETE and ON UPDATE CASCADE', items => $both ],
    [ 'the root table references itself ON DELETE CASCADE', parent => 'ON DELETE CASCADE' ],
);
for my $table (qw(cl_orders cl_items)) {
    for my $event (qw(DELETE UPDATE)) {
        push @lifted, [ "a third table references $table ON $event $_", also => [ third( $table, "ON $event $_" ) ] ]
          for 'CASCADE', 'SET NULL', 'SET DEFAULT';
    }
}
for my $case (@lifted) {
    my ( $label, @storage ) = @$case;
    for my $ruled ( 0, 1 ) {
        my $doc = $ruled ? orders( rules => below( total => 10 ), item_rules => below( qty => 10 ) ) : orders();
        my $name = $label . ( $ruled ? ', rules on root and child' : '' );
        storage(@storage);
        my $error = nested( $doc, \%body );
        ok( !$error, "$name: accepted" ) or diag show($error);
        is_deeply( rows(), $want, "$name: stored as the scalar inserts store it" );
    }
}

subtest 'an empty child list' => sub {
    storage( items => $both );
    my $error = nested( orders(), { reference => 'r', total => 3, items => [] } );
    ok( !$error, 'accepted' ) or diag show($error);
    is_deeply( rows()->{cl_orders}, $want->{cl_orders}, 'the root row is stored' );
    is_deeply( rows()->{cl_items}, [], 'and no item' );
};

subtest 'a self-referencing tree table' => sub {
    storage( parent => $both );
    my %fields = ( reference => 'string', total => 'integer', parent_id => 'integer' );
    my $leaf = table_spec( 'cl_orders', \%fields, writable => [qw(reference total)], rules => below( total => 10 ) );
    my $tree = domain( 'Tree', 'cl_orders', \%fields, writable => [qw(reference total)], rules => below( total => 10 ),
        associations => { children => edge( parent_id => $leaf ) } );
    my $error = nested( $tree, { reference => 'top', total => 1, children => [ { reference => 'a', total => 2 }, { reference => 'b' , total => 3 } ] } );
    ok( !$error, 'accepted' ) or diag show($error);
    is_deeply( rows()->{cl_orders}, [ [ 1, 'top', 1, undef ], [ 2, 'a', 2, 1 ], [ 3, 'b', 3, 1 ] ], 'the tree is stored' );
    my $before = rows();
    $error = nested( $tree, { reference => 'top', total => 1, children => [ { reference => 'a', total => 12 } ] } );
    is( $error && $error->code, 'data_rule_failed', 'a failing child rule' ) or diag show($error);
    is_deeply( rows(), $before, 'writes nothing' );
};

subtest 'three levels through the core graph' => sub {
    storage( items => $both, marks => $both, also => [ third( cl_marks => 'ON DELETE CASCADE' ) ] );
    my $error = graph( orders(), [
        [ o => command( insert => 'cl_orders', { reference => 'r', total => 3 } ) ],
        [ i => command( insert => 'cl_items', { position => 1, qty => 2 } ), 'o', 'order_id' ],
        [ m => command( insert => 'cl_marks', { n => 7 } ), 'i', 'item_id' ] ] );
    ok( !$error, 'accepted' ) or diag show($error);
    is_deeply( rows()->{cl_marks}, [ [ 1, 1, 7 ] ], 'the deepest row is stored' );
};

subtest 'rules, constraints and rollback still hold' => sub {
    storage( items => $both, also => [ third( cl_items => 'ON DELETE SET NULL' ) ] );
    seed();
    my $before = rows();
    my $ruled = orders( rules => below( total => 10 ), item_rules => below( qty => 10 ) );
    my $error = nested( $ruled, { %body, total => 10 } );
    is( $error && $error->code, 'data_rule_failed', 'a failing root rule' ) or diag show($error);
    is_deeply( rows(), $before, 'writes nothing' );
    $error = nested( $ruled, { %body, items => [ { position => 1, qty => 1 }, { position => 2, qty => 10 } ] } );
    is( $error && $error->code, 'data_rule_failed', 'a failing rule of the last child' ) or diag show($error);
    is_deeply( rows(), $before, 'writes nothing' );
    $error = nested( orders(), { %body, items => [ { position => 1, qty => 1 }, { position => 2, qty => 1000 } ] } );
    ok( $error && $error->code ne 'required_data_rule_pending', 'the database refuses the last child (CHECK)' )
      or diag show($error);
    is_deeply( rows(), $before, 'root and first child are rolled back' );
    ok( $dbh->{AutoCommit}, 'no transaction is left open' );
};

subtest 'an accepted insert-only graph updates and deletes no tuple (ordinary tables)' => sub {
    my @tables = qw(cl_orders cl_items cl_third);
    $dbh->do("DROP TABLE IF EXISTS pg_temp.$_ CASCADE") for qw(cl_third cl_marks cl_items cl_orders cl_base);
    $dbh->begin_work;
    $dbh->do('CREATE TABLE cl_orders (id SERIAL PRIMARY KEY, reference TEXT, total INTEGER,'
        . " parent_id INTEGER REFERENCES cl_orders(id) $both)");
    $dbh->do("CREATE TABLE cl_items (id SERIAL PRIMARY KEY, order_id INTEGER NOT NULL REFERENCES cl_orders(id) $both,"
        . ' position INTEGER, qty INTEGER CHECK (qty < 1000), UNIQUE (order_id, position))');
    $dbh->do('CREATE TABLE cl_marks (id SERIAL PRIMARY KEY, item_id INTEGER NOT NULL REFERENCES cl_items(id),'
        . ' n INTEGER, UNIQUE (item_id, n))');
    $dbh->do( 'CREATE TABLE cl_third (id SERIAL PRIMARY KEY, o INTEGER REFERENCES cl_orders(id) ON DELETE SET NULL,'
        . ' i INTEGER REFERENCES cl_items(id) ON DELETE CASCADE ON UPDATE CASCADE)' );
    is_deeply( $dbh->selectcol_arrayref( q{SELECT count(*) FROM pg_class WHERE relname = ANY(?)
        AND relpersistence = 'p' AND relnamespace <> pg_my_temp_schema()}, {}, \@tables ), [3], 'the tables are ordinary' );
    my $error = nested( orders( rules => below( total => 10 ), item_rules => below( qty => 10 ) ), \%body );
    ok( !$error, 'accepted' ) or diag show($error);
    my $tuples = $dbh->selectall_arrayref( 'SELECT relname, n_tup_ins, n_tup_upd, n_tup_del'
        . ' FROM pg_stat_xact_user_tables WHERE relname = ANY(?) ORDER BY relname', {}, \@tables );
    is_deeply( $tuples, [ [ 'cl_items', 2, 0, 0 ], [ 'cl_orders', 1, 0, 0 ], [ 'cl_third', 0, 0, 0 ] ],
        'this transaction inserted the three rows and updated and deleted no tuple' );
    $dbh->rollback;
    ok( $dbh->{AutoCommit}, 'the transaction is rolled back' );
};

# --- refused as before: a graph that does not only insert --------------

my $sync = { left_out => 'delete', identity => ['id'] };
my %order  = ( reference => 'r', total => 3 );
my $insert = sub { [ o => command( insert => 'cl_orders', {%order} ) ] };
my $update = sub { [ o => command( update => 'cl_orders', { reference => 'x' }, id => 900 ) ] };
my $item   = sub { [ $_[0] => command( insert => 'cl_items', { position => $_[1], qty => 2 } ), 'o', 'order_id' ] };
my @item_on = ( on => [qw(order_id position)], set => ['qty'] );
my @mark_on = ( on => [qw(item_id n)], set => ['n'] );
my @mixed = (    # label, domain options, nodes, accepted on plain tables, owned sets
    [ 'an update root with an inserted child', {}, [ $update->(), $item->( i => 2 ) ], 1 ],
    [ 'a read-anchor root with an inserted child', {},
        [ [ o => command( update => 'cl_orders', {}, id => 900 ), undef, undef, 1 ], $item->( i => 2 ) ], 1 ],
    [ 'an update child', {}, [ $update->(),
        [ i => command( update => 'cl_items', { qty => 6 }, id => 901 ), 'o', 'order_id' ] ], 1 ],
    [ 'a delete child beside an inserted one', {}, [ $update->(), $item->( a => 2 ),
        [ i => command( delete => 'cl_items', {}, id => 901 ), 'o', 'order_id' ] ], 1 ],
    [ 'an upsert child that updates', {}, [ $update->(),
        [ i => command( upsert => 'cl_items', { position => 1, qty => 6 }, @item_on ), 'o', 'order_id' ] ], 1 ],
    [ 'an upsert child that inserts', {}, [ $update->(),
        [ i => command( upsert => 'cl_items', { position => 9, qty => 6 }, @item_on ), 'o', 'order_id' ] ], 1 ],
    [ 'an insert root with an upsert child', {}, [ $insert->(), $item->( a => 1 ),
        [ i => command( upsert => 'cl_items', { position => 2, qty => 6 }, @item_on ), 'o', 'order_id' ] ], 1 ],
    [ 'an insert root and child with an upsert grandchild', {}, [ $insert->(), $item->( i => 1 ),
        [ m => command( upsert => 'cl_marks', { n => 2 }, @mark_on ), 'i', 'item_id' ] ], 1 ],
    [ 'an insert root with an owned set', { edge => $sync }, [ $insert->(), $item->( i => 1 ) ], 1,
        { parent => 'o', relationship => 'items', nodes => ['i'], delete_missing => 1 } ],
    [ 'an insert root with an empty owned set', { edge => $sync }, [ $insert->() ], 1,
        { parent => 'o', relationship => 'items', nodes => [], delete_missing => 1 } ],
    [ 'an update root with an owned set that deletes', { edge => $sync }, [ $update->(), $item->( i => 2 ) ], 1,
        { parent => 'o', relationship => 'items', nodes => ['i'], delete_missing => 1 } ],
    # A new root owns no stored row, so these are refused on any storage; on
    # cascade tables the storage check must still be what answers.
    [ 'an insert root with an update child', {}, [ $insert->(),
        [ i => command( update => 'cl_items', { qty => 6 }, id => 901 ), 'o', 'order_id' ] ], 0 ],
    [ 'an insert root with a delete child', {}, [ $insert->(),
        [ i => command( delete => 'cl_items', {}, id => 901 ), 'o', 'order_id' ] ], 0 ],
    [ 'an insert root and child with a delete grandchild', {}, [ $insert->(), $item->( i => 1 ),
        [ m => command( delete => 'cl_marks', {}, id => 902 ), 'i', 'item_id' ] ], 0 ],
);
for my $case (@mixed) {
    my ( $label, $options, $nodes, $plain, @sets ) = @$case;
    subtest "refused as before: $label" => sub {
        storage();
        seed();
        $dbh->do('DELETE FROM cl_marks') if $plain;    # the seeded mark would hold its item
        my $error = graph( orders(%$options), $nodes, @sets );
        if ($plain) { ok( !$error, 'control: accepted without referential actions' ) or diag show($error) }
        else { isnt( ( $error ? $error->details->{reason} : undef ) // '', 'storage',
            'control: without referential actions storage is not the reason' ) or diag show($error) }
        storage( items => $both, marks => $both, also => [ third( cl_items => 'ON DELETE CASCADE' ) ] );
        seed();
        my $before = rows();
        refused_storage( graph( orders(%$options), $nodes, @sets ), $before, 'cascade tables' );
    };
}

# Each action of each event is a reason on its own.
for my $event (qw(DELETE UPDATE)) {
    for my $action ( 'CASCADE', 'SET NULL', 'SET DEFAULT' ) {
        storage( also => [ third( cl_orders => "ON $event $action" ) ] );
        seed();
        my $before = rows();
        refused_storage( graph( orders(), [ $update->(), $item->( i => 2 ) ] ), $before,
            "an update root referenced only ON $event $action" );
    }
}

# Only the anchor's table is referenced with an action: the inserted item's
# own table is not, so the anchor's storage check (with its stored rule) is
# what must answer, not the child's.
subtest 'a read anchor with a stored rule, only its table referenced with an action' => sub {
    my $ruled = orders( rules => below( total => 10 ) );
    my @nodes = ( [ o => command( update => 'cl_orders', {}, id => 900 ), undef, undef, 1 ], $item->( i => 2 ) );
    storage();
    seed();
    my $error = graph( $ruled, \@nodes );
    ok( !$error, 'control: accepted without referential actions' ) or diag show($error);
    storage( items => 'ON DELETE CASCADE' );
    seed();
    my $before = rows();
    $error = graph( $ruled, \@nodes );

    # The anchor's projection refuses, so the details carry no reason.
    is( $error && $error->code, 'required_data_rule_pending', 'refused' ) or diag show($error);
    like( $error && $error->message, qr/protected ordinary scalar storage/, 'by the storage check' )
      or diag show($error);
    is( $error && $error->details->{graph_node}, 'o', 'the anchor answers' ) or diag show($error);
    is_deeply( rows(), $before, 'nothing written' );
};

# A graph of one node that is not an insert is not insert-only.
subtest 'a one-node graph that updates, deletes or upserts' => sub {
    my $ruled = orders( rules => below( total => 10 ), conflict => ['reference'] );
    my $unique = 'ALTER TABLE cl_orders ADD UNIQUE (reference)';
    for my $case (    # label, node, accepted on plain tables
        [ 'an update', [ o => command( update => 'cl_orders', { total => 2 }, id => 900 ) ], 1 ],
        [ 'a delete', [ o => command( delete => 'cl_orders', {}, id => 900 ) ], 1 ],

        # A ruled upsert is refused on any storage (no provider-selected
        # branch); on cascade tables the storage check must answer first.
        [ 'an upsert that updates', [ o => command( upsert => 'cl_orders', { reference => 'seed', total => 2 },
            on => ['reference'], set => ['total'] ) ], 0 ],
        [ 'an upsert that inserts', [ o => command( upsert => 'cl_orders', { reference => 'new', total => 2 },
            on => ['reference'], set => ['total'] ) ], 0 ],
      )
    {
        my ( $label, $node, $plain ) = @$case;
        storage( also => [$unique] );
        seed();
        $dbh->do('DELETE FROM cl_marks');
        $dbh->do('DELETE FROM cl_items');
        my $error = graph( $ruled, [$node] );
        if ($plain) { ok( !$error, "$label: control: accepted without referential actions" ) or diag show($error) }
        else { isnt( ( $error ? $error->details->{reason} : undef ) // '', 'storage',
            "$label: control: without referential actions storage is not the reason" ) or diag show($error) }
        storage( items => 'ON DELETE CASCADE', also => [$unique] );
        seed();
        my $before = rows();
        $error = graph( $ruled, [$node] );
        refused_storage( $error, $before, "$label, items ON DELETE CASCADE" );
        is( $error && $error->details->{graph_node}, 'o', "$label: the node answers" ) or diag show($error);
    }
};

# --- refused as before: every other storage limit ----------------------

my $plain_orders = 'id SERIAL PRIMARY KEY, reference TEXT, total INTEGER, parent_id INTEGER';
my $function = q{CREATE OR REPLACE FUNCTION pg_temp.cl_noop() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RETURN NEW; END'};
for my $case (
    [ 'a trigger on the root', also => [ $function,
        'CREATE TRIGGER cl_t BEFORE INSERT ON cl_orders FOR EACH ROW EXECUTE FUNCTION pg_temp.cl_noop()' ] ],
    [ 'a trigger on the child', also => [ $function,
        'CREATE TRIGGER cl_t BEFORE INSERT ON cl_items FOR EACH ROW EXECUTE FUNCTION pg_temp.cl_noop()' ] ],
    [ 'a rewrite rule on the child', also => ['CREATE RULE cl_r AS ON DELETE TO cl_items DO ALSO NOTHING'] ],
    [ 'a generated column on the child',
        also => ['ALTER TABLE cl_items ADD COLUMN twice INTEGER GENERATED ALWAYS AS (qty * 2) STORED'] ],
    [ 'a child that is inherited from', also => ['CREATE TEMP TABLE cl_base () INHERITS (cl_items)'] ],
    [ 'a root that inherits', orders => "CREATE TEMP TABLE cl_orders ($plain_orders) INHERITS (cl_base)",
        before => 'CREATE TEMP TABLE cl_base (total INTEGER)' ],
    [ 'a partitioned root', orders => "CREATE TEMP TABLE cl_orders ($plain_orders) PARTITION BY RANGE (id)",
        also => ['CREATE TEMP TABLE cl_base PARTITION OF cl_orders DEFAULT'] ],
    [ 'a partitioned root without partitions',
        orders => "CREATE TEMP TABLE cl_orders ($plain_orders) PARTITION BY RANGE (id)" ],
  )
{
    my ( $label, %storage ) = @$case;
    $dbh->do('DROP TABLE IF EXISTS pg_temp.cl_orders, pg_temp.cl_base CASCADE');
    if ( my $first = delete $storage{before} ) {

        # storage() drops cl_base, so the root creates it in one statement.
        $storage{orders} = "$first; $storage{orders}";
    }
    storage( items => $both, %storage );
    my $before = rows();
    refused_storage( nested( orders(), \%body ), $before, "$label with a cascade key" );
}

# --- refused as before: writes that are not a graph --------------------

subtest 'scalar inserts, batches and an action over a read anchor keep their answers' => sub {
    my $scalar = sub { command( insert => 'cl_orders', {%order} ) };
    # A delete has no candidate collection. Domain v3 requires all applicable
    # operations to be explicit on collection bindings.
    my $over_items = { schema => 'selecto.data_rules.v1', normalizers => {},
        definitions => { few => { version => 1, test => { op => 'collection.count', max => 5 } } },
        bindings => { few => { operations => ['insert', 'update', 'upsert'], subject => { scope => 'candidate', path => ['items'] },
            rule => { id => 'few', version => 1 } } } };

    # An action over a read-anchor root that adds a child row.
    my $action = {
        add => {
            inputs => { items => { type => 'collection', required => $T } },
            update => {},
            collection_patches => {
                items => {
                    target      => 'items',
                    from_input  => 'items',
                    order_field => 'position',
                },
            },
        },
    };
    my $act = sub {
        my $engine = engine( orders( actions => $action, edge => { left_out => 'keep' } ) );
        return $engine->execute_action( $engine->plan_action( { action => 'add', target => 900,
            inputs => { items => [ { op => 'add', position => 2, qty => 2 } ] } } ) );
    };
    my $ruled = orders( rules => below( total => 10 ) );
    for my $case (
        [ 'a scalar insert under a stored rule', sub { engine($ruled)->execute_write( $scalar->() ) } ],
        [ 'its preview', sub { engine($ruled)->preview_write( $scalar->() ) } ],
        [ 'a scalar insert under a rule over the collection',
            sub { engine( orders( rules => $over_items ) )->execute_write( $scalar->() ) } ],
        [ 'a batch under a stored rule',
            sub { engine($ruled)->execute_batch( Selecto::Write::Batch->new( $scalar->(), $scalar->() ) ) } ],
        [ 'an action that adds a child row', $act ],
      )
    {
        my ( $label, $run ) = @$case;
        storage();
        seed();
        my $error = answer($run);
        ok( !$error, "$label: control: accepted without referential actions" ) or diag show($error);
        storage( items => $both, also => [ third( cl_items => 'ON DELETE CASCADE' ) ] );
        seed();
        my $before = rows();
        refused_storage( answer($run), $before, $label );
    }
    storage( items => $both );
    ok( !answer( sub { engine( orders( scalar => 1 ) )->execute_write( $scalar->() ) } ),
        'a scalar insert without stored rules is accepted, as before' );
};

$dbh->disconnect;
done_testing;
