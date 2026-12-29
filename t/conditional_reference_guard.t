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
use TestPostgreSQL              ();

# An association with v3 `where` (literal or `["this", col]`) on its target's
# primary key is a reference like any other: a tenant cannot store another
# tenant's key through it. Only one on another key (e.g. `number`) is a lookup
# that the guard leaves out.

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

my $T = JSON::PP::true;
my %OPTIONS = (
    plain      => {},
    where      => { where => [ [ 'eq', 'active', 1 ] ] },
    conditions => { where => [ [ 'lte', 'since', [ 'this', 'ordered_on' ] ] ] },
);

sub code_of {
    my ($code) = @_;
    return 'ok' if eval { $code->(); 1 };
    my $e = $@;
    return "died: $e" unless blessed($e) && $e->isa('Selecto::Error');
    return $e->details->{code} // $e->details->{issue} // $e->code;
}

sub orders_contract {
    my (%o) = @_;
    my $shared = $o{tenantless} ? 1 : 0;
    my $rows   = $shared ? 'shared' : { tenant => 'tenant_id' };
    my $cust_rows = ($o{cust_shared} || $shared) ? 'shared' : { tenant => 'tenant_id' };
    my $rel_key = $o{related_key} // 'id';
    my $cust_pk = exists $o{primary_key} ? $o{primary_key} : 'id';

    my $make_assocs = sub {
        my ($is_root) = @_;
        return {
            customer => {
                to          => 'customers',
                on          => { customer_id => $rel_key },
                join        => 'left',
                cardinality => $o{cardinality} // 'one',
                %{ $OPTIONS{ $o{kind} // 'plain' } },
            },
            ( $o{vendor} ? (
                vendor => {
                    to          => 'vendors',
                    on          => { customer_id => 'id' },
                    join        => 'left',
                    cardinality => 'one',
                    where       => [ [ 'eq', 'active', 1 ] ],
                },
            ) : () ),
            ( $is_root ? (
                lines => {
                    to          => 'lines',
                    on          => { id => 'order_id' },
                    join        => 'left',
                    cardinality => 'many',
                    owned       => $T,
                    write       => ['insert'],
                    max_items   => 10,
                },
            ) : () ),
        };
    };

    my $make_cols = sub {
        my ($is_child) = @_;
        return {
            id          => { type => 'integer', write => ['insert'] },
            tenant_id   => { type => 'integer', ( $shared ? ( write => [qw(insert update)] ) : () ) },
            customer_id => { type => 'integer', write => [qw(insert update)], ( $o{refers_to} ? ( refers_to => $o{refers_to} ) : () ) },
            ordered_on  => { type => 'date',    write => [qw(insert update)] },
            ( $is_child ? ( order_id => { type => 'integer' } ) : () ),
        };
    };

    return {
        schema_version => 3,
        domain_version => '1',
        name           => 'Orders',
        source         => {
            source_table => 'ref_orders',
            rows         => $rows,
            primary_key  => 'id',
            field_order  => [qw(id tenant_id customer_id ordered_on)],
            columns      => $make_cols->(0),
            associations => $make_assocs->(1),
        },
        schemas => {
            customers => {
                source_table => 'ref_customers',
                rows         => $cust_rows,
                primary_key  => $cust_pk,
                field_order  => [qw(id tenant_id number active since)],
                columns      => {
                    id        => { type => 'integer' },
                    tenant_id => { type => 'integer' },
                    number    => { type => 'integer' },
                    active    => { type => 'integer' },
                    since     => { type => 'date' },
                },
            },
            vendors => {
                source_table => 'ref_vendors',
                rows         => $rows,
                primary_key  => 'id',
                field_order  => [qw(id tenant_id active)],
                columns      => {
                    id        => { type => 'integer' },
                    tenant_id => { type => 'integer' },
                    active    => { type => 'integer' },
                },
            },
            lines => {
                source_table => 'ref_lines',
                rows         => $rows,
                primary_key  => 'id',
                field_order  => [qw(id order_id tenant_id customer_id ordered_on)],
                columns      => $make_cols->(1),
                associations => $make_assocs->(0),
            },
        },
        writes => {
            insert => { returning => ['id'] },
            update => { returning => ['id'] },
        },
    };
}

sub orders { return Selecto::Domain->parse( orders_contract(@_) ) }

subtest 'composite primary keys parse cleanly in v3' => sub {
    is code_of( sub { orders( kind => $_, primary_key => [qw(tenant_id id)] ) } ), 'ok', "$_: composite primary key parses"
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
                is $attempt->( $operation, 70, kind => $kind ), 'ok', "$operation: this tenant's customer is accepted";
                is $holds->(70), 1, 'and stored';
                is $attempt->( $operation, 71, kind => $kind ), 'ok', "$operation: also one its conditions leave out";
                is $attempt->( $operation, undef, kind => $kind ), 'ok', "$operation: a null reference is free";
                is $attempt->( $operation, 90, kind => $kind, primary_key => [qw(tenant_id id)] ), 'cardinality_mismatch',
                  "$operation: also where the key has the tenant field beside it";
                is $attempt->( $operation, 70, kind => $kind, primary_key => [qw(tenant_id id)] ), 'ok', "$operation: and this tenant's is accepted";
                is $attempt->( $operation, 90, kind => $kind, cust_shared => 1 ), 'ok',
                  "$operation: a shared customer schema allows cross-tenant reference";
            }
            is $attempt->( 'nested', 90, kind => $kind ), 'cardinality_mismatch',
              "nested insert refuses another tenant's customer";
            is $attempt->( 'nested', 70, kind => $kind ), 'ok',
              "nested insert accepts this tenant's customer";
        };
    }

    for my $kind (qw(where conditions)) {
        subtest "$name: $kind association on another key" => sub {
            for my $operation (qw(insert update graph)) {
                is $attempt->( $operation, 999, kind => $kind, related_key => 'number' ), 'ok',
                  "$operation: a lookup is no reference";
            }
            is $attempt->( 'insert', 90, kind => $kind, primary_key => 'number' ), 'ok', 'id is a lookup key when the primary key is another';
            is $attempt->( 'insert', 999, kind => $kind, primary_key => 'number', related_key => 'number' ), 'cardinality_mismatch',
              'and the declared primary key a reference';
        };
    }
    $dbh->disconnect;
}

done_testing;
