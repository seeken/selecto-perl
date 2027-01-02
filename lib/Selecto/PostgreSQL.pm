package Selecto::PostgreSQL;

use Selecto::DieScope ();
use Mojo::Base 'Selecto::SQL::ExactTenant';
use Hash::Util::FieldHash ();
use B                     ();
use JSON::PP              ();
use Mojo::JSON            ();
use Scalar::Util          qw(blessed refaddr);
use Time::HiRes           qw(clock_gettime CLOCK_MONOTONIC);
use Selecto::Error        ();
use Selecto::Expression   ();
use Selecto::Identifier   ();
use Selecto::Statement    ();

has rollup_sort_fix => 'auto';

# Perl 5.36 and newer tell a value made as a number from a string.
use constant CREATED_AS_NUMBER => $] >= 5.036 ? 1 : 0;

BEGIN {
   # This local block installs trusted method names in the package symbol table.
    no strict 'refs';    ## no critic (TestingAndDebugging::ProhibitNoStrict)
    *_created_as_number =
      CREATED_AS_NUMBER ? \&{'builtin::created_as_number'} : sub { 0 };
}

# Result values are the driver's unless canonical values are asked for: see
# RESULT VALUES below.
has canonical_values => 0;

# Canonical values are decoded in Perl unless canonical_sql => 1 asks
# PostgreSQL to format them: see Canonical values in SQL.
has canonical_sql => 0;

# Each compiled statement's outermost SELECT list: see Canonical values in SQL.
Hash::Util::FieldHash::fieldhash( my %PROJECTION );

# Accepted and ignored since 0.6.0: relations resolve through the
# connection's search_path, temporary relations included, and no read checks
# the catalog. See ATTRIBUTES.
has temporary_relations => 0;
has catalog_trust       => '';

sub read_timezones { return 'iana'; }

# DBI returns date text in the session DateStyle; normalize the sampled date
# in the same statement without changing the host's session formatting.
sub _read_clock_sql {
    return $_[1]
      ? q{SELECT current_setting('TimeZone'), to_char(CURRENT_DATE, 'YYYY-MM-DD')}
      : q{SELECT to_char(CURRENT_DATE, 'YYYY-MM-DD')};
}

sub new {
    return Selecto::DieScope::selecto( \&new,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $class, @args ) = @_;
    my $self = $class->SUPER::new(@args);

    # Unsupported in 0.6.0. Refused rather than ignored: a host that declared a
    # schema off its search_path would otherwise read a namesake on the path.
    Selecto::Error->throw( 'invalid_adapter',
        q{the schemas option was removed: put the schemas on the connection's }
          . q{search_path (or use the engine's tenant prefix)} )
      if exists $self->{schemas};
    return $self;
}

# A window over the whole table stands in the way of an index on its keys.
sub _reads_one_row { return 1; }

sub name    { return 'postgresql'; }
sub dialect { return __PACKAGE__; }

sub edit_transaction_identity {
    return Selecto::DieScope::selecto( \&edit_transaction_identity,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ($self) = @_;
    $self->_assert_connection_usable;
    my $dbh = $self->dbh;
    Selecto::Error->throw( 'write_capability_missing',
        'editable rows require a native PostgreSQL connection' )
      unless eval { $dbh->isa('DBI::db') && $dbh->{Driver}{Name} eq 'Pg' };
    Selecto::Error->throw( 'edit_handle_expired',
        'editable rows require an active PostgreSQL transaction' )
      unless $dbh->{Active} && ( !$dbh->{AutoCommit} || $dbh->pg_ping == 3 );
    my $identity;
    my $identified = eval {
        $identity = $dbh->selectrow_array(
"SELECT CAST(pg_catalog.pg_backend_pid() AS pg_catalog.text) OPERATOR(pg_catalog.||) ':' OPERATOR(pg_catalog.||) CAST(pg_catalog.txid_current() AS pg_catalog.text)"
        );
        1;
    };
    die $self->normalize_error($@) unless $identified;
    Selecto::Error->throw( 'edit_handle_expired',
        'transaction identity is unavailable' )
      unless defined $identity;
    Selecto::Error->throw( 'edit_handle_expired',
        'editable rows require a pinned PostgreSQL transaction' )
      unless $dbh->pg_ping == 3;
    return refaddr($dbh) . ':' . $identity;
}

# Plain names are written bare; see Selecto::SQL::_name_speller.
*_sql_name = Selecto::SQL::_name_speller( \&Selecto::SQL::quote_identifier, 1 );
sub _reuses_parameter_identity { return 1; }

sub _spelling_sql { return qq{(CAST($_[1] AS TEXT) COLLATE "C")}; }

# PostgreSQL does not run grouping sets (GROUP BY ROLLUP) in parallel, so a
# plain GROUP BY with in-memory additive subtotals is much faster on large
# tables than a single-process MixedAggregate over a plain Seq Scan.
sub prefers_additive_rollup { return 1; }

sub bounded_stream_supported {
    return Selecto::DieScope::selecto( \&bounded_stream_supported,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ($self) = @_;
    return
      eval { $self->dbh->isa('DBI::db') && $self->dbh->{Driver}{Name} eq 'Pg' }
      ? 1
      : 0;
}

# A bounded result that its own LIMIT keeps to one fetch batch can run as a plain
# statement inside the host's transaction, under a savepoint budget (see
# Selecto::QueryBudget): no cursor and no extra FETCH.
sub bounded_direct_supported {
    return Selecto::DieScope::selecto( \&bounded_direct_supported,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ($self) = @_;
    $self->_assert_connection_usable;
    return $self->bounded_stream_supported && $self->_transaction_open ? 1 : 0;
}

# A small bounded result in autocommit can run in one read-only transaction of
# its own (combining BEGIN, timeout, optional session zone and query, pipelined
# in one round trip when pg_pipeline is available), without a cursor or savepoint.
sub bounded_direct_own_supported {
    return Selecto::DieScope::selecto( \&bounded_direct_own_supported,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ($self) = @_;
    $self->_assert_connection_usable;
    my $dbh = $self->{dbh};
    return 0
      unless $self->bounded_stream_supported
      && !$self->_execution_db_context
      && !$self->{_selecto_pg_read_guard}
      && !$self->{_selecto_pg_own_transaction}
      && eval { $dbh->{AutoCommit} };
    return 1;
}

my %VALID_IANA_ZONE;

sub _normalize_iana_zone {
    my ($raw) = @_;
    return 'UTC' unless defined($raw) && !ref($raw) && length($raw);
    my $cached = $VALID_IANA_ZONE{$raw};
    return $cached ? "$raw" : 'UTC' if defined $cached;
    require DateTime::TimeZone;
    my $valid = DateTime::TimeZone->is_valid_name($raw) ? 1 : 0;
    $VALID_IANA_ZONE{$raw} = $valid if keys(%VALID_IANA_ZONE) < 1024;
    return $valid ? "$raw" : 'UTC';
}

# Runs a small bounded statement in its own READ ONLY
# transaction with a transaction-local statement_timeout (never loosening a
# stricter host ceiling) and optional session TimeZone read. Returns undef if
# the host already holds a raw-BEGIN transaction (without touching it), so the
# caller can fall back to the host-transaction savepoint path.
sub _bounded_direct_own_query {
    my ( $self, $statement, %options ) = @_;
    $self->_assert_connection_usable;
    my $dbh = $self->{dbh};
    Selecto::Error->throw(
        'handle_owned_by_stream',
'the handle belongs to an open bounded stream until it closes: call begin_work before the stream to use the '
          . 'handle between fetches',
        { method => 'selecto' }
    ) if $Selecto::PostgreSQL::Stream::OWNED{ refaddr($dbh) // 0 };
    $self->_refuse_pending_result;
    require Selecto::QueryBudget;
    Selecto::Error->throw( 'query_budget_busy',
        'database handle already has an active query budget' )
      if Selecto::QueryBudget->is_active($dbh);
    Selecto::Error->throw( 'query_budget_unavailable',
        'database handle requires recovery after a budget restore failure' )
      if $dbh->{private_selecto_query_budget_poisoned};
    $self->_pg_require_utf8;
    $self->_admit_hand_built($statement);

    my $ms        = 0 + $options{timeout_ms};
    my $want_zone = $options{want_zone} ? 1 : 0;
    my $dispatch  = $options{dispatch};

    # Pipeline path (DBD::Pg 3.22.0+): BEGIN + timeout(+zone) + query + ROLLBACK
    # in one round trip, with zero savepoint and zero ping.
    if (   $self->_pg_pipeline_available
        && $self->can('execute_query') == \&execute_query )
    {
        my $status = $dbh->pg_transaction_status;
        return if $status == 2;    # host raw BEGIN -> savepoint path
        _refuse_connection_state( { 1 => 'active', 3 => 'inerror' }->{$status}
              // 'unknown' )
          if $status != 0;
        my $deadline = clock_gettime(CLOCK_MONOTONIC) + $ms / 1000;
        my $state    = { timeout_ms => $ms, want_zone => $want_zone };
        local $self->{_selecto_pg_pipeline_bounded} = $state;
        local $self->{_selecto_pg_read_guard}       = 1;
        my $result = $dispatch->();
        return {
            result => $result,
            zone => $want_zone ? _normalize_iana_zone( $state->{zone} ) : undef,
            deadline => $deadline,
        };
    }

   # Sequential path (stock DBD::Pg 3.21.2 or pipeline disabled / hooked):
   # combine BEGIN + raw-BEGIN detection + non-loosening timeout (+ zone) into
   # one simple query, run the parameterized statement, then ROLLBACK (3 RTs).
   # The BEGIN is bare, as in $BEGIN_OR_JOIN: with transaction modes it would
   # change or abort a transaction the host opened with a raw BEGIN. The
   # SELECT sets READ ONLY, and only in a transaction of its own; it has taken
   # its snapshot by then, so a host's default DEFERRABLE does not make it wait.
    if ( $dbh->can('pg_transaction_status') ) {
        my $status = $dbh->pg_transaction_status;
        return if $status == 2;    # host raw BEGIN -> savepoint path
        _refuse_connection_state( { 1 => 'active', 3 => 'inerror' }->{$status}
              // 'unknown' )
          if $status != 0;
    }
    my $zone_col =
      $want_zone ? q{, pg_catalog.current_setting('TimeZone')} : '';
    my $begin_sql =
        q{BEGIN; WITH state AS MATERIALIZED (}
      . q{SELECT pg_catalog.statement_timestamp() OPERATOR(pg_catalog.=) pg_catalog.transaction_timestamp() AS own, }
      . q{current_ceiling.prior, current_ceiling.ms FROM (}
      . Selecto::QueryBudget::_timeout_setting_sql()
      . q{) AS current_ceiling) }
      . q{SELECT own, CASE WHEN own THEN pg_catalog.set_config('statement_timeout', }
      . q{CAST(CASE WHEN ms OPERATOR(pg_catalog.>) 0 AND ms OPERATOR(pg_catalog.<) }
      . qq{CAST($ms AS pg_catalog.int8) THEN ms ELSE CAST($ms AS pg_catalog.int8) END AS pg_catalog.text) }
      . q{OPERATOR(pg_catalog.||) 'ms', true) ELSE prior END}
      . $zone_col
      . q{, CASE WHEN own THEN pg_catalog.set_config('transaction_read_only', 'on', true) END}
      . q{ FROM state};

    my @row;
    my $begin_ok = eval {
        local $dbh->{PrintWarn}  = 0;
        local $dbh->{PrintError} = 0;
        local $dbh->{RaiseError} = 1;
        @row = $dbh->selectrow_array($begin_sql);
        1;
    };
    unless ( $begin_ok && @row ) {
        my $err   = $begin_ok ? '' : $@;
        my $state = eval { $dbh->state } // '';
        _refuse_connection_state('inerror') if $state eq '25P02';
        _refuse_connection_state('unknown')
          if $state =~ /\A08/ || !eval { $dbh->{Active} };
        my $status = $self->_pg_transaction_status;
        _refuse_connection_state('active') if $status == 1;

        # A transaction is open and the SELECT did not say whose: it is never
        # rolled back, and the connection is not used again, so a COMMIT of
        # the host's fails instead of reporting success.
        if ( $status != 0 ) {
            Selecto::Adapter::_quarantine_handle($dbh);
            eval { local $dbh->{PrintError} = 0; $dbh->disconnect };
            _refuse_connection_state('unknown') if $status == 4;
        }
        die $err if defined blessed($err);
        Selecto::Error->throw( 'query_budget_unavailable',
            'database query deadline could not be configured' );
    }
    my ( $own, undef, $raw_zone ) = @row;
    if ( !$own ) {

        # Host already had a raw BEGIN open; set_config was skipped.
        ${ $options{zone_out} } = _normalize_iana_zone($raw_zone)
          if $want_zone && ref( $options{zone_out} ) eq 'SCALAR';
        return;
    }

    my $deadline = clock_gettime(CLOCK_MONOTONIC) + $ms / 1000;
    my ( $result, $error );
    my $ok = eval {
        local $self->{_selecto_pg_read_guard} = 1;
        $result = $dispatch->();
        1;
    };
    $error = $ok ? undef : $self->normalize_error($@);
    my $ended;
    my $ending_ok = eval {
        local $dbh->{PrintError} = 0;
        local $dbh->{RaiseError} = 1;
        $ended = defined( $dbh->do('ROLLBACK') );
        1;
    };
    unless ( $ending_ok && $ended ) {
        my $ending = $self->_transaction_control_error(
            $ending_ok ? 'the read could not be ended' : $@ );
        Selecto::Adapter::_quarantine_handle($dbh);
        eval { local $dbh->{PrintError} = 0; $dbh->disconnect };
        die( $ok ? $ending : $error );
    }
    die $error unless $ok;
    return {
        result   => $result,
        zone     => $want_zone ? _normalize_iana_zone($raw_zone) : undef,
        deadline => $deadline,
    };
}

# $statement with one more column, $alias, holding the single value of $scalar
# (a one-row, one-column statement such as a total), so both run in one round
# trip. The scalar is an uncorrelated subquery, evaluated once. Its placeholders
# follow the outer statement's. The outer rows keep their order, as the bounded
# result guard's own wrapping relies on.
sub scalar_column_statement {
    return Selecto::DieScope::selecto( \&scalar_column_statement,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $statement, $scalar, $alias ) = @_;
    Selecto::Error->throw( 'invalid_query',
        'scalar columns join two Selecto statements' )
      unless blessed($statement)
      && $statement->isa('Selecto::Statement')
      && blessed($scalar)
      && $scalar->isa('Selecto::Statement')
      && @{ $scalar->columns } == 1;
    Selecto::Error->throw( 'invalid_query',
        'scalar column alias is invalid or taken' )
      unless defined($alias)
      && $alias =~ /\A[a-z][a-z0-9_]*\z/
      && !grep { defined($_) && $_ eq $alias } @{ $statement->columns };
    my $scalar_sql = $self->_renumber_dollar_placeholders( $scalar->sql,
        scalar @{ $statement->params } );
    return _with_relations(
        Selecto::Statement->new(
            sql => 'SELECT selecto_rows.*, ('
              . $scalar_sql . ') AS '
              . $self->_sql_name($alias)
              . ' FROM ('
              . $statement->sql
              . ') AS selecto_rows',
            params       => [ @{ $statement->params },  @{ $scalar->params } ],
            columns      => [ @{ $statement->columns }, $alias ],
            adapter_name => $self->name,
        ),
        $statement,
        $scalar
    );
}

# A statement derived from compiled ones names their relations: it keeps
# their lists (undef if any source has none, as a hand-built one).
sub _with_relations {
    my ( $derived, @sources ) = @_;
    my %names;
    for my $source (@sources) {
        my $list = blessed($source)
          && $source->can('relations') ? $source->relations : undef;
        return $derived unless ref($list) eq 'ARRAY';
        $names{$_} = 1 for @$list;
    }
    $derived->{_selecto_relations} = [ sort keys %names ];
    $derived->{_selecto_row_lock}  = 1
      if grep { blessed($_) && $_->{_selecto_row_lock} } @sources;
    return $derived;
}

# Text-driver consumers that build a typed JSON representation need stable
# server date/interval text. Keep these changes local to an existing host read
# transaction, so rollback restores even deliberately non-default sessions.
sub prepare_read_values {
    return Selecto::DieScope::selecto( \&prepare_read_values,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ($self) = @_;
    $self->_assert_connection_usable;
    Selecto::Error->throw( 'invalid_transaction',
        'read value formats require an open transaction' )
      unless $self->_transaction_open;
    $self->dbh->do(
q{SET LOCAL DateStyle TO 'ISO, YMD'; SET LOCAL IntervalStyle TO 'postgres'}
    );
    return $self;
}

sub stream_query {
    return Selecto::DieScope::selecto( \&stream_query,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $statement, %options ) = @_;
    local $self->{_selecto_db_context} =
      exists( $options{db_context} )
      ? Selecto::DBContext->validate( $self, $options{db_context} )
      : $self->{_selecto_db_context};
    $self->_execution_db_context;
    $self->_assert_connection_usable;
    unless ( $options{bounded} ) {

        # DBD::Pg runs the whole statement and buffers its rows at execute,
        # so the session check right after it covers every row.
        my $source = $statement;
        $statement = $self->_canonical_statement($statement)
          if blessed($statement)
          && !$options{export_scalars}
          && $self->_canonical_requested(%options);
        return $self->_guarded_read( $source,
            sub { return $self->SUPER::stream_query( $statement, %options ) } );
    }
    Selecto::Error->throw( 'unsupported_feature',
        'bounded streaming requires a real PostgreSQL DBI handle' )
      unless $self->supports('stream') && $self->bounded_stream_supported;
    Selecto::Error->throw( 'invalid_stream',
        'stream_query requires a Selecto statement' )
      unless blessed($statement) && $statement->isa('Selecto::Statement');
    my $size = $options{fetch_size} // 1;
    Selecto::Error->throw( 'invalid_stream',
        'stream fetch size must be a positive integer' )
      unless !ref($size) && "$size" =~ /\A[1-9]\d*\z/;
    my $canonical = $self->_canonical_requested(%options);
    require Selecto::PostgreSQL::Stream;
    return Selecto::PostgreSQL::Stream->new(
        adapter   => $self,
        statement => $canonical && !$options{export_scalars}
        ? $self->_canonical_statement($statement)
        : $statement,
        compile => $self->{_selecto_stream_compile} ? sub {
            my $compiled = $self->{_selecto_stream_compile}->();
            return $canonical && !$options{export_scalars}
              ? $self->_canonical_statement($compiled)
              : $compiled;
        }
        : undef,
        fetch_size       => $size,
        canonical_values => $canonical
    );
}

# A stream decodes canonical values in Perl, cell by cell, when they are asked
# for; otherwise its rows are the driver's values.
sub _stream_decoder {
    my ( $self, %options ) = @_;
    return $self->_canonical_requested(%options)
      ? sub { return $self->_decode(@_); }
      : sub { return $_[0]; };
}

sub _canonical_requested {
    my ( $self, %options ) = @_;
    return 1 if $options{export_scalars};
    return (
        exists( $options{canonical_values} ) ? $options{canonical_values}
        : $self->canonical_values
      ) ? 1
      : 0;
}

# The guard suppresses an oversized value on the server before DBI receives
# it, and adds a sentinel that the bounded consumer must reject. No truncation
# is presented as a successful value. Placeholders and their order are unchanged.
sub bounded_result_statement {
    return Selecto::DieScope::selecto( \&bounded_result_statement,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $statement, %args ) = @_;
    my ( $cap, $rows ) = @args{qw(max_cell_bytes max_rows)};
    Selecto::Error->throw( 'invalid_query', 'invalid bounded result limits' )
      if grep { !defined($_) || ref($_) || "$_" !~ /\A[1-9][0-9]{0,9}\z/ }
      ( $cap, $rows );
    my ( @values, @overflow, %seen );
    for my $name ( @{ $statement->columns } ) {
        Selecto::Error->throw( 'unsupported_feature',
            'bounded results require unique named columns' )
          unless defined($name)
          && !ref($name)
          && length($name)
          && !$seen{$name}++;
        my $column = 'selecto_bounded.' . $self->_sql_name($name);
        my $large  = "octet_length(CAST($column AS TEXT)) > " . int($cap);
        push @values, "CASE WHEN $large THEN NULL ELSE $column END AS "
          . $self->_sql_name($name);
        push @overflow, "($large)";
    }
    Selecto::Error->throw( 'invalid_query', 'bounded results need columns' )
      unless @values;
    push @values,
        'CASE WHEN '
      . join( ' OR ', @overflow )
      . ' THEN 1 ELSE 0 END AS selecto_transfer_overflow';

    # Fence the computed projection: volatile expressions must be evaluated
    # once, so the size predicate and emitted cell inspect the same value.
    # Cap materialization at the finite transfer row allowance.
    my $prefix  = 'WITH selecto_bounded AS MATERIALIZED (SELECT * FROM (';
    my $guarded = Selecto::Statement->new(
        sql => $prefix
          . $statement->sql
          . ') AS selecto_source LIMIT '
          . int($rows)
          . ') SELECT '
          . join( ', ', @values )
          . ' FROM selecto_bounded LIMIT '
          . int($rows),
        params  => $statement->params,
        columns => [ @{ $statement->columns }, 'selecto_transfer_overflow' ],
        adapter_name => $self->name
    );
    _with_relations( $guarded, $statement );

    # Canonical values are formatted in the wrapped statement's SELECT list,
    # so the size guard measures the canonical text.
    my $plan = $PROJECTION{$statement};
    $PROJECTION{$guarded} = {
        %$plan,
        sql       => $guarded->sql,
        start     => length($prefix) + $plan->{start},
        formatted => undef
      }
      if $plan && $plan->{sql} eq $statement->sql;
    return $guarded;
}

sub placeholder {
    my ( $self, $index ) = @_;
    Selecto::Error->throw( 'invalid_query',
        'placeholder index must be positive' )
      unless defined($index) && "$index" =~ /\A[1-9]\d*\z/;
    return '$' . int($index);
}

sub normalize_type {
    my ( $self, $name ) = @_;
    return {
        int4        => 'integer',
        numeric     => 'decimal',
        timestamptz => 'utc_datetime'
    }->{"$name"} // 'unknown';
}

# A managed transaction begins READ COMMITTED explicitly, so a session or
# database default (default_transaction_isolation) cannot change the isolation
# a write and its post-image scope check run under.
#
# For a single write on a live DBD::Pg handle BEGIN carries the level: one
# statement, one round trip. DBI's begin_work cannot do that (DBD::Pg sends a
# bare "begin" of its own before the next statement, and SET TRANSACTION would
# be a second round trip), so that transaction is opened as text and AutoCommit
# stays on while it is open, as it does for a read's own transaction
# (_pg_begin_read). The adapter remembers that the transaction is its own, and
# ends it as text too. Only a transaction
# that runs nothing but the library's statements is opened this way
# (_selecto_library_transaction): host code inside Selecto::Engine::transaction
# keeps a begin_work transaction, with AutoCommit off and DBI's rollback, and
# so does any other handle.
sub _begin_transaction {
    my ($self) = @_;
    if ( $self->_execution_db_context ) {
        my $library = $self->{_selecto_library_transaction};
        $self->SUPER::_begin_transaction unless $library;
        $self->{_selecto_pg_own_transaction} = 1 if $library;
        my $ok = eval {
            $self->_pg_context_statement(
                $library
                ? 'BEGIN ISOLATION LEVEL READ COMMITTED; '
                : 'SET TRANSACTION ISOLATION LEVEL READ COMMITTED; ',
                1
            );
            1;
        };
        unless ($ok) {
            my $error = $@;
            eval { $self->_rollback_transaction; 1 }
              or die $self->_undo_failed($error);
            die $error;
        }
        return;
    }
    my $dbh = $self->{dbh};
    return $self->_begin_transaction_through_dbi
      unless $self->{_selecto_library_transaction}
      && $self->_pg_session_checked
      && eval { $dbh->{AutoCommit} };
    $self->_transaction_text(
        'BEGIN ISOLATION LEVEL READ COMMITTED',
        'database transaction could not begin'
    );
    $self->{_selecto_pg_own_transaction} = 1;
    return;
}

# Stock DBD::Pg cannot tell locally whether the host has a transaction open (a
# raw BEGIN leaves AutoCommit on): pg_ping asks the server, a round trip before
# the write's BEGIN. A single write on an idle-looking handle (the transaction
# _begin_transaction opens as text) asks in its BEGIN's own round trip
# instead: BEGIN and a SELECT go as one simple query, and the SELECT says
# whether that BEGIN started the transaction. PostgreSQL documents that
# statement_timestamp() and transaction_timestamp() are equal in the first
# command of a transaction; every statement of one simple query shares the
# statement timestamp, and a transaction the host opened began with an earlier
# message. Inside the host's transaction a bare BEGIN changes nothing (the
# server only warns; the warning is not passed on), and the write takes a
# savepoint there as before. A host transaction that has failed refuses the
# BEGIN (25P02) with nothing run, as it refused the savepoint. The SELECT also
# reads the isolation level: when a session default other than READ COMMITTED
# gave the new transaction another one, it is rolled back and begun again with
# the level, and this adapter asks pg_ping first from then on.
my $BEGIN_OR_JOIN =
    q{BEGIN; SELECT pg_catalog.statement_timestamp() OPERATOR(pg_catalog.=) }
  . q{pg_catalog.transaction_timestamp(), pg_catalog.current_setting('transaction_isolation')};

sub _managed_transaction {
    my ( $self, $operation ) = @_;
    if ( $self->_execution_db_context ) {
        if (   $self->{_selecto_library_transaction}
            && $self->_pg_session_checked
            && $self->dbh->{AutoCommit}
            && !$self->{_selecto_pg_own_transaction}
            && !$self->{_selecto_pg_isolation_default} )
        {
            local $self->{_selecto_pg_context_begun};
            my $state;
            my $ok = eval {
                local $self->dbh->{PrintWarn} = 0;
                $state = $self->_pg_context_statement( 'BEGIN; ', 'detect' );
                1;
            };
            unless ($ok) {
                my $error = $@;
                return $self->_unjoined_transaction( $operation, $error )
                  unless defined $self->{_selecto_pg_context_begun};
                if ( $self->{_selecto_pg_context_begun} ) {
                    $self->{_selecto_pg_own_transaction} = 1;
                    eval { $self->_rollback_transaction; 1 }
                      or die $self->_undo_failed($error);
                }
                die $error;
            }
            return $self->_savepoint_transaction($operation) unless $state->[0];
            $self->{_selecto_pg_own_transaction} = 1;
            if ( $state->[1] ne 'read committed' ) {
                $self->{_selecto_pg_isolation_default} = 1;
                $self->_rollback_transaction;
                return $self->_own_transaction($operation);
            }
            return $self->_own_transaction( $operation, 1 );
        }
        if ( $self->_transaction_open ) {
            $self->_pg_context_statement( '', 0 );
            return $self->_savepoint_transaction($operation);
        }
        return $self->_own_transaction($operation);
    }
    my $dbh = $self->{dbh};
    return $self->SUPER::_managed_transaction($operation)
      unless $self->{_selecto_library_transaction}
      && !$self->{_selecto_pg_own_transaction}
      && !$self->{_selecto_pg_isolation_default}
      && $self->_pg_session_checked
      && !$dbh->can('pg_transaction_status')
      && eval { $dbh->{AutoCommit} };
    $self->_refuse_pending_result;
    my @row;
    my $ok = eval {
        local $dbh->{PrintWarn} = 0;
        @row = $dbh->selectrow_array($BEGIN_OR_JOIN);
        1;
    };
    return $self->_unjoined_transaction(
        $operation,
        $ok
        ? Selecto::SQL::_dbi_error( $dbh,
            'database transaction could not begin' )
        : $@
    ) unless $ok && @row == 2;
    my ( $first, $isolation ) = @row;
    return $self->_savepoint_transaction($operation) unless $first;
    $self->{_selecto_pg_own_transaction} = 1;
    if ( ( $isolation // '' ) ne 'read committed' ) {
        $self->{_selecto_pg_isolation_default} = 1;
        eval { $self->_rollback_transaction; 1 }
          or die $self->_transaction_control_error($@);
        return $self->_own_transaction($operation);
    }
    return $self->_own_transaction( $operation, 1 );
}

# The BEGIN and its SELECT failed. With a failed host transaction (25P02) the
# server ran nothing, and the write fails as its savepoint did. Otherwise the
# connection is asked, as it was before the write: busy is refused, lost
# fails at the write's own BEGIN, idle means nothing ran, and an open
# transaction whose owner cannot be told is not used again.
sub _unjoined_transaction {
    my ( $self, $operation, $error ) = @_;
    die $self->_transaction_control_error($error)
      if ( eval { $self->{dbh}->state } // '' ) eq '25P02';
    my $status = $self->_pg_transaction_status;

    # An interrupted BEGIN may have reached the server. Never retry native
    # control flow; keep its identity after discarding any non-idle connection.
    if ( defined blessed($error) ) {
        if ( $status != 0 ) {
            Selecto::Adapter::_quarantine_handle( $self->{dbh} );
            eval {
                local $self->{dbh}{PrintError} = 0;
                $self->{dbh}->disconnect;
            };
        }
        die $error;
    }
    return $self->_own_transaction($operation)    if $status == 4;
    _refuse_connection_state('active')            if $status == 1;
    die $self->_transaction_control_error($error) if $status == 0;
    Selecto::Adapter::_quarantine_handle( $self->{dbh} );
    eval { local $self->{dbh}{PrintError} = 0; $self->{dbh}->disconnect };
    _refuse_connection_state('unknown');
}

# One transaction-control statement of the library's own transaction. It fails
# as begin_work and commit do: with the driver's error, whether or not the
# handle raises errors by itself.
sub _transaction_text {
    my ( $self, $sql, $failure ) = @_;
    my $dbh = $self->{dbh};
    my $result;
    my $ok = eval { $result = $dbh->do($sql); 1 };
    return if $ok && defined $result;
    die( $ok ? Selecto::SQL::_dbi_error( $dbh, $failure ) : $@ );
}

sub _begin_transaction_through_dbi {
    my ($self) = @_;
    $self->SUPER::_begin_transaction;
    my $ok = eval {
        $self->dbh->do('SET TRANSACTION ISOLATION LEVEL READ COMMITTED');
        1;
    };
    unless ($ok) {
        my $error = $@;
        die $error if eval { $self->_rollback_transaction; 1 };
        die $self->_undo_failed($error);
    }
    return;
}

sub _commit_transaction {
    my ($self) = @_;
    my $dbh    = $self->{dbh};
    my $own    = $self->{_selecto_pg_own_transaction};

    # PostgreSQL answers the COMMIT of a failed transaction with ROLLBACK and no
    # error, and DBD::Pg reports success: only the command tag tells. (DBD::Pg
    # follows a COMMIT sent as text. A host's callback on commit still runs, and
    # the transaction is asked first.)
    if ( eval { $dbh->isa('DBI::db') && $dbh->{Driver}{Name} eq 'Pg' } ) {
        if ( !$own && ( $dbh->{Callbacks} // {} )->{commit} ) {
            _refuse_rolled_back() if $self->_pg_transaction_status == 3;
            $self->SUPER::_commit_transaction;
        }
        else {
            my $sth = $dbh->prepare( 'COMMIT', { pg_server_prepare => 0 } );
            die Selecto::SQL::_dbi_error( $sth // $dbh,
                'database transaction could not commit' )
              unless $sth && $sth->execute;
            _refuse_rolled_back() if $sth->{pg_cmd_status} eq 'ROLLBACK';
        }
    }
    elsif ($own) {
        $self->_transaction_text( 'COMMIT',
            'database transaction could not commit' );
    }
    else {
        $self->SUPER::_commit_transaction;
    }
    delete $self->{_selecto_pg_own_transaction};
    return;
}

# The answer that a statement gets in a transaction that has already failed.
sub _refuse_rolled_back {
    Selecto::Error->throw(
        'query_error',
        'the transaction had already failed: the database rolled it back',
        {
            cause        => 'database_error',
            sqlstate     => '25P02',
            category     => 'database_error',
            commit_state => 'rolled_back'
        }
    );
}

sub _commit_failure {
    my ( $self, $cause ) = @_;
    my $error = $self->SUPER::_commit_failure($cause);
    delete $self->{_selecto_pg_own_transaction}
      if $error->code eq 'transaction_outcome_unknown';
    return $error;
}

# An error with a SQLSTATE is the server's answer, unless it ended the connection or
# tells of a disk that is full (53100) or fails (58).
sub _commit_refused {
    my ( $self, $error ) = @_;
    return 1 if $self->SUPER::_commit_refused($error);
    my $state = $error->details->{sqlstate} // '';
    return 0 if $state eq '' || $state =~ /\A(?:08|40003|53100|57P|58)/;
    return $self->_pg_transaction_status == 4 ? 0 : 1;
}

sub _rollback_transaction {
    my ( $self, @context ) = @_;
    return $self->SUPER::_rollback_transaction(@context)
      unless delete $self->{_selecto_pg_own_transaction};
    my $dbh = $self->{dbh};

    # (After a COMMIT that failed the server has already ended the transaction;
    # its "no transaction in progress" warning is not the host's to see.)
    return if eval {
        local $dbh->{PrintError} = 0;
        local $dbh->{PrintWarn}  = 0;
        local $dbh->{RaiseError} = 1;
        defined( $dbh->do('ROLLBACK') );
    };

   # A transaction that cannot be ended is not left open for the host to commit.
    Selecto::Adapter::_quarantine_handle($dbh);
    eval { local $dbh->{PrintError} = 0; $dbh->disconnect };
    Selecto::Error->throw(
        'transaction_state_unsafe',
        'the write could not be rolled back: the connection was closed',
        { state => 'unknown', reason => 'session_not_restored' }
    );
}

sub insert_admission_storage {
    return Selecto::DieScope::selecto( \&insert_admission_storage,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $command, $types ) = @_;
    $self->_assert_connection_usable;
    my $dbh  = $self->dbh;
    my $fail = sub {
        Selecto::Error->throw( 'query_rule_not_evaluable',
            'PostgreSQL cannot establish the guarded insert storage contract' );
    };
    $fail->()
      unless eval { $dbh->isa('DBI::db') && $dbh->{Driver}{Name} eq 'Pg' };
    my $table =
      $self->_sql_name( Selecto::Identifier::checked( $command->relation ) );

 # A graph reads each table's columns once (Selecto::SQL::execute_graph_unsafe).
    my $read    = $self->{_selecto_insert_storage};
    my $columns = $read && $read->{$table};
    $columns //= $self->_insert_admission_columns( $table, $fail );
    $read->{$table} = $columns if $read;
    my %storage;
    for my $field ( keys %$types ) {
        my $column = $columns->{$field};
        $fail->() unless $column && !$column->{attgenerated};
        my $domain = $column->{typtype} eq 'd';

        # A domain is cast to itself (qualified), its base checked below.
        my $qualified = $self->_sql_name( $column->{type_schema} ) . '.'
          . $self->_sql_name( $column->{typname} );
        my ( $name, $declaration ) = @{$column}{qw(base_name base_declaration)};
        my $builtin = $column->{base_schema} eq 'pg_catalog'
          && $column->{base_typtype} eq 'b';
        $fail->()
          unless $domain
          || $column->{type_schema} eq 'pg_catalog'
          || $column->{base_citext};
        my $type = $types->{$field};
        my ( $cast, $collation, $profile );
        if ( $type eq 'integer' || $type eq 'bigint' ) {
            $fail->() unless $builtin && $name =~ /\A(?:int2|int4|int8)\z/;
            $cast =
                $domain
              ? $qualified
              : { int2 => 'SMALLINT', int4 => 'INTEGER', int8 => 'BIGINT' }
              ->{$name};
        }
        elsif ( $type eq 'boolean' ) {
            $fail->() unless $builtin && $name eq 'bool';
            $cast = $domain ? $qualified : 'BOOLEAN';
        }
        elsif ( $type eq 'decimal' ) {
            $fail->()
              unless !$domain
              && $builtin
              && $name eq 'numeric'
              && $column->{declaration} =~ /\Anumeric(?:\(\d+,-?\d+\))?\z/;
            $cast = $column->{declaration};
        }
        elsif ( $type eq 'date' ) {
            $fail->() unless $builtin && $name eq 'date';
            $cast = $domain ? $qualified : 'DATE';
        }
        elsif ( $type eq 'uuid' ) {
            $fail->() unless $builtin && $name eq 'uuid';
            $cast    = $domain ? $qualified : 'pg_catalog.uuid';
            $profile = 'uuid';
        }
        elsif ( $builtin && $name eq 'uuid' ) {

            # uuid compares canonically; a candidate must already be in
            # canonical text form (checked against the cast's output).
            $cast    = $domain ? $qualified : 'pg_catalog.uuid';
            $profile = 'uuid';
        }
        else {
            if ( $column->{base_citext} ) {

                # citext: compared with the extension's own operators, which
                # PostgreSQL chooses for the citext-typed cast.
                $cast = $qualified;
            }
            else {
                $fail->()
                  unless $builtin
                  && $name =~ /\A(?:text|varchar)\z/
                  && $declaration =~
                  /\A(?:text|character varying(?:\(\d+\))?)\z/;
                $cast = $domain ? $qualified : $column->{declaration};
            }
            $fail->()
              unless defined( $column->{collname} )
              && defined( $column->{collation_schema} );
            $collation =
                $self->_sql_name( $column->{collation_schema} ) . '.'
              . $self->_sql_name( $column->{collname} );
        }
        $storage{$field} = {
            cast => $cast,
            defined($collation) ? ( collation => $collation ) : (),
            defined($profile)   ? ( profile   => $profile )   : ()
        };
    }
    return \%storage;
}

sub _insert_admission_columns {
    my ( $self, $table, $fail ) = @_;
    my $dbh = $self->dbh;

    # Storage typing needs only the target oid. TA005's transforming
    # BEFORE INSERT trigger is classified only if RETURNING fails its guard.
    my $relation = $dbh->selectrow_hashref(
        q{
        SELECT CAST(pg_catalog.to_regclass(CAST(? AS pg_catalog.text)) AS pg_catalog.oid) AS oid
    }, undef, $table
    );
    $fail->() unless $relation && defined( $relation->{oid} );

    # Each column's type, and its base type through any domain chain (a
    # cast to the domain enforces its CHECK constraints, as PostgreSQL does
    # natively), with whether that base is the citext extension's own type
    # (a member of the citext extension in the extension's own schema).
    my $rows = $dbh->selectall_arrayref(
        q{
        WITH RECURSIVE b(att, oid, depth) AS (
          SELECT a.attname, a.atttypid, 0 FROM pg_catalog.pg_attribute a
          WHERE a.attrelid OPERATOR(pg_catalog.=) CAST(? AS pg_catalog.oid) AND a.attnum OPERATOR(pg_catalog.>) 0 AND NOT a.attisdropped
          UNION ALL
          SELECT b.att, t.typbasetype, b.depth OPERATOR(pg_catalog.+) 1 FROM b JOIN pg_catalog.pg_type t ON t.oid OPERATOR(pg_catalog.=) b.oid
          WHERE t.typtype OPERATOR(pg_catalog.=) 'd' AND b.depth OPERATOR(pg_catalog.<) 16)
        SELECT a.attname, t.typname, n.nspname AS type_schema, CAST(t.typtype AS pg_catalog.text) AS typtype,
          pg_catalog.format_type(a.atttypid,a.atttypmod) AS declaration,
          a.attgenerated, col.collname, cn.nspname AS collation_schema,
          bt.typname AS base_name, bn.nspname AS base_schema, CAST(bt.typtype AS pg_catalog.text) AS base_typtype,
          pg_catalog.format_type(bt.oid, CASE WHEN t.typtype OPERATOR(pg_catalog.=) 'd' THEN t.typtypmod ELSE a.atttypmod END) AS base_declaration,
          CAST(EXISTS (SELECT 1 FROM pg_catalog.pg_depend d JOIN pg_catalog.pg_extension e ON e.oid OPERATOR(pg_catalog.=) d.refobjid
            WHERE d.classid OPERATOR(pg_catalog.=) CAST('pg_catalog.pg_type' AS pg_catalog.regclass) AND d.objid OPERATOR(pg_catalog.=) bt.oid
              AND d.deptype OPERATOR(pg_catalog.=) 'e' AND e.extname OPERATOR(pg_catalog.=) CAST('citext' AS pg_catalog.name)
              AND e.extnamespace OPERATOR(pg_catalog.=) bt.typnamespace) AS pg_catalog.int4) AS base_citext
        FROM pg_catalog.pg_attribute a
        JOIN pg_catalog.pg_type t ON t.oid OPERATOR(pg_catalog.=) a.atttypid
        JOIN pg_catalog.pg_namespace n ON n.oid OPERATOR(pg_catalog.=) t.typnamespace
        JOIN b ON b.att OPERATOR(pg_catalog.=) a.attname
        JOIN pg_catalog.pg_type bt ON bt.oid OPERATOR(pg_catalog.=) b.oid AND bt.typtype OPERATOR(pg_catalog.<>) 'd'
        JOIN pg_catalog.pg_namespace bn ON bn.oid OPERATOR(pg_catalog.=) bt.typnamespace
        LEFT JOIN pg_catalog.pg_collation col ON col.oid OPERATOR(pg_catalog.=) a.attcollation
        LEFT JOIN pg_catalog.pg_namespace cn ON cn.oid OPERATOR(pg_catalog.=) col.collnamespace
        WHERE a.attrelid OPERATOR(pg_catalog.=) CAST(? AS pg_catalog.oid) AND a.attnum OPERATOR(pg_catalog.>) 0 AND NOT a.attisdropped
    }, { Slice => {} }, $relation->{oid}, $relation->{oid}
    );
    return { map { $_->{attname} => $_ } @$rows };
}

sub normalize_error {
    return Selecto::DieScope::selecto( \&normalize_error,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $error ) = @_;

    # Blessed host exceptions (including signal/timeout objects) are control
    # flow. DBI driver failures are strings and retain the normal refusal map.
    return $error if defined( blessed($error) );

    my $text  = eval { "$error" }          // '';
    my $state = eval { $self->dbh->state } // '';

# (DBI's restore after a failed rollback clears the handle: the text is what is left.)
    return Selecto::Error->new(
        code    => 'query_error',
        message => 'Execution failed',
        details => {
            cause    => 'database_error',
            sqlstate => '57014',
            category => 'query_canceled'
        }
      )
      if $state eq ''
      && $text =~
/\ADBD::Pg::\w+ \w+ failed: ERROR:\s+canceling statement due to (?:user request|statement timeout)\b/;

    # The SQLSTATE decides the kind whenever the driver reports one: an
    # integrity state (class 23) names it, and any other state is never a
    # constraint kind, whatever the text says (PostgreSQL quotes caller
    # values in the primary message of conversion errors, and a function may
    # raise any text). Only without a SQLSTATE is the server's primary message
    # (the first line, after DBI's prefix) read, against patterns anchored at
    # its start. Names (field, relation) are read from that message too; at
    # the driver's verbose error level it starts with the SQLSTATE.
    my ($primary) = $text =~
/\A(?:DBD::Pg::\w+ \w+ failed: )?(?:ERROR:\s+(?:[0-9A-Z]{5}: )?)?([^\n]*)/;
    $primary //= '';

    # Names are given only for a violation the server places in a table and
    # that the sent statement raised itself. One raised inside a trigger or a
    # function (the server gives it a CONTEXT), or with no table at all (a
    # trigger's own RAISE), belongs to some other statement: it keeps its
    # kind and names nothing. Without the server's fields (a handle that is
    # not DBD::Pg's, or an error that is not the handle's last) the text is
    # all there is, as before.
    my $origin = length($state) ? $self->_error_origin($text) : undef;
    my $own    = !$origin
      || ( defined( $origin->{table_name} ) && !defined( $origin->{context} ) );
    my %where =
      $origin && $own
      ? (
        relation => $origin->{table_name},
        defined( $origin->{schema_name} )
        ? ( schema => $origin->{schema_name} )
        : ()
      )
      : ();
    my $kind = sub {
        my ( $sqlstate, $pattern ) = @_;
        return $state eq $sqlstate  ? 1 : 0 if length $state;
        return $primary =~ $pattern ? 1 : 0;
    };
    if (
        $kind->(
            '23502',
qr/\Anull value in column "[^"]+"[^\n]*violates not-null constraint/i
        )
      )
    {
        my ($field) =
          $primary =~ /\Anull value in column "([A-Za-z_][A-Za-z0-9_]*)"/i;
        my ($relation) =
          $primary =~
/\Anull value in column "[^"]+" of relation "([A-Za-z_][A-Za-z0-9_]*)"/i;
        ( $field, $relation ) = () unless $own;
        my %details = ( constraint => 'not_null' );
        $details{field}    = $field    if defined $field;
        $details{relation} = $relation if defined $relation;
        %details           = ( %details, %where );
        return Selecto::Error->new(
            code    => 'database_not_null_violation',
            message => defined($field)
            ? "Required field $field was not provided."
            : 'A required database field was not provided.',
            details => \%details,
        );
    }
    if (
        $kind->(
            '23505', qr/\Aduplicate key value violates unique constraint/i
        )
      )
    {
        # DETAIL starts "Key (columns)=(values)": the columns come first.
        # Only the first DETAIL line is the server's, and it is read from
        # its start: a key value can hold a line break and text shaped like
        # another DETAIL line. A column is a plain name, or a quoted one
        # ("Mixed", "order") holding a plain name; a key on an expression
        # (btrim(name)) or on any other name gives no fields.
        my ($detail) = $text =~ /^(DETAIL:[^\n]*)/m;
        my $column = qr/(?:[A-Za-z_][A-Za-z0-9_]*|"[A-Za-z_][A-Za-z0-9_]*")/;
        my ($field_list) =
          ( $detail // '' ) =~ /\ADETAIL:\s+Key \(($column(?:, $column)*)\)=/;
        my @fields =
          defined($field_list)
          ? map { tr/"//dr } split( /, /, $field_list )
          : ();
        my ($key) =
          $primary =~ /violates unique constraint "([A-Za-z_][A-Za-z0-9_]*)"/;
        return $self->_unique_violation( [] ) unless $own;
        return $self->_unique_violation( \@fields, $key, \%where );
    }

    # PostgreSQL 18 reports a foreign key declared RESTRICT (ON DELETE or ON
    # UPDATE) with a state and a wording of its own, 23001; older servers
    # report it, like every other foreign key, as 23503.
    if (
        $kind->(
            '23503',
qr/\A(?:insert or update|update or delete) on table "[^"]+" violates foreign key constraint "/i
        )
        || $kind->(
            '23001',
qr/\Aupdate or delete on table "[^"]+" violates RESTRICT setting of foreign key constraint "/i
        )
      )
    {
        return Selecto::Error->new(
            code    => 'database_foreign_key_violation',
            message =>
              'A referenced record does not exist or is not available.',
            details => { constraint => 'foreign_key' },
        );
    }
    if (
        $kind->(
            '23514',
qr/\A(?:new row for relation "[^"]+"|value for domain [A-Za-z_][A-Za-z0-9_.]*) violates check constraint "/i
        )
      )
    {
        return Selecto::Error->new(
            code    => 'database_check_violation',
            message => 'A database validation constraint was not satisfied.',
            details => { constraint => 'check' },
        );
    }
    return $self->SUPER::normalize_error($error);
}

# What the server reports about the handle's last error (its PG_DIAG
# fields), when that error is the one in $text: the schema and table the
# broken constraint belongs to, and the CONTEXT it gives an error raised
# inside a trigger, a function or a remote command. Only whether there is a
# CONTEXT is used, never its text.
sub _error_origin {
    my ( $self, $text ) = @_;
    my $dbh = $self->{dbh};
    return unless blessed($dbh) && $dbh->can('pg_error_field');
    my %field = map {
        my $value = eval { $dbh->pg_error_field($_) };
        ( $_ => defined($value) && length($value) ? "$value" : undef )
    } qw(message_primary schema_name table_name context);
    return
      unless defined( $field{message_primary} )
      && index( $text, $field{message_primary} ) >= 0;
    return \%field;
}

sub supports {
    return Selecto::DieScope::selecto( \&supports,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $feature ) = @_;

    # A subclass that replaces execute_query keeps its own signature: engines
    # send it canonical_values only if it says so by overriding supports.
    return $self->can('execute_query') == \&execute_query ? 1 : 0
      if "$feature" eq 'canonical_values';
    return
         "$feature" eq 'transactions'
      || "$feature" eq 'returning'
      || "$feature" eq 'rollup'
      || "$feature" eq 'set_operations'
      || "$feature" eq 'cube'
      || "$feature" eq 'grouping_sets'
      || "$feature" eq 'window_functions'
      || "$feature" eq 'text_search'
      || "$feature" eq 'cte'
      || "$feature" eq 'recursive_cte'
      || "$feature" eq 'lateral_join'
      || "$feature" eq 'json_rowset'
      || "$feature" eq 'right_join'
      || "$feature" eq 'full_join'
      || "$feature" eq 'stream'
      || "$feature" eq 'projection_sum'
      || "$feature" eq 'row_locks'
      || "$feature" eq 'value_expressions'
      || "$feature" eq 'json_text'
      || "$feature" eq 'array_rowset'
      || "$feature" eq 'array_predicates'
      || "$feature" eq 'json_contains'
      || "$feature" eq 'json_exists'
      || "$feature" eq 'date_trunc'
      || "$feature" eq 'statistical_aggregates'
      || "$feature" eq 'quantified_comparison'
      || "$feature" eq 'set_operations_all'
      || "$feature" eq 'export_scalars'
      || "$feature" eq 'buckets' ? 1 : 0;
}

# Without canonical_values (the default) rows hold exactly what DBD::Pg
# returns. canonical_values => 1 asks for canonical values; see RESULT VALUES
# in the POD. export_scalars => 1 asks for canonical export scalars: NUMERIC
# keeps the text PostgreSQL writes for it (plain notation at the column's
# scale), a boolean is a JSON::PP boolean and json/jsonb is the decoded JSON
# value; every other value is canonical. Export scalars are decoded in Perl.
sub execute_query {
    return Selecto::DieScope::selecto( \&execute_query,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $statement, %options ) = @_;
    local $self->{_selecto_db_context} =
      exists( $options{db_context} )
      ? Selecto::DBContext->validate( $self, $options{db_context} )
      : $self->{_selecto_db_context};
    $self->_execution_db_context;
    $self->_assert_connection_usable;

    # Only ordinary materialized reads can supply the entire frame upfront.
    local $self->{_selecto_pg_pipeline_eligible} = 1;

    # See READS in the POD.
    return $self->_guarded_read( $statement,
        sub { return $self->_execute_raw( $statement, %options ) } );
}

sub _execute_raw {
    my ( $self, $statement, %options ) = @_;
    if ( $options{export_scalars} ) {
        local $self->{_selecto_export_scalars} = 1;
        return $self->_execute_read_rows($statement);
    }
    unless ( $self->_canonical_requested(%options) ) {
        local $self->{_selecto_raw_values} = 1;
        return $self->_execute_read_rows($statement);
    }
    return $self->_execute_read_rows( $self->_canonical_statement($statement) );
}

# Keep the usual canonical/export transformations and decoder around the
# driver's materialized result. Streams and host-owned transactions use DBI.
sub _execute_read_rows {
    my ( $self, $statement ) = @_;
    if ( my $bounded = delete $self->{_selecto_pg_pipeline_bounded} ) {
        return $self->_execute_pipeline_bounded_rows( $statement, $bounded );
    }
    return $self->SUPER::execute_query($statement)
      unless $self->{_selecto_pg_pipeline_frame};
    my $dbh = $self->{dbh};
    my ( $frame, $error );
    {
        local $dbh->{RaiseError} = 0;
        local $dbh->{PrintError} = 0;
        my $ok = eval {
            $frame = $dbh->pg_pipeline(
                [
                    { sql => 'BEGIN READ ONLY NOT DEFERRABLE' },
                    {
                        sql    => $self->_query_transport_sql($statement),
                        params => $statement->params,
                        sync   => 1
                    },
                    { sql => 'ROLLBACK' },
                ]
            );
            1;
        };
        $error = $self->normalize_error(
            $ok ? ( $dbh->errstr || 'query execution failed' ) : $@ )
          if !$ok || !$frame || $frame->[0]{error} || $frame->[1]{error};
    }

    # A rollback result and idle status are both required. A read may change
    # session state; never return its answer while its frame remains open.
    unless ( $frame
        && @$frame == 3
        && !$frame->[2]{error}
        && $frame->[2]{status} eq 'PGRES_COMMAND_OK'
        && eval { $dbh->pg_transaction_status == 0 } )
    {
        my $ending = $self->_transaction_control_error(
            'the pipelined read could not be ended');
        Selecto::Adapter::_quarantine_handle($dbh);
        eval { local $dbh->{PrintError} = 0; $dbh->disconnect };
        die( defined($error) ? $error : $ending );
    }
    die $error if defined $error;
    my $rows    = $frame->[1]{rows};
    my $decoded = eval { $self->_decode_rows( $rows, $frame->[1]{types} ); 1 };
    die $self->normalize_error($@) unless $decoded;
    return { columns => $statement->columns, rows => $rows };
}

sub _execute_pipeline_bounded_rows {
    my ( $self, $statement, $bounded ) = @_;
    my $dbh = $self->{dbh};
    my $ms  = $bounded->{timeout_ms};
    my $zone_col =
      $bounded->{want_zone} ? q{, pg_catalog.current_setting('TimeZone')} : '';
    my $timeout_sql =
q{SELECT current_ceiling.prior, pg_catalog.set_config('statement_timeout', }
      . q{CAST(CASE WHEN current_ceiling.ms OPERATOR(pg_catalog.>) 0 AND current_ceiling.ms OPERATOR(pg_catalog.<) }
      . qq{CAST($ms AS pg_catalog.int8) THEN current_ceiling.ms ELSE CAST($ms AS pg_catalog.int8) END AS pg_catalog.text) }
      . q{OPERATOR(pg_catalog.||) 'ms', true)}
      . $zone_col
      . q{ FROM (}
      . Selecto::QueryBudget::_timeout_setting_sql()
      . q{) AS current_ceiling};
    my ( $frame, $error, $budget_error );
    {
        local $dbh->{RaiseError} = 0;
        local $dbh->{PrintError} = 0;
        my $ok = eval {
            $frame = $dbh->pg_pipeline(
                [
                    { sql => 'BEGIN READ ONLY NOT DEFERRABLE' },
                    { sql => $timeout_sql },
                    {
                        sql    => $self->_query_transport_sql($statement),
                        params => $statement->params,
                        sync   => 1
                    },
                    { sql => 'ROLLBACK' },
                ]
            );
            1;
        };
        if ( !$ok || !$frame ) {
            $error = $self->normalize_error(
                $ok ? ( $dbh->errstr || 'query execution failed' ) : $@ );
        }
        elsif ( $frame->[0]{error} || $frame->[1]{error} ) {
            $budget_error = Selecto::Error->new(
                code    => 'query_budget_unavailable',
                message => 'database query deadline could not be configured'
            );
        }
        elsif ( $frame->[2]{error} ) {
            $error =
              $self->normalize_error( $dbh->errstr
                  || 'query execution failed' );
        }
    }

    unless ( $frame
        && @$frame == 4
        && !$frame->[3]{error}
        && $frame->[3]{status} eq 'PGRES_COMMAND_OK'
        && eval { $dbh->pg_transaction_status == 0 } )
    {
        my $ending = $self->_transaction_control_error(
            'the pipelined read could not be ended');
        Selecto::Adapter::_quarantine_handle($dbh);
        eval { local $dbh->{PrintError} = 0; $dbh->disconnect };
        die(
              defined($error)        ? $error
            : defined($budget_error) ? $budget_error
            :                          $ending
        );
    }
    die $budget_error if defined $budget_error;
    die $error        if defined $error;
    if ( $bounded->{want_zone} ) {
        my $meta_row = $frame->[1]{rows}[0];
        $bounded->{zone} = ref($meta_row) eq 'ARRAY' ? $meta_row->[2] : undef;
    }
    my $rows    = $frame->[2]{rows};
    my $decoded = eval { $self->_decode_rows( $rows, $frame->[2]{types} ); 1 };
    die $self->normalize_error($@) unless $decoded;
    return { columns => $statement->columns, rows => $rows };
}

sub _pg_pipeline_available {
    my ($self) = @_;
    my $dbh = $self->{dbh};

    # Host callbacks and handle/adapter subclasses can change execute's
    # behavior. The frame API has no per-command DBI execute dispatch, so
    # preserve those hooks through the existing path.
    return 0
      if ref($self) ne __PACKAGE__
      || ref($dbh) ne 'DBI::db'
      || keys %{ $dbh->{Callbacks} // {} }
      || $dbh->{HandleError}
      || $dbh->{HandleSetErr}
      || $SIG{__WARN__};
    return 0
      if $self->can('_execute_statement') !=
      Selecto::SQL->can('_execute_statement');
    return
         $dbh->can('pg_pipeline')
      && $dbh->can('pg_transaction_status')
      && ( !$dbh->can('pg_can_pipeline') || $dbh->pg_can_pipeline );
}

# Use libpq's local transaction state when supported, otherwise retain the
# documented pg_ping mapping. Both paths distinguish raw host BEGIN.
sub _pg_transaction_status {
    my ($self) = @_;
    my $dbh = $self->{dbh};
    return eval { $dbh->pg_transaction_status } // 4
      if $dbh->can('pg_transaction_status');
    my $ping = eval { $dbh->pg_ping } // 0;
    return { 1 => 0, 2 => 1, 3 => 2, 4 => 3 }->{$ping} // 4;
}

# ---- Canonical values in SQL ------------------------------------------------
#
# Opt-in (canonical_sql => 1; by default canonical values are decoded in
# Perl). When canonical values are asked for, each top-level selection of a plain
# stored field whose declared domain type is decimal, date, naive_datetime or
# utc_datetime is formatted by PostgreSQL in the outermost SELECT list (the
# declared type is the source the datetime_format compilers use too). The
# formatted columns arrive as text, which the Perl decode leaves alone; every
# other column (integers, floats, booleans, aggregates, computed fields and
# other expressions) is decoded in Perl from its PostgreSQL result type, as
# before. Within a formatted column the expression's own type picks the
# formatter (see _canonical_format), so a timestamptz declared naive_datetime,
# a utc_datetime localized by a query timezone or a date kept as text all
# come out as the Perl decode gives them:
#
#   numeric       CAST(trim_scale(x) AS TEXT), PostgreSQL 13+ (trim_scale);
#                 before 13 decimal fields are decoded in Perl
#   date          TO_CHAR(x, 'YYYY-MM-DD'), ' BC' for BC dates
#   timestamp     TO_CHAR(x, 'YYYY-MM-DD"T"HH24:MI:SS.US') without trailing
#                 fractional zeros or point; 'TBC' for BC
#   timestamptz   the same in the session TimeZone, plus TO_CHAR(x, 'OF')
#                 unless it is +00 (and an offset's seconds, which OF omits)
#   other types   CAST(x AS TEXT)
#
# Infinities and NULL are the type's own text. The output is the ISO form
# whatever the session DateStyle. No regular expressions, no type learning:
# the SQL depends only on the compiled statement and the server version.
#
# Only the outermost SELECT list changes: ORDER BY and GROUP BY are compiled
# expressions, never output names or positions (a rollup ordered by position
# records no projection), so they still sort and group the underlying values.
# Set operations, projection sums and statements built outside compile carry
# no projection and decode in Perl.

my %CANONICAL_KIND = (
    decimal        => 'numeric',
    date           => 'date',
    naive_datetime => 'datetime',
    utc_datetime   => 'datetime'
);

# The declared type of a selected stored field, as _field_sql read it while
# compiling the selection (computed, query-source and star-dimension fallback
# fields have none).
sub _canonical_kind {
    my ( $self, $domain, $selection ) = @_;

    # Without canonical_sql nothing is formatted, so compile records nothing.
    return undef
      unless $self->canonical_sql
      && $selection->kind eq 'field'
      && ref( $self->{_field_types} ) eq 'HASH';
    my $type = $self->{_field_types}{ $selection->arguments->[0] };
    return defined($type) && !ref($type) ? $CANONICAL_KIND{$type} : undef;
}

sub _note_projection {
    my ( $self, $statement, %projection ) = @_;
    return unless grep { defined $_->[2] } @{ $projection{items} };

    # A formatted selection keeps its output name (a wrapping statement, such
    # as the bounded-result guard, selects the columns by name).
    $PROJECTION{$statement} = {
        sql     => $statement->{sql},
        start   => $projection{start},
        items   => $projection{items},
        columns => $statement->{columns}
    };
    return;
}

# The statement to run for canonical values: a copy whose outermost SELECT
# list formats the canonical columns, or the statement itself.
sub _canonical_statement {
    my ( $self, $statement ) = @_;
    return $statement unless $self->canonical_sql;
    my $plan = $PROJECTION{$statement};
    return $statement unless $plan && $plan->{sql} eq $statement->sql;
    my $version = $self->_canonical_server_version or return $statement;
    my $numeric = $version >= 130000 ? 1 : 0;
    my $sql     = $plan->{formatted}[$numeric] //=
      $self->_canonical_sql( $plan, $numeric ) // '';
    return $statement if $sql eq '';
    return _with_relations(
        Selecto::Statement->new(
            sql          => $sql,
            params       => $statement->params,
            columns      => $statement->columns,
            adapter_name => $statement->adapter_name
        ),
        $statement
    );
}

# The result columns _canonical_statement formats (for tests and diagnostics).
sub _canonical_columns {
    my ( $self, $statement ) = @_;
    my $plan = $PROJECTION{$statement};
    return ()
      unless $self->canonical_sql && $plan && $plan->{sql} eq $statement->sql;
    my $version = $self->_canonical_server_version or return ();
    my $items   = $plan->{items};
    return grep {
        defined( $items->[$_][2] )
          && ( $items->[$_][2] ne 'numeric' || $version >= 130000 )
    } 0 .. $#$items;
}

# The server version of a DBD::Pg handle (libpq reads it once, at connect), or
# undef for any other handle.
sub _canonical_server_version {
    my ($self) = @_;
    my $dbh = $self->{dbh};
    return
      eval { $dbh->isa('DBI::db') && $dbh->{Driver}{Name} eq 'Pg' }
      ? $dbh->{pg_server_version}
      : undef;
}

sub _canonical_sql {
    my ( $self, $plan, $numeric ) = @_;
    my ( $sql, $position ) = ( $plan->{sql}, $plan->{start} );
    my $text      = substr( $sql, 0, $position );
    my $formatted = 0;
    for my $index ( 0 .. $#{ $plan->{items} } ) {
        my ( $expression_length, $item_length, $kind ) =
          @{ $plan->{items}[$index] };
        $text .= ', ' if $index;
        $kind = undef if defined($kind) && $kind eq 'numeric' && !$numeric;
        if ( defined $kind ) {
            $text .=
              _canonical_format( $kind,
                '(' . substr( $sql, $position, $expression_length ) . ')' )
              . (
                $item_length == $expression_length
                ? ' AS '
                  . $self->_sql_name( $plan->{columns}[$index] )
                : substr(
                    $sql,
                    $position + $expression_length,
                    $item_length - $expression_length
                )
              );
            $formatted++;
        }
        else {
            $text .= substr( $sql, $position, $item_length );
        }
        $position += $item_length + 2;
    }
    return undef unless $formatted;
    return $text . substr( $sql, $position - 2 );
}

# The canonical text of one value, given the SQL expression x. The declared
# type says which formatters apply; the expression's PostgreSQL type picks
# one: CASE on pg_typeof of a NULL of that type (CASE WHEN FALSE THEN x END
# folds to one, and CASE resolves a domain to its base type), so x is not
# evaluated for it. A column of any other type (a date kept in a VARCHAR, say,
# or a date declared as a datetime) is its own text, which is what the Perl
# decode leaves of it under DateStyle ISO. Untyped literals take the branch's
# type; the timestamptz ones carry an explicit +00, so they do not depend on
# the session TimeZone.
sub _canonical_format {
    my ( $kind, $x ) = @_;
    my $type = "CAST(pg_catalog.pg_typeof(CASE WHEN FALSE THEN $x END) AS OID)";
    my $text = "CAST($x AS TEXT)";
    return
"CASE WHEN $type = 1700 THEN CAST(pg_catalog.trim_scale(CAST($x AS NUMERIC)) AS TEXT) ELSE $text END"
      if $kind eq 'numeric';
    return
        "CASE WHEN $type = 1082 THEN "
      . _canonical_date("CAST($x AS DATE)")
      . " ELSE $text END"
      if $kind eq 'date';

    # A naive_datetime may be a timestamptz column, a utc_datetime a naive
    # one (stored naive_utc, localized by a query timezone, or undeclared).
    return
        "CASE $type WHEN 1114 THEN "
      . _canonical_timestamp("CAST($x AS TIMESTAMP)")
      . " WHEN 1184 THEN "
      . _canonical_timestamptz("CAST($x AS TIMESTAMPTZ)")
      . " ELSE $text END";
}

# Each formatter names as few functions as it can: parsing and planning a
# function call costs more than running it for a page of rows.
sub _canonical_date {
    my ($x) = @_;
    return
"CASE WHEN pg_catalog.isfinite($x) THEN pg_catalog.to_char(CAST($x AS TIMESTAMP), 'YYYY-MM-DD')"
      . " || CASE WHEN $x < '0001-01-01' THEN ' BC' ELSE '' END ELSE CAST($x AS TEXT) END";
}

sub _canonical_local {
    my ($x) = @_;
    return q{pg_catalog.rtrim(pg_catalog.rtrim(pg_catalog.to_char(} . $x
      . q{, 'YYYY-MM-DD"T"HH24:MI:SS.US'), '0'), '.')};
}

sub _canonical_timestamp {
    my ($x) = @_;
    return
        "CASE WHEN pg_catalog.isfinite($x) THEN "
      . _canonical_local($x)
      . " || CASE WHEN $x < '0001-01-01' THEN 'TBC' ELSE '' END ELSE CAST($x AS TEXT) END";
}

# TO_CHAR's OF has no seconds. The last tz database offset with seconds
# (Africa/Monrovia's -00:44:30) ended on 1972-01-07, so later values take OF
# as it is, and earlier ones (and BC, where even +00 is kept before the TBC)
# take the exact offset.
sub _canonical_timestamptz {
    my ($x) = @_;
    my $seconds = "CAST(pg_catalog.date_part('timezone', $x) AS INTEGER) % 60";
    my $exact =
        "pg_catalog.to_char($x, 'OF') || CASE WHEN $seconds = 0 THEN ''"
      . " ELSE pg_catalog.to_char(pg_catalog.abs($seconds), '\":\"FM00') END"
      . " || CASE WHEN $x < '0001-01-02 00:00:00+00' AND pg_catalog.to_char($x, 'BC') = 'BC' THEN 'TBC' ELSE '' END";
    return
        "CASE WHEN pg_catalog.isfinite($x) THEN "
      . _canonical_local($x)
      . " || COALESCE(NULLIF(CASE WHEN $x >= '1972-01-08 00:00:00+00' THEN pg_catalog.to_char($x, 'OF')"
      . " ELSE $exact END, '+00'), '') ELSE CAST($x AS TEXT) END";
}

my %ARRAY_SQL_TYPE = (
    string  => 'TEXT',
    integer => 'BIGINT',
    decimal => 'NUMERIC',
    boolean => 'BOOLEAN',
    date    => 'DATE',
    uuid    => 'UUID',
);
my %ARRAY_OPERATOR =
  ( array_contains => '@>', array_contained => '<@', array_overlap => '&&' );

# Each value is its own bound parameter; the list is cast to the declared
# element type, so no driver array encoding is involved.
sub _compile_array_predicate {
    my ( $self, $kind, $field_sql, $element, $values, $params ) = @_;
    my $type = $ARRAY_SQL_TYPE{$element};
    my @markers =
      map { push @$params, $_; $self->placeholder( scalar @$params ) } @$values;
    return
        "$field_sql $ARRAY_OPERATOR{$kind} CAST(ARRAY["
      . join( ', ', @markers )
      . "] AS $type\[\])";
}

sub _compile_json_contains {
    my ( $self, $field_sql, $placeholder ) = @_;
    return "CAST($field_sql AS JSONB)" . ' @> ' . "CAST($placeholder AS JSONB)";
}

sub _compile_array_rowset_join {
    my ( $self, $spec, $source_sql ) = @_;
    my $columns = $self->_sql_name('value')
      . (
        defined( $spec->{ordinality} )
        ? ', ' . $self->_sql_name( $spec->{ordinality} )
        : ''
      );
    my $keyword =
        $spec->{type} eq 'cross' ? 'CROSS JOIN LATERAL'
      : $spec->{type} eq 'inner' ? 'INNER JOIN LATERAL'
      :                            'LEFT JOIN LATERAL';
    return
        "$keyword UNNEST($source_sql)"
      . ( defined( $spec->{ordinality} ) ? ' WITH ORDINALITY' : '' )
      . ' AS '
      . $self->_sql_name( $spec->{name} )
      . " ($columns)"
      . ( $spec->{type} eq 'cross' ? '' : ' ON TRUE' );
}

sub _values_cast_types {
    return {
        integer        => 'BIGINT',
        int            => 'BIGINT',
        bigint         => 'BIGINT',
        decimal        => 'NUMERIC',
        numeric        => 'NUMERIC',
        string         => 'TEXT',
        text           => 'TEXT',
        boolean        => 'BOOLEAN',
        date           => 'DATE',
        datetime       => 'TIMESTAMP',
        naive_datetime => 'TIMESTAMP',
        utc_datetime   => 'TIMESTAMPTZ',
    };
}

sub _compile_json_text {
    my ( $self, $field_sql, $segments, $params ) = @_;
    my @markers =
      map { push @$params, $_; $self->placeholder( scalar @$params ) }
      @$segments;
    return
        'JSONB_EXTRACT_PATH_TEXT(CAST('
      . $field_sql
      . ' AS JSONB), '
      . join( ', ', @markers ) . ')';
}

# A JSON null is a value here, not SQL NULL, so an existing path is never NULL.
sub _compile_json_exists {
    my ( $self, $field_sql, $segments, $params ) = @_;
    my @markers =
      map { push @$params, $_; $self->placeholder( scalar @$params ) }
      @$segments;
    return
        'JSONB_EXTRACT_PATH(CAST('
      . $field_sql
      . ' AS JSONB), '
      . join( ', ', @markers )
      . ') IS NOT NULL';
}

# PostgreSQL 12 and newer truncate an instant in a named zone, and keep the
# two passes of a repeated hour apart.
sub _date_trunc_instant_sql {
    my ( $self, $unit, $sql, $timezone, $params ) = @_;
    return $self->_date_trunc_sql( $unit, $sql ) unless defined $timezone;
    push @$params, $timezone;
    return
      "DATE_TRUNC('$unit', $sql, "
      . $self->placeholder( scalar @$params ) . ')';
}

sub _compile_read_anchor {
    my ( $self, $query, $compile ) = @_;
    return $compile->( $query->for_share );
}

sub _compile_row_lock {
    my ( $self, $mode ) = @_;
    Selecto::Error->throw( 'invalid_query', 'unsupported row lock mode' )
      unless $mode eq 'share' || $mode eq 'update';
    return ( $mode eq 'update' ? ' FOR UPDATE OF ' : ' FOR SHARE OF ' )
      . $self->_sql_name( $self->_root_alias );
}

sub projection_sum_statement {
    return Selecto::DieScope::selecto( \&projection_sum_statement,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $statement, $column ) = @_;
    Selecto::Error->throw( 'invalid_query',
        'projection sum requires a compiled Selecto statement' )
      unless blessed($statement) && $statement->isa('Selecto::Statement');
    Selecto::Identifier::checked($column);
    Selecto::Error->throw( 'invalid_query',
        'projection sum requires a selected result column' )
      unless grep { $_ eq $column } @{ $statement->columns };
    my $source        = $self->_sql_name('selecto_projection_source');
    my $quoted_column = $self->_sql_name($column);
    my $sql =
        'SELECT COALESCE(SUM('
      . $source . '.'
      . $quoted_column
      . '), 0) AS "selecto_projection_sum" FROM ('
      . $statement->sql . ') AS '
      . $source;
    return _with_relations(
        Selecto::Statement->new(
            sql          => $sql,
            params       => $statement->params,
            columns      => ['selecto_projection_sum'],
            adapter_name => $self->name,
        ),
        $statement
    );
}

sub _rollup_sort_fix_enabled {
    my ($self) = @_;
    my $setting = $self->rollup_sort_fix;
    Selecto::Error->throw( 'invalid_adapter',
        'rollup_sort_fix must be auto, true, or false' )
      unless defined($setting)
      && !ref($setting)
      && ( "$setting" eq 'auto' || "$setting" eq '1' || "$setting" eq '0' );
    return $setting ? 1 : 0 unless "$setting" eq 'auto';
    return $self->{_rollup_sort_fix_enabled}
      if exists $self->{_rollup_sort_fix_enabled};
    my $version =
      eval { ( $self->dbh->selectrow_array('SHOW server_version_num') )[0] };
    my $major = defined($version)
      && "$version" =~ /\A\d+\z/ ? int( $version / 10_000 ) : undef;

    # (A failed read is no answer to keep.)
    return 1 unless defined $major;
    return $self->{_rollup_sort_fix_enabled} = $major >= 18 ? 0 : 1;
}

# Candidate reads acquire SHARE ROW EXCLUSIVE relation locks through
# rule_lock_relation before hydration. READ COMMITTED takes a fresh snapshot
# after waiting, including in an already-used editable transaction. A caller's
# SERIALIZABLE transaction supplies its own serialization guarantee; a fixed
# REPEATABLE READ snapshot cannot establish complete current membership.
sub _protect_collection_candidates {
    my ($self)  = @_;
    my ($level) = $self->dbh->selectrow_array('SHOW transaction_isolation');
    Selecto::Error->throw( 'required_data_rule_pending',
        'transaction cannot protect complete collection candidates' )
      unless $self->_transaction_open
      && $level =~ /\A(?:read committed|serializable)\z/;
}

sub rule_lock_relation {
    return Selecto::DieScope::selecto( \&rule_lock_relation,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $relation ) = @_;
    require Selecto::PostgreSQL::RuleCandidates;
    return Selecto::PostgreSQL::RuleCandidates->lock_relation( $self,
        $relation );
}

sub rule_candidate_storage {
    return Selecto::DieScope::selecto( \&rule_candidate_storage,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $command, $types, %options ) = @_;
    require Selecto::PostgreSQL::RuleCandidates;
    Selecto::PostgreSQL::RuleCandidates->storage( $self, $command, $types,
        %options );
}

sub rule_project_subject {
    return Selecto::DieScope::selecto( \&rule_project_subject,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, @args ) = @_;
    require Selecto::PostgreSQL::RuleCandidates;
    return Selecto::PostgreSQL::RuleCandidates->project( $self, @args );
}

sub write_capabilities {
    return {
        %{ $_[0]->SUPER::write_capabilities },
        returning                => 1,
        generated_keys           => 1,
        write_graph              => 1,
        owned_set_sync           => 1,
        transaction_edit_handles => 1
    };
}

sub _renumber_placeholders {
    my ( $self, $sql, $offset ) = @_;
    return $self->_renumber_dollar_placeholders( $sql, $offset );
}

sub _related_collection_exact_text_sql { return "($_[1])::text"; }

sub _compile_related_collection_sql {
    my ( $self, $spec ) = @_;
    my $aggregate =
        'JSON_AGG('
      . $self->_related_collection_record_sql( $spec, 'JSON_BUILD_OBJECT' )
      . ( defined( $spec->{order} ) ? " ORDER BY $spec->{order}" : '' ) . ')';
    my $sql =
      $self->_related_collection_aggregate_sql( $aggregate, $spec->{from},
        $spec->{where}, q{'[]'::json}, );
    return $self->_guard_collection_json( $sql, $spec );
}

sub _compile_dialect_expression {
    my ( $self, $domain, $expression, $params ) = @_;
    my $kind      = $expression->kind;
    my $arguments = $expression->arguments;
    return $self->_compile_count_bucket( $domain, $arguments->[0],
        $arguments->[1], $params )
      if $kind eq 'count_bucket';
    return $self->_compile_bucket( $domain, $arguments->[0], $arguments->[1],
        $params )
      if $kind eq 'bucket';
    if ( $kind eq 'epoch_datetime' ) {
        my ($field) = @$arguments;
        Selecto::Error->throw( 'invalid_query',
            'epoch datetime requires a governed field' )
          unless blessed($field)
          && $field->isa('Selecto::Expression')
          && $field->kind eq 'field';
        my ($path) = @{ $field->arguments };
        my $resolved = $domain->resolve($path);
        Selecto::Error->throw( 'invalid_query',
            'epoch datetime requires an epoch datetime field' )
          unless $resolved->{type} eq 'epoch_datetime';
        local $self->{_suppress_field_timezone} = 1;
        my $sql = 'TO_TIMESTAMP('
          . $self->_compile_expression( $domain, $field, $params ) . ')';
        return
          defined( $self->_read_timezone )
          ? $self->_compile_timezone_sql( $sql, 'utc_datetime',
            $self->_read_timezone, $params )
          : $sql;
    }
    if ( $kind eq 'datetime_format' ) {
        my %formats = (
            day             => 'YYYY-MM-DD',
            time            => 'HH24:MI:SS',
            day_hour        => 'YYYY-MM-DD HH24',
            day_minute      => 'YYYY-MM-DD HH24:MI',
            week            => 'IYYY-"W"IW',
            iso_week        => 'IYYY-"W"IW',
            iso_week_date   => 'IYYY-"W"IW-ID',
            month           => 'YYYY-MM',
            quarter         => 'YYYY-"Q"Q',
            year            => 'YYYY',
            month_of_year   => 'MM',
            month_day       => 'MM-DD',
            day_of_month    => 'DD',
            day_of_week     => 'FMDay',
            day_of_week_num => 'ID',
            day_of_year     => 'DDD',
            hour            => 'HH24',
            us_date         => 'MM/DD/YYYY',
            us_datetime     => 'MM/DD/YYYY FMHH12:MI AM',
        );
        my ( $field, $format, $timezone ) = @$arguments;

        # Read even under a zone of its own: reuse of a grouped expression
        # inside the format depends on whether the two zones are the same.
        my $read_timezone = $self->_read_timezone;

        # A computed instant is read in the zone of the query, then shown.
        my $computed =
             blessed($field)
          && $field->isa('Selecto::Expression')
          && $field->kind eq 'field'
          && !$self->_bound_instant( $domain, $field )
          && $self->_holds_instant( $domain, $field )
          ? sub {
            local $self->{_timezone}                = $read_timezone;
            local $self->{_suppress_field_timezone} = 0;
            return $self->_compile_instant_sql( $domain, $field, $params );
          }
          : undef;
        local $self->{_timezone} = $timezone // $read_timezone;
        Selecto::Error->throw( 'invalid_query',
            'datetime format field must be a governed temporal field' )
          unless blessed($field)
          && $field->isa('Selecto::Expression')
          && ( $field->kind eq 'field' || $field->kind eq 'epoch_datetime' );
        Selecto::Error->throw( 'invalid_query',
            'datetime format is not available' )
          unless $format =~
/\A(?:iso8601|rfc3339_millis|epoch_seconds|epoch_milliseconds|timezone_offset)\z/
          || exists $formats{$format};
        my $source =
          $field->kind eq 'epoch_datetime' ? $field->arguments->[0] : $field;
        Selecto::Error->throw( 'invalid_query',
            'datetime format field must be a governed field' )
          unless blessed($source)
          && $source->isa('Selecto::Expression')
          && $source->kind eq 'field';
        my ($path) = @{ $source->arguments };
        my $resolved = $domain->resolve($path);
        Selecto::Error->throw( 'invalid_query',
            'datetime format requires a date or time field' )
          unless $resolved->{type} =~ /(?:date|time)/i;

        if ( $format eq 'iso8601' ) {
            if ( $resolved->{type} eq 'date' ) {
                return
                    'TO_CHAR('
                  . $self->_compile_expression( $domain, $field, $params )
                  . q{, 'YYYY-MM-DD')};
            }
            if (   $resolved->{type} eq 'utc_datetime'
                || $resolved->{type} eq 'epoch_datetime' )
            {
                my $timezone = $self->_read_timezone;
                local $self->{_suppress_field_timezone} = 1;
                local $self->{_timezone};
                my $instant_sql =
                    $computed
                  ? $computed->()
                  : $self->_compile_expression( $domain, $field, $params );
                return $self->_compile_iso8601_instant_sql( $instant_sql,
                    $timezone, $params, );
            }
            return
                'TO_CHAR('
              . $self->_compile_expression( $domain, $field, $params )
              . q{, 'YYYY-MM-DD"T"HH24:MI:SS')};
        }
        if ( $format =~
/\A(?:rfc3339_millis|epoch_seconds|epoch_milliseconds|timezone_offset)\z/
          )
        {
            my $timezone = $self->_read_timezone;
            local $self->{_suppress_field_timezone} = 1;
            local $self->{_timezone};
            my $instant_sql =
                $computed
              ? $computed->()
              : $self->_compile_expression( $domain, $field, $params );
            if (  !$computed
                && $resolved->{type} ne 'utc_datetime'
                && $resolved->{type} ne 'epoch_datetime' )
            {
                # DATE has no time or zone. PostgreSQL otherwise resolves its
                # AT TIME ZONE overload through a session-dependent timestamptz.
                $instant_sql = 'CAST(' . $instant_sql . ' AS TIMESTAMP)'
                  if $resolved->{type} eq 'date';
                if ( defined($timezone) && $timezone ne 'UTC' ) {
                    push @$params, $timezone;
                    $instant_sql = '('
                      . $instant_sql
                      . ' AT TIME ZONE '
                      . $self->placeholder( scalar @$params ) . ')';
                }
                else {
                    $instant_sql = '(' . $instant_sql . q{ AT TIME ZONE 'UTC')};
                }
            }
            return
                'CAST(FLOOR(EXTRACT(EPOCH FROM '
              . $instant_sql
              . ')) AS BIGINT)'
              if $format eq 'epoch_seconds';
            return
                'CAST(FLOOR(EXTRACT(EPOCH FROM '
              . $instant_sql
              . ') * 1000) AS BIGINT)'
              if $format eq 'epoch_milliseconds';
            return $self->_compile_timezone_offset_sql( $instant_sql,
                $timezone, $params )
              if $format eq 'timezone_offset';
            return $self->_compile_rfc3339_instant_sql( $instant_sql,
                $timezone, $params, 1, );
        }
        return 'TO_CHAR('
          . (
              $computed
            ? $self->_shown_instant_sql( $computed->(), $params )
            : $self->_compile_expression( $domain, $field, $params )
          )
          . ", '"
          . $formats{$format} . "')";
    }
    if ( $kind eq 'text_search' || $kind eq 'text_rank' ) {
        my ( $fields, $query, $options ) = @$arguments;
        Selecto::Error->throw( 'invalid_query',
            'text search requires at least one governed field' )
          unless ref($fields) eq 'ARRAY' && @$fields;
        Selecto::Error->throw( 'invalid_query',
            'text search options must be an object' )
          unless ref($options) eq 'HASH';
        Selecto::Error->throw( 'invalid_query',
            'text search query must be a non-empty scalar' )
          unless blessed($query)
          && $query->isa('Selecto::Expression')
          && $query->kind eq 'literal'
          && defined( $query->arguments->[0] )
          && !ref( $query->arguments->[0] )
          && "$query->arguments->[0]" ne '';
        my $configuration = Selecto::SQL::_text_search_configuration($options);
        my %modes         = (
            plain     => 'PLAINTO_TSQUERY',
            phrase    => 'PHRASETO_TSQUERY',
            websearch => 'WEBSEARCH_TO_TSQUERY',
            prefix    => 'TO_TSQUERY',
        );
        my $mode = lc( $options->{mode} // 'plain' );
        Selecto::Error->throw( 'invalid_query',
            'text search mode is not available' )
          unless $modes{$mode};
        my $document = join(
            " || ' ' || ",
            map {
                    'COALESCE(CAST('
                  . $self->_compile_expression( $domain, $_, $params )
                  . " AS TEXT), '')"
            } @$fields
        );
        my $query_sql = $self->_compile_expression( $domain, $query, $params );
        my $vector    = "TO_TSVECTOR('$configuration', $document)";
        my $tsquery   = "$modes{$mode}('$configuration', $query_sql)";
        return "$vector @@ $tsquery" if $kind eq 'text_search';
        return "TS_RANK($vector, $tsquery)";
    }
    return $self->SUPER::_compile_dialect_expression( $domain, $expression,
        $params );
}

# A naive timestamp holding UTC becomes timestamptz.
sub _compile_naive_utc_instant_sql {
    my ( $self, $sql ) = @_;
    return '(' . $sql . q{ AT TIME ZONE 'UTC')};
}

sub _current_date_shortcuts { return 1 }

sub _compile_date_shortcut {
    my ( $self, @args ) = @_;

    # Session dates must compare against instants even when UTC is stored as
    # a naive timestamp, so today and on agree for this storage form too.
    local $self->{_instant_fields} = 1;
    return $self->SUPER::_compile_date_shortcut(@args);
}

sub _on_session_bounds { return 1 }

sub _on_session_bound_sql {
    my ( $self, $placeholder, $type, $storage ) = @_;

    # Offset-free text is interpreted at execution in the session's zone.
    my $instant = 'CAST(' . $placeholder . ' AS TIMESTAMPTZ)';

    # EXTRACT returns numeric; a bigint bound avoids coercing an indexed
    # bigint epoch column to numeric. Period starts have whole-second precision.
    return 'CAST(EXTRACT(EPOCH FROM ' . $instant . ') AS BIGINT)'
      if $type eq 'epoch_datetime';

    # Keep UTC wall-time storage sargable by converting only the bound.
    return '(' . $instant . q{ AT TIME ZONE 'UTC')}
      if ( $storage // '' ) eq 'naive_utc';
    return $instant;
}

sub _months_interval_sql {
    return 'MAKE_INTERVAL(months => ' . int( $_[1] ) . ')';
}
sub _month_day_sql { return "TO_CHAR($_[1], 'MM-DD')" }

sub _compile_timezone_sql {
    my ( $self, $sql, $type, $timezone, $params ) = @_;

    # Raw epoch fields are numbers; explicit epoch_datetime expressions have
    # already become instants and call this hook with utc_datetime instead.
    $sql = 'TO_TIMESTAMP(' . $sql . ')' if $type eq 'epoch_datetime';
    push @$params, $timezone;
    return
        '('
      . $sql
      . ' AT TIME ZONE '
      . $self->placeholder( scalar @$params ) . ')';
}

# Whole-second bounds are bigint so PostgreSQL can use a bigint column's
# B-tree operator family. Keep fractional bounds exact instead of rounding them.
sub _epoch_bound_sql {
    my ( $self, $bound, $value ) = @_;
    my $epoch = "EXTRACT(EPOCH FROM $bound)";
    return $value =~ /\.\d*[1-9]/ ? $epoch : "CAST($epoch AS BIGINT)";
}

sub _numeric_epoch_bound_sql {
    my ( $self, $bound, $value ) = @_;
    return $bound if $value =~ /\A-?\d+\z/;
    return "CAST($bound AS NUMERIC)";
}

sub _instant_range_guard {
    my ( $self, $domain, $operand, $value, $column, $bound, $operator ) = @_;
    my $instant = $self->_instant_operand( $domain, $operand );
    return
         unless $instant
      && $instant->{type} eq 'epoch_datetime'
      && defined($value)
      && !ref($value)
      && ( $value =~ /[T ]\d{2}:\d{2}:\d{2}\.\d*[1-9]/
        || Scalar::Util::looks_like_number($value) && $value =~ /\./ );
    return "($column >= CAST(FLOOR($bound) AS BIGINT))"
      if $operator eq '>' || $operator eq '>=';
    return "($column <= CAST(CEIL($bound) AS BIGINT))"
      if $operator eq '<' || $operator eq '<=';
    return "($column >= CAST(FLOOR($bound) AS BIGINT) AND "
      . "$column <= CAST(CEIL($bound) AS BIGINT))"
      if $operator eq '=';
    return;
}

sub _validate_instant_timezone { return; }

sub _zoned_timestamps { return 1; }

sub _text_instant_sql {
    my ( $self, $text, $params ) = @_;
    return $self->_zoned_text_instant_sql( sub { return "$_[0] ~ $_[1]"; },
        $text, $params );
}

sub _compile_instant_bound { return shift->_compile_zoned_instant_bound(@_); }

sub _guard_instants { return shift->_guard_zoned_instants(@_); }

sub _compile_iso8601_instant_sql {
    my ( $self, $sql, $timezone, $params ) = @_;
    return $self->_compile_rfc3339_instant_sql( $sql, $timezone, $params, 0 );
}

sub _compile_rfc3339_instant_sql {
    my ( $self, $sql, $timezone, $params, $milliseconds ) = @_;
    my $pattern =
      $milliseconds
      ? 'YYYY-MM-DD"T"HH24:MI:SS.MS'
      : 'YYYY-MM-DD"T"HH24:MI:SS';
    return
        q{TO_CHAR((}
      . $sql
      . q{ AT TIME ZONE 'UTC'), '}
      . $pattern
      . q{') || 'Z'}
      unless defined($timezone) && $timezone ne 'UTC';
    push @$params, $timezone;
    my $placeholder = $self->placeholder( scalar @$params );
    my $local       = '(' . $sql . ' AT TIME ZONE ' . $placeholder . ')';
    return
        q{TO_CHAR(}
      . $local . q{, '}
      . $pattern
      . q{') || }
      . $self->_compile_timezone_offset_sql( $sql, $timezone, $params,
        $placeholder );
}

sub _compile_timezone_offset_sql {
    my ( $self, $sql, $timezone, $params, $placeholder ) = @_;
    return
        q{CASE WHEN }
      . $sql
      . q{ IS NULL THEN NULL ELSE CAST('+00:00' AS TEXT) END}
      unless defined($timezone) && $timezone ne 'UTC';
    unless ( defined $placeholder ) {
        push @$params, $timezone;
        $placeholder = $self->placeholder( scalar @$params );
    }
    my $local = '(' . $sql . ' AT TIME ZONE ' . $placeholder . ')';
    my $offset =
        'CAST(EXTRACT(EPOCH FROM ('
      . $local . ' - ('
      . $sql
      . q{ AT TIME ZONE 'UTC'))) AS INTEGER)};
    return
        q{CASE WHEN }
      . $offset
      . q{ >= 0 THEN '+' ELSE '-' END || }
      . q{LPAD(CAST(FLOOR(ABS(}
      . $offset
      . q{) / 3600) AS TEXT), 2, '0') || ':' || }
      . q{LPAD(CAST(FLOOR(MOD(ABS(}
      . $offset
      . q{), 3600) / 60) AS TEXT), 2, '0')};
}

sub _compile_json_rowset_join {
    my ( $self, $domain, $spec, $params ) = @_;
    my $resolved = $domain->resolve( $spec->{source_field} );
    Selecto::Error->throw( 'invalid_query',
        'JSON rowset source must be a JSON field' )
      unless $resolved->{type} =~ /json/i;
    my $source =
      $self->_compile_expression( $domain,
        Selecto::Expression->field( $spec->{source_field} ), $params, )
      . '::jsonb';
    if ( exists( $spec->{path} ) ) {
        my $path = $spec->{path};
        Selecto::Error->throw( 'invalid_query',
            'JSON rowset path must be a non-empty string' )
          unless defined($path) && !ref($path) && "$path" ne '';
        push @$params, "$path";
        $source =
            'JSONB_PATH_QUERY_ARRAY('
          . $source . ', '
          . $self->placeholder( scalar @$params )
          . '::jsonpath)';
    }
    my %types = (
        integer      => 'BIGINT',
        int          => 'BIGINT',
        bigint       => 'BIGINT',
        decimal      => 'NUMERIC',
        numeric      => 'NUMERIC',
        number       => 'NUMERIC',
        string       => 'TEXT',
        text         => 'TEXT',
        boolean      => 'BOOLEAN',
        date         => 'DATE',
        datetime     => 'TIMESTAMP',
        utc_datetime => 'TIMESTAMPTZ',
        json         => 'JSONB',
        jsonb        => 'JSONB',
    );
    my @columns = map {
        my $type = lc("$spec->{columns}{$_}");
        Selecto::Error->throw( 'invalid_query',
            "JSON rowset type $type is not portable" )
          unless exists $types{$type};
        $self->_sql_name($_) . ' ' . $types{$type};
    } sort keys %{ $spec->{columns} };
    my $keyword =
        $spec->{type} eq 'cross' ? 'CROSS JOIN LATERAL'
      : $spec->{type} eq 'inner' ? 'INNER JOIN LATERAL'
      :                            'LEFT JOIN LATERAL';
    return
        $keyword
      . ' JSONB_TO_RECORDSET('
      . $source . ') AS '
      . $self->_sql_name( $spec->{name} ) . ' ('
      . join( ', ', @columns ) . ')'
      . ( $spec->{type} eq 'cross' ? '' : ' ON TRUE' );
}

sub _bucket_operand {
    my ( $self, $domain, $field, $label ) = @_;
    Selecto::Error->throw( 'invalid_query', "$label requires a governed field" )
      unless blessed($field) && $field->isa('Selecto::Expression');
    my $kind = $field->kind;
    my $source;
    if ( $kind eq 'field' ) {
        $source = $field;
    }
    elsif ( $kind eq 'epoch_datetime' ) {
        $source = $field->arguments->[0];
        Selecto::Error->throw( 'invalid_query',
            "$label requires a governed field" )
          unless blessed($source)
          && $source->isa('Selecto::Expression')
          && $source->kind eq 'field';
    }
    else {
        Selecto::Error->throw( 'invalid_query',
            "$label requires a governed field" );
    }
    my ($path) = @{ $source->arguments };
    Selecto::Error->throw( 'invalid_query', "$label requires a governed field" )
      unless defined($path) && !ref($path);
    my $resolved = $domain->resolve($path);
    Selecto::Error->throw( 'invalid_query',
        'epoch datetime requires an epoch datetime field' )
      if $kind eq 'epoch_datetime' && $resolved->{type} ne 'epoch_datetime';
    return ( $resolved, $field );
}

sub _compile_count_bucket {
    my ( $self, $domain, $field, $specification, $params ) = @_;
    my ( $resolved, $operand ) =
      $self->_bucket_operand( $domain, $field, 'bucket count' );
    Selecto::Error->throw( 'invalid_query',
        'bucket count specification must be an object' )
      unless ref($specification) eq 'HASH';
    my $mode = $specification->{mode} // 'numeric';
    Selecto::Error->throw( 'invalid_query',
        'bucket count mode is not available' )
      unless $mode eq 'numeric' || $mode eq 'elapsed_days';
    Selecto::Error->throw( 'invalid_query',
        'bucket count requires a compatible field' )
      unless $mode eq 'numeric'
      ? $resolved->{type} =~ /(?:int|decimal|number|numeric|float|double|real)/i
      : $resolved->{type} =~ /(?:date|time)/i;
    $operand = Selecto::Expression->epoch_datetime($operand)
      if $mode eq 'elapsed_days'
      && $resolved->{type} eq 'epoch_datetime'
      && $operand->kind eq 'field';
    my $field_sql = $self->_compile_expression( $domain, $operand, $params );
    my $value_sql =
        $mode eq 'elapsed_days'
      ? $self->_read_date_sql($params) . " - DATE($field_sql)"
      : $field_sql;
    my ( $minimum, $maximum ) = @{$specification}{qw(minimum maximum)};
    Selecto::Error->throw( 'invalid_query',
        'bucket count requires at least one boundary' )
      unless defined($minimum) || defined($maximum);
    Selecto::Error->throw( 'invalid_query',
        'bucket count boundaries must be integers' )
      if ( defined($minimum) && "$minimum" !~ /\A\d+\z/ )
      || ( defined($maximum) && "$maximum" !~ /\A\d+\z/ );
    my @predicates;

    if ( defined($minimum) ) {
        push @$params, int($minimum);
        push @predicates,
          $value_sql . ' >= ' . $self->placeholder( scalar @$params );
    }
    if ( defined($maximum) ) {
        push @$params, int($maximum);
        push @predicates,
          $value_sql . ' <= ' . $self->placeholder( scalar @$params );
    }
    return 'COUNT(CASE WHEN ' . join( ' AND ', @predicates ) . ' THEN 1 END)';
}

sub _compile_bucket {
    my ( $self, $domain, $field, $specification, $params ) = @_;
    my ( $resolved, $operand ) =
      $self->_bucket_operand( $domain, $field, 'bucket' );
    Selecto::Error->throw( 'invalid_query',
        'bucket specification must be an object' )
      unless ref($specification) eq 'HASH';
    my $kind = $specification->{kind} // '';
    my $temporal_kind =
      $kind =~ /\A(?:year_|month_|elapsed_days_|date_relative_)/;
    $operand = Selecto::Expression->epoch_datetime($operand)
      if $temporal_kind
      && $resolved->{type} eq 'epoch_datetime'
      && $operand->kind eq 'field';

    if ( $kind eq 'numeric_increment' || $kind eq 'year_increment' ) {
        Selecto::Error->throw( 'invalid_query',
            'bucket increment must be a positive integer' )
          unless defined( $specification->{increment} )
          && "$specification->{increment}" =~ /\A[1-9]\d*\z/;
        Selecto::Error->throw( 'invalid_query',
            'numeric buckets require a numeric field' )
          if $kind eq 'numeric_increment'
          && $resolved->{type} !~
          /(?:int|decimal|number|numeric|float|double|real)/i;
        Selecto::Error->throw( 'invalid_query',
            'year buckets require a date or time field' )
          if $kind eq 'year_increment' && $resolved->{type} !~ /(?:date|time)/i;
        my $field_sql =
          $self->_compile_expression( $domain, $operand, $params );
        my $value_sql =
          $kind eq 'year_increment'
          ? "EXTRACT(YEAR FROM $field_sql)"
          : $field_sql;
        my $increment = int( $specification->{increment} );
        my $start =
"CAST(FLOOR(CAST($value_sql AS NUMERIC) / $increment) AS BIGINT) * $increment";
        return
"CASE WHEN $field_sql IS NULL THEN 'Other' ELSE CAST(($start) AS TEXT) || '-' || "
          . 'CAST((('
          . $start . ') + '
          . ( $increment - 1 )
          . ') AS TEXT) END';
    }

    if ( $kind eq 'text_prefix' ) {
        Selecto::Error->throw( 'invalid_query',
            'text prefix bucket requires a text field' )
          unless $resolved->{type} =~ /(?:string|text|char|citext)/i;
        my $length = $specification->{prefix_length} // 2;
        Selecto::Error->throw( 'invalid_query',
            'text prefix length must be between 1 and 10' )
          unless "$length" =~ /\A\d+\z/ && $length >= 1 && $length <= 10;
        my $field_sql =
          $self->_compile_expression( $domain, $operand, $params );
        my $normalized = "BTRIM(COALESCE(CAST($field_sql AS TEXT), ''))";
        if ( $specification->{exclude_articles} ) {
            $normalized =
"REGEXP_REPLACE($normalized, '^(a|an|the)([[:space:]]+|\$)', '', 'i')";
        }
        $normalized = "LOWER($normalized)"
          unless exists( $specification->{ignore_case} )
          && !$specification->{ignore_case};
        return
"CASE WHEN $normalized = '' THEN 'Other' ELSE UPPER(LEFT($normalized, "
          . int($length)
          . ')) END';
    }

    my %range_kinds = map { $_ => 1 } qw(
      numeric_ranges elapsed_days_ranges date_relative_ranges year_ranges month_ranges
    );
    Selecto::Error->throw( 'invalid_query', 'bucket kind is not available' )
      unless $range_kinds{$kind};
    Selecto::Error->throw( 'invalid_query',
        'numeric buckets require a numeric field' )
      if $kind eq 'numeric_ranges'
      && $resolved->{type} !~
      /(?:int|decimal|number|numeric|float|double|real)/i;
    Selecto::Error->throw( 'invalid_query',
        'temporal buckets require a date or time field' )
      if $kind ne 'numeric_ranges' && $resolved->{type} !~ /(?:date|time)/i;
    my $ranges = $specification->{ranges};
    Selecto::Error->throw( 'invalid_query',
        'bucket ranges must be a non-empty array' )
      unless ref($ranges) eq 'ARRAY' && @$ranges;
    my $field_sql = $self->_compile_expression( $domain, $operand, $params );
    my $value_sql =
        $kind eq 'elapsed_days_ranges'
      ? $self->_read_date_sql($params) . " - DATE($field_sql)"
      : $kind eq 'year_ranges' ? "EXTRACT(YEAR FROM $field_sql)"

      # Calendar months ago: 0 is this month, 1 last month.
      : $kind eq 'month_ranges' ? "((EXTRACT(YEAR FROM "
      . $self->_read_date_sql($params)
      . ") * 12 + EXTRACT(MONTH FROM "
      . $self->_read_date_sql($params) . "))"
      . " - (EXTRACT(YEAR FROM $field_sql) * 12 + EXTRACT(MONTH FROM $field_sql)))"
      : $kind eq 'date_relative_ranges' ? "DATE($field_sql)"
      :                                   $field_sql;
    my @clauses;
    for my $range (@$ranges) {
        Selecto::Error->throw( 'invalid_query',
            'bucket range must be an object' )
          unless ref($range) eq 'HASH';
        my ( $minimum, $maximum, $label ) =
          @{$range}{qw(minimum maximum label)};
        Selecto::Error->throw( 'invalid_query',
            'bucket range label is required' )
          unless defined($label) && !ref($label) && length("$label") <= 80;
        my $predicate;
        if (   $kind eq 'date_relative_ranges'
            && defined($minimum)
            && "$minimum" =~ /\A(?:today|yesterday|tomorrow)\z/ )
        {
            Selecto::Error->throw( 'invalid_query',
                'date keyword bucket boundaries must match' )
              unless defined($maximum) && "$maximum" eq "$minimum";
            my $today = $self->_read_date_sql($params);
            $predicate =
                $minimum eq 'today' ? "$value_sql = $today"
              : $minimum eq 'yesterday'
              ? "$value_sql = $today - INTERVAL '1 day'"
              : "$value_sql = $today + INTERVAL '1 day'";
        }
        else {
            Selecto::Error->throw( 'invalid_query',
                'bucket range requires at least one boundary' )
              unless defined($minimum) || defined($maximum);
            Selecto::Error->throw( 'invalid_query',
                'bucket range boundaries must be integers' )
              if ( defined($minimum) && "$minimum" !~ /\A\d+\z/ )
              || ( defined($maximum) && "$maximum" !~ /\A\d+\z/ );
            my @predicates;
            if ( defined($minimum) ) {
                push @$params, int($minimum);
                my $marker = $self->placeholder( scalar @$params );
                push @predicates,
                  $kind eq 'date_relative_ranges'
                  ? "$value_sql <= "
                  . $self->_read_date_sql($params)
                  . " - ($marker * INTERVAL '1 day')"
                  : "$value_sql >= $marker";
            }
            if ( defined($maximum) ) {
                push @$params, int($maximum);
                my $marker = $self->placeholder( scalar @$params );
                push @predicates,
                  $kind eq 'date_relative_ranges'
                  ? "$value_sql >= "
                  . $self->_read_date_sql($params)
                  . " - ($marker * INTERVAL '1 day')"
                  : "$value_sql <= $marker";
            }
            $predicate = join( ' AND ', @predicates );
        }
        push @$params, "$label";
        push @clauses,
            'WHEN '
          . $predicate
          . ' THEN '
          . $self->placeholder( scalar @$params );
    }
    push @$params, 'Other';
    return
        'CASE '
      . join( ' ', @clauses )
      . ' ELSE '
      . $self->placeholder( scalar @$params ) . ' END';
}

sub _row_revision_value_sql {
    my ( $self, $sql, $type ) = @_;
    return "pg_catalog.to_char($sql, 'YYYY-MM-DD')"
      if ( $type // '' ) eq 'date';
    if ( ( $type // '' ) =~
        /\A(?:utc_datetime|timestamptz|naive_datetime|datetime|timestamp)\z/ )
    {
        return
"CASE WHEN pg_catalog.pg_typeof($sql) = 'pg_catalog.timestamptz'::pg_catalog.regtype"
          . " THEN (pg_catalog.to_char($sql AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS.US') || 'Z')"
          . " ELSE pg_catalog.to_char($sql, 'YYYY-MM-DD\"T\"HH24:MI:SS.US') END";
    }
    return "CAST($sql AS pg_catalog.text)";
}

sub _column_types {
    my ( $self, $sth ) = @_;
    return eval { @{ $sth->{pg_type} // [] } };
}

sub _decode {
    my ( $self, $value, $type ) = @_;
    return undef unless defined $value;
    $type //= '';
    return _export_scalar( $value, $type )
      if $self->{_selecto_export_scalars}
      && $type =~ /\A(?:numeric|bool|json|jsonb)\z/;
    return ( $value eq 't' || "$value" eq '1' ) ? 1 : 0 if $type eq 'bool';
    return int($value)
      if $type =~ /\A(?:int2|int4|int8)\z/ && "$value" =~ /\A-?\d+\z/;
    return _float_text($value) if $type eq 'float4' || $type eq 'float8';
    if ( $type eq 'numeric' ) {
        my $normalized = "$value";
        $normalized =~ s/(\.\d*?)0+\z/$1/;
        $normalized =~ s/\.\z//;
        return $normalized eq '-0' ? '0' : $normalized;
    }
    _require_iso_dates($value)
      if $type eq 'date' || $type eq 'timestamp' || $type eq 'timestamptz';
    if ( $type eq 'timestamp' || $type eq 'timestamptz' ) {
        my $normalized = "$value";
        $normalized =~ tr/ /T/;
        $normalized =~ s/(?:\.0+)?(?:\+00(?::00)?|Z)\z//;
        return $normalized;
    }
    return $value;
}

# Canonical dates and timestamps are decoded from PostgreSQL's ISO output, the
# default DateStyle. Statements run under the host's session settings, so a
# session that set another style is refused rather than decoded wrongly. One
# finite value per column answers for its result (the style is the
# statement's): true once one has; infinities (and the empty text no server
# sends) look alike in every style.
sub _require_iso_dates {
    my ($value) = @_;
    return 0 if "$value" =~ /\A(?:-?infinity)?\z/;
    Selecto::Error->throw(
        'query_rule_not_evaluable',
        "canonical values need the session's DateStyle to be ISO",
        { reason => 'date_style' }
    ) unless "$value" =~ /\A\d{4,}-/;
    return 1;
}

# The canonical text of a real or double precision cell. DBD::Pg 3 fetches
# both as binary doubles (strtod of the server text), and Perl's own "$value"
# keeps only 15 significant digits, which silently rounded a double such as
# 0.30000000000000004 to 0.3 or 2**53 to 9.00719925474099e+15.
# A value made as a number is written as the shortest decimal that reads back
# as the same double: Perl's own 15-digit text whenever that round-trips
# (every value it already wrote exactly is unchanged), else 16 or 17 digits,
# in exponent form from 1e15 as Perl and PostgreSQL write it. Text (another
# handle's value, or a string the host passed) is the driver's and is only
# trimmed, as before. -0 is 0; NaN and the infinities are Perl's NaN, Inf and
# -Inf.
sub _float_text {
    my ($value) = @_;
    if ( _float_number($value) ) {
        my $text = "$value";
        return $text eq '-0' ? '0' : $text
          if _round_trips( $text, $value ) || $value != $value;
        for my $digits ( 16, 17 ) {
            $text = sprintf( '%.*g', $digits, $value );
            next unless _round_trips( $text, $value );
            if ( abs($value) >= 1e15 && $text !~ /e/ ) {
                my ( $mantissa, $exponent ) =
                  split /e/, sprintf( '%.*e', $digits - 1, $value );
                $mantissa =~ s/\.?0+\z// if $mantissa =~ /\./;
                $text = "${mantissa}e$exponent";
            }
            return $text;
        }
    }
    my $normalized = "$value";
    $normalized =~ s/(\.\d*?)0+\z/$1/;
    $normalized =~ s/\.\z//;
    return $normalized eq '-0' ? '0' : $normalized;
}

# Whether decimal text reads back as the double. It reads a private copy, so
# the text returned stays a pure string (JSON encodes it as one).
sub _round_trips {
    my ($text) = @_;
    return $text == $_[1];
}

# A scalar made as a binary number (not text the host or driver passed). Perl
# before 5.36 cannot tell a number from its cached text, so it reads the
# flags: a numeric slot and no public string slot.
sub _float_number {

    BEGIN {
        warnings->unimport('experimental::builtin') if CREATED_AS_NUMBER;
    }
    return 0                           if ref $_[0];
    return _created_as_number( $_[0] ) if CREATED_AS_NUMBER;
    my $flags = B::svref_2object( \$_[0] )->FLAGS;
    return ( $flags & ( B::SVf_NOK() | B::SVf_IOK() ) )
      && !( $flags & B::SVf_POK() ) ? 1 : 0;
}

# Column-wise _decode: the type branch is chosen once per column rather than
# once per cell, and each cell gets exactly the transformation _decode gives
# it. A subclass that redefines _decode keeps the per-cell path.
sub _decode_rows {
    my ( $self, $rows, $types ) = @_;
    return if $self->{_selecto_raw_values};
    return $self->SUPER::_decode_rows( $rows, $types )
      unless $self->can('_decode') == \&_decode;
    my $export = $self->{_selecto_export_scalars};
    my $driver_numbers;
    for my $i ( 0 .. $#$types ) {
        my $type = $types->[$i] // '';
        if ( $export && $type =~ /\A(?:numeric|bool|json|jsonb)\z/ ) {
            for my $row (@$rows) {
                $row->[$i] = _export_scalar( $row->[$i], $type )
                  if defined $row->[$i];
            }
        }
        elsif ( $type eq 'bool' ) {
            for my $row (@$rows) {
                my $value = $row->[$i];
                $row->[$i] = ( $value eq 't' || "$value" eq '1' ) ? 1 : 0
                  if defined $value;
            }
        }
        elsif ( $type eq 'int2' || $type eq 'int4' || $type eq 'int8' ) {

            # DBD::Pg fetches integers as Perl integers (IVs), for which int()
            # returns the same IV, so a value it made as a number is kept.
            # It never makes one any other way, but other handles (and Perl
            # before 5.36, without builtin::created_as_number) take the
            # check below.
            BEGIN {
                warnings->unimport('experimental::builtin')
                  if CREATED_AS_NUMBER;
            }
            $driver_numbers //= CREATED_AS_NUMBER
              && defined( $self->_canonical_server_version ) ? 1 : 0;
            for my $row (@$rows) {
                next unless defined( my $value = $row->[$i] );
                next if $driver_numbers && _created_as_number($value);
                if ( ref $value ) {
                    $row->[$i] = int($value) if "$value" =~ /\A-?\d+\z/;
                    next;
                }

                # $value is a private copy, so reading it as a string reads
                # what "$value" would. A non-empty run of ASCII digits (what
                # DBD::Pg's integers stringify to) matches /\A-?\d+\z/
                # without starting the regex engine; anything else asks the
                # regex itself.
                $row->[$i] = int($value)
                  if ( ( $value =~ tr/0-9// ) == length($value)
                    && length($value) )
                  || $value =~ /\A-?\d+\z/;
            }
        }
        elsif ( $type eq 'float4' || $type eq 'float8' ) {
            for my $row (@$rows) {
                $row->[$i] = _float_text( $row->[$i] ) if defined $row->[$i];
            }
        }
        elsif ( $type eq 'numeric' ) {
            for my $row (@$rows) {
                next unless defined( my $value = $row->[$i] );
                my $normalized = "$value";
                $normalized =~ s/(\.\d*?)0+\z/$1/;
                $normalized =~ s/\.\z//;
                $row->[$i] = $normalized eq '-0' ? '0' : $normalized;
            }
        }
        elsif ( $type eq 'date' ) {
            for my $row (@$rows) {
                next unless defined $row->[$i];
                last if _require_iso_dates( $row->[$i] );
            }
        }
        elsif ( $type eq 'timestamp' || $type eq 'timestamptz' ) {
            my $checked;
            for my $row (@$rows) {
                next unless defined( my $value = $row->[$i] );
                $checked = _require_iso_dates($value) unless $checked;
                my $normalized = "$value";
                $normalized =~ tr/ /T/;

                # The suffix pattern cannot match without a '+' or a 'Z', and
                # its alternation defeats the regex optimizer, so a value
                # holding neither (a timestamp without time zone) skips it.
                $normalized =~ s/(?:\.0+)?(?:\+00(?::00)?|Z)\z//
                  if $normalized =~ tr/+Z//;
                $row->[$i] = $normalized;
            }
        }
    }
    return;
}

# One canonical export scalar for a NUMERIC, boolean or JSON cell. JSON text
# is decoded with Mojo::JSON (JSON::PP::Boolean booleans, as JSON::PP gives),
# which is several times faster than JSON::PP on wide exports.
sub _export_scalar {
    my ( $value, $type ) = @_;
    return "$value" if $type eq 'numeric';
    return ( $value eq 't' || "$value" eq '1' )
      ? JSON::PP::true
      : JSON::PP::false
      if $type eq 'bool';
    return $value if ref $value;
    return Mojo::JSON::from_json("$value");
}

# A raw BEGIN leaves AutoCommit on, but the server still reports the
# transaction: pg_ping answers 3 (idle in a transaction) or 4 (in a failed
# one). Asked only when AutoCommit is on. A connection busy with the host's
# own statement (2) is refused: Selecto never begins, rolls back or creates a
# savepoint around a result it does not own.
sub _server_transaction_open {
    my ($self) = @_;
    my $status = $self->_pg_transaction_status;
    return undef                       if $status == 4;
    _refuse_connection_state('active') if $status == 1;
    return $status >= 2 ? 1 : 0;
}

# DBD::Pg holds the host's asynchronous query (pg_async) until the host takes
# its result. Its rollback would silently discard that result and the host's
# transaction with it, so nothing Selecto runs may start while one is pending.
sub _transaction_open {
    my ($self) = @_;
    $self->_refuse_pending_result;

    # The adapter's own write transaction, opened as text (_begin_transaction):
    # AutoCommit is on, and the server need not be asked.
    return 1 if $self->{_selecto_pg_own_transaction};
    return $self->SUPER::_transaction_open;
}

sub _refuse_pending_result {
    my ($self) = @_;
    _refuse_connection_state('active')
      if eval { $self->{dbh}{pg_async_status} };
    return;
}

# Where a read runs: 'own' (no transaction open: a read-only transaction of
# its own, rolled back) or 'host' (the host's transaction, as written). libpq
# says which, so a transaction a raw BEGIN opened is the host's, never rolled
# back. Newer DBD::Pg exposes local pg_transaction_status; older drivers
# retain pg_ping. AutoCommit alone cannot detect raw BEGIN.
# Pending results and handles a bounded stream holds are refused before ping;
# aborted or unknown states are refused before read or transaction control.
sub _read_guard_scope {
    my ($self) = @_;
    $self->_assert_connection_usable;
    my $dbh = $self->{dbh};
    Selecto::Error->throw(
        'handle_owned_by_stream',
'the handle belongs to an open bounded stream until it closes: call begin_work before the stream to use the '
          . 'handle between fetches',
        { method => 'selecto' }
      )
      if $Selecto::PostgreSQL::Stream::OWNED{ Scalar::Util::refaddr($dbh)
          // 0 };
    $self->_refuse_pending_result;

    # The first read right under a savepoint budget opened with nothing sent
    # since (_under_new_savepoint) is in the host's healthy transaction: that
    # SAVEPOINT succeeded in it. Any later read asks again.
    return 'host' if delete $self->{_selecto_pg_new_savepoint};
    my $status = $self->_pg_transaction_status;

   # (AutoCommit off and nothing sent yet: DBD::Pg begins the host's transaction
   # with the read's first statement.)
    return eval { $dbh->{AutoCommit} } ? 'own' : 'host' if $status == 0;
    return 'host'                                       if $status == 2;
    _refuse_connection_state( { 1 => 'active', 3 => 'inerror' }->{$status}
          // 'unknown' );
}

# Where a query budget's timeout lives (Selecto::QueryBudget): 'host' inside
# an open transaction (DBI's, a raw BEGIN's, or this adapter's own write),
# 'own' when none is open and the budget opens one of its own. Never the
# session: behind a transaction-mode pooler consecutive autocommit statements
# can reach different server backends. A busy, failed or unknown connection
# is refused before anything is sent.
sub _query_budget_scope {
    my ($self) = @_;
    my $dbh = $self->{dbh};
    return 'host' unless eval { $dbh->{AutoCommit} };
    return 'host' if $self->{_selecto_pg_own_transaction};
    my $status = $self->_pg_transaction_status;
    return 'own'  if $status == 0;
    return 'host' if $status == 2;
    _refuse_connection_state( { 1 => 'active', 3 => 'inerror' }->{$status}
          // 'unknown' );
}

# Opens a bounded stream's read inside the budget's own transaction
# (Selecto::QueryBudget): a savepoint, made read-only, in one round trip. The
# stream rolls back to it and releases it at its close, which closes its
# cursor and undoes whatever it ran, as rolling back its own transaction did.
# NOT DEFERRABLE needs no setting: the budget's first statement already took
# the transaction's snapshot.
sub _pg_begin_budget_read {
    my ( $self, $savepoint ) = @_;
    my $dbh    = $self->{dbh};
    my $prefix = "SAVEPOINT $savepoint; SET TRANSACTION READ ONLY; ";
    if ( $self->_execution_db_context ) {
        $self->_pg_context_statement( $prefix, 1 );
        return;
    }
    $self->_pg_require_utf8;
    local $dbh->{RaiseError} = 1;
    local $dbh->{PrintError} = 0;
    defined( $dbh->do("SAVEPOINT $savepoint; SET TRANSACTION READ ONLY") )
      or
      die Selecto::SQL::_dbi_error( $dbh, 'read transaction control failed' );
    return;
}

# Runs $work, a read, right after a savepoint budget opened on this handle
# (Selecto::BoundedQuery's direct path), with nothing sent in between. Only
# the code between them may call this: it tells the read's guard where it runs
# instead of the guard asking with pg_ping, one round trip fewer.
sub _under_new_savepoint {
    my ( $self, $work ) = @_;
    local $self->{_selecto_pg_new_savepoint} = 1;
    return $work->();
}

sub _refuse_connection_state {
    my ($state) = @_;
    my %reason = (
        active =>
'the database connection is busy with another statement or a pending result',
        inerror => 'the host transaction has already failed',
    );
    Selecto::Error->throw(
        'transaction_state_unsafe',
        ( $reason{$state} // 'the database connection state is unknown' )
          . '; Selecto will not open a transaction or savepoint on it',
        { state => exists( $reason{$state} ) ? $state : 'unknown' }
    );
}

# True when the handle is a live DBD::Pg handle (adapter tests with other
# handles run unguarded).
sub _pg_session_checked {
    my ($self) = @_;
    my $dbh = $self->{dbh};
    return
      eval { $dbh->isa('DBI::db') && $dbh->{Driver}{Name} eq 'Pg' } ? 1 : 0;
}

# Bound values are sent as UTF-8; another encoding can name another tenant.
# DBD::Pg's documented auto-detection setter reads PQparameterStatus locally.
# Refresh it every time: the host may have changed encoding since a prior
# operation, including SET LOCAL followed by ROLLBACK. Keep the host's driver
# mode (forced byte strings, forced Unicode, or automatic) on both outcomes.
sub _pg_require_utf8 {
    my ($self) = @_;
    $self->_assert_connection_usable;
    my $dbh = $self->{dbh};
    return unless $self->_pg_session_checked;
    $self->_refuse_pending_result;
    _refuse_connection_state('unknown') unless $dbh->{Active};
    my $mode = $dbh->{pg_enable_utf8};
    my ( $utf8, $error );
    my $ok = eval {
        $dbh->{pg_enable_utf8} = -1;
        $utf8 = $dbh->{pg_utf8_flag};
        1;
    };
    $error = $@ unless $ok;
    unless ( eval { $dbh->{pg_enable_utf8} = $mode; 1 } ) {
        Selecto::Adapter::_quarantine_handle($dbh);
        eval { local $dbh->{PrintError} = 0; $dbh->disconnect };
        _refuse_connection_state('unknown');
    }
    die $self->normalize_error($error) unless $ok;
    _pg_utf8_encoding( $dbh, $utf8 ? 'UTF8' : undef );
    return;
}

sub _pg_utf8_encoding {
    my ( $dbh, $encoding ) = @_;
    Selecto::Error->throw(
        'query_rule_not_evaluable',
        "the session's client_encoding must be UTF8",
        { reason => 'client_encoding' }
    ) unless uc( $encoding // '' ) =~ /\A(?:UTF8|UNICODE)\z/;
    $dbh->{private_selecto_utf8} = 1;
    return;
}

# Streams retain DBI's begin_work/rollback ownership and its takeover proof.
# Ordinary reads can open READ ONLY in one command while AutoCommit remains
# on; their matching explicit ROLLBACK is below. No SQL values are interpolated.
# The admission SELECT shares the transaction-control exchange. Bound values are
# emulated by DBD::Pg only for the multi-command simple query (server prepare off).
# Catalog validation fences every mutation, including settings and role changes.
sub _pg_context_statement {
    my ( $self, $prefix, $own ) = @_;
    my $ctx = $self->_execution_db_context or return;
    Selecto::Error->throw( 'unsupported_feature',
        'database context requires a native PostgreSQL handle' )
      unless $self->_pg_session_checked;
    $self->_pg_require_utf8;
    my $detect = defined($own) && $own eq 'detect';
    my $own_sql =
      $detect
      ? 'pg_catalog.statement_timestamp() OPERATOR(pg_catalog.=) pg_catalog.transaction_timestamp()'
      : ( $own ? 'true' : 'false' );
    my ( @params, @values );
    my $role = $ctx->{role};
    my $safe;

    if ( defined($role) ) {
        my $cache = $self->dbh->{private_selecto_db_context_roles} //= {};
        my $permission =
          ( $self->dbh->{pg_server_version} // 0 ) >= 160000 ? 'SET' : 'MEMBER';
        if ( $cache->{$role} ) {

            # SET SESSION AUTHORIZATION may change the host identity on this
            # same handle. Cache role safety, never that identity's permission.
            $safe =
"pg_catalog.pg_has_role(session_user, CAST(? AS pg_catalog.name), '$permission')";
            push @params, $role;
        }
        else {
            $safe =
"COALESCE((SELECT NOT rolsuper AND NOT rolbypassrls AND pg_catalog.pg_has_role(session_user, oid, '$permission') FROM pg_catalog.pg_roles WHERE rolname = ?), false)";
            push @params, $role;
        }
    }
    else {
        $safe =
'COALESCE((SELECT NOT rolsuper AND NOT rolbypassrls FROM pg_catalog.pg_roles WHERE rolname = current_user), false)';
    }
    my $effective = 'CAST(current_user AS pg_catalog.text)';
    if ( defined($role) ) {
        $effective =
            "CASE WHEN safe AND "
          . $own_sql
          . " THEN pg_catalog.set_config('role', ?, true) ELSE CAST(current_user AS pg_catalog.text) END";
        push @params, $role;
    }
    for my $name ( sort keys %{ $ctx->{settings} } ) {
        if ($own) {
            push @values,
'CASE WHEN safe AND own_context THEN pg_catalog.set_config(?, ?, true) ELSE pg_catalog.current_setting(?, true) END';
            push @params, $name, $ctx->{settings}{$name}, $name;
        }
        else {
            push @values, 'pg_catalog.current_setting(?, true)';
            push @params, $name;
        }
    }
    my $sql =
        $prefix
      . 'WITH boundary AS MATERIALIZED (SELECT '
      . $safe
      . ' AS safe, '
      . $own_sql
      . ' AS own_context), '
      . 'role_context AS MATERIALIZED (SELECT safe, own_context, '
      . $effective
      . ' AS effective FROM boundary) '
      . q{SELECT own_context, pg_catalog.current_setting('transaction_isolation'), safe, effective}
      . ( @values ? ', ' . join( ', ', @values ) : '' )
      . ' FROM role_context';

    # Native numbered binds also work with pg_placeholder_dollaronly enabled.
    my $position = 0;
    $sql =~ s/\?/'$' . ++$position/ge;
    my @row;
    my $ok = eval {
        local $self->dbh->{PrintError} = 0;
        local $self->dbh->{RaiseError} = 1;
        @row = $self->dbh->selectrow_array( $sql, { pg_server_prepare => 0 },
            @params );
        1;
    };

    # Database error text can contain a setting value. Keep it out of errors.
    Selecto::Error->throw( 'db_context_refused',
        'database context could not be established' )
      unless $ok && @row;
    my $begun     = shift @row;
    my $isolation = shift @row;
    $self->{_selecto_pg_context_begun} = $begun if $detect;
    Selecto::Error->throw( 'db_context_role_refused',
        'database context role is unsafe or unavailable' )
      unless shift @row;
    my $effective_role = shift @row;
    Selecto::Error->throw( 'db_context_mismatch',
        'caller transaction database context does not match' )
      if defined($role) && $effective_role ne $role;

    for my $name ( sort keys %{ $ctx->{settings} } ) {
        my $actual = shift @row;
        Selecto::Error->throw( 'db_context_mismatch',
            'caller transaction database context does not match' )
          unless defined($actual) && $actual eq $ctx->{settings}{$name};
    }
    $self->dbh->{private_selecto_db_context_roles}{$role} = 1 if defined $role;
    return $detect ? [ $begun, $isolation ] : undef;
}

sub _pg_context_read {
    my ( $self, $source, $work ) = @_;
    my $scope = $self->_read_guard_scope;
    $self->_admit_hand_built($source);
    if ( $scope eq 'host' ) {
        $self->_refuse_hand_built_write($source);
        $self->_pg_context_statement( '', 0 );
        local $self->{_selecto_pg_read_guard} = 1;
        return $work->();
    }
    $self->_pg_require_utf8;
    my ( $result, $error );
    my $ok = eval {
        my $locks = blessed($source) && $source->{_selecto_row_lock};
        $self->_pg_context_statement(
            $locks ? 'BEGIN; ' : 'BEGIN READ ONLY NOT DEFERRABLE; ', 1 );
        local $self->{_selecto_pg_read_guard} = 1;
        $result = $work->();
        1;
    };
    $error = $@ unless $ok;
    my $ended = eval {
        local $self->dbh->{PrintWarn} = 0;
        $self->_transaction_text( 'ROLLBACK',
            'database context rollback failed' );
        1;
    };
    unless ($ended) {
        Selecto::Adapter::_quarantine_handle( $self->dbh );
        eval { local $self->dbh->{PrintError} = 0; $self->dbh->disconnect };
        die(
            $error // Selecto::Error->new(
                code    => 'db_context_refused',
                message => 'database context cleanup failed'
            )
        );
    }
    die $error unless $ok;
    return $result;
}

# A host handler owns its transaction: verify it before the write savepoint.
sub _handler_unit {
    my ( $self, $operation ) = @_;
    $self->_pg_context_statement( '', 0 ) if $self->_execution_db_context;
    return $self->SUPER::_handler_unit($operation);
}

sub _external_transaction {
    my ( $self, $work ) = @_;
    $self->_pg_context_statement( '', 0 ) if $self->_execution_db_context;
    return $self->SUPER::_external_transaction($work);
}

sub _pg_begin_read {
    my ( $self, $locks, $explicit ) = @_;
    my $dbh = $self->{dbh};
    if ( $self->_execution_db_context ) {
        $self->_pg_context_statement(
            $explicit
            ? 'BEGIN READ ONLY NOT DEFERRABLE; '
            : 'SET TRANSACTION READ ONLY, NOT DEFERRABLE; ',
            1
        );
        return;
    }
    $self->_pg_require_utf8 unless $explicit;
    local $dbh->{RaiseError} = 1;
    local $dbh->{PrintError} = 0;

    # Previously the first SELECT took a read-write snapshot before setting
    # READ ONLY, so a host's default DEFERRABLE never made our reads wait for
    # a safe snapshot. Preserve that behavior without changing session defaults.
    my $sql =
      $explicit
      ? ( $locks ? 'BEGIN' : 'BEGIN READ ONLY NOT DEFERRABLE' )
      : 'SET TRANSACTION READ ONLY, NOT DEFERRABLE';
    defined( $dbh->do($sql) )
      or
      die Selecto::SQL::_dbi_error( $dbh, 'read transaction control failed' );
    return;
}

# Broad-write selection still uses physical identities while holding row locks.
sub _write_uses_physical_ids { return $_[0]->_pg_session_checked; }

# PostgreSQL sees no conflict between rows of one key in two tables. The lock is
# taken in a statement of its own: the check that follows then sees what its
# holder committed, as every statement of a READ COMMITTED transaction does. In a
# host's REPEATABLE READ transaction it would not, so the write is refused.
sub _lock_shared_keys {
    my ( $self, @names ) = @_;
    for my $name (@names) {
        my $sth = $self->dbh->prepare(
            $self->_statement_sql(
                    'SELECT CAST(pg_catalog.pg_advisory_xact_lock('
                  . 'pg_catalog.hashtextextended(CAST('
                  . $self->placeholder(1)
                  . ' AS pg_catalog.text), 0)) AS pg_catalog.text), '
                  . q{pg_catalog.current_setting('transaction_isolation')}
            )
          )
          or die Selecto::SQL::_dbi_error( $self->dbh,
            'shared key lock preparation failed' );
        defined(
            $self->_execute_statement( $sth, ["selecto shared key $name"] ) )
          or die Selecto::SQL::_dbi_error( $sth, 'shared key lock failed' );
        my ( undef, $isolation ) = $sth->fetchrow_array;
        $sth->finish;
        Selecto::Error->throw( 'query_rule_not_evaluable',
'a key that another table shares cannot be checked in a REPEATABLE READ transaction'
        ) if ( $isolation // 'repeatable read' ) eq 'repeatable read';
    }
    return;
}

sub _insert_scope_failure {
    my ( $self, $command ) = @_;
    my ($trigger) = $self->dbh->selectrow_array(
        q{SELECT CAST(EXISTS(SELECT 1 FROM pg_catalog.pg_trigger t
        WHERE t.tgrelid OPERATOR(pg_catalog.=) pg_catalog.to_regclass(CAST(? AS pg_catalog.text))
          AND NOT t.tgisinternal AND t.tgenabled OPERATOR(pg_catalog.<>) 'D'
          AND (t.tgtype OPERATOR(pg_catalog.&) CAST(7 AS pg_catalog.int2)) OPERATOR(pg_catalog.=) CAST(7 AS pg_catalog.int2)) AS pg_catalog.int4)},
        undef,
        $self->quote_identifier(
            Selecto::Identifier::checked( $command->relation )
        )
    );
    Selecto::Error->throw(
        'query_rule_not_evaluable',
'a BEFORE INSERT trigger rewrote the guarded row; the insert admission cannot be evaluated',
        { reason => 'transforming_trigger', relation => $command->relation }
    ) if $trigger;
}

# Reads. With no transaction open, a generated read is one autocommit
# statement: no READ ONLY and no transaction of its own, so a view or function of the
# host's that writes is committed, as it is for the host's own SELECT. A
# hand-built read keeps a READ ONLY transaction of its own, rolled back: that
# is what refuses a hand-built write (25006), and nothing it changes outlasts
# it. One that locks rows keeps a transaction too, not read-only (its locks
# end with it). In the host's transaction a read runs as written: the host
# owns that transaction. Nested reads run under the outer one.
sub _read_clock_scope_needed {
    my ( $self, $query ) = @_;
    return 0
      if $self->{_selecto_pg_read_guard}
      || ( ref( $self->{_selecto_read_clock} ) eq 'HASH'
        && defined( $self->{_selecto_read_clock}{today} ) )
      || defined(
          $query
        ? $query->timezone // $self->default_timezone
        : $self->default_timezone
      );

    # A row lock gets a transaction of its own only on a native handle. On any
    # other handle _guarded_read opens nothing, so there is no scope to wait
    # for, and a caller told to wait would ask again without end.
    return $self->_execution_db_context
      || ( $query
        && defined( $query->row_lock )
        && $self->_pg_session_checked );
}

sub _bounded_clock_scope_needed {
    my ($self) = @_;
    return !$self->{_selecto_pg_read_guard}
      && !( ref( $self->{_selecto_read_clock} ) eq 'HASH'
        && defined( $self->{_selecto_read_clock}{today} ) )
      && !defined( $self->default_timezone )
      && $self->_pg_session_checked;
}

sub _guarded_read {
    my ( $self, $source, $work ) = @_;
    $self->_assert_connection_usable;
    if ( $self->_execution_db_context ) {
        Selecto::Error->throw( 'unsupported_feature',
            'database context requires a native PostgreSQL handle' )
          unless $self->_pg_session_checked;
        if ( $self->{_selecto_pg_read_guard} ) {
            $self->_pg_context_statement( '', 0 );
            return $work->();
        }
        return $self->_pg_context_read( $source, $work );
    }
    return $work->() if $self->{_selecto_pg_read_guard};

    # The work always runs under the guard, on any handle: a caller that
    # re-enters from inside it must find its scope question answered.
    local $self->{_selecto_pg_read_guard} = 1;
    return $work->() unless $self->_pg_session_checked;
    return $self->_generated_read_unasked( $source, $work )
      if $self->_reads_unasked($source);
    my $scope = $self->_read_guard_scope;
    $self->_admit_hand_built($source);
    if ( $scope eq 'host' ) {
        $self->_refuse_hand_built_write($source);
        $self->_pg_require_utf8;
        return $self->_run_bare_read($work);
    }
    my $dbh   = $self->{dbh};
    my $locks = blessed($source) && $source->{_selecto_row_lock};

    # Check before opening anything; an invalid encoding must not touch the
    # host's session, even when a transaction-control statement would fail.
    $self->_pg_require_utf8;

    # Only a statement compile vouches for runs bare; anything else is
    # hand-built and keeps the frame.
    return $self->_run_bare_read($work) if !$locks && _generated($source);
    if (  !$locks
        && $self->{_selecto_pg_pipeline_eligible}
        && $self->_pg_pipeline_available )
    {
        local $self->{_selecto_pg_pipeline_frame} = 1;
        return $work->();
    }
    my $result;
    my $ok = eval {
        $self->_pg_begin_read( $locks, 1 );
        $result = $work->();
        1;
    };
    my $error = $ok ? undef : $@;

    # (Read at once: the rollback clears the handle's error.)
    $error = $self->normalize_error($error)
      if !$ok && !blessed($error) && "$error" =~ /\ADBD::/;
    my $ended;
    my $ending_ok = eval {
        local $dbh->{PrintError} = 0;
        local $dbh->{RaiseError} = 1;
        $ended = defined( $dbh->do('ROLLBACK') );
        1;
    };
    unless ( $ending_ok && $ended ) {

        # A read that cannot be ended is not left open for the host to commit.
        my $ending = $self->_transaction_control_error(
            $ending_ok ? 'the read could not be ended' : $@ );
        Selecto::Adapter::_quarantine_handle($dbh);
        eval { local $dbh->{PrintError} = 0; $dbh->disconnect };
        die( $ok ? $ending : $error );
    }
    die $error unless $ok;
    return $result;
}

# Stock DBD::Pg learns the transaction state only from the server: pg_ping, one
# round trip before the read. A generated read that locks no rows runs as
# written wherever it is (the host's transaction, or one autocommit
# statement), so nothing it does depends on the answer. It is sent without
# asking, and a failure is read for what the check would have refused: 25P02
# (the host's transaction had already failed; the server ran nothing) or a
# lost connection. A driver with a local pg_transaction_status keeps the check.
sub _run_bare_read {
    my ( $self, $work ) = @_;
    my $dbh = $self->{dbh};
    return $work->() unless $dbh->can('pg_transaction_status');
    my $wantarray = wantarray;
    my @result;
    return $wantarray ? @result : $result[0]
      if eval {
        if   ($wantarray) { @result    = $work->() }
        else              { $result[0] = $work->() }
        1;
      };
    my $error = $@;
    my $state = (
        blessed($error)
          && $error->can('details')
        ? ( $error->details // {} )->{sqlstate}
        : undef
    ) // eval { $dbh->state } // '';
    _refuse_connection_state('inerror') if $state eq '25P02';
    _refuse_connection_state('unknown')
      if $state =~ /\A08/
      || $state =~ /\A57P0[123]\z/
      || !eval { $dbh->{Active} }
      || ( eval { $dbh->pg_transaction_status } // 4 ) == 4;
    die $error;
}

sub _reads_unasked {
    my ( $self, $source ) = @_;
    return 0 if $self->{dbh}->can('pg_transaction_status');
    return _generated($source) && !$source->{_selecto_row_lock} ? 1 : 0;
}

sub _generated_read_unasked {
    my ( $self, $source, $work ) = @_;
    my $dbh = $self->{dbh};

    # The local refusals of _read_guard_scope, in its order.
    Selecto::Error->throw(
        'handle_owned_by_stream',
'the handle belongs to an open bounded stream until it closes: call begin_work before the stream to use the '
          . 'handle between fetches',
        { method => 'selecto' }
      )
      if $Selecto::PostgreSQL::Stream::OWNED{ Scalar::Util::refaddr($dbh)
          // 0 };
    $self->_refuse_pending_result;
    delete $self->{_selecto_pg_new_savepoint};
    $self->_admit_hand_built($source);
    $self->_pg_require_utf8;
    my $wantarray = wantarray;
    my @result;
    return $wantarray ? @result : $result[0]
      if eval {
        if   ($wantarray) { @result    = $work->() }
        else              { $result[0] = $work->() }
        1;
      };
    my $error = $@;
    my $state = (
        blessed($error)
          && $error->can('details')
        ? ( $error->details // {} )->{sqlstate}
        : undef
    ) // eval { $dbh->state } // '';
    _refuse_connection_state('inerror') if $state eq '25P02';
    _refuse_connection_state('unknown')
      if $state =~ /\A08/ || !eval { $dbh->{Active} };
    die $error;
}

# A statement the adapter compiled, or derived from one it compiled.
sub _generated {
    my ($statement) = @_;
    return
         blessed($statement)
      && $statement->can('relations')
      && defined( $statement->relations ) ? 1 : 0;
}

# Reads follow the collation of a tenant column as yet. A write, and what is read for
# it, compares the bytes.
sub _exact_identity_compare { return $_[0]->{_selecto_in_write} ? 1 : 0; }

sub preview_write {
    my $self = shift;
    local $self->{_selecto_in_write} = 1;
    return $self->SUPER::preview_write(@_);
}

sub _compile_write {
    my ( $self, $command ) = @_;
    local $self->{_selecto_in_write} = 1;
    return $self->SUPER::_compile_write($command);
}

# Tenant "a" is not "A", also in a citext column or under a collation that is not
# deterministic. The equality keeps the index and the planner's estimate; the
# CASE after it is true or false for a NULL, so that NOT finds no more rows.
sub _identity_same_sql {
    my ( $self, $left, $right, $exact ) = @_;
    my $same =
"CASE WHEN pg_catalog.textne(($left)::pg_catalog.text COLLATE pg_catalog.\"C\", "
      . "($right)::pg_catalog.text) THEN NULL ELSE 1 END IS NOT NULL";
    return $same unless $exact == 2;

    # Equal values of these types may have different texts, such as 1 and 1.0.
    return
        "(pg_catalog.pg_typeof($left) = ANY ('{smallint,integer,bigint,numeric,"
      . "real,double precision,interval}'::pg_catalog.regtype[]) OR $same)";
}

sub _identity_equal_sql {
    my ( $self, $left, $right, $exact ) = @_;
    return "$left = $right" unless $exact;
    return
      "($left = $right AND "
      . $self->_identity_same_sql( $left, $right, $exact ) . ')';
}

sub _identity_correlation_sql {
    my ( $self, $inner, $outer, $exact ) = @_;
    my $plain = "$inner IS NOT DISTINCT FROM $outer";
    return $plain unless $exact;
    return
      "($plain AND "
      . $self->_identity_same_sql( $inner, $outer, $exact ) . ')';
}

sub _identity_values_sql {
    my ( $self, $column, $values, $params, $exact ) = @_;
    my $first = @$params + 1;
    my $plain = $self->SUPER::_identity_values_sql( $column, $values, $params );
    return $plain unless $exact;

  # The comparison of the bytes is true for a NULL. Beside other members that
  # would accept a value that the list finds under the collation only, so a NULL
  # is unknown here, as in SQL.
    my @same = map {
        my $value  = $params->[ $_ - 1 ];
        my $marker = $self->placeholder($_);
        my $sql    = $self->_identity_same_sql( $column, $marker, $exact );
           !defined $value ? 'NULL'
          : ref $value     ? "($sql AND ($marker IS NOT NULL OR NULL))"
          :                  $sql;
    } $first .. @$params;
    my $same = @same == 1 ? $same[0] : '(' . join( ' OR ', @same ) . ')';
    return "($plain AND $same)";
}

# These comparisons once followed the collation. A negated one still does: there the
# exact form would admit the rows that only the collation finds equal, and a limit of
# the host may only get narrower. _selecto_sense says what a comparison that holds does
# for its row: it admits it, or under an odd number of NOTs "refuses" it, or in a
# condition inside a value (CASE, an aggregate) "either".
sub _compares_bytes {
    my ( $self, $kind ) = @_;
    return ( $self->{_selecto_sense} // 'admits' ) eq
      ( $kind eq 'ne' ? 'refuses' : 'admits' );
}

my %SENSED = map { $_ => 1 } qw(and or exists eq ne in);

sub _sense_below {
    my ( $self, $kind ) = @_;
    my $sense = $self->{_selecto_sense} // 'admits';
    return $sense if $SENSED{$kind} || $sense eq 'either';
    return 'either' unless $kind eq 'not';
    return $sense eq 'admits' ? 'refuses' : 'admits';
}

# A nested statement limits its own rows.
sub _compile_single {
    my $self = shift;
    local $self->{_selecto_sense};
    return $self->SUPER::_compile_single(@_);
}

sub _compile_write_predicate {
    my ( $self, $expression, $params ) = @_;
    local $self->{_selecto_sense} = $self->_sense_below( $expression->kind )
      if blessed($expression) && $expression->isa('Selecto::Expression');
    return $self->SUPER::_compile_write_predicate( $expression, $params );
}

# A uuid column compares the value, however it is written.
sub _identity_type {
    my ( $self, $type ) = @_;
    my $name = ref($type) eq 'HASH' ? $type->{type} : $type;
    return 0
      if defined($name)
      && !ref($name)
      && lc($name) =~ /\A\s*(?:uuid|binary_id)\s*\z/;
    return $self->SUPER::_identity_type($type);
}

# The conditions and the fixed where of an association choose rows and limit no
# tenant: its tenant has a comparison of its own beside them.
sub _exact_conditions { return 0; }

sub _compile_expression {
    my ( $self, $domain, $expression, $params, @rest ) = @_;
    return $self->SUPER::_compile_expression( $domain, $expression, $params,
        @rest )
      unless $self->_exact_identity_compare;
    my $within = $self->_within_host($expression);
    local $self->{_selecto_sense} =
      $within && !$self->{_selecto_in_host} ? undef : $self->{_selecto_sense};
    local $self->{_selecto_in_host} = $within;
    my $kind = blessed($expression)
      && $expression->isa('Selecto::Expression') ? $expression->kind : '';
    $self->{_selecto_sense} = $self->_sense_below($kind);
    my $exact =
        $self->_compares_bytes($kind)
      ? $self->_identity_predicate_sql( $domain, $expression, $params )
      : undef;
    return $exact
      // $self->SUPER::_compile_expression( $domain, $expression, $params,
        @rest );
}

# A member's groups that a tenant is joined to do not put "a" and "A" together.
sub _compile_group_expression {
    my ( $self, $domain, $expression, $params, $byte_groups ) = @_;
    return $self->_reused_group_sql(
        $self->SUPER::_compile_group_expression(
            $domain, $expression, $params
        ),
        $expression,
        $byte_groups
    );
}

sub _reused_group_sql {
    my ( $self, $sql, $expression, $byte_groups ) = @_;
    return $sql
      unless ref($byte_groups) eq 'HASH'
      && $byte_groups->{all}
      && blessed($expression);
    return $self->_exact_text_sql($sql) . ", $sql";
}

sub _exact_text_sql {
    return "(($_[1])::pg_catalog.text COLLATE pg_catalog.\"C\")";
}

# In the host's transaction nothing stops a write, so a hand-built read that would
# write refuses by its words first (this stops honest mistakes, not evasion):
# a data-modifying WITH, SELECT INTO, EXPLAIN ANALYZE of either. A function the
# host wrote is the host's, as a view's is; a row lock or a sequence's next value
# in the host's transaction is the host's to take.
sub _refuse_hand_built_write {
    my ( $self, $statement ) = @_;
    return unless Selecto::SQL::_hand_built($statement);
    Selecto::Error->throw(
        'query_rule_not_evaluable',
'a hand-built statement that may write cannot run inside a host transaction here',
        { reason => 'hand_built_in_host_transaction' }
    ) if $self->_hand_built_may_write( $statement->sql // '' );
    return;
}

sub _hand_built_may_write {
    my ( $self, $sql ) = @_;

 # (Literals are blanked where they read one way only; '#' is an operator here.)
    my $text =
      Selecto::SQL::_hand_built_text($sql) =~ s{/\*.*?\*/|--[^\n]*}{ }gsr;
    $text =~ s/"[^"]*"/ /g;
    my $start = Selecto::SQL::_hand_built_start($text);
    return 0 if $start =~ /\ASHOW\b/i;
    return 0 if $start =~ /\AEXPLAIN\b/i && $start !~ /\bANALY[SZ]E\b/i;
    $text =~ s/\bFOR\s+(?:NO\s+KEY\s+)?UPDATE\b/ /gi;
    return $text =~ /\b(?:INSERT|UPDATE|DELETE|MERGE|TRUNCATE|INTO)\b/i ? 1 : 0;
}

# Before a write sends anything, refresh the session's local UTF-8 status.
# A busy connection is the write's own guard to refuse.
for my $method (
    qw(execute_write execute_batch execute_graph execute_transaction
    execute_write_unsafe execute_batch_unsafe execute_graph_unsafe)
  )
{
   # This local block installs trusted method names in the package symbol table.
    no strict 'refs';    ## no critic (TestingAndDebugging::ProhibitNoStrict)
    my $inherited = Selecto::SQL->can($method) or next;
    next if defined &{"Selecto::PostgreSQL::$method"};
    *{"Selecto::PostgreSQL::$method"} = sub {
        my ( $self, @args ) = @_;
        $self->_pg_require_utf8 unless eval { $self->{dbh}{pg_async_status} };
        local $self->{_selecto_in_write} = 1;
        return $self->$inherited(@args);
    };
}

# Loaded here and not by the operation that needs them first: see Selecto::Engine.
require Selecto::PostgreSQL::Merge;
require Selecto::PostgreSQL::RuleCandidates;
require Selecto::PostgreSQL::Stream;

1;

__END__

=head1 NAME

Selecto::PostgreSQL - PostgreSQL adapter

=head1 SYNOPSIS

  use DBI;
  use Selecto;

  my $dbh = DBI->connect('dbi:Pg:dbname=app;host=db', $user, $password,
      {RaiseError => 1, PrintError => 0, AutoCommit => 1});
  my $adapter = Selecto->adapter(postgresql => (dbh => $dbh));

  # Optional attributes:
  my $adapter = Selecto->adapter(postgresql => (
      dbh              => $dbh,
      transaction_mode => 'external',  # see Selecto::SQL
      rollup_sort_fix  => 'auto',      # 'auto' (default), 1 or 0
      canonical_values => 1,           # default 0: driver values; see RESULT VALUES
      canonical_sql    => 0,           # default 0: decode canonical values in Perl
  ));

  # Or per call:
  my $rows = $engine->all($query, canonical_values => 1)->{rows};

=head1 DESCRIPTION

The reference adapter, registered as C<postgresql>. It needs L<DBD::Pg>
3.016 or newer and is the adapter certified against the shared Selecto
specification suite.

It writes a plain name (lowercase letters, digits and underscores, not a
keyword) bare, double-quotes every other name, compiles to numbered C<$1>
parameters, and reuses a parameter's identity when the same governed
expression appears in selections, grouping and ordering. It supports every
query feature in this distribution: CTEs and recursive CTEs, window
functions, set operations, C<ROLLUP>, lateral joins, JSON rowsets, array
rowsets and array predicates, JSON containment, full-text search, computed
value expressions, C<FOR SHARE> row locks, streaming and projection sums.
Writes support C<RETURNING> and write graphs.

For bounded result buffering, pass C<< bounded => 1 >> to C<stream>. A real
DBD::Pg handle then uses a server cursor, not a C<RowCacheSize> hint, and
buffers at most C<fetch_size> rows (default 1) per round trip. See
L<Selecto::PostgreSQL::Stream> for transaction ownership and cleanup rules.

=head1 RESULT VALUES

By default (C<< canonical_values => 0 >>) C<execute_query>, and so
C<< $engine->all >>, C<< $engine->stream >> and C<projection_sum>, return
exactly the values DBD::Pg fetched: Selecto does not touch them.

Ask for I<canonical values> per call with C<< canonical_values => 1 >>
(C<< $engine->all($query, canonical_values => 1) >>, likewise C<stream> and
C<projection_sum>), or for every call with the adapter attribute
C<< canonical_values => 1 >>; a call's C<< canonical_values => 0 >> then asks
for driver values again. Canonical values are what this adapter returned by
default up to version 0.2.2 (the API, canned pages, co-domain lookups and
certification ask for them):

=over 4

=item * C<smallint>, C<integer>, C<bigint>: Perl numbers (C<int()>), so they
encode as JSON numbers. DBD::Pg 3 already returns them as numbers.

=item * C<boolean>: C<1> or C<0>, as DBD::Pg returns them.

=item * C<numeric>: the driver text without trailing fractional zeros or a
trailing point, and C<-0> as C<0> (C<10.500> is C<10.5>, C<7152.00> is
C<7152>; C<NaN> and the infinities are unchanged).

=item * C<real>, C<double precision>: DBD::Pg returns Perl numbers; the
canonical value is the shortest decimal string that reads back as the same
double, so no bit of the value is lost: Perl's own 15-digit string when that
is exact (C<1.5>, C<10000000000> for C<1e+10>, C<1e+20>, C<0.1>, C<Inf>,
C<NaN>, C<0> for C<-0>), otherwise 16 or 17 significant digits, in exponent
form from C<1e+15> (C<0.30000000000000004>, C<9.007199254740992e+15>,
C<1.7976931348623157e+308>). It encodes as a JSON string. Before 0.6.0 the value
was always Perl's 15-digit string (C<0.3> for C<0.30000000000000004>). Text a
handle returns instead of a number is the driver's text with the C<numeric>
trimming.

=item * C<timestamp>, C<timestamptz>: the ISO form in the session
C<TimeZone>, with C<T> between date and time, the fraction without trailing
zeros, and the session's UTC offset unless it is zero (C<2024-01-01T10:00:00>,
C<2024-06-01T12:34:56.789+05:30>, C<2024-01-01T04:00:00-06>; historic offsets
keep their seconds, C<1849-12-31T18:09:24-05:50:36>). A BC value ends in
C<TBC> (after its offset, zero included), and the infinities are
C<infinity> and C<-infinity>.

=item * C<date>: C<YYYY-MM-DD>, C<0044-03-15 BC>, C<infinity>.

=item * Everything else (text, C<json>/C<jsonb> text, UUIDs, arrays): the
driver value.

=back

By default (C<< canonical_sql => 0 >>) canonical values are decoded in Perl
from the driver's values and result types, exactly as up to 0.2.2. Dates and
timestamps are decoded from the session's C<ISO> C<DateStyle> (the default);
under another style (C<SQL>, C<Postgres>, C<German>) a result holding one
refuses (C<query_rule_not_evaluable>, reason C<date_style>).

=head2 Canonical values in SQL (opt-in)

With C<< canonical_sql => 1 >> PostgreSQL formats some canonical values
itself, and their dates and timestamps are always the ISO form, whatever the
session C<DateStyle> (under C<ISO> the values are the same as the Perl
decode's). It is off by default because the Perl decode measured faster at
every result size (100,000 rows: about 154 ms in Perl against 213 ms in SQL),
and the longer statement costs every small query its parse and plan time. With
it on, each top-level selection of a stored field whose declared domain type
is C<decimal>, C<date>, C<naive_datetime> or C<utc_datetime> is wrapped, in
the outermost select list only, in SQL that gives the canonical text. The
declared type chooses the columns and the formatters that may apply; the
column's PostgreSQL type picks one (C<CASE> on C<pg_typeof> of a constant, so
the value is not evaluated for it): C<CAST(trim_scale(x) AS TEXT)> for
C<numeric> (PostgreSQL 13 and newer; on 12 decimal fields stay in Perl), and
C<TO_CHAR> for C<date>, C<timestamp> and C<timestamptz> (with C<TO_CHAR(x,
'OF')> for the offset, and the offset's seconds, which C<OF> omits, for values
before 1972). So a timestamptz declared C<naive_datetime>, a C<utc_datetime>
localized by a query timezone or stored C<naive_utc> (or without the hint),
and a C<date> column declared as a datetime come out as before. A column of
any other type is its PostgreSQL text: exact for text columns (a date or
decimal kept in a C<VARCHAR>); a C<timestamp> declared C<date> is its server
text (C<2024-01-01 10:00:00>); a C<real> or C<double precision> column
declared C<decimal> is the server's text (C<1e+20>, C<Infinity>) rather than
its Perl string (C<1e+20>, C<Inf>), and an C<integer> column declared
C<decimal> is a string (C<"7">) rather than a number. A date or datetime field
must be a column PostgreSQL can cast to C<date>, C<timestamp> and
C<timestamptz> (a date, timestamp or text type).

The formatted statement is longer: PostgreSQL parses and plans each datetime
column's formatter in roughly 30 to 50 microseconds, a date's or decimal's in
about 10 to 20, every time the statement is prepared. That is paid on every
call, and only once per
connection and SQL text with it. Per row, C<TO_CHAR> costs PostgreSQL about
0.2 (date) to 0.6 (timestamptz) microseconds.

With C<< canonical_sql => 1 >>, Perl decodes every other column from its
PostgreSQL result type: integers, booleans and floats (whose canonical form is
Perl's own number formatting, which SQL cannot reproduce), aggregates and
other expressions, computed fields, and every column of an ordered rollup, a
set operation or a statement built outside C<compile>. ORDER BY, GROUP BY,
window functions and pagination use the underlying values, never output names
or positions. Streams, bounded streams and L<Selecto::BoundedQuery> format the
same columns. With the default C<< canonical_sql => 0 >> every canonical value
is decoded in Perl, from the result types, and compile records nothing for
formatting.

=head2 Moving from 0.2.2

With DBD::Pg 3, a host that does not ask for canonical values sees these
differences: C<numeric> keeps its scale (C<10.500>, not C<10.5>);
C<real> and C<double precision> are Perl numbers, which encode as JSON
numbers, instead of strings; C<timestamp> and C<timestamptz> are the server
text (C<2024-01-01 10:00:00+00>, or another offset under the session
C<TimeZone>), not C<2024-01-01T10:00:00>. Integers, booleans, text, dates
and JSON text are the same either way.

Versions up to 0.2.2 returned canonical values by default. To keep that
behaviour for a whole host, construct the adapter with
C<< canonical_values => 1 >>; to keep it for particular reads, pass
C<< canonical_values => 1 >> to C<all>, C<stream> or C<projection_sum>.
Code that already uses C<export_scalars> is unaffected. A subclass that
overrides C<execute_query> is not sent C<canonical_values> unless its
C<supports('canonical_values')> says so.

=head1 EXPORT SCALARS

C<< $engine->all($query, export_scalars => 1) >> returns canonical export
scalars for API exports: a NUMERIC is the text PostgreSQL writes for it,
which is plain notation at the column's scale (C<533.10>, C<7152.00>,
C<-0.0001>, C<42> for C<NUMERIC(10,0)>); a boolean is C<JSON::PP::true> or
C<JSON::PP::false>; C<json> and C<jsonb> are decoded JSON values. Integers,
text, C<DATE> (C<YYYY-MM-DD>), C<TIMESTAMP> (C<YYYY-MM-DDTHH:MM:SS>) and
floats are canonical values (see L</RESULT VALUES>), whatever the adapter's
C<canonical_values>. Export scalars are decoded in Perl. Canonical values
without the option differ: decimals lose trailing zeros (C<533.1>), booleans
are C<1> or C<0> and JSON columns are text.

=head1 ATTRIBUTES

=head2 rollup_sort_fix

Selecto sorts rollup results so the grand total precedes the values of a
one-level rollup while a real C<NULL> bucket stays last, using
C<NULLS FIRST> ordering for multi-level hierarchies. PostgreSQL 17 and older
need that ordering and pagination wrapped around a C<rollupfix> subquery.
With C<auto> the adapter reads C<server_version_num> once and disables the
wrapper on PostgreSQL 18 and newer; C<1> or C<0> force it on or off.

C<prefers_additive_rollup> returns C<1> because PostgreSQL does not
parallelise grouping sets: a plain C<GROUP BY> can plan with parallel workers,
so L<Selecto::API::Spa> uses the single-query additive in-memory rollup path
when every aggregate is additive and keeps native C<GROUP BY ROLLUP> for
non-additive aggregates.

=head2 canonical_values

C<0> (the default): results hold the driver's values. C<1>: results hold
canonical values unless a call passes C<< canonical_values => 0 >>. See
L</RESULT VALUES>.

=head2 canonical_sql

C<0> (the default): every canonical value is decoded in Perl from the result
types, which needs the session C<DateStyle> to be C<ISO>. C<1> (opt-in):
canonical decimal, date and timestamp fields are formatted by PostgreSQL,
always in the ISO form (see L</Canonical values in SQL (opt-in)>).

=head2 Unsupported in 0.6.0

C<schemas> is refused (C<invalid_adapter>): put the schemas on the
connection's C<search_path>, or use the engine's tenant prefix.
C<temporary_relations> and C<catalog_trust> are accepted and ignored.

=head1 ERRORS

Constraint failures are reported with portable codes and without the
driver's message: C<database_not_null_violation> (with the field when
known), C<database_unique_violation> (with the key fields),
C<database_foreign_key_violation> and C<database_check_violation>. Other
failures become C<query_error>.

The SQLSTATE decides the kind. Deleting a row, or changing its key, while a
foreign key declared C<RESTRICT> still references it is
C<database_foreign_key_violation> on every server version: PostgreSQL 18
reports it as C<23001>, older servers as C<23503>. A unique key's fields
are the columns of the server's first C<DETAIL> line
(C<Key (name, kind)=(...)>): plain names
and quoted plain names; a key on an expression has none. The not-null and
unique errors also carry C<details.relation> and C<details.schema>, the
table and schema the server reports (its C<PG_DIAG> fields, read with
C<pg_error_field>). A violation the server reports with a C<CONTEXT> (it was
raised inside a trigger, a function or a remote command, not by the
statement that was sent) or without a table (a trigger's own C<RAISE> with a
constraint SQLSTATE) keeps its code and carries no field, key, relation or
schema. The adapter writes plain table names and does not know which
schema the C<search_path> resolved them in; a host that does can compare
C<details.schema>.

=head1 READS

With no transaction open, a generated read (a statement C<compile> returned,
or one an adapter derived from it) is one autocommit statement: no
C<READ ONLY> and no transaction of its own. It runs as the host's own
C<SELECT> would, so a view or function of the host's that writes (a view
using C<nextval>, an audit function) is committed when a generated read
reaches it, and a session setting such code changes lasts. An unbounded
stream is one statement too and runs the same way. No C<statement_timeout> is
sent unless a deadline is asked for (L<Selecto::QueryBudget>), and the
session's value is unchanged after one.

A hand-built read, with no transaction open, is a transaction of its own:
C<BEGIN READ ONLY NOT DEFERRABLE>, the query, C<ROLLBACK>. When DBD::Pg exposes
C<pg_transaction_status>, the ownership check uses local libpq state; older
drivers retain C<pg_ping>, one round trip before a hand-built read and wherever a
read needs a transaction or savepoint of its own, which is what tells them a raw host C<BEGIN>, a failed
transaction, a busy connection and a lost one. A generated read that locks no
rows is not preceded by it: it runs as written wherever it is, and a failed
host transaction (C<25P02>) or a lost connection is still refused as
C<transaction_state_unsafe>, from the failure. When the driver also exposes
C<pg_pipeline>, hand-built materialized reads can send that entire frame without an
intermediate wait. If the driver exposes C<pg_can_pipeline>, it must return true:
this selects supported builds and loaded libpq libraries and honors the handle's
C<pg_pipeline =E<gt> 0> opt-out. Unsupported or disabled handles use sequential
execution without a pipeline error. Earlier pipeline drivers without
C<pg_can_pipeline> are selected by method presence alone.
An error boundary before ROLLBACK makes cleanup run after a
failed read; successful cleanup and idle state are required before returning.
A failed cleanup disconnects the handle. Streams, locking reads, handle or
adapter subclasses, and handles with DBI callbacks/error handlers or a custom
warning handler retain sequential execution to preserve their hooks. C<client_encoding> is checked from libpq's local
parameter status on every operation, without a query. Nothing a hand-built
read reaches can write, and nothing it changes outlasts it: a data-modifying
C<WITH>, a view using C<nextval> or an audit function refuses (C<query_error>,
C<details.category> C<read_only_transaction>, SQLSTATE C<25006>). A generated
read that locks rows (C<for_update>, C<for_share>) has a transaction of its
own, not read-only; its locks end with it.

Inside the host's transaction a read runs as the host's own statement would:
its locks, snapshot and any write a view makes belong to that transaction,
and a read that fails leaves it aborted for the host to roll back. libpq's
transaction status decides which case applies, so a transaction opened with
a raw C<BEGIN> is the host's too. A connection with a pending asynchronous
result (C<pg_async>, before C<pg_result>), busy with another statement or
inside an aborted transaction is refused with C<transaction_state_unsafe>
(details C<state>: C<active>, C<inerror> or C<unknown>) before anything is
sent.

A hand-built statement given to C<execute_query> or C<stream_query> is the
host's own code: never build one from end-user input. It must be one
statement beginning C<SELECT>, C<WITH>, C<VALUES>, C<TABLE>, C<SHOW> or
C<EXPLAIN>, or it refuses (C<query_rule_not_evaluable>, reason
C<hand_built_not_a_read>). With no transaction open it runs as written,
under C<READ ONLY>. In the host's transaction nothing would stop a write, so
one whose words could write (C<INSERT>, C<UPDATE>, C<DELETE>, C<MERGE>,
C<TRUNCATE> or C<INTO>, as a data-modifying C<WITH> or C<SELECT INTO> uses,
and C<EXPLAIN ANALYZE> of one) refuses first (reason
C<hand_built_in_host_transaction>); a row lock (C<FOR UPDATE>) is allowed. The
check reads words, not meaning: a function or view the host wrote is the host's,
and beside a comment or dollar quote a word inside a string literal counts
too. Otherwise it runs as written. This stops honest mistakes, not evasion.
Selecto needs handles with
C<< RaiseError => 1 >>.

A bounded stream needs a transaction for its cursor: on an idle handle it
opens a C<READ ONLY> one of its own, generated or hand-built; see
L<Selecto::PostgreSQL::Stream>.

=head1 WRITES

Governed updates evaluate their trusted scope in the same statement's
C<RETURNING>; guarded inserts evaluate their full insert guard there. This
covers storage coercion, defaults and BEFORE-row transformations without a
separate stored-row read. Broad writes retain bounded selection with row
locks; identity-bounded writes need no selection snapshot. Expected counts
are checked before commit, and failures roll back within the owned write scope.

Governed writes do not catalog-check host-installed rules, statement or
deferred triggers, relation topology or concurrent owner DDL. These objects
belong to the host's trusted schema. TA005 retains a narrow transforming
insert-trigger error classification, and typed insert admission still checks
actual storage types. Host transaction ownership, encoding, hand-built SQL
refusals and non-relaxing query deadlines remain enforced.

=head1 WHAT THE HOST MUST PROVIDE

Selecto's statements run in the host's session, under its settings, and
resolve names as the host's own queries do. The host provides:

=over 4

=item * C<client_encoding> UTF8. Bound values are UTF-8; read as another
encoding a tenant name with an accent is another tenant's. It is refreshed
from libpq's local parameter status before reads and writes, and before
each host-owned cursor fetch; no successful check is cached across calls.

=item * A C<search_path> that names the application's schemas. Generated
statements name relations by the engine's tenant prefix when it has one, and
otherwise plainly; operators, functions and types are written plainly too.
An extension (C<citext>) must be in a schema on the path for its operators
to apply.

=item * No untrusted role with C<CREATE> on a schema on the path. An
operator or function created there (an exact-type C<=> over C<varchar>, a
C<lower(varchar)>) would be chosen over C<pg_catalog>'s, for Selecto's
statements as for any other. Triggers, views and row-security policies must
schema-qualify the functions they call.

=item * C<DateStyle> C<ISO> (the default) for canonical values decoded in
Perl. Under another style a result with a date or timestamp refuses
(C<query_rule_not_evaluable>, reason C<date_style>) rather than return that
style's text; C<< canonical_sql => 1 >> formats them as ISO whatever the
style.

=item * Transactions through DBI (C<begin_work>, C<commit>, C<rollback>).
A raw text C<BEGIN> is seen and respected, but a pooled connection can
reconnect between statements.

=item * A managed write's own transaction is C<READ COMMITTED> whatever the
session default. A single write on an idle handle opens it with one statement,
C<BEGIN ISOLATION LEVEL READ COMMITTED>, and ends it with C<COMMIT> or
C<ROLLBACK> sent as text, so C<AutoCommit> stays on while that write runs; no
host code runs inside it. Batches, graphs and L<Selecto::Engine/transaction>
use C<begin_work> and C<SET TRANSACTION>, with C<AutoCommit> off for the code
they run.

On a driver without C<pg_transaction_status> such a write learns whether the
host has a raw C<BEGIN> open in its own first round trip, with no C<pg_ping>
before it: C<BEGIN; SELECT statement_timestamp() = transaction_timestamp(),
current_setting('transaction_isolation')> as one simple query. A new
transaction goes on as the write's own; inside the host's transaction the
bare C<BEGIN> is a no-op (its warning is not printed) and the write takes a
savepoint, as before. If the session default isolation is not C<READ
COMMITTED> the new transaction is rolled back and begun again with the
level, and that adapter asks C<pg_ping> before later writes instead.

=back

=head1 SEE ALSO

L<Selecto>, L<Selecto::SQL>, L<Selecto::Adapter>, L<DBD::Pg>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
