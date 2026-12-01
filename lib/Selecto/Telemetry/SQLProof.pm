package Selecto::Telemetry::SQLProof;
use strict;
use warnings;

# Deliberately small compiler grammar: public physical root and selected fields,
# optional single bound equality. Exact reconstruction, never regex redaction.
sub compile {
    my ( $class, $domain, $q, $statement ) = @_;
    return unless ref($q) eq 'Selecto::Query';
    return
         if defined( $domain->{required_predicate} )
      || defined( $q->{limit_value} )
      || defined( $q->{offset_value} )
      || defined( $q->{row_lock} )
      || defined( $q->{as_of} )
      || defined( $q->{retarget} );
    return
      if grep { @{ $q->{$_} // [] } }
      qw(groups orders ctes lateral_joins values_sources function_laterals json_rowsets array_rowsets subqueries members set_operations);
    return
      unless $domain->{table} eq $domain->{name}
      && $domain->{name} =~ /\A[a-z][a-z0-9_]*\z/;
    my @fields;
    for ( @{ $q->{selections} // [] } ) {
        return
             unless ref($_) eq 'Selecto::Expression'
          && $_->{kind} eq 'field'
          && !defined( $_->{alias_name} );
        my $f = $_->{arguments}[0];
        return
          unless $f =~ /\A[a-z][a-z0-9_]*\z/ && $domain->field_is_public($f);
        my $d = $domain->{fields}{$f};
        return if ref($d) eq 'HASH' && exists( $d->{computed} );
        push @fields, $f;
    }
    return unless @fields;
    my $sql =
        'SELECT '
      . join( ', ', map { '"s0"."' . $_ . '"' } @fields )
      . ' FROM "'
      . $domain->{name}
      . '" AS "s0"';
    if ( my $p = $q->{predicate} ) {
        return unless ref($p) eq 'Selecto::Expression' && $p->{kind} eq 'eq';
        my ( $f, $v ) = @{ $p->{arguments} };
        return
             unless ref($f) eq 'Selecto::Expression'
          && $f->{kind} eq 'field'
          && ref($v) eq 'Selecto::Expression'
          && $v->{kind} eq 'literal';
        my $name = $f->{arguments}[0];
        return
          unless $name =~ /\A[a-z][a-z0-9_]*\z/
          && $domain->field_is_public($name);
        my $placeholder = $statement->adapter_name eq 'postgresql' ? '$1' : '?';
        $sql .= ' WHERE "s0"."' . $name . '" = ' . $placeholder;
    }
    return unless $sql eq $statement->sql;
    return bless { text => $sql }, $class;
}
sub text { $_[0]{text} }
1;
