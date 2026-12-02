# Authoring Data Rules on fields

Use ordinary Perl hashes next to write fields, relationships and action inputs.
Use the canonical Domain form (`source.source_table`) for writes/actions. The
simple query constructor and `source.table` wire form refuse these declarations
rather than silently ignoring their policies.
Domain load lowers them into the same versioned rules artifact used by the pure
and native evaluators. The new defaults are complete `candidate` invariants,
insert/update/upsert, required enforcement, version 1. Action inputs default to
their action execution operation, including delete. An explicit mask excluding
that operation, or a field mask with no writable operation, refuses with
`rule_never_applies`. A
passing check never grants write access. Declare write permissions separately.

```perl
my $overlay = Selecto::Domain::DSL->define(sub {
    my ($d) = @_;
    $d->write_field(quantity => insertable => JSON::PP::true,
                               updatable => JSON::PP::true)
      ->field_rule(quantity => gt => 0, message => 'Use a positive quantity.')
      ->normalize_field(reference => 'trim', 'uppercase')
      ->field_rule(reference => pattern => '[A-Z0-9]{4,12}')
      ->relationship_rule(items => count => {min => 1, max => 50})
      ->input_rule(change_email => confirmation => equals_field => 'email')
      ->normalize_input(change_email => email => 'trim', 'lowercase');
});
```

Equivalent literal authoring is `writes => {fields => {quantity => {rules =>
[{gt => 0, message => 'Use a positive quantity.'}]}}}`. Use JSON booleans for
`integer`, `present`, `not_null`, `absent`, `nonblank` and exclusive range flags.
Use decimal strings such as `'0.25'`; binary floating operands refuse at load.
Each rule has exactly one check; use `all`, `any`, or separate rules for several
checks. Optional `when => {not_null => JSON::PP::true}` tests the bound value;
`when => {field => 'status', eq => 'shipped'}` tests another root path.
Field references are literal names or path arrays, never dotted paths.

For the fifteen review scenarios below, snippets are fragments to merge into a
Domain that already declares its fields, relationships, actions and grants.
The “before” column describes the old required registries or separate policy;
the “after” column is the actual new form. Some scenarios deliberately retain
host requirements: v1 does not grow a clock, temporal grammar, dynamic sum
operand, role evaluator, choice resolver, or database query language.

| # | Requirement / before | After (Perl fragment) and boundary |
|---|---|---|
| 1 | Positive quantity: `number.gt` definition + binding + empty normalizer registry | `writes => {fields => {quantity => {rules => [{gt => 0, message => 'Use a positive quantity.'}]}}}`. Failure `numeric_bound`; ID `quantity.gt`. |
| 2 | Trim, uppercase, format: definition + normalizer + binding references | `reference => {normalize => ['trim','uppercase'], rules => [{pattern => '[A-Z0-9]{4,12}', message => 'Use 4–12 uppercase letters or digits.'}]}` under writes.fields. Missing/null fails `invalid_type`; bad format `pattern_mismatch`; non-ASCII case conversion `normalization_error`. |
| 3 | Optional email-ish text: pipeline failed on missing/null before condition | `email => {normalize => ['trim','lowercase'], rules => [{when => {not_null => JSON::PP::true}, all => [{length => {max => 254}}, {pattern => '[a-z0-9._%+-]+@[a-z0-9.-]+[.][a-z]{2,}'}], message => 'Enter an address such as name@example.test.'}]}`. Missing/null skips normalization and condition; this is basic ASCII syntax, not delivery verification. |
| 4 | End after start: Elixir temporal extension, no portable date rule | `end_date => {rules => [{compare_field => {field => 'start_date', op => 'gt'}, message => 'End must follow start.'}]}` compares exact numbers or text. For already validated fixed-width ISO dates text ordering is useful; it does **not** validate a calendar date. `temporal.*` remains refused. |
| 5 | Tracking when shipped: nonportable root-path condition | `tracking => {rules => [{nonblank => JSON::PP::true, when => {field => 'status', eq => 'shipped'}, message => 'Enter tracking before shipping.'}]}`. Conditions see every location after normalization; blank fails `blank`, missing fails `invalid_type`. |
| 6 | Dynamic category enum: choice source/resolver outside Data Rules | Keep `choice_sources` and its governed membership resolver. `one_of => [...]` is only a frozen literal list and cannot stand in for dynamic eligibility. Missing resolver remains a host admission refusal. |
| 7 | 1–50 lines, unique products: two definitions and two relationship bindings | `writes => {relationships => {items => {rules => [{count => {min => 1,max => 50}}, {unique_by => ['product_id'], message => 'Choose each product once.'}]}}}`. IDs `items.count` / `items.unique_by`; incomplete deltas require complete host state. |
| 8 | Sum line totals equals sibling order total: impossible dynamic operand | Still unavailable in v1. `items => {rules => [{sum => {field => 'line_total', is => '100.00'}}]}` expresses a **fixed** sum only. A sibling total needs a separately declared authoritative host check; never rebuild the released rule using submitted totals. |
| 9 | At most three open items/customer: query and lock needed | On a declared host-materialized relationship: `open_items => {rules => [{count => {max => 3}, stage => 'transaction', on => ['insert','update']}]}`. Host must select, overlay and protect the complete scoped collection through commit. Pure evaluation without exact authority returns a pending obligation. |
| 10 | Cancel transition with reason: transition policy plus action input | Keep `writes.transitions` / action.transition. Add `actions => {cancel => {inputs => {reason => {rules => [{nonblank => JSON::PP::true, message => 'Give a cancellation reason.'}]}}}}`. For every-path stored reasons also add a candidate nonblank rule conditional on cancelled status. No rule proves an old-to-new transition. |
| 11 | Date not in past: no portable clock/temporal operator | Still requires a trusted host date and calendar validation. A transaction-stage `compare_field => {field => 'today',op => 'gte'}` can compare already validated ISO text supplied by that host; it cannot establish “today” or trust a submitted clock. |
| 12 | Discount only for a role: authorization, not a value rule | Keep capability/action authorization resolved from trusted context. A numeric discount rule may be `amount => {rules => [{between => {min => '0',max => '100'}}]}`; it never grants the role or operation. |
| 13 | Confirmation equals email: long nonportable compare binding | `actions => {change_email => {inputs => {email => {normalize => ['trim','lowercase']}, confirmation => {normalize => ['trim','lowercase'], rules => [{equals_field => 'email',message => 'Confirmation must match email.'}]}}}}`. ID `change_email.confirmation.equals_field`; both pipelines complete before comparison. |
| 14 | Photo evidence: top-level evidence verdict definition/binding | `photo_verdict => {rules => [{eq => 'accepted',stage => 'evidence',message => 'The photo needs approval.'}]}` on a declared write subject. Host must bind evidence to the exact proposed change and immutable evidence version. Pure evaluation alone cannot implement photo review, authenticity, or expiry; native Perl evidence admission remains pending without its required integration. |
| 15 | Existing row reference: FK guard/database constraint | Keep `writes => {constraints => {foreign_keys => {product_id => {source => 'input',references => {relation => 'products',field => 'id'}}}}}` plus the actual governed adapter/native FK support. Data Rules does not query existence or install DDL. |

## Inspecting the effective rules

```perl
my $rules = $domain->rules;
my $compiled = $rules->compiled;       # independent canonical export
my $bytes = Selecto::DataRules->canonical_json($compiled);
my $hash = $rules->fingerprint;        # sha256:...
my $features = $rules->required_features;
my $rows = $rules->explain;
```

`explain` returns sorted rows containing id, path, stage, operations,
enforcement, canonical test, message metadata, origin and host requirements.
Origins are `field rule`, `validator alias`, or `top-level`, excluded from
fingerprints. An imported canonical artifact naturally has top-level origin;
its source authoring provenance is not reconstructed from a hash.

A binding and its inline definition share `<field>.<check>` or
`<action>.<input>.<check>`. Repeating a check needs explicit IDs:
`[{gt => 0,id => 'minimum'},{gt => 5,id => 'preferred',enforcement => 'advisory'}]`.
Named top-level rules/normalizers remain available for shared/versioned policy.
Field normalizers use `<field>.normalize`, version 1. Every normalized location
has its own tautological presence-or-absence binding, even with sibling rules.
Only that binding references the pipeline, at candidate (write fields) or
action_input (inputs), independent of sibling stages and masks. Other stages do
not replay it. Unavailable stages leave values unchanged and emit obligations.
Repeated normalize DSL calls append steps; later write declarations preserve
earlier rules. `type => 'string'` canonicalizes to `text`; IDs must be strings.
`when` stays single-field; use canonical named conditions for multiple fields. Two different
pipelines at the same `(stage,action,path)` reject at load; compose their steps
in one pipeline. Equal pipelines run once, regardless of binding ID order.

## Migration and result shape

`writes.validations`, list writes.constraints, unknown constraint-map keys,
field validations/constraints and unsupported validator forms now refuse at
load with replacement guidance. `validators` is a deprecated write-field alias
for number bound pairs, length, portable format, inclusion and exclusion only.
It lowers to the same IDs, canonical bytes and fingerprint as equivalent field
rules. Its new default is a complete candidate invariant, including unchanged
fields on update. It is no longer an assigned-only validation hook. Existing
INPUT-only policies, especially UPSERT policies, should use explicit
`stage => 'input'` rules and consciously choose whether to inspect submitted or
normalized/stored values. Required assignment flags retain their own semantics.

Every pure evaluation returns `schema: selecto.rule_evaluation_result.v1`,
`disposition`, `values`, all `outcomes`, and `obligations`. Outcomes retain
binding/rule identity/version, path, enforcement, disposition, stable code,
authored/default message, message_key and details. Advisory ordinary failures
remain visible and do not block. Resource errors override all enforcement and
condition branches. Required failures precede pending obligations; condition
skips produce not_applicable. No bindings applicable is passed. See protocol
result fixtures for exact JSON examples. Native failures retain full outcome
and obligation arrays in Selecto::Error details.

The constraints map remains separate from value checks. In native Perl,
`constraints.optimistic_lock` is accepted only alongside required
`writes.row_revision` on the same column (or single-column list). The latter is
the real token/precondition boundary; the map entry cannot create locking by
itself. A direct relationship `unique_by` declaration is refused: place it in
`relationships.<id>.rules` instead. Relationship graph bounds and the supported
legacy `validation` machinery retain their existing execution owners.
