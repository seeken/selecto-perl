use strict;
use warnings;
use Test::More;
use DBI;
use JSON::PP     ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Domain           ();
use Selecto::Engine           ();
use Selecto::Expression       ();
use Selecto::QueryEnforcement ();
use Selecto::Write            ();

# A domain with tenant_required takes a write as it takes a read: with the tenant
# of the engine or with one that a limit of the host names by eq.
my $E   = 'Selecto::Expression';
my $yes = JSON::PP::true;

sub connect_to {
    my ($kind) = @_;
    return DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } )
      if $kind eq 'sqlite';
    my $postgres = $kind eq 'postgresql';
    my $url = $ENV{ 'SELECTO_PERL_TEST_' . ( $postgres ? 'POSTGRES' : uc $kind ) . '_URL' } or return;
    require Selecto::Certification;
    my $dbh = DBI->connect(
        Selecto::Certification::_connection_parts( $url, $postgres ? () : $kind ),
        { RaiseError => 1, PrintError => 0, $postgres ? () : ( mariadb_client_found_rows => 1 ) }
    );
    $dbh->do( $postgres ? 'SET client_min_messages TO warning' : q{SET time_zone = '+00:00'} );
    return $dbh;
}

# %is: required (tenant_required), tenant (tenant_field), scope (writes.scope).
sub domain {
    my ( $table, $children, %is ) = @_;
    my @fields = ( 'id', $table eq 'orders' ? () : 'parent_id', qw(t val) );
    return {
        schema_version => 1, name => "Table $table", schemas => {}, joins => {},
        $is{required} ? ( tenant_required => $yes ) : (),
        source => {
            source_table => "trw_$table", primary_key => 'id', fields => \@fields, associations => {},
            columns => { map { ( $_ => { type => 'integer' } ) } @fields },
            $is{tenant} ? ( tenant_field => 't' ) : (),
        },
        writes => {
            operations => { map { ( $_ => { enabled => $yes } ) } qw(insert update delete) },
            fields     => { map { ( $_ => { insertable => $yes, updatable => $yes } ) } @fields },
            $is{scope} ? ( scope => { tenant => { field => 't' } } ) : (),
            $children ? ( relationships => { lines => {
                writable => $yes, cardinality => 'many', ownership => 'owned', parent_key => 'id', child_key => 'parent_id',
                identity_fields => ['id'], allowed_ops => [qw(insert update delete)], domain => $children, strategy => 'sync', delete_missing => $yes
            } } ) : (),
        },
    };
}

sub command {
    my ( $table, $operation, $assignments, $id ) = @_;
    return Selecto::Write::Command->new(
        operation => $operation, relation => "trw_$table", assignments => $assignments, expected_count => 1,
        defined $id ? ( predicate => $E->eq( 'id', $id ) ) : ()
    );
}

for my $kind (qw(sqlite postgresql mysql mariadb)) {
    subtest $kind => sub {
        my $dbh     = connect_to($kind) or plan skip_all => "no $kind URL";
        my $sync    = $kind eq 'sqlite' || $kind eq 'postgresql';
        my $adapter = Selecto->adapter( $kind => ( dbh => $dbh ) );
        my $drop    = sub { $dbh->do("DROP TABLE IF EXISTS trw_$_") for qw(lines orders) };
        $drop->();
        $dbh->do("CREATE TABLE trw_$_ (id INTEGER PRIMARY KEY, parent_id INTEGER, t INTEGER, val INTEGER)") for qw(orders lines);
        my $fill = sub {
            $dbh->do("DELETE FROM trw_$_") for qw(lines orders);
            $dbh->do('INSERT INTO trw_orders VALUES (1, NULL, 8, 0), (2, NULL, 9, 0)');
            $dbh->do('INSERT INTO trw_lines VALUES (10, 1, 8, 0), (11, 1, 9, 0)');
        };
        my $rows = sub {
            return join ' ', map { my $table = $_; map { "$table:" . join '/', @$_ } @{ $dbh->selectall_arrayref("SELECT id, t, val FROM trw_$table ORDER BY id") } } qw(orders lines);
        };
        my $code = sub {
            my ($run) = @_;
            $fill->();
            return 'done' if eval { $run->(); 1 };
            my $error = $@;
            return blessed($error) && $error->isa('Selecto::Error') ? $error->code : "died: $error";
        };
        my $eight = $E->eq( 't', 8 );
        my $child = domain( 'lines', undef, tenant => 1 );
        my %domains = (
            declared   => Selecto::Domain->parse( domain( 'orders', $child, required => 1, tenant => 1 ) ),
            optional   => Selecto::Domain->parse( domain( 'orders', $child, tenant => 1 ) ),
        );
        my $engine = sub {
            my ( $domain, %args ) = @_;
            return Selecto::Engine->new( adapter => $adapter, domain => $domain, %args );
        };

        # name => [engine, what is done to the command, whether it names one tenant]
        my $required = $domains{declared};
        my $plain    = $engine->($required);
        my $same     = sub { $_[0] };
        my $guard    = sub {
            my ( $from, $filter ) = @_;
            return sub { $_[0]->with_query_enforcement( Selecto::QueryEnforcement->capture( $required, $from->query->where($filter) ) ) };
        };
        # A guarding query needs the tenant on the write itself, as before.
        my %ways = (
            'nothing'                            => [ $plain, $same, 0 ],
            'the filter of the command'          => [ $plain, sub { my ($c) = @_; $c->predicate ? Selecto::Write::Command->new( operation => $c->operation, relation => $c->relation, assignments => $c->assignments, expected_count => 1, predicate => $E->all( $c->predicate, $eight ) ) : $c }, 0 ],
            'a limit that names no tenant'       => [ $plain, sub { $_[0]->with_scope_predicate( $E->gt( 'id', 0 ) ) }, 0 ],
            'a limit to several tenants'         => [ $plain, sub { $_[0]->with_scope_predicate( $E->in( 't', [ 8, 9 ] ) ) }, 0 ],
            'a limit within an or'               => [ $plain, sub { $_[0]->with_scope_predicate( $E->any( $eight, $E->eq( 'id', 1 ) ) ) }, 0 ],
            'the tenant of the engine'           => [ $engine->( $required, scope => { tenant => 8 } ), $same, 1 ],
            'the required predicate'             => [ $engine->( $required->with_required_predicate($eight) ), $same, 1 ],
            'required filters of the context'    => [ $engine->( $required, write_context => { required_filters => [ [ 't', 8 ] ] } ), $same, 1 ],
            'the scope of the command'           => [ $plain, sub { $_[0]->with_scope_predicate($eight) }, 1 ],
            'the filter of a guarding query'     => [ $engine->($required), $guard->( $engine->( $domains{optional} ), $eight ), 0 ],
            'a guarding query of a bound engine' => [ $plain, $guard->( $engine->( $required, scope => { tenant => 8 } ), $E->gt( 'id', 0 ) ), 0 ],
        );
        for my $way ( sort keys %ways ) {
            my ( $host, $limit, $names ) = @{ $ways{$way} };
            my %writes = (
                'an update' => sub { $host->execute_write( $limit->( command( 'orders', 'update', { val => 1 }, 1 ) ) ) },
                'a delete'  => sub { $host->execute_write( $limit->( command( 'orders', 'delete', {}, 1 ) ) ) },
                'a batch'   => sub { $host->execute_batch( Selecto::Write::Batch->new( $limit->( command( 'orders', 'update', { val => 1 }, 1 ) ) ) ) },
                'a graph'   => sub {
                    $host->execute_graph( Selecto::Write::Graph->new( nodes => [
                        { id => 'order', command => $limit->( command( 'orders', 'update', { val => 1 }, 1 ) ) },
                        { id => 'line', command => command( 'lines', 'update', { val => 1 }, 10 ), bindings => [ { from => 'order', key => 'id', field => 'parent_id' } ] } ] ) );
                },
                $sync ? ( 'an empty owned set' => sub {
                    $host->execute_graph( Selecto::Write::Graph->new(
                        nodes      => [ { id => 'order', command => $limit->( command( 'orders', 'update', { val => 1 }, 1 ) ) } ],
                        owned_sets => [ { parent => 'order', relationship => 'lines', nodes => [], delete_missing => 1 } ] ) );
                } ) : (),
                $way =~ /engine\z|predicate|context/ ? ( 'an insert' => sub { $host->execute_write( $limit->( command( 'orders', 'insert', { id => 3, t => 8, val => 1 } ) ) ) } ) : (),
                $way eq 'nothing' ? ( 'an insert' => sub { $host->execute_write( command( 'orders', 'insert', { id => 3, t => 8, val => 1 } ) ) } ) : (),
            );
            for my $write ( sort keys %writes ) {
                is( $code->( $writes{$write} ), $names ? 'done' : 'missing_tenant_scope', "$way: $write" );
                next if $names;
                is( $rows->(), 'orders:1/8/0 orders:2/9/0 lines:10/8/0 lines:11/9/0', "$way: $write changes nothing" );
            }
        }

        # Without tenant_required nothing changes, and writes.scope.tenant still
        # takes only the tenant of the engine.
        is( $code->( sub { $engine->( $domains{optional} )->execute_write( command( 'orders', 'update', { val => 1 }, 1 ) ) } ), 'done', 'not required: an update' );
        my $scoped = Selecto::Domain->parse( domain( 'orders', undef, required => 1, tenant => 0, scope => 1 ) );
        is( $code->( sub { $engine->( $scoped, scope => { tenant => 8 } )->execute_write( command( 'orders', 'update', { val => 1 }, 1 ) ) } ), 'done', 'writes.scope.tenant without a tenant_field: an update' );

        # A tenant of the engine that no declared column takes limits nothing.
        my $loose = Selecto::Domain->parse( domain( 'orders', undef, required => 1 ) );
        is( $code->( sub { $engine->( $loose, scope => { tenant => 8 } )->execute_write( command( 'orders', 'update', { val => 1 }, 1 ) ) } ), 'missing_tenant_scope', 'no declared tenant column: an update' );

        # A child that requires a tenant has one from the limits above it.
        my $tree = Selecto::Domain->parse( domain( 'orders', domain( 'lines', undef, required => 1, tenant => 1 ), tenant => 1 ) );
        for my $case ( [ 'no limit', undef, 'missing_tenant_scope' ], [ 'the limit of the root', $eight, 'done' ] ) {
            my ( $name, $limit, $right ) = @$case;
            my $root = command( 'orders', 'update', { val => 1 }, 1 )->with_scope_predicate($limit);
            my $line = { id => 'line', command => command( 'lines', 'update', { val => 1 }, 10 ), bindings => [ { from => 'order', key => 'id', field => 'parent_id' } ] };
            is( $code->( sub { $engine->($tree)->execute_graph( Selecto::Write::Graph->new( nodes => [ { id => 'order', command => $root }, $line ] ) ) } ), $right, "a child that requires a tenant, $name: an update" );
            next unless $sync;
            is( $code->( sub { $engine->($tree)->execute_graph( Selecto::Write::Graph->new( nodes => [ { id => 'order', command => $root } ],
                owned_sets => [ { parent => 'order', relationship => 'lines', nodes => [], delete_missing => 1 } ] ) ) } ), $right, "a child that requires a tenant, $name: an empty owned set" );
            is( $rows->(), $limit ? 'orders:1/8/1 orders:2/9/0 lines:11/9/0' : 'orders:1/8/0 orders:2/9/0 lines:10/8/0 lines:11/9/0', "a child that requires a tenant, $name: the rows" );
        }
        $drop->();
        $dbh->disconnect;
    };
}

done_testing;
