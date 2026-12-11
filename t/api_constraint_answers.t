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
        schema_version => 1, domain_version => '1.0.0', domain_fingerprint => 'sha256:loaves', name => 'Loaves',
        source => {source_table => 'ca_loaves', primary_key => 'id', fields => [sort keys %type], associations => {},
            columns => {map { ($_ => {type => $type{$_}, ($internal{$_} ? (internal => $T) : ())}) } keys %type}},
        schemas => {}, joins => {},
        writes => {operations => {insert => {enabled => $T}},
            fields => {map { ($_ => {insertable => $T}) } grep { !$internal{$_} } keys %type},
            ($options{unique_keys} ? (unique_keys => $options{unique_keys}) : ())},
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
    is_deeply $send->({constraint => 'ca_loaves_stock_check', key => 'k'}, debug_sql => 1)->{details},
        {constraint => 'ca_loaves_stock_check', key => 'k'}, 'a host that turns debug on still gets the details as they are';
};

# Driver text, as DBI raises it.
sub driver_text ($driver, $message) { return "DBD::${driver}::st execute failed: $message at bakery.pl line 7.\n" }
sub classify ($adapter, $text, $keys = undef) {
    # The adapter holds the write's declared keys while the write runs.
    local $adapter->{_selecto_unique_keys} = $keys if $keys;
    my $error = $adapter->normalize_error($text);
    return [$error->code, $error->details->{fields} // [], $error->details->{key}];
}

subtest 'a value the database quotes cannot choose the class or the fields' => sub {
    my $duck = Selecto->adapter(duckdb => (dbh => TestSelecto::DBH->new));
    my $text = sub ($message) { driver_text('DuckDB', "Constraint Error: $message") };
    my %keys = (loaf_identity => [qw(name kind)]);

    # DuckDB's own text for a unique violation (2.0.1).
    is_deeply classify($duck, $text->('Duplicate key "id: 1" violates primary key constraint.')),
        ['database_unique_violation', ['id'], undef], 'DuckDB primary key';
    is_deeply classify($duck, $text->('Duplicate key "name: Rye" violates unique constraint.')),
        ['database_unique_violation', ['name'], undef], 'DuckDB unique, one field';
    is_deeply classify($duck, $text->('Duplicate key "name: Rye, kind: bread" violates unique constraint.'), \%keys),
        ['database_unique_violation', [qw(name kind)], 'loaf_identity'], 'DuckDB unique, a declared key of two fields';
    is_deeply classify($duck, "Constraint Error: Duplicate key \"id: 1\" violates primary key constraint.\n"),
        ['database_unique_violation', ['id'], undef], 'DuckDB text without the DBI prefix';
    is_deeply classify($duck, "DBD::DuckDB::db commit failed: TransactionContext Error: Failed to commit: "
            . qq{PRIMARY KEY or UNIQUE constraint violation: duplicate key "1" at bakery.pl line 7.\n}),
        ['database_unique_violation', [], undef], 'DuckDB text for a conflict found on commit';

    # A foreign-key failure and a conversion error repeat the caller's value.
    my $planted = 'Duplicate key "stock: 1" violates unique constraint';
    for my $quoting (
        ['a foreign-key failure', sub ($value) {
            $text->(qq{Violates foreign key constraint because key "label: $value" does not exist in the referenced table}) }],
        ['a conversion error', sub ($value) { driver_text('DuckDB', "Conversion Error: Could not convert string '$value' to INT32") }],
        ['an unrelated error', sub ($value) { driver_text('DuckDB', "Invalid Input Error: $value") }],
    ) {
        my ($name, $message) = @$quoting;
        my ($plain, $steered) = map { classify($duck, $message->($_)) } 'top', $planted;
        isnt $plain->[0], 'database_unique_violation', "DuckDB $name is not a unique violation";
        is_deeply $steered, $plain, "DuckDB $name that quotes unique-violation text is classified as it is without it";
        my $on_commit = 'TransactionContext Error: Failed to commit: PRIMARY KEY or UNIQUE constraint violation: duplicate key "1"';
        is_deeply classify($duck, $message->($on_commit)), $plain, "DuckDB $name that quotes the commit-time text likewise";
    }

    # The key's own values are quoted as sent, so a value can look like more
    # fields. Names are sent only when they cannot have come from a value.
    is_deeply classify($duck, $text->('Duplicate key "name: a, stock: 9" violates unique constraint.'), \%keys),
        ['database_unique_violation', [], undef], 'a one-field key whose value looks like a second field names nothing';
    is_deeply classify($duck, $text->('Duplicate key "name: a, stock: 9, kind: bread" violates unique constraint.'), \%keys),
        ['database_unique_violation', [], undef], 'a declared key whose value looks like another field names nothing';
    is_deeply classify($duck, $text->('Duplicate key "name: Rye, kind: bread" violates unique constraint.')),
        ['database_unique_violation', [], undef], 'two fields that are no declared key name nothing';
    is_deeply classify($duck, $text->('Duplicate key "name: a" violates unique constraint", kind: b" violates unique constraint.'), \%keys),
        ['database_unique_violation', [qw(name kind)], 'loaf_identity'], 'a value that closes the quoted key early cannot drop a field';
    is_deeply classify($duck, $text->('Duplicate key "name: a" violates unique constraint" violates unique constraint.')),
        ['database_unique_violation', ['name'], undef], 'and the first field is still the key\'s own';

    # SQLite quotes no value, and is matched at the start all the same.
    my $sqlite = Selecto->adapter(sqlite => (dbh => TestSelecto::DBH->new));
    is_deeply classify($sqlite, driver_text('SQLite', 'UNIQUE constraint failed: ca_loaves.name, ca_loaves.kind')),
        ['database_unique_violation', [qw(name kind)], undef], 'SQLite unique';
    is_deeply classify($sqlite, driver_text('SQLite', q{CHECK constraint failed: note <> 'UNIQUE constraint failed: ca_loaves.stock'})),
        ['database_check_violation', [], undef], 'SQLite check whose text holds unique-violation text stays a check';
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
        schema_version => 1, domain_version => '1.0.0', name => 'Tags',
        source => {source_table => 'ca_tags', primary_key => 'id', fields => [qw(id name kind note)], associations => {},
            columns => {id => {type => 'integer'}, map { ($_ => {type => 'string'}) } qw(name kind note)}},
        schemas => {}, joins => {},
        writes => {operations => {insert => {enabled => $T}}, fields => {map { ($_ => {insertable => $T}) } qw(id name kind note)}},
    }));
    my $plain = $answer->(insert(id => 2, name => 'Bagel', note => 'missing'), $tags);
    isnt $plain->[0], 'database_unique_violation', 'a missing reference is not a unique violation';
    is_deeply $answer->(insert(id => 2, name => 'Bagel', note => 'Duplicate key "kind: 1" violates unique constraint'), $tags), $plain,
        'a missing reference whose value holds unique-violation text answers as any missing reference';
    is_deeply $answer->(insert(id => 2, name => 'Rye'), $tags),
        ['database_unique_violation', {constraint => 'unique', fields => ['name']}], 'a one-field key names its field';
    ok !caught(sub { $handler->write($tags, insert(id => 2, name => 'a, kind: b')) }), 'a name that looks like a second field is stored';
    is_deeply $answer->(insert(id => 3, name => 'a, kind: b'), $tags),
        ['database_unique_violation', {constraint => 'unique'}], 'and its conflict names no field the value planted';
    $dbh->disconnect;
};

done_testing;
