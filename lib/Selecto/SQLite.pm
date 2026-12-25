package Selecto::SQLite;

use Selecto::DieScope ();
use Mojo::Base 'Selecto::SQL';
use Selecto::Error                ();
use Selecto::Statement            ();
use Scalar::Util                  qw(blessed refaddr);
use POSIX                         qw(isfinite);
use DBI                           qw(SQL_INTEGER SQL_DOUBLE SQL_VARCHAR);
use Selecto::SQLite::Ownership    ();
use Cpanel::JSON::XS              ();
use Selecto::CanonicalJSON        ();
use Selecto::ExactMath            ();
use JSON::PP                      ();
use Selecto::SQL::RollupEmulation ();
use Hash::Util::FieldHash         ();
Hash::Util::FieldHash::fieldhash( my %STREAM_QUERY_ONLY );

sub normalize_error {
    return Selecto::DieScope::selecto(\&normalize_error, [ref($_[0]) && exists($_[0]{dbh}) ? $_[0]{dbh} : ()], @_)
      if $SIG{__DIE__};
    my ( $self, $error ) = @_;

    # Blessed host exceptions (including signal/timeout objects) are control
    # flow. DBI driver failures are strings and retain the normal refusal map.
    return $error if defined( blessed($error) );
    my $text = "$error";
    # SQLite's message is matched only at its start (after DBI's own
    # prefix), so no value in the statement can choose the kind.
    my $prefix = qr/\A(?:DBD::SQLite::\w+ \w+ failed: )?/;
    if ( $text =~
/${prefix}UNIQUE constraint failed: ([A-Za-z_][A-Za-z0-9_]*\.[A-Za-z_][A-Za-z0-9_]*(?:, [A-Za-z_][A-Za-z0-9_]*\.[A-Za-z_][A-Za-z0-9_]*)*)/
      )
    {
        my @fields = map { s/.*\.//r } split /, /, $1;
        return $self->_unique_violation( \@fields );
    }

    # DBD::SQLite reports every constraint kind as one code (19,
    # SQLITE_CONSTRAINT) unless extended result codes are on, which a host's
    # handle need not have. SQLite's own fixed prefix names the kind; the
    # rest of its text (the expression or column) never reaches the caller.
    if ( $text =~
/${prefix}NOT NULL constraint failed: ([A-Za-z_][A-Za-z0-9_]*)\.([A-Za-z_][A-Za-z0-9_]*)/
      )
    {
        return Selecto::Error->new(
            code    => 'database_not_null_violation',
            message => "Required field $2 was not provided.",
            details =>
              { constraint => 'not_null', field => $2, relation => $1 },
        );
    }
    return Selecto::Error->new(
        code    => 'database_foreign_key_violation',
        message => 'A referenced record does not exist or is not available.',
        details => { constraint => 'foreign_key' },
    ) if $text =~ /${prefix}FOREIGN KEY constraint failed\b/;
    return Selecto::Error->new(
        code    => 'database_check_violation',
        message => 'A database validation constraint was not satisfied.',
        details => { constraint => 'check' },
    ) if $text =~ /${prefix}CHECK constraint failed\b/;
    return $self->SUPER::normalize_error($error);
}

sub _begin_transaction {
    my ($self) = @_;
    return $self->SUPER::_begin_transaction
      unless $self->{_selecto_row_revision_transaction};
    local $self->dbh->{sqlite_use_immediate_transaction} = 1;
    return $self->SUPER::_begin_transaction;
}

# A COMMIT that SQLite refuses (a deferred foreign key, a busy database) leaves its
# transaction open. If none is open, an I/O failure ended it, before or after the
# write was saved.
sub _commit_refused {
    my ( $self, $error ) = @_;
    return $self->SUPER::_commit_refused($error)
      || _native_transaction_open( $self->dbh );
}

# DBD::SQLite can restore DBI AutoCommit after a failed deferred-constraint
# COMMIT while SQLite still has the transaction open. End only that proven
# native transaction; the generic DBI rollback would treat AutoCommit as idle.
sub _rollback_transaction {
    my ($self) = @_;
    my $dbh = $self->dbh;
    return $self->SUPER::_rollback_transaction
        unless eval { $dbh->isa('DBI::db') && $dbh->{Driver}{Name} eq 'SQLite'
            && $dbh->{AutoCommit} && _native_transaction_open($dbh) };
    return if eval {
        local $dbh->{PrintError} = 0;
        local $dbh->{RaiseError} = 1;
        defined($dbh->do('ROLLBACK'))
            or die Selecto::SQL::_dbi_error($dbh, 'database rollback failed');
        1;
    };
    Selecto::Adapter::_quarantine_handle($dbh);
    eval { local $dbh->{PrintError} = 0; $dbh->disconnect };
    Selecto::Error->throw('transaction_state_unsafe',
        'the write could not be rolled back: the connection was closed',
        {state => 'unknown', reason => 'session_not_restored'});
}

sub _row_revision_value_sql {
    my ( $self, $sql ) = @_;

    # SQLite's ordinary REAL -> TEXT cast rounds to 15 digits. The alternate
    # printf form retains enough digits to distinguish stored doubles.
    return
"CASE WHEN typeof($sql) = 'real' THEN printf('%!.26g', $sql) ELSE CAST($sql AS TEXT) END";
}

sub _reserve_row_revision {
    my ( $self, $command ) = @_;

    # A host may have opened a deferred transaction. Acquire its write
    # reservation before the revision read, without touching any row.
    my $table   = $self->_sql_name( $command->relation );
    my $primary = $command->metadata->{__selecto_primary_key};
    my $column  = $self->_sql_name(
        ref($primary) eq 'ARRAY' ? $primary->[0] : $primary );
    my $ok = eval {
        defined( $self->dbh->do("UPDATE $table SET $column = $column WHERE 0") )
          or die Selecto::SQL::_dbi_error( $self->dbh,
            'revision reservation failed' );
        1;
    };
    die $self->normalize_error($@) unless $ok;
}

sub ownership_storage {
    return Selecto::DieScope::selecto(\&ownership_storage, [ref($_[0]) && exists($_[0]{dbh}) ? $_[0]{dbh} : ()], @_)
      if $SIG{__DIE__};
    my ( $self, @edge ) = @_;
    $self->_assert_connection_usable;
    return Selecto::SQLite::Ownership->verify( $self, @edge );
}

sub rule_candidate_storage {
    return Selecto::DieScope::selecto(\&rule_candidate_storage, [ref($_[0]) && exists($_[0]{dbh}) ? $_[0]{dbh} : ()], @_)
      if $SIG{__DIE__};
    my ( $self, $command ) = @_;
    $self->_assert_connection_usable;
    return Selecto::SQLite::Ownership->rules_storage( $self, $command );
}

sub preview_write {
    return Selecto::DieScope::selecto(\&preview_write, [ref($_[0]) && exists($_[0]{dbh}) ? $_[0]{dbh} : ()], @_)
      if $SIG{__DIE__};
    my ( $self, $command ) = @_;

  # A compiler-only host has no native connection whose storage can be admitted.
    return $self->SUPER::preview_write($command)
      unless eval {
        $self->dbh->isa('DBI::db') && $self->dbh->{Driver}{Name} eq 'SQLite';
      };
    return $self->_transaction(
        sub {
            $self->_admit_plan_storage( [$command] );
            return $self->SUPER::preview_write($command);
        }
    );
}

sub _admit_plan_storage {
    my ( $self, $commands, $cleanup ) = @_;
    return Selecto::SQLite::Ownership->plan_storage( $self,
        [ @$commands, @{ $cleanup // [] } ] );
}

sub rule_project_subject {
    return Selecto::DieScope::selecto(\&rule_project_subject, [ref($_[0]) && exists($_[0]{dbh}) ? $_[0]{dbh} : ()], @_)
      if $SIG{__DIE__};
    my ( $self, $command, $values ) = @_;
    $self->_assert_connection_usable;
    return $values unless $command->operation eq 'insert';
    my $table = Selecto::SQLite::Ownership->table( $self, $command->relation );
    my $alias = Selecto::SQLite::Ownership->rowid_alias( $self, $table );
    my %projected = %$values;
    delete $projected{$alias}
      if defined($alias)
      && exists( $projected{$alias} )
      && !defined( $projected{$alias} );
    return \%projected;
}

sub _admit_graph_storage {
    my ( $self, $graph ) = @_;
    my %nodes = map { ( $_->{id} => $_ ) } @{ $graph->nodes };
    for my $node ( @{ $graph->nodes } ) {
        for my $binding ( @{ $node->{bindings} } ) {
            $self->_stable_graph_owner( $nodes{ $binding->{from} }{command},
                $binding->{key} );
            $self->ownership_storage(
                $nodes{ $binding->{from} }{command}->relation,
                $binding->{key}, $node->{command}->relation,
                $binding->{field}
            );
        }
    }
    for my $set ( @{ $graph->{_governed_owned_sets} // [] } ) {
        $self->_stable_graph_owner( $nodes{ $set->{parent} }{command},
            $set->{parent_key} );
        $self->ownership_storage(
            $nodes{ $set->{parent} }{command}->relation, $set->{parent_key},
            $set->{cleanup}->relation,                   $set->{child_key}
        );
    }
}

sub _stable_graph_owner {
    my ( $self, $command, $key ) = @_;
    return unless exists $command->assignments->{$key};
    my $changes = $command->operation eq 'update';
    if ( $command->operation eq 'upsert' ) {
        my $metadata = $command->metadata;
        my $updates  = $metadata->{upsert_update_fields};
        $changes =
          ref($updates) eq 'ARRAY'
          ? scalar( grep { lc($_) eq lc($key) } @$updates )
          : !( grep { lc($_) eq lc($key) }
            @{ $metadata->{conflict_target} // [] } );
    }
    Selecto::Error->throw( 'ownership_storage_not_evaluable',
        'SQLite graph ownership keys cannot be reassigned' )
      if $changes;
}

sub name    { return 'sqlite'; }
sub dialect { return __PACKAGE__; }

# The guard suppresses an oversized value on the server before DBI receives
# it, and adds a sentinel that the bounded consumer must reject. No truncation
# is presented as a successful value. Placeholders and their order are unchanged.
sub bounded_result_statement {
    return Selecto::DieScope::selecto(\&bounded_result_statement, [ref($_[0]) && exists($_[0]{dbh}) ? $_[0]{dbh} : ()], @_)
      if $SIG{__DIE__};
    my ( $self, $statement, %args ) = @_;
    Selecto::Error->throw( 'unsupported_feature',
        'bounded SQLite results require SQLite 3.35.0' )
      unless $self->_sqlite_version_at_least( 3, 35, 0 );
    my ( $cap, $rows ) = @args{qw(max_cell_bytes max_rows)};
    Selecto::Error->throw( 'invalid_query', 'invalid bounded result limits' )
      if grep { !defined($_) || ref($_) || "$_" !~ /\A[1-9][0-9]{0,9}\z/ }
      ( $cap, $rows );
    my ( @values, @overflow, %seen );
    for my $name ( @{ $statement->columns } ) {
        Selecto::Error->throw( 'unsupported_feature',
            'bounded results require unique named columns' )
          unless defined($name)
          && !ref($name)
          && length($name)
          && !$seen{$name}++;
        my $column = 'selecto_bounded.' . $self->_sql_name($name);
        my $large  = "length(CAST($column AS BLOB)) > " . int($cap);
        push @values, "CASE WHEN $large THEN NULL ELSE $column END AS "
          . $self->_sql_name($name);
        push @overflow, "($large)";
    }
    Selecto::Error->throw( 'invalid_query', 'bounded results need columns' )
      unless @values;
    push @values,
        'CASE WHEN '
      . join( ' OR ', @overflow )
      . ' THEN 1 ELSE 0 END AS selecto_transfer_overflow';

    # Fence the computed projection: volatile expressions must be evaluated
    # once, so the size predicate and emitted cell inspect the same value.
    # Cap materialization at the finite transfer row allowance.
    return Selecto::Statement->new(
        sql => 'WITH selecto_bounded AS MATERIALIZED (SELECT * FROM ('
          . $statement->sql
          . ') AS selecto_source LIMIT '
          . int($rows)
          . ') SELECT '
          . join( ', ', @values )
          . ' FROM selecto_bounded LIMIT '
          . int($rows),
        params  => $statement->params,
        columns => [ @{ $statement->columns }, 'selecto_transfer_overflow' ],
        adapter_name => $self->name
    );
}

# Plain names are written bare; see Selecto::SQL::_name_speller.
*_sql_name = Selecto::SQL::_name_speller( \&Selecto::SQL::quote_identifier, 1 );

sub placeholder {
    my ( $self, $index ) = @_;
    Selecto::Error->throw( 'invalid_query',
        'placeholder index must be positive' )
      unless defined($index) && "$index" =~ /\A[1-9]\d*\z/;
    return '?';
}

sub normalize_type {
    my ( $self, $name ) = @_;
    my $declared = lc( $name // '' );
    return 'boolean'        if $declared eq 'boolean';
    return 'integer'        if $declared =~ /int/;
    return 'decimal'        if $declared =~ /decimal|numeric|real|double|float/;
    return 'naive_datetime' if $declared =~ /datetime|timestamp/;
    return 'date'           if $declared eq 'date';
    return 'time'           if $declared eq 'time';
    return 'json'           if $declared =~ /\Ajsonb?\z/;
    return 'blob'           if $declared =~ /blob/ || !length($declared);
    return 'string'         if $declared =~ /char|clob|text/;
    return 'unknown';
}

sub insert_admission_storage {
    return Selecto::DieScope::selecto(\&insert_admission_storage, [ref($_[0]) && exists($_[0]{dbh}) ? $_[0]{dbh} : ()], @_)
      if $SIG{__DIE__};
    my ( $self, $command, $types, %opts ) = @_;
    $self->_assert_connection_usable;
    my $dbh  = $self->dbh;
    my $fail = sub {
        Selecto::Error->throw( 'query_rule_not_evaluable',
            'SQLite cannot establish the guarded insert storage contract' );
    };
    $fail->()
      unless eval { $dbh->isa('DBI::db') && $dbh->{Driver}{Name} eq 'SQLite' }
      && $dbh->can('sqlite_table_column_metadata');
    my $table = Selecto::Identifier::checked( $command->relation );

    # The main-schema profile refuses shadowing/attached-only names. Reading
    # sqlite_schema in the transaction also prevents a concurrent schema change.
    my ($shadow) = $dbh->selectrow_array(
        'SELECT 1 FROM temp.sqlite_master WHERE name = ? COLLATE NOCASE',
        undef, $table );
    $fail->() if $shadow;
    my ( $kind, $ddl ) = $dbh->selectrow_array(
'SELECT type, sql FROM main.sqlite_master WHERE name = ? COLLATE NOCASE',
        undef, $table
    );
    $fail->()
      unless defined($kind)
      && $kind eq 'table'
      && defined($ddl)
      && $ddl =~ /\ACREATE\s+TABLE\b/i;
    for my $schema (qw(main temp)) {
        my ($trigger) = $dbh->selectrow_array(
"SELECT 1 FROM $schema.sqlite_master WHERE type = 'trigger' AND tbl_name = ? COLLATE NOCASE LIMIT 1",
            undef, $table
        );
        $fail->() if $trigger;
    }
    my $rows = $dbh->selectall_arrayref(
        'PRAGMA main.table_xinfo(' . $self->quote_identifier($table) . ')',
        { Slice => {} } );
    my %columns  = map { $_->{name} => $_ } @$rows;
    my $physical = Selecto::SQLite::Ownership->table( $self, $table );
    my $alias    = Selecto::SQLite::Ownership->rowid_alias( $self, $physical );
    my %storage;
    for my $field ( keys %$types ) {
        $fail->()
          unless exists( $columns{$field} ) && !$columns{$field}{hidden};
        my $value = $command->assignments->{$field};
        $value = $value->arguments->[0]
          if blessed($value)
          && $value->isa('Selecto::Write::Expression')
          && $value->kind eq 'literal';
        $fail->()
          if !$opts{for_rules}
          && defined($alias)
          && $field eq $alias
          && exists( $command->assignments->{$field} )
          && !defined($value);
        my $metadata =
          $dbh->sqlite_table_column_metadata( 'main', $table, $field );
        $fail->() unless ref($metadata) eq 'HASH';
        my $declared  = uc( $metadata->{data_type}      // '' );
        my $collation = uc( $metadata->{collation_name} // '' );
        my $type      = $types->{$field};
        my $cast;

        if ( $type eq 'integer' || $type eq 'boolean' ) {
            $fail->()
              unless $declared =~ /INT/
              || ( $type eq 'boolean' && $declared eq 'BOOLEAN' );
            $cast = 'INTEGER';
        }
        elsif ( $type eq 'date' ) {
            $fail->() unless $declared eq 'DATE' || $declared =~ /CHAR|CLOB|TEXT/;
            $fail->() unless $collation eq 'BINARY';
            $cast = 'TEXT';
        }
        elsif ( $type eq 'decimal' ) {
            $fail->()
              unless $declared =~
              /\A(?:NUMERIC|DECIMAL)(?:\(\s*\d+\s*(?:,\s*\d+\s*)?\))?\z/;
            $cast = 'NUMERIC';
        }
        else {
            $fail->()
              unless $declared !~ /INT/ && $declared =~ /CHAR|CLOB|TEXT/;
            $fail->() unless $collation =~ /\A(?:BINARY|NOCASE|RTRIM)\z/;
            $cast = 'TEXT';
        }
        $storage{$field} = {
            cast => $cast,
            $type eq 'string'
            ? ( collation => $self->_sql_name($collation) )
            : ()
        };
    }
    return \%storage;
}

sub supports {
    return Selecto::DieScope::selecto(\&supports, [ref($_[0]) && exists($_[0]{dbh}) ? $_[0]{dbh} : ()], @_)
      if $SIG{__DIE__};
    my ( $self, $feature ) = @_;
    $self->_assert_connection_usable;
    return $self->_returning_available if "$feature" eq 'returning';
    return $self->_sqlite_version_at_least( 3, 28, 0 )
      if "$feature" eq 'window_functions';
    return $self->_sqlite_version_at_least( 3, 8, 3 )
      if "$feature" eq 'cte' || "$feature" eq 'recursive_cte';
    return $self->_json_available
      if "$feature" =~
/\A(?:json_rowset|json_contains|json_exists|json_text|array_rowset|array_predicates)\z/;
    return $self->_json_available && $self->_sqlite_version_at_least( 3, 35, 0 )
      if "$feature" eq 'ordered_related_collections'
      || "$feature" eq 'bounded_related_collections';
    return $self->_fts5_available if "$feature" eq 'text_search';
    return $self->_sqlite_version_at_least( 3, 26, 0 )
      if "$feature" eq 'schema_introspection';
    return $self->_sqlite_version_at_least( 3, 39, 0 )
      if "$feature" eq 'right_join' || "$feature" eq 'full_join';
    return
         "$feature" eq 'transactions'
      || "$feature" eq 'set_operations'
      || "$feature" eq 'stream'
      || "$feature" eq 'value_expressions'
      || "$feature" eq 'rollup'
      || "$feature" eq 'cube'
      || "$feature" eq 'grouping_sets' ? 1 : 0;
}

sub _emulates_rollup { return 1; }

sub _validate_rollup_projection {
    my ( $self, $expression, $dimensions ) = @_;
    return Selecto::SQL::RollupEmulation::validate_projection( $self,
        $expression, $dimensions );
}

sub _compile_rollup {
    my ( $self, $domain, $query, %options ) = @_;
    return Selecto::SQL::RollupEmulation::compile(
        $self, $domain, $query,
        sub {
            my ( $position, $column, $direction, $nulls ) = @_;
            return "$position $direction"
              . ( defined($nulls) ? ' NULLS ' . uc($nulls) : '' );
        },
        %options
    );
}

sub _compile_selection_expression {
    my ( $self, $domain, $expression, $params, $compiled_selections, $options )
      = @_;
    return Selecto::SQL::RollupEmulation::selection_expression(
        $self, $options,
        sub {
            return $self->_compile_expression( $domain, $expression, $params,
                $compiled_selections );
        }
    );
}

sub _compile_expression {
    my ( $self, $domain, $expression, $params, $compiled_selections ) = @_;

    # Everything below a node of a host limit, a computed field's comparisons
    # and a related collection's filters included, belongs to that limit.
    my $host_nodes = $self->{_selecto_host_nodes};
    local $self->{_selecto_in_host} =
        !blessed($expression)                         ? 0
      : Selecto::SQL::_is_key_comparison($expression) ? 0
      : $self->{_selecto_in_host}
      || ( $host_nodes && $host_nodes->{ refaddr($expression) } ? 1 : 0 );
    my $sql =
      Selecto::SQL::RollupEmulation::branch_expression( $self, $domain,
        $expression, $params, $compiled_selections,
        sub { return $self->SUPER::_compile_expression(@_); },
      );
    return $sql if defined $sql;
    $sql = $self->_identity_predicate_sql( $domain, $expression, $params );
    return $sql if defined $sql;
    Selecto::Error->throw( 'unsupported_feature',
        'SQLite grouping markers require a rollup projection' )
      if blessed($expression)
      && $expression->isa('Selecto::Expression')
      && ( $expression->kind eq 'grouping'
        || $expression->kind eq 'dimension_display' );
    return $self->SUPER::_compile_expression( $domain, $expression, $params,
        $compiled_selections );
}

sub _validate_numeric_parameter {
    my ( $self, $value ) = @_;
    my $type = Selecto::SQL::_numeric_scalar_type($value);
    return unless defined $type;
    if ( $type eq 'INTEGER' ) {
        my $text = "$value";
        my $bound =
          $text =~ s/\A-// ? '9223372036854775808' : '9223372036854775807';
        Selecto::Error->throw( 'invalid_query',
            'SQLite integer literal exceeds signed 64-bit storage' )
          if length($text) > length($bound)
          || ( length($text) == length($bound) && $text gt $bound );
    }
    elsif ( $type eq 'REAL' ) {
        Selecto::Error->throw( 'invalid_query',
            'SQLite numeric literal must be finite' )
          unless isfinite($value);
    }
    return $type;
}

sub admit_parameters {
    return Selecto::DieScope::selecto(\&admit_parameters, [ref($_[0]) && exists($_[0]{dbh}) ? $_[0]{dbh} : ()], @_)
      if $SIG{__DIE__};
    my ( $self, $budget, $parameters, @options ) = @_;
    my $result =
      $self->SUPER::admit_parameters( $budget, $parameters, @options );
    $self->_validate_numeric_parameter($_) for @$parameters;
    return $result;
}

# SQLite stores bound text as TEXT; only integer affinity changes ordering.
sub _values_cast_types {
    return { integer => 'INTEGER', int => 'INTEGER', bigint => 'INTEGER' };
}

sub _sqlite_value_types {
    return {
        integer      => 'INTEGER',
        int          => 'INTEGER',
        bigint       => 'INTEGER',
        string       => 'TEXT',
        text         => 'TEXT',
        decimal      => 'REAL',
        numeric      => 'REAL',
        number       => 'REAL',
        boolean      => 'INTEGER',
        date         => 'TEXT',
        datetime     => 'TEXT',
        utc_datetime => 'TEXT',
        json         => 'TEXT',
        jsonb        => 'TEXT',
        uuid         => 'TEXT'
    };
}

sub _value_type_sql {
    my ( $self, $type ) = @_;
    my $cast = $self->_sqlite_value_types->{ lc "$type" };
    Selecto::Error->throw( 'unsupported_feature',
        "SQLite cannot cast value expressions to $type" )
      unless $cast;
    return $cast;
}

sub write_capabilities {
    return Selecto::DieScope::selecto(\&write_capabilities, [ref($_[0]) && exists($_[0]{dbh}) ? $_[0]{dbh} : ()], @_)
      if $SIG{__DIE__};
    my ($self) = @_;
    $self->_assert_connection_usable;
    my $capabilities = $self->SUPER::write_capabilities;
    $capabilities->{typed_insert_admission} = 1;
    if ( $self->_returning_available ) {
        $capabilities->{returning}      = 1;
        $capabilities->{generated_keys} = 1;
    }
    if (   $self->_returning_available
        && $self->_sqlite_version_at_least( 3, 37, 0 ) )
    {
        $capabilities->{write_graph}    = 1;
        $capabilities->{owned_set_sync} = 1;
    }
    return $capabilities;
}

sub _returning_available {
    my ($self) = @_;
    return $self->_sqlite_version_at_least( 3, 35, 0 );
}

sub _sqlite_version_at_least {
    my ( $self, $required_major, $required_minor, $required_patch ) = @_;
    $self->_assert_connection_usable;
    $required_patch //= 0;
    my $key =
      "_sqlite_version_${required_major}_${required_minor}_${required_patch}";
    return $self->{$key} if exists $self->{$key};
    my $version;
    if (
        !eval {
            ($version) = $self->dbh->selectrow_array('SELECT sqlite_version()');
            1;
        }
      )
    {
        my $error = $@;
        die $error if defined blessed($error);
    }

    # Without an answer the version counts as too old, but only this time.
    return 0 unless defined $version;
    my ( $major, $minor, $patch ) =
      "$version" =~ /\A(\d+)\.(\d+)\.(\d+)\z/
      ? ( 0 + $1, 0 + $2, 0 + $3 )
      : ( 0, 0, 0 );
    return $self->{$key} = (
        $major > $required_major
          || (
            $major == $required_major
            && ( $minor > $required_minor
                || ( $minor == $required_minor && $patch >= $required_patch ) )
          )
    ) ? 1 : 0;
}

sub bounded_stream_supported {
    return Selecto::DieScope::selecto(\&bounded_stream_supported, [ref($_[0]) && exists($_[0]{dbh}) ? $_[0]{dbh} : ()], @_)
      if $SIG{__DIE__};
    my ($self) = @_;
    return $self->SUPER::bounded_stream_supported
      && $self->_sqlite_version_at_least( 3, 35, 0 );
}

sub _server_transaction_open {
    my ($self) = @_;
    return _native_transaction_open( $self->dbh );
}

sub _transaction_open {
    my ($self) = @_;
    $self->_assert_connection_open;
    return $self->SUPER::_transaction_open;
}

# DBD::SQLite ends the process when a closed connection is asked for this.
sub _native_transaction_open {
    my ($dbh) = @_;
    return 0
      unless blessed($dbh)
      && $dbh->{Active}
      && $dbh->can('sqlite_get_autocommit');
    return $dbh->sqlite_get_autocommit ? 0 : 1;
}

sub _assert_connection_open {
    my ($self) = @_;
    $self->_assert_connection_usable;
    my $dbh = $self->dbh;
    Selecto::Error->throw(
        'transaction_state_unsafe',
        'the database connection is closed; replace it',
        { reason => 'connection_closed' }
      )
      if blessed($dbh)
      && $dbh->isa('DBI::db')
      && !$dbh->{Active};
    return;
}

# Preserve caller-owned transactions and query_only exactly. The guard also
# covers SELECT functions that attempt database writes while rows are fetched.
sub _read_only {
    my ( $self, $operation ) = @_;
    $self->_assert_connection_open;
    my $dbh = $self->dbh;
    return $operation->()
      unless eval { $dbh->isa('DBI::db') && $dbh->{Driver}{Name} eq 'SQLite' };
    my ($prior) = $dbh->selectrow_array('PRAGMA query_only');
    Selecto::Error->throw( 'query_error',
        'SQLite read-only state is unavailable' )
      unless defined $prior;
    my ( $ok, $value, $error );
    eval {
        defined( $dbh->do('PRAGMA query_only = ON') )
          or die 'read-only guard failed';
        $value = $operation->();
        $ok    = 1;
        1;
    } or $error = $self->normalize_error($@);
    my $restored = eval {
        defined(
            $dbh->do( 'PRAGMA query_only = ' . ( $prior ? 'ON' : 'OFF' ) ) );
    };
    unless ($restored) {
        my $restore_error = $@;
        Selecto::Adapter::_quarantine_handle($dbh);
        eval { local $dbh->{PrintError} = 0; $dbh->disconnect };
        die $error unless $ok;
        die $restore_error if defined blessed($restore_error);
        Selecto::Error->throw( 'query_error',
            'SQLite read-only state could not be restored' );
    }
    die $error unless $ok;
    return $value;
}

sub _query_transport_sql {
    my ( $self, $statement ) = @_;
    return $statement->sql if $self->{_sqlite_query_unsafe};
    Selecto::Error->throw( 'invalid_query',
        'SQLite query requires a Selecto statement' )
      unless blessed($statement) && $statement->isa('Selecto::Statement');
    my $tokens = $statement->sql;

    # SQLite quotes/comments are removed only for statement-boundary checks;
    # the original SQL is prepared, without rewriting literals or identifiers.
    $tokens =~
s{('(?:''|[^'])*'|"(?:""|[^"])*"|`(?:``|[^`])*`|\[[^\]]*\])|--[^\n]*(?:\n|\z)|/\*.*?\*/}{defined($1) ? ' ' : ''}gse;
    Selecto::Error->throw( 'query_error',
        'SQLite queries require one read-only SELECT statement' )
      unless $tokens =~
      /\A\s*(?:EXPLAIN(?:\s+QUERY\s+PLAN)?\s+)?(?:SELECT|WITH)\b/i
      && $tokens !~ /;\s*\S/;
    return $statement->sql;
}

sub execute_query {
    return Selecto::DieScope::selecto(\&execute_query, [ref($_[0]) && exists($_[0]{dbh}) ? $_[0]{dbh} : ()], @_)
      if $SIG{__DIE__};
    my ( $self, $statement, @options ) = @_;
    my %context_options = @options;
    local $self->{_selecto_db_context} = exists($context_options{db_context})
      ? Selecto::DBContext->validate($self, $context_options{db_context}) : $self->{_selecto_db_context};
    $self->_execution_db_context;
    $self->_admit_hand_built($statement);
    $self->_query_transport_sql($statement);
    return $self->_read_only(
        sub {
            my ( $sth, $rows );
            my $ok = eval {
                $sth = $self->dbh->prepare( $statement->sql );
                die Selecto::SQL::_dbi_error( $self->dbh,
                    'database query preparation failed' )
                  unless $sth;
                defined( $self->_execute_statement( $sth, $statement->params ) )
                  or die Selecto::SQL::_dbi_error( $sth,
                    'database query execution failed' );
                my @types = $self->_column_types($sth);
                $rows = $sth->fetchall_arrayref;
                die Selecto::SQL::_dbi_error( $sth,
                    'database query fetch failed' )
                  unless ref($rows) eq 'ARRAY' && !eval { $sth->err };
                $self->_decode_rows( $rows, \@types );
                1;
            };
            my $error = $ok ? undef : $self->normalize_error($@);
            my $cleanup =
              Selecto::Stream::_finish_statement( $sth, $self->dbh );
            die $error unless $ok;
            die $cleanup if defined $cleanup;
            return { columns => $statement->columns, rows => $rows };
        }
    );
}

# Explicit trusted adapter tooling; governed Engine reads never use this.
sub execute_query_unsafe {
    return Selecto::DieScope::selecto(\&execute_query_unsafe, [ref($_[0]) && exists($_[0]{dbh}) ? $_[0]{dbh} : ()], @_)
      if $SIG{__DIE__};
    my ( $self, @arguments ) = @_;
    local $self->{_sqlite_query_unsafe} = 1;
    return $self->SUPER::execute_query(@arguments);
}

sub _execute_statement {
    my ( $self, $sth, $params ) = @_;
    my $native =
         blessed($sth)
      && $sth->isa('DBI::st')
      && $sth->{Database}{Driver}{Name} eq 'SQLite';
    my $result;
    if ($native) {
        for my $index ( 0 .. $#$params ) {
            my $value = $params->[$index];
            my $type  = $self->_validate_numeric_parameter($value);
            $value = $value ? 1 : 0 if JSON::PP::is_bool($value);
            my $bound = $sth->bind_param(
                $index + 1,
                $value,
                !defined($type)      ? SQL_VARCHAR
                : $type eq 'INTEGER' ? SQL_INTEGER
                :                      SQL_DOUBLE
            );
            die Selecto::SQL::_dbi_error( $sth,
                'database parameter binding failed' )
              unless defined $bound;
        }
        $result = $sth->execute;
    }
    else {
        $result = $self->SUPER::_execute_statement( $sth, $params );
    }
    die Selecto::SQL::_dbi_error( $sth, 'database statement execution failed' )
      unless defined $result;
    return $result;
}

sub stream_query {
    return Selecto::DieScope::selecto(\&stream_query, [ref($_[0]) && exists($_[0]{dbh}) ? $_[0]{dbh} : ()], @_)
      if $SIG{__DIE__};
    my ( $self, $statement, @options ) = @_;
    my %context_options = @options;
    local $self->{_selecto_db_context} = exists($context_options{db_context})
      ? Selecto::DBContext->validate($self, $context_options{db_context}) : $self->{_selecto_db_context};
    $self->_execution_db_context;
    $self->_assert_connection_open;
    $self->_query_transport_sql($statement);
    my $dbh       = $self->dbh;
    my $guard     = $STREAM_QUERY_ONLY{$dbh};
    my $new_guard = !$guard;
    unless ($guard) {
        my ($prior) = $dbh->selectrow_array('PRAGMA query_only');
        Selecto::Error->throw( 'query_error',
            'SQLite read-only state is unavailable' )
          unless defined $prior;
        $guard = $STREAM_QUERY_ONLY{$dbh} = { prior => $prior, count => 0 };
    }
    ++$guard->{count};
    my $stream;
    my $opened = eval {

        # Own the restoration before enabling: a host interruption can land
        # after the PRAGMA took effect but before DBI returns.
        if ( $new_guard && !$guard->{prior} ) {
            defined( $dbh->do('PRAGMA query_only = ON') )
              or die 'read-only guard failed';
        }
        $stream = $self->SUPER::stream_query( $statement, @options );
        1;
    };
    unless ($opened) {
        my $error = $self->normalize_error($@);
        eval { _release_stream_guard($dbh) };
        die $error;
    }
    $stream->{sqlite_adapter}     = $self;
    $stream->{sqlite_query_guard} = 1;
    return bless $stream, 'Selecto::SQLite::Stream';
}

sub _release_stream_guard {
    my ($dbh) = @_;
    my $guard = $STREAM_QUERY_ONLY{$dbh} // return;
    return if --$guard->{count} > 0;
    delete $STREAM_QUERY_ONLY{$dbh};
    return
         if $guard->{prior}
      || $dbh->{private_selecto_quarantined}
      || !eval { $dbh->{Active} };
    my $ok = eval {
        defined( $dbh->do('PRAGMA query_only = OFF') )
          or die 'guard restoration failed';
        1;
    };
    unless ($ok) {
        my $error = $@;
        Selecto::Adapter::_quarantine_handle($dbh);
        eval { local $dbh->{PrintError} = 0; $dbh->disconnect };
        die $error if defined blessed($error);
        Selecto::Error->throw( 'query_error',
            'SQLite read-only state could not be restored' );
    }
}

sub _compile_pagination {
    my ( $self, $limit, $offset, @rest ) = @_;
    return ' LIMIT -1 OFFSET ' . int($offset)
      if !defined($limit) && defined($offset);
    return $self->SUPER::_compile_pagination( $limit, $offset, @rest );
}

sub explain_query {
    return Selecto::DieScope::selecto(\&explain_query, [ref($_[0]) && exists($_[0]{dbh}) ? $_[0]{dbh} : ()], @_)
      if $SIG{__DIE__};
    my ( $self, $statement ) = @_;
    $self->_query_transport_sql($statement);
    my $plan = Selecto::Statement->new(
        sql          => 'EXPLAIN QUERY PLAN ' . $statement->sql,
        params       => $statement->params,
        columns      => [qw(id parent notused detail)],
        adapter_name => $self->name
    );
    $plan->{_selecto_relations} = $statement->relations // [];
    return $self->execute_query($plan);
}

sub introspect_schema {
    return Selecto::DieScope::selecto(\&introspect_schema, [ref($_[0]) && exists($_[0]{dbh}) ? $_[0]{dbh} : ()], @_)
      if $SIG{__DIE__};
    my ($self) = @_;
    $self->_assert_connection_usable;
    Selecto::Error->throw( 'unsupported_feature',
        'SQLite schema introspection requires SQLite 3.26.0' )
      unless $self->supports('schema_introspection');
    return $self->_read_only(
        sub {
            my $dbh    = $self->dbh;
            my $tables = $dbh->selectall_arrayref(
                q{SELECT name, type FROM main.sqlite_master
            WHERE type IN ('table','view') AND name NOT LIKE 'sqlite_%' ORDER BY name},
                { Slice => {} }
            );
            for my $table (@$tables) {
                my $name = $self->quote_identifier( $table->{name} );
                $table->{columns} =
                  $dbh->selectall_arrayref( "PRAGMA main.table_xinfo($name)",
                    { Slice => {} } );
                $_->{normalized_type} = $self->normalize_type( $_->{type} )
                  for @{ $table->{columns} };
                $table->{foreign_keys} = $dbh->selectall_arrayref(
                    "PRAGMA main.foreign_key_list($name)",
                    { Slice => {} } );
                $table->{indexes} =
                  $dbh->selectall_arrayref( "PRAGMA main.index_list($name)",
                    { Slice => {} } );
                for my $index ( @{ $table->{indexes} } ) {
                    $index->{columns} = $dbh->selectall_arrayref(
                        'PRAGMA main.index_xinfo('
                          . $self->quote_identifier( $index->{name} ) . ')',
                        { Slice => {} }
                    );
                }
            }
            return { tables => $tables };
        }
    );
}

sub feature_inventory {
    return Selecto::DieScope::selecto(\&feature_inventory, [ref($_[0]) && exists($_[0]{dbh}) ? $_[0]{dbh} : ()], @_)
      if $SIG{__DIE__};
    my ($self) = @_;
    return [
        @{ $self->SUPER::feature_inventory },
        qw(value_expressions json_text json_contains array_rowset array_predicates
          ordered_related_collections bounded_related_collections)
    ];
}

sub _json_available {
    my ($self) = @_;
    $self->_assert_connection_usable;
    return $self->{_sqlite_json_available}
      if exists $self->{_sqlite_json_available};
    my $available = eval {
        my $dbh = $self->dbh;
        die 'SQLite JSON function registration unavailable'
          unless $dbh->can('sqlite_create_function');
        my ($valid) = $dbh->selectrow_array(q{SELECT json_valid('[]')});
        die 'SQLite JSON unavailable' unless $valid;
        my $registered = $dbh->sqlite_create_function(
            'selecto_json_contains',
            2,
            sub {
                my ( $source, $needle ) = @_;
                return undef unless defined($source) && defined($needle);
                my ( $left, $right );
                my $json =
                  Cpanel::JSON::XS->new->allow_nonref(1)
                  ->allow_bignum(1)
                  ->allow_dupkeys(1);
                return Selecto::ExactMath::run(
                    sub {
                        return 0 unless eval {
                            $left  = $json->decode($source);
                            $right = $json->decode($needle);
                            1;
                        };
                        return _json_contains_value( $left, $right ) ? 1 : 0;
                    }
                );
            }
        );
        die 'SQLite JSON function registration failed' unless $registered;
        $registered = $dbh->sqlite_create_function(
            'selecto_json_equal',
            2,
            sub {
                my ( $left, $right ) = @_;
                return undef unless defined($left) && defined($right);
                my $json =
                  Cpanel::JSON::XS->new->canonical->allow_nonref
                  ->allow_bignum;
                my ( $a, $b );
                return Selecto::ExactMath::run(
                    sub {
                        return 0 unless eval {
                            $a = $json->decode($left);
                            $b = $json->decode($right);
                            1;
                        };
                        return _json_equal_value( $a, $b ) ? 1 : 0;
                    }
                );
            }
        );
        die 'SQLite JSON function registration failed' unless $registered;
        1;
    };
    if ( !$available ) {
        my $error = $@;
        die $error if defined blessed($error);
    }
    return $self->{_sqlite_json_available} = $available ? 1 : 0;
}

# jsonb-style equality of two decoded documents: the same object keys, the
# same array members in order, and equal scalars of the same JSON type, with
# numbers compared by exact value (1.0 equals 1, as in jsonb). Both documents
# are decoded with allow_bignum, so 0.30000000000000004 does not equal 0.3 and
# 18446744073709551616 (a number) does not equal "18446744073709551616" (a
# string), as they did when both were read through Perl floats and strings.
sub _json_equal_value {
    my ( $left, $right ) = @_;
    my ( $left_type, $right_type ) = ( ref($left), ref($right) );
    if ( $left_type eq 'HASH' || $right_type eq 'HASH' ) {
        return 0
          unless $left_type eq 'HASH'
          && $right_type eq 'HASH'
          && keys(%$left) == keys(%$right);
        for my $key ( keys %$left ) {
            return 0
              unless exists( $right->{$key} )
              && _json_equal_value( $left->{$key}, $right->{$key} );
        }
        return 1;
    }
    if ( $left_type eq 'ARRAY' || $right_type eq 'ARRAY' ) {
        return 0
          unless $left_type eq 'ARRAY'
          && $right_type eq 'ARRAY'
          && @$left == @$right;
        for my $index ( 0 .. $#$left ) {
            return 0
              unless _json_equal_value( $left->[$index], $right->[$index] );
        }
        return 1;
    }
    return _json_contains_value( $left, $right, 1 );
}

# SQLite extracts JSON booleans as SQL integers. Structural containment must
# retain their JSON types, object-key presence and recursively matched arrays.
# This adapter-owned scalar function provides those semantics on every JSON1
# provider, without relying on textual JSON equality or lossy SQL coercion.
sub _json_contains_value {
    my ( $source, $needle, $nested ) = @_;

    # PostgreSQL jsonb permits only a root array to contain a primitive RHS.
    # Recursive object members and array elements still require matching shapes.
    if (   !$nested
        && ref($source) eq 'ARRAY'
        && ref($needle) ne 'ARRAY'
        && ref($needle) ne 'HASH' )
    {
        return
          scalar( grep { _json_contains_value( $_, $needle, 1 ) } @$source )
          ? 1
          : 0;
    }
    if ( ref($needle) eq 'HASH' ) {
        return 0 unless ref($source) eq 'HASH';
        for my $key ( keys %$needle ) {
            return 0
              unless exists( $source->{$key} )
              && _json_contains_value( $source->{$key}, $needle->{$key}, 1 );
        }
        return 1;
    }
    if ( ref($needle) eq 'ARRAY' ) {
        return 0 unless ref($source) eq 'ARRAY';
        for my $element (@$needle) {
            return 0
              unless grep { _json_contains_value( $_, $element, 1 ) } @$source;
        }
        return 1;
    }
    return !defined($source) ? 1 : 0 unless defined $needle;
    return 0                         unless defined $source;
    if ( JSON::PP::is_bool($needle) || JSON::PP::is_bool($source) ) {
        return
             JSON::PP::is_bool($needle)
          && JSON::PP::is_bool($source)
          && ( $source ? 1 : 0 ) == ( $needle ? 1 : 0 ) ? 1 : 0;
    }
    return 0 if ref($source) eq 'HASH' || ref($source) eq 'ARRAY';
    my $json         = Cpanel::JSON::XS->new->allow_nonref(1)->allow_bignum(1);
    my $left         = $json->encode($source);
    my $right        = $json->encode($needle);
    my $left_string  = $left  =~ /\A"/;
    my $right_string = $right =~ /\A"/;
    return 0 if $left_string != $right_string;
    return $source eq $needle ? 1 : 0 if $left_string;
    return $source == $needle ? 1 : 0;
}

sub _compile_json_contains {
    return 'selecto_json_contains(' . $_[1] . ', ' . $_[2] . ')';
}

sub _compile_json_text {
    my ( $self, $source, $segments, $params ) = @_;
    Selecto::Error->throw( 'unsupported_feature',
        'SQLite JSON functions are unavailable' )
      unless $self->supports('json_text');
    my ( @texts, @paths );
    for my $reading ( $self->_json_path_readings($segments) ) {
        my $path = @paths ? 'path' . @paths : 'path';
        push @$params, $reading->[0];
        push @paths, $self->placeholder( scalar @$params ) . " AS $path";
        push @texts,
          "CASE JSON_TYPE(__selecto_json.doc, __selecto_json.$path) "
          . q{WHEN 'true' THEN 'true' WHEN 'false' THEN 'false' WHEN 'null' THEN NULL }
          . "ELSE CAST(JSON_EXTRACT(__selecto_json.doc, __selecto_json.$path) AS TEXT) END";
    }

    # At most one reading of the path finds a value.
    return
        '(SELECT '
      . ( @texts > 1 ? 'COALESCE(' . join( ', ', @texts ) . ')' : $texts[0] )
      . " FROM (SELECT $source AS doc, "
      . join( ', ', @paths )
      . ') AS __selecto_json)';
}

sub _compile_json_exists {
    my ( $self, $source, $segments, $params ) = @_;
    my @readings = $self->_json_path_readings($segments);
    my @paths    = map {
        push @$params, $readings[$_][0];
        $self->placeholder( scalar @$params ) . " AS path$_"
    } 0 .. $#readings;
    my $tests = join( ' OR ',
        map { "JSON_TYPE(__selecto_json.doc, __selecto_json.path$_) IS NOT NULL" }
          0 .. $#readings );
    return
        "(SELECT $tests FROM (SELECT $source AS doc, "
      . join( ', ', @paths )
      . ') AS __selecto_json)';
}

sub _compile_array_predicate {
    my ( $self, $kind, $source, $type, $values, $params ) = @_;
    if ( $type =~ /\A(?:integer|decimal|boolean)\z/ ) {
        for my $value (@$values) {
            Selecto::Error->throw( 'invalid_query',
                'SQLite array predicate requires canonical typed elements' )
              unless eval {
                Selecto::InsertAdmission::_value( $type, $value,
                    'array element' );
                1;
              };
            Selecto::Error->throw( 'invalid_query',
                'SQLite array element must be finite' )
              if $type eq 'decimal' && '' . ( 0 + $value ) =~ /inf|nan/i;
        }
    }
    my @typed = map {
            $type eq 'integer' ? 0 + $_
          : $type eq 'boolean' ? ( $_ ? JSON::PP::true : JSON::PP::false )
          : $type eq 'decimal' ? 0 + $_
          : "$_"
    } @$values;
    push @$params,
      Cpanel::JSON::XS->new->allow_nonref(1)->canonical(1)->encode( \@typed );
    my $marker = $self->placeholder( scalar @$params );
    return
        'selecto_json_contains('
      . ( $kind eq 'array_contained' ? "$marker, $source" : "$source, $marker" )
      . ')'
      if $kind ne 'array_overlap';
    return
        '(SELECT CASE WHEN __selecto_overlap.doc IS NULL THEN NULL '
      . 'WHEN NOT JSON_VALID(__selecto_overlap.doc) THEN 0 '
      . q{WHEN JSON_TYPE(__selecto_overlap.doc) != 'array' THEN 0 ELSE EXISTS (}
      . 'SELECT 1 FROM JSON_EACH(__selecto_overlap.doc) AS __selecto_array '
      . 'INNER JOIN JSON_EACH(__selecto_overlap.needle) AS __selecto_needle '
      . q{ON (__selecto_array.type = __selecto_needle.type OR (__selecto_array.type IN ('integer','real') }
      . q{AND __selecto_needle.type IN ('integer','real'))) AND __selecto_array.value IS __selecto_needle.value) }
      . 'END FROM (SELECT '
      . $source
      . ' AS doc, '
      . $marker
      . ' AS needle) AS __selecto_overlap)';
}

sub _query_sources {
    my ( $self, $domain, $query ) = @_;
    my $sources = $self->SUPER::_query_sources( $domain, $query );
    for my $spec ( @{ $query->json_rowsets } ) {
        $sources->{ $spec->{name} } = {
            map { $_ => { sqlite_json_type => $spec->{columns}{$_} } }
              keys %{ $spec->{columns} }
        };
    }
    for my $spec ( @{ $query->array_rowsets } ) {
        $sources->{ $spec->{name} }{value} = {
            sqlite_array_type => $self->_array_element_type(
                $domain, $spec->{source_field}, 'array rowset source'
            )
        };
        $sources->{ $spec->{name} }{ $spec->{ordinality} } =
          { sqlite_ordinality => 1 }
          if defined $spec->{ordinality};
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
    if ( ref($spec) eq 'HASH' && !exists $spec->{form} ) {
        return
            '(CAST('
          . $self->_qualified( $alias, 'key' )
          . ' AS INTEGER) + 1)'
          if $spec->{sqlite_ordinality};
        my $type =
          lc( $spec->{sqlite_json_type} // $spec->{sqlite_array_type} );
        my $cast = $self->_sqlite_value_types->{$type};
        Selecto::Error->throw( 'invalid_query',
            "JSON rowset type $type is not portable" )
          unless $cast;
        my $value = $self->_qualified( $alias, 'value' );
        if ( exists $spec->{sqlite_json_type} ) {
            push @$params, '$."' . $field . '"';
            $value =
'(SELECT JSON_EXTRACT(__selecto_record.doc, __selecto_record.path) '
              . 'FROM (SELECT CASE WHEN '
              . $self->_qualified( $alias, 'type' )
              . q{ = 'object' THEN }
              . $value
              . ' END AS doc, '
              . $self->placeholder( scalar @$params )
              . ' AS path) AS __selecto_record)';
        }
        return 'CAST(' . $value . ' AS ' . $cast . ')';
    }
    my $sql = $self->SUPER::_field_sql( $domain, $path, $params );

    # CASE has no column affinity. A dimension ID submitted by HTTP is text;
    # restore its declared affinity so it compares like a stored owner key.
    my $type = $self->_computed_owner_key_type( $domain, $path );
    return
      defined($type)
      ? 'CAST(' . $sql . ' AS ' . $self->_value_type_sql($type) . ')'
      : $sql;
}

sub _json_rowset_source {
    my ( $self, $source, $path, $params ) = @_;
    $path //= '$';
    Selecto::Error->throw( 'unsupported_feature',
        'SQLite JSON rowset path requires a direct array path' )
      unless !ref($path)
      && "$path" =~
      /\A\$(?:(?:\.[A-Za-z_][A-Za-z0-9_]*)|(?:\[\d+\]))*(?:\[\*\])?\z/;
    $path =~ s/\[\*\]\z//;
    push @$params, "$path";
    return
        '(SELECT CASE WHEN JSON_TYPE(__selecto_rows.items) = '
      . q{'array' THEN __selecto_rows.items ELSE '[]' END FROM (SELECT JSON_EXTRACT(}
      . 'CASE WHEN JSON_VALID(__selecto_doc.doc) THEN __selecto_doc.doc END, '
      . $self->placeholder( scalar @$params )
      . ') AS items FROM (SELECT '
      . $source
      . ' AS doc) AS __selecto_doc) AS __selecto_rows)';
}

sub _compile_json_rowset_join {
    my ( $self, $domain, $spec, $params ) = @_;
    Selecto::Error->throw( 'invalid_query',
        'JSON rowset source must be a JSON field' )
      unless ( $domain->resolve( $spec->{source_field} )->{type} // '' ) =~
      /\Ajsonb?\z/i;
    for my $type ( values %{ $spec->{columns} } ) {
        Selecto::Error->throw( 'invalid_query',
            "JSON rowset type $type is not portable" )
          unless $self->_sqlite_value_types->{ lc "$type" };
    }
    my @source_params;
    my $source =
      $self->_field_sql( $domain, $spec->{source_field}, \@source_params );
    my $array = $self->_json_rowset_source( $source, $spec->{path}, $params );
    push @$params, @source_params;
    my $keyword = $spec->{type} eq 'left' ? 'LEFT JOIN' : 'INNER JOIN';
    return
        $keyword
      . ' JSON_EACH('
      . $array . ') AS '
      . $self->_sql_name( $spec->{name} ) . ' ON '
      . $self->_qualified( $spec->{name}, 'type' )
      . q{ = 'object'};
}

sub _compile_array_rowset_join {
    my ( $self, $spec, $source ) = @_;
    my $array =
        '(SELECT CASE WHEN JSON_TYPE(CASE WHEN JSON_VALID(__selecto_array.doc) '
      . 'THEN __selecto_array.doc END) = '
      . q{'array' THEN __selecto_array.doc ELSE '[]' END }
      . 'FROM (SELECT '
      . $source
      . ' AS doc) AS __selecto_array)';
    return
        ( $spec->{type} eq 'left' ? 'LEFT JOIN' : 'CROSS JOIN' )
      . ' JSON_EACH('
      . $array . ') AS '
      . $self->_sql_name( $spec->{name} )
      . ( $spec->{type} eq 'left' ? ' ON TRUE' : '' );
}

sub _compile_value_expression {
    my ( $self, $domain, $node, $params ) = @_;
    if ( $node->[0] eq 'concat' ) {
        return '(' . join(
            ' || ',
            map {
                    'COALESCE(CAST('
                  . $self->_compile_value_expression( $domain, $_, $params )
                  . q{ AS TEXT), '')}
            } @$node[ 1 .. $#$node ]
        ) . ')';
    }
    return $self->SUPER::_compile_value_expression( $domain, $node, $params );
}

sub _read_date_sql {
    my ( $self, $params ) = @_;
    return 'CURRENT_DATE' unless $self->_has_read_date;
    push @$params, $self->_as_of_date;
    return 'date(' . $self->placeholder( scalar @$params ) . ')';
}

sub _epoch_instant_sql    { return $_[0]->_instant_text_sql( $_[1], \&_epoch_text_sql ); }
sub _duration_instant_sql { return $_[1]; }
sub _wall_instant_sql     { return $_[0]->_instant_text_sql( $_[1], \&_time_text_sql ); }
sub _stored_instant_sql   { return $_[0]->_instant_text_sql( $_[1], \&_time_text_sql ); }
sub _instant_date_sql     { return 'DATE(' . $_[0]->_time_argument( $_[1] ) . ')'; }

sub _text_instant_sql {
    my ( $self, $text ) = @_;
    return $self->_instant_text_sql( $text->(), \&_time_text_sql );
}

# SQLite before 3.49.0 rounds a time to a thousandth of a second as it reads it.
# From half a thousandth below a second on, that gives the next second or, just
# before midnight, the same time of the next day.
sub _rounds_up {
    my ($self) = @_;
    return $self->{_sqlite_rounds_up} if defined $self->{_sqlite_rounds_up};
    local $@;
    my $version = eval { $self->dbh->{sqlite_version} } // return 0;
    my ( $major, $minor ) = $version =~ /\A(\d+)\.(\d+)/ or return 0;
    return $self->{_sqlite_rounds_up} =
      $major < 3 || ( $major == 3 && $minor < 49 ) ? 1 : 0;
}

# What a date function of SQLite reads for the time $sql, where it may have a
# fraction. Later versions read .999 for all that is above it. .998999 and what
# follows it rounds to that, and this reads $sql once, whatever it is.
sub _time_argument {
    my ( $self, $sql ) = @_;
    return $self->_rounds_up ? "REPLACE($sql, '.999', '.998999')" : $sql;
}

# An instant is UTC text like '2026-01-13 12:00:00', with its fraction of a
# second, if there is one, without trailing zeros: '2026-01-13 12:00:00.25'.
# Such texts sort as the instants do. DATETIME() leaves the fraction out (and
# rounds it to a thousandth first), so it reads the time without it.
sub _time_text_sql {
    my ($value) = @_;
    my $zone = "LTRIM(SUBSTR($value, 20), '.0123456789')";
    return "CASE WHEN SUBSTR($value, 20, 1) = '.'"
      . " THEN DATETIME(SUBSTR($value, 1, 19) || $zone)"
      . " || RTRIM(SUBSTR($value, 20, LENGTH($value) - 19 - LENGTH($zone)), '.0')"
      . " ELSE DATETIME($value) END";
}

sub _epoch_text_sql {
    my ($value) = @_;
    my $whole = "(CAST($value AS INTEGER) - ($value < CAST($value AS INTEGER)))";
    return "CASE WHEN TYPEOF($value) = 'real'"
      . " THEN DATETIME($whole, 'unixepoch')"
      . " || RTRIM(SUBSTR(PRINTF('%.6f', $value - $whole), 2), '.0')"
      . " ELSE DATETIME($value, 'unixepoch') END";
}

my $INSTANT_TEXT = qr/\ACASE WHEN (?:SUBSTR|TYPEOF)\(/;
my $PLAIN_NAME   = qr/(?:"[^"]+"|\w+)/;

# Both read their value more than once. A value that is more than a column is
# named first, unless it has to be computed where it stands (a window function,
# an aggregate). Such a value is repeated, or, with parameters in it, which
# bind by occurrence, read to the second.
sub _instant_text_sql {
    my ( $self, $sql, $text ) = @_;
    return $sql         if $sql =~ $INSTANT_TEXT;
    return $text->($sql) if $sql =~ /\A$PLAIN_NAME(?:\.$PLAIN_NAME)?\z/;
    if ( $sql =~ /\bOVER\b|\b(?:MIN|MAX)\(/ ) {
        return $text->($sql) unless $sql =~ /\?/;
        return $text == \&_epoch_text_sql
          ? "DATETIME($sql, 'unixepoch')"
          : 'DATETIME(' . $self->_time_argument($sql) . ')';
    }
    return '(SELECT '
      . $text->('__selecto_instant.value')
      . " FROM (SELECT $sql AS value) AS __selecto_instant)";
}

sub _elapsed_between_sql {
    my ( $self, $start, $end, $divisor ) = @_;
    $_ = $self->_time_argument($_) for $start, $end;
    return "((julianday($end) - julianday($start)) * (86400.0 / $divisor))";
}

sub _days_between_sql {
    my ( $self, $start, $end ) = @_;
    $_ = $self->_time_argument($_) for $start, $end;
    return "CAST(julianday(date($end)) - julianday(date($start)) AS INTEGER)";
}

# Plain starts_with, text_contains and ends_with compare exactly: SQLite's
# LIKE folds ASCII case, so only the _ci forms use it.
sub _compile_text_match {
    my ( $self, $kind, $field_sql, $text, $params ) = @_;
    return $self->SUPER::_compile_text_match( $kind, $field_sql, $text,
        $params )
      if $kind =~ /_ci\z/;
    return "$field_sql IS NOT NULL" if $text eq '';
    if ( $kind eq 'text_contains' ) {
        push @$params, $text;
        return
          "INSTR($field_sql, "
          . $self->placeholder( scalar @$params ) . ') > 0';
    }
    push @$params, $text;
    my $length = 'LENGTH(' . $self->placeholder( scalar @$params ) . ')';
    push @$params, $text;
    my $marker = $self->placeholder( scalar @$params );
    return $kind eq 'starts_with'
      ? "SUBSTR($field_sql, 1, $length) = $marker"
      : "SUBSTR($field_sql, -$length) = $marker";
}

sub _compile_timezone_sql {
    my ( $self, $sql, $type, $timezone ) = @_;
    Selecto::Error->throw( 'unsupported_feature',
        'SQLite requires UTC for explicit query timezones' )
      unless $timezone eq 'UTC';
    return $type eq 'epoch_datetime'
      ? $self->_epoch_instant_sql($sql)
      : $self->_stored_instant_sql($sql);
}

sub _validate_instant_timezone {
    my ( $self, $timezone ) = @_;
    Selecto::Error->throw( 'unsupported_feature',
        'SQLite requires UTC for explicit query timezones' )
      if ( $timezone // 'UTC' ) ne 'UTC';
}

sub _instant_operand {
    my $instant = shift->SUPER::_instant_operand(@_);
    # SQLite accepts offset-bearing timestamp text in stored UTC fields.
    # Retain its UTC representation normalization; numeric epochs are raw.
    return $instant && $instant->{type} eq 'epoch_datetime' ? $instant : undef;
}

sub _bound_instant { return shift->SUPER::_instant_operand(@_); }

sub _compile_instant_bound {
    my ( $self, $domain, $instant, $value, $params ) = @_;
    return $self->SUPER::_compile_instant_bound( $domain, $instant, $value, $params )
      if $instant->{type} ne 'utc_datetime';
    $self->_validate_instant_timezone( $self->_read_timezone );

    # The compile cache renders a marker for the value, and has the value of
    # each query brought into form.
    my $probe = $self->{_selecto_clock_probe};
    if ( $probe && ( $value // '' ) =~ /\A\0selecto bind:([0-9]+)\0\z/ ) {
        $probe->{instants}{$1} = $instant;
        push @$params, $value;
    }
    else { push @$params, $self->_stored_instant( $instant, $value ) }
    return $self->placeholder( scalar @$params );
}

# The value in the form of _time_text_sql.
sub _stored_instant {
    my ( $self, $instant, $value ) = @_;
    return undef unless defined $value;

    # A comparison binds its value twice (_seconds_guard).
    my $last = $self->{_sqlite_last_bound};
    return $last->[1] if $last && $last->[0] eq $value;
    $self->SUPER::_compile_instant_bound( undef, $instant, $value, \my @bound );
    my $text = $bound[0] =~
      s{\A(\d{4}-\d\d-\d\d)(?:[T ](\d\d:\d\d)(:\d\d)?(?:\.(\d+))?)?\z}
       {
           my ( $date, $hm, $sec, $frac ) = ( $1, $2 // '00:00', $3 // ':00', $4 );
           $frac =~ s/0+\z// if defined $frac;
           "$date $hm$sec" . ( defined($frac) && length($frac) ? ".$frac" : '' );
       }er;
    $self->{_sqlite_last_bound} = [ "$value", $text ];
    return $text;
}

# A write compares a time in that form too, and its bound.
sub _guard_instants {
    my ( $self, $instant, $values, $timezone ) = @_;
    my ($read) = $self->SUPER::_guard_instants( $instant, $values, $timezone );
    return $read if $instant->{type} eq 'epoch_datetime';
    return ( $read, $instant );
}

sub _instant_column_sql {
    my ( $self, $instant, $column ) = @_;
    return $instant->{type} eq 'epoch_datetime'
      ? $column
      : $self->_stored_instant_sql($column);
}

# An index on DATETIME(column) serves a filter: each comparison is preceded by
# the same one to the second, which holds wherever the exact one does.
my %GUARD = (
    '='  => '=',
    '>'  => '>=',
    '>=' => '>=',
    '<'  => '<=',
    '<=' => '<='
);

sub _seconds_guard {
    my ( $self, $column, $operator, $instant, $values, $params ) = @_;
    return undef unless $GUARD{$operator};
    return $self->_rounded_guard(@_[ 1 .. 5 ]) if $self->_rounds_up;
    my @bounds = map {
        'DATETIME('
          . $self->_compile_instant_bound( undef, $instant, $_, $params ) . ')'
    } @$values;
    return "DATETIME($column) $GUARD{$operator} $bounds[0]" if @bounds == 1;
    return "DATETIME($column) IN (" . join( ', ', @bounds ) . ')';
}

# Where SQLite rounds up, such an index has the second of a time, the next one,
# the same one of the next day or, at the end of the year 9999, none.
sub _rounded_guard {
    my ( $self, $column, $operator, $instant, $values, $params ) = @_;
    my @bounds =
      map { $self->_compile_instant_bound( undef, $instant, $_, $params ) }
      @$values;
    my $later = sub {
        my ( $bound, $by ) = ( $self->_time_argument( $_[0] ), $_[1] );
        return "DATETIME($bound, $by)";
    };
    my $guard;
    if ( $operator eq '=' ) {
        my $rows = join ', ', map { "($_)" } @bounds;
        my $at   = '__selecto_bound.column1';
        $guard = 'IN (SELECT COALESCE('
          . $later->( $at, '__selecto_by.column1' ) . ', '
          . $later->( $at, "'+0 days'" )
          . ") FROM (VALUES $rows) AS __selecto_bound"
          . " CROSS JOIN (VALUES ('+0 days'), ('+1 second'), ('+1 day')) AS __selecto_by)";
    }
    elsif ( $operator =~ /\A</ ) {
        $guard = '<= COALESCE('
          . $later->( $bounds[0], "'+1 day'" )
          . ", '9999-12-31 23:59:59')";
    }
    else { $guard = '>= DATETIME(' . $self->_time_argument( $bounds[0] ) . ')' }
    return "(DATETIME($column) $guard OR DATETIME($column) IS NULL)";
}

sub _stored_text_column {
    my ( $self, $domain, $operand ) = @_;
    return unless $operand->kind eq 'field';
    my $instant = $self->_bound_instant( $domain, $operand );
    return unless $instant && $instant->{type} eq 'utc_datetime';
    local $self->{_selecto_on_raw}          = 1;
    local $self->{_suppress_field_timezone} = 1;
    local $self->{_selecto_grouped};
    return ( $instant, $self->_compile_expression( $domain, $operand, [] ) );
}

sub _instant_range_guard {
    my ( $self, $domain, $operand, $value, undef, undef, $operator, $params ) = @_;
    return undef unless $params;
    my ( $instant, $column ) = $self->_stored_text_column( $domain, $operand )
      or return undef;
    return $self->_seconds_guard( $column, $operator, $instant, [$value], $params );
}

sub _instant_in_guard {
    my ( $self, $domain, $operand, $values, $params ) = @_;
    my ( $instant, $column ) = $self->_stored_text_column( $domain, $operand )
      or return undef;
    return $self->_seconds_guard( $column, '=', $instant, $values, $params );
}

# A stored time may have an offset, of less than 15 hours in SQLite, so a period
# is compared by instant too. That is needed only near its bounds: a text of a
# date further inside or outside is decided by the text, and an index on the
# column serves the filter. The bounds have no fraction, so none is read.
sub _stored_period_sql {
    my ( $self, $column, $range, $params ) = @_;
    return undef if $column =~ /\?/;
    require DateTime;
    my ( $start, $next ) = map {
        my %at;
        @at{qw(year month day hour minute second)} = split /\D/;
        DateTime->new(%at);
    } @$range;
    my $date = sub { $_[0]->clone->add( hours => $_[1] )->ymd };
    my $between = sub {
        push @$params, @_[ 1, 2 ];
        return "$_[0] >= ? AND $_[0] < ?";
    };
    my $near = $between->( $column, $date->( $start, -15 ), $date->( $next, 39 ) );
    my @inside = ( $date->( $start, 39 ), $date->( $next, -15 ) );
    my $inside = $inside[0] lt $inside[1]
      ? '(' . $between->( $column, @inside ) . ') OR ' : '';
    my $instant =
        "DATETIME(CASE WHEN SUBSTR($column, 20, 1) = '.'"
      . " THEN SUBSTR($column, 1, 19) || LTRIM(SUBSTR($column, 20), '.0123456789')"
      . " ELSE $column END)";
    return "($near AND ($inside(" . $between->( $instant, @$range ) . ')))';
}

sub _constant_instant_sql {
    my ( $self, $column, $pin, $params ) = @_;
    my $sql = $self->SUPER::_constant_instant_sql( $column, $pin, $params );
    local $self->{_timezone} = undef;
    return '('
      . $self->_seconds_guard( $column, '=', $pin->{instant}, [ $pin->{value} ],
        $params )
      . " AND $sql)";
}

my %WRITE_OPERATOR = (
    eq  => '=',
    in  => '=',
    gt  => '>',
    gte => '>=',
    lt  => '<',
    lte => '<='
);

sub _compile_write_instant {
    my ( $self, $expression, $params ) = @_;
    my $sql = $self->SUPER::_compile_write_instant( $expression, $params )
      // return;
    my $instant  = Selecto::QueryEnforcement::instant_of($expression);
    my $operator = $WRITE_OPERATOR{ $expression->kind };
    return $sql if !$operator || $instant->{type} ne 'utc_datetime';
    my ( $field, $value ) = @{ $expression->arguments };
    local $self->{_timezone} = $instant->{timezone};
    my $guard = $self->_seconds_guard(
        $self->_sql_name( Selecto::SQL::_write_field($field) ),
        $operator,
        $instant,
        $expression->kind eq 'in' ? $value : [ Selecto::SQL::_write_literal($value) ],
        $params
    );
    return defined($guard) ? "($guard AND $sql)" : $sql;
}

# The seconds come first here as well, for the index.
sub _compile_order_expression {
    my ( $self, $domain, $expression, $params, $direction ) = @_;
    my $sql = $self->SUPER::_compile_order_expression( $domain, $expression,
        $params, $direction );
    return $sql if !defined($direction) || $self->_rounds_up;
    my ( undef, $column ) = $self->_stored_text_column( $domain, $expression )
      or return $sql;
    return "DATETIME($column) $direction, $sql";
}

sub _governed_dialect_field {
    my ( $self, $domain, $field ) = @_;
    Selecto::Error->throw( 'invalid_query',
        'dialect expression requires a governed field' )
      unless blessed($field)
      && $field->isa('Selecto::Expression')
      && $field->kind eq 'field';
    return $domain->resolve( $field->arguments->[0] );
}

sub _compile_dialect_expression {
    my ( $self, $domain, $expression, $params ) = @_;
    my ( $kind, $arguments ) = ( $expression->kind, $expression->arguments );
    return $self->_compile_bucket( $domain, @$arguments, $params )
      if $kind eq 'bucket';
    return $self->_compile_count_bucket( $domain, @$arguments, $params )
      if $kind eq 'count_bucket';
    return $self->_compile_text_search( $domain, $expression, $params )
      if $kind eq 'text_search' || $kind eq 'text_rank';
    if ( $kind eq 'epoch_datetime' ) {
        my $resolved =
          $self->_governed_dialect_field( $domain, $arguments->[0] );
        Selecto::Error->throw( 'invalid_query',
            'epoch datetime requires an epoch datetime field' )
          unless $resolved->{type} eq 'epoch_datetime';
        local $self->{_suppress_field_timezone} = 1;
        return $self->_epoch_instant_sql(
            $self->_compile_expression( $domain, $arguments->[0], $params ) );
    }
    return $self->_compile_datetime_format( $domain, @$arguments, $params )
      if $kind eq 'datetime_format';
    return $self->SUPER::_compile_dialect_expression( $domain, $expression,
        $params );
}

sub _fts5_available {
    my ($self) = @_;
    $self->_assert_connection_usable;
    return $self->{_sqlite_fts5_available}
      if exists $self->{_sqlite_fts5_available};
    my $available = eval {
        require Selecto::SQLite::FtsIndex;
        $self->dbh->isa('DBI::db')
          && $self->dbh->{Driver}{Name} eq 'SQLite'
          && grep { $_->[0] eq 'fts5' } @{
            Selecto::SQLite::FtsIndex::_rows(
                $self->dbh, 'PRAGMA module_list'
            )
          };
    };
    if ( !$available ) {
        my $error = $@;
        die $error if defined blessed($error);
    }
    return $self->{_sqlite_fts5_available} = $available ? 1 : 0;
}

# Native BM25 scores are smaller for stronger matches. Public rank values
# retain that native representation; lookup ordering chooses the best first.
sub text_search_rank_direction { return 'asc'; }

sub _compile_text_search {
    my ( $self, $domain, $expression, $params ) = @_;

    # Both supported FTS shapes prove their catalog and index in main. A
    # prefixed root must not borrow those matches solely through equal rowids.
    my $read_prefix = $domain->{_read_prefix};
    Selecto::Error->throw( 'unsupported_feature',
        'SQLite FTS5 currently requires a main-schema read root' )
      if defined($read_prefix) && $read_prefix !~ /\A[mM][aA][iI][nN]\z/;
    Selecto::Error->throw( 'unsupported_feature', 'SQLite FTS5 is unavailable' )
      unless $self->_fts5_available;
    my ( $fields, $literal, $options ) = @{ $expression->arguments };
    if ( defined $domain->fts5_index ) {
        require Selecto::SQLite::FtsIndex;
        return Selecto::SQLite::FtsIndex->compile( $self, $domain, $expression,
            $params );
    }
    Selecto::Error->throw( 'invalid_query',
        'SQLite text search requires governed FTS5 fields' )
      unless ref($fields) eq 'ARRAY' && @$fields && @$fields <= 128;
    my @columns;
    for my $field (@$fields) {
        my $resolved = $self->_governed_dialect_field( $domain, $field );
        Selecto::Error->throw( 'unsupported_feature',
'SQLite text search requires fields declared fts5 on the root FTS table'
          )
          unless !$resolved->{association}
          && ( $resolved->{type} // '' ) =~ /\A(?:fts5|text_search_document)\z/;
        push @columns, $resolved->{field};
    }
    require Selecto::SQLite::FtsIndex;
    Selecto::SQLite::FtsIndex->prove_root( $self, $domain, \@columns );
    Selecto::SQL::_text_search_configuration( $options, 'SQLite' );
    Selecto::Error->throw( 'invalid_query',
        'SQLite text search query must be a non-empty literal string' )
      unless blessed($literal)
      && $literal->isa('Selecto::Expression')
      && $literal->kind eq 'literal'
      && defined( $literal->arguments->[0] )
      && !ref( $literal->arguments->[0] )
      && length( $literal->arguments->[0] )
      && bytes::length( $literal->arguments->[0] ) <= 4096;
    my $query  = $literal->arguments->[0];
    my $mode   = $options->{mode} // 'plain';
    my $prefix = $mode eq 'prefix';

    if ( $mode eq 'plain' ) {
        my @terms = grep { length } split /\s+/, "$query";
        Selecto::Error->throw( 'invalid_query',
            'SQLite text search requires a non-empty term' )
          unless @terms;
        $query = join( ' AND ',
            map { my $term = $_; $term =~ s/"/""/g; '"' . $term . '"' }
              @terms );
    }
    elsif ( $mode eq 'phrase' ) {
        $query =~ s/"/""/g;
        $query = '"' . $query . '"';
    }
    elsif ($prefix) {
        Selecto::Error->throw( 'invalid_query',
            'SQLite prefix search requires normalized word prefixes' )
          unless $query =~ /\A[\p{L}\p{N}_]+:\*(?: & [\p{L}\p{N}_]+:\*)*\z/u;
    }
    elsif ( $mode ne 'boolean' && $mode ne 'websearch' ) {
        Selecto::Error->throw( 'invalid_query',
            'SQLite text search mode is unavailable' );
    }
    my $table = $self->_sql_name( $domain->table );
    return "BM25($table)" if $expression->kind eq 'text_rank';
    if ($prefix) {
        push @$params, $query;
        my $placeholder = $self->placeholder( scalar @$params );
        return
            $self->_qualified( $self->_root_alias, $domain->table )
          . " MATCH ('{"
          . join( ' ', @columns )
          . "}:(' || replace(replace($placeholder, ':*', '*'), ' & ', ' AND ') || ')')";
    }
    push @$params, '{' . join( ' ', @columns ) . '}:(' . $query . ')';
    return
        $self->_qualified( $self->_root_alias, $domain->table )
      . ' MATCH '
      . $self->placeholder( scalar @$params );
}

sub _compile_datetime_format {

    # The arguments are the expression's (field, format, optional timezone)
    # followed by the parameter list.
    my ( $self, $domain, $field, $format, @rest ) = @_;
    my $params = pop @rest;
    my ($timezone) = @rest;
    Selecto::Error->throw( 'unsupported_feature',
        'SQLite requires UTC for explicit query timezones' )
      if defined($timezone) && $timezone ne 'UTC';
    my $source =
      $field->kind eq 'epoch_datetime' ? $field->arguments->[0] : $field;
    my $resolved = $self->_governed_dialect_field( $domain, $source );
    Selecto::Error->throw( 'invalid_query',
        'datetime format requires a date or time field' )
      unless $resolved->{type} =~ /(?:date|time)/i;
    # SQLite calendar functions normalize timestamp offsets themselves. Keep
    # fractions here, while epoch fields still need their unixepoch conversion.
    local $self->{_suppress_field_timezone} =
      $resolved->{type} eq 'utc_datetime' || $self->{_suppress_field_timezone};
    my $sql = $self->_compile_expression( $domain, $field, $params );
    $sql = "DATETIME($sql, 'unixepoch')"
      if $resolved->{type} eq 'epoch_datetime'
      && $field->kind eq 'field'
      && !defined( $self->{_timezone} );
    $sql = $self->_time_argument($sql)
      unless $resolved->{type} eq 'date';
    my $value   = '__selecto_calendar.value';
    my %formats = (
        day           => '%Y-%m-%d',
        time          => '%H:%M:%S',
        day_hour      => '%Y-%m-%d %H',
        month         => '%Y-%m',
        year          => '%Y',
        month_of_year => '%m',
        month_day     => '%m-%d',
        day_of_month  => '%d',
        day_of_year   => '%j',
        hour          => '%H'
    );
    my $result;

    if ( exists $formats{$format} ) {
        $result = "STRFTIME('$formats{$format}', $value)";
    }
    elsif ( $format eq 'iso8601' ) {
        my $pattern =
            $resolved->{type} eq 'date' ? '%Y-%m-%d'
          : $resolved->{type} =~ /\A(?:utc_datetime|epoch_datetime)\z/
          ? '%Y-%m-%dT%H:%M:%SZ'
          : '%Y-%m-%dT%H:%M:%S';
        $result = "STRFTIME('$pattern', $value)";
    }
    elsif ( $format eq 'rfc3339_millis' ) {
        $result = "STRFTIME('%Y-%m-%dT%H:%M:%fZ', $value)";
    }
    elsif ( $format eq 'epoch_seconds' || $format eq 'epoch_milliseconds' ) {
        $result = "CAST(STRFTIME('%s', $value) AS INTEGER)";
        $result =
"($result * 1000 + CAST(SUBSTR(STRFTIME('%f', $value), 4, 3) AS INTEGER))"
          if $format eq 'epoch_milliseconds';
    }
    elsif ( $format eq 'timezone_offset' ) {
        $result = "CASE WHEN DATETIME($value) IS NOT NULL THEN '+00:00' END";
    }
    elsif ( $format eq 'day_of_week_num' ) {
        $result = "((CAST(STRFTIME('%w', $value) AS INTEGER) + 6) % 7 + 1)";
    }
    elsif ( $format eq 'day_of_week' ) {
        my @names =
          qw(Sunday Monday Tuesday Wednesday Thursday Friday Saturday);
        $result = "CASE STRFTIME('%w', $value) "
          . join( ' ', map { "WHEN '$_' THEN '$names[$_]'" } 0 .. 6 ) . ' END';
    }
    elsif ( $format eq 'quarter' ) {
        $result =
"STRFTIME('%Y', $value) || '-Q' || CAST((CAST(STRFTIME('%m', $value) AS INTEGER) + 2) / 3 AS INTEGER)";
    }
    elsif ($format eq 'week'
        || $format eq 'iso_week'
        || $format eq 'iso_week_date' )
    {
        # ISO week belongs to the year containing its Thursday, including
        # December/January crossings. This works before SQLite's %G/%V support.
        my $thursday = "DATE($value, '-3 days', 'weekday 4')";
        $result =
"STRFTIME('%Y', $thursday) || '-W' || PRINTF('%02d', ((CAST(STRFTIME('%j', $thursday) AS INTEGER) - 1) / 7) + 1)";
        $result .=
          " || '-' || ((CAST(STRFTIME('%w', $value) AS INTEGER) + 6) % 7 + 1)"
          if $format eq 'iso_week_date';
        $result = "CASE WHEN DATE($value) IS NOT NULL THEN $result END";
    }
    else {
        Selecto::Error->throw( 'invalid_query',
            'datetime format is not available' );
    }
    return
        '(SELECT '
      . $result
      . ' FROM (SELECT '
      . $sql
      . ' AS value) AS __selecto_calendar)';
}

sub _sqlite_read_clock {
    my ( $self, $params ) = @_;
    return "'now'" unless $self->_has_read_date;
    push @$params, $self->_as_of_date;
    return 'DATE(' . $self->placeholder( scalar @$params ) . ')';
}

sub _compile_count_bucket {
    my ( $self, $domain, $field, $spec, $params ) = @_;
    my $resolved = $self->_governed_dialect_field( $domain, $field );
    Selecto::Error->throw( 'invalid_query',
        'bucket count specification must be an object' )
      unless ref($spec) eq 'HASH';
    my $mode = $spec->{mode} // 'numeric';
    Selecto::Error->throw( 'invalid_query',
        'bucket count mode is not available' )
      unless $mode eq 'numeric' || $mode eq 'elapsed_days';
    Selecto::Error->throw( 'invalid_query',
        'bucket count requires a compatible field' )
      unless $mode eq 'numeric'
      ? $resolved->{type} =~ /(?:int|decimal|number|numeric|float|double|real)/i
      : $resolved->{type} =~ /(?:date|time)/i;
    my ( $minimum, $maximum ) = @$spec{qw(minimum maximum)};
    Selecto::Error->throw( 'invalid_query',
        'bucket count requires integer boundaries' )
      unless ( defined($minimum) || defined($maximum) )
      && !grep { defined($_) && ( ref($_) || "$_" !~ /\A-?\d+\z/ ) }
      ( $minimum, $maximum );
    my @predicates;

    for my $boundary ( [ '>=', $minimum ], [ '<=', $maximum ] ) {
        next unless defined $boundary->[1];
        my @source_params;
        my $value = $self->_compile_expression( $domain, $field,
            $self->_has_read_date ? \@source_params : $params );
        my $clock =
          $mode eq 'elapsed_days' ? $self->_sqlite_read_clock($params) : undef;

        # SQL places the clock before the source expression for anonymous binds.
        push @$params, @source_params;
        $value = "(JULIANDAY($clock, 'start of day') - JULIANDAY("
          . $self->_instant_date_sql($value) . '))'
          if $mode eq 'elapsed_days';
        push @$params, 0 + $boundary->[1];
        push @predicates,
            $value . ' '
          . $boundary->[0]
          . ' CAST('
          . $self->placeholder( scalar @$params )
          . ' AS INTEGER)';
    }
    return 'COUNT(CASE WHEN ' . join( ' AND ', @predicates ) . ' THEN 1 END)';
}

sub _compile_bucket {
    my ( $self, $domain, $field, $spec, $params ) = @_;
    my $resolved = $self->_governed_dialect_field( $domain, $field );
    Selecto::Error->throw( 'invalid_query',
        'bucket specification must be an object' )
      unless ref($spec) eq 'HASH';
    my $kind = $spec->{kind} // '';
    my $type = $resolved->{type};
    Selecto::Error->throw( 'invalid_query',
        'numeric buckets require a numeric field' )
      if $kind =~ /\Anumeric_/
      && $type !~ /(?:int|decimal|number|numeric|float|double|real)/i;
    Selecto::Error->throw( 'invalid_query',
        'temporal buckets require a date or time field' )
      if $kind =~ /\A(?:year_|elapsed_days_|date_relative_)/
      && $type !~ /(?:date|time)/i;
    my @source_params;
    my $source = $self->_compile_expression( $domain, $field, \@source_params );
    $source = $self->_time_argument($source)
      if $kind =~ /\A(?:year_|month_|elapsed_days_|date_relative_)/;
    my $value  = '__selecto_bucket.value';
    my $clock  = $self->_has_read_date ? '__selecto_bucket.clock' : "'now'";
    my $result;

    if ( $kind eq 'numeric_increment' || $kind eq 'year_increment' ) {
        my $increment = $spec->{increment};
        Selecto::Error->throw( 'invalid_query',
            'bucket increment must be a positive integer' )
          unless defined($increment)
          && !ref($increment)
          && "$increment" =~ /\A[1-9]\d{0,8}\z/;
        $increment = int($increment);
        my $number =
          $kind eq 'year_increment'
          ? "CAST(STRFTIME('%Y', $value) AS INTEGER)"
          : $value;
        my $quotient = "(CAST($number AS REAL) / $increment)";
        my $start =
"((CAST($quotient AS INTEGER) - ($quotient < CAST($quotient AS INTEGER))) * $increment)";
        $result =
"CASE WHEN $number IS NULL THEN 'Other' ELSE CAST($start AS TEXT) || '-' || CAST(($start + "
          . ( $increment - 1 )
          . ') AS TEXT) END';
    }
    elsif ( $kind eq 'text_prefix' ) {
        Selecto::Error->throw( 'invalid_query',
            'text prefix bucket requires a text field' )
          unless $type =~ /(?:string|text|char|citext)/i;
        my $length = $spec->{prefix_length} // 2;
        Selecto::Error->throw( 'invalid_query',
            'text prefix length must be between 1 and 10' )
          unless !ref($length)
          && "$length" =~ /\A\d+\z/
          && $length >= 1
          && $length <= 10;
        my $text = "TRIM(COALESCE(CAST($value AS TEXT), ''))";
        if ( $spec->{exclude_articles} ) {
            $text =
                "CASE WHEN LOWER($text) IN ('a','an','the') THEN '' "
              . "WHEN LOWER(SUBSTR($text,1,2)) = 'a ' THEN LTRIM(SUBSTR($text,3)) "
              . "WHEN LOWER(SUBSTR($text,1,3)) = 'an ' THEN LTRIM(SUBSTR($text,4)) "
              . "WHEN LOWER(SUBSTR($text,1,4)) = 'the ' THEN LTRIM(SUBSTR($text,5)) ELSE $text END";
        }
        $result =
            "CASE WHEN ($text) = '' THEN 'Other' ELSE UPPER(SUBSTR(($text),1,"
          . int($length)
          . ')) END';
    }
    else {
        my %ranges = map { $_ => 1 }
          qw(numeric_ranges elapsed_days_ranges date_relative_ranges year_ranges month_ranges);
        Selecto::Error->throw( 'invalid_query', 'bucket kind is not available' )
          unless $ranges{$kind};
        my $ranges = $spec->{ranges};
        Selecto::Error->throw( 'invalid_query',
            'bucket ranges must be a non-empty array' )
          unless ref($ranges) eq 'ARRAY' && @$ranges;
        my $number =
          $kind eq 'elapsed_days_ranges'
          ? "(JULIANDAY($clock, 'start of day') - JULIANDAY(DATE($value)))"
          : $kind eq 'year_ranges' ? "CAST(STRFTIME('%Y', $value) AS INTEGER)"

          # Calendar months ago: 0 is this month, 1 last month.
          : $kind eq 'month_ranges'
          ? "((CAST(STRFTIME('%Y', $clock) AS INTEGER) * 12 + CAST(STRFTIME('%m', $clock) AS INTEGER))"
          . " - (CAST(STRFTIME('%Y', $value) AS INTEGER) * 12 + CAST(STRFTIME('%m', $value) AS INTEGER)))"
          : $kind eq 'date_relative_ranges' ? "DATE($value)"
          :                                   $value;
        my @clauses;
        for my $range (@$ranges) {
            Selecto::Error->throw( 'invalid_query',
                'bucket range must be an object' )
              unless ref($range) eq 'HASH';
            my ( $minimum, $maximum, $label ) =
              @$range{qw(minimum maximum label)};
            Selecto::Error->throw( 'invalid_query',
                'bucket range label is required' )
              unless defined($label) && !ref($label) && length("$label") <= 80;
            my @predicates;
            if (   $kind eq 'date_relative_ranges'
                && defined($minimum)
                && !ref($minimum)
                && "$minimum" =~ /\A(?:today|yesterday|tomorrow)\z/ )
            {
                Selecto::Error->throw( 'invalid_query',
                    'date keyword bucket boundaries must match' )
                  unless defined($maximum)
                  && !ref($maximum)
                  && "$maximum" eq "$minimum";
                my $modifier =
                    $minimum eq 'yesterday' ? ', \'-1 day\''
                  : $minimum eq 'tomorrow'  ? ', \'+1 day\''
                  :                           '';
                push @predicates, "$number = DATE($clock$modifier)";
            }
            else {
                Selecto::Error->throw( 'invalid_query',
                    'bucket range requires integer boundaries' )
                  unless ( defined($minimum) || defined($maximum) )
                  && !grep { defined($_) && ( ref($_) || "$_" !~ /\A-?\d+\z/ ) }
                  ( $minimum, $maximum );
                for my $bound ( [ '>=', $minimum ], [ '<=', $maximum ] ) {
                    next unless defined $bound->[1];
                    push @$params, 0 + $bound->[1];
                    my $marker = $self->placeholder( scalar @$params );
                    push @predicates,
                      $kind eq 'date_relative_ranges'
                      ? "$number "
                      . ( $bound->[0] eq '>=' ? '<=' : '>=' )
                      . " DATE($clock, '-' || $marker || ' days')"
                      : "$number $bound->[0] CAST($marker AS INTEGER)";
                }
            }
            push @$params, "$label";
            push @clauses,
                'WHEN '
              . join( ' AND ', @predicates )
              . ' THEN '
              . $self->placeholder( scalar @$params );
        }
        push @$params, 'Other';
        $result = 'CASE '
          . join( ' ', @clauses )
          . ' ELSE '
          . $self->placeholder( scalar @$params ) . ' END';
    }
    my $clock_source =
      $self->_has_read_date
      ? ', ' . $self->_sqlite_read_clock( \@source_params ) . ' AS clock'
      : '';
    push @$params, @source_params;
    return
        '(SELECT '
      . $result
      . ' FROM (SELECT '
      . $source
      . ' AS value'
      . $clock_source
      . ') AS __selecto_bucket)';
}

sub _compile_mutation_default {
    Selecto::Error->throw(
        'invalid_write',
'SQLite does not support DEFAULT as an individual assignment expression',
    );
}

sub _compile_related_collection_sql {
    my ( $self, $spec ) = @_;

    # SQLite uses positional '?' parameters. Retain the bounded policy source
    # once, then measure and aggregate that same source; duplicating its SQL
    # would duplicate placeholders without duplicating the governed bindings.
    my $source;
    if ( defined $self->{_selecto_collection_json_budget} ) {
        $source =
            '(WITH __selecto_nested_projection AS MATERIALIZED (SELECT * FROM '
          . $spec->{from}
          . ' WHERE '
          . $spec->{where}
          . ') SELECT ';
        $spec = {
            %$spec,
            from  => '__selecto_nested_projection AS ' . $spec->{quoted_alias},
            where => 'TRUE'
        };
    }
    my $record = $self->_related_collection_record_sql( $spec, 'JSON_OBJECT' );

    # JSON() below reads JSON text, so a bare value is encoded first.
    $record = "JSON_QUOTE($record)" if $spec->{values};
    Selecto::Error->throw( 'unsupported_feature',
        'SQLite JSON functions are unavailable' )
      if eval { $self->dbh->isa('DBI::db') } && !$self->_json_available;
    my $sql =
        '(SELECT JSON_GROUP_ARRAY(JSON(__selecto_children.record)) FROM '
      . "(SELECT $record AS record FROM "
      . $spec->{from}
      . ' WHERE '
      . $spec->{where}
      . ( defined( $spec->{order} ) ? ' ORDER BY ' . $spec->{order} : '' )
      . ') AS __selecto_children)';
    $sql = $self->_guard_collection_json( $sql, $spec );
    return defined($source) ? $source . $sql . ')' : $sql;
}

sub _related_collection_order_term {
    my ( $self, $alias, $field, $direction ) = @_;
    my $sql = $self->_qualified( $alias, $field );
    return "($sql IS NULL) " . uc($direction) . ", $sql " . uc($direction);
}

sub _related_collection_cursor_predicate {
    my ( $self, @arguments ) = @_;
    my $sql = $self->SUPER::_related_collection_cursor_predicate(@arguments);
    $sql =~ s/IS NOT DISTINCT FROM/IS/g;
    $sql =~ s/IS DISTINCT FROM/IS NOT/g;
    return $sql;
}

sub _related_collection_value_sql {
    my ( $self, $field ) = @_;
    return $self->SUPER::_related_collection_value_sql($field)
      if $field->{stringify};
    my $sql = $field->{sql};

    # JSON() stays outside the subquery: SQLite does not promise that a
    # subquery's value keeps the JSON subtype, and current releases drop it, so
    # JSON_OBJECT would store the text 'false' instead of false.
    return
"JSON((SELECT CASE WHEN __selecto_bool.value IS NULL THEN 'null' WHEN __selecto_bool.value THEN 'true' ELSE 'false' END FROM (SELECT $sql AS value) AS __selecto_bool))"
      if ( $field->{type} // '' ) eq 'boolean';
    return "JSON($sql)" if Selecto::SQL::_structured_type( $field->{type} );
    return $self->SUPER::_related_collection_value_sql($field);
}

# DBD::SQLite begins an AutoCommit => 0 handle's transaction lazily, before
# the next statement, but not before a SAVEPOINT. SQLite would then treat the
# savepoint as a transaction of its own and RELEASE would commit it, past the
# host's rollback. A plain statement first opens the host's transaction; it
# changes nothing when the transaction is already open.
sub _savepoint_command {
    my ( $self, $action, $name ) = @_;
    if ( $action eq 'create' ) {
        defined( $self->dbh->do('SELECT 1') )
          or die Selecto::SQL::_dbi_error( $self->dbh,
            'database transaction could not begin' );
    }
    return $self->SUPER::_savepoint_command( $action, $name );
}

# Exact byte-level text tenant/site identity comparison defends against SQLite
# COLLATE NOCASE and COLLATE RTRIM columns while keeping integer keys numeric.
sub _exact_identity_compare { return 1; }

sub _identity_bytes_sql {
    return "CAST($_[1] AS BLOB)";
}

sub _identity_text_guard {
    my ( $self, $column, $exact, $bytes ) = @_;
    return $bytes unless ( $exact // 0 ) == 2;
    return "(typeof($column) <> 'text' OR $bytes)";
}

sub _identity_pair_guard {
    my ( $self, $left, $right, $exact, $bytes ) = @_;
    return $bytes unless ( $exact // 0 ) == 2;
    return "((typeof($left) <> 'text' AND typeof($right) <> 'text') OR $bytes)";
}

sub _identity_equal_sql {
    my ( $self, $left, $right, $exact, $params, $left_params, $right_params ) =
      @_;
    my $paste = sub {
        push @$params, @{ $left_params // [] }, @{ $right_params // [] }
          if $params;
        return;
    };
    $paste->();
    return "$left = $right" unless $exact;
    $paste->() if ( $exact // 0 ) == 2;
    $paste->();
    my $bytes =
      $self->_identity_bytes_sql($left) . ' = ' . $self->_identity_bytes_sql($right);
    return
      "($left = $right AND "
      . $self->_identity_pair_guard( $left, $right, $exact, $bytes ) . ')';
}

# NULL-safe identity comparison (retarget rebinding).
sub _identity_correlation_sql {
    my ( $self, $inner, $outer, $exact ) = @_;
    return "$inner IS $outer" unless $exact;
    my $bytes =
      $self->_identity_bytes_sql($inner) . ' IS ' . $self->_identity_bytes_sql($outer);
    return
      "($inner IS $outer AND "
      . $self->_identity_pair_guard( $inner, $outer, $exact, $bytes ) . ')';
}

sub _identity_values_sql {
    my ( $self, $column, $values, $params, $exact, $column_params ) = @_;
    my @own = @{ $column_params // [] };
    unless ($exact) {
        push @$params, @own;
        return $self->SUPER::_identity_values_sql( $column, $values, $params );
    }
    push @$params, @own;
    my @collated =
      map { push @$params, $_; $self->placeholder( scalar @$params ) } @$values;
    push @$params, @own if ( $exact // 0 ) == 2;
    push @$params, @own;
    $self->_note_bind_copies( $params, scalar @$values ) unless @own;
    my @binary = map {
        push @$params, $_;
        'CAST(' . $self->placeholder( scalar @$params ) . ' AS BLOB)'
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

# A tenant or site column compares its bytes in every read; a host limit, at any
# depth, every operand that holds text. Any other comparison is left to the
# column's collation.
sub _identity_predicate_sql {
    my ( $self, $domain, $expression, $params ) = @_;
    return undef
      unless blessed($expression) && $expression->isa('Selecto::Expression');
    my $kind = $expression->kind;
    return undef unless $kind eq 'eq' || $kind eq 'ne' || $kind eq 'in';
    if ( $kind eq 'ne' ) {
        my $equal =
          Selecto::Expression->new( 'eq', @{ $expression->arguments } );
        my $sql = $self->_identity_predicate_sql( $domain, $equal, $params );
        return defined($sql) ? "NOT ($sql)" : undef;
    }
    my ( $left, $right ) = @{ $expression->arguments };
    my $operand = sub {
        my @own;
        my $sql = $self->_compile_expression( $domain, $_[0], \@own );
        return ( $sql, \@own );
    };
    my $host  = $self->{_selecto_in_host};
    my $exact = sub {
        my ($expr) = @_;
        return 0 unless blessed($expr) && $expr->isa('Selecto::Expression');
        return $expr->kind eq 'field'
          && $self->_identity_field_exact( $domain, $expr->arguments->[0] )
          || ( $host ? $self->_host_operand_exact( $domain, $expr ) : 0 );
    };
    if ( $kind eq 'in' ) {
        my $column_exact = $exact->($left) or return undef;
        return undef unless ref($right) eq 'ARRAY' && @$right;
        my ( $column, $column_params ) = $operand->($left);
        return $self->_identity_values_sql( $column, [@$right], $params,
            $column_exact, $column_params );
    }
    my $left_exact  = $exact->($left);
    my $right_exact = $exact->($right);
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
    return undef unless $is->( $other, 'literal' );
    my ( $column, $column_params ) = $operand->($field);
    return $self->_identity_values_sql(
        $column, [ $other->arguments->[0] ],
        $params, $left_exact || $right_exact,
        $column_params
    );
}

# A write compares the tenant and site columns its engine names, and the text of
# the host's limits, as a read does.
sub _writes_exact_tenants { return 1; }

# Those columns of a command, each with how exactly it is compared (see
# Selecto::SQL::_identity_text_type). One of a declared number is left out.
sub _write_identity_columns {
    my ( $self, $command ) = @_;
    my $metadata = $command->metadata;
    my $types    = $metadata->{__selecto_insert_types} // {};
    my %columns;
    for my $field ( @{ $metadata->{__selecto_tenant_fields} // [] } ) {
        my $exact = Selecto::SQL::_identity_text_type( $types->{$field} );
        $columns{$field} = $exact if $exact;
    }
    return \%columns;
}

# The nodes of a command's scope, and the types of the fields they compare.
sub _write_scope {
    my ($command) = @_;
    return {
        nodes => Selecto::SQL::_write_scope_nodes($command),
        types => $command->metadata->{__selecto_insert_types} // {}
    };
}

sub _compile_write {
    my ( $self, $command ) = @_;
    local $self->{_selecto_identity_columns} =
      $self->_write_identity_columns($command);
    local $self->{_selecto_write_scope} = _write_scope($command);
    local $self->{_selecto_upsert_table} =
      $self->_sql_name( Selecto::Identifier::checked( $command->relation ) );
    return $self->SUPER::_compile_write($command);
}

sub _execute_compiled_write_in_transaction {
    my ( $self, $command, @rest ) = @_;
    my $columns = $self->_write_identity_columns($command);
    local $self->{_selecto_identity_columns} = $columns;
    local $self->{_selecto_write_scope}      = _write_scope($command);
    return $self->SUPER::_execute_compiled_write_in_transaction( $command,
        @rest )
      unless $command->operation eq 'upsert'
      && grep { $columns->{$_} } @{ $command->metadata->{conflict_target} };

    # _upsert_conditions compares the tenant here: an upsert that writes no
    # row met another tenant's, with returning values or without.
    my $result = eval {
        $self->SUPER::_execute_compiled_write_in_transaction( $command, @rest );
    };
    my $error = $@;
    die $error
      unless $result
      || blessed($error)
      && $error->isa('Selecto::Error')
      && $error->code eq 'write_returning_missing';
    Selecto::Error->throw( 'cardinality_mismatch',
        'upsert conflict is outside its governed scope' )
      unless $result && $result->affected_rows;
    return $result;
}

sub _compile_write_predicate {
    my ( $self, $expression, $params ) = @_;
    if (   blessed($expression)
        && $expression->isa('Selecto::Expression')
        && !Selecto::QueryEnforcement::instant_of($expression)
        && $expression->kind =~ /\A(?:eq|ne|in)\z/ )
    {
        my ( $left, $right ) = @{ $expression->arguments };
        my $field = Selecto::SQL::_write_field($left);
        my $values =
          $expression->kind eq 'in'
          ? $right
          : [ Selecto::SQL::_write_literal($right) ];
        my $scope = $self->{_selecto_write_scope} // {};
        my $exact = ( $self->{_selecto_identity_columns} // {} )->{$field}
          || ( $scope->{nodes}{ refaddr($expression) }
            && !Selecto::SQL::_is_key_comparison($expression)
            ? Selecto::SQL::_identity_text_type( $scope->{types}{$field} )
            : 0 );
        if ( $exact && ref($values) eq 'ARRAY' && @$values ) {
            my $sql = $self->_identity_values_sql( $self->_sql_name($field),
                $values, $params, $exact );
            return $expression->kind eq 'ne' ? "NOT $sql" : $sql;
        }
    }
    return $self->SUPER::_compile_write_predicate( $expression, $params );
}

# A unique index on a NOCASE or RTRIM column also finds the row of another
# tenant, which the upsert must not update.
sub _upsert_conditions {
    my ( $self, $conflict ) = @_;
    my $columns = $self->{_selecto_identity_columns} // {};
    my @same    = map {
        my $field = $self->_sql_name($_);
        $self->_identity_equal_sql( "$self->{_selecto_upsert_table}.$field",
            "EXCLUDED.$field", $columns->{$_} )
    } grep { $columns->{$_} } @$conflict;
    return ( $self->SUPER::_upsert_conditions($conflict), @same );
}

package Selecto::SQLite::Stream;
use Mojo::Base 'Selecto::Stream';

sub next {
    return Selecto::DieScope::selecto(\&next, [$_[0]{dbh}, $_[0]{sth}], @_)
      if $SIG{__DIE__};
    my ($self) = @_;
    return undef if $self->closed;
    return $self->SUPER::next;
}

sub close {
    return Selecto::DieScope::selecto(\&close, [$_[0]{dbh}, $_[0]{sth}], @_)
      if $SIG{__DIE__};
    my ($self) = @_;
    return $self if $self->closed;
    my $ok       = eval { $self->SUPER::close; 1 };
    my $error    = $ok ? undef : $@;
    my $restored = eval {
        Selecto::SQLite::_release_stream_guard( $self->{sqlite_adapter}->dbh )
          if delete $self->{sqlite_query_guard};
        1;
    };
    die $error unless $ok;
    die $@     unless $restored;
    return $self;
}

# Loaded here and not by the operation that needs them first: see Selecto::Engine.
require Selecto::SQLite::FtsIndex;

1;

__END__

=head1 NAME

Selecto::SQLite - SQLite adapter

=head1 SYNOPSIS

  my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '',
      {RaiseError => 1, PrintError => 0, AutoCommit => 1, sqlite_unicode => 1});
  my $adapter = Selecto->adapter(sqlite => (dbh => $dbh));

=head1 DESCRIPTION

Registered as C<sqlite>; needs L<DBD::SQLite> 1.64 or newer. It writes a
plain name (lowercase letters, digits and underscores, not a keyword) bare,
double-quotes every other name, and uses C<?> parameters.

Behaviour change in 0.6.0, on writes only: SQLite reads an unqualified
double-quoted name that names no column as a string literal, so a declared
field whose column did not exist used to be taken as its own name in a write.
With plain names bare, such a field is now a C<query_error> and the write
writes nothing when it appears in C<RETURNING> on an insert, update or delete
(before: the row was written and the name returned as its value), in the
C<WHERE> of an update or delete (before: C<cardinality_mismatch>), or in a
required-predicate scope on an update or delete (before: the scope had no
effect and the write went ahead; this is a fix). Reads were already a
C<query_error>, because they qualify the name. A name that stays quoted (a
keyword, capitals or other characters) is still read as a string by SQLite
in those places. Declare only columns the table has.

Features depend on the SQLite library version, which the adapter checks once
per feature:

=over 4

=item *

CTEs and recursive CTEs need SQLite 3.8.3, window functions including modern
frames need 3.28.0, and C<RETURNING>, write graphs and bounded materialized
results need 3.35.0. Older libraries report the feature as
unsupported rather than emulating it.

=item *

Transactions, portable set operations, streaming and typed value expressions
are available. Offset-only queries use C<LIMIT -1>.

=item *

Rollups use C<UNION ALL> over at most 31 distinct dimensions. Each branch
retains the query's joins and required predicates. Projections must be
dimensions, literals, closed aggregates, or scalar compositions of these.
C<GROUPING> emits explicit integer masks, keeping real NULL groups distinct
from subtotal NULLs. Ordering uses selected expressions or aliases; pagination
applies to the combined result. The grand total exists even on empty input.

=item *

Numeric Perl/JSON parameters use explicit integer or real DBI bindings,
so aggregate comparisons retain numeric semantics. Authored strings use text
bindings even when the host enables numeric guessing, preserving exact decimal
text and leading zeroes. Native integers must fit signed 64-bit storage and
real parameters must be finite.

=item *

JSON extraction, recursive type-aware containment, JSON record rowsets and
JSON-backed typed array predicates/rowsets probe the connected JSON1 functions.
Containment preserves explicit null versus missing keys, booleans versus
numbers, nested object subsets and array-element subsets. Empty objects and
arrays match containers of their own type. A root array may contain a primitive
right-hand value; that exception does not flatten nested arrays or object members.
Repeated object keys use their final value during containment. Array ordinality is one-based.
JSON rowset paths accept direct object/array paths, optionally ending in C<[*]>;
other SQL/JSON path constructs fail closed.

=item *

Calendar formats, UTC instant/epoch formats and numeric, temporal and text
buckets compile to SQLite operations. ISO weeks use the ISO year at calendar
year boundaries. Named IANA timezone conversion, lateral joins and
row locks remain explicitly unsupported. Decimal arithmetic uses SQLite
floating-point storage and cannot promise fixed-scale decimal precision.

=item *

FTS5 is probed through the connected native catalog. Search uses either a
supplied root FTS5 virtual table with fields declared C<fts5> or
C<text_search_document>, or an ordinary table with public string fields and
C<source.fts5_index =E<gt> {table =E<gt> 'items_search', key =E<gt> 'id'}>.
The external index must name that main content table and its sole INTEGER
PRIMARY KEY rowid alias, index the requested stored text columns, and use
C<unicode61> tokenization with full detail. Declarations are checked on each
compilation, including TEMP shadows; the host owns index creation and upkeep.
Plain and phrase modes quote their terms; boolean and websearch modes accept
FTS5 query grammar. Prefix mode binds normalized C<word:*> terms from
L<Selecto::CoDomain>. Search text is bounded to 4096 bytes. Public ranking
retains native negative C<BM25> scores; lookups sort ascending to return
stronger matches first. Configuration must be C<simple>.

=item *

C<DEFAULT> cannot be used as an individual assignment expression.

=back

Related collections use C<JSON_GROUP_ARRAY> over ordered JSON records, preserving
JSON booleans and embedded JSON. SQLite 3.35.0 with JSON1 supports per-parent
limits/cursors, bounded direct/through collections and API subtables. Bounded
collections fetch the limit plus one and refuse a whole response on overflow;
successful API subtable metadata includes the actual limit and C<complete=true>.

C<execute_query> and C<stream_query> accept one read-only SELECT/CTE statement.
Every execution/fetch preserves the caller's C<PRAGMA query_only> state and
transaction ownership, including raw C<BEGIN> transactions. Trusted adapter
tooling can explicitly use C<execute_query_unsafe>; governed reads do not use it.

C<introspect_schema> returns main-schema tables/views, column metadata, foreign
keys and indexes (SQLite 3.26.0 or later). C<explain_query($statement)> executes
the bound C<EXPLAIN QUERY PLAN> and returns its structured columns and rows.

=head2 Constraint failures

A write that breaks a constraint is refused with a code, as on PostgreSQL:
C<database_unique_violation> (with the key fields),
C<database_not_null_violation> (the error's details carry the field and
table; L<Selecto::API::EngineHandler> publishes only a public field),
C<database_foreign_key_violation> and C<database_check_violation>. Each is
HTTP 422 through L<Selecto::API>, and the response holds neither SQLite's
message nor the values. DBD::SQLite gives every constraint the same error
code (19) unless extended result codes are on, so the kind is read from the
fixed start of SQLite's message (C<CHECK constraint failed>, and so on).
Any other database error stays C<query_error>.

=head2 Decimals on SQLite

SQLite has no exact decimal type. How Selecto compares a C<decimal> field
depends on how the column is declared and on what it holds.

B<Declare the column C<DECIMAL> or C<NUMERIC>.> SQLite then stores each value
as an integer or a REAL (a double) and compares, sorts and groups by value.
This is right for ordinary prices and quantities. Reads return Perl numbers,
not the text that was written, so the scale is not kept: C<9.00> reads back as
C<9>, and C<0.1> as the double nearest to it. A REAL holds about 15 significant
digits, and SQLite rounds a longer value when it stores it:
C<12345678901234567.01> and C<12345678901234567.02> both read back as
C<12345678901234568>.

B<A C<decimal> field over a C<TEXT> or C<VARCHAR> column is compared, sorted and
grouped as text>, whether the query gives a number or a string.
C<price E<gt> 9.5> misses C<10.00>, and C<price E<lt>= 500> matches C<1000>.
The same applies to MIN, MAX, IN, BETWEEN and ordering. Reads return the
stored text unchanged. Don't use a range on such a field in a required filter,
a policy or a write filter, because the limit is applied as text.

B<A column declared with no type compares by what each row holds.> Numbers
stored as numbers compare and sort as numbers. Text compares as text with a
string from the query, but a number from the query compares by storage class,
and every number sorts before every text: over text C<price E<gt> 9.5> matches
every row and C<price E<lt>= 500> none. A column holding both sorts the
numbers first. Declare the column C<DECIMAL> or C<NUMERIC> instead.

B<Don't use a C<decimal> for a tenant key, an owner or another access limit.>
Use an C<integer> or a C<string> field.

=head1 SEE ALSO

L<Selecto>, L<Selecto::SQL>, L<DBD::SQLite>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
