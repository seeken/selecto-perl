package Selecto::Identifier;

use 5.034;
use strict;
use warnings;
use Selecto::Error ();

sub valid {
    my ($value) = @_;
    return
         defined($value)
      && !ref($value)
      && "$value" =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/ ? 1 : 0;
}

sub checked {
    my ($value) = @_;
    my $string = defined($value) ? "$value" : '';
    Selecto::Error->throw( 'invalid_identifier', 'invalid SQL identifier' )
      unless $string =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
    return $string;
}

# The words of a table name that may carry its schema, as (schema, table). They are
# folded to lower case: SQLite, DuckDB and some MySQL servers read Orders and
# orders as one table.
sub _table_words {
    my ($name) = @_;
    my @words  = map { lc(s/\A["`]|["`]\z//gr) } split /\./, $name // '';
    return ( join( '.', @words[ 0 .. $#words - 1 ] ), $words[-1] // '' );
}

# The table a name stands for, without its schema.
sub bare_table { return ( _table_words( $_[0] ) )[1] }

# Whether two names may mean one table. Only the connection knows the schema of a
# bare name, so orders may be public.orders; sales.orders is not.
sub same_table {
    my ( $left, $right ) = @_;
    return 0
      unless defined($left) && defined($right) && !ref($left) && !ref($right);
    return 1 if $left eq $right;
    my ( $of, $one ) = _table_words($left);
    my ( $in, $two ) = _table_words($right);
    return $one eq $two && ( $of eq $in || $of eq '' || $in eq '' ) ? 1 : 0;
}

sub result_name {
    my ($path)   = @_;
    my $name     = defined($path) ? "$path" : '';
    my @segments = split /\./, $name, -1;
    Selecto::Error->throw( 'invalid_identifier', 'invalid result field path' )
      unless @segments && !grep { !valid($_) } @segments;
    return join '.', @segments;
}

1;

__END__

=head1 NAME

Selecto::Identifier - SQL identifier validation

=head1 DESCRIPTION

Validates identifiers separately from bound values, so no caller-supplied
text reaches SQL unchecked.

This module is an internal part of the L<Selecto> distribution. Its interface
may change without notice; applications should use the public entry points
listed in L<Selecto>.

=head1 SEE ALSO

L<Selecto>, L<Selecto::SQL>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
