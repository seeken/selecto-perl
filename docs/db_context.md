# Database row-policy context

Selecto carries an authenticated caller's database role and setting strings.
The caller authenticates identities and verifies tokens. Selecto never parses a
JWT. Database policies remain PostgreSQL policies; no Supabase behavior is
embedded in the library.

Previously a caller had to begin a transaction, set a role and settings, and
remember to keep every read/write inside it. The new execution option lets
Selecto establish context in its own transaction:

```perl
my $adapter = Selecto->adapter(postgresql =>
    dbh              => $dbh,
    allowed_roles    => ['app_user'],
    allowed_settings => ['app.'],
    db_context       => 'required',
    tenant_binding   => {setting => 'app.tenant_id'},
);
my $engine = Selecto::Engine->new(domain => $domain, adapter => $adapter)
    ->with_scope(tenant => 7);
my $context = {role => 'app_user', settings => {'app.tenant_id' => '7'}};
my $rows = $engine->execute($engine->query->select('id'), db_context => $context);
# all is the existing spelling; execute is an alias.
my $stream = $engine->stream($engine->query->select('id'),
    bounded => 1, db_context => $context);
while (my $row = $stream->next) { consume($row) }
$engine->write->update->assignments(name => 'changed')->filter(['id', 1])
    ->execute(db_context => $context);

$adapter->with_db_context($context, sub {
    $engine->all($engine->query->select('id'));
    # All governed operations in this dynamic scope inherit the context.
});
```

An explicit execution option takes precedence over the scoped value. Nested
callbacks and exceptions restore the enclosing scope. Bounded cursors apply
context at opening and retain the transaction until exhaustion or close; close
an abandoned stream promptly. Ordinary reads roll back their own transaction;
writes commit on success and roll back on failure. The role/settings do not
carry over to the next transaction on the same connection.

If the caller already opened a transaction, Selecto checks `current_user` and
each supplied setting with `current_setting(name, true)` and refuses a mismatch.
It never sets context in that transaction. Establish the caller's context first
with transaction-local settings and do not change it while a cursor is open.
An external write transaction keeps the existing savepoint ownership rules.

The default mode is `optional`. Empty/missing context in `required` mode refuses
`db_context_required` for reads, streams and governed writes. Names/roles are
allowed only by trusted adapter construction. `allowed_settings` entries are
exact names or prefixes ending in `.`. The settings `role`,
`session_authorization`, `transaction_read_only`, `statement_timeout` and
`client_encoding` are always forbidden, including case variants. Values must
be defined scalars without NUL; serialize JSON explicitly.

Declared roles are checked on first use. Superuser, BYPASSRLS, nonexistent, and
roles the login cannot switch to refuse `db_context_role_refused`. Settings-only
contexts also require a safe effective role. A tenant binding compares the
setting value to the engine's trusted Selecto tenant before execution and
refuses missing/malformed/different values with `db_context_tenant_mismatch`.
It does not attach tenant authority to an engine.

## Plain PostgreSQL RLS profile

Create a non-superuser, non-BYPASSRLS role `app_user`, grant the login permission
to switch to it, and grant it the required table privileges. It should not own
the protected table: PostgreSQL normally exempts table owners from RLS unless
`FORCE ROW LEVEL SECURITY` is enabled. For example:

```sql
ALTER TABLE synthetic_items ENABLE ROW LEVEL SECURITY;
CREATE POLICY tenant_rows ON synthetic_items
  USING (tenant_id::text = NULLIF(current_setting('app.tenant_id', true), ''))
  WITH CHECK (tenant_id::text = NULLIF(current_setting('app.tenant_id', true), ''));
```

Use the adapter configuration above. The application decides which authenticated
caller may act for tenant 7; Selecto compares the already trusted identities.

## Supabase example profile

```perl
my $adapter = Selecto->adapter(postgresql =>
    dbh => $dbh,
    allowed_roles => ['anon', 'authenticated'],
    allowed_settings => ['request.jwt.claims'],
    db_context => 'required',
    tenant_binding => {
        setting => 'request.jwt.claims', path => 'app_metadata.tenant_id'
    },
);
my $context = {
    role => 'authenticated',
    settings => {'request.jwt.claims' => JSON::PP->new->encode($verified_claims)},
};
```

`$verified_claims` comes from the caller's verified JWT. Declare only the roles
the application needs; grant login role membership/SET permission. Under a
transaction-mode pooler (including Supavisor), use unnamed prepared statements
for application statements where required by the pooler configuration. In RLS
policies use `(select auth.uid())` where appropriate so PostgreSQL can evaluate
the stable caller identity once. This profile is documentation only.

## Evidence and limits

The shared contract lives in `spec/db-context-v1.md` in the shared specification; the
central harness owns DX001-DX012 and all verdicts. SQLite `:memory:` has refusal
evidence; MySQL, MariaDB and DuckDB refuse context and have core refusal tests.
Telemetry records only `selecto.db_context.role`; independent read audit records
only `db_context_role`. Neither includes setting values or claims.

Context admission shares the transaction-control exchange with BEGIN or a
stream's SET TRANSACTION. The current generated-read optimization has no
transaction at all when no context is requested, so requesting context needs a
transaction frame. The old encoding-check SELECT referenced by the original
plan no longer exists (encoding is checked locally). Caller reads therefore
need an admission SELECT. See the work report and libpq wire test for exact
measured messages; no claim of identical round trips for these different paths.

Setting names and prefixes follow PostgreSQL ASCII case folding. Contexts with
case-variant duplicate keys refuse `invalid_db_context`; role names remain exact.
Role safety is cached on each connection handle, so replacing a handle checks
its role catalog again. Hosts must keep role privileges stable while reusing a
connection. Native numbered placeholders support `pg_placeholder_dollaronly`.

Host transaction handlers establish their own role/settings. Selecto verifies
them before the handler's write savepoint and refuses mismatches without setting
context in host-owned work. Nested reads also verify their requested context.
Direct adapter reads/streams enforce context admission before session I/O;
bounded streams check tenant bindings before `begin_work`. Database-backed write
and action previews accept `db_context` and carry the engine's trusted tenant.
Duplicate Perl `db_context` options use the last value, like normal hash options;
optional undef role/settings/binding values are treated as absent.
