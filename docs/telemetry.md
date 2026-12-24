# telemetry.v1

`Selecto::Telemetry` is an HTTP-neutral synchronous observer and independent
read-audit hook. It adds no required CPAN dependency. Nothing loads an SDK,
exporter, collector or network client unless the host explicitly loads the
optional bridge. Callbacks must not perform synchronous network I/O.

```perl
use Selecto::Telemetry;
my $telemetry = Selecto::Telemetry->new(
    observer => sub {
        my ($record, $phase) = @_;
        # Immutable record object; retain it or enqueue $record->to_hash.
        # phase is start/stop/exception (or metric for measurements).
        # for spans, metric for measurements. Never serialize arbitrary inputs.
    },
    audit => sub { my ($audit_record) = @_; },
    capture_query_text => 0,
    # Optional HOST-COMPUTED keyed HMAC; never pass identity or a secret key.
    # tenant_hash => 'hmac-sha256:key1:' . $hex_digest,
);
my $engine = Selecto::Engine->new(
    domain => $domain, adapter => $adapter, telemetry => $telemetry,
    telemetry_domain => 'public_alias',
    telemetry_audit => sub {
        return {audit_id => $fresh_opaque_id, actor_ref => $opaque_actor_ref,
                occurred_at => $utc_timestamp};
    },
);
```

Engine reads, validation, compilation, materialized adapter dispatch, result
conversion, native streams and governed single/batch/graph/action writes use
these hooks. Unknown row/byte measurements are omitted. Count-shaped results
count delivered rows rather than the count scalar. Write affected rows never
increment read counters. Compiler render-cache hits still execute a database
query: they are not result-cache hits and are not mislabeled as such.

The observer receives immutable `Selecto::Telemetry::Record` objects. Their
`to_hash` representation is the closed `telemetry-record.v1` span/metric schema.
This is a pre-release breaking change from hash-reference callbacks:

```perl
# Before: $record->{name}, $record->{attributes}{'selecto.outcome'}
my $name = $record->name;
my $outcome = $record->attribute('selecto.outcome');
my $attributes = $record->attributes; # fresh detached hash
my $wire = $record->to_hash;          # fresh detached complete hash
```

Scalar accessors are `record_type`, `role`, `name`, `kind`, `trace_id`, `span_id`,
`parent_span_id`, `state`, `status`, `start_time_unix_seconds`, `duration_seconds`,
`instrument`, `unit`, and `value`. `attributes`, `events`, `links`, `attribute($key)`
and `to_hash` detach referenced values, including JSON boolean referents, on every
call. An absent field returns `undef`. Getters have no setters; modifying a getter
result cannot change the record, any other observer, or the library. To serialize
or persist a record, encode `to_hash`; `Storable::dclone($record)` and direct JSON
encoding of the object are no longer supported. The optional bridge's `metric`
callback receives the same Record object and uses these accessors too.

The object uses a blessed closure to keep its storage private. A span keeps only
a weak reference to its current snapshot. Every span record mutation detaches the
producer's record first if that snapshot remains live, including mutation from
inside a reentrant observer. Thus retained starts stay unchanged while discarded
snapshots require no copying or recursive freezing. Fresh metric records transfer
ownership to their snapshot after allowlist projection. Audit callbacks retain
their existing deeply read-only hash API.

A start has `state: open`; exactly one observable terminal record has
`state: ended`. Raised failures use the second callback argument `exception`;
returned failures use `stop`. Portable span records intentionally do not carry
raw exceptions. Open snapshots remain unchanged; nested arrays/hashes returned
by getters are disposable copies.
Observer failures are isolated, including an observer that throws on every call.
An observer can collect starts by span ID and replace them with terminal records.
Metrics are independent of sampled traces, and contain only bounded dimensions.

The public low-level API supports host result caches, retries and custom adapters:

```perl
$telemetry->scope({surface => 'library'}, sub {
    $telemetry->operation({operation_kind => 'execute'}, sub {
        my ($operation) = @_;
        $operation->domain($public_alias, $public_fingerprint);
        $operation->shape('detail');
        my $value = $telemetry->run(execute => {
            db_system => 'postgresql', db_operation => 'SELECT', attempt => 1,
        }, sub { $adapter_call->() });
        $operation->delivered($known_rows, undef);
        return $value;
    });
});
```

Roles are operation, compile, execute, transform, stream, cache_lookup,
write_preview, write_execute, http_server and mcp_tool_call. Use `start($role,
%options)`, `publish`, `activate($callback)` and `finish` when the owner observes
lifetime across calls; `run($role, \%options, $callback)` handles synchronous
completion and exceptions. `fail(outcome => ..., category => ..., type => ...,
refusal => ...)` explicitly reports returned failures without inspecting arbitrary
result bodies. `enrich` deliberately admits no arbitrary metadata, even under a
known attribute key. Set domain/shape/database using their specific methods.
`cache('hit'|'miss')` adds the required lookup event; finish a native point lookup
with `duration => 0`. Retries are separate execute calls with attempt ordinals.
Use `write_result($phase, $result)` only for a result the lifecycle owner observed;
replay must not dispatch a write. Native owned transaction hooks establish commit
or rollback. A `COMMIT` without an answer (`transaction_outcome_unknown`) counts as
neither. A successful savepoint release does not establish the host's commit
and therefore does not emit a committed lifecycle count.

Streams capture their operation parent. Handle return ends stream_open without
rows or audit. First enumeration starts the stream; delivered rows count once.
Exhaustion completes, explicit early close cancels, and observed failures end with
bounded failure metadata. Destruction still cleans up database work but does not
invent a terminal telemetry record or audit for abandonment. Basic streams already
dispatch when opened; that dispatch is an operation child. Subsequent conversion
is a stream child. Chunked/lazy host adapters can use the same low-level API.

`current`, `with_context($context, $callback)` and `bind($callback)` provide local
context with lexical restoration on success and failure. Explicitly bind callbacks
before scheduling them in a host event loop/task system; the core does not patch
schedulers. `extract({traceparent => ..., tracestate => ...})` validates W3C version,
length, lowercase hex, nonzero IDs, flags, duplicate carriers and tracestate syntax.
Invalid parent discards state; invalid state alone keeps the valid parent. Sampling
is retained. `inject(\%http_headers)` and `inject_mcp(\%params)` use active context,
remove stale tracestate and drop baggage. Tracestate is never an attribute.

`capture_query_text` defaults off. Native proof is intentionally narrow: simple
public physical root/field selections, optionally one bound equality, with exact
compiler grammar reconstruction and SQL equality. Limits, raw SQL, comments,
computed expressions, private identifiers, scopes and unknown forms omit text.
The compiler proof is operation-local and never reused for a write. This is not
regex redaction and does not establish safety for arbitrary SQL.

Read audit is separate from telemetry and unsampled. The engine builds a
value-free projection from admitted public query fields, aggregate functions,
filter field/operator pairs, groups, orders and pagination. It omits operands,
parameter names, hidden required scopes, SQL and rows. The host supplies a fresh
audit ID, UTC timestamp and opaque actor reference per attempt. `validated` accepts
a projection plus host audit metadata for custom adapters. Sink failure has one
isolated delivery attempt; this hook promises neither storage nor durable audit.
Hosts needing durable auditing own admission and durable handoff.

`Selecto::API` and `Selecto::API::Explorer` accept `telemetry`. Request `headers`
supply context; `scheme` supplies http/https. Route templates come from their fixed
registries, never raw paths. Operations include pre-engine validation; HTTP status
and logical refusal semantics remain separate. Public encoder bytes exclude
transport framing. Hosts with an existing Selecto SERVER span pass
`telemetry_server_span` for reuse instead of duplication.

## Optional CPAN bridge

```perl
use Selecto::Telemetry::OpenTelemetry;
use OpenTelemetry::SDK::Trace::TracerProvider; # host-owned optional SDK
my $provider = OpenTelemetry::SDK::Trace::TracerProvider->new(
    id_generator => 'Selecto::Telemetry::OpenTelemetry::IDs',
);
# Host installs processors; use queued/batch export, never synchronous network I/O.
my $bridge = Selecto::Telemetry::OpenTelemetry->new(
    provider => $provider,
    metric => sub { my ($safe_metric) = @_; },
);
my $telemetry = Selecto::Telemetry->new(observer => $bridge->observer);
```

A dedicated SDK provider with the documented ID generator preserves canonical
trace/span IDs, parentage, links and timestamps. The bridge maps safe attributes,
events and ERROR status without descriptions, never raw exception recording.
The tested CPAN API 0.040 / SDK 0.102 have no metrics API. The optional `metric`
callback receives the already-safe instrument/name/unit/value/dimensions for the
host's metrics implementation; native CPAN metric export cannot be claimed.
No API/SDK is a hard prerequisite. Tests skip when either is absent. Local testing
installed these optional distributions and dependencies only beneath `local/`.
API documentation: https://metacpan.org/dist/OpenTelemetry

## Corpus and evidence

```sh
SELECTO_PROTOCOL_DIR=/path/to/shared-specification script/with-local-deps perl script/telemetry-observations > observations.jsonl
script/with-local-deps perl script/telemetry-benchmark
```

The adapter executes scenario controls against in-memory stage/cache/encoder/write
stubs via the public hook API. It never reads expected verdicts. The external
protocol oracle owns comparison, schema validation and privacy scans. Each case
has one `telemetry-observation.v1` line. The tests also exercise actual native
engine, SQLite memory, API and stream paths, independent of corpus stubs.
The adapter runs independent instrumented and disabled baselines, hashing canonical
UTF-8 caller-outcome envelopes (`kind` plus the captured return/failure/delivery
state) with SHA-256. Only digests enter `evidence.result`; raw outcomes remain
local. It snapshots only trace/span IDs around return, thrown-error, stream and
task boundaries, and captures monotonic start/stop intervals through localized
test hooks even when sampling suppresses spans. Open/abandoned lifecycles have no
invented end. This adapter evidence never enters telemetry or audit callbacks.

The protocol oracle checks all 46 cases with complete result/context/lifecycle
evidence, including unsampled T034. Require `certified: true` and zero unverified
rules in the saved report. Passing certifies only the finite corpus and submitted
adapter evidence; it does not prove arbitrary integrations or schedules.
