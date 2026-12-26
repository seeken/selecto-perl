use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Selecto;
use Selecto::Domain;
use Selecto::Engine;
use Selecto::Expression;
use Selecto::NestedRows;
use Selecto::Query;
use lib 't/lib';
use RefusedOnLoad ();

# Random queries of tenant 7 over shared and tenant-scoped tables, with
# retargets, sources and set operands nested up to two levels and limited (or
# not) in every way. Each is refused, or reads what it does after every row of
# another tenant is deleted, and what the query without its limits then reads:
# none too many, none too few. SELECTO_NESTED_TENANT_RUNS runs more of them and
# SELECTO_NESTED_TENANT_SEED others.

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

my $E    = 'Selecto::Expression';
my $runs = $ENV{SELECTO_NESTED_TENANT_RUNS} // 300;
my $seed = $ENV{SELECTO_NESTED_TENANT_SEED} // 1;

# The same numbers whatever Perl's own generator does.
my $state = $seed;
sub below { my ($limit) = @_; $state = ( $state * 1103515245 + 12345 ) % 2**31; return int( $state / 65536 ) % $limit }
sub pick   { return $_[ below( scalar @_ ) ] }
sub chance { return below(100) < $_[0] }

my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
$dbh->do($_)
  for 'CREATE TABLE customers (id INTEGER PRIMARY KEY, v INTEGER, region_id INTEGER, tenant_id INTEGER)',
  'CREATE TABLE people (id INTEGER PRIMARY KEY, v INTEGER, region_id INTEGER, tenant_id INTEGER)',
  'CREATE TABLE orders (id INTEGER PRIMARY KEY, v INTEGER, customer_id INTEGER, region_id INTEGER, tenant_id INTEGER)',
  'CREATE TABLE regions (id INTEGER PRIMARY KEY, v INTEGER)',
  'INSERT INTO customers VALUES (1, 1, 1, 7), (2, 2, 2, 7), (501, 501, 1, 8), (502, 502, 2, 8), (503, 503, 1, NULL)',
  'INSERT INTO people VALUES (1, 31, 1, 7), (2, 32, 2, 7), (3, 33, 1, 8), (4, 34, 2, NULL)',
  'INSERT INTO orders VALUES (1, 11, 1, 1, 7), (2, 12, 1, 2, 7), (3, 13, 2, 1, 7), (601, 601, 501, 1, 8),'
  . ' (602, 602, 1, 1, 8), (603, 603, 2, 2, 8), (604, 604, 1, 2, NULL), (605, 605, 3, 1, 8)',
  'INSERT INTO regions VALUES (1, 21), (2, 22)',

  # The tenants themselves, whose tenant column is the id that every other table
  # has too. The rows 7 and 8 of those belong to both.
  'CREATE TABLE orgs (id INTEGER PRIMARY KEY, v INTEGER, zone_id INTEGER)',
  'CREATE TABLE members (id INTEGER PRIMARY KEY, v INTEGER, zone_id INTEGER, org_id INTEGER)',
  'CREATE TABLE bills (id INTEGER PRIMARY KEY, v INTEGER, zone_id INTEGER, org_id INTEGER)',
  'CREATE TABLE zones (id INTEGER PRIMARY KEY, v INTEGER)',
  'INSERT INTO orgs VALUES (7, 7, 7), (8, 8, 8), (9, 9, 7)',
  'INSERT INTO members VALUES (1, 31, 7, 7), (7, 37, 7, 8), (8, 38, 8, 7), (9, 39, 8, NULL)',
  'INSERT INTO bills VALUES (1, 11, 7, 7), (2, 12, 8, 7), (7, 17, 7, 8), (8, 18, 8, 7), (9, 19, 8, 8), (10, 20, 7, NULL)',
  'INSERT INTO zones VALUES (1, 21), (7, 27), (8, 28)',

  # The company_id of firms is their tenant, that of parcels the carrier, whose
  # tenant is owner_id. What that of hubs is, no domain says.
  'CREATE TABLE firms (id INTEGER PRIMARY KEY, v INTEGER, area_id INTEGER, company_id INTEGER)',
  'CREATE TABLE parcels (id INTEGER PRIMARY KEY, v INTEGER, area_id INTEGER, firm_id INTEGER, owner_id INTEGER, company_id INTEGER)',
  'CREATE TABLE hubs (id INTEGER PRIMARY KEY, v INTEGER, area_id INTEGER, company_id INTEGER)',
  'CREATE TABLE areas (id INTEGER PRIMARY KEY, v INTEGER)',
  'INSERT INTO firms VALUES (1, 1, 1, 7), (2, 2, 2, 7), (3, 3, 1, 8), (4, 4, 2, NULL)',
  'INSERT INTO parcels VALUES (1, 11, 1, 1, 7, 30), (2, 12, 2, 1, 7, 7), (3, 13, 1, 2, 7, NULL), (4, 14, 1, 1, 8, 7), (5, 15, 2, 3, 8, 8), (6, 16, 2, 2, NULL, 7)',
  'INSERT INTO hubs VALUES (1, 41, 1, 7), (2, 42, 1, 30), (3, 43, 2, 8)',
  'INSERT INTO areas VALUES (1, 21), (2, 22)',

  # Tenants by an id that is not their key, beside tables whose key it is.
  'CREATE TABLE guilds (uid INTEGER PRIMARY KEY, id INTEGER, v INTEGER, ward_id INTEGER)',
  'CREATE TABLE dues (id INTEGER PRIMARY KEY, v INTEGER, ward_id INTEGER, org_id INTEGER)',
  'CREATE TABLE wards (id INTEGER PRIMARY KEY, v INTEGER)',
  'INSERT INTO guilds VALUES (1, 7, 7, 7), (2, 8, 8, 8), (7, 9, 9, 7)',
  'INSERT INTO dues VALUES (1, 11, 7, 7), (2, 12, 8, 7), (7, 17, 7, 8), (8, 18, 8, 7), (9, 19, 8, 8), (10, 20, 7, NULL)',
  'INSERT INTO wards VALUES (1, 21), (7, 27), (8, 28)';

my %links = (
    customer => { orders   => [qw(order id customer_id)],    region => [qw(region region_id id)] },
    order    => { customer => [qw(customer customer_id id)], region => [qw(region region_id id)] },
    region   => { orders => [qw(order id region_id)], customers => [qw(customer id region_id)] },
    org      => { bills  => [qw(bill id org_id)], zone => [qw(zone zone_id id)] },
    bill     => { org    => [qw(org org_id id)],  zone => [qw(zone zone_id id)] },
    zone     => { bills  => [qw(bill id zone_id)], orgs => [qw(org id zone_id)] },
    firm     => { parcels => [qw(parcel id firm_id)], area => [qw(area area_id id)], hubs => [qw(hub area_id area_id)] },
    parcel   => { firm => [qw(firm firm_id id)], area => [qw(area area_id id)], hubs => [qw(hub area_id area_id)] },
    hub      => { area => [qw(area area_id id)], parcels => [qw(parcel area_id area_id)] },
    area     => { parcels => [qw(parcel id area_id)], firms => [qw(firm id area_id)], hubs => [qw(hub id area_id)] },
    guild    => { dues => [qw(due id org_id)], ward => [qw(ward ward_id id)] },
    due      => { guild => [qw(guild org_id id)], ward => [qw(ward ward_id id)] },
    ward     => { dues => [qw(due id ward_id)], guilds => [qw(guild id ward_id)] },
);
my %fields = (
    customer => [qw(id v region_id tenant_id)], order => [qw(id v customer_id region_id tenant_id)], region => [qw(id v)],
    org      => [qw(id v zone_id)],             bill  => [qw(id v zone_id org_id)],                  zone   => [qw(id v)],
    firm     => [qw(id v area_id company_id)],          parcel => [qw(id v area_id firm_id owner_id company_id)],
    hub      => [qw(id v area_id company_id)],          area   => [qw(id v)],
    guild    => [qw(uid id v ward_id)],                 due    => [qw(id v ward_id org_id)], ward => [qw(id v)],
);
my %tenant = ( customer => 'tenant_id', order => 'tenant_id', org => 'id', bill => 'org_id', firm => 'company_id', parcel => 'owner_id',
    guild => 'id', due => 'org_id' );

sub relation {
    my ( $kind, %options ) = @_;
    return {
        source_table => "${kind}s", primary_key => $fields{$kind}[0], fields => $fields{$kind},
        columns      => { map { ( $_ => { type => 'integer' } ) } @{ $fields{$kind} } },
        associations => { map { my ( $to, $owner, $related ) = @{ $links{$kind}{$_} };
                ( $_ => { queryable => $to, owner_key => $owner, related_key => $related } ) } keys %{ $links{$kind} } },
        ( $tenant{$kind} ? ( tenant_field => $tenant{$kind} ) : () ), %options,
    };
}

sub joins {
    my ( $kind, $depth ) = @_;
    return {} unless $depth;
    return { map { ( $_ => { type => 'left', joins => joins( $links{$kind}{$_}[0], $depth - 1 ) } ) } keys %{ $links{$kind} } };
}

sub domain {
    my ( $name, $kind, %options ) = @_;
    my $source = relation( $kind, %options );
    delete $source->{tenant_field} if $options{source_table};
    return RefusedOnLoad::any( { schema_version => 1, name => $name, source => $source,
            schemas => { map { ( $_ => relation($_) ) } keys %links }, joins => joins( $kind, 2 ) } );
}

# "people" is a customer table whose domain declares no tenant field, and
# "members" such a table of bills.
my %kind = (
    customers => 'customer', orders => 'order', regions => 'region', people  => 'customer',
    orgs      => 'org',      bills  => 'bill',  zones   => 'zone',   members => 'bill',
    firms     => 'firm',     parcels => 'parcel', hubs  => 'hub',    areas   => 'area',
    guilds    => 'guild',    dues   => 'due',   wards   => 'ward',
);
my %domain  = map { ( $_ => domain( $_, $kind{$_}, /\A(?:people|members)\z/ ? ( source_table => $_ ) : () ) ) } keys %kind;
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

# A domain limited in one way, and its engine when that takes one.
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
    return '' if !$depth || chance(45);
    my $link = pick( sort keys %{ $links{$kind} } );
    return "$link." . path( $links{$kind}{$link}[0], $depth - 1 );
}

# A random query on the domains @names: its domain, the query, a description
# and its engine. With $bare, the same query without its limits, but for those of
# a table that declares no tenant: they are ordinary conditions there. $around is
# undefined for the outermost query, 1 in one that limits company_id and 2 beside
# such an operand. A query there that reads hubs may not run, but for an operand
# that limits company_id itself. $guessed records it.
my ( $bare, $guessed );

sub build {
    my ( $depth, $around, @names ) = @_;
    my $outermost = !defined $around;
    my $name      = pick(@names);
    my $how  = $outermost
      ? pick( qw(engine engine eq in between more either settled filter context), 'wide and engine', 'open and engine' )
      : pick( qw(eq eq eq in spelled engine engine none wide more settled open), 'wide and engine', 'open and engine' );
    my $column = $tenant{ $kind{$name} };
    $how = 'engine' if $outermost && !$column;
    my ( $domain, $engine ) = limited( $name, $bare ? 'none' : $how );
    $engine //= Selecto::Engine->new( domain => $domain, adapter => $adapter ) if $outermost;
    my $query = $engine ? $engine->query : Selecto::Query->new;
    my $kind  = $kind{$name};
    my $text  = "$name limited by $how";
    my $reads = $name;
    my $firms = $kind eq 'firm' ? 1 : 0;
    if ( $bare && $column && !$domain->tenant_field && $how !~ /\A(?:none|engine)\z/ ) {
        $query = $query->where( $limit{ $how =~ /\A(?:filter|context)\z/ ? 'eq' : $how =~ s/ and engine//r }->($column) );
    }

    if ( chance(35) ) {
        my @path;
        for ( 1 .. pick( 1, 1, 2 ) ) {
            push @path, pick( sort keys %{ $links{$kind} } );
            $kind = $links{$kind}{ $path[-1] }[0];
        }
        my $path = join '.', @path;
        $query = $query->retarget($path);
        $text .= ", retarget $path";
        $reads .= " $path";
    }
    my $value = path( $kind, 2 ) . 'v';
    if ( $depth && chance(75) ) {
        my ( $source, $child, $described ) = build( $depth - 1, $around || $firms ? 1 : 0, @names );
        my $key = pick(qw(k v));
        $query = chance(50)
          ? $query->with_cte( 't', $source, $child, columns => [qw(k v)], join => { owner_key => 'id', related_key => $key, type => 'left' } )
          : $query->subquery_join( 't', $source, $child, columns => [qw(k v)], on => [ { left => 'id', right => $key } ], type => 'left' );
        $value = 't.v' if chance(80);
        $text .= " joins ($described)";
    }
    my $link = pick( sort keys %{ $links{$kind} } );
    if ( chance(20) ) {
        $query = $query->where( $E->exists($link) );
        $text  .= " with $link";
        $reads .= " $link";
    }
    my $read = $E->field($value);
    if ( $link =~ /s\z/ && chance(25) ) {    # only of many
        $read  = $E->related_count( $link, 'id' );
        $value = "the count of $link";
    }
    $query = $query->select( $E->field('id')->as('k'), $read->as('v') );
    $text .= " selects $value";
    $guessed = 1 if $around && !( $around == 2 && ( $firms || $kind eq 'firm' ) ) && "$reads $value" =~ /\bhubs\b/;
    if ( $depth && chance(30) ) {
        my ( $source, $child, $described ) = build( $depth - 1, $around || 2 * $firms, @names );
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
    [ 'tenant_id', [qw(customers customers orders regions people)], { customers => 'tenant_id', orders => 'tenant_id' } ],
    [ 'id', [qw(orgs orgs bills zones members)], { orgs => 'id', bills => 'org_id' } ],
    [ 'company_id', [qw(firms firms parcels hubs areas areas)], { firms => 'company_id', parcels => 'owner_id' } ],
    [ 'id, not the key', [qw(guilds guilds dues wards)], { guilds => 'id', dues => 'org_id' } ],
  ) {
    my ( $label, $names, $columns ) = @$world;
    $state = $seed;
    ( $ran, %refused, @leaks, @wrong, @surprises ) = (0);
    for my $run ( 1 .. $runs ) {
        my $text  = '';
        my $start = $state;
        my ( $query, $engine );
        $guessed = 0;
        my $rows = eval {
            ( undef, $query, $text, $engine ) = build( 2, undef, @$names );
            rows( $engine, $query );
        };
        if ( !defined $rows ) {
            my $error = $@;
            my $code  = ref($error) ? $error->code : "$error";
            $code =~ /\A(?:missing_tenant_scope|mixed_tenant_scopes)\z/ ? $refused{$code}++ : push @surprises, "$run: $text: $code";
            next;
        }
        $ran++;
        push @leaks, "$run: $text: guesses the tenant of hubs" if $guessed;
        $dbh->begin_work;
        $dbh->do("DELETE FROM $_ WHERE $columns->{$_} IS NULL OR $columns->{$_} <> 7") for sort keys %$columns;
        push @leaks, "$run: $text" if rows( $engine, $query ) ne $rows;
        my $next = $state;
        ( $state, $bare ) = ( $start, 1 );

        # Without its limits the query pairs rows of any tenants, and is refused for it.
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

# The same over two tenant columns, a tenant and a site. "accounts" declares
# both, or one of them, or both the other way round; "branches" both under other
# names; "notes" the tenant and "machines" the site, which accounts also reach by
# an association that pairs their tenant with the machine's site. No relation
# reaches branches, as it would declare only one of their columns. One to accounts
# declares their tenant, and reads every site of it, as by_tenant does. Limits are id lists and
# everything else, alone or with an engine's tenant.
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
    accounts => [qw(id v place_id tenant site)], branches => [qw(id v place_id org loc)],
    notes    => [qw(id v account_id place_id tenant)], machines => [qw(id v place_id site)], places => [qw(id v)],
);
my %tenant_of = ( accounts => 'tenant', branches => 'org', notes => 'tenant', machines => 'site' );
my %reaches   = (
    accounts => { place => [qw(places place_id id)], notes => [qw(notes id account_id)], machines => [qw(machines place_id place_id)] },
    branches => { place => [qw(places place_id id)] },
    notes    => { account => [qw(accounts account_id id)], place => [qw(places place_id id)] },
    machines => { place => [qw(places place_id id)], accounts => [qw(accounts place_id place_id)] },
    places   => { map { ( $_ => [ $_, 'id', 'place_id' ] ) } qw(accounts notes machines) },
);

sub table {
    my ( $name, $tenant ) = @_;
    return {
        source_table => $name, primary_key => 'id', fields => $columns{$name},
        columns      => { map { ( $_ => { type => 'integer' } ) } @{ $columns{$name} } },
        associations => { map { my ( $to, $owner, $related ) = @{ $reaches{$name}{$_} };
                ( $_ => { queryable => $to, owner_key => $owner, related_key => $related } ) } keys %{ $reaches{$name} } },
        ( defined $tenant ? ( tenant_field => $tenant ) : () ),
    };
}

sub reached {
    my ( $name, $depth ) = @_;
    return {} unless $depth;
    return { map { ( $_ => { type => 'left', joins => reached( $reaches{$name}{$_}[0], $depth - 1 ) } ) } keys %{ $reaches{$name} } };
}

# [table, tenant_field, writes.scope.tenant, [column, the ids of the limit, another]...]
my @tenant = ( [ 'tenant', 7, 8 ], [ 'site', 5, 6 ] );
my %declared = (
    accounts    => [ 'accounts', 'tenant', 'site', @tenant ],
    by_tenant   => [ 'accounts', 'tenant', undef,  $tenant[0] ],
    by_site     => [ 'accounts', 'site',   undef,  $tenant[1] ],
    swapped     => [ 'accounts', 'site',   'tenant', @tenant ],
    branches    => [ 'branches', 'org',    'loc', [ 'org', 7, 8 ], [ 'loc', 5, 6 ] ],
    by_org      => [ 'branches', 'org',    undef, [ 'org', 7, 8 ] ],
    notes       => [ 'notes',    'tenant', undef, $tenant[0] ],
    write_notes => [ 'notes',    'tenant', 'tenant', $tenant[0] ],
    machines    => [ 'machines', 'site',   undef, $tenant[1] ],
    places      => [ 'places' ],
);
my %two = map {
    my ( $name, $tenant, $scope ) = @{ $declared{$_} };
    ( $_ => RefusedOnLoad::any( {
        schema_version => 1, name => $_, source => table( $name, $tenant ), joins => reached( $name, 2 ),
        schemas => { map { ( $_ => table( $_, $tenant_of{$_} ) ) } keys %columns },
        ( $scope ? ( writes => { operations => { update => { enabled => 1 } }, fields => { v => { updatable => 1 } },
                scope => { tenant => { field => $scope } } } ) : () ) } ) )
} keys %declared;

# A condition on a column, and whether a row's value meets it.
my %condition = (
    eq     => [ sub { $E->eq( $_[0], $_[1] ) },                   sub { $_[0] == $_[1] } ],
    list   => [ sub { $E->in( $_[0], [ $_[1], $_[2] ] ) },        sub { $_[0] == $_[1] || $_[0] == $_[2] } ],
    ne     => [ sub { $E->ne( $_[0], $_[2] ) },                   sub { $_[0] != $_[2] } ],
    not    => [ sub { $E->not( $E->eq( $_[0], $_[2] ) ) },        sub { $_[0] != $_[2] } ],
    gt     => [ sub { $E->gt( $_[0], $_[1] - 1 ) },               sub { $_[0] >= $_[1] } ],
    range  => [ sub { $E->between( $_[0], $_[1], $_[1] ) },       sub { $_[0] == $_[1] } ],
    null   => [ sub { $E->any( $E->eq( $_[0], $_[1] ), $E->is_null( $_[0] ) ) }, sub { $_[0] == $_[1] }, 1 ],
    either => [ sub { $E->any( $E->eq( $_[0], $_[1] ), $E->eq( $_[0], $_[2] ) ) }, sub { $_[0] == $_[1] || $_[0] == $_[2] } ],
    some   => [ sub { $E->not_null( $_[0] ) },                                   sub { 1 } ],
    open   => [ sub { $E->any( $E->eq( $_[0], $_[1] ), $E->gt( 'v', 0 ) ) },     sub { 1 }, 1 ],
);

# A domain with a random limit: the domain, [column, ids, condition]s and a description.
sub random_domain {
    my ( $name, $often, @lists ) = @_;
    my ( undef, undef, undef, @limited ) = @{ $declared{$name} };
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
        my $link = pick( sort keys %{ $reaches{$name} } );
        $path .= "$link.";
        $name = $reaches{$name}{$link}[0];
    }
    return ( $path, $name );
}

# $query with a random nested query, reading its values or else $value.
sub nest {
    my ( $query, $value, $depth, @names ) = @_;
    my $two = sub { $_[0]->select( $E->field('id')->as('k'), $E->field( $_[1] )->as('v') ) };
    my $name = pick( @names, qw(accounts accounts by_tenant branches branches notes write_notes places places) );
    my ( $source, undef, $text ) = random_domain( $name, 80, ('eq') x 8 );
    my $child = Selecto::Query->new;
    if ( chance(20) && defined $declared{$name}[1] ) {
        $child = Selecto::Engine->new( domain => $source, adapter => $adapter, scope => { tenant => 7 } )->query;
        $text .= ' of tenant 7';
    }
    my $table = $declared{$name}[0];
    if ( chance(30) ) {
        my ( $path, $to ) = walk( $table, 2 );
        if ( $path ) {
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
    else { $child = $two->( $child, "${path}id" ) }
    my $shape = pick(qw(cte join union));
    return ( $two->( $query, $value )->union_all( $source, $child ), "union $text" ) if $shape eq 'union';
    my $alias = "n$depth";
    $query = $shape eq 'cte'
      ? $query->with_cte( $alias, $source, $child, columns => [qw(k v)], join => { owner_key => 'id', related_key => 'k', type => 'left' } )
      : $query->subquery_join( $alias, $source, $child, columns => [qw(k v)], on => [ { left => 'id', right => 'k' } ], type => 'left' );
    return ( $two->( $query, "$alias.v" ), "$shape $text" );
}

my %holds = ( accounts => { tenant => 'tenant', site => 'site' }, branches => { tenant => 'org', site => 'loc' },
    notes => { tenant => 'tenant' }, machines => { site => 'site' } );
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
        if ($trusted) {
            push @$limits, [ 'tenant', 7, 8, 'eq' ];
            $text .= ' of tenant 7';
        }
        $engine = Selecto::Engine->new( domain => $domain, adapter => $adapter, $trusted ? ( scope => { tenant => 7 } ) : () );

        # An engine's tenant on places has no column, so a site of that number is
        # the tenant of a domain that declares its site as one, and so it is under
        # the tenant of a domain with one column. Nothing tells a site limit of the
        # loc of by_org, which does not declare it.
        ( $query, my $inner ) = nest(
            $engine->query, 'v', 1,
            ( $name eq 'places'   ? () : qw(swapped machines) ),
            $name eq 'accounts' ? 'by_site' : 'by_org'
        );
        $text .= " $inner";
        $read->( $engine, $query );
    };
    if ( !defined $rows ) {
        my $error = $@;
        my $code  = ref($error) ? $error->code : "$error";
        $code =~ /\A(?:missing_tenant_scope|mixed_tenant_scopes|tenant_mismatch)\z/ || "$error" =~ /two-column root must pair/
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
is_deeply( \@leaks,     [], "two columns: no query of $runs (seed $seed) reads past a limit" );
is_deeply( \@surprises, [], 'two columns: and a refusal is about the tenant' );
cmp_ok( $ran, '>', $runs / 20, 'two columns: many of them run' );
cmp_ok( $refused{missing_tenant_scope} // 0, '>', 0, 'two columns: some lack a limit' );
cmp_ok( $refused{mixed_tenant_scopes} // 0,  '>', 0, 'two columns: some have another' );
done_testing;
