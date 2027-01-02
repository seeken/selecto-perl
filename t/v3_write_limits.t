use 5.034;
use strict;
use warnings;
use DBI;
use JSON::PP ();
use Test::More;
use Selecto::Action::Plan;
use Selecto::Domain;
use Selecto::Engine;
use Selecto::Expression;
use Selecto::RowRevision;
use Selecto::SQLite;
use Selecto::Write;

# What a write or an action may not pass over: the filters of the domain, the
# steps of a column, and each member of an action and of its request. Tenants 1
# and 2 both have orders of the shared product 7.

my $T = JSON::PP::true;
my $E = 'Selecto::Expression';
my $J = JSON::PP->new->canonical->allow_nonref->allow_blessed->convert_blessed;

sub database {
    my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
        { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
    $dbh->do($_)
      for (
        'CREATE TABLE products (id INTEGER PRIMARY KEY, name TEXT)',
        'CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, code TEXT,'
        . ' state TEXT, region TEXT, product_id INTEGER, note TEXT DEFAULT \'none\', UNIQUE (tenant_id, code))',
        'CREATE TABLE lines (id INTEGER PRIMARY KEY, tenant_id INTEGER, order_id INTEGER, sku TEXT, qty INTEGER DEFAULT 1)',
        'CREATE TABLE serials (id INTEGER PRIMARY KEY, tenant_id INTEGER, line_id INTEGER, code TEXT)',
        'CREATE TABLE shelves (id INTEGER PRIMARY KEY, tenant_id INTEGER, region TEXT, code TEXT)',
        q{INSERT INTO shelves VALUES (1, 1, 'north', 'ORD-1'), (2, 1, 'south', 'ORD-2'), (3, 2, 'north', 'ORD-3'), (4, 1, 'north', 'TMP-4')},
        q{INSERT INTO products VALUES (7, 'Brass tank'), (8, 'Valve')},
        q{INSERT INTO orders VALUES (1, 1, 'ORD-1', 'new', 'north', 7, NULL), (2, 1, 'ORD-2', 'sent', 'south', 7, 'two'),}
        . q{ (3, 2, 'ORD-1', 'new', 'north', 7, NULL), (4, 1, 'TMP-4', 'new', 'north', 7, NULL)},
        q{INSERT INTO lines VALUES (11, 1, 1, 'a', 1), (12, 1, 1, 'b', 2), (31, 2, 3, 'c', 3), (41, 1, 4, 'd', 4)},
        q{INSERT INTO serials VALUES (111, 1, 11, 's1'), (112, 1, 12, 's2'), (311, 2, 31, 's3')},
      );
    return $dbh;
}

sub rows {
    my ( $dbh, @tables ) = @_;
    @tables = qw(orders lines serials) unless @tables;
    return $J->encode( { map { $_ => $dbh->selectall_arrayref("SELECT * FROM $_ ORDER BY id") } @tables } );
}

# The domain of the orders; the parts of a test stand in %part.
sub document {
    my (%part) = @_;
    my $any = [qw(insert update)];
    my $doc = {
        schema_version   => 3,
        name             => 'orders',
        required_filters => $part{filters} // [ [ 'starts_with', 'code', 'ORD-' ] ],
        source           => {
            source_table => 'orders',
            primary_key  => 'id',
            rows         => { tenant => 'tenant_id', %{ $part{rows} // {} } },
            columns      => {
                id        => { type => 'integer', write => ['insert'] },
                tenant_id => { type => 'integer' },
                code      => { type => 'string', write => $any },
                state     => { type => 'string', write => $any,
                    transitions => { new => ['sent'], sent => ['done'], done => [] } },
                region     => { type => 'string', write => $any },
                product_id => { type => 'integer', write => $any },
                note       => { type => 'string', write => $any },
                %{ $part{columns} // {} },
            },
            associations => {
                product => { to => 'products', on => { product_id => 'id' }, cardinality => 'one', join => 'left' },
                lines => { to => 'lines', on => { id => 'order_id' }, cardinality => 'many', join => 'left',
                    owned => $T, write => [qw(insert update delete)], left_out => 'delete', %{ $part{lines} // {} } },
            },
        },
        schemas => {
            products => { source_table => 'products', primary_key => 'id', rows => 'shared',
                columns => { id => { type => 'integer' }, name => { type => 'string' } } },
            lines => {
                source_table => 'lines',
                primary_key  => 'id',
                rows         => { tenant => 'tenant_id' },
                columns      => {
                    id        => { type => 'integer', write => ['insert'] },
                    tenant_id => { type => 'integer' },
                    order_id  => { type => 'integer' },
                    sku       => { type => 'string',  write => $any, required => $T },
                    qty       => { type => 'integer', write => $any },
                },
                associations => {
                    serials => { to => 'serials', on => { id => 'line_id' }, cardinality => 'many', join => 'left',
                        owned => $T, write => [qw(insert update delete)], left_out => 'delete', %{ $part{serials} // {} } },
                },
            },
            serials => { source_table => 'serials', primary_key => 'id', rows => { tenant => 'tenant_id' },
                columns => { id => { type => 'integer', write => ['insert'] }, tenant_id => { type => 'integer' },
                    line_id => { type => 'integer' }, code => { type => 'string', write => $any } } },
        },
        writes => { insert => { returning => ['id'] }, update => { bulk => $T }, delete => { bulk => $T }, upsert => { conflict_targets => [ ['tenant_id', 'code'], ['id'] ] },
            %{ $part{writes} // {} } },
    };
    $doc->{actions} = $part{actions} if $part{actions};
    return $doc;
}

sub engine {
    my ( $dbh, $doc, %options ) = @_;
    return Selecto::Engine->new(
        domain  => Selecto::Domain->parse($doc),
        adapter => Selecto::SQLite->new( dbh => $dbh ),
        scope   => { tenant => 1 },
        %options,
    );
}

sub command {
    my ( $operation, $values, %more ) = @_;
    return Selecto::Write::Command->new(
        operation   => $operation,
        relation    => 'orders',
        assignments => $values,
        ( exists $more{predicate} ? ( predicate => delete $more{predicate} ) : () ),
        metadata => \%more,
    );
}

# The whole answer of a refusal, or the text OK.
sub answer {
    my ($run) = @_;
    return 'OK' if eval { $run->(); 1 };
    my $error = $@;
    return "untyped: $error" unless ref($error) && $error->can('code');
    return $J->encode( [ $error->code, $error->message, $error->details ] );
}

sub code {
    my $answer = answer(@_);
    return $answer =~ /\A\["([^"]+)"/ ? $1 : $answer;
}

# A refused write leaves every row as it was.
sub refused {
    my ( $dbh, $code, $run, $label ) = @_;
    my $before = rows($dbh);
    is( code($run), $code, $label );
    is( rows($dbh), $before, "$label: nothing is written" );
    return;
}

# One exact row that is not there.
my $NOT_THERE = '["cardinality_mismatch","write affected an unexpected number of rows",{"expected":["exactly",1]}]';

subtest 'a new row whose key the database gives meets the required filters' => sub {
    for my $filters ( [ [ 'starts_with', 'code', 'ORD-' ] ], [ [ 'between', 'code', 'ORD-', 'ORD-z' ] ],
        [ [ 'eq', 'product.name', 'Brass tank' ] ], [ [ 'or', [ [ 'eq', 'product_id', 7 ], [ 'starts_with', 'code', 'ORD-' ] ] ] ] )
    {
        my $name = $J->encode( $filters->[0] );
        my $dbh  = database();
        my $e    = engine( $dbh, document( filters => $filters ) );
        my $in   = { code => 'ORD-9', product_id => 7 };
        my $out  = { code => 'TMP-9', product_id => 8 };
        refused( $dbh, 'write_scope_violation', sub { $e->execute_write( command( insert => $out ) ) }, "insert, $name" );
        refused( $dbh, 'write_scope_violation',
            sub { $e->execute_write( command( upsert => $out, conflict_target => [ 'tenant_id', 'code' ], upsert_update_fields => ['product_id'] ) ) },
            "upsert, $name" );
        refused( $dbh, 'write_scope_violation',
            sub { $e->execute_batch( Selecto::Write::Batch->new( command( insert => $in ), command( insert => $out ) ) ) }, "batch, $name" );
        refused( $dbh, 'write_scope_violation',
            sub { $e->execute_graph( Selecto::Write::Graph->new( nodes => [ { id => 'root', command => command( insert => $out ) } ] ) ) },
            "graph, $name" );
        my $result = $e->execute_write( command( insert => $in ) );
        is_deeply( $result->values, {}, "insert, $name: the key that was looked at is not shown" );
        is( $dbh->selectrow_array(q{SELECT count(*) FROM orders WHERE code = 'ORD-9' AND tenant_id = 1}), 1, "insert, $name: stored" );
        my ($asked) = @{ $e->execute_batch( Selecto::Write::Batch->new( command( insert => { code => 'ORD-10', product_id => 7 }, returning => ['id'] ) ) ) };
        ok( $asked->values->{id}, "batch, $name: the key that was asked for is shown" );
    }
};

subtest 'an upsert does not change a row that a filter withholds' => sub {
    for my $filters ( [ [ 'eq', 'region', 'south' ] ], [ [ 'starts_with', 'region', 'sou' ] ] ) {
        my $dbh    = database();
        my $e      = engine( $dbh, document( filters => $filters ) );
        my $upsert = sub {
            my ($code) = @_;
            return command( upsert => { code => $code, region => 'south', note => 'changed' },
                conflict_target => [ 'tenant_id', 'code' ], upsert_update_fields => [ 'region', 'note' ] );
        };
        my $name = $J->encode( $filters->[0] );
        refused( $dbh, 'database_unique_violation', sub { $e->execute_write( $upsert->('ORD-1') ) }, "withheld, $name" );
        refused( $dbh, 'database_unique_violation', sub { $e->execute_batch( Selecto::Write::Batch->new( $upsert->('ORD-1') ) ) }, "withheld in a batch, $name" );
        is( code( sub { $e->execute_write( $upsert->('ORD-2') ) } ), 'OK', "a row that it shows is changed, $name" );
        is( code( sub { $e->execute_write( $upsert->('ORD-5') ) } ), 'OK', "a new row is stored, $name" );
        is( $dbh->selectrow_array(q{SELECT count(*) FROM orders WHERE note = 'changed'}), 2, "two rows are written, $name" );
    }
};

# Both tenants have an order 1 of the shared product 7, and the key has the tenant.
subtest 'a row with a key of two columns is looked at again by both' => sub {
    my $doc = {
        schema_version   => 3,
        name             => 'orders',
        required_filters => [ [ 'eq', 'region', 'north' ] ],
        source           => {
            source_table => 'orders',
            primary_key  => [ 'tenant_id', 'id' ],
            rows         => { tenant => 'tenant_id' },
            columns      => {
                tenant_id  => { type => 'integer' },
                id         => { type => 'integer', write => ['insert'] },
                product_id => { type => 'integer', write => ['insert'] },
                region     => { type => 'string', write => [qw(insert update)] },
                note       => { type => 'string', write => [qw(insert update)] },
            },
        },
        writes  => { insert => {}, update => {}, upsert => { conflict_targets => [ [ 'tenant_id', 'id' ] ] } },
        actions => {
            put => { inputs => { id => { required => $T }, region => {} }, conflict_target => ['id'],
                upsert => { id => [ 'input', 'id' ], region => [ 'input', 'region' ], note => 'put' } },
        },
    };
    my $fresh = sub {
        my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
        $dbh->do('CREATE TABLE orders (tenant_id INTEGER, id INTEGER, product_id INTEGER, region TEXT, note TEXT, PRIMARY KEY (tenant_id, id))');
        $dbh->do(q{INSERT INTO orders VALUES (1, 1, 7, 'north', 'ours'), (1, 2, 7, 'south', 'withheld'), (2, 1, 7, 'north', 'theirs'), (2, 3, 7, 'north', 'theirs')});
        return ( $dbh, engine( $dbh, $doc ) );
    };
    my $stored = sub { $J->encode( $_[0]->selectall_arrayref('SELECT * FROM orders ORDER BY tenant_id, id') ) };
    my $put    = sub {
        my ( $id, $region ) = @_;
        return command( upsert => { id => $id, region => $region, note => 'put' },
            conflict_target => [ 'tenant_id', 'id' ], upsert_update_fields => [ 'region', 'note' ] );
    };
    my $act   = sub { my ( $e, $id, $region ) = @_; $e->execute_action( $e->plan_action( { action => 'put', inputs => { id => $id, region => $region } } ) ) };
    my $batch = sub { $_[0]->execute_batch( Selecto::Write::Batch->new( $_[1] ) ) };
    my $move  = command( update => { region => 'south' }, predicate => $E->all( $E->eq( tenant_id => 1 ), $E->eq( id => 1 ) ),
        expected_cardinality => [ 'exactly', 1 ] );
    for (
        [ 'a new row outside',          'write_scope_violation',     $put->( 9, 'south' ), [ 9, 'south' ] ],
        [ 'our row leaves',             'write_scope_violation',     $put->( 1, 'south' ), [ 1, 'south' ] ],
        [ 'a row that is withheld',     'database_unique_violation', $put->( 2, 'north' ), [ 2, 'north' ] ],
        [ 'an update that takes it out', 'query_rule_violation',     $move ],
      )
    {
        my ( $name, $code, $command, $inputs ) = @$_;
        my ( $dbh, $e ) = $fresh->();
        my $before = $stored->($dbh);
        is( code( sub { $e->execute_write($command) } ), $code, $name );
        is( code( sub { $batch->( $e, $command ) } ), $code, "$name, in a batch" );
        is( code( sub { $act->( $e, @$inputs ) } ), $code, "$name, by an action" ) if $inputs;
        is( $stored->($dbh), $before, "$name: nothing is written" );
    }
    my ( $dbh, $e ) = $fresh->();
    my $result = $e->execute_write( $put->( 1, 'north' ) );
    is_deeply( $result->values, {}, 'the key that was looked at is not shown' );
    is( code( sub { $act->( $e, 3, 'north' ) } ), 'OK', 'an id that only the other tenant has is new here' );
    is( $stored->($dbh), '[[1,1,7,"north","put"],[1,2,7,"south","withheld"],[1,3,null,"north","put"],[2,1,7,"north","theirs"],[2,3,7,"north","theirs"]]',
        'our rows are written, and none of the other tenant' );
};

subtest 'an upsert takes the steps of a column' => sub {
    my $dbh    = database();
    my $e      = engine( $dbh, document() );
    my $upsert = sub {
        my ( $code, $state, @fields ) = @_;
        return command( upsert => { code => $code, state => $state }, conflict_target => [ 'tenant_id', 'code' ],
            upsert_update_fields => @fields ? \@fields : ['state'] );
    };
    refused( $dbh, 'invalid_action_transition', sub { $e->execute_write( $upsert->( 'ORD-1', 'done' ) ) }, 'new to done' );
    refused( $dbh, 'invalid_action_transition', sub { $e->execute_batch( Selecto::Write::Batch->new( $upsert->( 'ORD-1', 'done' ) ) ) }, 'new to done in a batch' );
    refused( $dbh, 'invalid_action_transition',
        sub { $e->execute_batch( Selecto::Write::Batch->new( command( update => { state => 'done' }, predicate => $E->eq( id => 1 ), expected_cardinality => [ 'exactly', 1 ] ) ) ) },
        'an update in a batch' );
    is( code( sub { $e->execute_write( $upsert->( 'ORD-1', 'sent' ) ) } ), 'OK', 'new to sent' );
    is( code( sub { $e->execute_write( $upsert->( 'ORD-7', 'done' ) ) } ), 'OK', 'a new row starts where it likes' );
};

subtest 'a row that is withheld, of another tenant or not there has one answer' => sub {
    for my $filters ( [ [ 'starts_with', 'code', 'ORD-' ] ], [ [ 'ne', 'code', 'TMP-4' ] ] ) {
        my $dbh = database();
        my $e   = engine( $dbh, document( filters => $filters ) );
        for my $id ( 4, 3, 99 ) {
            my %one = ( predicate => $E->eq( id => $id ), expected_cardinality => [ 'exactly', 1 ] );
            my %run = (
                update => sub { $e->execute_write( command( update => { note => 'x' }, %one ) ) },
                delete => sub { $e->execute_write( command( delete => {}, %one ) ) },
                batch  => sub { $e->execute_batch( Selecto::Write::Batch->new( command( update => { note => 'x' }, %one ) ) ) },
                graph  => sub { $e->execute_graph( Selecto::Write::Graph->new( nodes => [ { id => 'root', command => command( update => { note => 'x' }, %one ) } ] ) ) },
                anchor => sub { $e->execute_graph( Selecto::Write::Graph->new( nodes => [ { id => 'root', reference_only => 1, command => command( update => {}, %one ) } ] ) ) },
            );
            is( answer( $run{$_} ) =~ s/,"graph_node":"root"//r, $NOT_THERE, "$_ of row $id, " . $J->encode( $filters->[0] ) ) for sort keys %run;
        }
    }
};

subtest 'a list that the host gives' => sub {
    my $doc = document( filters => [ [ 'in', 'region', [ 'context', 'regions' ] ] ] );
    my $run = sub {
        my ( $dbh, $regions, $id ) = @_;
        my $e = engine( $dbh, $doc, context => { regions => $regions } );
        return sub {
            $e->write->update->assignments( note => 'x' )->filter( $E->eq( id => $id ) )->expected_cardinality( [ 'exactly', 1 ] )->execute;
        };
    };
    my $dbh = database();
    refused( $dbh, 'cardinality_mismatch', $run->( $dbh, ['south'], 1 ), 'a region that is not in the list' );
    refused( $dbh, 'cardinality_mismatch', $run->( $dbh, [], 2 ), 'the empty list' );
    is( code( $run->( $dbh, ['south'], 2 ) ), 'OK', 'a region of the list' );
    my $none = engine( $dbh, $doc );
    isnt( code( sub { $none->write->update->assignments( note => 'y' )->filter( $E->eq( id => 2 ) )->expected_cardinality( [ 'exactly', 1 ] )->execute } ),
        'OK', 'no list is refused' );
    is( $dbh->selectrow_array('SELECT note FROM orders WHERE id = 2'), 'x', 'and nothing is written' );
};

# One action on a fresh database: $part is the action, %more the rest of the
# document under `doc`, the request, and what the engine gets.
sub act {
    my ( $action, %more ) = @_;
    my $dbh = $more{dbh} // database();
    my %doc = %{ delete $more{doc} // {} };
    my %on  = %{ delete $more{engine} // {} };
    my $e   = engine( $dbh, document( filters => [], %doc, actions => { act => $action } ), %on );
    my %request = ( action => 'act', map { exists $more{$_} ? ( $_ => $more{$_} ) : () } qw(target inputs row_revision retry_key other) );
    return (
        $dbh,
        sub { $e->execute_action( $e->plan_action( \%request ) ) },
        sub { $e->preview_action( $e->plan_action( \%request ) ) },
        $e, \%request
    );
}

my $LINES = { collection_patches => { lines => { target => 'lines', from_input => 'lines' } },
    inputs => { lines => { type => 'collection' } } };
my $KEEP = { lines => { left_out => 'keep' } };

subtest 'an action with a list keeps its if, and a plan that is built again too' => sub {
    for my $if ( [ 'ne', 'region', 'north' ], [ 'in', 'region', [ 'south', 'west' ] ], [ 'not_null', 'note' ],
        [ 'or', [ [ 'eq', 'region', 'south' ], [ 'eq', 'note', 'two' ] ] ] )
    {
        my $name = $J->encode($if);
        my %list = ( target => 1, doc => $KEEP, inputs => { lines => [ { op => 'update', id => 11, qty => 9 } ] } );
        my ( $dbh, $run ) = act( { update => {}, if => [$if], %$LINES }, %list );
        refused( $dbh, 'cardinality_mismatch', $run, "list, $name" );
        ( $dbh, undef, undef, my $e, my $request ) = act( { update => { region => 'east' }, if => [$if] }, target => 1 );
        my $again = Selecto::Action::Plan->new( $e->plan_action($request)->to_hash );
        refused( $dbh, 'cardinality_mismatch', sub { $e->execute_action($again) }, "a plan from to_hash, $name" );
    }
    my ( $dbh, $run ) = act( { update => {}, if => [ [ 'eq', 'region', 'north' ] ], %$LINES },
        target => 1, doc => $KEEP, inputs => { lines => [ { op => 'update', id => 11, qty => 9 } ] } );
    is( code($run), 'OK', 'the row that meets the if' );
    is( $dbh->selectrow_array('SELECT qty FROM lines WHERE id = 11'), 9, 'its line is changed' );
};

subtest 'an action of a host or with events needs code that does it' => sub {
    for my $action ( { host => { command => 'ship', counts_as => 'update' }, targets => { max => 1 } },
        { events => { aggregate => 'order', stream_id => 'all', consistency => 'expected_version', possible_events => ['shipped'] } } )
    {
        my $doc = document( filters => [], actions => { act => $action } );
        $doc->{events} = { shipped => { schema_version => 1, data => {} } } if $action->{events};
        my $e    = engine( database(), $doc );
        my $plan = $e->plan_action( { action => 'act', $action->{host} ? ( target => 1 ) : ( expected_version => 0 ) } );
        is( code( sub { $e->$_($plan) } ), 'unsupported_feature', $_ ) for qw(preview_action execute_action);
    }
};

subtest 'an input that was not sent leaves its column alone' => sub {
    my $both = { note => [ 'input', 'note' ], region => [ 'input', 'region' ] };
    my $inputs = { note => {}, region => {} };
    my ( $dbh, $run ) = act( { update => $both, inputs => $inputs }, target => 2, inputs => { region => 'east' } );
    is( code($run), 'OK', 'one of two inputs' );
    is_deeply( $dbh->selectrow_arrayref('SELECT note, region FROM orders WHERE id = 2'), [ 'two', 'east' ], 'the other column keeps its value' );
    ( $dbh, $run ) = act( { update => $both, inputs => $inputs }, target => 2, inputs => { note => undef } );
    is( code($run), 'OK', 'null that is sent' );
    is( $dbh->selectrow_array('SELECT note FROM orders WHERE id = 2'), undef, 'empties the column' );
    ( $dbh, $run ) = act( { update => $both, inputs => $inputs }, target => 2 );
    refused( $dbh, 'invalid_action_changes', $run, 'nothing is sent' );
    ( $dbh, $run ) = act( { insert => { code => 'ORD-8', %$both }, inputs => $inputs } );
    is( code($run), 'OK', 'an insert' );
    is( $dbh->selectrow_array(q{SELECT note FROM orders WHERE code = 'ORD-8'}), 'none', 'gives the default of the column' );
    for my $inputs ( {}, { note => undef } ) {
        ( $dbh, $run ) = act( { update => { note => [ 'input', 'note' ] }, inputs => { note => { required => $T } } }, target => 2, inputs => $inputs );
        refused( $dbh, 'missing_action_input', $run, 'a required input: ' . $J->encode($inputs) );
    }
};

subtest 'the default of a column is stored in a new row, and nowhere else' => sub {
    my %part = (
        filters => [ [ 'eq', 'region', 'north' ] ],
        columns => {
            region => { type => 'string', hidden => $T, default => 'north' },
            note   => { type => 'string', write => [qw(insert update)], default => 'fresh' },
        },
    );
    my $dbh = database();
    my $e   = engine( $dbh, document(%part) );
    my $row = sub { $dbh->selectrow_arrayref( 'SELECT region, note FROM orders WHERE tenant_id = 1 AND code = ?', {}, $_[0] ) };
    is( code( sub { $e->execute_write( command( insert => { code => 'ORD-8' } ) ) } ), 'OK', 'an insert' );
    is_deeply( $row->('ORD-8'), [ 'north', 'fresh' ], 'also in a column that nobody may write' );
    is( code( sub { $e->execute_write( command( insert => { code => 'ORD-9', note => undef } ) ) } ), 'OK', 'null that is given' );
    is_deeply( $row->('ORD-9'), [ 'north', undef ], 'stays null' );
    my $upsert = sub {
        $e->execute_write( command( upsert => { code => $_[0], state => 'new' },
            conflict_target => [ 'tenant_id', 'code' ], upsert_update_fields => ['state'] ) );
    };
    $dbh->do(q{UPDATE orders SET note = 'kept' WHERE id = 1});
    is( code( sub { $upsert->('ORD-1') } ), 'OK', 'an upsert that finds its row' );
    is_deeply( $row->('ORD-1'), [ 'north', 'kept' ], 'changes only what it says' );
    is( code( sub { $upsert->('ORD-11') } ), 'OK', 'an upsert of a new row' );
    is_deeply( $row->('ORD-11'), [ 'north', 'fresh' ], 'gives the defaults' );
};

subtest 'an action leaves the domain only by its own may_leave' => sub {
    my %part = ( filters => [ [ 'ne', 'region', 'south' ] ], writes => { update => { may_leave => ['region'], bulk => $T } } );
    for my $mine ( 0, 1 ) {
        my $dbh = database();
        my $e   = engine( $dbh, document( %part,
            actions => { act => { update => { region => [ 'input', 'region' ] }, inputs => { region => {} }, ( $mine ? ( may_leave => ['region'] ) : () ) } } ) );
        my $run = sub { $e->execute_action( $e->plan_action( { action => 'act', target => 1, inputs => { region => 'south' } } ) ) };
        $mine ? is( code($run), 'OK', 'its own' ) : refused( $dbh, 'query_rule_violation', $run, 'that of an update' );
    }
};

subtest 'nothing in the request of an action is passed over' => sub {
    my $action = { update => { note => 'x' } };
    my ( $dbh, $run ) = act( $action, target => 1, retry_key => '5f0c9b1e-6a53-4a0e-9d0f-2f6b7d1c8a44' );
    refused( $dbh, 'unsupported_feature', $run, 'retry_key' );
    ( $dbh, $run ) = act( $action, target => 1, other => 1 );
    refused( $dbh, 'invalid_action_intent', $run, 'an unknown member' );
    ( $dbh, $run ) = act( $action, target => 1, inputs => { other => 1 } );
    refused( $dbh, 'unknown_action_input', $run, 'an unknown input' );
    ( $dbh, $run ) = act( $action, target => 1, row_revision => 'sha256:' . '0' x 64 );
    refused( $dbh, 'invalid_row_revision', $run, 'a revision of a table without one' );
    my $e = engine( database(), document( filters => [], actions => { act => $action } ) );
    my $plan = $e->plan_action( { action => 'act', target => 1 } );
    is( code( sub { $e->execute_action( $plan, retry_key => 'x' ) } ), 'unsupported_feature', 'retry_key as an option' );
    is( code( sub { $e->execute_action( $plan, row_revision => 'x' ) } ), 'invalid_action_intent', 'row_revision as an option' );
};

subtest 'an action compares the revision that the caller has seen' => sub {
    for my $required ( 0, 1 ) {
        my $action = { update => { note => 'x' } };
        my $dbh    = database();
        my $doc    = document( filters => [], actions => { act => $action, go => { delete => $T } } );
        $doc->{source}{row_revision} = { columns => ['region'], ( $required ? ( required => $T ) : () ) };
        my $e   = engine( $dbh, $doc );
        my $now = Selecto::RowRevision->token( { columns => ['region'] }, ['north'], ['string'] );
        my $old = Selecto::RowRevision->token( { columns => ['region'] }, ['west'],  ['string'] );
        my $run = sub {
            my %request = @_;
            return sub { $e->execute_action( $e->plan_action( { action => 'act', target => 1, %request } ) ) };
        };
        refused( $dbh, 'stale_revision', $run->( row_revision => $old ), "stale, required $required" );
        refused( $dbh, 'stale_revision', $run->( row_revision => $old, action => 'go' ), "stale delete, required $required" );
        my ( $withheld, $absent ) = map { answer( $run->( row_revision => $old, target => $_ ) ) } 3, 99;
        is( $withheld, $absent, 'the row of another tenant and none' );
        is( code( $run->( row_revision => $now ) ), 'OK', "current, required $required" );
        is( code( $run->() ), $required ? 'row_revision_required' : 'OK', "without one, required $required" );
    }
};

subtest 'an action has one answer for a row that is not there' => sub {
    for my $action ( { update => { note => 'x' } }, { delete => $T }, { update => { note => 'x' }, if => [ [ 'ne', 'region', [ 'context', 'region' ] ] ] },
        { update => { note => 'x' }, if => [ [ 'exists', 'lines' ] ] }, { update => {}, %$LINES } )
    {
        for my $filters ( [ [ 'starts_with', 'code', 'ORD-' ] ], [ [ 'ne', 'code', 'TMP-4' ] ] ) {
            my @answers = map {
                my ( $dbh, $run ) = act( $action, target => $_, doc => { %$KEEP, filters => $filters }, engine => { context => { region => 'east' } },
                    ( $action->{inputs} ? ( inputs => { lines => [ { op => 'add', sku => 'n' } ] } ) : () ) );
                answer($run)
            } 4, 3, 99;
            is( $answers[0], $NOT_THERE, 'withheld' );
            is( $answers[1], $NOT_THERE, 'of another tenant' );
            is( $answers[2], $NOT_THERE, 'missing' );
        }
    }
    my ( $dbh, $run ) = act( { update => { note => 'x' }, if => [ [ 'ne', 'region', [ 'context', 'region' ] ] ] },
        target => 1, engine => { context => { region => 'north' } } );
    is( answer($run), $NOT_THERE, 'an if that does not hold has it too' );
};

subtest 'an action takes the steps of a column' => sub {
    my $to = sub { { update => { state => $_[0] }, $_[1] ? ( if => $_[1] ) : () } };
    my ( $dbh, $run ) = act( $to->('done'), target => 1 );
    refused( $dbh, 'cardinality_mismatch', $run, 'new to done' );
    ( $dbh, $run ) = act( $to->('new'), target => 2 );
    refused( $dbh, 'invalid_action_transition', $run, 'sent to new' );
    ( $dbh, $run ) = act( $to->('sent'), target => 1 );
    is( code($run), 'OK', 'new to sent' );
    for my $first (qw(new sent)) {
        $dbh = database();
        $dbh->do('UPDATE orders SET state = NULL WHERE id = 1');
        ( undef, $run ) = act( $to->( $first, [ [ 'is_null', 'state' ] ] ), target => 1, dbh => $dbh );
        is( code($run), 'OK', "the first value, $first" );
    }
    my $upsert = { upsert => { code => [ 'input', 'code' ], state => 'sent' }, conflict_target => [ 'tenant_id', 'code' ], inputs => { code => {} } };
    my %doc = ( doc => { writes => { upsert => { conflict_targets => [ [ 'tenant_id', 'code' ] ] } } } );
    ( $dbh, $run ) = act( { %$upsert, upsert => { code => [ 'input', 'code' ], state => 'done' } }, %doc, inputs => { code => 'ORD-1' } );
    refused( $dbh, 'invalid_action_transition', $run, 'an upsert from new to done' );
    ( $dbh, $run ) = act( $upsert, %doc, inputs => { code => 'ORD-1' } );
    is( code($run), 'OK', 'an upsert from new to sent' );
    ( $dbh, $run ) = act( $upsert, %doc, inputs => { code => 'ORD-6' } );
    is( code($run), 'OK', 'an upsert of a new row' );
    ( $dbh, $run ) = act( $upsert, doc => { %{ $doc{doc} }, filters => [ [ 'starts_with', 'region', 'sou' ] ] }, inputs => { code => 'ORD-1' } );
    refused( $dbh, 'database_unique_violation', $run, 'an upsert of a row that a filter withholds' );
};

subtest 'an action hands on the list of all rows below' => sub {
    my $ids = sub { join ',', @{ $_[0]->selectcol_arrayref('SELECT id FROM lines WHERE order_id = 1 ORDER BY id') } };
    my $run = sub {
        my ( $list, %part ) = @_;
        my $action = { update => {}, %$LINES, %{ delete $part{action} // {} } };
        return act( $action, target => 1, doc => \%part, ( defined $list ? ( inputs => { lines => $list eq 'null' ? undef : $list } ) : () ) );
    };
    my $one = [ { id => 11, qty => 9 } ];
    my ( $dbh, $do, $preview ) = $run->($one);
    is( code($preview), 'OK', 'a preview' );
    is( $ids->($dbh), '11,12', 'changes nothing' );
    is( code($do), 'OK', 'left_out delete' );
    is( $ids->($dbh), '11', 'deletes the line that is left out' );
    is( $dbh->selectrow_array('SELECT qty FROM lines WHERE id = 11'), 9, 'and changes the other' );
    is( $dbh->selectrow_array('SELECT count(*) FROM lines WHERE order_id <> 1'), 2, 'and no line of another order' );
    is( $dbh->selectrow_array('SELECT count(*) FROM serials WHERE line_id = 12'), 0, 'what is below it goes too' );
    ( $dbh, $do ) = $run->( $one, lines => { left_out => 'keep' } );
    is( code($do), 'OK', 'left_out keep' );
    is( $ids->($dbh), '11,12', 'keeps it' );
    ( $dbh, $do ) = $run->( $one, lines => { left_out => 'refuse' } );
    refused( $dbh, 'cardinality_mismatch', $do, 'left_out refuse' );
    ( $dbh, $do ) = $run->( [ { id => 11 }, { id => 12 }, { sku => 'n' } ], lines => { left_out => 'refuse' } );
    is( code($do), 'OK', 'left_out refuse, all lines and a new one' );
    is( $ids->($dbh), '11,12,42', 'nothing is left out' );
    ( $dbh, $do ) = $run->( [] );
    is( code($do), 'OK', 'the empty list' );
    is( $ids->($dbh), '', 'deletes all' );
    ( $dbh, $do ) = $run->( [ { id => 77, sku => 'n' } ] );
    is( code($do), 'OK', 'a key that no line has' );
    is( $ids->($dbh), '77', 'is a new line' );
    ( $dbh, $do ) = $run->( [ { id => 31, sku => 'n' } ] );
    isnt( code($do), 'OK', 'the line of another tenant is not taken' );
    is( $dbh->selectrow_array('SELECT tenant_id || order_id || sku FROM lines WHERE id = 31'), '23c', 'and stays as it is' );
    ( $dbh, $do ) = $run->('null');
    refused( $dbh, 'invalid_action_collection_patch', $do, 'null' );
    ( $dbh, $do ) = $run->(undef);
    refused( $dbh, 'invalid_action_changes', $do, 'an action without its list changes nothing' );
    ( $dbh, $do ) = $run->( undef, action => { update => { note => 'x' } } );
    is( code($do), 'OK', 'a list that is not sent' );
    is( $ids->($dbh), '11,12', 'leaves the lines alone' );
    ( $dbh, $do ) = $run->( [ { op => 'update', id => 11, qty => 9 } ] );
    refused( $dbh, 'invalid_action_collection_patch', $do, 'explicit changes do not get past left_out' );
    ( $dbh, $do ) = $run->( [ { op => 'update', id => 11, qty => 9 }, { id => 12 } ] );
    refused( $dbh, 'invalid_action_collection_patch', $do, 'explicit changes and a list' );
    ( $dbh, $do ) = $run->( [ { id => 11, serials => [ { id => 111, code => 'z' }, { code => 'new' } ] } ], lines => { left_out => 'keep' } );
    is( code($do), 'OK', 'serials below a line' );
    is( $dbh->selectrow_array('SELECT group_concat(code) FROM serials WHERE line_id = 11'), 'z,new', 'are written' );
};

subtest 'an insert with a list' => sub {
    my $action = { insert => { code => 'ORD-9' }, %$LINES };
    my ( $dbh, $do ) = act( $action, inputs => { lines => [ { sku => 'x' }, { sku => 'y', qty => 3 } ] } );
    is( code($do), 'OK', 'an order with two lines' );
    is( $dbh->selectrow_array(q{SELECT count(*) FROM lines JOIN orders ON orders.id = order_id WHERE code = 'ORD-9' AND lines.tenant_id = 1}), 2, 'both are stored' );
    ( $dbh, $do ) = act( $action, inputs => { lines => [] }, doc => { lines => { min_items => 1 } } );
    refused( $dbh, 'invalid_graph', $do, 'min_items' );
    ( $dbh, $do ) = act( $action, doc => { lines => { min_items => 1 } } );
    isnt( code($do), 'OK', 'min_items, and no list' );
    is( $dbh->selectrow_array('SELECT count(*) FROM orders'), 4, 'no order is stored' );
    ( $dbh, $do ) = act( $action, inputs => { lines => [ { sku => 'x' }, { sku => 'y' } ] }, doc => { lines => { max_items => 1 } } );
    refused( $dbh, 'invalid_graph', $do, 'max_items' );
    ( $dbh, $do ) = act( $action, inputs => { lines => [ { sku => 'x' } ] }, doc => { filters => [ [ 'exists', 'lines' ] ] } );
    is( code($do), 'OK', 'a filter that asks for a line' );
    ( $dbh, $do ) = act( $action, inputs => { lines => [] }, doc => { filters => [ [ 'exists', 'lines' ] ] } );
    refused( $dbh, 'write_scope_violation', $do, 'and no line' );
};

subtest 'the association and the input limit a list' => sub {
    my $case = sub {
        my ( $code, $label, $list, %more ) = @_;
        my $spec = { type => 'collection', %{ $more{input} // {} } };
        my ( $dbh, $do ) = act( { update => {}, %$LINES, inputs => { lines => $spec } }, target => 1,
            inputs => { lines => $list }, doc => { lines => { left_out => 'keep', %{ $more{lines} // {} } } } );
        return refused( $dbh, $code, $do, $label ) unless $code eq 'OK';
        is( code($do), $code, $label );
    };
    my @new = ( { sku => 'x' }, { sku => 'y' } );
    $case->( invalid_graph => 'max_items',   \@new, lines => { max_items   => 3 } );
    $case->( invalid_graph => 'min_items',   [], lines => { min_items => 1, left_out => 'delete' } );
    $case->( invalid_graph => 'max_changes', \@new, lines => { max_changes => 1 } );
    $case->( invalid_graph => 'unique_by', [ { sku => 'a' } ], lines => { unique_by => [ ['sku'] ] } );
    $case->( write_operation_not_enabled => 'write', \@new, lines => { write => ['update'] } );
    $case->( cardinality_mismatch => 'where', [ { sku => 'x', qty => 5 } ], lines => { where => [ [ 'lt', 'qty', 3 ] ] } );
    $case->( invalid_action_input => 'min_items of the input', \@new, input => { min_items => 3 } );
    $case->( invalid_action_input => 'max_items of the input', \@new, input => { max_items => 1 } );
    my %item = ( input => { item => { id => {}, sku => { required => $T, normalize => ['trim'] }, qty => { type => 'integer', default => 4 } } } );
    $case->( unknown_action_input => 'a field that item does not name', [ { sku => 'x', order_id => 3 } ], %item );
    $case->( missing_action_input => 'a required field', [ { qty => 1 } ], %item );
    $case->( missing_action_input => 'a required field that is null', [ { sku => undef } ], %item );
    $case->( data_rule_failed     => 'a rule of a field', [ { sku => 'z' } ], input => { item => { sku => { rules => [ { one_of => ['x'] } ] } } } );
    $case->( invalid_action_input => 'an entry that is no object', ['x'], %item );
    $case->( OK                   => 'what item names', [ { sku => ' x ' } ], %item );
};

subtest 'the row that an input names is checked as that of a column' => sub {
    my @way = (
        [ 'an input without a column', { update => { note => 'x' }, inputs => { ref => { type => 'integer', refers_to => 'shelves' } } }, sub { { ref => $_[0] } } ],
        [ 'a field of a list', { update => {}, %$LINES, inputs => { lines => { type => 'collection', item => { sku => {}, qty => { refers_to => 'shelves' } } } } },
            sub { { lines => [ { sku => 'x', qty => $_[0] } ] } } ],
    );
    for my $way (@way) {
        my ( $name, $action, $inputs ) = @$way;
        for my $limit ( 0, 1 ) {
            my $doc = document( %$KEEP, filters => [], actions => { act => $action } );
            $doc->{schemas}{shelves} = { source_table => 'shelves', primary_key => 'id', rows => { tenant => 'tenant_id', $limit ? ( region => 'region' ) : () },
                columns => { id => { type => 'integer' }, tenant_id => { type => 'integer' }, region => { type => 'string' }, code => { type => 'string' } } };
            my $field = $action->{inputs}{ref} // $action->{inputs}{lines}{item}{qty};
            local $field->{refers_to} = { schema => 'shelves', where => [ [ 'starts_with', 'code', 'ORD-' ] ] };
            $doc->{actions}{act} = $action;
            my $dbh = database();
            my $e   = engine( $dbh, $doc, scope => { tenant => 1, $limit ? ( region => 'north' ) : () } );
            my $run = sub { my $value = shift; return sub { $e->execute_action( $e->plan_action( { action => 'act', target => 1, inputs => $inputs->($value) } ) ) } };
            my $at = $action->{inputs}{ref} ? 'ref' : 'lines.0.qty';
            my $no = $J->encode( [ 'database_foreign_key_violation', "action input $at names a row that is not there", { constraint => 'foreign_key', input => $at } ] );
            is( answer( $run->($_) ), $no, "$name: row $_, further scope $limit" ) for 99, 3, 4, $limit ? 2 : ();
            is( code( $run->(1) ), 'OK', "$name: a row of the caller, further scope $limit" );
            next unless $limit;
            my $less = engine( $dbh, $doc );
            is( code( sub { $less->execute_action( $less->plan_action( { action => 'act', target => 1, inputs => $inputs->(1) } ) ) } ),
                'missing_tenant_scope', "$name: a scope that the host has not given" );
        }
    }
    my ( $dbh, $run ) = act( { update => { note => [ 'input', 'carrier' ] }, inputs => { carrier => { lookup_source => 'carriers' } } }, target => 1, inputs => { carrier => 'ups' } );
    refused( $dbh, 'unsupported_feature', $run, 'a row that only the host knows' );
};

subtest 'what stands below a deleted row goes with it on every level, or nothing goes' => sub {
    my $id  = sub { Selecto::Expression->eq( 'id', $_[0] ) };
    my %way = (
        write  => [ {}, sub { $_[0]->execute_write( command( 'delete', {}, predicate => $id->(1) ) ) } ],
        batch  => [ {}, sub { $_[0]->execute_batch( Selecto::Write::Batch->new( command( 'delete', {}, predicate => $id->(1) ), command( 'update', { note => 'x' }, predicate => $id->(2) ) ) ) } ],
        action => [ { act => { delete => $T } }, sub { $_[0]->execute_action( $_[0]->plan_action( { action => 'act', target => 1 } ) ) } ],
    );
    my %list = ( act => { update => {}, %$LINES } );
    my $list = sub { my $lines = shift; return sub { $_[0]->execute_action( $_[0]->plan_action( { action => 'act', target => 1, inputs => { lines => $lines } } ) ) } };
    $way{'left out'} = [ \%list, $list->( [ { id => 11 } ] ), {}, 12 ];
    $way{'a line by name'} = [ \%list, $list->( [ { op => 'remove', id => 12 } ] ), $KEEP, 12 ];
    for my $name ( sort keys %way ) {
        my ( $actions, $run, $part, $line ) = @{ $way{$name} };
        my $try = sub {
            my ( $code, $label, $sql, %doc ) = @_;
            my $dbh = database();
            $dbh->do($_) for @$sql;
            my $e = engine( $dbh, document( filters => [], actions => $actions, %{ $part // {} }, %doc ) );
            return refused( $dbh, $code, sub { $run->($e) }, "$name: $label" ) if $code ne 'OK';
            is( code( sub { $run->($e) } ), 'OK', "$name: $label" );
            my %left = map { $_ => join ',', @{ $dbh->selectcol_arrayref("SELECT id FROM $_ ORDER BY id") } } qw(orders lines serials);
            is_deeply( \%left, $line ? { orders => '1,2,3,4', lines => '11,31,41', serials => '111,311' } : { orders => '2,3,4', lines => '31,41', serials => '311' },
                "$name: $label leaves the rest" );
        };
        $try->( OK => 'all levels', [] );
        my $held = 'owned_children_prevent_delete';
        $try->( $held => 'a serial that may not be deleted', [], serials => { write => ['insert'], left_out => 'keep' } );
        $try->( $held => 'a serial that where withholds', [], serials => { where => [ [ 'ne', 'code', 's2' ] ] } );
        $try->( OK => 'serials that a comparison with their line admits', [], serials => { where => [ [ 'ne', 'code', [ 'this', 'sku' ] ] ] } );
        $try->( $held => 'a serial that a comparison with its line withholds', ["UPDATE serials SET code = 'b' WHERE id = 112"],
            serials => { where => [ [ 'ne', 'code', [ 'this', 'sku' ] ] ] } );
        $try->( $held => 'a comparison with an empty column of the line admits no serial', ['UPDATE lines SET sku = NULL WHERE id = 12'],
            serials => { where => [ [ 'ne', 'code', [ 'this', 'sku' ] ] ] } );
        $try->( $held => 'a serial of another tenant', ['INSERT INTO serials VALUES (199, 2, 12, \'s9\')'] );
        $try->( $held => 'a serial of no tenant', ['INSERT INTO serials VALUES (199, NULL, 12, \'s9\')'] );
        next if $line;
        $try->( $held => 'a line that may not be deleted', [], lines => { write => ['insert'], left_out => 'keep' } );
        $try->( $held => 'a line of another tenant', ['INSERT INTO lines VALUES (99, 2, 1, \'z\', 1)'] );
    }
};

# The example of docs/confirmation.md.
subtest 'a yes serves once if the host keeps the token with the action' => sub {
    my $dbh = database();
    $dbh->do('CREATE TABLE used_confirmations (token TEXT PRIMARY KEY, used_by TEXT NOT NULL)');
    my $engine = engine( $dbh, document( filters => [], actions => {
        order => { confirmation => { required => $T }, inputs => { code => {}, note => {} },
            insert => { code => [ 'input', 'code' ], note => [ 'input', 'note' ] } },
        note => { confirmation => { required => $T, show => ['code'] }, inputs => { note => {} }, update => { note => [ 'input', 'note' ] } },
    } ) );
    my $user_id = 'ann';
    my $once    = sub {
        my ( $plan, $token ) = @_;
        return $engine->transaction(
            sub {
                my ($tx) = @_;
                $dbh->do( 'INSERT INTO used_confirmations (token, used_by) VALUES (?, ?)', {}, $token, $user_id );
                return $tx->execute_action( $plan, confirmed => { by => $user_id, token => $token } );
            }
        );
    };
    my $count = sub { $dbh->selectrow_array("SELECT count(*) FROM $_[0]") };

    for my $intent ( { action => 'order', inputs => { code => 'ORD-7', note => 'x' } }, { action => 'note', target => 1, inputs => { note => 'x' } } ) {
        my $plan   = $engine->plan_action($intent);
        my $token  = $engine->preview_action($plan)->{review}{token};
        my $failed = $dbh->selectrow_array('SELECT count(*) FROM used_confirmations');
        $dbh->do(q{CREATE TRIGGER stop_insert BEFORE INSERT ON orders BEGIN SELECT RAISE(ABORT, 'stopped'); END});
        $dbh->do(q{CREATE TRIGGER stop_update BEFORE UPDATE ON orders BEGIN SELECT RAISE(ABORT, 'stopped'); END});
        my $before = rows($dbh);
        ok( !eval { $once->( $plan, $token ); 1 }, "$intent->{action}: the action fails" );
        is( rows($dbh), $before, 'and writes nothing' );
        is( $count->('used_confirmations'), $failed, 'its yes is not used up' );
        $dbh->do("DROP TRIGGER $_") for qw(stop_insert stop_update);
        ok( eval { $once->( $plan, $token ); 1 }, 'the yes still serves' ) or diag $@;
        isnt( rows($dbh), $before, 'the action writes' );
        $before = rows($dbh);
        ok( !eval { $once->( $plan, $token ); 1 }, 'the second use is refused' );
        like( "$@", qr/used_confirmations/, 'by the unique key' );
        is( rows($dbh), $before, 'and writes nothing' );
        is( $count->('used_confirmations'), $failed + 1, 'one yes is stored' );
    }
};

subtest 'a yes and a grant stand for every scope of the engine' => sub {
    my %part = ( filters => [], rows => { region => 'region' },
        actions => { note => { capability => 'note', confirmation => { required => $T, show => ['code'] }, update => { note => 'x' } } } );
    my $build = sub {
        my ( $dbh, %scope ) = @_;
        my $doc = document(%part);
        $doc->{capabilities} = { note => { operations => [ 'action', 'update' ] } };
        delete $doc->{source}{columns}{region}{write};
        delete $doc->{source}{rows}{region} unless exists $scope{region};
        return engine( $dbh, $doc, scope => \%scope );
    };
    my $token = sub {
        my $e = shift;
        return $e->preview_action( $e->plan_action( { action => 'note', target => 1 } ), resolver => sub { 'enabled' } )->{review}{token};
    };
    my $dbh   = database();
    my $north = $build->( $dbh, tenant => 1, region => 'north' );
    my $yes   = $token->($north);

    # The row itself is the same, and the other scope may see it by now.
    $dbh->do(q{UPDATE orders SET region = 'south' WHERE id = 1});
    my $south = $build->( $dbh, tenant => 1, region => 'south' );
    isnt( $token->($south), $yes, 'another scope has another token' );
    my $plan = $south->plan_action( { action => 'note', target => 1 } );
    refused( $dbh, 'action_confirmation_outdated', sub { $south->execute_action( $plan, resolver => sub { 'enabled' }, confirmed => { by => 'ann', token => $yes } ) },
        'the yes of another scope' );
    my $grant = $north->grant_action( $north->plan_action( { action => 'note', target => 1 } ), phase => 'execute', resolver => sub { 'enabled' }, actor => 'ann' );
    isnt( code( sub { $south->execute_action( $plan, grant => $grant, actor => 'ann', confirmed => { by => 'ann', token => $token->($south) } ) } ), 'OK', 'the grant of another scope' );
    is( code( sub { $south->execute_action( $plan, resolver => sub { 'enabled' }, confirmed => { by => 'ann', token => $token->($south) } ) } ), 'OK', 'the yes of this scope' );

    my $alone = $build->( database(), tenant => 1 );
    is( $token->($alone), 'sc1:MGV3X_8YFCYYUJDYfjP2z3AdW2MejwLxsTg2BLyxPTc', 'with a tenant alone the token stays what it was' );
};

subtest 'an if takes a list of the host' => sub {
    my $action = { update => { note => 'x' }, if => [ [ 'in', 'region', [ 'context', 'regions' ] ] ] };
    my $try = sub { act( $action, target => 1, engine => { context => {@_} } ) };
    my ( $dbh, $run ) = $try->( regions => [ 'south', 'north' ] );
    is( code($run), 'OK', 'the region is in the list' );
    ( $dbh, $run ) = $try->( regions => ['south'] );
    refused( $dbh, 'cardinality_mismatch', $run, 'it is not' );
    ( $dbh, $run ) = $try->( regions => [] );
    refused( $dbh, 'cardinality_mismatch', $run, 'an empty list' );
    ( $dbh, $run ) = $try->();
    refused( $dbh, 'missing_context', $run, 'no list' );
};

done_testing;
