use 5.034;
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use TestSelecto;
use DBI ();
use Selecto;
use Selecto::Domain;
use Selecto::DuckDB ();
use Selecto::Engine;
use Selecto::Expression;
use Selecto::PostgreSQL ();

my $x = 'Selecto::Expression';

my $domain = Selecto::Domain->new(
    name   => 'Orders',
    table  => 'bucket_orders',
    rows   => 'shared',
    fields => {
        id         => 'integer',
        placed_at  => 'epoch_datetime',
        shipped_at => 'utc_datetime',
        due_on     => 'date',
        amount     => 'integer',
        note       => 'string',
    },
);

my @formats = (
    [
        month_ranges => {
            kind   => 'month_ranges',
            ranges => [
                { minimum => 0, maximum => 0, label => '0' },
                { minimum => 1, maximum => 3, label => '1-3' },
                { minimum => 4, maximum => undef, label => '4+' },
            ],
        },
    ],
    [
        year_ranges => {
            kind   => 'year_ranges',
            ranges => [
                { minimum => 2026, maximum => 2026, label => '2026' },
                { minimum => 2025, maximum => 2025, label => '2025' },
                { minimum => 2020, maximum => 2024, label => '2020-2024' },
            ],
        },
    ],
    [
        year_increment => {
            kind      => 'year_increment',
            increment => 5,
        },
    ],
    [
        elapsed_days_ranges => {
            kind   => 'elapsed_days_ranges',
            ranges => [
                { minimum => 0, maximum => 7, label => '0-7' },
                { minimum => 8, maximum => 30, label => '8-30' },
                { minimum => 31, maximum => 90, label => '31-90' },
            ],
        },
    ],
    [
        date_relative_ranges => {
            kind   => 'date_relative_ranges',
            ranges => [
                { minimum => 'today',     maximum => 'today',     label => 'today' },
                { minimum => 'yesterday', maximum => 'yesterday', label => 'yesterday' },
                { minimum => 2,           maximum => 30,          label => '2-30' },
            ],
        },
    ],
);

# Adapter bucket capability advertising
{
    my $stub           = TestSelecto::DBH->new;
    my $pg_adapter     = Selecto::PostgreSQL->new( dbh => $stub );
    my $sqlite_dbh     = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1 } );
    my $sqlite_adapter = Selecto->adapter( sqlite => ( dbh => $sqlite_dbh ) );
    my $duckdb_adapter = Selecto::DuckDB->new( dbh => $stub );
    ok( $pg_adapter->supports('buckets'),     'PostgreSQL declares buckets support' );
    ok( $sqlite_adapter->supports('buckets'), 'SQLite declares buckets support' );
    ok( !$duckdb_adapter->supports('buckets'), 'DuckDB does not declare buckets support' );
}

# Compilation parity & SQL preservation on PostgreSQL and SQLite
{
    my $stub       = TestSelecto::DBH->new;
    my $sqlite_dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1 } );
    my @adapters   = (
        [ postgresql => Selecto::PostgreSQL->new( dbh => $stub ) ],
        [ sqlite     => Selecto->adapter( sqlite => ( dbh => $sqlite_dbh ) ) ],
    );

    for my $pair (@adapters) {
        my ( $dialect, $adapter ) = @$pair;
        my $engine = Selecto::Engine->new( domain => $domain, adapter => $adapter );

        for my $fmt (@formats) {
            my ( $name, $spec ) = @$fmt;
            my $plain = $engine->compile(
                $engine->query->as_of('2026-04-15T12:00:00Z')
                  ->select( $x->bucket( 'placed_at', $spec )->as('band'), $x->count->as('n') )
                  ->group_by( $x->bucket( 'placed_at', $spec ) )
            );
            my $wrapped = $engine->compile(
                $engine->query->as_of('2026-04-15T12:00:00Z')
                  ->select( $x->bucket( $x->epoch_datetime('placed_at'), $spec )->as('band'), $x->count->as('n') )
                  ->group_by( $x->bucket( $x->epoch_datetime('placed_at'), $spec ) )
            );
            is( $plain->{sql}, $wrapped->{sql}, "$dialect $name: plain and epoch_datetime-wrapped SQL match" );
            is_deeply( $plain->{params}, $wrapped->{params}, "$dialect $name: plain and wrapped params match" );
        }

        # count_bucket plain and wrapped parity
        my $cb_plain = $engine->compile(
            $engine->query->as_of('2026-04-15T12:00:00Z')
              ->select( $x->count_bucket( 'placed_at', 0, 30, 'elapsed_days' )->as('n') )
        );
        my $cb_wrapped = $engine->compile(
            $engine->query->as_of('2026-04-15T12:00:00Z')
              ->select( $x->count_bucket( $x->epoch_datetime('placed_at'), 0, 30, 'elapsed_days' )->as('n') )
        );
        is( $cb_plain->{sql}, $cb_wrapped->{sql}, "$dialect count_bucket: plain and wrapped SQL match" );
        is_deeply( $cb_plain->{params}, $cb_wrapped->{params}, "$dialect count_bucket: plain and wrapped params match" );

        # utc_datetime and date SQL stays unchanged
        my $utc_sql = $engine->compile(
            $engine->query->as_of('2026-04-15T12:00:00Z')
              ->select( $x->bucket( 'shipped_at', $formats[0][1] )->as('band') )
        )->{sql};
        my $date_sql = $engine->compile(
            $engine->query->as_of('2026-04-15T12:00:00Z')
              ->select( $x->bucket( 'due_on', $formats[0][1] )->as('band') )
        )->{sql};
        if ( $dialect eq 'postgresql' ) {
            like( $utc_sql,  qr/EXTRACT\(YEAR FROM \(s0\.shipped_at AT TIME ZONE \$1\)\)/, 'PostgreSQL utc_datetime bucket SQL unchanged' );
            like( $date_sql, qr/EXTRACT\(YEAR FROM s0\.due_on\)/,     'PostgreSQL date bucket SQL unchanged' );
        }
        else {
            like( $utc_sql,  qr/ELSE DATETIME\(s0\.shipped_at\) END AS value/, 'SQLite utc_datetime bucket SQL unchanged' );
            like( $date_sql, qr/SELECT s0\.due_on AS value/,                   'SQLite date bucket SQL unchanged' );
        }

        # Unsupported operands throw typed invalid_query without Perl reference text
        my @bad_operands = (
            [ literal_expr       => $x->literal(123) ],
            [ value_expr         => $x->value( [ 'add', [ 'field', 'amount' ], [ 'literal', 1 ] ] ) ],
            [ datetime_fmt_expr  => $x->datetime_format( 'shipped_at', 'month' ) ],
            [ wrong_epoch_target => $x->epoch_datetime('shipped_at') ],
            [ nested_epoch       => $x->epoch_datetime( $x->epoch_datetime('placed_at') ) ],
        );
        for my $bad (@bad_operands) {
            my ( $label, $expr ) = @$bad;
            for my $kind ( 'bucket', 'count_bucket' ) {
                my $target = $kind eq 'bucket'
                  ? $x->bucket( $expr, $formats[0][1] )
                  : $x->count_bucket( $expr, 0, 7, 'elapsed_days' );
                my $ok = eval { $engine->compile( $engine->query->select($target) ); 1 };
                my $err = $@;
                ok( !$ok, "$dialect $kind rejects $label" );
                isa_ok( $err, 'Selecto::Error', "$dialect $kind $label error" );
                is( $err->code, 'invalid_query', "$dialect $kind $label error code is invalid_query" );
                unlike( $err->message, qr/(?:HASH|ARRAY|SCALAR)\(0x|Selecto::Expression=/,
                    "$dialect $kind $label message contains no Perl reference" );
            }
        }
    }
}

# Live execution parity: SQLite always, PostgreSQL when SELECTO_PERL_TEST_POSTGRES_URL is set
my @backends = (
    [
        sqlite => sub {
            my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
                { RaiseError => 1, PrintError => 0, AutoCommit => 1, sqlite_unicode => 1 } );
            $dbh->do(
                'CREATE TABLE bucket_orders (id INTEGER PRIMARY KEY, placed_at INTEGER, shipped_at TEXT, due_on TEXT, amount INTEGER, note TEXT)'
            );
            return ( $dbh, Selecto->adapter( sqlite => ( dbh => $dbh ) ), sub { $dbh->disconnect } );
        },
    ],
);

if ( my $url = $ENV{SELECTO_PERL_TEST_POSTGRES_URL} ) {
    if ( eval { require DBD::Pg; require Selecto::Certification; 1 } ) {
        push @backends, [
            postgresql => sub {
                my ( $dsn, $user, $password ) = Selecto::Certification::_connection_parts($url);
                my $dbh = DBI->connect( $dsn, $user, $password,
                    { RaiseError => 1, PrintError => 0, AutoCommit => 1, pg_enable_utf8 => 1 } );
                my $schema = 'selecto_bucket_epoch_' . $$ . '_' . int( rand(1_000_000) );
                $dbh->do("CREATE SCHEMA $schema");
                $dbh->do("SET search_path TO $schema");
                $dbh->do(q{SET TIME ZONE 'UTC'});
                $dbh->do(
                    'CREATE TABLE bucket_orders (id INTEGER PRIMARY KEY, placed_at BIGINT, shipped_at TIMESTAMPTZ, due_on DATE, amount INTEGER, note TEXT)'
                );
                my $cleanup = sub {
                    eval { $dbh->do("DROP SCHEMA IF EXISTS $schema CASCADE") };
                    $dbh->disconnect;
                };
                return ( $dbh, Selecto->adapter( postgresql => ( dbh => $dbh ) ), $cleanup );
            },
        ];
    }
}

# Fixed instants (UTC):
#   as_of = 2026-04-15T12:00:00Z
#   1: 2026-04-15T06:00:00Z (1776232800) -> today / 0 days / 0 months / 2026
#   2: 2026-04-14T18:00:00Z (1776189600) -> yesterday / 1 day / 0 months / 2026
#   3: 2026-03-31T23:30:00Z (1774999800) -> 15 days ago; NY=2026-03-31 (1 mo), Tokyo=2026-04-01 (0 mo)
#   4: 2026-02-10T12:00:00Z (1770724800) -> 64 days ago / 2 months / 2026
#   5: 2025-10-01T12:00:00Z (1759320000) -> 196 days ago (outside 0..90) / 6 months / 2025
#   6: 2018-05-01T12:00:00Z (1525176000) -> outside year_ranges 2020..2026 / outside age / 4+ months
#   7: NULL                              -> Other
my @seed = (
    [ 1, 1776232800, '2026-04-15T06:00:00Z', '2026-04-15', 10, 'today' ],
    [ 2, 1776189600, '2026-04-14T18:00:00Z', '2026-04-14', 20, 'yesterday' ],
    [ 3, 1774999800, '2026-03-31T23:30:00Z', '2026-03-31', 30, 'month_edge' ],
    [ 4, 1770724800, '2026-02-10T12:00:00Z', '2026-02-10', 40, 'feb' ],
    [ 5, 1759320000, '2025-10-01T12:00:00Z', '2025-10-01', 50, 'oct25' ],
    [ 6, 1525176000, '2018-05-01T12:00:00Z', '2018-05-01', 60, 'old' ],
    [ 7, undef,      undef,                  undef,        70, 'missing' ],
);

for my $backend (@backends) {
    my ( $name, $setup ) = @$backend;
    subtest "live $name" => sub {
        my ( $dbh, $adapter, $cleanup ) = $setup->();
        my $sth = $dbh->prepare(
            'INSERT INTO bucket_orders (id, placed_at, shipped_at, due_on, amount, note) VALUES (?, ?, ?, ?, ?, ?)'
        );
        $sth->execute(@$_) for @seed;

        my $engine = Selecto::Engine->new( domain => $domain, adapter => $adapter );
        my $as_of  = '2026-04-15T12:00:00Z';

        for my $fmt (@formats) {
            my ( $fname, $spec ) = @$fmt;
            my $order_spec = ref( $spec->{ranges} ) eq 'ARRAY'
              ? {
                %$spec,
                ranges => [
                    map {
                        { %{ $spec->{ranges}[$_] }, label => sprintf( '%04d', $_ ) }
                    } 0 .. $#{ $spec->{ranges} }
                ],
              }
              : undef;

            my $run_grouped = sub {
                my ($operand) = @_;
                my $grp = $x->bucket( $operand, $spec );
                my $q   = $engine->query->as_of($as_of)
                  ->select( $grp->as('band'), $x->count->as('n') )
                  ->group_by($grp);
                if ($order_spec) {
                    my $rank = $x->min( $x->bucket( $operand, $order_spec ) );
                    $q = $q->order_by( $rank, 'asc' )->order_by( $grp, 'asc' );
                }
                else {
                    $q = $q->order_by( $grp, 'asc' );
                }
                return $engine->all($q)->{rows};
            };

            my $utc_rows     = $run_grouped->('shipped_at');
            my $epoch_plain  = $run_grouped->('placed_at');
            my $epoch_wrap   = $run_grouped->( $x->epoch_datetime('placed_at') );

            is_deeply( $epoch_plain, $utc_rows, "$name $fname: plain epoch_datetime matches utc_datetime" );
            is_deeply( $epoch_wrap,  $utc_rows, "$name $fname: wrapped epoch_datetime matches utc_datetime" );
        }

        # count_bucket elapsed_days parity (plain, wrapped, utc_datetime)
        my $cb_utc = $engine->all(
            $engine->query->as_of($as_of)
              ->select( $x->count_bucket( 'shipped_at', 0, 30, 'elapsed_days' )->as('n') )
        )->{rows};
        my $cb_ep = $engine->all(
            $engine->query->as_of($as_of)
              ->select( $x->count_bucket( 'placed_at', 0, 30, 'elapsed_days' )->as('n') )
        )->{rows};
        my $cb_ew = $engine->all(
            $engine->query->as_of($as_of)
              ->select( $x->count_bucket( $x->epoch_datetime('placed_at'), 0, 30, 'elapsed_days' )->as('n') )
        )->{rows};
        is_deeply( $cb_ep, $cb_utc, "$name count_bucket plain epoch_datetime matches utc_datetime" );
        is_deeply( $cb_ew, $cb_utc, "$name count_bucket wrapped epoch_datetime matches utc_datetime" );
        is( 0 + $cb_ep->[0][0], 3, "$name count_bucket counts 3 rows within 0..30 days (excludes NULL and older)" );

        # Timezone sensitivity at month boundary (PostgreSQL supports arbitrary IANA zones)
        if ( $name eq 'postgresql' ) {
            my $month_spec = $formats[0][1];
            for my $tz_case (
                [ 'America/New_York', '1-3' ],    # 2026-03-31 19:30 EDT -> 1 month ago from 2026-04-15
                [ 'Asia/Tokyo',       '0' ],      # 2026-04-01 08:30 JST -> 0 months ago from 2026-04-15
              )
            {
                my ( $tz, $expected_band ) = @$tz_case;
                for my $target (
                    [ utc        => 'shipped_at' ],
                    [ epoch      => 'placed_at' ],
                    [ epoch_wrap => $x->epoch_datetime('placed_at') ],
                  )
                {
                    my ( $tlabel, $operand ) = @$target;
                    my $q = $engine->query->as_of($as_of)->use_timezone($tz)
                      ->select( $x->bucket( $operand, $month_spec )->as('band') )
                      ->where( $x->eq( 'id', 3 ) );
                    my $got = $engine->all($q)->{rows}[0][0];
                    is( $got, $expected_band, "postgresql $tz $tlabel: 2026-03-31T23:30:00Z lands in '$expected_band'" );
                }
            }
        }

        $sth->execute( 8, undef, '2026-03-31T23:59:59.999999Z', '2026-03-31', 80, 'fractional_edge' );
        my $edge = $engine->query->as_of($as_of)
          ->select( $x->bucket( 'shipped_at', $formats[0][1] )->as('band') )
          ->where( $x->eq( 'id', 8 ) );
        is_deeply( $engine->all($edge)->{rows}, [['1-3']],
            "$name last fractional second stays in the previous month" );

        $cleanup->();
    };
}

done_testing;
