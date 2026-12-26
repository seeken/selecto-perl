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

# The tenant check of a nested query, one case at a time: the kind of table it
# touches, where it touches it, the limits it brings, what the outer query is
# limited to, and how it is nested. A query without its own limit on every
# column the outer one limits is refused, wherever the table is named: a root
# and the origin of a retarget alike. What only the domain reaches (a join, a
# step or the target of a retarget, a related read) is limited or refused.
#
# A limited root whose domain declares no tenant field reaches none of them,
# nested or not.
#
# Whatever runs must not depend on rows the outer query may not read: it
# returns the same after they are deleted.

my $E = 'Selecto::Expression';
my $Q = 'Selecto::Query';

my @backends;
push @backends, [ sqlite => 'dbi:SQLite:dbname=:memory:', '', '' ] if eval { require DBD::SQLite; 1 };
if ( $ENV{SELECTO_PERL_TEST_POSTGRES_URL} && eval { require DBD::Pg; require Selecto::Certification; 1 } ) {
    push @backends, [ postgresql => Selecto::Certification::_connection_parts( $ENV{SELECTO_PERL_TEST_POSTGRES_URL}, 'postgresql' ) ];
}
plan skip_all => 'no database driver is installed' unless @backends;

# Assets name two tenant columns, notes the one, meters the other and places
# none.
my %columns = ( ntt_assets => [qw(id place_id tenant_id site_id)], ntt_notes => [qw(id asset_id place_id tenant_id)], ntt_places => [qw(id)],
    ntt_meters => [qw(id place_id site_id)] );

sub relation {
    my ( $table, %options ) = @_;
    return { source_table => $table, primary_key => 'id', fields => $columns{$table}, associations => {},
        columns => { map { ( $_ => { type => 'integer' } ) } @{ $columns{$table} } }, %options };
}
sub link_to { return { queryable => $_[0], owner_key => $_[1], related_key => $_[2] } }

my %tenant  = ( tenant_field => 'tenant_id' );
my %asset   = ( %tenant, associations => { place => link_to(qw(place place_id id)), notes => link_to(qw(note id asset_id)) } );
my %note    = ( %tenant, associations => { place => link_to(qw(place place_id id)) } );
my %meter   = ( tenant_field => 'site_id', associations => { place => link_to(qw(place place_id id)) } );
my %place   = ( associations => { meters => link_to(qw(meter id place_id)), assets => link_to(qw(asset id place_id)), notes => link_to(qw(note id place_id)) } );
my %schemas = (
    asset => relation( 'ntt_assets', %asset ),
    note  => relation( 'ntt_notes',  %note ),
    place => relation( 'ntt_places', %place ),
    meter => relation( 'ntt_meters', %meter ),
);
my $left   = { type => 'left' };
my %source = (
    asset => [ relation( 'ntt_assets', %asset ), { place => $left, notes => $left } ],
    note  => [ relation( 'ntt_notes',  %note ),  { place => $left } ],
    place => [ relation( 'ntt_places', %place ),
        { assets => { type => 'left', joins => { notes => $left, place => $left } }, notes => { type => 'left', joins => { place => $left } },
            meters => { type => 'left', joins => { place => $left } } } ],
);

sub domain {
    my ( $name, @conditions ) = @_;
    my %more = ref( $conditions[0] ) eq 'HASH' ? %{ shift @conditions } : ();
    my ( $source, $joins ) = @{ $source{$name} };

    # Each of them reaches the places, which lead to the assets, notes and meters.
    my $domain = RefusedOnLoad::parse( shared_to_tenant => {
        schema_version => 1, name => $name, source => $source, schemas => \%schemas, joins => $joins, %more,
        (
            $name eq 'asset'
            ? ( writes => { operations => { update => { enabled => 1 } }, fields => { place_id => { updatable => 1 } },
                    scope => { tenant => { field => 'site_id', satisfied_by => ['trusted_context'] } } } )
            : ()
        ),
    } );
    return $domain unless @conditions;
    return $domain->with_required_predicate( @conditions == 1 ? $conditions[0] : $E->all(@conditions) );
}

my $tenant = sub { $E->eq( 'tenant_id', $_[0] ) };
my $site   = sub { $E->eq( 'site_id',   $_[0] ) };
my %limits = (
    'both, as a range'    => [ $tenant->(7), $E->between( 'site_id', 5, 5 ) ],
    'one or the other'    => [ $E->any( $tenant->(7), $site->(5) ) ],
    none                  => [],
    'the tenant'          => [ $tenant->(7) ],
    'the site'            => [ $site->(5) ],
    'both'                => [ $tenant->(7), $site->(5) ],
    'both, as lists'      => [ $E->in( 'tenant_id', [7] ), $E->all( $E->in( 'site_id', [ 5, 6 ] ), $E->in( 'site_id', [ 5, 7 ] ) ) ],
    'another tenant'      => [ $tenant->(8), $site->(5) ],
    'another site'        => [ $tenant->(7), $site->(6) ],
    'the values swapped'  => [ $tenant->(5), $site->(7) ],
    'a wider tenant'      => [ $E->in( 'tenant_id', [ 7, 8 ] ), $site->(5) ],
    'a wider site'        => [ $tenant->(7), $E->in( 'site_id', [ 5, 6 ] ) ],
);

# What an outer query is limited to, and the limits that satisfy it. Set
# operands limit each other, so both sides must have the same.
my %outer = (
    'a tenant'            => [ [ $tenant->(7) ], [ 'the tenant', 'both', 'both, as lists', 'both, as a range', 'another site', 'a wider site' ] ],
    'a site'              => [ [ $site->(5) ], [ 'the site', 'both', 'both, as lists', 'another tenant', 'a wider tenant' ] ],
    'a tenant and a site' => [ [ $tenant->(7), $site->(5) ], [ 'both', 'both, as lists' ] ],
);

my $id = sub { $E->field( $_[0] )->as('k') };

# Where the nested query names an asset or a note itself: it must bring limits.
my %named = (
    root                        => sub { $_[0]->select( $id->('id') ) },
    'origin, to a shared table' => sub { $_[0]->retarget('place')->select( $id->('id') ) },
    'origin, to a tenant table' => sub { $_[0]->retarget('notes')->select( $id->('id') ) },
);

# Where only the domain of a shared table reaches one.
my %reached = (
    join                 => sub { $_[0]->select( $id->('assets.id') ) },
    'deeper join'        => sub { $_[0]->select( $id->('assets.notes.id') ) },
    'join to notes'      => sub { $_[0]->select( $id->('notes.id') ) },
    'related exists'     => sub { $_[0]->select( $id->('id') )->where( $E->exists( 'assets', $E->gt( 'id', 0 ) ) ) },
    'retarget'           => sub { $_[0]->retarget('assets')->select( $id->('id') ) },
    'retarget to notes'  => sub { $_[0]->retarget('notes')->select( $id->('id') ) },
    'step of a retarget' => sub { $_[0]->retarget('assets.place')->select( $id->('id') ) },
    'step through notes' => sub { $_[0]->retarget('notes.place')->select( $id->('id') ) },
    'join to meters'     => sub { $_[0]->select( $id->('meters.id') ) },
    'retarget to meters' => sub { $_[0]->retarget('meters')->select( $id->('id') ) },
    'step through meters' => sub { $_[0]->retarget('meters.place')->select( $id->('id') ) },
    'step and target'    => sub { $_[0]->retarget('assets.notes')->select( $id->('id') ) },
);

for my $backend (@backends) {
    my ( $kind, @connection ) = @$backend;
    subtest $kind => sub {
        my $dbh = DBI->connect( @connection[ 0 .. 2 ], { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
        $dbh->do('SET client_min_messages TO warning') if $kind eq 'postgresql';
        for my $table ( sort keys %columns ) {
            $dbh->do("DROP TABLE IF EXISTS $table");
            $dbh->do( "CREATE TABLE $table (" . join( ', ', map { $_ eq 'id' ? 'id INTEGER PRIMARY KEY' : "$_ INTEGER" } @{ $columns{$table} } ) . ')' );
        }
        $dbh->do("INSERT INTO ntt_places VALUES ($_)") for 1 .. 6;

        # One asset, a note of it and a meter, for each pair of tenant and site; every
        # place belongs to one pair only, so a path shows whose rows it took.
        my $row = 0;
        for my $owner ( [ 7, 5 ], [ 7, 6 ], [ 8, 5 ], [ 5, 7 ], [ 8, 6 ] ) {
            $row++;
            $dbh->do( 'INSERT INTO ntt_assets VALUES (' . join( ', ', $row, $row, @$owner ) . ')' );
            $dbh->do( 'INSERT INTO ntt_meters VALUES (' . join( ', ', $row, $row, $owner->[1] ) . ')' );
            $dbh->do( 'INSERT INTO ntt_notes VALUES (' . join( ', ', $row, $row, $row, $owner->[0] ) . ')' );
        }
        my $adapter = Selecto->adapter( $kind => ( dbh => $dbh ) );
        my $join    = { owner_key => 'id', related_key => 'k', type => 'left' };
        my %nesting = (
            with_cte      => sub { $_[0]->with_cte( 't', $_[1], $_[2], columns => ['k'], join => $join )->select( 'id', 't.k' ) },
            subquery_join => sub { $_[0]->subquery_join( 't', $_[1], $_[2], columns => ['k'], on => [ { left => 'id', right => 'k' } ], type => 'left' )->select( 'id', 't.k' ) },
            union         => sub { $_[0]->select('id')->union( $_[1], $_[2] ) },
            'a CTE of a shared table' => sub {
                my $inner = $Q->new->with_cte( 'u', $_[1], $_[2], columns => ['k'], join => $join )->select( 'id', 'u.k' );
                $_[0]->with_cte( 't', domain('place'), $inner, columns => [ 'id', 'k' ], join => { %$join, related_key => 'id' } )->select( 'id', 't.k' );
            },
        );
        $nesting{lateral_join} = sub { $_[0]->lateral_join( 't', $_[1], $_[2], columns => ['k'] )->select( 'id', 't.k' ) }
          if $adapter->supports('lateral_join');
        $nesting{compare_any} = sub { $_[0]->select('id')->where( $E->compare_any( 'eq', 'id', $_[1], $_[2] ) ) }
          if $adapter->supports('quantified_comparison');

        my $read = sub {
            my ( $outer, $nest, $domain, $query ) = @_;
            my $engine = Selecto::Engine->new( domain => $outer, adapter => $adapter );
            return eval {
                join '|', sort map { join ',', map { $_ // 'NULL' } @$_ } @{ $engine->all( $nest->( $engine->query, $domain, $query ) )->{rows} };
            };
        };
        my $refused = sub { return $@ && ref($@) && $@->code =~ /\A(?:missing_tenant_scope|mixed_tenant_scopes)\z/ };

        # Compares with a read of only the rows of these tenants and sites. A
        # table without the limited column has none to compare: nothing of it.
        # An asset that only a relation reaches is limited on the one tenant field
        # that a relation declares, not on its site, as in a plain join.
        my $unaffected = sub {
            my ( $rows, $limited, @read ) = @_;
            my %keep = ( 'a tenant' => 'tenant_id = 7', 'a site' => 'site_id = 5', 'a tenant and a site' => 'tenant_id = 7 AND site_id = 5' );
            $keep{'a tenant and a site'} = $keep{'a tenant'} if $read[2]->name eq 'place';
            $dbh->begin_work;
            $dbh->do("DELETE FROM ntt_assets WHERE NOT ($keep{$limited})");
            $dbh->do( 'DELETE FROM ntt_notes' . ( $limited eq 'a site' ? '' : ' WHERE tenant_id <> 7' ) );
            $dbh->do( 'DELETE FROM ntt_meters' . ( $limited eq 'a tenant' ? '' : ' WHERE site_id <> 5' ) );
            my $alone = $read->(@read);
            $dbh->rollback;
            return defined($alone) && $alone eq $rows;
        };

        for my $limited ( sort keys %outer ) {
            my ( $conditions, $accepted ) = @{ $outer{$limited} };
            my $root = domain( 'asset', @$conditions );
            for my $how ( sort keys %nesting ) {
                my @accepted = @$accepted;
                @accepted = $limited eq 'a tenant and a site' ? ( 'both', 'both, as lists' ) : $accepted->[0] if $how eq 'union';
                my %accepted = map { ( $_ => 1 ) } @accepted;
                my ( $ran, @wrong ) = (0);
                for my $limits ( sort keys %limits ) {
                    for my $position ( sort keys %named ) {
                        my $case = "$position with $limits";
                        my @read = ( $root, $nesting{$how}, domain( 'asset', @{ $limits{$limits} } ), $named{$position}->( $Q->new ) );
                        my $rows = $read->(@read);
                        if ( !defined $rows ) {
                            my $tenant_refusal = $refused->();

                            # A note cannot show its site: refused at a site.
                            push @wrong, "$case: refused" . ( $tenant_refusal ? '' : " $@" )
                              if !$tenant_refusal || $accepted{$limits} && !( $position =~ /tenant table/ && $limited eq 'a site' );
                        }
                        elsif ( !$accepted{$limits} ) { push @wrong, "$case: accepted" }
                        else {
                            $ran++;
                            push @wrong, "$case: reads other rows" unless $unaffected->( $rows, $limited, @read );
                        }
                    }
                }

                # A note has no site to limit. Its tenant is enough, unless the
                # outer query names only a site: nothing compares with that.
                for my $limits ( 'none', 'the tenant', 'another tenant' ) {
                    my $domain = domain( 'note', $limits eq 'none' ? () : $limits{$limits}[0] );
                    for my $position ( 'root', 'origin, to a shared table' ) {
                        my @read  = ( $root, $nesting{$how}, $domain, $named{$position}->( $Q->new ) );
                        my $rows  = $read->(@read);
                        my $right = $limits eq 'the tenant' && $limited ne 'a site';
                        if    ( !defined $rows ) { push @wrong, "a note, $position with $limits: refused $@" if $right || !$refused->() }
                        elsif ( !$right )        { push @wrong, "a note, $position with $limits: accepted" }
                        elsif ( !$unaffected->( $rows, $limited, @read ) ) { push @wrong, "a note, $position: reads other rows" }
                    }
                }
                for my $position ( sort keys %reached ) {
                    my @read = ( $root, $nesting{$how}, domain('place'), $reached{$position}->( $Q->new ) );
                    my $rows = $read->(@read);
                    if ( defined $rows ) {
                        $ran++;
                        push @wrong, "$position: reads other rows" unless $unaffected->( $rows, $limited, @read );
                    }
                    elsif ( !$refused->() ) { push @wrong, "$position: $@" }
                }
                is_deeply( \@wrong, [], "under $limited, $how" );
                cmp_ok( $ran, '>', 1, 'and the allowed ones run' );
            }
        }

        # A root that declares no tenant field, at the top or nested in a query
        # without a limit: any condition on it refuses the tenant relations it
        # reaches, for no column is known to name the tenant.
        my $limited_place = domain( 'place', $E->gt( 'id', 0 ) );
        my %around        = ( 'by itself' => [ $limited_place, sub { $_[2] } ], map { ( $_ => [ domain('place'), $nesting{$_} ] ) } keys %nesting );
        for my $how ( sort keys %around ) {
            my @wrong;
            for my $position ( sort keys %reached ) {
                my $rows = $read->( @{ $around{$how} }, $limited_place, $reached{$position}->( $Q->new ) );
                push @wrong, "$position: " . ( $rows // $@ ) if defined($rows) || !$refused->();
            }
            is_deeply( \@wrong, [], "a limited root without a tenant field, $how" );
            ok( defined $read->( @{ $around{$how} }, $limited_place, $Q->new->select( $id->('id') ) ), 'which reads its own table' );
        }

        # A domain that declares the site and not the tenant beside it.
        my $by_site = Selecto::Domain->parse( { schema_version => 1, name => 'by_site', source => relation( 'ntt_assets', tenant_field => 'site_id' ), schemas => {}, joins => {} } );
        $read->( domain( 'asset', $tenant->(7), $site->(5) ), $nesting{with_cte}, $by_site->with_required_predicate( $site->(5) ), $Q->new->select( $id->('id') ) );
        like( ref($@) ? $@->message : $@, qr/domain by_site has a field tenant_id and does not declare its tenant/, 'a site alone does not stand for the tenant' );

        # A member that the nested query's domain declares is given its limit on the
        # tenant field that its source declares.
        my $asset = domain( 'asset', { query_members => { ctes => { kin => { source => 'asset', query => { select => [qw(id tenant_id)] },
                            join => { owner_key => 'tenant_id', related_key => 'tenant_id', type => 'left' } } } } }, $tenant->(7), $site->(5) );
        my $inner = Selecto::Engine->new( domain => $asset, adapter => $adapter )->query->with_member('kin')->select( $E->field('kin.id')->as('k') );
        is( $read->( domain( 'asset', $tenant->(7), $site->(5) ), $nesting{union}, $asset, $inner ), '1|2', 'a declared member of a nested query' );
        $dbh->do("DROP TABLE $_") for sort keys %columns;
        $dbh->disconnect;
    };
}
done_testing;
