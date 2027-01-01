use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use lib 't/lib';
use Selecto;
use Selecto::Domain     ();
use Selecto::Engine     ();
use Selecto::Expression ();
use Selecto::Query      ();
use TestDatabases       ();

# A read of rows that belong to a tenant needs a value for it from the host, in host code
# too. What the document requires comes from its author and is no such value. The only
# domain without one says that it is a report over all tenants. Synthetic data only.

my $E    = 'Selecto::Expression';
my $YES  = JSON::PP::true;
my $NONE = 'missing_tenant_scope';

my @SETUP = (
    'CREATE TABLE rt_orders (id INT PRIMARY KEY, tenant_id INT, site_id INT, customer_id INT, status VARCHAR(9))',
    'CREATE TABLE rt_customers (id INT PRIMARY KEY, tenant_id INT, name VARCHAR(9))',
    'CREATE TABLE rt_lines (id INT PRIMARY KEY, order_id INT, sku VARCHAR(9))',
    'CREATE TABLE rt_colors (id INT PRIMARY KEY, name VARCHAR(9))',
    "INSERT INTO rt_customers VALUES (1,10,'a'),(3,20,'z')",
    "INSERT INTO rt_orders VALUES (100,10,1,1,'open'),(101,10,2,1,'open'),(200,20,1,3,'open')",
    "INSERT INTO rt_lines VALUES (1,100,'a'),(2,200,'z')",
    "INSERT INTO rt_colors VALUES (1,'red')",
);
my @TABLES = qw(rt_orders rt_customers rt_lines rt_colors);

sub columns { my %type = @_; return { map { $_ => { type => $type{$_} } } keys %type } }

sub document {
    my ( $rows, %more ) = @_;
    return {
        schema_version => 3,
        name           => 'orders',
        source         => {
            source_table => 'rt_orders',
            primary_key  => 'id',
            rows         => $rows,
            columns      => columns(
                id     => 'integer', tenant_id => 'integer', site_id => 'integer', customer_id => 'integer',
                status => 'string'
            ),
            associations => {
                customer => { to => 'customers', on => { customer_id => 'id' }, join => 'left', cardinality => 'one' },
                lines    => { to => 'lines', on => { id => 'order_id' }, join => 'left', cardinality => 'many', owned => $YES },
            },
        },
        schemas => {
            customers => {
                source_table => 'rt_customers',
                primary_key  => 'id',
                rows         => { tenant => 'tenant_id' },
                columns      => columns( id => 'integer', tenant_id => 'integer', name => 'string' ),
            },
            lines => {
                source_table => 'rt_lines',
                primary_key  => 'id',
                rows         => 'owned',
                columns      => columns( id => 'integer', order_id => 'integer', sku => 'string' ),
            },
        },
        retarget => {},
        %more,
    };
}

sub colors {
    return {
        schema_version => 3,
        name           => 'colors',
        source         => {
            source_table => 'rt_colors',
            primary_key  => 'id',
            rows         => 'shared',
            columns      => columns( id => 'integer', name => 'string' ),
        },
    };
}

my $TENANT = { tenant => 'tenant_id' };
my $SITE   = { tenant => 'tenant_id', site => 'site_id' };

# What the host gives, beside the document. "where" is its required predicate.
sub with_where {
    my ($predicate) = @_;
    return where => sub {
        my ($domain) = @_;
        my $required = $domain->required_predicate;
        return $domain->with_required_predicate(
            defined($required) ? $E->all( $required, $predicate ) : $predicate );
    };
}
sub requires { return document( $TENANT, required_filters => [@_] ) }

my @CASES = (
    [ 'a tenant',                      document($TENANT), [ scope => { tenant => 10 } ], '100,101' ],
    [ 'no tenant',                     document($TENANT), [], $NONE ],
    [ 'no tenant in strict mode',      document($TENANT), [ mode  => 'strict' ], $NONE ],
    [ 'the host names one',            document($TENANT), [ with_where( $E->eq( 'tenant_id', 10 ) ) ], '100,101' ],
    [ 'the host names two',            document($TENANT), [ with_where( $E->in( 'tenant_id', [ 10, 20 ] ) ) ], '100,101,200' ],
    [ 'the host says "not empty"',     document($TENANT), [ with_where( $E->not_null('tenant_id') ) ], $NONE ],
    [ 'the host says "not 20"',        document($TENANT), [ with_where( $E->ne( 'tenant_id', 20 ) ) ], $NONE ],
    [ 'the host requires a status',    document($TENANT), [ with_where( $E->eq( 'status', 'open' ) ) ], $NONE ],
    [ 'the document names one',        requires( [ 'eq', 'tenant_id', 10 ] ), [], $NONE ],
    [ 'the document names two',        requires( [ 'in', 'tenant_id', [ 10, 20 ] ] ), [], $NONE ],
    [ 'the same, the host a status',   requires( [ 'in', 'tenant_id', [ 10, 20 ] ] ), [ with_where( $E->eq( 'status', 'open' ) ) ], $NONE ],
    [ 'the same, the host one of them', requires( [ 'in', 'tenant_id', [ 10, 20 ] ] ), [ with_where( $E->eq( 'tenant_id', 20 ) ) ], '200' ],
    [ 'both name the same one',        requires( [ 'eq', 'tenant_id', 10 ] ), [ with_where( $E->eq( 'tenant_id', 10 ) ) ], '100,101' ],
    [ 'a tenant and a site',           document($SITE), [ scope => { tenant => 10, site => 1 } ], '100' ],
    [ 'a tenant without its site',     document($SITE), [ scope => { tenant => 10 } ], $NONE ],
    [ 'the host names the site',       document($SITE), [ scope => { tenant => 10 }, with_where( $E->eq( 'site_id', 2 ) ) ], '101' ],
    [ 'the site is "not empty"',       document($SITE), [ scope => { tenant => 10 }, with_where( $E->not_null('site_id') ) ], $NONE ],
    [ 'the document names the site',   document( $SITE, required_filters => [ [ 'eq', 'site_id', 1 ] ] ), [ scope => { tenant => 10 } ], $NONE ],
    [ 'all tenants still need a site', document($SITE, tenants => 'all'), [], $NONE ],
    [ 'all tenants at one site',       document($SITE, tenants => 'all'), [ scope => { site => 1 } ], '100,200' ],
    [ 'a report over all tenants',     document($TENANT, tenants => 'all'), [], '100,101,200' ],
);

my %READS = (
    'its rows'      => sub { $_[0]->all( $_[0]->query->select('id') ) },
    'a count'       => sub { $_[0]->all( $_[0]->query->select( $E->count ) ) },
    'a joined name' => sub { $_[0]->all( $_[0]->query->select('customer.name') ) },
    'rows below'    => sub { $_[0]->all( $_[0]->query->select( 'id', 'lines.sku' ) ) },
    'another root'  => sub { $_[0]->all( $_[0]->query->select('id')->retarget('customer')->select('name') ) },
    'its statement' => sub { $_[0]->compile( $_[0]->query->select('id') ) },
    'its domain'    => sub { $_[0]->read_domain },
    'public rows'   => sub { my $e = $_[0]->assert_tenant_boundary( access => 'read' ); $e->all( $e->query->select('id') ) },
);

sub ids {
    my ($engine) = @_;
    my $result = eval { $engine->all( $engine->query->select('id')->order_by( 'id', 'asc' ) ) };
    return ref($@) ? $@->code : "$@" unless $result;
    return join ',', map { ref($_) eq 'HASH' ? $_->{id} : $_->[0] } @{ $result->{rows} };
}

for my $name ( TestDatabases::names() ) {
    my $dbh     = TestDatabases::connect_to($name);
    my $adapter = Selecto->adapter( $name => ( dbh => $dbh ) );
    my $engine  = sub {
        my ( $document, %host ) = @_;
        my $where  = delete $host{where};
        my $domain = Selecto::Domain->parse($document);
        $domain = $where->($domain) if $where;
        return Selecto::Engine->new( domain => $domain, adapter => $adapter, %host );
    };
    $dbh->do("DROP TABLE IF EXISTS $_") for @TABLES;
    $dbh->do($_) for @SETUP;
    is ids( $engine->( $_->[1], @{ $_->[2] } ) ), $_->[3], "$name: $_->[0]" for @CASES;

    # With a tenant first: a statement that was compiled before is no way in.
    for my $read ( sort keys %READS ) {
        ok eval { $READS{$read}->( $engine->( document($TENANT), scope => { tenant => 10 } ) ); 1 },
          "$name: $read, with a tenant" or diag ref($@) ? $@->message : $@;
        for my $document ( document($TENANT), requires( [ 'in', 'tenant_id', [ 10, 20 ] ] ) ) {
            eval { $READS{$read}->( $engine->($document) ) };
            is ref($@) ? $@->code : "$@", $NONE, "$name: $read, without";
        }
    }

    # The host lists two tenants: that holds from another root too.
    my $two = $engine->( document($TENANT), with_where( $E->in( 'tenant_id', [ 10, 20 ] ) ) );
    my $got = eval { $two->all( $two->query->select('id')->retarget('lines')->select('id')->order_by( 'id', 'asc' ) )->{rows} };
    is_deeply $got, [ [1], [2] ], "$name: two tenants, another root" or diag $@;
    is ids( $engine->( document($TENANT) )->require_tenant_filter( 'tenant_id', 20 ) ), '200', "$name: a trusted filter names it";

    # A report over all tenants speaks for itself, and for no other domain inside it.
    my ( $report, $orders ) = map { Selecto::Domain->parse($_) } document( $TENANT, tenants => 'all' ), document($TENANT);
    my $every = $engine->( document( $TENANT, tenants => 'all' ) );
    for my $case ( [ $report, 'ok', 'a report' ], [ $orders, $NONE, 'an ordinary domain' ] ) {
        my $done = eval { $every->all( $every->query->select('id')->union( $case->[0], Selecto::Query->new->select('id') ) ); 1 };
        is $done ? 'ok' : ref($@) ? $@->code : "$@", $case->[1], "$name: $case->[2] inside a report";
    }
    is ids( $engine->( colors() ) ), '1', "$name: a shared table needs none";
    $dbh->do("DROP TABLE IF EXISTS $_") for @TABLES;
    $dbh->disconnect;
}

done_testing;
