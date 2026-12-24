package Selecto::Write::Scope;

use 5.034;
use strict;
use warnings;
use JSON::PP            ();
use Scalar::Util        qw(blessed);
use Selecto::Error      ();
use Selecto::Identifier ();
use Selecto::Expression ();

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

# Returns the normalized tenant scope {field, satisfied_by} or undef.
# $fields is a hash of declared root fields when known.
sub parse_tenant {
    my ( $class, $writes, %args ) = @_;
    return undef unless ref($writes) eq 'HASH' && defined( $writes->{scope} );
    my $scope = $writes->{scope};
    _invalid('writes.scope must be an object') unless ref($scope) eq 'HASH';
    my @unknown = sort grep { !$SCOPE_KEYS{$_} } keys %$scope;
    _invalid( 'writes.scope contains unsupported keys', { keys => \@unknown } )
      if @unknown;
    my $tenant = $scope->{tenant};
    return undef unless defined $tenant;
    _invalid('writes.scope.tenant must be an object')
      unless ref($tenant) eq 'HASH';
    @unknown = sort grep { !$TENANT_KEYS{$_} } keys %$tenant;
    _invalid( 'writes.scope.tenant contains unsupported keys',
        { keys => \@unknown } )
      if @unknown;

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
    _invalid( 'writes.scope.tenant.field must name a root field',
        { field => $field } )
      if ref( $args{fields} ) eq 'HASH' && !exists( $args{fields}{$field} );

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
    my ( %shared, @domains );
    my @queue = ( [ $contract, [] ] );
    while ( my $entry = shift @queue ) {
        my ( $domain, $path ) = @$entry;
        my ( $source, $writes ) = map { _hash( $domain->{$_} ) } qw(source writes);
        push @domains, $entry;
        my $table = _name( $source->{source_table} );
        $shared{ Selecto::Identifier::bare_table($table) } //=
          [ @$path, qw(writes scope shared) ]
          if defined($table) && _hash( $writes->{scope} )->{shared};
        my $children = _hash( $writes->{relationships} );
        push @queue,
          map { [ $children->{$_}{domain}, [ @$path, 'writes', 'relationships', $_, 'domain' ] ] }
          grep { ref( _hash( $children->{$_} )->{domain} ) eq 'HASH' }
          sort keys %$children;
        my $associations = _hash( $source->{associations} );
        push @queue,
          map { [ $associations->{$_}{write}{domain}, [ @$path, 'source', 'associations', $_, 'write', 'domain' ] ] }
          grep { ref( _hash( _hash( $associations->{$_} )->{write} )->{domain} ) eq 'HASH' }
          sort keys %$associations;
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
        $declared->( $source->{source_table}, $scoped, @$path, qw(writes scope tenant) );
        my $keys = _hash( _hash( $writes->{constraints} )->{foreign_keys} );
        for my $field ( sort keys %$keys ) {
            my $target = _hash( _hash( $keys->{$field} )->{references} );
            $declared->( $target->{relation}, $target->{tenant_field},
                @$path, qw(writes constraints foreign_keys), $field, qw(references tenant_field) );
        }
        for my $relation ( [ $source, 'source' ],
            map { [ _hash( $schemas->{$_} ), 'schemas', $_ ] } sort keys %$schemas )
        {
            my ( $from, @place ) = ( $relation->[0], @$path, @{$relation}[ 1 .. $#$relation ] );
            $declared->( $from->{source_table}, $from->{tenant_field}, @place, 'tenant_field' );

            # A pair of scope keys names a tenant column where its other side does.
            my $edges = _hash( $from->{associations} );
            for my $name ( sort keys %$edges ) {
                my $edge = _hash( $edges->{$name} );
                my $to   = _hash( $schemas->{ _name( $edge->{queryable} ) // '' } );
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
                  || defined($target) && $target eq ( $to->{tenant_field} // '' );
                next unless $paired;
                my @side = $edge->{through} && !defined $edge->{source_scope_key} ? ('through') : ();
                $declared->( $from->{source_table}, $owner, @at, @side, 'source_scope_key' );
                $declared->( $over->{table}, $over->{through_scope_key}, @at, 'through', 'through_scope_key' );
                $declared->( $to->{source_table}, $target, @at, @side, 'target_scope_key' );
            }
        }
    }
    return;
}

sub _hash { return ref( $_[0] ) eq 'HASH' ? $_[0] : {} }

# A name that a domain gives to a table or column; false says that there is none.
sub _name {
    my ($name) = @_;
    return defined($name) && !ref($name) && $name =~ /\A[A-Za-z_]/ ? "$name" : undef;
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
