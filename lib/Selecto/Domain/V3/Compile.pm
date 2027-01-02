package Selecto::Domain::V3::Compile;

use 5.034;
use strict;
use warnings;
no overloading;

use JSON::PP                    ();
use Selecto::Domain::V3::Decode ();
use Selecto::Domain::V3::Check  ();
use Selecto::Domain::V3::Values ();
use Selecto::Error              ();

# Compiles a validated Domain v3 document into the internal runtime
# representation consumed by Selecto::Domain, SQL, Engine, Write, Action,
# Lookup, and API modules.
#
# Invariant: input MUST already have passed Selecto::Domain::V3::Check->check_raw.

my %KNOWN_EXTENSIONS = map { $_ => 1 } qw(catalog authorization);

sub check_extensions {
    my ( $class, $raw ) = @_;
    my $exts = $raw->{extensions};
    return unless ref($exts) eq 'HASH';
    for my $name ( sort keys %$exts ) {
        next if $KNOWN_EXTENSIONS{$name};
        Selecto::Error->throw(
            'unsupported_feature',
            "domain uses unknown extension $name",
            {
                extension => $name,
                pointer   => '/extensions/'
                  . Selecto::Domain::V3::Decode::escape_pointer($name)
            }
        );
    }
    return 1;
}

# Build a lowered internal contract hash from a validated v3 document while
# preserving every v3 semantic attribute cleanly.
#
# Returns {
#   v3_document    => $clean_v3_copy,
#   runtime_doc    => $compiled_runtime_hash,  # for Selecto::Domain->_compile_v3
#   tables         => \%lifted_tables,         # source, schemas/*, __inline_*, __further_*
#   scopes         => \%root_scopes,           # e.g. { tenant => 'tenant_id', site => 'site_id' }
#   all_tenants    => 0|1,
#   shared         => 0|1,
#   derived_tables => \%derived_meta,
#   owned_tree     => \%owned_meta,
#   v3_actions     => \%actions_meta,
#   v3_writes      => \%writes_meta,
#   v3_functions   => \%functions_meta,
#   hidden_assocs  => \%hidden_assocs_by_table,
# }
sub compile {
    my ( $class, $raw ) = @_;
    $class->check_extensions($raw);

    my $v3 = Selecto::Domain::V3::Decode->copy($raw);
    my $d  = Selecto::Domain::V3::Check->_new_state($v3);
    $d->_read();

# Assign clean internal schema IDs for all tables (named schemas keep their
# name; inline `to` tables and `further` associations-of-associations get
# deterministic internal IDs so SQL / Association / Retarget resolve them uniformly).
    my %id_to_schema;
    my %tables;
    my %derived_tables;
    my %hidden_assocs;

    my $schema_name_for = sub {
        my ($id) = @_;
        return 'source'           if $id eq 'source';
        return $id                if $id =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
        return $id_to_schema{$id} if exists $id_to_schema{$id};
        ( my $clean = $id ) =~ s/[^A-Za-z0-9_]+/_/g;
        my $candidate = "__v3_$clean";
        my $n         = 0;
        while ( exists $tables{$candidate} || $candidate eq 'source' ) {
            $candidate = "__v3_${clean}_" . ( ++$n );
        }
        return $id_to_schema{$id} = $candidate;
    };

    # First register all IDs so association targets resolve cleanly.
    for my $id ( sort keys %{ $d->{tables} } ) {
        my $sname = $schema_name_for->($id);
        $tables{$sname} = undef;
    }

    for my $id ( sort keys %{ $d->{tables} } ) {
        my $sname      = $schema_name_for->($id);
        my $tbl        = $d->{tables}{$id};
        my $rows       = $d->_rows_of($id);
        my $is_derived = $d->_derived($id);

        my %entry = (
            id           => $id,
            schema_name  => $sname,
            is_derived   => $is_derived,
            source_table => $tbl->{source_table},
            source_kind  => $tbl->{source_kind} // 'table',
            primary_key  =>
              Selecto::Domain::V3::Decode->copy( $tbl->{primary_key} ),
            rows   => Selecto::Domain::V3::Decode->copy($rows),
            scopes => ref($rows) eq 'HASH'
            ? {
                map { $_ => $rows->{$_} }
                grep {
                    defined( $rows->{$_} ) && index( $rows->{$_}, "\x00" ) != 0
                  }
                  keys %$rows
              }
            : {},
            shared => ( !ref($rows) && defined($rows) && $rows eq 'shared' ) ? 1
            : 0,
            owned_rows => ( !ref($rows) && defined($rows) && $rows eq 'owned' )
            ? 1
            : 0,
            columns =>
              Selecto::Domain::V3::Decode->copy( $tbl->{columns} // {} ),
            field_order => $tbl->{field_order}
            ? Selecto::Domain::V3::Decode->copy( $tbl->{field_order} )
            : [ sort keys %{ $tbl->{columns} // {} } ],
            label_field => $tbl->{label_field},
            lookup      => defined( $tbl->{lookup} )
            ? Selecto::Domain::V3::Decode->copy( $tbl->{lookup} )
            : undef,
            row_revision => defined( $tbl->{row_revision} )
            ? Selecto::Domain::V3::Decode->copy( $tbl->{row_revision} )
            : undef,
            unique_keys => defined( $tbl->{unique_keys} )
            ? Selecto::Domain::V3::Decode->copy( $tbl->{unique_keys} )
            : undef,
            rules => defined( $tbl->{rules} )
            ? Selecto::Domain::V3::Decode->copy( $tbl->{rules} )
            : undef,
            label       => $tbl->{label},
            description => $tbl->{description},
            synonyms    => $tbl->{synonyms}
            ? Selecto::Domain::V3::Decode->copy( $tbl->{synonyms} )
            : undef,
            associations => {},
        );

        if ($is_derived) {
            my %dm = (
                id => $sname,
                kind => defined( $tbl->{query} ) ? 'query'
                : defined( $tbl->{values} ) ? 'values'
                : 'entries',
                query => defined( $tbl->{query} )
                ? Selecto::Domain::V3::Decode->copy( $tbl->{query} )
                : undef,
                values => defined( $tbl->{values} )
                ? Selecto::Domain::V3::Decode->copy( $tbl->{values} )
                : undef,
                entries => defined( $tbl->{entries} )
                ? Selecto::Domain::V3::Decode->copy( $tbl->{entries} )
                : undef,
                from        => $d->_from($id),
                from_schema => $d->_from($id) ne ''
                ? $schema_name_for->( $d->_from($id) )
                : '',
                scopes      => $entry{scopes},
                owned_rows  => $entry{owned_rows},
                columns     => $entry{columns},
                primary_key => $entry{primary_key},
            );
            $entry{derived} = \%dm;
            $derived_tables{$sname} = \%dm;

         # Give derived tables a synthetic source_table name for SQL compilation
            $entry{source_table} = $sname unless defined $entry{source_table};
        }

        my $assocs =
          ref( $tbl->{associations} ) eq 'HASH' ? $tbl->{associations} : {};
        for my $aname ( sort keys %$assocs ) {
            my $a = $assocs->{$aname};
            next unless ref($a) eq 'HASH';
            my $to_id = $d->_leads_to( $id, $aname );
            my $to_sn = $to_id ne '' ? $schema_name_for->($to_id) : $a->{to};
            my %acopy = %{ Selecto::Domain::V3::Decode->copy($a) };
            $acopy{to_schema} = $to_sn;
            $acopy{to_id}     = $to_id;
            if ( ref( $acopy{through} ) eq 'HASH'
                && defined $acopy{through}{schema} )
            {
                $acopy{through}{schema_name} =
                  $schema_name_for->( $acopy{through}{schema} );
            }
            $entry{associations}{$aname} = \%acopy;
            $hidden_assocs{$sname}{$aname} = 1
              if Selecto::Domain::V3::Decode::is_bool( $a->{hidden} )
              && ${ $a->{hidden} };
        }

        $tables{$sname} = \%entry;
    }

    my $root = $tables{source};
    my $all_tenants =
      (      defined( $v3->{tenants} )
          && !ref( $v3->{tenants} )
          && $v3->{tenants} eq 'all' ) ? 1 : 0;

   # Build the runtime document that Selecto::Domain::_compile_v3 populates into
   # Selecto::Domain + Selecto::Domain::Association + Write/Action subsystems.
    my $runtime_doc = _build_runtime_doc( $v3, \%tables, $all_tenants, $d );

    return {
        v3_document    => $v3,
        runtime_doc    => $runtime_doc,
        tables         => \%tables,
        scopes         => $root->{scopes},
        all_tenants    => $all_tenants,
        shared         => $root->{shared},
        derived_tables => \%derived_tables,
        hidden_assocs  => \%hidden_assocs,
        v3_writes  => Selecto::Domain::V3::Decode->copy( $v3->{writes}  // {} ),
        v3_actions => Selecto::Domain::V3::Decode->copy( $v3->{actions} // {} ),
        v3_functions =>
          Selecto::Domain::V3::Decode->copy( $v3->{functions} // {} ),
        annotations =>
          Selecto::Domain::V3::Decode->copy( $v3->{annotations} // {} ),
    };
}

sub _build_runtime_doc {
    my ( $v3, $tables, $all_tenants, $d ) = @_;
    my $root = $tables->{source};

    my %doc = (
        schema_version => 3,
        name           => $v3->{name},
        source         => _runtime_relation( $root, $tables, 'source' ),
        schemas        => {},
        joins          => _runtime_joins( $root, $tables, {} ),
    );

    for my $sname ( sort keys %$tables ) {
        next if $sname eq 'source';
        $doc{schemas}{$sname} =
          _runtime_relation( $tables->{$sname}, $tables, $sname );
    }

    # Tenancy
    $doc{tenants} = 'all' if $all_tenants;

    # Copy top-level query/governance sections directly
    for my $k (
        qw(
        domain_version label description synonyms
        default_selected required_selected required_order_by required_group_by
        required_filters filters functions database_extensions query_library
        ratio_measures pagination imports events published_views
        json_schemas path_aliases capabilities extensions annotations hidden_paths
        )
      )
    {
        $doc{$k} = Selecto::Domain::V3::Decode->copy( $v3->{$k} )
          if exists $v3->{$k};
    }

    if ( my $retarget = $v3->{retarget} ) {
        $doc{retarget} =
          exists $retarget->{targets}
          ? { targets =>
              Selecto::Domain::V3::Decode->copy( $retarget->{targets} ) }
          : {};
    }

    if ( my $library = $doc{query_library} ) {
        for my $segment ( values %{ $library->{segments} // {} } ) {
            for my $param ( values %{ $segment->{parameters} // {} } ) {
                $param->{required} =
                  exists $param->{default} ? JSON::PP::false : JSON::PP::true;
            }
        }
    }

    # Map hidden_paths into redact_fields for core query/API hiding enforcement
    if ( ref( $v3->{hidden_paths} ) eq 'ARRAY' && @{ $v3->{hidden_paths} } ) {
        $doc{redact_fields} =
          Selecto::Domain::V3::Decode->copy( $v3->{hidden_paths} );
    }

# Build table-level Data Rules (root rules + lowered column rules/normalize + action input rules)
    $doc{rules} = Selecto::Domain::V3::Decode->copy( $root->{rules} )
      if defined $root->{rules};

    # Build runtime writes from v3 writes + source columns + owned associations
    if (   ref( $v3->{writes} ) eq 'HASH'
        || ref( $v3->{actions} ) eq 'HASH'
        || defined( $root->{row_revision} ) )
    {
        $doc{writes} =
          _compile_writes( $v3->{writes}, $root, $tables, $all_tenants, {},
            $d );
    }

    # Build runtime actions from v3 actions
    if ( ref( $v3->{actions} ) eq 'HASH' ) {
        $doc{actions} = _compile_actions( $v3->{actions}, $root, $tables );
        _derive_v3_action_prerequisites( \%doc, $v3->{actions} );
    }

    return \%doc;
}

sub _derive_v3_action_prerequisites {
    my ( $doc, $actions ) = @_;
    my $source  = $doc->{source} or return;
    my $columns = $source->{columns};
    my $fields  = $source->{fields};
    return unless ref($columns) eq 'HASH' && ref($fields) eq 'ARRAY';

    for my $aid ( sort keys %$actions ) {
        my $action = $actions->{$aid};
        next unless ref($action) eq 'HASH';
        next
          if defined( $action->{prerequisite_column} )
          && Selecto::Domain::V3::Decode::is_bool(
            $action->{prerequisite_column} )
          && !${ $action->{prerequisite_column} };
        my $if_list = ref( $action->{if} ) eq 'ARRAY' ? $action->{if} : [];
        next unless @$if_list;
        my $fname = "can_$aid";
        next if exists( $columns->{$fname} ) || grep { $_ eq $fname } @$fields;

        my @clauses;
        for my $cond (@$if_list) {
            push @clauses, _v3_if_to_pred_clauses($cond);
        }
        next unless @clauses;
        my $expr = [ 'and', \@clauses ];
        my $label =
          ( defined( $action->{label} )
              && !ref( $action->{label} ) ? "$action->{label}" : $aid )
          . ' prerequisites met';
        $columns->{$fname} = {
            type                 => 'boolean',
            label                => $label,
            action_prerequisites => $aid,
            computed             => {
                kind       => 'predicate',
                expression => $expr,
                (
                    _v3_pred_needs_non_null($expr)
                    ? ( non_null => JSON::PP::true )
                    : ()
                ),
            },
        };
        push @$fields, $fname;
        my $fc = ( ( $doc->{components} //= {} )->{filter_choices} //= {} );
        $fc->{$fname} //= {
            label   => $label,
            choices => [
                { value => 'true',  label => 'Yes' },
                { value => 'false', label => 'No' },
            ],
        };
    }
    return;
}

sub _v3_pred_needs_non_null {
    my ( $node, $guarded_cols ) = @_;
    return 1 unless ref($node) eq 'ARRAY' && @$node && !ref( $node->[0] );
    my $op = $node->[0];
    return 0 if $op eq 'is_null' || $op eq 'not_null' || $op eq 'exists';
    if ( $op eq 'and' && ref( $node->[1] ) eq 'ARRAY' ) {
        my %guarded = %{ $guarded_cols // {} };
        for my $sub ( @{ $node->[1] } ) {
            if (   ref($sub) eq 'ARRAY'
                && @$sub >= 2
                && !ref( $sub->[0] )
                && $sub->[0] eq 'not_null'
                && defined( $sub->[1] )
                && !ref( $sub->[1] ) )
            {
                $guarded{ $sub->[1] } = 1;
            }
        }
        for my $sub ( @{ $node->[1] } ) {
            return 1 if _v3_pred_needs_non_null( $sub, \%guarded );
        }
        return 0;
    }
    # Only comparisons whose left operand is guaranteed non-null AND whose right
    # operand(s) are non-null literals can avoid SQL 3VL NULL without CASE WHEN.
    if ( $op =~ /\A(?:eq|ne|lt|lte|gt|gte)\z/ && @$node == 3 ) {
        my ( $col, $rhs ) = @{$node}[ 1, 2 ];
        return 0
          if defined($col)
          && !ref($col)
          && ( $guarded_cols // {} )->{$col}
          && defined($rhs)
          && ( !ref($rhs) || JSON::PP::is_bool($rhs) );
        return 1;
    }
    if ( ( $op eq 'in' || $op eq 'not_in' ) && @$node == 3 ) {
        my ( $col, $rhs ) = @{$node}[ 1, 2 ];
        if (   defined($col)
            && !ref($col)
            && ( $guarded_cols // {} )->{$col}
            && ref($rhs) eq 'ARRAY' )
        {
            return 0
              unless grep { !defined($_) || ( ref($_) && !JSON::PP::is_bool($_) ) }
              @$rhs;
        }
        return 1;
    }
    return 1;
}

sub _v3_if_to_pred_clauses {
    my ( $cond, $negated ) = @_;
    return () unless ref($cond) eq 'ARRAY' && @$cond >= 2 && !ref( $cond->[0] );
    my $op = $cond->[0];
    if ( $op eq 'and' ) {
        return () unless ref( $cond->[1] ) eq 'ARRAY';
        my @subs = map { _v3_if_to_pred_clauses( $_, $negated ) } @{ $cond->[1] };
        return @subs ? ( [ 'and', \@subs ] ) : ();
    }
    if ( $op eq 'or' ) {
        return () unless ref( $cond->[1] ) eq 'ARRAY';
        my @subs;
        for my $item ( @{ $cond->[1] } ) {
            my @c = _v3_if_to_pred_clauses( $item, $negated );
            next unless @c;
            push @subs, @c == 1 ? $c[0] : [ 'and', \@c ];
        }
        return @subs ? ( [ 'or', \@subs ] ) : ();
    }
    if ( $op eq 'not' ) {
        my @c = _v3_if_to_pred_clauses( $cond->[1], 1 );
        return () unless @c;
        return ( [ 'not', @c == 1 ? $c[0] : [ 'and', \@c ] ] );
    }
    if ( $op eq 'exists' ) {
        my $copy = Selecto::Domain::V3::Decode->copy($cond);
        if ( @$copy >= 3 && defined( $copy->[2] ) ) {
            my @c = _v3_if_to_pred_clauses( $copy->[2], $negated );
            $copy->[2] = @c == 1 ? $c[0] : [ 'and', \@c ] if @c;
        }
        return ($copy);
    }
    my $col  = $cond->[1];
    my $copy = Selecto::Domain::V3::Decode->copy($cond);
    $copy->[0] = 'ne' if $op eq 'neq';
    if ( !$negated && !ref($col) && $op =~ /\A(?:eq|lt|lte|gt|gte|in)\z/ ) {
        return ( [ 'not_null', $col ], $copy );
    }
    return ($copy);
}

sub _runtime_relation {
    my ( $tbl, $tables, $sname ) = @_;
    my %rel = (
        source_table => $tbl->{source_table},
        primary_key => Selecto::Domain::V3::Decode->copy( $tbl->{primary_key} ),
        fields      => [ @{ $tbl->{field_order} } ],
        columns     => {},
        associations => {},
    );
    $rel{source_kind} = $tbl->{source_kind}
      if defined $tbl->{source_kind} && $tbl->{source_kind} ne 'table';
    $rel{rows} = Selecto::Domain::V3::Decode->copy( $tbl->{rows} )
      if defined $tbl->{rows};
    $rel{scopes} = Selecto::Domain::V3::Decode->copy( $tbl->{scopes} )
      if keys %{ $tbl->{scopes} // {} };
    $rel{label_field} = $tbl->{label_field} if defined $tbl->{label_field};
    $rel{lookup}      = Selecto::Domain::V3::Decode->copy( $tbl->{lookup} )
      if defined $tbl->{lookup};
    $rel{derived} = Selecto::Domain::V3::Decode->copy( $tbl->{derived} )
      if $tbl->{is_derived};
    $rel{values} = Selecto::Domain::V3::Decode->copy( $tbl->{derived}{values} )
      if $tbl->{is_derived} && $tbl->{derived}{kind} eq 'values';

    if ( defined $tbl->{scopes}{tenant} ) {
        $rel{tenant_field} = $tbl->{scopes}{tenant};
    }
    elsif ( $tbl->{shared} && $sname ne 'source' ) {
        $rel{tenant_field} = JSON::PP::false;
    }

    my @redacted;
    for my $cname ( sort keys %{ $tbl->{columns} } ) {
        my $col = Selecto::Domain::V3::Decode->copy( $tbl->{columns}{$cname} );
        my $is_hidden = Selecto::Domain::V3::Decode::is_bool( $col->{hidden} )
          && ${ $col->{hidden} };
        my $is_write_only =
          Selecto::Domain::V3::Decode::is_bool( $col->{write_only} )
          && ${ $col->{write_only} };
        if ( $is_hidden || $is_write_only ) {
            push @redacted, $cname;
        }
        if ($is_write_only) {
            $col->{selectable}   = JSON::PP::false;
            $col->{filterable}   = JSON::PP::false;
            $col->{sortable}     = JSON::PP::false;
            $col->{groupable}    = JSON::PP::false;
            $col->{aggregatable} = JSON::PP::false;
        }
        if ( ref( $col->{computed} ) eq 'HASH' ) {
            my $ckind = $col->{computed}{kind} // '';
            if ( $ckind eq 'temporal_delta' || $ckind eq 'bucket' ) {
                require Selecto::Domain::Synthetic;
                my $lookup_type = sub {
                    my ($path) = @_;
                    my @parts  = split /\./, $path;
                    my $cur    = $tbl;
                    while ( @parts > 1 ) {
                        my $seg = shift @parts;
                        my $a   = ( $cur->{associations} // {} )->{$seg}
                          or return;
                        $cur = $tables->{ $a->{to_schema} } or return;
                    }
                    my $c = ( $cur->{columns} // {} )->{ $parts[0] };
                    return ref($c) eq 'HASH' ? $c->{type} : undef;
                };
                if ( $ckind eq 'temporal_delta' && !exists $col->{unit} ) {
                    my $u = $col->{computed}{unit} // 'day';
                    $col->{unit} = {
                        kind => 'duration',
                        code => ( $u eq 'hour' ? 'hour' : 'day' )
                    };
                }
                $col->{computed} = {
                    kind       => 'expression',
                    expression => Selecto::Domain::Synthetic->expand(
                        $cname, $col->{computed}, $lookup_type
                    ),
                };
            }
            elsif ( $ckind eq 'expression'
                && ref( $col->{computed}{expression} ) eq 'ARRAY' )
            {
                require Selecto::ValueExpression;
                $col->{computed}{expression} = Selecto::ValueExpression->parse(
                    $col->{computed}{expression} );
            }
        }
        $rel{columns}{$cname} = $col;
    }
    $rel{redact_fields} = \@redacted if @redacted;

    for my $aname ( sort keys %{ $tbl->{associations} } ) {
        my $a = $tbl->{associations}{$aname};
        $rel{associations}{$aname} =
          _runtime_association( $aname, $a, $tbl, $tables );
    }
    return \%rel;
}

sub _runtime_association {
    my ( $aname, $a, $owner_tbl, $tables ) = @_;
    my $to_sn  = $a->{to_schema};
    my $to_tbl = $tables->{$to_sn};
    my %assoc  = (
        queryable   => $to_sn,
        field       => $aname,
        cardinality => $a->{cardinality},
        join        => $a->{join},
    );
    $assoc{hidden} = JSON::PP::true
      if Selecto::Domain::V3::Decode::is_bool( $a->{hidden} )
      && ${ $a->{hidden} };
    $assoc{key_compare} = $a->{key_compare} if defined $a->{key_compare};
    $assoc{synonyms}    = Selecto::Domain::V3::Decode->copy( $a->{synonyms} )
      if defined $a->{synonyms};
    $assoc{label}       = $a->{label}       if defined $a->{label};
    $assoc{description} = $a->{description} if defined $a->{description};
    $assoc{ownership}   = 'owned'
      if Selecto::Domain::V3::Decode::is_bool( $a->{owned} )
      && ${ $a->{owned} };

    my $src_scopes = $owner_tbl->{scopes} // {};
    my $tgt_scopes = $to_tbl ? ( $to_tbl->{scopes} // {} ) : {};
    $assoc{source_scopes} = Selecto::Domain::V3::Decode->copy($src_scopes)
      if keys %$src_scopes;
    $assoc{target_scopes} = Selecto::Domain::V3::Decode->copy($tgt_scopes)
      if keys %$tgt_scopes;
    $assoc{target_shared}     = 1 if $to_tbl && $to_tbl->{shared};
    $assoc{target_owned_rows} = 1 if $to_tbl && $to_tbl->{owned_rows};
    $assoc{derived} = Selecto::Domain::V3::Decode->copy( $to_tbl->{derived} )
      if $to_tbl && $to_tbl->{is_derived};

    my ( @scope_pairs, @unbound_scopes );
    my $paired_src_tenant = $src_scopes->{tenant};
    if (   keys(%$src_scopes) > 1
        && keys(%$tgt_scopes) == 1
        && defined( $tgt_scopes->{tenant} )
        && defined( $src_scopes->{tenant} )
        && $tgt_scopes->{tenant} ne $src_scopes->{tenant}
        && grep { $_ eq $tgt_scopes->{tenant} } values %$src_scopes )
    {
        $paired_src_tenant = $tgt_scopes->{tenant};
    }
    for my $sname ( sort keys %$tgt_scopes ) {
        if ( $sname eq 'tenant' && defined $paired_src_tenant ) {
            push @scope_pairs,
              [ $paired_src_tenant, $tgt_scopes->{tenant}, 'tenant' ];
        }
        elsif ( exists $src_scopes->{$sname} ) {
            push @scope_pairs,
              [ $src_scopes->{$sname}, $tgt_scopes->{$sname}, $sname ];
        }
        else {
            push @unbound_scopes, [ $sname, $tgt_scopes->{$sname} ];
        }
    }
    $assoc{scope_pairs}           = \@scope_pairs    if @scope_pairs;
    $assoc{unbound_target_scopes} = \@unbound_scopes if @unbound_scopes;
    if ( exists $tgt_scopes->{tenant} ) {
        $assoc{target_tenant_field} = $tgt_scopes->{tenant};
        $assoc{source_tenant_field} = $paired_src_tenant
          if defined $paired_src_tenant;
    }

    if ( ref( $a->{on} ) eq 'HASH' ) {
        my @keys = sort keys %{ $a->{on} };
        if ( @keys == 1 ) {
            $assoc{owner_key}   = $keys[0];
            $assoc{related_key} = $a->{on}{ $keys[0] };
        }
        else {
            $assoc{owner_key}   = \@keys;
            $assoc{related_key} = [ map { $a->{on}{$_} } @keys ];
        }
        $assoc{on} = Selecto::Domain::V3::Decode->copy( $a->{on} );
        if ( defined($paired_src_tenant) && exists $tgt_scopes->{tenant} ) {
            $assoc{source_scope_key} = $paired_src_tenant;
            $assoc{target_scope_key} = $tgt_scopes->{tenant};
        }
    }
    elsif ( ref( $a->{through} ) eq 'HASH' ) {
        my $th        = $a->{through};
        my $th_sn     = $th->{schema_name} // $th->{schema};
        my $th_tbl    = $tables->{$th_sn};
        my $th_scopes = $th_tbl ? ( $th_tbl->{scopes} // {} ) : {};
        my @fkeys     = sort keys %{ $th->{from} // {} };
        my @tkeys     = sort keys %{ $th->{to}   // {} };
        my %rth       = (
            schema    => $th_sn,
            table     => $th_tbl ? $th_tbl->{source_table} : $th->{schema},
            owner_key => @fkeys == 1
            ? $th->{from}{ $fkeys[0] }
            : [ map { $th->{from}{$_} } @fkeys ],
            related_key => @tkeys == 1 ? $tkeys[0] : \@tkeys,
            from        => Selecto::Domain::V3::Decode->copy( $th->{from} ),
            to          => Selecto::Domain::V3::Decode->copy( $th->{to} ),
            scopes      => Selecto::Domain::V3::Decode->copy($th_scopes),
            shared      => $th_tbl && $th_tbl->{shared}     ? 1 : 0,
            owned_rows  => $th_tbl && $th_tbl->{owned_rows} ? 1 : 0,
        );
        if (   exists $src_scopes->{tenant}
            && exists $th_scopes->{tenant}
            && exists $tgt_scopes->{tenant} )
        {
            $rth{source_scope_key}  = $src_scopes->{tenant};
            $rth{through_scope_key} = $th_scopes->{tenant};
            $rth{target_scope_key}  = $tgt_scopes->{tenant};
        }
        $rth{target_key_cast} = $th->{target_key_cast}
          if defined $th->{target_key_cast};
        $rth{v3_where} = Selecto::Domain::V3::Decode->copy( $th->{where} )
          if ref( $th->{where} ) eq 'ARRAY' && @{ $th->{where} };
        $assoc{owner_key} = @fkeys == 1 ? $fkeys[0] : \@fkeys;
        $assoc{related_key} =
            @tkeys == 1
          ? $th->{to}{ $tkeys[0] }
          : [ map { $th->{to}{$_} } @tkeys ];
        $assoc{through} = \%rth;
    }

    if ( ref( $a->{where} ) eq 'ARRAY' && @{ $a->{where} } ) {
        $assoc{v3_where} = Selecto::Domain::V3::Decode->copy( $a->{where} );
        my $conds = _v3_where_to_conditions( $a->{where}, $to_tbl );
        $assoc{conditions} = $conds if @$conds;
    }

    # Preserve v3 write bounds on owned associations
    for my $wk (
        qw(write left_out min_items max_items max_changes unique_by identity))
    {
        $assoc{"v3_$wk"} = Selecto::Domain::V3::Decode->copy( $a->{$wk} )
          if exists $a->{$wk};
    }

    return \%assoc;
}

my %_FLIP_COND_OP = (
    eq  => 'eq',
    ne  => 'ne',
    neq => 'ne',
    lt  => 'gt',
    lte => 'gte',
    gt  => 'lt',
    gte => 'lte',
);

sub _computed_literal_value {
    my ( $tbl, $col_name ) = @_;
    return ( 0, undef )
      unless ref($tbl) eq 'HASH'
      && ref( $tbl->{columns} ) eq 'HASH'
      && ref( $tbl->{columns}{$col_name} ) eq 'HASH';
    my $comp = $tbl->{columns}{$col_name}{computed};
    return ( 0, undef )
      unless ref($comp) eq 'HASH' && ( $comp->{kind} // '' ) eq 'expression';
    my $expr = $comp->{expression};
    if (   ref($expr) eq 'ARRAY'
        && @$expr >= 2
        && !ref( $expr->[0] )
        && $expr->[0] eq 'literal' )
    {
        return ( 1, Selecto::Domain::V3::Decode->copy( $expr->[1] ) );
    }
    return ( 0, undef );
}

sub _v3_where_to_conditions {
    my ( $where, $tgt_tbl ) = @_;
    return [] unless ref($where) eq 'ARRAY';
    my @out;
    for my $w (@$where) {
        next unless ref($w) eq 'ARRAY' && @$w >= 2 && !ref( $w->[0] );
        my $op = $w->[0];
        if ( @$w == 3 && exists $_FLIP_COND_OP{$op} ) {
            if (  !ref( $w->[1] )
                && ref( $w->[2] ) eq 'ARRAY'
                && @{ $w->[2] } == 2
                && ( $w->[2][0] // '' ) eq 'this'
                && !ref( $w->[2][1] ) )
            {
                my ( $is_lit, $lit_val ) =
                  _computed_literal_value( $tgt_tbl, $w->[1] );
                push @out,
                  {
                    left  => $w->[2][1],
                    op    => $_FLIP_COND_OP{$op},
                    right => $w->[1],
                    open  => 0,
                    ( $is_lit ? ( right_literal => $lit_val ) : () ),
                  };
            }
            elsif ( ref( $w->[1] ) eq 'ARRAY'
                && @{ $w->[1] } == 2
                && ( $w->[1][0] // '' ) eq 'this'
                && !ref( $w->[1][1] )
                && !ref( $w->[2] ) )
            {
                my ( $is_lit, $lit_val ) =
                  _computed_literal_value( $tgt_tbl, $w->[2] );
                push @out,
                  {
                    left  => $w->[1][1],
                    op    => ( $op eq 'neq' ? 'ne' : $op ),
                    right => $w->[2],
                    open  => 0,
                    ( $is_lit ? ( right_literal => $lit_val ) : () ),
                  };
            }
        }
        elsif ($op eq 'or'
            && @$w == 2
            && ref( $w->[1] ) eq 'ARRAY'
            && @{ $w->[1] } == 2 )
        {
            my ( $b1, $b2 ) = @{ $w->[1] };
            my ( $null_col, $cmp );
            if (   ref($b1) eq 'ARRAY'
                && @$b1 == 2
                && ( $b1->[0] // '' ) eq 'is_null'
                && !ref( $b1->[1] ) )
            {
                ( $null_col, $cmp ) = ( $b1->[1], $b2 );
            }
            elsif ( ref($b2) eq 'ARRAY'
                && @$b2 == 2
                && ( $b2->[0] // '' ) eq 'is_null'
                && !ref( $b2->[1] ) )
            {
                ( $null_col, $cmp ) = ( $b2->[1], $b1 );
            }
            if (   defined($null_col)
                && ref($cmp) eq 'ARRAY'
                && @$cmp == 3
                && exists $_FLIP_COND_OP{ $cmp->[0] // '' } )
            {
                if (   !ref( $cmp->[1] )
                    && $cmp->[1] eq $null_col
                    && ref( $cmp->[2] ) eq 'ARRAY'
                    && @{ $cmp->[2] } == 2
                    && ( $cmp->[2][0] // '' ) eq 'this'
                    && !ref( $cmp->[2][1] ) )
                {
                    push @out,
                      {
                        left  => $cmp->[2][1],
                        op    => $_FLIP_COND_OP{ $cmp->[0] },
                        right => $null_col,
                        open  => 1,
                      };
                }
            }
        }
    }
    return \@out;
}

# Build the join tree from associations (since in v3 each association IS the join).
# Cycle-guarded per association place so self-joins terminate after 1 hop (and
# explicit associations-of-associations continue along their __v3_* target).
sub _runtime_joins {
    my ( $tbl, $tables, $seen_places ) = @_;
    my %joins;
    for my $aname ( sort keys %{ $tbl->{associations} } ) {
        my $a     = $tbl->{associations}{$aname};
        my $place = "$tbl->{id}/associations/$aname";
        next if $seen_places->{$place};
        my %entry  = ( type => $a->{join} );
        my $to_tbl = $tables->{ $a->{to_schema} };
        if ( $to_tbl && keys %{ $to_tbl->{associations} } ) {
            my $nested = _runtime_joins( $to_tbl, $tables,
                { %$seen_places, $place => 1 } );
            $entry{joins} = $nested if keys %$nested;
        }
        $joins{$aname} = \%entry;
    }
    return \%joins;
}

# A reference by several columns, the whole primary key of the other table without its
# scopes: {keys => [[column, column there], ...], references => {...}}. A write that sets
# one of the columns has to name a row that is there. Two associations by the same columns
# to different tables leave open which one is meant: "tables" counts them.
sub _add_composite_key {
    my ( $writes, $to_tbl, $schema, $key, $scopes ) = @_;
    my @there     = sort values %$key;
    my %to_scopes = map { ( $_ => 1 ) } values %{ $to_tbl->{scopes} // {} };
    my @primary =
      sort grep { !$to_scopes{$_} }
      ref( $to_tbl->{primary_key} ) eq 'ARRAY'
      ? @{ $to_tbl->{primary_key} }
      : $to_tbl->{primary_key};
    return unless "@there" eq "@primary";
    my $keys  = [ map { [ $_, $key->{$_} ] } sort keys %$key ];
    my $named = sub {
        join ' ', map { $_->[0] } @{ $_[0]{keys} };
    };
    my $found = $writes->{constraints}{composite_keys} //= [];
    my $new   = {
        keys       => $keys,
        tables     => 1,
        references => {
            relation     => $to_tbl->{source_table},
            schema       => $schema,
            tenant_field => $to_tbl->{scopes}{tenant} // JSON::PP::false,
            (
                %to_scopes
                ? ( scopes =>
                      Selecto::Domain::V3::Decode->copy( $to_tbl->{scopes} ) )
                : ()
            ),
            ( keys(%$scopes) ? ( on_scopes => $scopes ) : () ),
        },
    };
    for my $other ( grep { $named->($_) eq $named->($new) } @$found ) {
        if (
            Selecto::Domain::V3::Check::_same_table(
                $other->{references}{relation},
                $to_tbl->{source_table}
            )
          )
        {
            return unless keys %$scopes;
            next;
        }
        $_->{tables} = 2 for $other, $new;
    }
    push @$found, $new;
    return;
}

# Compile v3 writes + column permissions + owned associations into runtime writes.
sub _compile_writes {
    my ( $v3_writes, $tbl, $tables, $all_tenants, $seen_tables, $d ) = @_;
    $v3_writes //= {};
    my %w = (
        operations  => {},
        fields      => {},
        constraints => { foreign_keys => {} },
    );

    # Operations
    for my $op (qw(insert update delete upsert)) {
        next unless ref( $v3_writes->{$op} ) eq 'HASH';
        my $spec  = $v3_writes->{$op};
        my %ospec = ( enabled => JSON::PP::true );
        $ospec{require_filter} = JSON::PP::true
          if $op eq 'update' || $op eq 'delete';
        $ospec{bulk} = $spec->{bulk} if exists $spec->{bulk};
        if ( exists $spec->{returning} ) {
            $ospec{returning} =
              Selecto::Domain::V3::Decode->copy( $spec->{returning} );
        }
        elsif ( !keys(%$seen_tables) ) {
            $ospec{returning} = 'none';
        }
        if ( exists $spec->{conflict_targets} ) {
            my $cts =
              Selecto::Domain::V3::Decode->copy( $spec->{conflict_targets} );
            my @active_scope_cols = sort map { $tbl->{scopes}{$_} }
              grep { !( $all_tenants && $_ eq 'tenant' ) }
              keys %{ $tbl->{scopes} // {} };
            if ( ref($cts) eq 'ARRAY' && @active_scope_cols ) {
                my @norm_cts;
                my %seen_ct;
                for my $ct (@$cts) {
                    if ( ref($ct) eq 'ARRAY' ) {
                        my %has = map { ( $_ => 1 ) } @$ct;
                        my @missing =
                          grep { !$has{$_} } @active_scope_cols;
                        my @full = ( @missing, @$ct );
                        my $k    = join( "\0", @full );
                        push @norm_cts, \@full unless $seen_ct{$k}++;
                        if (@missing) {
                            my $rk = join( "\0", @$ct );
                            push @norm_cts, $ct unless $seen_ct{$rk}++;
                        }
                    }
                }
                $ospec{conflict_targets} = \@norm_cts;
            }
            else {
                $ospec{conflict_targets} = $cts;
            }
        }
        if ( exists $spec->{expected_cardinality} ) {
            $ospec{expected_cardinality} = Selecto::Domain::V3::Decode->copy(
                $spec->{expected_cardinality} );
        }
        $w{operations}{$op} = \%ospec;
    }

    # Scope (derived from rows!)
    if ( !$all_tenants && defined( $tbl->{scopes}{tenant} ) ) {
        $w{scope}{tenant} = {
            required     => JSON::PP::true,
            field        => $tbl->{scopes}{tenant},
            satisfied_by => ['trusted_context'],
        };
    }
    for my $sname ( sort keys %{ $tbl->{scopes} // {} } ) {
        next if $sname eq 'tenant';
        $w{scope}{$sname} = {
            required     => JSON::PP::true,
            field        => $tbl->{scopes}{$sname},
            satisfied_by => ['trusted_context'],
        };
    }
    if ( $tbl->{shared} && !keys %{ $w{scope} // {} } ) {
        $w{scope}{shared} = JSON::PP::true;
    }
    if (   ref( $v3_writes->{update} ) eq 'HASH'
        && ref( $v3_writes->{update}{may_leave} ) eq 'ARRAY' )
    {
        $w{scope}{may_leave} =
          Selecto::Domain::V3::Decode->copy( $v3_writes->{update}{may_leave} );
    }

    # Table-level row_revision & unique_keys
    $w{row_revision} = Selecto::Domain::V3::Decode->copy( $tbl->{row_revision} )
      if defined $tbl->{row_revision};
    $w{unique_keys} = Selecto::Domain::V3::Decode->copy( $tbl->{unique_keys} )
      if defined $tbl->{unique_keys};

# Columns -> write fields, host_bound_fields, transitions, refers_to foreign keys
    my %host_bound;
    my %transitions;
    my %fill_fields;
    for my $cname ( sort keys %{ $tbl->{columns} } ) {
        my $col = $tbl->{columns}{$cname};
        my %f;
        if ( ref( $col->{write} ) eq 'ARRAY' ) {
            my %wm = map { $_ => 1 } @{ $col->{write} };
            $f{insertable} = JSON::PP::true if $wm{insert};
            $f{updatable}  = JSON::PP::true if $wm{update} || $wm{fill};
            $f{write_once} = JSON::PP::true if $wm{fill};
            $f{immutable}  = JSON::PP::true
              if $wm{insert} && !$wm{update} && !$wm{fill};
            if ( $wm{fill} ) {
                $fill_fields{$cname} = {
                    write_only => (
                        Selecto::Domain::V3::Decode::is_bool(
                            $col->{write_only}
                          )
                          && ${ $col->{write_only} }
                      )
                    ? JSON::PP::true
                    : JSON::PP::false,
                };
            }
        }
        if ( Selecto::Domain::V3::Decode::is_bool( $col->{required} )
            && ${ $col->{required} } )
        {
            $f{required} = JSON::PP::true;
        }
        if ( exists $col->{default} ) {
            $f{default} = Selecto::Domain::V3::Decode->copy( $col->{default} );
        }
        my $is_context_fk =
             exists( $col->{refers_to} )
          && ref( $col->{value_from} ) eq 'HASH'
          && exists( $col->{value_from}{context} );
        if ( ref( $col->{value_from} ) eq 'HASH' && !$is_context_fk ) {
            my $vf   = $col->{value_from};
            my $on   = ref( $vf->{on} ) eq 'ARRAY' ? $vf->{on} : ['insert'];
            my %on_m = map { $_ => 1 } @$on;
            my $mode =
              exists( $vf->{clock} )
              ? ( $on_m{update} ? 'modified_at' : 'created_at' )
              : ( $on_m{update} ? 'modified_by' : 'created_by' );
            $host_bound{$cname} = {
                mode => $mode,
                (
                    exists( $vf->{clock} )
                    ? ()
                    : ( source => [ 'context', $vf->{context} ] )
                ),
            };
            $f{server_managed} = JSON::PP::true;
        }
        elsif ($is_context_fk) {
            my $on =
              ref( $col->{value_from}{on} ) eq 'ARRAY'
              ? $col->{value_from}{on}
              : ['insert'];
            my %on_m = map { $_ => 1 } @$on;
            $f{insertable} = JSON::PP::true if $on_m{insert};
            $f{updatable}  = JSON::PP::true if $on_m{update};
        }
        if ( ref( $col->{rules} ) eq 'ARRAY' && @{ $col->{rules} } ) {
            $f{rules} = Selecto::Domain::V3::Decode->copy( $col->{rules} );
        }
        if ( ref( $col->{normalize} ) eq 'ARRAY' && @{ $col->{normalize} } ) {
            $f{normalize} =
              Selecto::Domain::V3::Decode->copy( $col->{normalize} );
        }
        if ( ref( $col->{transitions} ) eq 'HASH' ) {
            $transitions{$cname} =
              Selecto::Domain::V3::Decode->copy( $col->{transitions} );
        }
        if ( exists $col->{refers_to} ) {
            my ( $target_id, $limited ) =
              Selecto::Domain::V3::Check::_referred( $col->{refers_to} );
            my $target_tbl = $tables->{$target_id};
            if ($target_tbl) {
                my $pk = ref( $target_tbl->{primary_key} ) eq 'ARRAY'
                  ? [
                    grep {
                        my $c = $_;
                        !grep { $_ eq $c }
                          values %{ $target_tbl->{scopes} // {} }
                    } @{ $target_tbl->{primary_key} }
                  ]->[0]
                  : $target_tbl->{primary_key};
                my %fk = (
                    source => $is_context_fk
                    ? [ 'context', $col->{value_from}{context} ]
                    : 'input',
                    references => {
                        relation => $target_tbl->{source_table},
                        schema   => $target_id,
                        field    => $pk,
                        (
                            defined( $target_tbl->{scopes}{tenant} )
                            ? ( tenant_field => $target_tbl->{scopes}{tenant} )
                            : ( tenant_field => JSON::PP::false )
                        ),
                        (
                            keys %{ $target_tbl->{scopes} // {} }
                            ? (
                                scopes => Selecto::Domain::V3::Decode->copy(
                                    $target_tbl->{scopes}
                                )
                              )
                            : ()
                        ),
                    },
                    (
                        $limited && ref( $limited->{where} ) eq 'ARRAY'
                        ? (
                            v3_where => Selecto::Domain::V3::Decode->copy(
                                $limited->{where}
                            )
                          )
                        : ()
                    ),
                );
                $w{constraints}{foreign_keys}{$cname} = \%fk;
            }
        }
        $w{fields}{$cname} = \%f if keys %f;
    }

# Primary-key associations (including keyPart with target scopes in `on`) also guard writes.
# Skip polymorphic columns that have multiple PK associations (selected via `this`), and owned associations.
    my %pk_assoc_count;
    for my $aname ( sort keys %{ $tbl->{associations} } ) {
        my $a = $tbl->{associations}{$aname};
        next if ref( $a->{on} ) ne 'HASH';
        next
          if Selecto::Domain::V3::Decode::is_bool( $a->{owned} )
          && ${ $a->{owned} };
        my $to_tbl    = $tables->{ $a->{to_schema} } or next;
        my %to_scopes = map { $_ => 1 } values %{ $to_tbl->{scopes} // {} };
        my @kp_cols =
          grep { !$to_scopes{ $a->{on}{$_} } } sort keys %{ $a->{on} };
        next unless @kp_cols == 1;
        $pk_assoc_count{ $kp_cols[0] }++;
    }
    for my $aname ( sort keys %{ $tbl->{associations} } ) {
        my $a = $tbl->{associations}{$aname};
        next if ref( $a->{on} ) ne 'HASH';
        next unless ( $a->{cardinality} // '' ) eq 'one';
        next
          if Selecto::Domain::V3::Decode::is_bool( $a->{owned} )
          && ${ $a->{owned} };
        my $to_tbl = $tables->{ $a->{to_schema} } or next;
        next if $to_tbl->{is_derived};
        my %to_scopes = map { $_ => 1 } values %{ $to_tbl->{scopes} // {} };
        my ( %kp, %sp );

        for my $hc ( sort keys %{ $a->{on} } ) {
            my $tc = $a->{on}{$hc};
            if   ( $to_scopes{$tc} ) { $sp{$hc} = $tc }
            else                     { $kp{$hc} = $tc }
        }
        my @on_cols = sort keys %kp;
        if ( @on_cols > 1 ) {
            _add_composite_key( \%w, $to_tbl, $a->{to_schema}, \%kp, \%sp );
            next;
        }
        next unless @on_cols == 1;
        my $col_name = $on_cols[0];
        next if ( $pk_assoc_count{$col_name} // 0 ) > 1;
        next if exists $w{constraints}{foreign_keys}{$col_name};
        my $target_col   = $kp{$col_name};
        my @pk_no_scopes = grep {
            my $c = $_;
            !grep { $_ eq $c } values %{ $to_tbl->{scopes} // {} }
        } (
            ref( $to_tbl->{primary_key} ) eq 'ARRAY'
            ? @{ $to_tbl->{primary_key} }
            : ( $to_tbl->{primary_key} )
        );
        next unless @pk_no_scopes == 1 && $pk_no_scopes[0] eq $target_col;
        $w{constraints}{foreign_keys}{$col_name} = {
            source     => 'input',
            references => {
                relation => $to_tbl->{source_table},
                schema   => $a->{to_schema},
                field    => $target_col,
                (
                    defined( $to_tbl->{scopes}{tenant} )
                    ? ( tenant_field => $to_tbl->{scopes}{tenant} )
                    : ( tenant_field => JSON::PP::false )
                ),
                (
                    keys %{ $to_tbl->{scopes} // {} }
                    ? (
                        scopes => Selecto::Domain::V3::Decode->copy(
                            $to_tbl->{scopes}
                        )
                      )
                    : ()
                ),
                ( keys %sp ? ( on_scopes => \%sp ) : () ),
            },
        };
    }

    if ($d) {
        my %by_id = map { $tables->{$_}{id} => $tables->{$_} } keys %$tables;
        my $register_fk = sub {
            my ( $on, $target_id, $target_tbl, $check_col ) = @_;
            return
                 unless ref($on) eq 'HASH'
              && $target_tbl
              && !$target_tbl->{is_derived};
            my $kp = $d->_key_part( $on, $target_id ) or return;
            my %sp;
            for my $hc ( sort keys %$on ) {
                $sp{$hc} = $on->{$hc} unless exists $kp->{$hc};
            }
            my @on_cols = sort keys %$kp;
            if ( @on_cols > 1 ) {
                return
                  if $check_col && grep { !exists( $tbl->{columns}{$_} ) }
                  @on_cols;
                return _add_composite_key( \%w, $target_tbl,
                    $target_tbl->{schema_name},
                    $kp, \%sp );
            }
            return unless @on_cols == 1;
            my $col_name = $on_cols[0];
            return if $check_col && !exists( $tbl->{columns}{$col_name} );
            return if exists $w{constraints}{foreign_keys}{$col_name};
            my $target_col = $kp->{$col_name};
            $w{constraints}{foreign_keys}{$col_name} = {
                source     => 'input',
                references => {
                    relation => $target_tbl->{source_table},
                    schema   => $target_tbl->{schema_name},
                    field    => $target_col,
                    (
                        defined( $target_tbl->{scopes}{tenant} )
                        ? ( tenant_field => $target_tbl->{scopes}{tenant} )
                        : ( tenant_field => JSON::PP::false )
                    ),
                    (
                        keys %{ $target_tbl->{scopes} // {} }
                        ? (
                            scopes => Selecto::Domain::V3::Decode->copy(
                                $target_tbl->{scopes}
                            )
                          )
                        : ()
                    ),
                    ( keys %sp ? ( on_scopes => \%sp ) : () ),
                },
            };
        };

        # Intermediate-row (`through.from`) guards on this table (between).
        for my $g ( @{ $d->_guards( $tbl->{id} ) } ) {
            my $a          = $g->{association};
            my $between_on = $d->_between( $tbl->{id}, $a ) or next;
            my $th_id      = Selecto::Domain::V3::Check::_text(
                ref( $a->{through} ) eq 'HASH'
                ? $a->{through}{schema}
                : undef
            );
            my $th_tbl = $by_id{$th_id} or next;
            $register_fk->( $between_on, $th_id, $th_tbl, 0 );
        }

# Join-table guards: any `through` association whose join table is this table guards BOTH ends:
#   - far end:  through.to -> assoc.to
#   - near end: inverted through.from -> holder table
        for my $holder_id ( @{ $d->_ids() } ) {
            for my $g ( @{ $d->_guards($holder_id) } ) {
                my $a  = $g->{association};
                my $th = ref( $a->{through} ) eq 'HASH' ? $a->{through} : next;
                my $th_id  = Selecto::Domain::V3::Check::_text( $th->{schema} );
                my $th_tbl = $by_id{$th_id} or next;
                next if $th_tbl->{is_derived};
                my $exact = $tbl->{id} eq $th_id ? 1 : 0;
                next
                  unless $exact
                  || (
                       defined( $tbl->{source_table} )
                    && defined( $th_tbl->{source_table} )
                    && Selecto::Domain::V3::Check::_same_table(
                        $tbl->{source_table}, $th_tbl->{source_table}
                    )
                  );
                my $check_col = $exact ? 0 : 1;

                my $to_id  = Selecto::Domain::V3::Check::_text( $a->{to} );
                my $to_tbl = $by_id{$to_id};
                $register_fk->( $th->{to}, $to_id, $to_tbl, $check_col )
                  if $to_tbl;

                my $holder_tbl = $by_id{$holder_id};
                if (   $holder_tbl
                    && !$holder_tbl->{is_derived}
                    && ref( $th->{from} ) eq 'HASH' )
                {
                    next
                      if !$exact
                      && defined( $tbl->{source_table} )
                      && defined( $holder_tbl->{source_table} )
                      && Selecto::Domain::V3::Check::_same_table(
                        $tbl->{source_table}, $holder_tbl->{source_table} );
                    my %near;
                    for my $col ( sort keys %{ $th->{from} } ) {
                        my $there = Selecto::Domain::V3::Check::_text(
                            $th->{from}{$col} );
                        $near{$there} = $col if $there ne '';
                    }
                    $register_fk->(
                        \%near, $holder_id, $holder_tbl, $check_col
                    );
                }
            }
        }
    }

    $w{fill_fields}       = \%fill_fields if keys %fill_fields;
    $w{host_bound_fields} = \%host_bound  if keys %host_bound;
    $w{transitions}       = \%transitions if keys %transitions;
    delete $w{constraints}
      unless keys( %{ $w{constraints}{foreign_keys} } )
      || $w{constraints}{composite_keys};

# Owned associations with `write` -> nested child relationships (no nested domains needed!)
    my %relationships;
    my %owned_delete_guards;
    for my $aname ( sort keys %{ $tbl->{associations} } ) {
        my $a = $tbl->{associations}{$aname};
        next
          unless Selecto::Domain::V3::Decode::is_bool( $a->{owned} )
          && ${ $a->{owned} };
        my $to_sn  = $a->{to_schema};
        my $to_tbl = $tables->{$to_sn} or next;
        my $ops    = ref( $a->{write} ) eq 'ARRAY' ? $a->{write} : [];
        my %op_set = map { $_ => 1 } @$ops;

        # For who reads the contract: the engine follows the tables themselves.
        $owned_delete_guards{$aname} = {
            schema       => $to_sn,
            source_table => $to_tbl->{source_table},
            on           => Selecto::Domain::V3::Decode->copy( $a->{on} ),
            can_delete   => $op_set{delete} ? 1 : 0,
            v3_where     => ref( $a->{where} ) eq 'ARRAY'
            ? Selecto::Domain::V3::Decode->copy( $a->{where} )
            : undef,
            scopes =>
              Selecto::Domain::V3::Decode->copy( $to_tbl->{scopes} // {} ),
        };

        next unless @$ops;
        next if $seen_tables->{$to_sn};

        my @allowed_ops       = @$ops;
        my $child_writes_spec = { map { $_ => {} } @$ops };
        if (   defined( $a->{left_out} )
            && $a->{left_out} eq 'delete'
            && exists $child_writes_spec->{delete} )
        {
            $child_writes_spec->{delete}{bulk} = JSON::PP::true;
        }
        if ( $op_set{insert} && $op_set{update} ) {
            push @allowed_ops, 'upsert' unless $op_set{upsert};
            my @pk_cols =
              ref( $to_tbl->{primary_key} ) eq 'ARRAY'
              ? @{ $to_tbl->{primary_key} }
              : ( $to_tbl->{primary_key} );
            my $to_tf   = $to_tbl->{scopes}{tenant};
            my @targets = ( \@pk_cols );
            if ( defined($to_tf) && !grep { $_ eq $to_tf } @pk_cols ) {
                push @targets, [ $to_tf, @pk_cols ];
            }
            if ( ref( $to_tbl->{unique_keys} ) eq 'HASH' ) {
                for my $uk ( sort keys %{ $to_tbl->{unique_keys} } ) {
                    my $cols = $to_tbl->{unique_keys}{$uk};
                    next unless ref($cols) eq 'ARRAY' && @$cols;
                    push @targets, [@$cols];
                    if ( defined($to_tf) && !grep { $_ eq $to_tf } @$cols ) {
                        push @targets, [ $to_tf, @$cols ];
                    }
                }
            }
            $child_writes_spec->{upsert} = { conflict_targets => \@targets };
        }
        my $child_writes =
          _compile_writes( $child_writes_spec, $to_tbl, $tables, $all_tenants,
            { %$seen_tables, $to_sn => 1 }, $d );

# Ensure owner key columns are marked insertable internally so parent key propagation works
        for my $ck ( values %{ $a->{on} // {} } ) {
            $child_writes->{fields}{$ck}{insertable} = JSON::PP::true;
        }
        my %needed_schemas;
        for my $col ( values %{ $to_tbl->{columns} // {} } ) {
            next unless ref($col) eq 'HASH' && exists $col->{refers_to};
            my ($tid) =
              Selecto::Domain::V3::Check::_referred( $col->{refers_to} );
            $needed_schemas{$tid} = 1 if defined $tid;
        }
        for my $ca ( values %{ $to_tbl->{associations} // {} } ) {
            $needed_schemas{ $ca->{to_schema} } = 1 if defined $ca->{to_schema};
            $needed_schemas{ $ca->{through}{schema_name} } = 1
              if ref( $ca->{through} ) eq 'HASH'
              && defined $ca->{through}{schema_name};
        }
        for my $fk (
            values %{ ( $child_writes->{constraints} // {} )->{foreign_keys}
                  // {} } )
        {
            my $ref_schema =
              ref($fk) eq 'HASH' && ref( $fk->{references} ) eq 'HASH'
              ? $fk->{references}{schema}
              : undef;
            $needed_schemas{$ref_schema} = 1 if defined $ref_schema;
        }
        my %child_schemas;
        for my $sn ( sort keys %needed_schemas ) {
            next if $sn eq $to_sn || !$tables->{$sn};
            if ( $sn eq 'source' ) {
                my $rel = _runtime_relation( $tables->{source}, $tables,
                    '__v3_source' );
                $rel->{associations} = {};
                $child_schemas{__v3_source} = $rel;
                next;
            }
            $child_schemas{$sn} =
              _runtime_relation( $tables->{$sn}, $tables, $sn );
        }
        my %child_domain = (
            _v3_internal_child => 1,
            schema_version     => 3,
            name               => $to_sn,
            source             => _runtime_relation( $to_tbl, $tables, $to_sn ),
            schemas            => \%child_schemas,
            joins              => {},
            writes             => $child_writes,
            (
                defined( $to_tbl->{rules} )
                ? ( rules =>
                      Selecto::Domain::V3::Decode->copy( $to_tbl->{rules} ) )
                : ()
            ),
        );

        my $omission =
          defined( $a->{left_out} )
          ? (
              $a->{left_out} eq 'delete' ? 'delete_missing'
            : $a->{left_out} eq 'refuse' ? 'reject_missing'
            :                              'retain_missing'
          )
          : 'retain_missing';

        my @modes;
        if ( $a->{cardinality} eq 'one' ) {
            push @modes, 'replace_one';
        }
        else {
            push @modes, 'append_only' if $op_set{insert};
            push @modes, 'full_set'
              if defined( $a->{left_out} ) || $op_set{insert};
            push @modes, 'delta';
        }

        my @on_keys = sort keys %{ $a->{on} // {} };
        my %rel     = (
            ownership   => 'owned',
            cardinality => $a->{cardinality},
            writable    => JSON::PP::true,
            write       => {
                modes    => \@modes,
                omission => $omission,
                (
                    defined( $a->{min_items} )
                    ? ( min_items => $a->{min_items} )
                    : ()
                ),
                (
                    defined( $a->{max_items} )
                    ? ( max_items => $a->{max_items} )
                    : ()
                ),
                (
                    defined( $a->{max_changes} )
                    ? ( max_mutations => $a->{max_changes} )
                    : ()
                ),
                (
                    defined( $a->{unique_by} )
                    ? ( unique_by =>
                          Selecto::Domain::V3::Decode->copy( $a->{unique_by} ) )
                    : ()
                ),
            },
            parent_key => @on_keys == 1 ? $on_keys[0] : \@on_keys,
            child_key  => @on_keys == 1 ? $a->{on}{ $on_keys[0] }
            : [ map { $a->{on}{$_} } @on_keys ],
            allowed_ops     => \@allowed_ops,
            identity_fields => ref( $a->{identity} ) eq 'ARRAY'
            ? Selecto::Domain::V3::Decode->copy( $a->{identity} )
            : (
                ref( $to_tbl->{primary_key} ) eq 'ARRAY'
                ? Selecto::Domain::V3::Decode->copy( $to_tbl->{primary_key} )
                : [ $to_tbl->{primary_key} ]
            ),
            domain => \%child_domain,
        );
        if ( defined $a->{left_out} ) {
            $rel{left_out} = $a->{left_out};
            $rel{delete_missing} =
              $a->{left_out} eq 'delete' ? JSON::PP::true : JSON::PP::false;
            $rel{strategy} = 'sync' if $a->{left_out} eq 'delete';
            $rel{omission} =
                $a->{left_out} eq 'delete' ? 'delete_missing'
              : $a->{left_out} eq 'refuse' ? 'reject_missing'
              :                              'retain_missing';
        }
        $rel{min_items}   = $a->{min_items}   if defined $a->{min_items};
        $rel{max_items}   = $a->{max_items}   if defined $a->{max_items};
        $rel{max_changes} = $a->{max_changes} if defined $a->{max_changes};
        $rel{unique_by}   = Selecto::Domain::V3::Decode->copy( $a->{unique_by} )
          if defined $a->{unique_by};
        $rel{v3_where} = Selecto::Domain::V3::Decode->copy( $a->{where} )
          if ref( $a->{where} ) eq 'ARRAY' && @{ $a->{where} };
        $relationships{$aname} = \%rel;
    }
    $w{relationships}       = \%relationships if keys %relationships;
    $w{owned_delete_guards} = \%owned_delete_guards
      if keys %owned_delete_guards;

    return \%w;
}

sub _ast_uses_this {
    my ($node) = @_;
    return 0 unless ref($node) eq 'ARRAY' && @$node;
    return 1 if !ref( $node->[0] ) && $node->[0] eq 'this';
    return scalar grep { _ast_uses_this($_) } @$node;
}

# Compile v3 actions into runtime action definitions (keeping full v3 semantics
# including action-opens-write, per-action may_leave, cases, groups, targets).
sub _compile_actions {
    my ( $v3_actions, $root, $tables ) = @_;
    my %out;
    for my $id ( sort keys %$v3_actions ) {
        my $a = Selecto::Domain::V3::Decode->copy( $v3_actions->{$id} );
        $a->{v3} = 1;
        $out{$id} = $a;
    }
    return \%out;
}

1;
