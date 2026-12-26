use 5.034;
use strict;
use warnings;
use Test::More;
use DBI          ();
use JSON::PP     ();
use Scalar::Util qw(blessed);
use lib 't/lib';
use Selecto;
use Selecto::Domain       ();
use Selecto::Engine       ();
use Selecto::Expression   ();
use Selecto::Write        ();
use Selecto::Write::Scope ();
use TestPostgreSQL        ();
use RefusedOnLoad         ();

# A table that one part of a domain marks as shared by all tenants has no tenant
# column in another part: such a domain does not load. Synthetic data only.

my ( $T, $F ) = ( JSON::PP::true, JSON::PP::false );
my $E = 'Selecto::Expression';

sub relation {
    my ( $table, %o ) = @_;
    my @columns = qw(id tenant_id parent_id label);
    return { source_table => $table, primary_key => 'id', fields => [@columns], associations => $o{to} // {},
        ( $o{tenant} ? ( tenant_field => 'tenant_id' ) : () ),
        columns => { map { ( $_ => { type => $_ eq 'label' ? 'string' : 'integer' } ) } @columns } };
}
sub to { my ( $schema, %o ) = @_; return { queryable => $schema, owner_key => 'parent_id', related_key => 'id', cardinality => 'one', %o } }
sub keyed { my ( $table, $tenant ) = @_; return { foreign_keys => { parent_id => { source => 'input', references => { relation => $table, field => 'id', tenant_field => $tenant } } } } }

# %o: shared, table, tenant, to, schemas, scope, constraints, children, ownership (of the children).
sub domain {
    my (%o) = @_;
    my %scope = ( ( $o{shared} ? ( shared => $T ) : () ), %{ $o{scope} // {} } );
    return { schema_version => 1, name => 'Rates', joins => {}, schemas => $o{schemas} // {},
        source => relation( $o{table} // 'rates', tenant => $o{tenant}, to => $o{to} ),
        writes => { operations => { update => { enabled => $T } }, fields => { label => { updatable => $T }, parent_id => { updatable => $T } },
            ( %scope ? ( scope => \%scope ) : () ), ( $o{constraints} ? ( constraints => $o{constraints} ) : () ),
            ( $o{children} ? ( relationships => { map { ( $_ => child( $o{children}{$_}, $o{ownership} ) ) } keys %{ $o{children} } } ) : () ) } };
}
sub child {
    my ( $domain, $ownership ) = @_;
    return { writable => $T, ownership => $ownership // 'composition', cardinality => 'many', table => $domain->{source}{source_table}, child_key => 'parent_id',
        parent_key => 'id', identity_fields => ['id'], allowed_ops => [qw(insert update delete)], domain => $domain };
}
sub refusal {
    my ($code) = @_;
    return undef if eval { $code->(); 1 };
    my $e = $@;
    die $e unless blessed($e) && $e->isa('Selecto::Error');
    return $e;
}

my $limit  = { tenant => { field => 'tenant_id' } };
my %rates  = ( rates => relation( 'rates', tenant => 1 ) );
my %plain  = ( rates => relation('rates') );
my $marked = 'writes.scope.shared';
my $nested = 'writes.relationships.lines.domain';

# name => [refused domain, the mark, the tenant column, the same domain made valid]
my %CASE = (
    'a schema' => [ domain( shared => 1, schemas => {%rates} ), $marked, 'schemas.rates.tenant_field', domain( shared => 1, schemas => {%plain} ) ],
    'the second of two schemas of the table' => [ domain( shared => 1, schemas => { a => relation('rates'), b => relation( 'rates', tenant => 1 ) } ),
        $marked, 'schemas.b.tenant_field', domain( shared => 1, schemas => { a => relation('rates'), b => relation( 'other', tenant => 1 ) } ) ],
    'a schema that an association joins' => [ domain( shared => 1, schemas => {%rates}, to => { rates => to('rates') } ), $marked, 'schemas.rates.tenant_field',
        domain( shared => 1, schemas => {%plain}, to => { rates => to('rates') } ) ],
    'a foreign key' => [ domain( shared => 1, constraints => keyed( 'rates', 'tenant_id' ) ), $marked,
        'writes.constraints.foreign_keys.parent_id.references.tenant_field', domain( shared => 1, constraints => keyed( 'rates', $F ) ) ],
    'the scope keys of an association to it' => [
        domain( table => 'orders', tenant => 1, schemas => {%plain}, to => { rates => to( 'rates', source_scope_key => 'tenant_id', target_scope_key => 'tenant_id' ) },
            children => { lines => domain( table => 'rates', shared => 1 ) } ),
        "$nested.$marked", 'source.associations.rates.target_scope_key',
        domain( table => 'orders', tenant => 1, schemas => {%plain}, to => { rates => to( 'rates', source_scope_key => 'label', target_scope_key => 'label' ) }, ownership => 'shared_reference',
            children => { lines => domain( table => 'rates', shared => 1 ) } ) ],
    'the scope keys of an association from it' => [
        domain( shared => 1, schemas => { regions => relation( 'regions', tenant => 1 ) }, to => { region => to( 'regions', source_scope_key => 'tenant_id', target_scope_key => 'tenant_id' ) } ),
        $marked, 'source.associations.region.source_scope_key',
        domain( shared => 1, schemas => { regions => relation('regions') }, to => { region => to('regions') } ) ],
    'the bridge of an association' => [
        domain( table => 'orders', tenant => 1, schemas => { tags => relation( 'tags', tenant => 1 ) },
            to => { tags => to( 'tags', cardinality => 'many', through => { table => 'rates', owner_key => 'parent_id', related_key => 'id',
                source_scope_key => 'tenant_id', through_scope_key => 'tenant_id', target_scope_key => 'tenant_id' } ) },
            children => { lines => domain( table => 'rates', shared => 1 ) } ),
        "$nested.$marked", 'source.associations.tags.through.through_scope_key', undef ],
    'a child domain' => [ domain( shared => 1, children => { lines => domain( tenant => 1 ) } ), $marked, "$nested.source.tenant_field",
        domain( shared => 1, children => { lines => domain( table => 'lines', tenant => 1 ) } ) ],
    'the write scope of a child domain' => [ domain( shared => 1, children => { lines => domain( scope => $limit ) } ), $marked, "$nested.writes.scope.tenant",
        domain( shared => 1, children => { lines => domain( shared => 1 ) } ) ],
    'the source, for the mark of a child domain' => [ domain( tenant => 1, children => { lines => domain( shared => 1 ) } ), "$nested.$marked", 'source.tenant_field',
        domain( tenant => 1, children => { lines => domain( table => 'lines', shared => 1 ) } ) ],
    'the write scope, for the mark of a child domain' => [ domain( scope => $limit, children => { lines => domain( shared => 1 ) } ), "$nested.$marked", 'writes.scope.tenant', undef ],
    'a schema, for the mark of a child domain' => [ domain( table => 'orders', tenant => 1, schemas => {%rates}, children => { lines => domain( table => 'rates', shared => 1 ) } ),
        "$nested.$marked", 'schemas.rates.tenant_field', domain( table => 'orders', tenant => 1, schemas => {%plain}, children => { lines => domain( table => 'rates', shared => 1 ) } ) ],
    'a grandchild' => [ domain( shared => 1, children => { lines => domain( table => 'lines', tenant => 1, children => { lines => domain( tenant => 1 ) } ) } ),
        $marked, "$nested.$nested.source.tenant_field", undef ],
    'a schema of a child domain' => [ domain( shared => 1, children => { lines => domain( table => 'lines', tenant => 1, schemas => {%rates} ) } ),
        $marked, "$nested.schemas.rates.tenant_field", undef ],
    'both inside one child domain' => [ domain( table => 'orders', tenant => 1, children => { lines => domain( table => 'rates', shared => 1, schemas => {%rates} ) } ),
        "$nested.$marked", "$nested.schemas.rates.tenant_field", undef ],
    'two child domains' => [ domain( table => 'orders', tenant => 1, children => { a => domain( tenant => 1 ), b => domain( shared => 1 ) } ),
        "writes.relationships.b.domain.$marked", 'writes.relationships.a.domain.source.tenant_field', undef ],
);
for my $name ( sort keys %CASE ) {
    my ( $refused, $mark, $column, $valid ) = @{ $CASE{$name} };
    my $error = refusal( sub { Selecto::Domain->parse($refused) } );
    is $error && $error->code, 'invalid_domain', "$name: refused";
    is $error && $error->message, "$mark says that all tenants share the table rates, and $column declares its tenant column: remove one of them", "$name: both places are named";
    is refusal( sub { Selecto::Domain->parse($valid) } ), undef, "$name: loads without the contradiction" if $valid;
}

# Without the mark none of them loads either: the parts of the domain still disagree
# about the table, or lead from it to a table of tenants.
my %without = (
    'a schema that an association joins'          => 'shared_to_tenant',
    'the bridge of an association'                => 'shared_to_tenant',
    'the scope keys of an association from it'    => 'shared_to_tenant',
    'the scope keys of an association to it'      => 'invalid_relationship_ownership',
);
my $unmark = sub {
    my ( $self, $node ) = @_;
    return [ map { $self->( $self, $_ ) } @$node ] if ref($node) eq 'ARRAY';
    return $node unless ref($node) eq 'HASH';
    return { map { $_ eq 'shared' ? () : ( $_ => $self->( $self, $node->{$_} ) ) } keys %$node };
};
for my $name ( sort keys %CASE ) {
    my $error = refusal( sub { Selecto::Domain->parse( $unmark->( $unmark, $CASE{$name}[0] ) ) } );
    is $error && $error->code, $without{$name} // 'invalid_tenant_field', "$name: without the mark";
}

# The written table has a plain name, never one with a schema. It may be the table
# of any schema that another part names, and on some servers in any case.
is refusal( sub { Selecto::Domain->parse( domain( table => 'app.rates', shared => 1 ) ) } )->code, 'invalid_identifier', 'a marked table with a schema in its name does not load at all';
is refusal( sub { Selecto::Domain->parse( domain( shared => 1, constraints => keyed( $_, 'tenant_id' ) ) ) } )->code, 'invalid_domain', "$_ may be the marked table" for 'app.rates', 'Rates';
is refusal( sub { Selecto::Domain->parse( domain( shared => 1, schemas => { rates => relation( 'app.rates', tenant => 1 ) } ) ) } )->code, 'invalid_domain', 'so may the one of a schema';
is refusal( sub { Selecto::Domain->parse( domain( shared => 1, constraints => keyed( 'app.old_rates', 'tenant_id' ), schemas => { old => relation( 'app.old_rates', tenant => 1 ) } ) ) } ), undef, 'another table loads';

my $valid = domain( shared => 1, schemas => {%plain} );
my $overlay = { schemas => { rates => { tenant_field => 'tenant_id' } } };
is refusal( sub { Selecto::Domain->compose( $valid, $overlay ) } )->code, 'invalid_domain', 'an overlay cannot add the tenant column';
is refusal( sub { Selecto::Domain->compose( domain( tenant => 1, schemas => {%rates} ), { writes => { scope => { shared => $T } } } ) } )->code, 'invalid_domain', 'nor the mark';

my $tree = Selecto::Domain->parse( domain( children => { lines => domain( shared => 1 ) } ) );
like refusal( sub { $tree->with_tenant_field('tenant_id') } )->message, qr/^\Q$nested.$marked\E says .* and with_tenant_field declares/, 'nor can the host name one later';
is refusal( sub { Selecto::Domain->parse( domain( children => { lines => domain( table => 'lines', shared => 1 ) } ) )->with_tenant_field('tenant_id') } ), undef, 'unless it is another table';

# Schema 2, and the check of a document.
my $second = Selecto::Domain->parse($valid)->schema_diagnostics->[0]{document};
is refusal( sub { Selecto::Domain->parse($second) } ), undef, 'a schema 2 document loads';
$second->{schemas}{rates}{tenant_field} = 'tenant_id';
is refusal( sub { Selecto::Domain->parse($second) } )->code, 'invalid_domain', 'and is held to the same';
my $found = Selecto::Domain->check( $CASE{'a schema'}[0] );
ok !$found->{valid}, 'the check finds it';
is_deeply [ sort map { "$_->{code} $_->{pointer}" } @{ $found->{errors} } ],
  [ 'invalid_domain /writes/scope/shared', 'invalid_tenant_field /schemas/rates/tenant_field' ], 'at the mark, and at the definition that disagrees';

# What the refusal prevents.
for my $backend (
    ( eval { require DBD::SQLite; 1 } ? [ sqlite => sub { DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } ) } ] : () ),
    ( TestPostgreSQL->configured ? [ postgresql => sub { TestPostgreSQL->connect } ] : () ) )
{
    my ( $kind, $connect ) = @$backend;
    my $db = $connect->();
    $db->do($_) for ( $kind eq 'sqlite' ? 'CREATE TABLE' : 'CREATE TEMPORARY TABLE' ) . ' rates (id integer, tenant_id integer, parent_id integer, label varchar(20))', q{INSERT INTO rates VALUES (1, 7, NULL, 'ours'), (2, 8, NULL, 'theirs')};
    my $loaded = do {
        no warnings 'redefine';
        local *Selecto::Write::Scope::check_shared_tables = sub { };
        RefusedOnLoad::parse( invalid_tenant_field => $CASE{'a schema'}[0] );
    };
    Selecto::Engine->new( domain => $loaded, adapter => Selecto->adapter( $kind => dbh => $db ), scope => { tenant => 7 } )
      ->execute_write( Selecto::Write::Command->new( operation => 'update', relation => 'rates', assignments => { label => 'changed' }, predicate => $E->eq( id => 2 ), expected_count => 1 ) );
    is $db->selectrow_array('SELECT label FROM rates WHERE tenant_id = 8'), 'changed', "$kind: without the refusal, tenant 7 changes the row of tenant 8";
}

done_testing;
