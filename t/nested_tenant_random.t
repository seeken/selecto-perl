use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Domain;
use Selecto::Engine;
use Selecto::Expression;
use Selecto::NestedRows;
use Selecto::Query;

# Random queries of tenant 7 over shared and tenant-scoped Domain v3 tables, with
# retargets, sources and set operands nested up to two levels and limited (or not)
# in every way. Each is refused, or reads what it does after every row of another
# tenant is deleted, and what the query without its limits then reads: none too
# many, none too few.

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

my $E    = 'Selecto::Expression';
my $runs = $ENV{SELECTO_NESTED_TENANT_RUNS} // 300;
my $seed = $ENV{SELECTO_NESTED_TENANT_SEED} // 1;

my $state = $seed;
sub below  { my ($limit) = @_; $state = ( $state * 1103515245 + 12345 ) % 2**31; return int( $state / 65536 ) % $limit }
sub pick   { return $_[ below( scalar @_ ) ] }
sub chance { return below(100) < $_[0] }

my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
$dbh->do($_)
  for 'CREATE TABLE customers (id INTEGER PRIMARY KEY, v INTEGER, region_id INTEGER, tenant_id INTEGER)',
  'CREATE TABLE orders (id INTEGER PRIMARY KEY, v INTEGER, customer_id INTEGER, region_id INTEGER, tenant_id INTEGER)',
  'CREATE TABLE regions (id INTEGER PRIMARY KEY, v INTEGER)',
  'INSERT INTO customers VALUES (1, 1, 1, 7), (2, 2, 2, 7), (501, 501, 1, 8), (502, 502, 2, 8), (503, 503, 1, NULL)',
  'INSERT INTO orders VALUES (1, 11, 1, 1, 7), (2, 12, 1, 2, 7), (3, 13, 2, 1, 7), (601, 601, 501, 1, 8),'
  . ' (602, 602, 1, 1, 8), (603, 603, 2, 2, 8), (604, 604, 1, 2, NULL), (605, 605, 3, 1, 8)',
  'INSERT INTO regions VALUES (1, 21), (2, 22)',

  'CREATE TABLE orgs (id INTEGER PRIMARY KEY, v INTEGER, zone_id INTEGER)',
  'CREATE TABLE bills (id INTEGER PRIMARY KEY, v INTEGER, zone_id INTEGER, org_id INTEGER)',
  'CREATE TABLE zones (id INTEGER PRIMARY KEY, v INTEGER)',
  'INSERT INTO orgs VALUES (7, 7, 7), (8, 8, 8), (9, 9, 7)',
  'INSERT INTO bills VALUES (1, 11, 7, 7), (2, 12, 8, 7), (7, 17, 7, 8), (8, 18, 8, 7), (9, 19, 8, 8), (10, 20, 7, NULL)',
  'INSERT INTO zones VALUES (1, 21), (7, 27), (8, 28)',

  'CREATE TABLE firms (id INTEGER PRIMARY KEY, v INTEGER, area_id INTEGER, company_id INTEGER)',
  'CREATE TABLE parcels (id INTEGER PRIMARY KEY, v INTEGER, area_id INTEGER, firm_id INTEGER, owner_id INTEGER, company_id INTEGER)',
  'CREATE TABLE areas (id INTEGER PRIMARY KEY, v INTEGER)',
  'INSERT INTO firms VALUES (1, 1, 1, 7), (2, 2, 2, 7), (3, 3, 1, 8), (4, 4, 2, NULL)',
  'INSERT INTO parcels VALUES (1, 11, 1, 1, 7, 30), (2, 12, 2, 1, 7, 7), (3, 13, 1, 2, 7, NULL), (4, 14, 1, 1, 8, 7), (5, 15, 2, 3, 8, 8), (6, 16, 2, 2, NULL, 7)',
  'INSERT INTO areas VALUES (1, 21), (2, 22)',

  'CREATE TABLE guilds (uid INTEGER PRIMARY KEY, id INTEGER, v INTEGER, ward_id INTEGER)',
  'CREATE TABLE dues (id INTEGER PRIMARY KEY, v INTEGER, ward_id INTEGER, org_id INTEGER)',
  'CREATE TABLE wards (id INTEGER PRIMARY KEY, v INTEGER)',
  'INSERT INTO guilds VALUES (1, 7, 7, 7), (2, 8, 8, 8), (7, 9, 9, 7)',
  'INSERT INTO dues VALUES (1, 11, 7, 7), (2, 12, 8, 7), (7, 17, 7, 8), (8, 18, 8, 7), (9, 19, 8, 8), (10, 20, 7, NULL)',
  'INSERT INTO wards VALUES (1, 21), (7, 27), (8, 28)';

# Valid Domain v3 associations (tenant -> tenant, tenant -> shared; shared tables have no back-links to tenant tables).
my %links = (
    customer => { orders   => [qw(order id customer_id many)],    region => [qw(region region_id id one)] },
    order    => { customer => [qw(customer customer_id id one)],  region => [qw(region region_id id one)] },
    region   => {},
    org      => { bills  => [qw(bill id org_id many)], zone => [qw(zone zone_id id one)] },
    bill     => { org    => [qw(org org_id id one)],   zone => [qw(zone zone_id id one)] },
    zone     => {},
    firm     => { parcels => [qw(parcel id firm_id many)], area => [qw(area area_id id one)] },
    parcel   => { firm    => [qw(firm firm_id id one)],    area => [qw(area area_id id one)] },
    area     => {},
    guild    => { dues  => [qw(due id org_id many)], ward => [qw(ward ward_id id one)] },
    due      => { guild => [qw(guild org_id id one)], ward => [qw(ward ward_id id one)] },
    ward     => {},
);
my %fields = (
    customer => [qw(id v region_id tenant_id)], order  => [qw(id v customer_id region_id tenant_id)], region => [qw(id v)],
    org      => [qw(id v zone_id)],             bill   => [qw(id v zone_id org_id)],                  zone   => [qw(id v)],
    firm     => [qw(id v area_id company_id)],  parcel => [qw(id v area_id firm_id owner_id company_id)], area => [qw(id v)],
    guild    => [qw(uid id v ward_id)],         due    => [qw(id v ward_id org_id)],                  ward   => [qw(id v)],
);
our %tenant = (
    customer => 'tenant_id', order => 'tenant_id',
    org      => 'id',        bill  => 'org_id',
    firm     => 'company_id', parcel => 'owner_id',
    guild    => 'id',        due   => 'org_id',
);

sub relation {
    my ( $kind, %options ) = @_;
    my $assocs = {
        map {
            my ( $to, $owner, $related, $card ) = @{ $links{$kind}{$_} };
            ( $_ => { to => $to, on => { $owner => $related }, join => 'left', cardinality => $card } );
        } keys %{ $links{$kind} },
    };
    return {
        source_table => "${kind}s",
        primary_key  => $fields{$kind}[0],
        field_order  => $fields{$kind},
        columns      => { map { ( $_ => { type => 'integer' } ) } @{ $fields{$kind} } },
        ( %$assocs ? ( associations => $assocs ) : () ),
        rows => ( $tenant{$kind} ? { tenant => $tenant{$kind} } : 'shared' ),
        %options,
    };
}

sub domain {
    my ( $name, $kind, %options ) = @_;
    return Selecto::Domain->parse( {
        schema_version => 3,
        name           => $name,
        source         => relation( $kind, %options ),
        schemas        => { map { ( $_ => relation($_) ) } keys %links },
    } );
}

my %kind = (
    customers => 'customer', orders => 'order', regions => 'region',
    orgs      => 'org',      bills  => 'bill',  zones   => 'zone',
    firms     => 'firm',     parcels => 'parcel', areas => 'area',
    guilds    => 'guild',    dues   => 'due',   wards   => 'ward',
);
my %domain  = map { ( $_ => domain( $_, $kind{$_} ) ) } keys %kind;

# The same tables with no word about tenants, for the queries without limits: they run
# when the rows of all others are gone.
my %plain = do {
    local %tenant;
    map { ( $_ => domain( $_, $kind{$_} ) ) } keys %kind;
};
my $adapter = Selecto->adapter( sqlite => ( dbh => $dbh ) );
my %limit   = (
    eq      => sub { $E->eq( $_[0], 7 ) },
    in      => sub { $E->in( $_[0], [7] ) },
    between => sub { $E->between( $_[0], 7, 7 ) },
    spelled => sub { $E->eq( $_[0], '07' ) },
    more    => sub { $E->all( $E->eq( $_[0], 7 ), $E->not_null('v') ) },
    either  => sub { $E->any( $E->eq( $_[0], 7 ), $E->eq( $_[0], 7 ) ) },
    wide    => sub { $E->in( $_[0], [ 7, 8 ] ) },
    open    => sub { $E->any( $E->eq( $_[0], 7 ), $E->gt( 'v', 0 ) ) },
);
$limit{settled} = sub { $E->all( ( map { $limit{$_}->( $_[0] ) } qw(wide open) ), $E->in( $_[0], [ 9, 7 ] ), $E->not_null( $_[0] ) ) };

sub limited {
    my ( $name, $how ) = @_;
    my $domain = $domain{$name};
    my $column = $tenant{ $kind{$name} };
    my $on     = sub { return Selecto::Engine->new( domain => $_[0], adapter => $adapter, @_[ 1 .. $#_ ] ) };
    return $domain if $how eq 'none';
    return ( $domain, $on->( $domain, scope => { tenant => 7 } ) ) if $how eq 'engine';
    return ( $domain, $on->($domain)->require_tenant_filter( $column => 7 ) ) if $how eq 'filter';
    return ( $domain, $on->($domain)->with_read_context( { tenant_id => 7, tenant_field => $column } )->apply_tenant_scope ) if $how eq 'context';
    my $bound = $how =~ s/ and engine//;
    return $domain if !$column && !$bound;
    my $limited = $column ? $domain->with_required_predicate( $limit{$how}->($column) ) : $domain;
    return ( $limited, $bound ? $on->( $limited, scope => { tenant => 7 } ) : () );
}

sub path {
    my ( $kind, $depth ) = @_;
    my @k = sort keys %{ $links{$kind} };
    return '' if !$depth || !@k || chance(45);
    my $link = pick(@k);
    return "$link." . path( $links{$kind}{$link}[0], $depth - 1 );
}

my $bare;

sub build {
    my ( $depth, $around, @names ) = @_;
    my $outermost = !defined $around;
    my $name      = pick(@names);
    my $how       = $outermost
      ? pick( qw(engine engine eq in between more either settled filter context), 'wide and engine', 'open and engine' )
      : pick( qw(eq eq eq in spelled engine engine none wide more settled open), 'wide and engine', 'open and engine' );
    my $column = $tenant{ $kind{$name} };
    $how = 'engine' if $outermost && !$column;
    my ( $domain, $engine ) = $bare ? $plain{$name} : limited( $name, $how );
    $engine //= Selecto::Engine->new( domain => $domain, adapter => $adapter ) if $outermost;
    my $query = $engine ? $engine->query : Selecto::Query->new;
    my $kind  = $kind{$name};
    my $text  = "$name limited by $how";

    if ( chance(35) && keys %{ $links{$kind} } ) {
        my @path;
        for ( 1 .. pick( 1, 1, 2 ) ) {
            my @k = sort keys %{ $links{$kind} };
            last unless @k;
            push @path, pick(@k);
            $kind = $links{$kind}{ $path[-1] }[0];
        }
        if (@path) {
            my $p = join '.', @path;
            $query = $query->retarget($p);
            $text .= ", retarget $p";
        }
    }
    my $value = path( $kind, 2 ) . 'v';
    if ( $depth && chance(75) ) {
        my ( $source, $child, $described ) = build( $depth - 1, 1, @names );
        my $key = pick(qw(k v));
        $query = chance(50)
          ? $query->with_cte( 't', $source, $child, columns => [qw(k v)], join => { owner_key => 'id', related_key => $key, type => 'left' } )
          : $query->subquery_join( 't', $source, $child, columns => [qw(k v)], on => [ { left => 'id', right => $key } ], type => 'left' );
        $value = 't.v' if chance(80);
        $text .= " joins ($described)";
    }
    my @k    = sort keys %{ $links{$kind} };
    my $link = @k ? pick(@k) : undef;
    if ( defined($link) && chance(20) ) {
        $query = $query->where( $E->exists($link) );
        $text .= " with $link";
    }
    my $read = $E->field($value);
    if ( defined($link) && $link =~ /s\z/ && chance(25) ) {
        $read  = $E->related_count( $link, 'id' );
        $value = "the count of $link";
    }
    $query = $query->select( $E->field('id')->as('k'), $read->as('v') );
    $text .= " selects $value";
    if ( $depth && chance(30) ) {
        my ( $source, $child, $described ) = build( $depth - 1, 1, @names );
        $query = $query->union_all( $source, $child );
        $text .= " union ($described)";
    }
    return ( $domain, $query, $text, $engine );
}

sub rows {
    my ( $engine, $query ) = @_;
    return join '|', sort map { join ',', map { $_ // 'NULL' } @$_ } @{ $engine->all($query)->{rows} };
}

my ( $ran, %refused, @leaks, @wrong, @surprises );
for my $world (
    [ 'tenant_id',       [qw(customers customers orders regions)], { customers => 'tenant_id', orders => 'tenant_id' } ],
    [ 'id',              [qw(orgs orgs bills zones)],              { orgs => 'id', bills => 'org_id' } ],
    [ 'company_id',      [qw(firms firms parcels areas areas)],    { firms => 'company_id', parcels => 'owner_id' } ],
    [ 'id, not the key', [qw(guilds guilds dues wards)],           { guilds => 'id', dues => 'org_id' } ],
  )
{
    my ( $label, $names, $columns ) = @$world;
    $state = $seed;
    ( $ran, %refused, @leaks, @wrong, @surprises ) = (0);
    for my $run ( 1 .. $runs ) {
        my $text  = '';
        my $start = $state;
        my ( $query, $engine );
        my $rows = eval {
            ( undef, $query, $text, $engine ) = build( 2, undef, @$names );
            rows( $engine, $query );
        };
        if ( !defined $rows ) {
            my $error = $@;
            my $code  = ref($error) ? $error->code : "$error";
            $code =~ /\A(?:missing_tenant_scope|mixed_tenant_scopes)\z/ || "$error" =~ /exceeds its resource limit/ ? $refused{$code}++ : push @surprises, "$run: $text: $code";
            next;
        }
        $ran++;
        $dbh->begin_work;
        $dbh->do("DELETE FROM $_ WHERE $columns->{$_} IS NULL OR $columns->{$_} <> 7") for sort keys %$columns;
        push @leaks, "$run: $text" if rows( $engine, $query ) ne $rows;
        my $next = $state;
        ( $state, $bare ) = ( $start, 1 );
        no warnings 'redefine';
        local *Selecto::NestedRows::hold = sub { return };
        ( undef, $query, undef, $engine ) = build( 2, undef, @$names );
        my $all = rows( $engine, $query );
        push @wrong, "$run: $text: $rows, not $all" if $all ne $rows;
        ( $state, $bare ) = ( $next, 0 );
        $dbh->rollback;
    }
    is_deeply( \@leaks,     [], "tenant $label: no query of $runs (seed $seed) reads another tenant" );
    is_deeply( \@wrong,     [], "tenant $label: none misses a row of its own" );
    is_deeply( \@surprises, [], "tenant $label: and a refusal is about the tenant" );
    cmp_ok( $ran, '>', $runs / 3, "tenant $label: many of them run" );
    cmp_ok( $refused{missing_tenant_scope} // 0, '>', 0, "tenant $label: some name no tenant" );
    cmp_ok( $refused{mixed_tenant_scopes} // 0,  '>', 0, "tenant $label: some name another" );
}

# Multi-scope Domain v3 tables (`rows => { tenant => ..., site => ... }`).
$state = $seed;
$dbh->do($_)
  for 'CREATE TABLE places (id INTEGER PRIMARY KEY, v INTEGER)',
  'CREATE TABLE accounts (id INTEGER PRIMARY KEY, v INTEGER, place_id INTEGER, tenant INTEGER, site INTEGER)',
  'CREATE TABLE branches (id INTEGER PRIMARY KEY, v INTEGER, place_id INTEGER, org INTEGER, loc INTEGER)',
  'CREATE TABLE notes (id INTEGER PRIMARY KEY, v INTEGER, account_id INTEGER, place_id INTEGER, tenant INTEGER)',
  'CREATE TABLE machines (id INTEGER PRIMARY KEY, v INTEGER, place_id INTEGER, site INTEGER)',
  'INSERT INTO places VALUES (1, 1), (2, 2)';
my $id = 0;
for my $pair ( [ 7, 5 ], [ 7, 6 ], [ 8, 5 ], [ 8, 6 ], [ 5, 7 ], [ 7, undef ], [ undef, 5 ] ) {
    for my $place ( 1, 2 ) {
        $id++;
        $dbh->do( 'INSERT INTO accounts VALUES (?, ?, ?, ?, ?)', undef, $id, 100 + $id, $place, @$pair );
        $dbh->do( 'INSERT INTO branches VALUES (?, ?, ?, ?, ?)', undef, $id, 200 + $id, $place, @$pair );
        $dbh->do( 'INSERT INTO notes VALUES (?, ?, ?, ?, ?)',    undef, $id, 300 + $id, $id, $place, $pair->[0] );
        $dbh->do( 'INSERT INTO machines VALUES (?, ?, ?, ?)',    undef, $id, 400 + $id, $place, $pair->[1] );
    }
}
my %columns = (
    accounts => [qw(id v place_id tenant site)],
    branches => [qw(id v place_id org loc)],
    notes    => [qw(id v account_id place_id tenant)],
    machines => [qw(id v place_id site)],
    places   => [qw(id v)],
);
my %reaches = (
    accounts => { place => [qw(places place_id id one)], notes => [qw(notes id account_id many)] },
    branches => { place => [qw(places place_id id one)] },
    notes    => { account => [qw(accounts account_id id one)], place => [qw(places place_id id one)] },
    machines => { place => [qw(places place_id id one)] },
    places   => {},
);
my %rows_of = (
    accounts => { tenant => 'tenant', site => 'site' },
    branches => { tenant => 'org',    site => 'loc' },
    notes    => { tenant => 'tenant' },
    machines => { tenant => 'site' },
    places   => 'shared',
);

sub table {
    my ( $name, $rows ) = @_;
    my $assocs = {
        map {
            my ( $to, $owner, $related, $card ) = @{ $reaches{$name}{$_} };
            ( $_ => { to => $to, on => { $owner => $related }, join => 'left', cardinality => $card } );
        } keys %{ $reaches{$name} },
    };
    return {
        source_table => $name,
        primary_key  => 'id',
        field_order  => $columns{$name},
        columns      => { map { ( $_ => { type => 'integer' } ) } @{ $columns{$name} } },
        ( %$assocs ? ( associations => $assocs ) : () ),
        rows => $rows // $rows_of{$name},
    };
}

my @tenant_cols = ( [ 'tenant', 7, 8 ], [ 'site', 5, 6 ] );
my %declared = (
    accounts  => [ 'accounts', { tenant => 'tenant', site => 'site' }, @tenant_cols ],
    by_tenant => [ 'accounts', { tenant => 'tenant' }, $tenant_cols[0] ],
    branches  => [ 'branches', { tenant => 'org', site => 'loc' }, [ 'org', 7, 8 ], [ 'loc', 5, 6 ] ],
    by_org    => [ 'branches', { tenant => 'org' }, [ 'org', 7, 8 ] ],
    notes     => [ 'notes',    { tenant => 'tenant' }, $tenant_cols[0] ],
    machines  => [ 'machines', { tenant => 'site' },   $tenant_cols[1] ],
    places    => [ 'places',   'shared' ],
);
my %two = map {
    my ( $name, $rows ) = @{ $declared{$_} };
    my %schemas = map { ( $_ => table($_) ) } keys %columns;
    $schemas{$name} = table( $name, $rows );
    ( $_ => Selecto::Domain->parse( {
        schema_version => 3,
        name           => $_,
        source         => table( $name, $rows ),
        schemas        => \%schemas,
    } ) );
} keys %declared;

my %condition = (
    eq     => [ sub { $E->eq( $_[0], $_[1] ) },                                  sub { $_[0] == $_[1] } ],
    list   => [ sub { $E->in( $_[0], [ $_[1], $_[2] ] ) },                       sub { $_[0] == $_[1] || $_[0] == $_[2] } ],
    ne     => [ sub { $E->ne( $_[0], $_[2] ) },                                  sub { $_[0] != $_[2] } ],
    not    => [ sub { $E->not( $E->eq( $_[0], $_[2] ) ) },                       sub { $_[0] != $_[2] } ],
    gt     => [ sub { $E->gt( $_[0], $_[1] - 1 ) },                              sub { $_[0] >= $_[1] } ],
    range  => [ sub { $E->between( $_[0], $_[1], $_[1] ) },                      sub { $_[0] == $_[1] } ],
    null   => [ sub { $E->any( $E->eq( $_[0], $_[1] ), $E->is_null( $_[0] ) ) }, sub { $_[0] == $_[1] }, 1 ],
    either => [ sub { $E->any( $E->eq( $_[0], $_[1] ), $E->eq( $_[0], $_[2] ) ) }, sub { $_[0] == $_[1] || $_[0] == $_[2] } ],
    some   => [ sub { $E->not_null( $_[0] ) },                                   sub { 1 } ],
    open   => [ sub { $E->any( $E->eq( $_[0], $_[1] ), $E->gt( 'v', 0 ) ) },     sub { 1 }, 1 ],
);

sub random_domain {
    my ( $name, $often, @lists ) = @_;
    my ( undef, undef, @limited ) = @{ $declared{$name} };
    my ( @all, @limits );
    for my $column (@limited) {
        next unless chance($often);
        for my $how ( pick( @lists, sort keys %condition ), chance(25) ? pick( sort keys %condition ) : () ) {
            push @all, $condition{$how}[0]->(@$column);
            push @limits, [ @$column, $how ];
        }
    }
    if ( @limited == 2 && @limits && chance(25) ) {
        push @all, $E->any( map { $E->eq( @$_[ 0, 1 ] ) } @limited );
        push @limits, [ 'either column', undef, undef, 'open' ];
    }
    my $domain = $two{$name};
    $domain = $domain->with_required_predicate( @all == 1 ? $all[0] : $E->all(@all) ) if @all;
    return ( $domain, \@limits, "$name(" . join( ', ', map { "$_->[0] $_->[3]" } @limits ) . ')' );
}

sub walk {
    my ( $name, $depth, $path ) = ( @_, '' );
    while ( $depth-- && chance(60) ) {
        my @k = sort keys %{ $reaches{$name} };
        last unless @k;
        my $link = pick(@k);
        $path .= "$link.";
        $name = $reaches{$name}{$link}[0];
    }
    return ( $path, $name );
}

sub nest {
    my ( $query, $value, $depth, @names ) = @_;
    my $pair = sub { $_[0]->select( $E->field('id')->as('k'), $E->field( $_[1] )->as('v') ) };
    my $name = pick( @names, qw(accounts accounts by_tenant branches branches notes places places) );
    my ( $source, undef, $text ) = random_domain( $name, 80, ('eq') x 8 );
    my $child = Selecto::Query->new;
    if ( chance(20) && ref( $declared{$name}[1] ) eq 'HASH' ) {
        my %sc = ( tenant => 7, ( exists $declared{$name}[1]{site} ? ( site => 5 ) : () ) );
        $child = Selecto::Engine->new( domain => $source, adapter => $adapter, scope => \%sc )->query;
        $text .= ' of tenant 7';
    }
    my $table = $declared{$name}[0];
    if ( chance(30) ) {
        my ( $path, $to ) = walk( $table, 2 );
        if ($path) {
            chop $path;
            ( $child, $table ) = ( $child->retarget($path), $to );
            $text .= " retarget $path";
        }
    }
    my ($path) = walk( $table, 2 );
    $text .= " selects $path";
    if ( $depth && chance(40) ) {
        ( $child, my $inner ) = nest( $child, "${path}id", $depth - 1, @names );
        $text .= " {$inner}";
    }
    else { $child = $pair->( $child, "${path}id" ) }
    my $shape = pick(qw(cte join union));
    return ( $pair->( $query, $value )->union_all( $source, $child ), "union $text" ) if $shape eq 'union';
    my $alias = "n$depth";
    $query = $shape eq 'cte'
      ? $query->with_cte( $alias, $source, $child, columns => [qw(k v)], join => { owner_key => 'id', related_key => 'k', type => 'left' } )
      : $query->subquery_join( $alias, $source, $child, columns => [qw(k v)], on => [ { left => 'id', right => 'k' } ], type => 'left' );
    return ( $pair->( $query, "$alias.v" ), "$shape $text" );
}

my %holds = (
    accounts => { tenant => 'tenant', site => 'site' },
    branches => { tenant => 'org',    site => 'loc' },
    notes    => { tenant => 'tenant' },
    machines => { site   => 'site' },
);
( $ran, %refused, @leaks, @surprises ) = (0);
for my $run ( 1 .. $runs ) {
    my ( $text, $query, $limits ) = ('');
    my $name = pick(qw(accounts accounts by_tenant notes places));
    my $read = sub {
        my ( $engine, $asked ) = @_;
        return join '|', sort map { join ',', map { $_ // 'NULL' } @$_ } @{ $engine->all($asked)->{rows} };
    };
    my $engine;
    my $rows = eval {
        ( my $domain, $limits, $text ) = random_domain( $name, 90, 'eq' );
        my $trusted = $name eq 'places' || chance(35);
        my %sc;
        if ($trusted) {
            %sc = ( tenant => 7 );
            push @$limits, [ 'tenant', 7, 8, 'eq' ];
            if ( ref( $declared{$name}[1] ) eq 'HASH' && exists $declared{$name}[1]{site} ) {
                $sc{site} = 5;
                push @$limits, [ 'site', 5, 6, 'eq' ];
            }
            $text .= ' of tenant 7';
        }
        $engine = Selecto::Engine->new( domain => $domain, adapter => $adapter, $trusted ? ( scope => \%sc ) : () );
        ( $query, my $inner ) = nest( $engine->query, 'v', 1, 'by_org' );
        $text .= " $inner";
        $read->( $engine, $query );
    };
    if ( !defined $rows ) {
        my $error = $@;
        my $code  = ref($error) ? $error->code : "$error";
        $code =~ /\A(?:missing_tenant_scope|mixed_tenant_scopes|tenant_mismatch)\z/
          ? $refused{$code}++
          : push @surprises, "$run: $text: $error";
        next;
    }
    $ran++;
    $dbh->begin_work;
    my $every_site = $text =~ /\baccounts?\b(?!\()|\bby_tenant\(/;
    for my $table ( sort keys %holds ) {
        for my $limit (@$limits) {
            my ( $column, @ids ) = @$limit;
            next if $every_site && $table eq 'accounts' && $column eq 'site';
            my ( undef, $meets, $null ) = @{ $condition{ pop @ids } };
            my $held = $holds{$table}{$column} // next;
            for my $value ( 5 .. 8 ) {
                $dbh->do( "DELETE FROM $table WHERE $held = ?", undef, $value ) unless $meets->( $value, @ids );
            }
            $dbh->do("DELETE FROM $table WHERE $held IS NULL") unless $null;
        }
    }
    push @leaks, "$run: $text" if $read->( $engine, $query ) ne $rows;
    $dbh->rollback;
}
is_deeply( \@leaks,     [], "multi-scope: no query of $runs (seed $seed) reads past a limit" );
is_deeply( \@surprises, [], 'multi-scope: and a refusal is about the tenant' );
cmp_ok( $ran, '>', $runs / 20, 'multi-scope: many of them run' );
cmp_ok( $refused{missing_tenant_scope} // 0, '>', 0, 'multi-scope: some lack a limit' );
cmp_ok( $refused{mixed_tenant_scopes} // 0,  '>', 0, 'multi-scope: some have another' );
done_testing;
