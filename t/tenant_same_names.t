use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Selecto;
use Selecto::Domain;
use Selecto::Engine;
use Selecto::Expression;
use Selecto::Query;
use lib 't/lib';
use RefusedOnLoad ();

# One name, two meanings. The company_id of customers is their tenant; that of
# shipments is the carrier, and their tenant is owner_id. A relation is limited on
# the tenant field that it declares and on nothing else, so the same relation has
# the same rows in a plain join, in a declared member and in a nested query. A
# table or relation that declares no tenant and has a field of that name is
# refused in a nested query: nothing tells what the field is.

my $E = 'Selecto::Expression';
my $Q = 'Selecto::Query';
my @backends;
push @backends, [ sqlite => 'dbi:SQLite:dbname=:memory:', '', '' ] if eval { require DBD::SQLite; 1 };
if ( $ENV{SELECTO_PERL_TEST_POSTGRES_URL} && eval { require DBD::Pg; require Selecto::Certification; 1 } ) {
    push @backends, [ postgresql => Selecto::Certification::_connection_parts( $ENV{SELECTO_PERL_TEST_POSTGRES_URL}, 'postgresql' ) ];
}
plan skip_all => 'no database driver is installed' unless @backends;

my %fields = (
    customers => [qw(id company_id)],
    shipments => [qw(id customer_id owner_id company_id total)],
    notes     => [qw(id customer_id)],
    depots    => [qw(id customer_id company_id)],    # declares nothing
    ledgers   => [qw(company_id customer_id)],       # keyed by it
    sites     => [qw(id customer_id company_id site_id)],
);
my %key     = ( ledgers => 'company_id' );
my %declare = ( customers => 'company_id', shipments => 'owner_id', sites => 'company_id' );

sub relation {
    my ($name) = @_;
    my %to = $name eq 'customers' ? ( map { ( $_ => 'id' ) } qw(shipments notes depots ledgers sites) )
      : $name eq 'notes' ? ( map { ( $_ => 'customer_id' ) } qw(shipments depots ledgers sites) )
      :                    ();
    return {
        source_table => "tsn_$name", primary_key => $key{$name} // 'id', fields => $fields{$name},
        columns      => { map { ( $_ => { type => 'integer' } ) } @{ $fields{$name} } },
        associations => { map { ( $_ => { queryable => $_, owner_key => $to{$_}, related_key => 'customer_id' } ) } keys %to },
        ( $declare{$name} ? ( tenant_field => $declare{$name} ) : () ),
    };
}

sub domain {
    my ( $name, $limit, %more ) = @_;
    my $left   = { type => 'left' };
    my $source = relation($name);
    my %joins  = map { ( $_ => $left ) } keys %{ $source->{associations} };
    $joins{notes} = { type => 'left', joins => { map { ( $_ => $left ) } qw(shipments depots ledgers sites) } } if $joins{notes};

    # The notes have no tenant and lead to the shipments, which do.
    my $domain = RefusedOnLoad::any( {
        schema_version => 1, name => $name, source => $source, joins => \%joins, %more,
        schemas => { map { ( $_ => relation($_) ) } keys %fields },
    } );
    return $limit ? $domain->with_required_predicate($limit) : $domain;
}

for my $backend (@backends) {
    my ( $kind, @connection ) = @$backend;
    subtest $kind => sub {
        my $dbh = DBI->connect( @connection[ 0 .. 2 ], { RaiseError => 1, PrintError => 0, PrintWarn => 0, AutoCommit => 1 } );
        $dbh->do("DROP TABLE IF EXISTS tsn_$_") for sort keys %fields;
        $dbh->do( "CREATE TABLE tsn_$_ (" . join( ', ', map { "$_ INTEGER" } @{ $fields{$_} } ) . ')' ) for sort keys %fields;
        $dbh->do("INSERT INTO tsn_$_")
          for 'customers VALUES (1, 7), (2, 7), (3, 8)',
          'shipments VALUES (1, 1, 7, 30, 10), (2, 1, 7, 7, 20), (3, 2, 7, NULL, 30), (4, 2, 8, 7, 40)',
          'notes VALUES (1, 1), (2, 2)', 'depots VALUES (1, 1, 7), (2, 1, 8)', 'ledgers VALUES (30, 1), (7, 2)',
          'sites VALUES (1, 1, 7, 5), (2, 1, 7, 6), (3, 1, 8, 5)';
        my $adapter = Selecto->adapter( $kind => ( dbh => $dbh ) );
        my $seven   = $E->eq( 'company_id', 7 );
        my %limited = (
            'a predicate' => sub { Selecto::Engine->new( adapter => $adapter, domain => domain( $_[0], $E->eq( $_[1], 7 ), @_[ 2 .. $#_ ] ) ) },
            'an engine'   => sub { Selecto::Engine->new( adapter => $adapter, domain => domain( $_[0], undef, @_[ 2 .. $#_ ] ), scope => { tenant => 7 } ) },
        );
        my $rows = sub {
            my ( $engine, $build ) = @_;
            return eval {
                join ' ', sort map { join ',', map { defined($_) ? $_ + 0 : 'NULL' } @$_ } @{ $engine->all( $build->( $engine->query ) )->{rows} };
            } // ( ref($@) ? $@->code : $@ );
        };
        my $join   = { owner_key => 'id', related_key => 'k', type => 'left' };
        my $select = sub { my ( $query, $key, $value ) = @_; $query->select( $E->field($key)->as('k'), ( ref($value) ? $value : $E->field($value) )->as('v') ) };
        my %nest   = (
            with_cte      => sub { $_[0]->with_cte( 't', @_[ 1, 2 ], columns => [qw(k v)], join => $join )->select( 'id', 't.v' ) },
            subquery_join => sub { $_[0]->subquery_join( 't', @_[ 1, 2 ], columns => [qw(k v)], on => [ { left => 'id', right => 'k' } ], type => 'left' )->select( 'id', 't.v' ) },
            'a CTE in a CTE' => sub {
                my $inner = $Q->new->with_cte( 'u', @_[ 1, 2 ], columns => [qw(k v)], join => { %$join, owner_key => 'customer_id' } );
                $_[0]->with_cte( 't', domain('notes'), $select->( $inner, 'customer_id', 'u.v' ), columns => [qw(k v)], join => $join )->select( 'id', 't.v' );
            },
        );

        # [label, what the plain query selects, the nested one, rows]
        my @cases = (
            [ 'a join',  'shipments.total', $select->( $Q->new, 'customer_id', 'shipments.total' ), '1,10 1,20 2,30' ],
            [ 'a sum',   $E->related_sum( 'shipments', 'total' )->as('v'), $select->( $Q->new, 'customer_id', $E->related_sum( 'shipments', 'total' ) ), '1,30 2,30' ],
            [ 'a count', $E->related_count( 'shipments', 'id' )->as('v'), $select->( $Q->new, 'customer_id', $E->related_count( 'shipments', 'id' ) ), '1,2 2,1' ],
            [ 'a site that the relation cannot declare', 'sites.site_id', $select->( $Q->new, 'customer_id', 'sites.site_id' ), '1,5 1,6 2,NULL' ],
            [ 'a relation keyed by the name',            'ledgers.company_id', $select->( $Q->new, 'customer_id', 'ledgers.company_id' ), '1,30 2,7' ],
        );
        my $sum = { select => [ 'customer_id', { as => 's', aggregate => 'sum', field => 'total' } ], group_by => ['customer_id'] };
        my %members = ( query_members => { ctes => {
            sums  => { source => 'shipments', query => $sum, join => { owner_key => 'id', related_key => 'customer_id', type => 'left' } },
            homes => { source => 'depots', query => { select => [qw(customer_id id)] }, join => { owner_key => 'id', related_key => 'customer_id', type => 'left' } },
        } } );
        for my $how ( sort keys %limited ) {
            my $customers = $limited{$how}->( 'customers', 'company_id', %members );
            for my $case (@cases) {
                my ( $label, $plain, $nested, $want ) = @$case;
                is( $rows->( $customers, sub { $_[0]->select( 'id', $plain ) } ), $want, "$label, in the query itself, under $how" );
                is( $rows->( $customers, sub { $nest{$_}->( $_[0], domain('notes'), $nested ) } ), $want, "$label, nested, $_, under $how" ) for sort keys %nest;
            }
            is( $rows->( $customers, sub { $_[0]->with_member('sums')->select( 'id', 'sums.s' ) } ), '1,30 2,30', "a declared member, under $how" );
            is( $rows->( $customers, sub { $nest{with_cte}->( $_[0], domain('notes'), $select->( $Q->new, 'customer_id', 'id' )->where( $E->exists( 'shipments', $E->gt( 'total', 15 ) ) ) ) } ),
                '1,1 2,2', "exists, under $how" );
            is( $rows->( $customers, sub { $nest{with_cte}->( $_[0], domain('notes'), $select->( $Q->new->retarget('shipments'), 'customer_id', 'total' ) ) } ),
                '1,10 1,20 2,30', "a retarget, under $how" );
            is( $rows->( $customers, sub { $nest{with_cte}->( $_[0], domain( 'shipments', $E->eq( 'owner_id', 7 ) ), $select->( $Q->new, 'customer_id', 'total' ) ) } ),
                '1,10 1,20 2,30', "a domain of its own, under $how" );
            is( $rows->( $customers, sub { $nest{with_cte}->( $_[0], domain('shipments'), $select->( $Q->new, 'customer_id', 'total' ) ) } ),
                'missing_tenant_scope', "which needs its own limit, under $how" );
            my $depots = $select->( $Q->new, 'customer_id', 'id' );
            is( $rows->( $customers, sub { $nest{$_}->( $_[0], domain('depots'), $depots ) } ), 'missing_tenant_scope', "an undeclared domain of its own, $_, under $how" )
              for sort keys %nest;
            is( $rows->( $customers, sub { $nest{with_cte}->( $_[0], domain( 'depots', $seven ), $depots ) } ), '1,1 2,NULL', "unless it is limited all the same, under $how" );
            is( $rows->( $customers, sub { $nest{with_cte}->( $_[0], domain( 'depots', $E->eq( 'company_id', 8 ) ), $depots ) } ), 'missing_tenant_scope', "to that tenant, under $how" );
            is( $rows->( $customers, sub { $nest{with_cte}->( $_[0], domain('ledgers'), $select->( $Q->new, 'customer_id', 'company_id' ) ) } ), '1,30 2,7', "or keyed by the name, under $how" );
            is( $rows->( $customers, sub { $_[0]->select( $E->field('id')->as('k') )->union_all( domain('depots'), $Q->new->select( $E->field('id')->as('k') ) ) } ),
                'missing_tenant_scope', "an undeclared operand, under $how" );
            is( $rows->( $limited{$how}->( 'shipments', 'owner_id' ), sub { $nest{with_cte}->( $_[0], domain('depots'), $depots ) } ), '1,1 1,2 2,NULL 3,NULL',
                "the name of a carrier is no tenant, under $how" );

            # depots, which declares nothing.
            my %reach = (
                join     => $select->( $Q->new, 'customer_id', 'depots.id' ),
                exists   => $select->( $Q->new, 'customer_id', 'id' )->where( $E->exists('depots') ),
                count    => $select->( $Q->new, 'customer_id', $E->related_count( 'depots', 'id' ) ),
                sum      => $select->( $Q->new, 'customer_id', $E->related_sum( 'depots', 'id' ) ),
                retarget => $select->( $Q->new->retarget('depots'), 'customer_id', 'id' ),
            );
            for my $read ( sort keys %reach ) {
                is( $rows->( $customers, sub { $nest{$_}->( $_[0], domain('notes'), $reach{$read} ) } ), 'missing_tenant_scope', "a $read of an undeclared field, $_, under $how" )
                  for sort keys %nest;
                like( $rows->( Selecto::Engine->new( adapter => $adapter, domain => domain('notes') ), sub { $nest{with_cte}->( $_[0], domain('notes'), $reach{$read} ) } ),
                    qr/\A1,/, "but a $read without a tenant around it" );
            }
            is( $rows->( $customers, sub { $_[0]->select( $E->field('id')->as('k') )->union_all( domain('notes'), $Q->new->select( $E->field('depots.id')->as('k') ) ) } ),
                'missing_tenant_scope', "as a set operand, under $how" );
            is( $rows->( $customers, sub { $_[0]->select( $E->field('depots.id')->as('k') )->union_all( domain( 'customers', $seven ), $Q->new->select( $E->field('notes.depots.id')->as('k') ) ) } ),
                '1 1 2 2 NULL NULL', "not where the domain of the operand is limited itself, under $how" );
            is( $rows->( $customers, sub { $_[0]->select( 'id', 'depots.id', 'notes.depots.id' ) } ), '1,1,1 1,1,2 1,2,1 1,2,2 2,NULL,NULL',
                "nor for its own association, under $how" );
            is( $rows->( $customers, sub { $_[0]->retarget('depots')->select('id') } ), '1 2', "or retarget, under $how" );
            is( $rows->( $customers, sub { $_[0]->with_member('homes')->select( 'id', 'homes.id' ) } ), '1,1 1,2 2,NULL', "or member, under $how" );
        }

        # What the message says works: declare the field, or leave it out.
        my $customers = $limited{'a predicate'}->( 'customers', 'company_id' );
        my $nested    = $select->( $Q->new, 'customer_id', 'depots.id' );
        my $error     = do { eval { $customers->compile( $nest{with_cte}->( $customers->query, domain('notes'), $nested ) ) }; $@ };
        like( $error->message, qr/relation depots has a field company_id and does not declare its tenant.*Declare the tenant_field of the relation.*declare the field that is the tenant, or leave company_id out/,
            'the message names the relation, the field and the fixes' );
        is_deeply( $error->details, { domain => 'customers', tenant_field => 'company_id', association => 'depots' }, 'and so do its details' );
        my $refused = sub {
            my ( $engine, $domain ) = @_;
            eval { $engine->compile( $nest{with_cte}->( $engine->query, $domain, $select->( $Q->new, 'customer_id', 'id' ) ) ) };
            return ref($@) ? $@->message : $@;
        };
        my $replaces = qr/with_required_predicate.*, which replaces its present predicate: pass all\(/;
        for my $name (qw(depots shipments)) {
            my $advice = qr/domain $name .*with_required_predicate/;
            my $bare   = $refused->( $customers, domain($name) );
            like( $bare, $advice, "the message for $name says how to limit it" );
            unlike( $bare, $replaces, 'with nothing to replace' );
            like( $refused->( $customers, domain( $name, $E->gt( 'id', 1 ) ) ), $replaces, 'and what that replaces, if anything' );
        }
        {
            local $declare{depots} = 'company_id';
            is( $rows->( $customers, sub { $nest{with_cte}->( $_[0], domain('notes'), $nested ) } ), '1,1 2,NULL', 'declared, it is limited' );
        }
        {
            local $declare{depots} = 'customer_id';
            is( $rows->( $customers, sub { $nest{with_cte}->( $_[0], domain('notes'), $nested ) } ), '1,NULL 2,NULL', 'another field declared, it is limited on that' );
        }
        {
            local $fields{depots} = [qw(id customer_id)];
            is( $rows->( $customers, sub { $nest{with_cte}->( $_[0], domain('notes'), $nested ) } ), '1,1 1,2 2,NULL', 'left out, it is read as a shared table' );
        }

        # RIGHT and FULL joins keep rows that the predicate does not hold back.
        for my $type ( $kind eq 'postgresql' ? qw(right full left inner) : qw(left inner) ) {
            my $kept = sub { return $type =~ /right|full/ ? 'missing_tenant_scope' : $_[0] };
            my %joins = ( joins => { shipments => { type => $type } } );
            my $read  = sub {
                my ( $predicate, @scope ) = @_;
                my $engine = Selecto::Engine->new( adapter => $adapter, domain => domain( 'customers', $predicate, %joins ), @scope );
                return $rows->( $engine, sub { $_[0]->select( 'id', 'shipments.total' ) } );
            };
            my $seen = '1,10 1,20 2,30';
            my $or   = $E->any( $seven, $E->eq( 'id', 3 ) );
            my $own  = $E->lt( 'id', 3 );
            my $none = $type eq 'left' ? "$seen 3,NULL" : $seen;
            is( $read->($or), $kept->($none), "$type join under an OR with another column" );
            is( $read->( $E->all( $E->in( 'company_id', [ 7, 8 ] ), $or ) ), $kept->($none), "$type join under that beside a list" );
            is( $read->($own), $kept->($type eq 'left' || $type eq 'inner' ? $seen : ''), "$type join under a predicate that names no tenant" );
            for my $limit ( $or, $own ) {
                is( $read->( $limit, scope => { tenant => 7 } ), $seen, "$type join, with the engine's tenant" );
                is( $read->( $E->all( $limit, $seven ) ), $seen, "$type join, with the tenant beside the condition" );
            }
        }

        # Under a site, the writes.scope.tenant field of customers.
        {
            local $declare{shipments};    # a two-column root has no relation on a third
            my $scope = sub { return ( writes => { operations => { update => { enabled => 1 } }, fields => {}, scope => { tenant => { field => $_[0] } } } ) };
            local $fields{customers} = [qw(id company_id site_id)];
            $dbh->do('ALTER TABLE tsn_customers ADD COLUMN site_id INTEGER');
            $dbh->do('UPDATE tsn_customers SET site_id = 5');
            my $both   = $E->all( $seven, $E->eq( 'site_id', 5 ) );
            my $two    = Selecto::Engine->new( adapter => $adapter, domain => domain( 'customers', $both, $scope->('site_id') ) );
            my $values = $select->( $Q->new, 'customer_id', 'id' );
            my $reach  = $select->( $Q->new, 'customer_id', 'sites.id' );
            my $of     = sub { my ( $domain, $query ) = @_; return $rows->( $two, sub { $nest{with_cte}->( $_[0], $domain, $query ) } ) };
            local $declare{sites};
            local $fields{sites} = [qw(id customer_id site_id)];
            is( $of->( domain('sites'), $values ), 'missing_tenant_scope', 'an undeclared site of a nested domain' );
            is( $of->( domain('notes'), $reach ), 'missing_tenant_scope', 'and of a relation' );
            my $message = $refused->( $two, domain('sites') );
            like( $message, qr/Leave site_id out, or declare it as writes\.scope\.tenant of the domain/, 'the message says to leave it out or declare the site' );
            like( $message, qr/beside its tenant_field/, 'and not as the tenant_field' );
            {
                local $declare{sites} = 'company_id';
                local $fields{sites}  = [qw(id customer_id company_id site_id)];
                is( $of->( domain( 'sites', $both, $scope->('site_id') ), $values ), '1,1 2,NULL', 'declared so, it is limited' );
            }
            local $fields{sites} = [qw(id customer_id)];
            is( $of->( domain('sites'), $values ), '1,1 1,2 1,3 2,NULL', 'left out, the domain is read' );
            is( $of->( domain('notes'), $reach ), '1,1 1,2 1,3 2,NULL', 'and the relation' );
        }

        $dbh->do("DROP TABLE tsn_$_") for sort keys %fields;
        $dbh->disconnect;
    };
}
done_testing;
