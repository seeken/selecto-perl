# Security checklist

Selecto is designed to fail closed. These are the points that matter when you
put it behind a web application, a job runner or an agent.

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
  keys of to-one associations, with or without a `where`, are checked inside
  the write statement (a `where` association on a key other than the target's
  primary key is a lookup, not a reference); a
  reference to a relation whose tenancy the domain does not record fails
  closed (`foreign_key_tenant_scope_undeclared`) until you declare
  `references.tenant_field` (`false` for a lookup table that all tenants share and for
  which the domain names no tenant), the target
  schema's `tenant_field`, or association scope keys. A field that a graph
  binds is held to its references to tables other than the one its value comes
  from. See
  `perldoc Selecto::Engine`, "References to other tenants' rows".
- The public surfaces (`Selecto::API::EngineHandler`, `Selecto::CannedPage`,
  `Selecto::CoDomain`) fail closed with `missing_tenant_scope` when a domain
  declares a tenant field but the engine carries no tenant boundary.
  `$engine->all` in host code needs a tenant too; only a domain that says
  `"tenants": "all"` reads the rows of all.
- Declare the tenant column of every domain you write. An engine with a tenant
  refuses to write a root that has none (`missing_tenant_scope`). Mark a table
  that all tenants share with `writes.scope.shared`, and only one without a tenant
  column: any tenant's engine can then change every row of it that the other
  conditions allow.
- Never build SQL from client input. Field names are resolved against the
  domain, values are always bound, and there is no raw-SQL escape hatch;
  anything an adapter cannot express fails with an error.
- Mark columns `internal` or list them in `redact_fields` to keep them out of
  API selections, filters and catalogs.
  A field of a joined relation is listed by its complete association path,
  `buyer.email`, and only that path is withheld: `seller.email` stays public. To
  withhold a column on every path, list it in the `redact_fields` of its own
  schema. An entry that names nothing stops the domain from loading.
- Declare a `writes` contract for every domain you write. Engines refuse writes
  to a domain without `writes.operations`, or without `writes.fields` for
  anything but a delete, with `write_policy_missing`; there is no permissive
  mode. The adapters' `execute_*_unsafe` methods skip governance and exist for
  trusted tooling and adapter tests only.
- Keep credentials in the DBI handle. Selecto's errors and JSON output do not
  include connection details, and yours should not either.

## Required predicates and writes

A domain's required predicate (see `with_required_predicate`) guards writes
as well as reads. Updates and deletes match only rows inside it, inserted
rows must satisfy it (`query_rule_violation`), and upserts are refused
(`query_enforcement_unsupported_operation`). The
`required_filters` of a domain of format 3 hold for upserts too: one that meets a row which they
withhold fails with `database_unique_violation`. An updated row must still meet it
too (`query_rule_violation`), unless the domain lists the fields of a condition
in `writes.scope.may_leave`: list only those that an update is meant to change,
such as a status, never an owner. The filters of a caller only choose rows.
Declare your tenant column (`tenant_field`): MySQL and MariaDB read a stored row
again for a condition on another field only when the update assigns that field.
See [migration.md](migration.md#an-update-stays-within-what-the-host-requires).
A required predicate that reads
an association field, such as `team.region`, has no portable write form, so
every write on that domain is refused with `query_rule_unsupported_field`.
This goes beyond the shared protocol's earlier rule that required predicates
are read scopes.

Domains that express the tenant boundary as a required predicate are covered
under `with_required_predicate` in `perldoc Selecto::Domain`.

## Children of a write graph

The children of a stored row are held to the tenant in that row, also where the host
limits the write to several tenants or to none.

Children, grandchildren and owned sets of a write graph are held to the tenant that
the host limits the root to: by the engine, a required predicate, or the
`scope_predicate` of the root's command. The child's own `tenant_field` is
compared, or, where it declares none, its column with the name of the root's
`tenant_field`. A limit that names only the child's tenant is refused with
`missing_tenant_scope`. Without a limit that names a tenant a graph reaches the
children of the parent's own tenant. See [migration.md](migration.md).

## Writes guarded by a query

`enforce_query` repeats the **filter** of a query in the write, and nothing else of
it. The write changes the rows that match the command, that filter and the limits of
the engine that the query came from (its required predicate, tenant and read context).

- `limit`, `offset` and the order are not repeated. A guard taken from a page of a
  list reaches every row of the filter, not the rows of the page. Filter by the keys
  of the page instead.
- A query in which something else chooses the rows is refused with
  `query_enforcement_unsupported_query`: an inner or cross joined source, a set
  operation, grouping, aggregates, or an association that is not left joined. See
  "Queries that cannot guard a write" in [migration.md](migration.md).

## What governed writes check

Governed PostgreSQL and SQLite updates check trusted scope in the mutation's
`RETURNING`, then check cardinality before commit. Host-installed triggers,
rules and concurrent owner DDL are outside the governed-write threat model;
there are no PostgreSQL post-write catalog checks or stored-row rereads.
Typed insert admission and SQLite physical-ownership certification retain
their narrow storage checks. MySQL/MariaDB updates retain same-transaction
readback because those backends lack UPDATE RETURNING.

See [typed insert admission](typed-insert-admission.md) for the storage checks
on inserts, and
[public resource and authority boundaries](security-boundaries.md) for
request limits, API privacy, bounded mutation and execution budgets.
