use 5.034;
use strict;
use warnings;

use Test::More;
use DBI ();
use JSON::PP ();
use lib 't/lib';
use TestSelecto;
use Selecto;

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

sub exception (&) {
    my ($operation) = @_;
    my $ok = eval { $operation->(); 1 };
    return undef if $ok;
    return $@;
}

my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', undef, undef, {
    RaiseError => 1, PrintError => 0, AutoCommit => 1,
});
$dbh->do(q{CREATE TABLE items (id integer primary key, tenant_id integer not null default 7, status text, total decimal not null default 0)});
$dbh->do(q{CREATE TABLE item_notes (id integer primary key, item_id integer not null, note text)});
$dbh->do(q{CREATE TABLE item_note_tags (id integer primary key, item_note_id integer not null, tag text)});
$dbh->do(q{INSERT INTO items VALUES (1, 7, 'active', 10.5)});

my $domain = TestSelecto::writable_domain(
    name => 'Items', table => 'items',
    fields => { id => 'integer', tenant_id => 'integer', status => 'string', total => 'decimal' },
    tenant_field => 'tenant_id',
);
my $engine = Selecto::Engine->new(
    domain => $domain, adapter => Selecto->adapter(sqlite => (dbh => $dbh)),
    scope => { tenant => 7 },
);

# Direct constructor cannot smuggle hostile order directions or pagination values.
for my $direction ('desc; drop table items', 'DESCENDING', '') {
    my $error = exception {
        Selecto::Query->new(orders => [[Selecto::Expression->field('id'), $direction]]);
    };
    isa_ok($error, 'Selecto::Error');
    is($error->code, 'invalid_query', "constructor rejects order direction '$direction'");
}
for my $key (qw(limit_value offset_value)) {
    my $error = exception { Selecto::Query->new($key => '10; drop table items') };
    isa_ok($error, 'Selecto::Error');
    is($error->code, 'invalid_query', "constructor rejects non-numeric $key");
}

# Writes are bound to the domain by default.
my $wrong_relation = Selecto::Write::Command->new(
    operation => 'update', relation => 'item_notes', assignments => { note => 'x' },
);
my $error = exception { $engine->preview_write($wrong_relation) };
is($error->code, 'write_relation_mismatch', 'write previews cross the domain governance boundary');
$error = exception { $engine->execute_write($wrong_relation) };
is($error->code, 'write_relation_mismatch', 'ungoverned cross-table write is rejected');

$error = exception { $engine->execute_write(Selecto::Write::Command->new(
    operation => 'update', relation => 'items', assignments => { undeclared => 'x' },
    predicate => Selecto::Expression->eq('id', 1),
)) };
is($error->code, 'unknown_field', 'write of an undeclared column is rejected');

$error = exception { $engine->execute_batch(Selecto::Write::Batch->new(
    Selecto::Write::Command->new(operation => 'insert', relation => 'other_table', assignments => { id => 1 }),
)) };
is($error->code, 'write_relation_mismatch', 'batch commands are validated too');

my $ok = eval {
    $engine->execute_write(Selecto::Write::Command->new(
        operation => 'update', relation => 'items',
        assignments => { status => 'approved' }, predicate => Selecto::Expression->eq('id', 1),
    ));
    1;
};
ok($ok, 'governed write against declared fields still succeeds');

# Contract-declared writes enforce per-field permissions and enabled operations.
my $contract_domain = Selecto::Domain->parse({
    schema_version => 3,
    name => 'ContractItems',
    source => {
        source_table => 'items',
        primary_key => 'id',
        rows => { tenant => 'tenant_id' },
        field_order => ['id', 'tenant_id', 'status', 'total'],
        columns => {
            id => {
                type => 'integer',
            },
            tenant_id => {
                type => 'integer',
            },
            status => {
                type => 'string',
                write => ['update'],
            },
            total => {
                type => 'decimal',
            },
        },
    },
    writes => {
        update => {},
    },
});
is($contract_domain->tenant_field, 'tenant_id', 'canonical parse forwards the tenant field');
my $contract_engine = Selecto::Engine->new(domain => $contract_domain, adapter => $engine->adapter, scope => {tenant => 7});

$error = exception { $contract_engine->execute_write(Selecto::Write::Command->new(
    operation => 'insert', relation => 'items', assignments => { status => 'x' },
)) };
is($error->code, 'write_operation_not_enabled', 'insert is rejected when not enabled');

$error = exception { $contract_engine->execute_write(Selecto::Write::Command->new(
    operation => 'update', relation => 'items', assignments => { total => 1 },
    predicate => Selecto::Expression->eq('id', 1),
)) };
is($error->code, 'write_field_not_writable', 'undeclared writable field is rejected');

# Tenant scope must be a positive conjunct; negations and OR branches fail closed.
my $unscoped_engine = Selecto::Engine->new(domain => $domain, adapter => $engine->adapter);
my $guarded_scope = sub {
    my ($scope) = @_;
    my $query = $engine->query->where(Selecto::Expression->eq('status', 'active'));
    return $unscoped_engine->enforce_query_evidence(Selecto::Write::Command->new(
        operation => 'update', relation => 'items',
        assignments => { status => 'approved' },
        scope_predicate => $scope,
    ), Selecto::QueryEnforcement->capture($domain, $query));
};

my $x = 'Selecto::Expression';
$error = exception { $guarded_scope->($x->not($x->eq('tenant_id', 7))) };
is($error->code, 'missing_tenant_scope', 'negated tenant scope fails closed');

$error = exception { $guarded_scope->($x->any($x->eq('tenant_id', 7), $x->eq('status', 'active'))) };
is($error->code, 'missing_tenant_scope', 'OR-branched tenant scope fails closed');

$error = exception { $guarded_scope->($x->all($x->ne('status', 'blocked'), $x->eq('tenant_id', 7))) };
ok(!defined($error), 'positive AND-conjunct tenant scope is accepted')
    or diag("unexpected error: " . ($error // ''));

$error = exception { $guarded_scope->($x->in('tenant_id', 7, 8)) };
ok(!defined($error), 'literal in-list over the tenant field is accepted')
    or diag("unexpected error: " . ($error // ''));

# Deletes honor the operations switches: a contract enabling only update
# cannot delete.
my $update_only = Selecto::Domain->parse({
    schema_version => 3,
    name => 'UpdateOnly',
    source => {
        source_table => 'items',
        rows => 'shared',
        primary_key => 'id',
        field_order => ['id', 'status'],
        columns => {
            id => {
                type => 'integer',
            },
            status => {
                type => 'string',
                write => ['update'],
            },
        },
    },
    writes => {
        update => {},
    },
});
my $update_only_engine = Selecto::Engine->new(domain => $update_only, adapter => $engine->adapter);
$error = exception { $update_only_engine->execute_write(Selecto::Write::Command->new(
    operation => 'delete', relation => 'items', predicate => Selecto::Expression->eq('id', 1),
)) };
is($error->code, 'write_operation_not_enabled', 'delete is rejected when not enabled by the contract');

# Upserts cannot smuggle non-updatable fields through upsert_update_fields,
# and metadata field references must be declared.
my $contract_engine_full = Selecto::Engine->new(domain => Selecto::Domain->parse({
    schema_version => 3,
    name => 'UpsertItems',
    source => {
        source_table => 'items',
        primary_key => 'id',
        rows => { tenant => 'tenant_id' },
        field_order => ['id', 'tenant_id', 'status', 'total'],
        columns => {
            id => {
                type => 'integer',
                write => ['insert'],
            },
            tenant_id => {
                type => 'integer',
            },
            status => {
                type => 'string',
                write => ['insert'],
            },
            total => {
                type => 'decimal',
                write => ['insert', 'update'],
            },
        },
    },
    writes => {
        insert => { returning => 'all' },
        update => { returning => 'all' },
        delete => { returning => 'all' },
        upsert => {
            conflict_targets => [['tenant_id', 'id']],
        },
    },
}), adapter => $engine->adapter, scope => {tenant => 7});

my $upsert = sub {
    my (%metadata) = @_;
    return $contract_engine_full->execute_write(Selecto::Write::Command->new(
        operation => 'upsert', relation => 'items',
        assignments => { id => 9, status => 'x', total => 1 },
        metadata => { conflict_target => ['tenant_id', 'id'], %metadata },
    ));
};
$error = exception { $upsert->(upsert_update_fields => ['status']) };
is($error->code, 'write_field_not_writable', 'upsert cannot update a field declared updatable false');
$error = exception { $upsert->(upsert_update_fields => ['undeclared_col']) };
is($error->code, 'unknown_field', 'upsert update fields must be declared');
$error = exception { $upsert->(upsert_update_fields => [], conflict_target => ['tenant_id', 'nope']) };
is($error->code, 'unknown_field', 'conflict target fields must be declared');
$error = exception { $contract_engine_full->execute_write(Selecto::Write::Command->new(
    operation => 'insert', relation => 'items', assignments => { id => 10 },
    metadata => { returning => ['not_a_field'] },
)) };
is($error->code, 'undeclared_write_identifier', 'returning fields must be declared');

# Nested form contracts resolve through relationship.domain.source and deeper.
$dbh->do('DELETE FROM item_notes');
$dbh->do(q{CREATE TABLE IF NOT EXISTS item_note_tags (id integer primary key, item_note_id integer not null, tag text)});
$dbh->do('DELETE FROM item_note_tags');
my $form_domain = Selecto::Domain->parse({
    schema_version => 3,
    name => 'FormItems',
    source => {
        source_table => 'items',
        rows => 'shared',
        primary_key => 'id',
        field_order => ['id', 'status'],
        columns => {
            id => {
                type => 'integer',
            },
            status => {
                type => 'string',
                write => ['insert'],
            },
        },
        associations => {
            notes => {
                to => 'notes',
                on => { id => 'item_id' },
                join => 'left',
                cardinality => 'many',
                owned => JSON::PP::true,
                write => ['insert'],
            },
        },
    },
    schemas => {
        notes => {
            source_table => 'item_notes',
            rows => 'shared',
            primary_key => 'id',
            field_order => ['id', 'item_id', 'note'],
            columns => {
                id => {
                    type => 'integer',
                },
                item_id => {
                    type => 'integer',
                },
                note => {
                    type => 'string',
                    write => ['insert'],
                },
            },
            associations => {
                tags => {
                    to => 'tags',
                    on => { id => 'item_note_id' },
                    join => 'left',
                    cardinality => 'many',
                    owned => JSON::PP::true,
                    write => ['insert'],
                },
            },
        },
        tags => {
            source_table => 'item_note_tags',
            rows => 'shared',
            primary_key => 'id',
            field_order => ['id', 'item_note_id', 'tag'],
            columns => {
                id => {
                    type => 'integer',
                },
                item_note_id => {
                    type => 'integer',
                },
                tag => {
                    type => 'string',
                    write => ['insert'],
                },
            },
        },
    },
    writes => {
        insert => { returning => 'all' },
    },
});
my $form_engine = Selecto::Engine->new(domain => $form_domain, adapter => $engine->adapter);
my $form_graph = Selecto::Write::Graph->new(nodes => [
    { id => 'root', command => Selecto::Write::Command->new(
        operation => 'insert', relation => 'items', assignments => { status => 'open' },
        metadata => { returning => ['id'] },
    ) },
    { id => 'note', command => Selecto::Write::Command->new(
        operation => 'insert', relation => 'item_notes', assignments => { note => 'hello' },
    ), bindings => [{field => 'item_id', from => 'root', key => 'id'}] },
]);
my $capability_error = exception { $form_engine->execute_graph($form_graph) };
if ($engine->adapter->write_capabilities->{write_graph}) {
    is($capability_error, undef, 'forms-contract graph executes on modern SQLite');
    is($dbh->selectrow_array(q{SELECT count(*) FROM item_notes n JOIN items i ON i.id=n.item_id WHERE n.note='hello' AND i.status='open'}),
        1, 'child is bound to the inserted governed parent');
} else {
    is($capability_error->code, 'write_capability_missing', 'older SQLite rejects graph execution');
}

# A genuine root -> child -> grandchild graph passes every level of the
# nested contract tree.
my $deep_graph = Selecto::Write::Graph->new(nodes => [
    { id => 'root', command => Selecto::Write::Command->new(
        operation => 'insert', relation => 'items', assignments => { status => 'open' },
        metadata => { returning => ['id'] },
    ) },
    { id => 'note', command => Selecto::Write::Command->new(
        operation => 'insert', relation => 'item_notes', assignments => { note => 'hi' },
    ), bindings => [{field => 'item_id', from => 'root', key => 'id'}] },
    { id => 'tag', command => Selecto::Write::Command->new(
        operation => 'insert', relation => 'item_note_tags', assignments => { tag => 'keep' },
    ), bindings => [{field => 'item_note_id', from => 'note', key => 'id'}] },
]);
my $deep_error;
{
    local $SIG{__WARN__} = sub { die "warning escaped governance: @_" };
    $deep_error = exception { $form_engine->execute_graph($deep_graph) };
}
if ($engine->adapter->write_capabilities->{write_graph}) {
    is($deep_error, undef, 'root-to-child-to-grandchild graph executes without warnings');
    is($dbh->selectrow_array(q{SELECT count(*) FROM item_note_tags t JOIN item_notes n ON n.id=t.item_note_id JOIN items i ON i.id=n.item_id WHERE t.tag='keep' AND n.note='hi' AND i.status='open'}),
        1, 'grandchild bindings persist through the declared parent');
} else {
    is($deep_error->code, 'write_capability_missing', 'older SQLite rejects deep graphs');
}

# The grandchild cannot skip its parent and bind straight from the root.
my $skipped_grandchild = Selecto::Write::Graph->new(nodes => [
    { id => 'root', command => Selecto::Write::Command->new(
        operation => 'insert', relation => 'items', assignments => { status => 'open' },
        metadata => { returning => ['id'] },
    ) },
    { id => 'note', command => Selecto::Write::Command->new(
        operation => 'insert', relation => 'item_notes', assignments => { note => 'hi' },
    ), bindings => [{field => 'item_id', from => 'root', key => 'id'}] },
    { id => 'tag', command => Selecto::Write::Command->new(
        operation => 'insert', relation => 'item_note_tags', assignments => { tag => 'keep' },
    ), bindings => [{field => 'item_note_id', from => 'root', key => 'id'}] },
]);
$error = exception { $form_engine->execute_graph($skipped_grandchild) };
is($error->code, 'write_relation_mismatch',
    'grandchildren must bind through their declared parent node');

my $hostile_graph = Selecto::Write::Graph->new(nodes => [
    { id => 'root', command => Selecto::Write::Command->new(
        operation => 'insert', relation => 'items', assignments => { status => 'open' },
        metadata => { returning => ['id'] },
    ) },
    { id => 'note', command => Selecto::Write::Command->new(
        operation => 'insert', relation => 'item_notes', assignments => { undeclared => 'x' },
    ), bindings => [{field => 'item_id', from => 'root', key => 'id'}] },
]);
$error = exception { $form_engine->execute_graph($hostile_graph) };
is($error->code, 'unknown_field', 'child assignments are checked against the nested contract');

my $bad_binding = Selecto::Write::Graph->new(nodes => [
    { id => 'root', command => Selecto::Write::Command->new(
        operation => 'insert', relation => 'items', assignments => { status => 'open' },
        metadata => { returning => ['id'] },
    ) },
    { id => 'note', command => Selecto::Write::Command->new(
        operation => 'insert', relation => 'item_notes', assignments => { note => 'hi' },
    ), bindings => [{field => 'smuggled_id', from => 'root', key => 'id'}] },
]);
$error = exception { $form_engine->execute_graph($bad_binding) };
is($error->code, 'write_relation_mismatch',
    'bindings must match the declared relationship child_key');

# A grandchild cannot bind directly from the root, skipping its parent edge.
my $skipped_edge = Selecto::Write::Graph->new(nodes => [
    { id => 'root', command => Selecto::Write::Command->new(
        operation => 'insert', relation => 'items', assignments => { status => 'open' },
        metadata => { returning => ['id'] },
    ) },
    { id => 'note', command => Selecto::Write::Command->new(
        operation => 'insert', relation => 'item_notes', assignments => { note => 'hi' },
    ), bindings => [{field => 'item_id', from => 'root', key => 'id'}] },
    { id => 'deep', command => Selecto::Write::Command->new(
        operation => 'insert', relation => 'items', assignments => {},
    ), bindings => [{field => 'status', from => 'note', key => 'id'}] },
]);
$error = exception { $form_engine->execute_graph($skipped_edge) };
is($error->code, 'write_relation_mismatch', 'edges must be declared on the referenced parent node');

# Binding the generated parent id into a non-key field is rejected.
my $wrong_field = Selecto::Write::Graph->new(nodes => [
    { id => 'root', command => Selecto::Write::Command->new(
        operation => 'insert', relation => 'items', assignments => { status => 'open' },
        metadata => { returning => ['id'] },
    ) },
    { id => 'note', command => Selecto::Write::Command->new(
        operation => 'insert', relation => 'item_notes', assignments => {},
    ), bindings => [{field => 'note', from => 'root', key => 'id'}] },
]);
$error = exception { $form_engine->execute_graph($wrong_field) };
is($error->code, 'write_relation_mismatch', 'the parent key must land in the declared child_key field');

# Deletes validate returning metadata too.
$error = exception { $engine->execute_write(Selecto::Write::Command->new(
    operation => 'delete', relation => 'items', predicate => Selecto::Expression->eq('id', 1),
    metadata => { returning => ['secret'] },
)) };
like($error->code, qr/\A(?:unknown_field|undeclared_write_identifier|returning_policy_violation)\z/, 'delete returning fields must be declared');

# Malformed metadata produces typed errors, not raw Perl failures.
$error = exception { $engine->execute_write(Selecto::Write::Command->new(
    operation => 'update', relation => 'items', assignments => { status => 'x' },
    predicate => Selecto::Expression->eq('id', 1),
    metadata => { returning => 'status' },
)) };
is($error->code, 'invalid_write', 'non-array returning fails with a typed error');
$error = exception { $upsert->(upsert_update_fields => 'status') };
is($error->code, 'invalid_write', 'non-array upsert update fields fail with a typed error');
$error = exception { $upsert->(upsert_update_fields => ['total'], conflict_target => 'id') };
like($error->code, qr/\A(?:invalid_write|tenant_scope_conflict_target)\z/, 'non-array conflict target fails with a typed error');

# Present-but-malformed write contract sections fail closed at domain load.
for my $malformed (
    { operations => [] },
    { update => [] },
) {
    $error = exception { Selecto::Domain->parse({
        schema_version => 3,
        name => 'Broken',
        source => {
            source_table => 'items',
            rows => 'shared',
            primary_key => 'id',
            field_order => ['id', 'status'],
            columns => {
                id => { type => 'integer' },
                status => { type => 'string' },
            },
        },
        writes => $malformed,
    }) };
    ok($error && $error->code =~ /\A(?:invalid_domain|unknown_domain_key)\z/, 'malformed write sections are rejected as invalid domains');
}

# Malformed association write list fails closed at domain load.
$error = exception { Selecto::Domain->parse({
    schema_version => 3,
    name => 'BadOps',
    source => {
        source_table => 'items',
        rows => 'shared',
        primary_key => 'id',
        field_order => ['id', 'status'],
        columns => {
            id => { type => 'integer' },
            status => { type => 'string', write => ['insert'] },
        },
        associations => {
            notes => {
                to => {
                    source_table => 'item_notes',
                    rows => 'shared',
                    primary_key => 'id',
                    columns => { id => { type => 'integer' }, item_id => { type => 'integer' }, note => { type => 'string', write => ['insert'] } },
                },
                on => { id => 'item_id' },
                join => 'left',
                cardinality => 'many',
                owned => JSON::PP::true,
                write => 'insert',
            },
        },
    },
    writes => { insert => { returning => 'all' } },
}) };
is($error && $error->code, 'invalid_domain', 'scalar write permission on owned association is rejected as an invalid domain');

# Duplicate declarations of one physical edge with different nested
# permissions are rejected instead of being chosen by relationship name.
my $duplicate_edge_domain = Selecto::Domain->parse({
    schema_version => 3,
    name => 'DuplicateEdge',
    source => {
        source_table => 'items',
        rows => 'shared',
        primary_key => 'id',
        field_order => ['id', 'status'],
        columns => {
            id => { type => 'integer' },
            status => { type => 'string', write => ['insert'] },
        },
        associations => {
            a_notes => {
                to => {
                    source_table => 'item_notes',
                    rows => 'shared',
                    primary_key => 'id',
                    columns => { id => { type => 'integer' }, item_id => { type => 'integer' }, note => { type => 'string', write => ['insert'] } },
                },
                on => { id => 'item_id' },
                join => 'left',
                cardinality => 'many',
                owned => JSON::PP::true,
                write => ['insert'],
            },
            b_notes => {
                to => {
                    source_table => 'item_notes',
                    rows => 'shared',
                    primary_key => 'id',
                    columns => { id => { type => 'integer' }, item_id => { type => 'integer' }, note => { type => 'string' } },
                },
                on => { id => 'item_id' },
                join => 'left',
                cardinality => 'many',
                owned => JSON::PP::true,
                write => ['insert'],
            },
        },
    },
    writes => { insert => { returning => 'all' } },
});
my $duplicate_engine = Selecto::Engine->new(domain => $duplicate_edge_domain, adapter => $engine->adapter);
$error = exception { $duplicate_engine->execute_graph(Selecto::Write::Graph->new(nodes => [
    { id => 'root', command => Selecto::Write::Command->new(
        operation => 'insert', relation => 'items', assignments => { status => 'open' },
        metadata => { returning => ['id'] },
    ) },
    { id => 'note', command => Selecto::Write::Command->new(
        operation => 'insert', relation => 'item_notes', assignments => { note => 'hi' },
    ), bindings => [{field => 'item_id', from => 'root', key => 'id'}] },
])) };
is($error && $error->code, 'invalid_domain', 'conflicting duplicate physical edges fail closed regardless of naming');

# Multiple bindings cannot select their governing relationship by array order.
my $mixed_edge_domain = Selecto::Domain->parse({
    schema_version => 3,
    name => 'MixedEdges',
    source => {
        source_table => 'items',
        rows => 'shared',
        primary_key => 'id',
        field_order => ['id', 'status'],
        columns => {
            id => { type => 'integer' },
            status => { type => 'string', write => ['insert'] },
        },
        associations => {
            notes => {
                to => {
                    source_table => 'item_notes',
                    rows => 'shared',
                    primary_key => 'id',
                    columns => { id => { type => 'integer' }, item_id => { type => 'integer' }, note => { type => 'string', write => ['insert'] } },
                },
                on => { id => 'item_id' },
                join => 'left',
                cardinality => 'many',
                owned => JSON::PP::true,
                write => ['insert'],
            },
        },
    },
    writes => { insert => { returning => 'all' } },
});
my $mixed_edge_engine = Selecto::Engine->new(domain => $mixed_edge_domain, adapter => $engine->adapter);
my @mixed_bindings = (
    {field => 'item_id', from => 'root', key => 'id'},
    {field => 'note', from => 'root', key => 'status'},
);
for my $bindings (\@mixed_bindings, [reverse @mixed_bindings]) {
    $error = exception { $mixed_edge_engine->execute_graph(Selecto::Write::Graph->new(nodes => [
        { id => 'root', command => Selecto::Write::Command->new(
            operation => 'insert', relation => 'items', assignments => { status => 'open' },
            metadata => { returning => ['id'] },
        ) },
        { id => 'note', command => Selecto::Write::Command->new(
            operation => 'insert', relation => 'item_notes', assignments => {},
        ), bindings => $bindings },
    ])) };
    is($error->code, 'write_relation_mismatch',
        'conflicting graph edges fail regardless of binding order');
}

# Authored edge keys must actually exist in the exact parent and nested
# contracts when those contracts declare their fields (checked at domain load in v3).
for my $case (
    ['missing_child', 'id', 'relationship child_key must exist in the nested domain'],
    ['item_id', 'missing_parent', 'relationship parent_key must exist in the parent domain'],
) {
    my ($child_key, $parent_key, $description) = @$case;
    $error = exception { Selecto::Domain->parse({
        schema_version => 3,
        name => 'InvalidEdgeKeys',
        source => {
            source_table => 'items',
            rows => 'shared',
            primary_key => 'id',
            field_order => ['id', 'status'],
            columns => {
                id => { type => 'integer' },
                status => { type => 'string', write => ['insert'] },
            },
            associations => {
                notes => {
                    to => {
                        source_table => 'item_notes',
                        rows => 'owned',
                        primary_key => 'id',
                        columns => { id => { type => 'integer' }, item_id => { type => 'integer' }, note => { type => 'string', write => ['insert'] } },
                    },
                    on => { $parent_key => $child_key },
                    join => 'left',
                    cardinality => 'many',
                    owned => JSON::PP::true,
                    write => ['insert'],
                },
            },
        },
        writes => { insert => { returning => 'all' } },
    }) };
    ok($error && $error->code =~ /\A(?:invalid_domain|association_key_not_found)\z/, $description);
}

done_testing;
