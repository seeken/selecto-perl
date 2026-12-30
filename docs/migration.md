# Migration notes

Notes for code written against an earlier release. The complete list of
changes for each version is in [Changes](../Changes); this page holds the
notes that need more room than a changelog line.

## What 0.6.0 refuses to read

First of all: [a read needs a tenant](#a-read-needs-a-tenant), in host code too. The rest of
this section is about queries that have one.

Each of these ran before, for a query limited to a tenant. Each is now an error
before any SQL is sent: `mixed_tenant_scopes` for the second row,
`missing_tenant_scope` for the others. The sections below explain them, with
examples. `$tenant_is_7` stands for `Selecto::Expression->eq('tenant_id', 7)`.

`with_required_predicate` **replaces** the predicate that a domain has, its
`required_filters` included. Wherever a fix is to limit a domain that has one,
take the query from an engine with the tenant, `scope => {tenant => 7}`, which keeps
the predicate, or pass both: `$domain->with_required_predicate(Selecto::Expression->all($domain->required_predicate, $tenant_is_7))`.

| Refused | Fix |
| --- | --- |
| `with_cte`, `with_recursive_cte`, `subquery_join` or `lateral_join` on a tenant domain without its tenant | pass `$domain->with_required_predicate($tenant_is_7)`; for a domain that has a predicate, pass both or use an engine with the tenant, as above |
| a nested query on more tenants than the query around it | the same |
| a tenant limit that is a range, `<>`, `NOT`, an `OR` or a test for NULL, on the nested query or on the one around it | write it as `eq` or `in` |
| two or more tenants and another condition on the field, `in (7, 8)` and `<> 9`, where a query is nested or a shared table lies in between | keep only the `eq` or `in` |
| a limit that leaves no tenant, `eq 7` and `eq 8`, in the same places; it gave no rows | limit the query to the tenant it should read |
| a `RIGHT` or `FULL` join to a tenant relation, also without any nested query, under a limit that is an `OR` with another column, `tenant_id = 7 OR pub = 1`, alone or beside `in (7, 8)`, or that names no tenant, `pub = 1` | `scope => {tenant => 7}` on the engine, or `eq` on the tenant beside the condition: `all($condition, $tenant_is_7)`. Both also leave out the public rows of other tenants. `LEFT` and `INNER` joins run as before |
| a nested domain with two tenant columns that is limited on one, where the outer query limits both | add `eq` on the other |
| two domains that give one column name different roles, tenant in one and site in the other | declare it the same way in both |
| a nested query that joins a site relation from the tenant column, or reads a tenant relation where the outer query limits only the site | limit both columns of the outer query, or read that relation in a query of its own |
| a nested domain, or an operand of a set operation, that declares no tenant and has a field with the name of the outer tenant field | declare its `tenant_field` and limit the domain on that; if the field means something else, declare the one that is the tenant, or leave the field out of a table shared by all tenants |
| a relation of that kind, reached by a nested query or an operand | declare the `tenant_field` of the relation; if the field means something else, the same |
| a domain, operand or relation that declares nothing and has a field with the name of the outer `writes.scope.tenant` field, a site | leave the field out; or, for a domain or operand, declare it as `writes.scope.tenant` beside the `tenant_field` and limit the domain on both. Do not declare a site as `tenant_field` |

These are refused with or without a tenant:

| Refused | Error | Fix |
| --- | --- | --- |
| a `lateral_join` with `correlations` of a query with `union`, `intersect` or `except`; all operands but the first were dropped | `invalid_query` | one lateral join for each operand, then the set operation on the outer queries |
| a query built with the engine of one domain that runs on an engine of another; see [queries stay on their domain](#queries-stay-on-their-domain) | `mixed_query_domains` | build it with the `query` method of the engine that runs it |
| a `json_text` whose path has more than four segments of digits, on a database other than PostgreSQL; see [numbers in a JSON path](#numbers-in-a-json-path) | `unsupported_feature` | read the outer part with one `json_text` and the rest in your code |

[Writes under a limit that names no tenant](#writes-under-a-limit-that-names-no-tenant)
has the table for writes.

A domain in which a shared table leads to a tenant's table does not load at all: see
[unsafe domains do not load](#unsafe-domains-do-not-load).

A read through a join table that the domain does not describe is refused with a tenant, and as a
public read without one: see [join tables are described](#join-tables-are-described).

The last three rows of the first table are not about a primary key of that name,
unless it is that of the limited table itself, nor about a table that declares its
tenant. So a table `org_settings` whose primary key is `org_id`, and that declares no
`tenant_field`, is **not limited and not refused** in a query on customers with the
tenant field `org_id`: the settings of every organisation are read, as before.
Declare its `tenant_field`: as a relation it is then limited, and as a nested domain
it needs its limit like any other. Where
organisations are limited on their `id`, the `id` of an order says nothing about the
tenant, and a domain of orders needs its limit only on its own tenant field,
`org_id`. A relation that declares a `tenant_field` is limited on that and on no
other column, as in a plain join.

## Join tables are described

An association may go through a join table (`through`) that no schema of the domain describes. Such
reads returned the rows of every tenant, also on an engine with a tenant. They are now refused with
`missing_tenant_scope` if the engine has a tenant, if the query is limited to one, or if the read is
public (the HTTP API, the Explorer, the SPA). Add a schema:

```perl
# before: products (shared) has tags through product_tags, which the domain names nowhere else
schemas => {tags => $tags},

# after
schemas => {
    tags         => $tags,
    product_tags => {
        source_table => 'product_tags', primary_key => 'id', tenant_field => 'tenant_id',
        fields  => [qw(id tenant_id product_id tag_id)],
        columns => {map { $_ => {type => 'integer'} } qw(id tenant_id product_id tag_id)},
        associations => {},
    },
},
```

Leave `tenant_field` out only if the join table has no tenant column. The same holds further down a
path: for `products -> parts -> tags`, and for `orders -> lines -> tags`.

It holds directly below a table with a `tenant_field` too, such as for `orders -> buyers` through
`order_buyers`. A read of tenant 7 returned a link row of tenant 8 where both tenants have an order 1
(a primary key of tenant and id), and where a link row of tenant 8 names an order of tenant 7.

A `through` with scope keys needs no schema if `source_scope_key` is the `tenant_field` of the table
that the association starts from:

```perl
through => {table => 'order_people', owner_key => 'order_id', related_key => 'person_id',
    source_scope_key => 'tenant_id', through_scope_key => 'tenant_id', target_scope_key => 'tenant_id'},
```

A domain that is limited only by `with_required_predicate` and declares no `tenant_field` has none
that they could name: declare the `tenant_field` of the source. More in [tenant scope](tenant-scope.md#describe-every-join-table).

## Upserts follow the rules for insert and update

Breaking in 0.6.0. An upsert can insert or update, so it follows the data rules
that name `insert`, `update` or `upsert`, and those that name no operation. A
rule with `operations => ['insert']`, or a field rule with `on => ['update']`,
did not count for an upsert, which stored rows that an insert or an update
refuses.

| Scope of the rule | An upsert under a rule for insert or update |
| --- | --- |
| `input` | the rule, its condition and its normalizer run on the submitted values |
| `candidate`, `transaction`, `evidence` | refused before anything is written: `write_capability_missing`, or `required_data_rule_pending` in a batch or a graph |
| `action_input` | as before: the rule keeps to the operation it names |

The scope of a field rule is `candidate` unless it says `stage => 'input'`. Field
rules without `on` always counted for upserts, so nothing changes for them.

```perl
price => {rules => [{gt => 0, on => ['insert']}]}                     # refuses every upsert of the domain
price => {rules => [{gt => 0, on => ['insert'], stage => 'input'}]}   # checks the price that is submitted
```

Where an upsert is refused now, make the rule an `input` rule if the submitted
values are enough to check it, or write with an insert or an update. A host that
stores the rows itself passes the row to `evaluate_host_candidate`, which runs the
rules of both operations. It refuses an upsert with `required_data_rule_pending` if
a normalizer changes a field of the conflict target, or a field outside
`upsert_update_fields`: the first would write another row than the one looked up, the
second would check a value that a stored row never gets. Normalize such a field with
an `input` rule, which runs before the lookup.

## Writes keep what the domain declares

A write did not read each of these limits. Now it holds, or the write is refused before any
statement. Queries are as before.

| Declared | Before | Now |
| --- | --- | --- |
| `writes.operations.<op>.fields` | any field that `writes.fields` grants was stored | a field that the list leaves out is `write_field_not_writable`, in an action `action_field_not_writable` |
| `write => {updatable => false}` or `insertable` on a column | `Selecto::API::EngineHandler` stored it when `writes.fields` granted it | `write_field_not_writable` |
| `writes.scopes` alone | not read: a write needed no tenant | its tenant limits writes as that of `writes.scope` does (`missing_tenant_scope`) |
| `writes.scope` beside `writes.scopes` | `scopes` was not read | the domain does not load: `conflicting_write_scope` |
| a second tenant column (a site) in `writes.scope.tenant.field` | an update or delete without a site changed the rows of every site of the tenant, also as a row of a relationship | `missing_tenant_scope` |
| a foreign key whose `source` is a key of the context | a value of the caller was stored when the host gave none or the same one | `foreign_key_source_mismatch` for every value of the caller |
| a foreign key with `required` | `undef` was stored | `missing_foreign_key`, or `missing_foreign_key_context` if the host gives `undef` |
| `references.tenant_field` false, beside an association that pairs the root's tenant with a column of that table | the row was not checked | `invalid_domain` (`foreign_key_tenant_field_conflict`) |
| `required` in the `write` map of a relationship | not read | read as `required` beside it; two different values are `invalid_domain` (`relationship_required_conflict`) |
| `where` on a foreign key | not checked | a value for that key is `invalid_domain` |
| `create`, `update` or `delete` in the `write` map of a relationship, beside `allowed_ops` | either one granted the operation | both must |
| `write.max_mutations` | counted for `delta` only | counted for every nested write |
| `max_rows` of a relationship | read by collection rules only | see below |
| `comparators` or `operators` of a column | published writes filtered by any operator | another operator is `invalid_field` |
| `cardinality` of an operation | not read | `invalid_domain`: the key is `expected_cardinality` |

- An upsert needs a field in its own list and in that of `insert`, and what it updates in that
  of `update`. An empty list names no field. The tenant and what the host fills need no place.
- The host names the site with `eq` or `in`, in the required predicate of the domain or in the
  `required_filters` of the write context:

  ```perl
  $engine = $engine->with_tenant(7)
    ->with_write_context( { required_filters => [ [ site_id => 70 ] ] } );
  ```

  New rows get this site, rows of a relationship too. An upsert needs both columns in its
  conflict target and `eq` for the site.
- `max_rows` counts all rows of a parent. A new parent, or a full set that deletes missing rows,
  may have that many. A nested write that adds rows to a stored parent in another way is
  refused with `invalid_graph`, as the stored rows are not counted.
- A `max_rows` or `max_mutations` that is there and is no whole number, `undef` too, does not
  load, see [row bounds](#row-bounds-that-cannot-be-read). Leave the key out for no limit.
- `max_mutations` counts the rows that a write names. Rows that a full set removes by leaving
  them out are not counted.
- Of `writes.scopes` only `tenant` is read. Say `shared` and `may_leave` in `writes.scope`.
- A new row of a relationship no longer needs a value for a `required` foreign key that its
  parent fills.

## Writes leave shared rows alone

A write changes the rows of the domain's root and of the tables that the root owns. What
a relationship permits follows from its `ownership`:

| `ownership` | Permitted | Refused with `write_operation_not_enabled` |
| --- | --- | --- |
| `composition`, `owned` | what the relationship grants | |
| `join_association`, `join_only` | link (insert) and unlink (delete) of link rows | update, upsert |
| `shared_association`, `shared_reference` | nothing | every write, link and unlink too |

Before, `unlink` of a `shared_association` deleted the shared row: a tag that all tenants
use was gone for all of them. To link and unlink, declare the link table:

```perl
# before: tags are the shared rows themselves
tags => {ownership => 'shared_association', domain => $tags, child_key => 'order_id', ...}

# after: order_tags has a row for each order and tag
tags => {
    ownership => 'join_association', cardinality => 'many', domain => $order_tags,
    child_key => 'order_id', identity_fields => ['id'],
    write => {modes => ['link_delta'], link => JSON::PP::true, unlink => JSON::PP::true},
}
```

`$order_tags` declares the `tenant_field` of the link table. Shared rows are written by
their own domain. If the rows belong to the parent after all, say `owned`.

## Related rows keep the tenant of their root

`orders` and `items` have a tenant. `lines` between them has none: the association says
`"ownership": "owned"`. Line 2 of order 1, of tenant 1, points to an item of tenant 2. A report over all tenants, or a read with a list
such as `in (1, 2)`, got that item beside order 1. Now it does not:

| Read | Before | Now |
| --- | --- | --- |
| `select('id', 'lines.item.name')` | order 1 beside the item | order 1 beside NULL |
| a filter or `exists` on the item's name | finds order 1 | does not |
| "no line with this item" | leaves order 1 out | finds order 1 |
| a count or `max` over the items | counts the item | does not |
| a collection of the items of a line | holds the item | is empty |
| `retarget('lines.item')` | returns the item | does not, unless an order of its own tenant leads to it |

Queries limited to one tenant return what they did. To find such rows, read the two tables
in queries of their own and compare the tenants.

## Queries stay on their domain

Breaking in 0.6.0. `$engine->query` gives a query that belongs to the domain of
that engine. On an engine of another domain it is now refused with
`mixed_query_domains` before any SQL is made. A plain query, one without limits
and nested sources, used to run there, and read the other domain's table.

```perl
my $recent = $orders->query->select('id', 'total')->order_by('id');

$archive->all($recent);                      # before: rows of the archive
                                             # now: mixed_query_domains
```

Build the query with the engine that runs it. To run one list of fields and
filters on several domains, keep them in a function that is given the engine:

```perl
my $recent = sub { $_[0]->query->select('id', 'total')->order_by('id') };
$orders->all($recent->($orders));
$archive->all($recent->($archive));
```

`Selecto::Query->new` gives a query without a domain, which reads the domain of
whichever engine runs it, as before.

The same definition is the same domain. These run as before:

- an engine on another connection, or on a second copy of the same document;
- engines derived from one another: `with_scope`, `with_tenant`, `with_limits`,
  `require_tenant_filter`, a first read context and
  `without_action_prerequisites`;
- a nested query or operand that names its domain: `union($domain, $query)`.

Two documents are one domain when they differ only in the labels and
descriptions of columns, in `domain_version` or in `domain_fingerprint`.
Anything else, such as a field, a type, a join, a filter or an action, makes
them two. A process that loads a changed document builds its queries again with
the new engine.

A read prepared with `Selecto::BoundedQuery->prepare` is refused by an engine of
another domain too, and so is `$adapter->compile($domain, $query)` where
`$domain` is not the one of the query. There the domain that an engine reads,
`$engine->read_domain`, counts as its own.

## Nested queries name their tenant

Breaking in 0.6.0. Inside a query limited to a tenant, a query your code nests
on a domain with a `tenant_field` is no longer given that tenant. It must be
limited to the tenant itself, or the read is refused with
`missing_tenant_scope` before any SQL is sent. Nothing returns wrong rows
meanwhile: affected calls fail, and the message names the call, the domain, its
tenant field and the fix.

Affected: `with_cte`, `with_recursive_cte`, `subquery_join` and `lateral_join`
given a domain, at any depth. Not affected: query members and associations
declared in the domain, which still get the tenant; nested domains without a
`tenant_field`, but for the last three rows of the first table above; queries taken from an engine that
has the tenant.

To find the calls, search for those four names. In each one, change where the
nested query comes from. The shortest fix is one derived domain for each tenant
and nested domain, passed instead of the plain one:

```perl
my $orders7 = $orders->with_required_predicate(
    Selecto::Expression->eq('tenant_id', $tenant));
```

In the examples `$engine` reads customers for tenant 7, `$orders` is a domain
with the tenant field `tenant_id`, and `$sums` is
`Selecto::Query->new->select('customer_id', Selecto::Expression->sum('total')->as('v'))->group_by('customer_id')`.

### with_cte

```perl
# before
my $query = $engine->query->with_cte('t', $orders, $sums, join => $by_customer);
# after
my $query = $engine->query->with_cte('t', $orders7, $sums, join => $by_customer);
```

### with_cte, from an engine

When the nested domain has an engine of its own, a callback keeps its policies
too and needs no derived domain. The same works for `subquery_join` and
`lateral_join`, which take the engine's domain and query.

```perl
# before
my $query = $engine->query->with_cte('t', $orders, $sums, join => $by_customer);
# after
my $query = $engine->query->with_cte('t', sub {
    $orders_engine->with_tenant($tenant)->query
        ->select('customer_id', Selecto::Expression->sum('total')->as('v'))
        ->group_by('customer_id');
}, join => $by_customer);
```

### A nested domain that has a predicate

`with_required_predicate` replaces the predicate, so pass the old one too. Without
it the nested query reads the rows that the old one hid. An engine with the tenant,
as in the section before this one, keeps it as well.

```perl
# before
my $large = $orders->with_required_predicate(Selecto::Expression->gt('total', 5));
my $query = $engine->query->with_cte('t', $large, $sums, join => $by_customer);
# after
my $large  = $orders->with_required_predicate(Selecto::Expression->gt('total', 5));
my $large7 = $large->with_required_predicate(Selecto::Expression->all(
    $large->required_predicate, Selecto::Expression->eq('tenant_id', $tenant)));
my $query = $engine->query->with_cte('t', $large7, $sums, join => $by_customer);
```

### with_recursive_cte

```perl
# before
my $query = $engine->query->with_recursive_cte('t', $orders, $roots, $children,
    join => $by_customer, recursive_join => $parent, max_depth => 5);
# after
my $query = $engine->query->with_recursive_cte('t', $orders7, $roots, $children,
    join => $by_customer, recursive_join => $parent, max_depth => 5);
```

### subquery_join

```perl
# before
my $query = $engine->query->subquery_join('t', $orders, $sums, on => $same_customer);
# after
my $query = $engine->query->subquery_join('t', $orders7, $sums, on => $same_customer);
```

### lateral_join

```perl
# before
my $query = $engine->query->lateral_join('t', $orders, $sum,
    correlations => {customer_id => 'id'});
# after
my $query = $engine->query->lateral_join('t', $orders7, $sum,
    correlations => {customer_id => 'id'});
```

### The engine's own domain

A callback is given the engine, so its query has the tenant.

```perl
# before
my $query = $engine->query->with_cte('t', $engine->domain,
    Selecto::Query->new->select('id', 'v'), join => $by_id);
# after
my $query = $engine->query->with_cte('t',
    sub { shift->query->select('id', 'v') }, join => $by_id);
```

### A CTE inside a CTE

Each level names the tenant, also below a nested domain without a tenant field.

```perl
# before
my $inner = Selecto::Query->new->select('id', 't.v')
    ->with_cte('t', $orders, $sums, join => $by_customer);
my $query = $engine->query->with_cte('t', $engine->domain, $inner,
    columns => ['id', 'v'], join => $by_id);
# after
my $query = $engine->query->with_cte('t', sub {
    shift->query->select('id', 't.v')
        ->with_cte('t', $orders7, $sums, join => $by_customer);
}, columns => ['id', 'v'], join => $by_id);
```

### A query built without an engine

`Selecto::Query->new` given to an engine with a tenant takes the engine's
tenant for itself, not for the queries nested in it.

```perl
# before
my $query = Selecto::Query->new->with_cte('t', $orders, $sums, join => $by_customer);
# after
my $query = Selecto::Query->new->with_cte('t', $orders7, $sums, join => $by_customer);
```

### Another part of the statement has the tenant

The tenant of one nested query holds for the nested queries beside it, for the
other operands of a set operation, and for a tenant relation that the outer query
joins past a table without a tenant field. Before, it held only for what was
nested in it, so these returned the rows of every tenant. `$orders7` is limited to
tenant 7 and `$orders` is not; `$labels` declares no tenant field.

| Runs before, refused now | Write |
| --- | --- |
| `with_cte('a', $orders7, ...)` and `with_cte('b', $orders, ...)` in a query without a tenant, in either order; also `subquery_join`, `lateral_join`, `with_recursive_cte`, `compare_any` and `compare_all`, in any mix | `$orders7` in both |
| the same with `$orders8` as the second (`mixed_tenant_scopes`) | two queries, one for each tenant |
| a nested query on `$labels` that itself nests `$orders7`, beside one on `$orders` | `$orders7` in both |
| a nested query on `$orders` that itself nests `$orders7`, in an outer query without a tenant | `$orders7` for the outer of the two |
| `$labels` with `$orders7` nested, `union`, `intersect` or `except` `$orders`, in either order, or an operand that nests `$orders` | `$orders7` in the other operand |
| `$labels` with `$orders7` nested, selecting or filtering `orders.total` through its own join, or `exists('orders', ...)` | the tenant for the whole query: `scope => {tenant => 7}` on the engine |

`$directory` is an engine without a tenant, on such a domain.

```perl
# before
my $query = $directory->query->with_cte('own', $orders7, $sums, join => $by_customer)
    ->with_cte('t', $orders, $sums, join => $by_customer);
# after
my $query = $directory->query->with_cte('own', $orders7, $sums, join => $by_customer)
    ->with_cte('t', $orders7, $sums, join => $by_customer);
```

A statement in which the host limits nothing to a tenant is refused as well
([a read needs a tenant](#a-read-needs-a-tenant)), unless it reads a report over all
tenants or shared tables only. Where the outer query has the tenant nothing changes. To
find affected code, look for queries on an engine without a tenant that have two or more
nested queries or operands, or one of them and a joined tenant relation.

A declared member beside a nested query of tenant 7 is limited to tenant 7. It
returned the rows of every tenant.

### A root without a tenant field

A shared table read by an engine with a tenant counts as limited too.

```perl
# before
my $query = $regions->query->with_cte('t', $orders, $sums, join => $by_customer);
# after
my $query = $regions->query->with_cte('t', $orders7, $sums, join => $by_customer);
```

If that engine's tenant comes from `require_tenant_filter` or a read context
instead of `with_tenant`, also declare the `tenant_field` of its domain:
which column names the tenant is never guessed.

### A nested query in a set operand

```perl
# before
my $query = $engine->query->with_cte('t', $orders, $sums, join => $by_customer)
    ->select('id', 't.v')->union($none);
# after
my $query = $engine->query->with_cte('t', $orders7, $sums, join => $by_customer)
    ->select('id', 't.v')->union($none);
```

### retarget, then subquery_join

```perl
# before
my $query = $engine->query->retarget('orders')->subquery_join('t', $orders, $sums,
    on => $customer_of_order);
# after
my $query = $engine->query->retarget('orders')->subquery_join('t', $orders7, $sums,
    on => $customer_of_order);
```

### The tenant in a plain where

A `where` is an ordinary filter that any code building the query can add or
leave out, so it does not count. Keep it or drop it, and bind the domain.

```perl
# before
my $query = $engine->query->with_cte('t', $orders,
    $sums->where(Selecto::Expression->eq('tenant_id', 7)), join => $by_customer);
# after
my $query = $engine->query->with_cte('t', $orders7, $sums, join => $by_customer);
```

### A nested query on more than the tenant

A nested domain limited to several tenants used to be narrowed to the outer
one. It is now `mixed_tenant_scopes`.

```perl
# before
my $several = $orders->with_required_predicate(
    Selecto::Expression->in('tenant_id', [7, 8]));
my $query = $engine->query->with_cte('t', $several, $sums, join => $by_customer);
# after
my $query = $engine->query->with_cte('t', $orders7, $sums, join => $by_customer);
```

### A limit that is not eq or in

Where queries are nested, and where a query reaches a tenant-scoped relation
past a table without a tenant field, both limits must be lists of tenants: `eq`
or `in` on the tenant field, with any conditions on other fields. A range, `<>`,
`NOT`, an `OR` or a test for NULL on the tenant field is refused with
`missing_tenant_scope`, on the outer query as well as the nested one, unless the
`eq` and `in` conditions on the field, the engine's tenant included, leave one
tenant: `tenant_id = 7 AND tenant_id IS NOT NULL` is tenant 7. Limits that leave
none are refused too.

Other reads with such a limit run as before. They nest no query on a
tenant-scoped domain and reach a tenant-scoped relation, if any, by an
association that pairs the tenant fields. Some writes are refused: see
[writes under a limit that names no tenant](#writes-under-a-limit-that-names-no-tenant).

```perl
# before
my $bounded = $orders->with_required_predicate(
    Selecto::Expression->between('tenant_id', 7, 7));
my $query = $engine->query->with_cte('t', $bounded, $sums, join => $by_customer);
# after
my $bounded = $orders->with_required_predicate(
    Selecto::Expression->eq('tenant_id', 7));
my $query = $engine->query->with_cte('t', $bounded, $sums, join => $by_customer);
```

A domain with a `tenant_field` and another `writes.scope.tenant` field is limited
on both wherever the outer query is. The columns pair by those roles, not by
their names. Values may be spelled in any way that the column's type makes equal
(`7` and `'07'` on an integer). See
[nested queries and tenants](query-features.md#nested-queries-and-tenants).

## Unsafe domains do not load

Breaking in 0.6.0. A join from a table that all tenants share to a table with a tenant shows the rows
of one tenant to another. A domain with such a join, or with one of the gaps below, does not load. This
holds for `Selecto::Domain->parse`, `new` and `compose`, for JSON and Perl data, with `strict => 0`
too, and also where no `joins` entry uses the association. There is no option that turns it off.

A table is a tenant's if it declares `tenant_field`. A domain that names no tenant anywhere loads as
before, but for the last case. Joins from a tenant's table to shared tables are as before, and so is
`retarget` from `orders` to the shared `products`.

To find the domains before you update, follow [check your domains](check-your-domains.md): run `selecto-domain check --tenant-paths` of this version on
each document, or `Selecto::Domain->check($contract)` on Perl data. They name every place and load
nothing. The error on load has the same: `code`, a message with the path and the fix, and all places in
`details->{errors}`. A `Selecto::Domain::Registry` answers `invalid_registered_domain`, with the code
in `details->{reason}`.

[Domains that no longer load](unsafe-domains.md) lists every case with its code and its cure, for JSON
documents and for every language that Selecto has. Below are the same rules for Perl data.

The examples change `$shop`, a domain of orders that joins the shared products:

```perl
sub table {
    my ($name, $columns, %more) = @_;
    return {source_table => $name, primary_key => 'id', fields => $columns, associations => {},
        columns => {map { ($_ => {type => 'integer'}) } @$columns}, %more};
}
my @order = qw(id tenant_id product_id parent_id account_id);
my $shop = {
    schema_version => 1, name => 'Shop', joins => {},
    source => table(orders => \@order, tenant_field => 'tenant_id', associations => {
        product => {queryable => 'product', owner_key => 'product_id', related_key => 'id'}}),
    schemas => {
        product => table(products => ['id']),
        order   => table(orders => \@order, tenant_field => 'tenant_id'),
        item    => table(items => [qw(id tenant_id)], tenant_field => 'tenant_id'),
        line    => table(lines => [qw(id order_id item_id)], associations => {
            item => {queryable => 'item', owner_key => 'item_id', related_key => 'id'}}),
    },
};
```

### A shared table leads to a tenant's table

Read it the other way round: start the domain on the tenant's table. A list of all products is a domain
of its own, which joins shared tables only. If the first table has a tenant column that the domain does
not name, declare it. The same holds for the `source` of a CTE, lateral or subquery in `query_members`.

```perl
# before: shared_to_tenant
$shop->{schemas}{product}{associations}{orders} =
    {queryable => 'order', owner_key => 'id', related_key => 'product_id', cardinality => 'many'};
# after
delete $shop->{schemas}{product}{associations}{orders};    # orders.product is still there
```

### Rows that belong to a tenant's row

Order lines without a tenant column look shared. Say that they belong to their order. A domain that
starts on such lines cannot say it, and does not load if they lead to a tenant's table: start on the
orders.

```perl
# before: shared_to_tenant
$shop->{source}{associations}{lines} =
    {queryable => 'line', owner_key => 'id', related_key => 'order_id', cardinality => 'many'};
# after
$shop->{source}{associations}{lines}{ownership} = 'owned';
```

### A join table that nothing describes

Add a schema for the table, with its `tenant_field` if it has one. Between two tenants' tables the
code is `shared_to_tenant`, and such a join table is also refused if it has no tenant column, unless
its rows belong to the first of them.

```perl
# before: foreign_key_tenant_scope_undeclared
$shop->{source}{associations}{products} = {queryable => 'product', owner_key => 'id', related_key => 'id',
    cardinality => 'many', through => {table => 'order_products', owner_key => 'order_id', related_key => 'product_id'}};
# after
$shop->{schemas}{order_product} =
    table(order_products => [qw(id tenant_id order_id product_id)], tenant_field => 'tenant_id');
```

`Selecto::Domain->new` has no schemas. There, an association of its own to the join table describes it:
`order_products => {table => 'order_products', target_tenant_field => 'tenant_id', ...}`.

### Two definitions of one table

All of them name the same tenant column, those in nested domains too. Names that differ only by case
are one table. A self join is the usual case.

```perl
# before: invalid_tenant_field
$shop->{schemas}{parent} = table(orders => \@order);
$shop->{source}{associations}{parent} = {queryable => 'parent', owner_key => 'parent_id', related_key => 'id'};
# after
$shop->{schemas}{parent}{tenant_field} = 'tenant_id';
```

### A tenant column that only a foreign key names

The table declares it.

```perl
# before: invalid_tenant_field
$shop->{writes}{constraints}{foreign_keys}{account_id} =
    {source => 'input', references => {relation => 'accounts', field => 'id', tenant_field => 'tenant_id'}};
# after
$shop->{schemas}{account} = table(accounts => [qw(id tenant_id)], tenant_field => 'tenant_id');
```

### A write relationship that does not say whose rows it writes

Say `owned` (or `composition`) for rows that belong to the parent, `join_only` for the rows of a join
table, `shared_reference` for rows that others use, which it does not write. Any other word is refused.
An association to the same table that says `owned` is enough.

```perl
# before: invalid_relationship_ownership
$shop->{writes}{relationships}{lines} = {writable => 1, parent_key => 'id', child_key => 'order_id',
    allowed_ops => ['insert'], domain => {schema_version => 1, name => 'Lines', schemas => {}, joins => {},
        source => table(lines => [qw(id order_id item_id)])}};
# after
$shop->{writes}{relationships}{lines}{ownership} = 'owned';
```

### Ownership that cannot hold

A shared table owns nothing in a domain with a tenant. Neither may one table be owned on one path and
shared on another: then say `owned` on both, or on neither. Rows that a join table leads to do
not belong to the parent either: say `shared_reference` for them.

```perl
# before: invalid_relationship_ownership
$shop->{schemas}{price} = table(prices => [qw(id product_id)]);
$shop->{schemas}{product}{associations}{prices} = {queryable => 'price', owner_key => 'id',
    related_key => 'product_id', cardinality => 'many', ownership => 'owned'};
# after
delete $shop->{schemas}{product}{associations}{prices}{ownership};
```

### A link that is no join table

`join_only` inserts and deletes rows of its table. On a table that all tenants share, or by the primary
key of the child, that would be the shared row itself. Describe the join table as the child.

```perl
# before: invalid_relationship_ownership
$shop->{writes}{relationships}{products} = {ownership => 'join_only', writable => 1, parent_key => 'id',
    child_key => 'order_id', allowed_ops => [qw(insert delete)], domain => {schema_version => 1,
        name => 'Products', schemas => {}, joins => {}, source => table(products => [qw(id order_id)]),
        writes => {scope => {shared => JSON::PP::true}}}};
# after
$shop->{writes}{relationships}{products}{domain} = {schema_version => 1, name => 'Links', schemas => {},
    joins => {}, source => table(order_products => [qw(id tenant_id order_id product_id)], tenant_field => 'tenant_id')};
```

### Two write scopes

Keep `writes.scope`. This holds in a domain without a tenant too, and if both say the same.

```perl
# before: conflicting_write_scope
$shop->{writes}{scope}  = {tenant => {field => 'tenant_id'}};
$shop->{writes}{scopes} = {tenant => {field => 'tenant_id'}};
# after
delete $shop->{writes}{scopes};
```

In version 2 the same holds for `tenant` beside a tenant in `writes.scopes`: keep `tenant`.

### A tenant column that the table does not list

A `tenant_field` is in the `fields` and `columns` of its table, also of a table that only a `through`
names. Before, a query failed when it needed the column.

```perl
# before: invalid_tenant_field
$shop->{schemas}{tag} = table(tags => ['id'], tenant_field => 'tenant_id');
# after
$shop->{schemas}{tag} = table(tags => [qw(id tenant_id)], tenant_field => 'tenant_id');
```

If an association leads to the table, the code is `foreign_key_tenant_scope_undeclared`, at the association.

### Keys of the write settings that nothing reads

A misspelt limit limits nothing, so a key of `writes` that no runtime knows is refused, with
`strict => 0` and in a domain without a tenant too. A key of your own begins with `x-`. A key that only
Selecto for another language reads is allowed, and the check warns about it.

```perl
# before: unknown_domain_key
$shop->{writes}{operations}{update} = {enabled => 1, filter_required => 1};
# after
$shop->{writes}{operations}{update} = {enabled => 1, require_filter => 1};
```

### Odd counts

`expected_cardinality` of an operation is `'many'`, `['exactly', 1]`, `['at_most', 2]`, `['at_least', 1]`
or `['between', 1, 3]`, with whole numbers up to 999999999. Anything else, `undef` included, is refused
in a domain without a tenant too. In JSON text the numbers are numbers, not `"2"`, and `bulk` is `true`
or `false`. In Perl data `'2'`, `1` and `0` are fine.

```perl
# before: invalid_expected_cardinality
$shop->{writes}{operations}{delete} = {enabled => 1, expected_cardinality => undef};
# after
$shop->{writes}{operations}{delete} = {enabled => 1, expected_cardinality => ['exactly', 1]};
```

### Row bounds that cannot be read

`min_items` and `max_items` of a relationship, beside its `write` or in it, are whole numbers from 0 to
999999999. `max_rows` beside `write` and `max_mutations` in it start at 1. Anything else, `undef`
included, is a limit that nobody can tell, and is refused in a domain without a tenant too. Leave the
key out where there is no limit.

```perl
# before: invalid_relationship_bounds
$shop->{writes}{relationships}{lines} = {ownership => 'owned', max_rows => undef};
# after
$shop->{writes}{relationships}{lines} = {ownership => 'owned'};
```

### Tenant columns that the host adds

`with_tenant_field` comes after loading, so it cannot make an unsafe domain load. Declare the
`tenant_field` in the domain if one of its other tables declares one. On a domain that names none, it is
checked with the column that it adds, and throws the errors above.

## Join tables keep to the tenant

Breaking in 0.6.0. An association may run through a join table, as `buyers` to `products` through
`orders`. If a schema of the domain declares a `tenant_field` for that table, the tenant of the engine
limits it now like any joined relation:

```perl
# products => {..., through => {table => 'orders', owner_key => 'buyer_id', related_key => 'product_id'}}
# schemas => {orders => {source_table => 'orders', tenant_field => 'tenant_id', ...}, ...}
my $engine = Selecto::Engine->new(domain => $buyers, adapter => $adapter, scope => {tenant => 7});
$engine->all($engine->query->select('id', 'products.name'));
# before: the products of every order;  after: the products of the orders of tenant 7
```

- This holds in every clause: selected fields, filters, `exists` and its negation, order, groups,
  aggregates, collections, computed columns, retargets and nested queries. So `not exists` finds more
  rows, and counts and sums are smaller.
- If the rows on either side have a tenant, the join table has to have the same one, also under a
  limit to several tenants, `in (7, 8)`, and without any limit. In a report over all tenants, a row
  of `order_labels` with the tenant 8 and an order of tenant 7 gave that order a label before. Now it
  gives none: a left join keeps the order with `NULL`, and `not exists` finds it.
- A limit that names no tenant, `status = 'open'` on a domain without a `tenant_field`, cannot limit
  the join table. Such a read is refused with `missing_tenant_scope`, as one that joins `orders`
  itself is. Give the engine the tenant.
- An engine without any limit sends the same SQL as before where the rows on both sides have no
  tenant.
- A join table that no schema declares is refused on load in a domain with a tenant
  ([unsafe domains](#unsafe-domains-do-not-load)). Add a schema with its `tenant_field`. The schema may write the table as `public.orders`, and
  [other names of it](tenant-scope.md#names-of-a-table) count as well.

This lists the associations of a domain's root that change:

```perl
my $contract = $domain->contract;
my $bare = sub { lc($_[0] =~ s/.*\.//r =~ s/["`]//gr) };    # public.orders is orders
my %tenant = map { ($bare->($_->{source_table}) => 1) } grep { defined $_->{tenant_field} } values %{$contract->{schemas}};
my $edges = $contract->{source}{associations};
print "$_\n" for grep { $edges->{$_}{through} && $tenant{$bare->($edges->{$_}{through}{table})} } sort keys %$edges;
```

The same names count for the mark `writes.scope.shared`, for the tenant of a referenced table, and
for a choice source over fields that a schema withholds. A domain that marks `rates` as shared and
declares a tenant column for `app.rates` loaded before and is `invalid_domain` now. A foreign key to
`people` is held to the tenant that a schema of `public.people` declares; before, one with a value
from the write context accepted the row of another tenant.

## The table declares its tenant column

Breaking in 0.6.0. A domain that names a tenant column in its settings for writes, but not in the
definition of the table, does not load. It is refused with `invalid_tenant_field`. Before, that column
limited writes alone, and an engine of tenant 7 read the rows of every tenant:

```perl
my $notes = {
    schema_version => 1, name => 'Notes', schemas => {}, joins => {},
    source => {source_table => 'notes', primary_key => 'id', fields => [qw(id shop_id)],
        columns => {id => {type => 'integer'}, shop_id => {type => 'integer'}}, associations => {}},
    writes => {scope => {tenant => {field => 'shop_id'}}},
};
Selecto::Domain->parse($notes);
# before: loads, and its reads return the notes of every shop
# after:  writes.scope.tenant.field names the tenant column shop_id, which the domain does not
#         declare for the table. Add "tenant_field": "shop_id" to source

$notes->{source}{tenant_field} = 'shop_id';
Selecto::Domain->parse($notes);    # loads; the tenant of the engine limits reads and writes
```

| What names the column | Where the domain needs `"tenant_field"` |
| --- | --- |
| `writes.scope.tenant` | `source`, and every schema over the same table |
| `writes.relationships.lines.tenant_field` | `source` of the domain of `lines`, and every schema over its table |
| `source.tenant_field` or `writes.scope.tenant` in the domain of `lines` | the same |

- All of this holds at any depth, for every way to load a domain, and with `strict => 0`.
- A schema of the table that declares another column, or does not list the one that is named, is
  refused as well. If a join table (`through`) is such a table, it needs a schema.
- A setting for a table that nothing in the domain describes is refused. Add the domain of the
  relationship, or remove the setting.
- The message names every line to add. `Selecto::Domain->check($document)` reports the same without
  loading the domain.
- After the line is added, an engine with a tenant reads the rows of that tenant only. A public route on
  an engine without one answers `missing_tenant_scope` (403), and so does
  [a read of host code](#a-read-needs-a-tenant).

A `source` that has a `tenant_field` may name a second column of its table in its own
`writes.scope.tenant`, a site for example. Such a domain loads as before: reads go by the
`tenant_field` alone, and writes keep to both. This holds for the root and for the domain of a
relationship, such as lines with a tenant and a site. Every schema over the same table declares the
same `tenant_field`; it need not list the second column. Over the table of the root, a schema that
declares the second column instead still loads, but do not rely on it: the two disagree.

To find the domains that change, call `check` of this version on each document. It loads nothing and
names the lines to add.

## Fields that a caller may not select

Breaking in 0.6.0. A column with `selectable: false` could be read through the query and resource
routes; the flag held in the Explorer only. It is refused there with `invalid_field` (422) now, in
`select`, in a projection or view of the query library, and in the `fields` of a resource.
Aggregates of such a column (`count`, `min`, `max`, `sum`, `avg`) stay allowed, as in the Explorer:

```perl
columns => {pay => {type => 'integer', selectable => JSON::PP::false}}
{select => ['id', 'pay']}
# before: the values of pay;  after: invalid_field
```

The filters of a public write ignored `filterable: false`, so a caller could probe the values of
such a column with the count of affected rows. They are refused in the same way. If callers are to
use the column, remove the flag. Host code that reads and writes through the engine is not affected.

## Column settings that public reads ignored

Breaking in 0.6.0. The query routes, the Explorer and the SPA routes did not read four settings of a
column. They do now, and so do the filters of a public write (`comparators`):

| Column | Request | Before | Now |
| --- | --- | --- | --- |
| `detail_selectable: false` | `select: ["pay"]` | the values | `invalid_field` |
| `aggregatable: false` | the `max` of `pay` | the value | `invalid_field` |
| `aggregate_functions: ["avg"]` | the `max` of `pay` | the value | `invalid_field` |
| `comparators: ["eq"]` | `pay` greater than 100 | the rows | `invalid_field`; `invalid_query` in the Explorer |

If callers are to have the answer, remove the setting or add the name to the list. A column without
the settings, and host code, are as before. Also:

- The Explorer refuses a column with `selectable: false` with `invalid_field`; it was `invalid_query`.
- A handler made with `explorer_extensions` refuses to select such a column too.
- An SPA descriptor cannot offer more than the column permits.

See [Limits of a column](http-api.md#limits-of-a-column).

## `require_filter` asks the caller

Breaking in 0.6.0. An update or delete with `require_filter: true` passed without a filter if there was
a tenant, a required filter of the domain or a scope of the host, and changed every row within them:

```perl
$engine->execute_write(Selecto::Write::Command->new(
    operation => 'delete', relation => 'orders', assignments => {}));
# before: every order of the tenant is deleted;  after: missing_predicate
```

Add a filter to the command or to the query that guards it. If a write of all rows is meant, leave
`require_filter` out of the domain. The cleanup of an owned set is as before.

## A recursive member has one tenant

Breaking in 0.6.0. This concerns a domain in which the host names no tenant for the root, such as a
report over all tenants. A declared recursive member (`query_members.ctes`, `kind: recursive`) that limits only
its `base` or only its `step` to a tenant, or each to another, is refused with `missing_tenant_scope` if
the engine has no tenant. Both put their rows in one answer, which had rows of every tenant:

```perl
base => {select => ['id'], filter => ['eq', 'tenant_id', 7]},
step => {select => ['id']},   # before: children of other tenants too;  after: refused
```

Write the same condition in both, or in neither and give the engine the tenant. With a tenant on the
engine, which limits both, nothing changes.

## Limits of public reads and of extensions

Breaking in 0.6.0.

| Database | Request | Before | Now |
| --- | --- | --- | --- |
| SQLite | `text_rank` in a domain with a `tenant_field`, selected or in the order; a lookup with `rank` | an answer that depended on the rows of other tenants | `unsupported_feature` |
| MySQL, MariaDB | a read of the API, Explorer, SPA, a canned page or a lookup that takes six seconds | the rows | `query_timeout`, HTTP 504 |
| the same | one that a `max_execution_time` or `max_statement_time` of the session ends | `query_error`, HTTP 500 | `query_timeout`, HTTP 504 |
| DuckDB | a statement that needs an extension that is not installed | DuckDB downloaded it | the error of DuckDB |
| DuckDB | any statement, if `lock_configuration` is on and downloads are too | the answer | `invalid_connection` |

A text search in a domain with a tenant is ordered by a column instead. The rest is for the host to set:

```perl
Selecto->adapter(mysql  => (dbh => $dbh, public_read_timeout_ms => 20_000));   # 0: no limit
Selecto->adapter(duckdb => (dbh => $dbh, extension_downloads => 1));
```

A public read is one of an engine that `assert_tenant_boundary(access => 'read')` returned. The host's own
reads have no limit. The setting of DuckDB is that of the whole database, so it holds for the host's
other connections to it too. To install an extension once: `$dbh->do('INSTALL icu')`.

## Days with two midnights

In 0.6.0 a day starts at the first midnight where a clock change repeats it, as in Havana on 2 November
2025. `hours_between`, `fractional_days_between` and a date beside an instant took the second on
PostgreSQL and DuckDB:

| Zone `America/Havana` | Before | Now |
| --- | --- | --- |
| hours from 1 to 2 November 2025 | 25 | 24 |
| hours from 2 to 3 November 2025 | 24 | 25 |
| `created_at >= '2025-11-02'` | from 05:00Z | from 04:00Z |

Only zones that change the clock at midnight are affected. A time of day, `2025-11-02 00:00:00`, is
read as before, and so is `date_trunc`, which the database computes.

## Elapsed time in another zone on MySQL and MariaDB

Breaking in 0.6.0. `hours_between` and `fractional_days_between`, and a `temporal_delta` with the unit
`hour` or `fractional_day`, from or to a `date` or a `naive_datetime` are refused with
`unsupported_feature` if the query has a timezone other than UTC. The zone was ignored:

| `use_timezone('America/Denver')`, 8 to 9 March 2026 | Before | Now |
| --- | --- | --- |
| hours between the two dates | 24, although the day had 23 | refused |
| hours between two `utc_datetime` values | the time that passed | as before |
| `days_between` of two dates | 1 | as before |

Leave out the timezone or use `UTC`, compare instants, or count the hours in Perl.

## Writes under a limit that names no tenant

Breaking in 0.6.0, for a domain with a `tenant_field` (or a
`writes.scope.tenant` field) whose tenant comes only from its required
predicate. Where the `eq` and `in` conditions on the field leave one tenant,
nothing changes. Under any other limit, such as `tenant_id = 7 OR public = 1`,
these writes used to reach rows of other tenants and are refused before any SQL
is sent:

| Write | Limit on the tenant field | Error |
| --- | --- | --- |
| insert, update or delete of a graph child that has the field, also with a new root | one condition names another field too: `tenant_id = 7 OR public = 1` | `missing_tenant_scope` |
| the same for an owned set | the same | `missing_tenant_scope` |
| a graph child for a tenant outside the limit | a range (`>`, `>=`, `<`, `<=`), `<>`, `NOT`, an `OR`, a test for NULL | an error, by the limit it breaks |
| insert of a graph child without its tenant field | the same | `missing_tenant_scope` |
| insert or move of a graph child to no tenant, NULL | `tenant_id = 7 OR tenant_id IS NULL` | an error, by the limit it breaks |
| a reference to a tenant-scoped relation, declared as a to-one association | any of these | `missing_tenant_scope` |
| a reference by an association to a relation that declares no `tenant_field` | any of these | `invalid_domain` |

The fix is the same for all but two: give the engine the tenant. It then also
leaves out the rows of other tenants that the predicate admits, in reads too.
Write a child without a tenant through a domain without that limit. For the last,
declare the `tenant_field` of the relation as well.

```perl
my $mine_or_public = Selecto::Expression->any(
    Selecto::Expression->eq('tenant_id', 7), Selecto::Expression->eq('public', 1));
# before
my $engine = Selecto::Engine->new(adapter => $adapter,
    domain => $tickets->with_required_predicate($mine_or_public));
# after
my $engine = Selecto::Engine->new(adapter => $adapter,
    domain => $tickets->with_required_predicate($mine_or_public),
    scope => {tenant => 7});
```

A domain with two tenant columns, limited on the second in such a way, needs `eq`
on that one in its predicate: the engine's tenant is the first.

`between` is not one of these limits. No write was accepted under it before, of the
root or of a child, and none is now, with the engine's tenant or without. Write the
tenants as `eq` or `in`.

On an integer field, `in ('07', 9)` placed before `eq 7` refuses the insert of a
child of tenant 7 with `tenant_mismatch`: the tenant is taken as the first list
spells it. Write it as the rows have it, 7.

Updates, inserts and upserts of the root alone were held to the whole limit
before, and are unchanged unless they set a reference.

## A required tenant holds for writes

Breaking in 0.6.0. On a domain with `tenant_required` (or `require_tenant`), a write without
a tenant is refused with `missing_tenant_scope`. Before, only its reads were refused: an
update, a delete, an insert and an owned set ran on the rows of every tenant, unless the
domain declares `writes.scope.tenant`.

A write has a tenant as a read has one:

- the engine has it, and the domain declares its column as `tenant_field`
- a limit of the host names one with `eq`: `with_required_predicate`, `required_filters` in
  the domain or the `write_context`, or the `scope_predicate` of the command

The filter of the command does not count, even if it names the tenant: it is the caller's.
A limit to several tenants with `in` does not count either, as for reads. A child in a write
graph whose own domain has `tenant_required` takes the limits of the nodes above it.

This stops imports, repairs and jobs that write such a domain from an engine without a
tenant. Each of these works in earlier versions too, so change the code before you update:

- build one engine for each tenant, `scope => { tenant => $tenant }`, and write with it
- limit the command: `$command->with_scope_predicate(Selecto::Expression->eq('tenant_id', 8))`
- for work over all tenants at once, use a domain without `tenant_required`

To find the code, search for domains with `tenant_required` or `require_tenant`, and for the
engines built on them without `scope`.

## Tenants in another spelling on SQLite

In 0.6.0 a row whose tenant or site is stored as `ACME` or `acme ` in a `NOCASE`
or `RTRIM` column is no longer read or written by tenant `acme`: you notice if
your rows spell one tenant in several ways. If a spelling found here is the same
tenant, and no other one, rewrite its rows once, outside Selecto. Repeat both
statements for every table that has the tenant, child tables included, and for
the site column. In the `UPDATE`, replace `ACME` with the spelling found; on an
`RTRIM` column that is `acme` with its trailing spaces.

```sql
SELECT tenant_id, COUNT(*) FROM items
 WHERE tenant_id = 'acme' AND CAST(tenant_id AS BLOB) <> CAST('acme' AS BLOB)
 GROUP BY CAST(tenant_id AS BLOB);
UPDATE items SET tenant_id = 'acme' WHERE CAST(tenant_id AS BLOB) = CAST('ACME' AS BLOB);
```

Where both spellings hold a row with the same unique key, the `UPDATE` fails with
`UNIQUE constraint failed` and changes nothing: merge those rows by hand, then run
it again.

## Children of a write graph follow the root's tenant

Breaking in 0.6.0. Where the host limits the root of a write graph to a tenant, its
children, grandchildren and owned sets are limited to it too, wherever the host says
so: the tenant of the engine, the required predicate of the domain, the
`scope_predicate` of the root's command, or the limits of the engine whose query
guards that command. Only a required predicate and the engine's tenant counted
before, and only where root and child gave the column one name.

You are affected if a domain has writable `relationships`, its children do not
declare `writes.scope.tenant`, and one of these holds:

| The domains | Before | Now |
| --- | --- | --- |
| root and child declare `tenant_id`; the tenant is only in `with_scope_predicate` on the root's command | children of every tenant were reached | limited |
| the root declares `org`, the child `tenant_id`, and the child has no column `org` | the same, also with the engine's tenant | the child's `tenant_id` holds the tenant of `org` |
| the root has `tenant_id` but declares no `tenant_field`, or another one; the child declares `tenant_id`; the host limits `tenant_id` | the same | `missing_tenant_scope`: declare `tenant_field => 'tenant_id'` on the root |
| root and child declare `tenant_id`; the limit of the command or guard is an `or` of it with another field, as `tenant_id = 8 or total > 5` | children of every tenant were reached | `missing_tenant_scope` for every write of a child, the tenant's own rows too: limit the graph to the tenant alone |
| the root declares no `tenant_field`, the child does; the guarding query came from an engine with a tenant that the engine of the write does not have | the same | `missing_tenant_scope`: declare the `tenant_field` of the root |

Until you can update, run these graphs on an engine that has the tenant
(`scope => { tenant => 8 }`), and look at each nested domain. What to do depends on
whether the child's table has the column that the root declares, here `tenant_id`:

| The nested domain | Until you update |
| --- | --- |
| has `tenant_id`, and declares it as its `tenant_field` or declares none | nothing more; `writes.scope.tenant` on `tenant_id` is safe, and needs the `tenant_field` in this version |
| has `tenant_id`, but its `tenant_field` is another column, `site_id` | nothing more. **Do not add `writes.scope.tenant`**, on either column |
| has no `tenant_id`; its own `tenant_field`, `site_id`, holds the tenant | add `writes.scope.tenant` on `site_id`, its own `tenant_field` |

```perl
# only in a child without the root's column, for an engine with the tenant
writes => { scope => { tenant => { field => 'site_id' } }, ... }
```

In the second row `writes.scope.tenant` makes things worse in earlier versions: on
`tenant_id` the updates and deletes of the child reach every tenant, and an
empty owned set deletes every tenant's rows below that parent. On `site_id` the number
of the tenant is taken for a site, in this version too. If you have added it there,
remove it. To find the domains to remove it from, look for nested domains that have the
root's column, here `tenant_id`, and in which `source.tenant_field` or the `field` of
`writes.scope.tenant` names another one. Keep it in the domains of the third row.

With `writes.scope.tenant` an engine without a tenant can no longer write the child: each
write is refused with `missing_tenant_scope`. If your engine cannot have the tenant, leave
it out and give the nested domain a required filter instead. This limits the updates,
deletes and owned sets of the child in each of the three cases, but needs a domain for
each tenant:

```perl
required_filters => [['tenant_id', 8]]   # of the child; its own column
```

It does not stop a move: in a child of the second row, with an engine without a tenant, an
update can still set `tenant_id` from 8 to 7. Leave `tenant_id` out of the fields that the
nested domain lets an update write.

The third row of the first table runs where the child is held to tenants that are seen to lie within the
host's limit: both name their values with `eq` or `in`. A root that declares
`site_id`, limited to `site_id = 7` and `tenant_id in (7, 8)`, runs; with
`site_id in (7, 8)` and `tenant_id = 8` it is refused. A limit such as
`tenant_id <> 7` is refused there even if the engine has tenant 8: only `eq` and `in`
show that 8 lies within it.

A condition that names no tenant of the root or the child, such as
`status = 'open'`, limits no children, and without any limit a graph still reaches
all of them.

The column that decides is the child's column with the name of the root's
`tenant_field`. Only a child without one is limited on its own `tenant_field`. So
where the root declares `site_id` and the child declares `tenant_id` but also has a
`site_id`, a graph for site 1 reaches every line with `site_id` 1, whatever its
`tenant_id` is. If its `tenant_id` must hold too, put it in the `scope_predicate` of
the child's command. An owned set has no command for the rows it removes: do not use
one on such a child.

Find children whose tenant is not their parent's. Each was stored or changed by a
write that reached too far, or means something else:

```sql
SELECT l.id, l.tenant_id, o.tenant_id AS order_tenant
  FROM order_lines l JOIN orders o ON o.id = l.order_id
 WHERE l.tenant_id <> o.tenant_id OR l.tenant_id IS NULL;
```

Rows that an owned set deleted can only be found in an audit trail or a backup.

If `org` and `tenant_id` are different notions, so that a child of org 3 may belong
to tenant 8, the graph now fails with `cardinality_mismatch`, or with
`tenant_mismatch` where it stores the value, and an owned set leaves those rows.
Leave the `tenant_field` out of the child's domain in that relationship, and limit
the child in the `scope_predicate` of its own command.

## The nested rows of a stored row have its tenant

Breaking in 0.6.0, for a host that writes nested rows without an engine tenant. The children
of a stored row are those of that row's own tenant, whatever the host's limit allows. Two
tenants may use one id, so the key of the parent does not say whose child a row is. With
order 1 of tenant 7, order 1 of tenant 8 and `tenant_id in (7, 8)` as the host's limit, or
with none, a write below tenant 7's order did this:

| Write | Before | Now |
| --- | --- | --- |
| an owned set with `delete_missing` | also deleted tenant 8's lines of order 1 | deletes tenant 7's lines |
| a line of tenant 8 is changed or deleted | done | `cardinality_mismatch` or `ambiguous_candidate_identity` |
| a new, saved or moved line that names tenant 8 | stored | `tenant_mismatch` |
| a new line that names no tenant, without a limit to one | stored with null or the default of the column | `missing_tenant_scope` |
| `max_items`, `unique_by` and other rules of the collection | also counted tenant 8's lines | count tenant 7's lines |
| the row of the order has no tenant | done | `missing_tenant_scope` |
| both tables declare tenants, but no column of the two pairs | also changed or deleted tenant 8's lines | `invalid_domain` |

With one tenant column on each side, the two may have different names. With two, each is held
by its own name. Where neither helps, for example `org` above `tenant_id` and `site_id`, name
one of the columns alike; only a tenant of the engine that holds both needs no name. A child table without a tenant column is held by the key of the parent only,
so that key must be unique by itself. An order can no longer move to another tenant in one
write with its lines: write the two tables one by one.

## Nested rows with two tenants

Breaking in 0.6.0. Orders declare `org` as their tenant. Their lines declare `site_id`, and
also have a column `org` that they do not declare. Below an order, a line was held to the
tenant on `org` only, although `site_id` is what its domain calls its tenant. Read alone, the
same line belonged to the tenant in `site_id`. Now it is held on `site_id`, whether the
engine, a required predicate, the scope of the command or the row of the order says the
tenant. Only a declared column says whose a row is: `org` is an ordinary column of the line.

| Write below an order of `org` 8 | Before | Now |
| --- | --- | --- |
| a line with `org` 8 and `site_id` 3 is changed or deleted | done | `cardinality_mismatch` |
| an owned set with `delete_missing` | deleted that line | leaves it |
| a new line with `org` 8 and `site_id` 3 | stored | `tenant_mismatch` |
| a new line that names only `org`, with an engine of tenant 8 | stored without a `site_id` | stored with `site_id` 8 |
| a line with `site_id` 8 and `org` 3 is changed or deleted | `cardinality_mismatch` | done |
| the same line, where only the stored order says the tenant | stored without a `site_id` | `missing_tenant_scope` |
| a line with `site_id` 8, where the host limits `site_id` to 8 | `missing_tenant_scope` | done |

If the column says something else, such as a place, do not declare it as the
`tenant_field`: write such lines through a domain that declares `org`. Nothing changes for
lines that declare `org`, or that have an `org` and declare no tenant. Reads are as before.

## Children that declare another tenant column

Breaking in 0.6.0. The tenant of the engine belongs to one column of the root, its
`tenant_field`.
Take an engine with tenant 8, and tables with a `tenant_id` and a `site_id`:

| The root declares | The child declares | Before | Now |
| --- | --- | --- | --- |
| `tenant_id` | `tenant_field` `site_id` and `writes.scope.tenant` `tenant_id` | updates and deletes reached every tenant, an empty owned set deleted all rows below the parent | held to `tenant_id` 8 |
| `tenant_id` | both, either way round, and the host limits `site_id` | that limit did not hold the child | held to both |
| `tenant_field` `tenant_id` and `writes.scope.tenant` `site_id` | only `site_id`, with no limit on it | updates, deletes and empty owned sets ran, on every row below the parent; inserts were refused | `missing_tenant_scope` |
| nothing | both | the child's `tenant_field` was held to 8, the other column not at all | `missing_tenant_scope`, unless the host limits the other column; then held to both |

**The last two rows stop correct writes too.** If no order of tenant 8 has a line of another
tenant, the third row did what you meant. So did the fourth if the child's `tenant_field`
is the column of the engine's tenant. Add the limit before you update: it works in earlier
versions too. Limit the column that the error names, here `site_id`, with `eq` or `in`, in
one of these places:

- `with_required_predicate` on the root's domain
- `required_filters` in the nested domain
- `required_filters` in the `write_context` of the engine

`in('site_id', [5, 6])` serves a tenant with several sites. A limit in the `scope_predicate`
of the root's command is enough for updates, deletes and owned sets in this version, but not
for inserts, and earlier versions do not hold the children to it.

The host limits a column with the required predicate of the root, the `scope_predicate`
of its command or a guarding query. Only conditions with `eq` or `in` count; any other on
such a column of the child, as `site_id <> 5` or an `or` with another field, is refused where
the root does not declare the column, also where it ran before. The same holds for
grandchildren. An insert into a
child with two columns still needs the second one from a required predicate or
`required_filters`, or it is refused with `missing_tenant_scope`.

A limit in the `scope_predicate` of a child's command, or from a query that guards it, now
also holds for what is below that child: its children and its owned sets. Before, with
`tenant_id = 8` on the command of an order only, a graph of customer, order and lines
reached the lines of every tenant below the order. The root has to declare the column that
the limit names, as for a limit on the root itself. A limit that joins the tenant to another
field by `or` refuses every write below that child, also those of its own tenant.
A limit on a column that neither the root nor the line declares as its `tenant_field` is
not taken for a tenant: it holds the order only, and the lines are neither limited nor
refused.

If a graph is refused now, choose one of these:

- declare the root's column in the child, as its `tenant_field`
- in the fourth row, declare the `tenant_field` on the root, so that the engine's tenant
  has its column
- limit the column that the error names, as above

To find the domains, compare `source.tenant_field` and the `field` of
`writes.scope.tenant` of each nested domain with those of its root, at every depth. To
find rows that a graph changed wrongly, use the statement in the section above: they are
below a parent of another tenant. Children that an owned set deleted can only be found in
an audit trail or a backup.

## Every write keeps the limits of its engine

Breaking in 0.6.0. Each of these writes lost a limit of the host. In the examples the engine
is made for tenant 7, by its `scope` or by a required predicate, and row 2 is tenant 8's.

### Operations in one run

`Selecto::Write::Multi->run` took the tenant of the engine and not what its domain requires.

```perl
my $engine = Selecto::Engine->new(domain => $orders->with_required_predicate($tenant_is_7),
    adapter => $adapter);
Selecto::Write::Multi->new
    ->append(close => Selecto::Write::Operation->new($contract)
        ->update({status => 'closed'})->filter(['id', 2]))
    ->run($engine, storage_backend => 'postgresql');
# before: tenant 8's order is closed
# after:  cardinality_mismatch
```

| An operation | Now |
| --- | --- |
| on a row that the required predicate leaves out | `cardinality_mismatch` |
| that moves its row to another tenant | `tenant_mismatch` |
| that inserts a row the predicate leaves out | `query_rule_violation` |
| an upsert under a required predicate | `query_enforcement_unsupported_operation`, as on the engine |
| whose domain leaves out the engine's tenant column or `owner` field | `missing_tenant_scope`, `host_bound_field` |
| on another relation, which has no field for a required condition | `query_rule_unsupported_field` |

For the last two, declare the same tenant column and `owner` field in the operation's domain,
or run the operation on an engine that is made for its relation.

### A compiled operation with a tenant

```perl
my $compiled = Selecto::Write::Operation->new($contract)->with_tenant(7)
    ->delete->filter(['id', 2])->compile(storage_backend => 'postgresql');
# before: tenant 8's order is deleted
$engine_without_tenant->execute_write($compiled->{command});
# after: missing_tenant_scope. Give the engine the context that belongs to the command
$engine_without_tenant->with_write_context($compiled->{context})
    ->execute_write($compiled->{command});
```

An engine with another tenant refuses it with `tenant_mismatch`.

### A guarding query from an engine with a tenant

Where the written domain declares no tenant column, the tenant of the guarding query was
dropped. It is now `missing_tenant_scope`, as for a tenant of the engine that writes:

### An engine with a tenant and a domain without a column for it

The tenant limited nothing: the write reached the rows of every tenant. Every write of such
a root is refused with `missing_tenant_scope`, alone, in a batch, as the root of a graph or
by an action.

```perl
my $engine = Selecto::Engine->new(domain => $domain, adapter => $adapter,
    scope => {tenant => 7});
$engine->execute_write($rename_row_2);
# before: the row is written, whoever owns it
# after:  missing_tenant_scope
```

If the table has a column for the tenant, declare it:

```perl
source => {source_table => 'orders', tenant_field => 'tenant_id', ...}
```

The API handler and the editors built on it ask for `writes.scope.tenant` as well, as before.

If all tenants share the table, say so in its domain:

```perl
writes => {scope => {shared => JSON::PP::true}, ...}
```

An engine with a tenant then writes it, and the tenant adds no condition: **any tenant's engine
can change every row that the other conditions allow.** Do not mark a table that has a tenant
column, also not one that only a row-level security policy reads; declare that column. The
[tenant guide](tenant-scope.md#a-table-that-all-tenants-share) has the rules. A domain that
declares a tenant column for the marked table in another part, a schema or a nested domain for
example, does not load (`invalid_domain`): remove the mark or that declaration. An engine that has
no tenant writes such a table as before, marked or not.

If the table has no such column but names a parent that belongs to a tenant, such as a saved
view in a company's folder, add the column and declare it. The same where a row-level
security policy limits the rows by a `tenant_binding`: the domain declares the column too. A child in a graph needs none: its
key holds it to the parent, whose own tenant is limited. Reads are as before.

### A key that two relations share

A profile that has the `id` of its user names that user by its own key. Under a tenant, an
insert, an upsert or a new key is refused with `cardinality_mismatch` where the user with
that key belongs to another tenant. A key that no user has is accepted: the association does
not say that there must be one.

```perl
my $profile = Selecto::Write::Command->new(operation => 'insert', relation => 'profiles',
    assignments => {id => 2, bio => 'new'});
$tenant7->execute_write($profile);
# before: a profile of tenant 7 on tenant 8's user
# after:  cardinality_mismatch
```

If two relations use the same numbers for different things, their association is wrong: remove
it. A key that the database generates is not checked.

If both tables are keyed by tenant and id, user 5 of tenant 7 and profile 5 of tenant 8 have
nothing to do with each other. Say so with the scope keys of the association, and the check is
not made:

```perl
associations => {user => {queryable => 'user', owner_key => 'id', related_key => 'id',
    source_scope_key => 'tenant_id', target_scope_key => 'tenant_id'}},
```

`source_scope_key` is a tenant column of the domain and `target_scope_key` the `tenant_field` of
the other relation. Selecto infers this pair for reads where it is left out, but not that the
key is per tenant. Find the rows that share a key across tenants:

```sql
SELECT p.id, p.tenant_id, u.tenant_id AS user_tenant
  FROM profiles p JOIN users u ON u.id = p.id
 WHERE u.tenant_id <> p.tenant_id;
```

### Conditions on the tenant

A tenant condition in the `required_filters` of a write context, or in the limits of a guarding
query, chose the rows of a compiled update and said nothing of them afterwards. An update that
takes a row out of it is now refused with `query_rule_violation`.

### Rights on a parent that is only read

A graph that changes only children now locks the parent row with `FOR SHARE`. PostgreSQL
allows that to a role that may update at least one column of the parent's table. MySQL and
MariaDB use `LOCK IN SHARE MODE`. Two graphs under one parent do not wait for each other.

## An update stays within what the host requires

Breaking in 0.6.0. A required condition chose the rows of an update and did not hold them
afterwards, unless it was on the tenant column. An update that takes a row out of one is now
refused with `query_rule_violation`, and nothing is written.

```perl
my $mine = $orders->with_required_predicate(Selecto::Expression->eq('owner_id', 5));
my $engine = Selecto::Engine->new(domain => $mine, adapter => $adapter);
$engine->execute_write($engine->write_command(operation => 'update',
    assignments => {owner_id => 6}, filter => ['eq', 'id', 1]));
# before: order 1 belongs to owner 6
# after:  query_rule_violation
```

Where the change is what you want, name the field in the domain. The host requires
`status = 'open'`, and an update closes the order:

```perl
writes => {scope => {may_leave => ['status']}, ...}
```

A condition that reads only listed fields chooses rows, as before. One that reads another field
too still holds. A tenant field cannot be listed.

| A condition | Holds the updated row |
| --- | --- |
| `required_filters` of the domain, `with_required_predicate` | yes, unless its fields are listed |
| `required_filters` of a write context or a compiled operation | the same |
| required by the engine that a guarding query came from | the same |
| the `where` of that query, the filter of the command | no |
| the `scope_predicate` of a command, the tenant | yes, as before |

This applies to single writes, batches, `Selecto::Write::Multi`, graphs and their children, and
actions. An operation in a batch with a domain of its own needs the field in the lists of both
domains.

To find what is affected, look for updates and actions that assign a field which a required
condition reads: search for `required_filters` and `with_required_predicate`, and for each field
in them for `updatable` in the same domain. On PostgreSQL also look for triggers that change such
a field. On MySQL and MariaDB the condition is checked only when the update assigns the field;
the row then needs a primary or unique key that the update does not change, or it is
`query_rule_not_evaluable`. DuckDB cannot check a stored row: `write_capability_missing`.

A write context's `required_filters` are such a condition too. Do not use them to say what
the row held when you read it: an update that changes one of those fields is now refused.
Put values that you expect in the filters of the command, which only choose the row:

```perl
$engine->write->update->filter(['id', 2])->filter(['status', 'open'])
    ->assignments(status => 'closed')->execute;
# cardinality_mismatch when another session has changed the status
```

## References lie within the limits of the host

Breaking in 0.6.0. An order may name a contact only if the host lets this write have the
contact's tenant. All of its limits count now, on the writing domain's tenant column and on
a column with the name of the contact's `tenant_field`: the required predicate,
`required_filters`, the `scope_predicate` of the command, and the limits of the engine whose
query guards it. The filter of that query is not one of them. For contacts with the
`tenant_field` `tenant_id`:

| The order's domain | Limits | Before | Now |
| --- | --- | --- | --- |
| `tenant_field` `tenant_id` | `tenant_id in (1, 2)`, and `tenant_id = 2` on the command | contacts of 1 and 2 | of 2 |
| `tenant_field` `tenant_id` | `tenant_id = 2` on the command only | every contact | of 2 |
| no `tenant_field` | `tenant_id = 2` | every contact | of 2 |
| `tenant_field` `site_id` | `site_id in (1, 2)` and `tenant_id = 2` | contacts of 1 and 2 | of 2 |
| `tenant_field` `site_id` | `site_id = 1` and `tenant_id = 2` | contacts of 1 | `missing_tenant_scope` |

A reference outside the limits fails as one to a contact that does not exist, with
`cardinality_mismatch`.

In the last row the order says that `site_id` is its tenant and the contact that
`tenant_id` is. If they are two different things, make `tenant_id` the `tenant_field` of the
order too. The limit on `site_id` still holds the orders, and no longer speaks for the
contact's tenant.

You are affected if you limit writes by the command, by a guard, or on a column that the
domain does not declare as its tenant. Find the rows that name another tenant's contact:

```sql
SELECT o.id, o.tenant_id, c.tenant_id AS contact_tenant
  FROM orders o JOIN contacts c ON c.id = o.contact_id
 WHERE c.tenant_id <> o.tenant_id;
```

## References of generated keys and bound fields

Breaking in 0.6.0. Two references that a write did not check:

| Write | Before | Now |
| --- | --- | --- |
| insert or upsert of a profile without its `id`, where `profiles.id` is also `users.id` and the database makes the id of another tenant's user | stored | `cardinality_mismatch` |
| a graph child whose bound field, such as `lines.number` from `orders.number`, is also a reference to `dossiers.id`: no such dossier, or another tenant's | stored | `cardinality_mismatch` |
| the same where the domain does not say which tenant a dossier has | stored | `invalid_domain`, `foreign_key_tenant_scope_undeclared` |

The first holds for an engine with a tenant, or another limit on it. If each tenant
numbers its own profiles, say so with `source_scope_key` and `target_scope_key` on the
association; the key is then not compared. For the last, declare the `tenant_field` of the
relation, or `tenant_field => JSON::PP::false` on it or in `references` for a table that all tenants share.

`references.tenant_field` cannot contradict the domain, which declares `customers.tenant_id`
here. Before, both writes stored the id of another tenant's customer:

| `references.tenant_field` | Now |
| --- | --- |
| `undef` | the same as leaving it out: another tenant's customer is `cardinality_mismatch` |
| `JSON::PP::false` | any customer is `invalid_domain`, `foreign_key_tenant_field_conflict` |
| another column than `tenant_id` | the same |

## References of rows without a tenant column

Breaking in 0.6.0. An order has a tenant; its lines have none and belong to the tenant of the
order. A line refers to a vendor, by a foreign key or an association. Vendor 2 is another
tenant's:

| The domain of the lines says of the vendors | Before | Now |
| --- | --- | --- |
| their `tenant_field` | vendor 2 is `cardinality_mismatch` | the same |
| nothing | vendor 2 was stored | any vendor is `invalid_domain`, `foreign_key_tenant_scope_undeclared` |
| `references.tenant_field => JSON::PP::false`, but the domain of the orders or of another relationship declares a tenant | vendor 2 was stored | any vendor is `invalid_domain`, `foreign_key_tenant_field_conflict` |
| the same, and no domain declares one | stored | stored: all tenants share the table |

This refuses lines that refer to a shared table, such as countries, until their domain says
so: write `tenant_field => JSON::PP::false` on the table in `schemas`, or in the `references` of a
foreign key. It holds for
insert and update, at every depth, and for every host, also one that gives the engine no
tenant.

Find the lines that refer to another tenant's vendor:

```sql
SELECT l.id FROM lines l
  JOIN orders o ON o.id = l.order_id
  JOIN vendors v ON v.id = l.vendor_id
 WHERE v.tenant_id <> o.tenant_id;
```

## Nested writes bind by the primary key

Breaking in 0.6.0. A relationship finds the rows of a parent by its `parent_key`. Where a
tenant, a required filter or the host limits the rows, a nested write needs the primary key
of the parent there. Any other key is `invalid_domain`
(`foreign_key_tenant_scope_undeclared`), also one that the parent declares as an upsert
conflict target, which was accepted. Two orders may have one number while a limit hides one
of them, and a write through the other order changed and deleted the lines of both.

Bind the rows by the primary key: `parent_key => 'id'`, with a column for it in the child.
A parent that holds the primary key of its one child, whose domain declares a tenant, is as
before. So is a domain without any limit, and the engine still loads the domain.

## References to a table with two tenant columns

Breaking in 0.6.0. A domain may have two tenant columns, `source.tenant_field` and another one
in `writes.scope.tenant.field`, such as a tenant and a site. A reference to a table that lists
both is checked on both, each with its own value. Where one of them had no value, only the
other was checked. Such a write is now `missing_tenant_scope`: give both, the tenant with
`scope => {tenant => 7}` and the site with a condition of the host.

## Commands keep the row limit

Breaking in 0.6.0. An update or a delete changes one row unless its operation declares `bulk`
or a wider `expected_cardinality`. A `Selecto::Write::Command` could do more:

    my $close = $engine->write_command(
        operation      => 'update',
        assignments    => { status => 'closed' },
        filter         => [ 'eq', 'status', 'open' ],
        expected_count => undef,                    # or 2
    );
    $engine->execute_write($close);
    # before: every open row was closed
    # now:    expected_cardinality_policy_violation

This holds in batches, graphs and transactions too. For more rows, declare
`update => { enabled => 1, bulk => 1 }`.

## A parent that another field chooses

Breaking in 0.6.0. A domain may take one key to different tables by the conditions of its
associations: `notes.parent_id` is a customer where `parent_type` is the customer's `kind`,
and a vendor where it is the vendor's. Writes did not compare the two. Customer 1 and
vendor 3 exist, vendor 1 does not, and note 10 belongs to customer 1:

| Write | Before | Now |
| --- | --- | --- |
| a new note below customer 1, in a graph, a nested write or a sync, with `parent_type` `vendor` | stored | `cardinality_mismatch` |
| the same with `parent_type` null | stored | `cardinality_mismatch` |
| the same without a `parent_type`, which the database may fill | stored | `invalid_domain`, `foreign_key_condition_unknown` |
| the same with `parent_type` `customer` | stored | stored |
| update of note 10 to `parent_type` `vendor` | stored | `cardinality_mismatch` |
| the same for notes 10 and 13, where only 13 fits | both stored | `cardinality_mismatch`, none stored |
| upsert that changes only the `parent_type` of note 10 to `vendor` | stored | `cardinality_mismatch` |
| update of another field of a note that does not fit | stored | stored |
| update of `parent_type` with an expression | stored | `invalid_domain`, `foreign_key_condition_unknown` |
| an update of `parent_type` where the domain does not say which tenant the customers or the vendors have | stored | `invalid_domain`, `foreign_key_tenant_scope_undeclared` |
| the same where one association has no conditions | stored | the same |

`parent_id` may have a declared foreign key, to the customers. Customer 5 is the tenant's own and
vendor 5 another tenant's; note 23 is of the type `vendor`:

| Write of a declared foreign key | Before | Now |
| --- | --- | --- |
| note 23 gets `parent_id` 5, alone or with its type; also as a new note or by an upsert | stored | `cardinality_mismatch` |
| the same with a vendor of the tenant whose number a customer of the tenant has too | stored | stored |
| the same with a vendor whose number no customer has | `cardinality_mismatch` | the same |
| a new note with a `parent_id` and no `parent_type`, which the database may fill | stored | `invalid_domain`, `foreign_key_condition_unknown` |
| the domain has an association to the vendors only, and the note is of the type `customer` | stored | `cardinality_mismatch`: declare the one to the customers |
| an association to another table has no conditions, only a `where` for example, or the domain does not say which tenant a table has | stored | `invalid_domain`, `foreign_key_tenant_scope_undeclared` |

Each field that the conditions compare is given as a value, or an update leaves it as it is
stored. A constant in `writes.fields.parent_type.default` of the domain counts, and is written
into a new note; an upsert does not write it to a note that exists. A default of the database
does not count. The error names the key in `field` and the other field in `missing`. A key set
to null needs no type, nor does a key whose associations all lead to one table. In a domain
without a tenant such a field is stored and not compared.

To move a note to another kind of parent, write `parent_id` and `parent_type` together. That
needs a declared foreign key for `parent_id` where the tables have tenants, as before. The
foreign key asks for a row of its own table, so the new number has to be in both tables.

Where a parent may be a row of the same table, an update that changes notes together with
their parents is checked against the notes as it leaves them. Such an update cannot change
the primary key too (`query_rule_not_evaluable`). A graph writes such notes one after the
other, so put the parent before its children.

On PostgreSQL such an update, or an upsert, locks its rows in a statement of its own before
it writes them. If another session holds note 10 and changes or deletes its future parent,
the write waits and then sees that.

Reads do not change. Find the rows that do not fit:

```sql
SELECT n.id FROM notes n
 WHERE n.parent_id IS NOT NULL
   AND NOT EXISTS (SELECT 1 FROM customers c
                    WHERE c.id = n.parent_id AND c.tenant_id = n.tenant_id AND c.kind = n.parent_type)
   AND NOT EXISTS (SELECT 1 FROM vendors v
                    WHERE v.id = n.parent_id AND v.tenant_id = n.tenant_id AND v.kind = n.parent_type);
```

## A child that the association leaves out

Breaking in 0.6.0. An association may limit its children: `orders.open_lines` has
`where => {status => 'open'}`, and `orders.kind_lines` has a condition that compares the
`kind` of the order with that of the line. Reads leave out the other lines. Writes through the
parent did not look. Line 10 of order 1 is open, line 11 is closed:

| Write through `open_lines` of order 1 | Before | Now |
| --- | --- | --- |
| a new line with `status` `open` | stored | stored |
| a new line with `status` `closed`, or null | stored | `cardinality_mismatch` |
| a new line without a `status` | stored | stored if the default of the column is `open`, else `cardinality_mismatch` |
| update or delete of line 11 | stored | refused like a line of another order |
| update of line 10 to `status` `closed` | stored | `cardinality_mismatch` |
| upsert that finds line 11, or stores a closed line | stored | `cardinality_mismatch` |
| an owned sync that does not list line 11 | line 11 deleted | line 11 stays |
| an owned sync, or a write with `max_items` | counts line 11 | counts open lines only |

This holds for write graphs, owned syncs, nested writes and the HTTP API, at every level. For
conditions the order counts as the same write leaves it. Nothing is filled in from the
`where`: write the `status`. To close a line, write it through a relationship that takes it,
such as `orders.lines`, or alone.

The association is the one with the name of the relationship, to the same table by the same
key. A graph whose child fits several relationships names its own in the metadata of the
command, `nested_graph => {relationship => 'open_lines'}`. Without a name, one relationship
that takes every child is enough; if all of them limit their children, the graph is refused
with `write_relation_mismatch`.

What cannot be compared is refused with `query_rule_not_evaluable`: a field that the domain of
the child does not store, and, for stored children, a `where` that compares two fields of the
child. Associations through a join table are not checked. Reads do not change.

## Checks on a collection count the tenant's children

Breaking in 0.6.0. `max_items`, `min_items`, `unique_by` and data rules on a relationship
read the children that the parent has already. They now read those that a write of the
same graph could reach. Before, a limit of the host that was not the tenant of the engine
did not count here: a required predicate, `required_filters`, the `scope_predicate` of the
root's command or the limits of a guarding query.

Take an order with one line of tenant 8, sku `a`, and two lines of tenant 7, `b` and `c`,
written with `tenant_id = 8` in the `scope_predicate`:

| The check | The write | Before | Now |
| --- | --- | --- | --- |
| `max_items` 2 | insert a line | refused | done |
| `min_items` 1 | delete the line of tenant 8 | done | refused |
| `unique_by` `sku` | insert sku `b` | refused, which tells that `b` exists | done |

You are affected if one parent has children of several tenants. A child row of another
tenant is not counted any more, so a parent may now have more children in all than
`max_items`. If it has to count them all, limit nothing: run the write on an engine
and a domain without a tenant.

With a limit that does not say which children it admits, a write on such a parent is
refused with `missing_tenant_scope`, even if it sends no children. The remedies are those
of "Children of a write graph follow the root's tenant": bind the tenant to the engine, or
declare the tenant column on the root.

Find the parents whose own children break a check, here at least 1 and at most 2 lines,
and no sku twice. They were accepted because of other tenants' rows, and their next write
is refused:

```sql
SELECT o.id, COUNT(l.id) AS own_lines
  FROM orders o LEFT JOIN lines l ON l.order_id = o.id AND l.tenant_id = o.tenant_id
 GROUP BY o.id HAVING COUNT(l.id) NOT BETWEEN 1 AND 2;
SELECT order_id, tenant_id, sku FROM lines
 GROUP BY order_id, tenant_id, sku HAVING COUNT(*) > 1;
```

## Times in the filter of a guarding query

Breaking in 0.6.0. A write that `enforce_query` guards now reads the times in the
query's filter as the query itself does. Before, the database got the text as it was:

| The filter | Before | Now |
| --- | --- | --- |
| PostgreSQL, DuckDB: a time without an offset, with `use_timezone` or `default_timezone` | a time of the connection's zone, or UTC for a `TIMESTAMP` column | a time of the query's zone |
| PostgreSQL, DuckDB: a time with an offset, on a `TIMESTAMP` column | the offset was ignored | the instant it names |
| SQLite: a time with an offset or a `T`, on a column with neither, or the reverse | compared as text | the instant it names, in UTC |
| MariaDB: a time with an offset, on a `DATETIME` column | the offset was ignored; with a `Z` an update failed | the instant it names |
| MySQL: a time with a `Z`, on a `DATETIME` column | a database error | the instant it names |
| DuckDB: `=` and `in` | refused with `query_rule_not_evaluable` | work |

So a write could change more rows than the query returns, or fewer. With rows at each
hour of 13 January in UTC, this deleted the hours 0 to 11, and the query returned 0 to 2:

```perl
my $query = $engine->query->select('id')
    ->where(Selecto::Expression->lt('due', '2026-01-13 12:00:00'))
    ->use_timezone('Asia/Tokyo');
$engine->execute_write($engine->enforce_query($delete, $query));
```

You are affected if a guarding query filters on a `utc_datetime` or `epoch_datetime`
field in one of these ways. Search for `enforce_query` beside `use_timezone`, and for
adapters with a `default_timezone`. Where a write was meant to work as it did, write its
times in UTC with a `Z`: `'2026-01-13T12:00:00Z'` means the same in every zone. The
rows that were changed wrongly lie between the two readings of a time, so at most the
offset of the zone away from it; the tables do not show which they are, compare with an
audit trail or a backup.

The next section has the same change for a write's own filter.

## Times in the filter of an update or a delete

Breaking in 0.6.0. What the table above says of a guarding query now holds for every
filter of an update or a delete on a `utc_datetime` or `epoch_datetime` field: the
predicate of a command, `filter` of a fluent write or an operation, the domain's required
predicate, `required_filters` of a write context, a scope predicate, and the same for the
children of a graph. Such a filter chooses the rows that the same filter chooses in a
query of that engine: a time without an offset is one of the adapter's `default_timezone`
if it has one, else of the connection's zone; a time with an offset is the instant it
names. A time that a query refuses is refused before any SQL with `invalid_query`.

With rows at each hour of 13 January in UTC, these deletes removed:

| Database, column | Filter | Before | Now |
| --- | --- | --- | --- |
| PostgreSQL and DuckDB, `TIMESTAMP`; MariaDB, `DATETIME` | `due < '2026-01-13T21:00:00+09:00'` | 0 to 20 | 0 to 11 |
| PostgreSQL, DuckDB, `default_timezone => 'Asia/Tokyo'` | `due < '2026-01-13 12:00:00'` | 0 to 11 | 0 to 2 |
| SQLite, `'2026-01-13 00:00:00'` | `due < '2026-01-13T12:00:00Z'` | all 24 | 0 to 11 |
| SQLite, `'2026-01-13T00:00:00Z'` | `due < '2026-01-13 12:00:00'` | none | 0 to 11 |
| MySQL, `DATETIME` | `due < '2026-01-13T12:00:00Z'` | a database error | 0 to 11 |

Where `<` removed too much, `>=` left rows out, and the other way round. Nothing changes
for a filter whose times are in UTC, in the form that the column holds, on an adapter
without a `default_timezone` and a connection in UTC.

**If your code made up for this, take that out before you upgrade.** Code that shifts a
time to UTC and passes it without an offset is right as long as the adapter has no
`default_timezone` and the connection is in UTC. With a `default_timezone` the shifted
time is now read in that zone, and the write is off by its offset. The same goes for code
that drops an offset after adding it, or that gives a later bound to reach rows that were
missed. Pass the instant with a `Z` instead; on PostgreSQL and DuckDB, and on SQLite
columns with a `T` and a `Z`, that is right before and after, so it can go out first. On
MySQL, MariaDB and SQLite columns without a `T`, pass UTC without a `Z` until you upgrade.

To find the calls, search for `default_timezone`, and for `->filter(`, `predicate =>` and
`scope_predicate =>` with a field whose `type` is `utc_datetime` or `epoch_datetime`; look
at required predicates and `required_filters` on such a field first, as they limit every
write. To find the rows, take the two readings of each time: only rows between them can
have been changed, or missed, wrongly. They are at most the offset apart, and on SQLite
at most the day of the time. The tables do not show which rows were changed; an audit
trail or a backup does.

Four things to know:

- Assigned values are stored as before. A time without an offset that an update assigns is
  one of the connection's zone, also with a `default_timezone`. Give assigned times an
  offset or a `Z`.
- On SQLite the write compares `DATETIME(due)`, as a query does, so an index on `due` no
  longer serves such a filter. Create one on the expression:
  `CREATE INDEX visits_due ON visits (DATETIME(due))`.
- On PostgreSQL and DuckDB a time without an offset, on an adapter without a
  `default_timezone`, takes one more statement before the write, to read the zone of the
  connection, as it does in a query.
- A `between` in the filter of a write is refused before any SQL, as before. Write it as
  `>=` and `<=`.

## Times in the filter of a query on SQLite

Breaking in 0.6.0. A query on a `utc_datetime` field compared the text of a time with
`DATETIME(due)`, which has neither a `T` nor an offset. `due >= '2026-01-13T12:00:00Z'`
missed the rest of that day, and `<` found all of it. An adapter that had executed a
write before read times with an offset rightly, so one query could give two answers. `in`
was wrong in both cases. A time is now the instant that it names, however it is written.
A date alone is its midnight in UTC: `due = '2026-01-13'` finds a row of midnight, `>`
leaves it out and `<=` includes it. Nothing changes for `'2026-01-13 12:00:00'`.

## Fractions of a second on SQLite

Breaking in 0.6.0. A stored time was read to the second: `due = '...12:00:00Z'` also found
`12:00:00.7`, `due = '...12:00:00.7Z'` found nothing, and `due < '...12:00:00.7Z'` found
that very row. The fraction counts now, in filters, orders and groups of queries and in the
filter of a write, and a time that has one is shown with it: `2026-01-13 12:00:00.7`, not
`2026-01-13 12:00:00`. Nothing changes for times without a fraction. For the whole second,
ask from `>=` it to `<` the next one. An index on `DATETIME(due)` still serves such a
filter.

SQLite before 3.49.0 (`DBD::SQLite` 1.76 and older bundle such a version) rounds a time from
half a thousandth below a second on: `2026-12-31 23:59:59.9999` was in the year 2027 for
`this_year`, `<`, `>=`, `on`, an order, a date format, a cast to `date` and a bucket, and
`2026-06-10T06:00:00.9996-06:00` was at 12:00:01. It is the time itself now, as with later versions.
Before 3.49.0 an index on `DATETIME(due)` serves a filter, but no longer an order. Such an
index keeps what the version that wrote it made of these times, so run `REINDEX` after a
move from a version before 3.49.0 to a later one.

## Periods on SQLite

Breaking in 0.6.0. `on` compared the stored text of a `utc_datetime` field. A time with
an offset counted by its local date, and one with a `T` was after every time of its date
with a space. `['on', 'due', '2026-06-10']` found `2026-06-10T22:00:00-04:00`, which is
June 11 in UTC, and missed `2026-06-09T22:00:00-04:00`; `['on', 'due', '2026-06-10T11']`
missed `2026-06-10T11:30:00Z`. A period holds the instants in it now, as on PostgreSQL.
Nothing changes for times stored as `2026-06-10 11:30:00`. An index on `due` still serves
the filter.

## JSON and array fields of a collection on SQLite, MariaDB and DuckDB

Breaking in 0.6.0. A child field of type `map`, `object` or `array`, or an array type such
as `text[]`, came back from `related_collection`, `related_rows` and `related_values` as its
JSON text on SQLite, and on MariaDB `json` and `jsonb` did too, as did every one of them on
DuckDB when the column is a `VARCHAR`. It is the decoded value now,
as on PostgreSQL: `['x', 'y']`, not `'["x","y"]'`. If your code decodes the text, remove that
step, or select the field with `stringify => 1` to keep the text. On SQLite and DuckDB a stored text that
is not JSON, the empty string included, fails the read with `query_error`; on MariaDB it is
null. To find such rows: `SELECT id FROM lines WHERE NOT JSON_VALID(tags)`.

## Times beside computed values and joined queries

Breaking in 0.6.0. A time in a query follows one rule, also where it meets something
else than a plain field: with a `Z` or an offset it is that instant, and without one it
is read in the zone of the query, else in the adapter's `default_timezone`, else in the
connection's. "Times as values" in docs/query-features.md has the whole rule.

| Databases | What the query does | Before | Now |
| --- | --- | --- | --- |
| PostgreSQL, DuckDB | compares a computed field, `coalesce`, `case`, `cast`, `min` or `max` of a time, or a time column of a CTE, subquery join or lateral join, with text that has an offset or a `Z` | the offset was dropped, and the rest read in the zone of the read | the instant it names |
| MySQL, MariaDB | the same | the offset was dropped, and the rest read as UTC | the instant it names |
| SQLite | the same, with a `T`, `Z` or offset in the text | compared as text: no row of that day was equal, and all were before it | the instant it names |
| every database | filters `related_collection` by a time column | compared as above, and an epoch column failed or matched nothing | as a filter of the query |
| PostgreSQL, DuckDB | compares such a value in the hour that repeats | both passes matched | the pass that is meant |
| the same | uses a `utc_datetime` literal, or a cast of text to `utc_datetime`, without an offset | read in the connection's zone | read in the query's |
| the same | mixes a field with such a literal or cast in one `coalesce` or `case`, or a `naive_utc`, epoch, naive or date value with another kind of time | the field moved by the difference between the two zones | every part keeps its instant |
| the same | compares a `TIMESTAMP` column declared `utc_datetime` without a `storage`, with text that has an offset or a `Z` | the column was UTC | the column is a time of the connection's zone, as beside text without an offset |
| MariaDB | casts text with an offset or a `Z` to `utc_datetime` | the offset was ignored | the instant it names, in UTC |
| SQLite, MySQL, MariaDB | uses a `utc_datetime` literal, compares a cast to `utc_datetime`, or filters `related_collection` by a time, with `use_timezone` or `default_timezone` other than UTC | the zone was ignored | `unsupported_feature`, as for a plain field; read in UTC |
| MySQL | compares a computed time with text that is not a time | `query_error` | no row |
| SQLite | casts text to `utc_datetime` | the text as it was | `YYYY-MM-DD HH:MM:SS` in UTC |
| SQLite | casts a time to `date` | the time stayed in the result | the date |

Where the query, the adapter and the connection are all in UTC, nothing changes on
PostgreSQL and DuckDB except for text with an offset other than zero.

To find the queries, search domains and code for:

- computed columns with the type `utc_datetime`, and every filter or order that names one;
- `utc_datetime` in a value expression, as the type of a `literal` or `cast`;
- `->coalesce(`, `->case(` and `->cast(` inside `eq`, `ne`, `lt`, `lte`, `gt`, `gte`, `in`
  or `between`;
- `->related_collection(` with `filters` that name a time column;
- `with_cte`, `with_recursive_cte`, `subquery_join` and `lateral_join` with a filter on, a
  sort by or a join by one of their time columns;
- columns declared `utc_datetime` without a `storage` that are `TIMESTAMP` in the
  database. On PostgreSQL and DuckDB this lists the candidates:

```sql
SELECT table_schema, table_name, column_name FROM information_schema.columns
 WHERE data_type IN ('timestamp without time zone', 'TIMESTAMP');
```

  Where such a column holds UTC, declare `storage => 'naive_utc'`.

A caller that worked around the fault, by passing the local time of an instant without
its offset, still gets the same rows. One that shifted the time by hand must stop.

## Times in a limit of the host on DuckDB

Breaking in 0.6.0. A required predicate, or a filter in `required_filters`, on a
`utc_datetime` field without a `storage`, whose column is a `TIMESTAMP`, compared its time
with the text that the query displays. Under `use_timezone` or a `default_timezone` the
limit therefore moved the wrong way: with rows at each hour of 13 January in UTC,
`due < '2026-01-13 12:00:00'` under `Asia/Tokyo` returned the hours 0 to 20, so 18 rows
more than the limit allows. It now returns 0 to 2, as the same filter of a query does.
You are affected if such a limit is read with a zone other than UTC; those reads showed
rows outside the limit. A time with a `Z` in the limit is the same instant in every zone.

## Guarded writes keep their tenant

New in 0.6.0. A command that `enforce_query` made on an engine with a tenant belongs to
that tenant, whichever engine runs it:

```perl
my $command = $tenant1->enforce_query($delete, $query);
$tenant8->execute_write($command);   # tenant_mismatch
$no_tenant->execute_write($command); # tenant 1's rows only
```

Before, the first deleted rows of tenant 8 that match the query's filter, and the second
those of every tenant that the command's `scope_predicate` allows. A domain with
`writes.scope.tenant` already refused the second with `missing_tenant_scope`.

To find such code, look for commands from `enforce_query` or `enforce_query_evidence` that
are stored, queued or passed on, and check that the engine that runs them is made with the
same `scope`. The rows that were changed wrongly match the query's filter and belong to
the tenant of the engine that ran the command.

## Queries that cannot guard a write

Breaking in 0.6.0. `enforce_query` repeats the filter of a query in the write, and
nothing else of it. A query whose rows depend on more than its filter was accepted,
and the write reached every row of the filter. It is now refused before any SQL is
sent with `query_enforcement_unsupported_query`. The details hold the `part`, and the
`name` of the source, association or set operation:

| `part` | The query has |
| --- | --- |
| `association` | a selection or an order that reads an association joined other than `left` |
| `CTE`, `values source`, `subquery join`, `lateral join`, `table function`, `JSON rowset`, `array rowset` | an inner or cross join to one, also through a query member that the domain declares |
| `set operation` | `union`, `union_all`, `intersect` or `except` |
| `computed field` | a filter on a field that the domain computes |
| `timezone` | a time without an offset in a query with `use_timezone` that no engine made |
| `grouping`, `aggregate` | `group_by`, or an aggregate that is selected or ordered by, also inside a window; grouping by the primary key is accepted |

A filter on a computed field failed in the database, unless the table has a column
with the name of that field: then the write compared that column, and changed other
rows than the query returns. Filter on the stored fields that it is computed from.
Where query and write use two domains for one table, the fields of the filter must
have the same `type` and `storage` in both. Otherwise the write is refused with
`query_source_mismatch`, and the details hold the `field`. This compares names: a guard
between domains that say `string` and `text` was right before, and is refused too.

What the domain adds to each query counts as well: `default_selected`,
`required_selected`, `required_order_by` and `required_group_by`.

The first row is the one you are most likely to meet. An association joined `inner`
is refused even where every row has its parent, as with a `NOT NULL` foreign key: the
library cannot see that. Leave the field out of the query that guards the write:

```perl
my $shown = $engine->query->select('id', 'customer.name')->where($filter);
my $guard = $engine->query->select('id')->where($filter);
$engine->execute_write($engine->enforce_query($command, $guard));
```

The write now also holds to what limits the reads of the engine that the query came
from: its domain's required predicate, its tenant, `require_tenant_filter` and
`with_read_context`. These were left out where the write ran on another engine. A
query on another relation, or one that reads with a `prefix`, is refused with
`query_source_mismatch`.

A second `enforce_query` on one command replaced the first query. The write is now
held to both.

Left joins remove no rows and are accepted as before. So is a value that only looks
into an association, as `exists` in a `case` or a related collection does. `as_of` is accepted too: a
guard holds only fixed values, and a relative date such as `today` is refused in it
with `query_rule_unsupported_predicate`, as before.

Search your code for `enforce_query`, `enforce_query_evidence`,
`Selecto::QueryEnforcement->capture` and `with_query_enforcement`, and look at each
query that they are given. The tables do not show which rows were written wrongly;
compare with an audit trail or a backup.

If a source only adds columns, leave it out of the guard or join it `left`. If it
chooses the rows, put the condition in the filter of the query, on fields of the
root. Where that is not possible, as with a condition on another table, read the
keys first, in the same transaction, and put them in the predicate of the command.
One `in` holds at most 100 values (`max_filter_values`), so take them in parts:

```perl
$engine->transaction(sub {
    my ($tx) = @_;
    my $result = $tx->all($tx->query->select('id')->with_cte(...));
    my ($id) = grep { $result->{columns}[$_] eq 'id' } 0 .. $#{ $result->{columns} };
    my %seen;
    my @keys = grep { !$seen{$_}++ } map { $_->[$id] } @{ $result->{rows} };
    while (my @some = splice @keys, 0, 100) {
        $tx->execute_write(Selecto::Write::Command->new(
            operation      => 'update',
            relation       => 'orders',
            assignments    => { status => 'closed' },
            predicate      => Selecto::Expression->in('id', \@some),
            expected_count => scalar @some,
        ));
    }
});
```

Look the column up by name, as here: the fields of `required_selected` come before
those you select. A join to many rows gives a key more than once, and
`expected_count` counts each row once.

This is also the way where `required_selected` or `required_order_by` of the domain is
what is refused, because they are part of every query. With `required_group_by` a query
gives one row for each group and cannot list every key: read the keys with an engine
whose domain does not have it. The predicate of a command, and the `filter` of `$engine->write->update` and
`$engine->write->delete`, are not queries and take no part of them.

On PostgreSQL, end the first query with `->for_share`, so that no other transaction
changes the rows in between. Elsewhere use an isolation level that prevents it.
DuckDB has no savepoints, so a managed write cannot run in that transaction
([databases.md](databases.md)): there read the keys and write without it, where nothing
else writes to the database meanwhile.

## Text in a limit of the host

Results change in 0.6.0. The `eq`, `ne` and `in` of a limit that the host installs
(`required_filters`, `with_required_predicate`, the `required_filters` of a write
context) now compare text exactly. On SQLite that is new for every `NOCASE` or
`RTRIM` column that is not a declared tenant or site; on MySQL and MariaDB, for the
filters of `related_count`, `related_sum` and other related collections inside a
limit, and for a comparison of `trim` or `cast`. Rows stored in another spelling
are no longer read, updated or deleted under `eq` and `in`; under `ne` they are
added. With the limit `status = 'accepted'` an insert of `ACCEPTED` is refused with
`query_rule_violation`. Your own filters still follow the collation, and so do the
ranges of a limit on SQLite.

Find the rows in another spelling for every value that a limit names. The first
statement is for SQLite, the second for MySQL and MariaDB:

```sql
SELECT status, COUNT(*) FROM orders
 WHERE status = 'accepted' AND CAST(status AS BLOB) <> CAST('accepted' AS BLOB)
 GROUP BY CAST(status AS BLOB);
SELECT MIN(status), COUNT(*) FROM orders
 WHERE status = 'accepted'
   AND CAST(CONVERT(status USING utf8mb4) AS BINARY) <> CAST('accepted' AS BINARY)
 GROUP BY CAST(CONVERT(status USING utf8mb4) AS BINARY);
```

If a spelling means the same, store one (`UPDATE orders SET status = 'accepted'`
for the rows found, outside Selecto), or name each in the limit:
`in('status', ['accepted', 'ACCEPTED'])`.

## Text tenants on PostgreSQL

Results change in 0.6.0 for a `citext` column and for one with a nondeterministic
collation. There tenant `acme` also wrote the rows of `ACME`. Now a write, and what is
read for it, compares a declared tenant or site column byte for byte as well, and so the
text of the limits that the host installs, under `eq` and `in`. A host's `ne`, or `not`
around `eq` or `in`, also leaves out what the collation finds equal, as before, so no
limit admits more rows than it did. Name the tenants that a host may see, not the ones
that it may not. Your own filters, and the conditions of an association, follow the
column. So do other reads: there `acme` still reads the rows of `ACME`. Give a tenant
column an ordinary collation.

Nothing changes in the rows of a `text` or `varchar` column with an ordinary collation, but
the SQL is longer:

```sql
(tenant_id = $1 AND CASE WHEN pg_catalog.textne((tenant_id)::pg_catalog.text
  COLLATE pg_catalog."C", ($1)::pg_catalog.text) THEN NULL ELSE 1 END IS NOT NULL)
```

The index and the planner's estimate stay. A write of one row takes the same time. A
column declared as an integer or a `uuid` keeps its SQL, so declare the type that the column
has. A `uuid` is one tenant in capitals and small letters. `char(n)` stores no trailing
blanks, so `a` and `a ` are one tenant there.

This finds the tenants that are stored in more than one spelling. If they mean the same
tenant, store one spelling and bind that one:

```sql
SELECT MIN(tenant_id::text), COUNT(DISTINCT tenant_id::text COLLATE "C") FROM orders
 GROUP BY tenant_id HAVING COUNT(DISTINCT tenant_id::text COLLATE "C") > 1;
```

## Text in the filter of a guarding query

Breaking in 0.6.0, on MySQL, MariaDB and DuckDB. A write that `enforce_query` guards
compares the query's own filters as the query does. Before, it compared text exactly, and
the query followed the collation of the column. Nothing changes for columns with a binary
or case-sensitive collation, for numbers and for SQLite.

With the notes `acme`, `ACME` and `beta` in a column that ignores case:

| The query's filter | The query returns | The write changed | Now |
| --- | --- | --- | --- |
| `ne('note', 'acme')`, `not(in(...))`, `not(eq(...))` | `beta` | `ACME` and `beta` | `beta` |
| `eq('note', 'acme')`, `in('note', ['acme'])` | `acme` and `ACME` | `acme` | `acme` and `ACME` |

**Check first whether one of these filters names the tenant.** On a column that no domain
declares, `eq('tenant', 'acme')` as a filter of the query now also writes the rows of
`ACME`. Declare the column as `tenant_field`, give the engine the tenant, or install the
filter as a limit of the host: `with_required_predicate`, `required_filters`, or the
`scope_predicate` of the command. All of these compare exactly, in reads and writes, and so
does every filter on a declared tenant column.

To keep an exact comparison of another column, install it as a limit of the host, or give
the column a binary collation, as `VARCHAR(20) COLLATE utf8mb4_bin`.

You are affected if a query given to `enforce_query` filters on text. This finds values
that are stored in more than one spelling; without one, nothing changes. The statements
are for MySQL and MariaDB, then DuckDB:

```sql
SELECT note, COUNT(DISTINCT CAST(note AS BINARY)) FROM items
 GROUP BY note HAVING COUNT(DISTINCT CAST(note AS BINARY)) > 1;
SELECT MIN(note), COUNT(DISTINCT encode(note)) FROM items
 GROUP BY note HAVING COUNT(DISTINCT encode(note)) > 1;
```

Rows that a guarded delete with `ne` removed wrongly held another spelling of the value in
the filter. Only a backup or an audit trail shows them.

## Text in an association's conditions on SQLite

Results change in 0.6.0. On SQLite an association's fixed `where`, its `through`
`where`, and its `eq` and `ne` conditions now compare text exactly, also on
`NOCASE` and `RTRIM` columns, as on MySQL and MariaDB. Rows stored in another
spelling drop out of joins, counts and sums; under `ne` they are added. Your own
filters still follow the column's collation, so one query can treat `OPEN` two
ways: `where => {status => 'open'}` in the domain leaves the row out, and the
filter `eq('orders.status', 'open')` matches it. Store one spelling, or drop the
`where` and filter in the query.

## A tenant without a value

Breaking in 0.6.0. A tenant key that is there but undefined is refused. Before, it gave an
engine without a tenant:

```perl
scope => { tenant => $user->tenant_id }    # undef after a failed lookup
```

| Where | The error |
| --- | --- |
| `scope => { tenant => undef }`, `with_scope(tenant => undef)` | `invalid_tenant_scope` |
| `tenant_id`, `tenant` or an id within `tenant`, as undef in `write_context`, `with_write_context`, `Selecto::Write::Multi`, portable command options or an operation's execution scope | `invalid_write_context` |
| `tenant_id` or `id` as undef in `with_read_context` or `with_tenant({...})`, and `with_read_context(undef)` | `invalid_tenant_context` |

Leaving the key out gives an engine without a tenant, for domains on tables that all tenants
share and for reports over all tenants. It reads no table with a tenant: see
[a read needs a tenant](#a-read-needs-a-tenant). To find the places, search for `tenant =>`,
`tenant_id =>` and `with_read_context(` in the code that builds engines, and ask of each
whether its value can be undefined.

## A read needs a tenant

Breaking in 0.6.0. An engine without a tenant showed the rows of all tenants, in host code and
in strict mode too. Such a read is now refused with `missing_tenant_scope` before any SQL is
sent, also where the query only joins, counts or nests a table with a tenant. Say whose rows are
meant:

| The host wants | It writes |
| --- | --- |
| one tenant | `scope => { tenant => 7 }`, `with_tenant(7)` or `require_tenant_filter('tenant_id', 7)` |
| several tenants that it lists | `$domain->with_required_predicate(Selecto::Expression->in('tenant_id', [7, 8]))` |
| all tenants | a domain of its own that says so: `"tenants": "all"` |

These name nobody, and are refused:

| Condition | Why |
| --- | --- |
| `not_null`, `ne`, `not_in`, `gt` and the like on the tenant column | they leave more than one tenant, and do not say which |
| `required_filters` in the document, also `["in", "tenant_id", [7, 8]]` | the author of the document knows no caller; the filter still limits every read |
| a tenant in `with_read_context` that `apply_tenant_scope` did not apply | it limits nothing yet |

A further scope in `rows`, such as `"site": "site_id"`, follows the same rule. Before, any
condition that named the column was enough.

To find the places, search for `Selecto::Engine->new(` without a `scope`.

## References by several columns

Breaking in 0.6.0. A write that names a row of another table by several columns, such as a
region and a number, was not checked: it could name a row of another tenant, or one that is not
there. It is now checked like a reference by one column, in inserts, updates, upserts and rows
below: the row must be there, and be of the same tenant or shared (`cardinality_mismatch`).
This holds for each association by the whole primary key of the other table, scopes aside, and
for both ends of a join table.

| The write | The answer |
| --- | --- |
| one of the columns is null | no reference, nothing to check |
| an update that gives some of the columns | the others are taken from the stored row |
| an insert or upsert that gives only some of them | `invalid_write`: give all, or null |
| an upsert whose update changes only some of them | `invalid_write` |
| an expression for one of them | `invalid_write`: give a value |
| the same columns lead to two different tables | `unsupported_feature`: nothing says which is meant |

## Redacted fields that name nothing

A `redact_fields` entry that named no field was accepted and withheld nothing. Such a
domain no longer loads, strict or not: `Selecto::Domain->parse` throws
`invalid_domain`, with the entry in the message and in `details->{entry}`, and
`Selecto::Domain->check` reports every such entry with its place. In these examples
`buyer` is an association to the schema `customers`.

| Refused | Write |
| --- | --- |
| `redact_fields => ['customers.email']`, the id of a schema | `['buyer.email']`, and one entry for each other association that reads the schema; or `redact_fields => ['email']` in the schema, for all of them |
| `redact_fields => ['manager.name']`, a shortened path | the complete path, `['assignee.manager.name']` |
| a synonym, or a misspelt name | the name of the column |
| `source => {redact_fields => ['buyer.email']}` | the same entry in the top-level list |
| a path or an unknown column in the list of a schema | the schema's own column |
| `redact_fields => 'email'`, or an entry that is not text | a list of names |
| `redact_fields` with the short `source.table` form or `Domain->new` | the form with `source.source_table`, `fields` and `columns` |

The same names are refused in the domain's own `columns` if they carry a true `hidden`,
`internal` or `redacted` mark, which hid nothing under such a name:

| Refused | Write |
| --- | --- |
| `columns => {'customers.email' => {hidden => 1}}`, the id of a schema | `{'buyer.email' => {hidden => 1}}`, and one entry for each other path; or the mark on the column in the schema, for all of them |
| `columns => {'manager.name' => {internal => 1}}`, a shortened path | `{'assignee.manager.name' => {internal => 1}}` |
| `columns => {'nothing' => {redacted => 1}}` | the name of the column |
| `columns => {'buyer.kind' => {hidden => 1}}`, where the `conditions` of an association or a computed owner key compare the column | no mark, or an association without that condition |
| a mark with the short `source.table` form | the form with `source.source_table`, `fields` and `columns` |

An entry without such a mark, as `{'customers.email' => {label => 'E-mail'}}`, loads as before.

A top-level entry withholds only the path it names. The list of a schema withholds its
column on every path that reaches the schema.

Look at what each corrected entry withholds: those fields were readable until now. To
find the entries before upgrading, run `Selecto::Domain->check` of this version on
every domain. A domain that relies on an overlay to add the relation it redacts must
move that entry into the overlay, because the base is parsed by itself first.

The key is `redact_fields`. `hidden_fields`, at the top level, in `source` or in a
schema, was ignored by a load with `strict => 0` and by `Domain->new`. It is now refused
in every load with `unknown_domain_key`, as a strict load did before. Move its fields to
`redact_fields`. Other unknown keys are still ignored by a load that is not strict.

## Numbers in a JSON path

Results change in 0.6.0 on MySQL, MariaDB, SQLite and DuckDB for a `json_text`
whose path has a segment of digits, such as `['a', 0]`. It is now an array index
or an object key, whichever the document has, as it always was on PostgreSQL and
as it is for `json_exists`. Paths without such a segment are unchanged.

| Document | Before | Now |
| --- | --- | --- |
| `{"a": [9, 8]}` | 9 | 9 |
| `{"a": {"0": 7}}` | NULL; MySQL and MariaDB gave `{"0": 7}` | 7 |
| `{"a": 5}` | NULL; MySQL and MariaDB gave 5 | NULL |

On MySQL and MariaDB a value that is no array used to count as an array of one.
Where that was wanted, read the value itself when the element is missing:

```perl
Selecto::Expression->coalesce(
    Selecto::Expression->json_text('document', ['a', 0]),
    Selecto::Expression->json_text('document', ['a']));
```

Off PostgreSQL, a path with more than four segments of digits is refused with
`unsupported_feature`. Check computed fields and saved queries too: search for
`json_text`.

## Array and JSON conditions in nested queries on MySQL

Results change in 0.6.0 on MySQL 8 for `array_contains`, `array_overlap`,
`array_contained` and for a `json_contains` with an array or a scalar in its
value, where the condition is in a CTE, a joined subquery, a lateral join,
`compare_any`, `compare_all` or `exists`. MySQL read the condition as false for
every row there. Inner joins lost rows, left joins gave NULL, `compare_all('ne', ...)`
and the negation of a condition kept too many. They now select the rows a plain
query selects. Plain queries and MariaDB are unchanged, and no code has to
change; remove workarounds that repeat the condition in the outer query.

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

## Actions that a person confirms

`confirmation` in an action was not read before. Two things change for a domain that has
it:

- With `required` true, `execute_action` refuses the action with
  `action_needs_confirmation` until the host passes `confirmed`. Take the token from the
  `review` of `preview_action`, as [Confirmation by a person](confirmation.md) shows. If
  the word was only meant for a dialog, set `required` to false or leave it out.
- The whole domain is refused with `invalid_domain` (reason
  `invalid_action_confirmation`), so reads stop too, if `confirmation` is a text or a
  list, if `required` is anything but true, false, 1 or 0, or if `show` is empty or names
  a field that is unknown, repeated, hidden, computed or of another table. Write a plain
  text as `{"message": "Sure?"}`.

Find these places with a search for `confirmation` in your domains.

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

## A write whose COMMIT got no answer

A write that loses its connection at `COMMIT` may have been saved. It fails with
`transaction_outcome_unknown` instead of `query_error`, and over HTTP with 500
instead of 422. Do not run it again: read the row back first. Code that looked at
`transaction_state` or `connection_closed` in the details still works.

```perl
# before
if ($error->code eq 'query_error' && ($error->details->{transaction_state} // '') eq 'unknown') { ... }
# after
if ($error->code eq 'transaction_outcome_unknown') { ... }
```

A host exception object that interrupts the `COMMIT` is in `$error->cause`. See
[transactions](databases.md).

## Values that a column cannot hold

An insert whose required predicate, enforced query or tenant reads a column checks the
value of that column first. If the value is none of the column's type, the code is now
`invalid_value`; it was `query_rule_not_evaluable`. The refused inserts are the same,
nothing is stored, and the HTTP status is still 422.

| Type | `invalid_value` | still `query_rule_not_evaluable` |
| --- | --- | --- |
| `integer` | `'abc'`, `'1.5'`, `'5.0'`, `'1e1'`, more than 64 bits | `' 5'`, `'0x10'` |
| `decimal` | `'abc'`, `''` | `'0x10'`, `'NaN'`, `'Infinity'`, `' 1.5'`, `'01'` |
| `boolean` | `'maybe'`, `'yes'`, `2` | `'true'`, `'false'` |
| `uuid` | `'not-a-uuid'` | upper case, or without hyphens |
| `string` | see below | `'NaN'`, `'Infinity'` |

A hash, a list, an object or a JSON boolean is `invalid_value` in each of them, except a
JSON boolean for a `boolean`. The values on the right may be right for the column, but
the condition cannot judge them: give a number without spaces, leading zeros or a sign
`+`, a boolean as `0` or `1`, and a uuid in lower case with hyphens.

```perl
# before
if ($error->code eq 'query_rule_not_evaluable') { ... }
# after: the value is wrong, and $error->details has its field and type
if ($error->code eq 'invalid_value') { ... }
```

`query_rule_not_evaluable` also stays for a value that is missing and for a literal of
the condition that is not of the column's type. An integer outside 64 bits that a data
rule reads is `invalid_value` too. Reads, and the filters of updates and deletes, keep
their codes.

A write whose conditions do not read the column, an update included, checks the value as
well, and `invalid_value` is its only code: a number in another base, `'NaN'` and
`'Infinity'` are refused too. Spaces around a number, leading zeros, a sign, `'true'`,
`'false'` and any spelling of a uuid are accepted. Dates and times are checked here:

| Type | Accepted |
| --- | --- |
| `date` | `'2026-03-01'`, a day of the calendar |
| `utc_datetime`, `naive_datetime` | such a date, with a time after `T` or a space, and a zone |
| `time` | `'9:30'`, `'09:30:15.25'`, with a zone |

A column with `storage`, and a column of another type, is left to the database, as are
the length of a text and the precision of a number. Before, all of this was left to the
database: PostgreSQL refused most of these values, and SQLite stored them.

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
