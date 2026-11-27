use 5.034;
use strict;
use warnings;
use Test::More;
use Scalar::Util qw(refaddr);
use Selecto;
use Selecto::PostgreSQL::Stream;
use lib 't/lib';
use TestPostgreSQL ();

{

    package CursorCleanup::HostError;
    use overload '""' => sub { 'synthetic cursor interruption' }, fallback => 1;

    package CursorCleanup::FalseHostError;
    use overload
      'bool'   => sub { 0 },
      '""'     => sub { 'false cursor interruption' },
      fallback => 1;

    package CursorCleanup::Statement;

    sub execute {
        my ($self) = @_;
        push @{ $self->{dbh}{events} }, 'fetch';
        die $self->{dbh}{fetch_error} if exists $self->{dbh}{fetch_error};
        return 1;
    }
    sub fetchall_arrayref { return [ [7] ]; }
    sub err               { return undef; }

    sub finish {
        push @{ $_[0]{dbh}{events} }, 'finish';
        die $_[0]{dbh}{declaration_error}
          if exists $_[0]{dbh}{declaration_error};
        return 1;
    }

    package CursorCleanup::Handle;

    sub new {
        my $class = shift;
        return bless { Active => 1, AutoCommit => 1, events => [], @_ }, $class;
    }

    sub begin_work {
        my ($self) = @_;
        push @{ $self->{events} }, 'begin';
        $self->{AutoCommit} = 0;
        die $self->{begin_error} if exists $self->{begin_error};
        return 1;
    }
    sub prepare { return bless { dbh => $_[0] }, 'CursorCleanup::Statement'; }

    sub pg_ping {
        die $_[0]{ping_error} if exists $_[0]{ping_error};
        return 3;
    }

    sub selectrow_array {
        push @{ $_[0]{events} }, 'check';
        die $_[0]{check_error} if exists $_[0]{check_error};
        return 1;
    }

    sub rollback {
        my ($self) = @_;
        push @{ $self->{events} }, 'rollback';
        die $self->{rollback_error} if exists $self->{rollback_error};
        $self->{AutoCommit} = 1;
        return 1;
    }

    sub disconnect {
        push @{ $_[0]{events} }, 'disconnect';
        $_[0]{Active} = 0;
        return 1;
    }
    sub state  { return ''; }
    sub errstr { return ''; }

    package CursorCleanup::Adapter;
    use Mojo::Base 'Selecto::PostgreSQL';
    sub _read_guard_scope        { return $_[0]{scope} // 'own'; }
    sub _admit_hand_built        { return; }
    sub _refuse_hand_built_write { return; }
    sub _pg_require_utf8         { return; }
    sub _pg_begin_read           { return; }
    sub _execute_statement       { return 1; }
    sub _column_types            { return 'integer'; }

    package CursorCleanup::IdentityHandle;
    our @ISA = ('CursorCleanup::Handle');
    sub isa { return $_[1] eq 'DBI::db' || $_[0]->SUPER::isa( $_[1] ); }
}

sub caught {
    my ($work) = @_;
    return eval { $work->(); 1 } ? undef : $@;
}

sub open_stream {
    my ($dbh) = @_;
    return Selecto::PostgreSQL::Stream->new(
        adapter => CursorCleanup::Adapter->new(
            dbh   => $dbh,
            scope => $dbh->{host_owned} ? 'host' : 'own'
        ),
        statement => Selecto::Statement->new(
            sql          => 'SELECT 7',
            params       => [],
            columns      => ['id'],
            adapter_name => 'postgresql'
        ),
    );
}

my @errors = (
    bless( {}, 'CursorCleanup::HostError' ),
    bless( {}, 'CursorCleanup::FalseHostError' ),
    Selecto::Error->new(
        code    => 'future_cursor_refusal',
        message => 'synthetic refusal'
    ),
);

subtest 'owned cursor cleanup preserves native failures after quarantine' =>
  sub {
    for my $phase (qw(rollback check ping)) {
        for my $error (@errors) {
            my $dbh    = CursorCleanup::Handle->new;
            my $stream = open_stream($dbh);
            $dbh->{ $phase . '_error' } = $error;
            my $failure = caught( sub { $stream->close } );
            is refaddr($failure), refaddr($error),
              "$phase preserves " . ref($error);
            ok $stream->closed && !$dbh->{Active},
              "$phase returns only after quarantining the connection";
            is scalar( grep { $_ eq 'disconnect' } @{ $dbh->{events} } ), 1,
              "$phase disconnects once";
            ok !exists( $Selecto::PostgreSQL::Stream::OWNED{ refaddr($dbh) } )
              && !
              exists(
                $Selecto::PostgreSQL::Stream::STREAMING{ refaddr($dbh) } ),
              "$phase releases local cursor ownership";
            $stream->close;
            is scalar( grep { $_ eq 'disconnect' } @{ $dbh->{events} } ), 1,
              "$phase close remains idempotent";
        }
    }
  };

subtest 'primary cursor failure wins after rollback failure' => sub {
    for my $primary (@errors) {
        my $dbh    = CursorCleanup::Handle->new;
        my $stream = open_stream($dbh);
        $dbh->{fetch_error}    = $primary;
        $dbh->{rollback_error} = $errors[1];
        my $failure = caught( sub { $stream->next } );
        is refaddr($failure), refaddr($primary),
          'primary fetch exception retains its identity';
        ok $stream->closed && !$dbh->{Active},
          'primary exception returns after cleanup and quarantine';
        is scalar( grep { $_ eq 'rollback' } @{ $dbh->{events} } ), 1,
          'failed rollback is not replayed';
    }
};

subtest 'interrupted owned BEGIN cannot leave a reusable transaction' => sub {
    for my $primary (@errors) {
        for my $cleanup_error ( undef, $errors[1] ) {
            my $dbh = CursorCleanup::Handle->new(
                begin_error => $primary,
                defined($cleanup_error)
                ? ( rollback_error => $cleanup_error )
                : ()
            );
            my $failure = caught( sub { open_stream($dbh) } );
            is refaddr($failure), refaddr($primary),
              'BEGIN interruption keeps its native identity';
            ok $dbh->{AutoCommit} || !$dbh->{Active},
              'BEGIN interruption returns only after rollback or quarantine';
            is scalar( grep { $_ eq 'rollback' } @{ $dbh->{events} } ), 1,
              'interrupted BEGIN is rolled back once';
            is scalar( grep { $_ eq 'disconnect' } @{ $dbh->{events} } ),
              defined($cleanup_error) ? 1 : 0,
              'failed BEGIN cleanup quarantines an uncertain connection';
        }
    }
};

subtest 'declaration cleanup retains its primary native error' => sub {
    for my $primary (@errors) {
        my $dbh = CursorCleanup::Handle->new(
            declaration_error => $primary,
            rollback_error    => $errors[1]
        );
        my $failure = caught( sub { open_stream($dbh) } );
        is refaddr($failure), refaddr($primary),
          'declaration failure takes precedence over rollback failure';
        ok !$dbh->{Active},
          'declaration failure returns after quarantining its connection';
        is scalar( grep { $_ eq 'rollback' } @{ $dbh->{events} } ), 1,
          'declaration cleanup attempts rollback once';
    }
};

subtest 'raw driver strings retain the existing typed cleanup boundary' => sub {
    for my $phase (qw(rollback check)) {
        my $dbh    = CursorCleanup::Handle->new;
        my $stream = open_stream($dbh);
        $dbh->{ $phase . '_error' } = 'synthetic driver cleanup diagnostic';
        my $failure = caught( sub { $stream->close } );
        is $failure->code, 'stream_cleanup_failed',
          "$phase still returns the existing driver refusal";
        ok $failure->details->{connection_closed},
          "$phase still reports connection quarantine";
        unlike "$failure", qr/synthetic driver/,
          "$phase keeps the raw driver diagnostic private";
    }
};

subtest 'a failed final host state check stays visible and host-owned' => sub {
    for my $error ( @errors, 'synthetic driver ping diagnostic' ) {
        my $dbh =
          CursorCleanup::Handle->new( AutoCommit => 0, host_owned => 1 );
        my $stream = open_stream($dbh);
        $dbh->{ping_error} = $error;
        my $failure = caught( sub { $stream->close } );
        if ( ref($error) ) {
            is refaddr($failure), refaddr($error),
              'host final state check preserves ' . ref($error);
        }
        else {
            is $failure, undef,
              'raw driver ping retains the existing host-state behavior';
        }
        ok $stream->closed, 'the local cursor reference is released';
        ok $dbh->{Active} && !$dbh->{AutoCommit},
          'the host retains its transaction';
        is
          scalar( grep { $_ eq 'rollback' || $_ eq 'disconnect' }
              @{ $dbh->{events} } ), 0,
          'host-state interruption does not end the host transaction';
    }
};

subtest 'native transaction identity discovery preserves false host errors' =>
  sub {
    for my $error (@errors) {
        my $dbh = CursorCleanup::IdentityHandle->new(
            AutoCommit  => 0,
            Driver      => { Name => 'Pg' },
            check_error => $error
        );
        my $adapter = Selecto::PostgreSQL->new( dbh => $dbh );
        my $failure = caught( sub { $adapter->edit_transaction_identity } );
        is refaddr($failure), refaddr($error),
          'identity discovery preserves ' . ref($error);
    }
  };

subtest
  'native PostgreSQL admission and rollback callbacks retain ownership' => sub {
    plan skip_all => 'SELECTO_PERL_TEST_POSTGRES_URL is not set'
      unless TestPostgreSQL->configured;
    plan skip_all => 'DBD::Pg is not installed'
      unless eval { require DBD::Pg; 1 };
    for my $after_begin ( 0, 1 ) {
        my $dbh       = TestPostgreSQL->connect( PrintWarn => 0 );
        my $host      = bless {}, 'CursorCleanup::FalseHostError';
        my $rollbacks = 0;
        $dbh->{Callbacks} = {
            begin_work => sub {
                my ($handle) = @_;
                if ($after_begin) {
                    local $handle->{Callbacks} = {};
                    $handle->begin_work;
                }
                die $host;
            },
            rollback => sub { ++$rollbacks; return; },
        };
        my $adapter   = Selecto::PostgreSQL->new( dbh => $dbh );
        my $statement = Selecto::Statement->new(
            sql          => 'SELECT 7',
            params       => [],
            columns      => ['id'],
            adapter_name => 'postgresql'
        );
        my $error =
          caught( sub { $adapter->stream_query( $statement, bounded => 1 ) } );
        is refaddr($error), refaddr($host),
          'native interrupted BEGIN retains its exception';
        ok $dbh->{Active} && $dbh->{AutoCommit},
          'rollback ends interrupted admission before reuse';
        is $rollbacks, 1,
          'native interrupted admission rolls back exactly once';
        $dbh->{Callbacks} = {};
        is $dbh->selectrow_array('SELECT 8'), 8,
          'the actual PostgreSQL connection is reusable';
        is $dbh->{ActiveKids}, 0,
          'interrupted admission leaves no active statement';
        $dbh->disconnect;
    }
    my $dbh       = TestPostgreSQL->connect( PrintWarn => 0 );
    my $host      = bless {}, 'CursorCleanup::FalseHostError';
    my $adapter   = Selecto::PostgreSQL->new( dbh => $dbh );
    my $statement = Selecto::Statement->new(
        sql          => 'SELECT 7',
        params       => [],
        columns      => ['id'],
        adapter_name => 'postgresql'
    );
    my $stream    = $adapter->stream_query( $statement, bounded => 1 );
    my $rollbacks = 0;
    $dbh->{Callbacks} = { rollback => sub { ++$rollbacks; die $host; } };
    my $error = caught( sub { $stream->close } );
    is refaddr($error), refaddr($host),
      'native rollback interruption retains its exception';
    ok $stream->closed && !$dbh->{Active},
      'uncertain native rollback disconnects before returning';
    is $rollbacks, 1, 'native rollback is never replayed';
  };

done_testing;
