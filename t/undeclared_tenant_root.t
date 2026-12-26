use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use JSON::PP ();
use Selecto;
use Selecto::API::EngineHandler;
use Selecto::API::Explorer;
use Selecto::API::Spa;
use Selecto::Domain;
use Selecto::Engine;
use Selecto::Expression;
use Selecto::Query;
use lib 't/lib';
use RefusedOnLoad ();

# A domain that declares no tenant_field and is limited by a required predicate
# may not reach a relation that declares one: nothing says that the predicate
# names a tenant, or which. "people" is such a domain, over orders of tenants 7
# and 8 and shared regions. It is refused on load already; this is the line
# behind that refusal. Every way to reach the orders is tried, and each
# but the Explorer must read them once the engine has the tenant.

my ( $E, $Q ) = ( 'Selecto::Expression', 'Selecto::Query' );
my @backends;
push @backends, [ sqlite => 'dbi:SQLite:dbname=:memory:', '', '' ] if eval { require DBD::SQLite; 1 };
for my $spec ( [ postgresql => 'SELECTO_PERL_TEST_POSTGRES_URL', 'DBD::Pg' ],
    [ mysql => 'SELECTO_PERL_TEST_MYSQL_URL', 'DBD::MariaDB' ], [ mariadb => 'SELECTO_PERL_TEST_MARIADB_URL', 'DBD::MariaDB' ] )
{
    my ( $kind, $env, $driver ) = @$spec;
    push @backends, [ $kind => Selecto::Certification::_connection_parts( $ENV{$env}, $kind ) ]
      if $ENV{$env} && eval "require $driver; require Selecto::Certification; 1";
}
plan skip_all => 'no database driver is installed' unless @backends;

my %columns = ( people => [qw(id region_id status tenant_id)], orders => [qw(id person_id region_id total tenant_id)], regions => ['id'] );

sub relation {
    my ( $table, %options ) = @_;
    return { source_table => "utr_$table", primary_key => 'id', fields => $columns{$table}, associations => {},
        columns => { map { ( $_ => { type => $_ eq 'status' ? 'string' : 'integer' } ) } @{ $columns{$table} } }, %options };
}
sub link_to { return { queryable => $_[0], owner_key => $_[1], related_key => $_[2], cardinality => $_[3] // 'many' } }

sub document {
    my (%options) = @_;
    my $join = { type => delete( $options{join} ) // 'left' };
    return {
        schema_version => 1, name => 'people', domain_version => '1.0.0', domain_fingerprint => 'sha256:people-v1',
        source => relation( people => associations =>
              { orders => link_to(qw(order id person_id)), home => link_to(qw(region region_id id one)) } ),
        schemas => {
            order  => relation( orders => tenant_field => 'tenant_id', associations => { region => link_to(qw(region region_id id one)) } ),
            region => relation( regions => associations => { orders => link_to(qw(order id region_id)) } ),
        },
        joins => { orders => { %$join, joins => { region => { type => 'left' } } }, home => { type => 'left', joins => { orders => {%$join} } } },
        query_members => {
            ctes => { spent => { source => 'order', query => { select => [ 'person_id', { aggregate => 'sum', field => 'total', as => 'v' } ], group_by => ['person_id'] },
                    join => { owner_key => 'id', related_key => 'person_id', type => 'left' } } },
        },
        query_library => { segments => { buyers => { filters => [ [ 'exists', 'orders', [ 'gt', 'total', 0 ] ] ] } } },
        writes => { operations => { update => { enabled => 1 } }, fields => { status => { updatable => 1 } } },
        %options,
    };
}

my $total = sub { $E->field('orders.total')->as('v') };
my %reach = (
    'a selected field'          => sub { $_[0]->select( 'id', $total->() ) },
    'a field of a deeper join'  => sub { $_[0]->select( 'id', $E->field('home.orders.total')->as('v') ) },
    'a shared table past it'    => sub { $_[0]->select( 'id', 'orders.region.id' ) },
    'a filter'                  => sub { $_[0]->select('id')->where( $E->gt( 'orders.total', 0 ) ) },
    'a sort'                    => sub { $_[0]->select('id')->order_by('orders.total') },
    'a group'                   => sub { $_[0]->select( $E->count->as('n') )->group_by('orders.total') },
    'an aggregate'              => sub { $_[0]->select( $E->sum('orders.total')->as('v') ) },
    'a declared join'           => sub { $_[0]->select('id')->join('orders') },
    'exists'                    => sub { $_[0]->select('id')->where( $E->exists('orders') ) },
    'not exists'                => sub { $_[0]->select('id')->where( $E->not( $E->exists( 'orders', $E->gt( 'total', 100 ) ) ) ) },
    'exists past a shared table' => sub { $_[0]->select('id')->where( $E->exists('home.orders') ) },
    'related_count'             => sub { $_[0]->select( 'id', $E->related_count( 'orders', 'id' )->as('v') ) },
    'related_sum'               => sub { $_[0]->select( 'id', $E->related_sum( 'orders', 'total' )->as('v') ) },
    'related_collection'        => sub { $_[0]->select( 'id', $E->related_collection( 'orders', ['total'], order_by => [ [ 'id', 'asc' ] ] )->as('v') ) },
    'related_values'            => sub { $_[0]->select( 'id', $E->related_values( 'orders', 'total' )->as('v') ) },
    'a declared member'         => sub { $_[0]->with_member('spent')->select( 'id', 'spent.v' ) },
    'retarget'                  => sub { $_[0]->retarget('orders')->select('id') },
    'retarget through it'       => sub { $_[0]->retarget('orders.region')->select('id') },
    'retarget past a shared table' => sub { $_[0]->retarget('home.orders')->select('id') },
    'retarget, then a join'     => sub { $_[0]->retarget('home')->select( 'id', $total->() ) },
    'a filter before a retarget' => sub { $_[0]->where( $E->gt( 'orders.total', 0 ) )->retarget('home')->select('id') },
    'a set operand'             => sub { $_[0]->select('id')->union( $_[0]->select('orders.total') ) },
    'the first set operand'     => sub { $_[0]->select('orders.total')->union( $_[0]->select('id') ) },
);
my %apart = (
    'the root alone'           => sub { $_[0]->select( 'id', 'status' )->where( $E->gt( 'id', 0 ) ) },
    'a shared table'           => sub { $_[0]->select( 'id', 'home.id' )->where( $E->exists('home') ) },
    'retarget to a shared one' => sub { $_[0]->retarget('home')->select('id') },
    'a set operand of it'      => sub { $_[0]->select('id')->union( $_[0]->select('home.id') ) },
);

my $tenant = $E->eq( 'tenant_id', 7 );
my %limited = (
    'a tenant predicate'     => sub { RefusedOnLoad::parse( shared_to_tenant => document(@_) )->with_required_predicate($tenant) },
    'a status predicate'     => sub { RefusedOnLoad::parse( shared_to_tenant => document(@_) )->with_required_predicate( $E->eq( 'status', 'active' ) ) },

    # Members over orders are refused when such a domain loads.
    'declared required_filters' => sub { RefusedOnLoad::parse( shared_to_tenant => document( @_, required_filters => [ [ 'tenant_id', 7 ] ], query_members => {} ) ) },
    'a predicate on the relation' => sub { RefusedOnLoad::parse( shared_to_tenant => document(@_) )->with_required_predicate( $E->eq( 'orders.tenant_id', 7 ) ) },
);

for my $backend (@backends) {
    my ( $kind, @connection ) = @$backend;
    subtest $kind => sub {
        my $dbh = DBI->connect( @connection, { RaiseError => 1, PrintError => 0, PrintWarn => 0, AutoCommit => 1 } );
        $dbh->do("DROP TABLE IF EXISTS utr_$_") for sort keys %columns;
        $dbh->do($_)
          for 'CREATE TABLE utr_people (id INTEGER PRIMARY KEY, region_id INTEGER, status VARCHAR(10), tenant_id INTEGER)',
          'CREATE TABLE utr_orders (id INTEGER PRIMARY KEY, person_id INTEGER, region_id INTEGER, total INTEGER, tenant_id INTEGER)',
          'CREATE TABLE utr_regions (id INTEGER PRIMARY KEY)',
          q{INSERT INTO utr_people VALUES (1, 1, 'active', 7), (2, 2, 'active', 8)},
          'INSERT INTO utr_orders VALUES (1, 1, 1, 10, 7), (2, 1, 1, 1000, 8), (3, 2, 2, 500, 8)',
          'INSERT INTO utr_regions VALUES (1), (2)';
        my $adapter = Selecto->adapter( $kind => ( dbh => $dbh ) );
        my $engine  = sub { my ( $domain, @options ) = @_; Selecto::Engine->new( domain => $domain, adapter => $adapter, @options ) };
        my $read    = sub {
            my ( $on, $build ) = @_;
            my $rows = eval { $on->all( $build->( $on->query ) )->{rows} };
            return ref($@) && $@->can('code') ? $@->code : "$@" if !$rows;
            return JSON::PP->new->canonical->allow_nonref->encode($rows);
        };
        my $alone = sub {
            my (@read) = @_;
            $dbh->begin_work;
            $dbh->do('DELETE FROM utr_orders WHERE tenant_id <> 7');
            my $got = $read->(@read);
            $dbh->rollback;
            return $got;
        };

        for my $name ( sort keys %limited ) {
            my $on  = $engine->( $limited{$name}->() );
            my $has = $engine->( $limited{$name}->(), scope => { tenant => 7 } );
            my ( @wrong, $message );
            for my $path ( sort keys %reach ) {
                next if $path =~ /member/ && !$on->domain->contract->{query_members}{ctes};
                my $got = $read->( $on, $reach{$path} );
                push @wrong, "$path: $got" unless $got eq 'missing_tenant_scope';
                $message = $@->message if $path eq 'a selected field' && ref $@;
                $got = $read->( $has, $reach{$path} );
                push @wrong, "$path with the engine's tenant: $got" unless $got =~ /\A\[/ && $got eq $alone->( $has, $reach{$path} );
            }
            is_deeply( \@wrong, [], "$name: every way to a tenant's rows is refused, and reads with the engine's tenant" );
            like( $message, qr/relation orders is tenant-scoped, but the domain people .*declare the tenant_field of that domain, or give its engine the tenant/,
                "$name: the error names the relation, the domain and the fix" );
            my $moved = eval { $on->all( $on->query->retarget('orders')->select('id') ); 'ran' } // $@->message;
            like( $moved, qr/retarget to orders reads a tenant-scoped relation, but the domain people is limited/, "$name: and so does that of a retarget" );
            next if $name =~ /relation/;    # the predicate itself reads it
            for my $path ( sort keys %apart ) {
                like( $read->( $on, $apart{$path} ), qr/\A\[\[/, "$name: $path reads" );
            }
        }

        for my $type (qw(left inner right full)) {
            my $open = $read->( $engine->( RefusedOnLoad::parse( shared_to_tenant => document( join => $type ) ) ), $reach{'a selected field'} );
            next unless $open =~ /\A\[/;    # not every database has all of them
            my $on = $engine->( $limited{'a tenant predicate'}->( join => $type ) );
            is( $read->( $on, $reach{$_} ), 'missing_tenant_scope', "a $type join: $_" ) for 'a selected field', 'a field of a deeper join';
        }

        is( eval { Selecto::Domain->_parse_part( document( required_filters => [ [ 'tenant_id', 7 ] ] ) ); 'loaded' } // $@->code,
            'missing_tenant_scope', 'required_filters beside a member over the relation do not load' );

        # Declaring the field is the other way out, for a predicate that names
        # the tenant. The shared regions still lead to orders, so it is refused on load too.
        my $declared = RefusedOnLoad::parse( shared_to_tenant => document( source => relation( people => tenant_field => 'tenant_id', associations => document()->{source}{associations} ) ) );
        is( $read->( $engine->( $declared->with_required_predicate($tenant) ), $reach{'a selected field'} ), '[[1,10]]', 'a declared tenant field' );

        my $on    = $engine->( $limited{'a tenant predicate'}->() );
        my $seven = $engine->( $limited{'a tenant predicate'}->(), scope => { tenant => 7 } );
        is( $read->( $on, sub { Selecto::QueryLibrary->apply_segments( $on->domain, $_[0]->select('id'), ['buyers'], {} ) } ), 'missing_tenant_scope', 'a library segment' );
        is( eval { $on->adapter->compile( $on->domain, $reach{'a selected field'}->( $Q->new ) ); 'compiled' } // $@->code, 'missing_tenant_scope', 'an adapter without an engine' );
        eval { $on->stream( $reach{'a selected field'}->( $on->query ) ) };
        is( ref($@) ? $@->code : "$@", 'missing_tenant_scope', 'a stream' );

        # Reading through the HTTP handlers.
        my $api   = Selecto::API::EngineHandler->new;
        my $asked = sub {
            my ( $on, @fields ) = @_;
            my $result = eval { $api->query( $on, { select => [@fields] } ) };
            return $result ? 'ok' : ref($@) ? $@->code : "$@";
        };
        is( $asked->( $on,    'id', 'orders.total' ), 'missing_tenant_scope', 'an API query' );
        is( $asked->( $on,    'id', ['orders.total'] ), 'missing_tenant_scope', 'an API query with a subtable' );
        is( $asked->( $on,    'id', 'home.id' ), 'ok', 'an API query of a shared table' );
        is( $asked->( $seven, 'id', 'orders.total' ), 'ok', 'an API query with the tenant' );

        my $explorer = Selecto::API::Explorer->new( base_path => '/people', id => 'people', publication => 'p1', clock => '2026-01-01T00:00:00Z' );
        my $answer;
        my $explored = sub {
            my ( $on, @select ) = @_;
            my $json     = JSON::PP->new->utf8;
            my $features = $json->decode( $explorer->request( $on, { method => 'GET', path => '/people/explorer-features' } )->{body} );
            my $response = $explorer->request( $on, { method => 'POST', path => '/people/explorer-query', content_type => 'application/json',
                    body => { format => 'selecto.explorer-query', format_version => 1, request_id => 'r1', domain => { fingerprint => $features->{domain}{fingerprint} },
                        features => { revision => $features->{revision} }, query => { select => [@select], limit => 5 } } } );
            my $body = $json->decode( $response->{body} );
            $answer = $body->{error}{message} if $body->{error};
            return $body->{error} ? $body->{error}{code} : $response->{status};
        };
        # A source that declares no tenant_field counts as shared, so the Explorer offers
        # no path to the orders, also with the tenant.
        is( $explored->( $on, 'id', ['orders.total'] ), 'invalid_field', 'an Explorer query' );
        unlike( $answer, qr/people|orders|tenant_field/, 'whose message names nothing of the host' );
        is( $explored->( $on,    'id', 'home.id' ), 200, 'an Explorer query of a shared table' );
        is( $explored->( $seven, 'id', ['orders.total'] ), 'invalid_field', 'an Explorer query with the tenant' );

        my %flags = map { ( $_ => JSON::PP::true ) } qw(selectable sortable groupable aggregatable);
        my $shown = sub {
            my ( $on, $path ) = @_;
            my $spa = Selecto::API::Spa->new( domains => [ { engine => $on, descriptor => {
                schema => 'selecto.spa.domain-descriptor/v1', schemaVersion => 1, id => 'people', name => 'People', source => 'people', primaryKey => 'id',
                fields => [ map { { id => $_, label => $_, type => 'integer', filterOperators => ['equals'], aggregateFunctions => ['sum'], %flags } } 'source.id', $path ],
            } } ] );
            return $spa->request( { method => 'POST', path => '/api/selecto/query', body => {
                schema => 'selecto.spa.query-request/v1', domainId => 'people', view => 'detail', filters => { conjunction => 'and', items => [] },
                page => { number => 1, size => 5 }, state => { selected => [ 'source.id', $path ], columns => [ { field => 'source.id' }, { field => $path } ], orderBy => [] },
            } } )->{status};
        };
        is( $shown->( $on, 'orders.total' ), 403, 'an SPA query' );
        is( $shown->( $on,    'home.id' ),      200, 'an SPA query of a shared table' );
        is( $shown->( $seven, 'orders.total' ), 200, 'an SPA query with the tenant' );

        # Writes are as they were.
        my $written = eval { $on->execute_write( $on->write_command( operation => 'update', assignments => { status => 'gone' }, filter => [ 'eq', 'id', 1 ] ) ) };
        ok( $written, 'a write on the root' ) or diag ref($@) ? $@->message : $@;
        is_deeply( $dbh->selectcol_arrayref('SELECT status FROM utr_people ORDER BY id'), [qw(gone active)], 'which stays in its predicate' );
        $dbh->do("DROP TABLE utr_$_") for sort keys %columns;
        $dbh->disconnect;
    };
}
done_testing;
