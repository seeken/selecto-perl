package Selecto::CompileCache;

use 5.034;
use strict;
use warnings;
use Hash::Util::FieldHash qw(fieldhash);
use Scalar::Util          qw(blessed);
use Selecto::Statement    ();
use Selecto::Error        ();

# Adapter-local, process-local pure render plans. No query, domain, engine,
# statement, bind value or authority object is retained in an entry.
fieldhash my %CACHE;
fieldhash my %DOMAINS;
my %QUERY_KEYS = map { $_ => 1 }
  qw(selections predicate groups joined counts grouping_mode grouping_sets orders
  limit_value offset_value ctes lateral_joins values_sources function_laterals
  json_rowsets array_rowsets subqueries members set_operations timezone as_of row_lock
  retarget applied_query_library);
my %ADAPTER_KEYS = map { $_ => 1 }
  qw(dbh compile_cache compile_cache_size canonical_values
  canonical_sql rollup_sort_fix temporary_relations catalog_trust transaction_mode
  transaction_handler query_budget_progress_handler _source_expansions _source_budget
  allowed_roles allowed_settings db_context tenant_binding default_timezone today
  _rollup_sort_fix_enabled _sqlite_version_3_35_0 _sqlite_json_available _sqlite_fts5_available
  _sqlite_rounds_up);

sub render {
    my ( $class, $adapter, $domain, $query ) = @_;
    return
      unless ref($adapter) eq 'Selecto::PostgreSQL'
      || ref($adapter) eq 'Selecto::SQLite';
    return unless $adapter->{_selecto_cache_top};
    return if $adapter->{_selecto_in_write};   # compares tenants in its own way
    return if defined( $adapter->{_selecto_as_of} );
    return
      if $adapter->{canonical_sql}
      ;    # projection fieldhash stays on the normal path

    # An entry is rendered from copies, which lose the marks of a trusted
    # predicate, and its key does not tell one from a filter of the caller.
    return
      if $adapter->_exact_identity_compare
      && ( @{ $adapter->{_selecto_trusted_predicates} // [] }
        || @{ $domain->{_selecto_authored_predicates} // [] } );
    my $enabled = $adapter->{_selecto_compile_cache} // $adapter->compile_cache;
    Selecto::Error->throw( 'invalid_query', 'compile_cache must be 0 or 1' )
      unless defined($enabled) && !ref($enabled) && $enabled =~ /\A[01]\z/;
    return unless $enabled;
    my $size = $adapter->{_selecto_compile_cache_size}
      // $adapter->compile_cache_size;
    Selecto::Error->throw( 'invalid_query',
        'compile_cache_size must be a positive integer' )
      unless defined($size) && !ref($size) && $size =~ /\A[1-9][0-9]*\z/;
    return
      unless ref($domain) eq 'Selecto::Domain'
      && ref($query) eq 'Selecto::Query';
    return
      if defined( $domain->{_read_prefix} )
      ;    # request-selected schema identities stay uncached
    my $engine = $adapter->{_selecto_compile_engine};

    # A tenant on an untenantized root can still scope another relation. Its
    # authority is not represented by a root bind, so keep normal compilation.
    return
         if $engine
      && defined( $engine->{scope}{tenant} )
      && !defined( $domain->tenant_field );
    return
      unless ref( $adapter->{_source_budget} ) eq 'Selecto::OperationBudget'
      && ref( $adapter->{_source_budget}{limits} ) eq 'Selecto::Limits';

    # Only the audited grammar below can enter. Unknown records/expressions,
    # value-dependent SQL, callbacks and advanced features retain the ordinary
    # compiler, including all its validations and dialect hooks.
    for my $k ( keys %$adapter ) {
        return if !$ADAPTER_KEYS{$k} && index( $k, '_selecto_' ) != 0;
    }
    return
         if ref( $adapter->{canonical_values} )
      || ref( $adapter->{canonical_sql} )
      || ref( $adapter->{rollup_sort_fix} )
      || ref( $adapter->{temporary_relations} )
      || ref( $adapter->{catalog_trust} );
    return
      if ref( $domain->{contract} ) eq 'HASH'
      && exists( $domain->{contract}{required_filters} );

    # Domain metadata is immutable through its API. Inspect eligibility once
    # per object, including a private value-independent render fingerprint.
    my $metadata = $DOMAINS{$domain} //= _domain($domain);
    return unless $metadata->{eligible};
    return unless _flat_query($query);
    my ( @values, @shape );
    return
      unless _shape( $domain->{required_predicate}, \@values, \@shape, 0, 1 );
    return unless _shape( $query->{predicate}, \@values, \@shape, 0, 1 );
    for my $part (qw(selections groups joined orders)) {
        my @items = @{ $query->{$part} // [] };
        push @shape, $part, scalar @items;
        for my $item (@items) {
            my $expression = $part eq 'orders' ? $item->[0] : $item;
            return unless _shape( $expression, \@values, \@shape, 0, 0 );
            push @shape, _scalar( $item->[1] ) if $part eq 'orders';
        }
    }
    return unless @{ $query->{selections} };
    push @shape, map { _scalar($_) } @{$query}{qw(limit_value offset_value)};
    my $key = join(
        '|',
        $metadata->{identity},
        $metadata->{render_fingerprint},
        ref($adapter),
        $adapter->dialect,
        $adapter->{_selecto_read_clock}{timezone} // '',
        $adapter->{_selecto_driver_values} ? 1 : 0,

        # A read without a tenant is refused where one with a tenant is not.
        $adapter->_unbounded_read ? 1 : 0,
        join(
            ',',
            sort @{
                $adapter->{_selecto_caller_capabilities}
                  // $domain->caller_capabilities // []
            }
        ),
        $Selecto::VERSION // 'unloaded',
        $adapter->contract_version,
        (
            map { my $value = $adapter->{$_}; _scalar($value) }
              qw(canonical_values canonical_sql rollup_sort_fix temporary_relations catalog_trust)
        ),
        @shape
    );

    # _compile_single and its physical-source proof each expand flat intent
    # on main. Retain their live owner/QueryBinding checks on a render hit.
    $adapter->_expand_query( $domain, $query );
    my $cache = $CACHE{$adapter};
    if ( !$cache || $cache->{pid} != $$ ) {
        $cache = $CACHE{$adapter} = { pid => $$, entries => {}, clock => 0 };
    }
    my $entry = $cache->{entries}{$key};
    if ( !$entry ) {

        # Only a miss builds the marker tree. The hot walk above collects
        # values and structural identity together, without serialization.
        my @render_values;
        my $required =
          _predicate( $domain->{required_predicate}, \@render_values );
        my $predicate = _predicate( $query->{predicate}, \@render_values );
        return unless @render_values == @values;
        my $render_query = bless { %$query, predicate => $predicate },
          'Selecto::Query';
        my $render_domain =
          $domain->_with_metadata( required_predicate => $required );

    # Render with opaque slot markers, never request data. The allowed grammar's
    # literal and IN leaves are emitted unchanged into params, so the
    # resulting parameter vector must consist exclusively of those markers.
        my $statement;
        my @relations;
        my $clock_probe = {};
        {
            local $adapter->{_selecto_relation_sink} = {};
            my $source_counts = { %{ $adapter->{_source_budget}{counts} } };
            local $adapter->{_source_budget} = Selecto::OperationBudget->new(
                limits => $adapter->{_source_budget}->limits,
                code   => 'invalid_query'
            );
            $adapter->{_source_budget}{counts} = $source_counts;

            # Speculation never charges the real request budget. An unexpected
            # bind or refusal returns to the complete compiler below.
            local $adapter->{_selecto_clock_probe} = $clock_probe;
            $statement = eval {
                $adapter->_compile_single( $render_domain, $render_query );
            };
            if ( !$statement ) {
                my $error = $@;

                # An exception of the host, as from its signal handler, is not
                # a refusal to render.
                die $error unless ( blessed($error) // '' ) eq 'Selecto::Error';
                return;
            }
            @relations = sort keys %{ $adapter->{_selecto_relation_sink} };
        }
        $entry = {
            sql              => $statement->sql,
            columns          => $statement->columns,
            slots            => $statement->params,
            relations        => \@relations,
            association_work => $metadata->{association_work},
            clock_used       => $clock_probe->{used} ? 1 : 0,

            # Values that the adapter brings into the form of a stored instant.
            instants => $clock_probe->{instants} // {}
        };
        my $identity_slots = 1;
        my $slot_i         = 0;
        for my $slot ( @{ $entry->{slots} } ) {

            # An unanticipated dialect/domain bind means this render was not
            # pure under the audited grammar. Never infer a slot by equality
            # with a request value; keep the complete normal compiler path.
            return
                 unless defined($slot)
              && !ref($slot)
              && $slot =~ /\A\0selecto bind:([0-9]+)\0\z/
              && $1 < @values;
            $slot           = 0 + $1;
            $identity_slots = 0 if $slot != $slot_i++;
        }
        $identity_slots = 0
          if $slot_i != scalar(@values) || %{ $entry->{instants} };
        $entry->{identity_slots} = $identity_slots;
        $cache->{entries}{$key} = $entry;
    }

    # The physical-source proof is pure, but its limits and cumulative counters
    # are request-owned. Replay its exact admission under the current budget.
    my $budget = $adapter->{_source_budget};
    my $count  = $entry->{association_work};
    $budget->consume_count( 'max_expression_nodes', 1,
        label => 'source proof work' );
    $budget->limits->check_count( 'max_expression_depth', 0, 'invalid_query',
        'source proof depth' );
    $adapter->_expand_query( $domain, $query );
    $budget->consume_count( 'max_expression_nodes', $count,
        label => 'association proof work' )
      if $count > 0;

    # Preserve main's order: physical-source admission precedes the implicit
    # Expression admission of the live combined required/query predicate.
    Selecto::QueryEnforcement::combine( $domain->required_predicate,
        $query->predicate )
      if defined( $domain->required_predicate ) && defined( $query->predicate );

    # A hit does not run the compiler, so it repeats whether rendering this
    # entry read the clock. (The clock itself is never kept.)
    $adapter->_note_read_clock if $entry->{clock_used};
    $entry->{used} = ++$cache->{clock};
    while ( keys( %{ $cache->{entries} } ) > $size ) {
        my ($oldest) =
          sort { $cache->{entries}{$a}{used} <=> $cache->{entries}{$b}{used} }
          keys %{ $cache->{entries} };
        delete $cache->{entries}{$oldest};
    }

    # Relation evidence is accumulated for every returned statement, including
    # hits; it must never turn a hand-built statement into generated evidence.
    # Only ordinary physical associations can enter this cache.
    $adapter->{_selecto_relation_sink}{$_} = 1 for @{ $entry->{relations} };
    my $out_params =
      $entry->{identity_slots}
      ? \@values
      : %{ $entry->{instants} } ? [
        map {
            my $instant = $entry->{instants}{$_};
            $instant
              ? $adapter->_stored_instant( $instant, $values[$_] )
              : $values[$_]
        } @{ $entry->{slots} }
      ]
      : [ @values[ @{ $entry->{slots} } ] ];
    return Selecto::Statement->new(
        sql          => $entry->{sql},
        columns      => $entry->{columns},
        params       => $out_params,
        adapter_name => $adapter->name
    );
}

# Length-delimited scalars distinguish undef, empty strings, Unicode and
# embedded delimiters. Bind values never enter the structural key.
sub _scalar {
    my ($value) = @_;
    return defined($value) ? length($value) . ':' . $value : '-';
}

sub _domain {
    my ($domain) = @_;
    my $contract = $domain->{contract};
    my $source   = ref($contract) eq 'HASH' ? $contract->{source} : undef;
    if ( ref($source) eq 'HASH' ) {
        return {}
          if grep { ref($_) eq 'HASH' && exists( $_->{computed} ) }
          values %{ $source->{columns} // {} };
    }

    # Canonical nested graphs resolve lazily. Keep those advanced graphs on
    # the compiler; the cached grammar covers direct physical associations.
    for my $relation ( values %{ $domain->{canonical_schemas} // {} } ) {
        return {} if keys %{ $relation->{associations} // {} };
        return {} if exists( $relation->{values} );
        return {}
          if grep { ref($_) eq 'HASH' && exists( $_->{computed} ) }
          values %{ $relation->{columns} // {} };
    }
    my @pending = ($domain);
    my $count   = -1;
    while ( my $node = pop @pending ) {
        return {}
          unless ref($node) eq
          ( $count < 0 ? 'Selecto::Domain' : 'Selecto::Domain::Association' );
        return {}
          if defined( $node->{values} )
          || defined( $node->{through} )
          || defined( $node->{where} )
          || defined( $node->{target_tenant_field} )
          || defined( $node->{_tenant_carry} );
        return {}
          if grep { ref($_) eq 'HASH' && exists( $_->{computed} ) }
          values %{ $node->{fields} };
        ++$count;
        push @pending, values %{ $node->{associations} };
    }

    # Copy optional hash leaves before map: aliasing a missing hash slot in
    # a map argument list would insert that key into the immutable contract.
    my @identity = (
        $domain->{name}, $domain->{table},
        ref($contract) eq 'HASH' ? $contract->{domain_version} : undef
    );

    # Reuse the complete derived-domain fingerprint coverage, but remove only
    # the required predicate from a private shallow copy. Its masked shape is
    # included separately by _shape on every call, along with fresh bind values.
    # Never refresh or replace the live domain's public fingerprint. This runs
    # once per immutable domain object and retains only the digest, not a copy
    # of the domain or its request values, in the fieldhash metadata.
    my $render_fingerprint = $domain->fingerprint;
    if ( defined( $domain->{required_predicate} ) ) {
        my $render_domain =
          $domain->_derive_metadata( required_predicate => undef );
        $render_fingerprint = $render_domain->fingerprint;
    }
    return {
        eligible           => 1,
        association_work   => $count,
        render_fingerprint => $render_fingerprint,
        identity           => join( '|', map { _scalar($_) } @identity )
    };
}

# One cheap, bounded grammar walk. Admission has already run on the live
# query; this is structural evidence only, never an admission receipt.
sub _shape {
    my ( $node, $values, $shape, $depth, $predicate ) = @_;
    if ( !defined($node) ) { push @$shape, 'none'; return $predicate; }
    return unless $depth <= 100 && ref($node) eq 'Selecto::Expression';
    my $nkeys = scalar keys %$node;
    return
         unless exists( $node->{kind} )
      && exists( $node->{arguments} )
      && exists( $node->{alias_name} )
      && ( $nkeys == 3
        || ( $nkeys == 4 && exists $node->{_query_filter_list} ) );
    my ( $kind, $args, $alias ) = @{$node}{qw(kind arguments alias_name)};
    return
      if !defined($kind) || ref($kind) || ref($alias) || ref($args) ne 'ARRAY';
    push @$shape, _scalar($kind), _scalar($alias),
      $node->{_query_filter_list} ? 1 : 0;
    return if $kind eq 'exists';    # Correlated scopes use normal compilation.

    if ( $kind eq 'field' ) {
        return
          unless @$args == 1 && defined( $args->[0] ) && !ref( $args->[0] );
        push @$shape, _scalar( $args->[0] );
    }
    elsif ( !$predicate ) {
        return !@$args if $kind eq 'count';
        return
          unless @$args == 1
          && $kind =~
/\A(?:count_field|count_distinct|sum|sum_zero|avg|min|max|trim|true_count|false_count|true_percentage)\z/;
        return _shape( $args->[0], $values, $shape, $depth + 1, 0 );
    }
    elsif ( $kind eq 'literal' ) {
        return unless @$args == 1 && !ref( $args->[0] );
        push @$values, $args->[0];
    }
    elsif ( $kind eq 'in' ) {
        return
          unless @$args == 2 && ref( $args->[1] ) eq 'ARRAY' && @{ $args->[1] };
        my $list = $args->[1];
        for my $v (@$list) {
            return if !defined($v) || ref($v);
        }
        return unless _shape( $args->[0], $values, $shape, $depth + 1, 0 );
        push @$shape,  scalar @$list;
        push @$values, @$list;
    }
    elsif ( $kind eq 'and' || $kind eq 'or' ) {
        return
          unless @$args == 1 && ref( $args->[0] ) eq 'ARRAY' && @{ $args->[0] };
        push @$shape, scalar @{ $args->[0] };
        for ( @{ $args->[0] } ) {
            return unless _shape( $_, $values, $shape, $depth + 1, 1 );
        }
    }
    else {
        my $arity =
            $kind =~ /\A(?:eq|ne|gt|gte|lt|lte)\z/  ? 2
          : $kind eq 'between'                      ? 3
          : $kind =~ /\A(?:not|is_null|not_null)\z/ ? 1
          :                                           0;
        return unless $arity && @$args == $arity;
        for (@$args) {
            return unless _shape( $_, $values, $shape, $depth + 1, 1 );
        }
    }
    return 1;
}

sub _flat_query {
    my ($query) = @_;
    return
         if defined( $query->{row_lock} )
      || defined( $query->{retarget} )
      || ( $query->{grouping_mode} // '' ) ne 'plain';
    return
      if grep { @{ $query->{$_} // [] } }
      qw(ctes lateral_joins values_sources function_laterals json_rowsets array_rowsets subqueries members set_operations);

    return if grep { !$QUERY_KEYS{$_} } keys %$query;
    return if ref( $query->{limit_value} ) || ref( $query->{offset_value} );
    return if grep {
        ref($_) ne 'ARRAY' || @$_ != 2 || !defined( $_->[1] ) || ref( $_->[1] )
    } @{ $query->{orders} };
    return 1;
}

sub _selection {
    my ($node) = @_;
    return 0 unless ref($node) eq 'Selecto::Expression';
    return 0 if ref( $node->{alias_name} );
    return 0
      if grep { $_ ne 'kind' && $_ ne 'arguments' && $_ ne 'alias_name' }
      keys %$node;
    my ( $kind, $args ) = @{$node}{qw(kind arguments)};
    return 0 unless ref($args) eq 'ARRAY';
    return @$args == 1 && defined( $args->[0] ) && !ref( $args->[0] )
      if $kind eq 'field';
    return !@$args if $kind eq 'count';
    return @$args == 1 && _selection( $args->[0] )
      if $kind =~
/\A(?:count_field|count_distinct|sum|sum_zero|avg|min|max|trim|true_count|false_count|true_percentage)\z/;
    return 0;
}

sub _predicate {
    my ( $node, $values, $depth ) = @_;
    $depth //= 0;
    return if $depth > 100;
    return undef unless ref($node) eq 'Selecto::Expression';
    return if grep {
             $_ ne 'kind'
          && $_ ne 'arguments'
          && $_ ne 'alias_name'
          && $_ ne '_query_filter_list'
    } keys %$node;
    my ( $kind, $args ) = @{$node}{qw(kind arguments)};
    return undef unless ref($args) eq 'ARRAY';
    my @next;
    return if $kind eq 'exists';    # Never reuse a correlated bind layout.
    if ( $kind eq 'literal' ) {
        return if @$args != 1 || ref( $args->[0] );
        @next = ( "\0selecto bind:" . scalar(@$values) . "\0" );
        push @$values, $args->[0];
    }
    elsif ( $kind eq 'field' ) {
        return unless _selection($node);
        @next = @$args;
    }
    elsif ( $kind eq 'in' ) {
        return
             unless @$args == 2
          && _selection( $args->[0] )
          && ref( $args->[1] ) eq 'ARRAY'
          && @{ $args->[1] }
          && !grep { !defined || ref } @{ $args->[1] };
        my @slots = map {
            my $slot = "\0selecto bind:" . scalar(@$values) . "\0";
            push @$values, $_;
            $slot
        } @{ $args->[1] };
        @next = ( $args->[0], \@slots );
    }
    elsif ( $kind eq 'and' || $kind eq 'or' ) {
        return
          unless @$args == 1 && ref( $args->[0] ) eq 'ARRAY' && @{ $args->[0] };
        my @children =
          map { scalar _predicate( $_, $values, $depth + 1 ) } @{ $args->[0] };
        return if grep { !defined } @children;
        @next = ( \@children );
    }
    else {
        my $arity =
            $kind =~ /\A(?:eq|ne|gt|gte|lt|lte)\z/  ? 2
          : $kind eq 'between'                      ? 3
          : $kind =~ /\A(?:not|is_null|not_null)\z/ ? 1
          :                                           0;
        return unless $arity && @$args == $arity;
        @next = map { scalar _predicate( $_, $values, $depth + 1 ) } @$args;
        return if grep { !defined } @next;
    }
    return bless { %$node, arguments => \@next }, 'Selecto::Expression';
}

1;
