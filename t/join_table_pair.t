use 5.034;
use strict;
use warnings;
use Test::More;
use Scalar::Util qw(blessed);
use lib 't/lib';
use InstantOracle ();
use Selecto;
use Selecto::Engine     ();
use Selecto::Expression ();
use Selecto::Query      ();
use RefusedOnLoad ();

# Orders have labels through a join table; all three have a tenant. A row of the
# join table that names the order of one tenant and the tenant of another joins
# nothing, whether or not the engine has a tenant.

my $E      = 'Selecto::Expression';
my @tables = (
    'CREATE TABLE jtp_orders (id INTEGER PRIMARY KEY, tenant_id INTEGER)',
    'CREATE TABLE jtp_links (id INTEGER PRIMARY KEY, tenant_id INTEGER, order_id INTEGER, label_id INTEGER)',
    'CREATE TABLE jtp_labels (id INTEGER PRIMARY KEY, name VARCHAR(20))',
    'INSERT INTO jtp_orders VALUES (1, 7), (2, 8), (3, 7), (4, 8)',
    "INSERT INTO jtp_labels VALUES (1, 'red'), (2, 'blue')",

    # Both tenants use both labels. The last two rows disagree with their orders.
    'INSERT INTO jtp_links VALUES (1, 7, 1, 1), (2, 8, 2, 2), (3, 8, 1, 2), (4, 7, 4, 1)',
);

sub relation {
    my ( $table, $fields, %rest ) = @_;
    return { source_table => $table, primary_key => 'id', fields => $fields, columns => { map { ( $_ => { type => $_ eq 'name' ? 'string' : 'integer' } ) } @$fields }, associations => {}, %rest };
}

sub contract {
    my (%o) = @_;
    my @tenant = ( tenant_field => 'tenant_id' );
    return {
        schema_version => 1, name => 'Orders', domain_version => '1',
        source => relation( jtp_orders => [qw(id tenant_id)], ( $o{shared} ? () : @tenant ),
            associations => { labels => { queryable => 'label', owner_key => 'id', related_key => 'id', cardinality => 'many',
                through => { table => 'jtp_links', owner_key => 'order_id', related_key => 'label_id' } } } ),
        schemas => {
            label => relation( jtp_labels => [qw(id name)] ),
            link  => relation( 'jtp_links', [qw(id tenant_id order_id label_id)], @tenant ),
            ( $o{other} ? ( other => relation( 'archive.jtp_links', [qw(id tenant_id)] ), sales => relation( 'sales.jtp_links', [qw(id tenant_id)], @tenant ) ) : () ),
        },
        joins => { labels => { type => 'left' } },
    };
}
my $q = sub { return Selecto::Query->new->select(@_) };

for my $name (qw(sqlite postgresql duckdb mysql mariadb)) {
    my $dbh   = InstantOracle::connect_to($name) or next;
    my $mysql = $name =~ /\A(?:mysql|mariadb)\z/;
    my @names = qw(jtp_orders jtp_links jtp_labels);
    if ($mysql) { $dbh->do("DROP TABLE IF EXISTS $_") for @names }
    $dbh->do( $mysql ? $_ : s/\ACREATE TABLE/CREATE TEMP TABLE/r ) for @tables;
    my $adapter = Selecto->adapter( $name => ( dbh => $dbh, temporary_relations => 1 ) );
    my $open    = sub { return Selecto::Engine->new( domain => Selecto::Domain->parse( contract() ), adapter => $adapter, @_ ) };
    my ( $host, $seven, $eight ) = ( $open->(), map { $open->( scope => { tenant => $_ } ) } 7, 8 );
    my %queries = (
        'a join'        => [ $q->( 'id', 'labels.name' )->order_by('id'), [ [ 1, 'red' ], [ 2, 'blue' ], [ 3, undef ], [ 4, undef ] ] ],
        'a filter'      => [ $q->('id')->where( $E->eq( 'labels.name', 'red' ) ), [ [1] ] ],
        'exists'        => [ $q->('id')->where( $E->exists('labels') )->order_by('id'), [ [1], [2] ] ],
        'not exists'    => [ $q->('id')->where( $E->not( $E->exists('labels') ) )->order_by('id'), [ [3], [4] ] ],
        'related count' => [ $q->( 'id', $E->related_count( 'labels', 'id' )->as('n') )->order_by('id'), [ [ 1, 1 ], [ 2, 1 ], [ 3, 0 ], [ 4, 0 ] ] ],
    );
    for my $key ( sort keys %queries ) {
        my ( $query, $rows ) = @{ $queries{$key} };
        is_deeply $host->all($query)->{rows}, $rows, "$name: $key without a tenant";
        my %tenant = ( 1 => 7, 2 => 8, 3 => 7, 4 => 8 );
        for my $case ( [ 7, $seven ], [ 8, $eight ] ) {
            is_deeply $case->[1]->all($query)->{rows}, [ grep { $tenant{ $_->[0] } == $case->[0] } @$rows ], "$name: $key: tenant $case->[0] reads its part of them";
        }
    }
    if ($mysql) { $dbh->do("DROP TABLE $_") for @names }
}

# Where nothing tells the tenant column of the join table, a row with a tenant
# cannot be compared with it. A row without one has nothing to compare. These domains
# do not load.
my $sql = sub {
    my $engine = Selecto::Engine->new( domain => RefusedOnLoad::parse( shift, contract(@_) ), adapter => Selecto->adapter( sqlite => ( dbh => bless( {}, 'NoDatabase' ) ) ) );
    return $engine->compile( $q->( 'id', 'labels.name' ) )->sql;
};
ok !eval { $sql->( invalid_tenant_field => other => 1 ); 1 }, 'two declarations that disagree';
is blessed($@) && $@->details->{code}, 'ambiguous_join_table_tenant', 'refuse the read without a tenant too';
is $sql->( shared_to_tenant => other => 1, shared => 1 ), $sql->( shared_to_tenant => shared => 1 ), 'unless the row before has no tenant';

done_testing;
