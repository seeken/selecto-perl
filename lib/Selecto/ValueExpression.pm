package Selecto::ValueExpression;

use 5.034;
use strict;
use warnings;
use JSON::PP                 ();
use Scalar::Util             qw(blessed);
use Storable                 qw(dclone);
use Selecto::Error           ();
use Selecto::OperationBudget ();

# A closed, typed AST for governed computed values.
#
# Value expressions are portable data. They never carry SQL text: adapters
# compile each node, bind every literal and JSON path segment, and cast bound
# values to their declared types. The node set is deliberately small; a new
# node needs a certification case before it is added.
#
#   ['field', 'site.name']
#   ['literal', 100] / ['literal', 100, 'decimal']
#   ['coalesce', VALUE, VALUE, ...]
#   ['case', [FILTER, VALUE], [FILTER, VALUE], ..., ['else', VALUE]]
#   ['add' | 'subtract' | 'multiply' | 'divide', VALUE, VALUE]
#   ['round', VALUE, PLACES]
#   ['cast', VALUE, TYPE]
#   ['json_text', FIELD_PATH, [SEGMENT, ...]]
#   ['lower' | 'upper', VALUE]
#   ['concat', VALUE, VALUE, ...]
#   ['days_between' | 'hours_between' | 'fractional_days_between', START, END]
#   ['current_timestamp'] / ['temporal_coalesce', START, END]
#   ['clamp_zero', NUMERIC_VALUE]
#   ['previous', COLUMN]   (recursive member steps only: the previous level's row)
#
# FILTER is the portable filter AST accepted by
# Selecto::Expression->from_filter_ast.

my %ARITHMETIC    = map { $_ => 1 } qw(add subtract multiply divide);
my %CASE_FUNCTION = map { $_ => 1 } qw(lower upper);
my %CAST_TYPE =
  map { $_ => 1 } qw(string integer decimal boolean date utc_datetime);
my $PATH    = qr/\A[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*\z/;
my $SEGMENT = qr/\A(?:[A-Za-z0-9_]+)\z/;

# Maps declared column types onto the categories value expressions check.
sub category {
    my ( $class, $type ) = @_;
    return 'other' unless defined($type) && !ref($type);
    my $name = lc "$type";
    return 'string'  if $name =~ /\A(?:string|text|varchar|char|citext|uuid)\z/;
    return 'integer' if $name =~ /\A(?:integer|int|bigint|smallint)\z/;
    return 'decimal'
      if $name =~ /\A(?:decimal|numeric|float|double|real|money)\z/;
    return 'boolean'        if $name eq 'boolean';
    return 'date'           if $name eq 'date';
    return 'epoch_datetime' if $name eq 'epoch_datetime';
    return 'datetime'
      if $name =~
      /\A(?:utc_datetime|datetime|naive_datetime|timestamp|timestamptz)\z/;
    return 'json' if $name =~ /\A(?:jsonb|json)\z/;
    return 'other';
}

sub _category_of_cast {
    my ($type) = @_;
    return __PACKAGE__->category(
        $type eq 'utc_datetime' ? 'utc_datetime' : $type );
}

# The type of a literal that the helpers of Selecto::Expression were given as
# text that looks like a number, until settle() reads the other operands. It is
# not part of the portable AST.
use constant UNSETTLED => 'unsettled';

# Structural validation that needs no domain. Returns a normalized deep copy.
our $_ALLOW_PREVIOUS  = 0;
our $_ALLOW_UNSETTLED = 0;
our $_BUDGET;

sub parse {
    my ( $class, $ast, %options ) = @_;
    local $_ALLOW_PREVIOUS  = $options{allow_previous}  ? 1 : 0;
    local $_ALLOW_UNSETTLED = $options{allow_unsettled} ? 1 : 0;
    local $_BUDGET          = $options{budget} // Selecto::OperationBudget->new(
        ( defined( $options{limits} ) ? ( limits => $options{limits} ) : () ),
        code => 'invalid_value_expression' );
    $_BUDGET->check_tree( $ast, label => 'value expression' );
    return _parse( $ast, 'value expression' );
}

sub _parse {
    my ( $node, $label ) = @_;
    _fail("$label must be a non-empty array")
      unless ref($node) eq 'ARRAY' && @$node;
    my ( $operator, @arguments ) = @$node;
    $operator //= '';
    _fail("$label operator must be a string")
      if !defined($operator) || ref($operator);
    $operator = lc "$operator";
    if ( $operator eq 'field' ) {
        _fail("$label field requires one governed path")
          unless @arguments == 1
          && defined( $arguments[0] )
          && !ref( $arguments[0] )
          && "$arguments[0]" =~ $PATH;
        return [ 'field', "$arguments[0]" ];
    }
    if ( $operator eq 'previous' ) {
        _fail("$label previous is available only in a recursive member step")
          unless $_ALLOW_PREVIOUS;
        _fail("$label previous requires one column name")
          unless @arguments == 1
          && defined( $arguments[0] )
          && !ref( $arguments[0] )
          && "$arguments[0]" =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
        return [ 'previous', "$arguments[0]" ];
    }
    if ( $operator eq 'literal' ) {
        _fail("$label literal requires a value and an optional type")
          unless @arguments == 1 || @arguments == 2;
        my ( $value, $type ) = @arguments;
        if ( JSON::PP::is_bool($value) ) {
            $type //= 'boolean';
            $value = $value ? 1 : 0;
        }
        _fail("$label literal value must be a scalar") if ref($value);
        _fail(
"$label literal value must not be null; use a nullable field or case"
        ) unless defined $value;
        $_BUDGET->consume_value( $value, label => 'value expression literal' );
        if ( defined $type ) {
            _fail( "$label literal type must be one of "
                  . join( ', ', sort( 'bigint', keys %CAST_TYPE ) ) )
              unless !ref($type)
              && ( $CAST_TYPE{$type}
                || $type eq 'bigint'
                || $_ALLOW_UNSETTLED && $type eq UNSETTLED );
        }
        else {
            # The same rule in every runtime: digits are integer, digits with a
            # fractional part are decimal, and anything else is a string.
            $type =
                "$value" =~ /\A-?\d+\z/      ? 'integer'
              : "$value" =~ /\A-?\d+\.\d+\z/ ? 'decimal'
              :                                'string';
        }
        return [ 'literal', $value, "$type" ];
    }
    if ( $operator eq 'coalesce' || $operator eq 'concat' ) {
        _fail("$label $operator requires at least two values")
          unless @arguments >= 2;
        $_BUDGET->limits->check_count(
            'max_expression_arity',     scalar(@arguments),
            'invalid_value_expression', 'value expression arity'
        );
        return [
            $operator,
            map { _parse( $_, "$label $operator argument" ) } @arguments
        ];
    }
    if ( $ARITHMETIC{$operator} ) {
        _fail("$label $operator requires exactly two values")
          unless @arguments == 2;
        return [
            $operator,
            map { _parse( $_, "$label $operator operand" ) } @arguments
        ];
    }
    if ( $CASE_FUNCTION{$operator} ) {
        _fail("$label $operator requires exactly one value")
          unless @arguments == 1;
        return [ $operator,
            _parse( $arguments[0], "$label $operator argument" ) ];
    }
    if ( $operator eq 'current_timestamp' ) {
        _fail("$label current_timestamp takes no arguments") if @arguments;
        return ['current_timestamp'];
    }
    if ( $operator eq 'clamp_zero' ) {
        _fail("$label clamp_zero requires one value") unless @arguments == 1;
        return [ 'clamp_zero',
            _parse( $arguments[0], "$label clamp_zero value" ) ];
    }
    if ( $operator =~
/\A(?:days_between|hours_between|fractional_days_between|temporal_coalesce)\z/
      )
    {
        _fail("$label $operator requires a start and an end value")
          unless @arguments == 2;
        return [
            $operator,
            map { _parse( $_, "$label $operator operand" ) } @arguments
        ];
    }
    if ( $operator eq 'round' ) {
        my $places = $arguments[1];
        _fail("$label round requires a value and 0 to 20 decimal places")
          unless @arguments == 2
          && defined($places)
          && !ref($places)
          && _made_as_number($places)
          && $places =~ /\A(?:[0-9]|1[0-9]|20)\z/;
        return [
            'round', _parse( $arguments[0], "$label round value" ),
            int($places)
        ];
    }
    if ( $operator eq 'cast' ) {
        _fail("$label cast requires a value and a target type")
          unless @arguments == 2;
        my $type = $arguments[1];
        _fail( "$label cast type must be one of "
              . join( ', ', sort keys %CAST_TYPE ) )
          unless defined($type) && !ref($type) && $CAST_TYPE{$type};
        return [ 'cast', _parse( $arguments[0], "$label cast value" ),
            "$type" ];
    }
    if ( $operator eq 'json_text' ) {
        my ( $field, $segments ) = @arguments;
        _fail(
"$label json_text requires a field path and a non-empty segment list"
          )
          unless @arguments == 2
          && defined($field)
          && !ref($field)
          && "$field" =~ $PATH
          && ref($segments) eq 'ARRAY'
          && @$segments;
        $_BUDGET->limits->check_count(
            'max_json_path_segments',   scalar(@$segments),
            'invalid_value_expression', 'JSON path segments'
        );
        for my $segment (@$segments) {
            _fail(
"$label json_text segments must be letters, digits, or underscores"
              )
              unless defined($segment)
              && !ref($segment)
              && "$segment" =~ $SEGMENT;
            $_BUDGET->consume_value( $segment, label => 'JSON path segment' );
        }
        return [ 'json_text', "$field", [ map { "$_" } @$segments ] ];
    }
    if ( $operator eq 'case' ) {
        _fail("$label case requires at least one condition") unless @arguments;
        $_BUDGET->limits->check_count(
            'max_expression_arity',     scalar(@arguments),
            'invalid_value_expression', 'case branches'
        );
        my @branches;
        my $else;
        for my $index ( 0 .. $#arguments ) {
            my $branch = $arguments[$index];
            _fail("$label case branches must be arrays")
              unless ref($branch) eq 'ARRAY';
            if (   @$branch == 2
                && !ref( $branch->[0] )
                && defined( $branch->[0] )
                && lc("$branch->[0]") eq 'else' )
            {
                _fail("$label case else must be the last branch")
                  unless $index == $#arguments;
                $else = _parse( $branch->[1], "$label case else" );
                next;
            }
            _fail("$label case branches must be [condition, value]")
              unless @$branch == 2;
            require Selecto::Expression;

            # The containing value tree was already admitted. Share literal
            # accounting with conditions rather than resetting it per branch.
            my $ok = eval {
                Selecto::Expression->_from_filter_ast( $branch->[0], 0,
                    $_BUDGET );
                1;
            };
            _fail("$label case condition is not a valid filter") unless $ok;
            push @branches,
              [
                dclone( $branch->[0] ),
                _parse( $branch->[1], "$label case value" )
              ];
        }
        _fail("$label case requires at least one condition") unless @branches;
        return [
            'case', @branches,
            ( defined($else) ? ( [ 'else', $else ] ) : () )
        ];
    }
    _fail("unsupported value expression operator $operator");
}

# Every governed field path a value expression reads, including case conditions.
sub dependencies {
    my ( $class, $ast ) = @_;
    my %seen;
    return grep { !$seen{$_}++ } _dependencies($ast);
}

# Relationship-only CASE conditions read rows even when they name no field.
sub association_dependencies {
    my ( $class,    $node )      = @_;
    my ( $operator, @arguments ) = @$node;
    return () if $operator =~ /\A(?:literal|field|json_text|previous)\z/;
    if ( $operator eq 'case' ) {
        require Selecto::Expression;
        return map {
                $_->[0] eq 'else'
              ? $class->association_dependencies( $_->[1] )
              : (
                Selecto::Expression->association_references(
                    Selecto::Expression->from_filter_ast( $_->[0] )
                ),
                $class->association_dependencies( $_->[1] )
              )
        } @arguments;
    }
    return $class->association_dependencies( $arguments[0] )
      if $operator eq 'cast';
    return map { $class->association_dependencies($_) }
      grep { ref($_) eq 'ARRAY' } @arguments;
}

sub _dependencies {
    my ($node) = @_;
    my ( $operator, @arguments ) = @$node;
    return ( $arguments[0] )
      if $operator eq 'field' || $operator eq 'json_text';
    return () if $operator eq 'literal' || $operator eq 'previous';
    if ( $operator eq 'case' ) {
        my @paths;
        for my $branch (@arguments) {
            if ( $branch->[0] eq 'else' ) {
                push @paths, _dependencies( $branch->[1] );
            }
            else {
                require Selecto::Expression;
                push @paths,
                  _filter_fields(
                    Selecto::Expression->from_filter_ast( $branch->[0] ) );
                push @paths, _dependencies( $branch->[1] );
            }
        }
        return @paths;
    }
    if ( $operator eq 'cast' || $operator eq 'round' ) {
        return _dependencies( $arguments[0] );
    }
    return map { _dependencies($_) } @arguments;
}

sub _filter_fields {
    return Selecto::Expression->field_references( $_[0] );
}

# The literal of a value that the host gave a helper: a Perl number or text.
sub host_literal {
    my ( $class, $value ) = @_;
    return [ 'literal', $value ]
      if !defined($value) || ref($value) || JSON::PP::is_bool($value);
    return [
        'literal', $value,
        "$value" =~ /\A-?[0-9]+\z/ ? 'integer' : 'decimal'
      ]
      if _made_as_number($value);
    return [ 'literal', $value,
        "$value" =~ /\A[+-]?[0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?\z/
        ? UNSETTLED
        : 'string' ];
}

# Perl before 5.36 cannot tell a number that was once printed from text.
sub _made_as_number {
    if ( $] >= 5.036 ) {
        no if $] >= 5.036, warnings => 'experimental::builtin';
        return builtin::created_as_number( $_[0] );
    }
    require B;
    my $flags = B::svref_2object( \$_[0] )->FLAGS;
    return ( $flags & ( B::SVf_IOK() | B::SVf_NOK() ) )
      && !( $flags & B::SVf_POK() );
}

# The expression with a type for every unsettled literal. Text stays text: it is
# read as a number only beside operands that are numbers, in a coalesce, a case or
# arithmetic.
sub settle {
    my ( $class, $ast, $resolve ) = @_;
    return _unsettled($ast) ? _settle( $ast, $resolve ) : $ast;
}

sub _unsettled {
    my ($node) = @_;
    my ( $operator, undef, $type ) = map { $_ // '' } @$node;
    return $type eq UNSETTLED if $operator eq 'literal';
    return grep { _unsettled($_) } _operands($node);
}

# The value expressions directly inside one.
sub _operands {
    my ($node) = @_;
    my ( $operator, @arguments ) = @$node;
    $operator //= '';
    return map { $_->[1] } @arguments if $operator eq 'case';
    return
         if $operator eq 'field'
      || $operator eq 'literal'
      || $operator eq 'json_text'
      || $operator eq 'previous';
    return grep { ref } @arguments;
}

sub _settle {
    my ( $node, $resolve, $number ) = @_;
    my ( $operator, @arguments ) = @$node;
    return $node unless _unsettled($node);
    return [ 'literal', $arguments[0],
          !$number                   ? 'string'
        : "$arguments[0]" =~ /[.eE]/ ? 'decimal'
        :                              'integer' ]
      if $operator eq 'literal';
    if ( $operator eq 'case' ) {
        $number = _beside_number( $node, $resolve, $number );
        return [ 'case',
            map { [ $_->[0], _settle( $_->[1], $resolve, $number ) ] }
              @arguments ];
    }
    $number =
      $operator eq 'coalesce'
      ? _beside_number( $node, $resolve, $number )
      : $ARITHMETIC{$operator}
      || $operator eq 'clamp_zero'
      || $operator eq 'round';
    return [
        $operator,
        map { ref($_) ? _settle( $_, $resolve, $number ) : $_ } @arguments
    ];
}

# Whether the settled operands of a coalesce or a case are numbers, or else
# those of the expression around it.
sub _beside_number {
    my ( $node, $resolve, $around ) = @_;
    my ($category) = _settled_categories( $node, $resolve );
    return $around unless defined $category;
    return $category eq 'integer' || $category eq 'decimal';
}

sub _settled_categories {
    my ( $node, $resolve ) = @_;
    return map {
            !_unsettled($_)      ? _infer( $_, $resolve )
          : $_->[0] eq 'literal' ? ()
          : $_->[0] eq 'coalesce'
          || $_->[0] eq 'case' ? _settled_categories( $_, $resolve )
          : _infer( _settle( $_, $resolve ), $resolve )
    } _operands($node);
}

# Type inference against a resolver that returns the declared type of a field
# path (and dies for unknown paths). Returns the result category.
sub infer {
    my ( $class, $ast, %options ) = @_;
    my $resolve = $options{resolve} // Selecto::Error->throw( 'invalid_domain',
        'value expression inference requires a resolver' );
    return _infer( $class->settle( $ast, $resolve ), $resolve );
}

sub _infer {
    my ( $node, $resolve, $exact ) = @_;
    my ( $operator, @arguments ) = @$node;
    $operator //= '';
    if ( $operator eq 'field' ) {
        my $type = $resolve->( $arguments[0] );
        _type_error('round requires integer, bigint or decimal')
          if $exact && ( $type // '' ) !~ /\A(?:integer|bigint|decimal)\z/;
        return __PACKAGE__->category($type);
    }
    if ( $operator eq 'literal' ) {
        return _category_of_cast( $arguments[1] );
    }
    if ( $operator eq 'previous' ) {
        return _infer( [ 'field', [ 'previous', $arguments[0] ] ], $resolve,
            $exact );
    }
    if ( $operator eq 'coalesce' ) {
        my @categories = map { _infer( $_, $resolve, $exact ) } @arguments;
        return _common( \@categories, 'coalesce' );
    }
    if ( $operator eq 'round' ) {

        # The ordinary numeric categories combine float and decimal. Keep
        # the distinction through operations that inherit their inputs' type.
        my $type = _infer( $arguments[0], $resolve, 1 );
        _type_error('round requires integer, bigint or decimal')
          unless $type eq 'integer' || $type eq 'decimal';
        return 'decimal';
    }
    if ( $ARITHMETIC{$operator} ) {
        my @categories =
          map { _infer( $_, $resolve, $exact && $operator ne 'divide' ) }
          @arguments;
        for my $category (@categories) {
            _type_error("$operator requires numeric operands, found $category")
              unless $category eq 'integer' || $category eq 'decimal';
        }
        return 'decimal' if $operator eq 'divide';
        return ( grep { $_ eq 'decimal' } @categories ) ? 'decimal' : 'integer';
    }
    if ( $CASE_FUNCTION{$operator} ) {
        my $category = _infer( $arguments[0], $resolve );
        _type_error("$operator requires a string, found $category")
          unless $category eq 'string';
        return 'string';
    }
    if ( $operator eq 'concat' ) {
        _infer( $_, $resolve ) for @arguments;
        return 'string';
    }
    return 'datetime' if $operator eq 'current_timestamp';
    if ( $operator eq 'clamp_zero' ) {
        my $category = _infer( $arguments[0], $resolve );
        _type_error("clamp_zero requires a numeric operand")
          unless $category eq 'integer' || $category eq 'decimal';
        return $category;
    }
    if ( $operator =~
/\A(?:days_between|hours_between|fractional_days_between|temporal_coalesce)\z/
      )
    {
        for my $category ( map { _infer( $_, $resolve ) } @arguments ) {
            _type_error(
"$operator requires date, datetime or epoch_datetime operands, found $category"
              )
              unless $category eq 'date'
              || $category eq 'datetime'
              || $category eq 'epoch_datetime';
        }
        return 'datetime' if $operator eq 'temporal_coalesce';
        return $operator eq 'days_between' ? 'integer' : 'decimal';
    }
    if ( $operator eq 'cast' ) {
        _infer( $arguments[0], $resolve );
        return _category_of_cast( $arguments[1] );
    }
    if ( $operator eq 'json_text' ) {
        my $category = __PACKAGE__->category( $resolve->( $arguments[0] ) );
        _type_error("json_text requires a JSON field, found $category")
          unless $category eq 'json';
        return 'string';
    }
    if ( $operator eq 'case' ) {
        my @categories;
        for my $branch (@arguments) {
            if ( $branch->[0] ne 'else' ) {
                require Selecto::Expression;
                $resolve->($_)
                  for _filter_fields(
                    Selecto::Expression->from_filter_ast( $branch->[0] ) );
            }
            push @categories, _infer( $branch->[1], $resolve, $exact );
        }
        return _common( \@categories, 'case' );
    }
    _type_error("unsupported value expression operator $operator");
}

sub _common {
    my ( $categories, $label ) = @_;
    my %distinct = map { $_ => 1 } @$categories;
    return $categories->[0] if keys(%distinct) == 1;
    return 'decimal'
      if keys(%distinct) == 2 && $distinct{integer} && $distinct{decimal};
    _type_error( "$label values must share one type, found "
          . join( ', ', sort keys %distinct ) );
}

# Whether an inferred category satisfies a declared column type.
sub compatible {
    my ( $class, $declared, $inferred ) = @_;
    my $expected = $class->category($declared);
    return 1 if $expected eq $inferred;
    return 1 if $expected eq 'decimal' && $inferred eq 'integer';
    return 0;
}

sub _fail       { Selecto::Error->throw( 'invalid_value_expression', $_[0] ); }
sub _type_error { Selecto::Error->throw( 'invalid_value_expression', $_[0] ); }

1;

__END__

=head1 NAME

Selecto::ValueExpression - closed, typed AST for governed computed values

=head1 SYNOPSIS

  # A computed domain column:
  hourly_rate_dollars => {
      type => 'decimal',
      computed => {kind => 'expression',
          expression => ['divide', ['field', 'hourly_rate_cents'], ['literal', 100]]},
  },

  # The same AST in a single query:
  $engine->query->select('id',
      Selecto::Expression->value(['upper', ['field', 'name']])->as('shout'));

=head1 DESCRIPTION

Computed value expressions are written in a small, closed AST rather than SQL.
The AST is parsed and type-checked against the finished domain, every
literal and JSON path segment is bound, and adapters compile it to their own
dialect. Anything outside the node set is rejected when the domain is
parsed.

=head1 NODES

  ['field', PATH]                      a governed field, may cross associations
  ['literal', VALUE]                   bound; optionally ['literal', VALUE, TYPE]
  ['coalesce', NODE, NODE, ...]
  ['case', [CONDITION, NODE], ..., ['else', NODE]]   conditions use the filter AST
  ['add' | 'subtract' | 'multiply' | 'divide', NODE, NODE]
  ['round', NODE, PLACES]              0 to 20, halves away from zero
  ['cast', NODE, TYPE]                 string integer decimal boolean date utc_datetime
  ['json_text', FIELD, [SEGMENT, ...]] segments of letters, digits and underscores;
                                       a number is an array index or an object key
  ['lower' | 'upper', NODE]
  ['concat', NODE, NODE, ...]
  ['days_between' | 'hours_between' | 'fractional_days_between', START, END]
  ['current_timestamp']
  ['temporal_coalesce', START, END]
  ['clamp_zero', NUMERIC_VALUE]
  ['previous', COLUMN]                 only in recursive query-member steps

=head1 RULES

=over 4

=item *

Using a computed field in a selection, filter, grouping or ordering adds the
joins its expression reads. Computed fields may build on other computed
fields; cycles are rejected.

=item *

The result type must match the declared column type (an integer result
satisfies a declared C<decimal>).

=item *

C<divide> always produces a decimal, so integer operands never truncate.
C<concat> casts each operand to text and treats null as empty.
C<days_between> takes two date, datetime or epoch_datetime values and gives the whole
calendar days from the first to the second as an integer: the difference of
their dates whatever the times of day, negative when the second is earlier,
and null when either is null. C<hours_between> and C<fractional_days_between>
take the same operand types and return decimal elapsed units. C<current_timestamp>
is the database clock; C<temporal_coalesce> replaces a NULL temporal value with
its second operand, normalizing epochs and date midnights as duration operands.
C<clamp_zero> preserves NULL and replaces negative numeric results with zero.
See L<Selecto::Domain::Synthetic> for clock and time zone semantics.

=item *

A C<utc_datetime> literal, and text or a naive timestamp cast to
C<utc_datetime>, is the instant that its C<Z> or offset names, else a time of
the read's zone. A C<coalesce> or C<case> with one of these returns instants,
whatever else it chooses from.

=item *

Computed fields are read-only; write contracts cannot grant them.

=item *

The adapter needs the C<value_expressions> capability (and C<json_text> for
that node): PostgreSQL, SQLite, DuckDB and supported MySQL/MariaDB versions.
Others fail with C<unsupported_feature>.

=back

The Perl interface (C<parse>, C<infer>, C<dependencies>, C<category>,
C<compatible>) is used by L<Selecto::Domain> and the adapters and may change;
the AST is the public contract.

=head1 SEE ALSO

L<Selecto>, L<Selecto::Domain/Computed columns>, L<Selecto::Expression/value>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
