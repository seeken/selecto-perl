package Selecto::Expression;

use 5.034;
use strict;
use warnings;
use Scalar::Util             qw(blessed);
use Selecto::Error           ();
use Selecto::OperationBudget ();
use Cpanel::JSON::XS         ();
use JSON::PP                 ();

BEGIN {
    Selecto::OperationBudget::_CORE_BOOL
      and warnings->unimport('experimental::builtin');
}
our $_CONSTRUCTION_LIMITS;

# Set once a quantified comparison was given a callback to call later.
our $_CALLBACKS = 0;

# What the subquery of a quantified comparison holds besides expressions.
my @OPERAND_CLASSES =
  qw(Selecto::Query Selecto::Domain Selecto::Domain::Association);

my %_EXPR_CHILD_OPS = map { $_ => 1 } qw(
  eq ne gt gte lt lte is_null not_null not
  sum sum_zero avg min max count_field count_distinct
  stddev_samp stddev_pop var_samp var_pop true_count false_count
  true_percentage ratio_of_sums trim
);

sub new {
    my ( $class, $kind, @arguments ) = @_;
    Selecto::Error->throw(
        'raw_sql_forbidden',
        'raw SQL is outside governed expressions',
        { path => [] }
    ) if defined($kind) && !ref($kind) && $kind eq 'raw_sql';

    # Fast paths for exact Selecto::Expression with plain Selecto::Limits:
    # compute identical node/byte/depth measures inline without allocating an
    # OperationBudget object, traversal stack, or recursive _clone on every AST
    # node. Any exotic ref, core boolean, or limit breach falls straight through
    # to the full slow path so errors/codes/details stay 100% identical.
    my $lim =
      defined($_CONSTRUCTION_LIMITS)
      ? $_CONSTRUCTION_LIMITS
      : Selecto::OperationBudget->default_limits;
    if (   $class eq __PACKAGE__
        && defined($kind)
        && !ref($kind)
        && ref($lim) eq 'Selecto::Limits' )
    {
        if ( $kind eq 'field' || $kind eq 'context' || $kind eq 'this' ) {
            if (   @arguments == 1
                && defined( $arguments[0] )
                && !ref( $arguments[0] ) )
            {
                my $len = do { use bytes; length( $arguments[0] ) };
                if (   2 <= $lim->{max_expression_nodes}
                    && $len <= $lim->{max_state_bytes}
                    && 1 <= $lim->{max_expression_depth} )
                {
                    my $self = bless {
                        kind       => $kind,
                        arguments  => [ $arguments[0] ],
                        alias_name => undef,
                    }, $class;
                    return _measured( $self, 2, $len, 2 );
                }
            }
        }
        elsif ( $kind eq 'count' || $kind eq 'now' ) {
            if ( !@arguments && 1 <= $lim->{max_expression_nodes} ) {
                my $self = bless {
                    kind       => $kind,
                    arguments  => [],
                    alias_name => undef,
                }, $class;
                return _measured( $self, 1, 0, 1 );
            }
        }
        elsif ( $kind eq 'literal' ) {
            if (
                   @arguments == 1
                && !ref( $arguments[0] )
                && !(
                    Selecto::OperationBudget::_CORE_BOOL
                    && builtin::is_bool( $arguments[0] )
                )
              )
            {
                my $v   = $arguments[0];
                my $len = defined($v) ? do { use bytes; length($v) } : 0;
                if (   2 <= $lim->{max_expression_nodes}
                    && $len <= $lim->{max_state_bytes}
                    && $len <= $lim->{max_value_bytes}
                    && $len <= $lim->{max_parameter_bytes}
                    && 1 <= $lim->{max_expression_depth} )
                {
                    # Store original $arguments[0], never $v whose length() call
                    # may have cached SVf_POK on a native integer scalar.
                    my $self = bless {
                        kind       => 'literal',
                        arguments  => [ $arguments[0] ],
                        alias_name => undef,
                    }, $class;
                    return _measured( $self, 2, $len, 2 );
                }
            }
        }
        elsif ( ( $kind eq 'in' || $kind eq 'not_in' )
            && @arguments == 2
            && ref( $arguments[1] ) eq 'ARRAY' )
        {
            my $m0 =
              ref( $arguments[0] ) eq __PACKAGE__
              ? Selecto::OperationBudget->measured_of( $arguments[0] )
              : undef;
            my $list = $arguments[1];
            my $cnt  = scalar @$list;
            if (   $m0
                && $cnt <= $lim->{max_filter_values} )
            {
                my $nodes = 3 + $m0->[0] + $cnt;
                my $depth = 1 + $m0->[2];
                $depth = 2 if $cnt && $depth < 2;
                if (   $nodes <= $lim->{max_expression_nodes}
                    && $depth <= $lim->{max_expression_depth} )
                {
                    my $vmax   = $lim->{max_value_bytes};
                    my $pmax   = $lim->{max_parameter_bytes};
                    my $smax   = $lim->{max_state_bytes};
                    my $pbytes = 0;
                    my $ok     = 1;
                    for my $el (@$list) {
                        if (
                            ref($el)
                            || ( Selecto::OperationBudget::_CORE_BOOL
                                && builtin::is_bool($el) )
                          )
                        {
                            $ok = 0;
                            last;
                        }
                        my $tmp = $el;
                        my $b =
                          defined($tmp) ? do { use bytes; length($tmp) } : 0;
                        if ( $b > $vmax || ( $pbytes += $b ) > $pmax ) {
                            $ok = 0;
                            last;
                        }
                    }
                    my $tbytes = $m0->[1] + $pbytes;
                    if ( $ok && $tbytes <= $smax ) {
                        my $self = bless {
                            kind       => $kind,
                            arguments  => [ $arguments[0], [@$list] ],
                            alias_name => undef,
                        }, $class;
                        return _measured( $self, $nodes, $tbytes, $depth + 1 );
                    }
                }
            }
        }
        elsif ( ( $kind eq 'and' || $kind eq 'or' )
            && @arguments == 1
            && ref( $arguments[0] ) eq 'ARRAY' )
        {
            my $list = $arguments[0];
            my $cnt  = scalar @$list;
            if ( $cnt <= $lim->{max_expression_arity} ) {
                my $nodes   = 2 + $cnt;
                my $bytes   = 0;
                my $deepest = $cnt ? 2 : 1;
                my $ok      = 1;
                for my $el (@$list) {
                    my $m =
                      ref($el) eq __PACKAGE__
                      ? Selecto::OperationBudget->measured_of($el)
                      : undef;
                    if ( !$m ) { $ok = 0; last; }
                    $nodes += $m->[0];
                    $bytes += $m->[1];
                    my $d = 2 + $m->[2];
                    $deepest = $d if $d > $deepest;
                }
                if (   $ok
                    && $nodes <= $lim->{max_expression_nodes}
                    && $bytes <= $lim->{max_state_bytes}
                    && $deepest <= $lim->{max_expression_depth} )
                {
                    my $self = bless {
                        kind       => $kind,
                        arguments  => [ [@$list] ],
                        alias_name => undef,
                    }, $class;
                    return _measured( $self, $nodes, $bytes, $deepest + 1 );
                }
            }
        }
        elsif ( $_EXPR_CHILD_OPS{$kind} && @arguments >= 1 && @arguments <= 2 )
        {
            my $nodes   = 1 + scalar(@arguments);
            my $bytes   = 0;
            my $deepest = 1;
            my $ok      = 1;
            for my $el (@arguments) {
                my $m =
                  ref($el) eq __PACKAGE__
                  ? Selecto::OperationBudget->measured_of($el)
                  : undef;
                if ( !$m ) { $ok = 0; last; }
                $nodes += $m->[0];
                $bytes += $m->[1];
                my $d = 1 + $m->[2];
                $deepest = $d if $d > $deepest;
            }
            if (   $ok
                && $nodes <= $lim->{max_expression_nodes}
                && $bytes <= $lim->{max_state_bytes}
                && $deepest <= $lim->{max_expression_depth} )
            {
                my $self = bless {
                    kind       => $kind,
                    arguments  => [@arguments],
                    alias_name => undef,
                }, $class;
                return _measured( $self, $nodes, $bytes, $deepest + 1 );
            }
        }
    }

    my $budget = Selecto::OperationBudget->new(
        (
            defined($_CONSTRUCTION_LIMITS)
            ? ( limits => $_CONSTRUCTION_LIMITS )
            : ()
        ),
        code => 'invalid_query'
    );

   # Argument expressions were measured when they were built and cannot change
   # since, so they are charged from that measure instead of being walked again.
    my $kind_str = defined($kind) ? "$kind" : '';
    my ( $bytes, $nodes, $depth ) = $budget->check_composed_tree(
        \@arguments,
        label           => 'expression arguments',
        allowed_classes => [
            'Selecto::Expression',
            ( $kind_str eq 'quantified' ? @OPERAND_CLASSES : () )
        ]
    );
    if ( $kind_str eq 'literal' ) {

        # Preserve the semantic validators' existing handling of bounded JSON
        # containers (for example an invalid tenant-scope operand). Resource
        # admission must not replace that later type/authority decision.
        my $value = $arguments[0];
        if ( ref($value) && !JSON::PP::is_bool($value) ) {
            $value = Cpanel::JSON::XS->new->allow_nonref(1)
              ->canonical->utf8->encode($value);
        }
        $budget->consume_value( $value, label => 'expression literal' );
    }
    elsif ( $kind =~
        /\A(?:in|not_in|array_contains|array_contained|array_overlap)\z/
        && ref( $arguments[1] ) eq 'ARRAY' )
    {
        $budget->limits->check_count(
            'max_filter_values', scalar( @{ $arguments[1] } ),
            'invalid_query',     'expression members'
        );
        $budget->_consume_values( $arguments[1], 'expression member' );
    }
    elsif ( ( $kind eq 'and' || $kind eq 'or' )
        && ref( $arguments[0] ) eq 'ARRAY' )
    {
        $budget->limits->check_count(
            'max_expression_arity', scalar( @{ $arguments[0] } ),
            'invalid_query',        'expression fan-out'
        );
    }
    my $self = bless {
        kind       => "$kind",
        arguments  => [ map { ref($_) ? _clone($_) : $_ } @arguments ],
        alias_name => undef
    }, $class;
    return
      defined($depth) ? _measured( $self, $nodes, $bytes, $depth + 1 ) : $self;
}

# Records what a tree check charges for this expression inside a larger tree,
# from the measure of its argument list (or of the expression it copies): the
# record's three keys and their names, its kind and its alias on top of the
# arguments. Only for the exact class; a subclass is never admitted as one.
use constant _KEY_BYTES => length('kind') + length('arguments') +
  length('alias_name');

sub _measured {
    my ( $self, $nodes, $bytes, $height ) = @_;
    return $self unless ref($self) eq __PACKAGE__;
    use bytes;
    return Selecto::OperationBudget->remember_tree(
        $self,
        $nodes + 2,
        $bytes +
          _KEY_BYTES +
          length( $self->{kind} ) +
          length( $self->{alias_name} // '' ),
        $height
    );
}

sub field {
    my ( $class, $name ) = @_;
    Selecto::Error->throw(
        'invalid_query',
        'field name must be a defined string',
        { path => [] }
    ) unless defined($name) && !ref($name);
    return $class->new( 'field', "$name" );
}

sub literal {
    my ( $class, $value ) = @_;
    return $class->new( 'literal', $value );
}

sub context {
    my ( $class, $name ) = @_;
    Selecto::Error->throw(
        'invalid_query',
        'context name must be a defined string',
        { path => [] }
    ) unless defined($name) && !ref($name) && length("$name");
    return $class->new( 'context', "$name" );
}

sub _now {
    my ($class) = @_;
    return $class->new('now');
}

sub this_col {
    my ( $class, $name ) = @_;
    Selecto::Error->throw(
        'invalid_query',
        'this column name must be a defined string',
        { path => [] }
      )
      unless defined($name)
      && !ref($name)
      && "$name" =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
    return $class->new( 'this', "$name" );
}
sub count { my ($class) = @_; return $class->new('count'); }

sub count_field {
    my ( $class, $field ) = @_;
    return $class->new( 'count_field', $class->_operand($field) );
}

sub count_distinct {
    my ( $class, $field ) = @_;
    return $class->new( 'count_distinct', $class->_operand($field) );
}

# Typed JSON/array comparison. Field metadata determines storage and casts;
# only finite comparators and bound plain values are accepted.
sub structured_compare {
    my ( $class, $field, $operator, $value ) = @_;
    Selecto::Error->throw( 'invalid_query',
        'unsupported structured comparator' )
      unless defined($operator) && $operator =~ /\A(?:eq|neq|in|not_in)\z/;
    return $class->new( 'structured_compare', $class->field($field),
        $operator, $value );
}

sub trim {
    my ( $class, $field ) = @_;
    return $class->new( 'trim', $class->_operand($field) );
}

sub avg {
    my ( $class, $field ) = @_;
    return $class->new( 'avg', $class->_operand($field) );
}

sub sum {
    my ( $class, $field ) = @_;
    return $class->new( 'sum', $class->_operand($field) );
}

sub sum_zero {
    my ( $class, $field ) = @_;
    return $class->new( 'sum_zero', $class->_operand($field) );
}

sub min {
    my ( $class, $field ) = @_;
    return $class->new( 'min', $class->_operand($field) );
}

sub max {
    my ( $class, $field ) = @_;
    return $class->new( 'max', $class->_operand($field) );
}

# Sample and population statistics. The short names are the sample forms, and
# adapters emit the explicit _SAMP/_POP names: MySQL's bare STDDEV is the
# population form, PostgreSQL's the sample form.
sub stddev_samp {
    my ( $class, $field ) = @_;
    return $class->new( 'stddev_samp', $class->_operand($field) );
}

sub stddev_pop {
    my ( $class, $field ) = @_;
    return $class->new( 'stddev_pop', $class->_operand($field) );
}

sub var_samp {
    my ( $class, $field ) = @_;
    return $class->new( 'var_samp', $class->_operand($field) );
}

sub var_pop {
    my ( $class, $field ) = @_;
    return $class->new( 'var_pop', $class->_operand($field) );
}

sub stddev   { my ( $class, $field ) = @_; return $class->stddev_samp($field); }
sub variance { my ( $class, $field ) = @_; return $class->var_samp($field); }

sub true_count {
    my ( $class, $field ) = @_;
    return $class->new( 'true_count', $class->_operand($field) );
}

sub false_count {
    my ( $class, $field ) = @_;
    return $class->new( 'false_count', $class->_operand($field) );
}

sub ratio_of_sums {
    my ( $class, $numerator, $denominator ) = @_;
    return $class->new(
        'ratio_of_sums',
        $class->_operand($numerator),
        $class->_operand($denominator)
    );
}

sub true_percentage {
    my ( $class, $field ) = @_;
    return $class->new( 'true_percentage', $class->_operand($field) );
}

sub grouping {
    my ( $class, @fields ) = @_;
    @fields = @{ $fields[0] } if @fields == 1 && ref( $fields[0] ) eq 'ARRAY';
    return $class->new( 'grouping', [ map { $class->_operand($_) } @fields ] );
}

sub window {
    my ( $class, $function, $arguments, %over ) = @_;
    _known_options( \%over, [qw(partition_by order_by frame)], 'window' );
    $function = defined($function) ? lc("$function") : '';
    $function = { stddev => 'stddev_samp', variance => 'var_samp' }->{$function}
      // $function;
    $arguments //= [];
    $arguments = [$arguments] unless ref($arguments) eq 'ARRAY';
    my %field_arguments = map { $_ => 1 } qw(
      sum avg min max count first_value last_value nth_value lag lead
      stddev_samp stddev_pop var_samp var_pop
    );
    my @arguments = map {
        my $index = $_;
        my $value = $arguments->[$index];
        blessed($value)                 && $value->isa(__PACKAGE__) ? $value
          : $field_arguments{$function} && $index == 0 ? $class->field($value)
          : $class->literal($value)
    } 0 .. $#$arguments;
    my $partition = $over{partition_by} // [];
    $partition = [$partition] unless ref($partition) eq 'ARRAY';
    my $orders = $over{order_by} // [];
    $orders = [$orders] unless ref($orders) eq 'ARRAY';
    my @orders = map {
        my ( $field, $direction ) = ref($_) eq 'ARRAY' ? @$_ : ( $_, 'asc' );
        [
            $class->_operand($field),
            defined($direction) ? lc("$direction") : 'asc'
        ]
    } @$orders;
    return $class->new(
        'window',
        $function,
        \@arguments,
        {
            partition_by => [ map { $class->_operand($_) } @$partition ],
            order_by     => \@orders,
            ( exists( $over{frame} ) ? ( frame => $over{frame} ) : () ),
        }
    );
}

sub row_number {
    my ( $class, %over ) = @_;
    return $class->window( 'row_number', [], %over );
}

sub rank {
    my ( $class, %over ) = @_;
    return $class->window( 'rank', [], %over );
}

sub dense_rank {
    my ( $class, %over ) = @_;
    return $class->window( 'dense_rank', [], %over );
}

sub window_sum {
    my ( $class, $field, %over ) = @_;
    return $class->window( 'sum', [$field], %over );
}

sub window_avg {
    my ( $class, $field, %over ) = @_;
    return $class->window( 'avg', [$field], %over );
}

sub lag {
    my ( $class, $field, $offset, $default, %over ) = @_;
    $offset //= 1;
    my @arguments = ( $field, $offset );
    push @arguments, $default if defined $default;
    return $class->window( 'lag', \@arguments, %over );
}

sub lead {
    my ( $class, $field, $offset, $default, %over ) = @_;
    $offset //= 1;
    my @arguments = ( $field, $offset );
    push @arguments, $default if defined $default;
    return $class->window( 'lead', \@arguments, %over );
}

# Names a group of a text field by one of its spellings, the same in every query
# over the same rows, also where the collation takes several as equal.
sub _group_spelling {
    my ( $class, $field ) = @_;
    return $class->new( 'group_spelling', $class->_operand($field) );
}

# The number of the first of these conditions that holds, or their count.
sub _first_match {
    my ( $class, @conditions ) = @_;
    return $class->new( 'first_match', @conditions );
}

sub dimension_display {
    my ( $class, $display_field, $dimension_key ) = @_;
    return $class->new(
        'dimension_display',
        $class->_operand($display_field),
        $class->_operand($dimension_key),
    );
}

# Bounded rows also serve a declared to-one relationship; consumers check
# cardinality using a second row instead of silently choosing one.
sub related_rows {
    my ( $class, $association, $fields, %options ) = @_;
    my $expr = $class->related_collection( $association, $fields, %options );
    return $class->new( 'related_rows', @{ $expr->arguments } );
}

sub related_collection {
    my ( $class, $association, $fields, %options ) = @_;
    _known_options(
        \%options,
        [qw(filters order_by limit after aggregate values)],
        'related collection'
    );
    Selecto::Error->throw( 'invalid_query',
        'related collection association is invalid' )
      unless defined($association)
      && !ref($association)
      && "$association" =~
      /\A[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*\z/;
    Selecto::Error->throw( 'invalid_query',
        'related collection fields must be an array' )
      unless ref($fields) eq 'ARRAY';
    my @fields = map {
        if ( !ref($_) ) {
            "$_";
        }
        elsif ( ref($_) eq 'HASH' ) {
            Selecto::Error->throw( 'invalid_query',
                'related collection field requires key and expression',
              )
              unless defined( $_->{key} )
              && !ref( $_->{key} )
              && length("$_->{key}")
              && blessed( $_->{expression} )
              && $_->{expression}->isa(__PACKAGE__)
              && !
              grep { $_ ne 'key' && $_ ne 'expression' && $_ ne 'stringify' }
              keys %$_;

            # Keys become JSON object keys in SQL text; only identifier paths
            # are accepted so no quoting rule of any dialect is relied upon.
            Selecto::Error->throw( 'invalid_query',
                'related collection key must be an identifier path',
              )
              unless "$_->{key}" =~
              /\A[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*\z/;
            Selecto::Error->throw( 'invalid_query',
                'related collection stringify must be boolean',
            ) if exists( $_->{stringify} ) && ref( $_->{stringify} );
            {
                key        => "$_->{key}",
                expression => $_->{expression},
                (
                    exists( $_->{stringify} )
                    ? ( stringify => !!$_->{stringify} )
                    : ()
                )
            };
        }
        else {
            Selecto::Error->throw( 'invalid_query',
                'related collection field is invalid' );
        }
    } @$fields;
    my $filters = $options{filters} // [];
    Selecto::Error->throw( 'invalid_query',
        'related collection filters must be an array' )
      unless ref($filters) eq 'ARRAY';
    my @filters = map {
        my ( $field, $value ) = ref($_) eq 'ARRAY' ? @$_ : ();
        Selecto::Error->throw( 'invalid_query',
            'related collection filter is invalid' )
          unless ref($_) eq 'ARRAY'
          && @$_ == 2
          && defined($field)
          && !ref($field)
          && "$field" =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
        [ "$field", $value ];
    } @$filters;
    my $orders = $options{order_by} // [];
    Selecto::Error->throw( 'invalid_query',
        'related collection ordering must be an array' )
      unless ref($orders) eq 'ARRAY';
    my @orders = map {
        my ( $field, $direction ) = ref($_) eq 'ARRAY' ? @$_ : ();
        Selecto::Error->throw( 'invalid_query',
            'related collection ordering is invalid' )
          unless ref($_) eq 'ARRAY'
          && @$_ == 2
          && defined($field)
          && !ref($field)
          && "$field" =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/
          && defined($direction)
          && !ref($direction)
          && "$direction" =~ /\A(?:asc|desc)\z/i;
        [ "$field", lc("$direction") ];
    } @$orders;
    my $limit = $options{limit};
    if ( defined $limit ) {
        Selecto::Error->throw( 'invalid_query',
            'per-parent collection limit is invalid' )
          unless !ref($limit) && "$limit" =~ /\A[1-9][0-9]*\z/;
        Selecto::Error->throw( 'invalid_query',
            'per-parent collection limit requires ordering' )
          unless @orders;
        $limit = int($limit);
    }
    my $after = $options{after};
    if ( defined $after ) {
        Selecto::Error->throw( 'invalid_query',
'per-parent collection cursor requires a limit, parent key, and ordering values'
          )
          unless defined($limit)
          && ref($after) eq 'HASH'
          && keys(%$after) == 2
          && exists( $after->{parent_key} )
          && exists( $after->{values} )
          && defined( $after->{parent_key} )
          && !ref( $after->{parent_key} )
          && ref( $after->{values} ) eq 'ARRAY';
        $after = {
            parent_key => $after->{parent_key},
            values     => [ @{ $after->{values} } ],
        };
    }
    my $aggregate = $options{aggregate};
    if ( defined $aggregate ) {
        Selecto::Error->throw( 'invalid_query',
'related aggregate requires one scalar field and no ordering or limit'
          )
          unless !ref($aggregate)
          && ( $aggregate eq 'sum' || $aggregate eq 'count' )
          && @fields == 1
          && !ref( $fields[0] )
          && !@orders
          && !defined($limit)
          && !defined($after);
    }
    my $values = $options{values} ? 1 : 0;
    Selecto::Error->throw( 'invalid_query',
        'related values require one scalar child field' )
      if $values
      && ( @fields != 1 || ref( $fields[0] ) || defined($aggregate) );
    return
         @filters
      || @orders
      || defined($limit)
      || defined($after)
      || defined($aggregate)
      || $values
      ? $class->new(
        'related_collection',
        "$association",
        \@fields,
        {
            ( @filters            ? ( filters   => \@filters )  : () ),
            ( @orders             ? ( order_by  => \@orders )   : () ),
            ( defined($limit)     ? ( limit     => $limit )     : () ),
            ( defined($after)     ? ( after     => $after )     : () ),
            ( defined($aggregate) ? ( aggregate => $aggregate ) : () ),
            ( $values             ? ( values    => 1 )          : () ),
        }
      )
      : $class->new( 'related_collection', "$association", \@fields );
}

sub related_sum {
    my ( $class, $association, $field, %options ) = @_;
    return $class->related_collection( $association, [$field], %options,
        aggregate => 'sum' );
}

sub related_count {
    my ( $class, $association, $field, %options ) = @_;
    return $class->related_collection( $association, [$field], %options,
        aggregate => 'count' );
}

# One list of scalars per parent row, instead of related_collection's list of
# records.
sub related_values {
    my ( $class, $association, $field, %options ) = @_;
    _known_options(
        \%options,
        [qw(filters order_by limit after)],
        'related values'
    );
    return $class->related_collection( $association, [$field], %options,
        values => 1 );
}

sub text_search {
    my ( $class, $fields, $query, %options ) = @_;
    _known_options( \%options, [qw(configuration mode)], 'text search' );
    $fields = [$fields] unless ref($fields) eq 'ARRAY';
    return $class->new(
        'text_search',
        [ map { $class->_operand($_) } @$fields ],
        $class->literal($query),
        {
            configuration => $options{configuration} // 'simple',
            mode          => $options{mode}          // 'plain',
        },
    );
}

sub text_rank {
    my ( $class, $fields, $query, %options ) = @_;
    _known_options( \%options, [qw(configuration mode)], 'text rank' );
    $fields = [$fields] unless ref($fields) eq 'ARRAY';
    return $class->new(
        'text_rank',
        [ map { $class->_operand($_) } @$fields ],
        $class->literal($query),
        {
            configuration => $options{configuration} // 'simple',
            mode          => $options{mode}          // 'plain',
        },
    );
}

sub bucket {
    my ( $class, $field, $specification ) = @_;
    return $class->new( 'bucket', $class->_operand($field), $specification );
}

sub count_bucket {
    my ( $class, $field, $minimum, $maximum, $mode ) = @_;
    return $class->new(
        'count_bucket',
        $class->_operand($field),
        {
            minimum => $minimum,
            maximum => $maximum,
            mode    => $mode // 'numeric'
        },
    );
}

sub datetime_format {
    my ( $class, $field, $format, %options ) = @_;
    _known_options( \%options, [qw(timezone)], 'datetime format' );
    my $timezone = _timezone( $options{timezone} );
    return $class->new( 'datetime_format', $class->_operand($field),
        "$format", ( defined($timezone) ? $timezone : () ) );
}

my %TRUNC_UNIT =
  map { $_ => 1 } qw(second minute hour day week month quarter year);

# The start of the period holding a date or time, as a timestamp.
sub date_trunc {
    my ( $class, $unit, $value, %options ) = @_;
    _known_options( \%options, [qw(timezone)], 'date_trunc' );
    Selecto::Error->throw( 'invalid_query',
        'date_trunc unit must be one of '
          . join( ', ', sort keys %TRUNC_UNIT ) )
      unless defined($unit) && !ref($unit) && $TRUNC_UNIT{$unit};
    my $timezone = _timezone( $options{timezone} );
    return $class->new( 'date_trunc', $class->_operand($value),
        "$unit", ( defined($timezone) ? $timezone : () ) );
}

sub _timezone {
    my ($timezone) = @_;
    return unless defined $timezone;
    require DateTime::TimeZone;
    Selecto::Error->throw( 'invalid_query',
        'timezone must be a valid IANA timezone name' )
      if ref($timezone) || !DateTime::TimeZone->is_valid_name("$timezone");
    return "$timezone";
}

sub date_shortcut {
    my ( $class, $field, $shortcut ) = @_;
    require Selecto::DateShortcut;
    Selecto::Error->throw( 'invalid_query', 'date shortcut is not available' )
      unless Selecto::DateShortcut->valid($shortcut);
    return $class->new( 'date_shortcut', $class->_operand($field),
        "$shortcut" );
}

sub on {
    my ( $class, $field, $value ) = @_;
    require Selecto::DateShortcut;
    Selecto::DateShortcut->period($value);
    return $class->new( 'on', $class->_operand($field), $value );
}

sub epoch_datetime {
    my ( $class, $field ) = @_;
    return $class->new( 'epoch_datetime', $class->_operand($field) );
}

# A governed computed value built from the closed Selecto::ValueExpression AST,
# for example ['divide', ['field', 'hourly_rate_cents'], ['literal', 100]].
sub value {
    my ( $class, $ast, %options ) = @_;
    require Selecto::ValueExpression;
    local $_CONSTRUCTION_LIMITS = $options{limits} // (
        defined( $options{budget} )
        ? $options{budget}->limits
        : $_CONSTRUCTION_LIMITS
    );
    return $class->new( 'value',
        Selecto::ValueExpression->parse( $ast, %options ) );
}

# Typed helpers for the value AST. An operand is a field path, a field or
# literal expression, another value expression, or a value AST.
sub coalesce {
    my ( $class, @values ) = @_;
    return $class->_value_of(
        [ 'coalesce', map { $class->_value_node($_) } @values ] );
}

# The value AST has no nullif; a CASE without ELSE yields the same NULL. The
# comparison must be a filter, so both sides are fields or a literal.
sub nullif {
    my ( $class, $value, $other ) = @_;
    my ( $left, $right ) = map { $class->_value_node($_) } ( $value, $other );
    Selecto::Error->throw( 'invalid_value_expression',
        'nullif compares a field with a field or a literal' )
      unless $left->[0] eq 'field'
      && ( $right->[0] eq 'field' || $right->[0] eq 'literal' );

    # Nothing equals NULL, so NULLIF(x, NULL) is x.
    return $class->_value_of($left)
      if $right->[0] eq 'literal' && !defined $right->[1];
    my $field     = $left->[1];
    my $different = [ 'ne', $field, $right->[1] ];
    $different = [ 'or', [ 'ne', $field, $right ], [ 'is_null', $right->[1] ] ]
      if $right->[0] eq 'field';
    return $class->_value_of( [ 'case', [ $different, $left ] ] );
}

# case([$when, $then], ..., else => $value)
sub case {
    my ( $class, @branches ) = @_;
    my @else;
    if ( @branches >= 2 && !ref( $branches[-2] ) && $branches[-2] eq 'else' ) {
        @else = ( [ 'else', $class->_value_node( $branches[-1] ) ] );
        splice @branches, -2;
    }
    Selecto::Error->throw( 'invalid_value_expression',
        'case requires [condition, value] pairs and an optional else value' )
      if !@branches || grep { ref($_) ne 'ARRAY' || @$_ != 2 } @branches;
    return $class->_value_of(
        [
            'case',
            (
                map {
                    [ _filter_node( $_->[0] ), $class->_value_node( $_->[1] ) ]
                } @branches
            ),
            @else
        ]
    );
}

sub cast {
    my ( $class, $value, $type ) = @_;
    return $class->_value_of( [ 'cast', $class->_value_node($value), $type ] );
}

sub json_text {
    my ( $class, $field, $path ) = @_;
    return $class->_value_of( [ 'json_text', _field_path($field), $path ] );
}

sub add      { return shift->_arithmetic( 'add',      @_ ); }
sub subtract { return shift->_arithmetic( 'subtract', @_ ); }
sub multiply { return shift->_arithmetic( 'multiply', @_ ); }
sub divide   { return shift->_arithmetic( 'divide',   @_ ); }

sub _arithmetic {
    my ( $class, $operator, @operands ) = @_;
    return $class->_value_of(
        [ $operator, map { $class->_value_node($_) } @operands ] );
}

sub _value_of {
    my ( $class, $ast ) = @_;
    return $class->value( $ast, allow_unsettled => 1 );
}

sub _value_node {
    my ( $class, $value ) = @_;
    return $value if ref($value) eq 'ARRAY';
    if ( blessed($value) && $value->isa(__PACKAGE__) ) {
        return [ 'field', $value->arguments->[0] ] if $value->kind eq 'field';
        if ( $value->kind eq 'literal' ) {
            require Selecto::ValueExpression;
            return Selecto::ValueExpression->host_literal(
                $value->arguments->[0] );
        }
        return $value->arguments->[0] if $value->kind eq 'value';
    }
    Selecto::Error->throw( 'invalid_value_expression',
        'a value operand must be a field, a literal or a value expression' )
      if !defined($value) || ref($value);
    return [ 'field', "$value" ];
}

sub _field_path {
    my ($field) = @_;
    return $field->arguments->[0]
      if blessed($field)
      && $field->isa(__PACKAGE__)
      && $field->kind eq 'field';
    return $field;
}

# The portable filter AST of a CASE condition, which may be given as that AST
# or as one of the predicates the AST can say.
sub _filter_node {
    my ($condition) = @_;
    return $condition
      unless blessed($condition) && $condition->isa(__PACKAGE__);
    my ( $kind, $arguments ) = ( $condition->kind, $condition->arguments );
    return [ $kind, map { _filter_node($_) } @{ $arguments->[0] } ]
      if $kind eq 'and' || $kind eq 'or';
    return [ $kind, _filter_node( $arguments->[0] ) ] if $kind eq 'not';
    return [
        $kind, $arguments->[0],
        ( @$arguments > 1 ? _filter_node( $arguments->[1] ) : () )
      ]
      if $kind eq 'exists';
    Selecto::Error->throw( 'invalid_value_expression',
        "case conditions cannot use $kind" )
      unless $kind =~
/\A(?:eq|ne|gt|gte|lt|lte|between|in|not_in|on|date_shortcut|is_null|not_null|json_contains|json_exists|array_contains|array_contained|array_overlap|(?:starts_with|text_contains|ends_with)(?:_ci)?)\z/
      && $arguments->[0]->kind eq 'field';
    my ( $field, @operands ) = @$arguments;
    return [
        $kind,
        $field->arguments->[0],
        map {
                !( blessed($_) && $_->isa(__PACKAGE__) ) ? $_
              : $_->kind eq 'literal'                    ? $_->arguments->[0]
              : $_->kind eq 'field' ? [ 'field', $_->arguments->[0] ]
              : Selecto::Error->throw( 'invalid_value_expression',
                'case conditions compare fields and literals' )
        } @operands
    ];
}

sub is_null {
    my ( $class, $field ) = @_;
    return $class->new( 'is_null', $class->_operand($field) );
}

sub not_null {
    my ( $class, $field ) = @_;
    return $class->new( 'not_null', $class->_operand($field) );
}

sub eq {
    my ( $class, $field, $value ) = @_;
    return $class->_binary( 'eq', $field, $value );
}

sub ne {
    my ( $class, $field, $value ) = @_;
    return $class->_binary( 'ne', $field, $value );
}

sub gt {
    my ( $class, $field, $value ) = @_;
    return $class->_binary( 'gt', $field, $value );
}

sub gte {
    my ( $class, $field, $value ) = @_;
    return $class->_binary( 'gte', $field, $value );
}

sub lt {
    my ( $class, $field, $value ) = @_;
    return $class->_binary( 'lt', $field, $value );
}

sub lte {
    my ( $class, $field, $value ) = @_;
    return $class->_binary( 'lte', $field, $value );
}

sub starts_with {
    my ( $class, $field, $prefix ) = @_;
    Selecto::Error->throw( 'invalid_query',
        'starts_with requires a string prefix' )
      if !defined($prefix) || ref($prefix);
    return $class->_binary( 'starts_with', $field, "$prefix" );
}

sub starts_with_ci {
    my ( $class, $field, $prefix ) = @_;
    Selecto::Error->throw( 'invalid_query',
        'starts_with_ci requires a string prefix' )
      if !defined($prefix) || ref($prefix);
    return $class->_binary( 'starts_with_ci', $field, "$prefix" );
}

# Literal substring and suffix matches; LIKE wildcards in the value are escaped.
sub text_contains {
    my ( $class, $field, $text ) = @_;
    Selecto::Error->throw( 'invalid_query',
        'text_contains requires a string value' )
      if !defined($text) || ref($text);
    return $class->_binary( 'text_contains', $field, "$text" );
}

sub text_contains_ci {
    my ( $class, $field, $text ) = @_;
    Selecto::Error->throw( 'invalid_query',
        'text_contains_ci requires a string value' )
      if !defined($text) || ref($text);
    return $class->_binary( 'text_contains_ci', $field, "$text" );
}

sub ends_with {
    my ( $class, $field, $suffix ) = @_;
    Selecto::Error->throw( 'invalid_query',
        'ends_with requires a string suffix' )
      if !defined($suffix) || ref($suffix);
    return $class->_binary( 'ends_with', $field, "$suffix" );
}

sub ends_with_ci {
    my ( $class, $field, $suffix ) = @_;
    Selecto::Error->throw( 'invalid_query',
        'ends_with_ci requires a string suffix' )
      if !defined($suffix) || ref($suffix);
    return $class->_binary( 'ends_with_ci', $field, "$suffix" );
}

sub between {
    my ( $class, $field, $start, $end ) = @_;
    my $lo = blessed($start)
      && $start->isa(__PACKAGE__) ? $start : $class->literal($start);
    my $hi =
      blessed($end) && $end->isa(__PACKAGE__) ? $end : $class->literal($end);
    return $class->new( 'between', $class->_operand($field), $lo, $hi, );
}

sub in {
    my ( $class, $field, @values ) = @_;
    @values = @{ $values[0] } if @values == 1 && ref( $values[0] ) eq 'ARRAY';
    return $class->new( 'in', $class->_operand($field), [@values] );
}

sub not_in {
    my ( $class, $field, @values ) = @_;
    @values = @{ $values[0] } if @values == 1 && ref( $values[0] ) eq 'ARRAY';
    return $class->new( 'not_in', $class->_operand($field), [@values] );
}

# Array predicates compare an array field with a bound, element-typed list:
# contains (field has every value), contained (every element is a value), and
# overlap (field has at least one value). NULL arrays never match.
sub array_contains {
    my ( $class, $field, @values ) = @_;
    return $class->_array_predicate( 'array_contains', $field, @values );
}

sub array_contained {
    my ( $class, $field, @values ) = @_;
    return $class->_array_predicate( 'array_contained', $field, @values );
}

sub array_overlap {
    my ( $class, $field, @values ) = @_;
    return $class->_array_predicate( 'array_overlap', $field, @values );
}

sub _array_predicate {
    my ( $class, $kind, $field, @values ) = @_;
    @values = @{ $values[0] } if @values == 1 && ref( $values[0] ) eq 'ARRAY';
    Selecto::Error->throw( 'invalid_query',
        "$kind requires a non-empty list of scalar values" )
      unless @values && !grep { !defined($_) || ref($_) } @values;
    return $class->new( $kind, $class->_operand($field), [@values] );
}

# JSON containment: the field's document contains the bound document.
sub json_contains {
    my ( $class, $field, $document ) = @_;
    require JSON::PP;
    Selecto::Error->throw( 'invalid_query',
        'json_contains requires a JSON value' )
      unless !ref($document)
      || ref($document) eq 'HASH'
      || ref($document) eq 'ARRAY'
      || JSON::PP::is_bool($document);
    return $class->new( 'json_contains', $class->_operand($field), $document );
}

# True when the JSON path exists, also when its value is JSON null. Segments
# follow the rules of the json_text value expression.
sub json_exists {
    my ( $class, $field, $path ) = @_;
    require Selecto::ValueExpression;
    my ( undef, $name, $segments ) = @{ Selecto::ValueExpression->parse(
            [ 'json_text', _field_path($field), $path ]
        )
    };
    return $class->new( 'json_exists', $class->field($name), $segments );
}

# Comparison with any or all rows of an uncorrelated one-column subquery:
# compare_any($operator, $left, $domain, $query), or a callback returning a
# configured query in place of ($domain, $query).
sub compare_any {
    my ( $class, @arguments ) = @_;
    return $class->_quantified( 'any', @arguments );
}

sub compare_all {
    my ( $class, @arguments ) = @_;
    return $class->_quantified( 'all', @arguments );
}

sub _quantified {
    my ( $class, $quantifier, $operator, $left, @source ) = @_;
    Selecto::Error->throw( 'invalid_query',
        'quantified comparison operator must be eq, ne, gt, gte, lt, or lte' )
      unless defined($operator)
      && !ref($operator)
      && $operator =~ /\A(?:eq|ne|gt|gte|lt|lte)\z/;
    require Selecto::Query;

    # A callback is called by the method of the query that takes the expression
    # (where, select, group_by, order_by), with the engine of that query.
    if ( @source == 1 && ref( $source[0] ) eq 'CODE' ) {
        my $pending = $class->new( 'quantified', $class->_operand($left),
            "$operator", $quantifier, {} );
        $pending->{arguments}[3]{callback} = $source[0];
        $_CALLBACKS = 1;
        return $pending;
    }
    my ( $domain, $query ) =
      Selecto::Query->_operand_source( "compare_$quantifier", undef, @source );
    Selecto::Error->throw( 'invalid_query',
        'quantified subquery must select exactly one column' )
      unless @{ $query->selections } == 1;
    return $class->new( 'quantified', $class->_operand($left),
        "$operator", $quantifier, { domain => $domain, query => $query } );
}

# An expression with the callbacks of its quantified comparisons called for $query.
sub _with_called_sources {
    my ( $class, $value, $query ) = @_;
    return $value
      unless $_CALLBACKS
      && grep { !defined $_->[0] } $class->quantified_sources($value);
    return $class->_call_sources( $value, $query );
}

sub _call_sources {
    my ( $class, $value, $query ) = @_;
    if ( ref($value) eq 'ARRAY' ) {
        return [ map { $class->_call_sources( $_, $query ) } @$value ];
    }
    if ( ref($value) eq 'HASH' ) {
        return {
            map { ( $_ => $class->_call_sources( $value->{$_}, $query ) ) }
              keys %$value
        };
    }
    return $value unless blessed($value) && $value->isa(__PACKAGE__);
    my ( $kind, @arguments ) = ( $value->{kind}, @{ $value->{arguments} } );
    return $value if $kind eq 'field' || $kind eq 'literal';
    my $called;
    if ( $kind eq 'quantified' && $arguments[3]{callback} ) {
        my ( $domain, $source ) =
          Selecto::Query->_operand_source( "compare_$arguments[2]", $query,
            $arguments[3]{callback} );
        $called =
          $class->_quantified( @arguments[ 2, 1, 0 ], $domain, $source );
    }
    else {
        $called = $class->new( $kind,
            map { $class->_call_sources( $_, $query ) } @arguments );
    }
    return defined( $value->{alias_name} )
      ? $called->as( $value->{alias_name} )
      : $called;
}

# The domain, query and call of every quantified subquery in an expression tree.
sub quantified_sources {
    my ( $class, $value ) = @_;
    my @sources;
    my @pending = ($value);
    while (@pending) {
        my $node = pop @pending;
        my $type = ref($node) or next;
        if ( $type eq 'ARRAY' ) {
            push @pending, grep { ref } @$node;
        }
        elsif ( $type eq 'HASH' ) { push @pending, values %$node }
        elsif ( $type eq __PACKAGE__
            || blessed($node) && $node->isa(__PACKAGE__) )
        {
            my $kind = $node->{kind};
            next if $kind eq 'field' || $kind eq 'literal';
            my $arguments = $node->{arguments};
            push @sources,
              [
                @{ $arguments->[3] }{qw(domain query)},
                "compare_$arguments->[2]"
              ]
              if $kind eq 'quantified';
            push @pending, @$arguments;
        }
    }
    return @sources;
}

sub all {
    my ( $class, @expressions ) = @_;
    @expressions = @{ $expressions[0] }
      if @expressions == 1 && ref( $expressions[0] ) eq 'ARRAY';
    return $class->new( 'and', [@expressions] );
}

sub any {
    my ( $class, @expressions ) = @_;
    @expressions = @{ $expressions[0] }
      if @expressions == 1 && ref( $expressions[0] ) eq 'ARRAY';
    return $class->new( 'or', [@expressions] );
}

sub not {
    my ( $class, $expression ) = @_;
    return $class->new( 'not', $expression );
}

# The predicate is relative to the reached relation. Keep its tree intact:
# prefixing belongs to compilation and dependency inspection, not construction.
sub exists {
    my ( $class, $path, @predicate ) = @_;
    Selecto::Error->throw( 'invalid_query',
        'exists requires an association path and at most one predicate' )
      unless @_ >= 2
      && @_ <= 3
      && defined($path)
      && !ref($path)
      && "$path" =~ /\A[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*\z/
      && ( !@predicate
        || blessed( $predicate[0] ) && $predicate[0]->isa(__PACKAGE__) );
    return $class->new( 'exists', "$path", @predicate );
}

# Filter trees share the configured operation budget, including nesting.
sub from_filter_ast {
    my ( $class, $filter, $depth, $budget ) = @_;
    $budget //= Selecto::OperationBudget->new( code => 'invalid_query' );
    local $_CONSTRUCTION_LIMITS = $budget->limits;
    $budget->check_tree( $filter, label => 'filter expression' );
    return $class->_from_filter_ast( $filter, $depth // 0, $budget );
}

sub _from_filter_ast {
    my ( $class, $filter, $depth, $budget ) = @_;
    $depth //= 0;
    Selecto::Error->throw( 'invalid_query',
        'filter expression is nested too deeply' )
      if $depth > $budget->limits->get('max_expression_depth');
    Selecto::Error->throw( 'invalid_query',
        'filter expression must be a non-empty array' )
      unless ref($filter) eq 'ARRAY' && @$filter;
    my ( $operator, @arguments ) = @$filter;
    Selecto::Error->throw( 'invalid_query', 'filter operator must be a scalar' )
      if !defined($operator) || ref($operator);
    $operator = lc "$operator";

    if ( $operator eq 'and' || $operator eq 'or' ) {
        my $items = @arguments == 1
          && ref( $arguments[0] ) eq 'ARRAY' ? $arguments[0] : \@arguments;
        Selecto::Error->throw( 'invalid_query',
            "$operator filter requires expressions" )
          unless @$items;
        $budget->limits->check_count(
            'max_expression_arity', scalar(@$items),
            'invalid_query',        'filter fan-out'
        );
        my @expressions =
          map { $class->_from_filter_ast( $_, $depth + 1, $budget ) } @$items;
        return $operator eq 'and'
          ? $class->all( \@expressions )
          : $class->any( \@expressions );
    }
    if ( $operator eq 'not' ) {
        Selecto::Error->throw( 'invalid_query',
            'not filter requires one expression' )
          unless @arguments == 1;
        return $class->not(
            $class->_from_filter_ast( $arguments[0], $depth + 1, $budget ) );
    }

    if ( $operator eq 'exists' ) {
        Selecto::Error->throw( 'invalid_query',
            'exists requires a path and an optional filter' )
          unless @arguments == 1 || @arguments == 2;
        return $class->exists( $arguments[0],
              @arguments == 2
            ? $class->_from_filter_ast( $arguments[1], $depth + 1, $budget )
            : () );
    }

    my ( $field, $value, $end ) = @arguments;
    if ( $operator =~ /\A(?:array_contains|array_contained|array_overlap)\z/ ) {
        Selecto::Error->throw( 'invalid_query',
            "$operator filter requires a field and a value list" )
          unless @arguments == 2 && ref($value) eq 'ARRAY';
        if ( my $ref_expr = $class->_filter_ref_operand($value) ) {
            return $class->new( $operator,
                $class->field( _filter_field($field) ), $ref_expr );
        }
        $budget->limits->check_count(
            'max_filter_values', scalar(@$value),
            'invalid_query',     'array members'
        );
        $budget->_consume_values( $value, 'array member' );
        return $class->can($operator)
          ->( $class, _filter_field($field), $value );
    }
    if ( $operator eq 'json_contains' ) {
        Selecto::Error->throw( 'invalid_query',
            'json_contains filter requires a field and a document' )
          unless @arguments == 2;
        if ( my $ref_expr = $class->_filter_ref_operand($value) ) {
            return $class->new( 'json_contains',
                $class->field( _filter_field($field) ), $ref_expr );
        }

        # The whole document was admitted before cloning; charge its exact JSON
        # parameter now, after a bounded traversal made encoding safe.
        $budget->consume_value(
            Cpanel::JSON::XS->new->canonical->allow_nonref(1)
              ->utf8->encode($value),
            label => 'JSON containment value'
        );
        return $class->json_contains( _filter_field($field), $value );
    }
    Selecto::Error->throw( 'invalid_query',
        'filter field must be a governed field name' )
      unless defined($field)
      && !ref($field)
      && "$field" =~ /\A[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*\z/;
    if ( $operator eq 'is_null' || $operator eq 'not_null' ) {
        Selecto::Error->throw( 'invalid_query',
            "$operator filter accepts only a field" )
          unless @arguments == 1;
        return $operator eq 'is_null'
          ? $class->is_null($field)
          : $class->not_null($field);
    }
    if ( $operator eq 'in' || $operator eq 'not_in' ) {
        Selecto::Error->throw( 'invalid_query',
            "$operator filter requires a non-empty value list" )
          unless @arguments == 2
          && ref($value) eq 'ARRAY'
          && @$value;
        if ( my $ref_expr = $class->_filter_ref_operand($value) ) {
            return $class->new( $operator, $class->field($field), $ref_expr );
        }
        my $limits = $budget->limits;
        my $cnt    = scalar @$value;
        $limits->check_count( 'max_filter_values', $cnt,
            'invalid_query', "$operator members" );
        my $all_plain = 1;
        my $pbytes    = 0;
        if ( ref($limits) eq 'Selecto::Limits' ) {
            my $vmax = $limits->{max_value_bytes};
            for my $item (@$value) {
                if (
                    ref($item)
                    || ( Selecto::OperationBudget::_CORE_BOOL
                        && builtin::is_bool($item) )
                  )
                {
                    $all_plain = 0;
                    last;
                }
                my $tmp = $item;
                my $b   = defined($tmp) ? do { use bytes; length($tmp) } : 0;
                if ( $b > $vmax ) {
                    $all_plain = 0;
                    last;
                }
                $pbytes += $b;
            }
            if ($all_plain) {
                my $ptotal =
                  ( $budget->{counts}{max_parameter_bytes} // 0 ) + $pbytes;
                if (   $ptotal <= $limits->{max_parameter_bytes}
                    && $pbytes <= $limits->{max_parameter_bytes} )
                {
                    $budget->{counts}{max_parameter_bytes} = $ptotal;
                    my $fexpr = $class->field($field);
                    if ( $class eq __PACKAGE__ ) {
                        my $m0 = Selecto::OperationBudget->measured_of($fexpr);
                        my $nodes = 3 + ( $m0 ? $m0->[0] : 0 ) + $cnt;
                        my $depth = $m0 ? 1 + $m0->[2] : 2;
                        $depth = 2 if $depth < 2;
                        my $tbytes = ( $m0 ? $m0->[1] : 0 ) + $pbytes;
                        if (   $m0
                            && $nodes <= $limits->{max_expression_nodes}
                            && $depth <= $limits->{max_expression_depth}
                            && $tbytes <= $limits->{max_state_bytes} )
                        {
                            my $self = bless {
                                kind       => $operator,
                                arguments  => [ $fexpr, [@$value] ],
                                alias_name => undef,
                            }, $class;
                            return _measured( $self, $nodes, $tbytes,
                                $depth + 1 );
                        }
                    }
                    return $class->new( $operator, $fexpr, [@$value] );
                }
            }
        }
        my ( @members, @lit_members );
        for my $item (@$value) {
            if ( !ref($item) ) {
                push @members,     $item;
                push @lit_members, $item;
            }
            elsif ( my $ref_expr = $class->_filter_ref_operand($item) ) {
                push @members, $ref_expr;
            }
            else {
                Selecto::Error->throw( 'invalid_query',
                    "$operator filter requires literal or reference items" )
                  if !_is_json_boolean($item);
                my $lit = $item ? 1 : 0;
                push @members,     $lit;
                push @lit_members, $lit;
            }
        }
        $budget->_consume_values( \@lit_members, "$operator member" )
          if @lit_members;
        return $operator eq 'in'
          ? $class->in( $field, \@members )
          : $class->not_in( $field, \@members );
    }
    if ( $operator eq 'on' ) {
        Selecto::Error->throw( 'invalid_query',
            'on filter requires a field and a period string' )
          unless @arguments == 2;
        my $expression = $class->on( $field, $value );
        $budget->consume_value( $value, label => 'on period' );
        return $expression;
    }
    if ( $operator eq 'date_shortcut' ) {
        Selecto::Error->throw( 'invalid_query',
            'date_shortcut filter requires a field and a shortcut name' )
          unless @arguments == 2 && defined($value) && !ref($value);
        my $expression = $class->date_shortcut( $field, $value );
        $budget->consume_value( $value, label => 'date_shortcut' );
        return $expression;
    }
    if ( $operator eq 'between' ) {
        Selecto::Error->throw( 'invalid_query',
            'between filter requires two bounds' )
          unless @arguments == 3;
        my @bounds;
        for my $bound ( $value, $end ) {
            if ( my $ref_expr = $class->_filter_ref_operand($bound) ) {
                push @bounds, $ref_expr;
            }
            else {
                Selecto::Error->throw( 'invalid_query',
                    'between filter requires literal or reference bounds' )
                  if ref($bound) && !_is_json_boolean($bound);
                my $lit = _filter_literal($bound);
                $budget->consume_value( $lit, label => 'between bound' );
                push @bounds, $lit;
            }
        }
        return $class->between( $field, $bounds[0], $bounds[1] );
    }
    $operator = 'ne' if $operator eq 'neq';
    Selecto::Error->throw( 'invalid_query',
        "unsupported filter operator $operator" )
      unless $operator =~
/\A(?:eq|ne|gt|gte|lt|lte|(?:starts_with|text_contains|ends_with)(?:_ci)?)\z/;
    Selecto::Error->throw( 'invalid_query',
        "$operator filter requires a value" )
      unless @arguments == 2;
    if ( $operator =~ /\A(?:starts_with|text_contains|ends_with)(?:_ci)?\z/ ) {
        if ( my $ref_expr = $class->_filter_ref_operand($value) ) {
            return $class->_binary( $operator, $field, $ref_expr );
        }
        Selecto::Error->throw( 'invalid_query',
            "$operator requires a string value" )
          if !defined($value) || ref($value);
        $budget->consume_value( $value, label => 'text filter value' );
        return $class->$operator( $field, $value );
    }
    my $right;
    if ( !ref($value) ) {
        $value = $value ? 1 : 0
          if Selecto::OperationBudget::_CORE_BOOL && builtin::is_bool($value);
        $budget->consume_value( $value, label => 'filter value' );
        $right = $class->literal($value);
    }
    else {
        $right = $class->_filter_ref_operand($value);
        if ( !$right ) {
            Selecto::Error->throw( 'invalid_query',
                "$operator filter value must be a literal or reference" )
              if !_is_json_boolean($value);
            $value = _filter_literal($value);
            $budget->consume_value( $value, label => 'filter value' );
            $right = $class->literal($value);
        }
    }
    return $class->new( $operator, $class->field($field), $right );
}

sub _filter_ref_operand {
    my ( $class, $value ) = @_;
    return
         unless ref($value) eq 'ARRAY'
      && ( @$value == 1 || @$value == 2 )
      && defined( $value->[0] )
      && !ref( $value->[0] );
    my $tag = "$value->[0]";
    if ( $tag eq 'now' && @$value == 1 ) {
        return $class->_now;
    }
    return unless @$value == 2;
    if ( $tag eq 'field' ) {
        Selecto::Error->throw( 'invalid_query',
            'field reference requires a governed field name' )
          unless defined( $value->[1] )
          && !ref( $value->[1] )
          && "$value->[1]" =~
          /\A[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*\z/;
        return $class->field( $value->[1] );
    }
    if ( $tag eq 'context' ) {
        Selecto::Error->throw( 'invalid_query',
            'context reference requires a non-empty name' )
          unless defined( $value->[1] )
          && !ref( $value->[1] )
          && length("$value->[1]");
        return $class->context( $value->[1] );
    }
    if ( $tag eq 'this' ) {
        Selecto::Error->throw( 'invalid_query',
            'this reference requires a column name' )
          unless defined( $value->[1] )
          && !ref( $value->[1] )
          && "$value->[1]" =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
        return $class->this_col( $value->[1] );
    }
    return;
}

# A decoded JSON boolean in a filter AST is the literal 1 or 0, as domain
# defaults and query-library parameters already read it.
sub _is_json_boolean {
    return blessed( $_[0] ) && $_[0]->isa('JSON::PP::Boolean') ? 1 : 0;
}

sub _filter_literal {
    return _is_json_boolean( $_[0] ) ? ( $_[0] ? 1 : 0 ) : $_[0];
}

# Every field path an expression reads, in argument order: field operands,
# value-expression dependencies and related-collection children (whose
# named fields, filters and orderings are relative to the association;
# expression fields carry full paths). Arrays and hashes of expressions are
# walked in order.
sub field_references {
    my ( $class, $value ) = @_;
    if ( blessed($value) && $value->isa('Selecto::Expression') ) {
        my ( $kind, $arguments ) = ( $value->kind, $value->arguments );
        return ( $arguments->[0] ) if $kind eq 'field';
        return ()
          if $kind eq 'literal'
          || $kind eq 'context'
          || $kind eq 'this'
          || $kind eq 'now';
        if ( $kind eq 'exists' ) {
            return
              map { "$arguments->[0].$_" }
              $class->field_references( $arguments->[1] );
        }
        if ( $kind eq 'value' ) {
            require Selecto::ValueExpression;
            return Selecto::ValueExpression->dependencies( $arguments->[0] );
        }
        if ( $kind eq 'related_rows' ) {
            my ( $association, $fields, $options ) = @$arguments;
            $options //= {};
            return (
                (
                    map {
                        !ref($_)
                          ? "$association.$_"
                          : $class->field_references( $_->{expression} )
                    } @$fields
                ),
                (
                    map { "$association.$_->[0]" }
                      @{ $options->{filters} // [] },
                    @{ $options->{order_by} // [] }
                ),
            );
        }
        if ( $kind eq 'related_collection' ) {
            my ( $association, $fields, $options ) = @$arguments;
            $options = {} unless ref($options) eq 'HASH';
            return (
                (
                    map {
                        !ref($_)
                          ? "$association.$_"

                    # A nested collection's association is relative to this one.
                          : $_->{expression}->kind eq 'related_collection'
                          ? ( map { "$association.$_" }
                              $class->field_references( $_->{expression} ) )
                          : $class->field_references( $_->{expression} )
                    } @{ ref($fields) eq 'ARRAY' ? $fields : [] }
                ),
                (
                    map { "$association.$_->[0]" }
                      @{ $options->{filters} // [] },
                    @{ $options->{order_by} // [] }
                ),
            );
        }
        return map { $class->field_references($_) } @$arguments;
    }
    return map { $class->field_references($_) } @$value
      if ref($value) eq 'ARRAY';
    return map { $class->field_references( $value->{$_} ) } sort keys %$value
      if ref($value) eq 'HASH';
    return ();
}

# Association paths read by EXISTS, including nodes with no field operands.
# Public callers must check these as well as field_references.
sub association_references {
    my ( $class, $value ) = @_;
    if ( blessed($value) && $value->isa(__PACKAGE__) ) {
        my $args = $value->arguments;
        if ( $value->kind eq 'value' ) {
            require Selecto::ValueExpression;
            return Selecto::ValueExpression->association_dependencies(
                $args->[0] );
        }
        return ( $args->[0],
            map { "$args->[0].$_" }
              $class->association_references( $args->[1] ) )
          if $value->kind eq 'exists';
        return map { $class->association_references($_) } @$args;
    }
    return map { $class->association_references($_) } @$value
      if ref($value) eq 'ARRAY';
    return
      map { $class->association_references( $value->{$_} ) } sort keys %$value
      if ref($value) eq 'HASH';
    return ();
}

# Validate relationship-only reads too: an unconditioned EXISTS still probes
# its target. A relation with no exposed fields is unavailable to the public.
sub validate_references {
    my ( $class, $domain, $value, %options ) = @_;

    # A subquery reads a domain of its own, which the caller's field checks
    # say nothing about.
    Selecto::Error->throw( 'invalid_query',
        'filter contains an unavailable field or association' )
      if $options{public} && $class->quantified_sources($value);
    my $ok = eval {
        my @paths  = $class->association_references($value);
        my @fields = $class->field_references($value);

        # A dotted operand also traverses every intermediate association,
        # including hops with no public fields of their own.
        for my $field (@fields) {
            ( my $parent = $field ) =~ s/\.[^.]+\z// or next;
            push @paths, $parent;
        }
        for my $path (@paths) {
            my @parts = split /\./, $path;
            for my $i ( 0 .. $#parts ) {
                my $hop  = join( '.', @parts[ 0 .. $i ] );
                my $edge = $domain->resolve_association($hop)->{association};
                Selecto::Error->throw( 'invalid_query',
                    'association is not exposed' )
                  if $options{public}
                  && !grep { $domain->field_is_public("$hop.$_") }
                  keys %{ $edge->fields };
            }
        }
        for my $field ( $class->field_references($value) ) {
            $domain->resolve($field);
            Selecto::Error->throw( 'invalid_query',
                'filter field is not exposed' )
              if $options{public} && !$domain->field_is_public($field);
        }
        1;
    };
    return 1 if $ok;
    my $error = $@;
    die $error unless blessed($error) && $error->isa('Selecto::Error');
    Selecto::Error->throw( 'invalid_query',
        'filter contains an unavailable field or association' );
}

sub _filter_field {
    my ($field) = @_;
    Selecto::Error->throw( 'invalid_query',
        'filter field must be a governed field name' )
      unless defined($field)
      && !ref($field)
      && "$field" =~ /\A[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*\z/;
    return "$field";
}

sub _binary {
    my ( $class, $kind, $field, $value ) = @_;

    # A binary comparison normally binds its right-hand value as a literal.
    # Preserve an explicit expression there, though, so domains can safely
    # compare two governed fields (for example, id <> parent_id).
    my $right =
      blessed($value) && $value->isa(__PACKAGE__)
      ? $value
      : $class->literal($value);
    return $class->new( $kind, $class->_operand($field), $right );
}

sub _operand {
    my ( $class, $value ) = @_;
    return $value if blessed($value) && $value->isa('Selecto::Expression');
    return $class->field($value);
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

sub as {
    my ( $self, $name ) = @_;
    if ( $self->{kind} eq 'quantified' && $self->{arguments}[3]{callback} ) {
        return bless { %$self, alias_name => "$name" }, ref($self);
    }
    my ( $bytes, $nodes, $depth ) =
      Selecto::OperationBudget->new( code => 'invalid_query' )
      ->check_composed_tree(
        $self,
        label           => 'expression alias',
        allowed_classes => [
            'Selecto::Expression',
            ( $self->{kind} eq 'quantified' ? @OPERAND_CLASSES : () )
        ]
      );
    my $copy = bless {
        kind       => $self->{kind},
        arguments  => [ map { _clone($_) } @{ $self->{arguments} } ],
        alias_name => "$name",
      },
      ref($self);
    return $copy unless defined $depth;

    # The same record under another alias: the argument list's share of the
    # measure just taken, which counted this expression as the tree's root.
    use bytes;
    return _measured(
        $copy,
        $nodes - 3,
        $bytes -
          _KEY_BYTES -
          length( $self->{kind} ) -
          length( $self->{alias_name} // '' ),
        $depth
    );
}

sub kind { return $_[0]->{kind}; }

sub arguments {
    return [ map { ref($_) ? _clone($_) : $_ } @{ $_[0]->{arguments} } ];
}
sub alias_name { return $_[0]->{alias_name}; }

sub _clone {
    my ($value) = @_;

    # Scalars are copied inline; only references recurse.
    return [ map { ref($_) ? _clone($_) : $_ } @$value ]
      if ref($value) eq 'ARRAY';
    return {
        map {
            (
                $_ => ref( $value->{$_} )
                ? _clone( $value->{$_} )
                : $value->{$_}
            )
        } keys %$value
    } if ref($value) eq 'HASH';
    return $value;
}

1;

__END__

=head1 NAME

Selecto::Expression - fields, predicates, aggregates and other query expressions

=head1 SYNOPSIS

  use Selecto::Expression;

  my $recent = Selecto::Expression->all(
      Selecto::Expression->eq('status', 'shipped'),
      Selecto::Expression->between('ordered_on', '2026-01-01', '2026-03-31'),
      Selecto::Expression->any(
          Selecto::Expression->in('region', [qw(north east)]),
          Selecto::Expression->starts_with_ci('customer.name', 'acme'),
      ),
  );

  my $revenue = Selecto::Expression->sum('total')->as('revenue');

  # The same predicate from portable data, e.g. a JSON request body:
  my $filter = Selecto::Expression->from_filter_ast(
      ['and', [['eq', 'status', 'shipped'], ['gte', 'total', 100]]]);

=head1 DESCRIPTION

Expressions are small immutable trees. They name fields by dotted path and
carry literal values separately, so adapters always emit placeholders and
pass values as bound parameters. Nothing in an expression is ever pasted
into SQL text.

All constructors are class methods. Where an argument is a field, you can
pass a field path string or another expression; the right-hand side of a
comparison is a literal unless you pass an expression, which lets you compare
two governed fields (C<< Selecto::Expression->ne('id', Selecto::Expression->field('parent_id')) >>).

Some expressions need adapter capabilities. An adapter that cannot compile
one fails with C<unsupported_feature> or C<invalid_query> before execution.

=head1 OPERANDS

=head2 field

  Selecto::Expression->field('customer.name')

=head2 literal

  Selecto::Expression->literal(42)

=head2 as

  my $aliased = $expression->as('total_freight');

Returns a copy with a result-column alias.

=head1 PREDICATES

=head2 eq, ne, gt, gte, lt, lte

  Selecto::Expression->gte('total', '100.00')

=head2 between

  Selecto::Expression->between('ordered_on', $from, $to)

=head2 in

  Selecto::Expression->in('status', [qw(open pending)])
  Selecto::Expression->in('status', 'open', 'pending')

=head2 is_null, not_null

  Selecto::Expression->is_null('shipped_at')

=head2 starts_with, text_contains, ends_with

  Selecto::Expression->text_contains('name', '50%_off')

Literal prefix, substring and suffix matches. C<%>, C<_> and the escape
character in the value are escaped, so user input is never a LIKE pattern.
Each has a case-insensitive C<_ci> variant (C<starts_with_ci>,
C<text_contains_ci>, C<ends_with_ci>). Matching follows the database
collation. An empty prefix matches every non-null value.

=head2 all, any, not

  Selecto::Expression->all(@predicates)    # AND
  Selecto::Expression->any(@predicates)    # OR
  Selecto::Expression->not($predicate)

C<all> and C<any> also accept a single array reference.

=head2 exists

  Selecto::Expression->exists('orders', Selecto::Expression->gt('total', 500))
  Selecto::Expression->not(Selecto::Expression->exists('orders'))

A two-valued correlated existence test. Each hop in the declared association
path must reach a row; the optional predicate resolves at the target and may
contain dotted fields or nested C<exists>. Tenant pairs, scope keys, bridge
scope and fixed association policies apply on every hop. This preserves root
row grain and does not multiply root aggregates. A required predicate using
C<exists> cannot guard portable writes (C<query_rule_unsupported_field>).
Invalid paths, arity and inner fields throw C<invalid_query>.

=head2 from_filter_ast

  my $predicate = Selecto::Expression->from_filter_ast($ast);

Builds a predicate from the portable filter AST used by query-library
segments, computed predicate columns and API clients:

  ['and', [AST, ...]]           ['or', [AST, ...]]           ['not', AST]
  ['eq', FIELD, VALUE]          # also ne gt gte lt lte
  ['exists', PATH]             ['exists', PATH, AST]
  ['between', FIELD, LOW, HIGH]
  ['on', FIELD, PERIOD]        # absolute local year/month/day/hour/minute
  ['in', FIELD, [VALUE, ...]]
  ['is_null', FIELD]            ['not_null', FIELD]
  ['starts_with', FIELD, TEXT]  # also text_contains, ends_with and the _ci forms
  ['array_contains', FIELD, [VALUE, ...]]   # also array_contained, array_overlap
  ['json_contains', FIELD, {DOCUMENT}]

A comparison VALUE may be C<['field', PATH]> to compare two fields. A
decoded JSON boolean (C<JSON::PP::true> or C<false>) is read as the literal
C<1> or C<0>. Field
names must be dotted identifiers; anything else throws C<invalid_query>, as
does nesting C<and>, C<or> and C<not> more than 64 levels deep.

=head2 field_references

  my @paths = Selecto::Expression->field_references($expression_or_list);

Every field path an expression reads, in argument order: field operands,
the dependencies of computed values and the children, filters and orderings
of related collections (prefixed with their association). Literals add
nothing. Public surfaces use it to refuse expressions that read a field the
domain withholds (L<Selecto::Domain/field_is_public>).

=head2 association_references

Returns every association path tested by C<exists>, including tests without
an inner condition. Public surfaces must admit these paths as well as the
prefixed inner fields from C<field_references>.

=head1 AGGREGATES

=over 4

=item C<count> - C<COUNT(*)>

=item C<count_field($field)>, C<count_distinct($field)>

=item C<sum($field)>, C<sum_zero($field)> (null-safe sum), C<avg>, C<min>, C<max>

=item C<true_count($field)>, C<false_count($field)>

=item C<true_percentage($field)>

Percentage of true values among non-null booleans; null for an empty or
all-null group.

=item C<stddev_samp($field)>, C<stddev_pop>, C<var_samp>, C<var_pop>

Sample and population standard deviation and variance. C<stddev> and
C<variance> are the sample forms, which are null for fewer than two values.
Requires the C<statistical_aggregates> capability.

=item C<grouping(@expressions)>

The SQL C<GROUPING()> marker for rollup queries; see
L<Selecto::Query/group_by_rollup>.

=back

=head1 WINDOW FUNCTIONS

  Selecto::Expression->window_sum('total',
      partition_by => ['customer_id'],
      order_by     => [['id', 'asc']],
      frame        => {type => 'rows', start => 'unbounded_preceding', end => 'current_row'},
  )->as('running_total');

C<row_number>, C<rank>, C<dense_rank>, C<window_sum>, C<window_avg>,
C<lag($field, $offset, $default, %over)> and C<lead(...)> are shortcuts for
C<< window($function, \@arguments, %over) >>, which accepts the allowlisted
functions C<row_number rank dense_rank percent_rank cume_dist ntile lag lead
first_value last_value nth_value count sum avg min max stddev_samp stddev_pop
var_samp var_pop>. Frames take
C<type> (C<rows>, C<range> or C<groups>) and C<start>/C<end> boundaries:
C<unbounded_preceding>, C<current_row>, C<unbounded_following>,
C<< {preceding => N} >> or C<< {following => N} >>. Requires the
C<window_functions> capability.

=head1 RELATED COLLECTIONS

  Selecto::Expression->related_collection('lines', [qw(sku quantity)],
      order_by => [['sku', 'asc']], limit => 20)->as('lines');
  Selecto::Expression->related_sum('lines', 'quantity')->as('units');
  Selecto::Expression->related_count('lines', 'id')->as('line_count');

A correlated JSON array of child rows, or a correlated scalar aggregate, over
a to-many association. The outer query keeps one row per root record and the
association is not joined into it. Options: C<filters> (C<[[field, value]]>
equalities), C<order_by> (C<[[field, direction]]>), C<limit> (per parent,
requires C<order_by>) and C<after> (a keyset cursor). Field entries may also
be C<< {key => 'name', expression => $expression} >>.

L<Selecto::Engine/all> and L<Selecto::Engine/stream> return a collection
column as an array reference of hash references, one per child, keyed by
the field keys: integers are numbers, decimals their exact decimal string,
booleans C<1> or C<0>, nested collections are decoded the same way and a
parent without children has C<[]>; see L<Selecto::CollectionValues>.

  # {columns => ['id', 'lines'],
  #  rows => [[101, [{sku => 'PALLET-48', quantity => 2}, ...]], [102, []]]}

C<< related_values($association, $field, %options) >> gives one list of plain
values per parent, C<['PALLET-48', ...]>, from one scalar child field. Its
options, limits, decoding and empty list are those of C<related_collection>.

=head2 trim, structured_compare, related_rows

C<trim($field)> removes space padding through the native adapter.
C<structured_compare($field, $operator, $value)> accepts C<eq>, C<neq>, C<in>
and C<not_in> over declared JSON/array fields using bound values on PostgreSQL
and JSON-backed values on SQLite. Other adapters refuse explicitly.
C<related_rows> has the same arguments and bounds as C<related_collection> and
also permits declared one relationships. A consumer can request two rows to
check singleton cardinality before presenting its result.

=head1 DATES AND TIMES

=head2 datetime_format

  Selecto::Expression->datetime_format('ordered_at', 'month')
  Selecto::Expression->datetime_format('ordered_at', 'us_datetime',
      timezone => 'America/New_York')

Formats a date or time with an allowlisted format name (C<iso8601>,
C<rfc3339_millis>, C<epoch_seconds>, C<epoch_milliseconds>, C<day>,
C<time>, C<day_hour>, C<day_minute>, C<week>, C<iso_week>, C<iso_week_date>,
C<month>, C<quarter>, C<year>, C<month_of_year>, C<day_of_month>, C<day_of_week>,
C<day_of_week_num>, C<day_of_year>, C<hour>, C<timezone_offset>, and the
display formats C<us_date> (C<10/08/2026>) and C<us_datetime>
(C<10/08/2026 2:30 PM>)). Use the same expression in C<select>, C<group_by>
and C<order_by>. The C<timezone> option shows this value in an IANA time
zone, as L<Selecto::Query/use_timezone> does for a whole query, without
changing how filters compare the field. PostgreSQL and
DuckDB implement these; other adapters fail closed. The instant formats
(C<iso8601> of a C<utc_datetime>, C<rfc3339_millis>, the epochs and
C<timezone_offset>) read a C<utc_datetime> column declared
C<< storage => 'naive_utc' >> as C<(column AT TIME ZONE 'UTC')>, with or
without L<Selecto::Query/use_timezone>.

=head2 date_trunc

  Selecto::Expression->date_trunc('month', 'ordered_at')
  Selecto::Expression->date_trunc('day', 'ordered_at', timezone => 'America/Denver')

The start of the C<second>, C<minute>, C<hour>, C<day>, C<week> (from
Monday), C<month>, C<quarter> or C<year> holding a field's value: a timestamp,
not text, for C<select>, C<group_by>, C<order_by> and filters. An instant
(C<utc_datetime>, C<epoch_datetime>) is truncated in C<timezone>, else in the
zone of the read, and stays an instant; a literal compared with it is read in
the same zone. Naive timestamps and dates take no C<timezone>. Requires the
C<date_trunc> capability.

=head2 on

  Selecto::Expression->on('ordered_at', '2026-01-15')
  Selecto::Expression->from_filter_ast(['not', ['on', 'ordered_at', '2026-01']])

Matches an absolute calendar period with inclusive start and exclusive next
start. Values are strings: C<YYYY>, C<YYYY-MM>, C<YYYY-MM-DD>,
C<YYYY-MM-DDTHH>, or C<YYYY-MM-DDTHH:MM>; a space may replace C<T>.
Seconds, offsets, fractions, year zero and impossible calendar values are
C<invalid_query> errors. Only temporal fields (including computed fields) are
admitted; C<date> refuses hour/minute precision.

C<utc_datetime> and C<epoch_datetime> bounds use the effective read timezone:
request, trusted default, then sampled session zone. SQLite and UTC-only
adapters use UTC. Bounds are computed with C<period_instant_ranges>; epoch
bounds are seconds and C<naive_utc> storage receives UTC wall-time bounds.
DST days have their actual length, a missing hour matches nothing, and a
repeated hour covers both occurrences. Repeated minutes match both occurrences
as a union of half-open ranges.
C<datetime>/C<naive_datetime> compare wall clocks, and C<date> compares dates.
Stored columns remain unwrapped for index use. SQLite compares a C<utc_datetime>
by the instant that its text names, and first by its date, for the index.
C<as_of> does not move the
period. The generic C<not> wrapper composes with C<on>.

=head2 date_shortcut

  Selecto::Expression->date_shortcut('ordered_at', 'this_quarter')

True when a date or time is within a L<Selecto::DateShortcut> period. The
sampled or trusted read date determines its local start and next start. Absolute
shortcuts on instant fields reuse C<on>'s calendar engine to convert those
bounds to instants, then compare the raw column. Epoch bounds remain numbers;
projections, formats and local buckets retain timezone conversion. Recurring
C<*_all_years> shortcuts remain local month/day bucket comparisons. SQLite
retains UTC normalization for offset-bearing timestamp text.

=head2 epoch_datetime

Treats a numeric epoch column as an instant.

=head2 bucket, count_bucket

  Selecto::Expression->bucket('price', {kind => 'numeric_increment', increment => 50})

Adapter-compiled bucketing for aggregate views. Bucket kinds include
C<numeric_increment>, C<year_increment>, C<text_prefix>, C<numeric_ranges>,
C<elapsed_days_ranges>, C<date_relative_ranges>, C<year_ranges> and
C<month_ranges>. A C<month_ranges> boundary is a number of calendar months
ago: 0 is the current month, 1 the month before, so C<{minimum =E<gt> 3,
maximum =E<gt> 5}> covers the three months from five to three months ago.
C<count_bucket($field, $minimum, $maximum)> counts values within bounds.

=head1 POSTGRESQL-ONLY EXPRESSIONS

=over 4

=item C<text_search($fields, $query, configuration => 'simple', mode => 'plain')>

=item C<text_rank($fields, $query, ...)>

Full-text search and rank. Configurations and modes are allowlisted; the
search text is bound.

=item C<array_contains($field, @values)>, C<array_contained(...)>, C<array_overlap(...)>

Array predicates over a column declared with an C<items> type. Each value is
bound and the list is cast to the element type. Null arrays never match.

=item C<json_contains($field, $document)>

JSON containment with an object, array, string, number, Boolean or JSON null
(C<undef>) bound as canonical JSON. Structural comparison preserves JSON types.

=back

=head1 OTHER EXPRESSIONS

=head2 value

  Selecto::Expression->value(['divide', ['field', 'cents'], ['literal', 100]])->as('dollars')

A computed value from the closed AST in L<Selecto::ValueExpression>,
type-checked against the engine's domain. Requires the C<value_expressions>
capability (PostgreSQL, DuckDB).

=head2 coalesce, nullif, case, cast, json_text, add, subtract, multiply, divide

  Selecto::Expression->coalesce('nickname', 'name')
  Selecto::Expression->nullif('code', Selecto::Expression->literal(''))
  Selecto::Expression->case(
      [Selecto::Expression->gt('total', 100), Selecto::Expression->literal('large')],
      else => Selecto::Expression->literal('small'))
  Selecto::Expression->cast('id', 'string')
  Selecto::Expression->json_text('document', ['address', 'city'])
  Selecto::Expression->multiply('price', 'quantity')

These build the same AST as C<value>. A string operand is a field path; give
text as a C<literal>. Operands may be other value expressions, and C<case>
conditions are predicates or filter ASTs. C<nullif> compares a field with a
field or a literal.

The text of a C<literal> stays as it is, C<'00701'> too. It is read as a number
only beside operands that are numbers, and in arithmetic. An AST names its type:
C<['literal', '00701', 'string']>.

=head2 json_exists

  Selecto::Expression->json_exists('document', ['address', 'city'])

True when the path exists in a JSON field, also when its value is JSON null.
Segments follow the rules of C<json_text>; a number is an array index or an
object key. Requires the C<json_exists> capability.

=head2 compare_any, compare_all

  Selecto::Expression->compare_all('gt', 'total', $domain, $query)
  Selecto::Expression->compare_any('eq', 'id', sub {
      my ($engine) = @_;
      $engine->with_scope(tenant => $tenant)->query->select('id');
  })

Compares a value (C<eq>, C<ne>, C<gt>, C<gte>, C<lt>, C<lte>) with the rows of
an uncorrelated subquery that selects one column. C<compare_all> is true and
C<compare_any> false for no rows, and a null among the rows follows SQL. The
subquery is a source of its own, governed as in
L<Selecto::Query/SET OPERATIONS>. A callback is called when C<where>, C<select>, C<group_by> or C<order_by>
adds the comparison to a query, with the engine of that query (C<undef> when it has
none). Requires the C<quantified_comparison>
capability.

=head2 dimension_display

  Selecto::Expression->dimension_display('ref_status.description', 'status_id')

Displays a star-dimension label while grouping by its key.

=head1 INSPECTION

C<kind>, C<arguments> (a deep copy) and C<alias_name> expose an expression's
structure for adapters and tools.

=head1 SEE ALSO

L<Selecto>, L<Selecto::Query>, L<Selecto::ValueExpression>, L<Selecto::DateFormat>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
