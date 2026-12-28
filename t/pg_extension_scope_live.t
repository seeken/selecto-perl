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
use Selecto::Write ();
use Selecto::PostgreSQL ();
use lib 't/lib';
use TestPostgreSQL ();

# Extension types in generated SQL answer as PostgreSQL answers the same
# query on the same connection:
# - a DOMAIN over citext, at any depth, compares with citext's operators;
# - a read with a declared schema (a tenant prefix) resolves its relations
#   there, and is not refused as ambiguous when the prefix is not first on
#   the reset path;
# - an alias reused for another relation, or a CTE or member output, keeps
#   its own relation's type.
plan skip_all => 'SELECTO_PERL_TEST_POSTGRES_URL is not set' unless ($ENV{SELECTO_PERL_TEST_POSTGRES_URL} // '') ne '';
plan skip_all => 'DBD::Pg is not installed' unless eval { require DBD::Pg; 1 };
TestPostgreSQL->isolate_database;
my $x = 'Selecto::Expression';
my $admin = TestPostgreSQL->connect;
$admin->do('SET client_min_messages TO warning');
my $outcome = sub {
    my ($work) = @_;
    my $value = eval { $work->() };
    return 'applied' . (defined($value) && !ref($value) ? " $value" : '') unless $@;
    my $error = $@;
    return blessed($error) && $error->can('code')
        ? $error->code . (ref($error->details) eq 'HASH' && $error->details->{reason} ? '/' . $error->details->{reason} : '')
        : "died: $error";
};
# The citext section's connections have the extension's schema on their
# search_path, as the native comparison's does.
my $extension_path;
my $connect = sub {
    my (%options) = @_;
    my ($dsn, @auth) = TestPostgreSQL->connection;
    $dsn .= ";options='$options{options}'" if $options{options};
    my $dbh = DBI->connect($dsn, @auth, {RaiseError => 1, PrintError => 0, AutoCommit => 1, pg_enable_utf8 => 1});
    $dbh->do('SET client_min_messages TO warning');
    $dbh->do(qq{SET search_path = public, "$extension_path"}) if defined($extension_path) && !$options{options};
    return $dbh;
};
my $engine = sub {
    my ($domain, %options) = @_;
    my $e = Selecto::Engine->new(domain => $domain, adapter => Selecto::PostgreSQL->new(dbh => $connect->(%options)));
    $e = $e->with_scope(tenant => $options{tenant}) if $options{tenant};
    $e = $e->with_read_context({prefix => $options{prefix}}) if $options{prefix};
    return $e;
};
my $ids = sub { my ($e, $q) = @_; join ',', map { $_->[0] } @{$e->all($q->order_by('id'))->{rows}} };

$admin->do($_) for 'DROP SCHEMA IF EXISTS r49_a CASCADE', 'DROP SCHEMA IF EXISTS r49_b CASCADE',
    'DROP TABLE IF EXISTS r49_hr, r49_hm, r49_hc, r49_acct, r49_root, r49_mem, r49_deep16, r49_deep17, r49_it, r49_acc, r49_lk CASCADE',
    'DROP DOMAIN IF EXISTS r49_email CASCADE', 'DROP DOMAIN IF EXISTS r49_d1 CASCADE';

# H2: schema-per-tenant prefix reads.
$admin->do($_) for 'CREATE SCHEMA r49_a', 'CREATE SCHEMA r49_b',
    'CREATE TABLE r49_a.r49_items (id INT PRIMARY KEY, note TEXT)', 'CREATE TABLE r49_b.r49_items (id INT PRIMARY KEY, note TEXT)',
    q{INSERT INTO r49_a.r49_items VALUES (1, 'a1'), (2, 'a2')}, q{INSERT INTO r49_b.r49_items VALUES (1, 'b1')};
my $items = Selecto::Domain->parse({
    schema_version => 3,
    name => 'R49I',
    source => {
        source_table => 'r49_items',
        rows => 'shared',
        primary_key => 'id',
        field_order => [qw(id note)],
        columns => {
            id => {
                type => 'integer',
            },
            note => {
                type => 'string',
            },
        },
    },
});
my $notes = sub { my ($e) = @_; join ',', map { $_->[1] } @{$e->all($e->query->select('id', 'note')->order_by('id'))->{rows}} };
my $streamed = sub {
    my ($e) = @_;
    my $s = $e->stream($e->query->select('id', 'note')->order_by('id'));
    my @r; while (my $row = $s->next) { push @r, $row->[1] } join ',', @r;
};
for my $case (['r49_a', 'a1,a2'], ['r49_b', 'b1']) {
    my ($prefix, $want) = @$case;
    is($outcome->(sub { $notes->($engine->($items, prefix => $prefix)) }), "applied $want", "prefix $prefix read");
    is($outcome->(sub { $streamed->($engine->($items, prefix => $prefix)) }), "applied $want", "prefix $prefix stream");
    # The reset path names the other tenant's schema first.
    my $other = $prefix eq 'r49_a' ? 'r49_b' : 'r49_a';
    is($outcome->(sub { $notes->($engine->($items, prefix => $prefix, options => "-c search_path=$other,public")) }), "applied $want",
        "prefix $prefix read with $other first on the reset path");
    is($outcome->(sub { $notes->($engine->($items, prefix => $prefix, options => "-c search_path=$prefix,public")) }), "applied $want",
        "prefix $prefix read with $prefix first on the reset path");
    my $e = $engine->($items, prefix => $prefix);
    $e->adapter->dbh->do("SET search_path = $other, public");
    is($outcome->(sub { $notes->($e) }), "applied $want", "prefix $prefix read with $other first on the host's current path");
}

my $drop_r49ext;
# Remove what this file installed even if it dies part-way, so a later
# run never mistakes a leftover for a preinstalled extension.
END { eval { $admin->do($_) for 'DROP EXTENSION IF EXISTS citext CASCADE', 'DROP SCHEMA IF EXISTS r49ext CASCADE' } if $drop_r49ext }
SKIP: {
    my $preinstalled = ($admin->selectrow_array(q{SELECT count(*) FROM pg_extension WHERE extname = 'citext'}))[0];
    my $has = $preinstalled
        || eval { $admin->do('CREATE SCHEMA IF NOT EXISTS r49ext'); $admin->do('CREATE EXTENSION citext SCHEMA r49ext'); 1 };
    $drop_r49ext = $has && !$preinstalled;
    skip 'citext is not available', 31 unless $has;
    my ($schema) = $admin->selectrow_array(q{SELECT n.nspname FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace WHERE e.extname = 'citext'});
    my $citext = qq{"$schema".citext};
    # Natively, with the extension schema on the path; Selecto's connections too.
    $admin->do(qq{SET search_path = public, "$schema"});
    $extension_path = $schema;

    # H1: a domain over citext, as a required filter on a read and a bulk write.
    $admin->do($_) for "CREATE DOMAIN r49_email AS $citext CHECK (VALUE LIKE '%\@%')",
        'CREATE TABLE r49_acct (id INT PRIMARY KEY, org TEXT NOT NULL, owner r49_email, note TEXT)',
        q{INSERT INTO r49_acct VALUES (1, 't1', 'alice@x', 'a'), (2, 't1', 'BLOCKED@x', 'b'), (3, 't1', 'blocked@x', 'c'), (4, 't2', 'bob@x', 'd')};
    my $acct = Selecto::Domain->parse({
        schema_version => 3,
        name => 'R49A',
        source => {
            source_table => 'r49_acct',
            primary_key => 'id',
            rows => { tenant => 'org' },
            field_order => [qw(id org owner note)],
            columns => {
                id => {
                    type => 'integer',
                },
                org => {
                    type => 'string',
                },
                owner => {
                    type => 'string',
                },
                note => {
                    type => 'string',
                    write => ['update'],
                },
            },
        },
        writes => {
            update => {
                bulk => JSON::PP::true,
                expected_cardinality => 'many',
            },
        },
    })->with_required_predicate($x->ne('owner', 'blocked@x'));
    my $native = join ',', @{$admin->selectcol_arrayref(q{SELECT id FROM r49_acct WHERE org = 't1' AND owner <> 'blocked@x' ORDER BY id})};
    is($native, '1', 'natively the domain over citext compares case-insensitively');
    my $e = $engine->($acct, tenant => 't1');
    is($outcome->(sub { $ids->($e, $e->query->select('id')) }), "applied $native", 'a required <> on a domain over citext reads as natively');
    is($outcome->(sub { $ids->($e, $e->query->select('id')->where($x->eq('owner', 'ALICE@X'))) }), 'applied 1', 'and = on it');
    is($outcome->(sub { $e->execute_write(Selecto::Write::Command->new(operation => 'update', relation => 'r49_acct',
        assignments => {note => 'upd'}, predicate => $x->gt('id', 0)))->affected_rows }), 'applied 1', 'a bulk update under it writes the admitted row only');
    is(join(',', @{$admin->selectcol_arrayref('SELECT note FROM r49_acct ORDER BY id')}), 'upd,b,c,d', 'no excluded or other tenant row changed');

    # M1: the alias s0 names a text-org root and, in the member CTE, a citext-org relation.
    $admin->do($_) for 'CREATE TABLE r49_root (id INT PRIMARY KEY, org TEXT NOT NULL, k INT)',
        q{INSERT INTO r49_root VALUES (1, 't1', 1), (2, 'T1', 1), (3, 't2', 2)},
        "CREATE TABLE r49_mem (id INT PRIMARY KEY, org $citext NOT NULL, k INT, amount INT)",
        q{INSERT INTO r49_mem VALUES (10, 't1', 1, 5), (11, 'T1', 1, 7), (12, 't2', 2, 100)};
    my $rel = sub { my ($t, @f) = @_; +{
        source_table => $t,
        primary_key => 'id',
        rows => { tenant => 'org' },
        field_order => [map { $_->[0] } @f],
        columns => {
            map { ($_->[0] => {type => $_->[1]}) } @f,
        },
    } };
    my $root = Selecto::Domain->parse({
        schema_version => 3,
        name => 'R49R',
        source => {
            %{$rel->('r49_root', [id => 'integer'], [org => 'string'], [k => 'integer'])},
            associations => {
                tot => { to => 'tot', on => { k => 'k' }, join => 'left', cardinality => 'one' },
            },
        },
        schemas => {
            mem => $rel->('r49_mem', [id => 'integer'], [org => 'string'], [k => 'integer'], [amount => 'integer']),
            tot => {
                query => { from => 'mem', select => ['k', {as => 'total', aggregate => 'sum', field => 'amount'}], group_by => ['k'] },
                primary_key => 'k',
                columns => { k => {type => 'integer'}, total => {type => 'bigint'} },
            },
        },
    });
    my ($total) = $admin->selectrow_array(q{SELECT sum(amount) FROM r49_mem WHERE org = 't1'});
    my $er = $engine->($root, tenant => 't1');
    is($outcome->(sub { join ',', map { "$_->[0]:$_->[1]" } @{$er->all($er->query->select('id', 'tot.total')->order_by('id'))->{rows}} }),
        "applied 1:$total", 'a member CTE over a citext-org relation, under an alias the text-org root also uses, reads as natively');

    # M1: a CTE output and a member column carry the citext type.
    $admin->do($_) for "ALTER TABLE r49_root ADD COLUMN ci $citext", q{UPDATE r49_root SET ci = CASE id WHEN 1 THEN 'abc' WHEN 2 THEN 'ABC' ELSE 'x' END},
        q{UPDATE r49_root SET org = 't1'};
    my $root2 = Selecto::Domain->parse({
        schema_version => 3,
        name => 'R49R2',
        source => $rel->('r49_root', [id => 'integer'], [org => 'string'], [k => 'integer'], [ci => 'string']),
    });
    my $e2 = $engine->($root2, tenant => 't1');
    is($outcome->(sub { $ids->($e2, $e2->query->with_cte('m', $root2, $e2->query->select('id', 'ci')->where($x->eq('id', 1)),
        join => {type => 'inner', owner_key => 'ci', related_key => 'ci'})->select('id')) }), 'applied 1,2', 'a CTE join on a citext output matches as natively');
    is($outcome->(sub { $ids->($e2, $e2->query->with_cte('m', $root2, $e2->query->select('id', 'ci'),
        join => {type => 'inner', owner_key => 'id', related_key => 'id'})->select('id')->where($x->ne('m.ci', 'ABC'))) }), 'applied 3',
        'a filter on a CTE citext output compares as natively');

    # M-A: a through-association's bridge is the first item of a
    # parenthesised join group; its citext columns keep the extension's
    # operators (bridge pins and keys).
    $admin->do($_) for "CREATE TABLE r49_it (id INT PRIMARY KEY, org $citext NOT NULL)",
        q{INSERT INTO r49_it VALUES (1, 't1'), (2, 'T1'), (3, 't2')},
        "CREATE TABLE r49_acc (id INT PRIMARY KEY, org $citext NOT NULL, label $citext)",
        q{INSERT INTO r49_acc VALUES (10, 't1', 'Gold'), (20, 't1', 'gold'), (30, 't2', 'SILVER')},
        "CREATE TABLE r49_lk (item_id INT, acc_id INT, site $citext, PRIMARY KEY (item_id, acc_id))",
        q{INSERT INTO r49_lk VALUES (1, 10, 'S1'), (1, 20, 's1'), (2, 20, 's1'), (3, 30, 'S1'), (2, 10, 'other')};
    my $bridge = Selecto::Domain->parse({
        schema_version => 3,
        name => 'R49B',
        source => {
            source_table => 'r49_it',
            primary_key => 'id',
            rows => { tenant => 'org' },
            field_order => [qw(id org)],
            columns => {
                id => {
                    type => 'integer',
                },
                org => {
                    type => 'string',
                },
            },
            associations => {
                accs => {
                    to => 'acc',
                    join => 'left',
                    cardinality => 'many',
                    through => {schema => 'lk', from => {id => 'item_id'}, to => {acc_id => 'id'}, where => [['eq', 'site', 's1']]},
                },
            },
        },
        schemas => {
            acc => {
                source_table => 'r49_acc',
                rows => 'shared',
                primary_key => 'id',
                field_order => [qw(id org label)],
                columns => {
                    id => {
                        type => 'integer',
                    },
                    org => {
                        type => 'string',
                    },
                    label => {
                        type => 'string',
                    },
                },
            },
            lk => {
                source_table => 'r49_lk',
                rows => 'shared',
                primary_key => [qw(item_id acc_id)],
                field_order => [qw(item_id acc_id site)],
                columns => {
                    item_id => {
                        type => 'integer',
                    },
                    acc_id => {
                        type => 'integer',
                    },
                    site => {
                        type => 'string',
                    },
                },
            },
        },
    });
    my $native_accs = join ',', @{$admin->selectcol_arrayref(q{SELECT a.id FROM r49_acc a WHERE a.id IN
        (SELECT l.acc_id FROM r49_it i JOIN r49_lk l ON i.id = l.item_id AND l.site = 's1' WHERE i.org = 't1') ORDER BY 1})};
    is($native_accs, '10,20', 'natively the citext bridge pin and tenant match case-insensitively');
    my $eb = $engine->($bridge, tenant => 't1');
    for my $strategy (qw(in exists)) {
        is($outcome->(sub { $ids->($eb, $eb->query->retarget('accs', strategy => $strategy)->select('id')) }), "applied $native_accs",
            "retarget ($strategy) through a citext bridge reads as natively");
    }
    my $native_labels = join ',', map { "$_->[0]:$_->[1]" } @{$admin->selectall_arrayref(q{SELECT i.id, a.label FROM r49_it i
        LEFT JOIN (r49_lk l JOIN r49_acc a ON l.acc_id = a.id) ON i.id = l.item_id AND l.site = 's1' WHERE i.org = 't1' ORDER BY 1, 2})};
    is($outcome->(sub { join ',', map { "$_->[0]:$_->[1]" } sort { $a->[0] <=> $b->[0] || $a->[1] cmp $b->[1] }
        @{$eb->all($eb->query->select('id', 'accs.label'))->{rows}} }), "applied $native_labels", 'a bridge join reads as natively');

    # LOW: a domain chain deeper than the walk follows is refused, typed.
    my $prev = $citext;
    for my $level (1 .. 17) { $admin->do("CREATE DOMAIN r49_d$level AS $prev"); $prev = "r49_d$level" }
    $admin->do($_) for 'CREATE TABLE r49_deep16 (id INT PRIMARY KEY, org TEXT NOT NULL, note r49_d16)',
        'CREATE TABLE r49_deep17 (id INT PRIMARY KEY, org TEXT NOT NULL, note r49_d17)';
    $admin->do("INSERT INTO $_ VALUES (1, 't1', 'abc'), (2, 't1', 'ABC'), (3, 't1', 'xyz')") for qw(r49_deep16 r49_deep17);
    # PostgreSQL follows a domain chain of any depth to citext's operators.
    for my $case (['r49_deep16', 'applied 3'], ['r49_deep17', 'applied 3']) {
        my ($table, $want) = @$case;
        my $deep = Selecto::Domain->parse({
            schema_version => 3,
            name => 'R49D',
            source => {
                source_table => $table,
                primary_key => 'id',
                rows => { tenant => 'org' },
                field_order => [qw(id org note)],
                columns => {
                    id => {
                        type => 'integer',
                    },
                    org => {
                        type => 'string',
                    },
                    note => {
                        type => 'string',
                    },
                },
            },
        })->with_required_predicate($x->ne('note', 'abc'));
        my $ed = $engine->($deep, tenant => 't1');
        is($outcome->(sub { $ids->($ed, $ed->query->select('id')) }), $want, "a required <> on a citext domain chain ($table): $want");
    }

    # a member output written as a value expression of a
    # citext column, ("s0"."tag") AS "t2", in a CTE or a lateral, and a
    # computed column that passes a citext column through, keep citext's
    # operators, as a caller filter and as a host required predicate. An
    # expression over a citext column whose type cannot be resolved here
    # (COALESCE) is refused, never compared with text operators.
    $admin->do($_) for 'CREATE TABLE r49_hr (id INT PRIMARY KEY, org TEXT NOT NULL, k INT)',
        q{INSERT INTO r49_hr VALUES (1, 't1', 1), (2, 't1', 2), (3, 't1', 3), (4, 't2', 1)},
        "CREATE TABLE r49_hm (id INT PRIMARY KEY, org TEXT NOT NULL, k INT, tag $citext)",
        q{INSERT INTO r49_hm VALUES (10, 't1', 1, 'Gold'), (11, 't1', 2, 'GOLD'), (12, 't1', 3, 'silver'), (13, 't2', 1, 'gold')},
        "CREATE TABLE r49_hc (id INT PRIMARY KEY, org TEXT NOT NULL, code $citext, note TEXT)",
        q{INSERT INTO r49_hc VALUES (1, 't1', 'abc', 'abc'), (2, 't1', 'ABC', 'abc'), (3, 't1', 'Abc', 'ABC'), (4, 't2', 'abc', 'abc')};
    my %t = (id => 'integer', org => 'string', k => 'integer', tag => 'string');
    my $hm = {
        source_table => 'r49_hm',
        primary_key => 'id',
        rows => { tenant => 'org' },
        field_order => [qw(id org k tag)],
        columns => {
            map { ($_ => {type => $t{$_}}) } qw(id org k tag),
        },
    };
    my $hr = {
        source_table => 'r49_hr',
        primary_key => 'id',
        rows => { tenant => 'org' },
        field_order => [qw(id org k)],
        columns => {
            map { ($_ => {type => $t{$_}}) } qw(id org k),
        },
    };
    my $members = Selecto::Domain->parse({
        schema_version => 3,
        name => 'R49H',
        source => {
            %$hr,
            associations => {
                al => { to => 'al', on => { k => 'k' }, join => 'inner', cardinality => 'many' },
                la => { to => 'la', on => { k => 'k' }, join => 'inner', cardinality => 'many' },
            },
        },
        schemas => {
            mem => $hm,
            al => {
                query => { from => 'mem', select => ['id', 'k', {as => 't2', value => ['field', 'tag']}] },
                primary_key => 'id',
                columns => { id => {type => 'integer'}, k => {type => 'integer'}, t2 => {type => 'string'} },
            },
            la => {
                query => { from => 'mem', select => ['id', 'k', {as => 't2', value => ['field', 'tag']}],
                    per => ['k'], order_by => [['id', 'asc']], limit => 5 },
                primary_key => 'id',
                columns => { id => {type => 'integer'}, k => {type => 'integer'}, t2 => {type => 'string'} },
            },
        },
    });
    my $joined = q{SELECT r.id FROM r49_hr r JOIN r49_hm m ON r.k = m.k AND m.org = 't1' WHERE r.org = 't1'};
    for my $member (qw(al la)) {
        for my $case (['<>', 'gold', 'ne'], ['=', 'GOLD', 'eq']) {
            my ($op, $value, $method) = @$case;
            my $native_ids = join ',', @{$admin->selectcol_arrayref("$joined AND m.tag $op '$value' ORDER BY 1")};
            my $predicate = $x->$method("$member.t2", $value);
            my $caller = $engine->($members, tenant => 't1');
            is($outcome->(sub { $ids->($caller, $caller->query->select('id')->where($predicate)) }),
                "applied $native_ids", "member $member value output: t2 $op '$value' as natively (caller filter)");
            my $host = $engine->($members->with_required_predicate($predicate), tenant => 't1');
            is($outcome->(sub { $ids->($host, $host->query->select('id')) }),
                "applied $native_ids", "and as a host required predicate");
        }
    }
    my %c = (id => {type => 'integer'}, org => {type => 'string'}, code => {type => 'string'}, note => {type => 'string'},
        codealias => {type => 'string', computed => {kind => 'expression', expression => ['field', 'code']}},
        upc => {type => 'string', computed => {kind => 'expression', expression => ['upper', ['field', 'code']]}},
        code2 => {type => 'string', computed => {kind => 'expression', expression => ['coalesce', ['field', 'code'], ['literal', 'zz']]}});
    my $computed = Selecto::Domain->parse({
        schema_version => 3,
        name => 'R49C',
        source => {
            source_table => 'r49_hc',
            primary_key => 'id',
            rows => { tenant => 'org' },
            field_order => [sort keys %c],
            columns => \%c,
        },
    });
    for my $case (['codealias', 'ne', 'abc', "code <> 'abc'"], ['codealias', 'eq', 'abc', "code = 'abc'"],
        ['upc', 'eq', 'ABC', "upper(code) = 'ABC'"], ['upc', 'eq', ['field', 'code'], 'upper(code) = code']) {
        my ($field, $method, $value, $where) = @$case;
        my $native_ids = join ',', @{$admin->selectcol_arrayref("SELECT id FROM r49_hc WHERE org = 't1' AND $where ORDER BY 1")};
        my $predicate = $x->$method($field, ref $value ? $x->field($value->[1]) : $value);
        my $caller = $engine->($computed, tenant => 't1');
        is($outcome->(sub { $ids->($caller, $caller->query->select('id')->where($predicate)) }), "applied $native_ids",
            "computed $where as natively (caller filter)");
        my $host = $engine->($computed->with_required_predicate($predicate), tenant => 't1');
        is($outcome->(sub { $ids->($host, $host->query->select('id')) }), "applied $native_ids", 'and as a host required predicate');
    }
    my $coalesce = $engine->($computed->with_required_predicate($x->ne('code2', 'abc')), tenant => 't1');
    # citext beside a CAST AS TEXT literal is text, PostgreSQL's common type.
    my $coalesce_native = join ',', @{$admin->selectcol_arrayref(q{SELECT id FROM r49_hc WHERE org = 't1' AND COALESCE(code, CAST('zz' AS TEXT)) <> 'abc' ORDER BY id})};
    is($outcome->(sub { $ids->($coalesce, $coalesce->query->select('id')) }), "applied $coalesce_native",
        'a required <> on COALESCE of citext and a literal compares as text, as natively');

    $admin->do($_) for 'DROP TABLE r49_hr, r49_hm, r49_hc';
    $admin->do($_) for 'DROP TABLE r49_deep16, r49_deep17, r49_it, r49_acc, r49_lk', 'DROP DOMAIN r49_d1 CASCADE';
    $admin->do($_) for 'DROP TABLE r49_acct, r49_root, r49_mem CASCADE', 'DROP DOMAIN r49_email';
}
$admin->do($_) for 'DROP SCHEMA r49_a CASCADE', 'DROP SCHEMA r49_b CASCADE';
done_testing;
