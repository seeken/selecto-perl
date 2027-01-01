package Selecto::ConfiguredDomain;

use 5.034;
use strict;
use warnings;
no overloading;
use B                     ();
use bytes                 ();
use Digest::SHA           ();
use Encode                qw(encode_utf8);
use Hash::Util::FieldHash qw(fieldhash);
use Scalar::Util          qw(blessed refaddr reftype);
use Selecto::Error        ();
use Selecto::Limits       ();

# Internal structural identity, independent of the public cached fingerprint.
# Never serialize blessed records or call their methods, overloads or hooks.
# These are the native immutable records contained by a constructed domain.
my %RECORD = map { $_ => 1 } qw(Selecto::Domain Selecto::Domain::Association
  Selecto::Expression Selecto::DataRules Selecto::Pattern Selecto::Limits
  Math::BigRat Math::BigInt Math::BigInt::Calc);
my %BOOLEAN = map { $_ => 1 }
  qw(JSON::PP::Boolean JSON::XS::Boolean Types::Serialiser::Boolean);
my %COMPILED_NUMBERS = map { $_ => 1 } qw(Selecto::Pattern Selecto::Limits
  Math::BigRat Math::BigInt Math::BigInt::Calc);
my @RECORD_BASES   = keys %RECORD;
my @COMPILED_BASES = keys %COMPILED_NUMBERS;
my $LIMITS         = Selecto::Limits->new;
fieldhash my %FINGERPRINT;

sub digest {
    my ( $class, $domain, $scope ) = @_;
    return _digest( [ $domain, $scope ] );
}

sub _digest {
    my ( $value, %options ) = @_;
    my $state = {
        hash       => Digest::SHA->new(256),
        nodes      => 0,
        bytes      => 0,
        active     => {},
        limits     => $LIMITS,
        node_limit => 'max_response_nodes',
        byte_limit => 'max_response_bytes',
        %options
    };
    _walk( $state, $value, 0 );
    return $state->{hash}->hexdigest;
}

# Whether two domain objects hold one definition. A domain is immutable once it
# is made, so its fingerprint is computed at the first comparison with another
# object and kept as long as the object lives.
sub same {
    my ( $class, $left, $right ) = @_;
    return 1 if refaddr($left) == refaddr($right);
    return $class->_fingerprint($left) eq $class->_fingerprint($right) ? 1 : 0;
}

# The digest without what Perl alone knows of a scalar: whether it holds a
# number or its text, and how it stores characters. Reading a value can change
# both, and two copies of one document must stay equal.
sub _fingerprint {
    my ( $class, $domain ) = @_;
    return $FINGERPRINT{$domain} //=
      _digest( [ ref($domain), _definition($domain) ], by_value => 1 );
}

# The record without what no query reads: annotations, labels, and descriptions.
sub _definition {
    my ($domain) = @_;
    my %record = %$domain;
    delete @record{qw(fingerprint v3_document annotations)};
    $record{canonical_schemas} = _relations( $record{canonical_schemas} );
    if ( ref( $record{contract} ) eq 'HASH' ) {
        my %contract = %{ $record{contract} };
        delete @contract{
            qw(domain_version domain_fingerprint annotations label description synonyms)
        };
        $contract{source}  = _relation( $contract{source} );
        $contract{schemas} = _relations( $contract{schemas} );
        $record{contract}  = \%contract;
    }
    return \%record;
}

sub _relations {
    my ($relations) = @_;
    return $relations unless ref($relations) eq 'HASH';
    return { map { ( $_ => _relation( $relations->{$_} ) ) } keys %$relations };
}

sub _relation {
    my ($relation) = @_;
    return $relation
      unless ref($relation) eq 'HASH' && ref( $relation->{columns} ) eq 'HASH';
    my %columns = %{ $relation->{columns} };
    for my $name ( keys %columns ) {
        next unless ref( $columns{$name} ) eq 'HASH';
        my %column = %{ $columns{$name} };
        delete @column{qw(label description)};
        $columns{$name} = \%column;
    }
    return { %$relation, columns => \%columns };
}

# A prepared read binds its actual compiler output and transfer metadata, not
# public cached fingerprints. Traverse the raw statement without accessors.
sub prepared_digest {
    my ( $class, $prepared ) = @_;
    Selecto::Error->throw(
        'domain_modified_after_configuration',
        'prepared read metadata is invalid',
        { path => [] }
      )
      unless ref($prepared) eq 'HASH'
      && !grep { !exists( $prepared->{$_} ) } qw(statement collections limits);
    my $statement = $prepared->{statement};
    Selecto::Error->throw(
        'domain_modified_after_configuration',
        'prepared read statement is invalid',
        { path => [] }
      )
      unless blessed($statement)
      && UNIVERSAL::isa( $statement, 'Selecto::Statement' )
      && ( reftype($statement) // '' ) eq 'HASH';
    my $state = {
        hash         => Digest::SHA->new(256),
        nodes        => 0,
        bytes        => 0,
        active       => {},
        limits       => $LIMITS,
        node_limit   => 'max_response_nodes',
        byte_limit   => 'max_response_bytes',
        extra_record => 'Selecto::Statement'
    };

    # Preserve subclass identity while admitting every raw field. Any nested
    # unknown blessed value, tie or callback still fails the ordinary walker.
    _walk( $state,
        [ $statement, $prepared->{collections}, $prepared->{limits} ], 0 );
    return $state->{hash}->hexdigest;
}

# A plain portable library is admitted before any dclone or canonical encoder.
# Keep the original native metadata ceilings, independently of compiled-record
# identity ceilings. Unknown blessed values cannot execute serialization hooks.
sub admit_library {
    my ( $class, $library ) = @_;
    my $state = {
        hash       => Digest::SHA->new(256),
        nodes      => 0,
        bytes      => 0,
        active     => {},
        limits     => $LIMITS,
        node_limit => 'max_expression_nodes',
        byte_limit => 'max_state_bytes',
        plain      => 1
    };
    _walk( $state, $library, 0 );
    return $library;
}

sub _refuse {
    my ($state) = @_;
    if ( $state->{plain} ) {
        Selecto::Error->throw( 'invalid_query_library',
'query library contains unsupported metadata or exceeds its resource limit'
        );
    }
    Selecto::Error->throw(
        'domain_modified_after_configuration',
        'configured domain identity is invalid or has changed',
        { path => [] }
    );
}

sub _part {
    my ( $state, $tag, $value ) = @_;
    my $bytes =
      $state->{by_value} || utf8::is_utf8($value)
      ? encode_utf8($value)
      : $value;

# $bytes is an octet string here (encoded above, or never character-flagged), so
# length() is its byte length; the limit is read once per digest, not per part.
    my $size = length($bytes);
    $state->{bytes} += $size
      unless $state->{plain} && $tag =~ /\A(?:C|H|A|E)\z/;
    _refuse($state)
      if $state->{bytes} >
      ( $state->{byte_max} //= $state->{limits}->get( $state->{byte_limit} ) );
    $state->{hash}->add( $tag, pack( 'N', $size ), $bytes );
}

sub _walk {
    my ( $state, $value, $depth, $compiled ) = @_;
    _refuse($state)
      if ++$state->{nodes} >
      ( $state->{node_max} //= $state->{limits}->get( $state->{node_limit} ) )
      || $depth >
      ( $state->{depth_max} //= $state->{limits}->get('max_expression_depth') );
    my $type = reftype($value);
    unless ( defined $type ) {
        return _part( $state, 'U', '' ) unless defined $value;
        return _part( $state, 'V', "$value" ) if $state->{by_value};
        my $flags = B::svref_2object( \$value )->FLAGS;

        # Native compiled rule indices/numbers may acquire Perl string caches
        # during evaluation. Their record class already establishes the type.
        # Authored scalar values still retain SQL numeric/string identity.
        my $kind =
            $compiled             ? 'V'
          : $flags & B::SVp_POK() ? 'S'
          : $flags & B::SVp_IOK() ? 'I'
          :                         'N';
        return _part( $state, $kind . ( utf8::is_utf8($value) ? 'u' : 'b' ),
            "$value" );
    }
    my $class = blessed($value) // '';
    $compiled ||= $COMPILED_NUMBERS{$class}
      || length($class) && grep { UNIVERSAL::isa( $value, $_ ) }
      @COMPILED_BASES;
    if ( $BOOLEAN{$class} && $type eq 'SCALAR' ) {
        _refuse($state)
          if !defined($$value)
          || defined( reftype($$value) )
          || "$$value" !~ /\A[01]\z/;
        return _part( $state, 'B', $$value ? '1' : '0' );
    }
    _refuse($state)
      if length($class)
      && (
        $state->{plain}
        || !$RECORD{$class}
        && !( grep { UNIVERSAL::isa( $value, $_ ) } @RECORD_BASES )
        && !(
            defined( $state->{extra_record} )
            && UNIVERSAL::isa( $value, $state->{extra_record} )
        )
      );
    _refuse($state) unless $type eq 'HASH' || $type eq 'ARRAY';
    my $id = refaddr($value);
    _refuse($state) if $state->{active}{$id};
    local $state->{active}{$id} = 1;
    _part( $state, 'C', $class );
    my $count = $type eq 'HASH' ? scalar( keys %$value ) : scalar(@$value);

    # Refuse breadth before sorting keys or traversing child occurrences.
    _refuse($state)
      if $state->{nodes} + $count >
      ( $state->{node_max} //= $state->{limits}->get( $state->{node_limit} ) );
    _part( $state, $type eq 'HASH' ? 'H' : 'A', "$count" );
    if ( $type eq 'HASH' ) {
        for my $key ( sort keys %$value ) {
            _part( $state, 'K', $key );
            _walk( $state, $value->{$key}, $depth + 1, $compiled );
        }
    }
    else {
        for my $index ( 0 .. $#$value ) {
            _walk( $state, $value->[$index], $depth + 1, $compiled );
        }
    }
    _part( $state, 'E', '' );
    return;
}

1;

__END__

=head1 NAME

Selecto::ConfiguredDomain - internal bounded configured-domain identity

=head1 DESCRIPTION

The engine retains a private digest of actual constructed domain records and
trusted scope, including predicates, associations and contract metadata.
Structural traversal rejects cycles, tied containers, executable references
and unknown blessed values without invoking their methods or serialization
hooks. Native record subclasses are admitted through direct inheritance checks,
and their entire raw record is traversed with overloading disabled. Native
rule-number records and JSON booleans are traversed directly.
The public domain fingerprint does not establish this execution authority.
Metadata admission uses fixed trusted native response byte/node ceilings and
the native structural depth ceiling, independent of per-query tightened limits.
This helper establishes structural metadata identity; it does not establish
native catalog authority or validate unsupported query-policy declarations.

=cut
