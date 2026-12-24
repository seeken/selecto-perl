use 5.034;
use strict;
use warnings;
use Test::More;
use DBI;

use Selecto;
use Selecto::API::EngineHandler;
use Selecto::Domain;
use Selecto::Engine;
use Selecto::SQLite;

# An association may have the id that some clients give the root. It is read as any
# other: orders 1 and 4 tell the channel's name from the order's own.
my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
    { RaiseError => 1, PrintError => 0 } );
$dbh->do($_) for (
    'CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, channel_id INTEGER, name TEXT)',
    'CREATE TABLE channels (id INTEGER PRIMARY KEY, campaign_id INTEGER, name TEXT)',
    'CREATE TABLE campaigns (id INTEGER PRIMARY KEY, name TEXT)',
    q{INSERT INTO orders VALUES (1,7,2,'first'),(2,7,1,'second'),(3,8,2,'third'),(4,7,3,'web')},
    q{INSERT INTO channels VALUES (1,2,'shop'),(2,1,'web'),(3,NULL,'mail')},
    q{INSERT INTO campaigns VALUES (1,'spring'),(2,'web')},
);

sub relation {
    my ( $table, $fields, $associations, %more ) = @_;
    return {
        source_table => $table,
        primary_key  => 'id',
        fields       => $fields,
        columns      => { map { ( $_ => { type => $_ eq 'name' ? 'string' : 'integer' } ) } @$fields },
        associations => $associations,
        %more
    };
}

sub answers {
    my ( $association, $below ) = @_;
    my $domain = Selecto::Domain->parse(
        {
            schema_version => 1,
            name           => 'Orders',
            source         => relation(
                'orders',
                [qw(id tenant_id channel_id name)],
                { $association => { queryable => 'channels', owner_key => 'channel_id', related_key => 'id' } },
                tenant_field => 'tenant_id'
            ),
            schemas => {
                channels => relation( 'channels', [qw(id campaign_id name)],
                    { $below => { queryable => 'campaigns', owner_key => 'campaign_id', related_key => 'id' } } ),
                campaigns => relation( 'campaigns', [qw(id name)], {} ),
            },
            joins => { $association => { type => 'left', joins => { $below => { type => 'left' } } } },
        }
    );
    my $engine = Selecto::Engine->new(
        adapter => Selecto::SQLite->new( dbh => $dbh ),
        domain  => $domain,
        scope   => { tenant => 7 }
    );
    my $ask = sub { Selecto::API::EngineHandler->new->query( $engine, {@_} )->{rows} };
    my $by  = sub { return [ { field => $_[0], direction => 'asc' } ] };
    my ( $name, $deep ) = ( "$association.name", "$association.$below.name" );
    return {
        select => $ask->( select => [ 'id', 'name', $name, $deep ], order_by => $by->('id') ),
        filter => $ask->( select => ['id'], filters => [ { field => $name, op => 'eq', value => 'web' } ] ),
        below  => $ask->( select => ['id'], filters => [ { field => $deep, op => 'eq', value => 'web' } ] ),
        exists => $ask->( select => ['id'], filters => [ [ 'exists', $association, [ 'eq', 'name', 'web' ] ] ] ),
        order  => $ask->( select => ['id'], order_by => $by->($name) ),
        group  => $engine->all( $engine->query->select($name)->group_by($name)->order_by($name) )->{rows},
    };
}

my $right = {
    select => [ [ 1, 'first', 'web', 'spring' ], [ 2, 'second', 'shop', 'web' ], [ 4, 'web', 'mail', undef ] ],
    filter => [ [1] ],
    below  => [ [2] ],
    exists => [ [1] ],
    order  => [ [4], [2], [1] ],
    group  => [ ['mail'], ['shop'], ['web'] ],
};
is_deeply answers( 'channel', 'campaign' ), $right, 'ids that name nothing else';
for my $id (qw(source root selecto_root parent target t0 r s)) {
    is_deeply answers( $id, 'campaign' ), $right, "an association of the root called $id";
    is_deeply answers( 'channel', $id ),  $right, "an association below the root called $id";
}

done_testing;
