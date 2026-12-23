use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use JSON::PP ();
use Selecto;
use Selecto::Domain;
use Selecto::Engine;
use Selecto::Expression;
use Selecto::PostgreSQL;
use Selecto::Query;
use Selecto::SQLite;
use Selecto::Write;

# Two times within one second are two times: SQLite compares, orders and shows
# them as PostgreSQL does, whatever form the text of the column has.
my $E = 'Selecto::Expression';
my $YES = JSON::PP::true;
my $domain = Selecto::Domain->parse({schema_version => 1, name => 'Ticks', schemas => {}, joins => {},
    source => {source_table => 'selecto_ticks', primary_key => 'id', fields => [qw(id at other ep val)],
        columns => {id => {type => 'integer'}, at => {type => 'utc_datetime'},
            other => {type => 'utc_datetime', storage => 'naive_utc'}, ep => {type => 'epoch_datetime'},
            val => {type => 'integer'}},
        associations => {}},
    writes => {operations => {update => {enabled => $YES}}, fields => {val => {updatable => $YES}}}});

# id => [seconds after 12:00:00, the forms of its text on SQLite]
my @ROWS = (
    [1, '11:59:59.999999', '2026-06-10 11:59:59.999999'],
    [2, '12:00:00',        '2026-06-10 12:00:00'],
    [3, '12:00:00',        '2026-06-10T12:00:00.000Z'],
    [4, '12:00:00.000001', '2026-06-10T12:00:00.000001Z'],
    [5, '12:00:00.25',     '2026-06-10T14:00:00.250+02:00'],
    [6, '12:00:00.25',     '2026-06-10 12:00:00.25'],
    [7, '12:00:00.9996',   '2026-06-10 06:00:00.9996-06:00'],
    [8, '12:00:01',        '2026-06-10T12:00:01Z'],
    [9, undef,             undef],
);

my %backends = (sqlite => sub {
    my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    $dbh->do('CREATE TABLE selecto_ticks (id INTEGER PRIMARY KEY, at TEXT, other TEXT, ep NUMERIC, val INTEGER)');
    $dbh->do('CREATE INDEX selecto_ticks_at ON selecto_ticks (DATETIME(at))');
    for my $row (@ROWS) {
        my $epoch = !defined($row->[1]) ? undef : $row->[0] == 1 ? '1781092799.999999'
            : '178109280' . $row->[1] =~ s/\A12:00:0//r;
        $dbh->do('INSERT INTO selecto_ticks VALUES (?, ?, ?, ?, 0)', undef, $row->[0], $row->[2],
            defined($row->[1]) ? "2026-06-10 $row->[1]" : undef, $epoch);
    }
    return Selecto::SQLite->new(dbh => $dbh);
});
my $url = $ENV{SELECTO_PERL_TEST_POSTGRES_URL};
$backends{postgresql} = sub {
    my $dbh = DBI->connect(Selecto::Certification::_connection_parts($url, 'postgresql'),
        {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    $dbh->do(q{SET TIME ZONE 'UTC'});
    $dbh->do('CREATE TEMP TABLE selecto_ticks (id integer PRIMARY KEY, at timestamptz, other timestamp, ep numeric, val integer)');
    $dbh->do('INSERT INTO selecto_ticks VALUES (?, ?, ?, EXTRACT(EPOCH FROM CAST(? AS timestamptz)), 0)', undef, $_->[0],
        (defined($_->[1]) ? "2026-06-10 $_->[1]+00" : undef), (defined($_->[1]) ? "2026-06-10 $_->[1]" : undef),
        (defined($_->[1]) ? "2026-06-10 $_->[1]+00" : undef)) for @ROWS;
    return Selecto::PostgreSQL->new(dbh => $dbh);
} if defined($url) && $url ne '' && eval { require DBD::Pg; require Selecto::Certification; 1 };

my $noon = '2026-06-10T12:00:00Z';
my $quarter = '2026-06-10T14:00:00.25+02:00';
my @FILTERS = (
    ['eq a second'        => $E->eq('at', $noon), '2,3'],
    ['eq a fraction'      => $E->eq('at', $quarter), '5,6'],
    ['ne'                 => $E->ne('at', $quarter), '1,2,3,4,7,8'],
    ['gt a second'        => $E->gt('at', $noon), '4,5,6,7,8'],
    ['gt a fraction'      => $E->gt('at', $quarter), '7,8'],
    ['gte a fraction'     => $E->gte('at', $quarter), '5,6,7,8'],
    ['lt a fraction'      => $E->lt('at', $quarter), '1,2,3,4'],
    ['lt close to a second' => $E->lt('at', '2026-06-10T12:00:00.9999Z'), '1,2,3,4,5,6,7'],
    ['lte a second'       => $E->lte('at', $noon), '1,2,3'],
    ['between'            => $E->between('at', '2026-06-10T12:00:00.000001Z', $quarter), '4,5,6'],
    ['in'                 => $E->in('at', [$noon, $quarter]), '2,3,5,6'],
    ['not in'             => $E->not($E->in('at', [$noon, $quarter])), '1,4,7,8'],
    ['a pair of columns'  => $E->eq($E->field('at'), $E->field('other')), '1,2,3,4,5,6,7,8'],
    ['a coalesce'         => $E->gt($E->coalesce($E->field('at'), $E->field('other')), $noon), '4,5,6,7,8'],
    ['with an epoch'      => $E->gte($E->field('ep'), $E->field('other')), '1,2,3,4,5,6,7,8'],
);

for my $name (sort keys %backends) {
    subtest $name => sub {
        my $engine = Selecto::Engine->new(domain => $domain, adapter => $backends{$name}->());
        my $query = $engine->query->select('id')->order_by('id');
        my $ids = sub { join ',', map { $_->[0] } @{ $engine->execute($_[0])->{rows} } };
        for my $filter (@FILTERS) {
            is $ids->($query->where($filter->[1])), $filter->[2], "$filter->[0], $_ time" for qw(first second);
        }
        is $ids->($engine->query->select('id')->where($E->not_null('at'))->order_by($E->field('at'), 'desc')->order_by('id')),
            '8,7,5,6,4,2,3,1', 'order';
        is scalar(@{ $engine->execute($engine->query->select($E->field('at'), $E->count)->group_by($E->field('at')))->{rows} }),
            7, 'groups';

        # A time that is shown finds its row again.
        my $shown = $engine->execute($engine->query->select('at')->where($E->eq('id', 5)))->{rows}[0][0];
        like $shown, qr/\A2026-06-10 12:00:00\.25(?:\+00)?\z/, 'shown';
        is $ids->($query->where($E->eq('at', $shown))), '5,6', 'and found';

        my $update = $engine->execute_write(Selecto::Write::Command->new(operation => 'update', relation => 'selecto_ticks',
            assignments => {val => 1}, predicate => $E->gt('at', $quarter), expected_count => 2));
        is $update->affected_rows, 2, 'a write selects the rows of the query';
        is $ids->($query->where($E->eq('val', 1))), '7,8', 'and only them';
    };
}

subtest 'an index on DATETIME(column)' => sub {
    my $adapter = $backends{sqlite}->();
    my $query = Selecto::Query->new->select($E->field('id'));
    for my $filter (grep { $_->[0] =~ /\A(?:eq|gt|gte|lt|lte|between|in)\b/ } @FILTERS) {
        my $statement = $adapter->compile($domain, $query->where($filter->[1]));
        my $plan = $adapter->dbh->selectall_arrayref('EXPLAIN QUERY PLAN ' . $statement->sql, undef, @{ $statement->params });
        like join(' ', map { $_->[3] } @$plan), qr/SEARCH s0 USING INDEX selecto_ticks_at/, $filter->[0];
    }
};

done_testing;
