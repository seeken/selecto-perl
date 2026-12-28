use 5.034;
use strict;
use warnings;
use Test::More;
use DBI;
use B ();
use Selecto;
use lib 't/lib';
use TestPostgreSQL;
use TestSelecto;
my $x = 'Selecto::Expression';
my $domain = Selecto::Domain->parse({
    schema_version => 3,
    name => 'instant_review',
    label => 'instant review',
    source => {
        source_table => 'review_instants',
        rows => 'shared',
        primary_key => 'id',
        field_order => [qw(id aware epoch naive local_at computed)],
        columns => {
            id => {
                type => 'integer',
            },
            aware => {
                type => 'utc_datetime',
            },
            epoch => {
                type => 'epoch_datetime',
            },
            naive => {
                type => 'utc_datetime',
                storage => 'naive_utc',
            },
            local_at => {
                type => 'naive_datetime',
            },
            computed => {
                type => 'utc_datetime',
                computed => {kind => 'expression',
                expression => ['cast', ['field', 'naive'], 'utc_datetime']},
            },
        },
    },
});
for my $backend (qw(postgresql duckdb mysql mariadb sqlite)) {
    subtest "$backend offset admission" => sub {
        my $engine = Selecto::Engine->new(domain => $domain, adapter => Selecto->adapter($backend => dbh => TestSelecto::DBH->new));
        for my $value ('9223372036854775807', '-9223372036854775808') {
            my $st = eval { $engine->compile($engine->query->select('id')->where($x->eq('epoch', $value))) };
            ok $st, 'signed bigint endpoint remains admissible' or do { diag "$@"; next };
            my $param = $st->params->[0];
            ok B::svref_2object(\$param)->FLAGS & B::SVf_IOK, 'signed bigint endpoint has integer scalar flags';
            is "$param", $value, 'signed bigint endpoint binds exactly';
        }
        for my $suffix (' +0000', ' +00:00', ' UTC', 'Z', 'z', '+00', '+0000', '+00:00', '+00:00:00') {
            my $st = eval { $engine->compile($engine->query->select('id')->where($x->gte('epoch', "2026-12-01 05:00:00$suffix"))) };
            ok $st, "accepts $suffix" or diag "$@";
            is_deeply $st->params, [1796101200], 'UTC-only normalized epoch' if $st && $backend =~ /mysql|mariadb|sqlite/;
        }
        for my $suffix ('+5', ' America/Chicago', ' GMT', '+99:00', '+00:99', '+00:00:99', ' junk') {
            my $ok = eval { $engine->compile($engine->query->select('id')->where($x->gte('aware', "2026-12-01 05:00:00$suffix"))); 1 };
            ok !$ok && ref($@) && $@->code eq 'invalid_query', "refuses ambiguous/invalid zone $suffix";
        }
    };
}
for my $backend (qw(postgresql duckdb)) {
    subtest "$backend live regressions" => sub {
        my $dbh;
        if ($backend eq 'postgresql') {
            plan skip_all => 'PostgreSQL is not configured' unless TestPostgreSQL->configured;
            $dbh = TestPostgreSQL->connect;
        } else {
            plan skip_all => 'DBD::DuckDB is not installed' unless eval { require DBD::DuckDB; 1 };
            $dbh = DBI->connect('dbi:DuckDB:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0});
        }
        $dbh->do(q{SET TIME ZONE 'America/Chicago'});
        $dbh->do('CREATE TEMP TABLE review_instants(id INTEGER, aware TIMESTAMPTZ, epoch BIGINT, naive TIMESTAMP, local_at TIMESTAMP)');
        $dbh->do('INSERT INTO review_instants VALUES(?,?,?,?,?)', undef, @$_) for
            [1, '2026-12-01 00:00:00+00', 1796083200, '2026-12-01 00:00:00', '2026-12-01 08:00:00'],
            [2, '2026-12-01 05:00:00+00', 1796101200, '2026-12-01 05:00:00', '2026-12-01 08:00:00'],
            [3, '2026-12-01 10:00:00+00', 1796119200, '2026-12-01 10:00:00', '2026-12-01 08:00:00'],
            [4, '2026-12-01 00:00:01+00', 1796083201, '2026-12-01 00:00:01', '2026-12-01 08:00:00'];
        my $engine = Selecto::Engine->new(domain => $domain, adapter => Selecto->adapter($backend => dbh => $dbh));
        for my $zone (undef, 'Asia/Tokyo') {
            my $base = $engine->query->select('id')->order_by('id');
            $base = $base->use_timezone($zone) if defined $zone;
            for my $pair (['aware','epoch'], ['epoch','aware'], ['aware','naive'], ['naive','aware'], ['aware','local_at'], ['epoch','local_at'], ['epoch','naive'], ['naive','epoch'], ['local_at','aware'], ['local_at','epoch']) {
                my ($left, $right) = @$pair;
                my $tz = $zone // 'America/Chicago';
                my %sql = (aware => '(aware AT TIME ZONE ?)', epoch => '(TO_TIMESTAMP(epoch) AT TIME ZONE ?)',
                    naive => q{((naive AT TIME ZONE 'UTC') AT TIME ZONE ?)}, local_at => 'local_at');
                for my $op (qw(eq ne gt gte lt lte between)) {
                    my $operator = {eq=>'=', ne=>'<>', gt=>'>', gte=>'>=', lt=>'<', lte=>'<='}->{$op};
                    my @params = (($left eq 'local_at' ? () : ($tz)), ($right eq 'local_at' ? () : ($tz)));
                    my $native = "$sql{$left} " . ($op eq 'between' ? "BETWEEN $sql{$right} AND $sql{$right}" : "$operator $sql{$right}");
                    push @params, $tz if $op eq 'between' && $right ne 'local_at';
                    my $expected = $dbh->selectall_arrayref("SELECT id FROM review_instants WHERE $native ORDER BY id", undef, @params);
                    # The low-level expression constructor supports governed field bounds.
                    my $predicate = $op eq 'between' ? $x->new('between', $x->field($left), $x->field($right), $x->field($right)) : $x->$op($left, $x->field($right));
                    my $q = $base->where($predicate);
                    my $st = eval { $engine->compile($q) };
                    ok $st, "$left $op $right compiles" or do { diag "$@"; next };
                    like $st->sql, qr/WHERE /, 'field comparison compiles';
                    my $got = eval { $engine->all($q)->{rows} };
                    is_deeply $got, $expected, "$left $op $right in " . ($zone // 'session') or diag "$@\n" . $st->sql;
                }
            }
        }
        my $base = $engine->query->select('id')->order_by('id');
        is_deeply eval { $engine->all($base->where($x->gte('computed', '2026-12-01T05:00:00Z')))->{rows} }, [[2],[3]], 'computed naive UTC retains instant interpretation' or diag "$@";
        for my $direction (qw(asc desc)) {
            my $q = $engine->query->select('aware', $x->row_number(order_by => [['aware', $direction]])->as('rn'))->group_by('aware')->order_by('aware', $direction);
            my $got = eval { $engine->all($q)->{rows} };
            ok $got && @$got == 4, "grouped window $direction executes" or diag "$@";
            is_deeply [map {0 + $_->[1]} @{$got // []}], [1,2,3,4], 'window follows grouped expression';
        }
        for my $suffix (' +0000', ' +00:00', ' UTC', 'Z', 'z', '+00', '+0000', '+00:00', '+00:00:00') {
            for my $field (qw(aware epoch naive)) {
                is_deeply eval { $engine->all($base->use_timezone('Asia/Tokyo')->where($x->gte($field, "2026-12-01 05:00:00$suffix")))->{rows} },
                    [[2],[3]], "$field $suffix is an instant" or diag "$@";
            }
        }
        for my $case ([gt=>'1796083200.999999', [[2],[3],[4]]], [eq=>'1796083200.9999999', []], [gt=>1796083200.5, [[2],[3],[4]]]) {
            my ($op,$bound,$want) = @$case;
            is_deeply eval { $engine->all($base->where($x->$op('epoch',$bound)))->{rows} }, $want, "$op exact epoch $bound" or diag "$@";
        }
        for my $bound ('1796083200.12345678901234567890123456789', '2026-12-01T00:00:00.9999999Z', '2026-12-01T00:00:00.9999999') {
            my $ok = eval { $engine->compile($base->where($x->eq('epoch', $bound))); 1 };
            if ($backend eq 'postgresql' && $bound !~ /T/) {
                ok $ok, 'PostgreSQL admits arbitrary exact decimal scale';
            } else {
                ok !$ok && ref($@) && $@->code eq 'invalid_query', 'unrepresentable precision refused before execution';
            }
        }
        for my $bound ('9223372036854775808.5', '-9223372036854775808.5') {
            my $ok = eval { $engine->compile($base->where($x->gt('epoch', $bound))); 1 };
            ok !$ok && ref($@) && $@->code eq 'invalid_query', 'out-of-range fractional guard refuses cleanly';
        }
        $dbh->disconnect;
    };
}
done_testing;
