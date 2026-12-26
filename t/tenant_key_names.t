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

# Organisations are their own tenants: the tenant_field of "orgs" is its id. The
# id of every other table says nothing about the tenant, so it is never limited
# like one, and a nested query needs no limit on it. Nor does a field of that
# name in a table that declares its tenant.

my $E = 'Selecto::Expression';
my $Q = 'Selecto::Query';
my @backends;
push @backends, [ sqlite => 'dbi:SQLite:dbname=:memory:', '', '' ] if eval { require DBD::SQLite; 1 };
push @backends, [ duckdb => 'dbi:DuckDB:dbname=:memory:', '', '' ] if eval { require DBD::DuckDB; 1 };
for my $server ( [ postgresql => 'POSTGRES', 'DBD::Pg' ], [ mysql => 'MYSQL', 'DBD::MariaDB' ], [ mariadb => 'MARIADB', 'DBD::MariaDB' ] ) {
    my ( $kind, $name, $driver ) = @$server;
    my $url = $ENV{"SELECTO_PERL_TEST_${name}_URL"} or next;
    push @backends, [ $kind => Selecto::Certification::_connection_parts( $url, $kind ) ]
      if eval "require $driver; require Selecto::Certification; 1";
}
plan skip_all => 'no database driver is installed' unless @backends;

my %fields = (
    orgs  => [qw(id parent_id)],
    bills => [qw(id org_id total)],
    parts => [qw(org_id id total)],    # numbered within each organisation
    notes => [qw(id bill_id)],
    ranks => [qw(id org_id)],
    seals => [qw(code id org_id)],     # its id is not its key
);
my %key     = ( parts => [qw(org_id id)], seals => 'code' );
my %tenant  = ( orgs => 'id', bills => 'org_id', parts => 'org_id', seals => 'org_id' );
my %reaches = (
    orgs  => { bills => [qw(bills id org_id)] },
    notes => { bill  => [qw(bills bill_id id)] },
    ranks => { bills => [qw(bills org_id org_id)], org => [qw(orgs org_id id)], seals => [qw(seals org_id org_id)] },
);

sub relation {
    my ( $name, $tenant ) = @_;
    return {
        source_table => "tkn_$name", primary_key => $key{$name} // 'id', fields => $fields{$name},
        columns      => { map { ( $_ => { type => 'integer' } ) } @{ $fields{$name} } },
        associations => { map { my ( $to, $owner, $related ) = @{ $reaches{$name}{$_} };
                ( $_ => { queryable => $to, owner_key => $owner, related_key => $related } ) } keys %{ $reaches{$name} // {} } },
        ( $tenant ? ( tenant_field => $tenant ) : () ),
    };
}

sub domain {
    my ( $name, @limits ) = @_;
    my %total  = ( select => [ 'org_id', { as => 's', aggregate => 'sum', field => 'total' } ], group_by => ['org_id'] );

    # The notes and ranks have no tenant field and lead to tables that have one.
    my $domain = RefusedOnLoad::any( {
        schema_version => 1, name => $name, source => relation( $name, $tenant{$name} ),
        schemas => { map { ( $_ => relation( $_, $tenant{$_} ) ) } keys %fields },
        joins   => { map { ( $_ => { type => 'left' } ) } keys %{ $reaches{$name} // {} } },
        $name eq 'orgs'
        ? ( query_members => { ctes => { totals => { source => 'bills', query => \%total,
                        join => { owner_key => 'id', related_key => 'org_id', type => 'left' } } },
                subqueries => { sums => { source => 'bills', query => \%total, on => [ { left => 'id', right => 'org_id' } ] } } } )
        : ()
    } );
    return @limits ? $domain->with_required_predicate( @limits > 1 ? $E->all(@limits) : $limits[0] ) : $domain;
}

my $seven = $E->eq( 'org_id', 7 );
my $sums  = $Q->new->select( $E->field('org_id')->as('k'), $E->sum('total')->as('v') )->group_by('org_id');
my $two   = sub { my ( $key, $value ) = @_; $Q->new->select( $E->field($key)->as('k'), ( ref($value) ? $value : $E->field($value) )->as('v') ) };
my $join  = { owner_key => 'id', related_key => 'k', type => 'left' };
my %nest  = (
    with_cte      => sub { $_[0]->with_cte( 't', @_[ 1, 2 ], columns => [qw(k v)], join => $join )->select( 'id', 't.v' ) },
    subquery_join => sub { $_[0]->subquery_join( 't', @_[ 1, 2 ], columns => [qw(k v)], on => [ { left => 'id', right => 'k' } ], type => 'left' )->select( 'id', 't.v' ) },
);

# The same without the tenant_field of orgs, whose id is then not told from others.
sub untold { local $tenant{orgs}; return domain(@_) }

# [label, nested domain, its query, rows or the error]. The answers are those of
# 0.5, but for the refusals.
my @cases = (
    [ 'bills of the tenant',           domain( 'bills', $seven ), $sums, '7,30' ],
    [ 'one bill of the tenant',        domain( 'bills', $seven, $E->eq( 'id', 1 ) ), $sums, '7,10' ],
    [ 'parts, numbered by tenant',     domain( 'parts', $seven ), $sums, '7,3' ],
    [ 'bills of no tenant',            domain('bills'), $sums, 'missing_tenant_scope' ],
    [ 'bills of another',              domain( 'bills', $E->eq( 'org_id', 8 ) ), $sums, 'mixed_tenant_scopes' ],
    [ 'a shared table by its id',      domain('notes'), $two->(qw(id bill_id)), '7,7' ],
    [ 'the same table, unlimited',     domain('orgs'), $two->(qw(parent_id id)), 'missing_tenant_scope' ],
    [ 'the same table, limited',       domain( 'orgs', $E->eq( 'id', 7 ) ), $two->(qw(id id)), '7,7' ],
    [ 'an id that is not the key',     domain( 'seals', $seven ), $two->(qw(org_id code)), '7,1 7,2' ],
    [ 'a relation by a join',          domain('notes'), $two->(qw(bill.org_id bill.total)), '7,10' ],
    [ 'and one of many',               domain('ranks'), $two->(qw(org_id bills.total)), '7,10 7,20' ],
    [ 'the limited table itself',      domain('ranks'), $two->(qw(org_id org.id)), '7,7' ],
    [ 'the same table, undeclared',    untold('orgs'), $two->(qw(parent_id id)), 'missing_tenant_scope' ],
    [ 'a relation to it, undeclared',  untold('ranks'), $two->(qw(org_id org.id)), 'missing_tenant_scope' ],
    [ 'a relation with another key',   domain('ranks'), $two->(qw(org_id seals.code)), '7,1 7,2' ],
    [ 'a relation by exists',          domain('ranks'), $two->(qw(org_id id))->where( $E->exists('bills') ), '7,1' ],
    [ "and not another tenant's",      domain('notes'), $two->(qw(id id))->where( $E->exists('bill') ), '7,NULL' ],
    [ 'a count',                       domain('ranks'), $two->( 'org_id', $E->related_count( 'bills', 'id' ) ), '7,2' ],
    [ 'a sum',                         domain('ranks'), $two->( 'org_id', $E->related_sum( 'bills', 'total' ) ), '7,30' ],
    [ 'a retarget',                    domain('ranks'), $Q->new->retarget('bills')->select( $E->field('org_id')->as('k'), $E->field('total')->as('v') ), '7,10 7,20' ],
);

sub number {
    my ($value) = @_;
    return !defined($value) ? 'NULL' : $value + 0 unless ref $value;
    return '[' . join( ' ', map { number( ref($_) ? $_->{id} : $_ ) } @$value ) . ']';
}

for my $backend (@backends) {
    my ( $kind, @connection ) = @$backend;
    subtest $kind => sub {
        my $dbh = DBI->connect( @connection[ 0 .. 2 ], { RaiseError => 1, PrintError => 0, PrintWarn => 0, AutoCommit => 1 } );
        $dbh->do("DROP TABLE IF EXISTS tkn_$_") for sort keys %fields;
        $dbh->do( "CREATE TABLE tkn_$_ (" . join( ', ', map { "$_ INTEGER" } @{ $fields{$_} } ) . ')' ) for sort keys %fields;
        $dbh->do("INSERT INTO tkn_$_")
          for 'orgs VALUES (7, NULL), (8, 7)', 'bills VALUES (1, 7, 10), (2, 7, 20), (3, 8, 1000), (7, 8, 5000)',
          'parts VALUES (7, 1, 1), (7, 2, 2), (8, 7, 500)', 'notes VALUES (1, 1), (2, 3), (7, 7)',
          'ranks VALUES (1, 7), (7, 8)', 'seals VALUES (1, 7, 7), (2, 5, 7)';
        my $adapter = Selecto->adapter( $kind => ( dbh => $dbh ) );
        my %engine  = (
            'a predicate' => Selecto::Engine->new( adapter => $adapter, domain => domain( 'orgs', $E->eq( 'id', 7 ) ) ),
            'an engine'   => Selecto::Engine->new( adapter => $adapter, domain => domain('orgs'), scope => { tenant => 7 } ),
        );
        for my $limited ( sort keys %engine ) {
            my $engine = $engine{$limited};
            my $is     = sub {
                my ( $label, $build, $want, $on ) = ( @_, $engine );
                my $got = eval {
                    join ' ', sort map { join ',', map { number($_) } @$_ } @{ $on->all( $build->( $on->query ) )->{rows} };
                } // ( ref($@) ? $@->code : $@ );
                is( $got, $want, "under $limited: $label" );
            };
            for my $case (@cases) {
                my ( $label, $domain, $query, $want ) = @$case;
                for my $how ( sort keys %nest ) {
                    $is->( "$label, $how", sub { $nest{$how}->( $_[0], $domain, $query ) }, $want );
                }
            }
            my $bills = $Q->new->select('id');
            $is->( 'a set operand', sub { $_[0]->select('id')->union( domain( 'bills', $seven ), $bills ) }, '1 2 7' );
            $is->( 'a set operand before it', sub { $_[0]->select('id')->union( domain( 'orgs', $E->eq( 'id', 7 ) ), $bills ) }, '1 2 7',
                Selecto::Engine->new( adapter => $adapter, domain => domain( 'bills', $seven ) ) );
            $is->( 'a set operand of no tenant', sub { $_[0]->select('id')->union( domain('bills'), $bills ) }, 'missing_tenant_scope' );
            $is->( 'a lateral join', sub {
                    $_[0]->lateral_join( 't', domain( 'bills', $seven ), $Q->new->select('total'), columns => ['v'], correlations => { org_id => 'id' } )->select( 'id', 't.v' ) },
                '7,10 7,20' ) if $adapter->supports('lateral_join');
            $is->( 'compare_any', sub { $_[0]->select('id')->where( $E->compare_any( 'eq', 'id', domain( 'bills', $seven ), $Q->new->select('org_id') ) ) }, '7' )
              if $adapter->supports('quantified_comparison');
            $is->( "a declared $_->[0]", sub { $_[0]->with_member( $_->[1] )->select( 'id', "$_->[1].s" ) }, '7,30' )
              for [ CTE => 'totals' ], [ subquery => 'sums' ];
            $is->( 'its own join',     sub { $_[0]->select( 'id', 'bills.total' ) }, '7,10 7,20' );
            $is->( 'its own count',    sub { $_[0]->select( 'id', $E->related_count( 'bills', 'id' )->as('n') ) }, '7,2' );
            $is->( 'its own retarget', sub { $_[0]->retarget('bills')->select('total') }, '10 20' );
            $is->( 'a table that does not tell what its org_id is, beside bills', sub {
                    $_[0]->retarget('bills')->with_cte( 't', domain('ranks'), $two->(qw(org_id bills.id)), columns => [qw(k v)],
                        join => { %$join, owner_key => 'org_id' } )->select( 'id', 't.v' ) }, 'missing_tenant_scope' );
            for my $list ( $adapter->supports('related_collections') ? () : (),  [ values => 'id' ], [ collection => ['id'] ] ) {
                my ( $method, $field ) = ( "related_$list->[0]", $list->[1] );
                my $read = $E->$method( 'bills', $field, order_by => [ [ 'id', 'asc' ] ] )->as('v');
                next if $kind eq 'duckdb';    # it has no related lists
                $is->( "its own $method", sub { $_[0]->select( 'id', $read ) }, '7,[1 2]' );
                $is->( "$method of a shared table", sub { $_[0]->select( 'org_id', $read )->where( $E->eq( 'id', 1 ) ) }, '7,[1 2]',
                    Selecto::Engine->new( adapter => $adapter, domain => domain('ranks'), scope => { tenant => 7 } ) );
            }
        }
        $dbh->do("DROP TABLE tkn_$_") for sort keys %fields;
        $dbh->disconnect;
    };
}
done_testing;
