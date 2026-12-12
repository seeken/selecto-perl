# Migration notes

Notes for code written against an earlier release. The complete list of
changes for each version is in [Changes](../Changes); this page holds the
notes that need more room than a changelog line.

## Query builders compose

Repeated `where` (or `filter`) calls AND predicates in call order. Repeated
`select` calls append, preserving order and duplicates; empty append is a no-op.
Use `replace_where` / `clear_where` and `replace_selections` / `clear_selections`
when resetting caller clauses. Domain required predicates and trusted tenant
scope always survive. This breaks the former replacement behavior; see
[Query POD](../lib/Selecto/Query.pm) for the native contract and empty query default.

## Domain metadata ownership

Load declarations with `Selecto::Domain->new` or `parse`; loaded metadata rejects
ordinary nested hash, array and string edits. To edit a domain, change a detached
`contract`/`as_contract` export and parse it again, or derive one with the existing
`with_required_predicate`, `with_tenant_field` and overlay methods. Detached
section getters remain editable. The old `writes_shared` escape is removed;
applications use `writes`. Underscore-prefixed views and copy counters are private.

## Error codes, host exceptions and transactions

Import code constants with `use Selecto::Error qw(MISSING_TENANT_SCOPE);` and
match refusals with `$error->code eq MISSING_TENANT_SCOPE`. Use `:codes` to import
the entire catalog; no symbols are exported by default. Fully qualified names
such as `Selecto::Error::MISSING_TENANT_SCOPE()` also work.
`Selecto::Error->is_known_code($code)` discovers known codes;
unknown codes remain exact strings. Blessed host exceptions propagate after
cleanup, so rethrow application cancellation objects unchanged. Transactions
roll back after a caught operation failure, close their streams before teardown,
and reject use of the callback's engine after that scope ends. See
[connections, streams and interruption](ownership.md).

## PostgreSQL result values

Breaking since 0.2.2: the PostgreSQL adapter returns the values DBD::Pg
fetched, untouched, unless you ask for canonical values. Pass
`canonical_values => 1` per call or on the adapter to get the values returned
before 0.2.2; see [PostgreSQL result values](databases.md#postgresql-result-values).

## Trusted tenant on the engine

The scalar engine call `with_tenant(8)` establishes trusted read and write
scope; see the migration paragraph in [fluent writes](fluent-writes.md).

## Field rules replace validations

Deprecated supported validators lower to rules; `writes.validations`, list
constraints and field constraints refuse at load with replacement guidance.
See [authoring Data Rules on fields](field-rules-authoring.md#refused-declarations).

## Database row-policy context

Declared transaction-local database row-policy context was added for PostgreSQL
reads, streams and governed writes; unsupported adapters refuse context. See
[database row-policy context](db_context.md).

## SQL Server

SQL Server support was removed from this package.
