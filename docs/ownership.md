# Connections, streams and interruption

Selecto uses synchronous DBI. The host opens and disconnects each connection,
and lends it to one execution scope at a time. Do not share a handle between
concurrent requests, threads or processes. Sealed domain metadata can be reused;
it does not make a DBI handle safe for concurrent use.

`all` completes its statement before returning. A stream owns its active cursor
until exhausted or explicitly closed. Close it on early exit and preserve the
original exception:

```perl
my $rows = $engine->stream($query);
my $ok = eval {
    while (my $row = $rows->next) {
        consume($row);
    }
    1;
};
my $error = $@;
my $closed = eval { $rows->close; 1 };
my $close_error = $@;
die $error unless $ok;
die $close_error unless $closed;
```

Finish or close the stream before reusing or releasing its connection. Do not
call DBI cleanup from a low-level signal handler. A Perl exception raised by a
safe signal handler is observed only when Perl and the driver regain control;
DBI does not provide a portable way to pre-empt blocked driver calls. Driver or
server timeouts can interrupt work where supported, but the connection remains
owned until statement cleanup and rollback finish. If cleanup cannot establish
safe state, discard the connection instead of returning it to a pool.

Selecto marks a discarded handle permanently unusable before attempting
disconnect. If disconnect throws or returns false, SDK operations still refuse
with `transaction_state_unsafe` (`reason: connection_quarantined`), including
through a new adapter over that same handle. Replace the connection; a raw host
rollback does not clear this discard marker. Raw DBI access remains available
for deliberate host cleanup. The separate query-budget recovery marker on a
known aborted PostgreSQL `SET LOCAL` scope remains recoverable by its host after
rollback, as documented by `Selecto::QueryBudget`.

Blessed host exceptions, including cancellation objects, retain their identity
through error normalization. One that interrupts Selecto's own `COMMIT` becomes the
`cause` of `transaction_outcome_unknown` instead. DBI string errors are sanitized as code-bearing
`Selecto::Error` objects. DBD::SQLite converts exceptions thrown inside its
`sqlite_create_function` callbacks into strings before returning to Perl;
Selecto can report a typed `query_error` there, but cannot recover the original
object. A failed statement finish quarantines the connection and attempts to close it. Blessed finish
exceptions keep their original identity and code after disconnect; driver
strings and false return values become `stream_cleanup_failed`. An earlier
fetch or decode exception takes precedence after cleanup. Destructor cleanup
reports a fixed safe warning if it fails.

A native DBI statement already marked inactive has no pending result to finish;
closing releases the SDK's statement reference. In particular, DBD::DuckDB 0.16
cannot safely finish an inactive statement whose execute failed without a
result. Active statements still finish before reuse, and failed cleanup still
quarantines their connection. This adds no asynchronous or bounded-streaming
claim for DuckDB.

`$engine->transaction(sub { ... })` owns the transaction it starts and rolls it
back when its callback or any database operation fails. Catching an operation's
exception does not make that transaction committable: later work rejects and the
scope rolls back with the original error. Streams opened through the callback's
engine close before COMMIT or ROLLBACK, including abandoned streams. Engines
derived through limits, scope, tenant or context methods share those failure
and stream ownership rules and expire with the callback's engine. A transaction
already opened by the host remains host-owned; follow the adapter's savepoint
contract. Preserve blessed
`Selecto::Error` objects and host exceptions when adding application cleanup.
If COMMIT gets no answer, the error is `transaction_outcome_unknown` and Selecto
closes the connection: the write may have been saved. Never retry
the callback or replay its writes automatically. Reconcile the outcome using an
application operation identity before deciding whether another attempt is safe.

Bounded reads own admission, execution, result admission and deadline/stream
cleanup in the same transaction session. Prepared bundles execute only while
the callback's engine remains active. API query/resource handlers and canned
page runs also keep their request admission and result processing in that
session, so catching one of their failures cannot commit earlier writes.

Fluent `preview` and `execute` own their complete dispatch, including command
admission, action planning and dispatch validation. Catching one of those
failures inside the callback also requires rollback, even when SQL execution
has not started. Builder setters only describe intent; use `preview` to admit
that intent before execution.

## Mojolicious hosts

Keep DBI work off `Mojo::IOLoop`. Run the complete connection, query/stream,
transaction and cleanup scope in a bounded pool of worker processes with a
bounded admission queue. Each worker opens its own DBI connection after it is
created; never pass an inherited live handle to a child. Cancelled requests must
retain their worker lease until cleanup finishes, or discard the worker and its
connection. A Promise around a blocking DBI call does not make the call
nonblocking.

The distribution ships no `Mojo::Pg` promise adapter. Its use of Mojolicious for
objects and adapter registration does not advertise an asynchronous database
lane.
