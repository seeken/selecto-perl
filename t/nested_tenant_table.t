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
use Selecto::Query;

# The tenant check of a nested query, one case at a time: multi-scope assets
# (`rows => { tenant => 'tenant_id', site => 'site_id' }`), single-scope notes
# (`rows => { tenant => 'tenant_id' }`), and shared places (`rows => 'shared'`).
# Whatever runs must not depend on rows the outer query may not read: it returns
# the same after they are deleted. In Domain v3, a shared table cannot associate
# back to a tenant table (`shared_to_tenant` refused at load time).

my $E = 'Selecto::Expression';
my $Q = 'Selecto::Query';

my @backends;
push @backends, [ sqlite => 'dbi:SQLite:dbname=:memory:', '', '' ] if eval { require DBD::SQLite; 1 };
if ( $ENV{SELECTO_PERL_TEST_POSTGRES_URL} && eval { require DBD::Pg; require Selecto::Certification; 1 } ) {
    push @backends, [ postgresql => Selecto::Certification::_connection_parts( $ENV{SELECTO_PERL_TEST_POSTGRES_URL}, 'postgresql' ) ];
}
plan skip_all => 'no database driver is installed' unless @backends;

my %columns = (
    ntt_assets => [qw(id place_id tenant_id site_id)],
    ntt_notes  => [qw(id asset_id place_id tenant_id)],
    ntt_places => [qw(id)],
    ntt_meters => [qw(id place_id site_id)],
);

sub relation {
    my ( $table, %options ) = @_;
    my $rows = delete $options{rows} // 'shared';
    return {
        source_table => $table,
        rows         => $rows,
        primary_key  => 'id',
        field_order  => $columns{$table},
        columns      => {
            map { ( $_ => { type => 'integer' } ) } @{ $columns{$table} },
        },
        %options,
    };
}

sub link_to {
    my ( $to, $owner, $related, $card ) = @_;
    return {
        to          => $to,
        on          => { $owner => $related },
        join        => 'left',
        cardinality => $card // 'many',
    };
}

my %asset_spec = (
    rows         => { tenant => 'tenant_id' },
    associations => {
        place => link_to( qw(place place_id id one) ),
        notes => link_to( qw(note id asset_id many) ),
    },
);
my %note_spec = (
    rows         => { tenant => 'tenant_id' },
    associations => { place => link_to( qw(place place_id id one) ) },
);
my %place_spec = ( rows => 'shared' );

sub domain_doc {
    my ( $name, %more ) = @_;
    my %schemas = (
        place => relation( 'ntt_places', %place_spec ),
        note  => relation( 'ntt_notes',  %note_spec ),
    );
    my %source = (
        asset => relation( 'ntt_assets', %asset_spec ),
        note  => relation( 'ntt_notes',  %note_spec ),
        place => relation( 'ntt_places', %place_spec ),
    );
    return {
        schema_version => 3,
        name           => $name,
        source         => $source{$name},
        ( $name eq 'asset' ? ( schemas => \%schemas )
          : $name eq 'note' ? ( schemas => { place => $schemas{place} } )
          : () ),
        %more,
    };
}

sub domain {
    my ( $name, @conditions ) = @_;
    my %more = ref( $conditions[0] ) eq 'HASH' ? %{ shift @conditions } : ();
    my $domain = Selecto::Domain->parse( domain_doc( $name, %more ) );
    return $domain unless @conditions;
    return $domain->with_required_predicate( @conditions == 1 ? $conditions[0] : $E->all(@conditions) );
}

subtest 'Domain v3 refuses shared_to_tenant from shared place to tenant tables at load time' => sub {
    my $unsafe = {
        schema_version => 3,
        name           => 'place_unsafe',
        source         => relation( 'ntt_places', rows => 'shared', associations => { assets => link_to( qw(asset id place_id many) ) } ),
        schemas        => { asset => relation( 'ntt_assets', rows => { tenant => 'tenant_id' } ) },
    };
    eval { Selecto::Domain->parse($unsafe) };
    my $err = $@;
    ok( blessed($err) && $err->isa('Selecto::Error') && $err->code eq 'invalid_domain', 'shared place -> tenant asset refused' );
    like( $err && $err->message, qr/\bshared_to_tenant\b/, 'reports shared_to_tenant' );
};

my $tenant = sub { $E->eq( 'tenant_id', $_[0] ) };
my $site   = sub { $E->eq( 'site_id',   $_[0] ) };
my %limits = (
    'both, as a range'   => [ $tenant->(7), $E->between( 'site_id', 5, 5 ) ],
    'one or the other'   => [ $E->any( $tenant->(7), $site->(5) ) ],
    none                 => [],
    'the tenant'         => [ $tenant->(7) ],
    'the site'           => [ $site->(5) ],
    'both'               => [ $tenant->(7), $site->(5) ],
    'both, as lists'     => [ $E->in( 'tenant_id', [7] ), $E->all( $E->in( 'site_id', [ 5, 6 ] ), $E->in( 'site_id', [ 5, 7 ] ) ) ],
    'another tenant'     => [ $tenant->(8), $site->(5) ],
    'another site'       => [ $tenant->(7), $site->(6) ],
    'the values swapped' => [ $tenant->(5), $site->(7) ],
    'a wider tenant'     => [ $E->in( 'tenant_id', [ 7, 8 ] ), $site->(5) ],
    'a wider site'       => [ $tenant->(7), $E->in( 'site_id', [ 5, 6 ] ) ],
);

my %outer = (
    'a tenant' => [ [ $tenant->(7) ], [ 'the tenant', 'both', 'both, as lists', 'both, as a range', 'another site', 'a wider site' ] ],
);

my $id = sub { $E->field( $_[0] )->as('k') };

my %named = (
    root                        => sub { $_[0]->select( $id->('id') ) },
    'origin, to a shared table' => sub { $_[0]->retarget('place')->select( $id->('id') ) },
    'origin, to a tenant table' => sub { $_[0]->retarget('notes')->select( $id->('id') ) },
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

        my $unaffected = sub {
            my ( $rows, $limited, @read ) = @_;
            my %keep = ( 'a tenant' => 'tenant_id = 7', 'a tenant and a site' => 'tenant_id = 7 AND site_id = 5' );
            $dbh->begin_work;
            $dbh->do("DELETE FROM ntt_assets WHERE NOT ($keep{$limited})");
            $dbh->do('DELETE FROM ntt_notes WHERE tenant_id <> 7');
            my $alone = $read->(@read);
            $dbh->rollback;
            return defined($alone) && $alone eq $rows;
        };

        for my $limited ( sort keys %outer ) {
            my ( $conditions, $accepted ) = @{ $outer{$limited} };
            my $root = domain( 'asset', @$conditions );
            for my $how ( sort keys %nesting ) {
                my @accepted = @$accepted;
                my %accepted = map { ( $_ => 1 ) } @accepted;
                my ( $ran, @wrong ) = (0);
                for my $limits ( sort keys %limits ) {
                    for my $position ( sort keys %named ) {
                        my $case = "$position with $limits";
                        my @read = ( $root, $nesting{$how}, domain( 'asset', @{ $limits{$limits} } ), $named{$position}->( $Q->new ) );
                        my $rows = $read->(@read);
                        if ( !defined $rows ) {
                            my $tenant_refusal = $refused->();
                            push @wrong, "$case: refused" . ( $tenant_refusal ? '' : " $@" )
                              if !$tenant_refusal || $accepted{$limits};
                        }
                        elsif ( !$accepted{$limits} ) { push @wrong, "$case: accepted" }
                        else {
                            $ran++;
                            push @wrong, "$case: reads other rows" unless $unaffected->( $rows, $limited, @read );
                        }
                    }
                }

                # A note has no site to limit; its tenant is enough.
                for my $limits ( 'none', 'the tenant', 'another tenant' ) {
                    my $domain = domain( 'note', $limits eq 'none' ? () : $limits{$limits}[0] );
                    for my $position ( 'root', 'origin, to a shared table' ) {
                        my @read  = ( $root, $nesting{$how}, $domain, $named{$position}->( $Q->new ) );
                        my $rows  = $read->(@read);
                        my $right = $limits eq 'the tenant';
                        if    ( !defined $rows ) { push @wrong, "a note, $position with $limits: refused $@" if $right || !$refused->() }
                        elsif ( !$right )        { push @wrong, "a note, $position with $limits: accepted" }
                        elsif ( !$unaffected->( $rows, $limited, @read ) ) { push @wrong, "a note, $position: reads other rows" }
                    }
                }
                is_deeply( \@wrong, [], "under $limited, $how" );
                cmp_ok( $ran, '>', 1, 'and the allowed ones run' );
            }
        }

        # A shared place reads its own table freely even when limited.
        my $limited_place = domain( 'place', $E->gt( 'id', 0 ) );
        ok( defined $read->( $limited_place, sub { $_[2] }, $limited_place, $Q->new->select( $id->('id') ) ),
            'shared place reads its own table' );

        # A domain that declares site_id as tenant beside an undeclared tenant_id column.
        my $by_site = Selecto::Domain->parse( {
            schema_version => 3,
            name           => 'by_site',
            source         => relation( 'ntt_assets', rows => { tenant => 'site_id' } ),
        } );
        $read->( domain( 'asset', $tenant->(7), $site->(5) ), $nesting{with_cte}, $by_site->with_required_predicate( $site->(5) ), $Q->new->select( $id->('id') ) );
        ok( $refused->(), 'a site alone does not stand for the tenant' );

        $dbh->do("DROP TABLE $_") for sort keys %columns;
        $dbh->disconnect;
    };
}
done_testing;
