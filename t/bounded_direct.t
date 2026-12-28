use 5.034;
use strict;
use warnings;
use Test::More;
use Selecto;
use Selecto::API::RemoteQuery;
use Selecto::BoundedQuery;
use JSON::PP ();
use File::Temp ();
use lib 't/lib';
use TestPostgreSQL ();
use TestSelecto;

sub code {
    my ($run) = @_;
    my $ok = eval { $run->(); 1 };
    return $ok ? 'ok' : ref($@) && $@->can('code') ? $@->code : "$@";
}
sub statement {
    my ($sql, $params, $columns) = @_;
    return Selecto::Statement->new(sql => $sql, params => $params // [], columns => $columns // ['value'],
        adapter_name => 'postgresql');
}

subtest 'scalar column statement' => sub {
    my $adapter = Selecto->adapter(postgresql => (temporary_relations => 1,default_timezone => 'UTC', dbh => TestSelecto::DBH->new));
    my $rows = statement(q{SELECT "id", "label" FROM t WHERE a = $1 AND b = $2 AND c = '$1' ORDER BY "id" LIMIT 26},
        [10, 20], ['id', 'label']);
    my $total = statement(q{SELECT COUNT(DISTINCT "id") AS "total" FROM t WHERE a = $1 AND b = $2 AND c = '$2'},
        [10, 20], ['total']);
    my $combined = $adapter->scalar_column_statement($rows, $total, 'selecto_total');
    is $combined->sql, q{SELECT selecto_rows.*, (SELECT COUNT(DISTINCT "id") AS "total" FROM t WHERE a = $3 AND b = $4 AND c = '$2') AS selecto_total FROM (SELECT "id", "label" FROM t WHERE a = $1 AND b = $2 AND c = '$1' ORDER BY "id" LIMIT 26) AS selecto_rows},
        'scalar placeholders follow the outer statement, quoted text untouched';
    is_deeply $combined->params, [10, 20, 10, 20], 'outer parameters, then the scalar parameters';
    is_deeply $combined->columns, ['id', 'label', 'selecto_total'], 'the scalar is the last column';
    is code(sub { $adapter->scalar_column_statement($rows, $total, 'label') }), 'invalid_query', 'alias may not shadow a column';
    is code(sub { $adapter->scalar_column_statement($rows, $total, 'Bad Alias') }), 'invalid_query', 'alias must be an identifier';
    is code(sub { $adapter->scalar_column_statement($rows, $rows, 'selecto_total') }), 'invalid_query',
        'the scalar statement must have one column';
    ok !$adapter->bounded_direct_supported, 'test handles cannot run bounded results directly';
};

subtest 'PostgreSQL direct bounded execution' => sub {
    my $database = $ENV{SELECTO_PERL_TEST_POSTGRES_URL};
    plan skip_all => 'disposable PostgreSQL unavailable' unless $database && eval { require DBI; require DBD::Pg; 1 };
    my $dbh = DBI->connect(TestPostgreSQL->connection,
        {RaiseError => 1, PrintError => 0, AutoCommit => 0});
    $dbh->do('CREATE TEMP TABLE direct_rows (id integer primary key, label text)');
    $dbh->do('INSERT INTO direct_rows SELECT n, ' . q{'row ' || n} . ' FROM generate_series(1, 150) n');
    $dbh->do('CREATE TEMP VIEW slow_rows AS SELECT id, label FROM direct_rows WHERE pg_sleep(0.02) IS NOT NULL');
    $dbh->commit;
    my $domain = Selecto::Domain->new(
    name => 'Direct_rows',
    label => 'Direct rows',
    table => 'direct_rows',
    rows => 'shared',
    primary_key => 'id',
    fields => {id => 'integer', label => 'string'},
);
    my $engine = Selecto::Engine->new(domain => $domain, adapter => Selecto->adapter(postgresql => (temporary_relations => 1,default_timezone => 'UTC', dbh => $dbh)));
    my $timeout = sub { ($dbh->selectrow_array('SHOW statement_timeout'))[0] };
    my @sql;
    my $page = $engine->query->select('id', 'label')->order_by('id')->limit(26);
    {
        no warnings 'redefine';
        my $prepare = \&DBI::db::prepare;
        my $do = \&DBI::db::do;
        local *DBI::db::prepare = sub { push @sql, $_[1]; goto &$prepare };
        local *DBI::db::do = sub { push @sql, $_[1]; goto &$do };
        my $result = Selecto::BoundedQuery->all($engine, $page, max_rows => 10_000);
        is scalar(@{$result->{rows}}), 26, 'the page comes back whole';
        is_deeply $result->{rows}[0], [1, 'row 1'], 'in order';
    }
    ok !grep({ /\b(?:DECLARE|FETCH)\b/ } @sql), 'no cursor for a one-batch page';
    is scalar(grep { /\ASAVEPOINT \w+; SELECT .*set_config\('statement_timeout'/s } @sql), 1,
        'its savepoint opens with its timeout, in one round trip';
    is scalar(grep { /\AROLLBACK TO SAVEPOINT (selecto_budget\w+); RELEASE SAVEPOINT \1\z/ } @sql), 1,
        'and is rolled back and released in one more';
    is $timeout->(), '0', 'the timeout ends with the page';

    # Its round trips, from libpq's trace: each ends with the server's ReadyForQuery.
    my $traced = sub {
        my ($work) = @_;
        my ($fh, $path) = File::Temp::tempfile(UNLINK => 1);
        $dbh->pg_server_trace($fh);
        my $ok = eval { $work->(); 1 };
        my $error = $@;
        $dbh->pg_server_untrace;
        close $fh;
        die $error unless $ok;
        open my $read, '<', $path or die $!;
        my $wire = do { local $/; <$read> };
        # Before libpq 14, PQtrace logs primitive reads. Match the completed
        # ReadyForQuery including its state, not a peek at its header.
        return {trips => scalar(() = $wire =~ /(?:\tB\t\d+\tReadyForQuery|^From backend> Z\nFrom backend \(#4\)> 5\nFrom backend> [ITE]$)/gm),
            pings => scalar(() = $wire =~ /(?:\tF\t\d+\tQuery\t |^To backend> )"\/\* DBD::Pg ping test/gm)};
    };
    my $local_status = $dbh->can('pg_transaction_status') ? 1 : 0;
    is_deeply $traced->(sub { Selecto::BoundedQuery->all($engine, $page, max_rows => 10_000) }), {trips => $local_status ? 3 : 4, pings => $local_status ? 0 : 1},
        'savepoint, query and rollback; older drivers also ping';
    is_deeply $traced->(sub { $engine->adapter->execute_query(statement('SELECT 1 AS n')) }), {trips => $local_status ? 1 : 2, pings => $local_status ? 0 : 1},
        'a read outside a new savepoint checks the current transaction state';
    ok eval { $dbh->do('SELECT pg_sleep(0.05)'); 1 }, 'the host transaction runs on under its own timeout';
    my $all = Selecto::BoundedQuery->all($engine, $engine->query->select('id')->order_by('id'), max_rows => 10_000);
    is scalar(@{$all->{rows}}), 150, 'a result larger than one batch still streams';
    is $timeout->(), '0', 'and leaves no timeout behind either, however far it re-armed';
    $dbh->rollback;

    # A page that times out fails alone: its savepoint keeps the host's transaction usable.
    my $slow = Selecto::Engine->new(adapter => Selecto->adapter(postgresql => (temporary_relations => 1,default_timezone => 'UTC', dbh => $dbh)),
        domain => Selecto::Domain->new(
    name => 'Slow_rows',
    label => 'Slow rows',
    table => 'slow_rows',
    rows => 'shared',
    primary_key => 'id',
    fields => {id => 'integer', label => 'string'},
));
    my $slow_page = $slow->query->select('id', 'label')->order_by('id')->limit(26);
    isnt code(sub { Selecto::BoundedQuery->all($slow, $slow_page, max_rows => 10_000, timeout_ms => 100) }), 'ok',
        'a page past its budget fails';
    is_deeply [$dbh->selectrow_array('SELECT 1')], [1], 'the host transaction is still usable';
    is $timeout->(), '0', 'with no timeout left behind';
    # A stricter budget never clamps a later, larger one.
    Selecto::BoundedQuery->all($engine, $page, max_rows => 10_000, timeout_ms => 100);
    is code(sub { Selecto::BoundedQuery->all($slow, $slow_page, max_rows => 10_000, timeout_ms => 5000) }), 'ok',
        'a later page gets its own whole budget';
    # A transaction-scoped host timeout is kept, and stays the stricter ceiling.
    $dbh->do(q{SET LOCAL statement_timeout = '7s'});
    Selecto::BoundedQuery->all($engine, $page, max_rows => 10_000);
    is $timeout->(), '7s', 'the host SET LOCAL survives a page';
    $dbh->rollback;

    # A direct page, then a streamed result, in one transaction that commits: every
    # budget is transaction-scoped, so none can restore a transaction-scoped value as
    # the session's and leave it behind on the connection.
    Selecto::BoundedQuery->all($engine, $page, max_rows => 10_000);
    Selecto::BoundedQuery->all($engine, $engine->query->select('id')->order_by('id'), max_rows => 10_000);
    $dbh->commit;
    is $timeout->(), '0', 'no timeout outlives a committed transaction';
    $dbh->do(q{SET statement_timeout = '700ms'});
    $dbh->commit;
    Selecto::BoundedQuery->all($engine, $page, max_rows => 10_000);
    is $timeout->(), '700ms', 'a stricter session timeout is kept';
    $dbh->rollback;
    is $timeout->(), '700ms', 'and is the session setting again afterwards';
    $dbh->do('SET statement_timeout = 0');
    $dbh->commit;
    $dbh->disconnect;

    # Autocommit RemoteQuery (AP001 shape): 1 RT pipelined on DBD::Pg 3.22+,
    # 3 RTs sequentially on stock DBD::Pg, zero pings, session TimeZone echoed.
    my $ac = DBI->connect(TestPostgreSQL->connection,
        {RaiseError => 1, PrintError => 0, AutoCommit => 1, pg_enable_utf8 => 1});
    $ac->do('CREATE TEMP TABLE api_direct_rows (id integer primary key, status text, total numeric(12,2), shipped_on date)');
    $ac->do(q{INSERT INTO api_direct_rows VALUES (1234, 'paid', 12.50, '2025-03-01')});
    $ac->do(q{SET TIME ZONE 'America/Los_Angeles'});
    my $api_domain = Selecto::Domain->parse({
        schema_version => 3,
        name => 'API_Direct',
        label => 'API Direct',
        domain_version => '1',
        source => {
            source_table => 'api_direct_rows',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id status total shipped_on)],
            columns => {
                id => {
                    type => 'integer',
                },
                status => {
                    type => 'string',
                },
                total => {
                    type => 'decimal',
                },
                shipped_on => {
                    type => 'date',
                },
            },
        },
    }, strict => 1);
    my $api_adapter = Selecto->adapter(postgresql => (dbh => $ac, canonical_values => 1));
    my $api_engine  = Selecto::Engine->new(domain => $api_domain, adapter => $api_adapter);
    my $api_host    = Selecto::API::RemoteQuery->new(base_path => '/api/test');
    my $api_req     = {
        method => 'POST', path => '/api/test/query', content_type => 'application/json',
        body => {
            format => 'selecto.remote-query', format_version => 1, request_id => 'ap1',
            domain => {fingerprint => $api_domain->fingerprint},
            query => {
                select => [qw(id status total shipped_on)],
                filters => [{field => 'id', op => 'eq', value => 1234}],
                limit => 1,
            },
        },
    };
    my $ac_traced = sub {
        my ($work) = @_;
        my ($fh, $path) = File::Temp::tempfile(UNLINK => 1);
        $ac->pg_server_trace($fh);
        my $ok = eval { $work->(); 1 };
        my $error = $@;
        $ac->pg_server_untrace;
        close $fh;
        die $error unless $ok;
        open my $read, '<', $path or die $!;
        my $wire = do { local $/; <$read> };
        my ($trips, $dir) = (0, '');
        for my $line (split /\n/, $wire) {
            my $next = $line =~ /\t([FB])\t/ ? $1
                     : $line =~ /^(To|From) backend>/ ? ($1 eq 'To' ? 'F' : 'B')
                     : next;
            $trips++ if $next eq 'B' && $dir eq 'F';
            $dir = $next;
        }
        return {
            trips => $trips,
            pings => scalar(() = $wire =~ /(?:\tF\t\d+\tQuery\t |^To backend> )"\/\* DBD::Pg ping test/gm),
        };
    };
    my $api_res;
    my $api_wire = $ac_traced->(sub { $api_res = $api_host->request($api_engine, $api_req) });
    is $api_res->{status}, 200, 'autocommit RemoteQuery succeeds';
    my $api_body = JSON::PP->new->utf8->decode($api_res->{body});
    is_deeply $api_body->{data}{rows}, [[1234, 'paid', '12.5', '2025-03-01']], 'autocommit RemoteQuery returns exact row';
    is $api_body->{meta}{timezone}, 'America/Los_Angeles', 'autocommit RemoteQuery echoes session TimeZone';
    is $api_wire->{pings}, 0, 'autocommit RemoteQuery sends zero pg_ping probes';
    is $api_wire->{trips}, $api_adapter->_pg_pipeline_available ? 1 : 3,
        'autocommit RemoteQuery uses 1 RT (pipelined) or 3 RTs (stock DBD::Pg)';
    $ac->disconnect;
};

subtest 'direct own-transaction and pipelined bounded API reads (synthetic handle)' => sub {
    my $domain = Selecto::Domain->parse({
        schema_version => 3,
        name => 'Synthetic_API_Direct',
        label => 'Synthetic API Direct',
        domain_version => '1',
        source => {
            source_table => 'orders',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id status total shipped_on)],
            columns => {
                id => {
                    type => 'integer',
                },
                status => {
                    type => 'string',
                },
                total => {
                    type => 'decimal',
                },
                shipped_on => {
                    type => 'date',
                },
            },
        },
    }, strict => 1);
    my $make_req = sub {
        return {
            method => 'POST', path => '/api/perf/query', content_type => 'application/json',
            body => {
                format => 'selecto.remote-query', format_version => 1, request_id => 'ap001',
                domain => {fingerprint => $domain->fingerprint},
                query => {
                    select => [qw(id status total shipped_on)],
                    filters => [{field => 'id', op => 'eq', value => 1234}],
                    limit => 1,
                },
            },
        };
    };

    # 1. Pipeline path (DBD::Pg 3.22.0+): single pg_pipeline call = 1 RT.
    {
        no warnings qw(redefine once);
        local *DBI::db::DESTROY = sub {};
        local $SIG{__WARN__};
        my (@pipelines, @other_calls);
        my $zone_to_return = 'America/Los_Angeles';
        my %methods = (pg_pipeline => 1, pg_transaction_status => 1, pg_can_pipeline => 1);
        local *DBI::db::can = sub {
            my ($self, $m) = @_;
            return $methods{$m} ? sub {} : $self->UNIVERSAL::can($m);
        };
        local *DBI::db::pg_can_pipeline       = sub { 1 };
        local *DBI::db::pg_transaction_status = sub { 0 };
        local *DBI::db::pg_ping               = sub { push @other_calls, 'pg_ping'; 1 };
        local *DBI::db::do                    = sub { push @other_calls, "do:$_[1]"; '0E0' };
        local *DBI::db::selectrow_array       = sub { push @other_calls, "selectrow:$_[1]"; () };
        local *DBI::db::prepare               = sub { push @other_calls, "prepare:$_[1]"; undef };
        local *DBI::db::pg_pipeline           = sub {
            my ($self, $cmds) = @_;
            push @pipelines, $cmds;
            return [
                { status => 'PGRES_COMMAND_OK' },
                { status => 'PGRES_TUPLES_OK', rows => [['0', '5000ms', $zone_to_return]], types => ['text', 'text', 'text'] },
                { status => 'PGRES_TUPLES_OK', rows => [[1234, 'paid', '12.50', '2025-03-01', 0]], types => [qw(int4 text numeric date int4)] },
                { status => 'PGRES_COMMAND_OK' },
            ];
        };
        my $dbh = bless {
            Active => 1, AutoCommit => 1, Driver => { Name => 'Pg' },
            pg_enable_utf8 => 1, pg_utf8_flag => 1, pg_server_version => 170000,
        }, 'DBI::db';
        my $adapter = Selecto::PostgreSQL->new(dbh => $dbh, canonical_values => 1);
        my $engine  = Selecto::Engine->new(domain => $domain, adapter => $adapter);
        my $host    = Selecto::API::RemoteQuery->new(base_path => '/api/perf');
        my $res     = $host->request($engine, $make_req->());
        is $res->{status}, 200, 'pipelined AP001 succeeds';
        my $body = JSON::PP->new->utf8->decode($res->{body});
        is_deeply $body->{data}{rows}, [[1234, 'paid', '12.5', '2025-03-01']], 'pipelined AP001 decodes canonical row';
        is $body->{meta}{timezone}, 'America/Los_Angeles', 'pipelined AP001 returns session TimeZone';
        is scalar(@pipelines), 1, 'pipelined AP001 sends exactly 1 pg_pipeline burst';
        is scalar(@{$pipelines[0]}), 4, 'pipeline contains BEGIN, timeout+zone, bounded SELECT, ROLLBACK';
        is $pipelines[0][0]{sql}, 'BEGIN READ ONLY NOT DEFERRABLE', 'cmd 0 is BEGIN READ ONLY NOT DEFERRABLE';
        like $pipelines[0][1]{sql}, qr/set_config\('statement_timeout'.*current_setting\('TimeZone'\)/s, 'cmd 1 sets timeout and reads TimeZone';
        like $pipelines[0][2]{sql}, qr/selecto_bounded/, 'cmd 2 is bounded SELECT';
        ok $pipelines[0][2]{sync}, 'cmd 2 sets sync error boundary before ROLLBACK';
        is $pipelines[0][3]{sql}, 'ROLLBACK', 'cmd 3 is ROLLBACK';
        is_deeply \@other_calls, [], 'zero pings, zero savepoints, zero extra queries';

        # Non-IANA session zone falls back to UTC.
        $zone_to_return = '<+03>-03';
        my $res2 = $host->request($engine, $make_req->());
        is(JSON::PP->new->utf8->decode($res2->{body})->{meta}{timezone}, 'UTC', 'non-IANA session zone falls back to UTC');
    }

    # 2. Sequential path (stock DBD::Pg 3.21.2): 3 RTs, zero pings, zero savepoints.
    {
        package DirectOwn::STH;
        sub execute          { 1 }
        sub fetchall_arrayref { [[1234, 'paid', '12.50', '2025-03-01', 0]] }
        sub err              { undef }
        sub finish           { 1 }
    }
    {
        no warnings qw(redefine once);
        local *DBI::db::DESTROY = sub {};
        local $SIG{__WARN__};
        my @trace;
        local *DBI::db::can = sub {
            my ($self, $m) = @_;
            return undef if $m eq 'pg_pipeline' || $m eq 'pg_transaction_status' || $m eq 'pg_can_pipeline';
            return $self->UNIVERSAL::can($m);
        };
        local *DBI::db::pg_ping = sub { push @trace, 'pg_ping'; 1 };
        local *DBI::db::selectrow_array = sub {
            my ($self, $sql) = @_;
            push @trace, "selectrow:$sql";
            return (1, '5000ms', 'America/New_York');
        };
        local *DBI::db::prepare = sub {
            my ($self, $sql) = @_;
            push @trace, "prepare:$sql";
            return bless { pg_type => [qw(int4 text numeric date int4)] }, 'DirectOwn::STH';
        };
        local *DBI::db::do = sub {
            my ($self, $sql) = @_;
            push @trace, "do:$sql";
            return '0E0';
        };
        my $dbh = bless {
            Active => 1, AutoCommit => 1, Driver => { Name => 'Pg' },
            pg_enable_utf8 => 1, pg_utf8_flag => 1, pg_server_version => 170000,
        }, 'DBI::db';
        my $adapter = Selecto::PostgreSQL->new(dbh => $dbh, canonical_values => 1);
        my $engine  = Selecto::Engine->new(domain => $domain, adapter => $adapter);
        my $host    = Selecto::API::RemoteQuery->new(base_path => '/api/perf');
        my $res     = $host->request($engine, $make_req->());
        is $res->{status}, 200, 'stock-driver AP001 succeeds';
        my $body = JSON::PP->new->utf8->decode($res->{body});
        is_deeply $body->{data}{rows}, [[1234, 'paid', '12.5', '2025-03-01']], 'stock-driver AP001 decodes canonical row';
        is $body->{meta}{timezone}, 'America/New_York', 'stock-driver AP001 returns session TimeZone';
        is scalar(@trace), 3, 'stock-driver AP001 makes exactly 3 DB round trips';
        like $trace[0], qr/\Aselectrow:BEGIN; .*set_config\('statement_timeout'.*current_setting\('TimeZone'\).*CASE WHEN own THEN pg_catalog.set_config\('transaction_read_only'/s,
            'RT 1: BEGIN + timeout + TimeZone + READ ONLY';
        like $trace[1], qr/\Aprepare:WITH selecto_bounded/, 'RT 2: bounded SELECT';
        is $trace[2], 'do:ROLLBACK', 'RT 3: ROLLBACK';
    }
};

done_testing;
