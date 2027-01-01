package Selecto::Telemetry::Projection;
use strict;
use warnings;
use Scalar::Util         qw(blessed);
use Selecto::QueryPolicy ();

sub sanitize {
    my ( $class, $p ) = @_;
    my $r = {
        profile    => $p->{profile},
        operation  => 'read',
        shape      => $p->{shape},
        fields     => [ @{ $p->{fields} // [] } ],
        aggregates => [],
        filters    => [],
        group_by   => [ @{ $p->{group_by} // [] } ],
        order_by   => []
    };
    for my $part (qw(aggregates filters order_by)) {
        my @keys =
            $part eq 'aggregates' ? qw(function field)
          : $part eq 'filters'    ? qw(field operator)
          :                         qw(field direction);
        $r->{$part} = [
            map {
                my $v = $_;
                +{ map { exists( $v->{$_} ) ? ( $_ => $v->{$_} ) : () } @keys }
            } @{ $p->{$part} // [] }
        ];
    }
    for (qw(limit offset)) {
        $r->{$_} = 0 + $p->{$_}
          if defined( $p->{$_} )
          && !ref( $p->{$_} )
          && $p->{$_} =~ /\A[0-9]+\z/;
    }
    return $r;
}

sub shape {
    my ( $class, $q ) = @_;

    # The common detail projection has only public field expressions. Avoid
    # allocating two recursive walkers for nodes which cannot contain either
    # aggregates, windows or related collections. Other expressions retain
    # the complete classifier below, including its precedence.
    my $fields_only = 1;
    for my $node ( @{ $q->{selections} // [] } ) {
        if (   !blessed($node)
            || !$node->isa('Selecto::Expression')
            || $node->{kind} ne 'field' )
        {
            $fields_only = 0;
            last;
        }
    }
    if ($fields_only) {
        return 'grouping_sets' if ( $q->{grouping_mode} // 'plain' ) ne 'plain';
        return 'nested'
          if @{ $q->{members} // [] } || @{ $q->{subqueries} // [] };
        return 'set_operation' if @{ $q->{set_operations} // [] };
        return @{ $q->{groups} // [] } ? 'aggregate' : 'detail';
    }
    my $contains;
    $contains = sub {
        my ( $node, $kinds ) = @_;
        if ( blessed($node) && $node->isa('Selecto::Expression') ) {
            return 1 if $kinds->{ $node->{kind} };
            return 0 if $node->{kind} eq 'literal';
            return $contains->( $node->{arguments}, $kinds );
        }
        return scalar( grep { $contains->( $_, $kinds ) } @$node )
          if ref($node) eq 'ARRAY';
        return 0;
    };
    my $shape = 'detail';
    $shape = 'aggregate'
      if @{ $q->{groups} // [] }
      || grep { Selecto::QueryPolicy::_aggregates($_) }
      @{ $q->{selections} // [] };
    $shape = 'window' if $contains->( $q->{selections}, { window => 1 } );
    $shape = 'set_operation' if @{ $q->{set_operations} // [] };
    $shape = 'nested'
      if @{ $q->{members} // [] }
      || @{ $q->{subqueries} // [] }
      || $contains->(
        $q->{selections}, { related_rows => 1, related_collection => 1 }
      );
    $shape = 'grouping_sets' if ( $q->{grouping_mode} // 'plain' ) ne 'plain';
    return $shape;
}

sub query {
    my ( $class, $domain, $q ) = @_;
    my $shape = $class->shape($q);
    my $p     = {
        profile    => 'selecto.query.v1',
        operation  => 'read',
        shape      => $shape,
        fields     => [],
        aggregates => [],
        filters    => [],
        group_by   => [],
        order_by   => []
    };
    my $field = sub {
        my ($e) = @_;
        return
             unless blessed($e)
          && $e->isa('Selecto::Expression')
          && $e->{kind} eq 'field';
        my $f = $e->{arguments}[0];
        return unless eval { $domain->field_is_public($f) };
        return $f;
    };
    for ( @{ $q->{selections} // [] } ) {
        if    ( my $f = $field->($_) ) { push @{ $p->{fields} }, $f }
        elsif ( blessed($_) && $_->isa('Selecto::Expression') ) {
            my $fn = $_->{kind};
            my $f  = $field->( $_->{arguments}[0] );
            $fn = 'count' if $fn eq 'count_field';
            if ( defined($f) && Selecto::QueryPolicy::_aggregates($_) ) {
                $fn = 'other'
                  unless $fn =~ /\A(?:count|count_distinct|sum|avg|min|max)\z/;
                push @{ $p->{aggregates} }, { function => $fn, field => $f };
            }
            elsif ( $fn eq 'count' && !@{ $_->{arguments} } ) {
                push @{ $p->{aggregates} },
                  { function => 'count', field => '*' };
            }
        }
    }
    my $walk;
    $walk = sub {
        my ($e) = @_;
        return unless blessed($e) && $e->isa('Selecto::Expression');
        if ( $e->{kind} eq 'exists' ) {
            push @{ $p->{filters} },
              map { { field => $_, operator => 'other' } }
              grep {
                eval { $domain->field_is_public($_) }
              } Selecto::Expression->field_references($e);
            return;
        }
        if ( $e->{kind} eq 'not' ) { $walk->( $e->{arguments}[0] ); return; }
        if ( $e->{kind} eq 'and' || $e->{kind} eq 'or' ) {
            $walk->($_) for @{ $e->{arguments}[0] };
            return;
        }
        my $f = $field->( $e->{arguments}[0] );
        if ( defined $f ) {
            my $op = $e->{kind};
            $op = 'neq' if $op eq 'ne';
            $op = 'other'
              unless $op =~
/\A(?:eq|neq|gt|gte|lt|lte|between|in|not_in|contains|starts_with|ends_with|is_null|not_null)\z/;
            push @{ $p->{filters} }, { field => $f, operator => $op };
        }
    };
    $walk->( $q->{predicate} );
    for ( @{ $q->{groups} // [] } ) {
        my $f = $field->($_);
        push @{ $p->{group_by} }, $f if defined $f;
    }
    for ( @{ $q->{orders} // [] } ) {
        my $f = $field->( $_->[0] );
        push @{ $p->{order_by} },
          {
            field     => $f,
            direction => lc( $_->[1] ) eq 'desc' ? 'desc' : 'asc'
          }
          if defined $f;
    }
    for my $pair ( [ limit => 'limit_value' ], [ offset => 'offset_value' ] ) {
        $p->{ $pair->[0] } = $q->{ $pair->[1] }
          if defined( $q->{ $pair->[1] } );
    }
    return $p;
}
1;
