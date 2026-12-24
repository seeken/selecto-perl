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
use Selecto::Engine ();
use Selecto::Expression ();
use Selecto::Query ();

# Products and buyers belong to no tenant and are joined through orders, which
# does. The engine's tenant limits that join table like a joined relation, in
# every clause. Without a tenant nothing limits it, and between two shared tables
# there is no tenant to compare: the SQL is the authored join.

my $E    = 'Selecto::Expression';
my $json = JSON::PP->new->utf8->canonical->allow_nonref;

# Tenant 7 sold product 1 to buyers 1 and 3; tenant 8 sold products 1 and 2 to buyer 2.
my @tables = (
    'CREATE TABLE btl_products (id INTEGER PRIMARY KEY, tenant_id INTEGER, name VARCHAR(20), brand_id INTEGER)',
    'CREATE TABLE btl_orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, product_id INTEGER, buyer_id INTEGER, kind VARCHAR(20))',
    'CREATE TABLE btl_buyers (id INTEGER PRIMARY KEY, tenant_id INTEGER, name VARCHAR(20), score INTEGER)',
    'CREATE TABLE btl_brands (id INTEGER PRIMARY KEY, name VARCHAR(20))',
    "INSERT INTO btl_products VALUES (1, 7, 'widget', 5), (2, 8, 'gadget', 5)",
    "INSERT INTO btl_orders VALUES (1, 7, 1, 1, 'web'), (2, 8, 1, 2, 'web'), (3, 8, 2, 2, 'web'), (4, 7, 1, 3, 'shop')",
    "INSERT INTO btl_buyers VALUES (1, 7, 'own', 10), (2, 8, 'secret', 9999), (3, 7, 'third', 30)",
    "INSERT INTO btl_brands VALUES (5, 'Acme')",
);

sub relation {
    my ($table, $types, %extra) = @_;
    return {source_table => $table, primary_key => 'id', fields => [sort keys %$types],
        columns => {map { ($_ => {type => $types->{$_}}) } keys %$types}, associations => {}, %extra};
}

# $tenants names the relations beside orders that declare their tenant.
sub contract {
    my ($tenants, %extra) = @_;
    my $through = {table => 'btl_orders', owner_key => 'product_id', related_key => 'buyer_id'};
    my $edge = {queryable => 'buyers', owner_key => 'id', related_key => 'id', cardinality => 'many', through => $through};
    my $own = sub { return $tenants->{$_[0]} ? (tenant_field => 'tenant_id') : () };
    my %product = (id => 'integer', tenant_id => 'integer', name => 'string', brand_id => 'integer');
    my %joins = (
        buyers => $edge, inner_buyers => $edge,
        web_buyers => {%$edge, through => {%$through, where => {kind => 'web'}}},
    );
    my $source = relation('btl_products', \%product, $own->('products'),
        associations => {%joins, brand => {queryable => 'brands', owner_key => 'brand_id', related_key => 'id', cardinality => 'one'}});
    push @{$source->{fields}}, 'best', 'buyer_count';
    $source->{columns}{best} = {type => 'integer', computed => {kind => 'association_aggregate',
        association => 'buyers', function => 'max', field => 'score'}};
    $source->{columns}{buyer_count} = {type => 'integer', computed => {kind => 'association_aggregate',
        association => 'web_buyers', function => 'count', field => 'id'}};
    return {
        schema_version => 1, domain_version => '1', domain_fingerprint => 'sha256:bridge', name => 'Products',
        source  => $source,
        schemas => {
            orders => relation('btl_orders', {id => 'integer', tenant_id => 'integer', product_id => 'integer', buyer_id => 'integer', kind => 'string'},
                tenant_field => 'tenant_id'),
            buyers => relation('btl_buyers', {id => 'integer', tenant_id => 'integer', name => 'string', score => 'integer'}, $own->('buyers'),
                associations => {products => {queryable => 'products', owner_key => 'id', related_key => 'id', cardinality => 'many',
                    through => {table => 'btl_orders', owner_key => 'buyer_id', related_key => 'product_id'}}}),
            brands => relation('btl_brands', {id => 'integer', name => 'string'},
                associations => {products => {queryable => 'products', owner_key => 'id', related_key => 'brand_id', cardinality => 'many'}}),
            products => relation('btl_products', \%product, $own->('products'), associations => {buyers => $edge}),
        },
        joins => {
            (map { ($_ => {type => 'left'}) } qw(buyers web_buyers)),
            brand => {type => 'left', joins => {products => {type => 'left', joins => {buyers => {type => 'left'}}}}},
            inner_buyers => {type => 'inner'},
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

my $q  = sub { Selecto::Query->new->select(@_) };
my $by = sub { my $query = $q->(@_); $query = $query->order_by($_) for grep { !ref } @_; return $query };

# Per query: the query, its rows for tenant 7, and those without a tenant.
my %queries = (
    'select'          => [sub { $by->('id', 'buyers.name') },
        [[1, 'own'], [1, 'third'], [2, undef]], [[1, 'own'], [1, 'secret'], [1, 'third'], [2, 'secret']]],
    'select with where on the bridge' => [sub { $by->('id', 'web_buyers.name') },
        [[1, 'own'], [2, undef]], [[1, 'own'], [1, 'secret'], [2, 'secret']]],
    'inner join'      => [sub { $by->('id', 'inner_buyers.name') },
        [[1, 'own'], [1, 'third']], [[1, 'own'], [1, 'secret'], [1, 'third'], [2, 'secret']]],
    'filter'          => [sub { $by->('id')->where($E->gt('buyers.score', 100)) }, [], [[1], [2]]],
    'filter for none' => [sub { $by->('id')->where($E->is_null('buyers.id')) }, [[2]], []],
    'order'           => [sub { $q->('id')->order_by('buyers.score', 'desc')->where($E->not_null('buyers.id')) },
        [[1], [1]], [[1], [2], [1], [1]]],
    'group'           => [sub { $q->('buyers.name', $E->count->as('n'))->group_by('buyers.name')->order_by('buyers.name')
        ->where($E->not_null('buyers.id')) }, [['own', 1], ['third', 1]], [['own', 1], ['secret', 2], ['third', 1]]],
    'aggregate'       => [sub { $q->($E->max('buyers.score')->as('n')) }, [[30]], [[9999]]],
    'exists'          => [sub { $by->('id')->where($E->exists('buyers')) }, [[1]], [[1], [2]]],
    'exists where'    => [sub { $by->('id')->where($E->exists('buyers', $E->gt('score', 100))) }, [], [[1], [2]]],
    'not exists'      => [sub { $by->('id')->where($E->not($E->exists('buyers'))) }, [[2]], []],
    'related sum'     => [sub { $by->('id', $E->related_sum('buyers', 'score')->as('n')) }, [[1, 40], [2, 0]], [[1, 10039], [2, 9999]]],
    'related count'   => [sub { $by->('id', $E->related_count('web_buyers', 'id')->as('n')) }, [[1, 1], [2, 0]], [[1, 2], [2, 1]]],
    'computed max'    => [sub { $by->('id', 'best') }, [[1, 30], [2, undef]], [[1, 9999], [2, 9999]]],
    'computed count'  => [sub { $by->('id', 'buyer_count') }, [[1, 1], [2, undef]], [[1, 2], [2, 1]]],
    'computed filter' => [sub { $by->('id')->where($E->gt('best', 100)) }, [], [[1], [2]]],
    'past a shared table' => [sub { $by->('id', 'brand.products.buyers.name')->where($E->eq('id', 1)) },
        [[1, 'own'], [1, 'third'], [1, undef]], [[1, 'own'], [1, 'secret'], [1, 'secret'], [1, 'third']]],
    'retarget to'     => [sub { $q->()->retarget('buyers')->select('name')->order_by('name') },
        [['own'], ['third']], [['own'], ['secret'], ['third']]],
    'retarget from'   => [sub { $q->()->retarget('buyers')->select('id', 'products.name')->order_by('id')->order_by('products.name') },
        [[1, 'widget'], [3, 'widget']], [[1, 'widget'], [2, 'gadget'], [2, 'widget'], [3, 'widget']]],
    'retarget context' => [sub { $q->()->where($E->gt('buyers.score', 100))->retarget('brand')->select('name') }, [], [['Acme']]],
    'set operand'     => [sub { my ($e) = @_; $e->query->select('buyers.name')->where($E->eq('id', 1))->union(
        $e->query->select('buyers.name')->where($E->eq('id', 2))) }, [[undef], ['own'], ['third']], [['own'], ['secret'], ['third']]],
);

my $sorted = sub { my ($rows) = @_; return [sort { $json->encode($a) cmp $json->encode($b) } map { [map { defined($_) && /\A[0-9.]+\z/ ? $_ + 0 : $_ } @$_] } @$rows] };
my $tree   = sub { my ($value) = @_; $value = $json->decode($value) if defined($value) && !ref($value);
    return [sort map { ref($_) eq 'HASH' ? $_->{name} : $_->[0] } @{$value // []}] };

for my $name (qw(sqlite postgresql duckdb mysql mariadb)) {
    my $dbh = InstantOracle::connect_to($name) or next;

    # MySQL cannot read a temporary table twice in one statement.
    my $mysql = $name =~ /\A(?:mysql|mariadb)\z/;
    my @names = map { "btl_$_" } qw(products orders buyers brands);
    if ($mysql) { $dbh->do("DROP TABLE IF EXISTS $_") for @names }
    $dbh->do($mysql ? $_ : s/\ACREATE TABLE/CREATE TEMP TABLE/r) for @tables;
    my $adapter = Selecto->adapter($name => (dbh => $dbh, temporary_relations => 1));
    my $open    = sub { my ($raw, @scope) = @_; my $domain = ref($raw) eq 'HASH' ? Selecto::Domain->parse($raw) : $raw;
        return Selecto::Engine->new(domain => $domain, adapter => $adapter, @scope) };
    my $seven = sub { return $open->($_[0], scope => {tenant => 7}) };

    # The same data, whether or not the relations beside the bridge have a tenant.
    for my $case (['shared root', {}], ['a target with a tenant', {buyers => 1}]) {
        my ($label, $tenants) = @$case;
        my ($all, $own) = map { $_->(contract($tenants)) } $open, $seven;
        for my $key (grep { !$mysql || !/computed/ } sort keys %queries) {
            my ($make, $limited, $every) = @{$queries{$key}};
            is_deeply $sorted->($own->all($make->($own))->{rows}), $sorted->($limited), "$name, $label: $key keeps to the tenant";
            is_deeply $sorted->($all->all($make->($all))->{rows}), $sorted->($every), "$name, $label: $key without a tenant reads all"
                unless $tenants->{buyers};
        }
        my $rows = $own->all($by->('id', $E->related_collection('buyers', ['name'])->as('b')))->{rows};
        is_deeply [map { $tree->($_->[1]) } @$rows], [[qw(own third)], []], "$name, $label: a collection keeps to the tenant";
    }

    # The rows of a root with a tenant are limited, and the bridge agrees with them.
    my $rooted = $seven->(contract({products => 1}));
    is_deeply $sorted->($rooted->all($by->('id', 'buyers.name'))->{rows}), [[1, 'own'], [1, 'third']], "$name: a root with a tenant";
    my $both = $open->(Selecto::Domain->parse(contract({products => 1}))->with_required_predicate($E->in('tenant_id', [7, 8])));
    is_deeply $sorted->($both->all($by->('id', 'buyers.name'))->{rows}), [[1, 'own'], [1, 'third'], [2, 'secret']],
        "$name: the bridge has the tenant of its row, not another one of the list";
    is_deeply $sorted->($open->(contract({}), scope => {tenant => 8})->all($by->('id', 'buyers.name'))->{rows}),
        [[1, 'secret'], [2, 'secret']], "$name: another tenant";

    # Scope keys that pair the tenants already are not repeated.
    my $paired = contract({products => 1, buyers => 1});
    $paired->{source}{associations}{buyers} = {%{$paired->{source}{associations}{buyers}}, through => {
        %{$paired->{source}{associations}{buyers}{through}}, map { ("${_}_scope_key" => 'tenant_id') } qw(source through target)}};
    my $pairs = $seven->($paired);
    is_deeply $sorted->($pairs->all($by->('id', 'buyers.name'))->{rows}), [[1, 'own'], [1, 'third']], "$name: a bridge with scope keys";
    is $pairs->compile($by->('id', 'buyers.name'))->sql =~ s/ WHERE .*//sr,
        $open->($paired)->compile($by->('id', 'buyers.name'))->sql =~ s/ ORDER .*//sr, "$name: and the same join";

    # A retarget leaves the table behind that the bridge is.
    my $start = {%{contract({})}, name => 'Orders'};
    $start->{source} = {%{delete $start->{schemas}{orders}},
        associations => {product => {queryable => 'products', owner_key => 'product_id', related_key => 'id', cardinality => 'one'}}};
    $start->{joins} = {product => {type => 'left', joins => {buyers => {type => 'left'}}}};
    is_deeply $sorted->($seven->($start)->all($q->()->retarget('product')->select('id', 'buyers.name'))->{rows}),
        [[1, 'own'], [1, 'third']], "$name: a retarget away from the table of the bridge";

    # A root with a tenant and a site; the bridge has the one or the other.
    for my $field (qw(tenant_id brand_id)) {
        my $two = contract({products => 1}, writes => {scope => {tenant => {field => 'brand_id'}}});
        $two->{schemas}{orders}{tenant_field} = $field;
        $two->{schemas}{orders}{columns}{brand_id} = {type => 'integer'};
        push @{$two->{schemas}{orders}{fields}}, 'brand_id';
        my $join = $seven->($two)->compile($by->('id', 'buyers.name'))->sql =~ s/ WHERE .*//sr;
        like $join, qr/\bs0\W+$field\b.*\bt_buyers\W+$field\b/s, "$name: the bridge pairs with $field of the root";
    }

    # A nested query is limited by its own domain, or refused.
    my $own  = $seven->(contract({}));
    my $rows = $own->all($by->('id', 'c.buyer')->with_cte('c', $own->domain, $q->('id', $E->field('buyers.name')->as('buyer')),
        join => {owner_key => 'id', related_key => 'id', type => 'left'}));
    is_deeply $sorted->($rows->{rows}), [[1, 'own'], [1, 'third'], [2, undef]], "$name: a nested query keeps to the tenant";

    # A limit that cannot be put on the bridge refuses, as for a joined relation.
    my $named = Selecto::Domain->parse(contract({}))->with_required_predicate($E->eq('name', 'widget'));
    is code_of(sub { $open->($named)->all($by->('id', 'buyers.name')) }), 'missing_tenant_scope', "$name: a limit that names no tenant";
    is_deeply $sorted->($seven->($named)->all($by->('id', 'buyers.name'))->{rows}), [[1, 'own'], [1, 'third']], "$name: with the tenant on the engine";
    is code_of(sub { $open->($named)->all($by->('id', 'brand.name')) }), 'ok', "$name: other relations need none";

    # Without a limit the SQL is the authored join.
    my $undeclared = contract({});
    delete $undeclared->{schemas}{orders};
    for my $key (grep { $_ ne 'set operand' && !($mysql && /computed/) } sort keys %queries) {
        my @sql = map { my $e = $open->($_); $e->compile($queries{$key}[0]->($e))->sql } contract({}), $undeclared;
        is $sql[0], $sql[1], "$name: $key sends the same SQL without a tenant";
    }

    my $handler = Selecto::API::EngineHandler->new(aggregate_selections => 1);
    is_deeply $sorted->($handler->query($own, {select => ['id', 'buyers.name']})->{rows}), $sorted->([[1, 'own'], [1, 'third'], [2, undef]]),
        "$name: the query route keeps to the tenant";
    is code_of(sub { $handler->query($open->(contract({})), {select => ['id', 'buyers.name']}) }), 'missing_tenant_scope',
        "$name: the query route needs a tenant";
    if ($mysql) { $dbh->do("DROP TABLE $_") for @names }
}

# A schema may write the join table's name with its database schema, the
# association never does; and SQLite and DuckDB do not tell Orders from orders.
{
    my $named = sub {
        my ( $declared, %other ) = @_;
        my $contract = contract( {} );
        $contract->{schemas}{orders}{source_table} = $declared;
        for my $table ( sort keys %other ) {
            $contract->{schemas}{$table} = { %{ $contract->{schemas}{orders} }, source_table => $table };
            delete $contract->{schemas}{$table}{tenant_field} unless $other{$table};
        }
        return Selecto::Domain->parse($contract);
    };
    my $bare = Selecto->adapter( sqlite => ( dbh => bless( {}, 'NoDatabase' ) ) );
    my $sql  = sub {
        my ( $domain, @scope ) = @_;
        my $engine = Selecto::Engine->new( domain => $domain, adapter => $bare, @scope );
        return $engine->compile( $engine->query->select( 'id', 'buyers.name' ) )->sql;
    };
    my @seven = ( scope => { tenant => 7 } );
    my $plain = $named->('btl_orders');
    like $sql->( $plain, @seven ), qr/tenant_id = \?/, 'the join table is limited';
    for my $name ( 'public.btl_orders', 'main.btl_orders', '"public"."btl_orders"', 'BTL_ORDERS' ) {
        my $domain = $named->($name);
        is $sql->( $domain, @seven ), $sql->( $plain, @seven ), "declared as $name: limited";
        is $sql->($domain), $sql->($plain), "declared as $name: the authored join without a tenant";
        my $public = Selecto::Engine->new( domain => $domain, adapter => $bare )->assert_tenant_boundary( access => 'read' );
        ok !eval { $public->compile( $public->query->select( 'id', 'buyers.name' ) ); 1 }, "declared as $name: a public read";
        is blessed($@) && $@->code, 'missing_tenant_scope', "declared as $name: needs a tenant";
    }
    my $both = $named->( 'sales.btl_orders', 'archive.btl_orders' => 0 );
    ok !eval { $sql->( $both, @seven ); 1 }, 'two tables of the name, one without a tenant';
    is blessed($@) && $@->details->{code}, 'ambiguous_join_table_tenant', 'are refused under a tenant';
    is_deeply blessed($@) && $@->details->{relations}, [ 'archive.btl_orders', 'sales.btl_orders' ], 'and named';
    is $sql->($both), $sql->($plain), 'and read as authored without one';
    my $agree = $named->( 'sales.btl_orders', 'archive.btl_orders' => 1 );
    is $sql->( $agree, @seven ), $sql->( $plain, @seven ), 'two that agree are limited';
}

done_testing;
