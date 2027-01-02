# Governed actions

Actions are named, declared state changes such as "archive" or "restock". A
caller asks for an action by name and target; the domain decides the
operation, the assignments and the preconditions. When the action declares a
capability, your policy callback decides whether the caller may run it, and
without a callback it is refused (`missing_capability_resolver`). An action
that declares no capability is enabled, and a single-use grant passed as
`grant` is consumed instead of asking the callback again.

The example continues the [README quick start](../README.md#quick-start) and
reuses its `$domain` and `$engine`. It expects the quick start's rows as
loaded, where product 2 has no stock:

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

A row that is not there, one of another tenant, one that a `required_filters` withholds and one that
does not meet the action's conditions all get this answer, so it tells nobody which it was.

## What an action takes

- **Nothing in the intent is passed over.** `action`, `target`, `inputs`, `row_revision` and
  `expected_version` are its members. Another one, or an input that the action does not have, is
  refused. `retry_key` is refused with `unsupported_feature`: Selecto keeps no record of it for actions.
- **`row_revision`** is the revision of the row that the caller has seen. The action is refused with
  `stale_revision` if the row has another one by now.
- **An input that is not sent leaves its column alone.** An insert then gives the column what every
  insert gives that does not name it. `null` empties the column. An input with `required` takes neither.
  An update that would set nothing at all is refused with `invalid_action_changes`.
- **`refers_to` of an input** is checked like that of a column, also where the input goes to no column and
  in the fields of a list: the row has to be there, to be the caller's in every scope, and to meet `where`.
  Otherwise the answer is `database_foreign_key_violation`. A value for an input with `lookup_source` is
  refused with `unsupported_feature`, because only the host knows those rows.
- **`may_leave`** is the action's own. That of `writes.update` says nothing about actions.

## Code of the host

An action with `host` or `events` needs code that does the work. Without it the action is refused with
`unsupported_feature`.

```perl
my $engine = Selecto::Engine->new(
    domain => $domain, adapter => $adapter, scope => {tenant => $tenant_id},
    command_handler => sub {
        my ($tx, $ask) = @_;
        return {refuse => 'carrier_closed'} unless carrier_is_open($ask->{inputs}{carrier});
        $dbh->do('UPDATE orders SET state = ? WHERE tenant_id = ? AND id = ?',
            {}, 'sent', $ask->{scope}{tenant}, $_->{id}) for @{$ask->{targets}};
        return {};
    },
);
```

The code gets the engine of the transaction and a hash with `action`, `case`, `inputs`, `targets` (the key
of each row), `scope`, `context` and the declaration itself, as `host` or `events`. It uses the handle of
the engine's adapter, and neither commits nor rolls back.

- **Before the code runs,** the targets are looked up and locked as in any other action: the tenant and every
  other scope, `required_filters`, `if`, `row_revision` and the confirmation. If one is missing, the code
  does not run.
- **After it has run,** the rows are checked as `counts_as` says, and everything is undone if they are wrong.
  After an `update` each target is still there, with its key and its scopes, and each column that differs
  passes what a write of it would: `transitions`, `rules`, references and `required_filters`. After a
  `delete` each target and its owned rows are gone. Code that counts as an `insert` or `upsert` returns
  `{rows => [{id => 40}]}`, the keys of the rows that it has made. An `upsert` is refused where the domain
  has `transitions`. Rows of other tables are the code's own matter.
- **`{refuse => $name}`** undoes everything and answers `action_refused`, with the text that the domain has
  under `refusals`. A name that is not there, and everything else that the code does wrong, is an
  `internal_failure`.
- **An action with `events`** goes to `event_handler`, and its intent needs `expected_version`, the number
  of events that the caller has seen in the stream. The code also gets `stream` (`aggregate` and `id`) and
  `expected_version`. It compares the version itself, stores the events, and returns
  `{events => [{event => 'shipped', data => {...}}]}`. These have to be in `possible_events` and have the
  `data` that the domain describes. A stream of a tenant needs the tenant in its key: two tenants may have
  the same `id`.

## Lists of rows below

In a domain of format 3 an input of the type `collection` may hand on the rows below:

```json
"pack": {
  "inputs": {"lines": {"type": "collection", "max_items": 50,
    "item": {"id": {"type": "integer"}, "sku": {"required": true}, "quantity": {"type": "integer"}}}},
  "update": {"state": "packed"},
  "collection_patches": {"lines": {"target": "lines", "from_input": "lines"}}
}
```

The input is the list of all rows below. An entry with the key of a row changes that row, every other
entry is a new one, and `left_out` of the association says what becomes of the rows that the list does
not name: `delete`, `keep` or `refuse`. A list that is not sent leaves all rows alone, and an empty one
names none of them. The limits of the association hold: `write`, `where`, `min_items`, `max_items`,
`max_changes` and `unique_by`.

Where `left_out` is `keep`, or is not given, the entries may say instead what each of them does, with `op`:
`add`, `update`, `remove` or `reorder`. An upsert takes no list.

## Deletes

An action or a write that deletes a row deletes its owned rows below too, on every level and in one
transaction. If one of them may not go, because its association has no `delete` in `write`, because `where`
withholds it or because it is another tenant's, nothing is deleted:
`owned_children_prevent_delete`.

`perldoc Selecto::Action` covers inputs, variants, bulk targets and
single-use grants.

- [Confirmation by a person](confirmation.md): an action that runs only when
  a person has seen it and said yes.
- [Action filter preconditions](action-preconditions.md) describes the
  precondition forms and comparators.
- [Fluent writes](fluent-writes.md#invoke-a-named-domain-action) shows the
  fluent form, `$engine->action($name)`.
- [Authoring Data Rules on fields](field-rules-authoring.md) covers rules on
  action inputs.
