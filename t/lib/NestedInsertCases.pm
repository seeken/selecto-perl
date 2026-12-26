package NestedInsertCases;

# Owned nested inserts through Selecto::API::EngineHandler, run against one
# live database handle: work orders with their steps (synthetic data only).
# Used by t/api_nested_insert.t (SQLite) and t/api_nested_insert_live.t
# (PostgreSQL).

use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP     ();
use Scalar::Util qw(blessed);
use Storable     qw(dclone);
use Selecto;
use Selecto::API                ();
use Selecto::API::EngineHandler ();
use Selecto::API::NestedInsert ();
use Selecto::Domain             ();
use Selecto::Engine             ();
use Selecto::Expression         ();

my $T = JSON::PP::true;
my @SIDE = ( qw(shared unbounded single frozen closed off noinsert enabled collide),
    map { "lane$_" } 1 .. 9 );
my @TABLES = ( qw(ni_equipment ni_work_orders ni_steps ni_readings ni_boards ni_pins ni_vault ni_slips),
    map { "ni_$_" } @SIDE );

sub _ddl {
    my ($kind) = @_;
    my $id = $kind eq 'postgresql' ? 'SERIAL PRIMARY KEY' : 'INTEGER PRIMARY KEY';
    my $temp = $kind eq 'postgresql' ? 'TEMP ' : '';
    my @readings = map { sprintf 'f%02d INTEGER', $_ } 1 .. 21;
    return (
        "CREATE ${temp}TABLE ni_equipment (id $id, tenant_id TEXT NOT NULL, name TEXT NOT NULL)",
        "CREATE ${temp}TABLE ni_work_orders (id $id, tenant_id TEXT NOT NULL, reference TEXT NOT NULL,"
          . ' equipment_id INTEGER REFERENCES ni_equipment(id), priority INTEGER)',
        "CREATE ${temp}TABLE ni_steps (id $id, tenant_id TEXT NOT NULL,"
          . ' work_order_id INTEGER NOT NULL REFERENCES ni_work_orders(id),'
          . ' position INTEGER NOT NULL CHECK (position > 0), note TEXT UNIQUE, due_on DATE,'
          . ' tool_id INTEGER REFERENCES ni_equipment(id), secret TEXT, managed TEXT,'
          . ' reviewed TEXT, inspector TEXT)',
        "CREATE ${temp}TABLE ni_readings (id $id, tenant_id TEXT NOT NULL,"
          . ' work_order_id INTEGER NOT NULL REFERENCES ni_work_orders(id), '
          . join( ', ', @readings ) . ')',
        "CREATE ${temp}TABLE ni_boards (id $id, tenant_id TEXT, title TEXT NOT NULL)",
        "CREATE ${temp}TABLE ni_vault (id $id, label TEXT NOT NULL, memo TEXT,"
          . " serial TEXT UNIQUE DEFAULT 'same')",
        "CREATE ${temp}TABLE ni_slips (id $id, tenant_id TEXT NOT NULL,"
          . ' work_order_id INTEGER NOT NULL REFERENCES ni_work_orders(id), position INTEGER,'
          . " label TEXT NOT NULL, code TEXT UNIQUE DEFAULT 'same')",
        "CREATE ${temp}TABLE ni_pins (id $id, tenant_id TEXT, board_id INTEGER NOT NULL"
          . ' REFERENCES ni_boards(id), label TEXT)',
        map { "CREATE ${temp}TABLE ni_$_ (id $id, tenant_id TEXT NOT NULL,"
              . ' work_order_id INTEGER NOT NULL REFERENCES ni_work_orders(id), position INTEGER)' } @SIDE,
    );
}

sub _relation {
    my ( $table, %columns ) = @_;
    my $tenant_field = delete $columns{tenant_field};
    return {
        source_table => $table,
        ( $tenant_field ? ( tenant_field => $tenant_field ) : () ),
        primary_key  => 'id',
        fields       => [ sort keys %columns ],
        columns      => {
            map {
                my $c = $columns{$_};
                ( $_ => ref($c) ? $c : { type => $c } )
            } keys %columns
        },
        associations => {},
    };
}

# What the foreign keys of a work order and of a step refer to.
my $EQUIPMENT = _relation( 'ni_equipment', tenant_field => 'tenant_id', id => 'integer', tenant_id => 'string', name => 'string' );
my $SCOPE = { tenant => { required => $T, field => 'tenant_id',
        satisfied_by => ['trusted_context'] } };

sub steps_domain {
    return {
        schema_version => 1, domain_version => '1.0.0', name => 'Steps',
        source => _relation( 'ni_steps', tenant_field => 'tenant_id',
            id => 'integer', tenant_id => 'string', work_order_id => 'integer',
            position => 'integer', note => 'string', due_on => 'date',
            tool_id => 'integer', secret => { type => 'string', internal => $T },
            managed => 'string', reviewed => 'string', inspector => 'string' ),
        schemas => { equipment => dclone($EQUIPMENT) }, joins => {},
        writes => {
            operations => { insert => { enabled => $T } },
            fields => {
                position  => { insertable => $T, required => $T },
                note      => { insertable => $T },
                due_on    => { insertable => $T },
                tool_id   => { insertable => $T },
                secret    => { insertable => $T },
                managed   => { insertable => $T, server_managed => $T },
                reviewed  => { updatable  => $T },
                tenant_id => { insertable => $T },
                work_order_id => { insertable => $T },
            },
            scope => $SCOPE,
            constraints => { foreign_keys => { tool_id => { source => 'input',
                references => { relation => 'ni_equipment', field => 'id',
                    tenant_field => 'tenant_id' } } } },
        },
    };
}

# A small child on its own table: one relationship per physical edge.
sub side_domain {
    my ($name) = @_;
    return {
        schema_version => 1, domain_version => '1.0.0', name => "Side $name",
        source => _relation( "ni_$name", tenant_field => 'tenant_id', id => 'integer', tenant_id => 'string',
            work_order_id => 'integer', position => 'integer' ),
        schemas => {}, joins => {},
        writes => {
            operations => { insert => { enabled => $T } },
            fields => { position => { insertable => $T }, tenant_id => { insertable => $T } },
            scope => $SCOPE,
        },
    };
}

sub readings_domain {
    my %columns = map { ( sprintf( 'f%02d', $_ ) => 'integer' ) } 1 .. 21;
    return {
        schema_version => 1, domain_version => '1.0.0', name => 'Readings',
        source => _relation( 'ni_readings', tenant_field => 'tenant_id', id => 'integer', tenant_id => 'string',
            work_order_id => 'integer', %columns ),
        schemas => {}, joins => {},
        writes => {
            operations => { insert => { enabled => $T } },
            fields => { tenant_id => { insertable => $T },
                map { ( $_ => { insertable => $T } ) } keys %columns },
            scope => $SCOPE,
        },
    };
}

# The root domain. Only steps and readings are admitted; every other
# relationship lacks one condition and must look like an unknown field.
sub orders_domain {
    my $steps = steps_domain();
    my %rel = (
        writable => $T, cardinality => 'many', ownership => 'owned',
        allowed_ops => ['insert'], child_key => 'work_order_id',
    );
    return {
        schema_version => 1, domain_version => '1.0.0', name => 'Work Orders',
        domain_fingerprint => 'sha256:nested-insert-cases',
        source => _relation( 'ni_work_orders', tenant_field => 'tenant_id', id => 'integer', tenant_id => 'string',
            reference => 'string', equipment_id => 'integer', priority => 'integer' ),
        schemas => { equipment => dclone($EQUIPMENT) }, joins => {},
        writes => {
            operations => {
                insert => { enabled => $T, returning => [qw(id reference)] },
                update => { enabled => $T },
                delete => { enabled => $T },
                upsert => { enabled => $T, conflict_targets => [ ["id"] ] },
            },
            fields => {
                reference    => { insertable => $T, updatable => $T, required => $T },
                equipment_id => { insertable => $T },
                priority     => { insertable => $T },
                tenant_id    => { insertable => $T },
            },
            scope => $SCOPE,
            constraints => { foreign_keys => { equipment_id => { source => 'input',
                references => { relation => 'ni_equipment', field => 'id',
                    tenant_field => 'tenant_id' } } } },
            relationships => {
                steps    => { %rel, domain => $steps, min_items => 1, max_items => 3 },
                readings => { %rel, domain => readings_domain(), max_items => 1000 },
                shared    => { %rel, domain => side_domain('shared'), max_items => 3,
                    ownership => 'shared_reference' },
                unbounded => { %rel, domain => side_domain('unbounded') },
                single    => { %rel, domain => side_domain('single'), max_items => 1,
                    cardinality => 'one' },
                frozen    => { %rel, domain => side_domain('frozen'), max_items => 3,
                    allowed_ops => ['update'] },
                closed    => { %rel, domain => side_domain('closed'), max_items => 3,
                    writable => JSON::PP::false },
                off       => { %rel, domain => side_domain('off'), max_items => 3,
                    enabled => JSON::PP::false },
                # The child domain itself does not allow insert.
                noinsert  => { %rel, max_items => 3, domain => {
                    %{ side_domain('noinsert') },
                    writes => { %{ side_domain('noinsert')->{writes} },
                        operations => { update => { enabled => $T } } } } },
                # enabled stands for writable, as the core reads it.
                enabled   => { ( map { ( $_ => $rel{$_} ) } grep { $_ ne 'writable' } keys %rel ),
                    enabled => $T, domain => side_domain('enabled'), max_items => 2 },
            },
        },
    };
}

# A subtest that reports a die as a failure, so one case cannot end the file.
sub _case {
    my ( $name, $code ) = @_;
    subtest $name => sub {
        my $ok = eval { $code->(); 1 };
        fail( 'the case died: ' . ( $@ // '' ) ) unless $ok;
    };
}

sub _snapshot {
    my ($dbh) = @_;
    return { map {
        my $t = $_;
        ( $t => $dbh->selectall_arrayref("SELECT * FROM $t ORDER BY id") )
    } @TABLES };
}

sub _error {
    my ($run) = @_;
    my $ok = eval { $run->(); 1 };
    return undef if $ok;
    my $error = $@;
    return $error if blessed($error) && $error->isa('Selecto::Error');
    return Selecto::Error->new( code => 'untyped', message => "$error" );
}

sub run {
    my ( $class, %args ) = @_;
    my ( $kind, $dbh, $adapter ) = @args{qw(kind dbh adapter)};
    $dbh->do($_) for _ddl($kind);
    $dbh->do(q{INSERT INTO ni_equipment (tenant_id, name) VALUES ('A', 'press'), ('B', 'lathe')});
    my ($press) = $dbh->selectrow_array(q{SELECT id FROM ni_equipment WHERE tenant_id = 'A'});
    my ($lathe) = $dbh->selectrow_array(q{SELECT id FROM ni_equipment WHERE tenant_id = 'B'});

    my $raw     = orders_domain();
    my $domain  = Selecto::Domain->parse($raw);
    my $engine  = Selecto::Engine->new( domain => $domain, adapter => $adapter,
        scope => { tenant => 'A' } );
    my $handler = Selecto::API::EngineHandler->new;
    my $api     = Selecto::API->new( domain => $domain, base_path => '/api' );
    my $http = sub {
        my ( $body, $on ) = @_;
        my $response = $api->request(
            { method => 'POST', path => '/api/write', body => $body },
            { write => sub {
                my ($intent) = @_;
                my $data = eval { $handler->write( $on // $engine, $intent ) };
                return [ 'ok', $data ] unless $@;
                my $e = $@;
                die $e unless blessed($e) && $e->isa('Selecto::Error');
                return [ 'error', { code => $e->code, message => $e->message,
                    details => $e->details } ];
            } } );
        return ( $response->{status}, JSON::PP->new->decode( $response->{body} ) );
    };
    # An accepted write; a refusal fails the test without ending the file.
    my $accept = sub {
        my $result = eval { $handler->write(@_) };
        my $error  = $@;
        ok( !$error, 'accepted' )
          or diag( blessed($error) ? $error->code . ': ' . $error->message : "$error" );
        return $result // {};
    };
    my $insert = sub { +{ operation => 'insert', assignments => { reference => 'wo', %{ $_[0] } } } };

    # A refusal: the typed error, the HTTP status and public issue, and
    # nothing written in any tenant.
    my $refused = sub {
        my ( $name, $body, $code, $issue, %opts ) = @_;
        _case "$kind: $name" => sub {
            my $before = _snapshot($dbh);
            my $error  = _error( sub { $handler->write( $opts{engine} // $engine, $body ) } );
            ok( $error, 'refused' ) or return;
            is( $error->code, $code, "code $code" );
            is( $error->details->{issue}, $issue, 'issue ' . ( $issue // 'none' ) );
            is_deeply( $error->details->{$_}, $opts{details}{$_}, "detail $_" )
              for sort keys %{ $opts{details} // {} };
            my ( $status, $response ) = $http->( $body, $opts{engine} );
            is( $status, $opts{status} // 422, 'HTTP status' );
            is( $response->{error}{code}, $code, 'public code' );
            is( $response->{error}{details}{issue}, $issue, 'public issue' );
            is_deeply( _snapshot($dbh), $before, 'no row written or changed in any tenant' );
        };
    };

    _case "$kind: accepted insert writes the parent and every child" => sub {
        my $before = _snapshot($dbh);
        my $result = $accept->( $engine, $insert->( {
            reference => 'WO-1', equipment_id => $press,
            steps => [ { position => 1, note => 'inspect', due_on => '2026-12-09', tool_id => $press },
                { position => 2, note => undef } ] } ) );
        is_deeply( $result, { operation => 'insert', affected_rows => 1 },
            'the response is a scalar insert of the root row; the count is the root only' );
        my $after = _snapshot($dbh);
        is( scalar @{ $after->{ni_work_orders} }, @{ $before->{ni_work_orders} } + 1, 'one parent row' );
        my ($parent) = $dbh->selectall_arrayref(
            q{SELECT id, tenant_id, reference, equipment_id FROM ni_work_orders WHERE reference = 'WO-1'});
        is( scalar @$parent, 1, 'the parent is stored once' );
        my ( $id, $tenant, undef, $equipment ) = @{ $parent->[0] };
        is( $tenant, 'A', 'the parent tenant comes from the trusted context' );
        is( $equipment, $press, 'the parent reference is stored' );
        my $children = $dbh->selectall_arrayref(
            'SELECT tenant_id, work_order_id, position, note, tool_id FROM ni_steps ORDER BY position');
        is_deeply( $children, [ [ 'A', $id, 1, 'inspect', $press ], [ 'A', $id, 2, undef, undef ] ],
            'every child row is stored with the server-set parent key and tenant' );
        my ($due) = $dbh->selectrow_array('SELECT due_on FROM ni_steps WHERE position = 1');
        like( "$due", qr/\A2026-12-09/, 'a child date is stored' );
        is_deeply( $after->{ni_readings}, [], 'an omitted optional relationship writes nothing' );
    };

    _case "$kind: the answer is the root row's count, through Selecto::API too" => sub {
        my $result = $accept->( $engine,
            $insert->( { reference => 'WO-2', steps => [ { position => 3 }, { position => 4 } ] } ) );
        is_deeply( $result, { operation => 'insert', affected_rows => 1 },
            'one root row, whatever the number of children' );
        my ($count) = $dbh->selectrow_array(
            q{SELECT count(*) FROM ni_steps s JOIN ni_work_orders w ON w.id = s.work_order_id WHERE w.reference = 'WO-2'});
        is( $count, 2, 'its child rows were written' );
        my ( $status, $response ) = $http->( $insert->( { reference => 'WO-3', steps => [ { position => 1 } ] } ) );
        is( $status, 200, 'HTTP 200 through Selecto::API' );
        is_deeply( $response->{data}, { operation => 'insert', affected_rows => 1 }, 'public data' );
        $result = $accept->( $engine,
            { %{ $insert->( { reference => 'WO-4', steps => [ { position => 1 } ] } ) }, expected_count => 1 } );
        is( $result->{affected_rows}, 1, 'expected_count 1 is the root row' );
    };

    _case "$kind: rows up to the API ceilings" => sub {
        my $rows = sub {
            my ( $count, $fields ) = @_;
            return [ map { my $r = $_; +{ map { ( sprintf( 'f%02d', $_ ) => $r ) } 1 .. $fields } } 1 .. $count ];
        };
        my $result = $accept->( $engine, $insert->( { reference => 'WO-wide-15',
            steps => [ { position => 1 } ], readings => $rows->( 100, 15 ) } ) );
        is( $result->{affected_rows}, 1, '100 rows of 15 fields are accepted' );
        my ($count) = $dbh->selectrow_array('SELECT count(*) FROM ni_readings');
        is( $count, 100, 'all 100 child rows are stored' );

        # PostgreSQL takes 100 rows of 20 fields. On SQLite the core's
        # lowered-graph budget (10,000 nodes) is reached first: a 422 refusal
        # that writes nothing, never a partial write or a 500.
        my $before = _snapshot($dbh);
        my $body = $insert->( { reference => 'WO-wide-20', steps => [ { position => 1 } ],
            readings => $rows->( 100, 20 ) } );
        my $error = _error( sub { $result = $handler->write( $engine, $body ) } );
        if ( $kind eq 'postgresql' ) {
            ok( !$error, '100 rows of 20 fields are accepted' );
            ($count) = $dbh->selectrow_array('SELECT count(*) FROM ni_readings');
            is( $count, 200, 'and stored' );
        }
        else {
            is( $error && $error->code, 'invalid_graph', 'the core graph budget refuses 100 rows of 20 fields' );
            is( Selecto::API::error_status( $error->code ), 422, 'as a 422' );
            is_deeply( _snapshot($dbh), $before, 'writing nothing' );
        }
    };

    # Each refusal in the contract, with its stable issue code.
    $refused->( 'update with a relationship', { operation => 'update',
            assignments => { steps => [ { position => 1 } ] },
            filters => [ { field => 'id', op => 'eq', value => 1 } ] },
        'invalid_api_write', 'nested_operation_not_insert' );
    $refused->( q{upsert with a relationship}, { operation => q{upsert},
            assignments => { reference => q{x}, steps => [ { position => 1 } ] },
            conflict_target => [q{id}], upsert_update_fields => [q{reference}] },
        q{invalid_api_write}, q{nested_operation_not_insert} );
    $refused->( 'delete with a relationship', { operation => 'delete',
            assignments => { steps => [ { position => 1 } ] },
            filters => [ { field => 'id', op => 'eq', value => 1 } ] },
        'invalid_api_write', 'nested_operation_not_insert' );
    $refused->( 'children as an object of operations',
        $insert->( { steps => { create => [ { position => 1 } ] } } ),
        'invalid_api_write', 'nested_items_not_array', details => { field => 'steps' } );
    $refused->( 'children as a scalar', $insert->( { steps => 'one' } ),
        'invalid_api_write', 'nested_items_not_array' );
    $refused->( 'fewer children than min_items', $insert->( { steps => [] } ),
        'invalid_api_write', 'nested_items_below_minimum', details => { minimum => 1 } );
    $refused->( 'more children than max_items',
        $insert->( { steps => [ map { { position => $_ } } 1 .. 4 ] } ),
        'invalid_api_write', 'nested_items_above_maximum', details => { maximum => 3 } );
    $refused->( 'more children than the API ceiling (domain allows 1000)',
        $insert->( { readings => [ map { { f01 => $_ } } 1 .. 101 ] } ),
        'invalid_api_write', 'nested_api_ceiling_exceeded', details => { maximum => 100 } );
    $refused->( 'a child row that is not an object', $insert->( { steps => [ { position => 1 }, 7 ] } ),
        'invalid_api_write', 'nested_item_not_object', details => { index => 1 } );
    $refused->( 'a child row of 21 fields',
        $insert->( { readings => [ { map { ( sprintf( 'f%02d', $_ ) => 1 ) } 1 .. 21 } ] } ),
        'invalid_api_write', 'nested_api_ceiling_exceeded', details => { maximum => 20 } );
    $refused->( 'an object child value', $insert->( { steps => [ { position => { value => 1 } } ] } ),
        'invalid_api_write', 'nested_value_not_scalar', details => { fields => ['position'] } );
    $refused->( 'an array child value', $insert->( { steps => [ { position => 1, note => ['a'] } ] } ),
        'invalid_api_write', 'nested_value_not_scalar' );
    $refused->( 'a second level of nesting',
        $insert->( { steps => [ { position => 1, substeps => [ { position => 1 } ] } ] } ),
        'invalid_api_write', 'nested_depth_exceeded' );
    $refused->( 'an unknown child field', $insert->( { steps => [ { position => 1, colour => 'red' } ] } ),
        'invalid_api_write', 'nested_child_field_unknown', details => { fields => ['colour'] } );
    $refused->( 'an internal child field', $insert->( { steps => [ { position => 1, secret => 'x' } ] } ),
        'invalid_api_write', 'nested_child_field_unknown', details => { fields => ['secret'] } );
    $refused->( 'a child field that is not insertable',
        $insert->( { steps => [ { position => 1, reviewed => 'x' } ] } ),
        'operation_forbidden', 'nested_child_field_not_writable', status => 403,
        details => { fields => ['reviewed'] } );
    $refused->( 'a public child column without a write declaration',
        $insert->( { steps => [ { position => 1, inspector => 'x' } ] } ),
        'operation_forbidden', 'nested_child_field_not_writable', status => 403 );
    $refused->( 'a server-managed child field', $insert->( { steps => [ { position => 1, managed => 'x' } ] } ),
        'invalid_api_write', 'nested_server_managed_field' );
    $refused->( 'the child parent key', $insert->( { steps => [ { position => 1, work_order_id => 1 } ] } ),
        'invalid_api_write', 'nested_parent_key_supplied', details => { fields => ['work_order_id'] } );
    $refused->( 'the child tenant field, even the trusted tenant',
        $insert->( { steps => [ { position => 1, tenant_id => 'A' } ] } ),
        'invalid_api_write', 'nested_tenant_field_supplied' );
    $refused->( 'the child tenant field of another tenant',
        $insert->( { steps => [ { position => 1, tenant_id => 'B' } ] } ),
        'invalid_api_write', 'nested_tenant_field_supplied' );
    $refused->( 'a child identity', $insert->( { steps => [ { id => 1, position => 1 } ] } ),
        'invalid_api_write', 'nested_identity_supplied' );
    for my $marker ( '$id', '$operation', '$delete' ) {
        $refused->( "child operation marker $marker",
            $insert->( { steps => [ { position => 1, $marker => 1 } ] } ),
            'invalid_api_write', 'nested_operation_marker' );
    }

    # Only a $ key is a marker: any other unknown key is an unknown field.
    for my $key (qw(_op _delete op operation update delete link)) {
        $refused->( "child key $key that is not a field",
            $insert->( { steps => [ { position => 1, $key => 1 } ] } ),
            'invalid_api_write', 'nested_child_field_unknown', details => { fields => [$key] } );
    }
    $refused->( 'a child date that is not a date',
        $insert->( { steps => [ { position => 1, due_on => '2026-02-30' } ] } ),
        'invalid_api_write', undef );
    $refused->( 'a missing required child field', $insert->( { steps => [ { note => 'x' } ] } ),
        'missing_required_write_fields', 'nested_missing_required_write_fields',
        details => { fields => ['position'], index => 0 } );
    for my $option (
        [ filters => [] ], [ conflict_target => ['id'] ], [ upsert_update_fields => ['reference'] ],
        [ row_revision => 'r1' ], [ expected_count => 2 ], [ returning => ['reference'] ] )
    {
        $refused->( "$option->[0] with a relationship",
            { %{ $insert->( { steps => [ { position => 1 } ] } ) }, @$option },
            'invalid_api_write', 'nested_member_unsupported', details => { field => $option->[0] } );
    }
    _case "$kind: If-Match with a relationship" => sub {
        my $error = _error( sub { $handler->write( $engine,
            $insert->( { steps => [ { position => 1 } ] } ), { if_match => '"r1"' } ) } );
        is( $error && $error->details->{issue}, 'nested_member_unsupported', 'refused' );
    };

    # Write authority and tenant scope.
    $refused->( 'a reference to another tenant\'s row on the root',
        $insert->( { equipment_id => $lathe, steps => [ { position => 1 } ] } ),
        'cardinality_mismatch', undef );
    $refused->( 'a reference to another tenant\'s row on a child',
        $insert->( { steps => [ { position => 1 }, { position => 2, tool_id => $lathe } ] } ),
        'cardinality_mismatch', undef );
    {
        my $unscoped = Selecto::Engine->new( domain => $domain, adapter => $adapter );
        $refused->( 'an engine without a trusted tenant',
            $insert->( { steps => [ { position => 1 } ] } ),
            'missing_tenant_scope', undef, engine => $unscoped, status => 403 );
    }
    # Child-domain parity pairs: a child that declares a tenant field but no
    # tenant write scope refuses every scalar insert, so its relationship is
    # not admitted (it answers exactly as an unknown field) and no child row
    # is written, with or without a trusted tenant, under a root that is
    # tenant-scoped or not.
    {
        my $pins = sub {
            my (%o) = @_;
            return {
                schema_version => 1, domain_version => '1.0.0', name => 'Pins',
                source => { %{ _relation( 'ni_pins', id => 'integer',
                    tenant_id => 'string', board_id => 'integer', label => 'string' ) },
                    tenant_field => 'tenant_id', ( $o{readonly} ? ( readonly => $T ) : () ) },
                schemas => {}, joins => {},
                writes => { operations => { insert => { enabled => $T } },
                    fields => { label => { insertable => $T }, board_id => { insertable => $T } },
                    ( $o{scope} ? ( scope => dclone($SCOPE) ) : () ) },
            };
        };
        my $boards = sub {
            my ( $scoped, $child ) = @_;
            return {
                schema_version => 1, domain_version => '1.0.0', name => 'Boards',
                source => { %{ _relation( 'ni_boards', id => 'integer',
                    tenant_id => 'string', title => 'string' ) },
                    ( $scoped ? ( tenant_field => 'tenant_id' ) : () ) },
                schemas => {}, joins => {},
                writes => {
                    operations => { insert => { enabled => $T } },
                    fields => { title => { insertable => $T } },
                    ( $scoped ? ( scope => dclone($SCOPE) ) : () ),
                    ( $child ? ( relationships => { pins => {
                        writable => $T, cardinality => 'many', ownership => 'composition',
                        allowed_ops => ['insert'], child_key => 'board_id', max_items => 5,
                        domain => $child } } ) : () ),
                },
            };
        };
        my $engine_for = sub {
            my ( $raw_domain, $tenant ) = @_;
            return Selecto::Engine->new( domain => Selecto::Domain->parse($raw_domain),
                adapter => $adapter, ( defined $tenant ? ( scope => { tenant => $tenant } ) : () ) );
        };
        $dbh->do(q{INSERT INTO ni_boards (tenant_id, title) VALUES ('A', 'pinned')});
        my ($board) = $dbh->selectrow_array(q{SELECT id FROM ni_boards WHERE title = 'pinned'});
        for my $scoped ( 0, 1 ) {
            for my $tenant ( undef, 'A' ) {
                my $label = ( $scoped ? 'a tenant-scoped root' : 'a root without tenant scope' )
                  . ', ' . ( defined $tenant ? 'a trusted tenant' : 'no trusted tenant' );
                _case "$kind: a child with a tenant field but no tenant write scope ($label)" => sub {
                    my $before = _snapshot($dbh);
                    my $scalar = _error( sub { $handler->write( $engine_for->( $pins->(), $tenant ),
                        { operation => 'insert', assignments => { label => 's', board_id => $board } } ) } );
                    is( $scalar && $scalar->code, 'missing_tenant_scope', 'a scalar insert into the child is refused' );
                    my $body = { operation => 'insert',
                        assignments => { title => 'b', pins => [ { label => 'p' } ] } };
                    my $now  = _error( sub { $handler->write(
                        $engine_for->( $boards->( $scoped, $pins->() ), $tenant ), $body ) } );
                    my $then = _error( sub { $handler->write(
                        $engine_for->( $boards->( $scoped, undef ), $tenant ), $body ) } );
                    ok( $now && $then, 'the nested request is refused' ) or return;
                    is( $now->code, $then->code, 'answers as an unknown field: code' );
                    is( $now->message, $then->message, 'answers as an unknown field: message' );
                    is_deeply( $now->details, $then->details, 'answers as an unknown field: details' );
                    is_deeply( _snapshot($dbh), $before, 'nothing written' );
                    ok( !exists Selecto::API::NestedInsert->admitted(
                        Selecto::Domain->parse( $boards->( $scoped, $pins->() ) ) )->{pins},
                        'not admitted, so not published' );
                };
            }
        }

        # The same child with a tenant write scope: the tenant is request
        # dependent, so a missing one gets the scalar answer (403) and a
        # present one writes the child row under that tenant, never NULL.
        for my $scoped ( 0, 1 ) {
            my $label = $scoped ? 'a tenant-scoped root' : 'a root without tenant scope';
            _case "$kind: a scoped child without a trusted tenant gets the scalar answer ($label)" => sub {
                my $before = _snapshot($dbh);
                my $scalar = _error( sub { $handler->write( $engine_for->( $pins->( scope => 1 ) ),
                    { operation => 'insert', assignments => { label => 's', board_id => $board } } ) } );
                my $nested = _error( sub { $handler->write(
                    $engine_for->( $boards->( $scoped, $pins->( scope => 1 ) ) ),
                    { operation => 'insert', assignments => { title => 'b', pins => [ { label => 'p' } ] } } ) } );
                is( $scalar && $scalar->code, 'missing_tenant_scope', 'scalar: missing_tenant_scope' );
                is( $nested && $nested->code, 'missing_tenant_scope', 'nested: missing_tenant_scope' );
                is( Selecto::API::error_status( $nested ? $nested->code : '' ), 403, 'nested: 403' );
                is_deeply( _snapshot($dbh), $before, 'nothing written' );
            };

            # A root without a tenant column takes no write of an engine with a tenant.
            _case "$kind: a scoped child with a trusted tenant under $label is refused" => sub {
                my $before = _snapshot($dbh);
                my $error  = _error( sub { $handler->write(
                    $engine_for->( $boards->( $scoped, $pins->( scope => 1 ) ), 'A' ),
                    { operation => 'insert', assignments => { title => 'b', pins => [ { label => 'p' } ] } } ) } );
                is( $error && $error->code, 'missing_tenant_scope', 'missing_tenant_scope' );
                is_deeply( _snapshot($dbh), $before, 'nothing written' );
            } unless $scoped;
            next unless $scoped;
            _case "$kind: a scoped child with a trusted tenant stores that tenant ($label)" => sub {
                ok( !_error( sub { $handler->write(
                    $engine_for->( $boards->( $scoped, $pins->( scope => 1 ) ), 'A' ),
                    { operation => 'insert', assignments => { title => "t$scoped", pins => [ { label => "q$scoped" } ] } } ) } ),
                    'accepted' );
                is_deeply( $dbh->selectall_arrayref( 'SELECT tenant_id FROM ni_pins WHERE label = ?',
                    undef, "q$scoped" ), [ ['A'] ], 'the child row carries the trusted tenant' );
                is_deeply( $dbh->selectall_arrayref('SELECT id FROM ni_pins WHERE tenant_id IS NULL'),
                    [], 'no child row with a NULL tenant' );
            };
        }

        # A read-only child source is not admitted: the relationship answers
        # exactly as an unknown field and writes nothing. (source.readonly is
        # metadata to Perl's core, which still accepts a scalar insert into
        # it; the nested path is stricter.)
        for my $scoped ( 0, 1 ) {
            my $label = $scoped ? 'a tenant-scoped root' : 'a root without tenant scope';
            _case "$kind: a read-only child source is not admitted ($label)" => sub {
                my $before = _snapshot($dbh);
                my $body = { operation => 'insert',
                    assignments => { title => 'ro', pins => [ { label => 'ro-nested' } ] } };
                my $child = $pins->( scope => 1, readonly => 1 );
                my $now  = _error( sub { $handler->write(
                    $engine_for->( $boards->( $scoped, $child ), 'A' ), $body ) } );
                my $then = _error( sub { $handler->write(
                    $engine_for->( $boards->( $scoped, undef ), 'A' ), $body ) } );
                ok( $now && $then, 'refused' ) or return;
                is( $now->code, $then->code, 'answers as an unknown field: code' );
                is( $now->message, $then->message, 'answers as an unknown field: message' );
                is_deeply( $now->details, $then->details, 'answers as an unknown field: details' );
                is_deeply( _snapshot($dbh), $before, 'nothing written' );
            };
        }
    }

    # A required relationship that is left out answers as one with too few
    # items, not with a core graph error.
    $refused->( 'a required relationship left out', $insert->( {} ),
        'invalid_api_write', 'nested_items_below_minimum',
        details => { field => 'steps', minimum => 1 } );
    for my $case (
        [ 'a root reference without a tenant field', sub {
            delete $_[0]{writes}{constraints}{foreign_keys}{equipment_id}{references}{tenant_field};
            delete $_[0]{schemas}{equipment} },
          { equipment_id => $press, steps => [ { position => 1 } ] }, 'equipment_id' ],
        [ 'a root reference to a shared relation', sub {
            $_[0]{writes}{constraints}{foreign_keys}{equipment_id}{references}{tenant_field} = JSON::PP::false;
            delete $_[0]{schemas}{equipment} },
          { equipment_id => $press, steps => [ { position => 1 } ] }, 'equipment_id' ],
        [ 'a root to-one association key without a declared reference', sub {
            my $steps = $_[0]{writes}{relationships}{steps}{domain};
            delete $_[0]{writes}{constraints};
            delete $steps->{writes}{constraints};
            delete $steps->{schemas}{equipment};
            $_[0]{source}{associations}{equipment} = { queryable => 'equipment',
                owner_key => 'equipment_id', related_key => 'id', cardinality => 'one' };
            $_[0]{schemas}{equipment} = _relation( 'ni_equipment', id => 'integer',
                tenant_id => 'string', name => 'string' ) },
          { equipment_id => $press, steps => [ { position => 1 } ] }, 'equipment_id' ],
        [ 'a child reference without a tenant field', sub {
            delete $_[0]{writes}{relationships}{steps}{domain}{writes}{constraints}
              {foreign_keys}{tool_id}{references}{tenant_field};
            delete $_[0]{writes}{relationships}{steps}{domain}{schemas}{equipment} },
          { steps => [ { position => 1, tool_id => $press } ] }, 'tool_id' ],
      )
    {
        my ( $name, $edit, $values, $field ) = @$case;
        my $variant = dclone($raw);
        $edit->($variant);
        my $on = Selecto::Engine->new( domain => Selecto::Domain->parse($variant),
            adapter => $adapter, scope => { tenant => 'A' } );
        $refused->( $name, $insert->($values), 'invalid_api_write', 'foreign_key_tenant_scope_undeclared',
            engine => $on, details => { fields => [$field] } );
    }

    _case "$kind: at most 8 relationships in one request" => sub {
        my $wide = dclone($raw);
        my $steps = $wide->{writes}{relationships}{steps};
        $wide->{writes}{relationships}{"lane$_"} =
          { %{ dclone($steps) }, min_items => 0, domain => side_domain("lane$_") } for 1 .. 9;
        my $on = Selecto::Engine->new( domain => Selecto::Domain->parse($wide),
            adapter => $adapter, scope => { tenant => 'A' } );
        my $before = _snapshot($dbh);
        my $error = _error( sub { $handler->write( $on, $insert->( {
            steps => [ { position => 1 } ], map { ( "lane$_" => [] ) } 1 .. 8 } ) ) } );
        is( $error && $error->details->{issue}, 'nested_api_ceiling_exceeded', 'nine are refused' );
        is_deeply( _snapshot($dbh), $before, 'nothing written' );
        my $result = $accept->( $on, $insert->( {
            reference => 'WO-lanes', steps => [ { position => 1 } ], map { ( "lane$_" => [] ) } 1 .. 7 } ) );
        is( $result->{affected_rows}, 1, 'eight are accepted' );
    };

    _case "$kind: an unpublished relationship is indistinguishable from an unknown field" => sub {
        my $before = _snapshot($dbh);
        my ( $unknown_status, $unknown ) = $http->( $insert->( { nosuch => [ { position => 1 } ] } ) );
        my $unknown_error = _error( sub { $handler->write( $engine, $insert->( { nosuch => [ { position => 1 } ] } ) ) } );
        is( $unknown_status, 422, 'an unknown field is 422' );
        for my $name (qw(shared unbounded single frozen closed off noinsert)) {
            my $body = $insert->( { $name => [ { position => 1 } ] } );
            my ( $status, $response ) = $http->($body);
            is( $status, $unknown_status, "$name: same status" );
            is_deeply( $response, $unknown, "$name: same public body" );
            my $error = _error( sub { $handler->write( $engine, $body ) } );
            is( $error->code, $unknown_error->code, "$name: same code" );
            is( $error->message =~ s/\Q$name\E/NAME/r, $unknown_error->message =~ s/nosuch/NAME/r,
                "$name: same message shape" );
            is_deeply( $error->details, $unknown_error->details, "$name: same details" );
        }
        is_deeply( _snapshot($dbh), $before, 'nothing written' );
        my $result = $accept->( $engine, $insert->( { reference => 'WO-pub', steps => [ { position => 1 } ] } ) );
        is( $result->{affected_rows}, 1, 'while the published relationship is accepted' );
    };

    _case "$kind: scalar refusals are unchanged" => sub {
        my $before = _snapshot($dbh);
        for my $value ( { nested => 1 }, [ 1, 2 ], [ { position => 1 } ] ) {
            my $error = _error( sub { $handler->write( $engine, $insert->( { priority => $value } ) ) } );
            is( $error && $error->code, 'invalid_api_write', 'a plain field refuses ' . ref($value) );
            is( $error && $error->message, 'assignment priority must be a JSON scalar', 'with the scalar message' );
            ok( !exists $error->details->{issue}, 'and no nested issue' );
        }
        my $error = _error( sub { $handler->write( $engine,
            { operation => 'insert', assignments => [ { reference => 'x' } ] } ) } );
        is( $error && $error->message, 'assignments must be an object', 'assignments stays an object' );
        is_deeply( _snapshot($dbh), $before, 'nothing written' );
    };

    _case "$kind: a failing later child rolls back the whole graph" => sub {
        for my $case (
            [ 'CHECK', [ { position => 1, note => 'first' }, { position => -2, note => 'second' } ],
              'database_check_violation' ],
            [ 'UNIQUE', [ { position => 1, note => 'dup' }, { position => 2, note => 'dup' } ],
              'database_unique_violation' ],
          )
        {
            my ( $name, $steps, $code ) = @$case;
            my $before = _snapshot($dbh);
            my ( $status, $response ) = $http->( $insert->( { reference => "WO-$name", steps => $steps } ) );
            is( $status, 422, "$name: 422" );
            is( $response->{error}{code}, $code, "$name: $code" );
            unlike( JSON::PP->new->canonical->encode($response), qr/position|ni_steps|second|dup|constraint failed|violates/i,
                "$name: no driver text, SQL or values" );
            is_deeply( _snapshot($dbh), $before, "$name: no parent and no child row in any tenant" );
        }
    };

    _case "$kind: a scalar insert that breaks a CHECK constraint is the same refusal" => sub {
        my $steps = Selecto::Engine->new( domain => Selecto::Domain->parse( steps_domain() ),
            adapter => $adapter, scope => { tenant => 'A' } );
        $dbh->do(q{INSERT INTO ni_work_orders (tenant_id, reference) VALUES ('A', 'WO-scalar')});
        my ($parent) = $dbh->selectrow_array(q{SELECT id FROM ni_work_orders WHERE reference = 'WO-scalar'});
        my $before = _snapshot($dbh);
        my $error = _error( sub { $handler->write( $steps,
            { operation => 'insert', assignments => { work_order_id => $parent, position => 0 } } ) } );
        is( $error && $error->code, 'database_check_violation', 'database_check_violation' );
        is( Selecto::API::error_status( $error->code ), 422, 'HTTP 422' );
        is_deeply( _snapshot($dbh), $before, 'nothing written' );
    };

    _case "$kind: a relationship declared enabled (not writable) is accepted end to end" => sub {
        my $result = $accept->( $engine, $insert->( { reference => 'WO-enabled',
            steps => [ { position => 1 } ], enabled => [ { position => 7 }, { position => 8 } ] } ) );
        is( $result->{affected_rows}, 1, 'accepted' );
        my $rows = $dbh->selectall_arrayref(
            q{SELECT e.tenant_id, e.position FROM ni_enabled e JOIN ni_work_orders w ON w.id = e.work_order_id
              WHERE w.reference = 'WO-enabled' ORDER BY e.position});
        is_deeply( $rows, [ [ 'A', 7 ], [ 'A', 8 ] ], 'its child rows are stored' );
    };

    _case "$kind: a root field of the same name as a relationship stays the field" => sub {
        my $variant = dclone($raw);
        $variant->{writes}{relationships}{priority} = { writable => $T, cardinality => 'many',
            ownership => 'owned', allowed_ops => ['insert'], child_key => 'work_order_id',
            max_items => 3, domain => side_domain('collide') };
        $variant->{writes}{relationships}{steps}{min_items} = 0;    # a root alone may be inserted
        my $collide = eval { Selecto::Domain->parse($variant) };
        if ( !$collide ) {
            pass( 'the domain refuses a relationship named like a root field: ' . ( blessed($@) ? $@->code : $@ ) );
            return;
        }
        my $on = Selecto::Engine->new( domain => $collide, adapter => $adapter, scope => { tenant => 'A' } );
        is_deeply( Selecto::API::NestedInsert->admitted($collide)->{priority}, undef, 'not admitted' );
        my $before = _snapshot($dbh);
        my $error = _error( sub { $handler->write( $on,
            $insert->( { steps => [ { position => 1 } ], priority => [ { position => 1 } ] } ) ) } );
        is( $error && $error->code, 'invalid_api_write', 'an array on the field is the scalar refusal' );
        is( $error && $error->message, 'assignment priority must be a JSON scalar', 'with the scalar message' );
        ok( !exists $error->details->{issue}, 'no nested issue' );
        is_deeply( _snapshot($dbh), $before, 'nothing written' );
        my $result = $accept->( $on, $insert->( { reference => 'WO-collide', priority => 4 } ) );
        my ($priority) = $dbh->selectrow_array(q{SELECT priority FROM ni_work_orders WHERE reference = 'WO-collide'});
        is( $priority, 4, 'a scalar insert stores the value in the field' );

        # With children the core nested write also reads the key as the field.
        $result = $accept->( $on, $insert->( { reference => 'WO-collide-2', priority => 5,
            steps => [ { position => 1 } ] } ) );
        ($priority) = $dbh->selectrow_array(q{SELECT priority FROM ni_work_orders WHERE reference = 'WO-collide-2'});
        is( $priority, 5, 'with children: the value is stored in the field' );
        my ($count) = $dbh->selectrow_array(q{SELECT count(*) FROM ni_collide});
        is( $count, 0, 'and nothing reaches the same-named relationship' );
        my $api2 = Selecto::API->new( domain => $collide, base_path => '/api' );
        $handler->describe_openapi($api2);
        my $props = $api2->openapi_document->{components}{schemas}{SelectoWrite}{properties}{assignments}{properties};
        ok( !( $props->{priority} && ( $props->{priority}{type} // '' ) eq 'array' ),
            'the relationship is not published' );
    };

    # The core: a hand-built graph that sends rows through a relationship
    # named like a root field is refused (it cannot be governed under that
    # key), and a graph that sends none still meets that relationship's
    # collection bounds.
    _case "$kind: native graph rows through a relationship named like a root field" => sub {
        require Selecto::Write;
        my $variant = dclone($raw);
        $variant->{writes}{relationships}{priority} = { writable => $T, cardinality => 'many',
            ownership => 'owned', allowed_ops => ['insert'], child_key => 'work_order_id',
            max_items => 3, unique_by => [ ['position'] ], domain => side_domain('collide') };
        $variant->{writes}{relationships}{steps}{min_items} = 0;
        my $on = Selecto::Engine->new( domain => Selecto::Domain->parse($variant),
            adapter => $adapter, scope => { tenant => 'A' } );
        my $graph = sub {
            my ( $root, @children ) = @_;
            return Selecto::Write::Graph->new( nodes => [
                { id => 'root', command => Selecto::Write::Command->new( operation => 'insert',
                    relation => 'ni_work_orders', assignments => $root, expected_count => 1 ) },
                map { +{ id => "c$_", command => Selecto::Write::Command->new( operation => 'insert',
                        relation => 'ni_collide', assignments => $children[$_], expected_count => 1 ),
                    bindings => [ { from => 'root', key => 'id', field => 'work_order_id' } ] } } 0 .. $#children,
            ] );
        };
        for my $case (
            [ 'four rows over max_items 3', map { +{ position => $_ } } 1 .. 4 ],
            [ 'two rows breaking unique_by', { position => 1 }, { position => 1 } ],
            [ 'two valid rows', { position => 1 }, { position => 2 } ],
          )
        {
            my ( $name, @rows ) = @$case;
            my $before = _snapshot($dbh);
            ok( _error( sub { $on->execute_graph( $graph->( { reference => "N-$name", priority => 2 }, @rows ) ) } ),
                "$name: refused" );
            is_deeply( _snapshot($dbh), $before, "$name: nothing written" );
        }
        my $bounded = dclone($variant);
        $bounded->{writes}{relationships}{priority}{min_items} = 2;
        my $min = Selecto::Engine->new( domain => Selecto::Domain->parse($bounded),
            adapter => $adapter, scope => { tenant => 'A' } );
        my $before = _snapshot($dbh);
        ok( _error( sub { $min->execute_graph( $graph->( { reference => 'N-min', priority => 2 } ) ) } ),
            'a graph without rows still meets min_items' );
        is_deeply( _snapshot($dbh), $before, 'nothing written' );
    };

    _case "$kind: several relationships over one child table each govern their own rows" => sub {
        my $variant = dclone($raw);
        my $narrow = steps_domain();
        $narrow->{writes}{fields} = { position => { insertable => $T, required => $T },
            tenant_id => { insertable => $T }, work_order_id => { insertable => $T } };
        $variant->{writes}{relationships}{brief} = { writable => $T, cardinality => 'many',
            ownership => 'owned', allowed_ops => ['insert'], child_key => 'work_order_id',
            max_items => 2, domain => $narrow };
        my $domain2 = Selecto::Domain->parse($variant);
        my $on = Selecto::Engine->new( domain => $domain2, adapter => $adapter, scope => { tenant => 'A' } );
        ok( Selecto::API::NestedInsert->admitted($domain2)->{brief}, 'a second relationship on the steps table is admitted' );
        my $result = $accept->( $on, $insert->( { reference => 'WO-two-views',
            steps => [ { position => 1, note => 'full view' } ], brief => [ { position => 2 } ] } ) );
        is( $result->{affected_rows}, 1, 'both relationships in one insert' );
        my $rows = $dbh->selectall_arrayref(q{SELECT s.position, s.note FROM ni_steps s
            JOIN ni_work_orders w ON w.id = s.work_order_id WHERE w.reference = 'WO-two-views' ORDER BY s.position});
        is_deeply( $rows, [ [ 1, 'full view' ], [ 2, undef ] ], 'each row stored' );
        my $before = _snapshot($dbh);
        my $error = _error( sub { $handler->write( $on, $insert->( { reference => 'WO-narrow',
            steps => [ { position => 1 } ], brief => [ { position => 2, note => 'x' } ] } ) ) } );
        is( $error && $error->details->{issue}, 'nested_child_field_not_writable',
            'the narrow relationship keeps its own field list' );
        $error = _error( sub { $handler->write( $on, $insert->( { reference => 'WO-narrow',
            steps => [ { position => 1 } ], brief => [ map { { position => $_ } } 1 .. 3 ] } ) ) } );
        is( $error && $error->details->{issue}, 'nested_items_above_maximum', 'and its own bounds' );
        is_deeply( _snapshot($dbh), $before, 'nothing written' );
    };

    # Scalar answers for keys that are not admitted relationships are the
    # same as for the domain without any relationship.
    _case "$kind: keys that are not admitted relationships answer exactly as before" => sub {
        my $plain_raw = dclone($raw);
        delete $plain_raw->{writes}{relationships};
        my $plain = Selecto::Engine->new( domain => Selecto::Domain->parse($plain_raw),
            adapter => $adapter, scope => { tenant => 'A' } );
        my $before = _snapshot($dbh);
        for my $values ( { priority => { nested => 1 } }, { priority => [ 1, 2 ] },
            { priority => [ { position => 1 } ] }, { nosuch => [ { position => 1 } ] },
            ( map { +{ $_ => [ { position => 1 } ] } } qw(shared closed noinsert frozen) ) )
        {
            my $label = join ',', keys %$values;
            my $now  = _error( sub { $handler->write( $engine, $insert->($values) ) } );
            my $then = _error( sub { $handler->write( $plain, $insert->($values) ) } );
            ok( $now && $then, "$label: refused" ) or next;
            is( $now->code, $then->code, "$label: same code" );
            is( $now->message, $then->message, "$label: same message" );
            is_deeply( $now->details, $then->details, "$label: same details" );
            is( Selecto::API::error_status( $now->code ), Selecto::API::error_status( $then->code ),
                "$label: same status" );
        }
        is_deeply( _snapshot($dbh), $before, 'nothing written' );
    };

    _case "$kind: constraint refusals name no table, constraint or hidden field" => sub {
        my $vault = sub {
            my (%column) = @_;
            return Selecto::Domain->parse( {
                schema_version => 1, domain_version => '1.0.0', name => 'Vault',
                source => _relation( 'ni_vault', id => 'integer',
                    label => $column{label} // 'string', memo => 'string',
                    serial => { type => 'string', internal => $T } ),
                schemas => {}, joins => {},
                writes => { operations => { insert => { enabled => $T } },
                    fields => { memo => { insertable => $T },
                        ( $column{label} ? () : ( label => { insertable => $T } ) ) } },
            } );
        };
        my $public = Selecto::Engine->new( domain => $vault->(), adapter => $adapter );
        my $hidden = Selecto::Engine->new( domain => $vault->( label => { type => 'string', internal => $T } ),
            adapter => $adapter );
        my $leak = qr/ni_vault|serial|_key\b|_check\b|_pkey|constraint failed|violates/i;
        my $check = sub {
            my ( $name, $error, $code, $details, $message ) = @_;
            is( $error && $error->code, $code, "$name: $code" ) or return;
            is_deeply( $error->details, $details, "$name: details" );
            is( $error->message, $message, "$name: message" );
            unlike( JSON::PP->new->canonical->encode( { m => $error->message, d => $error->details } ),
                $leak, "$name: no table, constraint or hidden name" );
        };
        $check->( 'a public NOT NULL field',
            _error( sub { $handler->write( $public, { operation => 'insert', assignments => { memo => 'm' } } ) } ),
            'database_not_null_violation', { constraint => 'not_null', field => 'label' },
            'Required field label was not provided.' );
        $check->( 'a hidden NOT NULL field',
            _error( sub { $handler->write( $hidden, { operation => 'insert', assignments => { memo => 'm' } } ) } ),
            'database_not_null_violation', { constraint => 'not_null' }, 'A required database field was not provided.' );
        ok( !_error( sub { $handler->write( $public,
            { operation => 'insert', assignments => { label => 'a' } } ) } ), 'a first row' );
        $check->( 'a hidden UNIQUE field',
            _error( sub { $handler->write( $public, { operation => 'insert', assignments => { label => 'b' } } ) } ),
            'database_unique_violation', { constraint => 'unique' }, 'A value conflicts with an existing record.' );
        $dbh->do('DELETE FROM ni_vault');

        # Columns the domain does not declare are never named (scalar).
        my $bare = Selecto::Engine->new( adapter => $adapter, domain => Selecto::Domain->parse( {
            schema_version => 1, domain_version => '1.0.0', name => 'Bare vault',
            source => _relation( 'ni_vault', id => 'integer', memo => 'string' ),
            schemas => {}, joins => {},
            writes => { operations => { insert => { enabled => $T } }, fields => { memo => { insertable => $T } } },
        } ) );
        $check->( 'an undeclared NOT NULL column (scalar)',
            _error( sub { $handler->write( $bare, { operation => 'insert', assignments => { memo => 'm' } } ) } ),
            'database_not_null_violation', { constraint => 'not_null' }, 'A required database field was not provided.' );
        my $labelled = Selecto::Engine->new( adapter => $adapter, domain => Selecto::Domain->parse( {
            schema_version => 1, domain_version => '1.0.0', name => 'Labelled vault',
            source => _relation( 'ni_vault', id => 'integer', label => 'string' ),
            schemas => {}, joins => {},
            writes => { operations => { insert => { enabled => $T } }, fields => { label => { insertable => $T } } },
        } ) );
        ok( !_error( sub { $handler->write( $labelled,
            { operation => 'insert', assignments => { label => 'a' } } ) } ), 'a first row' );
        $check->( 'an undeclared UNIQUE column (scalar)',
            _error( sub { $handler->write( $labelled, { operation => 'insert', assignments => { label => 'b' } } ) } ),
            'database_unique_violation', { constraint => 'unique' }, 'A value conflicts with an existing record.' );
        $dbh->do('DELETE FROM ni_vault');

        # Nested: a child column that is internal to the child domain, or
        # that the child domain does not declare, is never named, even when
        # the root domain does not know the name at all.
        my $slips = sub {
            my (%columns) = @_;
            my $variant = dclone($raw);
            $variant->{writes}{relationships}{slips} = { writable => $T, cardinality => 'many',
                ownership => 'owned', allowed_ops => ['insert'], child_key => 'work_order_id', max_items => 3,
                domain => {
                    schema_version => 1, domain_version => '1.0.0', name => 'Slips',
                    source => _relation( 'ni_slips', tenant_field => 'tenant_id', id => 'integer', tenant_id => 'string',
                        work_order_id => 'integer', position => 'integer', %columns ),
                    schemas => {}, joins => {},
                    writes => { operations => { insert => { enabled => $T } },
                        fields => { position => { insertable => $T },
                            map { ( $_ => { insertable => $T } ) } grep { !ref $columns{$_} } keys %columns },
                        scope => $SCOPE },
                } };
            return Selecto::Engine->new( domain => Selecto::Domain->parse($variant), adapter => $adapter,
                scope => { tenant => 'A' } );
        };
        my $before = _snapshot($dbh);
        my $nested = sub { $insert->( { reference => 'WO-slip', steps => [ { position => 1 } ], slips => $_[0] } ) };
        $check->( 'a child NOT NULL column internal to the child domain',
            _error( sub { $handler->write( $slips->( label => { type => 'string', internal => $T } ),
                $nested->( [ { position => 1 } ] ) ) } ),
            'database_not_null_violation', { constraint => 'not_null' }, 'A required database field was not provided.' );
        $check->( 'a child NOT NULL column the child domain does not declare',
            _error( sub { $handler->write( $slips->(), $nested->( [ { position => 1 } ] ) ) } ),
            'database_not_null_violation', { constraint => 'not_null' }, 'A required database field was not provided.' );
        $check->( 'a child UNIQUE column the child domain does not declare',
            _error( sub { $handler->write( $slips->( label => 'string' ),
                $nested->( [ { position => 1, label => 'a' }, { position => 2, label => 'b' } ] ) ) } ),
            'database_unique_violation', { constraint => 'unique' }, 'A value conflicts with an existing record.' );
        $check->( 'a public child NOT NULL column is named',
            _error( sub { $handler->write( $slips->( label => 'string' ),
                $nested->( [ { position => 1 } ] ) ) } ),
            'database_not_null_violation', { constraint => 'not_null', field => 'label' },
            'Required field label was not provided.' );
        is_deeply( _snapshot($dbh), $before, 'nothing written' );

        # Nested: the CHECK of the second child.
        my $error = _error( sub { $handler->write( $engine, $insert->( { reference => 'WO-leak',
            steps => [ { position => 1 }, { position => -1 } ] } ) ) } );
        is( $error && $error->code, 'database_check_violation', 'nested CHECK' );
        is_deeply( $error && $error->details, { constraint => 'check' }, 'nested CHECK: kind only' );
        unlike( JSON::PP->new->canonical->encode( { m => $error->message, d => $error->details } ),
            qr/ni_steps|position_check|constraint failed|violates/i, 'nested CHECK: no names' );
    };

    # The core's stored-rule storage check refuses a row whose field a rule
    # reads and that it cannot type (here utc_datetime); the refusal says
    # which relationship, row and public field it is about. Without the
    # rule the row is stored (t/lib/NestedLiftCases.pm).
    _case "$kind: a row the core cannot govern names its relationship, row and field" => sub {
        my $slips = sub {
            my (%label) = @_;
            my $variant = dclone($raw);
            $variant->{writes}{relationships}{slips} = { writable => $T, cardinality => 'many',
                ownership => 'owned', allowed_ops => ['insert'], child_key => 'work_order_id', max_items => 3,
                domain => {
                    schema_version => 1, domain_version => '1.0.0', name => 'Slips',
                    source => _relation( 'ni_slips', tenant_field => 'tenant_id', id => 'integer', tenant_id => 'string',
                        work_order_id => 'integer', position => 'integer', label => { %label } ),
                    schemas => {}, joins => {},
                    writes => { operations => { insert => { enabled => $T } },
                        fields => { position => { insertable => $T }, label => { insertable => $T } },
                        scope => $SCOPE },
                    rules => { schema => 'selecto.data_rules.v1', normalizers => {},
                        definitions => { present => { version => 1, test => { op => 'presence.required' } } },
                        bindings => { present => { subject => { scope => 'candidate', path => ['label'] },
                            rule => { id => 'present', version => 1 } } } },
                } };
            return Selecto::Engine->new( domain => Selecto::Domain->parse($variant), adapter => $adapter,
                scope => { tenant => 'A' } );
        };
        my $before = _snapshot($dbh);
        my $error = _error( sub { $handler->write( $slips->( type => 'utc_datetime' ),
            $insert->( { reference => 'WO-store', steps => [ { position => 1 } ],
                slips => [ { position => 1, label => '2026-12-08T00:00:00Z' } ] } ) ) } );
        is( $error && $error->code, 'required_data_rule_pending', "the core's code" );
        is_deeply( $error && $error->details,
            { issue => 'nested_rule_storage_unsupported', field => 'slips', index => 0, fields => ['label'] },
            'relationship, row and public field' );
        my %public = map { ( $_ => 1 ) } qw(issue field index fields);
        ok( $error && !grep( { !$public{$_} } keys %{ $error->details } ),
            'only keys the public error details keep' );
        is_deeply( _snapshot($dbh), $before, 'nothing written' );
    };

    # A scalar storage refusal names only public fields in its typed details,
    # which debug_sql publishes.
    _case "$kind: a scalar storage refusal names no hidden field, even with debug_sql" => sub {
        my $domain = Selecto::Domain->parse( {
            schema_version => 1, domain_version => '1.0.0', name => 'Stamped vault',
            domain_fingerprint => 'sha256:nested-insert-stamped-vault',
            source => _relation( 'ni_vault', id => 'integer', label => 'integer',
                memo => 'utc_datetime', serial => { type => 'utc_datetime', internal => $T } ),
            schemas => {}, joins => {},
            writes => { operations => { insert => { enabled => $T } },
                fields => { label => { insertable => $T, rules => [ { gt => 0 } ] }, memo => { insertable => $T } },
                host_bound_fields => { serial => { mode => 'created_at' } } },
        } );
        my $on   = Selecto::Engine->new( domain => $domain, adapter => $adapter );
        my $body = { operation => 'insert', assignments => { label => 3, memo => '2026-12-08T00:00:00Z' } };
        my $before = _snapshot($dbh);
        my $error = _error( sub { $handler->write( $on, $body ) } );
        is( $error && $error->code, 'required_data_rule_pending', 'refused by the storage check' );
        is_deeply( $error && $error->details->{rule_storage_fields}, ['memo'], 'only the public field is named' );
        my $debug = Selecto::API->new( domain => $domain, base_path => '/api', debug_sql => 1 );
        my $response = $debug->request( { method => 'POST', path => '/api/write', body => $body },
            { write => sub {
                my $data = eval { $handler->write( $on, $_[0] ) };
                return [ 'ok', $data ] unless $@;
                my $e = $@;
                return [ 'error', { code => $e->code, message => $e->message, details => $e->details } ];
            } } );
        unlike( $response->{body}, qr/serial/, 'debug_sql: the hidden host-bound field is not named' );
        like( $response->{body}, qr/"memo"/, 'debug_sql: the public field is' );
        is_deeply( _snapshot($dbh), $before, 'nothing written' );
    };

    _case "$kind: values that read like driver messages cannot choose the kind" => sub {
        my $before = _snapshot($dbh);
        for my $text ( 'NOT NULL constraint failed: ni_steps.secret',
            'null value in column "secret" of relation "ni_steps" violates not-null constraint',
            'FOREIGN KEY constraint failed', 'violates foreign key constraint "x"' )
        {
            my $error = _error( sub { $handler->write( $engine, $insert->( { reference => 'WO-steer',
                steps => [ { position => 1, note => $text }, { position => -1, note => "$text 2" } ] } ) ) } );
            is( $error && $error->code, 'database_check_violation', "a CHECK failure stays a CHECK: $text" );
            is_deeply( $error && $error->details, { constraint => 'check' }, 'with no field' );
        }
        my $error = _error( sub { $handler->write( $engine, $insert->( { reference => 'WO-steer',
            steps => [ { position => 1, note => 'CHECK constraint failed: x' },
                { position => 2, note => 'CHECK constraint failed: x' } ] } ) ) } );
        is( $error && $error->code, 'database_unique_violation', 'a UNIQUE failure stays UNIQUE' );

        # PostgreSQL quotes the value in a conversion error (SQLSTATE 22P02):
        # a state outside class 23 is never a constraint kind, scalar or
        # nested. (SQLite stores the text in an INTEGER column.)
        if ( $kind eq 'postgresql' ) {
            my $loose = Selecto::Engine->new( adapter => $adapter, domain => Selecto::Domain->parse( {
                schema_version => 1, domain_version => '1.0.0', name => 'Loose slips',
                source => _relation( 'ni_slips', id => 'integer', tenant_id => 'string',
                    work_order_id => 'integer', position => 'string', label => 'string' ),
                schemas => {}, joins => {},
                writes => { operations => { insert => { enabled => $T } },
                    fields => { map { ( $_ => { insertable => $T } ) } qw(tenant_id work_order_id position label) } },
            } ) );
            my ($order) = $dbh->selectrow_array('SELECT min(id) FROM ni_work_orders');
            for my $text ( 'x violates foreign key constraint "y"', 'x violates check constraint "c"',
                'duplicate key value violates unique constraint "k"' )
            {
                my $error = _error( sub { $handler->write( $loose, { operation => 'insert',
                    assignments => { tenant_id => 'A', work_order_id => $order, label => 'l', position => $text } } ) } );
                ok( $error && $error->code !~ /\Adatabase_/, "a conversion error stays ordinary: $text" )
                  or diag( $error && $error->code );
            }
            my $variant = dclone($raw);
            $variant->{writes}{relationships}{steps}{domain}{source}{columns}{position}{type} = 'string';
            my $on = Selecto::Engine->new( domain => Selecto::Domain->parse($variant), adapter => $adapter,
                scope => { tenant => 'A' } );
            my $nested = _error( sub { $handler->write( $on, $insert->( { reference => 'WO-steer',
                steps => [ { position => 'x violates check constraint "c"' } ] } ) ) } );
            ok( $nested && $nested->code !~ /\Adatabase_/, 'nested: a conversion error stays ordinary' )
              or diag( $nested && $nested->code );

            # The caller's text as the whole primary message: a CHECK calls a
            # function that raises the value (SQLSTATE P0001). Only the
            # SQLSTATE decides, so each constraint wording stays query_error.
            $dbh->do(q{CREATE FUNCTION pg_temp.ni_echo(t text) RETURNS boolean LANGUAGE plpgsql AS $f$
                BEGIN IF strpos(t, 'violates') > 0 THEN RAISE EXCEPTION '%', t; END IF; RETURN true; END $f$});
            $dbh->do('ALTER TABLE ni_slips ADD CONSTRAINT ni_slips_echo CHECK (pg_temp.ni_echo(label))');
            my $slips = dclone($raw);
            $slips->{writes}{relationships}{slips} = { writable => $T, cardinality => 'many',
                ownership => 'owned', allowed_ops => ['insert'], child_key => 'work_order_id', max_items => 3,
                domain => {
                    schema_version => 1, domain_version => '1.0.0', name => 'Echo slips',
                    source => _relation( 'ni_slips', tenant_field => 'tenant_id', id => 'integer', tenant_id => 'string',
                        work_order_id => 'integer', position => 'integer', label => 'string' ),
                    schemas => {}, joins => {},
                    writes => { operations => { insert => { enabled => $T } },
                        fields => { position => { insertable => $T }, label => { insertable => $T } },
                        scope => $SCOPE },
                } };
            my $echo = Selecto::Engine->new( domain => Selecto::Domain->parse($slips), adapter => $adapter,
                scope => { tenant => 'A' } );
            for my $text ( 'null value in column "label" of relation "ni_slips" violates not-null constraint',
                'duplicate key value violates unique constraint "ni_slips_code_key"',
                'insert or update on table "ni_slips" violates foreign key constraint "ni_slips_fk"',
                'new row for relation "ni_slips" violates check constraint "ni_slips_echo"' )
            {
                my $scalar = _error( sub { $handler->write( $loose, { operation => 'insert',
                    assignments => { tenant_id => 'A', work_order_id => $order, position => '1', label => $text } } ) } );
                is( $scalar && $scalar->code, 'query_error', "raised text, scalar: $text" );
                my $child = _error( sub { $handler->write( $echo, $insert->( { reference => 'WO-echo',
                    steps => [ { position => 1 } ], slips => [ { position => 1, label => $text } ] } ) ) } );
                is( $child && $child->code, 'query_error', "raised text, nested child: $text" );
            }
            $dbh->do('ALTER TABLE ni_slips DROP CONSTRAINT ni_slips_echo');
        }
        is_deeply( _snapshot($dbh), $before, 'nothing written' );
    };

    _case "$kind: OpenAPI publishes the admitted relationships only" => sub {
        $handler->describe_openapi($api);
        my $assignments = $api->openapi_document->{components}{schemas}{SelectoWrite}{properties}{assignments};
        is_deeply( [ sort keys %{ $assignments->{properties} } ], [qw(enabled readings steps)],
            'steps, readings and enabled; never shared, unbounded, single, frozen, closed, off or noinsert' );
        my $steps = $assignments->{properties}{steps};
        is( $steps->{type}, 'array', 'an array' );
        is( $steps->{minItems}, 1, 'minItems' );
        is( $steps->{maxItems}, 3, 'maxItems' );
        is( $assignments->{properties}{readings}{maxItems}, 100, 'the API ceiling caps maxItems' );
        is_deeply( [ sort keys %{ $steps->{items}{properties} } ], [qw(due_on note position tool_id)],
            'the child insertable public fields only' );
        is_deeply( $steps->{items}{required}, ['position'], 'required child fields' );
        is( $steps->{items}{maxProperties}, 20, 'the field ceiling' );
        ok( !$steps->{items}{additionalProperties}, 'no other properties' );
        is_deeply( $steps->{'x-selecto-operations'}, ['insert'], 'insert only' );
    };
}

1;
