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
use Selecto::Query            ();
use Selecto::QueryEnforcement ();
use Selecto::Write            ();
use Selecto::Write::Operation ();

# A write takes only the filter of its guarding query. A query whose parts read
# two tenants cannot be read, and guards no write either.
my $E = 'Selecto::Expression';

sub document {
    my ( $name, $table, $tenant ) = @_;
    my %types = ( id => 'integer', name => 'string', ( $tenant ? ( tenant_id => 'integer' ) : () ) );
    return {
        schema_version => 1,
        name           => $name,
        source         => {
            source_table => $table,
            primary_key  => 'id',
            fields       => [ sort keys %types ],
            columns      => { map { $_ => { type => $types{$_} } } keys %types },
            associations => {},
            ( $tenant ? ( tenant_field => 'tenant_id' ) : () ),
        },
        schemas => {},
        joins   => {},
        writes  => {
            operations => { update => { enabled => JSON::PP::true }, delete => { enabled => JSON::PP::true } },
            fields     => { name => { updatable => JSON::PP::true } },
        },
    };
}
my $labels = document( 'Labels', 'gqt_labels' );
my $orders = Selecto::Domain->parse( document( 'Orders', 'gqt_orders', 1 ) );

my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } );
$dbh->do('CREATE TABLE gqt_labels (id INTEGER PRIMARY KEY, name TEXT)');
$dbh->do('CREATE TABLE gqt_orders (id INTEGER PRIMARY KEY, name TEXT, tenant_id INTEGER)');
my $engine = Selecto::Engine->new( domain => Selecto::Domain->parse($labels), adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ) );


# $query on label 1, with a member for each of the tenants.
sub with_members {
    my ( $query, @tenants ) = @_;
    my $number = 0;
    $query = $query->where( $E->eq( id => 1 ) );
    $query = $query->with_cte( 'member_' . $number++, $orders->with_required_predicate( $E->eq( tenant_id => $_ ) ),
        Selecto::Query->new->select('id'), columns => ['id'] ) for @tenants;
    return $query;
}

my %ways = (
    command => sub {
        my ( $operation, $query ) = @_;
        my $command = Selecto::Write::Command->new( operation => $operation, relation => 'gqt_labels',
            assignments => $operation eq 'update' ? { name => 'new' } : {}, predicate => $E->eq( id => 1 ), expected_count => 1 );
        $engine->execute_write( $engine->enforce_query( $command, $query ) );
    },
    portable => sub {
        my ( $operation, $query ) = @_;
        my $write = Selecto::Write::Operation->new($labels);
        $write = $operation eq 'update' ? $write->update( { name => 'new' } ) : $write->delete;
        $write = $write->filters( [ [ id => 1 ] ] )->enforce_query( $engine, $query );
        $engine->execute_write( $write->compile( storage_backend => 'sqlite' )->{command} );
    },
);

my @cases = (
    [ 'no member',                       [],         undef ],
    [ 'a member of one tenant',          [10],       undef ],
    [ 'two members of one tenant',       [ 10, 10 ], undef ],
    [ 'members of two tenants',          [ 10, 20 ], 'mixed_tenant_scopes' ],
);
for my $way ( sort keys %ways ) {
    for my $operation (qw(update delete)) {
        for my $case (@cases) {
            my ( $name, $tenants, $code ) = @$case;
            my $query = with_members( $engine->query, @$tenants );
            $dbh->do('DELETE FROM gqt_labels');
            $dbh->do(q{INSERT INTO gqt_labels VALUES (1, 'old'), (2, 'old')});
            my $got = eval { $ways{$way}->( $operation, $query ); 1 } ? undef : blessed($@) && $@->isa('Selecto::Error') ? $@->code : "died: $@";
            is $got, $code, "$way $operation, $name";
            my $stored = join ' ', map { "@$_" } @{ $dbh->selectall_arrayref('SELECT id, name FROM gqt_labels ORDER BY id') };
            is $stored, $code ? '1 old 2 old' : $operation eq 'update' ? '1 new 2 old' : '2 old', "$way $operation, $name: stored";
        }
    }
}

# A query without an engine is read by the adapter of the write.
my $loose = with_members( Selecto::Query->new, 10, 20 );
ok !eval { $ways{command}->( update => $loose ); 1 }, 'a query without an engine: refused';
is $@->code, 'mixed_tenant_scopes', 'with the same error';

done_testing;
