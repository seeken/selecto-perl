use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use Selecto;
use Selecto::API::EngineHandler;
plan skip_all => 'SQLite unavailable'
  unless eval { require DBI; require DBD::SQLite; 1 };

# require_filter asks for a filter from the caller. What the host adds, the
# tenant, the scope and the domain's required filters, does not count.
my $E   = 'Selecto::Expression';
my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
    { RaiseError => 1, PrintError => 0 } );
$dbh->do('CREATE TABLE orders (id INTEGER PRIMARY KEY, org_id INTEGER, state TEXT, note TEXT, code TEXT)');

sub reset_rows {
    $dbh->do('DELETE FROM orders');
    $dbh->do(q{INSERT INTO orders VALUES
        (1,7,'open','a',NULL),(2,7,'open','b',NULL),(3,7,'done','c',NULL),(4,8,'open','d',NULL)});
}

sub notes {
    join ',', map { "$_->[0]$_->[1]" }
      @{ $dbh->selectall_arrayref('SELECT id, note FROM orders ORDER BY id') };
}

sub raw {
    my (%with) = @_;
    my $tenant = delete( $with{tenant} ) // 1;
    my %flag   = map { ( $_ => { enabled => JSON::PP::true, bulk => JSON::PP::true, require_filter => JSON::PP::true,
                expected_cardinality => 'many' } ) } qw(update delete);
    return {
        name   => 'orders',
        source => {
            source_table => 'orders',
            primary_key  => 'id',
            fields       => [qw(id org_id state note code)],
            columns      => {
                id     => { type => 'integer' },
                org_id => { type => 'integer' },
                map { ( $_ => { type => 'string' } ) } qw(state note code)
            },
            associations => {},
            ( $tenant ? ( tenant_field => 'org_id' ) : () )
        },
        schemas => {},
        writes  => {
            operations => \%flag,
            fields     => {
                note => { updatable => JSON::PP::true },
                code => { updatable => JSON::PP::true, write_once => JSON::PP::true }
            },
            ( $tenant
                ? ( scope => { tenant => { field => 'org_id',
                            satisfied_by => ['trusted_context'], required => JSON::PP::true } } )
                : () )
        },
        %with
    };
}

sub engine {
    my (%with) = @_;
    my $tenant = $with{tenant} // 1;
    return Selecto::Engine->new(
        domain  => Selecto::Domain->parse( raw(%with) ),
        adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ),
        ( $tenant ? ( scope => { tenant => 7 } ) : () )
    );
}

sub command {
    my (%with) = @_;
    return Selecto::Write::Command->new(
        operation   => 'update',
        relation    => 'orders',
        assignments => { note => 'x' },
        metadata    => { expected_cardinality => 'many' },
        expected_count => undef,
        %with
    );
}

sub refused {
    my ( $code, $label, $with ) = @_;
    reset_rows();
    my $before = notes();
    my $ok     = eval { $code->(); 1 };
    my $error  = $@;
    is $ok ? 'answered: ' . notes() : ref($error) ? $error->code : $error,
      $with // 'missing_predicate', $label;
    is notes(), $before, "$label: no row is changed";
}

sub written {
    my ( $code, $rows, $label ) = @_;
    reset_rows();
    eval { $code->(); 1 } or diag "$label: " . ( ref $@ ? $@->code . ' ' . $@->message : $@ );
    is notes(), $rows, $label;
}

my @required = ( required_filters => [ [ 'state', 'open' ] ] );
my $one      = $E->eq( 'id', 1 );

for my $case (
    [ 'a tenant',                      {} ],
    [ 'required filters',              { tenant => 0, @required } ],
    [ 'a tenant and required filters', {@required} ],
    [ 'nothing',                       { tenant => 0 } ],
  )
{
    my ( $name, $with ) = @$case;
    my $engine = engine(%$with);
    refused( sub { $engine->execute_write( command() ) }, "$name: an update without a filter" );
    refused(
        sub {
            $engine->execute_write(
                command( operation => 'delete', assignments => {} ) );
        },
        "$name: a delete without a filter"
    );
    refused(
        sub { $engine->execute_write( command( predicate => $E->all( [] ) ) ) },
        "$name: an empty filter"
    );
    refused(
        sub { $engine->execute_write( command( scope_predicate => $E->eq( 'state', 'open' ) ) ) },
        "$name: a scope of the host"
    );
    refused(
        sub { $engine->execute_write( command( assignments => { code => 'k' } ) ) },
        "$name: a write-once field"
    );
    written( sub { $engine->execute_write( command( predicate => $one ) ) },
        '1x,2b,3c,4d', "$name: the caller's filter" );
}

for my $case (
    [ 'a tenant',         {} ],
    [ 'required filters', {@required} ],
  )
{
    my ( $name, $with ) = @$case;
    my $engine = engine(%$with);
    refused(
        sub { $engine->execute_write( $engine->enforce_query( command(), $engine->query ) ) },
        "$name: a guarding query without a filter"
    ) if $with->{required_filters};
    written(
        sub {
            $engine->execute_write(
                $engine->enforce_query( command(), $engine->query->where($one) ) );
        },
        '1x,2b,3c,4d',
        "$name: the filter of a guarding query"
    );
}

# The write route.
my $engine = engine(@required);
my $route  = sub {
    my @filters = @_;
    $engine->execute_write(
        Selecto::API::EngineHandler->new->write_command(
            $engine,
            {
                operation            => 'update',
                assignments          => { note => 'x' },
                filters              => \@filters
            }
        )
    );
};
refused( sub { $route->() }, 'the write route without a filter', 'invalid_api_write' );
written( sub { $route->( { field => 'id', op => 'eq', value => 1 } ) },
    '1x,2b,3c,4d', 'the write route with a filter' );

# A portable command, prepared before an engine runs it.
my $portable = sub {
    my @filters = @_;
    my $operation = Selecto::Write::Operation->new( raw(@required) )
      ->update( { note => 'x' } )->expected_cardinality('many');
    $operation = $operation->filter($_) for @filters;
    return $operation->compile( context => { tenant_id => 7 } );
};
refused( sub { $portable->() }, 'a portable write without a filter' );
is eval { $portable->( [ 'id', 1 ] ); 1 } ? '' : ref($@) ? $@->code . ' ' . $@->message : "$@", '',
  'a portable write with a filter';

# Without the flag a write is held to its limits only, as before.
my $free = raw();
delete $free->{writes}{operations}{$_}{require_filter} for qw(update delete);
written(
    sub {
        Selecto::Engine->new(
            domain  => Selecto::Domain->parse($free),
            adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ),
            scope   => { tenant => 7 }
        )->execute_write( command() );
    },
    '1x,2x,3x,4d',
    'without require_filter the tenant is limit enough'
);

done_testing;
