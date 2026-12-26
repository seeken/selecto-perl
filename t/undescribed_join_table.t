use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use Scalar::Util qw(blessed);
use lib 't/lib';
use InstantOracle ();
use Selecto;
use Selecto::API::EngineHandler ();
use Selecto::API::Explorer ();
use Selecto::Engine ();
use Selecto::Expression ();
use Selecto::Query ();
use Selecto::Write ();
use RefusedOnLoad ();

# Products and buyers belong to no tenant and are joined through a table that the
# domain does not describe. It has the rows of two tenants, and nothing says so: a
# read for a tenant, or for callers, is refused. So it is for a tenant's own sales.

my $E    = 'Selecto::Expression';
my $json = JSON::PP->new->utf8->canonical->allow_nonref;

my @tables = (
    'CREATE TABLE ujt_products (id INTEGER PRIMARY KEY, name VARCHAR(20))',
    'CREATE TABLE ujt_links (id INTEGER PRIMARY KEY, product_id INTEGER, order_id INTEGER, buyer_id INTEGER, tenant_id INTEGER)',
    'CREATE TABLE ujt_buyers (id INTEGER PRIMARY KEY, name VARCHAR(20), score INTEGER)',
    'CREATE TABLE ujt_orders (id INTEGER PRIMARY KEY, product_id INTEGER, tenant_id INTEGER)',
    'CREATE TABLE ujt_lines (id INTEGER PRIMARY KEY, order_id INTEGER)',
    'INSERT INTO ujt_lines VALUES (101, 101), (201, 201)',
    "INSERT INTO ujt_products VALUES (1, 'widget')",
    "INSERT INTO ujt_buyers VALUES (31, 'own', 1), (32, 'secret', 2)",
    'INSERT INTO ujt_orders VALUES (101, 1, 7), (201, 1, 8)',
    'INSERT INTO ujt_links VALUES (1, 1, 101, 31, 7), (2, 1, 201, 32, 8)',

    # Two tenants have a sale 1, and a guest of tenant 8 names sale 2 of tenant 7.
    'CREATE TABLE ujt_sales (id INTEGER, tenant_id INTEGER, note VARCHAR(20), PRIMARY KEY (tenant_id, id))',
    'CREATE TABLE ujt_guests (id INTEGER PRIMARY KEY, sale_id INTEGER, buyer_id INTEGER, person_id INTEGER, tenant_id INTEGER)',
    'CREATE TABLE ujt_people (id INTEGER PRIMARY KEY, tenant_id INTEGER, name VARCHAR(20), score INTEGER)',
    "INSERT INTO ujt_buyers VALUES (33, 'hostile', 3)",
    'INSERT INTO ujt_sales (id, tenant_id) VALUES (1, 7), (1, 8), (2, 7)',
    "INSERT INTO ujt_people VALUES (41, 7, 'own', 1), (42, 8, 'secret', 2)",
    'INSERT INTO ujt_guests VALUES (1, 1, 31, 41, 7), (2, 1, 32, 42, 8), (3, 2, 33, 41, 8)',
);

sub relation {
    my ($table, $types, %extra) = @_;
    return {source_table => $table, primary_key => 'id', fields => [sort keys %$types],
        columns => {map { ($_ => {type => $types->{$_}}) } keys %$types}, associations => {}, %extra};
}
my %link = map { ($_ => 'integer') } qw(id product_id order_id buyer_id tenant_id);
my $buyers = sub { relation('ujt_buyers', {id => 'integer', name => 'string', score => 'integer'}) };
my $by_link = sub { my ($owner, %extra) = @_;
    return {queryable => 'buyers', owner_key => 'id', related_key => 'id', cardinality => 'many',
        through => {table => 'ujt_links', owner_key => $owner, related_key => 'buyer_id'}, %extra} };

# The products and their buyers. $links describes the table between.
sub products {
    my ($links) = @_;
    my $source = relation('ujt_products', {id => 'integer', name => 'string'},
        associations => {buyers => $by_link->('product_id'), buyer => $by_link->('product_id', cardinality => 'one')});
    push @{$source->{fields}}, 'bought';
    $source->{columns}{bought} = {type => 'integer', computed => {kind => 'association_aggregate',
        association => 'buyers', function => 'count', field => 'id'}};
    return RefusedOnLoad::any({
        schema_version => 1, domain_version => '1', domain_fingerprint => 'sha256:ujt', name => 'Products',
        source => $source, schemas => {buyers => $buyers->(), ($links ? (links => $links) : ())},
        joins  => {buyers => {type => 'left'}, buyer => {type => 'left'}},
        retarget => {targets => {buyers => {label => 'Buyers'}}},
        query_library => {segments => {bought => {filters => [['exists', 'buyers']]}}},
    });
}

# A tenant's orders. An order has its buyers, and its product has all of its own.
sub orders {
    return RefusedOnLoad::any({
        schema_version => 1, domain_version => '1', domain_fingerprint => 'sha256:ujt-orders', name => 'Orders',
        source => relation('ujt_orders', {id => 'integer', product_id => 'integer', tenant_id => 'integer'},
            tenant_field => 'tenant_id', associations => {
                buyers  => $by_link->('order_id'),
                product => {queryable => 'products', owner_key => 'product_id', related_key => 'id', cardinality => 'one'}}),
        schemas => {buyers => $buyers->(), products => relation('ujt_products', {id => 'integer', name => 'string'},
            associations => {buyers => $by_link->('product_id')})},
        joins => {buyers => {type => 'left'}, product => {type => 'left', joins => {buyers => {type => 'left'}}}},
        @_,
    });
}

# A tenant's sales with their buyers, who are shared, and people, who are the tenant's.
sub sales {
    my (%o) = @_;
    my $by = sub { my ($queryable, $key, %extra) = @_;
        return {queryable => $queryable, owner_key => 'id', related_key => 'id', cardinality => 'many',
            through => {table => 'ujt_guests', owner_key => 'sale_id', related_key => $key, %{delete($extra{keys}) // {}}}, %extra} };
    my $source = relation('ujt_sales', {id => 'integer', tenant_id => 'integer', note => 'string'}, tenant_field => 'tenant_id',
        ($o{writes} ? (primary_key => [qw(tenant_id id)]) : ()), associations => {
        buyers => $by->(buyers => 'buyer_id'), buyer => $by->(buyers => 'buyer_id', cardinality => 'one'),
        people => $by->(people => 'person_id', keys => $o{keys})});
    for (qw(buyers people)) {
        push @{$source->{fields}}, "count_of_$_";
        $source->{columns}{"count_of_$_"} = {type => 'integer', computed => {kind => 'association_aggregate',
            association => $_, function => 'count', field => 'id'}};
    }
    return RefusedOnLoad::any({
        schema_version => 1, domain_version => '1', domain_fingerprint => 'sha256:ujt-sales', name => 'Sales', source => $source, ($o{writes} ? (writes => $o{writes}) : ()),
        schemas => {buyers => $buyers->(), ($o{guests} ? (guests => $o{guests}) : ()),
            people => relation('ujt_people', {id => 'integer', tenant_id => 'integer', name => 'string', score => 'integer'}, tenant_field => 'tenant_id')},
        joins    => {map { ($_ => {type => 'left'}) } qw(buyers buyer people)},
        retarget => {targets => {map { ($_ => {label => $_}) } qw(buyers people)}},
        query_library => {segments => {bought => {filters => [['exists', 'buyers']]}}},
    });
}

sub code_of {
    my ($code) = @_;
    my $answer;
    return 'read ' . $json->encode($answer) if eval { $answer = $code->(); 1 };
    my $error = $@;
    return blessed($error) && $error->isa('Selecto::Error') ? $error->code : "died: $error";
}

my $q  = sub { Selecto::Query->new->select(@_) };
my %queries = (
    'join'          => sub { $q->('id', 'buyers.name') },
    'declared join' => sub { $_[0]->query->select('id')->join('buyers') },
    'filter'        => sub { $q->('id')->where($E->eq('buyers.name', 'secret')) },
    'order'         => sub { $q->('id')->order_by('buyers.name') },
    'group'         => sub { $q->('buyers.name', $E->count->as('n'))->group_by('buyers.name') },
    'aggregate'     => sub { $q->($E->max('buyers.score')->as('n')) },
    'exists'        => sub { $q->('id')->where($E->exists('buyers')) },
    'not exists'    => sub { $q->('id')->where($E->not($E->exists('buyers', $E->eq('name', 'secret')))) },
    'or'            => sub { $q->('id')->where($E->any($E->eq('id', 99), $E->exists('buyers'))) },
    'collection'    => sub { $q->('id', $E->related_collection('buyers', ['name'])->as('b')) },
    'related values' => sub { $q->('id', $E->related_values('buyers', 'name')->as('b')) },
    'related sum'   => sub { $q->('id', $E->related_sum('buyers', 'score')->as('n')) },
    'related count' => sub { $q->('id', $E->related_count('buyers', 'id')->as('n')) },
    'computed'      => sub { $q->('id', 'bought') },
    'retarget to'   => sub { Selecto::Query->new->retarget('buyers')->select('name') },
    'retarget from' => sub { Selecto::Query->new->where($E->eq('buyers.name', 'secret'))->retarget('buyers')->select('id') },
    'nested query'  => sub { my ($engine) = @_; $q->('id')->with_cte('n', $engine->domain, $q->('id')->where($E->exists('buyers')),
        join => {owner_key => 'id', related_key => 'id', type => 'inner'}) },
    'set operand'   => sub { $q->('id')->where($E->eq('id', 99))->union_all($q->('id')->where($E->exists('buyers'))) },
);
my %bodies = (
    'to-many'  => {select => ['id', 'buyers.name']},
    'subtable' => {select => ['id', ['buyers.name']]},
    'computed' => {select => ['id', 'bought']},
    'segment'  => {select => ['id'], segments => ['bought']},
    'exists'   => {select => ['id'], filters => [['exists', 'buyers']]},
    'not exists' => {select => ['id'], filters => [['not', ['exists', 'buyers']]]},
    'filter'   => {select => ['id'], filters => [{field => 'buyers.name', op => 'eq', value => 'x'}]},
    'order'    => {select => ['id'], order_by => [{field => 'buyers.name'}]},
    'group'    => {select => ['buyers.name'], group_by => ['buyers.name']},
    'limit 0'  => {select => ['id', 'buyers.name'], limit => 0},
);
my %explorer = (
    'subtable' => {select => ['id', ['buyers.name']]},
    'computed' => {select => ['id', 'bought']},
    'segment'  => {select => ['id'], segments => ['bought']},
    'count'    => {select => ['id'], segments => ['bought'], count => 'exact'},
);

# Reads of the sales through $_[1], and the answer for tenant 7 once the join table is
# described: sale 1 has one row there, by the name own, and sale 2 none. $_[0] is the
# domain of a query inside another, limited as the query around it.
my $foreign = sub { $q->('id')->where($E->exists($_[0], $E->ne('name', 'own'))) };
my $inner   = {owner_key => 'id', related_key => 'id', type => 'inner'};
my %sales   = (
    'join'          => [sub { $q->('id', "$_[1].name") }, ['[1,"own"]', '[2,null]']],
    'filter'        => [sub { $q->('id')->where($E->ne("$_[1].name", 'own')) }, []],
    'exists'        => [sub { $foreign->($_[1]) }, []],
    'not exists'    => [sub { $q->('id')->where($E->not($E->exists($_[1]))) }, ['[2]']],
    'group'         => [sub { $q->("$_[1].name")->where($E->exists($_[1]))->group_by("$_[1].name") }, ['["own"]']],
    'aggregate'     => [sub { $q->($E->max("$_[1].score")->as('n')) }, ['[1]']],
    'collection'    => [sub { $q->('id', $E->related_collection($_[1], ['name'])->as('b')) }, ['[1,[{"name":"own"}]]', '[2,[]]']],
    'related sum'   => [sub { $q->('id', $E->related_sum($_[1], 'score')->as('n')) }, undef],
    'related count' => [sub { $q->('id', $E->related_count($_[1], 'id')->as('n')) }, ['[1,1]', '[2,0]']],
    'computed'      => [sub { $q->('id', "count_of_$_[1]") }, ['[1,1]', '[2,null]']],
    'retarget'      => [sub { Selecto::Query->new->retarget($_[1])->select('name') }, ['["own"]']],
    'set operand'   => [sub { $q->('id')->where($E->eq('id', 99))->union_all($_[0], $foreign->($_[1])) }, []],
    'nested query'  => [sub { $q->('id')->with_cte('n', $_[0], $foreign->($_[1]), join => $inner) }, []],
);
my $sorted = sub { my ($rows) = @_; return [sort map { $json->encode($_) } @$rows] };

for my $name (qw(sqlite postgresql duckdb mysql mariadb)) {
    my $dbh = InstantOracle::connect_to($name) or next;
    my $mysql = $name =~ /\A(?:mysql|mariadb)\z/;    # a temporary table cannot be read twice there
    if ($mysql) { $dbh->do("DROP TABLE IF EXISTS ujt_$_") for qw(products links buyers orders lines sales guests people) }
    $dbh->do($mysql ? $_ : s/\ACREATE TABLE/CREATE TEMP TABLE/r) for @tables;
    my $adapter = Selecto->adapter($name => (dbh => $dbh, temporary_relations => 1));
    my $open    = sub { my ($domain, @scope) = @_; Selecto::Engine->new(domain => $domain, adapter => $adapter, @scope) };
    my @seven   = (scope => {tenant => 7});
    my $handler = Selecto::API::EngineHandler->new(explorer_extensions => 1, aggregate_selections => 1, default_timezone => 'UTC');
    my $explore = Selecto::API::Explorer->new(base_path => '/x', id => 'x', publication => 'p', count_exact => 1,
        clock => '2026-12-23T00:00:00Z', default_timezone => 'UTC');
    my $post = sub {
        my ($engine, $query) = @_;
        my $response = $explore->request($engine, {method => 'POST', path => '/x/explorer-query', content_type => 'application/json',
            body => {format => 'selecto.explorer-query', format_version => 1, query => $query}});
        return "$response->{status} $response->{body}";
    };
    # MySQL and MariaDB have no computed aggregates, DuckDB no such CTE and subtable.
    my $has  = sub { my ($key) = @_; $mysql ? $key ne 'computed' : $name ne 'duckdb' || $key !~ /\A(?:nested query|subtable)\z/ };
    my @keys = grep { $has->($_) } sort keys %queries;

    subtest "$name: a join table that is not described" => sub {
        my $domain = products();
        my ($host, $seven) = ($open->($domain), $open->($domain, @seven));
        my $public = $host->assert_tenant_boundary(access => 'read');
        for my $key (@keys) {
            my $make = $queries{$key};
            is code_of(sub { $_->[1]->all($make->($_->[1]))->{rows} }), 'missing_tenant_scope', "$key: $_->[0]"
                for ['a tenant', $seven], ['a public read', $public];
            like code_of(sub { $host->all($make->($host))->{rows} }), qr/\Aread /, "$key: the host reads as before";
        }
        is_deeply $sorted->($host->all($queries{join}->())->{rows}), ['[1,"own"]', '[1,"secret"]'], 'the rows of all tenants';
        is_deeply $_->all($q->('name'))->{rows}, [['widget']], 'the rest of the domain works' for $seven, $public;

        for my $engine (['a tenant', $seven], ['no tenant', $host]) {
            my ($who, $reads) = @$engine;
            for my $key (grep { $has->($_) } sort keys %bodies) {
                is code_of(sub { $handler->query($reads, $bodies{$key})->{rows} }), 'missing_tenant_scope', "query route, $key: $who";
            }
            my $error = eval { $handler->query($reads, $bodies{'to-many'}); 1 } ? undef : $@;
            unlike $json->encode([$error->message, $error->details]), qr/ujt_links/, "query route: $who: the answer does not name the table";
            is code_of(sub { $handler->resource($reads, {id => 1, fields => 'id,buyer.name'}) }), 'missing_tenant_scope', "resource: $who";
            for my $key (grep { $has->($_) } sort keys %explorer) {
                my $answer = $post->($reads, $explorer{$key});
                like $answer, qr/\A403 .*missing_tenant_scope/, "Explorer, $key: $who";
                unlike $answer, qr/ujt_links/, "Explorer, $key: $who: the answer does not name the table";
            }
        }
        my $error = eval { $seven->all($queries{join}->()); 1 } ? undef : $@;
        like $error->message, qr/association buyers .*add a schema for the table of its through, with its tenant_field/, 'the host is told what to add';
    };

    subtest "$name: a join table that is described" => sub {
        my $shared = $open->(products(relation('ujt_links', \%link)), @seven);
        is_deeply $sorted->($shared->all($queries{join}->())->{rows}), ['[1,"own"]', '[1,"secret"]'],
            'without a tenant field all tenants share its rows, as the domain says';
        my $own = $open->(products(relation('ujt_links', \%link, tenant_field => 'tenant_id')), @seven);
        is_deeply $sorted->($own->all($queries{join}->())->{rows}), ['[1,"own"]'], 'with one it is limited';
        for my $key (@keys) {
            like code_of(sub { $_->all($queries{$key}->($_))->{rows} }), qr/\Aread /, "$key is read" for $shared, $own;
        }
    };

    subtest "$name: below a tenant's row" => sub {
        my $domain = orders();
        for my $case (
            ['the engine\'s tenant', $open->($domain, @seven)],
            ['a limit of the host',  $open->($domain->with_required_predicate($E->eq('tenant_id', 7)))],
            ['a range of the host',  $open->($domain->with_required_predicate($E->lt('tenant_id', 8)))],
            ['a trusted filter',     $open->($domain)->require_tenant_filter('tenant_id', 7)],
        ) {
            my ($label, $engine) = @$case;
            for my $query (
                $q->('id', 'buyers.name'), $q->('id')->where($E->exists('buyers')),
                $q->('id', 'product.buyers.name'), $q->('id')->where($E->eq('product.buyers.name', 'secret')),
                $q->('id')->where($E->exists('product.buyers')), Selecto::Query->new->retarget('product.buyers')->select('name'),
                Selecto::Query->new->retarget('product')->select('buyers.name'),
            ) {
                is code_of(sub { $engine->all($query)->{rows} }), 'missing_tenant_scope', "$label: directly and past a shared table";
            }
        }

        # Another limit is no tenant.
        my $some = $open->(orders()->with_required_predicate($E->eq('id', 101)));
        is_deeply $sorted->($some->all($q->('product.buyers.name'))->{rows}), ['["own"]', '["secret"]'], 'the host without a tenant';
        is_deeply $sorted->($some->all(Selecto::Query->new->retarget('product')->select('buyers.name'))->{rows}),
            ['["own"]', '["secret"]'], 'also after a retarget';
        my $named = $open->(products()->with_required_predicate($E->eq('name', 'widget')));
        is_deeply $sorted->($named->all($q->('buyers.name'))->{rows}), ['["own"]', '["secret"]'], 'also from a shared table';
        is code_of(sub { $open->(products())->require_tenant_filter('id', 1)->all($q->('buyers.name')) }),
            'missing_tenant_scope', 'a trusted filter is the word of the host that there is one';
    };

    # Rows of another tenant hang on a row of tenant 7 as its own do.
    subtest "$name: a tenant's sales" => sub {
        my %guest = map { ($_ => 'integer') } qw(id sale_id buyer_id person_id tenant_id);
        my $guests = relation('ujt_guests', \%guest, tenant_field => 'tenant_id');
        my %keys   = map { ("${_}_scope_key" => 'tenant_id') } qw(source through target);
        my $by_seven = $E->eq('tenant_id', 7);
        my $readers  = sub {
            my ($domain) = @_;
            my $limited = $domain->with_required_predicate($by_seven);
            return (
                ['a tenant',          $open->($domain, @seven), $limited],
                ['a required filter', $open->($limited), $limited],
                ['a trusted filter',  $open->($domain)->require_tenant_filter('tenant_id', 7), $limited],
                ['a public read',     $open->($domain, @seven)->assert_tenant_boundary(access => 'read'), $limited],
            );
        };
        my @reads = grep { $has->($_) } sort keys %sales;
        my @routes = (
            ['route, joined',   sub { $handler->query($_[0], {select => ['id', 'buyers.name']})->{rows} }, ['[1,"own"]', '[2,null]']],
            ['route, exists',   sub { $handler->query($_[0], {select => ['id'], filters => [['exists', 'buyers', ['not', ['eq', 'name', 'own']]]]})->{rows} }, []],
            ['route, segment',  sub { $handler->query($_[0], {select => ['id'], segments => ['bought']})->{rows} }, ['[1]']],
            ['route, computed', sub { $handler->query($_[0], {select => ['id', 'count_of_buyers']})->{rows} }, undef],
            ['detail',          sub { [[$handler->resource($_[0], {id => 2, fields => 'id,buyer.name'})]] }, undef],
        );
        my %asked = ('computed' => {select => ['id', 'count_of_buyers']}, 'segment' => {select => ['id'], segments => ['bought']},
            'count' => {select => ['id'], segments => ['bought'], count => 'exact'}, 'subtable' => {select => ['id', ['buyers.name']]});
        for my $case ($readers->(sales())) {
            my ($who, $engine, $nested) = @$case;
            for my $path (qw(buyers people)) {
                is code_of(sub { $engine->all($sales{$_}[0]->($nested, $path))->{rows} }), 'missing_tenant_scope', "$who, $path, $_" for @reads;
            }
            is code_of(sub { $_->[1]->($engine) }), 'missing_tenant_scope', "$who, $_->[0]"
                for grep { $has->($_->[0] =~ s/.*, //r) } @routes;
            like $post->($engine, $asked{$_}), qr/\A403 .*missing_tenant_scope/, "$who, Explorer, $_" for grep { $has->($_) } sort keys %asked;
            is_deeply $sorted->($engine->all($q->('id'))->{rows}), ['[1]', '[2]'], "$who: the sales alone";
        }
        for my $case ($readers->(sales(guests => $guests))) {
            my ($who, $engine, $nested) = @$case;
            for my $path (qw(buyers people)) {
                for my $key (@reads) {
                    my $rows = $sorted->($engine->all($sales{$key}[0]->($nested, $path))->{rows});
                    is_deeply $rows, $sales{$key}[1], "$who, $path, $key, described" if $sales{$key}[1];
                    unlike "@$rows", qr/secret|hostile/, "$who, $path, $key: no row of another tenant";
                }
            }
            for my $route (grep { $has->($_->[0] =~ s/.*, //r) } @routes) {
                my $rows = $sorted->($route->[1]->($engine));
                is_deeply $rows, $route->[2], "$who, $route->[0], described" if $route->[2];
                unlike "@$rows", qr/secret|hostile/, "$who, $route->[0]: no row of another tenant";
            }
            my $count = $post->($engine, $asked{count});
            like $count, qr/\A200 .*"total_count":1\b/, "$who, exact count" or diag $count;
        }
        for my $case ($readers->(sales(keys => \%keys))) {
            my ($who, $engine, $nested) = @$case;
            for my $key (@reads) {
                my $rows = $sorted->($engine->all($sales{$key}[0]->($nested, 'people'))->{rows});
                is_deeply $rows, $sales{$key}[1], "$who, $key, by scope keys" if $sales{$key}[1];
                unlike "@$rows", qr/secret/, "$who, $key: no row of another tenant";
            }
            is code_of(sub { $engine->all($q->('buyers.name'))->{rows} }), 'missing_tenant_scope', "$who: the association without the keys";
        }
        is code_of(sub { $_->[1]->all($q->('people.name'))->{rows} }), 'missing_tenant_scope', "$_->[0]: keys of another column"
            for $readers->(sales(keys => {%keys, source_scope_key => 'id'}));
        delete $guest{tenant_id};
        like code_of(sub { $open->(sales(guests => relation('ujt_guests', \%guest)), @seven)->all($q->('buyers.name'))->{rows} }),
            qr/\Aread /, 'described as shared by all tenants';
        like code_of(sub { $open->(sales())->all($q->('buyers.name'))->{rows} }), qr/\Aread /, 'the host without a tenant';
        is code_of(sub { $open->(sales())->assert_tenant_boundary(access => 'read') }), 'missing_tenant_scope', 'the public without a tenant';
    };

    # A write names no row through a join table, described or not.
    subtest "$name: the condition of a write" => sub {
        my %guest = map { ($_ => 'integer') } qw(id sale_id buyer_id person_id tenant_id);
        my %writes = (writes => {operations => {update => {enabled => JSON::PP::true}},
            scope => {tenant => {field => 'tenant_id'}}, fields => {note => {updatable => JSON::PP::true}}});
        my $named = $E->exists('buyers', $E->eq('name', 'hostile'));
        for my $guests (undef, relation('ujt_guests', \%guest, tenant_field => 'tenant_id')) {
            my $domain = sales(%writes, guests => $guests);
            my $two    = $E->eq('id', 2);
            my $update = sub { Selecto::Write::Command->new(operation => 'update', relation => 'ujt_sales', assignments => {note => 'new'}, predicate => $_[1]) };
            my %ways = (
                filter         => sub { my $e = $open->($domain, @seven); $e->execute_write($update->($e, $E->all([$two, $named]))) },
                computed       => sub { my $e = $open->($domain, @seven); $e->execute_write($update->($e, $E->all([$two, $E->gt('count_of_buyers', 0)]))) },
                required       => sub { my $e = $open->($domain->with_required_predicate($named), @seven); $e->execute_write($update->($e, $two)) },
                enforced       => sub { my $e = $open->($domain, @seven); $e->execute_write($e->enforce_query($update->($e, $two), $q->('id')->where($named))) },
            );
            for my $way (sort keys %ways) {
                my $code = code_of($ways{$way});
                unlike $code, qr/\A(?:read|died)/, "$way is refused, $code" . ($guests ? ', described' : '');
                is $dbh->selectrow_array(q{SELECT count(*) FROM ujt_sales WHERE note = 'new'}), 0, "$way writes nothing";
            }
            next if $name eq 'sqlite' || $name eq 'duckdb';    # no writes to temporary tables, no writes
            my $e = $open->($domain, @seven);
            like code_of(sub { $e->execute_write($update->($e, $two))->affected_rows }), qr/\Aread 1\z/, 'without the condition it is written';
            $dbh->do('UPDATE ujt_sales SET note = NULL');
        }
    };

    # The lines of an order have no tenant column. That they belong to an order is
    # not taken for a tenant: the table between is refused until it is described.
    subtest "$name: below a child without a tenant" => sub {
        my $tagged = sub {
            return $open->(RefusedOnLoad::any({
                schema_version => 1, name => 'Orders',
                source => relation('ujt_orders', {id => 'integer', tenant_id => 'integer'}, tenant_field => 'tenant_id', associations => {
                    lines => {queryable => 'lines', owner_key => 'id', related_key => 'order_id', cardinality => 'many'}}),
                schemas => {buyers => $buyers->(), @_, lines => relation('ujt_lines', {id => 'integer', order_id => 'integer'},
                    associations => {buyers => $by_link->('order_id')})},
                joins => {lines => {type => 'left', joins => {buyers => {type => 'left'}}}},
            }), @seven);
        };
        is code_of(sub { $tagged->()->all($_)->{rows} }), 'missing_tenant_scope', 'refused'
            for $q->('id', 'lines.buyers.name'), $q->('id')->where($E->exists('lines.buyers'));
        is_deeply $tagged->(links => relation('ujt_links', \%link, tenant_field => 'tenant_id'))->all($q->('id', 'lines.buyers.name'))->{rows},
            [[101, 'own']], 'read once it is described';
    };

    subtest "$name: beside a tenant's rows" => sub {
        plan skip_all => 'DuckDB has no such CTE' if $name eq 'duckdb';
        my $limited = orders()->with_required_predicate($E->eq('tenant_id', 7));
        my $bought  = $q->('id')->where($E->exists('buyers'));
        my $host    = $open->(products());
        my $join    = {owner_key => 'product_id', related_key => 'id', type => 'inner'};
        is code_of(sub { $host->all($bought->union_all($limited, $q->('id')))->{rows} }), 'missing_tenant_scope', 'an operand';
        is code_of(sub { $open->($limited)->all($q->('id')->with_cte('p', products(), $bought, join => $join))->{rows} }),
            'missing_tenant_scope', 'a nested query';
        is code_of(sub { $host->all($bought->with_cte('o', $limited, $q->('product_id'),
            join => {owner_key => 'id', related_key => 'product_id', type => 'inner'}))->{rows} }), 'missing_tenant_scope', 'the query around it';
    };

    subtest "$name: a join table that is the root" => sub {
        my $links = RefusedOnLoad::any({
            schema_version => 1, name => 'Links',
            source => relation('ujt_links', \%link, tenant_field => 'tenant_id', associations => {
                product => {queryable => 'products', owner_key => 'product_id', related_key => 'id', cardinality => 'one'}}),
            schemas => {buyers => $buyers->(), products => relation('ujt_products', {id => 'integer', name => 'string'},
                associations => {buyers => $by_link->('product_id')})},
            joins => {product => {type => 'left', joins => {buyers => {type => 'left'}}}},
        });
        my $engine = $open->($links, @seven);
        is_deeply $engine->all($q->('id', 'product.buyers.name'))->{rows}, [[1, 'own']], 'is limited further down';
        is_deeply $engine->all(Selecto::Query->new->retarget('product')->select('buyers.name'))->{rows}, [['own']], 'also after a retarget';
    };
    if ($mysql) { $dbh->do("DROP TABLE IF EXISTS ujt_$_") for qw(products links buyers orders lines sales guests people) }
}

done_testing;
