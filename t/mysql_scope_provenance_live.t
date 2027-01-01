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
use Selecto::Domain::Publication ();
use Selecto::Query ();
use Selecto::Expression;
use Selecto::QueryEnforcement ();
use Selecto::Write ();

# Scoped SQL regression coverage:
# - query-member filters (CTE and lateral members) are host scope:
#   text ranges and prefixes compare bytes, TIMESTAMP compares by epoch and a
#   text match on a TIMESTAMP is refused;
# - a write's scope is its scope predicate and query enforcement; the
#   caller's own predicate on the same column keeps the server's collation;
# -/a column declared integer over VARCHAR storage (decided from
#   the catalog of its own relation) compares the canonical integer text by
#   bytes, and other scope compares on it are refused; a same-named column
#   of another type elsewhere changes nothing;
my $x = 'Selecto::Expression';
my @backends;
for my $spec (['mysql', 'SELECTO_PERL_TEST_MYSQL_URL'], ['mariadb', 'SELECTO_PERL_TEST_MARIADB_URL']) {
    my ($kind, $env) = @$spec;
    next unless defined($ENV{$env}) && $ENV{$env} ne '' && eval { require DBD::MariaDB; require Selecto::Certification; 1 };
    push @backends, [$kind, sub {
        my ($dsn, $user, $password) = Selecto::Certification::_connection_parts($ENV{$env}, $kind);
        my $dbh = DBI->connect($dsn, $user, $password, {RaiseError => 1, PrintError => 0, AutoCommit => 1, mariadb_client_found_rows => 1});
        $dbh->do(q{SET time_zone = '+00:00'});
        return $dbh;
    }];
}
plan skip_all => 'no MySQL or MariaDB test database' unless @backends;

sub outcome {
    my ($code) = @_;
    my $value = eval { $code->() };
    return 'ok ' . (ref($value) eq 'ARRAY' ? join(',', map { $_ // 'null' } @$value) : $value // '') if !$@;
    return blessed($@) && $@->can('code') ? $@->code . '/' . ((ref($@->details) eq 'HASH' ? $@->details->{reason} : undef) // '') : "died: $@";
}
sub relation {
    my ($table, %columns) = @_;
    return {
        source_table => $table,
        rows => 'shared',
        primary_key => 'id',
        field_order => [sort keys %columns],
        columns => {
            map { ($_ => {type => $columns{$_}}) } keys %columns,
        },
    };
}

for my $backend (@backends) {
    my ($name, $connect) = @$backend;
    my $dbh = $connect->();
    my $adapter = sub { Selecto->adapter($name => (dbh => $dbh)) };

    #
    $dbh->do('DROP TABLE IF EXISTS ' . join(', ', qw(ssp_root ssp_mem)));
    $dbh->do('CREATE TABLE ssp_root (id INT PRIMARY KEY, k VARCHAR(8)) ENGINE=InnoDB');
    $dbh->do(q{INSERT INTO ssp_root VALUES (1, 'x')});
    $dbh->do('CREATE TABLE ssp_mem (id INT PRIMARY KEY, root_id INT, org_key VARCHAR(8), ts TIMESTAMP NULL, amount INT) ENGINE=InnoDB');
    $dbh->do(q{INSERT INTO ssp_mem VALUES (1, 1, 't1', '2024-01-01 03:00:00', 1), (2, 1, 'T1', '2023-12-31 20:00:00', 10),
        (3, 1, 't1 ', '2024-01-02 00:00:00', 100), (4, 1, 'tı', '2023-12-31 21:00:00', 1000)});
    my %filters = (
        'between' => [['between', 'org_key', 't1', 't1'], 'ok 1'],
        'gte and lte' => [['and', ['gte', 'org_key', 't1'], ['lte', 'org_key', 't1']], 'ok 1'],
        'starts_with' => [['starts_with', 'org_key', 't1'], 'ok 101'],
        'TIMESTAMP range' => [['gte', 'ts', '2024-01-01 00:00:00'], 'ok 101'],
        'TIMESTAMP text match' => [['starts_with', 'ts', '2024'], 'query_rule_not_evaluable/timestamp_operator'],
    );
    for my $label (sort keys %filters) {
        my ($filter, $want) = @{$filters{$label}};
        my $root = relation('ssp_root', id => 'integer', k => 'string');
        my $mem = relation('ssp_mem', id => 'integer', root_id => 'integer', org_key => 'string', ts => 'utc_datetime', amount => 'integer');

        # In v3 host scope belongs on the member domain, never in a caller WHERE.
        my $domain = Selecto::Domain->parse({schema_version => 3, name => 'Root', source => $root});
        my $child = Selecto::Domain->parse({schema_version => 3, name => 'Member', source => $mem})
            ->with_required_predicate($x->from_filter_ast($filter));
        my $engine = Selecto::Engine->new(adapter => $adapter->(), domain => $domain);
        my $total = $x->sum('amount')->as('total');
        for my $member ('tot', $name eq 'mysql' ? ('lat') : ()) {
            is(outcome(sub {
                my $query = $member eq 'tot'
                    ? $engine->query->with_cte('tot', $child, Selecto::Query->new->select('root_id', $total)->group_by('root_id'),
                        columns => ['root_id', 'total'], join => {owner_key => 'id', related_key => 'root_id', type => 'left'})
                    : $engine->query->lateral_join('lat', $child, Selecto::Query->new->select($total),
                        columns => ['total'], correlations => {root_id => 'id'}, type => 'left');
                [map { $_->[1] } @{$engine->all($query->select('id', "$member.total"))->{rows}}]
            }), $want, "$name v3 member $member $label filter is host scope");
        }

        # Keep the original declarative query_members contract under its own grammar.
        delete $_->{rows} for ($root, $mem);
        my $published = Selecto::Domain::Publication->parse({
            schema_version => 2,
            name => 'Members',
            source => $root,
            schemas => {mem => $mem},
            joins => {},
            query_members => {
                ctes => {tot => {source => 'mem', query => {select => ['root_id', {as => 'total', aggregate => 'sum', field => 'amount'}],
                    filter => $filter, group_by => ['root_id']}, join => {owner_key => 'id', related_key => 'root_id', type => 'left'}}},
                laterals => {lat => {source => 'mem', query => {select => [{as => 'total', aggregate => 'sum', field => 'amount'}], filter => $filter},
                    correlations => {root_id => 'id'}, join_type => 'left'}}},
        }, strict => 1);
        my $archived = Selecto::Engine->new(adapter => $adapter->(), domain => $published);
        for my $member ('tot', $name eq 'mysql' ? ('lat') : ()) {
            is(outcome(sub { [map { $_->[1] } @{$archived->all($archived->query->with_member($member)->select('id', "$member.total"))->{rows}}] }),
                $want, "$name member $member $label filter is host scope");
        }
    }

    #
    my $writable = relation('ssp_w', id => 'integer', k => 'string', note => 'string');
    $writable->{columns}{note}{write} = ['update'];
    my $writes = Selecto::Domain->parse({
        schema_version => 3,
        name => 'Writes',
        source => $writable,
        writes => {
            update => {
                bulk => JSON::PP::true,
                expected_cardinality => 'many',
            },
        },
    });
    for my $mode (qw(query_enforcement scope_predicate query_filter)) {
        $dbh->do('DROP TABLE IF EXISTS ssp_w');
        $dbh->do('CREATE TABLE ssp_w (id INT PRIMARY KEY, k VARCHAR(8), note VARCHAR(8)) ENGINE=InnoDB');
        $dbh->do(q{INSERT INTO ssp_w VALUES (1, 'a', 'n'), (2, 'B', 'n'), (3, 'b', 'n'), (4, 'A', 'n')});
        my $engine = Selecto::Engine->new(adapter => $adapter->(), domain => $writes);
        my $in = $x->in('k', ['a', 'B']);
        my $limited = Selecto::Engine->new(adapter => $adapter->(), domain => $writes->with_required_predicate($in));
        my %extra = $mode eq 'scope_predicate' ? (scope_predicate => $in)
            : (query_enforcement => Selecto::QueryEnforcement->capture($writes,
                $mode eq 'query_filter' ? $engine->query->where($in) : $limited->query->where($x->gt('id', 0))));
        # A filter of the query itself follows the collation, as its rows do.
        my ($count, $rows) = $mode eq 'query_filter' ? (2, '1:n 2:u 3:u 4:n') : (1, '1:n 2:u 3:n 4:n');
        is(outcome(sub { $engine->execute_write(Selecto::Write::Command->new(operation => 'update', relation => 'ssp_w',
            assignments => {note => 'u'}, predicate => $x->eq('k', 'b'), expected_count => $count, %extra))->affected_rows }), "ok $count",
            "$name $mode: the caller's k = 'b' keeps the collation");
        is(join(' ', map { join ':', @$_ } @{$dbh->selectall_arrayref('SELECT id, note FROM ssp_w ORDER BY id')}), $rows,
            "$name $mode: only the rows in scope changed");
    }

    # A scope range on a non-text column (decided by the catalog) compiles
    # natively with its original value, once (QEW004).
    {
        my $engine = Selecto::Engine->new(adapter => $adapter->(), domain => $writes);
        my $preview = $engine->adapter->preview_write(Selecto::Write::Command->new(operation => 'update', relation => 'ssp_w',
            assignments => {note => 'u'}, predicate => $x->eq('note', 'n'), scope_predicate => $x->gt('id', 0)));
        unlike($preview->{sql}, qr/COLLATION|BINARY\) >/, "$name: a scope range on an INT column compiles natively");
        is_deeply($preview->{params}, ['u', 'n', 0], "$name: with its original value, once");
        $preview = $engine->adapter->preview_write(Selecto::Write::Command->new(operation => 'update', relation => 'ssp_w',
            assignments => {note => 'u'}, predicate => $x->eq('id', 1), scope_predicate => $x->gte('k', 'a')));
        like($preview->{sql}, qr/CAST\(CONVERT\(`k` USING utf8mb4\) AS BINARY\) >= CAST/, "$name: on a VARCHAR column by bytes");
        unlike($preview->{sql}, qr/COLLATION/, "$name: decided by the catalog, not COLLATION()");
    }

    # and
    $dbh->do('DROP TABLE IF EXISTS ' . join(', ', qw(ssp_codes ssp_ints)));
    $dbh->do('CREATE TABLE ssp_codes (id INT PRIMARY KEY, code VARCHAR(8), note VARCHAR(8)) ENGINE=InnoDB');
    $dbh->do(q{INSERT INTO ssp_codes VALUES (1, '1', 'n'), (2, '01', 'n'), (3, ' 1', 'n'), (4, '1x', 'n'), (5, '1 ', 'n'), (6, '5', 'n')});
    my $codes = sub {
        my ($required) = @_;
        my $engine = Selecto::Engine->new(adapter => $adapter->(), domain => Selecto::Domain->parse({
            schema_version => 3,
            name => 'Codes',
            source => relation('ssp_codes', id => 'integer', code => 'integer', note => 'string'),
        })
            ->with_required_predicate($required));
        return outcome(sub { [map { $_->[0] } @{$engine->all($engine->query->select('id')->order_by('id'))->{rows}}] });
    };
    is($codes->($x->eq('code', 1)), 'ok 1', "$name: an integer column stored as text matches only the canonical text");
    is($codes->($x->eq('code', '01')), 'ok 1', "$name: a non-canonical integer literal is canonicalized");
    is($codes->($x->in('code', [1, 5])), 'ok 1,6', "$name: IN too");
    is($codes->($x->eq('code', '1x')), 'query_rule_not_evaluable/integer_text_storage', "$name: a non-integer literal is refused");
    is($codes->($x->gte('code', 5)), 'query_rule_not_evaluable/integer_text_storage', "$name: a range on it is refused");
    $dbh->do('CREATE TABLE ssp_ints (id INT PRIMARY KEY, code INT) ENGINE=InnoDB');
    $dbh->do('INSERT INTO ssp_ints VALUES (1, 10), (2, 5), (3, 4)');
    my $ints = Selecto::Engine->new(adapter => $adapter->(), domain => Selecto::Domain->parse({
        schema_version => 3,
        name => 'Ints',
        source => {
            %{relation('ssp_ints', id => 'integer', code => 'integer')},
            associations => {
                o => {
                    to => 'o',
                    on => { id => 'id' },
                    join => 'left',
                    cardinality => 'one',
                },
            },
            rows => 'shared',
        },
        schemas => {
            o => relation('ssp_codes', id => 'integer', code => 'string'),
        },
    })
        ->with_required_predicate($x->gte('code', 5)));
    is(outcome(sub { [map { $_->[0] } @{$ints->all($ints->query->select('id', 'o.code')->order_by('id'))->{rows}}] }), 'ok 1,2',
        "$name: an INT scope column compares by value whatever a same-named column elsewhere stores");

    $dbh->do('DROP TABLE IF EXISTS ' . join(', ', qw(ssp_root ssp_mem ssp_w ssp_codes ssp_ints)));
    $dbh->disconnect;
}
done_testing;
