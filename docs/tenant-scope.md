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

A join table (`through`) between two relations is limited to the tenant as well, if a schema of the
domain declares its `tenant_field`. Declare one for every join table that has a tenant column.
Its tenant must be that of the rows it joins, also where the engine has no tenant.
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
declares its `tenant_field` too: without it, any required predicate makes a read
of a relation that declares one `missing_tenant_scope`, unless the engine has the
tenant ([migration notes](migration.md#a-limited-domain-declares-its-tenant)).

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

### Reading from a shared table

A shared table may join tables that have a tenant. A public surface (the HTTP API, the Explorer, the
SPA, canned pages, co-domain lookups) needs the tenant on the engine for a read that reaches one:

```perl
# products has no tenant_field, orders has one
my $open = Selecto::Engine->new(domain => $products, adapter => $adapter);
$handler->query($open, {select => ['id', 'name']});            # every product
$handler->query($open, {select => ['id', 'orders.total']});    # missing_tenant_scope (403)

my $engine = $open->with_scope(tenant => 7);
$handler->query($engine, {select => ['id', 'orders.total']});  # the orders of tenant 7
```

The read is refused before any SQL is sent, wherever the statement names the table: in a selected
field, a filter, an order, a group, an aggregate, a collection, a segment, a required condition of
the domain, or as the bridge between two shared tables. A request for no rows is refused too. An
engine that your own code reads through directly (`$open->all(...)`) reads every tenant, as before.

### Describe every join table

A join table (`through`) needs a schema in the domain. Without one nothing says whose rows it holds,
so a read that uses it is refused with `missing_tenant_scope` (403) before any SQL is sent, if the
engine has a tenant, if your code limits the query to a tenant, or if the read is public. This holds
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
  leave it out only where the table has no tenant column.
- That the association starts from a row of a tenant says nothing about the join table. Two tenants may
  have an order 1, and a link row of another tenant may name an order of this one.
- Scope keys do without a schema, if they pair the `tenant_field` of the table that the association
  starts from (`source_scope_key`) with a column of the join table (`through_scope_key`).
- A domain made in code, without schemas, describes the tables that it joins.
- Your own code without a tenant reads as before.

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
