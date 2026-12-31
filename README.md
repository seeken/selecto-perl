# Selecto

Selecto is a governed data-access layer for Perl applications. Your code
reads and writes through *domains*. A domain is one window onto the database:
a root table, the relationships that can be followed from it, the fields it
publishes and what may be written through it. An application usually has
several domains over the same tables, often one for each thing that reads
them: a screen, an HTTP API, an AI agent.

Selecto builds immutable queries against a domain, compiles them to
parameterized SQL for your database, and executes portable writes only when
the domain explicitly allows them. Tenant scope, field visibility and write
permissions travel with the domain instead of being re-checked in every
controller. The core is HTTP-neutral: it takes a DBI handle and returns plain
Perl data, so it fits behind any web framework, job runner or command-line
tool.

Selecto is beta software (version 0.6.0). Its contracts follow the
cross-language Selecto protocol, and the PostgreSQL adapter is certified
against the shared specification suite.

## How it fits together

- **The host owns the connection.** Selecto never opens one: you pass in a DBI
  handle you configured, and you disconnect it.
- **A domain** (`Selecto::Domain`) declares what may be read and written
  through one root table: its columns and types, the relationships that can be
  followed, the fields that stay internal, the `writes` contract and the named
  actions. It is plain data, loaded with `Selecto::Domain->parse`.
- **An engine** (`Selecto::Engine`) pairs one domain with one database adapter
  (`Selecto->adapter(sqlite => (dbh => $dbh))`) and, where a table holds
  several tenants' rows, the trusted tenant (`->with_tenant($id)`). It is the
  object your code talks to.
- **Queries** (`$engine->query`, `Selecto::Query`, `Selecto::Expression`) are
  immutable builders. Every field path is resolved against the domain, the
  query compiles to a `Selecto::Statement` (SQL text and bound parameters),
  and `$engine->all` or `$engine->stream` runs it.
- **Writes** (`$engine->write_command`, `$engine->execute_write`) and
  **actions** (`$engine->plan_action`, `$engine->execute_action`) run only
  where the domain allows them: a write is checked against the `writes`
  contract before the adapter sees it, and an action is declared by the
  domain; one that declares a capability is authorized by your policy
  callback.
- **Your own code is trusted; public surfaces are stricter.** A query built
  in host code may name internal fields. A tenant is always needed, in host
  code too: rows that belong to a tenant are not read before you say whose,
  unless the domain is a report over all tenants (`"tenants": "all"`).
  `Selecto::API::EngineHandler`,
  `Selecto::CannedPage` and `Selecto::CoDomain` accept only public fields and
  refuse a tenant-field domain whose engine carries no tenant boundary.
- **Errors are typed.** Every refusal is a `Selecto::Error` with a stable
  `code`.

## Installation

Selecto needs Perl 5.34 or newer.

```sh
cpanm Selecto
```

The core does not force any database driver. Install the DBD for each
database you use:

| Database             | Adapter name | Driver                                      |
| -------------------- | ------------ | ------------------------------------------- |
| PostgreSQL           | `postgresql` | `DBD::Pg` >= 3.21.2                            |
| SQLite               | `sqlite`     | `DBD::SQLite` 1.64+                         |
| MySQL                | `mysql`      | `DBD::MariaDB` 1.24+                        |
| MariaDB              | `mariadb`    | `DBD::MariaDB` 1.24+                        |
| DuckDB               | `duckdb`     | `DBD::DuckDB` 0.16+                         |

See [Databases](#databases) for what each database supports and what
its sessions must be set to.

To install from a git checkout:

```sh
git clone https://github.com/seeken/selecto-perl.git
cd selecto-perl
cpanm --installdeps .
perl Makefile.PL && make test && make install
```

### Verifying XS acceleration

Selecto includes optional C/XS kernels (`Selecto::XS`) that accelerate
analytics pipelines, CSV/TSV export encoding, response-budget checks, and
Data Rules evaluation. When installing from a git checkout, you must run
`perl Makefile.PL && make` for the XS extension to compile and load; if the XS
extension is not built (or when `SELECTO_PERL_NO_XS=1` is set), callers fall
back transparently to pure Perl.

Verify that `Selecto::XS` is active after installing:

```sh
perl -MSelecto::XS -e 'print Selecto::XS->available, "\n"'
```

From an uninstalled git checkout after `perl Makefile.PL && make`, pass
`-Mblib`:

```sh
perl -Mblib -MSelecto::XS -e 'print Selecto::XS->available, "\n"'
```

This prints `1` when the compiled XS extension is loaded and `0` when running
in pure-Perl mode.

## Quick start

This complete program uses an in-memory SQLite database (`cpanm DBD::SQLite`).

```perl
use strict;
use warnings;
use DBI;
use Selecto;

# Selecto never opens connections itself: bring any DBI handle.
my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '',
    {RaiseError => 1, PrintError => 0, AutoCommit => 1});
$dbh->do('CREATE TABLE suppliers (id INTEGER PRIMARY KEY, name TEXT NOT NULL)');
$dbh->do('CREATE TABLE products (id INTEGER PRIMARY KEY, name TEXT NOT NULL,
    supplier_id INTEGER, price DECIMAL(10,2), stock INTEGER NOT NULL)');
$dbh->do(q{INSERT INTO suppliers VALUES (1, 'Acme'), (2, 'Globex')});
$dbh->do(q{INSERT INTO products VALUES
    (1, 'Anvil', 1, 49.99, 3), (2, 'Rope', 1, 9.50, 0), (3, 'Tent', 2, 120.00, 7)});

# 1. Describe what may be read and written: the domain.
my $domain = Selecto::Domain->parse({
    schema_version     => 1,
    domain_version     => '1.0.0',       # published identity; Selecto::API needs
    domain_fingerprint => 'products-v1', # these two, plain queries do not
    name   => 'Products',
    source => {
        source_table => 'products',
        primary_key  => 'id',
        fields  => [qw(id name supplier_id price stock)],
        columns => {
            id          => {type => 'integer'},
            name        => {type => 'string'},
            supplier_id => {type => 'integer'},
            price       => {type => 'decimal'},
            stock       => {type => 'integer'},
        },
        associations => {
            supplier => {queryable => 'suppliers',
                owner_key => 'supplier_id', related_key => 'id'},
        },
    },
    schemas => {
        suppliers => {
            source_table => 'suppliers', primary_key => 'id',
            fields  => [qw(id name)],
            columns => {id => {type => 'integer'}, name => {type => 'string'}},
            associations => {},
        },
    },
    joins  => {supplier => {type => 'left'}},
    writes => {
        operations => {update => {enabled => 1}},
        fields     => {stock  => {updatable => 1}},
    },
});

# 2. Pair it with an adapter for your database.
my $engine = Selecto::Engine->new(
    domain  => $domain,
    adapter => Selecto->adapter(sqlite => (dbh => $dbh)),
);

# 3. Build an immutable query and run it.
my $query = $engine->query
    ->select('name', 'supplier.name', 'price')
    ->where(Selecto::Expression->gt('stock', 0))
    ->order_by('name')
    ->limit(10);

my $result = $engine->all($query);
print join(', ', @{$result->{columns}}), "\n";
print join(' | ', @$_), "\n" for @{$result->{rows}};
$dbh->disconnect;
```

Output:

```text
name, supplier.name, price
Anvil | Acme | 49.99
Tent | Globex | 120
```

The remaining examples reuse this setup before its final disconnect. Keep the
connection until all statements and streams have finished, then disconnect it.
See [connection and stream ownership](docs/ownership.md) for cleanup and
Mojolicious worker integration.

## Core concepts

### Domains

A `Selecto::Domain` is the contract for one root table: its columns and
types, its relationships to other tables, which fields are internal, and which
writes are allowed. Every field path a query names (`name`,
`supplier.name`, `supplier.region.code`) is resolved against the domain; an
unknown path is an error, not a guess. Authored and exported domain documents
are plain data: store them as JSON, generate them from a schema, compose them
from overlays, and fingerprint them. A loaded `Selecto::Domain` owns its
immutable metadata; use accessors and derivation methods instead of modifying
its implementation storage. See `perldoc Selecto::Domain` for the full format, including
computed columns, many-to-many "through" associations and inline value lists.
`selecto-domain check` validates an authored document offline with the same
rules; see [check an authored domain](docs/domain-check.md)
and [check your domains before an update](docs/check-your-domains.md).

### Queries and expressions

`Selecto::Query` objects are immutable: a builder method returns a query and
never changes the one it was called on. Filters, selections and aggregates are
`Selecto::Expression` values, and their literal values become bound
parameters; `limit`, `offset` and window-frame offsets are written into the
SQL as integers.

Repeated `where` (or `filter`) calls AND their predicates in call order, and
repeated `select` calls append. `replace_where`, `clear_where`,
`replace_selections` and `clear_selections` reset the caller's clauses; the
domain's required predicate and the trusted tenant scope always survive.

```perl
my $totals = $engine->all(
    $engine->query
        ->select('supplier.name',
            Selecto::Expression->count->as('products'),
            Selecto::Expression->sum('stock')->as('units'))
        ->where(Selecto::Expression->any(
            Selecto::Expression->text_contains('name', 'n'),
            Selecto::Expression->between('price', 100, 200)))
        ->group_by('supplier.name')
        ->order_by('supplier.name'));
print join(' | ', @$_), "\n" for @{$totals->{rows}};

# Look at the SQL without running it.
my $statement = $engine->compile($query);
print $statement->sql, "\n";
print join(', ', @{$statement->params}), "\n";   # the bound values
```

The text is the statement Selecto compiled; an adapter may wrap it for
transport when it runs it. Run a compiled statement with
`$engine->adapter->execute_query($statement)`, which checks the connection
and decodes the results.

Filters can also be written as a portable array AST, which is how they
usually arrive from a client:

```perl
my $filter = Selecto::Expression->from_filter_ast(
    ['and', [['gte', 'stock', 1], ['starts_with', 'supplier.name', 'Ac']]]);
my $rows = $engine->all($engine->query->select('name')->where($filter))->{rows};
```

`perldoc Selecto::Query` covers CTEs, recursive CTEs, set operations and
rollups; `perldoc Selecto::Expression` documents the expression constructors,
including window functions; streaming is `stream` in `perldoc Selecto::Engine`.

### Engines and adapters

A `Selecto::Engine` binds one domain to one adapter and is the object your
code talks to. Adapters are looked up by name with `Selecto->adapter`, and each
wraps a DBI handle you own. Adapters report what they support
(`$engine->adapter->supports('rollup')`), and a query that needs an
unsupported feature fails before the query is sent.

Large results can be read row by row:

```perl
my $stream = $engine->stream($engine->query->select('id', 'name')->order_by('id'),
    fetch_size => 500);
while (my $row = $stream->next) {
    print "$row->[0] $row->[1]\n";
}
$stream->close;
```

See [database notes](docs/databases.md) for transaction modes and adding an
adapter, and [connections and streams](docs/ownership.md) for stream cleanup.

### Portable writes

Writes are commands checked against the domain's `writes` contract before the
adapter sees them. The default write policy is strict: an operation or field
the domain does not grant is refused. `expected_count` is enforced inside the
transaction, and a mismatch rolls back.

```perl
my $command = $engine->write_command(
    operation      => 'update',
    assignments    => {stock => 10},
    filter         => ['eq', 'id', 2],
    expected_count => 1,
);
print $engine->preview_write($command)->{sql}, "\n";   # compile only
my $written = $engine->execute_write($command);
print $written->affected_rows, " row updated\n";

# price is not writable in this domain, so this is refused.
eval { $engine->write_command(operation => 'update',
    assignments => {price => 1}, filter => ['eq', 'id', 2]) };
print $@->code, "\n";                                  # write_field_not_writable
```

A domain's required predicate (see `with_required_predicate`) guards writes
as well as reads; the [security checklist](docs/security-checklist.md) lists
what that refuses. Batches, multi-table write graphs, arithmetic assignments
and query-guarded writes are described in `perldoc Selecto::Write`.
`$engine->write()` and `$engine->action($name)` are the fluent forms of writes
and named domain actions; see
[fluent writes and editable rows](docs/fluent-writes.md) for domain
configuration, SQL previews, permission checks and transaction lifetime.

### Tenant scope

When one table holds several tenants' rows, declare the tenant field and give
the engine the tenant from your authenticated session. Reads are then scoped
automatically, inserts receive the tenant, and a command whose tenant value
excludes the engine's tenant fails.

The field is `tenant_field` on the domain's source. Bind the tenant once with
`$engine = $engine->with_tenant(8)`; the value comes from your session, never
from the request body. Trusted `with_tenant` fills omitted tenant assignments.
A write whose tenant filter or assignment excludes the engine's tenant is
refused with `tenant_mismatch`; an `IN` list that includes it is narrowed to it.
Domains that express the boundary as a required predicate instead are covered
under `with_required_predicate` in `perldoc Selecto::Domain`.

[Tenant scope](docs/tenant-scope.md) has a runnable example, and the
[security checklist](docs/security-checklist.md) covers the tenant boundary on
writes, references to other tenants' rows and the public surfaces.

### Governed actions

Actions are named, declared state changes such as "archive" or "restock". A
caller asks for an action by name and target; the domain decides the
operation, the assignments and the preconditions. When the action declares a
capability, your policy callback decides whether the caller may run it, and
without a callback it is refused (`missing_capability_resolver`). An action
that declares no capability is enabled.

`$engine->plan_action({action => 'restock', target => 2})` plans an action the
domain declares under `actions`, and `$engine->execute_action($plan,
resolver => $policy, context => {...})` runs it. For an action with a
capability it first asks your policy callback, which returns `'enabled'`,
`'disabled'` or `'hidden'`, or consumes a single-use grant passed as `grant`.
`$engine->action($name)` is the fluent form.

[Governed actions](docs/actions.md) has a runnable example that continues the
quick start. `perldoc Selecto::Action` covers inputs, variants, bulk targets
and single-use grants for confirm-then-execute flows.

### Errors

Selecto refusals are `Selecto::Error` exceptions with a stable
`code`, a human-readable `message` and a `details` hash. Match on `code`, not
on the message text.

```perl
use Scalar::Util qw(blessed);

my $ok = eval { $engine->all($engine->query->select('cost_price')); 1 };
if (!$ok) {
    my $error = $@;
    die $error unless blessed($error) && $error->isa('Selecto::Error');
    print $error->code, ': ', $error->message, "\n";   # unknown_field: ...
}
```

Code constants can be imported (`use Selecto::Error qw(MISSING_TENANT_SCOPE);`,
or `:codes` for the whole catalog), and `Selecto::Error->is_known_code($code)`
tells whether a code is in the catalog; see `perldoc Selecto::Error`.
Plain DBI driver errors are sanitized as `query_error` or a specific
`database_*_violation` code, without the driver's message. Concrete DBI adapters
preserve blessed host exceptions, including cancellation objects, after cleanup;
rethrow those unchanged as in the example. Only during the `COMMIT` of a write do
they become the `cause` of `transaction_outcome_unknown`. See [ownership](docs/ownership.md)
for driver limits and cleanup error precedence.

## Databases

The bundled adapters are `postgresql`, `sqlite`, `mysql`, `mariadb` and
`duckdb`. A feature an adapter cannot express fails with a `Selecto::Error`
instead of falling back to something weaker.

- **PostgreSQL**: with no transaction open, a generated read that locks no
  rows is one autocommit statement. Results are the values `DBD::Pg` fetched
  unless you ask for canonical values.
- **SQLite**: the adapter checks the connected library for CTEs, window
  frames, RETURNING, JSON1 and FTS5, and emulates rollups with `UNION ALL`.
  Named timezones, LATERAL and row locks are unsupported.
- **MySQL and MariaDB**: separate adapters over `DBD::MariaDB`. Every
  generated read, stream and write first checks that the session is UTC,
  utf8mb4 and strict `sql_mode`, and refuses any other session with
  `invalid_connection`.
- **DuckDB**: has no savepoints, so a managed write inside an open
  transaction is refused. For a tenant, only deletes work for now: an insert,
  update or upsert is refused.

Every write, batch and graph is atomic, and Selecto never commits work it did
not start. [Database notes](docs/databases.md) has the per-database detail,
the transaction modes, PostgreSQL result values and how to add an adapter.

## Beyond the core

- [HTTP API](docs/http-api.md): `Selecto::API` implements the canonical
  Selecto HTTP contract as a function from a request hash to a response hash
  that calls the query and write handlers you supply, and
  `Selecto::API::EngineHandler` turns query and write bodies into governed
  engine calls. The document has a runnable example and covers write
  grants, domain publication, diagnostics, OpenAPI, CSV, TSV and optional XLSX
  (`Excel::Writer::XLSX`) exports, and the `Selecto::API::RemoteQuery` and
  `Selecto::API::NestedDetail` envelopes.
- [Explorer queries](docs/explorer-query.md): `Selecto::API::Explorer` serves
  aggregate queries, with transport-neutral `prepare` and `execute_prepared`
  methods for MCP and other trusted hosts.
- [SPA wire](docs/spa-wire.md): `Selecto::API::Spa` serves governed queries,
  exports and row refresh to the Vue, React, Svelte and Angular explorers.
- [Selecto::Components](https://github.com/seeken/selecto-perl-components), a
  separate distribution, is a ready-made Mojolicious user interface (an
  explorer, saved views, action dialogs) built on this core.
- Data Rules: domains can declare all 29 portable Data Rules operators and
  six text normalizers, evaluated on public writes and collection actions
  before dispatch. Start with
  [field-local Perl authoring](docs/field-rules-authoring.md); see
  [native rule admission](docs/data-rules-native.md) for input boundaries and
  resource limits.
- [Governed saved-view rows](docs/saved-views-governance.md): row revisions
  and host-bound fields for records such as saved views.
- [Domain catalog](docs/domain-catalog.md): `Selecto::DomainCatalog` lists
  code, file and revisioned-store domains and reports declaration diffs
  without executing queries; `$domain->authorization_surface` describes read,
  write and action surfaces. Hosts retain all privilege decisions.
- [Database row-policy context](docs/db_context.md): a declared,
  transaction-local database role and settings for PostgreSQL reads, streams
  and governed writes. Other adapters refuse a context.
- [Telemetry](docs/telemetry.md): `Selecto::Telemetry`, an HTTP-neutral
  synchronous observer and independent read-audit hook.
- [Query features](docs/query-features.md): set operations across domains,
  nested queries and tenants, `date_trunc`, statistics and JSON path tests.
- [Compile cache](docs/compile_cache.md): flat PostgreSQL/SQLite reads use a
  bounded pure-Perl render-plan cache, with live checks and an opt-out.
- [Security checklist](docs/security-checklist.md) and
  [resource and authority boundaries](docs/security-boundaries.md): what to
  check before exposing a domain, and the limits a host sets.
- Design notes: [action preconditions](docs/action-preconditions.md),
  [typed insert admission](docs/typed-insert-admission.md),
  [SQLite owned-set synchronization](docs/sqlite-owned-sync.md),
  [analytics units](docs/analytics-units.md) and
  [DuckDB result transport](docs/duckdb-result-transport.md).
- [Migration notes](docs/migration.md) and [Changes](Changes), for code
  written against an earlier release.

After installing, `perldoc Selecto` gives an overview and a map of the core,
database and integration modules. These features have their own manual pages:

- `Selecto::QueryLibrary` - named, parameterized segments, projections,
  orderings and views declared in the domain.
- `Selecto::CannedPage` - faceted search pages with counts and drill-down.
- `Selecto::CoDomain` - governed lookups into another domain.
- `Selecto::Domain::DSL` and `Selecto::Domain::Registry` - overlays for
  customizing shared domains, and server-owned name-to-domain resolution.
- `Selecto::Importer` - CSV inspection and governed import previews.
- `Selecto::Files` - an HTTP-neutral attachment facade (experimental).
- `Selecto::FieldPolicy` - resolve which form fields are hidden, read-only or
  editable.

## Development

### Test tiers

After installing dependencies, run `mise run build` once and again when
`Selecto.xs` changes. Use the same Perl build for both sibling repositories.

| Command | When | Coverage |
| --- | --- | --- |
| `mise run test:fast` | While editing | Two local TAP workers run the named domain, query, adapter, API, action, cache, tenant, write and rollback tests. Requires DBD::SQLite. |
| `mise run test:full` | Before handoff or release | Existing `verify` checks both CLIs, discovers the entire runtime suite, then builds and runs the distribution tests. The author suite in `xt` runs even if verification fails. |

The fast list lives in `ci/test-fast`. Run the files you changed as well.
New tests are automatically in the full suite. Add short regression tests
to the fast list when they cover a common path. The full tier requires the
[pinned author dependencies](docs/author-workflow.md). Use a disposable
database for live tests and check the skipped tests in the output. Run the
observer package and central PostgreSQL certificate separately for release.
The existing `test` and `verify` commands retain their original scope.

```sh
cpanm --installdeps .
prove -lr t
perl Makefile.PL && make test
```

Tests that need a live server are skipped unless you provide a disposable
database: `SELECTO_PERL_TEST_POSTGRES_URL`, `SELECTO_PERL_TEST_MYSQL_URL`,
`SELECTO_PERL_TEST_MARIADB_URL`. SQLite and
DuckDB tests run in memory when their drivers are installed. Test data must be
synthetic, and credentials must never appear in fixtures or output.

Contributors can run the [pinned author checks](docs/author-workflow.md) with
`mise run author`; they are optional dependencies for package consumers.

In a git checkout, `bin/selecto-certify` runs the Selecto observation protocol
against an adapter for the central cross-language certification harness. It is
not installed from CPAN: it needs the sibling `selecto-perl-certification`
checkout (or `SELECTO_LIVE_SELECTO_PERL_CERTIFICATION` pointing at one); see
`perldoc bin/selecto-certify`.

Issues and pull requests are welcome at
<https://github.com/seeken/selecto-perl>.

## License

Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under the Artistic License 2.0 (GPL
compatible). See [LICENSE](LICENSE).
