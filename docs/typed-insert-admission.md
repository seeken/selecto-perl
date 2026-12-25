# Typed governed insert admission

Governed insert candidates are checked using actual database storage semantics
before INSERT. This closes differences between the standalone portable scalar
comparator and a typed database column, including numeric-looking text and
decimal scale rounding.

`QueryEnforcement::evaluate`, the in-process candidate evaluator, follows
query_enforced_scalar v2 (specification 2.37, 704 + 532 cases): it decides by
the compared column's declared type and metadata level. Text compares UTF-8
bytes (no locale or collation), text ranges are refused, numbers compare as
exact decimals after a stored-unchanged check (length, precision/scale), and
every other type decides only byte-identical eq/ne. Perl issues no DDL and
reads no catalog at compile time, so a declared domain type is `unverified`
in process: the evaluator decides only NULL candidates and absent fields, and
defers every comparison to this verified-storage check, which compares under
the catalog's real type, typmod and collation. MySQL/MariaDB casts carry a
CHAR/VARCHAR column's declared length. Explicit `*_unsafe` tooling defers the
same way when its command declares `field_types`; an untyped guarded insert
is refused with `query_rule_not_evaluable`.

The engine replaces internal field-type metadata from its trusted domain (or
declared graph relationship). The SQL adapter validates every referenced policy
field and literal, verifies actual storage metadata inside the write transaction,
and evaluates a bound prospective row with that storage type and collation.
Only SQL TRUE permits the candidate. The values used for binding are the same
explicit scalar or literal-expression values checked by admission. A policy
field cannot rely on an unevaluated DEFAULT, generated value, or missing input.

The initial supported domain types are integer, decimal, string/text, and boolean.
Integers use signed decimal syntax (a sign and leading zeroes are allowed) within signed 64-bit range; decimals
use canonical finite decimal/exponent syntax without whitespace, leading `+`,
hexadecimal notation, or leading zeroes. Boolean values are 0/1. SQL NULL retains
three-valued predicate semantics. Existing non-finite scalar refusal is retained.

A candidate that is no value of its field's type (`'abc'` for a decimal, `'1.5'` or more
than 64 bits for an integer, a hash for text) is refused with `invalid_value`; `details` has
the `field` and its `type`. One that may be a value of the type, in a form that is not
compared (`'0x10'`, `'NaN'`, `' 5'`, `'true'`, an upper-case uuid), is refused with
`query_rule_not_evaluable`, and so are a missing candidate and a policy literal that is not
of the type. A value that no condition reads is checked without the database, and
`invalid_value` is its only code. See [the table](migration.md#values-that-a-column-cannot-hold).

SQLite requires a real DBD::SQLite handle with column metadata support, an ordinary
main-schema table, no same-name temporary object, no transforming triggers, and
non-generated policy fields. Storage must have the supported integer, numeric,
or text affinity. String comparison uses the actual BINARY, NOCASE, or RTRIM
collation; a tenant or site column, and the text of the host's limits, must match
by their bytes too. Unsupported custom collations/types are refused. PostgreSQL requires
a real DBD::Pg handle and verified column storage. Host relation topology,
rules and concurrent DDL are outside this boundary. A transforming BEFORE
INSERT trigger that violates the RETURNING guard remains conservatively
refused for TA005; ordinary row triggers remain allowed. Supported storage types are built-in integer,
numeric (including declared precision/scale), text/varchar, boolean and uuid,
the citext extension's own type (a member of the citext extension in the
extension's schema), and domains over these (followed through the domain
chain; except numeric). Actual column collation is preserved. A candidate is
cast to the column's own type (a domain to itself, so its CHECK constraints
apply as natively, and a violation is a typed `database_check_violation`). A
citext column compares with citext's own operators, its operands cast to the
member type. A uuid candidate must be canonical text (lower-case,
hyphenated), else `query_rule_not_evaluable`, or `invalid_value` if it is no uuid; a domain
field may also be declared `uuid`. Other custom types, generated policy
columns, and unsupported storage mismatches are refused.

The tenant column of a tenant-scoped insert or upsert is checked by the engine
before any SQL: an explicit value must equal the trusted scope value exactly,
else `tenant_mismatch` (a case variant such as `T1` for a citext tenant `t1`, or
an upper-case uuid, is refused, as in Python; native citext equality does not
admit it); an omitted value is filled from the scope. The storage check then
compares the candidate with the column's own semantics, and the same-statement
RETURNING guard verifies the PostgreSQL stored tuple (MySQL-family adapters
retain their same-transaction stored-row check).

Threat model for this profile: out of scope are roles with CREATE in the
application's schemas (planted functions, operators and overloads), code
planted in triggers and views, extension installers and owners, superusers,
and concurrent DDL by table owners.

PostgreSQL reads the actual storage metadata without a catalog-stability
table lock. SQLite retains the admission required by its certified storage profile. A five-second database query
budget bounds the admission probe, including PostgreSQL lock waits. A savepoint
allows PostgreSQL timeout settings to be restored after a failed probe.

Other adapters fail with `query_rule_not_evaluable` for governed prospective-row
checks until they implement and verify equivalent storage support. Queries and
unguarded inserts are unaffected. Required-predicate and query-enforced upserts
remain refused by their existing rules; permitted tenant-scoped upsert candidates
also receive typed admission, in addition to conflict-identity enforcement.

The check rejects the failing command before its DML. This is not a guarantee
that earlier commands in an explicit batch or graph had no effects: the existing
transaction/rollback contract still applies to earlier commands. Graph bindings
are checked once the trusted parent values are available. Arbitrary external
effects, host callbacks, concurrent administrative changes, and arbitrary schema
or collation behavior are outside the bounded profile.

`t/security_insert_admission.t` exercises SQLite and, when
`SELECTO_TEST_PG_DSN` is configured, disposable PostgreSQL. Shared profile
`typed_insert_admission` adds TA001–TA005 native observations with both unscoped
and governed readback. One language running against two databases does not meet
the profile's two-independent-implementation differential requirement.
