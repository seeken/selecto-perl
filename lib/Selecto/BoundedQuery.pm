package Selecto::BoundedQuery;

use 5.034;
use strict;
use warnings;
use Scalar::Util              qw(blessed refaddr reftype);
use Time::HiRes               qw(clock_gettime CLOCK_MONOTONIC);
use Mojo::JSON                qw(decode_json);
use Selecto::Error            ();
use Selecto::PathAliases      ();
use Selecto::ReadScope        ();
use Selecto::Telemetry        ();
use Selecto::Expression       ();
use Selecto::Limits           ();
use Selecto::OperationBudget  ();
use Hash::Util::FieldHash     qw(fieldhash);
use Selecto::ConfiguredDomain ();
use Selecto::QueryBinding     ();
use Selecto::XS               ();

fieldhash my %PREPARED_POLICY;

sub _assert_prepared_policy {
    my ( $engine, $prepared ) = @_;
    $engine->_ensure_read_scope;
    my $record = ref($prepared) eq 'HASH' && $PREPARED_POLICY{$prepared};
    if (   $engine->_has_read_tenant_policy
        || $record && $record->{tenant_policy} )
    {
        Selecto::Error->throw(
            'domain_modified_after_configuration',
            'prepared read policy is absent or changed',
            { path => [] }
          )
          unless $record
          && $record->{policy} eq $engine->_read_policy_identity
          && $record->{statement} eq
          Selecto::ConfiguredDomain->prepared_digest($prepared);
    }
    Selecto::QueryBinding->assert_prepared_domain( $engine, $prepared )
      if ref($prepared) eq 'HASH';
    return;
}

# HTTP-neutral finite result consumption. Dialects own transfer guards; a host
# adapter must explicitly implement that capability, bounded streaming and a
# real database deadline. A post-fetch byte check is not a buffering capability.
# Keep admission, result processing and cleanup in the engine transaction's
# session too; compiling a statement alone cannot own those later failures.
sub prepare {
    my ( $class, $engine, @args ) = @_;
    require Selecto::Write::Session;
    return Selecto::Write::Session->attempt( $engine,
        sub { $class->_prepare_operation( $engine, @args ) } );
}

sub _prepare_operation {
    my ( $class, $engine, $query, %args ) = @_;
    my $reader = $engine->assert_tenant_boundary( access => 'read' );
    $engine->assert_domain_identity;
    Selecto::QueryBinding->assert_domain( $engine, $query );
    $query =
      Selecto::PathAliases->request( $engine->domain, $query, $engine->limits );
    my $limits  = _limits( $engine, $args{limits} );
    my $adapter = $engine->adapter;
    require Selecto::DBContext;
    local $adapter->{_selecto_db_context} =
      exists( $args{db_context} )
      ? Selecto::DBContext->validate( $adapter, $args{db_context} )
      : $adapter->{_selecto_db_context};
    local $Selecto::ReadScope::READ = Selecto::ReadScope::frame($adapter);
    local $adapter->{_selecto_read_clock} = $adapter->{_selecto_read_clock}
      // {};
    my $json_budget = $args{collection_json_budget};
    Selecto::Error->throw( 'invalid_query',
        'invalid projected collection budget' )
      if defined($json_budget)
      && ( ref($json_budget) || "$json_budget" !~ /\A[1-9][0-9]{0,8}\z/ );
    local $adapter->{_selecto_collection_json_budget} = $json_budget;
    _capabilities($adapter);
    require Selecto::QueryPolicy;
    $query =
      Selecto::QueryPolicy->apply( $engine->read_domain, $query, $limits );
    Selecto::Error->throw( 'unsupported_feature',
        'quantified subqueries are unavailable for bounded results' )
      if $query->_quantified_sources;
    Selecto::OperationBudget->new( limits => $limits, code => 'invalid_query' )
      ->check_tree(
        $query,
        allowed_classes => [ 'Selecto::Query', 'Selecto::Expression' ],
        label           => 'Bounded query'
      );
    my %top  = map { refaddr($_) => 1 } @{ $query->selections };
    my @scan = ($query);

    while (@scan) {
        my $node = pop @scan;
        next unless ref($node);
        Selecto::Error->throw( 'unsupported_feature',
            'related rows require a separately bounded profile' )
          if blessed($node)
          && $node->isa('Selecto::Expression')
          && $node->kind eq 'related_rows';
        Selecto::Error->throw( 'unsupported_feature',
            'nested collection expressions require a bounded profile' )
          if blessed($node)
          && $node->isa('Selecto::Expression')
          && $node->kind eq 'related_collection'
          && !$top{ refaddr($node) };
        push @scan,
            ref($node) eq 'ARRAY'              ? @$node
          : ( reftype($node) // '' ) eq 'HASH' ? values(%$node)
          :                                      ();
    }

    # UI surfaces use ordinary selections. Advanced query sources can conceal
    # nested materialization and require a separately reviewed bounded profile.
    Selecto::Error->throw( 'unsupported_feature',
        'advanced query sources are unavailable for bounded results' )
      if grep { @{ $query->{$_} // [] } }
      qw(set_operations ctes lateral_joins json_rowsets array_rowsets members);

    # Admission and the bounded projection compile the same read. Pin a copy
    # before either compile so a moving host clock cannot change its meaning.
    require Selecto::AsOf;

    # Compiler admission precedes clock sampling and cloning public arguments.
    my $compiled = $reader->compile($query);
    my $resolved =
        $engine->adapter->can('resolve_read_query')
      ? $engine->adapter->resolve_read_query($query)
      : $query;
    my $same_query = refaddr($resolved) == refaddr($query);
    $query = $resolved;
    my ( @select, @collections );
    for my $expression ( @{ $query->selections } ) {
        if ( $expression->kind eq 'related_collection' ) {
            my ( $path, $fields, $options ) = @{ $expression->arguments };
            $options //= {};
            if ( !defined( $options->{aggregate} ) ) {
                Selecto::Error->throw( 'unsupported_feature',
                    'bounded child collections require a certified dialect' )
                  unless $adapter->name eq 'postgresql'
                  || $adapter->supports('bounded_related_collections');
                Selecto::Error->throw( 'unsupported_feature',
'bounded child collections require scalar or formatted child fields'
                ) if grep { ref($_) && !_formatted_child($_) } @$fields;
                my $association =
                  $engine->domain->resolve_association($path)->{association};
                my @keys = $association->_target_primary_keys;
                Selecto::Error->throw( 'unsupported_feature',
                    'bounded child collections require a primary key' )
                  unless @keys;
                my $cap = $limits->get('max_collection_rows');
                $cap = $options->{limit}
                  if defined( $options->{limit} ) && $options->{limit} < $cap;
                my @orders = @{ $options->{order_by} // [] };

                for my $key (@keys) {
                    push @orders, [ $key, 'asc' ]
                      unless grep { $_->[0] eq $key } @orders;
                }
                my $bounded = Selecto::Expression->related_collection(
                    $path, $fields,
                    %$options,
                    order_by => \@orders,
                    limit    => $cap + 1
                );
                $bounded = $bounded->as( $expression->alias_name )
                  if defined( $expression->alias_name );
                $expression = $bounded;
                push @collections,
                  [
                    scalar(@select),
                    $cap,
                    (
                        $options->{values}
                        ? ( defined($json_budget) ? 1 : 0, 1 )
                        : defined($json_budget) ? (1)
                        :                         ()
                    )
                  ];
            }
        }
        push @select, $expression;
    }
    my $bounded =
      @collections ? $query->_copy( selections => \@select ) : $query;
    my $statement =
      !@collections && $same_query ? $compiled : $reader->compile($bounded);
    my $prepared = {
        statement   => $statement,
        query       => $bounded,
        collections => \@collections,
        limits      => $limits
    };
    Selecto::QueryBinding->mark_origin( $engine, $prepared );
    if ( $engine->_has_read_tenant_policy ) {
        $PREPARED_POLICY{$prepared} = {
            policy        => $engine->_read_policy_identity,
            tenant_policy => 1,
            statement => Selecto::ConfiguredDomain->prepared_digest($prepared)
        };
    }
    return $prepared;
}

# A scalar field descriptor emitted by EngineHandler and a formatted child
# date are still one value per child row. Any other child
# expression could conceal a nested collection outside the per-parent cap.
sub _formatted_child {
    my ($field) = @_;
    my $expression = ref($field) eq 'HASH' ? $field->{expression} : undef;
    return 0
      unless blessed($expression)
      && $expression->isa('Selecto::Expression')
      && ( $expression->kind eq 'field'
        || $expression->kind eq 'datetime_format' );
    return 1 if $expression->kind eq 'field';
    my $operand = $expression->arguments->[0];
    return blessed($operand) && $operand->kind eq 'field' ? 1 : 0;
}

# A prepared bundle whose rows carry one more column holding the single value
# of another prepared bundle's statement (the adapter's scalar_column_statement,
# such as a canned page's total). Both bundles must carry this engine's read
# policy evidence; the combined bundle then carries it too, so explicit read
# tenant policy still admits it at execution.
sub prepare_scalar_column {
    my ( $class, $engine, @args ) = @_;
    require Selecto::Write::Session;
    return Selecto::Write::Session->attempt( $engine,
        sub { $class->_prepare_scalar_column_operation( $engine, @args ) } );
}

sub _prepare_scalar_column_operation {
    my ( $class, $engine, $prepared, $scalar, $alias ) = @_;
    $engine->assert_domain_identity;
    Selecto::Error->throw( 'invalid_query',
        'scalar columns join two prepared bounded queries' )
      unless ref($prepared) eq 'HASH' && ref($scalar) eq 'HASH';
    _assert_prepared_policy( $engine, $_ ) for $prepared, $scalar;
    my $adapter = $engine->adapter;
    Selecto::Error->throw( 'unsupported_feature',
        'configured adapter does not support scalar columns' )
      unless $adapter->can('scalar_column_statement');
    my $combined = {
        %$prepared,
        statement => $adapter->scalar_column_statement(
            $prepared->{statement},
            $scalar->{statement}, $alias
        )
    };
    Selecto::QueryBinding->mark_origin( $engine, $combined );
    $PREPARED_POLICY{$combined} = {
        policy        => $engine->_read_policy_identity,
        tenant_policy => $engine->_has_read_tenant_policy ? 1 : 0,
        statement     => Selecto::ConfiguredDomain->prepared_digest($combined)
    };
    return $combined;
}

sub all {
    my ( $class, $engine, @args ) = @_;
    require Selecto::Write::Session;
    return Selecto::Write::Session->attempt( $engine,
        sub { $class->_all_operation( $engine, @args ) } );
}

sub _all_operation {
    my ( $class, $engine, $query, %args ) = @_;
    require Selecto::DBContext;
    local $engine->adapter->{_selecto_db_context} =
      exists( $args{db_context} )
      ? Selecto::DBContext->validate( $engine->adapter, $args{db_context} )
      : $engine->adapter->{_selecto_db_context};
    local $Selecto::ReadScope::READ =
      Selecto::ReadScope::frame( $engine->adapter );
    local $engine->adapter->{_selecto_read_clock} =
      $engine->adapter->{_selecto_read_clock} // {};
    my $adapter = $engine->adapter;
    my $direct_own_pg =
         ref($adapter) eq 'Selecto::PostgreSQL'
      && !$adapter->_execution_db_context
      && $adapter->can('_sample_read_clock') ==
      \&Selecto::SQL::_sample_read_clock;
    if (  !$direct_own_pg
        && $adapter->can('_bounded_clock_scope_needed')
        && $adapter->_bounded_clock_scope_needed )
    {
        {
            local $adapter->{_selecto_read_clock} = {
                timezone => $query->timezone // $adapter->default_timezone
                  // 'UTC',
                today => '2000-01-01'
            };
            $class->prepare( $engine, $query, %args );
        }
        return $adapter->_guarded_read(
            Selecto::Statement->new(
                sql          => 'SELECT 1',
                params       => [],
                columns      => [],
                adapter_name => $adapter->name
            ),
            sub { $class->_all_operation( $engine, $query, %args ) }
        );
    }
    require Selecto::RowRevision;
    my ( $read, $plan ) = Selecto::RowRevision->prepare_read(
        $engine,
        Selecto::PathAliases->request(
            $engine->domain, $query, $engine->limits
        )
    );
    my $result =
      $class->execute( $engine, $class->prepare( $engine, $read, %args ),
        %args );
    return $engine->_telemetry_transform(
        sub { Selecto::RowRevision->finish_read( $result, $plan ) } );
}

sub execute {
    my ( $class, $engine, @args ) = @_;
    require Selecto::Write::Session;
    return Selecto::Write::Session->attempt( $engine,
        sub { $class->_execute_operation( $engine, @args ) } );
}

sub _execute_operation {
    my ( $class, $engine, $prepared, %args ) = @_;
    require Selecto::DBContext;
    my $adapter_context =
      exists( $args{db_context} )
      ? delete( $args{db_context} )
      : $engine->adapter->{_selecto_db_context};
    $adapter_context =
      Selecto::DBContext->validate( $engine->adapter, $adapter_context );
    my $tenant = $engine->{scope}{tenant}
      // ( $engine->{tenant_context} // {} )->{tenant_id};
    Selecto::DBContext->bind_tenant( $engine->adapter, $adapter_context,
        $tenant );
    local $engine->adapter->{_selecto_db_context} = $adapter_context;
    local $engine->adapter->{_selecto_db_tenant}  = $tenant;
    my $active = Selecto::Telemetry->current_span;
    $active->db_context_role( $adapter_context->{role} )
      if $active
      && $active->{record}{role} eq 'operation'
      && $adapter_context
      && defined( $adapter_context->{role} );
    $engine->assert_tenant_boundary( access => 'read' );
    $engine->assert_domain_identity;
    _assert_prepared_policy( $engine, $prepared );
    $engine->_check_read_execution_options( \%args );
    my $statement =
      ref($prepared) eq 'HASH' ? $prepared->{statement} : $prepared;
    my $collections = ref($prepared) eq 'HASH' ? $prepared->{collections} : [];
    my $limits      = _limits( $engine,
        $args{limits}
          // ( ref($prepared) eq 'HASH' ? $prepared->{limits} : undef ) );
    my $max_rows = $args{max_rows}   // $limits->get('max_total_cells');
    my $timeout  = $args{timeout_ms} // 5000;

    for ( $max_rows, $timeout ) {
        Selecto::Error->throw( 'invalid_query',
            'bounded execution limits must be positive integers' )
          unless defined($_) && !ref($_) && "$_" =~ /\A[1-9][0-9]{0,8}\z/;
    }

    # The query's own LIMIT is a firmer row ceiling than the caller's allowance.
    my $query       = ref($prepared) eq 'HASH' ? $prepared->{query} : undef;
    my $query_limit = blessed($query)
      && $query->can('limit_value') ? $query->limit_value : undef;
    $max_rows = 0 + $query_limit
      if defined($query_limit)
      && !ref($query_limit)
      && "$query_limit" =~ /\A[1-9][0-9]{0,8}\z/
      && $query_limit < $max_rows;
    my $adapter = $engine->adapter;
    _capabilities($adapter);
    Selecto::OperationBudget->new( limits => $limits, code => 'invalid_query' )
      ->consume_parameters( $statement->params );
    my @columns = @{ $statement->columns };
    $limits->check_count(
        'max_generated_selections', scalar(@columns),
        'result_limit_exceeded',    'Result columns'
    );
    my $cell_limit = $limits->get('max_result_cell_bytes');
    my $row_cell_limit =
      int( $limits->get('max_response_bytes') / ( @columns || 1 ) );
    $cell_limit = $row_cell_limit if $row_cell_limit < $cell_limit;
    Selecto::Error->throw( 'result_limit_exceeded',
        'Result transfer exceeds its resource limit' )
      unless $cell_limit;
    my $guarded = $adapter->bounded_result_statement(
        $statement,
        max_cell_bytes => $cell_limit,
        max_rows       => $max_rows + 1
    );
    my ( $stream, $deadline, @rows );
    my $budget = $class->result_budget($limits);
    my @canonical =
      exists( $args{canonical_values} )
      && $adapter->supports('canonical_values')
      ? ( canonical_values => $args{canonical_values} ? 1 : 0 )
      : ();
    my $admit = sub {
        my ( $row, $own_deadline ) = @_;
        if ( defined $own_deadline ) {
            Selecto::Error->throw( 'query_budget_exceeded',
                'query time budget exceeded' )
              if clock_gettime(CLOCK_MONOTONIC) >= $own_deadline;
        }
        else {
            $deadline->check( defer_rearm => 1 );
        }
        Selecto::Error->throw( 'result_limit_exceeded',
            'Result exceeds its transfer limit' )
          unless @$row == @columns + 1 && !pop(@$row);
        Selecto::Error->throw( 'result_limit_exceeded',
            'Result row limit exceeded' )
          if @rows >= $max_rows;
        $class->admit_row( $budget, $row, $collections );
        push @rows, $row;
    };

    # A result whose guard keeps it within one fetch batch buffers no more as a
    # plain statement than a cursor would. In autocommit on PostgreSQL, run it
    # in one own READ ONLY transaction (1 RT pipelined on DBD::Pg 3.22.0+, 3 RTs
    # sequentially on stock DBD::Pg), without a savepoint or cursor. Inside a
    # host transaction, run it under a savepoint opened with its timeout.
    my $small = $max_rows + 1 <= DIRECT_ROWS();
    my $direct_own =
         $small
      && $adapter->can('bounded_direct_own_supported')
      && $adapter->bounded_direct_own_supported;
    my $ok = eval {
        my $done = 0;
        if ($direct_own) {
            my $zone_out = $args{_want_zone_out};
            my $want_zone =
              ref($zone_out) eq 'SCALAR' && !defined($$zone_out) ? 1 : 0;
            my $run = sub {
                $engine->_telemetry_dispatch( 'SELECT',
                    sub { $adapter->execute_query( $guarded, @canonical ) } );
            };
            my $outcome = $adapter->_bounded_direct_own_query(
                $guarded,
                timeout_ms => $timeout,
                want_zone  => $want_zone,
                zone_out   => $zone_out,
                dispatch   => $run,
            );
            if ( defined $outcome ) {
                $$zone_out = $outcome->{zone}
                  if $want_zone && defined $outcome->{zone};
                my $own_deadline = $outcome->{deadline};
                my $out_rows     = $outcome->{result}{rows};
                if (
                    !@$collections
                    && ( !defined($own_deadline)
                        || clock_gettime(CLOCK_MONOTONIC) < $own_deadline )
                    && Selecto::XS::available()
                    && Selecto::XS::admit_scalar_rows(
                        $out_rows,
                        scalar(@columns),
                        $max_rows,
                        $limits->get('max_total_cells'),
                        $cell_limit,
                        $limits->get('max_response_nodes'),
                        $limits->get('max_response_depth'),
                        $limits->get('max_response_bytes'),
                    )
                  )
                {
                    @rows = @$out_rows;
                }
                else {
                    $admit->( $_, $own_deadline ) for @$out_rows;
                }
                $done = 1;
            }
        }
        if ( !$done ) {
            my $direct =
                 $small
              && $adapter->can('bounded_direct_supported')
              && $adapter->bounded_direct_supported;
            if ($direct) {
                $deadline = $adapter->begin_query_budget(
                    timeout_ms => $timeout,
                    savepoint  => 1
                );
                $engine->assert_domain_identity;
                _assert_prepared_policy( $engine, $prepared );
                $deadline->check( defer_rearm => 1 );

             # Nothing has been sent since the savepoint: the query's read guard
             # need not ask the server again where it runs.
                my $run = sub {
                    $engine->_telemetry_dispatch( 'SELECT',
                        sub { $adapter->execute_query( $guarded, @canonical ) }
                    );
                };
                my $result =
                    $adapter->can('_under_new_savepoint')
                  ? $adapter->_under_new_savepoint($run)
                  : $run->();
                if (
                       !@$collections
                    && Selecto::XS::available()
                    && Selecto::XS::admit_scalar_rows(
                        $result->{rows},
                        scalar(@columns),
                        $max_rows,
                        $limits->get('max_total_cells'),
                        $cell_limit,
                        $limits->get('max_response_nodes'),
                        $limits->get('max_response_depth'),
                        $limits->get('max_response_bytes'),
                    )
                  )
                {
                    $deadline->check( defer_rearm => 1 );
                    @rows = @{ $result->{rows} };
                }
                else {
                    $admit->($_) for @{ $result->{rows} };
                }
            }
            else {
                $deadline =
                  $adapter->begin_query_budget( timeout_ms => $timeout );
                $engine->assert_domain_identity;
                _assert_prepared_policy( $engine, $prepared );
                $engine->_telemetry_dispatch(
                    'SELECT',
                    sub {
                        $stream = $adapter->stream_query(
                            $guarded,
                            bounded    => 1,
                            fetch_size => fetch_rows($max_rows),
                            @canonical
                        );
                        while ( my $row = $stream->next ) { $admit->($row); }
                    }
                );
            }
        }
        1;
    };
    my $error;
    $error = $@ unless $ok;
    eval { $stream->close   if $stream;   1 } or $error //= $@;
    eval { $deadline->close if $deadline; 1 } or $error //= $@;
    die $error if defined $error;

    # Child values take the same typing as Selecto::Engine::all gives them.
    require Selecto::CollectionValues;
    Selecto::CollectionValues->decode_rows( $statement, \@rows,
        Selecto::CollectionValues->mode( $adapter, @canonical ) );
    return { columns => \@columns, rows => \@rows };
}

# Rows per database round trip: the whole result when it fits (max_rows plus
# the one row that detects excess), otherwise batches of FETCH_ROWS. Every cell
# is already capped by the transfer guard, so a batch is bounded too.
use constant FETCH_ROWS => 100;

sub fetch_rows {
    my ($max_rows) = @_;
    return $max_rows + 1 < FETCH_ROWS ? $max_rows + 1 : FETCH_ROWS;
}

# Rows a guarded result may hold and still run as one plain statement: a page of
# up to 100 rows, the row that detects another page and the row that detects
# excess, about one FETCH_ROWS batch.
use constant DIRECT_ROWS => 102;

sub result_budget {
    my ( $class, $limits ) = @_;
    return {
        limits   => $limits,
        cells    => 0,
        children => 0,
        tree     => Selecto::OperationBudget->new(
            limits => $limits,
            code   => 'result_limit_exceeded'
        )
    };
}

sub admit_row {
    my ( $class, $budget, $row, $collections ) = @_;
    my $limits = $budget->{limits};
    Selecto::Error->throw( 'invalid_result', 'Invalid result row' )
      unless ref($row) eq 'ARRAY';
    $limits->check_count( 'max_total_cells', $budget->{cells} += @$row,
        'result_limit_exceeded', 'Result cells' );

    # Raw JSON must fit before decoding, even for custom host cache entries.
    for my $column ( @{ $collections // [] } ) {
        my ( $index, $cap, $json_guard, $values ) = @$column;
        my $value = $row->[$index];
        if ( defined($value) && !ref($value) ) {
            $limits->check_bytes(
                'max_result_cell_bytes', $value,
                'result_limit_exceeded', 'Result cell'
            );
            my $json =
              utf8::is_utf8($value)
              ? do { require Encode; Encode::encode( 'UTF-8', $value ) }
              : $value;
            $value = eval { decode_json($json) };
            Selecto::Error->throw( 'invalid_result',
                'Invalid child collection' )
              if $@;
        }
        Selecto::Error->throw( 'invalid_result', 'Invalid child collection' )
          unless ref($value) eq 'ARRAY'
          && ( $values || !grep { ref($_) ne 'HASH' } @$value );
        Selecto::Error->throw( 'result_limit_exceeded',
            'Child projection exceeds its preaggregation budget' )
          if $json_guard
          && @$value == 1
          && ref( $value->[0] ) eq 'HASH'
          && exists( $value->[0]{__selecto_nested_byte_overflow} );
        Selecto::Error->throw( 'result_limit_exceeded',
            'Child collection exceeds its resource limit' )
          if @$value > $cap;
        $limits->check_count(
            'max_total_collection_rows', $budget->{children} += @$value,
            'result_limit_exceeded',     'Child collections'
        );
        $row->[$index] = $value;
    }
    $budget->{tree}->check_tree(
        $row,
        label        => 'Result',
        bytes_limit  => 'max_response_bytes',
        scalar_limit => 'max_result_cell_bytes'
    );

    # Count nested cells as well as parent slots. The tree guard has already
    # bounded this traversal and rejected cycles and unsupported references.
    my @nested = grep { ref($_) eq 'ARRAY' || ref($_) eq 'HASH' } @$row;
    while (@nested) {
        my $value  = pop @nested;
        my @values = ref($value) eq 'ARRAY' ? @$value : values %$value;
        $limits->check_count( 'max_total_cells', $budget->{cells} += @values,
            'result_limit_exceeded', 'Result cells' );
        push @nested, grep { ref($_) eq 'ARRAY' || ref($_) eq 'HASH' } @values;
    }
    return $row;
}

sub validate_result {
    my ( $class, $result, $limits, $collections ) = @_;
    Selecto::Error->throw( 'invalid_result', 'Invalid result shape' )
      unless ref($result) eq 'HASH'
      && ref( $result->{columns} ) eq 'ARRAY'
      && ref( $result->{rows} ) eq 'ARRAY';
    $limits->check_count( 'max_generated_selections',
        scalar( @{ $result->{columns} } ),
        'result_limit_exceeded', 'Result columns' );
    my $budget = $class->result_budget($limits);
    $budget->{tree}->check_tree(
        $result->{columns},
        bytes_limit  => 'max_response_bytes',
        scalar_limit => 'max_result_cell_bytes'
    );
    for my $row ( @{ $result->{rows} } ) {
        Selecto::Error->throw( 'invalid_result', 'Invalid result width' )
          unless ref($row) eq 'ARRAY' && @$row == @{ $result->{columns} };
        $class->admit_row( $budget, $row, $collections );
    }
    return $result;
}

sub _limits {
    my ( $engine, $limits ) = @_;
    my $base = $engine->can('limits') ? $engine->limits : Selecto::Limits->new;
    return defined($limits) ? $base->intersect($limits) : $base;
}

sub _capabilities {
    my ($adapter) = @_;
    Selecto::Error->throw( 'unsupported_feature',
        'Adapter cannot provide bounded result execution' )
      unless $adapter->can('bounded_result_statement')
      && $adapter->can('bounded_stream_supported')
      && $adapter->bounded_stream_supported
      && $adapter->can('query_budget_supported')
      && $adapter->query_budget_supported
      && $adapter->can('begin_query_budget');
}

1;

__END__

=head1 NAME

Selecto::BoundedQuery - finite ordinary result execution for untrusted surfaces

=head1 SYNOPSIS

    my $result = Selecto::BoundedQuery->all($engine, $query,
        limits => $trusted_limits, max_rows => 1000, timeout_ms => 5000);

=head1 DESCRIPTION

Intersects host limits with the engine limits, bounds PostgreSQL child
collections before JSON aggregation, and consumes one guarded row at a time.
It fetches C<min(max_rows + 1, 100)> guarded rows per database round trip,
so an ordinary page is a single fetch; each row is admitted as it is handed
out.
The concrete materialization guards require PostgreSQL 12 or newer, or SQLite
3.35 or newer. The adapter must implement C<bounded_result_statement>, bounded streaming and
a database deadline. PostgreSQL and SQLite transfer guards suppress a cell
larger than the trusted byte ceiling before it reaches DBI, and mark the row
for rejection. C<max_rows + 1> detects excess rows; excess children or bytes
raise an error, never a successful truncated result. Advanced query-source
shapes and nested collections on unsupported adapters fail closed.

Rows hold the adapter's default result values; pass
C<< canonical_values => 1 >> to C<all> or C<execute> for canonical values
(see L<Selecto::PostgreSQL/RESULT VALUES>). L<Selecto::CannedPage> does.
Related collection cells are array references of hash references typed as
L<Selecto::CollectionValues> describes; the raw JSON text is measured
against the limits before it is decoded.

The result walker checks cumulative cells, child counts, UTF-8 bytes, nodes,
depth and cycles. This bounds application transfer/materialization; it is not
a general database query-plan memory proof. Transports must additionally
check their final encoded response size. All streams and database deadline
scopes close on success and failure.

C<prepare> returns a trusted statement/query/collection-bound bundle for
cache-aware consumers. C<execute> accepts that bundle or a trusted compiled
scalar-result statement. Never accept compiled SQL or execution options from
request data. C<validate_result> admits cached result structures using the
same trusted result limits; cache authorization namespacing belongs to the
host, independently of this module.

A bundle runs on engines of the domain that prepared it, also over another
connection. An engine of another domain refuses it with C<mixed_query_domains>.

For engines with explicit read tenant policy, execution requires the actual
prepared bundle and private evidence tying its statement, transfer metadata
and configured read policy together. Changed bundles, another tenant context,
or an unbound scalar statement fail before SQL. Approved C<with_limits> copies
retain read authority while still intersecting execution resource limits.
C<prepare_scalar_column($engine, $prepared, $scalar, $alias)> joins two such
bundles through the adapter's C<scalar_column_statement> and carries the same
evidence, after checking both.

=cut
