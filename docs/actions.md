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
