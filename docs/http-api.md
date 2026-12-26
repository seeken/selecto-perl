# HTTP API

The core has no routes or templates. `Selecto::API` implements the canonical
Selecto HTTP contract as a function from a request hash to a response hash
that calls the query and write handlers you supply, and
`Selecto::API::EngineHandler` turns API query and write bodies into
governed engine calls. Your framework maps its request onto that hash and
sends back `status`, `headers` and `body`. The example continues the
[README quick start](../README.md#quick-start) and reuses its `$engine`:

```perl
use Scalar::Util qw(blessed);
use Selecto::API;
use Selecto::API::EngineHandler;

my $api = Selecto::API->new(domain => $engine->domain, base_path => '/api/products');
my $handler = Selecto::API::EngineHandler->new(default_limit => 50, max_limit => 500);
$handler->describe_openapi($api);

# Turn a Selecto::Error into the ['error', ...] shape Selecto::API expects.
my $guard = sub {
    my ($code) = @_;
    my $data;
    my $ok = eval { $data = $code->(); 1 };
    return ['ok', $data] if $ok;
    my $e = $@;
    die $e unless blessed($e) && $e->isa('Selecto::Error');
    return ['error', {status => Selecto::API::error_status($e->code, $e->details), code => $e->code,
        message => $e->message, details => $e->details}];
};

# In a real app these come from your router; $engine from your auth layer.
my $response = $api->request(
    {method => 'POST', path => '/api/products/query',
     body => {select => ['name', 'stock'], order_by => [{field => 'name'}],
              filters => [{field => 'stock', op => 'gt', value => 0}]},
     accept => 'application/json'},
    {query => sub { my ($body) = @_; $guard->(sub { $handler->query($engine, $body) }) },
     write => sub { my ($body) = @_; $guard->(sub { $handler->write($engine, $body) }) }},
);
print "$response->{status} $response->{headers}{'content-type'}\n";
print $response->{body}, "\n";   # UTF-8 encoded canonical JSON bytes
```

## Writes

API writes are confined to each operation's authored grants in
`writes.operations`. Without `expected_cardinality` an operation permits exactly
one row; `bulk => 1` is still needed for larger update/delete counts but never
admits them alone. Without `returning` (a field list, true or `"all"`) no fields
may be returned. Refusals are `invalid_api_write`, before any statement runs:

```perl
writes => {operations => {
    update => {enabled => 1, bulk => 1, expected_cardinality => 'many',
               returning => ['id', 'stock']},
    delete => {enabled => 1, bulk => 1, expected_cardinality => ['between', 1, 50]},
}},
```

`require_filter => 1` on `update` or `delete` asks the caller for a filter. The
tenant, the domain's `required_filters` and a scope that the host adds limit the
write, but do not count as that filter: without one the write is refused with
`missing_predicate`. It holds for host code too.

Where the operation lists `fields`, a request may assign only those
(`write_field_not_writable`).

## Limits of a column

A column can limit what callers do with it:

```perl
columns => {
    pay  => {type => 'integer', detail_selectable => 0, aggregate_functions => ['avg']},
    note => {type => 'string', aggregatable => 0, comparators => ['eq', 'is_null']},
}
```

| Setting | Refused | Code |
| --- | --- | --- |
| `selectable` or `detail_selectable` false | the column in `select`, and in the `returning` of a write | `invalid_field` |
| `aggregatable` false | every aggregate of the column | `invalid_field` |
| `aggregate_functions` | an aggregate that the list does not name | `invalid_field` |
| `comparators` | a filter with an operator that the list does not name, also in a public write | `invalid_field`; `invalid_query` in the Explorer |

They hold for the query and resource routes, the Explorer, the SPA routes (where
each is `invalid_query`), nested detail, and the filters and `returning` of a public write. A column
without a setting is free. Names of one operator, such as `ne` and `neq`, count as
one; `on` and `date_shortcut` need `between`, or `gte` with `lt` or `lte`. A count of
rows names no column and is always allowed. Host code that queries through the
engine, the domain's own filters and the segments of the query library are not
limited.

A read that runs out of time is `504 query_timeout`. On MySQL and MariaDB the limit is five
seconds unless the adapter has another `public_read_timeout_ms`.

## Fields with a choice source

A domain that names a `choice_source` for a field, its own or that of its `reference`,
says which values it may have, but not how to find them. A public write that gives such a
field a value asks the host:

```perl
my $handler = Selecto::API::EngineHandler->new(
    choice_membership_resolver => sub {
        my ($request) = @_;    # choice_source, field, value, tenant, record, context
        return is_choice($request)
          ? Selecto::Domain::Choices->valid('found')
          : Selecto::Domain::Choices->invalid('not_found');
    },
);
```

| Case | Code |
| --- | --- |
| no resolver | `choice_membership_resolver_required` |
| the resolver does not answer `valid` | `choice_membership_invalid` |

Rows of a relationship are asked about too, and so is a null. Limit the choices to
`$request->{tenant}`: a value of another tenant's row is not a choice. Host code that
writes through the engine is not asked; a compiled operation takes the same option
(`Selecto::Write::PortableCommand`).

## Domain publication

`GET .../domain` defaults to 403: the complete contract can contain internal
expressions and policy metadata. A trusted host can set `publish_domain => 1`
for an intentionally public contract, or supply a callback that returns exactly
`1` for an authorized request. Authorized responses retain the complete canonical
contract bytes; there is no silently redacted replacement contract.

## Diagnostics

SQL and parameter diagnostics are omitted from ordinary API responses. Supplied
handler errors use a generic public message and structured validation details.
One code has a message of its own: `transaction_outcome_unknown` (HTTP 500), when
the connection was lost at `COMMIT` and the write may have been saved. It is never
503 and never retryable; a client reads the row back before it writes again.
To deliberately expose diagnostics, set `debug_sql => 1` in trusted host
configuration, or provide an authorization callback returning exactly `1`.
Both settings default off; body fields and query parameters cannot enable them.
Callbacks must check server-owned authentication context. Business row fields
named `sql` remain ordinary application data. Custom handlers must keep diagnostic
content in diagnostic metadata, never mix it into business rows or field values.

## OpenAPI and export formats

`GET .../openapi.json` remains available, and query
responses can be negotiated as CSV, TSV or XLSX. Every format enforces the final
encoded response byte limit, including XLSX package overhead; XLSX also reserves
a finite temporary-file budget before generation. CSV and TSV cells follow the
certified cross-runtime export rules: a cell is quoted only for the separator, a
quote, tab, CR, LF or non-ASCII text (not for spaces), and a formula lead
(`=`, `+`, `-`, `@`, also after leading whitespace, and on negative numbers) gets
a leading `'`. To export decimals at their column scale (`533.10`, not `533.1`),
JSON booleans and decoded JSON columns, call
`$handler->query($engine, $body, export_scalars => 1)` in the query handler that
serves exports; normal query results are unchanged. Set `limits => $limits` on the
API host and handler. The built-in handler carries any tighter engine limits into
the final encoding step; custom handlers use the API host policy.
[Public resource and authority boundaries](security-boundaries.md) lists the
limits and their defaults.

XLSX export is optional. Query, JSON, CSV and TSV use the core dependencies;
install `Excel::Writer::XLSX` 1.10 or newer when Excel exports are needed:

```sh
cpanm Excel::Writer::XLSX
# From a checkout: cpanm --installdeps --with-feature=xlsx .
```

`Selecto::API::ResultFormatter->capabilities->{xlsx}` reports whether the
writer is available. An explicit XLSX request without it raises
`Selecto::Error` with code `missing_optional_feature` and installation details.

## Canonical clients

`Selecto::API::RemoteQuery` adds a fingerprint-bound, bounded scalar-read
envelope for shared canonical clients. Hosts provide a fresh authenticated
engine; complete Domain publication remains opt-in. The sibling
[`selecto-perl-components` stack guide](../../selecto-perl-components/docs/canonical-stack.md)
shows the same reader behind native HTMX and Vue, including its current
unsupported wire features and real PostgreSQL verification.

`Selecto::API::NestedDetail` publishes `canonical_nested_detail.v1` for one
configured direct to-many association on the same governed engine. Alternatively,
compose it with an explorer host using `nested_detail => {collection => 'lines'}`.
Its manifest adds `getNestedDetailFeatures`; the existing `/query` route selects
nested validation when `Selecto-Nested-Detail-Context` is present. The HTTP mount
must pass original UTF-8 `raw_body` bytes and that header, and bound incoming
bodies to one MiB. Success returns at most 25 parents with 20 complete children
each, typed array/object rows and an echoed publication context. Oversized
children, hidden fields and unrepresentable values refuse the whole query.
Generic v1 requests keep their existing behavior. The normative contract and
ND001–ND015 fixtures live in the sibling certification harness's
[`docs/canonical_nested_detail.md`](../../selecto_backend_certification/docs/canonical_nested_detail.md).

`Selecto::API::Explorer` serves the HTTP-neutral `remote_query.explorer.v1`
profile; see [Explorer aggregate queries](explorer-query.md).

## SPA explorers

`Selecto::API::Spa` serves the Selecto SPA explorer protocol
(`selecto.spa.*/v1`, spoken by the Vue, React, Svelte and Angular explorers)
from a host-supplied descriptor and engine. It validates explorer requests
and runs them through `Selecto::API::EngineHandler` with its `filter_groups`
and `aggregate_selections` options, so field governance, filter translation
and execution are the canonical API's:

```perl
my $spa = Selecto::API::Spa->new(domains => [{descriptor => $descriptor, engine => $engine}]);
my $response = $spa->request({method => 'POST', path => '/api/selecto/query', body => $json});
# {status => 200, json => {schema => 'selecto.spa.query-response/v1', ...}}
```

The snippet is a fragment: load the module with `use Selecto::API::Spa;`, and
supply the host's descriptor as `$descriptor` and the request body as `$json`.

See [SPA wire](spa-wire.md) for governed SPA queries, exports and row refresh,
and the optional Components workflow bridge.

## A ready-made user interface

For a ready-made Mojolicious user interface (an explorer, saved views, action
dialogs), see the separate
[Selecto::Components](https://github.com/seeken/selecto-perl-components)
distribution, which builds on this core.
