use 5.034;
use strict;
use warnings;
use Test::More;
use DBI;
use Mojo::URL;
use JSON::PP;
use Selecto;
use Selecto::API::Explorer;
use Selecto::API::EngineHandler;
use Selecto::API::Spa;
{
    package Round2PG;
    use Mojo::Base 'Selecto::PostgreSQL';
    sub _sample_read_clock {
        my $self = shift;
        ++$self->{samples};
        $self->{sample_tx} = $self->dbh->selectrow_array('SELECT txid_current()');
        return $self->SUPER::_sample_read_clock(@_);
    }
}
sub domain {
    return Selecto::Domain->parse({
        schema_version => 3,
        name => 'Clock_records',
        label => 'Clock records',
        source => {
            source_table => 'r2_events',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id instant)],
            columns => {
                id => {
                    type => 'integer',
                },
                instant => {
                    type => 'utc_datetime',
                },
            },
            associations => {
                children => {
                    to => 'children',
                    on => { id => 'event_id' },
                    join => 'left',
                    cardinality => 'many',
                },
            },
        },
        schemas => {
            children => {
                source_table => 'r2_children',
                rows => 'shared',
                primary_key => 'id',
                field_order => [qw(id event_id instant)],
                columns => {
                    id => {
                        type => 'integer',
                    },
                    event_id => {
                        type => 'integer',
                    },
                    instant => {
                        type => 'utc_datetime',
                    },
                },
            },
        },
    });
}
sub post {
    my ($e, $query, %options) = @_;
    my $host = Selecto::API::Explorer->new(base_path => '/r2', id => 'r2', publication => 'r2', clock => '2026-03-15T03:30:00Z', %options);
    my $r = $host->request($e, {method => 'POST', path => '/r2/explorer-query', content_type => 'application/json',
        body => {format => 'selecto.explorer-query', format_version => 1, query => $query}});
    is $r->{status}, 200, 'Explorer succeeds' or diag $r->{body};
    return JSON::PP->new->decode($r->{body});
}
subtest 'SQLite compares equivalent instants in UTC' => sub {
    my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0});
    $dbh->do('CREATE TABLE r2_events (id INTEGER, instant TEXT)');
    $dbh->do(q{INSERT INTO r2_events VALUES (1, '2026-03-15T01:00:00+02:00'), (2, '2026-03-14T23:00:00Z')});
    my $e = Selecto::Engine->new(domain => domain(), adapter => Selecto->adapter(sqlite => dbh => $dbh));
    my $r = Selecto::API::EngineHandler->new(today => '2026-03-14')->query($e,
        {select => ['id'], timezone => 'UTC', order_by => [{field => 'id'}], filters => [{field => 'instant', op => 'date_shortcut', value => 'today'}]});
    is_deeply $r->{rows}, [[1], [2]], 'both representations match UTC today';
    $dbh->do('CREATE TABLE epoch_events (stamp REAL)');
    $dbh->do('INSERT INTO epoch_events VALUES (0)');
    my $epoch_domain = Selecto::Domain->parse({
        schema_version => 3,
        name => 'Epoch_events',
        label => 'Epoch events',
        source => {
            source_table => 'epoch_events',
            rows => 'shared',
            primary_key => 'stamp',
            field_order => ['stamp'],
            columns => {
                stamp => {
                    type => 'epoch_datetime',
                },
            },
        },
    });
    my $epoch_engine = Selecto::Engine->new(domain => $epoch_domain, adapter => $e->adapter);
    my $epoch = $epoch_engine->all($epoch_engine->query->select(Selecto::Expression->datetime_format('stamp', 'iso8601')));
    is $epoch->{rows}[0][0], '1970-01-01T00:00:00Z', 'UTC formatting retains numeric epoch conversion';

};
subtest 'DST midnight gaps and folds use calendar dates' => sub {
    for my $case (['America/Havana', '2026-03-08', '2026-03-07'], ['America/Santiago', '2026-09-06', '2026-09-05'], ['America/Havana', '2026-11-01', '2026-10-31']) {
        my ($zone, $day, $previous) = @$case;
        is(Selecto::AsOf->resolve('yesterday', $zone, $day), $previous, "$zone $day yesterday");
        my $start = eval { Selecto::AsOf->timestamp($day, $zone) };
        ok defined($start), "$zone $day has a start" or diag $@;
        is(Selecto::AsOf->date($start =~ s/ /T/r, $zone), $day, 'start retains calendar date') if defined $start;
    }
};
subtest 'fold day starts at its first occurrence' => sub {
    is(Selecto::DateShortcut->day_start_instant('2026-11-01', 'America/Havana'),
        '2026-11-01T04:00:00Z', 'midnight fold includes the earlier midnight');
};
subtest 'PostgreSQL instant identity and native context transaction' => sub {
    plan skip_all => 'SELECTO_PERL_TEST_POSTGRES_URL not configured' unless $ENV{SELECTO_PERL_TEST_POSTGRES_URL};
    my $u = Mojo::URL->new($ENV{SELECTO_PERL_TEST_POSTGRES_URL});
    my $dbh = DBI->connect('dbi:Pg:dbname=' . substr($u->path, 1) . ';host=' . $u->host . ';port=' . $u->port,
        $u->username, $u->password, {RaiseError => 1, PrintError => 0, pg_enable_utf8 => 1});
    $dbh->do(q{SET TIME ZONE 'America/Los_Angeles'});
    $dbh->do('CREATE TEMP TABLE r2_events (id INTEGER, instant TIMESTAMPTZ)');
    $dbh->do('CREATE TEMP TABLE r2_children (id INTEGER, event_id INTEGER, instant TIMESTAMPTZ)');
    $dbh->do(q{INSERT INTO r2_events VALUES (1, '2026-11-01T08:30:00Z'), (2, '2026-11-01T09:30:00Z')});
    $dbh->do('INSERT INTO r2_children SELECT id, id, instant FROM r2_events');
    my $role = 'as_of_dbclock_perl_r2_' . $$;
    $dbh->do("CREATE ROLE $role");
    $dbh->do("GRANT SELECT ON r2_events, r2_children TO $role");
    my $a = Round2PG->new(dbh => $dbh, allowed_roles => [$role], allowed_settings => ['TimeZone']);
    my $e = Selecto::Engine->new(domain => domain(), adapter => $a);
    my $r = post($e, {select => ['instant', ['children.instant']], order_by => [{field => 'id'}]});
    is_deeply $r->{data}{rows}, [['2026-11-01T08:30:00Z', [['2026-11-01T08:30:00Z']]], ['2026-11-01T09:30:00Z', [['2026-11-01T09:30:00Z']]]],
        'fold occurrences preserve parent and child instant identity';
    my $groups = post($e, {select => ['instant', {aggregate => 'count', alias => 'n'}], group_by => ['instant']});
    is_deeply $groups->{data}{rows}, [['2026-11-01T08:30:00Z', 1], ['2026-11-01T09:30:00Z', 1]], 'plain instant groups preserve both fold occurrences';
    $dbh->do(q{UPDATE r2_events SET instant = CASE id WHEN 1 THEN '2026-11-01T04:30:00Z'::timestamptz ELSE '2026-11-01T05:30:00Z'::timestamptz END});
    my $fold_day = post($e, {select => ['id'], as_of => '2026-11-01', timezone => 'America/Havana',
        order_by => [{field => 'id'}], filters => [{field => 'instant', op => 'date_shortcut', value => 'today'}]});
    is_deeply $fold_day->{data}{rows}, [[1], [2]], 'today includes both occurrences of folded midnight';
    $dbh->do(q{UPDATE r2_events SET instant = '2026-03-15T03:30:00Z'});
    $dbh->do(q{UPDATE r2_children SET instant = '2026-03-15T03:30:00Z'});
    $r = post($e, {select => ['instant', ['children.instant']], order_by => [{field => 'id'}]});
    is_deeply $r->{data}{rows}[0], ['2026-03-15T03:30:00Z', [['2026-03-15T03:30:00Z']]], 'nested values retain the same instant';
    post($e, {select => ['id']}, supports => {as_of => 0});
    $dbh->do('CREATE TEMP VIEW r2_tx AS SELECT txid_current() AS id');
    my $tx_domain = Selecto::Domain->parse({
        schema_version => 3,
        name => 'Clock_transaction',
        label => 'Clock transaction',
        source => {
            source_table => 'r2_tx',
            rows => 'shared',
            primary_key => 'id',
            field_order => ['id'],
            columns => {
                id => {
                    type => 'integer',
                },
            },
        },
    });
    my $tx_e = Selecto::Engine->new(domain => $tx_domain, adapter => $a);
     $dbh->do("GRANT SELECT ON r2_tx TO $role");
    my %ctx = (role => $role, settings => {TimeZone => 'Asia/Tokyo'});
    my $rows = $tx_e->all($tx_e->query->select('id'), db_context => \%ctx)->{rows};
    is "$rows->[0][0]", "$a->{sample_tx}", 'native sample and read share transaction';
    $a->with_db_context(\%ctx, sub {
        my $h = Selecto::API::EngineHandler->new;
        my $answer = $h->query($tx_e, {select => ['id']});
        is "$answer->{rows}[0][0]", "$a->{sample_tx}", 'handler sample and read share transaction';
        my $answer2 = post($tx_e, {select => ['id']});
        is "$answer2->{data}{rows}[0][0]", "$a->{sample_tx}", 'Explorer sample and read share transaction';
    });
    $a->{samples} = 0;
    my $spa = Selecto::API::Spa->new(today => '2026-03-15T03:30:00Z', domains => [{engine => $tx_e,
        descriptor => {schema => 'selecto.spa.domain-descriptor/v1', id => 'clock',
            fields => [{id => 'source.id', label => 'Id', type => 'integer', selectable => JSON::PP::true}]}}]);
    my $spa_result = $spa->query({schema => 'selecto.spa.query-request/v1', domainId => 'clock', view => 'detail',
        state => {selected => ['source.id']}, page => {number => 1, size => 1}});
    is $a->{samples}, 1, 'legacy SPA rows and count share one zone/date sample';
    is "$spa_result->{rows}[0]{'source.id'}", "$a->{sample_tx}", 'legacy SPA sample and read share transaction';
    my $buffered = $tx_e->stream($tx_e->query->select('id'), db_context => \%ctx);
    my $buffered_row = $buffered->next;
    is "$buffered_row->[0]", "$a->{sample_tx}", 'buffered stream is executed in the sampled context transaction';
    $buffered->close;
    my $stream = $tx_e->stream($tx_e->query->select('id'), db_context => \%ctx, bounded => 1);
    my $row = $stream->next;
    is "$row->[0]", "$a->{sample_tx}", 'bounded cursor and sample share transaction';
    $stream->close;
    is $dbh->selectrow_array(q{SELECT current_setting('TimeZone')}), 'America/Los_Angeles', 'stream restores context on close';
    $dbh->do('DROP VIEW r2_tx');
    $dbh->do('DROP TABLE r2_children, r2_events');
    $dbh->do("DROP ROLE $role");
};
done_testing;
