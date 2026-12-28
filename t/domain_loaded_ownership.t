use 5.034;
use strict;
use warnings;
use Test::More;
use Scalar::Util qw(blessed refaddr);
use Storable qw(dclone nfreeze thaw);
use DBI ();
use Selecto;

sub refusal {
    my ($work, $label) = @_;
    my $ok = eval { $work->(); 1 };
    ok(!$ok && blessed($@) && $@->isa('Selecto::Error')
        && $@->code eq 'immutable_domain', $label);
}

my $raw = {
    schema_version => 3,
    name => 'Orders',
    source => {
        source_table => 'orders',
        primary_key => 'id',
        rows => { tenant => 'tenant_id' },
        field_order => [qw(id tenant_id label)],
        columns => {
            id => {
                type => 'integer',
            },
            tenant_id => {
                type => 'integer',
            },
            label => {
                type => 'string',
                description => 'A label',
                write => ['insert', 'update'],
            },
        },
    },
    annotations => {synthetic => {labels => ['first', {text => 'second'}],
        flags => [JSON::PP::true, {enabled => JSON::PP::false, shared => JSON::PP::true}, JSON::PP::true]}},
    writes => {
        insert => {},
        update => {},
    },
};
my $domain = Selecto::Domain->parse($raw);
my $fingerprint = $domain->fingerprint;
my $wire = Selecto::CanonicalJSON->encode($domain->contract_json);

# Admission owns the entire graph, not just its outer hash.
$raw->{name} = 'Changed';
$raw->{source}{field_order}[0] = 'changed';
$raw->{source}{columns}{label}{type} = 'integer';
substr($raw->{annotations}{synthetic}{labels}[0], 0, 1) = 'X';
$raw->{annotations}{synthetic}{labels}[1]{text} = 'changed';
is($domain->name, 'Orders', 'original top-level input is detached');
is($domain->resolve('label')->{type}, 'string', 'original nested metadata is detached');
is(Selecto::CanonicalJSON->encode($domain->contract_json), $wire, 'all original nested edits leave contract bytes unchanged');
is($domain->fingerprint, $fingerprint, 'admission identity is stable');

refusal(sub { $domain->{table} = 'other' }, 'loaded root is sealed');
refusal(sub { $domain->{fields}{label} = 'integer' }, 'nested loaded hash is sealed');
refusal(sub { delete $domain->{fields}{label} }, 'nested key deletion is rejected');
refusal(sub { %{$domain->{fields}} = () }, 'nested clear is rejected');
my $view = $domain->_contract_view;
is(refaddr($view), refaddr($domain->_contract_view), 'contract view identity is shared');
refusal(sub { push @{$view->{source}{fields}}, 'secret' }, 'view array append is rejected');
refusal(sub { splice @{$view->{source}{fields}}, 0, 1 }, 'view splice is rejected');
refusal(sub { $#{$view->{source}{fields}} = 0 }, 'view array resizing is rejected');
refusal(sub { $view->{annotations}{synthetic}{labels}[1]{text} = 'bad' }, 'nested view hash is sealed');
refusal(sub { substr($view->{annotations}{synthetic}{labels}[0], 0, 1) = 'X' }, 'nested view string is sealed');
refusal(sub { $domain->_writes_view->{fields}{label}{insertable} = 0 }, 'private write view is sealed');
refusal(sub { $domain->_field_metadata_view('label')->{type} = 'integer' }, 'private field view is sealed');
is($view->{absent_optional_key}, undef, 'absent optional keys have normal read semantics');
my $cloned_view = dclone($view);
refusal(sub { $cloned_view->{source}{fields}[0] = 'bad' }, 'Storable clone cannot make a mutable loaded view');
my $view_wire = Selecto::CanonicalJSON->encode($view);
for my $clone (
    ['view clone', $cloned_view],
    ['domain clone', dclone($domain)->_contract_view],
    ['serialized domain', thaw(nfreeze($domain))->_contract_view],
) {
    my ($label, $cloned_contract) = @$clone;
    my $flags = $cloned_contract->{annotations}{synthetic}{flags};
    for my $entry (['array Boolean', $flags->[0], 1],
        ['hash Boolean', $flags->[1]{enabled}, 0]) {
        my ($kind, $boolean, $expected) = @$entry;
        my $ok = eval { $$boolean = !$expected; 1 };
        ok(!$ok, "$label rejects nested $kind scalar mutation");
        is(0 + $$boolean, $expected, "$label retains $kind value");
    }
    ok(JSON::PP::is_bool($flags->[0]) && JSON::PP::is_bool($flags->[2]) && ${$flags->[0]} == ${$flags->[2]},
        "$label preserves Boolean values");
    ok(JSON::PP::is_bool($flags->[1]{shared}) && ${$flags->[1]{shared}} == 1,
        "$label preserves nested Boolean values");
    is(Selecto::CanonicalJSON->encode($cloned_contract), $view_wire,
        "$label retains contract bytes after rejected scalar edits");
}

# Native association records are owned too, including nested returned views.
my $association_input = {table => 'labels', rows => 'shared', owner_key => 'id', related_key => 'id',
    fields => {id => 'integer', label => 'string'}, where => [['eq', 'label', 'visible']]};
my $native = Selecto::Domain->new(
    name => 'Native_orders',
    label => 'Native orders',
    table => 'orders',
    rows => 'shared',
    fields => {id => 'integer'},
    associations => {
        labels => $association_input,
    },
);
$association_input->{where}[0][2] = 'changed';
my $association = $native->associations->{labels};
is($association->v3_where->[0][2], 'visible', 'native association declarations are detached on admission');
refusal(sub { $association->{v3_where}[0][2] = 'hidden' }, 'returned association backing is sealed');

my $nested_association = Selecto::Domain->new(
    name => 'Nested_orders',
    label => 'Nested orders',
    table => 'orders',
    rows => 'shared',
    fields => {id => 'integer'},
    schemas => {
        order_labels => {
            source_table => 'order_labels',
            rows => 'shared',
            primary_key => 'id',
            columns => {
                id => { type => 'integer' },
                order_id => { type => 'integer' },
                label_id => { type => 'integer' },
                rank => { type => 'integer' },
                other_rank => { type => 'integer' },
            },
        },
        labels => {
            source_table => 'labels',
            rows => 'shared',
            primary_key => 'id',
            columns => {
                id => { type => 'integer' },
                other => { type => 'integer' },
            },
        },
    },
    associations => {
        labels => {
            to => 'labels',
            cardinality => 'many',
            join => 'left',
            where => [['ne', 'id', ['field', 'other']]],
            through => {
                schema => 'order_labels',
                from => { id => 'order_id' },
                to => { label_id => 'id' },
                where => [['ne', 'rank', ['field', 'other_rank']]],
            },
        },
    },
)->associations->{labels};
my $through_copy = $nested_association->through;
$through_copy->{v3_where}[0][2][1] = 'rank';
is($nested_association->through->{v3_where}[0][2][1], 'other_rank', 'nested through export is editable and detached');
my $round_trip = dclone($domain);
is(Selecto::CanonicalJSON->encode($round_trip->contract_json), $wire, 'full loaded domain Storable round-trip retains exports');
refusal(sub { $round_trip->{contract}{source}{fields}[0] = 'bad' }, 'round-trip loaded domain remains sealed');

# Public exports are editable, recursively detached documents.
for my $getter (qw(contract contract_json as_contract)) {
    my $copy = $domain->$getter;
    $copy->{source}{columns}{label}{type} = 'integer';
    $copy->{annotations}{synthetic}{labels}[1]{text} = 'edited';
    is(Selecto::CanonicalJSON->encode($domain->contract_json), $wire, "$getter returns an editable detached tree");
}
my $writes = $domain->writes;
$writes->{fields}{label}{insertable} = 0;
ok($domain->_writes_view->{fields}{label}{insertable}, 'public write getter is detached');
my $metadata = $domain->field_metadata('label');
$metadata->{description} = 'Changed';
is($domain->field_metadata('label')->{description}, 'A label', 'field metadata getter is detached');

# Overlay snapshots new host expressions; unchanged sections retain identity.
my $predicate = Selecto::Expression->gte('id', 1);
my $left = $domain->with_required_predicate($predicate)->with_tenant_field('tenant_id');
my $right = $domain->with_required_predicate(Selecto::Expression->lte('id', 3));
$predicate->{arguments}[1]{arguments}[0] = 999;
is($left->required_predicate->arguments->[1]->arguments->[0], 1, 'host predicate is snapshotted on overlay admission');
is($right->required_predicate->arguments->[1]->arguments->[0], 3, 'second overlay has independent scope');
is(refaddr($left->_contract_view), refaddr($right->_contract_view), 'overlays share the sealed contract core');
refusal(sub { $left->required_predicate->{arguments}[1]{arguments}[0] = 7 }, 'returned predicate cannot alter scope');
my $other = $domain->as_document;
$other->{source}{columns}{label}{type} = 'integer';
my $reloaded = Selecto::Domain->parse($other);
is($reloaded->resolve('label')->{type}, 'integer', 'identically labelled reload admits its own declarations');
is($domain->resolve('label')->{type}, 'string', 'reload does not reuse unrelated sealed metadata');

my $w_copy = $domain->writes;
my $a_copy = $domain->actions;
ok(ref($w_copy) eq 'HASH' && ref($a_copy) eq 'HASH', 'writes and actions return detached hashes');
my $before = $domain->_ownership_counters;
for (1 .. 10) { $domain->_contract_view; $domain->_writes_view; $domain->_field_metadata_view('label') }
my $after = $domain->_ownership_counters;
is($after->{snapshots}, $before->{snapshots}, 'shared readers take no export copies');
is($after->{sealed_nodes}, $before->{sealed_nodes}, 'shared readers never recursively reseal the core');
is($after->{admissions}, $before->{admissions}, 'shared readers do not readmit loaded metadata');

# The public read-only view: no copy, shared identity, sealed at every depth.
{
    my $before_view = $domain->_ownership_counters;
    $domain->contract_view for 1 .. 100;
    my $after_view = $domain->_ownership_counters;
    is($after_view->{snapshots}, $before_view->{snapshots}, 'contract_view takes no copies however often it is read');
    my $public_view = $domain->contract_view;
    is(refaddr($public_view), refaddr($domain->_contract_view), 'contract_view is the shared loaded contract');
    refusal(sub { $public_view->{annotations}{synthetic}{labels}[1]{text} = 'bad' }, 'contract_view nested hash is sealed');
    refusal(sub { $public_view->{name} = 'Renamed' }, 'contract_view top level is sealed');
    refusal(sub { my $x = $public_view->{absent_section}{child} }, 'contract_view refuses autovivifying a missing section');
    is(Selecto::CanonicalJSON->encode($domain->contract_json), $wire, 'rejected view edits leave the contract unchanged');
    my $copy = $domain->contract;
    $copy->{annotations}{synthetic}{labels}[1]{text} = 'edited';
    is($domain->contract_view->{annotations}{synthetic}{labels}[1]{text}, 'second', 'editing a detached copy never reaches the view');
    ok(ref(Selecto::Domain->new(
        name => 'Bare',
        rows => 'shared',
        table => 'bare',
        fields => {id => 'integer'},
    )->contract_view) eq 'HASH', 'Domain->new compiles to a v3 contract view');
}

SKIP: {
    skip 'DBD::SQLite is not installed', 4 unless eval { require DBD::SQLite; 1 };
    my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0});
    $dbh->do('CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, label TEXT)');
    $dbh->do(q{INSERT INTO orders VALUES (1, 1, 'one'), (2, 2, 'two')});
    my $engine = Selecto::Engine->new(domain => $domain, adapter => Selecto->adapter(sqlite => dbh => $dbh));
    # Exercise first admission, rather than only the already-populated memo.
    delete $engine->{_admitted_write_contract};
    my $before_readers = $engine->domain->_ownership_counters;
    $engine->_admit_write_contract for 1 .. 3;
    my $after_readers = $engine->domain->_ownership_counters;
    is($after_readers->{snapshots}, $before_readers->{snapshots}, 'engine write admission reads private views without export snapshots');
    my ($one, $two) = ($engine->with_tenant(1), $engine->with_tenant(2));
    undef $domain;
    is_deeply($one->all($one->query->select('label'))->{rows}, [['one']], 'first tenant retains loaded ownership after original is released');
    is_deeply($two->all($two->query->select('label'))->{rows}, [['two']], 'second tenant retains isolated scope');
    is_deeply($one->all($one->query->select('label'))->{rows}, [['one']], 'interleaving tenants never changes the first scope');
    $dbh->disconnect;
}

done_testing;
