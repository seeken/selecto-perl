package Selecto::Telemetry::Corpus;
use strict;
use warnings;
use JSON::PP                       ();
use Storable                       qw(dclone);
use Digest::SHA                    qw(sha256_hex);
use Time::HiRes                    ();
use Selecto::Telemetry             ();
use Selecto::Telemetry::Projection ();

# Evidence is adapter-only test data. Paired runs never export source outcomes.
sub observe {
    my ( $class, $case, $probe ) = @_;
    $probe //= {};
    my $obs      = $class->_capture( $case, $probe );
    my $disabled = dclone($case);
    @{ $disabled->{scenario}{config} }{qw(observer sdk audit)} = ( 0, 0, 0 );
    my $baseline = {};
    $class->_capture( $disabled, $baseline );
    my $json    = JSON::PP->new->utf8->canonical;
    my $outcome = sub {
        my ($p) = @_;
        my %value = %$p;
        delete $value{restored};
        my $kind =
            ( $value{stream_terminal} // '' ) eq 'cancelled' ? 'cancelled'
          : ( $value{stream_terminal} // '' ) eq 'error'     ? 'error'
          : (
            grep {
                     ( $_->{failure} // '' ) ne ''
                  || $_->{jsonrpc_error}
                  || ( ref( $_->{result} ) eq 'HASH' && $_->{result}{error} )
            } @{ $value{returns} // [] }
          ) ? 'error' : 'result';
        return 'sha256:'
          . sha256_hex( $json->encode( { kind => $kind, value => \%value } ) );
    };
    $obs->{evidence}{result} = {
        instrumented   => $outcome->($probe),
        uninstrumented => $outcome->($baseline)
    };
    return $obs;
}

sub _context {
    my $c = Selecto::Telemetry->current;
    return
      defined($c) ? { map { $_ => $c->{$_} } qw(trace_id span_id) } : undef;
}

sub _capture {
    my ( $class, $case, $probe ) = @_;
    $probe //= {};
    $probe->{restored} = 1;
    my $initial = _context();
    my $s       = $case->{scenario};
    my ( $cfg, $in, $stub, $ctx ) = @{$s}{qw(config input stub contexts)};
    my $obs = {
        schema        => 'selecto.telemetry.observation.v1',
        case_id       => $case->{id},
        spans         => [],
        events        => [],
        metrics       => [],
        audit_records => [],
        resources     => {},
        evidence      => { context => [], lifecycles => [] }
    };

    # Localized test hooks observe real lifecycle creation and the actual stop
    # clock call even when sampling suppresses publication. No runtime API or
    # exporter carries evidence. No metric value is used to construct intervals.
    my $origin = Time::HiRes::clock_gettime( Time::HiRes::CLOCK_MONOTONIC() );
    my $start  = \&Selecto::Telemetry::start;
    my $finish = \&Selecto::Telemetry::Span::finish;
    my $clock  = \&Time::HiRes::clock_gettime;
    my %lifecycle;
    no warnings 'redefine';
    local *Selecto::Telemetry::start = sub {
        my $span = $start->(@_);
        my $r    = $span->{record};
        my $l    = {
            role           => $r->{role},
            operation_id   => $r->{attributes}{'selecto.operation.id'},
            start_offset_s => $span->{monotonic} - $origin
        };
        $lifecycle{ $r->{span_id} } = $l;
        push @{ $obs->{evidence}{lifecycles} }, $l;
        return $span;
    };
    local *Selecto::Telemetry::Span::finish = sub {
        my ( $span, %opts ) = @_;
        my $l = $lifecycle{ $span->{record}{span_id} };
        return $finish->(@_) if $span->{record}{state} eq 'ended';
        my $stop;
        local *Time::HiRes::clock_gettime = sub { $stop = $clock->(@_) };
        my $r = $finish->(@_);

        # The native cache point explicitly has zero duration and no stop clock.
        $l->{end_offset_s} = exists( $opts{duration} )
          && $opts{duration} == 0 ? $l->{start_offset_s} : $stop - $origin;
        return $r;
    };
    use warnings 'redefine';
    my %spans;
    my $t = Selecto::Telemetry->new(
        sampled            => $cfg->{sampled},
        capture_query_text => $cfg->{capture_query_text},
        ( $cfg->{tenant_hash} ? ( tenant_hash => $stub->{tenant_hash} ) : () ),
        (
            $cfg->{observer}
            ? (
                observer => sub {
                    die 'observer failure' if $stub->{observer_throws};
                    my $r = $_[0]->to_hash;
                    if ( $r->{record_type} eq 'span' ) {
                        $spans{ $r->{span_id} } = $r;
                    }
                    else { push @{ $obs->{metrics} }, $r }
                }
              )
            : ()
        ),
        (
            $cfg->{audit}
            ? (
                audit => sub {
                    push @{ $obs->{audit_records} }, dclone( $_[0] );
                    die 'audit failure' if $stub->{audit_sink_throws};
                }
              )
            : ()
        )
    );
    my $host = {
        actor_ref   => $in->{actor_ref},
        audit_id    => 'audit-1',
        occurred_at => '2026-12-01T00:00:00Z'
    };
    my $stream;
    my $stage = sub {
        my ( $role, $work, %opts ) = @_;
        $t->run(
            $role,
            \%opts,
            sub {
                my ($span) = @_;
                if ( ( $stub->{fail_stage} // '' ) eq $role ) {
                    my $category =
                        $role eq 'compile'   ? 'internal'
                      : $role eq 'transform' ? 'transformation'
                      : ( $stub->{outcome} // '' ) eq 'timeout' ? 'connection'
                      :                                           'query';
                    $span->fail(
                        outcome  => $stub->{outcome},
                        category => $category,
                        type     => ( $stub->{outcome} // '' ) eq 'timeout'
                        ? 'timeout'
                        : $category
                    );
                    die 'stub failure' if $stub->{failure_mode} eq 'exception';
                    return { error => 1 };
                }
                $work->($span);
            }
        );
    };
    my $read = sub {
        my ($id) = @_;
        $t->operation(
            { operation_kind => $s->{operation_kind}, operation_id => $id },
            sub {
                my ($op) = @_;
                $op->enrich( $stub->{attempted_attributes} // {} );
                $op->domain( $in->{domain}, $in->{fingerprint} )
                  unless ( $stub->{refusal_code} // '' ) eq 'unauthorized';
                if ( my $r = $stub->{refusal_code} ) {
                    $op->shape( $s->{shape} ) if $s->{action} eq 'mcp_call';
                    $op->fail(
                        outcome  => 'rejected',
                        category => 'validation',
                        type     => 'validation',
                        refusal  => $r
                    );
                    return { error => 1 };
                }
                $op->shape( $s->{shape} );
                if ( $s->{action} =~ /\Awrite_/ ) {
                    my $phase =
                      $s->{action} eq 'write_preview' ? 'preview' : 'execute';
                    my $result = $stub->{write_result};
                    $op->write_result( $phase, $result );
                    return $t->run(
                        $s->{action},
                        {},
                        sub {
                            my ($w) = @_;
                            $w->write_result( $phase, $result );
                            if (   $result eq 'committed'
                                || $result eq 'rolled_back' )
                            {
                                $t->run(
                                    execute => {
                                        db_system    => $stub->{db_system_name},
                                        db_operation => 'UPDATE'
                                    },
                                    sub { }
                                );
                            }
                            if (   $result eq 'rolled_back'
                                || $result eq 'rejected' )
                            {
                                my %f = (
                                    outcome => $result eq 'rejected'
                                    ? 'rejected'
                                    : 'error',
                                    category => $result eq 'rejected'
                                    ? 'validation'
                                    : 'query',
                                    type => $result eq 'rejected' ? 'validation'
                                    : 'query',
                                    refusal => 'write_conflict'
                                );
                                $w->fail(%f);
                                $op->fail(%f);
                            }
                            return { write_result => $result };
                        }
                    );
                }
                $op->validated( $in->{validated_intent}, $host )
                  unless $s->{action} eq 'stream';
                my $cached = 0;
                if ( my $cache = $stub->{cache_result} ) {
                    do {
                        my $lookup = $t->start('cache_lookup');
                        $lookup->cache($cache);
                        $lookup->finish( duration => 0 );
                    };
                    $cached = $cache eq 'hit';
                }
                unless ($cached) {
                    my $compiled =
                      $stage->( compile => sub { return { compiled => 1 } } );
                    if ( $compiled && $compiled->{error} ) {
                        $op->fail(
                            %{
                                $op->{child_failure} // {
                                    outcome  => 'error',
                                    category => 'internal',
                                    type     => 'internal'
                                }
                            }
                        );
                        return $compiled;
                    }
                }
                return 1 if $s->{action} eq 'validate';
                if ( $s->{action} eq 'stream' ) {
                    $stream = { op => $op };
                    return $stream;
                }
                unless ($cached) {
                    for my $attempt ( 1 .. ( $stub->{dispatch_attempts} // 1 ) )
                    {
                        my $r;
                        if ( $attempt == 1 && $stub->{first_attempt_error} ) {
                            $r = $t->run(
                                execute => {
                                    db_system => $stub->{db_system_name},
                                    attempt   => $attempt
                                },
                                sub {
                                    $_[0]->fail(
                                        outcome  => 'error',
                                        category =>
                                          $stub->{first_attempt_error},
                                        type => $stub->{first_attempt_error}
                                    );
                                    return { error => 1 };
                                }
                            );
                        }
                        else {
                            $r = $stage->(
                                execute => sub {
                                    my ($e) = @_;
                                    $e->query_text(
                                        bless(
                                            { text => $stub->{compiled_sql} },
                                            'Selecto::Telemetry::Corpus::Proof'
                                        )
                                    ) if $stub->{query_text_safe};
                                    return { data => $stub->{row_value} };
                                },
                                db_system => $stub->{db_system_name},
                                (
                                    $stub->{dispatch_attempts}
                                    ? ( attempt => $attempt )
                                    : ()
                                )
                            );
                        }
                        if (   $r->{error}
                            && $attempt == ( $stub->{dispatch_attempts} // 1 ) )
                        {
                            my $cat =
                              ( $stub->{outcome} // '' ) eq 'timeout'
                              ? 'connection'
                              : 'query';
                            $op->fail(
                                outcome  => $stub->{outcome} // 'error',
                                category => $cat,
                                type => ( $stub->{outcome} // '' ) eq 'timeout'
                                ? 'timeout'
                                : $cat
                            );
                            return $r;
                        }
                    }
                }
                my $result = $stage->(
                    transform => sub {
                        return {
                            rows  => $stub->{delivered_rows},
                            bytes => $stub->{encoded_bytes}
                        };
                    }
                );
                if ( $result->{error} ) {
                    $op->fail(
                        outcome  => 'error',
                        category => 'transformation',
                        type     => 'transformation'
                    );
                    return $result;
                }
                $op->delivered( $result->{rows}, $result->{bytes} );
                return $result;
            }
        );
    };
    my $invoke = sub {
        my $before  = _context();
        my $r       = eval { $read->( $stub->{operation_id} ) };
        my $failure = $@;
        push @{ $probe->{returns} },
          { result => $stream ? { handle => 1 } : $r, failure => $failure };
        push @{ $obs->{evidence}{context} },
          {
            path   => $failure ? 'error' : 'return',
            before => $before,
            after  => _context()
          };
        $probe->{restored} &&= JSON::PP->new->canonical->encode($before) eq
          JSON::PP->new->canonical->encode( _context() );
        if ( $stream && ( $stub->{stream_result} // '' ) ne 'unconsumed' ) {
            my $op   = $stream->{op};
            my $span = $t->start( stream => { parent => $op->context } );
            $span->publish;
            my $stream_before = _context();
            $span->activate(
                sub {
                    for my $rows ( @{ $stub->{chunk_rows} } ) {
                        $t->run(
                            execute => { db_system => $stub->{db_system_name} },
                            sub { }
                        );
                        $t->run( transform => {}, sub { } );
                        $span->delivered( $rows, $stub->{encoded_bytes} );
                        $probe->{stream_delivered} += $rows;
                    }
                }
            );
            unless ( $stub->{stream_result} eq 'abandoned' ) {
                $span->validated( $in->{validated_intent}, $host );
                my $end = $stub->{stream_result};
                $span->fail(
                    outcome  => 'error',
                    category => 'internal',
                    type     => 'internal'
                ) if $end eq 'error';
                $span->_writable if $span->{snapshot_guard};
                $span->{record}{attributes}{'selecto.outcome'} = 'cancelled'
                  if $end eq 'cancelled';
                $span->finish(
                    $end eq 'error' ? () : ( stream_result => $end ) );
            }
            my %paths = (
                completed => 'stream_complete',
                cancelled => 'stream_cancel',
                error     => 'stream_error',
                abandoned => 'stream_abandon'
            );
            push @{ $obs->{evidence}{context} },
              {
                path   => $paths{ $stub->{stream_result} },
                before => $stream_before,
                after  => _context()
              };
        }
        return $r;
    };
    my $mcp = sub {
        my $parent = Selecto::Telemetry->extract(
            {
                traceparent => $ctx->{mcp_traceparent},
                tracestate  => $ctx->{mcp_tracestate}
            }
        );
        $t->run(
            mcp_tool_call => {
                ( defined($parent) ? ( parent => $parent ) : () ),
                operation_id     => $stub->{operation_id},
                operation_kind   => $s->{operation_kind},
                tool             => $in->{tool_name} // 'run_query',
                protocol_version => '2025-11-25',
                transport        => exists( $ctx->{http_traceparent} )
                ? 'tcp'
                : 'pipe'
            },
            sub {
                my ($tool) = @_;
                if ( $stub->{jsonrpc_error_code} ) {
                    $tool->rpc_error( $stub->{jsonrpc_error_code} );
                    push @{ $probe->{returns} },
                      { jsonrpc_error => $stub->{jsonrpc_error_code} };
                }
                else {
                    $invoke->();
                    if ( $stub->{refusal_code} ) {
                        $tool->domain( $in->{domain}, $in->{fingerprint} )
                          ->shape( $s->{shape} );
                        $tool->fail(
                            outcome => 'rejected',
                            type    => 'tool_error',
                            refusal => $stub->{refusal_code}
                        );
                    }
                    else {
                        $tool->domain( $in->{domain}, $in->{fingerprint} )
                          ->shape( $s->{shape} );
                    }
                }
                $obs->{response_meta} = { 'com.selecto/traceId' =>
                      Selecto::Telemetry->current->{trace_id} };
                for my $carrier ( 'http_headers', 'mcp_params_meta' ) {
                    my $map = {};
                    Selecto::Telemetry->inject($map);
                    push @{ $obs->{propagation} },
                      { carrier => $carrier, %$map };
                }
            }
        );
    };
    my $body = sub {
        if ( $s->{action} eq 'concurrent_reads' )
        {   # explicit task-local carriers, with overlapping operation lifetimes
            my @ops = map {
                $t->start(
                    operation => {
                        operation_id   => $_,
                        operation_kind => $s->{operation_kind},
                        domain         => $in->{domain},
                        fingerprint    => $in->{fingerprint},
                        shape          => $s->{shape}
                    }
                )
            } @{ $stub->{operation_ids} };
            for my $role (qw(compile execute transform)) {
                for my $op (@ops) {
                    $op->publish if $role eq 'compile';
                    my $task_before = _context();
                    $op->activate(
                        sub {
                            $t->run( $role,
                                { db_system => $stub->{db_system_name} },
                                sub { } );
                        }
                    );
                    push @{ $obs->{evidence}{context} },
                      {
                        path   => 'task',
                        before => $task_before,
                        after  => _context()
                      };
                }
            }
            my $audit_number = 0;
            for my $op (@ops) {
                $op->validated( $in->{validated_intent},
                    { %$host, audit_id => 'audit-' . ++$audit_number } );
                $op->delivered( $stub->{delivered_rows},
                    $stub->{encoded_bytes} );
                $op->finish;
                push @{ $probe->{returns} },
                  {
                    rows  => $stub->{delivered_rows},
                    bytes => $stub->{encoded_bytes}
                  };
            }
        }
        elsif ( $s->{action} eq 'mcp_call' ) { $mcp->() }
        else                                 { $invoke->() }
    };
    my $ambient = Selecto::Telemetry->extract(
        { traceparent => $ctx->{ambient_traceparent} } );
    Selecto::Telemetry->with_context(
        $ambient,
        sub {
            $t->scope(
                {
                    surface        => $s->{surface},
                    operation_id   => $stub->{operation_id},
                    operation_kind => $s->{operation_kind}
                },
                sub {
                    if (
                        $s->{action} eq 'http_read'
                        || (   $s->{action} eq 'mcp_call'
                            && $ctx->{http_traceparent} )
                      )
                    {
                        my $parent = Selecto::Telemetry->extract(
                            {
                                traceparent =>
                                  $ctx->{duplicate_http_traceparent}
                                  // $ctx->{http_traceparent},
                                tracestate => $ctx->{http_tracestate}
                            }
                        );
                        $t->run(
                            http_server => {
                                parent => $parent,
                                method => 'POST',
                                scheme => 'https',
                                route  => $s->{action} eq 'mcp_call'
                                ? '/mcp'
                                : '/query'
                            },
                            sub {
                                my ($http) = @_;
                                $body->();
                                $http->domain( $in->{domain},
                                    $in->{fingerprint} )->shape( $s->{shape} );
                                $http->http_status(200);
                            }
                        );
                    }
                    else { $body->() }
                }
            );
        }
    );
    push @{ $obs->{evidence}{context} },
      { path => 'return', before => $initial, after => _context() };
    $probe->{restored} &&= JSON::PP->new->canonical->encode($initial) eq
      JSON::PP->new->canonical->encode( _context() );
    $probe->{stream_terminal} = $stub->{stream_result} if $stream;
    $obs->{spans}             = [
        sort { $a->{start_time_unix_seconds} <=> $b->{start_time_unix_seconds} }
          values %spans
    ];
    return $obs;
}

package Selecto::Telemetry::Corpus::Proof;
use parent 'Selecto::Telemetry::SQLProof';
1;
