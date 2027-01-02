package Selecto::Domain::V3::JSONSchema;

use 5.034;
use strict;
use warnings;
no overloading;

use B                           ();
use Cpanel::JSON::XS            ();
use File::Basename              qw(basename dirname);
use File::Spec                  ();
use Math::BigRat                ();
use Selecto::Domain::V3::Decode ();

# Validates decoded JSON values against the JSON Schema 2020-12 keyword subset
# used by selecto-protocol's domain.v3, data-rules, explorer-settings, and
# remote-lookup schemas. Unknown schema keywords fail rather than being skipped.

my %ANNOTATIONS = map { $_ => 1 } (
    '$schema', '$id',         '$defs',    '$comment',
    'title',   'description', 'default',  'examples',
    'format',  'deprecated',  'readOnly', 'writeOnly',
);

my %ASSERTIONS = map { $_ => 1 } (
    '$ref',                 'type',
    'const',                'enum',
    'properties',           'required',
    'additionalProperties', 'propertyNames',
    'minProperties',        'maxProperties',
    'dependentRequired',    'items',
    'prefixItems',          'minItems',
    'maxItems',             'uniqueItems',
    'contains',             'minLength',
    'maxLength',            'pattern',
    'minimum',              'maximum',
    'allOf',                'anyOf',
    'oneOf',                'not',
    'if',                   'then',
    'else',
);

my $DECODER = Cpanel::JSON::XS->new->utf8(1)->allow_nonref(0);

sub new {
    my ($class) = @_;
    return bless {
        documents => {},
        patterns  => {},
    }, $class;
}

my $DEFAULT_REGISTRY;

sub default_registry {
    my ($class) = @_;
    return $DEFAULT_REGISTRY if $DEFAULT_REGISTRY;
    my $reg = $class->new;
    my $dir = File::Spec->catdir( dirname(__FILE__), 'schemas' );
    for my $name (
        'domain.v3.schema.json',
        'data-rules-contract.v1.schema.json',
        'data-rules-field.v1.schema.json',
        'explorer-settings.v1.schema.json',
        'remote-lookup-request.v1.schema.json',
        'remote-lookup-success.v1.schema.json',
      )
    {
        my $path = File::Spec->catfile( $dir, $name );
        open my $fh, '<:raw', $path or die "cannot read schema $path: $!\n";
        local $/;
        my $raw = <$fh>;
        close $fh;
        my $doc = $DECODER->decode($raw);
        $reg->add( $name, $doc );
    }
    return $DEFAULT_REGISTRY = $reg;
}

sub add {
    my ( $self, $name, $doc ) = @_;
    my $base = basename($name);
    $self->{documents}{$base} = $doc;
    if (   defined $doc->{'$id'}
        && !ref( $doc->{'$id'} )
        && length( $doc->{'$id'} ) )
    {
        $self->{documents}{ $doc->{'$id'} } = $doc;
        $self->{documents}{ basename( $doc->{'$id'} ) } = $doc;
    }
    return $self;
}

# Returns undef on success, or { code => 'unknown_domain_key'|'invalid_domain', pointer => '/...', message => '...' }.
sub validate {
    my ( $self, $name, $value, %options ) = @_;
    local $self->{collect_siblings} = $options{collect_siblings};
    my $doc = $self->{documents}{ basename($name) };
    die "schema $name is not registered\n" unless $doc;
    my $err = $self->_validate( $doc, $doc, $value, '' );
    return $err;
}

sub _err {
    my ( $code, $pointer, $message ) = @_;
    return { code => $code, pointer => $pointer, message => $message };
}

sub _escape {
    return Selecto::Domain::V3::Decode::escape_pointer( $_[0] );
}

sub _validate {
    my ( $self, $schema, $root, $value, $ptr ) = @_;
    if ( Selecto::Domain::V3::Decode::is_bool($schema) ) {
        return $$schema
          ? undef
          : _err( 'unknown_domain_key', $ptr, 'the format has no such key' );
    }
    if ( ref($schema) ne 'HASH' ) {
        return _err( 'invalid_domain', $ptr,
            'schema must be an object or boolean' );
    }
    return $self->_validate_object( $schema, $root, $value, $ptr );
}

sub _validate_object {
    my ( $self, $schema, $root, $value, $ptr ) = @_;
    my @keys = sort keys %$schema;
    for my $k (@keys) {
        if ( !$ANNOTATIONS{$k} && !$ASSERTIONS{$k} ) {
            return _err( 'invalid_domain', $ptr,
                qq{unsupported schema keyword "$k"} );
        }
    }

    if ( exists $schema->{'$ref'} ) {
        my ( $target, $target_root, $err ) =
          $self->_resolve( $schema->{'$ref'}, $root, $ptr );
        return $err if $err;
        my $rerr = $self->_validate( $target, $target_root, $value, $ptr );
        return $rerr if $rerr;
    }

    for my $key (@keys) {
        my $err;
        if ( $key eq 'type' ) {
            $err = _check_type( $schema->{$key}, $value, $ptr );
        }
        elsif ( $key eq 'const' ) {
            $err = _err( 'invalid_domain', $ptr, 'value does not match const' )
              unless _equal( $schema->{$key}, $value );
        }
        elsif ( $key eq 'enum' ) {
            $err = _check_enum( $schema->{$key}, $value, $ptr );
        }
        elsif ($key eq 'properties'
            || $key eq 'required'
            || $key eq 'additionalProperties'
            || $key eq 'propertyNames'
            || $key eq 'minProperties'
            || $key eq 'maxProperties'
            || $key eq 'dependentRequired' )
        {
            if ( ref($value) eq 'HASH' ) {
                $err =
                  $self->_check_object_keyword( $key, $schema, $root, $value,
                    $ptr );
            }
        }
        elsif ($key eq 'items'
            || $key eq 'prefixItems'
            || $key eq 'minItems'
            || $key eq 'maxItems'
            || $key eq 'uniqueItems'
            || $key eq 'contains' )
        {
            if ( ref($value) eq 'ARRAY' ) {
                $err =
                  $self->_check_array_keyword( $key, $schema, $root, $value,
                    $ptr );
            }
        }
        elsif ($key eq 'minLength'
            || $key eq 'maxLength'
            || $key eq 'pattern' )
        {
            if ( _is_json_string($value) ) {
                $err =
                  $self->_check_string_keyword( $key, $schema->{$key}, $value,
                    $ptr );
            }
        }
        elsif ( $key eq 'minimum' || $key eq 'maximum' ) {
            if ( Selecto::Domain::V3::Decode::is_number($value) ) {
                $err = _check_bound( $key, $schema->{$key}, $value, $ptr );
            }
        }
        elsif ( $key eq 'allOf' || $key eq 'anyOf' || $key eq 'oneOf' ) {
            $err =
              $self->_check_combination( $key, $schema->{$key}, $root, $value,
                $ptr );
        }
        elsif ( $key eq 'not' ) {
            my $sub = $self->_validate( $schema->{$key}, $root, $value, $ptr );
            $err =
              _err( 'invalid_domain', $ptr,
                'value must not match the excluded schema' )
              unless $sub;
        }
        elsif ( $key eq 'if' ) {
            my $cond = $self->_validate( $schema->{if}, $root, $value, $ptr );
            if ( !$cond ) {
                $err = $self->_validate( $schema->{then}, $root, $value, $ptr )
                  if exists $schema->{then};
            }
            elsif ( exists $schema->{else} ) {
                $err = $self->_validate( $schema->{else}, $root, $value, $ptr );
            }
        }
        return $err if $err;
    }
    return;
}

sub _resolve {
    my ( $self, $ref, $root, $ptr ) = @_;
    return ( undef, undef,
        _err( 'invalid_domain', $ptr, '$ref must be a nonempty string' ) )
      unless _is_json_string($ref) && length($ref);
    my $doc = $root;
    my ( $file, $fragment ) = split /#/, $ref, 2;
    $fragment //= '';
    if ( defined($file) && length($file) ) {
        my $found = $self->{documents}{ basename($file) };
        return (
            undef, undef,
            _err(
                'invalid_domain', $ptr,
                "\$ref $ref names an unregistered schema"
            )
        ) unless $found;
        $doc = $found;
    }
    my $target = $doc;
    if ( length($fragment) ) {
        return (
            undef, undef,
            _err(
                'invalid_domain', $ptr, "\$ref $ref must use a JSON pointer"
            )
        ) unless substr( $fragment, 0, 1 ) eq '/';
        for my $tok ( split m{/}, substr( $fragment, 1 ), -1 ) {
            $tok =~ s/~1/\//g;
            $tok =~ s/~0/~/g;
            return ( undef, undef,
                _err( 'invalid_domain', $ptr, "\$ref $ref does not resolve" ) )
              unless ref($target) eq 'HASH' && exists $target->{$tok};
            $target = $target->{$tok};
        }
    }
    return ( $target, $doc, undef );
}

sub _is_json_string {
    my ($v) = @_;
    return 0 if !defined($v) || ref($v);
    return !Selecto::Domain::V3::Decode::is_number($v);
}

sub _has_type {
    my ( $name, $value ) = @_;
    return ref($value) eq 'HASH'                        if $name eq 'object';
    return ref($value) eq 'ARRAY'                       if $name eq 'array';
    return Selecto::Domain::V3::Decode::is_bool($value) if $name eq 'boolean';
    return !defined($value)                             if $name eq 'null';
    return _is_json_string($value)                      if $name eq 'string';
    return Selecto::Domain::V3::Decode::is_finite_number($value)
      if $name eq 'number';
    if ( $name eq 'integer' ) {
        return 0 unless Selecto::Domain::V3::Decode::is_finite_number($value);
        return 1 if Selecto::Domain::V3::Decode::is_integer_sv($value);
        my $r = _rat($value);
        return defined($r) && $r->is_int ? 1 : 0;
    }
    return 0;
}

sub _check_type {
    my ( $raw, $value, $ptr ) = @_;
    my @names = ref($raw) eq 'ARRAY' ? @$raw : ($raw);
    for my $name (@names) {
        return if _has_type( $name, $value );
    }
    return _err( 'invalid_domain', $ptr,
        'value must be of type ' . join( ' or ', @names ) );
}

sub _check_enum {
    my ( $options, $value, $ptr ) = @_;
    return _err( 'invalid_domain', $ptr, 'enum must be a list' )
      unless ref($options) eq 'ARRAY';
    for my $opt (@$options) {
        return if _equal( $opt, $value );
    }
    return _err( 'invalid_domain', $ptr,
        'value is not one of the allowed values' );
}

# Keep independent sibling failures together as a single failed branch.
# A failed trial within anyOf, oneOf, not, or if must not leak findings
# into a successful alternative.
sub _sibling {
    my ( $first, $next ) = @_;
    return $next unless $first;
    my $more = delete $next->{siblings} // [];
    push @{ $first->{siblings} }, $next, @$more;
    return $first;
}

sub _check_object_keyword {
    my ( $self, $key, $schema, $root, $object, $ptr ) = @_;
    my $first;
    if ( $key eq 'properties' ) {
        my $props = $schema->{properties};
        for my $name ( sort keys %$props ) {
            next unless exists $object->{$name};
            my $err =
              $self->_validate( $props->{$name}, $root, $object->{$name},
                $ptr . '/' . _escape($name) );
            if ($err) {
                return $err unless $self->{collect_siblings};
                $first = _sibling( $first, $err );
            }
        }
    }
    elsif ( $key eq 'required' ) {
        for my $name ( @{ $schema->{required} } ) {
            if ( !exists $object->{$name} ) {
                return _err( 'invalid_domain', $ptr,
                    qq{missing required property "$name"} );
            }
        }
    }
    elsif ( $key eq 'additionalProperties' ) {
        my $props =
          ref( $schema->{properties} ) eq 'HASH' ? $schema->{properties} : {};
        my $add = $schema->{additionalProperties};
        for my $name ( sort keys %$object ) {
            next if exists $props->{$name};
            my $sub_ptr = $ptr . '/' . _escape($name);
            my $err =
              $self->_validate( $add, $root, $object->{$name}, $sub_ptr );
            if ($err) {
                return $err unless $self->{collect_siblings};
                $first = _sibling( $first, $err );
            }
        }
    }
    elsif ( $key eq 'propertyNames' ) {
        for my $name ( sort keys %$object ) {
            my $err = $self->_validate( $schema->{propertyNames},
                $root, $name, $ptr . '/' . _escape($name) );
            if ($err) {
                return $err unless $self->{collect_siblings};
                $first = _sibling( $first, $err );
            }
        }
    }
    elsif ( $key eq 'minProperties' || $key eq 'maxProperties' ) {
        my $limit = 0 + $schema->{$key};
        my $n     = scalar keys %$object;
        if (   ( $key eq 'minProperties' && $n < $limit )
            || ( $key eq 'maxProperties' && $n > $limit ) )
        {
            return _err( 'invalid_domain', $ptr,
                "object has $n properties, violating $key $limit" );
        }
    }
    elsif ( $key eq 'dependentRequired' ) {
        my $rules = $schema->{dependentRequired};
        for my $name ( sort keys %$rules ) {
            next unless exists $object->{$name};
            for my $other ( @{ $rules->{$name} } ) {
                if ( !exists $object->{$other} ) {
                    return _err( 'invalid_domain', $ptr,
                        qq{property "$name" requires "$other"} );
                }
            }
        }
    }
    return $first;
}

sub _check_array_keyword {
    my ( $self, $key, $schema, $root, $array, $ptr ) = @_;
    my $first;
    if ( $key eq 'prefixItems' ) {
        my $prefix = $schema->{prefixItems};
        for ( my $i = 0 ; $i < @$prefix && $i < @$array ; ++$i ) {
            my $err =
              $self->_validate( $prefix->[$i], $root, $array->[$i], "$ptr/$i" );
            if ($err) {
                return $err unless $self->{collect_siblings};
                $first = _sibling( $first, $err );
            }
        }
    }
    elsif ( $key eq 'items' ) {
        my $start =
          ref( $schema->{prefixItems} ) eq 'ARRAY'
          ? scalar( @{ $schema->{prefixItems} } )
          : 0;
        for ( my $i = $start ; $i < @$array ; ++$i ) {
            my $err = $self->_validate( $schema->{items}, $root, $array->[$i],
                "$ptr/$i" );
            if ($err) {
                return $err unless $self->{collect_siblings};
                $first = _sibling( $first, $err );
            }
        }
    }
    elsif ( $key eq 'minItems' || $key eq 'maxItems' ) {
        my $limit = 0 + $schema->{$key};
        my $n     = scalar @$array;
        if (   ( $key eq 'minItems' && $n < $limit )
            || ( $key eq 'maxItems' && $n > $limit ) )
        {
            return _err( 'invalid_domain', $ptr,
                "list has $n items, violating $key $limit" );
        }
    }
    elsif ( $key eq 'uniqueItems' ) {
        if (
            Selecto::Domain::V3::Decode::is_bool( $schema->{uniqueItems} )
            ? ${ $schema->{uniqueItems} }
            : $schema->{uniqueItems}
          )
        {
            for my $i ( 0 .. $#$array ) {
                for my $j ( $i + 1 .. $#$array ) {
                    if ( _equal( $array->[$i], $array->[$j] ) ) {
                        return _err( 'invalid_domain', $ptr,
                            "items $i and $j are duplicates" );
                    }
                }
            }
        }
    }
    elsif ( $key eq 'contains' ) {
        for my $item (@$array) {
            return
              unless $self->_validate( $schema->{contains}, $root, $item,
                $ptr );
        }
        return _err( 'invalid_domain', $ptr,
            'no item matches the contains schema' );
    }
    return $first;
}

sub _check_string_keyword {
    my ( $self, $key, $raw, $text, $ptr ) = @_;
    if ( $key eq 'minLength' || $key eq 'maxLength' ) {
        my $limit = 0 + $raw;
        my $len   = length($text);
        if (   ( $key eq 'minLength' && $len < $limit )
            || ( $key eq 'maxLength' && $len > $limit ) )
        {
            return _err( 'invalid_domain', $ptr,
                "string length $len violates $key $limit" );
        }
    }
    elsif ( $key eq 'pattern' ) {
        my $re = $self->{patterns}{$raw};
        if ( !$re ) {

# JSON Schema ECMA/RE2 patterns: anchor $ to \z so trailing \n never sneaks past!
            my $src = $raw;
            $src =~ s/\$\z/\\z/;
            $src =~ s/\A\^/\\A/;
            $re = eval { qr/$src/ };
            return _err( 'invalid_domain', $ptr, "unsupported pattern $raw" )
              unless $re;
            $self->{patterns}{$raw} = $re;
        }
        if ( $text !~ $re ) {
            return _err( 'invalid_domain', $ptr,
                qq{string "$text" does not match pattern "$raw"} );
        }
    }
    return;
}

sub _check_bound {
    my ( $key, $raw, $value, $ptr ) = @_;
    my $limit  = _rat($raw);
    my $actual = _rat($value);
    return _err( 'invalid_domain', $ptr, 'number is not representable' )
      unless defined($limit) && defined($actual);
    my $cmp = $actual->bcmp($limit);
    if (   ( $key eq 'minimum' && $cmp < 0 )
        || ( $key eq 'maximum' && $cmp > 0 ) )
    {
        return _err( 'invalid_domain', $ptr, "number violates $key" );
    }
    return;
}

sub _check_combination {
    my ( $self, $key, $options, $root, $value, $ptr ) = @_;
    my $matches = 0;
    my $first;
    for my $opt (@$options) {
        my $err = $self->_validate( $opt, $root, $value, $ptr );
        if ( !$err ) {
            $matches++;
        }
        elsif ( !$first ) {
            $first = $err;
        }
    }
    if ( $key eq 'allOf' ) {
        return $matches == @$options ? undef : $first;
    }
    if ( $key eq 'anyOf' ) {
        return $matches > 0
          ? undef
          : _err( 'invalid_domain', $ptr,
            "value matches none of anyOf ($first->{message})" );
    }
    if ( $key eq 'oneOf' ) {
        return if $matches == 1;
        return $matches == 0
          ? _err( 'invalid_domain', $ptr,
            "value matches none of oneOf ($first->{message})" )
          : _err( 'invalid_domain', $ptr,
            "value matches $matches oneOf alternatives" );
    }
    return;
}

sub _rat {
    my ($v) = @_;
    return unless Selecto::Domain::V3::Decode::is_finite_number($v);
    my $s =
      Selecto::Domain::V3::Decode::is_integer_sv($v)
      ? sprintf( '%d', $v )
      : Selecto::Domain::V3::Decode::_jcs_number($v);
    my $r = eval { Math::BigRat->new($s) };
    return ( !$@ && defined($r) && !$r->is_nan && !$r->is_inf ) ? $r : undef;
}

sub _equal {
    my ( $left, $right ) = @_;
    return 1 if !defined($left) && !defined($right);
    return 0 if !defined($left) || !defined($right);
    if (   Selecto::Domain::V3::Decode::is_bool($left)
        || Selecto::Domain::V3::Decode::is_bool($right) )
    {
        return 0
          unless Selecto::Domain::V3::Decode::is_bool($left)
          && Selecto::Domain::V3::Decode::is_bool($right);
        return ( $$left ? 1 : 0 ) == ( $$right ? 1 : 0 );
    }
    my ( $rl, $rr ) = ( ref($left), ref($right) );
    if ( $rl || $rr ) {
        return 0 unless $rl eq $rr;
        if ( $rl eq 'ARRAY' ) {
            return 0 unless @$left == @$right;
            for my $i ( 0 .. $#$left ) {
                return 0 unless _equal( $left->[$i], $right->[$i] );
            }
            return 1;
        }
        if ( $rl eq 'HASH' ) {
            return 0 unless keys(%$left) == keys(%$right);
            for my $k ( keys %$left ) {
                return 0
                  unless exists $right->{$k}
                  && _equal( $left->{$k}, $right->{$k} );
            }
            return 1;
        }
        return 0;
    }
    my ( $nl, $nr ) = (
        Selecto::Domain::V3::Decode::is_number($left),
        Selecto::Domain::V3::Decode::is_number($right),
    );
    if ( $nl || $nr ) {
        return 0 unless $nl && $nr;
        my ( $al, $ar ) = ( _rat($left), _rat($right) );
        return defined($al) && defined($ar) && $al->bcmp($ar) == 0;
    }
    return "$left" eq "$right";
}

1;
