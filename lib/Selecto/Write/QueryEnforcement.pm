package Selecto::Write::QueryEnforcement;

use 5.034;
use strict;
use warnings;
no overloading;
use Scalar::Util                   qw(blessed reftype refaddr);
use bytes                          ();
use Encode                         qw(encode_utf8);
use JSON::PP                       ();
use Cpanel::JSON::XS               ();
use Selecto::Error                 ();
use Selecto::PathAliases           ();
use Selecto::Limits                ();
use Selecto::Expression            ();
use Selecto::Domain::QueryContract ();
use Selecto::QueryEnforcement      ();
use Selecto::QueryBinding          ();

my $LIMITS = Selecto::Limits->new;

sub _fail {
    Selecto::Error->throw( $_[0], $_[1], { code => $_[0], %{ $_[2] // {} } } );
}

sub _copy {
    Selecto::Domain::QueryContract->copy_declaration( { value => $_[0] } )
      ->{value};
}

sub _id {
    my ($value) = @_;
    $value = $value->{'$atom'}
      if ref($value) eq 'HASH'
      && keys(%$value) == 1
      && exists( $value->{'$atom'} );
    _fail( 'query_rule_unsupported_field',
        'query guards require declared root fields' )
      unless defined($value)
      && !defined( reftype($value) )
      && $value =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
    return "$value";
}

sub _operator {
    my ($value) = @_;
    $value = $value->{'$atom'}
      if ref($value) eq 'HASH'
      && keys(%$value) == 1
      && exists( $value->{'$atom'} );
    return undef if !defined($value) || defined( reftype($value) );
    my %alias = (
        '='     => 'eq',
        ne      => 'neq',
        '!='    => 'neq',
        '<>'    => 'neq',
        '>'     => 'gt',
        '>='    => 'gte',
        '<'     => 'lt',
        '<='    => 'lte',
        not_nil => 'not_null'
    );
    return $alias{$value} // "$value";
}

sub _comparison {
    my ( $kind, $field, $value, $fields ) = @_;
    $field = _id($field);
    _fail(
        'query_rule_unsupported_field',
        'query guards require declared root fields',
        { fields => [$field] }
    ) unless $fields->{$field};
    if ( $kind eq 'is_null' || $kind eq 'not_null' ) {
        _fail(
            'query_rule_unsupported_predicate',
            'null tests require a null operand'
        ) if defined $value;
        return $kind eq 'is_null'
          ? Selecto::Expression->is_null($field)
          : Selecto::Expression->not_null($field);
    }
    if ( $kind eq 'in' || $kind eq 'not_in' ) {
        _fail( 'query_rule_unsupported_predicate',
            'query guard IN requires nonempty non-null literal values' )
          unless ref($value) eq 'ARRAY' && @$value && !grep {
            !defined($_) || defined( reftype($_) ) && !JSON::PP::is_bool($_)
          } @$value;
        my $predicate = Selecto::Expression->in( $field,
            [ map { JSON::PP::is_bool($_) ? ( $$_ ? 1 : 0 ) : $_ } @$value ] );
        return $kind eq 'not_in'
          ? Selecto::Expression->not($predicate)
          : $predicate;
    }
    _fail(
        'query_rule_unsupported_predicate',
        'query guard uses an unsupported comparison'
    ) unless $kind =~ /\A(?:eq|neq|gt|gte|lt|lte)\z/;
    unless ( defined $value ) {
        return Selecto::Expression->is_null($field)  if $kind eq 'eq';
        return Selecto::Expression->not_null($field) if $kind eq 'neq';
        _fail( 'query_rule_unsupported_predicate',
            'ordered query guard comparisons require a value' );
    }
    _fail(
        'query_rule_unsupported_predicate',
        'query guards require literal scalar values'
    ) if defined( reftype($value) ) && !JSON::PP::is_bool($value);
    $value = $$value ? 1 : 0 if JSON::PP::is_bool($value);
    return Selecto::Expression->new(
        $kind eq 'neq' ? 'ne' : $kind,
        Selecto::Expression->field($field),
        Selecto::Expression->literal($value)
    );
}

sub _filter {
    my ( $filter, $fields, $depth ) = @_;
    _fail(
        'query_rule_unsupported_predicate',
        'query guards require bounded filter tuples'
      )
      unless ref($filter) eq 'ARRAY'
      && @$filter
      && $depth <= $LIMITS->{max_expression_depth};
    my $first = _operator( $filter->[0] );
    return _field_filter( $filter->[0], $filter->[1], $fields )
      if @$filter == 2
      && !defined( reftype( $filter->[0] ) )
      && defined( $filter->[0] )
      && $fields->{ $filter->[0] };
    _fail(
        'query_rule_unsupported_field',
        'exists is not a portable write guard'
    ) if defined($first) && $first eq 'exists';
    if ( defined($first) && ( $first eq 'and' || $first eq 'or' ) ) {
        my $children =
            @$filter == 2 && ref( $filter->[1] ) eq 'ARRAY'
          ? $filter->[1]
          : [ @$filter[ 1 .. $#$filter ] ];
        _fail( 'query_rule_unsupported_predicate',
            'boolean query guards require a nonempty group' )
          unless @$children;
        my @expressions = map { _filter( $_, $fields, $depth + 1 ) } @$children;
        return $first eq 'and'
          ? Selecto::Expression->all(@expressions)
          : Selecto::Expression->any(@expressions);
    }
    if ( defined($first) && $first eq 'not' ) {
        _fail(
            'query_rule_unsupported_predicate',
            'NOT requires one query guard'
        ) unless @$filter == 2;
        return Selecto::Expression->not(
            _filter( $filter->[1], $fields, $depth + 1 ) );
    }
    if (   @$filter == 3
        && defined($first)
        && $first =~ /\A(?:eq|neq|gt|gte|lt|lte|in|not_in)\z/ )
    {
        return _comparison( $first, $filter->[1], $filter->[2], $fields );
    }
    if (   @$filter == 2
        && defined($first)
        && $first =~ /\A(?:is_null|not_null)\z/ )
    {
        return _comparison( $first, $filter->[1], undef, $fields );
    }
    if ( @$filter == 3 ) {
        return _comparison( _operator( $filter->[1] ) // '',
            $filter->[0], $filter->[2], $fields );
    }
    _fail(
        'query_rule_unsupported_predicate',
        'query guards require a comparison tuple'
    ) unless @$filter == 2;
    return _field_filter( $filter->[0], $filter->[1], $fields );
}

sub _field_filter {
    my ( $field, $value, $fields ) = @_;
    return _comparison( 'is_null', $field, undef, $fields )
      unless defined $value;
    my $null = _operator($value);
    return _comparison( 'not_null', $field, undef, $fields )
      if ref($value) eq 'HASH' && defined($null) && $null eq 'not_null';
    if ( ref($value) eq 'ARRAY' && @$value ) {
        my $operator = _operator( $value->[0] );
        if ( defined($operator) && $operator eq 'between' && @$value == 3 ) {
            return Selecto::Expression->all(
                _comparison( 'gte', $field, $value->[1], $fields ),
                _comparison( 'lte', $field, $value->[2], $fields )
            );
        }
        if (   @$value == 2
            && defined($operator)
            && $operator =~ /\A(?:eq|neq|gt|gte|lt|lte|in|not_in)\z/ )
        {
            return _comparison( $operator, $field, $value->[1], $fields );
        }
        return _comparison( 'in', $field, $value, $fields );
    }
    return _comparison( 'eq', $field, $value, $fields );
}

sub _filters {
    my ( $filters, $fields ) = @_;
    _fail(
        'query_rule_unsupported_predicate',
        'required query filters must be an array'
    ) unless ref($filters) eq 'ARRAY';
    return Selecto::QueryEnforcement::combine( map { _filter( $_, $fields, 0 ) }
          @$filters );
}

# A native query is admitted in full before any native accessor traverses it.
# This walk never invokes overload, cloning, serialization or tied hooks.
sub _admit_native {
    my ( $value, $state, $depth ) = @_;
    _fail( 'invalid_query_enforcement',
        'captured query contains unsupported or excessive native data' )
      if ++$state->{nodes} > $LIMITS->{max_expression_nodes}
      || $depth > $LIMITS->{max_expression_depth};
    my $type = reftype($value);
    unless ( defined $type ) {
        $state->{bytes} +=
          defined($value)
          ? length( utf8::is_utf8($value) ? encode_utf8($value) : $value )
          : 0;
        _fail( 'invalid_query_enforcement',
            'captured query exceeds its metadata byte limit' )
          if $state->{bytes} > $LIMITS->{max_state_bytes};
        return;
    }
    my $class = blessed($value);
    if ( defined($class)
        && $class =~
        /\A(?:JSON::PP::Boolean|JSON::XS::Boolean|Types::Serialiser::Boolean)\z/
      )
    {
        _fail( 'invalid_query_enforcement',
            'captured query contains an invalid boolean' )
          unless $type eq 'SCALAR'
          && defined($$value)
          && !defined( reftype($$value) )
          && "$$value" =~ /\A[01]\z/;
        return;
    }
    _fail( 'invalid_query_enforcement',
        'captured query contains unsupported object metadata' )
      if defined($class)
      && $class !~
/\A(?:Selecto::(?:Query|Expression|Domain|Domain::Association|DataRules|Pattern|Limits)|Math::Big(?:Rat|Int|Int::Calc))\z/;
    _fail( 'invalid_query_enforcement',
        'captured query contains unsupported native references' )
      unless $type eq 'HASH' || $type eq 'ARRAY';
    my $id = refaddr($value);
    _fail( 'invalid_query_enforcement', 'captured query contains a cycle' )
      if $state->{active}{$id};
    local $state->{active}{$id} = 1;
    my $count = $type eq 'HASH' ? scalar( keys %$value ) : scalar(@$value);
    _fail( 'invalid_query_enforcement',
        'captured query exceeds its metadata node limit' )
      if $state->{nodes} + $count > $LIMITS->{max_expression_nodes};

    if ( $type eq 'HASH' ) {
        for my $key ( keys %$value ) {
            _admit_native( $key,           $state, $depth + 1 );
            _admit_native( $value->{$key}, $state, $depth + 1 );
        }
    }
    else {
        for my $index ( 0 .. $#$value ) {
            _admit_native( $value->[$index], $state, $depth + 1 );
        }
    }
}

# Keep the native operator separate from literal strings such as "not_null".
# Public display filters intentionally omit equality and cannot preserve this
# distinction in every language's value representation.
sub _native_filter {
    my ($expression) = @_;
    _fail( 'query_rule_unsupported_predicate',
        'captured predicate must use native root expressions' )
      unless ( blessed($expression) // '' ) eq 'Selecto::Expression';
    my ( $kind, $args ) = ( $expression->kind, $expression->arguments );
    if ( $kind eq 'and' || $kind eq 'or' ) {
        return [
            { '$atom' => $kind },
            [ map { _native_filter($_) } @{ $args->[0] } ]
        ];
    }
    return [ { '$atom' => 'not' }, _native_filter( $args->[0] ) ]
      if $kind eq 'not';
    _fail(
        'query_rule_unsupported_field',
        'exists is not a portable write guard'
    ) if $kind eq 'exists';
    _fail(
        'query_rule_unsupported_predicate',
        'captured predicate requires a root field'
      )
      unless ( blessed( $args->[0] ) // '' ) eq 'Selecto::Expression'
      && $args->[0]->kind eq 'field';
    my $field = $args->[0]->arguments->[0];
    return [ { '$atom' => $kind }, $field ]
      if $kind eq 'is_null' || $kind eq 'not_null';
    return [ { '$atom' => 'in' }, $field, _copy( $args->[1] ) ]
      if $kind eq 'in';
    _fail( 'query_rule_unsupported_predicate',
        'captured predicate requires a literal comparison' )
      unless $kind =~ /\A(?:eq|ne|gt|gte|lt|lte)\z/
      && ( blessed( $args->[1] ) // '' ) eq 'Selecto::Expression'
      && $args->[1]->kind eq 'literal';
    return [ { '$atom' => $kind }, $field,
        _copy( $args->[1]->arguments->[0] ) ];
}

# How each captured filter reads the fields that are instants.
sub _instants {
    my ($predicate) = @_;
    my ( %instants, @nodes );
    @nodes = ($predicate);
    while ( my $node = shift @nodes ) {
        my ( $kind, $args ) = ( $node->kind, $node->arguments );
        if ( $kind eq 'not' ) { push @nodes, $args->[0]; next }
        if ( $kind eq 'and' || $kind eq 'or' ) {
            push @nodes, @{ $args->[0] };
            next;
        }
        my $instant = Selecto::QueryEnforcement::instant_of($node) // next;

        # One zone for the query, but only a value without an offset needs it.
        my $known = $instants{ $args->[0]->arguments->[0] } //= {};
        $known->{$_} //= $instant->{$_} for keys %$instant;
    }
    return \%instants;
}

# The evidence of two guards of one write: it is held to both.
sub and_also {
    my ( $class, $first, $second ) = @_;
    my @sources = map {
        Cpanel::JSON::XS->new->canonical->allow_nonref->encode(
            { source => $_->{source}, backend => $_->{storage_backend} } )
    } $first, $second;
    _fail( 'query_source_mismatch',
        'two queries that guard one write must read one source' )
      if $sources[0] ne $sources[1];
    my ( $tenant, $another ) =
      grep { defined } map { $_->{unplaced_tenant} } $first, $second;
    _fail( 'tenant_mismatch',
        'two queries that guard one write belong to different tenants' )
      if defined($another) && "$tenant" ne "$another";
    return {
        %$first,
        ( defined($tenant) ? ( unplaced_tenant => $tenant ) : () ),
        (
            map { ( $_ => [ @{ $first->{$_} }, @{ $second->{$_} } ] ) }
              qw(filters host)
        ),
        fields   => [ map { @{ $_->{fields} // [] } } $first, $second ],
        instants => [ @{ $first->{instants} }, @{ $second->{instants} } ],
        applied_query_library => {
            %{ $first->{applied_query_library}  // {} },
            %{ $second->{applied_query_library} // {} }
        }
    };
}

# Evidence of a filter alone, for a write's own conditions: the rows are the
# filter's whatever the domain adds to the queries it reads with.
sub capture_filter {
    my ( $class, $engine, $predicate ) = @_;
    return $class->_capture( 1, $engine->query->where($predicate) );
}

sub capture {
    my ( $class, @args ) = @_;
    return $class->_capture( 0, @args );
}

sub _capture {
    my ( $class, $alone, @args ) = @_;
    my ( $engine, $query ) = @args == 1 ? ( undef, $args[0] ) : @args;
    _fail( 'invalid_query_enforcement',
        'query enforcement requires a genuine configured query' )
      unless @args >= 1
      && @args <= 2
      && ( blessed($query) // '' ) eq 'Selecto::Query'
      && ( reftype($query) // '' ) eq 'HASH';
    my $owner = Selecto::QueryBinding->owner($query);
    _fail( 'invalid_query_enforcement',
        'query enforcement requires a genuine configured query' )
      unless defined $owner;
    $engine //= $owner;
    _fail( 'query_source_mismatch',
        'captured query must belong to the supplied configured engine' )
      unless ( blessed($engine) // '' ) eq 'Selecto::Engine'
      && refaddr($owner) == refaddr($engine);
    _admit_native( $query, { nodes => 0, bytes => 0, active => {} }, 0 );
    $query = Selecto::PathAliases->query( $engine->domain, $query );
    $engine->assert_domain_identity;
    _fail( 'invalid_query_enforcement',
        'retargeted queries cannot govern root writes' )
      if defined $query->retarget_spec;
    require Selecto::QueryEnforcement;
    Selecto::QueryEnforcement::require_predicate_rows( $engine->domain, $query )
      unless $alone;
    Selecto::QueryEnforcement::require_readable( $query, $engine->domain );
    my $domain      = $engine->domain;
    my $read_domain = $engine->read_domain;
    _fail(
        'query_source_mismatch',
        'prefix-routed queries cannot govern an unqualified portable write',
        { fields => ['prefix'] }
    ) if defined( $read_domain->{_read_prefix} );
    my @raw_required = grep { defined } $read_domain->required_predicate;
    my $v3_doc = $domain->can('as_document') ? $domain->as_document : undef;
    my $v3_only_rf =
         !$domain->{_host_required_predicate}
      && ref($v3_doc) eq 'HASH'
      && ref( $v3_doc->{required_filters} ) eq 'ARRAY'
      && @{ $v3_doc->{required_filters} };
    my @required;

    if ($v3_only_rf) {
        require Selecto::Engine;
        for my $req (@raw_required) {
            for my $conj ( Selecto::SQL::_top_conjuncts($req) ) {
                push @required, $conj
                  if Selecto::Engine::_v3_expr_is_simple_root( $domain, $conj );
            }
        }
    }
    else {
        @required = @raw_required;
    }
    my @predicates = ( @required, grep { defined } $query->predicate );
    @predicates =
      Selecto::QueryEnforcement::as_read( $domain, $query, undef, @predicates )
      unless $alone;
    my $filters  = [ map { _native_filter($_) } @predicates ];
    my @instants = map { _instants($_) } @predicates;

    _fail( 'query_enforcement_requires_filter',
        'an enforced query must contain an effective predicate' )
      unless @$filters;
    return _copy(
        {
            filters  => $filters,
            instants => \@instants,

            # Which of the filters the host requires.
            host => [ map { $_ < @required ? 1 : 0 } 0 .. $#predicates ],
            (
                $alone
                ? ()
                : (
                    fields => [
                        Selecto::QueryEnforcement::stored_fields(
                            $domain, $query, @predicates
                        )
                    ]
                )
            ),
            storage_backend => $engine->adapter->name,

            # The tenant of the engine, where no filter says it.
            (
                defined( $domain->tenant_field )
                  || !defined( $engine->{scope}{tenant} )
                ? ()
                : ( unplaced_tenant => $engine->{scope}{tenant} )
            ),
            source => {
                domain_name => $domain->name,
                relation    => $domain->table,
                primary_key => $domain->primary_key,
                fingerprint =>
                  ( $domain->_contract_view // {} )->{domain_fingerprint}
                  // $domain->{_base_fingerprint} // $domain->fingerprint
            },
            applied_query_library => $query->applied_query_library
        }
    );
}

sub _is_simple_root_filter {
    my ( $filter, $stored_fields ) = @_;
    return 0 unless ref($filter) eq 'ARRAY' && @$filter;
    my $op = _operator( $filter->[0] );
    return 0 if defined($op) && $op eq 'exists';
    if ( defined($op) && ( $op eq 'and' || $op eq 'or' ) ) {
        my $children =
            @$filter == 2 && ref( $filter->[1] ) eq 'ARRAY'
          ? $filter->[1]
          : [ @$filter[ 1 .. $#$filter ] ];
        return 0 unless @$children;
        for my $c (@$children) {
            return 0 unless _is_simple_root_filter( $c, $stored_fields );
        }
        return 1;
    }
    if ( defined($op) && $op eq 'not' ) {
        return @$filter == 2
          && _is_simple_root_filter( $filter->[1], $stored_fields );
    }
    if (   @$filter == 2
        && !defined( reftype( $filter->[0] ) )
        && defined( $filter->[0] )
        && $stored_fields->{ $filter->[0] } )
    {
        return 1;
    }
    my $field = $filter->[1];
    $field = $field->{'$atom'}
      if ref($field) eq 'HASH'
      && keys(%$field) == 1
      && exists( $field->{'$atom'} );
    return 0
      unless defined($field)
      && !defined( reftype($field) )
      && $field =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/
      && $stored_fields->{$field};
    return 1
      if @$filter == 2
      && defined($op)
      && ( $op eq 'is_null' || $op eq 'not_null' );
    return 0 unless @$filter == 3 && defined($op);
    my $val = $filter->[2];
    if ( $op =~ /\A(?:eq|neq|gt|gte|lt|lte)\z/ ) {
        return 1
          if !defined($val)
          || !defined( reftype($val) )
          || JSON::PP::is_bool($val);
        return 0;
    }
    if ( $op eq 'in' || $op eq 'not_in' ) {
        return 0 unless ref($val) eq 'ARRAY' && @$val;

        # No list of values: one that the host gives, or a word of the filter.
        return 0
          if @$val == 2
          && defined( $val->[0] )
          && !defined( reftype( $val->[0] ) )
          && $val->[0] =~ /\A(?:context|param|field|this)\z/;
        return !grep {
            !defined($_) || ( defined( reftype($_) ) && !JSON::PP::is_bool($_) )
        } @$val;
    }
    return 0;
}

# The effective predicate of a portable write, then the host's part of it and
# the caller's: the filters of its captured query.
sub compile {
    my ( $class, $state, $contract ) = @_;
    my %fields = map { $_ => 1 } (
        @{ $contract->{source}{fields} // [] },
        keys %{ $contract->{source}{columns} // {} }
    );
    my $cols =
      ref( $contract->{source}{columns} ) eq 'HASH'
      ? $contract->{source}{columns}
      : {};
    my %stored_fields = map { $_ => 1 } grep {
        !(     ref( $cols->{$_} ) eq 'HASH'
            && ref( $cols->{$_}{computed} ) eq 'HASH' )
    } keys %fields;
    my @raw_req = @{ $state->{domain}{required_filters} // [] };

    # The engine asks the others, and all of them around an upsert.
    my @simple_req =
      ( $state->{type} // '' ) eq 'upsert'
      ? ()
      : grep { _is_simple_root_filter( $_, \%stored_fields ) } @raw_req;
    my $required = _filters( \@simple_req, \%fields );
    my $evidence = $state->{query_enforcement};
    my ( $captured, $caller );
    my $host = $required;
    if ( defined $evidence ) {
        _fail( 'invalid_query_enforcement',
            'query evidence must be captured by Operation.enforce_query' )
          unless ref($evidence) eq 'HASH'
          && ref( $evidence->{source} ) eq 'HASH';
        my $source = $evidence->{source};

        # Published source identity is portable metadata. A write projection
        # need not be an executable read-domain import and can omit unrelated
        # read sections. Its optional declared fingerprint is distinct from
        # the native Engine's private whole-domain configuration digest.
        my %actual = (
            domain_name => $state->{domain}{name},
            relation    => $contract->{source}{source_table}
              // $contract->{source}{table},
            primary_key => $contract->{source}{primary_key}
              // $state->{domain}{primary_key} // 'id',
            fingerprint => $contract->{fingerprint}
        );
        my @mismatch = grep {
                 defined( $source->{$_} )
              && defined( $actual{$_} )
              && (
                   ref( $source->{$_} )
                || ref( $actual{$_} )
                ? Cpanel::JSON::XS->new->canonical->allow_nonref->encode(
                    $source->{$_}
                ) ne Cpanel::JSON::XS->new->canonical->allow_nonref->encode(
                    $actual{$_}
                  )
                : $source->{$_} ne $actual{$_}
              )
              || ( $_ eq 'relation' || $_ eq 'primary_key' )
              && ( !defined( $source->{$_} ) || !defined( $actual{$_} ) )
        } sort keys %actual;
        _fail(
            'query_source_mismatch',
            'enforced query and write source identities differ',
            { fields => \@mismatch }
        ) if @mismatch;
        _fail( 'query_enforcement_requires_filter',
            'an enforced query must contain an effective predicate' )
          unless ref( $evidence->{filters} ) eq 'ARRAY'
          && @{ $evidence->{filters} };
        my @instants = @{ $evidence->{instants} // [] };
        my @filters =
          map {
            my $read = shift(@instants) // {};
            Selecto::QueryEnforcement::map_instants(
                _filter( $_, \%fields, 0 ),
                sub {
                    my $instant = $read->{ $_[0]->arguments->[0] }
                      or return;
                    return ( $_[1], $instant );
                }
            );
          } @{ $evidence->{filters} };
        my @host = @{ $evidence->{host} // [ (1) x @filters ] };
        for my $idx ( grep { $host[$_] } 0 .. $#filters ) {
            $filters[$idx]{_domain_authored} = 1 if blessed( $filters[$idx] );
        }
        $captured = Selecto::QueryEnforcement::combine(@filters);
        $host = Selecto::QueryEnforcement::combine( $host,
            @filters[ grep { $host[$_] } 0 .. $#filters ] );
        $caller = Selecto::QueryEnforcement::combine(
            @filters[ grep { !$host[$_] } 0 .. $#filters ] );
        my $columns = $contract->{source}{columns} // {};
        for my $read ( @{ $evidence->{fields} // [] } ) {
            for my $field ( grep { $columns->{$_} } sort keys %$read ) {
                my $column = $columns->{$field};
                Selecto::QueryEnforcement::require_definition( $field,
                    $read->{$field},
                    ref($column) ? $column : { type => $column } );
            }
        }
    }
    if ( defined $required ) {
        for my $rc ( Selecto::QueryEnforcement::_conjuncts($required) ) {
            $rc->{_domain_authored} = 1 if blessed($rc);
        }
    }
    my $predicate = Selecto::QueryEnforcement::combine( $required, $captured );
    _fail(
        'query_enforcement_unsupported_operation',
        'upsert cannot enforce captured query predicates',
        { operation => 'upsert' }
    ) if defined($predicate) && ( $state->{type} // '' ) eq 'upsert';
    return ( $predicate, $host, $caller );
}

# In-process admission of a portable insert candidate (query_enforced_scalar
# v2). The contract's declared column types are names only, never checked
# against the real column at compile time, so they are unverified: the
# evaluator decides only NULL candidates (unknown, refused) and an absent
# field (refused before any DML). Every other comparison is not decidable in
# process and is deferred to the verified-storage check that runs before the
# compiled command's DML (Selecto::SQL::_check_typed_insert_admission, which
# compares under the catalog's real type, typmod and collation, or refuses).
sub validate_insert {
    my ( $class, $state, $values, $predicate, $backend, $types ) = @_;
    return
         unless ( $state->{type} // '' ) eq 'insert'
      && defined($predicate)
      && ( $backend // '' ) ne 'sqlite';
    my $result = eval {
        Selecto::QueryEnforcement::evaluate(
            $predicate, $values, $types // {},
            metadata => 'unverified',
            backend  => ( $backend // '' ) =~ /\A(?:mysql|mariadb)\z/
            ? 'mysql_family'
            : 'other'
        );
    };
    unless ( defined $result ) {
        my $error = $@;
        die $error
          unless Scalar::Util::blessed($error)
          && $error->isa('Selecto::Error')
          && $error->code eq 'query_rule_not_evaluable'
          && !$error->details->{missing_fields};
        return;
    }
    _fail(
        'query_rule_violation',
        'insert candidate does not satisfy required query predicates',
        { operation => 'insert' }
    ) unless $result eq 'true';
}

1;

__END__

=head1 NAME

Selecto::Write::QueryEnforcement - captured root query guards for portable writes

=head1 DESCRIPTION

Internal support for Operation.enforce_query and portable command compilation.
Capture admits the whole native query without invoking metadata hooks and binds
its effective root filters to its genuine configured source. Compilation lowers
required filters, the captured query's included, to a native scope predicate and
the captured query's own filters to the command's predicate. Query projections,
ordering and pagination do not change write eligibility. A query in
which something else chooses the rows is refused; see
L<Selecto::Engine/enforce_query>.

=cut
