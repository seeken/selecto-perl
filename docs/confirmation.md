# Confirmation by a person

A domain can say that an action needs a person's yes. Then nothing else will do: the
engine refuses the action until the host says who confirmed it, and carries it out only if
it is still what that person was shown.

```json
{
  "actions": {
    "pay": {
      "type": "action",
      "capability": "orders.pay",
      "confirmation": {
        "required": true,
        "message": "Pay this order?",
        "show": ["number", "total", "state"]
      },
      "execution": {
        "kind": "updato",
        "operation": "update",
        "set": { "state": "paid" }
      }
    }
  }
}
```

- `required` is true or false. Without it, the other members are texts for a dialog.
- `show` lists the fields of the row that the person sees and by which it is compared.
  They are stored columns of the domain's own table that it does not hide. Without
  `show`, these are all such columns. Shorten the list if a harmless change, such as a new
  `updated_at`, should not mean asking again.

## In the host

```perl
my $plan = $engine->plan_action({action => 'pay', target => 17, inputs => \%inputs});

my $review = $engine->preview_action($plan, resolver => $policy)->{review};
# Show the person the action and $review->{row}. Keep $review->{token}.

my $done = $engine->execute_action($plan, resolver => $policy,
    confirmed => {by => $user_id, token => $token});
# $done->{confirmed_by} is for your own record.
```

The fluent form takes the same options: `$engine->action('pay')->target(17)->preview(...)`
and `->execute(..., confirmed => {...})`.

`by` comes from your own login, never from the request. An agent may prepare the action,
but its text does not belong on the screen where the person says yes: show what `preview`
returned.

If a host wants a confirmation that the domain does not ask for, it passes `review => 1`
to the preview. A confirmation that is passed is always checked. A grant of
`grant_action` stands for a capability, not for a person: `execute_action` with a
grant needs the confirmation as well.

An action with `bulk: { enabled: true }` may name a list of rows: `target => {ids => [...]}`. Then
`$review->{rows}` has each row, and one token stands for all of them. They come in the order of
their primary keys. Show a field
by which the person tells them apart. The action changes every row of the list or none: if
one of them changed, is gone, or is not the caller's to change, it is refused, and a preview
then shows none of the others either.

## What the token stands for

It is a digest of the table, of the planned action with its target, inputs, changes, conditions and
`row_revision`, of the engine's tenant and every other scope that it has, and of the shown fields as the database stores them. It has no value
in it, and does not depend on the limits of the engine that made the preview. When the
action runs, each row is locked and compared in the transaction of the change. A row that
another session is changing is waited for. SQLite does not wait: the action fails with the
database's own "locked" error and changes nothing.

The token has no time limit. A token is for the runtime that made it: Selecto for Go computes
another one for the same action.

In a domain that requires a row revision, an action on a stored row needs it as every other
write does: `plan_action({action => 'pay', target => 17, row_revision => $seen})`. Without it the
action is refused with `row_revision_required`, confirmed or not.

## A yes must not serve twice

Selecto does not remember a token. The same one works again while the rows stay the same, and
an insert has no row, so there it works each time: one yes would store two payments. **The host
has to see to it that each yes serves once.** It stores the token under a unique key in the
transaction of the action:

```sql
CREATE TABLE used_confirmations (token TEXT PRIMARY KEY, used_by TEXT NOT NULL)
```

```perl
my $done = $engine->transaction(sub {
    my ($tx) = @_;
    $dbh->do('INSERT INTO used_confirmations (token, used_by) VALUES (?, ?)',
        {}, $token, $user_id);
    return $tx->execute_action($plan, resolver => $policy,
        confirmed => {by => $user_id, token => $token});
});
```

`$dbh` is the handle of the engine's adapter. The second use meets the unique key and changes
nothing. If the action fails, its token is not stored either, and the yes can still be used. A
host that wants a yes to last for a short time only also stores when it gave the token out.

Two actions with the same inputs are the same action, and have the same token where there is no
row. Where somebody may want the same insert twice, give the action an input that tells the
two apart, such as the number of the request.

## Refusals

| Code | When |
| --- | --- |
| `action_needs_confirmation` | the domain requires a confirmation and there is none |
| `action_confirmation_outdated` | the action, its inputs, the tenant or a shown field is not what was shown, or the action does not apply to every row any more. Preview and ask again |
| `invalid_action_confirmation` | no name, no token of a preview, a confirmed preview, or `review` on an execution. Also the reason with which a domain is refused that declares its confirmation wrongly |
| `action_confirmation_unsupported` | collection patches and upserts |
| `cardinality_mismatch` | on a preview: the action does not apply to every row that it names, or a row is not the caller's |
| `write_capability_missing` | DuckDB and other databases whose rows Selecto cannot lock and compare, for an action that changes a stored row |

`plan_action` and `action_command` only prepare. A host that runs the command with
`execute_write` makes an ordinary write and has to ask for the confirmation itself. So does
a handler of its own SQL. The explorer calls your action handler without a confirmation: a
handler that runs such an action must bring its own dialog with the preview's review.
