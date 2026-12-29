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

# Products and buyers joined through tenanted orders. In Domain v3, a shared
# root cannot cross into a tenanted bridge (refused at domain load time), while
# a tenanted root through a tenanted bridge pairs the tenant on every clause.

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
    return {
        source_table => $table,
        rows         => 'shared',
        primary_key  => 'id',
        field_order  => [sort keys %$types],
        columns      => {
            map { ($_ => {type => $types->{$_}}) } keys %$types,
        },
        %extra,
    };
}

sub contract {
    my ($tenants, %extra) = @_;
    my $through = {schema => 'orders', from => {id => 'product_id'}, to => {buyer_id => 'id'}};
    my $edge = {to => 'buyers', join => 'left', cardinality => 'many', through => $through};
    my $own = sub { return $tenants->{$_[0]} ? (rows => {tenant => 'tenant_id'}) : (rows => 'shared') };
    my %product = (id => 'integer', tenant_id => 'integer', name => 'string', brand_id => 'integer');
    my %assocs = (
        buyers       => $edge,
        inner_buyers => {%$edge, join => 'inner'},
        web_buyers   => {%$edge, through => {%$through, where => [['eq', 'kind', 'web']]}},
        brand        => {to => 'brands', on => {brand_id => 'id'}, join => 'left', cardinality => 'one'},
    );
    my $source = relation('btl_products', \%product, $own->('products'), associations => \%assocs);
    push @{$source->{field_order}}, 'best', 'buyer_count';
    $source->{columns}{best} = {
        type => 'integer',
        computed => {kind => 'association_aggregate', association => 'buyers', function => 'max', field => 'score'},
    };
    $source->{columns}{buyer_count} = {
        type => 'integer',
        computed => {kind => 'association_aggregate', association => 'web_buyers', function => 'count', field => 'id'},
    };
    return {
        schema_version => 3,
        domain_version => '1',
        name           => 'Products',
        source         => $source,
        schemas        => {
            orders => relation('btl_orders', {id => 'integer', tenant_id => 'integer', product_id => 'integer', buyer_id => 'integer', kind => 'string'},
                rows => {tenant => 'tenant_id'}),
            buyers => relation('btl_buyers', {id => 'integer', tenant_id => 'integer', name => 'string', score => 'integer'}, $own->('buyers'),
                ($tenants->{buyers} ? (associations => {products => {to => 'products', join => 'left', cardinality => 'many',
                    through => {schema => 'orders', from => {id => 'buyer_id'}, to => {product_id => 'id'}}}}) : ())),
            brands => relation('btl_brands', {id => 'integer', name => 'string'}),
            products => relation('btl_products', \%product, $own->('products'), associations => {buyers => $edge}),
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

# Domain v3 refuses shared root crossing into a tenanted bridge at parse time.
is(code_of(sub { Selecto::Domain->parse(contract({})) }), 'invalid_domain', 'shared root through tenanted bridge refuses at load');
is(code_of(sub { Selecto::Domain->parse(contract({buyers => 1})) }), 'invalid_domain', 'shared root -> tenanted bridge -> tenanted buyer refuses at load');

my $q  = sub { Selecto::Query->new->select(@_) };
my $by = sub { my $query = $q->(@_); $query = $query->order_by($_) for grep { !ref } @_; return $query };

my %queries = (
    'select'           => [sub { $by->('id', 'buyers.name') }, [[1, 'own'], [1, 'third']]],
    'select with where on the bridge' => [sub { $by->('id', 'web_buyers.name') }, [[1, 'own']]],
    'inner join'       => [sub { $by->('id', 'inner_buyers.name') }, [[1, 'own'], [1, 'third']]],
    'filter'           => [sub { $by->('id')->where($E->gt('buyers.score', 100)) }, []],
    'order'            => [sub { $q->('id', 'buyers.id')->order_by('buyers.score', 'desc')->where($E->not_null('buyers.id')) }, [[1, 3], [1, 1]]],
    'group'            => [sub { $q->('buyers.name', $E->count->as('n'))->group_by('buyers.name')->order_by('buyers.name')->where($E->not_null('buyers.id')) }, [['own', 1], ['third', 1]]],
    'aggregate'        => [sub { $q->($E->max('buyers.score')->as('n')) }, [[30]]],
    'exists'           => [sub { $by->('id')->where($E->exists('buyers')) }, [[1]]],
    'exists where'     => [sub { $by->('id')->where($E->exists('buyers', $E->gt('score', 100))) }, []],
    'not exists'       => [sub { $by->('id')->where($E->not($E->exists('buyers'))) }, []],
    'related sum'      => [sub { $by->('id', $E->related_sum('buyers', 'score')->as('n')) }, [[1, 40]]],
    'related count'    => [sub { $by->('id', $E->related_count('web_buyers', 'id')->as('n')) }, [[1, 1]]],
    'computed max'     => [sub { $by->('id', 'best') }, [[1, 30]]],
    'computed count'   => [sub { $by->('id', 'buyer_count') }, [[1, 1]]],
    'computed filter'  => [sub { $by->('id')->where($E->gt('best', 100)) }, []],
    'retarget to'      => [sub { $q->()->retarget('buyers')->select('name')->order_by('name') }, [['own'], ['third']]],
    'retarget from'    => [sub { $q->()->retarget('buyers')->select('id', 'products.name')->order_by('id')->order_by('products.name') }, [[1, 'widget'], [3, 'widget']]],
    'retarget context' => [sub { $q->()->where($E->gt('buyers.score', 100))->retarget('brand')->select('name') }, []],
);

my $sorted = sub { my ($rows) = @_; return [sort { $json->encode($a) cmp $json->encode($b) } map { [map { defined($_) && /\A[0-9.]+\z/ ? $_ + 0 : $_ } @$_] } @$rows] };
my $tree   = sub { my ($value) = @_; $value = $json->decode($value) if defined($value) && !ref($value);
    return [sort map { ref($_) eq 'HASH' ? $_->{name} : $_->[0] } @{$value // []}] };

for my $name (qw(sqlite postgresql duckdb mysql mariadb)) {
    my $dbh = InstantOracle::connect_to($name) or next;

    my $mysql = $name =~ /\A(?:mysql|mariadb)\z/;
    my @names = map { "btl_$_" } qw(products orders buyers brands);
    if ($mysql) { $dbh->do("DROP TABLE IF EXISTS $_") for @names }
    $dbh->do($mysql ? $_ : s/\ACREATE TABLE/CREATE TEMP TABLE/r) for @tables;
    my $adapter = Selecto->adapter($name => (dbh => $dbh, temporary_relations => 1));
    my $open    = sub { my ($raw, @scope) = @_; my $domain = ref($raw) eq 'HASH' ? Selecto::Domain->parse($raw) : $raw;
        return Selecto::Engine->new(domain => $domain, adapter => $adapter, @scope) };
    my $seven = sub { return $open->($_[0], scope => {tenant => 7}) };

    for my $case (['tenanted root + shared buyers', {products => 1}], ['tenanted root + tenanted buyers', {products => 1, buyers => 1}]) {
        my ($label, $tenants) = @$case;
        my $own = $seven->(contract($tenants));
        for my $key (grep { !$mysql || !/computed/ } grep { $tenants->{buyers} || $_ ne 'retarget from' } sort keys %queries) {
            my ($make, $limited) = @{$queries{$key}};
            is_deeply $sorted->($own->all($make->($own))->{rows}), $sorted->($limited), "$name, $label: $key keeps to the tenant";
        }
        my $rows = $own->all($by->('id', $E->related_collection('buyers', ['name'])->as('b')))->{rows};
        is_deeply [map { $tree->($_->[1]) } @$rows], [[qw(own third)]], "$name, $label: a collection keeps to the tenant";
    }

    is_deeply $sorted->($open->(contract({products => 1, buyers => 1}), scope => {tenant => 8})->all($by->('id', 'buyers.name'))->{rows}),
        [[2, 'secret']], "$name: another tenant";

    # Nested query
    my $own  = $seven->(contract({products => 1, buyers => 1}));
    my $rows = $own->all($by->('id', 'c.buyer')->with_cte('c', $own->read_domain, $q->('id', $E->field('buyers.name')->as('buyer')),
        join => {owner_key => 'id', related_key => 'id', type => 'left'}));
    is_deeply $sorted->($rows->{rows}), [[1, 'own'], [1, 'third']], "$name: a nested query keeps to the tenant";

    my $handler = Selecto::API::EngineHandler->new(aggregate_selections => 1);
    is_deeply $sorted->($handler->query($own, {select => ['id', 'buyers.name']})->{rows}), $sorted->([[1, 'own'], [1, 'third']]),
        "$name: the query route keeps to the tenant";
    is code_of(sub { $handler->query($open->(contract({products => 1, buyers => 1})), {select => ['id', 'buyers.name']}) }), 'missing_tenant_scope',
        "$name: the query route needs a tenant";
    if ($mysql) { $dbh->do("DROP TABLE $_") for @names }
}

done_testing;
