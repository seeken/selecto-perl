use strict;
use warnings;
use Test::More;

# A guarding query keeps the host's required predicate for references, and
# where the limit does not name the column of a scope-key pair, the row's own value counts.
use DBI;
use JSON::PP ();
use Scalar::Util 'blessed';
use Selecto;
use Selecto::Domain ();
use Selecto::Engine ();
use Selecto::Expression ();
use Selecto::Write ();

my $E  = 'Selecto::Expression';
my $db = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } );
my $ad = Selecto->adapter( sqlite => ( dbh => $db ) );
$db->do("CREATE TABLE c(id INTEGER PRIMARY KEY,tenant_id INTEGER)");
$db->do("INSERT INTO c VALUES(1,1),(2,2)");
$db->do("CREATE TABLE o(id INTEGER PRIMARY KEY,tenant_id INTEGER,site_id INTEGER,contact_id INTEGER)");

sub raw_dom {
    my ($tf) = @_;
    my %cols;
    for my $col (qw(id tenant_id site_id contact_id)) {
        my %c = ( type => 'integer' );
        if ( !defined($tf) || $col ne $tf ) {
            $c{write} = $col eq 'id' ? ['insert'] : [ 'insert', 'update' ];
        }
        $cols{$col} = \%c;
    }
    return {
        schema_version => 3,
        name           => 'o',
        schemas        => {
            contact => {
                source_table => 'c',
                primary_key  => 'id',
                rows         => { tenant => 'tenant_id' },
                field_order  => [ 'id', 'tenant_id' ],
                columns      => {
                    id        => { type => 'integer' },
                    tenant_id => { type => 'integer' },
                },
            },
        },
        source => {
            source_table => 'o',
            primary_key  => 'id',
            rows         => defined($tf) ? { tenant => $tf } : 'shared',
            field_order  => [qw(id tenant_id site_id contact_id)],
            columns      => \%cols,
            associations => {
                contact => {
                    to          => 'contact',
                    on          => { contact_id => 'id' },
                    join        => 'left',
                    cardinality => 'one',
                },
            },
        },
        writes => { insert => {}, update => {} },
    };
}

# Domain v3 refuses a shared root associating to tenant-scoped contacts at parse time.
ok !eval { Selecto::Domain->parse( raw_dom(undef) ); 1 },
    'shared root associating to tenant-scoped contact is refused at parse time';
is $@->details->{reason}, 'shared_to_tenant', 'with reason shared_to_tenant';

my %want = (
    'guarded, required tenant_id=2, contact 1'   => 'cardinality_mismatch',
    'guarded, required tenant_id=2, contact 2'   => 'stored',
    'unguarded, contact 1'                       => 'cardinality_mismatch',
    'unguarded, contact 2'                       => 'stored',
    map { ( "pair site->tenant, required $_, contact 1" => 'cardinality_mismatch', "pair site->tenant, required $_, contact 2" => 'stored' ) }
      qw(in or eq),
);

sub run {
    my ( $n, $f ) = @_;
    $db->do("DELETE FROM o");
    $db->do("INSERT INTO o VALUES(1,2,2,NULL)");
    my $r = eval { $f->(); 1 } ? 'stored' : do { my $e = $@; blessed $e ? $e->code : substr( $e, 0, 90 ) };
    my ($c) = $db->selectrow_array('SELECT contact_id FROM o');
    is( $r, $want{$n} // 'missing_tenant_scope', $n );
    is( $c, $r eq 'stored' ? $c : undef, "$n: the reference stored" );
}

my $D   = Selecto::Domain->parse( raw_dom('tenant_id') );
my $lim = $D->with_required_predicate( $E->eq( 'tenant_id', 2 ) );
my $e   = Selecto::Engine->new( adapter => $ad, domain => $lim, scope => { tenant => 2 } );
for my $c ( 1, 2 ) {
    run(
        "guarded, required tenant_id=2, contact $c",
        sub {
            $e->execute_write(
                $e->enforce_query(
                    Selecto::Write::Command->new(
                        operation      => 'update',
                        relation       => 'o',
                        assignments    => { contact_id => $c },
                        predicate      => $E->eq( 'id', 1 ),
                        expected_count => 1,
                    ),
                    $e->query->where( $E->gte( 'id', 0 ) ),
                )
            );
        }
    );
    run(
        "unguarded, contact $c",
        sub {
            $e->execute_write(
                Selecto::Write::Command->new(
                    operation      => 'update',
                    relation       => 'o',
                    assignments    => { contact_id => $c },
                    predicate      => $E->eq( 'id', 1 ),
                    expected_count => 1,
                )
            );
        }
    );
}

my $P = Selecto::Domain->parse( raw_dom('site_id') );
for my $l (
    [ 'in', $E->in( 'tenant_id', [ 1, 2 ] ) ],
    [ 'or', $E->any( $E->eq( 'tenant_id', 2 ), $E->eq( 'id', 1 ) ) ],
    [ 'eq', $E->eq( 'tenant_id', 2 ) ],
  )
{
    for my $c ( 1, 2 ) {
        my $e2 = Selecto::Engine->new(
            adapter => $ad,
            domain  => $P->with_required_predicate( $l->[1] ),
            scope   => { tenant => 2 },
        );
        run(
            "pair site->tenant, required $l->[0], contact $c",
            sub {
                $e2->execute_write(
                    Selecto::Write::Command->new(
                        operation      => 'update',
                        relation       => 'o',
                        assignments    => { contact_id => $c },
                        predicate      => $E->eq( 'id', 1 ),
                        expected_count => 1,
                    )
                );
            }
        );
    }
}

done_testing;
