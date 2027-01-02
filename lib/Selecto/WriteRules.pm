package Selecto::WriteRules;
use 5.034;
use strict;
use warnings;
use Scalar::Util                 qw(blessed refaddr reftype);
use Hash::Util::FieldHash        qw(fieldhash);
use JSON::PP                     ();
use Cpanel::JSON::XS             ();
use Math::BigInt                 ();
use Math::BigFloat               ();
use Selecto::ExactMath           ();
use B                            ();
use Selecto::InsertAdmission     ();
use Selecto::Error               ();
use Selecto::Query               ();
use Selecto::Expression          ();
use Selecto::QueryEnforcement    ();
use Selecto::Write::ParentTenant ();
use Selecto::SQL                 ();
our $HYDRATION;
my $STORED_FAILURES;
fieldhash my %WRITE_COMMANDS;

sub _is_host_persisted {
    my ($spec) = @_;
    return 0 unless ref($spec) eq 'HASH';
    my $flag = $spec->{host_persisted};
    return ( JSON::PP::is_bool($flag) && $$flag )
      || ( defined($flag) && !ref($flag) && "$flag" eq '1' ) ? 1 : 0;
}

sub stored_stages {
    my ( $class, $domain, $operation ) = @_;
    my $rules = $domain->rules;
    return () unless $rules;
    return
      grep { @{ $rules->applicable_paths( $_, $operation ) } }
      qw(candidate transaction evidence);
}

sub stamp_write_command {
    my ( $class, $engine, $command, %options ) = @_;
    require Selecto::Write::PortableCommand;
    $WRITE_COMMANDS{$command} = {
        domain_fingerprint => $engine->domain->fingerprint,
        relation           => $engine->domain->table,
        operation          => $command->operation,
        digest => Selecto::Write::PortableCommand::_receipt_digest($command),
        pending_stages => [ @{ $options{pending_stages} // [] } ],
        (
            defined( $options{measured_work} )
            ? ( measured_work => $options{measured_work} )
            : ()
        ),
    };
    return $command;
}

sub pending_rule_stages {
    my ( $class, $command ) = @_;
    return []
      unless blessed($command) && $command->isa('Selecto::Write::Command');
    my $receipt = $WRITE_COMMANDS{$command};
    return [] unless $receipt;
    return [ @{ $receipt->{pending_stages} // [] } ];
}

sub verify_write_command {
    my ( $class, $engine, $command ) = @_;
    Selecto::Error->throw( 'invalid_write',
'evaluate_host_candidate requires a command produced by write_command for this domain'
    ) unless blessed($command) && $command->isa('Selecto::Write::Command');
    my $receipt = $WRITE_COMMANDS{$command};
    Selecto::Error->throw( 'invalid_write',
'evaluate_host_candidate requires a command produced by write_command for this domain'
      )
      unless $receipt
      && ( $receipt->{domain_fingerprint} // '' ) eq
      $engine->domain->fingerprint
      && ( $receipt->{relation}  // '' ) eq $engine->domain->table
      && ( $receipt->{operation} // '' ) eq $command->operation;
    require Selecto::Write::PortableCommand;
    my $digest =
      eval { Selecto::Write::PortableCommand::_receipt_digest($command) };
    Selecto::Error->throw( 'invalid_write',
        'evaluate_host_candidate command was modified after write_command' )
      unless defined($digest) && $digest eq $receipt->{digest};
    return $receipt;
}

sub evaluate_host_candidate {
    my ( $class, $engine, $command, $candidate, %options ) = @_;
    Selecto::Error->throw( 'invalid_write', 'candidate must be an object' )
      unless ref($candidate) eq 'HASH';
    return Selecto::DataRules->_with_proof_budget(
        sub {
            return $class->_with_stored_failure_deferral(
                sub {
                    my $values = Selecto::DataRules::_copy_plain(
                        $candidate,         $engine->limits,
                        'evaluation_limit', 'rule subject'
                    );
                    my ( $normalized, $outcomes, $obligations ) =
                      $class->_stored_values(
                        $engine, $command, $values,
                        written_relations => [
                            grep { ref( $values->{$_} ) eq 'ARRAY' }
                              keys %$values
                        ],
                        authoritative_transaction => $options{in_transaction}
                        ? 1
                        : 0
                      );
                    _refuse_unwritten_change( $engine, $command, $values,
                        $normalized )
                      if $command->operation eq 'upsert';
                    $values = $normalized;
                    $engine->governed_write(
                        $class->_normalized_command(
                            $engine, $command, $candidate, $values
                        )
                    );
                    my @outcomes    = @$outcomes;
                    my @obligations = @$obligations;
                    my $any_stage   = @outcomes || @obligations;
                    my $disposition =
                         $any_stage
                      && @outcomes
                      && !@obligations
                      && !( grep { $_->{disposition} ne 'not_applicable' }
                        @outcomes )
                      ? 'not_applicable'
                      : 'passed';
                    return {
                        schema      => 'selecto.rule_evaluation_result.v1',
                        disposition => $disposition,
                        values      => $values,
                        outcomes    => \@outcomes,
                        obligations => \@obligations
                    };
                }
            );
        },
        limits => $engine->limits,
        (
            defined( $options{measured_work} )
            ? ( accepted_work => $options{measured_work} )
            : ()
        )
    );
}

# The host looked up the row of an upsert by its conflict target, and an upsert
# writes to a stored row only the fields that it updates. A later normalizer that
# changes another field would make the write reach another row, or let the rules
# pass on a value that is never stored.
sub _refuse_unwritten_change {
    my ( $engine, $command, $before, $after ) = @_;

    # The normalized values were converted before and after the rules.
    $before = _typed_subject( $engine, $before ) for 1 .. 2;
    my $metadata = $command->metadata;
    my %updated =
      map { ( $_ => 1 ) } @{ $metadata->{upsert_update_fields} // [] };
    delete @updated{ @{ $metadata->{conflict_target} // [] } };
    for my $field ( keys %{ $engine->domain->fields } ) {
        next if $updated{$field} || !exists $after->{$field};
        _pending('a normalizer changed a field that the upsert does not update')
          if !exists( $before->{$field} )
          || _changed( $before->{$field}, $after->{$field} );
    }
    return;
}

sub _with_stored_failure_deferral {
    my ( $class, $work ) = @_;
    return $work->() if $STORED_FAILURES;
    my $failures = [];
    $STORED_FAILURES = $failures;
    my $scope = bless { restore => sub { $STORED_FAILURES = undef } },
      'Selecto::WriteRules::_FailureScope';
    my $want = wantarray;
    my ( @result, $result );
    if   ($want) { @result = $work->() }
    else         { $result = $work->() }
    die $failures->[0] if @$failures;
    return $want ? @result : $result;
}

sub has_rules {
    my ( $class, $domain, $operation ) = @_;
    my $rules = $domain->rules;
    return 0 unless $rules;
    return
      scalar( grep { @{ $rules->applicable_paths( $_, $operation ) } }
          qw(input candidate transaction evidence) );
}

# INPUT consumes only submitted values. Stored-stage applicability is separate:
# even an advisory or conditional stored binding retains its candidate and
# resource checks, while an inactive operation does not demand stored rows.
sub has_stored_rules {
    my ( $class, $domain, $operation ) = @_;
    my $rules = $domain->rules;
    return 0 unless $rules;
    return
      scalar( grep { @{ $rules->applicable_paths( $_, $operation ) } }
          qw(candidate transaction evidence) );
}

sub _pending {
    Selecto::Error->throw(
        'required_data_rule_pending',
        $_[0] // 'required rule lacks a complete governed candidate',
        ref( $_[1] ) eq 'HASH' ? $_[1] : ()
    );
}

# Runs one graph node's storage step and marks a pending-rule refusal with
# the node (graph_node) and, unless a deeper node already did, its reason.
sub _at_graph_node {
    my ( $id, $code ) = @_;
    my @result;
    my $ok = eval { @result = $code->(); 1 };
    return wantarray ? @result : $result[0] if $ok;
    my $error = $@;
    die $error
      unless blessed($error)
      && $error->isa('Selecto::Error')
      && $error->code eq 'required_data_rule_pending'
      && !exists( ( $error->details // {} )->{graph_node} );
    die Selecto::Error->new(
        code    => $error->code,
        message => $error->message,
        details => { %{ $error->details // {} }, graph_node => $id },
    );
}

sub _fields {
    my ($domain) = @_;
    return [
        sort grep {
            ref( $domain->_field_metadata_view($_)->{computed} ) ne 'HASH'
        } keys %{ $domain->fields }
    ];
}

sub _predicate {
    my ($command) = @_;
    return Selecto::QueryEnforcement::combine(
        $command->predicate,
        $command->scope_predicate,
        $command->query_enforcement
        ? $command->query_enforcement->predicate
        : undef
    );
}

sub rows {
    my ( $class, $engine, $predicate, $maximum, %options ) = @_;
    $engine->adapter->rule_lock_relation( $engine->domain->table )
      if $engine->adapter->can('rule_lock_relation');
    $maximum = 1000 - $HYDRATION->{loaded}
      if $HYDRATION && $maximum > 1000 - $HYDRATION->{loaded};
    my $fields = _fields( $engine->domain );
    my $query  = Selecto::Query->new->select(@$fields)->limit( $maximum + 1 );
    $query = $query->where($predicate) if defined $predicate;

    # Trusted parts of the predicate (the host's scope of a command,
    # engine-derived tenant conditions) compile as host identity, not as a
    # caller filter.
    local $engine->adapter->{_selecto_trusted_predicates} = $options{trusted}
      if ref( $options{trusted} ) eq 'ARRAY';

    # MySQL and MariaDB lock what is read here until the write is done.
    local $engine->adapter->{_selecto_candidate_read} = 1;
    local $Selecto::Domain::V3::QueryGuard::INTERNAL = 1;
    my $result = $engine->all($query);
    _pending('candidate provider did not establish a complete bounded snapshot')
      if exists( $result->{complete} ) && !$result->{complete};
    _pending('stored candidate exceeds its row bound')
      if @{ $result->{rows} } > $maximum;
    $HYDRATION->{loaded} += @{ $result->{rows} } if $HYDRATION;
    return [
        map {
            my $row = $_;
            my $values =
              +{ map { ( $fields->[$_] => $row->[$_] ) } 0 .. $#$fields };
            $options{raw}
              ? $values
              : _typed_subject( $engine, $values, undef, 1 )
        } @{ $result->{rows} }
    ];
}

# $read, when given, is the set of this row's fields that its stored-rule
# governance reads (_graph_read_set); an assigned field outside it is not
# checked. The table-level checks (triggers, rules, isolation) always run.
# Returns the declared types it checked: this row's rules are projected
# through exactly these (_stored_values), never through another row's,
# even when that row is stored in the same table.
# $insert_only is the whole graph's answer (_insert_only_graph), never this
# row's own. $rechecked says that this row's collections are read again after
# the write (recheck_delta_root), so its table may have ordinary triggers.
sub _check_storage {
    my ( $engine, $command, $bound_fields, $read, $insert_only, $rechecked ) =
      @_;
    return {}
      unless $engine->adapter->name eq 'sqlite'
      || $engine->adapter->name eq 'postgresql';
    if ( $engine->adapter->name eq 'postgresql'
        && __PACKAGE__->has_stored_rules( $engine->domain, $command->operation )
      )
    {
        my ($isolation) =
          $engine->adapter->dbh->selectrow_array('SHOW transaction_isolation');
        _pending(
'PostgreSQL rule candidates require READ COMMITTED for fresh protected hydration'
        ) unless $isolation eq 'read committed';
    }
    my %fields = map { ( $_ => 1 ) }
      ( grep { !$read || $read->{$_} } keys %{ $command->assignments } ),
      @{ $bound_fields // [] };
    if ( my $rules = $engine->domain->rules ) {
        for my $stage (qw(candidate transaction evidence)) {
            $fields{ $_->[0] } = 1
              for grep { !$read || $read->{ $_->[0] } }
              @{ $rules->applicable_paths( $stage, $command->operation ) };
        }
    }
    my @unsupported = sort grep {
        exists( $engine->domain->fields->{$_} )
          && lc( $engine->domain->fields->{$_} ) !~
          /\A(?:integer|bigint|decimal|string|text|boolean|date)\z/
    } keys %fields;

    # Only public fields are named: with debug_sql the typed details reach
    # the response body.
    _pending(
        'rule candidates require supported physical scalar types',
        {
            reason              => 'unsupported_type',
            rule_storage_fields => [
                grep {
                    eval { $engine->domain->field_is_public($_) }
                } @unsupported
            ]
        }
    ) if @unsupported;
    my %types = map { ( $_ => lc( $engine->domain->fields->{$_} ) ) }
      grep { exists( $engine->domain->fields->{$_} ) } keys %fields;
    my $ok = eval {
        $engine->adapter->rule_candidate_storage(
            $command, \%types,
            insert_only => $insert_only ? 1 : 0,
            ( $rechecked ? ( rechecked => 1 ) : ( _reuse_checked => 1 ) )
        ) if $engine->adapter->can('rule_candidate_storage');
        $engine->adapter->insert_admission_storage( $command, \%types,
            for_rules => 1 );
        1;
    };

    # A database that refused to answer (a lock or statement timeout) said
    # nothing about the storage: its error is the answer.
    die $@
      if !$ok
      && blessed($@)
      && $@->isa('Selecto::Error')
      && $@->code eq 'query_error'
      && defined( ( $@->details // {} )->{sqlstate} );
    _pending(
'adapter cannot establish trigger-free ordinary storage for required rules',
        { reason => 'storage' }
    ) unless $ok;
    return \%types;
}

# $added says that the row's parent in a graph counts as new. Its key may still
# be that of a row which the host's limits hide, so nothing stored below it is
# looked for: the answer would tell of that row. The write of the parent fails.
sub candidate {
    my ( $class, $engine, $command, $graph_child, $added ) = @_;
    my $values = {};
    my $stored = 0;
    if ( $command->operation eq 'update' || $command->operation eq 'delete' ) {
        _pending('protected scalar candidates require exactly one row')
          unless ( $command->expected_count // 0 ) == 1;
        my $rows = $added ? [] : $class->rows(
            $engine,
            _predicate($command),
            1,
            raw     => 1,
            trusted => [ Selecto::SQL::_host_scope($command) ]
        );
        if ( !@$rows && $graph_child ) {

            # Tell a row that is not there from one that a write-once guard
            # refuses. The row is looked for within the parent and the limits of
            # the host only: what they leave out is not there, whoever owns it.
            my $primary = $engine->domain->primary_key;
            my @keys    = ref($primary) eq 'ARRAY' ? @$primary : ($primary);
            my %keys    = map { $_ => 1 } @keys;
            my @scan    = ( $command->predicate );
            my %identity;
            while (@scan) {
                my $term = pop @scan;
                next unless blessed($term) && $term->isa('Selecto::Expression');
                if ( $term->kind eq 'and' ) {
                    push @scan, @{ $term->arguments->[0] };
                    next;
                }
                next unless $term->kind eq 'eq';
                my ( $field, $value ) = @{ $term->arguments };
                next
                  unless $field->kind eq 'field'
                  && $value->kind eq 'literal'
                  && $keys{ $field->arguments->[0] };
                $identity{ $field->arguments->[0] } = $term;
            }
            if ( @keys && keys(%identity) == @keys ) {
                my $limit = $command->_with( predicate =>
                      Selecto::Expression->all( map { $identity{$_} } @keys ) );
                my $within = $added ? [] : $class->rows(
                    $engine, _predicate($limit), 1,
                    raw     => 1,
                    trusted => [ Selecto::SQL::_host_scope($limit) ]
                );
                Selecto::Error->throw( 'ambiguous_candidate_identity',
                    'child delta identity does not resolve a stored candidate' )
                  unless @$within;
            }
        }
        Selecto::Error->throw( 'cardinality_mismatch',
            'candidate must resolve exactly one governed row' )
          unless @$rows == 1;
        $values = $rows->[0];
        $stored = 1;
    }
    elsif ( $command->operation eq 'upsert' ) {
        _pending(
            'protected upsert rules require a provider-selected stored branch')
          if $class->has_stored_rules( $engine->domain, 'upsert' );
        my $target = $command->metadata->{conflict_target} // [];
        _pending(
            'upsert collection requires an exact declared conflict identity')
          unless @$target;
        my @terms;
        for my $field (@$target) {
            my $value = $command->assignments->{$field};
            $value = $value->arguments->[0]
              if blessed($value)
              && $value->isa('Selecto::Write::Expression')
              && $value->kind eq 'literal';
            _pending('upsert conflict identity must be literal')
              if !defined($value) || ref($value);
            push @terms, Selecto::SQL::_key_comparison( $field, $value );
        }
        my $identity = Selecto::QueryEnforcement::combine(@terms);
        my $scope    = _predicate($command);
        my $all      = $added ? [] : $class->rows(
            $engine, $identity, 1,
            raw     => 1,
            trusted => [$identity]
        );
        my $predicate = Selecto::QueryEnforcement::combine( $scope, @terms );
        my $rows      = $added ? [] : $class->rows(
            $engine, $predicate, 1,
            raw     => 1,
            trusted => [$predicate]
        );
        Selecto::Error->throw( 'cardinality_mismatch',
            'upsert conflict is outside its governed scope' )
          if @$all && !@$rows;
        $stored = @$rows ? 1 : 0;
        $values = $rows->[0] // {};
        my %updates =
          map { $_ => 1 } @{ $command->metadata->{upsert_update_fields} // [] };

        if (@$rows) {
            my $assignments = $command->assignments;
            $command = $command->with_assignments(
                {
                    map  { $_ => $assignments->{$_} }
                    grep { $updates{$_} } keys %$assignments
                }
            );
        }
    }
    for my $field ( keys %{ $command->assignments } ) {
        my $value = $command->assignments->{$field};
        if ( blessed($value) && $value->isa('Selecto::Write::Expression') ) {
            if ( $value->kind eq 'literal' ) { $value = $value->arguments->[0] }
            else                             { delete $values->{$field}; next }
        }
        $values->{$field} = $value;
    }
    return wantarray ? ( $values, $stored ) : $values;
}

sub _at {
    my ( $subject, $path ) = @_;
    for my $field (@$path) {
        return 0 unless ref($subject) eq 'HASH' && exists( $subject->{$field} );
        $subject = $subject->{$field};
    }
    return !( blessed($subject) && !JSON::PP::is_bool($subject) );
}

sub _test_is_presence_absent {
    my ($test) = @_;
    return 0 unless ref($test) eq 'HASH';
    return ( $test->{op} // '' ) eq 'presence.absent' ? 1 : 0;
}

sub _consumed_only_for_absent {
    my ( $rules, $stage, $operation, $action, $written, $col ) = @_;
    my $req = {
        stage     => $stage,
        operation => $operation,
        action    => $action,
        ( ref($written) eq 'HASH' ? ( written_fields => $written ) : () ),
    };
    my $matched = 0;
    for my $binding ( values %{ $rules->{bindings} // {} } ) {
        next unless Selecto::DataRules::_applies( $binding, $req, $rules );
        my $root = $binding->{subject}{path};
        my $uses =
          ( ref($root) eq 'ARRAY' && @$root == 1 && $root->[0] eq $col )
          ? 1
          : 0;
        my $def = $rules->{definitions}{ $binding->{rule}{id} } // {};
        for my $prepared ( $def->{prepared},
            $binding->{prepared_condition} // () )
        {
            next unless defined $prepared;
            for my $dep ( @{ Selecto::RuleTest->dependencies($prepared) } ) {
                if (   ref( $dep->[0] ) eq 'HASH'
                    && $dep->[0]{root}
                    && ( $dep->[1] // '' ) eq $col )
                {
                    $uses = 1;
                }
            }
        }
        next unless $uses;
        $matched = 1;
        return 0
          unless _test_is_presence_absent( $def->{test} )
          && !defined( $binding->{prepared_condition} );
    }
    return $matched;
}

sub evaluate {
    my ( $class, $rules, $stage, $operation, $subject, %options ) = @_;
    my $written = $options{written_fields};
    my $paths =
      $rules->applicable_paths( $stage, $operation, $options{action},
        $written );
    return (
        $options{return_result}
        ? {
            disposition => 'passed',
            values      => $subject,
            outcomes    => [],
            obligations => []
          }
        : $subject
    ) unless @$paths;
    my $consumed =
      $rules->consumed_paths( $stage, $operation, $options{action}, $written );
    my $unknown;
    if ( $stage eq 'input' || $stage eq 'action_input' ) {
        $unknown = grep { _unknown_input( $subject, $_ ) } @$consumed;
        $subject = _clean_input($subject);
    }
    else {
        my $opaque =
          ref( $options{opaque_fields} ) eq 'HASH'
          ? $options{opaque_fields}
          : {};
        my %pk;
        if ( $options{domain} ) {
            my $pk = $options{domain}->primary_key;
            %pk = map { $_ => 1 }
              ( ref($pk) eq 'ARRAY' ? @$pk : defined($pk) ? ($pk) : () );
        }
        $unknown = grep {
            !(
                _known_path( $options{domain}, $subject, $_ )
                || (
                       $operation eq 'insert'
                    && ref($_) eq 'ARRAY'
                    && @$_ == 1
                    && !ref( $_->[0] )
                    && $options{domain}
                    && exists( $options{domain}->fields->{ $_->[0] } )
                    && !$pk{ $_->[0] }
                    && !exists( $subject->{ $_->[0] } )
                    && !$opaque->{ $_->[0] }
                    && _consumed_only_for_absent(
                        $rules,           $stage,   $operation,
                        $options{action}, $written, $_->[0]
                    )
                )
            )
        } @$consumed;
    }
    my $method = $options{test_only} ? '_recheck' : 'evaluate';
    my $auth_tx =
      exists( $options{authoritative_transaction} )
      ? $options{authoritative_transaction}
      : 1;
    my $evaluate = sub {
        $rules->$method(
            stage     => $stage,
            operation => $operation,
            subject   => $subject,
            ( ref($written) eq 'HASH' ? ( written_fields => $written ) : () ),
            (
                $stage eq 'transaction'
                  && $auth_tx ? ( authoritative_stage => 'transaction' )
                : ()
            ),
            (
                defined( $options{action} ) ? ( action => $options{action} )
                : ()
            )
        );
    };
    my $result =
      $options{projected}
      ? Selecto::RuleTest->_with_projected_decimals( $options{domain},
        $subject, $evaluate )
      : $evaluate->();
    Selecto::Error->throw( 'evaluation_limit',
        'rule evaluation exceeds its finite resource budget' )
      if grep { ( $_->{code} // '' ) eq 'evaluation_limit' }
      @{ $result->{outcomes} };
    _pending('consumed input or prospective candidate is unknown') if $unknown;

    if (   $result->{disposition} ne 'passed'
        && $result->{disposition} ne 'not_applicable' )
    {
        _pending()
          if $result->{disposition} eq 'pending'
          || $result->{disposition} eq 'error';
        my ($failure) = grep {
            $_->{disposition} eq 'failed' && $_->{enforcement} eq 'required'
        } @{ $result->{outcomes} };
        my $error = Selecto::Error->new(
            code    => 'data_rule_failed',
            message => 'required domain data rule failed',
            details => {
                rule_code   => $failure->{code},
                path        => $failure->{path},
                outcomes    => $result->{outcomes},
                obligations => $result->{obligations}
            }
        );
        if ( $STORED_FAILURES && $stage ne 'input' && $stage ne 'action_input' )
        {
            push @$STORED_FAILURES, $error;
        }
        else { die $error }
    }
    return $options{return_result} ? $result : $result->{values};
}

sub literal_input {
    my ( $class, $command ) = @_;
    Selecto::Error->throw( 'invalid_write',
        'rule input requires a write command' )
      unless blessed($command) && $command->isa('Selecto::Write::Command');
    my $values = $command->assignments;
    for my $field ( keys %$values ) {
        my $value = $values->{$field};
        $values->{$field} = $value->arguments->[0]
          if blessed($value)
          && $value->isa('Selecto::Write::Expression')
          && $value->kind eq 'literal';
    }
    return $values;
}

sub _unknown_input {
    my ( $value, $path ) = @_;
    return blessed($value) && !JSON::PP::is_bool($value) unless @$path;
    return 1 if blessed($value) && !JSON::PP::is_bool($value);
    my ( $head, @tail ) = @$path;
    if ( ref($head) eq 'HASH' ) {
        return _unknown_value($value) if $head->{complete};
        return 0 unless ref($value) eq 'ARRAY';
        return scalar( grep { _unknown_input( $_, \@tail ) } @$value );
    }
    return 0 unless ref($value) eq 'HASH' && exists $value->{$head};
    return _unknown_input( $value->{$head}, \@tail );
}

sub _unknown_value {
    my ( $value, $active, $depth ) = @_;
    $active //= {};
    $depth  //= 0;
    return 1 if $depth > 64 || blessed($value) && !JSON::PP::is_bool($value);
    return 0 unless ref($value) eq 'ARRAY' || ref($value) eq 'HASH';
    my $id = refaddr($value);
    return 1 if $active->{$id};
    local $active->{$id} = 1;
    return
      scalar( grep { _unknown_value( $_, $active, $depth + 1 ) }
          ref($value) eq 'ARRAY' ? @$value : values %$value );
}

sub _clean_input {
    my $value = shift;
    return undef if blessed($value) && !JSON::PP::is_bool($value);
    return [ map { _clean_input($_) } @$value ] if ref($value) eq 'ARRAY';
    return {
        map  { ( $_ => _clean_input( $value->{$_} ) ) }
        grep { !blessed( $value->{$_} ) || JSON::PP::is_bool( $value->{$_} ) }
          keys %$value
      }
      if ref($value) eq 'HASH';
    return $value;
}

sub _known_path {
    my ( $domain, $value, $path ) = @_;
    return !( blessed($value) && !JSON::PP::is_bool($value) ) unless @$path;
    my ( $head, @tail ) = @$path;
    if ( ref($head) eq 'HASH' ) {
        if ( $head->{each} ) {
            return 1 unless ref($value) eq 'ARRAY';
            return !grep { !_known_path( $domain, $_, \@tail ) } @$value;
        }
        return _complete_rows( $domain, $value );
    }
    return 0 unless ref($value) eq 'HASH' && exists $value->{$head};
    my $edges = $domain ? $domain->writes->{relationships} // {}   : {};
    my $edge  = ref( $edges->{$head} ) eq 'HASH' ? $edges->{$head} : {};
    my $child = $edge->{domain};
    $domain = ref($child) eq 'HASH' ? _relationship_domain($child, $domain) : undef;
    return _known_path( $domain, $value->{$head}, \@tail );
}

sub _relationship_domain {
    require Selecto::Engine;
    return Selecto::Engine::_native_relationship_domain( @_ );
}

sub _complete_rows {
    my ( $domain, $value ) = @_;
    return 0 if blessed($value) && !JSON::PP::is_bool($value);
    return 1 unless $domain && ref($value) eq 'ARRAY';
    for my $row (@$value) {
        next unless ref($row) eq 'HASH';
        return 0 if grep {
            !exists( $row->{$_} )
              || blessed( $row->{$_} )
              && !JSON::PP::is_bool( $row->{$_} )
        } keys %{ $domain->fields };
        for my $name ( keys %{ $domain->writes->{relationships} // {} } ) {
            my $edge = $domain->writes->{relationships}{$name};
            next
              unless ( $edge->{ownership} // '' ) =~
              /\A(?:owned|composition)\z/;
            return 0
              unless exists( $row->{$name} )
              && ref( $edge->{domain} ) eq 'HASH'
              && _complete_rows( _relationship_domain( $edge->{domain}, $domain ),
                $row->{$name} );
        }
    }
    return 1;
}

# Fields outside $read (when given) are unwrapped but not converted or
# refused: nothing in the stored-rule path reads them, and the write itself
# admits their values as it does for a scalar insert. $stored says that the values
# were read from a row and not assigned.
sub _typed_subject {
    my ( $engine, $subject, $read, $stored ) = @_;
    my %values = %$subject;
    for my $field ( keys %values ) {
        my $value = $values{$field};
        if ( blessed($value) && $value->isa('Selecto::Write::Expression') ) {
            if ( $value->kind eq 'literal' ) { $value = $value->arguments->[0] }
            else                             { delete $values{$field}; next }
        }
        $values{$field} = $value;
        next
          unless defined($value) && exists( $engine->domain->fields->{$field} );
        next if $read && !$read->{$field};
        my $type = lc( $engine->domain->fields->{$field} // '' );
        if ( $type eq 'integer' || $type eq 'bigint' ) {
            _pending('integer candidate requires a bounded exact stored scalar')
              unless !ref($value)
              && "$value" =~ /\A[+-]?[0-9]+\z/
              && length("$value") <=
              $engine->limits->get('max_rule_numeric_digits') + 1;
            my $canonical = Selecto::ExactMath::run(
                sub { Math::BigInt->new("$value")->bstr } );
            my $check =
              $stored
              ? \&Selecto::InsertAdmission::_value
              : \&Selecto::InsertAdmission::_candidate_value;
            $check->( 'integer', $canonical, $field );
            $value = 0 + $canonical;
        }
        elsif ( $type eq 'decimal' ) {
            _pending('decimal candidate requires a bounded exact scalar')
              unless !ref($value)
              && "$value" =~
              /\A[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE]([+-]?[0-9]+))?\z/
              && length("$value") <=
              $engine->limits->get('max_rule_numeric_digits') + 2
              && (!defined($1)
                || abs($1) <= $engine->limits->get('max_rule_numeric_digits') );
            $value = Selecto::ExactMath->decimal_text($value);
            if ( $engine->adapter->name eq 'sqlite' ) {
                my ($stored) = $engine->adapter->dbh->selectrow_array(
                    'SELECT CAST(? AS NUMERIC)',
                    undef, $value );
                _pending('SQLite decimal candidate is non-finite')
                  if !defined($stored) || "$stored" =~ /inf|nan/i;

                # Retain the actual native scalar kind. Turning a projected
                # numeric value back into text would make type.is coerce.
                $value = $stored;
            }
        }
        elsif ( $type eq 'boolean' ) {
            _pending('boolean candidate requires a canonical stored scalar')
              unless JSON::PP::is_bool($value)
              || ( !ref($value) && "$value" =~ /\A[01]\z/ );
            $value = $value ? JSON::PP::true : JSON::PP::false;
        }
        elsif ( ( $type eq 'string' || $type eq 'text' ) && !ref($value) ) {
            $value = "$value";
        }
        $values{$field} = $value;
    }
    return \%values;
}

# INPUT consumes submitted assignments before any stored candidate is hydrated.
# All deprecated declarations have already lowered into the canonical rules.
sub prepare_submitted {
    my ( $class, $engine, $command, %options ) = @_;
    my $prepared = $class->_prepare_submitted( $engine, $command, %options );
    return $command
      if Scalar::Util::refaddr($prepared) == Scalar::Util::refaddr($command);
    return $engine->governed_write($prepared);
}

sub _prepare_submitted {
    my ( $class, $engine, $command, %options ) = @_;
    my $assignments = $command->assignments;
    my $rules       = $engine->domain->rules;
    my $has_input   = $rules
      && @{ $rules->applicable_paths( 'input', $command->operation ) };
    my $accepted_input;
    if ( defined( $options{accepted_input} ) ) {
        require Selecto::Write::PortableCommand;
        $accepted_input = Selecto::Write::PortableCommand->_reuse_input(
            $options{accepted_input},
            $engine, $command );
    }
    return $command unless $has_input;
    my $original = $options{input} // $class->literal_input($command);
    my $input    = $original;
    if ( $has_input && !$accepted_input ) {
        $input =
          $class->evaluate( $rules, 'input', $command->operation, $original );
    }
    for my $field ( keys %$assignments ) {
        my $value = $assignments->{$field};
        $assignments->{$field} = $value->arguments->[0]
          if ref($value) eq 'Selecto::Write::Expression'
          && $value->kind eq 'literal';
    }
    for my $field ( keys %$input ) {
        next
          if blessed( $input->{$field} )
          && !JSON::PP::is_bool( $input->{$field} );
        $assignments->{$field} = $input->{$field}
          if !exists( $original->{$field} )
          || _changed( $input->{$field}, $original->{$field} );
    }
    $command = Selecto::Engine::_carry_v3_defaults(
        $command,
        $command->with_assignments(
            $engine->domain->normalize_write_assignments($assignments)
        )
    );
    $engine->_check_input_values($command);
    return $command;
}

# Both persistence paths share stage ordering, scalar conversion and the final
# candidate recheck. Only native execution can project through protected storage;
# a host supplies and owns its complete prospective storage values.
sub _stored_values {
    my ( $class, $engine, $command, $values, %options ) = @_;
    my $rules   = $engine->domain->rules;
    my $project = sub {
        my ($subject) = @_;
        $subject = _typed_subject( $engine, $subject, $options{read} );
        if (   $options{native_projection}
            && $engine->adapter->can('rule_project_subject') )
        {
            _pending(
                'rule projection requires the row\'s checked storage types')
              unless ref( $options{types} ) eq 'HASH';
            $subject = $engine->adapter->rule_project_subject(
                $command,
                $subject, $options{types},
                insert_only    => $options{insert_only} ? 1 : 0,
                _reuse_checked => 1
            );
        }
        return $subject;
    };
    $values = $project->($values);
    return ( $values, [], [] ) unless $rules;
    my %opaque;
    for my $field ( keys %{ $command->assignments } ) {
        my $val = $command->assignments->{$field};
        $opaque{$field} = 1
          if blessed($val)
          && $val->isa('Selecto::Write::Expression')
          && $val->kind ne 'literal';
    }
    my $written;
    if (   $command->operation eq 'update'
        && !$options{reference_only}
        # Archived candidate rules apply to the whole stored candidate,
        # including untouched owned collections. Only v3 has a write mask.
        && !$engine->domain->isa('Selecto::Domain::Publication')
        && $engine->domain->can('as_document')
        && ref( $engine->domain->as_document ) eq 'HASH' )
    {
        my %w = map { $_ => 1 } keys %{ $command->assignments };
        if ( ref( $options{written_relations} ) eq 'ARRAY' ) {
            $w{$_} = 1 for @{ $options{written_relations} };
        }
        $written = \%w;
    }
    my ( @outcomes, @obligations );
    for my $stage (qw(candidate transaction evidence)) {
        next
          unless @{
            $rules->applicable_paths( $stage, $command->operation, undef,
                $written )
          };
        my $result = $class->evaluate(
            $rules, $stage, $command->operation, $values,
            domain                    => $engine->domain,
            projected                 => 1,
            return_result             => 1,
            authoritative_transaction => $options{authoritative_transaction},
            opaque_fields             => \%opaque,
            ( $written ? ( written_fields => $written ) : () ),
        );
        $values = $result->{values};
        push @outcomes,    @{ $result->{outcomes} };
        push @obligations, @{ $result->{obligations} };
    }
    $values = $project->($values);
    if (
        @{
            $rules->applicable_paths( 'candidate', $command->operation, undef,
                $written )
        }
      )
    {
        my $result = $class->evaluate(
            $rules, 'candidate', $command->operation, $values,
            domain        => $engine->domain,
            projected     => 1,
            test_only     => 1,
            return_result => 1,
            opaque_fields => \%opaque,
            ( $written ? ( written_fields => $written ) : () ),
        );
        $values = $result->{values};
        my %final = map { $_->{binding_id} => $_ } @{ $result->{outcomes} };
        @outcomes = map { $final{ $_->{binding_id} } // $_ } @outcomes;
    }
    return ( $values, \@outcomes, \@obligations );
}

sub _normalize {
    my ( $class, $engine, $command, $values, $input, %options ) = @_;
    my $read  = $options{read};
    my $rules = $engine->domain->rules;

    # A row without rules of its own is still read by its ancestors'
    # collection rules and by its edge's unique_by: they see its values as
    # its own table stores them, as a ruled row's are.
    # Nothing is projected for a read anchor (its values are its stored
    # row, read back) or for a row none of whose read values has a checked
    # type (nothing to cast): such a row runs what it ran before rule-less
    # rows were projected, on any storage.
    unless ( $class->has_stored_rules( $engine->domain, $command->operation ) )
    {
        my $subject = _typed_subject( $engine, $values, $read );
        my $types   = $options{types} // {};
        return ( $command, $subject )
          if $options{reference_only}
          || !grep { exists( $types->{$_} ) } keys %$subject;
        my ($stored) = $class->_stored_values(
            $engine, $command, $values,
            native_projection => 1,
            read              => $read,
            types             => $options{types},
            insert_only       => $options{insert_only}
        );
        return ( $command, $stored );
    }
    my $before = Selecto::DataRules::_copy_plain( $values, $engine->limits,
        'evaluation_limit', 'rule subject' );
    ($values) = $class->_stored_values(
        $engine, $command, $values,
        native_projection         => 1,
        authoritative_transaction => 1,
        read                      => $read,
        types                     => $options{types},
        insert_only               => $options{insert_only},
        reference_only            => $options{reference_only},
        (
            ref( $options{written_relations} ) eq 'ARRAY'
            ? ( written_relations => $options{written_relations} )
            : ()
        )
    );

    # A read anchor writes nothing: its rules are checked on its stored row,
    # and its command stays the one empty update it was.
    return ( $command, $values ) if $options{reference_only};
    my $normalized =
      $class->_normalized_command( $engine, $command, $before, $values );
    my $assignments = $normalized->assignments;
    _check_storage( $engine, $normalized, undef, $read, $options{insert_only} )
      unless $normalized->operation eq 'update' && !keys %$assignments;
    return ( $normalized, $values );
}

# Rules may add assignments only through the existing write policy. This is
# shared with host evaluation so normalization never creates a field grant.
sub _normalized_command {
    my ( $class, $engine, $command, $before, $values ) = @_;
    my $assignments = $command->assignments;
    for my $field ( keys %$values ) {
        next unless exists( $engine->domain->fields->{$field} );
        my $changed = !exists( $before->{$field} )
          || _changed( $values->{$field}, $before->{$field} );
        $assignments->{$field} = $values->{$field}
          if exists( $assignments->{$field} ) || $changed;
    }
    return Selecto::Engine::_carry_v3_defaults( $command,
        $command->with_assignments($assignments) );
}

# A value Cpanel::JSON::XS will not encode (a lone surrogate in a string) is
# compared through JSON::PP instead: the comparison never decides the
# answer, which stays the write's own (stored, or the database's refusal).
sub _changed {
    my @encoded = eval {
        map {
            Cpanel::JSON::XS->new->allow_nonref(1)->canonical->encode( [$_] )
        } @_[ 0, 1 ];
    };
    @encoded =
      map { JSON::PP->new->allow_nonref(1)->canonical->encode( [$_] ) }
      @_[ 0, 1 ]
      unless @encoded == 2;
    return $encoded[0] ne $encoded[1];
}

# Native UPSERT owns its branch and physical row. Submitted INSERT attributes
# outside the conflict-update mask must not replace that protected candidate.
# An UPSERT under stored rules needs an adapter that offers protected candidates;
# none does, so the capability check refuses it before anything runs.
sub _govern_upsert {
    my ( $class, $engine, $command, %options ) = @_;
    my $metadata = $command->metadata;
    my @required = @{ $metadata->{required_capabilities} // [] };
    push @required, 'protected_upsert_candidates'
      unless grep { !ref($_) && $_ eq 'protected_upsert_candidates' } @required;
    $engine->preflight_write(
        $command->with_metadata(
            { %$metadata, required_capabilities => \@required }
        )
    );
    _pending('protected upsert candidates are unavailable');
}

sub govern {
    my ( $class, @args ) = @_;
    return $class->_with_stored_failure_deferral(
        sub { $class->_govern(@args) } );
}

sub _is_v3_domain {
    my ($domain) = @_;
    return $domain
      && !$domain->isa('Selecto::Domain::Publication')
      && $domain->can('as_document')
      && ref( $domain->as_document ) eq 'HASH' ? 1 : 0;
}

sub _column_without_db_default {
    my ( $engine, $col ) = @_;
    my $adapter = $engine->adapter;
    return 0 unless $adapter && $adapter->can('dbh') && $adapter->dbh;
    my $table = $engine->domain->table;
    if ( $adapter->name eq 'sqlite' ) {
        my $rows = eval {
            $adapter->dbh->selectall_arrayref(
                'PRAGMA main.table_xinfo(' . $adapter->quote_identifier($table) . ')',
                { Slice => {} }
            );
        };
        return 0 unless ref($rows) eq 'ARRAY';
        my ($info) = grep { ( $_->{name} // '' ) eq $col } @$rows;
        return 0 unless $info;
        return ( !defined( $info->{dflt_value} ) && !$info->{hidden} ) ? 1 : 0;
    }
    if ( $adapter->name eq 'postgresql' ) {
        my $row = eval {
            $adapter->dbh->selectrow_arrayref(
                'SELECT a.atthasdef, a.attgenerated FROM pg_catalog.pg_attribute a '
                  . 'JOIN pg_catalog.pg_class c ON c.oid = a.attrelid '
                  . 'WHERE c.oid = to_regclass(?) AND a.attname = ? AND a.attnum > 0 AND NOT a.attisdropped',
                undef, $table, $col
            );
        };
        return 0 unless ref($row) eq 'ARRAY';
        return ( !$row->[0] && ( $row->[1] // '' ) eq '' ) ? 1 : 0;
    }
    return 0;
}

sub _govern {
    my ( $class, $engine, $command, %options ) = @_;
    return $command
      unless $class->has_rules( $engine->domain, $command->operation );
    $command =
      $class->prepare_submitted( $engine, $command, input => $options{input} )
      unless $options{input_prepared};
    return $command
      unless $class->has_stored_rules( $engine->domain, $command->operation );
    local $HYDRATION = $HYDRATION // { loaded => 0 };

    my $domain        = $engine->domain;
    my $rules         = $domain->rules;
    my $is_v3         = _is_v3_domain($domain);
    my $relationships = $domain->writes->{relationships} // {};
    my @rel_paths     = map {
        my $stage = $_;
        grep { exists( $relationships->{ $_->[0] } ) } @{
            $rules->applicable_paths( $stage, $command->operation )
        }
    } qw(candidate transaction evidence);

    if ( $is_v3 && $command->operation eq 'update' && !@rel_paths ) {
        my $written = { map { $_ => 1 } keys %{ $command->assignments } };
        my @cand = @{ $rules->applicable_paths( 'candidate',   'update', undef, $written ) };
        my @tx   = @{ $rules->applicable_paths( 'transaction', 'update', undef, $written ) };
        my @ev   = @{ $rules->applicable_paths( 'evidence',    'update', undef, $written ) };
        return $command unless @cand || @tx || @ev;

        if (   ( $command->expected_count // 1 ) > 1
            && !@tx
            && !@ev )
        {
            my $consumed = $rules->consumed_paths( 'candidate', 'update', undef, $written );
            my $assign   = $command->assignments;
            my $all_literal = @$consumed > 0;
            my %read_set;
            for my $p (@$consumed) {
                if (   ref($p) ne 'ARRAY'
                    || @$p != 1
                    || ref( $p->[0] )
                    || !exists( $assign->{ $p->[0] } ) )
                {
                    $all_literal = 0;
                    last;
                }
                my $v = $assign->{ $p->[0] };
                if (   blessed($v)
                    && $v->isa('Selecto::Write::Expression')
                    && $v->kind ne 'literal' )
                {
                    $all_literal = 0;
                    last;
                }
                $read_set{ $p->[0] } = 1;
            }
            if ($all_literal) {
                my $types = _check_storage( $engine, $command, undef, \%read_set );
                my %vals;
                for my $field ( keys %read_set ) {
                    my $v = $assign->{$field};
                    $v = $v->arguments->[0]
                      if blessed($v)
                      && $v->isa('Selecto::Write::Expression')
                      && $v->kind eq 'literal';
                    $vals{$field} = $v;
                }
                my ($normalized) = $class->_normalize(
                    $engine, $command, \%vals, $options{input},
                    types => $types,
                    read  => \%read_set,
                );
                return $engine->governed_write($normalized);
            }
        }
    }

    my $types = _check_storage( $engine, $command );
    return $class->_govern_upsert( $engine, $command, %options )
      if $command->operation eq 'upsert';
    _pending(
'host-persisted relationship rules must be evaluated via evaluate_host_candidate'
      )
      if grep { _is_host_persisted( $relationships->{ $_->[0] } ) } @rel_paths;

    if (@rel_paths) {
        my ( $graph, $contexts ) = $engine->_prepared_graph(
            Selecto::Write::Graph->new(
                nodes => [ { id => 'root', command => $command } ]
            ),
            submitted_prepared => 1
        );
        $contexts->{root}{rule_input} = $options{input}
          if defined $options{input};
        return $class->admit_graph( $engine, $graph, $contexts )
          ->nodes->[0]{command};
    }
    my $values = $class->candidate( $engine, $command );
    if ( $is_v3 && $command->operation eq 'insert' ) {
        my $v3_cols = ( $domain->as_document->{source} // {} )->{columns} // {};
        my $pks     = $domain->primary_keys;
        my %pk      = map { $_ => 1 } @$pks;
        for my $stage (qw(candidate transaction evidence)) {
            for my $p ( @{ $rules->consumed_paths( $stage, 'insert' ) } ) {
                next unless ref($p) eq 'ARRAY' && @$p == 1 && !ref( $p->[0] );
                my $col = $p->[0];
                next if exists( $values->{$col} ) || $pk{$col};
                my $cspec = ref( $v3_cols->{$col} ) eq 'HASH' ? $v3_cols->{$col} : {};
                next
                  if exists( $cspec->{default} )
                  || exists( $cspec->{value_from} )
                  || ref( $cspec->{computed} ) eq 'HASH'
                  || _consumed_only_for_absent(
                    $rules, $stage, 'insert', undef, undef, $col
                  );
                $values->{$col} = undef
                  if _column_without_db_default( $engine, $col );
            }
        }
    }
    my ($normalized) = $class->_normalize(
        $engine, $command, $values, $options{input},
        types => $types,
    );
    return $engine->governed_write($normalized);
}

sub _key {
    my ( $domain, $fields, $values ) = @_;
    _pending('collection identity is incomplete') if grep {
             !exists( $values->{$_} )
          || !defined( $values->{$_} )
          || ref( $values->{$_} )
    } @$fields;
    return Cpanel::JSON::XS->new->allow_nonref(1)->canonical->encode(
        [
            map {
                my $value = $values->{$_};
                if ( ( $domain->fields->{$_} // '' ) =~
                    /\A(?:integer|bigint)\z/ )
                {
                    _pending('collection identity must retain exact integers')
                      unless "$value" =~ /\A[+-]?[0-9]+\z/;
                    +{
                        integer => Selecto::ExactMath::run(
                            sub { Math::BigInt->new("$value")->bstr }
                        )
                    };
                }
                else { +{ string => "$value" } }
            } @$fields
        ]
    );
}

# The fields of one graph row that its stored-rule governance reads, or
# undef for every field (the check a scalar write under stored rules gets).
# Only a row inserted from the request is narrowed, and only when its own
# domain has no stored rules for insert. Its candidate is then read by:
# the ownership binding (bindings); a parent rule that reads into the
# collection (any consumed path of any ancestor that is not one of that
# ancestor's own fields widens the set to every field); the collection checks of its edge
# (identity_fields or the primary key, unique_by); the conflict targets of the
# upserts of its table in the graph (met); and its own collections,
# through each one's owner key (parent_key or the primary key). Nothing else
# in this path reads the row: its own rule stages are empty, so no
# normalizer, candidate, transaction or evidence rule runs on it.
sub _graph_read_set {
    my ( $class,  %a )       = @_;
    my ( $engine, $command ) = @a{qw(engine command)};
    return unless $command->operation eq 'insert';
    return if $class->has_rules( $engine->domain, 'insert' );
    my $domain = $engine->domain;
    my %read   = map { ( $_->{field} => 1 ) } @{ $a{bindings} // [] };
    $read{$_} = 1 for keys %{ $a{met} // {} };
    if ( defined $a{edge_name} ) {
        return
          unless ref( $a{ancestors} ) eq 'ARRAY' && @{ $a{ancestors} };
        for my $ancestor ( @{ $a{ancestors} } ) {
            my ( $parent_engine, $parent_command ) = @$ancestor;
            return unless $parent_engine && $parent_command;
            my $rules  = $parent_engine->domain->rules or next;
            my $fields = $parent_engine->domain->fields;
            for my $stage (qw(input candidate transaction evidence)) {
                for my $path (
                    @{
                        $rules->consumed_paths( $stage,
                            $parent_command->operation )
                    }
                  )
                {
                    my $first = ref($path) eq 'ARRAY' ? $path->[0] : undef;
                    return
                         if !defined($first)
                      || ref($first)
                      || !exists( $fields->{$first} );
                }
            }
        }
        my $edge = $a{edge};
        return unless ref($edge) eq 'HASH';
        my $identity = $edge->{identity_fields} // [ $domain->primary_key ];
        for my $field ( ref($identity) eq 'ARRAY' ? @$identity : $identity ) {
            return unless defined($field) && !ref($field);
            $read{$field} = 1;
        }
        my $groups = ( $edge->{write} // {} )->{unique_by}
          // $edge->{unique_by} // [];
        return unless ref($groups) eq 'ARRAY';
        for my $group (@$groups) {
            return unless ref($group) eq 'ARRAY';
            for my $field (@$group) {
                return unless defined($field) && !ref($field);
                $read{$field} = 1;
            }
        }
    }
    for my $spec ( values %{ $a{relationships} // {} } ) {
        next unless ref($spec) eq 'HASH';
        my $key = $spec->{parent_key} // $domain->primary_key;
        return unless defined($key) && !ref($key);
        $read{$key} = 1;
    }
    return \%read;
}

# Whether every statement this graph will run inserts a new row: each node,
# at any depth, is a plain insert (not an upsert, whichever branch it would
# take; a read anchor is an update by construction, Selecto::Write::Graph),
# and no owned set will delete omitted rows.
# Answered once for the whole graph before any node is checked, because one
# update or delete anywhere can fire a referential action into the table of
# a node that only inserts. (A scalar write or batch member whose rules read a
# collection is admitted as a one-node graph too, but only after _govern has
# made the full storage check, referential actions included.)
sub _insert_only_graph {
    my ($graph) = @_;
    return 0 if @{ $graph->owned_sets };
    return 0
      if grep { $_->{command}->operation ne 'insert' } @{ $graph->nodes };
    return 1;
}

# Every row was checked against what is stored before the graph. An upsert that
# would find the row that another node writes or removes was checked against
# the wrong row, whichever of the two runs first.
sub _refuse_meeting_upserts {
    my ( $nodes, $engines, $values ) = @_;
    my ( %tables, %checked );
    push @{ $tables{ $engines->{ $_->{id} }->domain->table } }, $_
      for grep { !$_->{reference_only} } @$nodes;
    for my $table ( sort keys %tables ) {
        for my $upsert ( grep { $_->{command}->operation eq 'upsert' }
            @{ $tables{$table} } )
        {
            my $domain = $engines->{ $upsert->{id} }->domain;
            for my $fields ( $upsert->{command}->metadata->{conflict_target}
                // [],
                [ $domain->primary_key ] )
            {
                my $rows = $checked{$table}{ join "\0",
                    map { ref($_) ? @$_ : $_ } @$fields } //= do {
                    my %rows;
                    for my $node ( @{ $tables{$table} } ) {
                        my $key = _met_key( $domain, $fields, $node, $values );
                        $rows{$key}++ if defined $key;
                    }
                    \%rows;
                    };
                my $key = _met_key( $domain, $fields, $upsert, $values )
                  // next;
                _pending(
                    'an upsert would meet the row of another node of its graph')
                  if $rows->{$key} > 1;
            }
        }
    }
    return;
}

# The values of these fields in the row of a node, or undef if one is unknown or
# NULL. The generated key of a new parent is known by the parent itself.
sub _met_key {
    my ( $domain, $fields, $node, $values ) = @_;
    my %row = %{ $values->{ $node->{id} } // {} };
    my @key;
    for my $field ( map { ref($_) eq 'ARRAY' ? @$_ : $_ } @$fields ) {
        if ( !defined( $row{$field} ) ) {
            my ($binding) =
              grep { $_->{field} eq $field } @{ $node->{bindings} // [] };
            return unless $binding;
            push @key, "new $binding->{from}";
            next;
        }
        push @key, 'is ' . _key( $domain, [$field], \%row );
    }
    return @key
      ? Cpanel::JSON::XS->new->allow_nonref(1)->canonical->encode( \@key )
      : undef;
}

# Only a direct, single-key update with one owned child is decidable here.
# Check the two scoped identities under the same row locks as candidate().
# Never hydrate a collection or treat a matching pair as admission.
sub _reject_missing_child {
    my ( $class, $root, $graph, $contexts ) = @_;
    my @nodes = @{ $graph->nodes };
    return unless @nodes == 2 && !@{ $graph->owned_sets };
    my ( $parent, $child ) = @nodes;
    return unless @{ $child->{bindings} } == 1;
    my $link = $child->{bindings}[0];
    return unless $link->{from} eq $parent->{id};
    my @engines;
    for my $n (@nodes) {
        my $command = $n->{command};
        return if $n->{reference_only} || $command->operation ne 'update';
        return unless ( $command->expected_count // 0 ) == 1;
        my $domain = $contexts->{ $n->{id} }{domain} or return;
        my $key = $domain->primary_key;
        return if !defined $key || ref($key);
        my $term = $command->predicate or return;
        return unless $term->kind eq 'eq';
        my ( $field, $value ) = @{ $term->arguments };
        return unless $field->kind eq 'field' && $field->arguments->[0] eq $key
          && $value->kind eq 'literal' && defined $value->arguments->[0];
        push @engines, $root->_graph_engine($domain);
    }
    my $key = $engines[0]->domain->primary_key;
    return unless $link->{key} eq $key;
    my $command = $parent->{command};
    my $rows = $class->rows(
        $engines[0], _predicate($command), 1,
        raw => 1, trusted => [ Selecto::SQL::_host_scope($command) ]
    );
    return unless @$rows == 1 && defined $rows->[0]{$key};
    my $owner = $rows->[0];
    $command = $child->{command};
    my $scope = Selecto::QueryEnforcement::combine(
        $command->scope_predicate,
        Selecto::SQL::_key_comparison( $link->{field}, $owner->{$key} ),
        Selecto::SQL::_fixed_limits($child),
        Selecto::Write::ParentTenant->scope(
            [ Selecto::Write::ParentTenant->of($command) ], $owner
        ),
        map { Selecto::SQL::_graph_comparison( $_, $owner->{ $_->{key} } ) }
          @{ $child->{comparisons} // [] }
    );
    $class->candidate( $engines[1], $command->with_scope_predicate($scope), 1 );
}

sub admit_graph {
    my ( $class, @args ) = @_;
    return $class->_with_stored_failure_deferral(
        sub { $class->_admit_graph(@args) } );
}

sub _admit_graph {
    my ( $class, $root, $graph, $contexts, %options ) = @_;
    my $insert_only = _insert_only_graph($graph);
    my $delta_root  = $options{delta_root};
    local $HYDRATION = $HYDRATION // { loaded => 0 };
    my @nodes = @{ $graph->nodes };
    my %nodes = map { ( $_->{id} => $_ ) } @nodes;
    my %engines =
      map { ( $_ => $root->_graph_engine( $contexts->{$_}{domain} ) ) }
      keys %$contexts;
    my ( %children, %edges, %edge_names, %sets, %values );

    for my $node ( @nodes[ 1 .. $#nodes ] ) {
        _pending('protected graph candidates require one ownership binding')
          unless @{ $node->{bindings} } == 1;
        my $binding       = $node->{bindings}[0];
        my $relationships = $contexts->{ $binding->{from} }{relationships};
        my @names         = grep {
            my $edge = $relationships->{$_};
            ref($edge) eq 'HASH'
              && ( $edge->{parent_key}
                // $contexts->{ $binding->{from} }{primary_key} ) eq
              $binding->{key}
              && ( $edge->{child_key} // $edge->{foreign_key} // '' ) eq
              $binding->{field}
              && ref( $edge->{domain} ) eq 'HASH'
              && ( $edge->{domain}{source}{source_table}
                // $edge->{domain}{table} // '' ) eq $node->{command}->relation
        } keys %{ $relationships // {} };
        if ( @names > 1 ) {
            my $named =
              eval { $node->{command}->metadata->{nested_graph}{relationship}; };
            @names = grep { $_ eq $named } @names
              if defined($named) && !ref($named);
        }
        _pending('candidate edge must resolve one declared relationship')
          unless @names == 1;
        $edges{ $node->{id} }      = $relationships->{ $names[0] };
        $edge_names{ $node->{id} } = $names[0];
        push @{ $children{ $binding->{from} }{ $names[0] } }, $node->{id};
    }
    $sets{ $_->{parent} }{ $_->{relationship} } = $_
      for @{ $graph->owned_sets };

    # The fields by which an upsert finds a row: its table's other rows are
    # compared by them (_refuse_meeting_upserts).
    my %met;
    for my $node ( grep { $_->{command}->operation eq 'upsert' } @nodes ) {
        my $domain = $engines{ $node->{id} }->domain;
        $met{ $domain->table }{$_} = 1
          for @{ $node->{command}->metadata->{conflict_target} // [] };
    }
    my $walk;
    $walk = sub {
        my ( $id, $owner, $added, $parent ) = @_;
        my $node    = $nodes{$id};
        my $command = $node->{command};
        my ( $candidate_scope, $held );
        if ( @{ $node->{bindings} } ) {
            my $binding = $node->{bindings}[0];
            if ( defined($owner) ) {
                $held = Selecto::QueryEnforcement::combine(
                    $command->scope_predicate,
                    Selecto::SQL::_key_comparison( $binding->{field}, $owner )
                );
                my $scope = Selecto::QueryEnforcement::combine(
                    $held,
                    $command->operation =~ /\A(?:update|delete)\z/
                    ? (
                        Selecto::SQL::_fixed_limits($node),
                        Selecto::Write::ParentTenant->scope(
                            [ Selecto::Write::ParentTenant->of($command) ],
                            $parent
                        ),
                        map {
                            Selecto::SQL::_graph_comparison( $_,
                                $parent->{ $_->{key} } )
                        } @{ $node->{comparisons} // [] }
                      )
                    : ()
                );
                if ( $command->operation eq 'upsert' ) {
                    $candidate_scope = $scope;
                }
                else { $command = $command->with_scope_predicate($scope) }
                $command = $command->with_assignments(
                    { %{ $command->assignments }, $binding->{field} => $owner }
                  )
                  if $command->operation eq 'insert'
                  || $command->operation eq 'upsert';
            }
            elsif ($command->operation ne 'insert'
                && $command->operation ne 'upsert' )
            {
                _pending('stored child requires a stored parent key');
            }
        }
        my $engine = $engines{$id};
        my @ancestors;
        for ( my $at = $node ; @{ $at->{bindings} // [] } ; ) {
            my $from = $at->{bindings}[0]{from};
            $at = $nodes{$from} or do { @ancestors = (); last };
            push @ancestors, [ $engines{$from}, $at->{command} ];
            if ( @ancestors > @nodes ) { @ancestors = (); last }
        }
        my $read = $class->_graph_read_set(
            engine        => $engine,
            command       => $command,
            bindings      => $node->{bindings},
            relationships => $contexts->{$id}{relationships},
            met           => $met{ $engine->domain->table },
            edge          => $edges{$id},
            edge_name     => $edge_names{$id},
            ancestors     => \@ancestors,
        );

        # The written root of a child delta has no stored rules, so only its
        # collections' owner keys are read from it.
        my $rechecked = $delta_root && $id eq $nodes[0]{id};
        $read = {
            map {
                ( ( $_->{parent_key} // $engine->domain->primary_key ) => 1 )
            } grep { ref($_) eq 'HASH' }
              values %{ $contexts->{$id}{relationships} // {} }
          }
          if $rechecked;

        # This node's own checked types; a reference-only node projects
        # nothing through stored types.
        my $types = {};
        $types = _at_graph_node(
            $id,
            sub {
                _check_storage(
                    $engine,
                    $command,
                    [ map { $_->{field} } @{ $node->{bindings} } ],
                    $read,
                    $insert_only,
                    $rechecked && $engine->adapter->name eq 'postgresql'
                );
            }
        ) // {}
          unless $node->{reference_only};
        my $candidate_command =
            $candidate_scope
          ? $command->with_scope_predicate($candidate_scope)
          : $command;
        if (   $command->operation eq 'upsert'
            && @{ $node->{bindings} }
            && !defined($owner) )
        {
            my $field  = $node->{bindings}[0]{field};
            my $target = $command->metadata->{conflict_target} // [];
            _pending(
'generated-owner upserts require an owner-scoped conflict identity'
            ) unless grep { $_ eq $field } @$target;
            _pending(
'generated-owner upsert rules require a protected branch provider'
            ) if $class->has_stored_rules( $engine->domain, 'upsert' );

          # The parent's new generated key cannot name an existing owned row.
          # Only this owner-scoped conflict key establishes an insert candidate.
            $candidate_command = $command->_with( operation => 'insert' );
        }
        my ( $candidate, $stored ) =
          $class->candidate( $engine, $candidate_command,
            scalar @{ $node->{bindings} }, $added );
        my $relationships = $contexts->{$id}{relationships} // {};
        my %names         = map { ( $_ => 1 ) } keys %{ $children{$id} // {} },
          keys %{ $sets{$id} // {} };
        if ( my $rules = $engine->domain->rules ) {
            for my $stage (qw(candidate transaction evidence)) {
                $names{ $_->[0] } = 1
                  for grep { exists( $relationships->{ $_->[0] } ) }
                  @{ $rules->applicable_paths( $stage, $command->operation ) };
            }
        }
        for my $name ( keys %$relationships ) {
            $names{$name} = 1
              if Selecto::Write::Policy->has_collection_flags(
                { $name => $relationships->{$name} } );
        }
        %names = () if $command->operation eq 'delete';

        for my $name ( sort keys %names ) {
            my $edge = $relationships->{$name};

            # A relationship named like a field of this row: the key in the
            # candidate belongs to the field. A graph that sends rows through
            # such a relationship cannot be governed under that key, so it is
            # refused; one that sends none still has its collection (stored
            # rows, or none) checked below, without replacing the field.
            my $collides = exists $engine->domain->fields->{$name};
            _pending(
'a relationship named like a field of its row cannot carry graph rows'
              )
              if $collides
              && ( @{ $children{$id}{$name} // [] } || $sets{$id}{$name} );
            _pending(
'host-persisted relationship rules must be evaluated via evaluate_host_candidate'
            ) if _is_host_persisted($edge);
            _pending('collection rules require an authored child domain')
              unless ref( $edge->{domain} ) eq 'HASH';
            my $domain = _relationship_domain( $edge->{domain}, $engine->domain );

            # The stored children count as a write of this graph would reach
            # them: under every limit that the host has put on their parents.
            local $root->{_graph_limit} = $contexts->{$id}{limit};
            my $child_engine = $root->_graph_engine($domain);
            my $parent_key   = $edge->{parent_key}
              // $engine->domain->primary_key;
            my $child_key = $edge->{child_key} // $edge->{foreign_key};
            _pending('stored collection ownership key cannot be reassigned')
              if $command->operation ne 'insert'
              && $command->operation ne 'upsert'
              && exists( $command->assignments->{$parent_key} );
            $root->adapter->ownership_storage(
                $engine->domain->table, $parent_key,
                $domain->table,         $child_key
            ) if $root->adapter->can('ownership_storage');
            my $owner_value = $candidate->{$parent_key};
            $delta_root->{owners}{$name} = $owner_value if $rechecked;
            my $final = [];

            if ($stored) {
                _pending('stored collection requires its exact parent key')
                  unless defined $owner_value;
                my $limits =
                  _collection_limits( $root, $contexts->{$id}{domain},
                    $name, $edge, $domain, $candidate );
                $delta_root->{limits}{$name} = $limits if $rechecked;
                $final = $class->_stored_collection( $root, $child_engine,
                    $name, $edge, $owner_value, $limits );
            }
            my $identity = $edge->{identity_fields} // [ $domain->primary_key ];
            _pending('collection identity must be ordered stored fields')
              unless ref($identity) eq 'ARRAY'
              && @$identity
              && !grep {
                    !exists( $domain->fields->{$_} )
                  || ref( $domain->_field_metadata_view($_)->{computed} ) eq
                  'HASH'
              } @$identity;
            my ( @kept, %touched );
            for my $child_id ( @{ $children{$id}{$name} // [] } ) {
                my $child_values =
                  $walk->( $child_id, $owner_value, !$stored, $candidate );
                my $child_command = $nodes{$child_id}{command};
                my $has_identity  = !grep {
                         !exists( $child_values->{$_} )
                      || !defined( $child_values->{$_} )
                } @$identity;
                my $key =
                  $has_identity
                  ? _key( $domain, $identity, $child_values )
                  : undef;
                if ( $child_command->operation eq 'upsert' ) {
                    my $target = $child_command->metadata->{conflict_target};
                    my $conflict_values =
                         !defined($owner_value)
                      && !$stored
                      ? { %$child_values, $child_key => 0 }
                      : $child_values;
                    my $conflict_key =
                      _key( $domain, $target, $conflict_values );
                    Selecto::Error->throw( 'invalid_write_graph',
                        'collection delta addresses an identity more than once'
                    ) if $touched{ 'conflict:' . $conflict_key }++;
                }
                my $upsert_new =
                  $child_command->operation eq 'upsert' && !grep {
                    my $row = $_;
                    $has_identity
                      && !(
                        grep { !exists( $row->{$_} ) || !defined( $row->{$_} ) }
                        @$identity
                      )
                      && _key( $domain, $identity, $row ) eq $key
                  } @$final;
                if ( $child_command->operation eq 'insert' || $upsert_new ) {
                    Selecto::Error->throw( 'invalid_write_graph',
                        'collection delta addresses an identity more than once'
                    ) if defined($key) && $touched{$key}++;
                    push @$final, $child_values;
                    push @kept,   $child_values;
                    next;
                }
                $key //= _key( $domain, $identity, $child_values );
                Selecto::Error->throw( 'invalid_write_graph',
                    'collection delta addresses an identity more than once' )
                  if $touched{$key}++;
                my @positions = grep {
                    my $row = $final->[$_];
                    !(
                        grep { !exists( $row->{$_} ) || !defined( $row->{$_} ) }
                        @$identity
                      )
                    && _key( $domain, $identity, $row ) eq $key
                } 0 .. $#$final;
                Selecto::Error->throw( 'cardinality_mismatch',
                    'child candidate is not in its governed owner collection' )
                  unless @positions == 1;
                if ( $child_command->operation eq 'delete' ) {
                    splice @$final, $positions[0], 1;
                }
                else {
                    $final->[ $positions[0] ] = $child_values;
                    push @kept, $child_values;
                }
            }
            if ( $sets{$id}{$name} ) {
                my %keep =
                  map { ( _key( $domain, $identity, $_ ) => 1 ) } grep {
                    my $row = $_;
                    !grep { !exists( $row->{$_} ) || !defined( $row->{$_} ) }
                      @$identity
                  } @kept;
                for my $omitted (@$final) {
                    next if grep {
                        !exists( $omitted->{$_} ) || !defined( $omitted->{$_} )
                    } @$identity;
                    next if $keep{ _key( $domain, $identity, $omitted ) };
                    my $deletion = $child_engine->governed_write(
                        Selecto::Write::Command->new(
                            operation => 'delete',
                            relation  => $domain->table,
                            predicate => Selecto::Expression->all(
                                map {
                                    Selecto::Expression->eq( $_,
                                        $omitted->{$_} )
                                } @$identity
                            )
                        )
                    );
                    $class->govern( $child_engine, $deletion );
                }
                $final = \@kept;
            }
            _pending('final candidate collection exceeds its bound')
              if @$final > 1000;
            my $flag_rows = $final;
            if ( !defined($owner_value) && !$stored ) {
                $flag_rows = [ map { +{ %$_, $child_key => 0 } } @$final ];
            }
            Selecto::Write::Policy->collection( $edge, $flag_rows, $domain );
            $candidate->{$name} = $final unless $collides;
        }
        my %mod_tables = map { ( $engines{ $_->{id} }->domain->table => 1 ) }
          grep { !$_->{reference_only} && $_->{id} ne $id } @nodes;
        my @written_rels = grep {
            my $rel  = $_;
            my $edge = $relationships->{$rel};
            my $ctbl =
              ref($edge) eq 'HASH' && ref( $edge->{domain} ) eq 'HASH'
              ? ( $edge->{domain}{source}{source_table}
                  // $edge->{domain}{table} // '' )
              : '';
            exists( $children{$id}{$rel} )
              || exists( $sets{$id}{$rel} )
              || ( $ctbl ne '' && $mod_tables{$ctbl} );
        } sort keys %$relationships;
        my ( $normalized, $result ) = _at_graph_node(
            $id,
            sub {
                $class->_normalize(
                    $engine, $command, $candidate,
                    $contexts->{$id}{rule_input},
                    read              => $read,
                    types             => $types,
                    reference_only    => $node->{reference_only},
                    insert_only       => $insert_only,
                    written_relations => \@written_rels
                );
            }
        );
        for my $name ( keys %names ) {
            my $key = $relationships->{$name}{parent_key}
              // $engine->domain->primary_key;
            _pending('normalizers cannot change collection ownership keys')
              if exists( $candidate->{$key} )
              && exists( $result->{$key} )
              && _changed( $candidate->{$key}, $result->{$key} );
        }
        my $assignments = $normalized->assignments;
        for my $binding ( @{ $node->{bindings} } ) {
            _pending('normalizers cannot change generated ownership bindings')
              if defined($owner)
              && exists( $assignments->{ $binding->{field} } )
              && ( !defined( $assignments->{ $binding->{field} } )
                || "$assignments->{$binding->{field}}" ne "$owner" );
            delete $assignments->{ $binding->{field} };
        }
        $normalized = $normalized->with_assignments($assignments);

# The graph compares the parent's key, and what the association asks, in the
# child's own statement; it checks the association on the written row by itself.
# DuckDB cannot check a scope on a written row, so for it the key is no scope too.
        $normalized = $normalized->with_scope_predicate(
              $root->adapter->name eq 'duckdb'
            ? $node->{command}->scope_predicate
            : $held
          )
          if @{ $node->{bindings} }
          && ( $root->adapter->name eq 'duckdb'
            || $held && $command->operation =~ /\A(?:update|delete)\z/ );
        $node->{command} = $normalized;
        $values{$id} = $result;
        return $result;
    };
    $walk->( $nodes[0]{id}, undef );
    _refuse_meeting_upserts( \@nodes, \%engines, \%values );

# Re-run domain governance after every normalizer, including trusted tenant checks.
    for my $node (@nodes) {
        my $metadata  = $node->{command}->metadata;
        my $returning = $graph->public_returning( $node->{id} );
        if ( defined $returning ) { $metadata->{returning} = $returning }
        else                      { delete $metadata->{returning} }
        $node->{command} = $node->{command}->with_metadata($metadata);
    }
    my ($prepared) = $root->_prepared_graph(
        Selecto::Write::Graph->new(
            nodes      => \@nodes,
            owned_sets => $graph->owned_sets
        ),
        submitted_prepared => 1
    );
    return $prepared;
}

# What a collection asks of its rows, for this parent: the tenant of the parent's row,
# and what the association asks. A row that it leaves out is not counted.
sub _collection_limits {
    my ( $root, $owner, $name, $edge, $child, $parent ) = @_;
    my $limits = $root->_association_limits(
        $owner, $name, $child,
        $edge->{parent_key} // $owner->primary_key,
        $edge->{child_key}  // $edge->{foreign_key},
        relationship => $name
    );
    return Selecto::QueryEnforcement::combine(
        Selecto::Write::ParentTenant->scope(
            [ $root->_parent_tenants( $owner, $child ) ], $parent
        ),
        $limits ? $limits->{read} : (),
        map { Selecto::SQL::_graph_comparison( $_, $parent->{ $_->{key} } ) }
          @{ $limits ? $limits->{comparisons} : [] }
    );
}

# Every stored child row of one owner, as a write of this engine reaches them.
sub _stored_collection {
    my ( $class, $root, $child_engine, $name, $edge, $owner_value, $limits ) =
      @_;
    my $maximum = $edge->{max_rows} // 1000;
    _pending('candidate collection limit must be bounded')
      unless !ref($maximum)
      && "$maximum" =~ /\A[1-9][0-9]*\z/
      && $maximum <= 1000;
    my $predicate = Selecto::QueryEnforcement::combine(
        Selecto::SQL::_key_comparison(
            $edge->{child_key} // $edge->{foreign_key}, $owner_value
        ),
        $limits,
        $root->_stored_child_conditions( $child_engine, relationship => $name )
    );
    return $class->rows( $child_engine, $predicate, $maximum,
        trusted => [$predicate] );
}

# The root of a child delta may have ordinary triggers, which can do more than
# the candidate check foresaw. Runs after the graph's writes and before its
# transaction ends: the root must keep its owner keys, and each collection
# with declared bounds must satisfy them as it is now stored. A failure rolls
# everything back.
sub recheck_delta_root {
    my ( $class, $root, $contexts, $id, $delta_root, $result ) = @_;
    local $HYDRATION = { loaded => 0 };
    my $context = $contexts->{$id};
    my $values  = $result->nodes->{$id}->values;
    my $primary = $root->domain->primary_key;
    for my $name ( sort keys %{ $delta_root->{owners} // {} } ) {
        my $edge  = $context->{relationships}{$name};
        my $owner = $delta_root->{owners}{$name};
        my $key   = $edge->{parent_key} // $primary;
        _pending('a trigger changed the owner key of a written collection')
          if exists( $values->{$key} )
          && ( !defined( $values->{$key} ) || "$values->{$key}" ne "$owner" );
        next
          unless Selecto::Write::Policy->has_collection_flags(
            { $name => $edge } );
        local $root->{_graph_limit} = $context->{limit};
        my $domain = _relationship_domain( $edge->{domain}, $root->domain );
        Selecto::Write::Policy->collection(
            $edge,
            $class->_stored_collection(
                $root,  $root->_graph_engine($domain),
                $name,  $edge,
                $owner, $delta_root->{limits}{$name}
            ),
            $domain
        );
    }
    return;
}
{

    package Selecto::WriteRules::_FailureScope;
    sub DESTROY { $_[0]{restore}->() }
}
1;
