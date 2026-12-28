use 5.034;
use strict;
use warnings;
use Test::More;
use Scalar::Util qw(blessed);
use lib 't/lib';
use Selecto::Domain ();
use Selecto::Engine ();
use Selecto::Expression ();
use Selecto::PostgreSQL ();
use Selecto::Write ();
use TestPostgreSQL ();

# A write whose data rules lock the table answers a lock that it cannot get
# with the library's error, as it does for its other statements.
plan skip_all => 'set SELECTO_PERL_TEST_POSTGRES_URL to run PostgreSQL integration tests'
  unless TestPostgreSQL->configured;

my $table = "rule_lock_$$";
my $other = TestPostgreSQL->connect;
$other->do("CREATE TABLE $table (id serial PRIMARY KEY, quantity numeric)");
$other->do("INSERT INTO $table (quantity) VALUES (1)");

my $domain = Selecto::Domain->parse( {
    schema_version => 3,
    name => 'Locked',
    source => {
        source_table => $table,
        rows => 'shared',
        primary_key => 'id',
        field_order => [qw(id quantity)],
        columns => {
            id => {
                type => 'integer',
            },
            quantity => {
                type => 'decimal',
                write => ['insert', 'update'],
            },
        },
        rules => { schema => 'selecto.data_rules.v1', normalizers => {},
        definitions => { positive => { version => 1, test => { op => 'number.gt', bound => '0' } } },
        bindings => { quantity => { subject => { scope => 'candidate', path => ['quantity'] }, rule => { id => 'positive', version => 1 } } } },
    },
    writes => {
        insert => {},
        update => {},
    },
} );
my %commands = (
    insert => Selecto::Write::Command->new( operation => 'insert', relation => $table, assignments => { quantity => 2 } ),
    update => Selecto::Write::Command->new( operation => 'update', relation => $table, assignments => { quantity => 3 },
        predicate => Selecto::Expression->eq( id => 1 ), expected_count => 1 ),
);
my %limits = ( lock_timeout => [ '55P03', 'SET lock_timeout = 100' ], statement_timeout => [ '57014', 'SET statement_timeout = 100' ] );

for my $limit ( sort keys %limits ) {
    my ( $state, $set ) = @{ $limits{$limit} };
    for my $raise ( 1, 0 ) {
        my $dbh = TestPostgreSQL->connect;
        $dbh->do($set);
        $dbh->{RaiseError} = $raise;
        my $engine = Selecto::Engine->new( domain => $domain, adapter => Selecto::PostgreSQL->new( dbh => $dbh ) );
        for my $operation ( sort keys %commands ) {
            my $label = "$limit, $operation" . ( $raise ? '' : ', a handle that does not raise' );
            $other->begin_work;
            $other->do("LOCK TABLE $table IN ACCESS EXCLUSIVE MODE");
            my $error = eval { $engine->execute_write( $commands{$operation} ); 1 } ? undef : $@;
            $other->rollback;
            ok blessed($error) && $error->isa('Selecto::Error'), "$label: the library's error" or diag $error // 'none';
            next unless blessed($error) && $error->isa('Selecto::Error');
            is $error->code, 'query_error', 'with its code' or diag $error->message;
            is $error->details->{sqlstate}, $state, 'and the state of the database';
            ok eval { $engine->execute_write( $commands{$operation} ); 1 }, 'the connection is usable afterwards' or diag $@;
        }

        # The lock alone, as the read of a collection's stored rows takes it.
        $other->begin_work;
        $other->do("LOCK TABLE $table IN ACCESS EXCLUSIVE MODE");
        $dbh->begin_work;
        my $error = eval { $engine->adapter->rule_lock_relation($table); 1 } ? undef : $@;
        $dbh->rollback;
        $other->rollback;
        ok( ( blessed($error) && $error->isa('Selecto::Error') && $error->details->{sqlstate} // '' ) eq $state, "$limit: the lock alone" )
          or diag $error // 'none';
        $dbh->disconnect;
    }
}
$other->do("DROP TABLE $table");
$other->disconnect;
done_testing;
