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
    die $error unless blessed($error) && $error->isa('Selecto::Error');
    return $error->code;
}

sub relation {
    my ( $table, $fields, %extra ) = @_;
    return {
        source_table => $table,
        rows => 'shared',
        primary_key => 'id',
        field_order => [ sort keys %$fields ],
        columns => {
            map { $_ => { type => $fields->{$_} } } keys %$fields,
        },
        %extra,
    };
}

sub document {
    return {
        schema_version => 3,
        name => 'People',
        source => relation(
            'rr_people',
            { id => 'integer', name => 'string', tenant_id => 'integer' },
            rows => { tenant => 'tenant_id' },
            associations => {
                orders => {
                    to          => 'order',
                    on          => { id => 'person_id' },
                    join        => 'left',
                    cardinality => 'many',
                },
                open_orders => {
                    to          => 'order',
                    on          => { id => 'person_id' },
                    join        => 'left',
                    cardinality => 'many',
                    where       => [ [ 'eq', 'state', 'open' ] ],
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
                rows => { tenant => 'tenant_id' },
                associations => {
                    person => {
                        to          => 'person',
                        on          => { person_id => 'id' },
                        join        => 'left',
                        cardinality => 'one',
                    }
                }
            ),
            person => relation(
                'rr_people',
                { id => 'integer', name => 'string', tenant_id => 'integer' },
                rows => { tenant => 'tenant_id' },
                associations => {
                    orders => {
                        to          => 'order',
                        on          => { id => 'person_id' },
                        join        => 'left',
                        cardinality => 'many',
                    }
                }
            ),
        },
        writes => {
            update => {
                bulk => JSON::PP::true,
            },
        },
    };
}

# The same without any tenant: a required predicate on a root
# without a tenant field may not read a tenant's.
sub shared_document {
    my $document = document();
    $_->{rows} = 'shared' for $document->{source}, values %{ $document->{schemas} };
    return $document;
}
my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
    { RaiseError => 1, PrintError => 0 } );
$dbh->do('CREATE TABLE rr_people (id INTEGER, name TEXT, tenant_id INTEGER)');
$dbh->do(
'CREATE TABLE rr_orders (id INTEGER, person_id INTEGER, total DECIMAL, state TEXT, tenant_id INTEGER)'
);
$dbh->do(
    "INSERT INTO rr_people VALUES (1,'Ada',1),(2,'Grace',2),(3,'Empty',1)");
$dbh->do(
"INSERT INTO rr_orders VALUES (101,1,12.5,'open',1),(102,1,7.5,'closed',1),(103,2,20,'open',2),(104,1,100,'closed',1)"
);

sub engine {
    my ( $doc, %args ) = @_;
    $doc //= document();

    # Without a tenant the rows of all are read, by a report that says so.
    if ( !$args{scope} && ref $doc->{source}{rows} ) {
        $doc = { %$doc, tenants => 'all' };
        delete $doc->{writes};
    }
    return Selecto::Engine->new(
        domain  => Selecto::Domain->parse($doc),
        adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ),
        %args
    );
}
my $engine = engine();

sub rows {
    my ( $ast, $engine ) = @_;
    $engine //= engine();
    return $engine->all( $engine->query->select('id')
          ->where( $E->from_filter_ast($ast) )
          ->order_by('id') )->{rows};
}
is_deeply(
    rows( [ 'exists', 'orders', [ 'gt', 'total', 5 ] ] ),
    [ [1], [2] ],
    'one row per root despite several matching orders'
);
is_deeply(
    rows( [ 'exists', 'orders' ] ),
    [ [1], [2] ],
    'unconditioned exists'
);
is_deeply( rows( [ 'not', [ 'exists', 'orders' ] ] ),
    [ [3] ], 'not exists includes empty roots' );
is_deeply( rows( [ 'exists', 'orders.person', [ 'eq', 'name', 'Ada' ] ] ),
    [ [1] ], 'multi-hop target-relative filter' );
is_deeply( rows( [ 'exists', 'orders', [ 'eq', 'person.name', 'Ada' ] ] ),
    [ [1] ], 'dotted inner filter' );
is_deeply(
    rows(
        [
            'exists', 'orders',
            [ 'exists', 'person.orders', [ 'gt', 'total', 50 ] ]
        ]
    ),
    [ [1] ],
    'nested exists correlates at its own parent'
);
is_deeply(
    rows(
        [
            'or',
            [ 'exists', 'orders', [ 'gt', 'total', 50 ] ],
            [ 'eq',     'name',   'Empty' ]
        ]
    ),
    [ [1], [3] ],
    'root OR condition'
);
is_deeply( rows( [ 'and', [ 'exists', 'orders' ], [ 'eq', 'id', 1 ] ] ),
    [ [1] ], 'root AND condition' );
is_deeply( rows( [ 'exists', 'orders', [ 'is_null', 'total' ] ] ),
    [], 'null comparisons do not invent a match' );
is_deeply(
    rows( [ 'not', [ 'exists', 'orders', [ 'is_null', 'total' ] ] ] ),
    [ [1], [2], [3] ],
    'exists is two-valued'
);
my $q = $engine->query->select( $E->count->as('n') )
  ->where( $E->exists( 'orders', $E->gt( 'total', 5 ) ) );
is_deeply( $engine->all($q)->{rows}, [ [2] ],
    'root aggregate is not inflated' );
is_deeply(
    $engine->all(
        $engine->query->select( $E->count->as('n') )
          ->where( $E->gt( 'orders.total', 5 ) )
    )->{rows},
    [ [4] ],
    'joined filter retains joined grain'
);
is_deeply(
    rows(
        [ 'exists', 'orders', [ 'gt', 'total', 50 ] ],
        engine( undef, scope => { tenant => 2 } )
    ),
    [],
    'the tenant of the engine bounds the root and the target'
);
is_deeply( rows( [ 'exists', 'open_orders', [ 'gt', 'total', 50 ] ] ),
    [], 'fixed association policy confines the inner rows' );
my $shared_people = document();
$_->{rows} = 'shared' for $shared_people->{source}, $shared_people->{schemas}{person};
eval { Selecto::Domain->parse($shared_people) };
my $shared_err = $@;
is(
    blessed($shared_err) && $shared_err->isa('Selecto::Error') ? $shared_err->code : "died:$shared_err",
    'invalid_domain',
    'a shared root reaching a tenant relation is refused at parse time'
);
is(
    blessed($shared_err) && $shared_err->isa('Selecto::Error') ? $shared_err->details->{reason} : '',
    'shared_to_tenant',
    'refusal reason is shared_to_tenant'
);
my $required = engine( shared_document() )
  ->domain->with_required_predicate( $E->exists('orders') );
my $guarded = Selecto::Engine->new(
    domain  => $required,
    adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) )
);
is_deeply(
    $guarded->all( $guarded->query->select('id')->order_by('id') )->{rows},
    [ [1], [2] ],
    'required predicate applies to reads'
);
is(
    code_of( sub { $guarded->required_write_guard('update') } ),
    'query_rule_unsupported_field',
    'unconditioned existence is not a write guard'
);
my $canonical = shared_document();
$canonical->{required_filters} =
  [ [ 'exists', 'orders', [ 'gt', 'total', 50 ] ] ];
my $ce = engine($canonical);
is_deeply( $ce->all( $ce->query->select('id') )->{rows},
    [ [1] ], 'canonical required filter accepts exists' );

for my $ast (
    ['exists'],
    [ 'exists', '' ],
    [ 'exists', 'orders', undef ],
    [ 'exists', 'orders', [ 'eq', 'total', 1 ], 42 ],
    [ 'exists', 'nowhere' ],
    [ 'exists', 'name' ],
    [ 'exists', 'orders', [ 'eq',     'absent', 1 ] ],
    [ 'exists', 'orders', [ 'exists', 'absent' ] ],
    [ 'exists', 'orders', [ 'eq',     'person.absent', 1 ] ]
  )
{
    is( code_of( sub { rows($ast) } ),
        'invalid_query', 'malformed or unresolved exists fails closed' );
}
is_deeply(
    [
        $E->field_references(
            $E->from_filter_ast(
                [
                    'exists', 'orders',
                    [
                        'and',
                        [ 'eq',     'total', [ 'field', 'person.id' ] ],
                        [ 'exists', 'person.orders', [ 'gt', 'total', 2 ] ]
                    ]
                ]
            )
        )
    ],
    [qw(orders.total orders.person.id orders.person.orders.total)],
    'dependencies keep every relative prefix'
);
is_deeply(
    [
        $E->association_references(
            $E->from_filter_ast(
                [ 'exists', 'orders', [ 'exists', 'person' ] ]
            )
        )
    ],
    [ 'orders', 'orders.person' ],
    'unconditioned relationship dependencies'
);

subtest 'public AST admission' => sub {
    {
        my $doc = document();
        $doc->{schemas}{order}{columns}{total}{hidden} = JSON::PP::true;
        my $eng = engine($doc);
        is(
            code_of(
                sub {
                    $E->validate_references(
                        $eng->domain,
                        $E->from_filter_ast(
                            [ 'exists', 'orders', [ 'gt', 'total', 5 ] ]
                        ),
                        public => 1
                    );
                }
            ),
            'invalid_query',
            'hidden inner field refused'
        );
        my $handler = Selecto::API::EngineHandler->new( engine => $eng );
        is(
            code_of(
                sub {
                    $handler->_filters( $eng->domain,
                        [ [ 'exists', 'orders', [ 'gt', 'total', 5 ] ] ] );
                }
            ),
            'invalid_query',
            'hidden refused at API boundary'
        );
    }
    my $doc = document();
    $_->{hidden} = JSON::PP::true for values %{ $doc->{schemas}{order}{columns} };
    is(
        code_of(
            sub {
                $E->validate_references(
                    engine($doc)->domain,
                    $E->exists('orders'),
                    public => 1
                );
            }
        ),
        'invalid_query',
        'unconditioned probe of wholly hidden association refused'
    );
    my $case_value = $E->value(
        [
            'case',
            [ [ 'exists', 'orders' ], [ 'literal', 1 ] ],
            [ 'else',                 [ 'literal', 0 ] ]
        ]
    );
    is_deeply( [ $E->association_references($case_value) ],
        ['orders'], 'CASE conditions retain relationship-only dependencies' );
    is(
        code_of(
            sub {
                $E->validate_references( engine($doc)->domain,
                    $case_value, public => 1 );
            }
        ),
        'invalid_query',
        'CASE cannot conceal a hidden relationship probe'
    );
    my $value_guarded = Selecto::Engine->new(
        domain =>
          $engine->domain->with_required_predicate( $E->eq( $case_value, 1 ) ),
        adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) )
    );
    is(
        code_of( sub { $value_guarded->required_write_guard('update') } ),
        'query_rule_unsupported_field',
        'CASE cannot conceal a related-row write guard'
    );
    is(
        code_of(
            sub {
                $engine->compile(
                    $engine->query->select('id')->where(
                        $E->exists(
                            'orders',
                            $E->gt( $E->value( [ 'field', 'id' ] ), 0 )
                        )
                    )
                );
            }
        ),
        'invalid_query',
'a native inline value expression is explicitly refused rather than resolved at the wrong root'
    );
    my $small =
      Selecto::API::EngineHandler->new( engine => $engine, max_filters => 1 );
    is(
        code_of(
            sub {
                $small->_filters( $engine->domain,
                    [ [ 'exists', 'orders', [ 'gt', 'total', 5 ] ] ] );
            }
        ),
        'invalid_query',
        'inner predicates count toward the public leaf limit'
    );
    my $shallow = Selecto::API::EngineHandler->new(
        engine           => $engine,
        max_filter_depth => 0
    );
    is(
        code_of(
            sub {
                $shallow->_filters( $engine->domain,
                    [ [ 'exists', 'orders', [ 'gt', 'total', 5 ] ] ] );
            }
        ),
        'invalid_query',
        'inner predicates count toward the public depth limit'
    );
    my $handler = Selecto::API::EngineHandler->new( engine => $engine );
    my @filters = $handler->_filters( $engine->domain,
        [ [ 'exists', 'orders', [ 'gt', 'total', 50 ] ] ] );
    is_deeply(
        $engine->all( $engine->query->select('id')->where(@filters) )->{rows},
        [ [1] ], 'public handler executes admitted AST' );
};

subtest 'query-library and computed predicates' => sub {
    my $doc = document();
    $doc->{query_library} = {
        segments => {
            large => {
                filters => [
                    [
                        'exists', 'orders',
                        [ 'gt', 'total', [ 'param', 'floor' ] ]
                    ]
                ],
                parameters => { floor => { type => 'decimal', default => 50 } }
            }
        }
    };
    my $eng = engine($doc);
    my $query =
      Selecto::QueryLibrary->apply_segments( $eng->domain,
        $eng->query->select('id'),
        ['large'], {} );
    is_deeply( $eng->all($query)->{rows},
        [ [1] ], 'segment filter resolves relative fields' );
    is_deeply(
        Selecto::QueryLibrary->parameterized_fields( $eng->domain, ['large'] ),
        ['orders.total'],
        'parameter probes name inner field'
    );
    $doc = document();
    $doc->{source}{columns}{large} = {
        type     => 'boolean',
        computed => {
            kind       => 'predicate',
            expression => [ 'exists', 'orders', [ 'gt', 'total', 50 ] ]
        }
    };
    push @{ $doc->{source}{field_order} }, 'large';
    $eng = engine($doc);
    is_deeply(
        $eng->all( $eng->query->select( 'id', 'large' )->order_by('id') )
          ->{rows},
        [ [ 1, 1 ], [ 2, 0 ], [ 3, 0 ] ],
        'computed predicate uses correlated exists'
    );
};

subtest 'every dialect uses the shared correlation' => sub {
    for my $dialect (qw(postgresql sqlite mysql mariadb duckdb)) {
        my $adapter =
          Selecto->adapter( $dialect => ( dbh => TestSelecto::DBH->new ) );
        my $eng = Selecto::Engine->new(
            domain  => Selecto::Domain->parse( shared_document() ),
            adapter => $adapter
        );
        my $statement = $eng->compile( $eng->query->select('id')
              ->where( $E->exists( 'open_orders', $E->gt( 'total', 50 ) ) ) );
        like(
            $statement->sql,
            qr/EXISTS \(SELECT 1 FROM/,
            "$dialect compiles EXISTS"
        );
        is_deeply(
            $statement->params,
            $dialect =~ /\A(?:sqlite|mysql|mariadb)\z/
              ? [ 'open', 'open', 50 ]
              : [ 'open', 50 ],
            "$dialect policy precedes inner bind"
        );
        if ( $dialect =~ /mysql|mariadb/ ) {
            # Both policy binds must guard the same association field.
            like(
                $statement->sql,
                qr{
                    (` \w+ `) \.`state` \s* = \s* \? \s+ AND \s+
                    CAST\(CONVERT\(\1\.`state` \s+ USING \s+ utf8mb4\) \s+ AS \s+ BINARY\)
                    \s* = \s* CAST\(\? \s+ AS \s+ BINARY\) \) \s+
                    WHERE \s+ \1\.`total` \s* > \s* \?
                }x,
                "$dialect checks the policy byte for byte before filtering totals"
            );
            my $required = $eng->domain->with_required_predicate(
                $E->exists( 'orders', $E->eq( 'state', 'open' ) ) );
            my $guarded =
              Selecto::Engine->new( domain => $required, adapter => $adapter );
            my $trusted = $guarded->compile( $guarded->query->select('id') );
            is_deeply(
                $trusted->params,
                [ 'open', 'open' ],
'required inner text comparison retains ordinary exact host-scope binding'
            );
        }
    }
};

subtest
  'tenant pairs, authored scope and through policies share ordinary joins' =>
  sub {
    $dbh->do(
'CREATE TABLE rr_scope_root (id INTEGER, tenant_id INTEGER, site_id INTEGER, target_id INTEGER)'
    );
    $dbh->do(
'CREATE TABLE rr_scope_target (id INTEGER, tenant_id INTEGER, site_id INTEGER, name TEXT)'
    );
    $dbh->do(
'CREATE TABLE rr_scope_bridge (owner_id INTEGER, target_id INTEGER, site_id INTEGER, enabled INTEGER, tenant_id INTEGER)'
    );
    $dbh->do(
'INSERT INTO rr_scope_root VALUES (1,1,10,7),(1,2,10,7),(2,1,20,7),(3,1,10,NULL)'
    );
    $dbh->do(
"INSERT INTO rr_scope_target VALUES (7,1,10,'allowed'),(7,2,10,'other'),(7,1,20,'elsewhere'),(8,1,10,'allowed'),(9,1,10,'blocked')"
    );
    $dbh->do(
'INSERT INTO rr_scope_bridge VALUES (1,7,10,1,1),(1,8,10,0,1),(1,9,10,1,1),(2,7,10,1,1)'
    );
    my $doc = {
        schema_version => 3,
        name => 'Scoped',
        source => relation(
            'rr_scope_root',
            {
                id        => 'integer',
                tenant_id => 'integer',
                site_id   => 'integer',
                target_id => 'integer'
            },
            rows => { tenant => 'tenant_id', site => 'site_id' },
            associations => {
                direct => {
                    to          => 'target',
                    on          => { target_id => 'id' },
                    join        => 'left',
                    cardinality => 'one',
                },
                tags => {
                    to          => 'target',
                    join        => 'left',
                    cardinality => 'many',
                    where       => [ [ 'eq', 'name', 'allowed' ] ],
                    through     => {
                        schema => 'bridge',
                        from   => { id => 'owner_id' },
                        to     => { target_id => 'id' },
                        where  => [ [ 'eq', 'enabled', 1 ] ],
                    },
                },
            }
        ),
        schemas => {
            target => relation(
                'rr_scope_target',
                {
                    id        => 'integer',
                    tenant_id => 'integer',
                    site_id   => 'integer',
                    name      => 'string'
                },
                rows => { tenant => 'tenant_id', site => 'site_id' },
            ),
            bridge => relation(
                'rr_scope_bridge',
                { map { ( $_ => 'integer' ) } qw(owner_id target_id site_id enabled tenant_id) },
                primary_key => 'owner_id',
                rows        => { tenant => 'tenant_id', site => 'site_id' },
            ),
        },
    };
    my $eng = engine( $doc, scope => { tenant => 1, site => 10 } );
    is_deeply( rows( [ 'exists', 'direct', [ 'eq', 'name', 'other' ] ], $eng ),
        [], 'explicit scope pair does not replace the tenant pair' );
    is_deeply(
        rows( [ 'exists', 'tags' ], $eng ),
        [ [1] ],
'bridge policy, target policy, scope pair and tenant pair apply together'
    );
    is_deeply( rows( [ 'exists', 'tags', [ 'eq', 'id', 8 ] ], $eng ),
        [], 'disabled bridge row cannot satisfy inner filter' );
    is_deeply( rows( [ 'exists', 'tags', [ 'eq', 'id', 9 ] ], $eng ),
        [], 'blocked target cannot satisfy inner filter' );
    my $all_doc = dclone($doc);
    $all_doc->{tenants} = 'all';
    my $report = engine($all_doc);
    my $direct = sub {
        my ($root) = @_;
        return $root->all(
            $root->query->select( 'id', 'tenant_id' )
              ->where( $E->exists('direct') )
              ->order_by('tenant_id')
              ->order_by('id')
        )->{rows};
    };
    is code_of( sub { $direct->($report) } ), 'missing_tenant_scope',
      'an all-tenants report still needs a site for the correlated query';
    is_deeply $direct->( $report->with_scope( site => 10 ) ),
      [ [ 1, 1 ], [ 1, 2 ] ],
      'correlation preserves duplicate root keys and both tenants at site 10';
    is_deeply $direct->( $report->with_scope( site => 20 ) ),
      [ [ 2, 1 ] ], 'the other site has only its own matching row';
  };

subtest 'hop reachability and separate subquery bindings' => sub {
    for my $type (qw(left inner right full)) {
        my $doc = document();
        $doc->{source}{associations}{orders}{join} = $type;
        is_deeply(
            rows( [ 'exists', 'orders' ], engine($doc) ),
            [ [1], [2] ],
            "$type path requires an actual reached row"
        );
    }
    my $doc = document();
    $doc->{schemas}{order}{associations}{absent} =
      { to => 'person', on => { id => 'id' }, join => 'left', cardinality => 'one' };
    is_deeply(
        rows(
            [ 'exists', 'orders.absent', [ 'is_null', 'id' ] ], engine($doc)
        ),
        [],
        'a missing intermediate hop is not a NULL row that exists'
    );
    is_deeply(
        rows(
            [ 'exists', 'orders', [ 'is_null', 'absent.name' ] ],
            engine($doc)
        ),
        [ [1], [2] ],
        'a dotted inner field retains its ordinary LEFT join NULL semantics'
    );
    my $eng = engine();
    for my $floor ( 50, 500, 5 ) {
        my $query =
          $eng->query->select('id')
          ->where( $E->exists( 'orders', $E->gt( 'total', $floor ) ) )
          ->order_by('id');
        is_deeply(
            $eng->all($query)->{rows},
            $floor == 500 ? [] : $floor == 50 ? [ [1] ] : [ [1], [2] ],
            'different inner literals never reuse a stale cached bind'
        );
    }
    my $ast = [
        'and',
        [ 'exists', 'open_orders', [ 'gt', 'total', 10 ] ],
        [ 'exists', 'orders',      [ 'eq', 'state', 'closed' ] ]
    ];
    is_deeply( rows($ast), [ [1] ],
        'sibling subqueries have independent conditions and ordered binds' );
};

done_testing;
