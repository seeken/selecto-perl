use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Domain     ();
use Selecto::Engine     ();
use Selecto::Expression ();
use Selecto::Write      ();

# A reference to a row that does not exist is refused, also where no tenant is
# involved: a table that all tenants share, and a domain without tenants.
plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };
my $E    = 'Selecto::Expression';
my $MISS = 'cardinality_mismatch';

sub relation {
    my ( $table, $rows, $key, @fields ) = @_;
    my %cols;
    for my $f ( 'id', @fields ) {
        my %col = ( type => 'integer' );
        if ( $f eq 'id' ) {
            $col{write} = ['insert'];
        }
        elsif ( $f ne 'tenant_id' && $f ne 'order_id' ) {
            $col{write} = ['insert', 'update'];
        }
        $col{refers_to} = 'colours' if $key && $f eq 'colour_id';
        $cols{$f} = \%col;
    }
    return {
        source_table => $table,
        primary_key => 'id',
        field_order => [ 'id', @fields ],
        rows => $rows,
        columns => \%cols,
        ( $key ? () : (
            associations => {
                colour => { to => 'colours', on => { colour_id => 'id' }, join => 'left', cardinality => 'one' },
            },
        ) ),
    };
}

sub domain {
    my ( $tenant, $key ) = @_;
    my @tenant = $tenant ? ('tenant_id') : ();
    my $source = relation( 'orders', ( $tenant ? { tenant => 'tenant_id' } : 'shared' ), $key, @tenant, 'colour_id', 'size' );
    $source->{associations}{lines} = {
        to => 'lines',
        on => { id => 'order_id' },
        join => 'left',
        cardinality => 'many',
        owned => JSON::PP::true,
        write => [qw(insert update)],
    };
    return {
        schema_version => 3,
        name => 'Orders',
        source => $source,
        schemas => {
            colours => {
                source_table => 'colours',
                primary_key => 'id',
                rows => 'shared',
                field_order => ['id'],
                columns => { id => { type => 'integer' } },
            },
            lines => relation( 'lines', ( $tenant ? 'owned' : 'shared' ), $key, qw(order_id colour_id) ),
        },
        writes => {
            insert => {},
            update => {
                bulk => JSON::PP::true,
            },
        },
    };
}

sub code_of {
    my ($code) = @_;
    return 'stored' if eval { $code->(); 1 };
    return blessed($@) && $@->can('code') ? $@->code : "died: $@";
}

for my $case ( [ 'a shared table', 1, 1 ], [ 'a key without tenants', 0, 1 ], [ 'an association without tenants', 0, 0 ] ) {
    my ( $name, $tenant, $key ) = @$case;
    my $domain = Selecto::Domain->parse( domain( $tenant, $key ) );
    my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } );
    $dbh->do($_) for 'CREATE TABLE colours (id INTEGER PRIMARY KEY)', 'INSERT INTO colours VALUES (1)',
      'CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, colour_id INTEGER, size INTEGER)',
      'CREATE TABLE lines (id INTEGER PRIMARY KEY, order_id INTEGER, colour_id INTEGER)',
      'INSERT INTO orders VALUES (10, 7, 1, 1), (11, 7, NULL, 1)', 'INSERT INTO lines VALUES (100, 10, 1)';
    my $engine = Selecto::Engine->new( domain => $domain, adapter => Selecto->adapter( sqlite => dbh => $dbh ),
        ( $tenant ? ( scope => { tenant => 7 } ) : () ) );
    my %row    = $tenant ? ( tenant_id => 7 ) : ();
    my $insert = sub { Selecto::Write::Command->new( operation => 'insert', relation => 'orders', assignments => { %row, @_ }, expected_count => 1 ) };
    my $update = sub {
        my ( $ids, $set, $count ) = @_;
        return Selecto::Write::Command->new( operation => 'update', relation => 'orders', assignments => $set,
            predicate => $E->in( 'id', $ids ), ( $count ? ( expected_count => $count ) : () ) );
    };
    my $child = sub {
        my ( $operation, $id, $colour ) = @_;
        return Selecto::Write::Graph->new( nodes => [
            { id => 'order', command => $update->( [10], { size => 6 }, 1 ) },
            { id => 'line', bindings => [ { field => 'order_id', from => 'order', key => 'id' } ],
              command => Selecto::Write::Command->new( operation => $operation, relation => 'lines', expected_count => 1,
                assignments => { ( $operation eq 'insert' ? ( id => $id ) : () ), colour_id => $colour },
                ( $operation eq 'update' ? ( predicate => $E->eq( 'id', $id ) ) : () ) ) } ] );
    };
    my $state = sub { return $dbh->selectall_arrayref('SELECT id, colour_id, size FROM orders UNION ALL SELECT id, colour_id, order_id FROM lines ORDER BY 1') };

    for my $write (
        [ 'a new row',      sub { $engine->execute_write( $insert->( id => 30, colour_id => $_[0] ) ) } ],
        [ 'a changed row',  sub { $engine->execute_write( $update->( [10], { colour_id => $_[0] }, 1 ) ) } ],
        [ 'several rows',   sub { $engine->execute_write( $update->( [ 10, 11 ], { colour_id => $_[0] }, 2 ) ) } ],
        [ 'a batch',        sub { $engine->execute_batch( Selecto::Write::Batch->new( $update->( [10], { size => 5 }, 1 ), $insert->( id => 31, colour_id => $_[0] ) ) ) } ],
        [ 'a new child',     sub { $engine->execute_graph( $child->( insert => 101, $_[0] ) ) } ],
        [ 'a changed child', sub { $engine->execute_graph( $child->( update => 100, $_[0] ) ) } ],
      )
    {
        my ( $what, $run ) = @$write;
        my $before = $state->();
        is code_of( sub { $run->(9) } ), $MISS, "$name: $what with a missing row";
        is_deeply $state->(), $before, '... changes nothing';
        is code_of( sub { $run->(1) } ), 'stored', "$name: $what with a row that exists";
    }
    is code_of( sub { $engine->execute_write( $update->( [10], { colour_id => undef }, 1 ) ) } ), 'stored', "$name: null names no row";
}

done_testing;
