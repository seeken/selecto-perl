use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Engine;
use Selecto::Domain;
use Selecto::Expression;
use Selecto::Write ();
use Selecto::API::EngineHandler ();

# MySQL-family scoped-write regressions, with
# PostgreSQL's answers as the oracle:
# - host, trusted and required ranges, BETWEEN and prefix/substring/suffix
#   matches on a text scope column compare bytes ('t1' never matches 'T1',
#   'tı', and only a byte prefix matches 't1 '); caller filters keep the
#   server's collation;
# - a text match on a TIMESTAMP scope column is refused (it reads the text
#   in the session zone, which a function can switch mid-statement);
# - a zero date compares in TIMESTAMP scope exactly as the server compares it;
# - a stream on a mariadb_use_result handle works;
# - caller write predicates on TIMESTAMP columns keep the server's semantics.
my $x = 'Selecto::Expression';
my @backends;
for my $spec (['mysql', 'SELECTO_PERL_TEST_MYSQL_URL'], ['mariadb', 'SELECTO_PERL_TEST_MARIADB_URL']) {
    my ($kind, $env) = @$spec;
    next unless defined($ENV{$env}) && $ENV{$env} ne '' && eval { require DBD::MariaDB; require Selecto::Certification; 1 };
    push @backends, [$kind, sub {
        my (%extra) = @_;
        my ($dsn, $user, $password) = Selecto::Certification::_connection_parts($ENV{$env}, $kind);
        my $dbh = DBI->connect($dsn, $user, $password, {RaiseError => 1, PrintError => 0, AutoCommit => 1,
            mariadb_client_found_rows => 1, %extra});
        $dbh->do(q{SET time_zone = '+00:00'});
        return $dbh;
    }];
}
plan skip_all => 'no MySQL or MariaDB test database' unless @backends;

sub outcome {
    my ($code) = @_;
    my $value = eval { $code->() };
    return 'ok ' . (ref($value) eq 'ARRAY' ? join(',', @$value) : $value // '') if !$@;
    return blessed($@) && $@->can('code') ? $@->code . '/' . ((ref($@->details) eq 'HASH' ? $@->details->{reason} : undef) // '') : "died: $@";
}

for my $backend (@backends) {
    my ($name, $connect) = @$backend;
    my $dbh = $connect->();

    # the bridge of a through association.
    $dbh->do('DROP TABLE IF EXISTS ' . join(', ', qw(sse_items sse_link sse_acc)));
    $dbh->do('CREATE TABLE sse_items (id INT PRIMARY KEY, org_key VARCHAR(8)) ENGINE=InnoDB');
    $dbh->do(q{INSERT INTO sse_items VALUES (1, 't1'), (2, 't2')});
    $dbh->do('CREATE TABLE sse_acc (id INT PRIMARY KEY, label VARCHAR(20)) ENGINE=InnoDB');
    $dbh->do(q{INSERT INTO sse_acc VALUES (10, 't1-acc'), (20, 't2-SECRET')});
    $dbh->do('CREATE TABLE sse_link (item_id INT, acc_id INT) ENGINE=InnoDB');
    $dbh->do('INSERT INTO sse_link VALUES (1, 10), (2, 20)');
    my $bridge = Selecto::Engine->new(adapter => Selecto->adapter($name => (dbh => $dbh)), domain => Selecto::Domain->parse({
        schema_version => 3,
        name => 'Bridge',
        source => {
            source_table => 'sse_items',
            primary_key => 'id',
            rows => { tenant => 'org_key' },
            field_order => [qw(id org_key)],
            columns => {
                id => {
                    type => 'integer',
                },
                org_key => {
                    type => 'string',
                },
            },
            associations => {
                accs => {
                    to => 'acc',
                    on => { id => 'id' },
                    join => 'left',
                    cardinality => 'many',
                    through => {table => 'sse_link', owner_key => 'item_id', related_key => 'acc_id'},
                },
            },
        },
        schemas => {
            acc => {
                source_table => 'sse_acc',
                rows => 'shared',
                primary_key => 'id',
                field_order => [qw(id label)],
                columns => {
                    id => {
                        type => 'integer',
                    },
                    label => {
                        type => 'string',
                    },
                },
            },
            link => {
                source_table => 'sse_link',
                rows => 'shared',
                primary_key => 'item_id',
                field_order => [qw(item_id acc_id)],
                columns => {
                    item_id => {
                        type => 'integer',
                    },
                    acc_id => {
                        type => 'integer',
                    },
                },
            },
        },
    }))->with_scope(tenant => 't1');
    my $labels = sub { [map { $_->[1] // 'null' } @{$bridge->all($bridge->query->select('id', 'accs.label')->order_by('id'))->{rows}}] };
    my $streamed = sub {
        my $s = $bridge->stream($bridge->query->select('id', 'accs.label')->order_by('id'));
        my @rows; while (my $r = $s->next) { push @rows, $r->[1] } \@rows;
    };
    is(outcome($labels), 'ok t1-acc', "$name: the bridged read sees its own rows");
    is(outcome($streamed), q{ok t1-acc}, "$name: and so does a stream");

    # Scope exactness.
    $dbh->do('DROP TABLE IF EXISTS sse_rows');
    $dbh->do('CREATE TABLE sse_rows (id INT PRIMARY KEY, org_key VARCHAR(8), ts TIMESTAMP NULL, note VARCHAR(10)) ENGINE=InnoDB');
    $dbh->do(q{INSERT INTO sse_rows VALUES (1, 't1', '2024-06-01 00:00:00', 'n'), (2, 'T1', '2024-06-02 00:00:00', 'n'),
        (3, 't1 ', '2024-06-03 00:00:00', 'n'), (4, 'tı', '2024-06-04 00:00:00', 'n')});
    my $domain = sub {
        my ($required, @write) = @_;
        my $d = Selecto::Domain->parse({
            schema_version => 3,
            name => 'Rows',
            source => {
                source_table => 'sse_rows',
                rows => 'shared',
                primary_key => 'id',
                field_order => [qw(id org_key ts note)],
                columns => {
                    id => {
                        type => 'integer',
                    },
                    org_key => {
                        type => 'string',
                    },
                    ts => {
                        type => 'utc_datetime',
                    },
                    note => {
                        type => 'string',
                    },
                },
            },
            @write,
        });
        return defined($required) ? $d->with_required_predicate($required) : $d;
    };
    my $ids = sub {
        my ($required, $filter) = @_;
        my $engine = Selecto::Engine->new(adapter => Selecto->adapter($name => (dbh => $dbh)), domain => $domain->($required));
        my $query = $engine->query->select('id')->order_by('id');
        $query = $query->where($filter) if $filter;
        return outcome(sub { [map { $_->[0] } @{$engine->all($query)->{rows}}] });
    };
    my %cases = (
        'between' => [$x->between('org_key', 't1', 't1'), '1'],
        'gte and lte' => [$x->all($x->gte('org_key', 't1'), $x->lte('org_key', 't1')), '1'],
        'starts_with' => [$x->starts_with('org_key', 't1'), '1,3'],
        'text_contains' => [$x->text_contains('org_key', 't1'), '1,3'],
        'ends_with' => [$x->ends_with('org_key', 't1'), '1'],
        'not starts_with' => [$x->not($x->starts_with('org_key', 't1')), '2,4'],
    );
    for my $label (sort keys %cases) {
        is($ids->($cases{$label}[0]), "ok $cases{$label}[1]", "$name required $label compares bytes");
    }
    is($ids->($x->starts_with_ci('org_key', 't1')), 'query_rule_not_evaluable/inexact_text',
        "$name: a case-insensitive scope match is refused");
    like($ids->(undef, $x->starts_with('org_key', 't1')), qr/\Aok 1,2,3/, "$name: a caller prefix keeps the server's collation");
    is($ids->($x->starts_with('ts', '2024-06-01')), 'query_rule_not_evaluable/timestamp_operator',
        "$name: a text match on a TIMESTAMP scope column is refused");
    is($ids->($x->text_contains('ts', '06-01')), 'query_rule_not_evaluable/timestamp_operator',
        "$name: so is a substring match");
    is($ids->(undef, $x->starts_with('ts', '2024-06-01')), 'ok 1', "$name: a caller text match on a TIMESTAMP keeps working");
    is($ids->($x->gte('ts', '2024-06-02')), 'ok 2,3,4', "$name: a TIMESTAMP scope range still compares by epoch");
    # any other use of a TIMESTAMP scope column (a cast, a computed value
    # built on it) renders it in the session zone: refused; a NULL test works.
    {
        my $computed = Selecto::Domain->parse({
            schema_version => 3,
            name => 'Computed',
            source => {
                source_table => 'sse_rows',
                rows => 'shared',
                primary_key => 'id',
                field_order => [qw(id ts as_text)],
                columns => {
                    id => {
                        type => 'integer',
                    },
                    ts => {
                        type => 'utc_datetime',
                    },
                    as_text => {
                        type => 'string',
                        computed => {kind => 'expression', expression => ['cast', ['field', 'ts'], 'string']},
                    },
                },
            },
        });
        my $read = sub {
            my ($domain) = @_;
            my $engine = Selecto::Engine->new(adapter => Selecto->adapter($name => (dbh => $dbh)), domain => $domain);
            return outcome(sub { [map { $_->[0] } @{$engine->all($engine->query->select('id')->order_by('id'))->{rows}}] });
        };
        is($read->($computed->with_required_predicate($x->gte('as_text', '2024-06-02'))), 'query_rule_not_evaluable/timestamp_operator',
            "$name: a computed value over a TIMESTAMP scope column is refused");
        is($read->($computed->with_required_predicate($x->not_null('ts'))), 'ok 1,2,3,4', "$name: a NULL test on it still works");
        my $engine = Selecto::Engine->new(adapter => Selecto->adapter($name => (dbh => $dbh)), domain => $computed);
        like(outcome(sub { [map { $_->[0] } @{$engine->all($engine->query->select('id')->where($x->gte('as_text', '2024-06-02'))->order_by('id'))->{rows}}] }),
            qr/\Aok /, "$name: a caller filter on it keeps working");
    }

    # caller write predicates keep native semantics.
    my $writer = Selecto::Engine->new(adapter => Selecto->adapter($name => (dbh => $dbh)), domain => $domain->(undef,
        writes => {operations => {update => {enabled => 1, bulk => 1, expected_cardinality => 'many'}}, fields => {note => {updatable => 1}}}));
    my $update = sub { my ($predicate) = @_; outcome(sub { $writer->execute_write(Selecto::Write::Command->new(operation => 'update',
        relation => 'sse_rows', assignments => {note => 'u'}, predicate => $predicate))->affected_rows }) };
    is($update->($x->lt('ts', '2024-6-2')), 'ok 1', "$name: a caller write predicate takes the server's literal forms");
    unlike($update->($x->eq('ts', undef)), qr/timestamp_literal/, "$name: and its own NULL comparison");
    unlike($writer->adapter->preview_write(Selecto::Write::Command->new(operation => 'update', relation => 'sse_rows',
        assignments => {note => 'u'}, predicate => $x->lt('ts', '2024-06-02')))->{sql}, qr/UNIX_TIMESTAMP/,
        "$name: a caller write predicate compiles natively");
    like($writer->adapter->preview_write(Selecto::Write::Command->new(operation => 'update', relation => 'sse_rows',
        assignments => {note => 'u'}, predicate => $x->eq('id', 1), scope_predicate => $x->lt('ts', '2024-06-02')))->{sql},
        qr/ELSE UNIX_TIMESTAMP\(`ts`\) < CAST/, "$name: a write's scope still compares by epoch");
    like($writer->adapter->preview_write(Selecto::Write::Command->new(operation => 'update', relation => 'sse_rows',
        assignments => {note => 'u'}, predicate => $x->eq('id', 1), scope_predicate => $x->starts_with('org_key', 't1')))->{sql},
        qr/CAST\(CONVERT\(`org_key` USING utf8mb4\) AS BINARY\) LIKE CAST/, "$name: a write's scope prefix compares bytes");

    # zero dates.
    $dbh->do('DROP TABLE IF EXISTS sse_zero');
    $dbh->do('CREATE TABLE sse_zero (id INT PRIMARY KEY, ts TIMESTAMP NULL) ENGINE=InnoDB');
    {
        my $loose = $connect->();
        $loose->do(q{SET SESSION sql_mode = ''});
        $loose->do(q{INSERT INTO sse_zero VALUES (1, '0000-00-00 00:00:00'), (2, '2024-06-01 00:00:00')});
        $loose->disconnect;
    }
    my $zero_domain = Selecto::Domain->parse({
        schema_version => 3,
        name => 'Zero',
        source => {
            source_table => 'sse_zero',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id ts)],
            columns => {
                id => {
                    type => 'integer',
                },
                ts => {
                    type => 'utc_datetime',
                },
            },
        },
    });
    my $zero = Selecto::Engine->new(adapter => Selecto->adapter($name => (dbh => $dbh)), domain => $zero_domain);
    # A zero date compares as the server compares it (MySQL and MariaDB
    # differ on ts > '1960-01-01'), never wider or narrower.
    for my $case (['gt', '1960-01-01', $name eq 'mysql' ? '1,2' : '2'], ['lt', '2030-01-01', '1,2']) {
        my ($op, $value, $want) = @$case;
        my $engine = Selecto::Engine->new(adapter => $zero->adapter, domain => $zero_domain->with_required_predicate($x->$op('ts', $value)));
        is(outcome(sub { [map { $_->[0] } @{$engine->all($engine->query->select('id')->order_by('id'))->{rows}}] }), "ok $want",
            "$name: a zero date satisfies the scope ts $op $value exactly as natively");
    }

    # streaming on a use_result handle.
    my $unbuffered = $connect->(mariadb_use_result => 1);
    my $plain = Selecto::Engine->new(adapter => Selecto->adapter($name => (dbh => $unbuffered)), domain => $domain->(undef));
    is(outcome(sub { my $s = $plain->stream($plain->query->select('id')->order_by('id')); my @r; while (my $r = $s->next) { push @r, $r->[0] } \@r }),
        'ok 1,2,3,4', "$name: a use_result handle streams a plain table");
    $unbuffered->disconnect;

    $dbh->do('DROP TABLE IF EXISTS ' . join(', ', qw(sse_items sse_link sse_acc sse_rows sse_zero)));
    $dbh->disconnect;
}
done_testing;
