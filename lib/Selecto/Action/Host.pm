package Selecto::Action::Host;

use 5.034;
use strict;
use warnings;
use Cpanel::JSON::XS               ();
use Scalar::Util                   qw(looks_like_number);
use Selecto::Action::Confirmation  ();
use Selecto::Action::Plan          ();
use Selecto::Domain::V3::Decode    ();
use Selecto::Domain::V3::Values    ();
use Selecto::Error                 ();
use Selecto::Expression            ();
use Selecto::Write                 ();
use Selecto::WriteRules            ();

# Actions whose work is code of the host: `host` and `events`. Everything around
# that work is done here: the targets are the caller's and meet `if`, the code runs
# in the transaction that locks them, and what it leaves behind is checked.

my $JSON = Cpanel::JSON::XS->new->canonical->allow_nonref;

sub runs {
    my ( $class, $plan ) = @_;
    return ( $plan->operation // '' ) =~ /\A(?:host|events)\z/ ? 1 : 0;
}

sub _spec { return $_[0]->v3_host // $_[0]->v3_events // {} }

sub _counts_as { return _spec( $_[0] )->{counts_as} // '' }

sub _unsupported {
    my ( $plan, $why ) = @_;
    Selecto::Error->throw(
        'unsupported_feature',
        'action ' . $plan->action . " $why",
        { action => $plan->action, operation => $plan->operation }
    );
}

# The code of the host is wrong, and the caller cannot help it.
sub _fault {
    my ( $plan, $why, %details ) = @_;
    Selecto::Error->throw( 'internal_failure',
        'the code of action ' . $plan->action . " $why",
        { action => $plan->action, %details } );
}

# The host's code for the plan. An action without it is refused, and so is one
# with a promise that nothing here can check.
sub _code {
    my ( $engine, $plan, $options ) = @_;
    my $option =
      $plan->operation eq 'host' ? 'command_handler' : 'event_handler';
    my $code = $options->{$option} // $engine->{$option};
    _unsupported( $plan, 'needs a host that runs its ' . $plan->operation )
      unless ref($code) eq 'CODE';

    # Nobody knows a row that an upsert changes before the code has named it.
    _unsupported( $plan, 'may change rows whose transitions cannot be checked' )
      if _counts_as($plan) eq 'upsert'
      && keys %{ $engine->domain->_writes_view->{transitions} // {} };
    _unsupported( $plan, 'returns no columns' ) if $options->{returning};
    my $adapter = $engine->adapter;
    _unsupported( $plan, 'needs a database with transactions' )
      unless $adapter->can('dbh') && $adapter->dbh;
    return $code;
}

# A write that is never run: it finds the targets as a write of them would, in the
# tenant, every other scope and the limits of the host. Undef without targets.
sub _look {
    my ( $engine, $plan ) = @_;
    if ( !@{ $plan->filters } ) {
        my $source = ( $engine->domain->{v3_tables} // {} )->{source} // {};
        for my $scope ( sort keys %{ $source->{scopes} // {} } ) {
            Selecto::Error->throw(
                'missing_tenant_scope',
                'action ' . $plan->action . " requires trusted $scope scope",
                { action => $plan->action, scope => $scope }
            ) unless length( $engine->scope->{$scope} // '' );
        }
        return;
    }
    return $engine->_action_command(
        Selecto::Action::Plan->new(
            %$plan,
            operation       => 'delete',
            changes         => {},
            v3_action_grant => _grant($plan)
        )
    );
}

# A revision is needed only where the action changes the rows of the domain.
sub _grant {
    my ($plan) = @_;
    return {
        operation => 'delete',
        fields    => [],
        ( _counts_as($plan) ? () : ( revision_optional => 1 ) ),
    };
}

sub preview {
    my ( $class, $engine, $plan, $decision, $review, %options ) = @_;
    _code( $engine, $plan, \%options );
    my $answer = {
        phase    => 'preview',
        action   => $plan->action,
        decision => $decision,
        plan     => $plan->to_hash,
        _declared($plan),
    };
    local $engine->{_v3_action_writes_override} = _grant($plan);
    my $look = _look( $engine, $plan );
    if ($look) {
        my $command = $engine->governed_write($look);
        ($command) = $engine->_enforce_v3_required_filters_pre($command)
          if $engine->_has_v3_required_filters;
        _stored_targets( $engine, $plan, $command );
    }
    $answer->{review} =
      Selecto::Action::Confirmation->review( $engine, $plan, $look )
      if $review;
    return $answer;
}

sub execute {
    my ( $class, $engine, $plan, $decision, $confirmed, %options ) = @_;
    my $code = _code( $engine, $plan, \%options );

    # Who writes events says which version of the stream they have seen.
    Selecto::Error->throw(
        'expected_version_required',
        'action ' . $plan->action . ' requires the version of its stream',
        { action => $plan->action }
    ) if $plan->v3_events && !defined $plan->expected_version;
    my $result = $engine->transaction(
        sub {
            my ($tx) = @_;
            my $targets = _locked_targets( $tx, $plan, $confirmed );
            my $check   = _before( $tx, $plan, $targets );
            my $stream  = _stream( $tx, $plan, $targets );
            my $outcome = $code->(
                $tx,
                {
                    action  => $plan->action,
                    case    => $plan->execution_case,
                    kind    => $plan->operation,
                    inputs  => $plan->inputs,
                    target  => $plan->target,
                    targets => [ map { $_->{key} } @$targets ],
                    scope   => $tx->scope,
                    context => $tx->{context},
                    _declared($plan),
                    (
                        $stream
                        ? (
                            stream           => $stream,
                            expected_version => $plan->expected_version
                          )
                        : ()
                    ),
                }
            );
            _refused( $plan, $outcome );
            _check_events( $tx, $plan, $outcome ) if $plan->v3_events;
            return {
                kind          => $plan->operation,
                action        => $plan->action,
                inputs        => $plan->inputs,
                target        => $plan->target,
                affected_rows => $check->($outcome),
                _declared($plan),
                ( $stream           ? ( stream  => $stream )  : () ),
                ( defined($outcome) ? ( outcome => $outcome ) : () ),
            };
        }
    );
    return {
        phase    => 'execute',
        action   => $plan->action,
        decision => $decision,
        result   => $result,
        ( $confirmed ? ( confirmed_by => $confirmed->{by} ) : () ),
    };
}

sub _declared {
    my ($plan) = @_;
    return (
        ( $plan->v3_host   ? ( host   => $plan->v3_host )   : () ),
        ( $plan->v3_events ? ( events => $plan->v3_events ) : () ),
    );
}

# The code names a reason. The text that people read stands in the domain.
sub _refused {
    my ( $plan, $outcome ) = @_;
    return unless ref($outcome) eq 'HASH' && exists $outcome->{refuse};
    my $code     = $outcome->{refuse};
    my $refusals = _spec($plan)->{refusals} // {};
    _fault( $plan, 'refuses for a reason that the domain does not list' )
      if !defined($code) || ref($code) || !exists $refusals->{$code};
    Selecto::Error->throw( 'action_refused', $refusals->{$code},
        { action => $plan->action, reason => "$code" } );
}

sub _locked_targets {
    my ( $tx, $plan, $confirmed ) = @_;
    local $tx->{_v3_action_writes_override} = _grant($plan);
    my $look = _look( $tx, $plan ) // return [];
    my $command = $tx->governed_write($look);
    ($command) = $tx->_enforce_v3_required_filters_pre($command)
      if $tx->_has_v3_required_filters;
    $command = $tx->adapter->_prepare_row_revision($command);
    my $shown = Selecto::Action::Confirmation->rows(
        $tx, $command,
        $confirmed // {
            fields => [],
            count  => $plan->expected_cardinality->[1],
            list   => 1
        },
        1
    );
    Selecto::Action::Confirmation->compare( $plan, $confirmed, $shown )
      if $confirmed;
    return _stored_targets( $tx, $plan, $command );
}

# Each target as it is stored, by its key.
sub _stored_targets {
    my ( $engine, $plan, $command ) = @_;
    my $count = $plan->expected_cardinality->[1];
    my $rows  = Selecto::WriteRules->rows(
        $engine,
        Selecto::WriteRules::_predicate($command),
        $count,
        raw     => 1,
        trusted => [ Selecto::SQL::_host_scope($command) ],
    );
    if ( @$rows != $count ) {
        $engine->adapter->_check_row_revision_affected($command)
          if $command->metadata->{__selecto_row_revision} && !@$rows;
        Selecto::Engine::_rows_missing( [ 'exactly', 0 + $count ] );
    }
    return [
        map {
            my $row = $_;
            my $key =
              { map { ( $_ => $row->{$_} ) } @{ $engine->domain->primary_keys } };
            { key => $key, values => _stored( $engine, $key ) };
        } @$rows
    ];
}

# The stored columns of a row of this caller, also one that the filters of the
# domain withhold.
sub _stored {
    my ( $engine, $key ) = @_;
    my ( $where, $bind ) = _where( $engine, $key, 1 );
    my $adapter = $engine->adapter;
    my $row     = $adapter->dbh->selectrow_hashref(
        'SELECT '
          . join( ', ',
            map { $adapter->_sql_name($_) }
              @{ Selecto::WriteRules::_fields( $engine->domain ) } )
          . ' FROM '
          . $adapter->_relation_sql( undef, $engine->domain->table )
          . " WHERE $where",
        {}, @$bind
    );
    return $row && {%$row};
}

sub _where {
    my ( $engine, $values, $scoped, @bind ) = @_;
    my $adapter = $engine->adapter;
    my %compared = %$values;
    if ($scoped) {
        my $scopes = $engine->domain->{v3_tables}{source}{scopes} // {};
        $compared{ $scopes->{$_} } = $engine->scope->{$_} for keys %$scopes;
    }
    my @conds = map {
        $adapter->_identity_values_sql(
            $adapter->_sql_name($_),
            [ $compared{$_} ],
            \@bind, $adapter->_exact_identity_compare
        )
    } sort keys %compared;
    return ( join( ' AND ', @conds ), \@bind );
}

# Looks at the rows before the code runs, and gives the check of what it leaves:
# how many rows of the domain it has written.
sub _before {
    my ( $tx, $plan, $targets ) = @_;
    my $as = _counts_as($plan);
    return sub { _changed( $tx, $plan, $targets ) }
      if $as eq 'update';
    return sub { _made( $tx, $plan, $_[0] ) }
      if $as eq 'insert' || $as eq 'upsert';
    return sub { 0 }
      unless $as eq 'delete';

    my $adapter = $tx->adapter;
    my $table   = $adapter->_relation_sql( undef, $tx->domain->table );
    my %scope   = map { ( $_ => 1 ) }
      values %{ $tx->domain->{v3_tables}{source}{scopes} // {} };

    # A row that is moved to another tenant is not deleted, so the key is counted
    # in all of them.
    my $same_key = sub {
        my ($key) = @_;
        my %own = map { ( $_ => $key->{$_} ) } grep { !$scope{$_} } keys %$key;
        my ( $where, $bind ) = _where( $tx, \%own );
        return ( $adapter->dbh->selectrow_array(
            "SELECT COUNT(*) FROM $table WHERE $where",
            {}, @$bind ) )[0];
    };
    my @keys  = map { $_->{key} } @$targets;
    my @count = map { $same_key->($_) } @keys;
    my @below = map {
        $tx->_rows_below(
            Selecto::Write::Command->new(
                operation => 'delete',
                relation  => $tx->domain->table,
                predicate => _is_row($_),
            )
        )
    } @keys;
    return sub {
        for my $i ( 0 .. $#keys ) {
            _fault( $plan, 'has not deleted each target' )
              unless $same_key->( $keys[$i] ) == $count[$i] - 1;
        }
        for my $set (@below) {
            my ($left) = $adapter->dbh->selectrow_array(
                "SELECT COUNT(*) FROM $set->{from} WHERE $set->{where}",
                {}, @{ $set->{bind} } );
            _fault( $plan, 'has left rows below a target that it deleted' )
              if $left;
        }
        return scalar @keys;
    };
}

sub _is_row {
    my ($key) = @_;
    my @same = map { Selecto::Expression->eq( $_, $key->{$_} ) } sort keys %$key;
    return @same == 1 ? $same[0] : Selecto::Expression->all(@same);
}

# What differs from before counts as set by the action.
sub _changed {
    my ( $tx, $plan, $targets ) = @_;
    my $domain = $tx->domain;
    my @changed;
    for my $target (@$targets) {
        my $after = _stored( $tx, $target->{key} )
          // _fault( $plan, 'has moved or deleted a target' );
        my @columns =
          grep { !_same( $domain, $_, $target->{values}{$_}, $after->{$_} ) }
          sort keys %$after;
        push @changed, { %$target, after => $after, columns => \@columns }
          if @columns;
    }
    local $tx->{_may_leave} = { map { ( $_ => 1 ) } @{ $plan->v3_may_leave } };
    return _checked( $tx, $plan, \@changed );
}

# The rows that the code has made or changed, which it names by their keys.
sub _made {
    my ( $tx, $plan, $outcome ) = @_;
    my $domain = $tx->domain;
    my $named  = ref($outcome) eq 'HASH' ? $outcome->{rows} : undef;
    _fault( $plan, 'does not say which rows it has made' )
      unless ref($named) eq 'ARRAY';
    my @keys   = sort @{ $domain->primary_keys };
    my %scoped = map { ( $_ => 1 ) } @keys,
      values %{ $domain->{v3_tables}{source}{scopes} // {} };
    my $fields   = $domain->_writes_view->{fields} // {};
    my %required = map { ( $_ => 1 ) }
      grep { _true( $fields->{$_}{required} ) } keys %$fields;
    my ( @made, %seen );
    for my $key (@$named) {
        _fault( $plan, 'names a row by something else than its key' )
          unless ref($key) eq 'HASH'
          && "@{[ sort keys %$key ]}" eq "@keys"
          && !grep { !defined || ref } values %$key;
        next if $seen{ $JSON->encode( { map { ( $_ => "$key->{$_}" ) } @keys } ) }++;
        my $after = _stored( $tx, $key )
          // _fault( $plan, 'names a row that is not there' );
        _insert_rules( $tx, $plan, $after );
        push @made,
          {
            key     => $key,
            values  => $after,
            after   => $after,
            columns => [
                grep { !$scoped{$_} && ( defined $after->{$_} || $required{$_} ) }
                sort keys %$after
            ],
          };
    }

    # Nothing may take a new row out of the domain.
    local $tx->{_may_leave} = {};
    return _checked( $tx, $plan, \@made );
}

# The engine is asked about an update of the row. Here are the rules of an insert.
sub _insert_rules {
    my ( $tx, $plan, $stored ) = @_;
    my $rules = $tx->domain->rules // return;
    _unsupported( $plan, 'makes rows with rules that need more than the row' )
      if grep { @{ $rules->applicable_paths( $_, 'insert' ) } }
      qw(transaction evidence);
    my $row = _typed( $tx, $stored, keys %$stored );
    for my $stage (qw(input candidate)) {
        my $ruled =
          Selecto::WriteRules->evaluate( $rules, $stage, 'insert', {%$row},
            domain => $tx->domain );
        _fault( $plan, 'has stored a value in another form than the domain' )
          if grep { Selecto::WriteRules::_changed( $ruled->{$_}, $row->{$_} ) }
          keys %$row;
    }
    return;
}

# The stored values of a row as a write takes them.
sub _typed {
    my ( $tx, $row, @columns ) = @_;
    my $values = Selecto::WriteRules::_typed_subject( $tx,
        { map { ( $_ => $row->{$_} ) } @columns },
        undef, 1 );
    for my $column ( grep { _is_json( $tx->domain, $_ ) } @columns ) {
        $values->{$column} = $JSON->decode( $values->{$column} )
          if defined( $values->{$column} ) && !ref $values->{$column};
    }
    return $values;
}

# Each row is put back to what it was, and the engine is asked to write the
# differences: it has the one way to check them. All of this is undone again, so
# the code's own values stay.
sub _checked {
    my ( $tx, $plan, $rows ) = @_;
    return 0 unless @$rows;
    my $domain  = $tx->domain;
    my $adapter = $tx->adapter;
    my $dbh     = $adapter->dbh;
    my $table   = $adapter->_relation_sql( undef, $domain->table );

    # These the code sets as the domain says, and the engine would set them anew.
    my %own = map { ( $_ => 1 ) }
      keys %{ $domain->_writes_view->{host_bound_fields} // {} };
    my $write = sub {
        my ( $row, @columns ) = @_;
        return Selecto::Write::Command->new(
            operation      => 'update',
            relation       => $domain->table,
            assignments    => _typed( $tx, $row->{after}, @columns ),
            predicate      => _is_row( $row->{key} ),
            expected_count => 1,
            metadata       => { Selecto::Engine::_action_revision($plan) },
        );
    };
    if ( $tx->_has_v3_required_filters ) {
        $tx->_enforce_v3_required_filters_post( $write->( $_, @{ $_->{columns} } ),
            {}, [ [ @{ $_->{key} }{ @{ $domain->primary_keys } } ] ] )
          for @$rows;
    }

    $dbh->do('SAVEPOINT selecto_command_check');
    for my $row (@$rows) {
        my @columns = @{ $row->{columns} };
        my ( $where, $bind ) =
          _where( $tx, $row->{key}, 1, @{ $row->{values} }{@columns} );
        my $set = join ', ', map {
            $adapter->_sql_name( $columns[$_] ) . ' = '
              . $adapter->placeholder( $_ + 1 )
        } 0 .. $#columns;
        $dbh->do( "UPDATE $table SET $set WHERE $where", {}, @$bind );
    }
    for my $row (@$rows) {
        my @columns = grep { !$own{$_} } @{ $row->{columns} };
        next unless @columns;
        local $tx->{_v3_action_writes_override} =
          {
            operation         => 'update',
            fields            => \@columns,
            revision_optional => 1
          };
        my $command = $write->( $row, @columns );
        _check_references( $tx, $plan, $command, $row->{key} );
        $tx->execute_write($command);
        my $stored = _stored( $tx, $row->{key} );
        my ($other) =
          grep { !_same( $domain, $_, $stored->{$_}, $row->{after}{$_} ) }
          @columns;
        _fault( $plan, "has stored $other in another form than the domain",
            field => $other )
          if defined $other;
    }
    $dbh->do('ROLLBACK TO SAVEPOINT selecto_command_check');
    $dbh->do('RELEASE SAVEPOINT selecto_command_check');
    return scalar @$rows;
}

# A reference that leads nowhere gets its own answer. Otherwise the engine would only
# say that it found no row to write.
sub _check_references {
    my ( $tx, $plan, $command, $key ) = @_;
    my ( $where, $bind ) = _where( $tx, $key, 1 );
    my $adapter = $tx->adapter;
    my $leads =
      $adapter->_compile_foreign_key_guards( $tx->governed_write($command), $bind )
      // return;
    my ($held) = $adapter->dbh->selectrow_array(
        'SELECT COUNT(*) FROM '
          . $adapter->_relation_sql( undef, $tx->domain->table )
          . " WHERE $where AND $leads",
        {}, @$bind
    );
    Selecto::Error->throw(
        'database_foreign_key_violation',
        'the code of action ' . $plan->action . ' wrote a reference to a row that is not there',
        { action => $plan->action, constraint => 'foreign_key' }
    ) unless $held;
    return;
}

sub _is_json {
    my ( $domain, $field ) = @_;
    return ( $domain->fields->{$field} // '' ) =~ /\Ajsonb?\z/i;
}

sub _same {
    my ( $domain, $field, $left, $right ) = @_;
    return !defined($left) && !defined($right)
      unless defined($left) && defined($right);
    return 1 if "$left" eq "$right";
    return eval {
        $JSON->encode( $JSON->decode($left) ) eq
          $JSON->encode( $JSON->decode($right) );
    } // 0
      if _is_json( $domain, $field );
    my $type = $domain->fields->{$field} // 'string';
    return 0 if $type eq 'citext';
    return $left == $right
      if $type eq 'float' && looks_like_number($left) && looks_like_number($right);
    return Selecto::Domain::V3::Values::alike( $type, $left, $right );
}

# The stream that the events go to: the tenant's own, so the code has the scopes.
sub _stream {
    my ( $tx, $plan, $targets ) = @_;
    my $events = $plan->v3_events // return;
    my $name   = $events->{stream_id};
    if ( ref($name) eq 'ARRAY' ) {
        my ( $from, $key ) = @$name;
        $name =
            $from eq 'target'  ? ( $targets->[0] // {} )->{values}{$key}
          : $from eq 'input'   ? $plan->inputs->{$key}
          : $from eq 'context' ? $tx->_filter_context->{$key}
          :                      undef;
    }
    my $bytes = "$name" if defined($name) && !ref($name);
    utf8::encode($bytes) if defined $bytes;
    Selecto::Error->throw(
        'invalid_action_input',
        'the stream of action ' . $plan->action . ' has no name',
        { action => $plan->action }
    ) unless length( $bytes // '' ) && length($bytes) <= 500;
    return { aggregate => $events->{aggregate}, id => "$name" };
}

# The code says which events it has written, each one that the action may write and
# with the data that the domain describes.
sub _check_events {
    my ( $tx, $plan, $outcome ) = @_;
    my $events = ref($outcome) eq 'HASH' ? $outcome->{events} : undef;
    _fault( $plan, 'does not say which events it has written' )
      unless ref($events) eq 'ARRAY' && !grep { ref($_) ne 'HASH' } @$events;
    my %possible =
      map { ( $_ => 1 ) } @{ $plan->v3_events->{possible_events} // [] };
    my $declared = $tx->domain->as_document->{events} // {};
    for my $event (@$events) {
        my $name = $event->{event} // '';
        _fault( $plan, 'has written an event that the action does not have' )
          unless $possible{$name};
        my $fields = ( $declared->{$name} // {} )->{data} // {};
        my $data   = $event->{data}                       // {};
        _fault( $plan, "has written $name without an object as its data" )
          unless ref($data) eq 'HASH';
        my $ok = eval {
            Selecto::Action::V3::_typed_inputs( $plan->action, 'events', $fields,
                $data, $fields );
            1;
        };
        my ($missing) = grep {
            my $field = $fields->{$_};
            _true( $field->{required} )
              && ( !exists( $data->{$_} )
                || !defined( $data->{$_} ) && !_true( $field->{nullable} ) )
        } sort keys %$fields;
        _fault( $plan, "has written $name with other data than the domain has" )
          if !$ok || defined $missing;
    }
    return;
}

sub _true {
    return Selecto::Domain::V3::Decode::is_bool( $_[0] ) && ${ $_[0] };
}

1;

__END__

=head1 NAME

Selecto::Action::Host - actions whose work is code of the host

=head1 DESCRIPTION

Internal part of L<Selecto::Engine>. It runs actions with C<host> or C<events>:
it finds and locks the targets, calls the host's code in the same transaction,
and checks what it leaves behind. See F<docs/actions.md>.

=head1 SEE ALSO

L<Selecto::Action>, L<Selecto::Engine/ACTIONS>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
