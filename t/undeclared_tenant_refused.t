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
use TestSavedViews              ();

# An engine with a tenant writes no root that declares no column for it: the
# tenant would limit nothing. Every way in refuses it, before any statement. For a
# domain that says that all tenants share its table see shared_table_writes.t.
# Synthetic data only.

my $T = JSON::PP::true;
my $E = 'Selecto::Expression';

sub relation {
    my ( $table, $tenant, %columns ) = @_;
    return { source_table => $table, primary_key => 'id', ( defined $tenant ? ( tenant_field => $tenant ) : () ),
        fields => [ sort keys %columns ], associations => {},
        columns => { map { ( $_ => { type => $columns{$_} } ) } keys %columns } };
}

sub writes {
    my (@fields) = @_;
    return ( operations => { map { ( $_ => { enabled => $T, bulk => $T, ( $_ eq 'upsert' ? ( conflict_targets => [ ['id'] ] ) : () ) } ) }
              qw(insert update delete upsert) },
        fields => { map { ( $_ => { insertable => $T, updatable => $T } ) } @fields } );
}

# %o: tenant (the root's tenant_field), scope (its writes.scope.tenant field).
sub rates {
    my (%o) = @_;
    return { schema_version => 1, name => 'rates', schemas => {}, joins => {},
        source => relation( 'ut_rates', $o{tenant} // $o{scope}, id => 'integer', region_id => 'integer', name => 'string' ),
        actions => { rename => { type => 'transition', scope => 'row', transition => { field => 'name', from => 'old', to => 'new' },
            execution => { kind => 'updato', operation => 'update', set => { name => 'new' } } } },
        writes => { writes(qw(id region_id name)), transitions => { name => { old => ['new'] } },
            ( $o{scope} ? ( scope => { tenant => { required => $T, field => $o{scope}, satisfied_by => ['trusted_context'] } } ) : () ),
            relationships => { steps => {
                writable => $T, ownership => 'composition', max_items => 5, cardinality => 'many', table => 'ut_steps', child_key => 'rate_id', parent_key => 'id',
                identity_fields => ['id'], allowed_ops => [qw(insert update delete)],
                domain => { schema_version => 1, name => 'steps', schemas => {}, joins => {},
                    source => relation( 'ut_steps', undef, id => 'integer', rate_id => 'integer', label => 'string' ),
                    writes => { writes(qw(id rate_id label)) } } } } } };
}

sub command {
    my ( $operation, $assignments, %o ) = @_;
    my $table = delete $o{table} // 'ut_rates';
    return Selecto::Write::Command->new( operation => $operation, relation => $table, assignments => $assignments,
        ( $operation eq 'update' || $operation eq 'delete' ? ( predicate => $E->eq( id => $o{id} // 1 ), expected_count => 1 ) : () ),
        metadata => $o{metadata} // {} );
}

sub step { return { id => 'step', bindings => [ { field => 'rate_id', from => 'rate', key => 'id' } ], command => $_[0] } }

sub error_of {
    my ($work) = @_;
    return undef if eval { $work->(); 1 };
    my $e = $@;
    die $e unless blessed($e) && $e->isa('Selecto::Error');
    return $e;
}

my %WAYS = (
    insert => sub { $_[0]->execute_write( command( insert => { id => 2, name => 'x' } ) ) },
    update => sub { $_[0]->execute_write( command( update => { name => 'x' } ) ) },
    delete => sub { $_[0]->execute_write( command( delete => {} ) ) },
    upsert => sub { $_[0]->execute_write( command( upsert => { id => 1, name => 'x' }, metadata => { conflict_target => ['id'], upsert_update_fields => ['name'] } ) ) },
    batch  => sub { $_[0]->execute_batch( Selecto::Write::Batch->new( command( update => { name => 'x' } ), command( insert => { id => 2, name => 'x' } ) ) ) },
    'the graph root' => sub { $_[0]->execute_graph( Selecto::Write::Graph->new( nodes => [
        { id => 'rate', command => command( update => { name => 'x' } ) },
        step( command( insert => { id => 5, label => 'x' }, table => 'ut_steps' ) ) ] ) ) },
    'a graph root that is only read' => sub { $_[0]->execute_graph( Selecto::Write::Graph->new( nodes => [
        { id => 'rate', reference_only => 1, command => command( update => {}, metadata => { returning => ['id'] } ) },
        step( command( insert => { id => 5, label => 'x' }, table => 'ut_steps' ) ) ] ) ) },
    'an owned set' => sub { $_[0]->execute_graph( Selecto::Write::Graph->new(
        nodes      => [ { id => 'rate', command => command( update => { name => 'x' } ) } ],
        owned_sets => [ { parent => 'rate', relationship => 'steps', nodes => [], delete_missing => 1 } ] ) ) },
    'a named action' => sub { $_[0]->execute_action( $_[0]->plan_action( { action => 'rename', target => 1 } ), resolver => sub { 'enabled' } ) },
    'the handler'    => sub { Selecto::API::EngineHandler->new->write( $_[0],
        { operation => 'update', assignments => { name => 'x' }, filters => [ { field => 'id', op => 'eq', value => 1 } ] } ) },
    'a nested insert' => sub { Selecto::API::EngineHandler->new->write( $_[0],
        { operation => 'insert', assignments => { id => 2, name => 'x', steps => [ { label => 'x' } ] } } ) },
);

for my $backend ( TestSavedViews->backends ) {
    my ( $kind, $connect ) = @$backend;
    subtest $kind => sub {
        my $db    = $connect->();
        my $clear = sub { $db->do("DROP TABLE IF EXISTS $_") for qw(ut_steps ut_rates) };
        my $reset = sub {
            $clear->();
            $db->do('CREATE TABLE ut_rates (id integer NOT NULL PRIMARY KEY, region_id integer, name varchar(40))');
            $db->do('CREATE TABLE ut_steps (id integer NOT NULL PRIMARY KEY, rate_id integer, label varchar(40))');
            $db->do(q{INSERT INTO ut_rates VALUES (1, 7, 'old')});
            $db->do(q{INSERT INTO ut_steps VALUES (1, 1, 'old')});
        };
        my $stored = sub { return join ' ', map { join ':', map { $_ // '-' } @$_ }
            map { @{ $db->selectall_arrayref("SELECT * FROM $_ ORDER BY id") } } qw(ut_rates ut_steps) };
        my $adapter = Selecto->adapter( $kind => ( dbh => $db ) );
        my $engine  = sub {
            my ( $contract, %o ) = @_;
            return Selecto::Engine->new( domain => Selecto::Domain->parse($contract), adapter => $adapter, %o );
        };
        my %tenant = (
            'its scope'         => $engine->( rates(), scope         => { tenant    => 7 } ),
            'its write context' => $engine->( rates(), write_context => { tenant_id => 7 } ),
            'its write context, set later' => $engine->( rates() )->with_write_context( { tenant_id => 7 } ),
        );
        for my $way ( sort keys %WAYS ) {
            next if $way eq 'an owned set' && $kind =~ /\A(?:mysql|mariadb)\z/;
            for my $given ( sort keys %tenant ) {
                $reset->();
                my $error = error_of( sub { $WAYS{$way}->( $tenant{$given} ) } );
                is $error && $error->code, 'missing_tenant_scope', "$way, a tenant by $given: refused" or diag $error && $error->message;
                is $stored->(), '1:7:old 1:1:old', "$way, a tenant by $given: nothing is written";
            }
        }
        my $error = error_of( sub { $WAYS{update}->( $tenant{'its scope'} ) } );
        is $error->details->{reason}, 'tenant_field_not_on_root', 'the reason is named';
        like $error->message, qr/declare its tenant_field or, .* writes\.scope\.shared/, 'and what to do';
        unlike $error->message, qr/region_id/, 'no column is guessed';

        # An operation of a batch brings its own domain.
        $reset->();
        my $multi = Selecto::Write::Multi->new->append(
            only => Selecto::Write::Operation->new( rates() )->update( { name => 'x' } )->filter( [ 'id', 1 ] ) );
        is error_of( sub { $multi->run( $tenant{'its scope'}, storage_backend => $kind ) } )->code, 'missing_tenant_scope', 'an operation of a batch: refused';
        is $stored->(), '1:7:old 1:1:old', 'an operation of a batch: nothing is written';

        # A column for the tenant, or no tenant. MySQL and MariaDB refuse a collection of this kind.
        my ( $way, $after ) = $kind =~ /\A(?:mysql|mariadb)\z/ ? ( 'update', '1:7:x 1:1:old' ) : ( 'the graph root', '1:7:x 1:1:old 5:1:x' );
        for my $case (
            [ 'tenant_field',        $engine->( rates( tenant => 'region_id' ), scope => { tenant => 7 } ) ],
            [ 'writes.scope.tenant', $engine->( rates( scope => 'region_id' ), scope => { tenant => 7 } ) ],
            [ 'no tenant',           $engine->( rates() ) ],
          )
        {
            $reset->();
            is error_of( sub { $WAYS{$way}->( $case->[1] ) } ), undef, "$case->[0]: $way is written";
            is $stored->(), $after, "$case->[0]: and stored";
        }

        # Reads are as they were.
        $reset->();
        my $shared = $tenant{'its scope'};
        is_deeply $shared->all( $shared->query->select('name') )->{rows}, [ ['old'] ], 'a read of a shared table is not refused';
        $clear->();
        $db->disconnect;
    };
}

done_testing;
