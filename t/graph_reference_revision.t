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
    my $item_table = {
        source_table => 'order_items',
        primary_key => 'id',
        rows => { tenant => 'tenant_id' },
        field_order => [qw(id tenant_id order_id sku quantity)],
        columns => {
            id => {
                type => 'integer',
            },
            tenant_id => {
                type => 'integer',
            },
            order_id => {
                type => 'integer',
            },
            sku => {
                type => 'string',
                write => ['insert', 'update'],
            },
            quantity => {
                type => 'integer',
                write => ['insert', 'update'],
            },
        },
    };
    return Selecto::Domain->parse({
        schema_version => 3,
        name => 'orders',
        source => {
            source_table => 'orders',
            primary_key => 'id',
            rows => { tenant => 'tenant_id' },
            row_revision => \%rev,
            field_order => [qw(id tenant_id status version)],
            columns => {
                id => {
                    type => 'integer',
                },
                tenant_id => {
                    type => 'integer',
                },
                status => {
                    type => 'string',
                    write => ['insert', 'update'],
                },
                version => {
                    type => 'integer',
                    write => ['insert', 'update'],
                },
            },
            associations => {
                items => {
                    to => $item_table,
                    on => { id => 'order_id' },
                    join => 'left',
                    cardinality => 'many',
                    owned => $T,
                    write => [qw(insert update delete)],
                },
            },
        },
        writes => {
            insert => {
                returning => [qw(id tenant_id status version)],
            },
            update => {
                returning => [qw(id tenant_id status version)],
            },
            delete => {
                returning => [qw(id)],
            },
        },
    });
}

my $adapter = Selecto::SQLite->new(dbh => $dbh);

subtest 'single-column row_revision on reference_only root + preview_graph' => sub {
    my $domain = make_domain(columns => ['version'], required => $T);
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
            ),
        },
    ]);
    eval { $engine->execute_graph($no_rev) };
    my $err = $@;
    isa_ok($err, 'Selecto::Error');
    is($err->code, 'row_revision_required', 'reference_only root enforces required row_revision');

    # 2. Matching revision succeeds and preview_graph works without writing
    my $read1 = $engine->all($engine->query->where(Selecto::Expression->eq('id', $oid))->select(qw(id version)));
    my $rev1  = $read1->{row_revisions}[0];
    my $with_rev = Selecto::Write::Graph->new(nodes => [
        {
            id             => 'root',
            reference_only => 1,
            command        => Selecto::Write::Command->new(
                operation   => 'update',
                relation    => 'orders',
                assignments => {},
                predicate   => Selecto::Expression->eq('id', $oid),
                metadata    => { returning => [qw(id status version)], row_revision => $rev1 },
            ),
        },
        {
            id       => 'c1',
            bindings => [{ field => 'order_id', from => 'root', key => 'id' }],
            command  => Selecto::Write::Command->new(
                operation   => 'insert',
                relation    => 'order_items',
                assignments => { sku => 'COFFEE', quantity => 2 },
            ),
        },
    ]);
    my $preview = $engine->preview_graph($with_rev);
    is(scalar(@{$preview->{statements}}), 2, 'preview_graph returns both statements');
    ok($preview->{statements}[0]{reference_only}, 'preview marks root as reference_only');
    is($dbh->selectrow_array('SELECT COUNT(*) FROM order_items'), 0, 'preview_graph writes nothing');

    my $res = $engine->execute_graph($with_rev);
    is($res->nodes->{root}->values->{status}, 'draft', 'reference_only anchor returns governed fields');
    is($dbh->selectrow_array('SELECT sku FROM order_items WHERE order_id = ?', undef, $oid), 'COFFEE', 'child row inserted under reference_only root');

    # 3. Stale revision throws stale_revision and rolls back child insert
    my $stale_tok = 'sha256:' . ('0' x 64);
    my $stale = Selecto::Write::Graph->new(nodes => [
        {
            id             => 'root',
            reference_only => 1,
            command        => Selecto::Write::Command->new(
                operation   => 'update',
                relation    => 'orders',
                assignments => {},
                predicate   => Selecto::Expression->eq('id', $oid),
                metadata    => { returning => [qw(id status version)], row_revision => $stale_tok },
            ),
        },
        {
            id       => 'c1',
            bindings => [{ field => 'order_id', from => 'root', key => 'id' }],
            command  => Selecto::Write::Command->new(
                operation   => 'insert',
                relation    => 'order_items',
                assignments => { sku => 'TEA', quantity => 1 },
            ),
        },
    ]);
    eval { $engine->execute_graph($stale) };
    $err = $@;
    isa_ok($err, 'Selecto::Error');
    is($err->code, 'stale_revision', 'stale single-column revision on reference_only root throws stale_revision');
    is($err->details->{reason}, 'changed', 'stale_revision reports reason => changed');
    is($dbh->selectrow_array('SELECT COUNT(*) FROM order_items'), 1, 'stale graph wrote zero child rows');

    # 4. NULL revision column matches its computed revision token
    my $ins_null = $engine->write->insert->assignments({ status => 'open', version => undef })->returning(qw(id version))->execute;
    my $nid = $ins_null->values->{id};
    my $read_null = $engine->all($engine->query->where(Selecto::Expression->eq('id', $nid))->select(qw(id version)));
    my $null_tok  = $read_null->{row_revisions}[0];
    my $null_ok = Selecto::Write::Graph->new(nodes => [
        {
            id             => 'root',
            reference_only => 1,
            command        => Selecto::Write::Command->new(
                operation   => 'update',
                relation    => 'orders',
                assignments => {},
                predicate   => Selecto::Expression->eq('id', $nid),
                metadata    => { returning => [qw(id status version)], row_revision => $null_tok },
            ),
        },
        {
            id       => 'c1',
            bindings => [{ field => 'order_id', from => 'root', key => 'id' }],
            command  => Selecto::Write::Command->new(
                operation   => 'insert',
                relation    => 'order_items',
                assignments => { sku => 'MUG', quantity => 1 },
            ),
        },
    ]);
    $engine->execute_graph($null_ok);
    is($dbh->selectrow_array('SELECT sku FROM order_items WHERE order_id = ?', undef, $nid), 'MUG', 'NULL revision matches undef on reference_only root');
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
            ),
        },
    ]);
    $engine->execute_graph($ok_graph);
    is($dbh->selectrow_array('SELECT sku FROM order_items WHERE order_id = ?', undef, $oid), 'BEANS', 'matching multi-column sha256 revision succeeds on reference_only root');

    # Mutate status so sha256 token becomes stale
    $engine->write->update->assignments({ status => 'paid' })->filter(['id', $oid])->row_revision($tok)->execute;

    eval { $engine->execute_graph($ok_graph) };
    my $err = $@;
    isa_ok($err, 'Selecto::Error');
    is($err->code, 'stale_revision', 'stale multi-column sha256 revision rejected on reference_only root');
};

done_testing;
