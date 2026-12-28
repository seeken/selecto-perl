use 5.034;
use strict;
use warnings;
use Test::More;
use DBI;
use Selecto;
use Selecto::API::EngineHandler ();
use Selecto::BoundedQuery       ();
use Selecto::CannedPage         ();
use Selecto::Engine             ();
use Selecto::Query              ();

# A host limits an engine to a tenant with scope, with a required predicate, with
# require_tenant_filter or with a read context. Each limits every read of the
# engine, so public routes answer all four alike.

my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1 } );
$dbh->do($_)
  for 'CREATE TABLE items (id INTEGER PRIMARY KEY, tenant_id INTEGER, name TEXT, owner_id INTEGER)',
  "INSERT INTO items VALUES (1, 7, 'mine', 1), (2, 8, 'theirs', 1)",
  'CREATE TABLE owners (id INTEGER PRIMARY KEY, tenant_id INTEGER, name TEXT)',
  "INSERT INTO owners VALUES (1, 8, 'their owner')";

my $relation = sub {
    my ( $table, $fields, %rest ) = @_;
    return {
        source_table => $table,
        rows => 'shared',
        primary_key => 'id',
        field_order => [ sort keys %$fields ],
        columns => {
            map { ( $_ => { type => $fields->{$_} } ) } keys %$fields,
        },
        %rest,
    };
};
my $domain = Selecto::Domain->parse(
    {
        schema_version => 3,
        domain_version => '1',
        name => 'Items',
        source => $relation->(
            items => { id => 'integer', tenant_id => 'integer', name => 'string', owner_id => 'integer' },
            rows => { tenant => 'tenant_id' },
            associations => {
                owner => { to => 'owners', on => { owner_id => 'id' }, join => 'left', cardinality => 'one' },
            },
        ),
        schemas => {
            owners => $relation->(
                owners => { id => 'integer', tenant_id => 'integer', name => 'string' },
                rows => { tenant => 'tenant_id' },
            ),
        },
    }
);
my $engine = sub { return Selecto::Engine->new( adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ), domain => $domain, @_ ) };

my %limited = (
    'an engine tenant' => $engine->( scope => { tenant => 7 } ),
    'a trusted filter' => $engine->()->require_tenant_filter( tenant_id => 7 ),
    'a read context'   => $engine->()->with_read_context( { tenant_id => 7 } )->apply_tenant_scope,
);
my $page = Selecto::CannedPage->new(
    id => 'items', domain => $domain, dataset => { query => Selecto::Query->new, entity_key => ['id'] },
    views => [ { id => 'list', kind => 'detail', query => Selecto::Query->new->select( 'id', 'name', 'owner.name' )->order_by('id') } ],
);
my $handler = Selecto::API::EngineHandler->new;
my $select  = [ 'id', 'name', 'owner.name' ];
my $mine    = [ [ 1, 'mine', undef ] ];
for my $how ( sort keys %limited ) {
    my $given = $limited{$how};
    is_deeply( $handler->query( $given, { select => $select } )->{rows}, $mine, "$how: the query route answers" );
    is_deeply( Selecto::BoundedQuery->all( $given, $given->query->select(@$select), max_rows => 5 )->{rows}, $mine, "$how: a bounded query answers" );
    ok( eval { $page->run( $given, {} ); 1 }, "$how: a canned page answers" ) or diag $@;
}

for my $case ( [ 'no limit' => $engine->() ], [ 'a filter on another field' => $engine->()->require_tenant_filter( name => 'mine' ) ],
    [ 'a read context that is not applied' => $engine->()->with_read_context( { tenant_id => 7 } ) ] ) {
    my ( $how, $given ) = @$case;
    ok !eval { $handler->query( $given, { select => $select } ); 1 }, "$how: the query route refuses";
    is $@->code, 'missing_tenant_scope', "$how: for want of a tenant";
}

# Writes take no tenant from a read filter.
ok !eval { $limited{'a trusted filter'}->assert_tenant_boundary( access => 'write' ); 1 }, 'a read filter does not allow a public write';

done_testing;
