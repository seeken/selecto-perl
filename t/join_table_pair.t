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

# Orders have labels through a join table; orders and links have a tenant,
# labels are shared. A row of the join table that names the order of one tenant
# and the tenant of another joins nothing, whether or not the engine has a
# tenant (using `tenants => 'all'` for cross-tenant host reads).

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
    return {
        source_table => $table,
        rows         => 'shared',
        primary_key  => 'id',
        field_order  => $fields,
        columns      => {
            map { ( $_ => { type => $_ eq 'name' ? 'string' : 'integer' } ) } @$fields,
        },
        %rest,
    };
}

sub contract {
    my (%o) = @_;
    my @tenant = ( rows => { tenant => 'tenant_id' } );
    return {
        schema_version => 3,
        name           => 'Orders',
        domain_version => '1',
        ( $o{all_tenants} ? ( tenants => 'all' ) : () ),
        source         => relation(
            jtp_orders => [qw(id tenant_id)],
            ( $o{shared} ? () : @tenant ),
            associations => {
                labels => {
                    to          => 'label',
                    join        => 'left',
                    cardinality => 'many',
                    through     => {
                        schema => 'link',
                        from   => { id => 'order_id' },
                        to     => { label_id => 'id' },
                    },
                },
            },
        ),
        schemas => {
            label => relation( jtp_labels => [qw(id name)] ),
            link  => relation( 'jtp_links', [qw(id tenant_id order_id label_id)], @tenant ),
            ( $o{other} ? ( other => relation( 'archive.jtp_links', [qw(id tenant_id)] ), sales => relation( 'sales.jtp_links', [qw(id tenant_id)], @tenant ) ) : () ),
        },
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
    my $host    = Selecto::Engine->new( domain => Selecto::Domain->parse( contract( all_tenants => 1 ) ), adapter => $adapter );
    my $open    = sub { return Selecto::Engine->new( domain => Selecto::Domain->parse( contract() ), adapter => $adapter, @_ ) };
    my ( $seven, $eight ) = map { $open->( scope => { tenant => $_ } ) } 7, 8;
    my %queries = (
        'a join'        => [ $q->( 'id', 'labels.name' )->order_by('id'), [ [ 1, 'red' ], [ 2, 'blue' ], [ 3, undef ], [ 4, undef ] ] ],
        'a filter'      => [ $q->('id')->where( $E->eq( 'labels.name', 'red' ) ), [ [1] ] ],
        'exists'        => [ $q->('id')->where( $E->exists('labels') )->order_by('id'), [ [1], [2] ] ],
        'not exists'    => [ $q->('id')->where( $E->not( $E->exists('labels') ) )->order_by('id'), [ [3], [4] ] ],
        'related count' => [ $q->( 'id', $E->related_count( 'labels', 'id' )->as('n') )->order_by('id'), [ [ 1, 1 ], [ 2, 1 ], [ 3, 0 ], [ 4, 0 ] ] ],
    );
    for my $key ( sort keys %queries ) {
        my ( $query, $rows ) = @{ $queries{$key} };
        is_deeply $host->all($query)->{rows}, $rows, "$name: $key without a tenant (tenants => all)";
        my %tenant = ( 1 => 7, 2 => 8, 3 => 7, 4 => 8 );
        for my $case ( [ 7, $seven ], [ 8, $eight ] ) {
            is_deeply $case->[1]->all($query)->{rows}, [ grep { $tenant{ $_->[0] } == $case->[0] } @$rows ], "$name: $key: tenant $case->[0] reads its part of them";
        }
    }
    if ($mysql) { $dbh->do("DROP TABLE $_") for @names }
}

# Domain v3 refuses shared source -> tenanted bridge at parse time.
ok !eval { Selecto::Domain->parse( contract( shared => 1 ) ); 1 }, 'shared source through tenanted link refuses at load';
is blessed($@) && $@->code, 'invalid_domain', 'refusal code is invalid_domain';

done_testing;
