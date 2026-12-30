# Tenant scope

When one table holds several tenants' rows, declare the tenant field and give
the engine the tenant from your authenticated session. Reads are then scoped
automatically, inserts receive the tenant, and a command whose tenant value
excludes the engine's tenant fails (`tenant_mismatch`). An `IN` list that
includes the engine's tenant is narrowed to it.

The example continues the [README quick start](../README.md#quick-start) and
reuses its `$dbh`:

```perl
$dbh->do('CREATE TABLE notes (id INTEGER PRIMARY KEY, shop_id INTEGER NOT NULL, body TEXT)');
$dbh->do(q{INSERT INTO notes VALUES (1, 7, 'ours'), (2, 8, 'theirs')});

my $notes = Selecto::Domain->parse({
    schema_version => 1,
    name   => 'Notes',
    source => {
        source_table => 'notes', primary_key => 'id', tenant_field => 'shop_id',
        fields  => [qw(id shop_id body)],
        columns => {id => {type => 'integer'}, shop_id => {type => 'integer'},
                    body => {type => 'string'}},
        associations => {},
    },
    writes => {
        scope      => {tenant => {field => 'shop_id', satisfied_by => ['trusted_context']}},
        operations => {insert => {enabled => 1}, update => {enabled => 1}},
        fields     => {body => {insertable => 1, updatable => 1}},
    },
});

# The tenant comes from your authenticated session, never from the request body.
my $shop7 = Selecto::Engine->new(
    domain  => $notes,
    adapter => Selecto->adapter(sqlite => (dbh => $dbh)),
)->with_tenant(7);

my $rows = $shop7->all($shop7->query->select('id', 'body'))->{rows};
print scalar(@$rows), " visible note(s)\n";                   # 1 visible note(s)

$shop7->execute_write($shop7->write_command(
    operation => 'insert', assignments => {body => 'new'}));   # shop_id 7 is added

eval { $shop7->execute_write($shop7->write_command(
    operation => 'update', assignments => {body => 'x'},
    filter => ['eq', 'shop_id', 8])) };
print $@->code, "\n";                                         # tenant_mismatch
```

Bind the trusted tenant once with `$engine = $engine->with_tenant(8)`; the
domain declares its tenant field, and trusted `with_tenant` fills omitted
tenant assignments. [Fluent writes](fluent-writes.md) shows the same binding
with the fluent write builder and named actions.

**A tenant is always needed, in host code too.** A read or write of rows that belong to a tenant is
refused (`missing_tenant_scope`) until the host names the tenant. For a read the host may also list
several with `with_required_predicate`; a write needs the one tenant of its engine or command. A
filter in the document does not name one. To read the rows of all
tenants, write a domain that says so, `"tenants": "all"`; it declares no writes. See
[what names a tenant](migration.md#a-read-needs-a-tenant).

The table itself declares its tenant column. A domain does not load (`invalid_tenant_field`)
if its settings for writes name one that the table does not declare:

| The settings for writes | Must declare the same column as `tenant_field` |
| --- | --- |
| `writes.scope.tenant` | `source`, and every schema over the same table |
| `writes.relationships.<name>.tenant_field` | the `source` of the relationship's domain, and every schema over that table |
| `source.tenant_field` or `writes.scope.tenant` of the relationship's domain | the same |

This holds at any depth. The message names the setting and each line to add, such as
`"tenant_field": "tenant_id" to schemas.line`. One table may have two columns: a `source`
with a `tenant_field` may name another of its columns in its own `writes.scope.tenant`.
Its reads go by the `tenant_field` alone, and its writes keep to both.

Joins go from a tenant's table to other tables of the tenant and to shared tables, never from a shared
table to a tenant's. A domain with such a path does not load (`shared_to_tenant`). Rows without a
tenant column that belong to a tenant's row, such as order lines, say so with `"ownership": "owned"`
on the association from the order. If the key is a text, they also need `"key_compare": "same"` there, or a
tenant column ([why](unsafe-domains.md#owned-rows-joined-by-a-text-key)). [The migration notes](migration.md#unsafe-domains-do-not-load) have
an example of every refusal.

A join table (`through`) between two relations is limited to the tenant as well. In a domain with a
tenant, a schema describes every join table, with its `tenant_field` if it has one.
Its tenant must be that of the rows it joins, also in a report over all tenants.
See [describe every join table](#describe-every-join-table).

A CTE, lateral or subquery join, set operand or quantified subquery added to a
query limited to a tenant must be limited to the same tenant itself; see
[nested queries and tenants](query-features.md#nested-queries-and-tenants), and
[migration notes](migration.md#nested-queries-name-their-tenant) for a
before and after of each call.

A write names its tenant wherever it goes: a batch member with a domain of its own, a
guarding query, and a compiled operation are held to the tenant of the engine or refused.
See [the cases](migration.md#every-write-keeps-the-limits-of-its-engine).

A key can still tell that a row exists. If a unique key does not contain the tenant, the
database refuses an insert whose key another tenant uses. An upsert of a child on a key
without its parent is refused where another parent has the key, and inserts a row otherwise.
Put the tenant, or the parent's key, into every unique key and conflict target.

Domains that express the boundary as a required predicate instead are covered
under `with_required_predicate` in `perldoc Selecto::Domain`. Such a domain
declares its `tenant_field` too: without it, a domain that reaches a relation that
declares one does not load ([migration notes](migration.md#unsafe-domains-do-not-load)).

The [security checklist](security-checklist.md) lists what to check before a
tenant-scoped domain is exposed: where the tenant comes from, references to
other tenants' rows, and the public surfaces that refuse to run without a
tenant boundary. SQLite, MySQL and MariaDB compare tenant identity exactly
whatever the column's collation, PostgreSQL in writes; see the [database notes](databases.md).

## A table that all tenants share

An engine with a tenant does not write a domain that declares no tenant column
(`missing_tenant_scope`): the tenant would limit nothing. Where that is meant, for a table of tax
rates, say, the domain says so:

```perl
my $rates = Selecto::Domain->parse({
    schema_version => 1,
    name   => 'Tax rates',
    source => {
        source_table => 'tax_rates', primary_key => 'id', fields => [qw(id name)],
        columns => {id => {type => 'integer'}, name => {type => 'string'}},
        associations => {},
    },
    writes => {
        scope      => {shared => JSON::PP::true},
        operations => {update => {enabled => JSON::PP::true}},
        fields     => {name => {updatable => JSON::PP::true}},
    },
});
```

**Any tenant's engine can then change every row that the other conditions allow.** Use the mark
only where the table has no tenant column. A table that has one, also one that only a row-level
security policy reads, declares it as `tenant_field`.

- Only the domain can say it, with JSON true. Beside `tenant_field`, `writes.scope.tenant` or
  `tenant_required` it is `invalid_domain`.
- No other part of the domain may declare a tenant column for the same table: the domain does not
  load (`invalid_domain`), and the message names both places. That counts the `tenant_field` of the
  source or a schema, `writes.scope.tenant`, `references.tenant_field` of a foreign key, and the
  scope keys of an association that pair the table with a tenant column, in the domain and in every
  domain nested in `writes.relationships`. Two schemas over one table are one table, and so
  are names that [may mean one table](#names-of-a-table): `app.rates` and `rates`.
- Everything else holds as before: required conditions, the scope of a command, rules, expected
  counts and references to rows of other tables.
- With a `tenant_binding`, the tenant of the database context is compared with that of the engine
  as for every write (`db_context_tenant_mismatch`).
- In a graph, each node goes by its own domain. A child with a tenant column is limited to the
  tenant. One without needs the mark too, unless a parent is limited to the tenant.
- An operation in a batch goes by its own domain as well: a mark never covers another table.
- Reads are the same with and without it.

### Names of a table

The tables that a domain reads and writes have bare names, and the connection finds their database
schema. A schema that no association reaches, and the `references.relation` of a foreign key, may
write it out: `public.orders`. Such a declaration counts for `orders`, and so does one in another
letter case, which SQLite, DuckDB and some MySQL servers read as the same table. `sales.orders` and
`archive.orders` are two tables. If both are declared, but not with the same tenant column, a read
through the join table `orders` is refused if it is limited or joins rows that have a tenant:
`invalid_domain`, with the code `ambiguous_join_table_tenant` in its details. Declare the one that is meant.

### Tables without a tenant on the way

A table with a tenant that a path reaches through owned rows without one is compared with
the nearest row before it that has a tenant, whether or not the query has a tenant. If a
line of an order of tenant 1 points to an item of tenant 2, the order shows no item, also
to a report over all tenants. This holds for joined fields, filters,
`exists`, collections, association aggregates and after `retarget`. A root without a
`tenant_field` has nothing to compare with.

A right or full join also returns the joined rows that no root row leads to. Without a
tenant these are the rows of all tenants, each as a row of its own and never beside the
order of another tenant.

### Two tenant columns

A domain may have two tenant columns: its `tenant_field`, and another one in
`writes.scope.tenant`, such as a site. Where the host limits a read on one of them, every
joined table and join table with a `tenant_field` that stores that column is held to the row
that the query starts from, whichever of the two the table declares. A read limited to a
tenant and a site shows the customer, the lines and the tags of that site only. This holds
for joined fields, filters, `exists`, collections, association aggregates and what follows a
retarget.

- A column that the host does not limit stays free: limited to the tenant alone, the read
  shows the rows of every site.
- A joined table without the other column is held to the one that it declares.
- A joined table that declares no `tenant_field` is shared by all tenants, whatever its
  columns are called.
- A table's own key is no tenant column: an order may name another site as its destination.
- The limits are the host's: `required_filters`, a required predicate and the engine's
  tenant. A filter of the caller on the site limits the query's own rows only.

### Reading from a shared table

A domain may start on a shared table, such as a list of all products, and join other shared tables. It
needs no tenant. It cannot join a table that has one: such a domain does not load, for host code
either. To see what a tenant ordered, start on `orders` and join `products`, or retarget to it:

```perl
my $engine = Selecto::Engine->new(domain => $orders, adapter => $adapter, scope => {tenant => 7});
$engine->all($engine->query->select('id', 'product.name'));
$engine->all($engine->query->retarget('product')->select('id', 'name'));    # what tenant 7 ordered
```

### Describe every join table

A join table (`through`) needs a schema in the domain. Without one nothing says whose rows it holds,
so a read that uses it is refused with `missing_tenant_scope` (403) before any SQL is sent. This holds
for every form of a read: a join, a filter, `exists`, a collection, an aggregate, a retarget, a
nested query.

```perl
# products and tags are shared; product_tags has a row for each tenant's tag on a product
schemas => {
    tags         => {...},
    product_tags => {
        source_table => 'product_tags', primary_key => 'id', tenant_field => 'tenant_id',
        fields  => [qw(id tenant_id product_id tag_id)],
        columns => {map { $_ => {type => 'integer'} } qw(id tenant_id product_id tag_id)},
        associations => {},
    },
},
```

- With its `tenant_field` the join table is limited to the tenant.
- A schema without a `tenant_field` says that all tenants share the rows. Selecto takes that as given:
  leave it out only where the table has no tenant column. `"tenant_field": false` says the same in so many
  words, on any joined table, and [the check](domain-check.md) lists the tables that say nothing.
- That the association starts from a row of a tenant says nothing about the join table. Two tenants may
  have an order 1, and a link row of another tenant may name an order of this one.
- Scope keys do without a schema, if they pair the `tenant_field` of the table that the association
  starts from (`source_scope_key`) with a column of the join table (`through_scope_key`).
- A domain made in code, without schemas, describes the tables that it joins.

## A row refers to its own tenant

Each row refers only to rows of its own tenant: a row of tenant 7 never to one of tenant
8. With one tenant for the write, that follows from the limit. A host may also limit a
write to several tenants, such as `tenant_id` in 7 and 8, or set no limit. Then the row
itself says its tenant:

- A new row has the tenant that the write gives it.
- An update compares the tenant column of the stored row in the statement. One update
  may change rows of both tenants, each with a reference of its own.
- A child without a tenant column has the tenant of the nearest row above it that has
  one. A child with a tenant column must have the tenant of its parent.

A reference to a row of another tenant is refused with `cardinality_mismatch`, like one to a
row that does not exist. If nothing says which tenant a row has, the write is refused with
`missing_tenant_scope`. A null is no tenant: a new row without one refers to no row of a
tenant.

The `where` of an association says which rows a read shows. It does not keep a write from
referring to another row of its own tenant. Where `conditions` choose between tables by a
type, the row has to be in the table of its type.

A new row may refer to itself, such as an employee who is their own manager: the write gives
the same key twice, and the row has its own tenant.

A table that all tenants share has no tenant column. The row must exist, but no tenant is
compared. Rows of such a table have no tenant either: without a limit of the host, their
references are not checked.

The rows that a write refers to have to stay as they were until its commit:

- On MySQL and MariaDB the write locks them until then (`FOR SHARE`, on MariaDB `LOCK IN
  SHARE MODE`). Another transaction that would move or delete such a row waits. The
  database user needs only the `SELECT` privilege on the other table. Two transactions
  that wait for each other end with `database_deadlock_detected` for one of them: repeat
  that write.
- SQLite lets one transaction write at a time.
- On PostgreSQL Selecto takes no lock, as that needs the `UPDATE` privilege on the other
  table. So another transaction can move or delete the row after the check. The host's own
  transaction in `REPEATABLE READ` also reads old rows: if plain SQL moved the row after
  that transaction began, the write is stored although the two never overlapped. A foreign
  key over tenant and id in the database closes both, also for transactions outside
  Selecto. A foreign key on the id alone does not:

  ```sql
  ALTER TABLE items ADD UNIQUE (tenant_id, id);
  ALTER TABLE orders ADD FOREIGN KEY (tenant_id, item_id) REFERENCES items (tenant_id, id);
  ```

  The two tenant columns have to compare letter case: to a foreign key on `citext`, or on a
  collation that ignores case, `acme` and `ACME` are one tenant, so it lets plain SQL move the
  row from one to the other.
- DuckDB does not notice that two transactions at once write rows that depend on each
  other, even with a foreign key. Write from one connection at a time.

## Two tables with one primary key

A user and its profile may have the same primary key, joined by an association between the
two. A user may be missing, but the key is never that of another tenant's row: such a write
is refused with `cardinality_mismatch`. If each tenant numbers its own rows, so that both
tables are keyed by tenant and id, name the two tenant columns on the association as
`source_scope_key` and `target_scope_key`, and the check does not apply.

The `cardinality` of the association makes no difference: two primary keys pair single rows,
also where it says `many`.

If the domain declares no tenant for the other table, its row of that key may be another
tenant's. A new row, or another key for a stored one, is then refused with
`invalid_domain`, unless the domain says whose the rows are:

- `"ownership": "owned"` on the association, or on the write relationship of that name: each
  row of the other table belongs to the written row. This is for a table without a tenant
  column. If the table declares its tenant, its rows say whose they are: `owned` changes
  nothing then, and the key of another tenant's row is refused.
- `tenant_field` on the schema of the other table: it has a tenant column.
- `"tenant_field": false` on the schema of the other table: all tenants share it.
- A foreign key on the primary key with `"tenant_field": false`: all tenants share the
  other table, and the row that it names must exist before this one.

These writes need no such statement:

- An update that sends the id of its row back, where the filter names that id and the id is a
  number or a uuid.
- A child whose key the graph takes from its parent.

An upsert is a new row for this rule, also if it finds a stored one and updates other fields:
that is known only when it runs.

An association that joins the primary key to another column of the other table, such as a badge
to its `user_id`, requires no row there unless a foreign key says so. A row with that key must be
of the same tenant.

## A row keeps its tenant

A write never moves a row to another tenant. The rows that belong to it would stay behind with
the old tenant. This holds for every host, also for one that gives no tenant or allows several,
and also if nothing belongs to the row.

- An update that sets the tenant column gets one more condition: `tenant_id = 7` if it writes
  7. A filter of the caller on the tenant does not replace it. A form may send the tenant back
  unchanged. A write that names another tenant finds no row and fails with
  `cardinality_mismatch`, or skips the row if it may change any number of them.
- The tenant is compared byte by byte, whatever the collation of the column: `ACME` is not
  `acme`. In a column of type `uuid` on PostgreSQL and DuckDB, capitals make no other tenant. On
  MariaDB, and in a text column such as `CHAR(36)` on MySQL, they do: such a write finds no
  row.
- The value has to be a plain one. An expression is refused with `tenant_mismatch` before
  anything is written. A null is the same value again for a row whose tenant is null; for any
  other row it is refused, and so is a tenant for a row without one.
- An upsert changes the row that it finds only if that has the tenant of the write already.
  This holds if the upsert updates the tenant column, and if the column is in the conflict
  target, where a collation may find the row of another tenant. A host with a limit still puts
  the tenant column into the conflict target, as for every upsert under a limit.
- Only the declared `tenant_field` counts. A second column, such as a site, may change.

There are two ways to move a row on purpose, both for the host's own maintenance only:

- Your own SQL, together with every row that belongs to the row.
- A domain of its own that does not declare the tenant. There the column is a field like any
  other. Such a domain has no tenant limit at all, so never use it for a public route.

## The host's own queries

The host can write a query inside another one itself, with `with_cte`, `with_recursive_cte`,
`subquery_join`, `lateral_join`, `compare_any`, `compare_all` or a set operation. It keeps to the
same rule. Rows of two tenants never stand beside each other or decide about each other, and no
setting of a domain permits it. A query over a tenant's table inside a query over a tenant's table
needs one of these:

- One tenant, the same, in the limits of both.
- A comparison of the tenant columns, in the join, in the correlation or as the compared value.

```perl
# Refused: a maker of another tenant could have the same id.
$query->subquery_join( maker => $makers, $names, columns => [qw(id code)],
    on => [ { left => 'maker_id', right => 'id' } ] );

# Right for every tenant of the list. $names selects tenant_id too.
$query->subquery_join( maker => $makers, $names, columns => [qw(id tenant_id code)],
    on => [ { left => 'maker_id', right => 'id' }, { left => 'tenant_id', right => 'tenant_id' } ] );
```

Anything else is refused with `missing_tenant_scope`: by a key only, where the host lists several
tenants or none. A CTE joins on one pair, so there take a `subquery_join`. Also:

- A table that all tenants share is no way around it. A query over products that a tenant's makers
  decide counts as a query over makers. Two tenants' tables beside one shared table are compared
  with each other through it, so they need one tenant.
- `intersect` and `except` compare the rows of all parts. Select the tenant column at the same
  place in each. A union compares nothing.
- The step of a recursive query joins the rows found before it, by one pair, so it needs one tenant.
- A total over the whole inner query, without groups and correlations, is free, and so is a query
  over a table that all tenants share.
- Tenants compare as in a join of the domain: byte for byte, but on PostgreSQL under the collation
  of the column. See the [database notes](databases.md).

## Rows that belong to a parent

A table without a tenant column can still hold a tenant's rows: the lines of an order. The
domain says so on the association, with `ownership => 'owned'`. A query inside another one on
such a table is held to the tenant by its parent only. This holds for a named query,
`with_cte`, `subquery_join`, `lateral_join`, `compare_any`, `compare_all` and the parts of a set
operation. Two forms do it.

- Start the inner query on the parent, with its tenant, and reach the rows through the association.
- Compare the rows with the key of the parent's row beside them:

```perl
my $lines = Selecto::Query->new->select('order_id')->where( $E->eq( item => 'pen' ) );
$engine->query->where( $E->compare_any( eq => 'id', $lines_domain, $lines ) )->select('id');
```

The second form also holds for a chain: an order, its lines, and the notes of a line. Where the
association has scope keys, compare those too.

Any other comparison is refused with `missing_tenant_scope`, also where the engine has one tenant.
`item_id` of an order and of a line may be equal in two tenants, and the line could be the other
tenant's. A part of a union stands beside nothing, so there only the first form works.

A table without a tenant column that no association declares as owned counts as shared by all
tenants. The domains that count are those of the inner query and of the queries around it.

## Self-joins

A domain may join its own table again through an association, such as an employee's manager.
The joined schema is a separate definition with its own rules.
The domain's `required_filters` limit the root table only; they are not carried over to the second visit.
The tenant limit always holds on both visits, and both `source` and the joined schema must declare the same `tenant_field`.

If the second visit needs the same condition as a root required filter, repeat it on the association with `where`.
That condition stands in the join's `ON` clause alongside the key and tenant checks.

```perl
my $employees = Selecto::Domain->parse({
    schema_version => 1,
    name           => 'Employees',
    source         => {
        source_table => 'employees',
        primary_key  => 'id',
        tenant_field => 'tenant_id',
        fields       => [qw(id tenant_id name active manager_id)],
        columns      => {
            id         => { type => 'integer' },
            tenant_id  => { type => 'integer' },
            name       => { type => 'string' },
            active     => { type => 'boolean' },
            manager_id => { type => 'integer' },
        },
        associations => {
            manager => {
                queryable   => 'manager',
                owner_key   => 'manager_id',
                related_key => 'id',
                cardinality => 'one',
                where       => { active => JSON::PP::true },
            },
        },
    },
    schemas => {
        manager => {
            source_table => 'employees',
            primary_key  => 'id',
            tenant_field => 'tenant_id',
            fields       => [qw(id tenant_id name active)],
            columns      => {
                id        => { type => 'integer' },
                tenant_id => { type => 'integer' },
                name      => { type => 'string' },
                active    => { type => 'boolean' },
            },
        },
    },
    required_filters => [ [ 'eq', 'active', JSON::PP::true ] ],
});
```

Here `required_filters` limits the root `employees` rows to active employees, `where` limits the joined `manager` rows to active managers in the `ON` clause, and `tenant_field` keeps both within the same tenant.
