# Check your domains before an update

From 0.6.0 a domain that could show the rows of one tenant to another does not load. This page finds
those domains first. The command reads the files and prints what to change. It opens no database, sends
nothing, runs none of your code and writes no file.

## 1. Get the command

It needs the Perl and the modules that your application has with Selecto. Leave the installed Selecto
as it is, and take the new version beside it:

```
git clone git@github.com:seeken/selecto-perl.git selecto-check
cd selecto-check
git checkout <the version to check>
perl -Ilib bin/selecto-domain check --tenant-paths /path/to/domains/*.json
```

`-Ilib` takes the rules from this folder. An installed version has the same command as `selecto-domain`,
with its own, older rules.

## 2. Get the domains as JSON

Skip this if your domains are JSON files. For a domain that is written in Perl, write out what your
application loads today, with the Selecto that it uses today:

```perl
use Cpanel::JSON::XS ();
my $domain = MyApp::Domains->orders;    # what your code gives to Selecto::Engine
my $contract = $domain->contract_json;
$contract->{source}{tenant_field} //= $domain->tenant_field if defined $domain->tenant_field;
open my $out, '>:raw', '/tmp/domains/orders.json' or die $!;
print $out Cpanel::JSON::XS->new->utf8->canonical->convert_blessed->encode($contract);
close $out or die $!;
```

If your code adds the tenant with `with_tenant_field`, also declare that column in the domain: the new
version checks the domain when it loads, before your code can add it. For a domain made with
`Selecto::Domain->new` the document leaves out its join tables, so load that code once with the new
version instead, in a test: the error has the code, and `$error->details->{errors}` lists every place.
A number that your Perl code has in quotes, such as `'2'`, is reported in the document only. Your code
loads with it.

## 3. Read the answer

```
domains/orders.json: invalid
ERROR /schemas/line/associations/item [shared_to_tenant] At "/schemas/line/associations/item", path "lines.item" leads from shared table order_lines to tenant table items. Start from items, declare the tenant column of order_lines, or declare it owned if it belongs to its parent.
  Use tenant.field on a version 2 root, tenant_field on a schema, or "ownership": "owned" on a direct parent association.
domains/products.json: valid
```

- `invalid` with an `ERROR`: this domain will not load. The text after `ERROR` is the place in the
  document, the word in brackets is the code, and the message says what to change.
- `valid`: it loads. A `WARNING` below it does not stop it. `possible_tenant_field` deserves a look:
  a column such as `org_id` that no `tenant_field` names, so nothing limits that table.
  `tenant_undeclared` names a table that does not say whose rows it holds. It counts as shared by all
  tenants. Write its `tenant_field`, `"tenant_field": false` if all tenants do share it, or
  `"ownership": "owned"` on the association if its rows belong to the parent.
- `NOTE No table of this domain declares a tenant column, so its tenant paths were not checked.`: here
  `valid` says nothing about tenants. If a condition of your code limits the domain to a tenant, declare
  that column as `tenant_field` and run the command again.
- The exit status is 0 if every domain loads, 1 if one does not, and 2 if a file could not be read.
- `--format json` gives the same to a program.

Correct one domain, run the command again, and repeat until every file is `valid`. An older
version may not know `ownership` or `key_compare` on an association, or a key that begins with `x-`. Make those corrections
together with the update.

| Code | Usual correction |
| --- | --- |
| `shared_to_tenant` | Declare the `tenant_field` that the first table has, say `"ownership": "owned"` on the association from the parent, or remove the association that leads back to the tenant's table. |
| `foreign_key_tenant_scope_undeclared` | Add a schema for the join table, with its `tenant_field` if it has one, or list the tenant column in the fields and columns of the table. |
| `invalid_tenant_field` | Declare the same `tenant_field` in every definition of the table, for example on both sides of a self join. If it names no column, write the name, or `false` on a joined table that all tenants share. `false` does not stand on the table that the domain starts on, nor on rows that belong to a parent. |
| `invalid_relationship_ownership` | Say `"ownership"` in the relationship of the write settings: `owned`, `join_only` or `shared_reference`. |
| `owner_key_compare_undeclared` | Owned rows without a `tenant_field` are joined by a text key. Say `"key_compare": "same"` on the association if both columns have the same collation, or declare the `tenant_field` of the rows. If the key is no text, declare the types of both columns. |
| `owner_key_types_differ` | The two key columns are not of one kind: two integers, two texts, or the same type. Correct the type, or declare the `tenant_field` of the rows. |
| `conflicting_write_scope` | Keep `writes.scope` and remove `writes.scopes`. |
| `unknown_domain_key` | Correct or remove the key. A key of your own in the write settings begins with `x-`. |
| `invalid_expected_cardinality` | Write `"many"` or a list such as `["at_most", 2]` for a count, and `true` or `false` for `bulk`. |
| `invalid_relationship_bounds` | Write a whole number for `min_items`, `max_items`, `max_rows` and `max_mutations`, or remove the key where there is no limit. |

Examples of each are in [the migration notes](migration.md#unsafe-domains-do-not-load), and all options
in [the domain check](domain-check.md).

## What it cannot see

It reads the document only. If a table has a tenant column that the domain does not list at all, the
command takes the table for one that all tenants share. `tenant_undeclared` lists the tables to look
at.
