package Selecto::Telemetry::Engine;
use strict;
use warnings;
use Selecto::Telemetry             ();
use Selecto::Telemetry::Projection ();
use Selecto::Telemetry::SQLProof   ();

my %OPERATION_KIND = (
    _all_operation            => 'execute',
    _stream_operation         => 'stream_open',
    _compile_operation        => 'validate',
    _preview_write_operation  => 'write_preview',
    _execute_write_operation  => 'write_execute',
    _execute_batch_operation  => 'write_execute',
    _execute_graph_operation  => 'write_execute',
    _preview_action_operation => 'write_preview',
    _execute_action_operation => 'write_execute',
    _projection_sum_operation => 'count'
);

sub attempt {
    my ( $class, $engine, $method, $args, $work ) = @_;
    my $t = $engine->{telemetry} // Selecto::Telemetry->current_telemetry;
    return $work->() unless $t && $t->enabled;
    my $kind = $OPERATION_KIND{$method};
    return $work->() unless $kind;
    my $active = Selecto::Telemetry->current_span;
    if (   $active
        && $active->{record}{role} eq 'operation'
        && ( $Selecto::Telemetry::SCOPE // {} )->{reuse_operation} )
    {
        $active->domain( $engine->{telemetry_domain} // $engine->{domain}{name},
            $engine->{domain}->fingerprint );
        my $ctx = $engine->adapter->{_selecto_db_context};
        $active->db_context_role( $ctx->{role} )
          if $ctx && defined( $ctx->{role} );
        my $result = $work->();
        $active->{delivery_rows} = scalar( @{ $result->{rows} } )
          if $method eq '_all_operation'
          && ref($result) eq 'HASH'
          && ref( $result->{rows} ) eq 'ARRAY';
        return $result;
    }
    return $work->()
      if $active
      && ( $active->{record}{role} eq 'write_preview'
        || $active->{record}{role} eq 'write_execute' );

    if ( $method eq '_compile_operation' && $active ) {
        return $work->();
    }
    local $engine->{_telemetry_sql_proof};
    return $t->operation(
        { operation_kind => $kind },
        sub {
            my ($op) = @_;
            $op->domain( $engine->{telemetry_domain} // $engine->{domain}{name},
                $engine->{domain}->fingerprint );
            my $ctx = $engine->adapter->{_selecto_db_context};
            $op->db_context_role( $ctx->{role} )
              if $ctx && defined( $ctx->{role} );
            my $result;
            {
                if ( $kind =~ /\Awrite_/ ) {
                    my $phase =
                      $kind eq 'write_preview' ? 'preview' : 'execute';
                    $result = $t->run(
                        $kind,
                        {},
                        sub {
                            my ($s) = @_;
                            my ( $r, $ok, $e );
                            $ok = eval { $r = $work->(); 1 };
                            $e  = $@;
                            if ( !$ok ) {
                                my $f =
                                  Selecto::Telemetry->error_attributes( $e,
                                    $kind );
                                $s->fail(%$f);
                                my $wr =
                                  $f->{outcome} eq 'rejected'
                                  ? 'rejected'
                                  : ( $s->{record}{attributes}
                                      {'selecto.write.result'} // 'error' );
                                $s->write_result( $phase, $wr );
                                $op->write_result( $phase, $wr );
                                die $e;
                            }
                            if ( $phase eq 'preview' ) {
                                $s->write_result( $phase, 'previewed' );
                                $op->write_result( $phase, 'previewed' );
                            }

                         # A savepoint release cannot prove the host committed.
                         # Owned transaction hooks supply committed/rolled_back.

                            return $r;
                        }
                    );
                }
                else { $result = $work->() }
            }
            if ( $kind eq 'stream_open' ) {
                if ( ref($result) && eval { $result->can('next') } ) {
                    require Selecto::Telemetry::Stream;
                    Selecto::Telemetry::Stream->attach( $result, $op );
                }
            }
            elsif ( $kind eq 'execute' ) {
                my $rows =
                  ref($result) eq 'HASH' && ref( $result->{rows} ) eq 'ARRAY'
                  ? scalar( @{ $result->{rows} } )
                  : undef;
                $op->delivered( $rows, undef );
            }
            elsif ( $kind eq 'count' ) { $op->delivered( 1, undef ) }
            return $result;
        }
    );
}

sub compile {
    my ( $class, $e, $q, $work ) = @_;
    my $op = Selecto::Telemetry->current_span;
    my $t  = Selecto::Telemetry->current_telemetry;

    # Value-free audit projections are only needed when a sink requested them.
    my $p =
      $t->{audit}
      ? Selecto::Telemetry::Projection->query( $e->{domain}, $q )
      : undef;
    my $shape    = $p ? $p->{shape} : Selecto::Telemetry::Projection->shape($q);
    my $override = ( $Selecto::Telemetry::SCOPE // {} )->{shape_override};
    $shape = $override
      if defined($override)
      && $override =~
/\A(?:detail|aggregate|grouping_sets|pivot|window|set_operation|nested|other)\z/;
    $p->{shape} = $shape if $p;
    $op->shape($shape);
    $op->validated( $p, $e->{telemetry_audit} )
      if $p
      && $op->{record}{attributes}{'selecto.operation.kind'} ne 'validate'
      && !$op->{audit_intent};
    my $s = $t->start('compile');
    return $s->run(
        sub {
            my $statement = $work->();
            $op->validated( $p, $e->{telemetry_audit} )
              if $p
              && $op->{record}{attributes}{'selecto.operation.kind'} ne
              'validate'
              && !$op->{audit_intent};
            $e->{_telemetry_sql_proof} =
              Selecto::Telemetry::SQLProof->compile( $e->{domain}, $q,
                $statement )
              if $t->{capture_query_text};
            return $statement;
        }
    );
}

sub dispatch {
    my ( $class, $e, $operation, $work ) = @_;
    my $t = $e->{telemetry} // Selecto::Telemetry->current_telemetry;
    return $work->()
      unless $t && $t->enabled && Selecto::Telemetry->current_span;
    return $t->run(
        execute =>
          { db_system => $e->{adapter}->name, db_operation => $operation },
        sub {
            my ($s) = @_;
            $s->query_text( $e->{_telemetry_sql_proof} )
              if $operation eq 'SELECT';
            return $work->();
        }
    );
}

sub transform {
    my ( $class, $work ) = @_;
    my $t = Selecto::Telemetry->current_telemetry;
    return $work->() unless $t && $t->enabled;
    return $t->run( transform => {}, $work );
}
1;
