use 5.034;
use strict;
use warnings;
use Test::More;
use DBI          ();
use JSON::PP     ();
use Scalar::Util qw(blessed);
use lib 't/lib';
use Selecto;
use Selecto::Domain           ();
use Selecto::Engine           ();
use Selecto::Expression       ();
use Selecto::Write            ();
use TestPostgreSQL            ();

# Two orders of one number, one of them hidden by a limit. Lines that hang on the
# number belong to both, so a nested write through the visible order would change
# those of the hidden one. It is refused; lines that hang on the primary key are
# written. Synthetic data only.

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

my $T = JSON::PP::true;

sub contract {
    my ( $table, $fields, %o ) = @_;
    return {
        schema_version => 1, domain_version => '1', name => $table, schemas => {}, joins => {},
        source => { source_table => $table, primary_key => 'id', fields => $fields, associations => {},
            columns => { map { ( $_ => { type => $_ =~ /note|status/ ? 'string' : 'integer' } ) } @$fields },
            ( $o{tenant} ? ( tenant_field => 'tenant_id' ) : () ) },
        writes => {
            operations => { ( map { ( $_ => { enabled => $T } ) } qw(insert update delete) ), %{ $o{operations} // {} } },
            fields     => { map { ( $_ => { insertable => $T, updatable => $T } ) } @$fields },
            ( $o{tenant} ? ( scope => { tenant => { field => 'tenant_id', required => $T } } ) : () ),
            ( $o{relationships} ? ( relationships => $o{relationships} ) : () )
        }
    };
}

sub orders {
    my ( $key, $tenant ) = @_;
    my $lines = contract( 'hp_lines', [qw(id tenant_id parent note status)], tenant => $tenant );
    return contract( 'hp_orders', [qw(id tenant_id number status note)], tenant => $tenant,
        operations    => { upsert => { enabled => $T, conflict_targets => [ ['number'] ] } },
        relationships => { lines => { writable => $T, ownership => 'owned', cardinality => 'many', strategy => 'sync',
            allowed_ops => [qw(insert update delete)], delete_missing => $T, max_items => 5, parent_key => $key,
            child_key => 'parent', identity_fields => ['id'], domain => $lines,
            write => { modes => [qw(append_only full_set delta)], omission => 'delete_missing' } } } );
}

# The limits that hide order 2: the tenant, a filter of the domain and one of the host.
my %limits = (
    'a tenant' => sub { ( [ $_[0], 1 ], scope => { tenant => 7 } ) },
    'a required filter' => sub { ( [ $_[0], 0, [ [ 'status', 'open' ] ] ] ) },
    'a filter of the host' => sub { ( [ $_[0], 0 ], write_context => { required_filters => [ [ 'status', 'open' ] ] } ) },
);
# What a graph does to the lines of the visible order.
my %writes = (
    'an empty owned set' => sub { ( [], 1 ) },
    'a changed line'     => sub { ( [ [ 'update', 2, { note => 'new' } ] ] ) },
    'a removed line'     => sub { ( [ [ 'delete', 2 ] ] ) },
);
my @backends = ( [ sqlite => sub { DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } ) } ] );
push @backends, [ postgresql => sub {
    my $dbh = TestPostgreSQL->connect;
    $dbh->do($_) for 'SET client_min_messages = warning', 'SET search_path TO pg_temp';
    return $dbh;
} ] if TestPostgreSQL->configured;

sub graph {
    my ( $key, $lines, $set ) = @_;
    my $E    = 'Selecto::Expression';
    my $of   = sub { Selecto::Write::Command->new( relation => $_[0], operation => $_[1], predicate => $E->eq( 'id', $_[2] ), expected_count => 1, @_[ 3 .. $#_ ] ) };
    my $n    = 0;
    my @rows = map { my ( $operation, $id, $values ) = @$_;
        { id => 'line' . $n++, bindings => [ { from => 'order', key => $key, field => 'parent' } ],
            command => $of->( 'hp_lines', $operation, $id, ( $values ? ( assignments => $values ) : () ) ) } } @$lines;
    return Selecto::Write::Graph->new(
        nodes => [ { id => 'order', command => $of->( 'hp_orders', 'update', 1, assignments => { note => 'x' }, metadata => { returning => [$key] } ) }, @rows ],
        ( $set ? ( owned_sets => [ { parent => 'order', relationship => 'lines', nodes => [], delete_missing => 1 } ] ) : () ) );
}

for my $backend (@backends) {
    my ( $name, $connect ) = @$backend;
    my $temporary = $name eq 'postgresql' ? 'TEMPORARY ' : '';
    for my $key (qw(number id)) {
        for my $limit ( sort keys %limits ) {
            for my $write ( sort keys %writes ) {
                my $dbh = $connect->();
                my ( $own, $hidden ) = $key eq 'number' ? ( 10, 10 ) : ( 1, 2 );
                $dbh->do($_) for
                  "CREATE ${temporary}TABLE hp_orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, number INTEGER, status TEXT, note TEXT)",
                  "INSERT INTO hp_orders VALUES (1, 7, 10, 'open', 'a'), (2, 8, 10, 'done', 'b')",
                  "CREATE ${temporary}TABLE hp_lines (id INTEGER PRIMARY KEY, tenant_id INTEGER, parent INTEGER, note TEXT, status TEXT)",
                  "INSERT INTO hp_lines VALUES (1, 7, $own, 'mine', 'open'), (2, 7, $hidden, 'hidden', 'open')";
                my ( $of, %options ) = $limits{$limit}->($key);
                my $document = orders( @$of[ 0, 1 ] );
                $document->{required_filters} = $of->[2] if $of->[2];
                my $error;
                eval {
                    Selecto::Engine->new( domain => Selecto::Domain->parse($document),
                        adapter => Selecto->adapter( $name => ( dbh => $dbh ) ), %options )->execute_graph( graph( $key, $writes{$write}->() ) );
                    1;
                } or $error = $@;
                my $label = "$name: $write by $key under $limit";
                my ($line) = $dbh->selectrow_array('SELECT note FROM hp_lines WHERE id = 2');
                is( $line, 'hidden', "$label keeps the line of the hidden order" );
                is( blessed($error) && $error->details->{reason}, 'parent_key_not_the_primary_key', "$label is refused" ) or diag($error)
                  if $key eq 'number';
                ok( $error, "$label is refused" ) if $key eq 'id' && $write ne 'an empty owned set';
                $dbh->disconnect;
            }
        }
    }
}
done_testing;
