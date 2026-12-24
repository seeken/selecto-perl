use 5.034;
use strict;
use warnings;
use Test::More;
use DBI;

use Selecto;
use Selecto::Domain;
use Selecto::Engine;
use Selecto::Expression;
use Selecto::SQLite;

# The two queries of a recursive source read one table, and their rows end up in one
# result. Row 1 of tenant 7 has a child of tenant 8, and row 4 of tenant 8 has a child
# of tenant 7, so a limit on one of the two is not a limit on the answer.
my $E   = 'Selecto::Expression';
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
    tenant_field => 'tenant_id',
    fields       => [qw(id parent_id tenant_id)],
    columns      => { map { ( $_ => { type => 'integer' } ) } qw(id parent_id tenant_id) },
    associations => {}
};
my $products = {
    source_table => 'products',
    primary_key  => 'id',
    fields       => ['id'],
    columns      => { id => { type => 'integer' } },
    associations => {}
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

sub trees {
    my ( $root, $base, $step ) = @_;
    my $arm = sub {
        return { select => ['id'], defined $_[0] ? ( filter => [ 'eq', 'tenant_id', $_[0] ] ) : () };
    };
    return Selecto::Domain->parse(
        {
            schema_version => 1,
            name           => 'Trees',
            source         => $root,
            schemas        => { nodes => $nodes },
            joins          => {},
            query_members  => { ctes => { tree => {
                kind      => 'recursive',
                source    => 'nodes',
                base      => $arm->($base),
                step      => $arm->($step),
                step_join => { owner_key => 'parent_id', related_key => 'id' },
                join      => { owner_key => 'id', related_key => 'id', type => 'inner' }
            } } }
        }
    );
}

for my $case ( [ undef, undef ], [ 7, undef ], [ undef, 7 ], [ 7, 7 ], [ 7, 8 ], [ 8, 7 ] ) {
    my ( $base, $step ) = @$case;
    my $limits = join ' and ', map { $_ // 'none' } $base, $step;
    for my $root ( [ shared => $products ], [ owned => $nodes ] ) {
        my $domain = trees( $root->[1], $base, $step );
        my $member = sub {
            my ($engine) = @_;
            return answer( sub { $engine->all( $engine->query->with_member('tree')->select('tree.id') ) } );
        };
        unlike $member->( engine( $domain, 7 ) ), qr/[246]/,
          "$root->[0] root, member limited to $limits: tenant 7 reads its own rows only";
        is $member->( engine($domain)->_for_public_reads ), 'missing_tenant_scope',
          "$root->[0] root, member limited to $limits: a public read needs a tenant";
    }
}
is answer(
    sub {
        my $engine = engine( trees( $products, 7, undef ), 7 );
        $engine->all( $engine->query->with_member('tree')->select('tree.id') );
    }
  ),
  '1,3,5', 'the tenant of the engine limits both queries';

my $plain = Selecto::Domain->parse(
    { schema_version => 1, name => 'Nodes', source => $nodes, schemas => {}, joins => {} } );
for my $case ( [ 7, undef ], [ undef, 7 ], [ 7, 8 ], [ 8, 7 ] ) {
    my ( $base, $step ) = @$case;
    my $limits = join ' and ', map { $_ // 'none' } $base, $step;
    my $got    = answer(
        sub {
            my $outer = engine( Selecto::Domain->parse(
                { schema_version => 1, name => 'Products', source => $products, schemas => {}, joins => {} } ) );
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
