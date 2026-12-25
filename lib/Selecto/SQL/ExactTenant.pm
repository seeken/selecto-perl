package Selecto::SQL::ExactTenant;
use Mojo::Base 'Selecto::SQL';
use Scalar::Util qw(blessed refaddr);

# What SQLite and PostgreSQL have in common to compare a tenant, and the text of
# a host's limits, exactly: which comparisons of a read and of a write that are.
# The adapter says how, in _identity_equal_sql, _identity_values_sql and
# _identity_correlation_sql.

sub _exact_identity_compare { return 1; }

# Everything below a node of a host limit, a computed field's comparisons and a
# related collection's filters included, belongs to that limit.
sub _within_host {
    my ( $self, $expression ) = @_;
    return 0
      if !blessed($expression)
      || Selecto::SQL::_is_key_comparison($expression);
    return 1 if $self->{_selecto_in_host};
    my $nodes = $self->{_selecto_host_nodes};
    return $nodes && $nodes->{ refaddr($expression) } ? 1 : 0;
}

# A tenant or site column compares its bytes in every read; a host limit, at any
# depth, every operand that holds text. Any other comparison is left to the
# column's collation.
sub _identity_predicate_sql {
    my ( $self, $domain, $expression, $params ) = @_;
    return undef
      unless blessed($expression) && $expression->isa('Selecto::Expression');
    my $kind = $expression->kind;
    return undef unless $kind eq 'eq' || $kind eq 'ne' || $kind eq 'in';
    if ( $kind eq 'ne' ) {
        my $equal =
          Selecto::Expression->new( 'eq', @{ $expression->arguments } );
        my $sql = $self->_identity_predicate_sql( $domain, $equal, $params );
        return defined($sql) ? "NOT ($sql)" : undef;
    }
    my ( $left, $right ) = @{ $expression->arguments };

    # A numbered parameter can be named twice; a "?" is bound for each place.
    my $numbered = $self->_reuses_parameter_identity;
    my $operand  = sub {
        return ( $self->_compile_expression( $domain, $_[0], $params ), [] )
          if $numbered;
        my @own;
        my $sql = $self->_compile_expression( $domain, $_[0], \@own );
        return ( $sql, \@own );
    };
    my $host  = $self->{_selecto_in_host};
    my $exact = sub {
        my ($expr) = @_;
        return 0 unless blessed($expr) && $expr->isa('Selecto::Expression');
        return $expr->kind eq 'field'
          && $self->_identity_field_exact( $domain, $expr->arguments->[0] )
          || ( $host ? $self->_host_operand_exact( $domain, $expr ) : 0 );
    };
    if ( $kind eq 'in' ) {
        my $column_exact = $exact->($left) or return undef;
        return undef unless ref($right) eq 'ARRAY' && @$right;
        my ( $column, $column_params ) = $operand->($left);
        return $self->_identity_values_sql( $column, [@$right], $params,
            $column_exact, $column_params );
    }
    my $left_exact  = $exact->($left);
    my $right_exact = $exact->($right);
    return undef unless $left_exact || $right_exact;
    my ( $field, $other ) = $left_exact ? ( $left, $right ) : ( $right, $left );
    my $is = sub {
        blessed( $_[0] )
          && $_[0]->isa('Selecto::Expression')
          && $_[0]->kind eq $_[1];
    };
    if ( $is->( $other, 'field' ) || $host && !$is->( $other, 'literal' ) ) {
        my ( $left_sql,  $left_params )  = $operand->($left);
        my ( $right_sql, $right_params ) = $operand->($right);
        return $self->_identity_equal_sql( $left_sql, $right_sql,
            $left_exact == 1 || $right_exact == 1 ? 1 : 2,
            $params, $left_params, $right_params );
    }
    return undef unless $is->( $other, 'literal' );
    my ( $column, $column_params ) = $operand->($field);
    return $self->_identity_values_sql(
        $column, [ $other->arguments->[0] ],
        $params, $left_exact || $right_exact,
        $column_params
    );
}

# A write compares the tenant and site columns its engine names, and the text of
# the host's limits, as a read does.
sub _writes_exact_tenants { return 1; }

# Those columns of a command, each with how exactly it is compared (see
# Selecto::SQL::_identity_type). One of a declared number is left out.
sub _write_identity_columns {
    my ( $self, $command ) = @_;
    my $metadata = $command->metadata;
    my $types    = $metadata->{__selecto_insert_types} // {};
    my %columns;
    for my $field ( @{ $metadata->{__selecto_tenant_fields} // [] } ) {
        my $exact = $self->_identity_type( $types->{$field} );
        $columns{$field} = $exact if $exact;
    }
    return \%columns;
}

# The nodes of a command's scope, and the types of the fields they compare.
sub _write_scope {
    my ($command) = @_;
    return {
        nodes => Selecto::SQL::_write_scope_nodes($command),
        types => $command->metadata->{__selecto_insert_types} // {}
    };
}

sub _compile_write {
    my ( $self, $command ) = @_;
    local $self->{_selecto_identity_columns} =
      $self->_write_identity_columns($command);
    local $self->{_selecto_write_scope} = _write_scope($command);
    local $self->{_selecto_upsert_table} =
      $self->_sql_name( Selecto::Identifier::checked( $command->relation ) );
    return $self->SUPER::_compile_write($command);
}

sub _execute_compiled_write_in_transaction {
    my ( $self, $command, @rest ) = @_;
    my $columns = $self->_write_identity_columns($command);
    local $self->{_selecto_identity_columns} = $columns;
    local $self->{_selecto_write_scope}      = _write_scope($command);
    return $self->SUPER::_execute_compiled_write_in_transaction( $command,
        @rest )
      unless $command->operation eq 'upsert'
      && grep { $columns->{$_} } @{ $command->metadata->{conflict_target} };

    # _upsert_conditions compares the tenant here: an upsert that writes no
    # row met another tenant's, with returning values or without.
    my $result = eval {
        $self->SUPER::_execute_compiled_write_in_transaction( $command, @rest );
    };
    my $error = $@;
    die $error
      unless $result
      || blessed($error)
      && $error->isa('Selecto::Error')
      && $error->code eq 'write_returning_missing';
    Selecto::Error->throw( 'cardinality_mismatch',
        'upsert conflict is outside its governed scope' )
      unless $result && $result->affected_rows;
    return $result;
}

sub _compile_write_predicate {
    my ( $self, $expression, $params ) = @_;
    if (   blessed($expression)
        && $expression->isa('Selecto::Expression')
        && !Selecto::QueryEnforcement::instant_of($expression)
        && $expression->kind =~ /\A(?:eq|ne|in)\z/ )
    {
        my ( $left, $right ) = @{ $expression->arguments };
        my $field = Selecto::SQL::_write_field($left);
        my $values =
          $expression->kind eq 'in'
          ? $right
          : [ Selecto::SQL::_write_literal($right) ];
        my $scope = $self->{_selecto_write_scope} // {};
        my $exact = ( $self->{_selecto_identity_columns} // {} )->{$field}
          || ( $scope->{nodes}{ refaddr($expression) }
            && !Selecto::SQL::_is_key_comparison($expression)
            ? $self->_identity_type( $scope->{types}{$field} )
            : 0 );
        $exact = 0 unless $self->_compares_bytes( $expression->kind );
        if ( $exact && ref($values) eq 'ARRAY' && @$values ) {
            my $sql = $self->_identity_values_sql( $self->_sql_name($field),
                $values, $params, $exact );
            return $expression->kind eq 'ne' ? "NOT $sql" : $sql;
        }
    }
    return $self->SUPER::_compile_write_predicate( $expression, $params );
}

# A unique index whose column ignores case or blanks also finds the row of another
# tenant, which the upsert must not update.
sub _upsert_conditions {
    my ( $self, $conflict ) = @_;
    my $columns = $self->{_selecto_identity_columns} // {};
    my @same    = map {
        my $field = $self->_sql_name($_);
        $self->_identity_equal_sql( "$self->{_selecto_upsert_table}.$field",
            "EXCLUDED.$field", $columns->{$_} )
    } grep { $columns->{$_} } @$conflict;
    return ( $self->SUPER::_upsert_conditions($conflict), @same );
}

1;

__END__

=head1 NAME

Selecto::SQL::ExactTenant - exact comparison of tenants, shared by SQL adapters

=head1 DESCRIPTION

Says which comparisons of a read and of a write concern a tenant, a site or a
limit of the host, and has them compared by their bytes. Used by
L<Selecto::SQLite> and L<Selecto::PostgreSQL>.

This module is an internal part of the L<Selecto> distribution. Its interface
may change without notice.

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
