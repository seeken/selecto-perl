use 5.034;
use strict;
use warnings;
use Test::More;
use DBI          ();
use JSON::PP     ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Domain     ();
use Selecto::Engine     ();
use Selecto::Expression ();
use Selecto::Write      ();

# The condition of an association is checked on the line that the write stored, also
# where two tenants use one id. Synthetic data only.

my $dsn = $ENV{SELECTO_TEST_PG_DSN} or plan skip_all => 'SELECTO_TEST_PG_DSN is not set';
my $db = DBI->connect( $dsn, $ENV{PGUSER} // '', $ENV{PGPASSWORD} // '', { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
my $T  = JSON::PP::true;
my $E  = 'Selecto::Expression';

sub relation {
    my ( $table, $associations, @more ) = @_;
    my %columns = ( id => 'integer', tenant_id => 'integer', kind => 'string', @more );
    return { source_table => $table, primary_key => 'id', tenant_field => 'tenant_id', fields => [ sort keys %columns ],
        columns => { map { ( $_ => { type => $columns{$_} } ) } keys %columns }, associations => $associations };
}

sub writes {
    my (@fields) = @_;
    return ( scope => { tenant => { field => 'tenant_id', required => $T } },
        operations => { map { ( $_ => { enabled => $T } ) } qw(insert update delete) },
        fields     => { map { ( $_ => { insertable => $T, updatable => $T } ) } @fields } );
}

sub engine {
    my (@conditions) = @_;
    my @line = ( 'gat_lines', {}, order_id => 'integer', qty => 'integer' );
    my $domain = Selecto::Domain->parse( {
        schema_version => 1, name => 'orders', joins => {}, schemas => { lines => relation(@line) },
        source => relation( 'gat_orders', { items => { queryable => 'lines', owner_key => 'id', related_key => 'order_id',
            cardinality => 'many', conditions => \@conditions } }, min_qty => 'integer' ),
        writes => { writes(qw(kind min_qty)), relationships => { items => {
            writable => $T, ownership => 'owned', cardinality => 'many', table => 'gat_lines', parent_key => 'id', child_key => 'order_id',
            identity_fields => ['id'], allowed_ops => [qw(insert update delete)],
            domain => { schema_version => 1, name => 'items', joins => {}, schemas => {}, source => relation(@line), writes => { writes(qw(id kind qty)) } } } } },
    } );
    return Selecto::Engine->new( domain => $domain, adapter => Selecto->adapter( postgresql => ( dbh => $db ) ), scope => { tenant => 7 } );
}

sub line {
    my ( $operation, $id, %set ) = @_;
    return Selecto::Write::Graph->new( nodes => [
        { id => 'order', reference_only => 1, command => Selecto::Write::Command->new( operation => 'update', relation => 'gat_orders',
            assignments => {}, predicate => $E->eq( id => 1 ), expected_count => 1, metadata => { returning => ['id'] } ) },
        { id => 'line', bindings => [ { field => 'order_id', from => 'order', key => 'id' } ], command => Selecto::Write::Command->new(
            operation => $operation, relation => 'gat_lines', assignments => { ( $operation eq 'insert' ? ( id => $id ) : () ), %set },
            expected_count => 1, ( $operation eq 'insert' ? () : ( predicate => $E->eq( id => $id ) ) ), metadata => { returning => ['id'] } ) } ] );
}

my $clear = sub { $db->do("DROP TABLE IF EXISTS $_") for qw(gat_lines gat_orders) };
$clear->();
$db->do($_) for
  'CREATE TABLE gat_orders (id integer, tenant_id integer, kind varchar(9), min_qty integer, PRIMARY KEY (tenant_id, id))',
  'CREATE TABLE gat_lines (id integer, tenant_id integer, order_id integer, kind varchar(9), qty integer, PRIMARY KEY (tenant_id, id))';

my $least = { left => 'min_qty', op => 'lte', right => 'qty' };
my $kind  = { left => 'kind',    op => 'eq',  right => 'kind' };
for my $case (
    [ 'too few are refused',     'cardinality_mismatch', $least, update => 10, qty  => 3 ],
    [ 'enough are stored',       'stored',               $least, update => 10, qty  => 6 ],
    [ 'another kind is refused', 'cardinality_mismatch', $kind,  update => 10, kind => 'b' ],
    [ 'the kind is stored',      'stored',               $kind,  update => 10, kind => 'a' ],
    [ 'a new line of too few',   'cardinality_mismatch', $least, insert => 11, kind => 'a', qty => 3 ],
    [ 'a new line of enough',    'stored',               $least, insert => 11, kind => 'a', qty => 6 ],
  )
{
    my ( $name, $want, $condition, $operation, $id, %set ) = @$case;
    my @other = ( [ 'no rows of tenant 8' ], [ 'lines of tenant 8 that fit', 'b', 700 ], [ 'lines of tenant 8 with too few', 'c', 1 ] );
    for my $other (@other) {
        my ( $beside, @values ) = @$other;
        for my $first ( @values ? ( 0, 1 ) : 0 ) {
            $db->do("DELETE FROM $_") for qw(gat_lines gat_orders);
            my @rows = ( [ 7, 1, 'a', 5, 'a', 8 ], @values ? [ 8, 2, 'b', 1, @values ] : () );
            for my $row ( $first ? reverse @rows : @rows ) {
                my ( $tenant, $order, $order_kind, $min, $line_kind, $qty ) = @$row;
                $db->do( 'INSERT INTO gat_orders VALUES (?,?,?,?)', undef, $order, $tenant, $order_kind, $min );
                $db->do( 'INSERT INTO gat_lines VALUES (?,?,?,?,?)', undef, $_, $tenant, $order, $line_kind, $qty )
                  for $tenant == 7 ? 10 : ( 10, 11 );
            }
            my $stored = sub { $db->selectall_arrayref('SELECT * FROM gat_lines ORDER BY tenant_id, id') };
            my $before = $stored->();
            my $code = eval { engine($condition)->execute_graph( line( $operation, $id, %set ) ); 'stored' }
              // ( blessed($@) && $@->isa('Selecto::Error') ? $@->code : "died: $@" );
            is $code, $want, "$name, beside $beside" . ( $first ? ', stored first' : '' );
            my $after = $stored->();
            is_deeply $after, $before, 'nothing is stored' if $want ne 'stored';
            is_deeply [ grep { $_->[1] == 8 } @$after ], [ grep { $_->[1] == 8 } @$before ], 'tenant 8 keeps its lines';
        }
    }
}
$clear->();
done_testing;
