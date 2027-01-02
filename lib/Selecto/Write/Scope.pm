package Selecto::Write::Scope;

use 5.034;
use strict;
use warnings;
use JSON::PP                       ();
use Scalar::Util                   qw(blessed);
use Selecto::Error                 ();
use Selecto::Identifier            ();
use Selecto::Expression            ();
use Selecto::Validation::Collector ();

# Canonical write scope: writes.scope.tenant.
#
#   writes => {scope => {tenant => {
#       required => 1,                      # optional; only true is accepted
#       field => 'site_id',                 # defaults to source.tenant_field
#       satisfied_by => ['trusted_context'],
#   }}}
#
# The declaration is enforced data. When a domain declares it, every governed
# mutation of that domain requires a trusted tenant supplied by the host
# (Selecto::Engine->new(scope => {tenant => ...})), never by the caller.
# When the field is the domain's source.tenant_field (or the domain has
# none) the engine applies the rules below with apply. On a two-column
# domain  the engine tenant binds source.tenant_field instead
# (Selecto::Engine::_apply_write_tenant) and this field is pinned only by
# host or required conjuncts, never bound to the trusted tenant:
#
# - update and delete gain `field = trusted` in their scope predicate;
# - insert and upsert are assigned the trusted tenant;
# - any caller-authored tenant comparison or assignment must name the same
#   tenant, or the write fails with tenant_mismatch;
# - upsert must resolve conflicts on a target that includes the tenant field,
#   so the conflict row always belongs to the trusted tenant.
#
# The Elixir implementation also honors prefix, filter, and payload sources.
# Perl accepts those names in a contract but satisfies scope from the trusted
# context only; a domain that omits trusted_context cannot be written here.

my %SCOPE_KEYS = map { $_ => 1 } qw(tenant may_leave shared);
my %TENANT_KEYS =
  map { $_ => 1 } qw(required field tenant_field satisfied_by sources);
my %SOURCES         = map { $_ => 1 } qw(trusted_context prefix filter payload);
my @DEFAULT_SOURCES = qw(trusted_context prefix);
my $IDENTIFIER      = qr/\A[A-Za-z_][A-Za-z0-9_]*\z/;

sub _is_extra_scope {
    my ( $scope, $key ) = @_;
    return 0 unless defined($key) && $key =~ $IDENTIFIER;
    my $entry = $scope->{$key};
    return ref($entry) eq 'HASH'
      && defined( $entry->{field} )
      && !ref( $entry->{field} )
      && $entry->{field} =~ $IDENTIFIER;
}

sub validate_publication_keys {
    my ( $class, $writes ) = @_;
    return unless ref($writes) eq 'HASH' && ref($writes->{scope}) eq 'HASH';
    my $scope = $writes->{scope};
    my @unknown = sort grep { !$SCOPE_KEYS{$_} && !_is_extra_scope( $scope, $_ ) } keys %$scope;
    _invalid( 'writes.scope contains unsupported keys', { keys => \@unknown } ) if @unknown;
    my $tenant = $scope->{tenant};
    return unless ref($tenant) eq 'HASH';
    @unknown = sort grep { !$TENANT_KEYS{$_} } keys %$tenant;
    _invalid( 'writes.scope.tenant contains unsupported keys', { keys => \@unknown } ) if @unknown;
}

sub _unknown {
    my ( $at, @keys ) = @_;

    # The check of a document names such a key itself.
    return if !@keys || Selecto::Validation::Collector->current;
    my @path = ( 'writes', @$at );
    return Selecto::Error->throw(
        'unknown_domain_key',
        join( '.', @path )
          . ' contains keys that are not known: '
          . join( ', ', @keys ),
        { path => [ @path, $keys[0] ], keys => \@keys }
    );
}

# Returns the normalized tenant scope {field, satisfied_by} or undef.
# $fields is a hash of declared root fields when known.
sub parse_tenant {
    my ( $class, $writes, %args ) = @_;
    return undef unless ref($writes) eq 'HASH' && defined( $writes->{scope} );
    my $scope = $writes->{scope};
    _invalid('writes.scope must be an object') unless ref($scope) eq 'HASH';
    my @unknown = sort grep { !$SCOPE_KEYS{$_} && !/\Ax-/ && !_is_extra_scope( $scope, $_ ) } keys %$scope;
    _unknown( ['scope'], @unknown );
    my $tenant = $scope->{tenant};
    return undef unless defined $tenant;
    _invalid('writes.scope.tenant must be an object')
      unless ref($tenant) eq 'HASH';
    @unknown = sort grep { !$TENANT_KEYS{$_} && !/\Ax-/ } keys %$tenant;
    _unknown( [qw(scope tenant)], @unknown );

    if ( exists $tenant->{required} ) {
        my $required = $tenant->{required};
        _invalid(
'writes.scope.tenant.required must be true; a domain without tenant scope omits writes.scope.tenant'
          )
          unless defined($required)
          && ( JSON::PP::is_bool($required) ? $required : !ref($required)
            && "$required" eq '1' );
    }

    my $field = $tenant->{field} // $tenant->{tenant_field}
      // $args{tenant_field};
    _invalid('writes.scope.tenant.field must name a root field')
      unless defined($field) && !ref($field) && "$field" =~ $IDENTIFIER;
    $field = "$field";
    Selecto::Error->throw(
        'invalid_tenant_field',
"writes.scope.tenant.field names the tenant column $field, which the table does not list."
          . ' Add '
          . (
            defined $args{tenant_field}
            ? ''
            : "\"tenant_field\": \"$field\" to source and "
          )
          . "the column \"$field\" to source.columns",
        { field => $field, path => [qw(writes scope tenant field)] }
    ) if ref( $args{fields} ) eq 'HASH' && !exists( $args{fields}{$field} );

    my $sources = $tenant->{satisfied_by} // $tenant->{sources}
      // [@DEFAULT_SOURCES];
    _invalid('writes.scope.tenant.satisfied_by must be a non-empty list')
      unless ref($sources) eq 'ARRAY' && @$sources;
    my ( %seen, @normalized );
    for my $source (@$sources) {
        _invalid(
            'writes.scope.tenant.satisfied_by contains an unknown source',
            { source => defined($source) && !ref($source) ? "$source" : undef }
        ) unless defined($source) && !ref($source) && $SOURCES{"$source"};
        push @normalized, "$source" unless $seen{"$source"}++;
    }
    return { field => $field, satisfied_by => \@normalized };
}

# The fields of writes.scope.may_leave: a required condition of the host that
# reads only these chooses the rows of an update and does not hold them
# afterwards. Nothing where the domain has none.
sub parse_may_leave {
    my ( $class, $writes, %args ) = @_;
    my $scope = ref($writes) eq 'HASH' ? $writes->{scope} : undef;
    return unless ref($scope) eq 'HASH' && exists $scope->{may_leave};
    my $fields = $scope->{may_leave};
    _invalid('writes.scope.may_leave must be a non-empty list of root fields')
      unless ref($fields) eq 'ARRAY' && @$fields;
    my %tenant = map { ( $_ => 1 ) } grep { defined } @{ $args{tenant_fields} };
    my %seen;
    for my $field (@$fields) {
        _invalid('writes.scope.may_leave must name declared root fields')
          unless defined($field) && !ref($field) && "$field" =~ $IDENTIFIER;
        my %where = ( field => "$field" );
        _invalid( 'writes.scope.may_leave must name declared root fields',
            \%where )
          unless exists $args{fields}{$field};
        _invalid( 'writes.scope.may_leave names a field twice', \%where )
          if $seen{$field}++;
        _invalid(
'writes.scope.may_leave cannot name a tenant field: a row never leaves its tenant',
            \%where
        ) if $tenant{$field};
    }
    return [ map { "$_" } @$fields ];
}

# True where writes.scope.shared says that all tenants share the table, which has
# no tenant column then. Only the domain can say it.
sub parse_shared {
    my ( $class, $writes, %args ) = @_;
    my $scope = ref($writes) eq 'HASH' ? $writes->{scope} : undef;
    return 0 unless ref($scope) eq 'HASH' && exists $scope->{shared};
    _invalid('writes.scope.shared must be true, or left out')
      unless JSON::PP::is_bool( $scope->{shared} ) && $scope->{shared};
    refuse_shared( $args{tenant} ) if defined $args{tenant};
    return 1;
}

sub refuse_shared {
    my ($tenant) = @_;
    return _invalid(
            "writes.scope.shared cannot stand beside $tenant: a table that all"
          . ' tenants share has no tenant' );
}

# A table that one part of a loaded domain marks as shared has no tenant column in
# another. $contract is the schema 1 form with its nested domains; %at adds
# tables whose tenant column is declared outside it, with the place. The marked
# table has a bare name, which may mean the table of any schema (see
# Selecto::Identifier::same_table).
sub check_shared_tables {
    my ( $class, $contract, %at ) = @_;
    my %shared;
    my @domains = _domains($contract);
    for my $entry (@domains) {
        my ( $domain, $path ) = @$entry;
        my ( $source, $writes ) =
          map { _hash( $domain->{$_} ) } qw(source writes);
        my $table = _name( $source->{source_table} );
        $shared{ Selecto::Identifier::bare_table($table) } //=
          [ @$path, qw(writes scope shared) ]
          if defined($table) && _hash( $writes->{scope} )->{shared};
    }
    return unless %shared;
    my $declared = sub {
        my ( $table, $field, @place ) = @_;
        return unless defined _name($table) && defined _name($field);
        my $mark = $shared{ Selecto::Identifier::bare_table($table) } // return;
        _refuse_shared_table( $table, $mark, \@place );
    };
    $declared->( $_, 'tenant', $at{$_} ) for sort keys %at;
    for my $entry (@domains) {
        my ( $domain, $path ) = @$entry;
        my ( $source, $schemas, $writes ) =
          map { _hash( $domain->{$_} ) } qw(source schemas writes);
        my $tenant = _hash( _hash( $writes->{scope} )->{tenant} );
        my $scoped = $tenant->{field} // $tenant->{tenant_field};
        $declared->(
            $source->{source_table},
            $scoped, @$path, qw(writes scope tenant)
        );
        my $keys = _hash( _hash( $writes->{constraints} )->{foreign_keys} );
        for my $field ( sort keys %$keys ) {
            my $target = _hash( _hash( $keys->{$field} )->{references} );
            $declared->(
                $target->{relation}, $target->{tenant_field},
                @$path,              qw(writes constraints foreign_keys),
                $field,              qw(references tenant_field)
            );
        }
        for my $relation (
            [ $source, 'source' ],
            map { [ _hash( $schemas->{$_} ), 'schemas', $_ ] }
            sort keys %$schemas
          )
        {
            my ( $from, @place ) =
              ( $relation->[0], @$path, @{$relation}[ 1 .. $#$relation ] );
            $declared->(
                $from->{source_table}, $from->{tenant_field}, @place,
                'tenant_field'
            );

         # A pair of scope keys names a tenant column where its other side does.
            my $edges = _hash( $from->{associations} );
            for my $name ( sort keys %$edges ) {
                my $edge = _hash( $edges->{$name} );
                my $to =
                  _hash( $schemas->{ _name( $edge->{queryable} ) // '' } );
                my $over = _hash( $edge->{through} );
                my @at   = ( @place, 'associations', $name );
                my ( $owner, $target ) = (
                    $over->{source_scope_key} // $edge->{source_scope_key},
                    $over->{target_scope_key} // $edge->{target_scope_key}
                );
                next unless defined _name($owner) || defined _name($target);
                my $paired =
                  grep( { defined($owner) && defined($_) && $owner eq $_ }
                    $from->{tenant_field},
                    $relation->[1] eq 'source' ? $scoped : () )
                  || defined($target)
                  && $target eq ( $to->{tenant_field} // '' );
                next unless $paired;
                my @side = $edge->{through}
                  && !defined $edge->{source_scope_key} ? ('through') : ();
                $declared->(
                    $from->{source_table}, $owner, @at, @side,
                    'source_scope_key'
                );
                $declared->(
                    $over->{table}, $over->{through_scope_key},
                    @at, 'through', 'through_scope_key'
                );
                $declared->(
                    $to->{source_table}, $target, @at, @side, 'target_scope_key'
                );
            }
        }
    }
    return;
}

# A table whose tenant column the settings for writes name declares that column itself,
# in every definition that the loaded domain has of it: reads go by the definition.
# Named by $contract, the schema 1 form with its nested domains, are writes.scope.tenant
# and, of each relationship and each write block of an association, tenant_field and the
# source.tenant_field of its domain. One for a table that nothing describes is refused. The
# source of a domain, also of a nested one, that has a tenant_field may name a second column
# that it lists for its own writes. Other definitions of its table declare the tenant_field.
sub check_declared_tenants {
    my ( $class, $contract ) = @_;
    my ( @named, @defined, @bridges, @missing, %seen );
    for my $entry ( _domains($contract) ) {
        my ( $domain, $path ) = @$entry;
        my ( $source, $schemas, $writes ) =
          map { _hash( $domain->{$_} ) } qw(source schemas writes);
        for my $definition (
            [ $source, @$path, 'source' ],
            map { [ $schemas->{$_}, @$path, 'schemas', $_ ] }
            sort keys %$schemas
          )
        {
            my ( $relation, @place ) = @$definition;
            next unless ref($relation) eq 'HASH';
            push @defined,
              {
                relation => $relation,
                place    => \@place,
                table    => _name( $relation->{source_table} )
              };
            my $edges = _hash( $relation->{associations} );
            push @bridges, map {
                [
                    _name( _hash( _hash( $edges->{$_} )->{through} )->{table} ),
                    $path,
                    [ @place, 'associations', $_, 'through', 'table' ]
                ]
              }
              sort keys %$edges;
        }
        for my $scope (qw(scope scopes)) {
            my $tenant = _hash( _hash( $writes->{$scope} )->{tenant} );
            my ($key) = grep { defined $tenant->{$_} } qw(field tenant_field)
              or next;
            push @named,
              {
                column => $tenant->{$key},
                tables => [ $source->{source_table} ],
                path   => [ @$path, 'writes', $scope, 'tenant', $key ],
                own    => $source
              };
        }
        my $children = _hash( $writes->{relationships} );
        my $edges    = _hash( $source->{associations} );
        for my $setting (
            (
                map { [ $_, $children->{$_}, qw(writes relationships), $_ ] }
                sort keys %$children
            ),
            (
                map {
                    [
                        $_,
                        _hash( $edges->{$_} )->{write},
                        qw(source associations),
                        $_, 'write'
                    ]
                } sort keys %$edges
            )
          )
        {
            my ( $name, $given, @place ) = @$setting;
            my $child  = _hash($given);
            my $nested = _hash( _hash( $child->{domain} )->{source} );
            my $edge   = _hash( $edges->{$name} );
            my $tables = [
                $nested->{source_table},
                _hash( $schemas->{ _name( $edge->{queryable} ) // '' } )
                  ->{source_table}
            ];
            my @at = ( @$path, @place );
            push @named,
              {
                column => $child->{tenant_field},
                tables => $tables,
                path   => [ @at, 'tenant_field' ]
              },
              {
                column => $nested->{tenant_field},
                tables => $tables,
                path   => [ @at, qw(domain source tenant_field) ]
              };
        }
    }
    for my $name (@named) {
        my $column = _name( $name->{column} )                       // next;
        my $kept   = _name( _hash( $name->{own} )->{tenant_field} ) // $column;
        my %tables =
          map { ( $_ => 1 ) } grep { defined _name($_) } @{ $name->{tables} };
        my $of = sub {
            my ($table) = @_;
            return defined($table)
              && grep { Selecto::Identifier::same_table( $table, $_ ) }
              keys %tables;
        };
        push @missing,
          {
            path         => $name->{path},
            tenant_field => $column,
            add          =>
              join( '.', @{ $name->{path} }[ 0 .. $#{ $name->{path} } - 1 ] )
              . '.domain with its source, or remove the setting'
          }
          unless %tables;
        for my $definition ( grep { $of->( $_->{table} ) } @defined ) {
            my $relation = $definition->{relation};
            my $declared = _name( $relation->{tenant_field} );
            my $itself   = $name->{own} && $relation == $name->{own};
            my $second   = defined($declared)
              && ( $itself || $declared eq $kept && $kept ne $column );
            my $needed = $itself
              || defined($declared) && $declared eq $column ? $column : $kept;
            push @missing,
              _undeclared_tenant( $name, $definition, $needed, $declared,
                $second );
        }

        # A join table is limited by the schema that describes it.
        for my $bridge ( grep { $of->( $_->[0] ) } @bridges ) {
            my ( $table, $path, $at ) = @$bridge;
            next if grep {
                my $place = $_->{place};
                     @$place == @$path + 2
                  && $place->[-2] eq 'schemas'
                  && "@$place[ 0 .. $#$path ]" eq "@$path"
                  && Selecto::Identifier::same_table( $table, $_->{table} )
            } @defined;
            push @missing,
              {
                path         => $name->{path},
                relation     => $table,
                tenant_field => $kept,
                definition   => $at,
                add          =>
"a schema for the join table $table with \"tenant_field\": \"$kept\""
                  . (
                    @$path
                    ? ' to ' . join( '.', @$path, 'schemas' )
                    : ' to schemas'
                  )
              };
        }
    }
    @missing = grep { !$seen{ $_->{add} }++ } @missing or return;
    my ($first) = grep { $_->{path} == $missing[0]{path} } @named;
    Selecto::Error->throw(
        'invalid_tenant_field',
        join( '.', @{ $first->{path} } )
          . ' names the tenant column '
          . _name( $first->{column} )
          . ', which the domain does not declare for the table.' . ' Add '
          . join( '; add ', map { $_->{add} } @missing ),
        {
            %{ $missing[0] },
            errors =>
              [ map { { code => 'invalid_tenant_field', %$_ } } @missing ]
        }
    );
}

# What a definition lacks for the column that a write setting names; nothing where it
# declares it. $second: it may keep a tenant_field of its own beside the column.
sub _undeclared_tenant {
    my ( $name, $definition, $column, $declared, $second ) = @_;
    my ( $relation, $place )  = @{$definition}{qw(relation place)};
    my ( $columns,  $fields ) = @{$relation}{qw(columns fields)};
    my $at = join '.', @$place;
    my $listed =
        ref($columns) eq 'HASH' ? exists $columns->{$column}
      : ref($fields) eq 'ARRAY'
      ? scalar( grep { defined && !ref && $_ eq $column } @$fields )
      : 1;
    my @add;
    push @add,
      "\"tenant_field\": \"$column\" to $at"
      . ( defined $declared ? ", which has \"$declared\"" : '' )
      unless $second || defined($declared) && $declared eq $column;

    # Beside a second column, another definition of the table may leave it out.
    push @add, "the column \"$column\" to $at.columns"
      unless $listed || $second && $relation != $name->{own};
    return unless @add;
    return {
        path         => $name->{path},
        relation     => $definition->{table},
        tenant_field => $column,
        definition   => $place,
        add          => join( ' and ', @add )
    };
}

# The domain and those nested in it, each with its path.
sub _domains {
    my ($contract) = @_;
    my @domains;
    my @queue = ( [ $contract, [] ] );
    while ( my $entry = shift @queue ) {
        push @domains, $entry;
        my ( $domain, $path ) = @$entry;
        my $children     = _hash( _hash( $domain->{writes} )->{relationships} );
        my $associations = _hash( _hash( $domain->{source} )->{associations} );
        push @queue, map {
            [
                $children->{$_}{domain},
                [ @$path, 'writes', 'relationships', $_, 'domain' ]
            ]
          }
          grep { ref( _hash( $children->{$_} )->{domain} ) eq 'HASH' }
          sort keys %$children;
        push @queue, map {
            [
                $associations->{$_}{write}{domain},
                [ @$path, 'source', 'associations', $_, 'write', 'domain' ]
            ]
          }
          grep {
            ref( _hash( _hash( $associations->{$_} )->{write} )->{domain} ) eq
              'HASH'
          }
          sort keys %$associations;
    }
    return @domains;
}

sub _hash { return ref( $_[0] ) eq 'HASH' ? $_[0] : {} }

# A name that a domain gives to a table or column; false says that there is none.
sub _name {
    my ($name) = @_;
    return
      defined($name) && !ref($name) && $name =~ /\A[A-Za-z_]/ ? "$name" : undef;
}

sub _refuse_shared_table {
    my ( $table, $shared, $tenant ) = @_;
    my ( $mark, $column ) = map { join '.', @$_ } $shared, $tenant;
    return _invalid(
        "$mark says that all tenants share the table $table, and $column"
          . ' declares its tenant column: remove one of them',
        { relation => $table, path => [@$shared], tenant_path => [@$tenant] }
    );
}

# Validate a trusted tenant value supplied by the host.
sub trusted_tenant {
    my ( $class, $value ) = @_;
    return undef unless defined $value;
    Selecto::Error->throw( 'invalid_tenant_scope',
        'trusted tenant must be a non-empty scalar' )
      if ref($value) || "$value" eq '';
    return $value;
}

# Apply a parsed tenant scope to a command. Returns the governed command.
sub apply {
    my ( $class, $command, $scope, $trusted, %args ) = @_;
    return $command unless $scope;
    my $field = $scope->{field};
    my $label = {
        relation => $args{label} // $command->relation,
        %{ $args{details} // {} }
    };
    $class->require_trusted( $scope, $trusted, %args,
        label => $label->{relation} );

    for my $expression ( grep { defined } $command->predicate,
        $command->scope_predicate )
    {
        _check_references( $expression, $field, $trusted, $label );
    }

    my $operation   = $command->operation;
    my $assignments = $command->assignments;
    if ( exists $assignments->{$field} ) {
        _mismatch( $field, $label )
          unless _same_tenant( $assignments->{$field}, $trusted );
    }
    if ( $operation eq 'insert' || $operation eq 'upsert' ) {
        $assignments->{$field} = $trusted;
    }
    if ( $operation eq 'upsert' ) {
        my $target = $command->metadata->{conflict_target};
        Selecto::Error->throw(
            'tenant_scope_conflict_target',
'tenant-scoped upsert must resolve conflicts on a target that includes the tenant field',
            { %$label, field => $field },
          )
          unless ref($target) eq 'ARRAY'
          && grep { defined($_) && !ref($_) && "$_" eq $field } @$target;
    }

# (The engine passes a builder that shares this comparison with the rest of the write.)
    my $guard =
        $args{tenant_comparison}
      ? $args{tenant_comparison}->($field)
      : Selecto::Expression->eq( $field, $trusted );
    my $existing = $command->scope_predicate;
    return $command->with_assignments($assignments)->with_scope_predicate(
        defined($existing)
        ? Selecto::Expression->all( $existing, $guard )
        : $guard
    );
}

# A declared writes.scope.tenant can be written only with a trusted tenant
# from the host, whichever column the engine tenant binds.
sub require_trusted {
    my ( $class, $scope, $trusted, %args ) = @_;
    return unless $scope;
    my $label = { relation => $args{label}, %{ $args{details} // {} } };
    Selecto::Error->throw(
        'unsupported_tenant_scope_source',
        'this runtime satisfies tenant scope from trusted context only',
        { %$label, satisfied_by => [ @{ $scope->{satisfied_by} } ] },
    ) unless grep { $_ eq 'trusted_context' } @{ $scope->{satisfied_by} };
    Selecto::Error->throw(
        'missing_tenant_scope',
        'tenant-scoped writes require a trusted tenant from the host',
        { %$label, field => $scope->{field} },
    ) unless defined $trusted;
    return;
}

# A caller may restate the trusted tenant, but may not name another tenant or
# compare the tenant field in any other way.
sub _check_references {
    my ( $expression, $field, $trusted, $label ) = @_;
    return
      unless blessed($expression) && $expression->isa('Selecto::Expression');
    my $kind      = $expression->kind;
    my $arguments = $expression->arguments;
    my $operand   = $arguments->[0];
    if (   blessed($operand)
        && $operand->isa('Selecto::Expression')
        && $operand->kind eq 'field'
        && $operand->arguments->[0] eq $field )
    {
        if ( $kind eq 'eq' ) {
            my $value = $arguments->[1];
            return
                 if blessed($value)
              && $value->isa('Selecto::Expression')
              && $value->kind eq 'literal'
              && _same_tenant( $value->arguments->[0], $trusted );
        }
        elsif ( $kind eq 'in' ) {
            my $values = $arguments->[1];
            return
                 if ref($values) eq 'ARRAY'
              && @$values
              && !grep { !_same_tenant( $_, $trusted ) } @$values;
        }
        _mismatch( $field, $label );
    }
    for my $argument (@$arguments) {
        if ( blessed($argument) && $argument->isa('Selecto::Expression') ) {
            if ( $argument->kind eq 'field' ) {
                _mismatch( $field, $label )
                  if $argument->arguments->[0] eq $field;
                next;
            }
            _check_references( $argument, $field, $trusted, $label );
        }
        elsif ( ref($argument) eq 'ARRAY' ) {
            _check_references( $_, $field, $trusted, $label ) for @$argument;
        }
    }
}

sub _same_tenant {
    my ( $value, $trusted ) = @_;
    if ( blessed($value) && $value->isa('Selecto::Write::Expression') ) {
        return 0 unless $value->kind eq 'literal';
        $value = $value->arguments->[0];
    }
    return defined($value) && !ref($value) && "$value" eq "$trusted";
}

sub _mismatch {
    my ( $field, $label ) = @_;
    Selecto::Error->throw(
        'tenant_mismatch',
        'tenant value must match the trusted tenant scope',
        { %$label, field => $field },
    );
}

sub _invalid {
    my ( $message, $details ) = @_;
    Selecto::Error->throw( 'invalid_domain', $message, $details // {} );
}

1;

__END__

=head1 NAME

Selecto::Write::Scope - enforced tenant scope for governed writes

=head1 DESCRIPTION

Parses C<writes.scope.tenant> and applies it, with the trusted tenant
supplied by the engine, to every governed write command. See
L<Selecto::Write/TENANT SCOPE>.

This module is an internal part of the L<Selecto> distribution. Its interface
may change without notice; applications should use the public entry points
listed in L<Selecto>.

=head1 SEE ALSO

L<Selecto>, L<Selecto::Engine>, L<Selecto::Write>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
