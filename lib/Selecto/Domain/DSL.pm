package Selecto::Domain::DSL;

use Selecto::DieScope ();
use 5.034;
use strict;
use warnings;
use Cpanel::JSON::XS   ();
use Storable           qw(dclone);
use Selecto::Domain    ();
use Selecto::DataRules ();
use Selecto::Limits    ();
use Selecto::Error     ();

sub new {
    my ($class) = @_;
    return bless { fragment => {} }, $class;
}

sub define {
    my ( $class, $callback ) = @_;
    Selecto::Error->throw( 'invalid_domain_overlay',
        'overlay DSL requires a callback' )
      unless ref($callback) eq 'CODE';
    my $dsl = $class->new;
    Selecto::DieScope::host($callback, $dsl);
    return $dsl->overlay;
}

sub overlay { return Selecto::Domain::_clone_with_rules( $_[0]->{fragment} ); }
sub build   { return $_[0]->overlay; }

sub section {
    my ( $self, $name, $value ) = @_;
    $name = _name( $name, 'section' );
    $self->{fragment}{$name} = _clone( $value,
        $name eq 'writes' || $name eq 'rules' || $name eq 'actions' );
    return $self;
}

sub source {
    my ( $self, @config ) = @_;
    my $config = _config( 'source', @config );

    # Names to withhold add to those the overlay lists already.
    my @redacted =
      ref( $config->{redact_fields} ) eq 'ARRAY'
      ? delete $config->{redact_fields}
      : ();
    $self->_merge_path( ['source'], $config );
    return @redacted ? $self->source_redact_fields(@redacted) : $self;
}

sub source_column {
    my $self = shift;
    return $self->_named_path( [ 'source', 'columns' ], @_ );
}

sub source_association {
    my $self = shift;
    return $self->_named_path( [ 'source', 'associations' ], @_ );
}
sub column { my $self = shift; return $self->_named_path( ['columns'], @_ ); }
sub filter { my $self = shift; return $self->_named_path( ['filters'], @_ ); }

sub function {
    my $self = shift;
    return $self->_named_path( ['functions'], @_ );
}

sub detail_action {
    my $self = shift;
    return $self->_named_path( ['detail_actions'], @_ );
}
sub join   { my $self = shift; return $self->_named_path( ['joins'],   @_ ); }
sub schema { my $self = shift; return $self->_named_path( ['schemas'], @_ ); }

sub path_alias {
    my ( $self, $name, $path ) = @_;
    $name = _name( $name, 'path alias' );
    $self->_hash_path( ['path_aliases'] )->{$name} = _clone($path);
    return $self;
}

sub source_relationship {
    my $self = shift;
    return $self->_named_path( ['source_relationships'], @_ );
}

sub choice_source {
    my $self = shift;
    return $self->_named_path( ['choice_sources'], @_ );
}
sub action { my $self = shift; return $self->_named_path( ['actions'], @_ ); }

sub capability {
    my $self = shift;
    return $self->_named_path( ['capabilities'], @_ );
}

sub jsonb_schema {
    my $self = shift;
    return $self->_named_path( ['jsonb_schemas'], @_ );
}

sub component {
    my ( $self, $name, $value ) = @_;
    $name = _name( $name, 'component' );
    my $components = $self->_hash_path( ['components'] );
    $components->{$name} = _clone($value);
    return $self;
}

sub schema_association {
    my ( $self, $schema, $name, @config ) = @_;
    return $self->_named_path(
        [ 'schemas', _name( $schema, 'schema' ), 'associations' ],
        $name, @config );
}

sub query_member {
    my ( $self, $kind, $name, @config ) = @_;
    return $self->_named_path(
        [ 'query_members', _name( $kind, 'query member kind' ) ],
        $name, @config );
}

sub query_segment {
    my $self = shift;
    return $self->_named_path( [ 'query_library', 'segments' ], @_ );
}

sub query_projection {
    my $self = shift;
    return $self->_named_path( [ 'query_library', 'projections' ], @_ );
}

sub query_ordering {
    my $self = shift;
    return $self->_named_path( [ 'query_library', 'orderings' ], @_ );
}

sub query_view {
    my $self = shift;
    return $self->_named_path( [ 'query_library', 'views' ], @_ );
}

sub co_domain {
    my $self = shift;
    return $self->_named_path( ['co_domains'], @_ );
}

sub imports {
    my $self = shift;
    return $self->_merge_path( ['imports'], _config( 'imports', @_ ) );
}

sub write_operation {
    my $self = shift;
    return $self->_named_path( [ 'writes', 'operations' ], @_ );
}

sub write_field {
    my $self = shift;
    return $self->_named_path( [ 'writes', 'fields' ], @_ );
}

sub write_relationship {
    my $self = shift;
    return $self->_named_path( [ 'writes', 'relationships' ], @_ );
}

sub write_transition {
    my $self = shift;
    return $self->_named_path( [ 'writes', 'transitions' ], @_ );
}

sub write_hook {
    my $self = shift;
    return $self->_named_path( [ 'writes', 'hooks' ], @_ );
}

sub write_tenant_scope {
    my ( $self, @config ) = @_;
    return $self->_merge_path( [ 'writes', 'scope', 'tenant' ],
        _policy_config( 'tenant scope', @config ) );
}

# Hash arguments are idiomatic Perl authoring; no ordered pair tuples are
# required. These append rules without replacing the field's write grants.
sub field_rule {
    my ( $self, $field, @config ) = @_;
    return $self->_append_rule(
        [ 'writes', 'fields', _name( $field, 'field' ) ], @config );
}

sub relationship_rule {
    my ( $self, $rel, @config ) = @_;
    return $self->_append_rule(
        [ 'writes', 'relationships', _name( $rel, 'relationship' ) ], @config );
}

sub input_rule {
    my ( $self, $action, $input, @config ) = @_;
    return $self->_append_rule(
        [
            'actions', _name( $action, 'action' ),
            'inputs',  _name( $input,  'input' )
        ],
        @config
    );
}

sub _append_rule {
    my ( $self, $path, @config ) = @_;
    my $target = $self->_hash_path($path);
    $target->{rules} //= [];
    Selecto::Error->throw( 'invalid_domain_overlay',
        'field rules must be an array' )
      unless ref( $target->{rules} ) eq 'ARRAY';
    push @{ $target->{rules} }, _policy_config( 'field rule', @config );
    return $self;
}

sub normalize_field {
    my ( $self, $field, @steps ) = @_;
    return $self->_append_list_path(
        [ 'writes', 'fields', _name( $field, 'field' ), 'normalize' ], @steps );
}

sub normalize_input {
    my ( $self, $action, $input, @steps ) = @_;
    return $self->_append_list_path(
        [
            'actions', _name( $action, 'action' ),
            'inputs',  _name( $input,  'input' ),
            'normalize'
        ],
        @steps
    );
}

sub write_validation {
    Selecto::Error->throw( 'invalid_field_rules',
'writes.validations is not enforced; use field_rule with when or compare_field'
    );
}

sub write_constraint {
    Selecto::Error->throw( 'invalid_field_rules',
'list writes.constraints is not enforced; use field_rule or relationship_rule'
    );
}

sub redact_fields {
    my $self = shift;
    return $self->_unique_list_path( ['redact_fields'], @_ );
}

sub source_redact_fields {
    my $self = shift;
    return $self->_unique_list_path( [ 'source', 'redact_fields' ], @_ );
}

sub extensions {
    my $self = shift;
    return $self->_unique_list_path( ['extensions'], @_ );
}

sub default_selected {
    my $self = shift;
    return $self->_list_path( ['default_selected'], @_ );
}

sub required_selected {
    my $self = shift;
    return $self->_list_path( ['required_selected'], @_ );
}

sub required_order_by {
    my $self = shift;
    return $self->_list_path( ['required_order_by'], @_ );
}

sub _named_path {
    my ( $self, $path, $name, @config ) = @_;
    $name = _name( $name, 'entry' );
    my $target = $self->_hash_path($path);
    my $config =
      $path->[0] eq 'writes' || $path->[0] eq 'actions'
      ? _policy_config( $name, @config )
      : _config( $name, @config );
    if ($path->[0] eq 'actions' || $path->[0] eq 'writes'
        && ($path->[1] eq 'fields' || $path->[1] eq 'relationships')) {
        $target->{$name} //= {};
        _deep_merge_into($target->{$name}, $config, 1);
    }
    else { $target->{$name} = $config }
    return $self;
}

sub _merge_path {
    my ( $self, $path, $config ) = @_;
    my $target = $self->_hash_path($path);
    _deep_merge_into( $target, $config,
        $path->[0] eq 'writes' || $path->[0] eq 'actions' );
    return $self;
}

sub _append_path {
    my ( $self, $path, $value, $label ) = @_;
    Selecto::Error->throw( 'invalid_domain_overlay',
        "$label must be an object" )
      unless ref($value) eq 'HASH';
    my @parent_path = @$path;
    my $key         = pop @parent_path;
    my $parent      = $self->_hash_path( \@parent_path );
    $parent->{$key} //= [];
    Selecto::Error->throw( 'invalid_domain_overlay',
        "$label list is not an array" )
      unless ref( $parent->{$key} ) eq 'ARRAY';
    push @{ $parent->{$key} },
      _clone( $value, $path->[0] eq 'writes' || $path->[0] eq 'actions' );
    return $self;
}

sub _append_list_path {
    my ($self, $path, @values) = @_;
    @values = @{$values[0]} if @values == 1 && ref($values[0]) eq 'ARRAY';
    my @parent = @$path;
    my $key = pop @parent;
    my $target = $self->_hash_path(\@parent);
    $target->{$key} //= [];
    Selecto::Error->throw('invalid_domain_overlay', "$key must be an array") unless ref($target->{$key}) eq 'ARRAY';
    push @{$target->{$key}}, map {_clone($_)} @values;
    return $self;
}

sub _list_path {
    my ( $self, $path, @values ) = @_;
    @values = @{ $values[0] } if @values == 1 && ref( $values[0] ) eq 'ARRAY';
    my @parent_path = @$path;
    my $key         = pop @parent_path;
    my $parent      = $self->_hash_path( \@parent_path );
    $parent->{$key} = [ map { _clone($_) } @values ];
    return $self;
}

sub _unique_list_path {
    my ( $self, $path, @values ) = @_;
    @values = @{ $values[0] } if @values == 1 && ref( $values[0] ) eq 'ARRAY';
    my @parent_path = @$path;
    my $key         = pop @parent_path;
    my $parent      = $self->_hash_path( \@parent_path );
    $parent->{$key} //= [];
    Selecto::Error->throw( 'invalid_domain_overlay',
        "overlay path $key must be an array" )
      unless ref( $parent->{$key} ) eq 'ARRAY';
    my %seen = map { _value_key($_) => 1 } @{ $parent->{$key} };

    for my $value (@values) {
        my $value_key = _value_key($value);
        next if $seen{$value_key}++;
        push @{ $parent->{$key} }, _clone($value);
    }
    return $self;
}

sub _hash_path {
    my ( $self, $path ) = @_;
    my $target = $self->{fragment};
    for my $part (@$path) {
        $part = _name( $part, 'path' );
        $target->{$part} //= {};
        Selecto::Error->throw( 'invalid_domain_overlay',
            "overlay path $part must be an object" )
          unless ref( $target->{$part} ) eq 'HASH';
        $target = $target->{$part};
    }
    return $target;
}

sub _config {
    my ( $label, @config ) = @_;
    return _configured( $label, 0, @config );
}

sub _policy_config {
    my ( $label, @config ) = @_;
    return _configured( $label, 1, @config );
}

sub _configured {
    my ( $label, $policy, @config ) = @_;
    if ( @config == 1 && ref( $config[0] ) eq 'HASH' ) {
        return _clone( $config[0], $policy );
    }
    Selecto::Error->throw( 'invalid_domain_overlay',
        "$label configuration must be an object" )
      if @config % 2;
    my %config = @config;
    return _clone( \%config, $policy );
}

sub _deep_merge_into {
    my ( $target, $overlay, $policy ) = @_;
    for my $key ( keys %$overlay ) {
        if (   ref( $target->{$key} ) eq 'HASH'
            && ref( $overlay->{$key} ) eq 'HASH' )
        {
            _deep_merge_into( $target->{$key}, $overlay->{$key}, $policy );
        }
        elsif ($policy && ($key eq 'rules' || $key eq 'normalize')
            && ref($target->{$key}) eq 'ARRAY' && ref($overlay->{$key}) eq 'ARRAY') {
            push @{$target->{$key}}, @{_clone($overlay->{$key}, $policy)};
        }
        else {
            $target->{$key} = _clone( $overlay->{$key}, $policy );
        }
    }
}

sub _name {
    my ( $value, $label ) = @_;
    Selecto::Error->throw( 'invalid_domain_overlay',
        "$label name must be a non-empty string" )
      if !defined($value) || ref($value) || "$value" !~ /\S/;
    return "$value";
}

sub _clone {
    my ( $value, $policy ) = @_;
    return Selecto::DataRules::_copy_plain( $value, Selecto::Limits->new,
        'invalid_domain_overlay', 'policy overlay' )
      if $policy;
    return ref($value) ? dclone($value) : $value;
}

sub _value_key {
    my ($value) = @_;
    my $key = eval {
        Cpanel::JSON::XS->new->canonical(1)->allow_nonref(1)->encode($value);
    };
    return defined($key) ? $key : ( ref($value) || 'scalar' ) . ':' . "$value";
}

1;

__END__



=head1 NAME



Selecto::Domain::DSL - fluent builder for portable Selecto domain overlays



=head1 SYNOPSIS



  use Selecto;



  my $overlay = Selecto::Domain::DSL->define(sub {

      my ($dsl) = @_;

      $dsl->source_column(total => {label => 'Order total', format => 'currency'})

          ->source_redact_fields('internal_margin')

          ->write_field(status => {updatable => 1})

          ->capability('orders.export' => {operations => ['read']});

  });



  my ($orders, $diagnostics) = Selecto::Domain->compose($generated_contract, $overlay);

  # $diagnostics = {overlay_count => 1, warnings => [...], errors => []}



=head1 DESCRIPTION



Overlays keep application-owned customization separate from generated or

shared domain contracts. An overlay is an ordinary hash in the canonical

domain format containing only what it changes; this module is a

convenience for building one. It stores data only and never runs SQL or

callbacks.



L<Selecto::Domain/compose> merges overlays deterministically: maps

deep-merge (so the C<source_column> above adds a label to the existing

C<total> column), C<extensions> and the C<redact_fields> of the domain, its

source and its schemas append uniquely, and other lists and scalar values are

replaced by later overlays. The result is parsed strictly, and invalid shapes

fail with C<invalid_domain_overlay>.



=head1 CONSTRUCTORS



=head2 define



  my $hash = Selecto::Domain::DSL->define(sub { my ($dsl) = @_; ... });



Runs the callback with a new builder and returns the overlay hash.



=head2 new, overlay, build



C<new> returns an empty builder; C<overlay> (alias C<build>) returns a copy

of the hash built so far.



=head1 BUILDER METHODS



Every method returns the builder. Methods taking C<($name, %config)> or

C<($name, \%config)> set the named entry at the path shown, replacing an

earlier entry of the same name within this overlay.



  source(%config)                     source (deep-merged)

  source_column($name, ...)           source.columns.NAME

  source_association($name, ...)      source.associations.NAME

  schema($name, ...)                  schemas.NAME

  schema_association($schema, $name, ...)  schemas.SCHEMA.associations.NAME

  join($name, ...)                    joins.NAME

  column($name, ...)                  columns.NAME

  filter, function, detail_action, source_relationship, choice_source,

  action, capability, jsonb_schema    the section of the same name

  path_alias($name, $path)            path_aliases.NAME

  component($name, $value)            components.NAME

  query_member($kind, $name, ...)     query_members.KIND.NAME

  query_segment, query_projection, query_ordering, query_view

                                      query_library.segments/... .NAME

  co_domain($name, ...)               co_domains.NAME

  imports(%config)                    imports (deep-merged)

  write_operation, write_field, write_relationship, write_transition,

  write_hook                          writes.operations/fields/... .NAME

  write_tenant_scope(%config)         writes.scope.tenant (deep-merged)

  field_rule($field, %check)          append writes.fields.FIELD.rules

  relationship_rule($rel, %check)     append writes.relationships.REL.rules

  input_rule($action, $input, %check) append actions.ACTION.inputs.INPUT.rules

  normalize_field($field, @steps)     writes.fields.FIELD.normalize

  normalize_input($action, $input, @steps)

                                      actions.ACTION.inputs.INPUT.normalize

  write_validation, write_constraint refuse inert legacy forms with replacements

  redact_fields(@fields), source_redact_fields(@fields), extensions(@values)

                                      appended uniquely

  default_selected(@fields), required_selected(@fields), required_order_by(@entries)

                                      replaced

  section($name, $value)              any top-level key



Field-local rules are ordinary hashes:

  $d->field_rule(quantity => gt => 0, message => 'Use a positive quantity.')
    ->normalize_field(reference => 'trim', 'uppercase');

Write checks default to complete candidate state and required enforcement.
Input rules default to their action's execution operation. Authored messages
apply only to failed outcomes; evaluation errors keep stable code messages.
See F<docs/field-rules-authoring.md>
for conditions, comparisons, stages and fifteen checked scenarios.

=head1 SEE ALSO



L<Selecto>, L<Selecto::Domain>, L<Selecto::Domain::Overlay>,

L<Selecto::Domain::Registry>



=head1 AUTHOR



Chris Rohlfs <seeken@gmail.com>



=head1 COPYRIGHT AND LICENSE



This software is Copyright (c) 2026 by Chris Rohlfs.



This is free software, licensed under:



  The Artistic License 2.0 (GPL Compatible)



=cut
