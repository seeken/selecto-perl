package Selecto::Domain;

use 5.034;
use strict;
use warnings;
use Digest::SHA             qw(sha256_hex);
use Encode                  qw(encode_utf8);
use JSON::PP                ();
use Cpanel::JSON::XS        ();
use Selecto::CanonicalJSON  ();
use Hash::Util::FieldHash   qw(fieldhash);
use Scalar::Util            qw(blessed refaddr);
use POSIX                   ();
use Selecto::Domain::Loaded ();

# Detached editable copies, including when the source is a sealed private view.
sub dclone { return Selecto::Domain::Loaded::snapshot( $_[0] ); }
our $BUILDING;

# A relation's canonical fields, once worked out in a parse: refaddr =>
# [relation, fields]. Normalizing a relation's columns again gives the same
# fields, so later steps of the same parse reuse them. Set per _parse.
our $FIELDS;
use Selecto::Validation::Collector ();

sub _loaded {
    return $BUILDING ? $_[0] : Selecto::Domain::Loaded->seal( $_[0] );
}

# Library-internal memo of values derived from a loaded domain alone. A sealed
# domain never changes, so such a value holds for the domain's lifetime; the
# field hash frees it with the domain. Every loaded-metadata read goes through
# a tie, so engine code that derives the same value for every command reads
# it here instead. A domain still being built is never memoized, and a
# builder that throws memoizes nothing. Memoized values are shared: callers
# only read them, exactly like the sealed views they are derived from.
fieldhash my %DERIVED;

sub _derived {
    my ( $self, $key, $build ) = @_;
    my $memo = $DERIVED{$self};
    return $memo->{$key} if $memo && exists $memo->{$key};
    my $value = $build->($self);
    $DERIVED{$self}{$key} = $value
      if Selecto::Domain::Loaded::is_sealed($self);
    return $value;
}
use Selecto::Error            ();
use Selecto::ConfiguredDomain ();
use Selecto::DataRules        ();
use Selecto::Write::Scope     ();
use Selecto::Write::Limits    ();
use Selecto::PathAliases      ();

our $DERIVED_TENANT_FAMILY;

my %DOMAIN_KEYS = map { $_ => 1 } qw(
  schema_version domain_version domain_fingerprint name source schemas joins associations
  default_selected required_selected required_order_by required_group_by required_filters
  filters functions query_members published_views detail_actions capabilities
  source_relationships choice_sources writes actions imports editors extensions columns custom_columns
  jsonb_schemas subfilters window_functions pagination retarget redact_fields components
  query_library ratio_measures co_domains domain_dependencies operations experiences rules tenant_required require_tenant
  domain_data events json_schemas synonyms path_aliases
);
my %TOP_LEVEL = ( %DOMAIN_KEYS, database_schema => 1 );
my %SIMPLE_SOURCE = map { $_ => 1 } qw(table fields fts5_index);
my $HIDDEN_FIELDS =
  ': hidden_fields is not supported, list the fields in redact_fields';
my %RELATION      = map { $_ => 1 } qw(
  source_table values primary_key fields columns associations tenant_field redact_fields
  source_kind readonly
);

# The root source is a relation that may also name its FTS5 index; a schemas
# relation may not.
my %ROOT_SOURCE = ( %RELATION, fts5_index => 1 );
my %ASSOCIATION = map { $_ => 1 } qw(
  queryable field owner_key related_key cardinality through source_scope_key target_scope_key where
  join_strategy conditions synonyms ownership key_compare
);

# Join conditions: each compares an owner field with a target field after the
# key equality. Ordering operators compare numbers and temporal values only;
# the two sides belong to one type family.
my %CONDITION        = map { $_ => 1 } qw(left op right open);
my %CONDITION_OPS    = map { $_ => 1 } qw(eq ne lt lte gt gte);
my %CONDITION_FAMILY = (
    integer        => 'numeric',
    decimal        => 'numeric',
    string         => 'string',
    text           => 'string',
    date           => 'date',
    time           => 'time',
    utc_datetime   => 'datetime',
    naive_datetime => 'datetime',
    epoch_datetime => 'epoch_datetime',
    boolean        => 'boolean',
    uuid           => 'uuid',
);
my %CONDITION_ORDERED =
  map { $_ => 1 } qw(numeric date time datetime epoch_datetime);
my $CONDITION_LIMIT = 8;
my %JOIN            = map { $_ => 1 } qw(
  source fields on
  type name display_field dimension_key display_fallback joins alias
);
my @JOIN_TYPES = qw(left inner star_dimension right full);
my %THROUGH    = map { $_ => 1 } qw(
  table owner_key related_key source_scope_key through_scope_key target_scope_key
  where target_key_cast
);
my %COMPONENTS = map { $_ => 1 }
  qw(query_params filter_choices filter_picker_hidden_paths picker_visible_id_paths);
my %DETAIL_ACTION = map { $_ => 1 } qw(
  name description type required_fields payload capability
);
my %DETAIL_ACTION_PAYLOAD = map { $_ => 1 } qw(
  url_template target title size allow referrer_policy sandbox navigation_enabled editor target_field
);
my %EDITOR =
  map { $_ => 1 } qw(label description fields actions collections submit_label);
my %EDITOR_FIELD = map { $_ => 1 } qw(
  field label control required nullable readonly rows placeholder help section options
);
my %EDITOR_COLLECTION = map { $_ => 1 } qw(
  id label fields order_by limit empty_label
);
my %EDITOR_COLLECTION_FIELD = map { $_ => 1 } qw(field label);

# Copies: callers cannot change the parser's admission tables.
sub contract_keys {
    return {
        top_level   => [ sort keys %DOMAIN_KEYS ],
        source      => [ sort keys %ROOT_SOURCE ],
        relation    => [ sort keys %RELATION ],
        association => [ sort keys %ASSOCIATION ],
        join        => [ sort keys %JOIN ],
        through     => [ sort keys %THROUGH ],
        join_types  => [@JOIN_TYPES],
    };
}

sub _json_booleans {
    my ( $object, @keys ) = @_;
    return unless ref($object) eq 'HASH';
    for my $key (@keys) {
        next unless exists $object->{$key};
        my $value = $object->{$key};
        next if JSON::PP::is_bool($value);
        $object->{$key} = $value ? JSON::PP::true : JSON::PP::false;
    }
}

sub _contract_objects {
    return ref( $_[0] ) eq 'HASH' ? values %{ $_[0] } : ();
}

# Context matters: a literal, option, or inline cell named 'hidden' is data.
sub _contract_json_booleans {
    my ($contract) = @_;

    # The engine coalesces undefined aliases before applying its boolean test.
    # Emitting false for one undefined alias beside a true defined alias would
    # manufacture a conflict when the exported contract is parsed again.
    my $tenant_required = $contract->{tenant_required}
      // $contract->{require_tenant} // 0;
    for my $key (qw(tenant_required require_tenant)) {
        $contract->{$key} = $tenant_required
          if exists( $contract->{$key} ) && !defined( $contract->{$key} );
    }
    _json_booleans( $contract, qw(tenant_required require_tenant) );
    my @relations =
      ( $contract->{source}, _contract_objects( $contract->{schemas} ) );
    for my $relation (@relations) {
        next unless ref($relation) eq 'HASH';
        for my $column ( _contract_objects( $relation->{columns} ) ) {
            _json_booleans(
                $column,
                qw(hidden internal redacted nullable selectable filterable
                  sortable groupable detail_selectable query_filterable aggregatable)
            );
        }
        for my $association ( _contract_objects( $relation->{associations} ) ) {
            next
              unless ref($association) eq 'HASH'
              && ref( $association->{conditions} ) eq 'ARRAY';
            _json_booleans( $_, 'open' ) for @{ $association->{conditions} };
        }
    }
    for my $column ( _contract_objects( $contract->{columns} ) ) {
        _json_booleans(
            $column, qw(hidden internal redacted nullable selectable filterable
              sortable groupable detail_selectable query_filterable aggregatable)
        );
    }
    my $components =
      ref( $contract->{components} ) eq 'HASH' ? $contract->{components} : {};
    _json_booleans( $components, 'query_params' );
    for my $choice ( _contract_objects( $components->{filter_choices} ) ) {
        _json_booleans( $choice, 'picker_hidden' );
    }
    for my $co ( _contract_objects( $contract->{co_domains} ) ) {
        _json_booleans( $co->{search}, 'rank' ) if ref($co) eq 'HASH';
    }
    for my $action ( _contract_objects( $contract->{actions} ) ) {
        next unless ref($action) eq 'HASH';
        _json_booleans( $action, 'prerequisite_column' );
        _json_booleans( $action->{confirmation}, 'required' );
        my $inputs = $action->{inputs} // {};
        for my $input (
              ref($inputs) eq 'HASH'  ? values %$inputs
            : ref($inputs) eq 'ARRAY' ? @$inputs
            :                           ()
          )
        {
            _json_booleans( $input, 'required' );
        }
    }
    for my $action ( _contract_objects( $contract->{detail_actions} ) ) {
        _json_booleans( $action->{payload}, 'navigation_enabled' )
          if ref($action) eq 'HASH';
    }
    for my $editor ( _contract_objects( $contract->{editors} ) ) {
        next unless ref($editor) eq 'HASH';
        for my $entry (
            ref( $editor->{fields} ) eq 'ARRAY' ? @{ $editor->{fields} } : () )
        {
            _json_booleans( $entry, qw(required nullable readonly) );
        }
    }
    my $writes =
      ref( $contract->{writes} ) eq 'HASH' ? $contract->{writes} : {};
    _json_booleans( $writes->{row_revision}, 'required' );
    for my $operation ( _contract_objects( $writes->{operations} ) ) {
        _json_booleans( $operation, qw(enabled bulk require_filter) );
        my $count = ref($operation) eq 'HASH' ? $operation->{expected_cardinality} : undef;
        $operation->{expected_cardinality} = [ $count->[0], map { 0 + $_ } @$count[ 1 .. $#$count ] ]
          if ref($count) eq 'ARRAY' && !grep { !defined || ref || !/\A[0-9]+\z/ } @$count[ 1 .. $#$count ];
    }
    for my $field ( _contract_objects( $writes->{fields} ) ) {
        _json_booleans( $field, qw(insertable updatable required write_once) );
    }
    my $scope = ref( $writes->{scope} ) eq 'HASH' ? $writes->{scope} : {};
    _json_booleans( $scope->{tenant}, 'required' );
    for my $relationship ( _contract_objects( $writes->{relationships} ) ) {
        next unless ref($relationship) eq 'HASH';
        _json_booleans( $relationship,
            qw(writable delete_missing required cascade_delete cascade_update)
        );
        _contract_json_booleans( $relationship->{domain} )
          if ref( $relationship->{domain} ) eq 'HASH';
    }
    return $contract;
}

sub contract_json {
    my ($self) = @_;
    my $contract = $self->contract;
    unless ( defined $contract ) {
        my $copy = bless {%$self}, ref($self);
        delete $copy->{required_predicate};
        $contract = $copy->as_contract;
    }
    $self->_restore_shared_tables($contract);
    return _contract_json_booleans($contract);
}

sub new {
    my ( $class, %args ) = @_;
    my $self = $class->_new_part(%args) // return;
    _validation( sub { $self->_refuse_unsafe_paths }, [] );
    return $self;
}

# A part of a loaded domain: its paths were judged with the whole.
sub _new_part {
    my ( $class, %args ) = @_;
    Selecto::Error->throw( 'invalid_field_rules',
'writes/actions authoring requires Domain->parse with canonical source.source_table'
    ) if exists( $args{writes} ) || exists( $args{actions} );
    _reject_unknown( _hidden_fields( \%args ), {}, 'domain' );
    _refuse_short_form_redaction( $args{redact_fields}, ['redact_fields'] );
    my $self = $class->_construct(%args);
    return if _collector() && !$self;
    _validation(
        sub { Selecto::PathAliases->declarations( \%args ) },
        ['path_aliases']
    ) if exists $args{path_aliases};
    $self->validate_query_library;
    if ( exists $args{path_aliases} ) {
        $self->_load_path_aliases(
            \%args,
            sub {
                my ($relation) = @_;
                my $associations = ( $relation // $self )->associations;
                return {
                    map { ( $_ => { to => $associations->{$_} } ) }
                      keys %$associations
                };
            }
        );
        $self->_refresh_fingerprint;
    }
    return _loaded($self);
}

# Canonical parsing attaches its full schema graph before library validation.
sub _construct {
    my ( $class, %args ) = @_;
    require Selecto::Tenant::Context;
    my $tenant_required =
      Selecto::Tenant::Context->boolean( $args{tenant_required}
          // $args{require_tenant} // 0,
        'domain tenant_required' );
    Selecto::Error->throw( 'invalid_tenant_context',
        'domain requirement aliases conflict' )
      if defined( $args{tenant_required} )
      && defined( $args{require_tenant} )
      && $tenant_required !=
      Selecto::Tenant::Context->boolean( $args{require_tenant},
        'domain require_tenant' );
    my $before_fields = _collector() ? _collector()->count : 0;
    my $fields =
      _normalize_fields( $args{fields}, 'fields', $args{field_path} );
    return if _collector() && _collector()->count > $before_fields;
    my %associations;
    my $input = $args{associations} // {};
    _object( $input, 'associations' );

    for my $name ( keys %$input ) {
        my $association_name = _identifier( $name, 'association' );
        $associations{$association_name} =
          blessed( $input->{$name} )
          && $input->{$name}->isa('Selecto::Domain::Association')
          ? $input->{$name}
          : Selecto::Domain::Association->new(
            name         => $association_name,
            owner_fields => $fields,
            value        => $input->{$name},
          );
    }
    my $self = bless {
        name         => _required_string( $args{name}, 'name' ),
        table        => _identifier( $args{table}, 'table' ),
        fields       => $fields,
        associations => \%associations,
        components   => (
            _validation( sub { _normalize_components( $args{components} ) },
                ['components'] ) // {}
        ),
        query_library => (
            _validation(
                sub { _normalize_query_library( $args{query_library} ) },
                ['query_library'] ) // {}
        ),
        co_domains => (
            _validation( sub { _normalize_co_domains( $args{co_domains} ) },
                ['co_domains'] ) // {}
        ),
        domain_dependencies => (
            _validation(
                sub {
                    _normalize_domain_dependencies(
                        $args{domain_dependencies} );
                },
                ['domain_dependencies']
            ) // []
        ),
        operations => (
            _validation(
                sub {
                    _normalize_consumer_registry( $args{operations},
                        'operations' );
                },
                ['operations']
            ) // {}
        ),
        experiences => (
            _validation(
                sub {
                    _normalize_consumer_registry( $args{experiences},
                        'experiences' );
                },
                ['experiences']
            ) // {}
        ),
        detail_actions     => {},
        rules              => undef,
        primary_key        => undef,
        fts5_index         => _normalize_fts5_index( $args{fts5_index} ),
        required_predicate =>
          _check_predicate_depth( $args{required_predicate} ),
        tenant_field    => $args{tenant_field},
        tenant_required => $tenant_required,
    }, $class;
    my $primary = $args{primary_key}
      // ( exists( $fields->{id} ) ? 'id' : ( sort keys %$fields )[0] );
    my @primary = ref($primary) eq 'ARRAY' ? @$primary : ($primary);
    my %primary;
    Selecto::Error->throw( 'invalid_domain',
        'primary key must contain distinct root fields' )
      unless @primary
      && !grep { $primary{ _identifier( $_, 'primary key' ) }++ } @primary;
    Selecto::Error->throw( 'invalid_domain',
        'primary key must be a root field' )
      if grep { !exists $fields->{$_} } @primary;
    $self->{primary_key} = ref($primary) eq 'ARRAY' ? [@primary] : $primary;

    if ( defined( $self->{tenant_field} ) ) {
        $self->{tenant_field} =
          _identifier( $self->{tenant_field}, 'tenant field' );
        Selecto::Error->throw( 'invalid_domain',
            'tenant field must be a root field' )
          unless exists $fields->{ $self->{tenant_field} }
          || _collector();    # The check names the table that lacks it.
    }
    for my $association ( values %associations ) {
        Selecto::Error->throw(
            'invalid_domain',
            'an owned association must match the whole primary key of its parent',
            { association => $association->name }
          )
          if defined( $association->ownership )
          && !_whole_key( \@primary, $association->owner_key,
            $association->source_scope_key,
            $association->source_tenant_field );
        Selecto::Error->throw(
            'invalid_domain',
            'association tenant fields must be relation fields',
            {
                association => $association->name,
                code        => 'foreign_key_tenant_scope_undeclared'
            },
          )
          if defined( $association->source_tenant_field )
          && !exists( $fields->{ $association->source_tenant_field } )
          || defined( $association->target_tenant_field )
          && !
          exists( $association->fields->{ $association->target_tenant_field } );
        if ( defined $association->source_scope_key ) {
            Selecto::Error->throw(
                'invalid_domain',
                'association source scope key must be a root field',
                { association => $association->name },
            ) unless exists $fields->{ $association->source_scope_key };
            Selecto::Error->throw(
                'invalid_domain',
                'association target scope key must be queryable',
                { association => $association->name },
              )
              unless
              exists $association->fields->{ $association->target_scope_key };
        }
        if ( my $through = $association->through ) {
            if ( defined $through->{source_scope_key} ) {
                Selecto::Error->throw(
                    'invalid_domain',
                    'through association source scope key must be a root field',
                    { association => $association->name },
                ) unless exists $fields->{ $through->{source_scope_key} };
                Selecto::Error->throw(
                    'invalid_domain',
                    'through association target scope key must be queryable',
                    { association => $association->name },
                  )
                  unless
                  exists $association->fields->{ $through->{target_scope_key} };
            }
        }
        next unless $association->join_mode eq 'star_dimension';
        Selecto::Error->throw(
            'invalid_domain',
            'star dimension key must be a root field',
            {
                association   => $association->name,
                dimension_key => $association->dimension_key
            },
        ) unless exists $fields->{ $association->dimension_key };
        Selecto::Error->throw(
            'invalid_domain',
            'star dimension key must match the association owner key',
            { association => $association->name },
        ) unless $association->dimension_key eq $association->owner_key;
    }
    if ( defined( $args{detail_actions} ) ) {
        $self->{detail_actions} =
          _validate_detail_actions( $self, $args{detail_actions}, );
    }
    $self->{rules} =
      _validation( sub { Selecto::DataRules->parse( $args{rules} ) },
        ["rules"] )
      if defined $args{rules};
    $self->_refresh_fingerprint;
    return $self;
}

sub _refresh_fingerprint {
    my ($self) = @_;
    my $fingerprint_value = {
        name         => $self->{name},
        table        => $self->{table},
        fields       => $self->{fields},
        associations => {
            map { $_ => $self->{associations}{$_}->fingerprint_value }
            sort keys %{ $self->{associations} }
        },
        primary_key        => $self->{primary_key},
        required_predicate => _expression_value( $self->{required_predicate} ),
        tenant_field       => $self->{tenant_field},
    };
    $fingerprint_value->{components} = $self->{components}
      if keys %{ $self->{components} };
    $fingerprint_value->{path_aliases} = $self->{path_aliases}
      if $self->{path_aliases};
    $fingerprint_value->{fts5_index} = $self->{fts5_index}
      if defined $self->{fts5_index};
    $fingerprint_value->{query_library} = $self->{query_library}
      if keys %{ $self->{query_library} };
    $fingerprint_value->{co_domains} = $self->{co_domains}
      if keys %{ $self->{co_domains} };
    $fingerprint_value->{domain_dependencies} = $self->{domain_dependencies}
      if @{ $self->{domain_dependencies} };
    $fingerprint_value->{operations} = $self->{operations}
      if keys %{ $self->{operations} };
    $fingerprint_value->{experiences} = $self->{experiences}
      if keys %{ $self->{experiences} };
    $fingerprint_value->{detail_actions} = $self->{detail_actions}
      if keys %{ $self->{detail_actions} };

    # Derived domains keep the governed surface of their contract.
    my $contract = $self->{contract};
    $fingerprint_value->{tenant_required} = 1 if $self->{tenant_required};

    # A derived domain must retain every SQL-affecting contract declaration,
    # including required query policy and schema/field expression metadata.
    # A published fingerprint is a label, not input to its own generation.
    if ( ref($contract) eq 'HASH' ) {
        $fingerprint_value->{contract} = {
            map  { ( $_ => $contract->{$_} ) }
            grep { $_ ne 'domain_fingerprint' } keys %$contract
        };
    }
    for my $key (
        qw(write_tenant_scope write_may_leave write_shared _tenant_family _read_prefix))
    {
        $fingerprint_value->{$key} = $self->{$key} if defined $self->{$key};
    }
    $fingerprint_value->{_tenant_carry} =
      [ map { _limit_value($_) } @{ $self->{_tenant_carry} } ]
      if $self->{_tenant_carry};
    $fingerprint_value->{authored_predicates} =
      [ map { _expression_value($_) }
          @{ $self->{_selecto_authored_predicates} } ]
      if $self->{_selecto_authored_predicates};
    my $json = Selecto::CanonicalJSON->encode($fingerprint_value);
    $self->{fingerprint} = 'sha256:' . sha256_hex( encode_utf8($json) );
    return $self;
}

# A host predicate nested deeper than the expression depth limit (counted as
# the configured-domain identity walk counts it, below the domain) is refused
# with a typed error before it is fingerprinted, compiled or sent anywhere.
sub _check_predicate_depth {
    my ($predicate) = @_;
    return $predicate unless ref $predicate;
    require Selecto::Limits;
    my $limit = Selecto::Limits->new->get('max_expression_depth') - 2;
    my @stack = ( [ $predicate, 0 ] );
    my %active;
    while ( my $entry = pop @stack ) {
        my ( $value, $depth ) = @$entry;
        Selecto::Error->throw(
            'invalid_query',
            'required predicate is nested too deeply',
            { reason => 'expression_depth' }
        ) if $depth > $limit;

        # A required predicate is domain metadata: it names this domain's
        # fields and has no engine that could govern another domain's query.
        Selecto::Error->throw( 'invalid_domain',
            'a required predicate cannot contain a subquery' )
          if blessed($value)
          && $value->isa('Selecto::Expression')
          && ( $value->{kind} // '' ) eq 'quantified';
        my $type = Scalar::Util::reftype($value) // next;
        next if $active{ refaddr($value) }++;
        push @stack,
          map { [ $_, $depth + 1 ] }
          $type eq 'HASH' ? values(%$value) : $type eq 'ARRAY' ? @$value : ();
    }
    return $predicate;
}

sub with_required_predicate {
    my ( $self, $predicate ) = @_;
    _check_predicate_depth($predicate);
    my $copy = bless {%$self}, ref($self);
    $copy->{required_predicate} = $predicate;
    return _loaded( $copy->_refresh_fingerprint );
}

# Some hosts have role-dependent ownership boundaries over the same relation.
# Derive a request-local domain with the boundary selected by trusted host
# context; never mutate the portable domain shared by other requests.
sub with_tenant_field {
    my ( $self, $field ) = @_;
    $field = _identifier( $field, 'tenant field' );
    Selecto::Error->throw( 'invalid_domain',
        'tenant field must be a source field' )
      unless exists $self->{fields}{$field};
    Selecto::Error->throw(
        'invalid_domain',
        'writes.scope.may_leave cannot name a tenant field: a row never leaves its tenant',
        { field => $field }
    ) if grep { $_ eq $field } @{ $self->{write_may_leave} // [] };
    Selecto::Write::Scope::refuse_shared('a tenant field')
      if $self->{write_shared};
    Selecto::Write::Scope->check_shared_tables( $self->{contract},
        $self->{table} => 'with_tenant_field' )
      if $self->{contract};
    my $copy = bless {%$self}, ref($self);
    $copy->{tenant_field} = $field;

    # A tenant column that the document leaves out: its paths are judged with it.
    # One host names few fields, so each is judged once for each loaded domain.
    _derived(
        $self,
        "paths of $field",
        sub { $copy->_refuse_unsafe_paths; return 1 }
    ) unless defined $self->{tenant_field};
    return _loaded( $copy->_refresh_fingerprint );
}

# Refuses a domain that code gives, by the rules for a document. Its paths are named
# as Domain->new takes them.
sub _refuse_unsafe_paths {
    my ($self) = @_;
    require Selecto::Domain::Check::Paths;
    if ( defined $self->{contract} ) {
        my $contract = $self->_restore_shared_tables( _clone_with_rules( $self->{contract} ) );
        $contract->{source}{tenant_field} = $self->{tenant_field};
        return Selecto::Domain::Check::Paths->refuse($contract);
    }
    my ( %schemas, %joins, %at );
    my $associations = _portable_associations( $self->{associations}, [], \%schemas, \%joins );
    my @paths        = map { [$_] } keys %{ $self->{associations} };
    while ( my $path = shift @paths ) {
        my $in = $self->{associations};
        $in = $in->{$_}->associations for @$path;
        $at{ _portable_schema_name(@$path) } = [ map { ( 'associations', $_ ) } @$path ];
        $at{ _portable_schema_name( @$path, 'through' ) } = [ ( map { ( 'associations', $_ ) } @$path ), 'through' ];
        push @paths, map { [ @$path, $_ ] } keys %$in;
    }
    return Selecto::Domain::Check::Paths->refuse(
        {
            source => {
                source_table => $self->{table},
                primary_key  => $self->primary_key,
                tenant_field => $self->{tenant_field},
                columns      => $self->{fields},
                associations => $associations,
            },
            schemas => \%schemas,
        },
        sub {
            my ( $kind, @rest ) = @{ $_[0] };
            return \@rest unless $kind eq 'schemas';
            my $at = $at{ shift @rest };
            return [ @$at, map { $_ eq 'tenant_field' ? 'target_tenant_field' : $_ } @rest ];
        }
    );
}

# Action prerequisite columns (can_<action>) a host must not show this request,
# because the action itself is hidden. The columns, their filter choices and
# their fields are removed; the actions keep prerequisite_column false so a
# re-parse of the contract does not bring them back.
sub without_action_prerequisites {
    my ( $self, @action_ids ) = @_;
    my $derived = $self->action_prerequisite_fields;
    my @hidden  = grep { defined $derived->{$_} } @action_ids;
    return $self unless @hidden;
    my %remove = map { $derived->{$_} => 1 } @hidden;
    my @remove = sort keys %remove;

    my $copy = bless {%$self}, ref($self);
    $copy->{fields} = { %{ $self->{fields} } };
    delete @{ $copy->{fields} }{@remove};
    my $contract = _clone_with_rules( $self->{contract} );
    delete @{ $contract->{source}{columns} }{@remove};
    $contract->{source}{fields} =
      [ grep { !$remove{$_} } @{ $contract->{source}{fields} } ];
    $contract->{actions}{$_}{prerequisite_column} = JSON::PP::false for @hidden;

    if (   ref( $contract->{components} ) eq 'HASH'
        && ref( $contract->{components}{filter_choices} ) eq 'HASH' )
    {
        delete @{ $contract->{components}{filter_choices} }{@remove};
    }
    $copy->{contract} = $contract;

    # The stored schema 2 document no longer describes this copy; as_document
    # migrates the changed contract instead.
    delete $copy->{schema_v2_document};
    if ( ref( $self->{components}{filter_choices} ) eq 'HASH' ) {
        $copy->{components} = dclone( $self->{components} );
        delete @{ $copy->{components}{filter_choices} }{@remove};
    }
    return _loaded( $copy->_refresh_fingerprint );
}

# {action id => field} for the action prerequisite columns this domain has.
sub action_prerequisite_fields {
    my ($self) = @_;
    my $contract = $self->{contract};
    my $columns =
      ref($contract) eq 'HASH' && ref( $contract->{source} ) eq 'HASH'
      ? $contract->{source}{columns}
      : undef;
    return {} unless ref($columns) eq 'HASH';
    return {
        map { ( $columns->{$_}{action_prerequisites} => $_ ) }
        grep {
                 exists( $self->{fields}{$_} )
              && ref( $columns->{$_} ) eq 'HASH'
              && defined( $columns->{$_}{action_prerequisites} )
        } sort keys %$columns
    };
}

# The checker uses these same validation stages, collecting independent failures.
# Ordinary parsing still throws the original exception at the original stage:
# with no check collecting, a stage is just its callback. The finding path may
# be a callback too, so a stage in a loop builds it only for a check.
sub _validation {
    my ( $run, $path ) = @_;
    return $run->() unless $Selecto::Validation::Collector::CURRENT;
    return Selecto::Validation::Collector->capture( $run,
        ref($path) eq 'CODE' ? $path->() : $path );
}
sub _collector  { Selecto::Validation::Collector->current }

sub check {
    my ( $class, $document, %options ) = @_;
    require Selecto::Domain::Check;
    return Selecto::Domain::Check->check( $class, $document, %options );
}

sub parse {
    my ( $class, $document, %options ) = @_;
    return $class->_load( $document, 1, %options );
}

# A part of a loaded domain: a relation that a query starts on, or the domain of a
# write relationship. Its paths were judged with the whole.
sub _parse_part {
    my ( $class, $document, %options ) = @_;
    return $class->_load( $document, 0, %options );
}

sub _load {
    my ( $class, $document, $whole, %options ) = @_;
    my $nested = $BUILDING;
    local $BUILDING = 1;
    require Selecto::Domain::Check;
    my $text = !ref($document);
    $document = Selecto::Domain::Check->input( $document, native => 1 )
      unless $nested;

    # First, as the parser may meet the same fault later and name it less exactly.
    if ( $whole && !$nested ) {
        require Selecto::Domain::Check::Paths;
        if ( ref($document) eq 'HASH' && !ref( $document->{tenant} ) ) {
            Selecto::Write::Scope->check_shared_tables($document);
            Selecto::Write::Scope->check_declared_tenants($document);
        }
        Selecto::Domain::Check::Paths->refuse( $document, undef, text => $text );
    }
    my $domain = $class->_parse( $document, %options );
    unless ($nested) {
        my $errors = Selecto::Domain::Check->declarations($document);
        Selecto::Error->throw(
            'invalid_domain',
            'domain declaration failed validation',
            { errors => $errors }
        ) if @$errors;
    }
    return $nested ? $domain : Selecto::Domain::Loaded->seal($domain);
}

sub _parse {
    my ( $class, $document, %options ) = @_;
    local $FIELDS = {};
    my $strict = exists( $options{strict} ) ? $options{strict} : 1;
    my $raw;
    if ( ref($document) ) {
        $raw = $document;
    }
    else {
        my $ok = eval {
            $raw = Cpanel::JSON::XS->new->allow_nonref(0)->decode($document);
            1;
        };
        Selecto::Error->throw(
            'invalid_domain',
            'domain JSON is malformed',
            { parser => 'Cpanel::JSON::XS' }
        ) unless $ok;
    }
    _object( $raw, 'domain' );

  # Domain schema 2 (certification specification 3.0): its rules first, then the
  # version 1 form the rest of this parser reads. The fingerprint is computed.
    require Selecto::Domain::SchemaV2;
    unless ( $options{_nested} || $options{_schema_v2_admission} ) {
        my $errors = Selecto::Domain::SchemaV2->fingerprint_errors($raw);
        if (@$errors) {
            if (my $collector = _collector()) {
                push @{ $collector->errors }, @$errors;
            } else {
                Selecto::Error->throw( 'invalid_domain',
                    'domain fingerprint cannot represent submitted JSON',
                    { errors => $errors } );
            }
        }
    }
    if ( Selecto::Domain::SchemaV2->is_version_2( $raw->{schema_version} ) ) {
        my $errors = Selecto::Domain::SchemaV2->validate(
            $raw, $options{_fingerprint_source}
        );
        Selecto::Error->throw(
            q{invalid_domain},
            "domain schema 2: $errors->[0]{code}",
            {
                reason => $errors->[0]{code},
                path   => $errors->[0]{path},
                errors => $errors
            }
        ) if @$errors;

      # The computed fingerprint is the domain's identity, so the version 1 form
      # carries it as domain_fingerprint (the canonical API reads it there).
        my $fingerprint =
          $options{_nested}
          ? undef
          : Selecto::Domain::SchemaV2->fingerprint($raw);
        my $v1 = Selecto::Domain::SchemaV2->to_version_1($raw);
        $v1->{domain_fingerprint} = $fingerprint if defined $fingerprint;
        my $domain = $class->parse( $v1, %options, _schema_v2_admission => 1 );
        return if _collector() && !$domain;
        $domain->{schema_version} = 2;
        if ( !$options{_nested} ) {
            $domain->{fingerprint} = $fingerprint;

            # The schema 2 document itself, for as_document and compose.
            my $document = Selecto::Domain::SchemaV2->copy($raw);
            delete $document->{domain_fingerprint};
            $domain->{schema_v2_document} = $document;
            $domain->_refresh_fingerprint if $DERIVED_TENANT_FAMILY;
        }
        return $domain;
    }
    require Selecto::Tenant::Context;
    for my $registry (qw(schemas joins writes actions)) {
        _object( $raw->{$registry}, $registry ) if exists $raw->{$registry};
    }
    Selecto::Tenant::Context->boolean( $raw->{$_}, "domain $_" )
      for grep { defined $raw->{$_} } qw(tenant_required require_tenant);
    Selecto::Error->throw( 'invalid_tenant_context',
        'domain requirement aliases conflict' )
      if defined( $raw->{tenant_required} )
      && defined( $raw->{require_tenant} )
      && Selecto::Tenant::Context->boolean( $raw->{tenant_required},
        'domain tenant_required' ) !=
      Selecto::Tenant::Context->boolean( $raw->{require_tenant},
        'domain require_tenant' );
    if ( defined( $raw->{query_library} ) ) {
        require Selecto::ConfiguredDomain;
        Selecto::ConfiguredDomain->admit_library( $raw->{query_library} );
    }
    _reject_unknown( $strict ? $raw : _hidden_fields($raw),
        $options{_nested} ? \%DOMAIN_KEYS : \%TOP_LEVEL, 'domain' );

    # Relation source_kind/readonly and event payload schemas are checked in
    # every mode, exactly as validate_schema checks them.
    require Selecto::Domain::Schema;
    _validation(
        sub {
            if ( my $error = Selecto::Domain::Schema->metadata_error($raw) ) {
                Selecto::Error->throw(
                    'invalid_domain',
                    "domain metadata: $error->{code} at "
                      . join( '.', @{ $error->{path} } ),
                    {
                        reason => $error->{code},
                        path   => $error->{path},
                        (
                            _collector()
                            ? (
                                errors =>
                                  Selecto::Domain::Schema->metadata_errors(
                                    $raw)
                              )
                            : ()
                        )
                    }
                );
            }
        }
    );

    # fts5_index is a root source key: a schemas relation naming one is
    # refused in every mode, referenced by an association or not.
    if ( ref( $raw->{schemas} ) eq 'HASH' ) {
        for my $id ( sort keys %{ $raw->{schemas} } ) {
            Selecto::Error->throw(
                'invalid_domain',
                "schema $id: fts5_index is a root source key",
                {
                    reason => 'fts5_index_not_root',
                    path   => [ 'schemas', $id, 'fts5_index' ]
                }
              )
              if ref( $raw->{schemas}{$id} ) eq 'HASH'
              && exists $raw->{schemas}{$id}{fts5_index};
        }
    }

    # A top-level tenant is schema 2's: ignored here, the domain would load
    # without its tenant, so it refuses even when the parse is not strict.
    _reject_unknown( { tenant => $raw->{tenant} }, {}, 'domain' )
      if exists $raw->{tenant};
    _required_key( $raw, 'source', 'domain' );
    _object( $raw->{source}, 'source' );
    _normalize_fts5_index( $raw->{source}{fts5_index} )
      if defined $raw->{source}{fts5_index};

    if ( exists $raw->{source}{source_table} ) {
        return $class->_parse_canonical(
            $raw, $raw->{source}, $strict,
            $options{_schema_v2_admission},
            $options{_diagnostic_source_path},
            $options{_nested}
        );
    }

    Selecto::Error->throw( 'invalid_field_rules',
'writes/actions authoring requires the canonical source.source_table form; source.table cannot enforce these declarations'
    ) if exists( $raw->{writes} ) || exists( $raw->{actions} );
    _reject_unknown(
        $strict ? $raw->{source} : _hidden_fields( $raw->{source} ),
        \%SIMPLE_SOURCE, 'source' );
    _refuse_short_form_redaction( $raw->{redact_fields}, ['redact_fields'] );
    _refuse_short_form_redaction( $raw->{source}{redact_fields},
        [ 'source', 'redact_fields' ] );
    _refuse_short_form_redaction( [$_], [ 'columns', $_ ] ) for _marked_columns($raw);
    _required_key( $raw,           'name',   'domain' );
    _required_key( $raw->{source}, 'table',  'source' );
    _required_key( $raw->{source}, 'fields', 'source' );
    my $domain = $class->new(
        name                => $raw->{name},
        table               => $raw->{source}{table},
        fields              => $raw->{source}{fields},
        field_path          => [ 'source', 'fields' ],
        fts5_index          => $raw->{source}{fts5_index},
        associations        => $raw->{associations} // {},
        components          => $raw->{components},
        query_library       => $raw->{query_library},
        co_domains          => $raw->{co_domains},
        domain_dependencies => $raw->{domain_dependencies},
        operations          => $raw->{operations},
        experiences         => $raw->{experiences},
        detail_actions      => $raw->{detail_actions},
        rules               => $raw->{rules},
        tenant_required => $raw->{tenant_required} // $raw->{require_tenant},
        (
            exists( $raw->{path_aliases} )
            ? ( path_aliases => $raw->{path_aliases} )
            : ()
        ),
    );
    return if _collector() && !$domain;
    return _apply_required_filters( $domain, $raw->{required_filters} );
}

sub _clone_with_rules {
    my ( $raw, %options ) = @_;
    require Selecto::Domain::Check;

    # Preserve canonical rules, write validators and action values before
    # Storable sees them. Nested relationship domains are in the same write
    # component. Unrelated domain components retain their established paths.
    my %policy;
    for my $part (qw(rules writes actions)) {
        next unless exists $raw->{$part};
        # writes contains whole nested domains, not one expression. The
        # universal domain boundary already bounds that tree; expression-sized
        # copy budgets would reject wide valid trees before child admission.
        my $limits = $part eq 'writes'
          ? Selecto::Limits->new(
            max_expression_nodes => Selecto::Domain::Check::MAX_BYTES(),
            max_state_bytes      => Selecto::Domain::Check::MAX_BYTES(),
          )
          : Selecto::Limits->new;
        $policy{$part} = Selecto::DataRules::_copy_plain(
            $raw->{$part},
            $limits,
            $part eq 'rules'    ? 'invalid_data_rules_contract'
            : $part eq 'writes' ? 'invalid_write_contract'
            : 'invalid_action_contract',
            "$part contract"
        );
    }

    # Do not let Storable inspect the originals either: its integer encoding
    # can populate an IV cache on an NV-only 1.0 in the source record.
    my %other = %$raw;
    delete @other{ keys %policy };
    my $copy = $options{shared} ? \%other : dclone( \%other );
    @{$copy}{ keys %policy } = values %policy;
    return $copy;
}

sub _parse_canonical {
    my ( $class, $raw, $source, $strict, $schema_v2_admission, $source_path,
        $nested_domain )
      = @_;
    $source_path //= ['source'];
    $raw = _clone_with_rules($raw);
    my $shared_tables = $nested_domain ? [] : _take_shared_tables($raw);

    # Domains nested in write relationships may be schema 2: they load here,
    # once, into the schema 1 form every write path reads.
    _load_nested_domains( $raw, $strict ) unless $nested_domain;
    require Selecto::FieldRules;
    my $rule_origins;
    my $lowered =
      _validation( sub { [ Selecto::FieldRules->lower( $raw, shared => 1 ) ] },
        ['writes'] );
    ( $raw, $rule_origins ) = @$lowered if $lowered;
    if ( $schema_v2_admission && $lowered ) {
        _validation(
            sub {
                my $errors = Selecto::Domain::Check->rule_references($raw);
                Selecto::Error->throw(
                    'invalid_domain',
                    'domain rule references failed validation',
                    { errors => $errors }
                ) if @$errors;
            },
            ['rules']
        );
    }
    $source = $raw->{source};
    if ( _collector() ) {
        _collector()->relations->{ refaddr($source) } = $source_path;
        if ( ref( $raw->{schemas} ) eq 'HASH' ) {
            for my $id ( keys %{ $raw->{schemas} } ) {
                _collector()->relations->{ refaddr( $raw->{schemas}{$id} ) } =
                  [ 'schemas', $id ]
                  if ref( $raw->{schemas}{$id} ) eq 'HASH';
            }
        }
    }
    _validation( sub { Selecto::PathAliases->declarations($raw) },
        ['path_aliases'] )
      if exists $raw->{path_aliases};
    _reject_unknown( $strict ? $source : _hidden_fields($source),
        \%ROOT_SOURCE, 'source' );
    Selecto::Error->throw( 'invalid_domain',
        'root source must use source_table rather than values',
    ) if exists $source->{values};
    _derive_action_prerequisite_columns($raw);
    my $schemas = $raw->{schemas} // {};
    my $joins   = $raw->{joins}   // {};
    _object( $schemas, 'schemas' );
    _object( $joins,   'joins' );
    _object( $joins->{$_}, "join $_" ) for keys %$joins;
    _join_aliases($joins);
    for my $id ( sort keys %$schemas ) {
        _validation(
            sub {
                my $relation = $schemas->{$id};
                _object( $relation, "schema $id" );
                _reject_unknown(
                    $strict ? $relation : _hidden_fields($relation),
                    \%RELATION, "schema $id", [ 'schemas', $id ] );
                _canonical_fields($relation);
            }
        );
    }
    _validate_ownership( $source, $schemas, $raw->{writes} );
    my $scope_tenant =
         ref( $raw->{writes} ) eq 'HASH'
      && ref( $raw->{writes}{scope} ) eq 'HASH'
      && ref( $raw->{writes}{scope}{tenant} ) eq 'HASH'
      ? ( $raw->{writes}{scope}{tenant}{field}
          // $raw->{writes}{scope}{tenant}{tenant_field} )
      : undef;

    # a two-column root (writes.scope.tenant on one
    # column, source.tenant_field on another) makes a tenant family. Every
    # hop of its domain, and of the domains a retarget rebuilds from it
    # ($DERIVED_TENANT_FAMILY), pairs tenant columns by name.
    my ( $family, $anchors ) = _tenant_family( $source, $scope_tenant );
    my $associations =
      _canonical_associations( $source, $schemas, $joins, $strict, '', $family,
        $anchors, $raw, );
    _apply_values_foreign_key_metadata( $source, $associations, $raw->{writes},
    );
    _validation(
        sub { _validate_computed_columns( $source, $associations, $schemas ) }
    );
    _validation( sub { _validate_array_columns( $source, $schemas ) } );
    _validation( sub { _validate_storage_columns( $source, $schemas ) } );
    _validate_redact_fields( $raw, $source, $schemas );
    _validation( sub { _validate_action_eligibility( $raw, $source ) } );

    _required_key( $raw,    'name',         'domain' );
    _required_key( $source, 'source_table', 'source' );
    my $field_errors = _collector() ? _collector()->count : 0;
    my $fields       = _canonical_fields($source);
    return if _collector() && _collector()->count > $field_errors;
    return if _collector() && grep {
             @{ $_->{path} // [] } == 3
          && $_->{path}[0] eq 'source'
          && $_->{path}[1] eq 'columns'
    } @{ _collector()->errors };
    my $domain = $class->_construct(
        name            => $raw->{name},
        table           => $source->{source_table},
        fields          => $fields,
        field_path      => [ @$source_path, 'columns' ],
        associations    => $associations,
        primary_key     => $source->{primary_key} // 'id',
        fts5_index      => $source->{fts5_index},
        tenant_field    => $source->{tenant_field},
        tenant_required => $raw->{tenant_required} // $raw->{require_tenant},
        components      => $raw->{components},
        query_library   => $raw->{query_library},
        co_domains      => $raw->{co_domains},
        domain_dependencies => $raw->{domain_dependencies},
        operations          => $raw->{operations},
        experiences         => $raw->{experiences},
        rules               => $raw->{rules},
    );
    return                              if _collector() && !$domain;
    $domain->{_tenant_family} = $family if $family;
    _validation(
        sub { _apply_required_filters( $domain, $raw->{required_filters} ) },
        ["required_filters"] );
    if ( $domain->{rules} ) {
        $domain->{rules}{origins} = $rule_origins;
        my %host_persisted;
        if (   ref( $raw->{writes} ) eq 'HASH'
            && ref( $raw->{writes}{relationships} ) eq 'HASH' )
        {
            for my $rel ( keys %{ $raw->{writes}{relationships} } ) {
                my $spec = $raw->{writes}{relationships}{$rel};
                next unless ref($spec) eq 'HASH';
                my $flag = $spec->{host_persisted};
                $host_persisted{$rel} = 1
                  if ( JSON::PP::is_bool($flag) && $$flag )
                  || ( defined($flag) && !ref($flag) && $flag eq '1' );
            }
        }
        $domain->{rules}{host_persisted_paths} = \%host_persisted
          if %host_persisted;
    }
    $domain->{contract} = _clone_with_rules($raw);
    $domain->{shared_tables} = $shared_tables if @$shared_tables;

    if ( ref( $raw->{writes} ) eq 'HASH'
        && grep { exists( $raw->{writes}{$_} ) }
        qw(row_revision host_bound_fields unique_keys) )
    {
        require Selecto::Domain::WriteContract;
        my $errors =
          Selecto::Domain::WriteContract->validate_row_metadata(
            Selecto::Domain::SchemaV2::_strip_nested_domains($raw) );
        Selecto::Error->throw(
            'invalid_domain',
            'invalid governed row metadata',
            { errors => $errors }
        ) if @$errors;
    }
    $domain->{canonical_schemas} = dclone($schemas);
    $domain->{canonical_joins}   = dclone($joins);
    _validation(
        sub { _validate_value_expressions( $domain, $source, $raw->{writes} ) }
    );

    # The write scope is known before members are validated: on a two-column
    # root a member's tenant column pairs with the root column of its name.
    $domain->{write_tenant_scope} = Selecto::Write::Scope->parse_tenant(
        $raw->{writes},
        # That of a nested domain is checked with its root, which says what to add.
        ( $nested_domain ? () : ( fields => $domain->fields ) ),
        tenant_field => $source->{tenant_field},
    );

    # Without writes.scope the tenant of writes.scopes limits the writes. Reads and
    # loading do not know it, so what is wrong with it is told when a write comes.
    if ( ref( $raw->{writes} ) eq 'HASH' && defined( $raw->{writes}{scopes} )
        && !defined( $raw->{writes}{scope} ) )
    {
        my $limit = eval {
            { scope => Selecto::Write::Limits->tenant_scope( $raw->{writes},
                    fields => $domain->fields, tenant_field => $source->{tenant_field} ) };
        };
        $domain->{write_limit_scope} = $limit // { fault => $@ };
    }
    my $may_leave = Selecto::Write::Scope->parse_may_leave(
        $raw->{writes},
        fields        => $domain->fields,
        tenant_fields => [
            $source->{tenant_field},
            ( $domain->{write_tenant_scope} // {} )->{field}
        ],
    );
    $domain->{write_may_leave} = $may_leave if $may_leave;
    $domain->{write_shared} = 1
      if Selecto::Write::Scope->parse_shared(
        $raw->{writes},
        tenant => defined( $source->{tenant_field} ) ? 'source.tenant_field'
        : $domain->{write_tenant_scope} ? 'writes.scope.tenant'
        : $domain->tenant_required      ? 'tenant_required'
        :                                 undef
      );
    unless ($nested_domain) {
        _validation( sub { Selecto::Write::Scope->check_shared_tables($raw) } );
        _validation( sub { Selecto::Write::Scope->check_declared_tenants($raw) } );
    }
    require Selecto::QueryMember;
    _validation( sub { Selecto::QueryMember->validate($domain) } );
    _validation( sub { _validate_conditional_filter_choices($domain) } );
    _validation( sub { _validate_picker_visible_id_paths($domain) } );
    require Selecto::Retarget;
    _validation(
        sub {
            Selecto::Retarget->validate_config( $domain, $raw->{retarget},
                strict => $strict );
        },
        ["retarget"]
    );
    $domain->{editors} =
      _validation( sub { _validate_editors( $domain, $raw->{editors} ) },
        ["editors"] ) // {};
    $domain->{contract}{editors} = dclone( $domain->{editors} )
      if keys %{ $domain->{editors} };
    $domain->{detail_actions} =
      _validation(
        sub { _validate_detail_actions( $domain, $raw->{detail_actions} ) },
        ["detail_actions"] ) // {};
    _validation( sub { _validate_confirmations( $raw->{actions}, $domain ) } );
    _validation( sub { $domain->validate_query_library } );

    if ( exists $raw->{ratio_measures} ) {
        require Selecto::RatioMeasures;
        Selecto::RatioMeasures->definitions($domain);
    }
    _validation( sub { _validate_synonyms( $raw, $domain ) } );

    # Last, so that no declaration above can be read through an alias.
    $domain->_load_path_aliases(
        $raw,
        sub {
            my ($relation) = @_;
            my $declared =
              ( defined($relation) ? $schemas->{$relation} : $source )
              ->{associations} // {};
            return {
                map {
                    my $queryable = $declared->{$_}{queryable};
                    ( $_ => { to => $queryable, reads => $queryable } )
                } keys %$declared
            };
        }
    ) if exists $raw->{path_aliases};
    unless ($nested_domain) {
        my $fingerprint_document = _clone_with_rules($raw);
        delete $fingerprint_document->{domain_fingerprint};
        $domain->{fingerprint} =
          'sha256:'
          . sha256_hex(
            encode_utf8( Selecto::CanonicalJSON->encode($fingerprint_document) )
          );
        $domain->_refresh_fingerprint if $DERIVED_TENANT_FAMILY;
    }
    return $domain;
}

sub _load_path_aliases {
    my ( $self, $raw, $associations ) = @_;
    my $aliases = _validation(
        sub { Selecto::PathAliases->load( $raw, $self, $associations ) },
        ['path_aliases'] );
    $self->{path_aliases} = $aliases if $aliases;
    return;
}

sub _load_nested_domains {
    my ( $raw, $strict, %options ) = @_;
    require Selecto::Domain::SchemaV2;
    if ( my $collector = _collector() ) {
        $collector->{nested_checked} = 1;
    }
    my $errors = Selecto::Domain::SchemaV2->load_nested_domains(
        $raw, [],
        strict  => ( defined $strict ? $strict : 1 ),
        dry_run => $options{dry_run},
    );
    return unless @$errors;
    if ( my $collector = _collector() ) {
        push @{ $collector->errors }, @$errors;
        return;
    }
    my $first = $errors->[0];
    Selecto::Error->throw(
        'unknown_domain_key',
        'unknown keys in nested relationship domain'
          . (
            $first->{path}[-1] eq 'hidden_fields' ? $HIDDEN_FIELDS : ''
          ),
        { keys => [ $first->{path}[-1] ], path => $first->{path} }
    ) if $first->{code} eq 'unknown_domain_key';
    Selecto::Error->throw(
        q{invalid_domain},
        "nested domain: $first->{code}",
        { reason => $first->{code}, path => $first->{path}, errors => $errors }
    );
}

# What the ownership of an association or of a write relationship means.
my %OWNERSHIP = (
    owned            => 'composition',
    composition      => 'composition',
    shared_reference => 'shared_association',
    join_only        => 'join_association',
);

sub _ownership {
    my ($word) = @_;
    return undef unless defined($word) && !ref($word);
    return $OWNERSHIP{$word} // $word;
}

# Whether these columns of the parent, the owner key and those that a join
# compares besides it, name one row.
sub _whole_key {
    my ( $primary_key, $owner_key, @besides ) = @_;
    my @key = ref($primary_key) eq 'ARRAY' ? @$primary_key : $primary_key;
    my %matched = map { ( $_ => 1 ) } grep { defined && !ref } $owner_key, @besides;
    return !( grep { !$matched{$_} } @key )
      && scalar grep { $_ eq ( $owner_key // '' ) } @key;
}

# Why an association may not carry this ownership, if it may not. $tenant is the
# tenant column of the parent that the join compares, if it does.
sub _association_ownership {
    my ( $association, $primary_key, $tenant ) = @_;
    my $word = $association->{ownership};
    my $why =
      ( _ownership($word) // '' ) ne 'composition'
      ? 'association ownership must be owned or composition'
      : exists( $association->{through} )
      ? 'an owned association has no join table'
      : !_whole_key( $primary_key, $association->{owner_key},
        $association->{source_scope_key}, $tenant )
      ? 'an owned association must match the whole primary key of its parent'
      : return;
    return $why;
}

# Every association that has the word, used by a join or not, and then every write
# relationship beside such an association.
sub _validate_ownership {
    my ( $source, $schemas, $writes ) = @_;
    my $refuse = sub {
        my ( $why, $path ) = @_;
        _validation(
            sub {
                Selecto::Error->throw( 'invalid_domain', $why,
                    { path => $path } );
            },
            $path
        );
    };
    my %at = map { ( refaddr( $schemas->{$_} ) => [ 'schemas', $_ ] ) }
      grep { ref $schemas->{$_} } keys %$schemas;
    my $associations = sub {
        my ($relation) = @_;
        my $all = ref($relation) eq 'HASH' ? $relation->{associations} : undef;
        return ref($all) eq 'HASH' ? $all : {};
    };

    # The tenant column that both relations declare, as _canonical_associations
    # pairs it.
    my $scope  = ref($writes) eq 'HASH' ? $writes->{scope} : undef;
    my $tenant = ref($scope) eq 'HASH'  ? $scope->{tenant} : undef;
    my ( $family, $anchors ) = _tenant_family( $source,
        ref($tenant) eq 'HASH'
        ? $tenant->{field} // $tenant->{tenant_field}
        : undef );
    my $paired = sub {
        my ( $relation, $association ) = @_;
        my $target = $association->{queryable};
        $target = defined($target) && !ref($target) ? $schemas->{$target} : undef;
        my $own = $relation->{tenant_field};
        my $other = ref($target) eq 'HASH' ? $target->{tenant_field} : undef;
        return undef unless defined($own) && defined($other);
        return $own unless $family;
        my @columns =
          refaddr($relation) == refaddr($source) ? @$anchors : ($own);
        return ( grep { $_ eq $other } @columns )[0];
    };
    for my $relation ( $source, map { $schemas->{$_} } sort keys %$schemas ) {
        my $all = $associations->($relation);
        for my $name ( sort keys %$all ) {
            my $association = $all->{$name};
            next
              unless ref($association) eq 'HASH'
              && exists $association->{ownership};
            my $why = _association_ownership( $association,
                $relation->{primary_key} // 'id',
                $paired->( $relation, $association ) ) // next;
            $refuse->(
                $why,
                [
                    @{ $at{ refaddr($relation) } // ['source'] },
                    'associations', $name, 'ownership'
                ]
            );
        }
    }
    my $compare;
    $compare = sub {
        my ( $relation, $declared, $depth ) = @_;
        return
          unless $depth < 32
          && ref($declared) eq 'HASH'
          && ref( $declared->{relationships} ) eq 'HASH';
        my $all = $associations->($relation);
        for my $name ( sort keys %{ $declared->{relationships} } ) {
            my $spec        = $declared->{relationships}{$name};
            my $association = $all->{$name};
            next unless ref($spec) eq 'HASH' && ref($association) eq 'HASH';
            $refuse->(
                'an association and its write relationship disagree about ownership',
                [
                    @{ $at{ refaddr($relation) } // ['source'] },
                    'associations', $name, 'ownership'
                ]
              )
              if exists( $association->{ownership} )
              && defined( $spec->{ownership} )
              && ( _ownership( $spec->{ownership} ) // '' ) ne 'composition';
            my $queryable = $association->{queryable};
            $compare->( $schemas->{$queryable}, $spec->{domain}{writes},
                $depth + 1 )
              if defined($queryable)
              && !ref($queryable)
              && ref( $spec->{domain} ) eq 'HASH';
        }
    };
    $compare->( $source, $writes, 0 );
    undef $compare;
    return;
}

# Whether the rows of an association of the source belong to its row, by the word on the
# association or on the write relationship of its name.
sub _owned_rows {
    my ( $word, $contract, $name ) = @_;
    my $writes = $contract->{writes};
    my $all    = ref($writes) eq 'HASH' ? $writes->{relationships} : undef;
    my $spec   = ref($all) eq 'HASH'    ? $all->{$name}            : undef;
    return (
        grep { ( _ownership($_) // '' ) eq 'composition' }
          grep { defined } $word,
        ref($spec) eq 'HASH' ? $spec->{ownership} : undef
    ) ? 1 : 0;
}

# Whether the rows at an association path belong to the row before them: the
# association says so, or the write relationship of that name does. One that only
# may be written says nothing.
sub _owns_child {
    my ( $self, $path ) = @_;
    my $association = $self->resolve_association($path)->{association};
    return 1 if defined $association->ownership;
    my $domain = $self->{contract};
    my $spec;
    for my $name ( split /\./, $path ) {
        my $writes = ref($domain) eq 'HASH' ? $domain->{writes} : undef;
        my $all    = ref($writes) eq 'HASH' ? $writes->{relationships} : undef;
        $spec = ref($all) eq 'HASH' ? $all->{$name} : undef;
        return 0 unless ref($spec) eq 'HASH';
        $domain = $spec->{domain};
    }
    return ( _ownership( $spec->{ownership} ) // '' ) eq 'composition' ? 1 : 0;
}

sub _apply_required_filters {
    my ( $domain, $filters ) = @_;
    return $domain unless defined $filters;
    Selecto::Error->throw( 'invalid_domain',
        'required_filters must be a bounded array' )
      unless ref($filters) eq 'ARRAY' && @$filters <= 1000;
    require Selecto::Expression;
    require Selecto::QueryEnforcement;
    my @predicates;
    my $ok = eval {
        for my $raw (@$filters) {
            Selecto::Error->throw( 'invalid_domain',
                'required filter must be an expression array' )
              unless ref($raw) eq 'ARRAY';
            my $predicate;
            if (   @$raw == 2
                && defined( $raw->[0] )
                && !ref( $raw->[0] )
                && exists( $domain->fields->{ $raw->[0] } ) )
            {
                if ( !defined( $raw->[1] ) ) {
                    $predicate = Selecto::Expression->is_null( $raw->[0] );
                }
                elsif ( ref( $raw->[1] ) eq 'ARRAY' && @{ $raw->[1] } == 2 ) {
                    $predicate = Selecto::Expression->from_filter_ast(
                        [ $raw->[1][0], $raw->[0], $raw->[1][1] ] );
                }
                else {
                    $predicate =
                      Selecto::Expression->eq( $raw->[0], $raw->[1] );
                }
            }
            else {
                $predicate = Selecto::Expression->from_filter_ast($raw);
            }
            my @associations =
              Selecto::Expression->association_references($predicate);
            if (@associations) {
                Selecto::Expression->validate_references( $domain, $predicate );
            }
            else {
                Selecto::QueryEnforcement::validate( $domain, $predicate );
            }
            push @predicates, $predicate;
        }
        1;
    };
    Selecto::Error->throw( 'invalid_domain',
        'required_filters contains an unsupported or invalid guard' )
      unless $ok;
    $domain->{required_predicate} =
      Selecto::QueryEnforcement::combine(@predicates);
    $domain->{required_predicate}{_query_filter_list} = 1 if @predicates > 1;
    return $domain->_refresh_fingerprint;
}

my %ARRAY_ITEMS = map { $_ => 1 } qw(string integer decimal boolean date uuid);

# An array column may declare its element type with `items`; array predicates
# and rowsets require it. `items` on any other column type is a mistake.
sub _validate_array_columns {
    my ( $source, $schemas ) = @_;
    my @relations = (
        [ 'source', $source ],
        map { [ "schemas.$_", $schemas->{$_} ] } sort keys %{ $schemas // {} }
    );
    for my $relation (@relations) {
        my ( $label, $spec ) = @$relation;
        next unless ref($spec) eq 'HASH' && ref( $spec->{columns} ) eq 'HASH';
        for my $name ( sort keys %{ $spec->{columns} } ) {
            my $column = $spec->{columns}{$name};
            next unless ref($column) eq 'HASH' && exists $column->{items};
            _validation(
                sub {
                    my $items = $column->{items};
                    Selecto::Error->throw(
                        'invalid_domain',
"$label column $name declares items but is not an array",
                        { field => $name }
                    ) unless lc( $column->{type} // '' ) eq 'array';
                    Selecto::Error->throw(
                        'invalid_domain',
                        "$label column $name items must be one of "
                          . join( ', ', sort keys %ARRAY_ITEMS ),
                        { field => $name }
                      )
                      unless defined($items)
                      && !ref($items)
                      && $ARRAY_ITEMS{$items};
                },
                sub { [
                    @{
                        (
                              _collector()
                            ? _collector()->relations->{ refaddr($spec) }
                            : undef
                        ) // ['source']
                    },
                    'columns',
                    $name, 'items'
                ] }
            );
        }
    }
}

# A utc_datetime column may declare how the instant is stored. The default is
# a zone-aware column (PostgreSQL timestamptz, DuckDB TIMESTAMPTZ); naive_utc
# is a zone-less column holding UTC wall time, such as a Rails datetime.

# A redact_fields entry that names nothing withholds nothing, so the domain
# does not load. A relation's list names that relation's own columns; the
# domain's list names root columns, or columns of a joined relation by the
# complete path of declared associations. The path is followed through the
# declarations one segment at a time, so associations that refer to each other
# need no expansion.
sub _validate_redact_fields {
    my ( $raw, $source, $schemas ) = @_;
    _redact_entries(
        $source,
        [ 'source', 'redact_fields' ],
        sub { _declares_column( $source, $_[0] ) }
    );
    for my $id ( sort keys %$schemas ) {
        my $relation = $schemas->{$id};
        _redact_entries(
            $relation,
            [ 'schemas', $id, 'redact_fields' ],
            sub { _declares_column( $relation, $_[0] ) }
        );
    }
    my $declared = sub {
        my @path     = split /\./, $_[0], -1;
        my $field    = pop @path;
        my $relation = $source;
        for my $name (@path) {
            my $associations = $relation->{associations};
            return 0
              unless ref($associations) eq 'HASH'
              && ref( $associations->{$name} ) eq 'HASH';
            my $queryable = $associations->{$name}{queryable};
            return 0 unless defined($queryable) && !ref($queryable);
            $relation = $schemas->{$queryable};
            return 0 unless ref($relation) eq 'HASH';
        }
        return _declares_column( $relation, $field );
    };
    _redact_entries( $raw, ['redact_fields'], $declared );

    # So is a hidden, internal or redacted mark in the domain's own columns. One
    # under a path alias is refused with the other declarations that use aliases.
    my $aliases = ref( $raw->{path_aliases} ) eq 'HASH' ? $raw->{path_aliases} : {};
    for my $name ( _marked_columns($raw) ) {
        next if $declared->($name) || $name =~ /\A([^.]+)\./ && exists $aliases->{$1};
        _validation(
            sub {
                Selecto::Error->throw(
                    'invalid_domain',
                    "columns names $name, which is not a declared field path",
                    { path => [ 'columns', $name ], entry => $name }
                );
            }
        );
    }
    return;
}

sub _declares_column {
    my ( $relation, $field ) = @_;
    return
         defined($field)
      && ref( $relation->{columns} ) eq 'HASH'
      && exists $relation->{columns}{$field};
}

sub _redact_entries {
    my ( $holder, $path, $declared ) = @_;
    return unless ref($holder) eq 'HASH' && defined $holder->{redact_fields};
    my $entries = $holder->{redact_fields};
    my $label   = join '.', @$path;
    _validation(
        sub {
            Selecto::Error->throw(
                'invalid_domain',
                "$label must be an array of field names",
                { path => $path }
            ) unless ref($entries) eq 'ARRAY';
        }
    );
    return unless ref($entries) eq 'ARRAY';
    for my $index ( 0 .. $#$entries ) {
        my $entry = $entries->[$index];
        my $name  = defined($entry) && !ref($entry) ? "$entry" : undef;
        next if defined($name) && $declared->($name);
        _validation(
            sub {
                Selecto::Error->throw(
                    'invalid_domain',
                    defined($name)
                    ? "$label names $name, which is not a declared "
                      . ( @$path == 1 ? 'field path' : 'column of the relation' )
                    : "$label must be an array of field names",
                    {
                        path => [ @$path, $index ],
                        ( defined($name) ? ( entry => $name ) : () )
                    }
                );
            }
        );
    }
    return;
}

# The short source.table form and Domain->new keep no column metadata, so a
# redaction declared there would withhold nothing.
sub _refuse_short_form_redaction {
    my ( $entries, $path ) = @_;
    return if !defined($entries) || ref($entries) eq 'ARRAY' && !@$entries;
    Selecto::Error->throw(
        'invalid_domain',
        join( '.', @$path )
          . ' requires Domain->parse with the canonical source.source_table form',
        { path => $path }
    );
}

sub _validate_storage_columns {
    my ( $source, $schemas ) = @_;
    my @relations = (
        [ 'source', $source ],
        map { [ "schemas.$_", $schemas->{$_} ] } sort keys %{ $schemas // {} }
    );
    for my $relation (@relations) {
        my ( $label, $spec ) = @$relation;
        next unless ref($spec) eq 'HASH' && ref( $spec->{columns} ) eq 'HASH';
        for my $name ( sort keys %{ $spec->{columns} } ) {
            _validation(
                sub {
                    my $column = $spec->{columns}{$name};
                    return
                      unless ref($column) eq 'HASH'
                      && exists $column->{storage};
                    Selecto::Error->throw(
                        'invalid_domain',
"$label column $name declares storage but is not a utc_datetime column",
                        { field => $name }
                    ) unless lc( $column->{type} // '' ) eq 'utc_datetime';
                    Selecto::Error->throw(
                        'invalid_domain',
                        "$label column $name declares storage but is computed",
                        { field => $name }
                    ) if exists $column->{computed};
                    my $storage = $column->{storage};
                    Selecto::Error->throw(
                        'invalid_domain',
                        "$label column $name storage must be naive_utc",
                        { field => $name }
                      )
                      unless defined($storage)
                      && !ref($storage)
                      && $storage eq 'naive_utc';
                },
                sub { [
                    @{
                        (
                              _collector()
                            ? _collector()->relations->{ refaddr($spec) }
                            : undef
                        ) // ['source']
                    },
                    'columns',
                    $name,
                    'storage'
                ] }
            );
        }
    }
}

sub _apply_values_foreign_key_metadata {
    my ( $source, $associations, $writes ) = @_;
    my %owner_association;
    for my $name ( sort keys %$associations ) {
        my $association = $associations->{$name};
        my $values      = $association->values;
        next
          unless defined($values)
          && $association->cardinality eq 'one'
          && !defined( $association->through );
        my $owner_key = $association->owner_key;
        next unless ref( $source->{columns}{$owner_key} ) eq 'HASH';
        Selecto::Error->throw(
            'invalid_domain',
            'a root field cannot reference multiple inline-values associations',
            {
                field        => $owner_key,
                associations => [ $owner_association{$owner_key}, $name ],
            },
        ) if exists $owner_association{$owner_key};
        $owner_association{$owner_key} = $name;

        my $value_field = $association->related_key;
        my $label_field =
            $association->join_mode eq 'star_dimension'
          ? $association->display_field
          : $value_field;
        my @options;
        for my $row (@$values) {
            my $value = $row->{$value_field};
            Selecto::Error->throw(
                'invalid_domain',
                'inline-values foreign key values cannot be null',
                { association => $name, field => $value_field },
            ) unless defined $value;
            my $label = $row->{$label_field};
            $label = $value unless defined($label) && !ref($label);
            push @options, { value => $value, label => "$label" };
        }
        next unless @options;
        my $foreign_key = {
            kind        => 'values',
            association => $name,
            value_field => $value_field,
            label_field => $label_field,
        };
        $source->{columns}{$owner_key}{foreign_key} = dclone($foreign_key);
        $source->{columns}{$owner_key}{options}     = \@options;
        my $write_field =
          ref($writes) eq 'HASH' && ref( $writes->{fields} ) eq 'HASH'
          ? $writes->{fields}{$owner_key}
          : undef;
        $write_field->{foreign_key} = dclone($foreign_key)
          if ref($write_field) eq 'HASH' && $write_field->{insertable};
    }
}

# The tenant family of a root relation: on a two-column root
# {tenant => tenant_field, site => the writes.scope.tenant column}, with both
# columns as the root's pairing anchors. A domain a retarget rebuilds from it
# is parsed under $DERIVED_TENANT_FAMILY and anchors only its own tenant
# column. Elsewhere there is no family and tenant columns pair by position.
sub _tenant_family {
    my ( $source, $scope_tenant ) = @_;
    my $tenant = $source->{tenant_field};
    if (   defined($scope_tenant)
        && !ref($scope_tenant)
        && defined($tenant)
        && !ref($tenant)
        && "$scope_tenant" ne "$tenant" )
    {
        return ( { tenant => "$tenant", site => "$scope_tenant", root => 1 },
            [ "$tenant", "$scope_tenant" ] );
    }
    return ( undef, undef ) unless $DERIVED_TENANT_FAMILY;
    return (
        { %$DERIVED_TENANT_FAMILY, root => 0 },
        [ defined($tenant) ? ("$tenant") : () ]
    );
}

sub _canonical_associations {
    my (
        $relation, $schemas, $joins,   $strict,
        $prefix,   $family,  $anchors, $contract
    ) = @_;

    # in a tenant family every hop pairs a target's
    # tenant column only with a column of its own name that anchors the
    # parent (the root's two columns; a nested or rebuilt hop's own tenant
    # column), never with the parent's tenant_field by position. A target
    # tenant column naming neither family column is refused; one with no
    # anchor of its name is left unpaired (Selecto::SQL binds or refuses it).
    my $paired_source = sub {
        my ( $target_key, $path ) = @_;
        return _identifier( $relation->{tenant_field}, 'tenant field' )
          unless $family;
        return ( grep { $_ eq $target_key } @{ $anchors // [] } )
          ? $target_key
          : undef;
    };
    my $family_column = sub {
        my ( $target_key, $path ) = @_;
        return unless $family;
        Selecto::Error->throw(
            'invalid_domain',
'a tenant column on a two-column root must pair with the root column of its own name',
            {
                association  => $path,
                code         => 'foreign_key_tenant_scope_undeclared',
                tenant_field => $target_key
            },
          )
          unless $target_key eq $family->{tenant}
          || $target_key eq $family->{site};
    };
    my $source_associations = $relation->{associations} // {};
    _object( $source_associations,
        $prefix eq '' ? 'source associations' : "schema $prefix associations" );
    my %associations;
    for my $name ( sort keys %$source_associations ) {
        _validation(
            sub {
                my $association = $source_associations->{$name};
                my $path        = $prefix eq '' ? "$name" : "$prefix.$name";
                _object( $association, "association $path" );
                _reject_unknown( $association, \%ASSOCIATION,
                    "association $path" )
                  if $strict;
                _required_key( $association, 'queryable', "association $path" );
                _identifier( $association->{field}, 'association field' )
                  if exists $association->{field};
                my $queryable = $association->{queryable};
                Selecto::Error->throw(
                    'invalid_domain',
                    "missing schema " . ( $queryable // '' ),
                    {
                        path => [
                            @{
                                _collector()
                                ? ( _collector()
                                      ->relations->{ refaddr($relation) }
                                      // ['source'] )
                                : ['source']
                            },
                            'associations',
                            $name,
                            'queryable'
                        ]
                    }
                  )
                  unless defined($queryable)
                  && !ref($queryable)
                  && exists $schemas->{$queryable};
                my $target = $schemas->{$queryable};
                _object( $target, "schema $queryable" );
                _reject_unknown( $target, \%RELATION, "schema $queryable",
                    [ 'schemas', $queryable ] )
                  if $strict;
                my $join = _canonical_join( $joins, $path, $name );
                _object( $join, "join $path" );
                _reject_unknown( $join, \%JOIN, "join $path" ) if $strict;

                for my $key (qw(owner_key related_key)) {
                    _required_key( $association, $key, "association $path" );
                }
                _validate_computed_owner_key( $relation, $association, $path,
                    $contract );
                my $has_table  = exists $target->{source_table};
                my $has_values = exists $target->{values};
                Selecto::Error->throw(
                    'invalid_domain',
"schema $queryable must declare exactly one of source_table or values",
                ) unless $has_table != $has_values;

          # Canonical portable joins may repeat relation identity. Repetition
          # cannot replace the source association or its declared target schema.
                if ( exists $join->{source} ) {
                    Selecto::Error->throw( 'invalid_domain',
                        "join $path source conflicts with its schema" )
                      unless !ref( $join->{source} )
                      && defined( $target->{source_table} )
                      && $join->{source} eq $target->{source_table};
                }
                if ( exists $join->{fields} ) {
                    _object( $join->{fields}, "join $path fields" );
                    my $expected = _canonical_fields($target);
                    my %given;
                    for my $field ( keys %{ $join->{fields} } ) {
                        _object(
                            $join->{fields}{$field},
                            "join $path field $field"
                        );
                        $given{$field} = $join->{fields}{$field}{type};
                    }
                    Selecto::Error->throw( 'invalid_domain',
                        "join $path fields conflict with its schema" )
                      unless Selecto::ConfiguredDomain->digest( \%given, {} )
                      eq Selecto::ConfiguredDomain->digest( $expected, {} );
                }
                if ( exists $join->{on} ) {
                    my $on = $join->{on};
                    Selecto::Error->throw( 'invalid_domain',
                        "join $path conditions conflict with its association" )
                      unless ref($on) eq 'ARRAY'
                      && @$on == 1
                      && ref( $on->[0] ) eq 'HASH'
                      && keys( %{ $on->[0] } ) == 2
                      && defined( $on->[0]{left} )
                      && !ref( $on->[0]{left} )
                      && defined( $on->[0]{right} )
                      && !ref( $on->[0]{right} )
                      && $on->[0]{left} eq ( $association->{owner_key} // '' )
                      && $on->[0]{right} eq
                      ( $association->{related_key} // '' );
                }
                my $target_fields = _canonical_fields($target);
                for my $field ( keys %{ $association->{where} // {} } ) {
                    my $v = $association->{where}{$field};
                    next unless ref($v) eq 'ARRAY';
                    Selecto::Error->throw( 'invalid_domain',
                        'association inequality requires physical local fields'
                      )
                      unless @$v == 2
                      && !ref( $v->[0] )
                      && $v->[0] eq 'ne'
                      && ref( $v->[1] ) eq 'ARRAY'
                      && @{ $v->[1] } == 2
                      && $v->[1][0] eq 'field'
                      && !grep {
                            !defined($_)
                          || ref($_)
                          || !exists( $target_fields->{$_} )
                          || exists( $target->{columns}{$_}{computed} )
                      } ( $field, $v->[1][1] );
                }
                my $values =
                  $has_values
                  ? _canonical_relation_values( $target, "schema $queryable" )
                  : undef;
                my $join_mode =
                  lc(
                    _required_string( $join->{type} // 'left', 'join type' ) );
                Selecto::Error->throw( 'invalid_domain',
                    "unsupported join type $join_mode" )
                  unless grep { $_ eq $join_mode } @JOIN_TYPES;
                my $target_primary_key = $target->{primary_key} // 'id';
                my $display_fallback;
                if ( exists $join->{display_fallback} ) {
                    Selecto::Error->throw(
                        'invalid_domain',
'display fallback is available only for star dimensions',
                        { association => $path },
                    ) unless $join_mode eq 'star_dimension';
                    $display_fallback = lc(
                        _required_string(
                            $join->{display_fallback},
                            'star dimension display fallback'
                        )
                    );
                    Selecto::Error->throw(
                        'invalid_domain',
                        'star dimension display fallback must be dimension_key',
                        { association => $path },
                    ) unless $display_fallback eq 'dimension_key';
                    my $display_field = $join->{display_field} // 'name';
                    my $owner_column =
                      ref( $relation->{columns} ) eq 'HASH'
                      ? $relation->{columns}{ $association->{owner_key} }
                      : undef;
                    my $display_column =
                      ref( $target->{columns} ) eq 'HASH'
                      ? $target->{columns}{$display_field}
                      : undef;
                    my $owner_type =
                      ref($owner_column) eq 'HASH'
                      ? $owner_column->{type}
                      : undef;
                    my $display_type =
                      ref($display_column) eq 'HASH'
                      ? $display_column->{type}
                      : undef;
                    Selecto::Error->throw(
                        'invalid_domain',
'star dimension display fallback requires matching display and key types',
                        { association => $path },
                      )
                      unless defined($owner_type)
                      && defined($display_type)
                      && $owner_type eq $display_type;
                }
                my $cardinality = $association->{cardinality};
                $cardinality =
                  ( $association->{related_key} // '' ) eq $target_primary_key
                  ? 'one'
                  : 'many'
                  unless defined $cardinality;
                my %scope_keys = map { ( $_ => $association->{$_} ) }
                  grep { exists $association->{$_} }
                  qw(source_scope_key target_scope_key);

          # Only a direct edge with two declared tenant columns has enough
          # relation metadata to infer scope. Preserve authored pairs (including
          # partial pairs, which the association validator must reject).
                if (   !keys(%scope_keys)
                    && !exists( $association->{through} )
                    && defined( $relation->{tenant_field} )
                    && defined( $target->{tenant_field} ) )
                {
                    my $target_key =
                      _identifier( $target->{tenant_field}, 'tenant field' );
                    $family_column->( $target_key, $path );
                    my $source_key = $paired_source->( $target_key, $path );
                    if ( defined $source_key ) {
                        my $source_fields = _canonical_fields($relation);
                        Selecto::Error->throw(
                            'invalid_domain',
                            'tenant field must be a relation field',
                            { association => $path },
                          )
                          unless exists( $source_fields->{$source_key} )
                          && exists( $target_fields->{$target_key} );
                        %scope_keys = (
                            source_scope_key => $source_key,
                            target_scope_key => $target_key
                        );
                    }
                }

           # every joined relation that declares tenant_field
           # is tenant-bounded. When both relations declare one, the join also
           # pairs those tenant fields, even when its authored scope keys pair
           # another column (region_id -> region_id) or it runs through a bridge
           # (authored pairs are kept as well); otherwise a tenant 7 row reaches
           # tenant 8's row sharing that column or bridge. When only the target
           # declares one (a shared parent), compilation binds the target's
           # tenant field to the trusted engine tenant (Selecto::SQL).
                my %tenant_keys;
                if ( defined $target->{tenant_field} ) {
                    my $target_key =
                      _identifier( $target->{tenant_field}, 'tenant field' );
                    $family_column->( $target_key, $path );
                    my $source_key =
                      defined( $relation->{tenant_field} )
                      ? $paired_source->( $target_key, $path )
                      : undef;
                    my $source_fields = _canonical_fields($relation);
                    Selecto::Error->throw(
                        'invalid_domain',
'an association to a tenant-scoped relation must be able to bound its tenant field',
                        {
                            association => $path,
                            code        => 'foreign_key_tenant_scope_undeclared'
                        },
                      )
                      unless exists( $target_fields->{$target_key} )
                      && (!defined($source_key)
                        || exists( $source_fields->{$source_key} ) );
                    %tenant_keys = (
                        target_tenant_field => $target_key,
                        (
                            defined($source_key)
                            ? ( source_tenant_field => $source_key )
                            : ()
                        )
                    );
                }
                my $conditions;
                if ( exists $association->{conditions} ) {
                    my $owner_fields = _canonical_fields($relation);

                 # A condition reads physical columns only, and never a redacted
                 # one: its comparison would disclose what redaction withholds.
                    my $physical = sub {
                        my ( $side, $field ) = @_;
                        my ( $spec, $redacted_path ) =
                          $side eq 'owner'
                          ? (
                            $relation,
                            $prefix eq '' ? $field : "$prefix.$field"
                          )
                          : ( $target, "$path.$field" );
                        my $column = $spec->{columns}{$field};
                        return 'computed'
                          if ref($column) eq 'HASH'
                          && exists $column->{computed};
                        return 'redacted'
                          if ( ref($column) eq 'HASH' && $column->{redacted} )
                          || _redacted( $spec,     $field )
                          || _redacted( $contract, $redacted_path )
                          || _own_marks( $contract, $redacted_path );
                        return;
                    };
                    $conditions = _join_conditions(
                        $association->{conditions}, $path, $owner_fields,
                        $target_fields,
                        through  => exists( $association->{through} ),
                        values   => $has_values,
                        physical => $physical
                    );
                }
                $associations{$name} = Selecto::Domain::Association->new(
                    name => $name,
                    (
                        defined($conditions)
                        ? ( owner_fields => _canonical_fields($relation) )
                        : ()
                    ),
                    value => {
                        table => $target->{source_table}
                          // "__selecto_values_$queryable",
                        fields => $target_fields,
                        (
                            defined($values)
                            ? (
                                values       => $values,
                                value_fields => [ @{ $target->{fields} } ],
                              )
                            : ()
                        ),
                        owner_key          => $association->{owner_key},
                        related_key        => $association->{related_key},
                        target_primary_key => $target_primary_key,
                        cardinality        => $cardinality,
                        join_type          => $join_mode eq 'star_dimension'
                        ? 'left'
                        : $join_mode,
                        join_mode => $join_mode,
                        (
                            exists( $association->{ownership} )
                            ? ( ownership => $association->{ownership} )
                            : ()
                        ),
                        (
                            exists( $association->{key_compare} )
                            ? ( key_compare => $association->{key_compare} )
                            : ()
                        ),
                        (
                            exists( $join->{alias} )
                            ? ( alias => $join->{alias} )
                            : ()
                        ),
                        queryable => "$queryable",
                        %scope_keys,
                        %tenant_keys,
                        (
                            exists( $association->{through} )
                            ? ( through => $association->{through} )
                            : ()
                        ),
                        (
                            exists( $association->{where} )
                            ? (
                                where     => $association->{where},
                                naive_utc => [
                                    grep {
                                        ref( $target->{columns}{$_} ) eq 'HASH'
                                          && defined(
                                            $target->{columns}{$_}{storage} )
                                    } sort keys %{ $association->{where} // {} }
                                ],
                              )
                            : ()
                        ),
                        (
                            exists( $association->{join_strategy} )
                            ? ( join_strategy => $association->{join_strategy},
                              )
                            : ()
                        ),
                        (
                            defined($conditions)
                            ? ( conditions => $conditions )
                            : ()
                        ),
                        (
                            $join_mode eq 'star_dimension'
                            ? (
                                display_field => $join->{display_field}
                                  // 'name',
                                dimension_key => $join->{dimension_key}
                                  // $association->{owner_key},
                                display_name => $join->{name} // $name,
                                (
                                    defined($display_fallback)
                                    ? ( display_fallback => $display_fallback )
                                    : ()
                                ),
                              )
                            : ()
                        ),
                    },
                );
            },
            [
                $prefix eq "" ? "source" : "schemas",
                ( $prefix eq "" ? () : $prefix ),
                "associations",
                $name
            ]
        );
    }
    return \%associations;
}

# An association's conditions, normalized to [{left, op, right, open?}]:
# $owner_types and $target_types map each side's fields to declared types;
# $physical, when given, refuses a computed or redacted field
# ($physical->('owner' | 'target', $field) returns the reason).

sub _join_conditions {
    my ( $conditions, $path, $owner_types, $target_types, %options ) = @_;
    my $refuse = sub {
        my ( $message, $details ) = @_;
        Selecto::Error->throw(
            'invalid_domain',
            "association $path conditions $message",
            {
                association => $path,
                code        => 'invalid_join_conditions',
                %{ $details // {} }
            }
        );
    };
    $refuse->( 'must be a non-empty array of at most '
          . $CONDITION_LIMIT
          . ' entries' )
      unless ref($conditions) eq 'ARRAY'
      && @$conditions
      && @$conditions <= $CONDITION_LIMIT;
    $refuse->('are not available on a through association')
      if $options{through};
    $refuse->('are not available on a values association') if $options{values};
    my @normalized;
    for my $index ( 0 .. $#$conditions ) {
        my $condition = $conditions->[$index];
        $refuse->( 'entries must be objects', { index => $index } )
          unless ref($condition) eq 'HASH';
        my @unknown = sort grep { !$CONDITION{$_} } keys %$condition;
        $refuse->(
            'entries take only left, op, right and open',
            { index => $index, keys => \@unknown }
        ) if @unknown;
        for my $key (qw(left op right)) {
            $refuse->( "entries require a string $key", { index => $index } )
              unless defined( $condition->{$key} )
              && !ref( $condition->{$key} )
              && length( $condition->{$key} );
        }
        my $op = lc $condition->{op};
        $refuse->(
"operator $condition->{op} is not one of eq, ne, lt, lte, gt or gte",
            { index => $index }
        ) unless $CONDITION_OPS{$op};
        my ( $left, $right ) = @{$condition}{qw(left right)};
        my %sides = (
            owner  => [ $left,  $owner_types ],
            target => [ $right, $target_types ]
        );
        my %family;
        for my $side (qw(owner target)) {
            my ( $field, $types ) = @{ $sides{$side} };
            $refuse->(
                "$side field $field is not a field",
                { index => $index, field => $field }
            ) unless ref($types) eq 'HASH' && exists $types->{$field};
            if ( $options{physical} ) {
                my $reason = $options{physical}->( $side, $field );
                $refuse->(
                    "$side field $field is $reason",
                    { index => $index, field => $field }
                ) if $reason;
            }
            my $type = $types->{$field};
            $family{$side} = defined($type)
              && !ref($type) ? $CONDITION_FAMILY{ lc $type } : undef;
            $refuse->(
                "$side field $field has a type conditions cannot compare",
                { index => $index, field => $field }
            ) unless defined $family{$side};
        }
        $refuse->(
            "compare $left and $right of different types",
            { index => $index }
        ) unless $family{owner} eq $family{target};
        my $ordering = $op ne 'eq' && $op ne 'ne';
        $refuse->(
            "$op compares numbers, dates and times only",
            { index => $index }
        ) if $ordering && !$CONDITION_ORDERED{ $family{owner} };
        my $open = 0;
        if ( exists $condition->{open} ) {
            my $value = $condition->{open};
            $refuse->( 'open must be a boolean', { index => $index } )
              unless JSON::PP::is_bool($value)
              || ( defined($value)
                && !ref($value)
                && "$value" =~ /\A(?:0|1)\z/ );
            $refuse->(
                'open is available only with lt, lte, gt and gte',
                { index => $index }
            ) unless $ordering;
            $open = $value ? 1 : 0;
        }
        push @normalized,
          {
            left  => "$left",
            op    => $op,
            right => "$right",
            ( $open ? ( open => 1 ) : () )
          };
    }
    return \@normalized;
}

# Join aliases name SQL correlations: identifiers, outside the reserved
# __selecto namespace, unique (ignoring case, as SQL does) across every join
# entry the domain declares, nested ones included.
sub _join_aliases {
    my ($joins) = @_;
    my %seen;
    my @pending = ( [ $joins, '' ] );
    while ( my $next = shift @pending ) {
        my ( $level, $prefix ) = @$next;
        next unless ref($level) eq 'HASH';
        for my $key ( sort keys %$level ) {
            my $join = $level->{$key};
            next unless ref($join) eq 'HASH';
            my $path = length($prefix) ? "$prefix.$key" : $key;
            if ( exists $join->{alias} ) {
                my $alias = _identifier( $join->{alias}, 'join alias' );
                Selecto::Error->throw(
                    'invalid_domain',
                    'join alias uses the reserved __selecto prefix',
                    { join => $path }
                ) if $alias =~ /\A__selecto/i;
                Selecto::Error->throw(
                    'invalid_domain',
                    'join aliases must be unique',
                    { alias => $alias, joins => [ $seen{ lc $alias }, $path ] }
                ) if exists $seen{ lc $alias };
                $seen{ lc $alias } = $path;
            }
            push @pending, [ $join->{joins}, $path ]
              if ref( $join->{joins} ) eq 'HASH';
        }
    }
    return;
}

sub _canonical_join {
    my ( $joins, $path, $name ) = @_;

    # A declared entry is returned as-is, so a join that is not an object fails
    # closed at the caller instead of being silently ignored.
    return $joins->{$path} if exists $joins->{$path};
    return $joins->{$name} if $path eq $name && exists $joins->{$name};

    my $current  = $joins;
    my @segments = split /\./, $path;
    for my $index ( 0 .. $#segments ) {
        my $segment = $segments[$index];
        return {} unless ref($current) eq 'HASH' && exists $current->{$segment};
        my $join = $current->{$segment};
        return $join if $index == $#segments || ref($join) ne 'HASH';
        $current = $join->{joins};
    }
    return {};
}

sub _canonical_relation_values {
    my ( $relation, $label ) = @_;
    my $rows = $relation->{values};
    Selecto::Error->throw( 'invalid_domain',
        "$label values must be a non-empty array" )
      unless ref($rows) eq 'ARRAY' && @$rows;
    my %expected = map { $_ => 1 } @{ $relation->{fields} };
    my @normalized;
    for my $index ( 0 .. $#$rows ) {
        my $row = $rows->[$index];
        _object( $row, "$label values row $index" );
        my @unknown = sort grep { !$expected{$_} } keys %$row;
        Selecto::Error->throw(
            'invalid_domain',
            "$label values row has unknown fields",
            { row => $index, fields => \@unknown },
        ) if @unknown;
        my @missing = grep { !exists $row->{$_} } @{ $relation->{fields} };
        Selecto::Error->throw(
            'invalid_domain',
            "$label values row is missing fields",
            { row => $index, fields => \@missing },
        ) if @missing;
        my %copy;
        for my $field ( @{ $relation->{fields} } ) {
            my $value = $row->{$field};
            Selecto::Error->throw(
                'invalid_domain',
                "$label values must contain only scalar literals",
                { row => $index, field => $field },
            ) if ref($value) && !JSON::PP::is_bool($value);
            $copy{$field} =
              JSON::PP::is_bool($value) ? ( $value ? 1 : 0 ) : $value;
        }
        push @normalized, \%copy;
    }
    return \@normalized;
}

sub _canonical_fields {
    my ($relation) = @_;

    # A check collects every finding, so it works each relation out each time.
    my $remember = $FIELDS && ref($relation) && !_collector();
    if ( $remember && ( my $known = $FIELDS->{ refaddr($relation) } ) ) {
        return { %{ $known->[1] } };
    }
    _required_key( $relation, 'fields',  'relation' );
    _required_key( $relation, 'columns', 'relation' );
    Selecto::Error->throw( 'invalid_domain',
        'relation fields must be an array' )
      unless ref( $relation->{fields} ) eq 'ARRAY' && @{ $relation->{fields} };
    _object( $relation->{columns}, 'relation columns' );
    my %result;
    for my $field_index ( 0 .. $#{ $relation->{fields} } ) {
        my $field = $relation->{fields}[$field_index];
        _validation(
            sub {
                Selecto::Error->throw( 'invalid_domain',
                    'relation field names must be strings' )
                  if !defined($field) || ref($field);
                Selecto::Error->throw( 'invalid_domain',
                    "missing column $field" )
                  unless exists $relation->{columns}{$field};
                my $column = $relation->{columns}{$field};
                _object( $column, "column $field" );
                _required_key( $column, 'type', "column $field" );
                Selecto::Error->throw( 'invalid_domain',
                    "column $field type must be a non-null scalar" )
                  unless defined( $column->{type} ) && !ref( $column->{type} );
                require Selecto::Analytics::UnitRegistry;
                $column =
                  Selecto::Analytics::UnitRegistry->normalize_column_metadata(
                    $column, "column $field",
                  );
                if ( exists $column->{text_case} ) {
                    my $text_case = lc(
                        _required_string(
                            $column->{text_case}, "column $field text_case",
                        )
                    );
                    Selecto::Error->throw(
                        'invalid_domain',
                        'column text_case must be uppercase or lowercase',
                        { field => $field },
                      )
                      unless $text_case eq 'uppercase'
                      || $text_case eq 'lowercase';
                    Selecto::Error->throw(
                        'invalid_domain',
                        'column text_case is available only for string fields',
                        { field => $field },
                    ) unless ( $column->{type} // '' ) eq 'string';
                    $column->{text_case} = $text_case;
                }
                $column->{description} = _description( $column->{description},
                    "column $field description" )
                  if exists $column->{description};
                $column->{synonyms} =
                  _synonym_list( $column->{synonyms}, "column $field synonyms" )
                  if exists $column->{synonyms};
                $relation->{columns}{$field} = $column
                  unless Selecto::Domain::Loaded::is_sealed($relation);
                $result{$field} = $column->{type};
            },
            sub { [
                @{
                    (
                          _collector()
                        ? _collector()->relations->{ refaddr($relation) }
                        : undef
                    ) // ["source"]
                },
                defined($field) && !ref($field) ? ( "columns", "$field" )
                : ( "fields", $field_index )
            ] }
        );
    }

    # The relation is held so that its address is not reused within the
    # parse; callers get their own copy of the fields.
    $FIELDS->{ refaddr($relation) } = [ $relation, {%result} ] if $remember;
    return \%result;
}

# A conditional owner key stays local to its owner. In particular it cannot
# introduce a join dependency (or a cycle through the association it joins).

sub _validate_computed_owner_key {
    my ( $relation, $association, $path, $contract ) = @_;
    my $key = $association->{owner_key};
    return if !defined($key) || ref($key);
    my $columns = $relation->{columns} // {};
    my $column  = $columns->{$key};
    return unless ref($column) eq 'HASH' && exists $column->{computed};
    my $computed = $column->{computed};
    my $fail     = sub {
        Selecto::Error->throw( 'invalid_domain', $_[0],
            { association => $path, field => $key } );
    };
    require Selecto::ValueExpression;
    $fail->('computed owner key requires a CASE value expression')
      unless ref($computed) eq 'HASH'
      && ( $computed->{kind} // '' ) eq 'expression';
    my $ast =
      eval { Selecto::ValueExpression->parse( $computed->{expression} ) };
    $fail->('computed owner key requires a CASE value expression')
      unless $ast && $ast->[0] eq 'case';
    for my $branch ( @$ast[ 1 .. $#$ast ] ) {
        $fail->('computed owner key branch results must be owner columns')
          unless $branch->[1][0] eq 'field' && $branch->[1][1] !~ /\./;
    }
    my $prefix = $path =~ s/[^.]+$//r;
    for my $field ( Selecto::ValueExpression->dependencies($ast) ) {
        my $dependency = $columns->{$field};
        $fail->(
'computed owner key may reference only physical, unredacted owner columns'
          )
          if $field =~ /\./
          || ref($dependency) ne 'HASH'
          || exists( $dependency->{computed} )
          || $dependency->{redacted}
          || _redacted( $relation, $field )
          || _redacted( $contract, "$prefix$field" )
          || _own_marks( $contract, "$prefix$field" );
    }
    my $category = eval {
        Selecto::ValueExpression->infer( $ast,
            resolve => sub { $columns->{ $_[0] }{type} } );
    };
    $fail->('computed owner key type must match its owner columns')
      unless defined($category)
      && Selecto::ValueExpression->compatible( $column->{type}, $category );
}

sub _validate_computed_columns {
    my ( $source, $associations, $schemas ) = @_;
    # Canonical field admission owns malformed containers. Computed checks
    # cannot dereference them before that prerequisite has been established.
    return unless ref( $source->{fields} ) eq 'ARRAY'
      && ref( $source->{columns} ) eq 'HASH';
    my %predicate_dependencies;
    for my $field ( @{ $source->{fields} // [] } ) {
        next unless defined($field) && !ref($field);
        my $column = $source->{columns}{$field};
        next unless ref($column) eq 'HASH' && exists $column->{computed};
        _validation(
            sub {
                my $computed = $column->{computed};
                _object( $computed, "computed column $field" );
                my $kind =
                  _required_string( $computed->{kind},
                    "computed column $field kind" );
                if ( $kind eq 'temporal_delta' || $kind eq 'bucket' ) {

                 # Shorthand: the column is stored and behaves as the expression
                 # it stands for.
                    require Selecto::Domain::Synthetic;
                    $computed = $column->{computed} = {
                        kind       => 'expression',
                        expression => Selecto::Domain::Synthetic->expand(
                            $field,
                            $computed,
                            sub {
                         # The declared type of a root field or of a field one
                         # association away; deeper paths are left to the query.
                                my ( $relation, @rest ) =
                                  ( $source, split /\./, $_[0] );
                                if ( @rest == 2 ) {
                                    my $association =
                                      ref( $source->{associations} ) eq 'HASH'
                                      ? $source->{associations}{ shift @rest }
                                      : undef;
                                    $relation =
                                         ref($association) eq 'HASH'
                                      && defined( $association->{queryable} )
                                      && ref($schemas) eq 'HASH'
                                      ? $schemas->{ $association->{queryable} }
                                      : undef;
                                }
                                return undef
                                  unless @rest == 1
                                  && ref($relation) eq 'HASH'
                                  && ref( $relation->{columns} ) eq 'HASH'
                                  && ref( $relation->{columns}{ $rest[0] } ) eq
                                  'HASH';
                                return $relation->{columns}{ $rest[0] }{type};
                            }
                        ),
                    };
                    $kind = 'expression';
                }
                my %allowed =
                  map { $_ => 1 } $kind eq 'predicate'
                  || $kind eq 'expression'     ? qw(kind expression)
                  : $kind eq 'coalesce_fields' ? qw(kind fields)
                  : $kind eq 'association_aggregate'
                  ? qw(kind association function field where default through_owner_keys through_exclude_owner_field)
                  : qw(kind association);
                _reject_unknown( $computed, \%allowed,
                    "computed column $field" );
                Selecto::Error->throw( 'invalid_domain',
                    "unsupported computed column kind $kind" )
                  unless $kind eq 'association_exists'
                  || $kind eq 'predicate'
                  || $kind eq 'expression'
                  || $kind eq 'coalesce_fields'
                  || $kind eq 'association_aggregate';
                if ( $kind eq 'expression' ) {
                    Selecto::Error->throw(
                        'invalid_domain',
                        'expression computed columns require an expression',
                        { field => $field },
                    ) unless exists $computed->{expression};
                    require Selecto::ValueExpression;
                    my ( $ast, $error );
                    my $ok = eval {
                        $ast =
                          Selecto::ValueExpression->parse(
                            $computed->{expression} );
                        1;
                    };
                    $error = $@;
                    Selecto::Error->throw(
                        'invalid_domain',
                        'computed value expression is invalid',
                        {
                            field  => $field,
                            reason =>
                              ( blessed($error) ? $error->message : 'invalid' )
                        },
                    ) unless $ok;
                    $computed->{expression} = $ast;

             # Root-level dependencies take part in cycle detection; association
             # paths are type-checked once the domain is complete.
                    $predicate_dependencies{$field} =
                      [ grep { !/\./ }
                          Selecto::ValueExpression->dependencies($ast) ];
                    return;
                }
                if ( $kind eq 'coalesce_fields' ) {
                    my $fields = $computed->{fields};
                    Selecto::Error->throw(
                        'invalid_domain',
'coalesced computed columns require one direct association field and one root fallback field',
                        { field => $field },
                      )
                      unless ref($fields) eq 'ARRAY'
                      && @$fields == 2
                      && defined( $fields->[0] )
                      && !ref( $fields->[0] )
                      && defined( $fields->[1] )
                      && !ref( $fields->[1] )
                      && $fields->[0] =~
                      /\A([A-Za-z_][A-Za-z0-9_]*)\.([A-Za-z_][A-Za-z0-9_]*)\z/
                      && $fields->[1] =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
                    my ( $association_name, $preferred_field ) = split /\./,
                      $fields->[0];
                    my $association = $associations->{$association_name};
                    Selecto::Error->throw(
                        'invalid_domain',
'coalesced computed column requires a left-joined one-to-one association',
                        { field => $field, association => $association_name },
                      )
                      unless $association
                      && $association->cardinality eq 'one'
                      && $association->join_type eq 'left'
                      && !$association->through;
                    my $fallback = $source->{columns}{ $fields->[1] };
                    my $schema   = $schemas->{ $association->queryable };
                    my $preferred =
                      ref($schema) eq 'HASH'
                      ? $schema->{columns}{$preferred_field}
                      : undef;
                    Selecto::Error->throw(
                        'invalid_domain',
'coalesced computed column fields must exist and have the declared type',
                        { field => $field },
                      )
                      unless $fields->[1] ne $field
                      && exists( $association->fields->{$preferred_field} )
                      && ref($preferred) eq 'HASH'
                      && !exists( $preferred->{computed} )
                      && ref($fallback) eq 'HASH'
                      && !exists( $fallback->{computed} )
                      && ( $preferred->{type} // '' ) eq $column->{type}
                      && ( $fallback->{type}  // '' ) eq $column->{type};
                    return;
                }
                if ( $kind eq 'predicate' ) {
                    Selecto::Error->throw(
                        'invalid_domain',
                        'predicate computed columns must be boolean',
                        { field => $field },
                    ) unless ( $column->{type} // '' ) eq 'boolean';
                    Selecto::Error->throw(
                        'invalid_domain',
                        'predicate computed columns require an expression',
                        { field => $field },
                    ) unless exists $computed->{expression};
                    require Selecto::Expression;
                    my $expression;
                    my $ok = eval {
                        $expression = Selecto::Expression->from_filter_ast(
                            $computed->{expression} );
                        1;
                    };
                    Selecto::Error->throw(
                        'invalid_domain',
                        'computed predicate expression is invalid',
                        { field => $field },
                    ) unless $ok;
                    my @dependencies = _computed_predicate_fields($expression);
                    for my $dependency (@dependencies) {
                        Selecto::Error->throw( 'invalid_domain',
'computed predicates may reference only root fields outside exists'
                          )
                          if $dependency =~ /\./
                          || !exists $source->{columns}{$dependency};
                    }
                    for my $dependency (
                        Selecto::Expression->field_references($expression),
                        map { "$_.*" }
                        Selecto::Expression->association_references(
                            $expression)
                      )
                    {
                        my @parts    = split /\./, $dependency;
                        my $leaf     = pop @parts;
                        my $relation = $source;
                        for my $hop (@parts) {
                            my $edge = $relation->{associations}{$hop};
                            $relation =
                              ref($edge) eq 'HASH'
                              ? $schemas->{ $edge->{queryable} }
                              : undef;
                            Selecto::Error->throw( 'invalid_domain',
                                'computed predicate path is unavailable' )
                              unless ref($relation) eq 'HASH';
                        }
                        Selecto::Error->throw( 'invalid_domain',
                            'computed predicate field is unavailable' )
                          unless $leaf eq '*'
                          || exists $relation->{columns}{$leaf};
                    }
                    @dependencies = grep { !/\./ } @dependencies;
                    $predicate_dependencies{$field} = \@dependencies;
                    return;
                }
                my $association = _identifier( $computed->{association},
                    "computed column $field association" );
                Selecto::Error->throw(
                    'invalid_domain',
                    'computed column association is not governed',
                    { field => $field, association => $association },
                ) unless exists $associations->{$association};
                if ( $kind eq 'association_aggregate' ) {
                    my $edge     = $associations->{$association};
                    my $function = _required_string( $computed->{function},
                        'association aggregate function' );
                    my $target_field =
                      _identifier( $computed->{field},
                        'association aggregate field' );
                    my $target   = $schemas->{ $edge->queryable };
                    my $metadata = $target->{columns}{$target_field};
                    Selecto::Error->throw(
                        'invalid_domain',
'association aggregate requires a to-many association and numeric field',
                        { field => $field }
                      )
                      unless $edge->cardinality eq 'many'
                      && $function =~ /\A(?:sum|count|min|max)\z/
                      && ref($metadata) eq 'HASH'
                      && !exists( $metadata->{computed} )
                      && ( $function eq 'count'
                        || ( $metadata->{type} // '' ) =~
                        /\A(?:integer|decimal|float|number|numeric)\z/ )
                      && ( $column->{type} // '' ) =~ (
                        $function eq 'count'
                        ? qr/\Ainteger\z/
                        : qr/\A(?:decimal|float|number|numeric|integer)\z/
                      );
                    Selecto::Error->throw(
                        'invalid_domain',
                        'association aggregate default must be a finite number',
                        { field => $field }
                      )
                      if exists( $computed->{default} )
                      && (
                          !defined( $computed->{default} )
                        || ref( $computed->{default} )
                        || !Scalar::Util::looks_like_number(
                            $computed->{default}
                        )
                        || !POSIX::isfinite( $computed->{default} )
                      );
                    if (   exists( $computed->{through_owner_keys} )
                        || exists( $computed->{through_exclude_owner_field} ) )
                    {
                        my $bridge = $edge->through;
                        my ($bridge_schema) = $bridge
                          ? grep {
                            ( $_->{source_table} // '' ) eq $bridge->{table}
                          } ( $source, values %$schemas )
                          : ();
                        Selecto::Error->throw(
                            'invalid_domain',
'aggregate bridge keys require a declared bridge relation',
                            { field => $field }
                        ) unless $bridge && $bridge_schema;
                        my $keys = $computed->{through_owner_keys}
                          // [ $bridge->{owner_key} ];
                        my %seen;
                        Selecto::Error->throw(
                            'invalid_domain',
'aggregate through_owner_keys requires 1 to 8 unique bridge keys including owner_key',
                            { field => $field }
                          )
                          unless ref($keys) eq 'ARRAY'
                          && @$keys
                          && @$keys <= 8
                          && !grep { !defined($_) || ref($_) || $seen{$_}++ }
                          @$keys;
                        Selecto::Error->throw(
                            'invalid_domain',
'aggregate through_owner_keys must include the declared bridge owner_key',
                            { field => $field }
                        ) unless grep { $_ eq $bridge->{owner_key} } @$keys;
                        for my $key ( @$keys,
                            exists( $computed->{through_exclude_owner_field} )
                            ? ( $computed->{through_exclude_owner_field} )
                            : () )
                        {
                            _identifier( $key, 'aggregate bridge key' );
                            my $meta = $bridge_schema->{columns}{$key};
                            Selecto::Error->throw(
                                'invalid_domain',
'aggregate bridge keys must be physical and match the owner key type',
                                { field => $field }
                              )
                              unless ref($meta) eq 'HASH'
                              && !exists( $meta->{computed} )
                              && $meta->{type} eq
                              $source->{columns}{ $edge->owner_key }{type};
                        }
                    }
                    if ( exists $computed->{where} ) {
                        my $condition = eval {
                            Selecto::Expression->from_filter_ast(
                                $computed->{where} );
                        };
                        Selecto::Error->throw(
                            'invalid_domain',
                            'association aggregate where must be a filter AST',
                            { field => $field }
                        ) unless $condition;
                        _validate_aggregate_filter( $condition, $target,
                            $schemas, $field, 0 );
                    }
                    return;
                }
                Selecto::Error->throw(
                    'invalid_domain',
'association-exists computed columns require a direct association',
                    { field => $field, association => $association },
                ) if $associations->{$association}->through;
            },
            [ 'source', 'columns', $field, 'computed' ]
        );
    }
    _validate_computed_predicate_cycles( \%predicate_dependencies, $source );
}

# Type-check expression computed columns against the complete domain. Paths
# may cross associations; the declared column type must match the result.

sub _validate_value_expressions {
    my ( $domain, $source, $writes ) = @_;
    my $write_fields = ref($writes) eq 'HASH'
      && ref( $writes->{fields} ) eq 'HASH' ? $writes->{fields} : {};
    for my $field ( @{ $source->{fields} // [] } ) {
        next unless defined($field) && !ref($field);
        my $column = $source->{columns}{$field};
        next
          unless ref($column) eq 'HASH' && ref( $column->{computed} ) eq 'HASH';
        _validation(
            sub {
                my $write = $write_fields->{$field};
                Selecto::Error->throw(
                    'invalid_domain',
                    'computed columns cannot be insertable or updatable',
                    { field => $field },
                  )
                  if ref($write) eq 'HASH'
                  && ( $write->{insertable} || $write->{updatable} );
                return
                  unless ( $column->{computed}{kind} // '' ) eq 'expression';
                require Selecto::ValueExpression;
                my ( $category, $ok, $error );
                $ok = eval {
                    $category = Selecto::ValueExpression->infer(
                        $column->{computed}{expression},
                        resolve =>
                          sub { return $domain->resolve( $_[0] )->{type}; },
                    );
                    1;
                };
                $error = $@;
                Selecto::Error->throw(
                    'invalid_domain',
                    'computed value expression does not type-check',
                    {
                        field  => $field,
                        reason =>
                          ( blessed($error) ? $error->message : 'invalid' )
                    },
                ) unless $ok;
                Selecto::Error->throw(
                    'invalid_domain',
'computed value expression type does not match the declared column type',
                    {
                        field    => $field,
                        declared => $column->{type},
                        inferred => $category
                    },
                  )
                  unless Selecto::ValueExpression->compatible( $column->{type},
                    $category );
            },
            [ 'source', 'columns', $field, 'computed' ]
        );
    }
}

sub _validate_action_eligibility {
    my ( $contract, $source ) = @_;
    my $actions = $contract->{actions} // {};
    _object( $actions, 'actions' );
    for my $action_id ( sort keys %$actions ) {
        _validation(
            sub {
                my $action = $actions->{$action_id};
                _object( $action, "action $action_id" );
                if ( exists $action->{inputs} ) {
                    my $inputs = $action->{inputs};
                    _object( $inputs, "action $action_id inputs" );
                    for my $input_id ( sort keys %$inputs ) {
                        _validation(
                            sub {
                                _identifier( $input_id,
                                    "action $action_id input" );
                                my $input = $inputs->{$input_id};
                                _object( $input,
                                    "action $action_id input $input_id" );
                                if ( exists $input->{type} ) {
                                    _nonblank_string( $input->{type},
                                        "action $action_id input $input_id type"
                                    );
                                }
                                if ( exists $input->{required} ) {
                                    my $required = $input->{required};
                                    my $boolean  = JSON::PP::is_bool($required)
                                      || ( !ref($required)
                                        && "$required" =~ /\A(?:0|1)\z/ );
                                    Selecto::Error->throw(
                                        'invalid_domain',
"action $action_id input $input_id required must be boolean",
                                    ) unless $boolean;
                                }
                            },
                            [ 'actions', $action_id, 'inputs', $input_id ]
                        );
                    }
                }
                return unless exists $action->{selection};
                my $selection = $action->{selection};
                _object( $selection, "action $action_id selection" );
                my $mode = $selection->{mode} // 'rows';
                Selecto::Error->throw( 'invalid_domain',
                    "action $action_id selection mode must be rows or groups",
                ) if ref($mode) || "$mode" !~ /\A(?:rows|groups)\z/;
                for my $key (qw(min_rows max_rows)) {
                    next unless exists $selection->{$key};
                    my $value = $selection->{$key};
                    Selecto::Error->throw(
                        'invalid_domain',
"action $action_id selection $key must be an integer from 1 to 1000",
                      )
                      if ref($value)
                      || "$value" !~ /\A\d+\z/
                      || $value < 1
                      || $value > 1000;
                }
                Selecto::Error->throw(
                    'invalid_domain',
"action $action_id selection max_rows must be at least min_rows",
                  )
                  if exists( $selection->{min_rows} )
                  && exists( $selection->{max_rows} )
                  && $selection->{max_rows} < $selection->{min_rows};
                my $presentation = $selection->{presentation} // 'toolbar';
                Selecto::Error->throw(
                    'invalid_domain',
"action $action_id selection presentation must be toolbar, row_dialog, or row_inline",
                  )
                  if ref($presentation)
                  || "$presentation" !~ /\A(?:toolbar|row_dialog|row_inline)\z/;
                if ( $presentation ne 'toolbar' ) {
                    Selecto::Error->throw(
                        'invalid_domain',
"action $action_id $presentation presentation requires rows mode and max_rows 1",
                      )
                      unless $mode eq 'rows'
                      && exists( $selection->{max_rows} )
                      && $selection->{max_rows} == 1;
                }
                return unless exists $selection->{eligibility_field};
                my $field = _identifier(
                    $selection->{eligibility_field},
                    "action $action_id eligibility field",
                );
                my $column = $source->{columns}{$field};
                Selecto::Error->throw(
                    'invalid_domain',
                    'eligibility_field must name a boolean root field',
                    { action => $action_id, field => $field },
                  )
                  unless ref($column) eq 'HASH'
                  && ( $column->{type} // '' ) eq 'boolean';
            },
            [ 'actions', $action_id ]
        );
    }
}

sub _validate_confirmations {
    my ( $actions, $domain ) = @_;
    return unless ref($actions) eq 'HASH';
    for my $id ( sort keys %$actions ) {
        next
          unless ref( $actions->{$id} ) eq 'HASH'
          && defined $actions->{$id}{confirmation};
        require Selecto::Action::Confirmation;
        _validation(
            sub {
                Selecto::Action::Confirmation->validate( $domain, $id,
                    $actions->{$id}{confirmation} );
            },
            [ 'actions', $id, 'confirmation' ]
        );
    }
    return;
}

my %PREREQUISITE_COMPARATOR = (
    eq  => 'eq',
    neq => 'ne',
    gt  => 'gt',
    gte => 'gte',
    lt  => 'lt',
    lte => 'lte',
    in  => 'in',
);

# Every action whose prerequisites (preconditions and transition source state)
# are non-empty gets a boolean predicate column can_<action>, with Yes/No
# filter choices, unless it sets prerequisite_column false. Columns from an
# earlier parse carry action_prerequisites and are derived again here.
# Malformed prerequisites get no column: plan() rejects the action itself. A
# declared field already named can_<action> is left as it is.

sub _derive_action_prerequisite_columns {
    my ($raw)   = @_;
    my $source  = $raw->{source};
    my $columns = $source->{columns};
    return
      unless ref($columns) eq 'HASH' && ref( $source->{fields} ) eq 'ARRAY';

    my %stale = map { $_ => 1 } grep {
        ref( $columns->{$_} ) eq 'HASH'
          && exists $columns->{$_}{action_prerequisites}
    } keys %$columns;
    delete @$columns{ keys %stale };
    $source->{fields} = [ grep { !defined($_) || ref($_) || !$stale{$_} }
          @{ $source->{fields} } ];

    my $actions = $raw->{actions};
    my %derived;
    for my $action_id ( sort keys %{ ref($actions) eq 'HASH' ? $actions : {} } )
    {
        my $action = $actions->{$action_id};
        next
          unless ref($action) eq 'HASH'
          && _prerequisite_column_enabled( $action, $action_id );
        require Selecto::Action::Planner;
        my $guards =
          eval { Selecto::Action::Planner->prerequisites( $raw, $action ) };
        next unless ref($guards) eq 'ARRAY' && @$guards;
        my $expression = _prerequisite_expression($guards) or next;
        my $field      = "can_$action_id";
        next
          if exists( $columns->{$field} )
          || grep { defined($_) && !ref($_) && $_ eq $field }
          @{ $source->{fields} };
        my $label =
          ( defined( $action->{label} )
              && !ref( $action->{label} ) ? "$action->{label}" : $action_id )
          . ' prerequisites met';
        $columns->{$field} = {
            type => 'boolean',
            ( length($label) <= 80 ? ( label => $label ) : () ),
            action_prerequisites => $action_id,
            computed => { kind => 'predicate', expression => $expression },
        };
        push @{ $source->{fields} }, $field;
        $derived{$field} = 1;
        $raw->{components}{filter_choices}{$field} //= {
            (
                length($label) <= 80 ? ( label => $label ) : ( label => $field )
            ),
            choices => [
                { value => 'true',  label => 'Yes' },
                { value => 'false', label => 'No' }
            ],
        };
    }

    my $choices =
      ref( $raw->{components} ) eq 'HASH'
      ? $raw->{components}{filter_choices}
      : undef;
    delete @$choices{ grep { !$derived{$_} } keys %stale }
      if ref($choices) eq 'HASH';
}

sub _prerequisite_column_enabled {
    my ( $action, $action_id ) = @_;
    return 1 unless exists $action->{prerequisite_column};
    my $enabled = $action->{prerequisite_column};
    Selecto::Error->throw( 'invalid_domain',
        "action $action_id prerequisite_column must be boolean",
      )
      unless JSON::PP::is_bool($enabled)
      || ( defined($enabled) && !ref($enabled) && "$enabled" =~ /\A(?:0|1)\z/ );
    return $enabled ? 1 : 0;
}

# True exactly when every guard holds. A NULL column would make a comparison
# NULL rather than false, so each guarded field must also be non-null; a NULL
# guard value never matches when the action runs, so the column is false.
# Undef when a guard compares with something other than literals.
sub _prerequisite_expression {
    my ($guards) = @_;
    my ( @terms, %not_null );
    for my $guard (@$guards) {
        my ( $field, $value ) = @{$guard}{qw(field value)};
        my $comparator =
          $PREREQUISITE_COMPARATOR{ $guard->{comparator} // 'eq' };
        return [ 'and', [ [ 'is_null', $field ], [ 'not_null', $field ] ] ]
          unless defined $value;
        my $literal =
          $comparator eq 'in'
          ? !grep { ref($_) && !JSON::PP::is_bool($_) } @$value
          : !ref($value) || JSON::PP::is_bool($value);
        return undef unless $literal;
        push @terms, [ 'not_null', $field ] unless $not_null{$field}++;
        push @terms, [ $comparator, $field, $value ];
    }
    return [ 'and', \@terms ];
}

# Aggregate-level dotted operands must not multiply the child rows. Inside
# EXISTS, traversal is contained in the predicate's own correlation scope.
sub _validate_aggregate_filter {
    my ( $node, $relation, $schemas, $field, $inside_exists ) = @_;
    return
      unless Scalar::Util::blessed($node)
      && $node->isa('Selecto::Expression');
    my $resolve = sub {
        my ( $path, $one_only ) = @_;
        my $schema = $relation;
        for my $name ( split /\./, $path ) {
            my $edge = $schema->{associations}{$name};
            my $next =
              ref($edge) eq 'HASH' && defined( $edge->{queryable} )
              ? $schemas->{ $edge->{queryable} }
              : undef;
            Selecto::Error->throw(
                'invalid_domain',
                'aggregate filter association is unavailable',
                { field => $field }
            ) unless ref($next) eq 'HASH';
            Selecto::Error->throw(
                'invalid_domain',
                'aggregate filter requires direct to-one associations',
                { field => $field }
              )
              if $one_only
              && (
                exists( $edge->{through} )
                || (
                    $edge->{cardinality} // (
                        $edge->{related_key} eq ( $next->{primary_key} // 'id' )
                        ? 'one'
                        : 'many'
                    )
                ) ne 'one'
              );
            $schema = $next;
        }
        return $schema;
    };
    if ( $node->kind eq 'exists' ) {
        my ( $path, $predicate ) = @{ $node->arguments };
        my $target = $resolve->( $path, 0 );
        _validate_aggregate_filter( $predicate, $target, $schemas, $field, 1 )
          if defined $predicate;
        return;
    }
    if ( $node->kind eq 'field' ) {
        my @parts = split /\./, $node->arguments->[0];
        my $leaf  = pop @parts;
        my $target =
            @parts
          ? $resolve->( join( '.', @parts ), !$inside_exists )
          : $relation;
        Selecto::Error->throw(
            'invalid_domain',
            'aggregate filter must reference physical associated fields',
            { field => $field }
          )
          unless ref( $target->{columns}{$leaf} ) eq 'HASH'
          && !exists( $target->{columns}{$leaf}{computed} );
        return;
    }
    for my $arg ( @{ $node->arguments } ) {
        _validate_aggregate_filter( $_, $relation, $schemas, $field,
            $inside_exists )
          for ref($arg) eq 'ARRAY' ? @$arg : ($arg);
    }
}

sub _computed_predicate_fields {
    my ($expression) = @_;
    return ()
      unless blessed($expression) && $expression->isa('Selecto::Expression');
    return () if $expression->kind eq 'exists';
    my $arguments = $expression->arguments;
    return ("$arguments->[0]") if $expression->kind eq 'field';
    my @fields;
    for my $argument (@$arguments) {
        if ( blessed($argument) && $argument->isa('Selecto::Expression') ) {
            push @fields, _computed_predicate_fields($argument);
        }
        elsif ( ref($argument) eq 'ARRAY' ) {
            push @fields, map { _computed_predicate_fields($_) } @$argument;
        }
    }
    my %seen;
    return grep { !$seen{$_}++ } @fields;
}

sub _validate_computed_predicate_cycles {
    my ( $dependencies, $source ) = @_;
    my ( %visiting, %visited );
    my $visit;
    $visit = sub {
        my ($field) = @_;
        Selecto::Error->throw(
            'invalid_domain',
            'computed predicate dependency cycle detected',
            { field => $field },
        ) if $visiting{$field};
        return if $visited{$field}++;
        local $visiting{$field} = 1;
        for my $dependency ( @{ $dependencies->{$field} // [] } ) {
            next unless exists $dependencies->{$dependency};
            $visit->($dependency);
        }
    };
    $visit->($_) for sort keys %$dependencies;
}

# A limit carried onto a domain (see Selecto::TenantLimits).
sub _limit_value {
    my ($limit) = @_;
    my $entries = $limit->{entries};
    return {
        ( map { ( $_ => $limit->{$_} ) } qw(domain columns undeclared) ),
        entries => {
            map {
                ( $_ => [ map { _expression_value($_) }
                          @{ $entries->{$_}{conditions} } ] )
            } keys %$entries
        }
    };
}

sub _expression_value {
    my ($expression) = @_;
    return undef unless defined $expression;
    return $expression
      unless blessed($expression) && $expression->isa('Selecto::Expression');
    return {
        kind => $expression->kind,
        (
            defined( $expression->alias_name )
            ? ( alias_name => $expression->alias_name )
            : ()
        ),
        (
            $expression->{_query_filter_list} ? ( _query_filter_list => 1 ) : ()
        ),
        arguments => [
            map {
                ref($_) eq 'ARRAY'
                  ? [ map { _expression_value($_) } @$_ ]
                  : _expression_value($_)
            } @{ $expression->arguments }
        ],
    };
}

sub resolve {
    my ( $self, $path ) = @_;
    my $key = "$path";
    if ( index( $key, '.' ) < 0 ) {
        Selecto::Error->throw( 'unknown_field', "unknown field $path" )
          unless exists $self->{fields}{$key};
        return {
            association      => undef,
            associations     => [],
            association_path => undef,
            field            => $key,
            type             => $self->{fields}{$key},
        };
    }
    my @segments    = split /\./, $key, -1;
    my $field       = pop @segments;
    my $assoc_path  = join( '.', @segments );
    my $resolved    = $self->resolve_association($assoc_path);
    my $association = $resolved->{association};
    my $fields      = $association->fields;
    Selecto::Error->throw( 'unknown_field', "unknown field $path" )
      unless exists $fields->{$field};
    return {
        association      => $association,
        associations     => $resolved->{associations},
        association_path => $assoc_path,
        field            => $field,
        type             => $fields->{$field},
    };
}

# Canonical nested association maps, by the canonical schema graph they were
# built from. Kept off the domain so its digest is unchanged; derived copies
# share the graph, and so the cache, which is freed with it.
fieldhash my %CANONICAL_ASSOCIATIONS;

sub _sealed_canonical_associations {
    return Selecto::Domain::Loaded->seal( _canonical_associations(@_) );
}

sub resolve_association {
    my ( $self, $path ) = @_;
    my @segments = split /\./, defined($path) ? "$path" : '', -1;
    Selecto::Error->throw( 'invalid_field',
        'association path must not be empty' )
      unless @segments && !grep { $_ eq '' } @segments;
    my $associations = $self->{associations};
    my @resolved;
    my $prefix = '';
    for my $name (@segments) {
        my $full_path   = $prefix eq '' ? $name : "$prefix.$name";
        my $association = $associations->{$name};
        Selecto::Error->throw( 'unknown_association',
            "unknown association $full_path" )
          unless $association;
        push @resolved, $association;
        $prefix = $full_path;
        my $queryable = $association->queryable;
        if ( defined($queryable)
            && ref( $self->{canonical_schemas} ) eq 'HASH' )
        {
            my $relation = $self->{canonical_schemas}{$queryable};
            Selecto::Error->throw( 'invalid_domain',
                "missing schema $queryable" )
              unless $relation;

            # The map depends only on the schema graph, joins, tenant family
            # and path, so it is built once rather than on every lookup.
            # Copy before mapping: map aliases its list, and aliasing a hash
            # slice creates missing keys on the sealed domain, changing its
            # digest (configured domain identity has changed).
            my ( $joins, $family ) =
              ( $self->{canonical_joins}, $self->{_tenant_family} );
            my $cache_key = join "\0",
              map( { defined($_) ? refaddr($_) : '' } $joins, $family ),
              $queryable, $prefix;
            $associations =
              $CANONICAL_ASSOCIATIONS{ $self->{canonical_schemas} }{$cache_key}
              //= _sealed_canonical_associations(
                $relation,
                $self->{canonical_schemas},
                $self->{canonical_joins} // {},
                1, $prefix,
                $self->{_tenant_family},
                [
                    defined( $relation->{tenant_field} )
                    ? ("$relation->{tenant_field}")
                    : ()
                ],
                $self->{contract},
              );
        }
        else {
            $associations = $association->associations;
        }
    }
    return {
        association      => $resolved[-1],
        associations     => \@resolved,
        association_path => $prefix,
    };
}

sub compose {
    my ( $invocant, @args )     = @_;
    my ( $base,     @overlays ) = ref($invocant) ? ( $invocant, @args ) : @args;
    require Selecto::Domain::Overlay;
    return Selecto::Domain::Overlay->compose( $base, @overlays );
}

# "tenant_field": false on a joined table says that all tenants share it. The queries
# and writes of a domain take that as no tenant column, so the word is kept beside the
# contract, as the places in it, and is written again where the document is asked for.
sub _take_shared_tables {
    my ($raw) = @_;
    my @places;
    for my $entry ( Selecto::Write::Scope::_domains($raw) ) {
        my ( $domain, $path ) = @$entry;
        my $schemas = ref( $domain->{schemas} ) eq 'HASH' ? $domain->{schemas} : {};
        for my $id ( sort keys %$schemas ) {
            my $relation = $schemas->{$id};
            next unless ref($relation) eq 'HASH' && JSON::PP::is_bool( $relation->{tenant_field} ) && !$relation->{tenant_field};
            delete $relation->{tenant_field};
            push @places, { at => [ @$path, 'schemas', $id ], table => $relation->{source_table} // $id };
        }
    }
    return \@places;
}

sub _restore_shared_tables {
    my ( $self, $contract ) = @_;
    for my $place ( @{ $self->{shared_tables} // [] } ) {
        my $relation = $contract;
        $relation = ref($relation) eq 'HASH' ? $relation->{$_} : undef for @{ $place->{at} };
        $relation->{tenant_field} = JSON::PP::false if ref($relation) eq 'HASH' && !exists $relation->{tenant_field};
    }
    return $contract;
}

# A write asks for them where a reference does not say whose rows it names.
sub _shared_table_names { return [ map { $_->{table} } @{ $_[0]{shared_tables} // [] } ] }

# The domain's own document: the schema 2 document of a schema 2 domain
# (without a declared fingerprint; it is computed), else as_contract.
sub as_document {
    my ($self) = @_;
    return $self->_restore_shared_tables( $self->as_contract ) unless $self->schema_version == 2;
    require Selecto::Domain::SchemaV2;
    return Selecto::Domain::SchemaV2->copy( $self->{schema_v2_document} )
      if ref( $self->{schema_v2_document} ) eq 'HASH';
    my $migrated = Selecto::Domain::SchemaV2->migrate( $self->_restore_shared_tables( $self->as_contract ) );
    Selecto::Error->throw(
        'invalid_domain',
        'domain has no schema 2 document',
        {
            reason => $migrated->{refused}{code},
            path   => $migrated->{refused}{path}
        }
    ) unless $migrated->{document};
    return $migrated->{document};
}

sub as_contract {
    my ($self) = @_;
    return _clone_with_rules( $self->{contract} ) if defined $self->{contract};
    Selecto::Error->throw(
        'invalid_domain_overlay',
'runtime predicate domains cannot be converted to portable overlay contracts',
    ) if defined $self->{required_predicate};

    my %columns = map { $_ => { type => $self->{fields}{$_} } }
      sort keys %{ $self->{fields} };
    my ( %schemas, %joins );
    my $source_associations =
      _portable_associations( $self->{associations}, [], \%schemas, \%joins, );

    my $contract = {
        schema_version => 1,
        name           => $self->{name},
        source         => {
            source_table => $self->{table},
            primary_key  => $self->primary_key,
            fields       => [ sort keys %{ $self->{fields} } ],
            columns      => \%columns,
            associations => $source_associations,
            (
                defined( $self->{fts5_index} )
                ? ( fts5_index => { %{ $self->{fts5_index} } } )
                : ()
            ),
            (
                defined( $self->{tenant_field} )
                ? ( tenant_field => $self->{tenant_field} )
                : ()
            ),
        },
        schemas => \%schemas,
        joins   => \%joins,
    };
    $contract->{components} = dclone( $self->{components} )
      if keys %{ $self->{components} };
    $contract->{query_library} = dclone( $self->{query_library} )
      if keys %{ $self->{query_library} };
    $contract->{co_domains} = dclone( $self->{co_domains} )
      if keys %{ $self->{co_domains} };
    $contract->{domain_dependencies} = dclone( $self->{domain_dependencies} )
      if @{ $self->{domain_dependencies} };
    $contract->{path_aliases} = $self->path_aliases
      if $self->{path_aliases};
    $contract->{operations} = dclone( $self->{operations} )
      if keys %{ $self->{operations} };
    $contract->{experiences} = dclone( $self->{experiences} )
      if keys %{ $self->{experiences} };
    return $contract;
}

sub _portable_associations {
    my ( $associations, $parent_path, $schemas, $joins ) = @_;
    my %references;
    for my $name ( sort keys %$associations ) {
        my $association        = $associations->{$name};
        my @path               = ( @$parent_path, $name );
        my $path               = join( '.', @path );
        my $schema_name        = _portable_schema_name(@path);
        my $fields             = $association->fields;
        my $target_primary_key = $association->target_primary_key
          // ( exists( $fields->{id} ) ? 'id' : ( sort keys %$fields )[0] );
        my %target_columns =
          map { $_ => { type => $fields->{$_} } } sort keys %$fields;
        $schemas->{$schema_name} = {
            (
                defined( $association->values )
                ? ( values => $association->values )
                : ( source_table => $association->table )
            ),
            primary_key => $target_primary_key,
            fields      => [ sort keys %$fields ],
            columns     => \%target_columns,

            # a rebuilt domain keeps the target's tenant field, so
            # its joins stay bounded by the engine tenant.
            (
                defined( $association->target_tenant_field )
                ? ( tenant_field => $association->target_tenant_field )
                : ()
            ),
            associations => _portable_associations(
                $association->associations,
                \@path, $schemas, $joins,
            ),
        };

        # Code cannot describe a join table. The scope key of one names its tenant column.
        my $through = $association->through;
        if ( ref($through) eq 'HASH' && defined( $through->{through_scope_key} ) ) {
            my %keys = map { ( $_ => 1 ) }
              grep { defined && !ref } @{$through}{qw(through_scope_key owner_key related_key)};
            $schemas->{ _portable_schema_name( @path, 'through' ) } = {
                source_table => $through->{table},
                primary_key  => [ sort keys %keys ],
                fields       => [ sort keys %keys ],
                columns      => { map { ( $_ => { type => 'string' } ) } keys %keys },
                tenant_field => $through->{through_scope_key},
                associations => {},
            };
        }
        $references{$name} = {
            queryable   => $schema_name,
            owner_key   => $association->owner_key,
            related_key => $association->related_key,
            cardinality => $association->cardinality,
            (
                defined( $association->ownership )
                ? ( ownership => $association->ownership )
                : ()
            ),
            (
                defined( $association->key_compare )
                ? ( key_compare => $association->key_compare )
                : ()
            ),
            (
                defined( $association->join_strategy )
                ? ( join_strategy => $association->join_strategy, )
                : ()
            ),
            (
                defined( $association->source_scope_key )
                ? (
                    source_scope_key => $association->source_scope_key,
                    target_scope_key => $association->target_scope_key,
                  )
                : ()
            ),
            (
                defined( $association->through )
                ? ( through => $association->through )
                : ()
            ),
            (
                keys( %{ $association->where } )
                ? ( where => $association->where )
                : ()
            ),
            (
                defined( $association->conditions )
                ? (
                    conditions => [
                        map {
                            {
                                %$_,
                                  (
                                    exists( $_->{open} )
                                    ? ( open => JSON::PP::true )
                                    : ()
                                  )
                            }
                        } @{ $association->conditions }
                    ]
                  )
                : ()
            ),
        };
        $joins->{$path} = {
            type => $association->join_mode,
            (
                defined( $association->alias )
                ? ( alias => $association->alias )
                : ()
            ),
            (
                $association->join_mode eq 'star_dimension'
                ? (
                    name          => $association->display_name,
                    display_field => $association->display_field,
                    dimension_key => $association->dimension_key,
                    (
                        defined( $association->display_fallback )
                        ? ( display_fallback => $association->display_fallback,
                          )
                        : ()
                    ),
                  )
                : ()
            ),
        };
    }
    return \%references;
}

sub _portable_schema_name {
    return 'q' . join( '', map { '_' . length($_) . '_' . $_ } @_ );
}

sub authorization_surface {
    my ($self)     = @_;
    my $contract   = $self->contract_json;
    my $writes     = $self->writes;
    my @operations = sort grep {
        ref( $writes->{operations}{$_} ) eq 'HASH'
          && $writes->{operations}{$_}{enabled}
    } keys %{ $writes->{operations} // {} };
    my $actions  = $self->actions;
    my @surfaces = ( { kind => 'read' } );
    push @surfaces, { kind => 'write', operations => \@operations }
      if @operations;
    push @surfaces, { kind => 'action' } if keys %$actions;
    my @actions = map {
        my $action = $actions->{$_};
        +{
            id         => $_,
            label      => $action->{label} // $_,
            capability => $action->{capability},
            scope      => $action->{scope}
        };
    } sort keys %$actions;
    my $extensions =
      ref( $contract->{extensions} ) eq 'HASH' ? $contract->{extensions} : {};
    my $authorization =
      ref( $extensions->{authorization} ) eq 'HASH'
      ? $extensions->{authorization}
      : {};
    my $groups = $authorization->{field_groups} // {};
    Selecto::Error->throw( 'invalid_authorization_surface',
        'field_groups must be an object' )
      unless ref($groups) eq 'HASH';
    my @groups;
    for my $key ( sort keys %$groups ) {
        my $group = $groups->{$key};
        Selecto::Error->throw( 'invalid_authorization_surface',
            'field group must declare tag, label and fields' )
          unless ref($group) eq 'HASH'
          && defined( $group->{tag} )
          && !ref( $group->{tag} )
          && defined( $group->{label} )
          && !ref( $group->{label} )
          && ref( $group->{fields} ) eq 'ARRAY'
          && !grep { !defined($_) || ref($_) } @{ $group->{fields} };
        push @groups,
          {
            key    => $key,
            tag    => $group->{tag},
            label  => $group->{label},
            fields => [ @{ $group->{fields} } ]
          };
    }
    my %marked = map { $_ => [] } qw(hidden internal redacted);
    my $walk;
    $walk = sub {
        my ( $relation, $prefix ) = @_;
        for my $field ( sort keys %{ $relation->fields } ) {
            my $name     = length($prefix) ? "$prefix.$field" : $field;
            my $metadata = $self->field_metadata($name);
            push @{ $marked{$_} }, $name
              for grep { $metadata->{$_} } sort keys %marked;
        }
        my $associations = $relation->associations;
        for my $name ( sort keys %$associations ) {
            $walk->(
                $associations->{$name},
                length($prefix) ? "$prefix.$name" : $name
            );
        }
    };
    $walk->( $self, '' );
    return {
        surfaces     => \@surfaces,
        actions      => \@actions,
        field_groups => \@groups,
        fields       => \%marked
    };
}

sub field_metadata {
    my ( $self, $path ) = @_;
    my $view = $self->_field_metadata_view($path);

    # A deep copy the caller owns. Redaction flags are set on the copy.
    my $metadata = dclone($view);
    return $metadata;
}

# The same metadata field_metadata returns, without the caller-owned copy:
# the declared column itself (or a shallow copy carrying the redaction flags,
# or a fresh empty hash). For library code that only reads keys; it must
# never be modified.
sub _field_metadata_view {
    my ( $self, $path ) = @_;

    # A root column's view is the same sealed record for the life of a loaded
    # domain, so it is resolved once per column. Only declared root columns
    # are kept (the memo is bounded by the contract), and only when the view
    # is that sealed column itself; derived views are rebuilt as before.
    my $memo    = $DERIVED{$self};
    my $columns = $memo && $memo->{field_metadata_views};
    return $columns->{$path} if $columns && exists $columns->{$path};
    my $view = $self->_resolve_field_metadata_view($path);
    $DERIVED{$self}{field_metadata_views}{$path} = $view
      if index( "$path", '.' ) < 0
      && Selecto::Domain::Loaded::is_sealed($view)
      && Selecto::Domain::Loaded::is_sealed($self);
    return $view;
}

sub _resolve_field_metadata_view {
    my ( $self, $path ) = @_;
    my $contract = $self->{contract};
    return {} unless ref($contract) eq 'HASH';
    my @segments = split /\./, "$path", -1;
    my $column;
    my @redacted;
    if ( @segments == 1 ) {
        $column = $contract->{source}{columns}{ $segments[0] }
          if ref( $contract->{source} ) eq 'HASH'
          && ref( $contract->{source}{columns} ) eq 'HASH';
        push @redacted, _redacted( $contract, $segments[0] ),
          (
            ref( $contract->{source} ) eq 'HASH'
            ? _redacted( $contract->{source}, $segments[0] )
            : ()
          );
    }
    elsif ( @segments >= 2 ) {

        # Walk the whole association chain so column metadata such as
        # internal applies at every path depth, not only one hop away.
        my $field = pop @segments;
        my $resolved =
          eval { $self->resolve_association( join( '.', @segments ) ) };
        my $association =
          ref($resolved) eq 'HASH' ? $resolved->{association} : undef;
        my $queryable = blessed($association)
          && $association->can('queryable') ? $association->queryable : undef;
        $column = $contract->{schemas}{$queryable}{columns}{$field}
          if defined($queryable)
          && ref( $contract->{schemas} ) eq 'HASH'
          && ref( $contract->{schemas}{$queryable} ) eq 'HASH'
          && ref( $contract->{schemas}{$queryable}{columns} ) eq 'HASH';
        push @redacted, _redacted( $contract->{schemas}{$queryable}, $field )
          if defined($queryable) && ref( $contract->{schemas} ) eq 'HASH';
        push @redacted, _redacted( $contract, join( '.', @segments, $field ) );
    }
    my $metadata = ref($column) eq 'HASH' ? $column : {};

    # Derive duration metadata without changing legacy normalized contracts or
    # fingerprints. Explicit host units always win.
    if (  !exists( $metadata->{unit} )
        && ref( $metadata->{computed} ) eq 'HASH'
        && ( $metadata->{computed}{kind} // '' ) eq 'expression' )
    {
        my $node = $metadata->{computed}{expression};
        $node = $node->[1]
          if ref($node) eq 'ARRAY' && $node->[0] eq 'clamp_zero';
        if ( ref($node) eq 'ARRAY'
            && $node->[0] =~
            /\A(?:days_between|hours_between|fractional_days_between)\z/ )
        {
            $metadata = {
                %$metadata,
                unit => {
                    kind => 'duration',
                    code => $node->[0] eq 'hours_between' ? 'hour' : 'day'
                }
            };
        }
    }

    # The domain's own columns may withhold one path: the mark holds for this
    # path only, as in the domain's redact_fields.
    my %marks = map { ( $_ => 1 ) } _own_marks( $contract, "$path" );
    $metadata = { %$metadata, %marks } if %marks;

    # A column marked redacted is withheld exactly as one named in a
    # redact_fields list.
    push @redacted, 1 if $metadata->{redacted};

    # Redacted fields are withheld from every untrusted surface exactly like
    # internal columns: field_is_public is false, so API, component, and
    # template catalogs refuse to select, filter, or order on them.
    return { %$metadata, internal => 1, redacted => 1 }
      if grep { $_ } @redacted;
    return $metadata;
}

# The marks by which the domain's own columns withhold a name.
sub _own_marks {
    my ( $contract, $name ) = @_;
    my $columns = ref($contract) eq 'HASH' ? $contract->{columns} : undef;
    my $own     = ref($columns) eq 'HASH'  ? $columns->{$name}    : undef;
    return ref($own) eq 'HASH' ? grep { $own->{$_} } qw(hidden internal redacted) : ();
}

sub _marked_columns {
    my ($contract) = @_;
    return
      ref( $contract->{columns} ) eq 'HASH'
      ? grep { scalar _own_marks( $contract, $_ ) } sort keys %{ $contract->{columns} }
      : ();
}

# Top-level redact_fields names root fields or dotted paths; a relation's
# redact_fields names that relation's own fields.
sub _redacted {
    my ( $spec, $name ) = @_;
    return 0
      unless ref($spec) eq 'HASH' && ref( $spec->{redact_fields} ) eq 'ARRAY';
    return
      scalar grep { defined($_) && !ref($_) && "$_" eq $name }
      @{ $spec->{redact_fields} };
}

sub values_foreign_keys {
    my ($self) = @_;
    return dclone( $self->_values_foreign_keys_view );
}

# The same description, built once per loaded domain and shared read-only;
# values_foreign_keys gives callers their own copy of it.
sub _values_foreign_keys_view {
    return $_[0]
      ->_derived( values_foreign_keys => \&_build_values_foreign_keys );
}

sub _build_values_foreign_keys {
    my ($self) = @_;
    my %foreign_keys;
    for my $name ( sort keys %{ $self->{associations} } ) {
        my $association = $self->{associations}{$name};
        my $values      = $association->values;
        next
          unless defined($values)
          && $association->cardinality eq 'one'
          && !defined( $association->through );
        my $field = $association->owner_key;
        $foreign_keys{$field} = {
            association  => $name,
            display_name => $association->join_mode eq 'star_dimension'
            ? $association->display_name
            : $name,
            value_field => $association->related_key,
            values => [ map { $_->{ $association->related_key } } @$values ],
        };
    }
    return \%foreign_keys;
}

sub normalize_field_value {
    my ( $self, $path, $value ) = @_;
    return $value unless defined($value) && !ref($value);
    my $text_case = $self->_field_metadata_view($path)->{text_case};
    return uc("$value") if defined($text_case) && $text_case eq 'uppercase';
    return lc("$value") if defined($text_case) && $text_case eq 'lowercase';
    return $value;
}

sub normalize_write_assignments {
    my ( $self, $assignments ) = @_;
    return {} unless ref($assignments) eq 'HASH';
    return {
        map { $_ => $self->normalize_field_value( $_, $assignments->{$_} ) }
          keys %$assignments
    };
}

sub field_storage {
    my ( $self, $path ) = @_;
    my $contract = $self->{contract};
    return undef unless ref($contract) eq 'HASH';
    my @segments = split /\./, "$path", -1;
    my $columns;
    if ( @segments == 1 ) {
        $columns = $contract->{source}{columns}
          if ref( $contract->{source} ) eq 'HASH';
    }
    elsif ( @segments >= 2 ) {
        my $field = pop @segments;
        my $resolved =
          eval { $self->resolve_association( join( '.', @segments ) ) };
        my $association =
          ref($resolved) eq 'HASH' ? $resolved->{association} : undef;
        my $queryable = blessed($association)
          && $association->can('queryable') ? $association->queryable : undef;
        $columns = $contract->{schemas}{$queryable}{columns}
          if defined($queryable)
          && ref( $contract->{schemas} ) eq 'HASH'
          && ref( $contract->{schemas}{$queryable} ) eq 'HASH';
        @segments = ($field);
    }
    return undef
      unless ref($columns) eq 'HASH'
      && ref( $columns->{ $segments[0] } ) eq 'HASH';
    return $columns->{ $segments[0] }{storage};
}

sub field_unit {
    my ( $self, $path ) = @_;
    require Selecto::Analytics::UnitRegistry;

    # It reads the column and returns fresh values, so no copy is needed.
    return Selecto::Analytics::UnitRegistry->column_unit(
        $self->_field_metadata_view($path) );
}

# The field's description (column metadata), for people choosing or reading
# it; undef when it has none.
sub field_description {
    my ( $self, $path ) = @_;
    my $description = $self->_field_metadata_view($path)->{description};
    return defined($description) && !ref($description) ? "$description" : undef;
}

# Declared synonyms, in authored order; an empty list when there are none.
# Like field_description, these read what is declared and apply no redaction.
sub field_synonyms {
    my ( $self, $path ) = @_;
    return _synonym_copy( $self->_field_metadata_view($path)->{synonyms} );
}

sub association_synonyms {
    my ( $self, $name ) = @_;
    my $contract = $self->{contract};
    my $associations =
      ref($contract) eq 'HASH' && ref( $contract->{source} ) eq 'HASH'
      ? $contract->{source}{associations}
      : undef;
    my $association =
      ref($associations) eq 'HASH' ? $associations->{$name} : undef;
    return _synonym_copy(
        ref($association) eq 'HASH' ? $association->{synonyms} : undef );
}

sub synonyms {
    my ($self) = @_;
    my $contract = $self->{contract};
    return _synonym_copy(
        ref($contract) eq 'HASH' ? $contract->{synonyms} : undef );
}

# The short names declared for association paths, {alias => path}.
sub path_aliases { return { %{ $_[0]->{path_aliases} // {} } }; }

# A name in a request, with the path of its alias if it starts with one.
sub full_path {
    my ( $self, $name ) = @_;
    return Selecto::PathAliases->field( $self, $name );
}

sub _synonym_copy {
    my ($synonyms) = @_;
    return ref($synonyms) eq 'ARRAY' ? [ map { "$_" } @$synonyms ] : [];
}

# The public fields and root associations a person's or agent's word names, by
# name, path or synonym compared by match key: [{kind => 'association', name}
# ..., {kind => 'field', path} ...], each kind sorted. A related column's
# synonym names every association path that reaches it. Internal and redacted
# fields never match.
sub resolve_term {
    my ( $self, $term ) = @_;
    return [] unless defined($term) && !ref($term);
    my $key   = _synonym_key($term);
    my $named = sub {
        my ( $name, $synonyms ) = @_;
        return _synonym_key($name) eq $key
          || grep { _synonym_key($_) eq $key } @$synonyms;
    };
    my $associations = $self->{associations};
    my @matches      = map { { kind => 'association', name => $_ } }
      grep { $named->( $_, $self->association_synonyms($_) ) }
      sort keys %$associations;
    my @paths = (
        keys %{ $self->{fields} },
        map {
            my $association = $_;
            map { "$association.$_" }
              keys %{ $associations->{$association}->fields }
        } keys %$associations
    );
    push @matches, map { { kind => 'field', path => $_ } }
      grep {
             $self->field_is_public($_)
          && $named->( $_, $self->field_synonyms($_) )
      } sort @paths;
    return \@matches;
}

sub field_behavior {
    my ( $self, $path ) = @_;
    require Selecto::Analytics::UnitRegistry;

    # It reads the column and returns fresh values, so no copy is needed.
    return Selecto::Analytics::UnitRegistry->column_behavior(
        $self->_field_metadata_view($path) );
}

sub field_is_public {
    my ( $self, $path ) = @_;
    my $metadata = $self->_field_metadata_view($path);
    return $metadata->{internal} || $metadata->{hidden} ? 0 : 1;
}

sub _normalize_fields {
    my ( $value, $label, $field_path ) = @_;
    _object( $value, $label );
    Selecto::Error->throw( 'invalid_domain', "$label must not be empty" )
      unless keys %$value;
    my %fields;
    for my $name ( sort keys %$value ) {
        _validation(
            sub {
                $fields{ _identifier( $name, 'field' ) } =
                  _required_string( $value->{$name}, "$label type" );
            },
            sub { [ @{ $field_path // [ "source", "columns" ] }, $name ] }
        );
    }
    return \%fields;
}

sub _normalize_components {
    my ($value) = @_;
    return {} unless defined $value;
    _object( $value, 'components' );
    _reject_unknown( $value, \%COMPONENTS, 'components' );
    my %components;
    if ( exists $value->{query_params} ) {
        my $query_params = $value->{query_params};
        my $boolean      = JSON::PP::is_bool($query_params)
          || ( defined($query_params)
            && !ref($query_params)
            && "$query_params" =~ /\A(?:0|1)\z/ );
        Selecto::Error->throw( 'invalid_domain',
            'components query_params must be a boolean' )
          unless $boolean;
        $components{query_params} = $query_params ? 1 : 0;
    }
    if ( exists $value->{filter_choices} ) {
        my $filters = $value->{filter_choices};
        _object( $filters, 'components filter_choices' );
        my %normalized;
        for my $path ( sort keys %$filters ) {
            _validation(
                sub {
                    Selecto::Error->throw( 'invalid_domain',
                        'filter choice field path is invalid' )
                      unless $path =~
                      /\A[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*\z/;
                    my $spec = $filters->{$path};
                    _object( $spec, "filter choices for $path" );
                    _reject_unknown(
                        $spec,
                        {
                            label         => 1,
                            description   => 1,
                            choices       => 1,
                            conditional   => 1,
                            picker_hidden => 1
                        },
                        "filter choices for $path"
                    );
                    my $label = _nonblank_string( $spec->{label},
                        "filter choices for $path label" );
                    my $choices = $spec->{choices};
                    Selecto::Error->throw( 'invalid_domain',
                        "filter choices for $path need 1-500 items" )
                      unless ref($choices) eq 'ARRAY'
                      && @$choices >= 1
                      && @$choices <= 500;
                    my ( %seen, @items );

                    for my $choice (@$choices) {
                        _object( $choice, "filter choice for $path" );
                        _reject_unknown(
                            $choice,
                            { value => 1, label => 1 },
                            "filter choice for $path"
                        );
                        my $item_value = _nonblank_string( $choice->{value},
                            "filter choice value for $path" );
                        Selecto::Error->throw( 'invalid_domain',
"filter choice value for $path cannot contain a comma"
                        ) if $item_value =~ /,/;
                        Selecto::Error->throw( 'invalid_domain',
                            "duplicate filter choice value for $path" )
                          if $seen{$item_value}++;
                        push @items,
                          {
                            value => $item_value,
                            label => _nonblank_string(
                                $choice->{label},
                                "filter choice label for $path"
                            ),
                          };
                    }
                    my %normalized_spec =
                      ( label => $label, choices => \@items );
                    $normalized_spec{description} =
                      _description( $spec->{description},
                        "filter choices for $path description" )
                      if exists $spec->{description};
                    if ( exists $spec->{conditional} ) {
                        my $conditional = $spec->{conditional};
                        _object( $conditional,
                            "conditional filter choices for $path" );
                        _reject_unknown(
                            $conditional,
                            {
                                map { $_ => 1 }
                                  qw(when_field present_field absent_field)
                            },
                            "conditional filter choices for $path"
                        );
                        for my $key (qw(when_field present_field absent_field))
                        {
                            my $field = _nonblank_string( $conditional->{$key},
                                "conditional filter choices for $path $key" );
                            Selecto::Error->throw( 'invalid_domain',
"conditional filter choices for $path $key is not a field path"
                              )
                              unless $field =~
/\A[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*\z/;
                        }
                        $normalized_spec{conditional} = {%$conditional};
                    }
                    if ( exists $spec->{picker_hidden} ) {
                        my $hidden = $spec->{picker_hidden};
                        Selecto::Error->throw( 'invalid_domain',
"filter choices for $path picker_hidden must be a boolean"
                          )
                          unless JSON::PP::is_bool($hidden)
                          || ( !ref($hidden) && "$hidden" =~ /\A(?:0|1)\z/ );
                        $normalized_spec{picker_hidden} = $hidden ? 1 : 0;
                    }
                    $normalized{$path} = \%normalized_spec;
                },
                [ 'components', 'filter_choices', $path ]
            );
        }
        $components{filter_choices} = \%normalized;
    }
    if ( exists $value->{filter_picker_hidden_paths} ) {
        my $paths = $value->{filter_picker_hidden_paths};
        Selecto::Error->throw( 'invalid_domain',
            'components filter_picker_hidden_paths must be an array' )
          unless ref($paths) eq 'ARRAY';
        my @paths;
        for my $path (@$paths) {
            Selecto::Error->throw( 'invalid_domain',
'filter picker hidden path must be a field path or dotted prefix'
              )
              unless defined($path)
              && !ref($path)
              && $path =~
              /\A[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*\.?\z/;
            push @paths, "$path";
        }
        $components{filter_picker_hidden_paths} = \@paths;
    }
    if ( exists $value->{picker_visible_id_paths} ) {
        my $paths = $value->{picker_visible_id_paths};
        Selecto::Error->throw( 'invalid_domain',
            'components picker_visible_id_paths must be an array' )
          unless ref($paths) eq 'ARRAY';
        my @paths;
        for my $path (@$paths) {
            Selecto::Error->throw( 'invalid_domain',
                'picker visible ID path must be a field path' )
              unless defined($path)
              && !ref($path)
              && $path =~
              /\A[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*\z/;
            push @paths, "$path";
        }
        $components{picker_visible_id_paths} = \@paths;
    }
    return \%components;
}

sub _validate_conditional_filter_choices {
    my ($domain) = @_;
    my $choices = $domain->components->{filter_choices} // {};
    for my $path ( sort keys %$choices ) {
        _validation(
            sub {
                my $conditional = $choices->{$path}{conditional};
                return unless ref($conditional) eq 'HASH';
                Selecto::Error->throw( 'invalid_domain',
                    "conditional filter $path conflicts with a domain field" )
                  if eval { $domain->resolve($path) };
                my %resolved;
                my $conditional_errors = _collector() ? _collector()->count : 0;
                for my $key (qw(when_field present_field absent_field)) {
                    _validation(
                        sub {
                            my $field = $conditional->{$key};
                            my $entry = eval { $domain->resolve($field) };
                            Selecto::Error->throw( 'invalid_domain',
"conditional filter $path references unavailable $key $field"
                            ) unless $entry;
                            Selecto::Error->throw( 'invalid_domain',
"conditional filter $path cannot use a to-many $key"
                              )
                              if grep { $_->cardinality eq 'many' }
                              @{ $entry->{associations} // [] };
                            $resolved{$key} = $entry;
                        },
                        [
                            'components', 'filter_choices',
                            $path,        'conditional',
                            $key
                        ]
                    );
                }
                return
                  if _collector()
                  && _collector()->count > $conditional_errors;
                Selecto::Error->throw( 'invalid_domain',
                    "conditional filter $path must compare the same field type"
                  )
                  unless $resolved{present_field}{type} eq
                  $resolved{absent_field}{type};
            },
            [ 'components', 'filter_choices', $path, 'conditional' ]
        );
    }
}

sub _validate_picker_visible_id_paths {
    my ($domain) = @_;
    for my $path ( @{ $domain->components->{picker_visible_id_paths} // [] } ) {
        Selecto::Error->throw( 'invalid_domain',
            "picker visible ID path $path is not a domain field" )
          unless eval { $domain->resolve($path) };
    }
}

sub _normalize_query_library {
    my ($value) = @_;
    return {} unless defined $value;
    _object( $value, 'query_library' );
    require Selecto::ConfiguredDomain;
    Selecto::ConfiguredDomain->admit_library($value);
    my %known = map { $_ => 1 }
      qw(segments projections orderings views segment_picker_groups);
    _reject_unknown( $value, \%known, 'query_library' );
    my %library;

    for my $registry (qw(segments projections orderings views)) {
        my $definitions =
          exists( $value->{$registry} ) ? $value->{$registry} : {};
        _object( $definitions, "query_library $registry" );
        $library{$registry} = dclone($definitions);
    }
    if ( exists $value->{segment_picker_groups} ) {
        my $groups = $value->{segment_picker_groups};
        _object( $groups, 'query_library segment_picker_groups' );
        my %used_segment;
        for my $id ( sort keys %$groups ) {
            Selecto::Error->throw( 'invalid_domain',
'segment picker group ID must use letters, digits, or underscores'
            ) unless $id =~ /\A[A-Za-z][A-Za-z0-9_]*\z/;
            my $group = $groups->{$id};
            _object( $group, "segment picker group $id" );
            _reject_unknown(
                $group,
                {
                    map { $_ => 1 }
                      qw(label description off_label choices default default_views)
                },
                "segment picker group $id"
            );
            _nonblank_string( $group->{label},
                "segment picker group $id label" );
            Selecto::Error->throw( 'invalid_domain',
                "segment picker group $id description must be a string" )
              if exists( $group->{description} )
              && (!defined( $group->{description} )
                || ref( $group->{description} ) );
            _nonblank_string( $group->{off_label},
                "segment picker group $id off_label" )
              if exists $group->{off_label};
            my $choices = $group->{choices};
            Selecto::Error->throw( 'invalid_domain',
                "segment picker group $id needs at least two choices" )
              unless ref($choices) eq 'ARRAY' && @$choices >= 2;

            for my $choice (@$choices) {
                _object( $choice, "segment picker group $id choice" );
                _reject_unknown(
                    $choice,
                    { segment => 1, label => 1 },
                    "segment picker group $id choice"
                );
                my $segment = _nonblank_string( $choice->{segment},
                    "segment picker group $id choice segment" );
                _nonblank_string( $choice->{label},
                    "segment picker group $id choice label" );
                Selecto::Error->throw( 'invalid_domain',
"segment picker group $id references unknown segment $segment"
                ) unless ref( $library{segments}{$segment} ) eq 'HASH';
                Selecto::Error->throw( 'invalid_domain',
                    "segment $segment belongs to more than one picker group" )
                  if $used_segment{$segment}++;
            }
        }
        for my $id ( sort keys %$groups ) {
            my $g = $groups->{$id};
            if ( exists $g->{default} ) {
                _nonblank_string( $g->{default},
                    "segment picker group $id default" );
                Selecto::Error->throw( 'invalid_domain',
                    "segment picker group $id default must name a choice" )
                  unless grep { $_->{segment} eq $g->{default} }
                  @{ $g->{choices} };
            }
            if ( exists $g->{default_views} ) {
                Selecto::Error->throw( 'invalid_domain',
"segment picker group $id default_views requires a default and view names"
                  )
                  unless exists( $g->{default} )
                  && ref( $g->{default_views} ) eq 'ARRAY'
                  && !grep {
                    !defined($_) || ref($_) || !/\A(?:detail|aggregate|graph)\z/
                  } @{ $g->{default_views} };
            }
        }
        $library{segment_picker_groups} = dclone($groups);
    }
    return \%library;
}

sub _normalize_co_domains {
    my ($value) = @_;
    return {} unless defined $value;
    _object( $value, 'co_domains' );
    my %co_domains;
    my %known = map { $_ => 1 } qw(
      domain view segments projection ordering parameters search result
    );
    my %search_known = map { $_ => 1 } qw(fields configuration mode rank);
    my %result_known =
      map { $_ => 1 } qw(value_field label_field description_fields);

    for my $raw_id ( sort keys %$value ) {
        _validation(
            sub {
                my $id         = _identifier( $raw_id, 'co-domain' );
                my $definition = $value->{$raw_id};
                _object( $definition, "co-domain $id" );
                _reject_unknown( $definition, \%known, "co-domain $id" );
                my %normalized = (
                    domain => _identifier(
                        $definition->{domain}, "co-domain $id domain"
                    ),
                );
                for my $key (qw(view projection ordering)) {
                    next unless exists $definition->{$key};
                    $normalized{$key} =
                      _identifier( $definition->{$key}, "co-domain $id $key", );
                }
                if ( exists $definition->{segments} ) {
                    Selecto::Error->throw( 'invalid_domain',
                        "co-domain $id segments must be an array",
                    ) unless ref( $definition->{segments} ) eq 'ARRAY';
                    $normalized{segments} =
                      [ map { _identifier( $_, "co-domain $id segment" ) }
                          @{ $definition->{segments} } ];
                }
                Selecto::Error->throw(
                    'invalid_domain',
                    "co-domain $id requires exactly one of view or projection",
                  )
                  unless ( defined( $normalized{view} ) ? 1 : 0 ) +
                  ( defined( $normalized{projection} ) ? 1 : 0 ) == 1;
                Selecto::Error->throw(
                    'invalid_domain',
"co-domain $id view cannot be combined with segments or ordering",
                  )
                  if defined( $normalized{view} )
                  && ( exists( $normalized{segments} )
                    || defined( $normalized{ordering} ) );
                if ( exists $definition->{parameters} ) {
                    _object( $definition->{parameters},
                        "co-domain $id parameters" );
                    $normalized{parameters} =
                      dclone( $definition->{parameters} );
                }

                my $search = $definition->{search};
                _object( $search, "co-domain $id search" );
                _reject_unknown( $search, \%search_known,
                    "co-domain $id search" );
                Selecto::Error->throw( 'invalid_domain',
                    "co-domain $id search fields must be a non-empty array",
                  )
                  unless ref( $search->{fields} ) eq 'ARRAY'
                  && @{ $search->{fields} };
                my %normalized_search = (
                    fields => [
                        map {
                            my $field =
                              _required_string( $_,
                                "co-domain $id search field" );
                            Selecto::Error->throw( 'invalid_domain',
                                "co-domain $id search field is invalid" )
                              unless $field =~
/\A[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*\z/;
                            $field;
                        } @{ $search->{fields} }
                    ],
                    configuration => lc(
                        _nonblank_string(
                            $search->{configuration} // 'simple',
                            "co-domain $id search configuration",
                        )
                    ),
                    mode => lc(
                        _required_string(
                            $search->{mode} // 'plain',
                            "co-domain $id search mode",
                        )
                    ),
                );
                Selecto::Error->throw( 'invalid_domain',
                    "co-domain $id search mode is not available" )
                  unless $normalized_search{mode} =~
                  /\A(?:plain|phrase|websearch|prefix)\z/;
                if ( exists $search->{rank} ) {
                    my $rank    = $search->{rank};
                    my $boolean = JSON::PP::is_bool($rank)
                      || ( !ref($rank) && "$rank" =~ /\A(?:0|1)\z/ );
                    Selecto::Error->throw( 'invalid_domain',
                        "co-domain $id search rank must be a boolean",
                    ) unless $boolean;
                    $normalized_search{rank} = $rank ? 1 : 0;
                }
                $normalized{search} = \%normalized_search;

                my $result = $definition->{result};
                _object( $result, "co-domain $id result" );
                _reject_unknown( $result, \%result_known,
                    "co-domain $id result" );
                my %normalized_result;
                for my $key (qw(value_field label_field)) {
                    my $field =
                      _required_string( $result->{$key},
                        "co-domain $id result $key" );
                    Selecto::Error->throw( 'invalid_domain',
                        "co-domain $id result $key is invalid" )
                      unless $field =~
                      /\A[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*\z/;
                    $normalized_result{$key} = $field;
                }
                my $description_fields = $result->{description_fields} // [];
                Selecto::Error->throw(
                    'invalid_domain',
                    "co-domain $id result description_fields must be an array",
                ) unless ref($description_fields) eq 'ARRAY';
                $normalized_result{description_fields} = [
                    map {
                        my $field =
                          _required_string( $_,
                            "co-domain $id description field" );
                        Selecto::Error->throw( 'invalid_domain',
                            "co-domain $id description field is invalid" )
                          unless $field =~
/\A[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*\z/;
                        $field;
                    } @$description_fields
                ];
                $normalized{result} = \%normalized_result;
                $co_domains{$id} = \%normalized;
            },
            [ 'co_domains', $raw_id ]
        );
    }
    return \%co_domains;
}

sub _normalize_domain_dependencies {
    my ($value) = @_;
    return [] unless defined $value;
    Selecto::Error->throw( 'invalid_domain',
        'domain_dependencies must be an array' )
      unless ref($value) eq 'ARRAY';
    my %known = map { $_ => 1 } qw(
      provider contract accepts expected_fingerprint uses satisfies
    );
    my %uses_known = map { $_ => 1 } qw(fields filters query_members);
    my @dependencies;

    for my $index ( 0 .. $#$value ) {
        _validation(
            sub {
                my $dependency = $value->[$index];
                _object( $dependency, "domain dependency $index" );
                _reject_unknown( $dependency, \%known,
                    "domain dependency $index" );
                _nonblank_string( $dependency->{provider},
                    "domain dependency $index provider" );
                _nonblank_string( $dependency->{contract},
                    "domain dependency $index contract" );
                for my $key (qw(accepts expected_fingerprint)) {
                    _nonblank_string( $dependency->{$key},
                        "domain dependency $index $key" )
                      if exists $dependency->{$key};
                }
                if ( exists $dependency->{uses} ) {
                    _object( $dependency->{uses},
                        "domain dependency $index uses" );
                    _reject_unknown( $dependency->{uses}, \%uses_known,
                        "domain dependency $index uses" );
                    _identifier_list(
                        $dependency->{uses}{$_},
                        "domain dependency $index uses $_",
                    ) for keys %{ $dependency->{uses} };
                }
                _identifier_list( $dependency->{satisfies},
                    "domain dependency $index satisfies" )
                  if exists $dependency->{satisfies};
                push @dependencies, dclone($dependency);
            },
            [ 'domain_dependencies', $index ]
        );
    }
    return \@dependencies;
}

sub _normalize_consumer_registry {
    my ( $value, $section ) = @_;
    return {} unless defined $value;
    _object( $value, $section );
    my %registry;
    for my $id ( keys %$value ) {
        _validation(
            sub {
                _nonblank_string( $id, "$section id" );
                _object( $value->{$id}, "$section entry $id" );
                $registry{$id} = dclone( $value->{$id} );
            },
            [ $section, $id ]
        );
    }
    return \%registry;
}

sub _identifier_list {
    my ( $value, $label ) = @_;
    Selecto::Error->throw( 'invalid_domain', "$label must be an array" )
      unless ref($value) eq 'ARRAY';
    _nonblank_string( $_, "$label entry" ) for @$value;
}

sub _validate_detail_actions {
    my ( $domain, $value ) = @_;
    return {} unless defined $value;
    _object( $value, 'detail_actions' );
    my %actions;
    for my $raw_id ( sort keys %$value ) {
        _validation(
            sub {
                my $id     = _identifier( $raw_id, 'detail action' );
                my $action = $value->{$raw_id};
                _object( $action, "detail action $id" );
                _reject_unknown( $action, \%DETAIL_ACTION,
                    "detail action $id" );
                my $name =
                  _required_string( $action->{name}, "detail action $id name" );
                my $type =
                  lc _required_string( $action->{type},
                    "detail action $id type" );
                Selecto::Error->throw(
                    'invalid_domain',
                    "unsupported detail action type $type",
                    { action => $id },
                  )
                  unless $type eq 'external_link'
                  || $type eq 'iframe_modal'
                  || $type eq 'record_editor';
                my $description;

                if ( defined( $action->{description} ) ) {
                    $description = _required_string(
                        $action->{description},
                        "detail action $id description",
                    );
                }
                my $capability;
                if ( defined( $action->{capability} ) ) {
                    $capability =
                      _required_string( $action->{capability},
                        "detail action $id capability",
                      );
                }
                my $required_fields = $action->{required_fields} // [];
                Selecto::Error->throw( 'invalid_domain',
                    "detail action $id required_fields must be an array",
                ) unless ref($required_fields) eq 'ARRAY';
                my ( @fields, %seen_field );
                my $required_errors = _collector() ? _collector()->count : 0;
                for my $required_index ( 0 .. $#$required_fields ) {
                    _validation(
                        sub {
                            my $raw_field = $required_fields->[$required_index];
                            Selecto::Error->throw(
                                'invalid_domain',
"detail action $id required field must be a field path",
                              )
                              if !defined($raw_field)
                              || ref($raw_field)
                              || "$raw_field" !~
/\A[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*\z/;
                            my $field = "$raw_field";
                            return if $seen_field{$field}++;
                            my $resolved = eval { $domain->resolve($field) };
                            Selecto::Error->throw(
                                'unknown_field',
"detail action $id required field is not queryable",
                                { action => $id, field => $field },
                            ) unless $resolved;
                            Selecto::Error->throw(
                                'invalid_domain',
"detail action $id required field cannot denormalize rows",
                                { action => $id, field => $field },
                              )
                              if grep { $_->cardinality eq 'many' }
                              @{ $resolved->{associations} // [] };
                            push @fields, $field;
                        },
                        [
                            'detail_actions',  $id,
                            'required_fields', $required_index
                        ]
                    );
                }
                return
                  if _collector()
                  && _collector()->count > $required_errors;
                my $payload = $action->{payload};
                _object( $payload, "detail action $id payload" );
                _reject_unknown( $payload, \%DETAIL_ACTION_PAYLOAD,
                    "detail action $id payload" );
                if ( $type eq 'record_editor' ) {
                    my @unsupported = grep { exists $payload->{$_} } qw(
                      url_template target allow referrer_policy sandbox
                    );
                    Selecto::Error->throw(
                        'invalid_domain',
"detail action $id record editor payload contains unsupported settings",
                        { action => $id, settings => \@unsupported },
                    ) if @unsupported;
                    my $editor =
                      _identifier( $payload->{editor},
                        "detail action $id payload editor",
                      );
                    return if _collector() && grep {
                             @{ $_->{path} // [] } >= 2
                          && $_->{path}[0] eq 'editors'
                          && $_->{path}[1] eq $editor
                    } @{ _collector()->errors };
                    Selecto::Error->throw(
                        'invalid_domain',
                        "detail action $id references an unknown editor",
                        { action => $id, editor => $editor },
                    ) unless exists( $domain->{editors}{$editor} );
                    my $target_field = _identifier(
                        $payload->{target_field} // $domain->primary_key,
                        "detail action $id payload target_field",
                    );
                    Selecto::Error->throw(
                        'invalid_domain',
"detail action $id target_field is not a required field",
                        { action => $id, field => $target_field },
                    ) unless grep { $_ eq $target_field } @fields;
                    my $title =
                      defined( $payload->{title} )
                      ? _required_string( $payload->{title},
                        "detail action $id payload title" )
                      : $name;
                    my %required = map { $_ => 1 } @fields;
                    my @title_placeholders =
                      $title =~ /\{\{\s*([^}]+?)\s*\}\}/g;

                    for my $placeholder (@title_placeholders) {
                        Selecto::Error->throw(
                            'invalid_domain',
"detail action $id title placeholder is not a required field",
                            { action => $id, field => $placeholder },
                        ) unless $required{$placeholder};
                    }
                    my $title_without_placeholders = $title;
                    $title_without_placeholders =~ s/\{\{\s*[^}]+?\s*\}\}//g;
                    Selecto::Error->throw(
                        'invalid_domain',
                        "detail action $id title has malformed placeholders",
                        { action => $id },
                    ) if $title_without_placeholders =~ /[{}]/;
                    my $size =
                      defined( $payload->{size} )
                      ? lc _required_string( $payload->{size},
                        "detail action $id payload size" )
                      : 'lg';
                    Selecto::Error->throw(
                        'invalid_domain',
                        "detail action $id editor size is not available",
                        { action => $id, size => $size },
                      )
                      unless $size =~
                      /\A(?:sm|md|lg|xl|full|third|fullscreen)\z/;
                    my $navigation_enabled =
                      exists( $payload->{navigation_enabled} )
                      ? $payload->{navigation_enabled}
                      : 1;
                    my $boolean = JSON::PP::is_bool($navigation_enabled)
                      || ( !ref($navigation_enabled)
                        && "$navigation_enabled" =~ /\A(?:0|1)\z/ );
                    Selecto::Error->throw(
                        'invalid_domain',
"detail action $id navigation_enabled must be a boolean",
                        { action => $id },
                    ) unless $boolean;
                    $actions{$id} = {
                        name            => $name,
                        type            => $type,
                        required_fields => \@fields,
                        payload         => {
                            editor             => $editor,
                            target_field       => $target_field,
                            title              => $title,
                            size               => $size,
                            navigation_enabled => $navigation_enabled ? 1 : 0,
                        },
                        (
                            defined($description)
                            ? ( description => $description )
                            : ()
                        ),
                        (
                            defined($capability) ? ( capability => $capability )
                            : ()
                        ),
                    };
                    return;
                }
                my $url_template = _required_string(
                    $payload->{url_template},
                    "detail action $id payload url_template",
                );
                my $url_safety = $url_template;
                $url_safety =~ s/\{\{ *[A-Za-z_][A-Za-z0-9_.]* *\}\}/field/g;
                Selecto::Error->throw(
                    'invalid_domain',
                    "detail action $id URL template is not safe",
                    { action => $id },
                  )
                  if $url_safety   =~ /[\x00-\x20\x7f\\]/
                  || $url_template =~ m{\A//}
                  || $url_template =~ /\A(?:javascript|data|vbscript):/i
                  || $url_template =~ /\A(?!https?:)[A-Za-z][A-Za-z0-9+.-]*:/i;
                my %required     = map { $_ => 1 } @fields;
                my @placeholders = $url_template =~ /\{\{\s*([^}]+?)\s*\}\}/g;
                Selecto::Error->throw(
                    'invalid_domain',
                    "detail action $id URL template requires placeholders",
                    { action => $id },
                ) unless @placeholders;

                for my $placeholder (@placeholders) {
                    Selecto::Error->throw(
                        'invalid_domain',
"detail action $id URL placeholder is not a required field",
                        { action => $id, field => $placeholder },
                    ) unless $required{$placeholder};
                }
                my $without_placeholders = $url_template;
                $without_placeholders =~ s/\{\{\s*[^}]+?\s*\}\}//g;
                Selecto::Error->throw(
                    'invalid_domain',
                    "detail action $id URL template has malformed placeholders",
                    { action => $id },
                ) if $without_placeholders =~ /[{}]/;
                my %normalized_payload = ( url_template => $url_template );
                if ( $type eq 'external_link' ) {
                    for my $key (
                        qw(title size allow referrer_policy sandbox navigation_enabled)
                      )
                    {
                        Selecto::Error->throw(
                            'invalid_domain',
"detail action $id payload $key is only available for iframe_modal",
                            { action => $id },
                        ) if exists $payload->{$key};
                    }
                    my $target =
                      defined( $payload->{target} )
                      ? _required_string( $payload->{target},
                        "detail action $id payload target" )
                      : '_self';
                    Selecto::Error->throw(
                        'invalid_domain',
                        "detail action $id target is not available",
                        { action => $id, target => $target },
                    ) unless $target =~ /\A_(?:self|blank|parent|top)\z/;
                    $normalized_payload{target} = $target;
                }
                else {
                    Selecto::Error->throw(
                        'invalid_domain',
"detail action $id payload target is only available for external_link",
                        { action => $id },
                    ) if exists $payload->{target};
                    my $title =
                      defined( $payload->{title} )
                      ? _required_string( $payload->{title},
                        "detail action $id payload title" )
                      : $name;
                    my @title_placeholders =
                      $title =~ /\{\{\s*([^}]+?)\s*\}\}/g;
                    for my $placeholder (@title_placeholders) {
                        Selecto::Error->throw(
                            'invalid_domain',
"detail action $id title placeholder is not a required field",
                            { action => $id, field => $placeholder },
                        ) unless $required{$placeholder};
                    }
                    my $title_without_placeholders = $title;
                    $title_without_placeholders =~ s/\{\{\s*[^}]+?\s*\}\}//g;
                    Selecto::Error->throw(
                        'invalid_domain',
                        "detail action $id title has malformed placeholders",
                        { action => $id },
                    ) if $title_without_placeholders =~ /[{}]/;
                    my $size =
                      defined( $payload->{size} )
                      ? lc _required_string( $payload->{size},
                        "detail action $id payload size" )
                      : 'xl';
                    Selecto::Error->throw(
                        'invalid_domain',
                        "detail action $id iframe size is not available",
                        { action => $id, size => $size },
                      )
                      unless $size =~
                      /\A(?:sm|md|lg|xl|full|third|fullscreen)\z/;
                    my $referrer_policy =
                      defined( $payload->{referrer_policy} )
                      ? lc _required_string(
                        $payload->{referrer_policy},
                        "detail action $id payload referrer_policy",
                      )
                      : 'strict-origin-when-cross-origin';
                    Selecto::Error->throw(
                        'invalid_domain',
"detail action $id iframe referrer policy is not available",
                        { action => $id, referrer_policy => $referrer_policy },
                      )
                      unless $referrer_policy =~
/\A(?:no-referrer|no-referrer-when-downgrade|origin|origin-when-cross-origin|same-origin|strict-origin|strict-origin-when-cross-origin|unsafe-url)\z/;
                    my $navigation_enabled =
                      exists( $payload->{navigation_enabled} )
                      ? $payload->{navigation_enabled}
                      : 1;
                    my $boolean = JSON::PP::is_bool($navigation_enabled)
                      || ( !ref($navigation_enabled)
                        && "$navigation_enabled" =~ /\A(?:0|1)\z/ );
                    Selecto::Error->throw(
                        'invalid_domain',
"detail action $id navigation_enabled must be a boolean",
                        { action => $id },
                    ) unless $boolean;
                    $normalized_payload{title}           = $title;
                    $normalized_payload{size}            = $size;
                    $normalized_payload{referrer_policy} = $referrer_policy;
                    $normalized_payload{navigation_enabled} =
                      $navigation_enabled ? 1 : 0;

                    for my $key (qw(allow sandbox)) {
                        next unless exists $payload->{$key};
                        my $setting =
                          _required_string( $payload->{$key},
                            "detail action $id payload $key",
                          );
                        Selecto::Error->throw(
                            'invalid_domain',
"detail action $id iframe $key contains unsafe characters",
                            { action => $id },
                        ) if $setting =~ /[\x00-\x1f\x7f<>"'`]/;
                        $normalized_payload{$key} = $setting;
                    }
                }
                $actions{$id} = {
                    name            => $name,
                    type            => $type,
                    required_fields => \@fields,
                    payload         => \%normalized_payload,
                    (
                        defined($description) ? ( description => $description )
                        : ()
                    ),
                    (
                        defined($capability) ? ( capability => $capability )
                        : ()
                    ),
                };
            },
            [ 'detail_actions', $raw_id ]
        );
    }
    return \%actions;
}

sub _validate_editors {
    my ( $domain, $value ) = @_;
    return {} unless defined $value;
    _object( $value, 'editors' );
    my $contract = $domain->{contract} // {};
    my $writes   = $contract->{writes} // {};
    my $update =
      ref( $writes->{operations} ) eq 'HASH'
      ? $writes->{operations}{update}
      : undef;
    my $write_fields =
      ref( $writes->{fields} ) eq 'HASH' ? $writes->{fields} : {};
    my $actions =
      ref( $contract->{actions} ) eq 'HASH' ? $contract->{actions} : {};
    my %editors;

    for my $raw_id ( sort keys %$value ) {
        _validation(
            sub {
                my $id     = _identifier( $raw_id, 'editor' );
                my $editor = $value->{$raw_id};
                _object( $editor, "editor $id" );
                _reject_unknown( $editor, \%EDITOR, "editor $id" );
                Selecto::Error->throw(
                    'invalid_domain',
                    "editor $id requires an enabled update write operation",
                    { editor => $id },
                ) unless ref($update) eq 'HASH' && $update->{enabled};
                my $label = _required_string( $editor->{label} // $id,
                    "editor $id label" );
                my $fields = $editor->{fields};
                Selecto::Error->throw( 'invalid_domain',
                    "editor $id fields must be a non-empty array",
                ) unless ref($fields) eq 'ARRAY' && @$fields;
                my ( @normalized_fields, %seen );

                for my $index ( 0 .. $#$fields ) {
                    _validation(
                        sub {
                            my $entry = $fields->[$index];
                            $entry = { field => $entry }
                              if defined($entry) && !ref($entry);
                            _object( $entry, "editor $id field $index" );
                            _reject_unknown( $entry, \%EDITOR_FIELD,
                                "editor $id field $index" );
                            my $field = _required_string( $entry->{field},
                                "editor $id field" );
                            Selecto::Error->throw(
                                'invalid_domain',
                                "editor $id field path is invalid",
                                { editor => $id, field => $field },
                              )
                              unless $field =~
/\A[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*\z/;
                            Selecto::Error->throw(
                                'invalid_domain',
                                "editor $id field is duplicated",
                                { editor => $id, field => $field },
                            ) if $seen{$field}++;
                            my $resolved = $domain->resolve($field);
                            Selecto::Error->throw(
                                'invalid_domain',
                                "editor $id field is not public",
                                { editor => $id, field => $field },
                            ) unless $domain->field_is_public($field);
                            my %normalized = ( field => $field );

                            for my $key (qw(label placeholder help section)) {
                                $normalized{$key} =
                                  _required_string( $entry->{$key},
                                    "editor $id field $field $key",
                                  ) if exists $entry->{$key};
                            }
                            my $control =
                              exists( $entry->{control} )
                              ? lc _required_string( $entry->{control},
                                "editor $id field $field control" )
                              : '';
                            Selecto::Error->throw(
                                'invalid_domain',
"editor $id field $field control is not available",
                              )
                              if length($control)
                              && $control !~
/\A(?:text|textarea|number|date|datetime-local|checkbox|select)\z/;
                            $normalized{control} = $control if length $control;
                            for my $key (qw(required nullable readonly)) {
                                next unless exists $entry->{$key};
                                my $setting = $entry->{$key};
                                my $boolean = JSON::PP::is_bool($setting)
                                  || ( defined($setting)
                                    && !ref($setting)
                                    && "$setting" =~ /\A(?:0|1)\z/ );
                                Selecto::Error->throw(
                                    'invalid_domain',
"editor $id field $field $key must be a boolean",
                                ) unless $boolean;
                                $normalized{$key} = $setting ? 1 : 0;
                            }
                            Selecto::Error->throw(
                                'invalid_domain',
                                "editor $id field is not updatable",
                                { editor => $id, field => $field },
                              )
                              unless $normalized{readonly}
                              || !$resolved->{association}
                              && ref( $write_fields->{$field} ) eq 'HASH'
                              && $write_fields->{$field}{updatable};
                            Selecto::Error->throw(
                                'invalid_domain',
                                "editor $id readonly field cannot be required",
                                { editor => $id, field => $field },
                              )
                              if $normalized{readonly} && $normalized{required};
                            if ( exists $entry->{rows} ) {
                                my $rows = $entry->{rows};
                                Selecto::Error->throw(
                                    'invalid_domain',
"editor $id field $field rows must be from 2 to 20",
                                  )
                                  if ref($rows)
                                  || "$rows" !~ /\A\d+\z/
                                  || $rows < 2
                                  || $rows > 20;
                                $normalized{rows} = 0 + $rows;
                            }
                            if ( exists $entry->{options} ) {
                                my $options = $entry->{options};
                                Selecto::Error->throw(
                                    'invalid_domain',
"editor $id field $field options must be a non-empty array",
                                  )
                                  unless ref($options) eq 'ARRAY' && @$options;
                                my @options;
                                for my $option (@$options) {
                                    _object( $option,
                                        "editor $id field $field option" );
                                    _reject_unknown(
                                        $option,
                                        { value => 1, label => 1 },
                                        "editor $id field $field option"
                                    );
                                    Selecto::Error->throw(
                                        'invalid_domain',
"editor $id field $field option value must be scalar",
                                      )
                                      if !exists( $option->{value} )
                                      || ref( $option->{value} );
                                    push @options,
                                      {
                                        value => $option->{value},
                                        label => _required_string(
                                            $option->{label},
"editor $id field $field option label",
                                        ),
                                      };
                                }
                                $normalized{options} = \@options;
                                $normalized{control} //= 'select';
                            }
                            push @normalized_fields, \%normalized;
                        },
                        [ 'editors', $id, 'fields', $index ]
                    );
                }
                my $editor_actions = $editor->{actions} // [];
                Selecto::Error->throw( 'invalid_domain',
                    "editor $id actions must be an array",
                ) unless ref($editor_actions) eq 'ARRAY';
                my ( @normalized_actions, %seen_action );
                for my $raw_action (@$editor_actions) {
                    my $action =
                      _identifier( $raw_action, "editor $id action" );
                    next if $seen_action{$action}++;
                    Selecto::Error->throw(
                        'invalid_domain',
                        "editor $id action is not published",
                        { editor => $id, action => $action },
                    ) unless ref( $actions->{$action} ) eq 'HASH';
                    my $selection = $actions->{$action}{selection} // {};
                    Selecto::Error->throw(
                        'invalid_domain',
                        "editor $id action must accept a row target",
                        { editor => $id, action => $action },
                      )
                      if ref($selection) eq 'HASH'
                      && ( $selection->{mode} // 'rows' ) eq 'groups';
                    push @normalized_actions, $action;
                }
                my $editor_collections = $editor->{collections} // [];
                Selecto::Error->throw( 'invalid_domain',
                    "editor $id collections must be an array",
                ) unless ref($editor_collections) eq 'ARRAY';
                my ( @normalized_collections, %seen_collection );
                for my $index ( 0 .. $#$editor_collections ) {
                    _validation(
                        sub {
                            my $collection = $editor_collections->[$index];
                            _object( $collection,
                                "editor $id collection $index" );
                            _reject_unknown( $collection, \%EDITOR_COLLECTION,
                                "editor $id collection $index" );
                            my $collection_id =
                              _identifier( $collection->{id},
                                "editor $id collection",
                              );
                            Selecto::Error->throw(
                                'invalid_domain',
                                "editor $id collection is duplicated",
                                { editor => $id, collection => $collection_id },
                            ) if $seen_collection{$collection_id}++;
                            my $collection_fields = $collection->{fields};
                            Selecto::Error->throw(
                                'invalid_domain',
"editor $id collection $collection_id fields must be a non-empty array",
                              )
                              unless ref($collection_fields) eq 'ARRAY'
                              && @$collection_fields;
                            my ( @fields, $association_name );

                            for my $field_index ( 0 .. $#$collection_fields ) {
                                _validation(
                                    sub {
                                        my $field_spec =
                                          $collection_fields->[$field_index];
                                        $field_spec = { field => $field_spec }
                                          if defined($field_spec)
                                          && !ref($field_spec);
                                        _object( $field_spec,
"editor $id collection $collection_id field $field_index"
                                        );
                                        _reject_unknown(
                                            $field_spec,
                                            \%EDITOR_COLLECTION_FIELD,
"editor $id collection $collection_id field $field_index",
                                        );
                                        my $path = _required_string(
                                            $field_spec->{field},
"editor $id collection $collection_id field",
                                        );
                                        my $resolved = $domain->resolve($path);
                                        Selecto::Error->throw(
                                            'invalid_domain',
"editor $id collection field is not public",
                                            {
                                                editor     => $id,
                                                collection => $collection_id,
                                                field      => $path
                                            },
                                          )
                                          unless $domain->field_is_public(
                                            $path);
                                        my $associations =
                                          $resolved->{associations};
                                        Selecto::Error->throw(
                                            'invalid_domain',
"editor $id collection field must belong to a to-many association",
                                            {
                                                editor     => $id,
                                                collection => $collection_id,
                                                field      => $path
                                            },
                                          )
                                          unless ref($associations) eq 'ARRAY'
                                          && @$associations
                                          && $associations->[0]->cardinality eq
                                          'many';
                                        my ($root_association) = split /\./,
                                          $path, 2;
                                        $association_name //= $root_association;
                                        Selecto::Error->throw(
                                            'invalid_domain',
"editor $id collection fields must share one association",
                                            {
                                                editor     => $id,
                                                collection => $collection_id,
                                                field      => $path
                                            },
                                          )
                                          unless $association_name eq
                                          $root_association;
                                        push @fields,
                                          {
                                            field => $path,
                                            (
                                                exists( $field_spec->{label} )
                                                ? (
                                                    label => _required_string(
                                                        $field_spec->{label},
"editor $id collection $collection_id field label",
                                                    ),
                                                  )
                                                : ()
                                            ),
                                          };
                                    },
                                    [
                                        'editors',     $id,
                                        'collections', $index,
                                        'fields',      $field_index
                                    ]
                                );
                            }
                            my @orders;
                            for my $order ( @{ $collection->{order_by} // [] } )
                            {
                                if ( ref($order) eq 'HASH' ) {
                                    _reject_unknown(
                                        $order,
                                        { field => 1, direction => 1 },
"editor $id collection $collection_id order",
                                    );
                                    $order =
                                      [ $order->{field}, $order->{direction} ];
                                }
                                Selecto::Error->throw(
                                    'invalid_domain',
"editor $id collection $collection_id order_by entries must be arrays",
                                  )
                                  unless ref($order) eq 'ARRAY'
                                  && @$order >= 1
                                  && @$order <= 2;
                                my $field = _required_string(
                                    $order->[0],
"editor $id collection $collection_id order field",
                                );
                                $domain->resolve($field);
                                my ($root_association) = split /\./, $field, 2;
                                Selecto::Error->throw(
                                    'invalid_domain',
"editor $id collection order must use its association",
                                  )
                                  unless $root_association eq $association_name;
                                my $direction = lc( $order->[1] // 'asc' );
                                Selecto::Error->throw(
                                    'invalid_domain',
"editor $id collection order direction must be asc or desc",
                                  )
                                  unless $direction eq 'asc'
                                  || $direction eq 'desc';
                                push @orders,
                                  { field => $field, direction => $direction };
                            }
                            my $limit = $collection->{limit} // 50;
                            Selecto::Error->throw(
                                'invalid_domain',
"editor $id collection $collection_id limit must be from 1 to 100",
                              )
                              if ref($limit)
                              || "$limit" !~ /\A\d+\z/
                              || $limit < 1
                              || $limit > 100;
                            push @normalized_collections,
                              {
                                id    => $collection_id,
                                label => _required_string(
                                    $collection->{label} // $collection_id,
"editor $id collection $collection_id label",
                                ),
                                fields   => \@fields,
                                order_by => \@orders,
                                limit    => 0 + $limit,
                                (
                                    exists( $collection->{empty_label} )
                                    ? (
                                        empty_label => _required_string(
                                            $collection->{empty_label},
"editor $id collection $collection_id empty_label",
                                        ),
                                      )
                                    : ()
                                ),
                              };
                        },
                        [ 'editors', $id, 'collections', $index ]
                    );
                }
                $editors{$id} = {
                    label       => $label,
                    fields      => \@normalized_fields,
                    actions     => \@normalized_actions,
                    collections => \@normalized_collections,
                    (
                        exists( $editor->{description} )
                        ? (
                            description => _required_string(
                                $editor->{description},
                                "editor $id description"
                            ),
                          )
                        : ()
                    ),
                    (
                        exists( $editor->{submit_label} )
                        ? (
                            submit_label => _required_string(
                                $editor->{submit_label},
                                "editor $id submit_label"
                            ),
                          )
                        : ()
                    ),
                };
            },
            [ 'editors', $raw_id ]
        );
    }
    return \%editors;
}

sub _constant_predicates {
    my ( $value, $label ) = @_;
    _object( $value, $label );
    my %predicates;
    for my $field ( keys %$value ) {
        my $name    = _identifier( $field, "$label field" );
        my $literal = $value->{$field};
        Selecto::Error->throw( 'invalid_domain',
            "$label values must be scalar literals" )
          if ref($literal)
          && !JSON::PP::is_bool($literal)
          && !( ref($literal) eq 'ARRAY'
            && @$literal == 2
            && !ref( $literal->[0] )
            && $literal->[0] eq 'ne'
            && ref( $literal->[1] ) eq 'ARRAY'
            && @{ $literal->[1] } == 2
            && $literal->[1][0] eq 'field'
            && defined( $literal->[1][1] )
            && !ref( $literal->[1][1] )
            && $literal->[1][1] =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/ );
        $predicates{$name} = $literal;
    }
    return \%predicates;
}

sub _reject_unknown {
    my ( $value, $allowed, $location, $diagnostic_path ) = @_;
    my @unknown = sort grep { !$allowed->{$_} } keys %$value;
    $diagnostic_path //=
        $location eq 'domain'           ? []
      : $location eq 'source'           ? ['source']
      : $location =~ /\Aschema (\w+)\z/ ? [ 'schemas', $1 ]
      :                                   undef;
    if ( @unknown && _collector() ) {
        my $path = $diagnostic_path // _collector()->path // [];
        push @{ _collector()->errors },
          map { { code => 'unknown_domain_key', path => [ @$path, $_ ] } }
          @unknown;
        return;
    }
    Selecto::Error->throw(
        'unknown_domain_key',
        "unknown keys in $location"
          . (
            ( grep { $_ eq 'hidden_fields' } @unknown ) ? $HIDDEN_FIELDS : ''
          ),
        { keys => \@unknown, ( $diagnostic_path ? ( path => [ @$diagnostic_path, $unknown[0] ] ) : () ) }
    ) if @unknown;
}

# hidden_fields was never a key of a domain. Ignored, it would withhold nothing
# while its author believes it does, so it is refused also where other unknown
# keys are let through.
sub _hidden_fields {
    my ($value) = @_;
    return exists $value->{hidden_fields}
      ? { hidden_fields => $value->{hidden_fields} }
      : {};
}

sub _object {
    my ( $value, $label ) = @_;
    Selecto::Error->throw( 'invalid_domain', "$label must be an object" )
      unless ref($value) eq 'HASH';
}

sub _required_key {
    my ( $value, $key, $location ) = @_;
    Selecto::Error->throw( 'invalid_domain',
        "missing required $location key: $key" )
      unless exists $value->{$key};
}

# A number decoded from JSON (numeric, never used as a string), which is not
# text even though Perl would print it.
sub _json_number {
    my ($value) = @_;
    require B;
    my $flags = B::svref_2object( \$value )->FLAGS;
    return ( $flags & ( B::SVp_IOK() | B::SVp_NOK() ) )
      && !( $flags & B::SVp_POK() ) ? 1 : 0;
}

# Plain text for people: 1-1000 characters, line breaks allowed, no other
# control characters.
sub _description {
    my ( $value, $label ) = @_;
    Selecto::Error->throw( 'invalid_domain',
        "$label must be a non-empty string" )
      if !defined($value)
      || ref($value)
      || _json_number($value)
      || "$value" !~ /\S/;
    Selecto::Error->throw( 'invalid_domain',
        "$label must be at most 1000 characters" )
      if length("$value") > 1000;
    Selecto::Error->throw( 'invalid_domain',
        "$label cannot contain control characters" )
      if "$value" =~ /[\x00-\x09\x0b-\x1f\x7f]/;
    return "$value";
}

# A synonym's match key: ASCII letters lower-cased, nothing else changed (no
# Unicode case folding or normalization), so every runtime computes it alike.
sub _synonym_key {
    my ($text) = @_;
    return "$text" =~ tr/A-Z/a-z/r;
}

# Other words for a field, association or domain: 1-20 one-line strings of
# 1-100 characters, no space at either end or two in a row, distinct by match
# key. Returns a copy.
sub _synonym_list {
    my ( $value, $label ) = @_;
    Selecto::Error->throw( 'invalid_domain',
        "$label must be a list of 1 to 20 strings" )
      unless ref($value) eq 'ARRAY' && @$value >= 1 && @$value <= 20;
    my %seen;
    for my $synonym (@$value) {
        Selecto::Error->throw( 'invalid_domain',
            "$label must contain non-empty strings" )
          if !defined($synonym)
          || ref($synonym)
          || _json_number($synonym)
          || !length("$synonym");
        Selecto::Error->throw( 'invalid_domain',
            "$label entries must be at most 100 characters" )
          if length("$synonym") > 100;
        Selecto::Error->throw( 'invalid_domain',
            "$label entries cannot contain control characters" )
          if "$synonym" =~ /[\x00-\x1f\x7f]/;
        Selecto::Error->throw( 'invalid_domain',
            "$label entries cannot begin or end with a space or repeat one" )
          if "$synonym" =~ /\A | \z|  /;
        Selecto::Error->throw( 'invalid_domain', "$label repeats '$synonym'" )
          if $seen{ _synonym_key($synonym) }++;
    }
    return [ map { "$_" } @$value ];
}

# Every synonym names one thing: no two declarations in the domain's columns
# and root associations share a match key, and none is a root field, a root
# association or a one-hop path. Internal and redacted columns count, so
# redaction never changes validity. The domain's own list is a separate
# namespace and must not repeat its name.
sub _validate_synonyms {
    my ( $raw, $domain ) = @_;
    if ( exists $raw->{synonyms} ) {
        my $list = _synonym_list( $raw->{synonyms}, 'domain synonyms' );
        my $name = _synonym_key( $raw->{name} );
        Selecto::Error->throw( 'invalid_domain',
            'domain synonyms cannot repeat the domain name' )
          if grep { _synonym_key($_) eq $name } @$list;
    }
    my %owner;
    my $claim = sub {
        my ( $value, $where ) = @_;
        for my $synonym ( @{ _synonym_list( $value, "$where synonyms" ) } ) {
            my $key = _synonym_key($synonym);
            Selecto::Error->throw( 'invalid_domain',
                "$where synonym '$synonym' already names $owner{$key}" )
              if exists $owner{$key};
            $owner{$key} = $where;
        }
    };
    my $schemas   = ref( $raw->{schemas} ) eq 'HASH' ? $raw->{schemas} : {};
    my @relations = (
        [ 'source', $raw->{source} ],
        map { [ "schema $_", $schemas->{$_} ] } sort keys %$schemas
    );
    for my $entry (@relations) {
        my ( $label, $relation ) = @$entry;
        next unless ref($relation) eq 'HASH';
        my $root    = $label eq 'source';
        my $columns = $relation->{columns};
        if ( ref($columns) eq 'HASH' ) {
            for my $field ( sort keys %$columns ) {
                my $column = $columns->{$field};
                $claim->(
                    $column->{synonyms},
                    $root ? "column $field" : "$label column $field"
                ) if ref($column) eq 'HASH' && exists $column->{synonyms};
            }
        }
        my $associations = $relation->{associations};
        next unless ref($associations) eq 'HASH';
        for my $name ( sort keys %$associations ) {
            my $association = $associations->{$name};
            next
              unless ref($association) eq 'HASH'
              && exists $association->{synonyms};
            Selecto::Error->throw( 'invalid_domain',
"$label association $name: synonyms are available only on root associations"
            ) unless $root;
            $claim->( $association->{synonyms}, "association $name" );
        }
    }
    return unless %owner;
    my $associations = $domain->associations;
    for my $name (
        keys %{ $domain->fields },
        map {
            my $association = $_;
            (
                $association,
                map { "$association.$_" }
                  keys %{ $associations->{$association}->fields }
            )
        } keys %$associations
      )
    {
        my $key = _synonym_key($name);
        Selecto::Error->throw( 'invalid_domain',
            "$owner{$key} synonym is the name of $name" )
          if exists $owner{$key};
    }
    return;
}

sub _required_string {
    my ( $value, $label ) = @_;
    Selecto::Error->throw( 'invalid_domain',
        "$label must be a non-empty string" )
      if !defined($value) || ref($value) || "$value" eq '';
    return "$value";
}

sub _nonblank_string {
    my ( $value, $label ) = @_;
    my $text = _required_string( $value, $label );
    Selecto::Error->throw( 'invalid_domain',
        "$label must be a non-empty string" )
      if $text !~ /\S/;
    return $text;
}

sub _identifier {
    my ( $value, $label ) = @_;
    my $string = _required_string( $value, $label );
    Selecto::Error->throw( 'invalid_identifier', "invalid $label" )
      unless $string =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
    return $string;
}

sub name  { return $_[0]->{name}; }
sub table { return $_[0]->{table}; }

sub fts5_index {
    my $index = $_[0]->{fts5_index};
    return undef unless defined $index;
    return _normalize_fts5_index($index);
}

sub _normalize_fts5_index {
    my ($value) = @_;
    return undef unless defined $value;
    require Selecto::ConfiguredDomain;
    Selecto::ConfiguredDomain->admit_library($value);
    _object( $value, 'source fts5_index' );
    _reject_unknown( $value, { table => 1, key => 1 }, 'source fts5_index' );
    return { map { $_ => _identifier( $value->{$_}, "source fts5_index $_" ) }
          qw(table key) };
}
sub fields         { return { %{ $_[0]->{fields} } }; }
sub associations   { return { %{ $_[0]->{associations} } }; }
sub fingerprint    { return $_[0]->{fingerprint}; }
sub schema_version { return $_[0]->{schema_version} // 1; }

# A version 1 domain reports its deprecation with the version 2 document to store.
sub schema_diagnostics {
    my ($self) = @_;
    return []
      if $self->schema_version == 2 || ref( $self->{contract} ) ne q{HASH};
    require Selecto::Domain::SchemaV2;
    my $migrated = Selecto::Domain::SchemaV2->migrate( $self->{contract} );
    return [
        {
            code => q{domain_schema_deprecated},
            (
                $migrated->{document}
                ? ( document => $migrated->{document} )
                : ()
            )
        }
    ];
}

sub primary_key {
    my $key = $_[0]->{primary_key};
    return ref($key) eq 'ARRAY' ? [@$key] : $key;
}

sub primary_keys {
    my $key = $_[0]->{primary_key};
    return ref($key) eq 'ARRAY' ? [@$key] : [$key];
}
sub required_predicate { return $_[0]->{required_predicate}; }

# The tenant family of a two-column domain ({tenant, site}; see
# _tenant_family), or undef, and the root columns its hops pair with by name.
sub tenant_family {
    return $_[0]->{_tenant_family} ? { %{ $_[0]->{_tenant_family} } } : undef;
}

sub tenant_anchors {
    my ($self) = @_;
    my $family = $self->{_tenant_family};
    return [ $family->{tenant}, $family->{site} ] if $family && $family->{root};
    return [
        defined( $self->{tenant_field} ) ? ("$self->{tenant_field}") : () ];
}
sub tenant_field    { return $_[0]->{tenant_field}; }
sub tenant_required { return $_[0]->{tenant_required} // 0; }

sub contract {
    return defined( $_[0]->{contract} )
      ? _clone_with_rules( $_[0]->{contract} )
      : undef;
}

# The loaded contract itself, read-only and uncopied. Edits throw
# immutable_domain; use contract for an editable detached copy.
sub contract_view {
    return Selecto::Domain::Loaded->view( $_[0]->{contract} );
}
sub _contract_view { return $_[0]->contract_view; }

# The domain_fingerprint its contract publishes (Selecto::API's identity), or undef.
sub published_fingerprint {
    my $contract = $_[0]->{contract};
    return ref($contract) eq 'HASH' ? $contract->{domain_fingerprint} : undef;
}

# Whether the domain's source is read-only: its readonly is the JSON boolean
# true. Called as a function on a raw readonly value, or as a method on a
# domain. Domain admission refuses any other readonly value, so a string or
# a number never reaches a loaded domain; here it does not count either.
sub readonly_flag {
    my ($value) = @_;
    return ref($value) eq 'JSON::PP::Boolean' && $$value ? 1 : 0;
}

sub source_readonly {
    my $contract = $_[0]->{contract};
    return 0
      unless ref($contract) eq 'HASH' && ref( $contract->{source} ) eq 'HASH';
    return readonly_flag( $contract->{source}{readonly} );
}

sub retarget_config {
    my ($self) = @_;
    my $contract = $self->{contract};
    return
      ref($contract) eq 'HASH' && defined( $contract->{retarget} )
      ? dclone( $contract->{retarget} )
      : undef;
}
sub rules { return $_[0]->{rules}; }

sub write_tenant_scope {
    my $scope = $_[0]->{write_tenant_scope};
    return $scope ? dclone($scope) : undef;
}

# The fields of writes.scope.may_leave, none where the domain declares none.
sub write_may_leave { return [ @{ $_[0]->{write_may_leave} // [] } ]; }

# True where writes.scope.shared says that all tenants share the table.
sub write_shared { return $_[0]->{write_shared} // 0; }

# The loaded write tenant scope itself, uncopied, for library code that only
# reads it; write_tenant_scope gives callers their own copy.
sub _write_tenant_scope_view { return $_[0]->{write_tenant_scope}; }

# The tenant scope that writes are held to: that of writes.scope, or of its other
# spelling writes.scopes, which only limits writes.
sub _write_limit_scope {
    my ($self) = @_;
    return $self->{write_tenant_scope}
      // ( $self->{write_limit_scope} // {} )->{scope};
}

# Refuses a write where writes.scopes cannot be read, or stands beside writes.scope.
sub _check_write_scopes {
    my ($self) = @_;
    Selecto::Write::Limits->refuse_two_scopes( $self->_writes_view );
    my $fault = ( $self->{write_limit_scope} // {} )->{fault};
    die $fault if $fault;    ## no critic (RequireCarping)
    return;
}

# Each section is deep-copied straight from the contract, rather than from a
# deep copy of the whole contract; the caller receives the same fresh copy.
sub writes {
    my $contract = $_[0]->{contract} // {};
    return Selecto::Domain::Loaded->exported(
        Selecto::DataRules::_copy_plain(
            $contract->{writes} // {}, Selecto::Limits->new,
            'invalid_write_contract',  'writes contract'
        )
    );
}

# Sealed private reader; writes() remains the detached editable public export.
sub _writes_view {
    my $memo = $DERIVED{ $_[0] };
    return Selecto::Domain::Loaded->view( $memo->{writes_view} )
      if $memo && exists $memo->{writes_view};
    my $contract = $_[0]->{contract}   // {};
    my $writes   = $contract->{writes} // {};
    $DERIVED{ $_[0] }{writes_view} = $writes
      if Selecto::Domain::Loaded::is_sealed( $_[0] );
    return Selecto::Domain::Loaded->view($writes);
}

sub _actions_view {
    my $contract = $_[0]->{contract} // {};
    return Selecto::Domain::Loaded->view( $contract->{actions} // {} );
}
sub _ownership_counters { return Selecto::Domain::Loaded::counters(); }

# Derive a metadata overlay without copying unchanged sealed sections. For
# internal render-only changes the fingerprint intentionally remains a label.
sub _derive_metadata {
    my ( $self, %changes ) = @_;
    my $copy = bless { %$self, %changes }, ref($self);
    return _loaded( $copy->_refresh_fingerprint );
}

sub _with_metadata {
    my ( $self, %changes ) = @_;
    return _loaded( bless { %$self, %changes }, ref($self) );
}

sub actions {
    my $contract = $_[0]->{contract} // {};
    return Selecto::Domain::Loaded->exported(
        Selecto::DataRules::_copy_plain(
            $contract->{actions} // {}, Selecto::Limits->new,
            'invalid_action_contract',  'actions contract'
        )
    );
}

sub imports {
    my $contract = $_[0]->{contract} // {};
    return dclone( $contract->{imports} // {} );
}
sub editors        { return dclone( $_[0]->{editors}        // {} ); }
sub detail_actions { return dclone( $_[0]->{detail_actions} // {} ); }

sub capabilities {
    my $contract = $_[0]->{contract} // {};
    return dclone( $contract->{capabilities} // {} );
}

sub validate_capability_policy {
    my ( $class, $contract ) = @_;
    require Selecto::Domain::CapabilityPolicy;
    return Selecto::Domain::CapabilityPolicy->validate($contract);
}
sub components { return dclone( $_[0]->{components} // {} ); }

sub query_library {
    require Selecto::ConfiguredDomain;
    my $library = $_[0]->{query_library} // {};
    Selecto::ConfiguredDomain->admit_library($library);
    return dclone($library);
}

sub query_contract {
    my ($self) = @_;
    require Selecto::Domain::Identity;
    return Selecto::Domain::Identity->normalize($self)->{normalized}{query};
}

sub project_query_contract {

    # Additive raw portable metadata API. Keep query_contract's independently
    # published raw identity projection and native parser semantics unchanged.
    my ( $class, $contract ) = @_;
    require Selecto::Domain::QueryContract;
    return Selecto::Domain::QueryContract->project($contract);
}

sub validate_write_contract {
    my ( $class, $contract ) = @_;
    require Selecto::Domain::WriteContract;
    return Selecto::Domain::WriteContract->validate($contract);
}

sub compile_write_contract {
    my ( $class, $contract ) = @_;
    require Selecto::Domain::WriteContract;
    return Selecto::Domain::WriteContract->compile($contract);
}

sub validate_query_contract {
    my ( $class, $contract ) = @_;
    require Selecto::Domain::QueryContract;
    return Selecto::Domain::QueryContract->validate($contract);
}

sub validate_schema {
    my ( $class, $contract ) = @_;
    require Selecto::Domain::Schema;
    return Selecto::Domain::Schema->validate($contract);
}

sub project {
    my ( $class, $contract, $projection ) = @_;
    require Selecto::Domain::Projection;
    return Selecto::Domain::Projection->project( $contract, $projection );
}

sub validate_source_relationships {
    my ( $class, $contract ) = @_;
    require Selecto::Domain::SourceRelationships;
    return Selecto::Domain::SourceRelationships->validate($contract);
}

sub project_source_relationships {
    my ( $class, $contract ) = @_;
    require Selecto::Domain::SourceRelationships;
    return Selecto::Domain::SourceRelationships->project($contract);
}

sub validate_choice_sources {
    my ( $class, $contract ) = @_;
    require Selecto::Domain::ChoiceSources;
    return Selecto::Domain::ChoiceSources->validate($contract);
}

sub project_query_members {
    my ( $class, $contract ) = @_;
    require Selecto::Domain::QueryMembers;
    return Selecto::Domain::QueryMembers->project($contract);
}

sub validate_query_members {
    my ( $class, $contract ) = @_;
    require Selecto::Domain::QueryMembers;
    return Selecto::Domain::QueryMembers->validate($contract);
}

sub validate_query_library {
    my ( $self, $limits ) = @_;
    require Selecto::QueryLibrary;
    my $report = Selecto::QueryLibrary->validate( $self, $limits );
    Selecto::Error->throw( 'invalid_query_library',
        'query-library declaration failed validation', $report )
      unless $report->{valid};
    return $report;
}
sub co_domains          { return dclone( $_[0]->{co_domains}          // {} ); }
sub domain_dependencies { return dclone( $_[0]->{domain_dependencies} // [] ); }

sub normalize_identity {
    my ( $invocant, @args ) = @_;
    require Selecto::Domain::Identity;
    return Selecto::Domain::Identity->normalize(
        ref($invocant) ? $invocant : $args[0] );
}

sub validate_identity {
    my ( $invocant, @args ) = @_;
    require Selecto::Domain::Identity;
    return Selecto::Domain::Identity->validate(
        ref($invocant) ? $invocant : $args[0] );
}

sub compose_identity {
    my ( $invocant, @args ) = @_;
    require Selecto::Domain::Identity;
    my $base = ref($invocant) ? $invocant : shift @args;
    return Selecto::Domain::Identity->compose( $base, $args[0] );
}

sub query_identity {
    my ( $invocant, @args ) = @_;
    require Selecto::Domain::Identity;
    return Selecto::Domain::Identity->query_identity(
        ref($invocant) ? $invocant : $args[0] );
}
sub operations  { return dclone( $_[0]->{operations}  // {} ); }
sub experiences { return dclone( $_[0]->{experiences} // {} ); }

package Selecto::Domain::Association;

use 5.034;
use strict;
use warnings;

sub new {
    my ( $class, %args ) = @_;
    my $value = $args{value};
    $value = {%$value} if ref($value) eq 'HASH';
    Selecto::Error->throw( 'invalid_domain',
        "association $args{name} must be an object" )
      unless ref($value) eq 'HASH';
    for my $key (qw(table fields owner_key related_key)) {
        Selecto::Domain::_required_key( $value, $key,
            "association $args{name}" );
    }
    my $join_mode = lc(
        Selecto::Domain::_required_string(
            $value->{join_mode} // $value->{join_type} // 'left',
            'join type'
        )
    );
    Selecto::Error->throw( 'invalid_domain',
        "unsupported join type $join_mode" )
      unless $join_mode =~ /\A(?:left|inner|right|full|star_dimension)\z/;
    my $join_type =
      $join_mode eq 'star_dimension'
      ? 'left'
      : lc(
        Selecto::Domain::_required_string(
            $value->{join_type} // $join_mode,
            'join type'
        )
      );
    Selecto::Error->throw( 'invalid_domain',
        "unsupported join type $join_type" )
      unless $join_type =~ /\A(?:left|inner|right|full)\z/;

    # RIGHT and FULL joins keep the target's unmatched rows. They join a
    # direct table or values association only: a bridge's nested join and a
    # lateral lookup cannot preserve the target side.
    Selecto::Error->throw(
        'invalid_domain',
        "$join_type joins require a direct association",
        { association => $args{name}, join_type => $join_type }
      )
      if ( $join_type eq 'right' || $join_type eq 'full' )
      && ( exists( $value->{through} ) || exists( $value->{join_strategy} ) );
    my $alias;
    if ( exists $value->{alias} ) {
        $alias = Selecto::Domain::_identifier( $value->{alias}, 'join alias' );
        Selecto::Error->throw(
            'invalid_domain',
            'join alias uses the reserved __selecto prefix',
            { association => $args{name} }
        ) if $alias =~ /\A__selecto/i;
    }
    my $fields = Selecto::Domain::_normalize_fields( $value->{fields},
        'association fields' );
    my %associations;
    my $nested = $value->{associations} // {};
    Selecto::Domain::_object( $nested, "association $args{name} associations" );
    for my $name ( keys %$nested ) {
        my $association_name =
          Selecto::Domain::_identifier( $name, 'association' );
        $associations{$association_name} = __PACKAGE__->new(
            name         => $association_name,
            owner_fields => $fields,
            value        => $nested->{$name},
        );
    }
    my $where =
      exists( $value->{where} )
      ? Selecto::Domain::_constant_predicates( $value->{where},
        "association $args{name} where" )
      : {};
    for my $field ( keys %$where ) {
        Selecto::Error->throw(
            'invalid_domain',
            'association where field is not queryable',
            { association => $args{name}, field => $field },
        ) unless exists $fields->{$field};
        if ( ref( $where->{$field} ) eq 'ARRAY' ) {
            Selecto::Error->throw( 'invalid_domain',
                'association inequality field is not queryable' )
              unless exists $fields->{ $where->{$field}[1][1] };
        }
    }
    my $conditions =
      exists( $value->{conditions} )
      ? Selecto::Domain::_join_conditions(
        $value->{conditions}, $args{name}, $args{owner_fields}, $fields,
        through => exists( $value->{through} ),
        values  => defined( $value->{values} )
      )
      : undef;
    my $cardinality = lc(
        Selecto::Domain::_required_string(
            $value->{cardinality} // 'one',
            'association cardinality'
        )
    );
    Selecto::Error->throw( 'invalid_domain',
        "unsupported association cardinality $cardinality" )
      unless $cardinality eq 'one' || $cardinality eq 'many';
    my $join_strategy;
    if ( exists $value->{join_strategy} ) {
        $join_strategy = lc(
            Selecto::Domain::_required_string(
                $value->{join_strategy},
                'association join strategy'
            )
        );
        Selecto::Error->throw( 'invalid_domain',
            'unsupported association join strategy' )
          unless $join_strategy eq 'lateral_lookup';
        Selecto::Error->throw( 'invalid_domain',
            'lateral lookup requires a direct table association' )
          if exists( $value->{through} ) || defined( $value->{values} );
    }
    if ( exists $value->{ownership} ) {

        # The parent is known where the association is built into a domain.
        my $why =
          Selecto::Domain::_association_ownership( $value,
            $value->{owner_key} );
        Selecto::Error->throw( 'invalid_domain', $why,
            { association => $args{name} } )
          if defined $why;
    }

    # Whether the association owns rows is known where it is built into a domain.
    Selecto::Error->throw(
        'invalid_domain',
        'key_compare of an association must be "same"',
        { association => $args{name} }
      )
      if exists( $value->{key_compare} )
      && ( ref( $value->{key_compare} ) || ( $value->{key_compare} // '' ) ne 'same' );
    my $target_primary_key;
    if ( defined $value->{target_primary_key} ) {
        my $key  = $value->{target_primary_key};
        my @keys = map {
            Selecto::Domain::_identifier( $_, 'association target primary key' )
        } ref($key) eq 'ARRAY' ? @$key : $key;
        my %seen;
        Selecto::Error->throw( 'invalid_domain',
            'association target primary key must contain distinct fields' )
          if !@keys || grep { $seen{$_}++ } @keys;
        Selecto::Error->throw( 'invalid_domain',
            'association target primary key is not queryable' )
          if grep { !exists $fields->{$_} } @keys;
        $target_primary_key = ref($key) eq 'ARRAY' ? \@keys : $keys[0];
    }
    my $display_field;
    my $dimension_key;
    my $display_name;
    my $display_fallback;
    if ( $join_mode eq 'star_dimension' ) {
        $display_field = Selecto::Domain::_identifier(
            $value->{display_field} // 'name',
            'star dimension display field'
        );
        Selecto::Error->throw(
            'invalid_domain',
            'star dimension display field is not queryable',
            {
                association   => $args{name},
                display_field => $display_field,
            }
        ) unless exists $fields->{$display_field};
        $dimension_key =
          Selecto::Domain::_identifier( $value->{dimension_key}
              // $value->{owner_key},
            'star dimension key' );
        $display_name =
          Selecto::Domain::_required_string( $value->{display_name}
              // $args{name},
            'star dimension name' );
        if ( defined $value->{display_fallback} ) {
            $display_fallback = lc(
                Selecto::Domain::_required_string(
                    $value->{display_fallback},
                    'star dimension display fallback'
                )
            );
            Selecto::Error->throw( 'invalid_domain',
                'star dimension display fallback must be dimension_key',
            ) unless $display_fallback eq 'dimension_key';
        }
    }
    my ( $source_scope_key, $target_scope_key );
    my $direct_scope_count =
      grep { exists $value->{$_} } qw(source_scope_key target_scope_key);
    Selecto::Error->throw( 'invalid_domain',
        'association scope requires source and target keys',
    ) if $direct_scope_count && $direct_scope_count != 2;
    if ($direct_scope_count) {
        $source_scope_key =
          Selecto::Domain::_identifier( $value->{source_scope_key},
            'association source scope key' );
        $target_scope_key =
          Selecto::Domain::_identifier( $value->{target_scope_key},
            'association target scope key' );
    }
    my $through;
    if ( exists $value->{through} ) {
        $through = $value->{through};
        Selecto::Error->throw( 'invalid_domain',
            'association through must be an object' )
          unless ref($through) eq 'HASH';

        # The check of a document names such a key itself.
        Selecto::Domain::_reject_unknown( $through, \%THROUGH,
            "association $args{name} through" )
          unless Selecto::Domain::_collector();
        for my $key (qw(table owner_key related_key)) {
            Selecto::Domain::_required_key( $through, $key,
                "association $args{name} through" );
        }
        $through = {
            table => Selecto::Domain::_identifier(
                $through->{table}, 'through table'
            ),
            owner_key => Selecto::Domain::_identifier(
                $through->{owner_key}, 'through owner key'
            ),
            related_key => Selecto::Domain::_identifier(
                $through->{related_key},
                'through related key'
            ),
            (
                exists( $through->{where} )
                ? (
                    where => Selecto::Domain::_constant_predicates(
                        $through->{where},
                        "association $args{name} through where"
                    ),
                  )
                : ()
            ),
        };
        if ( exists $value->{through}{target_key_cast} ) {
            my $cast = Selecto::Domain::_required_string(
                $value->{through}{target_key_cast},
                'through target key cast' );
            Selecto::Error->throw( 'invalid_domain',
                'through target key cast must be string' )
              unless $cast eq 'string';
            $through->{target_key_cast} = $cast;
        }
        my @scope_keys =
          qw(source_scope_key through_scope_key target_scope_key);
        my $scope_count = grep { exists $value->{through}{$_} } @scope_keys;
        Selecto::Error->throw(
            'invalid_domain',
'through association scope requires source, through, and target keys',
        ) if $scope_count && $scope_count != @scope_keys;
        if ($scope_count) {
            $through->{$_} =
              Selecto::Domain::_identifier( $value->{through}{$_},
                "through $_" )
              for @scope_keys;
        }
        Selecto::Error->throw( 'invalid_domain',
            'through associations declare scope inside the through contract',
        ) if $direct_scope_count;
    }
    return bless {
        name  => Selecto::Domain::_identifier( $args{name}, 'association' ),
        table =>
          Selecto::Domain::_identifier( $value->{table}, 'association table' ),
        fields => $fields,
        (
            defined( $value->{values} )
            ? (
                values => [
                    map {
                        { %$_ }
                    } @{ $value->{values} }
                ],
                value_fields => [ @{ $value->{value_fields} } ],
              )
            : ()
        ),
        associations => \%associations,
        (
            defined( $value->{queryable} )
            ? ( queryable => "$value->{queryable}" )
            : ()
        ),
        owner_key =>
          Selecto::Domain::_identifier( $value->{owner_key}, 'owner key' ),
        related_key =>
          Selecto::Domain::_identifier( $value->{related_key}, 'related key' ),
        cardinality        => $cardinality,
        target_primary_key => $target_primary_key,
        join_type          => $join_type,
        join_mode          => $join_mode,
        ( defined($alias)         ? ( alias         => $alias )         : () ),
        ( defined($join_strategy) ? ( join_strategy => $join_strategy ) : () ),
        ( exists( $value->{ownership} ) ? ( ownership => 'composition' ) : () ),
        ( exists( $value->{key_compare} ) ? ( key_compare => 'same' ) : () ),
        ( defined($conditions)    ? ( conditions    => $conditions )    : () ),
        (
            map {
                defined( $value->{$_} )
                  ? (
                    $_ => Selecto::Domain::_identifier(
                        $value->{$_}, $_ =~ tr/_/ /r
                    )
                  )
                  : ()
            } qw(source_tenant_field target_tenant_field)
        ),
        (
            defined($source_scope_key)
            ? (
                source_scope_key => $source_scope_key,
                target_scope_key => $target_scope_key,
              )
            : ()
        ),
        ( defined($through) ? ( through => $through ) : () ),
        ( keys(%$where)     ? ( where   => $where )   : () ),
        _naive_utc => { map { ( $_ => 1 ) } @{ $value->{naive_utc} // [] } },
        (
            $join_mode eq 'star_dimension'
            ? (
                display_field => $display_field,
                dimension_key => $dimension_key,
                display_name  => $display_name,
                (
                    defined($display_fallback)
                    ? ( display_fallback => $display_fallback )
                    : ()
                ),
              )
            : ()
        ),
    }, $class;
}

sub fingerprint_value {
    my ($self) = @_;
    return {
        table  => $self->{table},
        fields => { %{ $self->{fields} } },
        (
            defined( $self->{values} )
            ? (
                values => [
                    map {
                        { %$_ }
                    } @{ $self->{values} }
                ],
                value_fields => [ @{ $self->{value_fields} } ],
              )
            : ()
        ),
        (
            defined( $self->{queryable} )
            ? ( queryable => $self->{queryable} )
            : ()
        ),
        (
            keys( %{ $self->{associations} // {} } )
            ? (
                associations => {
                    map { $_ => $self->{associations}{$_}->fingerprint_value }
                    sort keys %{ $self->{associations} }
                },
              )
            : ()
        ),
        owner_key   => $self->{owner_key},
        related_key => $self->{related_key},
        join_type   => $self->{join_type},
        ( defined( $self->{alias} ) ? ( alias => $self->{alias} ) : () ),
        (
            defined( $self->{join_strategy} )
            ? ( join_strategy => $self->{join_strategy}, )
            : ()
        ),
        ( $self->{cardinality} eq 'many' ? ( cardinality => 'many' ) : () ),
        (
            defined( $self->{ownership} )
            ? ( ownership => $self->{ownership} )
            : ()
        ),
        (
            defined( $self->{key_compare} )
            ? ( key_compare => $self->{key_compare} )
            : ()
        ),
        (
            defined( $self->{target_primary_key} )
              && $self->{cardinality} eq 'many'
            ? ( target_primary_key => $self->target_primary_key )
            : ()
        ),
        ( defined( $self->{through} ) ? ( through => $self->through ) : () ),
        ( defined( $self->{where} )   ? ( where   => $self->where )   : () ),
        (
            defined( $self->{conditions} )
            ? ( conditions => $self->conditions )
            : ()
        ),
        (
            map { defined( $self->{$_} ) ? ( $_ => $self->{$_} ) : () }
              qw(source_tenant_field target_tenant_field)
        ),
        (
            defined( $self->{source_scope_key} )
            ? (
                source_scope_key => $self->{source_scope_key},
                target_scope_key => $self->{target_scope_key},
              )
            : ()
        ),
        (
            $self->{join_mode} eq 'star_dimension'
            ? (
                join_mode     => $self->{join_mode},
                display_field => $self->{display_field},
                dimension_key => $self->{dimension_key},
                display_name  => $self->{display_name},
                (
                    defined( $self->{display_fallback} )
                    ? ( display_fallback => $self->{display_fallback} )
                    : ()
                ),
              )
            : ()
        ),
    };
}

sub name   { return $_[0]->{name}; }
sub table  { return $_[0]->{table}; }
sub fields { return { %{ $_[0]->{fields} } }; }

sub values {
    return
      defined( $_[0]->{values} )
      ? Selecto::Domain::Loaded::snapshot( $_[0]->{values} )
      : undef;
}

sub value_fields {
    return
      defined( $_[0]->{value_fields} ) ? [ @{ $_[0]->{value_fields} } ] : undef;
}
sub associations       { return { %{ $_[0]->{associations} // {} } }; }
sub queryable          { return $_[0]->{queryable}; }
sub owner_key          { return $_[0]->{owner_key}; }
sub related_key        { return $_[0]->{related_key}; }
sub join_type          { return $_[0]->{join_type}; }
sub alias              { return $_[0]->{alias}; }
sub join_strategy      { return $_[0]->{join_strategy}; }
sub cardinality        { return $_[0]->{cardinality}; }
sub ownership          { return $_[0]->{ownership}; }
sub key_compare        { return $_[0]->{key_compare}; }

# The key as the domain gives it: a field, or a list of the fields of a
# compound key.
sub target_primary_key {
    my $key = $_[0]->{target_primary_key};
    return ref($key) eq 'ARRAY' ? [@$key] : $key;
}

sub _target_primary_keys {
    my $key = $_[0]->{target_primary_key};
    return ref($key) eq 'ARRAY' ? @$key : $key // ();
}
sub join_mode          { return $_[0]->{join_mode}; }
sub display_field      { return $_[0]->{display_field}; }
sub dimension_key      { return $_[0]->{dimension_key}; }
sub display_name       { return $_[0]->{display_name}; }
sub display_fallback   { return $_[0]->{display_fallback}; }

sub through {
    return
      defined( $_[0]->{through} )
      ? Selecto::Domain::Loaded::snapshot( $_[0]->{through} )
      : undef;
}

sub where {
    return
      defined( $_[0]->{where} )
      ? Selecto::Domain::Loaded::snapshot( $_[0]->{where} )
      : {};
}

# As where, for a compiler: a utc_datetime field's value that names its zone or
# offset is {instant, value}, to be compared as the instant that it names.
sub _pins {
    my ($self) = @_;
    my $where = $self->where;
    require Selecto::SQL;
    for my $field ( keys %$where ) {
        next
          unless $self->{fields}{$field} eq 'utc_datetime'
          && Selecto::SQL::_offset_instant_bound( $where->{$field} );
        $where->{$field} = {
            instant => {
                type    => 'utc_datetime',
                storage => $self->{_naive_utc}{$field} ? 'naive_utc' : undef,
            },
            value => $where->{$field},
        };
    }
    return $where;
}

sub conditions {
    return
      defined( $_[0]->{conditions} )
      ? Selecto::Domain::Loaded::snapshot( $_[0]->{conditions} )
      : undef;
}
sub source_scope_key    { return $_[0]->{source_scope_key}; }
sub target_scope_key    { return $_[0]->{target_scope_key}; }
sub source_tenant_field { return $_[0]->{source_tenant_field}; }
sub target_tenant_field { return $_[0]->{target_tenant_field}; }

1;

__END__

=head1 NAME

Selecto::Domain - the governed contract for one root relation

=head1 SYNOPSIS

  use Selecto::Domain;

  # Canonical form: a hash or a JSON string.
  my $orders = Selecto::Domain->parse({
      schema_version => 1,
      name   => 'Orders',
      source => {
          source_table => 'orders',
          primary_key  => 'id',
          tenant_field => 'shop_id',
          fields  => [qw(id shop_id customer_id status total)],
          columns => {
              id          => {type => 'integer'},
              shop_id     => {type => 'integer', internal => 1},
              customer_id => {type => 'integer'},
              status      => {type => 'string'},
              total       => {type => 'decimal'},
          },
          associations => {
              customer => {queryable => 'customers',
                  owner_key => 'customer_id', related_key => 'id'},
          },
      },
      schemas => {
          customers => {
              source_table => 'customers', primary_key => 'id',
              fields  => [qw(id name)],
              columns => {id => {type => 'integer'}, name => {type => 'string'}},
              associations => {},
          },
      },
      joins  => {customer => {type => 'left'}},
      writes => {
          operations => {update => {enabled => 1}},
          fields     => {status => {updatable => 1}},
      },
  });

  # Constructor form: read-only, no portable contract.
  my $items = Selecto::Domain->new(
      name   => 'Items',
      table  => 'items',
      fields => {id => 'integer', name => 'string', price => 'decimal'},
  );

  my $resolved = $orders->resolve('customer.name');   # {field => 'name', type => 'string', ...}

  # A request-local copy that only sees one customer's rows.
  my $mine = $orders->with_required_predicate(
      Selecto::Expression->eq('customer_id', $customer_id));

=head1 DESCRIPTION

A domain describes one root table (the I<source>), the related tables
reachable from it, which fields are public, and what may be written. Every
field path used by a query, filter, write or API request is resolved against
the domain. Anything the domain does not declare is an error.

Domains are immutable. Methods that "change" a domain, such as
L</with_required_predicate>, return a new object. Every domain has a
deterministic SHA-256 C<fingerprint> of its governed content.

Domain and Query state is immutable through the public API. Accessors return
copies; derive changes with C<with_required_predicate>, C<with_tenant_field>,
other derivation methods, or Query builders/C<_copy>, which return new objects.
Editing their internal hash fields (including nested metadata and expressions)
is not a supported API and does not invalidate render plans. Each derived
Domain refreshes its fingerprint before it is used for rendering.

There are three ways to build one:

=over 4

=item Canonical form (L</parse> with C<source.source_table>)

The portable, cross-language format. It carries the full contract: related
C<schemas>, C<joins>, C<writes>, C<actions>, C<capabilities>, C<imports>,
C<query_library> and the other sections below. Only canonical domains can be
written through an engine or hosted by L<Selecto::API>.

=item Simple form (L</parse> with C<source.table>)

  {name => 'Items', source => {table => 'items', fields => {id => 'integer'}}}

A compact JSON form equivalent to the constructor form.

SQLite ordinary-table search may declare C<source.fts5_index> as
C<{table =E<gt> 'items_search', key =E<gt> 'id'}>. The constructor accepts the
same C<fts5_index> argument. It names a host-maintained external-content FTS5
index; the adapter verifies native main-table, rowid-key and text-column
identity on the connected handle before compiling a search.

=item Constructor form (L</new>)

A Perl-only shortcut for read-only use. It has no contract, so an engine
refuses its writes with C<write_policy_missing>.

=back

=head1 CONSTRUCTORS

=head2 check

C<< Selecto::Domain->check($document, %options) >> returns the offline
C<domain_check> 1.0.0 result. Input is JSON text as a decoded character string, or a plain hash.
No UTF-8 byte detection or implicit decoding is performed: callers that read
bytes must decode them first. This also applies to C<parse>. The CLI reads
and strictly decodes UTF-8 file bytes itself. The result has
C<valid>, C<domain>, C<schema_version>, C<errors>, C<warnings>, and C<fingerprint>
only when valid (schema 1 uses null; schema 2 uses the public loaded
fingerprint). Each finding has C<code>, C<severity>, C<path>, C<pointer>,
C<message> and C<suggestion>. Independent findings are collected and sorted by
path then code; failed prerequisites suppress dependent validation. The same
load rules are used by C<parse>, whose ordinary first-exception API remains.

C<adapter_config> optionally supplies static adapter DB-context declarations
whose findings appear separately in C<adapter_errors>, relative to the configuration,
and C<context>; no adapter connection is constructed. See C<docs/domain-check.md>
and L<selecto-domain> for limits, warning semantics, and CLI exit statuses.

=head2 parse

  my $domain = Selecto::Domain->parse($json_string_or_hashref, strict => 1);

Parses and validates a domain document. JSON text must be a decoded character
string, including native Latin-1 character scalars; raw UTF-8 bytes are not
auto-detected. All top-level parses enforce 16777216 UTF-8 text bytes,
64 edges including scalar leaves, and 65536 UTF-8 bytes per string/object key.
Strict mode, the default, rejects
unknown keys at every level with C<unknown_domain_key>;
C<< strict => 0 >> ignores them, except a top-level C<tenant> on a document that
is not schema 2, and C<hidden_fields> in the domain, its source or a schema (the
key is C<redact_fields>), which always refuse. Other problems throw C<invalid_domain> with
a message and details describing the first one found.

An unsafe domain does not load, whatever the options, here and in L</new> and
L</compose>. In C<docs/migration.md>, "Unsafe domains do not load" has an example of
each code: C<shared_to_tenant>, C<foreign_key_tenant_scope_undeclared>,
C<invalid_tenant_field>, C<invalid_relationship_ownership> and
C<conflicting_write_scope>. C<docs/unsafe-domains.md> has those of a text key to owned
rows, C<owner_key_compare_undeclared> and C<owner_key_types_differ>. The details have the C<path> of the first place and all
of them in C<errors>.

Both domain schema versions parse. Schema 2 (certification specification 3.0)
declares tenancy once in a top-level C<tenant> (C<field>, C<write_field>,
C<satisfied_by>, equality C<pins>), lists a relation's fields as its C<columns>
in an optional C<field_order>, implies a capability entry that only restates
its action, and computes the fingerprint (RFC 8785 + SHA-256); a document
breaking its rules throws C<invalid_domain> with C<reason> naming the rule. A
schema 1 domain is deprecated: it parses as before, and C<schema_diagnostics>
reports C<domain_schema_deprecated> with the schema 2 document to store. See L<Selecto::Domain::SchemaV2>.

A domain nested in a write relationship (C<writes.relationships.*.domain>, at
any depth, under a schema 1 or schema 2 parent) may be schema 2 too. It loads
the same way, into its schema 1 form, so its C<tenant> is that child's
C<writes.scope.tenant> and C<source.tenant_field>. A nested schema 2 domain that
breaks a rule throws C<invalid_domain> with C<reason> naming it and C<path>
pointing into the nested domain; a nested domain that is not schema 2 and has a
top-level C<tenant> throws C<unknown_domain_key>.

=head2 schema_version, schema_diagnostics

C<schema_version> is 1 or 2. C<schema_diagnostics> is empty for schema 2, and
for schema 1 a list holding C<{code => 'domain_schema_deprecated', document =>
$schema_2_document}>.

=head2 new

  my $domain = Selecto::Domain->new(
      name         => 'Orders',
      table        => 'orders',
      fields       => {id => 'integer', shop_id => 'integer', customer_id => 'integer', total => 'decimal'},
      primary_key  => 'id',                 # default: id, else the first field
      tenant_field => 'shop_id',            # optional
      associations => {
          customer => {
              table => 'customers', fields => {id => 'integer', name => 'string'},
              owner_key => 'customer_id', related_key => 'id',
              cardinality => 'one',          # or many
              join_type   => 'left',         # or inner
          },
      },
      required_predicate => $expression,    # optional
  );

Builds a domain directly. Associations may nest their own C<associations>.
An association to a tenant's table names its column in C<target_tenant_field>. In a
domain with a tenant, the table of a C<through> needs an association of its own that
describes it so.
C<components>, C<query_library>, C<co_domains>, C<detail_actions> and C<rules>
are also accepted and validated as in the canonical form.

=head2 compose

The separate C<normalize_identity>, C<validate_identity>, C<compose_identity>,
and C<query_identity> methods delegate to L<Selecto::Domain::Identity>. They
inspect metadata and return structured source-identity diagnostics without
executing callbacks or authorizing query/write policy. Declared domain version
and fingerprint labels remain separate from this runtime's C<fingerprint>.

  my ($domain, $diagnostics) = Selecto::Domain->compose($base, @overlays);
  my ($domain, $diagnostics) = $base_domain->compose(@overlays);

Merges overlay hashes (usually built with L<Selecto::Domain::DSL>) into a base
contract and parses the result strictly. Maps deep-merge, C<extensions> and the
C<redact_fields> of the domain, its source and its schemas append uniquely,
other lists and scalars are replaced by later overlays. C<$diagnostics>
reports collisions with existing C<actions>, C<capabilities>,
C<source_relationships> and C<choice_sources> entries. See
L<Selecto::Domain::Overlay>.

Within a deep-merged map, an overlay value of C<undef> (JSON C<null>)
removes that key. For example, re-pointing a bridge to integer party IDs:

  {source => {associations => {carrier => {through => {
      table => 'order_party_roles', related_key => 'party_id',
      where => {flag => undef, role_id => 2}, target_key_cast => undef,
  }}}}}

This removes the old C<where.flag> and C<target_key_cast>, retaining other
bridge keys. Removal of an absent key is harmless. To declare a literal NULL
inside an overlay map, compose a complete base domain containing it instead;
C<undef> in a deep-merged overlay always means removal. Required keys still
must be present in the final strictly parsed domain.

A schema 2 base yields a schema 2 domain: the overlays merge into its schema 2
document (C<as_document>), its top-level C<tenant> survives and deep-merges,
and the fingerprint is computed for the composed document. A schema 1 C<fields>
list in an overlay must name exactly the relation's composed columns and
becomes its C<field_order>; C<source.tenant_field> and C<writes.scope.tenant>
in an overlay refuse with C<invalid_domain_overlay> (declare tenancy in
C<tenant>). A schema 1 base still yields a schema 1 domain.

=head2 ratio_measures

Canonical domains may declare host-authored ratios at the top level:

  ratio_measures => {
      revenue_per_unit => {
          label => 'Revenue per unit',
          numerator => {field => 'total_revenue', function => 'sum'},
          denominator => {field => 'units', function => 'sum'},
          unit => {kind => 'currency', code => 'USD'},
      },
  }

Both operands must be numeric, aggregatable fields at the owner grain (or
through to-one paths). An operand may be a hidden or redacted field: the
domain's author decides what the ratio shows, and the field itself stays
hidden. Only C<sum> is allowed. C<unit> is optional; its
fallback is C<< {kind => 'ratio', numerator => <unit>, denominator => <unit>} >>.
The declaration is preserved in published domains and fingerprints.
C<< Selecto::RatioMeasures->definitions($domain) >> returns normalized copies;
C<< Selecto::RatioMeasures->expression($definition) >> constructs the
C<ratio_of_sums> expression used by report consumers. Every grouping level
compiles its own sums and divides with NULL for a zero denominator.

=head2 as_document

  my $document = $domain->as_document;

The schema 2 document of a schema 2 domain, without a declared
C<domain_fingerprint> (its C<fingerprint> is computed from it); for a schema 1
domain, C<as_contract>.

=head1 METHODS

=head2 project_query_members, validate_query_members

  my $members = Selecto::Domain->project_query_members($complete_plain_contract);
  my $report = Selecto::Domain->validate_query_members($complete_plain_contract);

These bounded metadata APIs retain the whole declaration and inspect its five
named-source families without executing portable callback markers. Projection
returns sorted descriptors and an independent declaration copy; validation
accumulates diagnostics. Native activation separately checks source columns,
joins, configured query policy, tenant authority and adapter capabilities.
See L<Selecto::Domain::QueryMembers> and L<Selecto::QueryMember>.

=head2 resolve

  my $info = $domain->resolve('customer.region.name');

Resolves a dotted field path. Returns a hash with C<field>, C<type>,
C<association> (the last L</Selecto::Domain::Association> or C<undef>),
C<associations> (the chain) and C<association_path>. Throws C<unknown_field>
or C<unknown_association>.

=head2 resolve_association

  my $info = $domain->resolve_association('customer.region');

Resolves an association path; returns C<association>, C<associations> and
C<association_path>.

=head2 with_required_predicate

  my $scoped = $domain->with_required_predicate($expression);

Returns a copy whose every read and every engine write is guarded by
C<$expression>, a L<Selecto::Expression>. Use this for request-level
visibility such as "only this customer's rows". The copy has its own
fingerprint; the original is not changed.

The expression B<replaces> a required predicate that the domain already has,
from an earlier call or from C<required_filters>: rows which that one hid are
read again. To add a condition, pass both:

  my $narrower = $domain->with_required_predicate(
      Selecto::Expression->all($domain->required_predicate, $expression));

An engine's tenant (C<< scope => {tenant => 7} >>) is added to the predicate
and replaces nothing.

On a domain without a C<tenant_field>, the predicate is not known to name a
tenant, whatever it says. Declare the field when the predicate names it, or add
L</with_tenant_field>. A domain without the field that reaches a relation with one
does not load.

Every required predicate guards writes made through L<Selecto::Engine>
(C<execute_write>, C<execute_batch>, the root of C<execute_graph>,
C<preview_action> and C<execute_action>, and L<Selecto::API::EngineHandler>
writes), whether or not the domain has a C<tenant_field>:

=over 4

=item *

When the predicate reads only root fields, updates and deletes are ANDed with
it and match only rows inside it (so C<expected_count> counts only those
rows); inserted rows must satisfy it (C<query_rule_violation>,
C<query_rule_not_evaluable> when an inserted value it reads is missing or cannot
be compared, or C<invalid_value> when it is no value of its field's type); and
upserts are refused with C<query_enforcement_unsupported_operation>, because a
conflict can resolve to a row outside the predicate.

=item *

An updated row must still meet it (C<query_rule_violation>, and nothing is
written). A condition that reads only fields of C<writes.scope.may_leave>
chooses the rows and does not hold them afterwards; see L</write_may_leave>.

=item *

When the predicate reads any association field (such as C<team.region>), it
has no portable write form, so every write on the domain is refused with
C<query_rule_unsupported_field> ("association fields are not portable write
guards"); the error details carry C<relation> and the sorted offending
association C<fields> paths. Reads are unaffected.

=item *

C<writes.scope.tenant> still applies on top: both boundaries must hold.

=back

This deliberately goes beyond the shared protocol's earlier rule that
required predicates are read scopes. Graph children are already confined to
their parent row and are not guarded separately.

When the domain has a C<tenant_field>, a positive C<eq> or C<in> conjunct on
that field in the required predicate is the tenant boundary that public
surfaces look for. Status filters, negations and C<OR> branches never count.

=head2 write_may_leave

  writes => {scope => {may_leave => ['status']}, ...}

  my $fields = $domain->write_may_leave;   # ['status']

The root fields by which an update may take a row out of a required condition,
or an empty list. The host requires C<status = 'open'>, say, and closing a row
is what the update is for. Every top-level condition that reads only fields of
this list, from the domain, C<with_required_predicate>, C<required_filters> of a
context or the engine of a guarding query, chooses the rows of an update and says
nothing of them afterwards. It holds for inserts as before, and for the
C<scope_predicate> of a command.

The list names each declared root field once and cannot name a tenant field;
anything else is C<invalid_domain>. It needs no C<writes.scope.tenant>, and is
part of the fingerprint and the contract. An operation that runs in another
engine's L<batch|Selecto::Write::Multi> may leave a condition of that engine only
by a field that both domains list.

=head2 write_shared

  writes => {scope => {shared => JSON::PP::true}, ...}

  my $shared = $domain->write_shared;   # 1

True where the domain says that all tenants share its table. An engine with a
tenant writes a domain without a tenant column only then; see
L<Selecto::Engine/new>. The tenant adds no condition, so such an engine changes
every row that the other conditions allow. Use it only for a table without a
tenant column: declare one that exists, also one that only a row-level security
policy reads, as C<tenant_field>.

The value is JSON true. Anything else, and the mark beside C<tenant_field>,
C<writes.scope.tenant> or C<tenant_required>, is C<invalid_domain>;
L</with_tenant_field> refuses such a domain too. So is the mark on a table for
which another part of the domain, or a domain nested in it, declares a tenant
column. It is part of the fingerprint and
the contract, and says nothing about reads.

=head2 with_tenant_field

  my $by_customer = $domain->with_tenant_field('customer_id')
      ->with_required_predicate(Selecto::Expression->in('customer_id', \@ids));

Returns a copy that treats another root field as the tenant field. This is
for role-dependent ownership where the trusted host picks the boundary per
request. It never changes the shared domain. On a domain that declares no
C<tenant_field>, the paths of the domain are checked with the column that is added,
and the errors of L</parse> are thrown for unsafe ones.

=head2 action_prerequisite_fields

  my $fields = $domain->action_prerequisite_fields;   # {archive => 'can_archive'}

The action prerequisite columns the domain has, by action id. See
L</Action prerequisite columns>.

=head2 without_action_prerequisites

  my $for_user = $domain->without_action_prerequisites(@hidden_action_ids);

Returns a copy without the prerequisite columns of the named actions: their
fields, columns and filter choices are removed, so the API and component
catalogs neither show nor accept them. Hosts call this per request for the
actions the caller cannot see, because a prerequisite column should be
visible only where its action is. The copy's contract sets
C<prerequisite_column> false on those actions, so parsing it again keeps them
hidden. Ids without a column are ignored; when none has one, the domain itself
is returned. It never changes the shared domain.

=head2 contract_keys

  my $keys = Selecto::Domain->contract_keys;

Returns fresh arrays of accepted C<top_level>, C<source> (the root source),
C<relation> (each C<schemas> entry), C<association>, C<join>, C<through> keys
and C<join_types>. These are the canonical parser's actual tables, not a
separate schema. Column metadata is extensible. C<source> is C<relation> plus
C<fts5_index>, which only the root source takes: a C<schemas> relation naming
it is refused with C<invalid_domain> (C<reason> C<fts5_index_not_root>) in
every mode. Structural admission does
not imply that an adapter supports every declaration.

=head2 contract_json

  my $data = $domain->contract_json;
  my $bytes = JSON::PP->new->canonical->encode($data);

Returns a fresh canonical contract with JSON::PP booleans. It never includes
request scope values or the required predicate installed by
C<with_required_predicate> or C<with_scope>. Authored C<required_filters> stay
in the contract. Constructor-form domains are converted to canonical form.

Boolean positions are domain C<tenant_required> and C<require_tenant>; column
C<hidden>, C<internal>, C<redacted>, C<nullable>, C<selectable>, C<filterable>,
C<sortable>, C<groupable>, C<detail_selectable>, C<query_filterable> and
C<aggregatable> (also top-level column overrides); association-condition
C<open> on the source and C<schemas> relations; components C<query_params>
and filter-choice C<picker_hidden>; co-domain search C<rank>; action
C<prerequisite_column> and input C<required>; detail-action payload
C<navigation_enabled>; editor-field C<required>, C<nullable>, C<readonly>;
write-operation C<enabled>, C<bulk>, C<require_filter>; write-field
C<insertable>, C<updatable>, C<required>, C<write_once>; write tenant-scope
C<required>; and write-relationship C<writable>, C<delete_missing>,
C<required>, C<cascade_delete>, C<cascade_update>. Nested write domains use
the same positions.
The export uses Perl truthiness at these positions and preserves existing
JSON::PP booleans. It never rejects a flag value. The parser's existing checks
still apply: tenant requirements and the UI/action/editor switches accept only
0/1 or JSON booleans; their accepted values have the same truth test. Undefined
tenant requirement aliases use the engine's defined alternate alias, or false
when neither alias is defined. No parser validation or
fingerprint algorithm is changed by this accessor.

Literal values, inline rows and arbitrary metadata retain their original
number or string types. Export, encode, parse and export is idempotent and
preserves C<field_is_public> for every field path. The normalized export can
have a different fingerprint from its raw authored document; the domain's
fingerprint continues to use the original parser algorithm. Constructor-form
and schema 2 domains export their canonical schema 1 contract.

=head2 as_contract

  my $hash = $domain->as_contract;

Returns the canonical contract as a new hash. Constructor-form domains are
converted to canonical form; a domain carrying a required predicate cannot be
converted and throws C<invalid_domain_overlay>.

=head2 authorization_surface

Returns a JSON-ready declaration summary: C<surfaces> (read, enabled write
operations, action), C<actions> (id, label, capability, row/bulk scope),
C<field_groups> from C<extensions.authorization.field_groups>, and C<fields>
with hidden/internal/redacted name arrays, including associated field paths.
Redaction uses the same metadata as public field admission. No data values,
policy decisions or privilege grants are included. Group declarations require
scalar tag/label and a field-name array; malformed groups are refused.

=head2 field_metadata

  my $meta = $domain->field_metadata('customer.name');

Returns a copy of the canonical column metadata for a path (empty for
constructor-form domains). Fields listed in C<redact_fields>, and columns
marked C<< redacted => 1 >>, report C<< internal => 1, redacted => 1 >>.

=head2 field_storage

  my $storage = $domain->field_storage('created_at');   # 'naive_utc' or undef

Returns the declared C<storage> of a canonical column, or C<undef> for the
default zone-aware storage and for constructor-form domains. See the
C<storage> column key under L</CANONICAL FORMAT>.

=head2 field_is_public

True unless the field is C<internal>, C<hidden> or redacted: on the column of its
relation, or for one path in the domain's own columns, C<< columns => {'owner.pay' =>
{hidden => 1}} >>. Public surfaces (the API
handler, canned pages, catalogs) accept only public fields; trusted host code
may still use internal ones.

=head2 normalize_field_value, normalize_write_assignments

Apply a column's C<text_case> (C<uppercase> or C<lowercase>) to a value or to
every value of an assignment hash. The engine does this for every write.

=head2 field_unit, field_behavior

Return the normalized analytics C<unit> and C<behavior> of a column; see
L<Selecto::Analytics::UnitRegistry> and F<docs/analytics-units.md>.

=head2 field_description

  my $text = $domain->field_description('customer.name');

The column's C<description>, or C<undef>. Like every field metadata, a caller
showing it to someone should check L</field_is_public> first.

=head2 field_synonyms, association_synonyms, synonyms

  my $words = $domain->field_synonyms('customer.name');   # ['Trading name']
  my $words = $domain->association_synonyms('customer');  # ['Client', 'Buyer']
  my $words = $domain->synonyms;                          # the domain's own

The declared synonyms in authored order, as a new array reference (empty when
there are none). They report what is declared and apply no redaction.

=head2 resolve_term

  my $matches = $domain->resolve_term('client');
  # [{kind => 'association', name => 'customer'}]

The public fields and root associations a word names. The word is compared, by
match key, with each public field's path and synonyms and with each root
association's name and synonyms. Associations come first, then fields, each
sorted by name. A related column's synonym names every association path that
reaches that column, so C<Trading name> can return both C<billing_customer.name>
and C<customer.name>; the caller picks one. Internal and redacted fields never
match, by name or synonym. The domain's own synonyms are not resolved here.

=head2 path_aliases, full_path

  my $aliases = $domain->path_aliases;                  # {manager => 'assignee.manager'}
  my $path    = $domain->full_path('manager.name');     # 'assignee.manager.name'

The short names that the domain declares under C<path_aliases>, as a copy, and
the full path of a name in a request. A name that starts with no alias is
returned as it is, whether the domain knows it or not.

The other methods of the domain (C<resolve>, C<field_is_public>,
C<field_metadata> and so on) know full paths only. A host that decides on a name
itself, for example with a list of fields that a caller may not read, calls
C<full_path> first and decides on what it returns.

=head2 values_foreign_keys

Returns, per root field, the allowed values of a one-to-one association to an
inline C<values> schema.

=head2 Accessors

C<name>, C<table>, C<primary_key>, C<tenant_field>, C<fingerprint>,
C<required_predicate>, C<fields> (hash of field name to type),
C<associations> (hash of name to L</Selecto::Domain::Association>),
C<contract> (a copy, or C<undef>), C<rules>, C<write_tenant_scope>.
C<published_fingerprint> is the C<domain_fingerprint> the contract carries
(the identity L<Selecto::API> publishes), or C<undef>, without copying the
contract.

Copies of contract sections: C<writes>, C<actions>, C<capabilities>,
C<imports>, C<editors>, C<detail_actions>, C<components>, C<query_library>,
C<co_domains>, C<domain_dependencies>, C<operations>, C<experiences>.

=head2 contract_view

    my $contract   = $domain->contract_view // {};
    my $extensions = $contract->{extensions};
    my $i18n       = ref($extensions) eq 'HASH' ? $extensions->{i18n} : undef;

Returns the loaded contract itself, or C<undef>, without copying it. The view
is read-only at every depth: any edit, including autovivifying a missing nested
key, throws C<immutable_domain>, so check C<ref> before descending into an
optional section. Repeated calls return the same view. Use it to read metadata
in hot paths, such as once per field or label; use C<contract> when you need a
document you can edit.

=head2 source_readonly

    die "read-only\n" if $domain->source_readonly;
    my $readonly = Selecto::Domain::readonly_flag( $source->{readonly} );

C<source_readonly> is 1 when the domain's root source declares C<readonly>
as the JSON boolean true, else 0. C<readonly_flag> is the same test on one
raw C<readonly> value (a function, not a method): only C<JSON::PP::true>
counts, never a string or a number. Every write path uses this one
definition.

=head1 CANONICAL FORMAT

=head2 Top level

  {
      schema_version     => 1,
      name               => 'Orders',
      domain_version     => '1.2.0',          # required by Selecto::API
      domain_fingerprint => 'sha256:...',     # published identity, required by Selecto::API
      source   => {...},                      # the root relation
      schemas  => {name => {...}, ...},       # related relations
      joins    => {association => {...}},     # join settings per association path
      writes   => {...},
      actions  => {...},  capabilities => {...},
      query_library => {...}, query_members => {...}, co_domains => {...},
      imports => {...}, components => {...}, detail_actions => {...}, editors => {...},
      redact_fields => [...], required_selected => [...],
      path_aliases  => {name => 'association.path'},
      domain_data => ..., json_schemas => {...}, events => {...}, ...
  }

=head2 Relations

C<source> and each entry of C<schemas> is a relation:

=over 4

=item C<source_table> or C<values>

Exactly one. C<values> declares a small inline reference set (a list of row
hashes providing every declared field). A referenced values schema is compiled
as a generated CTE with every cell bound; unreferenced ones add no SQL. The
root C<source> must use C<source_table>.

=item C<primary_key>

Defaults to C<id>. A scalar names one root field; an array reference names
distinct root fields making up a compound identity. C<primary_keys> always
returns a fresh array reference, while C<primary_key> preserves the authored
scalar or array shape and copies arrays.

=item C<fields> and C<columns>

C<fields> lists the field names in order; C<columns> maps each to its
metadata. C<type> is required. The portable types are C<string> (also
C<text>), C<integer>, C<decimal>, C<boolean>, C<date>, C<utc_datetime>,
C<naive_datetime>, C<epoch_datetime> (numeric epoch storage), C<json> or
C<jsonb>, C<uuid> and C<array>. Other keys include C<internal>,
C<label>, C<description>, C<format>, C<text_case>, C<unit>, C<behavior>, C<computed>,
C<storage>, and for arrays C<items> (C<string>, C<integer>, C<decimal>,
C<boolean>, C<date> or C<uuid>).

C<description> is plain text for people choosing or reading the field (1-1000
characters, line breaks allowed); L</field_description> returns it, and the
Explorer and the API show it beside the label. Associated schemas' columns
take it too.

C<synonyms> lists other words people use for the field (certification profile
C<domain_synonyms>). It is a list of 1 to 20 strings, each 1 to 100
characters, one line, with no space at either end and never two spaces in a
row. Synonyms and names are compared by match key, which lower-cases A-Z and
changes nothing else. Root associations, and the domain itself at the top
level, take C<synonyms> by the same rule. An association declared inside a
C<schemas> relation does not.

Within a domain, no two synonyms on columns or root associations may share a
match key, and none may equal a root field name, a root association name or a
one-hop path such as C<customer.name>. Internal and redacted columns count
toward this, so redacting a field never makes a domain invalid. The domain's
own synonyms are a separate list: they must be distinct from each other and
from the domain's C<name>. See L<field_synonyms|/"field_synonyms, association_synonyms, synonyms"> and L</resolve_term>.

C<storage> is available only on C<utc_datetime> columns that are not
computed, and its only value is C<naive_utc>: the column is a time-zone-less
timestamp holding UTC wall time (a PostgreSQL C<timestamp without time zone>,
a DuckDB C<TIMESTAMP>, or a Rails C<datetime> column). Without it a
C<utc_datetime> column is taken to be zone-aware (PostgreSQL C<timestamptz>,
DuckDB C<TIMESTAMPTZ>). The hint changes SQL only where a value is used as an
instant: under L<Selecto::Query/use_timezone> on PostgreSQL and DuckDB the
field becomes C<((column AT TIME ZONE 'UTC') AT TIME ZONE $zone)> instead of
C<(column AT TIME ZONE $zone)>, and the instant formats of
L<Selecto::Expression/datetime_format> (C<iso8601>, C<rfc3339_millis>,
C<epoch_seconds>, C<epoch_milliseconds>, C<timezone_offset>) read
C<(column AT TIME ZONE 'UTC')> with or without a query timezone. Calendar
formats, buckets, date shortcuts and filters follow the localized field. A
plain read without a query timezone returns the stored value unchanged. SQLite,
MySQL, MariaDB and Microsoft SQL Server accept the hint and compile as before.
Any other C<storage> value, or C<storage> on another type, is
C<invalid_domain>.

=item C<associations>

Relationships from this relation; see L</Associations>.

=item C<tenant_field>

The column holding the tenant key. Declare it on every relation that stores
tenant data. On a joined relation, JSON false says that all tenants share the table.
Queries treat it as a relation without the key, and the check no longer lists it.
C<as_document> and C<contract_json> keep the false; C<contract>, C<contract_view> and
C<as_contract> leave the key out.

=item C<redact_fields>

Fields of this relation withheld from untrusted surfaces exactly like
C<internal> columns. A column marked C<< redacted => 1 >> is withheld the
same way. On a schema, that holds on every association path that reaches it.
The list names this relation's own columns only; any other entry, a
dotted path included, throws C<invalid_domain> and names the entry, strict or
not. A field of a joined relation belongs in the top-level C<redact_fields>.

=item C<source_kind>, C<readonly>

Neither changes the SQL of a read. C<source_kind> is one of C<table>,
C<view> or C<materialized_view>; C<readonly> is a JSON boolean
(C<JSON::PP::true> or C<JSON::PP::false>, not C<1> or C<0>). Any other value,
C<undef> included, throws C<invalid_domain> with C<reason>
C<invalid_source_kind> or C<invalid_readonly>, strict or not.

The root source's C<readonly> true makes the domain read-only: every write
into it is refused before any SQL, by the core (C<execute_write>,
C<preview_write>, C<execute_batch>, C<execute_graph> for the root and for
each child node, owned-set cleanup and actions) with
C<write_operation_not_enabled> and C<details.readonly> true, and by
L<Selecto::API::EngineHandler> with C<invalid_api_write>. See
L</source_readonly>. A schemas relation's C<readonly> stays metadata.

=back

=head2 Metadata sections

C<domain_data> and C<json_schemas> are opaque host metadata: any JSON value,
kept in L</as_contract> and the export and never read by the engine.
C<events> maps an event id to C<schema_version> (a positive JSON integer),
optional C<additional_fields> (a JSON boolean) and C<data>, a hash of payload
fields. A field is a type name or a hash with C<type> (C<any>, C<boolean>,
C<enum>, C<integer>, C<list>, C<map>, C<number>, C<string> or C<uuid>;
C<enum> needs C<values>, and only C<list> takes C<item>) and JSON-boolean
C<required> and C<nullable>. A malformed event throws C<invalid_domain>
with C<reason> naming the rule, strict or not. These are the rules
C<validate_schema> applies (L<Selecto::Domain::Schema>).

=head2 Associations

  associations => {
      customer => {
          queryable   => 'customers',   # a key of schemas
          owner_key   => 'customer_id', # field on this relation
          related_key => 'id',          # field on the target
          cardinality => 'one',         # inferred when omitted
      },
  },
  joins => {customer => {type => 'left'}},  # left (default), inner, right, full, star_dimension

Cardinality is inferred as C<one> when C<related_key> is the target's primary
key and C<many> otherwise. Paths may be arbitrarily deep
(C<customer.region.name>); nested join settings go in a C<joins> key inside
the parent's join entry, or under the full dotted path.

A field of a related relation is named by its complete path. The id of a
schema and the end of a path name no field: C<assignee.manager.name> is neither
C<people.name> nor C<manager.name>. For a short name, declare one:

  path_aliases => {manager => 'assignee.manager'}

A request may then use C<manager.name>, and C<manager.manager.name> for
C<assignee.manager.manager.name>. An alias is one name without a dot, in its
exact case, for an association path of two or more steps; a single field has no
alias. It becomes the full path before anything is decided on it, so what
C<redact_fields>, a tenant or a capability says of the path holds for the alias,
and results have the full path as the name of the column. It works wherever a
query takes a field or an association path: in L<Selecto::Query>,
L<Selecto::Expression>, L<Selecto::CannedPage> and the bodies of the API. The
field ids of L<Selecto::API::Spa> are those of its descriptor, not paths, and
have no aliases.

The domain is refused with C<invalid_domain>, when it is loaded and when it is
composed with an overlay, with one of these as C<reason>:

  invalid_path_alias         the alias is not one plain name, or its value no string
  path_alias_not_found       the value is not a declared association path of two or
                             more steps; another alias does not count
  path_alias_ambiguous       the alias is also a field or an association of the root,
                             a synonym, a query member, the id of a schema that its
                             path does not read or that several associations read, or
                             the end of another path (paths that go on from its own
                             are no other paths)
  path_alias_in_declaration  the domain uses the alias itself, in default_selected,
                             a segment or redact_fields for example; a domain names
                             its fields by the full path

The condition of an C<exists> filter and the C<where> of an association aggregate
name fields from their association on. A name there is no alias.

A CTE or another source of a query cannot have the name of an alias.
See also L</path_aliases, full_path>.

A to-many association can be read without multiplying root rows through
L<Selecto::Expression/RELATED COLLECTIONS>, C<related_sum> and
C<related_count>.

Further association keys:

=over 4

=item C<through>

A keyless bridge table for many-to-many relationships:

  through => {
      table => 'invoice_tags', owner_key => 'invoice_id', related_key => 'tag_id',
      source_scope_key => 'tenant_id', through_scope_key => 'tenant_id',
      target_scope_key => 'tenant_id',
  }

The three scope keys are all-or-nothing; when present, both scope equalities
are enforced in joins and correlated collections.

Give the bridge table a schema of its own, with its C<tenant_field> if it has one.
A read with a tenant and a public read are refused with C<missing_tenant_scope>
until it has one, or scope keys whose C<source_scope_key> is the C<tenant_field> of
the table that the association starts from.

=item C<ownership>

C<owned>, or C<composition>, which means the same: each child row belongs to the
row of its parent, as order lines belong to an order. The join must match the whole
primary key of the parent, by the C<owner_key> and, for a key of several columns, by
the scope keys or the C<tenant_field> that both relations declare. There can be no
C<through>. The word is a part of the fingerprint as written. It changes no query
and permits no write: C<writes.relationships> does that. Where the relationship of
the same name has another C<ownership>, the domain is refused.

=item C<source_scope_key>, C<target_scope_key>

For direct associations whose child rows repeat the tenant key. Both are
required together and are compiled into joins and related collections, so a
foreign-key match cannot cross tenants.

Canonical direct associations infer this pair when it is entirely absent
and both the immediate source and target relations declare C<tenant_field>.
The two tenant columns may have different names. A complete explicit pair
takes precedence; either key alone is C<invalid_domain>. The same guard
applies to nested direct joins, correlated collections, computed
C<association_exists>, and C<lateral_lookup>.

An authored pair of the two tenant columns also says that the keys count within
a tenant. Between two primary keys, a write then accepts a key that only another
tenant's row has; without the pair it refuses one (C<cardinality_mismatch>).

A relation without C<tenant_field> has no inferred guard, allowing genuine
tenantless lookup data. Through associations still require their explicit
three-key scope contract. Legacy C<new> associations lack target relation
tenant declarations and continue to require explicit scope keys.

=item C<where>

Constant equality predicates on target fields that every join must satisfy.

=item C<join_strategy>

C<lateral_lookup> (PostgreSQL only) keeps the owner-key equality, constant
C<where> predicates and tenant scope inside a parameterized lateral lookup,
so PostgreSQL can use an index on the related key. It is a plan hint for
misplanned joins; it does not change results. Not available for C<through>
or C<values> associations.

=item C<conditions>

Extra comparisons between the owner and the target, applied after the key
equality, as in an effective-dated lookup:

    associations => {price => {
        queryable => 'prices', owner_key => 'product_id', related_key => 'product_id',
        conditions => [
            {left => 'ordered_on', op => 'gte', right => 'valid_from'},
            {left => 'ordered_on', op => 'lt',  right => 'valid_to', open => JSON::PP::true},
        ],
    }}

A non-empty array of at most 8 entries C<{left, op, right, open?}>. C<left>
is a field of the owner relation, C<right> a field of the target; each is a
physical column (not C<computed>) and not redacted. C<op> is C<eq>, C<ne>,
C<lt>, C<lte>, C<gt> or C<gte> (any case; stored lowercased). Both sides
belong to one type family: numbers (C<integer>, C<decimal>), text
(C<string>, C<text>), C<date>, C<time>, date-times (C<utc_datetime>,
C<naive_datetime>), C<epoch_datetime>, C<boolean> or C<uuid>. Ordering
operators compare numbers, dates, times and date-times only; text takes
C<eq> and C<ne>. C<open> (a boolean, ordering operators only) also matches a
NULL C<right>: C<< (t.valid_to IS NULL OR s.ordered_on < t.valid_to) >>.
C<owner_key> and C<related_key> stay required and are ANDed with the
conditions; C<through> and C<values> associations refuse them. Anything else
is C<invalid_domain>.

The conditions join the ON clause after the key equality on every dialect,
in nested joins, related collections and C<association_exists>; C<eq> and
C<ne> compare text as the key identity does (byte-exact on MySQL, MariaDB
and DuckDB). A C<right> or C<full> join keeps them in ON (the target's
C<where> and tenant bound still filter it first), and C<lateral_lookup>
puts them in the lateral C<WHERE>. They only narrow a join: tenant pairing
and bounds are unchanged. Write-side foreign-key guards skip an association
with C<conditions> or C<where> only when C<related_key> is not the target's
primary key, a lookup among the rows that share the key. On the primary key it
is guarded like any other reference; the guard does not check the conditions
themselves. Domains without C<conditions> keep their fingerprints.

Elixir's other join families are not shared. Tree joins (a level or path
through a self-reference) are expressed portably with recursive query
members (L<Selecto::QueryMember>).

=back

=head2 Join types and aliases

C<type> is C<left> (the default), C<inner>, C<right>, C<full> or
C<star_dimension>. C<right> and C<full> keep the target's rows that no root
row matches, with NULL root columns (C<full> also keeps unmatched root rows,
as C<left> does). The target's own restrictions, its association C<where>
and its tenant bound, filter the target before the join, so an excluded
target row never appears. The root's required predicate, tenant scope and
query filters stay in C<WHERE>, after the join: a predicate that rejects a
NULL root (a tenant scope always does) removes the unmatched target rows, so
under a tenant a C<right> join returns what an C<inner> join returns, and a
C<full> join what a C<left> join returns. They take a direct association
only (not C<through>, not C<join_strategy>), and the adapter must have the
join: PostgreSQL and DuckDB have both, SQLite both from 3.39, MySQL and
MariaDB C<right> only. Otherwise the query is refused with
C<unsupported_feature> before any SQL (adapter features C<right_join>,
C<full_join>).

C<alias> names the join's SQL correlation (an identifier, not starting
with C<__selecto>) instead of the generated one. Aliases are unique across
the domain's join entries, ignoring case; an alias equal to another relation
alias of a query (the root's, a bridge's) is refused with C<invalid_domain>.
It changes no result.

=head2 Star dimensions

  joins => {
      ref_status => {type => 'star_dimension', name => 'Status',
          display_field => 'description', dimension_key => 'status_id'},
  },

Marks a fact-to-reference join. The dimension key must be the association's
C<owner_key>. The join stays a left join; aggregate consumers display
C<display_field> while grouping and filtering by the stable key.
C<< display_fallback => 'dimension_key' >> shows the key when the display
value is missing (the two columns must share a type).

=head2 Conditional association owner keys

A named computed field can be both an association's C<owner_key> and its
star dimension's C<dimension_key>. Add the name to C<source.fields> and
C<source.columns>; it is not a stored column:

  inventory_location_id => {type => 'integer', computed => {
    kind => 'expression', expression => ['case',
      [['and', ['eq', 'hold_code', 'H'], ['eq', 'state_code', 'DL']],
        ['field', 'destination_party_id']],
      [['and', ['eq', 'hold_code', 'H'],
        ['not', ['in', 'state_code', ['PL', 'DL', 'CX']]]],
        ['field', 'origin_party_id']],
    ],
  }},

Reference that column in the ordinary association and join declarations:

  # source.associations
  inventory_location => {queryable => 'parties',
    owner_key => 'inventory_location_id', related_key => 'id'},
  # joins
  inventory_location => {type => 'star_dimension', name => 'Inventory Location',
    display_field => 'party_name', dimension_key => 'inventory_location_id'},

Conditions use the existing filter AST (C<not> around C<in> for NOT IN).
Every branch result, including an optional C<else>, must be a physical owner
column. Conditions also read only physical, unredacted owner columns; joined
or computed dependencies are refused. Branch types must match the key type.
Without C<else>, the key is SQL NULL when no condition matches, including SQL
three-valued conditions on NULL statuses. Group and drilldown on
C<inventory_location_id>; read associated fields such as
C<inventory_location.party_name>, C<.city> and C<.region> normally. All use the
same CASE expression. No SQL text is accepted from the host.

These associations are read-only: C<WriteContract> refuses relationship
write declarations with C<computed_owner_key_read_only>, even if an explicit
C<parent_key> tries to replace the computed owner key. The key itself cannot
be insertable or updatable. Ordinary root-column writes keep their existing
write and tenant policies. Domains without computed owner keys keep their SQL
and fingerprints.

=head2 Computed columns

A column may be derived instead of stored. Computed columns are read-only:
write contracts cannot grant them and writes that assign them fail.

=over 4

=item C<< {kind => 'expression', expression => VALUE_AST} >>

A typed value built from the closed AST in L<Selecto::ValueExpression>, for
example:

  effective_location => {type => 'string', computed => {kind => 'expression',
      expression => ['coalesce', ['field', 'site.name'], ['field', 'location_text'],
                     ['literal', 'Location unknown']]}},

The result type must match the declared type. Using the column adds the joins
its expression reads. Requires the C<value_expressions> adapter capability
(PostgreSQL and DuckDB); other adapters fail with C<unsupported_feature>.

=item C<< {kind => 'predicate', expression => FILTER_AST} >>

A boolean computed from the portable filter AST
(L<Selecto::Expression/from_filter_ast>) over root fields, for row-state
decisions such as action eligibility:

  ready => {type => 'boolean', internal => 1, computed => {kind => 'predicate',
      expression => ['and', [['in', 'state_code', ['OP', 'PL']], ['gt', 'piece_count', 0]]]}},

=item C<< {kind => 'coalesce_fields', fields => ['assoc.field', 'root_field']} >>

The joined value, falling back to a root column of the same type. The
association must be a direct, left-joined one-to-one association.

=item C<< {kind => 'temporal_delta', from => $field, to => $field} >>

=item C<< {kind => 'bucket', field => $field, buckets => [...]} >>

Shorthand for temporal durations (calendar days, elapsed hours or fractional
days, including epochs and open ends) and labelled numeric ranges. Both are stored as C<expression> columns. See
L<Selecto::Domain::Synthetic>.

=item C<< {kind => 'association_aggregate', association => 'charges', function => 'sum', field => 'billed_amount', where => [...], default => 0} >>

A numeric scalar over a governed to-many association, including a C<through>
bridge. C<function> is C<sum>, C<count> (non-NULL field count), C<min> or
C<max>. C<field> names a physical associated column. Sum/min/max require a
numeric field; count has integer result type. C<where> is an optional portable
filter AST relative to the associated relation and its direct to-one paths.
For example C<< ['eq', 'side', 'revenue'] >>; use
C<< ['not', ['in', 'charge_type', ['freight', 'fuel']]] >> to exclude
those charge categories.
C<default> is an optional finite numeric fallback, bound as a parameter.
Without it every function returns NULL for no matching rows; count returns
zero when rows match but their counted field is always NULL.

The compiler emits a correlated scalar subquery on PostgreSQL, SQLite and
DuckDB; other adapters refuse with C<unsupported_feature>. The owner query
never joins the to-many rows. Tenant pairs, bridge scope, target policy and
required owner predicates retain the same semantics as ordinary joins.
Expression columns can add several aggregates, for example direct charges
plus charges through group member bridges. Optional C<through_owner_keys>
lists 1 to 8 physical bridge keys, including the declared C<through.owner_key>,
correlated with OR to the owner key. For an order bridge use
C<< through_owner_keys => [qw(group_order_id merged_into_order_id)] >>.
A member matching both keys is counted once. C<< through_exclude_owner_field => 'id' >> also
excludes the owner itself from that bridge. These options require the bridge
relation to be declared in the source/schemas graph and keys matching the
owner key type. Two ordinary through associations also work when their sets
are disjoint. Filters may traverse
physical direct to-one paths, avoiding any hidden multiplication of charges.

=item C<< {kind => 'association_exists', association => 'name'} >>

A boolean that is true when the direct association has a matching row.

=back

Computed columns may build on each other; cycles are rejected.

=head2 Action prerequisite columns

Every action whose prerequisites are not empty gets a boolean predicate
column C<can_E<lt>actionE<gt>>. The prerequisites are its C<preconditions>
followed by its C<transition> source state (C<< field = from >>), as
L<Selecto::Action/prerequisites> returns them. The column is true
exactly when every guard holds: each guarded field must also be non-null, so
the column is never NULL, and a guard comparing with NULL makes it always
false, as that action never runs. It is labelled
"E<lt>action labelE<gt> prerequisites met", is public (although guards may
read internal fields), and is filtered with Yes/No
C<components.filter_choices> unless the domain declares choices for it. The
column carries C<< action_prerequisites => 'E<lt>action idE<gt>' >>, by which
a later parse of the same contract recognises and derives it again.

Set C<< prerequisite_column => false >> on an action to leave it out. An action
gets no column when its prerequisites are malformed or compare with something
other than literals (C<plan> rejects such an action), or when the domain
already declares a field named C<can_E<lt>actionE<gt>>.

The column describes row state only. It does not authorize the action, and
C<plan> still enforces the guards when the action runs. Hosts hide the
columns of actions a caller cannot see with
L</without_action_prerequisites>.

=head2 writes

  writes => {
      operations => {
          insert => {enabled => 1},
          update => {enabled => 1, bulk => 1, require_filter => 1,
                     expected_cardinality => 'many', returning => ['id', 'status']},
          upsert => {enabled => 1, conflict_targets => [['sku']]},
          delete => {enabled => 1},
      },
      fields => {
          name   => {insertable => 1, updatable => 1, required => 1},
          status => {updatable => 1},
      },
      transitions   => {status => {open => ['closed'], closed => ['archived']}},
      scope         => {tenant => {field => 'shop_id', satisfied_by => ['trusted_context']}},
      relationships => {...},   # writable child relationships for write graphs
  },

An engine with the default strict policy writes only what this section
grants. C<required> fields must be supplied by inserts and upserts
(C<missing_required_write_fields>). A count greater than one needs C<bulk>.
Public API writes (L<Selecto::API::EngineHandler>) are also confined to each
operation's authored grants: without C<expected_cardinality> an operation
permits exactly one row, even with C<bulk>, and without C<returning> no
fields may be returned.
C<writes.host_bound_fields> declares fields callers cannot assign, even when
C<writes.fields> grants them. Context modes C<owner>, C<created_by> and
C<modified_by> use C<< source => ['context', 'key'] >>. Database clock modes
C<< created_on => {mode => 'created_at'} >> and
C<< modified_on => {mode => 'modified_at'} >> have no C<source>: the former
fills inserts and the latter fills inserts and updates, including bulk writes,
with the backend's C<CURRENT_TIMESTAMP> expression. No Perl clock is used.
Delete does not touch a clock. Host-bound upserts are refused as
C<host_bound_upsert_unsupported>, and caller assignments as C<host_bound_field>.
Discovery marks these fields C<read_only>. SQLite, PostgreSQL, MySQL and MariaDB
support the modes; DuckDB refuses host-bound writes as C<write_capability_missing>.
Domains without these modes retain their existing timestamp behavior.
See F<docs/saved-views-governance.md>, L<Selecto::Write> and L<Selecto::Engine>.

=head2 Field-local Data Rules

  writes => {fields => {quantity => {
      insertable => JSON::PP::true, updatable => JSON::PP::true,
      rules => [{gt => 0, message => 'Use a positive quantity.'}]
  }}}

Declare C<normalize> and C<rules> on write fields or action inputs, and C<rules>
on writable relationships. C<Selecto::Domain::DSL> also provides C<field_rule>,
C<relationship_rule>, C<input_rule>, C<normalize_field> and C<normalize_input>.
Load lowers them into one artifact. Write rules default to complete candidate
state, insert/update/upsert, required enforcement and version 1. Action inputs
use their action's execution operation. Rules grant no write authority.

Authored messages apply only to failed outcomes. Evaluation errors use their
stable code's default message; pass/skip messages are null. A required pending
obligation blocks execution. Advisory ordinary failures remain visible;
resource errors always block.

C<writes.validations>, list-form C<writes.constraints> and field C<constraints>
refuse at load: use field or relationship C<rules>. Supported deprecated
C<validators> lower into the same rules; unsupported aliases refuse with named
replacements such as C<equals_field>, C<when> and C<compare_field>.

See F<docs/field-rules-authoring.md>
for normalization, conditions, canonical named bindings and fifteen checked
synthetic scenarios, including the limits of pure rules.

=head2 Other sections

=over 4

=item C<actions>, C<capabilities>

Declared actions and the capabilities that authorize them; see
L<Selecto::Action> and F<docs/action-preconditions.md>.

=item C<query_library>

Named segments, projections, orderings and views; see
L<Selecto::QueryLibrary>.

=item C<query_members>

Reusable CTE, lateral and array-expansion sources; see
L<Selecto::QueryMember>.

=item C<co_domains>

Lookups into another domain; see L<Selecto::CoDomain>.

=item C<imports>

Import field mappings and key sets; see L<Selecto::Importer>.

=item C<components>

Hints for exploration user interfaces: C<filter_choices> (option catalogs for
a field, with a C<label>, an optional C<description>, and optionally
C<conditional> on whether a root field is null),
C<filter_picker_hidden_paths>, C<picker_visible_id_paths> and
C<query_params>.

=item C<detail_actions>, C<editors>

Row actions for user interfaces: C<external_link> and C<iframe_modal> URL
templates, and C<record_editor> dialogs backed by an C<editors> entry that
allowlists public fields already declared C<updatable>. Applications must
still authorize each action before rendering it.

=item Top-level C<redact_fields>

Root fields or dotted paths withheld from untrusted surfaces. An entry
withholds only the path it names: with C<buyer.email> listed, C<seller.email>
stays public, though both read the same column. To withhold a column on every
path that reaches it, list it in the C<redact_fields> of its own schema. A
dotted path names every association from the root and ends in a column of the relation it
reaches: C<buyer.email>, C<assignee.manager.name>. The id of a schema
(C<customers.email>), a shortened path, a synonym or a misspelling throws
C<invalid_domain> and names the entry, strict or not, because it would
withhold nothing. The short C<source.table> form and C<< Domain->new >> keep
no column metadata and refuse C<redact_fields>.

A true C<hidden>, C<internal> or C<redacted> mark in the domain's own C<columns>,
as in C<< columns => {'buyer.email' => {hidden => 1}} >>, withholds the path it is
under in the same way, and is refused under the same names and in the same forms.

=back

=head1 Selecto::Domain::Association

Association objects are returned by L</associations> and L</resolve>. Their
read-only accessors are C<name>, C<table>, C<fields>, C<associations>,
C<queryable>, C<owner_key>, C<related_key>, C<cardinality>, C<ownership>, C<join_type>,
C<join_mode>, C<join_strategy>, C<target_primary_key>, C<through>, C<where>,
C<conditions> (a copy, or undef), C<values>, C<value_fields>, C<display_field>, C<dimension_key>,
C<display_name>, C<display_fallback>, C<source_scope_key> and
C<target_scope_key>. C<target_primary_key> is a list of fields when the
target has a compound key.

=head1 ERRORS

C<invalid_domain> for malformed or inconsistent domains; C<unknown_domain_key>
for unknown keys in strict mode; C<unknown_field>,
C<unknown_association> and C<invalid_field> from path resolution;
C<invalid_domain_overlay> from composition; for unsafe domains the codes under
L</parse>. All are L<Selecto::Error> objects.

=head1 SEE ALSO

L<Selecto>, L<Selecto::Engine>, L<Selecto::Query>, L<Selecto::ValueExpression>,
L<Selecto::Domain::DSL>, L<Selecto::Domain::Registry>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
