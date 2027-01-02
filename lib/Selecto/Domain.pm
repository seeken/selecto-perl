package Selecto::Domain;

use 5.034;
use strict;
use warnings;
use Digest::SHA                  qw(sha256_hex);
use Encode                       qw(encode_utf8);
use JSON::PP                     ();
use Hash::Util::FieldHash        qw(fieldhash);
use Scalar::Util                 qw(blessed refaddr);
use Selecto::CanonicalJSON       ();
use Selecto::Domain::Loaded      ();
use Selecto::Domain::V3::Decode  ();
use Selecto::Domain::V3::Check   ();
use Selecto::Domain::V3::Compile ();
use Selecto::Error               ();
use Selecto::ConfiguredDomain    ();
use Selecto::DataRules           ();
use Selecto::Write::Scope        ();
use Selecto::Write::Limits       ();
use Selecto::PathAliases         ();

# Detached editable copies, including when the source is a sealed private view.
sub dclone { return Selecto::Domain::Loaded::snapshot( $_[0] ); }
our $BUILDING;
our $DERIVED_TENANT_FAMILY;

sub _loaded {
    return $BUILDING ? $_[0] : Selecto::Domain::Loaded->seal( $_[0] );
}

fieldhash my %DERIVED;
fieldhash my %V3_ASSOCIATIONS;

sub _derived {
    my ( $self, $key, $build ) = @_;
    my $memo = $DERIVED{$self};
    return $memo->{$key} if $memo && exists $memo->{$key};
    my $value = $build->($self);
    $DERIVED{$self}{$key} = $value
      if Selecto::Domain::Loaded::is_sealed($self);
    return $value;
}

sub _clone_with_rules {
    my ( $raw, %options ) = @_;
    return Selecto::Domain::V3::Decode->copy($raw);
}

# ---------------------------------------------------------------------------
# Constructors: parse, new, check, compose
# ---------------------------------------------------------------------------

sub check {
    my ( $class, $document, %options ) = @_;
    require Selecto::Domain::Check;
    return Selecto::Domain::Check->check( $class, $document, %options );
}

sub parse {
    my ( $class, $document, %options ) = @_;
    return $class->_load( $document, 1, %options );
}

# Internal constructor used for compiled owned child relationship domains
# and re-rooted sub-domains.
sub _parse_part {
    my ( $class, $document, %options ) = @_;
    if ( ref($document) eq 'HASH' && $document->{_v3_internal_child} ) {
        my $nested = $BUILDING;
        local $BUILDING = 1;
        my $domain = $class->_build_internal_child($document);
        return $nested ? $domain : Selecto::Domain::Loaded->seal($domain);
    }
    return $class->_load( $document, 0, %options );
}

sub _load {
    my ( $class, $document, $whole, %options ) = @_;
    my $nested = $BUILDING;
    local $BUILDING = 1;

    my $raw = Selecto::Domain::V3::Decode->decode($document);
    my $non_doubles =
      !ref($document)
      ? Selecto::Domain::V3::Decode->scan_non_doubles($document)
      : undef;
    my $errors = Selecto::Domain::V3::Check->check_raw(
        $raw,
        non_doubles        => $non_doubles,
        parser_diagnostics => 1
    );
    if (@$errors) {
        my $first = $errors->[0];
        my $code  = $first->{cause} // (
            $first->{code} eq 'unknown_domain_key'
            ? 'unknown_domain_key'
            : 'invalid_domain'
        );
        require Selecto::Domain::Check;
        Selecto::Error->throw(
            $code,
            "domain v3: $first->{code}"
              . (
                defined( $first->{pointer} )
                  && length( $first->{pointer} ) ? " at $first->{pointer}" : ''
              ),
            {
                reason  => $first->{code},
                pointer => $first->{pointer} // '',
                path    => Selecto::Domain::Check::_pointer_to_path(
                    $first->{pointer} // ''
                ),
                errors => $errors,
            }
        );
    }

    my $compiled = Selecto::Domain::V3::Compile->compile($raw);
    my $domain   = $class->_build_from_v3($compiled);
    return $nested ? $domain : Selecto::Domain::Loaded->seal($domain);
}

# Programmatic constructor: builds a canonical Domain v3 document and parses it.
# Per "Silence is a question", `rows` MUST be declared explicitly.
sub new {
    my ( $class, %args ) = @_;
    Selecto::Error->throw(
        'invalid_domain',
        'Domain->new requires rows ({"tenant": "..."} or "shared" or "owned")',
        {
            reason  => 'rows_missing',
            pointer => '/source/rows',
            path    => [ 'source', 'rows' ]
        }
    ) unless exists $args{rows};

    my $required_predicate = delete $args{required_predicate};

    my $raw_cols = $args{columns} // $args{fields};
    Selecto::Error->throw( 'invalid_domain',
        'Domain->new requires columns or fields' )
      unless ref($raw_cols) eq 'HASH' && keys %$raw_cols;

    my %columns;
    for my $cname ( sort keys %$raw_cols ) {
        my $cval = $raw_cols->{$cname};
        if ( ref($cval) eq 'HASH' ) {
            $columns{$cname} = Selecto::Domain::V3::Decode->copy($cval);
        }
        elsif ( defined($cval) && !ref($cval) ) {
            $columns{$cname} = { type => "$cval" };
        }
        else {
            Selecto::Error->throw( 'invalid_domain',
                "column $cname must be a type string or column object" );
        }
    }

    my $pk = $args{primary_key}
      // ( exists( $columns{id} ) ? 'id' : ( sort keys %columns )[0] );

    my %source = (
        source_table => $args{source_table} // $args{table},
        primary_key  => $pk,
        rows         => $args{rows},
        columns      => \%columns,
    );
    $source{field_order} = $args{field_order} if exists $args{field_order};
    $source{source_kind} = $args{source_kind} if exists $args{source_kind};
    Selecto::Error->throw( 'unknown_domain_key',
        'configure FTS5 indexes on the SQLite adapter' )
      if exists $args{fts5_index};
    $source{label_field}  = $args{label_field}  if exists $args{label_field};
    $source{lookup}       = $args{lookup}       if exists $args{lookup};
    $source{row_revision} = $args{row_revision} if exists $args{row_revision};
    $source{unique_keys}  = $args{unique_keys}  if exists $args{unique_keys};
    $source{rules}        = $args{rules}        if exists $args{rules};

    if ( exists $args{associations} ) {
        $source{associations} =
          _normalize_new_associations( $args{associations} );
    }

    my %doc = (
        schema_version => 3,
        name           => $args{name},
        source         => \%source,
    );
    for my $top (
        qw(
        domain_version label description synonyms tenants schemas
        default_selected required_selected required_order_by required_group_by
        required_filters hidden_paths filters functions database_extensions
        query_library ratio_measures retarget pagination writes actions
        imports events published_views json_schemas path_aliases
        capabilities extensions annotations
        )
      )
    {
        $doc{$top} = $args{$top} if exists $args{$top};
    }

    my $domain = $class->parse( \%doc );
    $domain = $domain->with_required_predicate($required_predicate)
      if defined $required_predicate;
    return $domain;
}

sub _normalize_new_associations {
    my ($assocs) = @_;
    Selecto::Error->throw( 'invalid_domain', 'associations must be an object' )
      unless ref($assocs) eq 'HASH';
    my %out;
    for my $aname ( sort keys %$assocs ) {
        my $a = $assocs->{$aname};
        Selecto::Error->throw( 'invalid_domain',
            "association $aname must be an object" )
          unless ref($a) eq 'HASH';
        my %copy = %{ Selecto::Domain::V3::Decode->copy($a) };
        if ( !exists( $copy{to} )
            && ( exists( $copy{table} ) || exists( $copy{source_table} ) ) )
        {
            my %inline;
            $inline{source_table} = delete $copy{source_table}
              // delete $copy{table};
            $inline{rows}        = delete $copy{rows} if exists $copy{rows};
            $inline{primary_key} = delete $copy{primary_key}
              if exists $copy{primary_key};
            $inline{fields}  = delete $copy{fields}  if exists $copy{fields};
            $inline{columns} = delete $copy{columns} if exists $copy{columns};
            $inline{associations} = delete $copy{associations}
              if exists $copy{associations};
            $copy{to} = \%inline;
        }
        if (  !exists( $copy{on} )
            && defined( $copy{owner_key} )
            && defined( $copy{related_key} ) )
        {
            my $ok = delete $copy{owner_key};
            my $rk = delete $copy{related_key};
            $copy{on} = { $ok => $rk };
        }
        if ( exists( $copy{join_type} ) && !exists( $copy{join} ) ) {
            $copy{join} = delete $copy{join_type};
        }
        $copy{join}        //= 'left';
        $copy{cardinality} //= 'one';
        if ( ref( $copy{to} ) eq 'HASH' ) {
            my $t = $copy{to};
            if ( exists( $t->{table} ) && !exists( $t->{source_table} ) ) {
                $t->{source_table} = delete $t->{table};
            }
            if ( ref( $t->{fields} ) eq 'HASH' && !exists( $t->{columns} ) ) {
                my $f = delete $t->{fields};
                $t->{columns} = {
                    map {
                        $_ => (
                            ref( $f->{$_} ) eq 'HASH'
                            ? $f->{$_}
                            : { type => "$f->{$_}" }
                        )
                      }
                      keys %$f
                };
            }
            if (  !exists( $t->{primary_key} )
                && ref( $t->{columns} ) eq 'HASH'
                && keys %{ $t->{columns} } )
            {
                $t->{primary_key} =
                  exists( $t->{columns}{id} )
                  ? 'id'
                  : ( sort keys %{ $t->{columns} } )[0];
            }
            if ( exists $t->{associations} ) {
                $t->{associations} =
                  _normalize_new_associations( $t->{associations} );
            }
        }
        $out{$aname} = \%copy;
    }
    return \%out;
}

sub compose {
    my ( $invocant, @args )     = @_;
    my ( $base,     @overlays ) = ref($invocant) ? ( $invocant, @args ) : @args;
    require Selecto::Domain::Overlay;
    return Selecto::Domain::Overlay->compose( $base, @overlays );
}

# ---------------------------------------------------------------------------
# Internal v3 Compilation -> Selecto::Domain + Selecto::Domain::Association
# ---------------------------------------------------------------------------

sub _quote_sql_ident {
    my ($ident) = @_;
    return undef unless defined $ident;
    my $q = "$ident";
    $q =~ s/"/""/g;
    return qq{"$q"};
}

sub _quote_sql_table {
    my ($table) = @_;
    return unless defined $table;
    return join( '.', map { _quote_sql_ident($_) } split /\./, "$table", -1 );
}

sub _precompute_sql_meta {
    my ( $table, $pk, $fields, $writes ) = @_;
    my $quoted_table = _quote_sql_table($table);
    my $quoted_pk =
      ref($pk) eq 'ARRAY'
      ? [ map { _quote_sql_ident($_) } @$pk ]
      : _quote_sql_ident($pk);
    my %quoted_fields;
    if ( ref($fields) eq 'HASH' ) {
        for my $fname ( keys %$fields ) {
            $quoted_fields{$fname} = _quote_sql_ident($fname);
        }
    }
    my $w = ref($writes) eq 'HASH' ? $writes : {};
    return (
        quoted_table   => $quoted_table,
        quoted_pk      => $quoted_pk,
        _quoted_fields => \%quoted_fields,
        _write_insert  => ref( $w->{insert} ) eq 'HASH' ? 1 : 0,
        _write_update  => ref( $w->{update} ) eq 'HASH' ? 1 : 0,
        _write_delete  => ref( $w->{delete} ) eq 'HASH' ? 1 : 0,
    );
}

sub _build_from_v3 {
    my ( $class, $compiled ) = @_;
    my $v3          = $compiled->{v3_document};
    my $runtime_doc = $compiled->{runtime_doc};
    my $tables      = $compiled->{tables};
    my $root_tbl    = $tables->{source};

# Lower table / column / action-input / owned-child Data Rules into Selecto::DataRules
    require Selecto::FieldRules;
    my ( $lowered, $rule_origins ) =
      Selecto::FieldRules->lower( $runtime_doc, shared => 1 );
    $runtime_doc = $lowered;

    my $source_rel = $runtime_doc->{source};
    my $fields     = _fields_from_relation($source_rel);

    my $root_assocs =
      _build_associations_for_relation( $source_rel,
        $runtime_doc->{schemas} // {},
        $tables, '' );

    my $scopes      = $compiled->{scopes} // {};
    my $all_tenants = $compiled->{all_tenants} ? 1 : 0;
    my $is_shared   = $compiled->{shared}      ? 1 : 0;
    my $tenant_col  = $scopes->{tenant};
    my $tenant_req  = 0;

    my $rules =
      defined( $runtime_doc->{rules} )
      ? Selecto::DataRules->parse( $runtime_doc->{rules} )
      : undef;
    $rules->{origins} = $rule_origins if $rules && $rule_origins;

    my $annotations = $compiled->{annotations} // {};
    my $explorer =
      ref( $annotations->{explorer} ) eq 'HASH' ? $annotations->{explorer} : {};

    my $self = bless {
        schema_version     => 3,
        name               => $v3->{name},
        label              => $v3->{label},
        description        => $v3->{description},
        table              => $root_tbl->{source_table},
        fields             => $fields,
        associations       => $root_assocs,
        _preserves_targets => scalar(
            grep { $_->join_type =~ /\A(?:right|full)\z/ } values %$root_assocs
        ),
        primary_key => ref( $root_tbl->{primary_key} ) eq 'ARRAY'
        ? [ @{ $root_tbl->{primary_key} } ]
        : $root_tbl->{primary_key},
        rows => ref( $root_tbl->{rows} ) eq 'HASH' ? { %{ $root_tbl->{rows} } }
        : $root_tbl->{rows},
        scopes => {%$scopes},
        _precompute_sql_meta(
            $root_tbl->{source_table}, $root_tbl->{primary_key},
            $fields,                   $compiled->{v3_writes},
        ),
        all_tenants         => $all_tenants,
        is_shared           => $is_shared,
        write_shared        => $is_shared,
        tenant_field        => $tenant_col,
        tenant_required     => $tenant_req,
        required_predicate  => undef,
        v3_required_filters => [],
        v3_document         => $v3,
        v3_tables           => $tables,
        derived_tables      => $compiled->{derived_tables} // {},
        hidden_assocs       => $compiled->{hidden_assocs}  // {},
        v3_writes           => $compiled->{v3_writes}      // {},
        v3_actions          => $compiled->{v3_actions}     // {},
        v3_functions        => $compiled->{v3_functions}   // {},
        annotations         => $annotations,
        contract            => $runtime_doc,
        canonical_schemas   => $runtime_doc->{schemas} // {},
        canonical_joins     => $runtime_doc->{joins}   // {},
        rules               => $rules,
        query_library       => $runtime_doc->{query_library} // {},
        components          => do {
            my $base_c =
              ref( $runtime_doc->{components} ) eq 'HASH'
              ? Selecto::Domain::V3::Decode->copy( $runtime_doc->{components} )
              : {};
            if ( ref( $explorer->{components} ) eq 'HASH' ) {
                for my $k ( keys %{ $explorer->{components} } ) {
                    $base_c->{$k} = Selecto::Domain::V3::Decode->copy(
                        $explorer->{components}{$k} );
                }
            }
            $base_c;
        },
        editors => ref( $explorer->{editors} ) eq 'HASH'
        ? Selecto::Domain::V3::Decode->copy( $explorer->{editors} )
        : {},
        detail_actions => ref( $explorer->{detail_actions} ) eq 'HASH'
        ? Selecto::Domain::V3::Decode->copy( $explorer->{detail_actions} )
        : {},
        co_domains          => {},
        domain_dependencies => [],
        operations          => {},
        experiences         => {},
    }, $class;

    # Multi-scope tenant family when >1 scope declared (or derived)
    if ( !$all_tenants && keys(%$scopes) > 1 && defined($tenant_col) ) {
        my ($other) = grep { $_ ne 'tenant' } sort keys %$scopes;
        $self->{_tenant_family} = {
            tenant => $tenant_col,
            site   => $scopes->{$other},
            root   => 1,
            scopes => {%$scopes},
        };
    }
    elsif ( !$all_tenants && ref($DERIVED_TENANT_FAMILY) eq 'HASH' ) {
        $self->{_tenant_family} = { %$DERIVED_TENANT_FAMILY, root => 0, };
    }

    # Write tenant scope and may_leave
    if ( !$all_tenants && defined($tenant_col) ) {
        $self->{write_tenant_scope} = {
            required     => 1,
            field        => $tenant_col,
            satisfied_by => ['trusted_context'],
        };
    }
    if (   ref( $v3->{writes} ) eq 'HASH'
        && ref( $v3->{writes}{update} ) eq 'HASH'
        && ref( $v3->{writes}{update}{may_leave} ) eq 'ARRAY' )
    {
        $self->{write_may_leave} = [ @{ $v3->{writes}{update}{may_leave} } ];
    }

    # Path aliases
    if ( ref( $v3->{path_aliases} ) eq 'HASH' && keys %{ $v3->{path_aliases} } )
    {
        $self->{path_aliases} = { %{ $v3->{path_aliases} } };
        $Selecto::PathAliases::DECLARED = 1;
    }

    # Apply required_filters
    if ( ref( $v3->{required_filters} ) eq 'ARRAY'
        && @{ $v3->{required_filters} } )
    {
        _apply_v3_required_filters( $self, $v3->{required_filters} );
    }

    # Validate query_library, ratio_measures, retarget if present
    $self->validate_query_library if keys %{ $self->{query_library} };
    if ( exists $v3->{ratio_measures} ) {
        require Selecto::RatioMeasures;
        Selecto::RatioMeasures->definitions($self);
    }

  # Compute normative Domain v3 fingerprint (RFC 8785 JCS excluding annotations)
    $self->{fingerprint}       = Selecto::Domain::V3::Decode->fingerprint($v3);
    $self->{bare_fingerprint}  = $self->{fingerprint} =~ s/\Asha256://r;
    $self->{_base_fingerprint} = $self->{fingerprint};

    return $self;
}

# Build a lightweight Selecto::Domain for an owned child relationship table
# (used by Write::Graph and nested write execution).
sub _build_internal_child {
    my ( $class, $doc ) = @_;
    my $source_rel = $doc->{source};
    my $fields     = _fields_from_relation($source_rel);
    my $scopes =
      ref( $source_rel->{scopes} ) eq 'HASH' ? $source_rel->{scopes} : {};
    my $rows = $source_rel->{rows};
    my $is_shared =
      ( !ref($rows) && defined($rows) && $rows eq 'shared' ) ? 1 : 0;
    my $tenant_col = $scopes->{tenant};

    my $rules =
      defined( $doc->{rules} )
      ? Selecto::DataRules->parse( $doc->{rules} )
      : undef;

    my $child_assocs =
      _build_associations_for_relation( $source_rel, $doc->{schemas} // {},
        {}, '' );

    my $self = bless {
        schema_version => 3,
        name           => $doc->{name},
        table          => $source_rel->{source_table},
        fields         => $fields,
        associations   => $child_assocs,
        primary_key    =>
          Selecto::Domain::V3::Decode->copy( $source_rel->{primary_key} ),
        rows                => Selecto::Domain::V3::Decode->copy($rows),
        scopes              => Selecto::Domain::V3::Decode->copy($scopes),
        all_tenants         => 0,
        is_shared           => $is_shared,
        write_shared        => $is_shared,
        tenant_field        => $tenant_col,
        tenant_required     => defined($tenant_col) ? 1 : 0,
        required_predicate  => undef,
        v3_required_filters => [],
        v3_document         => undef,
        v3_tables           => {},
        derived_tables      => {},
        hidden_assocs       => {},
        v3_writes           => {},
        v3_actions          => {},
        v3_functions        => {},
        annotations         => {},
        contract            => $doc,
        canonical_schemas   => $doc->{schemas} // {},
        canonical_joins     => {},
        rules               => $rules,
        query_library       => {},
        components          => {},
        editors             => {},
        detail_actions      => {},
        co_domains          => {},
        domain_dependencies => [],
        operations          => {},
        experiences         => {},
    }, $class;

    if ( defined $tenant_col ) {
        $self->{write_tenant_scope} = {
            required     => 1,
            field        => $tenant_col,
            satisfied_by => ['trusted_context'],
        };
    }

    if ( ref( $doc->{required_filters} ) eq 'ARRAY'
        && @{ $doc->{required_filters} } )
    {
        _apply_v3_required_filters( $self, $doc->{required_filters} );
    }

    $self->_refresh_fingerprint;
    return $self;
}

sub _fields_from_relation {
    my ($rel) = @_;
    my %fields;
    my $cols = $rel->{columns} // {};
    for my $cname ( keys %$cols ) {
        $fields{$cname} = $cols->{$cname}{type};
    }
    return \%fields;
}

sub _build_associations_for_relation {
    my ( $rel, $schemas, $tables, $prefix ) = @_;
    my $raw_assocs = $rel->{associations} // {};
    my %assocs;
    for my $aname ( sort keys %$raw_assocs ) {
        my $a       = $raw_assocs->{$aname};
        my $to_sn   = $a->{queryable};
        my $target  = $schemas->{$to_sn} or next;
        my $tfields = _fields_from_relation($target);
        my $derived = $target->{derived};

        my %val = (
            table              => $target->{source_table},
            fields             => $tfields,
            owner_key          => $a->{owner_key},
            related_key        => $a->{related_key},
            target_primary_key => $target->{primary_key},
            cardinality        => $a->{cardinality},
            join_type          => $a->{join},
            join_mode          => $a->{join},
            queryable          => $to_sn,
            hidden             => $a->{hidden} ? 1 : 0,
        );
        $val{on}            = $a->{on}            if exists $a->{on};
        $val{ownership}     = $a->{ownership}     if exists $a->{ownership};
        $val{key_compare}   = $a->{key_compare}   if exists $a->{key_compare};
        $val{through}       = $a->{through}       if exists $a->{through};
        $val{v3_where}      = $a->{v3_where}      if exists $a->{v3_where};
        $val{source_scopes} = $a->{source_scopes} if exists $a->{source_scopes};
        $val{target_scopes} = $a->{target_scopes} if exists $a->{target_scopes};
        $val{scope_pairs}   = $a->{scope_pairs}   if exists $a->{scope_pairs};
        $val{unbound_target_scopes} = $a->{unbound_target_scopes}
          if exists $a->{unbound_target_scopes};
        $val{source_tenant_field} = $a->{source_tenant_field}
          if exists $a->{source_tenant_field};
        $val{target_tenant_field} = $a->{target_tenant_field}
          if exists $a->{target_tenant_field};
        $val{source_scope_key} = $a->{source_scope_key}
          if exists $a->{source_scope_key};
        $val{target_scope_key} = $a->{target_scope_key}
          if exists $a->{target_scope_key};
        $val{target_shared} = $a->{target_shared} if exists $a->{target_shared};
        $val{target_owned_rows} = $a->{target_owned_rows}
          if exists $a->{target_owned_rows};
        $val{derived}    = $derived if defined $derived;
        $val{conditions} = $a->{conditions}
          if ref( $a->{conditions} ) eq 'ARRAY' && @{ $a->{conditions} };

        if ( defined( $target->{values} ) ) {
            $val{values} = $target->{values};
            $val{value_fields} =
              [ @{ $target->{fields} // [ sort keys %$tfields ] } ];
        }
        for my $wk (
            qw(v3_write v3_left_out v3_min_items v3_max_items v3_max_changes v3_unique_by v3_identity)
          )
        {
            $val{$wk} = $a->{$wk} if exists $a->{$wk};
        }
        $val{naive_utc} = [
            grep {
                ref( $target->{columns}{$_} ) eq 'HASH'
                  && defined( $target->{columns}{$_}{storage} )
              }
              sort keys %{ $target->{columns} // {} }
        ];

        $assocs{$aname} = Selecto::Domain::Association->new(
            name  => $aname,
            value => \%val,
        );
    }
    return \%assocs;
}

# Compile v3 required_filters:
# - Store every raw + parsed filter in v3_required_filters (so SQL.pm can apply
#   cardinality: many filters via EXISTS without duplicating rows, and apply
#   association-scoped filters to association reads/collections/counts too).
# - Combine into required_predicate for direct query & write enforcement.
# - Fail closed: any entry that cannot be faithfully lowered is recorded in
#   _v3_unheld_required_filters so reads and writes fail with unsupported_feature
#   instead of silently dropping the filter.
sub _apply_v3_required_filters {
    my ( $domain, $filters ) = @_;
    require Selecto::Expression;
    require Selecto::QueryEnforcement;

    my @all_entries;
    my @root_or_one_predicates;
    my %many_by_assoc;
    my @unheld;
    my $uses_clock = 0;

    for my $idx ( 0 .. $#$filters ) {
        my $raw  = $filters->[$idx];
        my $expr = eval { Selecto::Expression->from_filter_ast($raw) };
        if ( !$expr ) {
            my $err = $@;
            push @unheld,
              {
                index  => $idx,
                reason => blessed($err) && $err->can('message')
                ? $err->message
                : 'unsupported required_filter form',
              };
            next;
        }
        $uses_clock = 1 if _expr_uses_clock( $domain, $expr );
        if ( my $unsupported_reason =
            _v3_unsupported_required_filter_reason($expr) )
        {
            push @unheld, { index => $idx, reason => $unsupported_reason };
            next;
        }

        my @frefs = Selecto::Expression->field_references($expr);

   # Detect whether this required_filter touches a cardinality: many association
   # outside of an explicit EXISTS (which already scopes its own association).
        my @outer_frefs = _field_refs_outside_exists($expr);
        my %many_assocs;
        my %last_many_by_first;
        my $has_non_many_outer = 0;
        my $resolve_err;
        for my $path (@outer_frefs) {
            if ( index( $path, '.' ) < 0 ) {
                $has_non_many_outer = 1;
                next;
            }
            my $res = eval { $domain->resolve($path) };
            if ( !$res ) {
                $resolve_err = "unknown field $path in required_filter";
                last;
            }
            my @chain = @{ $res->{associations} // [] };
            if ( grep { $_->cardinality eq 'many' } @chain ) {
                my @segs = split /\./, $path;
                pop @segs;
                my ( $first_many_path, $last_many_path );
                for my $i ( 0 .. $#chain ) {
                    if ( $chain[$i]->cardinality eq 'many' ) {
                        my $mp = join( '.', @segs[ 0 .. $i ] );
                        $first_many_path //= $mp;
                        $last_many_path = $mp;
                    }
                }
                if ( defined $first_many_path ) {
                    $many_assocs{$first_many_path} = 1;
                    $last_many_by_first{$first_many_path}{$last_many_path} = 1;
                }
            }
            else {
                $has_non_many_outer = 1;
            }
        }
        if ($resolve_err) {
            push @unheld, { index => $idx, reason => $resolve_err };
            next;
        }
        my @many_keys = sort keys %many_assocs;
        if ( @many_keys > 1 ) {
            push @unheld,
              {
                index  => $idx,
                reason =>
'required_filter spans multiple to-many associations outside exists',
              };
            next;
        }
        if ( @many_keys == 1 ) {
            if ( $has_non_many_outer || _expr_negates_at_root($expr) ) {
                push @unheld,
                  {
                    index  => $idx,
                    reason =>
'required_filter mixes or negates a to-many association outside exists',
                  };
                next;
            }
            my $ap = $many_keys[0];
            my @last_keys = sort keys %{ $last_many_by_first{$ap} // {} };
            my $target_many = @last_keys == 1 ? $last_keys[0] : $ap;
            push @all_entries,
              {
                raw               => Selecto::Domain::V3::Decode->copy($raw),
                expression        => $expr,
                fields            => \@frefs,
                many_assocs       => \@many_keys,
                target_many_assoc => $target_many,
              };
            push @{ $many_by_assoc{$ap} }, $raw;
            next;
        }

        push @all_entries,
          {
            raw         => Selecto::Domain::V3::Decode->copy($raw),
            expression  => $expr,
            fields      => \@frefs,
            many_assocs => [],
          };
        push @root_or_one_predicates, $expr;
    }

   # For each cardinality: many association that appears in required_filters,
   # group its conditions into a single EXISTS so root rows are never duplicated
   # and counts/sums/pages are never distorted!
    my @predicates = @root_or_one_predicates;
    for my $ap ( sort keys %many_by_assoc ) {
        my $prefix = "$ap.";
        my @stripped =
          map { _strip_assoc_prefix( $_, $prefix ) } @{ $many_by_assoc{$ap} };
        my $inner =
          @stripped == 1
          ? Selecto::Expression->from_filter_ast( $stripped[0] )
          : Selecto::Expression->all(
            [ map { Selecto::Expression->from_filter_ast($_) } @stripped ] );
        push @predicates, Selecto::Expression->exists( $ap, $inner );
    }

    $domain->{v3_required_filters}         = \@all_entries;
    $domain->{_v3_unheld_required_filters} = \@unheld;
    $domain->{_v3_required_filters_clock}  = $uses_clock ? 1 : 0;
    if (@predicates) {
        $domain->{required_predicate} =
          Selecto::QueryEnforcement::combine(@predicates);
        $domain->{required_predicate}{_query_filter_list} = 1
          if @predicates > 1;
    }
    return $domain;
}

sub _raw_ast_uses_clock {
    my ( $domain, $node, $prefix, $seen ) = @_;
    return 0 unless ref($node) eq 'ARRAY' && @$node;
    my $op = $node->[0];
    if ( defined($op) && !ref($op) ) {
        return 1
          if $op eq 'current_timestamp'
          || $op eq 'now'
          || $op eq 'date_shortcut';
        if ( $op eq 'field' && defined( $node->[1] ) && !ref( $node->[1] ) ) {
            my $full =
              ( defined($prefix) && length($prefix) )
              ? "$prefix.$node->[1]"
              : $node->[1];
            return 1 if _field_uses_clock( $domain, $full, $seen );
        }
    }
    for my $item (@$node) {
        return 1
          if ref($item) eq 'ARRAY'
          && _raw_ast_uses_clock( $domain, $item, $prefix, $seen );
    }
    return 0;
}

sub _assoc_chain_uses_clock {
    my ( $domain, $assoc_path, $seen ) = @_;
    return 0 unless defined($assoc_path) && length($assoc_path);
    my $key = "assoc:$assoc_path";
    return 0 if $seen->{$key}++;
    my $res = eval { $domain->resolve_association($assoc_path) };
    return 0 unless $res && ref( $res->{associations} ) eq 'ARRAY';
    my @segs = split /\./, $assoc_path;
    for my $i ( 0 .. $#{ $res->{associations} } ) {
        my $a   = $res->{associations}[$i];
        my $sub = join( '.', @segs[ 0 .. $i ] );
        my $w   = $a->v3_where;
        return 1
          if defined($w) && _raw_ast_uses_clock( $domain, $w, $sub, $seen );
        my $th = $a->through;
        if ( ref($th) eq 'HASH' && defined( $th->{v3_where} ) ) {
            return 1
              if _raw_ast_uses_clock( $domain, $th->{v3_where}, $sub, $seen );
        }
    }
    return 0;
}

sub _field_uses_clock {
    my ( $domain, $path, $seen ) = @_;
    return 0 unless defined($path) && !ref($path);
    my $key = "field:$path";
    return 0 if $seen->{$key}++;
    if ( index( $path, '.' ) >= 0 ) {
        my @segs = split /\./, $path;
        pop @segs;
        my $ap = join( '.', @segs );
        return 1 if _assoc_chain_uses_clock( $domain, $ap, $seen );
    }
    my $meta = eval { $domain->_field_metadata_view($path) };
    if ( ref($meta) eq 'HASH' && ref( $meta->{computed} ) eq 'HASH' ) {
        my $comp   = $meta->{computed};
        my $prefix = '';
        if ( index( $path, '.' ) >= 0 ) {
            my @segs = split /\./, $path;
            pop @segs;
            $prefix = join( '.', @segs );
        }
        return 1
          if ref( $comp->{expression} ) eq 'ARRAY'
          && _raw_ast_uses_clock( $domain, $comp->{expression}, $prefix,
            $seen );
    }
    return 0;
}

sub _expr_uses_clock {
    my ( $domain, $node, $prefix, $seen ) = @_;
    $seen //= {};
    if ( blessed($node) && $node->isa('Selecto::Expression') ) {
        my $kind = $node->kind;
        return 1 if $kind eq 'now' || $kind eq 'date_shortcut';
        if ( $kind eq 'field' ) {
            my $p = $node->arguments->[0];
            my $full =
              ( defined($prefix) && length($prefix) ) ? "$prefix.$p" : $p;
            return _field_uses_clock( $domain, $full, $seen );
        }
        if ( $kind eq 'exists' ) {
            my ( $ap, $inner ) = @{ $node->arguments };
            my $full_ap =
              ( defined($prefix) && length($prefix) ) ? "$prefix.$ap" : $ap;
            return 1 if _assoc_chain_uses_clock( $domain, $full_ap, $seen );
            return 1
              if defined($inner)
              && _expr_uses_clock( $domain, $inner, $full_ap, $seen );
            return 0;
        }
        return
          scalar grep { _expr_uses_clock( $domain, $_, $prefix, $seen ) }
          @{ $node->arguments };
    }
    return
      scalar grep { _expr_uses_clock( $domain, $_, $prefix, $seen ) } @$node
      if ref($node) eq 'ARRAY';
    return 0;
}

sub _expr_negates_at_root {
    my ($expr) = @_;
    return 0 unless blessed($expr) && $expr->isa('Selecto::Expression');
    return 1 if $expr->kind eq 'not';
    if ( $expr->kind eq 'and' || $expr->kind eq 'or' ) {
        return
          scalar grep { _expr_negates_at_root($_) }
          @{ $expr->arguments->[0] // [] };
    }
    return 0;
}

sub _v3_unsupported_required_filter_reason {
    my ($node) = @_;
    return unless blessed($node) && $node->isa('Selecto::Expression');
    my ( $kind, $args ) = ( $node->kind, $node->arguments );
    if ( $kind =~
        /\A(?:array_contains|array_contained|array_overlap|json_contains)\z/ )
    {
        if (   blessed( $args->[1] )
            && $args->[1]->isa('Selecto::Expression')
            && $args->[1]->kind eq 'context' )
        {
            return
              "$kind with context operand is not supported in required_filters";
        }
    }
    for my $arg (@$args) {
        if ( blessed($arg) && $arg->isa('Selecto::Expression') ) {
            my $r = _v3_unsupported_required_filter_reason($arg);
            return $r if defined $r;
        }
        elsif ( ref($arg) eq 'ARRAY' ) {
            for my $item (@$arg) {
                next unless blessed($item) && $item->isa('Selecto::Expression');
                my $r = _v3_unsupported_required_filter_reason($item);
                return $r if defined $r;
            }
        }
    }
    return;
}

sub _require_held_filters {
    my ( $self, %opts ) = @_;
    my $unheld = $self->{_v3_unheld_required_filters};
    if ( ref($unheld) eq 'ARRAY' && @$unheld ) {
        my $first = $unheld->[0];
        Selecto::Error->throw(
            'unsupported_feature',
"required_filters[$first->{index}] cannot be enforced: $first->{reason}",
            { index => $first->{index}, reason => $first->{reason} }
        );
    }
    if ( $opts{as_of} && $self->{_v3_required_filters_clock} ) {
        Selecto::Error->throw(
            'unsupported_feature',
'as_of cannot be used when a required filter depends on the current time',
            { reason => 'required_filter_clock' }
        );
    }
    return 1;
}

sub _field_refs_outside_exists {
    my ($expr) = @_;
    return () unless blessed($expr) && $expr->isa('Selecto::Expression');
    return ()                        if $expr->kind eq 'exists';
    return ( $expr->arguments->[0] ) if $expr->kind eq 'field';
    my @out;
    for my $arg ( @{ $expr->arguments } ) {
        if ( blessed($arg) && $arg->isa('Selecto::Expression') ) {
            push @out, _field_refs_outside_exists($arg);
        }
        elsif ( ref($arg) eq 'ARRAY' ) {
            push @out, map { _field_refs_outside_exists($_) } @$arg;
        }
    }
    return @out;
}

sub _strip_assoc_prefix {
    my ( $node, $prefix ) = @_;
    return $node unless ref($node) eq 'ARRAY' && @$node;
    my $op = $node->[0];
    if ( $op eq 'and' || $op eq 'or' ) {
        return [
            $op,
            map { _strip_assoc_prefix( $_, $prefix ) } @$node[ 1 .. $#$node ]
        ];
    }
    if ( $op eq 'not' ) {
        return [ 'not', _strip_assoc_prefix( $node->[1], $prefix ) ];
    }
    if ( $op eq 'field' && defined( $node->[1] ) && !ref( $node->[1] ) ) {
        my $p = $node->[1];
        $p =~ s/\A\Q$prefix\E//;
        return [ 'field', $p ];
    }
    if ( $op eq 'exists' && defined( $node->[1] ) && !ref( $node->[1] ) ) {
        my $p = $node->[1];
        $p =~ s/\A\Q$prefix\E//;
        return @$node == 3
          ? [ 'exists', $p, _strip_assoc_prefix( $node->[2], $prefix ) ]
          : [ 'exists', $p ];
    }
    my @out = ($op);
    if ( @$node >= 2 && defined( $node->[1] ) && !ref( $node->[1] ) ) {
        my $f = $node->[1];
        $f =~ s/\A\Q$prefix\E//;
        push @out, $f;
        for my $i ( 2 .. $#$node ) {
            my $arg = $node->[$i];
            if (   ref($arg) eq 'ARRAY'
                && @$arg
                && !ref( $arg->[0] )
                && $arg->[0] eq 'field' )
            {
                push @out, _strip_assoc_prefix( $arg, $prefix );
            }
            elsif ( ref($arg) eq 'ARRAY' && ( $op eq 'in' || $op eq 'not_in' ) )
            {
                push @out, [
                    map {
                             ref($_) eq 'ARRAY'
                          && @$_
                          && !ref( $_->[0] )
                          && $_->[0] eq 'field'
                          ? _strip_assoc_prefix( $_, $prefix )
                          : $_
                    } @$arg
                ];
            }
            else {
                push @out, $arg;
            }
        }
        return \@out;
    }
    return $node;
}

# ---------------------------------------------------------------------------
# Derivations & Fingerprinting
# ---------------------------------------------------------------------------

sub _refresh_fingerprint {
    my ($self) = @_;
    if (   defined( $self->{_base_fingerprint} )
        && !defined( $self->{_host_required_predicate} )
        && !defined( $self->{_host_tenant_override} )
        && !defined( $self->{_tenant_carry} )
        && !defined( $self->{_read_prefix} )
        && !defined( $self->{_hidden_action_prerequisites} )
        && !defined( $self->{_selecto_authored_predicates} )
        && !@{ $self->{_caller_capabilities} // [] } )
    {
        $self->{fingerprint} = $self->{_base_fingerprint};
        $self->{bare_fingerprint} =
          defined( $self->{fingerprint} )
          ? ( $self->{fingerprint} =~ s/\Asha256://r )
          : undef;
        return $self;
    }
    my $base = $self->{_base_fingerprint} // do {
        my $json = Selecto::CanonicalJSON->encode(
            {
                name        => $self->{name},
                table       => $self->{table},
                fields      => $self->{fields},
                primary_key => $self->{primary_key},
                scopes      => $self->{scopes},
            }
        );
        sha256_hex( encode_utf8($json) );
    };
    my $extra = {
        base               => $base,
        tenant_field       => $self->{tenant_field},
        scopes             => $self->{scopes},
        required_predicate => _expression_value( $self->{required_predicate} ),
        (
            defined( $self->{_read_prefix} )
            ? ( _read_prefix => $self->{_read_prefix} )
            : ()
        ),
        (
            $self->{_hidden_action_prerequisites}
            ? ( _hidden_action_prerequisites =>
                  $self->{_hidden_action_prerequisites} )
            : ()
        ),
        (
            $self->{_tenant_carry}
            ? ( _tenant_carry =>
                  [ map { _limit_value($_) } @{ $self->{_tenant_carry} } ] )
            : ()
        ),
        (
            $self->{_selecto_authored_predicates}
            ? (
                authored_predicates => [
                    map { _expression_value($_) }
                      @{ $self->{_selecto_authored_predicates} }
                ]
              )
            : ()
        ),
        (
            @{ $self->{_caller_capabilities} // [] }
            ? ( caller_capabilities => $self->{_caller_capabilities} )
            : ()
        ),
    };
    $self->{fingerprint} =
      sha256_hex( encode_utf8( Selecto::CanonicalJSON->encode($extra) ) );
    $self->{bare_fingerprint} = $self->{fingerprint};
    return $self;
}

sub _check_predicate_depth {
    my ($predicate) = @_;
    return $predicate unless ref $predicate;
    require Selecto::Limits;
    my $limit = Selecto::Limits->new->get('max_expression_depth') - 2;
    my @stack = ( [ $predicate, 0 ] );
    my %active;
    while ( my $entry = pop @stack ) {
        my ( $value, $depth ) = @$entry;
        Selecto::Error->throw(
            'invalid_query',
            'required predicate is nested too deeply',
            { reason => 'expression_depth' }
        ) if $depth > $limit;
        Selecto::Error->throw( 'invalid_domain',
            'a required predicate cannot contain a subquery' )
          if blessed($value)
          && $value->isa('Selecto::Expression')
          && ( $value->{kind} // '' ) eq 'quantified';
        my $type = Scalar::Util::reftype($value) // next;
        next if $active{ refaddr($value) }++;
        push @stack,
          map { [ $_, $depth + 1 ] }
          $type eq 'HASH' ? values(%$value) : $type eq 'ARRAY' ? @$value : ();
    }
    return $predicate;
}

sub with_required_predicate {
    my ( $self, $predicate ) = @_;
    _check_predicate_depth($predicate);
    my $copy = bless {%$self}, ref($self);
    $copy->{required_predicate}       = $predicate;
    $copy->{_host_required_predicate} = 1;
    return _loaded( $copy->_refresh_fingerprint );
}

sub with_capabilities {
    my ( $self, @args ) = @_;
    my @raw =
      ( @args == 1 && ref( $args[0] ) eq 'ARRAY' ) ? @{ $args[0] } : @args;
    if (   @args == 1
        && defined( $args[0] )
        && ref( $args[0] )
        && ref( $args[0] ) ne 'ARRAY' )
    {
        Selecto::Error->throw( 'invalid_domain',
            'capabilities must be a list of non-empty names' );
    }
    my %seen;
    my @sorted;
    for my $name (@raw) {
        Selecto::Error->throw( 'invalid_domain',
            'capabilities must be a list of non-empty names' )
          if !defined($name) || ref($name) || "$name" eq '';
        push @sorted, "$name" unless $seen{"$name"}++;
    }
    @sorted = sort @sorted;
    my $copy = bless {%$self}, ref($self);
    $copy->{_caller_capabilities}     = \@sorted;
    $copy->{_caller_capabilities_set} = \%seen;
    return _loaded( $copy->_refresh_fingerprint );
}

sub caller_capabilities {
    return [ @{ $_[0]->{_caller_capabilities} // [] } ];
}

sub lacked_capability {
    my ( $self, $path, $operation ) = @_;
    return undef unless defined($path) && !ref($path);
    my $m = $self->_field_metadata_view($path);
    return undef
      unless ref($m) eq 'HASH'
      && defined( $m->{capability} )
      && !ref( $m->{capability} )
      && length( $m->{capability} );
    my $cap = "$m->{capability}";
    if ( defined($operation) && $self->schema_version != 3 ) {
        my $caps_decl =
          ( ref( $self->{v3_document} ) eq 'HASH'
              && ref( $self->{v3_document}{capabilities} ) eq 'HASH' )
          ? $self->{v3_document}{capabilities}
          : ( ref( $self->{contract} ) eq 'HASH'
              && ref( $self->{contract}{capabilities} ) eq 'HASH' )
          ? $self->{contract}{capabilities}
          : undef;
        if (   ref($caps_decl) eq 'HASH'
            && ref( $caps_decl->{$cap} ) eq 'HASH'
            && ref( $caps_decl->{$cap}{operations} ) eq 'ARRAY' )
        {
            my %ops = map { ( $_ => 1 ) } @{ $caps_decl->{$cap}{operations} };
            my $not_applicable =
              $operation eq 'upsert'
              ? !( $ops{insert} || $ops{update} || $ops{upsert} )
              : !$ops{$operation};
            if ($not_applicable) {
                my $none;
                return $none;
            }
        }
    }
    return ( $self->{_caller_capabilities_set} // {} )->{$cap} ? undef : $cap;
}

sub with_tenant_field {
    my ( $self, $field ) = @_;
    $field = _identifier( $field, 'tenant field' );
    Selecto::Error->throw( 'invalid_domain',
        'tenant field must be a source field' )
      unless exists $self->{fields}{$field};
    Selecto::Error->throw(
        'invalid_domain',
'writes.update.may_leave cannot name a tenant field: a row never leaves its tenant',
        { field => $field }
    ) if grep { $_ eq $field } @{ $self->{write_may_leave} // [] };
    Selecto::Error->throw( 'invalid_domain',
        'cannot set tenant field on an all-tenants domain' )
      if $self->{all_tenants};
    my $copy = bless {%$self}, ref($self);
    $copy->{is_shared}       = 0;
    $copy->{tenant_field}    = $field;
    $copy->{scopes}          = { %{ $self->{scopes} // {} }, tenant => $field };
    $copy->{tenant_required} = 1;
    $copy->{write_tenant_scope} =
      { required => 1, field => $field, satisfied_by => ['trusted_context'] };
    $copy->{_host_tenant_override} = $field;
    return _loaded( $copy->_refresh_fingerprint );
}

sub action_prerequisite_fields {
    my ($self) = @_;
    my $cols = ( ( $self->{contract} // {} )->{source} // {} )->{columns};
    return {} unless ref($cols) eq 'HASH';
    my %out;
    for my $fname ( sort keys %$cols ) {
        my $c = $cols->{$fname};
        next unless ref($c) eq 'HASH' && defined( $c->{action_prerequisites} );
        $out{ $c->{action_prerequisites} } = $fname;
    }
    return \%out;
}

sub without_action_prerequisites {
    my ( $self, @action_ids ) = @_;
    my $derived = $self->action_prerequisite_fields;
    my @hidden  = grep { defined $derived->{$_} } @action_ids;
    return $self unless @hidden;
    my %remove = map { $derived->{$_} => 1 } @hidden;
    my @remove = sort keys %remove;

    my $copy = bless {%$self}, ref($self);
    $copy->{fields} = { %{ $self->{fields} } };
    delete @{ $copy->{fields} }{@remove};
    my $contract = Selecto::Domain::V3::Decode->copy( $self->{contract} );
    delete @{ $contract->{source}{columns} }{@remove};
    if ( ref( $contract->{source}{fields} ) eq 'ARRAY' ) {
        $contract->{source}{fields} =
          [ grep { !$remove{$_} } @{ $contract->{source}{fields} } ];
    }
    if ( ref( $contract->{actions} ) eq 'HASH' ) {
        $contract->{actions}{$_}{prerequisite_column} = JSON::PP::false
          for @hidden;
    }
    if (   ref( $contract->{components} ) eq 'HASH'
        && ref( $contract->{components}{filter_choices} ) eq 'HASH' )
    {
        delete @{ $contract->{components}{filter_choices} }{@remove};
    }
    $copy->{contract} = $contract;
    if ( ref( $self->{components} ) eq 'HASH' ) {
        my $comps = Selecto::Domain::V3::Decode->copy( $self->{components} );
        delete @{ $comps->{filter_choices} }{@remove}
          if ref( $comps->{filter_choices} ) eq 'HASH';
        $copy->{components} = $comps;
    }
    my %prev_hidden =
      map { $_ => 1 } @{ $self->{_hidden_action_prerequisites} // [] };
    $prev_hidden{$_} = 1 for @hidden;
    $copy->{_hidden_action_prerequisites} = [ sort keys %prev_hidden ];
    return _loaded( $copy->_refresh_fingerprint );
}

sub _derive_metadata {
    my ( $self, %changes ) = @_;
    my $copy = bless { %$self, %changes }, ref($self);
    return _loaded( $copy->_refresh_fingerprint );
}

sub _with_metadata {
    my ( $self, %changes ) = @_;
    return _loaded( bless { %$self, %changes }, ref($self) );
}

# ---------------------------------------------------------------------------
# Resolution & Visibility
# ---------------------------------------------------------------------------

sub resolve {
    my ( $self, $path ) = @_;
    my $key = "$path";
    if ( index( $key, '.' ) < 0 ) {
        Selecto::Error->throw( 'unknown_field', "unknown field $path" )
          unless exists $self->{fields}{$key};
        return {
            association      => undef,
            associations     => [],
            association_path => undef,
            field            => $key,
            type             => $self->{fields}{$key},
        };
    }
    my @segments    = split /\./, $key, -1;
    my $field       = pop @segments;
    my $assoc_path  = join( '.', @segments );
    my $resolved    = $self->resolve_association($assoc_path);
    my $association = $resolved->{association};
    my $fields      = $association->fields;
    Selecto::Error->throw( 'unknown_field', "unknown field $path" )
      unless exists $fields->{$field};
    return {
        association      => $association,
        associations     => $resolved->{associations},
        association_path => $assoc_path,
        field            => $field,
        type             => $fields->{$field},
    };
}

sub resolve_association {
    my ( $self, $path ) = @_;
    my @segments = split /\./, defined($path) ? "$path" : '', -1;
    Selecto::Error->throw( 'invalid_field',
        'association path must not be empty' )
      unless @segments && !grep { $_ eq '' } @segments;
    my $associations = $self->{associations};
    my @resolved;
    my $prefix = '';
    for my $name (@segments) {
        my $full_path   = $prefix eq '' ? $name : "$prefix.$name";
        my $association = $associations->{$name};
        Selecto::Error->throw( 'unknown_association',
            "unknown association $full_path" )
          unless $association;
        push @resolved, $association;
        $prefix = $full_path;
        my $queryable = $association->queryable;
        if ( defined($queryable)
            && ref( $self->{canonical_schemas} ) eq 'HASH' )
        {
            my $relation = $self->{canonical_schemas}{$queryable};
            Selecto::Error->throw( 'invalid_domain',
                "missing schema $queryable" )
              unless $relation;
            my $cache_key = "$queryable\0$prefix";
            $associations =
              $V3_ASSOCIATIONS{ $self->{canonical_schemas} }{$cache_key} //=
              Selecto::Domain::Loaded->seal(
                _build_associations_for_relation(
                    $relation,                $self->{canonical_schemas},
                    $self->{v3_tables} // {}, $prefix
                )
              );
        }
        else {
            $associations = $association->associations;
        }
    }
    return {
        association      => $resolved[-1],
        associations     => \@resolved,
        association_path => $prefix,
    };
}

sub association_is_hidden {
    my ( $self, $path ) = @_;
    my $res = eval { $self->resolve_association($path) } or return 0;
    return ( grep { $_->hidden } @{ $res->{associations} // [] } ) ? 1 : 0;
}

sub field_metadata {
    my ( $self, $path ) = @_;
    return dclone( $self->_field_metadata_view($path) );
}

sub _field_metadata_view {
    my ( $self, $path ) = @_;
    my $memo    = $DERIVED{$self};
    my $columns = $memo && $memo->{field_metadata_views};
    return $columns->{$path} if $columns && exists $columns->{$path};
    my $view = $self->_resolve_field_metadata_view($path);
    $DERIVED{$self}{field_metadata_views}{$path} = $view
      if index( "$path", '.' ) < 0
      && Selecto::Domain::Loaded::is_sealed($view)
      && Selecto::Domain::Loaded::is_sealed($self);
    return $view;
}

sub _resolve_field_metadata_view {
    my ( $self, $path ) = @_;
    my $contract = $self->{contract};
    return {} unless ref($contract) eq 'HASH';
    my @segments = split /\./, "$path", -1;
    my $column;
    my $hidden = 0;

    if ( @segments == 1 ) {
        $column = $contract->{source}{columns}{ $segments[0] }
          if ref( $contract->{source} ) eq 'HASH'
          && ref( $contract->{source}{columns} ) eq 'HASH';
        $hidden = 1 if _in_list( $contract->{hidden_paths}, $segments[0] );
    }
    elsif ( @segments >= 2 ) {
        my $field    = pop @segments;
        my $ap       = join( '.', @segments );
        my $resolved = eval { $self->resolve_association($ap) };
        my $association =
          ref($resolved) eq 'HASH' ? $resolved->{association} : undef;
        my $queryable =
          blessed($association)
          && $association->can('queryable')
          ? $association->queryable
          : undef;
        $column = $contract->{schemas}{$queryable}{columns}{$field}
          if defined($queryable)
          && ref( $contract->{schemas} ) eq 'HASH'
          && ref( $contract->{schemas}{$queryable} ) eq 'HASH'
          && ref( $contract->{schemas}{$queryable}{columns} ) eq 'HASH';
        $hidden = 1
          if ref($resolved) eq 'HASH'
          && grep { $_->hidden } @{ $resolved->{associations} // [] };
        $hidden = 1 if _in_list( $contract->{hidden_paths}, "$ap.$field" );
    }

    my $metadata = ref($column) eq 'HASH' ? $column : {};
    if (   $metadata->{hidden}
        || $metadata->{internal}
        || $metadata->{redacted}
        || $metadata->{write_only}
        || $hidden )
    {
        return {
            %$metadata,
            hidden   => JSON::PP::true,
            internal => 1,
            redacted => 1
        };
    }
    return $metadata;
}

sub _in_list {
    my ( $list, $name ) = @_;
    return 0 unless ref($list) eq 'ARRAY';
    return ( grep { defined($_) && !ref($_) && "$_" eq $name } @$list ) ? 1 : 0;
}

sub field_is_authored_hidden {
    my ( $self, $path ) = @_;
    my $m = $self->_field_metadata_view($path);
    return ( $m->{hidden} || $m->{internal} || $m->{redacted} ) ? 1 : 0;
}

sub field_is_hidden {
    my ( $self, $path ) = @_;
    return 1 if $self->field_is_authored_hidden($path);
    return defined( $self->lacked_capability($path) ) ? 1 : 0;
}

sub field_is_public {
    my ( $self, $path ) = @_;
    return $self->field_is_hidden($path) ? 0 : 1;
}

sub field_storage {
    my ( $self, $path ) = @_;
    my $m = $self->_field_metadata_view($path);
    return $m->{storage};
}

sub field_unit {
    my ( $self, $path ) = @_;
    require Selecto::Analytics::UnitRegistry;
    return Selecto::Analytics::UnitRegistry->column_unit(
        $self->_field_metadata_view($path) );
}

sub field_behavior {
    my ( $self, $path ) = @_;
    require Selecto::Analytics::UnitRegistry;
    return Selecto::Analytics::UnitRegistry->column_behavior(
        $self->_field_metadata_view($path) );
}

sub field_description {
    my ( $self, $path ) = @_;
    my $desc = $self->_field_metadata_view($path)->{description};
    return defined($desc) && !ref($desc) ? "$desc" : undef;
}

sub field_synonyms {
    my ( $self, $path ) = @_;
    return _synonym_copy( $self->_field_metadata_view($path)->{synonyms} );
}

sub association_synonyms {
    my ( $self, $name ) = @_;
    my $contract = $self->{contract};
    my $a =
         ref($contract) eq 'HASH'
      && ref( $contract->{source} ) eq 'HASH'
      && ref( $contract->{source}{associations} ) eq 'HASH'
      ? $contract->{source}{associations}{$name}
      : undef;
    return _synonym_copy( ref($a) eq 'HASH' ? $a->{synonyms} : undef );
}

sub synonyms {
    my ($self) = @_;
    my $contract = $self->{contract};
    return _synonym_copy(
        ref($contract) eq 'HASH' ? $contract->{synonyms} : undef );
}

sub _synonym_copy {
    my ($synonyms) = @_;
    return ref($synonyms) eq 'ARRAY' ? [ map { "$_" } @$synonyms ] : [];
}

sub _synonym_key {
    my ($text) = @_;
    return "$text" =~ tr/A-Z/a-z/r;
}

sub resolve_term {
    my ( $self, $term ) = @_;
    return [] unless defined($term) && !ref($term);
    my $key   = _synonym_key($term);
    my $named = sub {
        my ( $name, $synonyms ) = @_;
        return _synonym_key($name) eq $key
          || grep { _synonym_key($_) eq $key } @$synonyms;
    };
    my $associations = $self->{associations};
    my @matches      = map { { kind => 'association', name => $_ } }
      grep {
            !$associations->{$_}->hidden
          && $named->( $_, $self->association_synonyms($_) )
      }
      sort keys %$associations;
    my @paths = (
        keys %{ $self->{fields} },
        map {
            my $a = $_;
            $associations->{$a}->hidden
              ? ()
              : map { "$a.$_" }
              keys %{ $associations->{$a}->fields }
        } keys %$associations
    );
    push @matches, map { { kind => 'field', path => $_ } }
      grep {
        $self->field_is_public($_) && $named->( $_, $self->field_synonyms($_) )
      }
      sort @paths;
    return \@matches;
}

sub normalize_field_value {
    my ( $self, $path, $value ) = @_;
    return $value unless defined($value) && !ref($value);
    my $text_case = $self->_field_metadata_view($path)->{text_case};
    return uc("$value") if defined($text_case) && $text_case eq 'uppercase';
    return lc("$value") if defined($text_case) && $text_case eq 'lowercase';
    return $value;
}

sub normalize_write_assignments {
    my ( $self, $assignments ) = @_;
    return {} unless ref($assignments) eq 'HASH';
    return {
        map { $_ => $self->normalize_field_value( $_, $assignments->{$_} ) }
          keys %$assignments
    };
}

sub values_foreign_keys {
    my ($self) = @_;
    return dclone( $self->_values_foreign_keys_view );
}

sub _values_foreign_keys_view {
    return $_[0]
      ->_derived( values_foreign_keys => \&_build_values_foreign_keys );
}

sub _build_values_foreign_keys {
    my ($self) = @_;
    my %foreign_keys;
    for my $name ( sort keys %{ $self->{associations} } ) {
        my $association = $self->{associations}{$name};
        my $values      = $association->values;
        next
          unless defined($values)
          && $association->cardinality eq 'one'
          && !defined( $association->through )
          && !ref( $association->owner_key )
          && !ref( $association->related_key );
        my $field = $association->owner_key;
        $foreign_keys{$field} = {
            association  => $name,
            display_name => $name,
            value_field  => $association->related_key,
            values => [ map { $_->{ $association->related_key } } @$values ],
        };
    }
    return \%foreign_keys;
}

sub _owns_child {
    my ( $self, $path ) = @_;
    my $association = $self->resolve_association($path)->{association};
    return defined( $association->ownership ) ? 1 : 0;
}

sub _shared_table_names {
    my ($self) = @_;
    my @names;
    my $tables = $self->{v3_tables} // {};
    for my $id ( sort keys %$tables ) {
        my $t = $tables->{$id};
        push @names, $t->{source_table}
          if ref($t) eq 'HASH' && $t->{shared} && defined( $t->{source_table} );
    }
    return \@names;
}

# ---------------------------------------------------------------------------
# Document / Contract / Accessors
# ---------------------------------------------------------------------------

sub name               { return $_[0]->{name}; }
sub label              { return $_[0]->{label}; }
sub description        { return $_[0]->{description}; }
sub table              { return $_[0]->{table}; }
sub schema_version     { return 3; }
sub schema_diagnostics { return []; }
sub fingerprint        { return $_[0]->{fingerprint}; }

sub bare_fingerprint {
    my $self = $_[0];
    return $self->{bare_fingerprint} if defined $self->{bare_fingerprint};
    my $fp = $self->{fingerprint};
    return undef unless defined $fp;
    return $fp =~ s/\Asha256://r;
}
sub published_fingerprint { return $_[0]->{fingerprint}; }
sub quoted_table          { return $_[0]->{quoted_table}; }

sub quoted_pk {
    my $pk = $_[0]->{quoted_pk};
    return ref($pk) eq 'ARRAY' ? [@$pk] : $pk;
}
sub _quoted_fields { return $_[0]->{_quoted_fields} // {}; }

sub _write_authority {
    return {
        insert => $_[0]->{_write_insert} ? 1 : 0,
        update => $_[0]->{_write_update} ? 1 : 0,
        delete => $_[0]->{_write_delete} ? 1 : 0,
    };
}
sub fields              { return { %{ $_[0]->{fields} } }; }
sub associations        { return { %{ $_[0]->{associations} } }; }
sub required_predicate  { return $_[0]->{required_predicate}; }
sub v3_required_filters { return dclone( $_[0]->{v3_required_filters} // [] ); }
sub rows         { return Selecto::Domain::V3::Decode->copy( $_[0]->{rows} ); }
sub scopes       { return { %{ $_[0]->{scopes} // {} } }; }

# The columns by which an upsert recognises a row, with the scopes that whoever names
# them may leave out. A target that has the whole primary key gets none: that key holds
# over all scopes, so an upsert by it could find the row of another one.
sub scoped_conflict_target {
    my ( $self, $target ) = @_;
    my %named = map { ( $_ => 1 ) } @$target;
    return [@$target] unless grep { !$named{$_} } @{ $self->primary_keys };
    return [ ( grep { !$named{$_} } sort values %{ $self->scopes } ), @$target ];
}

sub tenant_field { return $_[0]->{tenant_field}; }
sub tenant_required { return $_[0]->{tenant_required} ? 1 : 0; }
sub all_tenants     { return $_[0]->{all_tenants}     ? 1 : 0; }
sub is_shared       { return $_[0]->{is_shared}       ? 1 : 0; }
sub write_shared    { return $_[0]->{write_shared}    ? 1 : 0; }
sub write_may_leave { return [ @{ $_[0]->{write_may_leave} // [] } ]; }
sub rules           { return $_[0]->{rules}; }
sub path_aliases    { return { %{ $_[0]->{path_aliases} // {} } }; }
sub full_path       { return Selecto::PathAliases->field( $_[0], $_[1] ); }

sub primary_key {
    my $key = $_[0]->{primary_key};
    return ref($key) eq 'ARRAY' ? [@$key] : $key;
}

sub primary_keys {
    my $key = $_[0]->{primary_key};
    return ref($key) eq 'ARRAY' ? [@$key] : [$key];
}

sub tenant_family {
    return $_[0]->{_tenant_family} ? { %{ $_[0]->{_tenant_family} } } : undef;
}

sub tenant_anchors {
    my ($self) = @_;
    my $scopes = $self->{scopes} // {};
    return [ map { $scopes->{$_} } sort keys %$scopes ] if keys %$scopes;
    return [
        defined( $self->{tenant_field} ) ? ("$self->{tenant_field}") : () ];
}

sub as_document {
    my ($self) = @_;
    return Selecto::Domain::V3::Decode->copy( $self->{v3_document} )
      if ref( $self->{v3_document} ) eq 'HASH';
    return $self->as_contract;
}

sub contract_json { return $_[0]->as_document; }

sub as_contract {
    my ($self) = @_;
    return Selecto::Domain::V3::Decode->copy( $self->{contract} )
      if ref( $self->{contract} ) eq 'HASH';
    return undef;
}

sub contract      { return $_[0]->as_contract; }
sub contract_view { return Selecto::Domain::Loaded->view( $_[0]->{contract} ); }
sub _contract_view { return $_[0]->contract_view; }

sub annotations {
    return Selecto::Domain::V3::Decode->copy( $_[0]->{annotations} // {} );
}

sub explorer_settings {
    return Selecto::Domain::V3::Decode->copy(
        ( $_[0]->{annotations} // {} )->{explorer} // {} );
}

sub v3_tables {
    return Selecto::Domain::Loaded->view( $_[0]->{v3_tables} // {} );
}

sub derived_tables {
    return Selecto::Domain::V3::Decode->copy( $_[0]->{derived_tables} // {} );
}

sub derived_table {
    return
      defined( $_[0]->{derived_tables}{ $_[1] } )
      ? Selecto::Domain::V3::Decode->copy( $_[0]->{derived_tables}{ $_[1] } )
      : undef;
}
sub hidden_associations { return dclone( $_[0]->{hidden_assocs} // {} ); }

sub v3_writes {
    return Selecto::Domain::V3::Decode->copy( $_[0]->{v3_writes} // {} );
}

sub v3_actions {
    return Selecto::Domain::V3::Decode->copy( $_[0]->{v3_actions} // {} );
}

sub v3_functions {
    return Selecto::Domain::V3::Decode->copy( $_[0]->{v3_functions} // {} );
}

sub readonly_flag {
    my ($value) = @_;
    return ref($value) eq 'JSON::PP::Boolean' && $$value ? 1 : 0;
}

sub source_readonly {
    my ($self) = @_;
    return 1 if $self->{all_tenants};
    my $src =
      (      ref( $self->{v3_document} ) eq 'HASH'
          && ref( $self->{v3_document}{source} ) eq 'HASH' )
      ? $self->{v3_document}{source}
      : (    ref( $self->{contract} ) eq 'HASH'
          && ref( $self->{contract}{source} ) eq 'HASH' )
      ? $self->{contract}{source}
      : undef;
    return 0 unless $src;
    my $sk = $src->{source_kind} // 'table';
    return ( $sk eq 'view' || $sk eq 'materialized_view' ) ? 1 : 0;
}

sub retarget_config {
    my ($self) = @_;
    my $contract = $self->{contract};
    return
      ref($contract) eq 'HASH' && defined( $contract->{retarget} )
      ? dclone( $contract->{retarget} )
      : undef;
}

sub write_tenant_scope {
    return $_[0]->{write_tenant_scope}
      ? dclone( $_[0]->{write_tenant_scope} )
      : undef;
}
sub _write_tenant_scope_view { return $_[0]->{write_tenant_scope}; }
sub _write_limit_scope       { return $_[0]->{write_tenant_scope}; }
sub _check_write_scopes      { return; }

sub writes {
    my $contract = $_[0]->{contract} // {};
    return Selecto::Domain::V3::Decode->copy( $contract->{writes} // {} );
}

sub _writes_view {
    my $memo = $DERIVED{ $_[0] };
    return Selecto::Domain::Loaded->view( $memo->{writes_view} )
      if $memo && exists $memo->{writes_view};
    my $contract = $_[0]->{contract}   // {};
    my $writes   = $contract->{writes} // {};
    $DERIVED{ $_[0] }{writes_view} = $writes
      if Selecto::Domain::Loaded::is_sealed( $_[0] );
    return Selecto::Domain::Loaded->view($writes);
}

sub actions {
    my $contract = $_[0]->{contract} // {};
    return Selecto::Domain::V3::Decode->copy( $contract->{actions} // {} );
}

sub _actions_view {
    my $contract = $_[0]->{contract} // {};
    return Selecto::Domain::Loaded->view( $contract->{actions} // {} );
}

sub _ownership_counters { return Selecto::Domain::Loaded::counters(); }

sub imports { return dclone( ( $_[0]->{contract} // {} )->{imports} // {} ); }

sub capabilities {
    return dclone( ( $_[0]->{contract} // {} )->{capabilities} // {} );
}
sub editors             { return dclone( $_[0]->{editors}        // {} ); }
sub detail_actions      { return dclone( $_[0]->{detail_actions} // {} ); }
sub components          { return dclone( $_[0]->{components}     // {} ); }
sub query_library       { return dclone( $_[0]->{query_library}  // {} ); }
sub co_domains          { return {}; }
sub domain_dependencies { return []; }
sub operations          { return {}; }
sub experiences         { return {}; }

sub authorization_surface {
    my ($self)     = @_;
    my $writes     = $self->writes;
    my @operations = sort grep {
        ref( $writes->{operations}{$_} ) eq 'HASH'
          && $writes->{operations}{$_}{enabled}
    } keys %{ $writes->{operations} // {} };
    my $actions  = $self->actions;
    my @surfaces = ( { kind => 'read' } );
    push @surfaces, { kind => 'write', operations => \@operations }
      if @operations;
    push @surfaces, { kind => 'action' } if keys %$actions;
    my @actions = map {
        my $action = $actions->{$_};
        +{
            id         => $_,
            label      => $action->{label} // $_,
            capability => $action->{capability},
            scope      => $action->{targets},
        };
    } sort keys %$actions;
    my %marked = map { $_ => [] } qw(hidden internal redacted);
    my $walk;
    $walk = sub {
        my ( $relation, $prefix ) = @_;
        for my $field ( sort keys %{ $relation->fields } ) {
            my $name     = length($prefix) ? "$prefix.$field" : $field;
            my $metadata = $self->_field_metadata_view($name);
            push @{ $marked{$_} }, $name
              for grep { $metadata->{$_} } sort keys %marked;
        }
        my $associations = $relation->associations;
        for my $name ( sort keys %$associations ) {
            next if $associations->{$name}->hidden;
            $walk->(
                $associations->{$name},
                length($prefix) ? "$prefix.$name" : $name
            );
        }
    };
    $walk->( $self, '' );
    return {
        surfaces     => \@surfaces,
        actions      => \@actions,
        field_groups => [],
        fields       => \%marked,
    };
}

# Delegation methods
sub validate_query_library {
    my ( $self, $limits ) = @_;
    require Selecto::QueryLibrary;
    my $report = Selecto::QueryLibrary->validate( $self, $limits );
    Selecto::Error->throw( 'invalid_query_library',
        'query-library declaration failed validation', $report )
      unless $report->{valid};
    return $report;
}

sub query_contract {
    my ($self) = @_;
    require Selecto::Domain::Identity;
    return Selecto::Domain::Identity->normalize($self)->{normalized}{query};
}

sub project_query_contract {
    my ( $class, $contract ) = @_;
    require Selecto::Domain::QueryContract;
    return Selecto::Domain::QueryContract->project($contract);
}

sub validate_write_contract {
    my ( $class, $contract ) = @_;
    require Selecto::Domain::WriteContract;
    return Selecto::Domain::WriteContract->validate($contract);
}

sub compile_write_contract {
    my ( $class, $contract ) = @_;
    require Selecto::Domain::WriteContract;
    return Selecto::Domain::WriteContract->compile($contract);
}

sub validate_query_contract {
    my ( $class, $contract ) = @_;
    require Selecto::Domain::QueryContract;
    return Selecto::Domain::QueryContract->validate($contract);
}

sub validate_schema {
    my ( $class, $contract ) = @_;
    require Selecto::Domain::Schema;
    return Selecto::Domain::Schema->validate($contract);
}

sub validate_capability_policy {
    my ( $class, $contract ) = @_;
    require Selecto::Domain::CapabilityPolicy;
    return Selecto::Domain::CapabilityPolicy->validate($contract);
}

sub project {
    my ( $class, $contract, $projection ) = @_;
    require Selecto::Domain::Projection;
    return Selecto::Domain::Projection->project( $contract, $projection );
}

sub normalize_identity {
    my ( $invocant, @args ) = @_;
    require Selecto::Domain::Identity;
    return Selecto::Domain::Identity->normalize(
        ref($invocant) ? $invocant : $args[0] );
}

sub validate_identity {
    my ( $invocant, @args ) = @_;
    require Selecto::Domain::Identity;
    return Selecto::Domain::Identity->validate(
        ref($invocant) ? $invocant : $args[0] );
}

sub compose_identity {
    my ( $invocant, @args ) = @_;
    require Selecto::Domain::Identity;
    my $base = ref($invocant) ? $invocant : shift @args;
    return Selecto::Domain::Identity->compose( $base, $args[0] );
}

sub query_identity {
    my ( $invocant, @args ) = @_;
    require Selecto::Domain::Identity;
    return Selecto::Domain::Identity->query_identity(
        ref($invocant) ? $invocant : $args[0] );
}

# ---------------------------------------------------------------------------
# Internal helpers
# ---------------------------------------------------------------------------

sub _required_string {
    my ( $value, $label ) = @_;
    Selecto::Error->throw( 'invalid_domain',
        "$label must be a non-empty string" )
      if !defined($value) || ref($value) || "$value" eq '';
    return "$value";
}

sub _nonblank_string {
    my ( $value, $label ) = @_;
    my $text = _required_string( $value, $label );
    Selecto::Error->throw( 'invalid_domain',
        "$label must be a non-empty string" )
      if $text !~ /\S/;
    return $text;
}

sub _object {
    my ( $value, $label ) = @_;
    Selecto::Error->throw( 'invalid_domain', "$label must be an object" )
      unless ref($value) eq 'HASH';
}

sub _reject_unknown {
    my ( $value, $allowed, $location ) = @_;
    my @unknown = sort grep { !$allowed->{$_} } keys %$value;
    Selecto::Error->throw(
        'unknown_domain_key',
        "unknown keys in $location",
        { keys => \@unknown }
    ) if @unknown;
}

sub _validation {
    my ( $run, $path ) = @_;
    return $run->();
}

sub _ownership {
    my ($word) = @_;
    return unless defined($word) && !ref($word);
    return 'composition' if $word eq 'owned' || $word eq 'composition';
    return $word;
}

sub _owned_rows {
    my ( $word, $contract, $name ) = @_;
    return ( _ownership($word) // '' ) eq 'composition' ? 1 : 0;
}

sub _redacted {
    my ( $spec, $name ) = @_;
    return 0 unless ref($spec) eq 'HASH';
    for my $k (qw(hidden_paths redact_fields)) {
        next unless ref( $spec->{$k} ) eq 'ARRAY';
        return 1
          if grep { defined($_) && !ref($_) && "$_" eq $name } @{ $spec->{$k} };
    }
    return 0;
}

sub _own_marks {
    my ( $contract, $name ) = @_;
    return _redacted( $contract, $name ) ? ('hidden') : ();
}

sub _identifier {
    my ( $value, $label ) = @_;
    my $string = _required_string( $value, $label );
    Selecto::Error->throw( 'invalid_identifier', "invalid $label" )
      unless $string =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
    return $string;
}

# Allow optional database schema prefix (e.g. sales.orders) per Domain v3.
sub _table_identifier {
    my ( $value, $label ) = @_;
    my $string = _required_string( $value, $label );
    Selecto::Error->throw( 'invalid_identifier', "invalid $label" )
      unless $string =~
      /\A[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)?\z/;
    return $string;
}

sub _limit_value {
    my ($limit) = @_;
    my $entries = $limit->{entries};
    return {
        ( map { ( $_ => $limit->{$_} ) } qw(domain columns undeclared) ),
        entries => {
            map {
                (
                    $_ => [
                        map { _expression_value($_) }
                          @{ $entries->{$_}{conditions} }
                    ]
                )
              }
              keys %$entries
        },
    };
}

sub _expression_value {
    my ($expression) = @_;
    return undef unless defined $expression;
    return $expression
      unless blessed($expression) && $expression->isa('Selecto::Expression');
    return {
        kind => $expression->kind,
        (
            defined( $expression->alias_name )
            ? ( alias_name => $expression->alias_name )
            : ()
        ),
        (
            $expression->{_query_filter_list} ? ( _query_filter_list => 1 ) : ()
        ),
        arguments => [
            map {
                ref($_) eq 'ARRAY'
                  ? [ map { _expression_value($_) } @$_ ]
                  : _expression_value($_)
            } @{ $expression->arguments }
        ],
    };
}

# ===========================================================================
# Selecto::Domain::Association
# ===========================================================================

package Selecto::Domain::Association;

use 5.034;
use strict;
use warnings;

sub _key_spec {
    my ( $val, $label ) = @_;
    if ( ref($val) eq 'ARRAY' ) {
        return [ map { Selecto::Domain::_identifier( $_, $label ) } @$val ];
    }
    return Selecto::Domain::_identifier( $val, $label );
}

sub new {
    my ( $class, %args ) = @_;
    my $value = $args{value};
    Selecto::Error->throw( 'invalid_domain',
        "association $args{name} must be an object" )
      unless ref($value) eq 'HASH';

    my $join_type = lc(
        Selecto::Domain::_required_string(
            $value->{join_type} // $value->{join_mode} // 'left',
            'join type'
        )
    );
    Selecto::Error->throw( 'invalid_domain',
        "unsupported join type $join_type" )
      unless $join_type =~ /\A(?:left|inner|right|full)\z/;

    my $cardinality = lc(
        Selecto::Domain::_required_string(
            $value->{cardinality} // 'one',
            'association cardinality'
        )
    );
    Selecto::Error->throw( 'invalid_domain',
        "unsupported association cardinality $cardinality" )
      unless $cardinality eq 'one' || $cardinality eq 'many';

    my $fields =
      ref( $value->{fields} ) eq 'HASH' ? { %{ $value->{fields} } } : {};

    my $target_primary_key;
    if ( defined $value->{target_primary_key} ) {
        my $pk = $value->{target_primary_key};
        $target_primary_key = ref($pk) eq 'ARRAY' ? [@$pk] : "$pk";
    }

    my $through =
      defined( $value->{through} )
      ? Selecto::Domain::V3::Decode->copy( $value->{through} )
      : undef;

    return bless {
        name  => Selecto::Domain::_identifier( $args{name}, 'association' ),
        table => Selecto::Domain::_table_identifier(
            $value->{table}, 'association table'
        ),
        fields             => $fields,
        associations       => {},
        queryable          => $value->{queryable},
        owner_key          => _key_spec( $value->{owner_key},   'owner key' ),
        related_key        => _key_spec( $value->{related_key}, 'related key' ),
        cardinality        => $cardinality,
        target_primary_key => $target_primary_key,
        join_type          => $join_type,
        join_mode          => $join_type,
        hidden             => $value->{hidden} ? 1 : 0,
        (
            exists( $value->{on} )
            ? ( on => Selecto::Domain::V3::Decode->copy( $value->{on} ) )
            : ()
        ),
        (
            defined( $value->{ownership} ) ? ( ownership => 'composition' ) : ()
        ),
        (
            defined( $value->{key_compare} )
            ? ( key_compare => $value->{key_compare} )
            : ()
        ),
        ( defined( $value->{alias} ) ? ( alias   => $value->{alias} ) : () ),
        ( defined($through)          ? ( through => $through )        : () ),
        (
            defined( $value->{v3_where} )
            ? ( v3_where =>
                  Selecto::Domain::V3::Decode->copy( $value->{v3_where} ) )
            : ()
        ),
        (
            defined( $value->{conditions} )
            ? ( conditions =>
                  Selecto::Domain::V3::Decode->copy( $value->{conditions} ) )
            : ()
        ),
        (
            defined( $value->{derived} )
            ? ( derived =>
                  Selecto::Domain::V3::Decode->copy( $value->{derived} ) )
            : ()
        ),
        (
            defined( $value->{values} )
            ? (
                values => Selecto::Domain::V3::Decode->copy( $value->{values} ),
                value_fields =>
                  [ @{ $value->{value_fields} // [ sort keys %$fields ] } ],
              )
            : ()
        ),
        (
            defined( $value->{source_scopes} )
            ? ( source_scopes =>
                  Selecto::Domain::V3::Decode->copy( $value->{source_scopes} ) )
            : ()
        ),
        (
            defined( $value->{target_scopes} )
            ? ( target_scopes =>
                  Selecto::Domain::V3::Decode->copy( $value->{target_scopes} ) )
            : ()
        ),
        (
            defined( $value->{scope_pairs} )
            ? ( scope_pairs =>
                  Selecto::Domain::V3::Decode->copy( $value->{scope_pairs} ) )
            : ()
        ),
        (
            defined( $value->{unbound_target_scopes} )
            ? (
                unbound_target_scopes => Selecto::Domain::V3::Decode->copy(
                    $value->{unbound_target_scopes}
                )
              )
            : ()
        ),
        (
            defined( $value->{source_tenant_field} )
            ? ( source_tenant_field => $value->{source_tenant_field} )
            : ()
        ),
        (
            defined( $value->{target_tenant_field} )
            ? ( target_tenant_field => $value->{target_tenant_field} )
            : ()
        ),
        (
            defined( $value->{source_scope_key} )
            ? ( source_scope_key => $value->{source_scope_key} )
            : ()
        ),
        (
            defined( $value->{target_scope_key} )
            ? ( target_scope_key => $value->{target_scope_key} )
            : ()
        ),
        ( $value->{target_shared}     ? ( target_shared     => 1 ) : () ),
        ( $value->{target_owned_rows} ? ( target_owned_rows => 1 ) : () ),
        (
            map {
                exists( $value->{$_} )
                  ? ( $_ => Selecto::Domain::V3::Decode->copy( $value->{$_} ) )
                  : ()
            } qw(v3_write v3_left_out v3_min_items v3_max_items v3_max_changes v3_unique_by v3_identity)
        ),
        _naive_utc => { map { ( $_ => 1 ) } @{ $value->{naive_utc} // [] } },
    }, $class;
}

sub fingerprint_value {
    my ($self) = @_;
    return {
        table       => $self->{table},
        fields      => { %{ $self->{fields} } },
        owner_key   => $self->{owner_key},
        related_key => $self->{related_key},
        join_type   => $self->{join_type},
        cardinality => $self->{cardinality},
        ( $self->{hidden} ? ( hidden => 1 ) : () ),
        (
            defined( $self->{v3_where} )
            ? ( v3_where => $self->{v3_where} )
            : ()
        ),
        ( defined( $self->{through} ) ? ( through => $self->{through} ) : () ),
        ( defined( $self->{derived} ) ? ( derived => $self->{derived} ) : () ),
    };
}

sub name         { return $_[0]->{name}; }
sub table        { return $_[0]->{table}; }
sub fields       { return { %{ $_[0]->{fields} } }; }
sub associations { return { %{ $_[0]->{associations} // {} } }; }
sub queryable    { return $_[0]->{queryable}; }

sub owner_key {
    return ref( $_[0]->{owner_key} ) eq 'ARRAY'
      ? [ @{ $_[0]->{owner_key} } ]
      : $_[0]->{owner_key};
}

sub related_key {
    return
      ref( $_[0]->{related_key} ) eq 'ARRAY'
      ? [ @{ $_[0]->{related_key} } ]
      : $_[0]->{related_key};
}

sub owner_keys {
    return ref( $_[0]->{owner_key} ) eq 'ARRAY'
      ? [ @{ $_[0]->{owner_key} } ]
      : [ $_[0]->{owner_key} ];
}

sub related_keys {
    return
      ref( $_[0]->{related_key} ) eq 'ARRAY'
      ? [ @{ $_[0]->{related_key} } ]
      : [ $_[0]->{related_key} ];
}

sub on {
    return
      defined( $_[0]->{on} )
      ? Selecto::Domain::Loaded::snapshot( $_[0]->{on} )
      : undef;
}
sub join_type   { return $_[0]->{join_type}; }
sub join_mode   { return $_[0]->{join_mode}; }
sub alias       { return $_[0]->{alias}; }
sub cardinality { return $_[0]->{cardinality}; }
sub ownership   { return $_[0]->{ownership}; }
sub key_compare { return $_[0]->{key_compare}; }
sub hidden      { return $_[0]->{hidden} ? 1 : 0; }

sub derived {
    return
      defined( $_[0]->{derived} )
      ? Selecto::Domain::Loaded::snapshot( $_[0]->{derived} )
      : undef;
}

sub values {
    return
      defined( $_[0]->{values} )
      ? Selecto::Domain::Loaded::snapshot( $_[0]->{values} )
      : undef;
}

sub value_fields {
    return
      defined( $_[0]->{value_fields} ) ? [ @{ $_[0]->{value_fields} } ] : undef;
}

sub through {
    return
      defined( $_[0]->{through} )
      ? Selecto::Domain::Loaded::snapshot( $_[0]->{through} )
      : undef;
}

sub v3_where {
    return
      defined( $_[0]->{v3_where} )
      ? Selecto::Domain::Loaded::snapshot( $_[0]->{v3_where} )
      : undef;
}
sub where { return {}; }
sub _pins { return {}; }

sub conditions {
    return
      defined( $_[0]->{conditions} )
      ? Selecto::Domain::Loaded::snapshot( $_[0]->{conditions} )
      : undef;
}

sub target_primary_key {
    my $key = $_[0]->{target_primary_key};
    return ref($key) eq 'ARRAY' ? [@$key] : $key;
}

sub _target_primary_keys {
    my $key = $_[0]->{target_primary_key};
    return ref($key) eq 'ARRAY' ? @$key : $key // ();
}

sub source_scopes {
    return Selecto::Domain::Loaded::snapshot( $_[0]->{source_scopes} // {} );
}

sub target_scopes {
    return Selecto::Domain::Loaded::snapshot( $_[0]->{target_scopes} // {} );
}

sub scope_pairs {
    return Selecto::Domain::Loaded::snapshot( $_[0]->{scope_pairs} // [] );
}

sub unbound_target_scopes {
    return Selecto::Domain::Loaded::snapshot( $_[0]->{unbound_target_scopes}
          // [] );
}
sub source_scope_key    { return $_[0]->{source_scope_key}; }
sub target_scope_key    { return $_[0]->{target_scope_key}; }
sub source_tenant_field { return $_[0]->{source_tenant_field}; }
sub target_tenant_field { return $_[0]->{target_tenant_field}; }
sub target_shared       { return $_[0]->{target_shared}     ? 1 : 0; }
sub target_owned_rows   { return $_[0]->{target_owned_rows} ? 1 : 0; }
sub display_field       { return undef; }
sub dimension_key       { return undef; }
sub display_name        { return undef; }
sub display_fallback    { return undef; }

sub v3_write {
    return defined( $_[0]->{v3_write} ) ? [ @{ $_[0]->{v3_write} } ] : undef;
}
sub v3_left_out    { return $_[0]->{v3_left_out}; }
sub v3_min_items   { return $_[0]->{v3_min_items}; }
sub v3_max_items   { return $_[0]->{v3_max_items}; }
sub v3_max_changes { return $_[0]->{v3_max_changes}; }

sub v3_unique_by {
    return
      defined( $_[0]->{v3_unique_by} )
      ? Selecto::Domain::Loaded::snapshot( $_[0]->{v3_unique_by} )
      : undef;
}

sub v3_identity {
    return
      defined( $_[0]->{v3_identity} ) ? [ @{ $_[0]->{v3_identity} } ] : undef;
}

1;

__END__

=head1 NAME

Selecto::Domain - the governed Domain v3 contract for one root relation

=head1 DESCRIPTION

Selecto::Domain loads, validates, fingerprints, and exposes Selecto Domain
format version 3 documents. Unknown keys are refused at every depth except
C<annotations>, every table declares C<rows> explicitly, and the normative
fingerprint is SHA-256 of RFC 8785 JCS excluding C<annotations>.

=head2 Copies of contract sections: C<writes>

C<< $domain->writes >> returns a detached copy of the write policy, or an
empty hash reference when there is no policy. Editing the copy leaves the
domain unchanged.

=cut
