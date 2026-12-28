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
use Selecto::Domain ();
use Selecto::Engine ();
use Selecto::Expression ();

sub temporal_domain {
    return Selecto::Domain->parse({
        schema_version => 3,
        domain_version => '1.0.0',
        name => 'Synthetic_instants',
        label => 'Synthetic instants',
        required_selected => ['id'],
        source => {
            source_table => 'selecto_epoch_timezone_fixture',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id instant epoch active)],
            columns => {
                id => {
                    type => 'integer',
                },
                instant => {
                    type => 'utc_datetime',
                },
                epoch => {
                    type => 'epoch_datetime',
                },
                active => {
                    type => 'boolean',
                    hidden => JSON::PP::true,
                },
            },
        },
    })->with_required_predicate(Selecto::Expression->eq('active', JSON::PP::true));
}

for my $name (qw(postgresql duckdb)) {
    subtest "$name compiled storage-to-instant boundary" => sub {
        my $engine = Selecto::Engine->new(domain => temporal_domain(),
            adapter => Selecto->adapter($name => (temporary_relations => 1,dbh => TestSelecto::DBH->new)));
        my $raw = $engine->compile($engine->query->select('epoch')->use_timezone('America/New_York'));
        like $raw->sql, qr/TO_TIMESTAMP\(s0\.epoch\) AT TIME ZONE /,
            'raw numeric storage becomes an instant before timezone conversion';
        unlike $raw->sql, qr/America\/New_York/, 'zone remains a bound value';
        is $raw->params->[0], 'America/New_York', 'zone parameter retained';
        my $explicit = Selecto::Expression->epoch_datetime('epoch');
        my $converted = $engine->compile($engine->query->select($explicit->as('local_time'))->use_timezone('America/New_York'));
        unlike $converted->sql, qr/TO_TIMESTAMP\(TO_TIMESTAMP\(/, 'explicit temporal expression is not converted twice';
        like $converted->sql, qr/TO_TIMESTAMP\(s0\.epoch\) AT TIME ZONE /,
            'explicit temporal expression retains timezone rendering';
        my $numeric = $engine->compile($engine->query->select('epoch'));
        like $numeric->sql, qr/TO_TIMESTAMP.*AT TIME ZONE/, 'omitted zone uses sampled UTC conversion';
    };
}

sub live_cases {
    my ($name, $dbh) = @_;
    $dbh->do(q{SET TIME ZONE 'Pacific/Honolulu'});
    $dbh->do('CREATE TEMP TABLE selecto_epoch_timezone_fixture (id BIGINT, instant TIMESTAMPTZ, epoch DECIMAL(24,6), active BOOLEAN)');
    $dbh->do(q{INSERT INTO selecto_epoch_timezone_fixture(id,epoch,active) VALUES
        (1,-0.000001,true),(2,1710055800,true),(3,1730611800,true),
        (4,1730615400,true),(5,NULL,true),(6,1710055800,false)});
    $dbh->do('UPDATE selecto_epoch_timezone_fixture SET instant=TO_TIMESTAMP(epoch)');
    my $engine = Selecto::Engine->new(domain => temporal_domain(), adapter => Selecto->adapter($name => (temporary_relations => 1,dbh => $dbh)));
    my $handler = Selecto::API::EngineHandler->new;
    my $request = {select => ['instant','epoch'], order_by => [{field => 'id'}], timezone => 'America/New_York'};
    my @expected = ('1969-12-31T18:59:59.999999','2024-03-10T03:30:00',
        '2024-11-03T01:30:00','2024-11-03T01:30:00',undef);
    my $result = $handler->query($engine, $request);
    is_deeply $result->{columns}, [qw(id instant epoch)], 'required identity and both temporal names remain stable';
    is_deeply $result->{rows}, [map {[$_+1,$expected[$_],$expected[$_]]} 0..$#expected],
        'raw epoch selection matches stored instants across negative microseconds, DST gap/fold and NULL';
    my $filtered = $handler->query($engine, {%$request, filters => [{field => 'epoch', op => 'between',
        value => '2024-11-03T01:00:00', end => '2024-11-03T02:00:00'}]});
    is_deeply [map {$_->[0]} @{$filtered->{rows}}], [4], 'epoch local bounds resolve to one instant (standard-time fold occurrence)';
    my $objects = $handler->query($engine, {%$request, row_format => 'objects', select => [
        {field => 'epoch', alias => 'local_epoch'}, {field => 'instant', alias => 'local_instant'}]});
    is_deeply $objects->{rows}, [map {{id=>$_+1,local_epoch=>$expected[$_],local_instant=>$expected[$_]}} 0..$#expected],
        'aliased object rows retain timezone results and hidden scope';
    my $no_zone = $handler->query($engine, {select => ['epoch'], order_by => [{field => 'id'}]});
    is_deeply $no_zone->{rows}, $handler->query($engine, {select => ['epoch'],
        timezone => 'Pacific/Honolulu', order_by => [{field => 'id'}]})->{rows},
        'omitting timezone equals the session zone';
    for my $zone ('UTC', 'America/New_York', 'Asia/Kathmandu', 'Australia/Lord_Howe') {
        for my $format (@{Selecto::DateFormat->choices}) {
            my $formatted = $handler->query($engine, {select => [
                {field => 'instant', format => $format->{id}, alias => 'instant_format'},
                {field => 'epoch', format => $format->{id}, alias => 'epoch_format'}],
                timezone => $zone, order_by => [{field => 'id'}]});
            is_deeply [map {$_->[2]} @{$formatted->{rows}}], [map {$_->[1]} @{$formatted->{rows}}],
                "$format->{id} in $zone preserves equivalent stored instants";
        }
    }
    is_deeply $handler->query($engine, {%$request, limit => 0})->{rows}, [], 'zero page stays empty';
}

subtest 'PostgreSQL live epoch timezone' => sub {
    my $database = $ENV{SELECTO_PERL_TEST_POSTGRES_URL};
    plan skip_all => 'disposable API PostgreSQL database is not configured' unless defined $database && length $database;
    plan skip_all => 'DBD::Pg is not installed' unless eval {require DBI; require DBD::Pg; 1};
    my $dbh = DBI->connect(TestPostgreSQL->connection,{RaiseError=>1,PrintError=>0,AutoCommit=>1});
    live_cases('postgresql',$dbh);
    $dbh->disconnect;
};
subtest 'DuckDB live epoch timezone' => sub {
    plan skip_all => 'DBD::DuckDB is not installed' unless eval {require DBI; require DBD::DuckDB; 1};
    my $dbh = DBI->connect('dbi:DuckDB:dbname=:memory:',undef,undef,{RaiseError=>1,PrintError=>0,AutoCommit=>1});
    live_cases('duckdb',$dbh);
    $dbh->disconnect;
};
done_testing;
