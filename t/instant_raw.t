use 5.034;
use strict;
use warnings;
use Test::More;
use DBI;
use B ();
use JSON::PP ();
use DateTime;
use lib 't/lib';
use TestSelecto;
use TestPostgreSQL ();
use Selecto;
use Selecto::AsOf ();
use Selecto::DateShortcut ();

my $x = 'Selecto::Expression';
my $domain = Selecto::Domain->new(
    name => 'shipments',
    rows => 'shared',
    table => 'shipments',
    primary_key => 'id',
    fields => {id => 'integer', shipped_at => 'utc_datetime', due_epoch => 'epoch_datetime'},
);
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
            my $column = $backend =~ /mysql|mariadb/    # the others write plain names bare
                ? $engine->adapter->quote_identifier('s0') . '.' . $engine->adapter->quote_identifier($field)
                : "s0.$field";
            for my $op (qw(eq ne gt gte lt lte between in)) {
                for my $value ('2026-12-01T00:00:00', '2026-12-01T00:00', '2026-12-01T00:00:00Z',
                    '2026-12-01T09:00:00+09:00', $field eq 'due_epoch' ? (1764547200, '1764547200', -0.25, 1e9) : ()) {
                    my $predicate = $x->$op($field, $value, $value);
                    my $statement = $engine->compile($query->where($predicate));
                    like $statement->sql, qr/WHERE .*?(?<![\w"\$.])\Q$column\E /, "$op $field leaves column raw";
                    unlike $statement->sql, qr/(?:TO_TIMESTAMP|FROM_UNIXTIME|DATETIME)\(\Q$column\E/, 'no storage conversion';
                    if ($field eq 'due_epoch' && Scalar::Util::looks_like_number($value)) {
                        for my $param (@{$statement->params}) {
                            ok B::svref_2object(\$param)->FLAGS & (B::SVf_IOK | B::SVf_NOK), 'epoch parameter has a numeric scalar flag';
                        }
                        is_deeply $statement->params, [($value) x ($op eq 'between' || $op eq 'in' ? 2 : 1)],
                            'epoch numbers remain numeric parameters';
                    }
                }
            }
            for my $shortcut (grep {$_->{id} !~ /all_years/} @{Selecto::DateShortcut->choices}) {
                my $statement = $engine->compile($query->where($x->date_shortcut($field, $shortcut->{id})));
                like $statement->sql, qr/(?<![\w"\$.])\Q$column\E >=/, "$shortcut->{id} compares storage";
                unlike $statement->sql, qr/AT TIME ZONE|TO_TIMESTAMP|FROM_UNIXTIME/, 'period conversion is bound-side';
            }
            my $order = $engine->compile($query->order_by($field));
            like $order->sql, qr/(?<![\w"\$.])\Q$column\E ASC\z/, "$field sorts by storage";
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
                like $local->sql, qr/WHERE s0\.shipped_at >= \(CAST\(\$1 AS TIMESTAMP\) AT TIME ZONE \$2\)/,
                    "$zone_source zone converts local comparison bound";
                is_deeply $local->params, ['2026-12-01T00:00:00', 'Asia/Tokyo'], 'local bound and zone are parameters';
            }
            my $display = $engine->compile($query->use_timezone('Asia/Tokyo')->select('shipped_at', 'due_epoch')->order_by('shipped_at'));
            like $display->sql, qr/SELECT .*AT TIME ZONE.*ORDER BY s0\.shipped_at ASC/, 'projections local, sort raw';
            my $month = $x->datetime_format('shipped_at', 'month');
            my $grouped = $engine->compile($query->use_timezone('Asia/Tokyo')->select($month, $x->count)
                ->group_by($month)->order_by($month));
            like $grouped->sql, qr/GROUP BY .*AT TIME ZONE/, 'formatted groups remain local';
            my $wrapped = $engine->compile($query->where($x->gte($x->epoch_datetime('due_epoch'), 1764547200)));
            like $wrapped->sql, qr/WHERE s0\.due_epoch >= \$1/, 'explicit epoch operand compares raw storage';
        }
    };
}

subtest 'instant review compile regressions' => sub {
    for my $backend (qw(postgresql duckdb mysql mariadb sqlite)) {
        my $engine = engine($backend, TestSelecto::DBH->new);
        my $query = $engine->query->select('id')->as_of('2026-12-05');
        my $zone = $backend =~ /postgresql|duckdb/ ? 'America/Chicago' : 'UTC';
        $query = $query->use_timezone($zone);
        for my $agg (qw(min max)) {
            my $operand = $x->$agg($x->epoch_datetime('due_epoch'));
            my $statement = eval { $engine->compile($query->replace_selections($x->gte($operand, 1764547200))->order_by($operand)) };
            ok $statement, "$backend aggregate storage compilation succeeds" or do { diag "$@"; next };
            unlike $statement->sql, qr/TO_TIMESTAMP|FROM_UNIXTIME|DATETIME\(/, "$backend $agg epoch wrapper stays raw in comparison and sort";
            is_deeply $statement->params, [1764547200], 'aggregate bound uses the same representation';
        }
        for my $value ('Inf', '-Inf', 'NaN', 'infinity', '1e999') {
            my $ok = eval { $engine->compile($query->where($x->gte('due_epoch', $value))); 1 };
            ok !$ok && ref($@) && $@->code eq 'invalid_query', "$backend refuses nonfinite epoch $value";
        }
        for my $agg (qw(min max)) {
            my $ok = eval { $engine->compile($query->where($x->date_shortcut($x->$agg('shipped_at'), 'today'))); 1 };
            ok !$ok && ref($@) && $@->code eq 'invalid_query', "$backend $agg shortcut has structured validation";
            unlike "$@", qr/HASH\(|as_of/, 'validation does not expose an object address or unrelated clock';
        }
        for my $value ('2026-12-01 00:00:00+00', '2026-12-01T09:00:00+0900', '2026-11-30T19:00:00-05',
            '2026-12-01T05:30:00+05:30:00', '2026-12-01T00:00:00z', '2026-12-01T00:00Z') {
            for my $field (qw(shipped_at due_epoch)) {
                next if $backend eq 'sqlite' && $field eq 'shipped_at';
                my $statement = eval { $engine->compile($query->where($x->gte($field, $value))) };
                ok $statement, "$backend $field accepts existing instant form $value" or do { diag "$@"; next };
                ok !(grep { defined($_) && $_ eq 'America/Chicago' } @{$statement->params}), 'offset is never reinterpreted in the local zone';
                if ($backend =~ /mysql|mariadb|sqlite/) {
                    my $expected = $field eq 'due_epoch' ? epoch('2026-12-01T00:00:00Z') : '2026-12-01 00:00:00';
                    is_deeply $statement->params, [$expected], 'UTC-only instant normalized on the bound side';
                }
            }
        }
        if ($backend =~ /mysql|mariadb|sqlite/) {
            for my $field (qw(shipped_at due_epoch)) {
                for my $kind (qw(compare shortcut order)) {
                    my $q = $query->use_timezone('America/Chicago');
                    $q = $kind eq 'order' ? $q->order_by($field) : $q->where(
                        $kind eq 'compare' ? $x->gte($field, '2026-12-01T00:00:00Z') :
                        $kind eq 'on' ? $x->on($field, '2026-12-01') : $x->date_shortcut($field, 'today'));
                    my $ok = eval { $engine->compile($q); 1 };
                    ok !$ok && ref($@) && $@->code eq 'unsupported_feature', "$backend $field $kind consistently refuses non-UTC";
                }
            }
        }
        if ($backend =~ /postgresql|duckdb/) {
            for my $case (['2026-03-08','America/Chicago'], ['2026-11-01','America/Chicago'],
                ['2026-03-08','America/Havana'], ['2026-11-01','America/Havana']) {
                my ($day, $tz) = @$case;
                for my $field (qw(shipped_at due_epoch)) {
                    my $q = $query->use_timezone($tz)->as_of($day);
                    is_deeply $engine->compile($q->where($x->date_shortcut($field, 'today')))->params,
                        $engine->compile($q->where($x->on($field, $day)))->params, "$backend $field offline shortcut/on DST parity";
                }
            }
            for my $field (qw(shipped_at due_epoch)) {
                for my $direction (qw(asc desc)) {
                    my $q = $query->replace_selections($field, $x->count)->group_by($field)->order_by($field, $direction);
                    my $aggregate = $direction eq 'asc' ? 'MIN' : 'MAX';
                    like $engine->compile($q)->sql, qr/ORDER BY $aggregate\(s0\.$field\) \U$direction\E/, 'group sort uses the appropriate endpoint instant';
                }
                my $q = $query->replace_selections('id', $x->count)->group_by('id')->order_by($field);
                unlike $engine->compile($q)->sql, qr/ORDER BY (?:MIN|MAX)\(/, 'ordering an ungrouped field does not invent an aggregate';
            }
        }
    }
};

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
        # Select an aggregate comparison so the public native query API emits
        # valid aggregate SQL without requiring a separate HAVING builder.
        $seed->(1764547199, 1764547201);
        for my $agg (qw(min max)) {
            my $operand = $x->$agg($x->epoch_datetime('due_epoch'));
            my $q = $engine->query->select($x->gte($operand, 1764547200)->as('matches'));
            my $got = eval { $engine->all($q)->{rows}[0][0] };
            ok !$@, "$backend $agg epoch comparison executes" or diag "$@";
            is !!$got, $agg eq 'max' ? 1 : '', "$backend $agg compares numeric epochs correctly";
        }
        if ($backend ne 'sqlite') {
            $seed->(epoch('2026-11-30T23:59:59Z'), epoch('2026-12-01T00:00:00Z'), epoch('2026-12-01T00:00:01Z'));
            for my $value ('2026-12-01 00:00:00+00', '2026-12-01T09:00:00+0900', '2026-11-30T19:00:00-05',
                '2026-12-01T00:00:00z') {
                for my $field (qw(shipped_at due_epoch)) {
                    my $got = eval { rows($engine, $x->gte($field, $value)) };
                    ok !$@, "$backend $field offset executes $value" or diag "$@";
                    is_deeply $got, [[2],[3]], 'offset instant is not shifted by the session zone';
                }
            }
            $seed->(epoch('2026-11-01T06:30:00Z'), epoch('2026-11-01T06:45:00Z'), epoch('2026-11-01T07:30:00Z'), epoch('2026-11-01T08:00:00Z'));
            for my $field (qw(shipped_at due_epoch)) {
                for my $direction (qw(asc desc)) {
                    my $q = $engine->query->select($x->min('id')->as('first_id'), $x->count->as('n'))
                        ->group_by($field)->order_by($field, $direction);
                    my $aggregate = $direction eq 'asc' ? 'MIN' : 'MAX';
                    my $local = $field eq 'due_epoch' ? "TO_TIMESTAMP($field)" : $field;
                    my $want = $direction eq 'asc' ? [[1,2],[2,1],[4,1]] : [[4,1],[1,2],[2,1]];
                    is_deeply $engine->all($q)->{rows}, $want, "$backend $field $direction orders the earliest/latest endpoint of each fold group";
                    my $native = $dbh->selectall_arrayref("SELECT MIN(id), COUNT(*) FROM shipments GROUP BY ($local AT TIME ZONE 'America/Chicago') ORDER BY $aggregate($field) \U$direction");
                    is_deeply $engine->all($q)->{rows}, $native, "$backend $field fold group $direction follows native $aggregate endpoint order";
                }
            }
        }
        if ($backend eq 'postgresql') {
            my $bad = $engine->query->select('due_epoch', $x->count)->group_by('due_epoch')->order_by('shipped_at');
            my $ok = eval { $engine->all($bad); 1 };
            ok !$ok, 'ungrouped instant ordering still refuses at the database';
            $seed->(epoch('2026-01-01T12:00:00Z'), epoch('2026-01-01T12:00:01Z'));
            for my $case ([eq => []], [ne => [[1],[2]]], [gt => [[2]]], [gte => [[2]]],
                [lt => [[1]]], [lte => [[1]]], [between => []], [in => []]) {
                my ($op, $expected) = @$case;
                my $bound = '2026-01-01T12:00:00.5Z';
                is_deeply rows($engine, $x->$op('due_epoch', $bound, $bound)), $expected,
                    "fractional epoch $op retains exact comparison semantics";
            }
            # Restore fixtures before filling a large indexed relation.
            $seed->();
            $dbh->do(q{INSERT INTO shipments SELECT n, TIMESTAMPTZ '2026-01-01 00:00:00+00' + n * INTERVAL '1 second',
                1767225600 + n FROM generate_series(100,50100) n});
            $dbh->do('ANALYZE shipments');
            for my $field (qw(shipped_at due_epoch)) {
                for my $kind (qw(offset local fractional shortcut), $field eq 'due_epoch' ? ('numeric', 'string_integer', 'string_fractional', 'numeric_fractional') : ()) {
                    my $bound = $kind eq 'string_integer' ? '1767268800' : $kind eq 'string_fractional' ? '1767268800.9999999' : $kind eq 'numeric_fractional' ? 1767268800.5 : $kind eq 'numeric' ? 1767268800 : $kind eq 'offset' ? '2026-01-01T12:00:00Z' : $kind eq 'fractional' ? '2026-01-01T06:00:00.5' : '2026-01-01T06:00:00';
                    my $q = $engine->query->select('id')->as_of('2026-01-01')->where(
                        $kind eq 'shortcut' ? $x->date_shortcut($field, 'today') : $x->gte($field, $bound))
                        ->order_by($field)->limit(26);
                    my $statement = $engine->compile($q);
                    my $plan = join "\n", map {@$_} @{$dbh->selectall_arrayref('EXPLAIN ' . $statement->sql, undef, @{$statement->params})};
                    like $plan, qr/Index Scan using shipments_\Q${field}\E_idx/, "$field $kind range plus ordered limit uses index naturally";
                    like $plan, qr/Index Cond:/, "$field $kind range is an index condition";
                    unlike $plan, qr/Sort/, "$field $kind avoids sort and column coercion";
                    my $index_condition = ( $plan =~ /(Index Cond:.*)/ )[0] // '';
                    unlike $index_condition, qr/\(due_epoch\)::numeric/, 'index condition keeps bigint storage';
                    note $statement->sql, ' ', JSON::PP->new->encode($statement->params), "\n", $plan;
                }
            }
        }
        $dbh->disconnect;
    };
}
done_testing;
