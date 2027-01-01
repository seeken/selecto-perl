package Selecto::DuckDB;

use Selecto::DieScope ();
use Mojo::Base 'Selecto::SQL';
use DBI                       qw(SQL_VARCHAR);
use JSON::PP                  ();
use Scalar::Util              qw(blessed refaddr);
use Selecto::Error            ();
use Selecto::Expression       ();
use Selecto::Identifier       ();
use Selecto::QueryEnforcement ();

# DuckDB fetches an extension that a statement needs from the network by itself. Here
# only an extension that is installed serves, unless the host keeps the downloads.
has extension_downloads => 0;

sub _stop_extension_downloads {
    my ($self) = @_;
    return if $self->extension_downloads;
    my $dbh = $self->dbh;
    return unless eval { $dbh->isa('DBI::db') };
    return if $dbh->{private_selecto_no_extension_downloads};
    local $dbh->{PrintError} = 0;
    my $off =
      eval { defined $dbh->do('SET autoinstall_known_extensions = false'); };
    if ( !$off ) {
        my $error = $@;
        die $error if defined blessed($error);

        # A locked configuration cannot be changed, but may be off already.
        my ($on) = eval {
            $dbh->selectrow_array(
q{SELECT CAST(current_setting('autoinstall_known_extensions') AS VARCHAR)}
            );
        };
        my $failed = $@;
        die $failed if defined blessed($failed);

       # The statement itself says so in a failed transaction, and runs nothing.
        return if "$failed" =~ /Current transaction is aborted/;
        Selecto::Error->throw(
            'invalid_connection',
            "DuckDB's automatic download of extensions could not be turned off",
            { setting => 'autoinstall_known_extensions' }
        ) unless defined($on) && lc("$on") eq 'false';
    }
    $dbh->{private_selecto_no_extension_downloads} = 1;
    return;
}

sub read_timezones { return 'iana'; }

sub name                       { return 'duckdb'; }
sub dialect                    { return __PACKAGE__; }
sub _reuses_parameter_identity { return 1; }

# DuckDB parallelises grouping sets natively, so SPA rollups keep GROUP BY ROLLUP.
sub prefers_additive_rollup { return 0; }

sub placeholder {
    my ( $self, $index ) = @_;
    Selecto::Error->throw( 'invalid_query',
        'placeholder index must be positive' )
      unless defined($index) && "$index" =~ /\A[1-9]\d*\z/;
    return '$' . int($index);
}

# Plain names are written bare; see Selecto::SQL::_name_speller.
*_sql_name = Selecto::SQL::_name_speller( \&Selecto::SQL::quote_identifier, 1 );

sub _renumber_placeholders {
    my ( $self, $sql, $offset ) = @_;
    return $self->_renumber_dollar_placeholders( $sql, $offset );
}

sub normalize_type {
    my ( $self, $name ) = @_;
    return {
        integer   => 'integer',
        bigint    => 'integer',
        decimal   => 'decimal',
        date      => 'date',
        timestamp => 'naive_datetime',
    }->{ lc "$name" } // 'unknown';
}

# DuckDB: "Non-inner join on correlated columns not supported".
sub _joins_outer_columns { return 0; }

sub _days_between_sql {
    my ( $self, $start, $end ) = @_;
    return "date_diff('day', CAST($start AS DATE), CAST($end AS DATE))";
}

sub supports {
    return Selecto::DieScope::selecto( \&supports,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $feature ) = @_;
    return
         "$feature" eq 'transactions'
      || "$feature" eq 'returning'
      || "$feature" eq 'rollup'
      || "$feature" eq 'set_operations'
      || "$feature" eq 'cube'
      || "$feature" eq 'grouping_sets'
      || "$feature" eq 'window_functions'
      || "$feature" eq 'cte'
      || "$feature" eq 'recursive_cte'
      || "$feature" eq 'stream'
      || "$feature" eq 'value_expressions'
      || "$feature" eq 'json_text'
      || "$feature" eq 'json_exists'
      || "$feature" eq 'date_trunc'
      || "$feature" eq 'statistical_aggregates'
      || "$feature" eq 'quantified_comparison'
      || "$feature" eq 'set_operations_all'
      || "$feature" eq 'right_join'
      || "$feature" eq 'full_join' ? 1 : 0;
}

# Value expressions cast to fixed targets; bare DECIMAL would round to three
# places, so computed decimals use a wide fixed scale.
sub _value_type_sql {
    my ( $self, $type ) = @_;
    return 'DECIMAL(38, 10)' if lc("$type") eq 'decimal';
    return $self->SUPER::_value_type_sql($type);
}

sub _compile_json_text {
    my ( $self, $field_sql, $segments, $params ) = @_;

    # At most one reading of the path finds a value.
    my @texts = map {
        push @$params, $_->[0];
        "JSON_EXTRACT_STRING($field_sql, "
          . $self->placeholder( scalar @$params ) . ')'
    } $self->_json_path_readings($segments);
    return @texts > 1 ? 'COALESCE(' . join( ', ', @texts ) . ')' : $texts[0];
}

sub _compile_json_exists {
    my ( $self, $field_sql, $segments, $params ) = @_;
    my @tests = map {
        push @$params, $_->[0];
        "JSON_EXISTS($field_sql, " . $self->placeholder( scalar @$params ) . ')'
    } $self->_json_path_readings($segments);
    return 'COALESCE(' . join( ' OR ', @tests ) . ', FALSE)';
}

# DuckDB truncates to a DATE from day upwards; the result is a timestamp.
sub _date_trunc_sql {
    my ( $self, $unit, $sql ) = @_;
    return "CAST(DATE_TRUNC('$unit', $sql) AS TIMESTAMP)";
}

# Below a day the time since the local start of the unit is subtracted from the
# instant, which keeps the two passes of a repeated hour apart.
sub _date_trunc_instant_sql {
    my ( $self, $unit, $sql, $timezone, $params ) = @_;
    push @$params, $timezone // 'UTC';
    my $zone  = $self->placeholder( scalar @$params );
    my $local = "($sql AT TIME ZONE $zone)";
    my $start = $self->_date_trunc_sql( $unit, $local );
    return $unit =~ /\A(?:second|minute|hour)\z/
      ? "($sql - ($local - $start))"
      : "($start AT TIME ZONE $zone)";
}

# DuckDB subtracts two instants by the calendar of the session's zone, where a day
# always has 24 hours. Elapsed time is the difference of their microseconds.
sub _elapsed_between_sql {
    my ( $self, $start, $end, $divisor ) = @_;
    return "((EPOCH_US($end) - EPOCH_US($start)) / ${divisor}000000.0)";
}

sub _values_cast_types {
    return {
        integer => 'BIGINT',
        int     => 'BIGINT',
        bigint  => 'BIGINT',

        # Bare DECIMAL is DECIMAL(18,3) and would round wider scales.
        decimal        => \&Selecto::SQL::_values_decimal_sql,
        numeric        => \&Selecto::SQL::_values_decimal_sql,
        string         => 'VARCHAR',
        text           => 'VARCHAR',
        boolean        => 'BOOLEAN',
        date           => 'DATE',
        datetime       => 'TIMESTAMP',
        naive_datetime => 'TIMESTAMP',
        utc_datetime   => 'TIMESTAMPTZ',
    };
}

sub write_capabilities {
    return {
        %{ $_[0]->SUPER::write_capabilities },
        returning      => 1,
        generated_keys => 1,
        write_graph    => 1
    };
}

sub _query_transport_sql {
    my ( $self, $statement ) = @_;
    my @columns = @{ $statement->columns };
    my @aliases =
      map { $self->_sql_name( '__selecto_c' . $_ ) } 0 .. $#columns;
    my $source = $self->_sql_name('__selecto_result');

    # Serialize only the final result. Native types must remain intact inside
    # grouping, comparisons, aggregates, CTEs, windows and compound queries.
    # DuckDB's single-source SELECT preserves the input result's row order.
    return 'SELECT ' . join(
        ', ',
        map {
            $self->_transport_value_sql( $source . '.' . $aliases[$_] ) . ' AS '
              . $self->_sql_name( $columns[$_] )
        } 0 .. $#columns
      )
      . ' FROM ('
      . $statement->sql . ') AS '
      . $source . ' ('
      . join( ', ', @aliases ) . ')';
}

sub _transport_value_sql {
    my ( $self, $sql ) = @_;
    my $kind  = 'TYPEOF(' . $sql . ')';
    my $exact = '('
      . $kind
      . q{ LIKE 'TIMESTAMP%' OR }
      . $kind
      . q{ LIKE 'DECIMAL(%' OR }
      . $kind
      . q{ = 'DATE')};

    # Use the server's exact scalar rendering, not DBD::DuckDB's lossy time
    # conversion or host timezone. Other native values keep their DBI types,
    # including strings, blobs, lists and structs. No JSON number conversion.
    return
        'STRUCT_PACK(kind := '
      . $kind
      . ', exact := CASE WHEN '
      . $exact
      . ' THEN CAST('
      . $sql
      . ' AS VARCHAR) ELSE NULL END, native := CASE WHEN '
      . $exact
      . ' THEN NULL ELSE '
      . $sql . ' END)';
}

sub _column_types {
    my ( $self, $sth ) = @_;
    Selecto::Error->throw( 'query_error', 'Invalid DuckDB result metadata' )
      unless defined( $sth->{NUM_OF_FIELDS} )
      && $sth->{NUM_OF_FIELDS} =~ /\A[0-9]+\z/;
    return ('selecto_duckdb_transport_v1') x $sth->{NUM_OF_FIELDS};
}

sub _execute_statement {
    my ( $self, $sth, $params ) = @_;
    for my $index ( 0 .. $#$params ) {
        my $value = $params->[$index];

        # DBD::DuckDB otherwise guesses every numeric-looking scalar as DOUBLE,
        # including exact decimal/integer strings and ordinary text. Let the
        # prepared SQL's native type context convert lossless text instead.
        my $bound =
          ref($value)
          ? $sth->bind_param( $index + 1, $value )
          : $sth->bind_param( $index + 1, $value, SQL_VARCHAR );
        Selecto::Error->throw( 'query_error',
            'DuckDB parameter binding failed' )
          unless defined $bound;
    }
    my $executed = $sth->execute;
    unless ( defined $executed ) {
        my $refusal = $self->_refusal_error( eval { $sth->errstr } );
        die $refusal if $refusal;
        Selecto::Error->throw( 'query_error',
            'DuckDB statement execution failed' );
    }
    return $executed;
}

sub _returning_field_sql {
    my ( $self, $field ) = @_;
    my $identifier = $self->_sql_name($field);
    return $self->_transport_value_sql($identifier) . ' AS ' . $identifier;
}

sub _decode_returning_values {
    my ( $self, $sth, @values ) = @_;
    return map { $self->_decode( $_, 'selecto_duckdb_transport_v1' ) } @values;
}

sub _decode {
    my ( $self, $value, $type ) = @_;
    if ( ( $type // '' ) eq 'selecto_duckdb_transport_v1' ) {
        Selecto::Error->throw( 'query_error',
            'Invalid DuckDB result transport' )
          unless ref($value) eq 'HASH'
          && keys(%$value) == 3
          && exists( $value->{exact} )
          && exists( $value->{native} )
          && defined( $value->{kind} )
          && !ref( $value->{kind} );
        my $kind = $value->{kind};
        if ( $kind =~ /\A(?:TIMESTAMP|DECIMAL\()/ || $kind eq 'DATE' ) {
            Selecto::Error->throw( 'query_error',
                'Invalid DuckDB result transport' )
              if defined( $value->{native} ) || ref( $value->{exact} );
            return undef unless defined $value->{exact};
            my $normalized = "$value->{exact}";
            if ( $kind =~ /\ADECIMAL\(/ ) {
                $normalized =~ s/(\.\d*?)0+\z/$1/;
                $normalized =~ s/\.\z//;
                return $normalized eq '-0' ? '0' : $normalized;
            }
            if ( $kind =~ /\ATIMESTAMP/ ) {
                $normalized =~ s/ /T/;
                $normalized =~ s/(?:\.0+)?(?:\+00(?::00)?|Z)\z//;
            }
            return $normalized;
        }
        Selecto::Error->throw( 'query_error',
            'Invalid DuckDB result transport' )
          if defined( $value->{exact} );
        $value = $value->{native};
        return defined($value) ? ( $value ? 1 : 0 ) : undef
          if $kind eq 'BOOLEAN';
    }
    return $value unless defined($value) && !ref($value);
    if ( !utf8::is_utf8($value) && $value =~ /[\x80-\xFF]/ ) {
        my $decoded = $value;
        utf8::decode($decoded);
        return $decoded;
    }
    return $value;
}

sub _compile_expression {
    my ( $self, $domain, $expression, $params, $selections ) = @_;
    return $self->SUPER::_compile_expression( $domain, $expression, $params,
        $selections )
      unless blessed($expression) && $expression->isa('Selecto::Expression');

    # Below a node of a host-trusted predicate, a referenced computed field
    # compiles its comparisons as host identity too.
    my $host_nodes = $self->{_selecto_host_nodes};
    local $self->{_selecto_in_host} = $self->{_selecto_in_host}
      || ( $host_nodes && $host_nodes->{ refaddr($expression) } ? 1 : 0 );
    my $identity =
      $self->_identity_predicate_sql( $domain, $expression, $params );
    return $identity if defined $identity;
    my $kind      = $expression->kind;
    my $args      = $expression->arguments;
    my %operators = (
        eq  => '=',
        ne  => '<>',
        gt  => '>',
        gte => '>=',
        lt  => '<',
        lte => '<='
    );

    if (
        exists( $operators{$kind} )
        && (   $self->_numeric_field( $domain, $args->[0] )
            || $self->_numeric_field( $domain, $args->[1] ) )
      )
    {
        return
            $self->_numeric_operand( $domain, $args->[0], $params ) . ' '
          . $operators{$kind} . ' '
          . $self->_numeric_operand( $domain, $args->[1], $params );
    }
    if ( $kind eq 'between' && $self->_numeric_field( $domain, $args->[0] ) ) {
        return
            $self->_compile_expression( $domain, $args->[0], $params )
          . ' BETWEEN '
          . $self->_numeric_operand( $domain, $args->[1], $params ) . ' AND '
          . $self->_numeric_operand( $domain, $args->[2], $params );
    }
    if ( $kind eq 'in' && $self->_numeric_field( $domain, $args->[0] ) ) {
        Selecto::Error->throw( 'invalid_query',
            'IN requires at least one value' )
          unless ref( $args->[1] ) eq 'ARRAY' && @{ $args->[1] };
        return
          $self->_compile_expression( $domain, $args->[0], $params ) . ' IN ('
          . join( ', ',
            map { $self->_numeric_parameter( $_, $params ) } @{ $args->[1] } )
          . ')';
    }
    return $self->SUPER::_compile_expression( $domain, $expression, $params,
        $selections );
}

# ---- Tenant, trusted and host-scope identity ---------------------------------
#
# DuckDB compares VARCHAR under the column's or the session's collation
# (COLLATE NOCASE, SET default_collation), casts a bound text value to a
# numeric column's type with rounding ('1.4' and '1e0' equal INTEGER 1,
# '1.005' equals DECIMAL(18,2) 1.01) and converts DECIMAL to DOUBLE through
# the wrong neighbour. None of that may decide who sees a row. A column that
# decides tenant, trusted or host-scope identity (the engine tenant, the
# writes.scope tenant, tenant-pin required conjuncts, the host's scope and
# trusted predicates, association and bridge where pins, scope keys, tenant
# pairs and member correlations) must therefore have one of these catalog
# types, read from the statement itself (typeof), so the check binds the
# relation and column exactly as the statement does:
#   - an integer type (TINYINT .. HUGEINT, UTINYINT .. UHUGEINT), compared by
#     exact value with a canonical integer literal only ('01' and '+1' as
#     PostgreSQL reads them; '1.0', '1e0' and '1.4' are refused);
#   - VARCHAR, compared by its UTF-8 bytes (encode), which no collation
#     touches;
#   - UUID, by value;
#   - BOOLEAN, with a boolean literal only.
# Any other type (DECIMAL, DOUBLE, REAL, DATE, TIMESTAMP, BLOB, ENUM, ...)
# raises in the statement and is refused with query_rule_not_evaluable,
# reason identity_column_type. Every form is exact under NOT as well (<>,
# NOT IN), unlike a text image of a number.
#
# Ranges (<, <=, >, >=, BETWEEN) in that scope are not identity compares
# but must be exact: a VARCHAR column by its bytes, an integer or DECIMAL
# (scale up to 18) column by exact value with a plain decimal literal, a
# column of a declared temporal or boolean type by its own cast (as
# PostgreSQL casts a literal); anything else, a floating column or a DECIMAL
# of scale above 18, is refused (reasons inexact_text, decimal_scale).
#
# Ordinary caller filters on other columns keep DuckDB's own semantics,
# collation included, for = and ranges alike.

my $INTEGER_TYPES =
q{('TINYINT', 'SMALLINT', 'INTEGER', 'BIGINT', 'HUGEINT', 'UTINYINT', 'USMALLINT', 'UINTEGER', 'UBIGINT', 'UHUGEINT')};
my $IDENTITY_TYPES =
q{('VARCHAR', 'UUID', 'BOOLEAN', 'TINYINT', 'SMALLINT', 'INTEGER', 'BIGINT', 'HUGEINT', 'UTINYINT', 'USMALLINT', 'UINTEGER', 'UBIGINT', 'UHUGEINT')};

sub _refusal_sql {
    my ( $reason, $message ) = @_;
    return "error('selecto-refusal:$reason: $message')";
}
my $REFUSED_IDENTITY = _refusal_sql( 'identity_column_type',
'a tenant, trusted or host-scope column must be an integer, VARCHAR, UUID or BOOLEAN column on DuckDB'
);
my $REFUSED_NUMBER = _refusal_sql( 'inexact_number',
    'an integer identity column takes only canonical integer literals' );
my $REFUSED_BOOLEAN = _refusal_sql( 'identity_column_type',
    'a BOOLEAN identity column takes only boolean literals' );
my $REFUSED_TEXT = _refusal_sql( 'inexact_text',
    'this value cannot be compared exactly with this column' );
my $REFUSED_SCALE = _refusal_sql( 'decimal_scale',
    'a DECIMAL of scale above 18 cannot be compared exactly' );

sub _exact_identity_compare { return 1; }

sub _spelling_sql       { return "(CAST($_[1] AS VARCHAR) COLLATE posix)"; }
sub _identity_bytes_sql { return "encode(CAST($_[1] AS VARCHAR))"; }
sub _exact_text_sql     { return "decode(encode(CAST($_[1] AS VARCHAR)))"; }

# Declared types decide nothing here: the column's catalog type does, in the
# statement. Every identity comparison is classified 2 (decided by the
# server); 0 still means "not identity" (an ordinary member join or filter).
sub _association_identity_exact { return 2; }
sub _guard_identity_exact       { return 2; }

# DO UPDATE takes no subquery in its WHERE. The inserted row is selected only where
# the row that it would change fits, which the same statement reads.
sub _conflict_guards_in_clause { return 0; }

sub _compile_foreign_key_guards {
    my ( $self, $command, $params ) = @_;
    my @sql = grep { defined }
      $self->SUPER::_compile_foreign_key_guards( $command, $params );
    if ( $command->operation eq 'upsert'
        && grep { ref($_) eq 'HASH' && $_->{conflict} }
        @{ $command->foreign_key_guards } )
    {
        my $row    = $self->_sql_name('selecto_stored');
        my $values = $command->assignments;
        my @found  = map {
                "$row."
              . $self->_sql_name( Selecto::Identifier::checked($_) ) . ' = '
              . $self->_compile_assignment_value( $values->{$_}, $params,
                'upsert', 1 );
        } @{ $command->metadata->{conflict_target} };
        my $table = $self->_relation_sql( undef,
            Selecto::Identifier::checked( $command->relation ) );
        push @sql,
            "NOT EXISTS (SELECT 1 FROM $table AS $row WHERE "
          . join( ' AND ', @found )
          . ' AND NOT ('
          . $self->_compile_conflict_guards( $command, $row, $params ) . '))';
    }
    return @sql ? join( ' AND ', @sql ) : undef;
}

sub _identity_field_exact {
    my ( $self, $domain, $path ) = @_;
    return 0
      unless blessed($domain)
      && $domain->can('resolve')
      && defined($path)
      && !ref($path);
    my $resolved = eval { $domain->resolve("$path") };
    return 0 unless ref($resolved) eq 'HASH' && defined $resolved->{field};
    my %names = map { ( $_ => 1 ) } $self->_identity_root_columns($domain);
    if ( my $association = $resolved->{association} ) {
        my $target = eval { $association->target_tenant_field };
        $names{$target} = 1 if defined $target;
    }
    return 0 unless $names{ $resolved->{field} };
    my $metadata = eval { $domain->_field_metadata_view("$path") } // {};
    return 0
      if ref($metadata) eq 'HASH' && ref( $metadata->{computed} ) eq 'HASH';
    return 2;
}

# A related collection's filter on any other column follows the collation.
sub _related_filter_exact { return shift->_identity_field_exact(@_); }

sub _member_pair_exact {
    my ( $self, @sides ) = @_;
    for my $side (@sides) {
        my ( $domain, $path ) = @$side;
        next unless defined $domain;
        my $resolved = eval { $domain->resolve("$path") };
        next
          unless ref($resolved) eq 'HASH'
          && defined( $resolved->{field} )
          && !$resolved->{association};
        my %names = map { ( $_ => 1 ) } $self->_identity_root_columns($domain),
          Selecto::SQL::_comparison_fields(
            eval { $domain->required_predicate },
            @{ $self->{_selecto_trusted_predicates} // [] } );
        return 2 if $names{ $resolved->{field} };
    }
    return 0;
}

# An association's fixed where policy (on its target or a through bridge) is
# domain-authored scope: every pin compares as identity.
sub _constant_join_predicates {
    my ( $self, $alias, $where, $params, $types ) = @_;
    return () unless ref($where) eq 'HASH' && keys %$where;
    return map {
        my $column = $self->_qualified( $alias, $_ );
        ref( $where->{$_} ) =~ /\A(?:ARRAY|HASH)\z/
          ? $self->SUPER::_constant_join_predicates( $alias,
            { $_ => $where->{$_} },
            $params, $types )
          : defined( $where->{$_} )
          ? $self->_identity_values_sql( $column, [ $where->{$_} ], $params, 2 )
          : "$column IS NULL"
    } sort keys %$where;
}

# The identity comparison of $column with one bound value.
sub _identity_value_term {
    my ( $self, $column, $value, $params ) = @_;
    unless ( defined $value ) {
        push @$params, undef;
        return "$column = " . $self->placeholder( scalar @$params );
    }
    Selecto::Error->throw(
        'query_rule_not_evaluable',
        'an identity comparison requires a scalar value',
        { reason => 'identity_column_type' }
    ) if ref($value) && !_boolean_object($value);
    my $boolean = _boolean_literal($value);
    my $text =
      _boolean_object($value) ? ( $value ? 'true' : 'false' ) : "$value";
    push @$params, $value;
    my $marker  = $self->placeholder( scalar @$params );
    my $type    = "typeof($column)";
    my $integer = _canonical_integer($text);

    # a column declared integer over VARCHAR storage compares the
    # canonical integer text by bytes (so '01', ' 1' and '1x' never equal 1);
    # a value that is no integer is refused.
    my $varchar_sql =
       !$self->{_selecto_declared_integer}
      ? $self->_identity_bytes_sql($column) . ' = '
      . $self->_identity_bytes_sql($marker)
      : defined($integer)
      ? $self->_identity_bytes_sql($column) . " = encode('$integer')"
      : $REFUSED_NUMBER;
    return
      "(CASE WHEN $type = 'VARCHAR' THEN $varchar_sql ELSE "
      . $self->_required_native_sql( $column, '=', $text, $marker ) . ' END)'
      if $self->{_selecto_required_only};
    my $integer_sql =
      defined($integer)
      ? "TRY_CAST($column AS DECIMAL(38,0)) = CAST('$integer' AS DECIMAL(38,0))"
      : $REFUSED_NUMBER;
    my $boolean_sql =
      defined($boolean)
      ? "TRY_CAST($column AS BOOLEAN) = $boolean"
      : $REFUSED_BOOLEAN;
    return
        "(CASE WHEN $type = 'VARCHAR' THEN $varchar_sql"
      . " WHEN $type IN $INTEGER_TYPES THEN $integer_sql"
      . " WHEN $type = 'UUID' THEN CAST($column AS VARCHAR) = CAST(TRY_CAST(CAST($marker AS VARCHAR) AS UUID) AS VARCHAR)"
      . " WHEN $type = 'BOOLEAN' THEN $boolean_sql"
      . " ELSE $REFUSED_IDENTITY END)";
}

sub _boolean_object {
    my ($value) = @_;
    return 1
      if blessed($value)
      && ( $value->isa('JSON::PP::Boolean')
        || $value->isa('Mojo::JSON::_Bool') );
    return 1
      if !ref($value)
      && defined(&builtin::is_bool)
      && do { no warnings; builtin::is_bool($value) };
    return 0;
}

# TRUE or FALSE for a value PostgreSQL reads as a boolean literal, else undef.
sub _boolean_literal {
    my ($value) = @_;
    return undef unless defined $value;
    return $value ? 'TRUE' : 'FALSE' if _boolean_object($value);
    return undef                     if ref $value;
    my $text = lc("$value");
    $text =~ s/\A\s+|\s+\z//g;
    return 'TRUE'  if $text =~ /\A(?:t|tr|tru|true|y|ye|yes|on|1)\z/;
    return 'FALSE' if $text =~ /\A(?:f|fa|fal|fals|false|n|no|off|of|0)\z/;
    return undef;
}

# The canonical digits of an integer literal (optional sign, leading zeros
# allowed as PostgreSQL reads them), or undef.
sub _canonical_integer {
    my ($text) = @_;
    return undef unless defined($text) && $text =~ /\A\s*([+-]?)0*(\d+)\s*\z/a;
    my ( $sign, $digits ) = ( $1, $2 );
    return undef if length($digits) > 38;
    return $digits eq '0' ? '0' : ( $sign eq '-' ? '-' : '' ) . $digits;
}

# The plain decimal text of a value DECIMAL(38,18) holds exactly, or undef.
sub _exact_decimal {
    my ($text) = @_;
    return undef
      unless defined($text)
      && !ref($text)
      && "$text" =~ /\A\s*([+-]?)(\d*)(?:\.(\d*))?\s*\z/a;
    my ( $sign, $whole, $fraction ) = ( $1, $2, $3 // '' );
    return undef unless length($whole) || length($fraction);
    $whole    =~ s/\A0+//;
    $fraction =~ s/0+\z//;
    return undef if length($whole) > 20 || length($fraction) > 18;
    my $number = ( length($whole) ? $whole : '0' )
      . ( length($fraction) ? ".$fraction" : '' );
    return $number eq '0' ? '0' : ( $sign eq '-' ? '-' : '' ) . $number;
}

sub _identity_values_sql {
    my ( $self, $column, $values, $params, $exact ) = @_;
    return $self->SUPER::_identity_values_sql( $column, $values, $params )
      unless $exact;
    Selecto::Error->throw(
        'query_rule_not_evaluable',
        'an identity comparison requires values',
        { reason => 'identity_column_type' }
    ) unless ref($values) eq 'ARRAY' && @$values;
    my @terms =
      map { $self->_identity_value_term( $column, $_, $params ) } @$values;
    return @terms == 1 ? $terms[0] : '(' . join( ' OR ', @terms ) . ')';
}

# Two identity columns: both of an identity type; two integers compare by
# value, anything else by the bytes of its text (an INTEGER 7 never matches
# a VARCHAR '07' or ' 7').
sub _identity_pair_sql {
    my ( $self, $left, $right ) = @_;
    my ( $lt, $rt ) = ( "typeof($left)", "typeof($right)" );
    return
"(CASE WHEN $lt NOT IN $IDENTITY_TYPES OR $rt NOT IN $IDENTITY_TYPES THEN $REFUSED_IDENTITY"
      . " WHEN $lt IN $INTEGER_TYPES AND $rt IN $INTEGER_TYPES"
      . " THEN TRY_CAST($left AS DECIMAL(38,0)) = TRY_CAST($right AS DECIMAL(38,0))"
      . ' ELSE '
      . $self->_identity_bytes_sql($left) . ' = '
      . $self->_identity_bytes_sql($right) . ' END)';
}

sub _identity_equal_sql {
    my ( $self, $left, $right, $exact ) = @_;
    return "$left = $right" unless $exact;
    return $self->_identity_pair_sql( $left, $right );
}

sub _identity_correlation_sql {
    my ( $self, $inner, $outer, $exact ) = @_;
    return $self->SUPER::_identity_correlation_sql( $inner, $outer )
      unless $exact;
    return
        '('
      . $self->_identity_pair_sql( $inner, $outer )
      . " OR ($inner IS NULL AND $outer IS NULL))";
}

my %RANGE = ( gt => '>',  gte => '>=',  lt => '<',  lte => '<=' );
my %FLIP  = ( gt => 'lt', gte => 'lte', lt => 'gt', lte => 'gte' );

# Declared types whose own cast of a text literal PostgreSQL shares.
sub _known_cast_type {
    my ($type) = @_;
    return 0 unless defined($type) && !ref($type);
    return
      lc("$type") =~
/\A(?:date|time|datetime|timestamp|naive_datetime|utc_datetime|boolean|bool)\z/
      ? 1
      : 0;
}

# A plain required filter on a non-VARCHAR column compares natively, but DuckDB casts the bound text to the column's type with
# rounding or truncation: '1.4' and '1e0' equal INTEGER 1, '1.005' equals
# DECIMAL(10,2) 1.01, '2024-06-02 10:00' equals DATE '2024-06-02'. The
# native compare runs only for a literal the stored type holds exactly;
# any other literal is refused (query_rule_not_evaluable, reason
# inexact_literal), decided per row type in the statement so it follows
# the column the statement binds:
#   - every literal in plain notation (optional '-', digits, optional '.'
#     and digits; no exponent, whitespace, '+' or negative zero);
#   - integer types: an integer ('9007199254740992.0' is refused);
#   - DECIMAL(p,s): no non-zero digit beyond the scale and at most p - s
#     integer digits ('1.010' is accepted for DECIMAL(10,2), '1.005' not);
#   - DOUBLE, FLOAT: a plain or exponent number (text to binary floating
#     point is correctly rounded, as PostgreSQL does it);
#   - DATE: a value with no time of day beyond midnight;
#   - TIMESTAMP: a value with no digits beyond microseconds;
#   - any other type (BOOLEAN, UUID, TIME, ...) casts without loss.
my $REFUSED_LITERAL = _refusal_sql( 'inexact_literal',
    'this literal is not exactly representable in the column type' );

sub _required_native_sql {
    my ( $self, $column, $operator, $text, $marker ) = @_;
    my $type   = "typeof($column)";
    my $native = "$column $operator $marker";
    $text = defined($text) ? "$text" : undef;
    my $integer_sql =
         defined($text)
      && $text =~ /\A-?[0-9]+\z/
      && $text !~ /\A-0+\z/ ? $native : $REFUSED_LITERAL;
    my $float_sql =
      defined($text)
      && $text =~ /\A-?[0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?\z/
      ? $native
      : $REFUSED_LITERAL;
    my $decimal_sql = $REFUSED_LITERAL;
    my ( $sign, $whole, $fraction ) =
      defined($text) ? $text =~ /\A(-?)([0-9]+)(?:\.([0-9]+))?\z/ : ();

    # Negative zero ('-0', '-0.00') is not plain notation (2 FINAL).
    if ( defined($whole)
        && !( $sign && ( $whole . ( $fraction // '' ) ) !~ /[1-9]/ ) )
    {
        $fraction //= '';
        $whole    =~ s/\A0+(?=[0-9])//;
        $fraction =~ s/0+\z//;
        my ( $digits, $scale ) =
          ( $whole eq '0' ? 0 : length($whole), length($fraction) );

        # TRY_CAST: DuckDB 2.0 evaluates these for columns of other types, where
        # a CASE branch used to shield them, and '' is no integer.
        my $declared_scale =
          "TRY_CAST(regexp_extract($type, ',([0-9]+)\\)', 1) AS INTEGER)";
        my $declared_precision =
          "TRY_CAST(regexp_extract($type, '\\(([0-9]+),', 1) AS INTEGER)";
        $decimal_sql =
"(CASE WHEN $declared_scale >= $scale AND $declared_precision - $declared_scale >= $digits"
          . " THEN $native ELSE $REFUSED_LITERAL END)";
    }
    my $date_sql =
"(CASE WHEN TRY_CAST(CAST($marker AS VARCHAR) AS TIMESTAMP_NS) IS NOT DISTINCT FROM"
      . " CAST(TRY_CAST(CAST($marker AS VARCHAR) AS DATE) AS TIMESTAMP_NS) THEN $native ELSE $REFUSED_LITERAL END)";
    my $timestamp_sql =
"(CASE WHEN TRY_CAST(CAST($marker AS VARCHAR) AS TIMESTAMP_NS) IS NOT DISTINCT FROM"
      . " CAST(TRY_CAST(CAST($marker AS VARCHAR) AS TIMESTAMP) AS TIMESTAMP_NS) THEN $native ELSE $REFUSED_LITERAL END)";
    return
        "(CASE WHEN $type IN $INTEGER_TYPES THEN $integer_sql"
      . " WHEN $type LIKE 'DECIMAL(%' THEN $decimal_sql"
      . " WHEN $type IN ('DOUBLE', 'FLOAT') THEN $float_sql"
      . " WHEN $type = 'DATE' THEN $date_sql"
      . " WHEN $type = 'TIMESTAMP' THEN $timestamp_sql"
      . " ELSE $native END)";
}

sub _identity_range_sql {
    my ( $self, $column, $operator, $value, $type, $params ) = @_;
    my $kind = "typeof($column)";
    if ( $self->{_selecto_required_only} && defined($value) && !ref($value) ) {
        push @$params, "$value";
        my $marker = $self->placeholder( scalar @$params );
        my $varchar =
            $self->{_selecto_declared_integer}
          ? $REFUSED_TEXT
          : $self->_identity_bytes_sql($column)
          . " $operator "
          . $self->_identity_bytes_sql($marker);
        return
            "(CASE WHEN $kind = 'VARCHAR' THEN $varchar ELSE "
          . $self->_required_native_sql( $column, $operator, "$value", $marker )
          . ' END)';
    }
    my ( $text_sql, $number_sql, $other_sql ) =
      ( $REFUSED_TEXT, $REFUSED_TEXT, $REFUSED_TEXT );
    if ( defined($value) && !ref($value) ) {

        # Bound only when a branch reads it: DuckDB refuses a value that no
        # placeholder of the statement uses.
        my $by_text = !$self->{_selecto_declared_integer};
        my $by_type = _known_cast_type($type);
        my $marker;
        if ( $by_text || $by_type ) {
            push @$params, "$value";
            $marker = $self->placeholder( scalar @$params );
        }
        $text_sql =
            $self->_identity_bytes_sql($column)
          . " $operator "
          . $self->_identity_bytes_sql($marker)
          if $by_text;
        my $number = _exact_decimal("$value");
        $number_sql =
"TRY_CAST($column AS DECIMAL(38,18)) $operator CAST('$number' AS DECIMAL(38,18))"
          if defined $number;
        $other_sql = "$column $operator $marker" if $by_type;
    }
    return
        "(CASE WHEN $kind = 'VARCHAR' THEN $text_sql"
      . " WHEN $kind IN ('DOUBLE', 'FLOAT', 'REAL') THEN $REFUSED_TEXT"
      . " WHEN regexp_matches($kind, '^DECIMAL\\([0-9]+,(19|[2-9][0-9])\\)\$') THEN $REFUSED_SCALE"
      . " WHEN $kind IN $INTEGER_TYPES OR $kind LIKE 'DECIMAL(%' THEN $number_sql"
      . " ELSE $other_sql END)";
}

# Whether $operand is an identity column of this compile: a tenant or scope
# column of its relation (whatever the comparison's origin, so a caller = and
# a caller range on it agree), or any field compared by a host-trusted
# predicate.
sub _identity_operand {
    my ( $self, $domain, $operand, $host ) = @_;
    return 0 unless blessed($operand) && $operand->isa('Selecto::Expression');
    return $host ? 2 : 0
      unless $operand->kind eq 'field' && !ref( $operand->arguments->[0] );
    return 2
      if $self->_identity_field_exact( $domain, $operand->arguments->[0] );
    return $host ? 2 : 0;
}

sub _declared_type {
    my ( $self, $domain, $operand ) = @_;
    return undef
      unless blessed($operand)
      && $operand->kind eq 'field'
      && !ref( $operand->arguments->[0] );
    my $resolved = eval { $domain->resolve( $operand->arguments->[0] ) };
    return ref($resolved) eq 'HASH' ? $resolved->{type} : undef;
}

# Whether $expression decides tenant, trusted or host-scope identity in the
# Strict sense of it compares a tenant or scope column, or it is a
# node of a trusted predicate (host scope, canned page or co-domain scope,
# write scope) or of an authored member query.
sub _strict_identity_node {
    my ( $self, $domain, $expression ) = @_;
    for my $operand ( grep { blessed($_) && $_->isa('Selecto::Expression') }
        @{ $expression->arguments } )
    {
        return 1
          if $operand->kind eq 'field'
          && !ref( $operand->arguments->[0] )
          && $self->_identity_field_exact( $domain, $operand->arguments->[0] );
    }
    my %strict = map { ( refaddr($_) => 1 ) } Selecto::SQL::_expression_nodes(
        @{ $self->{_selecto_trusted_predicates} // [] },
        @{
            (
                blessed($domain)
                ? $domain->{_selecto_authored_predicates}
                : undef
            ) // []
        }
    );
    return $strict{ refaddr($expression) } ? 1 : 0;
}

# A comparison (eq, ne, IN, a range or BETWEEN) that decides identity, as
# SQL, or undef for an ordinary one.
sub _identity_predicate_sql {
    my ( $self, $domain, $expression, $params ) = @_;
    my $kind = $expression->kind;
    my $text_match =
      $kind =~ /\A(?:starts_with|text_contains|ends_with)(?:_ci)?\z/ ? 1 : 0;
    return
      unless $text_match || $kind =~ /\A(?:eq|ne|in|gt|gte|lt|lte|between)\z/;
    my $host =
      (      $self->{_selecto_host_conjuncts}
          && $self->{_selecto_host_conjuncts}{ refaddr($expression) } )
      || ( $self->{_selecto_host_nodes}
        && $self->{_selecto_host_nodes}{ refaddr($expression) } )
      || $self->{_selecto_in_host} ? 1 : 0;
    my $arguments = $expression->arguments;

    # A plain required filter on a column that is not a
    # tenant or scope column, outside the trusted and authored predicates,
    # compares a VARCHAR by its bytes but every other type natively: the
    # Identity-type refusal is not extended to it.
    local $self->{_selecto_required_only} =
      $host && !$self->_strict_identity_node( $domain, $expression ) ? 1 : 0;
    my ($subject) = @$arguments;
    $subject = $arguments->[1]
      if !( blessed($subject)
        && $subject->isa('Selecto::Expression')
        && $subject->kind eq 'field' )
      && blessed( $arguments->[1] )
      && $arguments->[1]->isa('Selecto::Expression')
      && $arguments->[1]->kind eq 'field';

    # An instant has no spelling to keep: it is compared as by any filter.
    return if !$text_match && $self->_holds_instant( $domain, $subject );
    my $declared = $self->_declared_type( $domain, $subject );
    local $self->{_selecto_declared_integer} =
         defined($declared)
      && !ref($declared)
      && "$declared" =~
      /\A(?:integer|int|bigint|smallint|tinyint|mediumint|serial|bigserial)\z/i
      ? 1
      : 0;
    return $self->_identity_text_match_sql( $domain, $expression, $params,
        $host )
      if $text_match;
    my $literal = sub {
        blessed( $_[0] )
          && $_[0]->isa('Selecto::Expression')
          && $_[0]->kind eq 'literal';
    };
    my $field = sub {
        blessed( $_[0] )
          && $_[0]->isa('Selecto::Expression')
          && $_[0]->kind ne 'literal';
    };
    if ( $kind eq 'in' ) {
        my ( $left, $values ) = @$arguments;
        return
          unless ref($values) eq 'ARRAY'
          && $self->_identity_operand( $domain, $left, $host );
        return $self->_identity_values_sql(
            $self->_compile_expression( $domain, $left, $params ),
            [@$values], $params, 2 );
    }
    if ( $kind eq 'between' ) {
        my ( $operand, $low, $high ) = @$arguments;
        return
          unless $self->_identity_operand( $domain, $operand, $host );
        my $type   = $self->_declared_type( $domain, $operand );
        my $column = $self->_compile_expression( $domain, $operand, $params );
        my @bounds = map { $literal->($_) ? $_->arguments->[0] : $_ } $low,
          $high;
        return if grep { ref($_) } @bounds;
        return '('
          . $self->_identity_range_sql( $column, '>=', $bounds[0], $type,
            $params )
          . ' AND '
          . $self->_identity_range_sql( $column, '<=', $bounds[1], $type,
            $params ) . ')';
    }
    my ( $left, $right ) = @$arguments;
    my ( $left_identity, $right_identity ) =
      map { $self->_identity_operand( $domain, $_, $host ) } $left, $right;
    return unless $left_identity || $right_identity;
    if ( $kind eq 'eq' || $kind eq 'ne' ) {
        my $sql;
        if ( $field->($left) && $field->($right) ) {
            $sql = $self->_identity_pair_sql(
                $self->_compile_expression( $domain, $left,  $params ),
                $self->_compile_expression( $domain, $right, $params )
            );
        }
        else {
            my ( $operand, $value ) =
                $literal->($right) ? ( $left,  $right )
              : $literal->($left)  ? ( $right, $left )
              :                      return;
            $sql = $self->_identity_values_sql(
                $self->_compile_expression( $domain, $operand, $params ),
                [ $value->arguments->[0] ],
                $params, 2
            );
        }
        return $kind eq 'ne' ? "NOT $sql" : $sql;
    }

    # A range against a literal; a range between two columns stays plain.
    my ( $operand, $value, $operator ) =
        $literal->($right) ? ( $left,  $right, $kind )
      : $literal->($left)  ? ( $right, $left,  $FLIP{$kind} )
      :                      return;
    return unless $field->($operand);
    return $self->_identity_range_sql(
        $self->_compile_expression( $domain, $operand, $params ),
        $RANGE{$operator},
        $value->arguments->[0],
        $self->_declared_type( $domain, $operand ),
        $params
    );
}

# A prefix, substring or suffix match on an identity column
# matches the VARCHAR's bytes, under COLLATE posix, whatever the column's or
# the session's collation (NOCASE would let tenant t1 match T1); on any other
# column type it is refused. The case-insensitive matches cannot be made
# exact there and are refused. Ordinary caller matches keep DuckDB's own.
sub _identity_text_match_sql {
    my ( $self, $domain, $expression, $params, $host ) = @_;
    my ( $operand, $literal ) = @{ $expression->arguments };
    return undef unless $self->_identity_operand( $domain, $operand, $host );
    my $kind = $expression->kind;
    Selecto::Error->throw(
        'query_rule_not_evaluable',
'a case-insensitive match on a tenant or scope column cannot be compared exactly',
        { reason => 'inexact_text' }
    ) if $kind =~ /_ci\z/;
    my $text =
         blessed($literal)
      && $literal->isa('Selecto::Expression')
      && $literal->kind eq 'literal' ? $literal->arguments->[0] : undef;
    Selecto::Error->throw( 'invalid_query',
        "$kind requires a literal string value" )
      if !defined($text) || ref($text);
    my $column = $self->_compile_expression( $domain, $operand, $params );

    # Refused on every storage: no branch reads a bound text (see above).
    return $REFUSED_TEXT
      if $self->{_selecto_declared_integer} && !$self->{_selecto_required_only};
    $text = $self->_escape_like("$text");
    push @$params,
        $kind eq 'text_contains' ? "%$text%"
      : $kind eq 'ends_with'     ? "%$text"
      :                            "$text%";
    my $marker = $self->placeholder( scalar @$params );
    my $other =
      $self->{_selecto_required_only}
      ? "CAST($column AS VARCHAR) LIKE $marker ESCAPE '!'"
      : $REFUSED_TEXT;
    my $varchar =
        $self->{_selecto_declared_integer}
      ? $REFUSED_TEXT
      : "(CAST($column AS VARCHAR) COLLATE posix) LIKE $marker ESCAPE '!'";
    return "(CASE WHEN typeof($column) = 'VARCHAR' THEN $varchar"
      . " ELSE $other END)";
}

# A computed field (a predicate body, a value expression's condition, a
# nested computed field) referenced by a host-trusted predicate is host scope
# as well; referenced by a caller filter it stays plain.
sub _compile_authored_condition {
    my ( $self, $domain, $ast, $params ) = @_;
    return $self->SUPER::_compile_authored_condition( $domain, $ast, $params )
      unless $self->{_selecto_in_host};
    my $expression = $self->_authored_condition($ast);
    local $self->{_selecto_host_nodes} = {
        %{ $self->{_selecto_host_nodes} // {} },
        map { ( refaddr($_) => 1 ) }
          Selecto::SQL::_expression_nodes($expression)
    };
    return $self->_compile_expression( $domain, $expression, $params );
}

# A v3 derived table joined on a root identity needs the same exact
# comparison as a query member, including in its GROUP BY before the join.
sub _derived_key_exact {
    my ( $self, $domain, $key ) = @_;
    return $self->_member_pair_exact( [ $domain, $key ] );
}

sub _derived_group_sql {
    my ( $self, $sql ) = @_;
    return $self->_identity_bytes_sql($sql) . ", $sql";
}

# A member's group keys, when one of its outputs is joined or correlated
# with its root as identity, group by their UTF-8 bytes as well as their
# value, so collation-equal keys of other tenants ('T1' under NOCASE or
# default_collation) are not merged into the root's group; the value stays
# in GROUP BY, so selecting it remains valid. Numbered parameters let both
# copies share one binding.
sub _compile_group_expression {
    my ( $self, $domain, $expression, $params, $byte_groups ) = @_;
    my $sql =
      $self->SUPER::_compile_group_expression( $domain, $expression, $params );
    return $sql
      unless ref($byte_groups) eq 'HASH'
      && $byte_groups->{all}
      && blessed($expression);
    return $self->_identity_bytes_sql($sql) . ", $sql";
}

sub _reused_group_sql {
    my ( $self, $sql, $expression, $byte_groups ) = @_;
    return $sql
      unless ref($byte_groups) eq 'HASH'
      && $byte_groups->{all}
      && blessed($expression);
    return $self->_identity_bytes_sql($sql) . ", $sql";
}

# A write compares the tenant and site columns its engine names as a read does.
sub _writes_exact_tenants { return 1; }

# Write predicates, foreign-key guards and stored-row checks compare the
# command's identity columns (the engine's __selecto_tenant_fields, and
# every field the host's scope of the command reads) the same way.
sub _write_identity_columns {
    my ( $self, $command ) = @_;
    my $metadata =
      blessed($command) && $command->can('metadata') ? $command->metadata : {};
    my $fields =
      ref( $metadata->{__selecto_tenant_fields} ) eq 'ARRAY'
      ? $metadata->{__selecto_tenant_fields}
      : [];
    my $types =
      ref( $metadata->{__selecto_insert_types} ) eq 'HASH'
      ? $metadata->{__selecto_insert_types}
      : ref( $metadata->{field_types} ) eq 'HASH' ? $metadata->{field_types}
      :                                             {};
    my @host =
      blessed($command)
      && $command->can('scope_predicate')
      ? map { Selecto::Expression->field_references($_) }
      Selecto::SQL::_host_scope($command)
      : ();
    my %tenant = map { ( $_ => 1 ) } grep { defined($_) && !ref($_) } @$fields;
    return {
        map {
            ( $_ => { type => $types->{$_}, tenant => $tenant{$_} ? 1 : 0 } )
        } grep { defined($_) && !ref($_) && !/\./ } @$fields,
        @host
    };
}

sub _compile_write {
    my ( $self, $command ) = @_;
    local $self->{_selecto_identity_columns} =
      $self->_write_identity_columns($command);
    local $self->{_selecto_write_scope_nodes} =
      Selecto::SQL::_write_scope_nodes($command);
    return $self->SUPER::_compile_write($command);
}

sub _execute_compiled_write_in_transaction {
    my ( $self, $command, @rest ) = @_;
    local $self->{_selecto_identity_columns} =
      $self->_write_identity_columns($command);
    local $self->{_selecto_write_scope_nodes} =
      Selecto::SQL::_write_scope_nodes($command);
    return $self->SUPER::_execute_compiled_write_in_transaction( $command,
        @rest );
}

sub _compile_write_predicate {
    my ( $self, $expression, $params ) = @_;
    my $columns = $self->{_selecto_identity_columns};
    if (   $columns
        && !Selecto::QueryEnforcement::instant_of($expression)
        && %$columns
        && blessed($expression)
        && $expression->isa('Selecto::Expression')
        && $expression->kind =~ /\A(?:eq|ne|in|gt|gte|lt|lte)\z/ )
    {
        my $kind = $expression->kind;
        my ( $left, $right ) = @{ $expression->arguments };
        my $field =
             blessed($left)
          && $left->isa('Selecto::Expression')
          && $left->kind eq 'field' ? $left->arguments->[0] : undef;
        my $scoped = $self->{_selecto_write_scope_nodes}
          && $self->{_selecto_write_scope_nodes}{ refaddr($expression) };
        if (   defined($field)
            && !ref($field)
            && $columns->{$field}
            && ( $scoped || $columns->{$field}{tenant} ) )
        {
            my $column =
              $self->_sql_name( Selecto::Identifier::checked($field) );
            if ( $kind eq 'in' ) {
                Selecto::Error->throw(
                    'query_rule_unsupported_predicate',
                    'query-enforced IN requires values'
                ) unless ref($right) eq 'ARRAY' && @$right;
                return $self->_identity_values_sql( $column, [@$right],
                    $params, 2 );
            }
            my $value = Selecto::SQL::_write_literal($right);
            return $self->_identity_range_sql( $column, $RANGE{$kind}, $value,
                $columns->{$field}{type}, $params )
              if $RANGE{$kind};
            my $sql =
              $self->_identity_values_sql( $column, [$value], $params, 2 );
            return $kind eq 'ne' ? "NOT $sql" : $sql;
        }
    }
    return $self->SUPER::_compile_write_predicate( $expression, $params );
}

# The type and message of a DuckDB error. DuckDB repeats written values in
# its messages, so both are read from the start of the text (after DBI's
# own prefix) and nothing is searched for further in: the text is
# "Constraint Error: message", or after SET errors_as_json the object
# {"exception_type":"Constraint","exception_message":"message"}. Any other
# text has no type and is its own message.
sub _error_parts {
    my ($text) = @_;
    my ($body) = "$text" =~ /\A(?:DBD::DuckDB::\w+ \w+ failed: )?(.*)\z/s;
    if ( $body =~ /\A\{"exception_type":"/ ) {
        my ($report) = eval { JSON::PP->new->decode_prefix($body) };
        my @parts =
          ref($report) eq 'HASH'
          ? @$report{qw(exception_type exception_message)}
          : ();
        return @parts if 2 == grep { defined($_) && !ref($_) } @parts;
    }
    return ( $1, $2 )
      if $body =~ /\A([A-Za-z]+(?: [A-Za-z]+)*) Error: (.*)\z/s;
    return ( '', $body );
}

# A refusal raised in a statement (error('selecto-refusal:<reason>: ...'))
# is the typed query_rule_not_evaluable it stands for, and a write inside a
# READ ONLY transaction is the read-only refusal. Each is DuckDB's own
# message of its own type: a value another error repeats is neither.
sub _refusal_error {
    my ( $self, @texts ) = @_;
    for my $text ( grep { defined } @texts ) {
        my ( $type, $message ) = _error_parts($text);
        return Selecto::Error->new(
            code    => 'query_error',
            message => 'Execution failed',
            details => {
                cause    => 'database_error',
                category => 'read_only_transaction'
            }
          )
          if $type eq 'TransactionContext'
          && $message =~
/\ACannot write to database "[^"]*" - transaction is launched in read-only mode\b/;
        next
          unless $type eq 'Invalid Input'
          && $message =~ /\Aselecto-refusal:([a-z_]+):/;
        return Selecto::Error->new(
            code    => 'query_rule_not_evaluable',
            message => 'this comparison cannot be decided exactly on DuckDB',
            details => { reason => $1 }
        );
    }
    return undef;
}

sub normalize_error {
    return Selecto::DieScope::selecto( \&normalize_error,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $error ) = @_;

    # Blessed host exceptions (including signal/timeout objects) are control
    # flow. DBI driver failures are strings and retain the normal refusal map.
    return $error if defined( blessed($error) );
    my $text = "$error";

    # DuckDB's message is matched only at its start, so no value it quotes
    # can choose the kind: a foreign-key failure and a conversion error both
    # repeat the caller's value. A conflict found on commit is reported
    # under "Failed to commit: ".
    my ( $type, $message ) = _error_parts($text);
    $message =~ s/\AFailed to commit: // if $type eq 'TransactionContext';
    if ( $type =~ /\A(?:Constraint|TransactionContext|)\z/ ) {
        return $self->_unique_violation( $self->_duplicate_key_fields($1) )
          if $message =~
          /\ADuplicate key "(.*)" violates (?:unique|primary key) constraint/is;
        return $self->_unique_violation( [] )
          if $message =~
          /\APRIMARY KEY or UNIQUE constraint violat(?:ion|ed)\b/i;
    }
    my $refusal =
      $self->_refusal_error( eval { "$error" }, eval { $self->{dbh}->errstr } );
    return $refusal // $self->SUPER::normalize_error($error);
}

# The fields of a duplicate key that DuckDB reports as "name: value, name:
# value". It quotes the values as sent, so a value can look like more fields
# ("a, stock: 9") or like the end of the key. The key is therefore read to
# its last closing quote, which can add names but never lose one, and names
# are kept only when no value can have supplied them: a single name is the
# key's first field, and several names are kept when they are exactly the
# fields of the domain's primary key or of a unique key it declares.
sub _duplicate_key_fields {
    my ( $self, $key ) = @_;
    return [] unless $key =~ /\A[A-Za-z_][A-Za-z0-9_]*: /;
    my @fields = $key =~ /(?:\A|, )([A-Za-z_][A-Za-z0-9_]*): /g;
    return \@fields if @fields == 1;
    my $primary  = $self->{_selecto_primary_key};
    my @declared = (
        ref($primary) eq 'ARRAY' ? $primary : (),
        values %{ $self->{_selecto_unique_keys} // {} }
    );
    my $named = join ',', sort @fields;
    return ( grep { join( ',', sort @$_ ) eq $named } @declared )
      ? \@fields
      : [];
}

sub _validate_write_domain {
    my ( $self, $writes ) = @_;
    my @unsupported =
      grep { exists $writes->{$_} } qw(row_revision host_bound_fields);
    Selecto::Error->throw(
        'write_capability_missing',
'DuckDB does not support writes on domains declaring row revisions or host-bound fields',
        { adapter => 'duckdb', missing => \@unsupported }
    ) if @unsupported;
    return;
}

sub _compile_single {
    my ( $self, $domain, $query, %options ) = @_;
    my %sources;
    for my $spec ( @{ $query->ctes }, @{ $query->lateral_joins } ) {
        my $source_query = $spec->{query} // $spec->{anchor};
        my $selections   = $source_query->selections;
        for my $index ( 0 .. $#{ $spec->{columns} } ) {
            $sources{ $spec->{name} . '.' . $spec->{columns}[$index] } =
              $self->_expression_numeric_type( $spec->{domain},
                $selections->[$index] );
        }
    }
    local $self->{_numeric_source_types} = \%sources;
    return $self->SUPER::_compile_single( $domain, $query, %options );
}

sub _expression_numeric_type {
    my ( $self, $domain, $expression ) = @_;
    return ''
      unless blessed($expression) && $expression->isa('Selecto::Expression');
    my $kind = $expression->kind;
    return 'integer'
      if $kind =~
      /\A(?:count|count_field|count_distinct|true_count|false_count)\z/;
    return 'decimal' if $kind eq 'true_percentage' || $kind eq 'ratio_of_sums';
    return $self->_expression_numeric_type( $domain,
        $expression->arguments->[0] )
      if $kind =~ /\A(?:min|max|sum|sum_zero|avg)\z/;
    return 'double' if $kind =~ /\A(?:stddev|var)_(?:samp|pop)\z/;
    return '' unless $kind eq 'field';
    my $resolved = eval { $domain->resolve( $expression->arguments->[0] ) };
    return $resolved ? $resolved->{type} : '';
}

sub _numeric_field {
    my ( $self, $domain, $expression ) = @_;
    return 0
      unless blessed($expression)
      && $expression->isa('Selecto::Expression')
      && $expression->kind eq 'field';
    my $type = $self->{_numeric_source_types}{ $expression->arguments->[0] }
      // $self->_expression_numeric_type( $domain, $expression );
    return $type =~ /\A(?:integer|bigint|decimal|numeric|epoch_datetime)\z/
      && !( $type eq 'epoch_datetime' && defined $self->_read_timezone );
}

sub _numeric_operand {
    my ( $self, $domain, $expression, $params ) = @_;
    return $self->_numeric_parameter( $expression->arguments->[0], $params )
      if $expression->kind eq 'literal';
    return $self->_compile_expression( $domain, $expression, $params );
}

sub _numeric_parameter {
    my ( $self, $value, $params ) = @_;
    if ( !defined $value ) {
        push @$params, undef;
        return $self->placeholder( scalar @$params );
    }
    Selecto::Error->throw( 'invalid_query',
        'numeric parameter must be exact base-10 text' )
      if ref($value) || "$value" !~ /\A-?\d+(?:\.\d+)?\z/;
    my $unsigned = "$value";
    $unsigned =~ s/\A-//;
    my ( $whole, $fraction ) = split /\./, $unsigned, 2;
    $whole =~ s/\A0+//;
    $fraction //= '';
    $fraction =~ s/0+\z//;
    my $scale     = length($fraction);
    my $precision = length($whole) + $scale;
    $precision ||= 1;
    Selecto::Error->throw( 'unsupported_precision',
        'numeric parameter exceeds DuckDB precision' )
      if $precision > 38;
    push @$params, $value;

    # Establish the parameter's own scale before comparison. An untyped text
    # value would otherwise round to the column scale (20.2501 equals 20.25).
    return
        'CAST('
      . $self->placeholder( scalar @$params )
      . ' AS DECIMAL('
      . $precision . ','
      . $scale . '))';
}

sub _compile_mutation_expression {
    my ( $self, $expression, $params, $operation, $top_level ) = @_;
    local $self->{_numeric_mutation} = $self->{_numeric_mutation}
      || ( blessed($expression)
        && $expression->kind =~ /\A(?:add|subtract|multiply|divide)\z/ );
    return $self->_numeric_parameter( $expression->arguments->[0], $params )
      if $self->{_numeric_mutation}
      && blessed($expression)
      && $expression->kind eq 'literal';
    return $self->SUPER::_compile_mutation_expression( $expression, $params,
        $operation, $top_level );
}

sub _compile_dialect_expression {
    my ( $self, $domain, $expression, $params ) = @_;
    my $kind      = $expression->kind;
    my $arguments = $expression->arguments;
    if ( $kind eq 'epoch_datetime' ) {
        my ($field) = @$arguments;
        Selecto::Error->throw( 'invalid_query',
            'epoch datetime requires a governed field' )
          unless blessed($field)
          && $field->isa('Selecto::Expression')
          && $field->kind eq 'field';
        my ($path) = @{ $field->arguments };
        my $resolved = $domain->resolve($path);
        Selecto::Error->throw( 'invalid_query',
            'epoch datetime requires an epoch datetime field' )
          unless $resolved->{type} eq 'epoch_datetime';
        local $self->{_suppress_field_timezone} = 1;
        my $sql = 'TO_TIMESTAMP('
          . $self->_compile_expression( $domain, $field, $params ) . ')';
        return
          defined( $self->_read_timezone )
          ? $self->_compile_timezone_sql( $sql, 'utc_datetime',
            $self->_read_timezone, $params )
          : $sql;
    }
    if ( $kind eq 'datetime_format' ) {
        my %formats = (
            day             => '%Y-%m-%d',
            time            => '%H:%M:%S',
            day_hour        => '%Y-%m-%d %H',
            day_minute      => '%Y-%m-%d %H:%M',
            week            => '%G-W%V',
            iso_week        => '%G-W%V',
            iso_week_date   => '%G-W%V-%u',
            month           => '%Y-%m',
            year            => '%Y',
            month_of_year   => '%m',
            month_day       => '%m-%d',
            day_of_month    => '%d',
            day_of_week     => '%A',
            day_of_week_num => '%u',
            day_of_year     => '%j',
            hour            => '%H',
            us_date         => '%m/%d/%Y',
            us_datetime     => '%m/%d/%Y %-I:%M %p',
        );
        my ( $field, $format, $timezone ) = @$arguments;

        # Read even under a zone of its own: reuse of a grouped expression
        # inside the format depends on whether the two zones are the same.
        my $read_timezone = $self->_read_timezone;

        # A computed instant is read in the zone of the query, then shown.
        my $computed =
             blessed($field)
          && $field->isa('Selecto::Expression')
          && $field->kind eq 'field'
          && !$self->_bound_instant( $domain, $field )
          && $self->_holds_instant( $domain, $field )
          ? sub {
            local $self->{_timezone}                = $read_timezone;
            local $self->{_suppress_field_timezone} = 0;
            return $self->_compile_instant_sql( $domain, $field, $params );
          }
          : undef;
        local $self->{_timezone} = $timezone // $read_timezone;
        Selecto::Error->throw( 'invalid_query',
            'datetime format field must be a governed temporal field' )
          unless blessed($field)
          && $field->isa('Selecto::Expression')
          && ( $field->kind eq 'field' || $field->kind eq 'epoch_datetime' );
        Selecto::Error->throw( 'invalid_query',
            'datetime format is not available' )
          unless $format eq 'quarter'
          || $format =~
/\A(?:iso8601|rfc3339_millis|epoch_seconds|epoch_milliseconds|timezone_offset)\z/
          || exists $formats{$format};
        my $source =
          $field->kind eq 'epoch_datetime' ? $field->arguments->[0] : $field;
        Selecto::Error->throw( 'invalid_query',
            'datetime format field must be a governed field' )
          unless blessed($source)
          && $source->isa('Selecto::Expression')
          && $source->kind eq 'field';
        my ($path) = @{ $source->arguments };
        my $resolved = $domain->resolve($path);
        Selecto::Error->throw( 'invalid_query',
            'datetime format requires a date or time field' )
          unless $resolved->{type} =~ /(?:date|time)/i;

        if ( $format eq 'iso8601' ) {
            if ( $resolved->{type} eq 'date' ) {
                return
                    'STRFTIME('
                  . $self->_compile_expression( $domain, $field, $params )
                  . q{, '%Y-%m-%d')};
            }
            if (   $resolved->{type} eq 'utc_datetime'
                || $resolved->{type} eq 'epoch_datetime' )
            {
                my $timezone = $self->_read_timezone;
                local $self->{_suppress_field_timezone} = 1;
                local $self->{_timezone};
                my $instant_sql = $computed
                  // sub { $self->_compile_expression( $domain, $field, $params ) };
                return $self->_compile_iso8601_instant_sql( $instant_sql,
                    $timezone, $params, );
            }
            return
                'STRFTIME('
              . $self->_compile_expression( $domain, $field, $params )
              . q{, '%Y-%m-%dT%H:%M:%S')};
        }
        if ( $format =~
/\A(?:rfc3339_millis|epoch_seconds|epoch_milliseconds|timezone_offset)\z/
          )
        {
            my $timezone = $self->_read_timezone;
            local $self->{_suppress_field_timezone} = 1;
            local $self->{_timezone};

            # Each occurrence is compiled with its own ordered bindings.
            # Group-expression reuse is handled by the shared compiler.
            my $instant_sql = sub {
                my $sql =
                    $computed
                  ? $computed->()
                  : $self->_compile_expression( $domain, $field, $params );

                # DuckDB 2.0 makes DATE AT TIME ZONE a TIMESTAMPTZ_NS, which
                # EPOCH does not take; from TIMESTAMP it is the same instant on
                # every version.
                $sql = "CAST($sql AS TIMESTAMP)" if $resolved->{type} eq 'date';
                if (  !$computed
                    && $resolved->{type} ne 'utc_datetime'
                    && $resolved->{type} ne 'epoch_datetime' )
                {
                    if ( defined($timezone) && $timezone ne 'UTC' ) {
                        push @$params, $timezone;
                        $sql = '('
                          . $sql
                          . ' AT TIME ZONE '
                          . $self->placeholder( scalar @$params ) . ')';
                    }
                    else {
                        $sql = '(' . $sql . q{ AT TIME ZONE 'UTC')};
                    }
                }
                return $sql;
            };
            return 'CAST(FLOOR(EPOCH(' . $instant_sql->() . ')) AS BIGINT)'
              if $format eq 'epoch_seconds';
            return
                'CAST(FLOOR(EPOCH('
              . $instant_sql->()
              . ') * 1000) AS BIGINT)'
              if $format eq 'epoch_milliseconds';
            return $self->_compile_timezone_offset_sql( $instant_sql,
                $timezone, $params )
              if $format eq 'timezone_offset';
            return $self->_compile_rfc3339_instant_sql( $instant_sql,
                $timezone, $params, 1, );
        }
        my $local = sub {
            return $computed
              ? $self->_shown_instant_sql( $computed->(), $params )
              : $self->_compile_expression( $domain, $field, $params );
        };
        my $field_sql = $local->();
        if ( $format eq 'quarter' ) {
            my $quarter_sql = $local->();
            return
              "STRFTIME($field_sql, '%Y') || '-Q' || QUARTER($quarter_sql)";
        }
        return "STRFTIME($field_sql, '$formats{$format}')";
    }
    return $self->SUPER::_compile_dialect_expression( $domain, $expression,
        $params );
}

# A naive TIMESTAMP holding UTC becomes TIMESTAMPTZ.
sub _compile_naive_utc_instant_sql {
    my ( $self, $sql ) = @_;
    return '(' . $sql . q{ AT TIME ZONE 'UTC')};
}

sub _current_date_shortcuts { return 1 }
sub _months_interval_sql    { return 'TO_MONTHS(' . int( $_[1] ) . ')' }
sub _month_day_sql          { return "STRFTIME($_[1], '%m-%d')" }

sub _compile_timezone_sql {
    my ( $self, $sql, $type, $timezone, $params ) = @_;

    # Keep storage conversion separate from presentation-zone conversion.
    $sql = 'TO_TIMESTAMP(' . $sql . ')' if $type eq 'epoch_datetime';
    push @$params, $timezone;
    return
        '('
      . $sql
      . ' AT TIME ZONE '
      . $self->placeholder( scalar @$params ) . ')';
}

sub _numeric_epoch_bound_sql {
    my ( $self, $bound, $value ) = @_;
    return $bound if $value =~ /\A-?\d+\z/;
    my ( $whole, $fraction ) = $value =~ /\A-?(\d+)\.(\d+)\z/;
    Selecto::Error->throw( 'invalid_query',
        'epoch bound exceeds exact decimal precision' )
      unless defined($fraction) && length($whole) + length($fraction) <= 38;
    return 'CAST(' . $bound . ' AS DECIMAL(38,' . length($fraction) . '))';
}

sub _validate_instant_timezone { return; }

sub _zoned_timestamps { return 1; }

sub _text_instant_sql {
    my ( $self, $text, $params ) = @_;
    return $self->_zoned_text_instant_sql(
        sub { return "REGEXP_MATCHES($_[0], $_[1])"; },
        $text, $params );
}

sub _compile_instant_bound { return shift->_compile_zoned_instant_bound(@_); }

sub _guard_instants { return shift->_guard_zoned_instants(@_); }

sub _compile_iso8601_instant_sql {
    my ( $self, $sql, $timezone, $params ) = @_;
    return $self->_compile_rfc3339_instant_sql( $sql, $timezone, $params, 0 );
}

sub _compile_rfc3339_instant_sql {
    my ( $self, $sql, $timezone, $params, $milliseconds ) = @_;
    my $pattern = $milliseconds ? '%Y-%m-%dT%H:%M:%S.%g' : '%Y-%m-%dT%H:%M:%S';
    return
        q{STRFTIME((}
      . $sql->()
      . q{ AT TIME ZONE 'UTC'), '}
      . $pattern
      . q{') || 'Z'}
      unless defined($timezone) && $timezone ne 'UTC';
    my $localized = sub {
        my $instant = $sql->();
        push @$params, $timezone;
        return
            '('
          . $instant
          . ' AT TIME ZONE '
          . $self->placeholder( scalar @$params ) . ')';
    };
    return
        'STRFTIME('
      . $localized->() . q{, '}
      . $pattern
      . q{') || }
      . $self->_compile_timezone_offset_sql( $sql, $timezone, $params );
}

sub _compile_timezone_offset_sql {
    my ( $self, $sql, $timezone, $params ) = @_;
    unless ( defined($timezone) && $timezone ne 'UTC' ) {
        my $instant = $sql->();
        return q{CASE WHEN } . $instant
          . q{ IS NULL THEN NULL ELSE CAST('+00:00' AS TEXT) END};
    }
    my $localized = sub {
        my $instant = $sql->();
        push @$params, $timezone;
        return
            '('
          . $instant
          . ' AT TIME ZONE '
          . $self->placeholder( scalar @$params ) . ')';
    };
    my $offset = sub {
        return
            'EPOCH('
          . $localized->() . ' - ('
          . $sql->()
          . q{ AT TIME ZONE 'UTC'))};
    };
    my $sign_offset = $offset->();
    return
        q{CASE WHEN }
      . $sign_offset
      . q{ >= 0 THEN '+' ELSE '-' END || }
      . q{PRINTF('%02d:%02d', CAST(TRUNC(ABS(}
      . $offset->()
      . q{)/3600) AS BIGINT), }
      . q{CAST(TRUNC(ABS(}
      . $offset->()
      . q{) % 3600 / 60) AS BIGINT))};
}

sub _compile_related_collection_sql {
    my ( $self, $spec ) = @_;
    my $aggregate =
      'JSON_GROUP_ARRAY('
      . $self->_related_collection_record_sql( $spec, 'JSON_OBJECT' ) . ')';
    return $self->_related_collection_aggregate_sql( $aggregate, $spec->{from},
        $spec->{where}, q{'[]'}, );
}

# A map or array may be kept as JSON text, which would nest as a string. This
# cast parses a text and converts a list, struct or map.
sub _related_collection_value_sql {
    my ( $self, $field ) = @_;
    my $sql = $self->SUPER::_related_collection_value_sql($field);
    return $sql
      if $field->{stringify}
      || $field->{nested}
      || !Selecto::SQL::_structured_type( $field->{type} );
    return "CAST($sql AS JSON)";
}

sub _related_collection_text_sql {
    my ( $self, $sql ) = @_;
    return "CAST($sql AS VARCHAR)";
}

# DuckDB's own BEGIN, COMMIT and ROLLBACK statements control a managed
# write. A BEGIN that fails (the host opened a transaction with raw SQL) is
# not rolled back.
sub _begin_transaction { return $_[0]->_transaction_statement('BEGIN'); }

# DuckDB turns the COMMIT of a failed transaction into a ROLLBACK and reports
# success, so the transaction is asked first.
sub _commit_transaction {
    my ($self) = @_;
    my $dbh = $self->dbh;
    Selecto::Error->throw(
        'query_error',
        'the transaction had already failed: the database rolled it back',
        { cause => 'database_error', commit_state => 'rolled_back' }
      )
      if eval { $dbh->isa('DBI::db') }
      && !eval { defined( $dbh->do('SELECT 1') ) };
    return $self->_transaction_statement('COMMIT');
}

# (A COMMIT that DuckDB refused has ended the transaction.)
sub _rollback_transaction {
    my ($self) = @_;
    my $refused = $self->{_selecto_commit_refused};
    return if eval { $self->_transaction_statement('ROLLBACK'); 1 } || $refused;
    die $@;
}

# A conflict or a constraint found at COMMIT, not a failure to write the file.
sub _commit_refused {
    my ( $self, $error, $cause ) = @_;
    return 1 if $self->SUPER::_commit_refused($error);
    my ( $type, $message ) = _error_parts($cause);
    return $type  =~ /\A(?:Constraint|TransactionContext)\z/
      && $message !~ /\b(?:IO|Fatal|Internal) Error\b|\bCould not\b/i ? 1 : 0;
}

sub _transaction_statement {
    my ( $self, $sql ) = @_;
    defined( $self->dbh->do($sql) )
      or die Selecto::SQL::_dbi_error( $self->dbh, "database $sql failed" );
    return;
}

# a read on its own is a READ ONLY transaction that ends in ROLLBACK, so a
# view's nextval is refused. Inside an open transaction, the host's or a managed
# write's, there is nothing to wrap the read in, as DuckDB has no savepoints: it
# runs as written, and has no triggers or procedures to reach, so a sequence is
# all it can change there. A hand-built statement whose text says it writes
# refuses. A stream can end at execute: the driver holds the whole result by
# then. Trying BEGIN to find out would abort the open transaction, so the check is
# that two statements share a transaction id.
sub _read_transaction {
    my ( $self, $statement, $work ) = @_;
    $self->_assert_connection_usable;
    $self->_admit_hand_built($statement);
    my $inside = $self->_read_inside_transaction;
    $self->_stop_extension_downloads;
    if ($inside) {
        $self->_refuse_hand_built_write($statement);
        return $work->();
    }
    unless (
        eval {
            $self->_transaction_statement('BEGIN TRANSACTION READ ONLY');
            1;
        }
      )
    {
        my $error = $self->_transaction_control_error($@);

        # The earlier identity check established that no host transaction was
        # open. BEGIN may nevertheless have succeeded before an interruption.
        my $inside;
        if ( eval { $inside = $self->_read_inside_transaction; 1 } ) {
            eval { $self->_end_read_transaction } if $inside;
        }
        else {
            my $dbh = $self->dbh;
            Selecto::Adapter::_quarantine_handle($dbh);
            eval { local $dbh->{PrintError} = 0; $dbh->disconnect };
        }
        die $error;
    }
    my $value;
    my $ok     = eval { $value = $work->(); 1 };
    my $error  = $@;
    my $ended  = eval { $self->_end_read_transaction($value); 1 };
    my $ending = $@;
    die $error                                     unless $ok;
    die $self->_transaction_control_error($ending) unless $ended;
    return $value;
}

sub _end_read_transaction {
    my ( $self, $value ) = @_;
    return if eval { $self->_rollback_transaction; 1 };
    my $error = $self->_transaction_control_error($@);

    # A materialized stream has not reached the caller yet. Finish its statement
    # before discarding the connection whose owned transaction did not end.
    eval { $value->close }
      if defined( blessed($value) ) && $value->isa('Selecto::Stream');
    my $dbh       = $self->dbh;
    my $discarded = $dbh->{private_selecto_quarantined};
    Selecto::Adapter::_quarantine_handle($dbh);
    eval { local $dbh->{PrintError} = 0; $dbh->disconnect }
      if !$discarded && eval { $dbh->{Active} };
    die $error;
}

sub _read_inside_transaction {
    my ($self) = @_;
    my $dbh = $self->dbh;
    return 1 unless $dbh->{AutoCommit};

    # (An aborted transaction answers neither, and the read will say so itself;
    # any other failure is not an answer.)
    my @ids;
    unless (
        eval {
            local $dbh->{PrintError} = 0;
            @ids = map { $dbh->selectrow_array('SELECT txid_current()') } 1, 2;
            1;
        }
      )
    {
        my $error = $@;
        die $error if defined( blessed($error) );
        return 1   if "$error" =~ /Current transaction is aborted/;
        die $self->normalize_error($error);
    }
    return
         @ids == 2
      && defined( $ids[0] )
      && defined( $ids[1] )
      && $ids[0] ne $ids[1] ? 0 : 1;
}

sub execute_query {
    return Selecto::DieScope::selecto( \&execute_query,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $statement, @options ) = @_;
    my %context_options = @options;
    local $self->{_selecto_db_context} =
      exists( $context_options{db_context} )
      ? Selecto::DBContext->validate( $self, $context_options{db_context} )
      : $self->{_selecto_db_context};
    $self->_execution_db_context;
    return $self->_read_transaction( $statement,
        sub { $self->SUPER::execute_query( $statement, @options ) } );
}

sub stream_query {
    return Selecto::DieScope::selecto( \&stream_query,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $statement, @options ) = @_;
    my %context_options = @options;
    local $self->{_selecto_db_context} =
      exists( $context_options{db_context} )
      ? Selecto::DBContext->validate( $self, $context_options{db_context} )
      : $self->{_selecto_db_context};
    $self->_execution_db_context;
    return $self->_read_transaction( $statement,
        sub { $self->SUPER::stream_query( $statement, @options ) } );
}

# DuckDB has no savepoints, so a managed write cannot run inside a
# transaction the host holds open without committing or discarding the
# host's work. It is refused instead.
# External mode runs the write directly: DuckDB has no savepoints, so a
# write that Selecto could refuse after its statement changed rows would
# leave that DML for the host to commit. Such writes are refused before any
# DML (_refuse_unverifiable_external); the rest run directly.
sub _external_transaction {
    my ( $self, $operation ) = @_;
    return $operation->();
}

# Whether a refusal could follow DML that changed rows. Selecto's
# post-statement checks on this adapter are the cardinality check (an
# expected count or declared cardinality, and the engine's row ceiling), the
# foreign-key guard check and the RETURNING row check; the last two refuse
# only when nothing was affected, but for the check of a generated key. A count check is harmless only when no
# affected row count from 1 up to the most the write can reach could fail
# it: an insert or upsert reaches one row, an update or delete the identity
# bound of its predicate on the governing primary key (unbounded without
# one).
sub _post_statement_refusable {
    my ( $self, $command ) = @_;
    return 1 if Selecto::SQL::_generated_guards($command);
    my $bounds = $self->_validate_write_cardinality($command);
    my ( $minimum, $maximum ) = ( $bounds->{minimum} // 0, $bounds->{maximum} );
    my $operation = $command->operation;
    my $reach;
    if ( $operation eq 'insert' || $operation eq 'upsert' ) {
        $reach = 1;
    }
    elsif (
        exists $command->metadata->{__selecto_primary_key}
        && $self->_enforced_unique_key_duckdb(
            $command->relation, $command->metadata->{__selecto_primary_key}
        )
      )
    {
        my $primary   = $command->metadata->{__selecto_primary_key};
        my @keys      = ref($primary) eq 'ARRAY' ? @$primary : ($primary);
        my $predicate = Selecto::QueryEnforcement::combine(
            $command->predicate,
            $command->scope_predicate,
            defined( $command->query_enforcement )
            ? $command->query_enforcement->predicate
            : undef
        );
        $reach = 1;
        for my $key (@keys) {
            my $bound = Selecto::SQL::_write_identity_bound( $predicate, $key );
            if ( !defined $bound ) { $reach = undef; last }
            $reach *= $bound;
        }
    }
    return 1 if $minimum > 1      && ( !defined($reach) || $reach >= 1 );
    return 1 if defined($maximum) && ( !defined($reach) || $reach > $maximum );
    return 0;
}

# True when the declared key contains every column of an enforced PRIMARY
# KEY, or of a UNIQUE constraint whose columns are all NOT NULL, on the
# relation the write resolves to: a session temporary table shadows first,
# then the current database's current schema; other schemas and ATTACHed
# databases never match, and a view or unknown relation is not keyed. Any
# catalog failure counts as not enforced (the write's reach is then
# unbounded).
sub _enforced_unique_key_duckdb {
    my ( $self, $relation, $primary ) = @_;
    my @keys = grep { defined && !ref }
      ref($primary) eq 'ARRAY' ? @$primary : ($primary);
    return 0 unless @keys && defined($relation) && !ref($relation);
    my %want     = map { ( lc($_) => 1 ) } @keys;
    my $dbh      = $self->dbh;
    my $enforced = eval {
        my ( $database, $schema, $table ) = $dbh->selectrow_array(
            q{
            SELECT database_name, schema_name, table_name FROM duckdb_tables()
            WHERE lower(table_name) = lower(?)
              AND ((database_name = 'temp' AND schema_name = 'main')
                OR (database_name = current_database() AND schema_name = current_schema()))
            ORDER BY CASE WHEN database_name = 'temp' THEN 0 ELSE 1 END LIMIT 1},
            undef, "$relation"
        );
        return 0 unless defined $table;

        # A schema search path other than the default can resolve the name
        # elsewhere: not proven.
        my ($search_path) =
          $dbh->selectrow_array(q{SELECT current_setting('search_path')});
        return 0 if defined($search_path) && $search_path ne '';
        my ( %nullable, %text );
        for my $row (
            @{
                $dbh->selectall_arrayref(
                    q{
            SELECT column_name, is_nullable, data_type FROM duckdb_columns()
            WHERE database_name = ? AND schema_name = ? AND table_name = ?},
                    undef, $database, $schema, $table
                )
            }
          )
        {
            $nullable{ lc $row->[0] } = $row->[1] ? 1 : 0;

            # DuckDB compares a text key under its collation (COLLATE NOCASE,
            # default_collation) and casts it to a literal's type ('01' = 1),
            # so a text key never identifies at most one row per value.
            $text{ lc $row->[0] } = ( $row->[2] // '' ) =~
              /CHAR|TEXT|STRING|BLOB|BYTEA|BINARY|BIT|JSON|ENUM/i ? 1 : 0;
        }
        my %constraints;
        for my $row (
            @{
                $dbh->selectall_arrayref(
                    q{
            SELECT constraint_index, constraint_type, unnest(constraint_column_names) FROM duckdb_constraints()
            WHERE database_name = ? AND schema_name = ? AND table_name = ?
              AND constraint_type IN ('PRIMARY KEY', 'UNIQUE')}, undef,
                    $database, $schema, $table
                )
            }
          )
        {
            my ( $index, $type, $column ) = @$row;
            my $entry = $constraints{$index} //=
              { primary => $type eq 'PRIMARY KEY', columns => [] };
            push @{ $entry->{columns} }, lc( $column // '' );
        }
        for my $entry ( values %constraints ) {
            my @columns = @{ $entry->{columns} };
            next unless @columns;
            return 1 unless grep {
                     !$want{$_}
                  || ( $text{$_} // 1 )
                  || ( !$entry->{primary} && ( $nullable{$_} // 1 ) )
            } @columns;
        }
        0;
    };
    return $enforced ? 1 : 0;
}

# Any check at all: in a batch or graph a later command's refusal, even one
# that changes nothing itself, leaves the earlier commands' DML behind.
sub _post_statement_checked {
    my ($command) = @_;
    return
         defined( $command->expected_count )
      || exists( $command->metadata->{expected_cardinality} )
      || @{ $command->foreign_key_guards }
      || exists( $command->metadata->{__selecto_primary_key} )
      || @{ $command->metadata->{returning} // [] };
}

# External mode and a transaction_handler run the write directly in a
# transaction Selecto does not own, with no savepoint to undo it.
sub _writes_without_savepoint {
    my ($self) = @_;
    return ( $self->transaction_mode // '' ) eq 'external'
      || defined( $self->transaction_handler );
}

sub _refuse_unverifiable_external {
    my ( $self, @commands ) = @_;
    return unless $self->_writes_without_savepoint;
    my $refusable =
      @commands > 1
      ? grep { _post_statement_checked($_) } @commands
      : grep { $self->_post_statement_refusable($_) } @commands;
    Selecto::Error->throw(
        'transaction_unavailable',
'DuckDB has no savepoints: in external or handler mode a write that could be refused after its statement cannot undo its DML',
        { reason => 'no_savepoints' }
    ) if $refusable;
    return;
}

sub execute_write_unsafe {
    return Selecto::DieScope::selecto( \&execute_write_unsafe,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $command ) = @_;
    $self->_assert_connection_usable;
    $self->_refuse_unverifiable_external($command)
      if blessed($command) && $command->isa('Selecto::Write::Command');
    $self->_stop_extension_downloads;
    return $self->SUPER::execute_write_unsafe($command);
}

sub execute_batch_unsafe {
    return Selecto::DieScope::selecto( \&execute_batch_unsafe,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $batch ) = @_;
    $self->_assert_connection_usable;
    $self->_refuse_unverifiable_external( @{ $batch->commands } )
      if blessed($batch) && $batch->can('commands');
    $self->_stop_extension_downloads;
    return $self->SUPER::execute_batch_unsafe($batch);
}

sub execute_graph_unsafe {
    return Selecto::DieScope::selecto( \&execute_graph_unsafe,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $graph ) = @_;
    $self->_assert_connection_usable;
    if (   blessed($graph)
        && $graph->can('nodes')
        && $self->_writes_without_savepoint )
    {
        my @nodes = @{ $graph->nodes };

        # A later node's binding or check can fail after an earlier node ran.
        Selecto::Error->throw(
            'transaction_unavailable',
'DuckDB has no savepoints: in external or handler mode a multi-node graph cannot undo its own DML',
            { reason => 'no_savepoints' }
        ) if @nodes > 1;
        $self->_refuse_unverifiable_external( map { $_->{command} } @nodes );
    }
    $self->_stop_extension_downloads;
    return $self->SUPER::execute_graph_unsafe($graph);
}

# A transaction_handler's work runs directly: DuckDB has no savepoints.
sub _handler_unit {
    my ( $self, $operation ) = @_;
    return $operation->();
}

# A write inside a transaction that this adapter began (the checks of a graph's
# rules and its statements are one unit) has no savepoint of its own: it joins
# that transaction, and once it fails the whole transaction can only be undone.
sub _own_transaction {
    my ( $self, $operation, @begun ) = @_;
    local $self->{_selecto_duckdb_unit} = {};
    my $unit = $self->{_selecto_duckdb_unit};
    return $self->SUPER::_own_transaction(
        sub {
            my $value = $operation->();
            die $unit->{failure} if exists $unit->{failure};
            return $value;
        },
        @begun
    );
}

sub _managed_transaction {
    my ( $self, $operation ) = @_;
    my $unit = $self->{_selecto_duckdb_unit}
      or return $self->SUPER::_managed_transaction($operation);
    my $value;
    return $value if eval { $value = $operation->(); 1 };
    $unit->{failure} //= $@;
    die $@;
}

sub _savepoint_transaction {
    my ($self) = @_;
    Selecto::Error->throw(
        'transaction_unavailable',
'DuckDB has no savepoints: in external mode a write that reads and checks stored rows first cannot undo its DML',
        { reason => 'no_savepoints' }
    ) if ( $self->transaction_mode // '' ) eq 'external';
    Selecto::Error->throw(
        'invalid_adapter',
'DuckDB has no savepoints; inside an open transaction use transaction_mode external',
    );
}

1;

__END__

=head1 NAME

Selecto::DuckDB - DuckDB adapter

=head1 SYNOPSIS

  my $dbh = DBI->connect('dbi:DuckDB:dbname=:memory:', '', '',
      {RaiseError => 1, PrintError => 0, AutoCommit => 1});
  my $adapter = Selecto->adapter(duckdb => (dbh => $dbh));

=head1 DESCRIPTION

Registered as C<duckdb>; needs L<DBD::DuckDB> 0.16 or newer. It writes a
plain name (lowercase letters, digits and underscores, not a keyword) bare,
double-quotes every other name, and uses numbered C<$1> parameters.

Supported: transactions, CTEs and recursive CTEs, window functions, set
operations, C<ROLLUP> (with C<prefers_additive_rollup> returning C<0> so SPA
rollups keep native C<GROUP BY ROLLUP>), streaming, computed value expressions and
C<json_text>, and writes with C<RETURNING> and write graphs. Lateral joins,
JSON and array rowsets, array predicates, full-text search and row locks fail
closed.

A write graph whose domain bounds a collection (C<min_items>, C<max_items>,
C<unique_by>) counts the stored rows and writes in one transaction. In external
mode it is refused before any statement (C<transaction_unavailable>), as is every
graph of more than one node.

DuckDB downloads a missing extension by itself. The adapter turns that off
(C<autoinstall_known_extensions>) for the whole database before its first
statement, or refuses with C<invalid_connection> where it cannot. Install the
extensions you need, or keep the downloads:

  my $adapter = Selecto->adapter(duckdb => (dbh => $dbh, extension_downloads => 1));

DuckDB has no savepoints. A managed write on a handle with C<AutoCommit> off
fails with C<invalid_adapter> instead of committing or discarding the host's
work; use C<< transaction_mode => 'external' >> there (see
L<Selecto::SQL/transaction_mode>). In external mode, and under a
C<transaction_handler>, a write runs directly in the host's transaction, so one that Selecto could refuse after its statement
changed rows is refused before any DML with C<transaction_unavailable>
(details C<< {reason => 'no_savepoints'} >>): a single write whose expected
count or declared C<expected_cardinality> (or the engine's row ceiling)
could fail for some affected count from 1 up to the rows it can reach (one
for an insert or upsert, the primary-key identity bound of an update's or
delete's predicate when that key is an enforced PRIMARY KEY or NOT NULL
UNIQUE constraint of the resolved table whose columns are all non-text
(a text key is compared under its collation and cast to a literal's type)
and the schema search path is the default; unbounded otherwise), a batch of more than one
command when any carries an expected count, declared cardinality,
foreign-key guards, RETURNING or engine governance, and any graph of more
than one node. Foreign-key guard and RETURNING checks refuse only when
nothing was affected, so a single guarded write still runs. Writes that
cannot be refused after their statement run directly as before; for
example C<expected_count => 1> on an update by primary key.

Tenant, trusted and host-scope identity is decided by the catalog type of
the column the statement binds (C<typeof>, so a temporary table, the
search path and case folding resolve as in the statement itself): an
integer column compares by exact value with a canonical integer literal
only, VARCHAR by its UTF-8 bytes (no column collation or
C<default_collation> applies), UUID by value and BOOLEAN with a boolean
literal. Any other type is refused with C<query_rule_not_evaluable>
(details C<< {reason => 'identity_column_type'} >>); a fractional or
exponent literal on an integer column with reason C<inexact_number>. This
covers the engine tenant, writes.scope tenants, required tenant pins, the
host's scope and trusted predicates, association and bridge where pins,
scope keys, tenant pairs and member correlations, for reads and writes,
under C<=>, C<< <> >>, C<IN> and C<NOT IN>. Ranges in that scope compare
VARCHAR by bytes and integer or DECIMAL (scale up to 18) columns by exact
value; a floating column, a wider DECIMAL or a non-numeric literal is
refused (C<inexact_text>, C<decimal_scale>). A query member whose output is
joined or correlated with its root as identity groups its keys by their
bytes too. Ordinary caller filters on other columns keep DuckDB's own
semantics, collation included.

DBD::DuckDB 0.16 decodes some timestamps and decimals inexactly and infers
numeric-looking strings as floating point. The adapter works around this
without patching the driver: scalar parameters are bound as C<VARCHAR>,
governed numeric comparisons cast each parameter to its own exact
C<DECIMAL> scale, and results pass through an adapter-owned final projection
that carries dates, timestamps and decimals as server-rendered text. Scalar
booleans are returned as 0 or 1. Values inside nested list or struct values
are not repaired. The
details are in F<docs/duckdb-result-transport.md> in the distribution.

Of the constraint kinds only a unique violation is classified
(C<database_unique_violation>); a check, not-null or foreign-key failure is
C<query_error>. DuckDB repeats written values in its messages, so an error
is read only from the start of its text, as C<Type Error: message> or as
the JSON object that C<SET errors_as_json = true> produces. The fields of
a unique violation are given for a key of one field, for the domain's
primary key and for a key declared in C<writes.unique_keys>; another key
of several fields gives none, because DuckDB prints the key's values
beside its field names and a value can look like a further field.

=head1 SEE ALSO

L<Selecto>, L<Selecto::SQL>, L<DBD::DuckDB>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
