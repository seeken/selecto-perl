# Check an authored domain

`selecto-domain check orders.domain.json` validates offline with the same
rules as `Selecto::Domain->parse`, returning every independent finding the
validator can evaluate. No database or publication is needed.

```
selecto-domain check --format json orders.domain.json
selecto-domain check --strict one.domain.json two.domain.json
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
severity, key/index path arrays, RFC 6901 pointers, fixed messages and fixed
suggestions. Arrays sort by path then code. Existing parsing still throws its
native first exception and retains legacy schema 1 behavior. V2 declaration
admission now checks association keys, write flags and redaction, data-rule
semantic root references, and optional catalog declarations on both paths.
A tenantless joined relation remains allowed shared reference data.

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
