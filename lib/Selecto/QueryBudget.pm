package Selecto::QueryBudget;

use Selecto::DieScope ();
use 5.034;
use strict;
use warnings;
use Scalar::Util     qw(blessed refaddr weaken);
use Time::HiRes      qw(clock_gettime CLOCK_MONOTONIC sleep);
use Selecto::Error   ();
use Selecto::Adapter ();

my %ACTIVE;
my $SERIAL = 0;
sub _now { clock_gettime(CLOCK_MONOTONIC) }

# A statement that sets a transaction-scoped statement_timeout of the stricter of $limit
# milliseconds and the current setting (0 is none), and returns the setting it replaced.
# $limit is SQL: a placeholder or a validated integer. The subquery is evaluated first,
# so it reads the setting in force before this statement changes it.
sub _transaction_timeout_sql {
    my ($limit) = @_;
    return
q{SELECT current_ceiling.prior, pg_catalog.set_config('statement_timeout', }
      . q{CAST(CASE WHEN current_ceiling.ms OPERATOR(pg_catalog.>) 0 AND current_ceiling.ms OPERATOR(pg_catalog.<) }
      . qq{CAST($limit AS pg_catalog.int8) THEN current_ceiling.ms ELSE CAST($limit AS pg_catalog.int8) END AS pg_catalog.text) }
      . q{OPERATOR(pg_catalog.||) 'ms', true) }
      . q{FROM (}
      . _timeout_setting_sql()
      . q{) AS current_ceiling};
}

# current_setting emits PostgreSQL's normalized duration (0, ms, s, min, h,
# d). Parsing that duration avoids scanning the pg_settings view. OFFSET 0
# keeps the prior value fixed before set_config changes it in the outer query.
sub _timeout_setting_sql {
    return
q{SELECT prior, CAST(EXTRACT(EPOCH FROM CAST(prior AS pg_catalog.interval)) }
      . q{OPERATOR(pg_catalog.*) 1000 AS pg_catalog.int8) AS ms FROM }
      . q{(SELECT pg_catalog.current_setting('statement_timeout') AS prior OFFSET 0) AS setting OFFSET 0};
}
use constant TRANSACTION_TIMEOUT_SQL => _transaction_timeout_sql('$1');

sub supported {
    return Selecto::DieScope::selecto( \&supported,
        [ exists( $_[1]{dbh} ) ? $_[1]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $class, $adapter ) = @_;
    my $name = $adapter->name;
    my $dbh  = $adapter->dbh;
    return 0 unless eval { $dbh->isa('DBI::db') };
    my $native = $adapter->native_query_budget_supported;
    return $native ? 1 : 0 if defined($native);
    return $dbh->can('sqlite_progress_handler')
      && $dbh->can('sqlite_busy_timeout') ? 1 : 0
      if $name eq 'sqlite';
    return 1 if $name =~ /\A(?:postgresql|mysql|mariadb)\z/;
    return 0;
}

# Whether a budget is open on the handle.
sub active {
    my ( $class, $dbh ) = @_;
    return ref( $ACTIVE{ refaddr($dbh) // 0 } ) ? 1 : 0;
}

sub begin {
    return Selecto::DieScope::selecto( \&begin,
        [ exists( $_[1]{dbh} ) ? $_[1]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $class, $adapter, %options ) = @_;
    Selecto::Adapter::_assert_handle_usable( $adapter->dbh );
    my $ms = $options{timeout_ms};
    Selecto::Error->throw( 'invalid_query_budget',
        'query timeout must be a positive bounded integer' )
      unless defined($ms) && !ref($ms) && "$ms" =~ /\A[1-9]\d{0,8}\z/;
    Selecto::Error->throw( 'query_budget_unsupported',
        'adapter cannot enforce a database query deadline' )
      unless $class->supported($adapter);
    Selecto::Error->throw( 'invalid_query_budget',
        'savepoint query budgets need PostgreSQL' )
      if $options{savepoint} && $adapter->name ne 'postgresql';
    my $dbh      = $adapter->dbh;
    my $identity = refaddr($dbh);
    Selecto::Error->throw( 'query_budget_busy',
        'database handle already has an active query budget' )
      if $ACTIVE{$identity};
    Selecto::Error->throw( 'query_budget_unavailable',
        'database handle requires recovery after a budget restore failure' )
      if $dbh->{private_selecto_query_budget_poisoned};

    # A savepoint budget is a read guard: it starts only on the host's healthy
    # transaction, never on an aborted one or beside a pending result, and it
    # refuses before it sends anything. Other PostgreSQL budgets still refuse
    # a pending asynchronous result, which their statements would disturb.
    if ( $options{savepoint} ) {
        Selecto::Error->throw( 'invalid_query_budget',
            'savepoint query budgets need an open transaction' )
          unless $adapter->_read_guard_scope eq 'host';
    }
    elsif ($adapter->name eq 'postgresql'
        && $adapter->can('_refuse_pending_result') )
    {
        $adapter->_refuse_pending_result;
    }
    my $self = bless {
        adapter  => $adapter,
        dbh      => $dbh,
        identity => $identity,
        deadline => _now() + $ms / 1000,
        closed   => 0,
        restore  => sub { }
    }, $class;
    $ACTIVE{$identity} = $self;
    weaken( $ACTIVE{$identity} );
    my $name = $adapter->name;
    my $ok   = eval {
        if ( $adapter->configure_query_budget( $ms, $self ) ) {

            # Selected adapter installed its native strategy explicitly.
        }
        elsif ( $name eq 'sqlite' ) {
            my $busy  = $dbh->sqlite_busy_timeout;
            my $prior = $adapter->query_budget_progress_handler;
            Selecto::Error->throw( 'invalid_query_budget',
                'configured SQLite progress handler is invalid' )
              if defined($prior)
              && ( ref($prior) ne 'HASH'
                || ref( $prior->{callback} ) ne 'CODE'
                || !defined( $prior->{opcodes} )
                || "$prior->{opcodes}" !~ /\A[1-9]\d{0,8}\z/ );
            $self->{restore} = sub {
                my $progress_ok = eval {
                    $dbh->sqlite_progress_handler(
                        $prior ? $prior->{opcodes}  : 0,
                        $prior ? $prior->{callback} : undef
                    );
                    1;
                };
                my $progress_error = $@;
                my $busy_ok    = eval { $dbh->sqlite_busy_timeout($busy); 1 };
                my $busy_error = $@;
                die $progress_error unless $progress_ok;
                die $busy_error     unless $busy_ok;
            };
            my $deadline = $self->{deadline};
            my $callback = $prior ? $prior->{callback} : undef;
            $dbh->sqlite_busy_timeout( $busy && $busy < $ms ? $busy : $ms );
            my $interval =
              $prior && $prior->{opcodes} < 1000 ? $prior->{opcodes} : 1000;
            $dbh->sqlite_progress_handler(
                $interval,
                sub {
                    return 1 if _now() >= $deadline;
                    return $callback ? Selecto::DieScope::host($callback) : 0;
                }
            );
        }
        elsif ( $options{savepoint} ) {

 # A read inside the host's transaction, under a savepoint opened in the same
 # round trip as its timeout. Closing rolls back to the savepoint and releases
 # it in one more, which undoes the timeout and keeps an error (a timeout among
 # them) from aborting the host's transaction. Rolling back also undoes anything
 # run under the budget and frees its locks, so this is for reads only.
 # The name is unique, so a cleanup can only ever roll back to this
 # budget's own savepoint, and the budget counts as begun (its close
 # rolls back) only once that savepoint exists.
            my $savepoint = 'selecto_budget_' . $$ . '_' . ++$SERIAL;
            my $rollback =
              "ROLLBACK TO SAVEPOINT $savepoint; RELEASE SAVEPOINT $savepoint";

            # Own cleanup before the admission round trip: a DBI callback or
            # signal may fail after the savepoint and timeout were installed.
            $self->{restore} = sub {
                defined( $dbh->do($rollback) )
                  or die 'query timeout restoration failed';
            };
            defined(
                $dbh->do(
                    "SAVEPOINT $savepoint; "
                      . _transaction_timeout_sql( 0 + $ms )
                )
            ) or die 'query timeout configuration failed';
            $self->{rearm} = _transaction_rearm($dbh);
        }
        elsif ( $name eq 'postgresql'
            && _pg_budget_scope($adapter) eq 'host' )
        {

   # Inside the host's transaction: SET LOCAL semantics, never the session
   # setting, so nothing can outlive the transaction (a session-scoped restore
   # could read back a transaction-scoped value and keep it after commit). One
   # statement applies the stricter of the budget and the setting in force, so a
   # stricter host ceiling is never replaced, and returns that setting; closing
   # sets it back, so the rest of the host's transaction (its writes after a
   # bounded probe, a later budget) runs under its own timeout again.
   # The round trip both reads and changes the timeout. If admission
   # is interrupted after the change, its prior value is unknown.
            $self->{restore} =
              sub { die 'query timeout configuration incomplete'; };
            my ($prior) =
              $dbh->selectrow_array( TRANSACTION_TIMEOUT_SQL, undef, $ms );
            die 'query timeout configuration failed' unless defined $prior;
            $self->{restore} = _transaction_restore( $dbh, $prior );
            $self->{pg_transaction_local} = 1;
            $self->{rearm}                = _transaction_rearm($dbh);
        }
        elsif ( $name eq 'postgresql' ) {

      # No transaction is open: the budget opens one of its own, in the same
      # round trip as its transaction-scoped timeout (the stricter of the budget
      # and the session setting), and its close ends it. Everything the budget
      # guards runs in that transaction, so a transaction-mode connection pooler
      # keeps the timeout, the guarded statements and the end on one server
      # backend, and no statement of the budget's changes the session. As for
      # the adapter's own writes, the transaction is opened as text and
      # AutoCommit stays on while it is open.
      # Nothing was open before, so a ROLLBACK can only end what this
      # admission began, however far it got.
            $self->{restore} = sub { _end_own_transaction( $dbh, 'ROLLBACK' ) };
            my ($prior) =
              $dbh->selectrow_array(
                'BEGIN; ' . _transaction_timeout_sql( 0 + $ms ) );
            die 'query timeout configuration failed' unless defined $prior;
            $self->{own_transaction}      = 1;
            $self->{pg_transaction_local} = 1;
            $self->{restore}              = sub {

                # A host begin_work inside the budget made the transaction
                # DBI's: it is the host's to end, so only the timeout goes.
                return _transaction_restore( $dbh, $prior )->()
                  unless eval { $dbh->{AutoCommit} };
                _end_own_transaction( $dbh, 'COMMIT' );
            };
            $self->{rearm} = _transaction_rearm($dbh);
        }
        elsif ( $name eq 'mysql' || $name eq 'mariadb' ) {
            my $setting =
              $name eq 'mysql' ? 'max_execution_time' : 'max_statement_time';
            my $read = 'SELECT @@SESSION.' . $setting . ' LIMIT 1';
            $read = $adapter->_statement_sql($read)
              if $adapter->can('_statement_sql');
            my ($prior) = $dbh->selectrow_array($read);

            # Literal numbers: DBD::MariaDB binds placeholders client-side as
            # quoted strings, which these system variables reject.
            die 'query timeout configuration failed'
              unless defined($prior)
              && "$prior" =~ /\A\d{1,12}(?:\.\d{1,6})?\z/;
            my $value = $name eq 'mysql' ? 0 + $ms : $ms / 1000;
            $value = 0 + $prior if $prior > 0 && $prior < $value;
            my $literal = sub {
                return $name eq 'mysql'
                  ? sprintf( '%d',   $_[0] )
                  : sprintf( '%.6f', $_[0] );
            };

# A KILL QUERY can land here as on anything else: tried again, not left in force.
            $self->{restore} = sub {
                for my $attempt ( 1 .. 5 ) {
                    my $restored = eval {
                        local $dbh->{PrintError} = 0;
                        defined(
                            $dbh->do(
                                    'SET SESSION '
                                  . $setting . ' = '
                                  . $literal->($prior)
                            )
                        );
                    };
                    return if $restored;
                    my $error = $@;
                    die $error if defined blessed($error);
                    sleep(0.01);
                }
                die 'query timeout restoration failed';
            };
            defined(
                $dbh->do(
                    'SET SESSION ' . $setting . ' = ' . $literal->($value)
                )
            ) or die 'query timeout configuration failed';

        }
        1;
    };
    if ( !$ok ) {
        my $cause = $@;

        # Cleanup completes before a native host exception or refusal returns.
        # Its boolean/string overload must not select a replacement error.
        if ( defined blessed($cause) ) {
            eval { $self->close };
            die $cause;
        }

        # MySQL family: a statement killed here is cancelled, as anywhere, and a
        # host's exception is the host's.
        my $typed =
          $name =~ /\A(?:mysql|mariadb)\z/
          ? eval { $adapter->normalize_error($cause) }
          : undef;
        eval { $self->close };
        die $typed
          if defined($typed)
          && (
            !blessed($typed)
            || (   blessed($typed)
                && $typed->can('details')
                && ( $typed->details->{category} // '' ) eq 'query_canceled' )
          );
        Selecto::Error->throw( 'query_budget_unavailable',
            'database query deadline could not be configured' );
    }
    return $self;
}

sub install_restore {
    my ( $self, $callback ) = @_;
    Selecto::Error->throw( 'invalid_query_budget',
        'restore must be a callback' )
      unless ref($callback) eq 'CODE';
    $self->{restore} = sub { Selecto::DieScope::host( $callback, @_ ) };
    return $self;
}

sub install_rearm {
    my ( $self, $callback ) = @_;
    Selecto::Error->throw( 'invalid_query_budget', 'rearm must be a callback' )
      unless ref($callback) eq 'CODE';
    $self->{rearm} = sub { Selecto::DieScope::host( $callback, @_ ) };
    return $self;
}

sub check {
    my ( $self, %options ) = @_;
    Selecto::Adapter::_assert_handle_usable( $self->{dbh} );
    my $remaining = $self->{deadline} - _now();
    if ( $self->{closed} || $remaining <= 0 ) {

        # The caller leaves its fetch loop with this error, so no fetch is left
        # to end the stream. An open one would keep the handle to itself, or go
        # on past the deadline once the timeout is gone.
        for my $stream ( @{ delete( $self->{streams} ) // [] } ) {
            eval { $stream->close if $stream; 1 };
        }
        Selecto::Error->throw( 'query_budget_exceeded',
            'query time budget exceeded' );
    }

    # A server statement timeout resets for each FETCH. Shrink it before the
    # next blocking operation so later statements share the same wall budget.
    # A caller whose next blocking operation is a bounded stream FETCH may
    # defer that to the stream, which re-arms just before it fetches; rows
    # already buffered then cost no round trip.
    return 1 unless $self->{rearm};
    if ( $options{defer_rearm} ) {
        $self->{rearm_pending} = 1;
        return 1;
    }
    $self->_rearm($remaining);
    return 1;
}

# Applies a deferred re-arm for the budget active on $dbh, if any, right before
# a blocking operation. The deadline is checked again at that moment.
sub before_blocking {
    return Selecto::DieScope::selecto( \&before_blocking, [ $_[1] ], @_ )
      if $SIG{__DIE__};
    my ( $class, $dbh ) = @_;
    Selecto::Adapter::_assert_handle_usable($dbh);
    my $self = $ACTIVE{ refaddr($dbh) };
    return 1 unless ref($self) && $self->{rearm_pending};
    my $remaining = $self->{deadline} - _now();
    Selecto::Error->throw( 'query_budget_exceeded',
        'query time budget exceeded' )
      if $self->{closed} || $remaining <= 0;
    $self->_rearm($remaining);
    return 1;
}

# Called by a stream as it opens: the budget active on its handle, if any, ends
# it when check finds the deadline passed. The stream stays its caller's.
sub admit_stream {
    my ( $class, $stream ) = @_;
    my $self = $ACTIVE{ refaddr( $stream->{dbh} ) // 0 };
    return unless ref($self) && !$self->{closed};
    my @open = grep { $_ && !$_->closed } @{ $self->{streams} // [] };
    push @open, $stream;
    weaken($_) for @open;
    $self->{streams} = \@open;
    return;
}

# Re-arms a transaction-scoped timeout to the stricter of the time left and the setting
# in force, which this budget set, so re-arming can only tighten it.
sub _transaction_rearm {
    my ($dbh) = @_;
    return sub {
        my ($limit_ms) = @_;
        defined(
            scalar $dbh->selectrow_array(
                TRANSACTION_TIMEOUT_SQL, undef, $limit_ms
            )
        ) or die 'query timeout configuration failed';
    };
}

# True while the budget active on $dbh holds the transaction it opened itself.
# A bounded PostgreSQL stream opened in it runs under a savepoint of its own
# (Selecto::PostgreSQL::Stream) and leaves the transaction to the budget.
sub owns_transaction {
    my ( $class, $dbh ) = @_;
    my $self = $ACTIVE{ refaddr($dbh) // 0 };
    return
         ref($self)
      && $self->{own_transaction}
      && !$self->{closed}
      && eval { $dbh->{AutoCommit} } ? 1 : 0;
}

# A write succeeded inside the transaction that the budget on $dbh opened: the
# budget's COMMIT now decides whether it is saved.
sub wrote {
    my ( $class, $dbh ) = @_;
    $ACTIVE{ refaddr($dbh) }{wrote} = 1 if $class->owns_transaction($dbh);
    return;
}

sub is_active {
    my ( $class, $dbh ) = @_;
    my $self = $ACTIVE{ refaddr($dbh) // 0 };
    return ref($self) && !$self->{closed} ? 1 : 0;
}

# Where a PostgreSQL budget's timeout lives: 'host' inside an open transaction
# (the host's, or the adapter's own write), 'own' when none is open and the
# budget opens one of its own. The adapter asks the connection (a raw BEGIN
# leaves AutoCommit on) and refuses a state it cannot run in.
sub _pg_budget_scope {
    my ($adapter) = @_;
    return $adapter->_query_budget_scope
      if $adapter->can('_query_budget_scope');
    return eval { $adapter->dbh->{AutoCommit} } ? 'own' : 'host';
}

# Sets the timeout a transaction-scoped budget replaced back, transaction-locally.
sub _transaction_restore {
    my ( $dbh, $prior ) = @_;
    return sub {
        defined(
            $dbh->do(
                q{SELECT pg_catalog.set_config('statement_timeout', ?, true)},
                undef, $prior
            )
        ) or die 'query timeout restoration failed';
    };
}

# Ends the budget's own transaction, which takes its timeout with it. COMMIT
# in a failed transaction (a timeout, a guarded statement's error) rolls it
# back. A host that ended the transaction itself leaves nothing to end: the
# server's "no transaction in progress" warning is not passed on.
sub _end_own_transaction {
    my ( $dbh, $command ) = @_;
    my $ended;
    my $ok = eval {
        local $dbh->{PrintError} = 0;
        local $dbh->{PrintWarn}  = 0;
        local $dbh->{RaiseError} = 1;
        $ended = defined( $dbh->do($command) );
        1;
    };
    return if $ok && $ended;
    die $@ unless $ok;
    die 'query budget transaction could not end';
}

sub _rearm {
    my ( $self, $remaining ) = @_;
    my $ms = int( $remaining * 1000 );
    $ms = 1 if $ms < 1;
    unless ( eval { $self->{rearm}->($ms); 1 } ) {
        my $error = $@;

        die $error if defined blessed($error);
        Selecto::Error->throw( 'query_budget_unavailable',
            'database query deadline could not be refreshed' );
    }
    $self->{rearm_pending} = 0;
    return;
}

sub close {
    return Selecto::DieScope::selecto( \&close,
        [ exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ($self) = @_;
    return if $self->{closed};
    $self->{closed} = 1;
    if ( $self->{dbh}{private_selecto_quarantined} ) {
        delete $ACTIVE{ $self->{identity} };
        return;
    }
    my $adapter = $self->{adapter};
    my $writes  = $self->{wrote} && eval { $self->{dbh}{AutoCommit} };
    my $lost    = $writes        && $adapter->_pg_transaction_status == 3;
    my $ok      = eval { $self->{restore}->(); 1 };
    delete $ACTIVE{ $self->{identity} };
    $adapter->_refuse_rolled_back if $ok && $lost;
    if ( !$ok ) {
        my $error = $@;
        $error = $adapter->_commit_failure($error) if $writes;

        # The budget's own transaction failed to end (a deferred constraint or
        # serialization failure at COMMIT) but is over: everything it set was
        # transaction-local, so the session is as it was before. The failure
        # is the guarded work's, and the handle stays usable.
        my $own_ended = $self->{own_transaction} && eval {
                 $self->{dbh}{Active}
              && $self->{dbh}{AutoCommit}
              && $adapter->_pg_transaction_status == 0;
        };
        if ($own_ended) {
            die $error if defined blessed($error);
            my $typed = eval { $adapter->normalize_error($error) };
            die $typed if defined blessed($typed);
            Selecto::Error->throw( 'query_budget_restore_failed',
                'database query deadline transaction could not end' );
        }
        $self->{dbh}{private_selecto_query_budget_poisoned} = 1;

        # A known SET LOCAL scope cannot escape an aborted host transaction:
        # its host's rollback restores the session state. Keep that ownership.
        # An interrupted admission with an unknown prior value is not marked
        # transaction-local and must still discard its uncertain connection.
        # The budget's own transaction is not a host's: one it could not end
        # is not left for anyone to commit.
        my $host_aborted =
             $self->{pg_transaction_local}
          && !( $self->{own_transaction} && eval { $self->{dbh}{AutoCommit} } )
          && eval {
            $self->{dbh}{Active} && $adapter->_pg_transaction_status == 3;
          };
        unless ($host_aborted) {
            Selecto::Adapter::_quarantine_handle( $self->{dbh} );
            eval { $adapter->_forbid_reconnect }
              if $adapter->can('_forbid_reconnect');
            eval {
                local $self->{dbh}{PrintError} = 0;
                $self->{dbh}->disconnect;
            };
        }
        die $error if defined blessed($error);
        Selecto::Error->throw( 'query_budget_restore_failed',
            'database query deadline could not be restored' );
    }
    return;
}

# Destruction cannot raise: a failed restore is reported as a warning and
# retains the recovery requirement, so the handle never looks clean.
sub DESTROY {
    my ($self) = @_;
    return if $self->{closed};
    local $@;
    return if eval { $self->close; 1 };
    my $error = $@;
    warn 'Selecto query budget abandoned: '
      . ( blessed($error)
          && $error->can('message') ? $error->message : 'restore failed' )
      . "\n";
}

1;

__END__

=head1 NAME

Selecto::QueryBudget - scoped driver and server query deadlines

=head1 DESCRIPTION

Obtain a guard with C<< $adapter->begin_query_budget(timeout_ms => 5000) >>.
On PostgreSQL inside a transaction (C<AutoCommit> off), the server timeout is
set with C<SET LOCAL> semantics, never loosening a stricter setting, in one
round trip that also reads the setting it replaces; C<close> sets that back,
again transaction-locally, so the rest of the host's transaction runs under its
own timeout and the session setting is never touched. The same holds inside a
transaction a raw C<BEGIN> opened (C<AutoCommit> still on) and inside the
adapter's own write transaction.

Outside a transaction (C<AutoCommit> on, the connection idle) the budget opens a
transaction of its own, C<BEGIN> and the transaction-scoped timeout in one round
trip, and C<close> ends it with C<COMMIT>. Everything run under the budget runs
in that transaction: a transaction-mode connection pooler (PgBouncer,
Supavisor) keeps the timeout, the guarded statements and the end on one server
backend, and no statement of the budget's changes the session, so nothing can be
left set on a shared backend. C<AutoCommit> stays on while it is open, as for the
adapter's own writes. A guarded write is committed at C<close>, not when it
runs; a timeout or another error fails the transaction, and C<COMMIT> then rolls
it all back: C<close> raises C<query_error> if a write of Selecto had already
succeeded in it. If the C<COMMIT> of such a write gets no answer, C<close> raises
C<transaction_outcome_unknown>. A C<COMMIT> the server refuses (a deferred constraint) is raised
from C<close> as the adapter's error, with the handle usable and not marked for
recovery; a transaction that could not be ended at all quarantines the handle. A
host C<begin_work> inside the budget makes the transaction DBI's: C<close> then
restores only the timeout and leaves the transaction to the host. A bounded
stream opened in the budget's transaction runs under a read-only savepoint of
its own and rolls back to it at its close (see L<Selecto::PostgreSQL::Stream>).
A busy, failed or unknown connection is refused with
C<transaction_state_unsafe> before anything is sent.

MySQL and MariaDB budgets still set the session's C<max_execution_time> or
C<max_statement_time> and restore it on C<close>; behind a transaction-mode
pooler, use those budgets only on a session-pinned connection.

C<< begin_query_budget(timeout_ms => 5000, savepoint => 1) >> (PostgreSQL inside
a transaction, for reads only) opens a savepoint in the same round trip as the
timeout, and C<close> rolls back to it and releases it in one more. That undoes
the timeout and keeps an error, a timeout among them, from aborting the host's
transaction. It also undoes anything run under the budget and frees its locks,
so never use it around writes or locking reads. Its savepoint name is
unique, and it starts only inside the host's healthy transaction: an
aborted transaction, a pending asynchronous result or an unknown connection
state is refused with C<transaction_state_unsafe> before anything is sent
(see L<Selecto::PostgreSQL/READS>), and outside a transaction
with C<invalid_query_budget>. Other PostgreSQL budgets refuse a pending
asynchronous result the same way.
Keep it alive through execution and fetch, call C<check> between application
operations, and call C<close> after closing result streams. Between rows of a
bounded stream, C<< check(defer_rearm => 1) >> checks the wall deadline but
leaves refreshing the server timeout to the stream, which does it right before
its next FETCH (C<before_blocking>); buffered rows then need no round trip.
Use it only when the stream's FETCH is the next blocking operation. Close restores
host settings and is idempotent. A driver interruption is normalized by the
adapter; C<check> reports C<query_budget_exceeded> after the wall deadline, and closes the
streams that were opened under the budget and are still open.

Supported drivers configure a database interruption mechanism in addition to
the monotonic application deadline. A capability does not promise that the
driver incrementally buffers results; use C<bounded_stream_supported> for that.
An overlapping guard on the same handle is refused. Failed restoration poisons
the handle for future budgets and quarantines an uncertain session before
attempting disconnect. A quarantined handle refuses all subsequent SDK database
operations even if disconnect fails; replace it. A successfully
admitted PostgreSQL transaction-local budget in a known aborted host transaction
leaves rollback with its host: rollback removes its local timeout. Deliberately
recover that handle before starting another budget, or replace it. Blessed host
exceptions and Selecto refusals retain their identity through admission, refresh
and cleanup. Driver-string failures retain their typed budget errors.

SQLite hosts with an existing progress callback must register it through the
adapter's C<query_budget_progress_handler> option or use a dedicated handle.
Do not mutate timeout/progress settings while a guard is active. See
F<docs/security-boundaries.md> for limits and migration details.

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.
Licensed under the Artistic License 2.0 (GPL Compatible).

=cut
