package Selecto::Query;

use Selecto::DieScope ();
use 5.034;
use strict;
use warnings;
use Hash::Util::FieldHash qw(fieldhash);
use Scalar::Util          qw(blessed reftype);
use Storable              qw(dclone);
use DateTime::TimeZone    ();
use Selecto::Error        ();
use Selecto::AsOf         ();
use Selecto::Expression   ();
use Selecto::Identifier   ();
use Selecto::QueryBinding ();
use Selecto::PathAliases  ();

my %BUILD_KEYS = map { $_ => 1 } qw(
  selections predicate groups grouping_mode grouping_sets orders limit_value offset_value applied_query_library
  set_operations ctes lateral_joins json_rowsets array_rowsets members timezone as_of row_lock
  retarget values_sources subqueries function_laterals joined counts
);

our $RECURSION_DEPTH_COLUMN = 'selecto_depth';

sub new {
    my ( $class, %args ) = @_;
    return $class->_build( \%args, 0 );
}

# The set operations that queries hold. No code modifies them and callers only
# see copies, so each added operand is checked and copied once and not again by
# every query built from that one.
fieldhash my %CHECKED_OPERATION;

sub _checked_operation {
    my ($given) = @_;
    my $operation = {
        operation => "$given->{operation}",
        all       => $given->{all} ? 1 : 0,
        query     => $given->{query},
        ( defined( $given->{domain} ) ? ( domain => $given->{domain} ) : () ),
    };
    $CHECKED_OPERATION{$operation} = 1;
    return $operation;
}

# $share_library: the applied query library comes from an existing query's own
# private copy (see _copy), which no code modifies in place, so the new query
# may hold the same copy. Input from callers is always deep-copied.
sub _build {
    my ( $class, $given, $share_library ) = @_;
    my %args    = %$given;
    my @unknown = sort grep { !$BUILD_KEYS{$_} } keys %args;
    Selecto::Error->throw(
        'invalid_query',
        'query state contains unsupported keys',
        { keys => \@unknown },
    ) if @unknown;
    for my $order ( @{ $args{orders} // [] } ) {
        Selecto::Error->throw( 'invalid_query',
            'order entries must contain a field and direction' )
          unless ref($order) eq 'ARRAY' && @$order == 2;
        my $direction = defined( $order->[1] ) ? lc("$order->[1]") : 'asc';
        Selecto::Error->throw( 'invalid_query',
            'order direction must be asc, desc, asc_nulls_first, asc_nulls_last, desc_nulls_first, or desc_nulls_last' )
          unless $direction =~ /\A(?:asc|desc)(?:_nulls_(?:first|last))?\z/;
    }
    my $grouping_mode = $args{grouping_mode} // 'plain';
    Selecto::Error->throw( 'invalid_query',
        'grouping mode must be plain, rollup, cube or grouping_sets' )
      unless $grouping_mode =~ /\A(?:plain|rollup|cube|grouping_sets)\z/;
    my $grouping_sets = _grouping_sets( $grouping_mode, $args{groups} // [],
        $args{grouping_sets} );
    my $set_operations = $args{set_operations} // [];
    Selecto::Error->throw( 'invalid_query', 'set operations must be an array' )
      unless ref($set_operations) eq 'ARRAY';
    for my $operation (@$set_operations) {
        Selecto::Error->throw( 'invalid_query',
            'set operation must be an object' )
          unless ref($operation) eq 'HASH';
        next if $CHECKED_OPERATION{$operation};
        my @unknown_operation_keys =
          sort grep { !/\A(?:operation|all|query|domain)\z/ } keys %$operation;
        Selecto::Error->throw(
            'invalid_query',
            'set operation contains unsupported keys',
            { keys => \@unknown_operation_keys },
        ) if @unknown_operation_keys;
        Selecto::Error->throw( 'invalid_query', 'unsupported set operation' )
          unless ( $operation->{operation} // '' ) =~
          /\A(?:union|intersect|except)\z/;
        Selecto::Error->throw( 'invalid_query',
            'set operation requires a query' )
          unless blessed( $operation->{query} )
          && $operation->{query}->isa(__PACKAGE__);
        Selecto::Error->throw( 'invalid_query',
            'set operation domain must be a Selecto domain' )
          if defined( $operation->{domain} )
          && !( blessed( $operation->{domain} )
            && $operation->{domain}->isa('Selecto::Domain') );
        Selecto::Error->throw( 'invalid_query',
            'set operation all option must be boolean' )
          if exists( $operation->{all} ) && ref( $operation->{all} );
        Selecto::Error->throw( 'invalid_query',
            'set operands cannot carry outer ordering or pagination',
          )
          if @{ $operation->{query}->orders }
          || defined( $operation->{query}->limit_value )
          || defined( $operation->{query}->offset_value );
    }
    my $ctes          = $args{ctes}          // [];
    my $lateral_joins = $args{lateral_joins} // [];
    my $json_rowsets  = $args{json_rowsets}  // [];
    my $array_rowsets = $args{array_rowsets} // [];
    my $members       = $args{members}       // [];
    Selecto::Error->throw( 'invalid_query',
        'query members must be an array of names' )
      unless ref($members) eq 'ARRAY' && !grep { !defined($_) || ref($_) }
      @$members;
    my $timezone = $args{timezone};
    my $row_lock = $args{row_lock};
    Selecto::Error->throw( 'invalid_query', 'row lock must be share or update' )
      if defined($row_lock)
      && ( ref($row_lock) || $row_lock !~ /\A(?:share|update)\z/ );
    Selecto::Error->throw( 'invalid_query',
        'timezone must be a valid IANA timezone name' )
      if defined($timezone)
      && ( ref($timezone) || !DateTime::TimeZone->is_valid_name("$timezone") );
    my $retarget =
      defined( $args{retarget} ) ? _retarget_spec( $args{retarget} ) : undef;
    Selecto::Error->throw( 'invalid_query', 'CTEs must be an array' )
      unless ref($ctes) eq 'ARRAY';
    Selecto::Error->throw( 'invalid_query', 'lateral joins must be an array' )
      unless ref($lateral_joins) eq 'ARRAY';
    Selecto::Error->throw( 'invalid_query', 'JSON rowsets must be an array' )
      unless ref($json_rowsets) eq 'ARRAY';
    Selecto::Error->throw( 'invalid_query', 'array rowsets must be an array' )
      unless ref($array_rowsets) eq 'ARRAY';
    Selecto::Error->throw( 'invalid_query',
        'advanced query source entries must be objects' )
      if grep { ref($_) ne 'HASH' }
      ( @$ctes, @$lateral_joins, @$json_rowsets, @$array_rowsets );
    my %extra;

    for my $key (qw(values_sources subqueries function_laterals)) {
        my $plans = $args{$key} // [];
        Selecto::Error->throw( 'invalid_query',
            'query source plans must be an array of objects' )
          unless ref($plans) eq 'ARRAY' && !grep { ref($_) ne 'HASH' } @$plans;
        if ( $key ne 'subqueries' && ( @$plans || tied(@$plans) ) ) {
            require Selecto::Domain::QueryContract;
            $plans = Selecto::Domain::QueryContract->copy_declaration(
                { plans => $plans } )->{plans};
        }
        $extra{$key} = @$plans ? [ map { _clone_source_plan($_) } @$plans ] : [];
    }

    # Only a query that has them carries these two, so that every other query
    # keeps its size under the limits of nodes and bytes.
    $extra{joined} = [ @{ $args{joined} } ] if @{ $args{joined} // [] };
    $extra{counts} = $args{counts} if defined $args{counts};
    return bless {
        %extra,
        selections    => [ @{ $args{selections} // [] } ],
        predicate     => $args{predicate},
        groups        => [ @{ $args{groups} // [] } ],
        grouping_mode => $grouping_mode,
        grouping_sets => $grouping_sets,
        orders        => [ map { [@$_] } @{ $args{orders} // [] } ],
        limit_value   => defined( $args{limit_value} )
        ? _nonnegative( $args{limit_value}, 'limit' )
        : undef,
        offset_value => defined( $args{offset_value} )
        ? _nonnegative( $args{offset_value}, 'offset' )
        : undef,
        set_operations => [
            map {
                $CHECKED_OPERATION{$_} ? $_ : _checked_operation($_)
            } @$set_operations
        ],
        ctes          => [ map { _clone_cte_spec($_) } @$ctes ],
        lateral_joins => [ map { _clone_lateral_spec($_) } @$lateral_joins ],
        json_rowsets  => [ map { _clone_json_rowset_spec($_) } @$json_rowsets ],
        array_rowsets => [
            map {
                { %$_ }
            } @$array_rowsets
        ],
        members => [ map { "$_" } @$members ],
        as_of   => defined( $args{as_of} )
        ? Selecto::AsOf->validate( $args{as_of} )
        : undef,
        timezone              => defined($timezone) ? "$timezone" : undef,
        row_lock              => $row_lock,
        retarget              => $retarget,
        applied_query_library => $share_library ? $args{applied_query_library}
        : dclone(
            $args{applied_query_library} // {
                segments    => [],
                projections => [],
                projection  => undef,
                ordering    => undef,
                views       => [],
            }
        ),
    }, $class;
}

# An expression as given, with its callbacks called, or the field of that name.
sub _expression {
    my ( $self, $value ) = @_;
    return blessed($value) && $value->isa('Selecto::Expression')
      ? Selecto::Expression->_with_called_sources( $value, $self )
      : Selecto::Expression->field($value);
}

sub select {
    my ( $self, @values ) = @_;
    $self->_ensure_pre_set_mutation('select');
    Selecto::Error->throw(
        'raw_sql_forbidden',
        'raw SQL is not a governed selection',
        { path => [] }
      )
      if @values == 1
      && ref( $values[0] ) eq 'ARRAY'
      && @{ $values[0] }
      && !ref( $values[0][0] )
      && defined( $values[0][0] )
      && $values[0][0] eq 'raw_sql';
    @values = @{ $values[0] } if @values == 1 && ref( $values[0] ) eq 'ARRAY';
    my @expressions = map { $self->_expression($_) } @values;
    return $self->_copy(
        selections => [ @{ $self->{selections} }, @expressions ] );
}

# The domain owns the relation graph. Declared associations and query members
# use their existing governed APIs; caller-created relation overrides do not.
sub join {
    my ( $self, $name, @options ) = @_;
    $self->_ensure_pre_set_mutation('join');
    Selecto::Error->throw(
        'ad_hoc_join_forbidden',
        'ad-hoc joins are outside the configured domain',
        { path => [] }
    ) if @options;
    _source_name( $name, 'declared join' );
    my $owner = Selecto::QueryBinding->owner($self);
    Selecto::Error->throw( 'ad_hoc_join_forbidden',
        'join must name a declared association' )
      unless $owner;
    my $association = $owner->domain->resolve_association($name)->{association};

    # A declared join participates even when no selected field needs it.
    return $self->_copy(
        predicate => defined( $self->{predicate} )
        ? Selecto::Expression->all(
            $self->{predicate},
            Selecto::Expression->any(
                Selecto::Expression->is_null(
                    "$name." . $association->related_key
                ),
                Selecto::Expression->not_null(
                    "$name." . $association->related_key
                )
            )
          )
        : Selecto::Expression->any(
            Selecto::Expression->is_null(
                "$name." . $association->related_key
            ),
            Selecto::Expression->not_null(
                "$name." . $association->related_key
            )
        )
    );
}

sub where {
    my ( $self, @expressions ) = @_;
    $self->_ensure_pre_set_mutation('where');
    return $self unless @expressions;
    return $self
      if @expressions == 1
      && ref( $expressions[0] ) eq 'ARRAY'
      && !@{ $expressions[0] };
    Selecto::Error->throw( 'invalid_query', 'where expects one expression' )
      unless @expressions == 1
      && blessed( $expressions[0] )
      && $expressions[0]->isa('Selecto::Expression');
    my $expression =
      Selecto::Expression->_with_called_sources( $expressions[0], $self );
    my @nested = Selecto::Expression->quantified_sources($expression);
    Selecto::QueryBinding->guard_nested( $self, @nested ) if @nested;
    return $self->_copy(
          predicate => defined( $self->{predicate} )
        ? Selecto::Expression->all( $self->{predicate}, $expression )
        : $expression
    );
}

sub replace_where {
    my ( $self, @expressions ) = @_;
    $self->_ensure_pre_set_mutation('replace_where');
    return $self->clear_where->where(@expressions);
}

sub clear_where {
    my ($self) = @_;
    $self->_ensure_pre_set_mutation('clear_where');
    return $self->_copy( predicate => undef );
}

sub clear_selections {
    my ($self) = @_;
    return $self->replace_selections;
}

sub group_by {
    my ( $self, @fields ) = @_;
    $self->_ensure_pre_set_mutation('group_by');
    @fields = @{ $fields[0] } if @fields == 1 && ref( $fields[0] ) eq 'ARRAY';
    return $self->_copy(
        groups => [
            map { $self->_expression($_) } @fields
        ],
        grouping_mode => 'plain',
        grouping_sets => undef
    );
}

sub group_by_rollup {
    my ( $self, @fields ) = @_;
    $self->_ensure_pre_set_mutation('group_by_rollup');
    @fields = @{ $fields[0] } if @fields == 1 && ref( $fields[0] ) eq 'ARRAY';
    Selecto::Error->throw( 'invalid_query',
        'rollup requires at least one grouping expression' )
      unless @fields;
    return $self->_copy(
        groups => [
            map { $self->_expression($_) } @fields
        ],
        grouping_mode => 'rollup',
        grouping_sets => undef
    );
}

sub group_by_cube {
    my ( $self, @fields ) = @_;
    $self->_ensure_pre_set_mutation('group_by_cube');
    @fields = @{ $fields[0] } if @fields == 1 && ref( $fields[0] ) eq 'ARRAY';
    Selecto::Error->throw( 'invalid_query',
        'cube requires at least one grouping expression' )
      unless @fields;
    return $self->_copy(
        groups => [
            map { $self->_expression($_) } @fields
        ],
        grouping_mode => 'cube',
        grouping_sets => undef
    );
}

# Each argument is one grouping set: an array of fields or expressions, where
# an empty array is the grand total. The dimensions are the distinct
# expressions of all sets, in the order they first appear.
sub group_by_grouping_sets {
    my ( $self, @sets ) = @_;
    $self->_ensure_pre_set_mutation('group_by_grouping_sets');
    Selecto::Error->throw( 'invalid_query',
        'grouping sets must be arrays of grouping expressions' )
      if !@sets || grep { ref($_) ne 'ARRAY' } @sets;
    require Selecto::SQL;
    my ( @groups, %position, @indexes );
    for my $set (@sets) {
        my ( @members, %in_set );
        for my $field (@$set) {
            my $expression = $self->_expression($field);
            my $key = Selecto::SQL::_expression_key($expression);
            if ( !exists $position{$key} ) {
                $position{$key} = @groups;
                push @groups, $expression;
            }
            Selecto::Error->throw( 'invalid_query',
                'a grouping set names a dimension twice' )
              if $in_set{$key}++;
            push @members, $position{$key};
        }
        push @indexes, \@members;
    }
    return $self->_copy(
        groups        => \@groups,
        grouping_mode => 'grouping_sets',
        grouping_sets => \@indexes
    );
}

our $MAX_CUBE_DIMENSIONS = 8;
our $MAX_GROUPING_SETS   = 64;

# The stored grouping sets of a grouping_sets query, checked: each set is a
# list of distinct positions in groups, every dimension is used, and no set
# repeats. Other modes carry none.
sub _grouping_sets {
    my ( $mode, $groups, $sets ) = @_;
    if ( $mode ne 'grouping_sets' ) {
        Selecto::Error->throw( 'invalid_query',
            'grouping sets require the grouping_sets mode' )
          if defined $sets;
        Selecto::Error->throw( 'invalid_query',
            "cube takes at most $MAX_CUBE_DIMENSIONS dimensions" )
          if $mode eq 'cube' && @$groups > $MAX_CUBE_DIMENSIONS;
        return undef;
    }
    Selecto::Error->throw( 'invalid_query',
"grouping sets must be 1 to $MAX_GROUPING_SETS arrays of dimension positions"
      )
      unless ref($sets) eq 'ARRAY'
      && @$sets
      && @$sets <= $MAX_GROUPING_SETS
      && @$groups;
    my ( %used, %seen, @checked );
    for my $set (@$sets) {
        my %members;
        Selecto::Error->throw( 'invalid_query',
            'a grouping set must list distinct dimension positions' )
          unless ref($set) eq 'ARRAY' && !grep {
                !defined($_)
              || ref($_)
              || !/\A\d+\z/
              || $_ > $#$groups
              || $members{$_}++
          } @$set;
        Selecto::Error->throw( 'invalid_query',
            'grouping sets must be distinct' )
          if $seen{ CORE::join( ',', sort { $a <=> $b } @$set ) }++;
        $used{$_} = 1 for @$set;
        push @checked, [ map { 0 + $_ } @$set ];
    }
    Selecto::Error->throw( 'invalid_query',
        'every grouping dimension must appear in a grouping set' )
      unless keys(%used) == @$groups;
    return \@checked;
}

# The grouping sets this query produces, each as a list of positions in
# groups: the prefixes of a rollup from longest to the grand total, every
# subset of a cube, or the declared sets. A plain query has its one set.
sub grouping_set_positions {
    my ($self) = @_;
    my $last   = $#{ $self->{groups} };
    my $mode   = $self->{grouping_mode};
    return [ map { [@$_] } @{ $self->{grouping_sets} } ]
      if $mode eq 'grouping_sets';
    return [ map { [ 0 .. $_ - 1 ] } reverse 0 .. $last + 1 ]
      if $mode eq 'rollup';
    if ( $mode eq 'cube' ) {
        my $count = $last + 1;

       # Most detailed first; within a size, earlier dimensions are kept longer.
        my @masks = sort {
            ( sprintf( '%b', $b ) =~ tr/1// )
              <=> ( sprintf( '%b', $a ) =~ tr/1// )
              || $b <=> $a
        } 0 .. ( 1 << $count ) - 1;
        return [
            map {
                my $mask = $_;
                [ grep { $mask & ( 1 << ( $count - 1 - $_ ) ) } 0 .. $last ]
            } @masks
        ];
    }
    return [ [ 0 .. $last ] ];
}

sub order_by {
    my ( $self, $field, $direction ) = @_;
    $direction = defined($direction) ? lc("$direction") : 'asc';
    Selecto::Error->throw( 'invalid_query',
        'order direction must be asc, desc, asc_nulls_first, asc_nulls_last, desc_nulls_first, or desc_nulls_last' )
      unless $direction =~ /\A(?:asc|desc)(?:_nulls_(?:first|last))?\z/;
    my $expression = $self->_expression($field);
    return $self->_copy(
        orders => [ @{ $self->{orders} }, [ $expression, $direction ] ] );
}

sub replace_selections {
    my ( $self, @values ) = @_;
    $self->_ensure_pre_set_mutation('replace_selections');
    return $self->_copy( selections => [] )->select(@values);
}

sub replace_orders {
    my ( $self, $orders ) = @_;
    Selecto::Error->throw( 'invalid_query', 'orders must be an array' )
      unless ref($orders) eq 'ARRAY';
    my $query = $self->_copy( orders => [] );
    for my $order (@$orders) {
        Selecto::Error->throw( 'invalid_query',
            'order entries must contain a field and direction' )
          unless ref($order) eq 'ARRAY' && @$order == 2;
        $query = $query->order_by( $order->[0], $order->[1] );
    }
    return $query;
}

# Moves the row grain to the relation at an association path from the domain
# root. The current predicate becomes the retarget context: the query returns
# target rows reachable from a root row that satisfies it. Root-shaped state
# (selections, grouping, ordering, pagination) is cleared for the new grain;
# what follows the retarget resolves against the target relation.
sub retarget {
    my ( $self, $path, %options ) = @_;
    $self->_ensure_pre_set_mutation('retarget');
    my @unknown = sort grep { $_ ne 'strategy' } keys %options;
    Selecto::Error->throw(
        'invalid_query',
        'retarget contains unsupported options',
        { keys => \@unknown },
    ) if @unknown;
    Selecto::Error->throw( 'invalid_query',
        'a query can be retargeted only once' )
      if defined $self->{retarget};
    Selecto::Error->throw( 'invalid_query',
        'retarget cannot be applied to a row-locked query' )
      if defined $self->{row_lock};
    Selecto::Error->throw(
        'invalid_query',
        'retarget must precede CTEs, lateral joins, rowsets, and query members',
      )
      if @{ $self->{ctes} }
      || @{ $self->{lateral_joins} }
      || @{ $self->{json_rowsets} }
      || @{ $self->{array_rowsets} }
      || @{ $self->{members} };
    return $self->_copy(
        retarget => {
            path     => $path,
            strategy => $options{strategy} // 'in',
            context  => $self->{predicate},
        },
        predicate     => undef,
        selections    => [],
        groups        => [],
        joined        => [],
        counts        => undef,
        grouping_mode => 'plain',
        grouping_sets => undef,
        orders        => [],
        limit_value   => undef,
        offset_value  => undef,
    );
}

sub _retarget_spec {
    my ($spec) = @_;
    Selecto::Error->throw( 'invalid_query', 'retarget must be an object' )
      unless ref($spec) eq 'HASH';
    my @unknown = sort grep { !/\A(?:path|strategy|context)\z/ } keys %$spec;
    Selecto::Error->throw(
        'invalid_query',
        'retarget contains unsupported keys',
        { keys => \@unknown },
    ) if @unknown;
    my $path = $spec->{path};
    Selecto::Error->throw( 'invalid_query',
        'retarget path must be an association path' )
      unless defined($path)
      && !ref($path)
      && "$path" =~ /\A[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*\z/;
    my $strategy = $spec->{strategy} // 'in';
    Selecto::Error->throw( 'invalid_query',
        'retarget strategy must be in or exists' )
      unless !ref($strategy) && ( $strategy eq 'in' || $strategy eq 'exists' );
    my $context = $spec->{context};
    Selecto::Error->throw( 'invalid_query',
        'retarget context must be an expression' )
      if defined($context)
      && !( blessed($context) && $context->isa('Selecto::Expression') );
    return { path => "$path", strategy => "$strategy", context => $context };
}

sub union {
    my ( $self, @operand ) = @_;
    return $self->_set_operation( 'union', @operand );
}

sub union_all {
    my ( $self, @operand ) = @_;
    return $self->_set_operation( 'union', @operand, all => 1 );
}

sub intersect {
    my ( $self, @operand ) = @_;
    return $self->_set_operation( 'intersect', @operand );
}

sub except {
    my ( $self, @operand ) = @_;
    return $self->_set_operation( 'except', @operand );
}

# The operand is a query on this query's own domain, or a source of its own:
# a domain and its query, or a callback returning a configured query.
sub _set_operation {
    my ( $self, $operation, @operand ) = @_;
    my ( $domain, $query, %opts );
    if (
        ref( $operand[0] ) eq 'CODE'
        || ( blessed( $operand[0] ) && $operand[0]->isa('Selecto::Domain') )
      )
    {
        Selecto::QueryBinding->guard_source( $self, 'ad_hoc_source_forbidden' );
        ( $domain, $query, %opts ) =
          $self->_operand_source( "$operation operand", $self, @operand );
    }
    else { ( $query, %opts ) = @operand }
    my @unknown = sort grep { $_ ne 'all' } keys %opts;
    Selecto::Error->throw(
        'invalid_query',
        'set operation contains unsupported options',
        { keys => \@unknown },
    ) if @unknown;
    Selecto::Error->throw( 'invalid_query',
        'set operation requires a Selecto query' )
      unless blessed($query) && $query->isa(__PACKAGE__);
    Selecto::Error->throw( 'invalid_query',
        'set operands cannot carry outer ordering or pagination',
      )
      if @{ $query->orders }
      || defined( $query->limit_value )
      || defined( $query->offset_value );
    Selecto::Error->throw( 'invalid_query',
        'set operation all option must be boolean' )
      if exists( $opts{all} ) && ref( $opts{all} );
    Selecto::Error->throw( 'invalid_query',
        'row locks cannot be combined with set operations' )
      if defined( $self->{row_lock} ) || defined( $query->row_lock );
    Selecto::QueryBinding->compose( $self, $query ) unless defined $domain;
    return $self->_copy(
        set_operations => [
            @{ $self->{set_operations} },
            {
                operation => $operation,
                all       => $opts{all} ? 1 : 0,
                query     => $query,
                ( defined($domain) ? ( domain => $domain ) : () ),
            },
        ]
    );
}

# Reads the source of a set operand or quantified subquery from the front of
# @source and returns its governed domain and query, then what is left. $left
# is the query it joins, when that is known. A strict query cannot become an
# ad hoc source.
sub _operand_source {
    my ( $class, $label, $left, $domain, @source ) = @_;
    my $query;
    if ( ref($domain) eq 'CODE' ) {
        ( $domain, $query ) = _callback_source( $label, $left, $domain );
    }
    else { $query = shift @source }
    $query = _domain_query( $domain, $query, $label );
    Selecto::QueryBinding->guard_source( $query, 'ad_hoc_source_forbidden' );
    $domain = Selecto::QueryBinding->source_domain( $left, $domain, $query,
        $label );
    return ( $domain, $query, @source );
}

# Calls back for a configured query and returns its read domain and the query.
sub _callback_source {
    my ( $label, $left, $callback ) = @_;
    my $owner =
      defined($left) ? Selecto::QueryBinding->owner($left) : undef;
    $owner->assert_domain_identity if $owner;
    my $query       = Selecto::DieScope::host( $callback, $owner );
    my $child_owner = blessed($query) && UNIVERSAL::isa( $query, __PACKAGE__ )
      ? Selecto::QueryBinding->owner($query)
      : undef;
    Selecto::Error->throw( 'invalid_query',
        "$label callback must return a configured Selecto query" )
      unless $child_owner;
    $owner->assert_domain_identity if $owner;
    return ( $child_owner->read_domain, $query );
}

sub with_cte {
    my ( $self, $name, $domain, @rest ) = @_;
    my ( $query, %opts );
    if ( ref($domain) eq 'CODE' ) { %opts = @rest }
    else                          { ( $query, %opts ) = @rest }
    $self->_ensure_pre_set_mutation('with_cte');
    return $self->with_member( $name, group => 'ctes' ) unless defined $domain;
    Selecto::QueryBinding->guard_source( $self, 'ad_hoc_source_forbidden' );
    ( $domain, $query ) = _callback_source( 'CTE', $self, $domain )
      if ref($domain) eq 'CODE';
    _known_options( \%opts, [qw(columns join depends_on)], 'CTE' );
    _source_name( $name, 'CTE' );
    $query = _domain_query( $domain, $query, 'CTE' );
    $domain = Selecto::QueryBinding->source_domain( $self, $domain, $query,
        "with_cte $name" );
    if ( defined( $opts{join} ) ) { _unique_source_name( $self, $name ) }
    else {
        Selecto::Error->throw( 'invalid_query', "duplicate CTE source $name" )
          if grep { $_->{name} eq $name }
          ( @{ $self->{ctes} }, @{ $self->{values_sources} } );
    }
    my $columns = $opts{columns} // _query_columns($query);
    _columns( $columns, 'CTE' );
    my $join =
      defined( $opts{join} )
      ? _join_spec( $opts{join}, $columns, 'CTE' )
      : undef;
    my $dependencies = $opts{depends_on} // [];
    $dependencies = [$dependencies] unless ref($dependencies) eq 'ARRAY';
    my %available = map { $_->{name} => 1 } @{ $self->{ctes} };
    for my $dependency (@$dependencies) {
        _source_name( $dependency, 'CTE dependency' );
        Selecto::Error->throw( 'invalid_query',
            "missing CTE dependency $dependency" )
          unless $available{$dependency};
    }
    return $self->_copy(
        ctes => [
            @{ $self->{ctes} },
            {
                name         => "$name",
                recursive    => 0,
                domain       => $domain,
                query        => $query,
                columns      => [@$columns],
                join         => $join,
                dependencies => [ map { "$_" } @$dependencies ],
            }
        ]
    );
}

sub with_recursive_cte {
    my ( $self, $name, $domain, $anchor, $recursive, %opts ) = @_;
    $self->_ensure_pre_set_mutation('with_recursive_cte');
    Selecto::QueryBinding->guard_source( $self, 'ad_hoc_source_forbidden' );
    _known_options(
        \%opts,
        [qw(columns join recursive_join max_depth)],
        'recursive CTE'
    );
    my $max_depth = $opts{max_depth};
    Selecto::Error->throw( 'invalid_query',
        'recursive CTE max_depth must be a positive integer' )
      if defined($max_depth)
      && ( ref($max_depth) || "$max_depth" !~ /\A[1-9][0-9]*\z/ );
    _source_name( $name, 'recursive CTE' );
    $anchor = _domain_query( $domain, $anchor, 'recursive CTE anchor' );
    $recursive =
      _domain_query( $domain, $recursive, 'recursive CTE member' );
    Selecto::QueryBinding->guard_nested( $self,
        map { [ $domain, $_, "with_recursive_cte $name" ] } $anchor, $recursive );
    $domain =
      Selecto::QueryBinding->recursive_domain( $self, $domain, $anchor,
        $recursive, "with_recursive_cte $name" );
    _unique_source_name( $self, $name );
    my $columns = $opts{columns} // _query_columns($anchor);
    _columns( $columns, 'recursive CTE' );

    if ( defined $max_depth ) {

        # A bounded recursion carries its level in a reserved trailing column:
        # 1 in the anchor, previous level + 1 in the step, and the step join
        # stops at max_depth. The SQL layer renders it without value
        # expressions so every recursive-CTE dialect supports it.
        Selecto::Error->throw( 'invalid_query',
            "recursive CTE column $RECURSION_DEPTH_COLUMN is reserved" )
          if grep { $_ eq $RECURSION_DEPTH_COLUMN } @$columns;
        $columns = [ @$columns, $RECURSION_DEPTH_COLUMN ];
        $anchor  = $anchor->_copy(
            selections => [
                @{ $anchor->selections },
                Selecto::Expression->new( 'recursion_depth', 'seed' )
                  ->as($RECURSION_DEPTH_COLUMN)
            ]
        );
        $recursive = $recursive->_copy(
            selections => [
                @{ $recursive->selections },
                Selecto::Expression->new( 'recursion_depth', 'step' )
                  ->as($RECURSION_DEPTH_COLUMN)
            ]
        );
    }
    my $join = _join_spec( $opts{join}, $columns, 'recursive CTE' );
    my $recursive_join =
      _join_spec( $opts{recursive_join}, $columns, 'recursive CTE member' );
    Selecto::Error->throw( 'invalid_query',
        'recursive CTE member join must be inner' )
      unless $recursive_join->{type} eq 'inner';
    return $self->_copy(
        ctes => [
            @{ $self->{ctes} },
            {
                name            => "$name",
                recursive       => 1,
                domain          => $domain,
                anchor          => $anchor,
                recursive_query => $recursive,
                columns         => [@$columns],
                join            => $join,
                recursive_join  => $recursive_join,
                (
                    defined($max_depth)
                    ? (
                        max_depth    => 0 + $max_depth,
                        depth_column => $RECURSION_DEPTH_COLUMN
                      )
                    : ()
                ),
                dependencies => [],
            }
        ]
    );
}

sub lateral_join {
    my ( $self, $name, $domain, $query, %opts ) = @_;
    $self->_ensure_pre_set_mutation('lateral_join');
    Selecto::QueryBinding->guard_source( $self, 'ad_hoc_source_forbidden' );
    _known_options( \%opts, [qw(columns correlations type)], 'lateral join' );
    _source_name( $name, 'lateral alias' );
    $query = _domain_query( $domain, $query, 'lateral query' );
    $domain = Selecto::QueryBinding->source_domain( $self, $domain, $query,
        "lateral_join $name" );
    _unique_source_name( $self, $name );
    my $columns = $opts{columns} // _query_columns($query);
    _columns( $columns, 'lateral query' );
    my $type = lc( $opts{type} // 'left' );
    Selecto::Error->throw( 'invalid_query',
        'lateral join type must be left, inner, or cross' )
      unless $type eq 'left' || $type eq 'inner' || $type eq 'cross';
    my $correlations = $opts{correlations};
    Selecto::Error->throw( 'invalid_query',
        'lateral correlations must be a non-empty object' )
      if defined($correlations)
      && !( ref($correlations) eq 'HASH' && keys %$correlations );
    $correlations //= {};

    for my $child ( keys %$correlations ) {
        _source_name( $child,                  'lateral child field' );
        _source_name( $correlations->{$child}, 'lateral parent field' );
    }
    return $self->_copy(
        lateral_joins => [
            @{ $self->{lateral_joins} },
            {
                name         => "$name",
                domain       => $domain,
                query        => $query,
                columns      => [@$columns],
                type         => $type,
                correlations => {%$correlations},
            }
        ]
    );
}

sub json_rowset {
    my ( $self, $source_field, $name, $columns, %opts ) = @_;
    $self->_ensure_pre_set_mutation('json_rowset');
    Selecto::QueryBinding->guard_source( $self, 'ad_hoc_source_forbidden' );
    _known_options( \%opts, [qw(path type)], 'JSON rowset' );
    _source_name( $name, 'JSON rowset alias' );
    _unique_source_name( $self, $name );
    Selecto::Error->throw( 'invalid_query',
        'JSON rowset source field is required' )
      unless defined($source_field)
      && !ref($source_field)
      && "$source_field" ne '';
    Selecto::Error->throw( 'invalid_query',
        'JSON rowset columns must be a non-empty object' )
      unless ref($columns) eq 'HASH' && keys %$columns;

    for my $column ( keys %$columns ) {
        _source_name( $column, 'JSON rowset column' );
        Selecto::Error->throw( 'invalid_query',
            'JSON rowset column types must be strings' )
          if !defined( $columns->{$column} )
          || ref( $columns->{$column} )
          || "$columns->{$column}" eq '';
    }
    my $type = lc( $opts{type} // 'left' );
    Selecto::Error->throw( 'invalid_query',
        'JSON rowset join type must be left, inner, or cross' )
      unless $type eq 'left' || $type eq 'inner' || $type eq 'cross';
    return $self->_copy(
        json_rowsets => [
            @{ $self->{json_rowsets} },
            {
                name         => "$name",
                source_field => "$source_field",
                columns      => {%$columns},
                type         => $type,
                ( exists( $opts{path} ) ? ( path => $opts{path} ) : () ),
            }
        ]
    );
}

# Activates a query member the domain declares; the compiler expands it into a
# CTE, lateral, or array rowset source.
sub with_member {
    my ( $self, $name, %options ) = @_;
    $self->_ensure_pre_set_mutation('with_member');
    _source_name( $name, 'query member' );
    _known_options( \%options, ['group'], 'query member' );
    if ( defined $options{group} ) {
        Selecto::Error->throw( 'invalid_query', 'unknown query member family' )
          unless !defined( reftype( $options{group} ) )
          && $options{group} =~
          /\A(?:ctes|values|subqueries|laterals|unnests)\z/;
        $name = "$options{group}:$name";
    }
    if ( my $owner = Selecto::QueryBinding->owner($self) ) {
        my ( $group, $member ) =
          $name =~ /\A([^:]+):(.+)\z/ ? ( $1, $2 ) : ( undef, $name );
        my $declared = ( $owner->domain->contract // {} )->{query_members}
          // {};
        my @found = grep {
                 ( !defined($group) || $_ eq $group )
              && ref( $declared->{$_} ) eq 'HASH'
              && exists( $declared->{$_}{$member} )
        } keys %$declared;
        Selecto::Error->throw(
            'unknown_query_member',
            'query member is not declared',
            { member => $member }
        ) unless @found;
        Selecto::Error->throw(
            'invalid_domain',
            'query member is declared in several families',
            { member => $member }
        ) if @found > 1;
    }
    Selecto::Error->throw( 'invalid_query',
        "query member $name is already active" )
      if grep { $_ eq $name } @{ $self->{members} };
    return $self->_copy( members => [ @{ $self->{members} }, "$name" ] );
}

sub without_members { return $_[0]->_copy( members => [] ); }

sub with_values {
    my ( $self, $rows, %options ) = @_;
    $self->_ensure_pre_set_mutation('with_values');
    return $self->with_member( $rows, group => 'values' )
      unless defined( reftype($rows) );
    Selecto::QueryBinding->guard_source( $self, 'ad_hoc_source_forbidden' );
    require Selecto::Domain::QueryContract;
    my $data = Selecto::Domain::QueryContract->copy_declaration(
        { rows => $rows, options => \%options } );
    ( $rows, my $opts ) = @{$data}{qw(rows options)};
    _known_options( $opts, [qw(columns as alias join type)], 'VALUES source' );
    my $name = $opts->{as} // $opts->{alias};
    _source_name( $name, 'VALUES alias' );
    _unique_source_name( $self, $name );
    my $columns = $opts->{columns};
    Selecto::Error->throw( 'invalid_query', "duplicate CTE source $name" )
      if grep { $_->{name} eq $name } @{ $self->{ctes} };
    _columns( $columns, 'VALUES' );
    Selecto::Error->throw( 'invalid_query',
'VALUES rows must be an array of scalar rows matching the declared columns'
      )
      unless ref($rows) eq 'ARRAY' && !grep {
             ref($_) ne 'ARRAY'
          || @$_ != @$columns
          || grep { ref($_) && ref($_) ne 'JSON::PP::Boolean' }
          @$_
      } @$rows;
    my $join =
      defined( $opts->{join} )
      ? _join_spec( $opts->{join}, $columns, 'VALUES' )
      : undef;
    return $self->_copy(
        values_sources => [
            @{ $self->{values_sources} },
            {
                name    => "$name",
                rows    => $rows,
                columns => $columns,
                join    => $join,
            }
        ]
    );
}

sub with_subquery {
    my ( $self, $name ) = @_;
    $self->_ensure_pre_set_mutation('with_subquery');
    return $self->with_member( $name, group => 'subqueries' );
}

sub subquery_join {
    my ( $self, $name, $domain, $query, %options ) = @_;
    $self->_ensure_pre_set_mutation('subquery_join');
    Selecto::QueryBinding->guard_source( $self, 'ad_hoc_join_forbidden' );
    _known_options( \%options, [qw(columns on type)], 'subquery join' );
    _source_name( $name, 'subquery alias' );
    _unique_source_name( $self, $name );
    $query = _domain_query( $domain, $query, 'subquery' );
    $domain = Selecto::QueryBinding->source_domain( $self, $domain, $query,
        "subquery_join $name" );
    my $columns = $options{columns} // _query_columns($query);
    _columns( $columns, 'subquery' );
    require Selecto::Domain::QueryContract;
    my $on =
      Selecto::Domain::QueryContract->copy_declaration( { on => $options{on} } )
      ->{on};
    my $type = $options{type} // 'left';
    Selecto::Error->throw( 'invalid_query',
        'subquery join must be left or inner' )
      unless !defined( reftype($type) )
      && ( $type eq 'left' || $type eq 'inner' );
    Selecto::Error->throw( 'invalid_query',
        'subquery join requires nonempty equality conditions' )
      unless ref($on) eq 'ARRAY' && @$on;

    for my $condition (@$on) {
        Selecto::Error->throw( 'invalid_query',
            'subquery equality condition must contain left and right fields' )
          unless ref($condition) eq 'HASH' && keys(%$condition) == 2;
        _source_name( $condition->{left},  'subquery owner key' );
        _source_name( $condition->{right}, 'subquery related key' );
        Selecto::Error->throw( 'invalid_query',
            'subquery right key must be projected' )
          unless grep { $_ eq $condition->{right} } @$columns;
    }
    return $self->_copy(
        subqueries => [
            @{ $self->{subqueries} },
            {
                name    => "$name",
                domain  => $domain,
                query   => $query,
                columns => $columns,
                on      => $on,
                type    => $type,
            }
        ]
    );
}

sub with_lateral {
    my ( $self, $name ) = @_;
    $self->_ensure_pre_set_mutation('with_lateral');
    return $self->with_member( $name, group => 'laterals' );
}

sub function_lateral {
    my ( $self, $function, $arguments, %options ) = @_;
    $self->_ensure_pre_set_mutation('function_lateral');
    Selecto::QueryBinding->guard_source( $self, 'ad_hoc_source_forbidden' );
    require Selecto::Domain::QueryContract;
    my $data = Selecto::Domain::QueryContract->copy_declaration(
        {
            function  => $function,
            arguments => $arguments,
            options   => \%options
        }
    );
    ( $function, $arguments, my $opts ) =
      @{$data}{qw(function arguments options)};
    _known_options( $opts, [qw(as type columns)], 'function lateral' );
    _source_name( $function, 'table function' );
    my $name = $opts->{as} // $function;
    _source_name( $name, 'function lateral alias' );
    _unique_source_name( $self, $name );
    Selecto::Error->throw( 'invalid_query',
        'table function arguments must be scalar values' )
      unless ref($arguments) eq 'ARRAY'
      && !grep { ref($_) && ref($_) ne 'JSON::PP::Boolean' } @$arguments;
    my $type = $opts->{type} // 'inner';
    Selecto::Error->throw( 'invalid_query',
        'table function join type must be left, inner or cross' )
      unless !defined( reftype($type) ) && $type =~ /\A(?:left|inner|cross)\z/;
    my $columns = $opts->{columns} // ['value'];
    _columns( $columns, 'table function' );
    return $self->_copy(
        function_laterals => [
            @{ $self->{function_laterals} },
            {
                name      => "$name",
                function  => "$function",
                arguments => $arguments,
                columns   => $columns,
                type      => $type,
            }
        ]
    );
}

# Expands an array field into one row per element. The source exposes `value`
# and, with ordinality => 'position', the element's 1-based position.
sub array_rowset {
    my ( $self, $source_field, $name, %opts ) = @_;
    $self->_ensure_pre_set_mutation('array_rowset');
    Selecto::QueryBinding->guard_source( $self, 'ad_hoc_source_forbidden' );
    _known_options( \%opts, [qw(ordinality type)], 'array rowset' );
    _source_name( $name, 'array rowset alias' );
    _unique_source_name( $self, $name );
    Selecto::Error->throw( 'invalid_query',
        'array rowset source field is required' )
      unless defined($source_field)
      && !ref($source_field)
      && "$source_field" ne '';
    my $ordinality = $opts{ordinality};

    if ( defined $ordinality ) {
        _source_name( $ordinality, 'array rowset ordinality column' );
        Selecto::Error->throw( 'invalid_query',
            'array rowset ordinality column must differ from value' )
          if $ordinality eq 'value';
    }
    my $type = lc( $opts{type} // 'cross' );
    Selecto::Error->throw( 'invalid_query',
        'array rowset join type must be cross, inner, or left' )
      unless $type eq 'left' || $type eq 'inner' || $type eq 'cross';
    return $self->_copy(
        array_rowsets => [
            @{ $self->{array_rowsets} },
            {
                name         => "$name",
                source_field => "$source_field",
                type         => $type,
                ( defined($ordinality) ? ( ordinality => "$ordinality" ) : () ),
            }
        ]
    );
}

sub _source_name {
    my ( $value, $label ) = @_;
    Selecto::Error->throw( 'invalid_query',
        "$label must be a valid identifier" )
      unless defined($value)
      && !defined( reftype($value) )
      && "$value" =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
    return "$value";
}

sub _known_options {
    my ( $options, $allowed, $label ) = @_;
    my %allowed = map       { $_ => 1 } @$allowed;
    my @unknown = sort grep { !$allowed{$_} } keys %$options;
    Selecto::Error->throw(
        'invalid_query',
        "$label contains unsupported options",
        { keys => \@unknown },
    ) if @unknown;
}

# The query of a source, checked, with its names in full: the names of its
# columns are taken from them.
sub _domain_query {
    my ( $domain, $query, $label ) = @_;
    Selecto::Error->throw( 'invalid_query', "$label requires a Selecto domain" )
      unless blessed($domain) && $domain->isa('Selecto::Domain');
    Selecto::Error->throw( 'invalid_query', "$label requires a Selecto query" )
      unless blessed($query) && $query->isa(__PACKAGE__);
    return Selecto::PathAliases->query( $domain, $query );
}

sub _query_columns {
    my ($query) = @_;
    my @columns = map {
        defined( $_->alias_name ) ? $_->alias_name
          : $_->kind eq 'field'
          ? Selecto::Identifier::result_name( $_->arguments->[0] )
          : Selecto::Error->throw( 'invalid_query',
            'computed CTE and lateral selections require aliases',
          )
    } @{ $query->selections };
    return \@columns;
}

sub _columns {
    my ( $columns, $label ) = @_;
    Selecto::Error->throw( 'invalid_query',
        "$label columns must be a non-empty array" )
      unless ref($columns) eq 'ARRAY' && @$columns;
    my %seen;
    for my $column (@$columns) {
        Selecto::Error->throw( 'invalid_query',
            "$label column must be a field name" )
          unless defined($column) && !defined( reftype($column) );
        Selecto::Identifier::result_name($column);
        Selecto::Error->throw( 'invalid_query',
            "$label columns must be unique" )
          if $seen{"$column"}++;
    }
}

sub _join_spec {
    my ( $join, $columns, $label ) = @_;
    Selecto::Error->throw( 'invalid_query',
        "$label requires an explicit join contract" )
      unless ref($join) eq 'HASH';
    my $owner_key = _source_name( $join->{owner_key}, "$label owner key" );
    my $related_key =
      _source_name( $join->{related_key}, "$label related key" );
    Selecto::Error->throw( 'invalid_query',
        "$label related key must be a projected column" )
      unless grep { $_ eq $related_key } @$columns;
    my $type = $join->{type} // 'left';
    Selecto::Error->throw( 'invalid_query',
        "$label join type must be a string" )
      if defined( reftype($type) );
    $type = lc($type);
    Selecto::Error->throw( 'invalid_query',
        "$label join type must be left or inner" )
      unless $type eq 'left' || $type eq 'inner';
    return {
        owner_key   => $owner_key,
        related_key => $related_key,
        type        => $type
    };
}

sub _unique_source_name {
    my ( $self, $name ) = @_;
    my %names = map { $_->{name} => 1 } (
        ( grep { defined( $_->{join} ) } @{ $self->{ctes} } ),
        @{ $self->{lateral_joins} },
        @{ $self->{json_rowsets} },
        @{ $self->{array_rowsets} },
        @{ $self->{values_sources} },
        @{ $self->{subqueries} },
        @{ $self->{function_laterals} }
    );
    Selecto::Error->throw( 'invalid_query', "duplicate query source $name" )
      if $names{$name};
}

sub _ensure_pre_set_mutation {
    my ( $self, $operation ) = @_;
    Selecto::Error->throw( 'invalid_query',
        "$operation cannot be applied after a set operation",
    ) if @{ $self->{set_operations} };
    return $self;
}

sub _set_base_query {
    my ($self) = @_;
    return $self->_copy(
        set_operations => [],
        orders         => [],
        limit_value    => undef,
        offset_value   => undef,
        row_lock       => undef,
    );
}

sub with_applied_query_library {
    my ( $self, $applied ) = @_;
    Selecto::Error->throw( 'invalid_query',
        'applied query library state must be an object' )
      unless ref($applied) eq 'HASH';
    return $self->_copy( applied_query_library => dclone($applied) );
}

sub count_query {
    my ( $self, @values ) = @_;
    @values = @{ $values[0] } if @values == 1 && ref( $values[0] ) eq 'ARRAY';
    my %changes = (
        orders       => [],
        limit_value  => undef,
        offset_value => undef,
        row_lock     => undef,

        # An inner or a to-many join decides which rows there are, so a count
        # has the joins of what its rows select and order by. The rows of a set
        # operation do not depend on its order.
        joined => [
            @{ $self->_joined },
            @{ $self->{set_operations} }
            ? ()
            : (
                ( @values ? @{ $self->{selections} } : () ),
                map { $_->[0] } @{ $self->{orders} }
            )
        ],
        counts => $self->{counts}
          // ( @{ $self->{selections} } ? 'rows' : 'defaults' ),
    );
    if (@values) {
        $changes{selections} = [
            map {
                $self->_expression($_)
            } @values
        ];
    }
    return $self->_copy(%changes);
}

sub limit {
    my ( $self, $value ) = @_;
    return $self->_copy( limit_value => _nonnegative( $value, 'limit' ) );
}

sub offset {
    my ( $self, $value ) = @_;
    return $self->_copy( offset_value => _nonnegative( $value, 'offset' ) );
}

sub as_of {
    my ( $self, @value ) = @_;
    return $self->{as_of} unless @value;
    return $self->_copy( as_of => Selecto::AsOf->validate( $value[0] ) );
}

sub use_timezone {
    my ( $self, $value ) = @_;
    return $self->_copy( timezone => $value );
}

sub for_share {
    my ($self) = @_;
    $self->_ensure_pre_set_mutation('for_share');
    return $self->_copy( row_lock => 'share' );
}

sub filter {
    my ( $self, @expressions ) = @_;
    return $self->where(@expressions);
}

sub select_for_update {
    my ( $self, @fields ) = @_;
    require Selecto::Write::LockedQuery;
    return Selecto::Write::LockedQuery->new( $self, @fields );
}

sub _nonnegative {
    my ( $value, $label ) = @_;
    Selecto::Error->throw( 'invalid_query',
        "$label must be a non-negative integer" )
      unless defined($value) && "$value" =~ /\A\d+\z/;
    return int($value);
}

# The domain, query and call of every quantified subquery of this query. Most
# have none, and each compilation asks several times; the query is immutable.
fieldhash my %WITHOUT_QUANTIFIED;

sub _quantified_sources {
    my ($self) = @_;
    return if $WITHOUT_QUANTIFIED{$self};
    my @sources = Selecto::Expression->quantified_sources(
        [ @{$self}{qw(selections predicate groups orders)} ] );
    $WITHOUT_QUANTIFIED{$self} = 1 unless @sources;
    return @sources;
}

# Whether the query holds others, its operands aside.
sub _nests {
    my ($self) = @_;
    return 1 if grep { @{ $self->{$_} } } qw(ctes lateral_joins subqueries);
    return $self->_quantified_sources ? 1 : 0;
}

my %_FAST_COPY_KEYS = map { $_ => 1 }
  qw(selections predicate groups orders limit_value offset_value);

sub _copy {
    my ( $self, %changes ) = @_;
    my $class = ref($self);

    # Fast path for exact Selecto::Query when only common clause fields change
    # (select, where, group_by, order_by, limit, offset): $self was already
    # validated at construction and its internal arrays are never mutated in
    # place, so skip re-validating and re-copying the 20 unchanged fields.
    if (   $class eq __PACKAGE__
        && defined( $self->{applied_query_library} )
        && ( $self->{grouping_mode} // 'plain' ) eq 'plain'
        && !grep { !$_FAST_COPY_KEYS{$_} } keys %changes )
    {
        my %next = %$self;
        if ( exists $changes{selections} ) {
            $next{selections} = [ @{ $changes{selections} // [] } ];
        }
        if ( exists $changes{predicate} ) {
            $next{predicate} = $changes{predicate};
        }
        if ( exists $changes{groups} ) {
            $next{groups} = [ @{ $changes{groups} // [] } ];
        }
        if ( exists $changes{orders} ) {
            my $orders = $changes{orders} // [];
            for my $order (@$orders) {
                Selecto::Error->throw( 'invalid_query',
                    'order entries must contain a field and direction' )
                  unless ref($order) eq 'ARRAY' && @$order == 2;
                my $direction = defined( $order->[1] ) ? lc("$order->[1]") : 'asc';
                Selecto::Error->throw( 'invalid_query',
                    'order direction must be asc, desc, asc_nulls_first, asc_nulls_last, desc_nulls_first, or desc_nulls_last' )
                  unless $direction =~ /\A(?:asc|desc)(?:_nulls_(?:first|last))?\z/;
            }
            $next{orders} = [ map { [@$_] } @$orders ];
        }
        if ( exists $changes{limit_value} ) {
            $next{limit_value} = defined( $changes{limit_value} )
              ? _nonnegative( $changes{limit_value}, 'limit' )
              : undef;
        }
        if ( exists $changes{offset_value} ) {
            $next{offset_value} = defined( $changes{offset_value} )
              ? _nonnegative( $changes{offset_value}, 'offset' )
              : undef;
        }
        my $copy = bless \%next, $class;
        $WITHOUT_QUANTIFIED{$copy} = 1
          if $WITHOUT_QUANTIFIED{$self}
          && !exists( $changes{selections} )
          && !exists( $changes{predicate} )
          && !exists( $changes{groups} )
          && !exists( $changes{orders} );
        return Selecto::QueryBinding->inherit( $self, $copy );
    }

    my %state = (
        selections            => $self->{selections},
        predicate             => $self->{predicate},
        groups                => $self->{groups},
        grouping_mode         => $self->{grouping_mode},
        grouping_sets         => $self->{grouping_sets},
        orders                => $self->{orders},
        limit_value           => $self->{limit_value},
        offset_value          => $self->{offset_value},
        set_operations        => $self->{set_operations},
        ctes                  => $self->{ctes},
        lateral_joins         => $self->{lateral_joins},
        json_rowsets          => $self->{json_rowsets},
        array_rowsets         => $self->{array_rowsets},
        members               => $self->{members},
        timezone              => $self->{timezone},
        as_of                 => $self->{as_of},
        row_lock              => $self->{row_lock},
        retarget              => $self->{retarget},
        applied_query_library => $self->{applied_query_library},
        (
            map { ( $_ => $self->{$_} ) }
              qw(values_sources subqueries function_laterals)
        ),
        (
            map { defined( $self->{$_} ) ? ( $_ => $self->{$_} ) : () }
              qw(joined counts)
        ),
        %changes,
    );

    # A subclass with its own constructor still receives every copy through it.
    my $copy =
        $class->can('new') != \&new
      ? $class->new(%state)
      : $class->_build(
        \%state,
        !exists( $changes{applied_query_library} )
          && defined( $self->{applied_query_library} )
      );
    $WITHOUT_QUANTIFIED{$copy} = 1
      if $WITHOUT_QUANTIFIED{$self}
      && !grep { exists $changes{$_} } qw(selections predicate groups orders);
    return Selecto::QueryBinding->inherit( $self, $copy );
}

sub _clone_source_plan {
    my ($spec) = @_;
    Selecto::Error->throw( 'invalid_query', 'source rows must be arrays' )
      if ref( $spec->{rows} ) eq 'ARRAY' && grep { ref($_) ne 'ARRAY' }
      @{ $spec->{rows} };
    Selecto::Error->throw( 'invalid_query',
        'source conditions must be objects' )
      if ref( $spec->{on} ) eq 'ARRAY' && grep { ref($_) ne 'HASH' }
      @{ $spec->{on} };
    return {
        %$spec,
        (
            ref( $spec->{columns} ) eq 'ARRAY'
            ? ( columns => [ @{ $spec->{columns} } ] )
            : ()
        ),
        (
            ref( $spec->{rows} ) eq 'ARRAY'
            ? ( rows => [ map { [@$_] } @{ $spec->{rows} } ] )
            : ()
        ),
        (
            ref( $spec->{join} ) eq 'HASH' ? ( join => { %{ $spec->{join} } } )
            : ()
        ),
        (
            ref( $spec->{on} ) eq 'ARRAY'
            ? (
                on => [
                    map {
                        { %$_ }
                    } @{ $spec->{on} }
                ]
              )
            : ()
        ),
        (
            ref( $spec->{arguments} ) eq 'ARRAY'
            ? ( arguments => [ @{ $spec->{arguments} } ] )
            : ()
        ),
    };
}

sub values_sources {
    [ map { _clone_source_plan($_) } @{ $_[0]->{values_sources} } ]
}

sub subqueries {
    [ map { _clone_source_plan($_) } @{ $_[0]->{subqueries} } ]
}

sub function_laterals {
    [ map { _clone_source_plan($_) } @{ $_[0]->{function_laterals} } ]
}

sub _validate_source_plans {
    my ($self) = @_;
    for my $spec ( @{ $self->values_sources } ) {
        _known_options( $spec, [qw(name rows columns join)], 'VALUES plan' );
        __PACKAGE__->new->with_values(
            $spec->{rows},
            as      => $spec->{name},
            columns => $spec->{columns},
            ( defined( $spec->{join} ) ? ( join => $spec->{join} ) : () )
        );
    }
    for my $spec ( @{ $self->subqueries } ) {
        _known_options(
            $spec,
            [qw(name domain query columns on type)],
            'subquery plan'
        );
        __PACKAGE__->new->subquery_join(
            $spec->{name}, $spec->{domain}, $spec->{query},
            on      => $spec->{on},
            columns => $spec->{columns},
            type    => $spec->{type}
        );
    }
    for my $spec ( @{ $self->function_laterals } ) {
        _known_options(
            $spec,
            [qw(name function arguments columns type)],
            'function lateral plan'
        );
        __PACKAGE__->new->function_lateral(
            $spec->{function}, $spec->{arguments},
            as      => $spec->{name},
            columns => $spec->{columns},
            type    => $spec->{type}
        );
    }
    return 1;
}

sub selections    { return [ @{ $_[0]->{selections} } ]; }
sub predicate     { return $_[0]->{predicate}; }
# Expressions whose associations are joined although the query neither selects nor
# groups them. An inner join decides which rows there are, so a query for a total
# has to keep the joins of the rows that it totals.
sub _joined { return [ @{ $_[0]->{joined} // [] } ]; }

# Set on a count: of "rows" with their own selections, or with those that are the
# "defaults" of the domain.
sub _counts { return $_[0]->{counts}; }

sub _with_joined {
    my ( $self, @values ) = @_;
    return $self->_copy( joined =>
          [ @{ $self->_joined }, map { $self->_expression($_) } @values ] );
}

sub groups        { return [ @{ $_[0]->{groups} } ]; }
sub grouping_mode { return $_[0]->{grouping_mode}; }

sub grouping_sets {
    return
      defined( $_[0]->{grouping_sets} )
      ? [ map { [@$_] } @{ $_[0]->{grouping_sets} } ]
      : undef;
}

sub orders {
    return [ map { [@$_] } @{ $_[0]->{orders} } ];
}
sub limit_value  { return $_[0]->{limit_value}; }
sub offset_value { return $_[0]->{offset_value}; }
sub timezone     { return $_[0]->{timezone}; }
sub row_lock     { return $_[0]->{row_lock}; }

sub set_operations {
    return [
        map {
            { %$_ }
        } @{ $_[0]->{set_operations} }
    ];
}

sub ctes {
    return [ map { _clone_cte_spec($_) } @{ $_[0]->{ctes} } ];
}

sub lateral_joins {
    return [ map { _clone_lateral_spec($_) } @{ $_[0]->{lateral_joins} } ];
}

sub json_rowsets {
    return [ map { _clone_json_rowset_spec($_) } @{ $_[0]->{json_rowsets} } ];
}

sub array_rowsets {
    return [
        map {
            { %$_ }
        } @{ $_[0]->{array_rowsets} }
    ];
}
sub members               { return [ @{ $_[0]->{members} } ]; }
sub applied_query_library { return dclone( $_[0]->{applied_query_library} ); }

sub retarget_spec {
    my ($self) = @_;
    return defined( $self->{retarget} ) ? { %{ $self->{retarget} } } : undef;
}

sub _clone_cte_spec {
    my ($spec) = @_;
    return {
        %$spec,
        (
            ref( $spec->{columns} ) eq 'ARRAY'
            ? ( columns => [ @{ $spec->{columns} } ] )
            : ()
        ),
        (
            ref( $spec->{dependencies} ) eq 'ARRAY'
            ? ( dependencies => [ @{ $spec->{dependencies} } ] )
            : ()
        ),
        (
            ref( $spec->{join} ) eq 'HASH' ? ( join => { %{ $spec->{join} } } )
            : ()
        ),
        (
            ref( $spec->{recursive_join} ) eq 'HASH'
            ? ( recursive_join => { %{ $spec->{recursive_join} } } )
            : ()
        ),
    };
}

sub _clone_lateral_spec {
    my ($spec) = @_;
    return {
        %$spec,
        (
            ref( $spec->{columns} ) eq 'ARRAY'
            ? ( columns => [ @{ $spec->{columns} } ] )
            : ()
        ),
        (
            ref( $spec->{correlations} ) eq 'HASH'
            ? ( correlations => { %{ $spec->{correlations} } } )
            : ()
        ),
    };
}

sub _clone_json_rowset_spec {
    my ($spec) = @_;
    return {
        %$spec,
        (
            ref( $spec->{columns} ) eq 'HASH'
            ? ( columns => { %{ $spec->{columns} } } )
            : ()
        ),
    };
}

1;

__END__

=head1 NAME

Selecto::Query - immutable, domain-relative query builder

=head1 SYNOPSIS

  my $query = $engine->query
      ->select('id', 'customer.name',
          Selecto::Expression->sum('total')->as('revenue'))
      ->where(Selecto::Expression->all(
          Selecto::Expression->eq('status', 'shipped'),
          Selecto::Expression->gte('total', '10.00'),
      ))
      ->group_by('id', 'customer.name')
      ->order_by('revenue', 'desc')
      ->limit(25)
      ->offset(50);

  my $result = $engine->all($query);    # {columns => [...], rows => [[...], ...]}
  my $sql    = $engine->compile($query); # a Selecto::Statement

=head1 DESCRIPTION

A query records intent: what to select, filter, group, order and paginate.
It never names a table. The root relation always comes from the engine's
domain, and every field path is resolved against that domain when the query
is compiled, so a query can be built before the engine that runs it.

Queries are immutable. Every builder method returns a new query and leaves
the original unchanged, so partially built queries can be shared and
extended safely.

Wherever a method takes a field, it accepts either a dotted field path such
as C<'customer.region.name'> or a L<Selecto::Expression>.

=head1 CONSTRUCTOR

=head2 new

  my $query = Selecto::Query->new;

Returns an empty query. C<< $engine->query >> is the usual way to get one.
C<new> also accepts the internal state keys (C<selections>, C<predicate>,
C<groups>, C<orders>, C<limit_value>, and so on) and validates them; that
form exists for tools that rebuild queries and is rarely needed.

=head1 BUILDER METHODS

=head2 select

  $query->select('id', 'name', Selecto::Expression->count->as('n'));
  $query->select([qw(id name)]);

Appends selections in order, preserving duplicates. Empty input is a no-op.
Result columns are named by
the alias (C<as>) or, for plain fields, by the field path.

=head2 replace_selections

Replaces caller selections. Empty input restores the empty/default query state.
C<clear_selections> is the explicit no-argument clearing operation. As before,
a native Perl query with no selections must select fields before execution.

=head2 clear_selections

  $query->clear_selections->select('id');

Restores the initial empty selection list without changing filters or authority.

=head2 where

  $query->where(Selecto::Expression->eq('status', 'open'));

ANDs the predicate with existing caller filters in call order. C<filter> is an
alias. Empty input (no argument or C<[]>) is a no-op; OR remains explicit with
C<any(...)>. C<replace_where($expression)> replaces only the caller predicate;
C<replace_where()> or C<clear_where> clears it. The domain's required predicate
and the engine's tenant are added at compile time and cannot be removed by a
query. Replacement and clearing preserve those guards and retarget context.

=head2 replace_where

  $query->replace_where(Selecto::Expression->eq('id', 7));

Replaces only the caller predicate. No arguments or C<[]> clears it.

=head2 clear_where

  $query->clear_where;

Restores the unfiltered caller state, retaining domain and tenant predicates.

=head2 group_by

  $query->group_by('customer.name', Selecto::Expression->datetime_format('ordered_at', 'month'));

Sets plain grouping expressions.

=head2 group_by_rollup

  my $status = Selecto::Expression->field('status');
  $query->select($status->as('status'),
          Selecto::Expression->count->as('orders'),
          Selecto::Expression->grouping($status)->as('grouping_mask'))
      ->group_by_rollup($status)
      ->order_by($status);

Groups with C<ROLLUP> to add subtotal and grand-total rows. Use
L<Selecto::Expression/AGGREGATES> to tell detail rows from subtotal rows.
Requires the C<rollup> capability (PostgreSQL, DuckDB, SQLite). SQLite uses
bounded C<UNION ALL> branches with explicit grouping masks. See
L<Selecto::PostgreSQL> for rollup ordering behavior.

=head2 group_by_cube

  my $query = Selecto::Query->new
      ->select('state', 'region', Selecto::Expression->count->as('orders'),
          Selecto::Expression->grouping('state', 'region')->as('grouping_mask'))
      ->group_by_cube('state', 'region');

Groups with C<CUBE>: one result set for every combination of the dimensions,
from the full detail down to the grand total. At most 8 dimensions (256
grouping sets). Requires the C<cube> capability.

=head2 group_by_grouping_sets

  $query->group_by_grouping_sets(['state', 'region'], ['state'], []);

Groups with C<GROUPING SETS>. Each argument is one grouping set, an array of
fields or expressions; an empty array is the grand total. At most 64 distinct
sets. C<groups> returns the distinct dimensions in the order they first
appear, and C<grouping_sets> returns each set as positions in that list.
Requires the C<grouping_sets> capability.

For both, a dimension that a row's grouping set leaves out is C<NULL> in that
row. Select L<Selecto::Expression/grouping> over the dimensions to tell such
a row from one whose value really is C<NULL>: its bits, most significant
first, are 1 for each dimension grouped away. Ordering expressions must also
be selected, as for rollups. PostgreSQL and DuckDB compile to the native
clauses; SQLite builds one C<UNION ALL> branch per grouping set. An adapter
without the capability refuses the query (C<unsupported_feature>) and never
falls back to plain grouping.

=head2 grouping_set_positions

The grouping sets the query produces, each as a list of positions in
C<groups>, for any grouping mode: the prefixes of a rollup, every subset of a
cube, the declared sets, or the single set of a plain query.

=head2 order_by

  $query->order_by('name')->order_by('id', 'desc');

Appends one ordering; direction is C<asc> (default) or C<desc>. Call it
repeatedly for multi-column ordering.

=head2 replace_orders

  $query->replace_orders([['name', 'asc'], ['id', 'desc']]);

Replaces all orderings.

=head2 limit, offset

Non-negative integers. Adapters that need an order for pagination (Microsoft
SQL Server) reject an unordered paginated query.

=head2 as_of

  my $read = $engine->query->as_of('2026-03-15')->select('id');
  my $rows = $engine->all($read);   # also works with Selecto::BoundedQuery
  my $clock = $read->as_of;        # original ISO input or symbolic token

Returns an immutable copy with one read clock. Accepts a valid ISO calendar
date C<YYYY-MM-DD> or timestamp C<YYYY-MM-DDTHH:MM:SS>, optionally with a
fraction (up to nine digits) and C<Z> or C<+/-HH:MM>. Invalid input throws
C<invalid_query>. A date names that calendar day and means its start in the
effective read timezone in timestamp expressions. Unzoned timestamps are UTC;
offsets normalize to UTC. Calendar shortcuts and buckets use the query timezone,
then the SQL adapter's trusted C<default_timezone>, then the connection's session
zone (UTC for SQLite and UTC-only adapters). Date inputs retain their named day.

Also accepts exactly C<yesterday>, C<end_of_last_week>, C<end_of_last_month>,
C<end_of_last_quarter> or C<end_of_last_year>. At the start of each read,
the token resolves once against a configured trusted clock, otherwise the
sampled database calendar date when the connection supplies the zone, then behaves exactly like that dated
read. Weeks start Monday, so the previous week's end is the Sunday before
this week's Monday. Month, quarter and year ends use the previous calendar
period. Case variants, padding and unknown words throw C<invalid_query>.
The immutable query retains the token so a later read resolves it anew.
Library callers can also use L<Selecto::AsOf/resolve>.

Date shortcuts, elapsed-day counts/ranges, relative-date and month ranges,
and computed C<current_timestamp> expressions (including temporal deltas,
ages and NULL end fallbacks) use this clock. The outer query owns the clock
for its complete read, including nested queries and set operands. All clock
values and derived bounds are parameters. Explicit absolute filter bounds
remain explicit. Omitting C<as_of> preserves the existing SQL and clock.

This is a read setting only: writes and their C<updated_at> expressions keep
the real clock. Without an argument, returns this query's original input or undef.

=head2 use_timezone

  $query->use_timezone('America/Chicago');

Interprets local date/time bounds, selections and calendar formats in the
effective IANA timezone. The request timezone takes precedence over the
adapter's C<default_timezone>, then the sampled connection zone. SQLite and
UTC-only adapters retain UTC.

Filters on C<utc_datetime> and C<epoch_datetime> compare the stored column.
Accepted instant suffixes are C<Z> or C<z>, C< UTC>, and offsets C<+HH>,
C<-HH>, C<+HHMM>, C<-HHMM>, C<+HH:MM>, C<-HH:MM>, C<+HH:MM:SS> or
C<-HH:MM:SS>. Whitespace before an offset is accepted (including Ruby's
C< +0000> form). Hours, minutes and seconds must be two digits and valid;
one-digit offsets such as C<+5>, named zones and other trailing text raise
C<invalid_query>. Date-only bounds with a zone suffix (C<2026-12-01Z>)
and hour-only timestamps (C<2026-12-01T05>) also raise C<invalid_query>;
use a full timestamp with minutes for an explicitly zoned midnight.
These suffixes identify an instant; integer epoch bounds
stay integers. Fractional epoch bounds use exact decimal casts on PostgreSQL,
DuckDB and MySQL/MariaDB. Bounds exceeding a dialect's exact precision raise
C<invalid_query>; timestamp text is limited to microseconds. SQLite refuses
fractional epochs that cannot roundtrip exactly through its numeric storage. Local timestamp text is converted on the bound side.
PostgreSQL and DuckDB use their timestamp interpretation for an ambiguous or
missing local time (the standard-time occurrence of a fold). Use an explicit
offset to select a particular occurrence, or C<on> to match both occurrences of
a repeated calendar period. Plain stored-field sorts use raw instant order,
including folds. Two stored instant fields compare raw only when both have the
same storage representation (aware, epoch, or naive-UTC). All other
comparisons with an instant compare instants: a computed field, value
expression, min or max and a column of a joined query are not taken in the form
that a selection shows, and a local datetime or a date (its midnight) is read
in the effective timezone. Field-bound BETWEEN uses raw storage only when all
its field operands share that representation. Text beside any of these follows
the same rule as beside a stored field.

Selections retain local rendering: PostgreSQL and DuckDB render an instant as
C<(column AT TIME ZONE $zone)> and first convert numeric epoch storage to an
instant. UTC wall-time storage declared C<< storage => 'naive_utc' >> converts
on the bound side for predicates and retains its instant conversion for display.
PostgreSQL whole-second text bounds on epochs use bigint. Fractional text
bounds retain exact comparisons with broad integral ranges for index use.
Formatted or bucketed grouping keys (day, month and similar) remain local by
definition. Existing local grouping semantics are retained; ordering an instant
group uses its earliest stored instant for ASC and latest for DESC. Across a
DST fold this intentionally differs from the displayed local key order: the
instant determines the order, while grouping still uses the local key. Fields
not present in GROUP BY do not acquire an implicit aggregate. MIN for ASC and
MAX for DESC intentionally need not reverse fold groups: a group spanning
both occurrences can precede a middle group in both directions. Window ORDER
BY on an actual grouped key uses that grouped expression, matching GROUP BY.
Set-operation ORDER BY references selected output positions; rollup/cube/
grouping-set ORDER BY references grouped outputs. When those outputs are
localized timestamps, their order is local wall-clock order, including folds.
Only those projected keys exist at that stage: adding hidden raw keys would
change UNION/DISTINCT identity or grouping/subtotal semantics. An unlocalized
instant output retains instant order. Formatted outputs always sort by their
formatted value. Recurring all-years shortcuts compare
local month/day buckets rather than one absolute instant range.

SQLite retains UTC normalization of stored timestamp text, which can contain
explicit offsets; numeric epoch predicates and ordering use raw numbers.

=head2 for_share

  my $eligible = $engine->query->where(...)->for_share;

PostgreSQL only: locks the returned root rows with C<FOR SHARE>. Use it for
an eligibility read that must stay valid through a host-owned write
transaction on the same handle (see C<transaction_mode> in L<Selecto::SQL>).
Other adapters reject the query before execution.

=head2 count_query

  my $count = $query->count_query(Selecto::Expression->count->as('total'));

Returns a copy without ordering, pagination or row lock, optionally with new
selections, for computing totals over the same rows: it keeps the joins and the
limits of the query, also those of selections and orders that it leaves out, and
it is refused where the query is.

=head1 SET OPERATIONS

  my $both = $engine->query->select('id')->where($a)
      ->union($engine->query->select('id')->where($b))
      ->order_by('id');

C<union>, C<union_all>, C<intersect> and C<except> combine queries.
Chained operations are evaluated left to right on every dialect, and outer
ordering and pagination apply to the combined result. Operands may not carry
their own ordering or pagination. After a set operation, only ordering and
pagination may be added.

  $orders->union($archive_domain, $archived, all => 1)->order_by('number');
  $orders->except(sub { $archive_engine->query->select('number') });

An operand on another domain is given as the domain and its query, or as a
callback that returns a configured query. It is a source like those below:
compiled on its own domain under its own policy, and refused in strict mode.
Both operands must select as many columns, of compatible declared types.
C<< all => 1 >> keeps duplicates; for C<intersect> and C<except> it needs the
C<set_operations_all> capability. See F<docs/query-features.md>.

=head1 ADVANCED SOURCES

Extra row sources are always domain-owned: each receives a domain and a
query plus an explicit join contract, and callers cannot inject a table name
or SQL fragment. Source names must be identifiers and unique within a query;
their columns are addressed as C<name.column>.

In a query limited to a tenant, a source on a domain with a tenant field must
be limited to the same tenant itself: take its query from an engine with that
scope, or give a domain with that required predicate. A source without a
tenant is C<missing_tenant_scope>, one of another tenant
C<mixed_tenant_scopes>. Members declared by the domain inherit the tenant.
F<docs/migration.md> shows the change for each call.

=head2 with_cte

  my $recent = Selecto::Query->new
      ->select(qw(order_id kind))
      ->where(Selecto::Expression->eq('kind', 'status'));

  $query = $engine->query
      ->with_cte(recent_events => $events_domain, $recent,
          columns => [qw(order_id kind)],
          join    => {owner_key => 'id', related_key => 'order_id', type => 'left'})
      ->select('id', 'recent_events.kind');

Adds a common table expression. C<columns> defaults to the aliases or field
names of the CTE query's selections. Without C<join>, the CTE is registered
without adding a root join. When a join is supplied,
C<related_key> must be one of the columns and C<type> is C<left> or
C<inner>. C<depends_on> names earlier CTEs this one reads.

C<with_cte('member_id')> activates a declared CTE. In permissive mode an
explicit host CODE callback may replace the domain/query pair; it receives the
configured engine and must return a compatible configured query. Strict mode
refuses that ad-hoc callback before invoking it. CTE names cannot shadow any
physical domain relation in the bounded structured query tree. C<depends_on>
permits an earlier CTE as a child domain source only with matching projected
field identities.

=head2 with_values

C<with_values('member_id')> activates declared VALUES. In permissive mode,
C<with_values($rows, columns =E<gt> [...], as =E<gt> 'labels', join =E<gt> {...})>
adds bounded scalar rows; every row matches the declared width, and cells are
bound parameters. Omit C<join> for a cross join. An empty row list yields an
empty source. Aliases cannot collide with domain relations or compiler aliases.

=head2 with_subquery, subquery_join

C<with_subquery('member_id')> activates a declared derived join. The permissive
C<subquery_join($name, $domain, $query, on =E<gt> [{left =E<gt> 'id', right =E<gt> 'id'}])>
uses explicit left/inner equality conditions and actual projected fields.
Configured child queries retain their own required predicates and the same
read policy and tenant identity. Scoped composition refuses an unconfigured
child query. Unbound query construction cannot override configured authority.

=head2 with_lateral, function_lateral

C<with_lateral('member_id')> activates a declared function or data lateral.
C<function_lateral($function, $scalar_arguments, as =E<gt> $alias)> is available
in permissive mode only. Identifiers are quoted and arguments are bound.
Adapters must advertise lateral support; SQLite refuses table-function
laterals rather than claiming their execution. Portable callback markers are
inert; explicit host CTE/subquery builders are configured on the engine.

=head2 with_recursive_cte

  $query->with_recursive_cte(tree => $employees, $anchor, $step,
      columns        => [qw(id manager_id name)],
      join           => {owner_key => 'id', related_key => 'id', type => 'inner'},
      recursive_join => {owner_key => 'manager_id', related_key => 'id', type => 'inner'},
      max_depth      => 50);

Adds a recursive CTE built from an anchor query and a recursive member query.
C<recursive_join> must be an inner join. With C<max_depth> the recursion
stops at that depth and a trailing C<selecto_depth> column (1 for the anchor)
is added.

=head2 lateral_join

  $query->lateral_join(latest => $tickets, $latest_ticket_query,
      correlations => {equipment_id => 'id'},  # child field => parent field
      type         => 'left');                 # left, inner or cross

A lateral subquery. Without C<correlations> the child reads nothing of the
parent row and every parent row sees the same child rows. Requires the
C<lateral_join> capability.

=head2 json_rowset

  $query->json_rowset('payload', 'items', {sku => 'string', quantity => 'integer'},
      path => '$.items[*]', type => 'left')
      ->select('id', 'items.sku', 'items.quantity');

Expands a JSON column into typed rows through a lateral
C<JSONB_TO_RECORDSET> on PostgreSQL or C<JSON_EACH> on SQLite with JSON1.
Column types are allowlisted; the optional path is a bound parameter.
SQLite accepts direct array paths, optionally ending in C<[*]>, and preserves
roots with empty/missing arrays for left joins.

=head2 array_rowset

  $query->array_rowset('legacy_tags', 'tag_rows', ordinality => 'position')
      ->select('asset_tag', 'tag_rows.value', 'tag_rows.position');

Expands an array column into one row per element with C<value> and, when
requested, a 1-based ordinality column. C<type> is C<cross> (default),
C<inner> or C<left> (which keeps rows with empty or null arrays). Requires a
declared C<items> type on the column (PostgreSQL).

=head2 with_member

  $query->with_member('category_tree')->select('name', 'category_tree.depth');

Activates a source the domain declares under C<query_members>; see
L<Selecto::QueryMember>. Naming an undeclared member fails at compile time
with C<unknown_query_member>.

=head2 without_members

Returns a copy with no activated members.

=head1 ADAPTER SUPPORT

Adapters declare what they can compile, and a query using an unsupported
feature fails before any SQL is sent. At the time of writing:

  feature           postgresql  duckdb  sqlite    mssql  mysql/mariadb
  cte, recursive    yes         yes     3.8+      cte    no
  window functions  yes         yes     3.25+     yes    no
  set operations    yes         yes     yes       yes    no
  rollup            yes         yes     yes       no     no
  cube, grouping sets  yes      yes     yes       no     no
  lateral, json     yes         no      no        no     no
  intersect/except all  yes     yes     no        no     8.0.31 / 10.5
  date_trunc        yes         yes     no        no     UTC only
  stddev, variance  yes         yes     no        no     yes
  compare_any/all   yes         yes     no        no     yes
  json_exists       yes         yes     yes       no     yes
  array rowsets     yes         no      no        no     no
  for_share         yes         no      no        no     no

Ask the adapter with C<< $adapter->supports($feature) >>.

=head1 ACCESSORS

C<selections>, C<predicate>, C<groups>, C<grouping_mode>, C<grouping_sets>, C<orders>,
C<limit_value>, C<offset_value>, C<timezone>, C<row_lock>,
C<set_operations>, C<ctes>, C<lateral_joins>, C<json_rowsets>,
C<array_rowsets>, C<members> and C<applied_query_library> return copies of
the query's state. C<with_applied_query_library> is used by
L<Selecto::QueryLibrary> to record which named definitions were applied.

=head1 ERRORS

Invalid builder arguments throw C<invalid_query>. Unknown fields are
reported when the query is compiled (C<unknown_field>).

=head1 SEE ALSO

L<Selecto>, L<Selecto::Expression>, L<Selecto::Engine>,
L<Selecto::QueryLibrary>, L<Selecto::Stream>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
