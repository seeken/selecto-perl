use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Selecto;
use lib 't/lib';
use TestSelecto;

sub code (&) {
    my ($work) = @_;
    return '' if eval { $work->(); 1 };
    die $@ unless ref($@) && $@->isa('Selecto::Error');
    return $@->code;
}
my $stub = bless {}, 'DBContextTestHandle';
for my $backend (qw(sqlite mysql mariadb duckdb)) {
    my $a = Selecto->adapter($backend => dbh => $stub);
    is(code { $a->with_db_context({role => 'app_user'}, sub { die 'ran' }) }, 'unsupported_feature', "$backend refuses context");
}
for my $setting (qw(role session_authorization transaction_read_only statement_timeout client_encoding)) {
    is(code { Selecto->adapter(postgresql => dbh => $stub, allowed_settings => [$setting]) }, 'invalid_db_context', "$setting never configurable");
}
my $a = Selecto->adapter(postgresql => dbh => $stub, allowed_roles => ['app_user'], allowed_settings => ['app.', 'request.jwt.claims']);
is(code { $a->with_db_context({role => 'unknown'}, sub {}) }, 'invalid_db_context', 'undeclared role');
is(code { $a->with_db_context({settings => {'other.tenant' => 7}}, sub {}) }, 'invalid_db_context', 'undeclared setting');
is(code { $a->with_db_context({settings => {'app.' => 7}}, sub {}) }, 'invalid_db_context', 'prefix is not a setting name');
is(code { Selecto->adapter(postgresql => dbh => $stub, db_context => 'ignored') }, 'invalid_db_context', 'invalid mode');
my $sqlite = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0});
my $required = Selecto->adapter(sqlite => dbh => $sqlite, db_context => 'required');
my $d = TestSelecto::writable_domain(name => 'Context', table => 'selecto_dbctx_test', fields => {id => 'integer', tenant_id => 'integer', name => 'string'});
my $e = Selecto::Engine->new(domain => $d, adapter => $required);
is(code { $e->all($e->query->select('id')) }, 'db_context_required', 'SQLite required read');
is(code { $e->stream($e->query->select('id')) }, 'db_context_required', 'SQLite required stream');
is(code { $e->write->update->assignments(name => 'x')->filter(['id', 1])->execute }, 'db_context_required', 'SQLite required write');

SKIP: {
    my $url = $ENV{SELECTO_PERL_TEST_POSTGRES_URL};
    skip 'RAM PostgreSQL not configured', 1 unless $url;
    require Selecto::Certification;
    my ($dsn, $user, $pass) = Selecto::Certification::_connection_parts($url);
    my $dbh = DBI->connect($dsn, $user, $pass, {RaiseError => 1, PrintError => 0, pg_enable_utf8 => 1});
    $dbh->do(q{DO $$ BEGIN
      IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='selecto_ctx_user') THEN CREATE ROLE selecto_ctx_user; END IF;
      IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='selecto_ctx_bypass') THEN CREATE ROLE selecto_ctx_bypass BYPASSRLS; END IF;
      IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='selecto_ctx_super') THEN CREATE ROLE selecto_ctx_super SUPERUSER; END IF;
    END $$});
    $dbh->do('DROP TABLE IF EXISTS selecto_dbctx_test');
    $dbh->do('CREATE TABLE selecto_dbctx_test (id integer PRIMARY KEY, tenant_id integer, name text)');
    $dbh->do(q{INSERT INTO selecto_dbctx_test VALUES (1,7,'a'),(2,8,'b')});
    $dbh->do('ALTER TABLE selecto_dbctx_test ENABLE ROW LEVEL SECURITY');
    $dbh->do(q{CREATE POLICY tenant ON selecto_dbctx_test USING (tenant_id::text = current_setting('app.tenant_id',true)) WITH CHECK (tenant_id::text = current_setting('app.tenant_id',true))});
    $dbh->do('GRANT SELECT, UPDATE, INSERT, DELETE ON selecto_dbctx_test TO selecto_ctx_user');
    my $adapter = Selecto->adapter(postgresql => dbh => $dbh, db_context => 'required', allowed_roles => [qw(selecto_ctx_user selecto_ctx_bypass selecto_ctx_super)], allowed_settings => ['app.', 'request.jwt.claims']);
    my $engine = Selecto::Engine->new(domain => $d, adapter => $adapter);
    my $ctx = {role => 'selecto_ctx_user', settings => {'app.tenant_id' => '7'}};
    my $q = $engine->query->select('id')->order_by('id');
    is_deeply($engine->all($q, db_context => $ctx)->{rows}, [[1]], 'GUC policy confines read');
    is($dbh->selectrow_array('SELECT current_user'), $user, 'role reset after read');
    is($dbh->selectrow_array(q{SELECT NULLIF(current_setting('app.tenant_id',true),'')}), undef, 'setting reset after read');
    is_deeply($engine->all($q, db_context => { %$ctx, settings => {'app.tenant_id' => '8'}})->{rows}, [[2]], 'same connection next tenant');
    is(code { $engine->all($q) }, 'db_context_required', 'required read');
    for my $role (qw(selecto_ctx_bypass selecto_ctx_super)) {
        is(code { $engine->all($q, db_context => {%$ctx, role => $role}) }, 'db_context_role_refused', 'unsafe role refused');
    }
    my $stream = $engine->stream($q, bounded => 1, db_context => $ctx);
    is_deeply($stream->next, [1], 'bounded cursor policy');
    is($stream->next, undef, 'bounded cursor confined and closed');
    $adapter->with_db_context($ctx, sub {
        is_deeply($engine->all($q)->{rows}, [[1]], 'scoped context');
        eval { $adapter->with_db_context({%$ctx, settings => {'app.tenant_id'=>'8'}}, sub { die 'scope end' }); };
        is_deeply($engine->all($q)->{rows}, [[1]], 'scope restored after exception');
    });
    is(code { $engine->all($q) }, 'db_context_required', 'scope ends');
    my $w = $engine->write->update->assignments(name => 'changed')->filter(['id', 1])->execute(db_context => $ctx);
    is($w->affected_rows, 1, 'governed write applies context');
    is($dbh->selectrow_array('SELECT current_user'), $user, 'write commit resets role');
    $dbh->begin_work;
    $dbh->do(q{SELECT set_config('role','selecto_ctx_user',true),set_config('app.tenant_id','8',true)});
    is(code { $engine->all($q, db_context => $ctx) }, 'db_context_mismatch', 'caller transaction mismatch refuses');
    is($dbh->selectrow_array(q{SELECT current_setting('app.tenant_id')}), '8', 'caller state unchanged');
    is_deeply($engine->all($q, db_context => {%$ctx, settings => {'app.tenant_id'=>'8'}})->{rows}, [[2]], 'matching caller transaction');
    $dbh->rollback;
    my $bound = Selecto->adapter(postgresql => dbh => $dbh, allowed_roles => ['selecto_ctx_user'], allowed_settings => ['app.'], tenant_binding => {setting => 'app.tenant_id'});
    my $be = Selecto::Engine->new(domain => $d, adapter => $bound);
    is(code { $be->all($be->query->select('id'), db_context => $ctx) }, 'db_context_tenant_mismatch', 'binding needs Selecto tenant');


    is(code { $bound->with_db_context($ctx, sub { $bound->execute_query($be->compile($be->query->select('id'))) }) },
      'db_context_tenant_mismatch', 'direct adapter cannot skip a configured tenant binding');
    require Selecto::BoundedQuery;
    is_deeply(Selecto::BoundedQuery->all($engine, $q, db_context => $ctx)->{rows}, [[1]], 'bounded query accepts per-execution context');

    is($engine->transaction(sub {
        my ($tx) = @_;
        ok(!$dbh->{AutoCommit}, 'context transaction callback retains DBI ownership');
        return $tx->all($tx->query->select('id'), db_context => $ctx)->{rows}[0][0];
    }, db_context => $ctx), 1, 'callback transaction inherits context');
    is($dbh->selectrow_array('SELECT current_user'), $user, 'callback commit restores role');
    my (@records, @audits);
    my $telemetry = Selecto::Telemetry->new(
      observer => sub { push @records, $_[0]->to_hash },
      audit => sub { push @audits, $_[0] });
    my $observed = Selecto::Engine->new(domain => $d, adapter => $adapter,
      telemetry => $telemetry,
      telemetry_audit => {actor_ref => 'synthetic-actor', audit_id => 'ctx-audit', occurred_at => '2026-12-01T00:00:00Z'});
    my $private = 'synthetic-private-claim';
    $observed->all($observed->query->select('id'), db_context => {%$ctx,
      settings => {'app.tenant_id' => '7', 'app.private' => $private}});
    ok(scalar(grep { ($_->{attributes}{'selecto.db_context.role'} // '') eq $ctx->{role} } @records), 'telemetry records role');
    is($audits[0]{db_context_role}, $ctx->{role}, 'audit records role');
    unlike(JSON::PP->new->encode([\@records, \@audits]), qr/$private/, 'telemetry and audit omit settings');
    # A database admission error must not echo a setting value.
    my $bad = Selecto->adapter(postgresql => dbh => $dbh,
      allowed_roles => ['selecto_ctx_user'], allowed_settings => ['search_path']);
    my $bad_e = Selecto::Engine->new(domain => $d, adapter => $bad);
    my $err;
    eval { $bad_e->all($bad_e->query->select('id'), db_context => {role => 'selecto_ctx_user', settings => {search_path => $private}}); 1 } or $err = $@;
    unlike("$err", qr/$private/, 'database errors omit setting values');

    my $cleanup_dbh = DBI->connect($dsn, $user, $pass,
      {RaiseError => 1, PrintError => 0, pg_enable_utf8 => 1});
    my $cleanup_adapter = Selecto->adapter(postgresql => dbh => $cleanup_dbh,
      allowed_roles => ['selecto_ctx_user'], allowed_settings => ['app.']);
    my $cleanup_engine = Selecto::Engine->new(domain => $d, adapter => $cleanup_adapter);
    {
        no warnings 'redefine';
        my $original = Selecto::PostgreSQL->can('_transaction_text');
        local *Selecto::PostgreSQL::_transaction_text = sub {
            die 'synthetic rollback failure' if $_[1] eq 'ROLLBACK';
            return $original->(@_);
        };
        is(code { $cleanup_engine->all($cleanup_engine->query->select('id'), db_context => $ctx) },
          'db_context_refused', 'cleanup failure returns a structured sanitized error');
    }
    ok(!$cleanup_dbh->{Active}, 'failed context cleanup discards the connection');
    $dbh->do('DROP TABLE selecto_dbctx_test');
    pass('RAM PostgreSQL lifecycle complete');
}
done_testing;
