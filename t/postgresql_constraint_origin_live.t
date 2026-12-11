use 5.034;
use strict;
use warnings;
use feature qw(signatures);
no warnings qw(experimental::signatures);

use Test::More;
use JSON::PP ();
use Scalar::Util qw(blessed);
use lib 't/lib';
use TestPostgreSQL ();
use Selecto ();
use Selecto::API::EngineHandler ();
use Selecto::Domain ();
use Selecto::Engine ();
use Selecto::Write ();

plan skip_all => 'API PostgreSQL database is not configured' unless TestPostgreSQL->configured;
plan skip_all => 'DBD::Pg is not installed' unless eval { require DBI; require DBD::Pg; 1 };

# Which fields a broken constraint names on a live PostgreSQL: only those of
# a violation the server places in the written table and that the written
# statement raised itself, read from the server's own DETAIL line. Run at
# the driver's default and verbose error levels, in a database of its own.

TestPostgreSQL->isolate_database;
my $dbh = TestPostgreSQL->connect;
my $T   = JSON::PP::true;
# A text value with a line break and text shaped like a DETAIL line.
my $planted = "x\nDETAIL:  Key (serial)=(1)";
$dbh->do($_) for
    'CREATE SCHEMA audit',
    q{CREATE TABLE co_loaves (id int PRIMARY KEY, name text NOT NULL, kind text, "Mixed" text, serial int, UNIQUE (name, kind))},
    'CREATE UNIQUE INDEX co_loaves_trim ON co_loaves (btrim(kind))',
    'CREATE UNIQUE INDEX co_loaves_mixed ON co_loaves ("Mixed")',
    'CREATE UNIQUE INDEX co_loaves_serial ON co_loaves (serial)',
    'CREATE TABLE co_orders (id int PRIMARY KEY, name text, serial int)',
    'CREATE TABLE audit.co_orders (id int, name text UNIQUE, serial int NOT NULL)',
    q{CREATE FUNCTION co_copy_order() RETURNS trigger LANGUAGE plpgsql AS
        $$ BEGIN INSERT INTO audit.co_orders VALUES (NEW.id, NEW.name, NEW.serial); RETURN NEW; END $$},
    'CREATE TRIGGER co_orders_copy BEFORE INSERT ON co_orders FOR EACH ROW EXECUTE FUNCTION co_copy_order()',
    'CREATE TABLE co_tools (id int PRIMARY KEY, tool_id int, slot text)',
    q{CREATE FUNCTION co_tool_guard() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN
        IF NEW.slot = 'taken' THEN RAISE EXCEPTION 'duplicate key value violates unique constraint "tool_slot"'
            USING ERRCODE = 'unique_violation', DETAIL = 'Key (tool_id, slot)=(x) already exists.'; END IF;
        RETURN NEW; END $$},
    'CREATE TRIGGER co_tools_guard BEFORE INSERT ON co_tools FOR EACH ROW EXECUTE FUNCTION co_tool_guard()',
    q{INSERT INTO audit.co_orders VALUES (0, 'dup', 0)};
$dbh->do('INSERT INTO co_loaves VALUES (1, ?, ?, ?, 1)', undef, 'Rye', $planted, $planted);

sub domain ($name, $table, $types, %writes) {
    return Selecto::Domain->parse({
        schema_version => 1, domain_version => '1.0.0', domain_fingerprint => "sha256:$table", name => $name,
        source => {source_table => $table, primary_key => 'id', fields => [sort keys %$types], associations => {},
            columns => {map { ($_ => {type => $types->{$_}}) } keys %$types}},
        schemas => {}, joins => {},
        writes => {operations => {insert => {enabled => $T}}, fields => {map { ($_ => {insertable => $T}) } keys %$types}, %writes},
    });
}
my $adapter = Selecto->adapter(postgresql => (dbh => $dbh));
my %engine  = map { ($_->[0] => Selecto::Engine->new(domain => domain(@$_), adapter => $adapter)) }
    ['Loaves', 'co_loaves', {id => 'integer', name => 'string', kind => 'string', Mixed => 'string', serial => 'integer'}],
    ['Orders', 'co_orders', {id => 'integer', name => 'string', serial => 'integer'}],
    # The key is declared, so the core would name it and its fields for a conflict of its own.
    ['Tools', 'co_tools', {id => 'integer', tool_id => 'integer', slot => 'string'}, unique_keys => {tool_slot => [qw(tool_id slot)]}];
my $handler = Selecto::API::EngineHandler->new;

# [code, message, details] of a refused insert, as the API handler answers it.
sub answer ($on, %values) {
    my $error = eval { $handler->write($engine{$on}, {operation => 'insert', assignments => {%values}}); undef } // $@;
    return blessed($error) ? [$error->code, $error->message, $error->details] : ["not refused: $error"];
}
# The same refusal as the core raises it, before the handler filters it.
sub core ($on, $table, %values) {
    my $error = eval { $engine{$on}->execute_write(
        Selecto::Write::Command->new(operation => 'insert', relation => $table, assignments => {%values})); undef } // $@;
    return blessed($error) ? [$error->code, $error->details] : ["not refused: $error"];
}
my ($unique, $conflict) = ('database_unique_violation', 'A value conflicts with an existing record.');
my $withheld = ['database_not_null_violation', 'A required database field was not provided.', {constraint => 'not_null'}];

for my $level ([1, 'default'], [2, 'verbose']) {
    local $dbh->{pg_errorlevel} = $level->[0];
    my $at = "at the $level->[1] error level";

    is_deeply answer('Loaves', id => 1, name => 'Bagel'),
        [$unique, $conflict, {constraint => 'unique', fields => ['id']}], "a primary key names its field $at";
    is_deeply answer('Loaves', id => 2, name => 'Rye', kind => $planted),
        [$unique, $conflict, {constraint => 'unique', fields => [qw(name kind)]}],
        "a key of two columns names both, whatever its value holds, $at";
    is_deeply answer('Loaves', id => 2, name => 'Bagel', kind => $planted),
        [$unique, $conflict, {constraint => 'unique'}],
        "a key on an expression names nothing, and not the field its value plants, $at";
    is_deeply answer('Loaves', id => 2, name => 'Bagel', Mixed => $planted),
        [$unique, $conflict, {constraint => 'unique', fields => ['Mixed']}],
        "a quoted column is named, and not the field its value plants, $at";
    is_deeply answer('Loaves', id => 2),
        ['database_not_null_violation', 'Required field name was not provided.', {constraint => 'not_null', field => 'name'}],
        "a missing value names its field $at";
    is_deeply core('Loaves', 'co_loaves', id => 2, name => 'Rye', kind => $planted),
        [$unique, {constraint => 'unique', fields => [qw(name kind)], relation => 'co_loaves', schema => 'public'}],
        "the core's error carries the table and schema the server reports $at";

    # A trigger on the written table inserts into a table of the same name
    # in another schema, with a unique key and a required column of its own.
    is_deeply answer('Orders', id => 1, name => 'dup', serial => 1), [$unique, $conflict, {constraint => 'unique'}],
        "a unique violation a trigger raised in another schema's table names nothing $at";
    is_deeply answer('Orders', id => 2, name => 'fresh'), $withheld,
        "a missing value a trigger found in another schema's table names nothing $at";
    is_deeply core('Orders', 'co_orders', id => 1, name => 'dup', serial => 1), [$unique, {constraint => 'unique'}],
        "nor does the core's error $at";

    # A trigger raises the unique-violation state itself: no table at all.
    is_deeply answer('Tools', id => 1, tool_id => 1, slot => 'taken'), [$unique, $conflict, {constraint => 'unique'}],
        "a unique violation a trigger raised by hand names nothing $at";
    is_deeply core('Tools', 'co_tools', id => 1, tool_id => 1, slot => 'taken'), [$unique, {constraint => 'unique'}],
        "and its message cannot name a declared key $at";
}
is_deeply $dbh->selectall_arrayref('SELECT (SELECT count(*) FROM co_loaves), (SELECT count(*) FROM co_orders),
    (SELECT count(*) FROM co_tools), (SELECT count(*) FROM audit.co_orders)'), [[1, 0, 0, 1]], 'no refused write left a row';
$dbh->disconnect;
done_testing;
