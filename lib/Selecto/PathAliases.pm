package Selecto::PathAliases;

use 5.034;
use strict;
use warnings;
use Scalar::Util   qw(blessed refaddr);
use Selecto::Error ();

# Set once a domain with path aliases is loaded. Until then no query is read.
our $DECLARED = 0;

# A domain's path_aliases names association paths: {"manager":
# "assignee.manager"}. An alias is another spelling, so every name in a request
# becomes the full path here before anything is decided on it. The domain's own
# lookups (resolve, field_is_public) know full paths only: a name that was not
# given in full by the time it reaches them is refused.

sub field {
    my ( $class, $domain, $name ) = @_;
    return $name unless $DECLARED;
    return _field( $domain->{path_aliases}, $name );
}

sub association {
    my ( $class, $domain, $name ) = @_;
    return $name unless $DECLARED;
    return _association( $domain->{path_aliases}, $name );
}

# Only the first step of a name is expanded.
sub _field {
    my ( $aliases, $name ) = @_;
    return $name if !$aliases || !defined($name) || ref($name);
    my $dot = index( $name, '.' );
    return $name if $dot < 1;
    my $path = $aliases->{ substr( $name, 0, $dot ) };
    return defined($path) ? $path . substr( $name, $dot ) : $name;
}

sub _association {
    my ( $aliases, $name ) = @_;
    return $name if !$aliases || !defined($name) || ref($name);
    return $aliases->{$name} // _field( $aliases, $name );
}

# The query with every name in full, each nested query by its own domain. The
# same object when it has no alias.
sub query {
    my ( $class, $domain, $query ) = @_;
    return $query unless $DECLARED && _may_change( $domain, $query );
    my $aliases = $domain->{path_aliases};
    my %change;
    my $keep = sub {
        my ( $key, $new ) = @_;
        $change{$key} = $new if refaddr($new) != refaddr( $query->{$key} );
    };

    # What follows a retarget names fields of its target, not of the root.
    my $own = $aliases;
    if ( my $retarget = $query->{retarget} ) {
        my $path    = _association( $aliases, $retarget->{path} );
        my $context = _value( $aliases, $retarget->{context} );
        $change{retarget} = { %$retarget, path => $path, context => $context }
          if $path ne $retarget->{path}
          || defined($context)
          && refaddr($context) != refaddr( $retarget->{context} );
        undef $own;
    }
    if ($own) {
        for my $source ( map { @{ $query->{$_} } }
            qw(ctes lateral_joins values_sources subqueries function_laterals json_rowsets array_rowsets)
          )
        {
            my $name = $source->{name};
            Selecto::Error->throw( 'invalid_query',
                "query source $name conflicts with a path alias of the domain" )
              if defined($name)
              && !ref($name)
              && grep { lc($_) eq lc($name) } keys %$own;
        }
    }
    $keep->( $_, _value( $own, $query->{$_} ) )
      for grep { defined $query->{$_} } qw(selections groups joined orders);
    if ( defined $query->{predicate} ) {
        $keep->( 'predicate', _value( $own, $query->{predicate} ) );
    }
    for my $key (qw(json_rowsets array_rowsets)) {
        $keep->(
            $key,
            _each(
                $query->{$key},
                sub {
                    my ($source) = @_;
                    my $field = _field( $own, $source->{source_field} );
                    return $field eq $source->{source_field}
                      ? $source
                      : { %$source, source_field => $field };
                }
            )
        );
    }
    for my $key (qw(ctes lateral_joins subqueries set_operations)) {
        $keep->(
            $key,
            _each(
                $query->{$key},
                sub {
                    my ($source) = @_;
                    my %full;
                    for my $part (qw(query anchor recursive_query)) {
                        next unless defined $source->{$part};
                        my $full = $class->query( $source->{domain} // $domain,
                            $source->{$part} );
                        $full{$part} = $full
                          if refaddr($full) != refaddr( $source->{$part} );
                    }
                    return %full ? { %$source, %full } : $source;
                }
            )
        );
    }
    return %change ? $query->_copy(%change) : $query;
}

# A nested query may be one of another domain, with aliases of its own.
sub _may_change {
    my ( $domain, $query ) = @_;
    return
         blessed($query)
      && $query->isa('Selecto::Query')
      && ( $domain->{path_aliases}
        || @{ $query->{set_operations} }
        || $query->_nests );
}

# The same for a query that is about to run, which no check has seen yet.
sub request {
    my ( $class, $domain, $query, $limits ) = @_;
    return $query unless $DECLARED && _may_change( $domain, $query );
    require Selecto::OperationBudget;
    Selecto::OperationBudget->new(
        ( defined($limits) ? ( limits => $limits ) : () ),
        code => 'invalid_query' )->check_tree(
        $query,
        label           => 'query',
        allowed_classes => [
            qw(Selecto::Query Selecto::Expression Selecto::Domain Selecto::Domain::Association)
        ],
        allowed_base_classes => ['Selecto::Query']
        );
    local $Selecto::Expression::_CONSTRUCTION_LIMITS = $limits
      // $Selecto::Expression::_CONSTRUCTION_LIMITS;
    return $class->query( $domain, $query );
}

# The same for one expression, or a list of them.
sub expression {
    my ( $class, $domain, $value ) = @_;
    return $value unless $DECLARED;
    return _value( $domain->{path_aliases}, $value );
}

# A list with $change made to each entry; the same list when nothing changed.
sub _each {
    my ( $list, $change ) = @_;
    my $changed;
    my @new = map {
        my $new = $change->($_);
        $changed =
          1
          if ref($new)
          ? !ref($_) || refaddr($new) != refaddr($_)
          : defined($new) && $new ne $_;
        $new;
    } @$list;
    return $changed ? \@new : $list;
}

sub _value {
    my ( $aliases, $value ) = @_;
    my $type = ref($value) or return $value;
    return _each( $value,
        sub { ref( $_[0] ) ? _value( $aliases, $_[0] ) : $_[0] } )
      if $type eq 'ARRAY';
    if ( $type eq 'HASH' ) {
        my %changed;
        for my $key ( keys %$value ) {
            next unless ref $value->{$key};
            my $new = _value( $aliases, $value->{$key} );
            $changed{$key} = $new if refaddr($new) != refaddr( $value->{$key} );
        }
        return %changed ? { %$value, %changed } : $value;
    }
    return $value
      unless $type eq 'Selecto::Expression'
      || blessed($value) && $value->isa('Selecto::Expression');
    my $kind = $value->{kind};
    return $value if $kind eq 'literal';
    my $given = $value->{arguments};
    my $arguments =
        $kind eq 'field'  ? _each( $given, sub { _field( $aliases, $_[0] ) } )
      : $kind eq 'value'  ? _each( $given, sub { _ast( $aliases, $_[0] ) } )
      : $kind eq 'exists' ? _exists( $aliases, $given )
      : $kind eq 'related_collection'
      || $kind eq 'related_rows' ? _collection( $aliases, $kind, $given )
      : $kind eq 'quantified'    ? _quantified( $aliases, $given )
      :                            _value( $aliases, $given );
    return $value if refaddr($arguments) == refaddr($given);
    my $full = ref($value)->new( $kind, @$arguments );
    return defined( $value->{alias_name} )
      ? $full->as( $value->{alias_name} )
      : $full;
}

# The condition of exists names fields of the association.
sub _exists {
    my ( $aliases, $given )  = @_;
    my ( $path, @condition ) = @$given;
    my $full = _association( $aliases, $path );
    my $rest = _value( undef, \@condition );
    return $given
      if $full eq $path && refaddr($rest) == refaddr( \@condition );
    return [ $full, @$rest ];
}

# So do the fields, filters and order of a collection, and a collection in it.
# The other expressions in it are named from the root.
sub _collection {
    my ( $aliases, $kind, $given )  = @_;
    my ( $path, $fields, @options ) = @$given;
    my $full = _association( $aliases, $path );
    my $new  = _each(
        $fields,
        sub {
            my ($field) = @_;
            return $field unless ref($field) eq 'HASH';
            my $given    = $field->{expression};
            my $relative = $kind eq 'related_collection'
              && $given->{kind} eq 'related_collection';
            my $expression = _value( $relative ? undef : $aliases, $given );
            return refaddr($expression) == refaddr($given)
              ? $field
              : { %$field, expression => $expression };
        }
    );
    return $given if $full eq $path && refaddr($new) == refaddr($fields);
    return [ $full, $new, @options ];
}

sub _quantified {
    my ( $aliases, $given ) = @_;
    my ( $left, $operator, $quantifier, $source ) = @$given;
    my $full  = _value( $aliases, $left );
    my $query = $source->{query};
    my $inner =
      defined($query)
      ? __PACKAGE__->query( $source->{domain}, $query )
      : undef;
    return $given
      if refaddr($full) == refaddr($left)
      && ( !defined($query) || refaddr($inner) == refaddr($query) );
    return [
        $full, $operator, $quantifier,
        defined($query) ? { %$source, query => $inner } : $source
    ];
}

# The value AST (Selecto::ValueExpression).
sub _ast {
    my ( $aliases, $node ) = @_;
    return $node unless $aliases && ref($node) eq 'ARRAY';
    my ( $operator, @arguments ) = @$node;
    return $node if $operator eq 'literal' || $operator eq 'previous';
    my $new;
    if ( $operator eq 'field' || $operator eq 'json_text' ) {
        my $full = _field( $aliases, $arguments[0] );
        return $node if $full eq $arguments[0];
        return [ $operator, $full, @arguments[ 1 .. $#arguments ] ];
    }
    if ( $operator eq 'case' ) {
        $new = _each(
            \@arguments,
            sub {
                my ( $condition, $value ) = @{ $_[0] };
                my $full = _ast( $aliases, $value );
                my $guard =
                  ref($condition)
                  ? _filter( $aliases, $condition )
                  : $condition;
                return $_[0]
                  if refaddr($full) == refaddr($value)
                  && ( !ref($condition)
                    || refaddr($guard) == refaddr($condition) );
                return [ $guard, $full ];
            }
        );
    }
    else {
        $new = _each( \@arguments,
            sub { ref( $_[0] ) eq 'ARRAY' ? _ast( $aliases, $_[0] ) : $_[0] } );
    }
    return refaddr($new) == refaddr( \@arguments )
      ? $node
      : [ $operator, @$new ];
}

# A filter array (Selecto::Expression/from_filter_ast).
sub filter {
    my ( $class, $domain, $filter ) = @_;
    return $filter unless $DECLARED;
    return _filter( $domain->{path_aliases}, $filter );
}

sub _filter {
    my ( $aliases, $filter ) = @_;
    return $filter
      unless $aliases
      && ref($filter) eq 'ARRAY'
      && @$filter > 1
      && defined( $filter->[0] )
      && !ref( $filter->[0] );
    my ( $operator, @arguments ) = @$filter;
    my $name = lc $operator;
    my $new;
    if ( $name eq 'and' || $name eq 'or' || $name eq 'not' ) {
        my $listed =
             @arguments == 1
          && ref( $arguments[0] ) eq 'ARRAY'
          && ref( $arguments[0][0] );
        $new = _each(
            $listed ? $arguments[0] : \@arguments,
            sub { _filter( $aliases, $_[0] ) }
        );
        return $filter
          if refaddr($new) == refaddr( $listed ? $arguments[0] : \@arguments );
        return [ $operator, $listed ? $new : @$new ];
    }
    my $first =
      $name eq 'exists'
      ? _association( $aliases, $arguments[0] )
      : _field( $aliases, $arguments[0] );
    my $changed = defined($first) && !ref($first) && $first ne $arguments[0];
    my @rest    = @arguments[ 1 .. $#arguments ];
    if ( @rest && $name =~ /\A(?:eq|ne|gt|gte|lt|lte)\z/ ) {
        my $right = $rest[0];
        if (   ref($right) eq 'ARRAY'
            && @$right == 2
            && defined( $right->[0] )
            && !ref( $right->[0] )
            && $right->[0] eq 'field' )
        {
            my $full = _field( $aliases, $right->[1] );
            if ( defined($full) && !ref($full) && $full ne $right->[1] ) {
                $rest[0] = [ 'field', $full ];
                $changed = 1;
            }
        }
    }
    return $changed ? [ $operator, $first, @rest ] : $filter;
}

# The body of an API query, as decoded from JSON.
sub body {
    my ( $class, $domain, $body, $limits ) = @_;
    return $body unless $DECLARED;
    my $aliases = $domain->{path_aliases};
    return $body unless $aliases && ref($body) eq 'HASH';
    require Selecto::OperationBudget;
    Selecto::OperationBudget->new(
        ( defined($limits) ? ( limits => $limits ) : () ),
        code => 'invalid_query' )->check_tree( $body, label => 'query' );
    my %full = %$body;
    for my $key (qw(select filters group_by order_by)) {
        $full{$key} = _entry( $aliases, $body->{$key}, $key eq 'filters' )
          if ref( $body->{$key} ) eq 'ARRAY';
    }
    $full{retarget} = _association( $aliases, $body->{retarget} )
      if exists $body->{retarget};
    $full{pivot} = {
        %{ $body->{pivot} },
        column => _field( $aliases, $body->{pivot}{column} )
      }
      if ref( $body->{pivot} ) eq 'HASH' && exists $body->{pivot}{column};
    return \%full;
}

# A name, an object with a field, a group of filters, or a list of these. An
# array in a list of filters is a filter array.
sub _entry {
    my ( $aliases, $entry, $filters ) = @_;
    return [
        map {
            $filters && ref($_) eq 'ARRAY'
              ? _filter( $aliases, $_ )
              : _entry( $aliases, $_, $filters )
        } @$entry
      ]
      if ref($entry) eq 'ARRAY';
    return $filters ? $entry : _field( $aliases, $entry )
      unless ref($entry) eq 'HASH';
    my %full = %$entry;
    $full{field} = _field( $aliases, $entry->{field} )
      if exists $entry->{field};
    if ($filters) {
        $full{$_} = _entry( $aliases, $entry->{$_}, 1 )
          for grep { ref( $entry->{$_} ) eq 'ARRAY' } qw(any all);
    }
    return \%full;
}

# What the domain declares under path_aliases, checked. An alias that could
# mean anything but its path, or that stands for no path, refuses the domain.
# $associations gives the associations of a relation, the root's without one, as
# {name => {to => relation, reads => schema id}}.
sub load {
    my ( $class, $raw, $domain, $associations ) = @_;
    return unless exists $raw->{path_aliases};
    my $given = $raw->{path_aliases};
    _refuse( 'invalid_path_alias', 'path_aliases must be an object',
        ['path_aliases'] )
      unless ref($given) eq 'HASH';
    my %taken = _names( $raw, $domain );
    my %aliases;
    for my $alias ( sort keys %$given ) {
        Selecto::Domain::_validation(
            sub {
                _check( $alias, $given->{$alias}, \%taken, $raw,
                    $associations );
                $aliases{$alias} = "$given->{$alias}";
            }
        );
    }
    return unless %aliases;
    $DECLARED = 1;
    return \%aliases;
}

sub _refuse {
    my ( $reason, $message, $path ) = @_;
    Selecto::Error->throw( 'invalid_domain', $message,
        { reason => $reason, path => $path } );
}

# What the root and the domain already call something, and what they call so.
sub _names {
    my ( $raw, $domain ) = @_;
    my %taken;
    my $members = $raw->{query_members};
    if ( ref($members) eq 'HASH' ) {
        for my $family ( grep { ref($_) eq 'HASH' } values %$members ) {
            $taken{$_} = 'a query member' for keys %$family;
        }
    }
    for my $key (qw(columns custom_columns)) {
        next unless ref( $raw->{$key} ) eq 'HASH';
        $taken{$_} = 'a field' for keys %{ $raw->{$key} };
    }
    $taken{$_} = 'an association' for keys %{ $domain->associations };
    $taken{$_} = 'a field'        for keys %{ $domain->fields };
    return %taken;
}

# Synonyms are compared without regard to ASCII case.
sub _synonyms {
    my ($raw) = @_;
    my @lists = ( $raw->{synonyms} );
    for my $relation ( $raw->{source},
        ref( $raw->{schemas} ) eq 'HASH' ? values %{ $raw->{schemas} } : () )
    {
        next unless ref($relation) eq 'HASH';
        push @lists, map { $_->{synonyms} }
          grep { ref($_) eq 'HASH' }
          map {
            ref( $relation->{$_} ) eq 'HASH' ? values %{ $relation->{$_} } : ()
          } qw(columns associations);
    }
    return map { tr/A-Z/a-z/r }
      grep { defined && !ref } map { ref($_) eq 'ARRAY' ? @$_ : () } @lists;
}

sub _check {
    my ( $alias, $path, $taken, $raw, $associations ) = @_;
    my $at = [ 'path_aliases', $alias ];
    _refuse( 'invalid_path_alias',
        "path alias $alias must be one name without a dot", $at )
      unless $alias =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
    _refuse( 'invalid_path_alias',
        "path alias $alias must stand for an association path", $at )
      if !defined($path) || ref($path);
    my @steps = split /\./, $path, -1;
    my ( $relation, $reads );
    for my $step (@steps) {
        my $next = $associations->($relation)->{$step};
        ( $relation, $reads ) = $next ? @{$next}{qw(to reads)} : ();
        last unless $next;
    }
    _refuse(
        'path_alias_not_found',
"path alias $alias stands for $path, which is not a declared association path of two or more steps",
        $at
    ) if @steps < 2 || !defined($relation);
    my $ambiguous = sub {
        _refuse( 'path_alias_ambiguous', "path alias $alias is also $_[0]",
            $at );
    };
    $ambiguous->( $taken->{$alias} ) if $taken->{$alias};
    my $key = $alias =~ tr/A-Z/a-z/r;
    $ambiguous->('a synonym') if grep { $_ eq $key } _synonyms($raw);
    if ( ref( $raw->{schemas} ) eq 'HASH' && exists $raw->{schemas}{$alias} ) {
        $ambiguous->('the id of a schema that its path does not read')
          if ( $reads // '' ) ne $alias;
        $ambiguous->('the id of a schema that several associations read')
          if 1 < grep { ( $_->{reads} // '' ) eq $alias }
          map         { values %{ $associations->($_) } } undef,
          keys %{ $raw->{schemas} };
    }
    $ambiguous->("the end of another path than $path")
      if _elsewhere( $associations, \@steps, $alias );
    return;
}

# Whether a path other than $steps ends in an association $alias. The paths that
# go on from $steps are reached through the alias, so they do not count.
# Relations may refer to each other in a circle, so the search is over
# relations, each with how much of $steps leads to it.
sub _elsewhere {
    my ( $associations, $steps, $alias ) = @_;
    my %seen;
    my @open = ( [ undef, 0 ] );
    while ( my $next = pop @open ) {
        my ( $relation, $along ) = @$next;
        next if $seen{ ( $relation // '' ) . "\0" . ( $along // '' ) }++;
        my $declared = $associations->($relation);
        for my $name ( keys %$declared ) {
            my $taken =
              defined($along)
              && $along < @$steps && $steps->[$along] eq $name
              ? $along + 1
              : undef;
            next     if defined($taken) && $taken == @$steps;
            return 1 if $name eq $alias;
            push @open, [ $declared->{$name}{to}, $taken ];
        }
    }
    return 0;
}

# Text for people, values, SQL names, and documents with names of their own.
my %OPAQUE = map { $_ => 1 } qw(
  label title description help placeholder message empty_label submit_label
  synonyms default value values options choices enum rows url_template size
  source_table table domain
);
my %NAMES = map { $_ => 1 }
  qw(default_selected required_selected required_group_by redact_fields);
my $COMPARISON =
qr/\A(?:eq|ne|gt|gte|lt|lte|in|on|between|(?:starts_with|text_contains|ends_with)(?:_ci)?|array_contains|array_contained|array_overlap|json_contains)\z/i;

# The domain names its own fields by the full path. An alias in one of its
# declarations refuses the domain, so that no entry can be passed over.
sub declarations {
    my ( $class, $raw ) = @_;
    my $aliases = $raw->{path_aliases};
    return unless ref($aliases) eq 'HASH' && %$aliases;

    # A name that starts with an association of the root is that association's.
    my $root =
      ref( $raw->{source} ) eq 'HASH' ? $raw->{source}{associations} : undef;
    $aliases = {
        map { ( $_ => $aliases->{$_} ) }
        grep {
                 /\A[A-Za-z_][A-Za-z0-9_]*\z/
              && defined( $aliases->{$_} )
              && !ref( $aliases->{$_} )
              && !( ref($root) eq 'HASH' && exists $root->{$_} )
        } keys %$aliases
    };
    return unless %$aliases;
    my $names  = join '|', map { quotemeta } sort keys %$aliases;
    my $alias  = qr/\A(?:$names)(?:\.[A-Za-z_][A-Za-z0-9_]*)+\z/;
    my $refuse = sub {
        my ( $name, @path ) = @_;
        my $full = _association( $aliases, $name );
        Selecto::Domain::_validation(
            sub {
                _refuse(
                    'path_alias_in_declaration',
"$name uses a path alias; a domain uses the full path $full",
                    \@path
                );
            }
        );
    };
    my @open;
    for my $key ( grep { !$OPAQUE{$_} } keys %$raw ) {
        next
          if $key =~
/\A(?:schemas|joins|associations|path_aliases|source|extensions|domain_data|imports|events|co_domains|domain_dependencies)\z/;

        # These may name a relation by its schema id.
        next
          if $key =~ /\A(?:choice_sources|source_relationships)\z/
          && ref( $raw->{schemas} ) eq 'HASH'
          && grep { exists $raw->{schemas}{$_} } keys %$aliases;
        push @open, [ $raw->{$key}, $key ];
    }
    my $source = $raw->{source};
    if ( ref($source) eq 'HASH' ) {
        push @open, map { [ $source->{$_}, 'source', $_ ] }
          grep { exists $source->{$_} } qw(columns redact_fields);
    }
    push @open,
      [ $raw->{extensions}{authorization}, qw(extensions authorization) ]
      if ref( $raw->{extensions} ) eq 'HASH';
    while ( my $next = shift @open ) {
        my ( $value, @path ) = @$next;
        if ( ref($value) eq 'HASH' ) {
            my $aggregate = ( $value->{kind} // '' ) eq 'association_aggregate';
            for my $key ( sort keys %$value ) {
                $refuse->( $key, @path, $key ) if $key =~ $alias;

                # The filter of an aggregate names fields of its association.
                push @open, [ $value->{$key}, @path, $key ]
                  unless $OPAQUE{$key} || $aggregate && $key eq 'where';
            }
        }
        elsif ( ref($value) eq 'ARRAY' ) {
            my $last = $#$value;
            if (   @$value
                && defined( $value->[0] )
                && !ref( $value->[0] )
                && !$NAMES{ $path[-1] } )
            {

                my $exists = $value->[0] =~ /\Aexists\z/i;
                $refuse->( $value->[1], @path, 1 )
                  if $exists
                  && defined( $value->[1] )
                  && exists $aliases->{ $value->[1] };

                # What a comparison compares with is a value, unless it is
                # itself an expression.
                $last = $value->[0] eq 'literal' ? -1 : 1
                  if $value->[0] eq 'literal' || $value->[0] =~ $COMPARISON;

                # A required filter may be a field and its value.
                $last = 0
                  if @path == 2
                  && $path[0] eq 'required_filters'
                  && $last == 1
                  && $value->[0] !~ $COMPARISON
                  && $value->[0] !~ /\A(?:not|exists|is_null|not_null)\z/i;
                push @open, [ $value->[2], @path, 2 ]
                  if $last == 1
                  && ref( $value->[2] ) eq 'ARRAY'
                  && @{ $value->[2] } == 2
                  && ( $value->[2][0] // '' ) eq 'field';

                # The condition of exists names fields of its association.
                $last = 1 if $exists;
            }
            push @open, map { [ $value->[$_], @path, $_ ] }
              grep { $_ <= $#$value } 0 .. $last;
        }
        elsif ( defined($value) && !ref($value) && $value =~ $alias ) {
            $refuse->( $value, @path );
        }
    }
    return;
}

1;

__END__

=head1 NAME

Selecto::PathAliases - short names that a domain declares for association paths

=head1 DESCRIPTION

Checks the C<path_aliases> of a domain when it is loaded, and replaces the
aliases in queries and requests by the paths they stand for. See
L<Selecto::Domain/path_aliases>.

This module is an internal part of the L<Selecto> distribution. Its interface
may change without notice; applications should use the public entry points
listed in L<Selecto>.

=head1 SEE ALSO

L<Selecto>, L<Selecto::Domain>, L<Selecto::Query>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
