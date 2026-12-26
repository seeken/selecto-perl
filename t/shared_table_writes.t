use 5.034;
use strict;
use warnings;
use Test::More;
use DBI          ();
use JSON::PP     ();
use Scalar::Util qw(blessed);
use lib 't/lib';
use Selecto;
use Selecto::API::EngineHandler ();
use Selecto::Domain             ();
use Selecto::Engine             ();
use Selecto::Expression         ();
use Selecto::Write              ();
use Selecto::Write::Multi       ();
use Selecto::Write::Operation   ();
use RefusedOnLoad               ();
use TestSavedViews              ();

# writes.scope.shared: a domain says that all tenants share its table, which has
# no tenant column. An engine with a tenant then writes it, and every other limit
# holds as before. Synthetic data only.

my ( $T, $F ) = ( JSON::PP::true, JSON::PP::false );
my $E = 'Selecto::Expression';

sub relation {
    my ( $table, $tenant, $associations, %columns ) = @_;
    return { source_table => $table, primary_key => 'id', ( defined $tenant ? ( tenant_field => $tenant ) : () ),
        fields => [ sort keys %columns ], associations => $associations,
        columns => { map { ( $_ => { type => $columns{$_} } ) } keys %columns } };
}

sub writes {
    my ( $scope, @fields ) = @_;
    return ( operations => { map { ( $_ => { enabled => $T, bulk => $T, ( $_ eq 'upsert' ? ( conflict_targets => [ ['id'] ] ) : () ) } ) }
              qw(insert update delete upsert) },
        ( $scope ? ( scope => $scope ) : () ),
        fields => { map { ( $_ => { insertable => $T, updatable => $T } ) } @fields } );
}

sub owned {
    my ( $table, $key, $domain ) = @_;
    return { writable => $T, ownership => 'composition', max_items => 5, cardinality => 'many', table => $table, child_key => $key,
        parent_key => 'id', identity_fields => ['id'], strategy => 'sync', delete_missing => $T, allowed_ops => [qw(insert update delete)], domain => $domain };
}

# A part belongs to a step or to a note.
sub parts {
    my ( $key, $shared ) = @_;
    return { schema_version => 1, name => 'parts', schemas => {}, joins => {},
        source => relation( 'sh_parts', undef, {}, id => 'integer', step_id => 'integer', note_id => 'integer', label => 'string' ),
        writes => { writes( $shared && { shared => $T }, 'id', $key, 'label' ) } };
}

# Rates have steps without a tenant column. %o: scope (writes.scope), tenant, steps and
# parts (marked as shared), top (more keys of the domain), tenants (adds the notes and
# the region of a tenant: such a domain does not load, see RefusedOnLoad).
sub rates {
    my (%o) = @_;
    return { schema_version => 1, name => 'rates', joins => {},
        schemas => { $o{tenants} ? ( regions => relation( 'sh_regions', 'tenant_id', {}, id => 'integer', tenant_id => 'integer' ) ) : () },
        source  => relation( 'sh_rates', $o{tenant},
            { $o{tenants} ? ( region => { queryable => 'regions', field => 'region', owner_key => 'region_id', related_key => 'id' } ) : () },
            id => 'integer', region_id => 'integer', status => 'string', name => 'string' ),
        actions => { rename => { type => 'transition', scope => 'row', transition => { field => 'name', from => 'old', to => 'new' },
            execution => { kind => 'updato', operation => 'update', set => { name => 'new' } } } },
        writes => { writes( $o{scope}, qw(id region_id status name) ), transitions => { name => { old => ['new'] } },
            relationships => {
                steps => owned( 'sh_steps', 'rate_id', { schema_version => 1, name => 'steps', schemas => {}, joins => {},
                    source => relation( 'sh_steps', undef, {}, id => 'integer', rate_id => 'integer', label => 'string' ),
                    writes => { writes( $o{steps} && { shared => $T }, qw(id rate_id label) ),
                        relationships => { parts => owned( 'sh_parts', 'step_id', parts( 'step_id', $o{parts} ) ) } } } ),
                $o{tenants} ? ( notes => owned( 'sh_notes', 'rate_id', { schema_version => 1, name => 'notes', schemas => {}, joins => {},
                    source => relation( 'sh_notes', 'tenant_id', {}, id => 'integer', rate_id => 'integer', tenant_id => 'integer', label => 'string' ),
                    writes => { writes( undef, qw(id rate_id label) ),
                        relationships => { parts => owned( 'sh_parts', 'note_id', parts( 'note_id', $o{parts} ) ) } } } ) ) : () } },
        %{ $o{top} // {} } };
}
my %SHARED = ( scope => { shared => $T } );

sub error_of {
    my ($work) = @_;
    return undef if eval { $work->(); 1 };
    my $e = $@;
    die $e unless blessed($e) && $e->isa('Selecto::Error');
    return $e;
}
sub code_of { my $e = error_of(@_); return $e ? $e->code : 'written' }

subtest 'the domain' => sub {
    my $domain = Selecto::Domain->parse( rates(%SHARED) );
    is $domain->write_shared, 1, 'the mark is read';
    is( Selecto::Domain->parse( rates() )->write_shared, 0, 'and is off without it' );
    for my $case ( [ false => $F ], [ 'the number 1' => 1 ], [ 'the text true' => 'true' ], [ null => undef ], [ 'an object' => {} ], [ 'a list' => [$T] ] ) {
        is code_of( sub { Selecto::Domain->parse( rates( scope => { shared => $case->[1] } ) ) } ), 'invalid_domain', "$case->[0] is refused";
    }
    for my $case (
        [ 'tenant_field'        => %SHARED, tenant => 'region_id' ],
        [ 'writes.scope.tenant' => scope => { shared => $T, tenant => { field => 'region_id' } } ],
        [ 'tenant_required'     => %SHARED, top => { tenant_required => $T } ],
        [ 'require_tenant'      => %SHARED, top => { require_tenant  => $T } ],
      )
    {
        my ( $name, %o ) = @$case;
        is code_of( sub { Selecto::Domain->parse( rates(%o) ) } ), 'invalid_domain', "beside $name it is refused";
    }
    is code_of( sub { $domain->with_tenant_field('region_id') } ), 'invalid_domain', 'a tenant field cannot be added later';
    is code_of( sub { Selecto::Domain->compose( rates(%SHARED), { source => { tenant_field => 'region_id' } } ) } ), 'invalid_domain', 'nor by an overlay';
    is_deeply( Selecto::Domain->parse( rates( scope => { shared => $T, may_leave => ['status'] } ) )->write_may_leave, ['status'], 'may_leave may stand beside it' );

    isnt $domain->fingerprint, Selecto::Domain->parse( rates() )->fingerprint, 'it is part of the fingerprint';
    my $json = JSON::PP->new->canonical;
    my $text = $json->encode( $domain->as_contract );
    like $text, qr/"scope":\{"shared":true\}/, 'and of the contract, as JSON true';
    my $again = Selecto::Domain->parse( $json->decode($text) );
    is $again->write_shared, 1, 'which gives it back';
    is $again->fingerprint, $domain->fingerprint, 'with the same fingerprint';
    my $second = Selecto::Domain->parse( $json->decode( $json->encode( $domain->schema_diagnostics->[0]{document} ) ) );
    is $second->write_shared, 1, 'and so does the schema 2 document';
    is $domain->with_required_predicate( $E->eq( status => 'open' ) )->write_shared, 1, 'a derived domain keeps it';
};

sub command {
    my ( $operation, $assignments, %o ) = @_;
    my $table = delete $o{table} // 'sh_rates';
    return Selecto::Write::Command->new( operation => $operation, relation => $table, assignments => $assignments,
        ( $operation eq 'update' || $operation eq 'delete' ? ( predicate => $E->eq( id => $o{id} // 1 ), expected_count => 1 ) : () ),
        ( $o{scope} ? ( scope_predicate => $o{scope} ) : () ), metadata => $o{metadata} // {} );
}

sub child {
    my ( $id, $table, $key, $from, $command ) = @_;
    return { id => $id, bindings => [ { field => $key, from => $from, key => 'id' } ],
        command => $command // command( insert => { id => 5, label => 'x' }, table => $table ) };
}
sub graph { return Selecto::Write::Graph->new( nodes => [ { id => 'rate', command => command( update => { name => 'x' } ) }, @_ ] ) }
my $step = child( 'step', 'sh_steps', 'rate_id', 'rate' );
my $note = child( 'note', 'sh_notes', 'rate_id', 'rate' );
sub part { my ($of) = @_; return child( 'part', 'sh_parts', "${of}_id", $of ) }

my %WAYS = (
    insert => [ sub { $_[0]->execute_write( command( insert => { id => 2, name => 'x' } ) ) }, 'rates 1:-:open:old 2:-:-:x' ],
    update => [ sub { $_[0]->execute_write( command( update => { name => 'x' } ) ) }, 'rates 1:-:open:x' ],
    delete => [ sub { $_[0]->execute_write( command( delete => {} ) ) }, 'rates ' ],
    upsert => [ sub { $_[0]->execute_write( command( upsert => { id => 1, name => 'x' }, metadata => { conflict_target => ['id'], upsert_update_fields => ['name'] } ) ) }, 'rates 1:-:open:x' ],
    batch  => [ sub { $_[0]->execute_batch( Selecto::Write::Batch->new( command( update => { name => 'x' } ), command( insert => { id => 2, name => 'x' } ) ) ) }, 'rates 1:-:open:x 2:-:-:x' ],
    'a named action' => [ sub { $_[0]->execute_action( $_[0]->plan_action( { action => 'rename', target => 1 } ), resolver => sub { 'enabled' } ) }, 'rates 1:-:open:new' ],
    'the handler' => [ sub { Selecto::API::EngineHandler->new->write( $_[0],
        { operation => 'update', assignments => { name => 'x' }, filters => [ { field => 'id', op => 'eq', value => 1 } ] } ) }, 'rates 1:-:open:x' ],
);

for my $backend ( TestSavedViews->backends ) {
    my ( $kind, $connect ) = @$backend;
    subtest $kind => sub {
        my $db     = $connect->();
        my @tables = qw(parts steps notes rates regions);
        my $clear  = sub { $db->do("DROP TABLE IF EXISTS sh_$_") for @tables };
        my $reset  = sub {
            $clear->();
            $db->do("CREATE TABLE sh_$_") for
              'regions (id integer NOT NULL PRIMARY KEY, tenant_id integer)',
              'rates (id integer NOT NULL PRIMARY KEY, region_id integer, status varchar(40), name varchar(40))',
              'steps (id integer NOT NULL ' . ( $kind eq 'postgresql' ? 'GENERATED BY DEFAULT AS IDENTITY (START 5) ' : '' ) . 'PRIMARY KEY, rate_id integer, label varchar(40))',
              'notes (id integer NOT NULL PRIMARY KEY, rate_id integer, tenant_id integer, label varchar(40))',
              'parts (id integer NOT NULL PRIMARY KEY, step_id integer, note_id integer, label varchar(40))';
            $db->do("INSERT INTO sh_$_") for
              'regions VALUES (70, 7), (80, 8)', q{rates VALUES (1, NULL, 'open', 'old')},
              q{steps VALUES (1, 1, 'old')}, q{notes VALUES (1, 1, 7, 'old'), (2, 1, 8, 'old')};
        };
        my $stored = sub {
            return join '; ', map {
                my $table = $_;
                "$table " . join ' ', map { join ':', map { $_ // '-' } @$_ } @{ $db->selectall_arrayref("SELECT * FROM sh_$table ORDER BY id") }
            } @_ ? @_ : @tables;
        };
        my $adapter = Selecto->adapter( $kind => ( dbh => $db ) );
        my $engine  = sub {
            my ( $contract, %o ) = @_;
            $contract = Selecto::Domain->parse($contract) if ref($contract) eq 'HASH';
            return Selecto::Engine->new( domain => $contract, adapter => $adapter, scope => { tenant => 7 }, %o );
        };
        my $tenants = sub { return $engine->( RefusedOnLoad::parse( shared_to_tenant => rates( %SHARED, tenants => 1 ) ) ) };
        $reset->();
        my $before = $stored->();
        my $shared = $engine->( rates(%SHARED) );
        for my $way ( sort keys %WAYS ) {
            my ( $write, $after ) = @{ $WAYS{$way} };
            my $error = error_of( sub { $write->( $engine->( rates() ) ) } );
            is $error && $error->code, 'missing_tenant_scope', "$way without the mark: refused";
            is $stored->(), $before, "$way without the mark: nothing is written";
            is code_of( sub { $write->($shared) } ), 'written', "$way with it: written";
            is $stored->('rates'), $after, "$way with it: and stored";
            $reset->();
        }
        my $error = error_of( sub { $WAYS{update}[0]->( $engine->( rates() ) ) } );
        like $error->message, qr/declare its tenant_field or, .* writes\.scope\.shared/, 'the message names both ways out';

        # The host's other limits.
        my $closed = $engine->( Selecto::Domain->parse( rates(%SHARED) )->with_required_predicate( $E->eq( status => 'closed' ) ) );
        is code_of( sub { $WAYS{update}[0]->($closed) } ), 'cardinality_mismatch', 'a required condition chooses the rows';
        my $open = $engine->( Selecto::Domain->parse( rates(%SHARED) )->with_required_predicate( $E->eq( status => 'open' ) ) );
        is code_of( sub { $open->execute_write( command( update => { status => 'closed' } ) ) } ), 'query_rule_violation', 'and holds them';
        is code_of( sub { $shared->execute_write( command( update => { name => 'x' }, scope => $E->eq( status => 'closed' ) ) ) } ), 'cardinality_mismatch', 'the scope of a command limits it';
        is code_of( sub { $shared->execute_write( command( update => { name => 'x' }, id => 9 ) ) } ), 'cardinality_mismatch', 'the expected count holds';
        is code_of( sub { $tenants->()->execute_write( command( update => { region_id => 80 } ) ) } ), 'cardinality_mismatch', 'a reference to a row of another tenant is refused';
        is $stored->(), $before, 'nothing is written by these';
        is code_of( sub { $tenants->()->execute_write( command( update => { region_id => 70 } ) ) } ), 'written', 'one to a row of the tenant is written';
        $reset->();

        # Nothing but the domain can say it.
        my $plain = $engine->( rates() );
        my %claim = ( scope => { shared => $T }, shared => $T, write_shared => $T, writes => { scope => { shared => $T } } );
        my $body  = { operation => 'update', assignments => { name => 'x' }, filters => [ { field => 'id', op => 'eq', value => 1 } ] };
        for my $key ( sort keys %claim ) {
            isnt code_of( sub { $plain->execute_write( command( update => { name => 'x' }, metadata => { $key => $claim{$key} } ) ) } ), 'written', "$key in the metadata of a command";
            isnt code_of( sub { Selecto::API::EngineHandler->new->write( $plain, { %$body, $key => $claim{$key} } ) } ), 'written', "$key in a request";
            isnt code_of( sub { $WAYS{update}[0]->( $engine->( rates(), write_context => { tenant_id => 7, $key => $claim{$key} } ) ) } ), 'written', "$key in the write context";
        }
        is $stored->(), $before, 'nothing is written by any of them';

        # Every operation of a batch goes by its own domain.
        my $multi = sub {
            my ( $running, $own ) = @_;
            Selecto::Write::Multi->new->append( only => Selecto::Write::Operation->new($own)->update( { name => 'x' } )->filter( [ 'id', 1 ] ) )
              ->run( $running, storage_backend => $kind );
        };
        is code_of( sub { $multi->( $shared, rates() ) } ), 'missing_tenant_scope', 'the mark of the engine does not cover an operation of a batch';
        is $stored->(), $before, 'which is not written';
        is code_of( sub { $multi->( $plain, rates(%SHARED) ) } ), 'written', 'an operation with the mark is written';
        $reset->();

        # A query that guards the write.
        my $guarded = sub {
            my ( $writer, $reader ) = @_;
            return $writer->execute_write( $writer->enforce_query( command( update => { name => 'x' } ), $reader->query->where( $E->eq( id => 1 ) ) ) );
        };
        is code_of( sub { $guarded->( $shared, $shared ) } ), 'written', 'a guarding query of the same tenant';
        $reset->();
        is code_of( sub { $guarded->( $engine->( rates(%SHARED), scope => { tenant => 8 } ), $shared ) } ), 'missing_tenant_scope', 'one of another tenant is refused';
        is $stored->(), $before, 'and nothing is written';

        # Graphs. MySQL and MariaDB refuse a graph with a collection of this kind.
        if ( $kind !~ /\A(?:mysql|mariadb)\z/ ) {
            my $under = 'below a shared root,';
            is code_of( sub { $tenants->()->execute_graph( graph($note) ) } ), 'written', "$under a child with a tenant column";
            is $stored->('notes'), 'notes 1:1:7:old 2:1:8:old 5:1:7:x', 'gets the tenant';
            $reset->();
            my $rename = sub { child( 'note', 'sh_notes', 'rate_id', 'rate', command( update => { label => 'x' }, table => 'sh_notes', id => $_[0] ) ) };
            is code_of( sub { $tenants->()->execute_graph( graph( $rename->(2) ) ) } ), 'ambiguous_candidate_identity', 'and is not reached in another tenant';
            is $stored->(), $before, 'nothing is written';

            my $cleanup = Selecto::Write::Graph->new( nodes => [ { id => 'rate', command => command( update => { name => 'x' } ) } ],
                owned_sets => [ { parent => 'rate', relationship => 'steps', nodes => [], delete_missing => 1 } ] );
            my $notes = Selecto::Write::Graph->new( nodes => [ { id => 'rate', command => command( update => { name => 'x' } ) } ],
                owned_sets => [ { parent => 'rate', relationship => 'notes', nodes => [], delete_missing => 1 } ] );
            my $read = Selecto::Write::Graph->new( nodes => [
                { id => 'rate', reference_only => 1, command => command( update => {}, metadata => { returning => ['id'] } ) }, $step ] );
            my $nested = sub { Selecto::API::EngineHandler->new->write( $_[0],
                { operation => 'insert', assignments => { id => 2, name => 'x', steps => [ { label => 'x' } ] } } ) };
            for my $case (
                [ 'a child without one',        {}, sub { $_[0]->execute_graph( graph($step) ) }, { steps => 1 } ],
                [ 'a child of a root that is only read', {}, sub { $_[0]->execute_graph($read) }, { steps => 1 } ],
                [ 'a nested insert',            {}, $nested, { steps => 1 } ],
                [ 'an owned set',               {}, sub { $_[0]->execute_graph($cleanup) }, { steps => 1 } ],
                [ 'a grandchild without one',   { steps => 1 }, sub { $_[0]->execute_graph( graph( $step, part('step') ) ) }, { steps => 1, parts => 1 } ],
              )
            {
                my ( $name, $without, $write, $with ) = @$case;
                is code_of( sub { $write->( $engine->( rates( %SHARED, %$without ) ) ) } ), 'missing_tenant_scope', "$under $name: refused";
                is $stored->(), $before, "$under $name: nothing is written";
                is code_of( sub { $write->( $engine->( rates( %SHARED, %$with ) ) ) } ), 'written', "$under $name whose domain is marked: written";
                isnt $stored->(), $before, "$under $name whose domain is marked: and stored";
                $reset->();
            }
            is code_of( sub { $tenants->()->execute_graph( graph( $note, part('note') ) ) } ), 'written', "$under a grandchild of a child that is limited";
            $reset->();
            is code_of( sub { $tenants->()->execute_graph($notes) } ), 'written', "$under an owned set with a tenant column";
            is $stored->('notes'), 'notes 2:1:8:old', 'removes the rows of the tenant only';
            $reset->();
            for my $marked ( 0, 1 ) {
                my $limited = $engine->( rates( tenant => 'region_id', steps => $marked ) );
                $db->do('UPDATE sh_rates SET region_id = 7');
                is code_of( sub { $limited->execute_graph( graph($step) ) } ), 'written', 'below a root with a tenant, a child without one' . ( $marked ? ', marked' : '' );
                $reset->();
            }
            is code_of( sub { $engine->( rates(%SHARED), scope => {} )->execute_graph( graph($step) ) } ), 'written', 'an engine without a tenant writes as before';
            $reset->();
        }

        # The tenant of the database context.
        if ( $kind eq 'postgresql' ) {
            my $role = "shared_table_$$";
            $db->do($_) for "CREATE ROLE $role", "GRANT ALL ON sh_rates, sh_regions TO $role";
            my $bound = sub {
                my ( $contract, %o ) = @_;
                return Selecto::Engine->new( domain => Selecto::Domain->parse($contract), %o, adapter => Selecto->adapter(
                    postgresql => ( dbh => $db, allowed_roles => [$role], allowed_settings => ['app.'], tenant_binding => { setting => 'app.tenant_id' } ) ) );
            };
            my @scope = ( scope => { tenant => 7 } );
            my $as    = sub { return ( db_context => { role => $role, settings => { 'app.tenant_id' => $_[0] } } ) };
            my $write = sub {
                my ( $e, @context ) = @_;
                return code_of( sub { $e->execute_write( command( update => { name => 'x' } ), @context ) } );
            };
            my $mismatch = 'db_context_tenant_mismatch';
            is $write->( $bound->( rates(), @scope ), $as->('7') ), 'missing_tenant_scope', 'a bound engine without the mark: refused';
            is $write->( $bound->( rates(%SHARED), @scope ), $as->('8') ), $mismatch, 'the context of another tenant: refused';
            is $write->( $bound->( rates(%SHARED), @scope ), db_context => { role => $role, settings => { 'app.other' => '7' } } ), $mismatch, 'a context without a tenant: refused';
            is $write->( $bound->( rates(%SHARED) ), $as->('7') ), $mismatch, 'an engine without a tenant: refused';
            is $stored->(), $before, 'nothing is written';
            is $write->( $bound->( rates(%SHARED), @scope ), $as->('7') ), 'written', 'the context of the same tenant: written';
            is $stored->('rates'), 'rates 1:-:open:x', 'and stored';
            $reset->();
            $db->do("DROP ROLE $role");
        }

        # Reads are the same with and without it.
        is_deeply $shared->all( $shared->query->select('name') )->{rows}, $plain->all( $plain->query->select('name') )->{rows}, 'reads are the same';
        $clear->();
        $db->disconnect;
    };
}

done_testing;
