package Selecto::OperationBudget;

use 5.034;
use strict;
use warnings;
use bytes                 ();
use Hash::Util::FieldHash qw(fieldhash);
use JSON::PP              ();
use Scalar::Util          qw(blessed refaddr reftype);
use Selecto::Error        ();
use Selecto::Limits       ();
use Selecto::XS           ();

# The default policy, built once. Limits objects are immutable and budgets
# only read them; each budget still has its own counters.
my $DEFAULT_LIMITS;

# What check_tree charges for an immutable record built from a tree that has
# already been checked: [node occurrences, bytes, levels below the record].
# Keyed by the record itself, so an entry ends with its record and a copy made
# any other way has none.
fieldhash my %MEASURED;

# JSON::PP::is_bool for a value that is not a blessed reference: true only for
# Perl core booleans, and only when this JSON::PP recognises them (CORE_BOOL,
# JSON::PP 4.11+ on Perl 5.36+). Blessed references still call is_bool itself.
use constant _CORE_BOOL => defined(&JSON::PP::CORE_BOOL)
  && JSON::PP::CORE_BOOL() ? 1 : 0;
BEGIN { _CORE_BOOL and warnings->unimport('experimental::builtin') }

sub new {
    my ( $class, %args ) = @_;
    my $limits = $args{limits} // ( $DEFAULT_LIMITS //= Selecto::Limits->new );
    Selecto::Error->throw( 'invalid_limits',
        'operation budget requires Selecto::Limits' )
      unless blessed($limits) && $limits->isa('Selecto::Limits');
    return bless {
        limits => $limits,
        code   => $args{code} // 'resource_limit_exceeded',
        counts => {}
    }, $class;
}
sub limits { $_[0]->{limits} }

# Every check compares against the same trusted maximum as before and, only on
# a breach, calls the original throwing path, so thresholds, error codes,
# messages and details are unchanged. The comparisons are inlined because
# admission runs per node and per parameter on every operation.
sub _check {
    my ( $self, $limit, $count, $label ) = @_;
    return $self->{limits}
      ->check_count( $limit, $count, $self->{code}, $label );
}

sub consume_count {
    my ( $self, $limit, $count, %options ) = @_;
    my $total = $self->{counts}{$limit} += $count;
    $self->_check( $limit, $total, $options{label} // $limit )
      if $total > $self->{limits}->get($limit);
    return $total;
}

sub consume_value {
    my ( $self, $value, %options ) = @_;
    my $limits = $self->{limits};
    if (   !ref($value)
        && !( _CORE_BOOL && builtin::is_bool($value) )
        && ref($limits) eq 'Selecto::Limits' )
    {
        my $tmp   = $value;
        my $bytes = defined($tmp) ? do { use bytes; length($tmp) } : 0;
        if ( $bytes <= $limits->{max_value_bytes} ) {
            my $total = ( $self->{counts}{max_parameter_bytes} // 0 ) + $bytes;
            if ( $total <= $limits->{max_parameter_bytes} ) {
                $self->{counts}{max_parameter_bytes} = $total;
                return $value;
            }
        }
    }
    return $self->_consume_values( [$value], $options{label} // 'parameter' );
}

# consume_value for each value in turn, in order, with the same checks,
# thresholds, errors and counters; each maximum is looked up once per call.
# Returns the last admitted value (booleans as 1 or 0), as consume_value did.
sub _consume_values {
    my ( $self, $values, $label ) = @_;
    my $limits       = $self->{limits};
    my $counts       = $self->{counts};
    my $plain_limits = ref($limits) eq 'Selecto::Limits';
    my $value_max    = $plain_limits ? $limits->{max_value_bytes}     : undef;
    my $total_max    = $plain_limits ? $limits->{max_parameter_bytes} : undef;
    my $total        = $counts->{max_parameter_bytes} // 0;
    my $touched      = 0;
    my $value;

    for my $item (@$values) {
        $value = $item;
        if ( ref($value) ) {
            if ( blessed($value) && JSON::PP::is_bool($value) ) {
                $value = $value ? 1 : 0;
            }
            else {
                $counts->{max_parameter_bytes} = $total if $touched;
                $self->_consume_value_slow( $value, $label );
                $total   = $counts->{max_parameter_bytes} // 0;
                $touched = 0;
                next;
            }
        }
        elsif ( _CORE_BOOL && builtin::is_bool($value) ) {
            $value = $value ? 1 : 0;
        }
        my $tmp   = $value;
        my $bytes = defined($tmp) ? do { use bytes; length($tmp) } : 0;
        if ( $bytes > ( $value_max //= $limits->get('max_value_bytes') ) ) {
            $counts->{max_parameter_bytes} = $total if $touched;
            $limits->check_count( 'max_value_bytes', $bytes, $self->{code},
                $label );
        }
        $total += $bytes;
        $touched = 1;
        if ( $total > ( $total_max //= $limits->get('max_parameter_bytes') ) ) {
            $counts->{max_parameter_bytes} = $total;
            $self->_check( 'max_parameter_bytes', $total,
                'operation parameter bytes' );
        }
    }
    $counts->{max_parameter_bytes} = $total if $touched;
    return $value;
}

sub _consume_value_slow {
    my ( $self, $value, $label ) = @_;
    my $bytes = $self->{limits}
      ->check_bytes( 'max_value_bytes', $value, $self->{code}, $label );
    $self->consume_count( 'max_parameter_bytes', $bytes,
        label => 'operation parameter bytes' );
    return $value;
}

sub consume_parameters {
    my ( $self, $values, %options ) = @_;
    Selecto::Error->throw( $self->{code}, 'parameters must be an array' )
      unless ref($values) eq 'ARRAY';
    $self->consume_count( 'max_generated_parameters', scalar(@$values),
        label => 'generated parameters' );
    my $label = $options{label} // 'parameter';
    if ( $options{allow_flat_array_parameters} ) {
        for my $value (@$values) {
            if ( ref($value) eq 'ARRAY' && !blessed($value) ) {
                $self->_consume_flat_array( $value, $label );
            }
            else {
                $self->_consume_values( [$value], $label );
            }
        }
    }
    else {
        $self->_consume_values( $values, $label );
    }
    return $values;
}

# PostgreSQL's native flat text-array bind, explicitly selected by an adapter.
# Account for a conservative wire size without constructing or changing it:
# braces, commas, quoted strings with doubled escaping, and unquoted NULL.
sub _consume_flat_array {
    my ( $self, $values, $label ) = @_;
    my $count = scalar @$values;
    $self->consume_count( 'max_expression_nodes', $count,
        label => 'array parameter elements' );
    my $bytes   = 2 + ( $count ? $count - 1 : 0 );
    my $maximum = $self->{limits}->get('max_value_bytes');
    $self->_check( 'max_value_bytes', $bytes, $label ) if $bytes > $maximum;
    for my $value (@$values) {
        Selecto::Error->throw( $self->{code},
            'array parameter elements must be scalars' )
          if ref($value);
        $bytes += defined($value)
          ? 2 * do { use bytes; length($value) }
          + 2
          : 4;
        $self->_check( 'max_value_bytes', $bytes, $label ) if $bytes > $maximum;
    }
    $self->consume_count( 'max_parameter_bytes', $bytes,
        label => 'operation parameter bytes' );
    return $values;
}

# Iterative admission before recursive parsing, cloning or JSON encoding. An
# occurrence is charged every time it will be visited; aliases do not bypass
# accounting. Only cycles on the active path are rejected. Tree accounting is
# independent of scalar-to-parameter accounting, which belongs to a later stage.
sub check_tree {
    my ( $self, $value, %options ) = @_;
    my $label      = $options{label}       // 'input';
    my $byte_limit = $options{bytes_limit} // 'max_state_bytes';
    my $response   = $byte_limit eq 'max_response_bytes'
      || $byte_limit eq 'max_import_preview_bytes';
    my $nodes_limit = $options{nodes_limit}
      // ( $response ? 'max_response_nodes' : 'max_expression_nodes' );
    my $depth_limit = $options{depth_limit}
      // ( $response ? 'max_response_depth' : 'max_expression_depth' );
    my $scalar_limit  = $options{scalar_limit};
    my %allowed       = map { $_ => 1 } @{ $options{allowed_classes} // [] };
    my @allowed_bases = @{ $options{allowed_base_classes} // [] };

    # A subtree checked on its own (a streamed slice of a larger tree): depth
    # is the level $value sits at, and root_charged says its own node was
    # already charged by its parent, so the counts left behind are the ones a
    # walk of the whole tree would charge for this part of it.
    my $start_depth = $options{depth} // 0;
    my $root_charge = $options{root_charged} ? 0 : 1;

    if ( Selecto::XS::available() ) {
        my $limits = $self->{limits};
        my $counts = $self->{counts};
        my $rem_nodes =
          $limits->get($nodes_limit) -
          ( $counts->{$nodes_limit} // 0 ) +
          ( 1 - $root_charge );
        my $rem_bytes =
          $limits->get($byte_limit) -
          ( $counts->{"tree_bytes:$byte_limit"} // 0 );
        my $rem_depth = $limits->get($depth_limit) - $start_depth;
        if ( $rem_nodes >= 1 && $rem_bytes >= 0 && $rem_depth >= 0 ) {
            my $scalar_max =
              defined($scalar_limit) ? $limits->get($scalar_limit) : -1;
            my $res =
              Selecto::XS::check_tree_fast( $value, $rem_nodes, $rem_depth,
                $rem_bytes, $scalar_max, ( %allowed ? \%allowed : undef ),
              );
            if ( defined $res ) {
                $counts->{$nodes_limit} += $res->[0] - ( 1 - $root_charge );
                $counts->{"tree_bytes:$byte_limit"} += $res->[1];
                return $res->[1];
            }
        }
    }

    # A flat stack of (node, depth, leave) triples, visited in the same order
    # as before, without allocating a record per node.
    my ( %active, @stack );
    push @stack, $value, $start_depth, 0;
    $self->consume_count( $nodes_limit, 1, label => "$label nodes" )
      if $root_charge;
    my $limits = $self->{limits};
    my $counts = $self->{counts};

    # The same maxima the per-node checks read, each looked up when its first
    # check runs (as before) and then reused for the rest of the call.
    my $nodes_max = $limits->get($nodes_limit);
    my ( $depth_max, $bytes_max, $scalar_max );
    my $bytes_base = $counts->{"tree_bytes:$byte_limit"} // 0;
    my $bytes      = 0;
    while (@stack) {
        my $leave = pop @stack;
        my $depth = pop @stack;
        my $node  = pop @stack;
        if ($leave) { delete $active{$leave}; next }
        $self->_check( $depth_limit, $depth, "$label depth" )
          if $depth > ( $depth_max //= $limits->get($depth_limit) );

        # JSON::PP::is_bool is false for every unblessed reference.
        my $is_bool =
          ref($node)
          ? blessed($node) && JSON::PP::is_bool($node)
          : _CORE_BOOL && builtin::is_bool($node);
        if ( !ref($node) || $is_bool ) {
            my $scalar = $is_bool       ? ( $node ? 1 : 0 ) : $node;
            my $size = defined($scalar) ? do { use bytes; length($scalar) } : 0;
            if ( defined $scalar_limit ) {
                $scalar_max //= $limits->get($scalar_limit);
                $self->_check( $scalar_limit, $size, "$label value bytes" )
                  if $size > $scalar_max;
            }
            $bytes += $size;
        }
        else {
            my $type  = reftype($node) // '';
            my $class = blessed($node);
            my $class_allowed =
                !$class
              || $allowed{$class}
              || grep { UNIVERSAL::isa( $node, $_ ) } @allowed_bases;
            Selecto::Error->throw( $self->{code},
                "$label contains an unsupported reference" )
              if ( $type ne 'ARRAY' && $type ne 'HASH' ) || !$class_allowed;
            my $id = refaddr($node);
            Selecto::Error->throw( $self->{code}, "$label contains a cycle" )
              if $active{$id};
            $active{$id} = 1;
            push @stack, undef, 0, $id;
            my $count =
              $type eq 'ARRAY' ? scalar(@$node) : scalar( keys %$node );

            # Refuse broad inputs before allocating a traversal stack of them.
            my $nodes = $counts->{$nodes_limit} += $count;
            $self->_check( $nodes_limit, $nodes, "$label nodes" )
              if $nodes > $nodes_max;
            if ( $type eq 'ARRAY' ) {
                push @stack, $node->[$_], $depth + 1, 0
                  for reverse 0 .. $#$node;
            }
            else {
                for my $key ( keys %$node ) {
                    $bytes += do { use bytes; length($key) };
                    $self->_check( $byte_limit, $bytes_base + $bytes,
                        "$label bytes" )
                      if $bytes_base + $bytes >
                      ( $bytes_max //= $limits->get($byte_limit) );
                    push @stack, $node->{$key}, $depth + 1, 0;
                }
            }
        }
        $self->_check( $byte_limit, $bytes_base + $bytes, "$label bytes" )
          if $bytes_base + $bytes >
          ( $bytes_max //= $limits->get($byte_limit) );
    }
    $counts->{"tree_bytes:$byte_limit"} += $bytes;
    return $bytes;
}

# The node occurrences and tree bytes still available to check_tree under the
# named (or default response/state) limits, for kernels that measure a subtree
# within them before charging it with charge_tree.
sub tree_remaining {
    my ( $self, %options ) = @_;
    my $byte_limit = $options{bytes_limit} // 'max_state_bytes';
    my $response   = $byte_limit eq 'max_response_bytes'
      || $byte_limit eq 'max_import_preview_bytes';
    my $nodes_limit = $options{nodes_limit}
      // ( $response ? 'max_response_nodes' : 'max_expression_nodes' );
    my $limits = $self->{limits};
    my $counts = $self->{counts};
    return (
        $limits->get($nodes_limit) - ( $counts->{$nodes_limit} // 0 ),
        $limits->get($byte_limit) -
          ( $counts->{"tree_bytes:$byte_limit"} // 0 ),
    );
}

# Charges node occurrences and bytes that a trusted kernel measured exactly as
# check_tree would (within the remaining limits), leaving the same counters.
sub charge_tree {
    my ( $self, $nodes, $bytes, %options ) = @_;
    my $byte_limit = $options{bytes_limit} // 'max_state_bytes';
    my $response   = $byte_limit eq 'max_response_bytes'
      || $byte_limit eq 'max_import_preview_bytes';
    my $nodes_limit = $options{nodes_limit}
      // ( $response ? 'max_response_nodes' : 'max_expression_nodes' );
    my $label = $options{label} // 'input';
    $self->consume_count( $nodes_limit, $nodes, label => "$label nodes" );
    my $total = $self->{counts}{"tree_bytes:$byte_limit"} += $bytes;
    $self->_check( $byte_limit, $total, "$label bytes" )
      if $total > $self->{limits}->get($byte_limit);
    return $bytes;
}

# check_tree for the constructor of an immutable record composed from parts.
# A part that remember_tree has recorded is charged from its record instead of
# being walked again; everything else is walked as check_tree walks it. The
# counters, limits and refusals are check_tree's: a tree within every limit
# leaves the same counts behind, and anything else (a breach, a cycle, an
# unsupported reference) is handed to check_tree itself, which walks the
# whole tree and refuses it exactly as before. Returns the bytes, the node
# occurrences and the deepest level charged, for the caller to record.
sub check_composed_tree {
    my ( $self, $value, %options ) = @_;
    my @measured =
      defined( $options{scalar_limit} )
      ? ()
      : $self->_measure_composed( $value, \%options );
    return @measured if @measured;
    return scalar $self->check_tree( $value, %options );
}

# Records what check_tree charges for $record when it meets it inside a tree:
# the node occurrences and bytes below it and the levels it adds. Only for a
# record no caller can change afterwards, measured by check_composed_tree.
sub remember_tree {
    my ( $class, $record, $nodes, $bytes, $height ) = @_;
    $MEASURED{$record} = [ $nodes, $bytes, $height ];
    return $record;
}

sub measured_of {
    return $MEASURED{ $_[1] };
}

sub default_limits {
    return $DEFAULT_LIMITS //= Selecto::Limits->new;
}

# The measure check_tree would take, or nothing when it would refuse the tree
# or the tree is not a plain one. Changes no counter unless it succeeds.
sub _measure_composed {
    my ( $self, $value, $options ) = @_;
    my $byte_limit = $options->{bytes_limit} // 'max_state_bytes';
    my $response   = $byte_limit eq 'max_response_bytes'
      || $byte_limit eq 'max_import_preview_bytes';
    my $nodes_limit = $options->{nodes_limit}
      // ( $response ? 'max_response_nodes' : 'max_expression_nodes' );
    my $depth_limit = $options->{depth_limit}
      // ( $response ? 'max_response_depth' : 'max_expression_depth' );
    my %allowed = map { $_ => 1 } @{ $options->{allowed_classes} // [] };
    return if @{ $options->{allowed_base_classes} // [] };
    my $limits    = $self->{limits};
    my $counts    = $self->{counts};
    my $nodes_max = $limits->get($nodes_limit);
    my $depth_max = $limits->get($depth_limit);
    my $bytes_max =
      $limits->get($byte_limit) - ( $counts->{"tree_bytes:$byte_limit"} // 0 );
    my $nodes_base = $counts->{$nodes_limit} // 0;
    my ( $nodes, $bytes, $deepest ) = ( 1, 0, 0 );
    my ( %active, @stack );
    push @stack, $value, 0, 0;

    while (@stack) {
        my $leave = pop @stack;
        my $depth = pop @stack;
        my $node  = pop @stack;
        if ($leave) { delete $active{$leave}; next }
        $deepest = $depth if $depth > $deepest;
        if ( !ref($node) ) {

            # A boolean is charged as the 1 or 0 it stands for.
            $bytes +=
                _CORE_BOOL && builtin::is_bool($node) ? 1
              : defined($node) ? do { use bytes; length($node) }
              :                  0;
            next;
        }
        my $class = blessed($node);
        if ( $class && $allowed{$class} && ( my $measured = $MEASURED{$node} ) )
        {
            $nodes += $measured->[0];
            $bytes += $measured->[1];
            $deepest = $depth + $measured->[2]
              if $depth + $measured->[2] > $deepest;
            return if $nodes_base + $nodes > $nodes_max || $bytes > $bytes_max;
            next;
        }

        # JSON::PP::is_bool is false for every unblessed reference.
        if ( $class && JSON::PP::is_bool($node) ) { $bytes += 1; next }
        my $type = reftype($node) // '';
        return
          if ( $type ne 'ARRAY' && $type ne 'HASH' )
          || ( $class && !$allowed{$class} );
        my $id = refaddr($node);
        return if $active{$id};
        $active{$id} = 1;
        push @stack, undef, 0, $id;
        $nodes += $type eq 'ARRAY' ? scalar(@$node) : scalar( keys %$node );
        return if $nodes_base + $nodes > $nodes_max || $bytes > $bytes_max;

        if ( $type eq 'ARRAY' ) {
            push @stack, $node->[$_], $depth + 1, 0 for reverse 0 .. $#$node;
        }
        else {
            for my $key ( keys %$node ) {
                $bytes += do { use bytes; length($key) };
                push @stack, $node->{$key}, $depth + 1, 0;
            }
        }
    }
    return
         if $nodes_base + $nodes > $nodes_max
      || $bytes > $bytes_max
      || $deepest > $depth_max;
    $counts->{$nodes_limit} = $nodes_base + $nodes;
    $counts->{"tree_bytes:$byte_limit"} += $bytes;
    return ( $bytes, $nodes, $deepest );
}

1;

__END__

=head1 NAME

Selecto::OperationBudget - bounded admission and per-operation resource counters

=head1 DESCRIPTION

Construct from trusted C<Selecto::Limits>. C<check_tree> checks cumulative tree
nodes and UTF-8 scalar/key bytes, depth, cycles and reference types before a
caller copies input. It defaults to C<max_state_bytes>; C<bytes_limit> selects
another trusted ceiling. Optional C<scalar_limit> checks every scalar leaf;
omit it for grammars containing identifiers as well as values. Blessed records
are rejected unless their exact classes occur in trusted C<allowed_classes>.
Trusted C<allowed_base_classes> may explicitly permit subclasses, as query
admission does for C<Selecto::Query>. This still traverses their full record
and applies every node, byte, depth, cycle and nested-reference check.
Parameter admission remains scalar-only by default. A trusted adapter may
select C<allow_flat_array_parameters> for unblessed flat arrays of scalars.
Each array consumes one bind slot, every element consumes a node, and its
conservative PostgreSQL text-wire size consumes both the single-value and
aggregate parameter-byte budgets. Referenced elements remain refused, and
the original parameter representation is returned unchanged.
C<max_response_bytes> and C<max_import_preview_bytes> select the separate
response-node/depth defaults. C<nodes_limit> and C<depth_limit> can explicitly
select another named trusted limit. Depth counts actual container/scalar
levels, including normalized expression record wrappers; an AST meeting its
own depth check must also fit the normalized representation at compilation.

A tree may be admitted in slices that together charge exactly what one walk
of the whole tree charges: C<< depth => $level >> checks a subtree at the level
it occupies in the whole tree, and C<< root_charged => 1 >> skips charging the
subtree's own root node when its parent already counted it (as a streamed
slice of rows wrapped in a fresh array is counted by the original rows array).
C<tree_remaining> returns the node occurrences and tree bytes still available,
and C<charge_tree($nodes, $bytes, ...)> charges counts a trusted kernel measured
the way C<check_tree> does, under the same limits and refusals.

C<consume_value> separately charges scalar parameter bytes. It does not charge
tree admission again. C<consume_parameters> additionally charges actual emitted
parameter count. Use a fresh budget for final statement admission: input and
generated occurrences are different stages, and parameters reused in SQL must
be counted once for each actual emitted occurrence. Counters are request-local;
never reuse an instance across requests or populate policy from request data.

=cut
