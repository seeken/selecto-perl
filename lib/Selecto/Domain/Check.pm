package Selecto::Domain::Check;
use 5.034;
use strict;
use warnings;
use B                              ();
use Encode                         qw(encode_utf8 encode);
use JSON::PP                       ();
use Cpanel::JSON::XS               ();
use Scalar::Util                   qw(blessed refaddr);
use Selecto::Error                 ();
use Selecto::Validation::Collector ();

# Match the existing file, expression-depth and parameter-byte budgets.
use constant MAX_BYTES  => 16_777_216;
use constant MAX_DEPTH  => 64;
use constant MAX_STRING => 65_536;

my $TREE_ENCODER = Cpanel::JSON::XS->new->utf8->allow_nonref->canonical;

sub _fail {
    my ( $code, $path ) = @_;
    Selecto::Error->throw(
        $code,
        'domain input exceeds the static validation boundary',
        { path => $path }
    );
}

# The walk owns one path and one active-ancestor set. Arrays are visited by
# index: auxiliary memory is bounded by depth, never by their width.
sub _tree {
    my ( $value, $native, $measure_bytes ) = @_;
    my ( $bytes, %active, @path );
    $bytes = 0;
    my $walk;
    $walk = sub {
        my ($node) = @_;
        _fail( 'domain_input_too_deep', [] ) if @path > MAX_DEPTH;
        my $ref = ref($node);
        if (  !$ref
            || $ref eq 'JSON::PP::Boolean'
            || $ref eq 'Types::Serialiser::Boolean'
            || $ref eq 'JSON::XS::Boolean' )
        {
            # All scalar operations act on this detached local, never an alias
            # into a caller's document (Perl scalar caches affect JCS identity).
            if ( !defined($node) ) {
                $bytes += 4 if $measure_bytes;
            }
            elsif ($ref) {
                $bytes += ( $$node ? 4 : 5 ) if $measure_bytes;
            }
            else {
                my $flags = B::svref_2object( \$node )->FLAGS;
                if ( ( $flags & B::SVf_POK() )
                    && !( $flags & ( B::SVf_IOK() | B::SVf_NOK() ) ) )
                {
                    my $len = length($node);
                    _fail( 'domain_string_too_long', [] )
                      if $len > 16_384
                      && length( encode_utf8($node) ) > MAX_STRING;
                    if ($measure_bytes) {
                        if ( ( $node =~ tr/\x20\x21\x23-\x5b\x5d-\x7f//c ) == 0 )
                        {
                            $bytes += $len + 2;
                        }
                        else {
                            $bytes += length( $TREE_ENCODER->encode($node) );
                        }
                    }
                }
                elsif ( ( $flags & B::SVf_IOK() )
                    && !( $flags & ( B::SVf_POK() | B::SVf_NOK() ) ) )
                {
                    $bytes += length("$node") if $measure_bytes;
                }
                else {
                    my $wire = $TREE_ENCODER->encode($node);
                    _fail( 'domain_string_too_long', [] )
                      if substr( $wire, 0, 1 ) eq '"'
                      && length($node) > 16_384
                      && length( encode_utf8($node) ) > MAX_STRING;
                    $bytes += length($wire) if $measure_bytes;
                }
            }
        }
        else {
            if ( blessed($node)
                || ( $ref ne 'HASH' && $ref ne 'ARRAY' ) )
            {
                return if $native;
                _fail( 'invalid_domain', [@path] );
            }
            my $id = refaddr($node);
            if ( $active{$id} ) {
                return if $native;
                _fail( 'invalid_domain', [@path] );
            }
            $active{$id} = 1;
            my $count =
              $ref eq 'HASH' ? scalar( keys %$node ) : scalar(@$node);
            $bytes += 2 + ( $count ? $count - 1 : 0 ) if $measure_bytes;
            if ( $ref eq 'HASH' ) {
                for my $key ( sort keys %$node ) {
                    my $klen = length($key);
                    _fail( 'domain_string_too_long', [] )
                      if $klen > 16_384
                      && length( encode_utf8($key) ) > MAX_STRING;
                    if ($measure_bytes) {
                        if ( ( $key =~ tr/\x20\x21\x23-\x5b\x5d-\x7f//c ) == 0 )
                        {
                            $bytes += $klen + 3;
                        }
                        else {
                            $bytes += length( $TREE_ENCODER->encode($key) ) + 1;
                        }
                    }
                    push @path, $key;
                    $walk->( $node->{$key} );
                    pop @path;
                }
            }
            else {
                for ( my $index = 0 ; $index < @$node ; ++$index ) {
                    push @path, $index;
                    $walk->( $node->[$index] );
                    pop @path;
                }
            }
            delete $active{$id};
        }
        _fail( 'domain_input_too_large', [] ) if $bytes > MAX_BYTES;
    };

    # Break the closure's self-reference even when validation throws.
    my $ok    = eval { $walk->($value); 1 };
    my $error = $@;
    undef $walk;
    die $error unless $ok;
}

# Cpanel exposes a character offset, not a typed error object. Count open
# containers at that offset, ignoring quoted text, to identify its depth refusal.
sub _decode_code {
    my ( $text, $error ) = @_;
    return 'invalid_domain'
      unless $error =~ /, at character offset ([0-9]+) \(before /;
    my $prefix = substr( $text, 0, $1 );
    my $depth  = 0;
    while ( $prefix =~ /"(?:\\.|[^"\\])*"|([{}\[\]])/gs ) {
        next unless defined $1;
        $depth += ( $1 eq '{' || $1 eq '[' ) ? 1 : -1;
    }
    return $depth > MAX_DEPTH + 1 ? 'domain_input_too_deep' : 'invalid_domain';
}

sub input {
    my ( $class, $document, %options ) = @_;
    my $text_input = !ref($document);
    unless ( ref($document) ) {
        Selecto::Error->throw(
            'invalid_domain',
            'domain JSON is malformed',
            { path => [] }
        ) unless defined $document;
        my $byte_count = length( encode_utf8($document) );
        _fail( 'domain_input_too_large', [] ) if $byte_count > MAX_BYTES;
        my $text = $document;
        my $ok   = eval {
            $document =
              Cpanel::JSON::XS->new->allow_nonref(0)
              ->utf8(0)
              ->max_depth( MAX_DEPTH + 1 )
              ->decode($document);
            1;
        };
        unless ($ok) {
            my $code = _decode_code( $text, "$@" );
            Selecto::Error->throw(
                $code,
                'domain JSON is malformed',
                { parser => 'Cpanel::JSON::XS', path => [] }
            );
        }
    }
    _tree( $document, $options{native}, !$text_input );
    Selecto::Error->throw(
        'invalid_domain',
        'domain must be an object',
        { path => [] }
    ) unless ref($document) eq 'HASH';
    return $document;
}

# The caller chooses the diagnostic code explicitly. Translation of native
# exception details belongs to this checker, never the generic collector.
sub findings {
    my ( $class, $error, $fallback ) = @_;
    my $code = 'invalid_domain';
    if ( blessed($error) && $error->isa('Selecto::Error') ) {
        $code = $error->code;
        my $details = $error->details;
        for my $candidate ( $details->{reason}, $details->{code} ) {
            next
              unless defined($candidate)
              && !ref($candidate)
              && $candidate =~ /\A[a-z][a-z0-9_]*\z/
              && ( $candidate =~ /_/
                || Selecto::Error->known_code($candidate) );
            $code = $candidate;
            last;
        }
    }
    return $class->exception( $error, $code, $fallback );
}

sub exception {
    my ( $class, $error, $code, $fallback ) = @_;
    my $details =
      blessed($error) && $error->isa('Selecto::Error') ? $error->details : {};
    return $details->{errors}
      if ref( $details->{errors} ) eq 'ARRAY' && @{ $details->{errors} };
    my $path = $details->{path} // (
        exists( $details->{relative_path} )
        ? [ @{ $fallback // [] }, @{ $details->{relative_path} } ]
        : $fallback
    ) // [];
    return [ { code => $code, path => $path } ];
}

sub _hash  { ref( $_[0] ) eq 'HASH'  ? { %{ $_[0] } } : {} }
sub _array { ref( $_[0] ) eq 'ARRAY' ? $_[0]          : [] }
sub _name  { defined( $_[0] ) && !ref( $_[0] ) }

# True when some string in the sorted list starts with the prefix: the first
# string not below the prefix is the only candidate.
sub _has_prefix {
    my ( $sorted, $prefix ) = @_;
    my ( $low, $high ) = ( 0, scalar @$sorted );
    while ( $low < $high ) {
        my $middle = int( ( $low + $high ) / 2 );
        if   ( $sorted->[$middle] lt $prefix ) { $low  = $middle + 1 }
        else                                   { $high = $middle }
    }
    return $low < @$sorted && index( $sorted->[$low], $prefix ) == 0;
}

# Schema 1's historical string "1" remains accepted; schema 2 requires the
# number 2. Unsupported declarations have no validated schema version.
sub version {
    my ( $class, $document ) = @_;
    my $version = $document->{schema_version};
    return 1 unless defined $version;
    return undef if ref $version;
    require Selecto::Domain::SchemaV2;
    return 2 if Selecto::Domain::SchemaV2->is_version_2($version);
    return 1 if $version eq '1';
    return undef;
}

# Additive load rules. Every check here is also applied by Domain->parse.
# Existing parser checks retain their own exception messages and ordering.
sub declarations {
    my ( $class, $doc ) = @_;
    require Selecto::Domain::SchemaV2;
    require Selecto::RuleTest;
    my $version = $class->version($doc);
    return [ { code => 'invalid_schema_version', path => ['schema_version'] } ]
      unless defined $version;
    return [] unless $version == 2;
    my @errors;
    my $error   = sub { push @errors, { code => $_[0], path => $_[1] } };
    my $source  = _hash( $doc->{source} );
    my $schemas = _hash( $doc->{schemas} );
    my $columns = _hash( $source->{columns} );
    return [] unless exists $source->{source_table};    # legacy short form
    my @relations = (
        [ ['source'], $source ],
        map { [ [ 'schemas', $_ ], _hash( $schemas->{$_} ) ] }
          sort keys %$schemas
    );

    for my $pair (@relations) {
        my ( $at, $relation ) = @$pair;
        my $cols = _hash( $relation->{columns} );
        for my $id ( sort keys %{ _hash( $relation->{associations} ) } ) {
            my $association = _hash( $relation->{associations}{$id} );
            my $path        = [ @$at, 'associations', $id ];
            my $target =
              _name( $association->{queryable} )
              ? $schemas->{ $association->{queryable} }
              : undef;
            unless ( ref($target) eq 'HASH' ) {
                $error->( 'invalid_domain', [ @$path, 'queryable' ] );
                next;
            }
            $error->( 'unknown_field', [ @$path, 'owner_key' ] )
              unless _name( $association->{owner_key} )
              && exists $cols->{ $association->{owner_key} };
            $error->( 'unknown_field', [ @$path, 'related_key' ] )
              unless _name( $association->{related_key} )
              && exists _hash( $target->{columns} )
              ->{ $association->{related_key} };
        }
    }
    my $writes = _hash( $doc->{writes} );
    for my $id ( sort keys %{ _hash( $writes->{fields} ) } ) {
        my $spec = _hash( $writes->{fields}{$id} );
        my $at   = [ 'writes', 'fields', $id ];
        $error->( 'write_field_not_found', $at ) unless exists $columns->{$id};
        $error->( 'invalid_write_field_option', $at )
          if ( $spec->{updatable}
            && ( $spec->{immutable} || $spec->{server_managed} ) )
          || ( $spec->{insertable} && $spec->{server_managed} );
        my $column   = _hash( $columns->{$id} );
        my %redacted = map { $_ => 1 } grep { _name($_) } (
            @{ _array( $doc->{redact_fields} ) },
            @{ _array( $source->{redact_fields} ) }
        );
        $error->( 'field_not_public', $at )
          if ( $spec->{updatable} || $spec->{insertable} )
          && ( $column->{redacted} || $redacted{$id}
            || Selecto::Domain::_own_marks( $doc, $id ) );
    }
    if (   exists $doc->{extensions}
        && ref( $doc->{extensions} ) eq 'HASH'
        && exists $doc->{extensions}{catalog} )
    {
        my $catalog = $doc->{extensions}{catalog};
        $error->( 'invalid_catalog', [ 'extensions', 'catalog' ] )
          unless ref($catalog) eq 'HASH';
        if ( ref($catalog) eq 'HASH' && exists $catalog->{allowed_sources} ) {
            my $allowed = $catalog->{allowed_sources};
            my %seen;
            $error->(
                'invalid_catalog',
                [ 'extensions', 'catalog', 'allowed_sources' ]
              )
              unless ref($allowed) eq 'ARRAY'
              && !grep {
                do {
                    my $item = $_;
                        !defined($item)
                      || ref($item)
                      || Selecto::RuleTest::kind($item) ne 'text'
                      || !length($item)
                      || $item =~ /[*?]/
                      || $seen{$item}++;
                }
              } @$allowed;
        }
    }

    return \@errors;
}

# Resolve rule references in the binding's actual subject context. Evidence
# and transaction objects are host-owned JSON, not domain relation columns.
# Lowered field rules retain their submitted source locations through a weak
# metadata index; that index is never part of a contract or fingerprint.
sub rule_references {
    my ( $class, $doc ) = @_;
    my $rules = _hash( $doc->{rules} );
    return [] unless ( $rules->{schema} // '' ) eq 'selecto.data_rules.v1';
    require Selecto::FieldRules;
    my $sources       = Selecto::FieldRules->_source_paths($doc);
    my $columns       = _hash( _hash( $doc->{source} )->{columns} );
    my $relationships = _hash( _hash( $doc->{writes} )->{relationships} );
    my @errors;
    my $known = sub {
        my ( $path, $scope, $action ) = @_;
        return 1 unless ref($path) eq 'ARRAY' && @$path && _name( $path->[0] );
        return 1 if $scope eq 'evidence' || $scope eq 'transaction';
        return
          exists(
            _hash( _hash( _hash( $doc->{actions} )->{$action} )->{inputs} )
              ->{ $path->[0] } )
          if $scope eq 'action_input' && _name($action);
        return 1 unless $scope eq 'input' || $scope eq 'candidate';
        return exists( $columns->{ $path->[0] } )
          || exists( $relationships->{ $path->[0] } );
    };
    for my $id ( sort keys %{ _hash( $rules->{bindings} ) } ) {
        my $binding = _hash( $rules->{bindings}{$id} );
        my $subject = _hash( $binding->{subject} );
        my $scope   = $subject->{scope} // '';
        my $action  = $subject->{action};
        my $rule_id = _hash( $binding->{rule} )->{id};
        my $source  = _name($rule_id) ? $sources->{$rule_id} : undef;
        unless ( $known->( $subject->{path}, $scope, $action ) ) {
            my $path = $source
              // [ 'rules', 'bindings', $id, 'subject', 'path' ];
            my $code = 'invalid_data_rules_contract';
            if (   $source
                && @$source >= 3
                && $source->[0] eq 'writes'
                && $source->[1] eq 'fields' )
            {
                $path = [ @$source[ 0 .. 2 ] ];
                $code = 'write_field_not_found';
            }
            push @errors, { code => $code, path => $path };
            next;
        }
        my @tests;
        if ( _name($rule_id)
            && exists( _hash( $rules->{definitions} )->{$rule_id} ) )
        {
            push @tests,
              [
                _hash( $rules->{definitions}{$rule_id} )->{test},
                $source // [ 'rules', 'definitions', $rule_id, 'test' ]
              ];
        }
        push @tests,
          [ $binding->{condition}, [ 'rules', 'bindings', $id, 'condition' ] ]
          if exists $binding->{condition};
        while ( my $entry = pop @tests ) {
            my ( $test, $path ) = @$entry;
            next unless ref($test) eq 'HASH';
            if (   ( $test->{op} // '' ) eq 'path.test'
                || ( $test->{op} // '' ) eq 'value.compare_path' )
            {
                push @errors,
                  {
                    code => 'invalid_related_value_rule',
                    path => $source // [ @$path, 'path' ]
                  }
                  unless $known->( $test->{path}, $scope, $action );
            }
            push @tests, [ $test->{test}, [ @$path, 'test' ] ]
              if ref( $test->{test} ) eq 'HASH';
            push @tests, [ $test->{rule}, [ @$path, 'rule' ] ]
              if ref( $test->{rule} ) eq 'HASH';
            push @tests,
              map { [ $test->{rules}[$_], [ @$path, 'rules', $_ ] ] }
              0 .. $#{ _array( $test->{rules} ) };
        }
    }
    return \@errors;
}

my %SUGGESTION = (
    invalid_tenant_field       =>
      'List the tenant column in the fields and columns of its table.',
    invalid_tenant_write_field =>
      'Name a distinct column declared in source.columns.',
    invalid_tenant_pin =>
      'Use a declared root column and a scalar equality value.',
    unknown_domain_key =>
      'Correct the spelling or remove the key. For hidden_fields, write redact_fields.',
    writes_scope_tenant_removed =>
      'Move tenancy to the top-level tenant declaration.',
    fields_removed =>
      'Remove fields and declare columns; use field_order for ordering.',
    tenant_field_removed      => 'Declare root tenancy in tenant.field.',
    invalid_field_order       => 'List every column exactly once.',
    domain_schema_deprecated  => 'Migrate this document to schema version 2.',
    missing_field_description => 'Add a concise description to this column.',
    unused_schema             =>
      'Remove the unused schema or reference it from an association.',
    unused_join => 'Remove the unused join or select a field through it.',
    invalid_write_field_option =>
      'Remove conflicting writable and immutable or server-managed flags.',
    domain_input_too_large =>
      'Reduce the UTF-8 document to at most 16777216 bytes.',
    domain_input_too_deep =>
      'Reduce nesting to at most 64 levels below the root.',
    domain_string_too_long =>
      'Reduce each string and object key to at most 65536 UTF-8 bytes.',
);

sub diagnostic {
    my ( $class, $finding, $severity ) = @_;
    my $code    = $finding->{code};
    my $path    = $finding->{path} // [];
    my $pointer = join '',
      map { my $s = "$_"; $s =~ s/~/~0/g; $s =~ s!/!~1!g; "/$s" } @$path;
    return {
        code     => $code,
        severity => $severity,
        path     => $path,
        pointer  => $pointer,
        message  => defined $finding->{reason} ? qq{At "$pointer", $finding->{reason}}
        : $severity eq 'error' ? "Domain validation failed: $code."
        : "Domain authoring advice: $code.",
        suggestion => $finding->{fix} // ( defined $finding->{add} ? "Add $finding->{add}." : undef )
          // $SUGGESTION{$code}
          // 'Correct this declaration using the domain schema and the diagnostic code.'
    };
}

sub _compare {
    my ( $left_finding, $right_finding ) = @_;
    my ( $left_path, $right_path ) =
      ( $left_finding->{path}, $right_finding->{path} );
    for my $index (
        0 .. ( @$left_path < @$right_path ? $#$left_path : $#$right_path ) )
    {
        my ( $left, $right ) = ( $left_path->[$index], $right_path->[$index] );
        my ( $ln,   $rn )    = (
            $left_finding->{indices}[$index],
            $right_finding->{indices}[$index]
        );
        my $order =
            $ln && $rn ? $left <=> $right
          : $ln || $rn ? ( $ln ? -1 : 1 )
          :   encode( 'UTF-16BE', $left ) cmp encode( 'UTF-16BE', $right );
        return $order if $order;
    }
    return @$left_path <=> @$right_path
      || $left_finding->{code} cmp $right_finding->{code};
}

# Path types come from container identity, not scalar implementation flags.
sub _typed_path {
    my ( $finding, $doc ) = @_;
    my ( $node, @path, @indices ) = ($doc);
    for my $token ( @{ $finding->{path} // [] } ) {
        last unless defined($token) && !ref($token);
        my $index = ref($node) eq 'ARRAY' && $token =~ /\A(?:0|[1-9][0-9]*)\z/;
        my $key   = $index ? 0 + $token : "$token";
        push @path,    $key;
        push @indices, $index;
        $node =
          $index ? $node->[$key] : ref($node) eq 'HASH' ? $node->{$key} : undef;
    }
    return { %$finding, path => \@path, indices => \@indices };
}

sub adapter_findings {
    my ( $class, $configuration ) = @_;
    eval {
        my $config = $class->input($configuration);
        my $name   = $config->{adapter};
        Selecto::Error->throw( 'invalid_adapter', 'unknown adapter' )
          unless _name($name)
          && $name =~ /\A(?:postgresql|sqlite|mysql|mariadb|duckdb)\z/;
        my %allowed = map { $_ => 1 }
          qw(adapter context db_context allowed_roles allowed_settings tenant_binding);
        Selecto::Error->throw( 'invalid_db_context',
            'unknown adapter configuration member' )
          if grep { !$allowed{$_} } keys %$config;

        # DBContext's static admission needs declarations and the adapter
        # identity only. No DBI handle or adapter construction is involved.
        my $adapter = bless {%$config}, 'Selecto::Domain::Check::AdapterConfig';
        require Selecto::DBContext;
        Selecto::DBContext->configure($adapter);
        Selecto::DBContext->validate( $adapter, $config->{context} );
        1;
    } or do {
        my $findings = $class->findings( $@, [] );
        return $findings;
    };
    return [];
}

sub _collect_warnings {
    my ( $class, $doc, $prefix, $warnings ) = @_;
    return unless ref($doc) eq 'HASH';
    push @$warnings,
      {
        code => 'domain_schema_deprecated',
        path => [ @$prefix, 'schema_version' ]
      }
      if defined( $class->version($doc) ) && $class->version($doc) == 1;
    my $source  = _hash( $doc->{source} );
    my $schemas = _hash( $doc->{schemas} );
    my ( %used, %schema_ids_by_table );
    for my $id ( keys %$schemas ) {
        my $table = _hash( $schemas->{$id} )->{source_table};
        push @{ $schema_ids_by_table{$table} }, $id if _name($table);
    }

    for my $pair (
        [ ['source'], $source ],
        map { [ [ 'schemas', $_ ], _hash( $schemas->{$_} ) ] }
        sort keys %$schemas
      )
    {
        my ( $at, $rel ) = @$pair;
        my $cols = _hash( $rel->{columns} );
        push @$warnings, map {
            {
                code => 'missing_field_description',
                path => [ @$prefix, @$at, 'columns', $_, 'description' ]
            }
          }
          grep {
            my $description = _hash( $cols->{$_} )->{description};
            !defined($description)
              || ( !ref($description)
                && Selecto::RuleTest::kind($description) eq 'text'
                && $description eq '' )
          } sort keys %$cols;
        for my $association ( values %{ _hash( $rel->{associations} ) } ) {
            next unless ref($association) eq 'HASH';
            my $queryable = $association->{queryable};
            $used{$queryable} = 1 if _name($queryable);
            my $through = _hash( $association->{through} );
            if ( exists $through->{table} && _name( $through->{table} ) ) {
                $used{$_} = 1
                  for @{ $schema_ids_by_table{ $through->{table} } // [] };
            }
        }
    }
    for my $group ( values %{ _hash( $doc->{query_members} ) } ) {
        for my $member ( values %{ _hash($group) } ) {
            my $source = _hash($member)->{source};
            $used{$source} = 1 if _name($source);
        }
    }
    push @$warnings,
      map { { code => 'unused_schema', path => [ @$prefix, 'schemas', $_ ] } }
      grep { !$used{$_} } sort keys %$schemas;

    # Names sharing a prefix are contiguous once sorted, so each join needs
    # one binary search per prefix rather than a scan of every selection.
    my @selected = sort grep { _name($_) } (
        @{ _array( $doc->{default_selected} ) },
        @{ _array( $doc->{required_selected} ) }
    );
    push @$warnings, map {
        my $join = $_;
        { code => 'unused_join', path => [ @$prefix, 'joins', $join ] }
      }
      grep {
        !_has_prefix( \@selected, "$_." )
          && !_has_prefix( \@selected, "join.$_." )
      } sort keys %{ _hash( $doc->{joins} ) };

    if (   ref( $doc->{writes} ) eq 'HASH'
        && ref( $doc->{writes}{relationships} ) eq 'HASH' )
    {
        for my $id ( sort keys %{ $doc->{writes}{relationships} } ) {
            my $spec = $doc->{writes}{relationships}{$id};
            next unless ref($spec) eq 'HASH' && ref( $spec->{domain} ) eq 'HASH';
            $class->_collect_warnings(
                $spec->{domain},
                [ @$prefix, 'writes', 'relationships', $id, 'domain' ],
                $warnings
            );
        }
    }
    if (   ref( $doc->{source} ) eq 'HASH'
        && ref( $doc->{source}{associations} ) eq 'HASH' )
    {
        for my $id ( sort keys %{ $doc->{source}{associations} } ) {
            my $assoc = $doc->{source}{associations}{$id};
            next
              unless ref($assoc) eq 'HASH'
              && ref( $assoc->{write} ) eq 'HASH'
              && ref( $assoc->{write}{domain} ) eq 'HASH';
            $class->_collect_warnings(
                $assoc->{write}{domain},
                [ @$prefix, 'source', 'associations', $id, 'write', 'domain' ],
                $warnings
            );
        }
    }
}

sub check {
    my ( $class, $domain_class, $document, %options ) = @_;
    my ( @errors, @warnings, @notes, $raw, $loaded );
    eval { $raw = $class->input($document); 1 }
      or push @errors, @{ $class->findings( $@, [] ) };
    if ($raw) {
        no warnings 'once';
        require Selecto::Domain::SchemaV2;
        push @errors, @{ $class->declarations($raw) };
        Selecto::Validation::Collector->scope(
            \@errors,
            sub { $class->findings(@_) },
            sub {
                local $Selecto::Domain::BUILDING = 1;
                Selecto::Validation::Collector->capture(
                    sub { $loaded = $domain_class->_parse($raw) }, [] );
                if ( !Selecto::Validation::Collector->current->{nested_checked} )
                {
                    Selecto::Domain::_load_nested_domains( $raw, 1,
                        dry_run => 1 );
                }
            }
        );
        $class->_collect_warnings( $raw, [], \@warnings );
        require Selecto::Domain::Check::Paths;
        my $paths = Selecto::Domain::Check::Paths->findings( $raw, text => !ref($document), tenants => \my $tenants );
        push @notes, 'No table of this domain declares a tenant column, so its tenant paths were not checked.'
          unless $tenants;
        push @errors,   grep { $_->{refused} } @$paths;
        push @warnings, grep { !$_->{refused} } @$paths;
    }
    my @adapter_errors =
      exists $options{adapter_config}
      ? map { _typed_path( $_, $options{adapter_config} ) }
      @{ $class->adapter_findings( $options{adapter_config} ) }
      : ();
    @errors   = map { _typed_path( $_, $raw ) } @errors;
    @warnings = map { _typed_path( $_, $raw, undef ) } @warnings;
    my ( %seen, %seen_warnings );
    @errors = sort { _compare( $a, $b ) } grep {
        !$seen{ JSON::PP->new->canonical->encode(
                [ $_->{path} // [], $_->{code} ]
            )
        }++
    } @errors;
    @warnings = sort { _compare( $a, $b ) } grep {
        !$seen_warnings{ JSON::PP->new->canonical->encode(
                [ $_->{path} // [], $_->{code} ]
            )
        }++
    } @warnings;

    # Perl's legacy name admission stringifies scalar names. Report that
    # public name as JSON text, preserving the result's wire type.
    my $domain_name = $raw && _name( $raw->{name} ) ? $raw->{name} : undef;
    $domain_name = "$domain_name" if defined $domain_name;
    my $result = {
        valid  => @errors || @adapter_errors ? JSON::PP::false : JSON::PP::true,
        domain => $domain_name,
        schema_version => $raw ? $class->version($raw) : undef,
        errors   => [ map { $class->diagnostic( $_, 'error' ) } @errors ],
        warnings => [ map { $class->diagnostic( $_, 'warning' ) } @warnings ]
    };
    $result->{notes} = \@notes if @notes;
    $result->{adapter_errors} = [
        map  { $class->diagnostic( $_, 'error' ) }
        sort { _compare( $a, $b ) } @adapter_errors
      ]
      if exists $options{adapter_config};
    $result->{fingerprint} =
      $class->version($raw) == 2 ? $loaded->fingerprint : undef
      if !@errors && !@adapter_errors && $loaded;
    return $result;
}

package Selecto::Domain::Check::AdapterConfig;
sub name { $_[0]{adapter} }
1;
