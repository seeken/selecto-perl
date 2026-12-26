use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use JSON::PP ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::API::EngineHandler ();
use Selecto::Engine ();
use Selecto::Expression ();
use lib 't/lib';
use RefusedOnLoad ();

# A public write on a table that all tenants share cannot ask about the rows of a
# relation that has a tenant: neither its own filter nor a condition of the
# domain reaches one, and no statement is sent.

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

my $T   = JSON::PP::true;
my $E   = 'Selecto::Expression';
my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0});
$dbh->do($_) for 'CREATE TABLE products (id INTEGER PRIMARY KEY, name TEXT)',
    'CREATE TABLE orders (id INTEGER PRIMARY KEY, product_id INTEGER, tenant_id INTEGER, total INTEGER)',
    "INSERT INTO products VALUES (1, 'widget'), (2, 'gadget')", 'INSERT INTO orders VALUES (1, 1, 7, 10), (2, 2, 8, 9999)';

sub raw {
    my (%extra) = @_;
    my $column = sub { return {type => $_[0], computed => {@_[1 .. $#_]}} };
    return {
        schema_version => 1, name => 'Products',
        source => {source_table => 'products', primary_key => 'id', fields => [qw(id name sold any)],
            columns => {id => {type => 'integer'}, name => {type => 'string'},
                sold => $column->('integer', kind => 'association_aggregate', association => 'orders', function => 'sum', field => 'total'),
                any  => $column->('boolean', kind => 'association_exists', association => 'orders')},
            associations => {orders => {queryable => 'orders', owner_key => 'id', related_key => 'product_id', cardinality => 'many'}}},
        schemas => {orders => {source_table => 'orders', primary_key => 'id', tenant_field => 'tenant_id', associations => {},
            fields => [qw(id product_id tenant_id total)], columns => {map { ($_ => {type => 'integer'}) } qw(id product_id tenant_id total)}}},
        joins  => {orders => {type => 'left'}},
        writes => {scope => {shared => $T}, operations => {update => {enabled => $T}, delete => {enabled => $T}}, fields => {name => {updatable => $T}}},
        %extra,
    };
}

my $handler = Selecto::API::EngineHandler->new;
my @sent;
sub code_of {
    my ($domain, $filter, @scope) = @_;
    my $engine = Selecto::Engine->new(domain => $domain, adapter => Selecto->adapter(sqlite => (dbh => $dbh)), @scope);
    @sent = ();
    local $dbh->{Callbacks} = {map { ($_ => sub { push @sent, $_[1] // '' unless ($_[1] // '') eq 'SELECT sqlite_version()'; return }) } qw(prepare do begin_work)};
    return 'ok' if eval { $handler->write($engine, {operation => 'update', assignments => {name => 'x'},
        filters => [{field => 'id', op => 'eq', value => 2}, @$filter]}); 1 };
    return blessed($@) && $@->can('code') ? $@->code : "died: $@";
}

my %reaching = (
    'a sum over the relation'  => {field => 'sold', op => 'gt', value => 100},
    'whether it has a row'     => {field => 'any', op => 'eq', value => 1},
    'a field of the relation'  => {field => 'orders.total', op => 'gt', value => 100},
    'an exists of it'          => {op => 'exists', association => 'orders'},
);
# Such a domain does not load. The write settings hold without that refusal too.
my $plain = RefusedOnLoad::parse(shared_to_tenant => raw());
for my $label (sort keys %reaching) {
    for my $scope ([], [scope => {tenant => 7}]) {
        isnt code_of($plain, [$reaching{$label}], @$scope), 'ok', "$label is refused as a filter" . (@$scope ? ', with a tenant too' : '');
        is_deeply \@sent, [], 'before any statement';
    }
}
my %conditions = (
    'a computed field' => $E->gt('sold', 100),
    'a joined field'   => $E->gt('orders.total', 100),
    'an exists'        => $E->exists('orders'),
);
for my $label (sort keys %conditions) {
    isnt code_of($plain->with_required_predicate($conditions{$label}), []), 'ok', "$label in a condition of the domain is refused";
    is_deeply \@sent, [], 'before any statement';
}
is code_of($plain, []), 'ok', 'a write of the shared table alone needs no tenant';

# A computed field has no column whose value a write can assign or return.
my $engine = Selecto::Engine->new(domain => $plain, adapter => Selecto->adapter(sqlite => (dbh => $dbh)));
my %row    = (relation => 'products', predicate => $E->eq('id', 2), expected_count => 1);
for my $field (qw(sold any)) {
    my %ways = (
        assigned => {%row, operation => 'update', assignments => {name => Selecto::Write::Expression->field($field)}},
        updated  => {%row, operation => 'update', assignments => {name => 'x'}, metadata => {returning => [$field]}},
        deleted  => {%row, operation => 'delete', assignments => {}, metadata => {returning => [$field]}},
    );
    for my $way (sort keys %ways) {
        eval { $engine->execute_write(Selecto::Write::Command->new(%{ $ways{$way} })); 1 };
        is blessed($@) && $@->can('code') ? $@->code : "$@", 'unknown_field', "$field $way";
    }
}

done_testing;
