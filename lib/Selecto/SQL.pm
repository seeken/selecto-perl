package Selecto::SQL;

use Selecto::TenantLimits ();
use Selecto::DieScope     ();
use Mojo::Base 'Selecto::Adapter';
use JSON::PP                      ();
use Cpanel::JSON::XS              ();
use B                             ();
use Digest::SHA                   qw(sha1_hex);
use Hash::Util::FieldHash         qw(fieldhash);
use Scalar::Util                  qw(blessed refaddr);
use Sub::Util                     ();
use Time::HiRes                   qw(sleep);
use Selecto::Error                ();
use Selecto::ReadScope            ();
use Selecto::Telemetry            ();
use Selecto::Expression           ();
use Selecto::Domain::V3::Derived  ();
use Selecto::Identifier           ();
use Selecto::PathAliases          ();
use Selecto::InsertAdmission      ();
use Selecto::OperationBudget      ();
use Selecto::QueryBinding         ();
use Selecto::QueryEnforcement     ();
use Selecto::ConfiguredDomain     ();
use Selecto::SQL::Keywords        ();
use Selecto::Statement            ();
use Selecto::Stream               ();
use Selecto::Write                ();
use Selecto::Write::ParentTenant  ();
use Selecto::Write::Expression    ();
use Selecto::Write::Authorization ();
use Selecto::Write::Capabilities  ();
use Selecto::Write::Policy        ();

our @FEATURE_INVENTORY = qw(
  cte recursive_cte window_functions set_operations transactions returning rollup cube grouping_sets stream
  schema_introspection text_search json_rowset lateral_join
);
our %WRITE_CAPABILITIES = map { $_ => 1 } qw(
  insert update upsert delete transactions atomic_batch mutation_expressions
);

my %STATISTICAL =
  map { $_ => 1 } qw(stddev_samp stddev_pop var_samp var_pop);

has compile_cache      => 1;
has compile_cache_size => 256;

has 'default_timezone';
has 'today';

has transaction_mode => 'managed';
has 'transaction_handler';
has 'query_budget_progress_handler';

# Mojo::Base copies every constructor argument into the object. Keys with the
# _selecto_ prefix are the adapter's private per-call state (a verified
# session, the compiling engine, the admitted query, a server version cache),
# so a caller can never preset them.
sub new {
    return Selecto::DieScope::selecto( \&new,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $class, @args ) = @_;
    my %args = @args == 1 && ref( $args[0] ) eq 'HASH' ? %{ $args[0] } : @args;
    delete @args{ grep { /\A_selecto_/ } keys %args };
    my $self = $class->SUPER::new(%args);
    require Selecto::DBContext;
    Selecto::DBContext->configure($self);
    return $self;
}

# Dynamically scoped request context; SQL state is always transaction-local.
sub with_db_context {
    return Selecto::DieScope::selecto( \&with_db_context,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $context, $work ) = @_;
    Selecto::Error->throw( 'invalid_db_context',
        'with_db_context needs a callback' )
      unless ref($work) eq 'CODE';
    my $checked = Selecto::DBContext->validate( $self, $context );
    local $self->{_selecto_db_context} = $checked;
    return Selecto::DieScope::host($work);
}

sub _execution_db_context {
    my ($self) = @_;
    my $context =
      Selecto::DBContext->validate( $self, $self->{_selecto_db_context} );
    Selecto::DBContext->bind_tenant( $self, $context,
        $self->{_selecto_db_tenant} );
    return $context;
}

sub query_budget_supported {
    return Selecto::DieScope::selecto( \&query_budget_supported,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    require Selecto::QueryBudget;
    return Selecto::QueryBudget->supported( $_[0] );
}

sub begin_query_budget {
    return Selecto::DieScope::selecto( \&begin_query_budget,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, %options ) = @_;
    require Selecto::QueryBudget;
    return Selecto::QueryBudget->begin( $self, %options );
}

sub feature_inventory { return [@FEATURE_INVENTORY]; }

sub write_capabilities {
    return { protocol_version => 1, %WRITE_CAPABILITIES };
}

# Anonymous DBI parameters are separate occurrences, even when their values
# happen to be equal. Dialects with reusable numbered parameters opt in.
sub _reuses_parameter_identity { return 0; }

# $sql in the order of its bytes, whatever the collation of the column, and the
# text of a value that this gave.
sub _spelling_sql { return $_[1]; }
sub _spelled_sql  { return $_[1]; }

sub quote_identifier {
    my ( $self, $identifier ) = @_;
    my $quoted = defined($identifier) ? "$identifier" : '';
    $quoted =~ s/"/""/g;
    return qq{"$quoted"};
}

# A name in generated SQL. Quoted here, as by quote_identifier; the bundled
# dialects install a _sql_name from _name_speller instead.
sub _sql_name { return $_[0]->quote_identifier( $_[1] ); }

# _name_speller($quote, $bare) returns a _sql_name for a bundled dialect whose
# quote_identifier is $quote. With $bare (the PostgreSQL, DuckDB and SQLite
# dialects) a plain name is written bare: lowercase ASCII letters, digits and
# underscores, not starting with a digit and no keyword of any of the three,
# which reads the same bare as quoted. Every other name is spelled by $quote.
#
# Each dialect keeps one bounded memo of the spellings it has decided, so a
# repeated name costs a method lookup and a hash lookup. The memo serves only
# an adapter whose quote_identifier is still $quote, checked on every call:
# an adapter that quotes its own way, whenever and however that came about,
# is asked for every name. References are spelled by $quote each time, and
# only ASCII names are remembered, since a hash key does not keep the utf8
# flag that tells a byte name from a character name.
sub _name_speller {
    my ( $quote, $bare ) = @_;
    my %spelling;    # name => its spelling
    my $spell = sub {
        my ( $self, $name ) = @_;
        return $quote->( $self, $name ) unless defined $name;
        my $spelled =
             $bare
          && $name =~ /\A[a-z_][a-z0-9_]*\z/
          && !$Selecto::SQL::Keywords::WORDS{$name}
          ? $name
          : $quote->( $self, $name );

        # Bounded: hosts may choose aliases without limit.
        $spelling{$name} = $spelled
          if $name !~ /[^\x00-\x7F]/ && keys(%spelling) < 4096;
        return $spelled;
    };
    my $dialect = caller();
    return Sub::Util::set_subname(
        $dialect . '::_sql_name',
        sub {
            return $_[0]->quote_identifier( $_[1] )
              unless ( UNIVERSAL::can( $_[0], 'quote_identifier' ) // 0 ) ==
              $quote;
            return $quote->(@_) if ref $_[1];
            return $spelling{ $_[1] // '' } // $spell->(@_);
        }
    );
}

# A read owns this snapshot; callers with multiple compilations carry it in
# _selecto_read_clock. Sampling uses the same guarded connection as the read,
# so PostgreSQL db_context is established before observing session settings.
sub read_clock {
    my ( $self, %options ) = @_;
    $self->_note_read_clock;
    require Selecto::AsOf;
    require DateTime::TimeZone;
    return {
        timezone => $options{timezone} // $options{default_timezone}
          // $self->default_timezone // 'UTC',
        today => '2000-01-01'
      }
      if $self->{_selecto_clock_preflight};
    my $zone = $options{timezone} // $options{default_timezone}
      // $self->default_timezone;
    my $today  = $options{today} // $self->today;
    my $active = $self->{_selecto_read_clock};
    return {%$active}
      if ref($active) eq 'HASH'
      && defined( $active->{today} )
      && ( !defined($zone) || $zone eq $active->{timezone} )
      && ( !defined($today)
        || Selecto::AsOf->date( $today, $active->{timezone} ) eq
        $active->{today} );

    if ( defined $zone ) {
        Selecto::Error->throw( 'invalid_query',
            'timezone must be a valid IANA timezone name' )
          if ref($zone) || !DateTime::TimeZone->is_valid_name($zone);
    }
    else {
        my $iana = ( $options{timezones} // $self->read_timezones ) eq 'iana';
        $zone = 'UTC';
        if ($iana) {
            my $sql    = $self->_read_clock_sql($iana);
            my $sample = sub {
                my @row;
                my $ok = eval {
                    @row = $self->_sample_read_clock($sql);
                    die _dbi_error( $self->dbh, 'read clock sampling failed' )
                      unless @row && defined( $row[-1] );
                    1;
                };
                die $self->normalize_error($@) unless $ok;
                my $date = pop @row;
                Selecto::Error->throw( 'query_error',
                    'read clock returned an invalid date' )
                  unless Selecto::DateShortcut->valid_date($date);
                $today //= $date;
                $zone = $row[0]
                  if $iana
                  && defined( $row[0] )
                  && DateTime::TimeZone->is_valid_name( $row[0] );
                return;
            };
            if ( $self->can('_guarded_read') ) {
                $self->_guarded_read(
                    Selecto::Statement->new(
                        sql          => $sql,
                        params       => [],
                        columns      => [],
                        adapter_name => $self->name
                    ),
                    $sample
                );
            }
            else {
                $self->_assert_connection_usable;
                $self->_execution_db_context;
                $sample->();
            }
        }
    }
    $today = Selecto::AsOf->date( $today // Selecto::AsOf->_now, $zone );
    return { timezone => $zone, today => $today };
}

sub _read_clock_sql {
    return $_[1]
      ? q{SELECT current_setting('TimeZone'), CURRENT_DATE}
      : 'SELECT CURRENT_DATE';
}

sub _sample_read_clock { return $_[0]->dbh->selectrow_array( $_[1] ); }

sub read_timezones { return 'utc'; }

sub resolve_read_query {
    my ( $self, $query ) = @_;
    require Selecto::AsOf;
    $self->_note_read_clock if defined $query->as_of;
    my $clock = $self->{_selecto_read_clock}
      // $self->read_clock( timezone => $query->timezone );

    # An empty clock belongs to a read whose compilation proved it needs none.
    # A later compilation of the same read still samples if it uses one.
    return $query unless defined $clock->{today};
    unless ( defined $query->timezone ) {
        my $zoned = $query->use_timezone( $clock->{timezone} );
        $self->_admit_zoned( $query, $zoned, $clock->{timezone} );
        $query = $zoned;
    }
    return Selecto::AsOf->is_token( $query->as_of )
      ? $query->as_of(
        Selecto::AsOf->resolve(
            $query->as_of, $query->timezone, $clock->{today}
        )
      )
      : $query;
}

sub compile {
    return Selecto::DieScope::selecto( \&compile,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $domain, $query ) = @_;
    $self->_assert_connection_usable;
    local $Selecto::ReadScope::READ   = Selecto::ReadScope::frame($self);
    local $self->{_source_expansions} = $self->{_source_expansions} // {};
    local $self->{_source_budget}     = $self->{_source_budget}
      // Selecto::OperationBudget->new(
        limits => $self->{_selecto_compile_limits},
        code   => 'invalid_query'
      );

    # Every relation the statement names, as its SQL spells it, collected
    # while compiling (see _note_relation and Selecto::Statement relations).
    my $top = ref( $self->{_selecto_relation_sink} ) ne 'HASH';
    local $self->{_selecto_cache_top} = $top;
    local $self->{_selecto_statement_limits} =
      $top ? undef : $self->{_selecto_statement_limits};
    local $self->{_selecto_kept_limits} = $top ? {} : undef;

    # One compilation holds the rows of all that the statement nests, once.
    my $holds = !$self->{_selecto_rows_held};
    local $self->{_selecto_rows_held} = 1;

    # An engine has compared the query's domain with its own already.
    Selecto::QueryBinding->assert_direct_domain( $domain, $query )
      if $top && !$self->{_selecto_compile_engine};

    # An engine has replaced the path aliases of its query.
    $query =
      Selecto::PathAliases->request( $domain, $query,
        $self->{_selecto_compile_limits} )
      if $top && !$self->{_selecto_compile_engine};

    # Expand trusted source callbacks once before clock-dependent query copies.
    $query = $self->_expand_query( $domain, $query ) if $top;

    local $self->{_selecto_read_clock} = $self->{_selecto_read_clock} // {};
    unless ( defined $self->{_selecto_read_clock}{today} ) {

        # Admission before I/O: compile the complete intent without a clock
        # first. A statement that never consulted one is the read's statement;
        # any other is discarded, the clock sampled once and the read rendered.
        unless ( defined( $query->timezone // $self->default_timezone ) ) {
            my $statement =
              $self->_compile_without_clock( $domain, $query, $top );
            if ($statement) {
                $self->_hold_nested_rows( $domain, $query ) if $holds;
                return $statement;
            }
        }
        %{ $self->{_selecto_read_clock} } =
          %{ $self->read_clock( timezone => $query->timezone ) };
    }
    my $statement = $self->_compile_with_clock( $domain, $query, $top );
    $self->_hold_nested_rows( $domain, $query ) if $holds;
    return $statement;
}

# After the compilation, so that a query that is refused for another reason too keeps
# that refusal.
sub _hold_nested_rows {
    my ( $self, $domain, $query ) = @_;
    $query = $self->_expand_query( $domain, $query );
    my $spec = $query->retarget_spec;
    return
         unless @{ $query->set_operations }
      || $query->_nests
      || $spec && Selecto::Expression->quantified_sources( $spec->{context} );
    require Selecto::NestedRows;
    Selecto::NestedRows->hold( $self, $domain, $query );
    return;
}

# Compiles under a placeholder clock and reports what the compiler consulted:
# the statement when it used neither the zone nor today, so it is the same for
# every clock, and nothing when the read needs its real one. Refusals are the
# read's own. Only the bundled compilers are known to read the clock through
# the recording accessors (see _note_read_clock); a subclass, another adapter
# and a host's configured clock always take the real one.
sub _compile_without_clock {
    my ( $self, $domain, $query, $top ) = @_;
    my $provable =
         $top
      && !defined( $self->today )
      && ( ref($self) eq 'Selecto::PostgreSQL'
        || ref($self) eq 'Selecto::DuckDB' );
    my $probe  = {};
    my $budget = $self->{_source_budget};
    my $nested = $self->{_selecto_nested_budget};
    my $trial  = $nested ? $budget : Selecto::OperationBudget->new(
        limits => $self->{_selecto_compile_limits},
        code   => 'invalid_query'
    );
    my %before  = %{ $trial->{counts} };
    my %already = %{ $trial->{expanded} // {} };
    my $statement;
    {
        local $self->{_source_budget} = $trial;
        local $self->{_selecto_read_clock} =
          { timezone => 'UTC', today => '2000-01-01' };
        local $self->{_selecto_clock_probe} = $probe;
        $statement = $self->_compile_with_clock( $domain, $query, $top );
    }
    my $kept = $provable && !$probe->{used};
    if ($nested) {

        # The second compilation is charged for all but the expanded sources.
        $budget->{counts} = {
            map {
                ( $_ => ( $before{$_} // 0 ) +
                      ( $budget->{expanded}{$_} // 0 ) -
                      ( $already{$_} // 0 ) )
            } keys %{ $budget->{counts} }
          }
          unless $kept;
        return $kept ? $statement : ();
    }
    return unless $kept;

    # Charge the read what compiling it again would, without the sources that
    # are already expanded. If that is too much, the second compilation refuses.
    my %counts = %{ $budget->{counts} };
    for my $limit ( keys %{ $trial->{counts} } ) {
        $counts{$limit} +=
          $trial->{counts}{$limit} - ( $trial->{expanded}{$limit} // 0 );
        return
          if $counts{$limit} >
          $budget->limits->get( $limit =~ s/\Atree_bytes://r );
    }
    $budget->{counts} = \%counts;
    return $statement;
}

sub _compile_with_clock {
    my ( $self, $domain, $query, $top ) = @_;
    local $self->{_selecto_admitted_query} = $self->{_selecto_admitted_query};
    $query = $self->resolve_read_query($query) if $top;

    # The outer read owns one clock, including nested reads/set operands.
    local $self->{_selecto_as_of} =
      $top ? $query->as_of : $self->{_selecto_as_of};
    if ( $top && defined $self->{_selecto_as_of} ) {
        require Selecto::AsOf;
        $self->{_selecto_as_of} =
          Selecto::AsOf->resolve( $self->{_selecto_as_of}, $query->timezone );
    }

    local $self->{_selecto_relation_sink} =
      $top ? {} : $self->{_selecto_relation_sink};
    local $self->{_selecto_recursion_sink} =
      $top ? {} : $self->{_selecto_recursion_sink};
    my $statement = $self->_compile_query( $domain, $query );
    if ( $top && blessed($statement) && $statement->isa('Selecto::Statement') )
    {
        $statement->{_selecto_relations} =
          [ sort keys %{ $self->{_selecto_relation_sink} } ];

        # A read that locks rows must run where its locks last: see READS in
        # Selecto::PostgreSQL.
        $statement->{_selecto_row_lock} = 1 if defined $query->row_lock;

 # The depth every recursion in the read declares, when all of them declare one.
        my $recursion = $self->{_selecto_recursion_sink};
        $statement->{_selecto_recursion_depth} = $recursion->{depth}
          if defined( $recursion->{depth} ) && !$recursion->{undeclared};
    }

    # Selecto::Engine::compile admits these parameters itself, with the same
    # limits, code and label, as soon as this returns. A statement compiled
    # without a clock may be discarded instead, and refuses before the sample.
    if (
        !(
            _engine_admitted( $self, $query ) && !$self->{_selecto_clock_probe}
        )
      )
    {
        $self->admit_parameters(
            Selecto::OperationBudget->new(
                limits => $self->{_selecto_compile_limits},
                code   => 'invalid_query'
            ),
            $statement->params,
            label => 'statement parameter'
        );
        $self->{_selecto_params_admitted} = $statement
          if $top && _engine_admitted( $self, $query );
    }
    return $statement;
}

# True for the exact query Selecto::Engine::compile admitted under the same
# limits immediately before calling compile.
sub _engine_admitted {
    my ( $self, $query ) = @_;
    my $admitted = $self->{_selecto_admitted_query};
    return
         ref($admitted)
      && ref($query)
      && refaddr($admitted) == refaddr($query) ? 1 : 0;
}

# The compiler's own copy of an admitted query, with the read's zone set, has
# the same nodes and depth and only the bytes of the zone more. It is admitted
# unless those come close to the limit (see _compile_query); then it is checked
# like any other query. So is a copy made by a subclass, and every copy once host
# code has run, because that code could have changed the query.
sub _admit_zoned {
    my ( $self, $query, $zoned, $zone ) = @_;
    return
      unless _engine_admitted( $self, $query )
      && ref($query) eq 'Selecto::Query';
    my ( $bytes, $host_calls ) = @{ $self->{_selecto_admitted_size} // return };
    $bytes += do { use bytes; length($zone) };
    $self->{_selecto_admitted_query} = $zoned
      if $host_calls == $Selecto::DieScope::HOST_CALLS
      && $bytes + 64 <=
      $self->{_selecto_compile_limits}->get('max_state_bytes');
    return;
}

sub _compile_query {
    my ( $self, $domain, $query ) = @_;
    $domain->_require_held_filters( as_of => defined( $query->as_of ) ? 1 : 0 )
      if blessed($domain) && $domain->can('_require_held_filters');
    require Selecto::QueryPolicy;
    $query = $self->_expand_query( $domain, $query );
    $query = Selecto::QueryPolicy->apply(
        $domain, $query,
        $self->{_selecto_compile_limits},
        capabilities => $self->{_selecto_caller_capabilities} // (
              $domain->can('caller_capabilities')
            ? $domain->caller_capabilities
            : []
        ),
    );
    my $bytes =
      _engine_admitted( $self, $query ) ? 0
      : Selecto::OperationBudget->new(
        limits => $self->{_selecto_compile_limits},
        code   => 'invalid_query'
      )->check_tree(
        $query,
        label           => 'query',
        allowed_classes => [
            qw(Selecto::Query Selecto::Expression Selecto::Domain Selecto::Domain::Association),
            (
                $domain->isa('Selecto::Domain::Publication')
                ? qw(Selecto::Domain::Publication Selecto::Domain::Publication::Association)
                : ()
            )
        ],
        allowed_base_classes => ['Selecto::Query']
      );

    # The name of the zone is part of the query. This close to the limit, its
    # length decides. The longest IANA name has 32 bytes.
    $self->_note_read_clock
      if $bytes + 64 > $self->{_source_budget}->limits->get('max_state_bytes');
    my $operations = $query->set_operations;

    # The second pass of a read takes the limits that the first one collected,
    # and paid for. A statement inside it does not see them here.
    my $kept = $self->{_selecto_kept_limits} // {};
    local $self->{_selecto_kept_limits};
    local $self->{_selecto_statement_limits} =
      $self->{_selecto_statement_limits}
      // ( $kept->{limits} //= $self->_statement_limits( $domain, $query ) );
    Selecto::Error->throw( 'invalid_query',
        'row locks cannot be combined with set operations' )
      if @$operations && defined( $query->row_lock );
    unless (@$operations) {
        require Selecto::CompileCache;
        return (
            $self->{_selecto_instant_selection}
            ? undef
            : Selecto::CompileCache->render( $self, $domain, $query )
        ) // $self->_compile_single( $domain, $query );
    }
    Selecto::Error->throw( 'unsupported_feature',
        'adapter does not support set operations' )
      unless $self->supports('set_operations');
    Selecto::Error->throw( 'unsupported_feature',
        'adapter does not support INTERSECT ALL or EXCEPT ALL' )
      if ( grep { $_->{all} && $_->{operation} ne 'union' } @$operations )
      && !$self->supports('set_operations_all');

    # Operands are siblings: a tenant the host bound to any of them, at any
    # depth, limits them all, whatever their order.
    my @domains = _operand_domains( $domain, $query );
    local $self->{_selecto_enclosing} = $self->{_selecto_enclosing};
    local $self->{_selecto_operands};
    my @beside = $self->_limits_beside( $domain, $query );
    my $root   = $domain;
    if ( @domains > 1 || @{ $beside[0] } ) {
        my $around = $self->{_selecto_enclosing} // [];
        $self->{_selecto_enclosing} =
          [ @$around, grep { Selecto::TenantLimits->limits($_) } @domains ];

        # Where they stand in the list, from and up to.
        $self->{_selecto_operands} =
          [ scalar(@$around), scalar @{ $self->{_selecto_enclosing} } ];

        # Without a tenant of its own the first operand limits nothing. One on
        # a shared table still stands for the engine's tenant.
        undef $root
          if defined( $domain->tenant_field )
          && !defined( $domain->{_read_prefix} )
          && !Selecto::TenantLimits->limits($domain);
        $domain =
          $self->_bounded_source_domain( $root, $domain,
            'the first query of a set operation',
            $beside[0] );
    }
    local $self->{_selecto_beside} = $beside[0];
    local $self->{_selecto_instant_selection} =
      $self->{_selecto_instant_selection}
      // $self->_unlike_selections( $domain, $query );
    my $left    = $self->_compile_single( $domain, $query->_set_base_query );
    my $sql     = $left->sql;
    my @params  = @{ $left->params };
    my $columns = $left->columns;

    # Collection columns decode only when every operand selects them alike.
    my $collections = $left->{_selecto_collections};

    for my $index ( 0 .. $#$operations ) {
        my $operation = $operations->[$index];

        # SQL dialects disagree about compound-query precedence (notably when
        # INTERSECT is mixed with UNION or EXCEPT). Preserve the immutable
        # builder's left-to-right operation order by making each completed
        # compound an explicit derived-table operand before the next edge.
        $sql =
          $self->_derived_operand_sql( $sql,
            '__selecto_set_left_' . ( $index + 1 ) )
          if $index > 0;
        my $operand_domain = $domain;
        my $label          = "$operation->{operation} operand";
        $self->{_selecto_beside} = $beside[ $index + 1 ];
        if ( defined $operation->{domain} ) {
            $self->_validate_operand( @{$operation}{qw(domain query)}, $label );
            $operand_domain =
              $self->_bounded_source_domain( $root, $operation->{domain},
                $label, $beside[ $index + 1 ] );
        }
        elsif ( @{ $beside[ $index + 1 ] } ) {
            $self->_bounded_source_domain( $root, $domain, $label,
                $beside[ $index + 1 ] );
        }
        my $right = $self->compile( $operand_domain, $operation->{query} );
        Selecto::Error->throw( 'invalid_query',
            'set operation operands must select the same number of columns',
        ) unless @{ $right->columns } == @$columns;
        $self->_check_operand_types( $domain, $query, $operand_domain,
            $operation->{query} )
          if defined $operation->{domain};
        undef $collections
          unless _value_key($collections) eq
          _value_key( $right->{_selecto_collections} );
        my $right_sql =
          $self->_shift_placeholders( $right->sql, scalar @params );
        $right_sql =
          $self->_derived_operand_sql( $right_sql,
            '__selecto_set_right_' . ( $index + 1 ) )
          if @{ $operation->{query}->set_operations }
          || $right_sql =~ /\AWITH\b/
          || ( $operand_domain->_contract_view // {} )->{required_order_by};

        # A WITH clause written first names the second operand's tables too,
        # and so could shadow one of them. Keep it to its own operand. Later
        # operands follow a derived table, which keeps it already.
        $sql = $self->_derived_operand_sql( $sql, '__selecto_set_left_1' )
          if $index == 0
          && $sql =~ /\AWITH\b/
          && $self->_cte_names_reach_operand( $domain, $query, $operation );
        if ( !( $operation->{operation} eq 'union' && $operation->{all} ) ) {
            require Selecto::NestedRows;
            my @tenants = Selecto::NestedRows->compared_tenants(
                $self,
                [
                    [ $domain, $query->_set_base_query ],
                    map { [ $_->{domain} // $domain, $_->{query} ] }
                      @{$operations}[ 0 .. $index - 1 ]
                ],
                [ $operand_domain, $operation->{query} ]
            );
            if (@tenants) {
                $sql = $self->_exact_operand_sql( $sql, $columns, 'left',
                    $index + 1, @tenants );
                $right_sql =
                  $self->_exact_operand_sql( $right_sql, $right->columns,
                    'right', $index + 1, @tenants );
            }
        }
        my $keyword =
          uc( $operation->{operation} ) . ( $operation->{all} ? ' ALL' : '' );
        $sql .= " $keyword " . $right_sql;
        push @params, @{ $right->params };
    }

    my $orders = $query->orders;
    if (@$orders) {
        my $selections = $query->selections;
        my %positions;
        for my $index ( 0 .. $#$selections ) {
            $positions{ _expression_key( $selections->[$index] ) } //=
              $index + 1;
            $positions{ $self->_selection_name( $selections->[$index] ) } //=
              $index + 1;
        }
        my @terms = map {
            my $position = $positions{ _expression_key( $_->[0] ) };
            $position //= $positions{ $self->_selection_name( $_->[0] ) };
            Selecto::Error->throw( 'invalid_query',
                'set result ordering must reference a selected output column',
            ) unless defined $position;
            [ $position, uc( $_->[1] ) ];
        } @$orders;
        if ( $self->_null_ordered_terms ) {

            # Positions cannot carry the NULL-placement key; order the
            # compound as a derived table by its output column names.
            my $set = $self->_sql_name('__selecto_set');
            $sql = 'SELECT * FROM (' . $sql . ") AS $set ORDER BY " . join(
                ', ',
                map {
                    $self->_null_ordered_term(
                        "$set." . $self->_sql_name( $columns->[ $_->[0] - 1 ] ),
                        $_->[1]
                    )
                } @terms
            );
        }
        else {
            $sql .=
              ' ORDER BY ' . join( ', ', map { "$_->[0] $_->[1]" } @terms );
        }
    }
    $sql .=
      $self->_compile_pagination( $query->limit_value, $query->offset_value,
        @$orders ? 1 : 0,
      );
    my $statement = Selecto::Statement->new(
        sql          => $sql,
        params       => \@params,
        columns      => $columns,
        adapter_name => $self->name,
    );
    $statement->{_selecto_collections} = $collections if $collections;
    return $statement;
}

# An operand whose columns at @positions compare by their bytes.
sub _exact_operand_sql {
    my ( $self, $sql, $columns, $side, $number, @positions ) = @_;
    my $name    = "__selecto_set_exact_${side}_$number";
    my %exact   = map { ( $_ => 1 ) } @positions;
    my @columns = map {
        my $column = $self->_qualified( $name, $columns->[$_] );
        ( $exact{$_} ? $self->_exact_text_sql($column) : $column ) . ' AS '
          . $self->_sql_name( $columns->[$_] )
    } 0 .. $#$columns;
    return
        'SELECT '
      . join( ', ', @columns )
      . " FROM ($sql) AS "
      . $self->_sql_name($name);
}

# A text that compares by its bytes, whatever the collation of its column is.
sub _exact_text_sql { return $_[1] }

sub _derived_operand_sql {
    my ( $self, $sql, $name ) = @_;
    return 'SELECT * FROM (' . $sql . ') AS ' . $self->_sql_name($name);
}

# Whether a WITH clause in front of a compound could replace a table that its
# second operand reads.
sub _cte_names_reach_operand {
    my ( $self, $domain, $query, $operation ) = @_;
    return 1 if defined $operation->{domain};
    my %named = map { ( lc( $_->{name} ) => 1 ) } @{ $query->ctes },
      @{ $query->values_sources };

    # Both operands are compiled and paid for. Looking again costs the
    # caller's limits nothing.
    local $self->{_source_budget} = Selecto::OperationBudget->new(
        limits => $self->{_source_budget}->limits,
        code   => 'invalid_query'
    );
    return scalar grep { $named{$_} }
      keys %{ $self->_physical_relations( $domain, $operation->{query} ) };
}

# A set operand or quantified subquery is held to the policy of the compiling
# engine wherever it is reached.
sub _validate_operand {
    my ( $self, $domain, $query, $label ) = @_;
    my $engine = $self->{_selecto_compile_engine} or return;
    Selecto::QueryBinding->validate_operand( $engine, $domain, $query, $label );
    return;
}

# The domains a compound query reads: its own and its operands', each once.
sub _operand_domains {
    my ( $domain, $query ) = @_;
    my ( @domains, %seen );
    my @pending = ( [ $domain, $query ] );
    while ( my $entry = shift @pending ) {
        my ( $own, $compound ) = @$entry;
        push @domains, $own unless $seen{ refaddr($own) }++;
        push @pending,
          map { [ $_->{domain} // $own, $_->{query} ] }
          @{ $compound->{set_operations} };
    }
    return @domains;
}

# Databases coerce some unlike columns and refuse others; declared types that
# differ are refused alike on all of them.
sub _check_operand_types {
    my ( $self, $left_domain, $left, $right_domain, $right ) = @_;
    $right = Selecto::QueryPolicy->apply(
        $right_domain,
        $right,
        $self->{_selecto_compile_limits},
        capabilities => $self->{_selecto_caller_capabilities} // (
              $right_domain->can('caller_capabilities')
            ? $right_domain->caller_capabilities
            : []
        ),
    );
    my ( $selected, $operand ) = ( $left->selections, $right->selections );
    $left_domain  = _selection_domain( $left_domain,  $left );
    $right_domain = _selection_domain( $right_domain, $right );
    for my $index ( 0 .. $#$selected ) {
        my $expected =
          $self->_operand_class( $left_domain, $selected->[$index] );
        my $found = $self->_operand_class( $right_domain, $operand->[$index] );
        Selecto::Error->throw(
            'invalid_query',
            'set operation operands must select compatible types',
            { position => $index + 1, types => [ $expected, $found ] }
        ) unless _same_operand_class( $expected, $found );
    }
    return;
}

# The domain a query's selections name their fields in: the target of a
# retargeted one.
sub _selection_domain {
    my ( $domain, $query ) = @_;
    my $spec = $query->retarget_spec or return $domain;
    require Selecto::Retarget;
    return Selecto::Retarget->relation_domain( $domain,
        Selecto::Retarget->target( $domain, $spec->{path} ) );
}

# What an expression's declared type compares and combines with, or undef when
# no declaration says (the database then decides). An instant is a point in
# time (utc_datetime, epoch_datetime); a naive timestamp has no zone.
sub _operand_class {
    my ( $self, $domain, $expression ) = @_;
    my ( $kind, $arguments ) = ( $expression->kind, $expression->arguments );
    if ( $kind eq 'field' ) {
        my $resolved = eval { $domain->resolve( $arguments->[0] ) };
        return $resolved ? _type_class( $resolved->{type} ) : undef;
    }
    if ( $kind eq 'value' ) {
        require Selecto::ValueExpression;
        my $category = Selecto::ValueExpression->infer( $arguments->[0],
            resolve =>
              sub { return $self->_value_field_type( $domain, $_[0] ); } );
        return $category eq 'datetime' ? 'timestamp' : _type_class($category);
    }
    return $self->_operand_class( $domain, $arguments->[0] )
      if $kind eq 'min' || $kind eq 'max';
    if ( $kind eq 'date_trunc' ) {
        my $class = $self->_operand_class( $domain, $arguments->[0] ) // '';
        return $class eq 'instant' ? 'instant' : 'naive';
    }
    return 'instant' if $kind eq 'epoch_datetime';
    return 'string'  if $kind eq 'trim' || $kind eq 'group_spelling';
    return 'number'
      if $kind =~
/\A(?:count(?:_field|_distinct|_bucket)?|sum|sum_zero|avg|(?:stddev|var)_(?:samp|pop)|true_count|false_count|true_percentage|ratio_of_sums)\z/;
    return;
}

sub _type_class {
    my ($type) = @_;
    my $name = ref($type) || !defined($type) ? '' : lc("$type");
    return 'uuid' if $name eq 'uuid';
    return 'instant'
      if $name =~ /\A(?:utc_datetime|epoch_datetime|timestamptz)\z/;
    require Selecto::ValueExpression;
    my $category = Selecto::ValueExpression->category($name);
    return
        $category eq 'integer' || $category eq 'decimal' ? 'number'
      : $category eq 'datetime'                          ? 'naive'
      : $category eq 'other'                             ? undef
      :                                                    $category;
}

# A value expression's timestamp may be either kind.
sub _same_operand_class {
    my ( $left, $right ) = @_;
    return 1 if !defined($left) || !defined($right) || $left eq $right;
    return 1
      if $left eq 'timestamp'  && $right =~ /\A(?:instant|naive)\z/
      || $right eq 'timestamp' && $left  =~ /\A(?:instant|naive)\z/;
    return 0;
}

# An exists, a related collection or an association aggregate reads its relations
# inside an expression. Which of them are VALUES or derived tables is known once
# it is compiled, so a WITH clause that lacks one is written in a second pass.
sub _compile_single {
    my ( $self, $domain, $query, %options ) = @_;
    local $self->{_selecto_named_sources} = {};
    my $statement = $self->_compile_select( $domain, $query, %options );
    my $named     = $self->{_selecto_named_sources};
    my @read      = sort grep { $named->{$_} } keys %$named;
    return $statement unless @read;
    return $self->_compile_select( $domain, $query, %options,
        sources_read => \@read );
}

sub _compile_select {
    my ( $self, $domain, $query, %options ) = @_;
    my $sources_read = delete( $options{sources_read} ) // [];

    # Set for the subquery an instant is compared with, and by position for a
    # joined query; not for its own sources and subqueries.
    my $instants = delete( $options{instants} )
      // $self->{_selecto_instant_selection};
    local $self->{_selecto_instant_selection};
    return $self->_compile_retargeted( $domain, $query, %options,
        $instants ? ( instants => $instants ) : () )
      if defined $query->retarget_spec;
    $query = $self->_expand_query( $domain, $query );
    if ( $query->grouping_mode ne 'plain' && $self->_emulates_rollup ) {
        $self->_require_grouping_mode($query);
        return $self->_compile_rollup( $domain, $query, %options );
    }
    local $self->{_root_alias}  = $options{root_alias} // 's0';
    local $self->{_tenant_root} = $domain;
    local $self->{_selecto_tenant_anchor};
    local $self->{_selecto_tenant_owners} =
      { $self->{_root_alias} => $options{tenant_owner}
          // _root_tenant_owner( $domain, $self->{_root_alias} ) };
    local $self->{_selecto_held_columns} =
      [ Selecto::TenantLimits->held_columns( $domain, $self->_engine_tenant ) ];
    local $self->{_selecto_enclosing} =
      [ @{ $self->{_selecto_enclosing} // [] }, $domain ];
    $self->_assert_public_field( $domain->tenant_field );
    local $self->{_selecto_beside} = $self->{_selecto_statement_limits};
    local $self->{_timezone}       = $query->timezone
      // $self->{_selecto_read_clock}{timezone};
    local $self->{_read_prefix} = $domain->{_read_prefix};
    my $selections = $query->selections;
    Selecto::Error->throw( 'invalid_query',
        'query must select at least one expression' )
      unless @$selections;
    my $physical = $self->_physical_relations( $domain, $query );
    my %cte_names;

    for my $spec ( @{ $query->ctes }, @{ $query->values_sources } ) {
        Selecto::Error->throw( 'invalid_query',
            'CTE source cannot shadow a domain physical relation' )
          if $physical->{ lc $spec->{name} };
        Selecto::Error->throw( 'invalid_query', 'duplicate CTE source' )
          if $cte_names{ lc $spec->{name} }++;
    }
    my $sources = $self->_query_sources( $domain, $query );
    local $self->{_query_sources} = $sources;
    require Selecto::Domain::V3::QueryGuard;
    Selecto::Domain::V3::QueryGuard->enforce(
        $domain, $query, $sources,
        $self->{_selecto_caller_capabilities} // (
              $domain->can('caller_capabilities')
            ? $domain->caller_capabilities
            : []
        )
    );
    my ( $with_sql, $cte_params ) =
      $self->_compile_cte_prefix( $query, $domain );
    my @params = @$cte_params;
    my @joins;
    my $predicate =
      Selecto::QueryEnforcement::combine( $domain->required_predicate,
        $query->predicate );

    # The top-level eq/IN conjuncts of the host-trusted required predicate
    # decide tenant or scope identity even without a declared tenant_field.
    my @host_trees =
      $self->_exact_identity_compare
      ? (
        grep { defined } $domain->required_predicate,
        @{ $self->{_selecto_trusted_predicates}    // [] },
        @{ $domain->{_selecto_authored_predicates} // [] }
      )
      : ();
    local $self->{_selecto_host_conjuncts} =
      $self->_exact_identity_compare
      ? { map { ( refaddr($_) => 1 ) } _comparison_nodes(@host_trees) }
      : undef;

    # Every node of those trees: a computed field they reference compiles its
    # own comparisons as host identity too.
    local $self->{_selecto_host_nodes} =
      $self->_exact_identity_compare
      ? { map { ( refaddr($_) => 1 ) } _expression_nodes(@host_trees) }
      : undef;
    my @association_paths =
      $self->_referenced_associations( $query, $predicate, $domain );
    my ( $join_aliases, $through_aliases ) =
      _association_alias_maps(@association_paths);
    $self->_authored_join_aliases( $domain, $join_aliases, $through_aliases,
        @association_paths );
    local $self->{_join_aliases}    = $join_aliases;
    local $self->{_through_aliases} = $through_aliases;
    $self->_validate_query_aliases( $sources, @association_paths );
    $with_sql =
      $self->_append_values_ctes( $with_sql, \@params, $domain, $sources,
        $physical, \%cte_names, @association_paths, @$sources_read, );
    $with_sql =
      Selecto::Domain::V3::Derived->append_derived_ctes( $self, $with_sql,
        \@params, $domain, \@association_paths, $sources_read );
    $self->{_selecto_named_sources}{$_} = 0
      for @$sources_read,
      grep { !Selecto::Domain::V3::Derived->one_row( $self, $domain, $_ ) }
      @association_paths;
    my @columns = map { $self->_selection_name($_) } @$selections;
    my ( %column_counts, %explicit_aliases );

    for my $index ( 0 .. $#$selections ) {
        $column_counts{ $columns[$index] }++;
        $explicit_aliases{ $columns[$index] } = 1
          if defined $selections->[$index]->alias_name;
    }

    # Repeated unaliased selections are ordered native output, not a mutation
    # to deduplicate. Explicit aliases must still identify one result column.
    my @duplicate_columns =
      sort grep { $column_counts{$_} > 1 && $explicit_aliases{$_} }
      keys %column_counts;
    Selecto::Error->throw(
        'invalid_query',
'query selections produce duplicate result column names; provide explicit aliases',
        { columns => \@duplicate_columns },
    ) if @duplicate_columns;

    my $groups = $query->groups;
    local $self->{_selecto_window_groups} =
      { map { _expression_key($_) => 1 } @$groups };
    local $self->{_field_types}              = {};
    local $self->{_group_expression_sql}     = {};
    local $self->{_group_expression_kinds}   = {};
    local $self->{_group_expression_params}  = \@params;
    local $self->{_group_expression_digests} = {};

    if ( $self->_reuses_parameter_identity ) {

        # Compile governed group expressions before their consumers. This also
        # handles GROUPING before its dimension, unselected sort keys, and a
        # selected expression that contains a grouped expression.
        for my $group (@$groups) {
            local $self->{_suppress_field_timezone} =
              $self->{_suppress_field_timezone}
              || ( $self->{_selecto_driver_values}
                && _plain_instant_field( $domain, $group ) );
            my $group_sql =
              $self->_compile_expression( $domain, $group, \@params );
            $self->{_group_expression_sql}
              { $self->_group_expression_key( $domain, $group ) } = $group_sql;
            $self->{_group_expression_kinds}{ $group->kind } = 1;
        }
    }
    local $self->{_selecto_grouped} = @$groups ? 1 : undef;
    my %compiled_selections;
    my %selection_positions;
    my $selection_position = 0;
    my @projection;
    my @collections;
    my @selection_sql = map {
        $selection_position++;

        # A selected related collection records how its JSON cell decodes
        # (see Selecto::CollectionValues).
        my $collection;
        my $expression_sql = do {
            local $self->{_selecto_collection_out} = \$collection;

            # Typed consumers can request a plain instant's driver type and
            # precision. Calendar formats still localize explicitly.
            local $self->{_suppress_field_timezone} =
              $self->{_suppress_field_timezone}
              || ( $self->{_selecto_driver_values}
                && _plain_instant_field( $domain, $_ ) );
            (
                ref($instants) ? $instants->[ $selection_position - 1 ]
                  && defined $self->_temporal_form( $domain, $_ )
                : $instants
            ) ? $self->_compile_instant_sql( $domain, $_, \@params )
              : $self->_compile_selection_expression( $domain, $_, \@params,
                \%compiled_selections, \%options, );
        };
        push @collections, [ $selection_position - 1, $collection ]
          if defined($collection)
          && ( $_->kind eq 'related_collection' || $_->kind eq 'related_rows' );
        $compiled_selections{ _expression_key($_) } //= $expression_sql;
        $selection_positions{ _expression_key($_) } //= $selection_position;
        my $needs_result_alias =
             defined( $_->alias_name )
          || ( $_->kind eq 'field' && $_->arguments->[0] =~ /\./ )
          || ( $_->kind eq 'field'
            && $domain->resolve( $_->arguments->[0] )->{type} =~
            /\A(?:utc_datetime|epoch_datetime)\z/
            && defined( $self->_read_timezone ) )
          || (
            $_->kind eq 'field'
            && ref(
                $domain->_field_metadata_view( $_->arguments->[0] )->{computed}
            ) eq 'HASH'
          );
        my $item =
            $needs_result_alias
          ? $expression_sql . ' AS '
          . $self->_sql_name( $columns[ $selection_position - 1 ] )
          : $expression_sql;
        push @projection,
          [
            length($expression_sql), length($item),
            $self->_canonical_kind( $domain, $_ )
          ];
        $item
    } @$selections;

    # A count is refused where a related collection of its rows would be.
    $self->_compile_expression( $domain, $_, [] )
      for grep { _collects($_) } @{ $query->_joined };

    # Bind the caller's scopes before a preserving join. An explicit required
    # filter still applies to every result, including a target with no source.
    my $root_sql = $self->_note_relation(
        $self->_relation_sql( $domain->{_read_prefix}, $domain->table ) );
    my @preserved = grep {
        my $edge = $domain->resolve_association($_)->{association};
        !$edge->target_owned_rows && $edge->join_type =~ /\A(?:right|full)\z/
    } grep { !/\./ } @association_paths;
    my @right = grep {
        $domain->resolve_association($_)->{association}->join_type eq 'right'
    } @preserved;
    if (@preserved) {
        my ( @scope, @rest );
        _split_source_scope( $domain->required_predicate, \@scope, \@rest );
        $predicate = Selecto::QueryEnforcement::combine(
            @rest ? Selecto::Expression->all(@rest) : undef,
            $query->predicate );

        # Multiple RIGHT joins would discard one another's unmatched rows.
        # Require each match first, then preserve all targets with FULL joins.
        push @scope, map { Selecto::Expression->exists($_) } @right
          if @right > 1;
        if (@scope) {
            my $where = join ' AND ', map {
                '(' . $self->_compile_expression( $domain, $_, \@params ) . ')'
            } @scope;
            $root_sql =
                "(SELECT * FROM $root_sql AS "
              . $self->_sql_name( $self->_root_alias )
              . " WHERE $where)";
        }
    }

    # SELECT placeholders precede JOIN placeholders, including nested joins.
    push @joins,
      $self->_association_joins( $domain, \@association_paths, \@params, undef,
        @right > 1 );
    local $self->{_selecto_grouped};
    push @joins, @{ $self->_compile_cte_joins( $domain, $query, \@params ) };
    push @joins, @{ $self->_compile_values_joins( $domain, $query ) };
    push @joins,
      @{ $self->_compile_subquery_joins( $domain, $query, \@params ) };
    push @joins, @{ $self->_compile_function_laterals( $query, \@params ) };
    push @joins,
      @{ $self->_compile_lateral_joins( $domain, $query, \@params ) };
    push @joins, @{ $self->_compile_json_rowsets( $domain, $query, \@params ) };
    push @joins,
      @{ $self->_compile_array_rowsets( $domain, $query, \@params ) };
    push @joins,
      map { ref($_) eq 'CODE' ? $_->( \@params ) : $_ }
      @{ $options{extra_joins} // [] };
    my $sql =
        'SELECT '
      . join( ', ', @selection_sql )
      . ' FROM '
      . $root_sql . ' AS '
      . $self->_sql_name( $self->_root_alias );
    $sql .= ' ' . join( ' ', @joins ) if @joins;
    my @predicates;
    push @predicates,
      $self->_compile_expression( $domain, $predicate, \@params )
      if $predicate;

    # An extra predicate is SQL, or a code reference that compiles a nested
    # statement into the parameter list at its position in the WHERE clause.
    push @predicates,
      map { ref($_) eq 'CODE' ? $_->( \@params ) : $_ }
      @{ $options{extra_predicates} // [] };
    push @predicates, map {
        ref($_) eq 'HASH'
          ? $self->_identity_correlation_sql(
            $self->_qualified(
                defined( $_->{path} )
                ? $self->_join_alias( $_->{path} )
                : $self->_root_alias,
                $_->{column}
            ),
            $_->{outer},
            $_->{exact}
          )
          : $self->_compile_storage_operand( $domain, $_->[0], \@params )
          . ' = '
          . $_->[1]
    } @{ $options{correlations} // [] };
    if (@predicates) {
        $sql .= ' WHERE '
          . (
              @predicates == 1
            ? $predicates[0]
            : join( ' AND ', map { "($_)" } @predicates )
          );
    }
    $self->_require_grouping_mode($query);

    # A member's group key joined to its root as identity groups exactly
    # (dialect hook; plain elsewhere).
    my $byte_groups = $self->{_selecto_group_bytes};
    local $self->{_selecto_group_bytes};
    my $group_sql = join(
        ', ',
        map {
            local $self->{_suppress_field_timezone} =
              $self->{_suppress_field_timezone}
              || ( $self->{_selecto_driver_values}
                && _plain_instant_field( $domain, $_ ) );
            my $key = _expression_key($_);
            $self->_reuses_parameter_identity
              && exists( $compiled_selections{$key} )
              ? $self->_reused_group_sql( $compiled_selections{$key},
                $_, $byte_groups )

              # Its bound values would not be recognized as those selected.
              : $_->kind eq 'first_match'
              && $selection_positions{$key} ? $selection_positions{$key}
              : $self->_compile_group_expression( $domain, $_, \@params,
                $byte_groups )
        } @$groups
    );
    if (@$groups) {
        my $mode = $query->grouping_mode;
        if ( $mode eq 'grouping_sets' ) {

            # Each dimension is compiled once above; a set repeats its SQL.
            my @dimension_sql = map {
                my $key = _expression_key($_);
                $self->_reuses_parameter_identity
                  && exists( $compiled_selections{$key} )
                  ? $self->_reused_group_sql( $compiled_selections{$key},
                    $_, $byte_groups )
                  : $self->_grouping_set_member_sql( $domain, $_, $byte_groups )
            } @$groups;
            $sql .= ' GROUP BY GROUPING SETS ('
              . join( ', ',
                map { '(' . join( ', ', @dimension_sql[@$_] ) . ')' }
                  @{ $query->grouping_set_positions } ) . ')';
        }
        else {
            $sql .=
                $mode eq 'rollup' ? ' GROUP BY ROLLUP (' . $group_sql . ')'
              : $mode eq 'cube'   ? ' GROUP BY CUBE (' . $group_sql . ')'
              :                     ' GROUP BY ' . $group_sql;
        }
    }
    my $orders = $query->orders;
    $self->{_selecto_grouped} = @$groups ? 1 : undef;
    local $self->{_selecto_order_groups} =
      { map { _expression_key($_) => 1 } @$groups };
    if ( $query->grouping_mode ne 'plain' && @$orders ) {
        my $single_grouping_position =
          _single_rollup_grouping_position( $selections, $groups,
            \%selection_positions, );
        my @outer_orders = map {
            my $position = $selection_positions{ _expression_key( $_->[0] ) };
            Selecto::Error->throw( 'invalid_query',
                'rollup ordering expressions must also be selected',
            ) unless defined $position;
            $position . ' '
              . (
                $_->[1] =~ /_nulls_/ ? _sql_order_direction( $_->[1] )
                : uc( $_->[1] )
                  . (
                    defined($single_grouping_position) ? ' NULLS LAST'
                    : ' NULLS FIRST'
                  )
              );
        } @$orders;
        if ( defined $single_grouping_position ) {
            unshift @outer_orders, $single_grouping_position . ' DESC';
        }
        elsif (
            defined(
                my $marker = _rollup_marker_position(
                    $selections, $groups, \%selection_positions
                )
            )
          )
        {
            # A NULL group value ties with the rolled-up NULL of the level above
            # it; the marker over every group breaks the tie, putting each
            # subtotal ahead of its own rows (as RollupEmulation orders it).
            push @outer_orders, $marker . ' DESC';
        }
        my $order_sql = join( ', ', @outer_orders );
        $sql =
          $self->_rollup_sort_fix_enabled
          ? 'SELECT * FROM (' . $sql . ') AS rollupfix ORDER BY ' . $order_sql
          : $sql . ' ORDER BY ' . $order_sql;
    }
    elsif (@$orders
        && $self->_null_ordered_terms
        && @$groups
        && !grep { !exists $selection_positions{ _expression_key( $_->[0] ) } }
        @$orders )
    {
        # A grouped query's NULL-placement key on a computed group expression
        # is not functionally dependent under ONLY_FULL_GROUP_BY, and an output
        # alias inside it may resolve to a shadowed source column. Order the
        # grouped rows as a derived table by their qualified output columns.
        my $ordered = $self->_sql_name('__selecto_ordered');
        $sql = 'SELECT * FROM (' . $sql . ") AS $ordered ORDER BY " . join(
            ', ',
            map {
                $self->_null_ordered_term(
                    "$ordered."
                      . $self->_sql_name(
                        $columns[
                          $selection_positions{ _expression_key( $_->[0] ) } - 1
                        ]
                      ),
                    uc( $_->[1] )
                )
            } @$orders
        );
    }
    elsif (@$orders) {
        $sql .= ' ORDER BY ' . join(
            ', ',
            map {
                my $key         = _expression_key( $_->[0] );
                my $raw_dir     = lc( $_->[1] );
                my $direction   = _sql_order_direction($raw_dir);
                my $base_dir    = $raw_dir =~ /\Adesc/ ? 'DESC' : 'ASC';
                my $order_start = scalar @params;
                my $expression_sql =
                     @$groups
                  && !$self->_instant_operand( $domain, $_->[0] )
                  && !$self->_orders_shown_instant( $domain, $_->[0] )
                  && $self->_reuses_parameter_identity
                  && exists( $compiled_selections{$key} )
                  ? $compiled_selections{$key}
                  : $self->_compile_order_expression( $domain, $_->[0],
                    \@params, $base_dir );

                # The NULL-placement key repeats the expression's SQL. Bind
                # its anonymous parameters again, in the same order, before
                # compiling the next key.
                my $null_key = $self->_null_ordered_terms;
                push @params, @params[ $order_start .. $#params ]
                  if $null_key && !$self->_reuses_parameter_identity;
                $null_key
                  ? $self->_null_ordered_term( $expression_sql, $raw_dir )
                  : "$expression_sql $direction";
            } @$orders
        );
    }
    $sql .=
      $self->_compile_pagination( $query->limit_value, $query->offset_value,
        @$orders ? 1 : 0,
      );
    if ( defined( $query->row_lock ) ) {
        if ( $query->row_lock eq 'update' ) {
            Selecto::Error->throw( 'invalid_transaction',
                'update locks require a configured engine transaction' )
              unless $self->{_selecto_compile_engine};
            require Selecto::Write::Session;
            Selecto::Write::Session->require_live(
                $self->{_selecto_compile_engine} );
        }
        Selecto::Error->throw( 'unsupported_feature',
            'adapter does not support row locks' )
          unless $self->supports('row_locks');
        Selecto::Error->throw( 'invalid_query',
            'row locks require an ungrouped row query' )
          if @$groups;
        $sql .= $self->_compile_row_lock( $query->row_lock );
    }
    my $statement = Selecto::Statement->new(
        sql          => $with_sql . $sql,
        params       => \@params,
        columns      => \@columns,
        adapter_name => $self->name,
    );
    $statement->{_selecto_collections} = \@collections if @collections;

    # The outermost SELECT list, for dialects that format result values in
    # SQL. A rollup ordered by output position is left out: its ORDER BY
    # would then sort the formatted values.
    $self->_note_projection(
        $statement,
        start => length($with_sql) + length('SELECT '),
        items => \@projection
    ) unless $query->grouping_mode ne 'plain' && @$orders;
    return $statement;
}

# Separate only engine-generated scope conjuncts from the authored filters.
sub _split_source_scope {
    my ( $node, $scope, $rest ) = @_;
    return unless $node;
    if ( $node->kind eq 'and' ) {
        _split_source_scope( $_, $scope, $rest ) for @{ $node->arguments->[0] };
    }
    elsif ( $node->{_source_scope} ) {
        push @$scope, $node;
    }
    else {
        push @$rest, $node;
    }
}

sub _association_joins {
    my ( $self, $domain, $paths, $params, $required, $multiple_right ) = @_;
    $required //= {};
    my ( @joins, %nested, @ordered );
    if ( $self->{_exists_condition_joins} || @$paths < 2 ) {
        @ordered = @$paths;
    }
    else {
        my %rank = ( inner => 0, left => 0, right => 1, full => 2 );
        my %type = map {
            $_ => $domain->resolve_association($_)->{association}->join_type
        } @$paths;

        # A mandatory child filters its parent before the parent is joined.
        # Keep ordinary left-only paths flat to avoid unnecessary join groups.
        my %group;
        for my $path (@$paths) {
            my $parent = $path;
            while ( $parent =~ s/\.[^.]+\z// && exists $type{$parent} ) {

                # A row with no tenant column borrows the outer owner's
                # alias. A parenthesized join cannot refer to that alias.
                next
                  if $domain->resolve_association($parent)->{association}
                  ->target_owned_rows;
                $group{$parent} = 1
                  if $type{$path} ne 'left' || $rank{ $type{$parent} };
            }
        }
        for my $path (@$paths) {
            my $parent = $path;
            my $group;
            while ( $parent =~ s/\.[^.]+\z// && exists $type{$parent} ) {
                $group = $parent if $group{$parent};
            }
            if ( defined $group ) { push @{ $nested{$group} }, $path }
            else                  { push @ordered, $path }
        }
        @ordered = sort { $rank{ $type{$a} } <=> $rank{ $type{$b} } } @ordered;
    }
    for my $path (@ordered) {
        my $resolved = $domain->resolve_association($path);
        local $self->{_selecto_pair_parent_types} =
            $self->_exact_identity_compare
          ? $self->_association_parent_types( $domain, $path )
          : undef;
        my $association = $resolved->{association};
        my $join_type =
            $required->{$path}               ? 'inner'
          : $self->{_exists_condition_joins} ? 'left'
          :                                    $association->join_type;

        # Owned rows have no independent scope. They cannot be shown
        # without the owner that proves whose rows they are.
        # Likewise, a v3 association whose where references `this` has nothing
        # to compare on an unmatched right-side row, so none comes alone.
        my $where_uses_this =
             ref( $association->v3_where ) eq 'ARRAY'
          && @{ $association->v3_where }
          && do {
            require Selecto::Domain::V3::Compile;
            scalar grep { Selecto::Domain::V3::Compile::_ast_uses_this($_) }
              @{ $association->v3_where };
          };
        if (
            $where_uses_this
            || (   $association->target_owned_rows
                && keys %{ $self->{_selecto_scopes} // {} } )
          )
        {
            $join_type = 'left'  if $join_type eq 'full';
            $join_type = 'inner' if $join_type eq 'right';
        }
        $join_type = 'full' if $multiple_right && $join_type eq 'right';

        # RIGHT and FULL keep the target's unmatched rows; an adapter that
        # cannot (MySQL and MariaDB have no FULL JOIN, SQLite before 3.39
        # neither) refuses before any SQL.
        Selecto::Error->throw(
            'unsupported_feature',
            uc($join_type) . ' JOIN is not supported by this adapter',
            { association => $path, join_type => $join_type }
          )
          if ( $join_type eq 'right' || $join_type eq 'full' )
          && !$self->supports("${join_type}_join");
        my $keyword =
            $join_type eq 'inner' ? 'INNER JOIN'
          : $join_type eq 'right' ? 'RIGHT JOIN'
          : $join_type eq 'full'  ? 'FULL JOIN'
          :                         'LEFT JOIN';
        my @segments = split /\./, $path;
        pop @segments;
        my $parent_alias =
            @segments
          ? $self->_join_alias( join( '.', @segments ) )
          : $self->_root_alias;
        my $target_alias  = $self->_join_alias($path);
        my $with_children = sub {
            my ($source) = @_;
            return $source unless $nested{$path};
            $self->_own_tenant( $association, $parent_alias, $target_alias );
            my @children =
              $self->_association_joins( $domain, $nested{$path}, $params );
            return '(' . join( ' ', $source, @children ) . ')';
        };
        my $one_row =
          Selecto::Domain::V3::Derived->one_row( $self, $domain, $path );
        my $target_sql;
        if ( !$one_row ) {
            $target_sql =
                $self->_association_source_sql( $association, $path ) . ' AS '
              . $self->_sql_name($target_alias);
            $target_sql = $with_children->($target_sql)
              unless $join_type eq 'right' || $join_type eq 'full';
        }
        if ( my $through = $association->through ) {
            my $bridge_alias = $self->_through_alias($path);
            my @bridge_on;
            my @target_on;

            # Support single or composite through.to keys
            if ( ref( $through->{to} ) eq 'HASH' && keys %{ $through->{to} } ) {
                for my $bcol ( sort keys %{ $through->{to} } ) {
                    my $tcol = $through->{to}{$bcol};
                    push @target_on,
                      $self->_qualified( $bridge_alias, $bcol ) . ' = '
                      . $self->_join_target_key(
                        $self->_qualified( $target_alias, $tcol ),
                        $through->{target_key_cast},
                      );
                }
            }
            else {
                push @target_on,
                    $self->_qualified( $bridge_alias, $through->{related_key} )
                  . ' = '
                  . $self->_join_target_key(
                    $self->_qualified(
                        $target_alias, $association->related_key
                    ),
                    $through->{target_key_cast},
                  );
            }

            # The target ON occurs inside the nested join, before the bridge ON.
            # Accumulate anonymous parameters in that emitted SQL order.
            push @target_on,
              $self->_constant_join_predicates( $target_alias,
                $association->_pins, $params, $association->fields,
                $association->table );
            my $tgt_cols =
                 ref( $domain->{v3_tables} ) eq 'HASH'
              && defined( $association->queryable )
              && ref( $domain->{v3_tables}{ $association->queryable } ) eq
              'HASH'
              ? $domain->{v3_tables}{ $association->queryable }{columns}
              : undef;
            my ( $tgt_only_v3, $tgt_corr_v3 ) =
              $self->_compile_v3_assoc_where( $domain, $association->v3_where,
                $target_alias,       $parent_alias, $params, $tgt_cols,
                $association->table, $path );
            push @target_on, @$tgt_only_v3;
            push @target_on,
              $self->_compile_v3_many_required( $domain, $path, $target_alias,
                $params );
            push @target_on,
              $self->_tenant_bound_sql( $association, $target_alias, $params );
            push @target_on,
              $self->_v3_unbound_scopes_sql( $association, $target_alias,
                $params );
            my ( $bridge_bound, $bridge_pair ) =
              $self->_bridge_bound_sql( $domain, $path, $bridge_alias,
                $parent_alias, $target_alias, $params );
            push @target_on, @$bridge_bound;

            # Support single or composite through.from keys
            if ( ref( $through->{from} ) eq 'HASH'
                && keys %{ $through->{from} } )
            {
                for my $ocol ( sort keys %{ $through->{from} } ) {
                    my $bcol = $through->{from}{$ocol};
                    push @bridge_on,
                      $self->_qualified( $parent_alias, $ocol ) . ' = '
                      . $self->_qualified( $bridge_alias, $bcol );
                }
            }
            else {
                push @bridge_on,
                    $self->_association_owner_sql( $domain, $path, $params )
                  . ' = '
                  . $self->_qualified( $bridge_alias, $through->{owner_key} );
            }
            push @bridge_on, @$tgt_corr_v3;
            push @bridge_on,
              $self->_constant_join_predicates( $bridge_alias,
                $through->{where}, $params, undef, $through->{table} );
            if ( ref( $through->{v3_where} ) eq 'ARRAY'
                && @{ $through->{v3_where} } )
            {
                my $br_cols =
                     ref( $domain->{v3_tables} ) eq 'HASH'
                  && defined( $through->{schema} )
                  && ref( $domain->{v3_tables}{ $through->{schema} } ) eq 'HASH'
                  ? $domain->{v3_tables}{ $through->{schema} }{columns}
                  : undef;
                my ( $b_only, $b_corr ) =
                  $self->_compile_v3_assoc_where( $domain,
                    $through->{v3_where}, $bridge_alias, $parent_alias,
                    $params, $br_cols, $through->{table}, $path );
                push @bridge_on, @$b_only, @$b_corr;
            }
            if ( defined $through->{source_scope_key} ) {
                my $exact = $self->_association_identity_exact( $association,
                    $through->{target_scope_key}, undef );
                push @bridge_on,
                  $self->_identity_equal_sql(
                    $self->_qualified(
                        $parent_alias, $through->{source_scope_key}
                    ),
                    $self->_qualified(
                        $bridge_alias, $through->{through_scope_key}
                    ),
                    $exact
                  );
                push @target_on,
                  $self->_identity_equal_sql(
                    $self->_qualified(
                        $bridge_alias, $through->{through_scope_key}
                    ),
                    $self->_qualified(
                        $target_alias, $through->{target_scope_key}
                    ),
                    $exact
                  );
            }
            push @bridge_on,
              $self->_v3_extra_scope_pairs_sql( $association, $parent_alias,
                $target_alias );
            push @bridge_on, ( map { $_->($params) } @$bridge_pair ),
              $self->_tenant_pair_sql( $association, $parent_alias,
                $target_alias, $params );
            push @joins,
                $keyword . ' ('
              . $self->_physical_source_sql( $through->{table} ) . ' AS '
              . $self->_sql_name($bridge_alias)
              . ' INNER JOIN '
              . $target_sql . ' ON '
              . join( ' AND ', @target_on ) . ')' . ' ON '
              . join( ' AND ', @bridge_on );
        }
        else {
            my $preserves_target =
              $join_type eq 'right' || $join_type eq 'full';

            # The rows that the target of a retarget is reached from are a
            # subquery, which such a database does not take in an outer join.
            my ($owner) = $self->_tenant_owner( $association, $parent_alias );
            my $reached =
              $owner && $owner->{reached} && !$self->_joins_outer_columns;
            my $okeys             = $association->owner_keys;
            my $rkeys             = $association->related_keys;
            my $compile_key_pairs = sub {
                my ( $alias_for_target, @wanted ) = @_;
                my $pair = sub {
                    my ( $owner_sql, $i ) = @_;
                    my $target =
                      $self->_qualified( $alias_for_target, $rkeys->[$i] );
                    return "$owner_sql = $target"
                      unless defined $association->derived;
                    my $key = join '.', @segments, $okeys->[$i];
                    return $self->_derived_identity_equal_sql( $owner_sql,
                        $target, $self->_derived_key_exact( $domain, $key ) );
                };
                return unless @wanted;
                if ( @$okeys == 1 ) {
                    my $owner_sql =
                      $self->_association_owner_sql( $domain, $path, $params );
                    if ( defined( $association->values ) ) {
                        my $owner_path =
                          @segments
                          ? join( '.', @segments, $okeys->[0] )
                          : $okeys->[0];
                        $owner_sql = _text_case_sql(
                            $owner_sql,
                            $domain->_field_metadata_view($owner_path)
                              ->{text_case},
                        );
                    }
                    return $pair->( $owner_sql, 0 );
                }
                my @eqs;
                for my $i (@wanted) {
                    push @eqs,
                      $pair->(
                        $self->_qualified( $parent_alias, $okeys->[$i] ), $i
                      );
                }
                return @eqs;
            };

            # A RIGHT or FULL join keeps target rows its ON clause rejects, so
            # the target's own restrictions (association where, tenant bound)
            # filter the target first, in a derived table; ON keeps only the
            # conditions that pair the two sides.
            my @target_on;
            my @pairs = 0 .. $#$okeys;
            @pairs = grep { !$one_row->{keys}{$_} } @pairs if $one_row;
            push @target_on, $compile_key_pairs->( $target_alias, @pairs )
              unless $preserves_target;
            push @target_on,
              $self->_join_condition_sql( $association, $parent_alias,
                $target_alias );
            my @target_only;
            push @target_only,
              $self->_constant_join_predicates( $target_alias,
                $association->_pins, $params, $association->fields,
                $association->table );
            my $tgt_cols =
                 ref( $domain->{v3_tables} ) eq 'HASH'
              && defined( $association->queryable )
              && ref( $domain->{v3_tables}{ $association->queryable } ) eq
              'HASH'
              ? $domain->{v3_tables}{ $association->queryable }{columns}
              : undef;
            my $conditions = sub {
                my ( $filters, $alias ) = @_;
                return $self->_compile_v3_assoc_where( $domain, $filters,
                    $alias, $parent_alias, $params, $tgt_cols,
                    $association->table, $path );
            };
            if ($one_row) {
                my $inside = sub {
                    my ($alias) = @_;
                    my $tenant = $one_row->{tenant};
                    return (
                        $compile_key_pairs->(
                            $alias,
                            sort { $a <=> $b } keys %{ $one_row->{keys} }
                        ),
                        (
                            map { @$_ }
                              $conditions->( $one_row->{where}, $alias )
                        ),
                        $tenant
                        ? $self->_qualified( $parent_alias, $tenant->[0] )
                          . ' = '
                          . $self->_qualified( $alias, $tenant->[1] )
                        : ()
                    );
                };
                $target_sql = $with_children->(
                    Selecto::Domain::V3::Derived->one_row_sql( $self, $domain,
                        $one_row, $params, $inside )
                      . ' AS '
                      . $self->_sql_name($target_alias)
                );
            }
            my ( $v3_only, $v3_corr ) = $conditions->(
                $one_row ? $one_row->{after} : $association->v3_where,
                $target_alias
            );
            push @target_only, @$v3_only;
            push @target_only,
              $self->_compile_v3_many_required( $domain, $path, $target_alias,
                $params );

            if ($preserves_target) {

            # The tenant pair is in ON, which a preserved row escapes, so the
            # limits it would carry are bound here too. The derived table stands
            # before ON, so its parameters are bound first.
                push @target_only,
                  $self->_tenant_bound_sql( $association, $target_alias,
                    $params, preserved => 1 );

                # A paired site or other scope is just as important here
                # as an unpaired one: ON cannot restrict an unmatched row.
                my $target_scopes = $association->target_scopes;
                for my $name ( sort keys %$target_scopes ) {
                    next if $name eq 'tenant';
                    my $scopes = $self->{_selecto_scopes} // {};
                    next unless exists $scopes->{$name};
                    push @$params, $scopes->{$name};
                    push @target_only,
                      $self->_qualified( $target_alias,
                        $target_scopes->{$name} )
                      . ' = '
                      . $self->placeholder( scalar @$params );
                }
                @target_only = grep { defined && length } @target_only;
                if (@target_only) {
                    $target_sql =
                        "(SELECT * FROM $target_sql WHERE "
                      . join( ' AND ', @target_only ) . ') AS '
                      . $self->_sql_name($target_alias);
                }
                $target_sql = $with_children->($target_sql);
                unshift @target_on,
                  $compile_key_pairs->( $target_alias, @pairs );
                push @target_on, @$v3_corr;
            }
            else {
                push @target_on, @target_only, @$v3_corr;
            }
            if ( defined $association->source_scope_key ) {
                push @target_on,
                  $self->_identity_equal_sql(
                    $self->_qualified(
                        $parent_alias, $association->source_scope_key
                    ),
                    $self->_qualified(
                        $target_alias, $association->target_scope_key
                    ),
                    $self->_association_identity_exact(
                        $association,
                        $association->target_scope_key,
                        $association->source_scope_key
                    )
                  );
            }
            push @target_on,
              $self->_v3_extra_scope_pairs_sql( $association, $parent_alias,
                $target_alias );
            push @target_on,
              $self->_tenant_pair_sql( $association, $parent_alias,
                $target_alias, $params );
            $self->_own_tenant( $association, $parent_alias, $target_alias );
            if ( !$preserves_target ) {
                push @target_on,
                  $self->_tenant_bound_sql( $association, $target_alias,
                    $params );
                push @target_on,
                  $self->_v3_unbound_scopes_sql( $association, $target_alias,
                    $params );
            }
            @target_only = grep { defined && length } @target_only;
            if ( $reached && $join_type ne 'inner' ) {

               # The rows of the root are limited to the context, so none that a
               # RIGHT or FULL join keeps without a row of the root is left.
                push @joins,
                    ( $join_type eq 'right' ? 'JOIN' : 'LEFT JOIN' )
                  . ' LATERAL (SELECT * FROM '
                  . $self->_association_source_sql( $association, $path )
                  . ' AS '
                  . $self->_sql_name($target_alias)
                  . ' WHERE '
                  . join( ' AND ',
                    ( $preserves_target ? @target_only : () ),
                    grep { defined && length } @target_on )
                  . ') AS '
                  . $self->_sql_name($target_alias)
                  . ' ON TRUE';
            }
            else {
                push @joins,
                  "$keyword $target_sql ON "
                  . ( join( ' AND ', @target_on ) || 'TRUE' );
            }
        }
    }
    return @joins;
}

# A one-row anchor lets the first ordinary join correlate directly with the
# outer row, without re-reading the root or assuming its key is unique.
sub _compile_exists {
    my ( $self, $domain, $expression, $params ) = @_;
    my ( $path, $predicate ) = @{ $expression->arguments };
    my $base = $self->{_exists_base_path} // '';
    if ( defined $self->{_selecto_field_prefix} ) {
        $base = $self->{_selecto_field_prefix};
        $base =~ s/\.\z//;
    }
    my $depth = ( $self->{_exists_depth} // 0 ) + 1;
    local $self->{_exists_depth} = $depth;
    Selecto::Error->throw( 'invalid_query', 'invalid exists expression' )
      unless @{ $expression->arguments } >= 1
      && @{ $expression->arguments } <= 2
      && defined($path)
      && !ref($path)
      && $path =~ /\A[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*\z/
      && ( @{ $expression->arguments } == 1
        || blessed($predicate) && $predicate->isa('Selecto::Expression') );
    my $ok = eval { $domain->resolve_association($path); 1 };
    Selecto::Error->throw( 'invalid_query',
        'exists path is not an association' )
      unless $ok;
    $predicate = _prefix_fields( $predicate, "$path." ) if defined $predicate;
    my $host = $self->{_selecto_host_nodes}
      && $self->{_selecto_host_nodes}{ refaddr($expression) };
    local $self->{_selecto_host_nodes} = {
        %{ $self->{_selecto_host_nodes} // {} },
        (
            $host
            ? ( map { refaddr($_) => 1 } _expression_nodes($predicate) )
            : ()
        )
    };
    local $self->{_selecto_host_conjuncts} = {
        %{ $self->{_selecto_host_conjuncts} // {} },
        (
            $host
            ? ( map { refaddr($_) => 1 } _comparison_nodes($predicate) )
            : ()
        )
    };
    my %required;
    my @parts = split /\./, $path;
    $required{ join( '.', @parts[ 0 .. $_ ] ) } = 1 for 0 .. $#parts;
    my %paths = %required;
    local $self->{_query_sources} = {};
    $paths{$_} =
      1
      for defined($predicate)
      ? $self->_expression_associations( $predicate, $domain )
      : ();
    my @paths = sort {
        scalar( split /\./, $a ) <=> scalar( split /\./, $b )
          || $a cmp $b
      }
      grep { !$base || $_ ne $base && index( $_, "$base." ) == 0 } keys %paths;
    my ( $aliases, $bridges ) = _association_alias_maps(@paths);
    $_ = "rrf${depth}_$_" for values %$aliases, values %$bridges;
    local $self->{_join_aliases} =
      { %{ $self->{_join_aliases} // {} }, %$aliases };
    local $self->{_through_aliases} =
      { %{ $self->{_through_aliases} // {} }, %$bridges };
    local $self->{_exists_base_path} = $path;
    local $self->{_selecto_field_prefix};
    my ( $joins, $condition );
    my $anchor =
      $self->_tenant_anchor( "rrf${depth}_anchor", values %$aliases );
    $ok = eval {
        local $self->{_exists_condition_joins} = 1;
        local $self->{_selecto_tenant_anchor}  = $anchor;
        $joins = join( ' ',
            $self->_association_joins( $domain, \@paths, $params, \%required )
        );
        $condition = $self->_compile_expression( $domain, $predicate, $params )
          if defined $predicate;
        1;
    };
    unless ($ok) {
        my $error = $@;
        Selecto::Error->throw( 'invalid_query',
            'exists contains an unknown field or path' )
          if blessed($error)
          && $error->isa('Selecto::Error')
          && $error->code =~
          /\A(?:unknown_field|unknown_association|invalid_field)\z/;
        die $error;
    }
    return 'EXISTS (SELECT 1 FROM '
      . ( $self->_tenant_anchor_sql($anchor)
          // '(SELECT 1 AS anchor) AS '
          . $self->_sql_name("rrf${depth}_anchor") )
      . ' '
      . $joins
      . ( defined($condition) ? " WHERE $condition" : '' ) . ')';
}

sub _plain_instant_field {
    my ( $domain, $expression ) = @_;
    return 0 unless $expression->kind eq 'field';

    # Query-source fields are resolved by the compiler, rather than by the
    # root domain catalogue. Let that normal admission path handle them.
    local $@;
    my $resolved = eval { $domain->resolve( $expression->arguments->[0] ) };
    return $resolved && $resolved->{type} eq 'utc_datetime';
}

sub _compile_group_expression {
    my ( $self, $domain, $expression, $params ) = @_;
    return $self->_compile_expression( $domain, $expression, $params );
}

# Instant predicates and ordering use storage identity. Formats and buckets
# still go through the ordinary renderer, since their keys are local values.
sub _instant_operand {
    my ( $self, $domain, $expression ) = @_;
    return unless blessed($expression);
    $expression = $expression->arguments->[0]
      if $expression->kind =~ /\A(?:min|max)\z/;
    my $epoch = $expression->kind eq 'epoch_datetime';
    $expression = $expression->arguments->[0] if $epoch;
    return unless $expression->kind eq 'field';
    my $path = $expression->arguments->[0];

    # Query-source columns have their own admission/rendering path.
    local $@;
    my $resolved = eval { $domain->resolve($path) };
    return unless $resolved;

    # Computed instants retain their authored interpretation and presentation.
    return if ref( $domain->_field_metadata_view($path)->{computed} ) eq 'HASH';
    my $type = $resolved->{type} // '';
    return unless $type =~ /\A(?:utc_datetime|epoch_datetime)\z/;
    return if $epoch && $type ne 'epoch_datetime';
    return { type => $type, storage => $domain->field_storage($path) };
}

sub _validate_instant_timezone {
    my ( $self, $timezone ) = @_;
    Selecto::Error->throw( 'unsupported_feature',
        'adapter requires UTC for query timezones' )
      if ( $timezone // 'UTC' ) ne 'UTC';
}

sub _compile_storage_operand {
    my ( $self, $domain, $expression, $params ) = @_;
    my $instant = $self->_instant_operand( $domain, $expression );
    $self->_validate_instant_timezone( $self->_read_timezone ) if $instant;
    local $self->{_selecto_on_raw} = $self->{_selecto_on_raw} || $instant;

    # min/max preserve instant identity, including an explicit epoch wrapper.
    # Recurse only after normal governed-field admission recognized the operand.
    if ( $instant && $expression->kind =~ /\A(?:min|max)\z/ ) {
        return
          uc( $expression->kind ) . '('
          . $self->_compile_storage_operand( $domain,
            $expression->arguments->[0], $params ) . ')';
    }
    my $operand =
        $instant && $expression->kind eq 'epoch_datetime'
      ? $expression->arguments->[0]
      : $expression;
    return $self->_compile_expression( $domain, $operand, $params );
}

sub _compile_order_expression {
    my ( $self, $domain, $expression, $params, $direction ) = @_;
    if ( $self->_orders_shown_instant( $domain, $expression ) ) {
        my $grouped = ( $self->{_selecto_order_groups} // {} )
          ->{ _expression_key($expression) };
        local $self->{_selecto_grouped} =
          $grouped ? undef : $self->{_selecto_grouped};
        my $sql = $self->_compile_instant_sql( $domain, $expression, $params );
        return $sql unless $grouped;
        return ( ( $direction // 'ASC' ) eq 'DESC' ? 'MAX' : 'MIN' ) . "($sql)";
    }
    my $sql = $self->_compile_storage_operand( $domain, $expression, $params );

    # Only an actual local grouping key needs an endpoint representative.
    # Folds keep instant order: earliest for ASC, latest for DESC.
    my $groups = $self->{_selecto_order_groups} // {};
    return
         $groups->{ _expression_key($expression) }
      && $expression->kind =~ /\A(?:field|epoch_datetime)\z/
      && $self->_instant_operand( $domain, $expression )
      ? ( ( $direction // 'ASC' ) eq 'DESC' ? 'MAX' : 'MIN' ) . "($sql)"
      : $sql;
}

# A derived instant whose ordinary SQL is a wall time, where the hour that
# repeats at the end of summer time would sort as one.
sub _orders_shown_instant {
    my ( $self, $domain, $expression ) = @_;
    return
         $self->_zoned_timestamps
      && !$self->_bound_instant( $domain, $expression )
      && ( $self->_temporal_form( $domain, $expression ) // '' ) eq 'local';
}

# Field comparisons use storage only for matching stored representations.
# Every other pair retains the ordinary projection renderer on both sides.
sub _same_stored_instant_representation {
    my ( $self, $domain, @operands ) = @_;
    my $representation;
    for my $operand (@operands) {
        return 0 unless $operand->kind eq 'field';
        my $instant = $self->_instant_operand( $domain, $operand ) or return 0;
        my $key     = join ':', $instant->{type}, $instant->{storage} // '';
        return 0 if defined($representation) && $representation ne $key;
        $representation = $key;
    }
    return 1;
}

# The stored instant that a literal beside $operand is compared with, or undef.
sub _bound_instant { return shift->_instant_operand(@_); }

sub _compile_field_instant_bound {
    my ( $self, $domain, $expression, $other, $params ) = @_;
    my $raw = $self->_same_stored_instant_representation( $domain, $expression,
        $other );
    $self->_validate_instant_timezone( $self->_read_timezone ) if $raw;
    local $self->{_selecto_on_raw} = $self->{_selecto_on_raw} || $raw;
    return $self->_compile_expression( $domain, $expression, $params );
}

sub _compile_compare_operand {
    my ( $self, $domain, $expression, $other, $params ) = @_;
    if ( $expression->kind eq 'now' ) {
        $expression = Selecto::Expression->literal( $self->_server_timestamp );
    }
    if ( $other->kind eq 'now' ) {
        $other = Selecto::Expression->literal( $self->_server_timestamp );
    }
    my ( $kind, $other_kind ) = ( $expression->kind, $other->kind );
    if (   $kind eq 'date_trunc'
        && $self->_truncated_instant( $domain, $expression )
        || $other_kind eq 'date_trunc'
        && $self->_truncated_instant( $domain, $other ) )
    {
        return $self->_compile_truncated_bound( $domain, $other,
            $expression->arguments->[0], $params )
          if $kind eq 'literal';
        Selecto::Error->throw( 'invalid_query',
            'an instant can be compared only with an instant field or literal' )
          if ( $self->_temporal_form( $domain, $expression ) // '' ) =~
          /\A(?:wall|date)\z/;
        return $self->_compile_instant_sql( $domain, $expression, $params );
    }
    if ( $kind ne 'literal' && $other_kind ne 'literal' ) {
        return $self->_compile_instant_sql( $domain, $expression, $params )
          if $self->_compares_instants( $domain, $expression, $other );
        return $self->_compile_field_instant_bound( $domain, $expression,
            $other, $params );
    }
    my $instant = $self->_bound_instant( $domain, $other );
    return $self->_compile_literal_instant( $expression, $params )
      if $kind eq 'literal'
      && !$instant
      && $self->_holds_instant( $domain, $other );
    local $self->{_timezone} = $expression->arguments->[1]{timezone}
      if $instant && $kind eq 'literal' && $expression->arguments->[1];
    if ( $self->_instant_operand( $domain, $expression ) ) {
        return $self->_compile_storage_operand( $domain, $expression, $params );
    }
    return $self->_compile_instant_sql( $domain, $expression, $params )
      if $kind ne 'literal'
      && $self->_holds_instant( $domain, $expression )
      && !$self->_bound_instant( $domain, $expression );
    return $self->_compile_expression( $domain, $expression, $params )
      unless $instant && $kind eq 'literal';
    return $self->_compile_instant_bound( $domain, $instant,
        $expression->arguments->[0], $params );
}

# The stored instant an expression truncates, or undef.
sub _truncated_instant {
    my ( $self, $domain, $expression ) = @_;
    return undef
      unless $expression->kind eq 'date_trunc'
      && $self->_operand_class( $domain, $expression ) eq 'instant';
    return { type => 'utc_datetime' };
}

# A literal compared with a truncated instant is read in the zone that
# truncated it when it names none.
sub _compile_truncated_bound {
    my ( $self, $domain, $truncated, $value, $params ) = @_;
    local $self->{_timezone} = $truncated->arguments->[2]
      // $self->_read_timezone;

    # The database truncates to the later of two midnights.
    local $self->{_selecto_truncated_bound} = 1;
    return $self->_compile_instant_bound( $domain,
        $self->_truncated_instant( $domain, $truncated ),
        $value, $params );
}

my %TEMPORAL_FORM = (
    utc_datetime   => 'local',
    epoch_datetime => 'local',
    timestamptz    => 'instant',
    datetime       => 'wall',
    naive_datetime => 'wall',
    timestamp      => 'wall',
    date           => 'date',
);

# What $work returns, or undef where the library refuses it: the refusal is said
# where the query is compiled. An exception of the host, as from its signal
# handler, goes on.
sub _unless_refused {
    my ($work) = @_;
    local $@;
    my $value;
    return $value if eval { $value = $work->(); 1 };
    my $error = $@;
    die $error unless ( blessed($error) // '' ) eq 'Selecto::Error';
    return;
}

# What the ordinary SQL of an expression gives for a date or a time: 'instant'
# is a point in time, 'local' one shown as wall time in the zone of the read,
# 'wall' a time that never had a zone and 'date' a date. undef is anything else.
sub _temporal_form {
    my ( $self, $domain, $expression ) = @_;
    my ( $kind, $arguments ) = ( $expression->kind, $expression->arguments );
    return $self->_field_form( $domain, $arguments->[0] ) if $kind eq 'field';
    return $self->_value_form( $domain, $arguments->[0] ) if $kind eq 'value';
    return $self->_temporal_form( $domain, $arguments->[0] )
      if $kind eq 'min' || $kind eq 'max';
    if ( $kind eq 'epoch_datetime' ) {

        # Any other operand is refused where it is compiled.
        my $field = $arguments->[0];
        my $type =
             blessed($field)
          && $field->isa('Selecto::Expression')
          && $field->kind eq 'field'
          && _unless_refused(
            sub { $domain->resolve( $field->arguments->[0] )->{type} } );
        return ( $type // '' ) eq 'epoch_datetime' ? 'local' : undef;
    }
    return ( $self->_operand_class( $domain, $expression ) // '' ) eq 'instant'
      ? 'instant'
      : 'wall'
      if $kind eq 'date_trunc';
    return $self->_temporal_form( $domain, $arguments->[1][0] )
      if $kind eq 'window' && _instant_window($expression);
    return;
}

# A window function that returns one of the values it reads.
sub _instant_window {
    my ($expression) = @_;
    my ( $function, $arguments ) = @{ $expression->arguments };
    return
         defined($function)
      && !ref($function)
      && $function =~
      /\A(?:lag|lead|first_value|last_value|nth_value|min|max)\z/
      && ref($arguments) eq 'ARRAY'
      && blessed( $arguments->[0] )
      && $arguments->[0]->isa('Selecto::Expression');
}

sub _field_form {
    my ( $self, $domain, $path ) = @_;
    return undef if ref($path) || !defined($path);
    my ( $source, $column, @rest ) = split /\./, "$path", -1;
    return undef
      if !defined($domain)
      || ( !defined($column) && defined $self->{_v3_local_alias} );
    if (   defined($column)
        && !@rest
        && ref( $self->{_query_sources} ) eq 'HASH'
        && exists $self->{_query_sources}{$source} )
    {
        my $spec = $self->{_query_sources}{$source}{$column};
        return ref($spec) eq 'HASH' ? $spec->{form} : undef;
    }

    # Only a column of the root is kept: the domain declares those, while a path
    # through associations that refer to each other has no end.
    my $form_of  = sub { _declared_form( $domain, $path ) };
    my $declared = _unless_refused(
        defined($column)
        ? $form_of
        : sub { $domain->_derived( "temporal_form:$path", $form_of ) }
    ) // return undef;
    my ( $form, $is_computed ) = @$declared;
    return $form unless $form && $is_computed;
    my $body = $self->_computed_form(
        $domain, $path,
        $domain->resolve($path),
        $domain->_field_metadata_view($path)->{computed}
    );
    return
        !defined($body)    ? undef
      : $body eq 'instant' ? 'instant'
      :                      $form;
}

# The form of a field's declared type, and whether the field is computed.
sub _declared_form {
    my ( $domain, $path ) = @_;
    my $form = $TEMPORAL_FORM{ lc( $domain->resolve($path)->{type} // '' ) }
      || return [];
    return [
        $form,
        ref( $domain->_field_metadata_view($path)->{computed} ) eq 'HASH'
    ];
}

# The form of a computed field's body. One that refers to itself has none.
sub _computed_form {
    my ( $self, $domain, $path, $resolved, $computed ) = @_;
    return if $self->{_selecto_form_stack}{"$path"};
    local $self->{_selecto_form_stack} =
      { %{ $self->{_selecto_form_stack} // {} }, "$path" => 1 };
    my $prefix =
      $resolved->{association} ? "$resolved->{association_path}." : '';
    my $kind = $computed->{kind} // '';

    return _choice_form( map { $self->_field_form( $domain, $prefix . $_ ) }
          @{ $computed->{fields} } )
      if $kind eq 'coalesce_fields';
    return unless $kind eq 'expression';
    local $self->{_selecto_field_prefix} = $prefix;
    require Selecto::ValueExpression;
    my $ast = _unless_refused(
        sub { Selecto::ValueExpression->parse( $computed->{expression} ) } )
      // return;
    return $self->_value_form( $domain, $ast );
}

sub _value_form {
    my ( $self, $domain, $node ) = @_;
    my ( $operator, @arguments ) = @$node;
    return $self->_field_form( $domain,
        ( $self->{_selecto_field_prefix} // '' ) . $arguments[0] )
      if $operator eq 'field';
    return $self->{_previous}{forms}{ $arguments[0] }
      if $operator eq 'previous' && ref( $self->{_previous} ) eq 'HASH';
    return 'local' if $operator eq 'current_timestamp';
    if ( $operator eq 'literal' || $operator eq 'cast' ) {
        my $form = $TEMPORAL_FORM{ lc( $arguments[1] // '' ) } // return undef;
        return $form eq 'local' ? 'instant' : $form;
    }
    return _choice_form( map { $self->_value_form( $domain, $_ ) } @arguments )
      if $operator eq 'coalesce' || $operator eq 'temporal_coalesce';
    return _choice_form( map { $self->_value_form( $domain, $_->[1] ) }
          @arguments )
      if $operator eq 'case';
    return undef;
}

# One value out of several is an instant when any of them is.
sub _choice_form {
    my %found = map { ( $_ => 1 ) } grep { defined } @_;
    return ( grep { $found{$_} } qw(instant local wall date) )[0];
}

sub _holds_instant {
    my ( $self, $domain, $expression ) = @_;
    return ( $self->_temporal_form( $domain, $expression ) // '' ) =~
      /\A(?:instant|local)\z/;
}

# Whether operands that are no literals are compared as instants, on all sides:
# all are dates or times, one is an instant, and they are not columns that are
# stored alike, which compare as they are.
sub _compares_instants {
    my ( $self, $domain, @operands ) = @_;
    my ( $instant, $raw );
    for my $operand (@operands) {
        my $form = $self->_temporal_form( $domain, $operand ) // return 0;
        $instant ||= $form eq 'instant' || $form eq 'local';
    }
    return $instant
      && !$self->_same_stored_instant_representation( $domain, @operands );
}

# The SQL of an instant that a text names: as a value of its own, typed.
sub _compile_instant_literal {
    my ( $self, $value, $params ) = @_;
    my $bound =
      $self->_compile_instant_bound( undef, { type => 'utc_datetime' },
        $value, $params );
    return defined($value) && $self->_zoned_timestamps
      ? $bound
      : "CAST($bound AS " . $self->_value_type_sql('utc_datetime') . ')';
}

sub _compile_literal_instant {
    my ( $self, $literal, $params ) = @_;
    my ( $value, $read ) = @{ $literal->arguments };
    local $self->{_timezone} = $read->{timezone} if $read;
    return $self->_compile_instant_literal( $value, $params );
}

# Whether the database has timestamps with a zone. Without them every time is
# stored and compared as UTC.
sub _zoned_timestamps { return 0; }

# The instant that a wall time (or, for the form 'date', the start of a date) is
# in the read's zone.
sub _wall_instant_sql {
    my ( $self, $sql, $params, $form ) = @_;
    return $self->_duration_instant_sql( $sql,
        ( $form // '' ) eq 'date' ? 'date' : 'wall', $params );
}

# The stored instant of a zoned column, in the form that others compare with.
sub _stored_instant_sql { return $_[1]; }

# The instant that a text value names, in SQL. $text compiles one occurrence.
sub _text_instant_sql {
    my ( $self, $text, $params ) = @_;
    return
        'CAST('
      . $text->() . ' AS '
      . $self->_value_type_sql('utc_datetime') . ')';
}

# As above, on a database with zones: the zone or offset in the text, else the
# read's zone.
sub _zoned_text_instant_sql {
    my ( $self, $test, $text, $params ) = @_;
    return 'CASE WHEN '
      . $test->(
        $text->(),
        q{'[0-9]:[0-9.]+ *([Zz]|[A-Za-z]{3,}.*|[+-][0-9]{2}(:?[0-9]{2}){0,2})$'}
      )
      . ' THEN CAST('
      . $text->()
      . ' AS TIMESTAMPTZ) ELSE '
      . $self->_wall_instant_sql( $text->(), $params ) . ' END';
}

# An instant shown as wall time in the read's zone.
sub _shown_instant_sql {
    my ( $self, $sql, $params, $timezone ) = @_;
    return $sql unless $self->_zoned_timestamps;
    $timezone //= $self->_read_timezone;
    return
      defined($timezone)
      ? $self->_compile_timezone_sql( $sql, 'utc_datetime', $timezone, $params )
      : $sql;
}

# An expression as the database's own timestamp of an instant, not shown in the
# read's zone. A date or a time without a zone is read in that zone.
sub _compile_instant_sql {
    my ( $self, $domain, $expression, $params ) = @_;
    my ( $kind, $arguments ) = ( $expression->kind, $expression->arguments );
    if ( $kind eq 'min' || $kind eq 'max' ) {
        local $self->{_selecto_grouped};
        return
            uc($kind) . '('
          . $self->_compile_instant_sql( $domain, $arguments->[0], $params )
          . ')';
    }
    my $form = $self->_temporal_form( $domain, $expression );
    Selecto::Error->throw( 'invalid_query',
        'an instant can be compared only with an instant field or literal' )
      unless defined $form;
    my $grouped =
      $self->_grouped_instant_sql( $domain, $expression, $form, $params );
    return $grouped if defined $grouped;
    return $self->_compile_expression( $domain, $expression, $params )
      if $self->_truncated_instant( $domain, $expression );
    return $self->_compile_window( $domain, $expression, $params, 1 )
      if $kind eq 'window' && $form ne 'wall' && $form ne 'date';
    if ( $kind eq 'value' ) {
        return '('
          . $self->_compile_instant_value( $domain,
            $self->_settled_value( $domain, $arguments->[0] ), $params ) . ')';
    }
    my $field = $kind eq 'epoch_datetime' ? $arguments->[0] : $expression;
    return $self->_instant_field_sql( $domain, $field->arguments->[0], $params )
      if $field->kind eq 'field';
    return $self->_wall_instant_sql(
        $self->_compile_expression( $domain, $expression, $params ),
        $params, $form );
}

# A grouped query can use only the grouped value of its keys. One that is
# shown in the read's zone is the wall time that its rows share.
sub _grouped_instant_sql {
    my ( $self, $domain, $expression, $form, $params ) = @_;
    return
         unless $self->{_selecto_grouped}
      && defined( $self->{_group_expression_params} )
      && $self->{_group_expression_params} == $params;
    my $sql = $self->{_group_expression_sql}
      { $self->_group_expression_key( $domain, $expression ) } // return;
    return $form eq 'instant'
      ? $sql
      : $self->_wall_instant_sql( $sql, $params, $form );
}

sub _instant_field_sql {
    my ( $self, $domain, $path, $params ) = @_;
    local $self->{_suppress_field_timezone} = 0;
    local $self->{_instant_fields}          = 0;
    local $self->{_selecto_on_raw}          = 0;
    my $form = $self->_field_form( $domain, $path ) // '';
    my $grouped =
      $self->_grouped_instant_sql( $domain, Selecto::Expression->field($path),
        $form, $params );
    return $grouped if defined $grouped;
    if ( $form ne 'instant' && $form ne 'local' ) {
        return $self->_wall_instant_sql(
            $self->_field_sql( $domain, $path, $params ),
            $params, $form );
    }
    if ( my $source = $self->_source_column($path) ) {
        return $self->_qualified( split /\./, $path );
    }
    if ( ref( $domain->_field_metadata_view($path)->{computed} ) eq 'HASH' ) {
        local $self->{_selecto_computed_instant} = 1;
        return $self->_field_sql( $domain, $path, $params );
    }

    # The bounds of a period are instants already: they need no zone here.
    $self->_validate_instant_timezone( $self->_read_timezone )
      unless $self->{_selecto_period_bounds};
    local $self->{_suppress_field_timezone} = 1;
    my $sql = $self->_field_sql( $domain, $path, $params );
    return $domain->resolve($path)->{type} eq 'epoch_datetime'
      ? $self->_epoch_instant_sql($sql)
      : $self->_stored_instant_sql($sql);
}

# What a joined query says of a column that holds an instant, or undef.
sub _source_column {
    my ( $self, $path ) = @_;
    my ( $source, $column, @rest ) = split /\./, "$path", -1;
    return
         unless defined($column)
      && !@rest
      && ref( $self->{_query_sources} ) eq 'HASH';
    my $spec = ( $self->{_query_sources}{$source} // {} )->{$column};
    return ref($spec) eq 'HASH' && defined( $spec->{form} ) ? $spec : undef;
}

# As _compile_value_expression, for a value that is compared or stored as an
# instant: each part that has no zone gets the read's own.
sub _compile_instant_value {
    my ( $self, $domain, $node, $params ) = @_;
    $self->_require_value_expressions;
    my ( $operator, @arguments ) = @$node;
    return $self->_instant_field_sql( $domain,
        ( $self->{_selecto_field_prefix} // '' ) . $arguments[0], $params )
      if $operator eq 'field';
    return 'COALESCE('
      . join( ', ',
        map { $self->_compile_instant_value( $domain, $_, $params ) }
          @arguments )
      . ')'
      if $operator eq 'coalesce' || $operator eq 'temporal_coalesce';
    if ( $operator eq 'case' ) {
        return $self->_compile_case( $domain, \@arguments, $params,
            sub { $self->_compile_instant_value( $domain, $_[0], $params ) } );
    }
    local $self->{_suppress_field_timezone} = 0;
    local $self->{_instant_fields}          = 0;
    local $self->{_selecto_on_raw}          = 0;
    if ( $operator eq 'current_timestamp' ) {
        return $self->_as_of_timestamp_sql($params)
          if defined $self->{_selecto_as_of};
        return $self->_wall_instant_sql( $self->_read_date_sql($params),
            $params, 'date' );
    }
    return $self->_qualified( $self->{_previous}{alias}, $arguments[0] )
      if $operator eq 'previous'
      && ( $self->_value_form( $domain, $node ) // '' ) =~
      /\A(?:instant|local)\z/;
    if ( $operator eq 'literal' ) {
        return $self->_compile_instant_literal( $arguments[0], $params )
          if !defined( $arguments[0] )
          || ( $self->_value_form( $domain, $node ) // '' ) eq 'instant';
    }
    elsif ( $operator eq 'cast' && $arguments[1] eq 'utc_datetime' ) {
        my $form = $self->_value_form( $domain, $arguments[0] );
        return $self->_text_instant_sql(
            sub {
                return $self->_compile_value_expression( $domain,
                    $arguments[0], $params );
            },
            $params
          )
          if !defined($form)
          && $self->_value_category( $domain, $arguments[0] ) eq 'string';
        return 'CAST('
          . (
            defined($form)
            ? $self->_compile_instant_value( $domain, $arguments[0], $params )
            : $self->_compile_value_expression(
                $domain, $arguments[0], $params
            )
          )
          . ' AS '
          . $self->_value_type_sql('utc_datetime') . ')';
    }
    return $self->_wall_instant_sql(
        $self->_compile_value_expression( $domain, $node, $params ),
        $params, $self->_value_form( $domain, $node ) );
}

sub _value_category {
    my ( $self, $domain, $node ) = @_;
    require Selecto::ValueExpression;
    my $prefix = $self->{_selecto_field_prefix} // '';
    return Selecto::ValueExpression->infer(
        $node,
        resolve => sub {
            return $self->_value_field_type( $domain,
                ref( $_[0] ) ? $_[0] : $prefix . $_[0] );
        }
    );
}

# The start of a period, with the timestamp type of its operand: an instant
# stays an instant, a naive timestamp or a date becomes a naive timestamp.
sub _compile_date_trunc {
    my ( $self, $domain, $expression, $params ) = @_;
    Selecto::Error->throw( 'unsupported_feature',
        'adapter does not support date_trunc' )
      unless $self->supports('date_trunc');
    my ( $operand, $unit, $timezone ) = @{ $expression->arguments };
    $domain->resolve( $operand->arguments->[0] ) if $operand->kind eq 'field';
    my $class = $self->_operand_class( $domain, $operand ) // '';
    Selecto::Error->throw( 'invalid_query',
        'date_trunc requires a date or time field' )
      unless $operand->kind =~ /\A(?:field|epoch_datetime)\z/
      && $class =~ /\A(?:date|naive|instant)\z/;
    if ( $class eq 'instant' ) {
        my $zone = $timezone // $self->_read_timezone;
        $self->_validate_instant_timezone($zone);
        return $self->_date_trunc_instant_sql( $unit,
            $self->_compile_instant_sql( $domain, $operand, $params ),
            $zone, $params );
    }
    Selecto::Error->throw( 'invalid_query',
        'date_trunc timezone requires a utc_datetime or epoch_datetime field' )
      if defined $timezone;
    Selecto::Error->throw( 'invalid_query', "date_trunc $unit requires a time" )
      if $class eq 'date' && $unit =~ /\A(?:second|minute|hour)\z/;
    my $sql = $self->_compile_expression( $domain, $operand, $params );
    return $self->_date_trunc_sql( $unit,
        $class eq 'date'
        ? "CAST($sql AS " . $self->_value_type_sql('naive_datetime') . ')'
        : $sql );
}

sub _date_trunc_sql {
    my ( $self, $unit, $sql ) = @_;
    return "DATE_TRUNC('$unit', $sql)";
}

my %SQL_COMPARISON = (
    eq  => '=',
    ne  => '<>',
    gt  => '>',
    gte => '>=',
    lt  => '<',
    lte => '<=',
);

# left OP ANY|ALL (subquery). The subquery is a statement of its own: nothing
# of the expression around it may reach its compilation.
sub _compile_quantified {
    my ( $self, $domain, $expression, $params ) = @_;
    Selecto::Error->throw( 'unsupported_feature',
        'adapter does not support quantified comparisons' )
      unless $self->supports('quantified_comparison');
    my ( $left, $operator, $quantifier, $source ) = @{ $expression->arguments };
    Selecto::Error->throw( 'invalid_query', 'quantified comparison is invalid' )
      unless defined($operator)
      && $SQL_COMPARISON{$operator}
      && defined($quantifier)
      && $quantifier =~ /\A(?:any|all)\z/
      && ref($source) eq 'HASH'
      && blessed( $source->{domain} )
      && $source->{domain}->isa('Selecto::Domain')
      && blessed( $source->{query} )
      && $source->{query}->isa('Selecto::Query')
      && @{ $source->{query}->selections } == 1;
    my $query = $source->{query};
    my $label = "compare_$quantifier";
    $self->_validate_operand( $source->{domain}, $query, $label );
    my $source_domain =
      $self->_bounded_source_domain( $self->{_tenant_root} // $domain,
        $source->{domain}, $label );
    my $class = $self->_operand_class( $domain, $left );
    my $found =
      $self->_operand_class( _selection_domain( $source_domain, $query ),
        $query->selections->[0] );
    Selecto::Error->throw(
        'invalid_query',
        'quantified comparison requires compatible types',
        { types => [ $class, $found ] }
      )
      if !_same_operand_class( $class, $found )
      || ( $found // '' ) eq 'instant' && ( $class // '' ) ne 'instant';
    my $instant = $self->_holds_instant( $domain, $left )
      || $self->_holds_instant( _selection_domain( $source_domain, $query ),
        $query->selections->[0] );
    my $left_sql =
        $instant
      ? $self->_compile_instant_sql( $domain, $left, $params )
      : $self->_compile_expression( $domain, $left, $params );
    my $statement = do {
        local @{$self}{
            qw(_suppress_field_timezone _instant_fields _selecto_on_raw
              _selecto_field_prefix _selecto_computed_stack _computed_visiting
              _rollup_branch _rollup_projection _previous _recursion_depth
              _exists_base_path _exists_depth _exists_condition_joins
              _selecto_in_host _selecto_timestamp_nullness
              _selecto_inline_integers _selecto_partition_bytes
              _selecto_group_bytes _selecto_pair_parent_types
              _selecto_collection_out)
        };
        local $self->{_selecto_instant_selection} = $instant;
        $self->compile( $source_domain, $query );
    };
    Selecto::Error->throw( 'invalid_query',
        'quantified subquery must select exactly one column' )
      unless @{ $statement->columns } == 1;
    my $sql = $self->_shift_placeholders( $statement->sql, scalar @$params );
    push @$params, @{ $statement->params };
    require Selecto::NestedRows;
    if (
        ( $operator eq 'eq' || $operator eq 'ne' )
        && Selecto::NestedRows->compares_tenants(
            $self, $domain, $left, $source_domain, $query
        )
      )
    {
        $left_sql = $self->_exact_text_sql($left_sql);
        $sql =
          $self->_exact_operand_sql( $sql, $statement->columns, 'any', 1, 0 );
    }
    return
        "$left_sql $SQL_COMPARISON{$operator} "
      . uc($quantifier) . ' ('
      . $self->_quantified_subquery_sql( $query, $sql ) . ')';
}

sub _quantified_subquery_sql { return $_[2]; }

# Native comparisons have always admitted the database's short offset forms.
# Recognize all of them before deciding that a bound is a local wall clock.
sub _offset_instant_bound {
    my ($value) = @_;
    return 0 unless defined($value) && !ref($value);
    return $value =~
/[T ]\d{2}:\d{2}(?::\d{2}(?:\.\d+)?)?\s*(?:Z|UTC|[+-]\d{2}(?::?\d{2})?(?::\d{2})?)\z/i;
}

sub _validate_instant_bound_text {
    my ($value) = @_;
    return unless defined($value) && !ref($value);
    Selecto::Error->throw( 'invalid_query',
        'date-only instant bounds cannot include a zone suffix' )
      if $value =~ /\A\d{4}-\d{2}-\d{2}(?:[Zz]|\s*UTC|[+-])/;
    return unless $value =~ /\A\d{4}-\d{2}-\d{2}[T ]/;

    # Validate explicit offsets and refuse trailing zone-like text rather than
    # letting CAST(... AS TIMESTAMP) discard it and silently shift the bound.
    _parse_instant_bound($value);
    Selecto::Error->throw( 'invalid_query',
        'timestamp bound exceeds microsecond precision' )
      if $value =~ /[T ]\d{2}:\d{2}:\d{2}\.\d{6}\d*[1-9]/;
}

sub _numeric_instant_bound {
    my ( $instant, $value ) = @_;
    return $value
      unless $instant->{type} eq 'epoch_datetime'
      && defined($value)
      && !ref($value)
      && Scalar::Util::looks_like_number($value);
    require POSIX;
    Selecto::Error->throw( 'invalid_query', 'epoch bound must be finite' )
      unless POSIX::isfinite( 0 + $value );
    require Selecto::ExactMath;
    return Selecto::ExactMath::run(
        sub {
            my $decimal = Math::BigFloat->new("$value")->bstr;

        # Integral guards must themselves fit signed bigint. Refuse out-of-range
        # bounds before a FLOOR/CEIL guard could overflow during execution.
            Selecto::Error->throw( 'invalid_query',
                'epoch bound exceeds signed 64-bit comparison range' )
              if Math::BigFloat->new($decimal)->bcmp('-9223372036854775808') < 0
              || Math::BigFloat->new($decimal)->bcmp('9223372036854775807') > 0;

           # Integer scalar flags preserve bigint inference and its B-tree plan.
            return 0 + $decimal if $decimal =~ /\A-?\d+\z/;
            my $number = 0 + $value;
            return $number
              if Math::BigFloat->new( sprintf( '%.15g', $number ) )
              ->bcmp($decimal) == 0
              && Math::BigFloat->new( sprintf( '%.17g', $number ) )
              ->bcmp($decimal) == 0;
            return $decimal;
        }
    );
}

sub _numeric_epoch_bound_sql {
    my ( $self, $bound, $value ) = @_;
    return $bound if $value =~ /\A-?\d+\z/;

    # UTC-only adapters may use an exact numeric scalar when the decimal
    # roundtrips through the driver without losing any digits.
    require Selecto::ExactMath;
    my $number = 0 + $value;
    Selecto::Error->throw( 'invalid_query',
        'epoch bound cannot be represented exactly' )
      unless Selecto::ExactMath::run(
        sub {
            Math::BigFloat->new( sprintf( '%.17g', $number ) )->bcmp($value);
        }
      ) == 0;
    return $bound;
}

# Reuse the existing strict calendar parser for UTC-only storage, adapting the
# native comparison grammar without changing as_of's deliberately closed grammar.
sub _parse_instant_bound {
    my ($value) = @_;
    require Selecto::AsOf;
    ( my $text = $value ) =~ s/ /T/;
    $text                 =~ s/\s*UTC\z/Z/i;
    $text                 =~ s/z\z/Z/;
    $text                 =~ s/\s+(?=Z|[+-]\d{2})//;
    my $offset_seconds = 0;
    if ( _offset_instant_bound($text)
        && $text =~ /([+-])(\d{2})(?::?(\d{2}))?(?::(\d{2}))?\z/ )
    {
        my ( $sign, $hour, $minute, $second ) = ( $1, $2, $3 // '00', $4 // 0 );
        $offset_seconds = $second * ( $sign eq '-' ? -1 : 1 );
        $text =~ s/[+-]\d{2}(?::?\d{2})?(?::\d{2})?\z/$sign$hour:$minute/;
    }
    $text =~ s/(T\d\d:\d\d)(?=Z|[+-]\d\d:\d\d|$)/$1:00/;
    my @parsed = eval { Selecto::AsOf->_parse($text) };
    Selecto::Error->throw( 'invalid_query',
        'instant bound must be a valid ISO date or timestamp' )
      unless @parsed && abs($offset_seconds) < 60;
    $parsed[0]->subtract( seconds => $offset_seconds ) if $offset_seconds;
    return @parsed;
}

sub _compile_instant_bound {
    my ( $self, $domain, $instant, $value, $params ) = @_;
    $self->_validate_instant_timezone( $self->_read_timezone );
    _validate_instant_bound_text($value);
    $value = _numeric_instant_bound( $instant, $value );
    if (   $instant->{type} eq 'epoch_datetime'
        && defined($value)
        && !ref($value)
        && !Scalar::Util::looks_like_number($value) )
    {
        my ( $dt, undef, $fraction ) = _parse_instant_bound($value);
        require Selecto::ExactMath;
        $value = _numeric_instant_bound(
            $instant,
            Selecto::ExactMath::run(
                sub {
                    Math::BigFloat->new( $dt->epoch )
                      ->badd( $fraction || 0 )
                      ->bstr;
                }
            )
        );
    }
    elsif ( $instant->{type} eq 'utc_datetime'
        && _offset_instant_bound($value) )
    {
        my ( $dt, undef, $fraction ) = _parse_instant_bound($value);
        $value = $dt->strftime('%Y-%m-%d %H:%M:%S') . $fraction;
    }
    push @$params, $value;
    my $bound = $self->placeholder( scalar @$params );
    return $self->_numeric_epoch_bound_sql( $bound, $value )
      if $instant->{type} eq 'epoch_datetime' && defined($value);
    return $bound;
}

# What a guarding query's comparison of an instant with @$values becomes in the
# write that it guards: the values and, for an adapter whose writes must
# compile them as its reads do, how they are read. See as_read in
# Selecto::QueryEnforcement.
sub _guard_instants {
    my ( $self, $instant, $values, $timezone ) = @_;
    $self->_validate_instant_timezone($timezone);
    local $self->{_timezone} = $timezone;
    my @read;
    $self->_compile_instant_bound( undef, $instant, $_, \@read ) for @$values;
    return \@read;
}

# As above, where a bound is SQL: the zone stays with the comparison.
sub _guard_zoned_instants {
    my ( $self, $instant, $values, $timezone ) = @_;
    _validate_instant_bound_text($_) for @$values;
    return ( $values, { %$instant, timezone => $timezone } );
}

sub _compile_write_instant {
    my ( $self, $expression, $params ) = @_;
    my $instant = Selecto::QueryEnforcement::instant_of($expression) // return;
    my ( $kind, $arguments ) = ( $expression->kind, $expression->arguments );
    my $column = $self->_instant_column_sql( $instant,
        $self->_sql_name( _write_field( $arguments->[0] ) ) );
    return "$column IS NULL"     if $kind eq 'is_null';
    return "$column IS NOT NULL" if $kind eq 'not_null';
    local $self->{_timezone} = $instant->{timezone};
    my @bounds =
      map {
        scalar $self->_compile_instant_bound( undef, $instant, $_, $params )
      } $kind eq 'in'
      ? @{ $arguments->[1] }
      : _write_literal( $arguments->[1] );
    return $self->_in_list_sql( $column, \@bounds ) if $kind eq 'in';
    return "$column $SQL_COMPARISON{$kind} $bounds[0]";
}

sub _instant_column_sql { return $_[2]; }

# PostgreSQL and DuckDB have zone-aware native storage. Only local text needs
# the effective zone; explicit offsets already identify an instant. Cast the
# bound, never the stored column, including the naive_utc storage variant.
sub _compile_zoned_instant_bound {
    my ( $self, $domain, $instant, $value, $params ) = @_;
    _validate_instant_bound_text($value);
    $value = _numeric_instant_bound( $instant, $value );
    if ( _offset_instant_bound($value) ) {

        # Bind an unambiguous UTC spelling shared by PG and DuckDB, including
        # offsets with seconds and a whitespace-separated UTC designator.
        my ( $dt, undef, $fraction ) = _parse_instant_bound($value);
        $value = $dt->strftime('%Y-%m-%d %H:%M:%S') . $fraction . '+00:00';
    }
    elsif ( defined( $self->_read_timezone )
        && !$self->{_selecto_truncated_bound} )
    {
        require Selecto::DateShortcut;
        $value =
          Selecto::DateShortcut->first_midnight( $value, $self->_read_timezone )
          // $value;
    }
    push @$params, $value;
    my $bound = $self->placeholder( scalar @$params );
    return $bound unless defined($value);
    return $self->_numeric_epoch_bound_sql( $bound, $value )
      if $instant->{type} eq 'epoch_datetime'
      && !ref($value)
      && Scalar::Util::looks_like_number($value);
    my $offset = _offset_instant_bound($value);
    if ($offset) {
        $bound = "CAST($bound AS TIMESTAMPTZ)";
    }
    else {
        push @$params, $self->_read_timezone // 'UTC';
        $bound =
            '(CAST('
          . $bound
          . ' AS TIMESTAMP) AT TIME ZONE '
          . $self->placeholder( scalar @$params ) . ')';
    }
    return $self->_epoch_bound_sql( $bound, $value )
      if $instant->{type} eq 'epoch_datetime';
    my $naive = ( $instant->{storage} // '' ) eq 'naive_utc';
    return "($bound AT TIME ZONE 'UTC')" if $naive;
    return $bound;
}

# Optional dialect guard: a broad integral range plus the exact fractional
# comparison can use an integer index without rounding the actual predicate.
sub _instant_range_guard { return; }

# As above, for a list of values.
sub _instant_in_guard { return; }

sub _epoch_bound_sql { return "EXTRACT(EPOCH FROM $_[1])"; }

# A group key reusing a selection's compiled SQL (dialects with numbered
# parameters); a dialect that groups member keys exactly wraps it.
sub _reused_group_sql { return $_[1]; }

# Whether a member query's groups must group exactly: it has an output
# paired with its root as identity (a join or correlation), however that
# output is spelled (a field, an alias, a value expression). Every text or
# unknown-type group key then groups exactly (dialect hook).
sub _member_group_bytes {
    my ( $self, $query, $columns, @paired ) = @_;
    return undef
      unless $self->_exact_identity_compare
      && @paired
      && blessed($query)
      && @{ $query->groups };
    return { all => 1 };
}

# Dialect hooks for adapters that format result values in SQL.
# _note_projection records where each top-level selection sits in a statement
# compile just built (start offset; per selection, the expression length, the
# item length including any ' AS alias', and its _canonical_kind).
# _canonical_kind names the canonical formatting a selection's declared domain
# type calls for, or undef. The base adapter keeps nothing.
sub _note_projection { return; }

# Dialects whose NULL ordering differs from PostgreSQL's (NULLs last
# ascending, first descending) and that have no NULLS FIRST/LAST order each
# term after an (expression IS NULL) key.
sub _null_ordered_terms { return 0; }

sub _sql_order_direction {
    my ($dir) = @_;
    my $d = lc( $dir // 'asc' );
    return 'DESC'             if $d eq 'desc';
    return 'ASC NULLS FIRST'  if $d eq 'asc_nulls_first';
    return 'ASC NULLS LAST'   if $d eq 'asc_nulls_last';
    return 'DESC NULLS FIRST' if $d eq 'desc_nulls_first';
    return 'DESC NULLS LAST'  if $d eq 'desc_nulls_last';
    return 'ASC';
}

sub _null_ordered_term {
    my ( $self, $sql, $direction ) = @_;
    my $d = lc( $direction // 'asc' );
    return "($sql IS NOT NULL) ASC, $sql ASC"  if $d eq 'asc_nulls_first';
    return "($sql IS NULL) ASC, $sql ASC"      if $d eq 'asc_nulls_last';
    return "($sql IS NOT NULL) ASC, $sql DESC" if $d eq 'desc_nulls_first';
    return "($sql IS NULL) ASC, $sql DESC"     if $d eq 'desc_nulls_last';
    my $u = uc($d);
    return "($sql IS NULL) $u, $sql $u";
}
sub _canonical_kind  { return undef; }
sub _emulates_rollup { return 0; }

# Dialects that emulate grouping sets may change projections without changing
# the expressions used by WHERE, joins, or GROUP BY in an ordinary branch.
sub _compile_selection_expression {
    my ( $self, $domain, $expression, $params, $compiled_selections ) = @_;
    return $self->_compile_expression( $domain, $expression, $params,
        $compiled_selections );
}

# A retargeted query compiles on a domain rooted at the target relation. Its
# context is an ordinary query on the original domain, under the original
# required predicate, that selects the target's primary key through the full
# association path; the target rows are those whose key it produces.
sub _compile_retargeted {
    my ( $self, $domain, $query, %options ) = @_;
    require Selecto::Query;
    require Selecto::Retarget;
    my $spec          = $query->retarget_spec;
    my $target        = Selecto::Retarget->target( $domain, $spec->{path} );
    my $target_domain = Selecto::Retarget->target_domain( $domain, $target,
        $self->_engine_tenant );

    # The queries around this one have admitted the domain it starts in. They
    # limit its target too.
    $target_domain = Selecto::TenantLimits->bind_source(
        $_, $target_domain,
        $self->_engine_tenant,
        label  => "retarget to $target->{path}",
        target => 1
      )
      for grep { Selecto::TenantLimits->limits($_) }
      @{ $self->{_selecto_enclosing} // [] };
    my $key =
      Selecto::Expression->field("$target->{path}.$target->{primary_key}");
    $key->{_domain_authored} = 1;
    my $context = Selecto::Query->new(
        selections => [$key],
        (
            defined( $spec->{context} ) ? ( predicate => $spec->{context} ) : ()
        ),
    );
    my $outer_alias = $options{root_alias} // 's0';
    my $outer_key   = $self->_qualified( $outer_alias, $target->{primary_key} );

    # The target's key alone does not identify its row when the relation is
    # confined by a tenant field or authored scope columns: the same key can
    # repeat across tenants or scopes. The target row is rebound on its full
    # identity (key, declared tenant_field, and the scope column the last hop
    # pairs on, through a bridge too), NULL-safely, and on dialects whose
    # collations fold text, byte-exactly. Such a retarget correlates through
    # EXISTS whatever its strategy.
    my $association = $target->{association};
    my $through     = $association->through;
    my %seen;
    my $target_scopes = $association->target_scopes // {};
    my @extra_scope_cols =
      map { $target_scopes->{$_} } sort keys %$target_scopes;
    my @cond_eq_cols = map { $_->{right} }
      grep {
             ref($_) eq 'HASH'
          && ( $_->{op} // '' ) eq 'eq'
          && defined( $_->{right} )
      } @{ $association->conditions // [] };
    my @identity = grep {
        defined($_) && !ref($_) && $_ ne $target->{primary_key} && !$seen{$_}++
      } $association->target_tenant_field,
      (
          $through
        ? $through->{target_scope_key}
        : $association->target_scope_key
      ),
      @extra_scope_cols,
      @cond_eq_cols;
    my $exists                = $spec->{strategy} eq 'exists' || @identity;
    my @identity_correlations = map {
        {
            path   => $target->{path},
            column => $_,
            outer  => $self->_qualified( $outer_alias, $_ ),
            exact  => $self->_association_identity_exact( $association, $_ )
        }
    } @identity;

    # The context stands where the query does, not inside the target's query.
    my $around      = $self->{_selecto_enclosing};
    my $context_sql = sub {
        my ( $params, $exists, @more ) = @_;
        local $self->{_selecto_enclosing} = $around;
        my $statement = $self->_compile_single(
            $domain, $context,
            root_alias => 'r0',
            (
                $exists
                ? ( correlations =>
                      [ [ $key, $outer_key ], @identity_correlations, @more ] )
                : ()
            ),
        );
        my $sql =
          $self->_shift_placeholders( $statement->sql, scalar @$params );
        push @$params, @{ $statement->params };
        return $exists
          ? "EXISTS ($sql)"
          : $self->_in_subquery_sql( $outer_key, $sql );
    };
    my $context_predicate = sub { return $context_sql->( $_[0], $exists ) };

    # What the target joins may have a tenant where the target has none. It is
    # compared with the rows that the target is reached from.
    my $owner =
      defined( $target_domain->tenant_field )
      && !$domain->{_tenant_family}
      ? undef
      : $self->_retarget_owner( $domain, $target, $context_sql );

    # The last hop's fixed where policy confines which of the target's rows
    # the association reaches, and the key alone does not identify them
    # either: it is applied to the target rows themselves, as on the join
    # (byte-exact on dialects whose collations fold text).
    my $where    = $association->_pins;
    my $v3_where = $association->v3_where;
    my @policy;
    if ( ref($where) eq 'HASH' && keys(%$where) ) {
        push @policy, sub {
            my ($params) = @_;
            return join(
                ' AND ',
                $self->_constant_join_predicates(
                    $outer_alias, $where,
                    $params,      $association->fields,
                    $association->table
                )
            );
        };
    }
    if ( ref($v3_where) eq 'ARRAY' && @$v3_where ) {
        my $tgt_cols =
             ref( $domain->{v3_tables} ) eq 'HASH'
          && defined( $association->queryable )
          && ref( $domain->{v3_tables}{ $association->queryable } ) eq 'HASH'
          ? $domain->{v3_tables}{ $association->queryable }{columns}
          : undef;
        push @policy, sub {
            my ($params) = @_;
            my ( $only, $corr ) =
              $self->_compile_v3_assoc_where( $domain, $v3_where, $outer_alias,
                $outer_alias,        $params, $tgt_cols,
                $association->table, $target->{path} );
            return @$only ? join( ' AND ', @$only ) : '1 = 1';
        };
    }

    return $self->_compile_single(
        $target_domain,
        $query->_copy( retarget => undef ),
        %options,
        ( $owner ? ( tenant_owner => $owner ) : () ),
        extra_predicates => [
            @{ $options{extra_predicates} // [] }, @policy, $context_predicate
        ],
    );
}

# The owner of the tenant (see _root_tenant_owner) for a target without one: the
# nearest relation with a tenant on the path to it, or the root.
sub _retarget_owner {
    my ( $self, $domain, $target, $context_sql ) = @_;
    my $owner = _root_tenant_owner( $domain, 'r0' );
    my ( $path, @walked );
    my @segments = split /\./, $target->{path};
    pop @segments;
    if ( !$owner || $owner->{columns}{''} ) {
        for my $segment (@segments) {
            push @walked, $segment;
            my $walked = join '.', @walked;
            my $association =
              $domain->resolve_association($walked)->{association};
            my $field = $association->target_tenant_field // next;
            $path  = $walked;
            $owner = {
                columns => {
                    '' => {
                        field => "$field",
                        type  => $association->fields->{$field}
                    }
                }
            };
        }
    }
    return unless $owner;

    # One tenant that both are limited to is the same tenant.
    my @listed = Selecto::TenantLimits->listed($domain);
    return if $owner->{columns}{''} && @listed == 1;
    return {
        columns => $owner->{columns},
        reached => sub {
            my ( $column, $sql, $exact, $params ) = @_;
            return $context_sql->(
                $params, 1,
                {
                    path   => $path,
                    column => $column->{field},
                    outer  => $sql,
                    exact  => $exact
                }
            );
        }
    };
}

# A VALUES or derived table has its name from the WITH clause (see _compile_single).
sub _association_source_sql {
    my ( $self, $association, $path ) = @_;
    return $self->_physical_source_sql( $association->table )
      unless defined( $association->values )
      || defined( $association->derived );
    $self->{_selecto_named_sources}{$path} //= 1
      if $self->{_selecto_named_sources};
    return $self->_sql_name( $association->table );
}

# Whether the database finds the one row that a join needs faster than it numbers
# the rows of the whole table (see Selecto::Domain::V3::Derived::one_row).
sub _reads_one_row { return 0; }

# The declared columns of a table of a v3 domain. _compile_v3_assoc_where needs
# them to write the expression of a computed column, which no table stores.
sub _v3_table_columns {
    my ( $self, $domain, $schema ) = @_;
    my $tables = $domain->{v3_tables};
    my $known =
         ref($tables) eq 'HASH'
      && defined($schema)
      && ref( $tables->{$schema} ) eq 'HASH';
    return $known ? $tables->{$schema}{columns} : undef;
}

sub _compile_v3_assoc_where {
    my (
        $self,           $domain,       $where_list,
        $target_alias,   $owner_alias,  $params,
        $target_columns, $target_table, $association_path,
        $owner_row
    ) = @_;
    return ( [], [] ) unless ref($where_list) eq 'ARRAY' && @$where_list;
    my ( @target_only, @correlating );
    local $self->{_v3_local_alias}      = $target_alias;
    local $self->{_v3_this_alias}       = $owner_alias;
    local $self->{_v3_this_row}         = $owner_row;
    local $self->{_v3_local_columns}    = $target_columns;
    local $self->{_v3_local_table}      = $target_table;
    local $self->{_v3_association_path} = $association_path;
    local $self->{_selecto_in_host}     = 1;

    for my $raw (@$where_list) {
        if (   ref($raw) eq 'ARRAY'
            && @$raw == 3
            && !ref( $raw->[0] )
            && $raw->[0] eq 'eq'
            && !ref( $raw->[1] )
            && defined( $raw->[1] )
            && defined( $raw->[2] )
            && !ref( $raw->[2] )
            && ref($target_columns) eq 'HASH'
            && ref( $target_columns->{ $raw->[1] } ) eq 'HASH'
            && ( $target_columns->{ $raw->[1] }{type} // '' ) =~
            /\A(?:utc_datetime|timestamptz|datetime|epoch_datetime)\z/
            && _offset_instant_bound( $raw->[2] ) )
        {
            my $cspec = $target_columns->{ $raw->[1] };
            my $pin   = {
                instant => {
                    type => $cspec->{type},
                    (
                        defined( $cspec->{storage} )
                        ? ( storage => $cspec->{storage} )
                        : ()
                    ),
                },
                value => $raw->[2],
            };
            push @target_only,
              $self->_constant_join_predicates(
                $target_alias, { $raw->[1] => $pin },
                $params,       { $raw->[1] => $cspec->{type} },
                $target_table
              );
            next;
        }
        my $expr = Selecto::Expression->from_filter_ast($raw);
        my $sql  = $self->_compile_expression( $domain, $expr, $params );
        $sql = "($sql)" if $expr->kind =~ /\A(?:and|or)\z/;
        if ( _uses_this_expr($expr) ) {
            push @correlating, $sql;
        }
        else {
            push @target_only, $sql;
        }
    }
    return ( \@target_only, \@correlating );
}

sub _uses_this_expr {
    my ($node) = @_;
    if ( blessed($node) && $node->isa('Selecto::Expression') ) {
        return 1 if $node->kind eq 'this';
        return scalar grep { _uses_this_expr($_) } @{ $node->arguments };
    }
    return scalar grep { _uses_this_expr($_) } @$node if ref($node) eq 'ARRAY';
    return 0;
}

sub _compile_v3_many_required {
    my ( $self, $domain, $path, $target_alias, $params ) = @_;
    my $reqs = $domain->{v3_required_filters};
    return () unless ref($reqs) eq 'ARRAY' && @$reqs;
    my @out;
    my $prefix = "$path.";
    local $self->{_v3_local_alias} = $target_alias;
    for my $entry (@$reqs) {
        my $ma = $entry->{many_assocs} // [];
        my $target_ap = $entry->{target_many_assoc} // ( @$ma == 1 ? $ma->[0] : undef );
        next unless defined($target_ap) && $target_ap eq $path;
        my $edge = $domain->resolve_association($path)->{association};
        local $self->{_v3_local_table} = $edge->table;
        local $self->{_v3_local_columns} =
          $self->_v3_table_columns( $domain, $edge->queryable );
        my $stripped =
          Selecto::Domain::_strip_assoc_prefix( $entry->{raw}, $prefix );
        my $expr = Selecto::Expression->from_filter_ast($stripped);
        push @out,
          '(' . $self->_compile_expression( $domain, $expr, $params ) . ')';
    }
    return @out;
}

sub _v3_extra_scope_pairs_sql {
    my ( $self, $association, $parent_alias, $target_alias ) = @_;
    my $pairs = $association->scope_pairs;
    return () unless ref($pairs) eq 'ARRAY' && @$pairs;
    my @out;
    for my $pair (@$pairs) {
        my ( $src_col, $tgt_col, $sname ) = @$pair;
        next
          if $sname eq
          'tenant';    # already paired via source_scope_key / tenant_pair_sql
        push @out,
          $self->_identity_equal_sql(
            $self->_qualified( $parent_alias, $src_col ),
            $self->_qualified( $target_alias, $tgt_col ),
            $self->_association_identity_exact(
                $association, $tgt_col, $src_col
            )
          );
    }
    return @out;
}

sub _v3_unbound_scopes_sql {
    my ( $self, $association, $target_alias, $params ) = @_;
    my $unbound = $association->unbound_target_scopes;
    return () unless ref($unbound) eq 'ARRAY' && @$unbound;
    my $engine_scopes = $self->{_selecto_scopes} // {};
    my $root          = $self->{_tenant_root};
    my $all_tenants =
      $root && $root->can('all_tenants') && $root->all_tenants ? 1 : 0;
    my $root_scopes =
      $root && $root->can('scopes') ? ( $root->scopes // {} ) : {};
    my $family_scopes =
         $root
      && $root->can('tenant_family')
      && ref( $root->tenant_family ) eq 'HASH'
      ? ( $root->tenant_family->{scopes} // {} )
      : {};
    my @out;

    for my $entry (@$unbound) {
        my ( $sname, $tgt_col ) = @$entry;
        next if $sname eq 'tenant';    # handled by _tenant_bound_sql
        if ( !exists $engine_scopes->{$sname} ) {
            next
              if exists $root_scopes->{$sname}
              || exists $family_scopes->{$sname};
            Selecto::Error->throw(
                'missing_tenant_scope',
                "required scope $sname is missing",
                { scope => $sname, column => $tgt_col }
            );
        }
        push @$params, $engine_scopes->{$sname};
        push @out,
          $self->_qualified( $target_alias, $tgt_col ) . ' = '
          . $self->placeholder( scalar @$params );
    }
    return @out;
}

sub _not_in_list_sql {
    my ( $self, $operand, $markers ) = @_;
    return "$operand NOT IN (" . join( ', ', @$markers ) . ')';
}

# Records a relation as the compiled SQL names it (dialect-quoted, with any
# schema prefix) in the current compile's relation list, and returns it.
# Dialect hooks for the comparisons whose operator a database looks up
# implicitly; PostgreSQL writes them with explicit operators.
sub _in_list_sql {
    my ( $self, $operand, $markers ) = @_;
    return "$operand IN (" . join( ', ', @$markers ) . ')';
}

sub _in_subquery_sql {
    my ( $self, $operand, $sql ) = @_;
    return "$operand IN ($sql)";
}

sub _between_sql {
    my ( $self, $value, $low, $high ) = @_;
    return "$value BETWEEN $low AND $high";
}

sub _distinct_sql {
    my ( $self, $left, $right, $not ) = @_;
    return "$left IS " . ( $not ? 'NOT ' : '' ) . "DISTINCT FROM $right";
}

sub _like_sql {
    my ( $self, $field, $marker, $ci ) = @_;
    return $ci
      ? "LOWER($field) LIKE LOWER($marker) ESCAPE '!'"
      : "$field LIKE $marker ESCAPE '!'";
}

sub _nullif_sql {
    my ( $self, $value, $null ) = @_;
    return "NULLIF($value, $null)";
}

# A relation as generated SQL names it: under the read prefix (a schema the
# host pinned) when there is one. A dialect may qualify it further
# (PostgreSQL names the schema it resolves to).
sub _relation_sql {
    my ( $self, $prefix, $table ) = @_;
    if ( defined($table)
        && $table =~ /\A([A-Za-z_][A-Za-z0-9_]*)\.([A-Za-z_][A-Za-z0-9_]*)\z/ )
    {
        return $self->_sql_name($1) . '.' . $self->_sql_name($2);
    }
    return ( defined($prefix) ? $self->_sql_name($prefix) . '.' : '' )
      . $self->_sql_name($table);
}

sub _note_relation {
    my ( $self, $sql ) = @_;
    my $sink = $self->{_selecto_relation_sink};
    $sink->{$sql} = 1 if ref($sink) eq 'HASH' && defined($sql) && !ref($sql);
    return $sql;
}

# A read without a trusted tenant names no table with a tenant, unless its domain
# is a report over all tenants (Selecto::Engine::_unbounded_read). The
# compiler asks here for each query it compiles and for each table it puts in
# the SQL, so a clause cannot reach a relation past this check. A nested query
# on a domain that the host limited to a tenant is bounded, as a root is.
sub _unbounded_read {
    my ($self)    = @_;
    my $engine    = $self->{_selecto_compile_engine};
    my @enclosing = @{ $self->{_selecto_enclosing} // [] };
    return 0 unless $engine && $engine->_unbounded_read( $enclosing[-1] );
    for my $domain (@enclosing) {
        my $field = $domain->tenant_field // next;
        return 0
          if grep { Selecto::Engine::_has_tenant_conjunct( $_, $field ) }
          Selecto::Engine::_predicates_of_host($domain);
    }
    return 1;
}

sub _assert_public_field {
    my ( $self, $field ) = @_;
    Selecto::Engine::_refuse_missing_tenant($field)
      if defined($field) && $self->_unbounded_read;
    return;
}

sub _physical_source_sql {
    my ( $self, $table ) = @_;
    if ( $self->_unbounded_read ) {
        my $root = $self->{_tenant_root};
        $self->_assert_public_field(
            Selecto::TenantLimits->tenant_tables($root)
              ->{ Selecto::Identifier::bare_table($table) } )
          if $root;
    }
    return $self->_note_relation(
        $self->_relation_sql( $self->{_read_prefix}, $table ) );
}

sub _append_values_ctes {
    my ( $self, $with_sql, $params, $domain, $sources, $physical, $cte_names,
        @paths )
      = @_;
    my ( @entries, %seen );
    for my $path (@paths) {
        my $association = $domain->resolve_association($path)->{association};
        my $rows        = $association->values;
        next unless defined $rows;
        my $table       = $association->table;
        my $fields      = $association->value_fields;
        my $field_types = $association->fields;
        my $payload =
          { rows => $rows, fields => $fields, types => $field_types };
        my $signature = Selecto::ConfiguredDomain->digest( $payload, {} );

        if ( exists $seen{ lc $table } ) {
            Selecto::Error->throw( 'invalid_query',
'inline VALUES sources with the same SQL identity must have identical declarations'
            ) unless $seen{ lc $table } eq $signature;
            next;
        }
        $seen{ lc $table } = $signature;
        $self->{_source_budget}
          ->check_tree( $payload, label => 'inline VALUES source' );
        Selecto::Error->throw( 'invalid_query',
            "query source $table conflicts with an inline values relation",
          )
          if $physical->{ lc $table }
          || $cte_names->{ lc $table }
          || grep { lc($_) eq lc($table) } keys %$sources;
        Selecto::Error->throw( 'unsupported_feature',
            'adapter does not support values relations' )
          unless $self->supports('cte');
        Selecto::Error->throw( 'invalid_domain',
            'values relation has no fields' )
          unless ref($fields) eq 'ARRAY' && @$fields;

        # Bound cells have no type of their own; without a cast the database
        # infers one (PostgreSQL: text), so integers would sort as strings.
        my %casts = map {
            my $field = $_;
            my $cast  = $self->_values_column_type_sql(
                $field_types->{$field},
                [ map { $_->{$field} } @$rows ],
            );
            defined($cast) ? ( $field => $cast ) : ();
        } @$fields;
        my @selects;
        for my $row_index ( 0 .. $#$rows ) {
            my $row = $rows->[$row_index];
            my @values;
            for my $field (@$fields) {
                my $value;
                if ( exists( $casts{$field} )
                    && lc( $field_types->{$field} ) eq 'utc_datetime' )
                {
                    $value = $self->_compile_instant_bound(
                        $domain,
                        {
                            type    => 'utc_datetime',
                            storage => $domain->field_storage("$path.$field")
                        },
                        $row->{$field},
                        $params
                    );
                }
                else {
                    push @$params, $row->{$field};
                    $value = $self->placeholder( scalar @$params );
                }
                $value = 'CAST(' . $value . ' AS ' . $casts{$field} . ')'
                  if exists $casts{$field};
                $value .= ' AS ' . $self->_sql_name($field)
                  if $row_index == 0;
                push @values, $value;
            }
            push @selects, 'SELECT ' . join( ', ', @values );
        }
        push @entries,
          $self->_sql_name($table) . ' AS ('
          . join( ' UNION ALL ', @selects ) . ')';
    }
    return $with_sql unless @entries;
    if ( length $with_sql ) {
        $with_sql =~ s/\s+\z//;
        return $with_sql . ', ' . join( ', ', @entries ) . ' ';
    }
    return 'WITH ' . join( ', ', @entries ) . ' ';
}

# Adapter-owned allowlist mapping a declared values column type to a SQL cast
# target. Types outside an adapter's allowlist stay untyped, as before.
sub _values_column_type_sql {
    my ( $self, $type, $values ) = @_;
    return undef unless defined $type;
    my $cast = $self->_values_cast_types->{ lc "$type" };
    return undef unless defined $cast;
    return ref($cast) eq 'CODE' ? $self->$cast($values) : $cast;
}

sub _values_cast_types { return {}; }

# Exact DECIMAL(38, s) target wide enough for every value in the column, for
# dialects whose bare DECIMAL has a small default scale.
# Public adapter SDK utility; callback signature is (adapter, values).
sub values_decimal_type { return shift->_values_decimal_sql(@_); }

# Public, compiler-owned extension helpers. Inputs are validated intent or
# fragments produced by this compiler; none is a caller SQL execution API.
sub compile_assignment_value {
    return Selecto::DieScope::selecto( \&compile_assignment_value,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    return shift->_compile_assignment_value(@_);
}

sub compile_foreign_key_guards {
    return Selecto::DieScope::selecto( \&compile_foreign_key_guards,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    return shift->_compile_foreign_key_guards(@_);
}

sub append_returning {
    return Selecto::DieScope::selecto( \&append_returning,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    return shift->_append_returning(@_);
}

sub related_collection_value_sql {
    return Selecto::DieScope::selecto( \&related_collection_value_sql,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    return shift->_related_collection_value_sql(@_);
}

sub rollback_transaction {
    return Selecto::DieScope::selecto( \&rollback_transaction,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    return shift->_rollback_transaction(@_);
}

sub undo_failed {
    return Selecto::DieScope::selecto( \&undo_failed,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    return shift->_undo_failed(@_);
}

# Optional native deadline strategy. undef delegates support detection to the
# bundled generic strategies; false explicitly refuses this native boundary.
sub native_query_budget_supported { return undef; }
sub configure_query_budget        { return 0; }

sub _values_decimal_sql {
    my ( $self,   $values ) = @_;
    my ( $digits, $scale )  = ( 0, 0 );
    for my $value ( grep { defined } @$values ) {
        Selecto::Error->throw( 'invalid_domain',
            'decimal values must be exact base-10 text' )
          if ref($value) || "$value" !~ /\A-?\d+(?:\.\d+)?\z/;
        my ( $whole, $fraction ) = split /\./, "$value", 2;
        $whole =~ s/\A-?0*//;
        $fraction //= '';
        $fraction =~ s/0+\z//;
        $digits = length($whole)    if length($whole) > $digits;
        $scale  = length($fraction) if length($fraction) > $scale;
    }
    Selecto::Error->throw( 'unsupported_precision',
        'decimal values exceed 38 digits' )
      if $digits + $scale > 38;
    return 'DECIMAL(38,' . $scale . ')';
}

sub _shift_placeholders {
    my ( $self, $sql, $offset ) = @_;
    return $sql unless $offset;
    return $self->_renumber_placeholders( $sql, $offset );
}

sub _renumber_placeholders {
    my ( $self, $sql, $offset ) = @_;
    return $sql;
}

sub _renumber_dollar_placeholders {
    my ( $self, $sql, $offset ) = @_;

    # Generated identifiers and format literals may themselves contain $1.
    # Only parameter tokens outside quoted SQL are shifted for nested queries.
    $sql =~ s{('(?:''|[^'])*'|"(?:""|[^"])*")|\$(\d+)}{
        defined($1) ? $1 : q{$} . ($2 + $offset)
    }gex;
    return $sql;
}

sub _expand_query {
    my ( $self, $domain, $query ) = @_;
    require Selecto::QueryBinding;
    if ( my $owner = Selecto::QueryBinding->owner($query) ) {
        Selecto::QueryBinding->validate( $owner, $query );
    }
    return $query unless @{ $query->members };

    # An entry holds its domain and query: were they freed, a later query at
    # the same address would be given this expansion.
    my $key = refaddr($domain) . ':' . refaddr($query);
    return $self->{_source_expansions}{$key}[0]
      if exists $self->{_source_expansions}{$key};
    my $budget  = $self->{_source_budget};
    my $before  = { %{ $budget->{counts} } };
    my $already = $budget->{expanded} // {};
    $budget->consume_count( 'max_expression_nodes', 1,
        label => 'named source expansions' );
    require Selecto::QueryMember;
    my $engine = Selecto::QueryBinding->owner($query)
      // $self->{_selecto_compile_engine};
    my $has_set  = @{ $query->set_operations };
    my $expanded = Selecto::QueryMember->expand( $domain,
        $has_set ? $query->_set_base_query : $query, $engine );
    $expanded = $expanded->_copy(
        set_operations => $query->set_operations,
        orders         => $query->orders,
        limit_value    => $query->limit_value,
        offset_value   => $query->offset_value
    ) if $has_set;
    $budget->check_tree(
        $expanded,
        label           => 'expanded source query',
        allowed_classes => [
            qw(Selecto::Query Selecto::Expression Selecto::Domain Selecto::Domain::Association),
            (
                $domain->isa('Selecto::Domain::Publication')
                ? qw(Selecto::Domain::Publication Selecto::Domain::Publication::Association)
                : ()
            )
        ],
        allowed_base_classes => ['Selecto::Query']
    );

    # What this cost, with any expansion inside it: a compilation that finds it
    # in _source_expansions is not charged again.
    $budget->{expanded} = {
        map {
            ( $_ => ( $already->{$_} // 0 ) +
                  $budget->{counts}{$_} -
                  ( $before->{$_} // 0 ) )
        } keys %{ $budget->{counts} }
    };
    $self->{_source_expansions}{$key} = [ $expanded, $domain, $query ];
    return $expanded;
}

sub _physical_relations {
    my ( $self, $domain, $query ) = @_;
    my ( %physical, %visited );
    my @pending = ( [ $domain, $query, {}, 0 ] );
    while ( my $entry = shift @pending ) {
        my ( $current, $intent, $dependencies, $depth ) = @$entry;
        $self->{_source_budget}->consume_count( 'max_expression_nodes', 1,
            label => 'source proof work' );
        $self->{_source_budget}
          ->limits->check_count( 'max_expression_depth', $depth,
            'invalid_query', 'source proof depth' );
        my $key =
            refaddr($current) . ':'
          . refaddr($intent) . ':'
          . join( ',', sort keys %$dependencies );
        next if $visited{$key}++;
        $intent = $self->_expand_query( $current, $intent );
        $physical{ lc $current->table } = 1
          unless $dependencies->{ lc $current->table };
        my @edges = values %{ $current->associations };

        while ( my $edge = shift @edges ) {
            $self->{_source_budget}->consume_count( 'max_expression_nodes', 1,
                label => 'association proof work' );
            $physical{ lc $edge->table } = 1 unless defined $edge->values;
            my $bridge = $edge->through;
            $physical{ lc $bridge->{table} } = 1 if $bridge;
            push @edges, values %{ $edge->associations };
        }
        my %available;
        for my $spec ( @{ $intent->ctes } ) {
            my $dependencies = $spec->{dependencies} // [];
            Selecto::Error->throw( 'invalid_query',
                'CTE dependencies must name earlier CTEs' )
              unless ref($dependencies) eq 'ARRAY'
              && !grep { ref($_) || !exists( $available{ lc $_ } ) }
              @$dependencies;
            my %authorized = map { ( lc($_) => 1 ) } @$dependencies;
            if ( $authorized{ lc $spec->{domain}->table } ) {
                my @expected =
                  sort @{ $available{ lc $spec->{domain}->table } };
                my @actual = sort keys %{ $spec->{domain}->fields };
                Selecto::Error->throw( 'invalid_query',
                    'dependent CTE domain must match the earlier projection' )
                  unless join( "\0", @expected ) eq join( "\0", @actual );
            }
            push @pending,
              map { [ $spec->{domain}, $_, \%authorized, $depth + 1 ] }
              grep { defined } @{$spec}{qw(query anchor recursive_query)};
            $available{ lc $spec->{name} } = $spec->{columns};
        }
        push @pending,
          map { [ $_->{domain}, $_->{query}, {}, $depth + 1 ] }
          ( @{ $intent->lateral_joins }, @{ $intent->subqueries } );
        push @pending, map {
            [ $_->{domain} // $current, $_->{query}, $dependencies, $depth + 1 ]
        } @{ $intent->set_operations };
        push @pending,
          map { [ @$_[ 0, 1 ], $dependencies, $depth + 1 ] }
          $intent->_quantified_sources;
    }
    return \%physical;
}

sub _query_sources {
    my ( $self, $domain, $query ) = @_;
    my %sources;
    my $domain_associations = $domain->associations;
    my $register            = sub {
        my ( $name, $fields ) = @_;
        Selecto::Error->throw( 'invalid_query', "duplicate query source $name" )
          if grep { lc($_) eq lc($name) } keys %sources;
        Selecto::Error->throw( 'invalid_query',
            "query source $name conflicts with a domain relationship" )
          if grep { lc($_) eq lc($name) } keys %$domain_associations;
        $sources{$name} = $fields;
    };
    for my $spec ( grep { defined( $_->{join} ) } @{ $query->ctes } ) {
        Selecto::Error->throw( 'invalid_query',
            "query source $spec->{name} conflicts with a domain relationship" )
          if exists $domain_associations->{ $spec->{name} };
        $register->( $spec->{name}, $self->_source_columns($spec) );
    }
    for my $spec (
        @{ $query->lateral_joins },
        @{ $query->values_sources },
        @{ $query->subqueries },
        @{ $query->function_laterals }
      )
    {
        Selecto::Error->throw( 'invalid_query',
            "query source $spec->{name} conflicts with a domain relationship" )
          if exists $domain_associations->{ $spec->{name} };
        $register->( $spec->{name}, $self->_source_columns($spec) );
    }
    for my $spec ( @{ $query->json_rowsets } ) {
        Selecto::Error->throw( 'invalid_query',
            "query source $spec->{name} conflicts with a domain relationship" )
          if exists $domain_associations->{ $spec->{name} };
        $register->(
            $spec->{name}, { map { $_ => 1 } keys %{ $spec->{columns} } }
        );
    }
    for my $spec ( @{ $query->array_rowsets } ) {
        Selecto::Error->throw( 'invalid_query',
            "query source $spec->{name} conflicts with a domain relationship" )
          if exists $domain_associations->{ $spec->{name} };
        $register->(
            $spec->{name},
            {
                value => 1,
                (
                    defined( $spec->{ordinality} )
                    ? ( $spec->{ordinality} => 1 )
                    : ()
                )
            }
        );
    }
    return \%sources;
}

# The columns of a joined query. One that holds an instant holds the instant
# itself, whatever its query shows, and says how it is shown here.
sub _source_columns {
    my ( $self, $spec ) = @_;
    my $query   = $spec->{recursive} ? $spec->{anchor} : $spec->{query};
    my @columns = @{ $spec->{columns} };
    my %columns = map { ( $_ => 1 ) } @columns;
    return \%columns unless blessed($query) && blessed( $spec->{domain} );
    my $forms = $self->_selection_forms( $spec->{domain}, $query,
        $spec->{recursive} ? $spec->{recursive_query} : () );
    for my $index ( grep { defined $forms->[$_] } 0 .. $#columns ) {
        $columns{ $columns[$index] } =
          { form => $forms->[$index], zone => $query->timezone };
    }
    return \%columns;
}

# By position, 'local' or 'instant' where a query and the operands combined
# with it select an instant, else undef.
sub _selection_forms {
    my ( $self, $domain, @queries ) = @_;
    return [ map { $_->{local} ? 'local' : $_->{instant} ? 'instant' : undef }
          @{ $self->_selected_forms( $domain, @queries ) } ];
}

# By position, whether some operands of a set operation select a true instant
# and others a time shown without its zone. The database would read those in
# the zone of its session; they all have to be instants.
sub _unlike_selections {
    my ( $self, $domain, $query ) = @_;
    my @unlike = map { $_->{instant} && keys(%$_) > 1 ? 'instant' : undef }
      @{ $self->_selected_forms( $domain, $query ) };
    return ( grep { defined } @unlike ) ? \@unlike : undef;
}

sub _selected_forms {
    my ( $self, $domain, @queries ) = @_;
    my @found;
    my @pending = map { [ $domain, $_ ] } @queries;
    while ( my $entry = shift @pending ) {
        my ( $own, $query ) = @$entry;
        push @pending,
          map { [ $_->{domain} // $own, $_->{query} ] }
          @{ $query->set_operations };

        my $selected =
          _unless_refused( sub { _selection_domain( $own, $query ) } ) // next;
        my $selections = $query->selections;

        # Only another expression than a field of the domain can name a source.
        my $sources = grep {
                 $_->kind ne 'field'
              || ref( $_->arguments->[0] )
              || index( $_->arguments->[0] // '.', '.' ) >= 0
        } @$selections;
        local $self->{_query_sources} =
          $sources
          && _unless_refused(
            sub { $self->_query_sources( $selected, $query ) } )
          || {};
        local $self->{_selecto_field_prefix};
        for my $index ( 0 .. $#$selections ) {
            $found[$index] //= {};
            my $form =
              $self->_temporal_form( $selected, $selections->[$index] ) // next;
            $found[$index]{$form} = 1;
        }
    }
    return \@found;
}

# A join's authored alias (joins.*.alias) replaces its generated one. Every
# alias of the query stays distinct, ignoring case: an authored alias equal
# to the root alias, a bridge alias or another join's is refused.
sub _authored_join_aliases {
    my ( $self, $domain, $join_aliases, $through_aliases, @paths ) = @_;
    my $authored = 0;
    for my $path (@paths) {
        my $alias = $domain->resolve_association($path)->{association}->alias;
        next unless defined $alias;
        $join_aliases->{$path} = $alias;
        $authored++;
    }
    return unless $authored;
    my %seen = ( lc( $self->_root_alias ) => 1 );
    for my $alias (
        ( map { $join_aliases->{$_} } @paths ),
        ( map { $through_aliases->{$_} } @paths )
      )
    {
        Selecto::Error->throw(
            'invalid_domain',
            "join alias $alias collides with another relation alias",
            { alias => $alias }
        ) if $seen{ lc $alias }++;
    }
    return;
}

sub _validate_query_aliases {
    my ( $self, $sources, @association_paths ) = @_;
    my %internal = ( lc( $self->_root_alias ) => 1 );
    for my $path (@association_paths) {
        $internal{ lc $self->_join_alias($path) }    = 1;
        $internal{ lc $self->_through_alias($path) } = 1;
    }
    for my $name ( sort keys %$sources ) {
        Selecto::Error->throw( 'invalid_query',
            "query source $name conflicts with an internal relation alias",
        ) if $internal{ lc $name };
    }
}

sub _compile_cte_prefix {
    my ( $self, $query, $root ) = @_;
    my $ctes = $query->ctes;
    return ( '', [] ) unless @$ctes || @{ $query->values_sources };
    Selecto::Error->throw( 'unsupported_feature',
        'adapter does not support CTEs' )
      unless $self->supports('cte');
    my ( @entries, @params );
    my $recursive = 0;
    for my $spec (@$ctes) {
        $spec->{domain} = $self->_bounded_source_domain( $root, $spec->{domain},
            ( $spec->{recursive} ? 'with_recursive_cte' : 'with_cte' )
              . " $spec->{name}" );
        my $columns = $spec->{columns};
        my @statements;
        if ( $spec->{recursive} ) {
            Selecto::TenantLimits->assert_both_arms(
                $spec->{domain},
                "query member $spec->{name}",
                @{$spec}{qw(anchor recursive_query)}
            ) if $spec->{domain}{_declared_source};
            Selecto::Error->throw( 'unsupported_feature',
                'adapter does not support recursive CTEs' )
              unless $self->supports('recursive_cte');
            $recursive = 1;
            my $forms =
              $self->_selection_forms( $spec->{domain}, $spec->{anchor},
                $spec->{recursive_query} );
            my $anchor = do {
                local $self->{_selecto_instant_selection} = $forms;
                $self->compile( $spec->{domain}, $spec->{anchor} );
            };
            my $root_alias  = 'r_' . $spec->{name};
            my $depth_limit = '';
            my $join        = $spec->{recursive_join};
            $spec->{domain}->resolve( $join->{owner_key} );
            my $related_form =
              { map { ( $columns->[$_] => $forms->[$_] ) } 0 .. $#$columns }
              ->{ $join->{related_key} };
            my $recursive_join = sub {
                my ($member_params) = @_;
                my $sql =
                    'INNER JOIN '
                  . $self->_sql_name( $spec->{name} ) . ' AS '
                  . $self->_sql_name( 'p_' . $spec->{name} ) . ' ON '
                  . $self->_identity_equal_sql(
                    $self->_join_owner_sql(
                        $spec->{domain}, $root_alias, $join->{owner_key},
                        $related_form,   $member_params
                    ),
                    $self->_qualified(
                        'p_' . $spec->{name},
                        $join->{related_key}
                    ),
                    $self->_member_pair_exact(
                        [ $spec->{domain}, $join->{owner_key} ],
                        [
                            undef,
                            $self->_exact_identity_compare
                            ? $self->_cte_column_type( $spec,
                                $join->{related_key} )
                            : undef
                        ]
                    )
                  );
                return $sql . $depth_limit;
            };
            if ( my $sink = $self->{_selecto_recursion_sink} ) {
                $sink->{undeclared} = 1 unless defined $spec->{max_depth};
                $sink->{depth}      = $spec->{max_depth}
                  if defined( $spec->{max_depth} )
                  && $spec->{max_depth} > ( $sink->{depth} // 0 );
            }
            if ( defined $spec->{max_depth} ) {
                my $max_depth = "$spec->{max_depth}";
                Selecto::Error->throw( 'invalid_query',
                    'recursive CTE max_depth must be a positive integer' )
                  unless $max_depth =~ /\A[1-9][0-9]*\z/;
                $depth_limit = ' AND '
                  . $self->_qualified( 'p_' . $spec->{name},
                    $spec->{depth_column} )
                  . ' < '
                  . $max_depth;
            }

            # ['previous', column] in the member reads the previous level's row,
            # typed from the anchor's selection in the same position.
            local $self->{_previous} = {
                alias => 'p_' . $spec->{name},
                types => $self->_selection_types(
                    $spec->{domain}, $spec->{anchor}, $columns
                ),
                forms => {
                    map { ( $columns->[$_] => $forms->[$_] ) } 0 .. $#$columns
                },
            };
            local $self->{_recursion_depth} =
              defined( $spec->{max_depth} )
              ? {
                alias  => 'p_' . $spec->{name},
                column => $spec->{depth_column}
              }
              : undef;
            my $member = $self->_compile_single(
                $spec->{domain}, $spec->{recursive_query},
                root_alias  => $root_alias,
                extra_joins => [$recursive_join],
                instants    => $forms,
            );
            push @statements, $anchor, $member;
        }
        else {
            my $join   = $spec->{join};
            my $paired = defined($join) && $self->_member_pair_exact(
                [ $root, $join->{owner_key} ],
                [
                    undef,
                    $self->_cte_column_type( $spec, $join->{related_key} )
                ]
            ) ? [ $join->{related_key} ] : [];
            local $self->{_selecto_group_bytes} =
              $self->_member_group_bytes( $spec->{query}, $columns, @$paired );
            local $self->{_selecto_instant_selection} =
              $self->_selection_forms( $spec->{domain}, $spec->{query} );
            push @statements, $self->compile( $spec->{domain}, $spec->{query} );
        }
        for my $statement (@statements) {
            Selecto::Error->throw( 'invalid_query',
                'CTE projection width does not match declared columns' )
              unless @{ $statement->columns } == @$columns;
        }
        my @parts;
        for my $statement (@statements) {
            push @parts,
              $self->_shift_placeholders( $statement->sql, scalar @params );
            push @params, @{ $statement->params };
        }
        my $body = join( ' UNION ALL ', @parts );
        push @entries,
            $self->_sql_name( $spec->{name} ) . ' ('
          . join( ', ', map { $self->_sql_name($_) } @$columns )
          . ") AS ($body)";
    }
    for my $spec ( @{ $query->values_sources } ) {
        my @rows;
        for my $row ( @{ $spec->{rows} } ) {
            my @cells;
            for my $value (@$row) {
                push @params, $value;
                my $sql  = $self->placeholder( scalar @params );
                my $type = _numeric_scalar_type($value);
                $sql = 'CAST('
                  . $sql . ' AS '
                  . $self->_values_source_cast_sql($type) . ')'
                  if defined $type;
                push @cells, $sql;
            }
            push @rows, 'SELECT ' . join( ', ', @cells );
        }
        push @rows,
            'SELECT '
          . join( ', ', map { 'NULL' } @{ $spec->{columns} } )
          . ' WHERE 1 = 0'
          unless @rows;
        push @entries,
            $self->_sql_name( $spec->{name} ) . ' ('
          . join( ', ', map { $self->_sql_name($_) } @{ $spec->{columns} } )
          . ') AS ('
          . join( ' UNION ALL ', @rows ) . ')';
    }
    return (
        'WITH '
          . ( $recursive ? 'RECURSIVE ' : '' )
          . join( ', ', @entries ) . ' ',
        \@params,
    );
}

# The cast target of a numeric cell in an inline VALUES source: INTEGER or REAL.
sub _values_source_cast_sql {
    return $_[1] eq 'INTEGER' ? 'BIGINT' : 'DOUBLE PRECISION';
}

# Declared or inferred types of a query's selections, keyed by column name.
sub _selection_types {
    my ( $self, $domain, $query, $columns ) = @_;
    my $selections = $query->selections;
    my %types;
    for my $index ( 0 .. $#$selections ) {
        my $selection = $selections->[$index];
        my $column    = $columns->[$index] // next;
        my $kind      = $selection->kind;
        if ( $kind eq 'field' ) {
            my $resolved =
              eval { $domain->resolve( $selection->arguments->[0] ) };
            $types{$column} = $resolved->{type} if $resolved;
        }
        elsif ( $kind eq 'value' ) {
            require Selecto::ValueExpression;
            $types{$column} = Selecto::ValueExpression->infer(
                $selection->arguments->[0],
                resolve =>
                  sub { return $self->_value_field_type( $domain, $_[0] ); },
            );
        }
        elsif ($kind eq 'count'
            || $kind eq 'count_field'
            || $kind eq 'count_distinct' )
        {
            $types{$column} = 'integer';
        }
    }
    return \%types;
}

# The owner's key in a join to a query's column, as an instant if that is one.
sub _join_owner_sql {
    my ( $self, $domain, $alias, $key, $form, $params ) = @_;
    return $self->_qualified( $alias, $key )
      unless defined($form) && defined $self->_field_form( $domain, $key );
    local $self->{_root_alias} = $alias;
    return $self->_instant_field_sql( $domain, $key, $params );
}

sub _source_form {
    my ( $self, $source, $column ) = @_;
    my $spec = $self->_source_column("$source.$column");
    return $spec ? $spec->{form} : undef;
}

sub _compile_cte_joins {
    my ( $self, $domain, $query, $params ) = @_;
    my @joins;
    for my $spec ( @{ $query->ctes } ) {
        my $join = $spec->{join};
        next unless defined $join;
        my $owner = $domain->resolve( $join->{owner_key} );
        Selecto::Error->throw( 'invalid_query',
            'CTE owner key must be a root field' )
          if $owner->{association};
        my $keyword = $join->{type} eq 'inner' ? 'INNER JOIN' : 'LEFT JOIN';
        push @joins,
            $keyword . ' '
          . $self->_sql_name( $spec->{name} ) . ' AS '
          . $self->_sql_name( $spec->{name} ) . ' ON '
          . $self->_derived_identity_equal_sql(
            $self->_join_owner_sql(
                $domain, $self->_root_alias, $join->{owner_key},
                $self->_source_form( $spec->{name}, $join->{related_key} ),
                $params
            ),
            $self->_qualified( $spec->{name}, $join->{related_key} ),
            $self->_member_pair_exact(
                [ $domain, $join->{owner_key} ],
                [
                    undef,
                    $self->_exact_identity_compare
                    ? $self->_cte_column_type( $spec, $join->{related_key} )
                    : undef
                ]
            )
          );
    }
    return \@joins;
}

# The declared type of a CTE's column, from the selection that produces it
# (a recursive CTE's anchor), or undef.
sub _cte_column_type {
    my ( $self, $spec, $column ) = @_;
    my $query = $spec->{recursive} ? $spec->{anchor} : $spec->{query};
    return undef unless blessed($query) && blessed( $spec->{domain} );
    return eval {
        $self->_selection_types( $spec->{domain}, $query, $spec->{columns} )
          ->{$column};
    };
}

sub _compile_values_joins {
    my ( $self, $domain, $query ) = @_;
    my @joins;
    for my $spec ( @{ $query->values_sources } ) {
        my $join = $spec->{join};
        my $sql =
            ( defined($join) ? uc( $join->{type} ) . ' JOIN ' : 'CROSS JOIN ' )
          . $self->_sql_name( $spec->{name} ) . ' AS '
          . $self->_sql_name( $spec->{name} );
        if ($join) {
            my $owner = $domain->resolve( $join->{owner_key} );
            Selecto::Error->throw( 'invalid_query',
                'VALUES owner key must be a root field' )
              if $owner->{association};
            $sql .= ' ON '
              . $self->_derived_identity_equal_sql(
                $self->_qualified( $self->_root_alias, $join->{owner_key} ),
                $self->_qualified( $spec->{name},      $join->{related_key} ),
                $self->_member_pair_exact(
                    [ $domain, $join->{owner_key} ],
                    [ undef,   undef ]
                )
              );
        }
        push @joins, $sql;
    }
    return \@joins;
}

# Every CTE, lateral and subquery source reads its own relation, so the root's
# trusted tenant boundary is carried onto a tenant-scoped source relation, or
# the source is refused with missing_tenant_scope. Declared members arrive
# bounded to their own root and are bounded here to the queries around it;
# inline sources must bring the tenant themselves. $beside are the domains that
# other parts of the statement limit to a tenant: all of them, for a source.
sub _bounded_source_domain {
    my ( $self, $root, $source, $label, $beside ) = @_;
    $beside //= $self->{_selecto_statement_limits} // [];
    my $given = refaddr($source);

    # Every query around the source counts, not only the nearest: a shared
    # table in between has no tenant of its own to pass on. One on this very
    # domain has the same limits.
    for my $outer (
        ( defined($root) ? $root : () ),
        grep {
            !( defined($root) && refaddr($_) == refaddr($root) )
            && ( defined( $_->tenant_field )
                || Selecto::TenantLimits->limits($_) )
        } @{ $self->{_selecto_enclosing} // [] },
        @$beside
      )
    {
        next
          if refaddr($outer) == refaddr($source) || refaddr($outer) == $given;
        my $declared = $source->{_declared_source};
        $source = Selecto::TenantLimits->bind_source(
            $outer, $source,
            $self->_engine_tenant,
            label  => $label,
            prefix => 1,
            inline => !$declared,
            own    => $declared
              && defined($root)
              && refaddr($outer) == refaddr($root)
        );
    }
    return $source;
}

# The domains that a statement limits to a tenant in anything it nests, at any
# depth, and in its operands. One such limit holds for every part of the
# statement but the root around them all. Undef where nothing is nested.
sub _statement_limits {
    my ( $self, $domain, $query ) = @_;
    return
      unless @{ $query->set_operations } || $query->_nests;
    my %seen;
    return [
        grep { Selecto::TenantLimits->binds($_) && !$seen{ refaddr($_) }++ }
          @{ $query->set_operations }
        ? _operand_domains( $domain, $query )
        : (),
        $self->_nested_domains( $domain, $query )
    ];
}

# The domains of what a query and its operands nest, without their own.
sub _nested_domains {
    my ( $self, $domain, $query ) = @_;
    $query = $self->_expand_query( $domain, $query ) if @{ $query->members };
    my @nested = (
        ( map { [ @{$_}[ 0, 1 ] ] } $query->_quantified_sources ),
        map {
            my $source = $_;
            map { [ $source->{domain}, $_ ] }
              grep { defined }
              map  { $source->{$_} }
              qw(query anchor recursive_query)
        } map { @{ $query->$_ } } qw(ctes lateral_joins subqueries)
    );
    return (
        (
            map { ( _operand_domains(@$_), $self->_nested_domains(@$_) ) }
              @nested
        ),
        map { $self->_nested_domains( $_->{domain} // $domain, $_->{query} ) }
          @{ $query->set_operations }
    );
}

# For each operand of a set operation, the limits in what the others nest. Its
# own sources do not limit its root, as in a query of its own.
sub _limits_beside {
    my ( $self, $domain, $query ) = @_;
    my $around   = $self->{_selecto_beside} // [];
    my @operands = (
        [ $domain, $query->_set_base_query ],
        map { [ $_->{domain} // $domain, $_->{query} ] }
          @{ $query->set_operations }
    );
    return map { $around } @operands
      unless @{ $self->{_selecto_statement_limits} // [] };
    my @nested = map {
        [ grep { Selecto::TenantLimits->binds($_) }
              $self->_nested_domains(@$_) ]
    } @operands;
    return map {
        my $own = $_;
        [ @$around, map { @{ $nested[$_] } } grep { $_ != $own } 0 .. $#nested ]
    } 0 .. $#nested;
}

# The trusted tenant of the compiling engine, for Selecto::TenantLimits. Where
# the engine's domain declares a tenant field it is in the required predicate of
# the domain that is read, and stands for no other domain's tenant column.
sub _engine_tenant {
    my ($self) = @_;
    my $engine = $self->{_selecto_compile_engine} or return;
    my $tenant = $engine->scope->{tenant} // return;
    return (
        bound => 1,
        (
            defined( $engine->domain->tenant_field )
            ? ()
            : ( tenant => $tenant )
        )
    );
}

sub _compile_subquery_joins {
    my ( $self, $domain, $query, $params ) = @_;
    my @joins;
    for my $spec ( @{ $query->subqueries } ) {
        $spec->{domain} =
          $self->_bounded_source_domain( $domain, $spec->{domain},
            "subquery_join $spec->{name}" );
        my @paired = map { $_->{right} } grep {
            $self->_member_pair_exact(
                [ $domain, $_->{left} ],
                [
                    undef,
                    $self->_exact_identity_compare
                    ? $self->_cte_column_type( $spec, $_->{right} )
                    : undef
                ]
            )
        } @{ $spec->{on} // [] };
        my $statement = do {
            local $self->{_selecto_group_bytes} =
              $self->_member_group_bytes( $spec->{query}, $spec->{columns},
                @paired );
            local $self->{_selecto_instant_selection} =
              $self->_selection_forms( $spec->{domain}, $spec->{query} );
            $self->compile( $spec->{domain}, $spec->{query} );
        };
        Selecto::Error->throw( 'invalid_query',
            'subquery projection must match declared columns' )
          unless @{ $statement->columns } == @{ $spec->{columns} }
          && join( "\0", @{ $statement->columns } ) eq
          join( "\0", @{ $spec->{columns} } );
        my $body =
          $self->_shift_placeholders( $statement->sql, scalar @$params );
        push @$params, @{ $statement->params };
        my @on;
        for my $condition ( @{ $spec->{on} } ) {
            my $owner = $domain->resolve( $condition->{left} );
            Selecto::Error->throw( 'invalid_query',
                'subquery owner key must be a root field' )
              if $owner->{association};
            push @on,
              $self->_derived_identity_equal_sql(
                $self->_join_owner_sql(
                    $domain,
                    $self->_root_alias,
                    $condition->{left},
                    $self->_source_form( $spec->{name}, $condition->{right} ),
                    $params
                ),
                $self->_qualified( $spec->{name}, $condition->{right} ),
                $self->_member_pair_exact(
                    [ $domain, $condition->{left} ],
                    [
                        undef,
                        $self->_exact_identity_compare
                        ? $self->_cte_column_type( $spec, $condition->{right} )
                        : undef
                    ]
                )
              );
        }
        push @joins,
            uc( $spec->{type} )
          . ' JOIN ('
          . $body . ') AS '
          . $self->_sql_name( $spec->{name} ) . ' ON '
          . join( ' AND ', @on );
    }
    return \@joins;
}

sub _compile_function_laterals {
    my ( $self, $query, $params ) = @_;
    my $plans = $query->function_laterals;
    return [] unless @$plans;
    Selecto::Error->throw( 'unsupported_feature',
        'adapter does not support function lateral sources' )
      unless $self->supports('lateral_join');
    my @joins;
    for my $spec (@$plans) {
        my @arguments =
          map { push @$params, $_; $self->placeholder( scalar @$params ) }
          @{ $spec->{arguments} };
        push @joins,
            uc( $spec->{type} )
          . ' JOIN LATERAL '
          . $self->_sql_name( $spec->{function} ) . '('
          . join( ', ', @arguments ) . ') AS '
          . $self->_sql_name( $spec->{name} ) . ' ('
          . join( ', ', map { $self->_sql_name($_) } @{ $spec->{columns} } )
          . ')'
          . ( $spec->{type} eq 'cross' ? '' : ' ON TRUE' );
    }
    return \@joins;
}

# A correlation is a condition on the child's own rows, which a compound
# query has no single place for.
sub _compile_lateral_child {
    my ( $self, $spec, $query, $correlations ) = @_;
    unless ( @{ $query->set_operations } ) {
        return $self->_compile_single(
            $spec->{domain}, $query,
            root_alias       => 'l_' . $spec->{name},
            extra_predicates => $correlations
        );
    }
    Selecto::Error->throw( 'invalid_query',
        'a correlated lateral query cannot contain set operations' )
      if @$correlations;
    return $self->compile( $spec->{domain}, $query );
}

# A correlation of times that are stored unlike, as instants, or undef.
sub _lateral_instants {
    my ( $self, $child_domain, $child, $domain, $parent ) = @_;
    my @forms = (
        $self->_field_form( $child_domain, $child ),
        $self->_field_form( $domain,       $parent )
    );
    return
      if grep( { !defined } @forms )
      || !grep { $_ eq 'local' || $_ eq 'instant' } @forms;
    my ( $left, $right ) = map {
        my ( $own, $key ) = @$_;
        join ':', $own->resolve($key)->{type}, $own->field_storage($key) // ''
    } [ $child_domain, $child ], [ $domain, $parent ];
    return if $left eq $right;
    my ( $outer, $sources ) = ( $self->_root_alias, $self->{_query_sources} );
    return sub {
        my ($params) = @_;
        my $child_sql =
          $self->_instant_field_sql( $child_domain, $child, $params );
        local $self->{_root_alias}    = $outer;
        local $self->{_query_sources} = $sources;
        return $child_sql . ' = '
          . $self->_instant_field_sql( $domain, $parent, $params );
    };
}

sub _compile_lateral_joins {
    my ( $self, $domain, $query, $params ) = @_;
    my $laterals = $query->lateral_joins;
    return [] unless @$laterals;
    Selecto::Error->throw( 'unsupported_feature',
        'adapter does not support lateral joins' )
      unless $self->supports('lateral_join');
    my @joins;
    for my $spec (@$laterals) {
        $spec->{domain} =
          $self->_bounded_source_domain( $domain, $spec->{domain},
            "lateral_join $spec->{name}" );
        my $child_alias = 'l_' . $spec->{name};
        my @correlations;
        for my $child ( sort keys %{ $spec->{correlations} } ) {
            my $parent       = $spec->{correlations}{$child};
            my $child_field  = $spec->{domain}->resolve($child);
            my $parent_field = $domain->resolve($parent);
            Selecto::Error->throw( 'invalid_query',
                'lateral correlations require root fields' )
              if $child_field->{association} || $parent_field->{association};
            push @correlations,
              $self->_lateral_instants( $spec->{domain},
                $child, $domain, $parent ) // $self->_identity_equal_sql(
                $self->_qualified( $child_alias,       $child ),
                $self->_qualified( $self->_root_alias, $parent ),
                $self->_member_pair_exact(
                    [ $domain,         $parent ],
                    [ $spec->{domain}, $child ]
                )
                );
        }
        my $paired = grep {
            $self->_member_pair_exact( [ $domain, $spec->{correlations}{$_} ],
                [ $spec->{domain}, $_ ] )
        } keys %{ $spec->{correlations} };
        my $statement = do {
            local $self->{_selecto_group_bytes} =
              $self->_member_group_bytes( $spec->{query}, undef,
                $paired ? ('lateral') : () );
            local $self->{_selecto_instant_selection} =
              $self->_selection_forms( $spec->{domain}, $spec->{query} );
            $self->_compile_lateral_child( $spec, $spec->{query},
                \@correlations );
        };
        Selecto::Error->throw( 'invalid_query',
            'lateral projection width does not match declared columns' )
          unless @{ $statement->columns } == @{ $spec->{columns} };
        my $sql =
          $self->_shift_placeholders( $statement->sql, scalar @$params );
        push @$params, @{ $statement->params };
        my $keyword =
            $spec->{type} eq 'cross' ? 'CROSS JOIN LATERAL'
          : $spec->{type} eq 'inner' ? 'INNER JOIN LATERAL'
          :                            'LEFT JOIN LATERAL';
        push @joins,
            $keyword . ' ('
          . $sql . ') AS '
          . $self->_sql_name( $spec->{name} ) . ' ('
          . join( ', ', map { $self->_sql_name($_) } @{ $spec->{columns} } )
          . ')'
          . ( $spec->{type} eq 'cross' ? '' : ' ON TRUE' );
    }
    return \@joins;
}

sub _compile_json_rowsets {
    my ( $self, $domain, $query, $params ) = @_;
    my $rowsets = $query->json_rowsets;
    return [] unless @$rowsets;
    Selecto::Error->throw( 'unsupported_feature',
        'adapter does not support JSON rowsets' )
      unless $self->supports('json_rowset');
    return [ map { $self->_compile_json_rowset_join( $domain, $_, $params ) }
          @$rowsets ];
}

sub _compile_json_rowset_join {
    my ( $self, $domain, $spec, $params ) = @_;
    Selecto::Error->throw( 'unsupported_feature',
        'JSON rowsets are not supported by this SQL dialect' );
}

sub _compile_array_rowsets {
    my ( $self, $domain, $query, $params ) = @_;
    my $rowsets = $query->array_rowsets;
    return [] unless @$rowsets;
    Selecto::Error->throw( 'unsupported_feature',
        'adapter does not support array rowsets' )
      unless $self->supports('array_rowset');
    return [
        map {
            my $spec = $_;
            $self->_array_element_type( $domain, $spec->{source_field},
                'array rowset source' );
            $self->_compile_array_rowset_join(
                $spec,
                $self->_compile_expression(
                    $domain,
                    Selecto::Expression->field( $spec->{source_field} ),
                    $params
                ),
            );
        } @$rowsets
    ];
}

sub _compile_array_rowset_join {
    Selecto::Error->throw( 'unsupported_feature',
        'array rowsets are not supported by this SQL dialect' );
}

my %ARRAY_ELEMENT_TYPE =
  map { $_ => 1 } qw(string integer decimal boolean date uuid);

# The declared element type of an array field; array SQL binds values with it.
sub _array_element_type {
    my ( $self, $domain, $path, $label ) = @_;
    my $resolved = $domain->resolve($path);
    Selecto::Error->throw(
        'invalid_query',
        "$label must be an array field",
        { field => "$path" }
    ) unless lc( $resolved->{type} // '' ) eq 'array';
    my $items = $domain->_field_metadata_view($path)->{items};
    Selecto::Error->throw(
        'invalid_query',
        "$label must declare its element type (items)",
        { field => "$path" }
    ) unless defined($items) && !ref($items) && $ARRAY_ELEMENT_TYPE{$items};
    return "$items";
}

sub _compile_array_predicate {
    Selecto::Error->throw( 'unsupported_feature',
        'array predicates are not supported by this SQL dialect' );
}

# Public structured comparison API; all SQL and driver representation stay
# inside the adapter boundary. JSON-backed arrays preserve array order.
sub _compile_structured_compare {
    my ( $self, $domain, $expression, $params ) = @_;
    my ( $operand, $operator, $value ) = @{ $expression->arguments };
    my $field = $operand->arguments->[0];
    my $type  = $domain->resolve($field)->{type};
    Selecto::Error->throw( 'invalid_query',
        'structured comparison requires a JSON or array field' )
      unless $type =~ /\A(?:jsonb?|array)\z/;
    Selecto::Error->throw(
        'query_rule_not_evaluable',
        'structured comparison is unavailable on this adapter',
        { reason => 'structured_comparison_unsupported' }
    ) unless $self->name eq 'postgresql' || $self->name eq 'sqlite';
    Selecto::Error->throw( 'invalid_query',
        'unsupported structured comparator' )
      unless $operator =~ /\A(?:eq|neq|in|not_in)\z/;
    my @values =
      $operator =~ /in\z/
      ? (
        ref($value) eq 'ARRAY'
          && @$value ? @$value : Selecto::Error->throw(
            'invalid_query', 'structured membership requires values'
          )
      )
      : ($value);

    if ( !defined($value) && $operator =~ /\A(?:eq|neq)\z/ ) {
        return $self->_compile_expression( $domain, $operand, $params )
          . ( $operator eq 'eq' ? ' IS NULL' : ' IS NOT NULL' );
    }
    my @comparisons;
    for my $item (@values) {
        my $left = $self->_compile_expression( $domain, $operand, $params );
        my $right;
        if ( !defined($item) ) {
            push @$params, undef;
            $right = $self->placeholder( scalar @$params );
        }
        elsif ( $self->name eq 'postgresql' && $type eq 'array' ) {

            # PostgreSQL infers the parameter's exact array type from the
            # governed column. Serialize data using its array text format;
            # no SQL type or cast comes from a caller or needs guessed items.
            my $encode;
            $encode = sub {
                my ($v) = @_;
                return '{' . join( ',', map { $encode->($_) } @$v ) . '}'
                  if ref($v) eq 'ARRAY';
                return 'NULL' unless defined $v;
                $v = $v ? 'true' : 'false' if JSON::PP::is_bool($v);
                Selecto::Error->throw( 'invalid_query',
                    'structured array members must be literals' )
                  if ref($v);
                my $s = "$v";
                $s =~ s/(["\\])/\\$1/g;
                return '"' . $s . '"';
            };
            Selecto::Error->throw( 'invalid_query',
                'structured array comparison requires an array' )
              unless ref($item) eq 'ARRAY';
            push @$params, $encode->($item);
            $right = $self->placeholder( scalar @$params );
        }
        else {
            push @$params,
              Cpanel::JSON::XS->new->canonical->allow_nonref->encode($item);
            $right = $self->placeholder( scalar @$params );
            if ( $self->name eq 'postgresql' ) {
                $left  = 'CAST(' . $left . ' AS JSONB)';
                $right = 'CAST(' . $right . ' AS JSONB)';
            }
        }
        my $negative = $operator eq 'neq' || $operator eq 'not_in';
        if ( $self->name eq 'sqlite' ) {
            Selecto::Error->throw( 'unsupported_feature',
                'SQLite JSON functions are unavailable' )
              unless $self->_json_available;
            push @comparisons,
                ( $negative ? 'NOT ' : '' )
              . 'selecto_json_equal('
              . $left . ','
              . $right . ')';
        }
        else {
            push @comparisons, $left . ( $negative ? ' <> ' : ' = ' ) . $right;
        }
    }
    return
      '('
      . join( $operator eq 'not_in' ? ' AND ' : ' OR ', @comparisons ) . ')';
}

sub _compile_json_contains {
    Selecto::Error->throw( 'unsupported_feature',
        'JSON containment is not supported by this SQL dialect' );
}

# ROLLUP, CUBE and GROUPING SETS are separate capabilities: an adapter that
# lacks one refuses the query rather than grouping it differently.
sub _require_grouping_mode {
    my ( $self, $query ) = @_;
    my $mode = $query->grouping_mode;
    return if $mode eq 'plain' || $self->supports($mode);
    Selecto::Error->throw(
        'unsupported_feature',
        {
            rollup        => 'adapter does not support rollups',
            cube          => 'adapter does not support cubes',
            grouping_sets => 'adapter does not support grouping sets',
        }->{$mode},
        { feature => $mode }
    );
}

# A dimension inside GROUPING SETS. It must not bind parameters of its own
# there, because one dimension appears in several sets.
sub _grouping_set_member_sql {
    my ( $self, $domain, $expression, $byte_groups ) = @_;
    my @bound;
    my $sql = $self->_compile_group_expression( $domain, $expression, \@bound,
        $byte_groups );
    Selecto::Error->throw( 'unsupported_feature',
        'a grouping-set dimension with bound values must also be selected' )
      if @bound;
    return $sql;
}

# The output position of a GROUPING() over every group, in group order.
sub _rollup_marker_position {
    my ( $selections, $groups, $positions ) = @_;
    return undef unless @$groups > 1;
    my $groups_key = _value_key($groups);
    for my $selection (@$selections) {
        next unless $selection->kind eq 'grouping';
        next unless _value_key( $selection->arguments->[0] ) eq $groups_key;
        return $positions->{ _expression_key($selection) };
    }
    return undef;
}

sub _single_rollup_grouping_position {
    my ( $selections, $groups, $positions ) = @_;
    return undef unless @$groups == 1;
    my $group_key = _expression_key( $groups->[0] );
    for my $selection (@$selections) {
        next unless $selection->kind eq 'grouping';
        my $arguments = $selection->arguments->[0];
        next unless ref($arguments) eq 'ARRAY' && @$arguments == 1;
        next unless _expression_key( $arguments->[0] ) eq $group_key;
        return $positions->{ _expression_key($selection) };
    }
    return undef;
}

# A host's hand-built statement, which no compile vouches for. A read path takes
# only a read: one statement, by its first word, and the transaction it runs in
# then refuses what that statement would write. Otherwise it runs exactly as written.
sub _hand_built {
    my ($statement) = @_;
    return
         blessed($statement)
      && $statement->can('relations')
      && !defined( $statement->relations ) ? 1 : 0;
}

sub _admit_hand_built {
    my ( $self, $statement ) = @_;
    $self->_assert_connection_usable;
    return if !_hand_built($statement) || $self->{_sqlite_query_unsafe};
    my $sql    = _hand_built_text( $statement->sql // '' );
    my $refuse = sub {
        Selecto::Error->throw(
            'query_rule_not_evaluable',
"a hand-built statement on a read path must be one provable read: $_[0]",
            { reason => 'hand_built_not_a_read' }
        );
    };
    ( my $text = $sql ) =~ s/[\s;]+\z//;
    $refuse->('it holds more than one statement') if index( $text, ';' ) >= 0;
    $refuse->(
'it does not begin with SELECT, WITH, VALUES, TABLE, SHOW, EXPLAIN or DESCRIBE'
      )
      unless _hand_built_start($text) =~
      /\A(?:SELECT|WITH|VALUES|TABLE|SHOW|EXPLAIN|DESCRIBE|DESC)\b/i;
    my $reason = $self->_hand_built_refusal($sql);
    $refuse->($reason) if defined $reason;
    return;
}

# The text with its string literals blanked, so that a word in one is not taken for
# SQL: but only where there is one way to read them. A comment, a backslash, a dollar
# quote or a bracket could begin or end one differently for the server, and then the
# text stands whole, words in literals and all: no lexer has to agree with the server.
sub _hand_built_text {
    my ($sql) = @_;
    return $sql unless _hand_built_one_reading($sql);
    ( my $text = $sql ) =~
      s/('[^']*')|("[^"]*"|`[^`]*`)/defined($1) ? "\x01" : $2/ge;
    return index( $text, q{'} ) >= 0 ? $sql : $text;
}

sub _hand_built_one_reading {
    return $_[0] =~ m{/\*|--|\#|\\|\[|\$(?!\d)} ? 0 : 1;
}

# What a statement that begins WITH goes on to do: the word after its list, with every
# parenthesis taken out. Undef if the list cannot be followed.
sub _hand_built_main {
    my ($text) = @_;
    1 while $text =~ s/\([^()]*\)/ /g;
    my $name =
      qr/(?:"[^"]*"|`[^`]*`|\w+)\s*AS\s*(?:(?:NOT\s+)?MATERIALIZED\s*)?/i;
    return $text =~ /\AWITH\s+(?:RECURSIVE\s+)?$name(?:,\s*$name)*(\w+|\)|\z)/i
      ? $1
      : undef;
}

# Past any comments and opening parentheses.
sub _hand_built_start {
    my ($text) = @_;
    1 while $text =~
      s{\A\s*(?:--[^\n]*(?:\n|\z)|\#[^\n]*(?:\n|\z)|/\*(?:[^*]|\*(?!/))*\*/)}{};
    $text =~ s/\A[\s(]+//;
    return $text;
}

# Dialect hook: why this text cannot be proved a read here (undef: it can).
sub _hand_built_refusal { return undef; }

# Where nothing can stop a write (a host's transaction on MySQL, MariaDB and DuckDB)
# what a statement would do has to be known first, and a hand-built read then runs as
# written. _admit_hand_built leaves three ways to write there: EXPLAIN ANALYZE runs what
# it explains, one that begins WITH can go on to write, and any can take a sequence's
# next value, comments or not. A function the host wrote is the host's, as a view's is.
sub _refuse_hand_built_write {
    my ( $self, $statement ) = @_;
    return unless _hand_built($statement);
    my $sql      = $statement->sql;
    my $text     = _hand_built_text($sql);
    my $sequence = qr/\b(?:NEXTVAL|SETVAL)["`]?\s*\(|\bNEXT\s+VALUE\s+FOR\b/i;
    my $refuse   = sub {
        Selecto::Error->throw(
            'query_rule_not_evaluable',
'a hand-built statement that may write cannot run inside a host transaction here',
            { reason => 'hand_built_in_host_transaction' }
        );
    };
    $refuse->()
      if $text =~ $sequence
      || ( $text =~ s{/\*.*?\*/|--[^\n]*|\#[^\n]*}{ }gsr ) =~ $sequence;
    my $start    = _hand_built_start($sql);
    my $analyzed = $start =~
s/\A(?:EXPLAIN|DESCRIBE|DESC)\s+ANALY[SZ]E\b\s*(?:FORMAT\s*=\s*\w+\s*)?//i;
    return
      if !$analyzed
      && $start =~ /\A(?:EXPLAIN|DESCRIBE|DESC|SHOW|SELECT|VALUES|TABLE)\b/i;
    $refuse->() if $self->_hand_built_may_write( $start, $statement );
    return;
}

# Whether this text, past any EXPLAIN ANALYZE, may write. This stops honest mistakes: a statement that begins with a writing word, or a WITH that goes on to one.
sub _hand_built_may_write {
    my ( $self, $sql ) = @_;
    my $start = _hand_built_start(
        _hand_built_text($sql) =~ s{/\*.*?\*/|--[^\n]*|\#[^\n]*}{ }gsr );
    return 0 if $start eq '' || $start =~ /\A(?:SELECT|VALUES|TABLE)\b/i;
    return 1 unless $start =~ /\AWITH\b/i;
    return ( _hand_built_main($start) // '' ) =~
      /\A(?:INSERT|UPDATE|DELETE|REPLACE|MERGE|TRUNCATE)\z/i ? 1 : 0;
}

sub execute_query {
    return Selecto::DieScope::selecto( \&execute_query,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $statement, %options ) = @_;
    local $self->{_selecto_db_context} =
      exists( $options{db_context} )
      ? Selecto::DBContext->validate( $self, $options{db_context} )
      : $self->{_selecto_db_context};
    $self->_assert_connection_usable;
    $self->_execution_db_context;
    $self->_admit_hand_built($statement);
    my ( $sth, $rows );
    my $ok = eval {

 # (Without RaiseError a failure is only a return value: never an empty answer.)
        $sth = $self->{dbh}->prepare( $self->_query_transport_sql($statement) )
          or die _dbi_error( $self->{dbh}, 'query could not be prepared' );
        defined( $self->_execute_statement( $sth, $statement->params ) )
          or die _dbi_error( $sth, 'query execution failed' );
        my @types = $self->_column_types($sth);
        $rows = $sth->fetchall_arrayref;
        die _dbi_error( $sth, 'query fetch failed' )
          if !$rows || eval { $sth->err };
        $self->_decode_rows( $rows, \@types );
        1;
    };
    my $error   = $ok ? undef : $self->normalize_error($@);
    my $cleanup = Selecto::Stream::_finish_statement( $sth, $self->{dbh} );
    die $error   if defined $error;
    die $cleanup if defined $cleanup;
    return { columns => $statement->columns, rows => $rows };
}

# Decodes fetched rows in place, cell for cell as _decode would. An adapter
# whose _decode is the identity skips the walk entirely; adapters may
# override this with a column-wise version that gives the same results.
sub _decode_rows {
    my ( $self, $rows, $types ) = @_;
    return if $self->can('_decode') == \&_decode;
    for my $row (@$rows) {
        $row->[$_] = $self->_decode( $row->[$_], $types->[$_] ) for 0 .. $#$row;
    }
    return;
}

sub bounded_stream_supported {
    return Selecto::DieScope::selecto( \&bounded_stream_supported,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ($self) = @_;

    # SQLite steps its VM while fetching; other drivers must provide an
    # adapter-owned implementation rather than relying on RowCacheSize.
    return $self->name eq 'sqlite' && eval { $self->dbh->isa('DBI::db') }
      ? 1
      : 0;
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
    $self->_assert_connection_usable;
    $self->_execution_db_context;
    Selecto::Error->throw( 'unsupported_feature',
        'adapter does not support streaming' )
      unless $self->supports('stream');
    Selecto::Error->throw( 'invalid_stream',
        'stream_query requires a Selecto statement' )
      unless blessed($statement) && $statement->isa('Selecto::Statement');
    $self->_admit_hand_built($statement);
    Selecto::Error->throw( 'unsupported_feature',
        'adapter cannot bound driver result buffering' )
      if $options{bounded} && !$self->bounded_stream_supported;
    my $fetch_size = $options{fetch_size} // 500;
    Selecto::Error->throw( 'invalid_stream',
        'fetch_size must be a positive integer' )
      unless defined($fetch_size)
      && !ref($fetch_size)
      && "$fetch_size" =~ /\A[1-9]\d*\z/;
    my ( $sth, @types );
    my $ok = eval {
        $sth = $self->{dbh}->prepare( $self->_query_transport_sql($statement) )
          or die _dbi_error( $self->{dbh}, 'query could not be prepared' );
        eval { $sth->{RowCacheSize} = int($fetch_size) };
        defined( $self->_execute_statement( $sth, $statement->params ) )
          or die _dbi_error( $sth, 'query execution failed' );
        @types = $self->_column_types($sth);
        1;
    };
    unless ($ok) {
        my $error = $self->normalize_error($@);
        Selecto::Stream::_finish_statement( $sth, $self->{dbh} );
        die $error;
    }
    return Selecto::Stream->new(
        sth             => $sth,
        dbh             => $self->{dbh},
        columns         => $statement->columns,
        types           => \@types,
        decode          => $self->_stream_decoder(%options),
        normalize_error => sub { return $self->normalize_error( $_[0] ); },
    );
}

# Dialect hook: the per-cell decoder a stream applies.
sub _stream_decoder {
    my ($self) = @_;
    return Selecto::DieScope::library_callback(
        sub { return $self->_decode(@_); } );
}

sub _query_transport_sql { return $_[0]->_statement_sql( $_[1]->sql ); }

# Dialect hook: the text sent for one library statement (reads, streams,
# writes, probes and re-reads). The default sends it unchanged.
sub _statement_sql     { return $_[1]; }
sub _execute_statement { return $_[1]->execute( @{ $_[2] } ); }

sub preview_write {
    return Selecto::DieScope::selecto( \&preview_write,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $command ) = @_;
    $self->_assert_connection_usable;
    Selecto::Write::Capabilities->preflight( $self, $command );
    $self->_validate_write_cardinality($command);
    my $statement = $self->_compile_write($command);
    return {
        sql    => $statement->{sql},
        params => [ @{ $statement->{params} } ],
        (
            ref( $statement->{logical_params} ) eq 'ARRAY'
            ? ( logical_params => [ @{ $statement->{logical_params} } ] )
            : ()
        )
    };
}

sub _admit_plan_storage { return; }

# Broad-write selection can retain physical identities rather than rebinding
# logical keys whose driver rendering may be inexact.
sub _write_uses_physical_ids { return 0; }

# Execution requires the engine's authorization for the exact object; see
# Selecto::Write::Authorization. The *_unsafe variants skip domain governance
# and exist for trusted internal tooling and adapter tests only.
sub execute_write {
    return Selecto::DieScope::selecto( \&execute_write,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $command, $authorization ) = @_;
    $self->_assert_connection_usable;
    Selecto::Write::Authorization->require_for( $command, $authorization );

    # The engine issues an authorization only for an object it has just
    # preflighted against this adapter, so the authorized path does not
    # walk it again. execute_write_unsafe keeps its own preflight.
    local $self->{_selecto_preflighted_write} = refaddr($command);
    return $self->execute_write_unsafe($command);
}

sub execute_batch {
    return Selecto::DieScope::selecto( \&execute_batch,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $batch, $authorization ) = @_;
    $self->_assert_connection_usable;
    Selecto::Write::Authorization->require_for( $batch, $authorization );
    return $self->execute_batch_unsafe($batch);
}

sub execute_graph {
    return Selecto::DieScope::selecto( \&execute_graph,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $graph, $authorization ) = @_;
    $self->_assert_connection_usable;
    Selecto::Write::Authorization->require_for( $graph, $authorization );
    return $self->execute_graph_unsafe($graph);
}

sub execute_transaction {
    return Selecto::DieScope::selecto( \&execute_transaction,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $request, $authorization ) = @_;
    $self->_assert_connection_usable;
    Selecto::Write::Authorization->require_for( $request, $authorization );
    Selecto::Error->throw( 'invalid_write',
        'transaction work requires engine authority' )
      unless blessed($request)
      && $request->isa('Selecto::Write::Transaction')
      && ref( $request->{work} ) eq 'CODE';
    if ( $self->transaction_mode eq 'external' ) {
        Selecto::Error->throw( 'invalid_adapter',
            'protected rules require an open host transaction' )
          unless $self->_transaction_open;
        my $external = $request->{work};
        return $self->_savepoint_transaction($external);
    }
    my $work = $request->{work};
    return $self->_transaction($work);
}

sub execute_write_unsafe {
    return Selecto::DieScope::selecto( \&execute_write_unsafe,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $command ) = @_;
    $self->_assert_connection_usable;
    my $preflighted = $self->{_selecto_preflighted_write};
    Selecto::Write::Capabilities->preflight( $self, $command )
      unless defined($preflighted)
      && ref($command)
      && $preflighted == refaddr($command);
    $self->_validate_write_cardinality($command);
    my $compiled = $self->_compile_write($command);

    # Only the library's own statements run inside this transaction: no host
    # callback sees the handle before it ends. A dialect may therefore open
    # and end it without DBI's bookkeeping (see _begin_transaction).
    local $self->{_selecto_library_transaction}      = 1;
    local $self->{_selecto_row_revision_transaction} = exists(
        ( $command->metadata->{__selecto_row_revision} // {} )->{columns} );
    return $self->_transaction(
        sub {
            return $self->_execute_compiled_write_in_transaction( $command,
                $compiled );
        }
    );
}

sub execute_batch_unsafe {
    return Selecto::DieScope::selecto( \&execute_batch_unsafe,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $batch ) = @_;
    $self->_assert_connection_usable;
    Selecto::Write::Capabilities->preflight( $self, $batch );
    my @commands = @{ $batch->commands };
    $self->_validate_write_cardinality($_) for @commands;
    my @compiled = map { $self->_compile_write($_) } @commands;
    local $self->{_selecto_row_revision_transaction} = grep {
        exists( ( $_->metadata->{__selecto_row_revision} // {} )->{columns} )
    } @commands;
    return $self->_transaction(
        sub {
            $self->_admit_plan_storage( \@commands );
            my $checks =
              ( $self->{_selecto_batch_checks} // {} )->{ refaddr($batch) };
            my @results;
            for my $i ( 0 .. $#commands ) {
                my $engine = $checks && $checks->[$i];
                my ( $command, $after ) =
                    $engine
                  ? $engine->_around_batch_write( $commands[$i] )
                  : $commands[$i];
                my $result =
                  $self->_execute_compiled_write_in_transaction( $command,
                    $command == $commands[$i]
                    ? $compiled[$i]
                    : $self->_compile_write($command) );
                push @results, $after ? $after->($result) : $result;
            }
            return \@results;
        }
    );
}

sub execute_graph_unsafe {
    return Selecto::DieScope::selecto( \&execute_graph_unsafe,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $graph ) = @_;
    $self->_assert_connection_usable;
    Selecto::Write::Capabilities->preflight( $self, $graph );
    local $self->{_selecto_row_revision_transaction} = grep {
        exists( ( $_->{command}->metadata->{__selecto_row_revision} // {} )
            ->{columns} )
          || ( $_->{reference_only}
            && $_->{command}->metadata->{__selecto_row_revision} )
    } @{ $graph->nodes };
    $self->_validate_write_cardinality( $_->{command} ) for @{ $graph->nodes };
    $self->_validate_write_cardinality( $_->{cleanup} )
      for @{ $graph->{_governed_owned_sets} // [] };
    Selecto::Error->throw( 'invalid_write_graph',
        'execute_graph requires a Selecto::Write::Graph' )
      unless blessed($graph) && $graph->isa('Selecto::Write::Graph');
    Selecto::Error->throw( 'write_capability_missing',
        'adapter does not support write graphs' )
      unless $self->write_capabilities->{write_graph};

    my $work = sub {
        $self->_admit_plan_storage(
            [
                map  { $_->{command} }
                grep { !$_->{reference_only} } @{ $graph->nodes }
            ],
            [ map { $_->{cleanup} } @{ $graph->{_governed_owned_sets} // [] } ]
        );
        $self->_admit_graph_storage($graph)
          if $self->can('_admit_graph_storage');
        my %results;
        my @nodes = @{ $graph->nodes };

     # What the catalog says about a table's columns is read once for the graph.
        local $self->{_selecto_insert_storage} = {};
        my $pg_merge_major = 0;
        if ( $self->name eq 'postgresql' ) {
            require Selecto::PostgreSQL::Merge;
            $pg_merge_major = Selecto::PostgreSQL::Merge->server_major($self);
        }
        my $materialize_node = sub {
            my ($node)      = @_;
            my $operation   = $node->{command}->operation;
            my $assignments = $node->{command}->assignments;
            my @scopes = grep { defined } ( $node->{command}->scope_predicate );
            my @upsert_owners;
            for my $binding ( @{ $node->{bindings} } ) {
                my $source = $results{ $binding->{from} };
                Selecto::Error->throw( 'invalid_write_graph',
                    "graph binding source $binding->{from} is unavailable" )
                  unless $source;
                my $values = $source->values;
                Selecto::Error->throw( 'invalid_write_graph',
"graph binding value $binding->{from}.$binding->{key} is unavailable"
                ) unless exists $values->{ $binding->{key} };
                my $field        = $binding->{field};
                my $parent_value = $values->{ $binding->{key} };

                if ( $operation eq 'update' || $operation eq 'delete' ) {
                    Selecto::Error->throw(
                        'write_field_not_writable',
"graph child cannot reassign its parent binding field $field",
                        { field => $field, graph_node => $node->{id} },
                    ) if exists $assignments->{$field};
                    push @scopes, _key_comparison( $field, $parent_value );
                    next;
                }
                if ( $operation eq 'upsert' ) {
                    my $metadata = $node->{command}->metadata;
                    my $conflict = $metadata->{conflict_target};
                    Selecto::Error->throw(
                        'invalid_write_graph',
"graph child upsert conflict target must include its parent binding field $field",
                        { field => $field, graph_node => $node->{id} },
                      )
                      unless ref($conflict) eq 'ARRAY'
                      && ( grep( { !ref($_) && $_ eq $field } @$conflict )
                        || $self->name =~ /\A(?:sqlite|postgresql)\z/ );
                    push @upsert_owners, $field
                      if $self->name =~ /\A(?:sqlite|postgresql)\z/;
                    my $updates = $metadata->{upsert_update_fields};
                    Selecto::Error->throw(
                        'write_field_not_writable',
"graph child upsert cannot update its parent binding field $field",
                        { field => $field, graph_node => $node->{id} },
                      )
                      if ref($updates) eq 'ARRAY'
                      && grep { !ref($_) && $_ eq $field } @$updates;
                }
                $assignments->{$field} = $parent_value;
                push @scopes,
                  Selecto::Expression->eq(
                    Selecto::Expression->field( $binding->{scope_field} ),
                    Selecto::Expression->literal($parent_value),
                  ) if defined $binding->{scope_field};
            }

     # Only a stored child that the association takes may be changed or deleted.
            push @scopes, _fixed_limits($node), map {
                _graph_comparison( $_,
                    $results{ $_->{from} }->values->{ $_->{key} } )
            } @{ $node->{comparisons} // [] }
              if $operation =~ /\A(?:update|delete)\z/;
            if ( my @tenants =
                Selecto::Write::ParentTenant->of( $node->{command} ) )
            {
                my $parent = sub { $results{ $_[0] }->values };
                Selecto::Write::ParentTenant->check( $node->{command},
                    \@tenants, $parent );
                push @scopes,
                  Selecto::Write::ParentTenant->scope( \@tenants, $parent )
                  if $operation =~ /\A(?:update|delete)\z/;
                push @upsert_owners, grep { exists $assignments->{$_} }
                  map { $_->{field} } @tenants
                  if $operation eq 'upsert'
                  && $self->name =~ /\A(?:sqlite|postgresql)\z/;
            }
            my $command = _with_bound_guards(
                $node->{command}->with_assignments($assignments) );
            $command = $command->with_scope_predicate(
                @scopes == 1 ? $scopes[0] : Selecto::Expression->all(@scopes) )
              if @scopes;
            return ( $command, \@upsert_owners );
        };

    # The children written through an association that limits them, by table and
    # association. They are read again before their table is written otherwise.
        my %written;
        my $check = sub {
            for my $relation (@_) {
                my $groups = delete $written{$relation} // next;
                $self->_check_association( $graph, $groups->{$_}, \%results )
                  for sort keys %$groups;
            }
        };
        my $before = sub {
            for my $relation (
                map  { $_->{command}->relation }
                grep { !$_->{reference_only} } @_
              )
            {
                my $group = @_ == 1 ? _association_group( $_[0] ) : '';
                $check->($relation)
                  if grep { $_ ne $group } keys %{ $written{$relation} // {} };
            }
        };
        my $after = sub {
            for my $node (@_) {
                push @{ $written{ $node->{command}->relation }
                      { _association_group($node) } }, $node
                  if _checks_association($node);
            }
        };
        my $rows_below = sub {
            my ( $id, $command ) = @_;
            $self->{_selecto_before_delete}
              ->( $command, $graph->{_reference_domains}{$id} )
              if $self->{_selecto_before_delete}
              && $command->operation eq 'delete';
        };
        my $idx = 0;
        while ( $idx <= $#nodes ) {
            my $node = $nodes[$idx];
            if ( exists $results{ $node->{id} } ) { $idx++; next }
            my $node_ng =
              ref( $node->{command}->metadata->{nested_graph} ) eq 'HASH'
              ? $node->{command}->metadata->{nested_graph}
              : undef;
            if (
                   $pg_merge_major >= 17
                && $idx > 0
                && !$node->{reference_only}
                && !(
                    $node_ng && ( $node_ng->{sync_keep_only}
                        || $node_ng->{sync_auto_insert} )
                )
              )
            {
                my $rel = $node->{command}->relation;
                my $end = $idx;
                while (
                       $end + 1 <= $#nodes
                    && !$nodes[ $end + 1 ]{reference_only}
                    && $nodes[ $end + 1 ]{command}->relation eq $rel
                    && !(
                        ref(
                            $nodes[ $end + 1 ]{command}
                              ->metadata->{nested_graph}
                        ) eq 'HASH'
                        && ( $nodes[ $end + 1 ]{command}
                            ->metadata->{nested_graph}{sync_keep_only}
                            || $nodes[ $end + 1 ]{command}
                            ->metadata->{nested_graph}{sync_auto_insert} )
                    )
                  )
                {
            # Only group nodes whose bindings are already satisfied by %results.
                    my $ready = 1;
                    for my $b ( @{ $nodes[ $end + 1 ]{bindings} // [] } ) {
                        if ( !exists $results{ $b->{from} } ) {
                            $ready = 0;
                            last;
                        }
                    }
                    last unless $ready;
                    $end++;
                }
                if ( $end > $idx ) {
                    my @batch_nodes;
                    for my $j ( grep { !exists $results{ $nodes[$_]{id} } }
                        $idx .. $end )
                    {
                        my ($cmd) = $materialize_node->( $nodes[$j] );
                        push @batch_nodes,
                          {
                            id             => $nodes[$j]{id},
                            command        => $cmd,
                            reference_only => 0,
                          };
                    }
                    my $first =
                      Selecto::PostgreSQL::Merge->new_rows_first( $self,
                        \@batch_nodes );
                    my $run = $first // \@batch_nodes;
                    if ( my $merged =
                        Selecto::PostgreSQL::Merge->compile_run( $self, $run ) )
                    {
                        my %run = map { ( $_->{id} => 1 ) } @$run;
                        my @run =
                          grep { $run{ $_->{id} } } @nodes[ $idx .. $end ];
                        $before->(@run);
                        my ( $merged_results, $ok );
                        $ok = eval {
                            $rows_below->( $_->{id}, $_->{command} ) for @$run;
                            $merged_results =
                              Selecto::PostgreSQL::Merge->execute_run( $self,
                                $merged, $run );
                            1;
                        };
                        die _graph_node_error( $self, $@, $run->[0]{id} )
                          unless $ok;
                        if ($merged_results) {
                            $results{$_} = $merged_results->{$_}
                              for keys %$merged_results;
                            $after->(@run);
                            $idx = $end + 1 unless $first;
                            next;
                        }
                    }
                }
            }
            my ( $command, $upsert_owners ) = $materialize_node->($node);
            if ( $node->{reference_only} ) {
                my $domain = $graph->{_reference_domains}{ $node->{id} };
                Selecto::Error->throw( 'ungoverned_write',
                    'read anchor requires its governing domain' )
                  unless $domain;
                if ( $command->metadata->{__selecto_row_revision} ) {
                    local $self->{_selecto_revision_write} =
                      $command->metadata->{__selecto_row_revision};
                    $self->_reserve_row_revision($command);
                    my ( $exists, $token ) =
                      $self->_row_revision_snapshot( $command, 1 );
                    my $expected = $command->metadata->{row_revision};
                    my $matches  = $exists
                      && ( ( !defined($token) && !defined($expected) )
                        || defined($token)
                        && defined($expected)
                        && "$token" eq "$expected" );
                    Selecto::Error->throw(
                        'stale_revision',
                        'the row revision is no longer current',
                        { reason => $exists ? 'changed' : 'missing' }
                    ) unless $matches;
                }
                my @fields =
                  @{ $command->metadata->{returning} // $domain->primary_keys };
                @fields = @{ $domain->primary_keys } unless @fields;
                my $predicate = Selecto::QueryEnforcement::combine(
                    $command->predicate,
                    $command->scope_predicate,
                    $command->query_enforcement
                    ? $command->query_enforcement->predicate
                    : undef
                );
                my $query = Selecto::Query->new->select(@fields)->limit(2);
                $query = $query->where($predicate) if defined $predicate;

                # The host's scope is not a caller filter: its comparisons
                # decide identity (exact on dialects with folding collations).
                local $self->{_selecto_trusted_predicates} =
                  [ _host_scope($command) ];
                my $rows = do {
                    local $Selecto::Domain::V3::QueryGuard::INTERNAL = 1;
                    $self->execute_query(
                        $self->_compile_read_anchor(
                            $query, sub { $self->compile( $domain, $_[0] ) }
                        )
                    )->{rows};
                };
                Selecto::Error->throw(
                    'cardinality_mismatch',
                    _unexpected_rows($command),
                    { expected => [ 'exactly', 1 ] }
                ) unless @$rows == 1;
                $results{ $node->{id} } = Selecto::Write::Result->new(
                    operation     => 'update',
                    affected_rows => 0,
                    values        => {
                        map { ( $fields[$_] => $rows->[0][$_] ) } 0 .. $#fields
                    }
                );
                $idx++;
                next;
            }
            my $ng =
              ref( $command->metadata->{nested_graph} ) eq 'HASH'
              ? $command->metadata->{nested_graph}
              : undef;
            my $exec_sync_insert = sub {
                my $spec       = $ng->{sync_auto_insert};
                my %ins_assign = %{ $spec->{assignments} // {} };
                for my $binding ( @{ $node->{bindings} // [] } ) {
                    $ins_assign{ $binding->{field} } =
                      $results{ $binding->{from} }->values->{ $binding->{key} };
                }
                my $ins_meta = {
                    %{ $command->metadata },
                    expected_cardinality => [ 'exactly', 1 ],
                    (
                        defined( $spec->{foreign_key_guards} )
                        ? ( foreign_key_guards => $spec->{foreign_key_guards} )
                        : ()
                    ),
                };
                my $ins_cmd = Selecto::Write::Command->new(
                    operation   => 'insert',
                    relation    => $command->relation,
                    assignments => \%ins_assign,
                    metadata    => $ins_meta,
                );
                my $ins_compiled = $self->_compile_write($ins_cmd);
                return $self->_execute_compiled_write_in_transaction( $ins_cmd,
                    $ins_compiled );
            };
            if ( $ng && $ng->{sync_keep_only} ) {
                $before->($node);
                my $domain = $graph->{_reference_domains}{ $node->{id} };
                my @fields =
                  @{ $command->metadata->{returning} // $ng->{identity_fields}
                      // [] };
                @fields = @{ $domain->primary_keys } if !@fields && $domain;
                my $predicate = Selecto::QueryEnforcement::combine(
                    $command->predicate,
                    $command->scope_predicate,
                    $command->query_enforcement
                    ? $command->query_enforcement->predicate
                    : undef
                );
                my $query = Selecto::Query->new->select(@fields)->limit(2);
                $query = $query->where($predicate) if defined $predicate;
                local $self->{_selecto_trusted_predicates} =
                  [ _host_scope($command) ];
                my $rows = do {
                    local $Selecto::Domain::V3::QueryGuard::INTERNAL = 1;
                    $self->execute_query(
                        $self->_compile_read_anchor(
                            $query, sub { $self->compile( $domain, $_[0] ) }
                        )
                    )->{rows};
                };
                my $result;
                if ( @$rows == 1 ) {
                    $result = Selecto::Write::Result->new(
                        operation     => 'update',
                        affected_rows => 0,
                        values        => {
                            map { ( $fields[$_] => $rows->[0][$_] ) }
                              0 .. $#fields
                        }
                    );
                }
                elsif ( @$rows == 0 && $ng->{sync_auto_insert} ) {
                    my $ok = eval { $result = $exec_sync_insert->(); 1 };
                    die _graph_node_error( $self, $@, $node->{id} ) unless $ok;
                }
                else {
                    Selecto::Error->throw(
                        'cardinality_mismatch',
                        'write affected an unexpected number of rows',
                        {
                            expected => [ 'exactly', 1 ],
                            actual   => scalar(@$rows)
                        }
                    );
                }
                $results{ $node->{id} } = $result;
                $after->($node);
                $idx++;
                next;
            }
            $before->($node);
            local $self->{_selecto_graph_upsert_owners} =
              { relation => $command->relation, fields => $upsert_owners };
            my $compiled = $self->_compile_write($command);
            my ( $result, $ok );
            $ok = eval {
                $self->_check_conflicting_child( $graph, $node, $command,
                    \%results )
                  if $command->operation eq 'upsert'
                  && ( _checks_association($node)
                    || _checks_stored_tenant($node) );
                $rows_below->( $node->{id}, $command );
                $result =
                  $self->_execute_compiled_write_in_transaction( $command,
                    $compiled, );
                1;
            };
            if (  !$ok
                && $ng
                && $ng->{sync_auto_insert}
                && $command->operation eq 'update'
                && blessed($@)
                && $@->isa('Selecto::Error')
                && $@->code eq 'cardinality_mismatch'
                && ( ( $@->details // {} )->{actual} // 0 ) == 0 )
            {
                $ok = eval { $result = $exec_sync_insert->(); 1 };
            }
            die _graph_node_error( $self, $@, $node->{id} ) unless $ok;
            $results{ $node->{id} } = $result;
            $after->($node);
            $idx++;
        }
        $check->( sort keys %written );
        my @cleanup;
        if ( @{ $graph->owned_sets } ) {
            Selecto::Error->throw( 'invalid_write_graph',
                'owned sets require engine-derived cleanup' )
              unless $self->write_capabilities->{owned_set_sync}
              && ref( $graph->{_governed_owned_sets} ) eq 'ARRAY'
              && @{ $graph->{_governed_owned_sets} } == @{ $graph->owned_sets };
            my %nodes = map { ( $_->{id} => $_ ) } @{ $graph->nodes };
            for my $set ( reverse @{ $graph->{_governed_owned_sets} } ) {
                my $parent =
                  $results{ $set->{parent} }->values->{ $set->{parent_key} };
                Selecto::Error->throw( 'generated_value_missing',
                    'owned sync parent did not return its exact key' )
                  unless defined($parent) && !ref($parent);
                my ( %seen, @kept );
                for my $id ( @{ $set->{nodes} } ) {
                    next if $nodes{$id}{command}->operation eq 'delete';
                    my $values = $results{$id}->values;
                    Selecto::Error->throw( 'generated_value_missing',
                        'owned sync row identity is incomplete' )
                      if grep {
                             !exists( $values->{$_} )
                          || !defined( $values->{$_} )
                          || ref( $values->{$_} )
                      } @{ $set->{identity_fields} };
                    my @identity = map {
                        my $type = $nodes{$id}{command}
                          ->metadata->{__selecto_insert_types}{$_};
                        Selecto::InsertAdmission::_value( lc( $type // '' ),
                            $values->{$_}, $_ )
                    } @{ $set->{identity_fields} };
                    my $key = Cpanel::JSON::XS->new->allow_nonref(1)
                      ->canonical->encode( [ map { "$_" } @identity ] );
                    Selecto::Error->throw( 'invalid_write_graph',
                        'owned sync contains duplicate returned identities' )
                      if $seen{$key}++;
                    push @kept, Selecto::Expression->all(
                        map {
                            Selecto::Expression->eq(
                                $set->{identity_fields}[$_],
                                $identity[$_] )
                        } 0 .. $#identity
                    );
                }
                my $predicate =
                  Selecto::Expression->eq( $set->{child_key}, $parent );
                $predicate = Selecto::Expression->all( $predicate,
                    Selecto::Expression->not( Selecto::Expression->any(@kept) )
                ) if @kept;
                my $owner = $results{ $set->{parent} }->values;
                $predicate = Selecto::Expression->all( $predicate,
                    map { _graph_comparison( $_, $owner->{ $_->{key} } ) }
                      @{ $set->{limits}{comparisons} } )
                  if $set->{limits} && @{ $set->{limits}{comparisons} };
                $predicate = Selecto::Expression->all(
                    $predicate,
                    Selecto::Write::ParentTenant->scope(
                        $set->{tenants}, $owner
                    )
                ) if @{ $set->{tenants} };
                my $command = $set->{cleanup}->_with( predicate => $predicate );
                $self->{_selecto_before_delete}->( $command, $set->{domain} )
                  if $self->{_selecto_before_delete};
                push @cleanup,
                  $self->_execute_compiled_write_in_transaction( $command,
                    $self->_compile_write($command) );
            }
        }
        my $root        = $graph->nodes->[0]{id};
        my $root_values = $results{$root}->values;

        # Generated keys remain available until every binding and owned-set
        # cleanup has finished. Only then apply the separately governed public
        # projection; graph metadata never controls result visibility.
        for my $node ( @{ $graph->nodes } ) {
            my $returning = $graph->public_returning( $node->{id} );
            my $compared  = $graph->{_compared}{ $node->{id} } // {};
            next
              unless defined($returning)
              || keys %$compared;    # Preserve legacy absent intent.
            my $result = $results{ $node->{id} };
            my $values = $result->values;
            $returning //= [ grep { !$compared->{$_} } keys %$values ];
            $results{ $node->{id} } = Selecto::Write::Result->new(
                operation     => $result->operation,
                affected_rows => $result->affected_rows,
                values        => {
                    map {
                        exists( $values->{$_} ) ? ( $_ => $values->{$_} ) : ()
                    } @$returning
                },
                metadata => $result->metadata
            );
        }
        return Selecto::Write::Graph::Result->new(
            nodes        => \%results,
            root         => $results{$root},
            _root_values => $root_values,
            metadata     => {
                owned_sync            => scalar(@cleanup),
                cleanup_affected_rows => [ map { $_->affected_rows } @cleanup ]
            }
        );
    };
    if ( @{ $graph->owned_sets } && $self->transaction_mode eq 'external' ) {
        Selecto::Error->throw( 'invalid_adapter',
            'owned sync requires an open host transaction' )
          unless $self->_transaction_open;
        return $self->_savepoint_transaction($work);
    }
    return $self->_transaction($work);
}

# A comparison of a graph's child (Selecto::Write::Graph) with the value that its
# parent has. A NULL there meets none.
sub _graph_comparison {
    my ( $comparison, $value ) = @_;
    my $field = $comparison->{field};
    my $op    = $comparison->{op};
    my $empty = Selecto::Expression->is_null($field);
    my $met =
      !defined($value) ? undef
      : $op eq 'ne'
      ? Selecto::Expression->not( Selecto::Expression->eq( $field, $value ) )
      : Selecto::Expression->$op( $field, $value );
    return $met ? Selecto::Expression->any( $empty, $met ) : $empty
      if $comparison->{open};
    return $met // Selecto::Expression->all( $empty,
        Selecto::Expression->not_null($field) );
}

# Whether the row that this node stores must be read again: a new one, and a stored
# one where the write assigns a field that its association or the node compares.
sub _checks_association {
    my ($node)  = @_;
    my $command = $node->{command};
    my $limits  = $command->metadata->{__selecto_association_limits};
    return 0 if $node->{reference_only} || $command->operation eq 'delete';
    return 0 unless $limits || @{ $node->{comparisons} // [] };
    return 1 unless $command->operation eq 'update';
    my %compared = (
        %{ ( $limits // {} )->{fields} // {} },
        map { ( $_->{field} => 1 ) } @{ $node->{comparisons} // [] }
    );
    return ( grep { $compared{$_} } keys %{ $command->assignments } ) ? 1 : 0;
}

# Whether an upsert could find a stored row of another tenant than that of the
# parent's row: its conflict target does not name the tenant.
sub _checks_stored_tenant {
    my ($node) = @_;
    my %target = map { ( $_ => 1 ) }
      @{ $node->{command}->metadata->{conflict_target} // [] };
    return
      grep { !$target{ $_->{field} } }
      Selecto::Write::ParentTenant->of( $node->{command} );
}

# What the association asks of a stored row by itself, as a condition of its write.
sub _fixed_limits {
    my ($node) = @_;
    my $limits = $node->{command}->metadata->{__selecto_association_limits};
    return $limits ? $limits->{predicate} // () : ();
}

# The nodes that one read can check.
sub _association_group {
    my ($node) = @_;
    my $limits = $node->{command}->metadata->{__selecto_association_limits};
    return join "\0", $limits ? $limits->{name} : '', map {
        (
            $_->{field} // '',
            $_->{op}    // '',
            $_->{from}, $_->{key}, $_->{open} // 0
        )
    } @{ $node->{bindings} }, @{ $node->{comparisons} // [] };
}

# What the association and the comparisons ask of a stored row of this node.
sub _association_scope {
    my ( $node, $results ) = @_;
    my $limits = $node->{command}->metadata->{__selecto_association_limits};
    return Selecto::QueryEnforcement::combine(
        $limits ? $limits->{read} : undef,
        Selecto::Write::ParentTenant->scope(
            [ Selecto::Write::ParentTenant->of( $node->{command} ) ],
            sub { $results->{ $_[0] }->values }
        ),
        map {
            _graph_comparison( $_,
                $results->{ $_->{from} }->values->{ $_->{key} } )
        } @{ $node->{comparisons} // [] }
    );
}

# The rows that these nodes stored must be children that their association reads. Each
# is found within the limits of its write: another tenant may have a row of its key.
sub _check_association {
    my ( $self, $graph, $nodes, $results ) = @_;
    my $domain = $graph->{_reference_domains}{ $nodes->[0]{id} };
    my @keys   = @{ $domain->primary_keys };
    my ( %rows, %node, @held );
    for my $node (@$nodes) {
        my $result = $results->{ $node->{id} };
        next unless $result->affected_rows;
        my @key = @{ $result->values }{@keys};
        Selecto::Error->throw(
            'query_rule_not_evaluable',
'a child that its association limits must be one row that returns its key',
            { graph_node => $node->{id} }
        ) if $result->affected_rows != 1 || grep { !defined || ref } @key;
        my $row  = join "\0", @key;
        my $held = $node->{command}->metadata->{__selecto_post_image_scope};
        push @held, $held if defined $held;
        $rows{$row} = Selecto::Expression->all(
            (
                map { Selecto::Expression->eq( $keys[$_], $key[$_] ) }
                  0 .. $#keys
            ),
            defined($held) ? $held : ()
        );
        $node{$row} = $node;
    }
    return unless %rows;
    my $limits = _association_scope( $nodes->[0], $results );
    my $found =
      $self->_children_found( $domain,
        Selecto::Expression->any( @rows{ sort keys %rows } ),
        $limits, scalar keys %rows, @held );
    return if @$found == keys %rows;
    delete @node{ map { join "\0", @$_ } @$found };
    my ($first) = grep {
        exists $node{ join "\0", @{ $results->{ $_->{id} }->values }{@keys} }
    } @$nodes;
    my $ok = eval { _guarded_cardinality( $first->{command} ); 1 };
    die _graph_node_error( $self, $@, $first->{id} );
}

# The keys of the stored rows that meet these conditions, compared as a read does.
sub _children_found {
    my ( $self, $domain, $rows, $limits, $count, @trusted ) = @_;
    my $query =
      Selecto::Query->new->select( @{ $domain->primary_keys } )
      ->where(
        defined($limits) ? Selecto::Expression->all( $rows, $limits ) : $rows )
      ->limit( $count + 1 );
    local $self->{_selecto_trusted_predicates} =
      [ grep { defined } $limits, @trusted ];
    return $self->execute_query( $self->compile( $domain, $query ) )->{rows};
}

# The stored row that an upsert finds, where there is one, must be such a child too.
sub _check_conflicting_child {
    my ( $self, $graph, $node, $command, $results ) = @_;
    my $values = $command->assignments;
    my @target = @{ $command->metadata->{conflict_target} // [] };
    return
      if !@target
      || grep { !defined( $values->{$_} ) || ref( $values->{$_} ) } @target;
    $self->_lock_checked_rows($command);
    my $domain = $graph->{_reference_domains}{ $node->{id} };
    my $row    = Selecto::Expression->all(
        map { Selecto::Expression->eq( $_, $values->{$_} ) } @target );
    _guarded_cardinality($command)
      if @{ $self->_children_found( $domain, $row, undef, 1 ) }
      && !@{
        $self->_children_found( $domain, $row,
            _association_scope( $node, $results ), 1 )
      };
    return;
}

# The read of a graph's parent that only its children change. A server that runs
# writers side by side keeps the row locked until the graph ends, or the parent
# could leave the host's limit before its children are written.
sub _compile_read_anchor {
    my ( $self, $query, $compile ) = @_;
    return $compile->($query);
}

sub _graph_node_error {
    my ( $self, $error, $node_id ) = @_;
    $error = $self->normalize_error($error)
      unless blessed($error) && $error->isa('Selecto::Error');
    return $error unless blessed($error) && $error->isa('Selecto::Error');
    my $details = $error->details;
    $details->{graph_node} = "$node_id" unless exists $details->{graph_node};
    return Selecto::Error->new(
        code    => $error->code,
        message => $error->message,
        details => $details,
    );
}

sub _compile_selection {
    my ( $self, $domain, $expression, $params ) = @_;
    my $sql = $self->_compile_expression( $domain, $expression, $params );
    return
      defined( $expression->alias_name )
      ? $sql . ' AS ' . $self->_sql_name( $expression->alias_name )
      : $sql;
}

sub _expression_key {
    my ($expression) = @_;
    return _value_key($expression);
}

sub _group_expression_key {
    my ( $self, $domain, $expression ) = @_;

    # Formatter implementations temporarily suppress field localization or use
    # another zone. Those are different expressions, as are correlated roots.
    return _value_key(
        [
            "$domain",
            $self->_root_alias,
            $self->{_timezone},
            $self->{_suppress_field_timezone}  ? 1 : 0,
            $self->{_instant_fields}           ? 1 : 0,
            $self->{_selecto_on_raw}           ? 1 : 0,
            $self->{_selecto_computed_instant} ? 1 : 0,
            _expression_digest(
                $expression, $self->{_group_expression_digests} // {}
            ),
        ]
    );
}

# A structural digest of an expression. Each node's digest covers its kind
# and its children's digests, memoized by node for one compile, so keying
# every node of a tree costs time linear in its size; _value_key over each
# subtree grew with size times depth. The memo holds each node it keys, so a
# temporary expression freed during the compile cannot hand its address,
# and so its digest, to another.
sub _expression_digest {
    my ( $expression, $memo ) = @_;
    my $entry = $memo->{ refaddr $expression } //= [
        $expression,
        sha1_hex(
            $expression->kind . ':'
              . _digest_value( $expression->arguments, $memo ),
        )
    ];
    return $entry->[1];
}

sub _digest_value {
    my ( $value, $memo ) = @_;
    return 'e:' . _expression_digest( $value, $memo )
      if blessed($value) && $value->isa('Selecto::Expression');
    return
      'a:['
      . join( ',', map { _digest_value( $_, $memo ) } @$value ) . ']'
      if ref($value) eq 'ARRAY';
    return 'h:{'
      . join( ',',
        map { _value_key($_) . '=' . _digest_value( $value->{$_}, $memo ) }
        sort keys %$value )
      . '}'
      if ref($value) eq 'HASH';
    return _value_key($value);
}

sub _value_key {
    my ($value) = @_;
    return 'u' unless defined $value;
    if ( blessed($value) && $value->isa('Selecto::Expression') ) {
        return 'e:' . $value->kind . ':' . _value_key( $value->arguments );
    }
    return 'b:' . ( $value ? 1 : 0 )
      if blessed($value) && $value->isa('JSON::PP::Boolean');
    return 'a:[' . join( ',', map { _value_key($_) } @$value ) . ']'
      if ref($value) eq 'ARRAY';
    return 'h:{'
      . join( ',',
        map { _value_key($_) . '=' . _value_key( $value->{$_} ) }
        sort keys %$value )
      . '}'
      if ref($value) eq 'HASH';

    # The subqueries of two quantified comparisons are the same only when they
    # are the same objects.
    return 'o:' . refaddr($value)
      if blessed($value)
      && ( $value->isa('Selecto::Query') || $value->isa('Selecto::Domain') );
    unless ( ref($value) ) {
        my $type = _numeric_scalar_type($value);
        return
            ( defined($type) ? 'n:' . $type . ':' : 's:' )
          . length("$value") . ':'
          . "$value";
    }
    return 'r:' . ref($value);
}

# Match JSON's scalar distinction. A numeric-looking authored string keeps its
# string identity, including when Perl has cached a numeric interpretation.
sub _numeric_scalar_type {
    my ($value) = @_;
    return undef unless defined $value;
    return 'INTEGER' if JSON::PP::is_bool($value);
    return undef     if ref($value);
    my $flags = B::svref_2object( \$value )->FLAGS;
    return undef     if $flags & B::SVp_POK();
    return 'INTEGER' if $flags & B::SVf_IOK();
    return 'REAL'    if $flags & ( B::SVp_NOK() | B::SVp_IOK() );
    return undef;
}

sub _selection_name {
    my ( $self, $expression ) = @_;
    return $expression->alias_name if defined $expression->alias_name;
    if ( $expression->kind eq 'field' ) {
        my ($field) = @{ $expression->arguments };
        return Selecto::Identifier::result_name($field);
    }
    return $expression->kind;
}

# Escapes LIKE wildcards with '!', the ESCAPE character every dialect declares.
# A literal starts_with/text_contains/ends_with test (and their _ci forms) of
# compiled field SQL; LIKE wildcards in the text are escaped. Dialects whose
# LIKE ignores case override the plain forms.
sub _compile_text_match {
    my ( $self, $kind, $field_sql, $text, $params ) = @_;
    $text = $self->_escape_like($text);
    push @$params,
        $kind =~ /\Atext_contains/ ? "%$text%"
      : $kind =~ /\Aends_with/     ? "%$text"
      :                              "$text%";
    return $self->_like_sql(
        $field_sql,
        $self->placeholder( scalar @$params ),
        $kind =~ /_ci\z/ ? 1 : 0
    );
}

sub _escape_like {
    my ( $self, $text ) = @_;
    $text =~ s/([!%_])/!$1/g;
    return $text;
}

sub _compile_expression {
    my ( $self, $domain, $expression, $params, $compiled_selections ) = @_;
    Selecto::Error->throw( 'invalid_query', 'expected an expression' )
      unless blessed($expression) && $expression->isa('Selecto::Expression');
    my $kind = $expression->kind;
    if (   $self->{_group_expression_kinds}{$kind}
        && defined( $self->{_group_expression_params} )
        && $self->{_group_expression_params} == $params
        && %{ $self->{_group_expression_sql} } )
    {
        my $key = $self->_group_expression_key( $domain, $expression );
        return $self->{_group_expression_sql}{$key}
          if exists $self->{_group_expression_sql}{$key};
    }
    my $arguments = $expression->arguments;
    Selecto::Error->throw(
        'raw_sql_forbidden',
        'raw SQL is outside governed expressions',
        { path => [] }
    ) if $kind eq 'raw_sql';
    return $self->_field_sql( $domain, $arguments->[0], $params )
      if $kind eq 'field';
    return $self->_compile_exists( $domain, $expression, $params )
      if $kind eq 'exists';
    if ( $kind eq 'row_revision_value' ) {
        my $field      = $arguments->[0];
        my $definition = $domain->resolve($field);
        Selecto::Error->throw( 'invalid_row_revision',
            'revision inputs must be stored root columns' )
          if $field =~ /\./ || exists $definition->{computed};

        # Revisions describe storage, independently of the query's display
        # timezone or a semantic naive_utc conversion.
        return $self->_row_revision_value_sql(
            $self->_qualified(
                $self->_root_alias, Selecto::Identifier::checked($field)
            ),
            $definition->{type}
        );
    }
    if ( $kind eq 'recursion_depth' ) {

        # Internal level counter of a depth-bounded recursive CTE.
        return '1' if $arguments->[0] eq 'seed';
        Selecto::Error->throw( 'invalid_query',
            'recursion depth is available only in a recursive CTE step' )
          unless $arguments->[0] eq 'step'
          && ref( $self->{_recursion_depth} ) eq 'HASH';
        return '('
          . $self->_qualified(
            $self->{_recursion_depth}{alias},
            $self->{_recursion_depth}{column}
          ) . ' + 1)';
    }
    if ( $kind eq 'value' ) {
        return '('
          . $self->_compile_value_expression( $domain,
            $self->_settled_value( $domain, $arguments->[0] ), $params ) . ')';
    }
    return $self->_compile_structured_compare( $domain, $expression, $params )
      if $kind eq 'structured_compare';
    if ( $kind eq 'literal' ) {
        push @$params, $arguments->[0];
        return $self->placeholder( scalar @$params );
    }
    if ( $kind eq 'now' ) {
        push @$params, $self->_server_timestamp;
        return $self->placeholder( scalar @$params );
    }
    if ( $kind eq 'context' ) {
        my $name = $arguments->[0];
        my $ctx  = $self->{_selecto_context} // {};
        Selecto::Error->throw(
            'missing_context',
            "required context value $name is missing",
            { name => $name }
        ) unless exists $ctx->{$name};
        push @$params, $ctx->{$name};
        return $self->placeholder( scalar @$params );
    }
    if ( $kind eq 'this' ) {
        my $col = $arguments->[0];

        # A delete has the row above at hand, and binds what it holds.
        if ( my $row = $self->{_v3_this_row} ) {
            push @$params, $row->{$col};
            return $self->placeholder( scalar @$params );
        }
        Selecto::Error->throw(
            'invalid_query',
            'this reference is only valid inside an association where clause',
            { column => $col }
        ) unless defined $self->{_v3_this_alias};
        return $self->_qualified( $self->{_v3_this_alias}, $col );
    }
    if (   $kind eq 'eq'
        || $kind eq 'ne'
        || $kind eq 'gt'
        || $kind eq 'gte'
        || $kind eq 'lt'
        || $kind eq 'lte' )
    {
        my $operator = $SQL_COMPARISON{$kind};
        my $left     = $self->_compile_compare_operand( $domain,
            $arguments->[0], $arguments->[1], $params );
        my $right = $self->_compile_compare_operand( $domain,
            $arguments->[1], $arguments->[0], $params, 1 );
        my $guard;
        if ( $arguments->[1]->kind eq 'literal' ) {
            $guard =
              $self->_instant_range_guard( $domain, $arguments->[0],
                $arguments->[1]->arguments->[0],
                $left, $right, $operator, $params );
        }
        elsif ( $arguments->[0]->kind eq 'literal' ) {
            my $reverse = {
                '='  => '=',
                '<>' => '<>',
                '>'  => '<',
                '>=' => '<=',
                '<'  => '>',
                '<=' => '>='
            }->{$operator};
            $guard =
              $self->_instant_range_guard( $domain, $arguments->[1],
                $arguments->[0]->arguments->[0],
                $right, $left, $reverse, $params );
        }
        my $comparison = "$left $operator $right";
        return defined($guard) ? "($guard AND ($comparison))" : $comparison;
    }
    if ( $kind =~ /\A(?:starts_with|text_contains|ends_with)(?:_ci)?\z/ ) {
        my $rhs = $arguments->[1];
        my $text;
        if (   blessed($rhs)
            && $rhs->isa('Selecto::Expression')
            && $rhs->kind eq 'context' )
        {
            my $name = $rhs->arguments->[0];
            my $ctx  = $self->{_selecto_context} // {};
            Selecto::Error->throw(
                'missing_context',
                "required context value $name is missing",
                { name => $name }
            ) unless exists $ctx->{$name};
            $text = $ctx->{$name};
            Selecto::Error->throw( 'invalid_query',
                "$kind requires a string context value" )
              if !defined($text) || ref($text);
        }
        else {
            Selecto::Error->throw( 'invalid_query',
                "$kind requires a literal string value" )
              unless blessed($rhs)
              && $rhs->isa('Selecto::Expression')
              && $rhs->kind eq 'literal';
            $text = $rhs->arguments->[0];
            Selecto::Error->throw( 'invalid_query',
                "$kind requires a literal string value" )
              if !defined($text) || ref($text);
        }
        my $field_sql =
          $self->_compile_expression( $domain, $arguments->[0], $params );
        return $self->_compile_text_match( $kind, $field_sql, $text, $params );
    }
    if ( $kind eq 'between' ) {

        # Field bounds choose one representation for the entire BETWEEN.
        if (   $arguments->[1]->kind ne 'literal'
            || $arguments->[2]->kind ne 'literal' )
        {
            return $self->_between_sql(
                $self->_compile_compare_operand(
                    $domain, @$arguments[ 0, 1 ], $params
                ),
                map {
                    $self->_compile_compare_operand( $domain, $_,
                        $arguments->[0], $params )
                } @$arguments[ 1, 2 ]
              )
              if grep { $self->_truncated_instant( $domain, $_ ) } @$arguments;
            my @columns = grep { $_->kind ne 'literal' } @$arguments;
            my $raw =
              $self->_same_stored_instant_representation( $domain, @columns );
            my $instants =
              !$raw && $self->_compares_instants( $domain, @columns );
            return $self->_between_sql(
                map {
                        $instants
                      ? $_->kind eq 'literal'
                          ? $self->_compile_literal_instant( $_, $params )
                          : $self->_compile_instant_sql( $domain, $_, $params )
                      : $raw && $_->kind eq 'literal'
                      ? $self->_compile_compare_operand( $domain, $_,
                        $columns[0], $params )
                      : $raw
                      ? $self->_compile_storage_operand( $domain, $_, $params )
                      : $self->_compile_expression( $domain, $_, $params )
                } @$arguments
            );
        }
        my $value =
          $self->_compile_compare_operand( $domain, $arguments->[0],
            $arguments->[1], $params );
        my $low =
          $self->_compile_compare_operand( $domain, $arguments->[1],
            $arguments->[0], $params, 1 );
        my $high = $self->_compile_compare_operand( $domain,
            $arguments->[2], $arguments->[0], $params, 1 );
        my @guards;
        for my $index ( 1, 2 ) {
            next unless $arguments->[$index]->kind eq 'literal';
            my $guard = $self->_instant_range_guard(
                $domain,
                $arguments->[0],
                $arguments->[$index]->arguments->[0],
                $value,
                $index == 1 ? $low : $high,
                $index == 1 ? '>=' : '<=',
                $params
            );
            push @guards, $guard if defined $guard;
        }
        my $comparison = $self->_between_sql( $value, $low, $high );
        return @guards
          ? '(' . join( ' AND ', @guards, "($comparison)" ) . ')'
          : $comparison;
    }
    return $self->_compile_storage_operand( $domain, $arguments->[0], $params )
      . ' IS NULL'
      if $kind eq 'is_null';
    return $self->_compile_storage_operand( $domain, $arguments->[0], $params )
      . ' IS NOT NULL'
      if $kind eq 'not_null';
    if (   $kind eq 'array_contains'
        || $kind eq 'array_contained'
        || $kind eq 'array_overlap' )
    {
        Selecto::Error->throw( 'unsupported_feature',
            'adapter does not support array predicates' )
          unless $self->supports('array_predicates');
        my $operand = $arguments->[0];
        Selecto::Error->throw( 'invalid_query',
            "$kind requires an array field" )
          unless blessed($operand) && $operand->kind eq 'field';
        my $element =
          $self->_array_element_type( $domain, $operand->arguments->[0],
            "$kind field" );
        return $self->_compile_array_predicate( $kind,
            $self->_compile_expression( $domain, $operand, $params ),
            $element, $arguments->[1], $params, );
    }
    if ( $kind eq 'json_exists' ) {
        Selecto::Error->throw( 'unsupported_feature',
            'adapter does not support JSON path tests' )
          unless $self->supports('json_exists');
        my ( $operand, $segments ) = @$arguments;
        Selecto::Error->throw( 'invalid_query',
            'json_exists requires a JSON field' )
          unless blessed($operand)
          && $operand->kind eq 'field'
          && (
            _type_class( $domain->resolve( $operand->arguments->[0] )->{type} )
            // '' ) eq 'json';
        return $self->_compile_json_exists(
            $self->_compile_expression( $domain, $operand, $params ),
            $segments, $params );
    }
    return $self->_compile_quantified( $domain, $expression, $params )
      if $kind eq 'quantified';
    if ( $kind eq 'json_contains' ) {
        Selecto::Error->throw( 'unsupported_feature',
            'adapter does not support JSON containment' )
          unless $self->supports('json_contains');
        my $operand = $arguments->[0];
        Selecto::Error->throw( 'invalid_query',
            'json_contains requires a JSON field' )
          unless blessed($operand)
          && $operand->kind eq 'field'
          && ( $domain->resolve( $operand->arguments->[0] )->{type} // '' ) =~
          /\Ajsonb?\z/i;
        my $operand_sql =
          $self->_compile_expression( $domain, $operand, $params );
        push @$params,
          Cpanel::JSON::XS->new->canonical(1)
          ->allow_nonref(1)
          ->encode( $arguments->[1] );
        return $self->_compile_json_contains( $operand_sql,
            $self->placeholder( scalar @$params ), $params, );
    }
    if ( $kind eq 'in' || $kind eq 'not_in' ) {
        my $values = $arguments->[1];
        if (   blessed($values)
            && $values->isa('Selecto::Expression')
            && $values->kind eq 'context' )
        {
            my $name = $values->arguments->[0];
            my $ctx  = $self->{_selecto_context} // {};
            Selecto::Error->throw(
                'missing_context',
                "required context value $name is missing",
                { name => $name }
            ) unless exists $ctx->{$name};
            $values = $ctx->{$name};
            Selecto::Error->throw(
                'unsupported_feature',
                uc($kind) . " context value $name must be an array",
                { name => $name }
            ) unless ref($values) eq 'ARRAY';
            if ( !@$values ) {
                return $kind eq 'in' ? '1 = 0' : '1 = 1';
            }
        }
        Selecto::Error->throw( 'invalid_query',
            uc($kind) . ' requires at least one value' )
          unless ref($values) eq 'ARRAY' && @$values;

        # Anonymous markers bind by SQL occurrence, including parameters from
        # computed/association-existence operands on the left of IN/NOT IN.
        my $instant = $self->_bound_instant( $domain, $arguments->[0] );
        my $derived =
             !$instant
          && !$self->_truncated_instant( $domain, $arguments->[0] )
          && $self->_holds_instant( $domain, $arguments->[0] );
        my $operand =
            $derived
          ? $self->_compile_instant_sql( $domain, $arguments->[0], $params )
          : $self->_compile_storage_operand( $domain, $arguments->[0],
            $params );
        local $self->{_timezone} = $arguments->[2]{timezone}
          if ( $instant || $derived ) && $arguments->[2];
        my $truncated = $self->_truncated_instant( $domain, $arguments->[0] );
        my @markers;
        if ( !$instant && !$truncated && !$derived ) {
            my $has_expr = 0;
            for my $v (@$values) {
                if ( blessed($v) && $v->isa('Selecto::Expression') ) {
                    $has_expr = 1;
                    last;
                }
            }
            if ( !$has_expr ) {
                my $base = scalar @$params;
                push @$params, @$values;
                @markers = map { $self->placeholder( $base + $_ ) }
                  1 .. scalar(@$values);
            }
            else {
                @markers = map {
                    blessed($_)
                      && $_->isa('Selecto::Expression')
                      ? $self->_compile_expression( $domain, $_, $params )
                      : do {
                        push @$params, $_;
                        $self->placeholder( scalar @$params );
                      }
                } @$values;
            }
        }
        else {
            @markers = map {
                blessed($_)
                  && $_->isa('Selecto::Expression')
                  ? $self->_compile_expression( $domain, $_, $params )
                  : $instant
                  ? $self->_compile_instant_bound( $domain, $instant, $_,
                    $params )
                  : $truncated
                  ? $self->_compile_truncated_bound( $domain, $arguments->[0],
                    $_, $params )
                  : $self->_compile_instant_literal( $_, $params )
            } @$values;
        }
        if ( $kind eq 'in' ) {
            if (   $self->can('_instant_range_guard') != \&_instant_range_guard
                || $self->can('_instant_in_guard') != \&_instant_in_guard )
            {
                my @guards = map {
                    blessed( $values->[$_] )
                      ? undef
                      : $self->_instant_range_guard( $domain, $arguments->[0],
                        $values->[$_], $operand, $markers[$_], '=' )
                } 0 .. $#$values;
                return '(' . join(
                    ' OR ',
                    map {
                        my $comparison = "$operand = $markers[$_]";
                        defined( $guards[$_] )
                          ? "($guards[$_] AND ($comparison))"
                          : "($comparison)";
                    } 0 .. $#$values
                  )
                  . ')'
                  if grep { defined } @guards;
                my $guard =
                  ( grep { blessed($_) } @$values )
                  ? undef
                  : $self->_instant_in_guard( $domain, $arguments->[0],
                    $values, $params );
                my $list = $self->_in_list_sql( $operand, \@markers );
                return defined($guard) ? "($guard AND $list)" : $list;
            }
            return $self->_in_list_sql( $operand, \@markers );
        }
        return $self->_not_in_list_sql( $operand, \@markers );
    }
    if ( $kind eq 'and' || $kind eq 'or' ) {
        my $expressions = $arguments->[0];
        Selecto::Error->throw( 'invalid_query',
            uc($kind) . ' requires expressions' )
          unless ref($expressions) eq 'ARRAY' && @$expressions;
        my $operator = $kind eq 'and' ? ' AND ' : ' OR ';
        return join(
            $operator,
            map {
                '(' . $self->_compile_expression( $domain, $_, $params ) . ')'
            } @$expressions
        );
    }
    return
      'NOT ('
      . $self->_compile_expression( $domain, $arguments->[0], $params ) . ')'
      if $kind eq 'not';
    return 'COUNT(*)' if $kind eq 'count';
    if ( $kind eq 'grouping' ) {
        my $fields = $arguments->[0];
        Selecto::Error->throw( 'invalid_query', 'GROUPING requires fields' )
          unless ref($fields) eq 'ARRAY' && @$fields;
        return 'GROUPING(' . join(
            ', ',
            map {
                my $key = _expression_key($_);
                $self->_reuses_parameter_identity
                  && defined($compiled_selections)
                  && exists( $compiled_selections->{$key} )
                  ? $compiled_selections->{$key}
                  : $self->_compile_expression( $domain, $_, $params )
            } @$fields
        ) . ')';
    }
    if ( $kind eq 'group_spelling' ) {
        my $bound = @$params;
        my $least = 'MIN('
          . $self->_spelling_sql(
            $self->_compile_expression( $domain, $arguments->[0], $params ) )
          . ')';
        return $self->_spelled_sql($least)
          unless $self->supports('window_functions');

        # A value bound again is not recognized as the one in GROUP BY, but MIN
        # gives a value of the same group. SQLite's MIN has no collation and
        # needs none.
        my $group =
          $self->_compile_expression( $domain, $arguments->[0], $params );
        $group = "MIN($group)" if @$params > $bound && $self->name ne 'sqlite';
        return $self->_spelled_sql("MIN($least) OVER (PARTITION BY $group)");
    }
    if ( $kind eq 'first_match' ) {
        my @branches = map {
                'WHEN '
              . $self->_compile_expression( $domain, $arguments->[$_], $params )
              . " THEN $_"
        } 0 .. $#$arguments;
        return "CASE @branches ELSE " . scalar(@$arguments) . ' END';
    }
    if ( $kind eq 'dimension_display' ) {
        my $key_sql =
          $self->_compile_expression( $domain, $arguments->[1], $params );
        my $display_sql =
          $self->_compile_expression( $domain, $arguments->[0], $params );
        return
"CASE WHEN GROUPING($key_sql) = 1 THEN NULL ELSE MIN($display_sql) END";
    }
    return $self->_compile_related_collection( $domain, $expression, $params )
      if $kind eq 'related_collection' || $kind eq 'related_rows';
    return $self->_compile_window( $domain, $expression, $params )
      if $kind eq 'window';
    return
      'COUNT('
      . $self->_compile_expression( $domain, $arguments->[0], $params ) . ')'
      if $kind eq 'count_field';
    return
      'COUNT(DISTINCT '
      . $self->_compile_expression( $domain, $arguments->[0], $params ) . ')'
      if $kind eq 'count_distinct';
    if ( $kind eq 'true_count' || $kind eq 'false_count' ) {
        my $value = $kind eq 'true_count' ? 'TRUE' : 'FALSE';
        return
            'COUNT(CASE WHEN '
          . $self->_compile_expression( $domain, $arguments->[0], $params )
          . " = $value THEN 1 END)";
    }
    if ( $kind eq 'ratio_of_sums' ) {
        Selecto::Error->throw( 'invalid_query',
            'ratio_of_sums requires two numeric fields' )
          unless @$arguments == 2 && !grep {
                 !blessed($_)
              || $_->kind ne 'field'
              || !Selecto::Analytics::UnitRegistry->numeric_type(
                $domain->resolve( $_->arguments->[0] )->{type} )
          } @$arguments;
        my $n = $self->_compile_expression( $domain, $arguments->[0], $params );
        my $d = $self->_compile_expression( $domain, $arguments->[1], $params );
        return
            '(1.0 * SUM('
          . $n . ') / '
          . $self->_nullif_sql( 'SUM(' . $d . ')', '0' ) . ')';
    }
    if ( $kind eq 'true_percentage' ) {
        my $numerator =
          $self->_compile_expression( $domain, $arguments->[0], $params );
        my $denominator =
          $self->_compile_expression( $domain, $arguments->[0], $params );
        $numerator = "($numerator)" if $arguments->[0]->kind ne 'field';
        return
          "(100.0 * COUNT(CASE WHEN $numerator = TRUE THEN 1 END) / "
          . $self->_nullif_sql( "COUNT($denominator)", '0' ) . ')';
    }
    return $self->_compile_on( $domain, $expression, $params ) if $kind eq 'on';
    return $self->_compile_date_trunc( $domain, $expression, $params )
      if $kind eq 'date_trunc';
    return $self->_compile_date_shortcut( $domain, $expression, $params )
      if $kind eq 'date_shortcut';
    return $self->_compile_dialect_expression( $domain, $expression, $params )
      if $kind eq 'count_bucket'
      || $kind eq 'bucket'
      || $kind eq 'datetime_format'
      || $kind eq 'epoch_datetime'
      || $kind eq 'text_search'
      || $kind eq 'text_rank';
    return
      ( $self->name eq 'postgresql' ? 'pg_catalog.btrim(' : 'TRIM(' )
      . $self->_compile_expression( $domain, $arguments->[0], $params ) . ')'
      if $kind eq 'trim';
    if ( $kind eq 'avg' || $kind eq 'sum' || $kind eq 'min' || $kind eq 'max' )
    {
        return
            uc($kind) . '('
          . $self->_compile_expression( $domain, $arguments->[0], $params )
          . ')';
    }
    if ( $STATISTICAL{$kind} ) {
        $self->_require_statistical_aggregates;
        return $self->_statistical_sql( $kind,
            $self->_compile_expression( $domain, $arguments->[0], $params ) );
    }
    if ( $kind eq 'sum_zero' ) {
        return
            'SUM(COALESCE('
          . $self->_compile_expression( $domain, $arguments->[0], $params )
          . ', 0))';
    }
    Selecto::Error->throw( 'invalid_query', "unsupported expression $kind" );
}

sub _require_statistical_aggregates {
    my ($self) = @_;
    Selecto::Error->throw( 'unsupported_feature',
        'adapter does not support standard deviation or variance' )
      unless $self->supports('statistical_aggregates');
    return;
}

sub _statistical_sql {
    my ( $self, $function, $argument ) = @_;
    return uc($function) . "($argument)";
}

sub _compile_window {
    my ( $self, $domain, $expression, $params, $instant ) = @_;
    Selecto::Error->throw( 'unsupported_feature',
        'adapter does not support window functions' )
      unless $self->supports('window_functions');
    my ( $function, $arguments, $over ) = @{ $expression->arguments };
    my %functions = map { $_ => 1 } qw(
      row_number rank dense_rank percent_rank cume_dist ntile
      lag lead first_value last_value nth_value
      count sum avg min max
      stddev_samp stddev_pop var_samp var_pop
    );
    Selecto::Error->throw( 'invalid_query', 'window function is not available' )
      unless defined($function) && $functions{$function};
    $self->_require_statistical_aggregates if $STATISTICAL{$function};
    Selecto::Error->throw( 'invalid_query',
        'window arguments must be an array' )
      unless ref($arguments) eq 'ARRAY';
    Selecto::Error->throw( 'invalid_query',
        'window specification must be an object' )
      unless ref($over) eq 'HASH';
    _validate_window_arity( $function, scalar @$arguments );
    my $form = _instant_window($expression)
      && $self->_temporal_form( $domain, $arguments->[0] );
    my $default = @$arguments == 3 && $function =~ /\A(?:lag|lead)\z/;

    # A default is a time beside those of the argument.
    return $self->_shown_instant_sql(
        '(' . $self->_compile_window( $domain, $expression, $params, 1 ) . ')',
        $params
    ) if !$instant && $default && ( $form // '' ) eq 'local';
    $instant ||= $default && ( $form // '' ) eq 'instant';
    my $argument_sql = join(
        ', ',
        map {
            my $argument = $arguments->[$_];
            !$instant || $_ == 1
              ? $self->_compile_expression( $domain, $argument, $params )
              : $argument->kind eq 'literal'
              ? $self->_compile_literal_instant( $argument, $params )
              : $self->_compile_instant_sql( $domain, $argument, $params )
        } 0 .. $#$arguments
    );
    $argument_sql = '*' if $function eq 'count' && !@$arguments;
    my $call =
        $STATISTICAL{$function}
      ? $self->_statistical_sql( $function, $argument_sql )
      : uc($function) . '(' . $argument_sql . ')';
    my @clauses;
    my $partitions = $over->{partition_by} // [];
    Selecto::Error->throw( 'invalid_query',
        'window partition_by must be an array' )
      unless ref($partitions) eq 'ARRAY';
    push @clauses,
      'PARTITION BY '
      . join( ', ',
        map { $self->_compile_expression( $domain, $_, $params ) }
          @$partitions )
      if @$partitions;
    my $orders = $over->{order_by} // [];
    Selecto::Error->throw( 'invalid_query', 'window order_by must be an array' )
      unless ref($orders) eq 'ARRAY';

    if (@$orders) {

        # A RANGE frame with an offset needs its single ORDER BY key, which
        # cannot then carry the NULL-placement key.
        my $null_keys = $self->_null_ordered_terms;
        Selecto::Error->throw( 'unsupported_feature',
'RANGE offset frames cannot order NULLs as PostgreSQL on this adapter'
          )
          if $null_keys
          && ref( $over->{frame} ) eq 'HASH'
          && uc( $over->{frame}{type} // 'rows' ) eq 'RANGE'
          && grep { ref($_) eq 'HASH' } @{ $over->{frame} }{qw(start end)};
        push @clauses, 'ORDER BY ' . join(
            ', ',
            map {
                Selecto::Error->throw( 'invalid_query',
                    'window order entry is invalid' )
                  unless ref($_) eq 'ARRAY'
                  && @$_ == 2
                  && ( $_->[1] eq 'asc' || $_->[1] eq 'desc' );
                (
                    $null_keys
                    ? '('
                      . $self->_compile_window_order( $domain, $_->[0],
                        $params, uc( $_->[1] ) )
                      . ' IS NULL) '
                      . uc( $_->[1] ) . ', '
                    : ''
                  )
                  . $self->_compile_window_order( $domain, $_->[0], $params,
                    uc( $_->[1] ) )
                  . ' '
                  . uc( $_->[1] );
            } @$orders
        );
    }
    push @clauses, $self->_compile_window_frame( $over->{frame} )
      if exists( $over->{frame} );
    return $call . ' OVER (' . join( ' ', @clauses ) . ')';
}

sub _compile_window_order {
    my ( $self, $domain, $expression, $params, $direction ) = @_;
    return $self->_compile_expression( $domain, $expression, $params )
      if ( $self->{_selecto_window_groups} // {} )
      ->{ _expression_key($expression) };
    return $self->_compile_order_expression( $domain, $expression, $params,
        $direction );
}

sub _compile_window_frame {
    my ( $self, $frame ) = @_;
    Selecto::Error->throw( 'invalid_query', 'window frame must be an object' )
      unless ref($frame) eq 'HASH';
    my $type = uc( $frame->{type} // 'rows' );
    Selecto::Error->throw( 'invalid_query',
        'window frame type must be rows, range, or groups' )
      unless $type eq 'ROWS' || $type eq 'RANGE' || $type eq 'GROUPS';
    Selecto::Error->throw( 'invalid_query',
        'window frame requires start and end boundaries' )
      unless exists( $frame->{start} ) && exists( $frame->{end} );
    my ( $start_sql, $start_position ) = _window_boundary( $frame->{start} );
    my ( $end_sql,   $end_position )   = _window_boundary( $frame->{end} );
    Selecto::Error->throw( 'invalid_query',
        'window frame start must not follow its end' )
      if $start_position > $end_position;
    return "$type BETWEEN $start_sql AND $end_sql";
}

sub _validate_window_arity {
    my ( $function, $count )   = @_;
    my ( $minimum,  $maximum ) = {
        row_number   => [ 0, 0 ],
        rank         => [ 0, 0 ],
        dense_rank   => [ 0, 0 ],
        percent_rank => [ 0, 0 ],
        cume_dist    => [ 0, 0 ],
        ntile        => [ 1, 1 ],
        lag          => [ 1, 3 ],
        lead         => [ 1, 3 ],
        first_value  => [ 1, 1 ],
        last_value   => [ 1, 1 ],
        nth_value    => [ 2, 2 ],
        count        => [ 0, 1 ],
        sum          => [ 1, 1 ],
        avg          => [ 1, 1 ],
        min          => [ 1, 1 ],
        max          => [ 1, 1 ],
        stddev_samp  => [ 1, 1 ],
        stddev_pop   => [ 1, 1 ],
        var_samp     => [ 1, 1 ],
        var_pop      => [ 1, 1 ],
    }->{$function}->@*;
    Selecto::Error->throw( 'invalid_query',
        "window function $function has an invalid number of arguments",
    ) if $count < $minimum || $count > $maximum;
}

sub _window_boundary {
    my ($boundary) = @_;
    if ( !ref($boundary) ) {
        my %named = (
            unbounded_preceding => 'UNBOUNDED PRECEDING',
            current_row         => 'CURRENT ROW',
            unbounded_following => 'UNBOUNDED FOLLOWING',
        );
        if ( defined($boundary) && exists( $named{$boundary} ) ) {
            my %positions = (
                unbounded_preceding => -9e99,
                current_row         =>  0,
                unbounded_following =>  9e99,
            );
            return ( $named{$boundary}, $positions{$boundary} );
        }
    }
    if ( ref($boundary) eq 'HASH' && keys(%$boundary) == 1 ) {
        for my $direction (qw(preceding following)) {
            next unless exists $boundary->{$direction};
            my $count = $boundary->{$direction};
            Selecto::Error->throw( 'invalid_query',
                'window frame offset must be a non-negative integer' )
              unless defined($count) && !ref($count) && "$count" =~ /\A\d+\z/;
            my $position =
              $direction eq 'preceding' ? -int($count) : int($count);
            return ( int($count) . ' ' . uc($direction), $position );
        }
    }
    Selecto::Error->throw( 'invalid_query',
        'window frame boundary is invalid' );
}

sub _compile_related_collection {
    my ( $self, $domain, $expression, $params ) = @_;
    return $self->_compile_related_collection_at( $domain, $expression, $params,
        undef, $self->_root_alias, );
}

sub _compile_related_collection_at {
    my ( $self, $domain, $expression, $params, $parent_path, $parent_alias ) =
      @_;
    my ( $association_name, $fields, $options ) = @{ $expression->arguments };
    $options //= {};
    Selecto::Error->throw( 'invalid_query',
        'related collection options are invalid' )
      unless ref($options) eq 'HASH'
      && !grep {
             $_ ne 'filters'
          && $_ ne 'order_by'
          && $_ ne 'limit'
          && $_ ne 'after'
          && $_ ne 'aggregate'
          && $_ ne 'values'
      } keys %$options;
    Selecto::Error->throw( 'invalid_query',
        'related values require one scalar child field' )
      if $options->{values}
      && ( ref($fields) ne 'ARRAY'
        || @$fields != 1
        || ref( $fields->[0] )
        || defined( $options->{aggregate} )
        || $expression->kind ne 'related_collection' );
    Selecto::Error->throw( 'invalid_query',
        'related collection association is invalid' )
      unless defined($association_name)
      && !ref($association_name)
      && "$association_name" =~
      /\A[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*\z/;
    if ( defined $parent_path ) {
        my $prefix = "$parent_path.";
        my $relative =
          index( $association_name, $prefix ) == 0
          ? substr( $association_name, length($prefix) )
          : '';
        Selecto::Error->throw( 'invalid_query',
            'nested related collections must traverse one child association',
        ) unless $relative =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
    }
    else {
        Selecto::Error->throw( 'invalid_query',
            'related collections must start at a direct association',
        ) if $association_name =~ /\./;
    }
    Selecto::Error->throw( 'invalid_query',
        'related collection fields are required' )
      unless ref($fields) eq 'ARRAY' && @$fields;
    my $resolved_association = $domain->resolve_association($association_name);
    local $self->{_selecto_pair_parent_types} =
        $self->_exact_identity_compare
      ? $self->_association_parent_types( $domain, $association_name )
      : undef;
    my $association = $resolved_association->{association};
    Selecto::Error->throw( 'invalid_query',
        'related collections require a to-many association' )
      unless $association->cardinality eq 'many'
      || $expression->kind eq 'related_rows';
    my $alias_suffix = $association_name;
    $alias_suffix =~ s/\./_/g;
    my $alias              = 'c_' . $alias_suffix;
    my $association_fields = $association->fields;
    my @collection_fields;

    # The nested collections are compiled first and may need it.
    $self->_own_tenant( $association, $parent_alias, $alias );

    for my $field (@$fields) {
        if ( !ref($field) ) {
            Selecto::Error->throw( 'invalid_query',
                'related collection field is invalid' )
              unless defined($field)
              && "$field" =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/
              && exists $association_fields->{$field};
            push @collection_fields,
              {
                key  => "$field",
                sql  => $self->_qualified( $alias, $field ),
                type => $association_fields->{$field},
              };
            next;
        }
        Selecto::Error->throw( 'invalid_query',
            'related collection field is invalid' )
          unless ref($field) eq 'HASH'
          && defined( $field->{key} )
          && !ref( $field->{key} )
          && length("$field->{key}")
          && blessed( $field->{expression} )
          && $field->{expression}->isa('Selecto::Expression');
        if (   $field->{expression}->kind eq 'related_collection'
            || $field->{expression}->kind eq 'related_rows' )
        {
            my $nested;
            my $sql = do {
                local $self->{_selecto_collection_out} = \$nested;
                $self->_compile_related_collection_at( $domain,
                    $field->{expression}, $params, $association_name, $alias, );
            };
            push @collection_fields,
              {
                key    => "$field->{key}",
                type   => 'json',
                sql    => $sql,
                nested => 1,
                ( defined($nested) ? ( collection => $nested ) : () ),
              };
            next;
        }
        my @paths = $self->_expression_field_paths( $field->{expression} );
        Selecto::Error->throw( 'invalid_query',
            'related collection expressions must reference one child field',
        ) unless @paths == 1;
        my $resolved = $domain->resolve( $paths[0] );
        Selecto::Error->throw( 'invalid_query',
            'related collection expression belongs to another association',
        ) unless ( $resolved->{association_path} // '' ) eq $association_name;
        local $self->{_join_aliases} =
          { %{ $self->{_join_aliases} // {} }, $association_name => $alias, };
        push @collection_fields,
          {
            key => "$field->{key}",
            sql => $self->_compile_expression(
                $domain, $field->{expression}, $params
            ),
            (
                $field->{expression}->kind eq 'field'
                ? ( type => $resolved->{type} )
                : ()
            ),
            (
                exists( $field->{stringify} )
                ? ( stringify => $field->{stringify} )
                : ()
            ),
          };
    }

    my $quoted_alias = $self->_sql_name($alias);
    my $table =
      $self->_association_source_sql( $association, $association_name );
    my $from = "$table AS $quoted_alias";
    my @direct_keys;
    if ( !$association->through ) {
        my $okeys = $association->owner_keys;
        my $rkeys = $association->related_keys;
        if ( @$okeys == 1 ) {
            my $related_key =
              $quoted_alias . '.' . $self->_sql_name( $rkeys->[0] );
            my $owner_key =
              $self->_association_owner_sql( $domain, $association_name,
                $params, $parent_alias );
            @direct_keys = ("$related_key = $owner_key");
        }
        else {
            for my $i ( 0 .. $#$okeys ) {
                push @direct_keys,
                    $quoted_alias . '.'
                  . $self->_sql_name( $rkeys->[$i] ) . ' = '
                  . $self->_qualified( $parent_alias, $okeys->[$i] );
            }
        }
    }
    my @predicates = (
        @direct_keys,
        $self->_join_condition_sql( $association, $parent_alias, $alias )
    );
    if ( defined $association->source_scope_key ) {
        push @predicates,
          $self->_identity_equal_sql(
            $quoted_alias . '.'
              . $self->_sql_name( $association->target_scope_key ),
            $self->_qualified( $parent_alias, $association->source_scope_key ),
            $self->_association_identity_exact(
                $association,
                $association->target_scope_key,
                $association->source_scope_key
            )
          );
    }
    if ( my $through = $association->through ) {
        my $bridge_alias        = 'ct_' . $alias_suffix;
        my $quoted_bridge_alias = $self->_sql_name($bridge_alias);
        my $bridge_table = $self->_physical_source_sql( $through->{table} );
        my @target_on;
        if ( ref( $through->{to} ) eq 'HASH' && keys %{ $through->{to} } ) {
            for my $bcol ( sort keys %{ $through->{to} } ) {
                my $tcol = $through->{to}{$bcol};
                push @target_on,
                    $quoted_bridge_alias . '.'
                  . $self->_sql_name($bcol) . ' = '
                  . $self->_join_target_key(
                    $quoted_alias . '.' . $self->_sql_name($tcol),
                    $through->{target_key_cast} );
            }
        }
        else {
            my $br_rkeys =
              ref( $through->{related_key} ) eq 'ARRAY'
              ? $through->{related_key}
              : [ $through->{related_key} ];
            my $tgt_rkeys = $association->related_keys;
            for my $i ( 0 .. $#$br_rkeys ) {
                push @target_on,
                    $quoted_bridge_alias . '.'
                  . $self->_sql_name( $br_rkeys->[$i] ) . ' = '
                  . $self->_join_target_key(
                    $quoted_alias . '.' . $self->_sql_name( $tgt_rkeys->[$i] ),
                    $through->{target_key_cast}
                  );
            }
        }
        @predicates = ();
        if ( defined $through->{source_scope_key} ) {
            my $exact = $self->_association_identity_exact( $association,
                $through->{target_scope_key}, undef );
            push @predicates,
              $self->_identity_equal_sql(
                $quoted_bridge_alias . '.'
                  . $self->_sql_name( $through->{through_scope_key} ),
                $self->_qualified(
                    $parent_alias, $through->{source_scope_key}
                ),
                $exact
              );
            push @target_on,
              $self->_identity_equal_sql(
                $quoted_bridge_alias . '.'
                  . $self->_sql_name( $through->{through_scope_key} ),
                $quoted_alias . '.'
                  . $self->_sql_name( $through->{target_scope_key} ),
                $exact
              );
        }

        # ON precedes WHERE in the emitted SQL, so bind target predicates first.
        # Do not bind the discarded direct-association predicate for this path.
        push @target_on,
          $self->_constant_join_predicates( $alias, $association->_pins,
            $params, $association_fields, $association->table );
        if ( ref( $association->v3_where ) eq 'ARRAY'
            && @{ $association->v3_where } )
        {
            my $tgt_cols =
                 ref( $domain->{v3_tables} ) eq 'HASH'
              && defined( $association->queryable )
              && ref( $domain->{v3_tables}{ $association->queryable } ) eq
              'HASH'
              ? $domain->{v3_tables}{ $association->queryable }{columns}
              : undef;
            my ( $w_only, $w_corr ) =
              $self->_compile_v3_assoc_where( $domain, $association->v3_where,
                $alias, $parent_alias, $params, $tgt_cols,
                $association->table, $association_name );
            push @target_on, @$w_only, @$w_corr;
        }
        push @target_on,
          $self->_tenant_bound_sql( $association, $alias, $params );
        my ( $bridge_bound, $bridge_pair ) =
          $self->_bridge_bound_sql( $domain, $association_name, $bridge_alias,
            $parent_alias, $alias, $params );
        push @target_on, @$bridge_bound;
        my @bridge_from;
        if ( ref( $through->{from} ) eq 'HASH' && keys %{ $through->{from} } ) {
            my @fkeys = sort keys %{ $through->{from} };
            if ( @fkeys == 1 ) {
                my $bcol = $through->{from}{ $fkeys[0] };
                @bridge_from = (
                        $quoted_bridge_alias . '.'
                      . $self->_sql_name($bcol) . ' = '
                      . $self->_association_owner_sql(
                        $domain, $association_name, $params, $parent_alias
                      )
                );
            }
            else {
                for my $ocol (@fkeys) {
                    my $bcol = $through->{from}{$ocol};
                    push @bridge_from,
                        $quoted_bridge_alias . '.'
                      . $self->_sql_name($bcol) . ' = '
                      . $self->_qualified( $parent_alias, $ocol );
                }
            }
        }
        else {
            my $br_okeys =
              ref( $through->{owner_key} ) eq 'ARRAY'
              ? $through->{owner_key}
              : [ $through->{owner_key} ];
            my $own_keys = $association->owner_keys;
            if ( @$br_okeys == 1 ) {
                @bridge_from = (
                        $quoted_bridge_alias . '.'
                      . $self->_sql_name( $br_okeys->[0] ) . ' = '
                      . $self->_association_owner_sql(
                        $domain, $association_name, $params, $parent_alias
                      )
                );
            }
            else {
                for my $i ( 0 .. $#$br_okeys ) {
                    push @bridge_from,
                        $quoted_bridge_alias . '.'
                      . $self->_sql_name( $br_okeys->[$i] ) . ' = '
                      . $self->_qualified( $parent_alias, $own_keys->[$i] );
                }
            }
        }
        unshift @predicates, @bridge_from;
        push @predicates,
          $self->_constant_join_predicates( $bridge_alias, $through->{where},
            $params, undef, $through->{table} );
        if ( ref( $through->{v3_where} ) eq 'ARRAY'
            && @{ $through->{v3_where} } )
        {
            my $br_cols =
                 ref( $domain->{v3_tables} ) eq 'HASH'
              && defined( $through->{schema} )
              && ref( $domain->{v3_tables}{ $through->{schema} } ) eq 'HASH'
              ? $domain->{v3_tables}{ $through->{schema} }{columns}
              : undef;
            my ( $b_only, $b_corr ) =
              $self->_compile_v3_assoc_where( $domain, $through->{v3_where},
                $bridge_alias,     $parent_alias, $params, $br_cols,
                $through->{table}, $association_name );
            push @predicates, @$b_only, @$b_corr;
        }
        push @predicates, ( map { $_->($params) } @$bridge_pair ),
          $self->_tenant_pair_sql( $association, $parent_alias, $alias,
            $params ),
          $self->_v3_extra_scope_pairs_sql( $association, $parent_alias,
            $alias ),
          $self->_v3_unbound_scopes_sql( $association, $alias, $params ),
          $self->_compile_v3_many_required( $domain, $association_name, $alias,
            $params );
        $from =
"$bridge_table AS $quoted_bridge_alias INNER JOIN $table AS $quoted_alias ON "
          . join( ' AND ', @target_on );
    }
    else {
        push @predicates,
          $self->_constant_join_predicates( $alias, $association->_pins,
            $params, $association_fields, $association->table );
        if ( ref( $association->v3_where ) eq 'ARRAY'
            && @{ $association->v3_where } )
        {
            my $tgt_cols =
                 ref( $domain->{v3_tables} ) eq 'HASH'
              && defined( $association->queryable )
              && ref( $domain->{v3_tables}{ $association->queryable } ) eq
              'HASH'
              ? $domain->{v3_tables}{ $association->queryable }{columns}
              : undef;
            my ( $w_only, $w_corr ) =
              $self->_compile_v3_assoc_where( $domain, $association->v3_where,
                $alias, $parent_alias, $params, $tgt_cols,
                $association->table, $association_name );
            push @predicates, @$w_only, @$w_corr;
        }
        push @predicates,
          $self->_tenant_pair_sql( $association, $parent_alias, $alias,
            $params ),
          $self->_tenant_bound_sql( $association, $alias, $params ),
          $self->_v3_extra_scope_pairs_sql( $association, $parent_alias,
            $alias ),
          $self->_v3_unbound_scopes_sql( $association, $alias, $params ),
          $self->_compile_v3_many_required( $domain, $association_name, $alias,
            $params );
    }
    my $filters = $options->{filters} // [];
    Selecto::Error->throw( 'invalid_query',
        'related collection filters are invalid' )
      unless ref($filters) eq 'ARRAY';
    for my $filter (@$filters) {
        Selecto::Error->throw( 'invalid_query',
            'related collection filter is invalid' )
          unless ref($filter) eq 'ARRAY'
          && @$filter == 2
          && defined( $filter->[0] )
          && !ref( $filter->[0] )
          && exists( $association_fields->{ $filter->[0] } );
        my $path = "$association_name.$filter->[0]";
        my $type = $domain->resolve($path)->{type};
        if ( $type =~ /\A(?:jsonb?|array)\z/ && defined( $filter->[1] ) ) {
            local $self->{_join_aliases} = { %{ $self->{_join_aliases} // {} },
                $association_name => $alias };
            push @predicates,
              $self->_compile_structured_compare(
                $domain,
                Selecto::Expression->structured_compare(
                    $path, 'eq', $filter->[1]
                ),
                $params
              );
            next;
        }
        Selecto::Error->throw( 'invalid_query',
            'related collection scalar filter must be a literal' )
          if ref( $filter->[1] ) && !JSON::PP::is_bool( $filter->[1] );
        my $instant = defined( $filter->[1] )
          && $self->_bound_instant( $domain,
            Selecto::Expression->field($path) );
        if ($instant) {
            push @predicates,
              $self->_instant_column_sql( $instant,
                $self->_qualified( $alias, $filter->[0] ) )
              . ' = '
              . $self->_compile_instant_bound( $domain, $instant, $filter->[1],
                $params );
            next;
        }
        push @predicates,
          $self->_identity_values_sql(
            $self->_qualified( $alias, $filter->[0] ),
            [ $filter->[1] ],
            $params,
            defined( $filter->[1] )
              && !ref( $filter->[1] )
              && $self->_related_filter_exact(
                $domain, "$association_name.$filter->[0]"
              )
          );
    }
    my $where = join( ' AND ', @predicates );
    if ( defined $options->{aggregate} ) {
        my $metadata = $association_fields->{ $fields->[0] };
        my $type     = ref($metadata) eq 'HASH' ? $metadata->{type} : $metadata;
        Selecto::Error->throw( 'invalid_query', 'related aggregate is invalid' )
          unless ( $options->{aggregate} eq 'sum'
            || $options->{aggregate} eq 'count' )
          && @collection_fields == 1
          && !ref( $fields->[0] )
          && defined($type)
          && ( $options->{aggregate} eq 'count'
            || "$type" =~ /\A(?:integer|decimal|float|number|numeric)\z/ )
          && !@{ $options->{order_by} // [] }
          && !defined( $options->{limit} )
          && !defined( $options->{after} );
        return
            '(SELECT COUNT('
          . $collection_fields[0]{sql}
          . ') FROM '
          . $from
          . ' WHERE '
          . $where . ')'
          if $options->{aggregate} eq 'count';
        return
            '(SELECT COALESCE(SUM('
          . $collection_fields[0]{sql}
          . '), 0) FROM '
          . $from
          . ' WHERE '
          . $where . ')';
    }
    my $orders = $options->{order_by} // [];
    Selecto::Error->throw( 'invalid_query',
        'related collection ordering is invalid' )
      unless ref($orders) eq 'ARRAY';
    Selecto::Error->throw( 'unsupported_feature',
        'ordered related collections require a certified dialect',
      )
      if @$orders
      && $self->name ne 'postgresql'
      && !$self->supports('ordered_related_collections');
    my @order_sql;
    for my $spec (@$orders) {
        my ( $field, $direction ) = ref($spec) eq 'ARRAY' ? @$spec : ();
        Selecto::Error->throw( 'invalid_query',
            'related collection ordering is invalid' )
          unless ref($spec) eq 'ARRAY'
          && @$spec == 2
          && defined($field)
          && !ref($field)
          && exists( $association_fields->{$field} )
          && defined($direction)
          && !ref($direction)
          && "$direction" =~ /\A(?:asc|desc)\z/i;
        push @order_sql,
          $self->_related_collection_order_term( $alias, $field, $direction );
    }
    my @primary_keys = $association->_target_primary_keys;
    my $order =
      join ', ', @order_sql
      ? @order_sql
      : map { $quoted_alias . '.' . $self->_sql_name($_) } @primary_keys;
    $order = undef unless length $order;
    my $limit = $options->{limit};
    Selecto::Error->throw( 'invalid_query',
        'per-parent collection cursor requires a limit' )
      if defined( $options->{after} ) && !defined($limit);
    if ( defined $limit ) {
        Selecto::Error->throw( 'invalid_query',
            'per-parent collection limit is invalid' )
          unless !ref($limit) && "$limit" =~ /\A[1-9][0-9]*\z/ && @order_sql;
        Selecto::Error->throw( 'unsupported_feature',
            'per-parent collection limits require a certified dialect',
          )
          unless $self->name eq 'postgresql'
          || $self->supports('bounded_related_collections');
        Selecto::Error->throw( 'invalid_query',
            'per-parent collection limit requires a target primary key',
          )
          if !@primary_keys
          || grep { !exists( $association_fields->{$_} ) } @primary_keys;
        my @stable_orders = map { [ $_->[0], lc( $_->[1] ) ] } @$orders;
        for my $primary_key (@primary_keys) {
            next if grep { $_->[0] eq $primary_key } @$orders;
            push @order_sql,
              $self->_related_collection_order_term( $alias, $primary_key,
                'asc' );
            push @stable_orders, [ $primary_key, 'asc' ];
            $order = join( ', ', @order_sql );
        }
        if ( defined $options->{after} ) {
            my $parent_primary_key =
              defined($parent_path)
              ? $domain->resolve_association($parent_path)->{association}
              ->target_primary_key
              : $domain->primary_key;
            Selecto::Error->throw( 'invalid_query',
                'per-parent collection cursor requires a parent primary key',
              )
              unless defined($parent_primary_key) && !ref($parent_primary_key);
            my $parent_identity =
              $self->_qualified( $parent_alias, $parent_primary_key );
            $where .= ' AND '
              . $self->_related_collection_cursor_predicate( $params, $alias,
                $parent_identity, \@stable_orders, $options->{after} );
        }

        # The bounded source must not read private physical columns merely
        # because they share a relation with the requested projection. Keep
        # only selectors, sort keys and parent keys needed by nested children.
        my %needed = map { $_->[0] => 1 } @stable_orders;
        for my $field (@$fields) {
            if ( !ref($field) ) { $needed{$field} = 1; next; }
            my $expr = $field->{expression};
            if (   $expr->kind eq 'related_rows'
                || $expr->kind eq 'related_collection' )
            {
                my $nested =
                  $domain->resolve_association( $expr->arguments->[0] )
                  ->{association};
                my @owner_fields;
                for my $okey ( @{ $nested->owner_keys } ) {
                    my $computed =
                      $domain->_field_metadata_view("$association_name.$okey")
                      ->{computed};
                    if ( ref($computed) eq 'HASH' ) {
                        push @owner_fields,
                          Selecto::ValueExpression->dependencies(
                            $computed->{expression} );
                    }
                    else {
                        push @owner_fields, $okey;
                    }
                }
                $needed{$_} = 1
                  for grep { defined($_) } (
                    @owner_fields, $nested->source_scope_key,
                    $nested->source_tenant_field
                  );
            }
            else {
                for my $path ( $self->_expression_field_paths($expr) ) {
                    my $r = $domain->resolve($path);
                    $needed{ $r->{field} } = 1
                      if ( $r->{association_path} // '' ) eq $association_name;
                }
            }
        }
        ( $from, $where, $limit ) =
          $self->_bounded_related_collection_source( $from, $where, $order,
            int($limit), $quoted_alias, [ sort keys %needed ] );
    }

    # How each member of a child record decodes: by its declared type, as
    # text when stringified, or as a nested collection.
    # A list of values has the one member's decoding instead of a record's.
    my %members = map {
        (
              $_->{key} => $_->{collection} ? { collection => $_->{collection} }
            : $_->{stringify}       ? { type => 'text' }
            : defined( $_->{type} ) ? { type => "$_->{type}" }
            :                         {}
        )
    } @collection_fields;
    ${ $self->{_selecto_collection_out} } =
      $options->{values} ? [ values %members ] : \%members
      if ref( $self->{_selecto_collection_out} ) eq 'SCALAR';
    return $self->_compile_related_collection_sql(
        {
            fields       => \@collection_fields,
            quoted_alias => $quoted_alias,
            from         => $from,
            where        => $where,
            order        => $order,
            ( defined($limit)    ? ( limit  => $limit ) : () ),
            ( $options->{values} ? ( values => 1 )      : () ),
        }
    );
}

# Bounds one parent's children to $limit rows in $order. Returns the new
# source, predicate and a limit the aggregate itself must still apply (undef
# when the source already applies it).
sub _bounded_related_collection_source {
    my ( $self, $from, $where, $order, $limit, $quoted_alias, $fields ) = @_;
    my $projection =
      ref($fields) eq 'ARRAY' && @$fields
      ? join( ', ',
        map { $quoted_alias . '.' . $self->_sql_name($_) } @$fields )
      : $quoted_alias . '.*';
    return (
        '(SELECT '
          . $projection
          . ' FROM '
          . $from
          . ' WHERE '
          . $where
          . ' ORDER BY '
          . $order
          . ' LIMIT '
          . int($limit) . ') AS '
          . $quoted_alias,
        'TRUE', undef
    );
}

sub _related_collection_order_term {
    my ( $self, $alias, $field, $direction ) = @_;
    return $self->_qualified( $alias, $field ) . ' ' . uc($direction);
}

sub _related_collection_cursor_predicate {
    my ( $self, $params, $alias, $owner_key, $orders, $cursor ) = @_;
    Selecto::Error->throw( 'invalid_query',
        'per-parent collection cursor is invalid' )
      unless ref($cursor) eq 'HASH'
      && keys(%$cursor) == 2
      && exists( $cursor->{parent_key} )
      && exists( $cursor->{values} )
      && defined( $cursor->{parent_key} )
      && !ref( $cursor->{parent_key} )
      && ref( $cursor->{values} ) eq 'ARRAY'
      && @{ $cursor->{values} } == @$orders
      && !grep { ref($_) } @{ $cursor->{values} };

    push @$params, $cursor->{parent_key};
    my $parent_marker = $self->placeholder( scalar @$params );
    my @terms;
    for my $index ( 0 .. $#$orders ) {
        my @prefix;
        for my $prior ( 0 .. $index - 1 ) {
            my $column = $self->_qualified( $alias, $orders->[$prior][0] );
            my $value  = $cursor->{values}[$prior];
            if ( defined $value ) {
                push @$params, $value;
                push @prefix,
                  $self->_distinct_sql( $column,
                    $self->placeholder( scalar @$params ), 1 );
            }
            else {
                push @prefix, $column . ' IS NULL';
            }
        }
        my ( $field, $direction ) = @{ $orders->[$index] };
        my $column = $self->_qualified( $alias, $field );
        my $value  = $cursor->{values}[$index];
        my $comparison;
        if ( !defined $value ) {
            $comparison =
              $direction eq 'desc' ? "$column IS NOT NULL" : 'FALSE';
        }
        else {
            push @$params, $value;
            my $marker = $self->placeholder( scalar @$params );
            $comparison =
              $direction eq 'desc'
              ? "$column < $marker"
              : "($column > $marker OR $column IS NULL)";
        }
        push @terms, '(' . join( ' AND ', @prefix, $comparison ) . ')';
    }
    return
        '('
      . $self->_distinct_sql( $owner_key, $parent_marker, 0 ) . ' OR ('
      . join( ' OR ', @terms ) . '))';
}

# One child of a collection as a JSON value: a record built by $object, or the
# bare value of a related_values list.
sub _related_collection_record_sql {
    my ( $self, $spec, $object ) = @_;
    return $self->_related_collection_member_sql( $spec->{fields}[0], 1 )
      if $spec->{values};
    my @pairs = $self->_related_collection_json_pairs( $spec->{fields},
        $spec->{quoted_alias}, 1 );
    return $object . '(' . join( ', ', @pairs ) . ')';
}

sub _related_collection_json_pairs {
    my ( $self, $fields, $quoted_alias, $exact_decimals_as_text ) = @_;
    return map {
        my $key = $_->{key};
        Selecto::Error->throw( 'invalid_query',
            'related collection key must be an identifier path' )
          unless defined($key)
          && !ref($key)
          && "$key" =~
          /\A[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*\z/;
        "'$key', "
          . $self->_related_collection_member_sql( $_, $exact_decimals_as_text )
    } @$fields;
}

sub _related_collection_member_sql {
    my ( $self, $field, $exact_decimals_as_text ) = @_;
    my $sql = $self->_related_collection_value_sql($field);
    return $self->_related_collection_exact_text_sql($sql)
      if $exact_decimals_as_text
      && !$field->{stringify}
      && defined( $field->{type} )
      && $field->{type} =~ /\A(?:decimal|numeric|number)\z/;
    return $sql;
}

sub _related_collection_value_sql {
    my ( $self, $field ) = @_;
    return $field->{stringify}
      ? $self->_related_collection_text_sql( $field->{sql} )
      : $field->{sql};
}

# Whether a declared type is a JSON document, a map or an array. A database
# that keeps such a column as text reads it back as JSON inside a collection.
sub _structured_type {
    my ($type) = @_;
    return ( $type // '' ) =~
      /\A(?:jsonb?|map|object|array|array_.*|.*\[\])\z/is ? 1 : 0;
}

sub _related_collection_text_sql {
    my ( $self, $sql ) = @_;
    return "CAST($sql AS TEXT)";
}

# A declared decimal inside a collection is projected as the database's text
# for it, so decoding the JSON never routes it through a float.
sub _related_collection_exact_text_sql {
    my ( $self, $sql ) = @_;
    return $self->_related_collection_text_sql($sql);
}

sub _expression_field_paths {
    my ( $self, $expression ) = @_;
    return ()
      unless blessed($expression) && $expression->isa('Selecto::Expression');
    return ( $expression->arguments->[0] ) if $expression->kind eq 'field';
    return Selecto::Expression->field_references($expression)
      if $expression->kind eq 'exists';
    my @paths;
    for my $argument ( @{ $expression->arguments } ) {
        if ( blessed($argument) && $argument->isa('Selecto::Expression') ) {
            push @paths, $self->_expression_field_paths($argument);
        }
        elsif ( ref($argument) eq 'ARRAY' ) {
            push @paths, map { $self->_expression_field_paths($_) } @$argument;
        }
        elsif ( ref($argument) eq 'HASH' ) {
            push @paths,
              map { $self->_expression_field_paths( $argument->{$_} ) }
              sort keys %$argument;
        }
    }
    my %seen;
    return grep { !$seen{$_}++ } @paths;
}

# Selected nested Detail only. Estimate an upper bound on projected JSON bytes
# using scalar byte lengths before constructing any child JSON. JSON escaping
# uses at most six bytes per source byte; keys and punctuation are fixed. CASE
# gates the scalar aggregate subquery, rather than gating an aggregate in the
# same SELECT (which PostgreSQL would evaluate before CASE).
sub _guard_collection_json {
    my ( $self, $sql, $spec ) = @_;
    my $budget = $self->{_selecto_collection_json_budget};
    return $sql unless defined $budget;
    Selecto::Error->throw( 'unsupported_feature',
        'projected collection bytes require a certified dialect' )
      unless $self->name eq 'postgresql' || $self->name eq 'sqlite';
    my ( @terms, @large );
    for my $field ( @{ $spec->{fields} } ) {
        my $value = $self->_related_collection_value_sql($field);
        my $size =
          $self->name eq 'postgresql'
          ? "OCTET_LENGTH(CAST($value AS TEXT))"
          : "LENGTH(CAST($value AS BLOB))";
        push @large, "COALESCE($size, 0) > 16384";
        push @terms,
          ( length( $field->{key} ) + 8 ) . " + 6 * COALESCE($size, 4)";
    }
    my $estimate = '3 + ' . join( ' + ', @terms );
    my $overflow =
        '(SELECT CASE WHEN COALESCE(SUM('
      . $estimate
      . '), 0) + 2 > '
      . int($budget)
      . ' OR COALESCE(MAX(CASE WHEN '
      . join( ' OR ', @large )
      . ' THEN 1 ELSE 0 END), 0) > 0'
      . ' THEN 1 ELSE 0 END FROM '
      . $spec->{from}
      . ' WHERE '
      . $spec->{where} . ')';
    my $marker = q{'[{"__selecto_nested_byte_overflow":true}]'};
    $marker .= '::json' if $self->name eq 'postgresql';
    return "(CASE WHEN $overflow = 1 THEN $marker ELSE $sql END)";
}

sub _related_collection_aggregate_sql {
    my ( $self, $aggregate, $from, $where, $empty ) = @_;
    return "COALESCE((SELECT $aggregate FROM $from WHERE $where), $empty)";
}

sub _compile_related_collection_sql {
    my ( $self, $spec ) = @_;
    Selecto::Error->throw( 'unsupported_feature',
        'related collections are not supported by adapter ' . $self->name,
    );
}

# SQLite uses the declared key type to restore affinity lost by CASE.
sub _computed_owner_key_type {
    my ( $self, $domain, $path ) = @_;
    return unless defined($domain) && !defined( $self->{_v3_local_alias} );
    return
      unless ref( $domain->_field_metadata_view($path)->{computed} ) eq 'HASH';
    my $resolved = $domain->resolve($path);
    my $contract = $domain->_contract_view;
    my $owner =
        $resolved->{association}
      ? $contract->{schemas}{ $resolved->{association}->queryable }
      : $contract->{source};
    my $associations = $owner->{associations} // {};
    return
      unless grep {
        my $ok = $_->{owner_key};
        ref($ok) eq 'ARRAY'
          ? ( grep { $_ eq $resolved->{field} } @$ok )
          : ( ( $ok // '' ) eq $resolved->{field} );
      } values %$associations;
    return $resolved->{type};
}

# Resolve a named computed key through the same field compiler used by SELECT,
# GROUP BY and predicates. Physical keys keep their original SQL byte for byte.
sub _association_owner_sql {
    my ( $self, $domain, $path, $params, $parent_alias ) = @_;
    my $association = $domain->resolve_association($path)->{association};
    my @parent      = split /\./, $path;
    pop @parent;
    local $self->{_join_aliases} = {
        %{ $self->{_join_aliases} // {} },
        (
            @parent && defined($parent_alias)
            ? ( join( '.', @parent ) => $parent_alias )
            : ()
        )
    };
    my $key_path = join( '.', @parent, $association->owner_key );
    my $metadata = $domain->_field_metadata_view($key_path);
    return $self->_field_sql( $domain, $key_path, $params )
      if ref( $metadata->{computed} ) eq 'HASH';
    return $self->_qualified(
        $parent_alias // (
              @parent
            ? $self->_join_alias( join( '.', @parent ) )
            : $self->_root_alias
        ),
        $association->owner_key
    );
}

sub _field_sql {
    my ( $self, $domain, $path, $params ) = @_;
    my @segments = split /\./, "$path", -1;
    if ( @segments == 1 && defined $self->{_v3_local_alias} ) {
        my $col =
          ref( $self->{_v3_local_columns} ) eq 'HASH'
          ? $self->{_v3_local_columns}{ $segments[0] }
          : undef;
        if (   ref($col) eq 'HASH'
            && ref( $col->{computed} ) eq 'HASH'
            && !$self->{_v3_local_computed_seen}{ $segments[0] } )
        {
            local $self->{_v3_local_computed_seen} = {
                %{ $self->{_v3_local_computed_seen} // {} },
                $segments[0] => 1,
            };
            my $comp = $col->{computed};
            my $kind = $comp->{kind} // '';
            my $expr = $comp->{expression};
            if ( !blessed($expr) ) {
                if ( $kind eq 'temporal_delta' || $kind eq 'bucket' ) {
                    require Selecto::Domain::Synthetic;
                    require Selecto::ValueExpression;
                    my $cols     = $self->{_v3_local_columns};
                    my $raw_expr = Selecto::Domain::Synthetic->expand(
                        $segments[0],
                        $comp,
                        sub {
                            my $c = $cols->{ $_[0] };
                            return ref($c) eq 'HASH' ? $c->{type} : undef;
                        }
                    );
                    $expr =
                      ref($raw_expr) eq 'ARRAY'
                      ? Selecto::ValueExpression->parse($raw_expr)
                      : $raw_expr;
                }
                elsif ( $kind eq 'expression' && ref($expr) eq 'ARRAY' ) {
                    require Selecto::ValueExpression;
                    $expr = Selecto::ValueExpression->parse($expr);
                }
            }
            if ( $kind eq 'predicate' && defined($expr) ) {
                my $pred =
                  blessed($expr)
                  ? $expr
                  : Selecto::Expression->from_filter_ast($expr);
                return
                  '('
                  . $self->_compile_expression( $domain, $pred, $params ) . ')';
            }
            return
                '('
              . $self->_compile_value_expression( $domain, $expr, $params )
              . ')'
              if defined($expr);
        }
        return $self->_qualified( $self->{_v3_local_alias}, $segments[0] );
    }
    if (   @segments == 2
        && ref( $self->{_query_sources} ) eq 'HASH'
        && exists( $self->{_query_sources}{ $segments[0] } ) )
    {
        Selecto::Error->throw( 'unknown_field',
            "unknown query-source field $path" )
          unless $self->{_query_sources}{ $segments[0] }{ $segments[1] };
        my $sql  = $self->_qualified( $segments[0], $segments[1] );
        my $spec = $self->_source_column($path);
        return
             $spec
          && $spec->{form} eq 'local'
          && !$self->{_suppress_field_timezone} && !$self->{_selecto_on_raw}
          ? $self->_shown_instant_sql( $sql, $params, $spec->{zone} )
          : $sql;
    }
    my $resolved = $domain->resolve($path);
    if ( !$resolved->{association} ) {
        my $metadata = $domain->field_metadata($path);
        if ( ref( $metadata->{computed} ) eq 'HASH' ) {
            local $self->{_selecto_field_prefix};
            return $self->_compile_computed_field( $domain, $path,
                $metadata->{computed}, $params );
        }
    }
    else {
        # A joined relation's computed field compiles over that join: the
        # fields its body names are the relation's own.
        my $metadata = eval { $domain->_field_metadata_view("$path") };
        if (   ref($metadata) eq 'HASH'
            && ref( $metadata->{computed} ) eq 'HASH' )
        {
            my $computed = $metadata->{computed};
            my $kind     = $computed->{kind} // '';
            Selecto::Error->throw(
                'unsupported_feature',
'a joined relation\'s association_exists computed field is not available through the join',
                { field => "$path" }
              )
              if $kind eq 'association_exists'
              || $kind eq 'association_aggregate';

            # A joined schema's computed columns are not checked when the
            # domain is parsed: a reference cycle is refused here, and a value
            # expression is parsed (typed) as the root's are.
            Selecto::Error->throw(
                'invalid_domain',
                'computed column references itself',
                { field => "$path" }
            ) if $self->{_selecto_computed_stack}{"$path"};
            local $self->{_selecto_computed_stack} =
              { %{ $self->{_selecto_computed_stack} // {} }, "$path" => 1 };
            if ( $kind eq 'expression' ) {
                require Selecto::ValueExpression;
                my $ast = eval {
                    Selecto::ValueExpression->parse( $computed->{expression} );
                };
                Selecto::Error->throw(
                    'invalid_domain',
                    'computed value expression is invalid',
                    { field => "$path" }
                ) unless defined $ast;
                $computed = { %$computed, expression => $ast };
            }
            local $self->{_selecto_field_prefix} =
              "$resolved->{association_path}.";
            return $self->_compile_computed_field( $domain, $path, $computed,
                $params );
        }
    }
    my $table_alias =
        $resolved->{association}
      ? $self->_join_alias( $resolved->{association_path} )
      : $self->_root_alias;
    my $sql = $self->_sql_name($table_alias) . '.'
      . $self->_sql_name( $resolved->{field} );
    my $association = $resolved->{association};
    if (   $association
        && $association->join_mode eq 'star_dimension'
        && defined( $association->display_fallback )
        && $association->display_fallback eq 'dimension_key'
        && $resolved->{field} eq $association->display_field )
    {
        my @association_path = split /\./, $resolved->{association_path};
        pop @association_path;
        my $owner_alias =
            @association_path
          ? $self->_join_alias( join( '.', @association_path ) )
          : $self->_root_alias;
        my $key_sql = $self->_sql_name($owner_alias) . '.'
          . $self->_sql_name( $association->dimension_key );
        my $key_path =
          @association_path
          ? join( '.', @association_path, $association->dimension_key )
          : $association->dimension_key;
        $key_sql =
          _text_case_sql( $key_sql,
            $domain->_field_metadata_view($key_path)->{text_case},
          );
        $sql = "COALESCE($sql, $key_sql)";
    }
    elsif ( $self->{_field_types} ) {

        # The declared type of a stored field this compile read, for
        # _canonical_kind.
        $self->{_field_types}{"$path"} = $resolved->{type};
    }
    my $localize = !$self->{_selecto_on_raw}
      && ( $resolved->{type} eq 'utc_datetime'
        || $resolved->{type} eq 'epoch_datetime' )
      && !$self->{_suppress_field_timezone}
      && defined( $self->_read_timezone );

    # A naive column holding UTC becomes a true instant wherever the value is
    # used as one: before a zone conversion, and in instant formats.
    $sql = $self->_compile_naive_utc_instant_sql($sql)
      if $resolved->{type} eq 'utc_datetime'
      && !$self->{_selecto_on_raw}
      && ( $localize
        || $self->{_suppress_field_timezone}
        || $self->{_instant_fields} )
      && ( $domain->field_storage($path) // '' ) eq 'naive_utc';
    return $sql unless $localize;
    return $self->_compile_timezone_sql( $sql, $resolved->{type},
        $self->_read_timezone, $params, );
}

sub _settled_value {
    my ( $self, $domain, $ast ) = @_;
    require Selecto::ValueExpression;
    my $resolve =
      sub { return $self->_value_field_type( $domain, $_[0] ); };
    my $value = Selecto::ValueExpression->settle( $ast, $resolve );
    Selecto::ValueExpression->infer( $value, resolve => $resolve );
    return $value;
}

sub _value_field_type {
    my ( $self, $domain, $path ) = @_;
    if ( ref($path) eq 'ARRAY' ) {
        my $column = $path->[1];
        my $type =
          ref( $self->{_previous} ) eq 'HASH'
          ? $self->{_previous}{types}{$column}
          : undef;
        Selecto::Error->throw(
            'invalid_value_expression',
            'previous must name a typed column of the recursive member',
            { column => $column },
        ) unless defined $type;
        return $type;
    }
    my @segments = split /\./, "$path", -1;
    if (   @segments == 1
        && defined( $self->{_v3_local_alias} )
        && ref( $self->{_v3_local_columns} ) eq 'HASH'
        && ref( $self->{_v3_local_columns}{ $segments[0] } ) eq 'HASH' )
    {
        return $self->{_v3_local_columns}{ $segments[0] }{type};
    }
    if (   @segments == 2
        && ref( $self->{_query_sources} ) eq 'HASH'
        && exists( $self->{_query_sources}{ $segments[0] } ) )
    {
        Selecto::Error->throw(
            'invalid_value_expression',
            'value expressions may reference only governed domain fields',
            { field => $path },
        );
    }
    return $domain->resolve($path)->{type};
}

sub _text_case_sql {
    my ( $sql, $text_case ) = @_;
    return "UPPER($sql)" if defined($text_case) && $text_case eq 'uppercase';
    return "LOWER($sql)" if defined($text_case) && $text_case eq 'lowercase';
    return $sql;
}

sub _compile_computed_field {
    my ( $self, $domain, $path, $computed, $params ) = @_;
    Selecto::Error->throw( 'invalid_domain', 'unsupported computed field' )
      unless $computed->{kind} eq 'association_exists'
      || $computed->{kind} eq 'predicate'
      || $computed->{kind} eq 'expression'
      || $computed->{kind} eq 'coalesce_fields'
      || $computed->{kind} eq 'association_aggregate';
    my $instant = delete local $self->{_selecto_computed_instant};
    if ( $computed->{kind} eq 'association_aggregate' ) {
        require Selecto::SQL::AssociationAggregate;
        return Selecto::SQL::AssociationAggregate->compile( $self, $domain,
            $path, $computed, $params );
    }
    if ( $instant && $computed->{kind} eq 'coalesce_fields' ) {
        my $prefix = $self->{_selecto_field_prefix} // '';
        return 'COALESCE('
          . join( ', ',
            map { $self->_instant_field_sql( $domain, $prefix . $_, $params ) }
              @{ $computed->{fields} } ) . ')';
    }
    return '('
      . $self->_compile_instant_value( $domain, $computed->{expression},
        $params )
      . ')'
      if $instant && $computed->{kind} eq 'expression';
    if ( $computed->{kind} eq 'expression' ) {
        return '('
          . $self->_compile_value_expression( $domain, $computed->{expression},
            $params ) . ')';
    }
    if ( $computed->{kind} eq 'coalesce_fields' ) {
        return 'COALESCE(' . join(
            ', ',
            map {
                $self->_field_sql( $domain,
                    ( $self->{_selecto_field_prefix} // '' ) . $_, $params )
            } @{ $computed->{fields} }
        ) . ')';
    }
    if ( $computed->{kind} eq 'predicate' ) {
        my $cond_sql = $self->_compile_authored_condition( $domain,
            $computed->{expression}, $params );
        return "CASE WHEN ($cond_sql) THEN TRUE ELSE FALSE END"
          if $computed->{non_null};
        return "($cond_sql)";
    }
    my $association_name = $computed->{association};
    my $association      = $domain->associations->{$association_name};
    Selecto::Error->throw(
        'invalid_domain',
        'computed field association is unavailable',
        {
            field       => $path,
            association => $association_name,
        }
    ) unless $association && !$association->through;
    my $alias = 'e_' . $association_name;
    local $self->{_selecto_pair_parent_types} =
      $self->_exact_identity_compare
      ? ( eval { $domain->fields } // {} )
      : undef;
    my $okeys = $association->owner_keys;
    my $rkeys = $association->related_keys;
    my @key_preds;

    if ( @$okeys == 1 ) {
        @key_preds = (
            $self->_qualified( $alias, $rkeys->[0] ) . ' = '
              . $self->_association_owner_sql(
                $domain, $association_name, $params
              ),
        );
    }
    else {
        for my $i ( 0 .. $#$okeys ) {
            push @key_preds,
              $self->_qualified( $alias, $rkeys->[$i] ) . ' = '
              . $self->_qualified( $self->_root_alias, $okeys->[$i] );
        }
    }
    my @predicates = (
        @key_preds,
        $self->_join_condition_sql( $association, $self->_root_alias, $alias ),
    );
    if ( defined $association->source_scope_key ) {
        push @predicates,
          $self->_identity_equal_sql(
            $self->_qualified( $alias, $association->target_scope_key ),
            $self->_qualified(
                $self->_root_alias, $association->source_scope_key
            ),
            $self->_association_identity_exact(
                $association,
                $association->target_scope_key,
                $association->source_scope_key
            )
          );
    }
    push @predicates,
      $self->_constant_join_predicates( $alias, $association->_pins, $params,
        $association->fields, $association->table );
    if ( ref( $association->v3_where ) eq 'ARRAY'
        && @{ $association->v3_where } )
    {
        my $tgt_cols =
             ref( $domain->{v3_tables} ) eq 'HASH'
          && defined( $association->queryable )
          && ref( $domain->{v3_tables}{ $association->queryable } ) eq 'HASH'
          ? $domain->{v3_tables}{ $association->queryable }{columns}
          : undef;
        my ( $w_only, $w_corr ) =
          $self->_compile_v3_assoc_where( $domain, $association->v3_where,
            $alias, $self->_root_alias, $params, $tgt_cols,
            $association->table, $association_name );
        push @predicates, @$w_only, @$w_corr;
    }
    push @predicates,
      $self->_tenant_pair_sql( $association, $self->_root_alias, $alias,
        $params ),
      $self->_tenant_bound_sql( $association, $alias, $params );
    return
        'EXISTS (SELECT 1 FROM '
      . $self->_association_source_sql( $association, $association_name )
      . ' AS '
      . $self->_sql_name($alias)
      . ' WHERE '
      . join( ' AND ', @predicates ) . ')';
}

# A condition authored in the domain (a computed predicate's body, a value
# expression's CASE condition), as a filter AST.
sub _compile_authored_condition {
    my ( $self, $domain, $ast, $params ) = @_;
    return $self->_compile_expression( $domain,
        $self->_authored_condition($ast), $params );
}

# The condition as an expression, its fields qualified by the joined
# relation it belongs to (_selecto_field_prefix), if any.
sub _authored_condition {
    my ( $self, $ast ) = @_;
    my $expression = Selecto::Expression->from_filter_ast($ast);
    my $prefix     = $self->{_selecto_field_prefix};
    return defined($prefix)
      && length($prefix) ? _prefix_fields( $expression, $prefix ) : $expression;
}

sub _prefix_fields {
    my ( $value, $prefix ) = @_;
    if ( blessed($value) && $value->isa('Selecto::Expression') ) {
        Selecto::Error->throw( 'invalid_query',
'inline value expressions cannot be rebased; use a target computed field'
        ) if $value->kind eq 'value';
        return Selecto::Expression->field( $prefix . $value->arguments->[0] )
          if $value->kind eq 'field'
          && defined( $value->arguments->[0] )
          && !ref( $value->arguments->[0] );
        return Selecto::Expression->exists( $prefix . $value->arguments->[0],
            @{ $value->arguments } == 2 ? $value->arguments->[1] : () )
          if $value->kind eq 'exists';
        my $copy = Selecto::Expression->new( $value->kind,
            map { _prefix_fields( $_, $prefix ) } @{ $value->arguments } );
        return defined( $value->alias_name )
          ? $copy->as( $value->alias_name )
          : $copy;
    }
    return [ map { _prefix_fields( $_, $prefix ) } @$value ]
      if ref($value) eq 'ARRAY';
    return {
        map { ( $_ => _prefix_fields( $value->{$_}, $prefix ) ) }
          keys %$value
      }
      if ref($value) eq 'HASH';
    return $value;
}

sub _require_value_expressions {
    my ($self) = @_;
    Selecto::Error->throw( 'unsupported_feature',
        'adapter does not support value expressions' )
      unless $self->supports('value_expressions');
    return;
}

# The precision is a structural integer, including inside derived queries.
sub _round_sql {
    my ( $self, $value, $places ) = @_;
    Selecto::Error->throw( 'invalid_value_expression',
        'round takes 0 to 20 decimal places' )
      unless defined($places)
      && !ref($places)
      && $places =~ /\A(?:[0-9]|1[0-9]|20)\z/;
    return "ROUND($value, $places)";
}

# Compiles a governed value expression (see Selecto::ValueExpression).
sub _compile_value_expression {
    my ( $self, $domain, $node, $params ) = @_;
    $self->_require_value_expressions;
    my ( $operator, @arguments ) = @$node;
    return $self->_field_sql( $domain,
        ( $self->{_selecto_field_prefix} // '' ) . $arguments[0], $params )
      if $operator eq 'field';
    if ( $operator eq 'previous' ) {
        Selecto::Error->throw( 'invalid_value_expression',
            'previous is available only in a recursive member step' )
          unless ref( $self->{_previous} ) eq 'HASH'
          && exists $self->{_previous}{types}{ $arguments[0] };
        my $sql = $self->_qualified( $self->{_previous}{alias}, $arguments[0] );
        return ( $self->{_previous}{forms}{ $arguments[0] } // '' ) eq 'local'
          ? $self->_shown_instant_sql( $sql, $params )
          : $sql;
    }

    # A typed instant, and a choice that may return one, are instants whole.
    return $self->_compile_instant_value( $domain, $node, $params )
      if $operator =~ /\A(?:literal|cast|coalesce|case|temporal_coalesce)\z/
      && ( $self->_value_form( $domain, $node ) // '' ) eq 'instant';
    if ( $operator eq 'literal' ) {
        push @$params, $arguments[0];
        return
            'CAST('
          . $self->placeholder( scalar @$params ) . ' AS '
          . $self->_value_type_sql( $arguments[1] ) . ')';
    }
    if ( $operator eq 'coalesce' ) {
        return 'COALESCE('
          . join( ', ',
            map { $self->_compile_value_expression( $domain, $_, $params ) }
              @arguments ) . ')';
    }
    if (   $operator eq 'add'
        || $operator eq 'subtract'
        || $operator eq 'multiply' )
    {
        my $symbol =
          { add => '+', subtract => '-', multiply => '*' }->{$operator};
        return
            '('
          . $self->_compile_value_expression( $domain, $arguments[0], $params )
          . " $symbol "
          . $self->_compile_value_expression( $domain, $arguments[1], $params )
          . ')';
    }
    if ( $operator eq 'round' ) {
        my $value =
          $self->_compile_value_expression( $domain, $arguments[0], $params );
        return $self->_round_sql( $value, $arguments[1] );
    }
    if ( $operator eq 'divide' ) {

        # Division is always decimal: integer operands would otherwise truncate.
        my $decimal = $self->_value_type_sql('decimal');
        return
            '(CAST('
          . $self->_compile_value_expression( $domain, $arguments[0], $params )
          . " AS $decimal) / CAST("
          . $self->_compile_value_expression( $domain, $arguments[1], $params )
          . " AS $decimal))";
    }
    if ( $operator eq 'lower' || $operator eq 'upper' ) {
        return
            uc($operator) . '('
          . $self->_compile_value_expression( $domain, $arguments[0], $params )
          . ')';
    }
    if ( $operator eq 'concat' ) {
        my $text = $self->_value_type_sql('string');
        return 'CONCAT(' . join(
            ', ',
            map {
                    "CAST("
                  . $self->_shown_value_sql( $domain, $_, $params )
                  . " AS $text)"
            } @arguments
        ) . ')';
    }
    if ( $operator eq 'clamp_zero' ) {

        # Render twice: anonymous placeholders need their own bind at each use.
        my $test =
          $self->_compile_value_expression( $domain, $arguments[0], $params );
        my $value =
          $self->_compile_value_expression( $domain, $arguments[0], $params );
        return "CASE WHEN $test < 0 THEN 0 ELSE $value END";
    }
    if ( $operator eq 'current_timestamp' || $operator eq 'temporal_coalesce' )
    {
        return $self->_compile_temporal_operand( $domain, $node, $params, 0 );
    }
    if ( $operator =~
        /\A(?:days_between|hours_between|fractional_days_between)\z/ )
    {
        my $elapsed = $operator ne 'days_between';
        my ( $start, $end ) = map {
            $self->_compile_temporal_operand( $domain, $_, $params, $elapsed )
        } @arguments;
        return $elapsed
          ? $self->_elapsed_between_sql( $start, $end,
            $operator eq 'hours_between' ? 3600 : 86400 )
          : $self->_days_between_sql( $start, $end );
    }
    if ( $operator eq 'cast' ) {
        my $sql = $self->_shown_value_sql( $domain, $arguments[0], $params );
        return $arguments[1] eq 'date'
          && defined $self->_value_form( $domain, $arguments[0] )
          ? $self->_instant_date_sql($sql)
          : "CAST($sql AS " . $self->_value_type_sql( $arguments[1] ) . ')';
    }
    if ( $operator eq 'json_text' ) {
        my $field_sql = $self->_field_sql( $domain,
            ( $self->{_selecto_field_prefix} // '' ) . $arguments[0], $params );
        return $self->_compile_json_text( $field_sql, $arguments[1], $params );
    }
    if ( $operator eq 'case' ) {
        return $self->_compile_case( $domain, \@arguments, $params,
            sub { $self->_compile_value_expression( $domain, $_[0], $params ) }
        );
    }
    Selecto::Error->throw( 'invalid_query',
        "unsupported value expression operator $operator" );
}

# A value that is read as text or as a date: an instant gives its wall time in
# the read's zone.
sub _shown_value_sql {
    my ( $self, $domain, $node, $params ) = @_;
    return ( $self->_value_form( $domain, $node ) // '' ) eq 'instant'
      ? $self->_shown_instant_sql(
        $self->_compile_instant_value( $domain, $node, $params ), $params )
      : $self->_compile_value_expression( $domain, $node, $params );
}

sub _instant_date_sql {
    my ( $self, $sql ) = @_;
    return "CAST($sql AS " . $self->_value_type_sql('date') . ')';
}

sub _compile_case {
    my ( $self, $domain, $branches, $params, $value ) = @_;
    my @parts;
    for my $branch (@$branches) {
        if ( $branch->[0] eq 'else' ) {
            push @parts, 'ELSE ' . $value->( $branch->[1] );
            next;
        }
        my $condition = do {
            local $self->{_suppress_field_timezone} = 0;
            local $self->{_instant_fields}          = 0;
            local $self->{_selecto_on_raw}          = 0;
            $self->_compile_authored_condition( $domain, $branch->[0],
                $params );
        };
        push @parts, "WHEN $condition THEN " . $value->( $branch->[1] );
    }
    return 'CASE ' . join( ' ', @parts ) . ' END';
}

# Duration operands use instants for elapsed units and local dates for days.
# In particular, localizing instants before subtracting would lose DST hours.
sub _compile_temporal_operand {
    my ( $self, $domain, $node, $params, $elapsed ) = @_;
    if ( $node->[0] eq 'current_timestamp' ) {
        if ( defined $self->{_selecto_as_of} ) {
            my $sql = $self->_as_of_timestamp_sql($params);
            return defined( $self->_read_timezone )
              && !$elapsed
              ? $self->_compile_timezone_sql( $sql, 'utc_datetime',
                $self->_read_timezone, $params )
              : $sql;
        }
        return $elapsed ? 'CURRENT_TIMESTAMP' : $self->_read_date_sql($params);
    }
    if ( $node->[0] eq 'temporal_coalesce' ) {
        return 'COALESCE(' . join(
            ', ',
            map {
                $self->_compile_temporal_operand( $domain, $_, $params,
                    $elapsed )
            } @$node[ 1, 2 ]
        ) . ')';
    }
    my $path =
      $node->[0] eq 'field'
      ? ( $self->{_selecto_field_prefix} // '' ) . $node->[1]
      : undef;
    my $type =
      defined($path) ? $self->_value_field_type( $domain, $path ) : undef;
    my $form = $self->_value_form( $domain, $node );
    if (
        defined($form)
        && (   $form eq 'instant'
            || $elapsed && $self->_derived_operand( $domain, $path ) )
      )
    {
        my $sql = $self->_compile_instant_value( $domain, $node, $params );
        return $elapsed ? $sql : $self->_shown_instant_sql( $sql, $params );
    }
    local $self->{_suppress_field_timezone} =
      $elapsed || $self->{_suppress_field_timezone};
    local $self->{_instant_fields} = $elapsed || $self->{_instant_fields};
    my $sql = $self->_compile_value_expression( $domain, $node, $params );
    if ( ( $type // '' ) eq 'epoch_datetime' ) {

        # _field_sql already converts an epoch when it localizes it.
        $sql = $self->_epoch_instant_sql($sql)
          unless !$elapsed && defined( $self->_read_timezone );
    }
    return $elapsed
      ? $self->_duration_instant_sql( $sql,
        ( $form // '' ) eq 'wall' ? 'wall' : $type, $params )
      : $sql;
}

# Anything but a stored column.
sub _derived_operand {
    my ( $self, $domain, $path ) = @_;
    return 1 unless defined $path;
    if (   defined( $self->{_v3_local_alias} )
        && index( $path, '.' ) < 0
        && ref( $self->{_v3_local_columns} ) eq 'HASH'
        && ref( $self->{_v3_local_columns}{$path} ) eq 'HASH' )
    {
        return ref( $self->{_v3_local_columns}{$path}{computed} ) eq 'HASH';
    }
    return ref( $domain->_field_metadata_view($path)->{computed} ) eq 'HASH';
}

# The zone and today of the read being compiled. Compilers read them only here,
# so _compile_without_clock learns of every use: in dialect hooks, computed
# fields, policies, joins and nested or set branches alike. SQL the database
# evaluates in its own session zone does not count. {_timezone} and
# {_selecto_read_clock} themselves are touched only to set the context and to
# key one compilation's group expressions (t/read_clock_independence.t).
sub _note_read_clock {
    my ($self) = @_;
    $self->{_selecto_clock_probe}{used} = 1
      if $self->{_selecto_clock_probe};
    return;
}

sub _read_timezone {
    my ($self) = @_;
    $self->_note_read_clock;
    return $self->{_timezone};
}

sub _read_today {
    my ($self) = @_;
    $self->_note_read_clock;
    return $self->{_selecto_read_clock}{today};
}

# Only read compilers call these helpers. Write expressions retain their clock.
sub _as_of_date {
    my ($self) = @_;
    require Selecto::AsOf;
    return $self->_read_today
      unless defined $self->{_selecto_as_of};
    return Selecto::AsOf->date( $self->{_selecto_as_of},
        $self->_read_timezone );
}

sub _has_read_date {
    return defined( $_[0]{_selecto_as_of} )
      || defined( $_[0]->_read_today );
}

sub _read_date_sql {
    my ( $self, $params ) = @_;
    my $today =
      defined( $self->{_selecto_as_of} )
      ? $self->_as_of_date
      : $self->_read_today;
    return 'CURRENT_DATE' unless defined $today;
    push @$params, $today;
    return 'CAST(' . $self->placeholder( scalar @$params ) . ' AS DATE)';
}

sub _as_of_timestamp_sql {
    my ( $self, $params ) = @_;
    require Selecto::AsOf;
    my $timestamp =
      Selecto::AsOf->timestamp( $self->{_selecto_as_of},
        $self->_read_timezone );
    $timestamp =~ s/\+00:00\z// unless $self->_current_date_shortcuts;
    push @$params, $timestamp;
    return
        'CAST('
      . $self->placeholder( scalar @$params ) . ' AS '
      . $self->_value_type_sql('utc_datetime') . ')';
}

sub _server_timestamp {
    require Selecto::AsOf;
    return Selecto::AsOf->timestamp( Selecto::AsOf->_now );
}

sub _epoch_instant_sql { return "TO_TIMESTAMP($_[1])"; }

sub _duration_instant_sql {
    my ( $self, $sql, $type, $params ) = @_;
    if ( ( $type // '' ) =~ /\A(?:date|wall)\z/
        && defined( $self->_read_timezone ) )
    {
        push @$params, $self->_read_timezone;
        my $zone  = $self->placeholder( scalar @$params );
        my $local = "CAST($sql AS TIMESTAMP)";
        return "($local AT TIME ZONE $zone)" if $type eq 'wall';

        # The database reads a midnight that a clock change repeats as the later
        # one. A day starts at the first, where the day before ends; but not a
        # day after one that the zone left out, which its own midnight tells.
        return
            "LEAST(($local AT TIME ZONE $zone), "
          . "((CAST($local - INTERVAL '1 microsecond' AS TIMESTAMP) AT TIME ZONE $zone)"
          . " + INTERVAL '1 microsecond'))";
    }
    return "CAST($sql AS TIMESTAMPTZ)";
}

sub _elapsed_between_sql {
    my ( $self, $start, $end, $divisor ) = @_;
    return "(EXTRACT(EPOCH FROM ($end - $start)) / $divisor.0)";
}

# Whole calendar days from $start to $end: the difference of their dates,
# whatever the time of day. Negative when $end is the earlier date.
sub _days_between_sql {
    my ( $self, $start, $end ) = @_;
    return "(CAST($end AS DATE) - CAST($start AS DATE))";
}

# Adapter-owned allowlist mapping a value type to a SQL cast target.
sub _value_type_sql {
    my ( $self, $type ) = @_;
    my $cast = $self->_values_cast_types->{ lc "$type" };
    Selecto::Error->throw( 'unsupported_feature',
        "adapter cannot cast value expressions to $type",
    ) unless defined($cast) && !ref($cast);
    return $cast;
}

sub _compile_json_exists {
    Selecto::Error->throw( 'unsupported_feature',
        'adapter does not support JSON path tests' );
}

# The SQL/JSON paths a list of segments can mean. A numeric segment is an
# object key or an array index, as in PostgreSQL's path functions. Each entry
# is a path, then the prefixes that must be arrays for its indexes to be real.
sub _json_path_readings {
    my ( $self, $segments ) = @_;
    my @readings = ( ['$'] );
    for my $segment (@$segments) {
        my $index = $segment =~ /\A0*([0-9]{1,9})\z/ ? int($1) : undef;
        @readings = map {
            my ( $path, @arrays ) = @$_;
            (
                [ qq{$path."$segment"}, @arrays ],
                ( defined($index) ? [ "$path\[$index]", @arrays, $path ] : () )
            )
        } @readings;
        Selecto::Error->throw( 'unsupported_feature',
            'JSON path has more than four numeric segments' )
          if @readings > 16;
    }
    return @readings;
}

sub _compile_json_text {
    Selecto::Error->throw( 'unsupported_feature',
        'adapter does not support JSON text extraction' );
}

# Whether an expression reads a related collection, which has its own limits.
sub _collects {
    my ($value) = @_;
    return scalar grep { _collects($_) } @$value if ref($value) eq 'ARRAY';
    return 0
      unless blessed($value) && $value->isa('Selecto::Expression');
    return 1 if $value->kind =~ /\Arelated_(?:collection|rows)\z/;
    return _collects( $value->arguments );
}

sub _referenced_associations {
    my ( $self, $query, $predicate, $domain ) = @_;
    local $self->{_association_domain} = $domain;
    my @expressions = ( @{ $query->selections } );
    push @expressions, $predicate if $predicate;
    push @expressions, @{ $query->groups };
    push @expressions, @{ $query->_joined };
    push @expressions, map { $_->[0] } @{ $query->orders };
    push @expressions,
      map { Selecto::Expression->field( $_->{source_field} ) }
      @{ $query->json_rowsets }, @{ $query->array_rowsets };
    my %names;
    $names{$_} = 1
      for map { $self->_expression_associations( $_, $domain ) } @expressions;
    my @ordered = sort {
        scalar( split( /\./, $a ) ) <=> scalar( split( /\./, $b ) ) || $a cmp $b
    } keys %names;
    return @ordered;
}

sub _expression_associations {
    my ( $self, $expression, $domain ) = @_;
    return ()
      unless blessed($expression) && $expression->isa('Selecto::Expression');
    my $arguments = $expression->arguments;
    return ()
      if $expression->kind eq 'exists'
      || $expression->kind eq 'related_collection'
      || $expression->kind eq 'related_rows';
    if ( $expression->kind eq 'value' ) {
        require Selecto::ValueExpression;
        return $self->_value_associations( $arguments->[0], $domain );
    }
    if ( $expression->kind eq 'field' ) {
        my @segments = split /\./, $arguments->[0];
        return ()
          if @segments == 2
          && ref( $self->{_query_sources} ) eq 'HASH'
          && exists( $self->{_query_sources}{ $segments[0] } );
        if ( @segments == 1 ) {

            # A computed root field brings the joins its expression reads.
            $domain //= $self->{_association_domain};
            my $computed =
                $domain
              ? $domain->_field_metadata_view( $segments[0] )->{computed}
              : undef;
            return () unless ref($computed) eq 'HASH';
            if ( $computed->{kind} eq 'coalesce_fields' ) {
                return map {
                    $self->_expression_associations(
                        Selecto::Expression->field($_), $domain )
                } @{ $computed->{fields} };
            }
            return () unless $computed->{kind} eq 'expression';
            local $self->{_computed_visiting} =
              { %{ $self->{_computed_visiting} // {} } };
            return () if $self->{_computed_visiting}{ $segments[0] }++;
            require Selecto::ValueExpression;
            return $self->_value_associations( $computed->{expression},
                $domain );
        }
        pop @segments;
        my @paths;
        for my $index ( 0 .. $#segments ) {
            push @paths, join( '.', @segments[ 0 .. $index ] );
        }
        return @paths;
    }
    return $self->_operand_associations( $arguments, $domain );
}

# Expressions at any depth of an operand: a window holds them in lists of its
# options. A plain scalar (an IN member, say) names no association.
sub _operand_associations {
    my ( $self, $operand, $domain ) = @_;
    my @operands =
        ref($operand) eq 'ARRAY' ? grep { ref } @$operand
      : ref($operand) eq 'HASH'  ? map { $operand->{$_} } sort keys %$operand
      :   return $self->_expression_associations( $operand, $domain );
    return map { $self->_operand_associations( $_, $domain ) } @operands;
}

# Join dependencies differ from admission dependencies: fields read inside a
# CASE's EXISTS belong to that subquery, while branch values remain here.
sub _value_associations {
    my ( $self, $ast, $domain ) = @_;
    my ( $kind, @args ) = @$ast;
    return $self->_expression_associations(
        Selecto::Expression->field( $args[0] ), $domain )
      if $kind eq 'field' || $kind eq 'json_text';
    return () if $kind eq 'literal' || $kind eq 'previous';
    if ( $kind eq 'case' ) {
        return map {
            (
                $_->[0] eq 'else' ? () : $self->_expression_associations(
                    $self->_authored_condition( $_->[0] ), $domain
                )
              ),
              $self->_value_associations( $_->[1], $domain )
        } @args;
    }
    return map { $self->_value_associations( $_, $domain ) }
      grep { ref($_) eq 'ARRAY' } @args;
}

sub _association_alias_maps {
    my @paths = @_;
    my %groups;
    for my $path (@paths) {
        ( my $base = $path ) =~ s/\./__/g;
        push @{ $groups{$base} }, $path;
    }
    my ( %joins, %through );
    for my $base ( keys %groups ) {
        my $collides = @{ $groups{$base} } > 1;
        for my $path ( @{ $groups{$base} } ) {
            my $suffix = $collides ? _encoded_association_path($path) : $base;
            $joins{$path}   = 'j_' . $suffix;
            $through{$path} = 't_' . $suffix;
        }
    }
    return ( \%joins, \%through );
}

sub _encoded_association_path {
    my ($path) = @_;
    return 'path'
      . join( '', map { '_' . length($_) . '_' . $_ } split /\./, $path );
}

sub _join_alias {
    my ( $self, $path ) = @_;
    return $self->{_join_aliases}{$path}
      if exists( $self->{_join_aliases}{$path} );
    $path =~ s/\./__/g;
    return 'j_' . $path;
}

sub _through_alias {
    my ( $self, $path ) = @_;
    return $self->{_through_aliases}{$path}
      if exists( $self->{_through_aliases}{$path} );
    $path =~ s/\./__/g;
    return 't_' . $path;
}
sub _root_alias { return $_[0]->{_root_alias} // 's0'; }

sub _join_target_key {
    my ( $self, $sql, $cast ) = @_;
    return $sql unless defined($cast);
    Selecto::Error->throw( 'invalid_domain',
        'unsupported join target key cast' )
      unless $cast eq 'string';
    return "CAST($sql AS VARCHAR)";
}

# a join between two relations that both declare tenant_field
# pairs their tenant fields, even when authored scope keys pair another
# column or the join runs through a bridge. An authored pair that already is
# that tenant pair is not repeated. Past a relation without a tenant, the target
# is compared with the row before it that has one (see _own_tenant). The other
# tenant column of the target is held as well where the host limits it.
sub _tenant_pair_sql {
    my ( $self, @arguments ) = @_;
    return (
        $self->_declared_pair_sql(@arguments),
        $self->_v3_owner_extra_scopes_sql(@arguments),
        $self->_held_columns_sql(@arguments)
    );
}

# For Domain v3 multi-scope targets (e.g. rows => { tenant => 'tenant_id', site => 'site_id' })
# reached through an owned or single-scope intermediate relation, pair each secondary scope
# column against the owning ancestor (e.g. s0.site_id = j_lines__item.site_id).
sub _v3_owner_extra_scopes_sql {
    my ( $self, $association, $parent_alias, $target_alias, $params ) = @_;
    my $tgt_scopes = $association->target_scopes;
    return () unless ref($tgt_scopes) eq 'HASH' && keys(%$tgt_scopes) > 1;
    my $src_scopes = $association->source_scopes // {};
    my $owner      = ( $self->{_selecto_tenant_owners} // {} )->{$parent_alias}
      // return ();
    my @out;
    for my $sname ( sort keys %$tgt_scopes ) {
        next if $sname eq 'tenant';
        next if exists $src_scopes->{$sname};
        my $tcol = $tgt_scopes->{$sname};
        my $ocol = $owner->{columns}{$tcol} // next;
        push @out,
          $self->_owner_column_sql( $owner, $ocol, $association, $tcol,
            $target_alias, $params );
    }
    return @out;
}

# The tenant columns that a relation with a tenant stores beside the one it declares,
# each compared with that of the root's row (see TenantLimits::held_columns). A
# table's own key is no tenant.
sub _held_columns_sql {
    my ( $self, $association, $parent_alias, $target_alias, $params ) = @_;
    my $held = $self->{_selecto_held_columns};
    my $own  = $association->target_tenant_field;
    return () unless $held && @$held && defined $own;
    my $fields = $association->fields;
    my @key =
        $association->can('_target_primary_keys')
      ? $association->_target_primary_keys
      : ();
    my $root = $self->{_tenant_root};
    my %root = map { ( $_ => 1 ) } $root->primary_keys;
    return map {
        my $name   = $_;
        my $stored = $root->fields;
        my $owner  = ( $self->{_selecto_tenant_owners} // {} )->{$parent_alias};
        $owner = {
            alias   => $self->_root_alias,
            columns => { $name => { field => $name, type => $stored->{$name} } }
          }
          if exists( $stored->{$name} )
          && !( keys(%root) == 1 && $root{$name} );
        my $column = $owner ? $owner->{columns}{$name} : undef;
        Selecto::Error->throw(
            'missing_tenant_scope',
            'relation '
              . $association->name
              . " cannot be confined to the $name that the"
              . ' query is limited on, which the table it starts from does not store',
            { association => $association->name, field => $name }
        ) unless $column;
        $self->_owner_column_sql( $owner, $column, $association, $name,
            $target_alias, $params );
      }
      grep {
             $_ ne $own
          && exists( $fields->{$_} )
          && !( @key == 1 && $key[0] eq $_ )
      } @$held;
}

sub _declared_pair_sql {
    my ( $self, $association, $parent_alias, $target_alias, $params ) = @_;
    my ( $source, $target ) =
      ( $association->source_tenant_field, $association->target_tenant_field );
    $self->_own_tenant( $association, $parent_alias, $target_alias );
    return () unless defined($target);
    return $self->_owner_tenant_sql( $association, $parent_alias,
        $target_alias, $params )
      unless defined $source;
    my $authored = $association->through // {
        source_scope_key => $association->source_scope_key,
        target_scope_key => $association->target_scope_key
    };
    return ()
      if defined( $authored->{source_scope_key} )
      && defined( $authored->{target_scope_key} )
      && $authored->{source_scope_key} eq $source
      && $authored->{target_scope_key} eq $target;
    return $self->_identity_equal_sql(
        $self->_qualified( $parent_alias, $source ),
        $self->_qualified( $target_alias, $target ),
        $self->_association_identity_exact( $association, $target, $source )
    );
}

# The row whose tenant a relation must have that is reached from a root:
# {alias, columns => {column it is compared on => its type}}, with one column
# named '' where a domain has one tenant column, and the names of both where it
# has two. The target of a retarget has {reached => a code reference that writes
# the comparison with the rows it is reached from} instead.
sub _root_tenant_owner {
    my ( $domain, $alias ) = @_;
    my $fields = eval { $domain->fields } // {};
    my $family = $domain->{_tenant_family};
    my @names =
      $family && $family->{root}
      ? @{$family}{qw(tenant site)}
      : $domain->tenant_field // return undef;
    return {
        alias   => $alias,
        columns => {
            map {
                ( ( $family ? "$_" : '' ) =>
                      { field => "$_", type => $fields->{$_} } )
            } @names
        }
    };
}

# Notes the owner of the tenant for what is joined to $target_alias: the
# nearest row with a tenant, or the root where that has two tenant columns.
sub _own_tenant {
    my ( $self, $association, $parent_alias, $target_alias ) = @_;
    my $owners = $self->{_selecto_tenant_owners} // return;
    my $owner  = $owners->{$parent_alias};
    my $field  = $association->target_tenant_field;
    $owner = {
        alias   => $target_alias,
        columns => {
            '' => { field => "$field", type => $association->fields->{$field} }
        }
      }
      if defined($field) && !( $owner && !$owner->{columns}{''} );
    $owners->{$target_alias} = $owner;
    return;
}

# The owner of a relation that is joined to a row without a tenant, if there is
# one, and the column to compare with.
sub _tenant_owner {
    my ( $self, $association, $parent_alias ) = @_;
    return if defined $association->source_tenant_field;
    my $field = $association->target_tenant_field // return;
    my $owner = ( $self->{_selecto_tenant_owners} // {} )->{$parent_alias}
      // return;
    my $column = $owner->{columns}{''} // $owner->{columns}{$field} // return;
    return ( $owner, $column );
}

sub _owner_tenant_sql {
    my ( $self, $association, $parent_alias, $target_alias, $params ) = @_;
    my ( $owner, $column ) = $self->_tenant_owner( $association, $parent_alias )
      or return ();
    return $self->_owner_column_sql( $owner, $column, $association,
        $association->target_tenant_field,
        $target_alias, $params );
}

# The comparison of $field of a relation with $column of its owner.
sub _owner_column_sql {
    my ( $self, $owner, $column, $association, $field, $target_alias, $params )
      = @_;
    local $self->{_selecto_pair_parent_types} =
      { $column->{field} => $column->{type} };
    my $target = $self->_qualified( $target_alias, $field );
    my $exact =
      $self->_association_identity_exact( $association, $field,
        $column->{field} );
    return $owner->{reached}->( $column, $target, $exact, $params )
      if $owner->{reached};
    my $own    = $self->_qualified( $owner->{alias}, $column->{field} );
    my $anchor = $self->{_selecto_tenant_anchor};
    if ( $anchor && !$anchor->{inner}{ $owner->{alias} } ) {
        my $columns = $anchor->{columns};
        my ($known) = grep { $columns->[$_] eq $own } 0 .. $#$columns;
        push @$columns, $own unless defined $known;
        $own =
          $self->_qualified( $anchor->{alias}, 't' . ( $known // $#$columns ) );
    }
    return $self->_identity_equal_sql( $own, $target, $exact );
}

# Whether an outer join in a correlated subquery may compare with a column of the
# query around it. Where it may not, the subquery's first row source selects that
# column.
sub _joins_outer_columns { return 1; }

sub _tenant_anchor {
    my ( $self, $alias, @inner ) = @_;
    return if $self->_joins_outer_columns;
    return {
        alias   => $alias,
        inner   => { map { ( $_ => 1 ) } @inner },
        columns => []
    };
}

sub _tenant_anchor_sql {
    my ( $self, $anchor ) = @_;
    return unless $anchor && @{ $anchor->{columns} };
    my $columns = $anchor->{columns};
    return '(SELECT '
      . join( ', ',
        map { "$columns->[$_] AS " . $self->_sql_name("t$_") } 0 .. $#$columns )
      . ') AS '
      . $self->_sql_name( $anchor->{alias} );
}

# Comparisons that decide tenant or site identity (tenant pairs and bounds,
# authored scope keys, reference guards, member correlations on a tenant
# column, and write predicates on tenant columns) go through these hooks.
# $exact is true when the dialect compares text under collations that fold
# case, accents or trailing spaces (MySQL and MariaDB) and the column stores
# text: such a dialect then compares the bytes as well. Everywhere else the
# SQL is the plain comparison.
sub _exact_identity_compare { return 0; }

# Every eq, ne or IN comparison anywhere in expression trees, through AND, OR
# and NOT: the comparisons of a host or trusted predicate that decide tenant
# or scope identity.
sub _comparison_nodes {
    my @pending = grep { defined } @_;
    my @nodes;
    while ( my $expression = shift @pending ) {
        next
          unless blessed($expression)
          && $expression->isa('Selecto::Expression');
        my $kind = $expression->kind;
        if ( $kind eq 'and' || $kind eq 'or' ) {
            push @pending, @{ $expression->arguments->[0] };
            next;
        }
        if ( $kind eq 'not' ) {
            push @pending, $expression->arguments->[0];
            next;
        }
        push @nodes, $expression
          if $kind eq 'eq' || $kind eq 'ne' || $kind eq 'in';
    }
    return @nodes;
}

# Every expression node of expression trees.
sub _expression_nodes {
    my @pending = grep { defined } @_;
    my @nodes;
    while (@pending) {
        my $value = shift @pending;
        if ( blessed($value) && $value->isa('Selecto::Expression') ) {
            push @nodes,   $value;
            push @pending, @{ $value->arguments };
        }
        elsif ( ref($value) eq 'ARRAY' ) {
            push @pending, @$value;
        }
        elsif ( ref($value) eq 'HASH' && !blessed($value) ) {
            push @pending, map { $value->{$_} } sort keys %$value;
        }
    }
    return @nodes;
}

# What the host requires of a command's rows: its scope predicate (engine
# tenant, writes.scope, host scope, the required predicate) and the host's part
# of a guarding query.
sub _host_scope {
    my ($command) = @_;
    return grep { defined } $command->scope_predicate,
      defined( $command->query_enforcement )
      ? $command->query_enforcement->host_predicate
      : undef;
}

# Every expression node of that scope and of the post-image scope. A dialect
# compares these, and the tenant columns, as identity; the caller's own
# predicate and guarding query keep the semantics of the database, so that a
# guarded write changes the rows that the query returns.
sub _write_scope_nodes {
    my ($command) = @_;
    return {} unless blessed($command) && $command->can('scope_predicate');
    my $metadata = $command->can('metadata') ? $command->metadata : {};
    return {
        map { ( refaddr($_) => 1 ) } _expression_nodes(
            _host_scope($command),
            ref($metadata) eq 'HASH'
            ? $metadata->{__selecto_post_image_scope}
            : undef
        )
    };
}

# A row's key compared with a value read from the database: a graph child's
# parent, an upsert's conflict target. It travels with a command's trusted
# scope but limits no one, so SQLite lets it follow the collation, as the
# database's own foreign key and unique index do.
fieldhash my %KEY_COMPARISON;

sub _key_comparison {
    my ( $field, $value ) = @_;
    my $comparison = Selecto::Expression->eq( $field, $value );
    $KEY_COMPARISON{$comparison} = 1;
    return $comparison;
}
sub _is_key_comparison { return $KEY_COMPARISON{ $_[0] }; }

# The fields compared by those nodes (plain root fields only).
sub _comparison_fields {
    return map {
        my @operands = (
            $_->arguments->[0],
            $_->kind eq 'in' ? () : ( $_->arguments->[1] )
        );
        map {
                 blessed($_)
              && $_->isa('Selecto::Expression')
              && $_->kind eq 'field'
              && !ref( $_->arguments->[0] )
              && $_->arguments->[0] !~ /\./
              ? ( $_->arguments->[0] )
              : ()
        } @operands
    } _comparison_nodes(@_);
}

# The top-level conjuncts of an expression (the operands of nested ANDs).
sub _top_conjuncts {
    my @pending = grep { defined } @_;
    my @conjuncts;
    while ( my $expression = shift @pending ) {
        next
          unless blessed($expression)
          && $expression->isa('Selecto::Expression');
        if ( $expression->kind eq 'and' ) {
            push @pending, @{ $expression->arguments->[0] };
            next;
        }
        push @conjuncts, $expression;
    }
    return @conjuncts;
}

sub _identity_equal_sql {
    my ( $self, $left, $right, $exact ) = @_;
    return "$left = $right";
}

my %CONDITION_OPERATOR = ( lt => '<', lte => '<=', gt => '>', gte => '>=' );

# An association's conditions, after its key equality: each compares an owner
# column with a target column. eq and ne compare text as the dialect's key
# identity does (byte-exact on SQLite, MySQL, MariaDB and DuckDB); an open
# bound also matches a NULL target column. Conditions only narrow the join.
sub _join_condition_sql {
    my ( $self, $association, $owner_alias, $target_alias ) = @_;
    return
      if ref( $association->v3_where ) eq 'ARRAY'
      && @{ $association->v3_where };
    my $conditions = $association->conditions or return;
    my $fields     = $association->fields;
    return map {
        my $condition = $_;
        my $left      = $self->_qualified( $owner_alias,  $condition->{left} );
        my $right     = $self->_qualified( $target_alias, $condition->{right} );
        $self->_condition_sql(
            $condition, $right,
            $fields->{ $condition->{right} },
            sub { $self->_identity_equal_sql( $left, $right, $_[0] ) },
            sub { $left }
        );
    } @$conditions;
}

# Whether text in an association's conditions and fixed where is compared by its bytes.
sub _exact_conditions { return $_[0]->_exact_identity_compare; }

# One of them: $right is its target column of $type; $equal gives the equality of
# the two sides, exact or not, and $left the other side of an order. One that compares
# the tenants of two rows (tenant) is as exact as a guard's.
sub _condition_sql {
    my ( $self, $condition, $right, $type, $equal, $left ) = @_;
    my $op = $condition->{op};
    if ( $op eq 'eq' || $op eq 'ne' ) {
        my $exact =
            $condition->{tenant}
          ? $self->_guard_identity_exact( { tenant_type => $type } )
          : $self->_exact_conditions && $self->_identity_type($type) == 1 ? 1
          :                                                                 0;
        my $sql = $equal->($exact);
        return $op eq 'eq' ? $sql : "NOT ($sql)";
    }
    my $compare = $left->() . " $CONDITION_OPERATOR{$op} $right";
    return $condition->{open} ? "($right IS NULL OR $compare)" : $compare;
}

# A pair with a derived source's column (CTE, VALUES, subquery): such a
# column has no index to keep, and may carry a collation of its own.
sub _derived_identity_equal_sql {
    my ( $self, @arguments ) = @_;
    local $self->{_selecto_derived_pair} = 1;
    return $self->_identity_equal_sql(@arguments);
}

# A NULL-safe identity comparison of an inner and an outer column (retarget
# rebinding): two NULLs match. Dialects override with their own operator.
sub _identity_correlation_sql {
    my ( $self, $inner, $outer, $exact ) = @_;
    return "($inner = $outer OR ($inner IS NULL AND $outer IS NULL))";
}

# $column compared with bound values: = for one value, IN for several.
sub _identity_values_sql {
    my ( $self, $column, $values, $params, $exact ) = @_;
    my @markers =
      map { push @$params, $_; $self->placeholder( scalar @$params ) } @$values;
    return @markers == 1
      ? "$column = $markers[0]"
      : $self->_in_list_sql( $column, \@markers );
}

# How a declared field type takes part in exact identity comparison: 1 for a
# declared text type (string, text, char, varchar, citext, enum), 2 for an
# undeclared type (compared exactly when it holds text, see the dialect),
# 0 for every other declared type (numbers, booleans, temporal, json,
# decimal, uuid, binary), which compares plainly.
sub _identity_text_type {
    my ($type) = @_;
    $type = $type->{type} if ref($type) eq 'HASH';
    return 2 unless defined($type) && !ref($type);
    my $name = lc("$type");
    $name =~ s/\s+(?:character\s+set|charset|collate)\s+\S+//g;
    $name =~ s/\(.*\)//;
    $name =~ s/\A\s+|\s+\z//g;
    $name =~ s/\s+/ /g;
    return 2 unless length($name);

    # Known non-text: numbers, booleans, temporal values, JSON and binary.
    return 0
      if $name =~
/\A(?:integer|int|bigint|smallint|tinyint|mediumint|serial|bigserial|decimal|numeric|number
        |float|double|double[ ]precision|real|money|boolean|bool|bit|date|time|datetime|timestamp|timestamptz
        |timestamp[ ]with[ ]time[ ]zone|timestamp[ ]without[ ]time[ ]zone|time[ ]with[ ]time[ ]zone|time[ ]without[ ]time[ ]zone|year|interval
        |naive_\w+|utc_\w+|epoch_\w+|json|jsonb|map|binary|varbinary|bytes|bytea|blob|tinyblob|mediumblob|longblob)\z/x;

    # Known text: the declared text names and their synonyms, listed
    # explicitly (a name merely containing 'char' or 'text' may be a custom
    # name for anything; it is guarded below).
    return 1
      if $name =~
/\A(?:string|text|tinytext|mediumtext|longtext|ntext|char|character|nchar|national[ ]char
        |national[ ]character|varchar|char[ ]varying|character[ ]varying|nvarchar|national[ ]varchar|national[ ]char[ ]varying
        |national[ ]character[ ]varying|nchar[ ]varying|varchar2|nvarchar2|citext|clob|nclob|enum|set)\z/x;

    # Everything else (uuid, unknown, custom names) is decided by the server.
    return 2;
}

# The same for a declared type of this database; an adapter with a type of its
# own for uuids overrides it.
sub _identity_type { return _identity_text_type( $_[1] ); }

# Exactness of a comparison on an association's target column; for a pair
# with a source column ($source_field), of the pair: exact when either side
# is declared text, plain only when both are known non-text, otherwise
# decided by the server. The source column's type comes from the parent
# relation being joined (_selecto_pair_parent_types); a bridge column has
# none.
sub _association_identity_exact {
    my ( $self, $association, $field, $source_field ) = @_;
    return 0 unless $self->_exact_identity_compare;
    my $fields = eval { $association->fields } // {};
    my $target = $self->_identity_type( $fields->{$field} );
    return $target if @_ < 4;
    my $types = $self->{_selecto_pair_parent_types};
    my $source =
      defined($source_field)
      && ref($types) eq 'HASH'
      ? $self->_identity_type( $types->{$source_field} )
      : 2;
    return 1 if $target == 1 || $source == 1;
    return 0 if $target == 0 && $source == 0;
    return 2;
}

# The declared field types of the relation an association path joins from.
sub _association_parent_types {
    my ( $self, $domain, $path ) = @_;
    my @segments = split /\./, "$path";
    pop @segments;
    return @segments
      ? (
        eval {
            $domain->resolve_association( join( '.', @segments ) )
              ->{association}->fields;
        } // {}
      )
      : ( eval { $domain->fields } // {} );
}

# Whether a field path of $domain is a tenant or site column of its relation
# that stores text: the root's tenant_field, writes.scope.tenant column and
# tenant-family columns, or a joined relation's tenant_field or a column
# named like one of the root's.
sub _identity_field_exact {
    my ( $self, $domain, $path ) = @_;
    return 0
      unless $self->_exact_identity_compare
      && blessed($domain)
      && $domain->can('resolve')
      && defined($path)
      && !ref($path);
    my $resolved = eval { $domain->resolve("$path") };
    return 0 unless ref($resolved) eq 'HASH' && defined $resolved->{field};
    my %names = map { ( $_ => 1 ) } $self->_identity_root_columns($domain);
    if ( my $association = $resolved->{association} ) {
        my $target = eval { $association->target_tenant_field };
        $names{$target} = 1 if defined $target;
    }
    return 0 unless $names{ $resolved->{field} };
    my $metadata = eval { $domain->_field_metadata_view("$path") } // {};
    return 0
      if ref($metadata) eq 'HASH' && ref( $metadata->{computed} ) eq 'HASH';
    return $self->_identity_type( $resolved->{type} );
}

# How an operand of a host limit's eq, ne or in takes part in exact comparison
# (see _identity_text_type): a field by its declared type, another expression
# when it yields text.
sub _host_operand_exact {
    my ( $self, $domain, $operand ) = @_;
    return 0
      unless blessed($operand)
      && $operand->isa('Selecto::Expression')
      && $operand->kind ne 'literal';
    if ( $operand->kind eq 'field' ) {
        my $fname = $operand->arguments->[0];
        if ( defined( $self->{_v3_local_alias} ) && index( $fname, '.' ) < 0 ) {
            if (   ref( $self->{_v3_local_columns} ) eq 'HASH'
                && ref( $self->{_v3_local_columns}{$fname} ) eq 'HASH' )
            {
                return $self->_identity_type(
                    $self->{_v3_local_columns}{$fname}{type} );
            }
            return 2;
        }
        my $resolved = eval { $domain->resolve($fname) };
        return
          ref($resolved) eq 'HASH'
          ? $self->_identity_type( $resolved->{type} )
          : 0;
    }
    if ( $operand->kind eq 'this' ) {
        my $resolved = eval { $domain->resolve( $operand->arguments->[0] ) };
        return
          ref($resolved) eq 'HASH'
          ? $self->_identity_type( $resolved->{type} )
          : 2;
    }
    my $class = $self->_operand_class( $domain, $operand );
    return $class eq 'string'        ? 1 : 0 if defined $class;
    return $operand->kind eq 'value' ? 2 : 0;
}

# Exactness of a related collection's filter: on a tenant or site column, and
# on every column when the collection belongs to a host limit.
sub _related_filter_exact {
    my ( $self, $domain, $path ) = @_;
    return $self->_identity_field_exact( $domain, $path )
      || (
        $self->{_selecto_in_host}
        ? $self->_host_operand_exact(
            $domain, Selecto::Expression->field($path)
          )
        : 0
      );
}

# Adapters can require byte-exact grouping and joins for derived identities.
sub _derived_key_exact { return 0; }
sub _derived_group_sql { return $_[1]; }

# Exactness of a member correlation pair (CTE, VALUES, subquery, lateral and
# recursive joins). Each side is [$domain, $path] (a field of a relation) or
# [undef, $type] (a source column of known or unknown declared type). The
# pair decides identity when either side is a tenant or scope column of its
# relation; it is then classified from both sides' declared types: exact when
# either is known text, plain only when both are known non-text, otherwise
# decided by the server (an INT tenant must not match text '07' or ' 7').
sub _member_pair_exact {
    my ( $self, @sides ) = @_;
    return 0 unless $self->_exact_identity_compare;
    my ( $identity, @classes ) = (0);
    for my $side (@sides) {
        my ( $domain, $path ) = @$side;
        unless ( defined $domain ) {
            push @classes, $self->_identity_type($path);
            next;
        }
        my $resolved = eval { $domain->resolve("$path") };
        push @classes,
          ref($resolved) eq 'HASH'
          ? $self->_identity_type( $resolved->{type} )
          : 2;
        next unless ref($resolved) eq 'HASH' && defined $resolved->{field};

        # Tenant and scope columns, and every column the host's required or
        # trusted predicates compare: those decide identity too.
        my %names = map { ( $_ => 1 ) } $self->_identity_root_columns($domain),
          _comparison_fields( eval { $domain->required_predicate },
            @{ $self->{_selecto_trusted_predicates} // [] } );
        $identity = 1
          if !$resolved->{association} && $names{ $resolved->{field} };
    }
    return 0 unless $identity;
    return 1 if grep     { $_ == 1 } @classes;
    return 0 unless grep { $_ != 0 } @classes;
    return 2;
}

sub _identity_root_columns {
    my ( $self, $domain ) = @_;
    my $scope  = eval { $domain->write_tenant_scope };
    my $family = eval { $domain->tenant_family } // {};
    return grep { defined && !ref } eval { $domain->tenant_field },
      ( ref($scope) eq 'HASH' ? $scope->{field} : undef ),
      $family->{tenant}, $family->{site};
}

# The conditions that a tenant-scoped relation needs besides the pair that joins
# it on its tenant (see Selecto::TenantLimits::on_relation). One joined from a
# shared parent, which has no tenant to pair with, is bound to the limits of the
# root, so that a left join keeps the parent row without exposing another
# tenant's. The limits of the queries around this one count wherever a pair does
# not carry them, and all of them where the join keeps rows its pairs reject
# (preserved => 1).
sub _tenant_bound_sql {
    my ( $self, $association, $target_alias, $params, %options ) = @_;
    my $root = $self->{_tenant_root};
    unless ( defined $association->target_tenant_field ) {
        $self->_assert_declared_relation($association);
        return ();
    }
    $self->_assert_public_field( $association->target_tenant_field );
    my @around = grep { !$root || refaddr($_) != refaddr($root) }
      @{ $self->{_selecto_enclosing} // [] };
    return ()
      if !@around
      && !$options{preserved}
      && defined $association->source_tenant_field;
    my @conditions = Selecto::TenantLimits->on_relation( $root, \@around,
        $association, %options, $self->_engine_tenant );

    # A relation that no pair ties to a tenant is a part of the statement too.
    my @limits = grep { !$root || refaddr($_) != refaddr($root) }
      @{ $self->{_selecto_statement_limits} // [] };
    Selecto::TenantLimits->assert_admitted( $root, $association, \@conditions,
        \@limits, $self->_engine_tenant )
      if @limits && !defined $association->source_tenant_field;
    local $self->{_selecto_sense};
    return map {
        my ( $field, $condition ) = @$_;
        $self->_tenant_condition_sql(
            $self->_qualified( $target_alias, $field ),
            $condition, $params,
            $self->_association_identity_exact( $association, $field ) )
    } @conditions;
}

# The conditions that a join table with a tenant needs, as two lists: those that
# only read that table and its target, for the ON of the inner join, and those
# that pair it with the row before it, as code references that take the
# parameter list where the SQL stands. It is held to the tenant like any joined
# relation (see _tenant_bound_sql). The pairs, of the three tenant columns, need
# no limit, just like the pair of a direct join (see _tenant_pair_sql). Every form
# of a read asks here for its join table, so one that the domain does not describe
# is refused here, where a tenant limits the statement or the read is public.
sub _bridge_bound_sql {
    my ( $self, $domain, $path, $bridge_alias, $parent_alias, $target_alias,
        $params )
      = @_;
    my $root        = $self->{_tenant_root} // return ( [], [] );
    my $association = $domain->resolve_association($path)->{association};
    my $through     = $association->through;
    my ($before)    = $path =~ /\A(.+)\.[^.]+\z/;
    my $parent =
      defined($before)
      ? $domain->resolve_association($before)->{association}
      : undef;
    my @engine = $self->_engine_tenant;

    # A public route may answer with this text, so it names no table.
    Selecto::Error->throw(
        'missing_tenant_scope',
        "association $path goes through a join table that the domain does not"
          . ' describe, so its rows may be those of any tenant: add a schema for'
          . ' the table of its through, with its tenant_field if it has one',
        { association => $path }
      )
      if Selecto::TenantLimits->undescribed( $root, $association, $parent )
      && (
        ( $self->{_selecto_compile_engine} // {} )->{_public_reads}
        || grep { Selecto::TenantLimits->held( $_, @engine ) }
        @{ $self->{_selecto_enclosing}        // [] },
        @{ $self->{_selecto_statement_limits} // [] }
      );
    my @bridges = Selecto::TenantLimits->bridges( $root, $association, $parent )
      or return ( [], [] );
    my $limited = grep { Selecto::TenantLimits->limited( $_, @engine ) }
      @{ $self->{_selecto_enclosing} // [] },    # $root is the last of these
      @{ $self->{_selecto_statement_limits} // [] };
    my ( @inner, @outer );
    for my $bridge (@bridges) {
        my $field = $bridge->target_tenant_field;
        Selecto::Error->throw(
            'invalid_domain',
'schemas of the domain disagree about the tenant column of a join table',
            {
                code        => 'ambiguous_join_table_tenant',
                association => $path,
                relation    => $through->{table},
                relations   => $bridge->{differ}
            }
          )
          if $bridge->{differ}
          && ( $limited
            || defined( $bridge->source_tenant_field )
            || defined( $bridge->{after} ) );
        my $column = $self->_qualified( $bridge_alias, $field );
        my $scoped = ( $through->{through_scope_key} // '' ) eq $field;
        push @inner, $self->_tenant_bound_sql( $bridge, $bridge_alias, $params )
          if $limited;
        my $pair = sub {
            my ( $alias, $other, $authored, $types ) = @_;
            return ()
              if !defined($other) || $scoped && $authored eq $other;
            local $self->{_selecto_pair_parent_types} = $types;
            return $self->_identity_equal_sql(
                $self->_qualified( $alias, $other ),
                $column,
                $self->_association_identity_exact( $bridge, $field, $other ) );
        };
        push @inner,
          $pair->(
            $target_alias, $bridge->{after}, $through->{target_scope_key},
            $association->fields
          );
        my $types = $self->_association_parent_types( $domain, $path );
        push @outer, sub {
            my ($params) = @_;
            my @held =
              $self->_held_columns_sql( $bridge, $parent_alias, $bridge_alias,
                $params );
            return (
                $pair->(
                    $parent_alias,
                    $bridge->source_tenant_field,
                    $through->{source_scope_key},
                    $types
                ),
                @held
            ) if defined $bridge->source_tenant_field;

            # The pair with a target that has a tenant does that already.
            return @held if defined $bridge->{after};
            return (
                $self->_owner_tenant_sql(
                    $bridge, $parent_alias, $bridge_alias, $params
                ),
                @held
            );
        };
    }
    return ( \@inner, \@outer );
}

# What a query that the host nested or combined reaches must tell its tenant (see
# Selecto::TenantLimits::assert_declared). The outermost query reads its relations
# as they are declared. A declared member reaches none.
sub _assert_declared_relation {
    my ( $self, $association ) = @_;
    my ( $root, @around )      = reverse @{ $self->{_selecto_enclosing} // [] };
    return unless @around;
    my $operands = $self->{_selecto_operands};
    my @beside =
      $operands && $operands->[1] == @around
      ? splice( @around, 0, $operands->[1] - $operands->[0] )
      : ();
    push @beside,
      grep { refaddr($_) != refaddr($root) }
      @{ $self->{_selecto_statement_limits} // [] };
    Selecto::TenantLimits->assert_declared( $root, $association, \@around,
        \@beside, $self->_engine_tenant );
    return;
}

# Whether an eq, ne or in of a limit compares the bytes, by its place below NOTs. Every
# adapter but PostgreSQL does so everywhere.
sub _compares_bytes { return 1; }
sub _sense_below    { return; }

# A condition on one tenant column, as SQL on $column.
my %TENANT_ORDER = ( gt => '>', gte => '>=', lt => '<', lte => '<=' );

sub _tenant_condition_sql {
    my ( $self, $column, $condition, $params, $exact ) = @_;
    my $kind = $condition->kind;
    local $self->{_selecto_sense} = $self->_sense_below($kind);
    my ( $first, @rest ) = @{ $condition->arguments };
    my $sql = sub {
        return $self->_tenant_condition_sql( $column, $_[0], $params, $exact );
    };
    return
        '('
      . join( $kind eq 'and' ? ' AND ' : ' OR ', map { $sql->($_) } @$first )
      . ')'
      if $kind eq 'and' || $kind eq 'or';
    return 'NOT (' . $sql->($first) . ')' if $kind eq 'not';
    return "$column IS NULL"              if $kind eq 'is_null';
    return "$column IS NOT NULL"          if $kind eq 'not_null';
    my @values = map { ref($_) ? $_->arguments->[0] : $_ }
      map { ref($_) eq 'ARRAY' ? @$_ : $_ } @rest;
    my $marker =
      sub { push @$params, $_[0]; $self->placeholder( scalar @$params ) };
    return "$column BETWEEN " . join ' AND ', map { $marker->($_) } @values
      if $kind eq 'between';
    return "$column $TENANT_ORDER{$kind} " . $marker->( $values[0] )
      if $TENANT_ORDER{$kind};
    my $same = $self->_identity_values_sql( $column, \@values, $params,
        $self->_compares_bytes($kind) ? $exact : 0 );
    return $kind eq 'eq' || $kind eq 'in' ? $same : "NOT ($same)";
}

# An association's fixed where policy (on its target, or on a through
# bridge) is domain-authored scope: on dialects whose collations fold text
# each pin compares as identity, classified by the column's declared type
# ($types: the target relation's field types; a bridge column has none, so
# the server decides).
sub _constant_join_predicates {
    my ( $self, $alias, $where, $params, $types ) = @_;
    return () unless ref($where) eq 'HASH' && keys %$where;
    my @predicates;
    for my $field ( sort keys %$where ) {
        my $column = $self->_qualified( $alias, $field );
        if ( ref( $where->{$field} ) eq 'ARRAY' ) {
            my $v = $where->{$field};
            Selecto::Error->throw( 'invalid_query',
                'association inequality is invalid' )
              unless @$v == 2
              && $v->[0] eq 'ne'
              && ref( $v->[1] ) eq 'ARRAY'
              && @{ $v->[1] } == 2
              && $v->[1][0] eq 'field';
            push @predicates,
              $column . ' <> ' . $self->_qualified( $alias, $v->[1][1] );
            next;
        }
        if ( !defined( $where->{$field} ) ) {
            push @predicates, "$column IS NULL";
            next;
        }
        if ( ref( $where->{$field} ) eq 'HASH' ) {
            push @predicates,
              $self->_constant_instant_sql( $column, $where->{$field},
                $params );
            next;
        }
        if ( $self->_exact_conditions ) {
            push @predicates,
              $self->_identity_values_sql(
                $column,
                [ $where->{$field} ],
                $params,
                $self->_identity_type(
                    ref($types) eq 'HASH' ? $types->{$field} : undef
                )
              );
            next;
        }
        push @$params, $where->{$field};
        push @predicates,
          $column . ' = ' . $self->placeholder( scalar @$params );
    }
    return @predicates;
}

# A pin that names its zone or offset (Association::_pins), as a filter of the
# query compares it. The zone of the read has no part in it.
sub _constant_instant_sql {
    my ( $self, $column, $pin, $params ) = @_;
    local $self->{_timezone} = undef;
    return
      $self->_instant_column_sql( $pin->{instant}, $column ) . ' = '
      . $self->_compile_instant_bound( undef, $pin->{instant}, $pin->{value},
        $params );
}

sub _qualified {
    my ( $self, $alias, $field ) = @_;
    return $self->_sql_name($alias) . '.' . $self->_sql_name($field);
}

# ON CONFLICT ... DO UPDATE updates the conflicting row whatever its scope.
# A scope predicate (host, trusted or engine tenant) is kept only when each
# of its conjuncts is an equality on a conflict-target column: the
# conflicting row then holds the candidate's value there, and the candidate
# was admitted under that scope. Any other scope is refused, as MySQL and
# MariaDB refuse every scoped upsert.
sub _refuse_unbounded_scoped_upsert {
    my ( $command, $conflict ) = @_;
    my $scope = $command->scope_predicate;
    return unless defined $scope;
    my %target      = map { ( $_ => 1 ) } @$conflict;
    my $assignments = $command->assignments;
    for my $conjunct ( _top_conjuncts($scope) ) {
        my ( $field, $value ) = @{ $conjunct->arguments };
        next
          if $conjunct->kind eq 'eq'
          && blessed($field)
          && $field->kind eq 'field'
          && !ref( $field->arguments->[0] )
          && $target{ $field->arguments->[0] }
          && blessed($value)
          && $value->kind eq 'literal'
          && exists $assignments->{ $field->arguments->[0] };
        Selecto::Error->throw(
            'unsupported_scope_predicate',
'an upsert can keep a write scope only on its conflict-target columns',
            { upsert_strategy => 'on_conflict' }
        );
    }
    return;
}

sub _compile_write {
    my ( $self, $command ) = @_;

    # The relations the write's SQL names: its target and every reference
    # guard's parent (the session checks refuse temp shadows of them).
    local $self->{_selecto_relation_sink} = {};
    local $self->{_selecto_bind_copies}   = [];
    my $compiled = $self->_compile_write_sql($command);
    return $compiled unless ref($compiled) eq 'HASH';
    $compiled->{relations} = [ sort keys %{ $self->{_selecto_relation_sink} } ];
    my $logical = $self->_logical_params( $compiled->{params} );
    $compiled->{logical_params} = $logical if $logical;
    return $compiled;
}

# An exact comparison binds its values twice: compared as the column compares
# them, then by their bytes. A dialect calls this before it binds the second
# copy, so that a compiled write can report each value once.
sub _note_bind_copies {
    my ( $self, $params, $count ) = @_;
    push @{ $self->{_selecto_bind_copies} },
      [ refaddr($params), scalar(@$params), $count ]
      if ref( $self->{_selecto_bind_copies} ) eq 'ARRAY';
    return;
}

# The bound values without the second copies; undef where there are none.
sub _logical_params {
    my ( $self, $params ) = @_;
    return unless ref($params) eq 'ARRAY';
    my %copy;
    for my $entry ( @{ $self->{_selecto_bind_copies} } ) {
        my ( $owner, $start, $count ) = @$entry;
        next unless $owner == refaddr($params);
        for my $at ( $start .. $start + $count - 1 ) {
            my ( $twin, $second ) = @$params[ $at - $count, $at ];
            Selecto::Error->throw( 'invalid_query',
                'exact comparison parameters lost their pairing' )
              unless defined($twin)
              && defined($second)
              && "$twin" eq "$second";
            $copy{$at} = 1;
        }
    }
    return unless %copy;
    return [ map { $params->[$_] } grep { !$copy{$_} } 0 .. $#$params ];
}

sub _compile_write_sql {
    my ( $self, $command ) = @_;
    $self->_validate_write_cardinality($command);
    my $relation = Selecto::Identifier::checked( $command->relation );
    my $target_sql =
      $self->_note_relation( $self->_relation_sql( undef, $relation ) );
    my $operation   = $command->operation;
    my $assignments = $command->assignments;
    if ( $operation eq 'insert' || $operation eq 'upsert' ) {
        Selecto::Error->throw(
            'query_enforcement_unsupported_operation',
            'query-enforced upsert is not supported'
        ) if defined( $command->query_enforcement ) && $operation eq 'upsert';
        my @fields = sort keys %$assignments;
        Selecto::Error->throw( 'invalid_write', 'insert requires assignments' )
          unless @fields;
        my $insert_predicate = Selecto::QueryEnforcement::combine(
            $command->predicate,
            $command->scope_predicate,
            defined( $command->query_enforcement )
            ? $command->query_enforcement->predicate
            : undef,
        );
        if ($insert_predicate) {
            if ( exists $command->metadata->{__selecto_insert_types} ) {
                Selecto::InsertAdmission->prepare( $insert_predicate,
                    $assignments,
                    $command->metadata->{__selecto_insert_types} );
            }
            else {
                # Explicit *_unsafe adapter tooling: the in-process v2
                # evaluator decides by declared type. A command's declared
                # field_types (a portable command carries them) are names
                # only, never checked against the column, so they are
                # unverified: the evaluator decides nothing but NULL, and the
                # comparison is deferred to the verified-storage check before
                # DML (_check_typed_insert_admission). Without declared types
                # there is no such check and the insert is refused.
                my $types = _declared_admission_types($command);
                my $truth = eval {
                    Selecto::QueryEnforcement::evaluate(
                        $insert_predicate,
                        $self->_insert_candidate($assignments),
                        $types // {},
                        metadata => 'unverified',
                        backend  => $self->name =~ /\A(?:mysql|mariadb)\z/
                        ? 'mysql_family'
                        : 'other'
                    );
                };
                unless ( defined $truth ) {
                    my $error = $@;
                    die $error
                      unless defined($types)
                      && blessed($error)
                      && $error->isa('Selecto::Error')
                      && $error->code eq 'query_rule_not_evaluable'
                      && !$error->details->{missing_fields};
                }
                Selecto::Error->throw(
                    'query_rule_violation',
                    'insert candidate does not satisfy the enforced query',
                    { truth_value => $truth },
                ) if defined($truth) && $truth ne 'true';
            }
        }
        my @params;
        my @values = map {
            $self->_compile_assignment_value( $assignments->{$_}, \@params,
                $operation, 1 )
        } @fields;

        # A guarded row is inserted through a SELECT that yields it only when
        # every referenced parent belongs to the trusted tenant (TW-05).
        my $guard = $self->_compile_foreign_key_guards( $command, \@params );
        Selecto::Error->throw( 'invalid_write',
            'a guarded insert cannot assign DEFAULT' )
          if defined($guard) && grep { $_ eq 'DEFAULT' } @values;
        my $sql =
            'INSERT INTO '
          . $target_sql . ' ('
          . join( ', ',
            map { $self->_sql_name( Selecto::Identifier::checked($_) ) }
              @fields )
          . ')'
          . (
            defined($guard)
            ? ' ' . $self->_guarded_insert_source( \@values, $guard )
            : ' VALUES (' . join( ', ', @values ) . ')'
          );
        if ( $operation eq 'upsert' ) {
            my $metadata = $command->metadata;
            my $conflict = $metadata->{conflict_target};
            my $updates  = $metadata->{upsert_update_fields};
            Selecto::Error->throw( 'invalid_write',
                'upsert conflict target must be a non-empty string array' )
              unless ref($conflict) eq 'ARRAY'
              && @$conflict
              && !grep { ref($_) } @$conflict;
            Selecto::Error->throw( 'invalid_write',
                'upsert update fields must be a non-empty string array' )
              unless ref($updates) eq 'ARRAY'
              && !( grep { ref($_) } @$updates )
              && ( @$updates || $self->_admits_empty_upsert_mask($command) );
            _refuse_unbounded_scoped_upsert( $command, $conflict );
            $sql .= $self->_guarded_upsert_clause( $command, $conflict,
                $updates, \@params );
        }
        return $self->_append_returning( $sql, \@params, $command );
    }
    if ( $operation eq 'update' ) {
        my @fields = sort keys %$assignments;
        Selecto::Error->throw( 'invalid_write', 'update requires assignments' )
          unless @fields;
        my @params;
        my @set = map {
            $self->_sql_name( Selecto::Identifier::checked($_) ) . ' = '
              . $self->_compile_assignment_value( $assignments->{$_}, \@params,
                $operation, 1 )
        } @fields;
        my $predicate = $self->_compile_write_predicate(
            Selecto::QueryEnforcement::combine(
                $command->predicate,
                $command->scope_predicate,
                defined( $command->query_enforcement )
                ? $command->query_enforcement->predicate
                : undef,
            ),
            \@params,
        );
        my $guard = $self->_compile_foreign_key_guards( $command, \@params );

        # In brackets: an OR in the predicate must not lift the guard.
        $predicate = "($predicate) AND $guard" if defined $guard;
        return $self->_append_returning(
            'UPDATE '
              . $target_sql . ' SET '
              . join( ', ', @set )
              . " WHERE $predicate",
            \@params, $command
        );
    }
    if ( $operation eq 'delete' ) {
        my @params;
        my $predicate = $self->_compile_write_predicate(
            Selecto::QueryEnforcement::combine(
                $command->predicate,
                $command->scope_predicate,
                defined( $command->query_enforcement )
                ? $command->query_enforcement->predicate
                : undef,
            ),
            \@params,
        );
        return $self->_append_returning(
            'DELETE FROM ' . $target_sql . " WHERE $predicate",
            \@params, $command );
    }
    Selecto::Error->throw( 'invalid_write',
        "unsupported operation $operation" );
}

# The conflict clause with the guard of the row that the upsert changes. A dialect
# whose own clause leaves that guard out cannot take the write.
sub _guarded_upsert_clause {
    my ( $self, $command, $conflict, $updates, $params ) = @_;
    my $guard =
      $self->_conflict_guards_in_clause
      ? $self->_compile_conflict_guards(
        $command,
        $self->_sql_name( Selecto::Identifier::checked( $command->relation ) ),
        $params
      )
      : undef;
    my $table =
      $self->_sql_name( Selecto::Identifier::checked( $command->relation ) );
    my $types  = $command->metadata->{__selecto_insert_types} // {};
    my %target = map { ( $_ => 1 ) } @$conflict;
    local $self->{_selecto_stored_tenants} = [
        map {
            my $field = $self->_sql_name( Selecto::Identifier::checked($_) );
            my $exact =
              $self->_guard_identity_exact( { tenant_type => $types->{$_} } );
            !defined(
                Selecto::Engine::_literal_value( $command->assignments->{$_} ) )
              ? "$table.$field IS NULL"

              # The conflict target found the row by it.
              : !$exact && $target{$_} ? ()
              : $self->_identity_equal_sql( "$table.$field", "EXCLUDED.$field",
                $exact )
        } @{ $command->metadata->{__selecto_stored_tenants} // [] }
    ];
    local $self->{_selecto_conflict_guard} = $guard;
    my $sql = $self->_compile_upsert_clause( $conflict, $updates );
    Selecto::Error->throw(
        'write_capability_missing',
        'adapter cannot keep the tenant of the row that an upsert finds',
        { relation => $command->relation }
    ) if @{ $self->{_selecto_stored_tenants} // [] };
    Selecto::Error->throw(
        'write_capability_missing',
        'adapter cannot check a parent that a field of the row chooses',
        { relation => $command->relation }
    ) if defined $self->{_selecto_conflict_guard};
    return $sql;
}

# Dialect hook: whether DO UPDATE takes a WHERE that reads another table.
sub _conflict_guards_in_clause { return 1; }

# Give the guards of the fields that a graph binds the values that it assigned.
# A null reference names no row and needs no guard. A preview does not know every
# value: with "preview" it leaves out the guards that have none.
sub _with_bound_guards {
    my ( $command, %options ) = @_;
    my $guards = $command->foreign_key_guards;
    return $command unless grep { $_->{bound} } @$guards;
    my $assignments = $command->assignments;
    my @guards;
    for my $guard (@$guards) {
        if ( delete $guard->{bound} ) {
            my $field = $guard->{field};
            Selecto::Error->throw(
                'invalid_write_graph',
                'graph binding value of a guarded field is unavailable',
                { field => $field }
            ) unless exists( $assignments->{$field} ) || $options{preview};
            next unless defined $assignments->{$field};
            $guard->{value} = $assignments->{$field};
            my @more = grep { $_->{bound} } @{ $guard->{more_keys} // [] };
            next if grep { !defined $assignments->{ $_->{field} } } @more;
            for my $part (@more) {
                delete $part->{bound};
                $part->{value} = $assignments->{ $part->{field} };
            }
        }
        push @guards, $guard;
    }
    return $command->with_foreign_key_guards( \@guards );
}

# The guards of the statement itself; one of a key that the database generates
# is checked when the row is written (_check_generated_key).
sub _row_guards {
    my ($command) = @_;
    return
      grep { !( ref($_) eq 'HASH' && $_->{generated} ) }
      @{ $command->foreign_key_guards };
}

sub _generated_guards {
    my ($command) = @_;
    return if $command->operation !~ /\A(?:insert|upsert)\z/;
    return
      grep { ref($_) eq 'HASH' && $_->{generated} }
      @{ $command->foreign_key_guards };
}

# Dialect hook: hold off every other write that checks one of these shared keys
# until this transaction ends. Two rows of one key in two tables are no conflict
# to the database, so neither write would see the other's uncommitted row.
sub _lock_shared_keys { return; }

# Dialect hook: whether a key that another table shares is checked once more when
# its row is written, with a read that waits for the other write (_shared_key_read).
sub _rechecks_shared_keys { return 0 }
sub _shared_key_read      { return $_[1]->() }

# One name for the key that two tables share, from either of them, and one
# spelling of a number or a uuid whichever type its column has.
sub _shared_key_names {
    my ( $command, @guards ) = @_;
    my %names;
    for
      my $guard ( grep { ref($_) eq 'HASH' && $_->{outside} && !$_->{optional} }
        @guards )
    {
        my $value = lc( $guard->{value} // '' );
        $value =~ s/\A\s+|\s+\z//g;
        $names{ join ' ', sort( $command->relation, $guard->{relation} ),
            $value } = 1;
    }
    my @names = sort keys %names;
    return @names;
}

sub _returns_generated_key { return $_[0]->write_capabilities->{returning} }

# The key that the database generated for the row that $command has just
# inserted, for a dialect whose insert does not return it.
sub _generated_key {
    Selecto::Error->throw( 'write_capability_missing',
        'adapter cannot read the key that it generated for a new row' );
}

sub _check_generated_key {
    my ( $self, $command, $key, @guards ) = @_;
    Selecto::Error->throw(
        'query_rule_not_evaluable',
        'the generated key of a new row is not known',
        { relation => $command->relation, field => $guards[0]{field} }
    ) if !defined($key) || ref($key);
    return $self->_check_shared_keys(
        $command,
        map {
            my %guard = ( %$_, value => $key );
            delete $guard{generated};
            \%guard;
        } @guards
    );
}

sub _check_shared_keys {
    my ( $self, $command, @guards ) = @_;
    my $held;
    my $ok = eval {
        $self->_lock_shared_keys( _shared_key_names( $command, @guards ) );
        my @params;
        my $sql = $self->_shared_key_read(
            sub {
                $self->_compile_foreign_key_guards(
                    $command->with_foreign_key_guards( \@guards ), \@params );
            }
        );
        my $sth = $self->dbh->prepare(
            $self->_statement_sql("SELECT CASE WHEN $sql THEN 1 ELSE 0 END") )
          or die _dbi_error( $self->dbh, 'reference check preparation failed' );
        defined( $self->_execute_statement( $sth, \@params ) )
          or die _dbi_error( $sth, 'reference check failed' );
        ($held) = $sth->fetchrow_array;
        die _dbi_error( $sth, 'reference check fetch failed' ) if $sth->err;
        $sth->finish;
        1;
    };
    die $self->normalize_error($@) unless $ok;
    _guarded_cardinality($command) unless $held;
    return;
}

# TW-05: one EXISTS per foreign-key guard, ANDed; undef without guards. The
# parent's columns are qualified by an alias so a column missing from it
# fails instead of resolving to the written row, and the referenced value and
# trusted tenants are bound.
sub _compile_foreign_key_guards {
    my ( $self, $command, $params ) = @_;
    my @guards  = _row_guards($command);
    my @choices = grep { ref($_) eq 'HASH' && $_->{parents} } @guards;
    @guards = grep { !( ref($_) eq 'HASH' && $_->{parents} ) } @guards
      if @choices;
    my @sql = $self->_compile_row_guards( $params, @guards );
    push @sql, $self->_compile_parent_choice( $command, $_, $params )
      for @choices;
    return @sql ? join( ' AND ', @sql ) : undef;
}

sub _compile_row_guards {
    my ( $self, $params, @guards ) = @_;
    my $alias         = $self->_sql_name('selecto_fk_parent');
    my $valid_tenants = sub {
        my ($condition) = @_;
        return
             ref($condition) eq 'HASH'
          && defined( $condition->{tenant_field} )
          && ref( $condition->{tenants} ) eq 'ARRAY'
          && @{ $condition->{tenants} }
          && !grep { !defined($_) || ref($_) } @{ $condition->{tenants} };
    };
    return map {
        my $guard = $_;
        Selecto::Error->throw( 'invalid_write',
            'foreign-key guard must name its parent and literal value' )
          unless ref($guard) eq 'HASH'
          && defined( $guard->{value} )
          && !ref( $guard->{value} )
          && (
               !exists( $guard->{tenant_field} )
            && !exists( $guard->{tenants} )
            && !exists( $guard->{more_tenant_fields} )
            || $valid_tenants->($guard)
            && (  !exists( $guard->{more_tenant_fields} )
                || ref( $guard->{more_tenant_fields} ) eq 'ARRAY'
                && !grep { !$valid_tenants->($_) }
                @{ $guard->{more_tenant_fields} } )
          );
        push @$params, $guard->{value};
        my $value = $self->placeholder( scalar @$params );
        my ( $more_sql, @stored ) = ('');
        for my $part ( @{ $guard->{more_keys} // [] } ) {
            my $there =
              "$alias."
              . $self->_sql_name(
                Selecto::Identifier::checked( $part->{target_field} ) );
            if ( defined $part->{stored} ) {
                my $here = join '.',
                  map { $self->_sql_name( Selecto::Identifier::checked($_) ) }
                  @{$part}{qw(stored field)};
                push @stored, $here;
                $more_sql .= " AND $there = $here";
                next;
            }
            Selecto::Error->throw( 'invalid_write',
                'foreign-key guard must name its literal values' )
              if !defined( $part->{value} ) || ref( $part->{value} );
            push @$params, $part->{value};
            $more_sql .=
              " AND $there = " . $self->placeholder( scalar @$params );
        }

        # On a two-column root one referenced row can be guarded on each root
        # tenant column, each with its own set, in the same EXISTS.
        my @tenant_sql = map {
            my $condition = $_;
            $self->_identity_values_sql(
                "$alias."
                  . $self->_sql_name(
                    Selecto::Identifier::checked( $condition->{tenant_field} )
                  ),
                $condition->{tenants},
                $params,
                $self->_guard_identity_exact($condition)
            );
          } ( exists( $guard->{tenant_field} ) ? ($guard) : () ),
          @{ $guard->{more_tenant_fields} // [] };

       # An "outside" guard refuses a row that these conditions do not hold for,
       # one without a tenant too, and asks for no row.
        Selecto::Error->throw( 'invalid_write',
            'foreign-key guard must name the tenants of its parent' )
          if $guard->{outside} && !@tenant_sql;
        my $tenant_sql =
          !$guard->{outside}
          ? join( '', map { " AND $_" } @tenant_sql )
          : ' AND CASE WHEN '
          . join( ' AND ', @tenant_sql )
          . ' THEN 0 ELSE 1 END = 1';
        my $v3_where_sql = '';
        if ( ref( $guard->{v3_where} ) eq 'ARRAY' && @{ $guard->{v3_where} } ) {
            my ( $w_only, $w_corr ) =
              $self->_compile_v3_assoc_where( undef, $guard->{v3_where},
                'selecto_fk_parent', undef, $params, undef,
                $guard->{relation} );
            my @w = ( @$w_only, @$w_corr );
            $v3_where_sql = join( '', map { " AND $_" } @w ) if @w;
        }
        my $select = 'SELECT 1 FROM '
          . $self->_note_relation(
            $self->_relation_sql(
                undef, Selecto::Identifier::checked( $guard->{relation} )
            )
          )
          . " AS $alias"
          . " WHERE $alias."
          . $self->_sql_name(
            Selecto::Identifier::checked( $guard->{target_field} ) )
          . " = $value"
          . $more_sql
          . $tenant_sql
          . $v3_where_sql;

        # A stored column that is empty makes the row name nobody.
        @stored
          ? '('
          . join( ' OR ',
            ( map { "$_ IS NULL" } @stored ),
            $self->_stored_key_exists_sql( $guard, $select ) )
          . ')'
          : ( $guard->{outside} ? 'NOT ' : '' )
          . $self->_foreign_key_exists_sql($select);
    } @guards;
}

sub _foreign_key_exists_sql { return "EXISTS ($_[1])"; }

# The same for a check that also reads the row that is written.
sub _stored_key_exists_sql {
    my ( $self, $guard, $select ) = @_;
    my ($written) =
      grep { defined } map { $_->{stored} } @{ $guard->{more_keys} };
    return $self->_correlated_exists_sql( $select,
        Selecto::Identifier::same_table( $guard->{relation}, $written ) );
}

# The guard of a key that conditions take to different tables
# (Selecto::Engine::_parent_choice_guards) in the statement of the row. An
# upsert's guard of the row that it changes is part of its conflict clause.
sub _compile_parent_choice {
    my ( $self, $command, $guard, $params ) = @_;
    return if $guard->{conflict};
    my $table =
      $self->_sql_name( Selecto::Identifier::checked( $command->relation ) );
    if ( $command->operation eq 'update' ) {
        return $self->_parent_choice_sql(
            $command,
            $guard,
            $table,
            $guard->{new_key}
            ? undef
            : "$table." . $self->_sql_name( $guard->{field} ),
            $params
        );
    }
    return $self->_parent_choice_sql( $command, $guard, $table, undef,
        $params );
}

# Those guards of an upsert's stored row, which $row names; undef without any.
sub _compile_conflict_guards {
    my ( $self, $command, $row, $params ) = @_;
    my @sql = map {
        $self->_parent_choice_sql( $command, $_, $row,
            $_->{new_key} ? undef : "$row." . $self->_sql_name( $_->{field} ),
            $params )
      }
      grep { ref($_) eq 'HASH' && $_->{conflict} }
      @{ $command->foreign_key_guards };
    return @sql ? join( ' AND ', @sql ) : undef;
}

# True when one of the associations has a row with the key that meets its conditions,
# as a read joins the two rows, with the values that the write assigns. $row names
# the stored row and $stored_key its key, undef where the write assigns the key
# (new_key in the guard).
# With $assigned an assigned value is the SQL that it gives for the field, as in a
# MERGE, whose rows are a table. The result is never NULL.
sub _parent_choice_sql {
    my ( $self, $command, $guard, $row, $stored_key, $params, $assigned ) = @_;
    my $assignments = $command->assignments;
    my $given       = sub {
        my $value = $assignments->{ $_[0] };
        return blessed($value)
          && $value->isa('Selecto::Write::Expression')
          ? $value->arguments->[0]
          : $value;
    };
    my $bind = sub {
        push @$params, $_[0];
        return $self->placeholder( scalar @$params );
    };

    # A key of NULL names no parent.
    my $new_key = defined($stored_key) ? undef : $given->( $guard->{field} );
    return () unless defined($stored_key) || defined($new_key);
    my $alias    = $self->_sql_name('selecto_fk_parent');
    my $relation = $command->relation;
    my $exists   = sub {
        my ( $parent, $with_conditions ) = @_;
        my $table = Selecto::Identifier::checked( $parent->{relation} );
        my $of    = sub {
            "$alias."
              . $self->_sql_name( Selecto::Identifier::checked( $_[0] ) );
        };
        my @where = ( $of->( $parent->{key} ) . ' = '
              . ( $stored_key // $bind->($new_key) ) );
        push @where, map {
            $self->_identity_values_sql( $of->( $_->{tenant_field} ),
                $_->{tenants}, $params, $self->_guard_identity_exact($_) )
        } $with_conditions || $parent->{per_tenant}
          ? @{ $parent->{tenants} }
          : ();
        my $reads_row = defined $stored_key;

      # The tenant of a row that has no tenant column is that of a row above it.
        for my $above ( $with_conditions ? @{ $parent->{above} // [] } : () ) {
            my $field = $above->{steps}[0]{child_key};
            my $value = $given->($field);
            $reads_row = 1 unless defined $value;
            push @where,
              $self->_tenant_above_sql(
                $above,
                defined($value)
                ? $bind->($value)
                : "$row."
                  . $self->_sql_name( Selecto::Identifier::checked($field) ),
                $of->( $above->{target} )
              );
        }
        for my $condition ( $with_conditions ? @{ $parent->{conditions} } : () )
        {
            if ( exists $condition->{right_literal} ) {
                my $lit = $condition->{right_literal};
                if ( $assigned || $condition->{from} eq 'stored' ) {
                    $reads_row = 1;
                    my $left =
                      $condition->{from} eq 'stored'
                      ? "$row."
                      . $self->_sql_name(
                        Selecto::Identifier::checked( $condition->{left} ) )
                      : $assigned->( $condition->{left} );
                    if ( !defined $lit ) {
                        push @where,
                          $condition->{open} ? "$left IS NULL" : '1 = 0';
                    }
                    else {
                        push @where, $self->_condition_sql(
                            $condition,
                            $left,
                            $condition->{type},
                            sub {
                                $self->_identity_values_sql( $left, [$lit],
                                    $params, $_[0] );
                            },
                            sub { $bind->($lit) }
                        );
                    }
                    next;
                }
                my $value = $given->( $condition->{left} );
                if ( !defined($value) || !defined($lit) ) {
                    push @where,
                      ( $condition->{open} && !defined($value) && !defined($lit) )
                      ? '1 = 1'
                      : '1 = 0';
                    next;
                }
                my $op = $condition->{op} // 'eq';
                my $ok =
                    $op eq 'eq' ? ( "$value" eq "$lit" )
                  : $op eq 'ne' ? ( "$value" ne "$lit" )
                  :               0;
                push @where, $ok ? '1 = 1' : '1 = 0';
                next;
            }
            my $right = $of->( $condition->{right} );
            if ( $assigned || $condition->{from} eq 'stored' ) {
                $reads_row = 1;
                my $left =
                  $condition->{from} eq 'stored'
                  ? "$row."
                  . $self->_sql_name(
                    Selecto::Identifier::checked( $condition->{left} ) )
                  : $assigned->( $condition->{left} );
                push @where,
                  $self->_condition_sql(
                    $condition,
                    $right,
                    $condition->{type},
                    sub { $self->_identity_equal_sql( $left, $right, $_[0] ) },
                    sub { $left }
                  );
                next;
            }
            my $value = $given->( $condition->{left} );
            if ( !defined $value ) {
                push @where, $condition->{open} ? "$right IS NULL" : '1 = 0';
                next;
            }
            push @where, $self->_condition_sql(
                $condition,
                $right,
                $condition->{type},
                sub {
                    $self->_identity_values_sql( $right, [$value], $params,
                        $_[0] );
                },
                sub { $bind->($value) }
            );
        }
        my $select =
            'SELECT 1 FROM '
          . $self->_note_relation( $self->_relation_sql( undef, $table ) )
          . " AS $alias WHERE "
          . join( ' AND ', @where );
        return $reads_row
          ? $self->_correlated_exists_sql( $select, $table eq $relation )
          : $self->_foreign_key_exists_sql($select);
    };
    my @any;
    push @any, "$stored_key IS NULL" if defined $stored_key;
    push @any, $exists->( $_, 1 ) for @{ $guard->{parents} };
    push @any,
      'NOT ('
      . join( ' OR ', map { $exists->( $_, 0 ) } @{ $guard->{parents} } ) . ')'
      if $guard->{may_be_absent};
    return '(' . join( ' OR ', @any ) . ')';
}

# Whether $tenant is that of the row above, which the written row names by $key, and on
# from there where that row has no tenant column either.
sub _tenant_above_sql {
    my ( $self, $above, $key, $tenant ) = @_;
    my @steps  = @{ $above->{steps} };
    my $column = sub {
        $self->_sql_name("selecto_row_above_$_[0]") . '.'
          . $self->_sql_name( Selecto::Identifier::checked( $_[1] ) );
    };
    my @from = map {
        $self->_note_relation(
            $self->_relation_sql(
                undef, Selecto::Identifier::checked( $steps[$_]{relation} )
            )
          )
          . ' AS '
          . $self->_sql_name("selecto_row_above_$_")
          . (
            $_
            ? ' ON '
              . $column->( $_,     $steps[$_]{key} ) . ' = '
              . $column->( $_ - 1, $steps[$_]{child_key} )
            : ''
          )
    } 0 .. $#steps;
    my $of = $column->( $#steps, $above->{column} );
    return
        'EXISTS (SELECT 1 FROM '
      . join( ' JOIN ', @from )
      . ' WHERE '
      . $column->( 0, $steps[0]{key} )
      . " = $key AND "
      . $self->_condition_sql(
        { op => 'eq', tenant => 1 },
        $tenant, $above->{type},
        sub { $self->_identity_equal_sql( $of, $tenant, $_[0] ) },
        sub { $of }
      ) . ')';
}

# Dialect hook: an EXISTS whose query names the row that the statement changes; with
# $same, one that reads the table of that row too.
sub _correlated_exists_sql { return "EXISTS ($_[1])"; }

# A referenced parent's tenant column is compared with the trusted tenants by
# the parent column's own declared type (the guard's tenant_type), exactly
# unless it is declared numeric: the written relation's tenant type says
# nothing about the parent's column.
sub _guard_identity_exact {
    my ( $self, $condition ) = @_;
    return 0 unless $self->_exact_identity_compare;
    return $self->_identity_type(
        ref($condition) eq 'HASH' ? $condition->{tenant_type} : undef );
}

sub _guarded_insert_source {
    my ( $self, $values, $guard ) = @_;
    return 'SELECT ' . join( ', ', @$values ) . " WHERE $guard";
}

sub _insert_candidate {
    my ( $self, $assignments ) = @_;
    my %candidate;
    for my $field ( keys %$assignments ) {
        my $value = $assignments->{$field};
        if ( blessed($value) && $value->isa('Selecto::Write::Expression') ) {
            next unless $value->kind eq 'literal';
            $candidate{$field} = $value->arguments->[0];
        }
        else {
            $candidate{$field} = $value;
        }
    }
    return \%candidate;
}

sub _compile_assignment_value {
    my ( $self, $value, $params, $operation, $top_level ) = @_;
    unless ( blessed($value) && $value->isa('Selecto::Write::Expression') ) {
        push @$params, $value;
        return $self->placeholder( scalar @$params );
    }
    return $self->_compile_mutation_expression( $value, $params, $operation,
        $top_level );
}

sub _compile_mutation_expression {
    my ( $self, $expression, $params, $operation, $top_level ) = @_;
    Selecto::Error->throw( 'invalid_write', 'invalid mutation expression' )
      unless blessed($expression)
      && $expression->isa('Selecto::Write::Expression');
    my $kind      = $expression->kind;
    my $arguments = $expression->arguments;
    if ( $kind eq 'literal' ) {
        push @$params, $arguments->[0];
        return $self->placeholder( scalar @$params );
    }
    if ( $kind eq 'now' ) {
        push @$params, $self->_server_timestamp;
        return $self->placeholder( scalar @$params );
    }
    if ( $kind eq 'context' ) {
        my $name = $arguments->[0];
        my $ctx  = $self->{_selecto_context} // {};
        Selecto::Error->throw(
            'missing_context',
            "required context value $name is missing",
            { name => $name }
        ) unless exists $ctx->{$name};
        push @$params, $ctx->{$name};
        return $self->placeholder( scalar @$params );
    }
    if ( $kind eq 'this' ) {
        my $col = $arguments->[0];

        # A delete has the row above at hand, and binds what it holds.
        if ( my $row = $self->{_v3_this_row} ) {
            push @$params, $row->{$col};
            return $self->placeholder( scalar @$params );
        }
        Selecto::Error->throw(
            'invalid_query',
            'this reference is only valid inside an association where clause',
            { column => $col }
        ) unless defined $self->{_v3_this_alias};
        return $self->_qualified( $self->{_v3_this_alias}, $col );
    }
    return 'CURRENT_TIMESTAMP' if $kind eq 'current_timestamp';
    if ( $kind eq 'default' ) {
        Selecto::Error->throw( 'invalid_write',
            'DEFAULT must be a complete assignment value' )
          unless $top_level;
        return $self->_compile_mutation_default($operation);
    }
    if ( $kind eq 'field' ) {
        Selecto::Error->throw(
            'invalid_write',
'mutation field references are supported only by update assignments',
        ) unless $operation eq 'update';
        return $self->_sql_name(
            Selecto::Identifier::checked( $arguments->[0] ) );
    }
    if ( $kind =~ /\A(?:add|subtract|multiply|divide)\z/ ) {
        my $operator = {
            add      => '+',
            subtract => '-',
            multiply => '*',
            divide   => '/',
        }->{$kind};
        return '('
          . $self->_compile_mutation_expression( $arguments->[0], $params,
            $operation, 0 )
          . " $operator "
          . $self->_compile_mutation_expression( $arguments->[1], $params,
            $operation, 0 ) . ')';
    }
    if ( $kind eq 'coalesce' ) {
        return 'COALESCE(' . join(
            ', ',
            map {
                $self->_compile_mutation_expression( $_, $params, $operation,
                    0 )
            } @{ $arguments->[0] }
        ) . ')';
    }
    Selecto::Error->throw( 'invalid_write',
        "unsupported mutation expression $kind" );
}

sub _compile_mutation_default {
    my ( $self, $operation ) = @_;
    Selecto::Error->throw( 'invalid_write',
        'DEFAULT is not valid for this write operation' )
      unless $operation eq 'insert'
      || $operation eq 'upsert'
      || $operation eq 'update';
    return 'DEFAULT';
}

sub _append_returning {
    my ( $self, $sql, $params, $command ) = @_;
    Selecto::OperationBudget->new(
        limits => $command->metadata->{__selecto_limits},
        code   => 'invalid_write'
    )->consume_parameters( $params, label => 'write parameter' );
    my $returning = $command->metadata->{returning} // [];
    Selecto::Error->throw( 'invalid_write',
        'returning must be an array of declared identifiers' )
      unless ref($returning) eq 'ARRAY'
      && !grep { ref($_) || !defined($_) || !Selecto::Identifier::checked($_) }
      @$returning;
    if (@$returning) {
        Selecto::Error->throw( 'write_capability_missing',
            'adapter does not support returning' )
          unless $self->write_capabilities->{returning};
        $sql .= ' RETURNING ' . join(
            ', ',
            map {
                $self->_returning_field_sql( Selecto::Identifier::checked($_) )
            } @$returning
        );
    }
    return { sql => $sql, params => $params, returning => [@$returning] };
}

sub _returning_field_sql { return $_[0]->_sql_name( $_[1] ); }

sub _decode_returning_values {
    my ( $self, $sth, @values ) = @_;
    return @values;
}

sub _compile_write_predicate {
    my ( $self, $expression, $params ) = @_;
    Selecto::Error->throw( 'invalid_write', 'write predicate is required' )
      unless blessed($expression) && $expression->isa('Selecto::Expression');
    my $instant = $self->_compile_write_instant( $expression, $params );
    return $instant if defined $instant;
    my $kind      = $expression->kind;
    my $arguments = $expression->arguments;
    if ( $kind =~ /\A(?:eq|ne|gt|gte|lt|lte)\z/ ) {
        my $field = _write_field( $arguments->[0] );
        push @$params, _write_literal( $arguments->[1] );
        my $operator = {
            eq  => '=',
            ne  => '<>',
            gt  => '>',
            gte => '>=',
            lt  => '<',
            lte => '<='
        }->{$kind};
        return
            $self->_sql_name($field)
          . " $operator "
          . $self->placeholder( scalar @$params );
    }
    if ( $kind eq 'is_null' || $kind eq 'not_null' ) {
        my $operator = $kind eq 'is_null' ? 'IS NULL' : 'IS NOT NULL';
        return $self->_sql_name( _write_field( $arguments->[0] ) )
          . " $operator";
    }
    if ( $kind eq 'in' || $kind eq 'not_in' ) {
        my $values = $arguments->[1];
        Selecto::Error->throw(
            'query_rule_unsupported_predicate',
            'query-enforced IN requires values'
        ) unless ref($values) eq 'ARRAY' && @$values;
        my @markers =
          map { push @$params, $_; $self->placeholder( scalar @$params ) }
          @$values;
        my $sql = $self->_in_list_sql(
            $self->_sql_name( _write_field( $arguments->[0] ) ), \@markers );
        return $kind eq 'not_in' ? "NOT ($sql)" : $sql;
    }
    if ( $kind eq 'between' ) {
        my $col = $self->_sql_name( _write_field( $arguments->[0] ) );
        push @$params, _write_literal( $arguments->[1] );
        my $lo = $self->placeholder( scalar @$params );
        push @$params, _write_literal( $arguments->[2] );
        my $hi = $self->placeholder( scalar @$params );
        return "($col >= $lo AND $col <= $hi)";
    }
    if ( $kind =~ /\A(?:starts_with|text_contains|ends_with)(?:_ci)?\z/ ) {
        my $col  = $self->_sql_name( _write_field( $arguments->[0] ) );
        my $text = _write_literal( $arguments->[1] );
        Selecto::Error->throw( 'query_rule_unsupported_predicate',
            'portable text match requires a defined string' )
          unless defined($text) && !ref($text);
        return $self->_compile_text_match( $kind, $col, "$text", $params );
    }
    if ( $kind eq 'and' || $kind eq 'or' ) {
        my $nested = $arguments->[0];
        Selecto::Error->throw( 'query_rule_unsupported_predicate',
            'boolean write predicate requires expressions' )
          unless ref($nested) eq 'ARRAY' && @$nested;
        my $operator = $kind eq 'and' ? ' AND ' : ' OR ';
        return join( $operator,
            map { '(' . $self->_compile_write_predicate( $_, $params ) . ')' }
              @$nested );
    }
    return
      'NOT ('
      . $self->_compile_write_predicate( $arguments->[0], $params ) . ')'
      if $kind eq 'not';
    Selecto::Error->throw( 'query_rule_unsupported_predicate',
        'predicate is outside the portable write subset' );
}

sub _write_field {
    my ($expression) = @_;
    Selecto::Error->throw(
        'query_rule_unsupported_predicate',
        'portable write predicate requires a field'
    ) unless blessed($expression) && $expression->kind eq 'field';
    my $field = $expression->arguments->[0];
    Selecto::Error->throw( 'query_rule_unsupported_field',
        'association fields are not portable write guards' )
      if $field =~ /\./;
    return Selecto::Identifier::checked($field);
}

sub _write_literal {
    my ($expression) = @_;
    Selecto::Error->throw( 'query_rule_unsupported_predicate',
        'portable comparison requires a literal value' )
      unless blessed($expression) && $expression->kind eq 'literal';
    return $expression->arguments->[0];
}

sub insert_admission_storage {
    return Selecto::DieScope::selecto( \&insert_admission_storage,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    Selecto::Error->throw( 'query_rule_not_evaluable',
        'adapter cannot establish typed insert storage semantics' );
}

# The declared field types an untyped (*_unsafe) command carries for its
# deferred verified-storage check, or undef.
sub _declared_admission_types {
    my ($command) = @_;
    my $types = $command->metadata->{field_types};
    return ref($types) eq 'HASH' && keys(%$types) ? $types : undef;
}

sub _check_typed_insert_admission {
    my ( $self, $command ) = @_;
    return
      unless $command->operation eq 'insert' || $command->operation eq 'upsert';

    # Engine-governed commands carry the domain's types; explicit *_unsafe
    # tooling defers to this check through its declared field_types.
    my $types = $command->metadata->{__selecto_insert_types}
      // _declared_admission_types($command);
    return unless defined $types;    # Untyped tooling was refused at compile.
    my $predicate = Selecto::QueryEnforcement::combine(
        $command->predicate,
        $command->scope_predicate,
        defined( $command->query_enforcement )
        ? $command->query_enforcement->predicate
        : undef,
    );
    return unless $predicate;
    my $candidate =
      Selecto::InsertAdmission->prepare( $predicate, $command->assignments,
        $types );
    Selecto::Error->throw( 'query_rule_not_evaluable',
        'adapter cannot establish typed insert storage semantics' )
      unless $self->name =~ /\A(?:sqlite|postgresql|mysql|mariadb)\z/
      && $self->query_budget_supported;
    my $savepoint =
      $self->name eq 'postgresql'
      ? _savepoint_name('selecto_insert_admission')
      : undef;
    $self->_savepoint_command( create => $savepoint ) if $savepoint;
    my ( $budget, $error );
    my $ok = eval {
        $budget = $self->begin_query_budget( timeout_ms => 5000 );
        $self->_typed_insert_admission_probe( $command, $predicate, $candidate,
            $budget );
        1;
    };
    $error = $self->normalize_error($@) unless $ok;
    my $restored = eval {
        $self->_savepoint_command( rollback => $savepoint )
          if !$ok && $savepoint;
        $budget->close                                     if $budget;
        $self->_savepoint_command( release => $savepoint ) if $savepoint;
        1;
    };
    my $restore_error = $@;
    die $error                                 unless $ok;
    die $self->normalize_error($restore_error) unless $restored;
}

sub _typed_insert_admission_probe {
    my ( $self, $command, $predicate, $candidate, $budget ) = @_;

# This runs inside the write transaction. Concrete adapters verify actual
# column storage. Narrow trigger admission remains where certification requires it.
    my $storage =
      $self->insert_admission_storage( $command, $candidate->{types} );
    $budget->check;
    my @params;
    my $where  = $self->_compile_write_predicate( $predicate, \@params );
    my @fields = sort keys %{ $candidate->{values} };
    my @columns;
    for my $field (@fields) {
        my $spec = $storage->{$field};
        Selecto::Error->throw( 'query_rule_not_evaluable',
            'insert storage metadata is unavailable' )
          unless ref($spec) eq 'HASH' && defined( $spec->{cast} );
        push @params, $candidate->{values}{$field};
        my $value = 'CAST('
          . $self->placeholder( scalar @params ) . ' AS '
          . $spec->{cast} . ')';
        $value .= ' COLLATE ' . $spec->{collation}
          if defined $spec->{collation};
        push @columns, $value . ' AS ' . $self->_sql_name($field);
    }

    # Return an integer truth marker, independent of driver boolean settings
    # such as DBD::Pg's pg_bool_tf (where the string "f" is truthy in Perl).
    my $sql =
        'SELECT CASE WHEN ('
      . $where
      . ') THEN 1 ELSE 0 END, '
      . join( ', ', map { $self->_sql_name($_) } @fields )
      . ' FROM (SELECT '
      . join( ', ', @columns ) . ') AS '
      . $self->_sql_name('__selecto_candidate');
    Selecto::OperationBudget->new(
        limits => $command->metadata->{__selecto_limits},
        code   => 'invalid_write'
    )->consume_parameters( \@params, label => 'insert policy parameter' );
    my ( $sth, @row );
    my $ok = eval {
        $sth = $self->dbh->prepare( $self->_statement_sql($sql) );
        die _dbi_error( $self->dbh, 'insert admission preparation failed' )
          unless $sth;
        defined( $self->_execute_statement( $sth, \@params ) )
          or die _dbi_error( $sth, 'insert admission failed' );
        @row = $sth->fetchrow_array;
        die _dbi_error( $sth, 'insert admission fetch failed' ) unless @row;

        # Overflow to a non-finite database number is outside this profile.
        for my $index ( 0 .. $#fields ) {

            # A verified BOOLEAN cast cannot overflow; its driver rendering
            # may be 0/1 or t/f and need not match canonical caller scalars.
            next if $candidate->{types}{ $fields[$index] } eq 'boolean';
            Selecto::InsertAdmission::_value(
                $candidate->{types}{ $fields[$index] },
                $row[ $index + 1 ],
                $fields[$index]
            );

            # A uuid candidate must already be its canonical text: what
            # the cast stores (lower-case, hyphenated) is what was given.
            my $given = $candidate->{values}{ $fields[$index] };
            Selecto::InsertAdmission::_not_evaluable( $fields[$index] )
              if ( $storage->{ $fields[$index] }{profile} // '' ) eq 'uuid'
              && defined($given)
              && ( !defined( $row[ $index + 1 ] )
                || "$row[$index + 1]" ne "$given" );
        }
        1;
    };

    # Text that the storage type cannot read: no uuid for a uuid column, or else
    # a literal of the policy.
    my $failure = $ok ? undef : $@;
    my $state   = $ok ? ''    : ( eval { $self->dbh->state } // '' );
    if ( !$ok && $state eq '22P02' ) {
        eval { $sth->finish } if $sth;
        for my $field (@fields) {
            my $given = $candidate->{values}{$field};
            Selecto::InsertAdmission::_invalid_value( $field, 'uuid' )
              if ( $storage->{$field}{profile} // '' ) eq 'uuid'
              && defined($given)
              && !Selecto::InsertAdmission::_uuid_text("$given");
        }
        Selecto::InsertAdmission::_not_evaluable( $fields[0] // '' );
    }

    # Normalize first: finish clears the handle's SQLSTATE.
    my $error = $ok ? undef : $self->normalize_error($failure);
    eval { $sth->finish } if $sth;
    die $error unless $ok;
    $budget->check;
    Selecto::Error->throw(
        'query_rule_violation',
        'insert candidate does not satisfy the enforced query',
        { truth_value => 'false_or_unknown' }
    ) unless defined( $row[0] ) && "$row[0]" eq '1';
}

# Resolve declared cardinality independently of SQL rendering. A caller's
# legacy exact count remains an additional constraint; trusted engine ceilings
# bound both probes and the final effect, even for an otherwise unbounded range.
sub _validate_write_cardinality {
    my ( $self, $command ) = @_;
    my $metadata = $command->metadata;
    my $declared = exists $metadata->{expected_cardinality};
    my $expected = $command->expected_count;
    my ( $minimum, $maximum ) = ( 0, undef );
    if ($declared) {
        ( $minimum, $maximum ) = @{ Selecto::Write::Policy->cardinality_bounds(
                $metadata->{expected_cardinality}
            )
        };
        Selecto::Error->throw( 'invalid_expected_cardinality',
            'legacy count conflicts with declared write cardinality' )
          if defined($expected)
          && ( ref($expected)
            || "$expected" !~ /\A\d{1,9}\z/
            || $expected < $minimum
            || defined($maximum) && $expected > $maximum );
    }
    if ( exists $metadata->{__selecto_primary_key} ) {
        my $ceiling = $metadata->{__selecto_write_limit} // 1000;
        Selecto::Error->throw( 'invalid_write',
            'write row ceiling must be a positive integer' )
          if ref($ceiling) || "$ceiling" !~ /\A[1-9]\d{0,8}\z/;
        Selecto::Error->throw( 'invalid_write',
            'write cardinality requires a finite nonnegative integer' )
          if defined($expected)
          && ( ref($expected) || "$expected" !~ /\A\d{1,9}\z/ );
        Selecto::Error->throw( 'invalid_write',
            'write cardinality exceeds the trusted row ceiling' )
          if defined($expected) && $expected > $ceiling || $minimum > $ceiling;
        $maximum = 0 + $ceiling if !defined($maximum) || $maximum > $ceiling;
    }
    if ( defined $expected ) {
        $minimum = 0 + $expected;
        $maximum = 0 + $expected;
    }
    return {
        minimum  => $minimum,
        maximum  => $maximum,
        declared => $declared,
        expected => $declared ? $metadata->{expected_cardinality} : $expected
    };
}

sub _row_revision_value_sql { return 'CAST(' . $_[1] . ' AS TEXT)'; }
sub _reserve_row_revision   { return; }

# $where is what the database reports about the table that holds the key
# (relation, schema), for the details.
sub _unique_violation {
    my ( $self, $fields, $key, $where ) = @_;
    my $keys = $self->{_selecto_unique_keys} // {};
    $fields = $keys->{$key}
      if ( !$fields || !@$fields ) && defined($key) && exists( $keys->{$key} );
    if ( $fields && @$fields ) {
        my $signature = join '\0', sort @$fields;
        my @names = grep { join( '\0', sort @{ $keys->{$_} } ) eq $signature }
          sort keys %$keys;
        $key = $names[0] if @names == 1;
    }
    return Selecto::Error->new(
        code    => 'database_unique_violation',
        message => 'A value conflicts with an existing record.',
        details => {
            constraint => 'unique',
            $fields       && @$fields ? ( fields => [@$fields] )       : (),
            defined($key) && exists( $keys->{$key} ) ? ( key => $key ) : (),
            %{ $where // {} }
        }
    );
}

sub _row_revision_snapshot {
    my ( $self, $command, $lock ) = @_;
    require Selecto::RowRevision;
    my $meta   = $command->metadata;
    my $spec   = $meta->{__selecto_row_revision};
    my @fields = @{ Selecto::RowRevision->fields($spec) };
    my @types  = map {
        my $d = $meta->{__selecto_insert_types}{$_};
        ref($d) eq 'HASH' ? $d->{type} : $d
    } @fields;
    my $predicate = $meta->{__selecto_revision_target}
      // Selecto::QueryEnforcement::combine(
        $command->predicate,
        $command->scope_predicate,
        defined( $command->query_enforcement )
        ? $command->query_enforcement->predicate
        : undef
      );
    my @params;
    my $where = $self->_compile_write_predicate( $predicate, \@params );
    my $table = $self->_relation_sql( undef,
        Selecto::Identifier::checked( $command->relation ) );
    my $columns = join ', ', map {
        $self->_row_revision_value_sql( $self->_sql_name( $fields[$_] ),
            $types[$_] )
    } 0 .. $#fields;
    my $sql = "SELECT $columns FROM $table WHERE $where LIMIT 2";
    $sql .= ' FOR UPDATE'
      if $lock && $self->name =~ /\A(?:postgresql|mysql|mariadb)\z/;
    my ( $sth, @rows );
    my $ok = eval {
        $sth = $self->dbh->prepare( $self->_statement_sql($sql) )
          or die _dbi_error( $self->dbh, 'revision read preparation failed' );
        defined( $self->_execute_statement( $sth, \@params ) )
          or die _dbi_error( $sth, 'revision read failed' );
        while ( my @row = $sth->fetchrow_array ) { push @rows, [@row] }
        die _dbi_error( $sth, 'revision read fetch failed' ) if $sth->err;
        1;
    };
    my $error = $ok ? undef : $self->normalize_error($@);
    $sth->finish if $sth;
    die $error unless $ok;
    Selecto::Error->throw( 'row_revision_requires_identity',
        'a revision target must identify at most one row' )
      if @rows > 1;
    return ( 0, undef ) unless @rows;
    return ( 1, Selecto::RowRevision->token( $spec, $rows[0], \@types ) );
}

# Whether a reread that finds the revision unchanged, after a revision write
# matched no row, is repeated under a row lock. A dialect whose plain reads
# keep showing the transaction's earlier snapshot needs that to see the row
# as it is now.
sub _row_revision_recheck_locks { return 0 }

sub _check_row_revision_affected {
    my ( $self, $command ) = @_;
    my $expected = $command->metadata->{row_revision};
    my $current  = sub {
        my ( $exists, $token ) = @_;
        return $exists
          && ( ( !defined($token) && !defined($expected) )
            || defined($token)
            && defined($expected)
            && "$token" eq "$expected" );
    };
    my ( $exists, $token ) = $self->_row_revision_snapshot( $command, 0 );
    ( $exists, $token ) = $self->_row_revision_snapshot( $command, 1 )
      if $current->( $exists, $token ) && $self->_row_revision_recheck_locks;
    Selecto::Error->throw(
        'stale_revision',
        'the row revision is no longer current',
        { reason => $exists ? 'changed' : 'missing' }
    ) unless $current->( $exists, $token );
    return;
}

sub _prepare_row_revision {
    my ( $self, $command ) = @_;
    my $meta = $command->metadata;
    my $spec = $meta->{__selecto_row_revision} or return $command;
    $meta->{__selecto_revision_target} = Selecto::QueryEnforcement::combine(
        $command->predicate,
        $command->scope_predicate,
        defined( $command->query_enforcement )
        ? $command->query_enforcement->predicate
        : undef
    );
    $command = $command->with_metadata($meta);
    if ( exists $spec->{columns} ) {
        $self->_reserve_row_revision($command);
        my ( $exists, $token ) = $self->_row_revision_snapshot( $command, 1 );
        Selecto::Error->throw(
            'stale_revision',
            'the row revision is no longer current',
            { reason => $exists ? 'changed' : 'missing' }
        ) unless $exists && $token eq $meta->{row_revision};
        return $command;
    }

    # The token comparison is part of DML, including system version columns.
    return $command->_with(
        predicate => Selecto::QueryEnforcement::combine(
            $command->predicate,
            defined( $meta->{row_revision} )
            ? Selecto::Expression->eq( $spec->{column}, $meta->{row_revision} )
            : Selecto::Expression->is_null( $spec->{column} )
        )
    );
}

sub _check_write_cardinality {
    my ( $self, $command, $affected, $bounds ) = @_;
    $self->_check_row_revision_affected($command)
      if !$affected && $command->metadata->{__selecto_row_revision};
    $bounds //= $self->_validate_write_cardinality($command);
    Selecto::Error->throw(
        'cardinality_mismatch',
        _unexpected_rows($command),
        { expected => $bounds->{expected} }
      )
      if $affected < $bounds->{minimum}
      || defined( $bounds->{maximum} ) && $affected > $bounds->{maximum};
    return 1;
}

sub _execute_compiled_write_in_transaction {
    my ( $self, $command, $compiled ) = @_;
    my $bounds = $self->_validate_write_cardinality($command);
    $self->_admit_plan_storage( [$command] );
    local $self->{_selecto_revision_write} =
      $command->metadata->{__selecto_row_revision};
    my $revision_command = $self->_prepare_row_revision($command);
    $compiled = $self->_compile_write($revision_command)
      if $revision_command != $command;
    $command = $revision_command;
    local $self->{_selecto_unique_keys} =
      $command->metadata->{__selecto_unique_keys} // {};
    local $self->{_selecto_primary_key} =
      $command->metadata->{__selecto_primary_key};
    local $self->{_selecto_write_relation} = $command->relation;
    my @row_guards = _row_guards($command);

  # An update that changes what the check of its rows reads of other rows of the
  # table is checked when it is done: before, and while it runs, the check would
  # see old rows. The rows are named first and looked up again by their keys.
    my ( $named, $named_keys, @after );
    if ( _changes_parents( $command, @row_guards ) ) {
        ( $named, $named_keys ) =
          $self->_bounded_write_command( $command, by_key => 1 );
        if ($named_keys) {
            @after   = grep { ref($_) eq 'HASH' && $_->{parents} } @row_guards;
            $command = $named = $named->with_foreign_key_guards(
                [
                    grep { !( ref($_) eq 'HASH' && $_->{parents} ) }
                      @{ $named->foreign_key_guards }
                ]
            );
            $compiled = $self->_compile_write($command);
        }
    }

  # An update that leaves a row out because it would contradict its parent is
  # refused by the count of its rows. With any other count than an exact one the
  # statement returns for each row whether it fits, or, where RETURNING cannot
  # tell, the rows that it will change are named and counted first.
    my $chooses =
        !@after
      && $command->operation eq 'update'
      && grep { ref($_) eq 'HASH' && $_->{parents} } @row_guards;
    my $counted = $chooses
      && !( defined( $bounds->{maximum} )
        && $bounds->{minimum} == $bounds->{maximum} );
    my $row_guards = grep {
           !( $chooses || @after )
        || !( ref($_) eq 'HASH' && $_->{parents} )
    } @row_guards;
    $row_guards ||= $command->operation eq 'upsert'
      && $command->metadata->{__selecto_stored_tenants};
    my @fits =
      $counted && $self->_returns_parent_choice($command)
      ? grep { ref($_) eq 'HASH' && $_->{parents} } @row_guards
      : ();
    if (@fits) {
        $counted = 0;
        $command = $command->with_foreign_key_guards(
            [
                grep { !( ref($_) eq 'HASH' && $_->{parents} ) }
                  @{ $command->foreign_key_guards }
            ]
        );
        $compiled = $self->_compile_write($command);
    }
    $self->_check_parent_choices($command)
      if $counted && !$self->_locks_written_rows;
    if ( my @names = _shared_key_names( $command, @row_guards ) ) {
        eval { $self->_lock_shared_keys(@names); 1 }
          or die $self->normalize_error($@);
    }
    $self->_check_typed_insert_admission($command);
    my $post_image = _post_image_predicate($command);
    my $insert_guard =
      $self->name eq 'postgresql'
      ? _insert_post_image_predicate($command)
      : undef;
    my $same_statement =
      ( $post_image || $insert_guard ) && $self->_checks_written_rows;

    # Backends without UPDATE RETURNING still need locked identities and a
    # same-transaction read to evaluate the stored scope. Identity-bounded
    # RETURNING writes need neither that snapshot nor its budget/savepoint.
    $self->_admit_post_image_target($command)
      if $post_image && !$same_statement;
    my ( $bounded, $identities ) =
      $named_keys
      ? ( $named, $named_keys )
      : $self->_bounded_write_command(
        $command,
        $post_image   && !$same_statement
          || $counted && $self->_locks_written_rows ? ( force => 1 ) : ()
      );
    $compiled = $self->_compile_write($bounded) if $bounded != $command;
    $command  = $bounded;
    $self->_lock_checked_rows($command)
      if !$identities && grep { ref($_) eq 'HASH' && $_->{parents} }
      @row_guards;

    # A generated key comes back with the row, unless the dialect returns none.
    my $asked     = $compiled->{returning} // [];
    my @generated = _generated_guards($command);
    my $returns   = @generated && $self->_returns_generated_key;
    if ( $returns && !grep { $_ eq $generated[0]{field} } @$asked ) {
        my $column = $self->_returning_field_sql(
            Selecto::Identifier::checked( $generated[0]{field} ) );
        $compiled = {
            %$compiled,
            returning => [ @$asked, $generated[0]{field} ],
            sql       => $compiled->{sql}
              . ( @$asked ? ', ' : ' RETURNING ' )
              . $column,
        };
    }
    $compiled =
      $self->_with_scope_returning( $compiled, $post_image // $insert_guard )
      if $same_statement;
    $compiled = $self->_with_choice_returning( $command, $compiled, @fits )
      if @fits;
    my ( $sth, $affected, %values );
    my $ok = eval {
        $sth =
          $self->{dbh}->prepare( $self->_statement_sql( $compiled->{sql} ) );
        die _dbi_error( $self->{dbh}, 'database prepare failed' ) unless $sth;
        my $executed = $self->_execute_statement( $sth, $compiled->{params} );
        die _dbi_error( $sth, 'database write failed' )
          unless defined $executed;
        if ( $compiled->{scope_returning} ) {
            my @wanted = @{ $compiled->{returning} // [] };
            my ( $first, $returned );
            while ( my @row = $sth->fetchrow_array ) {
                _guarded_cardinality($command) if @fits && !pop @row;
                unless ( @row == @wanted + 1
                    && defined( $row[-1] )
                    && "$row[-1]" eq '1' )
                {
                    $self->_insert_scope_failure($command) if $insert_guard;
                    Selecto::Error->throw(
                        'query_rule_violation',
                        'written row no longer satisfies its trusted scope',
                        { truth_value => 'false_or_unknown' }
                    );
                }
                $first //= [ @row[ 0 .. $#wanted ] ] if @wanted;
                ++$returned;
            }
            die _dbi_error( $sth, 'database returning fetch failed' )
              if eval { $sth->err };
            if (@wanted) {
                $self->_check_write_cardinality( $command, 0, $bounds )
                  unless $returned;
                $self->_refuse_guarded_nothing($command)
                  if !$returned && $row_guards;
                Selecto::Error->throw( 'write_returning_missing',
                    'write did not return the requested row' )
                  if !$returned && @$asked && !$bounds->{declared};
                @values{@wanted} =
                  $self->_decode_returning_values( $sth, @$first )
                  if $returned;
            }
            $affected = $self->_logical_affected_rows( $command->operation,
                $returned // 0 );
        }
        elsif ( @{ $compiled->{returning} // [] } ) {
            my @row = $sth->fetchrow_array;
            die _dbi_error( $sth, 'database returning fetch failed' )
              if !@row && eval { $sth->err };

            # A guarded write that yields no row was refused by its guard.
            $self->_check_write_cardinality( $command, 0, $bounds ) unless @row;
            $self->_refuse_guarded_nothing($command)
              if !@row && $row_guards;
            Selecto::Error->throw( 'write_returning_missing',
                'write did not return the requested row' )
              if !@row && @$asked && !$bounds->{declared};
            @values{ @{ $compiled->{returning} } } =
              $self->_decode_returning_values( $sth, @row )
              if @row;

            # RETURNING emits one row per affected row. Some DBI drivers report
            # provisional counts until the result is exhausted. Drain before
            # checking cardinality or committing, retaining only the first row.
            my $returned = @row ? 1 : 0;
            while ( my @remaining = $sth->fetchrow_array ) { ++$returned; }
            die _dbi_error( $sth, 'database returning fetch failed' )
              if eval { $sth->err };
            $affected =
              $self->_logical_affected_rows( $command->operation, $returned );
        }
        else {
            $affected = $self->_logical_affected_rows( $command->operation,
                0 + $sth->rows );
        }
        1;
    };
    die $self->normalize_error($@) unless $ok;
    $self->_check_write_cardinality( $command, $affected, $bounds );
    _guarded_cardinality( $command, $affected )
      if $counted && $identities && $affected < @$identities;
    $self->_verify_post_image( $command, $post_image, $identities, $affected )
      if $post_image && !$same_statement;
    $self->_check_written_parents( $command, $named_keys, @after ) if @after;

# Without an expected count too, a write that only its guards kept from changing a
# row is refused rather than reported as an empty success.
    $self->_refuse_guarded_nothing($command)
      if !$affected && $row_guards;
    if ( @generated && $affected ) {
        my $field = $generated[0]{field};
        $self->_check_generated_key(
            $command,
            $returns
            ? $values{$field}
            : $self->_generated_key( $command, $field ),
            @generated
        );
        delete $values{$field} unless grep { $_ eq $field } @$asked;
    }
    elsif ( $affected && $self->_rechecks_shared_keys ) {
        my @shared =
          grep { ref($_) eq 'HASH' && $_->{outside} && !$_->{optional} }
          @row_guards;
        $self->_check_shared_keys( $command, @shared ) if @shared;
    }
    return Selecto::Write::Result->new(
        operation     => $command->operation,
        affected_rows => $affected,
        values        => \%values
    );
}

# Whether a write can lock and name the rows that it will change
# (_bounded_write_command).
sub _locks_written_rows {
    return $_[0]->name =~ /\A(?:postgresql|sqlite|mysql|mariadb)\z/ ? 1 : 0;
}

# Refuses an update that would leave out a row because it contradicts its parent, for
# a dialect that does not name its rows first. The write reads the same snapshot.
sub _check_parent_choices {
    my ( $self, $command ) = @_;
    my @params;
    my ( $from, $where ) = $self->_matched_rows_sql( $command, \@params );
    my @fits = map { $self->_compile_parent_choice( $command, $_, \@params ) }
      grep { ref($_) eq 'HASH' && $_->{parents} } _row_guards($command);
    my $sql =
        "SELECT 1 FROM $from WHERE ($where) AND NOT ("
      . join( ' AND ', @fits )
      . ') LIMIT 1';
    my ($contradicts) = $self->_check_row( 'parent check', $sql, \@params );
    _guarded_cardinality($command) if $contradicts;
    return;
}

# The table and the condition of the rows that an update may change, without the guards
# of its references.
sub _matched_rows_sql {
    my ( $self, $command, $params ) = @_;
    my $where = $self->_compile_write_predicate(
        Selecto::QueryEnforcement::combine(
            $command->predicate,
            $command->scope_predicate,
            defined( $command->query_enforcement )
            ? $command->query_enforcement->predicate
            : undef,
        ),
        $params
    );
    return (
        $self->_relation_sql(
            undef, Selecto::Identifier::checked( $command->relation )
        ),
        $where
    );
}

# A guarded write of no row was refused by its guards, unless it is an update that finds
# no row to change.
sub _refuse_guarded_nothing {
    my ( $self, $command ) = @_;
    if ( $command->operation eq 'update' ) {
        my @params;
        my ( $from, $where ) = $self->_matched_rows_sql( $command, \@params );
        my ($found) = $self->_check_row(
            'reference check',
"SELECT CASE WHEN EXISTS (SELECT 1 FROM $from WHERE $where) THEN 1 ELSE 0 END",
            \@params
        );
        return unless $found;
    }
    _guarded_cardinality( $command, 0 );
}

# Whether an update assigns a field that the check of its rows reads of a parent in
# the same table.
sub _changes_parents {
    my ( $command, @guards ) = @_;
    return 0 unless $command->operation eq 'update';
    my $assigned = $command->assignments;
    return scalar grep { exists $assigned->{$_} }
      map {
        $_->{key},
          ( map { $_->{tenant_field} } @{ $_->{tenants} } ),
          ( map { $_->{right} } @{ $_->{conditions} } )
      }
      grep { $_->{relation} eq $command->relation }
      map  { @{ $_->{parents} } }
      grep { ref($_) eq 'HASH' && $_->{parents} } @guards;
}

# Refuses such an update when one of the rows, as it is stored now, does not fit.
sub _check_written_parents {
    my ( $self, $command, $identities, @guards ) = @_;
    my $primary = $command->metadata->{__selecto_primary_key};
    my @keys    = ref($primary) eq 'ARRAY' ? @$primary : ($primary);
    Selecto::Error->throw(
        'query_rule_not_evaluable',
        'an update of the parents of its own rows cannot assign their key',
        { relation => $command->relation }
    ) if grep { exists $command->assignments->{$_} } @keys;
    my @params;
    my $where = $self->_compile_write_predicate(
        _identity_predicate( \@keys, $identities ), \@params );
    my @fits = map {
        my $guard = {
            %$_,
            new_key => 0,
            parents => [
                map {
                    {
                        %$_, conditions => [
                            map {
                                { %$_, from => 'stored' }
                            } @{ $_->{conditions} }
                        ]
                    }
                } @{ $_->{parents} }
            ]
        };
        $self->_compile_parent_choice( $command, $guard, \@params )
    } @guards;
    my ($fitting) = $self->_check_row(
        'parent check',
        'SELECT COUNT(*) FROM '
          . $self->_relation_sql( undef,
            Selecto::Identifier::checked( $command->relation ) )
          . " WHERE ($where) AND "
          . join( ' AND ', @fits ),
        \@params
    );
    _guarded_cardinality($command) unless $fitting == @$identities;
    return;
}

# Locks the rows that a write with such a check finds, in a statement of its own.
# A PostgreSQL statement that waits for a row goes on with the other tables as they
# were before it waited, and the check would not see what the holder of the row
# changed in them. The write is a new statement and sees it.
sub _lock_checked_rows {
    my ( $self, @commands ) = @_;
    return unless $self->name eq 'postgresql';
    my @found =
      grep { defined } map { _checked_row_predicate( $self, $_ ) } @commands;
    return unless @found;
    my @params;
    my $where = $self->_compile_write_predicate(
        @found == 1 ? $found[0] : Selecto::Expression->any(@found), \@params );
    $self->_check_row(
        'row lock',
        'SELECT COUNT(*) FROM (SELECT 1 FROM '
          . $self->_relation_sql( undef,
            Selecto::Identifier::checked( $commands[0]->relation ) )
          . " WHERE $where FOR NO KEY UPDATE) AS selecto_locked",
        \@params
    );
    return;
}

# The stored rows that an update changes or an upsert finds; undef for an insert.
sub _checked_row_predicate {
    my ( $self, $command ) = @_;
    return Selecto::QueryEnforcement::combine(
        $command->predicate,
        $command->scope_predicate,
        defined( $command->query_enforcement )
        ? $command->query_enforcement->predicate
        : undef,
    ) if $command->operation eq 'update';
    return unless $command->operation eq 'upsert';
    my $values = $self->_insert_candidate( $command->assignments );
    my @target = @{ $command->metadata->{conflict_target} // [] };
    return if !@target || grep { !defined $values->{$_} } @target;
    return Selecto::Expression->all(
        map { Selecto::Expression->eq( $_, $values->{$_} ) } @target );
}

# The first row of a query that a write runs in its transaction.
sub _check_row {
    my ( $self, $what, $sql, $params ) = @_;
    my @row;
    my $ok = eval {
        my $sth = $self->dbh->prepare( $self->_statement_sql($sql) )
          or die _dbi_error( $self->dbh, "$what preparation failed" );
        defined( $self->_execute_statement( $sth, $params ) )
          or die _dbi_error( $sth, "$what failed" );
        @row = $sth->fetchrow_array;
        die _dbi_error( $sth, "$what fetch failed" ) if $sth->err;
        $sth->finish;
        1;
    };
    die $self->normalize_error($@) unless $ok;
    return @row;
}

# Whether an update can return the truth of its scope on the row it stored.
sub _checks_written_rows {
    my ($self) = @_;
    return $self->name =~ /\A(?:postgresql|sqlite)\z/
      && $self->write_capabilities->{returning} ? 1 : 0;
}

# A guarded insert's full guard (its predicate, scope and query
# enforcement: an insert has no pre-image, items 24, 65), when it has one and
# the typed storage admission runs for it.
sub _insert_post_image_predicate {
    my ($command) = @_;
    return undef unless $command->operation eq 'insert';
    return undef
      unless defined( $command->metadata->{__selecto_insert_types}
          // _declared_admission_types($command) );
    return Selecto::QueryEnforcement::combine(
        $command->predicate,
        $command->scope_predicate,
        defined( $command->query_enforcement )
        ? $command->query_enforcement->predicate
        : undef,
    );
}

# Append a private truth marker after the public RETURNING values. The
# backend evaluates it on the same stored tuple as the mutation, including
# coercion, rounding, defaults and BEFORE-row transformations.
sub _with_scope_returning {
    my ( $self, $compiled, $predicate ) = @_;
    my @params    = @{ $compiled->{params} };
    my $condition = $self->_compile_write_predicate( $predicate, \@params );
    return {
        %$compiled,
        params          => \@params,
        scope_returning => 1,
        sql             => $compiled->{sql}
          . ( @{ $compiled->{returning} // [] } ? ', ' : ' RETURNING ' )
          . "CASE WHEN ($condition) THEN 1 ELSE 0 END"
    };
}

# Appends whether the row fits the parents that its fields choose. It follows the
# scope of the row, which such an update always has (_returns_parent_choice).
sub _with_choice_returning {
    my ( $self, $command, $compiled, @guards ) = @_;
    my @params = @{ $compiled->{params} };
    my $fits   = join ' AND ',
      map { $self->_compile_parent_choice( $command, $_, \@params ) } @guards;
    return {
        %$compiled,
        params => \@params,
        sql    => "$compiled->{sql}, CASE WHEN $fits THEN 1 ELSE 0 END",
    };
}

# Whether the statement can return for each row that it fits. In SQLite RETURNING runs
# while the update does, so there the rows are named and counted first.
sub _returns_parent_choice {
    my ( $self, $command ) = @_;
    return
         $self->name eq 'postgresql'
      && $self->_checks_written_rows
      && _post_image_predicate($command) ? 1 : 0;
}

sub _post_image_predicate {
    my ($command) = @_;
    return undef
      unless $command->operation eq 'update'
      && exists $command->metadata->{__selecto_primary_key};
    my $predicate = $command->metadata->{__selecto_post_image_scope};
    return blessed($predicate)
      && $predicate->isa('Selecto::Expression') ? $predicate : undef;
}

# Only the non-RETURNING fallback must name stored rows by an immutable,
# enforced unique key. Host-installed triggers, rules and concurrent DDL
# are outside the governed-write boundary.
sub _admit_post_image_target {
    my ( $self, $command ) = @_;
    my $table = Selecto::Identifier::checked( $command->relation );
    Selecto::Error->throw(
        'write_capability_missing',
'adapter cannot verify that an update keeps its rows in their trusted scope',
        { relation => $table }
    ) unless $self->name =~ /\A(?:sqlite|mysql|mariadb)\z/;
    my $primary = $command->metadata->{__selecto_primary_key};
    my @keys    = map { Selecto::Identifier::checked($_) }
      ref($primary) eq 'ARRAY' ? @$primary : ($primary);
    my %key = map { ( lc($_) => 1 ) } @keys;
    Selecto::Error->throw(
        'query_rule_not_evaluable',
        'a governed update under a bound scope cannot assign its key',
        { relation => $table }
    ) if grep { $key{ lc $_ } } keys %{ $command->assignments };
    Selecto::Error->throw(
        'query_rule_not_evaluable',
        'a governed update under a bound scope requires an enforced unique key',
        { relation => $table }
    ) unless $self->_enforced_unique_key( $table, \@keys );
}

# True when @$keys contain every column of an enforced unique index (or
# primary key) whose columns are whole and NOT NULL, read from the catalog
# in the write's transaction.
sub _enforced_unique_key {
    my ( $self, $table, $keys ) = @_;

    # MySQL and MariaDB share the stored-row re-check's rule.
    return $self->_unique_key_columns( $table, $keys )
      if $self->can('_unique_key_columns');
    my %want = map { ( lc($_) => 1 ) } @$keys;
    my $dbh  = $self->dbh;
    my @indexes;
    my $ok = eval {
        if ( $self->name eq 'sqlite' ) {
            my %info = map { ( lc( $_->{name} ) => $_ ) } @{
                $dbh->selectall_arrayref(
                    'PRAGMA table_info('
                      . $self->quote_identifier($table) . ')',
                    { Slice => {} }
                )
            };
            my @pk =
              sort { $a->{pk} <=> $b->{pk} } grep { $_->{pk} } values %info;

            # An INTEGER PRIMARY KEY is the rowid: unique and never NULL.
            push @indexes, [ [ $pk[0]{name}, 1 ] ]
              if @pk == 1 && uc( $pk[0]{type} // '' ) eq 'INTEGER';
            for my $index (
                @{
                    $dbh->selectall_arrayref(
                        'PRAGMA index_list('
                          . $self->quote_identifier($table) . ')',
                        { Slice => {} }
                    )
                }
              )
            {
                next unless $index->{unique} && !$index->{partial};
                my $columns = $dbh->selectall_arrayref(
                    'PRAGMA index_info('
                      . $self->quote_identifier( $index->{name} ) . ')',
                    { Slice => {} }
                );

                # SQLite lets a non-INTEGER PRIMARY KEY column hold NULL
                # unless declared NOT NULL. A NULL key is never named by the
                # re-read (IN never matches it; a NULL locked key fails the
                # count), and the index keeps every other value unique.
                my $primary = ( $index->{origin} // '' ) eq 'pk';
                push @indexes, [
                    map {
                        [
                            $_->{name},
                            defined( $_->{name} )
                              && ( $primary || $info{ lc $_->{name} }{notnull} )
                            ? 1
                            : 0
                        ]
                    } @$columns
                ];
            }
        }
        1;
    };
    die $self->normalize_error($@) unless $ok;
    for my $index (@indexes) {
        next unless @$index;
        return 1
          unless
          grep { !defined( $_->[0] ) || !$want{ lc $_->[0] } || !$_->[1] }
          @$index;
    }
    return 0;
}

# Every locked row the update could have changed must still satisfy the
# trusted predicate, re-read in the write's transaction under the same
# (host-exact) comparison; otherwise the write fails and rolls back. Rows the
# update left unchanged satisfied it before and still do.
sub _verify_post_image {
    my ( $self, $command, $predicate, $identities, $affected ) = @_;
    return unless ref($identities) eq 'ARRAY' && @$identities;
    my $primary = $command->metadata->{__selecto_primary_key};
    my @keys    = map { Selecto::Identifier::checked($_) }
      ref($primary) eq 'ARRAY' ? @$primary : ($primary);
    my $locked =
      @keys == 1
      ? Selecto::Expression->in( $keys[0], [ map { $_->[0] } @$identities ] )
      : Selecto::Expression->any(
        map {
            my $identity = $_;
            Selecto::Expression->all(
                map { Selecto::Expression->eq( $keys[$_], $identity->[$_] ) }
                  0 .. $#keys )
        } @$identities
      );
    my @params;
    my $relation = Selecto::Identifier::checked( $command->relation );
    my $table    = $self->_sql_name($relation);
    my $sql =
        "SELECT COUNT(*), COALESCE(SUM(CASE WHEN ("
      . $self->_compile_write_predicate( $predicate, \@params )
      . ") THEN 1 ELSE 0 END), 0) FROM $table WHERE "
      . $self->_compile_write_predicate( $locked, \@params );
    my @row;
    my $ok = eval {
        @row = $self->dbh->selectrow_array( $self->_statement_sql($sql),
            undef, @params );
        1;
    };
    die $self->normalize_error($@) unless $ok;
    Selecto::Error->throw(
        'query_rule_violation',
        'updated row no longer satisfies its trusted scope',
        { truth_value => 'false_or_unknown' }
      )
      unless defined( $row[0] )
      && defined( $row[1] )
      && $row[0] == @$identities
      && $row[1] == $row[0]
      && ( !defined($affected) || $affected <= @$identities );
    return 1;
}

sub _bounded_write_command {
    my ( $self, $command, %options ) = @_;
    return $command
      unless $command->operation eq 'update' || $command->operation eq 'delete';
    my $metadata = $command->metadata;

    # Only the engine supplies this key before sealing the exact command in its
    # authorization. Explicit *_unsafe calls remain a trusted adapter escape.
    return $command unless exists $metadata->{__selecto_primary_key};
    my $primary = $metadata->{__selecto_primary_key};
    my @keys    = map { Selecto::Identifier::checked($_) }
      ref($primary) eq 'ARRAY' ? @$primary : ($primary);
    Selecto::Error->throw( 'invalid_write',
        'bounded write requires primary-key fields' )
      unless @keys;
    my $bounds    = $self->_validate_write_cardinality($command);
    my $limit     = $bounds->{maximum};
    my $predicate = Selecto::QueryEnforcement::combine(
        $command->predicate,
        $command->scope_predicate,
        defined( $command->query_enforcement )
        ? $command->query_enforcement->predicate
        : undef,
    );
    my @identity_bounds = map { _write_identity_bound( $predicate, $_ ) } @keys;

    # The conjunction must bound every component. Multiply component bounds
    # conservatively; an equality on just one part is never a row identity.
    my $identity_bound = 1;
    for my $bound (@identity_bounds) {
        if ( !defined $bound ) { $identity_bound = undef; last }
        $identity_bound *= $bound;
        if ( $identity_bound > $limit ) { $identity_bound = undef; last }
    }

    # A predicate selecting at most N distinct primary keys already bounds
    # mutation work without a second query or a check/use interval.
    my $name     = $self->name;
    my $lockable = $self->_locks_written_rows;
    if ( defined($identity_bound) && $identity_bound <= $limit ) {
        return $command unless $options{force} || $options{by_key};

        # An adapter that cannot lock and re-read the rows keeps an identity-
        # bounded update only when it assigns no column its trusted scope
        # reads (the post-image then cannot leave the scope by assignment).
        if ( !$lockable && !$options{by_key} ) {
            my %scoped =
              map { ( $_ => 1 ) }
              Selecto::Expression->field_references(
                _post_image_predicate($command) );
            Selecto::Error->throw( 'write_capability_missing',
'adapter cannot verify that an update keeps its rows in their trusted scope'
            ) if grep { $scoped{$_} } keys %{ $command->assignments };
            return $command;
        }
    }
    Selecto::Error->throw( 'write_capability_missing',
        'adapter cannot safely bound a broad write' )
      unless $lockable || $options{by_key} && defined $identity_bound;
    my @params;
    my $where = $self->_compile_write_predicate( $predicate, \@params );

    # The relation as the write's own statement names it (PostgreSQL:
    # schema-qualified, so the probe resolves and types exactly as the DML).
    my $table = $self->_relation_sql( undef,
        Selecto::Identifier::checked( $command->relation ) );
    my $columns     = join( ', ', map { $self->_sql_name($_) } @keys );
    my $probe_limit = $limit + 1;

    # PostgreSQL locks and then names the rows by (tableoid, ctid): exact
    # whatever the key's type or the session's settings (a float or
    # timestamp key rebound as text could miss its row), and stable while
    # the row lock is held.
    my $by_row = !$options{by_key} && $self->_write_uses_physical_ids;
    my $selected =
      $by_row
      ? 'CAST(tableoid AS pg_catalog.text), CAST(ctid AS pg_catalog.text)'
      : $columns;
    my $sql =
"SELECT $selected FROM $table WHERE $where ORDER BY $columns LIMIT $probe_limit";

    # InnoDB locking reads hold the selected keys until the write commits.
    $sql .= ' FOR UPDATE' if $name =~ /\A(?:postgresql|mysql|mariadb)\z/;

    # Recover a timed-out PostgreSQL statement before restoring session
    # settings. The outer write transaction still owns all selected row locks.
    my $savepoint =
      $name eq 'postgresql' ? _savepoint_name('selecto_bounded_probe') : undef;
    if ($savepoint) {
        eval { $self->_savepoint_command( create => $savepoint ); 1 }
          or die $self->_transaction_control_error($@);
    }
    my ( $budget, $sth, @identities, $error );
    my $ok = eval {
        $budget = $self->begin_query_budget( timeout_ms => 5000 )
          if $lockable;
        $sth = $self->dbh->prepare( $self->_statement_sql($sql) );
        die _dbi_error( $self->dbh, 'bounded write preparation failed' )
          unless $sth;
        defined( $self->_execute_statement( $sth, \@params ) )
          or die _dbi_error( $sth, 'bounded write selection failed' );
        while ( my @row = $sth->fetchrow_array ) {
            $budget->check if $budget;
            push @identities, [@row];
            last if @identities > $limit;
        }
        die _dbi_error( $sth, 'bounded write fetch failed' )
          if eval { $sth->err };
        1;
    };
    $error = $self->normalize_error($@) unless $ok;
    eval { $sth->finish } if $sth;
    my $restored = eval {
        $self->_savepoint_command( rollback => $savepoint )
          if !$ok && $savepoint;
        $budget->close                                     if $budget;
        $self->_savepoint_command( release => $savepoint ) if $savepoint;
        1;
    };
    if ( !$restored ) {
        eval { $budget->close } if $budget;
        $self->dbh->{private_selecto_query_budget_poisoned} = 1;
        die $error unless $ok;
        Selecto::Error->throw( 'query_budget_restore_failed',
            'bounded write could not restore its execution scope' );
    }
    die $error unless $ok;
    $self->_check_write_cardinality( $command, scalar(@identities), $bounds );

    # Keep every original scope and precondition, then constrain DML to the
    # exact locked keys. New matching rows can never join this mutation.
    my %by_oid;
    push @{ $by_oid{ $_->[0] } }, $_->[1] for $by_row ? @identities : ();
    my $keys = @identities && $by_row
      ? Selecto::Expression->any(
        map {
            Selecto::Expression->all(
                Selecto::Expression->eq( 'tableoid', $_ ),
                Selecto::Expression->in( 'ctid', $by_oid{$_} )
            )
        } sort keys %by_oid
      )
      : _identity_predicate( \@keys, \@identities );
    my $bounded = $command->with_scope_predicate(
        Selecto::QueryEnforcement::combine( $command->scope_predicate, $keys )
    );
    return wantarray ? ( $bounded, \@identities ) : $bounded;
}

# Holds for the rows with these keys, and for none without any.
sub _identity_predicate {
    my ( $keys, $identities ) = @_;
    my @keys = @$keys;
    return Selecto::Expression->all(
        Selecto::Expression->is_null( $keys[0] ),
        Selecto::Expression->not_null( $keys[0] )
    ) unless @$identities;
    return Selecto::Expression->in( $keys[0], [ map { $_->[0] } @$identities ] )
      if @keys == 1;
    return Selecto::Expression->any(
        map {
            my $identity = $_;
            Selecto::Expression->all(
                map { Selecto::Expression->eq( $keys[$_], $identity->[$_] ) }
                  0 .. $#keys )
        } @$identities
    );
}

sub _write_identity_bound {
    my ( $expression, $key ) = @_;
    return undef
      unless blessed($expression) && $expression->isa('Selecto::Expression');
    my $kind = $expression->kind;
    my $args = $expression->arguments;
    if (   ( $kind eq 'eq' || $kind eq 'in' )
        && blessed( $args->[0] )
        && $args->[0]->kind eq 'field'
        && $args->[0]->arguments->[0] eq $key )
    {
        if ( $kind eq 'eq' ) {
            return 1
              if blessed( $args->[1] )
              && $args->[1]->kind eq 'literal'
              && defined( $args->[1]->arguments->[0] )
              && !ref( $args->[1]->arguments->[0] );
        }
        elsif ( ref( $args->[1] ) eq 'ARRAY'
            && !grep { !defined($_) || ref($_) } @{ $args->[1] } )
        {
            my %ids = map { ( "$_" => 1 ) } @{ $args->[1] };
            return scalar keys %ids;
        }
    }
    if ( $kind eq 'and' ) {
        my @bounds = grep { defined }
          map { _write_identity_bound( $_, $key ) } @{ $args->[0] };
        return ( sort { $a <=> $b } @bounds )[0] if @bounds;
    }
    return undef;
}

# A write that gives a stored row a tenant may have found no row for that reason, and one
# whose key may be that of another tenant's row in a second table for this one.
sub _unexpected_rows {
    my ($command) = @_;
    my $message = 'write affected an unexpected number of rows';
    $message .=
        '; a row of another tenant may have this key in another table: '
      . 'if each tenant numbers its own rows, name the tenant columns of the two tables as source_scope_key and target_scope_key on the association'
      if grep { ref($_) eq 'HASH' && ( $_->{outside} || $_->{may_be_absent} ) }
      @{ $command->foreign_key_guards };
    return $message
      unless $command->metadata->{__selecto_stored_tenants};
    return
      "$message; one possible reason is that the row belongs to another tenant:"
      . ' a write never moves a row, the host does that with its own SQL, or with a domain that does not declare the tenant';
}

sub _guarded_cardinality {
    my ( $command, $affected ) = @_;
    Selecto::Error->throw(
        'cardinality_mismatch',
        _unexpected_rows($command),
        {
            expected => $command->expected_count // 'at least 1',
        }
    );
}

sub _transaction {
    my ( $self, $operation ) = @_;
    $self->_assert_connection_usable;
    $self->_execution_db_context;
    my $mode = $self->transaction_mode;
    Selecto::Error->throw( 'invalid_adapter',
        'transaction_mode must be managed or external' )
      unless defined($mode) && ( $mode eq 'managed' || $mode eq 'external' );
    my $handler = $self->transaction_handler;
    if ( defined $handler ) {
        Selecto::Error->throw( 'invalid_adapter',
            'transaction_handler must be a code reference' )
          unless ref($handler) eq 'CODE';
        Selecto::Error->throw( 'invalid_adapter',
            'transaction_handler requires managed transaction mode' )
          if $mode eq 'external';
    }
    if ( $mode eq 'external' ) {
        my $auto_commit = eval { $self->{dbh}{AutoCommit} };
        Selecto::Error->throw( 'invalid_adapter',
            'external transaction mode requires AutoCommit to be disabled',
        ) unless defined($auto_commit) && !$auto_commit;
        return $self->_external_transaction($operation);
    }
    return $self->_handler_transaction( $handler, $operation )
      if defined $handler;
    return $self->_managed_transaction($operation);
}

# Managed mode without a handler: a savepoint inside a transaction that is
# already open, otherwise the write's own transaction. A dialect that can
# begin its own and learn whether one was open in the same exchange
# overrides this (Selecto::PostgreSQL).
sub _managed_transaction {
    my ( $self, $operation ) = @_;
    return $self->_savepoint_transaction($operation)
      if $self->_transaction_open;
    return $self->_own_transaction($operation);
}

# External mode: the host owns the transaction, but a write refused after its
# DML ran (a post-image violation, a cardinality
# mismatch) must not leave that DML for the host to commit. The write runs in
# its own savepoint and rolls back to it on failure; the host's earlier work
# and its transaction are kept, and nothing is ever committed. (DuckDB has no
# savepoints and overrides this.)
sub _external_transaction {
    my ( $self, $operation ) = @_;
    return $self->_savepoint_transaction($operation);
}

# Managed mode on an idle handle: the write's own transaction. $begun says
# the dialect has already begun it.
sub _own_transaction {
    my ( $self, $operation, $begun ) = @_;

    # A transaction that never began is not rolled back: the handle may be
    # inside work this adapter cannot see.
    $begun
      or eval { $self->_begin_transaction; 1 }
      or die $self->_transaction_control_error($@);
    my ( $value, $error, $committing );
    my $ok;
    $self->{_selecto_commit_refused} = 0;

    # (A host's alarm can die between these steps: the outer eval still ends the
    # transaction, and its error stands.)
    my $whole = eval {

        # The write unit this transaction owns (see _savepoint_transaction).
        $ok = eval { $value = $operation->(); 1 };
        if ($ok) {
            $committing = 1;
            $ok         = eval { $self->_commit_transaction; 1 };
            $error      = $self->_commit_failure($@) unless $ok;
        }
        else {
            $error = $@;
        }
        1;
    };
    unless ($whole) {
        my $interruption = $@;
        $ok = 0;
        $error //=
            $committing
          ? $self->_commit_failure($interruption)
          : $interruption;
    }
    if ( !$ok ) {
        die $error
          if $committing
          && eval { $error->code eq 'transaction_outcome_unknown' };
        if ( eval { $self->_rollback_transaction($error); 1 } ) {
            Selecto::Telemetry->write_terminal('rolled_back')
              if $Selecto::Telemetry::ACTIVE;
            die $error;
        }
        die $self->_undo_failed($error);
    }
    Selecto::Telemetry->write_terminal('committed')
      if $Selecto::Telemetry::ACTIVE;
    return $value;
}

# A COMMIT failed. If the database refused it, that error is the answer, as at a
# statement; a Selecto::Error that a commit hook raises stands too. Anything else
# leaves open whether the write was saved, and nothing more is sent on the
# connection. The driver's error is read before anything else runs on the handle.
sub _commit_failure {
    my ( $self, $cause ) = @_;
    return $cause if blessed($cause) && $cause->isa('Selecto::Error');
    my $error = $self->_transaction_control_error($cause);
    my $typed = blessed($error) && $error->isa('Selecto::Error');
    return $error
      if $typed
      && ( $self->{_selecto_commit_refused} =
        $self->_commit_refused( $error, $cause ) );
    my $state = $typed ? $error->details->{sqlstate} : undef;
    my $dbh   = $self->{dbh};
    Selecto::Adapter::_quarantine_handle($dbh);
    $self->_forbid_reconnect;
    eval { local $dbh->{PrintError} = 0; $dbh->disconnect };
    return Selecto::Error->new(
        code    => 'transaction_outcome_unknown',
        message =>
'The connection was lost while the write was being saved. It may have been saved.',
        details => {
            transaction_state => 'unknown',
            connection_closed =>
              ( eval { $dbh->{Active} } ? JSON::PP::false : JSON::PP::true ),
            defined($state) ? ( sqlstate => $state ) : ()
        },
        cause => $cause
    );
}

# Dialect hook: whether this error ($cause as the driver raised it) is the
# database's answer that it did not commit. When in doubt it is not.
sub _commit_refused {
    my ( $self, $error ) = @_;
    return $error->code ne 'query_error'
      || ( $error->details->{sqlstate} // '' ) =~ /\A(?:23|40(?!003))/ ? 1 : 0;
}

# What failed first stands, and a host's exception passes through as it came. That
# it could not be undone is added to it: never dropped, and never in its place.
sub _undo_failed {
    my ( $self, $error ) = @_;
    return $error unless blessed($error) && $error->isa('Selecto::Error');
    my $dbh = $self->{dbh};
    return Selecto::Error->new(
        code    => $error->code,
        message => $error->message,
        details => {
            %{ $error->details },
            transaction_state => 'unknown',
            connection_closed =>
              ( eval { $dbh->{Active} } ? JSON::PP::false : JSON::PP::true )
        }
    );
}

# Managed mode inside the host's open transaction: the write commits or
# rolls back with the host, and a failure undoes only its savepoint.
sub _savepoint_transaction {
    my ( $self, $operation ) = @_;
    my $name = _savepoint_name('selecto_write');
    eval { $self->_savepoint_command( create => $name ); 1 }
      or die $self->_transaction_control_error($@);

    # Inside a transaction the host owns (or an outer unit's), the host's
    # COMMIT, not Selecto's, ends it.
    my ( $value, $error );
    my $ok = eval { $value = $operation->(); 1 };
    if ($ok) {
        $ok    = eval { $self->_savepoint_command( release => $name ); 1 };
        $error = $self->_transaction_control_error($@) unless $ok;
    }
    else {
        $error = $@;
    }
    if ( !$ok ) {
        if ( $self->_undo_savepoint( $name, $error ) ) {
            Selecto::Telemetry->write_terminal('rolled_back')
              if $Selecto::Telemetry::ACTIVE;
            die $error;
        }
        die $self->_undo_failed($error);
    }
    Selecto::QueryBudget->wrote( $self->{dbh} )
      if $INC{'Selecto/QueryBudget.pm'};
    return $value;
}

# A write reported failed must not be there for the host to commit. Its savepoint
# is rolled back, with retries; if that cannot be done the connection is closed,
# which ends the host's transaction, rather than left holding the write. A deadlock
# victim's transaction has already gone, savepoint and all (see the dialect hook).
# Returns whether the write is undone.
sub _undo_savepoint {
    my ( $self, $name, $cause ) = @_;

 # (Rolled back to, the write is undone: a savepoint left behind holds nothing.)
    return 1 if $self->_savepoint_gone($cause);
    for my $attempt ( 1 .. 5 ) {
        if ( eval { $self->_savepoint_command( rollback => $name ); 1 } ) {
            eval { $self->_savepoint_command( release => $name ) };
            return 1;
        }
        sleep(0.01);
    }
    my $dbh = $self->{dbh};
    Selecto::Adapter::_quarantine_handle($dbh);
    $self->_forbid_reconnect;
    eval { local $dbh->{PrintError} = 0; $dbh->disconnect };
    return 0;
}

# Dialect hook: a connection Selecto closes stays closed. A driver that reconnected
# would run the host's next statement in a new session, and report it as fine.
sub _forbid_reconnect { return; }

# Dialect hook: whether this failure has already ended the transaction.
sub _savepoint_gone { return 0; }

# The host's transaction API runs the write; it must call the work once,
# inside a transaction. A write can be refused after its statement (an
# expected count, a post-image check), and on an autocommit handle its DML
# would already be committed, so work the handler runs outside a
# transaction is refused before any DML.
sub _handler_transaction {
    my ( $self, $handler, $operation ) = @_;
    my ( $ran,  $value,   $failure )   = (0);
    my $handled = eval {
        Selecto::DieScope::host(
            $handler,
            Selecto::DieScope::library_callback(
                sub {
                    $ran = 1;
                    my $ok = eval {
                        Selecto::Error->throw(
                            'transaction_unavailable',
'transaction_handler ran the write outside a transaction',
                            { reason => 'autocommit' }
                        ) unless $self->_transaction_open;

                 # The write's own savepoint inside the handler's transaction: a
                 # write refused after its statement undoes itself even when the
                 # handler (or the host around it) goes on to commit.
                        $value = $self->_handler_unit($operation);
                        1;
                    };
                    $failure = $@ unless $ok;
                    die $failure  unless $ok;
                    return $value;
                }
            )
        );
        1;
    };
    my $handler_error = $@;
    die $handler_error unless $handled;
    Selecto::Error->throw( 'invalid_adapter',
        'transaction handler did not run the write' )
      unless $ran;

    # A handler that swallowed the write's failure (and perhaps committed)
    # never turns it into a success: the original error is raised again.
    die $failure if defined $failure;
    return $value;
}

sub _handler_unit {
    my ( $self, $operation ) = @_;
    return $self->_savepoint_transaction($operation);
}

# A savepoint name no other savepoint shares, so a cleanup can only ever
# roll back to (or release) its own savepoint, never one an earlier or outer
# operation, or the host, created. A process serial keeps names distinct
# within the process; a random nonce (mixed with the pid, so forked children
# differ) keeps a host savepoint from colliding with it: on MySQL and
# MariaDB a SAVEPOINT reusing a name replaces the older one, and the
# write's RELEASE would then delete the host's savepoint. The old
# <prefix>_<pid>_<n> shape is never produced. Short enough for SQL Server's
# 32 characters: selecto_write_<hex serial>_<8 hex>.
my $SAVEPOINT_SERIAL = 0;

sub _savepoint_name {
    my ($prefix) = @_;
    my $nonce =
      ( int( rand(4294967296) ) ^ ( ( $$ * 2654435761 ) % 4294967296 ) )
      % 4294967296;
    return sprintf( '%s_%x_%08x', $prefix, ++$SAVEPOINT_SERIAL, $nonce );
}

# Whether the handle is inside a transaction the host opened: AutoCommit is
# off (after begin_work, or on an AutoCommit => 0 handle), or the dialect
# can see one on the server.
sub _transaction_open {
    my ($self) = @_;
    my $auto_commit = eval { $self->{dbh}{AutoCommit} };
    return 1 if defined($auto_commit) && !$auto_commit;
    return $self->_server_transaction_open ? 1 : 0;
}

# Dialect hook: true when the server reports an open transaction although
# AutoCommit is on (a raw BEGIN). Undef (unknown) keeps begin/commit.
sub _server_transaction_open { return undef; }

sub _begin_transaction {
    my ($self)          = @_;
    my $dbh             = $self->{dbh};
    my $was_auto_commit = eval { $dbh->{AutoCommit} };
    return if eval {
        $dbh->begin_work
          or die _dbi_error( $dbh, 'database transaction could not begin' );
        1;
    };

    # A signal or DBI callback can fail after begin_work changed the handle.
    # Capture the refusal before rollback clears the driver's SQLSTATE. Only
    # the transition from autocommit proves that this admission owns its state;
    # a pre-existing host transaction is never ended here.
    my $error = $self->_transaction_control_error($@);
    if ( $was_auto_commit
        && eval { !$dbh->{AutoCommit} || $dbh->{BegunWork} } )
    {
        die $error if eval { $self->_rollback_transaction($error); 1 };
        die $self->_undo_failed($error);
    }
    die $error;
}

sub _commit_transaction {
    my ($self) = @_;
    $self->{dbh}->commit
      or
      die _dbi_error( $self->{dbh}, 'database transaction could not commit' );
    return;
}

sub _rollback_transaction {
    my ($self) = @_;

    # A COMMIT that failed (a deferred constraint) has already ended the
    # transaction and turned AutoCommit back on: nothing is left to roll back.
    my $dbh = $self->{dbh};
    return if eval { $dbh->{AutoCommit} } && !eval { $dbh->{BegunWork} };
    return if eval {
        local $dbh->{PrintError} = 0;
        local $dbh->{RaiseError} = 1;
        $dbh->rollback;
        1;
    };

 # DBI turns AutoCommit back on after any rollback of begin_work, failed or not,
 # and that can commit: a connection in this state is not used again.
    Selecto::Adapter::_quarantine_handle($dbh);
    eval { local $dbh->{PrintError} = 0; $dbh->disconnect };
    Selecto::Error->throw(
        'transaction_state_unsafe',
        'the write could not be rolled back: the connection was closed',
        { state => 'unknown', reason => 'session_not_restored' }
    );
}

# Dialect hook: the statement that creates (create), releases (release;
# undef when the dialect has none) or rolls back to (rollback) a savepoint.
sub _savepoint_sql {
    my ( $self, $action, $name ) = @_;
    return {
        create   => "SAVEPOINT $name",
        release  => "RELEASE SAVEPOINT $name",
        rollback => "ROLLBACK TO SAVEPOINT $name",
    }->{$action};
}

sub _savepoint_command {
    my ( $self, $action, $name ) = @_;
    my $sql = $self->_savepoint_sql( $action, $name );
    return unless defined $sql;
    defined( $self->{dbh}->do($sql) )
      or die _dbi_error( $self->{dbh}, "database savepoint $action failed" );
    return;
}

# Begin, commit and savepoint failures become Selecto errors.
sub _transaction_control_error {
    my ( $self, $error ) = @_;
    return $error if blessed($error) && $error->isa('Selecto::Error');
    return $self->normalize_error($error);
}

sub _dbi_error {
    my ( $handle, $fallback ) = @_;
    my $message = eval { $handle->errstr };
    return defined($message) && length("$message") ? "$message" : $fallback;
}

sub _compile_dialect_expression {
    my ( $self, $domain, $expression, $params ) = @_;
    Selecto::Error->throw( 'unsupported_feature',
        'text search is not supported by this SQL dialect' )
      if $expression->kind eq 'text_search' || $expression->kind eq 'text_rank';
    Selecto::Error->throw( 'invalid_query',
        'expression is not supported by this SQL dialect' );
}

# The configuration a text search names, one of PostgreSQL's own. A dialect
# without stemming has only the simple one.
my %TEXT_SEARCH_CONFIGURATIONS = map { $_ => 1 } qw(
  simple english danish dutch finnish french german hungarian italian
  norwegian portuguese romanian russian spanish swedish turkish
);

sub _text_search_configuration {
    my ( $options, $simple_only ) = @_;
    my $configuration = lc( $options->{configuration} // 'simple' );
    Selecto::Error->throw( 'invalid_query',
        'text search configuration is not available' )
      unless $TEXT_SEARCH_CONFIGURATIONS{$configuration};
    Selecto::Error->throw( 'unsupported_feature',
        "$simple_only text search requires the simple configuration" )
      if $simple_only && $configuration ne 'simple';
    return $configuration;
}

# A dialect that can name its current date compares a shortcut's period with
# it, so the session (or query) time zone decides when a day begins. Others
# bind the bounds of the read's sampled or trusted date.
sub _current_date_shortcuts { return 0 }

# Only dialects with session-aware instant bounds opt in. Keep this separate
# from CURRENT_DATE support. Normal reads already carry an effective zone.
sub _on_session_bounds { return 0 }

sub _compile_on {
    my ( $self, $domain, $expression, $params ) = @_;
    my ( $operand, $value, $fallback_timezone ) = @{ $expression->arguments };
    Selecto::Error->throw( 'invalid_query', 'on requires a temporal field' )
      unless blessed($operand) && $operand->kind eq 'field';
    my $path = $operand->arguments->[0];
    my $type = $domain->resolve($path)->{type} // '';
    Selecto::Error->throw( 'invalid_query', 'on requires a temporal field' )
      unless $type =~
      /\A(?:date|datetime|naive_datetime|utc_datetime|epoch_datetime)\z/;
    require Selecto::DateShortcut;
    my $period = Selecto::DateShortcut->period($value);
    Selecto::Error->throw( 'invalid_query',
        'on hour/minute precision requires a datetime field' )
      if $type eq 'date' && $period->{precision} =~ /\A(?:hour|minute)\z/;
    return $self->_compile_period_range( $domain, $operand, $period,
        $fallback_timezone, $params );
}

sub _compile_period_range {
    my ( $self, $domain, $operand, $period, $fallback_timezone, $params ) = @_;
    my $path = $operand->arguments->[0];
    my $type = $domain->resolve($path)->{type};

    # A computed instant is compared as itself.
    my $derived = !$self->_bound_instant( $domain, $operand )
      && $self->_holds_instant( $domain, $operand );
    $type = 'utc_datetime' if $derived;
    my $cast_type = $type eq 'date' ? 'date' : 'datetime';

    # A period over a date or a naive time is the same in every zone.
    my $instant = $type eq 'utc_datetime' || $type eq 'epoch_datetime';
    my $timezone =
        $instant
      ? $self->_read_timezone // $fallback_timezone
      : undef;
    my $session_bounds =
      $instant && !defined($timezone) && $self->_on_session_bounds;
    my $ranges;

    if ( $instant && !$session_bounds ) {
        $ranges = Selecto::DateShortcut->period_instant_ranges( $period,
            $timezone // 'UTC' );
        if ( $type eq 'utc_datetime' ) {
            my $naive = ( $domain->field_storage($path) // '' ) eq 'naive_utc';
            $cast_type = $naive ? 'datetime' : 'utc_datetime';
            $ranges    = [
                map {
                    [
                        map {
                            my $text = DateTime->from_epoch( epoch => $_ )
                              ->strftime('%Y-%m-%d %H:%M:%S');
                            $text .= '+00:00'
                              if !$naive && $self->_current_date_shortcuts;
                            $text;
                        } @$_
                    ]
                } @$ranges
            ];
        }
    }
    else {
        $ranges = [
            [
                map {
                        $type eq 'date'
                      ? $_->ymd
                      : $_->strftime('%Y-%m-%d %H:%M:%S')
                } @{$period}{qw(start next)}
            ]
        ];
    }
    local $self->{_selecto_on_raw}        = 1;
    local $self->{_selecto_period_bounds} = 1;
    my $stored = !$derived && $type eq 'utc_datetime';
    my @sql;
    for my $range (@$ranges) {
        my @parts;
        if ($stored) {
            my $text = $self->_stored_period_sql(
                $self->_compile_expression( $domain, $operand, [] ),
                $range, $params );
            if ( defined $text ) {
                push @sql, $text;
                next;
            }
        }
        for my $index ( 0, 1 ) {

            # Compile each occurrence separately: computed operands may bind
            # parameters on dialects with anonymous placeholders.
            my $column =
                $derived
              ? $self->_compile_instant_sql( $domain, $operand, $params )
              : $self->_compile_expression( $domain, $operand, $params );
            push @$params, $range->[$index];
            my $bound = $self->placeholder( scalar @$params );
            if ($session_bounds) {
                $bound = $self->_on_session_bound_sql( $bound, $type,
                    $domain->field_storage($path) );
            }
            elsif ( $type ne 'epoch_datetime' ) {
                $bound = 'CAST('
                  . $bound . ' AS '
                  . $self->_value_type_sql($cast_type) . ')';
            }
            push @parts,
              '(' . $column . ( $index ? ' < ' : ' >= ' ) . $bound . ')';
        }
        push @sql, '(' . join( ' AND ', @parts ) . ')';
    }
    return '(' . join( ' OR ', @sql ) . ')';
}

# Whether a stored utc_datetime column is in a period, for a dialect that cannot
# compare the column with the bounds as it is.
sub _stored_period_sql { return }

sub _compile_date_shortcut {
    my ( $self, $domain, $expression, $params ) = @_;
    my ( $operand, $shortcut ) = @{ $expression->arguments };
    require Selecto::DateShortcut;
    Selecto::Error->throw( 'invalid_query',
        'date shortcut requires a date or time field' )
      if $operand->kind =~ /\A(?:min|max)\z/;
    if (   $self->_instant_operand( $domain, $operand )
        || $operand->kind eq 'field'
        && !$self->_bound_instant( $domain, $operand )
        && !$self->_source_column( $operand->arguments->[0] )
        && $self->_holds_instant( $domain, $operand ) )
    {
        $self->_validate_instant_timezone( $self->_read_timezone );
        $operand = $operand->arguments->[0]
          if $operand->kind eq 'epoch_datetime';
        my $plan = Selecto::DateShortcut->plan( $shortcut, $self->_as_of_date );
        if ( $plan->{kind} eq 'range' ) {
            my $period = Selecto::DateShortcut->period( $plan->{start} );
            $period->{next} =
              Selecto::DateShortcut->period( $plan->{end} )->{start};
            return $self->_compile_period_range( $domain, $operand, $period,
                undef, $params );
        }
    }
    unless ( $self->_current_date_shortcuts ) {
        require POSIX;
        return $self->_compile_expression(
            $domain,
            Selecto::DateShortcut->expression(
                $operand,
                $shortcut,
                defined( $self->{_selecto_as_of} )
                ? $self->_as_of_date
                : $self->_read_today
            ),
            $params
        );
    }
    if ( blessed($operand) && $operand->kind eq 'field' ) {
        my $type = $domain->resolve( $operand->arguments->[0] )->{type} // '';
        Selecto::Error->throw( 'invalid_query',
            'date shortcut requires a date or time field' )
          unless $type =~ /(?:date|time)/i;
        $operand = Selecto::Expression->epoch_datetime($operand)
          if $type eq 'epoch_datetime';
    }
    my $terms = Selecto::DateShortcut->terms($shortcut);
    if ( $terms->{kind} eq 'recurring_month_day' ) {
        my $value =
          $self->_compile_expression( $domain,
            Selecto::Expression->datetime_format( $operand, 'month_day' ),
            $params );
        my ( $start, $end ) = map {
            $self->_month_day_sql(
                $self->_date_shortcut_bound_sql( $_, $params ) )
        } $terms->{start}, $terms->{end};
        return "($value >= $start) AND ($value <= $end)";
    }
    my $value = $self->_compile_expression( $domain, $operand, $params );
    my ( $start, $end ) =
      map { $self->_date_shortcut_bound_sql( $_, $params ) } $terms->{start},
      $terms->{end};
    return "($value >= $start) AND ($value < $end)";
}

# [anchor, months, days] from Selecto::DateShortcut, as a SQL date.
sub _date_shortcut_bound_sql {
    my ( $self,   $term,   $params ) = @_;
    my ( $anchor, $months, $days )   = @$term;
    Selecto::Error->throw( 'invalid_query', 'date shortcut bound is invalid' )
      unless $anchor =~ /\A(?:today|week|month|quarter|year)\z/
      && "$months"   =~ /\A-?\d+\z/
      && "$days"     =~ /\A-?\d+\z/;
    my $today = $self->_read_date_sql($params);
    my $sql =
        $anchor eq 'today'
      ? $today
      : "CAST(DATE_TRUNC('$anchor', $today) AS DATE)";
    $sql = 'CAST('
      . $sql . ' + '
      . $self->_months_interval_sql($months)
      . ' AS DATE)'
      if $months;
    return $days ? "($sql + $days)" : $sql;
}

# A utc_datetime column declared storage naive_utc holds UTC wall time without
# a zone. Dialects with zone-aware timestamps turn it into an instant here;
# the others store every timestamp naive and leave it unchanged.
sub _compile_naive_utc_instant_sql {
    my ( $self, $sql ) = @_;
    return $sql;
}

sub _compile_timezone_sql {
    my ($self) = @_;
    Selecto::Error->throw( 'unsupported_feature',
        'adapter does not support explicit query timezones',
    );
}

# Only an adapter that proves the native conflict branch may compile an empty
# update mask as DO NOTHING.
sub _admits_empty_upsert_mask { return 0 }

sub _compile_upsert_clause {
    my ( $self, $conflict, $updates ) = @_;
    my $target = ' ON CONFLICT ('
      . join( ', ',
        map { $self->_sql_name( Selecto::Identifier::checked($_) ) }
          @$conflict ) . ')';
    return $target . ' DO NOTHING' unless @$updates;
    my $sql = $target . ' DO UPDATE SET ' . join(
        ', ',
        map {
            my $field = Selecto::Identifier::checked($_);
            $self->_sql_name($field) . ' = EXCLUDED.' . $self->_sql_name($field)
        } @$updates
    );
    my @where = $self->_upsert_conditions($conflict);
    return @where ? "$sql WHERE " . join( ' AND ', @where ) : $sql;
}

# What the stored row of a conflict has to meet for the upsert to change it.
sub _upsert_conditions {
    my ( $self, $conflict ) = @_;
    my @where = @{ delete $self->{_selecto_stored_tenants} // [] };
    if ( my $owners = $self->{_selecto_graph_upsert_owners} ) {
        my $table = $self->_sql_name(
            Selecto::Identifier::checked( $owners->{relation} ) );
        push @where, map {
            my $field = $self->_sql_name( Selecto::Identifier::checked($_) );
            "$table.$field = EXCLUDED.$field"
        } @{ $owners->{fields} };
    }
    my $guard = delete $self->{_selecto_conflict_guard};
    push @where, $guard if defined $guard;
    return @where;
}

sub _compile_pagination {
    my ( $self, $limit, $offset, $ordered ) = @_;
    my $sql = '';
    $sql .= ' LIMIT ' . int($limit)   if defined $limit;
    $sql .= ' OFFSET ' . int($offset) if defined $offset;
    return $sql;
}

sub _compile_row_lock {
    Selecto::Error->throw( 'unsupported_feature',
        'adapter does not support row locks' );
}

sub _rollup_sort_fix_enabled { return 1; }

sub _logical_affected_rows { return $_[2]; }

sub _column_types { return (); }

sub _decode { return $_[1]; }

1;

__END__

=head1 NAME

Selecto::SQL - shared implementation for SQL database adapters

=head1 SYNOPSIS

  # Every bundled SQL adapter accepts these attributes:
  my $adapter = Selecto->adapter(postgresql => (
      dbh              => $dbh,         # a connected DBI handle you own
      transaction_mode => 'managed',    # or 'external'
      # transaction_handler => sub { my ($work) = @_; ... },   # optional
  ));

  # Subclassing for a new database:
  package MyApp::Selecto::FutureDB;
  use Mojo::Base 'Selecto::SQL';
  sub name        { 'futuredb' }
  sub dialect     { __PACKAGE__ }
  sub placeholder { '?' }

=head1 DESCRIPTION

C<Selecto::SQL> inherits L<Selecto::Adapter> and implements query
compilation (joins, computed fields, CTEs, set operations, windows, related
collections), eager and streaming execution, portable writes, write graphs
and transactions. The bundled adapters (L<Selecto::PostgreSQL>,
L<Selecto::SQLite>, L<Selecto::MySQL>, L<Selecto::MariaDB>,
L<Selecto::DuckDB>) subclass it and override only what
differs in their dialect.

Identifiers are validated and quoted separately from values; every value is
a bound parameter.

=head1 ADAPTER EXTENSION CONTRACT

Adapter contract version 1 supports external C<Selecto::SQL> subclasses using
its compiler and transaction override methods. Override methods receive validated
intent or compiler-generated fragments; they are not a caller SQL API. The core
retains governance, authorization and DBI handle ownership.

C<values_decimal_type($values)> returns an exact C<DECIMAL(38, scale)> cast type
for a column of exact decimal text, refusing precision overflow. It can be used
as a C<_values_cast_types> callback without reaching into core-private functions.

The supported template overrides include C<_values_cast_types>,
C<_compile_pagination>, C<_compile_expression>, C<_escape_like>,
C<_compile_write>, C<_compile_mutation_default>, C<_logical_affected_rows>,
C<_column_types>, C<_decode>, C<_compile_related_collection_sql>,
C<_related_collection_text_sql>, C<_hand_built_refusal>,
C<_server_transaction_open>, C<_savepoint_sql>, and C<_savepoint_transaction>.
An override may delegate to the same superclass template implementation.
Other compiler/transaction services are public helpers:
C<compile_assignment_value>, C<compile_foreign_key_guards>,
C<append_returning>, C<related_collection_value_sql>, C<rollback_transaction>
and C<undo_failed>. They preserve the corresponding shared compiler behavior;
adapters must not call its private helper functions.

C<native_query_budget_supported> may return a defined boolean for native deadline
support. C<configure_query_budget($milliseconds, $budget)> returns true when
it installs the strategy. The budget exposes C<install_restore($callback)>
and C<install_rearm($callback)>; install restoration before changing native
state. The host retains the connection and the budget owns only its deadline
state. The default returns false and leaves bundled backends unchanged.

=head1 ATTRIBUTES

=head2 dbh

The host-supplied DBI handle. Selecto never connects or reconnects it. If cleanup
cannot establish safe state, Selecto quarantines the handle before attempting
disconnect; subsequent SDK database operations refuse even if disconnect fails.
The raw accessor remains available for deliberate host cleanup.

=head2 transaction_mode

Every write, batch and graph is atomic, and Selecto never commits or rolls
back work it did not start. C<transaction_mode> chooses how:

C<managed> (default). On an idle handle (C<AutoCommit> on) the write runs in
its own transaction: C<begin_work>, then C<commit>, or C<rollback> on
failure (PostgreSQL sends a single write's C<BEGIN>, C<COMMIT> and C<ROLLBACK>
as text instead; see L<Selecto::PostgreSQL>). On a handle that is already inside a transaction (C<AutoCommit>
off after C<begin_work>, an C<< AutoCommit => 0 >> handle, or a transaction
the server reports although C<AutoCommit> is on) the write runs inside a
savepoint instead: C<SAVEPOINT selecto_write_E<lt>serialE<gt>_E<lt>nonceE<gt>> ...
C<RELEASE SAVEPOINT>, and C<ROLLBACK TO SAVEPOINT> then C<RELEASE> on
failure. Each savepoint name carries a process serial and a random nonce,
so no other savepoint (not one of the host's either) shares it, and a
cleanup can only roll back to or release its own. The write then
commits or rolls back with the host's transaction, a failed write undoes
only itself, and on PostgreSQL the host's transaction stays usable. The
host still commits; a managed write never commits an C<< AutoCommit => 0 >>
handle.

  $dbh->begin_work;
  $engine->execute_write($command);   # SAVEPOINT ... RELEASE, no commit
  $dbh->rollback;                     # the write is undone with the rest

Per adapter:

=over 4

=item * PostgreSQL, SQLite, MySQL and MariaDB use C<SAVEPOINT>. PostgreSQL
also detects a raw C<BEGIN> through libpq's transaction status (C<pg_ping> on
stock DBD::Pg; a single write reads it from its own C<BEGIN> instead, see
L<Selecto::PostgreSQL/WHAT THE HOST MUST PROVIDE>) and MySQL/MariaDB through
C<@@in_transaction>; DBD::SQLite turns C<AutoCommit> off itself.

=item * SQL Server uses C<SAVE TRANSACTION> and C<ROLLBACK TRANSACTION>
(it has no release) and detects a transaction with C<@@TRANCOUNT>. On an
C<< AutoCommit => 0 >> handle with nothing pending yet, the write's own
statements open the transaction, which is left for the host to commit and
rolled back on failure.

=item * DuckDB has no savepoints, so a managed write on a handle with
C<AutoCommit> off fails with C<invalid_adapter> before running anything;
use C<external> mode there. A transaction opened with raw C<BEGIN> makes the
adapter's own C<BEGIN> fail, and nothing is rolled back.

=back

A transaction that fails to begin is never rolled back. Begin, commit and
savepoint failures are reported as L<Selecto::Error>s (normally
C<query_error>); the write's own failure is reported unchanged. A C<COMMIT> that
the database refuses fails the write with the error that the same fault gives at
a statement. A C<COMMIT> without an answer fails with
C<transaction_outcome_unknown>: the write may have been saved, so read it back
before you send it again. Selecto closes that connection. If a
savepoint cannot be rolled back (for example after a dropped connection)
the original error is still raised and the host must roll back.

C<external>: for hosts that already own a unit-of-work transaction. The
handle must have C<AutoCommit> disabled (otherwise C<invalid_adapter>) and
the adapter never begins, commits or rolls back the transaction. Each write
runs inside its own savepoint (as a managed write inside a host transaction
does), so a write refused after its statements ran (for example a post-image
violation) undoes only itself and a host that commits afterwards never
persists it. DuckDB, which has no savepoints, runs the write directly and
refuses (C<transaction_unavailable>, before any DML) a write that could be
refused after its statement ran; see L<Selecto::DuckDB>. The
host must still commit on success and should roll back on an exception it
cannot handle. Use this mode, or C<managed> inside the host's transaction,
with L<Selecto::Query/for_share> to keep an eligibility read valid until the
write commits.

An unknown mode fails with C<invalid_adapter> when a write runs.

=head2 transaction_handler

  my $adapter = Selecto->adapter(postgresql => (
      dbh => $dbh,
      transaction_handler => sub {
          my ($work) = @_;
          return $schema->txn_do($work);   # for example DBIx::Class
      },
  ));

C<managed> mode only. A code reference that replaces the adapter's own
transaction control: it is called with a code reference that runs the
write, must call it exactly once inside a transaction it controls, and
should return its value and let its exceptions propagate. A handler that
never calls the work fails with C<invalid_adapter>, as do a handler that is
not a code reference and a handler combined with C<external> mode.
The transaction must be open on the adapter's own connection when the work
starts (C<AutoCommit> off, or a transaction the server reports): a write can
be refused after its statement (an expected count, a post-image check), so
work run in autocommit is refused with C<transaction_unavailable> (details
C<< {reason => 'autocommit'} >>) before any statement. Inside the handler's
transaction the write runs in its own savepoint (DuckDB, which has none,
runs it directly), so a refused write undoes itself even if the handler
commits, and a failure the handler swallows is raised again after it
returns. On SQLite, writes
governed by stored-stage data rules additionally require the handler's
transaction (C<required_data_rule_pending> otherwise). The handler may
be called again for the write inside its own transaction, so it should run
nested work directly.

=head1 METHODS

C<compile>, C<execute_query>, C<stream_query>, C<preview_write>,
C<execute_write>, C<execute_batch> and C<execute_graph> implement the
L<Selecto::Adapter> contract. C<quote_identifier> always quotes, in double
quotes by default; generated SQL quotes every name the same way unless the
dialect writes plain names bare, as the bundled PostgreSQL, DuckDB and SQLite
adapters do. C<feature_inventory> and C<write_capabilities> describe the SQL
family; subclasses narrow them through C<supports> and
C<write_capabilities>.

=head2 execute_write_unsafe, execute_batch_unsafe, execute_graph_unsafe

Execute without an engine authorization, skipping all domain governance.
They exist for trusted internal tooling and adapter tests; application code
should always write through L<Selecto::Engine>.

=head1 WRITING A SUBCLASS

A subclass must provide C<name>, C<dialect> and C<placeholder($index)>
(returning the SQL text for the 1-based parameter C<$index>, such as C<?> or
C<$1>), and should override C<supports> to declare its features and
C<write_capabilities> when it adds C<returning> or C<write_graph>. Dialects
that differ in quoting override C<quote_identifier>, which generated SQL then
uses for every name.

Result decoding, upsert syntax, pagination and dialect-only expressions are
customized through methods whose names begin with an underscore (for example
C<_decode>, C<_column_types>, C<_compile_upsert_clause>,
C<_compile_pagination>). Transaction control uses C<_begin_transaction>,
C<_commit_transaction>, C<_commit_refused>, C<_rollback_transaction>, C<_savepoint_sql>,
C<_server_transaction_open> and C<_savepoint_transaction>. Those hooks are
not yet a stable interface; study the bundled adapters and expect changes
between releases.

Register the class with L<Selecto::Adapter::Registry> under a lowercase
name.

=head1 SEE ALSO

L<Selecto>, L<Selecto::Adapter>, L<Selecto::Adapter::Registry>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
