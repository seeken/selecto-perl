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

# In Domain v3, a tenanted domain (`source.rows => { tenant => 't' }`) ALWAYS
# requires a trusted tenant scope (`scope => { tenant => ... }`) for writes;
# a shared domain (`rows => 'shared'`) does not.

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

sub orders_doc {
    my (%is) = @_;
    my $tenanted = $is{tenant} ? 1 : 0;
    my $rows     = $tenanted ? { tenant => 't' } : 'shared';
    my $child_rows = $is{child_tenant} ? { tenant => 't' } : $rows;
    my %doc = (
        schema_version => 3,
        name           => 'Table_orders',
        source         => {
            source_table => 'trw_orders',
            rows         => $rows,
            primary_key  => 'id',
            field_order  => [qw(id t val)],
            columns      => {
                id  => { type => 'integer', write => ['insert'] },
                t   => { type => 'integer', ( $tenanted ? () : ( write => [qw(insert update)] ) ) },
                val => { type => 'integer', write => [qw(insert update)] },
            },
            ( $is{with_lines} ? (
                associations => {
                    lines => {
                        to          => 'lines',
                        on          => { id => 'parent_id' },
                        join        => 'left',
                        cardinality => 'many',
                        owned       => $yes,
                        write       => [qw(insert update delete)],
                        left_out    => 'delete',
                    },
                },
            ) : () ),
        },
        ( $is{with_lines} ? (
            schemas => {
                lines => {
                    source_table => 'trw_lines',
                    rows         => $child_rows,
                    primary_key  => 'id',
                    field_order  => [qw(id parent_id t val)],
                    columns      => {
                        id        => { type => 'integer', write => ['insert'] },
                        parent_id => { type => 'integer' },
                        t         => { type => 'integer', ( $tenanted || $is{child_tenant} ? () : ( write => [qw(insert update)] ) ) },
                        val       => { type => 'integer', write => [qw(insert update)] },
                    },
                },
            },
        ) : () ),
        writes => {
            insert => {},
            update => {},
            delete => {},
        },
    );
    return \%doc;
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
        my $eight    = $E->eq( 't', 8 );
        my $required = Selecto::Domain->parse( orders_doc( tenant => 1, with_lines => 1 ) );
        my $shared   = Selecto::Domain->parse( orders_doc( tenant => 0, with_lines => 1 ) );
        my $engine   = sub {
            my ( $domain, %args ) = @_;
            return Selecto::Engine->new( adapter => $adapter, domain => $domain, %args );
        };

        my $plain = $engine->($required);
        my $same  = sub { $_[0] };
        my $guard = sub {
            my ( $from, $filter ) = @_;
            return sub { $_[0]->with_query_enforcement( Selecto::QueryEnforcement->capture( $required, $from->query->where($filter) ) ) };
        };

        # In Domain v3, tenanted writes require trusted engine scope (or matching
        # scope beside required predicate); predicates alone without trusted scope
        # fail closed with missing_tenant_scope.
        my %ways = (
            'nothing'                            => [ $plain, $same, 0 ],
            'the filter of the command'          => [ $plain, sub { my ($c) = @_; $c->predicate ? Selecto::Write::Command->new( operation => $c->operation, relation => $c->relation, assignments => $c->assignments, expected_count => 1, predicate => $E->all( $c->predicate, $eight ) ) : $c }, 0 ],
            'a limit that names no tenant'       => [ $plain, sub { $_[0]->with_scope_predicate( $E->gt( 'id', 0 ) ) }, 0 ],
            'a limit to several tenants'         => [ $plain, sub { $_[0]->with_scope_predicate( $E->in( 't', [ 8, 9 ] ) ) }, 0 ],
            'a limit within an or'               => [ $plain, sub { $_[0]->with_scope_predicate( $E->any( $eight, $E->eq( 'id', 1 ) ) ) }, 0 ],
            'the tenant of the engine'           => [ $engine->( $required, scope => { tenant => 8 } ), $same, 1 ],
            'engine tenant + required predicate' => [ $engine->( $required->with_required_predicate($eight), scope => { tenant => 8 } ), $same, 1 ],
            'the filter of a guarding query'     => [ $engine->($required), $guard->( $engine->( $required, scope => { tenant => 8 } ), $E->gt( 'id', 0 ) ), 0 ],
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
                'an insert' => sub { $host->execute_write( $limit->( command( 'orders', 'insert', { id => 3, val => 1 } ) ) ) },
            );
            for my $write ( sort keys %writes ) {
                # Domain v3 (below_of_other_tenant): order 1 has tenant 9's line 11, so deleting order 1 is refused.
                my $expected = !$names ? 'missing_tenant_scope'
                  : $write eq 'a delete' ? 'owned_children_prevent_delete'
                  :                        'done';
                is( $code->( $writes{$write} ), $expected, "$way: $write" );
                next if $expected eq 'done';
                is( $rows->(), 'orders:1/8/0 orders:2/9/0 lines:10/8/0 lines:11/9/0', "$way: $write changes nothing" );
            }
        }

        # Shared domain needs no tenant scope for writes.
        is( $code->( sub { $engine->($shared)->execute_write( command( 'orders', 'update', { val => 1 }, 1 ) ) } ), 'done', 'shared domain: an update succeeds without tenant' );

        # Shared parent owning a tenanted child is refused at Domain v3 load time.
        ok( !eval { Selecto::Domain->parse( orders_doc( tenant => 0, child_tenant => 1, with_lines => 1 ) ); 1 }, 'shared parent -> tenanted owned child refuses at load' );

        $drop->();
        $dbh->disconnect;
    };
}

done_testing;
