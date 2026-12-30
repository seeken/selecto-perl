use strict;
use warnings;
use Test::More;
use DBI;
use JSON::PP     ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Domain     ();
use Selecto::Engine     ();
use Selecto::Expression ();
use Selecto::Write      ();
use Selecto::Write::Context ();

# A tenant that the host names without a value, as after a failed lookup, is
# refused. An engine has no tenant only where the key is left out.
plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };
my $yes = JSON::PP::true;
my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } );
$dbh->do('CREATE TABLE items (id INTEGER PRIMARY KEY, tenant_id INTEGER, note TEXT)');
$dbh->do(q{INSERT INTO items VALUES (1, 8, 'a'), (2, 9, 'b')});
my $domain = Selecto::Domain->parse( {
    schema_version => 3,
    name => 'Items',
    source => {
        source_table => 'items',
        primary_key => 'id',
        rows => { tenant => 'tenant_id' },
        field_order => [qw(id tenant_id note)],
        columns => {
            id => {
                type => 'integer',
            },
            tenant_id => {
                type => 'integer',
            },
            note => {
                type => 'string',
            },
        },
    },
    writes => {
        update => {},
    },
} );
my $engine = sub { Selecto::Engine->new( adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ), domain => $domain, @_ ) };
my $read   = sub {
    my ($on) = @_;
    my $rows = eval { $on->all( $on->query->select('id')->order_by('id') )->{rows} };
    return $rows ? join( ' ', map { $_->[0] } @$rows ) : blessed($@) ? $@->code : $@;
};

# name => [the error, the key that the message names, what the host writes]
my $none = undef;
my %REFUSED = (
    'scope'                           => [ 'invalid_tenant_scope',   'tenant',           sub { $engine->( scope => { tenant => $none } ) } ],
    'with_scope'                      => [ 'invalid_tenant_scope',   'tenant',           sub { $engine->()->with_scope( tenant => $none ) } ],
    'write_context'                   => [ 'invalid_write_context',  'tenant_id',        sub { $engine->( write_context => { tenant_id => $none } ) } ],
    'write_context as pairs'          => [ 'invalid_write_context',  'tenant_id',        sub { $engine->( write_context => [ [ 'tenant_id', $none ] ] ) } ],
    'write_context, tenant'           => [ 'invalid_write_context',  'tenant',           sub { $engine->( write_context => { tenant => $none } ) } ],
    'write_context, the tenant\'s id' => [ 'invalid_write_context',  'tenant_id',        sub { $engine->( write_context => { tenant => { id => $none } } ) } ],
    'with_write_context'              => [ 'invalid_write_context',  'tenant_id',        sub { $engine->()->with_write_context( { tenant_id => $none } ) } ],
    'with_write_context, bound'       => [ 'invalid_write_context',  'tenant_id',        sub { $engine->( scope => { tenant => 8 } )->with_write_context( { tenant_id => $none } ) } ],
    'with_read_context'               => [ 'invalid_tenant_context', 'tenant_id',        sub { $engine->()->with_read_context( { tenant_id => $none } ) } ],
    'with_read_context, id'           => [ 'invalid_tenant_context', 'id',               sub { $engine->()->with_read_context( { id => $none } ) } ],
    'with_read_context, no context'   => [ 'invalid_tenant_context', 'the tenant of a read context', sub { $engine->()->with_read_context($none) } ],
    'resolve'                         => [ 'invalid_write_context',  'tenant_id',        sub { Selecto::Write::Context->resolve( {}, { tenant_id => $none } ) } ],
    'resolve, context'                => [ 'invalid_write_context',  'tenant_id',        sub { Selecto::Write::Context->resolve( {}, { context => { tenant_id => $none } } ) } ],
    'resolve, the tenant\'s id'      => [ 'invalid_write_context',  'tenant_id',        sub { Selecto::Write::Context->resolve( {}, { tenant => { id => $none } } ) } ],
    'resolve, a snapshot'             => [ 'invalid_write_context',  'tenant',           sub { Selecto::Write::Context->resolve( { tenant => $none }, {} ) } ],
    'write_context, tenant.tenant_id' => [ 'invalid_write_context',  'tenant_id',        sub { $engine->( write_context => { tenant => { tenant_id => $none } } ) } ],
    'with_tenant'                     => [ 'invalid_tenant_context', 'tenant_id',        sub { $engine->()->with_tenant( { tenant_id => $none } ) } ],
);
for my $name ( sort keys %REFUSED ) {
    my ( $code, $key, $build ) = @{ $REFUSED{$name} };
    my $built = eval { $build->() };
    my $error = $@;
    ok( !$built && blessed($error) && $error->isa('Selecto::Error') && $error->code eq $code, "$name: refused with $code" );
    is( blessed($error) ? $error->message : 'none', "$key is undef: leave it out for an engine without a tenant on purpose", "$name: the message" );
}

# Without the key the engine has no tenant, and reads the rows of none; 0 is a tenant.
my %READS = (
    'no scope'                => [ 'missing_tenant_scope', sub { $engine->() } ],
    'an undefined scope'      => [ 'missing_tenant_scope', sub { $engine->( scope => undef, write_context => undef ) } ],
    'an empty scope'          => [ 'missing_tenant_scope', sub { $engine->( scope => {}, write_context => {} ) } ],
    'an empty write context'  => [ 'missing_tenant_scope', sub { $engine->()->with_write_context( {} ) } ],
    'an empty read context'   => [ 'missing_tenant_scope', sub { $engine->()->with_tenant( {} ) } ],
    'another undefined value' => [ 'missing_tenant_scope', sub { $engine->( write_context => { account_id => undef } ) } ],
    'a tenant'                => [ '1', sub { $engine->( scope => { tenant => 8 } ) } ],
    'the tenant 0'            => [ '', sub { $engine->( scope => { tenant => 0 } ) } ],
    'a tenant that stays'     => [ '1', sub { $engine->( scope => { tenant => 8 } )->with_write_context( {} ) } ],
);
is( $read->( $READS{$_}[1]->() ), $READS{$_}[0], "$_: the rows" ) for sort keys %READS;

done_testing;
