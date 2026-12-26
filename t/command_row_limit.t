use 5.034;
use strict;
use warnings;
use Test::More;
use DBI          ();
use JSON::PP     ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Expression ();
use Selecto::Write      ();

# An update or a delete changes one row unless its operation says more. That holds for a
# Selecto::Write::Command as for the builder, in every way to run one.

plan skip_all => 'DBD::SQLite is not installed'
  unless eval { require DBD::SQLite; 1 };

my $E = 'Selecto::Expression';

sub engine {
    my (%limit) = @_;
    my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
        { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
    $dbh->do('CREATE TABLE jobs (id INTEGER PRIMARY KEY, tenant_id INTEGER, state TEXT)');
    $dbh->do("INSERT INTO jobs VALUES (1, 7, 'open'), (2, 8, 'open'), (3, 7, 'open')");
    my $operation = { enabled => JSON::PP::true, %limit };
    my $domain    = Selecto::Domain->parse(
        {
            name           => 'jobs',
            schema_version => 1,
            source         => {
                source_table => 'jobs',
                primary_key  => 'id',
                tenant_field => 'tenant_id',
                fields       => [qw(id tenant_id state)],
                columns      => {
                    id        => { type => 'integer' },
                    tenant_id => { type => 'integer' },
                    state     => { type => 'string' }
                },
                associations => {}
            },
            schemas => {},
            joins   => {},
            writes  => {
                operations => { update => $operation, delete => $operation },
                fields     => { state => { updatable => JSON::PP::true } },
                scope      => { tenant => { field => 'tenant_id', required => JSON::PP::true } }
            }
        }
    );
    my $engine = Selecto::Engine->new(
        domain  => $domain,
        adapter => Selecto->adapter( 'sqlite', dbh => $dbh )
    )->with_tenant(7);
    return ( $engine, $dbh );
}

sub command {
    my ( $operation, $count, $filter ) = @_;
    return Selecto::Write::Command->new(
        operation => $operation,
        relation  => 'jobs',
        ( $operation eq 'update' ? ( assignments => { state => 'done' } ) : () ),
        predicate      => $filter // $E->eq( state => 'open' ),
        expected_count => $count
    );
}

my %RUN = (
    execute_write => sub { $_[0]->execute_write( $_[1] ) },
    preview_write => sub { $_[0]->preview_write( $_[1] ) },
    execute_batch => sub { $_[0]->execute_batch( Selecto::Write::Batch->new( $_[1] ) ) },
    execute_graph => sub {
        $_[0]->execute_graph( Selecto::Write::Graph->new( nodes => [ { id => 'root', command => $_[1] } ] ) );
    },
    transaction => sub {
        my ( $engine, $command ) = @_;
        $engine->transaction( sub { $engine->execute_write($command) } );
    }
);

sub outcome {
    my ( $limit, $way, $command ) = @_;
    my ( $engine, $dbh ) = engine(%$limit);
    my $done = eval { $RUN{$way}->( $engine, $command ); 1 };
    my $error = $@;
    my $rows = join ' ', map { join '/', @$_ } @{ $dbh->selectall_arrayref('SELECT * FROM jobs ORDER BY id') };
    return ( $done ? 'done' : blessed($error) ? $error->code : "died: $error", $rows );
}

my $UNCHANGED = '1/7/open 2/8/open 3/7/open';
for my $limit ( {}, { bulk => JSON::PP::false }, { expected_cardinality => [ 'exactly', 1 ] } ) {
    my $label = JSON::PP->new->canonical->encode($limit);
    for my $way ( sort keys %RUN ) {
        for my $case ( [ update => undef ], [ update => 2 ], [ delete => undef ], [ delete => 2 ] ) {
            my ( $code, $rows ) = outcome( $limit, $way, command(@$case) );
            my $name = "$label $way $case->[0], count " . ( $case->[1] // 'undef' );
            is( $code, 'expected_cardinality_policy_violation', $name );
            is( $rows, $UNCHANGED,                              "$name: nothing is stored" );
        }
    }
}
is( eval { engine( bulk => 'yes' ); 1 } ? 'loads' : $@->code, 'invalid_expected_cardinality', 'bulk is true or false' );

for my $way ( grep { $_ ne 'preview_write' } sort keys %RUN ) {
    my ( $code, $rows ) = outcome( {}, $way, command( 'update', 1, $E->eq( id => 1 ) ) );
    is( "$code $rows", 'done 1/7/done 2/8/open 3/7/open', "$way: one row" );
    next if $way eq 'execute_graph';
    for my $count ( 2, undef ) {
        ( $code, $rows ) = outcome( { bulk => JSON::PP::true }, $way, command( 'update', $count ) );
        is( "$code $rows", 'done 1/7/done 2/8/open 3/7/done',
            "$way: both rows of the tenant with bulk, count " . ( $count // 'undef' ) );
    }
}

done_testing;
