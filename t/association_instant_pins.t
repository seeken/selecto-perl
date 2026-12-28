use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Selecto;
use Selecto::Domain;
use Selecto::DuckDB;
use Selecto::Engine;
use Selecto::Expression;
use Selecto::PostgreSQL;
use Selecto::Query;
use Selecto::SQLite;

# A time in the fixed "where" of an association is the instant that it names,
# as in a filter of the query. Without a zone or an offset it is bound as is.
my $E = 'Selecto::Expression';
my $WITH_OFFSET = '2026-06-10T12:00:00-06:00';    # 18:00 UTC

sub domain {
    my ($field, $value, %through) = @_;
    my $events = {
        source_table => 'pin_events',
        rows => 'shared',
        primary_key => 'id',
        field_order => [qw(id owner_id naive aware)],
        columns => {
            id => {
                type => 'integer',
            },
            owner_id => {
                type => 'integer',
            },
            naive => {
                type => 'utc_datetime',
                storage => 'naive_utc',
            },
            aware => {
                type => 'utc_datetime',
            },
        },
    };
    my %event = (
        to    => 'events',
        on    => { id => 'owner_id' },
        where => [ [ 'eq', $field, $value ] ],
        %through,
    );
    return Selecto::Domain->parse({
        schema_version => 3,
        name => 'Pins',
        source => {
            source_table => 'pin_owners',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id has_event)],
            columns => {
                id => {
                    type => 'integer',
                },
                has_event => {
                    type => 'boolean',
                    computed => { kind => 'predicate', expression => [ 'exists', 'events' ] },
                },
            },
            associations => {
                event => {
                    %event,
                    join => 'left',
                    cardinality => 'one',
                },
                events => {
                    %event,
                    join => 'left',
                    cardinality => 'many',
                },
            },
        },
        schemas => {
            events => $events,
        },
    });
}

sub answers {
    my ($adapter, $field, $value) = @_;
    my $engine = Selecto::Engine->new(domain => domain($field, $value), adapter => $adapter);
    my $query = Selecto::Query->new->order_by($E->field('id'));
    my %query = (
        join => $query->select($E->field('id'), $E->field('event.id')),
        exists => $query->select($E->field('id'), $E->field('has_event')),
        collection => $query->select($E->field('id'), $E->related_collection('events', ['id'])),
    );
    return {map {
        my $result = eval { $engine->execute($query{$_}) };
        my $row = $result ? $result->{rows}[0] : undef;
        my $cell = $row ? $row->[1] : ref($@) ? $@->code : "$@";
        $cell = join ',', map { ref($_) ? $_->{id} : $_ } @$cell if ref($cell) eq 'ARRAY';
        ($_ => $cell);
    } keys %query};
}

my %event_of = (18 => 2, 12 => 1);
sub check {
    my ($name, $adapter, $hour, $field, $value) = @_;
    my $id = $event_of{$hour};
    my $got = answers($adapter, $field, $value);
    is $got->{join}, $id, "$name, $field: joined";
    ok $got->{exists}, "$name, $field: exists" or diag explain $got->{exists};
    like $got->{collection}, qr/\A(?:\[\{"id"\s*:\s*)?$id(?:\}\])?\z/, "$name, $field: collection";
}

subtest 'SQLite' => sub {
    my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    $dbh->do('CREATE TABLE pin_owners (id INTEGER PRIMARY KEY)');
    $dbh->do('INSERT INTO pin_owners VALUES (1)');
    $dbh->do('CREATE TABLE pin_events (id INTEGER, owner_id INTEGER, naive TEXT, aware TEXT)');
    $dbh->do(qq{INSERT INTO pin_events VALUES ($event_of{$_}, 1, '2026-06-10 $_:00:00', '2026-06-10T$_:00:00Z')}) for 12, 18;
    my $adapter = Selecto::SQLite->new(dbh => $dbh);
    check('offset', $adapter, 18, $_, $WITH_OFFSET) for qw(naive aware);
    check('Z as stored (naive_utc)', $adapter, 12, 'naive', '2026-06-10T12:00:00Z');
    check('Z as stored', $adapter, 12, 'aware', '2026-06-10T12:00:00Z');
    ok(!eval { domain('naive', '2026-06-10 12:00:00'); 1 },
        'Domain v3 refuses bare wall-clock timestamp on utc_datetime column');
    my $found = Selecto::Engine->new(domain => domain('naive', $WITH_OFFSET), adapter => $adapter)
        ->execute(Selecto::Query->new->select($E->field('event.id')));
    is_deeply $found->{rows}, [[2]], 'compiled again';
};

subtest 'PostgreSQL' => sub {
    my $url = $ENV{SELECTO_PERL_TEST_POSTGRES_URL};
    plan skip_all => 'no PostgreSQL test database'
        unless defined($url) && $url ne '' && eval { require DBD::Pg; require Selecto::Certification; 1 };
    my $dbh = DBI->connect(Selecto::Certification::_connection_parts($url, 'postgresql'),
        {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    $dbh->do('CREATE TEMP TABLE pin_owners (id integer PRIMARY KEY)');
    $dbh->do('INSERT INTO pin_owners VALUES (1)');
    $dbh->do('CREATE TEMP TABLE pin_events (id integer, owner_id integer, naive timestamp, aware timestamptz)');
    $dbh->do(qq{INSERT INTO pin_events VALUES ($event_of{$_}, 1, '2026-06-10 $_:00:00', '2026-06-10 $_:00:00+00')}) for 12, 18;
    for my $zone ('UTC', 'America/Denver') {
        $dbh->do("SET TIME ZONE '$zone'");
        my $adapter = Selecto::PostgreSQL->new(dbh => $dbh);
        check("offset, session $zone", $adapter, 18, $_, $WITH_OFFSET) for qw(naive aware);
        check("Z, session $zone", $adapter, 12, 'naive', '2026-06-10T12:00:00Z');
    }
    check('Z, session time', Selecto::PostgreSQL->new(dbh => $dbh), 12, 'aware', '2026-06-10T12:00:00Z');
};

subtest 'DuckDB' => sub {
    plan skip_all => 'DBD::DuckDB is not installed' unless eval { require DBD::DuckDB; 1 };
    my $dbh = DBI->connect('dbi:DuckDB:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    $dbh->do('CREATE TABLE pin_owners (id INTEGER)');
    $dbh->do('INSERT INTO pin_owners VALUES (1)');
    $dbh->do('CREATE TABLE pin_events (id INTEGER, owner_id INTEGER, naive TIMESTAMP, aware TIMESTAMPTZ)');
    $dbh->do(qq{INSERT INTO pin_events VALUES ($event_of{$_}, 1, '2026-06-10 $_:00:00', '2026-06-10 $_:00:00+00')}) for 12, 18;
    check('offset', Selecto::DuckDB->new(dbh => $dbh), 18, $_, $WITH_OFFSET) for qw(naive aware);
};

done_testing;
