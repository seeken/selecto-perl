package Selecto::PostgreSQL::Stream;

use Selecto::DieScope ();
use 5.034;
use strict;
use warnings;
use parent 'Selecto::Stream';
use JSON::PP       ();
use Scalar::Util   ();
use Selecto::Error ();

my $SERIAL = 0;

# Handles a stream holds in a read-only transaction of its own (AutoCommit was
# on), and handles with a stream open at all, by the handle's identity: a clone
# copies a handle's attributes and is not held for that. Selecto's own reads,
# writes and streams on a held handle refuse (handle_owned_by_stream); hosts
# such as selecto-perl-kit read %OWNED without sending anything.
our ( %OWNED, %STREAMING );

sub new {
    return Selecto::DieScope::selecto( \&new,
        [ { @_[ 1 .. $#_ ] }->{adapter}{dbh} ], @_ )
      if $SIG{__DIE__};
    my ( $class, %args ) = @_;
    my $adapter = $args{adapter};
    $adapter->_assert_connection_usable;
    my $dbh = $adapter->dbh;
    my $key = Scalar::Util::refaddr($dbh);
    Selecto::Error->throw( 'stream_busy',
        'database handle already has an active bounded stream' )
      if $STREAMING{$key};

   # 'own' (AutoCommit on): a READ ONLY transaction of the stream's, rolled back
   # at the close. 'host': the host's transaction, which the cursor ends with.
   # 'budget': the transaction a query budget opened for itself
   # (Selecto::QueryBudget), where the stream takes a READ ONLY savepoint and
   # rolls back to it at the close, as it would its own transaction; the
   # transaction, and the timeout in it, stay the budget's to end.
    my $scope = $adapter->_read_guard_scope;
    require Selecto::QueryBudget;
    $scope = 'budget'
      if $scope eq 'host' && Selecto::QueryBudget->owns_transaction($dbh);
    $adapter->_admit_hand_built( $args{statement} );
    if ( $scope eq 'host' ) {
        $adapter->_refuse_hand_built_write( $args{statement} );
        $adapter->_pg_require_utf8;
        $adapter->_pg_context_statement( '', 0 )
          if $adapter->_execution_db_context;
    }
    my $locks = Scalar::Util::blessed( $args{statement} )
      && $args{statement}{_selecto_row_lock} ? 1 : 0;

  # Locks taken in a transaction rolled back at the close would protect nothing.
    Selecto::Error->throw(
        'query_rule_not_evaluable',
"a bounded stream that locks rows needs the host's transaction: begin one, then stream",
        { reason => 'row_lock_needs_transaction' }
    ) if $locks && $scope ne 'host';
    my $fetch_size = int( $args{fetch_size} // 1 );
    my $self       = bless {
        adapter => $adapter,
        dbh     => $dbh,
        key     => $key,
        scope   => $scope,
        pid     => $$,
        name    => Selecto::SQL::_savepoint_name(
            'selecto_stream_' . $$ . '_' . ++$SERIAL
        ),
        columns          => $args{statement}->columns,
        closed           => 0,
        buffer           => [],
        canonical_values => $args{canonical_values} ? 1 : 0
    }, $class;
    $STREAMING{$key} = $self->{name};
    my $ok = eval {
        if ( $scope eq 'own' ) {

            # A signal can arrive after the driver opens the transaction but
            # before begin_work returns. Nothing else can have run here, so
            # cleanup must end even an interrupted BEGIN before returning it.
            $self->{begin_attempted} = 1;
            $dbh->begin_work;
            $self->{began} = 1;
            $adapter->_pg_begin_read(0);
        }
        elsif ( $scope eq 'budget' ) {
            $self->{savepoint_attempted} = 1;
            $adapter->_pg_begin_budget_read( $self->{name} );
        }

        # The cursor owns its frame before the clock is sampled and compiled.
        $args{statement} = $args{compile}->() if $args{compile};
        $self->{columns} = $args{statement}->columns;
        my $declaration = $dbh->prepare(
            "DECLARE $self->{name} NO SCROLL CURSOR WITHOUT HOLD FOR "
              . $adapter->_query_transport_sql( $args{statement} ) );
        die 'cursor declaration could not be prepared' unless $declaration;
        defined(
            $adapter->_execute_statement(
                $declaration, $args{statement}->params
            )
        ) or die 'cursor declaration failed';
        $declaration->finish;
        $self->{declared} = 1;

       # One FETCH result is all that libpq buffers, so fetch_size rows (default
       # 1) bound DBD::Pg's result allocation. RowCacheSize alone cannot.
        $self->{sth} =
          $dbh->prepare("FETCH FORWARD $fetch_size FROM $self->{name}")
          or die 'cursor fetch could not be prepared';
        1;
    };
    unless ($ok) {
        my $error = $adapter->normalize_error($@);

        # (Nothing but the stream's own statements ran since it began.)
        $self->_finish( 0, 'opening' );
        die $error;
    }
    $OWNED{$key} = 1 if $scope eq 'own' || $scope eq 'budget';
    Selecto::QueryBudget->admit_stream($self);
    return $self;
}

sub next {
    return Selecto::DieScope::selecto( \&next, [ $_[0]{dbh}, $_[0]{sth} ], @_ )
      if $SIG{__DIE__};
    my ($self) = @_;
    if ( $self->{_telemetry_parent} ) {
        require Selecto::Telemetry::Stream;
        return $self->_deliver(
            Selecto::Telemetry::Stream->next(
                $self, sub { $self->_next_unobserved }
            )
        );
    }
    return $self->_deliver( $self->_next_unobserved );
}

sub _next_unobserved {
    my ($self) = @_;
    return undef if $self->{closed};
    unless ( eval { $self->{adapter}->_assert_connection_usable; 1 } ) {
        my $error = $@;
        Selecto::DieScope::host( $self->{on_failure}, $error )
          if $self->{on_failure};
        eval { $self->_finish(0) };
        die $error;
    }
    return shift @{ $self->{buffer} } if @{ $self->{buffer} };
    $self->_refuse_host_state;
    my $rows;
    my $ok = eval {
        require Selecto::QueryBudget;
        Selecto::QueryBudget->before_blocking( $self->{dbh} );
        my $fetch = sub {
            my $sth = $self->{sth};
            defined( $sth->execute ) or die 'cursor fetch failed';
            $self->{types} //= [ $self->{adapter}->_column_types($sth) ];
            $rows = $sth->fetchall_arrayref;
            die 'cursor row fetch failed' if !$rows || $sth->err;
            $sth->finish;
        };
        my $t =
          $self->{_telemetry_parent}
          ? Selecto::Telemetry->current_telemetry
          : undef;
        if ($t) {
            $t->run(
                execute =>
                  { db_system => 'postgresql', db_operation => 'SELECT' },
                $fetch
            );
        }
        else { $fetch->() }
        if ( $self->{canonical_values} ) {
            my $decode =
              sub { $self->{adapter}->_decode_rows( $rows, $self->{types} ) };
            if ($t) { $t->run( transform => {}, $decode ) }
            else    { $decode->() }
        }
        1;
    };
    unless ($ok) {

    # (Read first, the failure before the handle's state: an eval resets $@, and
    # the cleanup clears the handle's error.)
        my $error = $self->{adapter}->normalize_error($@);
        Selecto::DieScope::host( $self->{on_failure}, $error )
          if $self->{on_failure};
        my $state = eval { $self->{dbh}->state } // '';
        $self->_finish( 0, $state );
        die $error;
    }
    if ( !@$rows ) {
        $self->close;
        return undef;
    }
    $self->{buffer} = $rows;
    return shift @{ $self->{buffer} };
}

sub close {
    return Selecto::DieScope::selecto( \&close, [ $_[0]{dbh}, $_[0]{sth} ], @_ )
      if $SIG{__DIE__};
    my ($self) = @_;
    if ( $self->{_telemetry_parent} ) {
        require Selecto::Telemetry::Stream;
        return Selecto::Telemetry::Stream->close( $self,
            sub { $self->_close_unobserved } );
    }
    return $self->_close_unobserved;
}

sub _close_unobserved {
    my ($self) = @_;
    return $self if $self->{closed};
    $self->_refuse_host_state;
    my $error = $self->_finish(1);
    if ( defined $error ) {
        Selecto::DieScope::host( $self->{on_failure}, $error )
          if $self->{on_failure};
        die $error;
    }
    return $self;
}

# In the host's transaction, a pending result or an aborted transaction is the
# host's: the stream ends without sending anything, and says so, typed.
sub _refuse_host_state {
    my ($self) = @_;
    return unless $self->{scope} eq 'host';
    my $refused = eval {
        $self->{adapter}->_read_guard_scope;
        $self->{adapter}->_pg_require_utf8;
        1;
    } ? undef : $@;
    return unless defined $refused;
    Selecto::DieScope::host( $self->{on_failure}, $refused )
      if $self->{on_failure};
    $self->_finish(0);
    die $refused;
}

# Ends the stream: its own transaction is rolled back, once it is proven still
# its own; in the host's transaction its cursor is closed when $close_cursor
# asks and the transaction is healthy and still holds it (a failure, the host's
# ROLLBACK TO or the end of its transaction already took it, and an aborted
# transaction is the host's to roll back). $failed is the SQLSTATE of the
# stream's own failure, if any. Returns an error, or undef.
sub _finish {
    my ( $self, $close_cursor, $failed ) = @_;
    $self->{closed} = 1;
    my $dbh = $self->{dbh};
    my $statement_error =
      Selecto::Stream::_finish_statement( $self->{sth}, $dbh );
    delete $self->{sth};
    delete $OWNED{ $self->{key} };
    delete $STREAMING{ $self->{key} };
    return $statement_error if defined $statement_error;
    return                  if $dbh->{private_selecto_quarantined};
    return undef unless eval { $dbh->{Active} };

    return $self->_finish_budget_savepoint if $self->{scope} eq 'budget';
    if ( $self->{scope} eq 'own' ) {
        return undef unless $self->{began} || $self->{begin_attempted};
        my $own = $self->_own_transaction($failed);
        return Selecto::Error->new(
            code    => 'transaction_state_unsafe',
            message =>
'the host took over the connection while the stream was open; its transaction was left alone',
            details => { state => 'ownership_lost' }
        ) unless $own;
        my $failure = delete $self->{check_error};
        if ( $own eq '1' ) {
            my $rolled_back = eval {
                local $dbh->{PrintError} = 0;
                local $dbh->{RaiseError} = 1;
                $dbh->rollback;
                1;
            };
            return undef if $rolled_back;
            $failure = $@;
        }

# A transaction that cannot be ended, or proven its own, is not left for
# the host to commit: the connection goes.
# (A cancel on the ROLLBACK itself leaves DBI no SQLSTATE: its message says so.)
        my $cancelled = (
            grep { ( $_ // '' ) eq '57014' } $failed,
            $self->{check_state}, eval { $dbh->state }
          )
          || ( eval { $dbh->errstr } // '' ) =~
          /canceling statement due to (?:user request|statement timeout)/;
        Selecto::Adapter::_quarantine_handle($dbh);
        eval { local $dbh->{PrintError} = 0; $dbh->disconnect };
        return $failure if defined Scalar::Util::blessed($failure);
        return Selecto::Error->new(
            code    => 'stream_cleanup_failed',
            message =>
'the stream could not end its transaction: the connection was closed',
            details => {
                connection_closed => JSON::PP::true,
                ( $cancelled ? ( category => 'query_canceled' ) : () )
            }
        );
    }
    return undef unless $close_cursor && $self->{declared};
    my $status;
    my $pinged = eval { $status = $dbh->pg_ping; 1 };
    return $@ if !$pinged && defined Scalar::Util::blessed($@);
    return undef unless ( $status // 0 ) == 3;
    my $ok = eval {
        local $dbh->{PrintError} = 0;
        local $dbh->{RaiseError} = 1;
        my ($open) = $dbh->selectrow_array(
q{SELECT pg_catalog.count(*) FROM pg_catalog.pg_cursors WHERE name OPERATOR(pg_catalog.=) $1},
            undef, $self->{name}
        );
        $dbh->do("CLOSE $self->{name}") if $open;
        1;
    };
    return $ok ? undef : $self->{adapter}->normalize_error($@);
}

# Ends a stream inside a query budget's own transaction: rolling back to its
# savepoint closes the cursor and undoes what it ran; releasing it leaves the
# transaction as the stream found it, healthy again after a failed FETCH (a
# timeout among them). If that fails the transaction has failed with it, and
# the budget's close rolls it back; the transaction-local timeout and anything
# set in it end there, so the session needs no repair.
sub _finish_budget_savepoint {
    my ($self) = @_;
    return undef unless $self->{savepoint_attempted};
    my $dbh  = $self->{dbh};
    my $name = $self->{name};
    my $ended;
    my $ok = eval {
        local $dbh->{PrintError} = 0;
        local $dbh->{PrintWarn}  = 0;
        local $dbh->{RaiseError} = 1;
        $ended = defined(
            $dbh->do("ROLLBACK TO SAVEPOINT $name; RELEASE SAVEPOINT $name") );
        1;
    };
    return undef if $ok && $ended;
    my $failure = $ok ? 'the stream could not end its savepoint' : $@;
    return $failure if defined Scalar::Util::blessed($failure);
    return Selecto::Error->new(
        code    => 'stream_cleanup_failed',
        message => 'the stream could not end its savepoint; '
          . 'the query budget transaction it ran in rolls back at its close',
        details => { connection_closed => JSON::PP::false }
    );
}

# Whether the open transaction is still the stream's own. A host that rolled it
# back (and perhaps began its own) took the cursor with it: an idle connection,
# no cursor of this name, or a FETCH that found none (34000) says so. After the
# stream's own failure the transaction cannot answer, and that failure proves it;
# during the opening nothing else can have run. 'unknown' when the check itself
# fails (a cancel landing on it).
sub _own_transaction {
    my ( $self, $failed ) = @_;
    my $dbh = $self->{dbh};
    return 1 if defined($failed) && $failed eq 'opening';
    return 0 if defined($failed) && $failed eq '34000';
    my $status;
    my $pinged = eval { $status = $dbh->pg_ping; 1 };
    if ( !$pinged && defined Scalar::Util::blessed($@) ) {
        $self->{check_error} = $@;
        return 'unknown';
    }
    $status //= 0;
    return 1 if $status == 4 && defined $failed;
    return 0 unless $status == 3;
    my $open;
    my $checked = eval {
        local $dbh->{PrintError} = 0;
        local $dbh->{RaiseError} = 1;
        ($open) = $dbh->selectrow_array(
q{SELECT pg_catalog.count(*) FROM pg_catalog.pg_cursors WHERE name OPERATOR(pg_catalog.=) $1},
            undef, $self->{name}
        );
        1;
    };
    unless ($checked) {
        $self->{check_error} = $@;
        $self->{check_state} = eval { $dbh->state };
        return 'unknown';
    }
    return $open ? 1 : 0;
}

# Destruction cannot raise: a stream dropped open is closed, and a failure warns.
# A forked copy ends nothing on the server (the connection is the parent's).
sub DESTROY {
    my ($self) = @_;
    local $self->{_telemetry_abandoning} = 1;
    return if ${^GLOBAL_PHASE} eq 'DESTRUCT' || $self->{closed};
    if ( defined( $self->{pid} ) && $self->{pid} != $$ ) {
        delete $OWNED{ $self->{key} };
        delete $STREAMING{ $self->{key} };
        $self->{closed} = 1;
        return;
    }
    local $@;
    return if eval { $self->close; 1 };
    my $error = $@;
    warn 'Selecto bounded stream abandoned: '
      . ( Scalar::Util::blessed($error)
          && $error->can('message') ? $error->message : 'cleanup failed' )
      . "\n";
}

1;

__END__

=head1 NAME

Selecto::PostgreSQL::Stream - bounded PostgreSQL server cursor

=head1 DESCRIPTION

C<< $engine->stream($query, bounded => 1, fetch_size => $n) >> uses a
PostgreSQL C<NO SCROLL> cursor and fetches C<$n> rows per round trip (default
1), handing them out one at a time. This bounds the number of result rows
buffered by DBD::Pg to C<$n>; an individual row and the server's query plan
can still consume substantial memory. Row limits, byte budgets and database
deadlines remain separate requirements. Rows hold the driver's values; with
C<< canonical_values => 1 >> each batch is decoded to canonical values column
by column (see L<Selecto::PostgreSQL/RESULT VALUES>).

On a handle with AutoCommit on, the stream begins a C<READ ONLY> transaction of its
own and rolls it back at the close. Until then Selecto's own reads, writes and
streams on the handle refuse with C<handle_owned_by_stream>. The host's own DBI calls
on it would run inside that transaction (a write fails as read-only; C<begin_work>
fails as DBI is already in a transaction), so call C<begin_work> before the stream
to use the handle between fetches. A stream that locks rows (C<for_update>,
C<for_share>) needs the host's transaction (C<row_lock_needs_transaction>).

Inside the transaction a L<Selecto::QueryBudget> opened for itself (AutoCommit
on), the stream behaves the same way, but takes a C<READ ONLY> savepoint of its
own instead of a transaction (C<SAVEPOINT> and C<SET TRANSACTION READ ONLY> in
one round trip) and rolls back to it and releases it at the close. The
transaction, with the budget's timeout, stays the budget's to end, healthy again
after a failed fetch. If the savepoint cannot be ended the stream reports
C<stream_cleanup_failed> (details C<connection_closed> false); the transaction
has failed, and the budget's close rolls it back.

Inside the host's transaction the cursor is the host's like any statement: the host
may write between fetches, a failed fetch leaves the transaction for the host to roll
back, and a C<ROLLBACK TO> a savepoint taken before the stream, or the end of the
transaction, takes the cursor away (the next fetch fails). The close closes a cursor
that is still open.

Only one bounded stream may be active on a handle. It closes on exhaustion, failure or
destruction; call C<close> explicitly on early termination. A stream whose own
transaction cannot be rolled back closes the connection (C<stream_cleanup_failed>,
details C<connection_closed>), so a later C<COMMIT> fails rather than reports success.
A forked child's copy of the stream ends nothing on the server.

An interrupted owned C<BEGIN> is cleaned up before returning the original
exception. If an owned transaction's ownership check or rollback raises a
blessed host exception, the connection is discarded and that same exception is
raised. Inside a host transaction, a native failure of the final state check
is raised without ending the host's transaction. Driver-string refusal handling
stays unchanged. A primary fetch or decoder failure takes precedence over a
later cleanup failure.

=cut
