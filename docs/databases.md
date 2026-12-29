# Database notes

Selecto ships adapters for PostgreSQL (`postgresql`), SQLite (`sqlite`), MySQL
(`mysql`), MariaDB (`mariadb`) and DuckDB (`duckdb`). The
[installation table](../README.md#installation) lists the driver each one
needs. This page holds what each database supports, what its sessions must be
set to, how writes share a transaction with your code, and which values the
PostgreSQL adapter returns.

## Adapters

Pick an adapter by name and pass it a DBI handle you configured. To support
another database, subclass `Selecto::SQL` (or `Selecto::Adapter` for non-SQL
stores) and register it under a lowercase name; see `perldoc Selecto::Adapter`.

## PostgreSQL

On PostgreSQL, with no transaction open, a generated read is one autocommit
statement: no `READ ONLY`
and no transaction of its own, so a view or function of yours that writes is
committed when a generated read reaches it, as it is for your own `SELECT`. A
generated read that locks rows has a transaction of its own, not read-only,
and inside your transaction a read runs as your own statement would. A
hand-built read keeps a `READ ONLY` transaction of its own (`BEGIN READ ONLY`,
the query, `ROLLBACK`), which is what refuses a hand-built write (SQLSTATE
25006). With stock `DBD::Pg` a generated read that locks no rows takes one
round trip: it is sent without asking for the connection's state, and a failed
transaction or a lost connection is refused from the failure. A hand-built
read takes four round trips, the first a ping. The ping is how Selecto learns the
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

Writes compare a declared tenant or site column byte for byte as well as under its
collation, and so the text of the limits that the host installs, under `eq` and `in`. Limited
so, tenant `acme` never changes the rows of `ACME`, also in a `citext` column or under a
nondeterministic collation. Reads follow the collation: in such a column `acme` also reads the
rows of `ACME`, so give a tenant column an ordinary collation. The filters of a query follow the column. See
[Text tenants on PostgreSQL](migration.md#text-tenants-on-postgresql) for the SQL and its cost.

### PostgreSQL result values

The PostgreSQL adapter returns the values DBD::Pg fetched, untouched, unless
you ask for *canonical values*. Ask per call or for the whole adapter:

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

PostgreSQL also carries a caller's database role and settings for row-level
security; see [database row-policy context](db_context.md). Fluent writes on
PostgreSQL additionally support transaction-scoped `return_for_update`, owned
related inserts, and read-side `select_for_update`; see
[fluent writes](fluent-writes.md).

## SQLite

SQLite checks the connected library for CTEs (3.8.3), modern window frames
(3.28.0), RETURNING and bounded materialization (3.35.0), write graphs
(3.37.0), JSON1 and FTS5. It supports typed computed values, JSON extraction and structural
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

For FTS5 searches on a root virtual table, declare its search fields as
`fts5` or `text_search_document`. For an ordinary table, configure its
external index on the SQLite adapter. Domain v3 no longer accepts
`source.fts5_index`. Use the physical root table name as the map key.

```perl
my $adapter = Selecto->adapter(sqlite => dbh => $dbh, fts5_indexes => {
    items => { table => 'items_search', key => 'id' },
});
```

Plain and phrase modes quote input, while
boolean/websearch modes use FTS5 query grammar. Rollups are emulated with
`UNION ALL` over at most 31 distinct dimensions. SQLite named timezones,
LATERAL and row locks remain unsupported. Decimal calculations use
SQLite floating-point semantics, with no fixed-scale guarantee.

Reads and writes compare a declared tenant or site column (`tenant_field`,
`writes.scope.tenant`) byte for byte as well as under its collation. Limited with
`eq`, `in` or the engine's scope, tenant `acme` never reaches the rows of `ACME`
or `acme ` in a `NOCASE` or `RTRIM` column. The limits that the host installs
(`required_filters`, `with_required_predicate`, the `required_filters` of a write
context) compare the text of every column so under `eq`, `ne` and `in`, also in
`exists`, related collections and computed fields. A range still follows the
collation, and so do the filters of a query. The condition on the collated value is still sent, so an index on the
column is used. An upsert that conflicts with the row of another tenant is
refused with `cardinality_mismatch`.

Exact comparison applies to fields declared as text, and to text stored in a
field without a known type. Fields declared as numbers compare as numbers, so 7
and `07` are one tenant there. Declare the type that the column has: for a field
declared `string` over an `INTEGER` column, which stores `07` as 7, tenant `07`
reaches no row.

Owned-set synchronization through write graphs is described in
[SQLite owned-set synchronization](sqlite-owned-sync.md).

## MySQL and MariaDB

MySQL and MariaDB compare tenant and site identity exactly, as PostgreSQL
does: a text tenant column is compared byte for byte as well as under its
collation, so tenant `t1` never reads or writes the rows of `T1` or `t1 `
whatever the column's (case-insensitive or PAD SPACE) collation is.
The limits that the host installs compare every text column so, also in `exists`
and related collections; the filters of a query follow the collation.
Exact comparison applies to columns declared as text (`string`, `text`,
`char`, `varchar`) and to undeclared columns that hold text; a tenant uuid
declared `string` and stored as `CHAR(36)` therefore compares case-sensitively
(store it in one case). Columns declared temporal, decimal, json, uuid or
binary compare as PostgreSQL compares them.
Every generated MySQL/MariaDB read, stream and write first checks its session,
per call (a hand-built read runs in the host's session as it is): the time zone must be UTC (`UTC`, `+00:00`, `Etc/UTC`, or `SYSTEM`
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

## DuckDB

DuckDB has no savepoints, so a managed write inside a transaction your code
opened is refused (see [Transactions](#transactions)). How exact values travel
to and from DuckDB is described in
[DuckDB exact result transport](duckdb-result-transport.md).

## Transactions

Every write, batch and graph is atomic, and Selecto never commits work it did
not start. Adapters take `transaction_mode`:

- `managed` (default): on an idle handle the write runs in its own
  `begin_work` ... `commit`. On a handle that is already inside a transaction
  (`AutoCommit` off after `begin_work`, an `AutoCommit => 0` handle, or a raw
  `BEGIN` that PostgreSQL reports) it runs in a
  `SAVEPOINT` instead: it commits or rolls
  back with your transaction, and a failed write rolls back only its
  savepoint, so your transaction stays usable, on PostgreSQL too. DuckDB has
  no savepoints and refuses a managed write inside an open transaction.
  On MySQL and MariaDB open your transaction with `begin_work`. Both refuse a
  write on a transaction the driver did not open, such as a raw `BEGIN` or
  `START TRANSACTION` (`invalid_adapter`, reason
  `transaction_outside_driver`).
- `external`: you own the unit of work. The handle must have `AutoCommit`
  off; the adapter never begins, commits or rolls back your transaction. Each
  write runs in a savepoint of its own, so a write refused after its
  statements ran undoes only itself. DuckDB has no savepoints: it runs the
  write directly and refuses, before any DML, one that could be refused after
  its statement ran (`transaction_unavailable`). Roll back yourself on an
  exception you cannot handle.

When Selecto's own `COMMIT` fails, the write answers in one of two ways:

- The database refused it (a deferred constraint, a serialization failure, a
  transaction that had already failed). Nothing is saved, and the error is the
  one that the same fault gives at a statement.
- No answer came (a lost connection, a timeout). The write may have been saved:
  the error is `transaction_outcome_unknown`, HTTP 500, with
  `{"transaction_state": "unknown"}` as its public details. Selecto never repeats
  such a write and closes the connection. `$error->cause` holds what the driver
  raised, for your own log.

`transaction_handler` (managed mode) hands transaction control to your own
code, which must run the given code reference once, atomically.

```perl
$dbh->begin_work;
$engine->execute_write($command);   # SAVEPOINT ... RELEASE, no commit
$dbh->rollback;                     # the write is undone with the rest

my $external = Selecto->adapter(postgresql => (
    dbh => $dbh, transaction_mode => 'external'));
```

[Connections, streams and interruption](ownership.md) covers
`$engine->transaction`, stream cleanup and which side owns the handle.

## A server that does not answer

A connection can be gone without an error, for example behind a firewall that
forgot it. The driver then waits without limit, and Selecto sets none for it. Set
one when you connect:

```perl
DBI->connect('dbi:Pg:dbname=app;host=db'
    . ';keepalives_idle=10;keepalives_interval=5;tcp_user_timeout=30000', ...);
DBI->connect('dbi:MariaDB:database=app;host=db', $user, $password,
    {RaiseError => 1, mariadb_read_timeout => 60});
```

- **PostgreSQL** (`DBD::Pg`): on Linux these settings end the wait for a server that
  is gone after 30 seconds. `tcp_user_timeout` alone does not end the wait for a query
  that the server had received, and the keepalives alone do not end the wait for one
  that it had not. A slow query goes on. A server that is alive but never answers is
  not found.
- **MySQL and MariaDB** (`DBD::MariaDB`): `mariadb_read_timeout` ends every wait
  after that many seconds, also the wait for a slow query. Choose more than your
  slowest statement takes.

A read then fails with `query_error`. A write whose `COMMIT` got no answer fails with
`transaction_outcome_unknown`, as above. A time limit of a statement, such as
`begin_query_budget`, does not help here: the server applies it.
