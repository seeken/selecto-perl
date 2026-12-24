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

The same rule as a plain hash in the domain's `writes` section:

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

The protocol authoring guide (shared specification) explains the full vocabulary and fifteen
checked scenarios. All four Lead runtimes load and evaluate those shared synthetic
examples; host-dependent alternatives are identified explicitly.

## Checks and lifecycle

Each rule has one check plus optional id, version, on, stage, enforcement,
when and string message. Use all/any/not to compose checks. Numeric bounds
use integers or exact decimal strings; binary floating operands refuse.
Field references are literal names or path arrays, never dotted traversal.
`equals_field` and `compare_field` read another field at the same stage root.
`when` selects one field; named canonical conditions can combine path.test
checks over several fields. Missing differs from null: present permits null;
not_null rejects both; nonblank requires nonblank text.

Write fields default to candidate stage, insert/update/upsert, required
enforcement and version 1. Action inputs default to action_input and the
action's execution.operation, including delete. An operation mask that can
never apply refuses with rule_never_applies. A write rule on insert or on
update also applies to an upsert, which can do either; a rule on delete alone
does not. Default IDs are field.check or action.input.check; repeating a check needs an explicit unique string id.

Normalizers are trim, uppercase, lowercase, nfc, line_endings, empty_to_null.
A location's pipeline runs once at its default stage before all conditions and
checks there, independently of sibling rule masks. Missing/null skip it; a
null result ends it. ASCII trim/case conversion uses the declared profiles.
Profile/type failure is failed/normalization_error and preserves the original
location. Conflicting pipelines refuse at load. Unavailable stages do not
normalize or change values.

Put collection count, sum and unique_by checks on relationship rules; put child
field invariants in the child Domain. A partial collection delta needs complete
governed stored state. sum takes literal bounds, not a sibling-field total.
Rules perform no queries, IO, role resolution or clock reads. Calendar validation,
choice membership, authorization, transitions, foreign keys and evidence
providers retain their separate host contracts.

## Results and messages

The portable result is selecto.rule_evaluation_result.v1: disposition, normalized
values, every outcome and pending obligations. Required failures and obligations
block execution; advisory ordinary failures/obligations remain visible without
blocking. Resource errors always block. A missing transaction/evidence authority
produces pending, not permission. A pure evaluation does not establish database
protection; native writes revalidate at their governed boundary.

A short rule's message becomes its definition's default. Authored defaults
apply only to failed outcomes. Evaluation error outcomes use the stable code's
default message, including evaluation_limit. Pass/skip messages are null.
Canonical definitions may also name a nonempty message.key for translation;
an empty default string is allowed, an empty key refuses. Branch on codes,
not message text. explain shows effective tests, stages, paths, operations,
messages, origins and pending host requirements.

## Refused declarations

writes.validations, list-form writes.constraints, field validations/constraints,
unknown checks/options, malformed paths, bad versions, non-string IDs, duplicate
IDs, floating operands and unsupported normalizers refuse at load. Use field
or relationship rules. Constraint maps retain separately enforced foreign_keys
and optimistic_lock; a runtime must refuse a policy it cannot enforce.

Write-field validators is a deprecated alias for supported number/length bounds,
portable format, inclusion and exclusion; an empty list adds no rules. Unsupported
forms refuse with a replacement: eq true for acceptance, equals_field for
confirmation, when for conditions, compare_field for comparisons, and supported
checks or authoritative evidence for callbacks. These aliases now check complete
candidates, so an unchanged invalid field can block an update. Choose input stage
for submitted-only checks. Rule success never grants write access.

## Host-persisted writes

When a host validates a write through Selecto (`$engine->write_command` or
`Selecto::API::EngineHandler->write_command`) but persists the parent and child
rows in its own transaction:

- **INPUT rules run in `write_command`.** Both `Selecto::Engine->write_command`
  and `Selecto::API::EngineHandler->write_command` run applicable `input`-stage
  rules and normalizers through the same `Selecto::WriteRules` path as native
  execution. Invalid inputs refuse immediately (`data_rule_failed`); non-literal
  expressions consumed by an input rule refuse with `required_data_rule_pending`.
- **Stored-stage rules remain pending on the command.** Applicable `candidate`,
  `transaction`, and `evidence` rules cannot run before the host loads its
  stored state. The returned command records them on
  `$command->pending_rule_stages` and `$command->has_pending_rules`.
- **Host-persisted relationships.** Declare `host_persisted => JSON::PP::true`
  on a `writes.relationships.<name>` entry to attach relationship rules (such as
  `count`, `sum`, `unique_by`) and an optional child `domain` without publishing
  a nested write to API, projection, or MCP clients. Combining `host_persisted`
  with native nested write grants (`writable`, `enabled`, `write`, `allowed_ops`)
  refuses at load. Native `execute_write` / `execute_graph` refuse commands with
  applicable rules on host-persisted relationships (`required_data_rule_pending`).
  `$domain->rules->explain` marks those rules with `host_evaluated => true` and
  includes `host_evaluated` in `host_requirements`.
- **Evaluating the complete candidate inside the host transaction.** Call
  `$engine->evaluate_host_candidate(command => $command, candidate => \%candidate)`
  (passing `in_transaction => 1` when inside the host transaction if
  `transaction`-stage rules apply):

  ```perl
  my $command = $engine->write_command(
      operation   => 'update',
      assignments => { label => '  Box A  ' },
      filter      => ['eq', 'id', $id],
  );
  # Inside the host's own transaction, after loading the stored row and applying
  # any child delta to produce the complete prospective collection:
  my $result = $engine->evaluate_host_candidate(
      command   => $command,
      candidate => {
          %stored_row,
          %{$command->assignments},
          items => \@complete_prospective_items,
      },
      in_transaction => 1,
  );
  my $normalized_label = $result->{values}{label};
  ```

- **Host responsibility.** Supplying `candidate` is the host's assertion that it
  holds the complete stored row and every child after its delta, not Selecto's
  proof. `evaluate_host_candidate` reuses the same normalizers, conditions,
  stages, and messages as native execution, including the final candidate
  recheck after later stages normalize fields. Changes made by normalizers
  pass through write governance again, so rules cannot grant fields or change
  protected scope values. For an upsert, a normalizer may change only fields
  that the upsert updates, and none of its conflict target; anything else is
  refused with `required_data_rule_pending`. It returns
  `selecto.rule_evaluation_result.v1`, throws `data_rule_failed` on required
  failures, keeps `evidence`-stage obligations pending, and refuses commands
  that were not produced by `write_command` for this domain. A passing
  evaluation does not grant write access or protect against concurrent writers.

Command construction validates access but retains the caller command shape;
trusted scope predicates and host-generated assignments are added by
`$engine->governed_write($command)`. Hosts persisting writes themselves must
retain that governed command's assignments and predicates, read the stored row
under those predicates, and enforce the operation's cardinality and other
persistence obligations. Candidate evaluation does not select or lock that row,
verify the host's supplied pre-image, persist children, or evaluate each child's
own domain rules; use a child engine for those rules. Its transaction flag is a
host assertion. Native storage projection remains the native adapter's job;
the host owns its storage representation and constraints.
