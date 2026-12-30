use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Domain     ();
use Selecto::Engine     ();
use Selecto::Expression ();
use Selecto::Query      ();

# How the limits of a query on its tenant columns hold what is nested in it and
# what it reaches: every condition on a column counts, columns pair by the role
# they are declared with, and a limit that is no list of ids is refused or, on
# rows that an outer join keeps, applied as it is.

plan skip_all => 'DBD::SQLite is not installed'
  unless eval { require DBD::SQLite; 1 };

my $E        = 'Selecto::Expression';
my @backends = (
    [
        sqlite => sub {
            DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
                { RaiseError => 1, PrintError => 0 } );
        }
    ]
);
for my $server (
    [ postgresql => 'SELECTO_PERL_TEST_POSTGRES_URL', 'DBD::Pg' ],
    [ mysql      => 'SELECTO_PERL_TEST_MYSQL_URL',    'DBD::MariaDB' ],
    [ mariadb    => 'SELECTO_PERL_TEST_MARIADB_URL',  'DBD::MariaDB' ]
  )
{
    my ( $kind, $variable, $driver ) = @$server;
    my $url = $ENV{$variable} or next;
    next unless eval "require $driver; 1";
    push @backends, [
        $kind => sub {
            require Selecto::Certification;
            my $dbh = DBI->connect(
                Selecto::Certification::_connection_parts(
                    $url, $kind eq 'postgresql' ? () : $kind
                ),
                {
                    RaiseError => 1,
                    PrintError => 0,
                    $kind eq 'postgresql' ? () : ( mariadb_client_found_rows => 1 )
                }
            );
            $dbh->do( $kind eq 'postgresql'
                ? 'SET client_min_messages TO warning'
                : q{SET time_zone = '+00:00'} );
            return $dbh;
        }
    ];
}

my %fields = (
    places   => [qw(id)],
    accounts => [qw(id place_id tenant site)],
    branches => [qw(id place_id org loc)],
    machines => [qw(id place_id site)],
    notes    => [qw(id place_id tenant)],
);
my %rows_default = (
    places   => 'shared',
    accounts => { tenant => 'tenant' },
    branches => { tenant => 'org' },
    machines => { tenant => 'site' },
    notes    => { tenant => 'tenant' },
);
my %links = (
    accounts => {
        place    => [ 'places',   'place_id', 'id',       'one' ],
        machines => [ 'machines', 'place_id', 'place_id', 'many' ],
    },
    notes => {
        accounts => [ 'accounts', 'place_id', 'place_id', 'many' ],
    },
);
my %rows = (
    places   => [ [1] ],
    accounts => [
        [ 1, 1, 7, 5 ], [ 2, 1, 7, 6 ], [ 3, 1, 8, 5 ], [ 4, 1, 5, 7 ],
        [ 5, 1, undef, 5 ]
    ],
    branches => [ [ 1, 1, 7, 5 ], [ 2, 1, 7, 6 ], [ 3, 1, 8, 5 ] ],
    machines => [ [ 1, 1, 5 ], [ 2, 1, 6 ], [ 3, 1, 7 ] ],
    notes    => [ [ 1, 1, 7 ], [ 2, 1, 8 ], [ 3, 1, undef ] ],
);
my %table = map { ( $_ => "selecto_tl_${_}_$$" ) } keys %fields;

sub relation {
    my ( $name, $rows_spec, $join_type ) = @_;
    $join_type //= 'left';
    return {
        source_table => $table{$name},
        primary_key  => 'id',
        field_order  => $fields{$name},
        columns      => {
            map { ( $_ => { type => 'integer' } ) } @{ $fields{$name} },
        },
        associations => {
            map {
                my ( $to, $owner, $related, $card ) = @{ $links{$name}{$_} };
                ( $_ => {
                    to          => $to,
                    on          => { $owner => $related },
                    join        => $join_type,
                    cardinality => $card,
                } )
            } keys %{ $links{$name} // {} },
        },
        rows => $rows_spec,
    };
}

# domain($table, {tenant =>, site =>, join =>}, conditions)
sub domain {
    my ( $name, $declared, @conditions ) = @_;
    my $rows_spec;
    if ( defined $declared->{tenant} && defined $declared->{site} ) {
        $rows_spec = { tenant => $declared->{tenant}, site => $declared->{site} };
    }
    elsif ( defined $declared->{tenant} ) {
        $rows_spec = { tenant => $declared->{tenant} };
    }
    elsif ( defined $declared->{site} ) {
        $rows_spec = { tenant => $declared->{site} };
    }
    else {
        $rows_spec = 'shared';
    }
    my $source = relation( $name, $rows_spec, $declared->{join} );
    my %schemas;
    my @queue = map { $_->{to} } values %{ $source->{associations} };
    my %seen  = ( $name => 1 );
    while ( my $to = shift @queue ) {
        next if $seen{$to}++;
        my $s_rows = $rows_default{$to};
        if ( $to eq 'accounts' && $name eq 'notes' ) {
            $s_rows = { tenant => 'tenant' };
        }
        $schemas{$to} = relation( $to, $s_rows, $declared->{join} );
        push @queue, map { $_->{to} } values %{ $schemas{$to}{associations} };
    }
    my $domain = Selecto::Domain->parse( {
        schema_version => 3,
        name           => $name,
        source         => $source,
        schemas        => \%schemas,
        ( $declared->{all} ? ( tenants => 'all' ) : () ),
    } );
    return $domain unless @conditions;
    return $domain->with_required_predicate(
        @conditions == 1 ? $conditions[0] : $E->all(@conditions) );
}

# Domain v3 refuses shared-to-tenanted associations at parse time.
subtest 'Domain v3 refuses shared-to-tenanted associations from places' => sub {
    my $report = Selecto::Domain->check( {
        schema_version => 3,
        name           => 'places',
        source         => {
            source_table => $table{places},
            primary_key  => 'id',
            field_order  => ['id'],
            columns      => { id => { type => 'integer' } },
            rows         => 'shared',
            associations => {
                notes => { to => 'notes', on => { id => 'place_id' }, join => 'left', cardinality => 'many' },
            },
        },
        schemas => { notes => relation( 'notes', { tenant => 'tenant' } ) },
    } );
    ok( !$report->{valid}, 'places -> notes is rejected' );
    ok( ( grep { $_->{code} eq 'shared_to_tenant' } @{ $report->{errors} } ), 'reports shared_to_tenant' );
};

my %both  = ( tenant => 'tenant', site => 'site' );
my @seven = ( $E->eq( 'tenant', 7 ), $E->eq( 'site', 5 ) );

for my $backend (@backends) {
    my ( $kind, $connect ) = @$backend;
    subtest $kind => sub {
        my $dbh = $connect->();
        for my $name ( sort keys %fields ) {
            $dbh->do("DROP TABLE IF EXISTS $table{$name}");
            $dbh->do( "CREATE TABLE $table{$name} (" . join( ', ', map { "$_ INTEGER" } @{ $fields{$name} } ) . ', PRIMARY KEY (id))' );
            $dbh->do( "INSERT INTO $table{$name} VALUES (" . join( ', ', map { '?' } @$_ ) . ')', undef, @$_ )
              for @{ $rows{$name} };
        }
        my $adapter = Selecto->adapter( $kind => ( dbh => $dbh ) );
        my $engine  = sub {
            my ( $dom, %opts ) = @_;
            return Selecto::Engine->new( domain => $dom, adapter => $adapter, %opts );
        };
        my $ids = sub {
            my ($read) = @_;
            my $rows = eval { $read->()->{rows} };
            return $@ ? ( blessed($@) ? $@->code : "died: $@" ) : join ',',
              sort map { $_->[0] // 'NULL' } @$rows;
        };

        my $nested = sub {
            my ( $outer, $source, $query ) = @_;
            $outer = $engine->($outer) unless $outer->isa('Selecto::Engine');
            $query //= Selecto::Query->new;
            my $cte = $query->select( $E->field('place_id')->as('place'), $E->field('id')->as('of') );
            my $read = $ids->( sub {
                $outer->all( $outer->query->with_cte(
                        'n', $source, $cte,
                        columns => [qw(place of)],
                        join    => { owner_key => 'place_id', related_key => 'place', type => 'inner' }
                    )->where( $E->eq( 'id', 1 ) )->select('n.of') );
            } );
            my $united = $ids->( sub {
                $outer->all( $outer->query->select('id')->where( $E->lt( 'id', 0 ) )
                      ->union( $source, $query->select('id') ) );
            } );
            return $read eq $united ? $read : "cte $read, union $united";
        };
        my $outer = domain( 'accounts', \%both, @seven );

        subtest 'every condition on a column counts' => sub {
            my $tenant_only = domain( 'accounts', \%both, $E->eq( 'tenant', 7 ) );
            my $site_only   = domain( 'accounts', \%both, $E->eq( 'site', 5 ) );
            for my $case (
                [ 'the domain alone',   $engine->($outer) ],
                [ 'and its engine',     $engine->( $outer, scope => { tenant => 7 } ) ],
                [ 'and with_tenant',    $engine->($outer)->with_tenant(7) ],
                [ 'and a filter',       $engine->($outer)->require_tenant_filter( tenant => 7 ) ],
                [ 'and a read context', $engine->($outer)->with_read_context( { tenant_id => 7, tenant_field => 'tenant' } )->apply_tenant_scope ],
              )
            {
                my ( $label, $around ) = @$case;
                is( $nested->( $around, $tenant_only ), 'missing_tenant_scope', "$label: a source without the site" );
                is( $nested->( $around, $site_only ),   'missing_tenant_scope', "$label: one without the tenant" );
                is( $nested->( $around, $outer ),       '1',                    "$label: one with both" );
                is( $nested->( $around, domain( 'machines', { tenant => 'site' }, $E->eq( 'site', 5 ) ) ),
                    '1', "$label: a domain that has only a site" );
                is( $nested->( $around, domain( 'machines', { tenant => 'site' } ) ),
                    'missing_tenant_scope', "$label: and no limit on it" );
                is( $nested->( $around, domain( 'machines', { tenant => 'site' }, $E->eq( 'site', 7 ) ) ),
                    'mixed_tenant_scopes', "$label: a site with the number of the tenant" );
            }
            is( $nested->( $engine->( domain( 'accounts', \%both, $E->eq( 'site', 5 ) ), scope => { tenant => 7 } ), $tenant_only ),
                'missing_tenant_scope', 'a site beside an engine tenant' );
        };

        subtest 'columns pair by role' => sub {
            my %other = ( tenant => 'org', site => 'loc' );
            my $org   = $E->eq( 'org', 7 );
            my $loc   = $E->eq( 'loc', 5 );
            is( $nested->( $outer, domain( 'branches', \%other, $org, $loc ) ), '1',                    'other names' );
            is( $nested->( $outer, domain( 'branches', \%other, $org ) ),       'missing_tenant_scope', 'without the site' );
            is( $nested->( $outer, domain( 'branches', \%other, $loc ) ),       'missing_tenant_scope', 'without the tenant' );
            is( $nested->( $outer, domain( 'branches', \%other, $E->eq( 'org', 5 ), $E->eq( 'loc', 7 ) ) ),
                'mixed_tenant_scopes', 'with the numbers exchanged' );
            is( $nested->( $outer, domain( 'accounts', { tenant => 'site', site => 'tenant' }, @seven ) ),
                'missing_tenant_scope', 'the same names in each other\'s role' );
            is( $nested->( $outer, domain( 'accounts', { tenant => 'site' }, $E->eq( 'site', 5 ) ) ),
                'missing_tenant_scope', 'an undeclared column with the name of a limited one' );
            my $machines = Selecto::Query->new->retarget('accounts.machines');
            is( $nested->( $outer, domain( 'notes', { tenant => 'tenant' }, $E->eq( 'tenant', 7 ) ), $machines ),
                'missing_tenant_scope', 'a tenant joined to a site' );
            is( $nested->( domain( 'notes', { tenant => 'tenant' }, $E->eq( 'tenant', 7 ) ), $outer,
                    Selecto::Query->new->retarget('machines') ),
                '1', 'a site that the nested domain itself limits, under a tenant alone' );
        };

        # Conditions that no list of ids states, and the same in SQL.
        my %open = (
            'a range' => [ $E->between( 'tenant', 7, 7 ), 't BETWEEN 7 AND 7' ],
            '>'       => [ $E->all( $E->gt( 'tenant', 6 ), $E->lt( 'tenant', 8 ) ), 't > 6 AND t < 8' ],
            'a list and <>' => [
                $E->all( $E->in( 'tenant', [ 7, 8 ] ), $E->ne( 'tenant', 8 ) ),
                't IN (7, 8) AND t <> 8'
            ],
            'NOT'   => [ $E->not( $E->eq( 'tenant', 8 ) ), 'NOT t = 8' ],
            'an OR' => [
                $E->any( $E->eq( 'tenant', 7 ), $E->eq( 'tenant', 5 ) ),
                't = 7 OR t = 5'
            ],
            'NULL too' => [
                $E->any( $E->eq( 'tenant', 7 ), $E->is_null('tenant') ),
                't = 7 OR t IS NULL'
            ],
            'no id' => [
                $E->all( $E->eq( 'tenant', 7 ), $E->eq( 'tenant', 8 ) ),
                't = 7 AND t = 8'
            ],
        );
        subtest 'a limit that is no list' => sub {
            my $seven  = domain( 'notes', { tenant => 'tenant' }, $E->eq( 'tenant', 7 ) );
            for my $label ( sort keys %open ) {
                my $domain = domain( 'notes', { tenant => 'tenant' }, $open{$label}[0] );
                is( $nested->( $domain, $seven ),  'missing_tenant_scope', "$label around a list" );
                is( $nested->( $seven,  $domain ), 'missing_tenant_scope', "$label inside a list" );
                is( $nested->( $domain, $domain ), 'missing_tenant_scope', "$label around itself" );
            }
        };

        subtest 'one tenant settles it' => sub {
            my %settled = (
                'IS NOT NULL'    => $E->not_null('tenant'),
                '<>'             => $E->ne( 'tenant', 1 ),
                'OR NULL'        => $E->any( $E->eq( 'tenant', 7 ), $E->is_null('tenant') ),
                'OR another row' => $E->any( $E->eq( 'tenant', 7 ), $E->eq( 'place_id', 1 ) ),
                'a longer list'  => $E->all( $E->in( 'tenant', [ 8, 7 ] ), $E->gt( 'tenant', 5 ) ),
            );
            my $seven = $E->eq( 'tenant', 7 );
            my $bound = domain( 'notes', { tenant => 'tenant' }, $seven );
            for my $label ( sort keys %settled ) {
                my %around = (
                    'a predicate'        => $engine->( domain( 'notes', { tenant => 'tenant' }, $seven, $settled{$label} ) ),
                    "an engine's tenant" => $engine->( domain( 'notes', { tenant => 'tenant' }, $settled{$label} ), scope => { tenant => 7 } ),
                    'a tenant filter'    => $engine->( domain( 'notes', { tenant => 'tenant' }, $settled{$label} ) )->require_tenant_filter( tenant => 7 ),
                );
                for my $by ( sort keys %around ) {
                    my $around = $around{$by};
                    my $name   = "7 by $by and $label";
                    is( $nested->( $around, $bound ), '1', "$name: around a list" );
                    is( $nested->( $around, domain( 'notes', { tenant => 'tenant' }, $E->eq( 'tenant', 8 ) ) ),
                        'mixed_tenant_scopes', "$name: around another tenant" );
                }
                is( $nested->( $bound, domain( 'notes', { tenant => 'tenant' }, $seven, $settled{$label} ) ), '1', "7 and $label: inside a list" );
            }

            # Each column on its own.
            my $either = $E->any( $E->eq( 'tenant', 7 ), $E->eq( 'site', 5 ) );
            is( $nested->( domain( 'accounts', \%both, @seven, $either ), $outer ), '1', 'two columns, one id each and an OR of both' );
            is( $nested->( domain( 'accounts', \%both, $seven, $either ), $outer ), 'missing_tenant_scope', 'the OR alone leaves the site open' );
            is( $nested->( $engine->( domain( 'accounts', \%both, $E->in( 'site', [ 5, 6 ] ), $either ), scope => { tenant => 7 } ), $outer ),
                'missing_tenant_scope', 'and so does a list of two sites' );
            is( $nested->( domain( 'accounts', \%both, $seven, $either ), $bound ), 'missing_tenant_scope', 'a source with the settled column only' );
            is( $nested->( domain( 'notes', { tenant => 'tenant' }, $seven, $E->eq( 'tenant', 8 ) ), $bound ), 'missing_tenant_scope', 'no id at all' );
        };

        subtest 'rows that an outer join keeps' => sub {
            for my $join (qw(right full)) {
                next unless $kind eq 'sqlite' || $kind eq 'postgresql' || $join eq 'right';
                for my $label ( sort keys %open ) {
                    my ( $condition, $sql ) = @{ $open{$label} };
                    my $on     = sub { $sql =~ s/\bt\b/$_[0]/gr };
                    my $around = $engine->( domain( 'notes', { tenant => 'tenant', join => $join, all => 1 }, $condition ) );
                    my $sorted = sub { [ sort map { join ',', map { $_ // 'NULL' } @$_ } @{ $_[0] } ] };
                    my $rows   = eval { $around->all( $around->query->select( 'id', 'accounts.id' ) )->{rows} };
                    is_deeply(
                        $@ ? $@->message : $sorted->($rows),
                        $sorted->(
                            $dbh->selectall_arrayref(
                                "SELECT n.id, a.id FROM $table{notes} n"
                                  . " $join JOIN (SELECT * FROM $table{accounts} WHERE "
                                  . $on->('tenant')
                                  . ') a ON a.place_id = n.place_id AND a.tenant = n.tenant'
                                  . ' WHERE ' . $on->('n.tenant')
                            )
                        ),
                        uc($join) . ", $label: the rows that the limit allows"
                    );
                }
            }
        };

        subtest 'the advice beside a tenant filter works' => sub {
            my $places = domain( 'places', {} );
            my $filter = $engine->( domain( 'notes', { tenant => 'tenant' } ) )->require_tenant_filter( tenant => 7 );
            my $more   = $filter->require_tenant_filter( place_id => 1 );
            my $read   = sub {
                my ( $around, $query ) = @_;
                return $ids->( sub {
                    $around->all( $around->query->with_cte( 'p', $places, $query->select( $E->field('id')->as('place') ),
                            columns => ['place'], join => { owner_key => 'place_id', related_key => 'place', type => 'inner' } )->select('p.place') );
                } );
            };
            is( $read->( $filter, Selecto::Query->new ), 'mixed_tenant_scopes', 'a query of no engine' );
            like( $@->message, qr/scope => \{tenant => \.\.\.\}\) and the same other filters/, 'what to do' );
            my $scoped = $engine->( $places, scope => { tenant => 7 } );
            is( $read->( $filter, $scoped->query ), '1',                   'an engine with the tenant as its scope' );
            is( $read->( $more,   $scoped->query ), 'mixed_tenant_scopes', 'but without another filter' );
        };
        $dbh->do("DROP TABLE $table{$_}") for keys %table;
    };
}

done_testing;
