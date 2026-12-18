# SPA wire protocol

`Selecto::API::Spa` implements the transport-neutral `selecto.spa.*/v1` query
boundary. It now serves descriptors, queries, full-result exports and row refresh.
Optional `services` from `Selecto::Components::Spa` add saved views, actions,
lookups, canned pages and record editors without a core dependency on HTTP or
Components. See the sibling Components `docs/spa-wire.md` and
`examples/spa-wire.pl` for the full runnable synthetic host.

Every domain entry contains a trusted descriptor and either a configured native
engine or an engine factory plus the corresponding domain. Factories receive
trusted request context. Returned engines must retain the configured domain
fingerprint and satisfy the native tenant read boundary. Descriptors grant no
additional field authority; hidden fields are refused with a structured 403.
Internal database errors never enter public wire responses.

The core implements `not_in`, field choices, picker visibility, boolean
percentages, automatic SUM null handling, API Console link metadata, row actions,
field-link targets, graph series, grid colorization, grid exports, column
occurrences and row refresh. Provider-backed increments are advertised only
when the bridge configures them. Fields and configured action dependencies are
validated against the native domain. Queries compile through
`Selecto::API::EngineHandler` with its governed Explorer aggregation extensions.
Graph transforms use the native analytical pipeline and unit registry. Named query-library views apply their domain-owned segments before visual state; date shortcuts and date grouping use native canonical expressions.

Direct to-many Detail fields use native bounded correlated collections, retaining
one row per root. Indirect plural paths are refused. Grid queries require two
groups, one measure and no rollup; both fetched groups and dense axis products
are bounded. Invalid request collections and native policy errors produce the
SPA error envelope. Rollup metadata remains aligned with paginated rows.
Aggregate rollups prefer a single plain `GROUP BY` query with exact in-memory
subtotal and grand-total folding when every aggregate is additive (`count`,
`sum`, `min`, `max`, `true_count`, `false_count`) and the adapter's
`prefers_additive_rollup` hook is true (the default, including PostgreSQL,
because PostgreSQL does not parallelise grouping sets); requests with
non-additive aggregates (`avg`, `count_distinct`, `true_percentage`), or
adapters that return false from `prefers_additive_rollup` (such as DuckDB),
run a single native `GROUP BY ROLLUP(...)` query where supported, falling back
to per-level queries only when native `ROLLUP` is unavailable for a
non-additive request.
A grid whose state has no `rollup` member is accepted here, since an absent
`rollup` is off; the Go and TypeScript hosts require `rollup: false` for a grid.

An Explorer keeps one `state` for its list (`detail`), `aggregate` and `graph`
views and sends all of it, whichever view is open. `aggregateGrid` applies to
the `aggregate` view alone. A list or a graph that carries the flag runs as it
does without it, with its own page and no `gridColor`; neither the grid's shape
nor the `aggregate_grid` capability is checked there. Queries, exports, row
refresh and the query that checks a saved view share this rule. Still refused
with 422 `invalid_query`: `exportShape: "grid"` outside the aggregate view,
`aggregateGridColorize` without `aggregateGrid` in any view, a flag that is not
a boolean, and, in the aggregate view, a grid that does not fit or a host that
does not advertise `aggregate_grid`.

`POST /exports/:format` supports CSV, TSV, JSON and optional XLSX, ignores request
pagination, and caps materialization at 10,000 rows and 16 MiB. Oversized output
is refused. Hidden columns are removed, nested values survive and decimal / large
integer strings remain exact. Formula-like delimited text is escaped; XLSX writes
text cells. JSON exports use reference `scope`, `columns`, `rows` and `rowCount`
keys. Exports are bounded materialization, not streaming.

`POST /rows/refresh` accepts the published refresh envelope with a Detail query
and at most 100 ids. It returns matched rows and distinguishes readable,
filtered-out rows from unavailable identities without exposing foreign data.

The shared reference corpus is copied verbatim into
`t/fixtures/spa/domain-explorer.valid.json`. `t/api_spa_wire.t` executes its query,
graph and grid requests, checks native boolean and SUM behavior and compares
graph semantics. `t/api_spa_carried_state.t` sends the grid flag to every view.
Opaque series ids and the corpus fake's null-gap moving average
are explicitly documented normalization differences. The Components integration
scripts run a live native Elixir differential on SQLite and RAM PostgreSQL.
