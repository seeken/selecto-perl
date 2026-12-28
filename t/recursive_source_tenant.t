use 5.034;
use strict;
use warnings;
use Test::More;
use DBI;
use JSON::PP ();

use Selecto;
use Selecto::Domain;
use Selecto::Engine;
use Selecto::Expression;
use Selecto::SQLite;

# The two queries of a recursive source read one table, and their rows end up in one
# result. Row 1 of tenant 7 has a child of tenant 8, and row 4 of tenant 8 has a child
# of tenant 7, so tenant limits must apply to both the seed and recursive step.
my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
    { RaiseError => 1, PrintError => 0 } );
$dbh->do($_) for (
    'CREATE TABLE products (id INTEGER PRIMARY KEY)',
    'CREATE TABLE nodes (id INTEGER PRIMARY KEY, parent_id INTEGER, tenant_id INTEGER)',
    'INSERT INTO products VALUES (1),(2),(3),(4),(5),(6)',
    'INSERT INTO nodes VALUES (1,NULL,7),(2,1,8),(3,1,7),(4,NULL,8),(5,4,7),(6,4,8)',
);
my $adapter = Selecto::SQLite->new( dbh => $dbh );
my $nodes   = {
    source_table => 'nodes',
    primary_key  => 'id',
    rows         => { tenant => 'tenant_id' },
    field_order  => [qw(id parent_id tenant_id)],
    columns      => {
        map { ( $_ => { type => 'integer' } ) } qw(id parent_id tenant_id),
    },
};
my $products = {
    source_table => 'products',
    rows         => 'shared',
    primary_key  => 'id',
    field_order  => ['id'],
    columns      => {
        id => {
            type => 'integer',
        },
    },
};

sub engine {
    my ( $domain, $tenant ) = @_;
    return Selecto::Engine->new(
        adapter => $adapter,
        domain  => $domain,
        defined $tenant ? ( scope => { tenant => $tenant } ) : ()
    );
}

sub answer {
    my ($ask) = @_;
    my $rows = eval { $ask->()->{rows} } or return ref($@) ? $@->code : "$@";
    my %ids = map { ( $_->[0] => 1 ) } @$rows;
    return join ',', sort keys %ids;
}

sub tree_schema {
    my ( $base_where, $step_where ) = @_;
    return {
        primary_key => 'id',
        field_order => [qw(id tenant_id)],
        columns     => {
            id        => { type => 'integer' },
            tenant_id => { type => 'integer' },
        },
        query => {
            from   => 'nodes',
            select => [qw(id tenant_id)],
            ( $base_where ? ( where => [$base_where] ) : () ),
            repeat => {
                on        => { id => 'parent_id' },
                select    => [qw(id tenant_id)],
                ( $step_where ? ( where => [$step_where] ) : () ),
                max_depth => 5,
            },
        },
    };
}

# Domain v3 refuses a shared root associating to a derived table from tenant-scoped nodes.
ok !eval {
    Selecto::Domain->parse({
        schema_version => 3,
        name           => 'SharedTrees',
        source         => {
            %$products,
            associations => {
                tree => { to => 'tree', on => { id => 'id' }, join => 'inner', cardinality => 'one' },
            },
        },
        schemas => {
            nodes => $nodes,
            tree  => tree_schema(),
        },
    });
    1;
}, 'shared root associating to tenant-derived recursive table is refused at parse time';
is $@->details->{reason}, 'shared_to_tenant', 'with reason shared_to_tenant';

sub trees {
    my ( $base_where, $step_where, %extra ) = @_;
    return Selecto::Domain->parse({
        schema_version => 3,
        name           => 'Trees',
        source         => {
            %$nodes,
            associations => {
                tree => { to => 'tree', on => { id => 'id' }, join => 'inner', cardinality => 'one' },
            },
        },
        schemas => {
            nodes => $nodes,
            tree  => tree_schema( $base_where, $step_where ),
        },
        %extra,
    });
}

for my $case (
    [ 'unfiltered',        undef,                      undef ],
    [ 'seed root only',    [ 'is_null', 'parent_id' ], undef ],
    [ 'seed id > 1',       [ 'gt', 'id', 1 ],          undef ],
    [ 'step id > 2',       undef,                      [ 'gt', 'id', 2 ] ],
) {
    my ( $label, $base, $step ) = @$case;
    my $domain = trees( $base, $step );
    my $got = answer( sub {
        my $e = engine( $domain, 7 );
        $e->all( $e->query->select('tree.id') );
    } );
    unlike $got, qr/[246]/, "tenant 7 ($label): reads its own rows only (got $got)";
    is answer( sub {
        my $e = engine($domain)->_for_public_reads;
        $e->all( $e->query->select('tree.id') );
    } ), 'missing_tenant_scope', "public read ($label) needs a tenant";
}

# Seed at roots only: tenant 7 starts at row 1 (parent NULL, tenant 7), reaches row 3 (child of 1, tenant 7),
# never crosses into row 2 (child of 1, tenant 8) and never sees row 5 (child of row 4, tenant 8).
is answer( sub {
    my $e = engine( trees( [ 'is_null', 'parent_id' ], undef ), 7 );
    $e->all( $e->query->select('tree.id') );
} ), '1,3', 'recursive derived table starts at tenant 7 root and never traverses tenant 8 child';

# Across all tenants, the recursive step still pairs prev.tenant_id = step.tenant_id so
# row 1 (t7) reaches row 3 (t7) and row 4 (t8) reaches row 6 (t8), never crossing tenants to 2 or 5.
is answer( sub {
    my $e = engine( trees( [ 'is_null', 'parent_id' ], undef, tenants => 'all' ) );
    $e->all( $e->query->select('tree.id') );
} ), '1,3,4,6', 'all-tenants recursive derived table still enforces per-tenant step pairing';

# Query-level with_recursive_cte refuses mismatched tenant engines between seed and step.
my $plain = Selecto::Domain->parse({
    schema_version => 3,
    name           => 'Nodes',
    source         => $nodes,
});
for my $case ( [ 7, undef ], [ undef, 7 ], [ 7, 8 ], [ 8, 7 ] ) {
    my ( $base, $step ) = @$case;
    my $limits = join ' and ', map { $_ // 'none' } $base, $step;
    my $got    = answer(
        sub {
            my $outer = engine( Selecto::Domain->parse({
                schema_version => 3,
                name           => 'Products',
                source         => $products,
            }) );
            $outer->all(
                $outer->query->with_recursive_cte(
                    'tree', $plain,
                    ( map { engine( $plain, $_ )->query->select('id') } $base, $step ),
                    join           => { owner_key => 'id',        related_key => 'id', type => 'inner' },
                    recursive_join => { owner_key => 'parent_id', related_key => 'id', type => 'inner' },
                    max_depth      => 5
                )->select('tree.id')
            );
        }
    );
    like $got, qr/\A(?:mixed_tenant_scopes|tenant_mismatch|missing_tenant_scope)\z/,
      "queries of engines with the tenants $limits are refused";
}

done_testing;
