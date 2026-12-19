use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Selecto;
use Selecto::Domain;
use Selecto::Engine;
use Selecto::Expression;
use Selecto::Query;

# A query limited to a tenant holds every query nested in it to that tenant,
# on every relation the nested query reads (docs/query-features.md, "Nested
# tenants"). Two tenants, 7 and 8, share each table here. SQLite runs in
# memory; PostgreSQL, MySQL and MariaDB run when configured.

my ( $E, $Q ) = ( 'Selecto::Expression', 'Selecto::Query' );
my @backends;
push @backends, [ sqlite => sub {
    DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
} ] if eval { require DBD::SQLite; 1 };
for my $spec ( [ postgresql => 'SELECTO_PERL_TEST_POSTGRES_URL', 'DBD::Pg' ],
    [ mysql   => 'SELECTO_PERL_TEST_MYSQL_URL',   'DBD::MariaDB' ],
    [ mariadb => 'SELECTO_PERL_TEST_MARIADB_URL', 'DBD::MariaDB' ] )
{
    my ( $kind, $env, $driver ) = @$spec;
    my $url = $ENV{$env};
    next unless defined($url) && length($url)
      && eval "require $driver; require Selecto::Certification; 1";
    push @backends, [ $kind => sub {
        my ( $dsn, $user, $password ) = Selecto::Certification::_connection_parts( $url, $kind );
        my $dbh = DBI->connect( $dsn, $user, $password, { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
        $dbh->do('SET client_min_messages TO warning') if $kind eq 'postgresql';
        return $dbh;
    } ];
}
plan skip_all => 'no database driver is installed' unless @backends;

my @TABLES = qw(ntb_customers ntb_orders ntb_lines ntb_regions ntb_ledger);

sub load {
    my ($dbh) = @_;
    $dbh->do("DROP TABLE IF EXISTS $_") for @TABLES;
    $dbh->do($_)
      for (
        'CREATE TABLE ntb_customers (id INTEGER PRIMARY KEY, name VARCHAR(20), tenant_id INTEGER)',
        'CREATE TABLE ntb_orders (id INTEGER PRIMARY KEY, customer_id INTEGER, region_id INTEGER, total INTEGER, tenant_id INTEGER)',
        'CREATE TABLE ntb_lines (id INTEGER PRIMARY KEY, order_id INTEGER, qty INTEGER, tenant_id INTEGER)',
        'CREATE TABLE ntb_regions (id INTEGER PRIMARY KEY, name VARCHAR(20))',
        'CREATE TABLE ntb_ledger (id INTEGER PRIMARY KEY, account INTEGER, amount INTEGER)',
        q{INSERT INTO ntb_customers VALUES (1, 'Seven', 7), (2, 'Eight', 8)},
        'INSERT INTO ntb_orders VALUES (1, 1, 1, 10, 7), (2, 1, 1, 5, 7), (3, 1, 1, 1000, 8), (4, 2, 1, 500, 8)',
        'INSERT INTO ntb_lines VALUES (1, 1, 3, 7), (2, 3, 900, 8)',
        q{INSERT INTO ntb_regions VALUES (1, 'North')},
        'INSERT INTO ntb_ledger VALUES (1, 7, 70), (2, 8, 800)',
      );
    return;
}

sub relation {
    my ( $table, $columns, %options ) = @_;
    return {
        source_table => $table,
        primary_key  => 'id',
        fields       => [ sort keys %$columns ],
        columns      => { map { ( $_ => { type => $columns->{$_} } ) } keys %$columns },
        associations => {},
        %options,
    };
}

sub association { return { queryable => $_[0], owner_key => 'id', related_key => $_[1] } }

sub domain {
    my ( $name, %options ) = @_;
    my %column  = map { ( $_ => 'integer' ) } qw(id customer_id region_id total tenant_id);
    my %tenant  = ( tenant_field => 'tenant_id' );
    my $type    = delete( $options{tenant_type} ) // 'integer';
    my %schemas = (
        region => relation( ntb_regions => { id => 'integer', name => 'string' } ),
        line  => relation( ntb_lines => { map { ( $_ => 'integer' ) } qw(id order_id qty tenant_id) }, %tenant ),
        order => relation( ntb_orders => \%column, %tenant, associations => { lines => association( line => 'order_id' ) } ),
    );
    my $customer = { id => 'integer', name => 'string', tenant_id => $type };
    my $home     = { home => association( region => 'id' ) };
    my $orders   = { orders => association( order => 'customer_id' ), %$home };
    my %source   = (
        customers => relation( ntb_customers => $customer, %tenant, associations => $orders ),
        people    => relation( ntb_customers => $customer, associations => $orders ),
        orders    => relation( ntb_orders => { %column, tenant_id => $type }, %tenant ),
        regions   => relation( ntb_regions => { id => 'integer', name => 'string' },
            associations => { orders => association( order => 'region_id' ) } ),
        places => relation( ntb_regions => { id => 'integer', name => 'string' } ),
        ledger => relation( ntb_ledger => { id => 'integer', account => 'integer', amount => 'integer' },
            tenant_field => 'account' ),
    );
    my %joins = (
        customers => { orders => { type => 'left' } },
        people    => { orders => { type => 'left' }, home => { type => 'left' } },
        regions   => { orders => { type => 'left', joins => { lines => { type => 'left' } } } },
    );
    return Selecto::Domain->parse( {
        schema_version => 1, name => $name, source => $source{$name},
        schemas => \%schemas, joins => $joins{$name} // {}, %options
    } );
}

sub bound { my ( $domain, $value ) = @_; return $domain->with_required_predicate( $E->eq( $domain->tenant_field, $value ) ) }

for my $backend (@backends) {
    my ( $kind, $connect ) = @$backend;
    subtest $kind => sub {
        my $dbh = $connect->();
        load($dbh);
        my $adapter = Selecto->adapter( $kind => ( dbh => $dbh ) );
        my $engine  = sub { my ( $domain, @options ) = @_; Selecto::Engine->new( domain => $domain, adapter => $adapter, @options ) };
        my $rows    = sub {
            my ($read) = @_;
            my $rows = eval { $read->()->{rows} };
            my $error = $@;
            return $rows unless $error;
            return ref($error) && $error->can('code') ? $error->code : $error;
        };
        my $lateral    = $adapter->supports('lateral_join') && $kind ne 'mariadb';    # only uncorrelated there
        my $quantified = $adapter->supports('quantified_comparison');

        my %outer = (
            'an engine tenant'           => sub { $engine->( domain('customers'), scope => { tenant => 7 } ) },
            'with_tenant'                => sub { $engine->( domain('customers') )->with_tenant(7) },
            'a required predicate'       => sub { $engine->( bound( domain('customers'), 7 ) ) },
            'required_filters'           => sub { $engine->( domain( 'customers', required_filters => [ [ 'tenant_id', 7 ] ] ) ) },
            'require_tenant_filter'      => sub { $engine->( domain('customers') )->require_tenant_filter( tenant_id => 7 ) },
            'a read context'             => sub { $engine->( domain('customers') )->with_read_context( { tenant_id => 7 } )->apply_tenant_scope },
            'an engine tenant over a shared root' => sub { $engine->( domain('places'), scope => { tenant => 7 } ) },
        );

        # Limits on a column that the root's domain does not declare as its
        # tenant field. Nothing says that they name a tenant, or which one.
        my %undeclared = (
            'a tenant filter on a root without a tenant field' =>
              sub { $engine->( domain('people') )->require_tenant_filter( tenant_id => 7 ) },
            'a read context on a root without a tenant field' =>
              sub { $engine->( domain('people') )->with_read_context( { tenant_id => 7 } )->apply_tenant_scope },
            'two tenant filters on a root without a tenant field' =>
              sub { $engine->( domain('people') )->require_tenant_filter( name => 'Seven' )->require_tenant_filter( id => 1 ) },
            'a required predicate on a root without a tenant field' =>
              sub { $engine->( domain('people')->with_required_predicate( $E->eq( 'tenant_id', 7 ) ) ) },
            'a required predicate on a joined tenant column' =>
              sub { $engine->( domain('customers')->with_required_predicate( $E->eq( 'orders.tenant_id', 7 ) ) ) },
        );

        subtest 'a nested query on a shared table is held to the tenant on every relation it reaches' => sub {
            my $regions = domain('regions');
            my %nested  = (
                join  => [ 15, sub { $Q->new->select( 'id', $E->sum('orders.total')->as('v') )->group_by('id') } ],
                deep  => [ 3,  sub { $Q->new->select( 'id', $E->sum('orders.lines.qty')->as('v') )->group_by('id') } ],
                exists => [ undef, sub { $Q->new->select( 'id', $E->count->as('v') )->where( $E->exists( 'orders', $E->gt( 'total', 100 ) ) )->group_by('id') } ],
                related_count => [ 2,  sub { $Q->new->select( 'id', $E->related_count( 'orders', 'id' )->as('v') ) } ],
                related_sum   => [ 15, sub { $Q->new->select( 'id', $E->related_sum( 'orders', 'total' )->as('v') ) } ],
                related_collection => [ '5 10', sub { $Q->new->select( 'id', $E->related_collection( 'orders', ['total'] )->as('v') ) } ],
            );
            my $value = sub {
                my ($v) = @_;
                return $v unless defined($v) && ( ref($v) || $v =~ /\[/ );
                $v = join ' ', map { ref($_) ? values %$_ : $_ } @$v if ref $v;
                return join ' ', sort { $a <=> $b } $v =~ /(\d+)/g;
            };
            for my $outer ( sort keys %outer ) {

                # A read context or a required tenant filter refuses a query of
                # no engine, unless it is bound to that tenant itself.
                my $refuses = $outer =~ /context|tenant_filter|tenant filter/;
                for my $shape ( sort keys %nested ) {
                    my ( $expected, $nested ) = @{ $nested{$shape} };
                    my $read = $outer{$outer}->();
                    my %kind = (
                        CTE => sub { $read->query->with_cte( 't', $regions, $nested->(), join => { owner_key => 'id', related_key => 'id', type => 'left' } ) },
                        'subquery join' => sub { $read->query->subquery_join( 't', $regions, $nested->(), on => [ { left => 'id', right => 'id' } ], type => 'left' ) },
                        $lateral ? ( 'lateral join' => sub { $read->query->lateral_join( 't', $regions, $nested->(), correlations => { id => 'id' }, type => 'left' ) } ) : (),
                    );
                    for my $name ( sort keys %kind ) {
                        my $got = $rows->( sub { $read->all( $kind{$name}->()->select( 'id', 't.v' )->where( $E->eq( 'id', 1 ) ) ) } );
                        $got = $value->( $got->[0][1] ) if ref $got;
                        is( $got, $refuses ? 'mixed_tenant_scopes' : $expected, "$outer: $name, $shape" );
                    }
                }
                my $read = $outer{$outer}->();
                next if $refuses;
                is_deeply(
                    $rows->( sub { $read->all( $read->query->select('id')->where( $E->eq( 'id', 1 ) )->union( $regions, $Q->new->select('orders.total') )->order_by('id') ) } ),
                    [ [1], [5], [10] ], "$outer: set operand"
                );
                next unless $quantified;
                is_deeply(
                    $rows->( sub { $read->all( $read->query->select('id')->where( $E->compare_any( 'lt', 'id', $regions, $Q->new->select('orders.total')->where( $E->gt( 'orders.total', 100 ) ) ) ) ) } ),
                    [], "$outer: quantified subquery"
                );
            }
            my $open = $engine->( domain('places') );
            is_deeply(
                $rows->( sub { $open->all( $open->query->with_cte( 't', $regions, $nested{join}[1]->(), join => { owner_key => 'id', related_key => 'id', type => 'left' } )->select( 'id', 't.v' ) ) } ),
                [ [ 1, 1515 ] ], 'a query without a tenant reads every tenant, as before'
            );
        };

        subtest 'an outer limit in any form holds a nested query' => sub {
            my $orders = domain('orders');
            my $sums   = $Q->new->select( 'customer_id', $E->sum('total')->as('v') )->group_by('customer_id');
            my $read   = sub {
                my ( $outer, $domain ) = @_;
                my $got = $rows->( sub { $outer->all( $outer->query->with_cte( 't', $domain, $sums,
                            join => { owner_key => 'id', related_key => 'customer_id', type => 'left' } )->select( 'id', 't.v' )->where( $E->eq( 'id', 1 ) ) ) } );
                return $got;
            };
            for my $name ( sort keys %outer ) {
                my $outer = $outer{$name}->();
                is( $read->( $outer, $orders ), 'missing_tenant_scope', "$name: no tenant" );
                is_deeply( $read->( $outer, bound( $orders, 7 ) ), [ [ 1, 15 ] ], "$name: the same tenant" );
                is( $read->( $outer, bound( $orders, 8 ) ), 'mixed_tenant_scopes', "$name: another tenant" );
            }

            # Limits that name no tenant the relation could be given.
            my $join   = { owner_key => 'id', related_key => 'id', type => 'left' };
            my $region = sub { $Q->new->select( 'id', $E->sum('orders.total')->as('v') )->group_by('id') };
            my %unclear = (
                'a range' => domain('customers')->with_required_predicate( $E->between( 'tenant_id', 7, 7 ) ),
                'NULL too' => domain('customers')->with_required_predicate( $E->any( $E->eq( 'tenant_id', 7 ), $E->is_null('tenant_id') ) ),
                'two alternatives' => domain('customers')->with_required_predicate( $E->any( $E->eq( 'tenant_id', 7 ), $E->eq( 'tenant_id', '07' ) ) ),
                'a list less one' => domain('customers')->with_required_predicate( $E->all( $E->in( 'tenant_id', [ 7, 8 ] ), $E->ne( 'tenant_id', 8 ) ) ),
                'OR with another field' => domain('customers')->with_required_predicate( $E->any( $E->eq( 'tenant_id', 7 ), $E->eq( 'name', 'Seven' ) ) ),
                'another column' => domain('customers')->with_required_predicate( $E->eq( 'tenant_id', $E->field('id') ) ),
                'a related row' => domain('customers')->with_required_predicate( $E->exists( 'orders', $E->eq( 'tenant_id', 7 ) ) ),
            );
            for my $name ( sort keys %unclear ) {
                my $outer = $engine->( $unclear{$name} );
                is( $read->( $outer, $orders ), 'missing_tenant_scope', "$name: no tenant" );
                is( $read->( $outer, bound( $orders, 7 ) ), 'missing_tenant_scope', "$name: even a bound one, which nothing can compare" );
                is( $rows->( sub { $outer->all( $outer->query->with_cte( 't', domain('regions'), $region->(), join => $join )->select( 'id', 't.v' ) ) } ),
                    'missing_tenant_scope', "$name: a shared table reaching orders" );
                is( $rows->( sub { $outer->all( $outer->query->select('id')->union( domain('regions'), $Q->new->select('orders.total') ) ) } ),
                    'missing_tenant_scope', "$name: as a set operand" );
            }
            for my $name ( sort keys %undeclared ) {
                my $outer   = $undeclared{$name}->();
                my $refuses = $name =~ /filter|context/;
                my $refused = $refuses ? 'mixed_tenant_scopes' : 'missing_tenant_scope';
                is( $read->( $outer, $orders ), 'missing_tenant_scope', "$name: no tenant" );
                is( $read->( $outer, bound( $orders, 7 ) ), 'missing_tenant_scope', "$name: even a bound one, which nothing can compare" );
                is( $rows->( sub { $outer->all( $outer->query->with_cte( 't', domain('regions'), $region->(), join => $join )->select( 'id', 't.v' ) ) } ),
                    $refused, "$name: a shared table reaching orders" );
                is( $rows->( sub { $outer->all( $outer->query->select('id')->union( domain('regions'), $Q->new->select('orders.total') ) ) } ),
                    $refused, "$name: as a set operand" );
                next unless $name =~ /root without/;
                eval { $outer->all( $outer->query->with_cte( 't', bound( $orders, 7 ), $sums, join => { %$join, related_key => 'customer_id' } )->select('id') ) };
                like( $@->message, qr/domain people is limited and declares no tenant_field.*declare the tenant_field/, "$name: the error says what to declare" );
            }

            # The same holds for the relations the root itself joins, when the
            # host called the limit a tenant's.
            my $direct = $engine->( domain('people') )->require_tenant_filter( tenant_id => 7 );
            is( $rows->( sub { $direct->all( $direct->query->select( 'id', 'orders.total' ) ) } ), 'missing_tenant_scope', 'a joined relation' );
            is_deeply( $rows->( sub { $direct->all( $direct->query->select( 'id', 'home.name' ) ) } ), [ [ 1, 'North' ] ], 'a joined shared table reads' );
            my $told = $engine->( domain('people')->with_required_predicate( $E->eq( 'tenant_id', 7 ) ), scope => { tenant => 7 } );
            is_deeply( $read->( $told, bound( $orders, 7 ) ), [ [ 1, 15 ] ], 'an engine tenant needs no declaration' );

            # The limit survives a retarget to a shared table.
            for my $name ( 'an engine tenant', 'a required predicate' ) {
                my $outer = $outer{$name}->();
                my $query = sub { $outer->query->retarget('home')->select( 'id', 't.v' )->with_cte( 't', $_[0], $sums,
                        join => { owner_key => 'id', related_key => 'customer_id', type => 'left' } ) };
                is( $rows->( sub { $outer->all( $query->($orders) ) } ), 'missing_tenant_scope', "$name, retargeted: no tenant" );
                is_deeply( $rows->( sub { $outer->all( $query->( bound( $orders, 7 ) ) ) } ), [ [ 1, 15 ] ], "$name, retargeted: the same tenant" );
            }
            for my $name ( sort grep { !/filter|context/ } keys %undeclared ) {
                my $outer = $undeclared{$name}->();
                is( $rows->( sub { $outer->all( $outer->query->retarget('home')->select( 'id', 't.v' )->with_cte( 't', $orders, $sums,
                                join => { owner_key => 'id', related_key => 'customer_id', type => 'left' } ) ) } ),
                    'missing_tenant_scope', "$name, retargeted" );
            }
        };

        subtest 'a nested query of an engine with the tenant' => sub {
            my %outer = (
                'in'               => $E->in( 'tenant_id', [7] ),
                'with a condition' => $E->all( $E->eq( 'tenant_id', 7 ), $E->not_null('name') ),
                'twice'            => $E->all( $E->all( $E->in( 'tenant_id', [ 7, 8 ] ), $E->not_null('name') ), $E->eq( 'tenant_id', '07' ) ),
            );
            my $seven = $engine->( domain('orders'), scope => { tenant => 7 } );
            my $eight = $engine->( domain('orders'), scope => { tenant => 8 } );
            my $place = $engine->( domain('places'), scope => { tenant => 7 } );
            my $other = $engine->( domain('places'), scope => { tenant => 8 } );
            my $both  = $engine->( domain('orders')->with_required_predicate( $E->in( 'tenant_id', [ 7, 8 ] ) ), scope => { tenant => 7 } );
            my $read  = sub {
                my ( $outer, $nested, $key ) = @_;
                return $rows->( sub { $outer->all( $outer->query->with_cte( 't', sub { $nested->query->select( $E->min('id')->as('v'), $E->min($key)->as('k') ) },
                            join => { owner_key => 'id', related_key => 'k', type => 'left' } )->select( 'id', 't.v' ) ) } );
            };
            for my $name ( sort keys %outer ) {
                my $outer = $engine->( domain('customers')->with_required_predicate( $outer{$name} ) );
                is_deeply( $read->( $outer, $seven, 'customer_id' ), [ [ 1, 1 ] ], "$name: the same tenant" );
                is_deeply( $read->( $outer, $both, 'customer_id' ), [ [ 1, 1 ] ], "$name: the narrower of two limits counts" );
                is_deeply( $read->( $outer, $place, 'id' ), [ [ 1, 1 ] ], "$name: a shared table" );
                is( $read->( $outer, $eight, 'customer_id' ), 'mixed_tenant_scopes', "$name: another tenant" );
                is( $read->( $outer, $seven->require_tenant_filter( total => 10 ), 'customer_id' ), 'mixed_tenant_scopes', "$name: more attached than the tenant" );
                is( $read->( $outer, $other, 'id' ), 'mixed_tenant_scopes', "$name: a shared table for another tenant" );
            }
            my $narrow = $engine->( domain('customers')->with_required_predicate( $E->in( 'tenant_id', [ 7, 8 ] ) ), scope => { tenant => 7 } );
            is_deeply( $read->( $narrow, $seven, 'customer_id' ), [ [ 1, 1 ] ], 'an outer query with two limits: its tenant' );
            is( $read->( $narrow, $eight, 'customer_id' ), 'mixed_tenant_scopes', 'and not the rest of the wider one' );
        };

        subtest 'set operands are siblings' => sub {
            my ( $orders, $ledger ) = ( domain('orders'), domain('ledger') );
            my $total = sub { $Q->new->select('total') };
            my $amount = sub { $Q->new->select('amount') };
            my $first = sub {
                my ( $domain, $query, @rest ) = @_;
                while ( my ( $d, $q ) = splice @rest, 0, 2 ) { $query = $query->union( $d, $q ) }
                my $got = $rows->( sub { $engine->($domain)->all($query) } );
                return ref($got) ? [ sort { $a->[0] <=> $b->[0] } @$got ] : $got;
            };
            my $refused = 'missing_tenant_scope';
            is( $first->( bound( $ledger, 7 ), $amount->(), $orders, $total->() ), $refused, 'bound, then unbound' );
            is( $first->( $orders, $total->(), bound( $ledger, 7 ), $amount->() ), $refused, 'unbound, then bound' );
            is( $first->( domain('places'), $Q->new->select('id'), bound( $ledger, 7 ), $amount->(), $orders, $total->() ),
                $refused, 'shared, bound, unbound' );
            is( $first->( domain('places'), $Q->new->select('id'), $orders, $total->(), bound( $ledger, 7 ), $amount->() ),
                $refused, 'shared, unbound, bound' );
            is( $first->( $orders, $total->(), domain('places'), $Q->new->select('id')->union( bound( $ledger, 7 ), $amount->() ) ),
                $refused, 'a tenant bound inside a nested compound' );
            my $both = [ [5], [10], [70] ];
            is_deeply( $first->( bound( $ledger, 7 ), $amount->(), bound( $orders, 7 ), $total->() ), $both, 'both bound' );
            is_deeply( $first->( bound( $orders, 7 ), $total->(), bound( $ledger, 7 ), $amount->() ), $both, 'both bound, the other way round' );
            is( $first->( bound( $ledger, 8 ), $amount->(), bound( $orders, 7 ), $total->() ), 'mixed_tenant_scopes', 'two tenants' );
            is( $first->( bound( $orders, 7 ), $total->(), bound( $ledger, 8 ), $amount->() ), 'mixed_tenant_scopes', 'two tenants, the other way round' );

            my $totals = sub { $Q->new->select('orders.total') };
            my $seven  = [ [5], [10], [70] ];
            is_deeply( $first->( bound( $ledger, 7 ), $amount->(), domain('regions'), $totals->() ), $seven, 'a shared operand reaching orders, second' );
            is_deeply( $first->( domain('regions'), $totals->(), bound( $ledger, 7 ), $amount->() ), $seven, 'and first' );

            my $joined = domain('regions')->with_required_predicate( $E->eq( 'orders.tenant_id', 7 ) );
            is( $first->( $joined, $totals->(), $orders, $total->() ), $refused, 'a tenant bound on a joined column' );
            is( $first->( $orders, $total->(), $joined, $totals->() ), $refused, 'the other way round' );
            my $people = domain('people')->with_required_predicate( $E->eq( 'tenant_id', 7 ) );
            is( $first->( $people, $Q->new->select('id'), $orders, $total->() ), $refused, 'a tenant column its domain does not declare' );
            is( $first->( $orders, $total->(), $people, $Q->new->select('id') ), $refused, 'the other way round' );

            my $every = [ [5], [10], [70], [500], [1000] ];
            my $own   = $amount->()->where( $E->eq( 'account', 7 ) );
            is_deeply( $first->( $ledger, $own, $orders, $total->() ), $every, 'an ordinary filter on one operand binds no sibling' );
            is_deeply( $first->( $orders, $total->(), $ledger, $own ), $every, 'in either order' );

            my $open = $engine->( domain('places') );
            is( $rows->( sub { $open->all( $open->query->with_cte( 't', $orders, $total->()->union( bound( $ledger, 7 ), $amount->() ),
                        join => { owner_key => 'id', related_key => 'total', type => 'left' } )->select('t.total') ) } ),
                $refused, 'the same inside a CTE' );
        };

        subtest 'a joined table whose unmatched rows are kept' => sub {
            plan skip_all => 'no RIGHT JOIN in this SQLite' unless $kind ne 'sqlite' || $dbh->{sqlite_version} =~ /\A3\.(?:39|[4-9]\d)/;
            my $either = $E->any( $E->eq( 'tenant_id', 7 ), $E->is_null('tenant_id') );
            my $right  = domain( 'customers', joins => { orders => { type => 'right' } } )->with_required_predicate($either);
            my $alone  = $engine->($right);
            is_deeply( $rows->( sub { $alone->all( $alone->query->select( 'name', 'orders.total' )->order_by( 'orders.total', 'desc' ) ) } ),
                [ [ 'Seven', 10 ], [ 'Seven', 5 ] ], 'without another query' );
            my $outer = $engine->( domain('customers')->with_required_predicate($either) );
            is( $rows->( sub { $outer->all( $outer->query->select('id')->where( $E->eq( 'id', 99 ) )->union( $right, $Q->new->select('orders.total') )->order_by('id') ) } ),
                'missing_tenant_scope', 'nested, where the limit must be a list' );
        };

        subtest 'a query a member builder runs itself is not nested' => sub {
            my ( $run, @side );
            my $members = domain( 'customers', query_members => { ctes => { m => {
                query => { kind => 'declared_callback' }, join => { owner_key => 'id', related_key => 'id', type => 'inner' } } } } );
            my $inner = $engine->( $members, scope => { tenant => 7 }, member_builders => { 'ctes:m' => sub {
                my ($own) = @_;
                push @side, $run->();
                return $own->query->select('id');
            } } );
            my $outer  = $engine->( domain('customers'), scope => { tenant => 7 } );
            my $child  = sub { $inner->query->with_cte('m')->select('id') };
            my %nested = (
                'in a member' => sub { $inner->all( $child->() ) },
                'in a member of a CTE' => sub { $outer->all( $outer->query->with_cte( 'n', $child, join => { owner_key => 'id', related_key => 'id', type => 'left' } )->select('id') ) },
                'in a member of a set operand' => sub { $outer->all( $outer->query->select('id')->union($child) ) },
                $quantified ? ( 'in a member of a quantified subquery' => sub { $outer->all( $outer->query->select('id')->where( $E->compare_any( 'eq', 'id', $child ) ) ) } ) : (),
            );
            my $open  = $engine->( domain('places') );
            my $query = $open->query->with_cte( 't', domain('orders'), $Q->new->select( 'id', 'total' ),
                join => { owner_key => 'id', related_key => 'id', type => 'left' } )->select( 'id', 't.total' );
            my %separate = (
                all => [ [ [ 1, 10 ] ], sub { $open->all($query)->{rows} } ],
                compile => [ $open->compile($query)->sql, sub { $open->compile($query)->sql } ],
            );
            for my $name ( sort keys %nested ) {
                for my $how ( sort keys %separate ) {
                    my ( $expected, $separate ) = @{ $separate{$how} };
                    @side = ();
                    $run  = sub { my $got = eval { $separate->() }; return defined($got) ? $got : "$@" };
                    is_deeply( $rows->( $nested{$name} ), [ [1] ], "$name, $how: the read itself" );
                    ok( scalar(@side), 'the builder ran' );
                    is_deeply( $_, $expected, 'and its own query is not limited' ) for @side;
                }
            }
        };

        subtest 'one tenant written in two ways' => sub {
            my $orders = domain('orders');
            my $sums   = sub { $_[0]->select( 'customer_id', $E->sum('total')->as('v') )->group_by('customer_id') };
            my $read   = sub {
                my ( $outer, $domain, $query ) = @_;
                return $rows->( sub { $outer->all( $outer->query->with_cte( 't', $domain, $query // $sums->( $Q->new ),
                            join => { owner_key => 'id', related_key => 'customer_id', type => 'left' } )->select( 'id', 't.v' ) ) } );
            };
            my $outer = sub { $engine->( domain('customers')->with_required_predicate( $_[0] ) ) };
            my $child = sub { $orders->with_required_predicate( $_[0] ) };
            my $is    = sub { $E->eq( 'tenant_id', $_[0] ) };
            my $seven = [ [ 1, 15 ] ];

            my $respelled = eval { $engine->( domain('customers')->with_required_predicate( $is->('07') ) )->with_tenant(7) };
            is_deeply( $rows->( sub { $respelled->all( $respelled->query->select('id') ) } ), [ [1] ], "an engine '7' on a domain for '07'" );

            # MySQL and MariaDB refuse a spelling their column cannot hold exactly.
            my $strict = $kind eq 'mysql' || $kind eq 'mariadb';
            for my $pair ( [ 7, '7' ], [ 7, '07' ], [ '07', 7 ], $strict ? () : ( [ 7, ' 7' ], [ 7, '+7' ] ) ) {
                my ( $a, $b ) = @$pair;
                is_deeply( $read->( $outer->( $is->($a) ), $child->( $is->($b) ) ), $seven, "predicates '$a' and '$b'" );
                is_deeply( $read->( $engine->( domain('customers'), scope => { tenant => $a } ), $child->( $is->($b) ) ), $seven, "engine '$a', predicate '$b'" );
                my $other = $engine->( $orders, scope => { tenant => $b } );
                is_deeply( $read->( $engine->( domain('customers'), scope => { tenant => $a } ), $orders, $sums->( $other->query ) ), $seven, "engines '$a' and '$b'" );
            }
            my $null  = $E->is_null('tenant_id');
            my $range = $E->between( 'tenant_id', 7, 7 );
            is_deeply( $read->( $outer->( $E->in( 'tenant_id', [ 7, 8 ] ) ), $child->( $is->(7) ) ), [ [ 1, 15 ], [ 2, undef ] ], 'outer IN (7, 8)' );
            is_deeply( $read->( $outer->( $is->(7) ), $child->( $E->all( $is->(7), $E->gt( 'total', 5 ) ) ) ), [ [ 1, 10 ] ], 'nested = 7 AND more' );

            is( $read->( $outer->( $is->(7) ), $child->( $is->(8) ) ), 'mixed_tenant_scopes', 'another tenant' );
            is( $read->( $outer->( $is->(7) ), $child->( $E->in( 'tenant_id', [ 7, 8 ] ) ) ), 'mixed_tenant_scopes', 'a wider list' );

            # Only eq and in say which tenants a limit admits.
            my %undecidable = (
                'a range' => $range, 'IS NOT NULL' => $E->not_null('tenant_id'),
                'IN (7, 8) AND IS NOT NULL' => $E->all( $E->in( 'tenant_id', [ 7, 8 ] ), $E->not_null('tenant_id') ), '= 7 AND = 8' => $E->all( $is->(7), $is->(8) ),
                '= 7 OR IS NULL' => $E->any( $is->(7), $null ), '= 7 OR = 7' => $E->any( $is->(7), $is->(7) ), '<> 8' => $E->ne( 'tenant_id', 8 ),
            );
            for my $name ( sort keys %undecidable ) {
                is( $read->( $outer->( $undecidable{$name} ), $child->( $is->(7) ) ), 'missing_tenant_scope', "outer $name" );
                is( $read->( $outer->( $is->(7) ), $child->( $undecidable{$name} ) ), 'missing_tenant_scope', "nested $name" );
                is( $read->( $outer->( $undecidable{$name} ), $child->( $undecidable{$name} ) ), 'missing_tenant_scope', "$name on both sides" );
            }
            is( $read->( $outer->( $is->(7) ), $child->( $E->any( $is->(7), $E->gt( 'total', 1 ) ) ) ), 'missing_tenant_scope', 'a tenant that is only one alternative' );
            is( $read->( $outer->( $E->not( $E->eq( 'tenant_id', 8 ) ) ), $child->( $is->(7) ) ), 'missing_tenant_scope', 'an outer condition that cannot be compared' );

            # One tenant in all the lists settles it, whatever else names the field.
            my %settled = (
                '= 7 AND IS NOT NULL' => $E->all( $is->(7), $E->not_null('tenant_id') ), '= 7 AND <> 1' => $E->all( $E->ne( 'tenant_id', 1 ), $is->(7) ),
                "= 7 AND (= 7 OR IS NULL)" => $E->all( $is->(7), $E->any( $is->(7), $null ) ),
                "= '07' AND = 7 AND a range" => $E->all( $is->('07'), $E->all( $is->(7), $range ) ),
                'IN (7, 8) AND IN (7, 9) AND NOT = 8' => $E->all( $E->in( 'tenant_id', [ 7, 8 ] ), $E->in( 'tenant_id', [ 7, 9 ] ), $E->not( $is->(8) ) ),
            );
            for my $name ( sort keys %settled ) {
                is_deeply( $read->( $outer->( $settled{$name} ), $child->( $is->(7) ) ), $seven, "outer $name" );
                is_deeply( $read->( $outer->( $is->(7) ), $child->( $settled{$name} ) ), $seven, "nested $name" );
                is_deeply( $read->( $outer->( $settled{$name} ), $child->( $settled{$name} ) ), $seven, "$name on both sides" );
                is( $read->( $outer->( $settled{$name} ), $child->( $is->(8) ) ), 'mixed_tenant_scopes', "outer $name, another tenant nested" );
                is( $read->( $outer->( $settled{$name} ), $orders ), 'missing_tenant_scope', "outer $name, no tenant nested" );
            }
            my $or_more = $E->any( $is->(7), $E->gt( 'id', 0 ) );
            my $trusted = $engine->( domain('customers')->with_required_predicate($or_more), scope => { tenant => 7 } );
            is_deeply( $read->( $trusted, $child->( $is->(7) ) ), $seven, "an engine's tenant settles = 7 OR another field" );
            is( $read->( $trusted, $child->($or_more) ), 'missing_tenant_scope', 'but not for the nested domain' );

            return if $strict;
            my $uuid = '0f8fad5b-d9cb-469f-a165-70867728950e';
            my $typed = sub { my ( $type, $outer, $nested ) = @_;
                my $query = $Q->new->select('id')->with_cte( 't', bound( domain( 'orders', tenant_type => $type ), $nested ), $Q->new->select('id'),
                    join => { owner_key => 'id', related_key => 'id', type => 'left' } );
                return eval { $adapter->compile( bound( domain( 'customers', tenant_type => $type ), $outer ), $query ); 'accepted' } || $@->code;
            };
            is( $typed->( uuid => $uuid, uc $uuid ), 'accepted', 'letter case does not count in a UUID' );
            is( $typed->( uuid => $uuid, $uuid =~ s/e\z/f/r ), 'mixed_tenant_scopes', 'another UUID' );
            is( $typed->( decimal => 7, '7.0' ), 'accepted', '7 and 7.0 are one decimal' );
            is( $typed->( decimal => '7.10', '07.1' ), 'accepted', 'and 7.10 and 07.1' );
            is( $typed->( decimal => '7.1', '71' ), 'mixed_tenant_scopes', 'but not 7.1 and 71' );
            is( $typed->( decimal => '7', '-7' ), 'mixed_tenant_scopes', 'nor 7 and -7' );
            is( $typed->( decimal => '0', '-0.0' ), 'accepted', 'zero has no sign' );
            is( $typed->( string => 'acme', 'ACME' ), 'mixed_tenant_scopes', 'it does in text' );
            is( $typed->( string => '7', '07' ), 'mixed_tenant_scopes', 'and text is not a number' );
        };

        subtest 'the advice of the refusal works' => sub {
            my $orders = domain('orders');
            my $sums   = $Q->new->select( 'customer_id', $E->sum('total')->as('v') )->group_by('customer_id');
            my %read   = (
                CTE => sub { $_[0]->query->with_cte( 't', $_[1], $sums, join => { owner_key => 'id', related_key => 'customer_id', type => 'left' } )->select( 'id', 't.v' ) },
                'subquery join' => sub { $_[0]->query->subquery_join( 't', $_[1], $sums, on => [ { left => 'id', right => 'customer_id' } ] )->select( 'id', 't.v' ) },
                'set operand' => sub { $_[0]->query->select( 'id', 'id' )->where( $E->eq( 'id', 0 ) )->union( $_[1], $sums ) },
                $quantified ? ( 'quantified subquery' => sub { $_[0]->query->select( 'id', 'id' )->where( $E->compare_any( 'eq', 'id', $_[1], $Q->new->select('customer_id') ) ) } ) : (),
            );
            for my $name ( 'a read context', 'require_tenant_filter', 'a required predicate', 'an engine tenant' ) {
                my $read = $outer{$name}->();
                for my $kind ( sort keys %read ) {
                    my $seven = $kind eq 'quantified subquery' ? [ [ 1, 1 ] ] : [ [ 1, 15 ] ];
                    eval { $read->all( $read{$kind}->( $read, $orders ) ); 1 };
                    is( $@ && $@->code, 'missing_tenant_scope', "$name: $kind without a tenant is refused" );
                    like( $@ && $@->message, qr/domain orders is not limited on its tenant field tenant_id.*with_required_predicate/, 'and says what to do' );
                    is_deeply( $rows->( sub { $read->all( $read{$kind}->( $read, bound( $orders, 7 ) ) ) } ), $seven, 'doing that works' );
                    is( $rows->( sub { $read->all( $read{$kind}->( $read, bound( $orders, 8 ) ) ) } ), 'mixed_tenant_scopes', 'another tenant is still refused' );
                }
            }
            my $more = $engine->( domain('customers') )->require_tenant_filter( tenant_id => 7 )->require_tenant_filter( name => 'Seven' );
            is( $rows->( sub { $more->all( $read{CTE}->( $more, bound( $orders, 7 ) ) ) } ), 'mixed_tenant_scopes',
                'a scope of more than a tenant still needs an engine with the same scope' );
            my $contextual = $engine->( domain('customers') )->with_read_context( { tenant_id => 7 } )->require_tenant_filter( tenant_id => '07' );
            is_deeply( $rows->( sub { $contextual->all( $contextual->query->select('id') ) } ), [ [1] ], 'a context and a filter may write one tenant differently' );
        };
        $dbh->do("DROP TABLE $_") for @TABLES;
    };
}

done_testing;
