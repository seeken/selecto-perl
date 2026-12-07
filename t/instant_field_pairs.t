use 5.034;
use strict;
use warnings;
use Test::More;
use DBI;
use Selecto;
use lib 't/lib';
use TestSelecto;
use TestPostgreSQL;
use InstantFieldMatrix;

my $x = 'Selecto::Expression';
for my $backend (qw(postgresql duckdb sqlite mysql mariadb)) {
    subtest "$backend exhaustive field matrix" => sub {
        my $live = $backend !~ /mysql|mariadb/;
        my $dbh;
        if ($backend eq 'postgresql') {
            plan skip_all => 'PostgreSQL is not configured' unless TestPostgreSQL->configured;
            $dbh = TestPostgreSQL->connect;
        } elsif ($live) {
            plan skip_all => 'DBD::DuckDB is not installed'
              if $backend eq 'duckdb' && !eval { require DBD::DuckDB; 1 };
            $dbh = DBI->connect('dbi:' . ($backend eq 'duckdb' ? 'DuckDB' : 'SQLite') . ':dbname=:memory:',
                '', '', {RaiseError => 1, PrintError => 0});
        } else {
            $dbh = TestSelecto::DBH->new;
        }
        InstantFieldMatrix::setup($backend, $dbh) if $live;
        my $engine = Selecto::Engine->new(domain => InstantFieldMatrix::domain(),
            adapter => Selecto->adapter($backend => dbh => $dbh));
        my $zoned = $backend =~ /postgresql|duckdb/;
        for my $zone (undef, 'Asia/Tokyo') {
            my $base = $engine->query->select('id')->order_by('id')->as_of('2026-12-05');
            $base = $base->use_timezone($zone) if defined $zone;
            for my $left (@InstantFieldMatrix::FIELDS) {
                for my $right (@InstantFieldMatrix::FIELDS) {
                    for my $op (qw(eq ne gt gte lt lte between)) {
                        my $label = ($zone // 'session') . " $left $op $right";
                        my $q = $base->where(InstantFieldMatrix::predicate($left, $op, $right));
                        my $st = eval { $engine->compile($q) };
                        my $error = $@;
                        # Main refuses computed values on MySQL/MariaDB and
                        # non-UTC instant rendering on UTC-only adapters.
                        my $refused = (!$zoned && defined($zone)
                            && ($left !~ /\A(?:local_at|day_on)\z/ || $right !~ /\A(?:local_at|day_on)\z/))
                          || (!$live && "$left $right" =~ /instant/);
                        if ($refused) {
                            ok !$st && ref($error) && $error->code eq 'unsupported_feature',
                              "$label refuses cleanly as main does";
                            next;
                        }
                        ok $st, "$label compiles" or do { diag "$error"; next };
                        my ($where, $params) = InstantFieldMatrix::oracle($backend, $left, $op, $right,
                            $zoned ? ($zone // 'America/Chicago') : 'UTC');
                        my $sql_where = ($st->sql =~ / WHERE (.*?) ORDER BY /)[0];
                        if ($left eq $right && $left =~ /\A(?:aware|epoch|naive)\z/
                            && ($backend ne 'sqlite' || $left eq 'epoch')) {
                            my $quote = $backend =~ /mysql|mariadb/ ? '`' : '"';
                            my $col = "$quote" . "s0$quote.$quote$left$quote";
                            my $operator = {eq => '=', ne => '<>', gt => '>', gte => '>=', lt => '<', lte => '<='}->{$op};
                            is $sql_where, $op eq 'between' ? "$col BETWEEN $col AND $col" : "$col $operator $col",
                              "$label uses matching raw storage";
                            is_deeply $st->params, [], "$label needs no zone parameters";
                        } else {
                            is $sql_where, $where, "$label renders both operands like main";
                            is_deeply $st->params, $params, "$label keeps main's parameter order";
                        }
                        if ($live) {
                            my $expected = $dbh->selectall_arrayref(
                                'SELECT "s0"."id" FROM "instant_field_pairs" AS "s0" WHERE '
                                  . $where . ' ORDER BY "s0"."id"', undef, @$params);
                            my $got = eval { $engine->all($q)->{rows} };
                            is_deeply $got, $expected, "$label returns main's rows" or diag "$@";
                        }
                    }
                }
            }
            for my $field (qw(aware epoch naive)) {
                for my $op (qw(eq ne gt gte lt lte between)) {
                    my $peer = $field . '_peer';
                    my $q = $base->where(InstantFieldMatrix::predicate($field, $op, $peer));
                    my $st = eval { $engine->compile($q) };
                    if (!$zoned && defined($zone)) {
                        ok !$st && ref($@) && $@->code eq 'unsupported_feature', 'raw pair still validates request zone';
                        next;
                    }
                    ok $st, 'distinct stored fields compile' or do { diag "$@"; next };
                    my ($oracle, $params) = InstantFieldMatrix::oracle($backend, $field, $op, $peer,
                        $zoned ? ($zone // 'America/Chicago') : 'UTC');
                    my $where = $oracle;
                    if ($backend ne 'sqlite' || $field eq 'epoch') {
                        my $quote = $backend =~ /mysql|mariadb/ ? '`' : '"';
                        my $col = "$quote" . "s0$quote.$quote$field$quote";
                        my $rhs = "$quote" . "s0$quote.$quote$peer$quote";
                        my $operator = {eq => '=', ne => '<>', gt => '>', gte => '>=', lt => '<', lte => '<='}->{$op};
                        $where = $op eq 'between' ? "$col BETWEEN $rhs AND $rhs" : "$col $operator $rhs";
                        $params = [];
                    }
                    is(($st->sql =~ / WHERE (.*?) ORDER BY /)[0], $where, 'matching storage respects adapter normalization');
                    is_deeply $st->params, $params, 'matching storage keeps expected parameters';
                    if ($live) {
                        my ($oracle_where, $oracle_params) = InstantFieldMatrix::oracle($backend, $field, $op, $peer,
                            $zoned ? ($zone // 'America/Chicago') : 'UTC');
                        my $expected = $dbh->selectall_arrayref('SELECT "s0"."id" FROM "instant_field_pairs" AS "s0" WHERE '
                            . $oracle_where . ' ORDER BY "s0"."id"', undef, @$oracle_params);
                        is_deeply eval { $engine->all($q)->{rows} }, $expected, 'matching storage preserves main rows and null semantics';
                    }
                }
            }
            for my $case (InstantFieldMatrix::between_cases()) {
                my ($label, $value, $low, $high) = @$case;
                my $q = $base->where($x->new('between', $value, $low, $high));
                my $st = eval { $engine->compile($q) };
                if (!$zoned && defined($zone)) {
                    ok !$st && ref($@) && $@->code eq 'unsupported_feature', "$label refuses unsupported Tokyo rendering";
                    next;
                }
                ok $st, "$label compiles" or do { diag "$@"; next };
                my ($where, $params) = InstantFieldMatrix::oracle($backend, $value, 'between', $low,
                    $zoned ? ($zone // 'America/Chicago') : 'UTC', $high);
                is(($st->sql =~ / WHERE (.*?) ORDER BY /)[0], $where, "$label renders every operand like main");
                is_deeply $st->params, $params, "$label keeps main literal and zone parameters";
                if ($live) {
                    my $expected = $dbh->selectall_arrayref('SELECT "s0"."id" FROM "instant_field_pairs" AS "s0" WHERE '
                        . $where . ' ORDER BY "s0"."id"', undef, @$params);
                    is_deeply eval { $engine->all($q)->{rows} }, $expected, "$label returns main rows";
                }
            }
            # Different low/high kinds must choose one representation for all
            # operands, including when the low happens to match the value.
            for my $left (@InstantFieldMatrix::FIELDS) {
                for my $high (@InstantFieldMatrix::FIELDS) {
                    next if $left eq $high;
                    my $q = $base->where(InstantFieldMatrix::predicate($left, 'between', $left, $high));
                    my $st = eval { $engine->compile($q) };
                    if (!$st) {
                        ok ref($@) && $@->code eq 'unsupported_feature', 'mixed BETWEEN refuses cleanly';
                        next;
                    }
                    my ($where, $params) = InstantFieldMatrix::oracle($backend, $left, 'between', $left,
                        $zoned ? ($zone // 'America/Chicago') : 'UTC', $high);
                    is(($st->sql =~ / WHERE (.*?) ORDER BY /)[0], $where, 'mixed BETWEEN renders all three operands');
                    is_deeply $st->params, $params, 'mixed BETWEEN keeps parameter order';
                    if ($live) {
                        my $expected = $dbh->selectall_arrayref('SELECT "s0"."id" FROM "instant_field_pairs" AS "s0" WHERE '
                            . $where . ' ORDER BY "s0"."id"', undef, @$params);
                        is_deeply eval { $engine->all($q)->{rows} }, $expected, 'mixed BETWEEN matches main';
                    }
                }
            }
        }
        # This low-severity grammar decision must hold for every instant
        # representation, independently of the field-to-field matrix.
        for my $field (qw(aware epoch naive)) {
            for my $bound ('2026-12-01Z', '2026-12-01z', '2026-12-01 UTC', '2026-12-01+00', '2026-12-01T05') {
                my $q = $engine->query->select('id')->where($x->gte($field, $bound));
                my $st = eval { $engine->compile($q) };
                ok !$st && ref($@) && $@->code eq 'invalid_query', "$field refuses date-only zone/hour-only $bound";
            }
        }
        $dbh->disconnect if $live;
    };
}
done_testing;
