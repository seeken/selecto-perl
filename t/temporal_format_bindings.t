use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use lib 't/lib';
use TestPostgreSQL ();
use TestSelecto;
use Selecto;
use Selecto::API::EngineHandler ();
use Selecto::DateFormat ();

my @zones = ('UTC', 'America/New_York', 'Asia/Kathmandu', 'Australia/Lord_Howe', 'Etc/GMT+5');
my @formats = map { $_->{id} } @{Selecto::DateFormat->choices};
my $domain = Selecto::Domain->parse({
    schema_version => 3,
    domain_version => '1.0.0',
    name => 'Temporal_bindings',
    label => 'Temporal bindings',
    required_selected => ['id'],
    source => {
        source_table => 'selecto_temporal_bindings',
        rows => 'shared',
        primary_key => 'id',
        field_order => [qw(id naive day instant epoch active)],
        columns => {
            id => {
                type => 'integer',
            },
            naive => {
                type => 'naive_datetime',
                nullable => JSON::PP::true,
            },
            day => {
                type => 'date',
                nullable => JSON::PP::true,
            },
            instant => {
                type => 'utc_datetime',
                nullable => JSON::PP::true,
            },
            epoch => {
                type => 'epoch_datetime',
                nullable => JSON::PP::true,
            },
            active => {
                type => 'boolean',
                hidden => JSON::PP::true,
            },
        },
    },
})->with_required_predicate(Selecto::Expression->eq('active', JSON::PP::true));

sub selection {
    my ($field) = @_;
    return map {
        my $source = $field eq 'epoch' ? Selecto::Expression->epoch_datetime($field) : $field;
        Selecto::Expression->datetime_format($source, $_)->as($_)
    } @formats;
}

subtest 'numbered placeholder occurrence accounting' => sub {
    my $engine = Selecto::Engine->new(domain => $domain,
        adapter => Selecto->adapter(duckdb => (temporary_relations => 1,dbh => TestSelecto::DBH->new)));
    for my $field (qw(naive day instant epoch)) {
        for my $zone (@zones) {
            my $statement = $engine->compile($engine->query->select(selection($field))->use_timezone($zone));
            my %markers = map { $_ => 1 } $statement->sql =~ /\$(\d+)/g;
            is_deeply [sort {$a <=> $b} keys %markers], [1 .. scalar @{$statement->params}],
                "$field in $zone has exactly one value per numbered parameter";
            unlike $statement->sql, qr/\?/, 'no anonymous markers are mixed with numbered parameters';
            unlike $statement->sql, qr/\Q$zone\E/, "$field in $zone does not interpolate caller zones"
                unless $zone eq 'UTC'; # The compiler also owns literal UTC normalization.
        }
    }
};

subtest 'PostgreSQL DATE midnight follows the requested timezone, not the session' => sub {
    my $database = $ENV{SELECTO_PERL_TEST_POSTGRES_URL};
    plan skip_all => 'disposable API PostgreSQL database is not configured' unless defined $database && length $database;
    plan skip_all => 'DBD::Pg is required' unless eval {require DBI; require DBD::Pg; 1};
    my $dbh = DBI->connect(TestPostgreSQL->connection,
        {RaiseError=>1,PrintError=>0,AutoCommit=>1});
    $dbh->do('CREATE TEMP TABLE selecto_temporal_bindings(id INTEGER,day DATE,naive TIMESTAMP,instant TIMESTAMPTZ,epoch NUMERIC(20,6),active BOOLEAN)');
    $dbh->do(q{INSERT INTO selecto_temporal_bindings VALUES(1,'1969-12-31','2024-01-01 10:00:00','2024-01-01 10:00:00+00',1704103200,true)});
    $dbh->do(q{INSERT INTO selecto_temporal_bindings(id,naive,active) VALUES
        (2,'2024-03-10 02:30:00',true),(3,'2024-11-03 01:30:00',true)});
    my $engine = Selecto::Engine->new(domain => $domain,
        adapter => Selecto->adapter(postgresql => (temporary_relations => 1,dbh => $dbh)));
    my $handler = Selecto::API::EngineHandler->new;
    for my $case (
        ['America/New_York', '1969-12-31T00:00:00.000-05:00', -68400, '-05:00'],
        ['UTC', '1969-12-31T00:00:00.000Z', -86400, '+00:00'],
    ) {
        my ($zone, @expected) = @$case;
        my ($naive_timestamp, $naive_epoch) = $zone eq 'UTC'
            ? ('2024-01-01T10:00:00.000Z', 1704103200)
            : ('2024-01-01T10:00:00.000-05:00', 1704121200);
        my $request = {select => [map {{field => 'day', format => $_, alias => $_}}
            qw(rfc3339_millis epoch_seconds timezone_offset day)],
            timezone => $zone, filters => [{field => 'id', op => 'eq', value => 1}]};
        for my $session ('UTC', 'Pacific/Honolulu') {
            $dbh->do("SET TIME ZONE '$session'"); # Authored fixture zone only.
            is_deeply $handler->query($engine, $request)->{rows},
                [[1, @expected, '1969-12-31']], "$zone DATE midnight ignores session $session";
            my $all = {select => [map {{field => 'day', format => $_, alias => $_}} @formats],
                timezone => $zone, filters => [{field => 'id', op => 'eq', value => 1}]};
            my %expected_all = (
                iso8601 => '1969-12-31', rfc3339_millis => $expected[0], epoch_seconds => $expected[1],
                epoch_milliseconds => $expected[1] * 1000, day => '1969-12-31', time => '00:00:00',
                day_hour => '1969-12-31 00', day_minute => '1969-12-31 00:00', week => '1970-W01',
                iso_week => '1970-W01', iso_week_date => '1970-W01-3', month => '1969-12', quarter => '1969-Q4',
                year => '1969', month_of_year => '12', day_of_month => '31', day_of_week => 'Wednesday',
                day_of_week_num => '3', day_of_year => '365', hour => '00', timezone_offset => $expected[2],
                us_date => '12/31/1969', us_datetime => '12/31/1969 12:00 AM',
            );
            is_deeply [sort keys %expected_all], [sort @formats], 'an expected DATE value for every format';
            is_deeply $handler->query($engine, $all)->{rows}, [[1, @expected_all{@formats}]],
                "$zone every DATE format ignores session $session";
            my $naive = {select => [map {{field => 'naive', format => $_, alias => $_}}
                qw(iso8601 rfc3339_millis epoch_seconds day_hour)], timezone => $zone,
                filters => [{field => 'id', op => 'eq', value => 1}]};
            is_deeply $handler->query($engine, $naive)->{rows},
                [[1, '2024-01-01T10:00:00', $naive_timestamp, $naive_epoch, '2024-01-01 10']],
                "$zone naive timestamp preserves wall time under session $session";
            my $instant_iso = $zone eq 'UTC'
                ? '2024-01-01T10:00:00Z' : '2024-01-01T05:00:00-05:00';
            my $instant_rfc = $zone eq 'UTC'
                ? '2024-01-01T10:00:00.000Z' : '2024-01-01T05:00:00.000-05:00';
            for my $field (qw(instant epoch)) {
                my $request = {select => [map {{field => $field, format => $_, alias => $_}}
                    qw(iso8601 rfc3339_millis epoch_seconds epoch_milliseconds day_hour timezone_offset)],
                    timezone => $zone, filters => [{field => 'id', op => 'eq', value => 1}]};
                is_deeply $handler->query($engine, $request)->{rows},
                    [[1, $instant_iso, $instant_rfc, 1704103200, 1704103200000,
                        ($zone eq 'UTC' ? '2024-01-01 10' : '2024-01-01 05'),
                        ($zone eq 'UTC' ? '+00:00' : '-05:00')]],
                    "$zone $field display ignores session $session";
            }
        }
    }
    for my $case (
        [2, 'UTC', '2024-03-10T02:30:00', '2024-03-10T02:30:00.000Z', 1710037800, '2024-03-10 02', '+00:00'],
        [2, 'America/New_York', '2024-03-10T02:30:00', '2024-03-10T03:30:00.000-04:00', 1710055800, '2024-03-10 02', '-04:00'],
        [3, 'UTC', '2024-11-03T01:30:00', '2024-11-03T01:30:00.000Z', 1730597400, '2024-11-03 01', '+00:00'],
        [3, 'America/New_York', '2024-11-03T01:30:00', '2024-11-03T01:30:00.000-05:00', 1730615400, '2024-11-03 01', '-05:00'],
    ) {
        my ($id, $zone, $iso, $rfc, $epoch, $day_hour, $offset) = @$case;
        my $request = {select => [map {{field => 'naive', format => $_, alias => $_}}
            qw(iso8601 rfc3339_millis epoch_seconds epoch_milliseconds day_hour timezone_offset)],
            timezone => $zone, filters => [{field => 'id', op => 'eq', value => $id}]};
        for my $session ('UTC', 'Pacific/Honolulu') {
            $dbh->do("SET TIME ZONE '$session'"); # Authored fixture zones only.
            is_deeply $handler->query($engine, $request)->{rows},
                [[$id, $iso, $rfc, $epoch, $epoch * 1000, $day_hour, $offset]],
                "$zone naive DST row $id ignores session $session";
        }
    }
    $dbh->disconnect;
};

subtest 'all temporal formats execute equivalently on PostgreSQL and DuckDB' => sub {
    my $database = $ENV{SELECTO_PERL_TEST_POSTGRES_URL};
    plan skip_all => 'disposable API PostgreSQL database is not configured' unless defined $database && length $database;
    plan skip_all => 'both DBI drivers are required' unless eval {require DBI; require DBD::Pg; require DBD::DuckDB; 1};
    my @handles = (
        DBI->connect(TestPostgreSQL->connection,{RaiseError=>1,PrintError=>0,AutoCommit=>1}),
        DBI->connect('dbi:DuckDB:dbname=:memory:',undef,undef,{RaiseError=>1,PrintError=>0,AutoCommit=>1}),
    );
    my @engines;
    for my $index (0..1) {
        my $dbh = $handles[$index];
        $dbh->do(q{SET TIME ZONE 'Pacific/Honolulu'});
        $dbh->do('CREATE TEMP TABLE selecto_temporal_bindings (id INTEGER, naive TIMESTAMP, day DATE, instant TIMESTAMPTZ, epoch DECIMAL(24,6), active BOOLEAN)');
        $dbh->do(q{INSERT INTO selecto_temporal_bindings(id,naive,epoch,active) VALUES
            (1,'1969-12-31 23:59:59.999999',-0.000001,true),
            (2,'2024-03-10 02:30:00.000001',1710055800,true),
            (3,'2024-11-03 01:30:00.100001',1730611800,true),
            (4,'2024-02-29 12:34:56.001001',1709208000,true),
            (5,NULL,NULL,true),(6,'2024-01-01 00:00:00',1704067200,false)});
        $dbh->do('UPDATE selecto_temporal_bindings SET day=CAST(naive AS DATE), instant=TO_TIMESTAMP(epoch)');
        push @engines, Selecto::Engine->new(domain => $domain,
            adapter => Selecto->adapter(($index ? 'duckdb' : 'postgresql') => (temporary_relations => 1, dbh => $dbh)));
    }
    my $handler = Selecto::API::EngineHandler->new;
    for my $case (
        ['UTC', '1969-12-31T23:59:59Z', '1969-12-31T23:59:59.999Z', '23:59:59', '23', '+00:00', '11:59 PM'],
        ['America/New_York', '1969-12-31T18:59:59-05:00', '1969-12-31T18:59:59.999-05:00', '18:59:59', '18', '-05:00',
            '6:59 PM'],
    ) {
        my ($zone, $iso, $rfc, $time, $hour, $offset, $us_time) = @$case;
        my %expected = (
            iso8601 => $iso, rfc3339_millis => $rfc, epoch_seconds => -1, epoch_milliseconds => -1,
            day => '1969-12-31', time => $time, day_hour => "1969-12-31 $hour", day_minute => "1969-12-31 $hour:59",
            week => '1970-W01', iso_week => '1970-W01', iso_week_date => '1970-W01-3', month => '1969-12',
            quarter => '1969-Q4', year => '1969', month_of_year => '12', day_of_month => '31',
            day_of_week => 'Wednesday', day_of_week_num => '3', day_of_year => '365', hour => $hour,
            timezone_offset => $offset, us_date => '12/31/1969', us_datetime => "12/31/1969 $us_time",
        );
        is_deeply [sort keys %expected], [sort @formats], 'an expected epoch value for every format';
        my $request = {select => ['id', map {{field => 'epoch', format => $_, alias => $_}} @formats],
            timezone => $zone, filters => [{field => 'id', op => 'eq', value => 1}]};
        my $nullable = {select => ['id', map {{field => 'epoch', format => $_, alias => $_}} @formats],
            timezone => $zone, filters => [{field => 'id', op => 'eq', value => 5}]};
        for my $session ('UTC', 'Pacific/Honolulu') {
            $handles[0]->do("SET TIME ZONE '$session'"); # Authored fixture zones only.
            is_deeply $handler->query($engines[0], $request)->{rows}, [[1, @expected{@formats}]],
                "$zone negative fractional epoch follows floor under session $session";
            is_deeply $handler->query($engines[0], $nullable)->{rows}, [[5, (undef) x @formats]],
                "$zone NULL epoch preserves all formatted NULLs under session $session";
        }
    }
    for my $index (0..1) {
        my $engine = $engines[$index];
        for my $case (
            ['UTC', '1969-12-31T00:00:00.000Z', -86400, '+00:00'],
            ['America/New_York', '1969-12-31T00:00:00.000-05:00', -68400, '-05:00'],
            ['Asia/Kathmandu', '1969-12-31T00:00:00.000+05:30', -106200, '+05:30'],
        ) {
            my ($zone, @expected) = @$case;
            my $request = {select => [map {{field => 'day', format => $_, alias => $_}}
                qw(rfc3339_millis epoch_seconds timezone_offset)],
                timezone => $zone, filters => [{field => 'id', op => 'eq', value => 1}]};
            for my $session ('Pacific/Honolulu', 'UTC') {
                $handles[$index]->do("SET TIME ZONE '$session'"); # Authored fixture values only.
                my $result = $handler->query($engine, $request);
                is_deeply $result->{rows}, [[1, @expected]],
                    "adapter $index DATE midnight in $zone is independent of session $session";
            }
        }
        $handles[$index]->do(q{SET TIME ZONE 'Pacific/Honolulu'});
    }
    for my $field (qw(naive day instant epoch)) {
        for my $zone (@zones) {
            my $request = {select => [map {{field => $field, format => $_, alias => $_}} @formats],
                timezone => $zone, order_by => [{field => 'id'}],
                filters => [{field => 'id', op => 'gte', value => 1}]};
            my @observations = map { $handler->query($_, $request) } @engines;
            is_deeply $observations[1]{columns}, $observations[0]{columns}, "$field in $zone preserves formatted aliases";
            is_deeply $observations[1]{rows}, $observations[0]{rows}, "$field in $zone matches live PostgreSQL for every format";
            is scalar @{$observations[1]{rows}}, 5, "$field in $zone retains required scope and NULL row";
        }
    }
    $_->disconnect for @handles;
};
done_testing;
