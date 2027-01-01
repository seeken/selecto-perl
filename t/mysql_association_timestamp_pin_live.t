use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use JSON::PP ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Engine;
use Selecto::Domain;
use Selecto::Expression;

# An association's or bridge's fixed `where` pin is domain-authored
# scope. A stored function can switch time_zone and back within one MySQL
# statement, so a pin on a TIMESTAMP column compared with a datetime literal
# would be evaluated under whatever zone is current for that row. Such pins
# compare UNIX_TIMESTAMP(col) with the literal's UTC epoch, like host
# comparisons; DATETIME pins compile as before.
my $x = 'Selecto::Expression';
my @backends;
for my $spec (['mysql', 'SELECTO_PERL_TEST_MYSQL_URL'], ['mariadb', 'SELECTO_PERL_TEST_MARIADB_URL']) {
    my ($kind, $env) = @$spec;
    next unless defined($ENV{$env}) && $ENV{$env} ne '' && eval { require DBD::MariaDB; require Selecto::Certification; 1 };
    push @backends, [$kind, sub {
        my ($dsn, $user, $password) = Selecto::Certification::_connection_parts($ENV{$env}, $kind);
        my $dbh = DBI->connect($dsn, $user, $password, {RaiseError => 1, PrintError => 0, AutoCommit => 1,
            mariadb_client_found_rows => 1});
        $dbh->do(q{SET time_zone = '+00:00'});
        return $dbh;
    }];
}
plan skip_all => 'no MySQL or MariaDB test database' unless @backends;

my $json = JSON::PP->new->canonical;
sub relation {
    my ($table, $primary_key, %columns) = @_;
    return {
        source_table => $table,
        rows => 'shared',
        primary_key => $primary_key,
        field_order => [sort keys %columns],
        columns => {
            map { ($_ => ref($columns{$_}) ? $columns{$_} : {type => $columns{$_}}) } keys %columns,
        },
    };
}
sub outcome {
    my ($code) = @_;
    my $value = eval { $code->() };
    return defined($value) ? "ok $value" : blessed($@) ? $@->code . '/' . ((ref($@->details) eq 'HASH' ? $@->details->{reason} : undef) // '') : "died: $@";
}

my $pin = '2023-12-31T22:00:00';
for my $backend (@backends) {
    my ($name, $connect) = @$backend;
    for my $type (qw(TIMESTAMP DATETIME)) {
        my $dbh = $connect->();
        $dbh->do("DROP VIEW IF EXISTS $_") for qw(selecto_atp_acc);
        $dbh->do("DROP TABLE IF EXISTS $_") for qw(selecto_atp_items selecto_atp_acc_base selecto_atp_bridge);
        $dbh->do('DROP FUNCTION IF EXISTS selecto_atp_fn');
        $dbh->do('CREATE TABLE selecto_atp_items (id INT PRIMARY KEY, acc_id INT) ENGINE=InnoDB');
        $dbh->do("CREATE TABLE selecto_atp_acc_base (id INT NOT NULL, item_id INT, at $type NULL, label VARCHAR(40)) ENGINE=InnoDB");
        $dbh->do("CREATE TABLE selecto_atp_bridge (item_id INT, acc_id INT, bat $type NULL) ENGINE=InnoDB");
        $dbh->do(q{INSERT INTO selecto_atp_items VALUES (1, 101)});
        # 22:00 UTC is the pinned instant; 03:00 UTC is what the pin's text
        # means under -05:00.
        my @rows = ([1, 'mine', $pin], [2, 'OUT', '2024-01-01 03:00:00'], [3, 'other', '2023-12-31 20:00:00']);
        for my $row (@rows) {
            my ($n, $label, $at) = @$row;
            $dbh->do('INSERT INTO selecto_atp_acc_base VALUES (?, ?, ?, ?)', undef, 101, 1, $at, $label);
            $dbh->do('INSERT INTO selecto_atp_acc_base VALUES (?, ?, ?, ?)', undef, 300 + $n, 9, $pin, "b-$label");
            $dbh->do('INSERT INTO selecto_atp_bridge VALUES (?, ?, ?)', undef, 1, 300 + $n, $at);
        }
        $dbh->do(q{CREATE FUNCTION selecto_atp_fn(l VARCHAR(40)) RETURNS VARCHAR(40) DETERMINISTIC NO SQL
            BEGIN IF @selecto_arm = 1 AND l IN ('mine', 'b-mine') THEN SET time_zone = '-05:00'; END IF;
            IF @selecto_arm = 1 AND l IN ('other', 'b-other') THEN SET time_zone = '+00:00'; END IF; RETURN l; END});
        $dbh->do('CREATE VIEW selecto_atp_acc AS SELECT id, item_id, at, selecto_atp_fn(label) AS label FROM selecto_atp_acc_base');
        my $source = relation('selecto_atp_items', 'id', id => 'integer', acc_id => 'integer',
            has_a => {type => 'boolean', computed => {kind => 'predicate', expression => ['exists', 'c']}});
        $source->{associations} = {
            a => {to => 'acc', on => {acc_id => 'id'}, join => 'left', cardinality => 'one', where => [['eq', 'at', $pin]]},
            c => {to => 'acc', on => {id => 'item_id'}, join => 'left', cardinality => 'many', where => [['eq', 'at', $pin]]},
            tb => {to => 'acc', join => 'left', cardinality => 'many',
                through => {schema => 'bridge', from => {id => 'item_id'}, to => {acc_id => 'id'}, where => [['eq', 'bat', $pin]]}},
        };
        my $domain = Selecto::Domain->parse({
            schema_version => 3,
            name => 'TimestampPins',
            source => $source,
            schemas => {
                acc => relation('selecto_atp_acc', 'id', id => 'integer', item_id => 'integer', at => 'naive_datetime',
                    label => 'string'),
                bridge => relation('selecto_atp_bridge', [qw(item_id acc_id)],
                    item_id => 'integer', acc_id => 'integer', bat => 'naive_datetime'),
            },
        });
        my $engine = Selecto::Engine->new(adapter => Selecto->adapter($name => (dbh => $dbh)), domain => $domain);
        my $q = $engine->query;
        my @cases = (
            ['join', $q->select('id', 'a.label'), 'mine'],
            ['to-many join', $q->select('id', 'c.label'), 'mine'],
            ['collection', $q->select('id', $x->related_collection('c', ['label'])), '[{"label":"mine"}]'],
            ['association_exists', $q->select('id', 'has_a'), 1],
            ['through bridge', $q->select('id', 'tb.label'), 'b-mine'],
            ['retarget in', $q->retarget('a', strategy => 'in')->select('id', 'label'), 'mine'],
            ['retarget exists', $q->retarget('c', strategy => 'exists')->select('id', 'label'), 'mine'],
            ['through bridge retarget', $q->retarget('tb', strategy => 'in')->select('id', 'label'), 'b-mine'],
        );
        for my $case (@cases) {
            my ($label, $query, $want) = @$case;
            my $sql = $engine->compile($query)->sql;
            my $column = $label =~ /bridge/ ? 'bat' : 'at';
            if ($type eq 'TIMESTAMP') {
                like($sql, qr/ELSE UNIX_TIMESTAMP\(`[^`]+`\.`$column`\) = CAST\(\? AS DECIMAL\(24,6\)\)/,
                    "$name $type $label: the pin compares by epoch");
            } else {
                unlike($sql, qr/UNIX_TIMESTAMP/, "$name $type $label: a DATETIME pin compiles as before");
            }
            my $read = sub {
                return join ' ', sort map {
                    my $value = $_->[-1];
                    $value = $json->decode($value) if defined($value) && !ref($value) && $value =~ /\A\[/;
                    ref($value) ? $json->encode($value) : $value // 'null';
                } @{$engine->all($query)->{rows}};
            };
            $dbh->do('SET @selecto_arm = 0');
            is(outcome($read), "ok $want", "$name $type $label: the pin selects its own row");
            next unless $type eq 'TIMESTAMP';
            # Switched and switched back within the statement: whatever the
            # rows' evaluation order, the epoch compare cannot admit OUT.
            $dbh->do('SET @selecto_arm = 1');
            my $armed = outcome($read);
            $dbh->do('SET @selecto_arm = 0');
            unlike($armed, qr/OUT/, "$name $type $label: a zone switched mid-statement cannot widen the pin ($armed)");
            $dbh->do(q{SET time_zone = '+00:00'});
        }
        if ($type eq 'TIMESTAMP') {
            # A v3 UTC pin with an explicit offset reaches the same physical column.
            my $items = relation('selecto_atp_items', 'id', id => 'integer', acc_id => 'integer');
            $items->{associations} = {
                a => {to => 'acc', on => {acc_id => 'id'}, join => 'left', cardinality => 'one',
                    where => [['eq', 'at', '2024-01-01T00:00:00+02:00']]},
            };
            my $offset = Selecto::Domain->parse({
                schema_version => 3,
                name => 'OffsetPin',
                source => $items,
                schemas => {
                    acc => relation('selecto_atp_acc', 'id', id => 'integer', at => 'utc_datetime', label => 'string'),
                },
            });
            my $clock = Selecto::Engine->new(adapter => Selecto->adapter($name => (dbh => $dbh)), domain => $offset);
            my $query = $clock->query->select('id', 'a.label');
            like($clock->compile($query)->sql, qr/ELSE UNIX_TIMESTAMP\(`[^`]+`\.`at`\) = CAST\(\? AS DECIMAL\(24,6\)\)/,
                "$name: an offset pin compares by epoch too");
            is_deeply($clock->all($query)->{rows}, [[1, 'mine']], "$name: the offset pin selects the same instant");
            $dbh->do('SET @selecto_arm = 1');
            my $armed = $clock->all($query)->{rows};
            $dbh->do('SET @selecto_arm = 0');
            $dbh->do(q{SET time_zone = '+00:00'});
            is_deeply($armed, [[1, 'mine']], "$name: a zone switch cannot widen the offset pin");
        }
        # A name shared with the root still means the local column. Give
        # the two columns opposite storage types to catch a lookup on the root.
        my $owner_type = $type eq 'TIMESTAMP' ? 'DATETIME' : 'TIMESTAMP';
        $dbh->do("ALTER TABLE selecto_atp_items ADD COLUMN at $owner_type NULL, ADD COLUMN site VARCHAR(8)");
        $dbh->do(q{UPDATE selecto_atp_items SET at = ?, site = 'MINE'}, undef, $pin);
        my $probe = sub {
            my ($condition) = @_;
            my $items = relation('selecto_atp_items', 'id', id => 'integer', acc_id => 'integer',
                at => 'naive_datetime', site => 'string');
            $items->{associations} = {
                a => {to => 'acc', on => {acc_id => 'id'}, join => 'left', cardinality => 'one',
                    where => [$condition]},
            };
            my $contract = Selecto::Domain->parse({
                schema_version => 3,
                name => 'LocalPins',
                source => $items,
                schemas => {
                    acc => relation('selecto_atp_acc_base', 'id', id => 'integer', at => 'naive_datetime',
                        label => 'string'),
                },
            });
            my $reader = Selecto::Engine->new(adapter => Selecto->adapter($name => (dbh => $dbh)), domain => $contract);
            return ($reader, $reader->query->select('id', 'a.label'));
        };
        my ($local, $by_time) = $probe->(['eq', 'at', $pin]);
        my $local_sql = $local->compile($by_time)->sql;
        if ($type eq 'TIMESTAMP') {
            like($local_sql, qr/ELSE UNIX_TIMESTAMP\(`j_a`\.`at`\)/, "$name: only the target stores a TIMESTAMP");
        } else {
            unlike($local_sql, qr/UNIX_TIMESTAMP/, "$name: a TIMESTAMP on the root does not change a DATETIME pin");
        }
        is_deeply($local->all($by_time)->{rows}, [[1, 'mine']], "$name $type: the pin uses the target's clock");

        my ($pair, $by_pair) = $probe->(['eq', 'at', ['this', 'at']]);
        is(outcome(sub { $pair->compile($by_pair)->sql }), 'query_rule_not_evaluable/timestamp_operator',
            "$name $type: a TIMESTAMP on either side of a column pair cannot use a wall-clock comparison");

        my ($sites, $by_site) = $probe->(['eq', 'label', ['this', 'site']]);
        is_deeply($sites->all($by_site)->{rows}, [[1, undef]], "$name: a differently cased site is not a match");
        $dbh->do(q{UPDATE selecto_atp_items SET site = 'mine'});
        is_deeply($sites->all($by_site)->{rows}, [[1, 'mine']], "$name: an identical site matches");

        # The parent of a nested collection is the intermediate table,
        # whose same-named clock is the opposite type to the root's.
        $dbh->do('ALTER TABLE selecto_atp_bridge ADD COLUMN wall DATETIME NULL');
        $dbh->do('UPDATE selecto_atp_bridge SET wall = ?', undef, $pin);
        my $items = relation('selecto_atp_items', 'id', id => 'integer', at => 'naive_datetime');
        my $accounts = relation('selecto_atp_acc_base', 'id', id => 'integer', item_id => 'integer',
            at => 'naive_datetime', label => 'string');
        $items->{associations} = {
            accounts => {to => 'acc', on => {id => 'item_id'}, join => 'left', cardinality => 'many'},
        };
        $accounts->{associations} = {
            entries => {to => 'entries', on => {item_id => 'item_id'}, join => 'left', cardinality => 'many',
                where => [['eq', 'wall', ['this', 'at']]]},
        };
        my $tree = Selecto::Domain->parse({
            schema_version => 3,
            name => 'NestedClocks',
            source => $items,
            schemas => {
                acc => $accounts,
                entries => relation('selecto_atp_bridge', [qw(item_id acc_id)],
                    item_id => 'integer', acc_id => 'integer', wall => 'naive_datetime'),
            },
        });
        my $nested = Selecto::Engine->new(adapter => Selecto->adapter($name => (dbh => $dbh)), domain => $tree);
        my $query = $nested->query->select('id', $x->related_collection('accounts', [
            'label', {key => 'entries', expression => $x->related_collection('accounts.entries', ['acc_id'])}
        ]));
        if ($type eq 'TIMESTAMP') {
            is(outcome(sub { $nested->compile($query)->sql }), 'query_rule_not_evaluable/timestamp_operator',
                "$name: the TIMESTAMP on the nested owner is refused");
        } else {
            my $rows = $nested->all($query)->{rows};
            my $groups = $rows->[0][1];
            $groups = $json->decode($groups) unless ref($groups);
            my %counts = map { $_->{label} => scalar @{$_->{entries}} } @$groups;
            is_deeply(\%counts, {mine => 3, OUT => 0, other => 0},
                "$name: a TIMESTAMP on the root leaves a nested DATETIME pair alone");
        }

        $dbh->do('DROP VIEW IF EXISTS selecto_atp_acc');
        $dbh->do('DROP FUNCTION IF EXISTS selecto_atp_fn');
        $dbh->do("DROP TABLE IF EXISTS $_") for qw(selecto_atp_items selecto_atp_acc_base selecto_atp_bridge);
        $dbh->disconnect;
    }
}
done_testing;
