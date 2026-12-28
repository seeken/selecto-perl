use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use JSON::PP ();
use Mojo::URL ();
use Selecto;
use Selecto::API::EngineHandler;
use Selecto::API::RemoteQuery;
use Selecto::API::Explorer;

{
    package ClockPG;
    use Mojo::Base 'Selecto::PostgreSQL';
    sub _sample_read_clock {
        my ($self, $sql) = @_;
        ++$self->{samples};
        die "synthetic sampling failure\n" if $self->{fail_sample};
        return $self->SUPER::_sample_read_clock($sql);
    }
}
my $json = JSON::PP->new->utf8;
my $clock = '2026-03-15T03:30:00Z';
sub engine {
    my ($adapter) = @_;
    my $domain = Selecto::Domain->parse({
        schema_version => 3,
        domain_version => '1',
        name => 'Clock_events',
        label => 'Clock events',
        source => {
            source_table => 'clock_events',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id instant day)],
            columns => {
                id => {
                    type => 'integer',
                },
                instant => {
                    type => 'utc_datetime',
                },
                day => {
                    type => 'date',
                },
            },
        },
    });
    return Selecto::Engine->new(domain => $domain, adapter => $adapter);
}
sub explorer {
    return Selecto::API::Explorer->new(base_path => '/clock', id => 'clock',
        publication => 'clock-v1', clock => $clock, count_exact => 1, @_);
}
sub post {
    my ($host, $engine, $query) = @_;
    my $response = $host->request($engine, {method => 'POST', path => '/clock/explorer-query',
        content_type => 'application/json', accept => 'application/json',
        body => {format => 'selecto.explorer-query', format_version => 1, query => $query}});
    is $response->{status}, 200, 'read succeeds' or diag $response->{body};
    return $json->decode($response->{body});
}
subtest 'SQLite UTC and database today without a configured clock' => sub {
    my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0});
    $dbh->do('CREATE TABLE clock_events (id INTEGER, instant TEXT, day TEXT)');
    $dbh->do('INSERT INTO clock_events VALUES (1, CURRENT_TIMESTAMP, CURRENT_DATE)');
    my $e = engine(Selecto->adapter(sqlite => dbh => $dbh));
    my ($today) = $dbh->selectrow_array('SELECT CURRENT_DATE');
    is_deeply $e->adapter->read_clock, {timezone => 'UTC', today => $today}, 'SQLite clock is database UTC date';
    my $h = Selecto::API::EngineHandler->new;
    my $r = $h->query($e, {select => ['id'], filters => [{field => 'day', op => 'date_shortcut', value => 'today'}]});
    is_deeply $r->{rows}, [[1]], 'today shortcut uses the connection date';
    is $r->{meta}{timezone}, 'UTC', 'handler echoes UTC without as_of';
    my $token = $h->query($e, {select => ['id'], as_of => 'yesterday'});
    is $token->{meta}{as_of_date}, Selecto::AsOf->resolve('yesterday', 'UTC', $today), 'token uses sampled date';
    my $remote = Selecto::API::RemoteQuery->new;
    my $answer = $remote->query($e, {format => 'selecto.remote-query', format_version => 1, query => {select => ['id']}});
    is $answer->{meta}{timezone}, 'UTC', 'scalar wire envelope echoes timezone';
    my $export = post(explorer(), $e, {select => ['id'], export => {all_rows => JSON::PP::true, shape => 'rows'}});
    is $export->{meta}{timezone}, 'UTC', 'JSON export echoes timezone without as_of';
    $dbh->disconnect;
};
subtest 'DuckDB samples its embedded session' => sub {
    plan skip_all => 'DBD::DuckDB unavailable' unless eval { require DBD::DuckDB; 1 };
    my $dbh = DBI->connect('dbi:DuckDB:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0});
    $dbh->do(q{SET TIME ZONE 'America/Los_Angeles'});
    my $a = Selecto->adapter(duckdb => dbh => $dbh);
    my ($date) = $dbh->selectrow_array('SELECT CURRENT_DATE');
    is_deeply $a->read_clock, {timezone => 'America/Los_Angeles', today => $date}, 'DuckDB date and zone come from the connection';
    is $a->read_clock(today => $clock)->{today}, '2026-03-14', 'trusted instant wins in the sampled zone';
    $dbh->disconnect;
};
subtest 'PostgreSQL zone precedence, clock precedence and request snapshot' => sub {
    my $url = $ENV{SELECTO_PERL_TEST_POSTGRES_URL};
    plan skip_all => 'SELECTO_PERL_TEST_POSTGRES_URL not configured' unless $url;
    plan skip_all => 'DBD::Pg unavailable' unless eval { require DBD::Pg; 1 };
    my $u = Mojo::URL->new($url);
    my $dbh = DBI->connect('dbi:Pg:dbname=' . substr($u->path, 1) . ';host=' . $u->host . ';port=' . $u->port,
        $u->username, $u->password, {RaiseError => 1, PrintError => 0, pg_enable_utf8 => 1});
    $dbh->do(q{SET TIME ZONE 'America/Los_Angeles'});
    $dbh->do('CREATE TEMP TABLE clock_events (id INTEGER, instant TIMESTAMPTZ, day DATE)');
    $dbh->do(q{INSERT INTO clock_events VALUES
        (1, '2026-03-14T06:30:00Z', '2026-03-13'),
        (2, '2026-03-14T08:30:00Z', '2026-03-14'),
        (3, '2026-03-15T03:30:00Z', '2026-03-14'),
        (4, '2026-03-15T08:30:00Z', '2026-03-15')});
    my $role = 'as_of_dbclock_perl_reader_' . $$;
    $dbh->do("CREATE ROLE $role");
    $dbh->do("GRANT SELECT ON clock_events TO $role");
    my $a = ClockPG->new(dbh => $dbh, allowed_roles => [$role], allowed_settings => ['TimeZone']);
    my $e = engine($a);
    for my $case ([undef, undef, 'America/Los_Angeles', '2026-03-13'],
        ['UTC', undef, 'UTC', '2026-03-14'],
        [undef, 'Asia/Tokyo', 'Asia/Tokyo', '2026-03-14'],
        ['UTC', 'Asia/Tokyo', 'UTC', '2026-03-14']) {
        my ($request_zone, $default_zone, $expected_zone, $expected_date) = @$case;
        my $h = Selecto::API::EngineHandler->new(today => $clock, default_timezone => $default_zone);
        my $r = $h->query($e, {select => ['id'], as_of => 'yesterday',
            (defined($request_zone) ? (timezone => $request_zone) : ())});
        is $r->{meta}{timezone}, $expected_zone, 'zone precedence';
        is $r->{meta}{as_of_date}, $expected_date, 'trusted clock date in effective zone';
    }
    my $host = explorer();
    $a->with_db_context({role => $role, settings => {TimeZone => 'Asia/Tokyo'}}, sub {
        my $context_read = post($host, $e, {select => ['id'], as_of => 'yesterday'});
        is $context_read->{meta}{timezone}, 'Asia/Tokyo', 'sampling follows db_context setup';
        is $context_read->{meta}{as_of_date}, '2026-03-14', 'context zone owns the trusted date';
    });
    is(($dbh->selectrow_array(q{SELECT current_setting('TimeZone')}))[0],
        'America/Los_Angeles', 'context sample leaves host session intact');
    my $default = post(explorer(default_timezone => 'Asia/Tokyo'), $e,
        {select => ['id'], as_of => 'yesterday'});
    is $default->{meta}{timezone}, 'Asia/Tokyo', 'Explorer host default wins';
    {
        no warnings 'redefine';
        local *Selecto::AsOf::_now = sub { '2026-03-15T23:30:00Z' };
        my $host_day = $a->read_clock(timezone => 'Asia/Tokyo');
        is $host_day->{today}, '2026-03-16', 'explicit zone without a clock uses host instant in that zone';
    }

    my $today_rows = post($host, $e, {select => ['id'], order_by => [{field => 'id'}],
        filters => [{field => 'instant', op => 'date_shortcut', value => 'today'}]});
    is_deeply $today_rows->{data}{rows}, [[2], [3]], 'today matches exactly the LA calendar day';

    for my $q (
        {select => ['id'], as_of => 'yesterday'},
        {select => [{group => 'd'}, {aggregate => 'count', alias => 'n'}], group_by => [{field => 'instant', format => 'day', alias => 'd'}]},
        {select => ['id'], filters => [{field => 'instant', op => 'date_shortcut', value => 'today'}]},
        {select => ['id'], count => 'exact'},
        {select => ['id'], as_of => 'yesterday', export => {all_rows => JSON::PP::true, shape => 'rows'}},
        {select => ['day', {group => 'd'}, {aggregate => 'count', alias => 'n'}],
            group_by => ['day', {field => 'instant', format => 'day', alias => 'd'}], pivot => {column => 'd'}},
        {select => ['day', {group => 'd'}, {aggregate => 'count', alias => 'n'}],
            group_by => ['day', {field => 'instant', format => 'day', alias => 'd'}],
            pivot => {column => 'd'}, count => 'exact',
            export => {all_rows => JSON::PP::true, shape => 'rows'}},
    ) {
        $a->{samples} = 0;
        my $implicit = post($host, $e, $q);
        is $a->{samples}, 1, 'one database sample for all request compilations';
        my $explicit = post($host, $e, {%$q, timezone => 'America/Los_Angeles'});
        is_deeply $implicit, $explicit, 'session zone equals explicit zone including all metadata';
    }
    my ($dbday) = $dbh->selectrow_array('SELECT CURRENT_DATE');
    my $r = Selecto::API::EngineHandler->new->query($e, {select => ['id'], as_of => 'yesterday'});
    is $r->{meta}{as_of_date}, Selecto::AsOf->resolve('yesterday', 'America/Los_Angeles', $dbday), 'no-clock token uses CURRENT_DATE';
    my $native = $e->query->select('id')->as_of('yesterday');
    is_deeply $e->compile($native)->params,
        $e->compile($native->as_of(Selecto::AsOf->resolve('yesterday', 'America/Los_Angeles', $dbday)))->params,
        'library token uses database date';
    $a->default_timezone('Asia/Tokyo');
    is $a->read_clock(today => $clock)->{timezone}, 'Asia/Tokyo', 'library default-zone hook';
    $a->default_timezone(undef);
    $dbh->do(q{SET TIME ZONE '<+03>-03'});
    is post($host, $e, {select => ['id'], as_of => 'yesterday'})->{meta}{timezone}, 'UTC', 'non-IANA session falls back to UTC';
    $a->{samples} = 0;
    my $utc = post(explorer(supports => {timezones => 'utc'}), $e, {select => ['id'], as_of => 'yesterday'});
    is $utc->{meta}{timezone}, 'UTC', 'utc-only host defaults to UTC';
    is $a->{samples}, 0, 'utc-only host does not sample the session zone';
    $a->{fail_sample} = 1;
    my $bad = $host->request($e, {method => 'POST', path => '/clock/explorer-query', content_type => 'application/json',
        body => {format => 'selecto.explorer-query', format_version => 1, query => {select => ['id']}}});
    is $bad->{status}, 500, 'sampling failure is an execution error';
    is $json->decode($bad->{body})->{error}{code}, 'internal_failure', 'existing wire error mapping';
    $a->{fail_sample} = 0;
    $dbh->do('DROP TABLE clock_events');
    $dbh->do("DROP ROLE $role");
    $dbh->disconnect;
};
done_testing;
