use 5.034;
use strict;
use warnings;
use Test::More;
use DBI      ();
use JSON::PP ();
use Scalar::Util qw(blessed);
use Selecto::Domain             ();
use Selecto::Engine             ();
use Selecto::Expression         ();
use Selecto::Query              ();
use Selecto::SQLite             ();
use Selecto::Write              ();
use Selecto::API::EngineHandler ();
use Selecto::API::Explorer      ();

# Verifies the remaining Domain v3 runtime security invariants:
# - Tenant & scope always required on reads (root, joined tables, retargets, API/Explorer)
# - Fail-closed required_filters (context, now + as_of conflict, not_in, starts_with,
#   associations, unenforceable forms refuse with unsupported_feature)
# - Hidden associations closed across fields, joins, exists, collections, retargets, Explorer

my $E = 'Selecto::Expression';
my $T = JSON::PP::true;
my $F = JSON::PP::false;

sub err_code {
    my ($fn) = @_;
    return 'ok' if eval { $fn->(); 1 };
    my $e = $@;
    return blessed($e) && $e->isa('Selecto::Error') ? $e->code : "died: $e";
}

my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
$dbh->do('CREATE TABLE sec_customers (id INT PRIMARY KEY, tenant_id INT, site_id INT, name TEXT, active INT)');
$dbh->do('CREATE TABLE sec_orders (id INT PRIMARY KEY, tenant_id INT, customer_id INT, region TEXT, code TEXT, status TEXT, published_at TEXT)');
$dbh->do('CREATE TABLE sec_tags (id INT PRIMARY KEY, tenant_id INT, order_id INT, name TEXT, live INT)');
$dbh->do('CREATE TABLE sec_notes (id INT PRIMARY KEY, tenant_id INT, order_id INT, body TEXT)');

$dbh->do("INSERT INTO sec_customers VALUES (1, 10, 1, 'Acme', 1), (2, 10, 2, 'Beta', 0), (3, 20, 1, 'Other', 1)");
$dbh->do("INSERT INTO sec_orders VALUES (100, 10, 1, 'us', 'ORD-100', 'open', '2020-01-01T00:00:00Z'), (101, 10, 2, 'eu', 'INT-101', 'archived', '2099-01-01T00:00:00Z'), (102, 10, 1, 'ap', 'ORD-102', 'open', '2021-01-01T00:00:00Z'), (200, 20, 3, 'us', 'ORD-200', 'open', '2020-01-01T00:00:00Z')");
$dbh->do("INSERT INTO sec_tags VALUES (1, 10, 100, 'vip', 1), (2, 10, 101, 'old', 0), (3, 10, 102, 'std', 1)");
$dbh->do("INSERT INTO sec_notes VALUES (1, 10, 100, 'hello'), (2, 10, 102, 'world')");

my $adapter = Selecto::SQLite->new( dbh => $dbh );

sub base_doc {
    my (%extra) = @_;
    return {
        schema_version => 3,
        name           => 'sec_orders',
        source         => {
            source_table => 'sec_orders',
            primary_key  => 'id',
            rows         => { tenant => 'tenant_id' },
            columns      => {
                id           => { type => 'integer', write => ['insert'] },
                tenant_id    => { type => 'integer' },
                customer_id  => { type => 'integer', write => [ 'insert', 'update' ] },
                region       => { type => 'string',  write => [ 'insert', 'update' ] },
                code         => { type => 'string',  write => [ 'insert', 'update' ] },
                status       => { type => 'string',  write => [ 'insert', 'update' ] },
                published_at => { type => 'utc_datetime', write => [ 'insert', 'update' ] },
            },
            associations => {
                customer => {
                    to          => 'customers',
                    on          => { customer_id => 'id' },
                    join        => 'left',
                    cardinality => 'one',
                },
                secret_customer => {
                    to          => 'customers',
                    on          => { customer_id => 'id' },
                    join        => 'left',
                    cardinality => 'one',
                    hidden      => $T,
                    synonyms    => ['hidden_buyer'],
                },
                tags => {
                    to          => 'tags',
                    on          => { id => 'order_id' },
                    join        => 'left',
                    cardinality => 'many',
                },
                secret_tags => {
                    to          => 'tags',
                    on          => { id => 'order_id' },
                    join        => 'left',
                    cardinality => 'many',
                    hidden      => $T,
                },
                notes => {
                    to          => 'notes',
                    on          => { id => 'order_id' },
                    join        => 'left',
                    cardinality => 'many',
                },
            },
        },
        schemas => {
            customers => {
                source_table => 'sec_customers',
                primary_key  => 'id',
                rows         => { tenant => 'tenant_id', site => 'site_id' },
                columns      => {
                    id        => { type => 'integer' },
                    tenant_id => { type => 'integer' },
                    site_id   => { type => 'integer' },
                    name      => { type => 'string' },
                    active    => { type => 'integer' },
                },
            },
            tags => {
                source_table => 'sec_tags',
                primary_key  => 'id',
                rows         => { tenant => 'tenant_id' },
                columns      => {
                    id        => { type => 'integer' },
                    tenant_id => { type => 'integer' },
                    order_id  => { type => 'integer' },
                    name      => { type => 'string' },
                    live      => { type => 'integer' },
                },
            },
            notes => {
                source_table => 'sec_notes',
                primary_key  => 'id',
                rows         => { tenant => 'tenant_id' },
                columns      => {
                    id        => { type => 'integer' },
                    tenant_id => { type => 'integer' },
                    order_id  => { type => 'integer' },
                    body      => { type => 'string' },
                },
            },
        },
        retarget => {},
        writes   => {
            insert => {},
            update => {},
            delete => {},
        },
        %extra,
    };
}

subtest 'Invariant 2: tenant and joined unbound scopes always required on reads' => sub {
    my $dom = Selecto::Domain->parse( base_doc() );

    # Missing, blank, whitespace, undef tenant refused
    is( err_code( sub { Selecto::Engine->new( domain => $dom, adapter => $adapter, scope => { tenant => '' } ) } ),
        'invalid_tenant_scope', 'empty string tenant rejected' );
    my $ws_err = err_code( sub { Selecto::Engine->new( domain => $dom, adapter => $adapter, scope => { tenant => '   ' } ) } );
    ok( $ws_err eq 'invalid_tenant_scope' || $ws_err eq 'invalid_write_context',
        "whitespace tenant rejected ($ws_err)" );
    is( err_code( sub { Selecto::Engine->new( domain => $dom, adapter => $adapter, scope => { tenant => undef } ) } ),
        'invalid_tenant_scope', 'undef tenant rejected' );

    my $no_tenant = Selecto::Engine->new( domain => $dom, adapter => $adapter );
    is( err_code( sub { $no_tenant->all( $no_tenant->query->select('id') ) } ), 'missing_tenant_scope', 'root read without tenant refused' );

    # API & Explorer also refuse without tenant
    my $handler  = Selecto::API::EngineHandler->new;
    my $explorer = Selecto::API::Explorer->new( id => 'sec_orders', publication => 'v1', clock => '2026-12-28T00:00:00Z' );
    is( err_code( sub { $handler->query( $no_tenant, { select => ['id'] } ) } ), 'missing_tenant_scope', 'EngineHandler refuses read without tenant' );
    my $exp_res = $explorer->request(
        $no_tenant,
        {
            method       => 'POST',
            path         => $explorer->base_path . '/explorer-query',
            content_type => 'application/json',
            body         => { format => 'selecto.explorer-query', format_version => 1, query => { select => ['id'] } },
        }
    );
    is( $exp_res->{status}, 403, 'Explorer refuses read without tenant with 403' );

    # Joined table has unbound scope `site` -> missing `site` scope on engine must fail closed!
    my $tenant_only = Selecto::Engine->new( domain => $dom, adapter => $adapter, scope => { tenant => 10 } );
    is(
        err_code( sub { $tenant_only->all( $tenant_only->query->select( 'id', 'customer.name' ) ) } ),
        'missing_tenant_scope',
        'joining a table with unbound scope site without engine site scope fails closed'
    );

    # With both tenant and site scopes, join succeeds and filters by site=1!
    my $both_scopes = Selecto::Engine->new( domain => $dom, adapter => $adapter, scope => { tenant => 10, site => 1 } );
    my $rows = $both_scopes->all( $both_scopes->query->select( 'id', 'customer.name' )->order_by( 'id', 'asc' ) )->{rows};
    is_deeply(
        $rows,
        [ [ 100, 'Acme' ], [ 101, undef ], [ 102, 'Acme' ] ],
        'joined unbound site scope filters customer to site=1 only'
    );

    # Document required_filters naming tenant_id NEVER waives host tenant requirement
    my $doc_rf_tenant = Selecto::Domain->parse( base_doc( required_filters => [ [ 'eq', 'tenant_id', 10 ] ] ) );
    my $eng_rf = Selecto::Engine->new( domain => $doc_rf_tenant, adapter => $adapter );
    is( err_code( sub { $eng_rf->all( $eng_rf->query->select('id') ) } ), 'missing_tenant_scope', 'document required_filters never waives host tenant' );

    # tenants: all allows cross-tenant reads and refuses explicit tenant scope
    my $all_raw = base_doc( tenants => 'all' );
    delete $all_raw->{writes};
    my $all_dom = Selecto::Domain->parse($all_raw);
    is( err_code( sub { Selecto::Engine->new( domain => $all_dom, adapter => $adapter, scope => { tenant => 10 } ) } ),
        'invalid_tenant_context', 'all-tenants domain refuses explicit tenant scope' );
    my $all_eng = Selecto::Engine->new( domain => $all_dom, adapter => $adapter );
    my $all_rows = $all_eng->all( $all_eng->query->select('id')->order_by( 'id', 'asc' ) )->{rows};
    is_deeply( [ map { $_->[0] } @$all_rows ], [ 100, 101, 102, 200 ], 'tenants: all reads across tenants' );
};

subtest 'Invariant 3: required_filters apply faithfully or fail closed with unsupported_feature' => sub {
    # 3a. not_in + starts_with + neq on reads AND writes
    my $d_ops = Selecto::Domain->parse(
        base_doc(
            required_filters => [
                [ 'not_in',      'status', ['archived'] ],
                [ 'starts_with', 'code',   'ORD-' ],
                [ 'ne',          'region', 'ap' ],
            ]
        )
    );
    my $e_ops = Selecto::Engine->new( domain => $d_ops, adapter => $adapter, scope => { tenant => 10 } );
    my $rows  = $e_ops->all( $e_ops->query->select('id')->order_by( 'id', 'asc' ) )->{rows};
    is_deeply( [ map { $_->[0] } @$rows ], [100], 'not_in + starts_with + neq required_filters enforced on reads' );

    # Write targeting row excluded by not_in/starts_with/neq required_filters must be refused
    my $u_err = err_code(
        sub {
            $e_ops->write->update
              ->assignments( status => 'open' )
              ->filter( $E->eq( 'id', 101 ) )
              ->expected_cardinality( [ 'exactly', 1 ] )
              ->execute;
        }
    );
    ok( $u_err eq 'cardinality_mismatch' || $u_err eq 'write_scope_violation',
        "update targeting row excluded by not_in/starts_with required_filters refused ($u_err)" );

    # Purely complex root required_filter (starts_with) refuses target row with
    # cardinality_mismatch (indistinguishable from a missing/other-tenant row).
    my $d_sw = Selecto::Domain->parse( base_doc( required_filters => [ [ 'starts_with', 'code', 'ORD-' ] ] ) );
    my $e_sw = Selecto::Engine->new( domain => $d_sw, adapter => $adapter, scope => { tenant => 10 } );
    is(
        err_code(
            sub {
                $e_sw->write->update
                  ->assignments( status => 'open' )
                  ->filter( $E->eq( 'id', 101 ) )
                  ->expected_cardinality( [ 'exactly', 1 ] )
                  ->execute;
            }
        ),
        'cardinality_mismatch',
        'update targeting row failing starts_with required_filter refused with cardinality_mismatch'
    );

    # 3b. context operand in eq, in, not_in, starts_with (NEVER treated as literal ['context', 'name']!)
    my $d_ctx = Selecto::Domain->parse(
        base_doc(
            required_filters => [
                [ 'in',          'region', [ 'context', 'allowed_regions' ] ],
                [ 'starts_with', 'code',   [ 'context', 'code_prefix' ] ],
            ]
        )
    );
    my $e_ctx_missing = Selecto::Engine->new( domain => $d_ctx, adapter => $adapter, scope => { tenant => 10 } );
    is( err_code( sub { $e_ctx_missing->all( $e_ctx_missing->query->select('id') ) } ), 'missing_context', 'missing context in required_filters fails closed' );

    my $e_ctx = Selecto::Engine->new(
        domain  => $d_ctx,
        adapter => $adapter,
        scope   => { tenant => 10 },
        context => { allowed_regions => [ 'us', 'eu' ], code_prefix => 'ORD-' },
    );
    my $ctx_rows = $e_ctx->all( $e_ctx->query->select('id')->order_by( 'id', 'asc' ) )->{rows};
    is_deeply( [ map { $_->[0] } @$ctx_rows ], [100], 'in/starts_with with context operand in required_filters works faithfully' );

    # Empty context array for `in` matches nothing (fail-closed)
    my $e_ctx_empty = Selecto::Engine->new(
        domain  => $d_ctx,
        adapter => $adapter,
        scope   => { tenant => 10 },
        context => { allowed_regions => [], code_prefix => 'ORD-' },
    );
    is_deeply( $e_ctx_empty->all( $e_ctx_empty->query->select('id') )->{rows}, [], 'empty context array in required_filters `in` returns no rows' );

    # 3c. Clock-dependent required_filters (date_shortcut and temporal_delta to now) refuse caller `as_of`!
    my $d_date = Selecto::Domain->parse(
        base_doc(
            required_filters => [ [ 'date_shortcut', 'published_at', 'today' ] ],
        )
    );
    my $e_date = Selecto::Engine->new( domain => $d_date, adapter => $adapter, scope => { tenant => 10 } );
    is(
        err_code( sub { $e_date->all( $e_date->query->select('id')->as_of('2020-01-01T12:00:00Z') ) } ),
        'unsupported_feature',
        'query setting as_of is refused with unsupported_feature when required_filters uses date_shortcut'
    );

    my $now_doc = base_doc(
        required_filters => [ [ 'gte', 'days_since_published', 0 ] ],
    );
    $now_doc->{source}{columns}{days_since_published} = {
        type     => 'decimal',
        computed => {
            kind => 'temporal_delta',
            from => 'published_at',
            to   => 'now',
            unit => 'day',
        },
    };
    my $d_now = Selecto::Domain->parse($now_doc);
    my $e_now = Selecto::Engine->new( domain => $d_now, adapter => $adapter, scope => { tenant => 10 } );
    my $now_rows = $e_now->all( $e_now->query->select('id')->order_by( 'id', 'asc' ) )->{rows};
    is_deeply( [ map { $_->[0] } @$now_rows ], [ 100, 102 ], 'temporal_delta to now required_filter excludes future row 101' );

    is(
        err_code( sub { $e_now->all( $e_now->query->select('id')->as_of('2099-12-31T00:00:00Z') ) } ),
        'unsupported_feature',
        'query setting as_of is refused with unsupported_feature when required_filters references computed column using now'
    );

    # 3d. Unenforceable required_filters NEVER silently dropped — fail closed with unsupported_feature on reads & writes!
    for my $case (
        [
            'two to-many associations outside exists',
            [ [ 'and', [ [ 'eq', 'tags.live', 1 ], [ 'eq', 'notes.body', 'hello' ] ] ] ]
        ],
        [
            'or mixing root and to-many association outside exists',
            [ [ 'or', [ [ 'eq', 'status', 'open' ], [ 'eq', 'tags.live', 1 ] ] ] ]
        ],
      )
    {
        my ( $label, $rfs ) = @$case;
        my $d_bad = Selecto::Domain->parse( base_doc( required_filters => $rfs ) );
        my $e_bad = Selecto::Engine->new( domain => $d_bad, adapter => $adapter, scope => { tenant => 10 } );
        is(
            err_code( sub { $e_bad->all( $e_bad->query->select('id') ) } ),
            'unsupported_feature',
            "read fails closed with unsupported_feature for: $label"
        );
        is(
            err_code(
                sub {
                    $e_bad->write->update
                      ->assignments( status => 'closed' )
                      ->filter( $E->eq( 'id', 100 ) )
                      ->expected_cardinality( [ 'exactly', 1 ] )
                      ->execute;
                }
            ),
            'unsupported_feature',
            "write fails closed with unsupported_feature for: $label"
        );
    }

    # Negating along to-many association is rejected even earlier at domain parse time
    isnt(
        err_code( sub { Selecto::Domain->parse( base_doc( required_filters => [ [ 'not', [ 'eq', 'tags.live', 1 ] ] ] ) ) } ),
        'ok',
        'not wrapping to-many association outside exists fails closed at parse time'
    );
};

subtest 'Invariant 4: hidden associations closed everywhere for callers, open for author required_filters' => sub {
    my $dom = Selecto::Domain->parse( base_doc() );
    my $eng = Selecto::Engine->new( domain => $dom, adapter => $adapter, scope => { tenant => 10, site => 1 } );

    for my $case (
        [ 'select field behind hidden to-one',      sub { $eng->all( $eng->query->select('secret_customer.name') ) } ],
        [ 'filter field behind hidden to-one',      sub { $eng->all( $eng->query->select('id')->where( $E->eq( 'secret_customer.name', 'Acme' ) ) ) } ],
        [ 'order by field behind hidden to-one',    sub { $eng->all( $eng->query->select('id')->order_by( 'secret_customer.name', 'asc' ) ) } ],
        [ 'group by field behind hidden to-one',    sub { $eng->all( $eng->query->select( $E->count )->group_by('secret_customer.name') ) } ],
        [ 'exists on hidden association',           sub { $eng->all( $eng->query->select('id')->where( $E->exists('secret_customer') ) ) } ],
        [ 'exists on hidden to-many association',   sub { $eng->all( $eng->query->select('id')->where( $E->exists( 'secret_tags', $E->eq( 'live', 1 ) ) ) ) } ],
        [ 'related_collection on hidden to-many',   sub { $eng->all( $eng->query->select( 'id', $E->related_collection( 'secret_tags', ['name'] ) ) ) } ],
        [ 'related_rows on hidden to-one',          sub { $eng->all( $eng->query->select( 'id', $E->related_rows( 'secret_customer', ['name'] ) ) ) } ],
        [ 'retarget to hidden to-one association',  sub { $eng->all( $eng->query->select('id')->retarget('secret_customer')->select('name') ) } ],
        [ 'retarget to hidden to-many association', sub { $eng->all( $eng->query->select('id')->retarget('secret_tags')->select('name') ) } ],
      )
    {
        my ( $label, $fn ) = @$case;
        is( err_code($fn), 'hidden_association', "core refuses $label with hidden_association" );
    }

    # Domain->resolve_term excludes hidden associations and fields behind them
    is_deeply( $dom->resolve_term('hidden_buyer'), [], 'resolve_term omits hidden association synonym' );
    ok( !$dom->field_is_public('secret_customer.name'), 'field_is_public returns false behind hidden association' );

    # Explorer omits hidden associations from fields, collections, and retargets
    my $explorer = Selecto::API::Explorer->new( id => 'sec_orders', publication => 'v1', clock => '2026-12-28T00:00:00Z' );
    my $features = $explorer->features($eng);
    ok( !( grep { index( $_->{id}, 'secret_' ) == 0 } @{ $features->{fields} } ),
        'Explorer features omits all fields behind hidden associations' );
    ok( !( grep { $_->{id} eq 'secret_tags' } @{ $features->{collections} // [] } ),
        'Explorer features omits hidden to-many association from collections' );

    # Author-authored required_filters CAN still traverse a hidden association internally
    my $d_auth = Selecto::Domain->parse(
        base_doc( required_filters => [ [ 'eq', 'secret_customer.active', 1 ] ] )
    );
    my $e_auth = Selecto::Engine->new( domain => $d_auth, adapter => $adapter, scope => { tenant => 10, site => 1 } );
    my $arows = $e_auth->all( $e_auth->query->select('id')->order_by( 'id', 'asc' ) )->{rows};
    is_deeply( [ map { $_->[0] } @$arows ], [ 100, 102 ], 'author required_filters can read through hidden association' );
};

done_testing;
