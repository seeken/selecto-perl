use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Selecto ();
use Selecto::SQLite ();
use Selecto::Write ();
use Selecto::Expression ();

my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {
    RaiseError => 1,
    PrintError => 0,
    AutoCommit => 1,
});

$dbh->do(<<'SQL');
CREATE TABLE orders (
    id        INTEGER PRIMARY KEY AUTOINCREMENT,
    tenant_id INTEGER NOT NULL,
    status    TEXT NOT NULL,
    version   INTEGER
)
SQL

$dbh->do(<<'SQL');
CREATE TABLE order_items (
    id        INTEGER PRIMARY KEY AUTOINCREMENT,
    tenant_id INTEGER NOT NULL,
    order_id  INTEGER NOT NULL,
    sku       TEXT NOT NULL,
    quantity  INTEGER NOT NULL
)
SQL

use JSON::PP ();
my $T = JSON::PP::true;

sub make_domain {
    my (%rev) = @_;
    my $item_domain = {
        name   => 'order_items',
        source => {
            source_table => 'order_items',
            primary_key  => 'id',
            tenant_field => 'tenant_id',
            fields       => [qw(id tenant_id order_id sku quantity)],
            columns      => {
                id        => { type => 'integer' },
                tenant_id => { type => 'integer' },
                order_id  => { type => 'integer' },
                sku       => { type => 'string' },
                quantity  => { type => 'integer' },
            },
            associations => {},
        },
        schemas => {},
        joins   => {},
        writes  => {
            scope      => { tenant => { field => 'tenant_id', required => $T, satisfied_by => ['trusted_context'] } },
            operations => {
                insert => { enabled => $T, returning => [qw(id tenant_id order_id sku quantity)] },
                update => { enabled => $T, returning => [qw(id tenant_id order_id sku quantity)] },
                delete => { enabled => $T, returning => [qw(id)] },
            },
            fields => {
                tenant_id => { insertable => $T, immutable => $T, required_on => ['insert'] },
                sku       => { insertable => $T, updatable => $T },
                quantity  => { insertable => $T, updatable => $T },
            },
        },
    };
    return Selecto::Domain->parse({
        name   => 'orders',
        source => {
            source_table => 'orders',
            primary_key  => 'id',
            tenant_field => 'tenant_id',
            fields       => [qw(id tenant_id status version)],
            columns      => {
                id        => { type => 'integer' },
                tenant_id => { type => 'integer' },
                status    => { type => 'string' },
                version   => { type => 'integer' },
            },
            associations => {},
        },
        schemas => {},
        joins   => {},
        writes  => {
            scope => { tenant => { field => 'tenant_id', required => $T, satisfied_by => ['trusted_context'] } },
            (%rev ? (row_revision => \%rev) : ()),
            operations => {
                insert => { enabled => $T, returning => [qw(id tenant_id status version)] },
                update => { enabled => $T, returning => [qw(id tenant_id status version)] },
                delete => { enabled => $T, returning => [qw(id)] },
            },
            fields => {
                tenant_id => { insertable => $T, immutable => $T, required_on => ['insert'] },
                status    => { insertable => $T, updatable => $T },
                version   => { insertable => $T, updatable => $T },
            },
            relationships => {
                items => {
                    writable        => $T,
                    ownership       => 'owned',
                    cardinality     => 'many',
                    allowed_ops     => [qw(insert update delete)],
                    child_key       => 'order_id',
                    identity_fields => ['id'],
                    domain          => $item_domain,
                    write           => { modes => [qw(delta append_only)], create => $T },
                },
            },
        },
    });
}

my $adapter = Selecto::SQLite->new(dbh => $dbh);

subtest 'single-column row_revision on reference_only root + preview_graph' => sub {
    my $domain = make_domain(column => 'version', required => $T);
    ok(defined $domain->fingerprint && length($domain->fingerprint) > 10, 'domain exposes fingerprint');
    my $engine = Selecto::Engine->new(domain => $domain, adapter => $adapter)->with_tenant(7);

    my $ins = $engine->write->insert->assignments({ status => 'draft', version => 1 })->returning(qw(id version))->execute;
    my $oid = $ins->values->{id};

    # 1. Missing revision throws row_revision_required even on reference_only anchor
    my $no_rev = Selecto::Write::Graph->new(nodes => [
        {
            id             => 'root',
            reference_only => 1,
            command        => Selecto::Write::Command->new(
                operation   => 'update',
                relation    => 'orders',
                assignments => {},
                predicate   => Selecto::Expression->eq('id', $oid),
                metadata    => { returning => [qw(id status version)] },
            ),
        },
        {
            id       => 'c1',
            bindings => [{ field => 'order_id', from => 'root', key => 'id' }],
            command  => Selecto::Write::Command->new(
                operation   => 'insert',
                relation    => 'order_items',
                assignments => { sku => 'COFFEE', quantity => 2 },
                metadata    => { returning => [qw(id order_id sku quantity)] },
            ),
        },
    ]);
    eval { $engine->execute_graph($no_rev) };
    my $err = $@;
    isa_ok($err, 'Selecto::Error');
    is($err->code, 'row_revision_required', 'reference_only root enforces required row_revision');

    # 2. Matching revision succeeds and preview_graph works without writing
    my $with_rev = Selecto::Write::Graph->new(nodes => [
        {
            id             => 'root',
            reference_only => 1,
            command        => Selecto::Write::Command->new(
                operation   => 'update',
                relation    => 'orders',
                assignments => {},
                predicate   => Selecto::Expression->eq('id', $oid),
                metadata    => { returning => [qw(id status version)], row_revision => '1' },
            ),
        },
        {
            id       => 'c1',
            bindings => [{ field => 'order_id', from => 'root', key => 'id' }],
            command  => Selecto::Write::Command->new(
                operation   => 'insert',
                relation    => 'order_items',
                assignments => { sku => 'COFFEE', quantity => 2 },
                metadata    => { returning => [qw(id order_id sku quantity)] },
            ),
        },
    ]);
    my $preview = $engine->preview_graph($with_rev);
    is(scalar(@{$preview->{statements}}), 2, 'preview_graph returns both statements');
    ok($preview->{statements}[0]{reference_only}, 'preview marks root as reference_only');
    is($dbh->selectrow_array('SELECT COUNT(*) FROM order_items'), 0, 'preview_graph writes nothing');

    my $res = $engine->execute_graph($with_rev);
    is($res->nodes->{root}->values->{status}, 'draft', 'reference_only anchor returns governed fields');
    is($res->nodes->{c1}->values->{sku}, 'COFFEE', 'child row inserted under reference_only root');

    # 3. Stale revision throws stale_revision and rolls back child insert
    my $stale = Selecto::Write::Graph->new(nodes => [
        {
            id             => 'root',
            reference_only => 1,
            command        => Selecto::Write::Command->new(
                operation   => 'update',
                relation    => 'orders',
                assignments => {},
                predicate   => Selecto::Expression->eq('id', $oid),
                metadata    => { returning => [qw(id status version)], row_revision => '99' },
            ),
        },
        {
            id       => 'c1',
            bindings => [{ field => 'order_id', from => 'root', key => 'id' }],
            command  => Selecto::Write::Command->new(
                operation   => 'insert',
                relation    => 'order_items',
                assignments => { sku => 'TEA', quantity => 1 },
                metadata    => { returning => [qw(id order_id sku quantity)] },
            ),
        },
    ]);
    eval { $engine->execute_graph($stale) };
    $err = $@;
    isa_ok($err, 'Selecto::Error');
    is($err->code, 'stale_revision', 'stale single-column revision on reference_only root throws stale_revision');
    is($err->details->{reason}, 'changed', 'stale_revision reports reason => changed');
    is($dbh->selectrow_array('SELECT COUNT(*) FROM order_items'), 1, 'stale graph wrote zero child rows');

    # 4. NULL revision column matches undef and rejects non-undef
    my $ins_null = $engine->write->insert->assignments({ status => 'open', version => undef })->returning(qw(id version))->execute;
    my $nid = $ins_null->values->{id};
    my $null_ok = Selecto::Write::Graph->new(nodes => [
        {
            id             => 'root',
            reference_only => 1,
            command        => Selecto::Write::Command->new(
                operation   => 'update',
                relation    => 'orders',
                assignments => {},
                predicate   => Selecto::Expression->eq('id', $nid),
                metadata    => { returning => [qw(id status version)], row_revision => undef },
            ),
        },
        {
            id       => 'c1',
            bindings => [{ field => 'order_id', from => 'root', key => 'id' }],
            command  => Selecto::Write::Command->new(
                operation   => 'insert',
                relation    => 'order_items',
                assignments => { sku => 'MUG', quantity => 1 },
                metadata    => { returning => [qw(id order_id sku quantity)] },
            ),
        },
    ]);
    my $nres = $engine->execute_graph($null_ok);
    is($nres->nodes->{c1}->values->{sku}, 'MUG', 'NULL revision matches undef on reference_only root');
};

subtest 'multi-column sha256 row_revision on reference_only root' => sub {
    my $domain = make_domain(columns => [qw(status version)], required => $T);
    my $engine = Selecto::Engine->new(domain => $domain, adapter => $adapter)->with_tenant(7);
    my $ins = $engine->write->insert->assignments({ status => 'draft', version => 3 })->returning(qw(id))->execute;
    my $oid = $ins->values->{id};

    my $read = $engine->all($engine->query->where(Selecto::Expression->eq('id', $oid))->select(qw(id status version)));
    my $tok  = $read->{row_revisions}[0];
    like($tok, qr/\Asha256:[0-9a-f]{64}\z/, 'read returns sha256 multi-column revision');

    my $ok_graph = Selecto::Write::Graph->new(nodes => [
        {
            id             => 'root',
            reference_only => 1,
            command        => Selecto::Write::Command->new(
                operation   => 'update',
                relation    => 'orders',
                assignments => {},
                predicate   => Selecto::Expression->eq('id', $oid),
                metadata    => { returning => [qw(id status version)], row_revision => $tok },
            ),
        },
        {
            id       => 'c1',
            bindings => [{ field => 'order_id', from => 'root', key => 'id' }],
            command  => Selecto::Write::Command->new(
                operation   => 'insert',
                relation    => 'order_items',
                assignments => { sku => 'BEANS', quantity => 4 },
                metadata    => { returning => [qw(id order_id sku quantity)] },
            ),
        },
    ]);
    my $res = $engine->execute_graph($ok_graph);
    is($res->nodes->{c1}->values->{sku}, 'BEANS', 'matching multi-column sha256 revision succeeds on reference_only root');

    # Mutate status so sha256 token becomes stale
    $engine->write->update->assignments({ status => 'paid' })->filter(['id', $oid])->row_revision($tok)->execute;

    eval { $engine->execute_graph($ok_graph) };
    my $err = $@;
    isa_ok($err, 'Selecto::Error');
    is($err->code, 'stale_revision', 'stale multi-column sha256 revision rejected on reference_only root');
};

done_testing;
