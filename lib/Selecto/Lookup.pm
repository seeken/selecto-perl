package Selecto::Lookup;

use 5.034;
use strict;
use warnings;
use File::Basename                qw(dirname);
use JSON::PP                      ();
use Scalar::Util                  qw(blessed);
use Selecto::Domain::V3::Check    ();
use Selecto::Domain::V3::Decode   ();
use Selecto::Domain::V3::JSONSchema ();
use Selecto::Domain::V3::Values   ();
use Selecto::Error                ();
use Selecto::Expression           ();

# Implements Selecto Remote Lookup Profile v1 (`remote_lookup.v1`) for Domain v3.
# Executes against any Selecto::SQL adapter (PostgreSQL, SQLite, MySQL, DuckDB)
# and enforces the exact refusal order, authorization, warrant narrowing,
# polymorphic `this` selection, `cases` selection, and scalar codecs of the spec.

# Uses the shared Selecto::Domain::V3::JSONSchema->default_registry.

sub _refuse {
    my ( $status, $code, $message, $details ) = @_;
    Selecto::Error->throw(
        $code,
        $message // $code,
        {
            http_status => $status,
            status      => $status,
            code        => $code,
            %{ $details // {} },
        }
    );
}

sub _forbidden { _refuse( 403, 'operation_forbidden', 'lookup is forbidden' ); }

sub _is_true {
    my ($v) = @_;
    return 0 unless defined $v;
    return $$v ? 1 : 0 if Selecto::Domain::V3::Decode::is_bool($v);
    return !ref($v) && $v ? 1 : 0;
}

sub _str { defined( $_[0] ) && !ref( $_[0] ) ? "$_[0]" : '' }

sub _may {
    my ( $caller, $cap ) = @_;
    return 1 unless defined($cap) && !ref($cap) && length($cap);
    my $caps = ref( $caller->{capabilities} ) eq 'ARRAY' ? $caller->{capabilities} : [];
    return ( grep { defined($_) && !ref($_) && "$_" eq "$cap" } @$caps ) ? 1 : 0;
}

sub _scope_val {
    my ( $caller, $name ) = @_;
    return $caller->{tenant} if $name eq 'tenant';
    my $scopes = ref( $caller->{scopes} ) eq 'HASH' ? $caller->{scopes} : {};
    return $scopes->{$name};
}

sub _same_table {
    my ( $a, $b ) = @_;
    return 0 unless defined($a) && defined($b);
    return lc($a) eq lc($b) ? 1 : 0;
}

# Execute a remote_lookup.v1 request against a Selecto::Engine (real DB SQL)
#
#   my $data = Selecto::Lookup->execute($engine, $request,
#       tenant       => $tenant_id,     # defaults to $engine->scope->{tenant}
#       scopes       => $scopes_hash,   # defaults to $engine->scope
#       capabilities => \@caps,
#       read_only    => 0|1,
#       max_rows     => $n,
#       fields       => \@allowed_field_paths,  # optional warrant narrowing
#       filters      => \@extra_filter_asts,    # optional warrant filters
#   );
sub execute {
    my ( $class, $engine, $ask, %caller_opts ) = @_;
    Selecto::Error->throw( 'invalid_domain', 'Lookup->execute requires a Selecto::Engine' )
      unless blessed($engine) && $engine->isa('Selecto::Engine');

    my $domain  = $engine->domain;
    my $adapter = $engine->adapter;
    my $v3      = $domain->as_document;
    my $d       = Selecto::Domain::V3::Check->_new_state($v3);
    $d->_read();

    # 1. Protocol version & request schema validation
    _refuse( 400, 'malformed_request', 'lookup request must be a JSON object' )
      unless ref($ask) eq 'HASH';

    if ( exists $ask->{format_version} ) {
        my $fv = $ask->{format_version};
        if ( !Selecto::Domain::V3::Decode::is_number($fv)
            || !Selecto::Domain::V3::JSONSchema::_has_type( 'integer', $fv )
            || $fv != 1 )
        {
            _refuse( 400, 'unsupported_protocol_version', 'unsupported lookup protocol version' );
        }
    }

    my $reg = Selecto::Domain::V3::JSONSchema->default_registry;
    if ( my $err = $reg->validate( 'remote-lookup-request.v1.schema.json', $ask ) ) {
        _refuse( 400, 'malformed_request', $err->{message} // 'lookup request failed schema validation', { pointer => $err->{pointer} } );
    }

    # 2. Fingerprint check (accepts both raw 64-hex and sha256:<hex>)
    if ( ref( $ask->{domain} ) eq 'HASH' && defined $ask->{domain}{fingerprint} ) {
        my $want = "$ask->{domain}{fingerprint}";
        my $got  = $domain->fingerprint;
        my $want_bare = $want =~ s/\Asha256://r;
        my $got_bare  = $got  =~ s/\Asha256://r;
        _refuse( 409, 'stale_domain_fingerprint', 'domain fingerprint mismatch' )
          if $want_bare ne $got_bare;
    }

    # Build caller record from engine scope + caller_opts
    my $eng_scope = $engine->scope // {};
    my $caller = {
        tenant       => exists( $caller_opts{tenant} ) ? $caller_opts{tenant} : $eng_scope->{tenant},
        scopes       => exists( $caller_opts{scopes} ) ? $caller_opts{scopes} : $eng_scope,
        capabilities => $caller_opts{capabilities} // [],
        read_only    => $caller_opts{read_only}    ? JSON::PP::true : JSON::PP::false,
        ( exists( $caller_opts{max_rows} ) ? ( max_rows => $caller_opts{max_rows} ) : () ),
        ( exists( $caller_opts{fields} )   ? ( fields   => $caller_opts{fields} )   : () ),
        ( exists( $caller_opts{filters} )  ? ( filters  => $caller_opts{filters} )  : () ),
    };

    # 3. Tenant check (if source is tenanted and not all_tenants)
    if ( !$domain->all_tenants && defined( $domain->tenant_field ) && !defined( $caller->{tenant} ) ) {
        _refuse( 403, 'missing_tenant_scope', 'tenant scope is required' );
    }

    # 4. Resolve `for` place
    my $place = _resolve_place( $d, $v3, $ask, $caller );

    # 5. Resolve target table, guarding paths, and all filter limits
    my ( $target_id, $by_paths, $limits ) = _resolve_target( $d, $v3, $ask, $caller, $place );

    my $tbl    = $d->{tables}{$target_id};
    my $lookup = ref( $tbl->{lookup} ) eq 'HASH' ? $tbl->{lookup} : undef;
    _forbidden() unless $lookup && _may( $caller, $lookup->{capability} );

    my $key_col   = $d->_row_key_only($target_id);
    my $label_col = _str( $tbl->{label_field} );
    my $hidden_paths = ref( $v3->{hidden_paths} ) eq 'ARRAY' ? $v3->{hidden_paths} : [];

    my $allowed_col = sub {
        my ($col) = @_;
        for my $p (@$by_paths) {
            my $full = $p . $col;
            return 0 if grep { defined($_) && !ref($_) && "$_" eq $full } @$hidden_paths;
        }
        my $cmeta = ref( $tbl->{columns} ) eq 'HASH' && ref( $tbl->{columns}{$col} ) eq 'HASH'
          ? $tbl->{columns}{$col}
          : {};
        return 0 unless _may( $caller, $cmeta->{capability} );
        if ( exists $caller->{fields} ) {
            my $nf = ref( $caller->{fields} ) eq 'ARRAY' ? $caller->{fields} : [];
            for my $p (@$by_paths) {
                return 0 if $p eq '';
                my $full = $p . $col;
                return 0 unless grep { defined($_) && !ref($_) && "$_" eq $full } @$nf;
            }
        }
        return 1;
    };

    _forbidden() unless $allowed_col->($key_col) && $allowed_col->($label_col);

    my @search_cols = ref( $lookup->{search} ) eq 'ARRAY' ? @{ $lookup->{search} } : ($label_col);
    my @show_cols   = ref( $lookup->{show} )   eq 'ARRAY' ? @{ $lookup->{show} }   : ();
    @search_cols = grep { $allowed_col->($_) } @search_cols;
    @show_cols   = grep { $allowed_col->($_) } @show_cols;

    my $search_text = defined( $ask->{search} ) ? "$ask->{search}" : '';
    my @words = grep { length } split /\s+/, lc($search_text);
    _forbidden() if @words && !@search_cols;

    # 6. Check all scopes on the searched table
    my $tgt_scopes = $d->_scopes($target_id);
    for my $sc ( sort keys %$tgt_scopes ) {
        if ( !defined _scope_val( $caller, $sc ) ) {
            _refuse( 403, 'missing_tenant_scope', "scope $sc is required" );
        }
    }

    # 7. Validate `keys` types if present
    my $key_type = lc( $d->_column_type( $target_id, $key_col ) // 'string' );
    my @req_keys;
    if ( ref( $ask->{keys} ) eq 'ARRAY' && @{ $ask->{keys} } ) {
        my %seen_k;
        for my $k ( @{ $ask->{keys} } ) {
            _validate_key_type( $k, $key_type );
            next if $seen_k{"$k"}++;
            push @req_keys, $k;
        }
    }

    # 8. Build & execute SQL query against the adapter
    my $dbh = $adapter->dbh;
    Selecto::Error->throw( 'unsupported_feature', 'lookup requires a database-backed adapter' )
      unless $dbh;

    my $alias    = '__lkp';
    my $tbl_sql  = $adapter->_relation_sql( undef, $tbl->{source_table} );
    my @sel_cols = ($key_col, $label_col);
    my %in_sel   = map { $_ => 1 } @sel_cols;
    for my $sc (@show_cols) {
        next if $in_sel{$sc}++;
        push @sel_cols, $sc;
    }

    my @params;
    my @where;

    # Scope filters on searched table
    for my $sc ( sort keys %$tgt_scopes ) {
        my $scol = $tgt_scopes->{$sc};
        push @params, _scope_val( $caller, $sc );
        push @where, $adapter->_qualified( $alias, $scol ) . ' = ' . $adapter->placeholder( scalar @params );
    }

    # Reference `where`, domain `required_filters`, and caller warrant `filters`
    for my $lim (@$limits) {
        my $sql_cond = _compile_limit_filter( $adapter, $domain, $lim, $alias, $key_col, \@params );
        push @where, "($sql_cond)" if defined($sql_cond) && length($sql_cond);
    }

    # Word search: every word must match at least one search column (case-insensitive substring)
    for my $word (@words) {
        my @or_terms;
        for my $scol (@search_cols) {
            my $col_sql = $adapter->_qualified( $alias, $scol );
            ( my $esc = $word ) =~ s/([!%_])/'!' . $1/ge;
            push @params, '%' . $esc . '%';
            push @or_terms, $adapter->_like_sql( $col_sql, $adapter->placeholder( scalar @params ), 1 );
        }
        push @where, '(' . join( ' OR ', @or_terms ) . ')';
    }

    # Keys filter
    if (@req_keys) {
        my @markers;
        for my $k (@req_keys) {
            push @params, $k;
            push @markers, $adapter->placeholder( scalar @params );
        }
        push @where, $adapter->_in_list_sql( $adapter->_qualified( $alias, $key_col ), \@markers );
    }

    # Order by
    my $raw_order = ref( $lookup->{order_by} ) eq 'ARRAY' ? $lookup->{order_by} : [ [ $label_col, 'asc' ] ];
    my @order_sql;
    for my $entry ( @$raw_order, [ $key_col, 'asc' ] ) {
        my ( $col, $dir ) = @$entry;
        next unless $allowed_col->($col);
        my $dir_sql =
            $dir eq 'desc'             ? 'DESC'
          : $dir eq 'asc_nulls_first'  ? 'ASC NULLS FIRST'
          : $dir eq 'asc_nulls_last'   ? 'ASC NULLS LAST'
          : $dir eq 'desc_nulls_first' ? 'DESC NULLS FIRST'
          : $dir eq 'desc_nulls_last'  ? 'DESC NULLS LAST'
          :                              'ASC';
        push @order_sql, $adapter->_qualified( $alias, $col ) . " $dir_sql";
    }

    # Limit (+1 to detect has_more without lying!)
    my $most = @req_keys ? scalar(@req_keys) : 20;
    if ( defined $ask->{limit} ) {
        $most = 0 + $ask->{limit};
    }
    if ( defined( $caller->{max_rows} ) && ( 0 + $caller->{max_rows} ) < $most ) {
        $most = 0 + $caller->{max_rows};
    }
    my $fetch_limit = $most + 1;

    my $sql = 'SELECT '
      . join( ', ', map { $adapter->_qualified( $alias, $_ ) . ' AS ' . $adapter->_sql_name($_) } @sel_cols )
      . " FROM $tbl_sql AS " . $adapter->_sql_name($alias);
    $sql .= ' WHERE ' . join( ' AND ', @where ) if @where;
    $sql .= ' ORDER BY ' . join( ', ', @order_sql ) if @order_sql;
    $sql .= " LIMIT $fetch_limit";

    my $fetched = $dbh->selectall_arrayref( $sql, {}, @params );
    my $has_more = ( @$fetched > $most ) ? JSON::PP::true : JSON::PP::false;
    splice @$fetched, $most if @$fetched > $most;

    my %col_idx = map { $sel_cols[$_] => $_ } 0 .. $#sel_cols;
    my @out_rows;
    for my $r (@$fetched) {
        my $kval = _format_value( $r->[ $col_idx{$key_col} ],   $key_type );
        my $lval = _format_value( $r->[ $col_idx{$label_col} ], lc( $d->_column_type( $target_id, $label_col ) // 'string' ) );
        my %shown;
        for my $sc (@show_cols) {
            my $stype = lc( $d->_column_type( $target_id, $sc ) // 'string' );
            $shown{$sc} = _format_value( $r->[ $col_idx{$sc} ], $stype );
        }
        push @out_rows, {
            key   => $kval,
            label => $lval,
            show  => \%shown,
        };
    }

    my @out_cols = (
        _column_desc( 'key',   $tbl->{columns}{$key_col},   0 ),
        _column_desc( 'label', $tbl->{columns}{$label_col}, 0 ),
        map { _column_desc( "show.$_", $tbl->{columns}{$_}, 1 ) } @show_cols,
    );

    return {
        format         => 'selecto.lookup-result',
        format_version => 1,
        domain         => { fingerprint => 'sha256:' . $domain->fingerprint },
        columns        => \@out_cols,
        rows           => \@out_rows,
        has_more       => $has_more,
    };
}

sub _column_desc {
    my ( $id, $col, $nullable ) = @_;
    $col //= {};
    my $type = lc( $col->{type} // 'string' );
    my $enc  = ( $type eq 'integer' || $type eq 'boolean' || $type eq 'float' ) ? 'json' : 'string';
    my $out_type = $type eq 'bigint' ? 'integer' : $type;
    $enc = 'string' if $type eq 'bigint';
    return {
        id       => $id,
        label    => $col->{label} // $id,
        type     => $out_type,
        encoding => $enc,
        nullable => $nullable ? JSON::PP::true : JSON::PP::false,
    };
}

sub _format_value {
    my ( $val, $type ) = @_;
    return undef unless defined $val;
    if ( $type eq 'integer' || $type eq 'bigint' ) {
        return "$val" if "$val" =~ /\A-?[0-9]+\z/ && ( length($val) > 15 && abs($val) > 9007199254740991 );
        return 0 + $val if "$val" =~ /\A-?[0-9]+\z/;
    }
    if ( $type eq 'boolean' ) {
        return $val ? JSON::PP::true : JSON::PP::false;
    }
    return "$val";
}

sub _validate_key_type {
    my ( $val, $type ) = @_;
    if ( $type eq 'integer' || $type eq 'bigint' ) {
        if ( Selecto::Domain::V3::Decode::is_bool($val) || ref($val) || !defined($val) || "$val" !~ /\A-?(?:0|[1-9][0-9]*)\z/ ) {
            _refuse( 422, 'invalid_parameter', 'key has invalid integer type' );
        }
        return;
    }
    if ( $type eq 'uuid' ) {
        if ( ref($val) || !defined($val) || "$val" !~ /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/ ) {
            _refuse( 422, 'invalid_parameter', 'key has invalid uuid type' );
        }
        return;
    }
    if ( $type eq 'boolean' ) {
        _refuse( 422, 'invalid_parameter', 'key has invalid boolean type' )
          unless Selecto::Domain::V3::Decode::is_bool($val);
        return;
    }
    if ( !defined($val) || ref($val) || Selecto::Domain::V3::Decode::is_number($val) ) {
        _refuse( 422, 'invalid_parameter', 'key has invalid string type' );
    }
}

sub _resolve_place {
    my ( $d, $v3, $ask, $caller ) = @_;
    my $for = ref( $ask->{for} ) eq 'HASH' ? $ask->{for} : {};
    my $with = ref( $ask->{with} ) eq 'HASH' ? $ask->{with} : {};

    if ( defined $for->{column} && length $for->{column} ) {
        return _resolve_column_place( $d, $v3, $caller, 'source', '', $for->{column}, 1 );
    }

    my $act_name = _str( $for->{action} );
    my $actions  = ref( $v3->{actions} ) eq 'HASH' ? $v3->{actions} : {};
    my $action   = ref( $actions->{$act_name} ) eq 'HASH' ? $actions->{$act_name} : undef;
    _refuse( 422, 'invalid_field', 'unknown action' ) unless $action;

    my $check_runs = sub {
        _forbidden() if !_may( $caller, $action->{capability} ) || _is_true( $caller->{read_only} );
    };

    my $raw_in = defined( $for->{group_input} ) ? $for->{group_input} : ( $for->{input} // '' );
    my ( $name, $further ) = split /\./, $raw_in, 2;
    $further //= '';

    if ( defined $for->{group_input} ) {
        my $g_inputs = ref( $action->{groups} ) eq 'HASH' && ref( $action->{groups}{inputs} ) eq 'HASH'
          ? $action->{groups}{inputs}
          : {};
        my $inp = ref( $g_inputs->{$name} ) eq 'HASH' ? $g_inputs->{$name} : undef;
        if ( length($further) && $inp ) {
            $inp = ref( $inp->{item} ) eq 'HASH' && ref( $inp->{item}{$further} ) eq 'HASH'
              ? $inp->{item}{$further}
              : undef;
        }
        _refuse( 422, 'invalid_field', 'unknown group input' ) unless $inp;
        $check_runs->();
        return {
            table    => '',
            path     => '',
            columns  => [],
            input    => $inp,
            action   => $action,
            given    => {},
            sources  => {},
            selected => {},
        };
    }

    my %inputs = ref( $action->{inputs} ) eq 'HASH' ? %{ $action->{inputs} } : ();
    my $sets   = $action;
    my %selected;

    if ( ref( $action->{cases} ) eq 'ARRAY' && @{ $action->{cases} } ) {
        my $exists = exists $inputs{$name};
        for my $c ( @{ $action->{cases} } ) {
            $exists ||= ( ref($c) eq 'HASH' && ref( $c->{inputs} ) eq 'HASH' && exists $c->{inputs}{$name} );
        }
        _refuse( 422, 'invalid_field', 'unknown action input' ) unless $exists;
        $check_runs->();

        my $chosen;
        for my $c ( @{ $action->{cases} } ) {
            next unless ref($c) eq 'HASH';
            my $fits = 1;
            my $when = ref( $c->{when} ) eq 'HASH' ? $c->{when} : {};
            for my $in_k ( sort keys %$when ) {
                $selected{$in_k} = 1;
                my $wanted = $when->{$in_k};
                my ( $given, $has_given );
                if ( exists $with->{$in_k} ) {
                    ( $given, $has_given ) = ( $with->{$in_k}, 1 );
                }
                elsif ( ref( $inputs{$in_k} ) eq 'HASH' && exists $inputs{$in_k}{default} ) {
                    ( $given, $has_given ) = ( $inputs{$in_k}{default}, 1 );
                }
                if ( !$has_given ) {
                    _refuse( 422, 'invalid_parameter', "missing required with value $in_k", { needs => [$in_k] } );
                }
                if ( Selecto::Domain::V3::Decode::is_bool($wanted) || Selecto::Domain::V3::Decode::is_bool($given) ) {
                    $fits = 0 unless _is_true($given) == _is_true($wanted);
                }
                else {
                    $fits = 0 unless defined($given) && defined($wanted) && "$given" eq "$wanted";
                }
            }
            $chosen = $c if $fits;
        }
        if ( !$chosen || ( !exists( $inputs{$name} ) && !( ref( $chosen->{inputs} ) eq 'HASH' && exists $chosen->{inputs}{$name} ) ) ) {
            _refuse( 422, 'invalid_parameter', 'with values do not select a valid case for this input' );
        }
        if ( ref( $chosen->{inputs} ) eq 'HASH' ) {
            $inputs{$_} = $chosen->{inputs}{$_} for keys %{ $chosen->{inputs} };
        }
        $sets = $chosen;
    }

    my $inp = ref( $inputs{$name} ) eq 'HASH' ? $inputs{$name} : undef;
    _refuse( 422, 'invalid_field', 'unknown action input' ) unless $inp;
    $check_runs->();

    if ( length $further ) {
        if ( ref( $inp->{item} ) eq 'HASH' && ref( $inp->{item}{$further} ) eq 'HASH' ) {
            return {
                table    => '',
                path     => '',
                columns  => [],
                input    => $inp->{item}{$further},
                action   => $action,
                given    => {},
                sources  => {},
                selected => \%selected,
            };
        }
        if ( ref( $action->{collection_patches} ) eq 'HASH' ) {
            for my $pk ( sort keys %{ $action->{collection_patches} } ) {
                my $patch = $action->{collection_patches}{$pk};
                if ( ref($patch) eq 'HASH' && ( $patch->{from_input} // '' ) eq $name ) {
                    my $sub_place = _resolve_column_place( $d, $v3, $caller, 'source', '', "$patch->{target}.$further", 0 );
                    $sub_place->{action}   = $action;
                    $sub_place->{selected} = \%selected;
                    return $sub_place;
                }
            }
        }
        _refuse( 422, 'invalid_field', 'unknown nested action input' );
    }

    my ( @cols, %sources, %given );
    for my $word (qw(update insert upsert)) {
        my $smap = ref( $sets->{$word} ) eq 'HASH' ? $sets->{$word} : next;
        for my $col ( sort keys %$smap ) {
            my $val = $smap->{$col};
            if ( ref($val) eq 'ARRAY' && @$val == 2 && !ref( $val->[0] ) && $val->[0] eq 'input' ) {
                if ( "$val->[1]" eq $name ) {
                    push @cols, $col;
                }
                else {
                    $sources{$col} = "$val->[1]";
                }
            }
            elsif ( ref($val) ne 'ARRAY' ) {
                $given{$col} = $val;
            }
        }
    }
    return {
        table    => 'source',
        path     => '',
        columns  => [ sort @cols ],
        input    => $inp,
        action   => $action,
        given    => \%given,
        sources  => \%sources,
        selected => \%selected,
    };
}

sub _resolve_column_place {
    my ( $d, $v3, $caller, $tbl_id, $path, $name, $check_writes ) = @_;
    my $tbl = $d->{tables}{$tbl_id};
    if ( index( $name, '.' ) >= 0 ) {
        my ( $first, $rest ) = split /\./, $name, 2;
        my $a = ref( $tbl->{associations} ) eq 'HASH' && ref( $tbl->{associations}{$first} ) eq 'HASH'
          ? $tbl->{associations}{$first}
          : undef;
        _refuse( 422, 'invalid_field', 'unknown association in column path' )
          unless $a && _is_true( $a->{owned} );
        _forbidden() unless defined $a->{write};
        my $to_id = $d->_leads_to( $tbl_id, $first );
        return _resolve_column_place( $d, $v3, $caller, $to_id, "$path$first.", $rest, $check_writes );
    }
    my $col = ref( $tbl->{columns} ) eq 'HASH' && ref( $tbl->{columns}{$name} ) eq 'HASH'
      ? $tbl->{columns}{$name}
      : undef;
    _refuse( 422, 'invalid_field', 'unknown column' ) unless $col;
    if (   $check_writes
        && ( !defined( $col->{write} ) || ref( $v3->{writes} ) ne 'HASH' || _is_true( $caller->{read_only} ) || !_may( $caller, $col->{capability} ) ) )
    {
        _forbidden();
    }
    my %sources = map { $_ => $_ } keys %{ $tbl->{columns} // {} };
    return {
        table    => $tbl_id,
        path     => $path,
        columns  => [$name],
        input    => {},
        action   => undef,
        given    => {},
        sources  => \%sources,
        selected => {},
    };
}

sub _resolve_target {
    my ( $d, $v3, $ask, $caller, $p ) = @_;
    my $with = ref( $ask->{with} ) eq 'HASH' ? $ask->{with} : {};
    my $target = '';
    my @all_ways;
    my @limits;
    my %needed = %{ $p->{selected} // {} };

    my $take_ref = sub {
        my ($val) = @_;
        return unless defined $val;
        my ( $tname, $more ) = Selecto::Domain::V3::Check::_referred($val);
        if ( length $tname ) {
            $target = $tname;
            if ( $more && ref( $more->{where} ) eq 'ARRAY' ) {
                for my $f ( @{ $more->{where} } ) {
                    push @limits, { filter => $f, way => { column => '', path => '' } };
                }
            }
        }
    };

    $take_ref->( $p->{input}{refers_to} ) if ref( $p->{input} ) eq 'HASH';

    for my $cname ( @{ $p->{columns} } ) {
        my $col = $d->{tables}{ $p->{table} }{columns}{$cname};
        $take_ref->( $col->{refers_to} ) if ref($col) eq 'HASH';

        my $guards = $d->_guards( $p->{table} );
        my @ways;
        for my $g (@$guards) {
            my $a  = $g->{association};
            my $on = ref( $a->{on} ) eq 'HASH' ? $a->{on} : next;
            next unless keys(%$on) == 1 && exists $on->{$cname};
            my $to_id = $d->_leads_to( $p->{table}, $g->{name} );
            my $rk    = $d->_row_key($to_id);
            next unless @$rk == 1 && $on->{$cname} eq $rk->[0];
            push @ways, { %$g, to_id => $to_id };
        }

        if ( @ways > 1 ) {
            my @fits;
            for my $w (@ways) {
                my $chosen = 1;
                for my $f ( @{ $w->{association}{where} // [] } ) {
                    next unless ref($f) eq 'ARRAY' && @$f == 3 && ( $f->[0] // '' ) eq 'eq';
                    my $opnd = $f->[2];
                    next unless ref($opnd) eq 'ARRAY' && @$opnd == 2 && ( $opnd->[0] // '' ) eq 'this';
                    my $this_col = "$opnd->[1]";
                    my ( $given, $has_given );
                    if ( exists $p->{given}{$this_col} ) {
                        ( $given, $has_given ) = ( $p->{given}{$this_col}, 1 );
                    }
                    elsif ( exists $p->{sources}{$this_col} ) {
                        my $from = $p->{sources}{$this_col};
                        $needed{$from} = 1;
                        if ( !exists $with->{$from} ) {
                            _refuse( 422, 'invalid_parameter', "missing required with value $from", { needs => [$from] } );
                        }
                        $given = $with->{$from};
                        $has_given = 1;
                        my $ct = $d->_column_type( $p->{table}, $this_col ) // '';
                        if ( $ct eq 'string' && ( !defined($given) || ref($given) || Selecto::Domain::V3::Decode::is_number($given) ) ) {
                            _refuse( 422, 'invalid_parameter', "with value $from must be a string" );
                        }
                    }
                    else {
                        _forbidden();
                    }

                    my $tgt_tbl = $d->{tables}{ $w->{to_id} };
                    my $other_col = $tgt_tbl->{columns}{ $f->[1] };
                    my $comp = ref($other_col) eq 'HASH' ? $other_col->{computed} : undef;
                    my $expr = ref($comp) eq 'HASH' ? $comp->{expression} : undef;
                    _forbidden() unless ref($expr) eq 'ARRAY' && @$expr == 2 && ( $expr->[0] // '' ) eq 'literal';
                    $chosen = 0 unless defined( $expr->[1] ) && defined($given) && "$expr->[1]" eq "$given";
                }
                push @fits, $w if $chosen;
            }
            _refuse( 422, 'invalid_parameter', 'with values do not uniquely select a target table' )
              unless @fits == 1;
            @ways = @fits;
        }

        for my $w (@ways) {
            $target = $w->{to_id};
            push @all_ways, { column => "$p->{path}$cname", path => "$p->{path}$w->{name}." };
        }
        if ( !@ways ) {
            push @all_ways, { column => "$p->{path}$cname", path => '' };
        }
    }

    # Check unneeded `with` keys
    my @extra = sort grep { !$needed{$_} } keys %$with;
    if (@extra) {
        _refuse( 422, 'invalid_parameter', 'unneeded values in with', { unneeded => \@extra } );
    }

    if ( ref( $p->{input} ) eq 'HASH' && defined $p->{input}{lookup_source} ) {
        _refuse( 501, 'operation_unsupported', 'host lookup_source is not served by core lookup' );
    }

    _forbidden() unless length $target;

    # Domain required_filters that speak of these rows alone (unless lifted by may_leave)
    my $leaves = $p->{action}
      ? ( ref( $p->{action}{may_leave} ) eq 'ARRAY' ? $p->{action}{may_leave} : [] )
      : ( ref( $v3->{writes} ) eq 'HASH' && ref( $v3->{writes}{update} ) eq 'HASH' && ref( $v3->{writes}{update}{may_leave} ) eq 'ARRAY'
          ? $v3->{writes}{update}{may_leave}
          : [] );
    my %leave_set = map { $_ => 1 } @$leaves;

    for my $f ( @{ $v3->{required_filters} // [] } ) {
        my @flds = _filter_fields($f);
        my $left = grep { $leave_set{$_} } @flds;
        my ( $way, $fits ) = _alone( \@flds, \@all_ways );
        push @limits, { filter => $f, way => $way } if $fits && !$left;
    }

    # Caller warrant filters (no may_leave lifts them!)
    for my $f ( @{ $caller->{filters} // [] } ) {
        my @flds = _filter_fields($f);
        my ( $way, $fits ) = _alone( \@flds, \@all_ways );
        if ($fits) {
            push @limits, { filter => $f, way => $way };
        }
        else {
            my $touches = 0;
            for my $fld (@flds) {
                if ( grep { $_->{column} eq $fld } @all_ways ) {
                    $touches = 1;
                    last;
                }
                my $prefix = $fld =~ /\A(.+)\.[^.]+\z/ ? $1 : '';
                my $reached = length($prefix) ? $d->_reach( 'source', $prefix ) : 'source';
                if ( length($reached) && _same_table( $d->{tables}{$reached}{source_table}, $d->{tables}{$target}{source_table} ) ) {
                    $touches = 1;
                    last;
                }
            }
            _forbidden() if $touches;
        }
    }

    my @paths = map { $_->{path} } @all_ways;
    @paths = ('') unless @paths;
    return ( $target, \@paths, \@limits );
}

sub _filter_fields {
    my ($f) = @_;
    my @out;
    Selecto::Domain::V3::Check::_walk_filter(
        $f,
        sub { push @out, $_[0] },
        sub {
            my ($v) = @_;
            push @out, $v->[1] if ref($v) eq 'ARRAY' && @$v == 2 && ( $v->[0] // '' ) eq 'field';
        },
        sub { push @out, "$_[0]." },
    );
    return @out;
}

sub _alone {
    my ( $fields, $all_ways ) = @_;
    for my $w (@$all_ways) {
        next if index( $w->{column}, '.' ) >= 0;
        my $ok = 1;
        for my $fld (@$fields) {
            my $behind = length( $w->{path} )
              && index( $fld, $w->{path} ) == 0
              && index( substr( $fld, length( $w->{path} ) ), '.' ) < 0;
            if ( $fld ne $w->{column} && !$behind ) {
                $ok = 0;
                last;
            }
        }
        return ( $w, 1 ) if $ok;
    }
    return ( undef, 0 );
}

sub _rewrite_limit_filter {
    my ( $node, $way, $key_col ) = @_;
    return $node unless ref($node) eq 'ARRAY' && @$node;
    my $op = $node->[0];
    if ( $op eq 'and' || $op eq 'or' ) {
        my $items = @$node == 2 && ref( $node->[1] ) eq 'ARRAY' && ref( $node->[1][0] ) eq 'ARRAY'
          ? $node->[1]
          : [ @$node[ 1 .. $#$node ] ];
        return [ $op, [ map { _rewrite_limit_filter( $_, $way, $key_col ) } @$items ] ];
    }
    if ( $op eq 'not' ) {
        return [ 'not', _rewrite_limit_filter( $node->[1], $way, $key_col ) ];
    }
    my $rewrite_field = sub {
        my ($f) = @_;
        return $key_col if defined( $way->{column} ) && $way->{column} ne '' && $f eq $way->{column};
        if ( defined( $way->{path} ) && $way->{path} ne '' && index( $f, $way->{path} ) == 0 ) {
            return substr( $f, length( $way->{path} ) );
        }
        return $f;
    };
    my @copy = @$node;
    if ( @copy >= 2 && defined( $copy[1] ) && !ref( $copy[1] ) ) {
        $copy[1] = $rewrite_field->( $copy[1] );
    }
    for my $i ( 2 .. $#copy ) {
        if ( ref( $copy[$i] ) eq 'ARRAY' && @{ $copy[$i] } == 2 && ( $copy[$i][0] // '' ) eq 'field' ) {
            $copy[$i] = [ 'field', $rewrite_field->( $copy[$i][1] ) ];
        }
    }
    return \@copy;
}

sub _compile_limit_filter {
    my ( $adapter, $domain, $lim, $alias, $key_col, $params ) = @_;
    my $rewritten = _rewrite_limit_filter( $lim->{filter}, $lim->{way}, $key_col );
    my $expr      = Selecto::Expression->from_filter_ast($rewritten);
    local $adapter->{_v3_local_alias} = $alias;
    return $adapter->_compile_expression( $domain, $expr, $params );
}

1;
