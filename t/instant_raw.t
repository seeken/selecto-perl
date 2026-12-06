use 5.034;
use strict;
use warnings;
use Test::More;
use DBI;
use DateTime;
use lib 't/lib';
use TestSelecto;
use TestPostgreSQL ();
use Selecto;
use Selecto::AsOf ();
use Selecto::DateShortcut ();

my $x = 'Selecto::Expression';
my $domain = Selecto::Domain->new(name => 'shipments', table => 'shipments', primary_key => 'id',
    fields => {id => 'integer', shipped_at => 'utc_datetime', due_epoch => 'epoch_datetime'});
sub engine {
    my ($backend, $dbh, %options) = @_;
    return Selecto::Engine->new(domain => $domain,
        adapter => Selecto->adapter($backend => dbh => $dbh, %options));
}
sub epoch { (Selecto::AsOf->_parse($_[0]))[0]->epoch }
sub rows {
    my ($engine, $predicate, $zone) = @_;
    my $query = $engine->query->select('id')->order_by('id')->where($predicate);
    $query = $query->use_timezone($zone) if defined $zone;
    return $engine->all($query)->{rows};
}
for my $backend (qw(postgresql duckdb mysql mariadb sqlite)) {
    subtest "$backend raw SQL" => sub {
        my $engine = engine($backend, TestSelecto::DBH->new);
        my $query = $engine->query->select('id')->as_of('2026-12-05');
        for my $field (qw(shipped_at due_epoch)) {
            next if $backend eq 'sqlite' && $field eq 'shipped_at'; # UTC text normalization
            my $column = $engine->adapter->quote_identifier('s0') . '.'
                . $engine->adapter->quote_identifier($field);
            for my $op (qw(eq ne gt gte lt lte between in)) {
                for my $value ('2026-12-01T00:00:00', '2026-12-01T00:00', '2026-12-01T00:00:00Z',
                    '2026-12-01T09:00:00+09:00', $field eq 'due_epoch' ? (1764547200, -0.25, 1e9) : ()) {
                    my $predicate = $x->$op($field, $value, $value);
                    my $statement = $engine->compile($query->where($predicate));
                    like $statement->sql, qr/WHERE \Q$column\E /, "$op $field leaves column raw";
                    unlike $statement->sql, qr/(?:TO_TIMESTAMP|FROM_UNIXTIME|DATETIME)\(\Q$column\E/, 'no storage conversion';
                    if ($field eq 'due_epoch' && Scalar::Util::looks_like_number($value)) {
                        is_deeply $statement->params, [($value) x ($op eq 'between' || $op eq 'in' ? 2 : 1)],
                            'epoch numbers remain numeric parameters';
                    }
                }
            }
            for my $shortcut (grep {$_->{id} !~ /all_years/} @{Selecto::DateShortcut->choices}) {
                my $statement = $engine->compile($query->where($x->date_shortcut($field, $shortcut->{id})));
                like $statement->sql, qr/\Q$column\E >=/, "$shortcut->{id} compares storage";
                unlike $statement->sql, qr/AT TIME ZONE|TO_TIMESTAMP|FROM_UNIXTIME/, 'period conversion is bound-side';
            }
            my $order = $engine->compile($query->order_by($field));
            like $order->sql, qr/\Q$column\E ASC\z/, "$field sorts by storage";
            is_deeply $order->params, [], 'sort has no zone parameters';
            for my $op (qw(is_null not_null)) {
                my $statement = $engine->compile($query->where($x->$op($field)));
                like $statement->sql, qr/WHERE \Q$column\E IS /, "$op compares storage";
            }
            my $on = $engine->compile($query->where($x->on($field, '2026-12-01')));
            unlike $on->sql, qr/AT TIME ZONE|TO_TIMESTAMP|FROM_UNIXTIME/, 'on stays raw';
        }
        my $invalid = eval { $engine->compile($query->where(
            $x->gte($x->epoch_datetime('id'), 1))); 1 };
        ok !$invalid && ref($@) && $@->code eq 'invalid_query', 'invalid epoch operand keeps its validation code';
        if ($backend eq 'postgresql' || $backend eq 'duckdb') {
            for my $zone_source (qw(request default)) {
                my $zoned = engine($backend, TestSelecto::DBH->new,
                    $zone_source eq 'default' ? (default_timezone => 'Asia/Tokyo') : ());
                my $q = $zoned->query->select('id')->as_of('2026-12-05');
                $q = $q->use_timezone('Asia/Tokyo') if $zone_source eq 'request';
                my $statement = $zoned->compile($q->where($x->date_shortcut('shipped_at', 'today')));
                is_deeply $statement->params, ['2026-12-04 15:00:00+00:00', '2026-12-05 15:00:00+00:00'],
                    "$zone_source zone converts period bounds";
                my $local = $zoned->compile($q->where($x->gte('shipped_at', '2026-12-01T00:00:00')));
                like $local->sql, qr/WHERE "s0"\."shipped_at" >= \(CAST\(\$1 AS TIMESTAMP\) AT TIME ZONE \$2\)/,
                    "$zone_source zone converts local comparison bound";
                is_deeply $local->params, ['2026-12-01T00:00:00', 'Asia/Tokyo'], 'local bound and zone are parameters';
            }
            my $display = $engine->compile($query->use_timezone('Asia/Tokyo')->select('shipped_at', 'due_epoch')->order_by('shipped_at'));
            like $display->sql, qr/SELECT .*AT TIME ZONE.*ORDER BY "s0"\."shipped_at" ASC/, 'projections local, sort raw';
            my $month = $x->datetime_format('shipped_at', 'month');
            my $grouped = $engine->compile($query->use_timezone('Asia/Tokyo')->select($month, $x->count)
                ->group_by($month)->order_by($month));
            like $grouped->sql, qr/GROUP BY .*AT TIME ZONE/, 'formatted groups remain local';
            my $wrapped = $engine->compile($query->where($x->gte($x->epoch_datetime('due_epoch'), 1764547200)));
            like $wrapped->sql, qr/WHERE "s0"\."due_epoch" >= \$1/, 'explicit epoch operand compares raw storage';
        }
    };
}
for my $backend (qw(postgresql duckdb sqlite)) {
    subtest "$backend executed instants" => sub {
        my $dbh;
        if ($backend eq 'postgresql') {
            plan skip_all => 'SELECTO_PERL_TEST_POSTGRES_URL is not configured' unless TestPostgreSQL->configured;
            $dbh = TestPostgreSQL->connect;
        } else {
            my $driver = $backend eq 'duckdb' ? 'DuckDB' : 'SQLite';
            plan skip_all => "DBD::$driver is not installed" unless eval "require DBD::$driver; 1";
            $dbh = DBI->connect("dbi:$driver:dbname=:memory:", '', '', {RaiseError => 1, PrintError => 0});
        }
        my $zone = $backend eq 'sqlite' ? 'UTC' : 'America/Chicago';
        $dbh->do("SET TIME ZONE '$zone'") unless $backend eq 'sqlite';
        my $type = $backend eq 'sqlite' ? 'TEXT' : 'TIMESTAMPTZ';
        $dbh->do("CREATE TEMP TABLE shipments(id INTEGER PRIMARY KEY, shipped_at $type, due_epoch BIGINT)");
        $dbh->do('CREATE INDEX shipments_shipped_at_idx ON shipments(shipped_at)');
        $dbh->do('CREATE INDEX shipments_due_epoch_idx ON shipments(due_epoch)');
        my $engine = engine($backend, $dbh);
        my $seed = sub {
            $dbh->do('DELETE FROM shipments');
            my $id = 0;
            for my $value (@_) {
                my $stamp = DateTime->from_epoch(epoch => $value)->strftime('%Y-%m-%d %H:%M:%S');
                $stamp .= '+00:00' unless $backend eq 'sqlite';
                $dbh->do('INSERT INTO shipments VALUES(?,?,?)', undef, ++$id, $stamp, $value);
            }
        };
        # Derive actual today from the same session; late yesterday lies on
        # today's UTC date in Chicago, which detects UTC-day substitutions.
        my ($today) = $dbh->selectrow_array('SELECT CURRENT_DATE');
        $today = substr($today, 0, 10);
        my $period = Selecto::DateShortcut->period($today);
        my ($start, $next) = @{Selecto::DateShortcut->period_instant_ranges($period, $zone)->[0]};
        $seed->($start - 1800, $next - 1800, $next);
        for my $field (qw(shipped_at due_epoch)) {
            is_deeply rows($engine, $x->date_shortcut($field, 'today')), [[2]], "$field uses session day at 23:30";
        }
        is_deeply rows($engine, $x->gte('due_epoch', $next - 1800)), [[2],[3]], 'epoch numeric comparison executes';
        if ($backend ne 'sqlite') {
            my $tokyo = Selecto::DateShortcut->period_instant_ranges($period, 'Asia/Tokyo')->[0];
            $seed->($tokyo->[0] - 1, $tokyo->[0], $tokyo->[1] - 1, $tokyo->[1]);
            for my $field (qw(shipped_at due_epoch)) {
                my $q = $engine->query->select('id')->order_by('id')->use_timezone('Asia/Tokyo')->as_of($today)
                    ->where($x->date_shortcut($field, 'today'));
                is_deeply $engine->all($q)->{rows}, [[2],[3]], "$field Tokyo request overrides Chicago";
            }
            $seed->(epoch('2026-11-01T07:30:00Z'), epoch('2026-11-01T06:30:00Z'));
            for my $field (qw(shipped_at due_epoch)) {
                is_deeply $engine->all($engine->query->select('id')->order_by($field))->{rows}, [[2],[1]],
                    "$field fold sorts by instant without query timezone";
            }
            $seed->(epoch('2026-12-01T05:59:59Z'), epoch('2026-12-01T06:00:00Z'), epoch('2026-12-01T06:00:01Z'));
            for my $field (qw(shipped_at due_epoch)) {
                for my $bound ('2026-12-01T00:00:00', '2026-12-01T06:00:00Z', '2026-12-01T15:00:00+09:00') {
                    for my $case ([eq => [[2]]], [ne => [[1],[3]]], [gt => [[3]]], [gte => [[2],[3]]],
                        [lt => [[1]]], [lte => [[1],[2]]], [between => [[2]]], [in => [[2]]]) {
                        my ($op, $expected) = @$case;
                        is_deeply rows($engine, $x->$op($field, $bound, $bound)), $expected, "$field $op $bound";
                    }
                }
            }
            for my $case (['2026-03-08','America/Chicago'], ['2026-11-01','America/Chicago'],
                ['2026-03-08','America/Havana'], ['2026-11-01','America/Havana']) {
                my ($day, $tz) = @$case;
                for my $field (qw(shipped_at due_epoch)) {
                    my $q = $engine->query->select('id')->use_timezone($tz)->as_of($day);
                    is_deeply $engine->compile($q->where($x->date_shortcut($field, 'today')))->params,
                        $engine->compile($q->where($x->on($field, $day)))->params, "$field shortcut reuses on DST boundaries";
                }
            }
        }
        if ($backend eq 'postgresql') {
            $dbh->do(q{INSERT INTO shipments SELECT n, TIMESTAMPTZ '2026-01-01 00:00:00+00' + n * INTERVAL '1 second',
                1767225600 + n FROM generate_series(100,50100) n});
            $dbh->do('ANALYZE shipments');
            for my $field (qw(shipped_at due_epoch)) {
                my $bound = $field eq 'shipped_at' ? '2026-01-01T12:00:00Z' : 1767268800;
                my $q = $engine->query->select('id')->where($x->gte($field, $bound))->order_by($field)->limit(26);
                my $statement = $engine->compile($q);
                my $plan = join "\n", map {@$_} @{$dbh->selectall_arrayref('EXPLAIN ' . $statement->sql, undef, @{$statement->params})};
                like $plan, qr/Index Scan using shipments_\Q${field}\E_idx/, "$field range plus ordered limit uses index naturally";
                unlike $plan, qr/Sort/, "$field avoids a sort node";
                note $plan;
            }
        }
        $dbh->disconnect;
    };
}
done_testing;
