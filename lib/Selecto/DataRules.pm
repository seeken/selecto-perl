package Selecto::DataRules;
use 5.034;
use strict;
use Selecto::Validation::Collector ();
use warnings;
no overloading;
use B                        ();
use JSON::PP                 ();
use Cpanel::JSON::XS         ();
use Math::BigRat             ();
use Selecto::ExactMath       ();
use Digest::SHA              qw(sha256_hex);
use Selecto::Error           ();
use Selecto::OperationBudget ();
use Selecto::Pattern         ();
use Selecto::RuleTest        ();
use Selecto::Limits          ();
use Selecto::XS              ();
use Unicode::Normalize       ();
use bytes                    ();
use Hash::Util::FieldHash    qw(fieldhash);
use Scalar::Util             qw(blessed refaddr reftype);
our $SCHEMA = 'selecto.data_rules.v1';
my $_XS_AVAILABLE   = Selecto::XS->available;
my $_ORIG_NORMALIZE = \&_normalize;
my %BOOLEAN         = map { $_ => 1 }
  qw(JSON::PP::Boolean JSON::XS::Boolean Types::Serialiser::Boolean);

# Storable may turn an NV-only 1.0 into an IV, or an exact unsigned IV into
# text. Admit and copy the plain tree together, inspecting each delivered
# scalar before any byte/string observation. The explicit stack bounds depth,
# repeated aliases and allocation; active-path references distinguish cycles
# from repeated, independently copied values.
sub _copy_plain {
    my ( $value, $limits, $code, $label, $same_tree ) = @_;
    Selecto::Error->throw( 'invalid_limits',
        'operation budget requires Selecto::Limits' )
      unless blessed($limits) && $limits->isa('Selecto::Limits');

    if (   $_XS_AVAILABLE
        && defined($value)
        && ref($limits) eq 'Selecto::Limits' )
    {
        my $xs_copy = Selecto::XS::copy_plain_fast(
            $value,
            $limits->{max_expression_nodes},
            $limits->{max_expression_depth},
            $limits->{max_state_bytes},
        );
        return $xs_copy if defined $xs_copy;
    }

    # This walk owns fresh counters. Read each trusted maximum once and call
    # the same throwing path only on a breach, rather than dispatching several
    # budget methods for every scalar/key in every subject and policy copy.
    my ( $nodes, $bytes ) = ( 1, 0 );
    my $nodes_max = $limits->get('max_expression_nodes');
    my $bytes_max = $limits->get('max_state_bytes');
    my $depth_max = $limits->get('max_expression_depth');
    $limits->check_count( 'max_expression_nodes', $nodes, $code,
        "$label nodes" )
      if $nodes > $nodes_max;
    my ( $copy, %active );
    my @stack = ( [ \$value, \$copy, 0 ] );

    while (@stack) {
        my ( $source, $target, $depth, $leave ) = @{ pop @stack };
        if ($leave) { delete $active{$leave}; next }
        $limits->check_count( 'max_expression_depth', $depth, $code,
            "$label depth" )
          if $depth > $depth_max;
        my $node = $$source;
        my $type = reftype($node);
        unless ( defined $type ) {
            my $boolean = defined($node) && JSON::PP::is_bool($node);
            my $flags = defined($node) ? B::svref_2object( \$node )->FLAGS : 0;
            $bytes += defined($node) ? do { use bytes; length($node) } : 0;
            $limits->check_count( 'max_state_bytes', $bytes, $code,
                "$label bytes" )
              if $bytes > $bytes_max;
            if    ( !defined $node ) { $$target = undef }
            elsif ($boolean) {
                my $bit = $node ? 1 : 0;
                $$target = bless \$bit, 'JSON::PP::Boolean';

                # A core false Boolean can stringify to zero bytes; the
                # normalized blessed Boolean counts as one. Its caller must
                # retain normalized-tree admission in that case.
                $$same_tree = 0 if $same_tree;
            }
            elsif ( $flags & B::SVf_POK() ) { $$target = substr( $node, 0 ) }
            elsif ( $flags & B::SVf_IOK() ) { $$target = 0 + $node }
            else {
                # Byte accounting may populate a numeric scalar's private
                # string cache. Produce a fresh NV in this build's exact
                # format so downstream literal admission still sees NV-only.
                $$target = unpack( 'F', pack( 'F', $node ) );
            }
            next;
        }
        my $class = blessed($node) // '';
        if ( $BOOLEAN{$class} && $type eq 'SCALAR' ) {
            _fail( $code, "$label contains an invalid Boolean" )
              if !defined($$node)
              || defined( reftype($$node) )
              || do { use bytes; length($$node) }
              != 1 || "$$node" !~ /\A[01]\z/;
            my $bit = $$node ? 1 : 0;
            ++$bytes;
            $limits->check_count( 'max_state_bytes', $bytes, $code,
                "$label bytes" )
              if $bytes > $bytes_max;
            $$target = bless \$bit, 'JSON::PP::Boolean';
            next;
        }
        _fail( $code, "$label contains an unsupported reference" )
          if length($class) || ( $type ne 'ARRAY' && $type ne 'HASH' );
        my $address = refaddr($node);
        _fail( $code, "$label contains a cycle" ) if $active{$address};
        $active{$address} = 1;
        my $count = $type eq 'HASH' ? scalar( keys %$node ) : scalar(@$node);
        $nodes += $count;
        $limits->check_count( 'max_expression_nodes', $nodes, $code,
            "$label nodes" )
          if $nodes > $nodes_max;
        push @stack, [ undef, undef, undef, $address ];

        if ( $type eq 'HASH' ) {
            my $result = {};
            $$target = $result;
            for my $key ( keys %$node ) {
                $bytes += do { use bytes; length($key) };
                $limits->check_count( 'max_state_bytes', $bytes, $code,
                    "$label bytes" )
                  if $bytes > $bytes_max;
                push @stack, [ \$node->{$key}, \$result->{$key}, $depth + 1 ];
            }
        }
        else {
            my $result = [];
            $$target = $result;
            for my $index ( reverse 0 .. $#$node ) {
                push @stack,
                  [ \$node->[$index], \$result->[$index], $depth + 1 ];
            }
        }
    }
    return $copy;
}

# Only the native engine opens this scope. It is not a request option or
# command metadata; nested previews, graph nodes and stages share the counter.
my $PROOF_WORK;
my ( $PROOF_ID, $PROOF_ACCEPTED, $PROOF_LIMIT );
fieldhash my %MEASURED_WORK;
fieldhash my %BUCKETS;

sub _with_proof_budget {
    my ( $class, $work, %options ) = @_;
    if ($PROOF_WORK) {
        $PROOF_LIMIT = $options{limits}->get('max_rule_work')
          if $options{limits}
          && $options{limits}->get('max_rule_work') < $PROOF_LIMIT;
        $class->_charge_accepted_work( $options{accepted_work} );
        return $work->();
    }
    my $units = 0;
    $PROOF_WORK = \$units;
    $PROOF_ID   = bless \( my $identity = undef ),
      'Selecto::DataRules::_ProofIdentity';
    fieldhash my %accepted;
    $PROOF_ACCEPTED = \%accepted;
    $PROOF_LIMIT =
      ( $options{limits} // Selecto::Limits->new )->get('max_rule_work');
    my $scope = bless {
        restore => sub {
            ( $PROOF_WORK, $PROOF_ID, $PROOF_ACCEPTED, $PROOF_LIMIT ) =
              ( undef, undef, undef, undef );
        }
      },
      'Selecto::DataRules::_BudgetScope';
    $class->_charge_accepted_work( $options{accepted_work} );
    return $work->();
}

# Internal first-party evaluators join the same protected counter. The
# reference is never accepted from request options or declaration metadata.
# Field-validator admission asks for the context once per metadata node, with
# the same limits record inside the same proof. Limits records are immutable,
# so the tightened record is kept for exactly the last (limits record, proof,
# proof limit) it was built for; the memo holds those objects, so a freed
# address is never mistaken for a new one.
my @RULE_WORK_LIMITS;

sub _rule_work_context {
    my ( $class, $limits ) = @_;
    _fail( 'required_data_rule_pending',
        'rule work requires a protected scope' )
      unless $PROOF_WORK;
    $limits //= Selecto::Limits->new;
    return ( $PROOF_WORK, $RULE_WORK_LIMITS[3] )
      if @RULE_WORK_LIMITS
      && ref($limits) eq 'Selecto::Limits'
      && refaddr( $RULE_WORK_LIMITS[0] ) == refaddr($limits)
      && refaddr( $RULE_WORK_LIMITS[1] ) == refaddr($PROOF_ID)
      && $RULE_WORK_LIMITS[2] == $PROOF_LIMIT;
    my $tightened = $limits->tightened( max_rule_work => $PROOF_LIMIT );
    @RULE_WORK_LIMITS = ( $limits, $PROOF_ID, $PROOF_LIMIT, $tightened )
      if ref($limits) eq 'Selecto::Limits';
    return ( $PROOF_WORK, $tightened );
}

sub _charge_accepted_work {
    my ( $class, $tickets ) = @_;
    $tickets = []         unless defined $tickets;
    $tickets = [$tickets] unless ref($tickets) eq 'ARRAY';
    for my $ticket (@$tickets) {
        next unless defined $ticket;
        my $record = ref($ticket) ? $MEASURED_WORK{$ticket} : undef;
        Selecto::Error->throw( 'required_data_rule_pending',
            'accepted planning work requires private evidence' )
          unless $record;
        next if $PROOF_ACCEPTED->{$ticket};

        # A plan created inside this proof has already spent its measured work.
        $$PROOF_WORK += $record->{units}
          unless refaddr( $record->{scope} ) == refaddr($PROOF_ID);
        $PROOF_ACCEPTED->{$ticket} = 1;
    }
    Selecto::Error->throw( 'evaluation_limit',
        'accepted planning work exceeds the protected proof budget' )
      if $$PROOF_WORK > $PROOF_LIMIT;
}

sub _measure_proof_work {
    my ( $class, $work, %options ) = @_;
    return $class->_with_proof_budget(
        sub {
            my $before = $$PROOF_WORK;
            my $result = $work->();
            my $ticket = bless \( my $identity = undef ),
              'Selecto::DataRules::_MeasuredWork';
            $MEASURED_WORK{$ticket} =
              { units => $$PROOF_WORK - $before, scope => $PROOF_ID };
            $PROOF_ACCEPTED->{$ticket} = 1;
            return ( $result, $ticket );
        },
        limits => $options{limits}
    );
}

# Domain checks collect per-declaration failures; standalone rule parsing and
# ordinary domain loading keep their original first-exception behavior.
sub _validation_entry { Selecto::Validation::Collector->capture(@_) }

sub parse {
    my ( $class, $raw, %options ) = @_;
    my $limits = $options{limits} // Selecto::Limits->new;
    $raw = _copy_plain( $raw, $limits, 'invalid_data_rules_contract',
        'data rules contract' );
    _hash( $raw, 'invalid_data_rules_contract', 'data rules' );
    _keys( $raw, [qw(schema definitions normalizers bindings)], 'data rules' );
    _fail( 'invalid_data_rules_contract', 'unsupported data-rules schema' )
      unless ( $raw->{schema} // '' ) eq $SCHEMA;
    my ( %definitions, %normalizers, %bindings );
    for my $id (
        keys %{
            _hash(
                $raw->{definitions}, 'invalid_data_rules_contract',
                'definitions'
            )
        }
      )
    {
        _validation_entry(
            sub {
                _fail( 'invalid_data_rules_contract',
                    'definition id is invalid' )
                  unless _id($id);
                my $entry = $raw->{definitions}{$id};
                _hash( $entry, 'invalid_data_rules_contract', 'definition' );
                _keys( $entry, [qw(version test message)], 'definition' );
                if ( exists $entry->{message} ) {
                    my $message =
                      _hash( $entry->{message}, 'invalid_data_rules_contract',
                        'message' );
                    _keys( $message, [qw(key default)], 'message' );
                    _fail( 'invalid_data_rules_contract',
'message key must be nonempty text and default must be text'
                      )
                      if exists( $message->{key} ) && ( !_id( $message->{key} )
                        || Selecto::RuleTest::kind( $message->{key} ) ne
                        'text' )
                      || exists( $message->{default} )
                      && (!defined( $message->{default} )
                        || ref( $message->{default} )
                        || Selecto::RuleTest::kind( $message->{default} ) ne
                        'text' );
                }
                $entry->{version} = _positive( $entry->{version} );
                my $prepared = _test( $entry->{test}, $limits );
                _canonical_aliases( $entry->{test} );
                $definitions{$id} = {
                    version  => $entry->{version},
                    test     => $entry->{test},
                    message  => $entry->{message} // {},
                    prepared => $prepared
                };
            },
            [ 'rules', 'definitions', $id ]
        );
    }
    for my $id (
        keys %{
            _hash(
                $raw->{normalizers}, 'invalid_data_rules_contract',
                'normalizers'
            )
        }
      )
    {
        _validation_entry(
            sub {
                _fail( 'invalid_data_rules_contract',
                    'normalizer id is invalid' )
                  unless _id($id);
                my $entry = $raw->{normalizers}{$id};
                _hash( $entry, 'invalid_data_rules_contract', 'normalizer' );
                _keys( $entry, [qw(version steps)], 'normalizer' );
                $entry->{version} = _positive( $entry->{version} );
                _fail(
                    'invalid_data_rules_contract',
                    'normalizer steps are invalid'
                  )
                  unless ref( $entry->{steps} ) eq 'ARRAY'
                  && @{ $entry->{steps} };
                for my $step ( @{ $entry->{steps} } ) {
                    _hash( $step, 'invalid_data_rules_contract',
                        'normalizer step' );
                    _keys( $step, [qw(op profile)], 'normalizer step' );
                    my $ok = ( $step->{op} // '' ) eq 'text.trim'
                      && ( ( $step->{profile} // '' ) eq 'ascii_v1'
                        || ( $step->{profile} // '' ) eq
                        'ascii_whitespace_v1' );
                    $ok ||=
                      (      ( $step->{op} // '' ) eq 'text.uppercase'
                          || ( $step->{op} // '' ) eq 'text.lowercase' )
                      && ( $step->{profile} // '' ) eq 'ascii_v1';
                    $ok ||= ( $step->{op} // '' ) eq 'text.nfc'
                      && ( $step->{profile} // '' ) eq 'unicode_nfc_v1';
                    $ok ||=
                      (      ( $step->{op} // '' ) eq 'text.line_endings'
                          || ( $step->{op} // '' ) eq 'text.empty_to_null' )
                      && !exists( $step->{profile} );
                    _fail(
                        'invalid_data_rules_contract',
                        'normalizer step is unsupported'
                    ) unless $ok;
                }
                $normalizers{$id} =
                  { version => $entry->{version}, steps => $entry->{steps} };
            },
            [ 'rules', 'normalizers', $id ]
        );
    }
    for my $id (
        keys %{
            _hash(
                $raw->{bindings}, 'invalid_data_rules_contract', 'bindings'
            )
        }
      )
    {
        _validation_entry(
            sub {
                _fail( 'invalid_data_rules_contract', 'binding id is invalid' )
                  unless _id($id);
                my $entry = $raw->{bindings}{$id};
                _hash( $entry, 'invalid_data_rules_contract', 'binding' );
                _keys(
                    $entry,
                    [
                        qw(subject operations rule normalizer condition enforcement)
                    ],
                    'binding'
                );
                _fail( 'invalid_data_rules_contract',
                    'invalid rule enforcement' )
                  if exists( $entry->{enforcement} )
                  && (!defined( $entry->{enforcement} )
                    || ref( $entry->{enforcement} )
                    || $entry->{enforcement} !~ /\A(?:required|advisory)\z/ );
                my $condition =
                  exists( $entry->{condition} )
                  ? _test( $entry->{condition}, $limits, 'condition' )
                  : undef;
                _canonical_aliases( $entry->{condition} ) if $condition;
                my $subject = $entry->{subject};
                _hash( $subject, 'invalid_data_rules_contract', 'subject' );
                _keys( $subject, [qw(scope path action)], 'subject' );
                my $scope = $subject->{scope} // '';
                my $path  = _path( $subject->{path}, [ 'subject', 'path' ] );
                my $action_ok =
                  defined( $subject->{action} ) && _id( $subject->{action} );
                _fail( 'invalid_data_rules_contract', 'subject is invalid' )
                  unless $scope =~
                  /\A(?:input|action_input|candidate|transaction|evidence)\z/
                  && ( ( $scope eq 'action_input' ) == $action_ok );
                my $rule = _ref( $entry->{rule} );
                return
                     if Selecto::Validation::Collector->current
                  && exists( $raw->{definitions}{ $rule->{id} } )
                  && !exists( $definitions{ $rule->{id} } );
                _fail(
                    'unresolved_rule_reference',
                    'rule reference does not resolve'
                  )
                  unless exists( $definitions{ $rule->{id} } )
                  && "$definitions{$rule->{id}}{version}" eq "$rule->{version}";
                my $ops = $entry->{operations} // [];
                _fail( 'invalid_data_rules_contract', 'operations are invalid' )
                  unless ref($ops) eq 'ARRAY';
                my %seen;
                _fail( 'invalid_data_rules_contract', 'operations are invalid' )
                  if grep {
                         !defined($_)
                      || !/\A(?:insert|update|delete|upsert|host|events)\z/
                      || $seen{$_}++
                  } @$ops;
                my $normalizer;
                if ( exists $entry->{normalizer} ) {
                    $normalizer = _ref( $entry->{normalizer} );
                    return
                         if Selecto::Validation::Collector->current
                      && exists( $raw->{normalizers}{ $normalizer->{id} } )
                      && !exists( $normalizers{ $normalizer->{id} } );
                    _fail( 'unresolved_rule_reference',
                        'normalizer reference does not resolve' )
                      unless exists( $normalizers{ $normalizer->{id} } )
                      && "$normalizers{$normalizer->{id}}{version}" eq
                      "$normalizer->{version}";
                }
                my $subject_record = {
                    scope => $scope,
                    path  => $path,
                    (
                        defined( $subject->{action} )
                        ? ( action => $subject->{action} )
                        : ()
                    )
                };
                my $needs_post_norm =
                  _needs_post_norm_preflight(
                    $definitions{ $rule->{id} }{prepared} )
                  || ( defined($condition)
                    && _needs_post_norm_preflight($condition) ) ? 1 : 0;
                $bindings{$id} = {
                    enforcement => $entry->{enforcement} // 'required',
                    subject     => $subject_record,
                    subject_key => _stable($subject_record),
                    needs_post_norm_preflight => $needs_post_norm,
                    operations                => [@$ops],
                    rule                      => $rule,
                    (
                        defined($normalizer) ? ( normalizer => $normalizer )
                        : ()
                    ),
                    (
                        defined($condition)
                        ? (
                            condition          => $entry->{condition},
                            prepared_condition => $condition
                          )
                        : ()
                    )
                };
            },
            [ 'rules', 'bindings', $id ]
        );
    }
    my %locations;
    for my $binding ( values %bindings ) {
        next unless $binding->{normalizer};
        my $key = $binding->{subject_key};
        my $steps =
          _stable( $normalizers{ $binding->{normalizer}{id} }{steps} );
        _fail( 'conflicting_normalizers',
'two different normalizer pipelines on the same location; use one normalize pipeline'
        ) if exists( $locations{$key} ) && $locations{$key} ne $steps;
        $locations{$key} = $steps;
    }
    my $self = bless {
        raw                => $raw,
        definitions        => \%definitions,
        normalizers        => \%normalizers,
        bindings           => \%bindings,
        sorted_binding_ids => [ sort keys %bindings ],
        limits             => $limits
    }, $class;
    Selecto::XS::compile_data_rules($self) if $_XS_AVAILABLE;
    return $self;
}

# Pre-bucket bindings by "$stage\0$op" (and "action_input\0$action\0$op") with
# pre-deduplicated normalizer plans so evaluation never scans or greps over all
# bindings per subject.
sub _build_buckets {
    my ($self)   = @_;
    my $bindings = $self->{bindings};
    my $sorted   = $self->{sorted_binding_ids};
    my %buckets;
    my @ops = ( '', qw(insert update delete upsert) );
    my %actions;
    for my $b ( values %$bindings ) {
        $actions{ $b->{subject}{action} } = 1
          if $b->{subject}{scope} eq 'action_input'
          && defined $b->{subject}{action};
    }
    my $fill = sub {
        my ( $stage, $op, $action ) = @_;
        my $req = {
            stage     => $stage,
            operation => length($op) ? $op : undef,
            action    => $action,
        };
        my ( @ids, @norms, %seen_loc );
        for my $id (@$sorted) {
            my $b = $bindings->{$id};
            next unless _applies( $b, $req, $self );
            push @ids, $id;
            if ( $b->{normalizer} && !$seen_loc{ $b->{subject_key} }++ ) {
                push @norms, $id;
            }
        }
        my $key = defined($action) ? "$stage\0$action\0$op" : "$stage\0$op";
        $buckets{$key} = { ids => \@ids, norms => \@norms };
    };
    for my $stage (qw(input candidate transaction evidence)) {
        $fill->( $stage, $_, undef ) for @ops;
    }
    for my $action ( keys %actions ) {
        $fill->( 'action_input', $_, $action ) for @ops;
    }
    $BUCKETS{$self} = \%buckets;
    return \%buckets;
}

sub _bucket_for {
    my ( $self, $request, $related_only ) = @_;
    return
      if $related_only || ref( $request->{written_fields} ) eq 'HASH';
    my $buckets = $BUCKETS{$self}       // $self->_build_buckets;
    my $stage   = $request->{stage}     // '';
    my $op      = $request->{operation} // '';
    my $key =
      $stage eq 'action_input'
      ? "$stage\0" . ( $request->{action} // '' ) . "\0$op"
      : "$stage\0$op";
    return $buckets->{$key} // { ids => [], norms => [] };
}

sub evaluate {
    if (   $_XS_AVAILABLE
        && !$PROOF_WORK
        && !$Selecto::RuleTest::_HAS_NATIVE_DECIMALS
        && \&_normalize == $_ORIG_NORMALIZE )
    {
        my $res = Selecto::XS::eval_data_rules_kv(@_);
        return $res if defined $res;
    }
    my ( $self, %request ) = @_;
    my $target =
      tied(%$self) ? Selecto::Domain::Loaded::_raw_read_view($self) : $self;
    if (   $_XS_AVAILABLE
        && !$PROOF_WORK
        && !defined( $request{limits} )
        && !defined( $request{written_fields} )
        && \&_normalize == $_ORIG_NORMALIZE
        && ref( $target->{limits} ) eq 'Selecto::Limits'
        && !$Selecto::RuleTest::_HAS_NATIVE_DECIMALS )
    {
        my $limits = $target->{limits};
        my $res    = Selecto::XS::eval_data_rules(
            $target,
            $request{stage},
            $request{operation},
            $request{action},
            $request{authoritative_stage},
            $request{subject},
            0,
            $limits->{max_expression_nodes},
            $limits->{max_expression_depth},
            $limits->{max_state_bytes},
            $limits->{max_rule_numeric_digits},
            $limits->{max_rule_work},
        );
        return $res if defined $res;
    }
    return $target->_evaluate_request( \%request, 0 );
}

# Native providers use this only after the already-normalized values have
# been projected again by storage. It cannot perform or replay mutations.
sub _recheck {
    my ( $self, %request ) = @_;
    return $self->_evaluate_request( \%request, 1 );
}

# Compatibility helper for private test-only related-path rechecks. Normal
# evaluation now completes all location pipelines before any predicate; native
# admission no longer needs a second submitted related-path pass.
sub _recheck_related {
    my ( $self, %request ) = @_;
    return $self->_evaluate_request( \%request, 1, 1 );
}

sub _reads_related {
    my ( $self, $binding ) = @_;
    for my $prepared ( $self->{definitions}{ $binding->{rule}{id} }{prepared},
        $binding->{prepared_condition} // () )
    {
        return 1
          if grep { ref( $_->[0] ) eq 'HASH' && $_->[0]{root} }
          @{ Selecto::RuleTest->dependencies($prepared) };
    }
    return 0;
}

# Resource admission is shared with native replay of compiler-owned INPUT
# evidence. It inspects every applicable binding, including advisory and false
# conditions, without running a normalizer, condition or rule test.
sub _preflight_subject {
    my ( $self, $request, $subject, $limits, $work, $copied ) = @_;
    Selecto::OperationBudget->new(
        limits => $limits,
        code   => 'evaluation_limit'
    )->check_tree( $subject, label => 'rule subject' )
      unless $copied;
    my $bucket = $self->_bucket_for( $request, 0 );
    my $ids    = $bucket ? $bucket->{ids} : undef;
    if ($ids) {
        my $bindings = $self->{bindings};
        my $defs     = $self->{definitions};
        for my $id (@$ids) {
            my $binding = $bindings->{$id};
            my ( $value, $present ) =
              _at( $subject, $binding->{subject}{path} );
            Selecto::RuleTest::check_value( $value, $limits, $work );
            Selecto::RuleTest->preflight(
                $defs->{ $binding->{rule}{id} }{prepared},
                $value, $present, $limits, $subject, $work );
            Selecto::RuleTest->preflight( $binding->{prepared_condition},
                $value, $present, $limits, $subject, $work )
              if $binding->{prepared_condition};
        }
    }
    else {
        for my $binding ( values %{ $self->{bindings} } ) {
            next unless _applies( $binding, $request, $self );
            my ( $value, $present ) =
              _at( $subject, $binding->{subject}{path} );
            Selecto::RuleTest::check_value( $value, $limits, $work );
            Selecto::RuleTest->preflight(
                $self->{definitions}{ $binding->{rule}{id} }{prepared},
                $value, $present, $limits, $subject, $work );
            Selecto::RuleTest->preflight( $binding->{prepared_condition},
                $value, $present, $limits, $subject, $work )
              if $binding->{prepared_condition};
        }
    }
    return 1;
}

sub _preflight_reused_input {
    my ( $class, $raw, $operation, $original, $normalized, $limits ) = @_;
    return $class->_with_proof_budget(
        sub {
            my ( $work, $effective ) = $class->_rule_work_context($limits);

           # Recompile under the receiving host's actual metadata, numeric and
           # pattern ceilings; a compiler's default ceilings grant no exemption.
            my $rules = $class->parse( $raw, limits => $effective );
            for my $subject ( $original, $normalized ) {
                $rules->_preflight_subject(
                    { stage => 'input', operation => $operation },
                    _hash( $subject, 'invalid_data_rules_request', 'subject' ),
                    $effective,
                    $work
                );
            }
            return 1;
        },
        limits => $limits
    );
}

sub _evaluate_request {
    my ( $self, $request, $test_only, $related_only ) = @_;
    my %request = %$request;
    my $stage   = $request{stage} // '';
    _fail( 'invalid_data_rules_request',
        'invalid rule evaluation stage or operation' )
      unless !ref($stage)
      && $stage =~ /\A(?:input|action_input|candidate|transaction|evidence)\z/
      && ( !defined( $request{operation} )
        || !ref( $request{operation} )
        && ( $request{operation} =~ /\A(?:insert|update|delete|upsert)\z/
            || $stage eq 'action_input'
            && $request{operation} =~ /\A(?:host|events)\z/ ) )
      && ( $stage ne 'action_input' || _id( $request{action} ) );
    my $limits =
      defined( $request{limits} )
      ? $self->{limits}->intersect( $request{limits} )
      : $self->{limits};
    $limits = $limits->tightened( max_rule_work => $PROOF_LIMIT )
      if $PROOF_WORK;
    if (   $_XS_AVAILABLE
        && !$PROOF_WORK
        && !$related_only
        && !defined( $request{written_fields} )
        && \&_normalize == $_ORIG_NORMALIZE
        && ref($limits) eq 'Selecto::Limits'
        && !$Selecto::RuleTest::_HAS_NATIVE_DECIMALS )
    {
        my $res = Selecto::XS::eval_data_rules(
            $self,
            $request{stage},
            $request{operation},
            $request{action},
            $request{authoritative_stage},
            $request{subject},
            $test_only ? 1 : 0,
            $limits->{max_expression_nodes},
            $limits->{max_expression_depth},
            $limits->{max_state_bytes},
            $limits->{max_rule_numeric_digits},
            $limits->{max_rule_work},
        );
        return $res if defined $res;
    }
    my $subject_value =
      _hash( $request{subject}, 'invalid_data_rules_request', 'subject' );
    my $local_work = 0;
    my $work       = $PROOF_WORK // \$local_work;
    my $normalized;

    # Refuse oversized/cyclic values before cloning. Check every consumed value
    # before conditions so an advisory or false branch cannot conceal resources.
    my $admitted = eval {
        my $same_tree = 1;
        $normalized = _copy_plain( $subject_value, $limits, 'evaluation_limit',
            'rule subject', \$same_tree );

        # _copy_plain just checked the same tree nodes, bytes, depth, classes
        # and cycles, unless it normalized a native Boolean's representation.
        # Rule-specific resource preflight still runs in full in either case.
        $self->_preflight_subject( \%request, $normalized, $limits, $work,
            $same_tree );
        1;
    };
    unless ($admitted) {
        my $error = $@;
        die $error
          unless ref($error)
          && $error->can('code')
          && $error->code eq 'evaluation_limit';
        my ($id) =
          sort grep { _applies( $self->{bindings}{$_}, \%request, $self ) }
          keys %{ $self->{bindings} };
        return $self->_envelope( 'error', {}, [], [], 'evaluation_limit', $id );
    }
    my ( @outcomes, @obligations, %normalizations, %normalization_errors );
    my $bucket = $self->_bucket_for( \%request, $related_only );
    my $ids_ref;
    my $norm_ids_ref;
    if ($bucket) {
        $ids_ref      = $bucket->{ids};
        $norm_ids_ref = $bucket->{norms};
    }
    else {
        my $binding_ids = $self->{sorted_binding_ids}
          // [ sort keys %{ $self->{bindings} } ];
        $ids_ref = [
            grep {
                _applies( $self->{bindings}{$_}, \%request, $self )
                  && (!$related_only
                    || $self->_reads_related( $self->{bindings}{$_} ) )
            } @$binding_ids
        ];
        $norm_ids_ref = $ids_ref;
    }
    my @ids = @$ids_ref;

    # One pipeline per location, before any condition or predicate. Identical
    # pipelines shared by several bindings do not repeat transformations/work.
    my $unavailable = ( $stage eq 'transaction' || $stage eq 'evidence' )
      && ( $request{authoritative_stage} // '' ) ne $stage;
    my $normalized_mutated = 0;
    unless ( $test_only || $unavailable ) {
        for my $id (@$norm_ids_ref) {
            my $binding = $self->{bindings}{$id};
            next unless my $normalizer = $binding->{normalizer};
            my $key = $binding->{subject_key} //=
              _stable( $binding->{subject} );
            next if !$bucket && $normalizations{$key}++;
            my ( $value, $present ) =
              _at( $normalized, $binding->{subject}{path} );
            next unless $present && defined $value;
            my $ok = eval {
                my ( $next, $error ) =
                  _normalize( $value, $present,
                    $self->{normalizers}{ $normalizer->{id} },
                    $limits, $work );
                if ($error) { $normalization_errors{$key} = $error }
                else {
                    _set( $normalized, $binding->{subject}{path}, $next );
                    $normalized_mutated = 1
                      if !defined($next) || $next ne $value;
                }
                1;
            };
            unless ($ok) {
                my $error = $@;
                die $error
                  unless ref($error)
                  && $error->can('code')
                  && $error->code eq 'evaluation_limit';
                return $self->_envelope( 'error', $normalized, [], [],
                    'evaluation_limit', $id );
            }
        }
    }
    my $has_norm_errors = %normalization_errors ? 1 : 0;
    my $resource;
    for my $id (@ids) {
        my $binding    = $self->{bindings}{$id};
        my $rule       = $binding->{rule};
        my $definition = $self->{definitions}{ $rule->{id} };
        my $path       = $binding->{subject}{path};
        my ( $value, $present )    = _at( $normalized, $path );
        my ( $disposition, $code ) = ( 'passed', undef );
        my $ok = eval {

            # Initial subject preflight already admitted every applicable
            # binding's rule and condition; only re-preflight if text
            # normalization mutated the tree and this binding uses a related
            # comparison whose numeric orderability can change after trimming.
            if ( $normalized_mutated && $binding->{needs_post_norm_preflight} )
            {
                Selecto::RuleTest->preflight( $definition->{prepared},
                    $value, $present, $limits, $normalized, $work );
                Selecto::RuleTest->preflight( $binding->{prepared_condition},
                    $value, $present, $limits, $normalized, $work )
                  if $binding->{prepared_condition};
            }
            my $applies = 1;
            if ( $binding->{prepared_condition} ) {
                ($applies) =
                  Selecto::RuleTest->evaluate( $binding->{prepared_condition},
                    $value, $present, $limits, $work, $normalized, $path );
            }
            my ( $passed, $failure ) =
              Selecto::RuleTest->evaluate( $definition->{prepared},
                $value, $present, $limits, $work, $normalized, $path );
            if (
                $has_norm_errors
                && (
                    my $error = $normalization_errors{
                        $binding->{subject_key} //=
                          _stable( $binding->{subject} )
                    }
                )
              )
            {
                ( $disposition, $code ) = ( 'failed', $error );
            }
            elsif ( !$applies ) { $disposition = 'not_applicable' }
            elsif ( !$passed ) {
                ( $disposition, $code ) = ( 'failed', $failure );
            }
            1;
        };
        unless ($ok) {
            my $error = $@;
            die $error
              unless ref($error)
              && $error->can('code')
              && $error->code eq 'evaluation_limit';
            ( $disposition, $code ) = ( 'error', 'evaluation_limit' );
            $resource = 1;
        }
        if ( $unavailable && !$resource ) {
            push @obligations,
              {
                binding_id  => $id,
                stage       => $stage,
                rule        => {%$rule},
                enforcement => $binding->{enforcement}
              };
            next;
        }
        push @outcomes, $self->_outcome( $id, $disposition, $code );
        last if $resource;
    }
    my $disposition =
      $resource
      ? 'error'
      : (
        grep {
                 $_->{disposition} eq 'failed'
              && $_->{enforcement} eq 'required'
        } @outcomes
      ) ? 'failed'
      : ( grep { $_->{enforcement} eq 'required' } @obligations ) ? 'pending'
      : @ids
      && !@obligations
      && !( grep { $_->{disposition} ne 'not_applicable' } @outcomes )
      ? 'not_applicable'
      : 'passed';
    return $self->_envelope( $disposition, $normalized, \@outcomes,
        \@obligations );
}

# The one selection of bindings; dr_applies in xs_data_rules.h answers alike.
# An upsert can insert or update, so it also follows the write bindings that
# name insert or update. An action input keeps to the operation it names.
sub _binding_touches_written {
    my ( $self, $binding, $written ) = @_;
    my $root = $binding->{subject}{path};
    return 1 if ref($root) eq 'ARRAY' && @$root && $written->{ $root->[0] };
    return 1 unless $self;
    for my $prepared ( $self->{definitions}{ $binding->{rule}{id} }{prepared},
        $binding->{prepared_condition} // () )
    {
        next unless defined $prepared;
        for my $dep ( @{ Selecto::RuleTest->dependencies($prepared) } ) {
            next unless ref($dep) eq 'ARRAY' && @$dep >= 2;
            if ( ref( $dep->[0] ) eq 'HASH' && $dep->[0]{root} ) {
                return 1 if defined( $dep->[1] ) && $written->{ $dep->[1] };
            }
        }
    }
    return 0;
}

sub _applies {
    my ( $binding, $request, $self ) = @_;
    my $stage = $request->{stage} // '';
    return 0 unless $binding->{subject}{scope} eq $stage;
    return 0
      if $stage eq 'action_input'
      && ( $binding->{subject}{action} // '' ) ne ( $request->{action} // '' );
    my $named     = $binding->{operations};
    my $operation = $request->{operation} // '';
    my $op_match =
         !@$named
      || ( grep { $_ eq $operation } @$named )
      || ( $operation eq 'upsert'
        && $stage ne 'action_input'
        && ( grep { $_ eq 'insert' || $_ eq 'update' } @$named ) );
    return 0 unless $op_match;

    if (   $operation eq 'update'
        && $stage ne 'action_input'
        && ref( $request->{written_fields} ) eq 'HASH' )
    {
        return 0
          unless _binding_touches_written( $self, $binding,
            $request->{written_fields} );
    }
    return 1;
}

sub consumed_paths {
    my ( $self, $stage, $operation, $action, $written_fields ) = @_;
    my @paths;
    my $req = {
        stage     => $stage,
        operation => $operation,
        action    => $action,
        (
            ref($written_fields) eq 'HASH'
            ? ( written_fields => $written_fields )
            : ()
        ),
    };
    for my $binding ( values %{ $self->{bindings} } ) {
        next unless _applies( $binding, $req, $self );
        my $root = $binding->{subject}{path};
        push @paths, [@$root];
        for
          my $prepared ( $self->{definitions}{ $binding->{rule}{id} }{prepared},
            $binding->{prepared_condition} // () )
        {
            for my $path ( @{ Selecto::RuleTest->dependencies($prepared) } ) {
                push @paths,
                  ref( $path->[0] ) eq 'HASH' && $path->[0]{root}
                  ? [ @$path[ 1 .. $#$path ] ]
                  : [ @$root, @$path ];
            }
        }
    }
    return \@paths;
}

sub applicable_paths {
    my ( $self, $stage, $operation, $action, $written_fields ) = @_;
    my $request = {
        stage     => $stage,
        operation => $operation,
        action    => $action,
        (
            ref($written_fields) eq 'HASH'
            ? ( written_fields => $written_fields )
            : ()
        ),
    };
    return [
        map  { [ @{ $_->{subject}{path} } ] }
        grep { _applies( $_, $request, $self ) } values %{ $self->{bindings} }
    ];
}

sub _test {
    Selecto::RuleTest->compile( $_[0], $_[1], undef, undef,
        [ $_[2] // 'test' ] );
}

sub _evaluate {
    my ( $t, $v, $present, $prepared, $limits, $work ) = @_;
    Selecto::RuleTest->evaluate( $prepared, $v, $present, $limits, $work );
}

# Count every integer/fraction digit as work, including fractional leading
# zeros; signs and decimal separators do not consume the digit allowance.
# Bound bytes first so no attacker-sized syntax check or BigRat allocation runs.
sub _decimal_limit {
    my ( $value, $limits ) = @_;
    return 0 if !defined($value) || ref($value);
    my $maximum = $limits->get('max_rule_numeric_digits');
    return 1 if do { use bytes; length($value) }
      > $maximum + 2;
    my $digits = $value =~ tr/0-9/0-9/;
    return $digits > $maximum;
}

sub _normalize {
    my ( $value, $present, $normalizer, $limits, $work ) = @_;
    return ( $value, undef ) unless $present && defined $value;
    my $current = $value;
    for my $step ( @{ $normalizer->{steps} } ) {
        last unless defined $current;
        return ( undef, 'normalization_error' )
          unless Selecto::RuleTest::kind($current) eq 'text';
        Selecto::RuleTest::text( $current, $limits, $work );
        my $op = $step->{op};
        if ( $op eq 'text.trim' ) {
            $current =~ s/\A[ \t\r\n\f\x0b]+|[ \t\r\n\f\x0b]+\z//g;
        }
        elsif ( $op eq 'text.uppercase' || $op eq 'text.lowercase' ) {
            return ( undef, 'normalization_error' )
              unless $current =~ /\A[\x00-\x7F]*\z/;
            $current = $op eq 'text.uppercase' ? uc($current) : lc($current);
        }
        elsif ( $op eq 'text.nfc' ) {
            $current = Unicode::Normalize::NFC($current)
              if $current =~ /[^\x00-\x7f]/;
        }
        elsif ( $op eq 'text.line_endings' ) { $current =~ s/\r\n?/\n/g }
        else { $current = undef if $current eq '' }
        Selecto::RuleTest::check_text($current) if defined $current;
    }
    return ( $current, undef );
}

sub _hash {
    my ( $v, $code, $label ) = @_;
    _fail( $code, "$label must be an object" ) unless ref $v eq 'HASH';
    return $v;
}

sub _keys {
    my ( $v, $a, $l ) = @_;
    my %a = map { $_ => 1 } @$a;
    _fail( 'unknown_rule_option', "unknown member in $l" )
      if grep { !$a{$_} } keys %$v;
}

sub _id {
    defined( $_[0] )
      && !ref( $_[0] )
      && Selecto::RuleTest::kind( $_[0] ) eq 'text'
      && length( $_[0] ) > 0;
}

sub _positive {
    my ($v) = @_;
    my $flags = defined($v) && !ref($v) ? B::svref_2object( \$v )->FLAGS : 0;
    _fail( 'invalid_rule_version',
'version must be a positive integer or canonical digit string of at most 4096 bytes'
      )
      unless defined($v)
      && !ref($v)
      && !JSON::PP::is_bool($v)
      && ( ( $flags & B::SVp_POK() ) || ( $flags & B::SVp_IOK() ) )
      && length($v) <= 4096
      && $v =~ /\A[1-9][0-9]*\z/;
    return length($v) < 16
      || length($v) == 16 && $v le '9007199254740991' ? 0 + $v : "$v";
}

sub _nonneg {
    defined( $_[0] )
      && !ref( $_[0] )
      && $_[0] =~ /\A(?:0|[1-9][0-9]*)\z/ ? $_[0] : undef;
}

sub _ref {
    my $v = _hash( $_[0], 'invalid_data_rules_contract', 'reference' );
    _keys( $v, [qw(id version)], 'reference' );
    _fail( 'invalid_data_rules_contract', 'reference id is invalid' )
      unless _id( $v->{id} );
    { id => $v->{id}, version => _positive( $v->{version} ) };
}

sub _path {
    my ( $v, $location ) = @_;
    if ( ref($v) eq 'ARRAY' ) {
        for my $index ( 0 .. $#$v ) {
            _fail(
                'invalid_data_rules_contract',
                'path element is invalid',
                { relative_path => [ @{ $location // [] }, $index ] }
              )
              unless defined( $v->[$index] )
              && !ref( $v->[$index] )
              && Selecto::RuleTest::kind( $v->[$index] ) eq 'text'
              && length( $v->[$index] );
        }
    }
    _fail( 'invalid_data_rules_contract', 'path is invalid' )
      unless ref $v eq 'ARRAY'
      && @$v;
    [@$v];
}

sub _at {
    my ( $r, $p ) = @_;
    my $c = $r;
    for (@$p) {
        return ( undef, 0 ) unless ref $c eq 'HASH' && exists $c->{$_};
        $c = $c->{$_};
    }
    ( $c, 1 );
}

sub _set {
    my ( $r, $p, $v ) = @_;
    my $c = $r;
    for my $k ( @$p[ 0 .. $#$p - 1 ] ) {
        $c->{$k} = {} unless ref $c->{$k} eq 'HASH';
        $c = $c->{$k};
    }
    $c->{ $p->[-1] } = $v;
}

sub _decimal {
    my $v = $_[0];
    return undef
      unless defined $v
      && !ref $v
      && "$v" =~ /\A-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?\z/;
    Selecto::ExactMath->rational($v);
}

my $STABLE_JSON = Cpanel::JSON::XS->new->allow_nonref(1)->canonical(1);
my $CANONICAL_JSON =
  Cpanel::JSON::XS->new->canonical(1)->utf8(1)->allow_nonref(1);

sub _needs_post_norm_preflight {
    my ($prepared) = @_;
    return 0 unless ref($prepared) eq 'HASH';
    my $op = $prepared->{op} // '';
    return 1 if $op eq 'value.compare_path' || $op eq 'path.test';
    for my $child ( @{ $prepared->{children} // [] } ) {
        return 1 if _needs_post_norm_preflight($child);
    }
    return 0;
}

sub _stable {
    return $STABLE_JSON->encode( $_[0] );
}

my %MESSAGES = (
    required                 => 'value is required',
    null                     => 'value must not be null',
    forbidden                => 'value must be absent',
    invalid_type             => 'value has the wrong type',
    blank                    => 'text must not be blank',
    invalid_text_length      => 'text length is outside its declared bounds',
    pattern_mismatch         => 'text does not match its declared pattern',
    text_mismatch            => 'text does not contain the declared text',
    numeric_bound            => 'number violates its declared bound',
    numeric_range            => 'number is outside its declared range',
    not_integer              => 'number must be an integer',
    not_multiple             => 'number is not a declared multiple',
    not_included             => 'value is not included',
    excluded                 => 'value is excluded',
    not_equal                => 'value is not equal',
    equal_to_excluded        => 'value equals the excluded value',
    invalid_collection_count =>
      'collection count is outside its declared bounds',
    invalid_collection_sum  => 'collection sum is outside its declared bounds',
    missing_sum_field       => 'collection item is missing the sum field',
    missing_unique_field    => 'collection item is missing a unique field',
    invalid_collection_item => 'collection item must be an object',
    duplicate_collection_value => 'collection values must be unique',
    missing_related_value      => 'related value is missing',
    invalid_related_value_type => 'related values cannot be ordered',
    related_value_comparison => 'value does not satisfy its related comparison',
    no_rule_matched          => 'no rule matched',
    negated_rule_matched     => 'negated rule matched',
    normalization_error      => 'value could not be normalized',
    evaluation_limit => 'rule evaluation exceeds its finite resource budget'
);

sub _outcome {
    my ( $self, $id, $disposition, $code ) = @_;
    my $binding = $self->{bindings}{$id};
    my $rule    = $binding->{rule};
    my $message = $self->{definitions}{ $rule->{id} }{message};
    return {
        binding_id   => $id,
        rule_id      => $rule->{id},
        rule_version => $rule->{version},
        path         => [ @{ $binding->{subject}{path} } ],
        enforcement  => $binding->{enforcement},
        disposition  => $disposition,
        code         => $code,
        message      => defined($code)
        ? ( ( $disposition eq 'failed' ? $message->{default} : undef )
              // $MESSAGES{$code} // 'rule failed' )
        : undef,
        message_key => $message->{key},
        details     => {}
    };
}

sub _envelope {
    my ( $self, $disposition, $values, $outcomes, $obligations, $code, $id ) =
      @_;
    if ($code) {
        push @$outcomes, $self->_outcome( $id, 'error', $code ) if defined $id;
    }
    return {
        schema      => 'selecto.rule_evaluation_result.v1',
        disposition => $disposition,
        values      => $values,
        outcomes    => $outcomes,
        obligations => $obligations
    };
}

sub _canonical_aliases {
    my ($t) = @_;
    $t->{type} = 'text' if $t->{op} eq 'type.is' && $t->{type} eq 'string';
    _canonical_aliases($_) for @{ $t->{rules} // [] };
    _canonical_aliases( $t->{$_} ) for grep { exists $t->{$_} } qw(rule test);
}

sub _test_defaults {
    my ($test) = @_;
    my %t = %$test;
    $t{rules} = [ map { _test_defaults($_) } @{ $t{rules} } ] if $t{rules};
    $t{$_} = _test_defaults( $t{$_} ) for grep { exists $t{$_} } qw(rule test);
    $t{flags} //= []               if $t{op} eq 'text.pattern';
    $t{unit}  //= 'unicode_scalar' if $t{op} eq 'text.length';
    if ( $t{op} eq 'number.range' ) {
        $t{include_min} //= JSON::PP::true;
        $t{include_max} //= JSON::PP::true;
    }
    return \%t;
}

sub _compiled_test {
    my ($test) = @_;
    my %t = %$test;
    for my $key (
          $t{op} =~ /\Anumber\.(?:gt|gte|lt|lte)\z/ ? 'bound'
        : $t{op} eq 'number.range'                  ? qw(min max)
        : $t{op} eq 'number.multiple_of'            ? 'factor'
        : $t{op} eq 'collection.sum' ? grep { exists $t{$_} } qw(min max exact)
        :                              ()
      )
    {
        my $v    = $t{$key};
        my $kind = Selecto::RuleTest::kind($v);
        $t{$key} = {
            type    => $kind eq 'number' ? 'integer' : 'decimal',
            value   => "$v",
            decimal => "$v"
        };
    }
    $t{rules} = [ map { _compiled_test($_) } @{ $t{rules} } ] if $t{rules};
    $t{rule}  = _compiled_test( $t{rule} )                    if $t{rule};
    $t{test}  = _compiled_test( $t{test} )                    if $t{test};
    $t{flags} //= []               if $t{op} eq 'text.pattern';
    $t{unit}  //= 'unicode_scalar' if $t{op} eq 'text.length';
    if ( $t{op} eq 'number.range' ) {
        $t{include_min} //= JSON::PP::true;
        $t{include_max} //= JSON::PP::true;
    }
    return \%t;
}

sub _features {
    my ($test) = @_;
    my @features = ( 'rule:' . $test->{op} );
    push @features, 'rule:logic' if $test->{op} =~ /\A(?:all|any|not)\z/;
    push @features, _features($_) for @{ $test->{rules} // [] };
    push @features, _features( $test->{rule} ) if $test->{rule};
    push @features, _features( $test->{test} ) if $test->{test};
    return @features;
}

sub compiled {
    my ($self) = @_;
    my ( %definitions, %normalizers, %bindings, %features );
    for my $id ( keys %{ $self->{definitions} } ) {
        my $d = $self->{definitions}{$id};
        $definitions{$id} = {
            id      => $id,
            version => $d->{version},
            message => $d->{message},
            test    => _compiled_test( $d->{test} )
        };
    }
    for my $id ( keys %{ $self->{normalizers} } ) {
        $normalizers{$id} = { id => $id, %{ $self->{normalizers}{$id} } };
    }
    for my $id ( keys %{ $self->{bindings} } ) {
        my $b = $self->{bindings}{$id};
        $bindings{$id} = {
            id          => $id,
            subject     => $b->{subject},
            stage       => $b->{subject}{scope},
            operations  => $b->{operations},
            enforcement => $b->{enforcement},
            rule        => $b->{rule},
            normalizer  => $b->{normalizer},
            condition   => $b->{condition}
            ? _compiled_test( $b->{condition} )
            : undef
        };
        $features{$_} = 1
          for _features( $self->{definitions}{ $b->{rule}{id} }{test} );
        $features{ 'rule_stage:' . $b->{subject}{scope} } = 1;
        if ( $b->{condition} ) {
            $features{'rule:condition'} = 1;
            $features{$_} = 1 for _features( $b->{condition} );
        }
        if ( $b->{normalizer} ) {
            $features{ 'normalizer:' . $_->{op} } = 1
              for @{ $self->{normalizers}{ $b->{normalizer}{id} }{steps} };
        }
    }
    my $semantic = {
        schema            => $SCHEMA,
        definitions       => \%definitions,
        normalizers       => \%normalizers,
        bindings          => \%bindings,
        required_features => [ sort keys %features ]
    };
    my $fingerprint =
      'sha256:' . sha256_hex( __PACKAGE__->canonical_json($semantic) );
    my @markers = map {
        my $b = $bindings{$_};
        {
            binding        => $_,
            stage          => $b->{stage},
            local_eligible => (
                $b->{stage} =~ /\A(?:input|action_input)\z/
                ? JSON::PP::true
                : JSON::PP::false
            ),
            server_required            => JSON::PP::true,
            external_evidence_required =>
              ( $b->{stage} eq 'evidence' ? JSON::PP::true : JSON::PP::false )
        }
    } sort keys %bindings;
    return _copy_plain(
        {
            %$semantic,
            fingerprint => $fingerprint,
            evaluation  => {
                bindings                     => \@markers,
                client_results_authoritative => JSON::PP::false,
                server_revalidation_required => @markers
                ? JSON::PP::true
                : JSON::PP::false
            }
        },
        $self->{limits},
        'invalid_data_rules_contract',
        'compiled rules'
    );
}

sub canonical_json {
    return $CANONICAL_JSON->encode( $_[1] );
}
sub fingerprint       { $_[0]->compiled->{fingerprint} }
sub required_features { $_[0]->compiled->{required_features} }

sub explain {
    my ($self)     = @_;
    my $host_paths = $self->{host_persisted_paths} // {};
    my $rows       = [
        map {
            my $id             = $_;
            my $b              = $self->{bindings}{$id};
            my $d              = $self->{definitions}{ $b->{rule}{id} };
            my $host_evaluated = @{ $b->{subject}{path} }
              && $host_paths->{ $b->{subject}{path}[0] } ? 1 : 0;
            {
                id          => $id,
                path        => [ @{ $b->{subject}{path} } ],
                stage       => $b->{subject}{scope},
                operations  => [ @{ $b->{operations} } ],
                enforcement => $b->{enforcement},
                test        => _test_defaults( $d->{test} ),
                message     => $d->{message},
                origin      => $self->{origins}{$id} // 'top-level',
                ( $host_evaluated ? ( host_evaluated => JSON::PP::true ) : () ),
                host_requirements => [
                    (
                        $b->{subject}{scope} eq 'candidate'
                        ? 'complete_candidate'
                        : $b->{subject}{scope} eq 'transaction'
                        ? 'authoritative_transaction'
                        : $b->{subject}{scope} eq 'evidence'
                        ? 'authoritative_evidence'
                        : ()
                    ),
                    ( $host_evaluated ? 'host_evaluated' : () )
                ]
            }
        } sort keys %{ $self->{bindings} }
    ];
    return _copy_plain( $rows, $self->{limits}, 'invalid_data_rules_contract',
        'explain rows' );
}
sub _fail { Selecto::Error->throw(@_) }
{

    package Selecto::DataRules::_BudgetScope;
    sub DESTROY { $_[0]{restore}->() }
}
1;

__END__







=head1 NAME







Selecto::DataRules - versioned validation rules declared in a domain







=head1 DESCRIPTION







Parses the C<rules> section of a domain contract (schema



C<selecto.data_rules.v1>: rule definitions, normalizers and bindings to write



inputs) and evaluates a subject against the bindings for one stage.







Registry and action identifiers are nonempty strings. Rule and normalizer



versions resolve exactly, including wide canonical digit-string versions.



All 29 v1 operators are supported: presence, type, text, exact numeric,



membership, collection, equality, and C<all>/C<any>/C<not>. Null equality,



Boolean/numeric distinctions and recursive container equality are exact.



The six text normalizers include NFC, line endings and empty-to-null.



Binding conditions use the same supported operators as definitions and inspect



the normalized binding subject. A false condition skips its rule; evaluation



work or numeric limits remain errors and cannot authorize a write. Ordinary



advisory validation failures do not reject an otherwise governed operation;



resource errors remain unconditional across advisory bindings, false



conditions and every logical branch.







Parsing accepts a trusted C<limits> option. Evaluation can further tighten it



with C<limits>; request data must never configure this option. Subject trees



are admitted and copied by an iterative walk before evaluation. Delivered



integer, floating, text and Boolean identity survives copying; authored text



remains text after numeric observation, and exact native unsigned integers



retain every bit. Caller-owned declarations and subjects are never reused as



normalized output. Oversized subjects return C<evaluation_limit>



with an empty normalized object, avoiding a copy of rejected input. Exact



numbers count all integer and fractional digits (default 1024), excluding sign



and decimal separator. Trusted bounds are compiled once. Pattern evaluation



uses L<Selecto::Pattern>, a bounded Thompson NFA preserving C<ascii_v1> regular



language semantics. Pattern subject size is 4096 UTF-8 bytes. Compiled-state



and a shared per-evaluation work budget (default 2,000,000) also apply to



normalizer steps, logical branches and exact arithmetic. NFC output is checked



again for expansion beyond the text bound. Very large counted



repetitions can fail contract admission even when syntactically regular.







Domain authors start with field-local declarations:

  quantity => {rules => [{gt => 0, message => 'Use a positive quantity.'}]}

Put this under C<writes.fields>, or use C<field_rule> in
L<Selecto::Domain::DSL>. Relationship rules check complete collections;
action input rules use the action's own execution operation. C<normalize>
runs once at the location before conditions and tests. C<when> may select
one root field; C<equals_field> and C<compare_field> compare related values.

An outcome's authored default message applies only when its disposition is
C<failed>. Evaluation C<error> outcomes use the stable code's default message;
pass/skip messages are null. Empty message keys refuse; an empty default string
is allowed. Required unavailable stages create pending obligations, not permission.

C<writes.validations>, list constraints and field constraints refuse at load:
use field or relationship C<rules>. Supported deprecated C<validators> lower to
the same candidate artifact; unsupported aliases refuse with named replacements.
See F<docs/field-rules-authoring.md>
for fifteen checked examples and the separate host policies pure rules cannot
establish.

The public pure API is C<parse>, C<evaluate>, C<compiled>, C<canonical_json>,
C<fingerprint>, C<required_features> and C<explain>. C<evaluate> returns the
C<selecto.rule_evaluation_result.v1> envelope. C<explain> marks rules bound to
C<host_persisted> write relationships with C<host_evaluated =E<gt> true> and
includes C<host_evaluated> in C<host_requirements>; other rows omit the key, so
ordinary explanations keep the shared portable shape. Applications author field-local
rules through L<Selecto::Domain> or L<Selecto::Domain::DSL>; compiled exports
and explain rows are independent copies. Private underscore methods remain
engine implementation details.







=head1 SEE ALSO







L<Selecto>, L<Selecto::Domain>







=head1 AUTHOR







Chris Rohlfs <seeken@gmail.com>







=head1 COPYRIGHT AND LICENSE







This software is Copyright (c) 2026 by Chris Rohlfs.







This is free software, licensed under:







  The Artistic License 2.0 (GPL Compatible)







=cut
