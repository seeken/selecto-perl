# Check an authored domain

`selecto-domain check orders.domain.json` validates offline with the same
rules as `Selecto::Domain->parse`, returning every independent finding the
validator can evaluate. No database or publication is needed.

```
selecto-domain check --format json orders.domain.json
selecto-domain check --strict one.domain.json two.domain.json
selecto-domain check --tenant-paths domains/*.json
selecto-domain check --adapter-config adapter.json orders.domain.json
```

Exit 0 means valid (warnings allowed), 1 means errors or strict warnings,
and 2 means usage error or unreadable input. A readable malformed JSON file
is an error with exit 1. Text shows errors before warnings, with paths and
suggestions. JSON is the library result for one file, an array in argument
order for multiple files. Strict does not change the result's `valid` flag.

```perl
my $report = Selecto::Domain->check($json_or_plain_hash);
my $report_with_context = Selecto::Domain->check($document,
    adapter_config => {
        adapter => 'postgresql', allowed_roles => ['reader'],
        allowed_settings => ['app.'],
        context => {role => 'reader', settings => {'app.tenant' => '7'}},
    });
```

Versions other than numeric 1/2 (or the legacy string "1") refuse
`invalid_schema_version`; an absent/null declaration selects legacy schema 1.
The result version is the validated number or null. Diagnostic path indexes
are scoped to each call. Native scalar name normalization produces JSON text.

The result contains `valid`, `domain`, `schema_version`, `errors`, `warnings`,
and a `fingerprint` only when valid. Findings contain lowercase load codes,
severity, key/index path arrays, RFC 6901 pointers, messages and suggestions.
These are fixed texts, except that the warnings below name paths, tables and
tenant columns. No finding shows another value of the document. Arrays sort by path then code. Existing parsing still throws its
native first exception and retains legacy schema 1 behavior. V2 declaration
admission now checks association keys, write flags and redaction, data-rule
semantic root references, and optional catalog declarations on both paths.
A joined relation without a tenant column is shared reference data; what it may
lead to is the subject of the next section.

Inputs are bounded to 16 MiB of UTF-8 JSON, depth 64 below the root and 64 KiB
per string or object key. Invalid prerequisites suppress dependent checks.
Missing column descriptions, v1 deprecation, unreferenced schemas and joins
unused by default/required selections produce warnings. Schema 1 is accepted;
`schema_diagnostics` remains the API for obtaining its migrated document.

An adapter configuration accepts only `adapter`, `db_context`, `allowed_roles`,
`allowed_settings`, `tenant_binding`, `context`. The adapter identity is one of
`postgresql`, `sqlite`, `mysql`, `mariadb`, `duckdb`. Its context uses existing
`{role, settings}` admission, without constructing an adapter or opening a
handle. Non-RLS backends refuse a nonempty context. File, network and live
catalog checks are outside Tier 1. The Perl MCP server exposes the same
bounded check as `validate_domain` with the single `document` argument.

## Tenant paths and unknown keys

Joins go from a tenant's table to shared tables, never from a shared table to a
tenant's table. The check follows every association from the root, used by a join
or not, and the `source` of every CTE, lateral and subquery in `query_members`,
and warns where a domain breaks this rule. These are warnings only:
loading, SQL and fingerprints are as before, and only `check` runs this code.

| Warning | What to look at |
| --- | --- |
| `possible_tenant_field` | A column looks like a tenant column. Declare it or mark the table as shared. |
| `shared_to_tenant` | A shared table leads to a tenant's table, at the association, at its `through.table`, or at the `source` of a query member. |
| `foreign_key_tenant_scope_undeclared` | No schema describes a join table, or its schemas disagree about the tenant. |
| `invalid_tenant_field` | Two definitions of one table disagree about its tenant column, or a foreign key names one that the table does not declare. |
| `invalid_relationship_ownership` | A table is declared as owned without a tenant or owned parent and its whole primary key, or is owned on one path and shared on another. |
| `unknown_domain_key` | Nothing reads this key of a column or of `writes`: probably a spelling mistake. |

On tables without a tenant declaration, the check looks for exact matches
to `tenant_id`, `org_id`, `organization_id`, `account_id`, `company_id` and
`workspace_id`. It also checks names used for tenant columns elsewhere in
the document, including nested writes and join tables. It skips tables
marked with `writes.scope.shared` or `writes.scopes.shared` set to true.
A name alone never sets a tenant or changes how a domain loads, reads or writes.

A table is a tenant's if it declares `tenant_field`, or `tenant.field` for the
root of a schema 2 document. Every other table is shared, unless the domain says
that it belongs to its parent. A pair of scope keys on an association limits that
one join; it does not declare a tenant column. Lines that belong to one order need no tenant
column, and may lead to the tenant's items, when the association says so:

```json
{"queryable": "line", "owner_key": "id", "related_key": "order_id", "cardinality": "many", "ownership": "owned"}
```

A write relationship with `ownership` `owned` or `composition` says the same. One
that only permits writes does not. The parent may also use its owned rows as a
join table, by the same columns. A domain that names no tenant gets no advice
about ownership. A shared table that leads to a tenant's table
has three remedies: start from the tenant's table, declare the tenant column of
the first table, or declare that it belongs to its parent.

### Check a folder of domains

```
selecto-domain check --tenant-paths domains/*.json
find domains -name '*.json' -exec selecto-domain check --tenant-paths {} +
```

`--tenant-paths` leaves out the other warnings, such as missing descriptions.
Errors are always shown. With `--strict` the exit status is 1 if anything is
left, and `--format json` gives the same list to a program.

Domains that are written in Perl are written to a folder first. This does it for a
list of loaded domains, with the tenant column that the host may have added by
`with_tenant_field`:

```perl
use Cpanel::JSON::XS;
for my $domain (@domains) {
    my $document = $domain->contract_json;
    $document->{source}{tenant_field} = $domain->tenant_field
      if defined $domain->tenant_field;
    open my $out, '>:raw', 'domains/' . $domain->name . '.json' or die $!;
    print $out Cpanel::JSON::XS->new->utf8->canonical->encode($document);
    close $out or die $!;
}
```

### What the check cannot see

It reads the document, not the database or the host's code. A tenant column that
the domain never declares makes a table look shared. So does one that the host
adds with `with_tenant_field`, unless it is written into the document as above.
The short form (`source.table`) declares no tenant and gets no warnings about
paths. A query member whose query is a callback of the host cannot be read.

## Profile and details

The shared normative profile is `domain_check` 1.0.0 in the certification
harness (`docs/domain_check.md`) and protocol (`spec/domain-check-v1.md`).

Independent computed, editor, action and rule declarations are collected at their
submitted paths. Rule references use each binding's subject scope: action inputs
resolve against their action, while evidence and transaction JSON remain
host-owned. An unbound definition has no assumed candidate scope.

JSON arguments to `parse` and `check` are decoded character strings. Decode
file/network bytes before calling either API. Native `\xe9` is the character é;
a scalar holding UTF-8 bytes is interpreted as those individual characters.
Hash input is unchanged. The CLI strictly decodes UTF-8; undecodable files exit
2. JSON unreadable entries are `{file: filename, unreadable: true}`, including
for a single file. Any unreadable/configuration failure takes precedence over
validation exit 1. Text paths and pointers escape controls. Malformed adapter
configuration exits 2; library adapter findings use the non-document
separate `adapter_errors` array with paths relative to the configuration.
Domain findings stay in `errors`; `valid` requires both arrays to be empty. Valid schema 1 results carry `fingerprint: null`.
