use 5.034;
use strict;
use warnings;
use Test::More;
use DBI;
use JSON::PP ();
use lib 't/lib';
use TestPostgreSQL;
use Selecto;
use Selecto::API::Explorer;

sub engine {
    my ($adapter) = @_;
    return Selecto::Engine->new(adapter => $adapter,
        domain => Selecto::Domain->new(
    name => 'Clock_regression',
    label => 'Clock regression',
    table => 'clock_regress',
    rows => 'shared',
    primary_key => 'id',
    fields => {id => 'integer', instant => 'utc_datetime'},
));
}
sub explorer {
    return Selecto::API::Explorer->new(id => 'clock-regress', publication => 'clock-regress-v1',
        clock => '2026-03-15T03:30:00Z', count_exact => 1, @_);
}

subtest 'UTC SQLite clock never samples SQL or rewrites stored instants' => sub {
    my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0});
    $dbh->do('CREATE TABLE clock_regress(id INTEGER, instant TEXT)');
    my $instant = '2026-01-02 03:04:05.123456+07';
    $dbh->do('INSERT INTO clock_regress VALUES(1, ?)', undef, $instant);
    my $e = engine(Selecto->adapter(sqlite => dbh => $dbh));
    no warnings 'redefine';
    local *Selecto::SQLite::_sample_read_clock = sub { die 'SQLite must not sample a connection clock' };
    local *Selecto::AsOf::_now = sub { '2026-01-02T00:30:00Z' };
    is_deeply $e->adapter->read_clock, {timezone => 'UTC', today => '2026-01-02'},
        'UTC-only default uses one host instant without SQL';
    is_deeply $e->adapter->execute_query($e->compile($e->query->select('instant'), driver_values => 1))->{rows}, [[$instant]],
        'plain instant preserves offset and microseconds for typed consumers';
    my $prepared = explorer()->prepare($e, {format => 'selecto.explorer-query', format_version => 1,
        query => {select => ['id']}});
    is $prepared->{normalized_request}{query}{timezone}, 'UTC',
        'UTC-only admission retains its known effective zone';
    $dbh->disconnect;
};

subtest 'host token declarations validate and narrow admission' => sub {
    my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0});
    $dbh->do('CREATE TABLE clock_regress(id INTEGER, instant TEXT)');
    my $e = engine(Selecto->adapter(sqlite => dbh => $dbh));
    for my $bad ('yesterday', ['tomorrow'], ['yesterday', 'yesterday'], [undef]) {
        ok !eval { explorer(supports => {as_of_tokens => $bad}); 1 },
            'malformed or unknown token declaration refuses';
    }
    my $x = explorer(supports => {as_of_tokens => ['yesterday']});
    is_deeply $x->features($e)->{supports}{as_of_tokens}, ['yesterday'], 'host narrows advertised tokens';
    is_deeply $x->_as_of_schema($x->features($e)->{supports})->{anyOf}[1]{enum},
        ['yesterday'], 'OpenAPI advertises the same narrowed token set';
    my $r = $x->request($e, {method => 'POST', path => $x->base_path . '/explorer-query',
        content_type => 'application/json', body => {format => 'selecto.explorer-query', format_version => 1,
            query => {select => ['id'], as_of => 'end_of_last_month'}}});
    is $r->{status}, 422, 'unadvertised token is invalid_query under spec 4.10.0';
    is(JSON::PP->new->decode($r->{body})->{error}{code}, 'invalid_query', 'stable token refusal');
    $dbh->disconnect;
};

subtest 'plain PostgreSQL instants retain their native type and precision' => sub {
    plan skip_all => 'SELECTO_PERL_TEST_POSTGRES_URL is not configured' unless TestPostgreSQL->configured;
    my $dbh = TestPostgreSQL->connect;
    $dbh->do('CREATE TEMP TABLE clock_regress(id INTEGER, instant TIMESTAMPTZ)');
    $dbh->do(q{INSERT INTO clock_regress VALUES(1, '2026-01-02 03:04:05.123456+07')});
    my $e = engine(Selecto->adapter(postgresql => dbh => $dbh, temporary_relations => 1));
    for my $zone ('UTC', 'Pacific/Honolulu', 'America/Los_Angeles') {
        $dbh->selectrow_array(q{SELECT set_config('TimeZone', ?, false)}, undef, $zone);
        my $native = $dbh->selectrow_array('SELECT instant FROM clock_regress');
        my $query = $e->query->select('instant');
        my $localized = $e->compile($query->use_timezone($zone));
        unlike $e->compile($query->use_timezone($zone), driver_values => 1)->sql,
            qr/AT TIME ZONE/, 'driver projection stays typed after warming localized compilation';
        is $e->compile($query->use_timezone($zone))->sql, $localized->sql,
            'driver compilation does not change a later localized cache entry';
        is_deeply $e->adapter->execute_query($e->compile($e->query->select('instant'), driver_values => 1))->{rows}, [[$native]],
            "$zone plain selection equals the typed driver value";
        is_deeply $e->adapter->execute_query($e->compile($e->query->select('instant')->group_by('instant'), driver_values => 1))->{rows}, [[$native]],
            "$zone plain group retains the same instant type";
    }
    $dbh->disconnect;
};

subtest 'Explorer admission defers its clock until the contextual read' => sub {
    plan skip_all => 'SELECTO_PERL_TEST_POSTGRES_URL is not configured' unless TestPostgreSQL->configured;
    my $dbh = TestPostgreSQL->connect;
    $dbh->do('CREATE TEMP TABLE clock_regress AS SELECT txid_current() AS id, CURRENT_TIMESTAMP AS instant');
    my $role = 'clock_regress_reader_' . $$;
    $dbh->do("CREATE ROLE $role");
    $dbh->do("GRANT SELECT ON clock_regress TO $role");
    my $e = engine(Selecto->adapter(postgresql => dbh => $dbh, temporary_relations => 1,
        db_context => 'required', allowed_roles => [$role], allowed_settings => ['TimeZone']));
    my $x = explorer(clock => '2026-03-15T03:30:00Z');
    my @samples;
    no warnings 'redefine';
    my $sample = Selecto::PostgreSQL->can('_sample_read_clock');
    local *Selecto::PostgreSQL::_sample_read_clock = sub {
        push @samples, [$_[0]->dbh->selectrow_array(q{SELECT current_user, current_setting('TimeZone'), txid_current()})];
        return $sample->(@_);
    };
    my $p = $x->prepare($e, {format => 'selecto.explorer-query', format_version => 1,
        query => {select => ['id'], count => 'exact'}});
    is scalar(@samples), 0, 'prepare admits without a context or a database sample';
    ok !exists($p->{normalized_request}{query}{timezone}),
        'admission preserves an unresolved connection zone instead of fabricating UTC';
    my ($response, $transaction);
    $e->transaction(sub {
        $transaction = $dbh->selectrow_array('SELECT txid_current()');
        $response = $x->execute_prepared($p);
    }, db_context => {role => $role, settings => {TimeZone => 'Asia/Tokyo'}});
    is scalar(@samples), 1, 'detail and exact count reuse one sample';
    is_deeply $samples[0], [$role, 'Asia/Tokyo', $transaction], 'sample follows context in the executing transaction';
    is(JSON::PP->new->decode($response->{body})->{meta}{timezone}, 'Asia/Tokyo', 'response reports contextual zone');
    $dbh->do('DROP TABLE clock_regress');
    $dbh->do("DROP ROLE $role");
    $dbh->disconnect;
};

done_testing;
