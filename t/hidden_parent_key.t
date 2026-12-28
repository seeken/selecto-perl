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
# those of the hidden one. In Domain v3, owned associations whose key is not the
# parent primary key are refused at domain load time; lines that hang on the
# primary key are governed cleanly.

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

my $T = JSON::PP::true;

sub orders {
    my ( $key, $tenant ) = @_;
    my %order_cols = (
        id        => { type => 'integer', write => ['insert'] },
        tenant_id => { type => 'integer', ( $tenant ? () : ( write => [qw(insert update)] ) ) },
        number    => { type => 'integer', write => [qw(insert update)] },
        status    => { type => 'string',  write => [qw(insert update)] },
        note      => { type => 'string',  write => [qw(insert update)] },
    );
    my %line_cols = (
        id        => { type => 'integer', write => ['insert'] },
        tenant_id => { type => 'integer', ( $tenant ? () : ( write => [qw(insert update)] ) ) },
        parent    => { type => 'integer' },
        note      => { type => 'string',  write => [qw(insert update)] },
        status    => { type => 'string',  write => [qw(insert update)] },
    );
    return {
        schema_version => 3,
        domain_version => '1',
        name           => 'hp_orders',
        source         => {
            source_table => 'hp_orders',
            primary_key  => 'id',
            rows         => ( $tenant ? { tenant => 'tenant_id' } : 'shared' ),
            field_order  => [qw(id tenant_id number status note)],
            columns      => \%order_cols,
            associations => {
                lines => {
                    to          => 'lines',
                    on          => { $key => 'parent' },
                    join        => 'left',
                    cardinality => 'many',
                    owned       => $T,
                    write       => [qw(insert update delete)],
                    left_out    => 'delete',
                },
            },
        },
        schemas => {
            lines => {
                source_table => 'hp_lines',
                primary_key  => 'id',
                rows         => ( $tenant ? { tenant => 'tenant_id' } : 'shared' ),
                field_order  => [qw(id tenant_id parent note status)],
                columns      => \%line_cols,
            },
        },
        writes => {
            insert => {},
            update => {},
            delete => {},
            upsert => { conflict_targets => [ $tenant ? [qw(tenant_id number)] : ['number'] ] },
        },
    };
}

# The limits that hide order 2: the tenant, a filter of the domain and one of the host.
my %limits = (
    'a tenant'             => sub { ( [ $_[0], 1 ], scope => { tenant => 7 } ) },
    'a required filter'    => sub { ( [ $_[0], 0, [ [ 'eq', 'status', 'open' ] ] ] ) },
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
                is( blessed($error) && $error->code, 'invalid_domain', "$label is refused at domain parse time" ) or diag($error)
                  if $key eq 'number';
                ok( $error, "$label is refused" ) if $key eq 'id' && $write ne 'an empty owned set';
                $dbh->disconnect;
            }
        }
    }
}
done_testing;
