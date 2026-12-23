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
whatever the column's collation; see the [database notes](databases.md).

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
  domain nested in `writes.relationships`. Two schemas over one table are one table. Names are
  compared as written: a foreign key that names `app.rates` is not taken for `rates`.
- Everything else holds as before: required conditions, the scope of a command, rules, expected
  counts and references to rows of other tables.
- With a `tenant_binding`, the tenant of the database context is compared with that of the engine
  as for every write (`db_context_tenant_mismatch`).
- In a graph, each node goes by its own domain. A child with a tenant column is limited to the
  tenant. One without needs the mark too, unless a parent is limited to the tenant.
- An operation in a batch goes by its own domain as well: a mark never covers another table.
- Reads are the same with and without it.
