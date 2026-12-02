# Selecto

Repeated `where` (or `filter`) calls AND predicates in call order. Repeated
`select` calls append, preserving order and duplicates; empty append is a no-op.
Use `replace_where` / `clear_where` and `replace_selections` / `clear_selections`
when resetting caller clauses. Domain required predicates and trusted tenant
scope always survive. This breaks the former replacement behavior; see
[Query POD](lib/Selecto/Query.pm) for the native contract and empty query default.

Selecto is a governed data-access layer for Perl applications. You describe a
table and its relationships once, as a *domain*; Selecto then builds immutable
queries against that domain, compiles them to parameterized SQL for your
database, and executes portable writes only when the domain explicitly allows
them. Tenant scope, field visibility and write permissions travel with the
domain instead of being re-checked in every controller. The core is
HTTP-neutral: it takes a DBI handle and returns plain Perl data, so it fits
behind any web framework, job runner or command-line tool.

Selecto is alpha software (version 0.5.0). Its contracts follow the
cross-language Selecto protocol, and the PostgreSQL adapter is certified
against the shared specification suite.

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
| Optional SQL Server package | `mssql` | `Selecto-SqlServer`; its own driver dependencies |
| DuckDB               | `duckdb`     | `DBD::DuckDB` 0.16+                         |

See [Database notes](#database-notes) for what each database supports and what
its sessions must be set to.

XLSX export is optional. Query, JSON, CSV and TSV use the core dependencies;
install `Excel::Writer::XLSX` 1.10 or newer when Excel exports are needed:

```sh
cpanm Excel::Writer::XLSX
# From a checkout: cpanm --installdeps --with-feature=xlsx .
```

`Selecto::API::ResultFormatter->capabilities->{xlsx}` reports whether the
writer is available. An explicit XLSX request without it raises
`Selecto::Error` with code `missing_optional_feature` and installation details.

To install from a git checkout:

```sh
git clone https://github.com/seeken/selecto-perl.git
cd selecto-perl
cpanm --installdeps .
perl Makefile.PL && make test && make install
```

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

Contributors can run the [pinned author checks](docs/author-workflow.md) with
`mise run author`; they are optional dependencies for package consumers.

## Core concepts

Native fluent writes and named domain actions are available through
`$engine->write()` and `$engine->action($name)`. Bind the trusted tenant once
with `$engine = $engine->with_tenant(8)`; the domain declares its tenant field. Setters return the same local builder;
`execute` consumes it once. Trusted `with_tenant` fills omitted tenant
assignments. PostgreSQL additionally supports transaction-scoped
`return_for_update`, owned related inserts, and read-side `select_for_update`.
See [fluent writes and editable rows](docs/fluent-writes.md) for complete
domain configuration, SQL previews, permission checks, and transaction lifetime.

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

### Queries and expressions

`Selecto::Query` objects are immutable: every builder method returns a new
query. Filters, selections and aggregates are `Selecto::Expression` values,
and every literal becomes a bound parameter.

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

The text is what the adapter sends. Run a compiled statement with
`$engine->adapter->execute_query($statement)`, which checks the connection
and decodes the results.

Filters can also be written as a portable array AST, which is how they
usually arrive from a client:

```perl
my $filter = Selecto::Expression->from_filter_ast(
    ['and', [['gte', 'stock', 1], ['starts_with', 'supplier.name', 'Ac']]]);
my $rows = $engine->all($engine->query->select('name')->where($filter))->{rows};
```

`perldoc Selecto::Query` covers CTEs, recursive CTEs, set operations, window
functions, rollups and streaming; `perldoc Selecto::Expression` lists every
expression constructor.

### Engines and adapters

A `Selecto::Engine` binds one domain to one adapter and is the object your
code talks to. Adapters are looked up by name with `Selecto->adapter`, and each
wraps a DBI handle you own. Adapters report what they support
(`$engine->adapter->supports('rollup')`), and a query that needs an
unsupported feature fails before any SQL is sent.

Large results can be read row by row:

```perl
my $stream = $engine->stream($engine->query->select('id', 'name')->order_by('id'),
    fetch_size => 500);
while (my $row = $stream->next) {
    print "$row->[0] $row->[1]\n";
}
$stream->close;
```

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
as well as reads. Updates and deletes match only rows inside it, inserted
rows must satisfy it (`query_rule_violation`), and upserts are refused
(`query_enforcement_unsupported_operation`). A required predicate that reads
an association field, such as `team.region`, has no portable write form, so
every write on that domain is refused with `query_rule_unsupported_field`.
This goes beyond the shared protocol's earlier rule that required predicates
are read scopes.

Batches, multi-table write graphs, arithmetic assignments and query-guarded
writes are described in `perldoc Selecto::Write`.

### Tenant scope

When one table holds several tenants' rows, declare the tenant field and give
the engine the tenant from your authenticated session. Reads are then scoped
automatically, inserts receive the tenant, and a command that names another
tenant fails.

```perl
$dbh->do('CREATE TABLE notes (id INTEGER PRIMARY KEY, shop_id INTEGER NOT NULL, body TEXT)');
$dbh->do(q{INSERT INTO notes VALUES (1, 7, 'ours'), (2, 8, 'theirs')});

my $notes = Selecto::Domain->parse({
    schema_version => 1,
    name   => 'Notes',
    source => {
        source_table => 'notes', primary_key => 'id', tenant_field => 'shop_id',
        fields  => [qw(id shop_id body)],
        columns => {id => {type => 'integer'}, shop_id => {type => 'integer'},
                    body => {type => 'string'}},
        associations => {},
    },
    writes => {
        scope      => {tenant => {field => 'shop_id', satisfied_by => ['trusted_context']}},
        operations => {insert => {enabled => 1}, update => {enabled => 1}},
        fields     => {body => {insertable => 1, updatable => 1}},
    },
});

# The tenant comes from your authenticated session, never from the request body.
my $shop7 = Selecto::Engine->new(
    domain  => $notes,
    adapter => Selecto->adapter(sqlite => (dbh => $dbh)),
)->with_tenant(7);

my $rows = $shop7->all($shop7->query->select('id', 'body'))->{rows};
print scalar(@$rows), " visible note(s)\n";                   # 1 visible note(s)

$shop7->execute_write($shop7->write_command(
    operation => 'insert', assignments => {body => 'new'}));   # shop_id 7 is added

eval { $shop7->execute_write($shop7->write_command(
    operation => 'update', assignments => {body => 'x'},
    filter => ['eq', 'shop_id', 8])) };
print $@->code, "\n";                                         # tenant_mismatch
```

Domains that express the boundary as a required predicate instead are covered
under `with_required_predicate` in `perldoc Selecto::Domain`.

### Governed actions

Actions are named, declared state changes such as "archive" or "restock". A
caller asks for an action by name and target; the domain decides the
operation, the assignments and the preconditions, and your policy callback
decides whether the caller may run it. Without a callback the action is
refused.

```perl
# Domains are data: derive one that also declares a "restock" action.
my $shop = Selecto::Domain->parse({
    %{$domain->contract},
    actions => {
        restock => {
            type => 'row_action', scope => 'row', capability => 'products.restock',
            preconditions => [['stock', 0]],
            execution => {kind => 'updato', operation => 'update', set => {stock => 25}},
        },
    },
    capabilities => {
        'products.restock' => {operations => ['action', 'update'], action => 'restock'},
    },
});
my $shop_engine = Selecto::Engine->new(domain => $shop, adapter => $engine->adapter);

# Your policy decides; it returns 'enabled', 'disabled' or 'hidden'.
my $policy = sub {
    my ($request, $context) = @_;
    return $context->{role} eq 'manager' ? 'enabled' : 'hidden';
};

my $plan = $shop_engine->plan_action({action => 'restock', target => 2});
my $done = $shop_engine->execute_action($plan,
    resolver => $policy, context => {role => 'manager'});
print $done->{result}->affected_rows, " product restocked\n";

# Product 1 still has stock, so the precondition matches no row.
eval { $shop_engine->execute_action(
    $shop_engine->plan_action({action => 'restock', target => 1}),
    resolver => $policy, context => {role => 'manager'}) };
print $@->code, "\n";                                  # cardinality_mismatch
```

`perldoc Selecto::Action` covers inputs, variants, bulk targets and
single-use grants for confirm-then-execute flows.

Domains can also declare all 29 portable Data Rules operators and six text
normalizers. Public writes and collection actions evaluate actual prospective
stored candidates before dispatch. See [native rule admission](docs/data-rules-native.md)
for input boundaries and resource limits. Start with [field-local Perl authoring](docs/field-rules-authoring.md) and the [protocol guide](https://github.com/seeken/selecto-protocol/blob/main/docs/data-rules-authoring.md).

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

Plain DBI driver errors are sanitized as `query_error` or a specific
`database_*_violation` code, without the driver's message. Concrete DBI adapters
preserve blessed host exceptions, including cancellation objects, after cleanup;
rethrow those unchanged as in the example. See [ownership](docs/ownership.md)
for driver limits and cleanup error precedence.

## Database notes

SQL Server support is provided by the separately selected private [Selecto-SqlServer](https://github.com/seeken/selecto-sqlserver-perl). The default core excludes its implementation and driver dependencies. SQL Server behavior described below applies to that optional package; its native tests and observation entrypoint live there.

On PostgreSQL a generated read is one autocommit statement: no `READ ONLY`
and no transaction of its own, so a view or function of yours that writes is
committed when a generated read reaches it, as it is for your own `SELECT`. A
hand-built read keeps a `READ ONLY` transaction of its own (`BEGIN READ ONLY`,
the query, `ROLLBACK`), which is what refuses a hand-built write (SQLSTATE
25006). With stock `DBD::Pg` a generated read takes two round trips, a ping
and the query, and a hand-built read four. The ping is how Selecto learns the
connection's state before it sends anything: a transaction your code opened
with a raw `BEGIN`, a failed transaction, a statement still in progress or a
lost connection. Selecto also checks whether the driver offers
`pg_transaction_status`, `pg_pipeline` and `pg_can_pipeline`. When it does, it
reads the transaction state without a round trip and sends a hand-built read's
transaction as one libpq pipeline, so either read takes one round trip. Every
check is the same either way. A DBD::Pg 3.22.0 with
these methods (proposed upstream) can be installed from a pinned fork; it
needs libpq 14 or later:

```sh
cpanm https://github.com/seeken/dbdpg/archive/6d80b3fd084394306f4c735fa000b22c037437ab.tar.gz
```

SQLite checks the connected library for CTEs (3.8.3), modern window frames
(3.28.0), RETURNING/write graphs and bounded materialization (3.35.0), JSON1
and FTS5. It supports typed computed values, JSON extraction and structural
containment, JSON/array rowsets, UTC calendar formats and buckets, streaming,
schema introspection and query plans. JSON containment distinguishes missing
keys, null, booleans, numbers and strings recursively. JSON-backed typed
arrays use the existing array builders.

SQLite related collections support stable ordering, per-parent limits/cursors,
scoped through relations and bounded API subtables. A child overflow refuses
the whole response; successful subtable metadata includes `limit` and
`complete=true`. Query execution and streaming preserve the supplied DBI
handle's transaction and `query_only` state. Trusted adapter tools may use
the explicitly named `execute_query_unsafe` method.

FTS5 queries require a supplied root virtual table with fields declared
`fts5` or `text_search_document`; plain/phrase modes quote input, while
boolean/websearch modes use FTS5 query grammar. SQLite named timezones,
LATERAL, rollups and row locks remain unsupported. Decimal calculations use
SQLite floating-point semantics, with no fixed-scale guarantee.

MySQL and MariaDB compare tenant and site identity exactly, as PostgreSQL
does: a text tenant column is compared byte for byte as well as under its
collation, so tenant `t1` never reads or writes the rows of `T1` or `t1 `
whatever the column's (case-insensitive or PAD SPACE) collation is.
Exact comparison applies to columns declared as text (`string`, `text`,
`char`, `varchar`) and to undeclared columns that hold text; a tenant uuid
declared `string` and stored as `CHAR(36)` therefore compares case-sensitively
(store it in one case). Columns declared temporal, decimal, json, uuid or
binary compare as PostgreSQL compares them.
Every MySQL/MariaDB read, stream and write first checks its session, per
call: the time zone must be UTC (`UTC`, `+00:00`, `Etc/UTC`, or `SYSTEM`
on a server whose system zone is UTC; never `GMT`), the client, connection
and result character sets utf8mb4, and `sql_mode` strict
(`STRICT_TRANS_TABLES` or `STRICT_ALL_TABLES`). A connection that breaks it
is refused with `invalid_connection` (`details.reason` names the setting;
`Selecto::API::error_status` answers it with HTTP 500). On MySQL a session must
not set `sql_select_limit` (reason `session_sql_select_limit`); on MariaDB each
generated statement pins it, `group_concat_max_len`, `max_error_count` and
`max_recursive_iterations` for itself.

A generated statement never answers short. What the server says it cut (past the
recursion limit, or a value past `max_allowed_packet`) refuses with `query_error`,
category `result_incomplete`. To see every warning, a generated read raises
`max_error_count` for itself. On MySQL that needs `SESSION_VARIABLES_ADMIN`:
without it the server keeps 1024 warnings, and a read that raises more cannot be
verified and refuses, category `result_unverified`, reason `warnings_unread`.
Grant it to the application role if reads may raise more than 1024 warnings.

## Integration

### Web applications

`Selecto::API::RemoteQuery` adds a fingerprint-bound, bounded scalar-read
envelope for shared canonical clients. Hosts provide a fresh authenticated
engine; complete Domain publication remains opt-in. The sibling
[`selecto-perl-components` stack guide](../selecto-perl-components/docs/canonical-stack.md)
shows the same reader behind native HTMX and Vue, including its current
unsupported wire features and real PostgreSQL verification.

`Selecto::API::NestedDetail` publishes `canonical_nested_detail.v1` for one
configured direct to-many association on the same governed engine. Alternatively,
compose it with an explorer host using `nested_detail => {collection => 'lines'}`.
Its manifest adds `getNestedDetailFeatures`; the existing `/query` route selects
nested validation when `Selecto-Nested-Detail-Context` is present. The HTTP mount
must pass original UTF-8 `raw_body` bytes and that header, and bound incoming
bodies to one MiB. Success returns at most 25 parents with 20 complete children
each, typed array/object rows and an echoed publication context. Oversized
children, hidden fields and unrepresentable values refuse the whole query.
Generic v1 requests keep their existing behavior. The normative contract and
ND001–ND015 fixtures live in the sibling certification harness's
[`docs/canonical_nested_detail.md`](../selecto_backend_certification/docs/canonical_nested_detail.md).

`Selecto::API::Spa` serves the Selecto SPA explorer protocol
(`selecto.spa.*/v1`, spoken by the Vue, React, Svelte and Angular explorers)
from a host-supplied descriptor and engine. It validates explorer requests
and runs them through `Selecto::API::EngineHandler` with its `filter_groups`
and `aggregate_selections` options, so field governance, filter translation
and execution are the canonical API's:

```perl
my $spa = Selecto::API::Spa->new(domains => [{descriptor => $descriptor, engine => $engine}]);
my $response = $spa->request({method => 'POST', path => '/api/selecto/query', body => $json});
# {status => 200, json => {schema => 'selecto.spa.query-response/v1', ...}}
```

The core has no routes or templates. `Selecto::API` implements the canonical
Selecto HTTP contract as a pure function from a request hash to a response
hash, and `Selecto::API::EngineHandler` turns API query and write bodies into
governed engine calls. Your framework maps its request onto that hash and
sends back `status`, `headers` and `body`:

```perl
use Scalar::Util qw(blessed);
use Selecto::API;
use Selecto::API::EngineHandler;

my $api = Selecto::API->new(domain => $engine->domain, base_path => '/api/products');
my $handler = Selecto::API::EngineHandler->new(default_limit => 50, max_limit => 500);
$handler->describe_openapi($api);

# Turn a Selecto::Error into the ['error', ...] shape Selecto::API expects.
my $guard = sub {
    my ($code) = @_;
    my $data;
    my $ok = eval { $data = $code->(); 1 };
    return ['ok', $data] if $ok;
    my $e = $@;
    die $e unless blessed($e) && $e->isa('Selecto::Error');
    return ['error', {status => 422, code => $e->code,
        message => $e->message, details => $e->details}];
};

# In a real app these come from your router; $engine from your auth layer.
my $response = $api->request(
    {method => 'POST', path => '/api/products/query',
     body => {select => ['name', 'stock'], order_by => [{field => 'name'}],
              filters => [{field => 'stock', op => 'gt', value => 0}]},
     accept => 'application/json'},
    {query => sub { my ($body) = @_; $guard->(sub { $handler->query($engine, $body) }) },
     write => sub { my ($body) = @_; $guard->(sub { $handler->write($engine, $body) }) }},
);
print "$response->{status} $response->{headers}{'content-type'}\n";
print $response->{body}, "\n";   # UTF-8 encoded canonical JSON bytes
```

API writes are confined to each operation's authored grants in
`writes.operations`. Without `expected_cardinality` an operation permits exactly
one row; `bulk => 1` is still needed for larger update/delete counts but never
admits them alone. Without `returning` (a field list, true or `"all"`) no fields
may be returned. Refusals are `invalid_api_write`, before any statement runs:

```perl
writes => {operations => {
    update => {enabled => 1, bulk => 1, expected_cardinality => 'many',
               returning => ['id', 'stock']},
    delete => {enabled => 1, bulk => 1, expected_cardinality => ['between', 1, 50]},
}},
```

`GET .../domain` defaults to 403: the complete contract can contain internal
expressions and policy metadata. A trusted host can set `publish_domain => 1`
for an intentionally public contract, or supply a callback that returns exactly
`1` for an authorized request. Authorized responses retain the complete canonical
contract bytes; there is no silently redacted replacement contract.

SQL and parameter diagnostics are omitted from ordinary API responses. Supplied
handler errors use a generic public message and structured validation details.
To deliberately expose diagnostics, set `debug_sql => 1` in trusted host
configuration, or provide an authorization callback returning exactly `1`.
Both settings default off; body fields and query parameters cannot enable them.
Callbacks must check server-owned authentication context. Business row fields
named `sql` remain ordinary application data. Custom handlers must keep diagnostic
content in diagnostic metadata, never mix it into business rows or field values.

`GET .../openapi.json` remains available, and query
responses can be negotiated as CSV, TSV or XLSX. Every format enforces the final
encoded response byte limit, including XLSX package overhead; XLSX also reserves
a finite temporary-file budget before generation. CSV and TSV cells follow the
certified cross-runtime export rules: a cell is quoted only for the separator, a
quote, tab, CR, LF or non-ASCII text (not for spaces), and a formula lead
(`=`, `+`, `-`, `@`, also after leading whitespace, and on negative numbers) gets
a leading `'`. To export decimals at their column scale (`533.10`, not `533.1`),
JSON booleans and decoded JSON columns, call
`$handler->query($engine, $body, export_scalars => 1)` in the query handler that
serves exports; normal query results are unchanged. Set `limits => $limits` on the
API host and handler. The built-in handler carries any tighter engine limits into
the final encoding step; custom handlers use the API host policy.
For a ready-made
Mojolicious user interface (an explorer, saved views, action dialogs), see the
separate [Selecto::Components](https://github.com/seeken/selecto-perl-components)
distribution, which builds on this core.

### Adapters

Pick an adapter by name and pass it a DBI handle you configured. To support
another database, subclass `Selecto::SQL` (or `Selecto::Adapter` for non-SQL
stores) and register it under a lowercase name; see `perldoc Selecto::Adapter`.

#### Transactions

Every write, batch and graph is atomic, and Selecto never commits work it did
not start. Adapters take `transaction_mode`:

- `managed` (default): on an idle handle the write runs in its own
  `begin_work` ... `commit`. On a handle that is already inside a transaction
  (`AutoCommit` off after `begin_work`, an `AutoCommit => 0` handle, or a raw
  `BEGIN` that PostgreSQL or SQL Server reports) it runs in a
  `SAVEPOINT` instead (`SAVE TRANSACTION` on SQL Server): it commits or rolls
  back with your transaction, and a failed write rolls back only its
  savepoint, so your transaction stays usable, on PostgreSQL too. DuckDB has
  no savepoints and refuses a managed write inside an open transaction.
  On MySQL and MariaDB only the driver's `AutoCommit` says whether your
  transaction is open: open it with `begin_work`. MariaDB refuses a write on a
  transaction opened with a raw `START TRANSACTION` (`invalid_adapter`);
  MySQL cannot report one, so the write would commit it.
- `external`: you own the unit of work. The handle must have `AutoCommit`
  off; the adapter never begins, commits, rolls back or creates savepoints.
  Roll back yourself on every exception.

`transaction_handler` (managed mode) hands transaction control to your own
code, which must run the given code reference once, atomically.

```perl
$dbh->begin_work;
$engine->execute_write($command);   # SAVEPOINT ... RELEASE, no commit
$dbh->rollback;                     # the write is undone with the rest

my $external = Selecto->adapter(postgresql => (
    dbh => $dbh, transaction_mode => 'external'));
```

#### PostgreSQL result values

**Breaking since 0.2.2:** the PostgreSQL adapter returns the values DBD::Pg
fetched, untouched, unless you ask for *canonical values*. Ask per call or
for the whole adapter:

```perl
my $rows = $engine->all($query, canonical_values => 1)->{rows};   # one read
my $stream = $engine->stream($query, canonical_values => 1);

my $adapter = Selecto->adapter(postgresql => (
    dbh => $dbh,
    canonical_values => 1,   # every read, as before 0.2.2; a call may pass 0
));
```

| PostgreSQL type | Driver value (default, DBD::Pg 3) | Canonical value |
| --- | --- | --- |
| `smallint`, `integer`, `bigint` | Perl number, `42` | the same |
| `boolean` | `1` / `0` | the same |
| `numeric` | string at the column scale, `"10.500"`, `"7152.00"` | string without trailing zeros, `"10.5"`, `"7152"` |
| `real`, `double precision` | Perl number (a JSON number), `1.5`, `1e+10` | its Perl string (a JSON string), `"1.5"`, `"10000000000"`, `"Inf"` |
| `timestamp` | `"2024-01-01 10:00:00"` | `"2024-01-01T10:00:00"` |
| `timestamptz` | server text, `"2024-01-01 10:00:00+00"` | ISO in the session time zone, `"2024-01-01T10:00:00"`, `"2024-01-01T04:00:00-06"` (a zero offset is removed; other offsets kept) |
| `date` | server text, `"2024-01-01"` | `"2024-01-01"` |
| text, `json`/`jsonb` (text), arrays, others | unchanged | unchanged |

The API handler (`Selecto::API::EngineHandler`), canned pages, co-domain
lookups and `export_scalars` ask for canonical values themselves, so their
JSON is unchanged. Canonical values are decoded in Perl by default, from the
session's `ISO` `DateStyle` (the default); under another style a result with
a date or timestamp refuses (`date_style`).
`canonical_sql => 1` (opt-in, default 0) has PostgreSQL format the canonical
values of fields declared `decimal` (PostgreSQL 13 and newer), `date`,
`naive_datetime` and `utc_datetime` in the outermost select list with
`trim_scale` and `TO_CHAR` (chosen by the column's actual type); those are
always ISO, whatever the session `DateStyle`, and the rest is decoded in
Perl. The Perl decode measured faster at every result size, so the SQL path
is off by default. See `perldoc Selecto::PostgreSQL` (RESULT VALUES). The
other adapters always return canonical values.

### Security checklist

- Build the engine per request from trusted context. Take the tenant from
  your session and pass it as `scope => {tenant => ...}`, or narrow the domain
  with `with_required_predicate`; never read either from the request body.
- A required predicate guards every engine write, batch, graph root, action
  and API write, not only reads. Keep it to root fields on domains you write:
  one that reads an association field refuses all writes
  (`query_rule_unsupported_field`), and any required predicate refuses
  upserts.
- A tenant-scoped write may only reference a parent row of its own tenant.
  Foreign keys declared under `writes.constraints.foreign_keys` and the owner
  keys of to-one associations are checked inside the write statement; a
  reference to a relation whose tenancy the domain does not record fails
  closed (`foreign_key_tenant_scope_undeclared`) until you declare
  `references.tenant_field` (`false` for a shared lookup table), the target
  schema's `tenant_field`, or association scope keys. See
  `perldoc Selecto::Engine`, "References to other tenants' rows".
- The public surfaces (`Selecto::API::EngineHandler`, `Selecto::CannedPage`,
  `Selecto::CoDomain`) fail closed with `missing_tenant_scope` when a domain
  declares a tenant field but the engine carries no tenant boundary.
  `$engine->all` is deliberately usable for trusted, cross-tenant host code.
- Never build SQL from client input. Field names are resolved against the
  domain, values are always bound, and there is no raw-SQL escape hatch;
  anything an adapter cannot express fails with an error.
- Mark columns `internal` or list them in `redact_fields` to keep them out of
  API selections, filters and catalogs.
- Declare a `writes` contract for every domain you write. Engines refuse writes
  to a domain without `writes.operations`, or without `writes.fields` for
  anything but a delete, with `write_policy_missing`; there is no permissive
  mode. The adapters' `execute_*_unsafe` methods skip governance and exist for
  trusted tooling and adapter tests only.
- Keep credentials in the DBI handle. Selecto's errors and JSON output do not
  include connection details, and yours should not either.

## More features and documentation

After installing, `perldoc Selecto` gives an overview and a map of every
module. Beyond the core pages named above, these features each have their
own manual page:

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

Longer design notes live in [docs/](docs/):
[action preconditions](docs/action-preconditions.md),
[analytics units](docs/analytics-units.md) and
[DuckDB result transport](docs/duckdb-result-transport.md).

## Certification

In a git checkout, `bin/selecto-certify` runs the Selecto observation protocol
against an adapter for the central cross-language certification harness. It is
not installed from CPAN: it needs the sibling `selecto-perl-certification`
checkout (or `SELECTO_LIVE_SELECTO_PERL_CERTIFICATION` pointing at one); see
`perldoc bin/selecto-certify`.

## Development

```sh
cpanm --installdeps .
prove -lr t
perl Makefile.PL && make test
```

Tests that need a live server are skipped unless you provide a disposable
database: `SELECTO_PERL_TEST_POSTGRES_URL`, `SELECTO_PERL_TEST_MYSQL_URL`,
`SELECTO_PERL_TEST_MARIADB_URL`. The optional package owns the SQL Server tests and `SELECTO_PERL_TEST_MSSQL_URL`. SQLite and
DuckDB tests run in memory when their drivers are installed. Test data must be
synthetic, and credentials must never appear in fixtures or output.

Issues and pull requests are welcome at
<https://github.com/seeken/selecto-perl>.

## License

Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under the Artistic License 2.0 (GPL
compatible). See [LICENSE](LICENSE).

Governed PostgreSQL and SQLite updates check trusted scope in the mutation's
`RETURNING`, then check cardinality before commit. Host-installed triggers,
rules and concurrent owner DDL are outside the governed-write threat model;
there are no PostgreSQL post-write catalog checks or stored-row rereads.
Typed insert admission and SQLite physical-ownership certification retain
their narrow storage checks. MySQL/MariaDB updates retain same-transaction
readback because those backends lack UPDATE RETURNING.

## SQL Server migration

SQL Server is supplied by the explicitly selected private `Selecto-SqlServer`
distribution. Its `Selecto::SqlServer` constructor accepts a host-owned DBI
handle; its `Selecto::SqlServer::Certification` module composes the public
observer. The optional distribution owns `Selecto::MSSQL` compatibility and
DBD::ODBC requirements. Importing it does not register a default adapter or
open a connection. Core-only SQL Server selection names the missing package.

Flat PostgreSQL/SQLite reads use a bounded pure-Perl render-plan cache. See
[compile cache](docs/compile_cache.md) for its grammar, live checks and opt-out.

## Domain catalog and authorization metadata

`Selecto::DomainCatalog` lists code, file and revisioned-store domains, validates
strict parsing and static adapter admission, applies host-declared JSON scope
policies and source allowlists, and retains fingerprint pins. Reports include
structured declaration diffs and optional host checks without executing queries.
`$domain->authorization_surface` describes read/write/action surfaces, action
capabilities, field groups and marked field names; hosts retain all privilege
decisions. See [the catalog guide](docs/domain-catalog.md) for constructor and
source interfaces, scope callback signatures, pin behavior and JSON examples.

## Pre-release ownership migration

Load declarations with `Selecto::Domain->new` or `parse`; loaded metadata rejects
ordinary nested hash, array and string edits. To edit a domain, change a detached
`contract`/`as_contract` export and parse it again, or derive one with the existing
`with_required_predicate`, `with_tenant_field` and overlay methods. Detached
section getters remain editable. The old `writes_shared` escape is removed;
applications use `writes`. Underscore-prefixed views and copy counters are private.

Import code constants with `use Selecto::Error qw(MISSING_TENANT_SCOPE);` and
match refusals with `$error->code eq MISSING_TENANT_SCOPE`. Use `:codes` to import
the entire catalog; no symbols are exported by default. Fully qualified names
such as `Selecto::Error::MISSING_TENANT_SCOPE()` also work.
`Selecto::Error->is_known_code($code)` discovers known codes;
unknown codes remain exact strings. Blessed host exceptions propagate after
cleanup, so rethrow application cancellation objects unchanged. Transactions
roll back after a caught operation failure, close their streams before teardown,
and reject use of the callback's engine after that scope ends.

Explorer also provides transport-neutral `prepare` and `execute_prepared` methods
for MCP and other trusted hosts. They share HTTP's normalizer, planner, features
publication and response encoding; see [Explorer planning](docs/explorer-query.md#transport-neutral-planning-for-mcp).

## SPA wire

See [SPA wire](docs/spa-wire.md) for governed SPA queries, exports and row refresh, and the optional Components workflow bridge.
Added declared transaction-local database row-policy context for PostgreSQL reads, streams and governed writes; unsupported adapters refuse context. See docs/db_context.md.

### Field-local Data Rules

```perl
writes => { fields => { quantity => {
    insertable => JSON::PP::true, updatable => JSON::PP::true,
    rules => [{gt => 0, message => 'Use a positive quantity.'}]
}}}
```

Defaults are candidate stage and required enforcement. Authored messages apply
only to failed outcomes; evaluation errors retain the stable code's default
message. Deprecated supported validators lower to rules; writes.validations,
list constraints and field constraints refuse at load with replacement guidance.
