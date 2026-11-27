use 5.034;
use strict;
use warnings;
use Test::More;
use Scalar::Util qw(refaddr);
use DBI          ();
use Selecto;
use Selecto::Stream             ();
use Selecto::PostgreSQL::Stream ();

plan skip_all => 'DBD::SQLite is not installed'
  unless eval { require DBD::SQLite; 1 };

{

    package BackendQuarantine::Interrupt;
    use overload
      'bool'   => sub { 0 },
      '""'     => sub { 'synthetic cleanup interruption' },
      fallback => 1;

    package BackendQuarantine::Statement;
    sub finish { die $_[0]{failure}; }

    package BackendQuarantine::MySQL;
    use parent 'Selecto::MySQL';
    sub _control { die $_[0]{cleanup_failure}; }

    package BackendQuarantine::MariaDB;
    use parent 'Selecto::MariaDB';
    sub _control { die $_[0]{cleanup_failure}; }

    package BackendQuarantine::DuckDB;
    use parent 'Selecto::DuckDB';
    sub _rollback_transaction { die $_[0]{cleanup_failure}; }
}

sub caught {
    my ($work) = @_;
    return eval { $work->(); 1 } ? undef : $@;
}

for my $backend (qw(MySQL MariaDB DuckDB)) {
    for my $disconnect (qw(throws false)) {
        subtest "$backend unpublished stream with disconnect $disconnect" =>
          sub {
            my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
                { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
            my $first  = bless {}, 'BackendQuarantine::Interrupt';
            my $second = Selecto::Error->new(
                code    => 'future_finish_refusal',
                message => 'synthetic finish failure'
            );
            my $class   = "BackendQuarantine::$backend";
            my $adapter = $class->new( dbh => $dbh, cleanup_failure => $first );
            my $stream  = Selecto::Stream->new(
                sth => bless(
                    { failure => $second },
                    'BackendQuarantine::Statement'
                ),
                dbh             => $dbh,
                columns         => [],
                types           => [],
                decode          => sub { $_[0] },
                normalize_error => sub { $adapter->normalize_error( $_[0] ) }
            );
            my $disconnects = 0;
            $dbh->{Callbacks} = {
                disconnect => sub {
                    ++$disconnects;
                    die 'synthetic disconnect failure'
                      if $disconnect eq 'throws';
                    undef $_;
                    return 0;
                }
            };
            my $error = caught(
                sub {
                    if ( $backend eq 'DuckDB' ) {
                        $adapter->_end_read_transaction($stream);
                    }
                    else { die $adapter->_finish_read($stream); }
                }
            );
            is refaddr($error), refaddr($first),
              'transaction cleanup failure retains primary identity';
            ok $stream->closed, 'unpublished stream finishes before return';
            is $disconnects, 1,
              'combined cleanup failures attempt disconnect only once';
            $dbh->{Callbacks} = {};
            is $dbh->selectrow_array('SELECT 1'), 1,
              'failed disconnect leaves an actually usable raw handle';
            my $refusal = caught(
                sub {
                    $adapter->execute_query(
                        Selecto::Statement->new(
                            sql          => 'SELECT 1',
                            params       => [],
                            columns      => ['x'],
                            adapter_name => $adapter->name
                        )
                    );
                }
            );
            isa_ok $refusal, 'Selecto::Error';
            is eval { $refusal->code }, 'transaction_state_unsafe',
              'SDK refuses the discarded connection';
            is eval { $refusal->details->{reason} }, 'connection_quarantined',
              'failure requires a replacement handle';
            $dbh->disconnect;
          };
    }
}

subtest 'discarded PostgreSQL cursor cannot return an already buffered row' =>
  sub {
    my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
        { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
    my $sqlite = Selecto->adapter( sqlite => dbh => $dbh );
    my $budget = $sqlite->begin_query_budget( timeout_ms => 10000 );
    $dbh->{Callbacks} = {
        sqlite_progress_handler => sub { die 'synthetic restoration failure'; },
        disconnect              => sub { undef $_; return 0; },
    };
    caught( sub { $budget->close } );
    my @events;
    $dbh->{Callbacks} = {
        prepare => sub { push @events, 'unexpected prepare';   return; },
        do      => sub { push @events, 'unexpected statement'; return; },
    };
    my $key     = refaddr($dbh);
    my $adapter = Selecto->adapter( postgresql => dbh => $dbh );
    my $seen;

    # The buffer and ownership are those of an open server cursor. Its next
    # call must refuse before delivering a buffered value or sending FETCH.
    my $stream = bless {
        adapter    => $adapter,
        dbh        => $dbh,
        key        => $key,
        scope      => 'own',
        closed     => 0,
        buffer     => [ [7] ],
        began      => 1,
        on_failure => sub { $seen = $_[0]; },
      },
      'Selecto::PostgreSQL::Stream';
    $Selecto::PostgreSQL::Stream::OWNED{$key}     = 1;
    $Selecto::PostgreSQL::Stream::STREAMING{$key} = 'synthetic_cursor';
    my $error = caught( sub { $stream->next } );
    isa_ok $error, 'Selecto::Error';
    is eval { $error->details->{reason} }, 'connection_quarantined',
      'buffered rows respect discard';
    ok defined($seen) && refaddr($seen) == refaddr($error),
      'owning transaction receives the same stream failure';
    ok $stream->closed, 'discard refusal closes the cursor';
    ok !exists( $Selecto::PostgreSQL::Stream::OWNED{$key} ),
      'owned connection lease is released';
    ok !exists( $Selecto::PostgreSQL::Stream::STREAMING{$key} ),
      'active stream record is released';
    is_deeply \@events, [],
      'discarded cursor never sends FETCH or transaction-control SQL';
    caught( sub { $stream->close } );
    $dbh->{Callbacks} = {};
    $dbh->disconnect;
  };

done_testing;
