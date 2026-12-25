use 5.034;
use strict;
use warnings;
use Test::More;
use DBI          ();
use JSON::PP     ();
use Scalar::Util qw(blessed);
use lib 't/lib';
use Selecto;
use Selecto::API::EngineHandler ();
use Selecto::Domain             ();
use Selecto::Engine             ();
use Selecto::Write              ();
use Selecto::Write::Operation   ();
use Selecto::Write::PortableCommand ();
use TestPostgreSQL              ();

# An association with where or conditions on its target's primary key is a
# reference like any other: a tenant cannot store another tenant's key through
# it. Only one on another key, which picks among several rows, is a lookup that
# the guard leaves out. Synthetic data only.

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

my $T = JSON::PP::true;
my %OPTIONS = (
    plain      => {},
    where      => { where => { active => 1 } },
    conditions => { conditions => [ { left => 'ordered_on', op => 'gte', right => 'since' } ] },
);

sub code_of {
    my ($code) = @_;
    return 'ok' if eval { $code->(); 1 };
    my $e = $@;
    return "died: $e" unless blessed($e) && $e->isa('Selecto::Error');
    return $e->details->{code} // $e->details->{issue} // $e->code;
}

sub relation {
    my ( $table, $key, %columns ) = @_;
    return { source_table => $table, ( defined($key) ? ( primary_key => $key ) : () ),
        fields => [ sort keys %columns ], columns => { map { ( $_ => { type => $columns{$_} } ) } keys %columns },
        associations => {} };
}

# %o: kind (of %OPTIONS), related_key, primary_key (undef: undeclared),
# tenancy (0: the customers schema declares none), fk (an explicit reference).
sub source {
    my ( $table, %o ) = @_;
    return { %{ relation( $table, 'id', id => 'integer', tenant_id => 'integer', customer_id => 'integer',
            ordered_on => 'date', ( $table eq 'ref_lines' ? ( order_id => 'integer' ) : () ) ) },
        tenant_field => 'tenant_id',
        associations => { customer => { queryable => 'customers', owner_key => 'customer_id',
            related_key => $o{related_key} // 'id', ( exists $o{cardinality} ? () : ( cardinality => 'one' ) ),
            ( $o{cardinality} ? ( cardinality => $o{cardinality} ) : () ), %{ $OPTIONS{ $o{kind} } } },
            ( $o{vendor} ? ( vendor => { queryable => 'vendors', owner_key => 'customer_id', related_key => 'id',
                cardinality => 'one', where => { active => 1 } } ) : () ) } };
}

sub schemas {
    my (%o) = @_;
    return { customers => { %{ relation( 'ref_customers', ( exists $o{primary_key} ? $o{primary_key} : 'id' ),
            id => 'integer', tenant_id => 'integer', number => 'integer', active => 'integer', since => 'date' ) },
        ( $o{tenancy} // 1 ? ( tenant_field => 'tenant_id' ) : () ) },
        vendors => { %{ relation( 'ref_vendors', 'id', id => 'integer', tenant_id => 'integer', active => 'integer' ) },
            tenant_field => 'tenant_id' } };
}

sub writes {
    my (%o) = @_;
    return {
        operations => { insert => { enabled => $T }, update => { enabled => $T } },
        scope  => { tenant => { required => $T, field => 'tenant_id', satisfied_by => ['trusted_context'] } },
        fields => { map( { ( $_ => { insertable => $T, updatable => $T } ) } qw(id customer_id ordered_on) ),
            map { ( $_ => { insertable => $T, immutable => $T } ) } qw(tenant_id), ( $o{child} ? 'order_id' : () ) },
        ( $o{fk} ? ( constraints => { foreign_keys => { customer_id => { source => 'input',
            references => { relation => 'ref_customers', field => 'id', %{ $o{fk} } } } } } ) : () ),
    };
}

# The domain and its child, without any tenant when tenantless is set.
sub orders {
    my (%o) = @_;
    my $contract = orders_contract(%o);
    if ( $o{tenantless} ) {
        for my $domain ( $contract, $contract->{writes}{relationships}{lines}{domain} ) {
            delete $_->{tenant_field} for $domain->{source}, values %{ $domain->{schemas} };
            delete $domain->{writes}{scope};
        }
    }
    return Selecto::Domain->parse($contract);
}

sub orders_contract {
    my (%o) = @_;
    my $writes = writes(%o);
    $writes->{relationships} = { lines => { writable => $T, ownership => 'owned', cardinality => 'many',
        allowed_ops => ['insert'], child_key => 'order_id', parent_key => 'id', identity_fields => ['id'], max_items => 4,
        domain => { schema_version => 1, domain_version => '1', name => 'Lines', joins => {},
            source => source( 'ref_lines', %o ), schemas => schemas(%o), writes => writes( %o, child => 1 ) } } };
    return { schema_version => 1, domain_version => '1', name => 'Orders', joins => {},
        source => source( 'ref_orders', %o ), schemas => schemas(%o), writes => $writes };
}

# A target with a composite key. The rule for it is checked on the references a
# contract describes.
subtest 'composite keys' => sub {
    my $guarded = sub {
        my (%o) = @_;
        my $references = Selecto::Engine::_contract_references(
            { source => source( 'ref_orders', %o ), schemas => schemas(%o) }, 'ref_orders' );
        return scalar( () = Selecto::Engine::_guarded_associations($references) );
    };
    for my $kind (qw(where conditions)) {
        my @composite = ( kind => $kind, primary_key => [qw(tenant_id id)] );
        is $guarded->(@composite), 1, "$kind: the declared tenant field and the related key are guarded";
        is $guarded->( kind => $kind, primary_key => [qw(id tenant_id)] ), 1, "$kind: in either order";
        is $guarded->( kind => $kind, primary_key => ['id'] ), 1, "$kind: so is a list of the related key";
        is $guarded->( kind => $kind, primary_key => [qw(id since)] ), 0, "$kind: one column of another composite key is a lookup";
        is $guarded->( kind => $kind, primary_key => [qw(tenant_id id since)] ), 0, "$kind: also beside the tenant field";
        is $guarded->( @composite, tenancy => 0 ), 0, "$kind: also where the target declares no tenant field";
    }
    # Without a declared cardinality a key of the tenant field and the related
    # key makes the association to-one, with or without conditions.
    for my $kind ( sort keys %OPTIONS ) {
        my @undeclared = ( kind => $kind, primary_key => [qw(tenant_id id)] );
        is $guarded->( @undeclared, cardinality => undef ), 1, "$kind: guarded when it declares no cardinality";
        is $guarded->( @undeclared, cardinality => 'many' ), 0, "$kind: left out when declared to-many";
    }
    is code_of( sub { orders( kind => $_, primary_key => [qw(tenant_id id)] ) } ), 'ok', "$_: the parser takes a composite key"
      for sort keys %OPTIONS;
};

my @backends = ( [ sqlite => sub {
    return DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
} ] );
push @backends, [ postgresql => sub {
    my $dbh = TestPostgreSQL->connect;
    $dbh->do($_) for 'SET client_min_messages = warning', 'SET search_path TO pg_temp';
    return $dbh;
} ] if TestPostgreSQL->configured;

for my $backend (@backends) {
    my ( $name, $connect ) = @$backend;
    my $dbh = $connect->();
    my $temporary = $name eq 'postgresql' ? 'TEMPORARY ' : '';
    $dbh->do("CREATE ${temporary}TABLE $_") for
      'ref_customers (id integer PRIMARY KEY, tenant_id integer, number integer, active integer, since date)',
      'ref_orders (id integer PRIMARY KEY, tenant_id integer, customer_id integer, ordered_on date)',
      'ref_lines (id ' . ( $name eq 'postgresql' ? 'serial' : 'integer' ) . ' PRIMARY KEY, order_id integer, tenant_id integer, customer_id integer, ordered_on date)';
    $dbh->do("CREATE ${temporary}TABLE ref_vendors (id integer PRIMARY KEY, tenant_id integer, active integer)");
    $dbh->do('INSERT INTO ref_vendors VALUES (60, 7, 1), (90, 9, 1)');
    # 70 and 71 (inactive) are tenant 7's; 90 is tenant 9's. Number 5 is shared.
    $dbh->do(q{INSERT INTO ref_customers VALUES (70, 7, 5, 1, '2026-01-01'), (71, 7, 5, 0, '2027-01-01'), (90, 9, 5, 1, '2026-01-01')});
    my $stored = sub { $dbh->selectcol_arrayref("SELECT customer_id FROM $_[0] ORDER BY id") };
    my $attempt = sub {
        my ( $operation, $customer, %o ) = @_;
        $dbh->do("DELETE FROM $_") for qw(ref_lines ref_orders);
        $dbh->do(q{INSERT INTO ref_orders VALUES (1, 7, NULL, '2026-06-01')});
        return code_of( sub {
            my $engine = Selecto::Engine->new( domain => orders(%o), ( $o{tenantless} ? () : ( scope => { tenant => 7 } ) ),
                adapter => Selecto->adapter( $name => ( dbh => $dbh ) ) );
            my %values = ( customer_id => $customer );
            return $engine->execute_write( Selecto::Write::Command->new( operation => 'insert', relation => 'ref_orders',
                assignments => { %values, id => 2, ordered_on => '2026-06-01' } ) ) if $operation eq 'insert';
            return $engine->execute_write( Selecto::Write::Command->new( operation => 'update', relation => 'ref_orders',
                assignments => \%values, predicate => Selecto::Expression->eq( id => 1 ) ) ) if $operation eq 'update';
            return Selecto::API::EngineHandler->new->write( $engine, { operation => 'insert', assignments => {
                id => 2, ordered_on => '2026-06-01', lines => [ { %values, ordered_on => '2026-06-01' } ] } } )
              if $operation eq 'nested';
            return $engine->execute_graph( Selecto::Write::Graph->new( nodes => [
                { id => 'order', command => Selecto::Write::Command->new( operation => 'insert', relation => 'ref_orders',
                    assignments => { id => 2, ordered_on => '2026-06-01' }, metadata => { returning => ['id'] } ) },
                { id => 'line', bindings => [ { field => 'order_id', from => 'order', key => 'id' } ],
                  command => Selecto::Write::Command->new( operation => 'insert', relation => 'ref_lines',
                    assignments => { %values, id => 1, ordered_on => '2026-06-01' } ) },
            ] ) );
        } );
    };

    for my $kind ( sort keys %OPTIONS ) {
        subtest "$name: $kind association on the primary key" => sub {
            for my $operation (qw(insert update graph)) {
                my $table = $operation eq 'graph' ? 'ref_lines' : 'ref_orders';
                my $holds = sub { scalar grep { defined && $_ == $_[0] } @{ $stored->($table) } };
                is $attempt->( $operation, 90, kind => $kind ), 'cardinality_mismatch', "$operation: another tenant's customer is refused";
                is $holds->(90), 0, 'and not stored';
                is $attempt->( $operation, 999, kind => $kind ), 'cardinality_mismatch', "$operation: so is a missing one";
                is $attempt->( $operation, 90, kind => $kind, primary_key => undef ), 'cardinality_mismatch', "$operation: an undeclared primary key is id";
                is $attempt->( $operation, 70, kind => $kind ), 'ok', "$operation: this tenant's customer is accepted";
                is $holds->(70), 1, 'and stored';
                is $attempt->( $operation, 71, kind => $kind ), 'ok', "$operation: also one its conditions leave out";
                is $attempt->( $operation, undef, kind => $kind ), 'ok', "$operation: a null reference is free";
                is $attempt->( $operation, 90, kind => $kind, primary_key => [qw(tenant_id id)] ), 'cardinality_mismatch',
                  "$operation: also where the key has the tenant field beside it";
                is $attempt->( $operation, 70, kind => $kind, primary_key => [qw(tenant_id id)] ), 'ok', "$operation: and this tenant's is accepted";
                is $attempt->( $operation, 70, kind => $kind, tenancy => 0 ), 'foreign_key_tenant_scope_undeclared',
                  "$operation: a target of undeclared tenancy is refused";
                is $attempt->( $operation, 90, kind => $kind, tenancy => 0, fk => { tenant_field => JSON::PP::false } ), 'ok',
                  "$operation: an explicit shared reference still wins";
            }
            is $attempt->( 'nested', 70, kind => $kind ), 'foreign_key_tenant_scope_undeclared',
              'a nested insert needs the reference declared';
            is $attempt->( 'nested', 90, kind => $kind, fk => { tenant_field => 'tenant_id' } ), 'cardinality_mismatch',
              "and then refuses another tenant's customer";
            is $attempt->( 'nested', 90, kind => $kind, primary_key => [qw(tenant_id id)], fk => { tenant_field => 'tenant_id' } ),
              'cardinality_mismatch', 'as it does with a composite key';
        };
    }
    subtest "$name: one owner key, several targets" => sub {
        my %several = ( kind => 'where', vendor => 1 );
        for my $operation (qw(insert update graph nested)) {
            my $table = $operation =~ /graph|nested/ ? 'ref_lines' : 'ref_orders';
            for my $value ( 60, 70, 90 ) {
                is $attempt->( $operation, $value, %several ), 'foreign_key_tenant_scope_undeclared', "$operation: $value is refused";
                is scalar( grep { defined } @{ $stored->($table) } ), 0, 'and not stored';
            }
        }
        is $attempt->( $_, undef, %several ), 'ok', "$_: a null is free" for qw(insert update graph);
        is $attempt->( 'insert', 70, %several, kind => 'plain' ), 'foreign_key_tenant_scope_undeclared',
          'refused also where only one of them has conditions';
        my $engine = Selecto::Engine->new( domain => orders(%several), scope => { tenant => 7 },
            adapter => Selecto->adapter( $name => ( dbh => $dbh ) ) );
        my $error = do { local $@; eval { $engine->execute_write( Selecto::Write::Command->new( operation => 'insert',
            relation => 'ref_orders', assignments => { id => 5, customer_id => 70 } ) ); 1 } ? undef : $@ };
        is $error->code, 'invalid_domain', 'the error is about the domain';
        is_deeply [ @{ $error->details }{qw(field reason)} ], [qw(customer_id different_relations)], 'and names the field';
        for my $value ( 60, 70 ) {
            my $portable = Selecto::Write::Operation->new( orders(%several)->as_contract )
              ->insert( { id => 6, customer_id => $value, ordered_on => '2026-06-01' } );
            is code_of( sub { $engine->execute_write( Selecto::Write::PortableCommand->compile( $portable, context => { tenant_id => 7 } )->{command} ) } ),
              'foreign_key_tenant_scope_undeclared', "a portable command: $value is refused";
        }
        $dbh->do('DELETE FROM ref_orders');
        $dbh->do(q{INSERT INTO ref_orders VALUES (1, 7, 60, '2026-06-01')});
        is_deeply $engine->all( $engine->query->select( 'id', 'vendor.id' ) )->{rows}, [ [ 1, 60 ] ], 'reads run as before';
        is code_of( sub { $engine->execute_write( Selecto::Write::Command->new( operation => 'update', relation => 'ref_orders',
            assignments => { ordered_on => '2026-07-01' }, predicate => Selecto::Expression->eq( id => 1 ) ) ) } ), 'ok',
          'and so do writes that leave the field out';

        # Without a tenant these writes check no reference, of one target or several.
        for my $operation (qw(insert update graph)) {
            for my $value ( 60, 70, 90, 999 ) {
                is $attempt->( $operation, $value, %several, tenantless => 1 ), 'ok', "$operation without a tenant: $value is accepted";
                is $attempt->( $operation, $value, kind => 'where', tenantless => 1 ), 'ok', 'as with one target';
            }
        }
        # A nested insert then checks that the row exists, but not through an
        # association with conditions.
        is $attempt->( 'nested', 999, kind => 'plain', tenantless => 1 ), 'cardinality_mismatch', 'nested insert without a tenant: a missing row is refused';
        for my $value ( 60, 70, 999 ) {
            is $attempt->( 'nested', $value, %several, tenantless => 1 ), 'ok', "nested insert without a tenant: $value of several targets is accepted";
            is $attempt->( 'nested', $value, kind => 'where', tenantless => 1 ), 'ok', 'as with one target';
        }

        for my $operation (qw(insert update graph)) {
            is $attempt->( $operation, $_, %several, tenancy => 0, fk => { tenant_field => JSON::PP::false } ), 'ok',
              "$operation: declared shared, $_ is stored unchecked" for 60, 70, 90;
            is $attempt->( $operation, $_, %several, fk => { tenant_field => JSON::PP::false } ), 'foreign_key_tenant_field_conflict',
              "$operation: declared shared beside its tenant column, $_ is refused" for 60, 70, 90;
            my %declared = ( %several, fk => { tenant_field => 'tenant_id' } );
            is $attempt->( $operation, 70, %declared ), 'ok', "$operation: declared as a customer, this tenant's is accepted";
            is $attempt->( $operation, $_, %declared ), 'cardinality_mismatch', "$operation: and $_ is refused" for 60, 90;
        }
        is $attempt->( 'nested', 60, %several, fk => { tenant_field => JSON::PP::false } ), 'foreign_key_tenant_scope_undeclared',
          'a nested insert does not take a shared declaration';
    };
    for my $kind (qw(where conditions)) {
        subtest "$name: $kind association on another key" => sub {
            for my $operation (qw(insert update graph)) {
                is $attempt->( $operation, 999, kind => $kind, related_key => 'number', tenancy => $_ ), 'ok',
                  "$operation: a lookup is no reference" for 0, 1;
            }
            is $attempt->( 'nested', $_->[0], kind => $kind, related_key => 'number', tenancy => $_->[1] ), 'ok',
              'nested insert: a lookup needs no declared reference' for [ 5, 1 ], [ 5, 0 ], [ 999, 1 ], [ 999, 0 ];
            is $attempt->( 'nested', 5, kind => 'plain', related_key => 'number', tenancy => 0 ), 'foreign_key_tenant_scope_undeclared',
              'nested insert: without conditions it is a reference';
            is $attempt->( 'insert', 90, kind => $kind, primary_key => 'number' ), 'ok', 'id is a lookup key when the primary key is another';
            is $attempt->( 'insert', 999, kind => $kind, primary_key => 'number', related_key => 'number' ), 'cardinality_mismatch',
              'and the declared primary key a reference';
        };
    }
    $dbh->disconnect;
}

done_testing;
