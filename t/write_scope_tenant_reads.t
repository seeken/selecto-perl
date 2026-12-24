use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use JSON::PP ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::API::EngineHandler ();
use Selecto::API::Explorer ();
use Selecto::CannedPage ();
use Selecto::CoDomain ();
use Selecto::Engine ();
use Selecto::Expression ();
use Selecto::Query ();

# A domain whose table declares the tenant column that writes.scope.tenant names
# is read like one without writes.scope.tenant: the engine's tenant limits
# every read, and a public read needs a tenant. An engine that the host's own
# code opens without a tenant reads every row.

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
my $t    = JSON::PP::true;

my @tables = (
    'CREATE TEMP TABLE wst_notes (id INTEGER PRIMARY KEY, tenant_id INTEGER, site_id INTEGER, author_id INTEGER, v INTEGER)',
    'CREATE TEMP TABLE wst_authors (id INTEGER PRIMARY KEY, name TEXT)',
    'INSERT INTO wst_notes VALUES (1, 7, 1, 1, 10), (2, 8, 7, 2, 9999), (3, 7, 7, 2, 20)',
    "INSERT INTO wst_authors VALUES (1, 'ann'), (2, 'bob')",
);

sub contract {
    my ($declared, $field, %extra) = @_;
    my $source = delete $extra{source} // {};
    return {
        schema_version => 1, domain_version => '1', domain_fingerprint => 'sha256:write-scope', name => 'Notes',
        source => {
            source_table => 'wst_notes', primary_key => 'id', fields => [qw(id tenant_id site_id author_id v)],
            columns => {map { ($_ => {type => 'integer'}) } qw(id tenant_id site_id author_id v)},
            associations => {author => {queryable => 'authors', owner_key => 'author_id', related_key => 'id', cardinality => 'one'}},
            tenant_field => $declared // 'tenant_id', %$source,
        },
        schemas => {authors => {source_table => 'wst_authors', primary_key => 'id', fields => [qw(id name)],
            columns => {id => {type => 'integer'}, name => {type => 'string'}}, associations => {}}},
        joins    => {author => {type => 'left'}},
        retarget => {targets => {author => {label => 'Author'}}},
        writes   => {scope => {tenant => {field => $field // 'tenant_id'}}, operations => {update => {enabled => $t}, delete => {enabled => $t}},
            fields => {v => {updatable => $t}}},
        query_library => {segments => {big => {filters => [['gt', 'v', 1]]}}},
        %extra,
    };
}

sub code_of {
    my ($code) = @_;
    return 'ok' if eval { $code->(); 1 };
    my $error = $@;
    return blessed($error) && $error->isa('Selecto::Error') ? $error->code : "died: $error";
}

my $q = sub { Selecto::Query->new->select(@_) };

# Each query takes the engine; the second item is its answer for tenant 7.
my %queries = (
    'rows'          => [sub { $q->('id', 'v')->order_by('id') }, [[1, 10], [3, 20]]],
    'filter'        => [sub { $q->('id')->where($E->gt('v', 10)) }, [[3]]],
    'or filter'     => [sub { $q->('id')->where($E->any($E->eq('v', 9999), $E->eq('v', 10))) }, [[1]]],
    'group'         => [sub { $q->('author_id', $E->sum('v')->as('n'))->group_by('author_id')->order_by('author_id') }, [[1, 10], [2, 20]]],
    'aggregate'     => [sub { $q->($E->sum('v')->as('n')) }, [[30]]],
    'joined'        => [sub { $q->('id', 'author.name')->order_by('id') }, [[1, 'ann'], [3, 'bob']]],
    'count query'   => [sub { $q->("id")->count_query($E->count->as("n")) }, [[2]]],
    'set operand'   => [sub { my ($e) = @_; $e->query->select('id')->union_all($e->query->select('v')->where($E->gt('v', 10))) }, undef],
    'nested query'  => [sub { my ($e) = @_; $e->query->with_cte('c', $e->domain->with_required_predicate($E->eq('tenant_id', 7)),
        $q->('id', 'v'), join => {owner_key => 'id', related_key => 'id', type => 'left'})->select('id', 'c.v')->order_by('id') }, [[1, 10], [3, 20]]],
    'retarget'      => [sub { $q->()->retarget('author')->select('name')->order_by('name') }, undef],
    'retarget context' => [sub { Selecto::Query->new->where($E->gt('v', 20))->retarget('author')->select('name') }, []],
    'limit 0'       => [sub { $q->('id')->limit(0) }, []],
);
my %bodies = (
    'rows'    => [{select => ['id', 'v'], order_by => [{field => 'id'}]}, [[1, 10], [3, 20]]],
    'filter'  => [{select => ['id'], filters => [{field => 'v', op => 'gt', value => 10}]}, [[3]]],
    'segment' => [{select => ['id'], segments => ['big'], order_by => [{field => 'id'}]}, [[1], [3]]],
    'group'   => [{select => ['author_id', {aggregate => 'sum', field => 'v', alias => 'n'}], group_by => ['author_id'],
        order_by => [{field => 'author_id'}]}, [[1, 10], [2, 20]]],
    'joined'  => [{select => ['id', 'author.name'], order_by => [{field => 'id'}]}, [[1, 'ann'], [3, 'bob']]],
    'limit 0' => [{select => ['id'], limit => 0}, []],
);

for my $backend (@backends) {
    my ($name, $connect) = @$backend;
    my $dbh = $connect->();
    # SQLite does not write a temporary table; its database is in memory.
    $dbh->do($name eq 'sqlite' ? s/TEMP //r : $_) for @tables;
    my $adapter = Selecto->adapter($name => (dbh => $dbh, temporary_relations => 1));
    my $domain  = Selecto::Domain->parse(contract());
    my $plain   = contract();
    delete $plain->{writes}{scope};
    my $twin    = Selecto::Domain->parse($plain);
    my $open    = sub { my ($d, %o) = @_; return Selecto::Engine->new(domain => $d, adapter => $adapter, %o) };
    my ($native, $seven, $like) = ($open->($domain), $open->($domain, scope => {tenant => 7}), $open->($twin, scope => {tenant => 7}));

    my @sent;
    $dbh->{Callbacks} = {map { ($_ => sub { push @sent, $_[1] unless $_[1] eq 'SELECT sqlite_version()'; return }) }
        qw(prepare do selectall_arrayref selectrow_array selectrow_arrayref selectcol_arrayref)};
    my $refused = sub {
        my ($label, $code) = @_;
        @sent = ();
        is $code->(), 'missing_tenant_scope', "$label: refused without a tenant";
        is_deeply \@sent, [], "$label: and no statement is sent";
    };

    subtest "$name: reads of an engine" => sub {
        for my $label (sort keys %queries) {
            my ($build, $rows) = @{$queries{$label}};
            my $got = eval { $seven->all($build->($seven))->{rows} };
            is $@, '', "$label: a tenant reads" or next;
            is_deeply $got, $rows, "$label: its own rows" if $rows;
            unlike $json->encode($got), qr/9999|\[2\]/, "$label: no row of another tenant" unless $label =~ /retarget|count|group/;
            my ($sql, $twins) = map { $_->compile($build->($_)) } $seven, $like;
            is $sql->sql, $twins->sql, "$label: the SQL of a domain without writes.scope.tenant";
            is_deeply $sql->params, $twins->params, "$label: and its values";
            $refused->($label, sub { code_of(sub { $native->assert_tenant_boundary(access => 'read')->all($build->($native)) }) });
        }
        is_deeply $native->all($q->('id')->order_by('id'))->{rows}, [[1], [2], [3]], 'a native engine without a tenant reads every row';
        is_deeply $open->($domain)->with_scope(tenant => 8)->all($q->('id'))->{rows}, [[2]], 'a tenant given later';
        is_deeply $open->($domain)->with_write_context({tenant_id => 8})->all($q->('id'))->{rows}, [[2]], 'a tenant of the write context';
        is_deeply $seven->required_filters, $like->required_filters, 'the filters that the engine names';
        my @streamed;
        my $stream = eval { $seven->stream($q->('id', 'v')->order_by('id')) };
        if ($stream) {
            while (my $row = $stream->next) { push @streamed, $row }
            is_deeply [map { ref eq 'HASH' ? [@{$_}{qw(id v)}] : $_ } @streamed], [[1, 10], [3, 20]], 'a stream';
        }
        else { is code_of(sub { die $@ }), 'unsupported_feature', 'no stream here' }
        is $seven->projection_sum($q->('v'), 'v') + 0, 30, 'a projection sum' if $adapter->supports('projection_sum');
        my $limited = $domain->with_required_predicate($E->eq('tenant_id', 8));
        is code_of(sub { $open->($limited, scope => {tenant => 7})->all($q->('id')) }), 'tenant_mismatch', 'a host condition on another tenant';
        is_deeply $open->($limited)->assert_tenant_boundary(access => 'read')->all($q->('id'))->{rows}, [[2]], 'a host condition is a tenant';
        is_deeply $open->($domain->with_required_predicate($E->in('tenant_id', [7, 8])), scope => {tenant => 7})->all($q->('id')->order_by('id'))->{rows},
            [[1], [3]], 'a host list is narrowed';
    };

    subtest "$name: public routes" => sub {
        for my $bounded (0, 1) {
            my $route = Selecto::API::EngineHandler->new(bounded_results => $bounded, explorer_extensions => 1, aggregate_selections => 1,
                default_timezone => 'UTC');
            for my $label (sort keys %bodies) {
                my ($body, $rows) = @{$bodies{$label}};
                is_deeply scalar(eval { $route->query($seven, $body)->{rows} }), $rows, "$label, bounded $bounded: tenant 7"
                    or diag ref($@) ? $@->message : $@;
                $refused->("$label, bounded $bounded", sub { code_of(sub { $route->query($native, $body) }) });
            }
            is code_of(sub { $route->resource($seven, {id => 2, fields => 'id,v'}) }),
                code_of(sub { $route->resource($seven, {id => 99, fields => 'id,v'}) }), 'a resource of another tenant is not there';
            is code_of(sub { $route->resource($seven, {id => 1, fields => 'id,v'}) }), 'ok', 'an own one is';
            $refused->('resource', sub { code_of(sub { $route->resource($native, {id => 1, fields => 'id,v'}) }) });
        }
        my $explorer = Selecto::API::Explorer->new(base_path => '/x', id => 'x', publication => 'p', count_exact => 1,
            clock => '2026-12-23T00:00:00Z', default_timezone => 'UTC');
        my $ask = sub {
            my ($engine, $query) = @_;
            my $response = $explorer->request($engine, {method => 'POST', path => '/x/explorer-query', content_type => 'application/json',
                body => {format => 'selecto.explorer-query', format_version => 1, query => $query}});
            my $body = $json->decode($response->{body});
            return $response->{status} == 200 ? $body : $body->{error}{code};
        };
        my $listed = {select => ['id', 'v'], order_by => [{field => 'id'}], count => 'exact'};
        my $page = $ask->($seven, $listed);
        is_deeply ref($page) && $page->{data}{rows}, [[1, 10], [3, 20]], 'Explorer: tenant 7';
        unlike $json->encode($page), qr/9999/, 'Explorer: nothing of another tenant';
        is $json->encode($page) =~ /"(?:total|count|exact)[^"]*":3\b/ ? 'all rows' : 'own rows', 'own rows', 'Explorer: the count is its own';
        $refused->('Explorer', sub { $ask->($native, $listed) });
        my $canned = Selecto::CannedPage->new(id => 'notes', domain => $domain, dataset => {query => Selecto::Query->new, entity_key => ['id']},
            views => [{id => 'list', kind => 'detail', query => $q->('id', 'v')}], controls => []);
        unlike $json->encode($canned->run($seven, {})->{rows} // []), qr/9999/, 'canned page: tenant 7';
        $refused->('canned page', sub { code_of(sub { $canned->run($native, {}) }) });
    };

    subtest "$name: other domains" => sub {
        my $two = $open->(Selecto::Domain->parse(contract('tenant_id', 'site_id')), scope => {tenant => 7});
        is_deeply $two->all($q->('id')->order_by('id'))->{rows}, [[1], [3]], 'two columns: reads go by the tenant_field';
        # A joined table with a tenant of its own keeps to the same tenant.
        my $joined = Selecto::Domain->parse(contract(undef, undef, joins => {twins => {type => 'left'}}, retarget => {targets => {twins => {label => 'Twins'}}},
            source => {associations => {twins => {queryable => 'twins', owner_key => 'site_id', related_key => 'site_id', cardinality => 'many'}}},
            schemas => {twins => {%{contract('tenant_id')->{source}}, associations => {}}}));
        my $mine = $open->($joined, scope => {tenant => 7});
        is_deeply $mine->all($q->('id', 'twins.id')->order_by('id'))->{rows}, [[1, 1], [3, 3]], 'a joined table with a tenant';
        is_deeply $mine->all($q->()->retarget('twins')->select('id')->order_by('id'))->{rows}, [[1], [3]], 'a retarget to it';
        $refused->('a joined table with a tenant', sub { code_of(sub {
            $open->($joined)->assert_tenant_boundary(access => 'read')->all($q->('id', 'twins.id')) }) });
        my $shared = contract();
        delete $shared->{writes}{scope};
        delete $shared->{source}{tenant_field};
        is_deeply $open->(Selecto::Domain->parse($shared), scope => {tenant => 7})->all($q->('id')->order_by('id'))->{rows},
            [[1], [2], [3]], 'no tenant column: every row, as before';
        is code_of(sub { Selecto::Domain->parse(contract(undef, undef, writes => {scope => {shared => $t, tenant => {field => 'tenant_id'}},
            operations => {update => {enabled => $t}}, fields => {v => {updatable => $t}}})) }), 'invalid_domain', 'a shared mark beside it';
    };

    subtest "$name: writes" => sub {
        my $update = sub { $_[0]->write_command(operation => 'update', assignments => {v => 11}, filter => ['eq', 'id', $_[1]]) };
        isnt code_of(sub { $seven->execute_write($update->($seven, 2)) }), 'ok', 'a row of another tenant';
        is code_of(sub { $seven->execute_write($update->($seven, 1)) }), 'ok', 'an own row';
        is_deeply $native->all($q->('id', 'v')->order_by('id'))->{rows}, [[1, 11], [2, 9999], [3, 20]], 'only that one changed';
    };

    subtest "$name: with_tenant" => sub {
        my $raw = contract();
        $raw->{writes}{operations}{insert} = {enabled => $t};
        $raw->{writes}{scope}{tenant}{required} = $t;
        $raw->{writes}{fields}{$_} = {insertable => $t} for qw(id tenant_id);
        $raw->{writes}{fields}{v}{insertable} = $t;
        my $bound = $open->(Selecto::Domain->parse($raw))->with_tenant(8);
        is_deeply $bound->all($q->('id')->order_by('id'))->{rows}, [[2]], 'it limits the reads';
        $bound->write->insert->assignments(id => 4, v => 40)->execute;
        is_deeply $native->all($q->('id', 'tenant_id')->where($E->eq('v', 40)))->{rows}, [[4, 8]], 'and fills the tenant of an insert';
        isnt code_of(sub { $bound->write->insert->assignments(id => 5, tenant_id => 7, v => 50)->execute }), 'ok', 'another tenant is refused';
        is code_of(sub { $native->with_tenant(7)->with_tenant(8) }), code_of(sub { $open->($twin)->with_tenant(7)->with_tenant(8) }),
            'a second tenant as without writes.scope.tenant';
        my $shared = contract();
        $shared->{writes}{scope} = {shared => $t};
        delete $shared->{source}{tenant_field};
        is code_of(sub { $open->(Selecto::Domain->parse($shared))->with_tenant(7) }), 'tenant_not_declared', 'a shared table takes none';
    };

    $dbh->{Callbacks} = undef;
    $dbh->disconnect;
}

done_testing;
