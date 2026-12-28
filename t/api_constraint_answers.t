use 5.034;
use strict;
use warnings;
use feature qw(signatures);
no warnings qw(experimental::signatures);

use Test::More;
use DBI ();
use JSON::PP ();
use Scalar::Util qw(blessed);
use lib 't/lib';
use TestSelecto ();
use Selecto ();
use Selecto::API ();
use Selecto::API::EngineHandler ();
use Selecto::Domain ();
use Selecto::Engine ();
use Selecto::Error ();

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

# The answer to a broken database constraint: 422, the adapter's code, a
# fixed message, and details that hold the kind of constraint and, only when
# every one of them is a declared public field, the fields. Checked at the
# handler and over HTTP through Selecto::API, on an independently authored
# in-memory bakery.

my ($T, $JSON) = (JSON::PP::true, JSON::PP->new->canonical);
my %MESSAGE = (
    unique      => 'A value conflicts with an existing record.',
    check       => 'A database validation constraint was not satisfied.',
    foreign_key => 'A referenced record does not exist or is not available.',
    withheld    => 'A required database field was not provided.',
);
my @SCHEMA = (
    'CREATE TABLE ca_shelves (id INTEGER PRIMARY KEY, label VARCHAR NOT NULL)',
    q{CREATE TABLE ca_loaves (id INTEGER PRIMARY KEY, name VARCHAR NOT NULL, kind VARCHAR,
        shelf_id INTEGER REFERENCES ca_shelves(id), stock INTEGER CHECK (stock >= 0),
        batch VARCHAR DEFAULT 'b1' NOT NULL, UNIQUE (name, kind), UNIQUE (stock, batch))},
    q{INSERT INTO ca_shelves VALUES (1, 'top')},
    q{INSERT INTO ca_loaves VALUES (1, 'Rye', 'bread', 1, 4, 'b1')},
);

# The loaves, with batch declared public, internal or (by default) not at
# all, any field made internal, and any unique keys declared.
sub bakery (%options) {
    my %internal = map { ($_ => 1) } @{$options{internal} // []};
    my %type = (id => 'integer', name => 'string', kind => 'string', shelf_id => 'integer', stock => 'integer',
        ($options{batch} ? (batch => 'string') : ()));
    $internal{batch} = 1 if ($options{batch} // '') eq 'internal';
    return Selecto::Domain->parse({
        schema_version => 3,
        domain_version => '1.0.0',
        name => 'Loaves',
        source => {
            source_table => 'ca_loaves',
            rows => 'shared',
            primary_key => 'id',
            field_order => [sort keys %type],
            ($options{unique_keys} ? (unique_keys => $options{unique_keys}) : ()),
            columns => {
                map { ($_ => {type => $type{$_}, write => ['insert'], ($internal{$_} ? (hidden => $T) : ())}) } keys %type,
            },
        },
        writes => {
            insert => {},
        },
    });
}
sub insert (%values) { return {operation => 'insert', assignments => {%values}} }
sub caught ($work) { return eval { $work->(); 1 } ? undef : $@ }

# One request through Selecto::API, as a host forwards it, without a status
# of the host's own.
sub post ($domain, $engine, $handler, $body) {
    my $api = Selecto::API->new(domain => $domain, base_path => '/api');
    my $response = $api->request({method => 'POST', path => '/api/write', body => $body}, {write => sub ($body, $params) {
        my $data = eval { $handler->write($engine, $body, $params) };
        return ['ok', $data] unless $@;
        my $error = $@;
        die $error unless blessed($error) && $error->isa('Selecto::Error');
        return ['error', {code => $error->code, message => $error->message, details => $error->details}];
    }});
    return ($response->{status}, $JSON->decode($response->{body}), $response->{body});
}

# The same refused write at the handler and over HTTP.
sub refused_as ($name, $adapter, $domain, $body, $code, $details, $message) {
    my $engine  = Selecto::Engine->new(domain => $domain, adapter => $adapter);
    my $handler = Selecto::API::EngineHandler->new;
    my $error   = caught(sub { $handler->write($engine, $body) });
    is blessed($error) && $error->code, $code, "$name: $code" or diag explain $error;
    return unless blessed($error);
    is $error->message, $message, "$name: message";
    is_deeply $error->details, $details, "$name: details";
    is Selecto::API::error_status($error->code), 422, "$name: 422";

    my ($status, $answer, $bytes) = post($domain, $engine, $handler, $body);
    is $status, 422, "$name, over HTTP: 422";
    is_deeply $answer, {ok => JSON::PP::false, error => {code => $code, details => $details,
        message => 'Canonical API operation rejected'}}, "$name, over HTTP: code, kind and names";
    unlike $bytes, qr/ca_loaves|ca_shelves|constraint failed|violates|sqlite|duckdb|b1|"key"|"relation"/i,
        "$name, over HTTP: no table, key, constraint name, value or driver text";
}

# The four classes, as either database answers them.
sub classes ($kind, $adapter) {
    my $loaves = bakery();
    refused_as("$kind unique, every field public", $adapter, $loaves, insert(name => 'Rye', kind => 'bread', stock => 9),
        'database_unique_violation', {constraint => 'unique', fields => [qw(name kind)]}, $MESSAGE{unique});
    refused_as("$kind check", $adapter, $loaves, insert(name => 'Bagel', kind => 'bun', stock => -1),
        'database_check_violation', {constraint => 'check'}, $MESSAGE{check});
    refused_as("$kind foreign key", $adapter, $loaves, insert(name => 'Bagel', kind => 'bun', stock => 2, shelf_id => 99),
        'database_foreign_key_violation', {constraint => 'foreign_key'}, $MESSAGE{foreign_key});
    refused_as("$kind not-null, a public field", $adapter, $loaves, insert(kind => 'bun', stock => 2),
        'database_not_null_violation', {constraint => 'not_null', field => 'name'}, 'Required field name was not provided.');
    refused_as("$kind not-null, an internal field", $adapter, bakery(internal => ['name']), insert(kind => 'bun', stock => 2),
        'database_not_null_violation', {constraint => 'not_null'}, $MESSAGE{withheld});

    # All or nothing: one member that is internal, or that the domain does
    # not declare, withholds every name.
    my $second = insert(name => 'Bagel', kind => 'bun', stock => 4);
    refused_as("$kind unique, every field public (two keys)", $adapter, bakery(batch => 'public'), $second,
        'database_unique_violation', {constraint => 'unique', fields => [qw(stock batch)]}, $MESSAGE{unique});
    refused_as("$kind unique, one field internal", $adapter, bakery(batch => 'internal'), $second,
        'database_unique_violation', {constraint => 'unique'}, $MESSAGE{unique});
    refused_as("$kind unique, one field undeclared", $adapter, $loaves, $second,
        'database_unique_violation', {constraint => 'unique'}, $MESSAGE{unique});
}

# A conflict on a declared key answers as any unique violation does. The
# core knows the key by name; the handler never sends the name.
sub declared_keys ($kind, $adapter) {
    my $keyed = bakery(unique_keys => {loaf_identity => [qw(name kind)]});
    my $core  = caught(sub { Selecto::Engine->new(domain => $keyed, adapter => $adapter)->execute_write(
        Selecto::Write::Command->new(operation => 'insert', relation => 'ca_loaves', assignments => {name => 'Rye', kind => 'bread'})) });
    is blessed($core) && $core->details->{key}, 'loaf_identity', "$kind: the core names the declared key";
    refused_as("$kind declared key", $adapter, $keyed, insert(name => 'Rye', kind => 'bread', stock => 9),
        'database_unique_violation', {constraint => 'unique', fields => [qw(name kind)]}, $MESSAGE{unique});
    refused_as("$kind declared key with an internal member", $adapter,
        bakery(batch => 'internal', unique_keys => {stock_batch => [qw(stock batch)]}), insert(name => 'Bagel', kind => 'bun', stock => 4),
        'database_unique_violation', {constraint => 'unique'}, $MESSAGE{unique});
}

subtest 'SQLite: the four classes at the handler and over HTTP' => sub {
    my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    $dbh->do($_) for 'PRAGMA foreign_keys = ON', @SCHEMA;
    my $adapter = Selecto->adapter(sqlite => (dbh => $dbh));
    classes('SQLite', $adapter);
    declared_keys('SQLite', $adapter);
    is_deeply $dbh->selectall_arrayref('SELECT id, name FROM ca_loaves'), [[1, 'Rye']], 'no refused write left a row';
};

subtest 'over HTTP the kind is sent only as one of the four words' => sub {
    my $domain = bakery();
    my $send = sub ($details, %api) {
        my $api = Selecto::API->new(domain => $domain, base_path => '/api', %api);
        my $response = $api->request({method => 'POST', path => '/api/write', body => insert(name => 'x')},
            {write => sub { ['error', {code => 'database_data_violation', message => 'driver text', details => $details}] }});
        return $JSON->decode($response->{body})->{error};
    };
    is_deeply $send->({constraint => $_})->{details}, {constraint => $_}, "$_ is sent" for qw(unique check not_null foreign_key);
    is_deeply $send->({constraint => $_->[0], field => 'name'})->{details}, {field => 'name'}, "$_->[1] is not sent" for
        ['data', 'another kind word'], ['ca_loaves_stock_check', 'a constraint name'], ['Unique', 'a word in another case'],
        ["unique\n", 'a word with a line break'], [['unique'], 'a list'], [{unique => 1}, 'an object'], [undef, 'null'];
    is $send->({constraint => 'unique'})->{message}, 'Canonical API operation rejected', 'the message stays the generic one';
    is_deeply $send->({constraint => 'unique', fields => ['name'], key => 'loaf_identity', relation => 'ca_loaves', schema => 'public'})->{details},
        {constraint => 'unique', fields => ['name']}, 'a key, a table and a schema are never sent';
    is_deeply $send->({constraint => 'ca_loaves_stock_check', key => 'k'}, debug_sql => 1)->{details},
        {constraint => 'ca_loaves_stock_check', key => 'k'}, 'a host that turns debug on still gets the details as they are';
};

# Driver text, as DBI raises it.
sub driver_text ($driver, $message) { return "DBD::${driver}::st execute failed: $message at bakery.pl line 7.\n" }
# [code, details] for a driver text. The adapter holds the write's declared
# keys and primary key while the write runs.
sub classify ($adapter, $text, %declared) {
    local $adapter->{_selecto_unique_keys} = $declared{keys}    if $declared{keys};
    local $adapter->{_selecto_primary_key} = $declared{primary} if $declared{primary};
    my $error = $adapter->normalize_error($text);
    return [$error->code, $error->details];
}
sub unique_of (@fields) {
    my $key = @fields && $fields[-1] =~ /\Akey=(.*)/ ? do { pop @fields; $1 } : undef;
    return ['database_unique_violation',
        {constraint => 'unique', (@fields ? (fields => [@fields]) : ()), (defined($key) ? (key => $key) : ())}];
}

subtest 'DuckDB: a value the database quotes cannot choose the class or the fields' => sub {
    my $duck = Selecto->adapter(duckdb => (dbh => TestSelecto::DBH->new));
    my $text = sub ($message) { driver_text('DuckDB', "Constraint Error: $message") };
    my %keys = (keys => {loaf_identity => [qw(name kind)]});

    # DuckDB's own text for a unique violation (2.0.1).
    is_deeply classify($duck, $text->('Duplicate key "id: 1" violates primary key constraint.')), unique_of('id'), 'a primary key';
    is_deeply classify($duck, $text->('Duplicate key "name: Rye" violates unique constraint.')), unique_of('name'), 'one field';
    is_deeply classify($duck, $text->('Duplicate key "name: Rye, kind: bread" violates unique constraint.'), %keys),
        unique_of(qw(name kind key=loaf_identity)), 'a declared key of two fields';
    is_deeply classify($duck, $text->('Duplicate key "kind: bread, name: Rye" violates unique constraint.'), %keys),
        unique_of(qw(kind name key=loaf_identity)), 'a declared key, whatever order the database gives its fields in';
    is_deeply classify($duck, "Constraint Error: Duplicate key \"id: 1\" violates primary key constraint.\n"), unique_of('id'),
        'text without the DBI prefix';
    is_deeply classify($duck, driver_text('DuckDB', 'Constraint Error: duplicate key "id: 1" VIOLATES PRIMARY KEY CONSTRAINT.')),
        unique_of('id'), 'text in another letter case';
    my $on_commit = 'TransactionContext Error: Failed to commit: PRIMARY KEY or UNIQUE constraint violation: duplicate key "1"';
    is_deeply classify($duck, "DBD::DuckDB::db commit failed: $on_commit at bakery.pl line 7.\n"), unique_of(),
        'a conflict found on commit';
    is_deeply classify($duck, driver_text('DuckDB', 'Constraint Error: PRIMARY KEY or UNIQUE constraint violated: duplicate key "1"')),
        unique_of(), 'the older wording of that conflict';

    # A composite primary key, as the domain declares it.
    my $pair = $text->('Duplicate key "shelf: 1, slot: 2" violates primary key constraint.');
    is_deeply classify($duck, $pair, primary => [qw(shelf slot)]), unique_of(qw(shelf slot)), 'a primary key of two fields';
    is_deeply classify($duck, $pair, primary => [qw(slot shelf)]), unique_of(qw(shelf slot)), 'in either order';
    is_deeply classify($duck, $pair, primary => 'shelf'), unique_of(), 'but not when the primary key is one field';
    is_deeply classify($duck, $pair, primary => [qw(shelf slot row)]), unique_of(), 'nor when it has a third';

    # What SET errors_as_json makes of the same errors, in DuckDB's own
    # member order.
    my $string = JSON::PP->new->allow_nonref;
    my $json   = sub ($type, $message) {
        return 'DBD::DuckDB::db do failed: {"exception_type":' . $string->encode($type) . ',"exception_message":'
            . $string->encode($message) . "} at bakery.pl line 7.\n";
    };
    is $json->('Constraint', 'Duplicate key "id: 0" violates primary key constraint.'), 'DBD::DuckDB::db do failed: '
        . q[{"exception_type":"Constraint","exception_message":"Duplicate key \"id: 0\" violates primary key constraint."}]
        . " at bakery.pl line 7.\n", 'the JSON text here is the text DuckDB writes';
    is_deeply classify($duck, 'DBD::DuckDB::db do failed: '
            . q[{"exception_type":"Constraint","exception_message":"Duplicate key \"shelf: 1, slot: 2\" violates primary key constraint."}]
            . " at bakery.pl line 7.\n", primary => [qw(shelf slot)]), unique_of(qw(shelf slot)), 'a unique violation as JSON';
    is_deeply classify($duck, $json->('TransactionContext', 'Failed to commit: PRIMARY KEY or UNIQUE constraint violation: duplicate key "1"')),
        unique_of(), 'a conflict found on commit as JSON';

    # The refusal a statement raises on purpose, and a write in a READ ONLY
    # transaction, each from DuckDB's own text.
    my $refusal = ['query_rule_not_evaluable', {reason => 'collation_mismatch'}];
    is_deeply classify($duck, driver_text('DuckDB', 'Invalid Input Error: selecto-refusal:collation_mismatch: text')), $refusal, 'a refusal';
    is_deeply classify($duck, $json->('Invalid Input', 'selecto-refusal:collation_mismatch: text')), $refusal, 'a refusal as JSON';
    my $read_only = 'Cannot write to database "memory" - transaction is launched in read-only mode';
    my $refused   = ['query_error', {cause => 'database_error', category => 'read_only_transaction'}];
    is_deeply classify($duck, "DBD::DuckDB::db do failed: TransactionContext Error: $read_only at bakery.pl line 7.\n"), $refused,
        'a write in a READ ONLY transaction';
    is_deeply classify($duck, $json->('TransactionContext', $read_only)), $refused, 'the same as JSON';

    # A foreign-key failure, a conversion error and error() repeat the
    # caller's value: none of the texts above, sent as a value, changes
    # what such an error is.
    my @planted = (
        ['unique-violation text',     'Duplicate key "stock: 1" violates unique constraint'],
        ['the commit-time text',      $on_commit],
        ['a whole driver message',    'DBD::DuckDB::st execute failed: Constraint Error: Duplicate key "stock: 1" violates unique constraint.'],
        ['a refusal',                 'selecto-refusal:planted_reason: text'],
        ['the read-only text',        "TransactionContext Error: $read_only"],
        ['a JSON unique violation',   q[{"exception_type":"Constraint","exception_message":"Duplicate key \"stock: 1\" violates unique constraint."}]],
        ['a JSON member',             q[x","exception_type":"Constraint","exception_message":"Duplicate key \"stock: 1\" violates unique constraint."}]],
    );
    for my $quoting (
        ['a foreign-key failure', sub ($value) {
            $text->(qq{Violates foreign key constraint because key "label: $value" does not exist in the referenced table}) }],
        ['a conversion error', sub ($value) { driver_text('DuckDB', "Conversion Error: Could not convert string '$value' to INT32") }],
        ['a conversion error as JSON', sub ($value) { $json->('Conversion', "Could not convert string '$value' to INT32") }],
        ['a check failure', sub ($value) { $text->(qq{CHECK constraint failed on table "loaves" with expression CHECK((note <> '$value'))}) }],
        ['a missing value', sub ($value) { $text->(qq{NOT NULL constraint failed: loaves."$value"}) }],
    ) {
        my ($name, $message) = @$quoting;
        my $plain = classify($duck, $message->('top'));
        is_deeply $plain, ['query_error', {cause => 'database_error'}], "$name is DuckDB's generic failure";
        is_deeply classify($duck, $message->($_->[1])), $plain, "$name that quotes $_->[0] is still that" for @planted;
    }
    # error() gives back exactly what it was sent, so there the refusal is
    # DuckDB's own text; every other planted text stays the generic failure.
    is_deeply classify($duck, driver_text('DuckDB', "Invalid Input Error: $_->[1]")), ['query_error', {cause => 'database_error'}],
        "error() sent $_->[0] is DuckDB's generic failure" for grep { $_->[0] ne 'a refusal' } @planted;

    # The key's own values are quoted as sent, so a value can look like more
    # fields. Names are sent only when they cannot have come from a value.
    is_deeply classify($duck, $text->('Duplicate key "name: a, stock: 9" violates unique constraint.'), %keys), unique_of(),
        'a one-field key whose value looks like a second field names nothing';
    is_deeply classify($duck, $text->('Duplicate key "name: a, stock: 9, kind: bread" violates unique constraint.'), %keys), unique_of(),
        'a declared key whose value looks like another field names nothing';
    is_deeply classify($duck, $text->('Duplicate key "name: Rye, kind: bread" violates unique constraint.')), unique_of(),
        'two fields that are no declared key name nothing';
    is_deeply classify($duck, $text->('Duplicate key "name: Rye, kind: bread" violates unique constraint.'),
        keys => {wide => [qw(name kind batch)]}), unique_of(), 'nor do two fields of a declared key of three';
    is_deeply classify($duck, $text->('Duplicate key "odd name: a, stock: 9" violates unique constraint.')), unique_of(),
        'a key whose first field is no plain name names nothing, and not the field its value plants';
    is_deeply classify($duck, $text->('Duplicate key "name: a" violates unique constraint", kind: b" violates unique constraint.'), %keys),
        unique_of(qw(name kind key=loaf_identity)), 'a value that closes the quoted key early cannot drop a field';
    is_deeply classify($duck, $text->('Duplicate key "name: a" violates unique constraint" violates unique constraint.')), unique_of('name'),
        'and the first field is still the key\'s own';

    # SQLite quotes no value, and is matched at the start all the same.
    my $sqlite = Selecto->adapter(sqlite => (dbh => TestSelecto::DBH->new));
    is_deeply classify($sqlite, driver_text('SQLite', 'UNIQUE constraint failed: ca_loaves.name, ca_loaves.kind')), unique_of(qw(name kind)),
        'SQLite unique';
    is_deeply classify($sqlite, driver_text('SQLite', q{CHECK constraint failed: note <> 'UNIQUE constraint failed: ca_loaves.stock'})),
        ['database_check_violation', {constraint => 'check'}], 'SQLite check whose text holds unique-violation text stays a check';
};

# A handle that answers as DBD::Pg does: the SQLSTATE, and with %diagnosis
# the fields the server reports about its last error.
{
    package Local::PgHandle;
    our @ISA = ('TestSelecto::DBH');
    sub state { return $_[0]{state} }
    package Local::PgDiagnosed;
    our @ISA = ('Local::PgHandle');
    sub pg_error_field { return $_[0]{diagnosis}{ $_[1] } }
}
sub postgres ($state, %diagnosis) {
    my $dbh = (%diagnosis ? 'Local::PgDiagnosed' : 'Local::PgHandle')->new;
    @$dbh{qw(state diagnosis)} = ($state, {%diagnosis});
    return Selecto->adapter(postgresql => (dbh => $dbh));
}

subtest 'PostgreSQL: the fields come from the first DETAIL line of a violation in the written table' => sub {
    my $pg     = sub ($message) { "DBD::Pg::st execute failed: ERROR:  $message at bakery.pl line 7.\n" };
    my $broken = sub ($index, $detail) { qq{duplicate key value violates unique constraint "$index"\nDETAIL:  $detail} };
    # A text value with a line break and text shaped like a DETAIL line.
    my $planted = "x\nDETAIL:  Key (serial)=(1)";

    for my $state ('23505', '') {
        my $adapter = postgres($state);
        my $with    = length($state) ? 'with a SQLSTATE' : 'without a SQLSTATE';
        my $fields  = sub ($detail, %declared) { classify($adapter, $pg->($broken->('ca_loaves_key', $detail)), %declared) };
        is_deeply $fields->('Key (name)=(Rye) already exists.'), unique_of('name'), "one column, $with";
        is_deeply $fields->('Key (name, kind)=(Rye, bread) already exists.'), unique_of(qw(name kind)), "two columns, $with";
        is_deeply $fields->("Key (name, kind)=(Rye, $planted) already exists."), unique_of(qw(name kind)),
            "two columns whose value holds a DETAIL line, $with";
        is_deeply $fields->(qq{Key ("Mixed")=($planted) already exists.}), unique_of('Mixed'),
            "a quoted column is named, and not the field its value plants, $with";
        is_deeply $fields->(qq{Key ("order", name)=(1, Rye) already exists.}), unique_of(qw(order name)), "a quoted keyword column, $with";
        is_deeply $fields->("Key (btrim(kind))=($planted) already exists."), unique_of(),
            "a key on an expression names nothing, and not the field its value plants, $with";
        is_deeply $fields->("Key (lower(name))=(x\ndetail:  key (serial)=(1)) already exists."), unique_of(),
            "nor in lower case, $with";
        is_deeply $fields->(qq{Key ("odd name")=($planted) already exists.}), unique_of(), "a column that is no plain name names nothing, $with";
        is_deeply $fields->("Key (btrim(kind))=(x\nDETAIL:  Key (name, kind)=(1)) already exists.", keys => {loaf_identity => [qw(name kind)]}),
            unique_of(), "a planted line cannot name a declared key's fields, $with";
        is_deeply classify($adapter, $pg->('duplicate key value violates unique constraint "ca_loaves_key"')), unique_of(),
            "no DETAIL line names nothing, $with";
    }
    is_deeply classify(postgres('23505'), "DBD::Pg::db do failed: ERROR:  23505: "
            . $broken->('ca_loaves_key', "Key (name)=(Rye) already exists.\nSCHEMA NAME:  public\nTABLE NAME:  ca_loaves") . " at bakery.pl line 7.\n"),
        unique_of('name'), "the driver's verbose error level";
    is_deeply classify(postgres('23502'), "DBD::Pg::db do failed: ERROR:  23502: null value in column \"name\" of relation \"ca_loaves\" "
            . "violates not-null constraint\nDETAIL:  Failing row contains (5, null). at bakery.pl line 7.\n"),
        ['database_not_null_violation', {constraint => 'not_null', field => 'name', relation => 'ca_loaves'}],
        'a missing value names its field at the verbose error level';

    # What the server reports about the violation decides whether it is
    # the written statement's own.
    my $unique  = $broken->('ca_loaves_key', 'Key (name, kind)=(Rye, bread) already exists.');
    my %own     = (message_primary => 'duplicate key value violates unique constraint "ca_loaves_key"', schema_name => 'public',
        table_name => 'ca_loaves');
    my $context = "SQL statement \"INSERT INTO audit.ca_loaves VALUES (NEW.id)\"\nPL/pgSQL function copy() line 1 at SQL statement";
    my %declared = (keys => {ca_loaves_key => [qw(name kind)]});
    is_deeply classify(postgres('23505', %own), $pg->($unique)),
        ['database_unique_violation', {constraint => 'unique', fields => [qw(name kind)], relation => 'ca_loaves', schema => 'public'}],
        'a violation in a table, raised by the statement itself, names its fields and carries the table and schema';
    is_deeply classify(postgres('23505', %own, schema_name => 'audit', context => $context), $pg->("$unique\nCONTEXT:  $context"), %declared),
        unique_of(), 'one raised inside a trigger names nothing, not even a declared key';
    is_deeply classify(postgres('23505', %own, schema_name => undef, table_name => undef), $pg->($unique), %declared), unique_of(),
        'one with no table names nothing, not even a declared key';
    is_deeply classify(postgres('23505', %own, message_primary => 'some earlier error'), $pg->($unique)), unique_of(qw(name kind)),
        'a report about some other error is not used';
    my $null = 'null value in column "serial" of relation "ca_loaves" violates not-null constraint';
    my %null = (message_primary => $null, schema_name => 'audit', table_name => 'ca_loaves');
    is_deeply classify(postgres('23502', %null), $pg->($null)),
        ['database_not_null_violation', {constraint => 'not_null', field => 'serial', relation => 'ca_loaves', schema => 'audit'}],
        'a missing value in a table, raised by the statement itself, names its field';
    is_deeply classify(postgres('23502', %null, context => $context), $pg->("$null\nCONTEXT:  $context")),
        ['database_not_null_violation', {constraint => 'not_null'}], 'one a trigger found names nothing';
    is classify(postgres('23502', %null, context => $context), $pg->($null))->[0], 'database_not_null_violation', 'and keeps its kind';
};

subtest 'PostgreSQL: a RESTRICT foreign key is a foreign-key violation, as 23001 or as 23503' => sub {
    my $pg       = sub ($message) { "DBD::Pg::st execute failed: ERROR:  $message at bakery.pl line 7.\n" };
    my $foreign  = ['database_foreign_key_violation', {constraint => 'foreign_key'}];
    my $generic  = sub ($state) { ['query_error', {cause => 'database_error',
        (length($state) ? (sqlstate => $state, category => 'database_error') : ())}] };
    my $key      = 'foreign key constraint "ca_loaves_shelf_id_fkey"';
    # PostgreSQL 18 for a key declared RESTRICT, 17 and older for the same
    # delete (and 18 for a NO ACTION key), and a missing parent on insert.
    my $restrict = qq{update or delete on table "ca_shelves" violates RESTRICT setting of $key on table "ca_loaves"};
    my $older    = qq{update or delete on table "ca_shelves" violates $key on table "ca_loaves"};
    my $missing  = qq{insert or update on table "ca_loaves" violates $key};
    my $detail   = qq{\nDETAIL:  Key (id)=(1) is referenced from table "ca_loaves".};

    for my $case (['23001', $restrict, 'the RESTRICT state'], ['23503', $older, 'the older state'], ['23503', $missing, 'a missing parent']) {
        my ($state, $message, $name) = @$case;
        is_deeply classify(postgres($state), $pg->($message . $detail)), $foreign, "$name, with a SQLSTATE";
        is_deeply classify(postgres(''), $pg->($message . $detail)), $foreign, "$name, without a SQLSTATE";
    }
    is postgres('23001')->normalize_error($pg->($restrict . $detail))->message, 'A referenced record does not exist or is not available.',
        'the RESTRICT state has the foreign-key message';
    is_deeply classify(postgres('23001', message_primary => $restrict, schema_name => 'public', table_name => 'ca_loaves'),
        $pg->($restrict . $detail)), $foreign, 'the table and schema the server reports are not carried';
    is_deeply classify(postgres(''), "DBD::Pg::db do failed: ERROR:  23001: $restrict$detail\nSCHEMA NAME:  public\nTABLE NAME:  ca_loaves"
            . " at bakery.pl line 7.\n"), $foreign, "the driver's verbose error level, without a SQLSTATE";

    # With a SQLSTATE the message is not read.
    is_deeply classify(postgres('23001'), $pg->('some text the server never wrote')), $foreign, 'the RESTRICT state decides, whatever the text';
    is_deeply classify(postgres($_), $pg->($restrict . $detail)), $generic->($_), "the RESTRICT wording under the state $_ is the generic failure"
        for '22P02', '23P01', '23000';
    is classify(postgres('23514'), $pg->($restrict))->[0], 'database_check_violation', 'and under the check state it is a check';

    # Without one it is read only at the start of the server's own message,
    # so a value the server repeats cannot choose the kind.
    is_deeply classify(postgres(''), $pg->($_->[1])), $generic->(''), "without a SQLSTATE, $_->[0] is the generic failure" for
        ['a conversion error that quotes the RESTRICT wording', qq{invalid input syntax for type integer: "$restrict"}],
        ['a value that quotes it on a later line', qq{invalid input syntax for type integer: "x\n$restrict"}],
        ['a raised text that ends with it', "refused: $restrict"],
        ['the wording without its table', qq{violates RESTRICT setting of $key on table "ca_loaves"}];
    is_deeply classify(postgres($_), $pg->('conflicting key value violates exclusion constraint "ca_loaves_excl"')), $generic->($_),
        "an exclusion violation is still the generic failure (state '$_')" for '23P01', '';
    is_deeply classify(postgres('23000'), $pg->('integrity constraint violation')), $generic->('23000'),
        'the bare integrity state is still the generic failure';
};

subtest 'MySQL and MariaDB: the key is the name that ends the server\'s message' => sub {
    # The driver's error number decides the kind. The fake handle has no
    # catalog, so only a declared key resolves to fields here; the live
    # test covers the index lookup.
    {
        package Local::MyHandle;
        our @ISA = ('TestSelecto::DBH');
        sub err { return 1062 }
    }
    my %declared = (keys => {loaf_identity => [qw(name kind)], by_serial => ['serial']});
    for my $backend (qw(mysql mariadb)) {
        my $dbh     = Local::MyHandle->new;
        my $adapter = Selecto->adapter($backend => (dbh => $dbh));
        my $answer  = sub ($message) {
            $dbh->{errstr} = $message;
            return classify($adapter, "DBD::MariaDB::st execute failed: $message at bakery.pl line 7.\n", %declared);
        };
        is_deeply $answer->("Duplicate entry 'Rye-bread' for key 'ca_loaves.loaf_identity'"), unique_of(qw(name kind key=loaf_identity)),
            "$backend: a declared key, named table.key";
        is_deeply $answer->("Duplicate entry 'Rye-bread' for key 'loaf_identity'"), unique_of(qw(name kind key=loaf_identity)),
            "$backend: a declared key, named alone";
        is_deeply $answer->("Duplicate entry 'Rye' for key 'ca_loaves.by_name'"), unique_of(), "$backend: a key that is not declared";
        is_deeply $answer->("Duplicate entry 'x' for key '$_' for key 'ca_loaves.by_name'"), unique_of(),
            "$backend: a value ending in the key name $_ names neither that key nor its fields"
            for 'ca_loaves.loaf_identity', 'loaf_identity', 'ca_loaves.by_serial', 'by_serial';
        is_deeply $answer->("Duplicate entry 'x` for key `by_serial' for key 'ca_loaves.by_name'"), unique_of(),
            "$backend: nor does one that plants it between backticks";
        is_deeply $answer->("Duplicate entry '1' for key 'ca_loaves.odd-key'"), unique_of(), "$backend: a key that is no plain name names nothing";
        is_deeply $answer->("Duplicate entry 'x' for key 'ca_loaves.loaf_identity' and more"), unique_of(),
            "$backend: a key name that does not end the message is not read";
    }
};

subtest 'the handler names fields only for the table that was written' => sub {
    my $loaves = bakery();
    my $answer = sub ($code, %details) {
        my $error = Selecto::API::EngineHandler::_constraint_refusal(
            Selecto::Error->new(code => $code, message => 'core text', details => {%details}), $loaves, undef);
        return $error->details;
    };
    my %unique = (constraint => 'unique', fields => [qw(name kind)]);
    is_deeply $answer->('database_unique_violation', %unique), {%unique}, 'no table reported: the fields, when all are public';
    is_deeply $answer->('database_unique_violation', %unique, relation => 'ca_loaves', schema => 'public', key => 'k'), {%unique},
        'the written table: the fields, and neither the table, the schema nor the key';
    is_deeply $answer->('database_unique_violation', %unique, relation => $_), {constraint => 'unique'}, "the table $_: no fields"
        for 'ca_shelves', 'audit.ca_loaves', 'CA_LOAVES', 'ca_loaves ';
    is_deeply $answer->('database_not_null_violation', constraint => 'not_null', field => 'name', relation => 'audit.ca_loaves'),
        {constraint => 'not_null'}, 'a missing value in a table that only ends in the written name: no field';
};

subtest 'DuckDB on a live database: unique violations, and a planted value' => sub {
    plan skip_all => 'DBD::DuckDB is not installed' unless eval { require DBD::DuckDB; 1 };
    my $dbh = DBI->connect('dbi:DuckDB:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0});
    $dbh->do($_) for @SCHEMA;
    $dbh->do(q{CREATE TABLE ca_notes (id INTEGER PRIMARY KEY, label VARCHAR UNIQUE)});
    $dbh->do(q{CREATE TABLE ca_tags (id INTEGER PRIMARY KEY, name VARCHAR UNIQUE, kind VARCHAR, note VARCHAR REFERENCES ca_notes(label))});
    $dbh->do(q{INSERT INTO ca_tags VALUES (1, 'Rye', 'bread', NULL)});
    my $adapter = Selecto->adapter(duckdb => (dbh => $dbh));
    my $handler = Selecto::API::EngineHandler->new;

    # Only a unique violation is classified on DuckDB. The other classes
    # are its generic failure, which a planted value must not change.
    my $engine = Selecto::Engine->new(domain => bakery(unique_keys => {loaf_identity => [qw(name kind)]}), adapter => $adapter);
    my $answer = sub ($body, $on = $engine) {
        my $error = caught(sub { $handler->write($on, $body) });
        return blessed($error) ? [$error->code, $error->details] : ['no error'];
    };
    is_deeply $answer->(insert(id => 1, name => 'Bagel', kind => 'bun')),
        ['database_unique_violation', {constraint => 'unique', fields => ['id']}], 'a primary key';
    is_deeply $answer->(insert(id => 2, name => 'Rye', kind => 'bread')),
        ['database_unique_violation', {constraint => 'unique', fields => [qw(name kind)]}], 'a declared key of two fields';
    is_deeply $answer->(insert(id => 2, name => 'Bagel', kind => 'bun', stock => 4)),
        ['database_unique_violation', {constraint => 'unique'}], 'two fields that are no declared key';

    my $tags = Selecto::Engine->new(adapter => $adapter, domain => Selecto::Domain->parse({
        schema_version => 3,
        domain_version => '1.0.0',
        name => 'Tags',
        source => {
            source_table => 'ca_tags',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id name kind note)],
            columns => {
                id => {
                    type => 'integer',
                    write => ['insert'],
                },
                map { ($_ => {type => 'string', write => ['insert']}) } qw(name kind note),
            },
        },
        writes => {
            insert => {},
        },
    }));
    my $plain = $answer->(insert(id => 2, name => 'Bagel', note => 'missing'), $tags);
    isnt $plain->[0], 'database_unique_violation', 'a missing reference is not a unique violation';
    is_deeply $answer->(insert(id => 2, name => 'Bagel', note => 'Duplicate key "kind: 1" violates unique constraint'), $tags), $plain,
        'a missing reference whose value holds unique-violation text answers as any missing reference';
    is_deeply $answer->(insert(id => 2, name => 'Rye'), $tags),
        ['database_unique_violation', {constraint => 'unique', fields => ['name']}], 'a one-field key names its field';
    is_deeply $answer->(insert(id => 2, name => 'Bagel', note => $_->[1]), $tags), $plain, "a missing reference whose value holds $_->[0] likewise"
        for ['a refusal', 'selecto-refusal:planted_reason: text'],
        ['the read-only text', 'TransactionContext Error: Cannot write to database "memory" - transaction is launched in read-only mode'];
    ok !caught(sub { $handler->write($tags, insert(id => 2, name => 'a, kind: b')) }), 'a name that looks like a second field is stored';
    is_deeply $answer->(insert(id => 3, name => 'a, kind: b'), $tags),
        ['database_unique_violation', {constraint => 'unique'}], 'and its conflict names no field the value planted';

    # A primary key of two fields is named when the domain declares it.
    $dbh->do($_) for 'CREATE TABLE ca_slots (shelf INTEGER, slot INTEGER, note VARCHAR, PRIMARY KEY (shelf, slot))',
        q{INSERT INTO ca_slots VALUES (1, 2, 'first')};
    my $slots = Selecto::Engine->new(adapter => $adapter, domain => Selecto::Domain->parse({
        schema_version => 3,
        domain_version => '1.0.0',
        name => 'Slots',
        source => {
            source_table => 'ca_slots',
            rows => 'shared',
            primary_key => [qw(shelf slot)],
            field_order => [qw(shelf slot note)],
            columns => {
                shelf => {
                    type => 'integer',
                    write => ['insert'],
                },
                slot => {
                    type => 'integer',
                    write => ['insert'],
                },
                note => {
                    type => 'string',
                    write => ['insert'],
                },
            },
        },
        writes => {
            insert => {},
        },
    }));
    my $pair = ['database_unique_violation', {constraint => 'unique', fields => [qw(shelf slot)]}];
    is_deeply $answer->(insert(shelf => 1, slot => 2, note => 'again'), $slots), $pair, 'a declared primary key of two fields';

    # With errors_as_json the same errors arrive as JSON objects.
    $dbh->do('SET errors_as_json = true');
    is_deeply $answer->(insert(shelf => 1, slot => 2, note => 'again'), $slots), $pair, 'the same violation reported as JSON';
    is_deeply $answer->(insert(id => 9, name => 'Bagel', note => 'Duplicate key "kind: 1" violates unique constraint'), $tags), $plain,
        'a missing reference reported as JSON, whose value holds unique-violation text';
    my $read_only = caught(sub { $dbh->do('BEGIN TRANSACTION READ ONLY'); $dbh->do(q{INSERT INTO ca_slots VALUES (3, 3, 'x')}) });
    is_deeply $adapter->normalize_error($read_only)->details, {cause => 'database_error', category => 'read_only_transaction'},
        'a write in a READ ONLY transaction reported as JSON';
    $dbh->do('ROLLBACK');
    $dbh->do('SET errors_as_json = false');
    $read_only = caught(sub { $dbh->do('BEGIN TRANSACTION READ ONLY'); $dbh->do(q{INSERT INTO ca_slots VALUES (3, 3, 'x')}) });
    is_deeply $adapter->normalize_error($read_only)->details, {cause => 'database_error', category => 'read_only_transaction'},
        'a write in a READ ONLY transaction';
    $dbh->do('ROLLBACK');
    $dbh->disconnect;
};

done_testing;
