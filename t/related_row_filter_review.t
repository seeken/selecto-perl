use 5.034;
use strict;
use warnings;
use Test::More;
use Scalar::Util qw(blessed);
use Storable     qw(dclone);
use DBI          ();
use Selecto;
use lib 't/lib';
use TestSelecto;
use Selecto::API                ();
use Selecto::API::EngineHandler ();
use Selecto::QueryLibrary       ();

my $E = 'Selecto::Expression';

sub code_of {
    my ($fn) = @_;
    return 'ok' if eval { $fn->(); 1 };
    my $error = $@;
    return "DIE:$error" unless blessed($error) && $error->isa('Selecto::Error');
    return $error->code;
}

sub relation {
    my ( $table, $fields, %extra ) = @_;
    return {
        source_table => $table,
        primary_key  => 'id',
        fields       => [ sort keys %$fields ],
        columns => { map { $_ => { type => $fields->{$_} } } keys %$fields },
        associations => {},
        %extra
    };
}

sub document {
    return {
        schema_version => 1,
        name           => 'People',
        source         => relation(
            'rr_people',
            { id => 'integer', name => 'string', tenant_id => 'integer' },
            tenant_field => 'tenant_id',
            associations => {
                orders => {
                    queryable   => 'order',
                    owner_key   => 'id',
                    related_key => 'person_id'
                },
                open_orders => {
                    queryable   => 'order',
                    owner_key   => 'id',
                    related_key => 'person_id',
                    where       => { state => 'open' }
                },
            }
        ),
        schemas => {
            order => relation(
                'rr_orders',
                {
                    id        => 'integer',
                    person_id => 'integer',
                    total     => 'decimal',
                    state     => 'string',
                    tenant_id => 'integer'
                },
                tenant_field => 'tenant_id',
                associations => {
                    person => {
                        queryable   => 'person',
                        owner_key   => 'person_id',
                        related_key => 'id'
                    }
                }
            ),
            person => relation(
                'rr_people',
                { id => 'integer', name => 'string', tenant_id => 'integer' },
                tenant_field => 'tenant_id',
                associations => {
                    orders => {
                        queryable   => 'order',
                        owner_key   => 'id',
                        related_key => 'person_id'
                    }
                }
            ),
        },
        joins  => {},
        writes => {
            operations => { update => { enabled   => 1, bulk => 1 } },
            fields     => { name   => { updatable => 1 } }
        },
    };
}
my $backend = $ENV{SELECTO_RRF_REVIEW_BACKEND} // 'sqlite';
my $dbh;
if ( $backend eq 'postgresql' ) {
    require TestPostgreSQL;
    $dbh = TestPostgreSQL->connect;
}
else {
    $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
        { RaiseError => 1, PrintError => 0 } );
}
$dbh->do( ( $backend eq 'postgresql' ? 'CREATE TEMP TABLE' : 'CREATE TABLE' )
    . ' rr_people (id INTEGER PRIMARY KEY, name TEXT, tenant_id INTEGER)' );
$dbh->do( ( $backend eq 'postgresql' ? 'CREATE TEMP TABLE' : 'CREATE TABLE' )
    . ' rr_orders (id INTEGER, person_id INTEGER, total DECIMAL, state TEXT, tenant_id INTEGER)'
);
$dbh->do(
    "INSERT INTO rr_people VALUES (1,'Ada',1),(2,'Grace',2),(3,'Empty',1)");
$dbh->do(
"INSERT INTO rr_orders VALUES (101,1,12.5,'open',1),(102,1,7.5,'closed',1),(103,2,20,'open',2),(104,1,100,'closed',1)"
);

sub engine {
    my ( $doc, %args ) = @_;
    return Selecto::Engine->new(
        domain  => Selecto::Domain->parse( $doc // document() ),
        adapter => Selecto->adapter( $backend => ( dbh => $dbh ) ),
        %args
    );
}

sub fetch {
    my ( $eng, $filter ) = @_;
    return $eng->all(
        $eng->query->select('id')->where($filter)->order_by('id') )->{rows};
}
subtest 'inner joins cannot preserve unreachable targets' => sub {
    for my $type (qw(left inner right full)) {
        my $doc = document();
        $doc->{joins}{orders} =
          { type => 'left', joins => { person => { type => $type } } };
        my $eng = engine($doc);
        is_deeply(
            fetch(
                $eng, $E->exists( 'orders', $E->eq( 'person.name', 'Empty' ) )
            ),
            [],
            "$type cannot invent a reached child"
        );
        $doc->{source}{associations}{orders}{where} = { state => 'NEVER' };
        $eng = engine( $doc, scope => { tenant => 1 } );
        is_deeply(
            fetch(
                $eng, $E->exists( 'orders', $E->eq( 'person.name', 'Grace' ) )
            ),
            [],
            "$type keeps path policy and tenant boundary"
        );
    }
};
subtest 'CASE has its own join scope' => sub {
    my $eng  = engine();
    my $case = $E->value(
        [
            'case',
            [ [ 'exists', 'orders', [ 'gt', 'total', 5 ] ], [ 'literal', 1 ] ],
            [ 'else',                                       [ 'literal', 0 ] ]
        ]
    );
    is_deeply(
        $eng->all(
            $eng->query->select( 'id', $case->as('has_order') )->order_by('id')
        )->{rows},
        [ [ 1, 1 ], [ 2, 1 ], [ 3, 0 ] ],
        'selection preserves one row per root'
    );
    is_deeply(
        $eng->all(
            $eng->query->select( $E->count->as('n') )
              ->where( $E->eq( $case, 1 ) )
        )->{rows},
        [ [2] ],
        'CASE count is not inflated'
    );
    my $doc = document();
    $doc->{source}{columns}{has_order} = {
        type     => 'integer',
        computed =>
          { kind => 'expression', expression => $case->arguments->[0] }
    };
    push @{ $doc->{source}{fields} }, 'has_order';
    $eng = engine($doc);
    is_deeply(
        $eng->all( $eng->query->select( 'id', 'has_order' )->order_by('id') )
          ->{rows},
        [ [ 1, 1 ], [ 2, 1 ], [ 3, 0 ] ],
        'computed CASE also preserves grain'
    );
};
subtest 'aggregate WHERE exists correlates to each aggregated child' => sub {
    my $doc = document();

    # Only order 101 has total >10 and an owner with name Ada. 102 fails total;
    # 104 is deliberately not eligible via its outer aggregate policy.
    $doc->{source}{associations}{orders}{where} = { state => 'open' };
    $doc->{source}{columns}{targeted} = {
        type     => 'integer',
        computed => {
            kind        => 'association_aggregate',
            association => 'orders',
            function    => 'count',
            field       => 'id',
            where       => [
                'and',
                [ 'gt',     'total',  10 ],
                [ 'exists', 'person', [ 'eq', 'name', 'Ada' ] ]
            ]
        }
    };
    push @{ $doc->{source}{fields} }, 'targeted';
    my $eng = engine($doc);
    is_deeply(
        $eng->all( $eng->query->select( 'id', 'targeted' )->order_by('id') )
          ->{rows},
        [ [ 1, 1 ], [ 2, undef ], [ 3, undef ] ],
        'child-relative WHERE'
    );

    # Give orders a self edge: only order 101 reaches a qualifying witness.
    $doc->{schemas}{order}{associations}{self} =
      { queryable => 'order', owner_key => 'id', related_key => 'id' };
    $doc->{source}{columns}{targeted}{computed}{where} =
      [ 'exists', 'self', [ 'gt', 'total', 10 ] ];
    $eng = engine($doc);
    is_deeply(
        $eng->all( $eng->query->select( 'id', 'targeted' )->order_by('id') )
          ->{rows},
        [ [ 1, 1 ], [ 2, 1 ], [ 3, undef ] ],
        'conditioned EXISTS counts eligible children'
    );
    $doc->{source}{associations}{orders}{where} = { state => 'closed' };
    $eng = engine($doc);
    is_deeply(
        $eng->all( $eng->query->select( 'id', 'targeted' )->order_by('id') )
          ->{rows},
        [ [ 1, 1 ], [ 2, undef ], [ 3, undef ] ],
        'one of two closed children qualifies'
    );
};
subtest 'public dotted fields cannot traverse withheld hops' => sub {
    my $doc = document();
    $doc->{schemas}{person}{redact_fields} = [qw(id name tenant_id)];
    my $eng     = engine( $doc, scope => { tenant => 1 } );
    my $handler = Selecto::API::EngineHandler->new( engine => $eng );
    for my $ast (
        [ 'exists', 'orders.person.orders', [ 'gt', 'total', 50 ] ],
        [ 'exists', 'orders', [ 'gt', 'person.orders.total', 50 ] ],
        [ 'exists', 'orders', [ 'eq', 'person.missing',      1 ] ]
      )
    {
        is(
            code_of(
                sub {
                    $handler->query( $eng,
                        { select => ['id'], filters => [$ast] } );
                }
            ),
            'invalid_query',
            'withheld/malformed hop refuses at the handler'
        );
    }
};
subtest 'one request budget includes portable and object filters' => sub {
    require Selecto::Limits;
    my $limits  = Selecto::Limits->new( max_parameter_bytes => 10 );
    my $eng     = engine( undef, limits => $limits );
    my $handler = Selecto::API::EngineHandler->new(
        engine        => $eng,
        limits        => $limits,
        filter_groups => 1
    );
    for my $filters (
        [ [ 'eq', 'name', '12345678' ], [ 'eq', 'name', '12345678' ] ],
        [
            { field => 'name', op => 'eq', value => '12345678' },
            [ 'exists', 'orders', [ 'eq', 'state', '12345678' ] ]
        ],
        [
            {
                any => [
                    [ 'eq', 'name', '12345678' ],
                    { field => 'name', op => 'eq', value => '12345678' }
                ]
            }
        ]
      )
    {
        is(
            code_of(
                sub {
                    $handler->_admit_body( { filters => $filters },
                        'invalid_api_query' );
                }
            ),
            'invalid_api_query',
            'request-wide mixed input ceiling'
        );
    }
    is(
        code_of(
            sub {
                $handler->_filters(
                    $eng->domain,
                    [
                        [ 'eq', 'name', '12345678' ],
                        [ 'eq', 'name', '12345678' ]
                    ]
                );
            }
        ),
        'invalid_query',
        'translation shares the AST budget'
    );
    is(
        code_of(
            sub {
                $handler->_admit_body(
                    {
                        parameters => { x => '12345678' },
                        filters    => [ [ 'eq', 'name', '12345678' ] ]
                    },
                    'invalid_api_query'
                );
            }
        ),
        'invalid_api_query',
        'parameters and AST share one ceiling'
    );
};
subtest 'malformed query-library exists reports contract taxonomy' => sub {
    require Selecto::QueryLibrary::Contract;
    my $doc = document();
    $doc->{query_library} =
      { segments => { bad => { filters => [ [ 'exists', 'missing' ] ] } } };
    my $result = Selecto::QueryLibrary::Contract->validate_declaration($doc);
    ok( !$result->{valid}, 'malformed segment refused' );
    is_deeply( [ map { $_->{code} } @{ $result->{errors} } ],
        ['invalid_query_library'], 'contract details use query-library code' );
};
subtest 'filters POD keeps the operator list attached' => sub {
    open my $fh, '<', 'lib/Selecto/API/EngineHandler.pm' or die $!;
    my $pod = do { local $/; <$fh> };
    like( substr( $pod, index( $pod, '=item C<filters>' ), 150 ),
        qr/Operators:\s+C<eq>/, 'Operators introduces the operator list' );
};

subtest
  'ordinary right/full joins retain required and admitted tenant bounds' =>
  sub {
    for my $type (qw(right full)) {
        my $doc = document();
        $doc->{source}{tenant_field} = 'tenant_id';
        $doc->{joins}{orders}        = { type => $type };
        for
          my $predicate ( $E->eq( 'tenant_id', 2 ), $E->in( 'tenant_id', [2] ) )
        {
            my $dom =
              Selecto::Domain->parse($doc)->with_required_predicate($predicate);
            my $eng = Selecto::Engine->new(
                domain  => $dom,
                adapter => Selecto->adapter( $backend => ( dbh => $dbh ) )
            );
            is_deeply(
                $eng->all(
                    $eng->query->select( 'id', 'orders.id' )->order_by('id')
                )->{rows},
                [ [ 2, 103 ] ],
"$type required tenant predicate excludes all other tenant targets"
            );
            is_deeply( [ Selecto::TenantLimits->listed($dom) ],
                [2], 'the required comparison lists the tenant' );
            my $query =
              $eng->query->retarget('orders')->select('id')->order_by('id');
            is_deeply(
                $eng->all($query)->{rows},
                [ [103] ],
                "$type context and carried target sets agree"
            );
        }
    }
  };
subtest 'other compilation contexts keep independent bases' => sub {
    my $doc = document();
    $doc->{schemas}{order}{columns}{has_large_sibling} = {
        type     => 'boolean',
        computed => {
            kind       => 'predicate',
            expression => [ 'exists', 'person.orders', [ 'gt', 'total', 50 ] ]
        }
    };
    push @{ $doc->{schemas}{order}{fields} }, 'has_large_sibling';
    my $eng = engine($doc);
    is_deeply(
        fetch( $eng, $E->exists( 'orders', $E->eq( 'has_large_sibling', 1 ) ) ),
        [ [1] ],
        'computed predicate inside EXISTS correlates to the reached order'
    );
    is_deeply(
        $eng->all(
            $eng->query->where(
                $E->exists( 'orders', $E->eq( 'state', 'closed' ) )
            )->retarget('orders')->select('id')->order_by('id')
        )->{rows},
        [ [101], [102], [104] ],
        'retarget context has its original root'
    );
    is_deeply(
        $eng->all(
            $eng->query->retarget('orders')
              ->select('id')
              ->where( $E->exists( 'person', $E->eq( 'name', 'Grace' ) ) )
              ->order_by('id')
        )->{rows},
        [ [103] ],
        'retarget target has its new root'
    );
    $doc->{query_library} = {
        segments => {
            large =>
              { filters => [ [ 'exists', 'orders', [ 'gt', 'total', 50 ] ] ] }
        },
        projections => { lookup => { fields => [ 'id', 'name' ] } },
        orderings   => { by_id  => { fields => [ [ 'id', 'asc' ] ] } },
        views       => {
            lookup => {
                segments   => ['large'],
                projection => 'lookup',
                ordering   => 'by_id'
            }
        }
    };
    $eng = engine($doc);
    is_deeply(
        $eng->all( $eng->apply_view( $eng->query, 'lookup', {} ) )->{rows},
        [ [ 1, 'Ada' ] ],
        'query-library view and segment retain the root'
    );
    require Selecto::CannedPage;
    my $page = Selecto::CannedPage->new(
        id      => 'people',
        domain  => $eng->domain,
        dataset => {
            query => $eng->query->where(
                $E->exists( 'orders', $E->gt( 'total', 50 ) )
            ),
            entity_key => ['id']
        },
        views => [
            {
                id    => 'list',
                kind  => 'detail',
                query => $eng->query->select( 'id', 'name' )->order_by('id')
            }
        ],
        controls      => [],
        initial_state => { view => 'list', filters => {} }
    );

    # Order 104, the large one, is tenant 1's: a public surface reads it for that
    # tenant alone.
    is_deeply(
        $page->run( $eng->with_scope( tenant => 1 ), {} )->{rows},
        [ [ 1, 'Ada' ] ],
        'canned-page dataset retains its root'
    );
    is( code_of( sub { $page->run( $eng, {} ) } ),
        'missing_tenant_scope', 'and needs a tenant for its orders' );
    require Selecto::CoDomain;

    if ( $backend eq 'sqlite' ) {
        $dbh->do(
"CREATE VIRTUAL TABLE rr_people_search USING fts5(name, content='rr_people', content_rowid='id')"
        );
        $dbh->do(
            "INSERT INTO rr_people_search(rr_people_search) VALUES('rebuild')");
        $doc->{source}{fts5_index} =
          { table => 'rr_people_search', key => 'id' };
    }
    $eng = engine( $doc, scope => { tenant => 1 } );
    my $source = document();
    $source->{co_domains} = {
        people => {
            domain => 'people',
            view   => 'lookup',
            search => {
                fields        => ['name'],
                mode          => 'plain',
                configuration => 'simple'
            },
            result => { value_field => 'id', label_field => 'name' }
        }
    };
    my $lookup = sub {
        return Selecto::CoDomain->lookup(
            source_domain => Selecto::Domain->parse($source),
            co_domain     => 'people',
            engine        => $_[0],
            query         => 'Ada'
        );
    };
    my $result = $lookup->($eng);
    is_deeply( [ map { $_->{value} } @{ $result->{results} } ],
        ['1'], 'co-domain composed segment retains its root' );
    is( code_of( sub { $lookup->( engine($doc) ) } ),
        'missing_tenant_scope', 'and needs a tenant for its orders' );
};

subtest 'aggregate admission validates relationship-only EXISTS' => sub {
    my $doc = document();
    $doc->{source}{columns}{targeted} = {
        type     => 'integer',
        computed => {
            kind        => 'association_aggregate',
            association => 'orders',
            function    => 'count',
            field       => 'id',
            where       => [ 'exists', 'missing' ]
        }
    };
    push @{ $doc->{source}{fields} }, 'targeted';
    is(
        code_of( sub { Selecto::Domain->parse($doc) } ),
        'invalid_domain',
        'unknown conditionless aggregate relationship is refused at declaration'
    );
    $doc->{source}{columns}{targeted}{computed}{where} =
      [ 'exists', 'person.orders', [ 'gt', 'total', 50 ] ];
    my $eng = engine($doc);
    is_deeply(
        $eng->all( $eng->query->select( 'id', 'targeted' )->order_by('id') )
          ->{rows},
        [ [ 1, 3 ], [ 2, undef ], [ 3, undef ] ],
        'to-many paths stay inside the aggregate condition EXISTS'
    );
    $dbh->do('UPDATE rr_orders SET tenant_id = 2 WHERE id = 104');
    is_deeply(
        $eng->all( $eng->query->select( 'id', 'targeted' )->order_by('id') )
          ->{rows},
        [ [ 1, undef ], [ 2, undef ], [ 3, undef ] ],
        'and in the tenant of the person and of the counted order'
    );

};
done_testing;
