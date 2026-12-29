use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Encode ();
use Selecto;
use Selecto::PostgreSQL ();
use Selecto::DuckDB ();
use Selecto::SQLite ();
use Selecto::MySQL ();
use Selecto::MariaDB ();
use Selecto::SQL::Keywords ();
use lib 't/lib';
use TestPostgreSQL;
use TestSelecto ();

# PostgreSQL, DuckDB and SQLite write a plain lowercase name that is no
# keyword bare, and quote every other name. quote_identifier always quotes.

my %bare = map {($_ => $_)} qw(id customer_name _x a1 s0 j_person nextval);
my %quoted = (
    'Name' => '"Name"', 'select' => '"select"', 'user' => '"user"', 'desc' => '"desc"', 'x y' => '"x y"',
    'a"b' => '"a""b"', "x\n" => qq{"x\n"}, '1x' => '"1x"', "\x{e9}" => qq{"\x{e9}"}, '' => '""', 'current_user' => '"current_user"');

package TestQuotingSubclass {
    our @ISA = ('Selecto::PostgreSQL');
    sub quote_identifier {return '"' . $_[1] . '"'}
}
package TestPlainSubclass {
    our @ISA = ('Selecto::PostgreSQL');
}

for my $class (qw(Selecto::PostgreSQL Selecto::DuckDB Selecto::SQLite TestPlainSubclass)) {
    my $adapter = bless {}, $class;
    is $adapter->_sql_name($_), $bare{$_}, "$class: $_ stays bare" for sort keys %bare;
    is $adapter->_sql_name($_), $quoted{$_}, "$class: " . ($_ =~ s/\n/\\n/r) . ' is quoted' for sort keys %quoted;
    is $adapter->quote_identifier('id'), '"id"', "$class: quote_identifier always quotes";
}
is +(bless {}, 'TestQuotingSubclass')->_sql_name('id'), '"id"', 'a subclass that quotes in its own way keeps it';
is +(bless {}, 'Selecto::MySQL')->_sql_name('id'), '`id`', 'MySQL keeps its quoting';
is +(bless {}, 'Selecto::MariaDB')->_sql_name('id'), '`id`', 'and so does MariaDB';

# Each spelling is remembered once decided; a subclass's own quoting is still
# asked every time, and the remembered names stay bounded.
package TestBracketPostgreSQL {
    our @ISA = ('Selecto::PostgreSQL');
    sub quote_identifier {return "[$_[1]]"}
}
package TestBracketMySQL {
    our @ISA = ('Selecto::MySQL');
    sub quote_identifier {return "[$_[1]]"}
}
for my $class (qw(TestBracketPostgreSQL TestBracketMySQL)) {
    my $adapter = bless {}, $class;
    is_deeply [map { $adapter->_sql_name($_) } qw(id id select)], ['[id]', '[id]', '[select]'],
        "$class: a subclass that quotes in its own way keeps it for every name";
}
# Whether an adapter quotes its own way is asked on every name, so an override
# that arrives after the first use counts, however it arrives.
subtest 'an override after first use is used' => sub {
    my $bracket = sub { "[$_[1]]" };
    my $n = 0;
    my $class = sub { my $c = 'TestLateQuoting' . ++$n; no strict 'refs'; @{"${c}::ISA"} = @_ ? @_ : ('Selecto::PostgreSQL'); $c };
    no strict 'refs';
    no warnings 'redefine';
    for my $base (qw(Selecto::PostgreSQL Selecto::DuckDB Selecto::SQLite Selecto::MySQL)) {
        my $c = $class->($base);
        my $adapter = bless {}, $c;
        $adapter->_sql_name($_) for qw(id select);
        *{"${c}::quote_identifier"} = $bracket;
        is_deeply [map { $adapter->_sql_name($_) } qw(id select)], ['[id]', '[select]'], "$base subclass: a glob assigned after use";
        is +(bless {}, $c)->_sql_name('id'), '[id]', "$base subclass: and a new instance";
    }
    {
        package TestLateMixin;
        sub quote_identifier { "<$_[1]>" }
    }
    my $c = $class->();
    my $adapter = bless {}, $c;
    $adapter->_sql_name('id');
    unshift @{"${c}::ISA"}, 'TestLateMixin';
    is $adapter->_sql_name('id'), '<id>', '@ISA changed after use';
    SKIP: {
        skip 'Role::Tiny unavailable', 1 unless eval { require Role::Tiny; 1 };
        eval q{ package TestLateRole; use Role::Tiny; sub quote_identifier { "{$_[1]}" } 1 } or die $@;
        my $c = $class->();
        my $adapter = bless {}, $c;
        $adapter->_sql_name('id');
        Role::Tiny->apply_roles_to_package($c, 'TestLateRole');
        is $adapter->_sql_name('id'), '{id}', 'a role applied after use';
    }
    for my $bundled (qw(Selecto::PostgreSQL Selecto::MySQL)) {
        my $adapter = bless {}, $bundled;
        $adapter->_sql_name('id');
        local *{"${bundled}::quote_identifier"} = $bracket;
        is +(bless {}, $bundled)->_sql_name('id'), '[id]', "$bundled patched after use, on a new instance";
        is $adapter->_sql_name('id'), '[id]', 'and on the old one';
    }
    is +(bless {}, 'Selecto::PostgreSQL')->_sql_name('id'), 'id', 'the patch undone, the bundled spelling is back';
    {
        my $original = \&Selecto::SQL::quote_identifier;
        my $adapter = bless {}, 'Selecto::DuckDB';
        $adapter->_sql_name('id');
        eval q{ no warnings 'redefine'; package Selecto::SQL; sub quote_identifier { "|$_[1]|" } 1 } or die $@;
        is_deeply [map { $adapter->_sql_name($_) } qw(id select)], ['|id|', '|select|'], 'the base quote_identifier redefined after use';
        *Selecto::SQL::quote_identifier = $original;
        is $adapter->_sql_name('id'), 'id', 'and restored';
    }
};

# A hash key does not keep the utf8 flag, so a name outside ASCII is spelled
# each time: the byte and character forms of the same text stay apart.
{
    my $bytes = "caf\xe9";
    utf8::downgrade($bytes);
    my $chars = "caf\xe9";
    utf8::upgrade($chars);
    my $adapter = bless {}, 'Selecto::DuckDB';
    for my $order ([$bytes, $chars], [$chars, $bytes]) {
        my @spelled = map { $adapter->_sql_name($_) } @$order;
        is_deeply [map { utf8::is_utf8($_) ? 1 : 0 } @spelled], [map { utf8::is_utf8($_) ? 1 : 0 } @$order],
            'a name outside ASCII keeps its own form';
    }
}

# A reference is spelled by quote_identifier, which stringifies it once.
{
    package TestCountingName;
    use overload '""' => sub { $_[0]{count}++; 'id' }, fallback => 1;
}
{
    my $name = bless {count => 0}, 'TestCountingName';
    is +(bless {}, 'Selecto::PostgreSQL')->_sql_name($name), '"id"', 'a reference is quoted';
    is $name->{count}, 1, 'and stringified once';
}

is_deeply [map { (bless {}, 'Selecto::PostgreSQL')->_sql_name($_) } qw(id select id select)],
    ['id', '"select"', 'id', '"select"'], 'a repeated name is spelled the same';
is_deeply [grep { (bless {}, 'Selecto::PostgreSQL')->_sql_name("n$_") ne "n$_" } 1 .. 5000], [],
    'names past the remembered ones are still spelled';
is_deeply [grep { (bless {}, 'Selecto::MySQL')->_sql_name("n$_") ne "`n$_`" } 1 .. 5000], [],
    'on MySQL too';

# The list holds every keyword the live servers report, so a version that adds
# one fails here.
subtest 'PostgreSQL keywords' => sub {
    plan skip_all => 'SELECTO_PERL_TEST_POSTGRES_URL is not configured' unless TestPostgreSQL->configured;
    my $words = TestPostgreSQL->connect->selectcol_arrayref('SELECT word FROM pg_catalog.pg_get_keywords()');
    cmp_ok scalar(@$words), '>', 400, 'the server lists its keywords';
    is_deeply [grep {!$Selecto::SQL::Keywords::WORDS{lc $_}} @$words], [], 'all of them are in the list';
};
subtest 'DuckDB keywords' => sub {
    plan skip_all => 'DBD::DuckDB unavailable' unless eval {require DBD::DuckDB; 1};
    my $db    = DBI->connect('dbi:DuckDB:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0});
    my $words = $db->selectcol_arrayref('SELECT keyword_name FROM duckdb_keywords()');
    cmp_ok scalar(@$words), '>', 400, 'the database lists its keywords';
    is_deeply [grep {!$Selecto::SQL::Keywords::WORDS{lc $_}} @$words], [], 'all of them are in the list';
};
# Keywords, mixed case and free-form aliases run on each database; the names
# the database reports are the ones asked for.
my %connect = (
    sqlite => sub { DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, sqlite_unicode => 1}) },
    duckdb => sub { eval {require DBD::DuckDB; 1} && DBI->connect('dbi:DuckDB:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0}) },
    postgresql => sub { TestPostgreSQL->configured && TestPostgreSQL->connect },
);
my $x = 'Selecto::Expression';
my @aliases = ('x y', 'a"b', "\x{e9}", '1x', "x\n", 'Select', 'user', 'plain_alias');
for my $backend (qw(sqlite duckdb postgresql)) {
    subtest "$backend runs quoted and bare names" => sub {
        my $dbh = $connect{$backend}->() or plan skip_all => $backend eq 'duckdb' ? 'DBD::DuckDB unavailable'
            : 'SELECTO_PERL_TEST_POSTGRES_URL is not configured';
        my $temp = $backend eq 'postgresql' ? 'TEMP ' : '';
        $dbh->do(qq{CREATE ${temp}TABLE sql_names_probe (id INTEGER PRIMARY KEY, "Name" TEXT, "select" TEXT, "order" INTEGER, plain TEXT)});
        $dbh->do(q{INSERT INTO sql_names_probe VALUES (1, 'a', 's1', 2, 'p1'), (2, 'b', 's2', 1, 'p2'), (3, 'c', 's2', 3, 'p3')});
        my $domain = Selecto::Domain->new(
    name => 'sql_names_probe',
    rows => 'shared',
    table => 'sql_names_probe',
    primary_key => 'id',
    fields => {id => 'integer', Name => 'string', select => 'string', order => 'integer', plain => 'string'},
);
        my $engine = Selecto::Engine->new(domain => $domain,
            adapter => Selecto->adapter($backend => dbh => $dbh, $backend eq 'postgresql' ? (temporary_relations => 1) : ()));
        my $query = $engine->query->select(qw(id Name select order plain))
            ->where($x->eq('select', 's2'))->order_by('order', 'desc');
        is_deeply $engine->all($query)->{rows}, [[3, 'c', 's2', 3, 'p3'], [2, 'b', 's2', 1, 'p2']],
            'keyword and mixed-case columns filter, sort and read';
        my $alias_query = sub { $engine->query->select(map { $x->field('plain')->as($_) } @_)->where($x->eq('Name', 'a')) };
        # The DuckDB adapter does not yet run SQL holding non-ASCII text (the
        # same before plain names went bare), so it runs the others here.
        my @run = $backend eq 'duckdb' ? grep { !/[^\x00-\x7f]/ } @aliases : @aliases;
        is_deeply $engine->all($alias_query->(@run))->{rows}, [[('p1') x @run]], 'aliases run through the engine';
        my $statement = $engine->compile($alias_query->(@aliases));
        # DBD::DuckDB takes and gives UTF-8 bytes.
        my $bytes = $backend eq 'duckdb';
        my $sth = $dbh->prepare($bytes ? Encode::encode('UTF-8', $statement->sql) : $statement->sql);
        $sth->execute(@{$statement->params});
        is_deeply [map { $bytes ? Encode::decode('UTF-8', $_) : $_ } @{$sth->{NAME}}], \@aliases,
            'the database names each column as aliased';
        $sth->finish;
    };
}
# SQLite reads an unqualified double-quoted name that is no column as a string.
# With plain names bare, a write naming a field whose column is missing is an
# error and writes nothing: in RETURNING (before, the row was written and the
# name returned), in a WHERE, and in a required-predicate scope (before, the
# scope had no effect). Reads qualify the name and were already errors.
subtest 'SQLite refuses a field whose column is missing' => sub {
    my $db = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0});
    $db->do('CREATE TABLE items (id INTEGER PRIMARY KEY, amount INTEGER)');
    my $engine = Selecto::Engine->new(adapter => Selecto->adapter(sqlite => dbh => $db),
        domain => TestSelecto::writable_domain(name => 'items', table => 'items',
            fields => {id => 'integer', amount => 'integer', ghost => 'string'}, returning => 'all'));
    my $code = sub { my $ok = eval { $_[0]->(); 1 }; $ok ? 'ok' : ref($@) ? $@->code : "$@" };
    my $insert = Selecto::Write::Command->new(operation => 'insert', relation => 'items',
        assignments => {id => 1, amount => 7}, metadata => {returning => ['ghost']});
    like $engine->preview_write($insert)->{sql}, qr/ RETURNING ghost\z/, 'the name is written bare';
    is $code->(sub { $engine->execute_write($insert) }), 'query_error', 'RETURNING a missing column is refused';
    is $db->selectrow_array('SELECT COUNT(*) FROM items'), 0, 'and the row is not written';
    $db->do('INSERT INTO items VALUES (1, 7)');
    is $code->(sub { $engine->all($engine->query->select('id', 'ghost')) }), 'query_error', 'a read of it is refused';
    my $update = Selecto::Write::Command->new(operation => 'update', relation => 'items',
        assignments => {amount => 99}, predicate => Selecto::Expression->ne('ghost', 'x'));
    is $code->(sub { $engine->execute_write($update) }), 'query_error', 'a WHERE on it is refused';
    my $scoped = Selecto::Engine->new(adapter => Selecto->adapter(sqlite => dbh => $db),
        domain => TestSelecto::writable_domain(name => 'items', table => 'items',
            fields => {id => 'integer', amount => 'integer', ghost => 'string'},
            required_predicate => Selecto::Expression->ne('ghost', 'x')));
    for my $operation (qw(update delete)) {
        my $write = Selecto::Write::Command->new(operation => $operation, relation => 'items',
            ($operation eq 'update' ? (assignments => {amount => 99}) : ()), predicate => Selecto::Expression->eq('id', 1));
        is $code->(sub { $scoped->execute_write($write) }), 'query_error', "a required-predicate scope on it refuses the $operation";
    }
    is_deeply $db->selectall_arrayref('SELECT * FROM items'), [[1, 7]], 'and nothing is written';
};

done_testing;
