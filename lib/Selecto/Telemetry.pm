package Selecto::Telemetry;
use Selecto::ReadScope ();
use 5.034;
use strict;
use warnings;
use Time::HiRes                    qw(time clock_gettime CLOCK_MONOTONIC);
use Digest::SHA                    qw(sha256_hex);
use JSON::PP                       ();
use Scalar::Util                   qw(blessed);
use Storable                       qw(dclone);
use Selecto::Telemetry::Record     ();
use Selecto::Telemetry::Projection ();
our ( $ACTIVE, $SCOPE );
my ( $RANDOM_BYTES, $RANDOM_PID, $RANDOM_THREAD ) = ( '', 0, 0 );
my $EMPTY = [];
Internals::SvREADONLY( @$EMPTY, 1 );
my %NAMES = (
    operation     => 'selecto.operation',
    compile       => 'selecto.compile',
    transform     => 'selecto.transform',
    stream        => 'selecto.stream',
    cache_lookup  => 'selecto.cache.lookup',
    write_preview => 'selecto.write.preview',
    write_execute => 'selecto.write.execute'
);
my %DURATION = (
    operation     => 'selecto.operation.duration',
    compile       => 'selecto.compile.duration',
    execute       => 'db.client.operation.duration',
    transform     => 'selecto.transform.duration',
    stream        => 'selecto.stream.duration',
    cache_lookup  => 'selecto.cache.lookup.duration',
    write_preview => 'selecto.write.preview.duration',
    write_execute => 'selecto.write.execute.duration',
    mcp_tool_call => 'mcp.server.operation.duration',
    http_server   => 'http.server.request.duration'
);
my %KIND =
  ( execute => 'CLIENT', http_server => 'SERVER', mcp_tool_call => 'SERVER' );
my %DIM = map { $_ => 1 }
  qw(selecto.surface selecto.operation.kind selecto.query.shape selecto.outcome selecto.error.category error.type selecto.refusal.code selecto.budget.exhausted selecto.cache.result selecto.stream.result selecto.write.phase selecto.write.result db.system.name db.operation.name http.request.method http.route http.response.status_code url.scheme mcp.method.name gen_ai.tool.name gen_ai.operation.name network.transport mcp.protocol.version);

sub new {
    my ( $class, %a ) = @_;
    bless { map { exists $a{$_} ? ( $_ => $a{$_} ) : () }
          qw(observer audit capture_query_text tenant_hash sampled) }, $class;
}

sub authorized_domain {
    my ( $class, $domain, $fingerprint ) = @_;
    my $span = $class->current_span;
    while ($span) {
        $span->domain( $domain, $fingerprint );
        $span = $span->{parent_owner};
    }
    my $http = ( $SCOPE // {} )->{http_server_span};
    $http->domain( $domain, $fingerprint ) if $http;
}

sub validated_shape {
    my ( $class, $shape ) = @_;
    my $span = $class->current_span;
    while ($span) { $span->shape($shape); $span = $span->{parent_owner} }
    my $http = ( $SCOPE // {} )->{http_server_span};
    $http->shape($shape) if $http;
}

sub write_terminal {
    my ( $class, $result ) = @_;
    my $span = $class->current_span;
    while ($span) {
        $span->write_result( 'execute', $result )
          if $span->{record}{role} eq 'write_execute'
          || ( $span->{record}{role} eq 'operation'
            && $span->{record}{attributes}{'selecto.operation.kind'} eq
            'write_execute' );
        $span = $span->{parent_owner};
    }
}
sub enabled { $_[0] && ( $_[0]{observer} || $_[0]{audit} ) }

sub current {
    $ACTIVE
      ? { map { exists $ACTIVE->{$_} ? ( $_ => $ACTIVE->{$_} ) : () }
          qw(trace_id span_id flags tracestate) }
      : undef;
}
sub current_span      { $ACTIVE && $ACTIVE->{owner} }
sub current_telemetry { $SCOPE  && $SCOPE->{telemetry} }

sub id {
    my ( $class, $bytes ) = @_;

    # Consume each secure byte once. Forks and ithreads discard inherited
    # entropy before generating an ID; no shared file offset or PRNG state.
    my $thread = $INC{'threads.pm'} ? threads->tid : 0;
    if (   $RANDOM_PID != $$
        || $RANDOM_THREAD != $thread
        || length($RANDOM_BYTES) < $bytes )
    {
        my $size = $bytes > 4096 ? $bytes : 4096;
        open my $f, '<:raw', '/dev/urandom' or die 'random source unavailable';
        read( $f, $RANDOM_BYTES, $size ) == $size
          or die 'random source unavailable';
        close $f;
        ( $RANDOM_PID, $RANDOM_THREAD ) = ( $$, $thread );
    }
    return unpack( 'H*', substr( $RANDOM_BYTES, 0, $bytes, '' ) );
}

sub extract {
    my ( $class, $carrier ) = @_;
    return undef unless ref($carrier) eq 'HASH';
    my $p = $carrier->{traceparent};
    return undef
      if !defined($p)
      || ref($p)
      || $p !~
      /\A([0-9a-f]{2})-([0-9a-f]{32})-([0-9a-f]{16})-([0-9a-f]{2})(.*)\z/;
    my ( $v, $t, $s, $f, $tail ) = ( $1, $2, $3, $4, $5 );
    return undef if $v eq 'ff' || $t eq '0' x 32 || $s eq '0' x 16;
    return undef
      if $v eq '00'
      ? length($p) != 55
      : ( length($tail) && $tail !~ /\A-[\x21-\x7e]+\z/ );
    my $c = {
        trace_id => $t,
        span_id  => $s,
        flags    => sprintf( '%02x', hex($f) & 1 )
    };
    my $state = $carrier->{tracestate};

    if ( defined($state) && !ref($state) && length($state) <= 512 ) {
        my @m = split /,/, $state, -1;
        my %seen;
        my $ok = @m <= 32;
        for (@m) {
            s/\A[ \t]+|[ \t]+\z//g;
            my ( $k, $val ) = split /=/, $_, 2;
            $ok = 0
              unless defined($val)
              && defined($k)
              && ( $k =~ /\A[a-z][a-z0-9_*\/-]{0,255}\z/
                || $k =~
                /\A[a-z0-9][a-z0-9_*\/-]{0,240}\@[a-z][a-z0-9_*\/-]{0,13}\z/ )
              && !$seen{$k}++
              && length($val) >= 1
              && length($val) <= 256
              && $val =~
              /\A[\x20-\x2b\x2d-\x3c\x3e-\x7e]*[\x21-\x2b\x2d-\x3c\x3e-\x7e]\z/;
        }
        $c->{tracestate} = join( ',', @m ) if $ok;
    }
    return $c;
}

sub inject {
    my ( $class, $carrier ) = @_;
    return $carrier unless $ACTIVE;
    $carrier->{traceparent} =
      join( '-', '00', @{$ACTIVE}{qw(trace_id span_id flags)} );
    if ( defined $ACTIVE->{tracestate} ) {
        $carrier->{tracestate} = $ACTIVE->{tracestate};
    }
    else { delete $carrier->{tracestate}; }
    delete $carrier->{baggage};
    return $carrier;
}

sub inject_mcp {
    my ( $class, $params ) = @_;
    $params->{_meta} //= {};
    return $class->inject( $params->{_meta} );
}

sub with_context {
    my ( $class, $context, $work ) = @_;
    local $ACTIVE = $context ? {%$context} : undef;
    return $work->();
}

sub scope {
    my ( $self, $options, $work ) = @_;
    local $SCOPE = { %{ $SCOPE // {} }, %$options, telemetry => $self };
    return $work->();
}

sub bind {
    my ( $class, $work ) = @_;
    my $ctx   = $class->current;
    my $scope = $SCOPE ? {%$SCOPE} : undef;
    return sub {
        local $ACTIVE = $ctx ? {%$ctx} : undef;
        local $SCOPE  = $scope;
        $work->(@_);
    }
}

sub _immutable {
    my ($v) = @_;
    if ( ref($v) eq 'HASH' ) {

        # Fresh detached hashes have no restricted-hash placeholders. Freeze
        # slots and keys in one pass, recursing only into actual containers.
        for ( values %$v ) {
            _immutable($_) if ref($_);
            Internals::SvREADONLY( $_, 1 );
        }
        Internals::SvREADONLY( %$v, 1 );
    }
    elsif ( ref($v) eq 'ARRAY' ) {
        for (@$v) {
            _immutable($_) if ref($_);
            Internals::SvREADONLY( $_, 1 );
        }
        Internals::SvREADONLY( @$v, 1 );
    }
    elsif ( blessed($v) && JSON::PP::is_bool($v) ) {
        Internals::SvREADONLY( $$v, 1 );
    }
    return $v;
}

sub _deliver {
    my ( $self, $record, $phase, $owned ) = @_;
    return unless ref( $self->{observer} ) eq 'CODE';
    local $@;
    local $!;
    eval {
        Selecto::ReadScope::host(
            $self->{observer},
            Selecto::Telemetry::Record->_snapshot( $record, $owned ),
            $phase // $record->{record_type}
        );
        1;
    };
}

sub metric {
    my ( $self, $name, $value, $attrs ) = @_;
    return unless $self->{observer};
    my ( $instrument, $unit ) =
        exists( $DURATION{$name} ) ? ( 'Histogram', 's' )
      : $name =~ /duration$/       ? ( 'Histogram', 's' )
      : (
          'Counter', $name eq 'selecto.rows' ? '{row}'
        : $name eq 'selecto.bytes'           ? 'By'
        : $name eq 'selecto.refusals'        ? '{refusal}'
        : $name eq 'selecto.rate_limit.hits' ? '{hit}'
        :                                      '{write}'
      );
    $self->_deliver(
        {
            record_type => 'metric',
            name        => $name,
            instrument  => $instrument,
            unit        => $unit,
            value       => $value,
            attributes  => {
                map {
                    $DIM{$_}
                      ? (
                        $_ => ref( $attrs->{$_} )
                        ? dclone( $attrs->{$_} )
                        : $attrs->{$_}
                      )
                      : ()
                } keys %$attrs
            }
        },
        undef,
        1    # Fresh metric and allowlisted map: transfer ownership.
    );
}

sub start {
    my ( $self, $role, @args ) = @_;
    my $o = @args == 1 && ref( $args[0] ) eq 'HASH' ? $args[0] : {@args};
    die 'invalid telemetry role' unless exists $DURATION{$role};
    my $parent = exists( $o->{parent} ) ? $o->{parent} : $ACTIVE;
    my $scope  = $SCOPE // {};

    # Format one secure byte batch per span, including any root-only IDs.
    # Child spans consume only their own span ID; host operation IDs stay lazy.
    my $needs_operation_id = !( $parent && $parent->{owner} )
      && !defined( $o->{operation_id} // $scope->{operation_id} );
    my $ids = __PACKAGE__->id(
        8 + ( $parent ? 0 : 16 ) + ( $needs_operation_id ? 16 : 0 ) );
    my $span_id  = substr( $ids, 0, 16, '' );
    my $trace_id = $parent ? $parent->{trace_id} : substr( $ids, 0, 32, '' );
    my $attrs;
    if ( $parent && $parent->{owner} ) {
        $attrs = { %{ $parent->{owner}{record}{attributes} } };
        delete @{$attrs}{
            qw(selecto.outcome selecto.rows selecto.bytes error.type selecto.error.category selecto.refusal.code selecto.write.phase selecto.write.result)
        };
    }
    else {
        $attrs = {
            'selecto.schema.version' => 1,
            'selecto.surface'        => $scope->{surface} // 'library',
            'selecto.operation.kind' => $o->{operation_kind}
              // $scope->{operation_kind} // 'execute',
            'selecto.operation.id' => $o->{operation_id}
              // $scope->{operation_id} // $ids
        };
    }
    $attrs->{'selecto.operation.kind'} = $o->{operation_kind}
      if $o->{operation_kind};
    $attrs->{'selecto.operation.id'} = $o->{operation_id} if $o->{operation_id};
    $attrs->{'selecto.surface'}      = $o->{surface}      if $o->{surface};
    my $tenant = $self->{tenant_hash};
    $attrs->{'selecto.tenant.hash'} = $tenant
      if defined($tenant)
      && $tenant =~ /\Ahmac-sha256:[A-Za-z0-9_-]{1,32}:[a-f0-9]{64}\z/;
    my $flags =
        $parent
      ? $parent->{flags}
      : ( !exists( $self->{sampled} ) || $self->{sampled} ? '01' : '00' );
    my $record = {
        record_type             => 'span',
        role                    => $role,
        name                    => $NAMES{$role} // '',
        kind                    => $KIND{$role}  // 'INTERNAL',
        trace_id                => $trace_id,
        span_id                 => $span_id,
        parent_span_id          => $parent ? $parent->{span_id} : undef,
        state                   => 'open',
        status                  => 'UNSET',
        start_time_unix_seconds => time,
        attributes              => $attrs,
        events                  => $EMPTY,
        links                   => $EMPTY
    };
    my $span = bless {
        telemetry    => $self,
        parent_owner => $parent ? $parent->{owner} : undef,
        record       => $record,
        monotonic    => clock_gettime(CLOCK_MONOTONIC),
        flags        => $flags,
        scope        => $scope,
        (
            $parent && defined( $parent->{tracestate} )
            ? ( tracestate => $parent->{tracestate} )
            : ()
        )
      },
      'Selecto::Telemetry::Span';
    $span->domain( $o->{domain}, $o->{fingerprint} ) if defined $o->{domain};
    $span->shape( $o->{shape} )                      if defined $o->{shape};

    if ( $role eq 'execute' ) {
        $span->database( $o->{db_system} // 'other_sql',
            $o->{db_operation} // 'SELECT' );
        $attrs->{'selecto.attempt'} = $o->{attempt} if $o->{attempt};
    }
    if ( $role eq 'mcp_tool_call' ) {
        my $tool = $o->{tool} // '_OTHER';
        $record->{name} = "tools/call $tool";
        @{$attrs}{
            qw(mcp.method.name gen_ai.operation.name gen_ai.tool.name network.transport)
          } =
          ( 'tools/call', 'execute_tool', $tool, $o->{transport} // 'pipe' );
        $attrs->{'mcp.protocol.version'} = $o->{protocol_version}
          if $o->{protocol_version};
        if (
               $parent
            && $ACTIVE
            && (   $parent->{trace_id} ne $ACTIVE->{trace_id}
                || $parent->{span_id} ne $ACTIVE->{span_id} )
          )
        {
            $record->{links} = [

                { map { $_ => $ACTIVE->{$_} } qw(trace_id span_id) }
            ];
        }
    }
    if ( $role eq 'http_server' ) {
        my $method = $o->{method} // '_OTHER';
        $method = '_OTHER'
          unless $method =~
          /\A(?:CONNECT|DELETE|GET|HEAD|OPTIONS|PATCH|POST|PUT|TRACE)\z/;
        $attrs->{'http.request.method'} = $method;
        $attrs->{'url.scheme'} =
          ( $o->{scheme} // 'http' ) eq 'https' ? 'https' : 'http';
        $attrs->{'http.route'} = $o->{route} if defined $o->{route};
        $record->{name} =
          $method . ( defined( $o->{route} ) ? " $o->{route}" : '' );
    }
    return $span;
}

sub run {
    my ( $self, $role, $options, $work ) = @_;
    my $s = $self->start( $role, $options );
    return $s->run($work);
}

sub operation {
    my ( $self, $o, $work ) = @_;
    return $self->run( operation => $o, $work );
}

sub error_attributes {
    my ( $class, $error, $role ) = @_;
    my $code =
      blessed($error) && $error->can('code') ? eval { $error->code } : '';
    $code //= '';
    return {
        outcome  => 'timeout',
        category => 'connection',
        type     => 'timeout',
        ( $code eq 'query_budget_exceeded' ? ( budget_exhausted => 1 ) : () )
      }
      if $code =~ /\A(?:query_timeout|timeout|query_budget_exceeded)\z/;
    my %ref = (
        unknown_field               => 'invalid_field',
        invalid_query               => 'invalid_intent',
        invalid_api_query           => 'invalid_intent',
        invalid_mutation            => 'invalid_intent',
        invalid_write               => 'invalid_intent',
        invalid_action_plan         => 'invalid_intent',
        mutation_conflict           => 'write_conflict',
        idempotency_conflict        => 'write_conflict',
        stale_preview               => 'write_conflict',
        result_limit_exceeded       => 'budget_exhausted',
        response_too_large          => 'budget_exhausted',
        api_result_limit_exceeded   => 'budget_exhausted',
        mutation_disabled           => 'write_not_allowed',
        write_policy_missing        => 'write_not_allowed',
        write_capability_missing    => 'write_not_allowed',
        invalid_intent              => 'invalid_intent',
        unauthorized                => 'unauthorized',
        invalid_db_context          => 'invalid_intent',
        db_context_required         => 'unauthorized',
        db_context_refused          => 'unauthorized',
        db_context_role_refused     => 'unauthorized',
        db_context_mismatch         => 'unauthorized',
        db_context_tenant_mismatch  => 'unauthorized',
        action_capability_denied    => 'unauthorized',
        forbidden                   => 'unauthorized',
        invalid_tool_arguments      => 'invalid_intent',
        invalid_field               => 'invalid_field',
        rate_limited                => 'rate_limited',
        budget_exhausted            => 'budget_exhausted',
        fingerprint_mismatch        => 'fingerprint_mismatch',
        cardinality_mismatch        => 'write_conflict',
        write_conflict              => 'write_conflict',
        write_operation_not_enabled => 'write_not_allowed'
    );
    return {
        outcome  => 'rejected',
        category => 'validation',
        type     => 'validation',
        refusal  => $ref{$code}
      }
      if $ref{$code};
    return {
        outcome => 'error',
        category => $role eq 'execute' ? 'query'
        : $role eq 'transform' ? 'transformation'
        : 'internal',
        type => blessed($error) && !$error->isa('Selecto::Error') ? '_OTHER'
        : $role eq 'execute'   ? 'query'
        : $role eq 'transform' ? 'transformation'
        :                        'internal'
    };
}
1;

package Selecto::Telemetry::Span;
use strict;
use warnings;

# Copy only if an observer still holds a snapshot of this version.
sub _writable {
    my ($s) = @_;
    if ( $s->{snapshot_guard} ) {
        $s->{record} = Storable::dclone( $s->{record} );
        delete $s->{snapshot_guard};
    }
}

sub context {
    my ($s) = @_;
    return {
        trace_id => $s->{record}{trace_id},
        span_id  => $s->{record}{span_id},
        flags    => $s->{flags},
        owner    => $s,
        (
            exists( $s->{tracestate} ) ? ( tracestate => $s->{tracestate} ) : ()
        )
    };
}

sub _scope {
    my ($s)   = @_;
    my $scope = $s->{scope};
    my $a     = $s->{record}{attributes};
    return $scope
      if $scope->{telemetry}
      && $scope->{telemetry} == $s->{telemetry}
      && ( $scope->{operation_id}   // '' ) eq $a->{'selecto.operation.id'}
      && ( $scope->{operation_kind} // '' ) eq $a->{'selecto.operation.kind'}
      && ( $scope->{surface}        // '' ) eq $a->{'selecto.surface'};
    return {
        %$scope,
        telemetry      => $s->{telemetry},
        operation_id   => $a->{'selecto.operation.id'},
        operation_kind => $a->{'selecto.operation.kind'},
        surface        => $a->{'selecto.surface'}
    };
}

sub activate {
    my ( $s, $work ) = @_;
    local $Selecto::Telemetry::ACTIVE = $s->context;
    local $Selecto::Telemetry::SCOPE  = $s->_scope;
    return $work->($s);
}

sub publish {
    my ( $s, $phase ) = @_;
    $s->{telemetry}->_deliver(
        $s->{record},
        $phase // (
            $s->{record}{state} eq 'open' ? 'start' : $s->{termination}
              // 'stop'
        ),
        $s
    ) if hex( $s->{flags} ) & 1;
    return $s;
}

sub run {
    my ( $s, $work ) = @_;
    $s->publish;
    my ( $result, $ok, $error );
    {
        local $Selecto::Telemetry::ACTIVE = $s->context;
        local $Selecto::Telemetry::SCOPE  = $s->_scope;
        $ok    = eval { $result = $work->($s); 1 };
        $error = $@;
    }
    if ( !$ok ) {
        my $failure = $s->{child_failure}
          // Selecto::Telemetry->error_attributes( $error, $s->{record}{role} );
        $s->fail(%$failure);
        $s->{termination} = 'exception';
        $s->finish;
        $Selecto::Telemetry::ACTIVE->{owner}{child_failure} = $failure
          if $Selecto::Telemetry::ACTIVE
          && $Selecto::Telemetry::ACTIVE->{owner};
        die $error;
    }
    $s->finish;
    return $result;
}

sub domain {
    my ( $s, $domain, $fp ) = @_;
    $s->_writable if $s->{snapshot_guard};
    return $s
      unless defined($domain)
      && !ref($domain)
      && length($domain)
      && length($domain) <= 128
      && defined($fp)
      && $fp =~ /\A(?:sha256:)?[0-9a-f]{64}\z/;
    $fp = "sha256:$fp" if $fp =~ /\A[0-9a-f]{64}\z/;
    @{ $s->{record}{attributes} }{qw(selecto.domain selecto.domain.fingerprint)}
      = ( $domain, $fp );
    return $s;
}

sub shape {
    my ( $s, $shape ) = @_;
    $s->_writable if $s->{snapshot_guard};
    $s->{record}{attributes}{'selecto.query.shape'} = $shape
      if defined($shape)
      && $shape =~
/\A(?:detail|aggregate|grouping_sets|pivot|window|set_operation|nested|other)\z/;
    return $s;
}

sub database {
    my ( $s, $system, $op ) = @_;
    $s->_writable if $s->{snapshot_guard};
    $system = 'other_sql'
      unless $system =~
/\A(?:postgresql|sqlite|mysql|mariadb|duckdb|microsoft.sql_server|other_sql)\z/;
    $op = 'OTHER'
      unless $op =~
      /\A(?:SELECT|INSERT|UPDATE|DELETE|BEGIN|COMMIT|ROLLBACK|OTHER)\z/;
    @{ $s->{record}{attributes} }
      {qw(db.system.name db.operation.name db.query.summary)} =
      ( $system, $op, $op );
    $s->{record}{name} = $op;
    return $s;
}

# No arbitrary enrichment is admitted, including caller data disguised as a safe key.
sub enrich { return $_[0] }

sub query_text {
    my ( $s, $proof ) = @_;
    $s->_writable if $s->{snapshot_guard};
    return $s
      unless $s->{telemetry}{capture_query_text}
      && Scalar::Util::blessed($proof)
      && $proof->isa('Selecto::Telemetry::SQLProof');
    $s->{record}{attributes}{'db.query.text'} = $proof->text
      if $s->{record}{role} eq 'execute'
      && $s->{record}{attributes}{'selecto.operation.kind'} !~ /\Awrite_/;
    return $s;
}

sub fail {
    my ( $s, %f ) = @_;
    $s->_writable if $s->{snapshot_guard};
    my $a   = $s->{record}{attributes};
    my $out = $f{outcome} // 'error';
    $out = 'error' unless $out =~ /\A(?:error|timeout|rejected|cancelled)\z/;
    $a->{'selecto.outcome'} = $out;
    my $type = $f{type} // $f{category} // '_OTHER';
    $type = '_OTHER'
      unless $type =~
/\A(?:validation|connection|query|transformation|configuration|unknown|internal|timeout|cancelled|tool_error|_OTHER|-?[0-9]{3,6})\z/;
    $a->{'error.type'}               = $type;
    $s->{record}{status}             = 'ERROR';
    $a->{'selecto.budget.exhausted'} = JSON::PP::true if $f{budget_exhausted};
    $a->{'selecto.error.category'}   = $f{category}
      if ( $f{category} // '' ) =~
/\A(?:validation|connection|query|transformation|configuration|unknown|internal)\z/;

    if ( $out eq 'rejected' ) {
        my $r = $f{refusal} // 'other';
        $r = 'other'
          unless $r =~
/\A(?:invalid_intent|invalid_field|unauthorized|fingerprint_mismatch|budget_exhausted|rate_limited|write_conflict|write_not_allowed|other)\z/;
        $a->{'selecto.refusal.code'}     = $r;
        $a->{'selecto.budget.exhausted'} = JSON::PP::true
          if $r eq 'budget_exhausted';
    }
    $s->{failure} = \%f;
    return $s;
}

sub delivered {
    my ( $s, $rows, $bytes ) = @_;
    $s->_writable if $s->{snapshot_guard};
    my $a = $s->{record}{attributes};
    for my $pair ( [ 'selecto.rows', $rows ], [ 'selecto.bytes', $bytes ] ) {
        my ( $k, $v ) = @$pair;
        next unless defined($v) && !ref($v) && $v =~ /\A[0-9]+\z/;
        $a->{$k} = ( $a->{$k} // 0 ) + $v;
        $s->{telemetry}->metric( $k, 0 + $v, $a );
    }
    return $s;
}

sub cache {
    my ( $s, $result ) = @_;
    $s->_writable if $s->{snapshot_guard};
    return $s unless $result eq 'hit' || $result eq 'miss';
    $s->{record}{attributes}{'selecto.cache.result'} = $result;
    $s->{record}{events} = [] if $s->{record}{events} == $EMPTY;
    push @{ $s->{record}{events} },
      {
        name         => 'selecto.telemetry.cache.lookup',
        attributes   => { 'selecto.cache.result' => $result },
        measurements => { count                  => 1 }
      };
    return $s;
}

sub write_result {
    my ( $s, $phase, $result ) = @_;
    $s->_writable if $s->{snapshot_guard};
    return $s
      unless ( $phase eq 'preview'
        && $result =~ /\A(?:previewed|rejected|error)\z/ )
      || ( $phase eq 'execute'
        && $result =~ /\A(?:committed|rolled_back|rejected|error|replayed)\z/ );
    @{ $s->{record}{attributes} }{qw(selecto.write.phase selecto.write.result)}
      = ( $phase, $result );
    return $s;
}

sub http_status {
    my ( $s, $status ) = @_;
    $s->_writable if $s->{snapshot_guard};
    return $s unless defined($status) && $status =~ /\A[1-5][0-9]{2}\z/;
    $s->{record}{attributes}{'http.response.status_code'} = 0 + $status;
    $s->fail( type => "$status", outcome => 'error' ) if $status >= 500;
    return $s;
}

sub rpc_error {
    my ( $s, $code ) = @_;
    $s->_writable if $s->{snapshot_guard};
    return $s unless defined($code) && $code =~ /\A-[0-9]{4,6}\z/;
    $s->{record}{attributes}{'rpc.status_code'} = "$code";
    return $s->fail( outcome => 'error', type => "$code" );
}

sub validated {
    my ( $s, $intent, $host ) = @_;
    if ( ref($host) eq 'CODE' ) {
        local $@;
        $host = eval { Selecto::ReadScope::host($host) }
    }
    $s->{audit_intent} = $intent;
    $s->{audit_host}   = $host;
    return $s;
}

sub audit {
    my ($s) = @_;
    local $@;
    eval { $s->_audit_attempt; 1 };
    return;
}

sub db_context_role {
    my ( $s, $role ) = @_;
    $s->_writable;
    $s->{record}{attributes}{'selecto.db_context.role'} = $role;
    return $s;
}

sub _audit_attempt {
    my ($s) = @_;
    my $sink = $s->{telemetry}{audit};
    return unless $sink && $s->{audit_intent} && $s->{audit_host};
    my $a = $s->{record}{attributes};
    my $h = $s->{audit_host};
    return
         unless $a->{'selecto.domain'}
      && $h->{actor_ref}
      && $h->{audit_id}
      && $h->{occurred_at};
    my $r = {
        schema => 'selecto.read_audit.v1',
        map { $_ => $h->{$_} } qw(actor_ref audit_id occurred_at)
    };
    @{$r}{qw(domain domain_fingerprint surface operation_id outcome)} =
      @{$a}{
        qw(selecto.domain selecto.domain.fingerprint selecto.surface selecto.operation.id selecto.outcome)
      };
    $r->{db_context_role} = $a->{'selecto.db_context.role'}
      if exists $a->{'selecto.db_context.role'};
    $r->{trace_id} = $s->{record}{trace_id};
    $r->{validated_intent} =
      Selecto::Telemetry::Projection->sanitize( $s->{audit_intent} );

    for (qw(rows bytes)) {
        $r->{$_} = $a->{"selecto.$_"} if exists $a->{"selecto.$_"};
    }
    local $@;
    eval {
        Selecto::ReadScope::host( $sink,
            Selecto::Telemetry::_immutable( Storable::dclone($r) ) );
        1;
    }
}

sub finish {
    my ( $s, @options ) = @_;
    return $s     if $s->{record}{state} eq 'ended';
    $s->_writable if $s->{snapshot_guard};
    my $o = @options ? {@options} : undef;
    my $r = $s->{record};
    my $a = $r->{attributes};
    $a->{'selecto.outcome'} //= 'ok';
    $a->{'selecto.stream.result'} = $o->{stream_result}
      if $o && ( $o->{stream_result} // '' ) =~ /\A(?:completed|cancelled)\z/;
    $r->{duration_seconds} =
        $o && exists( $o->{duration} )
      ? $o->{duration}
      : Time::HiRes::clock_gettime( Time::HiRes::CLOCK_MONOTONIC() ) -
      $s->{monotonic};
    $r->{state} = 'ended';
    $s->publish;
    $s->{telemetry}
      ->metric( $DURATION{ $r->{role} }, $r->{duration_seconds}, $a );

    if ( $r->{role} eq 'operation' && $a->{'selecto.outcome'} eq 'rejected' ) {
        $s->{telemetry}->metric( 'selecto.refusals',        1, $a );
        $s->{telemetry}->metric( 'selecto.rate_limit.hits', 1, $a )
          if ( $a->{'selecto.refusal.code'} // '' ) eq 'rate_limited';
    }
    if ( $r->{role} =~ /\Awrite_(?:preview|execute)\z/
        && exists( $a->{'selecto.write.result'} ) )
    {
        $s->{telemetry}->metric( 'selecto.write.lifecycle', 1, $a );
    }
    $s->audit
      if $s->{telemetry}{audit}
      && (
        (
               $r->{role} eq 'operation'
            && $a->{'selecto.operation.kind'} ne 'stream_open'
        )
        || $r->{role} eq 'stream'
      );
    return $s;
}
1;
