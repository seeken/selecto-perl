package Selecto::MySQLFamily;

use Selecto::DieScope ();
use Mojo::Base 'Selecto::SQL';
use Selecto::Error                ();
use Selecto::Identifier           ();
use Selecto::QueryEnforcement     ();
use Selecto::Write                ();
use JSON::PP                      ();
use Cpanel::JSON::XS              ();
use Selecto::ExactMath            ();
use Selecto::Expression           ();
use Selecto::InsertAdmission      ();
use Selecto::SQL::RollupEmulation ();
use Scalar::Util                  qw(blessed refaddr);

# Milliseconds for a read of a public caller; 0 is no limit.
has public_read_timeout_ms => 5000;

sub new {
    return Selecto::DieScope::selecto( \&new, [], @_ ) if $SIG{__DIE__};
    my ( $class, @args ) = @_;
    my $self = $class->SUPER::new(@args);
    my $ms   = $self->public_read_timeout_ms;
    Selecto::Error->throw( 'invalid_adapter',
        'public_read_timeout_ms must be a whole number of milliseconds' )
      unless defined($ms) && !ref($ms) && "$ms" =~ /\A(?:0|[1-9]\d{0,8})\z/;
    return $self;
}

# MariaDB's subquery (expression) cache keys a correlated subquery's outer
# references under their collation, so a byte-exact correlation reuses the
# result computed for 't7' when the outer row holds 'T7' or 't7 '. Every
# statement the library sends to MariaDB turns the cache off for that
# statement only (the host's session is unchanged).
#
# The rest are settings that cut an answer short with no error. A host's
# sql_select_limit stops any statement without a LIMIT of its own, catalog reads
# included. group_concat_max_len cuts JSON_ARRAYAGG to valid JSON that is merely
# short (this is the server's maximum; max_allowed_packet still bounds it). The
# recursion limit is 1000 by default. A recursion that declares max_depth stops
# there on its own, so the limit fits that depth. One that does not keeps a bound,
# not the maximum: a cycle in the data would run until something stopped it, and
# this answers deep hierarchies and stops a cycle in a known number of steps. What
# is still cut is refused by _result_cut, never answered: which is why the server
# must keep every warning, not the 64 it keeps by default. (Every value here must be
# valid on the server: past its range one is an error under a strict sql_mode.)
my $WARNING_CAP = 65_535;
my $MARIADB_STATEMENT =
    q{SET STATEMENT optimizer_switch='subquery_cache=off', }
  . q{sql_select_limit=18446744073709551615, group_concat_max_len=1073741824, }
  . qq{max_error_count=$WARNING_CAP, max_recursive_iterations=};

# MySQL's way to the same end, on a generated read's main query block.
my $MYSQL_LIFT            = "/*+ SET_VAR(max_error_count=$WARNING_CAP) */";
my $MARIADB_RECURSION     = 10_000;
my $MARIADB_RECURSION_MAX = 4_294_967_295;

# After the main SELECT: the first outside any parentheses past a WITH list, or the
# very first otherwise (a parenthesized union carries the hint in its first block).
# With none found the text goes as it is, and _result_cut does not count on the lift.
sub _lift_warning_cap {
    my ($sql) = @_;
    my ( $depth, $with ) = ( 0, undef );

# (Comments are skipped like space: one before the WITH, a query_id say, must not
# hide it, and one that says SELECT is not the verb.)
    while ( $sql =~
m{\G(?:\s+|/\*.*?\*/|--[^\n]*|\#[^\n]*|`(?:[^`]|``)*`|'(?:[^'\\]|\\.|'')*'|"(?:[^"\\]|\\.|"")*"|(\()|(\))|(\w+)|.)}gs
      )
    {
        $depth++ if defined $1;
        $depth-- if defined $2;
        next unless defined $3;
        $with //= uc($3) eq 'WITH' ? 1 : 0;
        next unless uc($3) eq 'SELECT' && ( !$with || !$depth );
        substr( $sql, pos($sql), 0 ) = " $MYSQL_LIFT";
        return $sql;
    }
    return $sql;
}

sub _statement_sql {
    my ( $self, $sql, $depth ) = @_;
    return $sql unless $self->name eq 'mariadb';
    my $iterations = $MARIADB_RECURSION;
    $iterations =
      $depth >= $MARIADB_RECURSION_MAX ? $MARIADB_RECURSION_MAX : $depth + 1
      if defined($depth) && $depth >= $iterations;
    return "$MARIADB_STATEMENT$iterations FOR $sql";
}

# A host's hand-built statement goes as written.
sub _query_transport_sql {
    my ( $self, $statement ) = @_;
    return $statement->sql if Selecto::SQL::_hand_built($statement);
    return _lift_warning_cap( $statement->sql ) if $self->name eq 'mysql';
    return $self->_statement_sql( $statement->sql,
        $statement->{_selecto_recursion_depth} );
}

# a hand-built read runs in the host's session, whatever that session's time zone
# or sql_mode, with no relation guard. Only whose transaction this is matters to it.
sub _hand_built_session {
    my ($self) = @_;
    $self->_assert_connection_usable;
    my $dbh = $self->{dbh};
    my $autocommit;
    my $ok = eval {
        local $dbh->{PrintError} = 0;
        local $dbh->{RaiseError} = 1;
        ($autocommit) =
          $dbh->selectrow_array('SELECT @@SESSION.autocommit LIMIT 1');
        1;
    };
    die $self->normalize_error($@) unless $ok;
    return [ undef, undef, $autocommit ];
}

sub placeholder {
    my ( $self, $index ) = @_;
    Selecto::Error->throw( 'invalid_query',
        'placeholder index must be positive' )
      unless defined($index) && "$index" =~ /\A[1-9]\d*\z/;
    return '?';
}

sub quote_identifier {
    my ( $self, $identifier ) = @_;
    my $quoted = defined($identifier) ? "$identifier" : '';
    $quoted =~ s/`/``/g;
    return "`$quoted`";
}

# Every name in generated SQL is quoted; see Selecto::SQL::_name_speller.
*_sql_name = Selecto::SQL::_name_speller( \&quote_identifier, 0 );

sub normalize_type {
    my ( $self, $name ) = @_;
    return {
        int      => 'integer',
        decimal  => 'decimal',
        datetime => 'naive_datetime',
    }->{ lc "$name" } // 'unknown';
}

# Minimum server versions per feature: [MySQL, MariaDB]. A feature whose
# entry is undef for this server is not available on it at all.
my %FEATURE_VERSIONS = (
    cte              => [ [ 8, 0, 1 ], [ 10, 2, 2 ] ],
    recursive_cte    => [ [ 8, 0, 1 ], [ 10, 2, 2 ] ],
    window_functions => [ [ 8, 0, 2 ], [ 10, 2, 0 ] ],

    # INTERSECT and EXCEPT; UNION is older.
    set_operations     => [ [ 8, 0, 31 ], [ 10, 3, 0 ] ],
    set_operations_all => [ [ 8, 0, 31 ], [ 10, 5, 0 ] ],
    rollup             => [ [ 8, 0, 1 ],  [ 10, 2, 2 ] ],
    value_expressions  => [ [ 8, 0, 17 ], [ 10, 4, 0 ] ],

    # MariaDB has no LATERAL; its lateral joins are lowered (window functions).
    lateral_join => [ [ 8, 0, 14 ], [ 10, 2, 0 ] ],

    # JSON_TABLE, also used for array elements and exact containment.
    json_rowset      => [ [ 8, 0, 4 ], [ 10, 6, 0 ] ],
    array_rowset     => [ [ 8, 0, 4 ], [ 10, 6, 0 ] ],
    array_predicates => [ [ 8, 0, 4 ], [ 10, 6, 0 ] ],
    json_contains    => [ [ 8, 0, 4 ], [ 10, 6, 0 ] ],
    json_text        => [ [ 5, 7, 0 ], [ 10, 2, 3 ] ],
    json_exists      => [ [ 5, 7, 8 ], [ 10, 2, 3 ] ],

    # MySQL: JSON_ARRAYAGG as a window aggregate and correlated derived
    # tables; MariaDB: JSON_ARRAYAGG with ORDER BY and LIMIT.
    ordered_related_collections => [ [ 8, 0, 14 ], [ 10, 5, 0 ] ],
    bounded_related_collections => [ [ 8, 0, 14 ], [ 10, 5, 0 ] ],

    date_trunc             => [ [ 5, 7, 0 ], [ 10, 2, 0 ] ],
    statistical_aggregates => [ [ 5, 7, 0 ], [ 10, 2, 0 ] ],
    quantified_comparison  => [ [ 5, 7, 0 ], [ 10, 2, 0 ] ],

    # RIGHT JOIN everywhere; neither server has FULL JOIN (no entry).
    right_join => [ [ 5, 0, 0 ], [ 5, 0, 0 ] ],

    # InnoDB FULLTEXT indexes in boolean mode.
    text_search => [ [ 5, 7, 0 ], [ 10, 2, 0 ] ],
);

sub supports {
    return Selecto::DieScope::selecto( \&supports,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $feature ) = @_;
    $self->_assert_connection_usable;
    return 1
      if "$feature" eq 'transactions'
      || "$feature" eq 'stream'
      || "$feature" eq 'export_scalars';
    my $versions = $FEATURE_VERSIONS{"$feature"}                   or return 0;
    my $minimum  = $versions->[ $self->name eq 'mariadb' ? 1 : 0 ] or return 0;
    return $self->_server_version_at_least(@$minimum);
}

# The connected server's version, read once per handle. Feature checks fail
# closed when it cannot be read or does not belong to this adapter's server.
sub _server_version {
    my ($self) = @_;
    $self->_assert_connection_usable;
    my $dbh = $self->{dbh};
    return $self->{_selecto_server_version}
      if $self->{_selecto_server_version}
      && ( $self->{_selecto_server_dbh} // 0 ) == ( $dbh // 0 );
    my $text;
    my $ok = eval {
        local $dbh->{PrintError} = 0;
        ($text) =
          $dbh->selectrow_array( $self->_statement_sql('SELECT VERSION()') );
        1;
    };

    # Not knowing is not the same as an old server, least of all kept for later.
    die $self->normalize_error($@) if !$ok && eval { $dbh->isa('DBI::db') };
    my @version = defined($text)
      && "$text" =~ /\A(\d+)\.(\d+)\.(\d+)/ ? ( $1, $2, $3 ) : ();
    my $mariadb = defined($text) && "$text" =~ /mariadb/i ? 1 : 0;
    @version = ()
      if @version && $mariadb != ( $self->name eq 'mariadb' ? 1 : 0 );
    $self->{_selecto_server_dbh} = $dbh;
    return $self->{_selecto_server_version} = \@version;
}

sub _server_version_at_least {
    my ( $self, @minimum ) = @_;
    my $version = $self->_server_version;
    return 0 unless @$version;
    for my $index ( 0 .. 2 ) {
        return 1 if $version->[$index] > $minimum[$index];
        return 0 if $version->[$index] < $minimum[$index];
    }
    return 1;
}

# Neither server orders rollup NULLs with NULLS FIRST/LAST, and MariaDB has
# no GROUPING(): rollups compile as UNION ALL grouping branches.
sub _numeric_epoch_bound_sql {
    my ( $self, $bound, $value ) = @_;
    return $bound if $value =~ /\A-?\d+\z/;
    my ( $whole, $fraction ) = $value =~ /\A-?(\d+)(?:\.(\d+))?\z/;
    my $scale = length( $fraction // '' );
    Selecto::Error->throw( 'invalid_query',
        'epoch bound exceeds exact decimal precision' )
      unless defined($whole) && length($whole) + $scale <= 65 && $scale <= 30;
    return 'CAST(' . $bound . ' AS DECIMAL(65,' . $scale . '))';
}

sub _compile_timezone_sql {
    my ( $self, $sql, $type, $timezone ) = @_;
    Selecto::Error->throw( 'unsupported_feature',
        'adapter requires UTC for query timezones' )
      unless $timezone eq 'UTC';
    return $type eq 'epoch_datetime' ? $self->_epoch_instant_sql($sql) : $sql;
}

sub _epoch_instant_sql { return "FROM_UNIXTIME($_[1])"; }

# A date or a time without a zone is an instant only in the zone of the query, and
# neither server is asked about zones. Elapsed time from or to one is refused in
# any zone other than UTC. Two instants are as far apart in every zone.
sub _duration_instant_sql {
    my ( $self, $sql, $type ) = @_;
    Selecto::Error->throw( 'unsupported_feature',
'elapsed time from a date or a time without a zone requires UTC as the query timezone'
      )
      if $self->{_elapsed_operand}
      && ( $type // '' ) =~ /\A(?:date|wall)\z/
      && ( $self->{_timezone} // 'UTC' ) ne 'UTC';
    return "CAST($sql AS DATETIME(6))";
}

sub _compile_temporal_operand {
    my ( $self, $domain, $node, $params, $elapsed ) = @_;
    local $self->{_elapsed_operand} = $elapsed;
    return $self->SUPER::_compile_temporal_operand( $domain, $node, $params,
        $elapsed );
}

# A cast ignores a Z, and in MariaDB an offset too. CONVERT_TZ leaves a time
# outside the years of a TIMESTAMP as it is, so the offset is subtracted.
sub _text_instant_sql {
    my ( $self, $text ) = @_;
    my $offset = q{' *[+-][0-9]{2}(:?[0-9]{2})?$'};
    my $part   = sub {
        return
            q{CAST(RPAD(REPLACE(TRIM(REGEXP_SUBSTR(}
          . $text->()
          . qq{, $offset)), ':', ''), 5, '0') AS SIGNED)};
    };
    return
        q{CASE WHEN }
      . $text->()
      . q{ REGEXP '[0-9]:[0-9.]+ *[+-][0-9]{2}(:?[0-9]{2})?$'}
      . q{ THEN TIMESTAMPADD(MINUTE, -(}
      . $part->()
      . q{ DIV 100 * 60 + }
      . $part->()
      . q{ % 100), CAST(REGEXP_REPLACE(}
      . $text->()
      . qq{, $offset, '') AS DATETIME(6)))}
      . q{ ELSE CAST(REGEXP_REPLACE(}
      . $text->()
      . q{, ' *(Z|UTC)$', '') AS DATETIME(6)) END};
}

sub _elapsed_between_sql {
    my ( $self, $start, $end, $divisor ) = @_;
    return
"(CAST(TIMESTAMPDIFF(MICROSECOND, $start, $end) AS DECIMAL(38,10)) / ($divisor.0 * 1000000))";
}

sub _days_between_sql {
    my ( $self, $start, $end ) = @_;
    return "DATEDIFF(CAST($end AS DATE), CAST($start AS DATE))";
}

# Under REPEATABLE READ a plain read still shows the snapshot the transaction
# took before another writer committed, so a write that lost to that writer
# would find its revision unchanged and not be reported as stale. A locking
# read returns the committed row.
sub _row_revision_recheck_locks { return 1 }

sub _emulates_rollup { return 1; }

# Both servers sort NULL first ascending; results order NULLs as PostgreSQL.
sub _null_ordered_terms { return 1; }

# An untyped NULL (even inside the CASE of the empty grouping set) would make
# UNION ALL type the rolled-up column as text.
sub _rollup_typed_nulls { return 1; }

sub _compile_rollup {
    my ( $self, $domain, $query, %options ) = @_;
    return Selecto::SQL::RollupEmulation::compile(
        $self, $domain, $query,
        sub {
            my ( $position, $column, $direction, $nulls ) = @_;

            # Qualified by the derived table, never a caller-named FROM column.
            my $quoted = $self->quote_identifier('__selecto_rollup') . '.'
              . $self->quote_identifier($column);
            return "$position $direction" unless defined $nulls;

            # Both servers sort NULL first ascending and last descending.
            return (
                $quoted . ' IS NULL ' . ( $nulls eq 'first' ? 'DESC' : 'ASC' ) )
              . ", $position $direction";
        },
        %options
    );
}

sub _compile_selection_expression {
    my ( $self, $domain, $expression, $params, $compiled_selections, $options )
      = @_;
    my $formats  = $self->{_selecto_formats_active};
    my $position = $formats ? $self->{_selecto_selection_index}++ : undef;
    local $self->{_selecto_format_slot} =
         $formats
      && blessed($expression)
      && $expression->kind eq 'datetime_format' ? $position : undef;
    return Selecto::SQL::RollupEmulation::selection_expression(
        $self, $options,
        sub {
            return $self->_compile_expression( $domain, $expression, $params,
                $compiled_selections );
        }
    );
}

# Date and time formats are applied in Perl with DateTime::TimeZone: the
# servers' CONVERT_TZ silently leaves pre-1970 (and, on MariaDB, post-2038)
# values unconverted and stops DST after 2037. A format is therefore allowed
# only as a selection of the outermost statement, which selects the stored
# value with a marker and has its column formatted after execution; anywhere
# else (filters, grouping, ordering, nested sources, set operands, rollups)
# it is refused with unsupported_feature.
sub compile {
    return Selecto::DieScope::selecto( \&compile,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $domain, $query ) = @_;
    my $top = !$self->{_selecto_in_compile};
    local $self->{_selecto_in_compile} = 1;
    local $self->{_selecto_operation}  = 1;

    # Column data types read for zone-independent TIMESTAMP scope compares,
    # once per relation per compile.
    local $self->{_selecto_column_catalog} =
      $top ? {} : $self->{_selecto_column_catalog};
    my $scope =
         $top
      && blessed($query)
      && !@{ $query->set_operations } && $query->grouping_mode eq 'plain'
      ? { pending => 1, formatters => {} }
      : undef;
    local $self->{_selecto_format_scope} = $scope;
    local $self->{_selecto_formats_active};
    my $statement = $self->SUPER::compile( $domain, $query );
    $statement->{_selecto_formatters} = $scope->{formatters}
      if $scope && %{ $scope->{formatters} };
    return $statement;
}

sub _compile_single {
    my ( $self, $domain, $query, %options ) = @_;

    # A nested statement decides its own host predicates.
    local $self->{_selecto_in_host};
    my $scope = $self->{_selecto_format_scope};

    # A retargeted query compiles its selections in the inner call.
    return $self->SUPER::_compile_single( $domain, $query, %options )
      if $scope && $scope->{pending} && defined $query->retarget_spec;
    if ( $scope && $scope->{pending} && !$options{rollup_projection} ) {
        local $scope->{pending}                 = 0;
        local $self->{_selecto_formats_active}  = $scope;
        local $self->{_selecto_selection_index} = 0;
        return $self->SUPER::_compile_single( $domain, $query, %options );
    }
    local $self->{_selecto_formats_active};
    return $self->SUPER::_compile_single( $domain, $query, %options );
}

my $FORMAT_MARKER = 'selecto-format:';

sub _compile_datetime_format {
    my ( $self, $domain, $expression, $params ) = @_;
    my ( $field, $format, $timezone ) = @{ $expression->arguments };
    require Selecto::DateFormat;
    Selecto::Error->throw( 'invalid_query', 'datetime format is not available' )
      unless Selecto::DateFormat::valid($format);
    Selecto::Error->throw( 'invalid_query',
        'datetime format field must be a governed temporal field' )
      unless blessed($field)
      && $field->isa('Selecto::Expression')
      && ( $field->kind eq 'field' || $field->kind eq 'epoch_datetime' );
    my $source =
      $field->kind eq 'epoch_datetime' ? $field->arguments->[0] : $field;
    Selecto::Error->throw( 'invalid_query',
        'datetime format field must be a governed field' )
      unless blessed($source)
      && $source->isa('Selecto::Expression')
      && $source->kind eq 'field';
    my $type = $domain->resolve( $source->arguments->[0] )->{type} // '';
    Selecto::Error->throw( 'invalid_query',
        'datetime format requires a date or time field' )
      unless $type =~
      /\A(?:date|naive_datetime|datetime|utc_datetime|epoch_datetime)\z/;
    my $position = $self->{_selecto_format_slot};
    Selecto::Error->throw( 'unsupported_feature',
'MySQL-family date formats are available only as selected values of the outermost query'
    ) unless defined($position) && $self->{_selecto_formats_active};
    local $self->{_selecto_format_slot};
    $timezone //= $self->{_timezone};
    require Selecto::MySQLFamily::DateFormat;
    Selecto::Error->throw( 'invalid_query',
        'timezone must be a valid IANA timezone name' )
      if defined($timezone)
      && !Selecto::MySQLFamily::DateFormat::valid_zone($timezone);
    $self->{_selecto_formats_active}{formatters}{$position} = {
        format => "$format",
        type   => $type,
        ( defined($timezone) ? ( timezone => "$timezone" ) : () ),
    };
    local $self->{_suppress_field_timezone} = 1;
    local $self->{_timezone};
    my $sql = $self->_compile_expression( $domain, $source, $params );
    my $raw =
        $type eq 'date'           ? "DATE_FORMAT($sql, '%Y-%m-%d')"
      : $type eq 'epoch_datetime' ? "CAST($sql AS CHAR)"
      :                             "DATE_FORMAT($sql, '%Y-%m-%d %H:%i:%s.%f')";
    return "CONCAT('$FORMAT_MARKER', $raw)";
}

sub _apply_formatters {
    my ( $self, $statement, $result ) = @_;
    my $formatters = $statement->{_selecto_formatters} or return $result;
    require Selecto::MySQLFamily::DateFormat;
    for my $row ( @{ $result->{rows} } ) {
        for my $index ( keys %$formatters ) {
            next unless defined $row->[$index];
            my $value = "$row->[$index]";
            Selecto::Error->throw( 'query_error',
                'date format value is not marked' )
              unless $value =~ s/\A\Q$FORMAT_MARKER\E//;
            $row->[$index] = Selecto::MySQLFamily::DateFormat::format_value(
                $formatters->{$index}, $value );
        }
    }
    return $result;
}

# A read for a public caller (Selecto::Engine::assert_tenant_boundary) ends at the
# host's limit, or at the session's own where that is stricter. A budget that is open
# already is the limit. Whichever ends it, the caller gets one code.
sub _within_public_limit {
    my ( $self, $statement, $read ) = @_;
    my $ms = $self->public_read_timeout_ms;
    return $read->()
      unless $ms && blessed($statement) && $statement->{_selecto_public_read};
    require Selecto::QueryBudget;
    my ( $budget, $result );
    my $ok = eval {
        $budget = $self->begin_query_budget( timeout_ms => $ms )
          if !Selecto::QueryBudget->active( $self->dbh )
          && $self->query_budget_supported;
        $result = $read->();
        1;
    };
    my $error  = $@;
    my $closed = eval { $budget->close if $budget; 1 };
    my $failed = $@;
    if ( !$ok ) {
        Selecto::Error->throw( 'query_timeout', 'the query took too long' )
          if blessed($error)
          && $error->isa('Selecto::Error')
          && ( $error->details->{category} // '' ) eq 'query_canceled';
        die $error;
    }
    die $failed unless $closed;
    return $result;
}

sub stream_query {
    return Selecto::DieScope::selecto( \&stream_query,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $statement, %options ) = @_;
    local $self->{_selecto_db_context} =
      exists( $options{db_context} )
      ? Selecto::DBContext->validate( $self, $options{db_context} )
      : $self->{_selecto_db_context};
    $self->_execution_db_context;
    $self->_assert_connection_usable;
    local $self->{_selecto_operation} = 1;
    Selecto::Error->throw( 'unsupported_feature',
        'MySQL-family date formats cannot be streamed' )
      if blessed($statement) && $statement->{_selecto_formatters};
    my $hand = Selecto::SQL::_hand_built($statement);
    local $self->{_selecto_host_text} = $hand;
    my $state = $hand ? $self->_hand_built_session : $self->_require_session;

   # A stored result is produced in full at execute, so the read transaction can
   # end there, whatever the handle's mariadb_use_result says.
    my $stream = do {
        local $self->{dbh}{mariadb_use_result} = 0;
        $self->_within_public_limit(
            $statement,
            sub {
                $self->_read_transaction(
                    $statement,
                    sub { $self->SUPER::stream_query( $statement, %options ) },
                    $state
                );
            }
        );
    };
    return $stream;
}

# DBD::MariaDB binds client-side, quoting every value, and both servers need
# the LAG/LEAD offset, NTILE count and NTH_VALUE position as integers: they are
# rendered as validated integer literals.
my %WINDOW_INTEGER_ARGUMENT =
  ( lag => 1, lead => 1, ntile => 0, nth_value => 1 );

sub _compile_window {
    my ( $self, $domain, $expression, $params, $instant ) = @_;
    my ( $function, $arguments ) = @{ $expression->arguments };
    my %inline;

    # MariaDB's LAG/LEAD take no default argument.
    Selecto::Error->throw( 'unsupported_feature',
        'MariaDB LAG and LEAD do not accept a default argument' )
      if $self->name eq 'mariadb'
      && defined($function)
      && !ref($function)
      && ( $function eq 'lag' || $function eq 'lead' )
      && ref($arguments) eq 'ARRAY'
      && @$arguments > 2;
    if (   defined($function)
        && !ref($function)
        && exists( $WINDOW_INTEGER_ARGUMENT{$function} )
        && ref($arguments) eq 'ARRAY' )
    {
        my $argument = $arguments->[ $WINDOW_INTEGER_ARGUMENT{$function} ];
        if ( defined $argument ) {
            my $value =
                 blessed($argument)
              && $argument->isa('Selecto::Expression')
              && $argument->kind eq 'literal'
              ? $argument->arguments->[0]
              : undef;
            Selecto::Error->throw( 'invalid_query',
                "window function $function requires an integer literal argument"
              )
              unless defined($value)
              && !ref($value)
              && "$value" =~ /\A\d{1,18}\z/;
            $inline{ refaddr($argument) } = 0 + "$value";
        }
    }
    local $self->{_selecto_inline_integers} = \%inline;
    return $self->SUPER::_compile_window( $domain, $expression, $params,
        $instant );
}

sub _compile_expression {
    my ( $self, $domain, $expression, $params, $compiled_selections ) = @_;

    # Below a node of a host-trusted predicate, a referenced computed field
    # compiles its comparisons as host identity too.
    my $host_nodes = $self->{_selecto_host_nodes};
    local $self->{_selecto_in_host} = $self->{_selecto_in_host}
      || ( $host_nodes
        && blessed($expression)
        && $host_nodes->{ refaddr($expression) } ? 1 : 0 );
    my $inline = $self->{_selecto_inline_integers};
    return '' . $inline->{ refaddr($expression) }
      if $inline
      && blessed($expression)
      && exists $inline->{ refaddr($expression) };
    my $partition = $self->{_selecto_partition_bytes};
    if (   $partition
        && blessed($expression)
        && $partition->{ refaddr($expression) } )
    {
        local $self->{_selecto_partition_bytes};
        return $self->_identity_bytes_sql(
            $self->_compile_expression(
                $domain, $expression, $params, $compiled_selections
            )
        );
    }
    local $self->{_selecto_timestamp_nullness} = 1
      if blessed($expression)
      && $expression->isa('Selecto::Expression')
      && ( $expression->kind eq 'is_null' || $expression->kind eq 'not_null' );
    my $sql =
      Selecto::SQL::RollupEmulation::branch_expression( $self, $domain,
        $expression, $params, $compiled_selections,
        sub { return $self->SUPER::_compile_expression(@_); },
      );
    return $sql if defined $sql;
    # A v3 "this" operand names a stored column of the owner, not the
    # target. A TIMESTAMP on either side of a column pair has no literal
    # epoch to bind, so the same refusal as for a local field applies.
    if (   defined $self->{_v3_this_alias}
        && blessed($expression)
        && $expression->isa('Selecto::Expression')
        && $expression->kind eq 'this' )
    {
        my $owner = $self->{_v3_association_path};
        Selecto::Error->throw(
            'query_rule_not_evaluable',
            'an association comparison requires a known owner',
            { reason => 'column_unresolved' }
        ) unless defined($owner) && length($owner);
        $owner =~ s/[^.]+\z//;
        local $self->{_v3_local_alias};
        $self->_refuse_scope_timestamp_value( $domain,
            $owner . $expression->arguments->[0] );
    }
    $sql = $self->_timestamp_scope_sql( $domain, $expression, $params );
    return $sql if defined $sql;
    $sql = $self->_numeric_scope_sql( $domain, $expression, $params );
    return $sql if defined $sql;
    $sql = $self->_identity_predicate_sql( $domain, $expression, $params );
    return $sql if defined $sql;
    Selecto::Error->throw( 'unsupported_feature',
        'MySQL-family grouping markers require a rollup projection' )
      if blessed($expression)
      && $expression->isa('Selecto::Expression')
      && ( $expression->kind eq 'grouping'
        || $expression->kind eq 'dimension_display' );
    return $self->SUPER::_compile_expression( $domain, $expression, $params,
        $compiled_selections );
}

# Tenant and site identity compares exactly, as in PostgreSQL. The servers'
# default collations (utf8mb4_0900_ai_ci, MariaDB's utf8mb4_uca1400_ai_ci,
# *_general_ci, *_unicode_ci) fold case and accents, and PAD SPACE ones
# ignore trailing spaces, so tenant 't1' would otherwise match 'T1', 't1 '
# and 'tı'. A text tenant comparison keeps the collated equality (which can
# use the column's index) and adds a byte comparison of the utf8mb4 text:
#   (col = ? AND CAST(CONVERT(col USING utf8mb4) AS BINARY) = CAST(? AS BINARY))
# with the value bound twice in SQL-text order; IN lists and column pairs
# take the same form. The column is converted to utf8mb4 first because the
# bound value arrives in the (verified) utf8mb4 connection character set: a
# ucs2, utf16, utf16le, utf32 or latin1 column's own bytes would never equal
# it. Numeric tenant columns compile as before.
sub _exact_identity_compare { return 1; }

sub _spelling_sql {
    return "CAST(CONVERT($_[1] USING utf8mb4) AS BINARY)";
}
sub _spelled_sql { return "CONVERT($_[1] USING utf8mb4)"; }

sub _identity_bytes_sql {
    return "CAST(CONVERT($_[1] USING utf8mb4) AS BINARY)";
}

sub _exact_text_sql {
    my ( $self, $sql ) = @_;
    return
      "(CONVERT($sql USING utf8mb4) COLLATE " . $self->_exact_collation . ')';
}

# An undeclared column ($exact == 2) compares its bytes only when it holds
# text: COLLATION() is 'binary' for numbers, temporal values and binary
# strings, which compare exactly (or as PostgreSQL does) without it.
sub _identity_text_guard {
    my ( $self, $column, $exact, $bytes ) = @_;
    return $bytes unless ( $exact // 0 ) == 2;
    return "(COLLATION($column) = 'binary' OR $bytes)";
}

# A pair under the guard compares plainly only when BOTH sides hold no text
# (an INT 7 must not match text '07' or ' 7').
sub _identity_pair_guard {
    my ( $self, $left, $right, $exact, $bytes ) = @_;
    return $bytes unless ( $exact // 0 ) == 2;
    return
"((COLLATION($left) = 'binary' AND COLLATION($right) = 'binary') OR $bytes)";
}

# With $params, the operands' own parameters ($left_params, $right_params)
# are appended once per paste, in SQL-text order.
sub _identity_equal_sql {
    my ( $self, $left, $right, $exact, $params, $left_params, $right_params ) =
      @_;
    my $paste = sub {
        push @$params, @{ $left_params // [] }, @{ $right_params // [] }
          if $params;
        return;
    };
    my $bytes = $self->_identity_bytes_sql($left) . ' = '
      . $self->_identity_bytes_sql($right);
    if ( $self->{_selecto_derived_pair} && ( $exact // 0 ) == 2 ) {

        # A derived column may carry another collation than the root's (a
        # COALESCE with a literal): the collated equality is not used.
        $paste->();
        $paste->();
        $paste->();
        return
"(CASE WHEN COLLATION($left) = 'binary' AND COLLATION($right) = 'binary' THEN $left = $right ELSE $bytes END)";
    }
    if (
        ( $exact // 0 ) == 1
        && ( !( _plain_column($left) && _plain_column($right) )
            || $self->{_selecto_derived_pair} )
      )
    {
        # An expression operand has no index to keep: its bytes decide.
        $paste->();
        return "($bytes)";
    }
    $paste->();
    return "$left = $right" unless $exact;
    $paste->() if ( $exact // 0 ) == 2;
    $paste->();
    return
      "($left = $right AND "
      . $self->_identity_pair_guard( $left, $right, $exact, $bytes ) . ')';
}

# A quoted (optionally alias-qualified) column reference.
sub _plain_column {
    return defined( $_[0] )
      && "$_[0]" =~ /\A`(?:``|[^`])*`(?:\.`(?:``|[^`])*`)?\z/ ? 1 : 0;
}

# NULL-safe (<=>), and byte-exact for text identity columns.
sub _identity_correlation_sql {
    my ( $self, $inner, $outer, $exact ) = @_;
    return "$inner <=> $outer" unless $exact;
    return "($inner <=> $outer AND "
      . $self->_identity_pair_guard(
        $inner,
        $outer,
        $exact,
        $self->_identity_bytes_sql($inner) . ' <=> '
          . $self->_identity_bytes_sql($outer)
      ) . ')';
}

# $column_params are the column expression's own parameters (a computed
# field): appended once per paste of $column, in SQL-text order.
sub _identity_values_sql {
    my ( $self, $column, $values, $params, $exact, $column_params ) = @_;
    my @own = @{ $column_params // [] };
    unless ($exact) {
        push @$params, @own;
        return $self->SUPER::_identity_values_sql( $column, $values, $params );
    }
    _refuse_inexact_identity() unless _identity_scalars($values);

    # A compiled write reports its logical parameters by dropping each
    # value's repeated copy; its identity columns are plain columns.
    Selecto::Error->throw(
        'unsupported_feature',
        'MySQL-family write identity comparisons must name a stored column',
        { reason => 'inexact_tenant_comparison' }
    ) if @own && ref( $self->{_selecto_bind_copies} ) eq 'ARRAY';
    if ( ( $exact // 0 ) == 1 && !_plain_column($column) ) {

        # An expression (a computed field) has no index to keep: its bytes
        # decide, which also leaves its collation out of the comparison.
        push @$params, @own;
        my @binary = map {
            push @$params, $_;
            'CAST(' . $self->placeholder( scalar @$params ) . ' AS BINARY)'
        } @$values;
        my $bytes = $self->_identity_bytes_sql($column);
        return @$values == 1
          ? "($bytes = $binary[0])"
          : "($bytes IN (" . join( ', ', @binary ) . '))';
    }
    push @$params, @own;
    my @collated =
      map { push @$params, $_; $self->placeholder( scalar @$params ) } @$values;
    push @$params, @own if ( $exact // 0 ) == 2;
    push @$params, @own;

    $self->_note_bind_copies( $params, scalar @$values );
    my @binary = map {
        push @$params, $_;
        'CAST(' . $self->placeholder( scalar @$params ) . ' AS BINARY)'
    } @$values;
    my $bytes = $self->_identity_bytes_sql($column);
    return
        "($column = $collated[0] AND "
      . $self->_identity_text_guard( $column, $exact, "$bytes = $binary[0]" )
      . ')'
      if @$values == 1;
    return
        "($column IN ("
      . join( ', ', @collated )
      . ') AND '
      . $self->_identity_text_guard( $column, $exact,
        "$bytes IN (" . join( ', ', @binary ) . ')' ) . ')';
}

# True for a non-empty list of defined scalars: the only values a tenant
# comparison is rendered exactly for.
sub _identity_scalars {
    my ($values) = @_;
    return 0 unless ref($values) eq 'ARRAY' && @$values;
    return ( grep { !defined($_) || ref($_) } @$values ) ? 0 : 1;
}

# A tenant or site comparison that cannot be rendered exactly (a NULL, a
# non-scalar value or an operand that is neither a literal nor a field) is
# refused rather than compiled under the column's collation.
sub _refuse_inexact_identity {
    Selecto::Error->throw(
        'unsupported_feature',
'MySQL-family tenant comparisons must compare a tenant field with literal values or another field',
        { reason => 'inexact_tenant_comparison' }
    );
}

sub _identity_operand_exact {
    my ( $self, $domain, $operand ) = @_;
    my $exact =
         blessed($operand)
      && $operand->isa('Selecto::Expression')
      && $operand->kind eq 'field'
      && $self->_identity_field_exact( $domain, $operand->arguments->[0] );
    return $exact if $exact;
    return $self->{_selecto_host_identity}
      ? $self->_host_operand_exact( $domain, $operand )
      : 0;
}

# A member's group key joined to its root as identity groups by its utf8mb4
# bytes as well as the value, so collation-equal keys of other tenants ('T1',
# 't1 ' for 't1') are not merged into the root's group (the value stays in
# GROUP BY, so selecting it remains valid).
sub _compile_group_expression {
    my ( $self, $domain, $expression, $params, $byte_groups ) = @_;
    my $plain =
      !(   ref($byte_groups) eq 'HASH'
        && $byte_groups->{all}
        && blessed($expression) );

    # A declared non-text field groups as before; text and unknown types
    # (and any other expression) group by their bytes as well.
    if (  !$plain
        && $expression->kind eq 'field'
        && !ref( $expression->arguments->[0] ) )
    {
        my $resolved = eval { $domain->resolve( $expression->arguments->[0] ) };
        $plain = 1
          if ref($resolved) eq 'HASH'
          && !Selecto::SQL::_identity_text_type( $resolved->{type} );
    }
    return $self->SUPER::_compile_group_expression( $domain, $expression,
        $params )
      if $plain;

    # Compiled once per paste, so any parameters repeat in SQL-text order.
    my $bytes = $self->_identity_bytes_sql(
        $self->SUPER::_compile_group_expression(
            $domain, $expression, $params
        )
    );
    return "$bytes, "
      . $self->SUPER::_compile_group_expression( $domain, $expression,
        $params );
}

# A computed field (a predicate body, a value expression's CASE condition, a
# nested computed field) referenced by a host-trusted predicate is host scope
# as well: its eq/ne/IN comparisons compare as identity by declared type, as
# PostgreSQL compares them. Referenced by a caller filter it stays plain.
sub _compile_authored_condition {
    my ( $self, $domain, $ast, $params ) = @_;
    return $self->SUPER::_compile_authored_condition( $domain, $ast, $params )
      unless $self->{_selecto_in_host};
    my $expression = $self->_authored_condition($ast);
    local $self->{_selecto_host_conjuncts} = {
        %{ $self->{_selecto_host_conjuncts} // {} },
        map { ( refaddr($_) => 1 ) }
          Selecto::SQL::_comparison_nodes($expression)
    };
    return $self->_compile_expression( $domain, $expression, $params );
}

my $TEXT_RANGE_KINDS =
  qr/\A(?:gt|gte|lt|lte|between|starts_with|text_contains|ends_with)(?:_ci)?\z/;
my %RANGE_SQL  = ( gt => '>',  gte => '>=',  lt => '<',  lte => '<=' );
my %RANGE_FLIP = ( gt => 'lt', gte => 'lte', lt => 'gt', lte => 'gte' );

# A read predicate (eq or IN) on a text tenant or site column: the root's,
# a joined relation's, a member's or a retarget hop's, wherever it came from
# (engine tenant, required predicate, carried tenant set, caller filter), in
# either operand order.
sub _identity_predicate_sql {
    my ( $self, $domain, $expression, $params ) = @_;
    return undef
      unless blessed($expression) && $expression->isa('Selecto::Expression');
    my $kind = $expression->kind;
    return $self->_identity_text_range_sql( $domain, $expression, $params )
      if $kind =~ $TEXT_RANGE_KINDS;
    return undef unless $kind eq 'eq' || $kind eq 'ne' || $kind eq 'in';
    if ( $kind eq 'ne' ) {

        # <> on an identity column is the negated exact equality.
        my $equal =
          Selecto::Expression->new( 'eq', @{ $expression->arguments } );
        local $self->{_selecto_host_conjuncts} = {
            %{ $self->{_selecto_host_conjuncts} // {} },
            (
                $self->{_selecto_host_conjuncts}
                  && $self->{_selecto_host_conjuncts}{ refaddr($expression) }
                ? ( refaddr($equal) => 1 )
                : ()
            )
        };
        my $sql = $self->_identity_predicate_sql( $domain, $equal, $params );
        return defined($sql) ? "NOT ($sql)" : undef;
    }
    my ( $left, $right ) = @{ $expression->arguments };

    # An eq/ne/IN anywhere in the host's required predicate on a text or
    # undeclared column is tenant or scope identity too.
    # A v3 association's where clause is authored by the domain. Its
    # local columns and the owner's "this" columns must agree exactly.
    my $host = ( $self->{_selecto_in_host} && defined $self->{_v3_local_alias} )
      || ( $self->{_selecto_host_conjuncts}
        && $self->{_selecto_host_conjuncts}{ refaddr($expression) } );
    local $self->{_selecto_host_identity} = $host ? 1 : 0;

    # An operand is compiled with its own parameters: the exact form pastes
    # it two or three times, and anonymous parameters bind by occurrence, so
    # each paste repeats them in SQL-text order (a computed field's literals).
    my $operand = sub {
        my @own;
        my $sql = $self->_compile_expression( $domain, $_[0], \@own );
        return ( $sql, \@own );
    };
    if (   $host
        && $kind eq 'in'
        && $self->_integer_text_storage( $domain, $left ) )
    {
        my ( $column, $column_params ) = $operand->($left);
        return $self->_identity_values_sql(
            $column,
            [
                map { _canonical_integer_text($_) }
                  @{ ref($right) eq 'ARRAY' ? $right : [$right] }
            ],
            $params, 1,
            $column_params
        );
    }
    if ( $host && $kind eq 'eq' ) {
        my $is_literal = sub {
            blessed( $_[0] )
              && $_[0]->isa('Selecto::Expression')
              && $_[0]->kind eq 'literal';
        };
        my ( $subject, $value ) =
            $is_literal->($right) ? ( $left,  $right )
          : $is_literal->($left)  ? ( $right, $left )
          :                         ();
        if ( $subject && $self->_integer_text_storage( $domain, $subject ) ) {
            my ( $column, $column_params ) = $operand->($subject);
            return $self->_identity_values_sql( $column,
                [ _canonical_integer_text( $value->arguments->[0] ) ],
                $params, 1, $column_params );
        }
        _refuse_integer_text_storage()
          if !$subject && grep { $self->_integer_text_storage( $domain, $_ ) }
          $left, $right;
    }
    if ( $kind eq 'in' ) {
        my $exact = $self->_identity_operand_exact( $domain, $left )
          or return undef;
        _refuse_inexact_identity() unless _identity_scalars($right);
        my ( $column, $column_params ) = $operand->($left);
        return $self->_identity_values_sql( $column, [@$right], $params,
            $exact, $column_params );
    }
    my $left_exact  = $self->_identity_operand_exact( $domain, $left );
    my $right_exact = $self->_identity_operand_exact( $domain, $right );
    return undef unless $left_exact || $right_exact;
    my ( $field, $other ) = $left_exact ? ( $left, $right ) : ( $right, $left );
    my $is = sub {
        blessed( $_[0] )
          && $_[0]->isa('Selecto::Expression')
          && $_[0]->kind eq $_[1];
    };
    if ( $is->( $other, 'field' ) || $host && !$is->( $other, 'literal' ) ) {
        my ( $left_sql,  $left_params )  = $operand->($left);
        my ( $right_sql, $right_params ) = $operand->($right);
        return $self->_identity_equal_sql( $left_sql, $right_sql,
            $left_exact == 1 || $right_exact == 1 ? 1 : 2,
            $params, $left_params, $right_params );
    }
    _refuse_inexact_identity()
      unless $is->( $other, 'literal' )
      && _identity_scalars( [ $other->arguments->[0] ] );
    my ( $column, $column_params ) = $operand->($field);
    return $self->_identity_values_sql(
        $column, [ $other->arguments->[0] ],
        $params, $left_exact || $right_exact,
        $column_params
    );
}

# Ranges, BETWEEN and the prefix, substring and suffix matches of a host,
# trusted, required or tenant predicate on a text identity column compare the utf8mb4 bytes, as PostgreSQL's oracle does for the
# fixture ('t1' never matches 'T1', 't1 ' or 'tı' by collation): a
# collated range or LIKE would fold case, accents and trailing spaces. An
# undeclared column compares plainly only when it holds no text (binary
# collation). The case-insensitive matches cannot be made exact and are
# refused there. Ordinary caller filters keep the server's comparison.

# whether $operand is a stored field declared integer whose column is
# stored as text (the catalog type of its own relation and column): a
# collated or numeric compare would let '01', ' 1', '1 ' or '1x' stand for
# 1. Scope compares on it are by the bytes of the canonical integer text
# (= <> IN), and anything else is refused.
my $INTEGER_DECLARED =
  qr/\A(?:integer|int|bigint|smallint|tinyint|mediumint|serial|bigserial)\z/i;
my $TEXT_STORAGE =
  qr/\A(?:char|varchar|tinytext|text|mediumtext|longtext|enum|set)\z/;

sub _integer_text_storage {
    my ( $self, $domain, $operand ) = @_;
    return 0
      unless blessed($operand)
      && $operand->isa('Selecto::Expression')
      && $operand->kind eq 'field'
      && !ref( $operand->arguments->[0] );
    my $path = $operand->arguments->[0];
    return 0
      if "$path" =~ /\./
      && ref( $self->{_query_sources} ) eq 'HASH'
      && exists $self->{_query_sources}{ ( split /\./, "$path" )[0] };
    my $resolved = eval { $domain->resolve("$path") };
    return 0
      unless ref($resolved) eq 'HASH'
      && defined( $resolved->{field} )
      && defined( $resolved->{type} )
      && !ref( $resolved->{type} )
      && "$resolved->{type}" =~ $INTEGER_DECLARED;
    my $association = $resolved->{association};
    my $table       = $association ? $association->table : $domain->table;
    return 0
      if !defined($table)
      || ref($table)
      || ( $association && $association->join_mode eq 'star_dimension' );
    my $dbh = $self->{dbh};
    return 0 unless eval { $dbh->isa('DBI::db') && $dbh->{Active} };
    my $catalog = $self->{_selecto_column_catalog} // {};
    my $types   = $catalog->{ $self->_table_key($table) } //=
      $self->_column_data_types($table);
    my $stored = $types->{ lc $resolved->{field} };
    return defined($stored) && $stored =~ $TEXT_STORAGE ? 1 : 0;
}

# The catalog DATA_TYPE of a stored field's own column (its own
# relation), or undef when the catalog cannot describe it (a member or CTE
# source, a computed field, no live handle).
# a host, trusted, required or tenant comparison on a
# numeric column compares natively only with a literal the column's type
# holds exactly, and binds it with an exact cast, never MySQL's
# string-to-double conversion (BIGINT 9007199254740993 equals
# '9007199254740992' as doubles; DECIMAL(30,2) loses digits):
#   - an integer column takes a canonical integer (optional sign, digits),
#     bound CAST(? AS SIGNED) or UNSIGNED;
#   - DECIMAL(p,s) takes a plain decimal with at most s fractional digits
#     (no non-zero digit beyond s) and at most p-s integer digits, bound
#     CAST(? AS DECIMAL(p,s));
#   - FLOAT and DOUBLE take a plain or exponent number, compared natively.
# Anything else is refused (query_rule_not_evaluable, reason
# inexact_literal); '1.4' or '1e0' against an INTEGER would otherwise be
# rounded. Other non-text columns (DATE, ...) compare as before. The type is
# the catalog's, of the column's own relation.
my %NUMERIC_KIND = (
    map( { ( $_ => 'integer' ) }
        qw(tinyint smallint mediumint int integer bigint) ),
    decimal => 'decimal',
    numeric => 'decimal',
    float   => 'float',
    double  => 'float',
    real    => 'float'
);

sub _column_numeric_specs {
    my ( $self, $table ) = @_;
    my $sensitive = $self->_table_names_case_sensitive;
    my $rows;
    my $ok = eval {
        $rows = $self->{dbh}->selectall_arrayref(
            $self->_statement_sql(
                q{SELECT COLUMN_NAME, DATA_TYPE, NUMERIC_PRECISION,
            NUMERIC_SCALE, COLUMN_TYPE, TABLE_NAME FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = DATABASE() AND }
                  . (
                    $sensitive
                    ? 'BINARY TABLE_NAME = BINARY ?'
                    : 'TABLE_NAME = ?'
                  )
            ),
            undef,
            "$table"
        );
        1;
    };
    die $self->normalize_error($@) unless $ok;
    my %relations = map { ( $_->[5] // '' => 1 ) } @$rows;
    Selecto::Error->throw(
        'query_rule_not_evaluable',
        'the catalog describes more than one relation of this name',
        { reason => 'relation_ambiguous', relation => "$table" }
    ) if keys(%relations) > 1;
    my %specs;
    for my $row (@$rows) {
        my $kind = $NUMERIC_KIND{ lc( $row->[1] // '' ) } or next;
        $specs{ lc $row->[0] } = {
            kind      => $kind,
            precision => $row->[2],
            scale     => $row->[3],
            unsigned  => ( ( $row->[4] // '' ) =~ /\bunsigned\b/i ? 1 : 0 )
        };
    }

    # A view column takes its proven base column's spec; any other
    # view column has none here (its scope compares are refused upstream).
    my $view = $self->_view_column_sources($table);
    return \%specs unless $view;
    my %resolved = $view->{fallback} ? %specs : ();
    for my $column ( keys %{ $view->{sources} } ) {
        my ( $base_table, $base_column ) = @{ $view->{sources}{$column} };
        my $base =
          $self->_column_numeric_specs($base_table)->{ lc $base_column };
        if ($base) { $resolved{$column} = $base }
        else       { delete $resolved{$column} }
    }
    return \%resolved;
}

# The numeric spec of a stored field's own column, or undef.
sub _numeric_column_spec {
    my ( $self, $domain, $operand ) = @_;
    return undef
      unless blessed($operand)
      && $operand->isa('Selecto::Expression')
      && $operand->kind eq 'field'
      && !ref( $operand->arguments->[0] );
    my $path = $operand->arguments->[0];
    return undef
      if "$path" =~ /\./
      && ref( $self->{_query_sources} ) eq 'HASH'
      && exists $self->{_query_sources}{ ( split /\./, "$path" )[0] };
    my $resolved = eval { $domain->resolve("$path") };
    return undef unless ref($resolved) eq 'HASH' && defined $resolved->{field};
    my $metadata =
      $resolved->{association}
      ? eval { $domain->_field_metadata_view("$path") }
      : eval { $domain->field_metadata("$path") };
    return undef
      if ref($metadata) eq 'HASH' && ref( $metadata->{computed} ) eq 'HASH';
    my $association = $resolved->{association};
    my $table       = $association ? $association->table : $domain->table;
    return undef
      if !defined($table)
      || ref($table)
      || ( $association && $association->join_mode eq 'star_dimension' );
    my $dbh = $self->{dbh};
    return undef unless eval { $dbh->isa('DBI::db') && $dbh->{Active} };
    my $catalog = $self->{_selecto_column_catalog} // {};
    my $specs   = $catalog->{ "numeric\0" . $self->_table_key($table) } //=
      $self->_column_numeric_specs($table);
    return $specs->{ lc $resolved->{field} };
}

# The bound marker of $value for a column of $spec (an exact cast), or a
# typed refusal.
sub _exact_numeric_marker {
    my ( $self, $spec, $value, $params ) = @_;
    my $refuse = sub {
        Selecto::Error->throw(
            'query_rule_not_evaluable',
'a scope comparison on a numeric column takes only a value its type holds exactly',
            { reason => 'inexact_literal' }
        );
    };
    $refuse->() if !defined($value) || ref($value);
    my $text = "$value";
    if ( $spec->{kind} eq 'integer' ) {

        # Plain notation, an integer value (2 FINAL): no '+', exponent,
        # fraction ('1.0'), whitespace or negative zero.
        $refuse->() unless $text =~ /\A-?[0-9]{1,40}\z/a && $text !~ /\A-0+\z/;
        $refuse->() if $spec->{unsigned} && $text =~ /\A-/;
        push @$params, $value;
        return
            'CAST('
          . $self->placeholder( scalar @$params )
          . ( $spec->{unsigned} ? ' AS UNSIGNED)' : ' AS SIGNED)' );
    }
    if ( $spec->{kind} eq 'decimal' ) {

        # Plain notation whose value DECIMAL(p,s) holds exactly (2 FINAL):
        # no non-zero digit beyond the scale ('1.010' fits DECIMAL(10,2),
        # '1.005' does not), no exponent, '+', whitespace or negative zero.
        my ( $sign, $integer, $fraction ) =
             $text =~ /\A(-?)([0-9]+)(?:\.([0-9]+))?\z/a
          or $refuse->();
        $fraction //= '';
        $refuse->() if $sign && "$integer$fraction" !~ /[1-9]/;
        $integer                                    =~ s/\A0+//;
        $fraction                                   =~ s/0+\z//;
        my ( $precision, $scale ) =
          ( 0 + ( $spec->{precision} // 0 ), 0 + ( $spec->{scale} // 0 ) );
        $refuse->()
          if !$precision
          || length($fraction) > $scale
          || length($integer) > $precision - $scale;
        push @$params, $value;
        return
            'CAST('
          . $self->placeholder( scalar @$params )
          . " AS DECIMAL($precision,$scale))";
    }
    $refuse->()
      unless $text =~ /\A[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?\z/a;
    push @$params, $value;
    return $self->placeholder( scalar @$params );
}

my %NUMERIC_OPERATOR =
  ( eq => '=', ne => '<>', gt => '>', gte => '>=', lt => '<', lte => '<=' );
my %NUMERIC_FLIP = (
    eq  => 'eq',
    ne  => 'ne',
    gt  => 'lt',
    gte => 'lte',
    lt  => 'gt',
    lte => 'gte'
);

sub _numeric_scope_sql {
    my ( $self, $domain, $expression, $params ) = @_;
    return undef
      unless blessed($expression) && $expression->isa('Selecto::Expression');
    my $kind = $expression->kind;
    return undef unless $kind =~ /\A(?:eq|ne|gt|gte|lt|lte|in|between)\z/;
    my $address = refaddr($expression);
    return undef
      unless $self->{_selecto_in_host}
      || ( $self->{_selecto_host_conjuncts}
        && $self->{_selecto_host_conjuncts}{$address} )
      || ( $self->{_selecto_host_nodes}
        && $self->{_selecto_host_nodes}{$address} );
    my $is = sub {
        blessed( $_[0] )
          && $_[0]->isa('Selecto::Expression')
          && $_[0]->kind eq $_[1];
    };
    my ( $field, @rest ) = @{ $expression->arguments };
    if (   $NUMERIC_OPERATOR{$kind}
        && !$is->( $field,  'field' )
        && $is->( $rest[0], 'field' ) )
    {
        ( $field, @rest ) = ( $rest[0], $field );
        $kind = $NUMERIC_FLIP{$kind};
    }
    my $spec = $self->_numeric_column_spec( $domain, $field ) or return undef;
    my @values;
    if ( $kind eq 'in' ) {
        return undef unless ref( $rest[0] ) eq 'ARRAY' && @{ $rest[0] };
        @values = @{ $rest[0] };
    }
    else {
        return undef if grep { !$is->( $_, 'literal' ) } @rest;
        @values = map { $_->arguments->[0] } @rest;
    }
    my $column = $self->_compile_expression( $domain, $field, $params );
    my @markers =
      map { $self->_exact_numeric_marker( $spec, $_, $params ) } @values;
    return "$column IN (" . join( ', ', @markers ) . ')' if $kind eq 'in';
    return "$column BETWEEN $markers[0] AND $markers[1]" if $kind eq 'between';
    return "$column $NUMERIC_OPERATOR{$kind} $markers[0]";
}

sub _stored_column_type {
    my ( $self, $domain, $operand ) = @_;
    return undef
      unless blessed($operand)
      && $operand->isa('Selecto::Expression')
      && $operand->kind eq 'field'
      && !ref( $operand->arguments->[0] );
    my $path = $operand->arguments->[0];
    return undef
      if "$path" =~ /\./
      && ref( $self->{_query_sources} ) eq 'HASH'
      && exists $self->{_query_sources}{ ( split /\./, "$path" )[0] };
    my $resolved = eval { $domain->resolve("$path") };
    return undef unless ref($resolved) eq 'HASH' && defined $resolved->{field};
    my $metadata =
      $resolved->{association}
      ? eval { $domain->_field_metadata_view("$path") }
      : eval { $domain->field_metadata("$path") };
    return undef
      if ref($metadata) eq 'HASH' && ref( $metadata->{computed} ) eq 'HASH';
    my $association = $resolved->{association};
    my $table       = $association ? $association->table : $domain->table;
    return undef
      if !defined($table)
      || ref($table)
      || ( $association && $association->join_mode eq 'star_dimension' );
    my $dbh = $self->{dbh};
    return undef unless eval { $dbh->isa('DBI::db') && $dbh->{Active} };
    my $catalog = $self->{_selecto_column_catalog} // {};
    my $types   = $catalog->{ $self->_table_key($table) } //=
      $self->_column_data_types($table);
    my $stored = $types->{ lc $resolved->{field} };
    _refuse_unproven_view_column( $table, $resolved->{field} )
      if defined($stored) && $stored eq 'unproven';
    return defined($stored) && length($stored) ? $stored : undef;
}

sub _canonical_integer_text {
    my ($value) = @_;
    Selecto::Error->throw(
        'query_rule_not_evaluable',
        'an integer scope column stored as text takes only integer values',
        { reason => 'integer_text_storage' }
      )
      unless defined($value)
      && !ref($value)
      && "$value" =~ /\A\s*([+-]?)0*(\d{1,38})\s*\z/a;
    my ( $sign, $digits ) = ( $1, $2 );
    return $digits eq '0' ? '0' : ( $sign eq '-' ? '-' : '' ) . $digits;
}

sub _refuse_integer_text_storage {
    Selecto::Error->throw(
        'query_rule_not_evaluable',
'an integer scope column stored as text can only be compared with =, <> or IN',
        { reason => 'integer_text_storage' }
    );
}

sub _identity_text_range_sql {
    my ( $self, $domain, $expression, $params ) = @_;
    my $kind = $expression->kind;
    return if $kind =~ /\A(?:gt|gte|lt|lte|between)_ci\z/;
    my $address = refaddr($expression);
    my $host    = $self->{_selecto_in_host}
      || ( $self->{_selecto_host_conjuncts}
        && $self->{_selecto_host_conjuncts}{$address} )
      || ( $self->{_selecto_host_nodes}
        && $self->{_selecto_host_nodes}{$address} );
    return unless $host;
    local $self->{_selecto_host_identity} = 1;
    my $is = sub {
        blessed( $_[0] )
          && $_[0]->isa('Selecto::Expression')
          && $_[0]->kind eq $_[1];
    };
    my ( $operand, @rest ) = @{ $expression->arguments };
    if (   $kind =~ /\A(?:gt|gte|lt|lte)\z/
        && !$is->( $operand, 'field' )
        && $is->( $rest[0],  'field' ) )
    {
        ( $operand, @rest ) = ( $rest[0], $operand );
        $kind = $RANGE_FLIP{$kind};
    }
    _refuse_integer_text_storage()
      if $self->_integer_text_storage( $domain, $operand );
    return unless $is->( $operand, 'field' );
    my $exact = $self->_identity_operand_exact( $domain, $operand )
      or return;
    my $stored = $self->_stored_column_type( $domain, $operand );
    $exact = $stored =~ $TEXT_STORAGE ? 1 : return if defined $stored;
    Selecto::Error->throw(
        'query_rule_not_evaluable',
'a case-insensitive match on a tenant or scope text column cannot be compared exactly',
        { reason => 'inexact_text' }
    ) if $kind =~ /_ci\z/;
    my @values = map {
             $is->( $_, 'literal' )
          && defined( $_->arguments->[0] )
          && !ref( $_->arguments->[0] )
          ? $_->arguments->[0]
          : _refuse_inexact_identity()
    } @rest;
    _refuse_inexact_identity() unless @values;
    my @terms;
    if ( $kind eq 'between' ) {
        @terms = ( [ '>=', $values[0] ], [ '<=', $values[1] ] );
    }
    elsif ( $RANGE_SQL{$kind} ) {
        @terms = ( [ $RANGE_SQL{$kind}, $values[0] ] );
    }
    else {
        my $text = $self->_escape_like("$values[0]");
        @terms = (
            [
                'LIKE',
                $kind eq 'text_contains' ? "%$text%"
                : $kind eq 'ends_with'   ? "%$text"
                :                          "$text%"
            ]
        );
    }

    # The operand is compiled once per paste, so its own parameters (a
    # computed field's literals) repeat in SQL-text order.
    my $form = sub {
        my ($bytes) = @_;
        return join(
            ' AND ',
            map {
                my ( $operator, $value ) = @$_;
                my $column =
                  $self->_compile_expression( $domain, $operand, $params );
                push @$params, "$value";
                my $marker = $self->placeholder( scalar @$params );
                my $escape = $operator eq 'LIKE' ? q{ ESCAPE '!'} : '';
                $bytes
                  ? $self->_identity_bytes_sql($column)
                  . " $operator CAST($marker AS BINARY)$escape"
                  : "$column $operator $marker$escape";
            } @terms
        );
    };
    return '(' . $form->(1) . ')' if $exact == 1;
    my $column = $self->_compile_expression( $domain, $operand, $params );
    my $plain  = $form->(0);
    return
      "(CASE WHEN COLLATION($column) = 'binary' THEN $plain ELSE "
      . $form->(1) . ' END)';
}

# The field of a v3 association filter belongs to its target or bridge,
# even when the root has a column with the same name. Consult that table's
# storage type and qualify the comparison with its own SQL alias.
sub _scope_timestamp_column {
    my ( $self, $domain, $path ) = @_;
    if ( defined $self->{_v3_local_alias} ) {
        # There is no root fallback in an association's local namespace.
        my $table = $self->{_v3_local_table};
        return undef if !defined($table) || ref($table) || "$path" =~ /\./;
        my $column = ( $self->{_v3_local_columns} // {} )->{$path};
        return undef if ref($column) eq 'HASH' && ref( $column->{computed} ) eq 'HASH';
        my $type = ref($column) eq 'HASH' ? $column->{type} : undef;
        return undef unless $self->_timestamp_column( $table, $path, $type );
        return $self->_qualified( $self->{_v3_local_alias}, $path );
    }
    return undef
      if "$path" =~ /\./
      && ref( $self->{_query_sources} ) eq 'HASH'
      && exists $self->{_query_sources}{ ( split /\./, "$path" )[0] };
    my $resolved = eval { $domain->resolve("$path") };
    return undef unless ref($resolved) eq 'HASH' && defined $resolved->{field};
    my $metadata =
      $resolved->{association}
      ? eval { $domain->_field_metadata_view("$path") }
      : eval { $domain->field_metadata("$path") };
    return undef
      if ref($metadata) eq 'HASH' && ref( $metadata->{computed} ) eq 'HASH';
    my $association = $resolved->{association};
    return undef if $association && $association->join_mode eq 'star_dimension';
    my $table = $association ? $association->table : $domain->table;
    return undef if ref($table) || !defined($table);
    return undef
      unless $self->_timestamp_column( $table, $resolved->{field},
        $resolved->{type} );

    my $alias =
        $association
      ? $self->_join_alias( $resolved->{association_path} )
      : $self->_root_alias;
    return $self->quote_identifier($alias) . '.'
      . $self->quote_identifier( $resolved->{field} );
}

# A stored function can switch time_zone and back within one MySQL
# statement, so a TIMESTAMP compared with a datetime literal is evaluated
# under whatever zone is current for that row, and no before/after check
# sees it. Host, trusted, required and tenant comparisons (and every write
# predicate, re-read and stored-row check) on a TIMESTAMP column therefore
# compare UNIX_TIMESTAMP(col) (the stored instant, zone independent) with
# the literal's epoch, computed here in UTC (the verified session zone).
# DATETIME columns are zone independent and compile as before; caller
# filters keep the server's comparison (and the column's index).
sub _timestamp_scope_sql {
    my ( $self, $domain, $expression, $params ) = @_;
    return undef
      unless blessed($expression) && $expression->isa('Selecto::Expression');
    my $kind = $expression->kind;
    my $text =
      $kind =~ /\A(?:starts_with|text_contains|ends_with)(?:_ci)?\z/ ? 1 : 0;
    return undef
      unless $text || $kind =~ /\A(?:eq|ne|gt|gte|lt|lte|in|between)\z/;
    my $address = refaddr($expression);
    return undef
      unless $self->{_selecto_in_host}
      || ( $self->{_selecto_host_conjuncts}
        && $self->{_selecto_host_conjuncts}{$address} )
      || ( $self->{_selecto_host_nodes}
        && $self->{_selecto_host_nodes}{$address} );
    my ( $field, @rest ) = @{ $expression->arguments };
    my $is = sub {
        blessed( $_[0] )
          && $_[0]->isa('Selecto::Expression')
          && $_[0]->kind eq $_[1];
    };

    # A literal on the left reverses the comparison.
    if (   $kind =~ /\A(?:eq|ne|gt|gte|lt|lte)\z/
        && !$is->( $field,  'field' )
        && $is->( $rest[0], 'field' ) )
    {
        ( $field, @rest ) = ( $rest[0], $field );
        $kind = {
            eq  => 'eq',
            ne  => 'ne',
            gt  => 'lt',
            gte => 'lte',
            lt  => 'gt',
            lte => 'gte'
        }->{$kind};
    }
    return undef
      unless $is->( $field, 'field' ) && !ref( $field->arguments->[0] );
    my $path = $field->arguments->[0];
    my $column = $self->_scope_timestamp_column( $domain, $path );
    return undef unless defined $column;

    # A prefix, substring or suffix match reads the TIMESTAMP's text in the
    # session zone, which a function can switch mid-statement.
    Selecto::Error->throw(
        'query_rule_not_evaluable',
'a TIMESTAMP scope column can only be compared with =, <>, ranges or IN',
        { reason => 'timestamp_operator', field => "$path" }
    ) if $text;
    my @values =
      $kind eq 'in'
      ? ( ref( $rest[0] ) eq 'ARRAY' ? @{ $rest[0] } : () )
      : map { $is->( $_, 'literal' ) ? $_->arguments->[0] : return undef }
      @rest;
    return undef unless @values;
    return $self->_epoch_compare_sql( $column, $kind, \@values, $params );
}

# An association's or bridge's fixed where pins are domain-authored scope
# Too: a pin on a TIMESTAMP column of the joined relation compares
# by epoch like a host comparison; every other pin compiles as identity.
sub _constant_join_predicates {
    my ( $self, $alias, $where, $params, $types, $table ) = @_;
    return () unless ref($where) eq 'HASH' && keys %$where;
    return $self->SUPER::_constant_join_predicates( $alias, $where, $params,
        $types )
      unless defined($table) && !ref($table);
    my @predicates;
    for my $field ( sort keys %$where ) {
        my $declared = ref($types) eq 'HASH' ? $types->{$field} : undef;
        if ( defined( $where->{$field} )
            && $self->_timestamp_column( $table, $field, $declared ) )
        {
            my $value = $where->{$field};
            push @predicates,
              $self->_epoch_compare_sql( $self->_qualified( $alias, $field ),
                'eq', [ ref($value) eq 'HASH' ? $value->{value} : $value ],
                $params );
        }
        else {
            push @predicates,
              $self->SUPER::_constant_join_predicates( $alias,
                { $field => $where->{$field} },
                $params, $types );
        }
    }
    return @predicates;
}

# Whether $table.$column is a TIMESTAMP column, from the catalog (once per
# relation per compile). A relation or column the catalog does not describe
# (a view's derived column) is refused for a declared
# datetime field: an unchecked comparison could be zone dependent.
sub _timestamp_column {
    my ( $self, $table, $column, $declared ) = @_;
    my $dbh = $self->{dbh};
    return 0 unless eval { $dbh->isa('DBI::db') && $dbh->{Active} };
    my $catalog = $self->{_selecto_column_catalog} // {};
    my $types   = $catalog->{ $self->_table_key($table) } //=
      $self->_column_data_types($table);
    my $type = $types->{ lc $column };
    return 1 if defined($type) && $type eq 'timestamp';
    _refuse_unproven_view_column( $table, $column )
      if defined($type) && $type eq 'unproven';
    return 0 if defined $type;
    Selecto::Error->throw(
        'query_rule_not_evaluable',
'a host comparison names a datetime column the catalog does not describe',
        { reason => 'column_unresolved', field => "$column" }
      )
      if defined($declared)
      && $declared =~ /\A(?:utc_datetime|naive_datetime|datetime|timestamp)\z/;
    return 0;
}

# relation names are matched as the server resolves them. With
# lower_case_table_names = 0 they are case-sensitive (rv_v and rv_V are two
# tables), so catalog lookups compare them in binary and key them exactly;
# otherwise the server folds them and so does the key. Read once per handle.
sub _table_names_case_sensitive {
    my ($self) = @_;
    my $dbh    = $self->{dbh};
    my $cached = eval { $dbh->{private_selecto_lower_case_table_names} };
    unless ( defined $cached ) {
        my $ok = eval {
            ($cached) = $dbh->selectrow_array(
                $self->_statement_sql('SELECT @@lower_case_table_names') );
            1;
        };
        die $self->normalize_error($@) unless $ok;
        Selecto::Error->throw(
            'query_rule_not_evaluable',
            'the server did not report lower_case_table_names',
            { reason => 'relation_unresolved' }
        ) unless defined($cached) && "$cached" =~ /\A[012]\z/;
        eval { $dbh->{private_selecto_lower_case_table_names} = "$cached" };
    }
    return "$cached" eq '0' ? 1 : 0;
}

sub _table_key {
    my ( $self, $table ) = @_;
    return $self->_table_names_case_sensitive ? "$table" : lc("$table");
}

# The catalog column types of exactly the relation $table names in the
# current database (column names fold, as MySQL's do). Rows of more than one
# relation (an ambiguous match) fail closed.
# VIEW column is trusted only as a direct passthrough of a base
# column, proven from the view definition: its select item is exactly
# `[db.]table.column AS name` of this database (no UNION; MySQL also lists
# the relation in VIEW_TABLE_USAGE), and it then takes that column's type
# (a TIMESTAMP compares by epoch, VARCHAR by the text rules, a view over a
# view is followed). The type the view reports decides nothing: a
# DATE_FORMAT(ts) column reports VARCHAR and ts + INTERVAL 0 SECOND
# DATETIME, yet both read the session zone. Any other view column is
# 'unproven', and a scope compare on it is refused (query_rule_not_evaluable,
# reason view_column_unproven).
sub _column_data_types {
    my ( $self, $table, $depth ) = @_;
    my $types = $self->_relation_column_types($table);
    my $view  = $self->_view_column_sources($table);
    return $types unless $view;
    Selecto::Error->throw(
        'query_rule_not_evaluable',
        'views nest too deeply to resolve their columns',
        { reason => 'view_column_unproven', relation => "$table" }
    ) if ( $depth // 0 ) > 8;
    my %resolved;
    for my $column ( keys %$types ) {
        my $source = $view->{sources}{$column};
        my $base =
            $source
          ? $self->_relation_column_types( $source->[0] )->{ lc $source->[1] }
          : undef;

        # Without proof, a temporal or text column is never taken at its
        # reported type ( amendment): only a numeric or boolean one is.
        my $reported = $types->{$column} // '';
        my $plain    = $reported !~
/\A(?:timestamp|datetime|date|time|year|char|varchar|tinytext|text|mediumtext|longtext|enum|set|binary|varbinary|json)\z/;
        $resolved{$column} = defined($base) ? $base : $view->{fallback}
          && $plain ? $reported : 'unproven';
    }
    return \%resolved;
}

# a MySQL lexer for view definitions. Tokens are [kind, value]:
# 'id' (a backtick identifier, `` unescaped), 'str' (a string literal,
# backslash escapes and doubled quotes honoured; its text is dropped),
# 'num', 'word' (lower case) and 'p' (one punctuation character). /* */,
# -- and # comments are skipped; an executable /*! comment, an unterminated
# literal or comment, or anything unrecognised returns undef (no proof).
sub _mysql_tokens {
    my ($text) = @_;
    my @tokens;
    pos($text) = 0;
    while ( pos($text) < length($text) ) {
        if ( $text =~ /\G\s+/gc ) { next }
        if ( $text =~ /\G\/\*/gc ) {
            return undef if $text =~ /\G!/gc;
            $text =~ /\G.*?\*\//gcs or return undef;
            next;
        }
        if ( $text =~ /\G(?:--(?=[\s]|\z)|#)[^\n]*/gc ) { next }
        if ( $text =~ /\G`((?:``|[^`])*)`/gc ) {
            push @tokens, [ 'id', $1 =~ s/``/`/gr ];
            next;
        }

        # A backslash in a string makes the scan uncertain (its meaning
        # depends on NO_BACKSLASH_ESCAPES): no proof ( amendment).
        if ( $text =~ /\G'((?:''|\\.|[^'\\])*)'/gcs ) {
            return undef if index( $1, '\\' ) >= 0;
            push @tokens, [ 'str', '' ];
            next;
        }
        if ( $text =~ /\G"((?:""|\\.|[^"\\])*)"/gcs ) {
            return undef if index( $1, '\\' ) >= 0;
            push @tokens, [ 'str', '' ];
            next;
        }
        return undef if $text =~ /\G['"`]/gc;
        if ( $text =~
            /\G(\d+(?:\.\d*)?(?:[eE][+-]?\d+)?|\.\d+(?:[eE][+-]?\d+)?)/gc )
        {
            push @tokens, [ 'num', $1 ];
            next;
        }
        if ( $text =~ /\G([A-Za-z_\$][A-Za-z0-9_\$]*)/gc ) {
            push @tokens, [ 'word', lc $1 ];
            next;
        }
        if ( $text =~ /\G([(),.;=<>!+\-*\/%&|^~:@?{}\[\]])/gc ) {
            push @tokens, [ 'p', $1 ];
            next;
        }
        return undef;
    }
    return \@tokens;
}

my %FROM_END = map { ( $_ => 1 ) }
  qw(where group having order limit window for lock into procedure);
my %JOIN_WORD = map { ( $_ => 1 ) }
  qw(join inner left right outer cross natural straight_join);

# The proof for a view's columns, or undef when
# $table is no view: {sources => {lower-case column => [base table, base
# column]}, fallback => 0|1}. A source is proven only when the definition is
# a single plain SELECT (no UNION, INTERSECT, EXCEPT, WITH or second SELECT,
# so no subquery or derived table), its FROM list holds only base tables of
# this database (no parenthesised item, nested view or index hint), and the
# item is exactly alias.col [AS name] with the alias taken from that FROM
# list (never a table that merely bears the alias's name). Columns without
# proof keep the view's reported type (fallback) only when the definition
# was understood, none of its base tables has a TIMESTAMP column, and the
# reported type is neither temporal nor text; otherwise they are unproven.
sub _view_column_sources {
    my ( $self, $table ) = @_;
    my $dbh       = $self->{dbh};
    my $sensitive = $self->_table_names_case_sensitive;
    my $views;
    my $ok = eval {
        $views = $dbh->selectall_arrayref(
            $self->_statement_sql(
                q{SELECT VIEW_DEFINITION FROM information_schema.VIEWS
            WHERE TABLE_SCHEMA = DATABASE() AND }
                  . (
                    $sensitive
                    ? 'BINARY TABLE_NAME = BINARY ?'
                    : 'TABLE_NAME = ?'
                  )
            ),
            undef,
            "$table"
        );
        1;
    };
    die $self->normalize_error($@) unless $ok;
    return undef                   unless @$views;
    my $none = { sources => {}, fallback => 0 };
    return $none if @$views > 1 || !defined( $views->[0][0] );
    my $tokens = _mysql_tokens( $views->[0][0] ) or return $none;
    my @t      = @$tokens;
    my $is     = sub {
        my ( $i, $kind, $value ) = @_;
        $i < @t
          && $t[$i][0] eq $kind
          && ( !defined($value) || $t[$i][1] eq $value );
    };
    my $selects = grep { $_->[0] eq 'word' && $_->[1] eq 'select' } @t;
    return $none
      if $selects != 1
      || !$is->( 0, 'word', 'select' )
      || grep {
        $_->[0] eq 'word' && $_->[1] =~ /\A(?:union|intersect|except|with)\z/
      } @t;

    # The select list and the FROM list, at parenthesis depth 0.
    my ( $depth, $from, $end ) = ( 0, undef, scalar @t );
    for my $i ( 1 .. $#t ) {
        $depth++ if $is->( $i, 'p', '(' );
        $depth-- if $is->( $i, 'p', ')' );
        next     if $depth;
        if ( !defined($from) && $is->( $i, 'word', 'from' ) ) {
            $from = $i;
            next;
        }
        if ( defined($from) && $t[$i][0] eq 'word' && $FROM_END{ $t[$i][1] } ) {
            $end = $i;
            last;
        }
    }
    my $start = 1;
    $start++
      while $start < ( defined($from) ? $from : scalar @t )
      && $t[$start][0] eq 'word'
      && $t[$start][1] =~ /\A(?:distinct|all|distinctrow)\z/;
    my ($database) =
      $dbh->selectrow_array( $self->_statement_sql('SELECT DATABASE()') );

    # FROM list: base table references, separated by commas or joins, with
    # ON conditions (skipped) or USING lists.
    my ( %aliases, %tables );
    if ( defined $from ) {
        my $i = $from + 1;
        while ( $i < $end ) {

            # The servers write joins as ((a join b on(...)) join c ...): with a
            # single SELECT there is no derived table, so these parentheses
            # only group joins.
            $i++ while $is->( $i, 'p', '(' );
            my @name;
            while (
                $i < $end
                && (
                    $t[$i][0] eq 'id'
                    || (   $t[$i][0] eq 'word'
                        && !$JOIN_WORD{ $t[$i][1] }
                        && $t[$i][1] ne 'on' )
                )
              )
            {
                push @name, $t[$i][1];
                $i++;
                last unless $is->( $i, 'p', '.' );
                $i++;
            }
            return $none unless @name == 1 || @name == 2;
            my ( $base_database, $base ) =
              @name == 2 ? @name : ( undef, @name );
            return $none
              if defined($base_database)
              && ( !defined($database) || $base_database ne $database );
            my $alias = $base;
            $i++ if $is->( $i, 'word', 'as' );
            if (
                $i < $end
                && (
                    $t[$i][0] eq 'id'
                    || (   $t[$i][0] eq 'word'
                        && !$JOIN_WORD{ $t[$i][1] }
                        && $t[$i][1] !~ /\A(?:on|using|use|force|ignore)\z/ )
                )
              )
            {
                $alias = $t[$i][1];
                $i++;
            }
            return $none if exists $aliases{$alias};
            $aliases{$alias} = $base;
            $tables{$base}   = 1;
            return $none
              if $i < $end
              && $t[$i][0] eq 'word'
              && $t[$i][1] =~ /\A(?:use|force|ignore)\z/;
            if ( $is->( $i, 'word', 'on' ) ) {
                my $level = 0;
                $i++;
                while ( $i < $end ) {
                    $level++ if $is->( $i, 'p', '(' );
                    if ( $is->( $i, 'p', ')' ) ) { last if !$level; $level-- }
                    last
                      if !$level
                      && ( $is->( $i, 'p', ',' )
                        || ( $t[$i][0] eq 'word' && $JOIN_WORD{ $t[$i][1] } ) );
                    $i++;
                }
            }
            elsif ( $is->( $i, 'word', 'using' ) ) {
                $i++;
                return $none unless $is->( $i, 'p', '(' );
                $i++ while $i < $end && !$is->( $i, 'p', ')' );
                $i++;
            }
            $i++ while $is->( $i, 'p', ')' );
            last if $i >= $end;
            if ( $is->( $i, 'p', ',' ) ) { $i++; next }
            my $joined = 0;
            while ($i < $end
                && $t[$i][0] eq 'word'
                && $JOIN_WORD{ $t[$i][1] } )
            {
                $joined = 1
                  if $t[$i][1] eq 'join' || $t[$i][1] eq 'straight_join';
                $i++;
            }
            return $none unless $joined;
        }
    }

    # Every FROM item must be a base table of this database.
    for my $base ( keys %tables ) {
        my ($kind) = $dbh->selectrow_array(
            $self->_statement_sql(
                q{SELECT TABLE_TYPE FROM information_schema.TABLES
            WHERE TABLE_SCHEMA = DATABASE() AND }
                  . (
                    $sensitive
                    ? 'BINARY TABLE_NAME = BINARY ?'
                    : 'TABLE_NAME = ?'
                  )
            ),
            undef,
            $base
        );
        return $none unless defined($kind) && uc($kind) eq 'BASE TABLE';
    }
    if ( $self->name eq 'mysql' ) {

        # MySQL 8.0.13+ records the relations a view reads: they must be
        # exactly the FROM list's.
        my $rows;
        my $read = eval {
            $rows = $dbh->selectall_arrayref(
                $self->_statement_sql(
q{SELECT TABLE_SCHEMA, TABLE_NAME FROM information_schema.VIEW_TABLE_USAGE
            WHERE VIEW_SCHEMA = DATABASE() AND }
                      . (
                        $sensitive
                        ? 'BINARY VIEW_NAME = BINARY ?'
                        : 'VIEW_NAME = ?'
                      )
                ),
                undef,
                "$table"
            );
            1;
        };
        unless ($read) {

  # (Only a server without the table has no answer; anything else is a failure.)
            my $cause = $@;
            return $none if ( eval { $dbh->err } // '' ) eq '1109';
            die $self->normalize_error($cause);
        }
        return $none unless $rows;
        my %used = map {
            (
                ( $_->[0] // '' ) eq ( $database // '' )
                ? $self->_table_key( $_->[1] )
                : "\0" . ( $_->[1] // '' )
            ) => 1
        } @$rows;
        my %listed = map { ( $self->_table_key($_) => 1 ) } keys %tables;
        return $none
          unless join( "\0", sort keys %used ) eq
          join( "\0", sort keys %listed );
    }
    my %sources;
    if ( defined $from ) {
        my ( $i, $level, @items, @item ) = ( $start, 0 );
        for my $j ( $start .. $from - 1 ) {
            $level++ if $is->( $j, 'p', '(' );
            $level-- if $is->( $j, 'p', ')' );
            if ( !$level && $is->( $j, 'p', ',' ) ) {
                push @items, [@item];
                @item = ();
                next;
            }
            push @item, $t[$j];
        }
        push @items, [@item] if @item;
        for my $item (@items) {
            my @x = @$item;
            my $name =
              sub { $_[0] && ( $_[0][0] eq 'id' || $_[0][0] eq 'word' ) };
            my ( $qualifier, $column, $alias );
            if (   @x >= 3
                && $name->( $x[0] )
                && $x[1][0] eq 'p'
                && $x[1][1] eq '.'
                && $name->( $x[2] ) )
            {
                if (   @x >= 5
                    && $x[3][0] eq 'p'
                    && $x[3][1] eq '.'
                    && $name->( $x[4] ) )
                {
                    # db.table.col: the database must be this one, and the
                    # table an unaliased FROM item.
                    next unless defined($database) && $x[0][1] eq $database;
                    ( $qualifier, $column ) = ( $x[2][1], $x[4][1] );
                    @x = @x[ 5 .. $#x ];
                }
                else {
                    ( $qualifier, $column ) = ( $x[0][1], $x[2][1] );
                    @x = @x[ 3 .. $#x ];
                }
            }
            else {
                next;
            }
            if    ( !@x ) { $alias = $column }
            elsif (@x == 2
                && $x[0][0] eq 'word'
                && $x[0][1] eq 'as'
                && $name->( $x[1] ) )
            {
                $alias = $x[1][1];
            }
            elsif ( @x == 1 && $name->( $x[0] ) ) { $alias = $x[0][1] }
            else                                  { next }
            my $base = $aliases{$qualifier};
            next unless defined $base;
            $sources{ lc $alias } = [ $base, $column ];
        }
    }
    my $timestamp = grep {
        grep { $_ eq 'timestamp' } values %{ $self->_relation_column_types($_) }
    } keys %tables;
    return { sources => \%sources, fallback => $timestamp ? 0 : 1 };
}

sub _refuse_unproven_view_column {
    my ( $table, $column ) = @_;
    Selecto::Error->throw(
        'query_rule_not_evaluable',
'a scope comparison names a view column that is not a proven passthrough of a base column',
        {
            reason   => 'view_column_unproven',
            relation => "$table",
            field    => "$column"
        }
    );
}

sub _relation_column_types {
    my ( $self, $table ) = @_;
    my $sensitive = $self->_table_names_case_sensitive;
    my $rows;
    my $ok = eval {
        $rows = $self->{dbh}->selectall_arrayref(
            $self->_statement_sql(
                q{SELECT COLUMN_NAME, DATA_TYPE, TABLE_NAME
            FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = DATABASE() AND }
                  . (
                    $sensitive
                    ? 'BINARY TABLE_NAME = BINARY ?'
                    : 'TABLE_NAME = ?'
                  )
            ),
            undef,
            "$table"
        );
        1;
    };
    die $self->normalize_error($@) unless $ok;
    my %relations = map { ( $_->[2] // '' => 1 ) } @$rows;
    Selecto::Error->throw(
        'query_rule_not_evaluable',
        'the catalog describes more than one relation of this name',
        { reason => 'relation_ambiguous', relation => "$table" }
    ) if keys(%relations) > 1;
    return { map { ( lc( $_->[0] ) => lc( $_->[1] // '' ) ) } @$rows };
}

# The TIMESTAMP columns of a write's relation (lower case), read when the
# write is compiled and again in its transaction.
sub _write_timestamp_columns {
    my ( $self, $command ) = @_;
    my $dbh = $self->{dbh};
    return {}
      unless blessed($command)
      && $command->can('relation')
      && eval { $dbh->isa('DBI::db') && $dbh->{Active} };
    my $types = $self->_column_data_types(
        Selecto::Identifier::checked( $command->relation ) );
    return {
        map  { ( $_ => 1 ) }
        grep { $types->{$_} eq 'timestamp' } keys %$types
    };
}

# UNIX_TIMESTAMP(col) <op> the literal's UTC epoch, bound as an exact decimal.
sub _epoch_compare_sql {
    my ( $self, $column, $kind, $values, $params ) = @_;
    my @epochs = map { _timestamp_epoch($_) } @$values;
    my $operator =
      { eq => '=', ne => '<>', gt => '>', gte => '>=', lt => '<', lte => '<=' }
      ->{$kind};
    my $form = sub {
        my ( $left, @markers ) = @_;
        return "$left IN (" . join( ', ', @markers ) . ')' if $kind eq 'in';
        return "$left BETWEEN $markers[0] AND $markers[1]"
          if $kind eq 'between';
        return "$left $operator $markers[0]";
    };

    # A zero date ('0000-00-00 00:00:00') is the only TIMESTAMP whose
    # UNIX_TIMESTAMP is 0, and it has no instant: it is compared as the
    # server itself compares it (MySQL and MariaDB differ), with the
    # literal's UTC text (the verified session zone), in its own CASE arm, so
    # the comparison stays a plain boolean under any negation. Every
    # other row compares its instant with the literal's epoch.
    my @native = map {
        push @$params, _epoch_utc_text($_);
        $self->placeholder( scalar @$params )
    } @epochs;
    my @markers = map {
        push @$params, $_;
        'CAST(' . $self->placeholder( scalar @$params ) . ' AS DECIMAL(24,6))'
    } @epochs;
    return
        "(CASE WHEN UNIX_TIMESTAMP($column) = 0 THEN "
      . $form->( $column, @native )
      . ' ELSE '
      . $form->( "UNIX_TIMESTAMP($column)", @markers ) . ' END)';
}

# The UTC 'YYYY-MM-DD HH:MM:SS[.ffffff]' text of an epoch from _timestamp_epoch.
sub _epoch_utc_text {
    my ($epoch) = @_;
    my ( $whole, $fraction ) = "$epoch" =~ /\A(-?\d+)(?:\.(\d+))?\z/;
    my ( $sec, $min, $hour, $day, $month, $year ) = gmtime($whole);
    return sprintf(
        '%04d-%02d-%02d %02d:%02d:%02d',
        $year + 1900,
        $month + 1, $day, $hour, $min, $sec
    ) . ( defined($fraction) ? ".$fraction" : '' );
}

# The UTC epoch (seconds, with up to six fractional digits) of a datetime
# literal: 'YYYY-MM-DD', optionally ' HH:MM[:SS[.ffffff]]' (or 'T'), and an
# optional 'Z' or +HH:MM offset. Anything else is refused.
sub _timestamp_epoch {
    my ($value) = @_;
    my $refuse = sub {
        Selecto::Error->throw(
            'query_rule_not_evaluable',
            'a TIMESTAMP scope comparison requires a datetime literal',
            { reason => 'timestamp_literal' }
        );
    };
    $refuse->() if !defined($value) || ref($value);
    my ( $y, $mo, $d, $h, $mi, $sec, $frac, $zone ) =
      "$value" =~ /\A(\d{4})-(\d{2})-(\d{2})
        (?:[ T](\d{2}):(\d{2})(?::(\d{2})(?:\.(\d{1,6}))?)?)?(Z|[+-]\d{2}:\d{2})?\z/x
      or $refuse->();
    require Time::Local;
    my $epoch = eval {
        Time::Local::timegm( $sec // 0, $mi // 0, $h // 0, $d, $mo - 1, $y );
    };
    $refuse->() unless defined $epoch;
    if ( defined($zone) && $zone ne 'Z' ) {
        my ( $sign, $zh, $zm ) = $zone =~ /\A([+-])(\d{2}):(\d{2})\z/;
        $refuse->() if $zh > 14 || $zm > 59;
        $epoch -= ( $sign eq '-' ? -1 : 1 ) * ( $zh * 3600 + $zm * 60 );
    }
    return defined($frac) ? "$epoch.$frac" : "$epoch";
}

# Write predicates, storage re-reads and guarded-insert probes of a governed
# command compare its text tenant columns (the engine's __selecto_tenant_fields:
# tenant_field, writes.scope.tenant, pins and stored root tenant columns) the
# same way. The set is taken from the command being compiled or executed.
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
      : {};

    # The host's scope of a command decides identity too: every field any of
    # its eq/ne/IN comparisons reads, at any depth.
    my @host =
      blessed($command)
      && $command->can('scope_predicate')
      ? Selecto::SQL::_comparison_fields( Selecto::SQL::_host_scope($command) )
      : ();
    return {
        map { ( $_ => Selecto::SQL::_identity_text_type( $types->{$_} ) ) }
          grep {
                 defined($_)
              && !ref($_)
              && Selecto::SQL::_identity_text_type( $types->{$_} )
          } @$fields,
        @host
    };
}

# A scope range, BETWEEN or text match in a write predicate on a text
# column compares bytes, as reads do (_identity_text_range_sql); on a
# TIMESTAMP column a text match is refused.
sub _write_text_range_sql {
    my ( $self, $expression, $params, $timestamps ) = @_;
    my $kind = $expression->kind;
    my ( $left, @rest ) = @{ $expression->arguments };
    my $field =
         blessed($left)
      && $left->isa('Selecto::Expression')
      && $left->kind eq 'field' ? $left->arguments->[0] : undef;
    return undef unless defined($field) && !ref($field);
    my $text = $kind =~ /\A(?:starts_with|text_contains|ends_with)/ ? 1 : 0;
    Selecto::Error->throw(
        'query_rule_not_evaluable',
'a TIMESTAMP scope column can only be compared with =, <>, ranges or IN',
        { reason => 'timestamp_operator', field => "$field" }
    ) if $text && $timestamps && $timestamps->{ lc $field };

    # A TIMESTAMP range compares by epoch (below).
    return undef if $timestamps && $timestamps->{ lc $field };

    # The stored type decides when the catalog describes the column: text is
    # compared by bytes, anything else natively with the original value;
    # only a column the catalog cannot describe falls back to the declared
    # type and the server's COLLATION().
    my $storage = $self->{_selecto_write_storage};
    my $stored  = ref($storage) eq 'HASH' ? $storage->{ lc $field } : undef;
    my $command_types = $self->{_selecto_write_types} // {};
    my $exact =
      defined($stored)
      ? ( $stored =~ $TEXT_STORAGE ? 1 : 0 )
      : Selecto::SQL::_identity_text_type( $command_types->{$field} );
    return undef unless $exact;
    return undef if $kind =~ /\A(?:gt|gte|lt|lte|between)_ci\z/;
    Selecto::Error->throw(
        'query_rule_not_evaluable',
'a case-insensitive match on a tenant or scope text column cannot be compared exactly',
        { reason => 'inexact_text' }
    ) if $kind =~ /_ci\z/;
    my @values = map {
             blessed($_)
          && $_->isa('Selecto::Expression')
          && $_->kind eq 'literal'
          && defined( $_->arguments->[0] )
          && !ref( $_->arguments->[0] )
          ? $_->arguments->[0]
          : _refuse_inexact_identity()
    } @rest;
    _refuse_inexact_identity() unless @values;
    my @terms =
        $kind eq 'between' ? ( [ '>=', $values[0] ], [ '<=', $values[1] ] )
      : $RANGE_SQL{$kind} ? ( [ $RANGE_SQL{$kind}, $values[0] ] )
      : do {
        my $escaped = $self->_escape_like("$values[0]");
        (
            [
                'LIKE',
                $kind eq 'text_contains' ? "%$escaped%"
                : $kind eq 'ends_with'   ? "%$escaped"
                :                          "$escaped%"
            ]
        );
      };
    my $column =
      $self->quote_identifier( Selecto::Identifier::checked($field) );
    my $form = sub {
        my ($bytes) = @_;
        return join(
            ' AND ',
            map {
                my ( $operator, $value ) = @$_;
                push @$params, "$value";
                my $marker = $self->placeholder( scalar @$params );
                my $escape = $operator eq 'LIKE' ? q{ ESCAPE '!'} : '';
                $bytes
                  ? $self->_identity_bytes_sql($column)
                  . " $operator CAST($marker AS BINARY)$escape"
                  : "$column $operator $marker$escape";
            } @terms
        );
    };
    return '(' . $form->(1) . ')' if $exact == 1;
    my $plain = $form->(0);
    return
      "(CASE WHEN COLLATION($column) = 'binary' THEN $plain ELSE "
      . $form->(1) . ' END)';
}

# The write relation's columns declared integer but stored as text.
sub _write_integer_text_columns {
    my ( $self, $command ) = @_;
    my $dbh = $self->{dbh};
    return {}
      unless blessed($command)
      && $command->can('relation')
      && eval { $dbh->isa('DBI::db') && $dbh->{Active} };
    my $declared = _write_field_types($command);
    my @integers = grep {
             defined( $declared->{$_} )
          && !ref( $declared->{$_} )
          && "$declared->{$_}" =~ $INTEGER_DECLARED
    } keys %$declared;
    return {} unless @integers;
    my $types = $self->_column_data_types(
        Selecto::Identifier::checked( $command->relation ) );
    return {
        map { ( $_ => 1 ) } grep {
            defined( $types->{ lc $_ } ) && $types->{ lc $_ } =~ $TEXT_STORAGE
        } @integers
    };
}

sub _write_tenant_fields {
    my ($command) = @_;
    my $metadata =
      blessed($command) && $command->can('metadata') ? $command->metadata : {};
    return {
        map { ( $_ => 1 ) } grep { defined($_) && !ref($_) } @{
            ref( $metadata->{__selecto_tenant_fields} ) eq 'ARRAY'
            ? $metadata->{__selecto_tenant_fields}
            : []
        }
    };
}

# The eq node standing for a scoped ne node is scoped as well. The entry holds
# it: were it freed, a later node at the same address would count as scoped.
sub _scope_alias {
    my ( $self, $from, $to ) = @_;
    $self->{_selecto_write_scope_nodes}{ refaddr($to) } = $to
      if $self->{_selecto_write_scope_nodes}
      && $self->{_selecto_write_scope_nodes}{ refaddr($from) };
    return $to;
}

# The write relation's catalog column types (lower-case names), or undef
# when the catalog cannot be read for it.
sub _write_storage_types {
    my ( $self, $command ) = @_;
    my $dbh = $self->{dbh};
    return undef
      unless blessed($command)
      && $command->can('relation')
      && eval { $dbh->isa('DBI::db') && $dbh->{Active} };
    return $self->_column_data_types(
        Selecto::Identifier::checked( $command->relation ) );
}

sub _write_numeric_specs {
    my ( $self, $command ) = @_;
    my $dbh = $self->{dbh};
    return {}
      unless blessed($command)
      && $command->can('relation')
      && eval { $dbh->isa('DBI::db') && $dbh->{Active} };
    return $self->_column_numeric_specs(
        Selecto::Identifier::checked( $command->relation ) );
}

sub _write_field_types {
    my ($command) = @_;
    my $metadata =
      blessed($command) && $command->can('metadata') ? $command->metadata : {};
    return
      ref( $metadata->{__selecto_insert_types} ) eq 'HASH'
      ? $metadata->{__selecto_insert_types}
      : ref( $metadata->{field_types} ) eq 'HASH' ? $metadata->{field_types}
      :                                             {};
}

sub _compile_write_predicate {
    my ( $self, $expression, $params ) = @_;
    my $timestamps = $self->{_selecto_write_timestamps};
    my $scoped =
         blessed($expression)
      && $self->{_selecto_write_scope_nodes}
      && $self->{_selecto_write_scope_nodes}{ refaddr($expression) } ? 1 : 0;
    if (   $scoped
        && $timestamps
        && %$timestamps
        && blessed($expression)
        && $expression->isa('Selecto::Expression')
        && $expression->kind !~ /\A(?:and|or|not|field|literal)\z/ )
    {
        # a TIMESTAMP column in write scope is only compared or tested
        # for NULL, as a direct operand; any expression built on it is
        # zone dependent.
        my $plain = sub {
            blessed( $_[0] )
              && $_[0]->isa('Selecto::Expression')
              && $_[0]->kind =~ /\A(?:field|literal)\z/;
        };
        my @operands = grep { blessed($_) && $_->isa('Selecto::Expression') }
          @{ $expression->arguments };
        my $direct =
          $expression->kind =~
          /\A(?:eq|ne|gt|gte|lt|lte|in|between|is_null|not_null)\z/
          && !grep { !$plain->($_) } @operands;
        Selecto::Error->throw(
            'query_rule_not_evaluable',
'a TIMESTAMP scope column can only be compared with =, <>, ranges or IN, or tested for NULL',
            { reason => 'timestamp_operator' }
          )
          if !$direct && grep { !ref($_) && $timestamps->{ lc $_ } }
          Selecto::Expression->field_references($expression);
    }

    # a scope comparison on a numeric column takes only a
    # literal its type holds exactly, bound with an exact cast and its
    # original value.
    my $numeric = $self->{_selecto_write_numeric};
    if (   $scoped
        && $numeric
        && %$numeric
        && blessed($expression)
        && $expression->isa('Selecto::Expression')
        && $expression->kind =~ /\A(?:eq|ne|gt|gte|lt|lte|in)\z/ )
    {
        my ( $left, $right ) = @{ $expression->arguments };
        my $field =
             blessed($left)
          && $left->isa('Selecto::Expression')
          && $left->kind eq 'field' ? $left->arguments->[0] : undef;
        my $spec =
          defined($field) && !ref($field) ? $numeric->{ lc $field } : undef;
        my $values =
           !$spec                     ? undef
          : $expression->kind eq 'in' ? $right
          : blessed($right)
          && $right->isa('Selecto::Expression')
          && $right->kind eq 'literal' ? [ $right->arguments->[0] ]
          : undef;
        if ( ref($values) eq 'ARRAY' && @$values ) {
            my $column =
              $self->quote_identifier( Selecto::Identifier::checked($field) );
            my @markers =
              map { $self->_exact_numeric_marker( $spec, $_, $params ) }
              @$values;
            return "$column IN (" . join( ', ', @markers ) . ')'
              if $expression->kind eq 'in';
            return "$column $NUMERIC_OPERATOR{$expression->kind} $markers[0]";
        }
    }
    my $integer_text = $self->{_selecto_write_integer_text};
    if (   $scoped
        && $integer_text
        && %$integer_text
        && blessed($expression)
        && $expression->isa('Selecto::Expression') )
    {
        my ( $left, $right ) = @{ $expression->arguments };
        my $field =
             blessed($left)
          && $left->isa('Selecto::Expression')
          && $left->kind eq 'field' ? $left->arguments->[0] : undef;
        if ( defined($field) && !ref($field) && $integer_text->{$field} ) {
            my $kind = $expression->kind;
            return 'NOT ('
              . $self->_compile_write_predicate(
                _scope_alias(
                    $self,
                    $expression,
                    Selecto::Expression->new(
                        'eq', @{ $expression->arguments }
                    )
                ),
                $params
              )
              . ')'
              if $kind eq 'ne';
            _refuse_integer_text_storage()
              unless $kind eq 'eq'
              || $kind eq 'in'
              || $kind eq 'is_null'
              || $kind eq 'not_null';
            if ( $kind ne 'is_null' && $kind ne 'not_null' ) {
                my $values =
                  $kind eq 'in' ? $right
                  : blessed($right)
                  && $right->isa('Selecto::Expression')
                  && $right->kind eq 'literal' ? [ $right->arguments->[0] ]
                  : undef;
                _refuse_integer_text_storage()
                  unless ref($values) eq 'ARRAY' && @$values;
                return $self->_identity_values_sql(
                    $self->quote_identifier(
                        Selecto::Identifier::checked($field)
                    ),
                    [ map { _canonical_integer_text($_) } @$values ],
                    $params, 1
                );
            }
        }
    }
    if (   $scoped
        && blessed($expression)
        && $expression->isa('Selecto::Expression')
        && $expression->kind =~ $TEXT_RANGE_KINDS )
    {
        my $sql =
          $self->_write_text_range_sql( $expression, $params, $timestamps );
        return $sql if defined $sql;
    }
    if (   $scoped
        && $timestamps
        && %$timestamps
        && blessed($expression)
        && $expression->isa('Selecto::Expression')
        && $expression->kind =~ /\A(?:eq|ne|gt|gte|lt|lte|in)\z/ )
    {
        my ( $left, $right ) = @{ $expression->arguments };
        my $field =
             blessed($left)
          && $left->isa('Selecto::Expression')
          && $left->kind eq 'field' ? $left->arguments->[0] : undef;
        if ( defined($field) && !ref($field) && $timestamps->{ lc $field } ) {
            my $values =
              $expression->kind eq 'in' ? $right
              : blessed($right)
              && $right->isa('Selecto::Expression')
              && $right->kind eq 'literal' ? [ $right->arguments->[0] ]
              : undef;
            return $self->_epoch_compare_sql(
                $self->quote_identifier( Selecto::Identifier::checked($field) ),
                $expression->kind, $values, $params )
              if ref($values) eq 'ARRAY' && @$values;
        }
    }
    my $columns = $self->{_selecto_identity_columns};
    if (   $columns
        && %$columns
        && blessed($expression)
        && $expression->isa('Selecto::Expression')
        && $expression->kind eq 'ne' )
    {
        my ($left) = @{ $expression->arguments };
        my $field =
             blessed($left)
          && $left->isa('Selecto::Expression')
          && $left->kind eq 'field' ? $left->arguments->[0] : undef;

        # <> on an identity column is the negated exact equality.
        return 'NOT ('
          . $self->_compile_write_predicate(
            _scope_alias(
                $self, $expression,
                Selecto::Expression->new( 'eq', @{ $expression->arguments } )
            ),
            $params
          )
          . ')'
          if defined($field)
          && !ref($field)
          && $columns->{$field}
          && ( $scoped || $self->{_selecto_write_tenant_fields}{$field} );
    }
    if (   $columns
        && %$columns
        && blessed($expression)
        && $expression->isa('Selecto::Expression')
        && ( $expression->kind eq 'eq' || $expression->kind eq 'in' ) )
    {
        my ( $left, $right ) = @{ $expression->arguments };
        my $field =
             blessed($left)
          && $left->isa('Selecto::Expression')
          && $left->kind eq 'field' ? $left->arguments->[0] : undef;
        if (   defined($field)
            && !ref($field)
            && $columns->{$field}
            && ( $scoped || $self->{_selecto_write_tenant_fields}{$field} ) )
        {
            my $values =
              $expression->kind eq 'in' ? $right
              : blessed($right)
              && $right->isa('Selecto::Expression')
              && $right->kind eq 'literal' ? [ $right->arguments->[0] ]
              : undef;
            _refuse_inexact_identity() unless _identity_scalars($values);
            return $self->_identity_values_sql(
                $self->quote_identifier( Selecto::Identifier::checked($field) ),
                [@$values], $params, $columns->{$field}
            );
        }
    }
    return $self->SUPER::_compile_write_predicate( $expression, $params );
}

# OFFSET requires a LIMIT; the largest unsigned BIGINT means no limit.
# Server errors by MySQL/MariaDB errno, typed like PostgreSQL's constraint
# errors. A deadlock or lock-wait timeout is retryable (the host reruns the
# whole transaction); neither is a client error. The violated key's name is
# never reported.
sub normalize_error {
    return Selecto::DieScope::selecto( \&normalize_error,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $error ) = @_;

    # Blessed host exceptions (including signal/timeout objects) are control
    # flow. DBI driver failures are strings and retain the normal refusal map.
    return $error if defined( blessed($error) );
    my $dbh  = $self->{dbh};
    my $text = eval { "$error" } // '';

    # $dbh->err outlives its statement: it counts only when this error is the
    # driver's current one (its text carries the handle's errstr).
    my $errstr =
      eval { blessed($dbh) && $dbh->can('errstr') ? $dbh->errstr : undef };
    my $errno =
         defined($errstr)
      && length($errstr)
      && index( $text, $errstr ) >= 0 ? eval { $dbh->err } : undef;

    # (The handle's error can be gone by now: the text is what is left.)
    $errno //= 1317 if $text =~ /\bQuery execution was interrupted\b/;

  # Not the database's: an exception that passed through. Inside Selecto's own
  # operations it stands as it came, so a host's own exception stays the host's.
    return $error
      if !defined($errno)
      && !blessed($error)
      && $self->{_selecto_operation}
      && eval { $dbh->isa('DBI::db') }
      && $text !~ /\bDBD::|\bDBI\b|database/;
    return $self->SUPER::normalize_error($error)
      unless defined($errno) && "$errno" =~ /\A\d+\z/;
    if ( $errno == 1062 ) {

        # The server prints the duplicate value, unquoted, before the key's
        # name ("Duplicate entry 'VALUE' for key 'NAME'"): only the name
        # that ends its own message is the key's.
        my ($key) = $errstr =~
/ for key ['`](?:[A-Za-z_][A-Za-z0-9_]*\.)?([A-Za-z_][A-Za-z0-9_]*)['`]\z/i;
        my $fields;
        if ( defined($key) && defined( $self->{_selecto_write_relation} ) ) {
            $fields = eval {
                $dbh->selectcol_arrayref(
                    q{SELECT COLUMN_NAME FROM information_schema.STATISTICS
                WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ? AND INDEX_NAME = ? AND NON_UNIQUE = 0
                ORDER BY SEQ_IN_INDEX}, undef,
                    $self->{_selecto_write_relation}, $key
                );
            };
        }
        return $self->_unique_violation( $fields, $key );
    }
    if ( $errno == 1451 || $errno == 1452 ) {
        return Selecto::Error->new(
            code    => 'database_foreign_key_violation',
            message =>
              'A referenced record does not exist or is not available.',
            details => { constraint => 'foreign_key' }
        );
    }

    # A value the column cannot hold (too long, out of range, not of the
    # column's type, not representable in its character set, an unsigned
    # overflow), as in selecto-c, selecto-cpp and selecto-r; no value, column
    # or SQL is echoed.
    if (   $errno == 1264
        || $errno == 1265
        || $errno == 1292
        || $errno == 1366
        || $errno == 1367
        || $errno == 1406
        || $errno == 1690 )
    {
        return Selecto::Error->new(
            code    => 'database_data_violation',
            message => 'A value does not fit the column it was written to.',
            details => { constraint => 'data' }
        );
    }

# An omitted NOT NULL column without a default is PostgreSQL's not-null violation.
    if ( $errno == 1364 ) {
        return Selecto::Error->new(
            code    => 'database_not_null_violation',
            message => 'A required database field was not provided.',
            details => { constraint => 'not_null' }
        );
    }
    if ( $errno == 1048 ) {
        my ($field) =
          $text =~ /Column '([A-Za-z_][A-Za-z0-9_]*)' cannot be null/;
        return Selecto::Error->new(
            code    => 'database_not_null_violation',
            message => defined($field)
            ? "Required field $field was not provided."
            : 'A required database field was not provided.',
            details => {
                constraint => 'not_null',
                defined($field) ? ( field => $field ) : ()
            }
        );
    }
    if ( $errno == 3819 || $errno == 4025 ) {
        return Selecto::Error->new(
            code    => 'database_check_violation',
            message => 'A database validation constraint was not satisfied.',
            details => { constraint => 'check' }
        );
    }
    if ( $errno == 1213 ) {
        return Selecto::Error->new(
            code    => 'database_deadlock_detected',
            message =>
'The database rolled the transaction back to resolve a deadlock; retry it.',
            details =>
              { category => 'deadlock_detected', retryable => JSON::PP::true }
        );
    }
    if ( $errno == 1205 ) {
        return Selecto::Error->new(
            code    => 'database_lock_timeout',
            message =>
'The database timed out waiting for a lock; retry the transaction.',
            details =>
              { category => 'lock_timeout', retryable => JSON::PP::true }
        );
    }

    # max_execution_time (MySQL) and max_statement_time (MariaDB): PostgreSQL's
    # 57014. The category outlives the read's rollback, which clears the handle.
    if ( $errno == 3024 || $errno == 1969 || $errno == 1317 ) {
        return Selecto::Error->new(
            code    => 'query_error',
            message => 'Execution failed',
            details =>
              { cause => 'database_error', category => 'query_canceled' }
        );
    }
    return $self->SUPER::normalize_error($error);
}

sub _rereads_written_rows { return 1; }

sub _compile_pagination {
    my ( $self, $limit, $offset, @rest ) = @_;
    return ' LIMIT 18446744073709551615 OFFSET ' . int($offset)
      if !defined($limit) && defined($offset);
    return $self->SUPER::_compile_pagination( $limit, $offset, @rest );
}

# Neither server has GROUPS frames.
sub _compile_window_frame {
    my ( $self, $frame ) = @_;
    Selecto::Error->throw( 'unsupported_feature',
        'MySQL-family window frames support rows and range only' )
      if ref($frame) eq 'HASH' && uc( $frame->{type} // 'rows' ) eq 'GROUPS';
    return $self->SUPER::_compile_window_frame($frame);
}

# Several JSON renderings repeat their source SQL. Anonymous ? parameters bind
# by occurrence, so a repeated source must carry none.
sub _repeatable_sql {
    my ( $self, $sql ) = @_;
    ( my $bare = "$sql" ) =~ s/`(?:``|[^`])*`//g;
    $bare =~ s/'(?:''|\\.|[^'\\])*'//g;
    Selecto::Error->throw( 'unsupported_feature',
        'MySQL-family JSON operations require a stored JSON column' )
      if $bare =~ /\?/;
    return $sql;
}

# JSON values are typed in SQL from the document itself: a value of another
# JSON type is NULL, never coerced (JSON_TABLE's typed columns would turn the
# string "b" into 0 on MariaDB). $json is SQL yielding a JSON value or NULL.
sub _json_typed_value_sql {
    my ( $self, $json, $type ) = @_;
    $type = lc("$type");
    my $kind = "JSON_TYPE($json)";
    return "CASE WHEN $kind = 'STRING' THEN JSON_UNQUOTE($json) END"
      if $type =~ /\A(?:string|text|uuid)\z/;
    return
"CASE WHEN $kind IN ('INTEGER', 'UNSIGNED INTEGER') THEN CAST(JSON_UNQUOTE($json) AS SIGNED) END"
      if $type =~ /\A(?:integer|int|bigint)\z/;
    return
      "CASE WHEN $kind IN ('INTEGER', 'UNSIGNED INTEGER', 'DECIMAL', 'DOUBLE') "
      . "THEN CAST(JSON_UNQUOTE($json) AS DECIMAL(65, 30)) END"
      if $type =~ /\A(?:decimal|numeric|number)\z/;
    return "CASE WHEN $kind = 'BOOLEAN' THEN JSON_UNQUOTE($json) = 'true' END"
      if $type eq 'boolean';
    return
      "CASE WHEN $kind = 'STRING' THEN CAST(JSON_UNQUOTE($json) AS DATE) END"
      if $type eq 'date';
    return
"CASE WHEN $kind = 'STRING' THEN CAST(JSON_UNQUOTE($json) AS DATETIME(6)) END"
      if $type =~ /\A(?:datetime|naive_datetime|utc_datetime)\z/;
    return "CASE WHEN $kind <> 'NULL' THEN $json END"
      if $type eq 'json' || $type eq 'jsonb';
    Selecto::Error->throw( 'invalid_query',
        "JSON rowset type $type is not portable" );
}

# Rowset columns are read as JSON and typed where they are referenced.
sub _query_sources {
    my ( $self, $domain, $query ) = @_;
    my $sources = $self->SUPER::_query_sources( $domain, $query );
    for my $spec ( @{ $query->json_rowsets } ) {
        $sources->{ $spec->{name} } = {
            map { $_ => { mysql_json_type => $spec->{columns}{$_} } }
              keys %{ $spec->{columns} }
        };
    }
    for my $spec ( @{ $query->array_rowsets } ) {
        $sources->{ $spec->{name} }{value} = {
            mysql_json_type => $self->_array_element_type(
                $domain, $spec->{source_field}, 'array rowset source'
            ),
        };
    }
    return $sources;
}

sub _field_sql {
    my ( $self, $domain, $path, $params ) = @_;
    my ( $alias, $field, @rest ) = split /\./, "$path";
    my $spec =
         !@rest
      && defined($field)
      && ref( $self->{_query_sources} ) eq 'HASH'
      && exists( $self->{_query_sources}{$alias} )
      ? $self->{_query_sources}{$alias}{$field}
      : undef;
    return $self->_json_typed_value_sql( $self->_qualified( $alias, $field ),
        $spec->{mysql_json_type} )
      if ref($spec) eq 'HASH' && defined $spec->{mysql_json_type};
    $self->_refuse_scope_timestamp_value( $domain, $path )
      if $self->{_selecto_in_host} && !$self->{_selecto_timestamp_nullness};
    return $self->SUPER::_field_sql( $domain, $path, $params );
}

# inside host, trusted, required or tenant scope a TIMESTAMP column may
# only be compared (by epoch, see _timestamp_scope_sql) or tested for NULL.
# Any other use (a cast, a CASE result, concat, lower, a computed value
# built on it) renders or converts it in the session zone, which a function
# can switch within one statement: refused. A stored field only; computed
# fields are checked through the fields they read.
sub _refuse_scope_timestamp_value {
    my ( $self, $domain, $path ) = @_;
    Selecto::Error->throw(
        'query_rule_not_evaluable',
'a TIMESTAMP scope column can only be compared with =, <>, ranges or IN, or tested for NULL',
        { reason => 'timestamp_operator', field => "$path" }
      )
      if defined $self->_scope_timestamp_column( $domain, $path );
    return;
}

# JSON_TABLE takes its row path as a string literal, so only a plain member
# and index path is accepted and inlined.
sub _json_table_path {
    my ( $self, $path ) = @_;
    $path //= '$[*]';
    Selecto::Error->throw( 'invalid_query',
        'JSON rowset path must be a member and index path' )
      unless !ref($path)
      && "$path" =~ /\A\$(?:\.[A-Za-z_][A-Za-z0-9_]*|\[(?:\d{1,9}|\*)\])*\z/;
    return "'$path'";
}

sub _join_keyword {
    my ($type) = @_;
    return
        $type eq 'cross' ? ( 'CROSS JOIN', '' )
      : $type eq 'inner' ? ( 'INNER JOIN', ' ON TRUE' )
      :                    ( 'LEFT JOIN', ' ON TRUE' );
}

sub _compile_json_rowset_join {
    my ( $self, $domain, $spec, $params ) = @_;
    Selecto::Error->throw( 'invalid_query',
        'JSON rowset source must be a JSON field' )
      unless ( $domain->resolve( $spec->{source_field} )->{type} // '' ) =~
      /\Ajsonb?\z/i;
    my $path = $self->_json_table_path( $spec->{path} );
    my @columns;
    for my $column ( sort keys %{ $spec->{columns} } ) {
        Selecto::Error->throw( 'invalid_query',
            'JSON rowset column must be a valid identifier' )
          unless "$column" =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
        $self->_json_typed_value_sql( 'NULL', $spec->{columns}{$column} );
        push @columns,
          $self->quote_identifier($column) . qq{ JSON PATH '\$."$column"'};
    }
    my $source = $self->_compile_expression( $domain,
        Selecto::Expression->field( $spec->{source_field} ), $params );
    my ($keyword) = _join_keyword( $spec->{type} );
    my $name = $self->quote_identifier( $spec->{name} );

    # Like SQLite, rows come from object elements only.
    my $element = $self->quote_identifier('__selecto_element');
    push @columns, "$element JSON PATH '\$'";
    return
        "$keyword JSON_TABLE($source, $path COLUMNS ("
      . join( ', ', @columns )
      . ")) AS $name"
      . (
        $spec->{type} eq 'cross'
        ? " ON JSON_TYPE($name.$element) = 'OBJECT'"
        : " ON JSON_TYPE($name.$element) = 'OBJECT'"
      );
}

sub _compile_array_rowset_join {
    my ( $self, $spec, $source ) = @_;
    $self->_repeatable_sql($source);
    my @columns = ( $self->quote_identifier('value') . q{ JSON PATH '$'} );
    unshift @columns,
      $self->quote_identifier( $spec->{ordinality} ) . ' FOR ORDINALITY'
      if defined $spec->{ordinality};
    my ( $keyword, $on ) = _join_keyword( $spec->{type} );

    # JSON_TABLE yields no rows for NULL or for a document that is not an array.
    return
"$keyword JSON_TABLE(CASE WHEN JSON_TYPE($source) = 'ARRAY' THEN $source END, '\$[*]' COLUMNS ("
      . join( ', ', @columns )
      . ')) AS '
      . $self->quote_identifier( $spec->{name} )
      . $on;
}

sub _compile_json_text {
    my ( $self, $source, $segments, $params ) = @_;
    $self->_repeatable_sql($source);
    my $extract = sub {
        push @$params, $_[0];
        return
          "JSON_EXTRACT($source, "
          . $self->placeholder( scalar @$params ) . ')';
    };

    # At most one reading of the path finds a value.
    my @texts = map {
        my ( $path, @arrays ) = @$_;
        my @tests =
          map { 'JSON_TYPE(' . $extract->($_) . ") = 'ARRAY'" } @arrays;
        my $text =
            'CASE JSON_TYPE('
          . $extract->($path)
          . ") WHEN 'NULL' THEN NULL ELSE JSON_UNQUOTE("
          . $extract->($path) . ') END';
        @tests ? "CASE WHEN @{[ join ' AND ', @tests ]} THEN $text END" : $text;
    } $self->_json_path_readings($segments);
    return @texts > 1 ? 'COALESCE(' . join( ', ', @texts ) . ')' : $texts[0];
}

# Both servers read index 0 of a value that is not an array as the value
# itself, so every index also tests that it indexes an array.
sub _compile_json_exists {
    my ( $self, $source, $segments, $params ) = @_;
    $self->_repeatable_sql($source);
    my $bind = sub {
        push @$params, $_[0];
        return $self->placeholder( scalar @$params );
    };
    my @tests = map {
        my ( $path, @arrays ) = @$_;
        join(
            ' AND ',
            "JSON_CONTAINS_PATH($source, 'one', " . $bind->($path) . ')',
            map {
                    "JSON_TYPE(JSON_EXTRACT($source, "
                  . $bind->($_)
                  . ")) = 'ARRAY'"
            } @arrays
        )
    } $self->_json_path_readings($segments);
    return '(' . join( ' OR ', map { "($_)" } @tests ) . ') IS TRUE';
}

# MySQL-family DATETIME has no zone, and instants are UTC, which
# _validate_instant_timezone holds an explicit zone to.
sub _date_trunc_instant_sql {
    my ( $self, $unit, $sql ) = @_;
    return $self->_date_trunc_sql( $unit, $sql );
}

my %TRUNC_FORMAT = (
    second => '%Y-%m-%d %H:%i:%s',
    minute => '%Y-%m-%d %H:%i:00',
    hour   => '%Y-%m-%d %H:00:00',
    day    => '%Y-%m-%d',
    month  => '%Y-%m-01',
    year   => '%Y-01-01',
);

sub _date_trunc_sql {
    my ( $self, $unit, $sql ) = @_;
    return "CAST(DATE_FORMAT($sql, '$TRUNC_FORMAT{$unit}') AS DATETIME)"
      if $TRUNC_FORMAT{$unit};
    $self->_repeatable_sql($sql);
    return "CAST(DATE_SUB(DATE($sql), INTERVAL WEEKDAY($sql) DAY) AS DATETIME)"
      if $unit eq 'week';
    return
"CAST(DATE_ADD(MAKEDATE(YEAR($sql), 1), INTERVAL QUARTER($sql) - 1 QUARTER) AS DATETIME)";
}

# Neither server allows LIMIT directly in a quantified subquery.
sub _quantified_subquery_sql {
    my ( $self, $query, $sql ) = @_;
    return $sql
      unless defined( $query->limit_value ) || defined( $query->offset_value );
    return $self->_derived_operand_sql( $sql, '__selecto_quantified' );
}

# Exact jsonb-style containment. JSON_CONTAINS also matches a scalar inside a
# nested array ({"a": [1]} contains {"a": 1}), which PostgreSQL does not.
sub _compile_json_contains {
    my ( $self, $field_sql, $placeholder, $params ) = @_;
    Selecto::Error->throw( 'invalid_query',
        'JSON containment needle must be bound by the compiler' )
      unless ref($params) eq 'ARRAY' && @$params;
    my $encoded = pop @$params;

    # Every number in the needle is exact: integers beyond 64 bits as
    # Math::BigInt, decimals as Math::BigFloat (JSON::PP's allow_bignum reads a
    # 20-character integer such as 18446744073709551616 as a float), built
    # without the host's Math::BigInt/BigFloat rounding settings.
    my $needle = Selecto::ExactMath::run(
        sub {
            Cpanel::JSON::XS->new->allow_nonref(1)
              ->allow_bignum(1)
              ->decode($encoded);
        }
    );
    $self->_repeatable_sql($field_sql);
    local $self->{_selecto_json_depth} = 0;
    return
      '(' . $self->_json_contains_sql( $field_sql, $needle, $params, 1 ) . ')';
}

sub _json_element_alias {
    my ($self) = @_;
    return $self->quote_identifier(
        '__selecto_json_' . ++$self->{_selecto_json_depth} );
}

sub _json_contains_sql {
    my ( $self, $json, $needle, $params, $root ) = @_;
    my $kind = "JSON_TYPE($json)";
    if ( ref($needle) eq 'HASH' ) {
        my @terms = ("$kind = 'OBJECT'");
        for my $key ( sort keys %$needle ) {
            ( my $escaped = $key ) =~ s/(["\\])/\\$1/g;

            # A literal, not a parameter: $member is repeated in nested tests.
            my $path   = _text_literal(qq{\$."$escaped"});
            my $exists = 'JSON_CONTAINS_PATH(' . $json . ", 'one', $path)";
            my $member = 'JSON_EXTRACT(' . $json . ", $path)";
            push @terms, $exists,
              $self->_json_contains_sql( $member, $needle->{$key}, $params, 0 );
        }
        return join( ' AND ', map { "($_)" } @terms );
    }
    if ( ref($needle) eq 'ARRAY' ) {
        my @terms = ("$kind = 'ARRAY'");
        for my $element (@$needle) {
            push @terms, $self->_json_array_has_sql(
                $json,
                sub {
                    my ($item) = @_;
                    return $self->_json_contains_sql( $item, $element, $params,
                        0 );
                }
            );
        }
        return join( ' AND ', map { "($_)" } @terms );
    }
    my $equal = $self->_json_scalar_equals_sql( $json, $needle, $params );
    return $equal unless $root;

    # Like jsonb, a root array contains a primitive among its elements.
    my $member = $self->_json_array_has_sql(
        $json,
        sub {
            return $self->_json_scalar_equals_sql( $_[0], $needle, $params );
        }
    );
    return "($equal) OR ($kind = 'ARRAY' AND $member)";
}

# A utf8mb4 string literal of any text, independent of sql_mode escaping.
sub _text_literal {
    my ($text) = @_;
    require Encode;
    my $bytes = Encode::encode( 'UTF-8', "$text" );
    return
      length($bytes)
      ? "CONVERT(X'" . unpack( 'H*', $bytes ) . "' USING utf8mb4)"
      : "''";
}

# Whether any element of the JSON array $json; $test renders the
# condition on one element's JSON value.
sub _json_array_has_sql {
    my ( $self, $json, $test ) = @_;
    my $alias = $self->_json_element_alias;
    my $item  = $self->quote_identifier('item');

    # Counted, not EXISTS: MySQL 8.4 semijoin rewrites of EXISTS over a
    # correlated JSON_TABLE in WHERE drop matching rows. The last condition is
    # always true for an element. It names the document outside JSON_TABLE, or
    # MySQL takes the count for a constant when the query is itself nested.
    return
"(SELECT COUNT(*) FROM JSON_TABLE(CASE WHEN JSON_TYPE($json) = 'ARRAY' THEN $json END, "
      . "'\$[*]' COLUMNS ($item JSON PATH '\$')) AS $alias WHERE "
      . $test->("$alias.$item")
      . " AND $json IS NOT NULL) > 0";
}

# Never NULL: a JSON null element read through JSON_TABLE is SQL NULL on MySQL.
sub _json_scalar_equals_sql {
    my ( $self, $json, $value, $params ) = @_;
    my $kind = "JSON_TYPE($json)";
    return "COALESCE($kind, 'NULL') = 'NULL'" unless defined $value;
    if ( JSON::PP::is_bool($value) ) {
        return
            "COALESCE($kind = 'BOOLEAN' AND JSON_UNQUOTE($json) = '"
          . ( $value ? 'true' : 'false' )
          . "', FALSE)";
    }
    Selecto::Error->throw( 'invalid_query',
        'JSON containment values must be JSON scalars, arrays or objects' )
      if ref($value)
      && !( blessed($value)
        && ( $value->isa('Math::BigInt') || $value->isa('Math::BigFloat') ) );
    my $text = JSON::PP->new->allow_nonref(1)->allow_bignum(1)->encode($value);
    if ( $text =~ /\A"/ ) {
        push @$params, "$value";
        return
"COALESCE($kind = 'STRING' AND CAST(JSON_UNQUOTE($json) AS BINARY) = CAST("
          . $self->placeholder( scalar @$params )
          . ' AS BINARY), FALSE)';
    }
    return $self->_json_number_equals_sql( $json, $text, $params );
}

sub _json_number_equals_sql {
    my ( $self, $json, $text, $params ) = @_;
    Selecto::Error->throw( 'invalid_query',
        'JSON containment number is outside the exact decimal range' )
      unless "$text" =~ /\A-?\d{1,35}(?:\.\d{1,30})?\z/;
    push @$params, "$text";
    return
"COALESCE(JSON_TYPE($json) IN ('INTEGER', 'UNSIGNED INTEGER', 'DECIMAL', 'DOUBLE') AND "
      . "CAST(JSON_UNQUOTE($json) AS DECIMAL(65, 30)) = CAST("
      . $self->placeholder( scalar @$params )
      . ' AS DECIMAL(65, 30)), FALSE)';
}

# Typed array predicates on a JSON array column, element by element.
sub _compile_array_predicate {
    my ( $self, $kind, $source, $type, $values, $params ) = @_;
    Selecto::Error->throw( 'invalid_query', "$kind requires values" )
      unless ref($values) eq 'ARRAY';
    $self->_repeatable_sql($source);
    my $equals = sub {
        my ( $item, $value ) = @_;
        Selecto::Error->throw( 'invalid_query',
            'array predicate values must be scalars' )
          if ref($value);
        return "COALESCE(JSON_TYPE($item), 'NULL') = 'NULL'"
          unless defined $value;
        if ( $type eq 'boolean' ) {
            return
"COALESCE(JSON_TYPE($item) = 'BOOLEAN' AND JSON_UNQUOTE($item) = '"
              . ( $value ? 'true' : 'false' )
              . "', FALSE)";
        }
        if ( $type eq 'integer' || $type eq 'decimal' ) {
            Selecto::Error->throw( 'invalid_query',
                'array predicate requires canonical typed elements' )
              unless eval {
                Selecto::InsertAdmission::_value( $type, $value,
                    'array element' );
                1;
              };
            Selecto::Error->throw( 'invalid_query',
                'array predicate requires canonical typed elements' )
              if $type eq 'integer' && "$value" !~ /\A-?\d{1,18}\z/;
            return $self->_json_number_equals_sql( $item, "$value", $params );
        }
        push @$params, "$value";
        return
"COALESCE(JSON_TYPE($item) = 'STRING' AND CAST(JSON_UNQUOTE($item) AS BINARY) = CAST("
          . $self->placeholder( scalar @$params )
          . ' AS BINARY), FALSE)';
    };
    my $is_array = "JSON_TYPE($source) = 'ARRAY'";
    if ( $kind eq 'array_contains' ) {
        return '(' . join(
            ' AND ',
            "($is_array)",
            map {
                my $value = $_;
                '('
                  . $self->_json_array_has_sql( $source,
                    sub { $equals->( $_[0], $value ) } ) . ')';
            } @$values
        ) . ')';
    }
    if ( $kind eq 'array_overlap' ) {
        return "(($is_array) AND " . $self->_json_array_has_sql(
            $source,
            sub {
                my ($item) = @_;
                return @$values
                  ? '('
                  . join( ' OR ', map { $equals->( $item, $_ ) } @$values )
                  . ')'
                  : 'FALSE';
            }
        ) . ')';
    }
    Selecto::Error->throw( 'invalid_query',
        "unsupported array predicate $kind" )
      unless $kind eq 'array_contained';
    return "(($is_array) AND NOT " . $self->_json_array_has_sql(
        $source,
        sub {
            my ($item) = @_;
            return @$values
              ? 'NOT ('
              . join( ' OR ', map { $equals->( $item, $_ ) } @$values ) . ')'
              : 'TRUE';
        }
    ) . ')';
}

sub _join_target_key {
    my ( $self, $sql, $cast ) = @_;
    return $sql unless defined($cast);
    Selecto::Error->throw( 'invalid_domain',
        'unsupported join target key cast' )
      unless $cast eq 'string';

    # An explicit binary collation compares the exact key text, like
    # PostgreSQL, whatever the connection and column collations are.
    return "CAST($sql AS CHAR CHARACTER SET utf8mb4) COLLATE utf8mb4_bin";
}

sub _compile_dialect_expression {
    my ( $self, $domain, $expression, $params ) = @_;
    my $kind = $expression->kind;
    return $self->_compile_text_search( $domain, $expression, $params )
      if $kind eq 'text_search' || $kind eq 'text_rank';
    return $self->_compile_datetime_format( $domain, $expression, $params )
      if $kind eq 'datetime_format';
    return $self->SUPER::_compile_dialect_expression( $domain, $expression,
        $params );
}

# MATCH ... AGAINST in boolean mode over a FULLTEXT index the host declares on
# exactly the searched root columns. Every word is required, as in a
# PostgreSQL tsquery of the simple configuration; the query is always bound.
sub _compile_text_search {
    my ( $self, $domain, $expression, $params ) = @_;
    my ( $fields, $literal, $options ) = @{ $expression->arguments };
    Selecto::Error->throw( 'invalid_query',
        'text search requires at least one governed field' )
      unless ref($fields) eq 'ARRAY' && @$fields && @$fields <= 16;
    Selecto::Error->throw( 'invalid_query',
        'text search options must be an object' )
      unless ref($options) eq 'HASH';
    my @columns;
    for my $field (@$fields) {
        Selecto::Error->throw( 'unsupported_feature',
            'MySQL-family text search requires plain fields, not expressions' )
          unless blessed($field)
          && $field->isa('Selecto::Expression')
          && $field->kind eq 'field';
        my $resolved = $domain->resolve( $field->arguments->[0] );
        Selecto::Error->throw( 'unsupported_feature',
'MySQL-family text search requires stored text fields of the root relation'
          )
          if $resolved->{association}
          || ( $resolved->{type} // '' ) !~ /\A(?:string|text)\z/
          || ref(
            $domain->field_metadata( $field->arguments->[0] )->{computed} );
        push @columns,
          $self->_qualified( $self->_root_alias, $resolved->{field} );
    }
    Selecto::SQL::_text_search_configuration( $options, 'MySQL-family' );
    Selecto::Error->throw( 'invalid_query',
        'text search query must be a non-empty literal string' )
      unless blessed($literal)
      && $literal->isa('Selecto::Expression')
      && $literal->kind eq 'literal'
      && defined( $literal->arguments->[0] )
      && !ref( $literal->arguments->[0] )
      && length( $literal->arguments->[0] )
      && length( $literal->arguments->[0] ) <= 4096;
    my $query = "" . $literal->arguments->[0];
    my $mode  = lc( $options->{mode} // 'plain' );
    my $against;
    if ( $mode eq 'prefix' ) {

        # Bound as the tsquery prefix form; rewritten to +word* terms in SQL.
        Selecto::Error->throw( 'invalid_query',
            'prefix search requires normalized word prefixes' )
          unless $query =~ /\A[\p{L}\p{N}_]+:\*(?: & [\p{L}\p{N}_]+:\*)*\z/u;
        push @$params, $query;
        $against =
            q{CONCAT('+', REPLACE(REPLACE(}
          . $self->placeholder( scalar @$params )
          . q{, ':*', '*'), ' & ', ' +'))};
    }
    elsif ( $mode eq 'plain' || $mode eq 'phrase' ) {
        my @words = map { lc } $query =~ /([\p{L}\p{N}_]+)/gu;
        Selecto::Error->throw( 'invalid_query',
            'text search requires a non-empty term' )
          unless @words;
        push @$params, $mode eq 'phrase'
          ? '"' . join( ' ', @words ) . '"'
          : join( ' ', map { "+$_" } @words );
        $against = $self->placeholder( scalar @$params );
    }
    else {
        Selecto::Error->throw( 'unsupported_feature',
            "MySQL-family text search mode $mode is unavailable" );
    }
    return
        'MATCH ('
      . join( ', ', @columns )
      . ") AGAINST ($against IN BOOLEAN MODE)";
}

my %AGGREGATE_KINDS = map { $_ => 1 } qw(
  count count_field count_distinct sum sum_zero avg min max true_count false_count true_percentage ratio_of_sums
  count_bucket grouping dimension_display group_spelling
);

# MariaDB has no LATERAL (nor derived tables that read the outer row). A
# lateral join lowers to a derived table of the bounded child relation that
# also selects its correlation keys and, for a limit or offset, a per-parent
# ROW_NUMBER over the child's order (with PostgreSQL NULL placement), joined
# on those keys and row numbers. Children whose per-parent semantics would
# change (grouping, aggregates, set operations, retargets) are refused.
sub _compile_lateral_joins {
    my ( $self, $domain, $query, $params ) = @_;
    my $laterals = $query->lateral_joins;
    return $self->SUPER::_compile_lateral_joins( $domain, $query, $params )
      unless @$laterals && $self->name eq 'mariadb';
    Selecto::Error->throw( 'unsupported_feature',
        'adapter does not support lateral joins' )
      unless $self->supports('lateral_join');
    my @joins;
    for my $spec (@$laterals) {
        $spec->{domain} =
          $self->_bounded_source_domain( $domain, $spec->{domain},
            "lateral_join $spec->{name}" );
        unless ( %{ $spec->{correlations} } ) {
            push @joins, $self->_uncorrelated_lateral_sql( $spec, $params );
            next;
        }
        my $child = $spec->{query};
        Selecto::Error->throw( 'unsupported_feature',
            'MariaDB lowers only ungrouped, non-aggregate lateral children' )
          if @{ $child->groups }
          || $child->grouping_mode ne 'plain'
          || @{ $child->set_operations }
          || defined( $child->retarget_spec )
          || @{ $child->lateral_joins }
          || grep { $AGGREGATE_KINDS{ $_->kind } } @{ $child->selections };
        my @columns = @{ $spec->{columns} };
        Selecto::Error->throw( 'invalid_query',
            'lateral projection width does not match declared columns' )
          unless @columns == @{ $child->selections };
        my @keys = sort keys %{ $spec->{correlations} };
        for my $key (@keys) {
            Selecto::Error->throw( 'invalid_query',
                'lateral correlations require root fields' )
              if $spec->{domain}->resolve($key)->{association}
              || $domain->resolve( $spec->{correlations}{$key} )->{association};
        }
        my @selections =
          map { $child->selections->[$_]->as( $columns[$_] ) } 0 .. $#columns;
        push @selections, map {
            Selecto::Expression->field( $keys[$_] )
              ->as("__selecto_lateral_key$_")
        } 0 .. $#keys;
        my ( $limit, $offset ) = ( $child->limit_value, $child->offset_value );
        my $ranked = defined($limit) || defined($offset);
        my @exact  = map {
            $self->_member_pair_exact( [ $domain, $spec->{correlations}{$_} ],
                [ $spec->{domain}, $_ ] )
        } @keys;

        # An exact correlation partitions the ranking by the key's utf8mb4
        # bytes, so a collation-equal key of another tenant ('7 ' for '7')
        # shares no partition (and no row numbers) with it.
        my @partitions = map { Selecto::Expression->field($_) } @keys;
        my %bytes      = map { ( refaddr( $partitions[$_] ) => 1 ) }
          grep { $exact[$_] } 0 .. $#keys;
        push @selections,
          Selecto::Expression->row_number(
            partition_by => \@partitions,
            order_by => [ map { [ $_->[0], $_->[1] ] } @{ $child->orders } ],
          )->as('__selecto_lateral_row')
          if $ranked;
        my $lowered = $child->_copy(
            selections   => \@selections,
            orders       => [],
            limit_value  => undef,
            offset_value => undef
        );
        my $statement = do {
            local $self->{_selecto_partition_bytes} = \%bytes;
            $self->_compile_single( $spec->{domain}, $lowered,
                root_alias => 'l_' . $spec->{name} );
        };
        my $sql =
          $self->_shift_placeholders( $statement->sql, scalar @$params );
        push @$params, @{ $statement->params };
        my $name = $self->quote_identifier( $spec->{name} );
        my @on   = map {
            $self->_identity_equal_sql(
                "$name." . $self->quote_identifier("__selecto_lateral_key$_"),
                $self->_qualified(
                    $self->_root_alias, $spec->{correlations}{ $keys[$_] }
                ),
                $exact[$_]
            )
        } 0 .. $#keys;
        if ($ranked) {
            my $row =
              "$name." . $self->quote_identifier('__selecto_lateral_row');
            my $start = int( $offset // 0 );
            push @on, "$row > $start";
            push @on, "$row <= " . ( $start + int($limit) ) if defined $limit;
        }
        push @joins,
            ( $spec->{type} eq 'left' ? 'LEFT JOIN' : 'INNER JOIN' )
          . " ($sql) AS $name ON "
          . join( ' AND ', @on );
    }
    return \@joins;
}

# A child that reads nothing of the parent row is an ordinary derived table.
sub _uncorrelated_lateral_sql {
    my ( $self, $spec, $params ) = @_;
    my $columns    = $spec->{columns};
    my $selections = $spec->{query}->selections;
    Selecto::Error->throw( 'invalid_query',
        'lateral projection width does not match declared columns' )
      unless @$columns == @$selections;
    my $statement = $self->_compile_lateral_child(
        $spec,
        $spec->{query}->_copy(
            selections => [
                map { $selections->[$_]->as( $columns->[$_] ) } 0 .. $#$columns
            ]
        ),
        []
    );
    my $sql = $self->_shift_placeholders( $statement->sql, scalar @$params );
    push @$params, @{ $statement->params };
    my $join =
        ( $spec->{type} eq 'cross' ? 'CROSS JOIN' : uc("$spec->{type} join") )
      . " ($sql) AS "
      . $self->quote_identifier( $spec->{name} );
    return $spec->{type} eq 'cross' ? $join : "$join ON TRUE";
}

sub _compile_function_laterals {
    my ( $self, $query, $params ) = @_;
    Selecto::Error->throw( 'unsupported_feature',
        'MariaDB has no lateral function sources' )
      if @{ $query->function_laterals } && $self->name eq 'mariadb';
    return $self->SUPER::_compile_function_laterals( $query, $params );
}

sub _values_source_cast_sql { return $_[1] eq 'INTEGER' ? 'SIGNED' : 'DOUBLE'; }

sub _values_cast_types {
    return {
        integer        => 'SIGNED',
        int            => 'SIGNED',
        bigint         => 'SIGNED',
        decimal        => \&Selecto::SQL::_values_decimal_sql,
        numeric        => \&Selecto::SQL::_values_decimal_sql,
        string         => 'CHAR',
        text           => 'CHAR',
        date           => 'DATE',
        datetime       => 'DATETIME(6)',
        naive_datetime => 'DATETIME(6)',
        utc_datetime   => 'DATETIME(6)',
    };
}

# Value expressions cast to fixed targets; a computed decimal keeps the
# widest scale both servers allow.
sub _value_type_sql {
    my ( $self, $type ) = @_;
    return 'DECIMAL(65, 30)'
      if lc("$type") eq 'decimal' || lc("$type") eq 'numeric';
    return $self->SUPER::_value_type_sql($type);
}

# RETURNING (and the generated keys and graphs built on it) is emulated by a
# re-read in the write's own transaction; see _execute_compiled_write_in_transaction.
# MySQL cannot upgrade an already-started transaction safely. Refuse the
# collection-governed path before hydration or DML until a protected provider
# owns transaction admission on this backend (MariaDB is a separate adapter).
sub _protect_collection_candidates {
    my ( $self, $engine, $graph, $contexts ) = @_;
    # A missing child can be refused on identity alone. Even a matching
    # child gives no assurance about complete collection membership.
    Selecto::WriteRules->_reject_missing_child( $engine, $graph, $contexts )
      if $engine && $graph && $contexts && !$self->dbh->{AutoCommit};
    Selecto::Error->throw( 'required_data_rule_pending',
        'adapter cannot protect complete collection candidates' );
}

sub write_capabilities {
    my ($self) = @_;
    return {
        %{ $self->SUPER::write_capabilities },
        upsert                 => 1,
        returning              => 1,
        generated_keys         => 1,
        write_graph            => 1,
        typed_insert_admission => 1
    };
}

sub _validate_write_intent {
    my ( $self, $write ) = @_;
    my @commands =
        ref($write) eq 'Selecto::Write::Command' ? ($write)
      : ref($write) eq 'Selecto::Write::Batch'   ? @{ $write->commands }
      :   map { $_->{command} } @{ $write->nodes };
    _refuse_scoped_upsert($_) for grep { $_->operation eq 'upsert' } @commands;

    # A graph child's parent binding becomes an assignment; ON DUPLICATE KEY
    # UPDATE could then resolve on any unique key of another parent's row.
    if ( ref($write) eq 'Selecto::Write::Graph' ) {
        Selecto::Error->throw(
            'unsupported_scope_predicate',
'MySQL-family adapters cannot confine a bound graph child upsert to its parent',
            { upsert_strategy => 'on_duplicate_key' }
          )
          if grep {
            $_->{command}->operation eq 'upsert' && @{ $_->{bindings} // [] }
          } @{ $write->nodes };
    }
    return 1;
}

# ON DUPLICATE KEY UPDATE has no WHERE: it updates whichever row holds the
# conflicting key, so it cannot keep a write scope (tenant, caller or
# required predicate). Such upserts are refused, as by the Elixir and Go
# MySQL-family adapters. Query-enforced upserts keep the shared refusal.
sub _refuse_scoped_upsert {
    my ($command) = @_;
    return if defined $command->query_enforcement;
    Selecto::Error->throw(
        'unsupported_scope_predicate',
        'MySQL-family adapters cannot apply write scope predicates to upserts',
        { upsert_strategy => 'on_duplicate_key' }
      )
      if defined( $command->predicate ) || defined( $command->scope_predicate );
}

sub _compile_write {
    my ( $self, $command ) = @_;
    _refuse_scoped_upsert($command) if $command->operation eq 'upsert';
    local $self->{_selecto_identity_columns} =
      $self->_write_identity_columns($command);
    local $self->{_selecto_write_timestamps} =
      $self->_write_timestamp_columns($command);
    local $self->{_selecto_write_scope_nodes} =
      Selecto::SQL::_write_scope_nodes($command);
    local $self->{_selecto_write_types} = _write_field_types($command);
    local $self->{_selecto_write_tenant_fields} =
      _write_tenant_fields($command);
    local $self->{_selecto_write_integer_text} =
      $self->_write_integer_text_columns($command);
    local $self->{_selecto_write_storage} =
      $self->_write_storage_types($command);
    local $self->{_selecto_write_numeric} =
      $self->_write_numeric_specs($command);
    return $self->SUPER::_compile_write($command);
}

# A WHERE needs FROM DUAL, and a parent read through a derived table may be
# the updated table itself (MySQL error 1093); LIMIT keeps it materialized.
sub _guarded_insert_source {
    my ( $self, $values, $guard ) = @_;
    return 'SELECT ' . join( ', ', @$values ) . " FROM DUAL WHERE $guard";
}

# FOR SHARE is not MariaDB's.
sub _compile_read_anchor {
    my ( $self, $query, $compile ) = @_;
    my $statement = $compile->($query);
    return $statement->derive( sql => $statement->sql . ' LOCK IN SHARE MODE' );
}

# Holds the rows that a write refers to until it is committed: another transaction could
# else move or delete one that the write has just found. MySQL asks for more than SELECT
# under the older name, which is MariaDB's only one.
sub _parent_lock {
    return $_[0]->name eq 'mysql' ? ' FOR SHARE' : ' LOCK IN SHARE MODE';
}

sub _foreign_key_exists_sql {
    my ( $self, $select ) = @_;
    my $lock = $self->_parent_lock;
    return "EXISTS ($select$lock)" if $self->{_selecto_shared_read};
    return
        'EXISTS (SELECT 1 FROM ('
      . $select
      . " LIMIT 1$lock) AS "
      . $self->quote_identifier('selecto_fk_check') . ')';
}

# MariaDB has no derived table that names a column outside it, and reads the table
# that it updates. MySQL is the other way round.
sub _correlated_exists_sql {
    my ( $self, $select, $same ) = @_;
    return $same && $self->name eq 'mysql'
      ? $self->_foreign_key_exists_sql($select)
      : "EXISTS ($select" . $self->_parent_lock . ')';
}

# An upsert runs as an insert or an update (_execute_upsert), each with its guards.
sub _conflict_guards_in_clause { return 0; }

# Upserts never use ON DUPLICATE KEY UPDATE, which resolves on whichever
# unique key collides first (the primary key before the declared target) and
# has no WHERE. They are emulated with PostgreSQL ON CONFLICT semantics; see
# _execute_upsert. A preview shows the INSERT branch.
sub _compile_upsert_clause {
    my ( $self, $conflict, $updates ) = @_;
    Selecto::Error->throw( 'invalid_write',
        'MySQL-family upserts require update fields' )
      unless @$updates;

    # _execute_upsert puts them on the update.
    delete $self->{_selecto_stored_tenants};
    return '';
}

# The declared conflict target must be exactly the columns of a real unique
# index (no prefix or functional part), so at most one row can hold its
# values. The table is read first: its shared metadata lock keeps the index
# set unchanged until the write transaction ends.
sub _admit_upsert_conflict {
    my ( $self, $command ) = @_;
    my $refuse = sub {
        Selecto::Error->throw(
            'unsupported_upsert_conflict_target',
'MySQL-family adapters cannot guarantee the declared upsert conflict target',
            { reason => $_[0] }
        );
    };
    my $table    = Selecto::Identifier::checked( $command->relation );
    my $conflict = $command->metadata->{conflict_target};
    $refuse->('conflict_target_invalid')
      unless ref($conflict) eq 'ARRAY' && @$conflict;
    my %target = map { ( Selecto::Identifier::checked($_) => 1 ) } @$conflict;
    my $dbh    = $self->dbh;
    my $indexes;
    my $ok = eval {
        $dbh->do(
            $self->_statement_sql(
                    'SELECT 1 FROM '
                  . $self->quote_identifier($table)
                  . ' WHERE 1 = 0'
            )
        );
        $self->_require_transactional_table($table);
        $indexes = $dbh->selectall_arrayref(
            $self->_statement_sql(
q{SELECT INDEX_NAME, COLUMN_NAME, SUB_PART FROM information_schema.STATISTICS
            WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ? AND NON_UNIQUE = 0 ORDER BY INDEX_NAME, SEQ_IN_INDEX}
            ),
            undef,
            $table
        );
        1;
    };
    die $self->normalize_error($@) unless $ok;
    my %index;
    for my $row (@$indexes) {
        my ( $name, $column, $prefix ) = @$row;
        my $entry = $index{$name} //= { columns => {}, usable => 1 };
        $entry->{usable}           = 0 if !defined($column) || defined($prefix);
        $entry->{columns}{$column} = 1 if defined $column;
    }
    my ($matched) = grep {
        my $entry = $index{$_};
        $entry->{usable}
          && keys( %{ $entry->{columns} } ) == keys(%target)
          && !grep { !$entry->{columns}{$_} }
          keys %target
    } sort keys %index;
    $refuse->('no_matching_unique_index') unless defined $matched;
    return lc $matched;
}

# FOR UPDATE, savepoints and rollback need a transactional engine; a MyISAM
# table would apply every statement immediately and ignore both. A view has
# no engine of its own and is refused too.
sub _require_transactional_table {
    my ( $self, $table ) = @_;
    my ($engine) = $self->dbh->selectrow_array(
        $self->_statement_sql(
            q{SELECT ENGINE FROM information_schema.TABLES
        WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ?}
        ),
        undef,
        $table
    );
    Selecto::Error->throw(
        'write_capability_missing',
        'MySQL-family writes require an InnoDB table',
        { reason => 'non_transactional_engine' }
    ) unless defined($engine) && uc($engine) eq 'INNODB';
    return 1;
}

# PostgreSQL ON CONFLICT (target) DO UPDATE, in the write's transaction: a
# locking read of the one row holding the target values (FOR UPDATE, which
# under REPEATABLE READ also locks the gap so no concurrent insert can take
# the key), then an UPDATE of that row confined to the target values, or a
# plain INSERT that any other unique collision fails as it would in
# PostgreSQL. A NULL target value never conflicts.
sub _execute_upsert {
    my ( $self, $command ) = @_;
    $self->_admit_upsert_conflict($command);
    my $metadata    = $command->metadata;
    my $assignments = $command->assignments;
    my ( @terms, $null );
    for my $field ( @{ $metadata->{conflict_target} } ) {
        my $value = $assignments->{$field};
        $value = $value->arguments->[0]
          if blessed($value)
          && $value->isa('Selecto::Write::Expression')
          && $value->kind eq 'literal';
        Selecto::Error->throw(
            'unsupported_upsert_conflict_target',
            'MySQL-family upsert conflict target values must be literals',
            { field => $field }
        ) if !exists( $assignments->{$field} ) || ref($value);
        $null = 1 unless defined $value;
        push @terms, Selecto::Expression->eq( $field, $value );
    }
    my $target = Selecto::QueryEnforcement::combine(@terms);

    # The row that is found keeps its tenant.
    my $kept = Selecto::QueryEnforcement::combine(
        @terms,
        map {
            my $tenant = Selecto::Engine::_literal_value( $assignments->{$_} );
            defined($tenant)
              ? Selecto::Expression->eq( $_, $tenant )
              : Selecto::Expression->is_null($_)
        } @{ $metadata->{__selecto_stored_tenants} // [] }
    );
    my $table = $self->quote_identifier(
        Selecto::Identifier::checked( $command->relation ) );
    my %branch_metadata = %$metadata;
    delete @branch_metadata{qw(conflict_target upsert_update_fields returning)};
    my %shared = (
        relation       => $command->relation,
        expected_count => $command->expected_count,
        metadata       => \%branch_metadata
    );

 # The parent that a field of the row chooses is that of the new row, or that of
 # the stored one.
    my ( @inserted, @updated );
    for my $guard ( @{ $command->foreign_key_guards } ) {
        my $stored = delete $guard->{conflict};
        push @inserted, $guard unless $stored;
        push @updated,  $guard if $stored || !$guard->{parents};
    }
    my $insert = Selecto::Write::Command->new(
        %shared,
        operation          => 'insert',
        assignments        => $assignments,
        foreign_key_guards => \@inserted
    );
    my $run = sub {
        $self->SUPER::_execute_compiled_write_in_transaction( $_[0],
            $self->SUPER::_compile_write( $_[0] ) );
    };
    my $result;
    my ( $where, @params );
    unless ($null) {
        $where = $self->_compile_write_predicate( $target, \@params );
    }

    # Locks and updates the target's row; false when no such row exists.
    my $update_target = sub {
        my $rows;
        my $ok = eval {
            $rows = $self->dbh->selectall_arrayref(
                $self->_statement_sql(
                    "SELECT 1 FROM $table WHERE $where FOR UPDATE"),
                undef, @params
            );
            1;
        };
        die $self->normalize_error($@) unless $ok;
        return 0                       unless @$rows;
        my $update = Selecto::Write::Command->new(
            %shared,
            operation          => 'update',
            foreign_key_guards => \@updated,
            predicate          => $kept,
            assignments        => {
                map { ( $_ => $assignments->{$_} ) }
                  @{ $metadata->{upsert_update_fields} }
            }
        );
        $result = $run->($update);
        return 1;
    };
    my $done = sub {
        Selecto::Write::Result->new(
            operation     => 'upsert',
            affected_rows => $result->affected_rows,
            values        => {}
        );
    };

    # An existing row is the common case: a plain snapshot read finds it and
    # goes straight to a record lock. Inserting first would leave a shared
    # lock on the duplicate record (a savepoint rollback does not release it),
    # and sessions racing on one row would each hold it while asking for the
    # exclusive lock: a deadlock.
    if ( !$null ) {
        my $present;
        my $ok = eval {
            ($present) = $self->dbh->selectrow_array(
                $self->_statement_sql(
                    "SELECT 1 FROM $table WHERE $where LIMIT 1"),
                undef, @params
            );
            1;
        };
        die $self->normalize_error($@) unless $ok;
        return $done->() if $present && $update_target->();
    }

    # Absent: INSERT first, in a savepoint. Locking an absent key first
    # (SELECT ... FOR UPDATE) takes a gap lock that two sessions on the same
    # new key hold together, and both then deadlock inserting. The insert
    # takes the key's record lock directly; a loser waits for the winner and
    # gets 1062.
    my $savepoint = Selecto::SQL::_savepoint_name('selecto_upsert');
    eval { $self->_savepoint_command( create => $savepoint ); 1 }
      or die $self->_transaction_control_error($@);
    my $inserted = eval { $result = $run->($insert); 1 };
    my $error    = $@;
    if ($inserted) {
        eval { $self->_savepoint_command( release => $savepoint ); 1 }
          or die $self->_transaction_control_error($@);
        return $done->();
    }

    # A deadlock victim's whole transaction is already rolled back, its
    # savepoint with it: the failed ROLLBACK TO (1305) must not replace the
    # typed retryable error. Any other failure to restore the savepoint also
    # ends the upsert with its original error.
    my $restored = $self->_undo_savepoint( $savepoint, $error );
    die $error
      unless $restored
      && blessed($error)
      && $error->isa('Selecto::Error')
      && $error->code eq 'database_unique_violation'
      && !$null;

    # As PostgreSQL's arbiter index does, the declared target alone decides
    # whether this is a conflict, whichever unique key the server reported
    # first (the primary key is checked before the target). When no target
    # row exists the collision was only on another unique key and the
    # original unique violation stands.
    die $error unless $update_target->();
    return $done->();
}

# RETURNING fields are validated as usual but compiled into no SQL; the
# executor re-reads them.
sub _append_returning {
    my ( $self, $sql, $params, $command ) = @_;
    my $returning = $command->metadata->{returning} // [];
    return $self->SUPER::_append_returning( $sql, $params, $command )
      unless ref($returning) eq 'ARRAY' && @$returning;
    my $compiled = $self->SUPER::_append_returning( $sql, $params,
        $command->with_metadata( { %{ $command->metadata }, returning => [] } )
    );
    Selecto::Error->throw( 'invalid_write',
        'returning must be an array of declared identifiers' )
      if grep { ref($_) || !defined($_) || !Selecto::Identifier::checked($_) }
      @$returning;
    return { %$compiled, returning => [], returning_emulated => [@$returning] };
}

# Neither server has UPDATE ... RETURNING (MySQL has no RETURNING at all), so
# a returning write re-reads its rows inside its own transaction, by primary
# key and under the write's scope predicate:
# - update/delete first lock the keys the write's full predicate and guards
#   select (FOR UPDATE), the DML then changes exactly those locked rows, and
#   an update re-reads them while a delete returns what it read before;
# - insert reads the row by its assigned key or AUTO_INCREMENT id, and an
#   upsert by its conflict target, which the index proof makes unique.
# A re-read that disagrees with the affected count fails the write.
sub _execute_compiled_write_in_transaction {
    my ( $self, $command, $compiled ) = @_;
    local $self->{_selecto_identity_columns} =
      $self->_write_identity_columns($command);
    local $self->{_selecto_write_timestamps} =
      $self->_write_timestamp_columns($command);
    local $self->{_selecto_write_scope_nodes} =
      Selecto::SQL::_write_scope_nodes($command);
    local $self->{_selecto_write_types} = _write_field_types($command);
    local $self->{_selecto_write_tenant_fields} =
      _write_tenant_fields($command);
    local $self->{_selecto_write_integer_text} =
      $self->_write_integer_text_columns($command);
    local $self->{_selecto_write_storage} =
      $self->_write_storage_types($command);
    local $self->{_selecto_write_numeric} =
      $self->_write_numeric_specs($command);
    my $operation = $command->operation;

    # Every write may be refused after its statement (cardinality, row
    # ceiling, post-image, RETURNING and stored-row checks, an AFTER trigger
    # that SIGNALs), and in a batch or graph a later command's refusal must
    # undo the earlier ones; only a transactional engine can roll that back:
    # MEMORY, MyISAM and Aria apply each statement at once. The table is read
    # first so its metadata lock holds until commit, then it must be InnoDB.
    # A catalog that cannot answer is refused too.
    my $ok = eval {
        my $table = Selecto::Identifier::checked( $command->relation );
        $self->dbh->do(
            $self->_statement_sql(
                'SELECT 1 FROM ' . $self->quote_identifier($table) . ' LIMIT 0'
            )
        );
        $self->_require_transactional_table($table);
        1;
    };
    die $self->normalize_error($@) unless $ok;

    # Affected-row counts are matched rows only with CLIENT_FOUND_ROWS, the
    # DBD::MariaDB default; a handle that names it off in its DSN is refused.
    # (A connect-attribute override is not readable back; hosts must keep it.)
    Selecto::Error->throw( 'write_capability_missing',
'MySQL-family writes require mariadb_client_found_rows (matched-row counts)'
      )
      if ( $operation eq 'update' || $operation eq 'upsert' )
      && ( eval { $self->dbh->{Name} } // '' ) =~
      /(?:\A|;)\s*mariadb_client_found_rows\s*=\s*0\b/;
    my @returning = @{ $compiled->{returning_emulated} // [] };
    unless (@returning) {
        return $self->_execute_upsert($command) if $operation eq 'upsert';
        my $result =
          $self->SUPER::_execute_compiled_write_in_transaction( $command,
            $compiled );
        $self->_verify_inserted_row( $command, $result )
          if $operation eq 'insert';
        return $result;
    }
    my $metadata = $command->metadata;
    Selecto::Error->throw( 'write_capability_missing',
        'MySQL-family RETURNING requires the governing primary key' )
      unless defined( $metadata->{__selecto_primary_key} )
      && !ref( $metadata->{__selecto_primary_key} );
    my $key =
      Selecto::Identifier::checked( $metadata->{__selecto_primary_key} );
    Selecto::Error->throw( 'write_capability_missing',
        'MySQL-family RETURNING requires the governing tenant columns' )
      unless ref( $metadata->{__selecto_tenant_fields} ) eq 'ARRAY';

  # The re-read finds rows by their captured keys; a key change would lose them.
    Selecto::Error->throw(
        'write_capability_missing',
        'MySQL-family RETURNING cannot follow an update of the primary key',
        { field => $key }
    ) if $operation eq 'update' && exists $command->assignments->{$key};

    # An insert or upsert re-reads its row by the assigned key or conflict
    # target; a BEFORE INSERT trigger can rewrite them (NEW.id := 1000), so
    # the re-read would return another row's values. Refused whatever the
    # write's scope, after the table's metadata lock is taken.
    $self->_refuse_before_insert_triggers(
        Selecto::Identifier::checked( $command->relation ) )
      if $operation eq 'insert' || $operation eq 'upsert';
    my ( $keys, $before );
    if ( $operation eq 'update' || $operation eq 'delete' ) {
        $keys = $self->_locked_write_keys( $command, $key );
        $before =
          $self->_returning_rows( $command, \@returning,
            Selecto::Expression->in( $key, $keys ) )
          if $operation eq 'delete' && @$keys;
    }
    my $result =
        $operation eq 'upsert'
      ? $self->_execute_upsert($command)
      : $self->SUPER::_execute_compiled_write_in_transaction( $command,
        { %$compiled, returning => [] } );
    my $affected = $result->affected_rows;
    my $rows     = [];
    if ( $operation eq 'update' ) {
        $rows =
          $self->_returning_rows( $command, \@returning,
            Selecto::Expression->in( $key, $keys ) )
          if @$keys;
    }
    elsif ( $operation eq 'delete' ) {
        $rows = $before // [];
    }
    elsif ($affected) {
        $rows = $self->_returning_rows( $command, \@returning,
            $self->_inserted_identity( $command, $key ) );
    }

    # Captured, written and re-read counts must agree: a row the update moved
    # out of its tenant scope is not re-read, and the write rolls back.
    my $expected = $operation eq 'insert'
      || $operation eq 'upsert' ? ( $affected ? 1 : 0 ) : $affected;
    Selecto::Error->throw( 'write_returning_missing',
        'write returning re-read disagrees with the affected rows' )
      unless @$rows == $expected && ( !$keys || @$keys == $affected );
    Selecto::Error->throw( 'write_returning_missing',
        'write did not return the requested row' )
      if !@$rows && !exists( $metadata->{expected_cardinality} );
    $self->_verify_inserted_row( $command, $result, $rows )
      if $operation eq 'insert';
    my %values;
    @values{@returning} = @{ $rows->[0] } if @$rows;
    return Selecto::Write::Result->new(
        operation     => $operation,
        affected_rows => $affected,
        values        => \%values
    );
}

# A guarded insert was admitted by casting its candidate to the column
# storage (type, scale, collation). The stored row is checked again in the
# write transaction: it must still satisfy the enforced predicate when read
# back by its key, or the write fails with query_rule_violation and rolls
# back. This covers storage effects the candidate cast cannot see.
sub _verify_inserted_row {
    my ( $self, $command, $result ) = @_;
    return unless $result->affected_rows;
    my $predicate = _write_predicate_expression($command);
    return
      unless defined($predicate)
      && exists $command->metadata->{__selecto_insert_types};
    my $declared = $command->metadata->{__selecto_primary_key};
    my @keys =
      map  { Selecto::Identifier::checked($_) }
      grep { defined && !ref }
      ref($declared) eq 'ARRAY' ? @$declared : ($declared);
    Selecto::Error->throw( 'query_rule_not_evaluable',
        'guarded insert verification requires the primary key' )
      unless @keys && @keys == ( ref($declared) eq 'ARRAY' ? @$declared : 1 );
    my $table = Selecto::Identifier::checked( $command->relation );

    # The re-read finds the inserted row by its key only when the key is
    # really unique: it must contain an enforced PRIMARY/UNIQUE index of NOT
    # NULL, whole columns, or the count could find another row. Storage
    # effects the candidate cast cannot see (CHAR(n) and TEXT-family
    # trailing blanks) are decided here alone, so without such a key the
    # insert is refused whatever the column type. Read in this write's
    # transaction.
    Selecto::Error->throw( 'query_rule_not_evaluable',
        'guarded insert verification requires a unique primary key' )
      unless $self->_unique_key_columns( $table, \@keys );
    my $identity =
        @keys == 1
      ? $self->_inserted_identity( $command, $keys[0] )
      : Selecto::Expression->all(
        map { $self->_inserted_identity( $command, $_, 1 ) } @keys );

    # The identity must find exactly the inserted rows, and each must still
    # satisfy the enforced predicate.
    my @params;
    my $satisfied = $self->_compile_write_predicate( $predicate, \@params );
    my $where     = $self->_compile_write_predicate( $identity,  \@params );
    my $sql =
"SELECT COUNT(*), COALESCE(SUM(CASE WHEN ($satisfied) THEN 1 ELSE 0 END), 0) FROM "
      . $self->quote_identifier($table)
      . " WHERE $where";
    my ( $count, $matched );
    my $ok = eval {
        ( $count, $matched ) =
          $self->dbh->selectrow_array( $self->_statement_sql($sql),
            undef, @params );
        1;
    };
    die $self->normalize_error($@) unless $ok;
    Selecto::Error->throw(
        'query_rule_violation',
        'stored row does not satisfy the enforced query',
        { truth_value => 'false_or_unknown' }
      )
      unless defined($count)
      && defined($matched)
      && $count == $result->affected_rows
      && $matched == $count;
    return 1;
}

# True when @$keys contain every column of a PRIMARY or UNIQUE index whose
# columns are whole (no prefix part) and NOT NULL: such keys identify at most
# one row.
sub _unique_key_columns {
    my ( $self, $table, $keys ) = @_;
    my $indexes;
    my $ok = eval {
        $indexes = $self->dbh->selectall_arrayref(
            $self->_statement_sql(
                q{SELECT s.INDEX_NAME, s.COLUMN_NAME, s.SUB_PART, c.IS_NULLABLE
            FROM information_schema.STATISTICS s LEFT JOIN information_schema.COLUMNS c
              ON c.TABLE_SCHEMA = s.TABLE_SCHEMA AND c.TABLE_NAME = s.TABLE_NAME AND c.COLUMN_NAME = s.COLUMN_NAME
            WHERE s.TABLE_SCHEMA = DATABASE() AND s.TABLE_NAME = ? AND s.NON_UNIQUE = 0
            ORDER BY s.INDEX_NAME, s.SEQ_IN_INDEX}
            ),
            undef,
            $table
        );
        1;
    };
    die $self->normalize_error($@) unless $ok;
    my %null = map { ( lc( $_->[1] ) => uc( $_->[3] // 'YES' ) ) }
      grep { defined( $_->[1] ) } @$indexes;
    my %want = map { ( lc($_) => 1 ) } @$keys;
    my %index;
    for my $row (@$indexes) {
        my ( $name, $column, $prefix ) = @$row;
        my $entry = $index{$name} //= { columns => {}, usable => 1 };
        $entry->{usable} = 0 if !defined($column) || defined($prefix);
        $entry->{columns}{ lc $column } = 1 if defined $column;
    }
    for my $entry ( map { $index{$_} } sort keys %index ) {
        my $columns = $entry->{columns};
        next unless $entry->{usable} && keys %$columns;
        return 1
          unless grep { !$want{$_} || ( $null{$_} // 'YES' ) ne 'NO' }
          keys %$columns;
    }
    return 0;
}

# Refuse a RETURNING insert or upsert on a table with any BEFORE INSERT
# trigger. The table is read first in the write's transaction, so its shared
# metadata lock keeps a concurrent CREATE TRIGGER out until commit.
sub _refuse_before_insert_triggers {
    my ( $self, $table ) = @_;
    my $dbh = $self->dbh;
    my $triggers;
    my $ok = eval {
        $dbh->do(
            $self->_statement_sql(
                'SELECT 1 FROM ' . $self->quote_identifier($table) . ' LIMIT 0'
            )
        );
        ($triggers) = $dbh->selectrow_array(
            $self->_statement_sql(
                q{SELECT COUNT(*) FROM information_schema.TRIGGERS
            WHERE EVENT_OBJECT_SCHEMA = DATABASE() AND EVENT_OBJECT_TABLE = ?
              AND EVENT_MANIPULATION = 'INSERT' AND ACTION_TIMING = 'BEFORE'}
            ),
            undef,
            $table
        );
        1;
    };
    die $self->normalize_error($@) unless $ok;
    Selecto::Error->throw(
        'write_capability_missing',
'MySQL-family RETURNING cannot follow a row a BEFORE INSERT trigger may rewrite',
        { relation => $table }
    ) if !defined($triggers) || $triggers;
    return;
}

sub _write_predicate_expression {
    my ($command) = @_;
    return Selecto::QueryEnforcement::combine(
        $command->predicate,
        $command->scope_predicate,
        defined( $command->query_enforcement )
        ? $command->query_enforcement->predicate
        : undef
    );
}

sub _locked_write_keys {
    my ( $self, $command, $key ) = @_;
    my @params;
    my $where =
      $self->_compile_write_predicate( _write_predicate_expression($command),
        \@params );
    if ( $command->operation eq 'update' ) {
        my $guard = $self->_compile_foreign_key_guards( $command, \@params );
        $where = "($where) AND $guard" if defined $guard;
    }
    my $bounds = $self->_validate_write_cardinality($command);
    my $column = $self->quote_identifier($key);
    my $sql =
      "SELECT $column FROM "
      . $self->quote_identifier(
        Selecto::Identifier::checked( $command->relation ) )
      . " WHERE $where ORDER BY $column"
      . (
        defined( $bounds->{maximum} )
        ? ' LIMIT ' . ( $bounds->{maximum} + 1 )
        : ''
      ) . ' FOR UPDATE';
    my $keys;
    my $ok = eval {
        $self->_require_transactional_table(
            Selecto::Identifier::checked( $command->relation ) );
        $keys = $self->dbh->selectcol_arrayref( $self->_statement_sql($sql),
            undef, @params );
        1;
    };
    die $@ if !$ok && blessed($@) && $@->isa('Selecto::Error');
    die $self->normalize_error($@) unless $ok;
    return $keys;
}

sub _returns_generated_key { return 0 }

# Of two writes of one key to two tables, neither sees the other's row before it is
# committed. Each checks its key again once its own row is written: the later one
# then waits for the other.
sub _rechecks_shared_keys { return 1 }

sub _shared_key_read {
    my ( $self, $compile ) = @_;
    local $self->{_selecto_shared_read} = 1;
    return $compile->();
}

sub _generated_key {
    my ( $self, $command, $key ) = @_;
    my $value = $self->_inserted_identity( $command, $key )->arguments->[1];
    return blessed($value)
      && $value->isa('Selecto::Expression')
      ? $value->arguments->[0]
      : $value;
}

# The inserted row's identity. LAST_INSERT_ID is used only when the server
# generated the key: the key column is AUTO_INCREMENT and the insert omitted
# it or assigned NULL/DEFAULT. Any other assigned key must be a literal.
sub _inserted_identity {
    my ( $self, $command, $key, $assigned_only ) = @_;
    my $assignments = $command->assignments;
    my $literal     = sub {
        my ($field) = @_;
        my $value = $assignments->{$field};
        $value = $value->arguments->[0]
          if blessed($value)
          && $value->isa('Selecto::Write::Expression')
          && $value->kind eq 'literal';
        Selecto::Error->throw(
            'write_capability_missing',
            'MySQL-family RETURNING requires a literal identity value',
            { field => $field }
        ) if !defined($value) || ref($value);
        return $value;
    };
    my $table = Selecto::Identifier::checked( $command->relation );

    # An AUTO_INCREMENT column assigned a value the server reads as zero
    # ('0', '00', ' 0', '0.0', '-0', FALSE: anything it converts to 0)
    # gets a generated value unless NO_AUTO_VALUE_ON_ZERO is set, so a
    # re-read by the assigned value would find another row (id 0's). Such
    # a column re-reads only by a canonical nonzero integer; any other
    # spelling is refused rather than guessed.
    my $exact_auto = sub {
        my ( $field, $value ) = @_;
        return $value unless $self->_auto_increment_column( $table, $field );
        Selecto::Error->throw(
            'write_capability_missing',
'MySQL-family RETURNING requires a canonical nonzero value for an AUTO_INCREMENT key',
            { field => $field }
        ) unless "$value" =~ /\A-?[1-9]\d{0,19}\z/;
        return $value;
    };
    if ( $command->operation eq 'upsert' ) {
        my @terms = map {
            Selecto::Expression->eq( $_, $exact_auto->( $_, $literal->($_) ) )
        } @{ $command->metadata->{conflict_target} };
        return @terms == 1 ? $terms[0] : Selecto::Expression->all(@terms);
    }
    if ( exists $assignments->{$key} ) {
        my $value     = $assignments->{$key};
        my $generated = !defined($value)
          || (
               blessed($value)
            && $value->isa('Selecto::Write::Expression')
            && (
                $value->kind eq 'default'
                || ( $value->kind eq 'literal'
                    && !defined( $value->arguments->[0] ) )
            )
          );
        return Selecto::Expression->eq( $key,
            $exact_auto->( $key, $literal->($key) ) )
          unless $generated;
    }

    # A column of a composite key must be assigned.
    Selecto::Error->throw(
        'query_rule_not_evaluable',
        'guarded insert verification requires every key column',
        { field => $key }
    ) if $assigned_only;
    my $id;
    my $ok = eval { $id = $self->dbh->{mariadb_insertid}; 1 };
    die $self->normalize_error($@) unless $ok;
    Selecto::Error->throw( 'write_capability_missing',
'MySQL-family RETURNING requires an assigned or AUTO_INCREMENT primary key'
      )
      unless $self->_auto_increment_column( $table, $key )
      && defined($id)
      && "$id" =~ /\A[1-9]\d*\z/;
    return Selecto::Expression->eq( $key, "$id" );
}

# Whether $column of $table (in the current database) is AUTO_INCREMENT,
# read from the catalog in the write's transaction.
sub _auto_increment_column {
    my ( $self, $table, $column ) = @_;
    my $extra;
    my $ok = eval {
        ($extra) = $self->dbh->selectrow_array(
            $self->_statement_sql(
                q{SELECT EXTRA FROM information_schema.COLUMNS
            WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ? AND COLUMN_NAME = ?}
            ),
            undef,
            $table,
            $column
        );
        1;
    };
    die $self->normalize_error($@) unless $ok;
    return defined($extra) && $extra =~ /\bauto_increment\b/i ? 1 : 0;
}

# The top-level eq/IN conjuncts of the write scope on its tenant columns
# (engine tenant, writes.scope.tenant, pins). Non-tenant required predicates
# are left out: an update may legitimately change what they read, and the
# rows were already captured under the write's full condition.
sub _tenant_conjuncts {
    my ($command) = @_;
    my %tenant = map { ( $_ => 1 ) }
      @{ $command->metadata->{__selecto_tenant_fields} // [] };

    # An update's re-read follows the conditions that its stored row must meet,
    # not all those that it was found by.
    my $metadata        = $command->metadata;
    my $governed_update = $command->operation eq 'update'
      && exists $metadata->{__selecto_primary_key};
    my @pending =
      grep { blessed($_) } (
          $governed_update
        ? $metadata->{__selecto_post_image_scope}
        : $command->scope_predicate
      );
    my @kept;
    while ( my $expression = shift @pending ) {
        next
          unless blessed($expression)
          && $expression->isa('Selecto::Expression');
        if ( $expression->kind eq 'and' ) {
            push @pending, @{ $expression->arguments->[0] };
            next;
        }
        my $field = $expression->arguments->[0];
        push @kept, $expression
          if ( $expression->kind eq 'eq' || $expression->kind eq 'in' )
          && blessed($field)
          && $field->kind eq 'field'
          && $tenant{ $field->arguments->[0] };
    }
    return @kept;
}

# A locking read: under REPEATABLE READ a plain read returns the snapshot,
# which after a no-op update or upsert, and for a delete's before image, can
# be older than the row the write locked and changed.
sub _returning_rows {
    my ( $self, $command, $fields, $identity ) = @_;
    my @params;
    my $where = $self->_compile_write_predicate(
        Selecto::QueryEnforcement::combine(
            $identity, _tenant_conjuncts($command)
        ),
        \@params
    );
    my $key = $self->quote_identifier(
        Selecto::Identifier::checked(
            $command->metadata->{__selecto_primary_key}
        )
    );
    my $sql = 'SELECT '
      . join( ', ',
        map { $self->quote_identifier( Selecto::Identifier::checked($_) ) }
          @$fields )
      . ' FROM '
      . $self->quote_identifier(
        Selecto::Identifier::checked( $command->relation ) )
      . " WHERE $where ORDER BY $key FOR UPDATE";
    my ( $sth, $rows );
    my $ok = eval {
        $sth = $self->dbh->prepare( $self->_statement_sql($sql) );
        $self->_execute_statement( $sth, \@params );
        my @types = $self->_column_types($sth);
        $rows = $sth->fetchall_arrayref;
        $self->_decode_rows( $rows, \@types );
        1;
    };
    die $self->normalize_error($@) unless $ok;
    return $rows;
}

my %INTEGER_TYPES = map { $_ => 1 } qw(tinyint smallint mediumint int bigint);
my %TEXT_TYPES =
  map { $_ => 1 } qw(char varchar tinytext text mediumtext longtext);

# True when the insert re-reads its stored row under the enforced predicate
# (_verify_inserted_row): governed commands, which carry the domain's types.
sub _rechecks_stored_row {
    my ($command) = @_;
    return $command->operation eq 'insert'
      && exists $command->metadata->{__selecto_insert_types} ? 1 : 0;
}

# The storage contract for a guarded insert's candidate check, read in the
# write transaction after a read of the table: its shared metadata lock keeps
# the column definitions and triggers (CREATE TRIGGER needs an exclusive
# lock) unchanged until commit. Strict SQL mode is required, so a value the
# column cannot hold fails the INSERT instead of being stored altered.
sub insert_admission_storage {
    return Selecto::DieScope::selecto( \&insert_admission_storage,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $command, $types ) = @_;
    $self->_assert_connection_usable;
    my $fail = sub {
        Selecto::Error->throw( 'query_rule_not_evaluable',
'MySQL-family adapter cannot establish the guarded insert storage contract'
        );
    };
    my $dbh = $self->dbh;
    $fail->()
      unless eval { $dbh->isa('DBI::db') && $dbh->{Driver}{Name} eq 'MariaDB' };
    my $table = Selecto::Identifier::checked( $command->relation );
    my ( $mode, $kind, $triggers, $rows );
    my $ok = eval {
        $dbh->do(
            $self->_statement_sql(
                    'SELECT 1 FROM '
                  . $self->quote_identifier($table)
                  . ' WHERE 1 = 0'
            )
        );
        $self->_require_transactional_table($table);
        ($mode) = $dbh->selectrow_array(
            $self->_statement_sql('SELECT @@SESSION.sql_mode') );
        ($kind) = $dbh->selectrow_array(
            $self->_statement_sql(
                q{SELECT TABLE_TYPE FROM information_schema.TABLES
            WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ?}
            ),
            undef,
            $table
        );
        ($triggers) = $dbh->selectrow_array(
            $self->_statement_sql(
                q{SELECT COUNT(*) FROM information_schema.TRIGGERS
            WHERE EVENT_OBJECT_SCHEMA = DATABASE() AND EVENT_OBJECT_TABLE = ?}
            ),
            undef,
            $table
        );
        $rows = $dbh->selectall_arrayref(
            $self->_statement_sql(
                q{SELECT COLUMN_NAME, DATA_TYPE, COLUMN_TYPE, EXTRA,
            CHARACTER_SET_NAME, COLLATION_NAME, CHARACTER_MAXIMUM_LENGTH FROM information_schema.COLUMNS
            WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ?}
            ),
            { Slice => {} },
            $table
        );
        1;
    };
    die $self->normalize_error($@) unless $ok;
    $fail->()
      unless defined($mode)
      && $mode =~ /\bSTRICT_(?:TRANS|ALL)_TABLES\b/
      && defined($kind)
      && $kind eq 'BASE TABLE'
      && !$triggers;
    my %columns = map { ( $_->{COLUMN_NAME} => $_ ) } @$rows;
    my %storage;
    for my $field ( keys %$types ) {
        my $column = $columns{$field};
        $fail->() unless $column && ( $column->{EXTRA} // '' ) !~ /GENERATED/i;
        my ( $name, $declaration ) = (
            lc( $column->{DATA_TYPE}   // '' ),
            lc( $column->{COLUMN_TYPE} // '' )
        );
        my $type = $types->{$field};
        if ( $type eq 'integer' || $type eq 'bigint' || $type eq 'boolean' ) {
            $fail->()
              unless $INTEGER_TYPES{$name}
              && ( $type eq 'integer'
                || $type eq 'bigint'
                || $declaration =~ /\Atinyint\(1\)/ );
            $storage{$field} = {
                cast => $declaration =~ /\bunsigned\b/
                ? 'UNSIGNED'
                : 'SIGNED'
            };
        }
        elsif ( $type eq 'decimal' ) {
            $fail->()
              unless $name eq 'decimal'
              && $declaration =~ /\Adecimal\((\d+),(\d+)\)\z/;
            $storage{$field} = { cast => "DECIMAL($1, $2)" };
        }
        else {
            $fail->()
              unless $TEXT_TYPES{$name}
              && defined( $column->{CHARACTER_SET_NAME} )
              && defined( $column->{COLLATION_NAME} )
              && $column->{CHARACTER_SET_NAME} =~ /\A\w+\z/
              && $column->{COLLATION_NAME}     =~ /\A\w+\z/;

            # A fixed-width CHAR(n)/NCHAR(n) column reads back with its
            # trailing blanks stripped, which no CAST reproduces ('t1 ' is
            # stored and compared as 't1'). A governed insert re-reads its
            # stored row under the enforced predicate in the same
            # transaction (_verify_inserted_row), which catches that; a
            # command without that re-check (*_unsafe tooling with declared
            # field_types) is refused, as PostgreSQL refuses bpchar. A
            # VARCHAR column's declared length is part of the cast: the
            # column drops excess trailing blanks ('t1 ' in VARCHAR(2) is
            # stored as 't1'), and so does CAST(... AS CHAR(n)).
            # TEXT-family columns (TINYTEXT, TEXT, ...) silently drop excess
            # trailing blanks past their octet capacity, which no cast
            # reproduces either: without the re-check they are refused too.
            $fail->()
              if ( $name eq 'char' || $name =~ /text\z/ )
              && !_rechecks_stored_row($command);
            my $length =
                $name eq 'char' || $name eq 'varchar'
              ? $column->{CHARACTER_MAXIMUM_LENGTH}
              : undef;
            $fail->()
              if ( $name eq 'char' || $name eq 'varchar' )
              && !( defined($length) && "$length" =~ /\A[1-9][0-9]{0,5}\z/ );
            $storage{$field} = {
                cast => 'CHAR'
                  . ( defined($length) ? "($length)" : '' )
                  . " CHARACTER SET $column->{CHARACTER_SET_NAME}",
                collation => $column->{COLLATION_NAME}
            };
        }
    }
    return \%storage;
}

sub _logical_affected_rows {
    my ( $self, $operation, $physical ) = @_;
    return 1 if $operation eq 'upsert' && ( $physical == 1 || $physical == 2 );
    return $physical;
}

# A TINYINT(1) column is how both servers store BOOLEAN; it is named
# 'boolean' so export scalars can emit JSON booleans.
sub _column_types {
    my ( $self, $sth ) = @_;
    my @names     = eval { @{ $sth->{mariadb_type_name} // [] } };
    my @precision = eval { @{ $sth->{PRECISION}         // [] } };
    return map {
             lc( $names[$_] // '' ) eq 'tinyint'
          && defined( $precision[$_] )
          && $precision[$_] == 1
          ? 'boolean'
          : $names[$_]
    } 0 .. $#names;
}

# Canonical export scalars: exact decimals keep the scale the server writes,
# booleans are JSON booleans and JSON columns are decoded; other values are
# canonical as usual.
sub execute_query {
    return Selecto::DieScope::selecto( \&execute_query,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, $statement, %options ) = @_;
    local $self->{_selecto_db_context} =
      exists( $options{db_context} )
      ? Selecto::DBContext->validate( $self, $options{db_context} )
      : $self->{_selecto_db_context};
    $self->_execution_db_context;
    $self->_assert_connection_usable;
    local $self->{_selecto_operation} = 1;
    my $hand = Selecto::SQL::_hand_built($statement);

# The data rules judge this row for the write that follows. Without a lock another
# connection could change it in between.
    $statement = $statement->derive( sql => $statement->sql . ' FOR UPDATE' )
      if $self->{_selecto_candidate_read}
      && !$hand
      && !$self->dbh->{AutoCommit};
    local $self->{_selecto_host_text} = $hand;
    my $state = $hand ? $self->_hand_built_session : $self->_require_session;
    local $self->{_selecto_export_scalars} = $options{export_scalars} ? 1 : 0;

    # driver_values: the values DBD::MariaDB fetched, undecoded, under the same
    # session checks. A hand-built read's are always the driver's.
    local $self->{_selecto_driver_values} =
      $options{driver_values} || $hand ? 1 : 0;
    my $result = $self->_within_public_limit(
        $statement,
        sub {
            $self->_read_transaction( $statement,
                sub { $self->SUPER::execute_query( $statement, %options ) },
                $state );
        }
    );
    return $self->_apply_formatters( $statement, $result );
}

# on its own a read is a READ ONLY transaction that ends in ROLLBACK, so a
# stored function that writes fails with SQLSTATE 25006. autocommit is what opens
# it: START TRANSACTION would release the host's LOCK TABLES and FLUSH TABLES ...
# WITH READ LOCK. The ROLLBACK is spelled out because a bare one obeys
# completion_type, which can chain a transaction or close the connection.
# Inside the host's transaction, or on a handle with autocommit off, the read runs
# as written, and a write it reaches is the host's to commit or undo. A savepoint
# cannot be read only, and rolling back to one takes more than the read's writes
# with it: the transaction's snapshot and shared locks when the read was its first
# InnoDB access, and the metadata locks that keep its tables from DDL until it ends.
# A hand-built statement there has nothing to stop a write, so one whose text says it
# writes refuses; a read runs as written (a function it calls is the host's, as a view's is).
# Whose transaction it is must be known before anything is sent, because everything
# that ends a read ends the transaction: DBI's AutoCommit knows only begin_work, so the
# guard's @@autocommit covers a session's SET autocommit = 0, and the first statement
# here covers a raw START TRANSACTION, which it finds without touching.
sub _read_transaction {
    my ( $self, $statement, $work, $state ) = @_;
    my $dbh = $self->{dbh};
    $self->_admit_hand_built($statement);
    my $hosts =
      sub { $self->_refuse_hand_built_write($statement); return $work->() };
    return $hosts->()
      if !$dbh->{AutoCommit}
      || ( ref($state) eq 'ARRAY' && ( $state->[2] // '1' ) ne '1' );

    # (Nothing makes a read that locks rows read only: its check comes first.)
    my $locks = $self->_hand_built_locks_rows($statement);
    $self->_refuse_hand_built_write($statement) if $locks;
    return $hosts->() unless $self->_claim_read($locks);
    my ( $value, $error );
    my $begun = eval {
        local $dbh->{PrintError} = 0;
        defined( $dbh->do('SET autocommit = 0') )
          or die Selecto::SQL::_dbi_error( $dbh,
            'read transaction control failed' );
        1;
    };

 # (SET TRANSACTION lasts until a transaction ends, which a plain statement that
 # touches no table does not do: the finish runs either way.)
    my $ok = $begun && eval { $value = $work->(); 1 };
    $error = $begun ? $@ : $self->_transaction_control_error($@) unless $ok;
    my $finished = $self->_finish_read($value);
    my $ended    = !ref($finished) && $finished eq '1';
    die( $ended ? $error : $self->_undo_failed($error) ) unless $ok;
    die $finished                                        unless $ended;
    return $value;
}

# Claims the read's transaction, if the session has none open: SET TRANSACTION is
# refused (1568) while one is, and changes nothing either way. Returns whether the
# read is Selecto's to end; any other failure is the read's.
sub _claim_read {
    my ( $self, $locks ) = @_;
    my $dbh   = $self->{dbh};
    my $claim = 'SET TRANSACTION READ ' . ( $locks ? 'WRITE' : 'ONLY' );
    return 1 if eval {
        local $dbh->{PrintError} = 0;
        local $dbh->{RaiseError} = 1;
        $dbh->do($claim);
        1;
    };
    my $failure = $@;
    if ( defined( blessed($failure) ) ) {

      # A signal/callback may run after SET TRANSACTION armed the next read.
      # Its text or a stale errno cannot prove that the host owns a transaction.
      # Discard the uncertain session without rolling back unproven ownership.
        $self->_close_session('read transaction admission was interrupted');
        die $failure;
    }
    return 0
      if ( eval { $dbh->err } // '' ) eq '1568'
      || "$failure" =~ /\bTransaction characteristics can't be changed\b/;
    die $self->normalize_error($failure);
}

# INTO writes a file or a user variable, := a variable, and a conditional comment
# is SQL this text does not show.
sub _hand_built_refusal {
    my ( $self, $sql ) = @_;

    # (A column may be called `into`.)
    my $words = $sql =~ s/`[^`]*`|"[^"]*"/ /gr;
    return 'it may write'
      if $words =~ /\bINTO\b/i
      || index( $words, ':=' ) >= 0
      || $sql =~ m{/\*M?!};
    return undef;
}

# A hand-built read that locks rows answers as the driver would: in the
# host's transaction it runs as written, and alone it cannot be READ ONLY, so it runs in a
# plain transaction of its own that ends in ROLLBACK, where its locks end too.
sub _hand_built_locks_rows {
    my ( $self, $statement ) = @_;
    return 0 unless Selecto::SQL::_hand_built($statement);
    return Selecto::SQL::_hand_built_text( $statement->sql ) =~
      /\bFOR\s+(?:UPDATE|SHARE)\b|\bLOCK\s+IN\s+SHARE\s+MODE\b/i ? 1 : 0;
}

# A read that cannot put the session back (READ ONLY armed, autocommit off) would
# leave the host a connection whose next write is refused or never commits: it is
# closed instead. Returns 1, or the error.
sub _finish_read {
    my ( $self, $value ) = @_;
    my $ok = eval {
             $self->_control('ROLLBACK AND NO CHAIN NO RELEASE')
          && $self->_control('SET autocommit = 1');
    };
    my $cause = $@;
    return 1 if $ok;

    # A materialized stream has not reached its caller yet. Finish its result
    # before disconnecting, and retain the earlier transaction-control failure.
    eval { $value->close }
      if defined( blessed($value) ) && $value->isa('Selecto::Stream');
    my $error = $self->_close_session('the read could not be ended');
    return defined( blessed($cause) ) ? $cause : $error;
}

sub _control {
    my ( $self, $sql ) = @_;
    my $dbh = $self->{dbh};
    my $ok  = eval {
        local $dbh->{PrintError} = 0;
        local $dbh->{RaiseError} = 1;
        defined( $dbh->do($sql) );
    };
    my $cause = $@;
    die $cause if defined( blessed($cause) );
    return $ok ? 1 : 0;
}

sub _forbid_reconnect {
    my ($self) = @_;
    my $dbh = $self->{dbh};
    eval { $dbh->{mariadb_auto_reconnect} = 0 };
    return;
}

sub _close_session {
    my ( $self, $message, %details ) = @_;
    my $dbh       = $self->{dbh};
    my $discarded = $dbh->{private_selecto_quarantined};
    Selecto::Adapter::_quarantine_handle($dbh);
    $self->_forbid_reconnect;
    eval { local $dbh->{PrintError} = 0; $dbh->disconnect }
      if !$discarded && eval { $dbh->{Active} };
    return Selecto::Error->new(
        code    => 'transaction_state_unsafe',
        message => "$message: the connection was closed",
        details =>
          { state => 'unknown', reason => 'session_not_restored', %details }
    );
}

# A deadlock rolled the whole transaction back: its savepoint is gone with it.
sub _savepoint_gone {
    my ( $self, $cause ) = @_;
    return
         blessed($cause)
      && $cause->isa('Selecto::Error')
      && $cause->code eq 'database_deadlock_detected' ? 1 : 0;
}

# begin_work sends SET autocommit = 0, which can fail like anything else, and leaves
# nothing for a rollback to end. Whether it took is not known from here, and a host
# whose autocommit went quietly off loses its next write at close: so it is put back,
# or the connection is closed. The failure stands either way.
#
# It is READ COMMITTED whatever the session's default: under REPEATABLE READ the
# check of a shared key would hold off the keys next to it, so that two inserts
# deadlock. SET TRANSACTION holds for the next transaction only.
sub _begin_transaction {
    my ($self) = @_;
    my $dbh = $self->{dbh};
    return if eval {
        !$dbh->{AutoCommit}
          || defined(
            $dbh->do('SET TRANSACTION ISOLATION LEVEL READ COMMITTED') )
          or die Selecto::SQL::_dbi_error( $dbh,
            'database transaction could not begin' );
        $self->SUPER::_begin_transaction;
        1;
    };
    my $cause   = $@;
    my $failure = $self->normalize_error(
          defined( blessed($cause) ) ? $cause
        : eval { $dbh->err }         ? ( $dbh->errstr // $cause )
        :                              $cause
    );
    $self->_close_session('the write could not begin')
      unless eval {
        !eval { $dbh->{Active} }
          || ( $self->_control('SET autocommit = 1')
            && $self->_leave_transaction );
      };
    die $self->_undo_failed($failure) unless eval { $dbh->{Active} };
    die $failure;
}

# Selecto's own transactions end the same way. The driver's commit and rollback
# send a bare COMMIT or ROLLBACK, which obeys completion_type: 1 chains a new
# transaction, and 2 closes the connection after the write. DBI's state follows by
# hand, as it would after them.
sub _commit_transaction {
    my ($self) = @_;
    my $dbh = $self->{dbh};
    {
        local $dbh->{PrintError} = 0;
        defined( $dbh->do('COMMIT AND NO CHAIN NO RELEASE') )
          or die Selecto::SQL::_dbi_error( $dbh,
            'database transaction could not commit' );
    }
    my $restored = eval { $self->_leave_transaction };
    my $cause    = $@;
    unless ($restored) {
        my $error = $self->_close_session(
            'the write committed, but its session could not be restored',
            committed => JSON::PP::true );
        die defined( blessed($cause) ) ? $cause : $error;
    }
    return;
}

sub _rollback_transaction {
    my ( $self, $cause ) = @_;
    my $dbh = $self->{dbh};

    # A commit that failed may already have ended it: see the parent. So has the
    # connection that was closed because its session could not be put back.
    return if eval { $dbh->{AutoCommit} } && !eval { $dbh->{BegunWork} };
    return
         if blessed($cause)
      && $cause->isa('Selecto::Error')
      && $cause->code eq 'transaction_state_unsafe'
      && !eval { $dbh->{Active} };

  # Autocommit is restored only after a ROLLBACK that worked: restored after one
  # that did not, it would commit what was refused.
    my $ok = eval {
             $self->_control('ROLLBACK AND NO CHAIN NO RELEASE')
          && $self->_leave_transaction;
    };
    my $failure = $@;
    return if $ok;
    my $error = $self->_close_session('the write could not be rolled back');
    die defined( blessed($failure) ) ? $failure : $error;
}

sub _leave_transaction {
    my ($self) = @_;
    my $dbh    = $self->{dbh};
    my $ok     = eval {
        local $dbh->{PrintError} = 0;
        local $dbh->{RaiseError} = 1;
        $dbh->{AutoCommit} = 1;
        $dbh->{BegunWork}  = 0;
        1;
    };
    my $cause = $@;
    die $cause if defined( blessed($cause) );
    return $ok ? 1 : 0;
}

sub _row_revision_value_sql { return 'CAST(' . $_[1] . ' AS CHAR)'; }

sub _decode {
    my ( $self, $value, $type ) = @_;
    return undef unless defined $value;
    return $value if $self->{_selecto_driver_values};
    $type = uc( $type // '' );
    if ( $self->{_selecto_export_scalars} ) {
        return "$value" if $type =~ /\A(?:DECIMAL|NUMERIC)\z/;
        return "$value" ? JSON::PP::true : JSON::PP::false
          if $type eq 'BOOLEAN';
        return JSON::PP->new->allow_nonref(1)->decode("$value")
          if $type eq 'JSON';
    }
    return int($value) if $type eq 'BOOLEAN' && "$value" =~ /\A-?\d+\z/;
    return int($value)
      if $type =~ /\A(?:BIGINT|INT|INTEGER|SMALLINT|TINYINT)\z/
      && "$value" =~ /\A-?\d+\z/;
    if ( $type =~ /\A(?:DECIMAL|DOUBLE|FLOAT|NUMERIC|REAL)\z/ ) {
        my $normalized = "$value";
        $normalized =~ s/(\.\d*?)0+\z/$1/;
        $normalized =~ s/\.\z//;
        return $normalized eq '-0' ? '0' : $normalized;
    }
    if ( $type =~ /\A(?:DATETIME|TIMESTAMP)\z/ ) {
        my $normalized = "$value";
        $normalized =~ tr/ /T/;
        $normalized =~ s/\.0+\z//;
        return $normalized;
    }
    return $value;
}

sub _compile_related_collection_sql {
    my ( $self, $spec ) = @_;
    my $record = $self->_related_collection_record_sql( $spec, 'JSON_OBJECT' );

    # Without a requested limit, the default primary-key order is applied
    # only where the server can order the aggregate.
    unless (
        defined( $spec->{order} )
        && ( defined( $spec->{limit} )
            || $self->supports('ordered_related_collections') )
      )
    {
        return $self->_related_collection_aggregate_sql(
            "JSON_ARRAYAGG($record)", $spec->{from},
            $spec->{where},           'JSON_ARRAY()',
        );
    }
    if ( $self->name eq 'mariadb' ) {

        # MariaDB orders (and bounds) the aggregate itself.
        my $aggregate =
          "JSON_ARRAYAGG($record ORDER BY $spec->{order}"
          . (
            defined( $spec->{limit} ) ? ' LIMIT ' . int( $spec->{limit} ) : '' )
          . ')';
        return $self->_related_collection_aggregate_sql( $aggregate,
            $spec->{from}, $spec->{where}, 'JSON_ARRAY()', );
    }
    Selecto::Error->throw( 'invalid_query',
        'related collection limit must be applied by its source' )
      if defined $spec->{limit};

    # MySQL's JSON_ARRAYAGG has no ORDER BY; as a window aggregate it adds
    # rows in the window order, here a ROW_NUMBER over the requested order.
    my $children = $self->quote_identifier('__selecto_children');
    my $position = $self->quote_identifier('__selecto_position');
    my $value    = $self->quote_identifier('__selecto_record');
    return
"COALESCE((SELECT JSON_ARRAYAGG($children.$value) OVER (ORDER BY $children.$position "
      . 'ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) FROM '
      . "(SELECT $record AS $value, ROW_NUMBER() OVER (ORDER BY $spec->{order}) AS $position FROM "
      . $spec->{from}
      . ' WHERE '
      . $spec->{where}
      . ") AS $children LIMIT 1), JSON_ARRAY())";
}

# MariaDB keeps a JSON column as text, which would nest as a string.
sub _related_collection_value_sql {
    my ( $self, $field ) = @_;
    my $sql = $self->SUPER::_related_collection_value_sql($field);
    return "JSON_EXTRACT($sql, '\$')"
      if $self->name eq 'mariadb'
      && !$field->{stringify}
      && !$field->{nested}
      && Selecto::SQL::_structured_type( $field->{type} );
    return $sql;
}

# MariaDB cannot correlate a derived table with the parent row; its
# aggregate applies the limit instead.
sub _bounded_related_collection_source {
    my ( $self, $from, $where, $order, $limit, $quoted_alias ) = @_;
    return ( $from, $where, $limit ) if $self->name eq 'mariadb';
    return $self->SUPER::_bounded_related_collection_source( $from, $where,
        $order, $limit, $quoted_alias );
}

# PostgreSQL orders NULL last ascending and first descending.
sub _related_collection_order_term {
    my ( $self, $alias, $field, $direction ) = @_;
    my $sql = $self->_qualified( $alias, $field );
    return "($sql IS NULL) " . uc($direction) . ", $sql " . uc($direction);
}

# Rewrites the shared cursor predicate's (IS [NOT] DISTINCT FROM ?) into the
# null-safe <=>. Only a quoted identifier (optionally qualified) is the left
# operand, so the rewrite never swallows an opening parenthesis, and the
# negation is parenthesized so it covers just the comparison.
my $QUOTED_IDENTIFIER = qr/`(?:``|[^`])*`(?:\.`(?:``|[^`])*`)*/;

sub _null_safe_cursor_sql {
    my ($sql) = @_;
    $sql =~ s/($QUOTED_IDENTIFIER) IS NOT DISTINCT FROM (\?)/($1 <=> $2)/g;
    $sql =~ s/($QUOTED_IDENTIFIER) IS DISTINCT FROM (\?)/(NOT ($1 <=> $2))/g;
    return $sql;
}

sub _related_collection_cursor_predicate {
    my ( $self, @arguments ) = @_;
    return _null_safe_cursor_sql(
        $self->SUPER::_related_collection_cursor_predicate(@arguments) );
}

sub _related_collection_text_sql {
    my ( $self, $sql ) = @_;
    return "CAST($sql AS CHAR)";
}

# The session contract every read, stream and write checks first, in one
# round trip and never cached (a host can SET the session at any time):
# - the session time zone is UTC ('UTC', '+00:00', 'Etc/UTC', or SYSTEM
#   while the server's system zone is 'UTC' or '+00:00'; never 'GMT', which
#   is also Europe/London's winter abbreviation): TIMESTAMP values and
#   CURRENT_TIMESTAMP are read and written in it;
# - client, connection and result character sets are utf8mb4 (a narrower
#   one turns four-byte characters into '?');
# - sql_mode is strict (STRICT_TRANS_TABLES or STRICT_ALL_TABLES), so a
#   value a column cannot hold fails instead of being stored altered;
# - the driver returns utf8mb4 text and DATETIME values unchanged (a handle
#   of another driver, or without utf8mb4 decoding, is refused).
# A connection that breaks it is refused with invalid_connection before
# anything else runs. A write on a handle whose driver AutoCommit is on also
# refuses a server transaction the driver did not open: a raw BEGIN or
# START TRANSACTION, a session autocommit=0 (an implicit transaction is open
# from it, even before its first statement), or a pooled handle returned
# with one left open. The adapter's own BEGIN would implicitly commit that
# work (or its COMMIT would commit it), so a later host ROLLBACK would undo
# nothing. Hosts open transactions with begin_work (the adapter then runs
# the write in a savepoint). An open transaction is detected on both
# servers by SET TRANSACTION, which the server refuses (1568) while one is
# in progress; it names the session's own access mode. Outside a
# transaction it also discards a one-shot SET TRANSACTION (isolation level
# or access mode for the next transaction) that the host left pending, and
# so does the adapter's own transaction, which a pending one-shot setting
# would otherwise apply to: hosts that need particular characteristics set
# them inside their own begin_work transaction (or with SET SESSION
# TRANSACTION), never as a one-shot setting before a Selecto write.
my %UTC_ZONES = map { ( $_ => 1 ) } ( 'UTC', '+00:00', 'Etc/UTC' );

sub _require_session {
    my ( $self, %options ) = @_;
    $self->_assert_connection_usable;
    return $self->{_selecto_session_verified}
      if $self->{_selecto_session_verified};
    my $dbh        = $self->{dbh};
    my $mariadb    = $self->name eq 'mariadb';
    my $open_check = $options{write} && eval { $dbh->{AutoCommit} };
    my $refuse     = sub {
        my ( $reason, $message ) = @_;
        Selecto::Error->throw( 'invalid_connection', $message,
            { reason => $reason } );
    };
    my $family = sub {
        $refuse->(
            'server_family',
            $mariadb
            ? 'the MariaDB adapter requires a MariaDB server'
            : 'the MySQL adapter requires a MySQL server'
        );
    };
    my @row;
    my $ok = eval {
        local $dbh->{PrintError} = 0;
        @row = $dbh->selectrow_array(
            $self->_statement_sql(
                'SELECT VERSION(), @@SESSION.time_zone, @@system_time_zone, '
                  . '@@SESSION.character_set_client, @@SESSION.character_set_connection, @@SESSION.character_set_results, '
                  . q{@@SESSION.sql_mode, CONVERT(X'F09F9880' USING utf8mb4), CAST('2024-03-10 02:30:00.5' AS DATETIME(6))}
                  . ', @@SESSION.autocommit, @@SESSION.transaction_read_only, @@SESSION.sql_select_limit'
                  . ( $mariadb ? ', @@SESSION.system_versioning_asof' : '' )
                  . ' LIMIT 1'
            )
        );
        1;
    };
    unless ($ok) {
        my $error = $@;

        # MySQL rejects MariaDB's SET STATEMENT prefix (and @@in_transaction)
        # as a syntax error: the MariaDB adapter is then on another server.
        if ( $mariadb && ( eval { $dbh->err } // 0 ) =~ /\A(?:1064|1193)\z/ ) {
            my ($version) = eval {
                local $dbh->{PrintError} = 0;
                $dbh->selectrow_array('SELECT VERSION()');
            };
            $family->() if defined($version) && "$version" !~ /mariadb/i;
        }
        die $self->normalize_error($error);
    }
    my (
        $version,   $zone,         $system, $client,   $connection,
        $results,   $mode,         $text,   $datetime, $autocommit,
        $read_only, $select_limit, $asof
    ) = @row;

    # A MySQL adapter on a MariaDB server (or the reverse) would compile the
    # other server's dialect: MariaDB statements without the subquery-cache
    # prefix, MySQL statements with MariaDB-only syntax.
    $family->()
      unless defined($version)
      && ( ( "$version" =~ /mariadb/i ? 1 : 0 ) == ( $mariadb ? 1 : 0 ) );

# A session reading the past sees yesterday's tenant on a versioned table: a row that
# has since moved to another tenant answers as this one's.
    $refuse->(
        'session_system_versioning_asof',
        'MariaDB sessions must not set system_versioning_asof'
    ) if defined($asof) && uc("$asof") ne 'DEFAULT';

# MySQL has no statement pin to hold it off, and a limited session answers a read
# short with no error. (On MariaDB the pin is in force and this reads the pin.)
    $refuse->(
        'session_sql_select_limit',
        'MySQL sessions must not set sql_select_limit'
      )
      if !$mariadb
      && defined($select_limit)
      && "$select_limit" ne '18446744073709551615';
    $refuse->(
        'session_time_zone', 'MySQL-family sessions must use the UTC time zone'
      )
      unless defined($zone)
      && (
        $UTC_ZONES{$zone}
        || (   $zone eq 'SYSTEM'
            && defined($system)
            && ( $system eq 'UTC' || $system eq '+00:00' ) )
      );
    $refuse->(
        'session_character_set',
'MySQL-family sessions must use utf8mb4 client, connection and result character sets'
      )
      if grep { !defined($_) || lc($_) ne 'utf8mb4' } $client, $connection,
      $results;
    $refuse->(
        'session_sql_mode',
'MySQL-family sessions must use a strict sql_mode (STRICT_TRANS_TABLES or STRICT_ALL_TABLES)'
      )
      unless defined($mode)
      && grep { $_ eq 'STRICT_TRANS_TABLES' || $_ eq 'STRICT_ALL_TABLES' }
      split /,/, uc($mode);
    $refuse->(
        'client_decoding',
'MySQL-family connections must return utf8mb4 text and DATETIME values unchanged'
      )
      unless defined($text)
      && $text eq "\x{1F600}"
      && defined($datetime)
      && "$datetime" eq '2024-03-10 02:30:00.500000';
    if ($open_check) {
        my $outside = sub {
            Selecto::Error->throw(
                'invalid_adapter',
'the connection is inside a transaction its driver did not open; open host transactions with begin_work',
                { reason => 'transaction_outside_driver' }
            );
        };
        $outside->() unless defined($autocommit) && "$autocommit" eq '1';
        my $probe =
          'SET TRANSACTION '
          . ( defined($read_only)
              && "$read_only" eq '1' ? 'READ ONLY' : 'READ WRITE' );

        # A handle without RaiseError reports the failure by returning undef.
        my $ok = eval {
            local $dbh->{PrintError} = 0;
            defined( $dbh->do($probe) )
              or die Selecto::SQL::_dbi_error( $dbh,
                'session transaction probe failed' );
            1;
        };
        unless ($ok) {
            my $error = $@;
            my $errno = eval { $dbh->err };
            $outside->() if defined($errno) && "$errno" eq '1568';
            die $self->normalize_error($error);
        }
    }
    return [ $zone, $mode, $autocommit ];
}

my $CUT_RECURSION = 1931;

sub _execute_statement {
    my ( $self, $sth, $params ) = @_;
    my $result = $self->SUPER::_execute_statement( $sth, $params );
    my $cut    = defined($result) ? $self->_result_cut($sth) : undef;

# (Only what the server said it cut is called cut. More warnings than the session
# could read is a result nobody verified, and is refused as that.)
    Selecto::Error->throw(
        'query_error',
        'the result could not be verified: the statement raised more warnings '
          . 'than this session can read (on MySQL, raising the limit needs SESSION_VARIABLES_ADMIN)',
        {
            cause    => 'database_error',
            category => 'result_unverified',
            reason   => 'warnings_unread'
        }
    ) if $cut && !$cut->[1];
    Selecto::Error->throw(
        'query_error',
        'the server cut the result short',
        {
            cause    => 'database_error',
            category => 'result_incomplete',
            reason   => $cut->[1] == $CUT_RECURSION
            ? 'recursion_limit'
            : 'length_limit'
        }
    ) if $cut;
    return $result;
}

# A result the server cut can arrive as a warning and a clean answer: past the
# recursion limit (1931), a row cut from an aggregate (1260), or a value past
# max_allowed_packet (1301), which turns one child of a collection into null. A
# generated statement must not answer with that. A hand-built one goes as written,
# under the host's settings, and its result is the host's. The warning count comes
# with the result, so a statement with no warnings costs nothing here. Where the cap
# was lifted, a count the rows do not reach means one could be hiding: refused. Where
# it was not, harmless warnings past the cap prove nothing, so they do not refuse. On
# MySQL a role without SESSION_VARIABLES_ADMIN cannot lift it (1227, one more warning)
# and the server keeps 1024: past that the result cannot be verified, and is refused.
sub _result_cut {
    my ( $self, $sth ) = @_;
    my $count = eval { $sth->{mariadb_warning_count} } // 0;
    return undef if $self->{_selecto_host_text} || !$count;
    my $dbh      = $self->{dbh};
    my $warnings = eval {
        local $dbh->{PrintError} = 0;
        local $dbh->{RaiseError} = 1;
        $dbh->selectall_arrayref('SHOW WARNINGS');
    };
    die $self->normalize_error($@) unless $warnings;
    my ($cut) =
      grep { $_->[1] == $CUT_RECURSION || $_->[1] == 1260 || $_->[1] == 1301 }
      @$warnings;
    return $cut if $cut;
    my $lifted = $self->name eq 'mariadb'
      || ( eval { $sth->{Statement} } // '' ) =~ /\Q$MYSQL_LIFT\E/;
    return $lifted
      && ( $count >= $WARNING_CAP || $count > @$warnings ) ? [ '', 0 ] : undef;
}

# Runs $work with the session verified once for the whole call, so reads and
# writes nested inside it are not checked again.
sub _with_verified_session {
    my ( $self, $write, $work ) = @_;
    local $self->{_selecto_operation} = 1;
    return $work->() if $self->{_selecto_session_verified};
    my $state = $self->_require_session( write => $write );
    local $self->{_selecto_session_verified} = $state;
    return $work->();
}

sub execute_write_unsafe {
    return Selecto::DieScope::selecto( \&execute_write_unsafe,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, @arguments ) = @_;
    return $self->_with_verified_session( 1,
        sub { $self->SUPER::execute_write_unsafe(@arguments) } );
}

sub execute_batch_unsafe {
    return Selecto::DieScope::selecto( \&execute_batch_unsafe,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, @arguments ) = @_;
    return $self->_with_verified_session( 1,
        sub { $self->SUPER::execute_batch_unsafe(@arguments) } );
}

sub execute_graph_unsafe {
    return Selecto::DieScope::selecto( \&execute_graph_unsafe,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, @arguments ) = @_;
    return $self->_with_verified_session( 1,
        sub { $self->SUPER::execute_graph_unsafe(@arguments) } );
}

sub execute_transaction {
    return Selecto::DieScope::selecto( \&execute_transaction,
        [ ref( $_[0] ) && exists( $_[0]{dbh} ) ? $_[0]{dbh} : () ], @_ )
      if $SIG{__DIE__};
    my ( $self, @arguments ) = @_;
    return $self->_with_verified_session( 1,
        sub { $self->SUPER::execute_transaction(@arguments) } );
}

# Loaded here and not by the operation that needs them first: see Selecto::Engine.
require Selecto::DateFormat;
require Selecto::MySQLFamily::DateFormat;

1;

__END__

=head1 NAME

Selecto::MySQLFamily - shared DBD::MariaDB mechanics for the MySQL and MariaDB adapters

=head1 DESCRIPTION

Common base class of L<Selecto::MySQL> and L<Selecto::MariaDB>: placeholders,
backtick quoting and value decoding. The two public adapters stay separate
classes with separate identities.

Unscoped upserts follow PostgreSQL C<ON CONFLICT> semantics and never use
C<ON DUPLICATE KEY UPDATE>, which resolves on whichever unique key collides
first: the declared target must be exactly a real unique index, the row is
inserted inside a savepoint, and a duplicate on that index is answered by
locking and updating the target row. A collision on any other unique key is a
C<database_unique_violation>. An upsert carrying a write scope is refused with
C<unsupported_scope_predicate> (HTTP 501). A deadlock or lock-wait timeout
(possible when three or more sessions race on one new key) is the retryable
C<database_deadlock_detected> or C<database_lock_timeout>; the host reruns its
transaction.

Writes need InnoDB tables and a connection with C<mariadb_client_found_rows>
on (the DBD::MariaDB default, which this module cannot read back from a
handle): a DSN that sets it to 0 is refused for updates and upserts, but one
passed as a connect attribute is a host requirement.

Scope comparisons (the engine tenant, writes.scope, host and trusted scope,
the required predicate, query enforcement, and association and bridge
C<where> pins) are exact where the server's own comparison is not:

=over 4

=item *

On a text column, C<=>, C<< <> >>, C<IN>, ranges, C<BETWEEN> and prefix,
substring and suffix matches compare the utf8mb4 bytes, so C<t1> never
matches C<T1>, C<tE<0x131>> or (except as a prefix) C<'t1 '>. The
case-insensitive matches are refused there (C<query_rule_not_evaluable>,
reason C<inexact_text>).

=item *

On a C<TIMESTAMP> column, comparisons use C<UNIX_TIMESTAMP(col)> against the
literal's UTC epoch, so they do not depend on the session's C<time_zone>. The literal must be C<YYYY-MM-DD>, optionally
with C< HH:MM[:SS[.ffffff]]> (or C<T>) and C<Z> or C<+HH:MM>; any other
spelling, a number or a NULL comparison is refused (reason
C<timestamp_literal>), and a prefix, substring or suffix match is refused
(reason C<timestamp_operator>), as is any other use of the column there (a
cast, a CASE result, a computed value built on it); a NULL test works. A
zero date (C<0000-00-00 00:00:00>) compares exactly as the server compares
it (MySQL and MariaDB differ), in its own arm of the comparison. C<DATETIME> columns compare as the
server does.

=back

The caller's own filters and write predicates keep the server's comparison:
its collation, its literal forms and its zero-date handling.

A one-shot C<SET TRANSACTION> (without C<SESSION>) that a host leaves
pending before a write on an idle handle is consumed by the write: by the
open-transaction probe, and otherwise by the adapter's own transaction, to
which it would apply. Set transaction characteristics inside the host's own
C<begin_work> transaction, or with C<SET SESSION TRANSACTION>.

A write's own transaction is C<READ COMMITTED> whatever the session's default. The
host's own C<begin_work> transaction keeps its level. If it writes several rows whose
keys two tables share, such as a user and its profile, open it at C<READ COMMITTED>:
under C<REPEATABLE READ> two of them can deadlock.

A hand-built statement is the host's own code: never build one from end-user input. It
runs in the host's session as the driver would, and answers with the driver's values.
A hand-built read that locks rows answers too: in the host's transaction the lock holds,
and alone it runs in a plain transaction ended by C<ROLLBACK>, where the lock ends.
Selecto needs handles with C<< RaiseError => 1 >>. Open a host's transaction with
C<begin_work>: a text C<BEGIN> on a pooled connection is host misuse. A session with
C<system_versioning_asof> set refuses generated reads and writes on MariaDB.

A connection Selecto cannot put back is closed, never left wrong: a C<ROLLBACK> or
autocommit restore that fails, or a failed C<RELEASE SAVEPOINT> that cannot be
rolled back to. What failed first is still what is raised; details
C<connection_closed> and C<transaction_state> say so. Bound reads with
C<max_execution_time>, not C<alarm>: a C<die> inside the driver can leave a reply
unread on the connection, and Selecto does not detect that.

A read for a public caller, of an engine that
L<Selecto::Engine/assert_tenant_boundary> returned, ends after five seconds with
C<query_timeout>, or earlier where the session's own limit is stricter:

  my $adapter = Selecto->adapter(mysql => (dbh => $dbh, public_read_timeout_ms => 20_000));

C<0> is no limit. The host's own reads have none.

=head1 WHAT THE HOST MUST PROVIDE

Every read and write checks the session once before it sends anything, and refuses
(C<invalid_connection>) a session that is not: the server family the adapter names,
time zone UTC, utf8mb4 client, connection and result character sets, a strict
C<sql_mode>, and (on MySQL) no C<sql_select_limit>, (on MariaDB) no
C<system_versioning_asof>. Writes need InnoDB tables.

What the session does during a statement is the host's: a trigger or a view's function
that changes C<time_zone> or C<sql_mode> is not detected, and a session C<TEMPORARY>
table of a domain relation's name is read and written in its place while the catalog
describes the base table. Do not give untrusted roles C<CREATE> or C<TRIGGER> on the
application's database.

This module is an internal part of the L<Selecto> distribution. Its interface
may change without notice; applications should use the public entry points
listed in L<Selecto>.

=head1 SEE ALSO

L<Selecto>, L<Selecto::MySQL>, L<Selecto::MariaDB>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
