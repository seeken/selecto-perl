# Query features

Set operations across domains, nested queries and tenants, `date_trunc`,
statistics, quantified comparisons, JSON path tests, lists of related values
and the typed value helpers. `$E` is `'Selecto::Expression'`. An adapter that
cannot give the semantics below refuses with `unsupported_feature` before any
SQL is sent; none of them approximates.

| Feature (capability) | PostgreSQL | DuckDB | MySQL | MariaDB | SQLite |
| --- | --- | --- | --- | --- | --- |
| Operand on another domain (`set_operations`) | yes | yes | 8.0.31 | 10.3 | yes |
| `intersect`, `except` with `all` (`set_operations_all`) | yes | yes | 8.0.31 | 10.5 | no |
| `date_trunc` (`date_trunc`) | yes | yes | UTC only | UTC only | no |
| Statistics (`statistical_aggregates`) | yes | yes | yes | yes | no |
| `compare_any`, `compare_all` (`quantified_comparison`) | yes | yes | yes | yes | no |
| `json_exists` (`json_exists`) | yes | yes | 5.7.8 | 10.2.3 | with JSON functions |
| Lateral join without correlations (`lateral_join`) | yes | no | 8.0.14 | yes, as a derived table | no |
| `related_values` | yes | without `order_by` | yes | yes | without `order_by` |

## Nested queries and tenants

A CTE, recursive CTE, lateral join, subquery join, set operand or quantified
subquery is a nested query. When the query around it is limited to a tenant
and the nested query's domain declares a tenant field, the nested query must
be limited to the same tenant on its own field, whose name may differ. It is
never given the tenant. [Migration notes](migration.md#nested-queries-name-their-tenant)
show the change for each call.

| Nested query | Result |
| --- | --- |
| limited to the same tenant, or to some of the outer query's tenants | accepted |
| no tenant | `missing_tenant_scope`; the message names the call, the domain, its tenant field and the fix |
| another tenant, or more than the outer query's | `mixed_tenant_scopes` |
| outer limit that names no tenant (a predicate on another field) | `missing_tenant_scope` |
| a limit on a tenant field, of either query, that is not `eq` or `in` and leaves more than one tenant | `missing_tenant_scope` |
| nothing it reads declares a tenant field, or has a field with the name of the outer tenant field | accepted: a shared table |
| a domain without a tenant field that reaches a relation with one | that relation is limited to the outer tenant, or refused |
| a domain or a relation without a tenant field, but with a field of the outer tenant field's name | `missing_tenant_scope` |
| only the nested query is limited to a tenant | accepted; the root of the outer query stays open |
| no tenant, beside another nested query or operand that has one | `missing_tenant_scope` |
| another tenant than a nested query or operand beside it | `mixed_tenant_scopes` |

One tenant holds for the whole statement. The tenants that the host gave any
nested query, at any depth, or any operand are held against every other nested
query and operand that reads a relation with a tenant field, and against the
relations with one that the outer query reaches past a table without. A part
without the tenant is refused. Only a declared member is given it.

```perl
# $orders7 is limited to tenant 7, $orders is not
$labels->with_cte('a', $orders7, $sums, join => $by_label)
    ->with_cte('b', $orders, $sums, join => $by_label);    # missing_tenant_scope
```

The root of the outermost query is not held to what it nests, nor is that of an
operand to what the operand itself nests: the other operands are.

Bind the tenant in one of two ways:

```perl
my $archive = Selecto::Engine->new(domain => $archive_domain, adapter => $adapter,
    scope => {tenant => 7});
$orders->union(sub { $archive->query->select('number', 'total') });

$orders->union($archive_domain->with_required_predicate($E->eq('account_id', 7)),
    Selecto::Query->new->select('number', 'total'));
```

`with_required_predicate` replaces a predicate that the domain already has. For such
a domain use the engine, or pass `$E->all($domain->required_predicate, $tenant)`.

A filter in the nested query itself does not count. A required predicate on the
tenant field does, as `eq` or `in`. Every condition on the field counts, and
several lists admit what they have in common. If that is one tenant, it is the
limit, whatever other conditions name the field: they can only remove rows. So an
engine's tenant 7 settles `tenant_id = 7 OR public = 1`. Otherwise a condition of
another form (a range, `<>`, `NOT`, an `OR`, a test for NULL), alone or beside a
list, is refused even where it admits the same rows: write the tenants as `eq` or
`in`. So are lists with no tenant in common. Conditions on other fields are free. Values are compared by the column's declared type, so `7` and
`'07'` are one tenant on an integer column, `7` and `7.0` on a decimal one, and
a uuid in either letter case.

The outer query is limited by its engine's tenant, `require_tenant_filter`, a
read context, or a required predicate of its domain. Which column names the
tenant is never guessed: when the outer domain declares no `tenant_field` and
only a filter or predicate limits it, a nested query that reads a
tenant-scoped relation is refused, bound or not. So is a tenant-scoped
relation that the outer query reaches itself, by a join, `exists`, a related
read, a member or a retarget. Any required predicate counts, also one such as
`status = 'active'` that names no tenant: nothing tells the two apart. Declare
the field, or give the engine the tenant. A domain without the field that reaches such a
relation does not load; see
[migration notes](migration.md#unsafe-domains-do-not-load).

Everything the nested query names counts: its root, also when `retarget` moves
the result elsewhere, and its own nested queries. What only its domain reaches
(a join, a step or the target of a retarget, a related read) is limited to the
outer tenant or refused.

A domain may have two tenant columns, its `tenant_field` and the field of
`writes.scope.tenant`. When the outer query is limited on both, a nested query
on a table with both columns needs a limit on both. Columns pair by the role
they are declared in, whatever their names: `tenant_field` with `tenant_field`,
and the write-scope field with the write-scope field. They never pair by value:
site 7 is not tenant 7. A domain with one tenant column pairs it with the column
of the same name, or else with the `tenant_field`. The query is refused when
that does not settle it: two domains that give one name different roles, a
tenant joined to a site by an association, or a site declared without the tenant
beside it where the outer query limits both. Each column is settled on its own.

Nothing is limited on a column because of its name. A nested query on a domain that
declares its tenant needs its limit there, and another column with the name of the
outer tenant field changes nothing. Where organisations have the `tenant_field`
`id`, a nested query on orders needs its limit on `org_id`, not on the `id` of an
order.

A relation that a nested query reaches (a join, `exists`, a related read, a step or
the target of a retarget) has the same rows there as in a plain join from a query
of that tenant. It is limited on the tenant field that it declares, and never on a
column because of its name. Customers may have the `tenant_field` `company_id` and
shipments the `tenant_field` `owner_id`, with the carrier in a `company_id` of
their own: the shipments are limited on `owner_id` only. Declared members are
limited the same way.

A domain or relation that declares no tenant, but has a field with the name of a
column that the query around it is limited on, is refused in a nested query, for
nothing tells what the field is. Declare the tenant field of that table, and limit
a nested domain on it. If the field is something else, declare the one that is the
tenant, or leave the field out where every tenant may read all rows. A primary key
does not count, unless the table is the limited one itself. A nested domain that
the host limited on the field all the same, to the outer tenant, is accepted.
Where the field has the name of the outer `writes.scope.tenant` field, a site, leave
it out, or declare it as `writes.scope.tenant` of the nested domain, beside its
`tenant_field`, and limit both. The
relations of the outermost query and its declared members are read as its domain
declares them. So are the relations of a set operand that is limited on that
column itself.

A relation can declare one tenant column. A second one, such as a site, does not
limit it, in a plain join or in a nested query: under tenant 7 and site 5 it has
the rows of all sites of tenant 7. Add a condition on the site where you need one.
A nested domain that declares only its tenant is read in the same way.

Do not declare a site column as the `tenant_field` of another domain, under any
name. A single declared column is read as the tenant, so a query of tenant 7
accepts and limits that domain by site 7. Declare the table's tenant as
`tenant_field` and the site as `writes.scope.tenant`, as in the other domains.

A shared table whose columns have other names than the tenant field around it is
outside these rules. Nothing tells that it has a tenant, so declare the one it has.

The check runs when the nested query is added, if the outer tenant is known by
then (for a quantified subquery in `where`, and any that a callback builds), and
always when the query
compiles, against every query around the nested one and beside it. Members and associations
declared by the domain inherit the tenant. So does the one-argument form
`union($query)`, whose operand reads the same bound domain as the query it
joins. A query that a member builder runs itself is a query of its own and is
not limited by the one being built.

A RIGHT or FULL join keeps rows of a tenant-scoped relation that match nothing.
The outer limit applies to them as it is, whatever its form: under
`tenant_id = 7 OR tenant_id IS NULL`, rows without a tenant stay.

Set operands are siblings: a tenant bound to any operand, or to a query that an
operand nests, holds for all others, whatever their order. An ordinary filter on
an operand or a nested query binds nothing.

A query runs on engines of the domain that it was built for, and on no other:
see [queries stay on their domain](migration.md#queries-stay-on-their-domain).
A nested query from another engine must also have the same mode, and the same scope
and required filters given to the engine, as the one around it. The required
predicates of the two domains may differ as long as the tenant is the same.
Under `require_tenant_filter` or a read context, a query on a shared table
must come from an engine with the same tenant as its scope
(`scope => {tenant => 7}`) and the same other filters.
In strict mode every nested query on a domain of its own is an ad hoc source
and is refused with `ad_hoc_source_forbidden`, even when the domain is the
query's own; a strict engine's query cannot become an operand of a permissive
one either.

## Set operations

```perl
$query->union($domain, $operand, all => 1);
$query->intersect(sub { $engine->query->select('id') });
$query->except($operand);                    # an operand on this query's domain
```

- The operand compiles on its own domain, with its required predicate, tenant
  and field checks.
- Operands select the same number of columns. Declared types must be
  compatible by position: numbers with numbers, and otherwise string, uuid,
  boolean, date, naive timestamp, instant (`utc_datetime`, `epoch_datetime`)
  and JSON each only with itself. `cast` converts. A type no declaration gives
  (a window function, for example) is left to the database. The one-argument
  form does not check types.
- Operands cannot have their own order or limit. `order_by`, `limit` and
  `offset` after the operation apply to the combined rows, and the names are
  the first operand's.
- Operations apply left to right on every database. A nested operand keeps its
  grouping: `$a->except($domain, $b->union(...))`.
- `all` keeps duplicates: `intersect` the smaller of the two counts, `except`
  the difference. NULLs are equal to each other, as in SQL.
- A CTE inside an operand is visible only to that operand, also when it has the
  name of a table that another operand reads.
- The domain of every operand counts toward `max_expression_nodes`. With the
  default limits a compound takes about 40 operands on domains of their own.

## date_trunc

`$E->date_trunc($unit, $field, timezone => $zone)`, with `second`, `minute`,
`hour`, `day`, `week`, `month`, `quarter` or `year`.

- The result is a timestamp of the operand's kind. An instant stays an
  instant, so a driver shows it as the database does and not as local text; a
  naive timestamp or a date gives a naive timestamp.
- An instant is truncated in `timezone`, else in the zone of the read:
  `use_timezone`, the adapter's default, then the database session.
- Weeks start on Monday. Days and longer units start at local midnight, also
  across a daylight saving change. The two passes of a repeated hour are two
  hours.
- A literal compared with a truncated instant (`eq`, `in`, `between` and the
  others) is read in the zone that truncated it, unless it has an offset.
- The operand is a field, or `epoch_datetime` of one. `timezone` is refused
  for naive timestamps and dates, and `second`, `minute` and `hour` for dates.
- MySQL and MariaDB read in UTC only and refuse another zone. SQLite has no
  timestamp type to return; use `datetime_format` there.

## Times as values

A time that is compared with an instant, or stands beside one in a `coalesce`,
`case`, `lag`, `lead` or set operation, is read by one rule on every database:

- Text with a `Z` or an offset names that instant.
- Other text, a typed `utc_datetime` literal without an offset, text in a column
  that is cast to `utc_datetime`, a naive timestamp and a date (its midnight) are
  read in the zone of the read: `use_timezone`, the adapter's `default_timezone`,
  then the database session. SQLite, MySQL and MariaDB read in UTC.
- A `utc_datetime` column declared `storage => 'naive_utc'` holds UTC. A
  `TIMESTAMP` column without that declaration is read in the zone of the session,
  as PostgreSQL and DuckDB do themselves.

It holds for a stored or computed field, a `coalesce`, `case` or `cast`, `min` and
`max`, a column of a CTE, subquery join or lateral join, and their order. Two
times that are stored in different ways compare as instants. Stored alike they
compare as they are, and a filter converts its value and not the column, so an
index on the column serves. On SQLite, where a `utc_datetime` is text, that is an
index on `DATETIME(column)`, which serves an order too from SQLite 3.49.0 on. Run
`REINDEX` when SQLite moves from an older version to that or a later one. A fraction of a
second counts there as well, and is shown without trailing zeros.

A local time that comes twice in autumn is its second pass, in standard time, and
one that spring skips goes by the offset before the change. Give an offset to say
which is meant, or use `on` for the whole period. A date is the start of its day:
where a clock change repeats midnight, the first of the two. `date_trunc` is the
exception, for the database gives the second.

A computed field, `coalesce` or `case` made of fields shows the local time of the
read, as a field does. One with a typed literal or a cast to `utc_datetime` in it
is a true timestamp with a zone, which the driver shows as the session does. As
text, in `concat` or a cast, and cast to a date, both give the local reading.

A query that groups by such a value groups by what it shows, and sees one instant
for each group: in the repeated hour, its second pass.

## Statistics

`stddev_samp`, `stddev_pop`, `var_samp` and `var_pop`; `stddev` and `variance`
are the sample forms on every database. NULLs are skipped. One value gives
NULL for the sample forms and 0 for the population forms, and no values give
NULL for all four. They also work in `window(...)`. PostgreSQL returns exact
numerics for exact input; the others return doubles. MariaDB would round the
result to the scale of its input, so its argument is cast to a double.

## Quantified comparisons

```perl
$query->where($E->compare_all('gt', 'total', $domain, $returned_totals));
$query->where($E->compare_any('eq', 'id', sub {
    my ($engine) = @_;    # of $query
    return $engine->query->select('id');
}));
```

- `where`, `select`, `group_by` and `order_by` call the callback, with the engine
  of their query.
  Elsewhere pass a domain and a query.

- Operators are `eq`, `ne`, `gt`, `gte`, `lt` and `lte`. The subquery selects
  exactly one column of a compatible type and cannot read the outer row. It
  may have its own order and limit.
- No rows: ALL is true and ANY is false, also when the left side is NULL.
- A NULL among the rows makes ALL unknown unless some row already fails it,
  and ANY unknown unless some row already matches. Unknown does not match.
- Instants compare as points in time, never as local text. Against an instant
  the subquery selects an instant field, its `min` or `max`, a value that is an
  instant, or a `date_trunc`.
- `field_references` reports the left field only: the subquery's fields belong
  to another domain. `validate_references(..., public => 1)` refuses the
  expression. Bounded results, `select_for_update` and a domain's required
  predicate refuse it too.

## json_exists

`$E->json_exists($field, \@path)` on a `json` or `jsonb` field.

- True when the path exists, whatever its value, JSON null included. False
  when it is missing or the column is NULL, so the negation matches both.
- Segments follow the rules of `json_text`: letters, digits and underscores.
  They are bound, never SQL or jsonpath. In both, a number is an array index or
  an object key, whichever the document has; other databases than PostgreSQL
  allow four numeric segments in one path.

## Lateral joins without correlations

`lateral_join($name, $domain, $query, type => ...)` with no `correlations`
joins every parent row with the same child rows. `left` keeps a parent when
there are none, `inner` and `cross` drop it. `correlations => {}` is refused,
since it is more likely a mistake. An uncorrelated child may contain set
operations; a correlated one may not.

## related_values

`$E->related_values($association, $field, order_by => [['id', 'asc']])` is a
`related_collection` of one scalar field, without the records: `['a', 'b']`.
Filters, order, limit, cursor, row caps and value decoding are the same, NULLs
are kept, and a parent without children has `[]`.

## Computed columns in association filters

`where` of an association and `through.where` may name a computed column of the
table they filter. The query contains its expression, since no table stores the
column. This holds for joins, related collections, `exists` and
`association_aggregate`. Here an order that heads a group is linked to itself,
and that link is left out:

```perl
# leg_link.columns
self_gap => { type => 'integer', computed => { kind => 'expression', expression =>
    ['coalesce', ['subtract', ['field', 'id'], ['field', 'parent_id']], ['literal', 1]] } },

# orders.associations
legs => { to => 'legs', cardinality => 'many', join => 'left', through => {
    schema => 'leg_link', from => { id => 'parent_id' }, to => { id => 'order_id' },
    where  => [['ne', 'self_gap', 0]] } },
```

## One row for each owner

`cardinality => 'one'` says that there is one row at most; it does not make it
so. `unique_by` checks writes and tolerates duplicates that are stored already.
If several rows match, a left join repeats the owner, and counts, sums and pages
are wrong.

To choose one row, let the association lead to a derived table with `per`,
`order_by` and `limit => 1`:

```perl
# schemas
current_settings => {
    primary_key => ['client_id', 'group_id'],
    columns     => { id => { type => 'integer' }, client_id => { type => 'integer' },
                     group_id => { type => 'integer' }, terms => { type => 'string' } },
    query       => {
        from     => 'customer_settings',
        select   => ['id', 'client_id', 'group_id', 'terms'],
        per      => ['client_id', 'group_id'],
        order_by => [['priority', 'desc'], ['id', 'asc']],
        limit    => 1,
    },
},

# quotes.associations
setting => { to => 'current_settings', cardinality => 'one', join => 'left',
             on => { customer_id => 'client_id' }, where => [['eq', 'group_id', 4]] },
```

Each quote appears once, with the first setting in that order or with none. End
`order_by` with a unique column such as the primary key; without it, the database
chooses among equal rows. A column of `per` or `order_by` need not be selected.
A derived table may name a computed column of the table in `from` wherever it may
name a stored one. A computed column that needs an association, such as an
`association_aggregate`, is refused there with `unsupported_feature`.
Name every column that `where` or `on` compares in `per`, otherwise a row of
another group may be the one that is kept. The checker answers
`derived_key_not_unique` if two rows may have the declared key.

The adapter must have `window_functions`. There is no other key for this in the
domain format, and `join_strategy` of version 2 has no successor.

### How PostgreSQL finds the row

The general form numbers all rows of the table in a CTE, with `ROW_NUMBER`, and
joins the first of each group. PostgreSQL then reads and sorts the whole table
for every query, even for a page of 50 quotes. Where the association asks for one
group only, it looks for that row instead:

```sql
LEFT JOIN LATERAL (
  SELECT ... FROM customer_settings AS b
  WHERE s0.customer_id = b.client_id AND b.group_id = $1
  ORDER BY b.priority DESC, b.id ASC LIMIT 1
) AS j_setting ON TRUE
```

Both forms give the same rows. The lateral join is used if all of this holds:

- The association has `cardinality => 'one'`, a left or inner join and no
  `through`.
- `query` has only `from`, `select`, `where`, `per`, `order_by` and
  `limit => 1`, without aggregates, and `from` is not a derived table.
- Every column of `per` is a stored column with one value for each owner: from
  `on`, from an `eq` in `where` of the association (a value, `context` or `this`)
  or of the query, or from the tenant. An `eq` on a date with time does not count.

A condition of the association on a column that is not in `per` stays outside. It
asks about the row that was chosen and does not choose another. Every other shape,
`exists` and related collections keep the CTE. So do the other databases: SQLite,
MySQL and MariaDB always, and DuckDB because it gains nothing.

**Create an index on the columns of `per`**, here `(client_id, group_id)`. Without
it, PostgreSQL reads the table once for each owner: a page of 50 takes longer than
with the CTE, and a count, filter or order over many owners can take minutes. With
it, a page is fast. A query that needs the row of every owner still takes longer
than with the CTE, about three times in our measurement with 100,000 owners.

## Value helpers

`coalesce`, `nullif`, `case`, `cast`, `json_text`, `add`, `subtract`,
`multiply` and `divide` build the AST of `value`, so validation and SQL are the
same. A plain string is a field path; text is `$E->literal('text')`. `nullif`
becomes a `CASE`, and compares a field with a field or a literal.

Text stays text: `$E->literal('00701')` comes back as `00701`. A string that
looks like a number is read as one only beside operands that are numbers, as in
`coalesce('total', $E->literal('1.50'))`, and in arithmetic. A Perl number is a
number: `$E->literal(0)`. To name the type, give the operand as an AST,
`['literal', '00701', 'string']`. In an AST passed to `value`, a literal of
digits without a type is a number, as before.

## Public requests

None of these can be reached from request input. The HTTP handler, Explorer,
SPA and remote queries build expressions from their own lists of operators,
aggregates and options, and the filter and value ASTs gained no operator.
Hosts use these features in code, where the query is trusted.
