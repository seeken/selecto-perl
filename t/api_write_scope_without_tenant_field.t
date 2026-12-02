use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Selecto;
use Selecto::API::EngineHandler ();

# An engine may carry a trusted tenant scope while the domain it writes has no
# tenant field and no write tenant scope (a host scopes every engine the same
# way). Required-field admission must then treat no field as tenant-bound and
# carry on, instead of dereferencing the absent write tenant scope.

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

my $domain = Selecto::Domain->parse({
    schema_version => 1, name => 'Products', domain_version => '1',
    domain_fingerprint => 'sha256:api-write-scope-without-tenant-field',
    source => {
        source_table => 'products', primary_key => 'id', fields => [qw(id name)],
        columns => {id => {type => 'integer'}, name => {type => 'string'}},
        associations => {},
    },
    schemas => {}, joins => {},
    writes => {
        operations => {update => {enabled => 1}, insert => {enabled => 1}},
        fields => {name => {insertable => 1, updatable => 1, required => 1}},
    },
});
ok(!defined $domain->tenant_field, 'the domain has no tenant field');
ok(!defined $domain->write_tenant_scope, 'the domain has no write tenant scope');

my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
$dbh->do('CREATE TABLE products (id integer primary key, name text not null)');
$dbh->do(q{INSERT INTO products VALUES (1, 'old')});
my $engine = Selecto::Engine->new(
    domain => $domain, adapter => Selecto->adapter(sqlite => (dbh => $dbh)), scope => {tenant => 10},
);
my $handler = Selecto::API::EngineHandler->new;

my $updated = eval {
    $handler->write($engine, {operation => 'update', assignments => {name => 'new'},
        filters => [{field => 'id', op => 'eq', value => 1}]});
};
is($@, '', 'a scoped engine updates a domain without a tenant field');
is($dbh->selectrow_array('SELECT name FROM products WHERE id = 1'), 'new', 'the update is stored');

my $missing = eval { $handler->write($engine, {operation => 'insert', assignments => {}}); 1 } ? undef : $@;
isa_ok($missing, 'Selecto::Error', 'an insert without the required field');
is($missing && $missing->code, 'missing_required_write_fields', 'required fields are still enforced');

done_testing;
