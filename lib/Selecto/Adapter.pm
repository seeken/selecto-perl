package Selecto::Adapter;

use Selecto::DieScope ();
use Mojo::Base -base, -signatures;
use Scalar::Util   qw(blessed);
use Selecto::Error ();

our $CONTRACT_VERSION = 1;

# Write execution: Selecto::Engine calls execute_write, execute_batch, and
# execute_graph with a second argument, a Selecto::Write::Authorization for the
# exact governed object. Adapters that execute writes must pass both to
# Selecto::Write::Authorization->require_for before running anything, so a raw
# command cannot skip domain governance. preview_write compiles only.
our @REQUIRED_METHODS = qw(
  name dialect compile execute_query preview_write execute_write execute_batch
);

has 'dbh';

# Discard is permanent for this handle, even if the driver's disconnect fails.
# Keep the raw dbh accessor available for deliberate host rollback/cleanup.
sub _quarantine_handle ($dbh) {
    $dbh->{private_selecto_quarantined} = 1 if defined blessed($dbh);
    return;
}

sub _assert_handle_usable ($dbh) {
    Selecto::Error->throw(
        'transaction_state_unsafe',
        'database handle was quarantined after uncertain cleanup; replace it',
        { reason => 'connection_quarantined' }
    ) if defined blessed($dbh) && $dbh->{private_selecto_quarantined};
    return;
}

sub _assert_connection_usable ($self) {
    _assert_handle_usable( $self->dbh );
    return;
}

sub new ( $class, @args ) {
    return Selecto::DieScope::selecto( \&new,
        [ ref($class) && exists( $class->{dbh} ) ? $class->{dbh} : () ],
        $class, @args )
      if $SIG{__DIE__};
    my $self = $class->SUPER::new(@args);
    Selecto::Error->throw( 'invalid_adapter',
        'database adapter requires a DBI-compatible handle' )
      if $self->requires_dbh && !blessed( $self->dbh );
    return $self->assert_contract;
}

sub requires_dbh ($self_or_class) { return 1; }

sub contract_version ($self_or_class) { return $CONTRACT_VERSION; }
sub required_methods ($self)          { return [@REQUIRED_METHODS]; }

sub assert_contract ($self) {
    return Selecto::DieScope::selecto( \&assert_contract,
        [ ref($self) && exists( $self->{dbh} ) ? $self->{dbh} : () ], $self )
      if $SIG{__DIE__};
    my $class = ref($self);
    for my $method (@REQUIRED_METHODS) {
        my $implementation = $class->can($method);
        my $abstract       = __PACKAGE__->can($method);
        Selecto::Error->throw( 'invalid_adapter',
            "$class must implement adapter method $method" )
          unless $implementation && $implementation != $abstract;
    }
    return $self;
}

sub feature_inventory  ($self) { return []; }
sub write_capabilities ($self) { return {}; }

sub edit_transaction_identity ($self) {
    return Selecto::DieScope::selecto( \&edit_transaction_identity,
        [ ref($self) && exists( $self->{dbh} ) ? $self->{dbh} : () ], $self )
      if $SIG{__DIE__};
    Selecto::Error->throw( 'write_capability_missing',
        'adapter does not support transaction-scoped editable rows' );
}
sub supports                   ( $self, $feature ) { return 0; }
sub text_search_rank_direction ($self)             { return 'desc'; }
sub prefers_additive_rollup    ($self)             { return 1; }

sub capability ( $self, $feature ) {
    return { supported => $self->supports($feature) ? 1 : 0 };
}

sub normalize_execution_result ( $self, $result ) {
    return {
        status  => 'ok',
        columns => [ map { "$_" } @{ $result->{columns} // [] } ],
        rows    => [ map { [@$_] } @{ $result->{rows}   // [] } ],
    };
}

# A trusted adapter may opt into a supported native parameter representation.
# The default contract remains scalar-only, with all ordinary budget checks.
sub admit_parameters ( $self, $budget, $parameters, %options ) {
    return Selecto::DieScope::selecto( \&admit_parameters,
        [ ref($self) && exists( $self->{dbh} ) ? $self->{dbh} : () ],
        $self, $budget, $parameters, %options )
      if $SIG{__DIE__};
    return $budget->consume_parameters( $parameters, %options );
}

# Driver SQLSTATEs with a stable category, as in the Elixir library's
# Selecto.Error. Any other SQLSTATE is reported with category database_error.
our %SQLSTATE_CATEGORIES = (
    '23505' => 'unique_violation',
    '23503' => 'foreign_key_violation',
    '23502' => 'not_null_violation',
    '23514' => 'check_violation',
    '57014' => 'query_canceled',
    '25006' => 'read_only_transaction',
    '40001' => 'serialization_failure',
    '40P01' => 'deadlock_detected',
);

# A driver failure becomes query_error. The driver's SQLSTATE, when it has a
# specific one, is kept in details.sqlstate with a category, so a host can
# tell a lock timeout (55P03), deadlock (40P01) or serialization failure
# (40001) apart and decide whether to retry. Callers must normalize before
# anything else runs on the handle (rollback, finish), which clears it.
sub normalize_error ( $self, $error ) {
    return Selecto::DieScope::selecto( \&normalize_error,
        [ ref($self) && exists( $self->{dbh} ) ? $self->{dbh} : () ],
        $self, $error )
      if $SIG{__DIE__};

    # External adapters can raise blessed driver failures too. Only native
    # Selecto errors pass through this default boundary; concrete DBI adapters
    # separately preserve blessed host exceptions before invoking it.
    return $error if blessed($error) && $error->isa('Selecto::Error');
    my $cause   = blessed($error) ? ref($error) : 'database_error';
    my %details = ( cause => $cause );
    if ( defined( my $sqlstate = $self->driver_sqlstate ) ) {
        $details{sqlstate} = $sqlstate;
        $details{category} = $SQLSTATE_CATEGORIES{$sqlstate}
          // 'database_error';
    }
    return Selecto::Error->new(
        code    => 'query_error',
        message => 'Execution failed',
        details => \%details,
    );
}

# The handle's current SQLSTATE, or undef when it reports none or only a
# generic one (00000 success, DBI's S1000 and HY000 general errors).
sub driver_sqlstate ($self) {
    return Selecto::DieScope::selecto( \&driver_sqlstate,
        [ ref($self) && exists( $self->{dbh} ) ? $self->{dbh} : () ], $self )
      if $SIG{__DIE__};
    return undef unless exists $self->{dbh};
    my $dbh = $self->{dbh};
    return undef unless blessed($dbh) && $dbh->can('state');
    my $state = eval { $dbh->state } // '';
    return undef unless "$state" =~ /\A[0-9A-Z]{5}\z/;
    return undef
      if "$state" eq '00000' || "$state" eq 'S1000' || "$state" eq 'HY000';
    return "$state";
}

sub name ($self) {
    Selecto::Error->throw( 'invalid_adapter', 'adapter must implement name' );
}

sub dialect ($self) {
    Selecto::Error->throw( 'invalid_adapter',
        'adapter must implement dialect' );
}

sub compile ( $self, @args ) {
    Selecto::Error->throw( 'invalid_adapter',
        'adapter must implement compile' );
}

sub execute_query ( $self, @args ) {
    Selecto::Error->throw( 'invalid_adapter',
        'adapter must implement execute_query' );
}

sub preview_write ( $self, @args ) {
    Selecto::Error->throw( 'invalid_adapter',
        'adapter must implement preview_write' );
}

sub execute_write ( $self, @args ) {
    Selecto::Error->throw( 'invalid_adapter',
        'adapter must implement execute_write' );
}

sub execute_batch ( $self, @args ) {
    Selecto::Error->throw( 'invalid_adapter',
        'adapter must implement execute_batch' );
}

sub execute_graph ( $self, @args ) {
    Selecto::Error->throw( 'write_capability_missing',
        'adapter does not support write graphs' );
}

1;

__END__

=head1 NAME

Selecto::Adapter - the database adapter contract

=head1 SYNOPSIS

  # Using an adapter
  my $adapter = Selecto->adapter(postgresql => (dbh => $dbh));
  $adapter->name;                     # 'postgresql'
  $adapter->supports('rollup');       # 1
  $adapter->write_capabilities;       # {insert => 1, upsert => 1, returning => 1, ...}

  # Writing one: most SQL databases should subclass Selecto::SQL.
  package MyApp::Selecto::FutureDB;
  use Mojo::Base 'Selecto::SQL';
  use Selecto::Adapter::Registry ();

  sub name        { 'futuredb' }
  sub dialect     { __PACKAGE__ }
  sub placeholder { '?' }
  sub supports    { my ($self, $feature) = @_; $feature eq 'transactions' }

  Selecto::Adapter::Registry->default->register(
      futuredb => __PACKAGE__, contract_version => 1);

  1;

  # In the application:
  use MyApp::Selecto::FutureDB;
  my $adapter = Selecto->adapter(futuredb => (dbh => $dbh));

=head1 DESCRIPTION

An adapter turns a domain and a query into a L<Selecto::Statement>, executes
statements and governed writes over a DBI handle, and reports which features
it supports. Dialect SQL and result normalization live entirely inside the
adapter. L<Selecto::Engine> accepts any object that inherits
C<Selecto::Adapter> and implements the required methods.

The bundled adapters inherit L<Selecto::SQL>, which implements compilation,
execution, streaming and transactions for SQL databases; a new SQL adapter
usually only needs its identity, placeholder style, identifier quoting,
capability list and value decoding.

C<admit_parameters($budget, $parameters, %options)> is an optional trusted
adapter hook, inherited by every adapter. Its default applies scalar-only
parameter admission through the supplied operation budget. An adapter that
supports native flat array binds may explicitly select
C<allow_flat_array_parameters> on that budget; bind-slot, element and byte
limits still apply. The hook preserves the original parameter representation.
It adds no required method or contract-version change.

Adapters are registered by a stable lowercase name in a
L<Selecto::Adapter::Registry>. An independently distributed adapter can
register itself when its module is loaded, as in the synopsis.

=head1 THE CONTRACT

C<$Selecto::Adapter::CONTRACT_VERSION> is currently 1. An adapter must
implement:

=over 4

=item C<name>

The stable lowercase registry name.

=item C<dialect>

An identifier for the SQL dialect, usually the class name.

=item C<compile($domain, $query)>

Returns a L<Selecto::Statement>. The root relation always comes from the
domain; queries never name a table.

=item C<execute_query($statement, %options)>

Returns C<< {columns => [...], rows => [[...], ...]} >>. Engines pass
C<< canonical_values => 1 >> when the caller asks for canonical values and
C<< export_scalars => 1 >> for export scalars; an adapter that always
returns canonical values may ignore the first.

=item C<preview_write($command)>

Returns C<< {sql => ..., params => [...]} >> without executing.

=item C<execute_write($command, $authorization)>, C<execute_batch($batch, $authorization)>

Execute governed writes. Implementations must pass both arguments to
C<< Selecto::Write::Authorization->require_for >> before running anything,
so that a command that did not come through an engine is refused.

=back

Optional: C<execute_graph> (defaults to C<write_capability_missing>),
C<stream_query($statement, %options)> returning a L<Selecto::Stream>, and
C<projection_sum_statement>.

=head1 METHODS

=head2 new

  my $adapter = MyAdapter->new(dbh => $dbh, %attributes);

Requires a blessed C<dbh> unless the class overrides C<requires_dbh> to
return false (document-database adapters may accept an injected native
client instead). Calls C<assert_contract>.

=head2 dbh

The DBI handle.

=head2 supports

  $adapter->supports($feature);

True when the adapter can compile a feature. Feature names include
C<transactions>, C<stream>, C<cte>, C<recursive_cte>, C<window_functions>,
C<set_operations>, C<rollup>, C<cube>, C<grouping_sets>, C<lateral_join>, C<json_rowset>,
C<array_rowset>, C<array_predicates>, C<json_contains>, C<text_search>,
C<value_expressions>, C<json_text>, C<json_exists>, C<date_trunc>,
C<statistical_aggregates>, C<quantified_comparison>, C<set_operations_all>,
C<row_locks>, C<returning> and C<projection_sum>. The base class supports nothing.

=head2 capability

Returns C<< {supported => 0|1} >> for a feature.

=head2 prefers_additive_rollup

Returns true (the default) when SPA rollups whose aggregates are all additive
(C<count>, C<sum>, C<min>, C<max>, C<true_count>, C<false_count>) should run a
single plain C<GROUP BY> query and compute subtotal prefixes and the grand
total in memory rather than emitting native C<GROUP BY ROLLUP(...)>. Adapters
whose grouping sets run as fast as plain grouping (such as L<Selecto::DuckDB>)
may override this to return false and keep native C<GROUP BY ROLLUP>.
Requests containing non-additive aggregates (C<avg>, C<count_distinct>,
C<true_percentage>) still use native C<GROUP BY ROLLUP> whenever supported.

=head2 write_capabilities

A hash with numeric C<protocol_version =E<gt> 1> and explicit Boolean write
features such as C<insert>, C<update>, C<upsert>,
C<delete>, C<transactions>, C<atomic_batch>, C<mutation_expressions>,
C<returning>, C<generated_keys> and C<write_graph>. The default empty report
indicates that the write protocol is unimplemented. Actual execution preflight
refuses missing/incompatible protocols and missing requested semantics.
An optional internal C<_validate_write_intent($write)> hook may return a more
specific typed refusal for unsupported structured intent before report lookup.
It must remain pure; it neither grants capabilities nor prepares or executes SQL.
An optional internal C<_validate_write_domain($writes)> hook refuses unsupported
write declarations during the engine's first write-contract admission, before
trusted fills or revision checks. It receives a defensive copy of the domain's
writes declaration and follows the same pure, refusal-only rule. Reads and
engine construction do not invoke it. Nested graph domains are admitted too.

=head2 feature_inventory

The list of feature names the adapter family knows about (whether or not
supported).

=head2 normalize_error

The default preserves L<Selecto::Error> objects, including unknown codes, with
original identity. Other exceptions become C<query_error> with the message
"Execution failed". Details carry the driver object's class as C<cause>, or
C<database_error> for a string, so driver messages (which may contain connection
details) are not exposed. This also supports external adapters whose drivers
raise blessed exceptions.

Selecto suspends the host's C<__DIE__> hook throughout its database-facing
entry points, including transaction control, streaming, budgets and cleanup.
DBI failures and Selecto's own string failures therefore remain strings until
normalized, regardless of C<RaiseError> or C<ShowErrorStatement>. No host
framework class or driver-message wrapper format is recognized.

Every explicit call back into host code restores the original hook through
L<Selecto::DieScope>. Host string exceptions receive that hook's usual behavior;
blessed host exceptions retain their identity in concrete DBI adapters. Nested
Selecto calls suspend the hook again and restore the same original host hook
on returning to the callback. Library work supplied to a host transaction
handler reenters the Selecto scope when invoked. DBI C<Callbacks> (including
C<ChildCallbacks>), C<HandleError> and C<HandleSetErr> receive the same host
hook restoration. Their original attributes are visible during host callbacks
and restored on exit; host edits and replacements persist. A driver that converts
a callback exception to text cannot preserve the original object's identity.
Entries without a host hook, including nested library calls, perform only a
hook check. DBI callback attributes are inspected only on hooked entry and
wrapped only when populated. Diagnostics must still be captured before cleanup
clears them.

When the handle reports a specific SQLSTATE, the details also carry
C<sqlstate> and a C<category>: C<unique_violation>, C<foreign_key_violation>,
C<not_null_violation>, C<check_violation>, C<query_canceled>,
C<serialization_failure>, C<deadlock_detected>, or C<database_error> for any
other code. A host can retry on C<40001>, C<40P01> or a lock timeout
(C<55P03>) without parsing messages:

  use Scalar::Util qw(blessed);

  my $ok = eval { $engine->execute_write($command); 1 };
  unless ($ok) {
      my $error = $@;
      die $error unless blessed($error) && $error->isa('Selecto::Error');
      my $state = $error->details->{sqlstate} // '';
      die $error unless $state =~ /\A(?:40001|40P01|55P03)\z/;
      retry();
  }

Retry only after the failed transaction has been rolled back. An uncertain
COMMIT outcome requires application reconciliation before any replay; see
C<docs/ownership.md>.

Adapters must normalize before running anything else on the handle (a
rollback or C<finish> clears the SQLSTATE). C<driver_sqlstate> returns the
handle's current one, ignoring C<00000> and the generic C<S1000> and C<HY000>.

=head2 normalize_execution_result

Normalizes an execution result into C<< {status => 'ok', columns, rows} >>.

=head2 contract_version, required_methods, assert_contract, requires_dbh

Contract introspection. C<assert_contract> throws C<invalid_adapter> when a
required method is missing.

=head1 DOCUMENT DATABASES

Document databases use L<Selecto::Document::Engine> with an approved
L<Selecto::Document::ShapeRelease> rather than L<Selecto::Engine>. Their
adapters still inherit C<Selecto::Adapter> but are distributed separately.

=head1 SEE ALSO

L<Selecto>, L<Selecto::SQL>, L<Selecto::Adapter::Registry>,
L<Selecto::Statement>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
