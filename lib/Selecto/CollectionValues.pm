package Selecto::CollectionValues;

use 5.034;
use strict;
use warnings;
use Cpanel::JSON::XS ();
use JSON::PP         ();
use Scalar::Util     qw(blessed);
use Selecto::Error   ();

# Drivers return JSON text as characters (DBD::Pg on a UTF-8 database,
# DBD::MariaDB, DBD::SQLite with sqlite_unicode) or as UTF-8 bytes (DBD::SQLite
# without it, DuckDB); either way child strings are characters.
my $CHARACTERS = Cpanel::JSON::XS->new->allow_nonref(0);
my $BYTES      = Cpanel::JSON::XS->new->allow_nonref(0)->utf8;

# The modes a read can ask its adapter for (see Selecto::Engine::all).
sub mode {
    my ( $class, $adapter, %options ) = @_;
    return { export => 1 } if $options{export_scalars};
    my $canonical =
         !$adapter->supports('canonical_values') ? 1
      : $adapter->can('_canonical_requested')
      ? $adapter->_canonical_requested(%options)
      : $options{canonical_values};
    return { canonical => $canonical ? 1 : 0 };
}

# Decodes the statement's collection columns of each row in place.
sub decode_rows {
    my ( $class, $statement, $rows, $mode ) = @_;
    my $plan = ref($statement) && $statement->{_selecto_collections};
    return $rows unless ref($plan) eq 'ARRAY' && @$plan;
    for my $row (@$rows) {
        for my $column (@$plan) {
            my ( $index, $node ) = @$column;
            $row->[$index] = _collection( $row->[$index], $node, $mode );
        }
    }
    return $rows;
}

sub decode_row {
    my ( $class, $statement, $row, $mode ) = @_;
    return $row unless defined $row;
    $class->decode_rows( $statement, [$row], $mode );
    return $row;
}

sub _collection {
    my ( $value, $node, $mode ) = @_;
    return [] unless defined $value;
    unless ( ref $value ) {
        my $text = "$value";
        $value = utf8::is_utf8($text) ? undef : eval { $BYTES->decode($text) };
        $value //= eval { $CHARACTERS->decode($text) };
        _invalid() unless defined $value;
    }
    _invalid() unless ref($value) eq 'ARRAY';

    # A related_values list: its node holds the one specification of its values.
    if ( ref($node) eq 'ARRAY' ) {
        $_ = _member( $_, $node->[0], $mode ) for @$value;
        return $value;
    }
    for my $record (@$value) {
        _invalid() unless ref($record) eq 'HASH';
        for my $key ( keys %$node ) {
            next unless exists $record->{$key};
            $record->{$key} = _member( $record->{$key}, $node->{$key}, $mode );
        }
    }
    return $value;
}

sub _member {
    my ( $value, $spec, $mode ) = @_;
    return _collection( $value, $spec->{collection}, $mode )
      if $spec->{collection};
    return undef unless defined $value;
    my $type = $spec->{type} // '';
    if ( $type eq 'boolean' ) {
        return $value
          ? JSON::PP::true
          : JSON::PP::false
          if $mode->{export};
        return $value ? 1 : 0;
    }
    return $value if ref $value;
    if ( $type eq 'integer' ) {
        return "$value" =~ /\A-?[0-9]{1,18}\z/ ? 0 + $value : $value;
    }
    if ( $type =~ /\A(?:decimal|numeric|number)\z/ ) {
        my $text = "$value";
        return $text unless $mode->{canonical};
        $text =~ s/(\.\d*?)0+\z/$1/;
        $text =~ s/\.\z//;
        return $text eq '-0' ? '0' : $text;
    }
    return $value;
}

sub _invalid {
    Selecto::Error->throw( 'invalid_result', 'Invalid child collection' );
}

1;

__END__

=head1 NAME

Selecto::CollectionValues - decode related collection cells into Perl data

=head1 SYNOPSIS

  # Selecto::Engine does this for every read; hosts need not call it.
  my $mode = Selecto::CollectionValues->mode($adapter, canonical_values => 1);
  Selecto::CollectionValues->decode_rows($statement, $result->{rows}, $mode);

=head1 DESCRIPTION

A C<related_collection> or C<related_rows> selection runs as one JSON
aggregate per parent row. L<Selecto::Engine/all> and L<Selecto::Engine/stream>
return that cell as an array reference of hash references, one per child,
keyed by the collection's field keys. Each child value follows the typing of a
top-level column of the same declared type:

=over 4

=item * integers are Perl numbers;

=item * decimals are the exact decimal string (the database writes them as
text inside the JSON, so no value passes through a float); with canonical
values, as on every adapter but PostgreSQL by default, trailing fractional
zeros are dropped as they are for top-level decimals;

=item * booleans are C<1> or C<0>, or L<JSON::PP> booleans for export
scalars;

=item * strings, dates and timestamps are character strings (JSON text a
driver returns as UTF-8 bytes is decoded as UTF-8);

=item * JSON, map, object and array fields are decoded JSON values, also on
SQLite and MariaDB, which keep them as text. On SQLite a text that is not JSON
fails the read with C<query_error>;

=item * a nested collection is decoded the same way, and an empty collection
is an empty array reference.

=back

Stringified fields (C<< stringify => 1 >>) stay strings, and computed child
expressions keep the value JSON gives them. Aggregates (C<< aggregate =>
'sum' >> or C<'count'>) are scalars and are not decoded.

The adapter's own C<execute_query> and C<stream_query> are unchanged: they
return the database's JSON text. L<Selecto::BoundedQuery> measures that text
against its limits, decodes it and then types child values as described
here.

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
