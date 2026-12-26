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

# A domain limited on a tenant column by more than an id list (an id list with
# <>, NOT, >, an OR) keeps every write inside the whole limit: no update moves a
# row, and no insert, upsert or graph child puts one, where the limit does not
# reach.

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

sub code {
    my ($error) = @_;
    return 'ok' if $error eq '';
    return blessed($error) && $error->isa('Selecto::Error') ? $error->code : "died: $error";
}

sub relation {
    my ( $table, @columns ) = @_;
    return {
        source_table => $table,
        primary_key  => 'id',
        fields       => [@columns],
        columns      => { map { ( $_ => { type => 'integer' } ) } @columns },
        associations => {},
    };
}

sub writes {
    my (@columns) = @_;
    return (
        operations => {
            insert => { enabled => 1 },
            update =>
              { enabled => 1, bulk => 1, expected_cardinality => 'many' },
            delete => { enabled => 1 },
            upsert => { enabled => 1, conflict_targets => [ ['id'] ] },
        },
        fields =>
          { map { ( $_ => { insertable => 1, updatable => 1 } ) } @columns },
    );
}

# $limited is the column the limit is on: the tenant_field, the same one with
# writes.scope.tenant, or the site of a two-column domain.
sub domain {
    my ( $tables, $kind, $limit, %options ) = @_;
    my %declared = (
        tenant_field => { tenant_field => 't' },
        scope        => { tenant_field => 't' },
        site         => { tenant_field => 't' },
    );
    my %scope = (
        tenant_field => {},
        scope => { scope => { tenant => { field => 't' } } },
        site  => { scope => { tenant => { field => 's' } } },
    );
    my $line = {
        schema_version => 1,
        name           => 'Lines',
        schemas        => {},
        joins          => {},
        source         => {
            %{ relation( $tables->{lines}, qw(id order_id t s qty) ) },
            tenant_field => 't'
        },
        writes => { writes(qw(id order_id t s qty)), %{ $scope{$kind} } },
    };
    return Selecto::Domain->parse(
        {
            schema_version => 1,
            name           => 'Orders',
            schemas        => {
                account => {
                    %{ relation( $tables->{accounts}, 'id', $kind eq 'site' ? 's' : 't' ) },
                    tenant_field => $kind eq 'site' ? 's' : 't'
                }
            },
            joins          => {},
            source         => {
                %{ relation( $tables->{orders}, qw(id t s total account_id) ) },
                %{ $declared{$kind} }
            },
            writes => {
                writes(qw(id t s total account_id)),
                constraints => {
                    foreign_keys => {
                        account_id => {
                            references => {
                                relation     => $tables->{accounts},
                                field        => 'id',
                                tenant_field => $kind eq 'site' ? 's' : 't'
                            }
                        }
                    }
                },
                relationships => {
                    lines => {
                        writable    => 1,
                        ownership   => 'owned',
                        parent_key  => 'id',
                        child_key   => 'order_id',
                        allowed_ops => [qw(insert update delete)],
                        domain      => $line,
                        (
                            $options{owned}
                            ? (
                                strategy        => 'sync',
                                identity_fields => ['id'],
                                delete_missing  => 1
                              )
                            : ()
                        ),
                    }
                },
                %{ $scope{$kind} }
            },
        }
    )->with_required_predicate($limit);
}

# Limits that admit 8, all but the last three 9 too, and not 7. One id settles
# the tenant of a child or a reference, whatever the other conditions are.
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
            $dbh->do("CREATE TABLE $tables{orders} (id INTEGER PRIMARY KEY, t INTEGER, s INTEGER, total INTEGER, account_id INTEGER)");
            $dbh->do("CREATE TABLE $tables{accounts} (id INTEGER PRIMARY KEY, t INTEGER, s INTEGER)");
            $dbh->do("INSERT INTO $tables{accounts} VALUES (80, 8, 8), (70, 7, 7)");
            $dbh->do("CREATE TABLE $tables{lines} (id INTEGER PRIMARY KEY, order_id INTEGER, t INTEGER, s INTEGER, qty INTEGER)");
            $dbh->do("INSERT INTO $tables{orders} VALUES (1, 8, 8, 10, NULL), (2, 7, 7, 20, NULL)");
            $dbh->do("INSERT INTO $tables{lines} VALUES (10, 1, 8, 8, 1), (11, 1, 7, 7, 2)");
        };
        my $outside = sub {
            my ($c) = @_;
            return [
                map {
                    @{ $dbh->selectcol_arrayref(
                            "SELECT id FROM $tables{$_} WHERE $c = 7 ORDER BY id") }
                } qw(orders lines)
            ];
        };
        my $command = sub {
            Selecto::Write::Command->new( relation => $tables{ $_[0] }, @_[ 1 .. $#_ ] );
        };

        for my $kind (qw(tenant_field scope site)) {
            my $c      = $kind eq 'site' ? 's' : 't';
            my %row    = ( t => 8, s => 8 );
            my %bad    = ( %row, $c => 7 );
            my %limits = limits($c);
            my %scope  = $kind eq 'tenant_field' ? () : ( scope => { tenant => 8 } );
            for my $label ( sort keys %limits ) {
                my $engine = sub {
                    Selecto::Engine->new(
                        domain  => domain( \%tables, $kind, $limits{$label}, @_ ),
                        adapter => Selecto->adapter( $name => ( dbh => $dbh ) ),
                        %scope
                    );
                };
                my $root = sub {
                    $command->(
                        'orders',
                        operation      => 'update',
                        assignments    => {@_},
                        predicate      => $E->eq( 'id', 1 ),
                        expected_count => 1
                    );
                };
                my $graph = sub {
                    my ( $child, %options ) = @_;
                    return Selecto::Write::Graph->new(
                        %options,
                        nodes => [
                            { id => 'root', command => $root->( total => 11 ) },
                            {
                                id      => 'line',
                                command => $child,
                                bindings =>
                                  [ { from => 'root', key => 'id', field => 'order_id' } ]
                            }
                        ]
                    );
                };
                my %run = (
                    'an update' => sub {
                        $_[0]->execute_write( $root->( $c => $_[1]{$c} ) );
                    },
                    'a bulk update' => sub {
                        $_[0]->execute_write(
                            $command->(
                                'orders',
                                operation      => 'update',
                                assignments    => { $c => $_[1]{$c} },
                                predicate      => $E->gt( 'id', 0 ),
                                expected_count => undef
                            )
                        );
                    },
                    'an insert' => sub {
                        $_[0]->execute_write(
                            $command->(
                                'orders',
                                operation   => 'insert',
                                assignments => { id => 5, total => 1, %{ $_[1] } }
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
                                    conflict_target      => ['id'],
                                    upsert_update_fields => [$c]
                                }
                            )
                        );
                    },
                    'a batch' => sub {
                        $_[0]->execute_batch(
                            Selecto::Write::Batch->new( $root->( $c => $_[1]{$c} ) ) );
                    },
                    'a graph root update' => sub {
                        $_[0]->execute_graph(
                            Selecto::Write::Graph->new(
                                nodes => [
                                    { id => 'root', command => $root->( $c => $_[1]{$c} ) }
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
                                    expected_count => 1
                                )
                            )
                        );
                    },
                    'a graph child update' => sub {
                        $_[0]->execute_graph(
                            $graph->(
                                $command->(
                                    'lines',
                                    operation      => 'update',
                                    assignments    => { $c => $_[1]{$c} },
                                    predicate      => $E->eq( 'id', 10 ),
                                    expected_count => 1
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
                                    expected_count => 1
                                )
                            )
                        ) if $_[1]{$c} == 7;
                    },
                    "a graph child delete of another tenant's line" => sub {
                        $_[0]->execute_graph(
                            $graph->(
                                $command->(
                                    'lines',
                                    operation      => 'delete',
                                    predicate      => $E->eq( 'id', 11 ),
                                    expected_count => 1
                                )
                            )
                        ) if $_[1]{$c} == 7;
                    },
                );
                # What the limit admits is written, apart from the refusals that
                # a required predicate or a pinned column always meets, and a
                # graph child under a condition on a column of another row.
                my $listed   = $label !~ /\Aonly/;
                my %expected = ( 'an upsert' => 'query_enforcement_unsupported_operation' );
                for my $write ( keys %run ) {
                    $expected{$write} //= 'missing_tenant_scope'
                      if $kind eq 'site' && !$listed
                      || $kind ne 'scope' && $label =~ /two columns/ && $write =~ /graph child/;
                }
                for my $write ( sort keys %run ) {
                    $reset->();
                    my $done = eval { $run{$write}->( $engine->(), \%bad ); 1 };
                    my $code = code($@);
                    my $qty  = $dbh->selectrow_array(
                        "SELECT qty FROM $tables{lines} WHERE id = 11");

                    # Any number of rows may be none: no row has that tenant already.
                    $done = 0 if $write eq 'a bulk update';
                    ok(
                        !$done && "@{ $outside->($c) }" eq '2 11' && ( $qty // 0 ) == 2,
                        "$kind, $label: $write is refused"
                    ) or diag( $done ? 'it ran' : $code );
                    next if $write =~ /another tenant/;

                    $reset->();
                    eval { $run{$write}->( $engine->(), \%row ); 1 };
                    is( code($@), $expected{$write} // 'ok',
                        "$kind, $label: $write inside the limit" );
                }
                next if $kind eq 'scope' || $kind eq 'site' && !$listed;

                # A reference to another tenant's row, and to one of the same.
                my %refers = map {
                    my $account = $_;
                    $reset->();
                    eval { $engine->()->execute_write( $root->( account_id => $account ) ) };
                    ( $account => code($@) );
                } 80, 70;
                my $told = $label =~ /\A(?:two lists|one id)/;
                is_deeply(
                    \%refers,
                    {
                        80 => $told ? 'ok' : 'missing_tenant_scope',
                        70 => $told ? 'cardinality_mismatch' : 'missing_tenant_scope'
                    },
                    "$kind, $label: a reference"
                );
                next if $kind eq 'site';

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
                        expected_count => 1
                    ),
                    owned_sets => [
                        {
                            parent         => 'root',
                            relationship   => 'lines',
                            nodes          => ['line'],
                            delete_missing => JSON::PP::true
                        }
                    ]
                );
                ok( eval { $owner->execute_graph($graph_of_one); 1 }, "$label: an owned set" )
                  or diag( code($@) );
                is_deeply(
                    $dbh->selectcol_arrayref("SELECT id FROM $tables{lines} ORDER BY id"),
                    [ 10, 11 ],
                    "$label: the rest of an owned set keeps another tenant's line"
                );
            }
        }
        $dbh->do("DROP TABLE $tables{$_}") for qw(orders lines accounts);
    };
}

done_testing;
