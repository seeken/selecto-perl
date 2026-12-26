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
use lib 't/lib';
use RefusedOnLoad ();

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
my %tenant =
  ( accounts => 'tenant', branches => 'org', machines => 'site', notes => 'tenant' );
my %links = (
    places => { map { ( $_ => [ $_, 'id', 'place_id' ] ) } qw(accounts machines notes) },
    accounts => {
        place    => [ 'places',   'place_id', 'id' ],
        machines => [ 'machines', 'place_id', 'place_id' ],
    },
    notes => { accounts => [ 'accounts', 'place_id', 'place_id' ] },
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
    my ( $name, $tenant_field ) = @_;
    return {
        source_table => $table{$name},
        primary_key  => 'id',
        fields       => $fields{$name},
        columns      => { map { ( $_ => { type => 'integer' } ) } @{ $fields{$name} } },
        associations => {
            map {
                my ( $to, $owner, $related ) = @{ $links{$name}{$_} };
                ( $_ => { queryable => $to, owner_key => $owner, related_key => $related } )
            } keys %{ $links{$name} }
        },
        ( defined $tenant_field ? ( tenant_field => $tenant_field ) : () ),
    };
}

sub joins {
    my ( $name, $type, $depth ) = @_;
    return {} unless $depth;
    return {
        map {
            ( $_ => {
                    type  => $type,
                    joins => joins( $links{$name}{$_}[0], $type, $depth - 1 )
                }
            )
        } keys %{ $links{$name} }
    };
}

# domain($table, {tenant =>, site =>, join =>}, conditions): tenant is the
# tenant_field and site the writes.scope.tenant column, alone it is both.
sub domain {
    my ( $name, $declared, @conditions ) = @_;
    my $domain = RefusedOnLoad::any(
        {
            schema_version => 1,
            name           => $name,
            source         => relation( $name, $declared->{tenant} // $declared->{site} ),
            schemas => { map { ( $_ => relation( $_, $tenant{$_} ) ) } keys %fields },
            joins => joins( $name, $declared->{join} // 'left', 2 ),
            (
                $declared->{site}
                ? (
                    writes => {
                        operations => { update   => { enabled   => 1 } },
                        fields     => { place_id => { updatable => 1 } },
                        scope => { tenant => { field => $declared->{site} } }
                    }
                  )
                : ()
            ),
        }
    );
    return $domain unless @conditions;
    return $domain->with_required_predicate(
        @conditions == 1 ? $conditions[0] : $E->all(@conditions) );
}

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
        my $engine  = sub { Selecto::Engine->new( domain => shift, adapter => $adapter, @_ ) };
        my $ids = sub {
            my ($read) = @_;
            my $rows = eval { $read->()->{rows} };
            return $@ ? ( blessed($@) ? $@->code : "died: $@" ) : join ',',
              sort map { $_->[0] // 'NULL' } @$rows;
        };

        # The ids a nested query on $source reads inside a query of $outer, or
        # the code of the refusal, which is the same for every way to nest it.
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
            my $site_only = domain( 'accounts', \%both, $E->eq( 'site', 5 ) );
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
                is( $nested->( $around, $site_only ), 'missing_tenant_scope', "$label: one without the tenant" );
                is( $nested->( $around, $outer ), '1', "$label: one with both" );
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
            my $org = $E->eq( 'org', 7 );
            my $loc = $E->eq( 'loc', 5 );
            is( $nested->( $outer, domain( 'branches', \%other, $org, $loc ) ), '1', 'other names' );
            is( $nested->( $outer, domain( 'branches', \%other, $org ) ), 'missing_tenant_scope', 'without the site' );
            is( $nested->( $outer, domain( 'branches', \%other, $loc ) ), 'missing_tenant_scope', 'without the tenant' );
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

        subtest 'a domain that names one column in both places' => sub {
            my $written = domain( 'notes', { site => 'tenant' } );
            my $limited = domain( 'notes', { site => 'tenant' }, $E->eq( 'tenant', 7 ) );
            my $notes   = domain( 'notes', { tenant => 'tenant' }, $E->eq( 'tenant', 7 ) );
            is( $nested->( $notes, $written ), 'missing_tenant_scope', 'nested, it needs its limit' );
            is( $nested->( $notes, $limited ), '1', 'and has one' );
            is( $nested->( $limited, domain( 'notes', { tenant => 'tenant' } ) ),
                'missing_tenant_scope', 'its limit holds what is nested in it' );
            for my $read ( [ 'without a tenant reads all of it', $engine->($written), '1,2,3' ],
                [ 'with one reads its rows', $engine->( $written, scope => { tenant => 7 } ), '1' ] ) {
                is( $ids->( sub { $read->[1]->all( $read->[1]->query->select('id') ) } ),
                    $read->[2], "an engine $read->[0]" );
            }
            my $on = $engine->( domain( 'notes', { site => 'tenant' }, $E->gt( 'id', 0 ) ) );
            isnt( $ids->( sub { $on->all( $on->query->select( 'id', 'accounts.id' ) ) } ),
                'missing_tenant_scope', 'and it is no domain without a tenant' );
        };

        # Conditions that no list of ids states, and the same in SQL.
        my %open = (
            'a range' => [ $E->between( 'tenant', 7, 7 ), 't BETWEEN 7 AND 7' ],
            '>' => [ $E->all( $E->gt( 'tenant', 6 ), $E->lt( 'tenant', 8 ) ), 't > 6 AND t < 8' ],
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
            my $seven = domain( 'notes', { tenant => 'tenant' }, $E->eq( 'tenant', 7 ) );
            my $places = Selecto::Query->new->select( $E->field('id')->as('place'), $E->field('notes.id')->as('of') );
            for my $label ( sort keys %open ) {
                my $domain = domain( 'notes', { tenant => 'tenant' }, $open{$label}[0] );
                my $around = $engine->($domain);
                is( $nested->( $domain, $seven ), 'missing_tenant_scope', "$label around a list" );
                is( $nested->( $seven, $domain ), 'missing_tenant_scope', "$label inside a list" );
                is( $nested->( $domain, $domain ), 'missing_tenant_scope', "$label around itself" );
                is( $ids->( sub {
                        $around->all( $around->query->with_cte( 'p', domain( 'places', {} ), $places,
                                columns => [qw(place of)],
                                join => { owner_key => 'place_id', related_key => 'place', type => 'left' } )->select('p.of') );
                    } ), 'missing_tenant_scope', "$label around a relation of a shared table" );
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
            my @of     = ( $E->field('id')->as('place'), $E->field('notes.id')->as('of') );
            my $places = domain( 'places', {} );

            # Beside a tenant filter, a query on a shared table has the tenant as
            # its engine's scope.
            my $scoped = $engine->( $places, scope => { tenant => 7 } )->query;
            for my $label ( sort keys %settled ) {
                my %around = (
                    'a predicate'     => $engine->( domain( 'notes', { tenant => 'tenant' }, $seven, $settled{$label} ) ),
                    "an engine's tenant" => $engine->( domain( 'notes', { tenant => 'tenant' }, $settled{$label} ), scope => { tenant => 7 } ),
                    'a tenant filter' => $engine->( domain( 'notes', { tenant => 'tenant' }, $settled{$label} ) )->require_tenant_filter( tenant => 7 ),
                );
                for my $by ( sort keys %around ) {
                    my $around = $around{$by};
                    my $name   = "7 by $by and $label";
                    is( $nested->( $around, $bound ), '1', "$name: around a list" );
                    is( $nested->( $around, domain( 'notes', { tenant => 'tenant' }, $E->eq( 'tenant', 8 ) ) ),
                        'mixed_tenant_scopes', "$name: around another tenant" );
                    my $query = $by =~ /filter/ ? $scoped : Selecto::Query->new;
                    is( $nested->( $around, $places, $query->retarget('notes') ), '1', "$name: around a retarget" );
                    is( $ids->( sub {
                            $around->all( $around->query->with_cte( 'p', $places, $query->select(@of),
                                    columns => [qw(place of)],
                                    join => { owner_key => 'place_id', related_key => 'place', type => 'left' } )->select('p.of') );
                        } ), '1', "$name: around a relation of a shared table" );
                }
                is( $nested->( $bound, domain( 'notes', { tenant => 'tenant' }, $seven, $settled{$label} ) ), '1', "7 and $label: inside a list" );
            }

            # Each column on its own.
            my $either = $E->any( $E->eq( 'tenant', 7 ), $E->eq( 'site', 5 ) );
            is( $nested->( domain( 'accounts', \%both, @seven, $either ), $outer ), '1', 'two columns, one id each and an OR of both' );
            is( $nested->( domain( 'accounts', \%both, $seven, $either ), $outer ), 'missing_tenant_scope', 'the OR alone leaves the site open' );
            is( $nested->( $engine->( domain( 'accounts', \%both, $E->in( 'site', [ 5, 6 ] ), $either ), scope => { tenant => 7 } ), $outer ),
                'missing_tenant_scope', 'and so does a list of two sites' );
            is( $nested->( domain( 'accounts', \%both, $seven, $either ), $bound ), '1', 'a source with the settled column only' );
            is( $nested->( domain( 'notes', { tenant => 'tenant' }, $seven, $E->eq( 'tenant', 8 ) ), $bound ), 'missing_tenant_scope', 'no id at all' );
        };

        subtest 'rows that an outer join keeps' => sub {
            for my $join (qw(right full)) {
                next unless $kind eq 'sqlite' || $kind eq 'postgresql' || $join eq 'right';
                for my $label ( sort keys %open ) {
                    my ( $condition, $sql ) = @{ $open{$label} };
                    my $on = sub { $sql =~ s/\bt\b/$_[0]/gr };
                    my $around = $engine->( domain( 'notes', { tenant => 'tenant', join => $join }, $condition ) );
                    my $sorted = sub { [ sort map { join ',', map { $_ // 'NULL' } @$_ } @{ $_[0] } ] };
                    my $rows = eval { $around->all( $around->query->select( 'id', 'accounts.id' ) )->{rows} };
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

        subtest 'an error says what to do' => sub {
            my $message = sub { eval { $_[0]->() }; return blessed($@) ? $@->message : $@ };
            my $cte = Selecto::Query->new->select( $E->field('place_id')->as('place'), $E->field('id')->as('of') );
            my $with = sub {
                my ( $around, $source ) = @_;
                $around = $engine->($around);
                return $message->( sub {
                    $around->all( $around->query->with_cte( 'n', $source, $cte, columns => [qw(place of)],
                            join => { owner_key => 'place_id', related_key => 'place' } )->select('n.of') );
                } );
            };
            like( $with->( $outer, domain( 'accounts', \%both, $E->eq( 'tenant', 7 ) ) ),
                qr/not limited on its tenant field site.*Limit it on site/, 'a missing column' );
            like( $with->( $outer, domain( 'accounts', \%both, $E->eq( 'tenant', 7 ), $E->ne( 'site', 6 ) ) ),
                qr/limit site with eq or in/, 'no list' );
            like( $with->( $outer, domain( 'accounts', \%both, $E->eq( 'tenant', 8 ), $E->eq( 'site', 5 ) ) ),
                qr/reads another tenant on its tenant field tenant/, 'another tenant' );
            like( $with->( $outer, domain( 'branches', { tenant => 'org', site => 'loc' }, $E->eq( 'org', 8 ), $E->eq( 'loc', 5 ) ) ),
                qr/limited on org.*on tenant.*not to the same tenants/, 'of a column with another name' );
            like( $with->( $outer, domain( 'accounts', { tenant => 'site', site => 'tenant' }, @seven ) ),
                qr/declare it the same way in both/, 'roles that differ' );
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
            is( $read->( $filter, $scoped->query ), '1', 'an engine with the tenant as its scope' );
            is( $read->( $more, $scoped->query ), 'mixed_tenant_scopes', 'but without another filter' );
        };
        $dbh->do("DROP TABLE $table{$_}") for keys %table;
    };
}

done_testing;
