package Selecto::Write;

use 5.034;
use strict;
use warnings;
use Selecto::Write::Expression ();

sub new {
    my ( $class, @args ) = @_;
    require Selecto::Write::Builder;
    return Selecto::Write::Builder->new(@args);
}

1;

package Selecto::Write::Command;

use 5.034;
use strict;
use warnings;
use Scalar::Util   qw(blessed);
use Selecto::Error ();
use JSON::PP       ();

my %OPERATIONS = map { $_ => 1 } qw(insert update upsert delete);

sub new {
    my ( $class, %args ) = @_;
    my $operation = defined( $args{operation} ) ? "$args{operation}" : '';
    Selecto::Error->throw( 'invalid_write', "unsupported operation $operation" )
      unless $OPERATIONS{$operation};
    Selecto::Error->throw( 'invalid_write',
        'relation must be a non-empty string' )
      unless defined( $args{relation} )
      && !ref( $args{relation} )
      && "$args{relation}" ne '';
    my $assignments = $args{assignments} // {};
    my $metadata    = $args{metadata}    // {};
    Selecto::Error->throw( 'invalid_write', 'assignments must be an object' )
      unless ref($assignments) eq 'HASH';
    Selecto::Error->throw( 'invalid_write', 'metadata must be an object' )
      unless ref($metadata) eq 'HASH';

    for my $name (qw(predicate scope_predicate)) {
        Selecto::Error->throw( 'invalid_write',
            "$name must be a Selecto::Expression" )
          if defined( $args{$name} )
          && !( blessed( $args{$name} )
            && $args{$name}->isa('Selecto::Expression') );
    }
    return bless {
        operation   => $operation,
        relation    => "$args{relation}",
        assignments => {
            map {
                (
                    "$_",
                    ref( $assignments->{$_} )
                    ? _clone( $assignments->{$_} )
                    : $assignments->{$_}
                )
            } keys %$assignments
        },
        predicate         => $args{predicate},
        scope_predicate   => $args{scope_predicate},
        query_enforcement => $args{query_enforcement},
        expected_count    => exists( $args{expected_count} )
        ? $args{expected_count}
        : 1,
        metadata => {
            map {
                (
                    "$_",
                    ref( $metadata->{$_} )
                    ? _clone( $metadata->{$_} )
                    : $metadata->{$_}
                )
            } keys %$metadata
        },
        foreign_key_guards => _clone( $args{foreign_key_guards} // [] ),
    }, $class;
}

sub operation { return $_[0]->{operation}; }
sub relation  { return $_[0]->{relation}; }

sub assignments {
    my $own = $_[0]->{assignments};
    return {
        map { ( $_ => ref( $own->{$_} ) ? _clone( $own->{$_} ) : $own->{$_} ) }
          keys %$own
    };
}
sub predicate         { return $_[0]->{predicate}; }
sub scope_predicate   { return $_[0]->{scope_predicate}; }
sub query_enforcement { return $_[0]->{query_enforcement}; }
sub expected_count    { return $_[0]->{expected_count}; }

sub metadata {
    my $own = $_[0]->{metadata};
    return {
        map { ( $_ => ref( $own->{$_} ) ? _clone( $own->{$_} ) : $own->{$_} ) }
          keys %$own
    };
}

# Existence guards for referenced parent rows. Selecto::Engine sets them while
# governing a write (TW-05); adapters compile them into the statement.
sub foreign_key_guards { return _clone( $_[0]->{foreign_key_guards} ); }

sub pending_rule_stages {
    require Selecto::WriteRules;
    return Selecto::WriteRules->pending_rule_stages( $_[0] );
}

sub has_pending_rules {
    return @{ $_[0]->pending_rule_stages } ? 1 : 0;
}

# A copy with some fields replaced. new() deep-copies every field once, so the
# copy owns its state exactly as before; reading this object's own fields
# directly avoids first deep-copying them through the accessors as well.
sub _with {
    my ( $self, %changes ) = @_;
    my $copy = ref($self)->new(
        operation          => $self->{operation},
        relation           => $self->{relation},
        assignments        => $self->{assignments},
        predicate          => $self->{predicate},
        scope_predicate    => $self->{scope_predicate},
        query_enforcement  => $self->{query_enforcement},
        expected_count     => $self->{expected_count},
        metadata           => $self->{metadata},
        foreign_key_guards => $self->{foreign_key_guards},
        %changes,
    );
    require Selecto::Write::Compiled;
    Selecto::Write::Compiled->inherit( $self, $copy );
    require Selecto::Write::HostFields;
    return Selecto::Write::HostFields->inherit( $self, $copy );
}

sub row_revision {
    return $_[0]
      ->with_metadata( { %{ $_[0]->metadata }, row_revision => $_[1] } );
}

sub with_query_enforcement {
    my ( $self, $evidence ) = @_;
    my $first = $self->{query_enforcement};
    $evidence = $first->and_also($evidence) if $first && $evidence;
    return $self->_with( query_enforcement => $evidence );
}

sub with_assignments {
    my ( $self, $assignments ) = @_;
    return $self->_with( assignments => $assignments );
}

sub with_scope_predicate {
    my ( $self, $scope_predicate ) = @_;
    return $self->_with( scope_predicate => $scope_predicate );
}

sub with_metadata {
    my ( $self, $metadata ) = @_;
    Selecto::Error->throw( 'invalid_write', 'metadata must be an object' )
      unless ref($metadata) eq 'HASH';
    return $self->_with( metadata => $metadata );
}

sub with_foreign_key_guards {
    my ( $self, $guards ) = @_;
    Selecto::Error->throw( 'invalid_write',
        'foreign_key_guards must be an array' )
      unless ref($guards) eq 'ARRAY';
    return $self->_with( foreign_key_guards => $guards );
}

sub _clone {
    my ($value) = @_;

    # Scalars are copied inline; only references recurse. Same result as
    # cloning every element, without a call per scalar.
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

package Selecto::Write::Batch;

use 5.034;
use strict;
use warnings;
use Scalar::Util   qw(blessed);
use Selecto::Error ();

sub new {
    my ( $class, @commands ) = @_;
    @commands = @{ $commands[0] }
      if @commands == 1 && ref( $commands[0] ) eq 'ARRAY';
    Selecto::Error->throw( 'invalid_write', 'batch must contain commands' )
      unless @commands;
    Selecto::Error->throw( 'invalid_write', 'batch contains a non-command' )
      if grep { !blessed($_) || !$_->isa('Selecto::Write::Command') } @commands;
    return bless { commands => [@commands] }, $class;
}

sub commands { return [ @{ $_[0]->{commands} } ]; }

package Selecto::Write::Graph;

use 5.034;
use strict;
use warnings;
use Scalar::Util          qw(blessed reftype);
use Hash::Util::FieldHash qw(fieldhash);
use Selecto::Error        ();

# Original caller result intent is kept outside mutable graph metadata. Generated
# binding keys may be added to native commands, but governance rechecks this
# original intent and result projection never grants execution authority.
fieldhash my %PUBLIC_RETURNING;

# Graphs lowered from explicit child deltas (Selecto::Write::NestedGraph's
# compile_delta). Kept outside the graph, so no caller data can claim it.
fieldhash my %UPDATE_DELTA;
sub _mark_update_delta { $UPDATE_DELTA{ $_[0] } = 1; return $_[0] }
sub _is_update_delta   { return $UPDATE_DELTA{ $_[0] } ? 1 : 0 }

sub new {
    my ( $class, %args ) = @_;
    require Selecto::Domain::QueryContract;
    my $metadata = Selecto::Domain::QueryContract->copy_declaration(
        { value => $args{metadata} // {} } )->{value};
    Selecto::Error->throw( 'invalid_write_graph',
        'graph metadata must be bounded plain informational data' )
      unless ref($metadata) eq 'HASH';
    my $nodes = $args{nodes};
    Selecto::Error->throw( 'invalid_write_graph',
        'graph nodes must be a non-empty array' )
      unless ref($nodes) eq 'ARRAY' && @$nodes && @$nodes <= 1000;

    my ( %seen, %required_returning, %required_returning_seen,
        %public_returning );
    my %compared;
    my @normalized;
    for my $index ( 0 .. $#$nodes ) {
        my $node_spec = $nodes->[$index];
        Selecto::Error->throw( 'invalid_write_graph',
            'graph node must be an object' )
          unless ref($node_spec) eq 'HASH';
        my $id = defined( $node_spec->{id} ) ? "$node_spec->{id}" : '';
        Selecto::Error->throw( 'invalid_write_graph',
            'graph node id must be unique and non-empty' )
          unless $id ne '' && !$seen{$id}++;
        Selecto::Error->throw( 'invalid_write_graph',
            "graph node $id must contain a write command" )
          unless blessed( $node_spec->{command} )
          && $node_spec->{command}->isa('Selecto::Write::Command');
        my $reference = $node_spec->{reference_only} // 0;
        Selecto::Error->throw( 'invalid_write_graph',
            'reference_only must be an explicit boolean' )
          unless ( !ref($reference) || JSON::PP::is_bool($reference) )
          && "$reference" =~ /\A[01]\z/;
        Selecto::Error->throw( 'invalid_write_graph',
            'read anchors require one empty update' )
          if $reference
          && ( $node_spec->{command}->operation ne 'update'
            || keys %{ $node_spec->{command}->assignments }
            || ( $node_spec->{command}->expected_count // 0 ) != 1 );
        my $bindings = $node_spec->{bindings} // [];
        Selecto::Error->throw( 'invalid_write_graph',
            "graph node $id bindings must be an array" )
          unless ref($bindings) eq 'ARRAY';
        Selecto::Error->throw( 'invalid_write_graph',
            'graph root must not contain bindings' )
          if $index == 0 && @$bindings;

        # A graph may contain independent writes. Bindings, when present, still
        # have to point to an earlier node and may never overwrite assignments.
        my $assignments = $node_spec->{command}->assignments;
        my %bound_fields;
        my @normalized_bindings = map {
            my $binding_spec = $_;
            Selecto::Error->throw( 'invalid_write_graph',
                "graph node $id binding must be an object" )
              unless ref($binding_spec) eq 'HASH';
            my $field =
              defined( $binding_spec->{field} ) ? "$binding_spec->{field}" : '';
            my $from =
              defined( $binding_spec->{from} ) ? "$binding_spec->{from}" : '';
            my $key =
              defined( $binding_spec->{key} ) ? "$binding_spec->{key}" : '';
            Selecto::Error->throw( 'invalid_write_graph',
                "graph node $id binding requires field, from, and key" )
              unless $field ne '' && $from ne '' && $key ne '';
            Selecto::Error->throw( 'invalid_write_graph',
                "graph node $id binding field and key must be identifiers" )
              unless $field =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/
              && $key =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
            Selecto::Error->throw( 'invalid_write_graph',
                "graph node $id binding source $from must be an earlier node" )
              unless exists( $seen{$from} ) && $from ne $id;
            Selecto::Error->throw( 'invalid_write_graph',
                "graph node $id binds field $field more than once" )
              if $bound_fields{$field}++;
            Selecto::Error->throw( 'invalid_write_graph',
                "graph node $id binding would overwrite assignment $field" )
              if exists $assignments->{$field};
            my $scope_field =
              defined( $binding_spec->{scope_field} )
              ? "$binding_spec->{scope_field}"
              : undef;
            Selecto::Error->throw( 'invalid_write_graph',
                "graph node $id binding scope_field must equal field" )
              if defined($scope_field) && $scope_field ne $field;

            if ( !$required_returning_seen{$from}{$key}++ ) {
                push @{ $required_returning{$from} }, $key;
            }
            {
                field => $field,
                from  => $from,
                key   => $key,
                (
                    defined($scope_field) ? ( scope_field => $scope_field ) : ()
                )
            };
        } @$bindings;
        my $comparisons =
          _comparisons( $id, $node_spec, \@normalized_bindings );
        for (@$comparisons) {
            my ( $from, $key ) = @{$_}{qw(from key)};
            next if $required_returning_seen{$from}{$key}++;
            push @{ $required_returning{$from} }, $key;
            $compared{$from}{$key} = 1;
        }
        delete $compared{ $_->{from} }{ $_->{key} } for @normalized_bindings;
        my $original_returning = $node_spec->{command}->metadata;
        $public_returning{$id} =
          exists( $original_returning->{returning} )
          ? Selecto::Domain::QueryContract->copy_declaration(
            { value => $original_returning->{returning} } )->{value}
          : undef;
        push @normalized,
          {
            id             => $id,
            command        => $node_spec->{command},
            bindings       => \@normalized_bindings,
            reference_only => $reference ? 1 : 0,
            ( @$comparisons ? ( comparisons => $comparisons ) : () ),
          };
    }

    # Every downstream binding key must be materialized by its source write.
    # Add those internal RETURNING fields without mutating the caller's command
    # or discarding explicitly requested result fields.
    for my $node (@normalized) {
        my $required = $required_returning{ $node->{id} } // [];
        next unless @$required;
        my $metadata  = $node->{command}->metadata;
        my $returning = $metadata->{returning} // [];
        Selecto::Error->throw( 'invalid_write',
            'returning must be an array of field names' )
          unless ref($returning) eq 'ARRAY' && !grep { !defined($_) || ref($_) }
          @$returning;
        my %returned = map { ( "$_" => 1 ) } @$returning;
        $metadata->{returning} = [
            map { "$_" } @$returning,
            map { $returned{"$_"}++ ? () : "$_" } @$required,
        ];
        $node->{command} = $node->{command}->with_metadata($metadata);
    }
    my $sets = $args{owned_sets} // [];
    Selecto::Error->throw( 'invalid_write_graph',
        'owned_sets must be a bounded array' )
      unless ref($sets) eq 'ARRAY' && @$sets <= 1000;
    my ( %set_seen, @sets );
    for my $set (@$sets) {
        Selecto::Error->throw( 'invalid_write_graph',
'owned set must declare parent, relationship, nodes and delete_missing or reject_missing'
          )
          unless ref($set) eq 'HASH'
          && !grep {
            !/\A(?:parent|relationship|nodes|delete_missing|reject_missing)\z/
          }
          keys %$set;
        my ( $parent, $relationship ) = @{$set}{qw(parent relationship)};
        Selecto::Error->throw( 'invalid_write_graph',
            'owned set parent and relationship must be declared names' )
          unless defined($parent)
          && !ref($parent)
          && $seen{$parent}
          && defined($relationship)
          && !ref($relationship)
          && $relationship =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/
          && !$set_seen{"$parent/$relationship"}++;
        Selecto::Error->throw( 'invalid_write_graph',
            'owned set nodes must be distinct existing child ids' )
          unless ref( $set->{nodes} ) eq 'ARRAY' && @{ $set->{nodes} } <= 1000;
        my %members;
        Selecto::Error->throw( 'invalid_write_graph',
            'owned set nodes must be distinct existing child ids' )
          if grep {
                !defined($_)
              || ref($_)
              || !$seen{$_}
              || $_ eq $parent
              || $members{$_}++
          } @{ $set->{nodes} };
        my $has_del = defined( $set->{delete_missing} )
          && ( !ref( $set->{delete_missing} )
            || JSON::PP::is_bool( $set->{delete_missing} ) )
          && "$set->{delete_missing}" eq '1';
        my $has_rej = defined( $set->{reject_missing} )
          && ( !ref( $set->{reject_missing} )
            || JSON::PP::is_bool( $set->{reject_missing} ) )
          && "$set->{reject_missing}" eq '1';
        Selecto::Error->throw( 'invalid_write_graph',
            'owned set requires explicit delete_missing or reject_missing' )
          unless $has_del || $has_rej;
        push @sets,
          {
            parent       => "$parent",
            relationship => "$relationship",
            nodes        => [ @{ $set->{nodes} } ],
            ( $has_del ? ( delete_missing => 1 ) : () ),
            ( $has_rej ? ( reject_missing => 1 ) : () ),
          };
    }
    my $self = bless {
        nodes      => \@normalized,
        owned_sets => \@sets,
        metadata   => $metadata,
        _compared  => \%compared
    }, $class;
    $PUBLIC_RETURNING{$self} = \%public_returning;
    return $self;
}

# What a stored child must meet beside its parent key: its field compared with a
# value of a parent that the node binds to.
sub _comparisons {
    my ( $id, $node, $bindings ) = @_;
    my $comparisons = $node->{comparisons} // [];
    my $refuse      = sub {
        Selecto::Error->throw( 'invalid_write_graph',
            "graph node $id comparisons $_[0]" );
    };
    $refuse->('must be an array') unless ref($comparisons) eq 'ARRAY';
    return []                     unless @$comparisons;

  # The engine compares a new child too, with the conditions of its association.
    $refuse->('are for a child that is updated or deleted')
      unless $node->{command}->operation =~ /\A(?:update|delete)\z/
      || $node->{command}->metadata->{__selecto_association_limits};
    my %parent = map { ( $_->{from} => 1 ) } @$bindings;
    return [
        map {
            my $entry = $_;
            $refuse->('take only field, op, from, key and open')
              if ref($entry) ne 'HASH'
              || grep { !/\A(?:field|op|from|key|open)\z/ } keys %$entry;
            my ( $field, $op, $from, $key ) =
              map { $_ // '' } @{$entry}{qw(field op from key)};
            $refuse->('require a field and a key that are identifiers')
              if grep { ref || !/\A[A-Za-z_][A-Za-z0-9_]*\z/ } $field, $key;
            $refuse->('require an op of eq, ne, lt, lte, gt or gte')
              if ref($op) || $op !~ /\A(?:eq|ne|lte?|gte?)\z/;
            $refuse->('compare with a parent that the node binds to')
              if ref($from) || !$parent{$from};
            my $open = $entry->{open} // 0;
            $refuse->('take open as a boolean, with lt, lte, gt or gte')
              if ( ref($open) && !JSON::PP::is_bool($open) )
              || "$open" !~ /\A[01]\z/
              || $open && $op =~ /\A(?:eq|ne)\z/;
            {
                field => $field,
                op    => $op,
                from  => $from,
                key   => $key,
                ( $open ? ( open => 1 ) : () )
            };
        } @$comparisons
    ];
}

sub public_returning {
    my ( $self, $id ) = @_;
    Selecto::Error->throw( 'invalid_write_graph',
        'public returning requires a constructed graph and declared node' )
      unless exists( $PUBLIC_RETURNING{$self} )
      && defined($id)
      && !defined( reftype($id) )
      && exists( $PUBLIC_RETURNING{$self}{$id} );
    require Selecto::Domain::QueryContract;
    return Selecto::Domain::QueryContract->copy_declaration(
        { value => $PUBLIC_RETURNING{$self}{$id} } )->{value};
}

sub metadata {
    require Selecto::Domain::QueryContract;
    return Selecto::Domain::QueryContract->copy_declaration(
        { value => $_[0]->{metadata} // {} } )->{value};
}

sub validate {
    my ($self) = @_;
    my $nodes = $self->nodes;
    for my $node (@$nodes) {
        my $metadata  = $node->{command}->metadata;
        my $returning = $self->public_returning( $node->{id} );
        if ( defined($returning) ) { $metadata->{returning} = $returning }
        else                       { delete $metadata->{returning} }
        $node->{command} = $node->{command}->with_metadata($metadata);
    }
    return __PACKAGE__->new(
        nodes      => $nodes,
        owned_sets => $self->owned_sets,
        metadata   => $self->metadata
    );
}

sub owned_sets {
    return [
        map {
            { %$_, nodes => [ @{ $_->{nodes} } ] }
        } @{ $_[0]->{owned_sets} // [] }
    ];
}

sub nodes {
    return [
        map {
            {
                %{$_}, bindings => [
                    map {
                        { %$_ }
                    } @{ $_->{bindings} }
                  ],
                  (
                    $_->{comparisons}
                    ? (
                        comparisons => [
                            map {
                                { %$_ }
                            } @{ $_->{comparisons} }
                        ]
                      )
                    : ()
                  ),
            }
        } @{ $_[0]->{nodes} }
    ];
}

package Selecto::Write::Graph::Result;

use 5.034;
use strict;
use warnings;

sub new      { my ( $class, %args ) = @_; return bless {%args}, $class; }
sub nodes    { return { %{ $_[0]->{nodes} // {} } }; }
sub root     { return $_[0]->{root}; }
sub metadata { return { %{ $_[0]->{metadata} // {} } }; }

package Selecto::Write::Result;

use 5.034;
use strict;
use warnings;

sub new {
    my ( $class, %args ) = @_;
    require Selecto::Domain::QueryContract;
    my $metadata = Selecto::Domain::QueryContract->copy_declaration(
        { value => $args{metadata} // {} } )->{value};
    Selecto::Error->throw( 'invalid_write',
        'result metadata must be a bounded plain object' )
      unless ref($metadata) eq 'HASH';
    return bless { %args, metadata => $metadata }, $class;
}

sub metadata {
    require Selecto::Domain::QueryContract;
    return Selecto::Domain::QueryContract->copy_declaration(
        { value => $_[0]->{metadata} // {} } )->{value};
}
sub operation     { return $_[0]->{operation}; }
sub affected_rows { return $_[0]->{affected_rows}; }
sub values        { return { %{ $_[0]->{values} // {} } }; }

sub to_hash {
    my ($self) = @_;
    my $value = {
        operation     => $self->{operation},
        affected_rows => $self->{affected_rows}
    };
    $value->{values}   = $self->values   if keys %{ $self->{values}   // {} };
    $value->{metadata} = $self->metadata if keys %{ $self->{metadata} // {} };
    return $value;
}

1;

__END__

=head1 NAME

Selecto::Write - portable write commands, batches, graphs and results

=head1 SYNOPSIS

  use Selecto;

  # A write is an intent: the engine builds and checks the command.
  my $command = $engine->write_command(
      operation   => 'update',
      assignments => {
          quantity   => Selecto::Write::Expression->decrement('quantity', 1),
          updated_at => Selecto::Write::Expression->current_timestamp,
      },
      filter => ['eq', 'id', 42],
  );
  my $result = $engine->execute_write($command);
  print $result->affected_rows;

  # The fluent builder compiles to the same intent:
  $engine->write->update->assignments(status => 'closed')->filter(['id', 42])->execute;

  # Nested or cross-table writes: a portable Selecto::Write::Operation,
  # compiled to a command or graph that the engine then governs.

=head1 DESCRIPTION

Write through intents: C<< $engine->write_command(...) >> for one table, the
fluent builder (C<< $engine->write >>), or
L<Selecto::Write::Operation> for nested and cross-table writes, which
L<Selecto::Write::PortableCommand> compiles. These are the portable write model
every Selecto runtime shares. The packages below are the layer those compile
to: adapters, tooling and hand-assembled batches and graphs use them directly.

Writes in Selecto are data. A L</Selecto::Write::Command> says what to
change; the L<Selecto::Engine> checks it against the domain's C<writes>
contract, applies trusted tenant scope, and passes it to the adapter with a
single-use L<Selecto::Write::Authorization>. SQL adapters refuse to execute
a command, batch or graph that did not come through an engine
(C<ungoverned_write>).

Every write, batch and graph runs in a transaction. When a command's
affected-row count differs from C<expected_count> the transaction rolls back
and C<cardinality_mismatch> is thrown with the expected count in its details
(never the matched count).

Loading C<Selecto::Write> loads all the packages below and
L<Selecto::Write::Expression>.

=head1 Selecto::Write::Command

=head2 new

  my $command = Selecto::Write::Command->new(
      operation      => 'update',       # insert, update, upsert or delete
      relation       => 'orders',       # the domain's table
      assignments    => {status => 'closed'},
      predicate      => Selecto::Expression->eq('id', 42),
      expected_count => 1,              # default 1; undef: any number, see bulk
      metadata       => {returning => ['id', 'status']},
  );

Assignment values are plain scalars or L<Selecto::Write::Expression>
objects. The C<predicate> is a L<Selecto::Expression> over root fields only;
association paths and computed fields fail with C<unknown_field>.

C<metadata> keys:

=over 4

=item C<returning>

Root fields to return; they appear in C<values> of the result. Requires the
adapter's C<returning> write capability.

=item C<conflict_target>, C<upsert_update_fields>

Required for upserts: the unique key columns, and the fields to update when
the row exists.

=back

The engine's rules for each operation:

=over 4

=item *

Only root fields granted in C<writes.fields> (C<insertable>,
C<updatable>) can be assigned (C<write_field_not_writable>). A C<fields> list of the
operation, or C<write> on the column, can take a grant away.

=item *

C<required> fields must be present on inserts and upserts; all omissions are
reported together as C<missing_required_write_fields>.

=item *

An C<expected_count> above one, or C<undef>, on an update or a delete needs
C<bulk> or a wider C<expected_cardinality> on the operation. Otherwise the write is
refused with C<expected_cardinality_policy_violation>.

=item *

Date assignments must be C<YYYY-MM-DD> or C<undef>.

=item *

Operations the contract does not enable fail with
C<write_operation_not_enabled>.

=back

=head2 Accessors and copies

C<operation>, C<relation>, C<assignments>, C<predicate>,
C<scope_predicate>, C<query_enforcement>, C<expected_count>, C<metadata>,
C<foreign_key_guards>. C<with_assignments>, C<with_metadata>,
C<with_scope_predicate>, C<with_query_enforcement> and
C<with_foreign_key_guards> return modified copies. Commands are never changed
in place. The engine sets C<foreign_key_guards> on every command it governs
(see L<Selecto::Engine/"References to other tenants' rows">), replacing any
the caller supplied.

=head1 Selecto::Write::Batch

  my $batch = Selecto::Write::Batch->new(@commands);   # or \@commands
  my $results = $engine->execute_batch($batch);        # array of results

Runs several commands atomically: if any fails or misses its expected count,
all are rolled back. C<commands> returns the list.

=head1 WRITE GRAPHS

  my $graph = Selecto::Write::Graph->new(nodes => [
      {id => 'order', command => $insert_order},
      {id => 'line',  command => $insert_line,
       bindings => [{field => 'order_id', from => 'order', key => 'id'}]},
  ]);
  my $result = $engine->execute_graph($graph);
  my $order_id = $result->root->values->{id};
  my $line_id  = $result->nodes->{line}->values->{id};

A C<Selecto::Write::Graph> is an ordered list of nodes executed in one
transaction. The first node is the root and has no bindings; every later
node binds at least one field to a value returned by an earlier node.
Construction rejects missing, forward or duplicate bindings and bindings that
would overwrite an authored assignment, and adds the keys later nodes need to
their source node's C<returning>.

The engine checks each child against a writable relationship declared by its
parent's domain:

  writes => {
      relationships => {
          lines => {
              writable => 1, ownership => 'owned', table => 'order_lines',
              parent_key => 'id', child_key => 'order_id',
              allowed_ops => [qw(insert update delete)],
              domain => {...},   # the child's canonical domain; required when strict
          },
      },
  }

Children stay under the parent row they bind to. Update and delete children
receive the parent key as a C<WHERE> condition, never as an assignment; an
upsert child's C<conflict_target> must include the parent key. Graph
execution requires the adapter's C<write_graph> capability (PostgreSQL,
DuckDB, and SQLite 3.35 or newer).

A child also has to belong to the association that has the name of its relationship:
to its C<where> and C<conditions>. A stored child that does not is refused as one that
is not there, and a new or changed one is read again after it is stored. If several
relationships lead to the table by the same key, the command names its own with
C<< metadata => {nested_graph => {relationship => 'open_lines'}} >>.

C<comparisons> asks more of a stored child, one that is updated, deleted or a
C<reference_only> anchor. It compares fields of the child with values of a parent that it binds to:

  {id => 'note', command => $update_note,
   bindings    => [{field => 'parent_id', from => 'customer', key => 'id'}],
   comparisons => [{field => 'kind', op => 'eq', from => 'customer', key => 'note_kind'}]},

C<op> is C<eq>, C<ne>, C<lt>, C<lte>, C<gt> or C<gte>, read from the child to the
parent; C<< open => 1 >> lets an ordering also take a child whose field is NULL. A
NULL of the parent meets no comparison. The comparison is part of the child's
own statement, and the graph holds the parent's row, so what another session
changes meanwhile counts. If the child assigns the compared field,
its new value has to meet the comparison too. A child that does not meet it is refused as one that is
not there. If the graph changes the parent's field, the new value counts. Both
fields must be stored fields of their domains, and a value that is read from the
parent only for this is not in the result.

C<Selecto::Write::Graph::Result> has C<root> and C<nodes> (a hash of node id
to L</Selecto::Write::Result>).

=head1 Selecto::Write::Result

C<operation>, C<affected_rows>, C<values> (a hash of the C<returning>
fields), and C<to_hash>, which returns
C<< {operation => ..., affected_rows => ..., values => {...}} >> for JSON
responses.

=head1 TENANT SCOPE

Declare C<< writes.scope.tenant => {field => ..., satisfied_by => ['trusted_context']} >>
and construct the engine with C<< scope => {tenant => $tenant} >>. The
tenant is then added to every update and delete predicate and assigned on
every insert, and commands naming another tenant fail. An engine tenant
bounds the writes of a domain with a C<source.tenant_field> the same way
even without C<writes.scope.tenant>; when C<writes.scope.tenant> names
another column than C<source.tenant_field>, the tenant binds
C<source.tenant_field> and the scope column is pinned only by the host. The
full rules are in
L<Selecto::Engine/TENANT SCOPE>.

=head1 REQUIRED PREDICATES

A domain's required predicate (L<Selecto::Domain/with_required_predicate>)
guards every governed write: commands, batch members, the root node of a
graph (children are already confined to their parent row), actions at
preview and execute, and L<Selecto::API::EngineHandler> writes. The engine
adds it to the command's C<scope_predicate> once (a command already carrying
it, or one whose query enforcement does, is not guarded twice) after
C<writes.scope.tenant>, so both boundaries hold.

=over 4

=item *

Updates and deletes match only rows inside the predicate, so a row outside
it is never changed and C<expected_count> counts only rows inside it.

=item *

Inserted rows must satisfy the predicate before the transaction opens
(C<query_rule_violation>; C<query_rule_not_evaluable> when an inserted value
it reads is missing or cannot be compared, and C<invalid_value> when it is no
value of the type of its field).

=item *

Upserts are refused with C<query_enforcement_unsupported_operation> ("upsert
is not supported on a domain with a required predicate"), because a conflict
can resolve to a row outside the predicate.

=item *

A predicate that reads an association field has no portable write form:
every write on the domain fails with C<query_rule_unsupported_field>
("association fields are not portable write guards"), with C<relation> and
the sorted association C<fields> paths in the details.

=back

This deliberately goes beyond the shared protocol's earlier rule that
required predicates are read scopes. A domain without a required predicate
is unaffected.

=head1 QUERY-GUARDED WRITES

L<Selecto::Engine/enforce_query> attaches the predicate of the query that
selected a row to the write that changes it, so a row that stopped matching
between read and write is not changed. The adapter combines the command
predicate, trusted scope and captured predicate in one statement; SQL
three-valued logic is preserved and domain drift fails closed. Nothing but the
filter of the query is applied, not its C<limit> or C<offset>.

=head1 TRANSACTIONS

Adapters open and commit their own transactions on an idle handle. Inside a
transaction the host already holds open, a managed write runs in a
savepoint: it commits or rolls back with the host's transaction and a
failure undoes only the write. A host can instead construct the adapter
with C<< transaction_mode => 'external' >> and an C<< AutoCommit => 0 >> DBI
handle; the adapter then never begins, commits, rolls back or creates
savepoints, and the host must commit on success and roll back on every
exception. See L<Selecto::SQL/transaction_mode>.

=head1 SEE ALSO

L<Selecto>, L<Selecto::Engine>, L<Selecto::Write::Expression>,
L<Selecto::Domain/writes>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
