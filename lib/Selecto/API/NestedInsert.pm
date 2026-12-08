package Selecto::API::NestedInsert;

# Owned nested inserts through the generic API write handler: which declared
# relationships a public insert may carry inside its assignments, and the
# request checks made before the core nested write (Selecto::Write::NestedGraph)
# compiles them. The core still governs every row it writes.

use 5.034;
use strict;
use warnings;

use Scalar::Util          qw(blessed);
use Hash::Util::FieldHash ();
use JSON::PP              ();
use Selecto::Error        ();

# Hard API ceilings, whatever the domain declares.
our $MAX_ITEMS         = 100;
our $MAX_CHILD_FIELDS  = 20;
our $MAX_RELATIONSHIPS = 8;

Hash::Util::FieldHash::fieldhash( my %ADMITTED );

sub _true {
    my ($value) = @_;
    return 0 unless defined $value;
    return $value ? 1 : 0 if blessed($value) && JSON::PP::is_bool($value);
    return !ref($value) && "$value" =~ /\A(?:1|true)\z/ ? 1 : 0;
}

sub _id {
    my ($value) = @_;
    return defined($value)
      && !ref($value)
      && "$value" =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/ ? 1 : 0;
}

sub _count {
    my ($value) = @_;
    return defined($value) && !ref($value) && "$value" =~ /\A[0-9]{1,9}\z/
      ? 0 + $value
      : undef;
}

sub _fail {
    my ( $issue, $message, %details ) = @_;
    Selecto::Error->throw( 'invalid_api_write', $message,
        { issue => $issue, %details } );
}

# {name => admission} for every relationship a public insert may carry. A
# relationship missing any condition is not listed: the handler then treats
# its name exactly as an unknown field.
sub admitted {
    my ( $class, $domain ) = @_;
    return $ADMITTED{$domain} if exists $ADMITTED{$domain};
    my $admitted = eval { _admitted($domain) } // {};
    $ADMITTED{$domain} = $admitted;
    return $admitted;
}

sub _admitted {
    my ($domain) = @_;
    my $contract = $domain->as_contract;
    my $writes   = ref($contract) eq 'HASH' ? $contract->{writes} : undef;
    return {}
      unless ref($writes) eq 'HASH'
      && ref( $writes->{relationships} ) eq 'HASH'
      && ref( $writes->{operations} ) eq 'HASH'
      && ref( $writes->{operations}{insert} ) eq 'HASH'
      && _true( $writes->{operations}{insert}{enabled} );

    # The core compiles the whole root contract before any relationship; a
    # contract it refuses admits nothing.
    require Selecto::Domain::WriteContract;
    Selecto::Domain::WriteContract->compile($contract);
    my $fields = $domain->fields;
    my $scope  = $domain->write_tenant_scope;
    my %root_tenant =
      map { defined($_) ? ( $_ => 1 ) : () } $domain->tenant_field,
      $scope ? $scope->{field} : undef;
    my %admitted;
    for my $name ( sort keys %{ $writes->{relationships} } ) {
        next if exists $fields->{$name};    # a root field is always a field
        my $info =
          eval { _relationship( $name, $writes->{relationships}{$name},
                \%root_tenant ) };
        $admitted{$name} = $info if $info;
    }
    return \%admitted;
}

sub _relationship {
    my ( $name, $spec, $root_tenant ) = @_;
    return undef unless _id($name) && ref($spec) eq 'HASH';
    return undef if _true( $spec->{host_persisted} );
    my $write = ref( $spec->{write} ) eq 'HASH' ? $spec->{write} : undef;
    return undef
      unless _true( $spec->{writable} )
      || _true( $spec->{enabled} );
    my $ownership = $spec->{ownership} // '';
    return undef unless $ownership eq 'owned' || $ownership eq 'composition';
    return undef unless ( $spec->{cardinality} // '' ) eq 'many';

    # Create permission, as the core reads it (insert means create).
    my $create = $write && _true( $write->{create} );
    $create ||= grep { defined($_) && !ref($_) && ( $_ eq 'insert' || $_ eq 'create' ) }
      @{ ref( $spec->{allowed_ops} ) eq 'ARRAY' ? $spec->{allowed_ops} : [] };
    return undef unless $create;

    # A client identity token and declared modes that are not a plain list
    # of new rows have no wire form here.
    return undef if defined $spec->{client_identity};
    if ( $write && defined $write->{modes} ) {
        return undef unless ref( $write->{modes} ) eq 'ARRAY';
        return undef
          unless grep { defined($_) && !ref($_) && /\A(?:append|append_only|full_set)\z/ }
          @{ $write->{modes} };
    }

    my ( $min, $max ) = (
        _count( ( $write // {} )->{min_items} // $spec->{min_items}
              // ( _true( $spec->{required} ) ? 1 : 0 ) ),
        _count( ( $write // {} )->{max_items} // $spec->{max_items} ),
    );
    return undef unless defined($min) && defined($max) && $max >= 1;
    $min = 1 if _true( $spec->{required} ) && $min < 1;
    return undef if $max < $min || $min > $MAX_ITEMS;
    $max = $MAX_ITEMS if $max > $MAX_ITEMS;

    my $child = $spec->{domain};
    return undef unless ref($child) eq 'HASH';
    my $source  = ref( $child->{source} ) eq 'HASH' ? $child->{source} : {};
    my $columns = ref( $source->{columns} ) eq 'HASH' ? $source->{columns} : {};
    my $cwrites = ref( $child->{writes} ) eq 'HASH' ? $child->{writes} : {};
    my $cfields = ref( $cwrites->{fields} ) eq 'HASH' ? $cwrites->{fields} : {};

    # A read-only child source (Selecto::Domain::readonly_flag, the
    # definition the scalar write uses) is never written through a
    # relationship. Any other readonly value than a JSON boolean is a
    # domain that does not load, so it is not admitted either.
    return undef
      if exists( $source->{readonly} )
      && ( Selecto::Domain::readonly_flag( $source->{readonly} )
        || ref( $source->{readonly} ) ne 'JSON::PP::Boolean' );
    return undef
      unless keys %$cfields
      && ref( $cwrites->{operations} ) eq 'HASH'
      && ref( $cwrites->{operations}{insert} ) eq 'HASH'
      && _true( $cwrites->{operations}{insert}{enabled} );
    require Selecto::Domain::WriteContract;
    Selecto::Domain::WriteContract->compile($child);

    my $child_key = $spec->{child_key} // $spec->{foreign_key};
    return undef unless _id($child_key) && exists $columns->{$child_key};
    my $identity = $spec->{identity_fields}
      // [ $source->{primary_key} // $child->{primary_key} // 'id' ];
    return undef unless ref($identity) eq 'ARRAY';
    my %identity = map { ( "$_" => 1 ) } grep { _id($_) } @$identity;

    # The child's tenant columns: its own declarations, and any root tenant
    # column it stores (the engine confines those to the root's tenant).
    # A child tenant scope binds from the trusted context unless its
    # satisfied_by leaves trusted_context out (the default includes it).
    require Selecto::Write::Scope;
    my $cscope = Selecto::Write::Scope->parse_tenant( $cwrites,
        tenant_field => $source->{tenant_field} );
    my $scope_field = $cscope ? $cscope->{field} : undef;
    my %tenant = map { _id($_) ? ( "$_" => 1 ) : () } $source->{tenant_field},
      $scope_field, grep { exists $columns->{$_} } keys %$root_tenant;
    my $bound_by_context =
      $cscope
      && ( !defined( $source->{tenant_field} )
        || $source->{tenant_field} eq $scope_field )
      && ( keys(%tenant) == 1 )
      && grep { $_ eq 'trusted_context' } @{ $cscope->{satisfied_by} };

    # A child with a tenant column the trusted context cannot bind (no
    # tenant write scope, or one this path cannot satisfy) refuses every
    # scalar insert whatever the request carries: that is a static failure,
    # so the relationship is not admitted and no child row can be written
    # with a NULL tenant.
    return undef if keys(%tenant) && !$bound_by_context;
    my %host_bound =
      ref( $cwrites->{host_bound_fields} ) eq 'HASH'
      ? map { ( $_ => 1 ) } keys %{ $cwrites->{host_bound_fields} }
      : ();

    # Every public child column is either writable here or refused as not
    # writable (403); a column that is not public answers like an unknown key.
    require Selecto::Write::Policy;
    my ( %writable, %server_managed, %public, @required );
    for my $field ( sort keys %$columns ) {
        my $fspec  = $cfields->{$field};
        my $column = $columns->{$field};
        next unless ref($column) eq 'HASH';
        next
          if $field eq $child_key
          || $tenant{$field}
          || $host_bound{$field}
          || $identity{$field};
        if ( ref($fspec) eq 'HASH' && _true( $fspec->{server_managed} ) ) {
            $server_managed{$field} = 1;
            next;
        }
        next
          if _true( $column->{internal} )
          || _true( $column->{hidden} )
          || _true( $column->{redacted} )
          || _redacted( $child, $field )
          || _redacted( $source, $field );
        $public{$field} = 1;
        next
          unless ref($fspec) eq 'HASH'
          && _true( $fspec->{insertable} )
          && !Selecto::Write::Policy->forbidden_for( $fspec, 'insert' );
        $writable{$field} = {
            type     => lc( $column->{type} // 'string' ),
            required => Selecto::Write::Policy->required_for( $fspec, 'insert' )
            ? 1
            : 0,
        };
    }
    return undef unless keys %writable;
    my %relationships =
      ref( $cwrites->{relationships} ) eq 'HASH'
      ? map { ( $_ => 1 ) } keys %{ $cwrites->{relationships} }
      : ();
    return {
        public           => \%public,
        relationships    => \%relationships,
        name             => $name,
        child            => $child,
        child_key        => $child_key,
        identity         => \%identity,
        tenant           => \%tenant,
        tenant_scoped    => keys(%tenant) ? 1 : 0,
        bound_by_context => $bound_by_context ? 1 : 0,
        host_bound       => \%host_bound,
        server_managed   => \%server_managed,
        fields           => \%writable,
        min_items        => $min,
        max_items        => $max,
    };
}

sub _redacted {
    my ( $spec, $name ) = @_;
    return 0
      unless ref($spec) eq 'HASH' && ref( $spec->{redact_fields} ) eq 'ARRAY';
    return scalar grep { defined($_) && !ref($_) && "$_" eq $name }
      @{ $spec->{redact_fields} };
}

# Refuses a nested request the contract does not admit and returns
# {relationship => [rows]} with every child value normalized as a root value.
sub admit {
    my ( $class, %args ) = @_;
    my ( $engine, $body, $params, $admitted, $keys ) =
      @args{qw(engine body params admitted keys)};
    my $assignments = $body->{assignments};
    _fail( 'nested_api_ceiling_exceeded',
        'a write may carry at most ' . $MAX_RELATIONSHIPS . ' relationships',
        maximum => $MAX_RELATIONSHIPS )
      if @$keys > $MAX_RELATIONSHIPS;
    for my $option (
        qw(filters returning conflict_target upsert_update_fields row_revision))
    {
        _fail( 'nested_member_unsupported',
            "a nested insert does not accept $option", field => $option )
          if exists $body->{$option};
    }
    _fail( 'nested_member_unsupported',
        'a nested insert expects exactly one root row',
        field => 'expected_count' )
      if exists( $body->{expected_count} )
      && !( defined( $body->{expected_count} )
        && !ref( $body->{expected_count} )
        && "$body->{expected_count}" eq '1' );
    _fail( 'nested_member_unsupported',
        'a nested insert does not accept If-Match', field => 'if_match' )
      if ref($params) eq 'HASH' && exists $params->{if_match};

    my $context = $engine->write_context;
    my %rows;
    for my $name (@$keys) {
        my $info  = $admitted->{$name};
        my $items = $assignments->{$name};
        _fail( 'nested_items_not_array',
            "relationship $name must be an array of objects", field => $name )
          unless ref($items) eq 'ARRAY';
        _fail( 'nested_items_below_minimum',
            "relationship $name needs at least $info->{min_items} items",
            field => $name, minimum => $info->{min_items} )
          if @$items < $info->{min_items};
        _fail( 'nested_api_ceiling_exceeded',
            "relationship $name accepts at most $MAX_ITEMS items",
            field => $name, maximum => $MAX_ITEMS )
          if @$items > $MAX_ITEMS;
        _fail( 'nested_items_above_maximum',
            "relationship $name accepts at most $info->{max_items} items",
            field => $name, maximum => $info->{max_items} )
          if @$items > $info->{max_items};

        # The child tenant comes only from the trusted context.
        Selecto::Error->throw(
            'missing_tenant_scope',
            "relationship $name needs a tenant from the trusted context",
            { field => $name }
          )
          if $info->{tenant_scoped} && !defined $context->{tenant_id};
        my @rows;
        for my $index ( 0 .. $#$items ) {
            push @rows, _row( $name, $info, $items->[$index], $index );
        }
        $rows{$name} = \@rows;
    }
    return \%rows;
}

sub _row {
    my ( $name, $info, $row, $index ) = @_;
    require Selecto::API::EngineHandler;
    my %where = ( field => $name, index => $index );
    _fail( 'nested_item_not_object', "each $name item must be an object",
        %where )
      unless ref($row) eq 'HASH';
    _fail( 'nested_api_ceiling_exceeded',
        "a $name item may carry at most $MAX_CHILD_FIELDS fields",
        %where, maximum => $MAX_CHILD_FIELDS )
      if keys(%$row) > $MAX_CHILD_FIELDS;
    my %values;
    for my $key ( sort keys %$row ) {
        my $value = $row->{$key};
        my %at    = ( %where, fields => ["$key"] );
        _fail( 'nested_parent_key_supplied',
            "the parent key of a $name item is set by the server", %at )
          if $key eq $info->{child_key};
        _fail( 'nested_tenant_field_supplied',
            "the tenant of a $name item comes from the trusted context", %at )
          if $info->{tenant}{$key};
        _fail( 'nested_host_bound_field',
            "a host-bound field cannot be assigned by a request", %at )
          if $info->{host_bound}{$key};
        _fail( 'nested_identity_supplied',
            "a $name item creates a new row and cannot name one", %at )
          if $info->{identity}{$key};
        _fail( 'nested_server_managed_field',
            "a server-managed field cannot be assigned by a request", %at )
          if $info->{server_managed}{$key};
        my $field = $info->{fields}{$key};
        _fail( 'nested_operation_marker',
            "a $name item carries values only", %at )
          if $key =~ /\A\$/;
        my $nested = ref($value) && !( blessed($value) && JSON::PP::is_bool($value) );
        _fail( 'nested_depth_exceeded',
            'nested writes allow one level of relationships', %at )
          if !$field
          && !$info->{public}{$key}
          && ( $info->{relationships}{$key} || $nested );
        _fail( 'nested_child_field_unknown',
            "a $name item names an unknown field", %at )
          unless $field || $info->{public}{$key};
        Selecto::Error->throw( 'operation_forbidden',
            "a $name item names a field it cannot insert",
            { issue => 'nested_child_field_not_writable', %at } )
          unless $field;
        _fail( 'nested_value_not_scalar',
            "a $name item value must be a JSON scalar", %at )
          if $nested;
        $values{$key} =
          Selecto::API::EngineHandler::_write_assignment_value( $value,
            "$name.$key", { type => $field->{type} } );
    }
    # As for the root row; the server fills the parent key and tenant.
    my @missing = sort grep {
        $info->{fields}{$_}{required}
          && Selecto::API::EngineHandler::_required_write_value_missing(
            \%values, $_ )
    } keys %{ $info->{fields} };
    Selecto::Error->throw(
        'missing_required_write_fields',
        "a $name item is missing required fields: " . join( ', ', @missing ),
        {
            issue          => 'nested_missing_required_write_fields',
            %where,
            operation      => 'insert',
            fields         => \@missing,
            missing_fields => \@missing
        }
    ) if @missing;
    return \%values;
}

# A tenant-scoped nested write must let the core guard every reference it
# can see: each assigned field the domain identifies as a reference (a
# declared foreign key or a direct to-one association key) needs a declared
# reference with a tenant field. A column the domain does not identify as a
# reference cannot be detected here.
sub check_references {
    my ( $class, %args ) = @_;
    my ( $engine, $domain, $admitted, $root, $rows ) =
      @args{qw(engine domain admitted root rows)};
    require Selecto::Engine;
    my $contract = $domain->as_contract;
    my $root_refs = Selecto::Engine::_contract_references($contract);
    my $scoped =
         defined( $engine->scope->{tenant} )
      || defined( $engine->_host_required_predicate )
      || $root_refs->{tenant_data}
      || grep { $admitted->{$_}{tenant_scoped} } keys %$rows;
    return unless $scoped;
    _references( $root_refs, $contract, [ keys %$root ], undef );
    for my $name ( sort keys %$rows ) {
        my $child = $admitted->{$name}{child};
        my %assigned = map { %$_ } @{ $rows->{$name} };
        _references( Selecto::Engine::_contract_references($child),
            $child, [ keys %assigned ], $name );
    }
}

sub _references {
    my ( $refs, $contract, $assigned, $relationship ) = @_;
    my %assigned = map { ( $_ => 1 ) } @$assigned;
    my $keys = $refs->{foreign_keys} // {};
    my %references = map { ( $_ => 1 ) } keys %$keys;
    for my $association ( @{ $refs->{associations} // [] } ) {
        my $field = $association->{owner_key};
        $references{$field} = 1
          if defined($field)
          && !ref($field)
          && $field ne ( $refs->{primary_key} // '' )
          && ( $association->{cardinality} // '' ) eq 'one'
          && !$association->{through}
          && !$association->{static}
          && !$association->{filtered};
    }
    for my $field ( sort grep { $assigned{$_} } keys %references ) {
        my $spec   = $keys->{$field};
        my $target = ref($spec) eq 'HASH' ? $spec->{references} : undef;
        next if ref($target) eq 'HASH' && _id( $target->{tenant_field} );
        _fail(
            'foreign_key_tenant_scope_undeclared',
            'a reference in a nested insert must declare the referenced tenant field',
            fields => ["$field"],
            ( defined($relationship) ? ( field => $relationship ) : () )
        );
    }
}

# The OpenAPI description of one admitted relationship's array.
sub schema {
    my ( $class, $info ) = @_;
    my %types = (
        integer   => 'integer', bigint => 'integer', smallint => 'integer',
        float     => 'number',  decimal => 'number', numeric => 'number',
        double    => 'number',  boolean => 'boolean',
    );
    my $fields = $info->{fields};
    my @required = sort grep { $fields->{$_}{required} } keys %$fields;
    return {
        type     => 'array',
        minItems => $info->{min_items},
        maxItems => $info->{max_items},
        'x-selecto-operations' => ['insert'],
        description =>
'Owned child rows created with the root row in one transaction. The server sets each row\'s parent key and tenant.',
        items => {
            type                 => 'object',
            additionalProperties => JSON::PP::false,
            maxProperties        => $MAX_CHILD_FIELDS,
            ( @required ? ( required => \@required ) : () ),
            properties => {
                map {
                    my $type = $types{ $fields->{$_}{type} } // 'string';
                    (
                        $_ => {
                            type => [ $type, 'null' ],
                            (
                                $fields->{$_}{type} eq 'date'
                                ? ( format => 'date' )
                                : ()
                            )
                        }
                    )
                } sort keys %$fields
            },
        },
    };
}

1;

__END__

=head1 NAME

Selecto::API::NestedInsert - owned child rows in a public API insert

=head1 DESCRIPTION

Internal to L<Selecto::API::EngineHandler>. See its "Owned nested inserts"
section for what a request may carry and the issue codes of each refusal.

=cut
