package Selecto::API::SharedPaths;

use 5.034;
use strict;
use warnings;
use Selecto::Domain          ();
use Selecto::Expression      ();
use Selecto::Identifier      ();
use Selecto::QueryLibrary    ();
use Selecto::ValueExpression ();

# Joins lead from a tenant's table to tables that all tenants share, never back.
# The Explorer offers nothing that a shared table, or a shared join table, leads
# to in a tenant's table.

# Whether the path of a field leaves a shared table for a tenant's. A computed
# column leads where the fields and associations that it reads do. An unknown path
# leaves nothing: whoever resolves it refuses it.
sub leaves {
    my ( $class, $domain, $path, $reading ) = @_;
    my ($prefix) = "$path" =~ /\A(.*\.)/s;
    $prefix //= '';
    return 1
      if $prefix ne ''
      && $class->relation_leaves( $domain, substr( $prefix, 0, -1 ) );
    my $computed = $domain->_field_metadata_view($path)->{computed};
    return 0 if ref($computed) ne 'HASH' || $reading->{$path};
    for my $read ( _reads($computed) ) {
        return 1
          if $class->leaves( $domain, "$prefix$read",
            { %{ $reading // {} }, $path => 1 } );
    }
    return 0;
}

# The same for the path of an association.
#
# A table without a tenant column is not shared if the domain says that its rows
# belong to their parent, and the parent is not shared.
sub relation_leaves {
    my ( $class, $domain, $path ) = @_;
    my $steps = eval { $domain->resolve_association($path)->{associations} }
      or return 0;
    my ( $tenant, $key ) = ( $domain->tenant_field, $domain->primary_key );
    my $shared = !defined $tenant;
    my @names;
    for my $step (@$steps) {
        push @names, $step->name;
        my $to = $step->target_tenant_field;
        if ( my $through = $step->through ) {
            my $link = _link( $domain, $through->{table} );
            return 1
              if $shared
              && ( defined($to)
                || $link eq 'tenant'
                || $link eq 'unknown' && @names > 1 );

            # The scope keys of an association can tell the tenant of a link.
            my $paired =
                 defined($tenant)
              && defined( $through->{through_scope_key} )
              && ( $through->{source_scope_key} // '' ) eq $tenant;
            return 1 if $link eq 'shared' && defined($to) && !$paired;
        }
        return 1 if $shared && defined($to);
        my $child =
             !$shared
          && !$step->through
          && !ref($key)
          && ( $step->owner_key // '' ) eq ( $key // '' )
          && $domain->_owns_child( join '.', @names );
        $shared = !defined($to) && !$child;
        ( $tenant, $key ) = ( $to, $step->target_primary_key );
    }
    return 0;
}

# Whether a segment of the query library filters by a path that leaves.
sub segment_leaves {
    my ( $class, $domain, $name ) = @_;
    my $filters = Selecto::QueryLibrary->segment_filters( $domain, $name );
    return scalar grep { $class->leaves( $domain, $_ ) }
      map { _filter_paths($_) } @$filters;
}

# What the domain says about a join table: 'tenant', 'shared' or 'unknown'.
sub _link {
    my ( $domain, $table ) = @_;
    my $contract = $domain->contract_view;
    my @relations =
      ref($contract) eq 'HASH'
      ? ( $contract->{source}, values %{ $contract->{schemas} // {} } )
      : ();
    my @known = grep {
        ref($_) eq 'HASH'
          && Selecto::Identifier::same_table( $_->{source_table}, $table )
    } @relations;
    return 'unknown' unless @known;
    return (
        grep { defined( $_->{tenant_field} ) && !ref( $_->{tenant_field} ) }
          @known ) ? 'tenant' : 'shared';
}

# The fields that a computed column reads, and one unnamed field of each relation.
sub _reads {
    my ($computed) = @_;
    my $kind = $computed->{kind} // '';
    return @{ $computed->{fields} } if $kind eq 'coalesce_fields';
    return _expression_paths(
        Selecto::Expression->from_filter_ast( $computed->{expression} ) )
      if $kind eq 'predicate';
    return (
        Selecto::ValueExpression->dependencies( $computed->{expression} ),
        map { "$_." } Selecto::ValueExpression->association_dependencies(
            $computed->{expression}
        )
    ) if $kind eq 'expression';
    return map { $_->[1] }
      grep {
        ref($_) eq 'ARRAY' && ( $_->[0] // '' ) eq 'field' && defined $_->[1]
      } @{ $computed->{args} // [] }
      if $kind eq 'call';
    return () unless defined $computed->{association};
    return map { "$computed->{association}.$_" } $computed->{field} // '',
      defined( $computed->{where} ) ? _filter_paths( $computed->{where} ) : ();
}

sub _expression_paths {
    my ($expression) = @_;
    return ( Selecto::Expression->field_references($expression),
        map { "$_." }
          Selecto::Expression->association_references($expression) );
}

# The same of a filter as the query library reads it, which may hold parameters.
sub _filter_paths {
    my ($filter) = @_;
    return () unless ref($filter) eq 'ARRAY' && @$filter;
    return map { _filter_paths($_) } @$filter if ref $filter->[0];
    my ( $operator, @args ) = @$filter;
    $operator = lc $operator;
    return map { _filter_paths($_) } @args if $operator =~ /\A(?:and|or|not)\z/;
    return map { "$args[0].$_" } '', _filter_paths( $args[1] )
      if $operator eq 'exists';
    my ( $field, @values ) = @args;
    return ( ( defined($field) && !ref($field) ? "$field" : () ),
        map { _value_paths($_) } @values );
}

sub _value_paths {
    my ($value) = @_;
    return () unless ref($value) eq 'ARRAY';
    return "$value->[1]"
      if @$value == 2 && ( $value->[0] // '' ) eq 'field' && !ref $value->[1];
    return map { _value_paths($_) } @$value;
}

1;

__END__

=head1 NAME

Selecto::API::SharedPaths - which paths the Explorer does not offer

=head1 DESCRIPTION

Joins lead from a tenant's table to tables that all tenants share, never from a
shared table to a tenant's. L<Selecto::API::Explorer> asks this module for each
field, retarget and segment, and leaves out those that do.

=cut
