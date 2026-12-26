use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use JSON::PP ();
use MIME::Base64 qw(encode_base64);
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::API::EngineHandler ();
use Selecto::API::RemoteQuery ();
use Selecto::API::Explorer ();
use Selecto::API::Spa ();
use Selecto::BoundedQuery ();
use Selecto::CannedPage ();
use Selecto::CoDomain ();
use Selecto::Engine ();
use Selecto::Expression ();
use Selecto::Query ();

# A root that all tenants share, joined to relations that have a tenant field.
# Only the engine's trusted tenant limits these relations. A public route
# without one refuses a request that reaches any of them, before it sends a
# statement; reads of shared relations alone need no tenant. An engine that the
# host's own code opens without a tenant reads every tenant.

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

my @backends = (['sqlite', sub {
    return DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
}]);
my $url = $ENV{SELECTO_PERL_TEST_POSTGRES_URL};
my ($user, $password, $host, $port, $db) = defined($url) ? $url =~ m{\Apostgres(?:ql)?://([^:@/]+)(?::([^@/]*))?\@([^:/]+):(\d+)/([^?]+)} : ();
push @backends, ['postgresql', sub {
    my $dbh = DBI->connect("dbi:Pg:dbname=$db;host=$host;port=$port", $user, $password // '',
        {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    $dbh->do('SET client_min_messages TO warning');
    return $dbh;
}] if $db && eval { require DBD::Pg; 1 };

my $E    = 'Selecto::Expression';
my $json = JSON::PP->new->utf8->canonical->allow_nonref;
my ($t, $f) = (JSON::PP::true, JSON::PP::false);

my @tables = (
    'CREATE TEMP TABLE srt_products (id INTEGER PRIMARY KEY, name TEXT, order_id INTEGER, brand_id INTEGER)',
    'CREATE TEMP TABLE srt_orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, product_id INTEGER, buyer_id INTEGER, total INTEGER)',
    'CREATE TEMP TABLE srt_brands (id INTEGER PRIMARY KEY, name TEXT)',
    'CREATE TEMP TABLE srt_deals (id INTEGER PRIMARY KEY, tenant_id INTEGER, brand_id INTEGER, price INTEGER)',
    'CREATE TEMP TABLE srt_buyers (id INTEGER PRIMARY KEY, name TEXT)',
    "INSERT INTO srt_products VALUES (1, 'widget', 201, 5)",
    'INSERT INTO srt_orders VALUES (101, 7, 1, 31, 10), (201, 8, 1, 32, 9999)',
    "INSERT INTO srt_brands VALUES (5, 'Acme')",
    'INSERT INTO srt_deals VALUES (1, 7, 5, 3), (2, 8, 5, 9999)',
    "INSERT INTO srt_buyers VALUES (31, 'own'), (32, 'secret-9999')",
);

sub relation {
    my ($table, $types, %extra) = @_;
    return {source_table => $table, primary_key => 'id', fields => [sort keys %$types],
        columns => {map { ($_ => {type => $types->{$_}}) } keys %$types}, associations => {}, %extra};
}

sub contract {
    my (%extra) = @_;
    my $source = relation('srt_products', {id => 'integer', name => 'string', order_id => 'integer', brand_id => 'integer'},
        associations => {
            orders => {queryable => 'orders', owner_key => 'id', related_key => 'product_id', cardinality => 'many'},
            best   => {queryable => 'orders', owner_key => 'order_id', related_key => 'id', cardinality => 'one'},
            brand  => {queryable => 'brands', owner_key => 'brand_id', related_key => 'id', cardinality => 'one'},
            peers  => {queryable => 'brands', owner_key => 'brand_id', related_key => 'id', cardinality => 'many'},
            buyers => {queryable => 'buyers', owner_key => 'id', related_key => 'id', cardinality => 'many',
                through => {table => 'srt_orders', owner_key => 'product_id', related_key => 'buyer_id'}},
        });
    push @{$source->{fields}}, 'sold';
    $source->{columns}{sold} = {type => 'integer', computed =>
        {kind => 'association_aggregate', association => 'orders', function => 'sum', field => 'total'}};
    return {
        schema_version => 1, domain_version => '1', domain_fingerprint => 'sha256:shared-root', name => 'Catalog',
        source  => $source,
        schemas => {
            orders => relation('srt_orders', {map { ($_ => 'integer') } qw(id tenant_id product_id buyer_id total)},
                tenant_field => 'tenant_id'),
            deals  => relation('srt_deals', {map { ($_ => 'integer') } qw(id tenant_id brand_id price)},
                tenant_field => 'tenant_id'),
            brands => relation('srt_brands', {id => 'integer', name => 'string'}, associations => {
                deals => {queryable => 'deals', owner_key => 'id', related_key => 'brand_id', cardinality => 'many'}}),
            buyers => relation('srt_buyers', {id => 'integer', name => 'string'}),
        },
        joins => {map { ($_ => {type => 'left'}) } qw(orders best brand peers buyers)},
        retarget => {targets => {orders => {label => 'Orders'}, brand => {label => 'Brand'}, 'brand.deals' => {label => 'Deals'}}},
        query_members => {
            ctes => {spent => {source => 'orders',
                query => {select => ['product_id', {as => 'amount', aggregate => 'sum', field => 'total'}],
                    group_by => ['product_id']},
                join => {owner_key => 'id', related_key => 'product_id', type => 'left'}}},
            subqueries => {spent_sub => {source => 'orders',
                query => {select => ['product_id', {as => 'amount', aggregate => 'sum', field => 'total'}],
                    group_by => ['product_id']},
                on => [{left => 'id', right => 'product_id'}], type => 'left'}},
        },
        query_library => {
            segments => {
                sold    => {filters => [['gt', 'best.total', 1]]},
                branded => {filters => [['eq', 'brand.name', 'Acme']]},
            },
            projections => {
                priced => {fields => ['id', 'best.total']},
                named  => {fields => ['id', 'brand.name']},
            },
        },
        %extra,
    };
}

sub code_of {
    my ($code) = @_;
    return 'ok' if eval { $code->(); 1 };
    my $error = $@;
    return blessed($error) && $error->isa('Selecto::Error') ? $error->code : "died: $error";
}

my $id = sub { Selecto::Query->new->select('id', @_) };
my %queries = (
    'select to-one'   => sub { $id->('best.total') },
    'select to-many'  => sub { $id->('orders.total') },
    'collection'      => sub { $id->($E->related_collection('orders', ['total'])->as('orders')) },
    'collection past a shared table' => sub { $id->($E->related_collection('peers', ['name', {key => 'deals', expression => $E->related_collection('peers.deals', ['price'])}])->as('peers')) },
    'filter'          => sub { $id->()->where($E->gt('best.total', 1)) },
    'order'           => sub { $id->()->order_by('best.total') },
    'group'           => sub { Selecto::Query->new->select($E->count->as('n'))->group_by('best.total') },
    'aggregate'       => sub { Selecto::Query->new->select($E->sum('orders.total')->as('total')) },
    'exists'          => sub { $id->()->where($E->exists('orders')) },
    'not exists'      => sub { $id->()->where($E->not($E->exists('orders'))) },
    'exists past a shared table' => sub { $id->()->where($E->exists('brand.deals')) },
    'bridge'          => sub { $id->('buyers.name') },
    'exists over a bridge' => sub { $id->()->where($E->exists('buyers')) },
    'related sum'     => sub { $id->($E->related_sum('orders', 'total')->as('sum')) },
    'related count'   => sub { $id->($E->related_count('orders', 'id')->as('count')) },
    'computed aggregate' => sub { $id->('sold') },
    'related values'  => sub { $id->($E->related_values('orders', 'total')->as('totals')) },
    'declared join'   => sub { $_[0]->query->select('id')->join('orders') },
    'first set operand' => sub { Selecto::Query->new->select('best.total')->union_all($id->()) },
    'set operand'     => sub { $id->()->union_all(Selecto::Query->new->select('best.total')) },
    'retarget'        => sub { Selecto::Query->new->retarget('orders')->select('total') },
    'retarget past a shared table' => sub { Selecto::Query->new->retarget('brand.deals')->select('price') },
    'retarget context' => sub { Selecto::Query->new->where($E->gt('best.total', 1))->retarget('brand')->select('name') },
    'member'          => sub { Selecto::Query->new->with_member('spent')->select('id', 'spent.amount') },
    'subquery member' => sub { Selecto::Query->new->with_member('spent_sub')->select('id', 'spent_sub.amount') },
    'count query'     => sub { $id->()->where($E->gt('best.total', 1))->count_query },
    'no rows'         => sub { $id->('best.total')->limit(0) },
);
# The rows of these hold no value of a tenant.
my %value_free = map { ($_ => 1) } 'declared join', 'filter', 'order', 'group', 'exists', 'not exists', 'exists past a shared table',
    'exists over a bridge', 'related count', 'retarget context', 'count query', 'no rows';

# Bodies of the public query route; the second item is the row under tenant 7.
my %bodies = (
    'to-one'     => [{select => ['id', 'best.total']}, [[1, undef]]],
    'to-many'    => [{select => ['id', 'orders.total']}, [[1, 10]]],
    'subtable'   => [{select => ['id', ['orders.total']]}, [[1, [[10]]]]],
    'computed'   => [{select => ['id', 'sold']}, [[1, 10]]],
    'filter'     => [{select => ['id'], filters => [{field => 'best.total', op => 'gt', value => 1}]}, []],
    'exists'     => [{select => ['id'], filters => [['exists', 'orders', ['gt', 'total', 1]]]}, [[1]]],
    'not exists' => [{select => ['id'], filters => [['not', ['exists', 'orders']]]}, []],
    'exists past a shared table' => [{select => ['id'], filters => [['exists', 'brand.deals']]}, [[1]]],
    'order'      => [{select => ['id'], order_by => [{field => 'best.total'}]}, [[1]]],
    'group'      => [{select => ['best.total', {aggregate => 'count', alias => 'n'}], group_by => ['best.total']}, [[undef, 1]]],
    'aggregate'  => [{select => [{aggregate => 'sum', field => 'best.total', alias => 'n'}]}, [[undef]]],
    'segment'    => [{select => ['id'], segments => ['sold']}, []],
    'projection' => [{projection => 'priced'}, [[1, undef]]],
    'limit 0'    => [{select => ['id', 'best.total'], limit => 0}, []],
);

for my $backend (@backends) {
    my ($name, $connect) = @$backend;
    my $dbh = $connect->();
    $dbh->do($_) for @tables;
    my $adapter = Selecto->adapter($name => (dbh => $dbh, temporary_relations => 1));
    my $domain  = Selecto::Domain->parse(contract());
    my $open    = sub {
        my (%o) = @_;
        return Selecto::Engine->new(domain => delete($o{domain}) // $domain, adapter => $adapter, %o);
    };
    my $native = $open->();
    my $seven  = $open->(scope => {tenant => 7});

    # Every statement that reaches the driver, but the probe that asks a new
    # connection for its version.
    my @sent;
    $dbh->{Callbacks} = {map { ($_ => sub { push @sent, $_[1] unless $_[1] eq 'SELECT sqlite_version()'; return }) }
        qw(prepare do selectall_arrayref selectrow_array selectrow_arrayref selectcol_arrayref)};
    my $refused = sub {
        my ($label, $code) = @_;
        @sent = ();
        my $answer = $code->();
        is $answer, 'missing_tenant_scope', "$label: refused without a tenant";
        is_deeply \@sent, [], "$label: and no statement is sent";
    };

    subtest "$name: every clause of a public read" => sub {
        for my $label (sort keys %queries) {
            my $query = $queries{$label};
            $refused->($label, sub { code_of(sub { $native->assert_tenant_boundary(access => 'read')->all($query->($native)) }) });
            my $rows = eval { $native->all($query->($native))->{rows} };
            is $@, '', "$label: a native engine without a tenant reads";
            like $json->encode($rows), qr/9999|10009/, "$label: every tenant" unless $value_free{$label};
            my $own    = eval { $seven->all($query->($seven))->{rows} };
            is $@, '', "$label: a tenant reads" or next;
            my $public = $seven->assert_tenant_boundary(access => 'read');
            is_deeply $public->all($query->($seven))->{rows}, $own, "$label: a tenant reads the same through a public route";
            is $public->compile($query->($seven))->sql, $seven->compile($query->($seven))->sql, "$label: with the same SQL";
            unlike $json->encode($own), qr/9999|10009/, "$label: and only its own rows" unless $label =~ /bridge/;
        }
        # A native read keeps its rendered SQL; a public one does not take it.
        my $twice = $queries{'select to-one'};
        $native->all($twice->()) for 1, 2;
        $refused->('after native reads of the same query',
            sub { code_of(sub { $native->assert_tenant_boundary(access => 'read')->all($twice->()) }) });
        is_deeply $native->all($twice->())->{rows}, [[1, 9999]], 'and a native read after it is unchanged';
        $refused->('bounded query', sub { code_of(sub { Selecto::BoundedQuery->all($native, $twice->()) }) });
        $refused->('prepared bounded query', sub { code_of(sub { Selecto::BoundedQuery->prepare($native, $twice->()) }) });
        # A nested query on a domain that the host limited to a tenant is bounded.
        my $orders = Selecto::Domain->parse({schema_version => 1, name => 'Orders', joins => {}, schemas => {}, source =>
            relation('srt_orders', {map { ($_ => 'integer') } qw(id tenant_id product_id buyer_id total)}, tenant_field => 'tenant_id')});
        my $beside = sub {
            return $native->query->with_cte('t', $_[0], Selecto::Query->new->select('product_id', 'total'),
                join => {owner_key => 'id', related_key => 'product_id', type => 'left'})->select('id', 't.total');
        };
        my $public = $native->assert_tenant_boundary(access => 'read');
        is_deeply $public->all($beside->($orders->with_required_predicate($E->eq('tenant_id', 7))))->{rows}, [[1, 10]],
            'a source of the host for tenant 7';
        $refused->('a source of the host without a tenant', sub { code_of(sub { $public->all($beside->($orders)) }) });
        my $late = $native->assert_tenant_boundary(access => 'read')->with_scope(tenant => 7);
        is_deeply $late->all($queries{'select to-many'}->())->{rows}, [[1, 10]], 'a tenant given later counts';
    };

    subtest "$name: conditions of the host" => sub {
        for my $case (
            ['required filter', sub { $open->(domain => Selecto::Domain->parse(contract(required_filters => [['name', 'widget']], query_members => {}))) }, 'ok'],
            ['required predicate on a relation', sub {
                $open->(domain => $domain->with_required_predicate($E->exists('orders'))) }, 'missing_tenant_scope'],
        ) {
            my ($label, $engine, $expected) = @$case;
            @sent = ();
            is code_of(sub { $engine->()->assert_tenant_boundary(access => 'read')->all($id->()) }), $expected, $label;
            is_deeply \@sent, [], "$label: no statement" if $expected ne 'ok';
        }
    };

    subtest "$name: the query and resource routes" => sub {
        my $handler = Selecto::API::EngineHandler->new;
        for my $bounded (0, 1) {
            my $route = Selecto::API::EngineHandler->new(bounded_results => $bounded, explorer_extensions => 1, aggregate_selections => 1, default_timezone => 'UTC');
            for my $label (sort keys %bodies) {
                my ($body, $rows) = @{$bodies{$label}};
                $refused->("$label, bounded $bounded", sub { code_of(sub { $route->query($native, $body) }) });
                is_deeply scalar(eval { $route->query($seven, $body)->{rows} }), $rows, "$label, bounded $bounded: tenant 7"
                    or diag ref($@) ? $@->message : $@;
            }
        }
        $refused->('resource', sub { code_of(sub { $handler->resource($native, {id => 1, fields => 'id,best.total'}) }) });
        is code_of(sub { $handler->resource($seven, {id => 1, fields => 'id,best.total'}) }), 'ok', 'resource: tenant 7';
        my $shared = {select => ['id', 'brand.name'], filters => [['exists', 'brand']], segments => ['branded'],
            order_by => [{field => 'brand.name'}]};
        is_deeply $handler->query($native, $shared)->{rows}, [[1, 'Acme']], 'shared relations need no tenant';
        is_deeply $handler->query($native, {projection => 'named'})->{rows}, [[1, 'Acme']], 'a projection of them too';
        is_deeply $handler->resource($native, {id => 1, fields => 'brand.name'})->{data} // 'shape',
            $handler->resource($seven, {id => 1, fields => 'brand.name'})->{data} // 'shape', 'and a resource';
        my $plain = $id->('brand.name')->where($E->exists('brand'));
        is $native->assert_tenant_boundary(access => 'read')->compile($plain)->sql, $native->compile($plain)->sql,
            'with the same SQL';

        # The remote query route gives this refusal its own code, as for a root
        # with a tenant.
        my $remote = sub {
            my ($engine) = @_;
            my $response = Selecto::API::RemoteQuery->new(base_path => '/r')->request($engine, {method => 'POST', path => '/r/query',
                content_type => 'application/json', body => {format => 'selecto.remote-query', format_version => 1,
                    query => {select => ['id', {field => 'best.total', alias => 'total'}]}}});
            my $body = $json->decode($response->{body});
            return $response->{status} == 200 ? 'ok' : "$response->{status} $body->{error}{code}";
        };
        @sent = ();
        is $remote->($native), '403 operation_forbidden', 'remote query: refused without a tenant';
        is_deeply \@sent, [], 'remote query: and no statement is sent';
        is $remote->($seven), 'ok', 'remote query: tenant 7';

        my $error = eval { $handler->query($native, $bodies{'to-one'}[0]); 1 } ? undef : $@;
        is $error && $error->message, 'trusted tenant scope is required', 'the words of a root with a tenant';
        is_deeply $error && $error->details, {tenant_field => 'tenant_id'}, 'the field, and no value';
    };

    subtest "$name: Explorer" => sub {
        my $explorer = Selecto::API::Explorer->new(base_path => '/x', id => 'x', publication => 'p', count_exact => 1,
            clock => '2026-12-23T00:00:00Z', default_timezone => 'UTC');
        my $post = sub {
            my ($engine, $query, %o) = @_;
            my $response = $explorer->request($engine, {method => 'POST', path => '/x/explorer-query',
                content_type => 'application/json', (defined $o{accept} ? (accept => $o{accept}) : ()),
                body => {format => 'selecto.explorer-query', format_version => 1, query => $query}});
            return $response if $o{raw};
            my $body = $json->decode($response->{body});
            return $response->{status} == 200 ? $body->{data}{rows} : "$response->{status} $body->{error}{code}";
        };
        # The Explorer offers nothing that a shared table leads to in a tenant's
        # table, with a tenant or without one.
        is code_of(sub { $explorer->prepare($_, {format => 'selecto.explorer-query', format_version => 1,
            query => {select => ['id', 'best.total']}}) }), 'invalid_field', 'a prepared query' for $native, $seven;
        my %cases = (
            'detail'     => {select => ['id', 'best.total']},
            'collection' => {select => ['id', ['orders.total']]},
            'filter'     => {select => ['id'], filters => [{field => 'best.total', op => 'gt', value => 1}]},
            'count'      => {select => ['id'], filters => [{field => 'best.total', op => 'gt', value => 1}], count => 'exact'},
            'order'      => {select => ['id'], order_by => [{field => 'best.total'}]},
            'segment'    => {select => ['id'], segments => ['sold']},
            'group'      => {select => ['best.total', {aggregate => 'count', alias => 'n'}], group_by => ['best.total']},
            'aggregate of a group' => {select => ['name', {aggregate => 'sum', field => 'best.total', alias => 'n'}],
                group_by => ['name']},
            'summary'    => {select => [{aggregate => 'sum', field => 'best.total', alias => 'n'}]},
            'count beside a tenant field' => {select => ['id', 'best.total'], count => 'exact'},
            'limit 0'    => {select => ['id', 'best.total'], limit => 0},
            'pivot'      => {select => ['name', 'best.total', {aggregate => 'count', alias => 'n'}],
                group_by => ['name', 'best.total'], pivot => {column => 'best.total'}},
            'pivot measure' => {select => ['name', 'brand.name', {aggregate => 'sum', field => 'best.total', alias => 'n'}],
                group_by => ['name', 'brand.name'], pivot => {column => 'brand.name'}},
            'retarget'   => {select => ['orders.total', {aggregate => 'count', alias => 'n'}], group_by => ['orders.total'], retarget => 'orders'},
        );
        my %codes = (segment => '403 hidden_field', retarget => '403 operation_forbidden');
        for my $label (sort keys %cases) {
            for my $case (['no tenant', $native], ['tenant 7', $seven]) {
                @sent = ();
                is $post->($case->[1], $cases{$label}), $codes{$label} // '422 invalid_field', "$label: $case->[0]";
                is_deeply \@sent, [], "$label: $case->[0], no statement";
            }
        }
        is_deeply $post->($native, {select => ['id', 'brand.name'], count => 'exact'}), [[1, 'Acme']], 'shared relations';
        my $export = $post->($native, {select => ['id', 'best.total']}, accept => 'text/csv', raw => 1);
        is $export->{status}, 422, 'export';
        unlike $export->{body}, qr/9999/, 'and it holds no row';
    };

    subtest "$name: single-page explorer" => sub {
        my $field = sub {
            my ($path, $type) = @_;
            return {id => $path, label => $path, type => $type, (map { ($_ => $t) } qw(selectable sortable groupable aggregatable)),
                filterOperators => [qw(equals greater_than in)],
                aggregateFunctions => $type eq 'integer' ? [qw(count sum min max)] : ['count']};
        };
        my $spa = sub {
            my ($engine) = @_;
            return Selecto::API::Spa->new(domains => [{engine => $engine, descriptor => {
                schema => 'selecto.spa.domain-descriptor/v1', schemaVersion => 1, id => 'products', name => 'Products',
                source => 'products', primaryKey => 'source.id', capabilities => ['export'], fields => [$field->('source.id', 'integer'), $field->('source.name', 'text'),
                    $field->('brand.name', 'text'), $field->('best.total', 'integer')]}}]);
        };
        my $body = sub {
            my ($view, $state, %extra) = @_;
            return {schema => 'selecto.spa.query-request/v1', domainId => 'products', view => $view, state => $state,
                filters => {conjunction => 'and', items => []}, page => {number => 1, size => 30}, %extra};
        };
        my $filter = {conjunction => 'and', items => [{field => 'best.total', operator => 'greater_than', value => 1}]};
        my %cases = (
            'detail'    => ['query', $body->('detail', {selected => ['source.id', 'best.total']})],
            'order'     => ['query', $body->('detail', {selected => ['source.id'], orderBy => [{field => 'best.total', direction => 'asc'}]})],
            'filter'    => ['query', $body->('detail', {selected => ['source.id']}, filters => $filter)],
            'aggregate' => ['query', $body->('aggregate', {groupBy => ['best.total'],
                aggregates => [{field => 'source.id', function => 'count'}]})],
            'measure'   => ['query', $body->('aggregate', {groupBy => ['source.name'],
                aggregates => [{field => 'best.total', function => 'sum'}]})],
            'count'     => ['query/count', $body->('detail', {selected => ['source.id']}, filters => $filter)],
            'export'    => ['exports/json', $body->('detail', {selected => ['source.id', 'best.total']})],
        );
        my $call = sub {
            my ($engine, $path, $request) = @_;
            return $spa->($engine)->request({method => 'POST', path => "/api/selecto/$path", body => $request});
        };
        for my $label (sort keys %cases) {
            my ($path, $request) = @{$cases{$label}};
            @sent = ();
            my $denied  = $call->($native, $path, $request);
            my $as_root = $call->($open->(domain => Selecto::Domain->parse(contract(source => {%{contract()->{source}},
                tenant_field => 'brand_id', associations => {best => {queryable => 'orders', owner_key => 'order_id',
                    related_key => 'id', cardinality => 'one'}, brand => contract()->{source}{associations}{brand}},
                fields => [qw(id name order_id brand_id)], columns => relation('p', {id => 'integer', name => 'string',
                    order_id => 'integer', brand_id => 'integer'})->{columns}}, joins => {}, retarget => {},
                query_members => {}))), $path, $request);
            is $denied->{status}, 403, "$label: refused without a tenant" or diag explain $denied;
            is_deeply [@{$denied}{qw(status json)}], [@{$as_root}{qw(status json)}], "$label: like a root with a tenant";
            is_deeply \@sent, [], "$label: no statement";
            my $allowed = $call->($seven, $path, $request);
            is $allowed->{status}, 200, "$label: tenant 7" or diag explain $allowed;
        }
        is $call->($native, 'query', $body->('detail', {selected => ['source.id', 'brand.name']}))->{status}, 200, 'shared relations';
    };

    subtest "$name: nested detail" => sub {
        my $host = Selecto::API::Explorer->new(base_path => '/nd', id => 'nested', publication => 'pub-1',
            clock => '2026-12-23T00:00:00Z', nested_detail => {collection => 'orders'});
        my $call = sub {
            my ($engine) = @_;
            my $features = $json->decode($host->request($engine, {method => 'GET', path => '/nd/nested-detail-features'})->{body});
            my $context = encode_base64($json->encode({profile => $features->{profile}, fingerprint => $features->{domain}{fingerprint},
                publication => 'pub-1', revision => $features->{revision}}), '');
            $context =~ tr!+/!-_!; $context =~ s/=+\z//;
            my $response = $host->request($engine, {method => 'POST', path => '/nd/query', content_type => 'application/json',
                raw_body => $json->encode({format => 'selecto.remote-query', format_version => 1,
                    query => {select => ['id', ['orders.id', 'orders.total']]}}),
                headers => {'Selecto-Nested-Detail-Context' => $context}});
            my $body = $json->decode($response->{body});
            return $response->{status} == 200 ? $body->{data}{rows} : $body->{error}{code};
        };
        $refused->('nested detail', sub { $call->($native) });
        is_deeply $call->($seven), [[1, [[101, 10]]]], 'nested detail: tenant 7';
    };

    subtest "$name: canned pages" => sub {
        my $page = sub {
            my ($query, @controls) = @_;
            return Selecto::CannedPage->new(id => 'products', domain => $domain,
                dataset => {query => Selecto::Query->new, entity_key => ['id']},
                views => [{id => 'list', kind => 'detail', query => $query}], controls => [@controls]);
        };
        my $reaching = $page->($id->('best.total'));
        $refused->('canned page', sub { code_of(sub { $reaching->run($native, {}) }) });
        is code_of(sub { $reaching->run($seven, {}) }), 'ok', 'canned page: tenant 7';
        is code_of(sub { $page->($id->('brand.name'))->run($native, {}) }), 'ok', 'a page of shared relations';
        my $facet = $page->($id->(), {id => 'total', kind => 'facet', field => 'best.total'});
        is code_of(sub { $facet->run($native, {}) }), 'missing_tenant_scope', 'a facet';
    };

    $dbh->{Callbacks} = undef;
    $dbh->disconnect;
}

done_testing;
