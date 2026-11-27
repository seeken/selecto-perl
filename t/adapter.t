use 5.034;
use strict;
use warnings;
use Test::More;
use Scalar::Util qw(refaddr);
use lib 't/lib';
use lib 't/fixtures/Selecto-Adapter-FutureDB/lib';
use TestSelecto;
use Selecto;

is_deeply(
    [grep { exists $INC{$_} } qw(
        Selecto/DuckDB.pm
        Selecto/MariaDB.pm
        Selecto/MSSQL.pm
        Selecto/MySQL.pm
        Selecto/PostgreSQL.pm
        Selecto/SQLite.pm
    )],
    [],
    'loading the core leaves concrete adapters unloaded',
);

my $dbh = TestSelecto::DBH->new;
my $adapter = Selecto->adapter(postgresql => (dbh => $dbh));
isa_ok($adapter, 'Selecto::PostgreSQL', 'default registry builds PostgreSQL by name');
my $sqlite = Selecto->adapter(sqlite => (dbh => $dbh));
isa_ok($sqlite, 'Selecto::SQLite', 'default registry builds SQLite by name');
my $duckdb = Selecto->adapter(duckdb => (dbh => $dbh));
isa_ok($duckdb, 'Selecto::DuckDB', 'default registry builds DuckDB by name');
my $mysql = Selecto->adapter(mysql => (dbh => $dbh));
isa_ok($mysql, 'Selecto::MySQL', 'default registry builds MySQL by name');
my $mariadb = Selecto->adapter(mariadb => (dbh => $dbh));
isa_ok($mariadb, 'Selecto::MariaDB', 'default registry builds MariaDB by name');
is_deeply(
    Selecto->available_adapters,
    ['duckdb', 'mariadb', 'mysql', 'postgresql', 'sqlite'],
    'available adapter names are discoverable',
);
is($adapter->contract_version, 1, 'adapter contract is versioned');

eval { Selecto->adapter(oracle => (dbh => $dbh)) };
is($@->code, 'unknown_adapter', 'unregistered databases fail with a portable adapter error');

require Selecto::Adapter::FutureDB;
my $future = Selecto->adapter(futuredb => (dbh => $dbh));
isa_ok($future, 'Selecto::Adapter', 'a separately implemented database can register without core changes');
is($future->name, 'futuredb', 'registered adapter retains its portable name');

eval {
    Selecto::Adapter::Registry->default->register(
        futuredb => 'Selecto::Adapter::FutureDB',
        contract_version => 1,
    );
};
is($@->code, 'duplicate_adapter', 'duplicate stable adapter names fail closed');

eval {
    Selecto::Adapter::Registry->new->register(
        legacydb => 'Selecto::Adapter::FutureDB',
        contract_version => 999,
    );
};
is($@->code, 'adapter_contract_mismatch', 'adapter contract version mismatches fail closed');

# An external adapter can use a driver with its own blessed error family.
# The default normalizer must keep that family behind Selecto's wire boundary.
{
    package ForeignDriverFailure;
    use overload '""' => sub { 'synthetic private driver detail' }, fallback => 1;
}
my $driver_error = bless {}, 'ForeignDriverFailure';
my $normalized = $future->normalize_error($driver_error);
isa_ok($normalized, 'Selecto::Error', 'foreign driver failures retain the public Selecto error family');
is($normalized->code, 'query_error', 'a blessed foreign driver failure retains the default wire code');
is_deeply($normalized->details, {cause => 'ForeignDriverFailure'}, 'the driver class is safe structured metadata');
is($normalized->message, 'Execution failed', 'the default normalizer does not expose driver diagnostic text');
my $unknown = Selecto::Error->new(code => 'future_native_refusal', message => 'refused');
is(refaddr($future->normalize_error($unknown)), refaddr($unknown), 'native errors with unknown codes pass through by identity');
is($future->normalize_error($unknown)->code, 'future_native_refusal', 'unknown native wire codes remain exact');

done_testing;
