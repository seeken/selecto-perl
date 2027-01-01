package Selecto::API::NestedInsert;

# Owned nested writes through the generic API write handler: which declared
# relationships a public insert (an array of new rows) or update (an explicit
# {create, update, delete} delta) may carry inside its assignments, and the
# request checks made before the core nested write (Selecto::Write::NestedGraph)
# compiles them. The core still governs every row it writes.

use 5.034;
use strict;
use warnings;

use Scalar::Util           qw(blessed);
use Hash::Util::FieldHash  ();
use JSON::PP               ();
use Selecto::Error         ();
use Selecto::Write::Limits ();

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
    return
         defined($value)
      && !ref($value)
      && "$value" =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/ ? 1 : 0;
}

sub _count {
    my ($value) = @_;
    return
         defined($value)
      && !ref($value)
      && "$value" =~ /\A[0-9]{1,9}\z/
      ? 0 + $value
      : undef;
}

sub _fail {
    my ( $issue, $message, %details ) = @_;
    Selecto::Error->throw( 'invalid_api_write', $message,
        { issue => $issue, %details } );
}

# {name => admission} for every relationship a public insert (admits_insert)
# or update delta (admits_delta) may carry. A relationship missing any
# condition for both is not listed: the handler then treats its name exactly
# as an unknown field.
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
      && ref( $writes->{operations} ) eq 'HASH';
    my %root = map { ( $_ => _enabled( $writes, $_ ) ) } qw(insert update);
    return {} unless $root{insert} || $root{update};
    $root{primary_key} = $domain->primary_key;

    # The core compiles the whole root contract before any relationship; a
    # contract it refuses admits nothing.
    require Selecto::Domain::WriteContract;
    Selecto::Domain::WriteContract->compile($contract);
    my $fields = $domain->fields;
    my $scope  = $domain->_write_limit_scope;
    my %root_tenant =
      map { defined($_) ? ( $_ => 1 ) : () } $domain->tenant_field,
      $scope ? $scope->{field} : undef;
    my %admitted;
    for my $name ( sort keys %{ $writes->{relationships} } ) {
        next if exists $fields->{$name};    # a root field is always a field
        my $info = eval {
            _relationship( $name, $writes->{relationships}{$name},
                \%root_tenant, \%root );
        };
        $admitted{$name} = $info if $info;
    }
    return \%admitted;
}

sub _enabled {
    my ( $writes, $operation ) = @_;
    my $operations = $writes->{operations};
    return
         ref($operations) eq 'HASH'
      && ref( $operations->{$operation} ) eq 'HASH'
      && _true( $operations->{$operation}{enabled} ) ? 1 : 0;
}

sub _relationship {
    my ( $name, $spec, $root_tenant, $root ) = @_;
    return unless _id($name) && ref($spec) eq 'HASH';
    return if _true( $spec->{host_persisted} );
    my $write = ref( $spec->{write} ) eq 'HASH' ? $spec->{write} : undef;
    return
      unless Selecto::Write::Limits->writes_rows( $spec, \&_true );
    my $ownership = $spec->{ownership} // '';
    return unless $ownership eq 'owned' || $ownership eq 'composition';
    return unless ( $spec->{cardinality} // '' ) eq 'many';

    # Permissions, as the core reads them (insert means create).
    my %allowed = %{ Selecto::Write::Limits->row_operations( $spec, \&_true ) };

    # A client identity token and declared modes that are neither a plain list
    # of new rows (insert) nor a delta (update) have no wire form here. The
    # wire form of a delta has no conflict fields either, and it binds the
    # children to the root's primary key.
    return if defined $spec->{client_identity};
    my ( $insert, $delta ) = @{$root}{qw(insert update)};
    if ( $write && defined $write->{modes} ) {
        return unless ref( $write->{modes} ) eq 'ARRAY';
        my @modes = grep { defined($_) && !ref($_) } @{ $write->{modes} };
        $insert = 0
          unless grep { /\A(?:append|append_only|full_set)\z/ } @modes;
        $delta = 0 unless grep { $_ eq 'delta' } @modes;
    }
    $insert = 0 unless $allowed{create};
    $delta  = 0
      if exists( $spec->{conflict} )
      || !_id( $root->{primary_key} )
      || defined( $spec->{parent_key} )
      && $spec->{parent_key} ne $root->{primary_key};
    return unless $insert || $delta;

    my ( $min, $max ) = (
        _count( ( $write // {} )->{min_items} // $spec->{min_items} // 0 ),
        _count( ( $write // {} )->{max_items} // $spec->{max_items} ),
    );
    return unless defined($min) && defined($max) && $max >= 1;
    require Selecto::Write::Policy;
    $min = 1
      if Selecto::Write::Policy->relationship_required($spec) && $min < 1;
    return            if $max < $min || $min > $MAX_ITEMS;
    $max = $MAX_ITEMS if $max > $MAX_ITEMS;

    my $child = $spec->{domain};
    return unless ref($child) eq 'HASH';
    my $source  = ref( $child->{source} ) eq 'HASH'   ? $child->{source}   : {};
    my $columns = ref( $source->{columns} ) eq 'HASH' ? $source->{columns} : {};
    my $cwrites = ref( $child->{writes} ) eq 'HASH'   ? $child->{writes}   : {};
    my $cfields = ref( $cwrites->{fields} ) eq 'HASH' ? $cwrites->{fields} : {};

    # A read-only child source (Selecto::Domain::readonly_flag, the
    # definition the scalar write uses) is never written through a
    # relationship. Any other readonly value than a JSON boolean is a
    # domain that does not load, so it is not admitted either.
    return
      if (
        exists( $source->{readonly} )
        && ( Selecto::Domain::readonly_flag( $source->{readonly} )
            || ref( $source->{readonly} ) ne 'JSON::PP::Boolean' )
      )
      || ( defined( $source->{source_kind} )
        && !ref( $source->{source_kind} )
        && $source->{source_kind} =~ /\A(?:view|materialized_view)\z/ );
    my %can = (
        create => $allowed{create}
          && keys(%$cfields)
          && _enabled( $cwrites, 'insert' ),
        update => $allowed{update}
          && keys(%$cfields)
          && _enabled( $cwrites, 'update' ),
        delete => $allowed{delete} && _enabled( $cwrites, 'delete' ),
    );
    return unless grep { $_ } values %can;
    require Selecto::Domain::WriteContract;
    Selecto::Domain::WriteContract->compile($child);

    my $child_key = $spec->{child_key} // $spec->{foreign_key};
    return unless _id($child_key) && exists $columns->{$child_key};
    my $identity = $spec->{identity_fields}
      // [ $source->{primary_key} // $child->{primary_key} // 'id' ];
    return unless ref($identity) eq 'ARRAY';
    my %identity = map { ( "$_" => 1 ) } grep { _id($_) } @$identity;

    # The child's tenant columns: its own declarations, and any root tenant
    # column it stores (the engine confines those to the root's tenant).
    # A child tenant scope binds from the trusted context unless its
    # satisfied_by leaves trusted_context out (the default includes it).
    require Selecto::Write::Scope;
    my $cscope = Selecto::Write::Limits->tenant_scope( $cwrites,
        tenant_field => $source->{tenant_field} );
    my $scope_field = $cscope ? $cscope->{field} : undef;
    my %tenant = map { _id($_) ? ( "$_" => 1 ) : () } $source->{tenant_field},
      $scope_field, grep { exists $columns->{$_} } keys %$root_tenant;
    my $bound_by_context = $cscope
      && (
        !defined( $source->{tenant_field} )
        || $source->{tenant_field} eq $scope_field
        ? keys(%tenant) == 1

      # Two columns, the same two as the root's: the context's tenant is that of
      # the source, and its required filters give the other.
        : keys(%tenant) == 2
        && keys(%$root_tenant) == 2
        && !grep { !$root_tenant->{$_} || !exists $columns->{$_} } keys %tenant
      )
      && grep { $_ eq 'trusted_context' } @{ $cscope->{satisfied_by} };

    # A child with a tenant column the trusted context cannot bind (no
    # tenant write scope, or one this path cannot satisfy) refuses every
    # scalar insert whatever the request carries: that is a static failure,
    # so the relationship is not admitted and no child row can be written
    # with a NULL tenant.
    return if keys(%tenant) && !$bound_by_context;
    my %host_bound =
      ref( $cwrites->{host_bound_fields} ) eq 'HASH'
      ? map { ( $_ => 1 ) } keys %{ $cwrites->{host_bound_fields} }
      : ();

    # Every public child column is either writable here or refused as not
    # writable (403); a column that is not public answers like an unknown key.
    my ( %writable, %updatable, %server_managed, %public );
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
          || Selecto::Domain::_own_marks( $child, $field )
          || _redacted( $child,  $field )
          || _redacted( $source, $field );
        $public{$field} = 1;
        next unless ref($fspec) eq 'HASH';
        for my $grant (
            [ insert => 'insertable', \%writable ],
            [ update => 'updatable',  \%updatable ]
          )
        {
            my ( $operation, $flag, $into ) = @$grant;
            next
              if !_true( $fspec->{$flag} )
              || $operation eq 'update' && _true( $fspec->{immutable} )
              || Selecto::Write::Policy->forbidden_for( $fspec, $operation )
              || !Selecto::Write::Limits->field_allowed( $cwrites, $columns,
                $operation, $field );
            $into->{$field} = {
                type     => lc( $column->{type} // 'string' ),
                required =>
                  Selecto::Write::Policy->required_for( $fspec, $operation )
                ? 1
                : 0,
            };
        }
    }
    $can{create} = 0 unless keys %writable;
    $can{update} = 0 unless keys %updatable;

    # An update or delete names its row by every identity field, so each must
    # be a public column that the server does not set.
    my %identity_types;
    my $addressable = @$identity ? 1 : 0;
    for my $field (@$identity) {
        my $column = _id($field) ? $columns->{$field} : undef;
        $addressable = 0
          if ref($column) ne 'HASH'
          || exists $identity_types{$field}
          || $field eq $child_key
          || $tenant{$field}
          || $host_bound{$field}
          || _true( $column->{internal} )
          || _true( $column->{hidden} )
          || _true( $column->{redacted} )
          || Selecto::Domain::_own_marks( $child, $field )
          || _redacted( $child,  $field )
          || _redacted( $source, $field );
        last unless $addressable;
        $identity_types{$field} = lc( $column->{type} // 'string' );
    }
    @can{qw(update delete)} = ( 0, 0 ) unless $addressable;
    $insert                 = 0        unless $can{create};
    $delta                  = 0        unless $can{update} || $can{delete};
    return unless $insert || $delta;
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
        tenant_scoped    => keys(%tenant)     ? 1 : 0,
        bound_by_context => $bound_by_context ? 1 : 0,
        host_bound       => \%host_bound,
        server_managed   => \%server_managed,
        fields           => \%writable,
        update_fields    => \%updatable,
        identity_fields  => $addressable ? [ map { "$_" } @$identity ] : [],
        identity_types   => \%identity_types,
        admits_insert    => $insert ? 1 : 0,
        admits_delta     => $delta  ? 1 : 0,
        delta_operations =>
          { map { ( $_ => $delta && $can{$_} ? 1 : 0 ) } keys %can },
        min_items => $min,
        max_items => $max,
    };
}

sub _redacted {
    my ( $spec, $name ) = @_;
    return 0
      unless ref($spec) eq 'HASH' && ref( $spec->{redact_fields} ) eq 'ARRAY';
    return
      scalar grep { defined($_) && !ref($_) && "$_" eq $name }
      @{ $spec->{redact_fields} };
}

# Refuses a nested request the contract does not admit and returns
# {relationship => [rows]} with every child value normalized as a root value.
sub admit {
    my ( $class, %args ) = @_;
    my ( $engine, $body, $params, $admitted, $keys ) =
      @args{qw(engine body params admitted keys)};
    my $assignments = $body->{assignments};
    for my $name (@$keys) {
        _operation_not_allowed( $name, 'create' )
          unless $admitted->{$name}{admits_insert};
    }
    _members( 'insert', $body, $keys,
        qw(filters returning conflict_target upsert_update_fields row_revision)
    );
    _fail(
        'nested_member_unsupported',
        'a nested insert does not accept If-Match',
        field => 'if_match'
    ) if ref($params) eq 'HASH' && exists $params->{if_match};

    my $context = $engine->write_context;
    my %rows;
    for my $name (@$keys) {
        my $info  = $admitted->{$name};
        my $items = $assignments->{$name};
        _fail(
            'nested_items_not_array',
            "relationship $name must be an array of objects",
            field => $name
        ) unless ref($items) eq 'ARRAY';
        _fail(
            'nested_items_below_minimum',
            "relationship $name needs at least $info->{min_items} items",
            field   => $name,
            minimum => $info->{min_items}
        ) if @$items < $info->{min_items};
        _fail(
            'nested_api_ceiling_exceeded',
            "relationship $name accepts at most $MAX_ITEMS items",
            field   => $name,
            maximum => $MAX_ITEMS
        ) if @$items > $MAX_ITEMS;
        _fail(
            'nested_items_above_maximum',
            "relationship $name accepts at most $info->{max_items} items",
            field   => $name,
            maximum => $info->{max_items}
        ) if @$items > $info->{max_items};

        _tenant( $name, $info, $context );
        my @rows;
        for my $index ( 0 .. $#$items ) {
            push @rows, _row( $name, $info, $items->[$index], $index );
        }
        $rows{$name} = \@rows;
    }
    return \%rows;
}

# The members of the write body a nested request may not carry, and the
# number of relationships it may.
sub _members {
    my ( $operation, $body, $keys, @refused ) = @_;
    _fail(
        'nested_api_ceiling_exceeded',
        'a write may carry at most ' . $MAX_RELATIONSHIPS . ' relationships',
        maximum => $MAX_RELATIONSHIPS
    ) if @$keys > $MAX_RELATIONSHIPS;
    for my $option (@refused) {
        _fail(
            'nested_member_unsupported',
            "a nested $operation does not accept $option",
            field => $option
        ) if exists $body->{$option};
    }
    _fail(
        'nested_member_unsupported',
        "a nested $operation expects exactly one root row",
        field => 'expected_count'
      )
      if exists( $body->{expected_count} )
      && !( defined( $body->{expected_count} )
        && !ref( $body->{expected_count} )
        && "$body->{expected_count}" eq '1' );
    return;
}

# The child tenant comes only from the trusted context.
sub _tenant {
    my ( $name, $info, $context ) = @_;
    Selecto::Error->throw(
        'missing_tenant_scope',
        "relationship $name needs a tenant from the trusted context",
        { field => $name }
    ) if $info->{tenant_scoped} && !defined $context->{tenant_id};
    return;
}

sub _operation_not_allowed {
    my ( $name, $operation ) = @_;
    Selecto::Error->throw(
        'write_operation_not_enabled',
        "relationship $name does not allow $operation",
        {
            issue     => 'nested_delta_op_not_allowed',
            field     => $name,
            operation => $operation
        }
    );
}

# Refuses a nested update the contract does not admit and returns
# {relationship => {create => [rows], update => [rows], delete => [rows]}}
# with every value normalized as a root value and absent operations empty.
# Rows the request does not name are never touched, so a bare array (which
# could be read as the whole new collection) is always refused.
sub admit_delta {
    my ( $class, %args ) = @_;
    my ( $engine, $body, $admitted, $keys ) =
      @args{qw(engine body admitted keys)};
    my @insert_only = grep { !$admitted->{$_}{admits_delta} } @$keys;
    _fail(
        'nested_operation_not_insert',
        'relationships can be written only by insert',
        fields => \@insert_only
    ) if @insert_only;
    _members( 'update', $body, $keys,
        qw(returning conflict_target upsert_update_fields) );
    my $context = $engine->write_context;
    return {
        map {
            (
                $_ => _delta(
                    $_, $admitted->{$_}, $body->{assignments}{$_}, $context
                )
            )
        } @$keys
    };
}

sub _delta {
    my ( $name, $info, $delta, $context ) = @_;
    _fail(
        'nested_delta_not_object',
        "relationship $name must be a {create, update, delete} object",
        field => $name
    ) unless ref($delta) eq 'HASH';
    my @operations = qw(create update delete);
    my %known      = map       { ( $_ => 1 ) } @operations;
    my @unknown    = sort grep { !$known{$_} } keys %$delta;
    _fail(
        'nested_delta_unknown_op',
        "relationship $name accepts only create, update and delete",
        field  => $name,
        fields => \@unknown
    ) if @unknown;
    my $total = 0;
    my %items;

    for my $operation (@operations) {
        my $items = exists( $delta->{$operation} ) ? $delta->{$operation} : [];
        _fail(
            'nested_items_not_array',
            "$name $operation must be an array of objects",
            field     => $name,
            operation => $operation
        ) unless ref($items) eq 'ARRAY';
        $items{$operation} = $items;
        $total += @$items;
    }
    for my $operation (@operations) {
        _operation_not_allowed( $name, $operation )
          if @{ $items{$operation} } && !$info->{delta_operations}{$operation};
    }
    _fail(
        'nested_delta_empty',
        "relationship $name names no change",
        field => $name
    ) unless $total;
    _fail(
        'nested_items_above_maximum',
        "relationship $name accepts at most $info->{max_items} items",
        field   => $name,
        maximum => $info->{max_items}
    ) if $total > $info->{max_items};
    _tenant( $name, $info, $context );
    my ( %rows, %seen );
    for my $operation (@operations) {
        my @rows;
        for my $index ( 0 .. $#{ $items{$operation} } ) {
            my $item = $items{$operation}[$index];
            push @rows,
              $operation eq 'create'
              ? _row( $name, $info, $item, $index, 'create' )
              : _stored_row( $name, $info, $item, $index, $operation, \%seen );
        }
        $rows{$operation} = \@rows;
    }
    return \%rows;
}

# One item that names a stored row: its whole identity, and for an update at
# least one field to change.
sub _stored_row {
    my ( $name, $info, $row, $index, $operation, $seen ) = @_;
    require Selecto::API::EngineHandler;
    my %where = ( field => $name, index => $index, operation => $operation );
    _item( $name, $row, %where );
    my ( %identity, @token );
    for my $field ( @{ $info->{identity_fields} } ) {
        my $value = $row->{$field};
        my %at    = ( %where, fields => [$field] );
        _fail( 'nested_identity_missing',
            "a $name $operation item must name its row by $field", %at )
          unless defined $value;
        _fail( 'nested_value_not_scalar',
            "a $name item value must be a JSON scalar", %at )
          if ref($value) && !( blessed($value) && JSON::PP::is_bool($value) );
        my $type = $info->{identity_types}{$field};
        $value =
          Selecto::API::EngineHandler::_write_assignment_value( $value,
            "$name.$field", { type => $type } );
        $identity{$field} = $value;

        # 10, "10" and "010" name one integer key.
        my $text = "$value";
        $text = ( $1 eq '-' && $2 ne '0' ? '-' : '' ) . $2
          if $type =~ /\A(?:integer|bigint|smallint)\z/
          && $text =~ /\A([+-]?)0*([0-9]+)\z/;
        push @token, $text;
    }
    _fail( 'nested_duplicate_identity',
        "relationship $name changes one row more than once", %where )
      if $seen->{ JSON::PP->new->encode( \@token ) }++;
    my @other = sort grep { !exists $identity{$_} } keys %$row;
    if ( $operation eq 'delete' ) {
        _fail( 'nested_delete_extra_fields',
            "a $name delete item names its row only",
            %where, fields => \@other )
          if @other;
        return \%identity;
    }
    _fail( 'nested_update_empty', "a $name update item changes no field",
        %where )
      unless @other;
    my $values = _row( $name, $info, { map { ( $_ => $row->{$_} ) } @other },
        $index, 'update' );
    return { %$values, %identity };
}

sub _item {
    my ( $name, $row, %where ) = @_;
    _fail( 'nested_item_not_object', "each $name item must be an object",
        %where )
      unless ref($row) eq 'HASH';
    _fail( 'nested_api_ceiling_exceeded',
        "a $name item may carry at most $MAX_CHILD_FIELDS fields",
        %where, maximum => $MAX_CHILD_FIELDS )
      if keys(%$row) > $MAX_CHILD_FIELDS;
    return;
}

# The values of one row, checked against the fields it may insert, or for an
# update item (without its identity) the fields it may change. $operation is
# the delta operation; a row of a nested insert has none.
sub _row {
    my ( $name, $info, $row, $index, $operation ) = @_;
    require Selecto::API::EngineHandler;
    my %where = (
        field => $name,
        index => $index,
        defined($operation) ? ( operation => $operation ) : ()
    );
    my $update  = defined($operation) && $operation eq 'update';
    my $allowed = $info->{ $update ? 'update_fields' : 'fields' };
    my $write   = $update ? 'update' : 'insert';
    _item( $name, $row, %where );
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
          if !$update && $info->{identity}{$key};
        _fail( 'nested_server_managed_field',
            "a server-managed field cannot be assigned by a request", %at )
          if $info->{server_managed}{$key};
        my $field = $allowed->{$key};
        _fail( 'nested_operation_marker',
            "a $name item carries values only", %at )
          if $key =~ /\A\$/;
        my $nested =
          ref($value) && !( blessed($value) && JSON::PP::is_bool($value) );
        _fail( 'nested_depth_exceeded',
            'nested writes allow one level of relationships', %at )
          if !$field
          && !$info->{public}{$key}
          && ( $info->{relationships}{$key} || $nested );
        _fail( 'nested_child_field_unknown',
            "a $name item names an unknown field", %at )
          unless $field || $info->{public}{$key};
        Selecto::Error->throw(
            'operation_forbidden',
            "a $name item names a field it cannot $write",
            { issue => 'nested_child_field_not_writable', %at }
        ) unless $field;
        _fail( 'nested_value_not_scalar',
            "a $name item value must be a JSON scalar", %at )
          if $nested;
        $values{$key} =
          Selecto::API::EngineHandler::_write_assignment_value( $value,
            "$name.$key", { type => $field->{type} } );
    }

    # As for the root row; the server fills the parent key and tenant.
    my @missing = sort grep {
        $allowed->{$_}{required}
          && Selecto::API::EngineHandler::_required_write_value_missing(
            \%values, $_ )
    } keys %$allowed;
    Selecto::Error->throw(
        'missing_required_write_fields',
        "a $name item is missing required fields: " . join( ', ', @missing ),
        {
            issue => 'nested_missing_required_write_fields',
            %where,
            operation      => $write,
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
    my $contract  = $domain->as_contract;
    my $root_refs = Selecto::Engine::_contract_references($contract);
    my $scoped =
         defined( $engine->scope->{tenant} )
      || defined( $engine->_host_required_predicate )
      || $root_refs->{tenant_data}
      || grep { $admitted->{$_}{tenant_scoped} } keys %$rows;
    return unless $scoped;
    _references( $root_refs, $contract, [ keys %$root ], undef );

    for my $name ( sort keys %$rows ) {
        my $child    = $admitted->{$name}{child};
        my %assigned = map { %$_ } @{ $rows->{$name} };
        _references( Selecto::Engine::_contract_references($child),
            $child, [ keys %assigned ], $name );
    }
}

sub _references {
    my ( $refs, $contract, $assigned, $relationship ) = @_;
    my %assigned   = map { ( $_ => 1 ) } @$assigned;
    my $keys       = $refs->{foreign_keys} // {};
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

# The OpenAPI description of one admitted relationship: the array an insert
# takes, the delta object an update takes, or either.
sub schema {
    my ( $class, $info ) = @_;
    my $insert = {
        type        => 'array',
        minItems    => $info->{min_items},
        maxItems    => $info->{max_items},
        description =>
'Owned child rows created with the root row in one transaction. The server sets each row\'s parent key and tenant.',
        items => _item_schema( $info->{fields} ),
    };
    return { %$insert, 'x-selecto-operations' => ['insert'] }
      unless $info->{admits_delta};
    my @operations =
      grep { $info->{delta_operations}{$_} } qw(create update delete);
    my %identity = map { ( $_ => { type => $info->{identity_types}{$_} } ) }
      @{ $info->{identity_fields} };
    my %items = (
        create => sub { _item_schema( $info->{fields} ) },
        update => sub {
            my $item = _item_schema( $info->{update_fields}, \%identity );
            $item->{minProperties} = 1 + keys %identity;
            return $item;
        },
        delete => sub { _item_schema( {}, \%identity ) },
    );
    my $delta = {
        type                 => 'object',
        additionalProperties => JSON::PP::false,
        minProperties        => 1,
        description          =>
"Explicit changes to the root row's owned child rows, in one transaction with it: at least one and at most $info->{max_items} items in all. Rows not named are left as they are.",
        properties => {
            map {
                (
                    $_ => {
                        type     => 'array',
                        maxItems => $info->{max_items},
                        items    => $items{$_}->(),
                    }
                )
            } @operations
        },
        'x-selecto-delta-operations' => \@operations,
    };
    return { %$delta, 'x-selecto-operations' => ['update'] }
      unless $info->{admits_insert};
    return {
        oneOf                        => [ $insert,  $delta ],
        'x-selecto-operations'       => [ 'insert', 'update' ],
        'x-selecto-delta-operations' => [@operations],
    };
}

# An item's object schema: nullable values, and the identity fields that must
# name its row.
sub _item_schema {
    my ( $fields, $identity ) = @_;
    my %types = (
        integer  => 'integer',
        bigint   => 'integer',
        smallint => 'integer',
        float    => 'number',
        decimal  => 'number',
        numeric  => 'number',
        double   => 'number',
        boolean  => 'boolean',
    );
    my $value = sub {
        my ( $declared, $nullable ) = @_;
        my $type = $types{$declared} // 'string';
        return {
            type => $nullable ? [ $type, 'null' ] : $type,
            ( $declared eq 'date' ? ( format => 'date' ) : () )
        };
    };
    $identity //= {};
    my @required = sort keys(%$identity),
      grep { $fields->{$_}{required} } keys %$fields;
    return {
        type                 => 'object',
        additionalProperties => JSON::PP::false,
        maxProperties        => $MAX_CHILD_FIELDS,
        ( @required ? ( required => \@required ) : () ),
        properties => {
            (
                map { ( $_ => $value->( $fields->{$_}{type}, 1 ) ) }
                  keys %$fields
            ),
            (
                map { ( $_ => $value->( $identity->{$_}{type}, 0 ) ) }
                  keys %$identity
            ),
        },
    };
}

1;

__END__

=head1 NAME

Selecto::API::NestedInsert - owned child rows in a public API insert or update

=head1 DESCRIPTION

Internal to L<Selecto::API::EngineHandler>. See its "Owned nested inserts"
and "Owned nested update deltas" sections for what a request may carry and
the issue codes of each refusal.

=cut
