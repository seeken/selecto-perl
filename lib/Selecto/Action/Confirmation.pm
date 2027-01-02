package Selecto::Action::Confirmation;

use 5.034;
use strict;
use warnings;
use Digest::SHA            qw(sha256);
use JSON::PP               ();
use MIME::Base64           qw(encode_base64url);
use Selecto::Action::Grant ();
use Selecto::CanonicalJSON ();
use Selecto::Error         ();
use Selecto::Expression    ();
use Selecto::Query         ();
use Selecto::RowRevision   ();
use Selecto::WriteRules    ();

my %COMPARES = map { ( $_ => 1 ) } qw(postgresql mysql mariadb sqlite);
my $TOKEN    = qr/\Asc1:[A-Za-z0-9_-]{43}\z/;

sub _refuse {
    my ( $code, $message, $plan, %details ) = @_;
    Selecto::Error->throw( $code, $message,
        { action => $plan->action, %details } );
}

sub _declaration {
    my ( $domain, $plan ) = @_;
    my $action = $domain->_actions_view->{ $plan->action };
    my $found  = ref($action) eq 'HASH' ? $action->{confirmation} : undef;
    return ref($found) eq 'HASH' ? $found : {};
}

# A stored column of the domain's own table that it does not hide.
sub _confirmable {
    my ( $domain, $field ) = @_;
    return
         defined($field)
      && !ref($field)
      && exists( $domain->fields->{$field} )
      && !exists( $domain->_field_metadata_view($field)->{computed} )
      && $domain->field_is_public($field);
}

# One action's declaration, when its domain is loaded.
sub validate {
    my ( $class, $domain, $id, $confirmation ) = @_;
    my $check = sub {
        my ( $holds, $message, @member ) = @_;
        Selecto::Error->throw(
            'invalid_domain',
            $message,
            {
                reason => 'invalid_action_confirmation',
                path   => [ 'actions', $id, 'confirmation', @member ],
            }
        ) unless $holds;
    };
    $check->(
        ref($confirmation) eq 'HASH',
        "action $id confirmation must be an object"
    );
    if ( exists $confirmation->{required} ) {
        my $required = $confirmation->{required};
        $check->(
            scalar(
                JSON::PP::is_bool($required)
                  || defined($required)
                  && !ref($required)
                  && "$required" =~ /\A[01]\z/
            ),
            "action $id confirmation required must be boolean",
            'required'
        );
    }
    if ( exists $confirmation->{show} ) {
        my $show = $confirmation->{show};
        my %seen;
        $check->(
            ref($show) eq 'ARRAY'
              && @$show
              && !( grep { !_confirmable( $domain, $_ ) || $seen{$_}++ }
                @$show ),
            "action $id confirmation show takes stored fields of the domain's"
              . ' own table that it does not hide, each once',
            'show'
        );
    }
    return 1;
}

# A text such as confirmation.message is for the person and requires nothing.
sub required {
    my ( $class, $domain, $plan ) = @_;
    return _declaration( $domain, $plan )->{required} ? 1 : 0;
}

# An option of the other phase is a mistake of the host, never ignored.
sub check_options {
    my ( $class, $phase, $plan, $options ) = @_;
    _refuse( 'unsupported_feature',
        'an action has no record of the retry_key of a request', $plan )
      if exists $options->{retry_key};
    _refuse( 'invalid_action_intent', 'a row_revision belongs to the intent',
        $plan )
      if exists $options->{row_revision};
    _refuse( 'invalid_action_confirmation', 'a preview is not confirmed',
        $plan )
      if $phase eq 'preview' && defined $options->{confirmed};
    _refuse( 'invalid_action_confirmation', 'a review belongs to a preview',
        $plan )
      if $phase eq 'execute' && $options->{review};
    return 1;
}

# What a person sees of the action, and by what it is compared. An action without
# targets has no stored row and so no fields.
sub reviewed {
    my ( $class, $engine, $plan ) = @_;
    my $domain  = $engine->domain;
    my $patches = $plan->collection_patches;
    _refuse(
        'action_confirmation_unsupported',
        'only an insert, or an update or delete of rows by their primary keys,'
          . ' can be confirmed',
        $plan
      )
      if $plan->operation eq 'upsert'
      || (
          ref($patches) eq 'HASH'  ? %$patches
        : ref($patches) eq 'ARRAY' ? @$patches
        : 0
      );
    my $reviewed = {
        action   => $plan->action,
        list     => ( $plan->scope // '' ) eq 'bulk' ? 1 : 0,
        count    => 0 + $plan->expected_cardinality->[1],
        identity => [
            'action_confirmation',
            $domain->table,
            defined( $engine->scope->{tenant} )
            ? '' . $engine->scope->{tenant}
            : undef,
            Selecto::Action::Grant->plan_digest($plan),
            $engine->_further_scopes // (),
        ],
    };
    return $reviewed unless @{ $plan->filters };
    Selecto::Error->throw(
        'write_capability_missing',
        'adapter cannot compare a row with what a person confirmed',
        { missing => ['row_revision'] }
    ) unless $COMPARES{ $engine->adapter->name };
    my $show = _declaration( $domain, $plan )->{show};

    if ($show) {
        $reviewed->{fields} = [ sort @$show ];
    }
    else {
        my $caps_ref =
          ref( $engine->{capabilities} ) eq 'ARRAY' ? $engine->{capabilities}
          : (
            ref( $domain->{caller_capabilities} ) eq 'ARRAY'
            ? $domain->{caller_capabilities}
            : []
          );
        my %has_cap = map { ( $_ => 1 ) } @$caps_ref;
        $reviewed->{fields} = [
            sort grep {
                if ( _confirmable( $domain, $_ ) ) {
                    my $m = $domain->_field_metadata_view($_) // {};
                    my $sel_ok =
                      !exists( $m->{selectable} ) || $m->{selectable};
                    my $cap_ok = !defined( $m->{capability} )
                      || $has_cap{ $m->{capability} };
                    $sel_ok && $cap_ok;
                }
                else { 0 }
            } keys %{ $domain->fields }
        ];
    }
    return $reviewed;
}

sub token {
    my ( $class, $reviewed, $rows ) = @_;
    return 'sc1:'
      . encode_base64url(
        sha256(
            Selecto::CanonicalJSON->encode_utf8(
                [
                    @{ $reviewed->{identity} },
                    $rows
                    ? [ sort map { $_->{digest} } @$rows ]
                    : undef
                ]
            )
        )
      );
}

# The rows that the governed $command would change: what a person is shown of
# each, and a digest of its key and those fields as the database stores them.
# Preview and execution both read here, so that they cannot differ. With $lock
# the rows stay as they are until the transaction ends.
sub rows {
    my ( $class, $engine, $command, $reviewed, $lock ) = @_;
    my $adapter = $engine->adapter;
    my $domain  = $engine->domain;
    my @keys    = @{ $domain->primary_keys };
    my @fields  = @{ $reviewed->{fields} };
    my @stored  = ( @keys, @fields );
    my @types   = map { $domain->resolve($_)->{type} } @stored;
    my $query   = Selecto::Query->new->select(
        @fields,
        map {
            Selecto::Expression->new( 'row_revision_value', $stored[$_] )
              ->as("__selecto_confirmed_$_")
        } 0 .. $#stored
      )
      ->where( Selecto::WriteRules::_predicate($command) )
      ->limit( $reviewed->{count} + 1 );

    # Two sessions that lock some of the same rows wait for each other in turn.
    $query = $query->order_by($_) for $reviewed->{list} ? @keys : ();

    # The host's limits compare as the write compares them.
    local $adapter->{_selecto_trusted_predicates} =
      [ Selecto::SQL::_host_scope($command) ];
    local $adapter->{_selecto_candidate_read} = $lock
      && $adapter->name =~ /\A(?:mysql|mariadb)\z/;
    if ($lock) {
        $adapter->_reserve_row_revision($command);
        $query = $query->_copy( row_lock => 'update' )
          if $adapter->name eq 'postgresql';
    }
    my $result = $engine->all($query);
    my %at;
    @at{ @{ $result->{columns} } } = 0 .. $#{ $result->{columns} };
    return [
        map {
            my $row = $_;
            +{
                shown  => { map { ( $_ => $row->[ $at{$_} ] ) } @fields },
                digest => Selecto::RowRevision->token(
                    { columns => \@stored },
                    [
                        map { $row->[ $at{"__selecto_confirmed_$_"} ] }
                          0 .. $#stored
                    ],
                    \@types
                ),
            }
        } @{ $result->{rows} }
    ];
}

# The part of a preview that a person has to see before they confirm it.
sub review {
    my ( $class, $engine, $plan, $command ) = @_;
    my $reviewed = $class->reviewed( $engine, $plan );
    return { token => $class->token($reviewed) } unless $reviewed->{fields};
    my $rows =
      $class->rows( $engine, $engine->governed_write($command), $reviewed );
    _refuse(
        'cardinality_mismatch',
        'the action does not apply to every row that it names',
        $plan,
        expected => $reviewed->{count},
        actual   => scalar(@$rows)
    ) unless @$rows == $reviewed->{count};
    return {
        (
            $reviewed->{list}
            ? ( rows => [ map { $_->{shown} } @$rows ] )
            : ( row => $rows->[0]{shown} )
        ),
        token => $class->token( $reviewed, $rows ),
    };
}

# What the engine has to compare when it runs the plan; undef if no person has
# to confirm it and none did.
sub confirmed {
    my ( $class, $engine, $plan, $confirmed ) = @_;
    if ( !defined $confirmed ) {
        _refuse( 'action_needs_confirmation',
            'a person has to confirm this action', $plan )
          if $class->required( $engine->domain, $plan );
        return undef;
    }
    my ( $by, $token ) =
      ref($confirmed) eq 'HASH' ? @{$confirmed}{qw(by token)} : ();
    _refuse( 'invalid_action_confirmation',
        'a confirmation names a person and has the token of a review', $plan )
      unless defined($by)
      && !ref($by)
      && $by =~ /\S/
      && defined($token)
      && !ref($token)
      && $token =~ $TOKEN;
    my $reviewed = $class->reviewed( $engine, $plan );
    _outdated($plan)
      if !$reviewed->{fields} && $class->token($reviewed) ne $token;
    return { %$reviewed, by => "$by", token => "$token" };
}

sub _outdated {
    _refuse( 'action_confirmation_outdated',
        'the action or a row of it is not what the person was shown', $_[0] );
}

# The stored rows are still those that the person was shown.
sub compare {
    my ( $class, $plan, $reviewed, $rows ) = @_;
    _outdated($plan)
      if $reviewed->{fields}
      && $class->token( $reviewed, $rows ) ne $reviewed->{token};
    return 1;
}

# Lock the rows, compare them with what the person was shown, then write.
sub execute {
    my ( $class, $engine, $plan, $command, $reviewed ) = @_;
    return $engine->execute_write($command) unless $reviewed->{fields};
    return $engine->transaction(
        sub {
            my ($tx) = @_;
            my $rows =
              $class->rows( $tx, $tx->governed_write($command), $reviewed, 1 );
            $class->compare( $plan, $reviewed, $rows );
            return $tx->execute_write($command);
        }
    );
}

1;

__END__

=head1 NAME

Selecto::Action::Confirmation - what a person confirms of an action

=head1 DESCRIPTION

Internal part of L<Selecto::Engine>. It checks C<confirmation> in a domain's
actions, reads what a person is shown of an action, and compares it again when
the action runs. See F<docs/confirmation.md>.

=head1 SEE ALSO

L<Selecto::Action>, L<Selecto::Engine/ACTIONS>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
