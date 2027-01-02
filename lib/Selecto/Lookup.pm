package Selecto::Lookup;

use 5.034;
use strict;
use warnings;
use File::Basename                  qw(dirname);
use JSON::PP                        ();
use Scalar::Util                    qw(blessed refaddr);
use Selecto::Domain::V3::Check      ();
use Selecto::Domain::V3::Decode     ();
use Selecto::Domain::V3::JSONSchema ();
use Selecto::Domain::V3::Values     ();
use Selecto::Error                  ();
use Selecto::Expression             ();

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
    return $$v            ? 1 : 0 if Selecto::Domain::V3::Decode::is_bool($v);
    return !ref($v) && $v ? 1 : 0;
}

sub _str { defined( $_[0] ) && !ref( $_[0] ) ? "$_[0]" : '' }

sub _may {
    my ( $caller, $cap ) = @_;
    return 1 unless defined($cap) && !ref($cap) && length($cap);
    my $caps =
      ref( $caller->{capabilities} ) eq 'ARRAY' ? $caller->{capabilities} : [];
    return ( grep { defined($_) && !ref($_) && "$_" eq "$cap" } @$caps )
      ? 1
      : 0;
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

# with_required_predicate is a host restriction, separate from the
# document's required_filters. Keep its boolean tree intact and submit it
# to the same admission and SQL paths as the caller's warrant. A conjunct
# solely about another table has no effect on this lookup (remote-lookup-v1,
# "By filters"). If one conjunct mixes the two, the lookup must be refused.
sub _host_filter {
    my ($expr) = @_;
    _forbidden() unless blessed($expr) && $expr->isa('Selecto::Expression');
    my ( $op, $args ) = ( $expr->kind, $expr->arguments );
    if ( $op eq 'and' || $op eq 'or' ) {
        _forbidden() unless @{ $args->[0] };
        return [ $op, [ map { _host_filter($_) } @{ $args->[0] } ] ];
    }
    return [ $op, _host_filter( $args->[0] ) ] if $op eq 'not';
    _forbidden() unless $op =~ /\A(?:eq|ne|gt|gte|lt|lte|in|not_in|is_null|not_null)\z/
      && $args->[0]->kind eq 'field';
    my $path = $args->[0]->arguments->[0];
    return [ $op, $path ] if $op eq 'is_null' || $op eq 'not_null';
    if ( $op eq 'in' || $op eq 'not_in' ) {
        _forbidden() unless ref( $args->[1] ) eq 'ARRAY' && @{ $args->[1] };
        _forbidden() if grep { !defined($_) || ref($_) && !Selecto::Domain::V3::Decode::is_bool($_) } @{ $args->[1] };
        return [ $op, $path, $args->[1] ];
    }
    _forbidden() unless $args->[1]->kind eq 'literal';
    my $value = $args->[1]->arguments->[0];
    _forbidden() if !defined($value) || ref($value) && !Selecto::Domain::V3::Decode::is_bool($value);
    return [ $op, $path, $value ];
}

# Both Domain->new(required_predicate => ...) and the immutable domain
# builder set this marker. A document's own required_filters are handled
# separately below, including any applicable may_leave rules.
sub _has_host_filter {
    my ($domain) = @_;
    return $domain && $domain->{_host_required_predicate} && defined $domain->required_predicate;
}

sub _with_host_filter {
    my ( $domain, $caller ) = @_;
    return unless _has_host_filter($domain);
    $caller->{filters} = [
        @{ $caller->{filters} // [] },
        _host_filter( $domain->required_predicate )
    ];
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
#       domains      => \@or_\%other_domains,   # registered domains for lookup.domain
#       others       => \%caller_by_domain,     # caller context in each other domain
#   );
sub execute {
    my ( $class, $engine, $ask, %caller_opts ) = @_;
    Selecto::Error->throw( 'invalid_domain',
        'Lookup->execute requires a Selecto::Engine' )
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
        if (   !Selecto::Domain::V3::Decode::is_number($fv)
            || !Selecto::Domain::V3::JSONSchema::_has_type( 'integer', $fv )
            || $fv != 1 )
        {
            _refuse(
                400,
                'unsupported_protocol_version',
                'unsupported lookup protocol version'
            );
        }
    }

    my $reg = Selecto::Domain::V3::JSONSchema->default_registry;
    if ( my $err =
        $reg->validate( 'remote-lookup-request.v1.schema.json', $ask ) )
    {
        _refuse(
            400, 'malformed_request',
            $err->{message} // 'lookup request failed schema validation',
            { pointer => $err->{pointer} }
        );
    }

    # 2. Fingerprint check (accepts both raw 64-hex and sha256:<hex>)
    if ( ref( $ask->{domain} ) eq 'HASH'
        && defined $ask->{domain}{fingerprint} )
    {
        my $want      = "$ask->{domain}{fingerprint}";
        my $got       = $domain->fingerprint;
        my $want_bare = $want =~ s/\Asha256://r;
        my $got_bare  = $got  =~ s/\Asha256://r;
        _refuse( 409, 'stale_domain_fingerprint',
            'domain fingerprint mismatch' )
          if $want_bare ne $got_bare;
    }

    # Build caller record from engine scope + caller_opts
    my $eng_scope = $engine->scope // {};
    my $caller    = {
        tenant => exists( $caller_opts{tenant} ) ? $caller_opts{tenant}
        : $eng_scope->{tenant},
        scopes => exists( $caller_opts{scopes} ) ? $caller_opts{scopes}
        : $eng_scope,
        capabilities => $caller_opts{capabilities} // [],
        read_only => $caller_opts{read_only} ? JSON::PP::true : JSON::PP::false,
        for_filter => $caller_opts{for_filter} ? 1            : 0,
        (
            exists( $caller_opts{max_rows} )
            ? ( max_rows => $caller_opts{max_rows} )
            : ()
        ),
        (
            exists( $caller_opts{fields} ) ? ( fields => $caller_opts{fields} )
            : ()
        ),
        (
            exists( $caller_opts{filters} )
            ? ( filters => $caller_opts{filters} )
            : ()
        ),
        (
            ref( $caller_opts{others} ) eq 'HASH'
            ? ( others => $caller_opts{others} )
            : ()
        ),
    };

    # 3. Tenant check (if source is tenanted and not all_tenants)
    if (   !$domain->all_tenants
        && defined( $domain->tenant_field )
        && !defined( $caller->{tenant} ) )
    {
        _refuse( 403, 'missing_tenant_scope', 'tenant scope is required' );
    }

    # 4. Resolve `for` place
    my $place = _resolve_place( $d, $v3, $ask, $caller );

    # 5. Resolve target table, guarding paths, and all filter limits
    my ( $target_id, $by_paths, $limits ) =
      _resolve_target( $d, $v3, $ask, $caller, $place, $domain );

    my $tbl    = $d->{tables}{$target_id};
    my $lookup = ref( $tbl->{lookup} ) eq 'HASH' ? $tbl->{lookup} : undef;
    _forbidden() unless $lookup && _may( $caller, $lookup->{capability} );

    my $key_col   = $d->_row_key_only($target_id);
    my $label_col = _str( $tbl->{label_field} );
    my $hidden_paths =
      ref( $v3->{hidden_paths} ) eq 'ARRAY' ? $v3->{hidden_paths} : [];

    my $allowed_col = sub {
        my ($col) = @_;
        for my $p (@$by_paths) {
            my $full = $p . $col;
            return 0
              if grep { defined($_) && !ref($_) && "$_" eq $full }
              @$hidden_paths;
        }
        my $cmeta =
             ref( $tbl->{columns} ) eq 'HASH'
          && ref( $tbl->{columns}{$col} ) eq 'HASH'
          ? $tbl->{columns}{$col}
          : {};
        return 0 unless _may( $caller, $cmeta->{capability} );
        if ( exists $caller->{fields} ) {
            my $nf =
              ref( $caller->{fields} ) eq 'ARRAY' ? $caller->{fields} : [];
            for my $p (@$by_paths) {
                return 0 if $p eq '';
                my $full = $p . $col;
                return 0
                  unless grep { defined($_) && !ref($_) && "$_" eq $full } @$nf;
            }
        }
        return 1;
    };

    my @both_callers = ($caller);
    my @max_bounds   = ( $caller->{max_rows} );
    my $active_d     = $d;
    my $active_tbl   = $target_id;

    if ( my $other_name = _str( $lookup->{domain} ) ) {
        my ( $known, $domain_objs ) =
          _index_other_domains( $d, $domain, $caller_opts{domains},
            $caller->{others} );
        my $other = $d->_searched_by( $target_id, $known );
        my $raw_other_caller =
          ref( $caller->{others} ) eq 'HASH'
          ? $caller->{others}{$other_name}
          : undef;
        _forbidden()
          unless $other
          && ref($raw_other_caller) eq 'HASH'
          && $allowed_col->($key_col);

        my $there_caller = _normalize_other_caller($raw_other_caller);
        my $other_source = $other->{tables}{source};
        my $other_lookup =
          ref( $other_source->{lookup} ) eq 'HASH'
          ? $other_source->{lookup}
          : undef;
        _forbidden()
          unless $other_lookup
          && _may( $there_caller, $other_lookup->{capability} );

        my $other_dom = $domain_objs->{$other_name};
        if ( !$other_dom ) {
            require Selecto::Domain;
            $other_dom = Selecto::Domain->parse( $other->{raw} );
        }

        _with_host_filter( $other_dom, $there_caller );
        push @both_callers, $there_caller;
        push @max_bounds,   $there_caller->{max_rows};
        $tbl        = $other_source;
        $lookup     = $other_lookup;
        $label_col  = _str( $tbl->{label_field} );
        $active_d   = $other;
        $active_tbl = 'source';

        for my $f (
            @{
                Selecto::Domain::V3::Check::_apart(
                    $other->{raw}{required_filters}
                )
            },
            @{ Selecto::Domain::V3::Check::_apart( $there_caller->{filters} ) }
          )
        {
            push @$limits,
              {
                filter     => $f,
                way        => { column => '', path => '', where => [] },
                domain     => $other_dom,
                check_d    => $other,
                caller     => $there_caller,
                from_table => 'source',
              };
        }

        my $other_hidden =
          ref( $other->{raw}{hidden_paths} ) eq 'ARRAY'
          ? $other->{raw}{hidden_paths}
          : [];
        $allowed_col = sub {
            my ($col) = @_;
            return 0
              if grep { defined($_) && !ref($_) && "$_" eq $col }
              @$other_hidden;
            my $cmeta =
                 ref( $tbl->{columns} ) eq 'HASH'
              && ref( $tbl->{columns}{$col} ) eq 'HASH'
              ? $tbl->{columns}{$col}
              : {};
            return 0 if _is_true( $cmeta->{hidden} );
            return 0 unless _may( $there_caller, $cmeta->{capability} );
            if ( exists $there_caller->{fields} ) {
                my $nf =
                  ref( $there_caller->{fields} ) eq 'ARRAY'
                  ? $there_caller->{fields}
                  : [];
                return 0
                  unless grep { defined($_) && !ref($_) && "$_" eq $col } @$nf;
            }
            return 1;
        };
    }

    _forbidden() unless $allowed_col->($key_col) && $allowed_col->($label_col);

    my @search_cols =
      ref( $lookup->{search} ) eq 'ARRAY'
      ? @{ $lookup->{search} }
      : ($label_col);
    my @show_cols =
      ref( $lookup->{show} ) eq 'ARRAY' ? @{ $lookup->{show} } : ();
    @search_cols = grep { $allowed_col->($_) } @search_cols;
    @show_cols   = grep { $allowed_col->($_) } @show_cols;

    my $search_text = defined( $ask->{search} ) ? "$ask->{search}" : '';
    my @words       = grep { length } split /\s+/, lc($search_text);
    _forbidden() if @words && !@search_cols;

# 6. Check all scopes on the searched table and any tables read by limit filters
    my $tgt_scopes = $d->_scopes($target_id);
    for my $one_caller (@both_callers) {
        for my $sc ( sort keys %$tgt_scopes ) {
            if ( !defined _scope_val( $one_caller, $sc ) ) {
                _refuse( 403, 'missing_tenant_scope', "scope $sc is required" );
            }
        }
    }
    for my $lim (@$limits) {
        my $lim_d      = $lim->{check_d} // $d;
        my $lim_caller = $lim->{caller}  // $caller;
        my $from_id =
          ( $lim->{way}{path} // '' ) ne ''
          ? 'source'
          : ( $lim->{from_table} // $target_id );
        for my $rid ( @{ _reads_tables( $lim_d, $from_id, $lim->{filter} ) } ) {
            my $rscopes = $lim_d->_scopes($rid);
            for my $sc ( sort keys %$rscopes ) {
                if ( !defined _scope_val( $lim_caller, $sc ) ) {
                    _refuse( 403, 'missing_tenant_scope',
                        "scope $sc is required" );
                }
            }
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
    Selecto::Error->throw( 'unsupported_feature',
        'lookup requires a database-backed adapter' )
      unless $dbh;

    my $alias    = '__lkp';
    my $tbl_sql  = $adapter->_relation_sql( undef, $tbl->{source_table} );
    my @sel_cols = ( $key_col, $label_col );
    my %in_sel   = map { $_ => 1 } @sel_cols;
    for my $sc (@show_cols) {
        next if $in_sel{$sc}++;
        push @sel_cols, $sc;
    }

    my @params;
    my @where;

    # Scope filters on searched table (applied for each domain's caller context)
    for my $one_caller (@both_callers) {
        for my $sc ( sort keys %$tgt_scopes ) {
            my $scol = $tgt_scopes->{$sc};
            push @params, _scope_val( $one_caller, $sc );
            push @where,
              $adapter->_qualified( $alias, $scol ) . ' = '
              . _marker( $adapter, \@params );
        }
    }

    # Reference `where`, domain `required_filters`, and caller warrant `filters`
    my $alias_seq = 0;
    for my $lim (@$limits) {
        my $lim_d      = $lim->{check_d}    // $d;
        my $lim_caller = $lim->{caller}     // $caller;
        my $lim_tbl    = $lim->{from_table} // $target_id;
        my $sql_cond   = _compile_limit_filter(
            $adapter, $lim_d,   $lim_caller, $lim, $lim_tbl,
            $alias,   $key_col, \@params,    \$alias_seq
        );
        push @where, "($sql_cond)" if defined($sql_cond) && length($sql_cond);
    }

# Word search: every word must match at least one search column (case-insensitive substring)
    for my $word (@words) {
        my @or_terms;
        for my $scol (@search_cols) {
            my $col_sql = $adapter->_qualified( $alias, $scol );
            ( my $esc = $word ) =~ s/([!%_])/'!' . $1/ge;
            push @params, '%' . $esc . '%';
            push @or_terms,
              $adapter->_like_sql( $col_sql,
                _marker( $adapter, \@params ), 1 );
        }
        push @where, '(' . join( ' OR ', @or_terms ) . ')';
    }

    # Keys filter
    if (@req_keys) {
        my @markers;
        for my $k (@req_keys) {
            push @params,  $k;
            push @markers, _marker( $adapter, \@params );
        }
        push @where,
          $adapter->_in_list_sql( $adapter->_qualified( $alias, $key_col ),
            \@markers );
    }

    # Order by
    my $raw_order =
      ref( $lookup->{order_by} ) eq 'ARRAY'
      ? $lookup->{order_by}
      : [ [ $label_col, 'asc' ] ];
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
    for my $bound (@max_bounds) {
        if ( defined($bound) && ( 0 + $bound ) < $most ) {
            $most = 0 + $bound;
        }
    }
    my $fetch_limit = $most + 1;

    my $sql = 'SELECT ' . join(
        ', ',
        map {
                $adapter->_qualified( $alias, $_ ) . ' AS '
              . $adapter->_sql_name($_)
        } @sel_cols
      )
      . " FROM $tbl_sql AS "
      . $adapter->_sql_name($alias);
    $sql .= ' WHERE ' . join( ' AND ', @where )     if @where;
    $sql .= ' ORDER BY ' . join( ', ', @order_sql ) if @order_sql;
    $sql .= " LIMIT $fetch_limit";

    ( $sql, @params ) = _place_values( $adapter, $sql, \@params );

    # The adapter sends the values as for a query: SQLite compares a computed
    # column with a number, and never finds it equal to text.
    my $sth = $dbh->prepare($sql);
    $adapter->_execute_statement( $sth, \@params );
    my $fetched  = $sth->fetchall_arrayref;
    my $has_more = ( @$fetched > $most ) ? JSON::PP::true : JSON::PP::false;
    splice @$fetched, $most if @$fetched > $most;

    my %col_idx = map { $sel_cols[$_] => $_ } 0 .. $#sel_cols;
    my @out_rows;
    for my $r (@$fetched) {
        my $kval = _format_value( $r->[ $col_idx{$key_col} ], $key_type );
        my $lval = _format_value(
            $r->[ $col_idx{$label_col} ],
            lc(
                $active_d->_column_type( $active_tbl, $label_col ) // 'string'
            )
        );
        my %shown;
        for my $sc (@show_cols) {
            my $stype =
              lc( $active_d->_column_type( $active_tbl, $sc ) // 'string' );
            $shown{$sc} = _format_value( $r->[ $col_idx{$sc} ], $stype );
        }
        push @out_rows,
          {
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

# Describe the lookup metadata exposed for a column or action input for this caller,
# per remote_lookup.v1 ("How a caller learns of it").
# Returns:
#   undef                                                  if no lookup is available for this caller
#   { lookup_source => $name }                             for host-owned lookup_source
#   { lookup => { search => bool, [needs => \@], [domain => $name] } }
sub describe {
    my ( $class, $domain_or_engine, $for, %caller_opts ) = @_;
    return $class->describer($domain_or_engine)->describe( $for, %caller_opts );
}

# Describes many columns of one domain or engine:
#
#   my $describer = Selecto::Lookup->describer($domain);
#   my %found     = map { $_ => $describer->describe( { column => $_ }, %caller_opts ) } @columns;
#
# It copies the domain document once and builds one checker state, when the
# first column needs it. Other domains given in `domains` and `others` are read
# once too, as long as the same references are given. Keep it for one pass over
# one domain: it knows nothing of a domain derived from that one.
sub describer {
    my ( $class, $domain_or_engine ) = @_;
    my ( $domain, $eng_scope );
    if ( blessed($domain_or_engine)
        && $domain_or_engine->isa('Selecto::Engine') )
    {
        $domain    = $domain_or_engine->domain;
        $eng_scope = $domain_or_engine->scope // {};
    }
    elsif ( blessed($domain_or_engine)
        && $domain_or_engine->isa('Selecto::Domain') )
    {
        $domain    = $domain_or_engine;
        $eng_scope = {};
    }
    else {
        Selecto::Error->throw( 'invalid_domain',
            'Lookup->describe requires a Selecto::Engine or Selecto::Domain' );
    }

    return bless {
        domain    => $domain,
        eng_scope => $eng_scope,
        document  => $domain->as_document,
      },
      'Selecto::Lookup::Describer';
}

# The describer's own copy of the document, to read and not to change.
sub Selecto::Lookup::Describer::document { return $_[0]{document} }

sub Selecto::Lookup::Describer::describe {
    my ( $self, $for, %caller_opts ) = @_;
    return undef unless ref($for) eq 'HASH';
    my ( $domain, $eng_scope, $v3 ) = @{$self}{qw(domain eng_scope document)};
    my $d = $self->{state} //= do {
        my $state = Selecto::Domain::V3::Check->_new_state($v3);
        $state->_read();
        $state;
    };

    my $caller = {
        tenant => exists( $caller_opts{tenant} ) ? $caller_opts{tenant}
        : $eng_scope->{tenant},
        scopes => exists( $caller_opts{scopes} ) ? $caller_opts{scopes}
        : $eng_scope,
        capabilities => $caller_opts{capabilities} // [],
        read_only => $caller_opts{read_only} ? JSON::PP::true : JSON::PP::false,
        for_filter => $caller_opts{for_filter} ? 1            : 0,
        (
            exists( $caller_opts{max_rows} )
            ? ( max_rows => $caller_opts{max_rows} )
            : ()
        ),
        (
            exists( $caller_opts{fields} ) ? ( fields => $caller_opts{fields} )
            : ()
        ),
        (
            exists( $caller_opts{filters} )
            ? ( filters => $caller_opts{filters} )
            : ()
        ),
        (
            ref( $caller_opts{others} ) eq 'HASH'
            ? ( others => $caller_opts{others} )
            : ()
        ),
    };

    if ( _has_host_filter($domain) ) {
        return undef unless eval { _with_host_filter( $domain, $caller ); 1 };
    }
    my $with = ref( $caller_opts{with} ) eq 'HASH' ? $caller_opts{with} : {};
    my $ask  = { for => $for, ( %$with ? ( with => $with ) : () ) };

# Inspect place, collecting needs from cases and polymorphic references without failing on missing with
    my ( $place, $needs, $targets ) =
      _describe_place_and_targets( $d, $v3, $for, $with, $caller );
    return undef unless $place;

    if ( ref( $place->{input} ) eq 'HASH'
        && defined $place->{input}{lookup_source} )
    {
        return { lookup_source => _str( $place->{input}{lookup_source} ) };
    }
    return undef unless @$targets;

    my %search_any;
    my %other_domains;
    my $any_open = 0;

    for my $t (@$targets) {
        my $target_id = $t->{target};
        my $by_paths  = $t->{by_paths};
        my $all_ways  = $t->{all_ways};
        my $tbl       = $d->{tables}{$target_id} or next;
        my $lookup    = ref( $tbl->{lookup} ) eq 'HASH' ? $tbl->{lookup} : next;
        next unless _may( $caller, $lookup->{capability} );

        # Mixed host filter on this table closes the lookup
        my $closed_by_filter = 0;
        for my $f (
            @{ Selecto::Domain::V3::Check::_apart( $caller->{filters} ) } )
        {
            my ( undef, $fits ) = _alone( $d, $f, $all_ways );
            if ( !$fits ) {
                my @flds = _filter_fields($f);
                for my $fld (@flds) {
                    if ( grep { $_->{column} eq $fld } @$all_ways ) {
                        $closed_by_filter = 1;
                        last;
                    }
                    if (
                        _passes(
                            $d, Selecto::Domain::V3::Check::_way_to($fld),
                            $target_id
                        )
                      )
                    {
                        $closed_by_filter = 1;
                        last;
                    }
                }
            }
            last if $closed_by_filter;
        }
        next if $closed_by_filter;

        my $key_col   = $d->_row_key_only($target_id);
        my $label_col = _str( $tbl->{label_field} );
        my $hidden_paths =
          ref( $v3->{hidden_paths} ) eq 'ARRAY' ? $v3->{hidden_paths} : [];

        my $allowed_col = sub {
            my ($col) = @_;
            for my $p (@$by_paths) {
                my $full = $p . $col;
                return 0
                  if grep { defined($_) && !ref($_) && "$_" eq $full }
                  @$hidden_paths;
            }
            my $cmeta =
                 ref( $tbl->{columns} ) eq 'HASH'
              && ref( $tbl->{columns}{$col} ) eq 'HASH'
              ? $tbl->{columns}{$col}
              : {};
            return 0 unless _may( $caller, $cmeta->{capability} );
            if ( exists $caller->{fields} ) {
                my $nf =
                  ref( $caller->{fields} ) eq 'ARRAY' ? $caller->{fields} : [];
                for my $p (@$by_paths) {
                    return 0 if $p eq '';
                    my $full = $p . $col;
                    return 0
                      unless grep { defined($_) && !ref($_) && "$_" eq $full }
                      @$nf;
                }
            }
            return 1;
        };

        if ( my $other_name = _str( $lookup->{domain} ) ) {
            my $known =
              $self->_other_domains( $caller_opts{domains}, $caller->{others} );

            # _searched_by refuses a domain by the findings that it adds, and a
            # state adds no finding twice. Each question starts without any.
            my $other = do {
                local @{$d}{qw(findings seen_f)} = ( [], {} );
                $d->_searched_by( $target_id, $known );
            };
            my $raw_other_caller =
              ref( $caller->{others} ) eq 'HASH'
              ? $caller->{others}{$other_name}
              : undef;
            next
              unless $other
              && ref($raw_other_caller) eq 'HASH'
              && $allowed_col->($key_col);

            my $there_caller = _normalize_other_caller($raw_other_caller);
            my $registered = $self->{others}{objects}{$other_name};
            next unless eval { _with_host_filter( $registered, $there_caller ); 1 };
            my $other_source = $other->{tables}{source};
            my $other_lookup =
              ref( $other_source->{lookup} ) eq 'HASH'
              ? $other_source->{lookup}
              : next;
            next unless _may( $there_caller, $other_lookup->{capability} );

            $tbl       = $other_source;
            $lookup    = $other_lookup;
            $label_col = _str( $tbl->{label_field} );
            my $other_hidden =
              ref( $other->{raw}{hidden_paths} ) eq 'ARRAY'
              ? $other->{raw}{hidden_paths}
              : [];
            $allowed_col = sub {
                my ($col) = @_;
                return 0
                  if grep { defined($_) && !ref($_) && "$_" eq $col }
                  @$other_hidden;
                my $cmeta =
                     ref( $tbl->{columns} ) eq 'HASH'
                  && ref( $tbl->{columns}{$col} ) eq 'HASH'
                  ? $tbl->{columns}{$col}
                  : {};
                return 0 if _is_true( $cmeta->{hidden} );
                return 0 unless _may( $there_caller, $cmeta->{capability} );
                if ( exists $there_caller->{fields} ) {
                    my $nf =
                      ref( $there_caller->{fields} ) eq 'ARRAY'
                      ? $there_caller->{fields}
                      : [];
                    return 0
                      unless grep { defined($_) && !ref($_) && "$_" eq $col }
                      @$nf;
                }
                return 1;
            };
            next unless $allowed_col->($key_col) && $allowed_col->($label_col);
            $other_domains{$other_name} = 1;
        }
        else {
            next unless $allowed_col->($key_col) && $allowed_col->($label_col);
        }

        $any_open = 1;
        my @search_cols =
          ref( $lookup->{search} ) eq 'ARRAY'
          ? @{ $lookup->{search} }
          : ($label_col);
        @search_cols = grep { $allowed_col->($_) } @search_cols;
        $search_any{yes} = 1 if @search_cols;
    }

    return undef unless $any_open;
    my %desc =
      ( search => $search_any{yes} ? JSON::PP::true : JSON::PP::false );
    if (@$needs) {
        $desc{needs} = [ sort @$needs ];
    }
    if ( keys(%other_domains) == 1 && @$targets == 1 ) {
        ( $desc{domain} ) = keys %other_domains;
    }
    return { lookup => \%desc };
}

# The checker states of the other domains, kept while the caller gives the same
# references. They are held here, so that their addresses are not used again.
sub Selecto::Lookup::Describer::_other_domains {
    my ( $self, $domains, $others ) = @_;
    my $kept = $self->{others};
    if (   !$kept
        || ( refaddr( $kept->{domains} ) // 0 ) != ( refaddr($domains) // 0 )
        || ( refaddr( $kept->{others} )  // 0 ) != ( refaddr($others)  // 0 ) )
    {
        my ( $known, $objects ) =
          _index_other_domains( $self->{state}, $self->{domain}, $domains,
            $others );
        $kept = $self->{others} =
          { domains => $domains, others => $others, known => $known, objects => $objects };
    }
    return $kept->{known};
}

sub _index_other_domains {
    my ( $self_d, $self_domain, $domains_opt, $caller_others ) = @_;
    my %known;
    my %domain_objs;

    my $add_one = sub {
        my ($item) = @_;
        return unless defined $item;
        my ( $raw, $dom_obj );
        if ( blessed($item) && $item->isa('Selecto::Engine') ) {
            $dom_obj = $item->domain;
            $raw     = $dom_obj->as_document;
        }
        elsif ( blessed($item) && $item->isa('Selecto::Domain') ) {
            $dom_obj = $item;
            $raw     = $item->as_document;
        }
        elsif ( ref($item) eq 'HASH' ) {
            $raw = $item;
        }
        else {
            return;
        }
        my $name = _str( $raw->{name} );
        return unless length $name;
        my $state = Selecto::Domain::V3::Check->_new_state($raw);
        $state->_read();
        $known{$name}       = $state;
        $domain_objs{$name} = $dom_obj if $dom_obj;
    };

    if ( ref($domains_opt) eq 'ARRAY' ) {
        $add_one->($_) for @$domains_opt;
    }
    elsif ( ref($domains_opt) eq 'HASH' ) {
        $add_one->($_) for values %$domains_opt;
    }

    if ( ref($caller_others) eq 'HASH' ) {
        for my $entry ( values %$caller_others ) {
            next unless ref($entry) eq 'HASH';
            $add_one->( $entry->{engine} ) if defined $entry->{engine};
            $add_one->( $entry->{domain} ) if defined $entry->{domain};
        }
    }

    my $self_name = _str( $self_d->{raw}{name} );
    if ( length $self_name ) {
        $known{$self_name}       = $self_d;
        $domain_objs{$self_name} = $self_domain if $self_domain;
    }

    return ( \%known, \%domain_objs );
}

sub _normalize_other_caller {
    my ($raw) = @_;
    my $eng_scope =
        ( blessed( $raw->{engine} ) && $raw->{engine}->isa('Selecto::Engine') )
      ? ( $raw->{engine}->scope // {} )
      : {};
    return {
        tenant => exists( $raw->{tenant} )
        ? $raw->{tenant}
        : $eng_scope->{tenant},
        scopes       => exists( $raw->{scopes} ) ? $raw->{scopes} : $eng_scope,
        capabilities => $raw->{capabilities} // [],
        read_only    => $raw->{read_only} ? JSON::PP::true : JSON::PP::false,
        ( exists( $raw->{max_rows} ) ? ( max_rows => $raw->{max_rows} ) : () ),
        ( exists( $raw->{fields} )   ? ( fields   => $raw->{fields} )   : () ),
        ( exists( $raw->{filters} )  ? ( filters  => $raw->{filters} )  : () ),
    };
}

sub _describe_place_and_targets {
    my ( $d, $v3, $for, $with, $caller ) = @_;
    my %needs;
    my @places;

    if ( defined( $for->{column} ) && length( $for->{column} ) ) {
        my $p = eval {
            _resolve_column_place( $d, $v3, $caller, 'source', '',
                $for->{column}, 1 );
        };
        return ( undef, [], [] ) if $@ || !$p;
        @places = ($p);
    }
    else {
        my $act_name = _str( $for->{action} );
        my $actions  = ref( $v3->{actions} ) eq 'HASH' ? $v3->{actions} : {};
        my $action =
          ref( $actions->{$act_name} ) eq 'HASH'
          ? $actions->{$act_name}
          : return ( undef, [], [] );
        return ( undef, [], [] )
          if !_may( $caller, $action->{capability} )
          || _is_true( $caller->{read_only} );

        if (   ref( $action->{cases} ) eq 'ARRAY'
            && @{ $action->{cases} }
            && !defined( $for->{group_input} ) )
        {
            for my $c ( @{ $action->{cases} } ) {
                next unless ref($c) eq 'HASH' && ref( $c->{when} ) eq 'HASH';
                $needs{$_} = 1 for keys %{ $c->{when} };
            }
            my $raw_in = $for->{input} // '';
            my ( $name, $further ) = split /\./, $raw_in, 2;
            $further //= '';
            my %base_in =
              ref( $action->{inputs} ) eq 'HASH' ? %{ $action->{inputs} } : ();
            for my $c ( @{ $action->{cases} } ) {
                next unless ref($c) eq 'HASH';
                my %inputs = (
                    %base_in,
                    ( ref( $c->{inputs} ) eq 'HASH' ? %{ $c->{inputs} } : () )
                );
                my $inp =
                  ref( $inputs{$name} ) eq 'HASH' ? $inputs{$name} : next;
                my ( @cols, %sources, %given );
                for my $word (qw(update insert upsert)) {
                    my $smap =
                      ref( $c->{$word} ) eq 'HASH' ? $c->{$word} : next;
                    for my $col ( sort keys %$smap ) {
                        my $val = $smap->{$col};
                        if (   ref($val) eq 'ARRAY'
                            && @$val == 2
                            && !ref( $val->[0] )
                            && $val->[0] eq 'input' )
                        {
                            if ( "$val->[1]" eq $name ) { push @cols, $col }
                            else { $sources{$col} = "$val->[1]" }
                        }
                        elsif ( ref($val) ne 'ARRAY' ) {
                            $given{$col} = $val;
                        }
                    }
                }
                push @places,
                  {
                    table   => 'source',
                    path    => '',
                    columns => [ sort @cols ],
                    input => length($further) ? _entry( $inp, $further ) : $inp,
                    action   => $action,
                    given    => \%given,
                    sources  => \%sources,
                    selected => {},
                  };
            }
        }
        else {
            my $p = eval {
                _resolve_place( $d, $v3, { for => $for, with => $with },
                    $caller );
            };
            return ( undef, [], [] ) if $@ || !$p;
            @places = ($p);
        }
    }

    return ( undef, [], [] ) unless @places;
    my @targets;
    for my $p (@places) {
        if ( ref( $p->{input} ) eq 'HASH'
            && defined $p->{input}{lookup_source} )
        {
            return ( $p, [], [] );
        }
        if ( ref( $p->{input} ) eq 'HASH' && defined $p->{input}{refers_to} ) {
            my ($tname) =
              Selecto::Domain::V3::Check::_referred( $p->{input}{refers_to} );
            push @targets,
              { target => $tname, by_paths => [''], all_ways => [] }
              if length $tname;
        }
        for my $cname ( @{ $p->{columns} } ) {
            my $col = $d->{tables}{ $p->{table} }{columns}{$cname};
            if ( ref($col) eq 'HASH' && defined $col->{refers_to} ) {
                my ($tname) =
                  Selecto::Domain::V3::Check::_referred( $col->{refers_to} );
                my $guards = $d->_guards( $p->{table} );
                my @ways;
                for my $g (@$guards) {
                    my $a     = $g->{association};
                    my $to_id = $d->_leads_to( $p->{table}, $g->{name} );
                    my $kp    = $d->_key_part(
                        ref( $a->{on} ) eq 'HASH' ? $a->{on} : undef, $to_id );
                    next unless $kp && keys(%$kp) == 1 && exists $kp->{$cname};
                    push @ways, { %$g, to_id => $to_id };
                }
                if ( @ways == 1 && $ways[0]{to_id} eq $tname ) {
                    push @targets,
                      {
                        target   => $tname,
                        by_paths => ["$p->{path}$ways[0]{name}."],
                        all_ways => [
                            {
                                column => "$p->{path}$cname",
                                path   => "$p->{path}$ways[0]{name}."
                            }
                        ],
                      };
                }
                else {
                    push @targets,
                      {
                        target   => $tname,
                        by_paths => [''],
                        all_ways =>
                          [ { column => "$p->{path}$cname", path => '' } ],
                      };
                }
                next;
            }
            my $guards = $d->_guards( $p->{table} );
            my @ways;
            for my $g (@$guards) {
                my $a     = $g->{association};
                my $to_id = $d->_leads_to( $p->{table}, $g->{name} );
                my $kp =
                  $d->_key_part( ref( $a->{on} ) eq 'HASH' ? $a->{on} : undef,
                    $to_id );
                next unless $kp && keys(%$kp) == 1 && exists $kp->{$cname};
                push @ways, { %$g, to_id => $to_id };
            }
            if ( @ways > 1 ) {
                for my $w (@ways) {
                    for my $f ( @{ $w->{association}{where} // [] } ) {
                        next
                          unless ref($f) eq 'ARRAY'
                          && @$f == 3
                          && ( $f->[0] // '' ) eq 'eq';
                        my $opnd = $f->[2];
                        next
                          unless ref($opnd) eq 'ARRAY'
                          && @$opnd == 2
                          && ( $opnd->[0] // '' ) eq 'this';
                        my $this_col = "$opnd->[1]";
                        $needs{ $p->{sources}{$this_col} } = 1
                          if !exists( $p->{given}{$this_col} )
                          && exists( $p->{sources}{$this_col} );
                    }
                }
            }
            for my $w (@ways) {
                push @targets,
                  {
                    target   => $w->{to_id},
                    by_paths => ["$p->{path}$w->{name}."],
                    all_ways => [
                        {
                            column => "$p->{path}$cname",
                            path   => "$p->{path}$w->{name}."
                        }
                    ],
                  };
            }
        }
    }
    return ( $places[0], [ sort keys %needs ], \@targets );
}

sub _column_desc {
    my ( $id, $col, $nullable ) = @_;
    $col //= {};
    my $type = lc( $col->{type} // 'string' );
    my $enc =
      ( $type eq 'integer' || $type eq 'boolean' || $type eq 'float' )
      ? 'json'
      : 'string';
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
    return unless defined $val;
    if ( $type eq 'integer' || $type eq 'bigint' ) {
        return "$val"
          if "$val" =~ /\A-?[0-9]+\z/
          && ( length($val) > 15 && abs($val) > 9007199254740991 );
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
        if (   Selecto::Domain::V3::Decode::is_bool($val)
            || ref($val)
            || !defined($val)
            || "$val" !~ /\A-?(?:0|[1-9][0-9]*)\z/ )
        {
            _refuse( 422, 'invalid_parameter', 'key has invalid integer type' );
        }
        return;
    }
    if ( $type eq 'uuid' ) {
        if (   ref($val)
            || !defined($val)
            || "$val" !~
            /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/ )
        {
            _refuse( 422, 'invalid_parameter', 'key has invalid uuid type' );
        }
        return;
    }
    if ( $type eq 'boolean' ) {
        _refuse( 422, 'invalid_parameter', 'key has invalid boolean type' )
          unless Selecto::Domain::V3::Decode::is_bool($val);
        return;
    }
    if (  !defined($val)
        || ref($val)
        || Selecto::Domain::V3::Decode::is_number($val) )
    {
        _refuse( 422, 'invalid_parameter', 'key has invalid string type' );
    }
}

sub _entry {
    my ( $input, $path ) = @_;
    for my $step ( split /\./, $path ) {
        return undef
          unless ref($input) eq 'HASH' && ref( $input->{item} ) eq 'HASH';
        $input =
          ref( $input->{item}{$step} ) eq 'HASH'
          ? $input->{item}{$step}
          : undef;
    }
    return $input;
}

sub _resolve_place {
    my ( $d, $v3, $ask, $caller ) = @_;
    my $for  = ref( $ask->{for} ) eq 'HASH'  ? $ask->{for}  : {};
    my $with = ref( $ask->{with} ) eq 'HASH' ? $ask->{with} : {};

    if ( defined $for->{column} && length $for->{column} ) {
        return _resolve_column_place( $d, $v3, $caller, 'source', '',
            $for->{column}, 1 );
    }

    my $act_name = _str( $for->{action} );
    my $actions  = ref( $v3->{actions} ) eq 'HASH' ? $v3->{actions} : {};
    my $action =
      ref( $actions->{$act_name} ) eq 'HASH' ? $actions->{$act_name} : undef;
    _refuse( 422, 'invalid_field', 'unknown action' ) unless $action;

    my $check_runs = sub {
        _forbidden()
          if !_may( $caller, $action->{capability} )
          || _is_true( $caller->{read_only} );
    };

    my $raw_in =
      defined( $for->{group_input} )
      ? $for->{group_input}
      : ( $for->{input} // '' );
    my ( $name, $further ) = split /\./, $raw_in, 2;
    $further //= '';

    if ( defined $for->{group_input} ) {
        my $g_inputs =
             ref( $action->{groups} ) eq 'HASH'
          && ref( $action->{groups}{inputs} ) eq 'HASH'
          ? $action->{groups}{inputs}
          : {};
        my $inp =
          ref( $g_inputs->{$name} ) eq 'HASH' ? $g_inputs->{$name} : undef;
        if ( length($further) && $inp ) {
            $inp = _entry( $inp, $further );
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

    my %inputs =
      ref( $action->{inputs} ) eq 'HASH' ? %{ $action->{inputs} } : ();
    my $sets = $action;
    my %selected;

    if ( ref( $action->{cases} ) eq 'ARRAY' && @{ $action->{cases} } ) {
        my $exists = exists $inputs{$name};
        for my $c ( @{ $action->{cases} } ) {
            $exists ||=
              (      ref($c) eq 'HASH'
                  && ref( $c->{inputs} ) eq 'HASH'
                  && exists $c->{inputs}{$name} );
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
                elsif ( ref( $inputs{$in_k} ) eq 'HASH'
                    && exists $inputs{$in_k}{default} )
                {
                    ( $given, $has_given ) = ( $inputs{$in_k}{default}, 1 );
                }
                if ( !$has_given ) {
                    _refuse(
                        422, 'invalid_parameter',
                        "missing required with value $in_k",
                        { needs => [$in_k] }
                    );
                }
                if (   Selecto::Domain::V3::Decode::is_bool($wanted)
                    || Selecto::Domain::V3::Decode::is_bool($given) )
                {
                    $fits = 0 unless _is_true($given) == _is_true($wanted);
                }
                else {
                    $fits = 0
                      unless defined($given)
                      && defined($wanted)
                      && "$given" eq "$wanted";
                }
            }
            $chosen = $c if $fits;
        }
        if (
            !$chosen
            || (
                !exists( $inputs{$name} )
                && !(
                    ref( $chosen->{inputs} ) eq 'HASH'
                    && exists $chosen->{inputs}{$name}
                )
            )
          )
        {
            _refuse( 422, 'invalid_parameter',
                'with values do not select a valid case for this input' );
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
        if ( my $item = _entry( $inp, $further ) ) {
            return {
                table    => '',
                path     => '',
                columns  => [],
                input    => $item,
                action   => $action,
                given    => {},
                sources  => {},
                selected => \%selected,
            };
        }
        if ( ref( $action->{collection_patches} ) eq 'HASH' ) {
            for my $pk ( sort keys %{ $action->{collection_patches} } ) {
                my $patch = $action->{collection_patches}{$pk};
                if ( ref($patch) eq 'HASH'
                    && ( $patch->{from_input} // '' ) eq $name )
                {
                    my $sub_place =
                      _resolve_column_place( $d, $v3, $caller, 'source', '',
                        "$patch->{target}.$further", 0 );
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
            if (   ref($val) eq 'ARRAY'
                && @$val == 2
                && !ref( $val->[0] )
                && $val->[0] eq 'input' )
            {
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
    my %both_update = (
        %{ ref( $action->{update} ) eq 'HASH' ? $action->{update} : {} },
        %{ ref( $sets->{update} ) eq 'HASH'   ? $sets->{update}   : {} },
    );
    return {
        table    => 'source',
        path     => '',
        columns  => [ sort @cols ],
        input    => $inp,
        action   => $action,
        sets     => { update => \%both_update },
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
        my $a =
             ref( $tbl->{associations} ) eq 'HASH'
          && ref( $tbl->{associations}{$first} ) eq 'HASH'
          ? $tbl->{associations}{$first}
          : undef;
        if ( $caller->{for_filter} ) {
            _refuse( 422, 'invalid_field',
                'unknown association in column path' )
              unless $a;
            _forbidden() if _is_true( $a->{hidden} );
        }
        else {
            _refuse( 422, 'invalid_field',
                'unknown association in column path' )
              unless $a && _is_true( $a->{owned} );
            _forbidden() unless defined $a->{write};
        }
        my $to_id = $d->_leads_to( $tbl_id, $first );
        return _resolve_column_place( $d, $v3, $caller, $to_id, "$path$first.",
            $rest, $check_writes );
    }
    my $col =
         ref( $tbl->{columns} ) eq 'HASH'
      && ref( $tbl->{columns}{$name} ) eq 'HASH'
      ? $tbl->{columns}{$name}
      : undef;
    _refuse( 422, 'invalid_field', 'unknown column' ) unless $col;
    if ($check_writes) {
        if ( $caller->{for_filter} ) {
            my $hidden_paths =
              ref( $v3->{hidden_paths} ) eq 'ARRAY' ? $v3->{hidden_paths} : [];
            my $full_path = "$path$name";
            if (
                   _is_true( $col->{hidden} )
                || _is_true( $col->{write_only} )
                || ( exists( $col->{filterable} )
                    && !_is_true( $col->{filterable} ) )
                || ( grep { defined($_) && !ref($_) && "$_" eq $full_path }
                    @$hidden_paths )
                || !_may( $caller, $col->{capability} )
              )
            {
                _forbidden();
            }
        }
        elsif ( !defined( $col->{write} )
            || ref( $v3->{writes} ) ne 'HASH'
            || _is_true( $caller->{read_only} )
            || !_may( $caller, $col->{capability} ) )
        {
            _forbidden();
        }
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
    my ( $d, $v3, $ask, $caller, $p, $domain ) = @_;
    my $with   = ref( $ask->{with} ) eq 'HASH' ? $ask->{with} : {};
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
                    push @limits,
                      { filter => $f, way => { column => '', path => '' } };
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
            my $a     = $g->{association};
            my $to_id = $d->_leads_to( $p->{table}, $g->{name} );
            my $kp =
              $d->_key_part( ref( $a->{on} ) eq 'HASH' ? $a->{on} : undef,
                $to_id );
            next unless $kp && keys(%$kp) == 1 && exists $kp->{$cname};
            push @ways, { %$g, to_id => $to_id };
        }

        my $several = @ways > 1 ? 1 : 0;
        if ($several) {
            my @fits;
            for my $w (@ways) {
                my $chosen = 1;
                for my $f ( @{ $w->{association}{where} // [] } ) {
                    next
                      unless ref($f) eq 'ARRAY'
                      && @$f == 3
                      && ( $f->[0] // '' ) eq 'eq';
                    my $opnd = $f->[2];
                    next
                      unless ref($opnd) eq 'ARRAY'
                      && @$opnd == 2
                      && ( $opnd->[0] // '' ) eq 'this';
                    my $this_col = "$opnd->[1]";
                    my ( $given, $has_given );
                    if ( exists $p->{given}{$this_col} ) {
                        ( $given, $has_given ) = ( $p->{given}{$this_col}, 1 );
                    }
                    elsif ( exists $p->{sources}{$this_col} ) {
                        my $from = $p->{sources}{$this_col};
                        $needed{$from} = 1;
                        if ( !exists $with->{$from} ) {
                            _refuse(
                                422, 'invalid_parameter',
                                "missing required with value $from",
                                { needs => [$from] }
                            );
                        }
                        $given     = $with->{$from};
                        $has_given = 1;
                        my $ct = $d->_column_type( $p->{table}, $this_col )
                          // '';
                        if (
                            $ct eq 'string'
                            && (  !defined($given)
                                || ref($given)
                                || Selecto::Domain::V3::Decode::is_number(
                                    $given) )
                          )
                        {
                            _refuse( 422, 'invalid_parameter',
                                "with value $from must be a string" );
                        }
                    }
                    else {
                        _forbidden();
                    }

                    my $tgt_tbl   = $d->{tables}{ $w->{to_id} };
                    my $other_col = $tgt_tbl->{columns}{ $f->[1] };
                    my $comp =
                      ref($other_col) eq 'HASH'
                      ? $other_col->{computed}
                      : undef;
                    my $expr =
                      ref($comp) eq 'HASH' ? $comp->{expression} : undef;
                    _forbidden()
                      unless ref($expr) eq 'ARRAY'
                      && @$expr == 2
                      && ( $expr->[0] // '' ) eq 'literal';
                    $chosen = 0
                      unless defined( $expr->[1] )
                      && defined($given)
                      && "$expr->[1]" eq "$given";
                }
                push @fits, $w if $chosen;
            }
            _refuse( 422, 'invalid_parameter',
                'with values do not uniquely select a target table' )
              unless @fits == 1;
            @ways = @fits;
        }

        for my $w (@ways) {
            $target = $w->{to_id};
            my @w_where = @{ $w->{association}{where} // [] };
            if ($several) {
                @w_where = grep {
                    !(     ref($_) eq 'ARRAY'
                        && @$_ >= 3
                        && ( $_->[0] // '' ) eq 'eq'
                        && ref( $_->[2] ) eq 'ARRAY'
                        && @{ $_->[2] } == 2
                        && ( $_->[2][0] // '' ) eq 'this' )
                } @w_where;
            }
            my $needs_this = 0;
            for my $wf (@w_where) {
                Selecto::Domain::V3::Check::_walk_filter(
                    $wf,
                    sub { },
                    sub {
                        my ($kind) = @_;
                        $needs_this = 1 if defined($kind) && $kind eq 'this';
                    },
                    sub { }
                );
            }
            push @all_ways,
              {
                column => "$p->{path}$cname",
                path   => "$p->{path}$w->{name}.",
                where  => \@w_where,
                needs  => $needs_this,
              };
        }
        if ( !@ways ) {
            push @all_ways,
              {
                column => "$p->{path}$cname",
                path   => '',
                where  => [],
                needs  => 0
              };
        }
    }

    # Check unneeded `with` keys
    my @extra = sort grep { !$needed{$_} } keys %$with;
    if (@extra) {
        _refuse(
            422, 'invalid_parameter',
            'unneeded values in with',
            { unneeded => \@extra }
        );
    }

    if ( ref( $p->{input} ) eq 'HASH' && defined $p->{input}{lookup_source} ) {
        _refuse( 501, 'operation_unsupported',
            'host lookup_source is not served by core lookup' );
    }

    _forbidden() unless length $target;

# Domain required_filters that speak of these rows alone (unless lifted by may_leave)
    my $leaves =
      $p->{action}
      ? (
        ref( $p->{action}{may_leave} ) eq 'ARRAY'
        ? $p->{action}{may_leave}
        : []
      )
      : (
        ref( $v3->{writes} ) eq 'HASH'
          && ref( $v3->{writes}{update} ) eq 'HASH'
          && ref( $v3->{writes}{update}{may_leave} ) eq 'ARRAY'
        ? $v3->{writes}{update}{may_leave}
        : []
      );
    my $sets = { source => [ @{ $p->{columns} // [] } ] };
    if ( !$p->{action} ) {
        if ( $p->{table} ne 'source' ) {
            $sets = { $p->{table} => [ @{ $p->{columns} // [] } ] };
        }
    }
    elsif ( ref( $p->{sets} ) eq 'HASH' && ref( $p->{sets}{update} ) eq 'HASH' )
    {
        $sets->{source} = [ sort keys %{ $p->{sets}{update} } ];
    }

    for my $f (
        @{ Selecto::Domain::V3::Check::_apart( $v3->{required_filters} ) } )
    {
        my ( $way, $fits ) = _alone( $d, $f, \@all_ways );
        push @limits, { filter => $f, way => $way }
          if $fits && !$d->_lifted( $f, $leaves, $sets );
    }

    # A domain-level host predicate cannot supply a missing scope.
    # Require the searched table's scopes before translating this filter.
    if ( _has_host_filter($domain) ) {
        for my $scope ( sort keys %{ $d->_scopes($target) } ) {
            _refuse( 403, 'missing_tenant_scope', 'scope is required' )
              unless defined _scope_val( $caller, $scope );
        }
        _with_host_filter( $domain, $caller );
    }

    # Caller warrant filters (no may_leave lifts them!)
    for my $f ( @{ Selecto::Domain::V3::Check::_apart( $caller->{filters} ) } )
    {
        my ( $way, $fits ) = _alone( $d, $f, \@all_ways );
        if ($fits) {
            push @limits, { filter => $f, way => $way };
        }
        else {
            my @flds    = _filter_fields($f);
            my $touches = 0;
            for my $fld (@flds) {
                if ( grep { $_->{column} eq $fld } @all_ways ) {
                    $touches = 1;
                    last;
                }
                if (
                    _passes(
                        $d, Selecto::Domain::V3::Check::_way_to($fld),
                        $target
                    )
                  )
                {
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

sub _passes {
    my ( $d, $path, $target ) = @_;
    my $target_tbl = $d->{tables}{$target}{source_table};
    return _same_table( $d->{tables}{source}{source_table}, $target_tbl )
      if !defined($path) || $path eq '';
    my $id = 'source';
    for my $step ( split /\./, $path ) {
        next if $step eq '';
        $id = $d->_leads_to( $id, $step );
        return 0 if $id eq '';
        return 1 if _same_table( $d->{tables}{$id}{source_table}, $target_tbl );
    }
    return 0;
}

sub _filter_fields {
    my ($f) = @_;
    return () unless defined $f;
    my @out;
    my $add = sub { push @out, $_[0] };
    Selecto::Domain::V3::Check::_walk_filter(
        $f, $add,
        sub {
            my ( $kind, $name ) = @_;
            $add->($name) if defined($kind) && $kind eq 'field';
        },
        sub {
            my ( $path, $inner ) = @_;
            $add->("$path.");
            if ( defined $inner ) {
                for my $sub_f ( _filter_fields($inner) ) {
                    $add->("$path.$sub_f");
                }
            }
        },
    );
    return @out;
}

sub _reads_tables {
    my ( $d, $id, $filter ) = @_;
    my @found;
    for my $fld ( _filter_fields($filter) ) {
        my $at  = $id;
        my $way = Selecto::Domain::V3::Check::_way_to($fld);
        for my $step ( split /\./, $way ) {
            next if $step eq '';
            my $a     = $d->{tables}{$at}{associations}{$step};
            my $where = ref($a) eq 'HASH'
              && ref( $a->{where} ) eq 'ARRAY' ? $a->{where} : [];
            $at = $d->_leads_to( $at, $step );
            last if $at eq '';
            push @found, $at;
            for my $wf (@$where) {
                push @found, @{ _reads_tables( $d, $at, $wf ) };
            }
        }
    }
    return \@found;
}

sub _alone {
    my ( $d, $filter, $all_ways ) = @_;
    for my $w (@$all_ways) {
        next if index( $w->{column}, '.' ) >= 0;
        my $fits     = 1;
        my $field_cb = sub {
            my ($fld) = @_;
            my $behind =
                 length( $w->{path} )
              && !$w->{needs}
              && index( $fld, $w->{path} ) == 0;
            if ($behind) {
                my $id   = $d->_end( 'source', $w->{path} );
                my $rest = Selecto::Domain::V3::Check::_way_to(
                    substr( $fld, length( $w->{path} ) ) );
                for my $step ( split /\./, $rest ) {
                    next if $step eq '';
                    my $a = $d->{tables}{$id}{associations}{$step};
                    $behind = 0
                      if ref($a) eq 'HASH'
                      && ( $a->{cardinality} // '' ) eq 'many';
                    $id = $d->_end( $id, $step );
                }
            }
            $fits &&= ( $fld eq $w->{column} || $behind ) ? 1 : 0;
        };
        Selecto::Domain::V3::Check::_walk_filter(
            $filter,
            $field_cb,
            sub {
                my ( $kind, $name ) = @_;
                $field_cb->($name) if defined($kind) && $kind eq 'field';
            },
            sub {
                my ($epath) = @_;
                $fits &&=
                  (      length( $w->{path} )
                      && !$w->{needs}
                      && index( "$epath.", $w->{path} ) == 0 ) ? 1 : 0;
            },
        );
        return ( $w, 1 ) if $fits;
    }
    return ( undef, 0 );
}

sub _bind_scalar {
    my ( $adapter, $val, $params ) = @_;
    if ( Selecto::Domain::V3::Decode::is_bool($val) ) {
        my $b = $$val ? 1 : 0;
        if ( $adapter->isa('Selecto::PostgreSQL') ) {
            push @$params, $b ? JSON::PP::true : JSON::PP::false;
        }
        else {
            push @$params, $b;
        }
    }
    else {
        push @$params, $val;
    }
    return _marker( $adapter, $params );
}

# What stands for the last value of @$params. An adapter that numbers its
# placeholders ("$1") says which value it means. With a plain "?" the order of
# the text decides, and only the finished text has it: the conditions of a
# second join are compiled after those of WHERE, and stand before them. Until
# then a marker stands for the value, and _place_values puts the "?".
sub _marker {
    my ( $adapter, $params ) = @_;
    my $placeholder = $adapter->placeholder( scalar @$params );
    return $placeholder eq '?' ? "\x01$#{$params}\x01" : $placeholder;
}

# The finished SQL as the database takes it, and its values in that order.
sub _place_values {
    my ( $adapter, $sql, $params ) = @_;
    return ( $sql, @$params ) if $adapter->placeholder(1) ne '?';
    my @placed;
    $sql =~ s{("[^"]*"|`[^`]*`|\x01(?:([0-9]+)\x01)?)}{
        my ( $part, $number ) = ( $1, $2 );
        if ( defined($number) && $number < @$params ) {
            push @placed, $params->[$number];
            $part = '?';
        }
        elsif ( index( $part, "\x01" ) >= 0 ) {
            Selecto::Error->throw( 'invalid_query',
                'statement has an unknown value or a control character' );
        }
        $part;
    }gex;
    return ( $sql, @placed );
}

sub _truth_sql {
    my ($cond) = @_;
    return "(CASE WHEN ($cond) THEN 1 ELSE 0 END = 1)";
}

sub _compile_way_guards {
    my ( $adapter, $d, $caller, $table_id, $alias, $way, $params, $seq_ref ) =
      @_;
    my @guards;
    my $empty = { column => '', path => '', where => [] };
    for my $wf ( @{ $way->{where} // [] } ) {
        my $sql = _compile_filter_node(
            $adapter, $d,     $caller, $wf,     $table_id,
            $alias,   $empty, '',      $params, $seq_ref
        );
        push @guards, _truth_sql($sql) if defined($sql) && length($sql);
    }
    return @guards;
}

sub _compile_field_ref {
    my (
        $adapter, $d,   $caller,  $fld,    $table_id,
        $alias,   $way, $key_col, $params, $seq_ref
    ) = @_;
    if (   defined( $way->{column} )
        && $way->{column} ne ''
        && $fld eq $way->{column} )
    {
        return $adapter->_qualified( $alias, $key_col );
    }
    my $way_path = $way->{path} // '';
    my $rel      = $fld;
    if ( $way_path ne '' && index( $rel, $way_path ) == 0 ) {
        $rel = substr( $rel, length($way_path) );
    }

    my @way_guards =
      $way_path ne ''
      ? _compile_way_guards( $adapter, $d, $caller, $table_id, $alias, $way,
        $params, $seq_ref )
      : ();

    if ( index( $rel, '.' ) < 0 ) {
        my $col_sql;
        my $cmeta = $d->{tables}{$table_id}{columns}{$rel};
        if (   $way_path eq ''
            && ref($cmeta) eq 'HASH'
            && ref( $cmeta->{computed} ) eq 'HASH'
            && ( $cmeta->{computed}{kind} // '' ) eq 'predicate' )
        {
            my $empty = { column => '', path => '', where => [] };
            my $pred =
              _compile_filter_node( $adapter, $d, $caller,
                $cmeta->{computed}{expression},
                $table_id, $alias, $empty, '', $params, $seq_ref );
            my ( $t_lit, $f_lit ) =
              $adapter->isa('Selecto::PostgreSQL')
              ? ( 'TRUE', 'FALSE' )
              : ( '1', '0' );
            $col_sql =
"(CASE WHEN ($pred) THEN $t_lit WHEN NOT ($pred) THEN $f_lit ELSE NULL END)";
        }
        else {
            $col_sql = $adapter->_qualified( $alias, $rel );
        }
        if (@way_guards) {
            return
                '(CASE WHEN ('
              . join( ' AND ', @way_guards )
              . ") THEN $col_sql ELSE NULL END)";
        }
        return $col_sql;
    }

 # Multi-hop scalar path (all cardinality: "one") via correlated scalar subquery
    my @parts = split /\./, $rel;
    my $leaf  = pop @parts;
    my $empty = { column => '', path => '', where => [] };

    my $cur_tbl   = $table_id;
    my $cur_alias = $alias;
    my @from_parts;
    my @where_parts = @way_guards;
    my $first_step  = 1;

    for my $step (@parts) {
        my $a        = $d->{tables}{$cur_tbl}{associations}{$step};
        my $next_tbl = $d->_leads_to( $cur_tbl, $step );
        my $next_al  = '__ls' . ( ++$$seq_ref );
        my $rel_sql  = $adapter->_relation_sql( undef,
            $d->{tables}{$next_tbl}{source_table} );

        my @conds;
        my $on = ref( $a->{on} ) eq 'HASH' ? $a->{on} : {};
        for my $here ( sort keys %$on ) {
            push @conds,
              $adapter->_qualified( $cur_alias, $here ) . ' = '
              . $adapter->_qualified( $next_al, $on->{$here} );
        }
        my $nscopes = $d->_scopes($next_tbl);
        for my $sc ( sort keys %$nscopes ) {
            my $ph =
              _bind_scalar( $adapter, _scope_val( $caller, $sc ), $params );
            push @conds,
              $adapter->_qualified( $next_al, $nscopes->{$sc} ) . " = $ph";
        }
        for my $wf ( @{ $a->{where} // [] } ) {
            my $wsql = _compile_filter_node(
                $adapter, $d,     $caller, $wf,     $next_tbl,
                $next_al, $empty, '',      $params, $seq_ref
            );
            push @conds, _truth_sql($wsql) if defined($wsql) && length($wsql);
        }

        if ($first_step) {
            push @from_parts,  "$rel_sql AS " . $adapter->_sql_name($next_al);
            push @where_parts, @conds;
            $first_step = 0;
        }
        else {
            push @from_parts,
                "INNER JOIN $rel_sql AS "
              . $adapter->_sql_name($next_al) . ' ON '
              . join( ' AND ', @conds );
        }
        $cur_tbl   = $next_tbl;
        $cur_alias = $next_al;
    }

    my $leaf_sql = _compile_field_ref(
        $adapter,   $d,     $caller, $leaf,   $cur_tbl,
        $cur_alias, $empty, '',      $params, $seq_ref
    );
    my $sub = "SELECT $leaf_sql FROM " . join( ' ', @from_parts );
    $sub .= ' WHERE ' . join( ' AND ', @where_parts ) if @where_parts;
    $sub .= ' LIMIT 1';
    return "($sub)";
}

sub _compile_exists_chain {
    my (
        $adapter, $d,     $caller, $cur_tbl, $cur_alias,
        $steps,   $inner, $params, $seq_ref
    ) = @_;
    my @rest     = @$steps;
    my $step     = shift @rest;
    my $a        = $d->{tables}{$cur_tbl}{associations}{$step};
    my $next_tbl = $d->_leads_to( $cur_tbl, $step );
    my $next_al  = '__lx' . ( ++$$seq_ref );
    my $rel_sql =
      $adapter->_relation_sql( undef, $d->{tables}{$next_tbl}{source_table} );
    my $empty = { column => '', path => '', where => [] };

    my @conds;
    my $on = ref( $a->{on} ) eq 'HASH' ? $a->{on} : {};
    for my $here ( sort keys %$on ) {
        push @conds,
          $adapter->_qualified( $cur_alias, $here ) . ' = '
          . $adapter->_qualified( $next_al, $on->{$here} );
    }
    my $nscopes = $d->_scopes($next_tbl);
    for my $sc ( sort keys %$nscopes ) {
        my $ph = _bind_scalar( $adapter, _scope_val( $caller, $sc ), $params );
        push @conds,
          $adapter->_qualified( $next_al, $nscopes->{$sc} ) . " = $ph";
    }
    for my $wf ( @{ $a->{where} // [] } ) {
        my $wsql = _compile_filter_node(
            $adapter, $d,     $caller, $wf,     $next_tbl,
            $next_al, $empty, '',      $params, $seq_ref
        );
        push @conds, _truth_sql($wsql) if defined($wsql) && length($wsql);
    }

    if (@rest) {
        push @conds,
          _compile_exists_chain(
            $adapter, $d,     $caller, $next_tbl, $next_al,
            \@rest,   $inner, $params, $seq_ref
          );
    }
    elsif ( defined $inner ) {
        my $isql = _compile_filter_node(
            $adapter, $d,     $caller, $inner,  $next_tbl,
            $next_al, $empty, '',      $params, $seq_ref
        );
        push @conds, _truth_sql($isql) if defined($isql) && length($isql);
    }

    my $sql =
      "EXISTS (SELECT 1 FROM $rel_sql AS " . $adapter->_sql_name($next_al);
    $sql .= ' WHERE ' . join( ' AND ', @conds ) if @conds;
    $sql .= ')';
    return $sql;
}

sub _compile_filter_node {
    my (
        $adapter, $d,   $caller,  $node,   $table_id,
        $alias,   $way, $key_col, $params, $seq_ref
    ) = @_;
    return '1=1' unless ref($node) eq 'ARRAY' && @$node;
    my $op = $node->[0] // '';

    if ( $op eq 'and' || $op eq 'or' ) {
        my $items =
             @$node == 2
          && ref( $node->[1] ) eq 'ARRAY'
          && ( !@{ $node->[1] } || ref( $node->[1][0] ) eq 'ARRAY' )
          ? $node->[1]
          : [ @$node[ 1 .. $#$node ] ];
        return $op eq 'and' ? '1=1' : '1=0' unless @$items;
        my $joiner = $op eq 'and' ? ' AND ' : ' OR ';
        return '(' . join(
            $joiner,
            map {
                _compile_filter_node(
                    $adapter, $d,   $caller,  $_,      $table_id,
                    $alias,   $way, $key_col, $params, $seq_ref
                )
            } @$items
        ) . ')';
    }
    if ( $op eq 'not' ) {
        return '(NOT ('
          . _compile_filter_node(
            $adapter, $d,   $caller,  $node->[1], $table_id,
            $alias,   $way, $key_col, $params,    $seq_ref
          ) . '))';
    }
    if ( $op eq 'exists' ) {
        my $epath    = $node->[1] // '';
        my $inner    = @$node > 2 ? $node->[2] : undef;
        my $way_path = $way->{path} // '';
        my $rel      = "$epath.";
        if ( $way_path ne '' && index( $rel, $way_path ) == 0 ) {
            $rel = substr( $rel, length($way_path) );
        }
        $rel =~ s/\.\z//;

        my @guards =
          $way_path ne ''
          ? _compile_way_guards( $adapter, $d, $caller, $table_id, $alias,
            $way, $params, $seq_ref )
          : ();
        my $empty = { column => '', path => '', where => [] };

        if ( $rel eq '' ) {
            my @conds = @guards;
            if ( defined $inner ) {
                my $isql = _compile_filter_node(
                    $adapter, $d,     $caller, $inner,  $table_id,
                    $alias,   $empty, '',      $params, $seq_ref
                );
                push @conds, _truth_sql($isql)
                  if defined($isql) && length($isql);
            }
            return @conds ? '(' . join( ' AND ', @conds ) . ')' : '(1=1)';
        }
        my @steps = grep { length } split /\./, $rel;
        my $ex    = _compile_exists_chain(
            $adapter, $d,     $caller, $table_id, $alias,
            \@steps,  $inner, $params, $seq_ref
        );
        return @guards ? '(' . join( ' AND ', @guards, $ex ) . ')' : $ex;
    }

    my $lhs = _compile_field_ref(
        $adapter, $d,   $caller,  $node->[1], $table_id,
        $alias,   $way, $key_col, $params,    $seq_ref
    );
    return "($lhs IS NULL)"     if $op eq 'is_null';
    return "($lhs IS NOT NULL)" if $op eq 'not_null';

    if ( $op eq 'in' || $op eq 'not_in' ) {
        my $vals = ref( $node->[2] ) eq 'ARRAY' ? $node->[2] : [];
        return $op eq 'in' ? '(1=0)' : '(1=1)' unless @$vals;
        my @phs = map { _bind_scalar( $adapter, $_, $params ) } @$vals;
        my $kw  = $op eq 'in' ? 'IN' : 'NOT IN';
        return "($lhs $kw (" . join( ', ', @phs ) . '))';
    }

    my %cmp_ops = (
        eq  => '=',
        ne  => '<>',
        lt  => '<',
        lte => '<=',
        gt  => '>',
        gte => '>='
    );
    if ( my $sql_op = $cmp_ops{$op} ) {
        my $rhs_raw = $node->[2];
        my $rhs;
        if (   ref($rhs_raw) eq 'ARRAY'
            && @$rhs_raw == 2
            && ( $rhs_raw->[0] // '' ) eq 'field' )
        {
            $rhs = _compile_field_ref(
                $adapter,  $d,     $caller, $rhs_raw->[1],
                $table_id, $alias, $way,    $key_col,
                $params,   $seq_ref
            );
        }
        else {
            $rhs = _bind_scalar( $adapter, $rhs_raw, $params );
        }
        return "($lhs $sql_op $rhs)";
    }

    if ( $op eq 'text_contains_ci' || $op eq 'ilike' || $op eq 'like' ) {
        my $val = defined( $node->[2] ) ? "$node->[2]" : '';
        if ( $op eq 'text_contains_ci' ) {
            $val =~ s/([!%_])/'!' . $1/ge;
            $val = '%' . $val . '%';
        }
        my $ph = _bind_scalar( $adapter, $val, $params );
        return $adapter->_like_sql( $lhs, $ph, $op eq 'like' ? 0 : 1 );
    }

    Selecto::Error->throw( 'unsupported_feature',
        "unsupported lookup filter operator $op" );
}

sub _compile_limit_filter {
    my (
        $adapter, $d,       $caller, $lim, $table_id,
        $alias,   $key_col, $params, $seq_ref
    ) = @_;
    return _compile_filter_node(
        $adapter,  $d,     $caller,           $lim->{filter},
        $table_id, $alias, $lim->{way} // {}, $key_col,
        $params,   $seq_ref
    );
}

1;
