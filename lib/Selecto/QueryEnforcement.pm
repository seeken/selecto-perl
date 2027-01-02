package Selecto::QueryEnforcement;

use 5.034;
use strict;
use warnings;
use Digest::SHA            qw(sha256_hex);
use Selecto::CanonicalJSON ();
use Scalar::Util           qw(blessed refaddr);
use Encode                 ();
use Math::BigInt           ();
use Selecto::Error         ();
use Selecto::PathAliases   ();
use Selecto::Expression    ();

sub new {
    my ( $class, %args ) = @_;
    return bless {
        domain_name        => "$args{domain_name}",
        root_relation      => "$args{root_relation}",
        primary_key        => "$args{primary_key}",
        domain_fingerprint => defined( $args{domain_fingerprint} )
        ? "$args{domain_fingerprint}"
        : undef,
        predicate             => $args{predicate},
        unplaced_tenant       => $args{unplaced_tenant},
        query_predicate       => $args{query_predicate} // $args{predicate},
        read_limits           => [ @{ $args{read_limits}         // [] } ],
        required              => [ @{ $args{required}            // [] } ],
        applied_definitions   => [ @{ $args{applied_definitions} // [] } ],
        predicate_fingerprint =>
          predicate_fingerprint_value( $args{predicate} ),
    }, $class;
}

sub capture {
    my ( $class, $domain, $query, $adapter ) = @_;
    $query = Selecto::PathAliases->query( $domain, $query );

    # A retargeted query's predicate describes the target relation, not the
    # root rows a write would change.
    Selecto::Error->throw( 'invalid_query',
        'query enforcement cannot use a retargeted query' )
      if defined $query->retarget_spec;
    require_predicate_rows( $domain, $query );
    require_readable( $query, $domain, $adapter );
    my @required = grep { defined } $domain->required_predicate;
    my @terms    = ( @required, grep { defined } $query->predicate );
    Selecto::Error->throw( 'query_enforcement_requires_filter',
        'query enforcement requires an effective predicate' )
      unless @terms;
    validate( $domain, combine(@terms) );
    my $limits = _read_limits( $domain, $query );
    my @read   = as_read( $domain, $query, $adapter, @terms, @$limits );
    @terms    = splice( @read, 0, scalar @terms );
    @required = @terms[ 0 .. $#required ];
    $limits   = \@read;
    my $predicate = combine(@terms);
    my $read      = stored_fields( $domain, $query, $predicate, @$limits );

    for my $field ( sort keys %$read ) {
        require_definition( $field, $read->{$field},
            $domain->_field_metadata_view($field) );
    }
    return $class->new(
        domain_name        => $domain->name,
        root_relation      => $domain->table,
        primary_key        => $domain->primary_key,
        domain_fingerprint => $domain->fingerprint,
        predicate          => combine( @$limits, $predicate ),
        query_predicate    => $predicate,
        read_limits        => $limits,
        required           => \@required,
        unplaced_tenant    => _unplaced_tenant( $domain, $query ),
    );
}

# A write takes only the query's own filter, so nothing else would notice what the
# parts of the query may not mix, tenants above all. The engine that would read it
# says so, or for a query without an engine the $adapter of the write.
sub require_readable {
    my ( $query, $domain, $adapter ) = @_;
    require Selecto::QueryBinding;
    return
      if Selecto::QueryBinding::_flat_intent($query)
      && !$query->_quantified_sources;
    my $owner = Selecto::QueryBinding->owner($query);
    $query = $query->select( @{ $domain->primary_keys } )
      unless @{ $query->selections };
    if    ($owner)   { $owner->compile($query) }
    elsif ($adapter) { $adapter->compile( $domain, $query ) }
    return;
}

# @predicates with each comparison of an instant (a utc_datetime or
# epoch_datetime field) as $query reads it. The adapter either turns the value
# into what its reads bind, or has the comparison carry how it is read:
# {type, storage, timezone}, the last argument of the literal, the IN or the
# null test, for the compilers to follow.
sub as_read {
    my ( $domain, $query, $adapter, @predicates ) = @_;
    require Selecto::QueryBinding;
    my $owner = Selecto::QueryBinding->owner($query);
    $adapter = $owner->adapter if $owner;
    my $zone = $query->timezone // ( $adapter && $adapter->default_timezone );
    return _as_read_in( $domain, $adapter, $zone, @predicates );
}

# The same for a filter that a write has of its own, as a query without a zone
# would read it.
sub filter_as_read {
    my ( $domain, $adapter, $predicate ) = @_;
    return $predicate
      unless defined($predicate) && $adapter->can('_guard_instants');
    my ($read) =
      _as_read_in( $domain, $adapter, $adapter->default_timezone, $predicate );
    return $read;
}

sub _as_read_in {
    my ( $domain, $adapter, $zone, @predicates ) = @_;
    return @predicates unless $adapter || defined $zone;
    require Selecto::SQL;
    my $read = sub {
        my ( $field, $values ) = @_;
        my $instant = Selecto::SQL::_instant_operand( undef, $domain, $field )
          or return;
        my $local = grep {
                 defined
              && !Selecto::SQL::_offset_instant_bound($_)
              && !Scalar::Util::looks_like_number($_)
        } @$values;
        if ( !$adapter ) {
            _refuse_part( 'timezone', $zone ) if $local;
            return;
        }

        # Without a zone of its own a query reads in the connection's, which
        # may change before the write.
        $zone //= $adapter->read_clock->{timezone} if $local;
        return $adapter->_guard_instants( $instant, $values, $zone );
    };
    return map { map_instants( $_, $read ) } @predicates;
}

# $read->($field, \@values) returns the values and how they are read, or
# nothing for a field that is no instant. What has no instant stays the same
# object, by which a write knows a predicate that it holds already.
sub map_instants {
    my ( $expression, $read ) = @_;
    my ( $kind, $arguments )  = ( $expression->kind, $expression->arguments );
    my $again = sub { return ref($expression)->new( $kind, @_ ) };
    if ( $kind eq 'and' || $kind eq 'or' || $kind eq 'not' ) {
        my @nodes = $kind eq 'not' ? $arguments->[0] : @{ $arguments->[0] };
        my @read  = map { map_instants( $_, $read ) } @nodes;
        return $expression
          unless grep { refaddr( $read[$_] ) != refaddr( $nodes[$_] ) }
          0 .. $#nodes;
        return $again->( $kind eq 'not' ? $read[0] : \@read );
    }
    return $expression if defined instant_of($expression);
    my $null = $kind eq 'is_null' || $kind eq 'not_null';
    my ( $field, $value ) = @$arguments;
    return $expression
      unless $null
      || $kind eq 'in'
      || $kind =~ /\A(?:eq|ne|gt|gte|lt|lte)\z/
      && blessed($value)
      && $value->isa('Selecto::Expression')
      && $value->kind eq 'literal';
    my ( $values, $instant ) = $read->(
        $field,
        $null           ? []
        : $kind eq 'in' ? $value
        :                 [ $value->arguments->[0] ]
    ) or return $expression;
    my @instant = $instant // ();
    return $again->( $field, @instant ) if $null;
    return $again->( $field, $values, @instant ) if $kind eq 'in';
    return $again->( $field,
        ref($value)->new( 'literal', @$values, @instant ) );
}

# How the comparison or null test $expression reads its instant, if it says so.
sub instant_of {
    my ($expression) = @_;
    my ( $kind, $arguments ) = ( $expression->kind, $expression->arguments );
    return $arguments->[2] if $kind eq 'in';
    return $arguments->[1] if $kind eq 'is_null' || $kind eq 'not_null';
    return undef unless $kind =~ /\A(?:eq|ne|gt|gte|lt|lte)\z/;
    my $value = $arguments->[1];
    return undef
      unless blessed($value)
      && $value->isa('Selecto::Expression')
      && $value->kind eq 'literal';
    return $value->arguments->[1];
}

# What the query's engine limits its reads to and $domain does not: another
# domain's required predicate, the engine's tenant, a read context. The
# evidence holds a write to it too.
sub _read_limits {
    my ( $domain, $query ) = @_;
    require Selecto::QueryBinding;
    my $owner = Selecto::QueryBinding->owner($query) or return [];
    my $read  = $owner->read_domain;
    Selecto::Error->throw( 'query_source_mismatch',
        'query and write source identities differ' )
      if $read->table ne $domain->table
      || $read->primary_key ne $domain->primary_key
      || ( $read->{_read_prefix} // '' ) ne ( $domain->{_read_prefix} // '' );
    my %known = map { ( predicate_fingerprint_value($_) => 1 ) }
      _conjuncts( $domain->required_predicate );
    my @limits = grep { !$known{ predicate_fingerprint_value($_) } }
      _conjuncts( $read->required_predicate );
    validate( $domain, $_ ) for @limits;
    return \@limits;
}

# The tenant of the query's engine, where no column of the root says it.
sub _unplaced_tenant {
    my ( $domain, $query ) = @_;
    my $owner = Selecto::QueryBinding->owner($query);
    return undef if !$owner || defined $domain->tenant_field;
    return $owner->{scope}{tenant};
}

# How the query reads the root fields of its filter, and the key it groups by:
# {field => {type, storage}}. The write compares the column of that name, so a
# field that the query computes is refused.
sub stored_fields {
    my ( $domain, $query, @predicates ) = @_;
    require Selecto::QueryBinding;
    my $owner = Selecto::QueryBinding->owner($query);
    my $read  = $owner ? $owner->read_domain : $domain;
    my %fields;
    for my $field (
        ( map { Selecto::Expression->field_references($_) } @predicates ),
        @{ $query->groups } ? @{ $read->primary_keys } : ()
      )
    {
        next if $field =~ /\./ || !exists $read->{fields}{$field};
        my $column = $read->_field_metadata_view($field);
        _refuse_part( 'computed field', $field ) if $column->{computed};
        $fields{$field} = { map { ( $_ => $column->{$_} ) } qw(type storage) };
    }
    return \%fields;
}

# Refuses a guard that reads $field as $read where the write has $column.
sub require_definition {
    my ( $field, $read, $column ) = @_;
    Selecto::Error->throw(
        'query_source_mismatch',
        "query and write define the field $field differently",
        { field => $field }
      )
      if $column->{computed}
      || grep { ( $read->{$_} // '' ) ne ( $column->{$_} // '' ) }
      qw(type storage);
    return;
}

# The evidence of two guards of one write: it is held to both.
sub and_also {
    my ( $self, $other ) = @_;
    Selecto::Error->throw( 'query_source_mismatch',
        'two queries that guard one write must read one source' )
      if grep { ( $self->{$_} // '' ) ne ( $other->{$_} // '' ) }
      qw(domain_name root_relation primary_key domain_fingerprint);

    my ( $tenant, $another ) =
      grep { defined } map { $_->{unplaced_tenant} } $self, $other;
    Selecto::Error->throw(
        'tenant_mismatch',
        'two queries that guard one write belong to different tenants',
        { relation => $self->{root_relation} }
    ) if defined($another) && "$tenant" ne "$another";

    # One filter may be the host's in one of them, and then compares exactly.
    my ( $mine, $theirs ) =
      map { predicate_fingerprint_value( $_->host_predicate ) } $self, $other;
    return $self
      if $self->predicate_fingerprint eq $other->predicate_fingerprint
      && $mine eq $theirs
      && ( defined( $self->{unplaced_tenant} ) || !defined $tenant );
    return ref($self)->new(
        %$self,
        unplaced_tenant => $tenant,
        (
            map { ( $_ => combine( $self->{$_}, $other->{$_} ) ) }
              qw(predicate query_predicate)
        ),
        (
            map { ( $_ => [ @{ $self->{$_} }, @{ $other->{$_} } ] ) }
              qw(read_limits required applied_definitions)
        ),
    );
}

sub _conjuncts {
    my ($predicate) = @_;
    return ()         unless $predicate;
    return $predicate unless $predicate->kind eq 'and';
    return map { _conjuncts($_) } @{ $predicate->arguments->[0] };
}

# This evidence for a write of an engine bound to $tenant on $field: without
# the limit of the query's reads that such a write is held to already.
sub limited_for {
    my ( $self, $field, $tenant ) = @_;
    my $bound =
         defined($field)
      && defined($tenant)
      ? predicate_fingerprint_value(
        Selecto::Expression->eq( $field, $tenant ) )
      : '';
    my @limits = grep { predicate_fingerprint_value($_) ne $bound }
      @{ $self->{read_limits} };
    return $self if @limits == @{ $self->{read_limits} };
    return ref($self)->new(
        %$self,
        predicate   => combine( @limits, $self->{query_predicate} ),
        read_limits => \@limits
    );
}

# A write repeats only the query's predicate. Refuses, before any SQL, a query
# in which something else decides the rows too. A left join to a source or an
# association removes no row, and validate refuses a filter that reads one or
# that depends on the clock, which is all that as_of changes. Ordering and
# pagination are not repeated by the write; see enforce_query in
# Selecto::Engine.
sub require_predicate_rows {
    my ( $domain, $query ) = @_;
    _refuse_part( 'set operation', $query->set_operations->[0]{operation} )
      if @{ $query->set_operations };

    # The domain, with its query policy, is the one the query reads with.
    require Selecto::QueryBinding;
    my $owner = Selecto::QueryBinding->owner($query);
    $domain = $owner->read_domain if $owner;
    require Selecto::QueryPolicy;
    $query = Selecto::QueryPolicy->apply( $domain, $query );

    # Groups of one root row each keep every row of the filter.
    my %grouped =
      map { ( Selecto::QueryPolicy::_field_path($_) // '' ) => 1 }
      @{ $query->groups };
    my $rows = $query->grouping_mode eq 'plain'
      && !grep { !$grouped{$_} } @{ $domain->primary_keys };
    _refuse_part('grouping')
      if !$rows && ( @{ $query->groups } || $query->grouping_mode ne 'plain' );
    _refuse_part('aggregate')
      if !$rows && grep { _aggregates($_) } @{ $query->selections },
      map { $_->[0] } @{ $query->orders };
    if ( @{ $query->members } ) {
        require Selecto::QueryMember;
        $query = Selecto::QueryMember->expand( $domain, $query, $owner );
    }
    my @sources = (
        (
            map  { [ 'CTE', $_->{name}, $_->{join}{type} ] }
            grep { defined $_->{join} } @{ $query->ctes }
        ),
        (
            map  { [ 'values source', $_->{name}, $_->{join}{type} ] }
            grep { defined $_->{join} } @{ $query->values_sources }
        ),
        (
            map { [ 'subquery join', @$_{qw(name type)} ] }
              @{ $query->subqueries }
        ),
        (
            map { [ 'lateral join', @$_{qw(name type)} ] }
              @{ $query->lateral_joins }
        ),
        (
            map { [ 'table function', @$_{qw(name type)} ] }
              @{ $query->function_laterals }
        ),
        (
            map { [ 'JSON rowset', @$_{qw(name type)} ] }
              @{ $query->json_rowsets }
        ),
        (
            map { [ 'array rowset', @$_{qw(name type)} ] }
              @{ $query->array_rowsets }
        ),
    );
    for my $source (@sources) {
        my ( $part, $name, $type ) = @$source;
        _refuse_part( $part, $name ) unless ( $type // '' ) eq 'left';
    }
    require Selecto::SQL;
    my $compiler = bless {}, 'Selecto::SQL';
    $compiler->{_query_sources} = $compiler->_query_sources( $domain, $query );
    for
      my $path ( $compiler->_referenced_associations( $query, undef, $domain ) )
    {
        my $association = $domain->resolve_association($path)->{association};
        _refuse_part( 'association', $path )
          unless $association->join_type eq 'left';
    }
    return;
}

# An aggregate that makes one row of all, also as an operand of a window.
sub _aggregates {
    my ($node) = @_;
    return 1 if Selecto::QueryPolicy::_aggregates($node);
    return scalar grep { _aggregates($_) } @$node if ref($node) eq 'ARRAY';
    return scalar grep { _aggregates($_) } values %$node
      if ref($node) eq 'HASH';
    return
         blessed($node)
      && $node->isa('Selecto::Expression')
      && $node->kind !~ /\Arelated_(?:collection|rows)\z/
      && _aggregates( $node->arguments );
}

sub _refuse_part {
    my ( $part, $name ) = @_;
    Selecto::Error->throw(
        'query_enforcement_unsupported_query',
        "a write repeats only the filter of its guarding query, not its $part",
        { part => $part, ( defined($name) ? ( name => $name ) : () ) }
    );
}

sub validate_source {
    my ( $domain, $relation, $evidence ) = @_;
    my $mismatch =
         $evidence->domain_name ne $domain->name
      || $evidence->root_relation ne $domain->table
      || $evidence->root_relation ne $relation
      || $evidence->primary_key ne $domain->primary_key
      || ( defined( $evidence->domain_fingerprint )
        && $evidence->domain_fingerprint ne $domain->fingerprint );
    Selecto::Error->throw( 'query_source_mismatch',
        'query and write source identities differ' )
      if $mismatch;
    validate( $domain, $evidence->predicate );
}

sub combine {
    my @present = grep { defined } @_;
    return undef unless @present;
    return $present[0] if @present == 1;
    return Selecto::Expression->all(@present);
}

sub validate {
    my ( $domain, $expression ) = @_;
    my $kind      = $expression->kind;
    my $arguments = $expression->arguments;
    if ( $kind =~ /\A(?:eq|ne|gt|gte|lt|lte)\z/ ) {
        _validate_root_field( $domain, $arguments->[0] );
        _unsupported()
          unless blessed( $arguments->[1] )
          && $arguments->[1]->kind eq 'literal';
        return;
    }
    if ( $kind eq 'is_null' || $kind eq 'not_null' ) {
        _validate_root_field( $domain, $arguments->[0] );
        return;
    }
    if ( $kind eq 'in' || $kind eq 'not_in' ) {
        _validate_root_field( $domain, $arguments->[0] );
        _unsupported()
          unless ref( $arguments->[1] ) eq 'ARRAY' && @{ $arguments->[1] };
        return;
    }
    if ( $kind eq 'between' ) {
        _validate_root_field( $domain, $arguments->[0] );
        _unsupported()
          unless blessed( $arguments->[1] )
          && $arguments->[1]->kind eq 'literal'
          && blessed( $arguments->[2] )
          && $arguments->[2]->kind eq 'literal';
        return;
    }
    if ( $kind =~ /\A(?:starts_with|text_contains|ends_with)(?:_ci)?\z/ ) {
        _validate_root_field( $domain, $arguments->[0] );
        _unsupported()
          unless blessed( $arguments->[1] )
          && $arguments->[1]->kind eq 'literal';
        return;
    }
    if ( $kind eq 'and' || $kind eq 'or' ) {
        _unsupported()
          unless ref( $arguments->[0] ) eq 'ARRAY' && @{ $arguments->[0] };
        validate( $domain, $_ ) for @{ $arguments->[0] };
        return;
    }
    if ( $kind eq 'not' ) {
        validate( $domain, $arguments->[0] );
        return;
    }
    _unsupported();
}

# The in-process candidate evaluator (query_enforced_scalar v2,
# specification 2.37): each comparison is decided by the compared column's
# DECLARED type, never by what the operands look like. $fields maps a field
# to its declared type: a type string, or {type => ..., metadata =>
# 'verified' | 'base_verified' | 'unverified', deterministic => 0|1 (the
# catalog's collation verdict, when known)}. A bare type string, and a spec
# without metadata, are 'unverified' unless $options{metadata} says
# otherwise: a declared domain name alone is unverified (fail closed).
# $options{backend} is 'mysql_family' on MySQL/MariaDB (its binary
# collations are deterministic by name), anything else otherwise.
#
# Results are 'true', 'false' or 'unknown' (SQL three-valued logic); a
# comparison the evaluator cannot decide in process raises
# query_rule_not_evaluable, which callers defer to their verified-storage or
# stored-row check when they have one. Text compares UTF-8 bytes exactly
# (no locale, collation, case folding, normalisation or trimming); text
# ranges are refused; numbers compare as exact decimals; every other type
# decides only byte-identical eq/ne. Operands are the text the write binds.
sub evaluate {
    my ( $expression, $candidate, $fields, %options ) = @_;
    my $kind      = $expression->kind;
    my $arguments = $expression->arguments;

    # The text of an instant says nothing without its zone.
    _not_evaluable()
      if $kind !~ /_null\z/ && defined( instant_of($expression) );
    if ( $kind =~ /\A(?:eq|ne|gt|gte|lt|lte)\z/ ) {
        my $field = _root_field( $arguments->[0] );
        my $right = $arguments->[1];

        # Never read a column operand as a literal, never compare two
        # candidate columns in process.
        _not_evaluable()
          if blessed($right)
          && $right->isa('Selecto::Expression')
          && $right->kind eq 'field';
        _unsupported() unless blessed($right) && $right->kind eq 'literal';
        _not_evaluable($field) unless exists $candidate->{$field};
        my $column = column_spec( $fields, $field, %options );
        my $actual = _operand_text( $candidate->{$field} );
        return 'unknown' unless defined $actual;
        _check_stored( $column, $actual );
        my $expected = _operand_text( $right->arguments->[0] );
        return 'unknown' unless defined $expected;
        return _decide( $column, $kind, $actual, $expected );
    }
    if ( $kind eq 'is_null' || $kind eq 'not_null' ) {
        my $field = _root_field( $arguments->[0] );
        _not_evaluable($field) unless exists $candidate->{$field};
        my $value = defined( $candidate->{$field} ) ? 'false' : 'true';
        return $kind eq 'not_null' ? _negate($value) : $value;
    }
    if ( $kind eq 'in' || $kind eq 'not_in' ) {
        my $field = _root_field( $arguments->[0] );
        _unsupported()         unless ref( $arguments->[1] ) eq 'ARRAY';
        _not_evaluable($field) unless exists $candidate->{$field};
        my $column = column_spec( $fields, $field, %options );
        my $actual = _operand_text( $candidate->{$field} );
        return 'unknown' unless defined $actual;
        _check_stored( $column, $actual );

        # Every element is decided before the answer: one refusal refuses
        # the whole list, even after a match.
        my ( $unknown, $matched ) = ( 0, 0 );
        for my $element ( @{ $arguments->[1] } ) {
            my $expected = _operand_text($element);
            if ( !defined $expected ) { $unknown = 1; next; }
            $matched = 1
              if _decide( $column, 'eq', $actual, $expected ) eq 'true';
        }
        my $res = $matched ? 'true' : $unknown ? 'unknown' : 'false';
        return $kind eq 'not_in' ? _negate($res) : $res;
    }
    if ( $kind eq 'between' ) {
        my $field = _root_field( $arguments->[0] );
        _unsupported()
          unless blessed( $arguments->[1] )
          && $arguments->[1]->kind eq 'literal'
          && blessed( $arguments->[2] )
          && $arguments->[2]->kind eq 'literal';
        _not_evaluable($field) unless exists $candidate->{$field};
        my $column = column_spec( $fields, $field, %options );
        my $actual = _operand_text( $candidate->{$field} );
        return 'unknown' unless defined $actual;
        _check_stored( $column, $actual );
        my $lo = _operand_text( $arguments->[1]->arguments->[0] );
        my $hi = _operand_text( $arguments->[2]->arguments->[0] );
        return 'unknown' unless defined($lo) && defined($hi);
        my $ge = _decide( $column, 'gte', $actual, $lo );
        my $le = _decide( $column, 'lte', $actual, $hi );
        return 'false' if $ge eq 'false' || $le eq 'false';
        return ( $ge eq 'unknown' || $le eq 'unknown' ) ? 'unknown' : 'true';
    }
    if ( $kind =~ /\A(?:starts_with|text_contains|ends_with)(?:_ci)?\z/ ) {
        my $field = _root_field( $arguments->[0] );
        _unsupported()
          unless blessed( $arguments->[1] )
          && $arguments->[1]->kind eq 'literal';
        _not_evaluable($field) unless exists $candidate->{$field};
        my $actual = _operand_text( $candidate->{$field} );
        return 'unknown' unless defined $actual;
        my $needle = _operand_text( $arguments->[1]->arguments->[0] );
        return 'unknown' unless defined $needle;
        my ( $a, $n ) = $kind =~ /_ci\z/ ? ( lc($actual), lc($needle) ) : ( $actual, $needle );
        my $hit =
            $kind =~ /\Astarts_with/ ? ( index( $a, $n ) == 0 )
          : $kind =~ /\Aends_with/   ? ( length($a) >= length($n) && substr( $a, length($a) - length($n) ) eq $n )
          :                            ( index( $a, $n ) >= 0 );
        return $hit ? 'true' : 'false';
    }
    if ( $kind eq 'and' || $kind eq 'or' ) {
        my @values = map { evaluate( $_, $candidate, $fields, %options ) }
          @{ $arguments->[0] };
        if ( $kind eq 'and' ) {
            return 'false' if grep { $_ eq 'false' } @values;
            return ( grep { $_ eq 'unknown' } @values ) ? 'unknown' : 'true';
        }
        return 'true' if grep { $_ eq 'true' } @values;
        return ( grep { $_ eq 'unknown' } @values ) ? 'unknown' : 'false';
    }
    return _negate( evaluate( $arguments->[0], $candidate, $fields, %options ) )
      if $kind eq 'not';
    _unsupported();
}

sub predicate_fingerprint_value {
    my ($expression) = @_;
    my $json =
      Selecto::CanonicalJSON->encode_utf8( _predicate_value($expression) );
    return 'sha256:' . sha256_hex($json);
}

sub shape {
    my ($expression) = @_;
    my $kind         = $expression->kind;
    my $arguments    = $expression->arguments;
    return
      $kind . '('
      . join( ',', map { shape($_) } @{ $arguments->[0] } ) . ')'
      if $kind eq 'and' || $kind eq 'or';
    return 'not(' . shape( $arguments->[0] ) . ')' if $kind eq 'not';
    return $kind eq 'ne' ? 'neq' : $kind;
}

sub source_metadata {
    my ($self) = @_;
    my %metadata = (
        domain_name           => $self->domain_name,
        root_relation         => $self->root_relation,
        primary_key           => $self->primary_key,
        predicate_fingerprint => $self->predicate_fingerprint,
        applied_definitions   => $self->applied_definitions,
    );
    $metadata{domain_fingerprint} = $self->domain_fingerprint
      if defined $self->domain_fingerprint;
    return \%metadata;
}

sub domain_name        { return $_[0]->{domain_name}; }
sub root_relation      { return $_[0]->{root_relation}; }
sub primary_key        { return $_[0]->{primary_key}; }
sub domain_fingerprint { return $_[0]->{domain_fingerprint}; }
sub predicate          { return $_[0]->{predicate}; }

# The part of the predicate that the host requires, undef without one: the
# domain's required predicate and what limits the query's engine. Its text
# compares exactly. The rest is the caller's query, which the write compares as
# the query does.
sub host_predicate {
    my ($self) = @_;
    return combine( @{ $self->{read_limits} }, @{ $self->{required} } );
}
sub applied_definitions   { return [ @{ $_[0]->{applied_definitions} } ]; }
sub predicate_fingerprint { return $_[0]->{predicate_fingerprint}; }

sub _validate_root_field {
    my ( $domain, $expression ) = @_;
    my $field = _root_field($expression);
    Selecto::Error->throw( 'query_rule_unsupported_field',
        'association fields are not portable write guards' )
      if $field =~ /\./;
    my $resolved = eval { $domain->resolve($field) };
    Selecto::Error->throw( 'query_rule_unsupported_field',
        'query rule references an undeclared root field' )
      unless $resolved && !defined( $resolved->{association} );
}

sub _root_field {
    my ($expression) = @_;
    _unsupported() unless blessed($expression) && $expression->kind eq 'field';
    return $expression->arguments->[0];
}

# --- v2 declared-type classification -------------------------------------

my %TEXT = map { ( $_ => 1 ) } (
    'string',   'text',     'varchar',    'character varying',
    'nvarchar', 'tinytext', 'mediumtext', 'longtext',
    'clob'
);
my %CHAR_FAMILY = map { ( $_ => 1 ) } qw(char character nchar bpchar);
my %INTEGER     = (
    tinyint     => [ '-128',                 '127' ],
    smallint    => [ '-32768',               '32767' ],
    int2        => [ '-32768',               '32767' ],
    smallserial => [ '-32768',               '32767' ],
    mediumint   => [ '-8388608',             '8388607' ],
    integer     => [ '-2147483648',          '2147483647' ],
    int         => [ '-2147483648',          '2147483647' ],
    int4        => [ '-2147483648',          '2147483647' ],
    serial      => [ '-2147483648',          '2147483647' ],
    bigint      => [ '-9223372036854775808', '9223372036854775807' ],
    int8        => [ '-9223372036854775808', '9223372036854775807' ],
    bigserial   => [ '-9223372036854775808', '9223372036854775807' ],
);
my %DECIMAL  = map { ( $_ => 1 ) } qw(decimal numeric);
my %TEMPORAL = map { ( $_ => 1 ) } (
    'date',                     'time',
    'timetz',                   'datetime',
    'naive_datetime',           'naive_datetime_usec',
    'utc_datetime',             'utc_datetime_usec',
    'timestamp',                'timestamptz',
    'timestamp with time zone', 'timestamp without time zone',
    'time with time zone',      'time without time zone',
    'epoch_datetime'
);
my %BASE_VERIFIED_IDENTITY =
  map { ( $_ => 1 ) } qw(uuid citext boolean bool enum);
my %TIME_DEPENDENT = map { ( $_ => 1 ) } qw(now today tomorrow yesterday);
my %DETERMINISTIC  = map { ( $_ => 1 ) } qw(c posix ucs_basic pg_c_utf8);
my %MYSQL_CHARSETS = map { ( $_ => 1 ) }
  qw(armscii8 ascii big5 binary cp1250 cp1251 cp1256 cp1257 cp850 cp852
  cp866 cp932 dec8 eucjpms euckr gb18030 gb2312 gbk geostd8 greek hebrew hp8 keybcs2 koi8r koi8u latin1
  latin2 latin5 latin7 macce macroman sjis swe7 tis620 ucs2 ujis utf16 utf16le utf32 utf8 utf8mb3 utf8mb4);
my %METADATA = map { ( $_ => 1 ) } qw(verified base_verified unverified);

# Every spelling of an integer type, whatever its width or signedness. The
# ranged spellings above are a subset: the others (64-bit and 128-bit aliases,
# DuckDB unsigned types) are integers that scalar admission compares as
# identities.
my %INTEGER_NAME = map { ( $_ => 1 ) } (
    keys(%INTEGER),
    qw(id int64 serial2 serial4 serial8 hugeint utinyint usmallint uinteger
      ubigint uhugeint)
);

# A declared type name, parsed: {base, params (array), unbounded, invalid,
# collation, class ('text' | 'numeric' | 'identity'), integer, undeclared}.
# integer is true for every integer type: case, surrounding space, a length
# or display-width group and a signed, unsigned or zerofill modifier are
# ignored, so int(11) and bigint unsigned are integer types.
sub classify_type {
    my ( $type, %options ) = @_;
    return { class => 'identity', integer => 0, undeclared => 1, params => [] }
      unless defined($type) && !ref($type);
    my $name = lc("$type");
    $name =~ s/\A\s+|\s+\z//g;
    $name =~ s/\s+(?:character\s+set|charset)\s+[^\s()]+//g;
    my $collation;
    if ( $name =~ s/\s+collate\s+("[^"]*"|`[^`]*`|'[^']*'|[^\s()]+)// ) {
        $collation = $1;
        $collation =~ s/\A["`']|["`']\z//g;
    }
    my ( $params, $unbounded, $invalid ) = ( [], 0, 0 );
    if ( $name =~ /\(([^()]*)\)/ ) {
        my $group = $1;
        if ( $group =~ /\A\s*-?[0-9]+\s*(?:,\s*-?[0-9]+\s*)*\z/ ) {
            $params = [ map { 0 + $_ } map { s/\s+//gr } split /,/, $group ];
        }
        elsif ( $group =~ /\A\s*max\s*\z/ ) {
            $unbounded = 1;
        }
        else {
            $invalid = 1;
        }
    }
    elsif ( $name =~ /[()]/ ) {
        $invalid = 1;
    }
    1 while $name =~ s/\([^()]*\)//;
    $invalid = 1 if $name =~ /[()]/;
    $name =~ s/\s+/ /g;
    $name =~ s/\A\s+|\s+\z//g;
    my %spec = (
        base      => $name,
        params    => $params,
        unbounded => $unbounded,
        invalid   => $invalid,
        defined($collation) ? ( collation => $collation ) : ()
    );

    # 'max' means unbounded only on a text base.
    $spec{invalid} = 1 if $unbounded && !$TEXT{$name};
    my $deterministic =
      !defined($collation)
      ? 1
      : _deterministic_collation( $collation, %options );
    $deterministic = $options{deterministic} ? 1 : 0
      if defined $options{deterministic};
    $spec{class} =
        $spec{invalid} || !$deterministic      ? 'identity'
      : $TEXT{$name}                           ? 'text'
      : ( $INTEGER{$name} || $DECIMAL{$name} ) ? 'numeric'
      :                                          'identity';
    my $integer = $name =~ s/(?:\s+(?:un)?signed|\s+zerofill)+\z//r;
    $spec{integer} = !$spec{invalid} && $INTEGER_NAME{$integer} ? 1 : 0;
    return \%spec;
}

sub _deterministic_collation {
    my ( $collation, %options ) = @_;
    return 1 if $DETERMINISTIC{$collation};
    return 0 unless ( $options{backend} // '' ) eq 'mysql_family';
    return $collation =~ /\A([a-z0-9]+)_(?:nopad_|0900_)?bin\z/
      && $MYSQL_CHARSETS{$1} ? 1 : 0;
}

# The declared column of $field: its parsed type plus its metadata level.
sub column_spec {
    my ( $fields, $field, %options ) = @_;
    my $declared = ref($fields) eq 'HASH' ? $fields->{$field} : undef;
    my %given = ref($declared) eq 'HASH'  ? %$declared : ( type => $declared );
    my $metadata = $given{metadata} // $options{metadata} // 'unverified';
    $metadata = 'unverified' unless $METADATA{$metadata};
    my $spec = classify_type(
        $given{type},
        backend => $given{backend} // $options{backend},
        (
            defined( $given{deterministic} )
            ? ( deterministic => $given{deterministic} )
            : ()
        )
    );
    return { %$spec, metadata => $metadata };
}

# A candidate or expected operand as the exact text the write binds. NULL
# is undef. Native references (JSON booleans, objects) have no canonical
# bound text the evaluator can reproduce: they are refused.
sub _operand_text {
    my ($value) = @_;
    return undef unless defined $value;
    _not_evaluable() if ref $value;
    return "$value";
}

# Step 3: the candidate must be a value the column stores unchanged.
sub _check_stored {
    my ( $column, $actual ) = @_;
    my $base = $column->{base} // '';
    _not_evaluable() if $column->{undeclared} || $column->{invalid};
    _not_evaluable() if $column->{metadata} eq 'unverified';
    if ( $column->{metadata} eq 'base_verified' ) {
        _not_evaluable()
          unless $INTEGER{$base}
          || $TEXT{$base}
          || $CHAR_FAMILY{$base}
          || $BASE_VERIFIED_IDENTITY{$base};
        _not_evaluable() if !$INTEGER{$base} && $actual =~ / \z/;
    }
    my @params = @{ $column->{params} };
    if ( $TEXT{$base} || $CHAR_FAMILY{$base} ) {
        _not_evaluable() if index( $actual, "\0" ) >= 0;
        if (@params) {
            _not_evaluable() if @params > 1;
            _not_evaluable() if length($actual) > $params[0];
        }
    }
    elsif ( $INTEGER{$base} || $DECIMAL{$base} ) {
        my $number = _finite_decimal($actual) or _not_evaluable();
        if ( $INTEGER{$base} ) {
            _not_evaluable() if $number->{fraction_digits};
            my ( $low, $high ) = @{ $INTEGER{$base} };
            _not_evaluable()
              if _order( $number, _finite_decimal($low) ) < 0
              || _order( $number, _finite_decimal($high) ) > 0;
        }
        elsif (@params) {
            _not_evaluable() if @params > 2;
            my ( $precision, $scale ) = ( @params, 0 );
            _not_evaluable()
              if $precision < 1 || $scale < 0 || $scale > $precision;
            _not_evaluable()
              if $number->{fraction_digits} > $scale
              || $number->{integer_digits}->bcmp( $precision - $scale ) > 0;
        }
    }
    elsif ( $column->{metadata} eq 'verified' && @params ) {

        # timestamp(0), time(3), float(24), bit(4) transform the stored value.
        _not_evaluable();
    }
    if ( $TEMPORAL{$base} ) {
        my $input = lc($actual);
        $input =~ s/\A\s+|\s+\z//g;
        _not_evaluable() if $TIME_DEPENDENT{$input};
    }
    return;
}

# Steps 4-8 for one comparison with a non-NULL expected operand.
sub _decide {
    my ( $column, $kind, $actual, $expected ) = @_;
    my $base  = $column->{base} // '';
    my $class = $column->{metadata} eq 'base_verified'
      && !$INTEGER{$base} ? 'identity' : $column->{class};
    if ( $class eq 'text' ) {
        _not_evaluable() if index( $expected, "\0" ) >= 0;
        _not_evaluable() unless $kind eq 'eq' || $kind eq 'ne';
        my $same = _bytes($actual) eq _bytes($expected);
        return ( $kind eq 'eq' ? $same : !$same ) ? 'true' : 'false';
    }
    if ( $class eq 'numeric' ) {
        my $left       = _finite_decimal($actual)   or _not_evaluable();
        my $right      = _finite_decimal($expected) or _not_evaluable();
        my $comparison = _order( $left, $right );
        my $match      = {
            eq  => $comparison == 0,
            ne  => $comparison != 0,
            gt  => $comparison > 0,
            gte => $comparison >= 0,
            lt  => $comparison < 0,
            lte => $comparison <= 0,
        }->{$kind};
        return $match ? 'true' : 'false';
    }

    # identity: only byte-identical operands are decided.
    _not_evaluable()
      unless ( $kind eq 'eq' || $kind eq 'ne' )
      && _bytes($actual) eq _bytes($expected);
    return $kind eq 'eq' ? 'true' : 'false';
}

sub _bytes { my ($text) = @_; return Encode::encode( 'UTF-8', $text ); }

# A finite ASCII decimal (optional ASCII whitespace, sign, digits with an
# optional point, an exponent of any size), exactly: {sign, digits (no
# leading or trailing zeros), point (BigInt: digits before the point),
# integer_digits (BigInt), fraction_digits}. Anything else is undef; no
# platform number parsing is used.
sub _finite_decimal {
    my ($value) = @_;
    return undef unless defined($value) && !ref($value);
    return undef
      unless "$value" =~
/\A[ \t\r\n\f\x0b]*([+-]?)(?:([0-9]+)(?:\.([0-9]*))?|\.([0-9]+))(?:[eE]([+-]?[0-9]+))?[ \t\r\n\f\x0b]*\z/;
    my ( $sign, $whole, $fraction, $leading_fraction, $exponent ) =
      ( $1, $2 // '', $3, $4, $5 );
    $fraction = $leading_fraction // $fraction // '';
    my $digits = $whole . $fraction;

    # Host BigInt rounding defaults must not affect policy decisions.
    local $Math::BigInt::accuracy;
    local $Math::BigInt::precision;
    my $point = Math::BigInt->new( $exponent // '0' )->badd( length($whole) );
    $digits =~ /\A(0*)/;
    $point->bsub( length($1) );
    $digits =~ s/\A0+//;
    $digits =~ s/0+\z//;
    return {
        sign            => 0,
        digits          => '',
        point           => Math::BigInt->bzero,
        integer_digits  => Math::BigInt->bzero,
        fraction_digits => 0
      }
      unless length $digits;
    my $integer_digits  = $point->is_pos ? $point->copy : Math::BigInt->bzero;
    my $fraction_digits = Math::BigInt->new( length($digits) )->bsub($point);
    $fraction_digits = Math::BigInt->bzero if $fraction_digits->is_neg;

    # A fraction this long is never stored unchanged by any declared scale.
    return {
        sign            => $sign eq '-' ? -1 : 1,
        digits          => $digits,
        point           => $point,
        integer_digits  => $integer_digits,
        fraction_digits => $fraction_digits->bcmp(1_000_000) > 0
        ? 1_000_000
        : $fraction_digits->numify
    };
}

# Exact decimal order of two parsed finite decimals.
sub _order {
    my ( $left, $right ) = @_;
    return $left->{sign} <=> $right->{sign} if $left->{sign} != $right->{sign};
    return 0 unless $left->{sign};
    local $Math::BigInt::accuracy;
    local $Math::BigInt::precision;
    my $order = $left->{point}->bcmp( $right->{point} );
    unless ($order) {
        my $length =
            length( $left->{digits} ) > length( $right->{digits} )
          ? length( $left->{digits} )
          : length( $right->{digits} );
        $order =
          ( $left->{digits}
              . ( '0' x ( $length - length( $left->{digits} ) ) ) )
          cmp ( $right->{digits}
              . ( '0' x ( $length - length( $right->{digits} ) ) ) );
    }
    return $left->{sign} * $order;
}

sub _negate {
    return $_[0] eq 'unknown' ? 'unknown' : $_[0] eq 'true' ? 'false' : 'true';
}

sub _predicate_value {
    my ($expression) = @_;
    return $expression
      unless blessed($expression) && $expression->isa('Selecto::Expression');
    return {
        kind      => $expression->kind,
        arguments => [
            map {
                ref($_) eq 'ARRAY'
                  ? [ map { _predicate_value($_) } @$_ ]
                  : _predicate_value($_)
            } @{ $expression->arguments }
        ],
    };
}

sub _unsupported {
    Selecto::Error->throw( 'query_rule_unsupported_predicate',
        'predicate is outside the portable write subset' );
}

sub _not_evaluable {
    my ($field) = @_;
    Selecto::Error->throw(
        'query_rule_not_evaluable',
        defined($field)
        ? "query rule requires insert field $field"
        : 'query rule cannot be evaluated against insert candidate',
        defined($field) ? { field => $field, missing_fields => [$field] } : {},
    );
}

1;

__END__

=head1 NAME

Selecto::QueryEnforcement - query-derived evidence that guards a later write

=head1 DESCRIPTION

Captures the predicate of a governed query so that
L<Selecto::Engine/enforce_query> can require it again, in the same statement,
when a write executes. For inserts it evaluates the candidate row against the
captured rule with SQL three-valued logic, by each field's declared type
(query_enforced_scalar v2): exact UTF-8 bytes for text, exact decimals for
numbers, byte identity otherwise; whatever it cannot decide raises
C<query_rule_not_evaluable> for the verified-storage check.

This module is an internal part of the L<Selecto> distribution. Its interface
may change without notice; applications should use the public entry points
listed in L<Selecto>.

=head1 SEE ALSO

L<Selecto>, L<Selecto::Engine>, L<Selecto::Write>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
