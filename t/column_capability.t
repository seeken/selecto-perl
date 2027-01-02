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
use Selecto::Write::Expression  ();
use Selecto::API::EngineHandler ();
use Selecto::API::Explorer      ();

# Column `capability` must withhold a column from callers who lack that
# capability across every read clause, joined table, retarget, query library
# projection/ordering/view, Explorer/API surface, CompileCache, QueryBinding,
# and write returning/predicate/expression, while allowing domain-authored
# required_filters, required_order_by, computed columns, and fixed segments
# to use it internally.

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
$dbh->do('CREATE TABLE cc_customers (id INT PRIMARY KEY, tenant_id INT, name TEXT, credit_score INT)');
$dbh->do('CREATE TABLE cc_orders (id INT PRIMARY KEY, tenant_id INT, customer_id INT, status TEXT, total INT, margin INT, secret_rank INT)');
$dbh->do('CREATE TABLE cc_lines (id INT PRIMARY KEY, tenant_id INT, order_id INT, sku TEXT, unit_cost INT)');

$dbh->do("INSERT INTO cc_customers VALUES (1, 10, 'Acme', 820), (2, 10, 'Beta', 610)");
$dbh->do("INSERT INTO cc_orders VALUES (100, 10, 1, 'open', 500, 120, 2), (101, 10, 2, 'open', 300, 40, 1), (102, 10, 1, 'closed', 900, 5, 3)");
$dbh->do("INSERT INTO cc_lines VALUES (1, 10, 100, 'A1', 50), (2, 10, 100, 'A2', 75), (3, 10, 101, 'B1', 90)");

my $adapter = Selecto::SQLite->new( dbh => $dbh );

sub make_doc {
    my (%extra) = @_;
    return {
        schema_version => 3,
        name           => 'cc_orders',
        capabilities   => {
            finance_read => { operations => ['select'] },
            credit_read  => { operations => ['select'] },
            rank_read    => { operations => ['select'] },
        },
        source => {
            source_table => 'cc_orders',
            primary_key  => 'id',
            rows         => { tenant => 'tenant_id' },
            columns      => {
                id          => { type => 'integer', write => ['insert'] },
                tenant_id   => { type => 'integer' },
                customer_id => { type => 'integer', write => [ 'insert', 'update' ] },
                status      => { type => 'string',  write => [ 'insert', 'update' ] },
                total       => { type => 'integer', write => [ 'insert', 'update' ] },
                margin      => {
                    type       => 'integer',
                    capability => 'finance_read',
                    synonyms   => ['profit_margin'],
                    write      => [ 'insert', 'update' ],
                },
                secret_rank => {
                    type       => 'integer',
                    capability => 'rank_read',
                    write      => [ 'insert', 'update' ],
                },
                margin_tier => {
                    type     => 'string',
                    computed => {
                        kind       => 'expression',
                        expression => [
                            'case',
                            [ [ 'gte', 'margin', 100 ], [ 'literal', 'high', 'string' ] ],
                            [ 'else', [ 'literal', 'low', 'string' ] ],
                        ],
                    },
                },
            },
            associations => {
                customer => {
                    to          => 'customers',
                    on          => { customer_id => 'id' },
                    join        => 'left',
                    cardinality => 'one',
                },
                lines => {
                    to          => 'lines',
                    on          => { id => 'order_id' },
                    join        => 'left',
                    cardinality => 'many',
                },
            },
        },
        schemas => {
            customers => {
                source_table => 'cc_customers',
                primary_key  => 'id',
                rows         => { tenant => 'tenant_id' },
                columns      => {
                    id           => { type => 'integer' },
                    tenant_id    => { type => 'integer' },
                    name         => { type => 'string' },
                    credit_score => { type => 'integer', capability => 'credit_read' },
                },
            },
            lines => {
                source_table => 'cc_lines',
                primary_key  => 'id',
                rows         => { tenant => 'tenant_id' },
                columns      => {
                    id        => { type => 'integer' },
                    tenant_id => { type => 'integer' },
                    order_id  => { type => 'integer' },
                    sku       => { type => 'string' },
                    unit_cost => { type => 'integer', capability => 'finance_read' },
                },
            },
        },
        default_selected  => [ 'id', 'status', 'margin' ],
        required_filters  => [ [ 'gte', 'margin', 10 ] ],
        required_order_by => [ [ 'secret_rank', 'asc' ] ],
        retarget          => {
            targets => {
                customer => { label => 'Customer', default_selected => [ 'id', 'name' ] },
                lines    => { label => 'Lines',    default_selected => [ 'id', 'sku' ] },
            },
        },
        query_library => {
            projections => {
                summary   => { fields => [ 'id', 'status' ] },
                financial => { fields => [ 'id', 'margin' ] },
            },
            orderings => {
                by_id     => { order_by => [ [ 'id', 'asc' ] ] },
                by_margin => { order_by => [ [ 'margin', 'desc' ] ] },
            },
            segments => {
                high_margin => { filters => [ [ 'gte', 'margin', 100 ] ] },
                probe_margin => {
                    parameters => { floor => { type => 'integer' } },
                    filters    => [ [ 'gte', 'margin', [ 'param', 'floor' ] ] ],
                },
            },
            views => {
                high_margin_view => { projection => 'summary', segments => ['high_margin'] },
                finance_view     => { projection => 'financial' },
                margin_sorted    => { projection => 'summary', ordering => 'by_margin' },
            },
        },
        writes => {
            insert => { returning => 'all' },
            update => { returning => 'all' },
            delete => {},
        },
        %extra,
    };
}

my $domain = Selecto::Domain->parse( make_doc() );
my $eng_none = Selecto::Engine->new(
    domain        => $domain,
    adapter       => $adapter,
    scope         => { tenant => 10 },
    compile_cache => 1,
);
my $eng_fin = $eng_none->with_capabilities('finance_read');
my $eng_all = $eng_none->with_capabilities( [ 'finance_read', 'credit_read', 'rank_read' ] );

subtest 'with_capabilities validation and domain visibility helpers' => sub {
    is( err_code( sub { $domain->with_capabilities('') } ),           'invalid_domain', 'empty capability name refused' );
    is( err_code( sub { $domain->with_capabilities( [undef] ) } ),    'invalid_domain', 'undef capability refused' );
    is( err_code( sub { $domain->with_capabilities( { a => 1 } ) } ), 'invalid_domain', 'hashref capability refused' );
    is(
        err_code( sub { Selecto::Engine->new( domain => $domain, adapter => $adapter, scope => { tenant => 10 }, capabilities => 'finance_read' ) } ),
        'invalid_domain',
        'non-array capabilities on Engine->new refused'
    );

    ok( !$domain->field_is_public('margin'),                'default domain withholds capability column' );
    ok( !$domain->field_is_public('customer.credit_score'), 'default domain withholds joined capability column' );
    ok( $domain->field_is_public('margin_tier'),            'computed column reading capability column stays public' );
    is( $domain->lacked_capability('margin'), 'finance_read', 'lacked_capability reports missing capability' );

    my $dom_fin = $domain->with_capabilities('finance_read');
    ok( $dom_fin->field_is_public('margin'),                'with_capabilities grants access to matching column' );
    ok( !$dom_fin->field_is_public('customer.credit_score'), 'with_capabilities does not grant unrelated capability' );
    is_deeply( $domain->resolve_term('profit_margin'), [], 'resolve_term omits capability-gated synonym without cap' );
    is_deeply(
        $dom_fin->resolve_term('profit_margin'),
        [ { kind => 'field', path => 'margin' } ],
        'resolve_term includes capability-gated synonym with cap'
    );

    # Engine->new inherits capabilities already attached to a Domain
    my $inherited = Selecto::Engine->new( domain => $dom_fin, adapter => $adapter, scope => { tenant => 10 } );
    is_deeply( $inherited->capabilities, ['finance_read'], 'Engine->new inherits Domain->with_capabilities' );
};

subtest 'caller without capability is refused in every query clause' => sub {
    my @refused = (
        [ 'select root',              sub { $eng_none->all( $eng_none->query->select('id', 'margin') ) } ],
        [ 'select aggregate',         sub { $eng_none->all( $eng_none->query->select( $E->sum('margin') ) ) } ],
        [ 'select value expr',        sub { $eng_none->all( $eng_none->query->select( $E->value( [ 'add', [ 'field', 'margin' ], [ 'literal', 1, 'integer' ] ] ) ) ) } ],
        [ 'filter eq',                sub { $eng_none->all( $eng_none->query->select('id')->where( $E->eq( 'margin', 120 ) ) ) } ],
        [ 'filter or',                sub { $eng_none->all( $eng_none->query->select('id')->where( $E->any( [ $E->eq( 'id', 100 ), $E->gt( 'margin', 10 ) ] ) ) ) } ],
        [ 'group_by plain',           sub { $eng_none->all( $eng_none->query->select('margin', $E->count)->group_by('margin') ) } ],
        [ 'group_by value expr',      sub { $eng_none->all( $eng_none->query->select( $E->count )->group_by( $E->value( [ 'add', [ 'field', 'margin' ], [ 'literal', 0, 'integer' ] ] ) ) ) } ],
        [ 'order_by plain',           sub { $eng_none->all( $eng_none->query->select('id')->order_by( 'margin', 'asc' ) ) } ],
        [ 'order_by value expr',      sub { $eng_none->all( $eng_none->query->select('id')->order_by( $E->value( [ 'add', [ 'field', 'margin' ], [ 'literal', 0, 'integer' ] ] ), 'asc' ) ) } ],
        [ 'joined table select',      sub { $eng_none->all( $eng_none->query->select('id', 'customer.credit_score') ) } ],
        [ 'joined table filter',      sub { $eng_none->all( $eng_none->query->select('id')->where( $E->gt( 'customer.credit_score', 700 ) ) ) } ],
        [ 'exists filter',            sub { $eng_none->all( $eng_none->query->select('id')->where( $E->exists( 'lines', $E->gt( 'unit_cost', 60 ) ) ) ) } ],
        [ 'related_collection field', sub { $eng_none->all( $eng_none->query->select( 'id', $E->related_collection( 'lines', [ 'sku', 'unit_cost' ] ) ) ) } ],
        [ 'related_collection filter',sub { $eng_none->all( $eng_none->query->select( 'id', $E->related_collection( 'lines', ['sku'], filters => [ [ 'unit_cost', 50 ] ] ) ) ) } ],
        [ 'related_collection order', sub { $eng_none->all( $eng_none->query->select( 'id', $E->related_collection( 'lines', ['sku'], order_by => [ [ 'unit_cost', 'asc' ] ] ) ) ) } ],
        [ 'retarget target select',   sub { $eng_none->all( $eng_none->query->select('id')->retarget('customer')->select('credit_score') ) } ],
        [ 'retarget context filter',  sub { $eng_none->all( $eng_none->query->where( $E->gt( 'margin', 50 ) )->retarget('customer')->select('name') ) } ],
        [ 'named projection',         sub { $eng_none->all( $eng_none->apply_projection( $eng_none->query, 'financial' ) ) } ],
        [ 'named ordering',           sub { $eng_none->all( $eng_none->apply_ordering( $eng_none->query->select('id'), 'by_margin' ) ) } ],
        [ 'named view projection',    sub { $eng_none->all( $eng_none->apply_view( $eng_none->query, 'finance_view' ) ) } ],
        [ 'named view ordering',      sub { $eng_none->all( $eng_none->apply_view( $eng_none->query, 'margin_sorted' ) ) } ],
        [ 'parameterized segment',    sub { $eng_none->all( $eng_none->apply_segment( $eng_none->query->select('id'), 'probe_margin', { floor => 50 } ) ) } ],
    );
    for my $case (@refused) {
        my ( $label, $fn ) = @$case;
        is( err_code($fn), 'hidden_field', "without capability: $label refused with hidden_field" );
    }
};

subtest 'author-authored required_filters, required_order_by, computed, default_selected, and fixed segments still work' => sub {
    # default_selected omits margin, required_filters filters out id=102 (margin=5 < 10), required_order_by orders by secret_rank (101 then 100)
    my $res = $eng_none->all( $eng_none->query );
    is_deeply( $res->{columns}, [ 'id', 'status' ], 'default_selected omits capability-gated column margin' );
    is_deeply(
        $res->{rows},
        [ [ 101, 'open' ], [ 100, 'open' ] ],
        'required_filters and required_order_by on capability columns still apply internally'
    );

    # Computed column reading margin works for caller without finance_read
    my $comp = $eng_none->all( $eng_none->query->select( 'id', 'margin_tier' ) );
    is_deeply(
        $comp->{rows},
        [ [ 101, 'low' ], [ 100, 'high' ] ],
        'computed column referencing capability-gated column works'
    );

    # Fixed author segment works even when combined with caller .where(...)
    my $seg = $eng_none->all(
        $eng_none->apply_segment( $eng_none->query->select('id'), 'high_margin' )
          ->where( $E->eq( 'status', 'open' ) )
    );
    is_deeply( $seg->{rows}, [ [100] ], 'fixed segment on capability column works alongside caller where' );

    # Fixed view segment works
    my $view = $eng_none->all( $eng_none->apply_view( $eng_none->query, 'high_margin_view' ) );
    is_deeply( $view->{rows}, [ [ 100, 'open' ] ], 'view with fixed segment on capability column works' );
};

subtest 'required_selected with capability refused when grouped in core QueryPolicy' => sub {
    my $rs_doc = make_doc( required_selected => ['margin'] );
    my $rs_eng = Selecto::Engine->new(
        domain  => Selecto::Domain->parse($rs_doc),
        adapter => $adapter,
        scope   => { tenant => 10 },
    );
    my $detail = $rs_eng->all( $rs_eng->query->select('id') );
    is_deeply( $detail->{columns}, ['id'], 'detail query omits capability-gated required_selected' );
    is(
        err_code( sub { $rs_eng->all( $rs_eng->query->select( 'status', $E->count )->group_by('status') ) } ),
        'hidden_field',
        'grouped query refuses when required_selected needs a lacking capability'
    );
};

subtest 'caller WITH capability can access gated columns everywhere' => sub {
    my $res = $eng_all->all(
        $eng_all->query->select( 'id', 'margin', 'customer.credit_score' )
          ->where( $E->gt( 'margin', 50 ) )
          ->order_by( 'margin', 'desc' )
    );
    is_deeply( $res->{rows}, [ [ 100, 120, 820 ] ], 'caller with capabilities reads and filters gated columns' );

    my $def = $eng_fin->all( $eng_fin->query );
    is_deeply( $def->{columns}, [ 'id', 'status', 'margin' ], 'default_selected includes margin for finance_read caller' );

    my $ret = $eng_all->all( $eng_all->query->select('id')->retarget('customer')->select( 'name', 'credit_score' )->order_by( 'credit_score', 'desc' ) );
    is_deeply( $ret->{rows}, [ [ 'Acme', 820 ], [ 'Beta', 610 ] ], 'retarget with credit_read reads credit_score' );

    my $ord = $eng_fin->all( $eng_fin->apply_view( $eng_fin->query, 'margin_sorted' ) );
    is_deeply( $ord->{rows}, [ [ 101, 'open' ], [ 100, 'open' ] ], 'view with margin ordering works for finance_read caller' );
};

subtest 'CompileCache and QueryBinding isolate caller capabilities' => sub {
    # Warm compile cache with finance_read caller first
    my $q_fin = $eng_fin->query->select( 'id', 'margin' );
    my $ok    = $eng_fin->all($q_fin);
    is( scalar( @{ $ok->{rows} } ), 2, 'cached query runs for finance_read caller' );

    # Caller without finance_read running identical shape must NOT get cached hit
    is(
        err_code( sub { $eng_none->all( $eng_none->query->select( 'id', 'margin' ) ) } ),
        'hidden_field',
        'CompileCache does not leak cached plan across capabilities'
    );

    # Query built on finance_read engine cannot execute on engine without capabilities
    my $binding_err = err_code( sub { $eng_none->all($q_fin) } );
    ok( $binding_err ne 'ok', "QueryBinding refuses cross-capability query execution ($binding_err)" );
};

subtest 'Explorer and EngineHandler enforce column capabilities' => sub {
    my $explorer = Selecto::API::Explorer->new(
        id          => 'cc_orders',
        publication => 'v1',
        clock       => '2026-12-28T00:00:00Z',
    );
    my $feat_none = $explorer->features($eng_none);
    my %ids_none  = map { $_->{id} => 1 } @{ $feat_none->{fields} };
    ok( !$ids_none{margin},                  'Explorer features omits margin without capability' );
    ok( !$ids_none{'customer.credit_score'}, 'Explorer features omits customer.credit_score without capability' );
    is_deeply( $feat_none->{required_order_by}, [], 'Explorer features omits secret_rank from required_order_by without capability' );

    my $feat_all = $explorer->features($eng_all);
    my %ids_all  = map { $_->{id} => 1 } @{ $feat_all->{fields} };
    ok( $ids_all{margin},                  'Explorer features includes margin with capability' );
    ok( $ids_all{'customer.credit_score'}, 'Explorer features includes customer.credit_score with capability' );
    is_deeply(
        $feat_all->{required_order_by},
        [ { field => 'secret_rank', direction => 'asc' } ],
        'Explorer features includes secret_rank in required_order_by with capability'
    );

    my $handler = Selecto::API::EngineHandler->new( filter_groups => 1, aggregate_selections => 1 );
    is( err_code( sub { $handler->query( $eng_none, { select => [ 'id', 'margin' ] } ) } ),   'hidden_field', 'EngineHandler select refuses margin without cap' );
    is( err_code( sub { $handler->query( $eng_none, { select => ['id'], ordering => 'by_margin' } ) } ), 'hidden_field', 'EngineHandler named ordering refuses margin without cap' );
    is( err_code( sub { $handler->query( $eng_none, { view => 'margin_sorted' } ) } ),        'hidden_field', 'EngineHandler view ordering refuses margin without cap' );
    is( err_code( sub { $handler->resource( $eng_none, { id => 100, fields => ['margin'] } ) } ), 'hidden_field', 'EngineHandler resource refuses margin without cap' );

    my $api_ok = $handler->query( $eng_fin, { select => [ 'id', 'margin' ], ordering => 'by_margin' } );
    is( scalar( @{ $api_ok->{rows} } ), 2, 'EngineHandler allows margin with finance_read' );
};

subtest 'write returning and write predicates enforce column capabilities' => sub {
    # Explicit returning of capability column refused without capability
    is(
        err_code(
            sub {
                $eng_none->write->insert
                  ->assignments( id => 200, customer_id => 1, status => 'open', total => 100, margin => 25, secret_rank => 4 )
                  ->returning( 'id', 'margin' )
                  ->execute;
            }
        ),
        'hidden_field',
        'write returning explicitly naming capability-gated column refused'
    );

    # Assigning a capability-gated column without its capability is refused
    # even when capabilities.<cap>.operations lists only ['select'].
    is(
        err_code(
            sub {
                $eng_none->write->insert
                  ->assignments( id => 200, customer_id => 1, status => 'open', total => 100, margin => 25 )
                  ->execute;
            }
        ),
        'hidden_field',
        'write assigning capability-gated column refused without capability (even with operations: [select])'
    );

    # Default returning => 'all' omits capability-gated columns for caller without capability
    my $upd_none = $eng_none->write->update
      ->assignments( status => 'packed' )
      ->filter( $E->eq( 'id', 100 ) )
      ->expected_cardinality( [ 'exactly', 1 ] )
      ->execute;
    my $row_none = $upd_none->values;
    ok( exists $row_none->{id} && exists $row_none->{status}, 'returning all includes public columns' );
    ok( !exists $row_none->{margin},      'returning all omits margin without finance_read' );
    ok( !exists $row_none->{secret_rank}, 'returning all omits secret_rank without rank_read' );
    $dbh->do("UPDATE cc_orders SET status = 'open' WHERE id = 100");

    # Caller WITH finance_read gets margin in returning => 'all' and explicit returning
    my $ins_fin = $eng_fin->write->insert
      ->assignments( id => 202, customer_id => 1, status => 'open', total => 200, margin => 60 )
      ->execute;
    my $row_fin = $ins_fin->values;
    is( $row_fin->{margin}, 60, 'returning all includes margin with finance_read' );
    ok( !exists $row_fin->{secret_rank}, 'returning all still omits secret_rank without rank_read' );

    my $ins_fin_explicit = $eng_fin->write->insert
      ->assignments( id => 203, customer_id => 1, status => 'open', total => 210, margin => 65 )
      ->returning( 'id', 'margin' )
      ->execute;
    is( $ins_fin_explicit->values->{margin}, 65, 'explicit returning includes margin with finance_read' );

    # Write filter probing capability-gated column refused without capability
    is(
        err_code(
            sub {
                $eng_none->write->update
                  ->assignments( status => 'closed' )
                  ->filter( $E->eq( 'margin', 60 ) )
                  ->expected_cardinality( [ 'exactly', 1 ] )
                  ->execute;
            }
        ),
        'hidden_field',
        'write filter probing capability-gated column refused'
    );

    # Write mutation expression reading capability-gated column refused without capability
    is(
        err_code(
            sub {
                my $cmd = $eng_none->write_command(
                    operation      => 'update',
                    assignments    => { total => Selecto::Write::Expression->add( Selecto::Write::Expression->field('margin'), 10 ) },
                    predicate      => $E->eq( 'id', 202 ),
                    expected_count => 1,
                );
                $eng_none->execute_write($cmd);
            }
        ),
        'hidden_field',
        'write mutation expression reading capability-gated column refused'
    );
};

done_testing;
