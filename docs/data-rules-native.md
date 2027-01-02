# Portable rules and native write admission

See [field-rules-authoring.md](field-rules-authoring.md) for the new field-local
syntax, DSL, migration and fifteen review scenarios.

Domains support DataRules v1 operators and six text normalizers, including
`value.compare_path` comparisons against another absolute semantic path in the
current root subject. Related paths participate in dependency and resource
checks even inside logical branches or false binding conditions.
Definitions, binding conditions and normalizer steps are closed
data contracts. Exact comparisons, multiples and sums use bounded arbitrary
precision arithmetic; type and recursive value comparisons do not coerce text,
numbers or booleans. Explicit null is different from a missing semantic path.

`Selecto::Engine` enforces these contracts for public writes, graphs, owned
collections and actions. INPUT is the submitted command's literal assignments,
before trusted tenant injection or physical conversion. Scalar INPUT normalizers
run before prospective native type projection; their actual assignments survive
even when a generated identity remains unavailable to stored rules. ACTION_INPUT includes
declared action defaults; an authored system expression is unknown until the
host can establish its actual value. Graph INPUT applies to each node's own
submitted assignments. The prospective child collection belongs to CANDIDATE.
For each evaluation, applicable normalizer pipelines run once per location,
then every condition/test reads the fully normalized stage root. Results do not
depend on binding IDs. Missing and null skip normalizers; normalizer type/profile
failures are failed/normalization_error. Physical storage rechecks never replay
normalization. `path.test` and `value.compare_path` both participate in root
dependency/resource analysis. Public pure number and decimal-type predicates
refuse binary floating values. Native preparation separately attests projected
SQLite decimal fields before testing their bounded round-trip decimal value;
that private engine scope is not a public request option and cannot admit an
unprojected INPUT float. It preserves SQLite's actual underflow/rounding and
native scalar kind, not arbitrary decimal storage precision.

Applicable INPUT rules do not require a stored candidate. Once submitted
validation succeeds, ordinary writes, batches, graphs and both native SQLite
upsert branches can proceed without a stored-rule provider. CANDIDATE,
TRANSACTION and EVIDENCE bindings retain their stored-stage checks, including
advisory bindings and bindings with false conditions. Operation filters apply
to the actual command. An upsert can insert or update, so it follows the write
bindings that name `insert`, `update` or `upsert`, and those that name no
operation; a binding for `delete` alone does not apply. Each binding runs once,
whether or not the row exists, and the evaluator selects in the same way for
`operation => 'upsert'`. `explain` and the compiled contract show the operations
as declared. An action input binding keeps to the operation it names. Explicit child deletes validate their submitted INPUT;
implicit owned-collection omission cleanup has no child INPUT submission.

Portable compilation retains private evidence for INPUT evaluated before field
normalization and trusted fills. The receiving native engine checks the exact
compiled command or final graph, domain contract and trusted context before
reusing that evidence. It still applies native governance, field validators,
storage checks and stored-stage rules. Reconstructed commands and graphs have
no compiler evidence; changing an original compiled object refuses it with
`compiled_input_mismatch`. Each native request charges the measured INPUT work,
once within a shared request, and checks the original and normalized subjects
against its current resource ceilings without rerunning INPUT normalizers or
tests. A tighter receiving host cannot borrow the compiler's larger limits.

Stored updates load the complete governed source row. Scalar updates overlay
explicit assignments and INPUT normalization before converting that row into the
prospective candidate. Thus a canonical replacement can repair a stored REAL in
an INTEGER field or TEXT in a BOOLEAN field without fabricating the original
value. Unreplaced noncanonical values still refuse when native projection cannot
establish their policy kind. Collection hydration retains its stricter original
row projection; this scalar replacement slice does not claim collection repairs. Collection rules load
actual child rows under the original ownership, tenant and required predicates,
then apply submitted deltas and child normalizers before parent validation.
Snapshots share a 1,000-row hydration ceiling; each read uses limit plus one.
An incomplete provider result or exhausted ceiling remains
`required_data_rule_pending` before business DML.

Rule dependency analysis includes every logical branch and binding condition,
sum and unique paths, and whole-value comparisons. A consumed generated child
key remains unknown even when another `any` branch passes or an advisory
condition is false. Known missing INPUT can satisfy `presence.absent`. Unknown
generated CANDIDATE values cannot. Normalizers run once; after native scalar
projection, only conditions and tests are repeated. Normalizer assignments
reenter the original write grants, tenant and reference checks.

Ordinary advisory validation failures allow an otherwise governed operation.
Resource errors remain errors in advisory bindings, unavailable authoritative
stages, false conditions, and all logical branches. The native engine owns one
2,000,000-unit evaluation budget for each protected write, preview, INSERT batch
or graph, shared by INPUT, native candidate and transaction stages, test-only
projection checks, child candidates and cleanup rules. Separate operations get
fresh counters, including after a resource refusal. Callers cannot reset it with
request options or command metadata. An accepted action plan retains its measured
ACTION_INPUT work privately; preview and execution carry that work into the
same protected-write ceiling. Plan validation does not replay input normalizers.
The public `action_command` bridge retains the same private receipt through
`governed_write`, `preview_write`, `execute_write`, INSERT batches and graph
nodes. Receipts bind authority-bearing command fields; changing an exact
command refuses it. Command metadata cannot reset measured work. Ordinary
copied commands are independently governed and do not inherit action receipts.
Nested protected scopes import prior planning work once per accepted event;
planning performed inside the current scope has already been charged. Receipt
and scope identities follow object lifetime, without address-reuse acceptance.
Trusted work ceilings may tighten the shared counter. Grant validation retains
its public precedence before action resource admission.
Private evidence is bound to the exact plan and domain contract, and follows
object lifetime through weak keys. A serialized plan with ACTION_INPUT rules
lacks that evidence and remains pending; rebuild it from an original intent.
Changing the plan or contract refuses acceptance. Grants retain their phase,
identity and single-use checks. This does not change ACTION_INPUT's declared
default/coercion semantics or move scalar INPUT ahead of domain governance.
Each text step
charges its current UTF-8 size; NFC output is checked again for expansion. Text is bounded to 4,096 UTF-8 bytes,
logical depth to 16, collection size to 1,000, and exact numbers to 1,024 digits.
Trusted `Selecto::Limits` can tighten these bounds. The ASCII pattern evaluator
uses a finite Thompson NFA rather than native backtracking expressions.

SQLite admission uses an actual memory or host connection and the enclosing
write transaction. Every stored-stage write on a native DBD::SQLite handle
(insert, update and upsert, not only UPSERT) requires that transaction to be
open on the adapter's connection when governance starts. A host
`transaction_handler` must open it, as its contract states; a handler that runs
the work in autocommit is refused with `required_data_rule_pending` (reason
`native_transaction_required`) before business DML, because the candidate
proof and the write would not be atomic. Writes without stored-stage rules are
unaffected. Native NUMERIC affinity is evaluated before rules; for
example `1e-400` becomes zero and fails required positivity. Protected storage
refuses temporary shadows, virtual/view/shadow tables, triggers, generated
columns and unsupported scalar types. Every mutating ordinary write, preview,
batch, graph and owned cleanup checks its physical targets before the first business statement. Readonly graph anchors
are excluded. This proof also applies when the domain has no data rules. It
refuses main and temporary target triggers and hidden or generated columns.
Automatic incoming foreign-key updates are refused for original and
normalizer-added key assignments and the actual upsert update fields. Automatic
CASCADE, SET NULL and SET DEFAULT deletes remain pending, including an empty
child relation. NO ACTION and RESTRICT retain native constraint behavior.
Catalog scans have ceilings of 1,024 main tables and 4,096 FK components.
INSERT, UPDATE and upsert targets also refuse schema-level `ON CONFLICT REPLACE`
and `ON CONFLICT ROLLBACK`. REPLACE can implicitly delete another row or
substitute a NULL default, effects which are not authorized by the ordinary
command. ROLLBACK can discard the caller's entire transaction and savepoints
when a native constraint fails. An owned savepoint cannot contain that effect.
Bounded stored-DDL
tokenization distinguishes actual policies from quoted names, string values and
comments. The returned catalog name must independently match the target's
canonical physical name; a custom lookup collation cannot supply another
table's DDL. DELETE does not activate these conflict policies, and readonly graph
anchors remain reads; their other physical authority checks still apply.

A single exact INTEGER primary key in an ordinary rowid table is a generated
identity only if SQLite has no primary-key index. An explicit NULL submitted for
that alias remains unknown to stored rules and guarded insert predicates. An
indexed INTEGER PRIMARY KEY DESC retains its actual known NULL. Omitted native
defaults remain unknown; the adapter does not fabricate a generated identity.

Declared graph and owned-set edges must prove matching actual key affinity and builtin collation,
complete single-column parent uniqueness, and every present foreign-key group.
An omitted FK target resolves only to a single primary key. Schemas without a
physical FK still require exact comparator and uniqueness proof.
Graph and owned-sync capability gates require SQLite 3.37 for this catalog.

Protected insert batches preflight every member before any dispatch. Ordinary
known stored-rule failures are retained while later available stages and graph
or INSERT-batch candidates finish their resource checks. The first ordinary
failure then refuses the plan if no later resource error occurs. Refused INPUT,
unknown prospective values and unavailable storage still stop admission. Protected
stored UPDATE and DELETE batch deltas require a prospective whole-plan provider
and remain pending here, as does a protected INSERT beside an ordinary
non-INSERT command.
An UPSERT under stored rules, those that name INSERT or UPDATE included, is
refused before anything runs (`write_capability_missing`, or
`required_data_rule_pending` in a batch or a graph), as on every adapter: no
adapter offers protected UPSERT candidates. An empty update mask is refused too (`invalid_write`, or
`invalid_action_plan` for actions).

External evidence requires its exact
authoritative stage. Unknown defaults or generated fields consumed by a rule,
database-computed assignments and unmaterialized normalizer changes remain
explicit refusals. Caller completeness flags do not supply authority.

Native regressions use `:memory:` only and inspect actual stored rows and
business-DML traces. `script/verify-rules-package` builds the CPAN archive,
installs it into a temporary staging prefix and runs a public consumer against
the installed modules. Its log binds source HEAD, clean status and archive hash.

## PostgreSQL candidate admission

Native PostgreSQL scalar and nested rule writes now use transaction-held
SHARE ROW EXCLUSIVE relation locks before bounded hydration. These conservative
locks protect complete membership as well as existing rows, so they serialize
unrelated writers to a consumed relation too. The default READ COMMITTED
transaction gives a waiting writer a fresh candidate after the preceding commit.
Stored rules refuse higher-isolation caller snapshots with
`required_data_rule_pending`, including combinations with a separate graph
policy that has already selected SERIALIZABLE. No stale snapshot is admitted.
Catalog admission refuses views, inheritance/partitions, user triggers, rewrite
rules, generated columns, automatic incoming FK mutations and unsupported
physical scalar types. Values are cast through the actual PostgreSQL scalar
declarations before candidate checks, including numeric scale and booleans.
Database-context enforcement and native write permissions still apply.

DRW001 and DRPG001-003 exercise public APIs, real stored readback, two live
connections and rollback after stale child predicates. PostgreSQL UPSERT under
stored rules still needs a protected branch provider and remains unsupported.
The conservative relation locks are not a throughput claim or proof for
arbitrary external mutations, callbacks, storage forms or concurrency schedules.

## MySQL, MariaDB and DuckDB candidates

A rule that reads a field which an update or a delete does not name is judged on the
stored row, read in the transaction of the write. MySQL and MariaDB read it with
`FOR UPDATE`, so no other connection can change it before the write is done. An insert
must give each field that its candidate rules read, also as null: the database may have
a default for it, and the write is refused with `required_data_rule_pending` otherwise.

### Shared-case parity boundaries

Authored outcome messages apply only to failed predicates. Evaluation errors
retain the stable code message; pass/skip messages remain null. Native string
and text scalar declarations share candidate storage admission. A host may
raise `max_value_bytes` for unrelated long write values without raising the
4,096-byte limits on text consumed by bounded rule operators.

Graph previews requiring stored candidate or transaction/evidence authority
refuse with `required_data_rule_pending` before hydration or locking. Pure
insert graph previews still evaluate their known candidate rules. Execution
continues to hydrate and protect complete omitted collections in its transaction.

Upsert requires every update-required assignment in its conflict-update mask.
In a graph that is checked against stored rows, no other node may write the row
that an upsert would find by its conflict target or its primary key: such a graph
is refused with `required_data_rule_pending`, or `invalid_write_graph` where two
deltas of one collection address the same row.
A required row revision refuses upsert with `row_revision_upsert_unsupported`. In formats 1 and 2 every declared one does.
An owner-scoped child upsert under a newly generated parent can use the known
insert branch only when the conflict identity includes the generated ownership
field; unscoped conflicts remain pending. No caller can supply this branch proof.
