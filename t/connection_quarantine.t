use 5.034;
use strict;
use warnings;
use Test::More;
use Scalar::Util qw(blessed refaddr);
use DBI          ();
use Selecto;
use Selecto::QueryBudget ();
use lib 't/lib';
use TestSelecto;

plan skip_all => 'DBD::SQLite is not installed'
  unless eval { require DBD::SQLite; 1 };

{

    package Quarantine::Interrupt;
    use overload
      'bool'   => sub { 0 },
      '""'     => sub { 'synthetic interruption' },
      fallback => 1;
}

sub caught {
    my ($work) = @_;
    return eval { $work->(); 1 } ? undef : $@;
}

sub statement {
    my ($name) = @_;
    return Selecto::Statement->new(
        sql          => 'SELECT 1',
        params       => [],
        columns      => ['x'],
        adapter_name => $name
    );
}

sub refused {
    my ( $work, $label ) = @_;
    my $error = caught($work);
    isa_ok $error, 'Selecto::Error', $label;
    is eval { $error->code }, 'transaction_state_unsafe',
      "$label refuses unsafe state";
    is eval { $error->details->{reason} }, 'connection_quarantined',
      "$label requires a replacement handle";
}

sub assert_unusable {
    my ( $dbh, $adapter ) = @_;
    is $dbh->selectrow_array('SELECT 1'), 1,
      'failed disconnect really leaves the raw DBI handle active';
    my $domain = TestSelecto::people_domain();
    for my $name (qw(sqlite postgresql mysql mariadb duckdb)) {
        my $other = Selecto->adapter( $name => dbh => $dbh );
        my $engine =
          Selecto::Engine->new( domain => $domain, adapter => $other );
        my @operations = (
            [ 'query',  sub { $other->execute_query( statement($name) ) } ],
            [ 'stream', sub { $other->stream_query( statement($name) ) } ],
            [
                'compile',
                sub { $other->compile( $domain, $engine->query->select('id') ) }
            ],
            [ 'preview', sub { $other->preview_write(undef) } ],
            [ 'write',   sub { $other->execute_write_unsafe(undef) } ],
            [ 'batch',   sub { $other->execute_batch_unsafe(undef) } ],
            [ 'graph',   sub { $other->execute_graph_unsafe(undef) } ],
            [
                'budget',
                sub { $other->begin_query_budget( timeout_ms => 1000 ) }
            ],
            [
                'engine query',
                sub { $engine->all( $engine->query->select('id') ) }
            ],
        );
        refused( $_->[1], "$name $_->[0]" ) for @operations;
    }
    refused( sub { $adapter->execute_query_unsafe( statement('sqlite') ) },
        'explicit unsafe SQLite read' );
    refused( sub { $adapter->introspect_schema }, 'schema discovery' );

    # Cleanup remains host-owned, even though the SDK cannot reuse this handle.
    $dbh->do('ROLLBACK') unless $dbh->sqlite_get_autocommit;
    refused(
        sub { $adapter->execute_query( statement('sqlite') ) },
        'raw rollback cannot revive a discarded handle'
    );
}

for my $source (qw(budget stream)) {
    for my $disconnect (qw(throws false)) {
        subtest "$source quarantine survives disconnect $disconnect" => sub {
            my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
                { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
            my $adapter   = Selecto->adapter( sqlite => dbh => $dbh );
            my $primary   = bless {}, 'Quarantine::Interrupt';
            my $secondary = Selecto::Error->new(
                code    => 'future_disconnect_refusal',
                message => 'synthetic disconnect failure'
            );
            my ( $resource, $sth );
            if ( $source eq 'budget' ) {
                $resource = $adapter->begin_query_budget( timeout_ms => 10000 );
            }
            else {
                $sth = $dbh->prepare('SELECT 1 UNION ALL SELECT 2');
                $sth->execute;
                $resource = Selecto::Stream->new(
                    sth             => $sth,
                    dbh             => $dbh,
                    columns         => ['x'],
                    types           => ['integer'],
                    decode          => sub { $_[0] },
                    normalize_error =>
                      sub { $adapter->normalize_error( $_[0] ) }
                );
                $sth->{Callbacks} = { finish => sub { die $primary } };
            }
            my ( $disconnects, $during ) = (0);
            $dbh->{Callbacks} = {
                sqlite_progress_handler => sub { die $primary },
                disconnect              => sub {
                    ++$disconnects;
                    $during = caught(
                        sub { $adapter->execute_query( statement('sqlite') ) }
                    );
                    die $secondary if $disconnect eq 'throws';
                    undef
                      $_;  # DBI callback replaces the actual disconnect result.
                    return 0;
                },
            };
            my $error = caught( sub { $resource->close } );
            is refaddr($error), refaddr($primary),
              'the primary false-valued native error keeps its identity';
            is eval { $during->details->{reason} }, 'connection_quarantined',
              'SDK reuse already refuses inside disconnect callback';
            is $disconnects, 1, 'disconnect attempted once';
            $resource->close;
            is $disconnects, 1,
              'repeated close does not retry uncertain cleanup';
            $dbh->{Callbacks} = {};
            $sth->{Callbacks} = {} if $sth;
            assert_unusable( $dbh, $adapter );
            $sth->finish if $sth;
            $dbh->disconnect;
        };
    }
}

for my $explicit_dbh ( 0, 1 ) {
    subtest
      'an already open stream cannot fetch after quarantine, explicit dbh='
      . $explicit_dbh => sub {
        my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
            { RaiseError => 1, PrintError => 0 } );
        my $adapter = Selecto->adapter( sqlite => dbh => $dbh );
        my $sth     = $dbh->prepare('SELECT 1 UNION ALL SELECT 2');
        $sth->execute;
        my $stream = Selecto::Stream->new(
            sth => $sth,
            ( $explicit_dbh ? ( dbh => $dbh ) : () ),
            columns         => ['x'],
            types           => ['integer'],
            decode          => sub { $_[0] },
            normalize_error => sub { $adapter->normalize_error( $_[0] ) }
        );
        my $guard = $adapter->begin_query_budget( timeout_ms => 10000 );
        $dbh->{Callbacks} = {
            sqlite_progress_handler => sub { die 'synthetic restore failure' },
            disconnect              => sub { undef $_; return 0 }
        };
        caught( sub { $guard->close } );
        $dbh->{Callbacks} = {};
        refused( sub { $stream->next }, 'existing stream fetch' );
        ok $stream->closed, 'refused stream finishes its pending statement';
        $dbh->disconnect;
      };
}

subtest
'budget teardown after a discarded stream neither restores nor disconnects again'
  => sub {
    my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
        { RaiseError => 1, PrintError => 0 } );
    my $adapter = Selecto->adapter( sqlite => dbh => $dbh );
    my $guard   = $adapter->begin_query_budget( timeout_ms => 10000 );
    my $sth     = $dbh->prepare('SELECT 1');
    $sth->execute;
    my $stream = Selecto::Stream->new(
        sth             => $sth,
        columns         => ['x'],
        types           => ['integer'],
        decode          => sub { $_[0] },
        normalize_error => sub { $adapter->normalize_error( $_[0] ) }
    );
    my ( $restores, $disconnects ) = ( 0, 0 );
    $sth->{Callbacks} = { finish => sub { die 'synthetic finish failure' } };
    $dbh->{Callbacks} = {
        sqlite_progress_handler => sub { ++$restores; return },
        disconnect => sub { ++$disconnects; undef $_; return 0 },
    };
    my $error = caught( sub { $stream->close } );
    is $error->code, 'stream_cleanup_failed', 'stream failure remains visible';
    $guard->close;
    is $restores, 0,
      'a discarded connection does not receive deadline restoration SQL';
    is $disconnects, 1,
      'related resource cleanup does not retry a failed disconnect';
    refused(
        sub { $adapter->execute_query( statement('sqlite') ) },
        'discard remains permanent after budget close'
    );
    $sth->{Callbacks} = {};
    $dbh->{Callbacks} = {};
    $sth->finish;
    $dbh->disconnect;
  };

done_testing;
