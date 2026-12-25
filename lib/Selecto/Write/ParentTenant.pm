package Selecto::Write::ParentTenant;

use Mojo::Base -strict;

use Scalar::Util qw(blessed);
use Selecto::Error;
use Selecto::QueryEnforcement;

# Holds a child of a graph to the tenant of its parent's row, as the write has found
# or stored it. The key that the child refers to does not say it: tenants may use one
# id. A command carries its pairs in the metadata __selecto_parent_tenants, each as
# {from, key, field, type}: the child's field has the value of the parent's key.

# The tenant columns of a child, each with that of its parent: the only ones of the
# two, or those of one name, also if the child stores the column without declaring it.
# A child with an only one of another name that stores the parent's column too is held
# on both. Below a $root with two, one column of each may be the tenant and the site.
# Where both declare tenants and none pairs, nothing says whose the child is, so it is
# refused, unless the engine's tenant ($bound) holds both.
sub pairs {
    my ( $class, $root, $parent, $child, $bound ) = @_;
    my ( $above, $own ) = map { _columns($_) } $parent, $child;
    my %own    = map { ( $_ => 1 ) } @$own;
    my $stored = sub { exists $child->fields->{ $_[0] } };
    my @pairs  = map { [ $_, $_ ] } grep { $own{$_} || @$above > 1 && $stored->($_) } @$above;
    if ( !@pairs && @$above == 1 && @$own == 1 && @{ _columns($root) } < 2 ) {
        @pairs = [ $above->[0], $own->[0] ];
        push @pairs, [ @$above, @$above ] if $stored->( $above->[0] ) && !_only_key( $child, $above->[0] );
    }
    Selecto::Error->throw(
        'invalid_domain',
        join( ' and ', @$own ) . ' of ' . $child->table . ' and ' . join( ' and ', @$above ) . ' of ' . $parent->table
          . ' declare tenants; one of the columns has to have the same name in both',
        { relation => $child->table, fields => $own, parent_fields => $above }
    ) if !@pairs && @$above && @$own && !$bound;
    return map { { key => $_->[0], field => $_->[1], type => $child->fields->{ $_->[1] } } } @pairs;
}

# A child's own key is no tenant, unless the tenant is a part of it.
sub _only_key {
    my ( $domain, $field ) = @_;
    my $key = $domain->primary_key;
    return !ref($key) && ( $key // '' ) eq $field;
}

sub _columns {
    my ($domain) = @_;
    my $scope = $domain->_write_limit_scope;
    my %seen;
    return [ sort grep { defined && !ref && !$seen{$_}++ } $domain->tenant_field,
        $scope ? $scope->{field} : undef ];
}

sub of { return @{ $_[1]->metadata->{__selecto_parent_tenants} // [] } }

# The condition that a stored child has the tenant of its parent's row. $parent has
# the values of the row or, where a child has several parents, a sub that gives them.
sub scope {
    my ( $class, $pairs, $parent ) = @_;
    return Selecto::QueryEnforcement::combine(
        map { Selecto::SQL::_key_comparison( $_->{field}, _value( $_, $parent ) ) } @$pairs );
}

# Refuses a child whose write names another tenant than that of its parent's row, and
# a new one that names none.
sub check {
    my ( $class, $command, $pairs, $parent ) = @_;
    my $assignments = $command->assignments;
    for my $pair (@$pairs) {
        my $value = _value( $pair, $parent );
        if ( !exists $assignments->{ $pair->{field} } ) {
            next if $command->operation !~ /\A(?:insert|upsert)\z/;

            # The column would take null or the default of the table.
            Selecto::Error->throw(
                'missing_tenant_scope',
                'a new nested row must name the tenant of its parent',
                { relation => $command->relation, field => $pair->{field} }
            );
        }
        my $given = $assignments->{ $pair->{field} };
        $given = $given->arguments->[0]
          if blessed($given) && $given->isa('Selecto::Write::Expression') && $given->kind eq 'literal';
        my ( $left, $right ) =
          map { ( $pair->{type} // '' ) eq 'uuid' ? lc : "$_" } $given // '', $value;
        Selecto::Error->throw(
            'tenant_mismatch',
            "a nested row has the tenant of its parent's row",
            { relation => $command->relation, field => $pair->{field} }
        ) if !defined($given) || ref($given) || $left ne $right;
    }
    return;
}

sub _value {
    my ( $pair, $parent ) = @_;
    my $values = ref($parent) eq 'CODE' ? $parent->( $pair->{from} ) : $parent;
    return $values->{ $pair->{key} } // Selecto::Error->throw(
        'missing_tenant_scope',
        "the parent's row has no tenant to hold its nested rows to",
        { field => $pair->{key} }
    );
}

1;

__END__

=head1 NAME

Selecto::Write::ParentTenant - the children of a stored row have its tenant

=head1 DESCRIPTION

Used by the engine and the SQL adapters for the nested rows of a write. A host
does not call it. See F<docs/migration.md>.

=cut
