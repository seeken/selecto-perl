use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Write::Context ();
use Selecto::Write::Operation ();

sub error_code {
    my ($work) = @_;
    return 'ok' if eval { $work->(); 1 };
    my $error = $@;
    return blessed($error) && ref($error) eq 'Selecto::Error' ? $error->code : "untyped: $error";
}

sub raw_domain {
    my ( $table, %options ) = @_;
    my $account_rows = exists $options{account_rows} ? $options{account_rows} : { tenant => 'tenant_id' };
    my $account_from_context = exists $options{context_fk} ? $options{context_fk} : 1;
    return {
        schema_version => 3,
        name           => 'Context_authority',
        label          => 'Context authority',
        source         => {
            source_table => $table,
            primary_key  => 'id',
            rows         => { tenant => 'tenant_id' },
            field_order  => [qw(id tenant_id account_id name)],
            columns      => {
                id        => { type => 'integer', write => ['insert'] },
                tenant_id => { type => 'string' },
                account_id => {
                    type      => 'integer',
                    refers_to => 'accounts',
                    ( $account_from_context
                        ? ( value_from => { context => 'account_id', on => ['insert'] }, required => JSON::PP::true )
                        : ( write => [qw(insert update)] ) ),
                },
                name => { type => 'string', write => [qw(insert update)] },
            },
            ( $options{associations} ? ( associations => $options{associations} ) : () ),
        },
        schemas => {
            accounts => {
                source_table => 'accounts',
                primary_key  => 'id',
                rows         => $account_rows,
                field_order  => [ ref($account_rows) eq 'HASH' ? qw(id tenant_id name) : qw(id name) ],
                columns      => {
                    id   => { type => 'integer' },
                    name => { type => 'string' },
                    ( ref($account_rows) eq 'HASH' ? ( tenant_id => { type => 'string' } ) : () ),
                },
            },
            %{ $options{schemas} // {} },
        },
        writes => {
            insert => {},
            update => { bulk => JSON::PP::true },
            delete => {},
            %{ $options{writes} // {} },
        },
    };
}

sub command {
    my ( $table, %assignments ) = @_;
    return Selecto::Write::Command->new( operation => 'insert', relation => $table, assignments => \%assignments );
}

my $C = 'Selecto::Write::Context';
is_deeply( $C->resolve( {}, { context => [ [ 'tenant_id', 'a' ], [ { '$atom' => 'tenant_id' }, 'a' ], [ 'account_id', 42 ] ] } ),
    { tenant_id => 'a', tenant_field => 'tenant_id', account_id => 42 }, 'ordered plain and portable atom keys agree without overwriting' );
is( error_code( sub { $C->resolve( {}, { context => [ [ 'tenant_id', 'a' ], [ { '$atom' => 'tenant_id' }, 'b' ] ] } ) } ),
    'tenant_mismatch', 'conflicting duplicate keys are refused' );
is( error_code( sub { $C->resolve( {}, { execution_scope => {}, context => { tenant => { tenant_id => 'a', tenant_field => 'account_id' }, tenant_field => 'tenant_id' } } ) } ),
    'tenant_mismatch', 'nested tenant field conflicts are refused' );
{
    my $contract = {
        source      => { source_table => 'items', primary_key => 'id', columns => { id => { type => 'integer' }, account_id => { type => 'integer' } } },
        constraints => { foreign_keys => { account_id => { required => JSON::PP::true, references => { relation => 'accounts', field => 'id' } } } },
    };
    is( $C->materialize( $contract, { account_id => 7 }, 'insert', {} )->{account_id}, 7, 'a foreign key without a source takes the value of the caller' );
    is( error_code( sub { $C->materialize( $contract, {}, 'insert', { account_id => 7 } ) } ), 'missing_foreign_key', 'and asks for it' );
}
my $calls = 0;
isnt( error_code( sub { $C->resolve( {}, { context => { account_id => sub { ++$calls } } } ) } ), 'ok', 'callbacks refuse before context extraction' );
is( $calls, 0, 'context callback did not run' );
is( error_code( sub { $C->applied_scope( [] ) } ), 'invalid_write_context', 'applied scope malformed snapshot has typed refusal' );
{
    package ContextClassZero;
    use overload '""' => sub { ++$calls; 'tenant_id' }, bool => sub { ++$calls; 0 }, fallback => 1;
}
my $class_zero = bless {}, 'ContextClassZero';
isnt( error_code( sub { $C->resolve( {}, { context => [ [ $class_zero, 'a' ] ] } ) } ), 'ok', 'false-valued object key refuses' );
is( $calls, 0, 'no overload hooks ran' );
my $deep = 1;
$deep = [$deep] for 1 .. 70;
isnt( error_code( sub { $C->resolve( {}, { context => { nested => $deep } } ) } ), 'ok', 'deep context refuses bounded admission' );

my $legacy = {
    domain  => { source => 'items', writes => { scope => { tenant => { required => JSON::PP::true, field => 'account_id', satisfied_by => ['trusted_context'] } } } },
    type    => 'insert',
    values  => { name => 'unchanged' },
    filters => [ [ 'status', 'open' ] ],
};
my $scoped = $C->apply_execution_scope( $legacy, { tenant_id => 'tenant-a' } );
is_deeply( $scoped->{values}, $legacy->{values}, 'execution scope leaves payload unchanged' );
is_deeply( $scoped->{filters}, [ [ 'status', 'open' ], [ 'account_id', 'tenant-a' ] ], 'canonical scope targets its actual field' );
is_deeply( $scoped->{applied_scope}{tenant}{sources}, [ { source => 'trusted_context', field => 'account_id', value => 'tenant-a', filter => [ 'account_id', 'tenant-a' ] } ],
    'actual applied scope is auditable' );
is( $C->validate_tenant_scope($scoped), 1, 'applied trusted scope validates' );
is_deeply( $C->applied_scope($scoped), $scoped->{applied_scope}, 'public applied scope returns actual admitted metadata' );
my $scope_copy = $C->applied_scope($scoped);
$scope_copy->{tenant}{field} = 'other';
is( $C->applied_scope($scoped)->{tenant}{field}, 'account_id', 'public applied scope copy cannot mutate the snapshot' );
is( error_code( sub { $C->validate_tenant_scope($legacy) } ), 'missing_tenant_scope', 'unrelated filter does not satisfy required tenant' );
my $atom_scope = { %$legacy, filters => [ [ { '$atom' => 'account_id' }, 'tenant-a' ] ] };
is_deeply( $C->apply_execution_scope( $atom_scope, { tenant_id => 'tenant-a' } )->{filters}, $atom_scope->{filters},
    'scope injection does not invent mixed representation ambiguity beside an authored atom equality' );
my $both_scope = { %$legacy, filters => [ [ { '$atom' => 'account_id' }, 'tenant-a' ], [ 'account_id', 'tenant-a' ] ] };
is_deeply( $C->apply_execution_scope( $both_scope, { tenant_id => 'tenant-a' } )->{filters}, $both_scope->{filters},
    'scope facade retains the actual authored ambiguity for compiler refusal' );

subtest 'native trusted authority and atomic references' => sub {
    eval { require DBI; require DBD::SQLite; 1 } or plan skip_all => 'DBD::SQLite is optional';
    my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
    $dbh->do('PRAGMA temp_store=MEMORY');
    $dbh->do('PRAGMA foreign_keys=OFF');
    is( $dbh->selectrow_array('PRAGMA temp_store'), 2, 'TEMP is memory' );
    is_deeply( [ map { $_->[2] } @{ $dbh->selectall_arrayref('PRAGMA database_list') } ], [''], 'main is memory' );
    $dbh->do('CREATE TABLE accounts(id INTEGER PRIMARY KEY,tenant_id TEXT,name TEXT)');
    $dbh->do("INSERT INTO accounts VALUES(42,'tenant-a','ours'),(43,'tenant-b','theirs')");
    for my $table (qw(items other_items)) {
        $dbh->do("CREATE TABLE $table(id INTEGER PRIMARY KEY,tenant_id TEXT NOT NULL,account_id INTEGER,name TEXT)");
    }
    my $adapter = Selecto->adapter( sqlite => dbh => $dbh );
    my $new_engine = sub {
        my ( $table, $context, %refs ) = @_;
        my $tenant = $context->{tenant_id};
        Selecto::Engine->new(
            domain        => Selecto::Domain->parse( raw_domain( $table, %refs ) ),
            adapter       => $adapter,
            write_context => $context,
            ( defined $tenant ? ( scope => { tenant => $tenant } ) : () ),
        );
    };
    my $engine = $new_engine->( 'items', { tenant_id => 'tenant-a', account_id => 42 } );
    my ( @sql, @auth, @updates );
    $dbh->sqlite_trace( sub { push @sql, $_[0] } );
    $dbh->sqlite_set_authorizer( sub { push @auth, [@_]; 0 } );
    $dbh->sqlite_update_hook( sub { push @updates, [@_] } );
    my $zero = sub {
        my ( $label, $expected, $work ) = @_;
        @sql = ();
        @auth = ();
        @updates = ();
        is( error_code($work), $expected, $label );
        is( scalar(@sql), 0, "$label: zero executed SQL" );
        is( scalar(@auth), 0, "$label: zero native prepare authority calls" );
        is( scalar(@updates), 0, "$label: zero update hooks" );
    };
    $zero->( 'caller mismatching context FK', 'foreign_key_source_mismatch', sub { $engine->execute_write( command( 'items', id => 1, name => 'bad', account_id => 43 ) ) } );
    $zero->( 'context-owned mutation expression', 'foreign_key_source_mismatch', sub { $engine->execute_write( command( 'items', id => 1, name => 'bad', account_id => Selecto::Write::Expression->field('id') ) ) } );
    my $missing = $new_engine->( 'items', { tenant_id => 'tenant-a' } );
    $zero->( 'missing required host context', 'missing_required_write_fields', sub { $missing->execute_write( command( 'items', id => 1, name => 'bad' ) ) } );
    my $spoof = command( 'items', id => 1, name => 'bad', account_id => 43 )->with_metadata( { context => { account_id => 43 } } );
    $zero->( 'command metadata cannot grant context', 'foreign_key_source_mismatch', sub { $engine->execute_write($spoof) } );
    my $getter = $engine->write_context;
    $getter->{account_id} = 43;
    is( $engine->write_context->{account_id}, 42, 'public context getter is independent' );
    @sql = ();
    @auth = ();
    @updates = ();
    is( error_code( sub { $engine->execute_write( command( 'items', id => 1, name => 'injected' ) ) } ), 'ok', 'host context materializes missing required FK' );
    is( scalar(@updates), 1, 'positive native write has one physical update hook' );
    ok( grep( /EXISTS.*accounts/s, @sql ), 'actual business SQL checks parent existence' );
    is_deeply( $dbh->selectall_arrayref('SELECT * FROM items'), [ [ 1, 'tenant-a', 42, 'injected' ] ], 'actual stored tenant and context FK' );
    is( error_code( sub { $engine->execute_write( command( 'items', id => 2, name => 'literal', account_id => Selecto::Write::Expression->literal(42) ) ) } ),
        'foreign_key_source_mismatch', 'the same value from the caller is refused too' );
    my $no_parent = $new_engine->( 'items', { tenant_id => 'tenant-a', account_id => 999 } );
    @updates = ();
    is( error_code( sub { $no_parent->execute_write( command( 'items', id => 3, name => 'missing' ) ) } ),
        'cardinality_mismatch', 'missing context parent refuses inside native SQL with SQLite FKs disabled' );
    is( scalar(@updates), 0, 'missing parent has no physical prefix' );
    my $cross_tenant = $new_engine->( 'items', { tenant_id => 'tenant-a', account_id => 43 } );
    @updates = ();
    is( error_code( sub { $cross_tenant->execute_write( command( 'items', id => 3, name => 'cross-tenant' ) ) } ),
        'cardinality_mismatch', 'authored referenced tenant metadata is enforced' );
    is( scalar(@updates), 0, 'cross-tenant parent has zero physical writes' );

    my $input_raw = raw_domain( 'items', account_rows => 'shared', context_fk => 0 );
    my $input_engine = Selecto::Engine->new(
        domain        => Selecto::Domain->parse($input_raw),
        adapter       => $adapter,
        scope         => { tenant => 'tenant-a' },
        write_context => { tenant_id => 'tenant-a' },
    );
    my $input_op = Selecto::Write::Operation->new($input_raw)->with_tenant( { tenant_id => 'tenant-a' } );
    my $compiled_missing = $input_op->insert( { id => 4, name => 'missing shared input', account_id => 999 } )->compile;
    @updates = ();
    is( error_code( sub { $input_engine->execute_write( $compiled_missing->{command} ) } ),
        'cardinality_mismatch', 'portable shared/input EXISTS survives native governance with database FKs disabled' );
    is( scalar(@updates), 0, 'portable shared/input parent refusal has no physical writes' );
    is( error_code( sub { $input_engine->execute_write( $input_op->insert( { id => 4, name => 'present shared input', account_id => 42 } )->compile->{command} ) } ),
        'ok', 'portable shared/input native guard admits actual parent' );

    my $tight = $engine->with_write_context( { required_filters => [ [ 'name', 'eq', 'allowed' ] ] } );
    @updates = ();
    is( error_code( sub { $tight->execute_write( command( 'items', id => 3, name => 'denied' ) ) } ), 'query_rule_violation', 'trusted required filter checks inserted candidate' );
    is( scalar(@updates), 0, 'required-filter refusal writes nothing' );
    is( error_code( sub { $tight->execute_write( command( 'items', id => 3, name => 'allowed' ) ) } ), 'ok', 'trusted required filter admits matching candidate' );
    $zero->( 'conflicting immutable context', 'tenant_mismatch', sub { $engine->with_write_context( { tenant_id => 'tenant-b' } ) } );

    my $other = $new_engine->( 'other_items', { tenant_id => 'tenant-a', account_id => 42 } );
    my $batch = Selecto::Write::Batch->new( command( 'items', id => 10, name => 'batch' ), command( 'other_items', id => 10, name => 'batch' ) );
    $zero->( 'default batch cannot retarget domain', 'write_relation_mismatch', sub { $engine->execute_batch($batch) } );
    $zero->( 'configured batch needs exact engine count', 'invalid_write', sub { $engine->execute_batch( $batch, engines => [$engine] ) } );
    my $different = $new_engine->( 'other_items', { tenant_id => 'tenant-b', account_id => 43 } );
    $zero->( 'configured batch contexts must agree', 'tenant_mismatch', sub { $engine->execute_batch( $batch, engines => [ $engine, $different ] ) } );
    my $adapter2 = Selecto->adapter( sqlite => dbh => $dbh );
    my $other_adapter = Selecto::Engine->new(
        domain        => Selecto::Domain->parse( raw_domain('other_items') ),
        adapter       => $adapter2,
        scope         => { tenant => 'tenant-a' },
        write_context => $engine->write_context,
    );
    $zero->( 'configured batch adapter identity must agree', 'invalid_write', sub { $engine->execute_batch( $batch, engines => [ $engine, $other_adapter ] ) } );
    my $forged = bless {%$other}, 'Selecto::Engine';
    $zero->( 'copied public engine state is not authority', 'invalid_write', sub { $engine->execute_batch( $batch, engines => [ $engine, $forged ] ) } );
    is( error_code( sub { $engine->execute_batch( $batch, engines => [ $engine, $other ] ) } ), 'ok', 'explicit configured domains dispatch one atomic native batch' );
    is_deeply( $dbh->selectall_arrayref('SELECT * FROM other_items'), [ [ 10, 'tenant-a', 42, 'batch' ] ], 'second configured domain stores real row' );
    my $atomic = Selecto::Write::Batch->new( command( 'items', id => 20, name => 'prefix' ), command( 'other_items', id => 10, name => 'duplicate' ) );
    isnt( error_code( sub { $engine->execute_batch( $atomic, engines => [ $engine, $other ] ) } ), 'ok', 'later native constraint failure is refused' );
    is( $dbh->selectrow_array('SELECT count(*) FROM items WHERE id=20'), 0, 'cross-domain later failure rolls back the first domain' );

    $dbh->do('CREATE TABLE children(id INTEGER PRIMARY KEY,tenant_id TEXT,account_id INTEGER,name TEXT,parent_id INTEGER)');
    my $child_schema = {
        source_table => 'children',
        primary_key  => 'id',
        rows         => { tenant => 'tenant_id' },
        field_order  => [qw(id tenant_id account_id name parent_id)],
        columns      => {
            id         => { type => 'integer', write => ['insert'] },
            tenant_id  => { type => 'string' },
            account_id => {
                type       => 'integer',
                refers_to  => 'accounts',
                value_from => { context => 'account_id', on => ['insert'] },
                required   => JSON::PP::true,
            },
            name      => { type => 'string', write => [qw(insert update)] },
            parent_id => { type => 'integer' },
        },
    };
    my $parent_raw = raw_domain(
        'items',
        schemas      => { children => $child_schema },
        associations => {
            children => {
                to          => 'children',
                on          => { id => 'parent_id' },
                join        => 'left',
                cardinality => 'many',
                owned       => JSON::PP::true,
                write       => ['insert'],
            },
        },
    );
    my $parent_engine = Selecto::Engine->new(
        domain        => Selecto::Domain->parse($parent_raw),
        adapter       => $adapter,
        scope         => { tenant => 'tenant-a' },
        write_context => $engine->write_context,
    );
    my $graph = sub {
        my ($account) = @_;
        Selecto::Write::Graph->new(
            nodes => [
                { id => 'root', command => command( 'items', id => 30, name => 'graph' ) },
                {
                    id       => 'child',
                    command  => command( 'children', id => 30, name => 'child', defined($account) ? ( account_id => $account ) : () ),
                    bindings => [ { field => 'parent_id', from => 'root', key => 'id' } ],
                },
            ],
            metadata => { label => 'context-native' },
        );
    };
    $zero->( 'nested context mismatch refuses before root prefix', 'foreign_key_source_mismatch', sub { $parent_engine->execute_graph( $graph->(43) ) } );
    is( error_code( sub { $parent_engine->execute_graph( $graph->() ) } ), 'ok', 'nested actual domain inherits independently trusted context' );
    is_deeply( $dbh->selectall_arrayref('SELECT * FROM children'), [ [ 30, 'tenant-a', 42, 'child', 30 ] ], 'native child receives exact context, tenant and actual parent binding' );

    {
        my $protected = raw_domain(
            'items',
            schemas      => { children => $child_schema },
            associations => {
                children => {
                    to          => 'children',
                    on          => { id => 'parent_id' },
                    join        => 'left',
                    cardinality => 'many',
                    owned       => JSON::PP::true,
                    write       => ['insert'],
                    min_items   => 1,
                    max_items   => 1,
                },
            },
            writes => {
                insert => { returning => ['name'] },
                update => { bulk => JSON::PP::true },
                delete => {},
            },
        );
        my $protected_engine = Selecto::Engine->new(
            domain        => Selecto::Domain->parse($protected),
            adapter       => $adapter,
            scope         => { tenant => 'tenant-a' },
            write_context => $engine->write_context,
        );
        my $protected_graph = Selecto::Write::Graph->new(
            nodes => [
                { id => 'root',  command => command( 'items', id => 32, name => 'protected' )->with_metadata( { returning => ['name'] } ) },
                { id => 'child', command => command( 'children', id => 32, name => 'protected child' )->with_metadata( { returning => [] } ),
                  bindings => [ { field => 'parent_id', from => 'root', key => 'id' } ] },
            ],
        );
        my $result;
        is( error_code( sub { $result = $protected_engine->execute_graph($protected_graph) } ), 'ok',
            'protected graph governs public returning before actual internal key materialization' );
        is_deeply( $result->root->values, { name => 'protected' }, 'protected public root result omits internal parent key' );
        is_deeply( $result->nodes->{child}->values, {}, 'protected public child empty returning stays empty' );
        is_deeply( $dbh->selectrow_arrayref( 'SELECT tenant_id,account_id,name,parent_id FROM children WHERE id=?', undef, 32 ),
            [ 'tenant-a', 42, 'protected child', 32 ], 'protected native child retains actual context FK and generated binding' );
        my $extra = Selecto::Write::Graph->new(
            nodes => [ { id => 'root', command => command( 'items', id => 132, name => 'protected' )->with_metadata( { returning => ['id'] } ) } ],
        );
        $zero->( 'public id returning cannot use the internal binding exception', 'returning_policy_violation', sub { $protected_engine->execute_graph($extra) } );
    }

    $dbh->sqlite_trace(undef);
    $dbh->sqlite_set_authorizer(undef);
    $dbh->sqlite_update_hook(undef);
    $dbh->disconnect;
};

done_testing;
