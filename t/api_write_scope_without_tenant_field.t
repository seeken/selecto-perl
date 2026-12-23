use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Selecto;
use Selecto::API::EngineHandler ();

# An engine may carry a trusted tenant while the domain it writes has no tenant
# field and no write tenant scope. The tenant would limit nothing, so the write
# is refused. A table that all tenants share is written by an engine without one.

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
my $update = {operation => 'update', assignments => {name => 'new'},
    filters => [{field => 'id', op => 'eq', value => 1}]};
my $refused = eval { $handler->write($engine, $update); 1 } ? undef : $@;
isa_ok($refused, 'Selecto::Error', 'an update by a scoped engine');
is($refused && $refused->code, 'missing_tenant_scope', 'it is refused');
is($dbh->selectrow_array('SELECT name FROM products WHERE id = 1'), 'old', 'nothing is stored');

my $shared = Selecto::Engine->new(domain => $domain, adapter => Selecto->adapter(sqlite => (dbh => $dbh)));
ok(eval { $handler->write($shared, $update); 1 }, 'an engine without a tenant updates the shared table') or diag $@;
is($dbh->selectrow_array('SELECT name FROM products WHERE id = 1'), 'new', 'the update is stored');

my $missing = eval { $handler->write($engine, {operation => 'insert', assignments => {}}); 1 } ? undef : $@;
isa_ok($missing, 'Selecto::Error', 'an insert without the required field');
is($missing && $missing->code, 'missing_required_write_fields', 'required fields are still enforced');

done_testing;
