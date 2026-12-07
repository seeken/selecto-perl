package Selecto::Domain::Loaded;

use 5.034;
use strict;
use warnings;
use Hash::Util::FieldHash qw(fieldhash);
use Scalar::Util          qw(blessed refaddr reftype);
use Selecto::Error        ();

# Only tie identities are public. The owned data is lexical, not a second
# mutable Domain, and every child is sealed before publication.
fieldhash my %DATA;
my %COUNTS = ( admissions => 0, sealed_nodes => 0, snapshots => 0, views => 0 );

sub counters { return {%COUNTS}; }
sub exported { ++$COUNTS{snapshots}; return $_[1]; }
sub view     { ++$COUNTS{views};     return $_[1]; }

sub is_sealed {
    my ($value) = @_;
    my $type = reftype($value) // '';
    my $tie =
        $type eq 'HASH'  ? tied(%$value)
      : $type eq 'ARRAY' ? tied(@$value)
      :                    undef;
    return blessed($tie) && $tie->isa(__PACKAGE__);
}

sub seal {
    my ( $class, $value ) = @_;
    return $value if is_sealed($value);
    ++$COUNTS{admissions};
    return _copy( $value, {}, 1 );
}

sub snapshot {
    my ($value) = @_;
    ++$COUNTS{snapshots};
    return _copy( $value, {}, 0 );
}

sub _copy {
    my ( $value, $seen, $sealed ) = @_;
    my $type = reftype($value) // return $value;
    return $value if $sealed && is_sealed($value);
    my $id = refaddr($value);
    return $seen->{$id} if exists $seen->{$id};
    my $class = blessed($value);
    my $result;
    if ( $type eq 'HASH' ) {
        if ($sealed) {
            my %view;
            tie %view, __PACKAGE__ . '::Hash', {};
            $result = \%view;
        }
        else { $result = {} }
        bless $result, $class if defined $class;
        $seen->{$id} = $result;
        my $data = $sealed ? $DATA{ tied(%$result) } : $result;
        for my $key ( keys %$value ) {
            my $item = $value->{$key};
            $data->{$key} =
              length( ref($item) ) ? _copy( $item, $seen, $sealed ) : $item;
        }
    }
    elsif ( $type eq 'ARRAY' ) {
        if ($sealed) {
            my @view;
            tie @view, __PACKAGE__ . '::Array', [];
            $result = \@view;
        }
        else { $result = [] }
        bless $result, $class if defined $class;
        $seen->{$id} = $result;
        my $data = $sealed ? $DATA{ tied(@$result) } : $result;
        for my $item (@$value) {
            push @$data,
              length( ref($item) ) ? _copy( $item, $seen, $sealed ) : $item;
        }
    }
    elsif ( $type eq 'SCALAR' || $type eq 'REF' ) {
        my $scalar;
        $result = \$scalar;
        bless $result, $class if defined $class;
        $seen->{$id} = $result;
        $scalar = _copy( $$value, $seen, $sealed );
        Internals::SvREADONLY( $scalar, 1 ) if $sealed;
    }
    else {
        # Invalid executable/foreign metadata retains its original identity;
        # configured-domain admission rejects it before it can execute.
        return $value;
    }
    ++$COUNTS{sealed_nodes} if $sealed;
    return $result;
}

sub _tie {
    my ( $class, $data ) = @_;
    my $identity;
    my $self = bless \$identity, $class;
    $DATA{$self} = $data;
    return $self;
}

sub _immutable {
    Selecto::Error->throw( 'immutable_domain',
'loaded domain metadata is read-only; edit a detached contract and load it again'
    );
}
sub STORABLE_freeze { return ( '', $DATA{ $_[0] } ); }

sub STORABLE_thaw {
    my ( $self, $cloning, $serialized, $data ) = @_;
    $DATA{$self} = $data;

    # Storable preserves ties but drops scalar read-only flags. Loaded-domain
    # scalar references are Boolean leaves; nested containers restore their
    # own leaves. Undefined scalar slots may still await Storable REF fixups;
    # admitted Booleans always have a defined value.
    for my $value ( reftype($data) eq 'HASH' ? values %$data : @$data ) {
        Internals::SvREADONLY( $$value, 1 )
          if ( reftype($value) // '' ) eq 'SCALAR' && defined $$value;
    }
    return;
}

package Selecto::Domain::Loaded::Hash;
use parent -norequire, 'Selecto::Domain::Loaded';
sub TIEHASH { return Selecto::Domain::Loaded::_tie(@_); }
sub FETCH   { return $DATA{ $_[0] }{ $_[1] }; }
sub EXISTS  { return exists $DATA{ $_[0] }{ $_[1] }; }

sub FIRSTKEY {
    my $reset = keys %{ $DATA{ $_[0] } };
    return each %{ $DATA{ $_[0] } };
}
sub NEXTKEY { return each %{ $DATA{ $_[0] } }; }
sub SCALAR  { return scalar %{ $DATA{ $_[0] } }; }
sub STORE   { Selecto::Domain::Loaded::_immutable(); }
sub DELETE  { Selecto::Domain::Loaded::_immutable(); }
sub CLEAR   { Selecto::Domain::Loaded::_immutable(); }

package Selecto::Domain::Loaded::Array;
use parent -norequire, 'Selecto::Domain::Loaded';
sub TIEARRAY  { return Selecto::Domain::Loaded::_tie(@_); }
sub FETCH     { return $DATA{ $_[0] }[ $_[1] ]; }
sub FETCHSIZE { return scalar @{ $DATA{ $_[0] } }; }
sub EXISTS    { return exists $DATA{ $_[0] }[ $_[1] ]; }
sub STORE     { Selecto::Domain::Loaded::_immutable(); }
sub STORESIZE { Selecto::Domain::Loaded::_immutable(); }
sub EXTEND    { return; }
sub DELETE    { Selecto::Domain::Loaded::_immutable(); }
sub CLEAR     { Selecto::Domain::Loaded::_immutable(); }
sub PUSH      { Selecto::Domain::Loaded::_immutable(); }
sub POP       { Selecto::Domain::Loaded::_immutable(); }
sub SHIFT     { Selecto::Domain::Loaded::_immutable(); }
sub UNSHIFT   { Selecto::Domain::Loaded::_immutable(); }
sub SPLICE    { Selecto::Domain::Loaded::_immutable(); }

1;

__END__

=head1 NAME

Selecto::Domain::Loaded - private owned metadata for loaded domains

=head1 DESCRIPTION

Internal implementation, not a public storage format. Admission copies plain
construction records into tied hash/array views whose backing data is lexical.
Every descendant is sealed before the construction tree is released. Derived
records reuse already sealed sections; mutable request scope and command
payloads remain separately owned. There is no fingerprint-keyed ownership cache.

Missing optional keys read as undef. Ordinary hash/array/string edits throw
C<immutable_domain>. Storable clones of admitted metadata remain sealed. Public
domain exports use a recursive detached snapshot so their callers can edit them.
Deliberate Perl introspection, monkey patching and unsafe runtime primitives are
outside this boundary. Sharing metadata does not make a DBI connection concurrent
or safe to share between processes.

Private counters distinguish admissions, newly sealed containers, export
snapshots and view requests. They diagnose metadata ownership/copy invariants;
they are not allocation profiling or a stable public API.

=cut
