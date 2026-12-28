use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use Selecto::API ();
use Selecto::API::EngineHandler ();
use Selecto::Domain ();
use Selecto::Engine ();
use Selecto::Expression ();
use Selecto::PostgreSQL ();
use lib 't/lib';
use TestPostgreSQL ();

plan skip_all => 'API PostgreSQL database is not configured' unless TestPostgreSQL->configured;
plan skip_all => 'DBD::Pg is not installed' unless eval { require DBI; require DBD::Pg; 1 };
my $dbh = TestPostgreSQL->connect;
$dbh->do('CREATE TEMP TABLE records(id INTEGER PRIMARY KEY,name TEXT NOT NULL,tenant_id INTEGER,secret TEXT)');
$dbh->do(q{INSERT INTO records VALUES(1,'a',7,'s'),(2,'b',8,'s'),(3,'c',7,'s')});
my $domain = Selecto::Domain->parse({
    schema_version => 3,
    domain_version => '1.0.0',
    name => 'Records',
    source => {
        source_table => 'records',
        rows => 'shared',
        primary_key => 'id',
        field_order => [qw(id name tenant_id secret)],
        columns => {
            id => {
                type => 'integer',
                write => ['insert'],
            },
            name => {
                type => 'string',
                write => ['insert', 'update'],
            },
            tenant_id => {
                type => 'integer',
                write => ['insert'],
            },
            secret => {
                type => 'string',
                hidden => JSON::PP::true,
            },
        },
    },
    writes => {
        insert => {
            returning => ['id','name'],
        },
        update => {
            bulk => JSON::PP::true,
            expected_cardinality => 'many',
            returning => ['id','name'],
        },
        delete => {
            bulk => JSON::PP::true,
            expected_cardinality => 'many',
            returning => ['name'],
        },
        upsert => {
            conflict_targets => [['id']],
            returning => ['name'],
        },
    },
});
my $adapter = Selecto::PostgreSQL->new(temporary_relations => 1,dbh => $dbh);
my $unscoped = Selecto::Engine->new(domain => $domain, adapter => $adapter);
my $engine = Selecto::Engine->new(
    domain => $domain->with_required_predicate(Selecto::Expression->eq('tenant_id',7)),
    adapter => $adapter);
my $handler = Selecto::API::EngineHandler->new;
my $one = {operation => 'update', assignments => {name => 'single'},
    filters => [{field => 'id', op => 'eq', value => 1}], returning => ['id','name']};
is_deeply $handler->write($engine,$one),
    {operation => 'update', affected_rows => 1, values => {id => 1, name => 'single'}},
    'Perl returning is a values object';
my $bulk = {operation => 'update', assignments => {name => 'bulk'},
    filters => [{field => 'id', op => 'gte', value => 1}], expected_count => 2, returning => ['name']};
is_deeply $handler->write($engine,$bulk),
    {operation => 'update', affected_rows => 2, values => {name => 'bulk'}},
    'Perl bulk returning exposes the first returned record and total affected count';
my $mismatch = {%$bulk, assignments => {name => 'rollback'}, expected_count => 1};
ok !eval { $handler->write($engine,$mismatch); 1 }, 'mismatch rejects';
is_deeply $dbh->selectall_arrayref('SELECT id,name FROM records ORDER BY id'),
    [[1,'bulk'],[2,'b'],[3,'bulk']], 'mismatch rolls back all rows and scope protects the other tenant';
my $insert = {operation => 'insert', assignments => {id => 4, name => 'inserted', tenant_id => 7},
    returning => ['id','name']};
is_deeply $handler->write($engine,$insert)->{values}, {id => 4, name => 'inserted'}, 'insert returning';
my $upsert = {operation => 'upsert', assignments => {id => 4, name => 'upserted', tenant_id => 7},
    conflict_target => ['id'], upsert_update_fields => ['name'], returning => ['name']};
is_deeply $handler->write($unscoped,$upsert)->{values}, {name => 'upserted'}, 'unscoped upsert returning';
my $delete = {operation => 'delete', filters => [{field => 'id', op => 'in', value => [1,2,3]}],
    expected_count => 2, returning => ['name']};
is_deeply $handler->write($engine,$delete),
    {operation => 'delete', affected_rows => 2, values => {name => 'bulk'}}, 'bulk delete returning';
is_deeply $dbh->selectall_arrayref('SELECT id,name FROM records ORDER BY id'),
    [[2,'b'],[4,'upserted']], 'only scoped records were deleted';

my $duplicate = eval {
    $handler->write($unscoped, {operation => 'insert',
        assignments => {id => 4, name => 'duplicate', tenant_id => 7}});
    undef;
} // $@;
is $duplicate->code, 'database_unique_violation',
    'live PostgreSQL duplicate key retains its public error code';
is_deeply $duplicate->details, {constraint => 'unique', fields => ['id']},
    'live duplicate key reports the field without leaking its value';

my $missing_database_field = eval {
    $handler->write($unscoped, {operation => 'insert',
        assignments => {id => 5, name => undef, tenant_id => 7}});
    undef;
} // $@;
is $missing_database_field->code, 'database_not_null_violation',
    'live PostgreSQL not-null failure retains its public error code';
is_deeply $missing_database_field->details,
    {constraint => 'not_null', field => 'name'},
    'live not-null failure reports the public field, no relation and no row values';
$dbh->do('ALTER TABLE records ADD FOREIGN KEY (tenant_id) REFERENCES records(id) NOT VALID');
$dbh->do(q{ALTER TABLE records ADD CHECK (name <> 'invalid')});
my $missing_reference = eval {
    $handler->write($unscoped, {operation => 'insert',
        assignments => {id => 5, name => 'private missing parent', tenant_id => 9}});
    undef;
} // $@;
is $missing_reference->code, 'database_foreign_key_violation',
    'live PostgreSQL foreign-key failure retains its public error code';
is $missing_reference->message, 'A referenced record does not exist or is not available.',
    'foreign-key message does not reveal the missing key';
is_deeply $missing_reference->details, {constraint => 'foreign_key'},
    'foreign-key details contain only the safe category';

my $failed_check = eval {
    $handler->write($unscoped, {operation => 'insert',
        assignments => {id => 5, name => 'invalid', tenant_id => 2}});
    undef;
} // $@;
is $failed_check->code, 'database_check_violation',
    'live PostgreSQL check failure retains its public error code';
is $failed_check->message, 'A database validation constraint was not satisfied.',
    'check message does not reveal the rejected row';
is_deeply $failed_check->details, {constraint => 'check'},
    'check details contain only the safe category';
is_deeply $dbh->selectall_arrayref('SELECT id,name FROM records ORDER BY id'),
    [[2,'b'],[4,'upserted']], 'all failed inserts leave persisted rows unchanged';

# A parent that a foreign key declared RESTRICT still references. PostgreSQL
# 18 reports its delete, or a change of its key, as SQLSTATE 23001 and older
# servers as 23503; the caller gets the foreign-key answer either way. A
# RESTRICT key is checked at the statement even when it is declared
# DEFERRABLE INITIALLY DEFERRED.
$dbh->do($_) for
    'CREATE TEMP TABLE shelves(pk INTEGER PRIMARY KEY,id INTEGER NOT NULL UNIQUE,label TEXT NOT NULL)',
    'CREATE TEMP TABLE loaves(id INTEGER PRIMARY KEY,shelf_id INTEGER
        REFERENCES shelves(id) ON DELETE RESTRICT ON UPDATE RESTRICT)',
    'CREATE TEMP TABLE crates(id INTEGER PRIMARY KEY,shelf_id INTEGER
        REFERENCES shelves(id) ON DELETE RESTRICT ON UPDATE RESTRICT DEFERRABLE INITIALLY DEFERRED)',
    q{INSERT INTO shelves VALUES(1,1,'top'),(2,2,'middle'),(3,3,'spare')},
    'INSERT INTO loaves VALUES(1,1)', 'INSERT INTO crates VALUES(1,2)';
my $shelves = Selecto::Domain->parse({
    schema_version => 3,
    domain_version => '1.0.0',
    name => 'Shelves',
    source => {
        source_table => 'shelves',
        rows => 'shared',
        primary_key => 'pk',
        field_order => [qw(pk id label)],
        columns => {
            pk => {
                type => 'integer',
            },
            id => {
                type => 'integer',
                write => ['update'],
            },
            label => {
                type => 'string',
                write => ['update'],
            },
        },
    },
    writes => {
        update => {},
        delete => {},
    },
});
my $shelf_engine = Selecto::Engine->new(domain => $shelves, adapter => $adapter);
my $restrict_state = $dbh->{pg_server_version} >= 180000 ? '23001' : '23503';
ok !eval { $dbh->do('DELETE FROM shelves WHERE id = 1'); 1 }, 'the server refuses to delete a referenced shelf';
is $dbh->state, $restrict_state, "this server reports a RESTRICT foreign key as $restrict_state";
my $json = JSON::PP->new->canonical;
for my $case (
    ['delete of a referenced parent', {operation => 'delete', filters => [{field => 'pk', op => 'eq', value => 1}]}],
    ['key update of a referenced parent', {operation => 'update', assignments => {id => 11},
        filters => [{field => 'pk', op => 'eq', value => 1}]}],
    ['delete of a parent referenced by a deferred key', {operation => 'delete', filters => [{field => 'pk', op => 'eq', value => 2}]}],
    ['key update of a parent referenced by a deferred key', {operation => 'update', assignments => {id => 12},
        filters => [{field => 'pk', op => 'eq', value => 2}]}],
) {
    my ($name, $body) = @$case;
    my $refused = eval { $handler->write($shelf_engine, $body); undef } // $@;
    is eval { $refused->code }, 'database_foreign_key_violation', "RESTRICT $name is a foreign-key violation"
        or diag explain $refused;
    next unless eval { $refused->isa('Selecto::Error') };
    is $refused->message, 'A referenced record does not exist or is not available.', "RESTRICT $name has the fixed message";
    is_deeply $refused->details, {constraint => 'foreign_key'}, "RESTRICT $name details contain only the kind";
    is Selecto::API::error_status($refused->code), 422, "RESTRICT $name is 422";

    # The same refusal as a host forwards it through Selecto::API.
    my $response = Selecto::API->new(domain => $shelves, base_path => '/api')->request(
        {method => 'POST', path => '/api/write', body => $body},
        {write => sub { my ($sent, $params) = @_;
            my $data = eval { $handler->write($shelf_engine, $sent, $params) };
            return ['ok', $data] unless $@;
            my $error = $@;
            die $error unless eval { $error->isa('Selecto::Error') };
            return ['error', {code => $error->code, message => $error->message, details => $error->details}];
        }});
    is $response->{status}, 422, "RESTRICT $name, over HTTP: 422";
    is_deeply $json->decode($response->{body}), {ok => JSON::PP::false, error => {
        code => 'database_foreign_key_violation', details => {constraint => 'foreign_key'},
        message => 'Canonical API operation rejected'}}, "RESTRICT $name, over HTTP: the code and the kind";
    unlike $response->{body}, qr/shelves|loaves|crates|fkey|shelf_id|violates|restrict|23001|23503|referenced from/i,
        "RESTRICT $name, over HTTP: no table, constraint name, key or driver text";
}
is_deeply $dbh->selectall_arrayref('SELECT id FROM shelves ORDER BY id'), [[1],[2],[3]],
    'every refused write left the shelves as they were';
is_deeply $handler->write($shelf_engine, {operation => 'delete', filters => [{field => 'pk', op => 'eq', value => 3}]}),
    {operation => 'delete', affected_rows => 1}, 'a shelf nothing references is deleted';
$dbh->disconnect;
done_testing;
