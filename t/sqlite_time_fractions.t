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
my $domain = Selecto::Domain->parse({
    schema_version => 3,
    name => 'Ticks',
    source => {
        source_table => 'selecto_ticks',
        rows => 'shared',
        primary_key => 'id',
        field_order => [qw(id at other ep val)],
        columns => {
            id => {
                type => 'integer',
            },
            at => {
                type => 'utc_datetime',
            },
            other => {
                type => 'utc_datetime',
                storage => 'naive_utc',
            },
            ep => {
                type => 'epoch_datetime',
            },
            val => {
                type => 'integer',
                write => ['insert', 'update'],
            },
        },
    },
    writes => {
        update => {
            bulk => $YES,
        },
    },
});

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

# SQLite before 3.49.0 reads a time from half a thousandth below a second on as
# the next second or, without an offset and just before midnight, as the same
# time of the next day. No read shows that, nor an index with such times in it.
subtest 'SQLite: just below a second' => sub {
    # [the text, its instant to the second]
    my @near = map { [$_->[0], $_->[1] // $_->[0]] }
        ['2026-12-30 23:59:59'], ['2026-12-31 00:00:00'], ['2026-12-31 23:59:59'],
        ['2026-12-31 23:59:59.9994', '2026-12-31 23:59:59'], ['2026-12-31 23:59:59.9995', '2026-12-31 23:59:59'],
        ['2026-12-31 23:59:59.9999', '2026-12-31 23:59:59'], ['2026-12-31T23:59:59.999999Z', '2026-12-31 23:59:59'],
        ['2026-12-31T17:59:59.9999-06:00', '2026-12-31 23:59:59'], ['2027-01-01 01:59:59.9999+02:00', '2026-12-31 23:59:59'],
        ['2027-01-01 00:00:00'], ['2027-01-01T00:00:00.000Z', '2027-01-01 00:00:00'], ['2027-01-01 23:59:59'],
        ['2026-06-10 06:00:00.9996-06:00', '2026-06-10 12:00:00'], ['2026-06-10 12:00:00.9996', '2026-06-10 12:00:00'],
        ['2026-06-10 12:00:01'], ['9999-12-31 23:59:59'], ['9999-12-31 23:59:59.999999', '9999-12-31 23:59:59'];
    my $near = Selecto::Domain->parse({
        schema_version => 3,
        name => 'Near',
        source => {
            source_table => 'selecto_near',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id at day val days)],
            columns => {
                id => {
                    type => 'integer',
                },
                at => {
                    type => 'utc_datetime',
                },
                day => {
                    type => 'date',
                },
                val => {
                    type => 'integer',
                    write => ['insert', 'update'],
                },
                days => {
                    type => 'integer',
                    computed => {kind => 'temporal_delta', from => 'day', to => 'at', unit => 'day'},
                },
            },
        },
        writes => {
            update => {
                bulk => $YES,
            },
        },
    });
    my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    $dbh->do('CREATE TABLE selecto_near (id INTEGER PRIMARY KEY, at TEXT, day TEXT, val INTEGER)');
    $dbh->do('INSERT INTO selecto_near VALUES (?, ?, ?, 0)', undef, $_ + 1, $near[$_][0], '2026-12-01') for 0 .. $#near;
    $dbh->do('INSERT INTO selecto_near VALUES (99, NULL, NULL, 0)');
    my $engine = Selecto::Engine->new(domain => $near, adapter => Selecto::SQLite->new(dbh => $dbh));

    # The instants as texts of one form, which sort as they do.
    my $form = sub {
        my ($row) = @_;
        my ($fraction) = $row->[0] =~ /\.(\d*[1-9])/;
        return $row->[1] . ($fraction ? ".$fraction" : '');
    };
    my @form = map { $form->($_) } @near;
    my $column = sub { [map { $_->[0] } @{ $engine->execute($_[0])->{rows} }] };
    my $query = $engine->query->select('id')->order_by('id');
    my @bounds = ('2026-12-31 23:59:59', '2026-12-31 23:59:59.9994', '2026-12-31 23:59:59.9999', '2027-01-01 00:00:00',
        '2027-01-01 23:59:59', '2026-06-10 12:00:00.9996', '2026-06-10 12:00:01', '9999-12-31 23:59:59.999999');
    my %holds = (eq => sub { $_[0] eq $_[1] }, ne => sub { $_[0] ne $_[1] }, lt => sub { $_[0] lt $_[1] },
        lte => sub { $_[0] le $_[1] }, gt => sub { $_[0] gt $_[1] }, gte => sub { $_[0] ge $_[1] });
    for my $index ('', 'CREATE INDEX selecto_near_at ON selecto_near (DATETIME(at))') {
        $dbh->do($index) if $index;
        my $with = $index ? ', with an index' : '';
        for my $bound (@bounds) {
            for my $operator (sort keys %holds) {
                my @in = grep { $holds{$operator}->($form[$_ - 1], $bound) } 1 .. @near;
                my %in = map { $_ => 1 } @in;
                my $filter = $E->$operator('at', "${bound}Z");
                is_deeply $column->($query->where($filter)), \@in, "$operator $bound$with";
                is_deeply $column->($query->where($E->not($filter))), [grep { !$in{$_} } 1 .. @near], "not $operator $bound$with";
            }
        }
        my %in = map { $_ => 1 } @bounds[0, 2, 5];
        my @in = grep { $in{ $form[$_ - 1] } } 1 .. @near;
        is_deeply $column->($query->where($E->in('at', [map { "${_}Z" } @bounds[0, 2, 5]]))), \@in, "in$with";
        is_deeply $column->($query->where($E->not($E->in('at', [map { "${_}Z" } @bounds[0, 2, 5]])))),
            [grep { !$in{ $form[$_ - 1] } } 1 .. @near], "not in$with";
        for my $case ([today => qr/\A2026-12-31/], [this_month => qr/\A2026-12/], [this_year => qr/\A2026/], [tomorrow => qr/\A2027-01-01/]) {
            is_deeply $column->($query->as_of('2026-12-31')->where($E->date_shortcut('at', $case->[0]))),
                [grep { $form[$_ - 1] =~ $case->[1] } 1 .. @near], "$case->[0]$with";
        }
        is_deeply $column->($query->where($E->on('at', '2026-12-31'))), [grep { $form[$_ - 1] =~ /\A2026-12-31/ } 1 .. @near], "on$with";
        is_deeply $column->($engine->query->select('id')->where($E->not_null('at'))->order_by($E->field('at'), $_)->order_by('id')),
            [sort { ($_ eq 'asc' ? $form[$a - 1] cmp $form[$b - 1] : $form[$b - 1] cmp $form[$a - 1]) || $a <=> $b } 1 .. @near], "order $_$with"
            for qw(asc desc);
        my @later = grep { $form[$_ - 1] gt '2026-12-31 23:59:59.9995' } 1 .. @near;
        is $engine->execute_write(Selecto::Write::Command->new(operation => 'update', relation => 'selecto_near', assignments => {val => 1},
            predicate => $E->gt('at', '2026-12-31T23:59:59.9995Z'), expected_count => scalar @later))->affected_rows, scalar @later, "a write$with";
        is_deeply $column->($query->where($E->eq('val', 1))), \@later, "and its rows$with";
        $dbh->do('UPDATE selecto_near SET val = 0');
    }

    my $all = $engine->query->order_by('id')->where($E->not_null('at'));
    is_deeply $column->($all->select('at')), \@form, 'the times as they are shown';
    my %format = (day => sub { substr $_[0], 0, 10 }, time => sub { substr $_[0], 11, 8 }, month => sub { substr $_[0], 0, 7 },
        year => sub { substr $_[0], 0, 4 }, day_hour => sub { substr $_[0], 0, 13 }, iso8601 => sub { substr($_[0], 0, 19) =~ s/ /T/r . 'Z' },
        rfc3339_millis => sub { substr($_[0] =~ s/ /T/r . (length $_[0] > 19 ? '' : '.') . '000', 0, 23) . 'Z' });
    for my $name (sort keys %format) {
        is_deeply $column->($all->select($E->datetime_format('at', $name))), [map { $format{$name}->($_) } @form], "the format $name";
    }
    is_deeply $column->($all->select($E->cast($E->field('at'), 'date'))), [map { substr $_, 0, 10 } @form], 'a cast to a date';
    my %day = ('2026-12-30' => 29, '2026-12-31' => 30, '2027-01-01' => 31);
    my $known = $all->where($E->between('at', '2026-12-30T00:00:00Z', '2027-01-02T00:00:00Z'));
    is_deeply $column->($known->select('days')), [map { $day{ substr $_, 0, 10 } // () } @form], 'days between';
    my $as_of = $all->as_of('2026-12-31');
    for my $case ([elapsed_days_ranges => 0, 0, qr/\A2026-12-31/], [year_ranges => 2026, 2026, qr/\A2026/], [month_ranges => 0, 0, qr/\A2026-12/],
        [date_relative_ranges => 'today', 'today', qr/\A2026-12-31/]) {
        my ($kind, $minimum, $maximum, $in) = @$case;
        is_deeply $column->($as_of->select($E->bucket('at', {kind => $kind, ranges => [{minimum => $minimum, maximum => $maximum, label => 'in'}]}))),
            [map { $_ =~ $in ? 'in' : 'Other' } @form], "the bucket $kind";
    }
    is $column->($engine->query->as_of('2026-12-31')->select($E->count_bucket('at', 0, 0, 'elapsed_days')))->[0],
        scalar(grep { /\A2026-12-31/ } @form), 'a count of days';
    my $latest = $E->max($E->case([$E->gt('id', 0), $E->field('at')]));
    is $column->($engine->query->select($latest)->where($E->lt('at', '2027-01-01T00:00:00Z')))->[0],
        '2026-12-31 23:59:59.999999', 'the latest of a computed time';
};

subtest 'SQLite: epochs just below a second' => sub {
    my %text = (1798761599 => '2026-12-31 23:59:59', '1798761599.9994' => '2026-12-31 23:59:59.9994',
        '1798761599.9999' => '2026-12-31 23:59:59.9999', 1798761600 => '2027-01-01 00:00:00',
        '1781092800.9996' => '2026-06-10 12:00:00.9996', 1781092801 => '2026-06-10 12:00:01');
    my $near = Selecto::Domain->parse({
        schema_version => 3,
        name => 'Near_epochs',
        label => 'Near epochs',
        source => {
            source_table => 'selecto_near_epochs',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id at)],
            columns => {
                id => {
                    type => 'integer',
                },
                at => {
                    type => 'epoch_datetime',
                },
            },
        },
    });
    my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    $dbh->do('CREATE TABLE selecto_near_epochs (id INTEGER PRIMARY KEY, at NUMERIC)');
    my @epochs = sort { $a <=> $b } keys %text;
    $dbh->do("INSERT INTO selecto_near_epochs VALUES (?, $epochs[$_])", undef, $_ + 1) for 0 .. $#epochs;
    my @form = @text{@epochs};
    my $engine = Selecto::Engine->new(domain => $near, adapter => Selecto::SQLite->new(dbh => $dbh));
    my $column = sub { [map { $_->[0] } @{ $engine->execute($_[0])->{rows} }] };
    my $all = $engine->query->order_by('at');
    is_deeply $column->($all->select('at')), \@form, 'the times, in order';
    is_deeply $column->($all->select($E->datetime_format('at', 'day'))), [map { substr $_, 0, 10 } @form], 'the format day';
    is_deeply $column->($all->select($E->datetime_format('at', 'time'))), [map { substr $_, 11, 8 } @form], 'the format time';
    is_deeply $column->($all->select($E->datetime_format('at', 'iso8601'))), [map { substr($_, 0, 19) =~ s/ /T/r . 'Z' } @form], 'the format iso8601';
    is_deeply $column->($all->select($E->cast($E->field('at'), 'date'))), [map { substr $_, 0, 10 } @form], 'a cast to a date';
    is_deeply $column->($all->select('at')->where($E->lt('at', '2027-01-01T00:00:00Z'))), [grep { /\A2026/ } @form], 'before the year 2027';
    is_deeply $column->($all->as_of('2026-12-31')->select($E->bucket('at', {kind => 'year_ranges', ranges => [{minimum => 2026, maximum => 2026, label => 'in'}]}))),
        [map { /\A2026/ ? 'in' : 'Other' } @form], 'the bucket of a year';
    is $column->($engine->query->as_of('2026-12-31')->select($E->count_bucket('at', 0, 0, 'elapsed_days')))->[0],
        scalar(grep { /\A2026-12-31/ } @form), 'a count of days';
};

done_testing;
