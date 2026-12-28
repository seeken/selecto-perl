use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use JSON::PP ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Domain     ();
use Selecto::Engine     ();
use Selecto::Expression ();
use Selecto::Write      ();

# A domain limited on a tenant column by a trusted engine scope and additional
# required predicates keeps every write inside the whole limit: no update moves a
# row, and no insert, upsert or graph child puts one outside the limit.

plan skip_all => 'DBD::SQLite is not installed'
  unless eval { require DBD::SQLite; 1 };

my $T        = JSON::PP::true;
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

sub code {
    my ($error) = @_;
    return 'ok' if $error eq '';
    return blessed($error) && $error->isa('Selecto::Error') ? $error->code : "died: $error";
}

sub table_spec {
    my ( $table, $tenant, $owner_key, $cols, %extra ) = @_;
    return {
        source_table => $table,
        primary_key  => 'id',
        rows         => { tenant => $tenant },
        field_order  => $cols,
        columns      => {
            map {
                my %col = ( type => 'integer' );
                if ( $_ eq 'id' ) {
                    $col{write} = ['insert'] unless $extra{readonly};
                }
                elsif ( $_ ne $tenant && ( !defined($owner_key) || $_ ne $owner_key ) && !$extra{readonly} ) {
                    $col{write} = [qw(insert update)];
                }
                $col{refers_to} = $extra{refers_to}{$_} if $extra{refers_to} && $extra{refers_to}{$_};
                ( $_ => \%col );
            } @$cols,
        },
        ( $extra{associations} ? ( associations => $extra{associations} ) : () ),
    };
}

sub domain {
    my ( $tables, $limit, %options ) = @_;
    return Selecto::Domain->parse(
        {
            schema_version => 3,
            name           => 'Orders',
            schemas        => {
                account => table_spec( $tables->{accounts}, 't', undef, [qw(id t)], readonly => 1 ),
                lines   => table_spec( $tables->{lines}, 't', 'order_id', [qw(id order_id t s qty)] ),
            },
            source => table_spec(
                $tables->{orders}, 't', undef, [qw(id t s total account_id)],
                refers_to    => { account_id => 'account' },
                associations => {
                    lines => {
                        to          => 'lines',
                        on          => { id => 'order_id' },
                        join        => 'left',
                        cardinality => 'many',
                        owned       => $T,
                        write       => [qw(insert update delete)],
                        ( $options{owned} ? ( left_out => 'delete' ) : () ),
                    },
                },
            ),
            writes => {
                insert => {},
                update => { bulk => $T, expected_cardinality => 'many' },
                delete => {},
                upsert => { conflict_targets => [ [ 't', 'id' ] ] },
            },
        }
    )->with_required_predicate($limit);
}

# Limits that admit 8 (and most admit 9 too), and never 7.
sub limits {
    my ($c) = @_;
    return (
        'a list and <>'   => $E->all( $E->in( $c, [ 7, 8, 9 ] ), $E->ne( $c, 7 ) ),
        'a list and NOT'  => $E->all( $E->in( $c, [ 7, 8, 9 ] ), $E->not( $E->eq( $c, 7 ) ) ),
        'a list and >'    => $E->all( $E->in( $c, [ 7, 8, 9 ] ), $E->gt( $c, 7 ) ),
        'a list and an OR' => $E->all( $E->in( $c, [ 7, 8, 9 ] ),
            $E->any( $E->eq( $c, 8 ), $E->eq( $c, 9 ) ) ),
        'two lists'  => $E->all( $E->in( $c, [ 7, 8, 9 ] ), $E->in( $c, [ 8, 9 ] ) ),
        'only <>'    => $E->ne( $c, 7 ),
        'only >'     => $E->gt( $c, 7 ),
        'only an OR' => $E->any( $E->eq( $c, 8 ), $E->eq( $c, 9 ) ),
        'only an OR over two columns' => $E->any( $E->eq( $c, 8 ),
            $E->all( $E->eq( $c, 9 ), $E->gt( 'id', 0 ) ) ),
        'a list and an OR over two columns' => $E->all( $E->in( $c, [ 7, 8, 9 ] ),
            $E->any( $E->eq( $c, 8 ), $E->all( $E->eq( $c, 9 ), $E->gt( 'id', 0 ) ) ) ),
        'one id and IS NOT NULL' => $E->all( $E->eq( $c, 8 ), $E->not_null($c) ),
        'one id and <>' => $E->all( $E->in( $c, [ 8, 9 ] ), $E->in( $c, [ 7, 8 ] ), $E->ne( $c, 7 ) ),
        'one id and an OR over another column' => $E->all( $E->eq( $c, 8 ),
            $E->any( $E->eq( $c, 8 ), $E->gt( 'id', 0 ) ) ),
    );
}

for my $backend (@backends) {
    my ( $name, $connect ) = @$backend;
    subtest $name => sub {
        my $dbh    = $connect->();
        my %tables = map { ( $_ => "selecto_wtl_${_}_$$" ) } qw(orders lines accounts);
        my $reset  = sub {
            %{ $dbh->{CachedKids} // {} } = ();
            $dbh->do("DROP TABLE IF EXISTS $tables{$_}") for qw(orders lines accounts);
            $dbh->do("CREATE TABLE $tables{orders} (id INTEGER PRIMARY KEY, t INTEGER, s INTEGER, total INTEGER, account_id INTEGER, UNIQUE (t, id))");
            $dbh->do("CREATE TABLE $tables{accounts} (id INTEGER PRIMARY KEY, t INTEGER, s INTEGER)");
            $dbh->do("INSERT INTO $tables{accounts} VALUES (80, 8, 8), (70, 7, 7)");
            $dbh->do("CREATE TABLE $tables{lines} (id INTEGER PRIMARY KEY, order_id INTEGER, t INTEGER, s INTEGER, qty INTEGER)");
            $dbh->do("INSERT INTO $tables{orders} VALUES (1, 8, 8, 10, NULL), (2, 7, 7, 20, NULL)");
            $dbh->do("INSERT INTO $tables{lines} VALUES (10, 1, 8, 8, 1), (11, 1, 7, 7, 2)");
        };
        my $outside = sub {
            return [
                map {
                    @{ $dbh->selectcol_arrayref("SELECT id FROM $tables{$_} WHERE t = 7 ORDER BY id") }
                } qw(orders lines)
            ];
        };
        my $command = sub {
            Selecto::Write::Command->new( relation => $tables{ $_[0] }, @_[ 1 .. $#_ ] );
        };

        my %row    = ( t => 8, s => 8 );
        my %bad    = ( t => 7, s => 8 );
        my %limits = limits('t');

        for my $label ( sort keys %limits ) {
            my $engine = sub {
                Selecto::Engine->new(
                    domain  => domain( \%tables, $limits{$label}, @_ ),
                    adapter => Selecto->adapter( $name => ( dbh => $dbh ) ),
                    scope   => { tenant => 8 },
                );
            };
            my $root = sub {
                $command->(
                    'orders',
                    operation      => 'update',
                    assignments    => {@_},
                    predicate      => $E->eq( 'id', 1 ),
                    expected_count => 1,
                );
            };
            my $graph = sub {
                my ( $child, %options ) = @_;
                return Selecto::Write::Graph->new(
                    %options,
                    nodes => [
                        { id => 'root', command => $root->( total => 11 ) },
                        {
                            id       => 'line',
                            command  => $child,
                            bindings => [ { from => 'root', key => 'id', field => 'order_id' } ],
                        },
                    ],
                );
            };

            my %run = (
                'an update' => sub {
                    my ( $eng, $vals ) = @_;
                    $eng->execute_write( $root->( $vals->{t} == 7 ? ( t => 7 ) : ( total => 12 ) ) );
                },
                'a bulk update' => sub {
                    my ( $eng, $vals ) = @_;
                    $eng->execute_write(
                        $command->(
                            'orders',
                            operation      => 'update',
                            assignments    => ( $vals->{t} == 7 ? { t => 7 } : { total => 12 } ),
                            predicate      => $E->gt( 'id', 0 ),
                            expected_count => undef,
                        )
                    );
                },
                'an insert' => sub {
                    $_[0]->execute_write(
                        $command->(
                            'orders',
                            operation   => 'insert',
                            assignments => { id => 5, total => 1, %{ $_[1] } },
                        )
                    );
                },
                'an upsert' => sub {
                    $_[0]->execute_write(
                        $command->(
                            'orders',
                            operation   => 'upsert',
                            assignments => { id => 1, total => 1, %{ $_[1] } },
                            metadata    => {
                                conflict_target      => [ 't', 'id' ],
                                upsert_update_fields => ['total'],
                            },
                        )
                    );
                },
                'a batch' => sub {
                    my ( $eng, $vals ) = @_;
                    $eng->execute_batch(
                        Selecto::Write::Batch->new( $root->( $vals->{t} == 7 ? ( t => 7 ) : ( total => 12 ) ) ) );
                },
                'a graph root update' => sub {
                    my ( $eng, $vals ) = @_;
                    $eng->execute_graph(
                        Selecto::Write::Graph->new(
                            nodes => [
                                { id => 'root', command => $root->( $vals->{t} == 7 ? ( t => 7 ) : ( total => 12 ) ) }
                            ]
                        )
                    );
                },
                'a graph child insert' => sub {
                    $_[0]->execute_graph(
                        $graph->(
                            $command->(
                                'lines',
                                operation      => 'insert',
                                assignments    => { id => 20, qty => 1, %{ $_[1] } },
                                expected_count => 1,
                            )
                        )
                    );
                },
                'a graph child update' => sub {
                    my ( $eng, $vals ) = @_;
                    $eng->execute_graph(
                        $graph->(
                            $command->(
                                'lines',
                                operation      => 'update',
                                assignments    => ( $vals->{t} == 7 ? { t => 7 } : { qty => 3 } ),
                                predicate      => $E->eq( 'id', 10 ),
                                expected_count => 1,
                            )
                        )
                    );
                },
                "a graph child update of another tenant's line" => sub {
                    $_[0]->execute_graph(
                        $graph->(
                            $command->(
                                'lines',
                                operation      => 'update',
                                assignments    => { qty => 7 },
                                predicate      => $E->eq( 'id', 11 ),
                                expected_count => 1,
                            )
                        )
                    ) if $_[1]{t} == 7;
                },
                "a graph child delete of another tenant's line" => sub {
                    $_[0]->execute_graph(
                        $graph->(
                            $command->(
                                'lines',
                                operation      => 'delete',
                                predicate      => $E->eq( 'id', 11 ),
                                expected_count => 1,
                            )
                        )
                    ) if $_[1]{t} == 7;
                },
            );

            my %expected = ( 'an upsert' => 'query_enforcement_unsupported_operation' );
            for my $write ( sort keys %run ) {
                $reset->();
                my $done = eval { $run{$write}->( $engine->(), \%bad ); 1 };
                my $code = code($@);
                my $qty  = $dbh->selectrow_array("SELECT qty FROM $tables{lines} WHERE id = 11");
                ok(
                    !$done && "@{ $outside->() }" eq '2 11' && ( $qty // 0 ) == 2,
                    "$label: $write is refused"
                ) or diag( $done ? 'it ran' : $code );
                next if $write =~ /another tenant/;

                $reset->();
                eval { $run{$write}->( $engine->(), \%row ); 1 };
                is( code($@), $expected{$write} // 'ok', "$label: $write inside the limit" );
            }

            # Reference to own vs other tenant's account.
            my %refers = map {
                my $account = $_;
                $reset->();
                eval { $engine->()->execute_write( $root->( account_id => $account ) ) };
                ( $account => code($@) );
            } 80, 70;
            is_deeply( \%refers, { 80 => 'ok', 70 => 'cardinality_mismatch' }, "$label: a reference" );

            next if $label =~ /two columns/;
            my $owner = $engine->( owned => 1 );
            next unless $owner->adapter->write_capabilities->{owned_set_sync};
            $reset->();
            my $graph_of_one = $graph->(
                $command->(
                    'lines',
                    operation      => 'update',
                    assignments    => { qty => 5 },
                    predicate      => $E->eq( 'id', 10 ),
                    expected_count => 1,
                ),
                owned_sets => [
                    {
                        parent         => 'root',
                        relationship   => 'lines',
                        nodes          => ['line'],
                        delete_missing => JSON::PP::true,
                    }
                ],
            );
            ok( eval { $owner->execute_graph($graph_of_one); 1 }, "$label: an owned set" )
              or diag( code($@) );
            is_deeply(
                $dbh->selectcol_arrayref("SELECT id FROM $tables{lines} ORDER BY id"),
                [ 10, 11 ],
                "$label: the rest of an owned set keeps another tenant's line"
            );
        }

        $dbh->do("DROP TABLE $tables{$_}") for qw(orders lines accounts);
    };
}

done_testing;
