package Selecto::API::EngineHandler;

use 5.034;
use strict;
use warnings;

use Mojo::Base -base, -signatures;
use JSON::PP                      ();
use Cpanel::JSON::XS              ();
use Scalar::Util                  qw(blessed);
use Hash::Util::FieldHash         ();
use Selecto::API::ColumnLimits    ();
use Selecto::API::ResultFormatter ();
use Selecto::API::ResponsePolicy  ();
use Selecto::BoundedQuery         ();
use Selecto::OperationBudget      ();
use Selecto::Engine               ();
use Selecto::Error                ();
use Selecto::PathAliases          ();
use Selecto::ReadScope            ();
use Selecto::DateShortcut         ();
use Selecto::AsOf                 ();
use Selecto::DateFormat           ();
use Selecto::Expression           ();
use Selecto::Identifier           ();
use Selecto::QueryLibrary         ();
use Selecto::Limits               ();
use Selecto::Write                ();
use Selecto::Write::Policy        ();

has max_fields        => 100;
has max_filters       => 20;
has max_filter_values => 100;
has max_orders        => 10;
has max_segments      => 20;
has max_limit         => 1000;

# Deep offsets make the database scan and discard every earlier row.
has max_offset      => 100_000;
has default_limit   => 100;
has max_write_count => 1000;
has limits          => sub { Selecto::Limits->new };
has bounded_results => 0;

# Selected complete nested profiles must page parents before fetching children:
# the unreturned lookahead parent's collection cannot consume the page budget.
has collection_parent_lookahead => 0;
has collection_json_budget      => undef;

# Trusted host extensions, off for the public canonical API (Selecto::API):
# nested any/all filter groups and aggregate select entries. Explorer
# protocols such as Selecto::API::Spa enable them on their own handler.
has filter_groups        => 0;
has aggregate_selections => 0;
has max_filter_depth     => 4;

# Trusted explorer extension (Selecto::API::Explorer): boolean aggregates,
# sum ignore_nulls, bucket counts, group_by objects (formats, ranges, steps),
# {group => alias} selections and derived-group filter leaves. today (an ISO
# date) is the trusted calendar date date_shortcut measures from, and
# explorer_timezone the zone in which instants are formatted, grouped and
# shortcut.
has explorer_extensions => 0;

# Trusted canonical Explorer intent, never accepted in a wire query body.
has explorer_retarget => undef;
has explorer_cell     => undef;
has 'today';
has 'default_timezone';
has 'explorer_timezone';

# Optional trusted host callback ($engine, \@primary_keys) returning
# {primary_key => version}: publishes the virtual aggregate_version field.
has 'versioner';

# Trusted host callback that says whether a written value belongs to the choice
# source of its field (Selecto::Domain::Choices, validate_choice). Without one a
# write that gives such a field a value is refused.
has 'choice_membership_resolver';

# Optional host-configured table name for persistent write retry_key storage
# (must already exist in the same database; never auto-created).
has retry_key_table => undef;

my $MAX_RESOURCE_FIELDS = 50;

# Instant formats a resource GET may ask for with date_format (default
# iso8601). Each is a Selecto::DateFormat compiled through datetime_format.
my @RESOURCE_DATE_FORMATS =
  qw(iso8601 rfc3339_millis epoch_seconds epoch_milliseconds);
my %RESOURCE_DATE_FORMAT = map { ( $_ => 1 ) } @RESOURCE_DATE_FORMATS;
sub resource_date_formats ($class) { return [@RESOURCE_DATE_FORMATS]; }

sub new ( $class, @args ) {
    my $self = $class->SUPER::new(@args);
    Selecto::Error->throw( 'invalid_api_handler',
        'bounded_results must be a trusted boolean' )
      unless defined( $self->bounded_results )
      && !ref( $self->bounded_results )
      && $self->bounded_results =~ /\A[01]\z/;
    Selecto::Error->throw( 'invalid_api_handler',
        'limits must be a Selecto::Limits' )
      unless blessed( $self->limits ) && $self->limits->isa('Selecto::Limits');
    Selecto::Error->throw( 'invalid_api_handler',
        'collection_json_budget must be positive' )
      if defined( $self->collection_json_budget )
      && ( ref( $self->collection_json_budget )
        || $self->collection_json_budget !~ /\A[1-9][0-9]{0,8}\z/ );
    for my $name (
        qw(filter_groups aggregate_selections explorer_extensions collection_parent_lookahead)
      )
    {
        Selecto::Error->throw( 'invalid_api_handler',
            "$name must be a trusted boolean" )
          unless defined( $self->$name )
          && !ref( $self->$name )
          && $self->$name =~ /\A[01]\z/;
    }
    for my $name (
        qw(
        max_fields max_filters max_filter_values max_orders max_segments
        max_limit max_offset default_limit max_write_count max_filter_depth
        )
      )
    {
        my $value = $self->$name;
        Selecto::Error->throw( 'invalid_api_handler',
            "$name must be a non-negative integer",
        ) unless defined($value) && !ref($value) && "$value" =~ /\A\d+\z/;
        $self->$name( 0 + $value );
    }
    Selecto::Error->throw( 'invalid_api_handler',
        'default_limit cannot exceed max_limit',
    ) if $self->default_limit > $self->max_limit;
    Selecto::Error->throw( 'invalid_api_handler',
        'max_write_count must be positive',
    ) if $self->max_write_count < 1;
    Selecto::Error->throw( 'invalid_api_handler',
        'versioner must be a callback' )
      if defined( $self->versioner ) && ref( $self->versioner ) ne 'CODE';
    Selecto::Error->throw( 'invalid_api_handler',
        'choice_membership_resolver must be a callback' )
      if defined( $self->choice_membership_resolver )
      && ref( $self->choice_membership_resolver ) ne 'CODE';
    Selecto::Error->throw( 'invalid_api_handler',
        'today must be a trusted ISO date or timestamp' )
      if defined( $self->today )
      && ( Selecto::AsOf->is_token( $self->today )
        || !eval { Selecto::AsOf->validate( $self->today ); 1 } );
    for my $zone ( $self->default_timezone ) {
        Selecto::Error->throw( 'invalid_api_handler',
            'default_timezone must be an IANA timezone name' )
          if defined($zone)
          && ( ref($zone) || !DateTime::TimeZone->is_valid_name($zone) );
    }
    if ( defined $self->explorer_timezone ) {
        require DateTime::TimeZone;
        Selecto::Error->throw( 'invalid_api_handler',
            'explorer_timezone must be an IANA timezone name' )
          if ref( $self->explorer_timezone )
          || !DateTime::TimeZone->is_valid_name( $self->explorer_timezone );
    }
    Selecto::Error->throw( 'invalid_api_handler',
        'retry_key_table must be a valid SQL table identifier' )
      if defined( $self->retry_key_table )
      && ( ref( $self->retry_key_table )
        || $self->retry_key_table !~ /\A[A-Za-z_][A-Za-z0-9_]*\z/ );
    $self->max_filter_values( $self->limits->get('max_filter_values') )
      if $self->max_filter_values > $self->limits->get('max_filter_values');
    $self->max_fields( $self->limits->get('max_fields') )
      if $self->max_fields > $self->limits->get('max_fields');
    $self->limits(
        $self->limits->tightened(
            max_filter_values => $self->max_filter_values,
            max_fields        => $self->max_fields,
        )
    );
    return $self;
}

sub _retry_key_actor ($engine) {
    for my $src ( $engine->{context}, $engine->{write_context} ) {
        next unless ref($src) eq 'HASH';
        for my $k (qw(actor user user_id sub principal)) {
            return "$src->{$k}"
              if defined( $src->{$k} ) && !ref( $src->{$k} ) && length("$src->{$k}");
        }
    }
    return;
}

sub _retry_key_pks_from_result ( $engine, $command, $result, $body ) {
    my $domain = $engine->domain;
    my $pks    = $domain->primary_keys;
    return [] unless ref($pks) eq 'ARRAY' && @$pks;
    my $op = $command->operation;
    return [] if $op eq 'delete';
    my @tuples;
    my $vals   = $result && $result->can('values') ? ( $result->values // {} ) : {};
    my $assign = $command->assignments // {};
    my $scopes = $domain->can('scopes') ? ( $domain->scopes // {} ) : {};
    my %col_to_scope = map { ( $scopes->{$_} => $_ ) } keys %$scopes;
    my @t;
    for my $pk (@$pks) {
        my $v =
            defined( $vals->{$pk} )   ? $vals->{$pk}
          : defined( $assign->{$pk} ) ? $assign->{$pk}
          : (
              defined( $col_to_scope{$pk} )
                && defined( ( $engine->scope // {} )->{ $col_to_scope{$pk} } )
              ? $engine->scope->{ $col_to_scope{$pk} }
              : undef
          );
        if (   blessed($v)
            && $v->isa('Selecto::Write::Expression')
            && $v->kind eq 'literal' )
        {
            $v = $v->arguments->[0];
        }
        push @t, $v if defined($v) && ( !ref($v) || JSON::PP::is_bool($v) );
    }
    push @tuples, \@t if @t == @$pks;
    if ( !@tuples && $op eq 'update' && defined( $command->predicate ) ) {
        my $pred = Selecto::QueryEnforcement::combine(
            $command->predicate,
            $command->scope_predicate,
        );
        my $q = Selecto::Query->new->select(@$pks)->where($pred);
        my $rows = eval {
            local $Selecto::Domain::V3::QueryGuard::INTERNAL = 1;
            $engine->all($q)->{rows};
        };
        @tuples = @$rows if ref($rows) eq 'ARRAY';
    }
    return \@tuples;
}

sub write ( $self, $engine, $body, $params = {} ) {
    my $retry_key;
    if ( ref($body) eq 'HASH' && exists $body->{retry_key} ) {
        my $rk = $body->{retry_key};
        Selecto::Error->throw(
            'invalid_api_write',
            'retry_key must be 16 to 128 characters of A-Z, a-z, 0-9, -, _, ., ~ or :',
            { member => 'retry_key' }
          )
          unless defined($rk)
          && !ref($rk)
          && "$rk" =~ /\A[A-Za-z0-9\-_.~:]{16,128}\z/;
        Selecto::Error->throw(
            'unsupported_feature',
            'retry_key is not configured on this host',
            { feature => 'retry_key' }
        ) unless defined $self->retry_key_table;
        $retry_key = "$rk";
    }
    my $execute_body = sub {
        my $command = $self->write_command( $engine, $body, $params );
        my $eng     = $self->_engine_with_limits($engine);

        # A nested write answers as a scalar write of its root row. The root of a
        # child-only update is located, not written, and still counts as the one
        # row the request changed.
        my $graph = blessed($command) && $command->isa('Selecto::Write::Graph');
        my $orig_ret =
          !$graph && ref( $command->metadata->{returning} ) eq 'ARRAY'
          ? [ @{ $command->metadata->{returning} } ]
          : undef;
        my @injected_pks;
        my $exec_cmd = $command;
        if (   defined($retry_key)
            && !$graph
            && ( $command->operation eq 'insert' || $command->operation eq 'upsert' )
            && ( $eng->adapter->write_capabilities // {} )->{returning} )
        {
            my %has_ret = $orig_ret ? map { ( $_ => 1 ) } @$orig_ret : ();
            for my $pk ( @{ $eng->domain->primary_keys } ) {
                push @injected_pks, $pk unless $has_ret{$pk};
            }
            if (@injected_pks) {
                $exec_cmd = $command->with_metadata(
                    {
                        %{ $command->metadata // {} },
                        returning => [ @{ $orig_ret // [] }, @injected_pks ],
                    }
                );
            }
        }

        my $upsert_existed;
        if (   !$graph
            && $command->operation eq 'upsert'
            && $eng->domain->schema_version == 3
            && $eng->adapter->can('dbh')
            && $eng->adapter->dbh )
        {
            my $cp = $eng->_upsert_conflict_predicate($command);
            if ( defined $cp ) {
                my $pks = $eng->domain->primary_keys;
                my $q   = Selecto::Query->new->select( $pks->[0] )->where($cp);
                my $r   = eval {
                    local $Selecto::Domain::V3::QueryGuard::INTERNAL = 1;
                    $eng->all($q)->{rows};
                };
                $upsert_existed = ( ref($r) eq 'ARRAY' && @$r ) ? 1 : 0;
            }
        }

        my $pre_update_pks;
        if (   defined($retry_key)
            && !$graph
            && $command->operation eq 'update'
            && defined( $command->predicate ) )
        {
            my $pks = $eng->domain->primary_keys;
            if ( ref($pks) eq 'ARRAY' && @$pks ) {
                my $pred = Selecto::QueryEnforcement::combine(
                    $command->predicate,
                    $command->scope_predicate,
                );
                my $q = Selecto::Query->new->select(@$pks)->where($pred);
                my $rows = eval {
                    local $Selecto::Domain::V3::QueryGuard::INTERNAL = 1;
                    $eng->all($q)->{rows};
                };
                $pre_update_pks = $rows if ref($rows) eq 'ARRAY' && @$rows;
            }
        }

        my $result;
        my $ok = eval {
            $result =
                $graph
              ? $eng->execute_graph($exec_cmd)->root
              : $eng->execute_write($exec_cmd);
            1;
        };
        die _nested_rule_refusal(
            _constraint_refusal( $@, $eng->domain, $graph ? $command : undef ),
            $eng->domain, $graph ? $command : undef )
          unless $ok;

        my $row_pks =
            defined($retry_key)
          ? (
                $pre_update_pks
                ? $pre_update_pks
                : _retry_key_pks_from_result( $eng, $graph ? $command->nodes->[0]{command} : $command, $result, $body )
            )
          : [];

        if ( @injected_pks && $result && $result->can('values') ) {
            my %clean_vals = %{ $result->values // {} };
            delete @clean_vals{@injected_pks};
            $result = Selecto::Write::Result->new(
                operation     => $result->operation,
                affected_rows => $result->affected_rows,
                values        => ( $orig_ret && @$orig_ret ? \%clean_vals : {} ),
                metadata      => $result->metadata,
            );
        }

        my $hash =
            $graph && $command->nodes->[0]{command}->operation eq 'update'
          ? { operation => 'update', affected_rows => 1 }
          : $result->to_hash;
        if ( $result && $result->{_selecto_row_left} && $orig_ret && @$orig_ret ) {
            $hash->{values} = undef;
            $hash->{rows}   = [];
        }
        if ( defined $upsert_existed ) {
            $hash->{created} = $upsert_existed ? JSON::PP::false : JSON::PP::true;
        }
        my $bound = Selecto::API::ResponsePolicy->bind_limits(
            $hash,
            $self->limits->intersect( $eng->limits )
        );
        return wantarray ? ( $bound, $row_pks ) : $bound;
    };
    return scalar $execute_body->() unless defined $retry_key;
    return $self->_write_with_retry_key( $engine, $body, $params, $retry_key,
        $execute_body );
}

sub _write_with_retry_key ( $self, $engine, $body, $params, $retry_key, $execute_body ) {
    my $adapter = $engine->adapter;
    my $dbh     = $adapter->can('dbh') ? $adapter->dbh : undef;
    Selecto::Error->throw( 'unsupported_feature',
        'retry_key requires a transactional SQL adapter' )
      unless defined $dbh;
    require Digest::SHA;
    require Selecto::CanonicalJSON;
    my %req_copy = %$body;
    delete $req_copy{retry_key};
    my $actor = _retry_key_actor($engine);
    my $scope_key = Selecto::CanonicalJSON->encode_utf8(
        {
            domain => $engine->domain->name,
            scope  => $engine->scope // {},
            ( defined($actor) ? ( actor => $actor ) : () ),
        }
    );
    my $route =
      ref($params) eq 'HASH' && defined( $params->{_route} )
      ? "$params->{_route}"
      : 'write';
    my $if_match =
      ref($params) eq 'HASH' && exists( $params->{if_match} )
      ? $params->{if_match}
      : undef;
    my $req_hash = Digest::SHA::sha256_hex(
        Selecto::CanonicalJSON->encode_utf8(
            {
                route => $route,
                body  => \%req_copy,
                ( defined($if_match) ? ( if_match => $if_match ) : () ),
            }
        )
    );
    my $tbl = $adapter->_sql_name( $self->retry_key_table );
    return $engine->transaction(
        sub {
            my $p1 = $adapter->placeholder(1);
            my $p2 = $adapter->placeholder(2);
            my $p3 = $adapter->placeholder(3);
            my $p4 = $adapter->placeholder(4);

            # Serialize concurrent requests sharing (scope_key, retry_key) on PostgreSQL
            if ( $adapter->name eq 'postgresql' ) {
                my $lock_bytes = Digest::SHA::sha256( $scope_key . "\0" . $retry_key );
                my ( $k1, $k2 ) = unpack( 'l>l>', $lock_bytes );
                my $lock_ok = eval {
                    $dbh->do( "SELECT pg_advisory_xact_lock($p1, $p2)", {}, $k1, $k2 );
                    1;
                };
                die $adapter->normalize_error($@) unless $lock_ok;
            }

            my ( $stored_hash, $stored_resp );
            my $sel_ok = eval {
                ( $stored_hash, $stored_resp ) = $dbh->selectrow_array(
                    "SELECT request_hash, response_json FROM $tbl WHERE scope_key = $p1 AND retry_key = $p2",
                    {}, $scope_key, $retry_key
                );
                1;
            };
            die $adapter->normalize_error($@) unless $sel_ok;

            if ( defined $stored_hash ) {
                Selecto::Error->throw(
                    'retry_key_reused',
                    'retry_key was already used with a different request',
                    { retry_key => $retry_key }
                ) unless "$stored_hash" eq $req_hash;
                my $rec = Cpanel::JSON::XS->new->decode($stored_resp);
                my %reply = (
                    %{ ref( $rec->{meta} ) eq 'HASH' ? $rec->{meta} : {} },
                    repeated => JSON::PP::true,
                );
                my $ret_cols = $rec->{returning};
                if ( ref($ret_cols) eq 'ARRAY' && @$ret_cols ) {
                    my $dom = $engine->domain;
                    my $all_visible = 1;
                    for my $c (@$ret_cols) {
                        if (   !$dom->field_is_public($c)
                            || defined( $dom->lacked_capability($c) )
                            || !Selecto::API::ColumnLimits::selectable(
                                $dom->_field_metadata_view($c) ) )
                        {
                            $all_visible = 0;
                            last;
                        }
                    }
                    if ($all_visible) {
                        if ( ( $reply{operation} // '' ) eq 'delete' ) {
                            $reply{rows}   = [];
                            $reply{values} = undef;
                        }
                        else {
                            my $pks     = $dom->primary_keys;
                            my $row_pks = $rec->{row_pks} // [];
                            my @live_rows;
                            if ( @$row_pks && ref($pks) eq 'ARRAY' && @$pks ) {
                                my $pred = Selecto::Engine::_pk_tuple_predicate( $pks, $row_pks );
                                my $q = Selecto::Query->new->select(@$ret_cols)->where($pred);
                                for my $pk (@$pks) {
                                    $q = $q->order_by( $pk, 'asc' );
                                }
                                my $res = $engine->all($q);
                                if ( ref($res) eq 'HASH' && ref( $res->{rows} ) eq 'ARRAY' ) {
                                    for my $r ( @{ $res->{rows} } ) {
                                        my %h = map { ( $ret_cols->[$_] => $r->[$_] ) } 0 .. $#$ret_cols;
                                        push @live_rows, \%h;
                                    }
                                }
                            }
                            $reply{rows}   = \@live_rows;
                            $reply{values} = @live_rows ? $live_rows[0] : undef;
                        }
                    }
                }
                return Selecto::API::ResponsePolicy->bind_limits(
                    \%reply,
                    $self->limits->intersect( $engine->limits )
                );
            }

            my ( $answer, $row_pks ) = $execute_body->();
            my %meta = %$answer;
            delete @meta{qw(rows values)};
            my $ret_cols =
              ref( $body->{returning} ) eq 'ARRAY' && @{ $body->{returning} }
              ? [ @{ $body->{returning} } ]
              : [];
            my $record = {
                meta      => \%meta,
                row_pks   => $row_pks // [],
                returning => $ret_cols,
            };
            my $resp_json = Cpanel::JSON::XS->new->canonical(1)->encode($record);
            my $ins_ok = eval {
                $dbh->do(
                    "INSERT INTO $tbl (scope_key, retry_key, request_hash, response_json) VALUES ($p1, $p2, $p3, $p4)",
                    {}, $scope_key, $retry_key, $req_hash, $resp_json
                );
                1;
            };
            die $adapter->normalize_error($@) unless $ins_ok;
            return $answer;
        }
    );
}

# A broken database constraint names no table, relation or constraint, and
# a field only when it is a declared public field of the domain that owns
# the failing row: the root domain, or for a nested insert the child domain
# of the relationship the row was sent under. The owner is the domain whose
# table is the one the database reports, compared whole: a domain's table
# is a plain name, never schema-qualified, so the schema it resolves to on
# the connection's search_path is not known here and the reported schema
# cannot be checked. When the database does not say which table failed (a
# unique key on SQLite, MySQL, MariaDB or DuckDB), a name is published only
# if every domain the request wrote declares it public. A name a domain does
# not declare is never published. The code is the adapter's
# (database_check_violation and the others).
my %CONSTRAINT_KIND = (
    database_check_violation       => 'check',
    database_unique_violation      => 'unique',
    database_not_null_violation    => 'not_null',
    database_foreign_key_violation => 'foreign_key',
);

# A write that does not say to which table one of its keys leads. The caller can give the
# value, so the answer names the field, by the same rule.
sub _unknown_choice ($error) {
    return $error->code eq 'invalid_domain'
      && ( $error->details->{code} // '' ) eq 'foreign_key_condition_unknown';
}

sub _constraint_refusal ( $error, $domain, $graph ) {
    return $error
      unless blessed($error)
      && $error->isa('Selecto::Error')
      && ( $CONSTRAINT_KIND{ $error->code // '' } || _unknown_choice($error) );
    my $table = sub ($name) { defined($name) && !ref($name) ? "$name" : '' };

    # [table, declared-public check] for each domain the request writes.
    my @owners = (
        [
            $table->( $domain->table ),
            sub ($name) {
                exists( $domain->fields->{$name} )
                  && eval { $domain->field_is_public($name) } ? 1 : 0;
            }
        ]
    );
    if ( blessed($graph) && $graph->isa('Selecto::Write::Graph') ) {
        require Selecto::API::NestedInsert;
        my $admitted = Selecto::API::NestedInsert->admitted($domain);
        my %sent     = map {
            my $name =
              eval { $_->{command}->metadata->{nested_graph}{relationship} };
            defined($name) && !ref($name) ? ( $name => 1 ) : ()
        } @{ $graph->nodes };
        for my $name ( sort keys %sent ) {
            my $info   = $admitted->{$name} or next;
            my $source = $info->{child}{source} // {};
            push @owners, [
                $table->( $source->{source_table} // $info->{child}{table} ),
                sub ($field) {
                    $info->{fields}{$field}
                      || $info->{public}{$field}
                      || $info->{identity_types}{$field} ? 1 : 0;
                }
            ];
        }
    }
    my $relation = $table->( $error->details->{relation} );
    my @judges   = map { $_->[1] }
      ( length $relation ? grep { $_->[0] eq $relation } @owners : @owners );
    my $visible = sub ($name) {
        return 0 unless defined($name) && !ref($name) && @judges;
        return ( grep { !$_->("$name") } @judges ) ? 0 : 1;
    };
    my $code    = $error->code;
    my $details = $error->details;
    if ( _unknown_choice($error) ) {
        my $shown = $visible->( $details->{missing} );
        return Selecto::Error->new(
            code    => $code,
            message => $shown
            ? "Field $details->{missing} must be given as a value."
            : 'A field that this write needs has no known value.',
            details => { $shown ? ( field => "$details->{missing}" ) : () },
        );
    }
    my %public_details = ( constraint => $CONSTRAINT_KIND{$code} );
    my $field          = $details->{field};
    $field = undef unless $visible->($field);
    $public_details{field} = "$field" if defined $field;
    my $fields = $details->{fields};
    $public_details{fields} = [ map { "$_" } @$fields ]
      if ref($fields) eq 'ARRAY'
      && @$fields
      && !grep { !$visible->($_) } @$fields;
    my %message = (
        database_check_violation =>
          'A database validation constraint was not satisfied.',
        database_unique_violation =>
          'A value conflicts with an existing record.',
        database_not_null_violation => defined($field)
        ? "Required field $field was not provided."
        : 'A required database field was not provided.',
        database_foreign_key_violation =>
          'A referenced record does not exist or is not available.',
    );
    return Selecto::Error->new(
        code    => $code,
        message => $message{$code},
        details => \%public_details,
    );
}

# The core governs every row of a nested insert through its stored-rule
# path, which refuses a field its rules or collection checks read that it
# cannot read back exactly (a declared type other than integer, decimal,
# string, text, boolean or date; a physical type that is not the plain
# counterpart; a value it would not convert), and a table with triggers.
# Such a refusal keeps its code (required_data_rule_pending) and gains the
# issue nested_rule_storage_unsupported, the relationship (field) and row
# (index) it is about (none for the root row), and the declared public
# fields of that row's domain that caused it (fields), when known.
sub _nested_rule_refusal ( $error, $domain, $graph ) {
    return $error
      unless $graph
      && blessed($error)
      && $error->isa('Selecto::Error')
      && ( $error->code // '' ) eq 'required_data_rule_pending';
    my $details = $error->details // {};
    my %public  = ( issue => 'nested_rule_storage_unsupported' );
    my $node    = $details->{graph_node};
    my $nodes   = $graph->nodes;
    my $kind    = $nodes->[0]{command}->operation;
    my $visible = sub ($name) {
        exists( $domain->fields->{$name} )
          && eval { $domain->field_is_public($name) } ? 1 : 0;
    };
    if ( defined($node) && !ref($node) && $node =~ /\Anested:(.*)\z/s ) {
        my $path = eval { JSON::PP->new->decode($1) };
        if (   ref($path) eq 'ARRAY'
            && @$path == 3
            && defined( $path->[1] )
            && !ref( $path->[1] ) )
        {
            require Selecto::API::NestedInsert;
            my $info =
              Selecto::API::NestedInsert->admitted($domain)->{ $path->[1] };
            if ($info) {
                $public{field} = "$path->[1]";
                $public{index} = 0 + $path->[2]
                  if defined( $path->[2] ) && "$path->[2]" =~ /\A[0-9]+\z/;

                # A delta counts its rows within each operation.
                if ( $kind eq 'update' ) {
                    my %count;
                    for my $sent (@$nodes) {
                        my $lowered =
                          $sent->{command}->metadata->{nested_graph} // {};
                        next
                          if ( $lowered->{relationship} // '' ) ne $path->[1];
                        my $operation = $lowered->{semantic_operation};
                        my $index     = $count{$operation}++;
                        next if $sent->{id} ne $node;
                        @public{qw(operation index)} = ( $operation, $index );
                    }
                }
                $visible = sub ($name) {
                    $info->{fields}{$name} || $info->{public}{$name} ? 1 : 0;
                };
            }
            else {
                $visible = sub ($name) { 0 }
            }
        }
        else {
            $visible = sub ($name) { 0 }
        }
    }
    elsif ( !defined($node) ) {
        $visible = sub ($name) { 0 }
    }
    my $fields = $details->{rule_storage_fields};
    if ( ref($fields) eq 'ARRAY' ) {
        my @shown = grep { defined($_) && !ref($_) && $visible->($_) } @$fields;
        $public{fields} = [ map { "$_" } @shown ] if @shown;
    }
    return Selecto::Error->new(
        code    => 'required_data_rule_pending',
        message => defined( $public{field} )
        ? "a $public{field} row cannot be governed on this storage"
        : ( defined($node) && $node eq 'root' )
        ? 'the root row cannot be governed on this storage'
        : "a row of this $kind cannot be governed on this storage",
        details => \%public,
    );
}

sub write_command ( $self, $engine, $body, $params = {} ) {
    Selecto::Error->throw( 'invalid_api_host',
        'API write handler requires a Selecto engine',
    ) unless blessed($engine) && $engine->isa('Selecto::Engine');
    $self   = $self->_for_engine($engine);
    $engine = $self->_engine_with_limits($engine);
    _write_object( $body, 'write body' );
    $self->_admit_body( $body, 'invalid_api_write' );
    _write_reject_unknown(
        $body,
        [
            qw(
              operation assignments filters expected_count returning
              conflict_target upsert_update_fields row_revision retry_key
            )
        ],
        'write body'
    );

    my $operation =
      lc _write_required_string( $body->{operation}, 'write operation' );
    Selecto::Error->throw(
        'invalid_api_write',
        'write operation must be insert, update, upsert, or delete',
        { operation => $operation },
    ) unless $operation =~ /\A(?:insert|update|upsert|delete)\z/;

    my $domain = $engine->domain;
    my $writes = $domain->writes;
    require Selecto::Write::HostFields;
    for my $field ( keys %{ $writes->{host_bound_fields} // {} } ) {
        Selecto::Error->throw(
            'host_bound_field',
            'a host-bound field cannot be assigned by a command',
            { field => $field }
          )
          if ref( $body->{assignments} ) eq 'HASH'
          && exists $body->{assignments}{$field};
    }
    my $operation_spec =
      ref( $writes->{operations} ) eq 'HASH'
      ? $writes->{operations}{$operation}
      : undef;
    Selecto::Error->throw( 'write_operation_not_enabled',
        "operation $operation is not published by the API write contract",
    ) unless ref($operation_spec) eq 'HASH' && $operation_spec->{enabled};

    # A read-only source refuses every write, before any SQL.
    Selecto::Error->throw( 'invalid_api_write', 'Domain source is read-only.' )
      if $domain->source_readonly;

    my $assignments = $body->{assignments} // {};
    _write_object( $assignments, 'assignments' );

    # Owned child rows, keyed by an admitted relationship's name. Any other
    # name that is not a root field stays an unknown field below.
    require Selecto::API::NestedInsert;
    my $admitted = Selecto::API::NestedInsert->admitted($domain);
    my @nested   = sort grep { exists $admitted->{$_} } keys %$assignments;
    my ( $nested_rows, $nested_deltas );
    if (@nested) {
        my @unwritable =
          $operation eq 'insert'
          ? ()
          : grep { $operation ne 'update' || !$admitted->{$_}{admits_delta} }
          @nested;
        Selecto::Error->throw(
            'invalid_api_write',
            ( grep { $admitted->{$_}{admits_delta} } @unwritable )
            ? "relationships cannot be written by $operation"
            : 'relationships can be written only by insert',
            { issue => 'nested_operation_not_insert', fields => \@unwritable },
        ) if @unwritable;
        my %request = (
            engine   => $engine,
            body     => $body,
            params   => $params,
            admitted => $admitted,
            keys     => \@nested,
        );
        if ( $operation eq 'insert' ) {
            $nested_rows = Selecto::API::NestedInsert->admit(%request);
        }
        else {
            $nested_deltas = Selecto::API::NestedInsert->admit_delta(%request);
        }
        my %nested = map { ( $_ => 1 ) } @nested;
        $assignments = {
            map { ( $_ => $assignments->{$_} ) } grep { !$nested{$_} }
              keys %$assignments
        };
    }

    # An update of child rows alone changes no root field: its root row is
    # only located and checked.
    my $anchored = $nested_deltas && !keys %$assignments;
    if ( $operation ne 'delete' && !$anchored ) {
        my $write_scope = $domain->_write_limit_scope;
        my $trusted_tenant =
          defined( $engine->scope->{tenant} )
          ? ( $domain->tenant_field
              // ( $write_scope ? $write_scope->{field} : undef ) )
          : undef;
        my $field_specs =
          ref( $writes->{fields} ) eq 'HASH' ? $writes->{fields} : {};
        my @missing = sort grep {
            my $spec = $field_specs->{$_};
            ( !defined($trusted_tenant) || $_ ne $trusted_tenant )
              && !exists( $writes->{host_bound_fields}{$_} )
              && ref($spec) eq 'HASH'
              && !( ( $operation eq 'insert' || $operation eq 'upsert' )
                  && exists( $spec->{default} )
                  && defined( $spec->{default} ) )
              && Selecto::Write::Policy->required_for( $spec, $operation )
              && _required_write_value_missing( $assignments, $_ )
        } keys %$field_specs;
        Selecto::Error->throw(
            'missing_required_write_fields',
            "$operation is missing required fields: " . join( ', ', @missing ),
            {
                operation      => $operation,
                fields         => \@missing,
                missing_fields => \@missing
            },
        ) if @missing;
    }
    Selecto::Error->throw( 'invalid_api_write',
        "$operation requires at least one assignment",
    ) if $operation ne 'delete' && !$anchored && !keys %$assignments;
    Selecto::Error->throw( 'invalid_api_write',
        'delete does not accept assignments',
    ) if $operation eq 'delete' && keys %$assignments;
    my %normalized_assignments = map {
        my $field = "$_";
        Selecto::Error->throw(
            'invalid_api_write',
            'write assignments must use root domain fields',
            { field => $field },
        ) if $field =~ /\./;
        my $definition = _writable_field_definition( $domain, $field );
        (
            $field => _write_assignment_value(
                $assignments->{$field},
                $field, $definition,
            )
        );
    } keys %$assignments;

    my @filters = $self->_write_filters( $domain, $body->{filters} // [] );
    if ( $operation eq 'update' || $operation eq 'delete' ) {
        Selecto::Error->throw( 'invalid_api_write',
            "$operation requires at least one explicit filter",
        ) unless @filters;
        unless ( $operation_spec->{bulk} ) {
            my $key      = $domain->primary_key;
            my $targeted = defined($key) && grep {
                     ref($_) eq 'HASH'
                  && ( $_->{field} // '' ) eq $key
                  && lc( $_->{op} // '' ) eq 'eq'
                  && defined( $_->{value} )
                  && !ref( $_->{value} )
            } @{ $body->{filters} // [] };
            Selecto::Error->throw( 'invalid_api_write',
                'non-bulk writes require a concrete primary-key equality target'
            ) unless $targeted;
        }
    }
    elsif (@filters) {
        Selecto::Error->throw( 'invalid_api_write',
            "$operation does not accept filters",
        );
    }
    my $predicate =
        @filters == 1 ? $filters[0]
      : @filters      ? Selecto::Expression->all( \@filters )
      :                 undef;

    my $expected_count =
      exists( $body->{expected_count} )
      ? _write_bounded_integer( $body->{expected_count},
        'expected_count', 1, $self->max_write_count, )
      : 1;
    Selecto::Error->throw(
        'invalid_api_write',
        'this write operation does not permit bulk changes',
        { expected_count => $expected_count },
    ) if $expected_count > 1 && !$operation_spec->{bulk};
    Selecto::Error->throw( 'invalid_api_write',
        'insert and upsert expect exactly one affected row',
      )
      if ( $operation eq 'insert' || $operation eq 'upsert' )
      && $expected_count != 1;

    # The operation's authored expected_cardinality grant bounds every public
    # request count. An omitted grant permits exactly one row: bulk is a
    # separate prerequisite for counts above one and never widens the grant.
    Selecto::Error->throw(
        'invalid_api_write',
        'expected_count exceeds the operation cardinality grant',
        { expected_count => $expected_count },
    ) unless _api_count_granted( $operation_spec, $expected_count );

    my %metadata;
    $metadata{row_revision} = $body->{row_revision}
      if exists $body->{row_revision};
    _write_object( $params, 'write request parameters' );
    if ( exists $params->{if_match} ) {
        Selecto::Error->throw( 'if_match_not_supported',
'If-Match requires ETags derived from row_revision and an update or delete'
          )
          unless $self->_row_versioned($domain)
          && $operation =~ /\A(?:update|delete)\z/;
        my $tag = $params->{if_match};
        Selecto::Error->throw( 'invalid_if_match',
            'If-Match requires one strong quoted revision tag' )
          unless defined($tag)
          && !ref($tag)
          && $tag =~ /\A[\t ]*"([\x21\x23-\x7e]+)"[\t ]*\z/;
        my $token = $1;
        Selecto::Error->throw( 'row_revision_mismatch',
            'If-Match and row_revision must agree' )
          if exists( $body->{row_revision} )
          && (!defined( $body->{row_revision} )
            || ref( $body->{row_revision} )
            || "$body->{row_revision}" ne $token );
        $metadata{row_revision} = $token;
    }
    for my $key (qw(returning conflict_target upsert_update_fields)) {
        next unless exists $body->{$key};
        my @fields =
          _write_string_array( $body->{$key}, $key, $self->max_fields,
            $key eq 'returning' ? 0 : 1,
          );
        for my $field (@fields) {
            Selecto::Error->throw(
                'invalid_api_write',
                "$key must use root domain fields",
                { field => $field },
            ) if $field =~ /\./;
            _public_field_definition( $domain, $field );

            # An answer returns the values that a query may return.
            Selecto::Error->throw(
                'invalid_field',
                'Field is unavailable.',
                { field => $field }
              )
              if $key eq 'returning'
              && !Selecto::API::ColumnLimits::selectable(
                $domain->_field_metadata_view($field) );
        }
        $metadata{$key} = \@fields;
    }

    # Returning is granted only by the operation's authored returning policy;
    # an omitted grant returns no fields, whatever the field publication says.
    if ( my @ungranted =
        _api_returning_ungranted( $operation_spec, $metadata{returning} // [] )
      )
    {
        Selecto::Error->throw(
            'invalid_api_write',
            'returning fields exceed the operation returning grant',
            { fields => \@ungranted },
        );
    }
    if ( $operation eq 'upsert' ) {
        if ( $domain->schema_version == 3 ) {
            Selecto::Error->throw(
                'invalid_api_write',
                'upsert does not accept row_revision',
                { member => 'row_revision' }
            ) if exists( $body->{row_revision} ) || exists( $params->{if_match} );
            Selecto::Error->throw(
                'invalid_api_write',
                'upsert requires conflict_target',
                { member => 'conflict_target' }
            ) unless @{ $metadata{conflict_target} // [] };

            # Domain v3 allows callers to omit scope columns (such as tenant_id)
            # from conflict_target; prepend declared scope columns to match DB key.
            my $scopes = $domain->can('scopes') ? ( $domain->scopes // {} ) : {};
            my @scope_cols = sort values %$scopes;
            my @ct = @{ $metadata{conflict_target} };
            my %ct_set = map { ( $_ => 1 ) } @ct;
            my @full_ct = ( ( grep { !$ct_set{$_} } @scope_cols ), @ct );

            $engine->required_write_guard( $operation,
                _conflict_target => \@full_ct );

            my $declared_targets = $operation_spec->{conflict_targets};
            my $matched_target;
            if ( ref($declared_targets) eq 'ARRAY' && @$declared_targets ) {
                my $ct_key      = join( "\0", sort @ct );
                my $full_ct_key = join( "\0", sort @full_ct );
                my $matched     = 0;
                for my $dt (@$declared_targets) {
                    next unless ref($dt) eq 'ARRAY';
                    my $dk = join( "\0", sort @$dt );
                    if ( $dk eq $full_ct_key ) {
                        $matched        = 1;
                        $matched_target = [ @$dt ];
                        last;
                    }
                    elsif ( $dk eq $ct_key ) {
                        $matched = 1;
                    }
                }
                Selecto::Error->throw(
                    'invalid_api_write',
                    'conflict_target is not declared by the domain',
                    { conflict_target => \@ct }
                ) unless $matched;
            }
            $metadata{conflict_target} = $matched_target // \@full_ct;

            if ( !exists $body->{upsert_update_fields} ) {
                my %full_ct_set = map { ( $_ => 1 ) } @{ $metadata{conflict_target} };
                my %pk_set      = map { ( $_ => 1 ) } @{ $domain->primary_keys };
                my %scope_set   = map { ( $_ => 1 ) } @scope_cols;
                my $fspecs      = $writes->{fields} // {};
                my @auto_uuf = sort grep {
                    !$full_ct_set{$_}
                      && !$pk_set{$_}
                      && !$scope_set{$_}
                      && ref( $fspecs->{$_} ) eq 'HASH'
                      && $fspecs->{$_}{updatable}
                      && !$fspecs->{$_}{immutable}
                      && !$fspecs->{$_}{write_once}
                } keys %normalized_assignments;
                $metadata{upsert_update_fields} = \@auto_uuf;
            }
        }
        else {
            Selecto::Error->throw( 'invalid_api_write',
                'upsert requires conflict_target and upsert_update_fields',
              )
              unless @{ $metadata{conflict_target}  // [] }
              && @{ $metadata{upsert_update_fields} // [] };
        }
    }
    elsif (exists( $metadata{conflict_target} )
        || exists( $metadata{upsert_update_fields} ) )
    {
        Selecto::Error->throw(
            'invalid_api_write',
'conflict_target and upsert_update_fields are only valid for upsert',
        );
    }

    # The engine guards every write with the domain's required predicate
    # (Selecto::Engine::required_write_guard): it refuses upserts and domains
    # whose predicate reaches into an association, and ANDs the predicate
    # into the command when it is governed. Checking here only reports those
    # refusals before the tenant boundary; the command stays unguarded so the
    # predicate is applied exactly once, by the engine.
    # Tenant upserts go through an engine tenant and writes.scope.tenant.
    $engine->required_write_guard( $operation,
        _conflict_target => $metadata{conflict_target} );
    $engine->assert_tenant_boundary( access => 'write' );
    my $command = Selecto::Write::Command->new(
        operation      => $operation,
        relation       => $domain->table,
        assignments    => \%normalized_assignments,
        predicate      => $predicate,
        expected_count => $expected_count,
        metadata       => \%metadata,
    );

    # A required relationship that is left out answers as one sent with too
    # few items, after every root check.
    if ( $operation eq 'insert' ) {
        for my $name ( sort keys %$admitted ) {
            next
              if ( $nested_rows && $nested_rows->{$name} )
              || !$admitted->{$name}{admits_insert}
              || !$admitted->{$name}{min_items};
            Selecto::API::NestedInsert::_fail(
                'nested_items_below_minimum',
                "relationship $name needs at least "
                  . "$admitted->{$name}{min_items} items",
                field   => $name,
                minimum => $admitted->{$name}{min_items}
            );
        }
    }

    # Validate public construction through the same contract as direct/action
    # writes, run INPUT rules, and stamp pending stored-stage rules.
    unless ( $nested_rows || $nested_deltas ) {
        my $prepared = eval { $engine->_prepare_write_command($command) };
        die _constraint_refusal( $@, $domain, undef ) unless $prepared;
        $self->_check_choices( $engine, $prepared, $body->{filters} );
        return $prepared;
    }
    my @resolver =
      defined( $self->choice_membership_resolver )
      ? ( choice_membership_resolver => $self->choice_membership_resolver )
      : ();

    if ($nested_deltas) {
        Selecto::API::NestedInsert->check_references(
            engine   => $engine,
            domain   => $domain,
            admitted => $admitted,
            root     => \%normalized_assignments,
            rows     => {
                map {
                    my $delta    = $nested_deltas->{$_};
                    my $identity = $admitted->{$_}{identity_types};

                    # An update's identity names its row; it assigns nothing.
                    my @changes = map {
                        my $row = $_;
                        +{
                            map  { ( $_ => $row->{$_} ) }
                            grep { !exists $identity->{$_} } keys %$row
                        };
                    } @{ $delta->{update} };
                    ( $_ => [ @{ $delta->{create} }, @changes ] )
                } keys %$nested_deltas
            },
        );

        # The root command above and every child row become one graph that
        # the engine governs and runs in one transaction. A root without
        # assignments is a read anchor.
        require Selecto::Write::NestedGraph;
        my $graph = Selecto::Write::NestedGraph->compile_delta(
            $domain->as_contract, $command, $nested_deltas,
            @resolver,
            context         => _nested_context($engine),
            storage_backend => $engine->adapter->name
        )->{command};
        $self->_check_choices( $engine, $command, $body->{filters} );
        return $graph;
    }

    # A nested insert: the root keeps every check above, then the core nested
    # write compiles root and children into one graph that the engine governs
    # and runs in one transaction (Selecto::Write::NestedGraph).
    Selecto::API::NestedInsert->check_references(
        engine   => $engine,
        domain   => $domain,
        admitted => $admitted,
        root     => \%normalized_assignments,
        rows     => $nested_rows,
    );
    require Selecto::Write::Operation;
    my $nested_operation =
      Selecto::Write::Operation->new( $domain->as_contract )
      ->insert( { %normalized_assignments, %$nested_rows } );

    # A nested insert takes no returning (refused above); a portable
    # operation would otherwise default to the domain's grant.
    $nested_operation = $nested_operation->returning('none');
    return $nested_operation->compile(
        @resolver,
        context         => _nested_context($engine),
        storage_backend => $engine->adapter->name
    )->{command};
}

# The context of a nested write. A second tenant column that a required condition
# of the host gives stands beside the filters of its context.
sub _nested_context ($engine) {
    my $context = $engine->write_context;
    my $scope   = $engine->domain->_write_limit_scope;
    my $field   = $engine->domain->tenant_field;
    if ( $scope && defined($field) && $scope->{field} ne $field ) {
        my $pins = $engine->_tenant_pins( $scope->{field} );
        push @{ $context->{required_filters} }, [ $scope->{field}, 'in', $pins ]
          if $pins && @$pins;
    }
    return $context;
}

# Asks the host about each value for a field with a choice source.
sub _check_choices ( $self, $engine, $command, $filters ) {
    return if $command->operation eq 'delete';
    my $contract = $engine->domain->_contract_view // {};
    my %values   = %{ $command->assignments };
    require Selecto::Write::PortableCommand;
    my $fields =
      Selecto::Write::PortableCommand::_choice_fields( $contract, \%values );
    return unless @$fields;
    my %choice = map { ( $_ => 1 ) } @$fields;
    for my $field ( keys %values ) {
        my $value = $values{$field};
        next
          unless blessed($value) && $value->isa('Selecto::Write::Expression');
        if ( $value->kind eq 'literal' ) {
            $values{$field} = $value->arguments->[0];
            next;
        }
        Selecto::Error->throw(
            'choice_membership_invalid',
            'a field with a choice source takes a plain value',
            { field => $field }
        ) if $choice{$field};
        delete $values{$field};
    }
    my $context = $engine->write_context;
    $context->{tenant_id} //= $engine->scope->{tenant};
    Selecto::Write::PortableCommand::_choices_now(
        $engine->domain->as_contract,
        $contract,
        \%values,
        $context,
        $self->choice_membership_resolver,
        $command->operation,
        [
            map  { [ $_->{field}, lc( $_->{op} // '' ), $_->{value} ] }
            grep { ref($_) eq 'HASH' && defined $_->{field} }
              @{ $filters // [] }
        ]
    );
    return;
}

# A copy of this handler that publishes aggregate versions through $versioner.
sub with_versioner ( $self, $versioner ) {
    Selecto::Error->throw( 'invalid_api_handler',
        'versioner must be a callback' )
      unless ref($versioner) eq 'CODE';
    return bless { %$self, versioner => $versioner }, ref($self);
}

sub _row_versioned ( $self, $domain ) {
    return !$self->versioner && !!$domain->_writes_view->{row_revision};
}

sub query ( $self, $engine, $body, %options ) {
    return $self->_query_operation( $engine, $body, %options )
      unless blessed($engine) && $engine->isa('Selecto::Engine');
    require Selecto::Write::Session;
    return Selecto::Write::Session->attempt( $engine,
        sub { $self->_query_operation( $engine, $body, %options ) } );
}

sub _query_operation ( $self, $engine, $body, %options ) {

    return $self->_query( $engine, $body, %options )
      unless ( $self->versioner
        || blessed($engine)
        && $engine->isa('Selecto::Engine')
        && $self->_row_versioned( $engine->domain ) )
      && ref($body) eq 'HASH'
      && ref( $body->{select} ) eq 'ARRAY'
      && grep { _is_version_selection($_) } @{ $body->{select} };

    # Replace hidden key placeholders with the host version or the revision
    # already read in this SELECT. The latter never needs a version lookup.
    Selecto::Error->throw( 'invalid_api_host',
        'API query handler requires a Selecto engine',
    ) unless blessed($engine) && $engine->isa('Selecto::Engine');
    my $key = $engine->domain->primary_key;
    Selecto::Error->throw( 'invalid_api_query',
        'aggregate_version requires a public primary key' )
      unless defined($key) && $engine->domain->field_is_public($key);
    my %reserved =
      map { ( $_ => 1 ) } map { _selection_name($_) } @{ $body->{select} };
    my ( @select, @versions );
    my $sequence = 0;
    for my $selection ( @{ $body->{select} } ) {
        unless ( _is_version_selection($selection) ) {
            push @select, $selection;
            next;
        }
        my $output = 'aggregate_version';
        if ( ref($selection) eq 'HASH' ) {
            my @unknown =
              sort grep { $_ ne 'field' && $_ ne 'alias' } keys %$selection;
            Selecto::Error->throw(
                'invalid_api_query',
                'aggregate_version selection accepts only field and alias',
                { fields => \@unknown }
            ) if @unknown;
            if ( exists $selection->{alias} ) {
                Selecto::Error->throw( 'invalid_api_query',
                    'aggregate_version alias is invalid' )
                  unless defined( $selection->{alias} )
                  && !ref( $selection->{alias} )
                  && "$selection->{alias}" =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
                $output = "$selection->{alias}";
            }
        }
        my $alias;
        do { $alias = '__selecto_version_' . ++$sequence }
          while $reserved{$alias};
        $reserved{$alias} = 1;
        push @select,   { field  => $key,    alias => $alias };
        push @versions, { output => $output, alias => $alias };
    }
    my $result = $self->_query(
        $engine,
        { %$body, select => \@select },
        %options,
        _host_columns => {
            %{ $options{_host_columns} // {} },
            map { ( $_->{alias} => 1 ) } @versions
        }
    );
    $self->_inject_versions( $engine, $result, \@versions );
    return $result;
}

# One resource by primary key: {id => ..., fields => [...] or 'a,b',
# date_format => ...}. Returns the primary key and the requested public scalar
# or to-one fields. Row-derived aggregate_version is automatic; a host
# versioner remains opt-in.
sub resource ( $self, $engine, $params ) {
    return $self->_resource_operation( $engine, $params )
      unless blessed($engine) && $engine->isa('Selecto::Engine');
    require Selecto::Write::Session;
    return Selecto::Write::Session->attempt( $engine,
        sub { $self->_resource_operation( $engine, $params ) } );
}

sub _resource_operation ( $self, $engine, $params ) {
    Selecto::Error->throw( 'invalid_api_host',
        'API resource handler requires a Selecto engine',
    ) unless blessed($engine) && $engine->isa('Selecto::Engine');
    _object( $params, 'resource request' );
    my $domain = $engine->domain;
    my $key    = $domain->primary_key;
    Selecto::Error->throw( 'invalid_api_query',
        'resources require a public primary key' )
      unless defined($key) && $domain->field_is_public($key);
    my $id       = $params->{id};
    my $key_type = $domain->resolve($key)->{type} // '';
    Selecto::Error->throw( 'invalid_api_query', 'resource id is invalid' )
      unless defined($id)
      && !ref($id)
      && length("$id")
      && length("$id") <= 256
      && ( $key_type !~ /int|serial/i || "$id" =~ /\A-?[1-9]\d{0,17}\z/ );
    $id = 0 + $id if $key_type =~ /int|serial/i;
    my $date_format = $params->{date_format} // 'iso8601';
    Selecto::Error->throw(
        'invalid_api_query',
        'date_format is not available',
        { parameter => 'date_format' }
    ) unless !ref($date_format) && $RESOURCE_DATE_FORMAT{"$date_format"};

    my $maximum =
        $MAX_RESOURCE_FIELDS < $self->max_fields - 2
      ? $MAX_RESOURCE_FIELDS
      : $self->max_fields - 2;
    my @fields;
    for my $value (
        ref( $params->{fields} ) eq 'ARRAY'
        ? @{ $params->{fields} }
        : ( $params->{fields} // () )
      )
    {
        Selecto::Error->throw( 'invalid_api_query', 'fields must be strings' )
          if ref($value);
        next if !defined($value) || "$value" eq '';
        for my $field ( split /,/, "$value", -1 ) {
            $field =~ s/\A\s+|\s+\z//g;
            Selecto::Error->throw( 'invalid_api_query',
                'fields contains an empty field path' )
              unless length $field;
            push @fields, $domain->full_path($field);
        }
    }
    my %seen = ( $key => 1 );
    @fields = grep { !$seen{$_}++ } @fields;
    Selecto::Error->throw( 'invalid_api_query',
        "fields may contain at most $maximum field paths" )
      if @fields > $maximum;

    # Host versions remain opt-in; row revisions are already in this read.
    my $versioned = $self->_row_versioned($domain)
      || grep { $_ eq 'aggregate_version' } @fields;
    @fields = grep { $_ ne 'aggregate_version' } @fields;
    Selecto::Error->throw(
        'invalid_api_query',
        'aggregate_version is not published by this domain',
        { field => 'aggregate_version' }
    ) if $versioned && !$self->versioner && !$self->_row_versioned($domain);
    my @select = ( $key, ( $versioned ? 'aggregate_version' : () ) );
    for my $field (@fields) {
        Selecto::Error->throw(
            'invalid_api_query',
            'fields contains an invalid field path',
            { field => $field }
          )
          unless $field =~
          /\A[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*\z/;

   # As in queries: an unknown field fails to resolve, a withheld one is hidden.
        my $definition = _visible_field_definition( $domain, $field, 'select' );
        Selecto::Error->throw(
            'invalid_api_query',
            'fields cannot include to-many relationships; use the query route',
            { field => $field }
          )
          if grep { $_->cardinality eq 'many' }
          @{ $definition->{associations} // [] };

        # Timestamps always take date_format. A DATE keeps its calendar value
        # under iso8601 (as before) and is midnight UTC under the others.
        my $type = $definition->{type} // '';
        push @select,
          $type =~
/\A(?:datetime|naive_datetime|utc_datetime|epoch_datetime|timestamp|timestamptz)\z/
          || ( $type eq 'date' && $date_format ne 'iso8601' )
          ? { field => $field, format => "$date_format" }
          : $field;
    }
    my $result = $self->query(
        $engine,
        {
            select     => \@select,
            filters    => [ { field => $key, op => 'eq', value => $id } ],
            row_format => 'objects',
            limit      => 2,
        },
        _host_columns => { $key => 1 }
    );
    my $rows = $result->{rows} // [];
    Selecto::Error->throw( 'invalid_api_host',
        'resource primary key matched more than one row' )
      if @$rows > 1;
    Selecto::Error->throw( 'resource_not_found',
        'The requested resource is unavailable' )
      unless @$rows;
    return { %{ $rows->[0] } };
}

sub _inject_versions ( $self, $engine, $result, $versions ) {
    my @names =
      map { ref($_) eq 'HASH' ? ( $_->{id} // $_->{field} // '' ) : "$_" }
      @{ $result->{columns} };
    my %index = map { ( $names[$_] => $_ ) } 0 .. $#names;
    my %output;
    for my $version (@$versions) {
        Selecto::Error->throw( 'invalid_api_host',
            'query omitted aggregate-version keys' )
          unless exists $index{ $version->{alias} };
        $output{ $index{ $version->{alias} } } = $version;
    }
    my $first = $versions->[0]{alias};
    my @keys  = map {
            ref($_) eq 'ARRAY' ? $_->[ $index{$first} ]
          : ref($_) eq 'HASH'  ? $_->{$first}
          : undef
    } @{ $result->{rows} };
    my $row_versioned = $self->_row_versioned( $engine->domain );
    Selecto::Error->throw( 'invalid_api_query',
        'aggregate_version requires individual root row revisions' )
      if $row_versioned
      && @{ $result->{rows} }
      && !exists( $result->{row_revisions} );
    my $by_key =
      $row_versioned
      ? {}
      : $self->versioner->( $engine, [ grep { defined } @keys ] );
    Selecto::Error->throw( 'invalid_api_host',
        'versioner must return an object' )
      unless ref($by_key) eq 'HASH';
    my $version_of = sub ($key) {
        my $version = defined($key) ? $by_key->{$key} : undef;
        return defined($version) && !ref($version) ? "$version" : undef;
    };

    # In place, so the result keeps its bound response limits.
    $result->{columns} =
      [ map { $output{$_} ? $output{$_}{output} : $result->{columns}[$_] }
          0 .. $#names ];
    $result->{rows} = [
        map {
            my $row_index = $_;
            my $row       = $result->{rows}[$row_index];
            my $value     = sub ($key) {
                return $row_versioned
                  ? $result->{row_revisions}[$row_index]
                  : $version_of->($key);
            };
            ref($row) eq 'ARRAY'
              ? [ map { $output{$_} ? $value->( $row->[$_] ) : $row->[$_] }
                  0 .. $#names ]
              : do {
                my %shaped = %$row;
                $shaped{ $_->{output} } =
                  $value->( delete $shaped{ $_->{alias} } )
                  for @$versions;
                \%shaped;
              };
        } 0 .. $#{ $result->{rows} }
    ];
    Selecto::API::ResponsePolicy->check_json(
        { data => $result, ok => JSON::PP::true },
        $self->limits );
    return $result;
}

sub _is_version_selection ($selection) {
    return !ref($selection)
      ? defined($selection)
      && "$selection" eq 'aggregate_version'
      : ref($selection) eq 'HASH'
      && defined( $selection->{field} )
      && !ref( $selection->{field} )
      && "$selection->{field}" eq 'aggregate_version';
}

sub _selection_name ($selection) {
    return "$selection" if !ref($selection) && defined($selection);
    return () unless ref($selection) eq 'HASH';
    return "$selection->{alias}"
      if defined( $selection->{alias} ) && !ref( $selection->{alias} );
    return "$selection->{field}"
      if defined( $selection->{field} ) && !ref( $selection->{field} );
    return ();
}

sub _can_defer_read_clock ( $self, $engine, $body ) {
    return 0
      unless $self->bounded_results
      && !$self->explorer_extensions
      && !$self->explorer_cell
      && !$self->filter_groups
      && blessed($engine)
      && $engine->isa('Selecto::Engine')
      && ref($body) eq 'HASH'
      && !exists( $body->{as_of} )
      && !
      defined( $body->{timezone} // $self->explorer_timezone
          // $self->default_timezone )
      && !defined( $self->today );
    my $adapter = $engine->adapter;
    return 0
      unless ref($adapter) eq 'Selecto::PostgreSQL'
      && !$adapter->_execution_db_context
      && !$adapter->{_selecto_pg_read_guard}
      && !( ref( $adapter->{_selecto_read_clock} ) eq 'HASH'
        && defined( $adapter->{_selecto_read_clock}{today} ) )
      && !defined( $adapter->default_timezone )
      && !defined( $adapter->today )
      && $adapter->can('_sample_read_clock') ==
      \&Selecto::SQL::_sample_read_clock;
    if ( ref( $body->{filters} ) eq 'ARRAY' ) {
        for my $f ( @{ $body->{filters} } ) {
            return 0
              if ref($f) eq 'HASH'
              && defined( $f->{op} )
              && !ref( $f->{op} )
              && lc( $f->{op} ) =~ /\A(?:date_shortcut|on)\z/;
        }
    }
    if ( ref( $body->{select} ) eq 'ARRAY' ) {
        for my $s ( @{ $body->{select} } ) {
            return 0 if ref($s) eq 'HASH' && exists( $s->{format} );
        }
    }
    return 1;
}

sub _query ( $self, $engine, $body, %options ) {
    my $deferred_clock =
        !$options{clock_preflight}
      && $self->_can_defer_read_clock( $engine, $body )
      ? 1
      : 0;
    my $known_zone =
      ref($body) eq 'HASH'
      ? ( $body->{timezone} // $self->explorer_timezone
          // $self->default_timezone )
      : ( $self->explorer_timezone // $self->default_timezone );
    if (
           !$deferred_clock
        && !$options{clock_preflight}
        && blessed($engine)
        && $engine->isa('Selecto::Engine')
        && $engine->adapter->can('_read_clock_scope_needed')
        && (
            $engine->adapter->_read_clock_scope_needed
            || (   $self->bounded_results
                && !defined($known_zone)
                && $engine->adapter->_bounded_clock_scope_needed )
        )
      )
    {
        my $statement =
          $self->_query( $engine, $body, %options, clock_preflight => 1 );
        $statement = Selecto::Statement->new(
            sql          => 'SELECT 1',
            params       => [],
            columns      => [],
            adapter_name => $engine->adapter->name
        ) if $self->bounded_results;
        return $engine->adapter->_guarded_read(
            $statement,
            sub {
                $self->_query( $engine, $body, %options,
                    _clock_preflighted => 1 );
            }
        );
    }

    Selecto::Error->throw( 'invalid_api_host',
        'API query handler requires a Selecto engine',
    ) unless blessed($engine) && $engine->isa('Selecto::Engine');
    $self   = $self->_for_engine($engine);
    $engine = $self->_engine_with_limits($engine);
    $engine = $engine->assert_tenant_boundary( access => 'read' );
    _object( $body, 'query body' );
    $self->_admit_body( $body, 'invalid_api_query' );
    $body = Selecto::PathAliases->body( $engine->domain, $body, $self->limits );
    _reject_unknown(
        $body,
        [
            qw(
              select projection view segments segment_choices parameters filters ordering order_by group_by limit offset timezone as_of row_format
              rollup cube grouping_sets
            )
        ],
        'query body'
    );

    my $has_select     = exists $body->{select};
    Selecto::Error->throw('invalid_api_query',
        'Use either ordering or order_by in this query')
      if $engine->domain->isa('Selecto::Domain::Publication')
      && exists($body->{ordering}) && exists($body->{order_by});
    my $has_projection = exists $body->{projection};
    my $has_view       = exists $body->{view};
    my $is_v3_domain   = $engine->domain->can('as_document')
      && ref( $engine->domain->as_document ) eq 'HASH';
    my $sel_count = $has_select + $has_projection + $has_view;
    Selecto::Error->throw( 'invalid_api_query',
        'Use exactly one of select, projection, or view',
    ) unless $sel_count == 1 || ( $sel_count == 0 && $is_v3_domain );

    if ( exists $body->{timezone} ) {
        my $zone = _required_string( $body->{timezone}, 'timezone' );
        Selecto::Error->throw( 'invalid_api_query',
            'timezone must be a valid IANA timezone name' )
          unless DateTime::TimeZone->is_valid_name($zone);
    }
    if (
           !$deferred_clock
        && !$options{clock_preflight}
        && !$options{_clock_preflighted}
        && !defined(
            $body->{timezone} // $self->explorer_timezone
              // $self->default_timezone
        )
      )
    {
        $self->_query( $engine, $body, %options, clock_preflight => 1 );
    }
    my $clock;
    if ( !$deferred_clock ) {
        $clock =
          $options{clock_preflight}
          ? {
            timezone => $body->{timezone} // $self->explorer_timezone
              // $self->default_timezone // 'UTC',
            today => '2000-01-01'
          }
          : $engine->adapter->read_clock(
            timezone         => $body->{timezone} // $self->explorer_timezone,
            default_timezone => $self->default_timezone,
            today            => $self->today
          );
    }
    local $Selecto::ReadScope::READ =
      Selecto::ReadScope::frame( $engine->adapter );
    local $engine->adapter->{_selecto_read_clock} =
      $deferred_clock
      ? ( $engine->adapter->{_selecto_read_clock} // {} )
      : $clock;
    if ( !$deferred_clock ) {
        $self = bless {
            %$self,
            today             => $clock->{today},
            explorer_timezone => $clock->{timezone}
          },
          ref($self);
    }
    my $domain = $engine->domain;
    my $query =
        $deferred_clock
      ? $engine->query
      : $engine->query->use_timezone( $clock->{timezone} );
    my $as_of_input;
    if ( exists $body->{as_of} ) {
        $query       = $query->as_of( $body->{as_of} );
        $as_of_input = $query->as_of;
        my $zone = $body->{timezone} // $self->explorer_timezone;
        if ( Selecto::AsOf->is_token($as_of_input) ) {
            $query->use_timezone($zone) if defined $zone;
            $query = $query->as_of(
                Selecto::AsOf->resolve( $as_of_input, $zone, $self->today ) );
        }

        # Older Explorer hosts supply a trusted today for explicit bounds.
        # The request clock takes precedence without mutating that handler.
        if ( defined $self->today ) {
            require Selecto::AsOf;
            my $zone = $body->{timezone} // $self->explorer_timezone;
            $query->use_timezone($zone)
              if defined $zone;    # validate before deriving a day
            $self =
              bless { %$self,
                today => Selecto::AsOf->date( $query->as_of, $zone ) },
              ref($self);
        }
    }
    my @segments =
      _string_array( $body->{segments} // [], 'segments', $self->max_segments,
      );
    my $parameters = $body->{parameters} // {};
    _object( $parameters, 'parameters' );
    my @named_orderings =
      defined( $body->{ordering} ) ? ( $body->{ordering} ) : ();
    my $timezone =
      exists( $body->{timezone} )
      ? _required_string( $body->{timezone}, 'timezone' )
      : ( $clock ? $clock->{timezone} : undef );
    my $row_format = lc(
        exists( $body->{row_format} )
        ? _required_string( $body->{row_format}, 'row_format' )
        : 'arrays'
    );
    Selecto::Error->throw(
        'invalid_api_query',
        'row_format must be arrays or objects',
        { row_format => $row_format },
    ) unless $row_format eq 'arrays' || $row_format eq 'objects';
    my @subtables;

    # Explorer group entries become expressions before the selections, which
    # may name an object entry with {group => alias}.
    my $group_plan =
        $self->explorer_extensions && exists( $body->{group_by} )
      ? $self->_explorer_groups( $domain, $body->{group_by} )
      : undef;
    local $self->{_group_aliases} =
      $group_plan ? $group_plan->{aliases} : undef;
    local $self->{_allow_internal_select} =
      ref( $options{allow_internal_select} ) eq 'HASH'
      ? $options{allow_internal_select}
      : undef;

    # Columns of the output that this host chose, not its caller: by name, or
    # all of them on a handler that is not given a caller's selection.
    local $self->{_host_columns} = $options{_host_columns} // {};

    my %caller_caps = map { $_ => 1 }
      @{ $engine->can('capabilities') ? $engine->capabilities : [] };
    my $has_field_cap = sub {
        my ($field) = @_;
        return 1 unless defined($field) && !ref($field);
        my $meta = eval { $domain->_field_metadata_view($field) };
        return 1 unless ref($meta) eq 'HASH' && defined( $meta->{capability} );
        return $caller_caps{ $meta->{capability} } ? 1 : 0;
    };

    for my $rg (
        @{ ( $domain->_contract_view // {} )->{required_group_by} // [] } )
    {
        Selecto::Error->throw(
            'operation_forbidden',
            "required_group_by field $rg requires capability",
            { field => $rg }
        ) unless $has_field_cap->($rg);
    }

    if ($has_select) {

        # Validate caller intent before composing host-mandated output fields.
        my $selection_plan =
          _api_selections( $domain, $body->{select}, $self->max_fields,
            $self->limits, $engine->adapter, $self->_selection_options );
        my @required =
          @{ ( $domain->_contract_view // {} )->{required_selected} // [] };
        my $is_grouped = exists( $body->{group_by} ) || $group_plan ? 1 : 0;
        @required = grep { $has_field_cap->($_) } @required unless $is_grouped;
        if (@required) {
            my %required = map { $_ => 1 } @required;
            $self->{_host_columns} = { %{ $self->{_host_columns} }, %required };
            my $field_identity = sub {
                my ($entry) = @_;
                return $entry unless ref($entry);
                return $entry->{field}
                  if ref($entry) eq 'HASH'
                  && !exists( $entry->{aggregate} )
                  && defined( $entry->{field} )
                  && ( $entry->{alias} // $entry->{field} ) eq $entry->{field};
                return undef;
            };
            my %authored = map {
                my $field = $field_identity->($_);
                defined($field) ? ( $field => $_ ) : ()
            } @{ $body->{select} };
            my @selections = (
                (
                    map { exists( $authored{$_} ) ? $authored{$_} : $_ }
                      @required
                ),
                (
                    grep {
                        my $field = $field_identity->($_);
                        !defined($field) || !$required{$field}
                    } @{ $body->{select} }
                ),
            );
            $selection_plan =
              _api_selections( $domain, \@selections, $self->max_fields,
                $self->limits, $engine->adapter, $self->_selection_options, );
        }
        $query     = $query->select( $selection_plan->{expressions} );
        @subtables = @{ $selection_plan->{subtables} };
    }
    elsif ($has_projection) {
        my @projections =
          ref( $body->{projection} ) eq 'ARRAY'
          ? _string_array( $body->{projection}, 'projection',
            $self->max_fields, 1, )
          : ( _required_string( $body->{projection}, 'projection' ) );
        $query = $engine->apply_projection( $query, \@projections );
        for my $expr ( @{ $query->selections } ) {
            for my $f ( Selecto::Expression->field_references($expr) ) {
                Selecto::Error->throw(
                    'operation_forbidden',
                    "field $f requires capability",
                    { field => $f }
                ) unless $has_field_cap->($f);
            }
        }
    }
    elsif ($has_view) {
        my $view_id = _required_string( $body->{view}, 'view' );
        my $view =
          Selecto::QueryLibrary->definition( $domain, 'views', $view_id );
        my $projection = $view->{projection};
        push @segments,
          map { _required_string( $_, 'view segment' ) }
          @{ $view->{segments} // [] };
        Selecto::Error->throw( 'invalid_api_query',
            'Too many combined query-library segments',
        ) if @segments > $self->max_segments;
        if ( defined $projection ) {
            $query = $engine->apply_projection( $query, $projection );
            for my $expr ( @{ $query->selections } ) {
                for my $f ( Selecto::Expression->field_references($expr) ) {
                    Selecto::Error->throw(
                        'operation_forbidden',
                        "field $f requires capability",
                        { field => $f }
                    ) unless $has_field_cap->($f);
                }
            }
        }
        else {
            my $defaults = $domain->_contract_view->{default_selected};
            Selecto::Error->throw( 'invalid_api_query',
                'Domain has no default_selected fields' )
              unless ref($defaults) eq 'ARRAY' && @$defaults;
            my @shown = grep { $has_field_cap->($_) } @$defaults;
            $query = $query->select(@shown);
        }
        push @named_orderings, $view->{ordering} if defined $view->{ordering};
        my $applied = $query->applied_query_library;
        push @{ $applied->{views} }, $view_id
          unless grep { $_ eq $view_id } @{ $applied->{views} };
        $query = $query->with_applied_query_library($applied);
    }
    else {
        my $defaults = $domain->_contract_view->{default_selected};
        Selecto::Error->throw( 'invalid_api_query',
            'Use exactly one of select, projection, or view' )
          unless ref($defaults) eq 'ARRAY' && @$defaults;
        my @shown = grep { $has_field_cap->($_) } @$defaults;
        my @required =
          @{ ( $domain->_contract_view // {} )->{required_selected} // [] };
        my $is_grouped = exists( $body->{group_by} ) || $group_plan ? 1 : 0;
        @required = grep { $has_field_cap->($_) } @required unless $is_grouped;
        my %seen_sel;
        @shown = grep { !$seen_sel{$_}++ } ( @required, @shown );
        $query = $query->select(@shown);
    }

    if ( !$has_select ) {

       # Named library definitions are not permission to expose internal fields.
        my @fields = map { $_->arguments->[0] } @{ $query->selections };
        my $selection_plan =
          _api_selections( $domain, \@fields, $self->max_fields, $self->limits,
            $engine->adapter, { any_field => $self->_selects_any_field } );
        $query = $query->replace_selections( $selection_plan->{expressions} );
    }

    my $resolved_choices = Selecto::QueryLibrary->resolve_segment_choices(
        $domain,
        \@segments,
        $body->{segment_choices},
        (
            exists( $body->{group_by} )
              || grep { ref($_) eq 'HASH' && exists( $_->{aggregate} ) }
              @{ $body->{select} // [] }
        ) ? 'aggregate' : 'detail',
    );
    @segments = @{ $resolved_choices->{segments} };
    if (@segments) {
        my %seen;
        @segments = grep { !$seen{$_}++ } @segments;
        $query =
          Selecto::QueryLibrary->apply_segments( $domain, $query, \@segments,
            $parameters, $self->limits );

        # Segments give safe access to withheld fields: the domain fixes their
        # filters, so a segment may filter on an internal field. A field it
        # compares with a caller parameter must be public, or the parameter
        # could probe its value. Segments are the only predicate so far (the
        # required predicate is added when compiling).
        my %parameterized =
          map { $_ => 1 }
          @{ Selecto::QueryLibrary->parameterized_fields( $domain, \@segments,
                $self->limits )
          };
        for my $field (
            Selecto::Expression->field_references( $query->predicate ) )
        {
            $parameterized{$field}
              ? _visible_field_definition( $domain, $field, 'filter' )
              : $domain->resolve($field);
        }
    }
    elsif ( keys %$parameters ) {
        Selecto::Error->throw( 'invalid_api_query',
            'parameters require a query-library segment or view',
        );
    }

    my @filters = $self->_filters( $domain, $body->{filters} // [] );
    if (@filters) {
        my $filter =
            @filters == 1
          ? $filters[0]
          : Selecto::Expression->all( \@filters );
        $query = $query->where($filter);
    }

    if ( exists $body->{order_by} ) {
        my $orders = $body->{order_by};
        Selecto::Error->throw( 'invalid_api_query',
            'order_by must be an array' )
          unless ref($orders) eq 'ARRAY';
        Selecto::Error->throw( 'invalid_api_query',
            'Too many order_by entries' )
          if @$orders > $self->max_orders;
        for my $order (@$orders) {
            _object( $order, 'order_by entry' );
            _reject_unknown( $order, [qw(field direction)], 'order_by entry' );
            my $field = _required_string( $order->{field}, 'order_by field' );
            my $direction = lc _required_string(
                $order->{direction} // 'asc',
                'order_by direction',
            );
            Selecto::Error->throw( 'invalid_api_query',
                'order_by direction must be asc or desc',
            ) unless $direction eq 'asc' || $direction eq 'desc';
            _visible_field_definition( $domain, $field, 'sort' );

            # explorer_extensions: nulls sort first ascending and last
            # descending on every database (a 0/1 null rank in the entry's
            # direction); the primary key is never null.
            my $key = $domain->primary_key;
            $query = $query->order_by(
                Selecto::Expression->value(
                    [
                        'case',
                        [ [ 'is_null', $field ], [ 'literal', 0, 'integer' ] ],
                        [ 'else',                [ 'literal', 1, 'integer' ] ]
                    ],
                    limits => $self->limits
                ),
                $direction
              )
              if $self->explorer_extensions
              && !( defined($key) && !ref($key) && $key eq $field );
            $query = $query->order_by( $field, $direction );
        }
    }

    for my $named_ordering (@named_orderings) {
        my $ordering = _required_string( $named_ordering, 'ordering' );

        # Sorting by an internal field would reveal its order.
        _visible_field_definition( $domain, $_->[0], 'sort' )
          for @{ Selecto::QueryLibrary->ordering_entries( $domain, $ordering )
          };
        $query = $engine->apply_ordering( $query, $ordering );
    }

    if ($group_plan) {

        # Plain selections and orders must name a plain group path; group
        # selections and aggregates summarise their groups.
        my @ungrouped = grep { !$group_plan->{plain}{$_} }
          map { Selecto::Expression->field_references($_) } (
            (
                grep {
                         !_is_aggregate_expression($_)
                      && !$group_plan->{selected}{ _expression_identity($_) }
                } @{ $query->selections }
            ),
            map { $_->[0] } @{ $query->orders }
          );
        Selecto::Error->throw( 'invalid_api_query',
            'Selected and ordered fields must be grouped' )
          if @ungrouped;
        $query = $query->group_by( @{ $group_plan->{expressions} } );
    }
    elsif ( exists $body->{group_by} ) {
        my @groups =
          _string_array( $body->{group_by}, 'group_by', $self->max_fields, 1 );
        _visible_field_definition( $domain, $_, 'group' ) for @groups;
        my %grouped = map { $_ => 1 } @groups;

        # An aggregate selection (aggregate_selections) summarises its group.
        my @ungrouped = grep { !$grouped{$_} }
          map { Selecto::Expression->field_references($_) } (
            ( grep { !_is_aggregate_expression($_) } @{ $query->selections } ),
            map { $_->[0] } @{ $query->orders }
          );
        Selecto::Error->throw( 'invalid_api_query',
            'Selected and ordered fields must be grouped' )
          if @ungrouped;
        $query = $query->group_by(@groups);
    }
    elsif ( grep { _is_aggregate_expression($_) } @{ $query->selections } ) {

        # Without group_by, an aggregate query returns one summary row.
        Selecto::Error->throw( 'invalid_api_query',
            'Selected and ordered fields must be grouped' )
          if grep { !_is_aggregate_expression($_) } @{ $query->selections }
          or @{ $query->orders };
    }

    if ( my $cell = $self->explorer_cell ) {
        my ( $axis, $tests, @values ) = $self->_cell_tests( $domain, $cell );
        my @tests = @$tests;
        my $match =
          @tests
          ? Selecto::Expression->any( \@tests )
          : Selecto::Expression->eq( Selecto::Expression->literal(0), 1 );
        if ( $cell->{other} ) {

            # SQL NOT(NULL) is NULL: make the complement explicitly NULL-safe.
            my @nonnull = grep { defined } @values;
            my $nonnull =
              @nonnull
              ? Selecto::Expression->all(
                [ map { Selecto::Expression->ne( $axis, $_ ) } @nonnull ] )
              : Selecto::Expression->not_null($axis);
            $match =
              ( grep { !defined } @values )
              ? $nonnull
              : Selecto::Expression->any(
                [ Selecto::Expression->is_null($axis), $nonnull ] );
        }
        $query = $query->where($match);
    }

    # The Explorer reads the names of its groups and the number of the pivot
    # column that a row belongs to after its own selections.
    my @extra = map { Selecto::Expression->_group_spelling($_) }
      @{ $options{_spelled} // [] };
    if ( my $cells = $options{_cells} ) {
        my ( undef, $tests ) = $self->_cell_tests( $domain, $cells );
        push @extra, Selecto::Expression->_first_match(@$tests);
        $query =
          $query->_copy( groups => [ @{ $query->groups }, $extra[-1] ] );
    }
    $query = $query->_copy(
        selections => [
            @{ $query->selections },
            map { $extra[$_]->as("selecto_extra_$_") } 0 .. $#extra
        ]
    ) if @extra;
    $query = $query->_with_joined( @{ $options{_joined} } )
      if @{ $options{_joined} // [] };
    if ( defined( my $path = $self->explorer_retarget ) ) {
        require Selecto::Retarget;
        $query = Selecto::Retarget->reroot_query( $domain, $query, $path );
    }
    $query = $self->_with_grouping_sets( $engine, $query, $body );

    my $limit =
      exists( $body->{limit} )
      ? _bounded_integer( $body->{limit}, 'limit', 0, $self->max_limit )
      : $self->default_limit;
    my $offset =
      exists( $body->{offset} )
      ? _bounded_integer( $body->{offset}, 'offset', 0, $self->max_offset )
      : 0;
    my $children_per_root = 0;
    $children_per_root += $_->{limit} for @subtables;
    $self->limits->check_count(
        'max_total_collection_rows', $limit * $children_per_root,
        'invalid_api_query',         'requested related collection rows'
    );

    # An aggregate summary (aggregate_selections without group_by) is one row:
    # it is not paged in SQL, which SQL Server permits only for an ordered
    # query, and limit and offset apply to that row here.
    my $summary =
         !exists( $body->{group_by} )
      && !$options{_cells}
      && grep { _is_aggregate_expression($_) } @{ $query->selections };
    $query = $query->limit($limit)->offset($offset) unless $summary;
    my $paged = sub ($rows) { $summary ? $query : $query->limit($rows) };
    if ( defined $timezone ) {
        my $ok = eval { $query = $query->use_timezone($timezone); 1 };
        if ( !$ok ) {
            Selecto::Error->throw(
                'invalid_api_query',
                'timezone must be a valid IANA timezone name',
                { timezone => $timezone },
            );
        }
    }

    return $engine->compile($query) if $options{clock_preflight};

    # A zero-sized page still validates the compiled query, but does not fetch
    # data. SQL Server cannot execute FETCH NEXT 0, so compile with one solely
    # to obtain validated column metadata; never execute that statement.
    my %collection_budget =
      defined( $self->collection_json_budget )
      && @subtables && $limit > 0
      ? (
        collection_json_budget => int( $self->collection_json_budget / $limit )
          || 1 )
      : ();
    my $parent_has_more;
    if (   $self->collection_parent_lookahead
        && $self->bounded_results
        && @subtables
        && $limit > 0 )
    {
        # Admit the complete child plan before any SQL, including its policy.
        Selecto::BoundedQuery->prepare(
            $engine, $query,
            limits => $self->limits,
            %collection_budget
        );
        my $key = $domain->primary_key;
        Selecto::Error->throw( 'invalid_api_query',
            'parent paging requires a primary key' )
          unless defined $key;
        my $peek =
          $query->_copy( selections => [ Selecto::Expression->field($key) ] )
          ->limit( $limit + 1 );
        my $parents = Selecto::BoundedQuery->all(
            $engine, $peek,
            limits           => $self->limits,
            max_rows         => $limit + 1,
            canonical_values => 1
        );
        $parent_has_more = @{ $parents->{rows} } > $limit ? 1 : 0;
    }
    my $resolved_zone;
    my $result =
      $limit == 0
      ? { columns => $engine->compile( $paged->(1) )->columns, rows => [] }
      : $self->bounded_results ? Selecto::BoundedQuery->all(
        $engine, $paged->( defined($parent_has_more) ? $limit : $limit + 1 ),
        limits => $self->limits,
        %collection_budget,
        max_rows         => defined($parent_has_more) ? $limit : $limit + 1,
        canonical_values => 1,
        ( $deferred_clock ? ( _want_zone_out => \$resolved_zone ) : () ),
      )
      : $engine->all(
        $paged->( $limit + 1 ),
        $options{export_scalars}
        ? ( export_scalars => 1 )
        : ( canonical_values => 1 ),

        # Collection text is measured against the response limits before it
        # is decoded (_shape_result_rows).
        collection_json => 1
      );
    my $meta_timezone =
        defined($resolved_zone) ? $resolved_zone
      : defined($clock)         ? $clock->{timezone}
      : defined( $engine->adapter->{_selecto_read_clock}{timezone} )
      ? $engine->adapter->{_selecto_read_clock}{timezone}
      : $engine->adapter->read_clock(
        timezone         => $body->{timezone} // $self->explorer_timezone,
        default_timezone => $self->default_timezone,
        today            => $self->today
      )->{timezone};
    Selecto::Error->throw( 'invalid_api_host',
        'Selecto adapter returned an invalid result',
      )
      unless ref($result) eq 'HASH'
      && ref( $result->{columns} ) eq 'ARRAY'
      && ref( $result->{rows} ) eq 'ARRAY';
    splice @{ $result->{rows} }, 0, $offset if $summary;
    my $has_more =
      defined($parent_has_more)
      ? $parent_has_more
      : @{ $result->{rows} } > $limit;
    splice @{ $result->{rows} }, $limit
      if $has_more && !defined($parent_has_more);
    splice @{ $result->{row_revisions} }, scalar( @{ $result->{rows} } )
      if exists $result->{row_revisions};
    _json_boolean_columns( $domain, $query, $result )
      unless $options{export_scalars};
    _shape_result_rows( $result, \@subtables, $row_format, $self->limits );

    if ( $row_format eq 'objects' && exists $result->{row_revisions} ) {
        $result->{rows}[$_]{row_revision} = $result->{row_revisions}[$_]
          for 0 .. $#{ $result->{rows} };
    }
    my %subtable_metadata = map {
        $_->{column} => {
            columns  => [ @{ $_->{columns} } ],
            limit    => $_->{limit},
            complete => JSON::PP::true
        }
    } @subtables;
    my $response = {
        columns => $result->{columns},
        rows    => $result->{rows},
        (
            exists( $result->{row_revisions} )
            ? ( row_revisions => $result->{row_revisions} )
            : ()
        ),
        returned      => scalar( @{ $result->{rows} } ),
        row_format    => $row_format,
        subtables     => \%subtable_metadata,
        limit         => $limit,
        offset        => $offset,
        has_more      => $has_more ? JSON::PP::true : JSON::PP::false,
        query_library => $query->applied_query_library,
        (
            meta => {
                timezone => $meta_timezone,
                (
                    defined( $query->as_of )
                    ? (
                        as_of => $as_of_input,
                        (
                            Selecto::AsOf->is_token($as_of_input)
                            ? ( as_of_date => $query->as_of )
                            : ()
                        )
                      )
                    : ()
                )
            }
        ),
    };

    # Raw-cell checks precede child decoding; this exact JSON-envelope check
    # also counts escaping, keys and metadata in the eventual public response.
    Selecto::API::ResponsePolicy->check_json(
        { data => $response, ok => JSON::PP::true },
        $self->limits )
      unless $options{_skip_response_check};
    my $debug_sql;
    if ( $options{include_sql} ) {
        my $stmt = $engine->compile( $paged->( $limit == 0 ? 1 : $limit + 1 ) );
        $debug_sql = { sql => $stmt->sql, params => [ @{ $stmt->params } ] };
    }
    if ( my $span = Selecto::Telemetry->current_span ) {
        $span->{delivery_rows} = scalar( @{ $result->{rows} } )
          if ( $Selecto::Telemetry::SCOPE // {} )->{reuse_operation};
    }
    my $bound =
      Selecto::API::ResponsePolicy->bind_limits( $response, $self->limits );
    $bound->{_sql} = $debug_sql if $debug_sql;
    return $bound;
}

# A selected boolean field is JSON true or false, whatever the driver returns
# for it (DBD::Pg and DBD::SQLite give 1 and 0), as in the explorer. Exports
# keep their scalars.
sub _json_boolean_columns ( $domain, $query, $result ) {
    my %boolean;
    for my $selection ( @{ $query->selections } ) {
        next unless blessed($selection) && $selection->kind eq 'field';
        my $path       = $selection->arguments->[0];
        my $definition = eval { $domain->resolve($path) };
        $boolean{ $selection->alias_name // $path } = 1
          if ref($definition) eq 'HASH'
          && ( $definition->{type} // '' ) eq 'boolean';
    }
    return unless %boolean;
    my @indexes =
      grep { $boolean{ $result->{columns}[$_] } } 0 .. $#{ $result->{columns} };
    for my $row ( @{ $result->{rows} } ) {
        next unless ref($row) eq 'ARRAY';
        for my $index (@indexes) {
            my $value = $row->[$index];
            next if !defined($value) || JSON::PP::is_bool($value);
            $row->[$index] =
              $value =~ /\A(?:1|t|true)\z/i ? JSON::PP::true : JSON::PP::false;
        }
    }
}

# rollup, cube and grouping_sets turn the grouped query into one with subtotal
# rows. They need a group_by and aggregate select entries, exclude each other,
# and are run by the adapter: one that lacks the capability refuses. A last
# column, grouping, tells the rows apart: its bits, first group highest, are 1
# for each group the row leaves out, so 0 is a detail row.
sub _with_grouping_sets ( $self, $engine, $query, $body ) {
    my @asked = grep { exists $body->{$_} } qw(rollup cube grouping_sets);
    return $query unless @asked;
    my $invalid =
      sub ($message) { Selecto::Error->throw( 'invalid_api_query', $message ) };
    for my $flag ( grep { $_ ne 'grouping_sets' } @asked ) {
        $invalid->("$flag must be a boolean")
          unless JSON::PP::is_bool( $body->{$flag} );
    }
    my @modes = grep { $_ eq 'grouping_sets' || $body->{$_} } @asked;
    return $query unless @modes;
    $invalid->('Use only one of rollup, cube and grouping_sets') if @modes > 1;
    my $mode = $modes[0];
    $invalid->("$mode requires aggregate select entries")
      unless $self->aggregate_selections;
    my $groups = $query->groups;
    $invalid->("$mode requires group_by") unless @$groups;
    $invalid->(
        'A grouped result with subtotals cannot use a field named grouping')
      if grep {
             ( $_->alias_name // '' ) eq 'grouping'
          || ( $_->kind eq 'field' && $_->arguments->[0] eq 'grouping' )
      } @{ $query->selections };
    Selecto::Error->throw(
        'unsupported_feature',
        "The database adapter does not support $mode",
        { feature => $mode }
    ) unless $engine->adapter->supports($mode);
    my $marker   = Selecto::Expression->grouping(@$groups)->as('grouping');
    my $selected = $query->select($marker);
    return $selected->group_by_rollup(@$groups) if $mode eq 'rollup';
    if ( $mode eq 'cube' ) {
        $invalid->( 'cube takes at most '
              . $Selecto::Query::MAX_CUBE_DIMENSIONS
              . ' groups' )
          if @$groups > $Selecto::Query::MAX_CUBE_DIMENSIONS;
        return $selected->group_by_cube(@$groups);
    }
    my $sets = $body->{grouping_sets};
    $invalid->(
'grouping_sets must be a non-empty array of arrays of group_by positions'
      )
      unless ref($sets) eq 'ARRAY'
      && @$sets
      && @$sets <= $Selecto::Query::MAX_GROUPING_SETS
      && !grep { ref($_) ne 'ARRAY' } @$sets;
    my ( %seen, %used );
    for my $set (@$sets) {
        my %members;
        $invalid->('A grouping set lists distinct group_by positions')
          if grep {
                !defined($_)
              || ref($_)
              || !/\A(?:0|[1-9][0-9]*)\z/
              || $_ > $#$groups
              || $members{$_}++
          } @$set;
        $invalid->('grouping_sets must be distinct')
          if $seen{ join ',', sort { $a <=> $b } @$set }++;
        $used{$_} = 1 for @$set;
    }
    $invalid->('Every group_by entry must appear in a grouping set')
      unless keys(%used) == @$groups;
    return $selected->group_by_grouping_sets( map { [ @{$groups}[@$_] ] }
          @$sets );
}

# Shared by the canonical query, remote reader and Explorer publications.
sub _as_of_schema ($class) {
    return {
        anyOf => [
            {
                type      => 'string',
                maxLength => 45,
                pattern   =>
'^[0-9]{4}-[0-9]{2}-[0-9]{2}(T[0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]{1,9})?(Z|[+-][0-9]{2}:[0-9]{2})?)?$',
                description =>
'ISO date or timestamp read clock, with optional offset and up to nine fractional digits; calendar validity is checked at execution.'
            },
            { type => 'string', enum => Selecto::AsOf->tokens }
        ],
        description =>
'Read clock. Tokens resolve once using a configured trusted clock, otherwise the sampled connection date when its zone is the default.'
    };
}

# One input budget includes all scalar filters, both range endpoints, membership
# lists, segment parameters and assignments before normalization or callbacks.
# The compiler separately counts actual emitted occurrences after composition.
sub _admit_body ( $self, $body, $code ) {
    my $budget =
      Selecto::OperationBudget->new( limits => $self->limits, code => $code );
    $budget->check_tree( $body, label => 'API request' );
    my @values;
    push @values, values %{ $body->{assignments} }
      if ref( $body->{assignments} ) eq 'HASH';
    push @values, values %{ $body->{parameters} }
      if ref( $body->{parameters} ) eq 'HASH';
    if ( ref( $body->{filters} ) eq 'ARRAY' ) {
        my @filters = @{ $body->{filters} };
        while (@filters) {
            my $filter = shift @filters;
            if ( ref($filter) eq 'ARRAY' ) {
                Selecto::Expression->from_filter_ast( $filter, 0, $budget );
                next;
            }
            next unless ref($filter) eq 'HASH';

            # Tree admission bounded the nesting; the group's members are
            # validated when the filters are translated.
            if ( $self->filter_groups && _is_filter_group($filter) ) {
                push @filters, @{ $filter->{any} // $filter->{all} };
                next;
            }
            push @values, $filter->{$_}
              for grep { exists $filter->{$_} } qw(value end);
        }
    }

    # Parameter maps may group segment parameters. Tree admission has already
    # checked depth, breadth and cycles, so iterating their leaves is bounded.
    while (@values) {
        my $value = pop @values;
        if    ( ref($value) eq 'ARRAY' ) { push @values, @$value }
        elsif ( ref($value) eq 'HASH' )  { push @values, values %$value }
        else { $budget->consume_value( $value, label => 'API parameter' ) }
    }
}

sub _for_engine ( $self, $engine ) {
    my $limits = $self->limits->intersect( $engine->limits );

    # Request-local copy: an engine's tighter trusted policy cannot be widened
    # by a handler, and serving it must not mutate a shared handler instance.
    return bless {
        %$self,
        limits            => $limits,
        max_filter_values => $limits->get('max_filter_values'),
        max_fields        => $limits->get('max_fields'),
      },
      ref($self);
}

# The generated statement must obey the handler's ceiling as well as the
# original engine's. Copy request-local state; never mutate a shared engine's
# policy while a callback or adapter can re-enter it.
sub _engine_with_limits ( $self, $engine ) {
    return $engine->with_limits( $self->limits );
}

sub describe_openapi ( $self, $api ) {
    Selecto::Error->throw( 'invalid_api_host',
        'OpenAPI description requires a Selecto API object',
    ) unless blessed($api) && $api->isa('Selecto::API');
    my $openapi    = $api->openapi_document;
    my $query_path = $api->base_path . '/query';
    $openapi->{paths}{$query_path}{post}{summary} = 'Run a domain read query';
    $openapi->{paths}{$query_path}{post}{parameters} =
      Selecto::API::ResultFormatter->openapi_parameters;
    $openapi->{paths}{$query_path}{post}{responses}{200}{content} =
      Selecto::API::ResultFormatter->openapi_content;
    $openapi->{paths}{$query_path}{post}{responses}{200}{content}
      {'application/json'} =
      { schema => { '$ref' => '#/components/schemas/SelectoQueryResponse' }, };
    $openapi->{components}{schemas}{SelectoSubtableMetadata} = {
        type                 => 'object',
        additionalProperties => JSON::PP::false,
        required             => [qw(columns limit complete)],
        properties           => {
            columns  => { type => 'array',   items   => { type => 'string' } },
            limit    => { type => 'integer', minimum => 0 },
            complete => { type => 'boolean', const   => JSON::PP::true },
        },
        description =>
'Complete bounded collection in stable primary-key order; oversized collections refuse the query.',
    };
    $openapi->{components}{schemas}{SelectoQueryResponse} = {
        type       => 'object',
        required   => [qw(ok data)],
        properties => {
            ok   => { type => 'boolean', const => JSON::PP::true },
            data => {
                type       => 'object',
                required   => [qw(columns rows subtables)],
                properties => {
                    meta => {
                        type       => 'object',
                        properties => {
                            timezone => {
                                type        => 'string',
                                description => 'Effective read timezone.'
                            },
                            as_of => {
                                type        => 'string',
                                description =>
                                  'Original as_of read clock, when supplied.'
                            },
                            as_of_date => {
                                type        => 'string',
                                format      => 'date',
                                description =>
                                  'Resolved calendar date for a symbolic as_of.'
                            }
                        }
                    },
                    columns =>
                      { type => 'array', items => { type => 'string' } },
                    rows => {
                        type  => 'array',
                        items => {
                            oneOf =>
                              [ { type => 'array' }, { type => 'object' } ]
                        }
                    },
                    limit    => { type => 'integer', minimum => 0 },
                    offset   => { type => 'integer', minimum => 0 },
                    has_more => {
                        type        => 'boolean',
                        description =>
                          'An additional matching row exists after this page.'
                    },
                    subtables => {
                        type                 => 'object',
                        additionalProperties => {
                            '$ref' =>
                              '#/components/schemas/SelectoSubtableMetadata',
                        }
                    },
                },
            },
        },
    };
    $openapi->{paths}{$query_path}{post}{requestBody} = {
        required => JSON::PP::true,
        content  => {
            'application/json' => {
                schema => { '$ref' => '#/components/schemas/SelectoQuery' },
            },
        },
    };
    $openapi->{components}{schemas}{SelectoQuery} = {
        type                 => 'object',
        additionalProperties => JSON::PP::false,
        description => 'Choose exactly one of select, projection, or view.',
        properties  => {
            select => {
                type  => 'array',
                items => {
                    oneOf => [
                        { type   => 'string' },
                        { '$ref' => '#/components/schemas/SelectoSelection' },
                        {
                            '$ref' =>
                              '#/components/schemas/SelectoSubtableSelection'
                        },
                    ],
                },
                maxItems => $self->max_fields,
            },
            projection => {
                oneOf => [
                    { type => 'string' },
                    {
                        type     => 'array',
                        items    => { type => 'string' },
                        maxItems => $self->max_fields,
                    },
                ],
            },
            view            => { type => 'string' },
            segment_choices => {
                type                 => 'object',
                additionalProperties => { type => 'string' },
                description          =>
'Segment picker choices by group; empty string means explicit Off.'
            },
            segments => {
                type     => 'array',
                items    => { type => 'string' },
                maxItems => $self->max_segments,
            },
            parameters => { type => 'object' },
            filters    => {
                type     => 'array',
                maxItems => $self->max_filters,
                items    => {
                    oneOf => [
                        { '$ref' => '#/components/schemas/SelectoFilter' },
                        { '$ref' => '#/components/schemas/SelectoFilterAst' },
                    ]
                },
            },
            ordering => { type => 'string' },
            order_by => {
                type     => 'array',
                maxItems => $self->max_orders,
                items    => { '$ref' => '#/components/schemas/SelectoOrder' },
            },
            group_by => {
                type        => 'array',
                minItems    => 1,
                maxItems    => $self->max_fields,
                items       => { type => 'string' },
                description =>
'Public groupable fields. Selected and ordered fields must be grouped.',
            },
            rollup => {
                type        => 'boolean',
                description =>
'Add a subtotal row for each leading run of group_by and a grand total.',
            },
            cube => {
                type        => 'boolean',
                description =>
'Add a subtotal row for every combination of group_by and a grand total.',
            },
            grouping_sets => {
                type     => 'array',
                minItems => 1,
                items    => {
                    type  => 'array',
                    items => { type => 'integer', minimum => 0 }
                },
                description =>
'The grouping sets to return, each a list of positions in group_by; '
                  . 'an empty list is the grand total. With rollup, cube or grouping_sets the result '
                  . 'gains a last column, grouping: a bit mask, first group highest, with 1 for each '
                  . 'group a row leaves out.',
            },
            limit => {
                type    => 'integer',
                minimum => 0,
                maximum => $self->max_limit,
                default => $self->default_limit,
            },
            offset => {
                type    => 'integer',
                minimum => 0,
                maximum => $self->max_offset,
                default => 0
            },
            as_of    => $self->_as_of_schema,
            timezone => {
                type        => 'string',
                description =>
'IANA timezone for instants and calendar operations; defaults to the trusted host default_timezone, then the connection session zone (UTC on UTC-only adapters).',
                example => 'America/New_York',
            },
            row_format => {
                type        => 'string',
                enum        => [qw(arrays objects)],
                default     => 'arrays',
                description =>
                  'Shape used for root rows and nested subtable rows.',
            },
        },
    };
    $openapi->{components}{schemas}{SelectoSelection} = {
        type                 => 'object',
        additionalProperties => JSON::PP::false,
        required             => ['field'],
        properties           => {
            field => { type => 'string' },
            alias => {
                type    => 'string',
                pattern => '^[A-Za-z_][A-Za-z0-9_]*$',
            },
            format => {
                type => 'string',
                enum => [ map { $_->{id} } @{ Selecto::DateFormat->choices } ],
            },
        },
    };
    $openapi->{components}{schemas}{SelectoSubtableSelection} = {
        type        => 'array',
        minItems    => 1,
        maxItems    => $self->max_fields,
        description =>
'Stable primary-key order; each collection must fit the configured per-parent limit or the request is refused. Successful subtable metadata includes limit and complete=true.',
        'x-selecto-max-rows-per-parent' =>
          $self->limits->get('max_collection_rows'),
        items => {
            oneOf => [
                { type   => 'string' },
                { '$ref' => '#/components/schemas/SelectoSelection' },
            ],
        },
    };
    $openapi->{components}{schemas}{SelectoFilterAst} = {
        type        => 'array',
        minItems    => 2,
        description =>
'Portable filter AST (Selecto::Expression::from_filter_ast), including ["exists", PATH] and ["exists", PATH, FILTER]. Inner fields are target-relative; nested boolean/exists nodes share the handler filter limits. Every inner field and relationship probe must be public.',
    };
    $openapi->{components}{schemas}{SelectoFilter} = {
        type                       => 'object',
        additionalProperties       => JSON::PP::false,
        required                   => [qw(field op)],
        'x-selecto-date-shortcuts' => Selecto::DateShortcut->choices,
        description                =>
'on matches an absolute local calendar period with inclusive start and exclusive next start; UTC/epoch fields use the effective read timezone (request, host default, then connection); SQLite and UTC-only adapters default to UTC; gaps match nothing and folds include both occurrences; date fields accept year/month/day only; as_of does not move it.',
        allOf => [
            {
                if => {
                    properties => { op => { const => 'on' } },
                    required   => ['op']
                },
                then => {
                    required   => ['value'],
                    properties => {
                        value => {
                            type    => 'string',
                            pattern =>
'^[0-9]{4}(-[0-9]{2}(-[0-9]{2}([T ][0-9]{2}(:[0-9]{2})?)?)?)?$',
                        }
                    }
                },
            }
        ],
        properties => {
            field => { type => 'string' },
            op    => {
                type => 'string',
                enum => [
                    qw(eq ne gt gte lt lte between date_shortcut on in not_in is_null not_null
                      starts_with starts_with_ci text_contains text_contains_ci ends_with ends_with_ci)
                ],
            },
            value => {},
            end   => {},
        },
    };
    $openapi->{components}{schemas}{SelectoOrder} = {
        type                 => 'object',
        additionalProperties => JSON::PP::false,
        required             => ['field'],
        properties           => {
            field     => { type => 'string' },
            direction => {
                type    => 'string',
                enum    => [qw(asc desc)],
                default => 'asc',
            },
        },
    };
    my $write_path = $api->base_path . '/write';
    $openapi->{paths}{$write_path}{post}{summary} =
      'Run a governed domain write';
    $openapi->{paths}{$write_path}{post}{requestBody} = {
        required => JSON::PP::true,
        content  => {
            'application/json' => {
                schema => { '$ref' => '#/components/schemas/SelectoWrite' },
            }
        },
    };
    $openapi->{components}{schemas}{SelectoWrite} = {
        type                 => 'object',
        additionalProperties => JSON::PP::false,
        required             => ['operation'],
        properties           => {
            operation =>
              { type => 'string', enum => [qw(insert update upsert delete)] },
            assignments => {
                type        => 'object',
                description =>
                  'Root fields and values permitted by writes.fields.',
            },
            filters => {
                type     => 'array',
                maxItems => $self->max_filters,
                items    =>
                  { '$ref' => '#/components/schemas/SelectoWriteFilter' },
            },
            expected_count => {
                type    => 'integer',
                minimum => 1,
                maximum => $self->max_write_count,
                default => 1,
            },
            returning => { type => 'array', items => { type => 'string' } },
            conflict_target =>
              { type => 'array', minItems => 1, items => { type => 'string' } },
            upsert_update_fields =>
              { type => 'array', minItems => 1, items => { type => 'string' } },
            row_revision => {
                type        => [ 'string', 'number', 'null' ],
                description =>
'The row revision returned by a row/resource read. Applies to update and delete.'
            },
        },
    };
    require Selecto::API::NestedInsert;
    my $relationships =
      Selecto::API::NestedInsert->admitted( $api->{_source_domain} );
    if ( keys %$relationships ) {
        my $assignments =
          $openapi->{components}{schemas}{SelectoWrite}{properties}
          {assignments};
        $assignments->{description} =
            'Root fields and values permitted by writes.fields. On insert, '
          . 'each relationship below takes an array of new owned child rows, '
          . 'written with the root row in one transaction.'
          . (
            ( grep { $_->{admits_delta} } values %$relationships )
            ? ' On update, a relationship whose x-selecto-operations include '
              . 'update takes an object of explicit create, update and delete '
              . 'arrays; a request may change child rows alone.'
            : ''
          );
        $assignments->{properties} = {
            map {
                (
                    $_ => Selecto::API::NestedInsert->schema(
                        $relationships->{$_}
                    )
                )
            } sort keys %$relationships
        };
        $assignments->{'x-selecto-max-relationships'} =
          $Selecto::API::NestedInsert::MAX_RELATIONSHIPS;
    }
    $openapi->{components}{schemas}{SelectoWriteFilter} = {
        type                 => 'object',
        additionalProperties => JSON::PP::false,
        required             => [qw(field op)],
        properties           => {
            field => { type => 'string' },
            op    => {
                type => 'string',
                enum => [qw(eq ne gt gte lt lte in is_null not_null)]
            },
            value => {},
        },
    };
    my $row_versioned = $self->_row_versioned( $api->{_source_domain} );
    $self->_describe_aggregate_version($api)
      if $self->versioner || $row_versioned;

    if ($row_versioned) {
        my $fields = $openapi->{'x-selecto'}{fields};
        push @$fields,
          {
            path  => 'aggregate_version',
            type  => 'string',
            label => 'Aggregate Version'
          }
          unless grep { $_->{path} eq 'aggregate_version' } @$fields;
        $openapi->{paths}{$write_path}{post}{parameters} = [
            {
                in          => 'header',
                name        => 'If-Match',
                required    => JSON::PP::false,
                schema      => { type => 'string' },
                description =>
'One strong quoted row_revision for update/delete; must agree with a body token. Wildcards, weak tags and tag lists are refused.',
            }
        ];
        $openapi->{paths}{$write_path}{post}{responses}{412} = { description =>
              'stale_revision: the row changed or is unavailable' };
        $openapi->{paths}{$write_path}{post}{responses}{428} = { description =>
              'row_revision_required: supply If-Match or body row_revision' };
        if ( $api->resources ) {
            $openapi->{paths}{ $api->base_path . '/resources/{id}' }{get}
              {responses}{200}{headers}{ETag}{description} =
'The row revision as a strong quoted tag, when its characters are ETag-safe';
        }
    }
    return $api;
}

my %GOVERNED_WRITE_PROPERTIES = map { $_ => 1 } qw(
  operation assignments filters expected_count returning conflict_target
  upsert_update_fields relationships
);
my %WRITE_OPERATIONS = map { $_ => 1 } qw(insert update upsert delete);

# Names each SelectoWrite schema received from describe_write_property, so a
# host may describe its own property again but never replace one the API set.
Hash::Util::FieldHash::fieldhash( my %HOST_WRITE_PROPERTIES );

# A host write handler's own request property beside the governed contract
# (an order's vehicles, say), published on the SelectoWrite schema so API
# consoles can offer it. The host's handler still owns its validation.
sub describe_write_property ( $self, $api, $name, $schema, %options ) {
    my $openapi = $api->openapi_document;
    my $write   = $openapi->{components}{schemas}{SelectoWrite};
    Selecto::Error->throw( 'invalid_api_host',
        'describe_openapi must run before describe_write_property' )
      unless ref($write) eq 'HASH' && ref( $write->{properties} ) eq 'HASH';
    Selecto::Error->throw(
        'invalid_api_host',
        'write property name must be an identifier',
        { name => $name }
      )
      unless defined($name)
      && !ref($name)
      && $name =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
    Selecto::Error->throw( 'invalid_api_host',
        "write property $name is part of the governed request" )
      if $GOVERNED_WRITE_PROPERTIES{$name};
    Selecto::Error->throw( 'invalid_api_host',
        "write property $name is already part of the write schema" )
      if exists $write->{properties}{$name}
      && !$HOST_WRITE_PROPERTIES{$write}{$name};
    Selecto::Error->throw( 'invalid_api_host',
        'write property schema must be an object' )
      unless ref($schema) eq 'HASH';
    my %property = %$schema;

    if ( defined( my $operations = $options{operations} ) ) {
        Selecto::Error->throw( 'invalid_api_host',
            'write property operations must be write operations' )
          unless ref($operations) eq 'ARRAY'
          && @$operations
          && !grep { !defined($_) || ref($_) || !$WRITE_OPERATIONS{$_} }
          @$operations;
        $property{'x-selecto-operations'} = [@$operations];
    }
    if ( defined( my $examples = $options{examples} ) ) {
        Selecto::Error->throw( 'invalid_api_host',
            'write property examples are keyed by operation' )
          unless ref($examples) eq 'HASH' && !grep { !$WRITE_OPERATIONS{$_} }
          keys %$examples;
        $property{'x-selecto-examples'} = {%$examples};
    }
    if ( defined( my $choices = $options{choices} ) ) {
        Selecto::Error->throw( 'invalid_api_host',
            'write property choices are {label, value} examples' )
          unless ref($choices) eq 'ARRAY' && !grep {
                 ref($_) ne 'HASH'
              || !defined( $_->{label} )
              || ref( $_->{label} )
              || !length( $_->{label} )
              || !exists( $_->{value} )
              || keys(%$_) != 2
          } @$choices;
        $property{'x-selecto-example-choices'} = [ map { +{%$_} } @$choices ];
    }
    if ( defined( my $replaces = $options{replaces} ) ) {
        my $columns =
          ref( $api->domain->{source} ) eq 'HASH'
          ? $api->domain->{source}{columns}
          : undef;
        Selecto::Error->throw( 'invalid_api_host',
            'write property replaces root domain fields' )
          unless ref($replaces) eq 'ARRAY'
          && @$replaces
          && ref($columns) eq 'HASH'
          && !grep { !defined($_) || ref($_) || !exists( $columns->{$_} ) }
          @$replaces;

        # The published document lists only public fields; naming a withheld
        # one here would publish it.
        my $domain = $api->{_source_domain};
        if (
            my ($withheld) =
            grep { !$domain->field_is_public($_) } @$replaces
          )
        {
            Selecto::Error->throw(
                'invalid_api_host',
                'write property replaces only public fields',
                { field => "$withheld" }
            );
        }
        $property{'x-selecto-replaces'} = [@$replaces];
    }
    $property{description} = "$options{description}"
      if defined $options{description};
    $write->{properties}{$name} = \%property;
    $HOST_WRITE_PROPERTIES{$write}{$name} = 1;
    return $api;
}

# The virtual aggregate_version column: selectable on queries and returned by
# resource reads, never filterable, sortable or writable.
sub _describe_aggregate_version ( $self, $api ) {
    my $source = $api->domain->{source};
    return
         unless ref($source) eq 'HASH'
      && ref( $source->{columns} ) eq 'HASH'
      && !exists( $source->{columns}{aggregate_version} );
    push @{ $source->{fields} }, 'aggregate_version';
    $source->{columns}{aggregate_version} = {
        type       => 'string',
        label      => 'Aggregate Version',
        read_only  => JSON::PP::true,
        filterable => JSON::PP::false,
        sortable   => JSON::PP::false,
    };
    my $hidden =
      ( $api->domain->{components} //= {} )->{filter_picker_hidden_paths} //=
      [];
    push @$hidden, 'aggregate_version'
      unless grep { ( $_ // '' ) eq 'aggregate_version' } @$hidden;
}

sub _write_filters ( $self, $domain, $filters ) {
    Selecto::Error->throw( 'invalid_api_write', 'filters must be an array' )
      unless ref($filters) eq 'ARRAY';
    Selecto::Error->throw( 'invalid_api_write', 'Too many filters' )
      if @$filters > $self->max_filters;
    my $state = { comparisons => 0 };
    my @expressions;
    for my $filter (@$filters) {
        push @expressions,
          $self->_write_filter_node( $domain, $filter, 0, 0, $state );
    }
    return @expressions;
}

sub _assert_write_filter_value_type ( $raw, $col_type, $field ) {
    return unless defined $raw;
    my $t = lc( $col_type // 'string' );
    my $is_bool = blessed($raw) && JSON::PP::is_bool($raw);
    if ( $t eq 'boolean' ) {
        Selecto::Error->throw(
            'invalid_api_write',
            "filter value for boolean field $field must be a boolean",
            { field => $field }
        ) unless $is_bool;
        return;
    }
    if ($is_bool) {
        Selecto::Error->throw(
            'invalid_api_write',
            "filter value for $t field $field cannot be boolean",
            { field => $field }
        );
    }
    require Selecto::RuleTest;
    my $rk = Selecto::RuleTest::kind($raw);
    if ( $t eq 'integer' || $t eq 'bigint' ) {
        if ( $rk eq 'number' && "$raw" =~ /\A-?(?:0|[1-9][0-9]*)\z/ ) {
            return;
        }
        # Allow decimal-digit string only for large bigint (> 2^53) if strictly digits,
        # but reject non-integer text like "x" or "12.5" (and reject text on integer).
        if ( $t eq 'bigint' && $rk eq 'text' && "$raw" =~ /\A-?(?:0|[1-9][0-9]*)\z/ && length("$raw") > 15 ) {
            return;
        }
        Selecto::Error->throw(
            'invalid_api_write',
            "filter value for $t field $field must be an integer",
            { field => $field }
        );
    }
    if ( $t eq 'decimal' || $t eq 'float' ) {
        return if $rk eq 'number';
        return
          if $t eq 'decimal'
          && $rk eq 'text'
          && "$raw" =~ /\A-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?\z/;
        Selecto::Error->throw(
            'invalid_api_write',
            "filter value for $t field $field must be numeric",
            { field => $field }
        );
    }
    if ( $t eq 'string' || $t eq 'text' || $t eq 'citext' ) {
        Selecto::Error->throw(
            'invalid_api_write',
            "filter value for $t field $field must be a string",
            { field => $field }
        ) unless $rk eq 'text';
        return;
    }
    if ( $t eq 'date' ) {
        Selecto::Error->throw(
            'invalid_api_write',
            "filter value for date field $field must be an ISO date string",
            { field => $field }
        ) unless $rk eq 'text' && "$raw" =~ /\A\d{4}-\d{2}-\d{2}\z/;
        return;
    }
    return;
}

sub _write_filter_node ( $self, $domain, $filter, $depth, $negated, $state ) {
    _write_object( $filter, 'write filter' );
    my $is_group = exists( $filter->{all} ) || exists( $filter->{any} ) || exists( $filter->{not} );
    if ($is_group) {
        Selecto::Error->throw( 'invalid_api_write',
            'write filter group nesting exceeds limit' )
          if $depth >= 10;
        my @gkeys = grep { exists $filter->{$_} } qw(all any not);
        Selecto::Error->throw( 'invalid_api_write',
            'write filter group must specify exactly one of all, any, or not' )
          if @gkeys != 1 || keys(%$filter) != 1;
        my $gkind = $gkeys[0];
        if ( $gkind eq 'not' ) {
            my $inner =
              $self->_write_filter_node( $domain, $filter->{not},
                $depth + 1, !$negated, $state );
            return Selecto::Expression->not($inner);
        }
        my $items = $filter->{$gkind};
        Selecto::Error->throw( 'invalid_api_write',
            "write filter $gkind must be a non-empty array" )
          unless ref($items) eq 'ARRAY' && @$items;
        my @subs = map {
            $self->_write_filter_node( $domain, $_, $depth + 1, $negated, $state )
        } @$items;
        return $gkind eq 'all'
          ? Selecto::Expression->all( \@subs )
          : Selecto::Expression->any( \@subs );
    }
    Selecto::Error->throw( 'invalid_api_write', 'Too many write filter comparisons' )
      if ++$state->{comparisons} > 1000;
    _write_reject_unknown( $filter, [qw(field op value end)], 'write filter' );
    my $field =
      _write_required_string( $filter->{field}, 'write filter field' );
    Selecto::Error->throw(
        'invalid_api_write',
        'write filters must use root domain fields',
        { field => $field },
    ) if $field =~ /\./;
    my $field_def = _public_field_definition( $domain, $field );
    _visible_field_definition( $domain, $field, 'filter' )
      unless $self->{_host_fields};
    my $col_type = lc( ( ref($field_def) eq 'HASH' ? $field_def->{type} : undef ) // 'string' );
    my $is_v3    = $domain->schema_version == 3;
    my $operator =
      lc _write_required_string( $filter->{op}, 'write filter operator' );
    $self->_assert_comparable( $domain, $field, $operator );
    my $operand = Selecto::Expression->field($field);

    if ( $operator =~ /\A(?:starts_with|ends_with|text_contains)(?:_ci)?\z/ ) {
        my $is_text_type =
          $col_type =~ /\A(?:string|text|citext)\z/
          || ( !$is_v3
            && $col_type =~
            /\A(?:varchar|char|character(?:\s+varying)?)(?:\s*\(\d+\))?\z/ );
        Selecto::Error->throw(
            'invalid_api_write',
            "$operator is only valid on text fields",
            { field => $field, op => $operator }
        ) unless $is_text_type;
    }
    if ( $operator =~ /\A(?:gt|gte|lt|lte|between)\z/ ) {
        Selecto::Error->throw(
            'invalid_api_write',
            "$operator is not valid on $col_type fields",
            { field => $field, op => $operator }
        ) if $col_type =~ /\A(?:boolean|json|jsonb|array)\z/;
    }

    if ( $operator eq 'is_null' || $operator eq 'not_null' ) {
        Selecto::Error->throw( 'invalid_api_write',
            "$operator filter does not accept value or end" )
          if exists( $filter->{value} ) || exists( $filter->{end} );
        return Selecto::Expression->can($operator)
          ->( 'Selecto::Expression', $operand );
    }
    if ( $operator eq 'between' ) {
        Selecto::Error->throw( 'invalid_api_write',
            'between filter requires value and end' )
          unless exists( $filter->{value} ) && exists( $filter->{end} );
        _assert_write_filter_value_type( $filter->{value}, $col_type, $field )
          if $is_v3;
        _assert_write_filter_value_type( $filter->{end}, $col_type, $field )
          if $is_v3;
        my $lo = _write_value( $filter->{value}, 'between start' );
        my $hi = _write_value( $filter->{end},   'between end' );
        return Selecto::Expression->eq( $operand, undef )
          if !defined($lo) || !defined($hi);
        return Selecto::Expression->between( $operand, $lo, $hi );
    }
    Selecto::Error->throw( 'invalid_api_write',
        "$operator filter does not accept end" )
      if exists $filter->{end};
    if ( $operator eq 'in' || $operator eq 'not_in' ) {
        my $values = $filter->{value};
        Selecto::Error->throw( 'invalid_api_write',
            "$operator filter value must be an array",
        ) unless ref($values) eq 'ARRAY';
        Selecto::Error->throw( 'invalid_api_write',
            'Too many in filter values' )
          if @$values > $self->max_filter_values;
        if ( !@$values ) {
            Selecto::Error->throw( 'invalid_api_write',
                "$operator filter value must be a non-empty array" )
              if $operator eq 'not_in' || $negated;
            # Empty `in` in positive position matches nothing (even under double negation).
            return Selecto::Expression->all(
                [ Selecto::Expression->is_null($operand), Selecto::Expression->not_null($operand) ]
            ) if $is_v3;
            Selecto::Error->throw( 'invalid_api_write',
                'in filter value must be a non-empty array' );
        }
        my $total    = 0;
        my $has_null = 0;
        my @non_null;
        for my $raw_v (@$values) {
            _assert_write_filter_value_type( $raw_v, $col_type, $field )
              if $is_v3;
            my $v = _write_value( $raw_v, "$operator filter item" );
            if ( !defined $v ) {
                $has_null = 1;
                next;
            }
            $total +=
              $self->limits->check_bytes( 'max_value_bytes',
                $v, 'invalid_api_write', "$operator filter item" );
            $self->limits->check_count(
                'max_parameter_bytes', $total,
                'invalid_api_write',   "$operator filter bytes"
            );
            push @non_null, $v;
        }
        if ( $operator eq 'not_in' ) {
            if ($has_null) {
                return @non_null
                  ? Selecto::Expression->not(
                    Selecto::Expression->any(
                        [
                            Selecto::Expression->in( $operand, \@non_null ),
                            Selecto::Expression->eq( $operand, undef ),
                        ]
                    )
                  )
                  : Selecto::Expression->eq( $operand, undef );
            }
            return Selecto::Expression->not_in( $operand, \@non_null );
        }
        if ($has_null) {
            return @non_null
              ? Selecto::Expression->any(
                [
                    Selecto::Expression->in( $operand, \@non_null ),
                    Selecto::Expression->eq( $operand, undef ),
                ]
              )
              : Selecto::Expression->eq( $operand, undef );
        }
        return Selecto::Expression->in( $operand, \@non_null );
    }
    if ( $operator =~ /\A(?:starts_with|ends_with|text_contains)(?:_ci)?\z/ ) {
        _assert_write_filter_value_type( $filter->{value}, $col_type, $field )
          if $is_v3;
        my $v = _write_value( $filter->{value}, 'write filter value' );
        return Selecto::Expression->eq( $operand, undef )
          unless defined $v;
        return Selecto::Expression->can($operator)
          ->( 'Selecto::Expression', $operand, $v );
    }
    Selecto::Error->throw( 'invalid_api_write',
        "Unsupported write filter operator $operator",
    ) unless $operator =~ /\A(?:eq|ne|gt|gte|lt|lte)\z/;
    _assert_write_filter_value_type( $filter->{value}, $col_type, $field )
      if $is_v3;
    my $val = _write_value( $filter->{value}, 'write filter value' );
    return Selecto::Expression->eq( $operand, undef )
      if !defined($val) && $is_v3;
    return Selecto::Expression->can($operator)->(
        'Selecto::Expression', $operand, $val,
    );
}

sub _write_value ( $value, $label ) {
    return $value ? 1 : 0 if blessed($value) && JSON::PP::is_bool($value);
    Selecto::Error->throw( 'invalid_api_write', "$label must be a JSON scalar" )
      if ref($value);
    return $value;
}

sub _required_write_value_missing ( $assignments, $field ) {
    return 1 unless exists $assignments->{$field};
    my $value = $assignments->{$field};
    return 1 unless defined $value;
    return 1 if !ref($value) && "$value" =~ /\A\s*\z/;
    return 0;
}

sub _write_assignment_value ( $value, $field, $definition ) {
    my $normalized = _write_value( $value, "assignment $field" );
    return $normalized unless defined $normalized;
    my $type = lc( $definition->{type} // 'string' );
    if ( $type eq 'date' ) {
        my ( $year, $month, $day ) =
          "$normalized" =~ /\A(\d{4})-(\d{2})-(\d{2})\z/;
        my @days = ( 0, 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 );
        $days[2] = 29
          if defined($year)
          && ( $year % 400 == 0 || ( $year % 4 == 0 && $year % 100 != 0 ) );
        Selecto::Error->throw(
            'invalid_api_write',
            "assignment $field must be an ISO date (YYYY-MM-DD) or null",
            {
                field    => $field,
                type     => $type,
                expected => 'YYYY-MM-DD or null'
            },
          )
          unless defined($year)
          && $month >= 1
          && $month <= 12
          && $day >= 1
          && $day <= $days[$month];
    }
    return $normalized;
}

sub _write_object ( $value, $label ) {
    Selecto::Error->throw( 'invalid_api_write', "$label must be an object" )
      unless ref($value) eq 'HASH';
    return $value;
}

sub _write_reject_unknown ( $value, $allowed, $label ) {
    my %allowed = map       { $_ => 1 } @$allowed;
    my @unknown = sort grep { !$allowed{$_} } keys %$value;
    Selecto::Error->throw(
        'invalid_api_write',
        "$label contains unsupported properties",
        { properties => \@unknown },
    ) if @unknown;
}

sub _write_required_string ( $value, $label ) {
    Selecto::Error->throw( 'invalid_api_write',
        "$label must be a non-empty string" )
      if !defined($value) || ref($value) || "$value" eq '';
    return "$value";
}

sub _write_string_array ( $value, $label, $maximum, $required = 0 ) {
    Selecto::Error->throw( 'invalid_api_write', "$label must be an array" )
      unless ref($value) eq 'ARRAY';
    Selecto::Error->throw( 'invalid_api_write', "$label must not be empty" )
      if $required && !@$value;
    Selecto::Error->throw( 'invalid_api_write', "Too many $label entries" )
      if @$value > $maximum;
    my @fields = map { _write_required_string( $_, "$label entry" ) } @$value;

    # Conflict targets have an exact ordered identity. Preserve duplicates so
    # the common governed-write validator refuses them instead of silently
    # turning the request into a different, declared target.
    return @fields if $label eq 'conflict_target';
    my %seen;
    return grep { !$seen{$_}++ } @fields;
}

sub _write_bounded_integer ( $value, $label, $minimum, $maximum ) {
    Selecto::Error->throw( 'invalid_api_write', "$label must be an integer" )
      unless defined($value) && !ref($value) && "$value" =~ /\A\d+\z/;
    my $integer = int($value);
    Selecto::Error->throw( 'invalid_api_write', "$label is below its minimum" )
      if $integer < $minimum;
    Selecto::Error->throw( 'invalid_api_write', "$label exceeds its maximum" )
      if defined($maximum) && $integer > $maximum;
    return $integer;
}

# Public API write grants. Both fail closed: a missing grant is the strict
# default (one row, no returning) and a malformed grant admits nothing.
sub _api_count_granted ( $spec, $count ) {
    return $count == 1 unless defined $spec->{expected_cardinality};
    my $bounds = eval {
        Selecto::Write::Policy->cardinality_bounds(
            $spec->{expected_cardinality} );
    };
    Selecto::Error->throw( 'invalid_api_write',
        'operation expected_cardinality grant is invalid' )
      unless ref($bounds) eq 'ARRAY';
    my ( $minimum, $maximum ) = @$bounds;
    return $count >= $minimum && ( !defined($maximum) || $count <= $maximum );
}

sub _api_returning_ungranted ( $spec, $fields ) {
    return () unless @$fields;
    my $grant =
      eval { Selecto::Write::Policy->normalize_returning( $spec->{returning} ) };
    Selecto::Error->throw( 'invalid_api_write',
        'operation returning grant is invalid' )
      unless defined $grant;
    return () if !ref($grant) && $grant eq 'all';
    my %granted = ref($grant) eq 'ARRAY' ? map { ( $_ => 1 ) } @$grant : ();
    return grep { !$granted{$_} } @$fields;
}

sub _filters ( $self, $domain, $filters ) {
    Selecto::Error->throw( 'invalid_api_query', 'filters must be an array' )
      unless ref($filters) eq 'ARRAY';
    Selecto::Error->throw( 'invalid_api_query', 'Too many filters' )
      if @$filters > $self->max_filters;
    my $leaves = 0;
    local $self->{_filter_budget} = Selecto::OperationBudget->new(
        limits => $self->limits,
        code   => 'invalid_query'
    );
    return map { $self->_filter_entry( $domain, $_, 0, \$leaves ) } @$filters;
}

# One filter, or (filter_groups) an {any => [...]} or {all => [...]} group of
# filters and groups. Every leaf counts against max_filters.
sub _filter_entry ( $self, $domain, $filter, $depth, $leaves ) {
    if ( ref($filter) eq 'ARRAY' ) {
        my $budget = $self->{_filter_budget} // Selecto::OperationBudget->new(
            limits => $self->limits,
            code   => 'invalid_query'
        );
        my $expression =
          Selecto::Expression->from_filter_ast( $filter, 0, $budget );
        Selecto::Expression->validate_references( $domain, $expression,
            public => 1 );
        my @fields = Selecto::Expression->field_references($expression);
        _visible_field_definition( $domain, $_, 'filter' ) for @fields;
        $self->_assert_ast_comparable( $domain, $expression );
        $self->_admit_filter_ast( $expression, $depth, $leaves );
        return $expression;
    }
    Selecto::Error->throw( 'invalid_query',
        'exists requires the portable filter AST' )
      if ref($filter) eq 'HASH' && ( $filter->{op} // '' ) eq 'exists';
    if ( $self->filter_groups && _is_filter_group($filter) ) {
        _reject_unknown( $filter, [qw(any all)], 'filter group' );
        my $conjunction = exists $filter->{any} ? 'any' : 'all';
        my $members     = $filter->{$conjunction};
        Selecto::Error->throw( 'invalid_api_query',
            'filter group must be a non-empty array' )
          unless ref($members) eq 'ARRAY' && @$members;
        Selecto::Error->throw( 'invalid_api_query',
            'filter groups are nested too deeply' )
          if $depth >= $self->max_filter_depth;
        my @expressions =
          map { $self->_filter_entry( $domain, $_, $depth + 1, $leaves ) }
          @$members;
        return $expressions[0] if @expressions == 1;
        return Selecto::Expression->$conjunction( \@expressions );
    }
    Selecto::Error->throw( 'invalid_api_query', 'Too many filters' )
      if ++$$leaves > $self->max_filters;
    return $self->_filter_leaf( $domain, $filter );
}

# Count AST predicates under the same public limits as object filter groups.
sub _admit_filter_ast ( $self, $node, $level, $leaves ) {
    Selecto::Error->throw( 'invalid_query', 'filters are nested too deeply' )
      if $level > $self->max_filter_depth;
    my ( $kind, $args ) = ( $node->kind, $node->arguments );
    if ( $kind eq 'and' || $kind eq 'or' ) {
        $self->_admit_filter_ast( $_, $level + 1, $leaves ) for @{ $args->[0] };
        return;
    }
    if ( $kind eq 'not' ) {
        $self->_admit_filter_ast( $args->[0], $level + 1, $leaves );
        return;
    }
    Selecto::Error->throw( 'invalid_query', 'Too many filters' )
      if ++$$leaves > $self->max_filters;
    $self->_admit_filter_ast( $args->[1], $level + 1, $leaves )
      if $kind eq 'exists' && @$args == 2;
}

sub _filter_leaf ( $self, $domain, $filter ) {
    _object( $filter, 'filter' );
    return $self->_derived_group_leaf( $domain, $filter )
      if $self->explorer_extensions && exists $filter->{format};
    _reject_unknown( $filter, [qw(field op value end)], 'filter' );
    my $field       = _required_string( $filter->{field}, 'filter field' );
    my $operator    = lc _required_string( $filter->{op}, 'filter operator' );
    my $choice      = $domain->components->{filter_choices}{$field};
    my $conditional = ref($choice) eq 'HASH' ? $choice->{conditional} : undef;
    if ( ref($conditional) eq 'HASH' ) {
        Selecto::Error->throw( 'invalid_api_query',
            "Unsupported filter operator $operator" )
          unless $operator =~ /\A(?:eq|ne|in|not_in|is_null|not_null)\z/;
        my $definition = $domain->resolve( $conditional->{present_field} );
        my $present =
          $self->_query_filter_expression( $filter, $operator, $definition,
            Selecto::Expression->field( $conditional->{present_field} ),
          );
        my $absent =
          $self->_query_filter_expression( $filter, $operator, $definition,
            Selecto::Expression->field( $conditional->{absent_field} ),
          );

        # A choice filter may read internal fields, but only through the
        # choices the domain declares: any other value, or a null test,
        # would probe their values.
        if ( grep { !$domain->field_is_public( $conditional->{$_} ) }
            qw(when_field present_field absent_field) )
        {
            my %declared =
              map { ( "$_->{value}" => 1 ) } @{ $choice->{choices} // [] };
            my @values =
              $operator =~ /\A(?:in|not_in)\z/
              ? @{ $filter->{value} }
              : ( $filter->{value} );
            Selecto::Error->throw(
                'field_not_public',
                'Filter value is not a declared choice',
                { field => "$field" },
              )
              if $operator =~ /\A(?:is_null|not_null)\z/
              || grep { !defined($_) || ref($_) || !$declared{"$_"} } @values;
        }
        my $when = Selecto::Expression->field( $conditional->{when_field} );
        my $cond_expr = Selecto::Expression->any(
            [
                Selecto::Expression->all(
                    [ Selecto::Expression->not_null($when), $present, ]
                ),
                Selecto::Expression->all(
                    [ Selecto::Expression->is_null($when), $absent, ]
                ),
            ]
        );
        $cond_expr->{_domain_authored} = 1;
        return $cond_expr;
    }
    my $definition = _visible_field_definition( $domain, $field, 'filter' );
    $self->_assert_comparable( $domain, $field, $operator );
    my $operand =
      $definition->{type} eq 'epoch_datetime' && $operator ne 'on'
      ? Selecto::Expression->epoch_datetime($field)
      : Selecto::Expression->field($field);
    return $self->_query_filter_expression( $filter, $operator, $definition,
        $operand, );
}

# explorer_extensions: {field, format, op => eq|is_null, value}, the field's
# value in a group format (Selecto::DateFormat) equals value, or is null.
sub _derived_group_leaf ( $self, $domain, $filter ) {
    _reject_unknown( $filter, [qw(field format op value)], 'filter' );
    my $field      = _required_string( $filter->{field}, 'filter field' );
    my $operator   = lc _required_string( $filter->{op}, 'filter operator' );
    my $definition = _visible_field_definition( $domain, $field, 'filter' );
    $self->_assert_comparable( $domain, $field, $operator );
    my $expression = $self->_formatted_field( $definition, $field,
        _required_string( $filter->{format}, 'filter format' ) );
    if ( $operator eq 'is_null' ) {
        Selecto::Error->throw( 'invalid_api_query', 'is_null takes no value' )
          if exists $filter->{value};
        return Selecto::Expression->is_null($expression);
    }
    Selecto::Error->throw( 'invalid_api_query',
        'derived group filters use eq or is_null' )
      unless $operator eq 'eq';
    my $value = $filter->{value};
    Selecto::Error->throw( 'invalid_api_query',
        'derived group filter value must be a string' )
      if !defined($value) || ref($value);
    return Selecto::Expression->eq( $expression, "$value" );
}

# datetime_format of a temporal field; instants convert to the explorer zone.
sub _formatted_field ( $self, $definition, $field, $format ) {
    Selecto::Error->throw(
        'invalid_api_query',
        'format is not available',
        { format => $format }
    ) unless Selecto::DateFormat::valid($format);
    my $type = $definition->{type} // '';
    Selecto::Error->throw(
        'invalid_api_query',
        'format requires a date or time field',
        { field => $field, format => $format }
    ) unless $type =~ /(?:date|time)/i;
    my $expression = Selecto::Expression->field($field);
    $expression = Selecto::Expression->epoch_datetime($expression)
      if $type eq 'epoch_datetime';
    return Selecto::Expression->datetime_format(
        $expression,
        $format,
        (
            $type =~ /\A(?:utc_datetime|epoch_datetime)\z/
              && defined( $self->explorer_timezone )
            ? ( timezone => $self->explorer_timezone )
            : ()
        )
    );
}

# explorer_extensions group_by entries: a field path, or an object with an
# alias and one of format (a Selecto::DateFormat), ranges ([{where =>
# [[op, value], ...], label}], first match wins, else 'Other') or step with
# kind numeric or year (the bucket increments).
my %RANGE_OPERATOR = map { ( $_ => 1 ) } qw(eq gt gte lt lte);

# The group expression of a pivot's column, a condition for each of its values,
# and the values as they are bound.
sub _cell_tests ( $self, $domain, $cell ) {
    my $axis =
      $self->_explorer_groups( $domain, [ $cell->{group} ] )->{expressions}[0];
    my @values = @{ $cell->{values} };
    my $instant_path =
      ref( $cell->{group} ) eq 'HASH'
      && ( $cell->{group}{format} // '' ) eq 'iso8601' ? $cell->{group}{field}
      : !ref( $cell->{group} )                         ? $cell->{group}
      :                                                  undef;
    if ( defined($instant_path)
        && $domain->resolve($instant_path)->{type} eq 'utc_datetime' )
    {
        @values = map {
            my $value = $_;
            if ( defined $value ) {
                $value =~ s/ /T/;
                my ($instant) = Selecto::AsOf->_parse($value);
                $instant->set_time_zone( $self->explorer_timezone // 'UTC' );
                if ( ref( $cell->{group} ) ) {
                    my $offset = $instant->strftime('%z');
                    $offset =~ s/(..)(..)\z/$1:$2/;
                    $value = $instant->strftime('%Y-%m-%dT%H:%M:%S')
                      . (
                        ( $self->explorer_timezone // 'UTC' ) eq 'UTC'
                        ? 'Z'
                        : $offset
                      );
                }
                else { $value = $instant->strftime('%Y-%m-%d %H:%M:%S'); }
            }
            $value;
        } @values;
    }
    my @tests = map {
        defined($_)
          ? Selecto::Expression->eq( $axis, $_ )
          : Selecto::Expression->is_null($axis)
    } @values;
    return ( $axis, \@tests, @values );
}

sub _explorer_groups ( $self, $domain, $entries ) {
    Selecto::Error->throw( 'invalid_api_query',
        'group_by must be a non-empty array' )
      unless ref($entries) eq 'ARRAY' && @$entries;
    Selecto::Error->throw( 'invalid_api_query', 'Too many group_by entries' )
      if @$entries > $self->max_fields;
    my ( @expressions, %aliases, %plain, %selected, %seen );
    for my $entry (@$entries) {
        if ( !ref($entry) ) {
            my $field = _required_string( $entry, 'group_by entry' );
            _visible_field_definition( $domain, $field, 'group' );
            Selecto::Error->throw( 'invalid_api_query',
                'group_by entries must be distinct' )
              if $seen{"field:$field"}++;
            $plain{$field} = 1;
            push @expressions, Selecto::Expression->field($field);
            next;
        }
        _object( $entry, 'group_by entry' );
        _reject_unknown(
            $entry,
            [qw(field alias format ranges step kind)],
            'group_by entry'
        );
        my $field = _required_string( $entry->{field}, 'group_by field' );
        my $alias = _required_string( $entry->{alias}, 'group_by alias' );
        Selecto::Error->throw( 'invalid_api_query',
            'group_by alias must be a valid identifier' )
          unless Selecto::Identifier::valid($alias);
        Selecto::Error->throw( 'invalid_api_query',
            'group_by aliases must be distinct' )
          if exists $aliases{$alias};
        my $definition = _visible_field_definition( $domain, $field, 'group' );
        my $kinds      = grep { exists $entry->{$_} } qw(format ranges step);
        Selecto::Error->throw( 'invalid_api_query',
            'group_by entry needs one of format, ranges or step' )
          unless $kinds == 1;
        my $expression;

        if ( exists $entry->{format} ) {
            $expression = $self->_formatted_field( $definition, $field,
                _required_string( $entry->{format}, 'group_by format' ) );
        }
        elsif ( exists $entry->{ranges} ) {
            my $ranges = $entry->{ranges};
            Selecto::Error->throw( 'invalid_api_query',
                'group_by ranges must be a non-empty array' )
              unless ref($ranges) eq 'ARRAY' && @$ranges;
            my @branches = map {
                my $range = $_;
                _object( $range, 'group_by range' );
                _reject_unknown( $range, [qw(where label)], 'group_by range' );
                my $label =
                  _required_string( $range->{label}, 'group_by range label' );
                [
                    _range_condition( $field, $range->{where} ),
                    [ 'literal', $label, 'string' ]
                ];
            } @$ranges;
            $expression = Selecto::Expression->value(
                [
                    'case', @branches,
                    [ 'else', [ 'literal', 'Other', 'string' ] ]
                ],
                limits => $self->limits
            );
        }
        else {
            my $kind =
              _required_string( $entry->{kind} // '', 'group_by step kind' );
            Selecto::Error->throw( 'invalid_api_query',
                'group_by step kind must be numeric or year' )
              unless $kind eq 'numeric' || $kind eq 'year';
            my $step = $entry->{step};
            Selecto::Error->throw( 'invalid_api_query',
                'group_by step must be a positive integer' )
              unless defined($step)
              && !ref($step)
              && "$step" =~ /\A[1-9][0-9]{0,8}\z/;
            $expression =
              Selecto::Expression->bucket( Selecto::Expression->field($field),
                { kind => "${kind}_increment", increment => 0 + $step } );
        }
        $aliases{$alias} = $expression;
        $selected{ _expression_identity( $expression->as($alias) ) } = 1;
        push @expressions, $expression;
    }
    return {
        expressions => \@expressions,
        aliases     => \%aliases,
        plain       => \%plain,
        selected    => \%selected
    };
}

# A filter AST conjunction of [operator, value] bounds on one field.
sub _range_condition ( $field, $where ) {
    Selecto::Error->throw( 'invalid_api_query',
        'range bounds must be a non-empty array' )
      unless ref($where) eq 'ARRAY' && @$where;
    my @conditions = map {
        my $bound = $_;
        Selecto::Error->throw( 'invalid_api_query',
            'range bound must be [operator, value]' )
          unless ref($bound) eq 'ARRAY'
          && @$bound == 2
          && defined( $bound->[0] )
          && !ref( $bound->[0] )
          && $RANGE_OPERATOR{ $bound->[0] }
          && defined( $bound->[1] )
          && !ref( $bound->[1] );
        [ $bound->[0], $field, $bound->[1] ];
    } @$where;

    # A one-member ['and', X] would read X as its member list.
    return @conditions == 1 ? $conditions[0] : [ 'and', @conditions ];
}

sub _expression_identity ($expression) {
    return Cpanel::JSON::XS->new->canonical(1)
      ->allow_nonref(1)
      ->encode( _plain_expression($expression) );
}

sub _plain_expression ($value) {
    return {
        kind      => $value->kind,
        alias     => $value->alias_name,
        arguments => [ map { _plain_expression($_) } @{ $value->arguments } ]
      }
      if blessed($value) && $value->isa('Selecto::Expression');
    return [ map { _plain_expression($_) } @$value ] if ref($value) eq 'ARRAY';
    return { map { ( $_ => _plain_expression( $value->{$_} ) ) } keys %$value }
      if ref($value) eq 'HASH';
    return $value;
}

sub _is_filter_group ($filter) {
    return
         ref($filter) eq 'HASH'
      && ( exists( $filter->{any} ) xor exists( $filter->{all} ) )
      && !exists( $filter->{field} ) ? 1 : 0;
}

sub _query_filter_expression ( $self, $filter, $operator, $definition,
    $operand )
{
    if ( $operator =~ /\A(?:starts_with|text_contains|ends_with)(?:_ci)?\z/ ) {
        my $qtype = lc( $definition->{type} // '' );
        Selecto::Error->throw( 'invalid_api_query',
            "$operator requires a text field" )
          unless $qtype =~
          /\A(?:string|text|citext|varchar|char|character(?:\s+varying)?)(?:\s*\(\d+\))?\z/;
        return Selecto::Expression->can($operator)->(
            'Selecto::Expression', $operand,
            _literal_value( $filter->{value}, 'text filter value' ),
        );
    }
    if ( $operator eq 'is_null' || $operator eq 'not_null' ) {
        return Selecto::Expression->can($operator)
          ->( 'Selecto::Expression', $operand, );
    }
    if ( $operator eq 'in' || $operator eq 'not_in' ) {
        my $values = $filter->{value};
        Selecto::Error->throw( 'invalid_api_query',
            "$operator filter value must be a non-empty array" )
          unless ref($values) eq 'ARRAY' && @$values;
        Selecto::Error->throw( 'invalid_api_query',
            'Too many in filter values' )
          if @$values > $self->max_filter_values;
        my $total = 0;
        for my $value (@$values) {
            $total +=
              $self->limits->check_bytes( 'max_value_bytes',
                _literal_value( $value, 'in filter item' ),
                'invalid_api_query', 'in filter item' );
            $self->limits->check_count(
                'max_parameter_bytes', $total,
                'invalid_api_query',   'in filter bytes'
            );
        }
        my @values = map { _literal_value( $_, 'in filter value' ) } @$values;
        my $expression = Selecto::Expression->in( $operand, \@values );
        return $operator eq 'not_in'
          ? Selecto::Expression->not($expression)
          : $expression;
    }
    if ( $operator eq 'between' ) {
        return Selecto::Expression->between(
            $operand,
            _literal_value( $filter->{value}, 'between start' ),
            _literal_value( $filter->{end},   'between end' ),
        );
    }
    if ( $operator eq 'on' ) {
        Selecto::Error->throw( 'invalid_api_query',
            'on requires a temporal field' )
          unless ( $definition->{type} // '' ) =~
          /\A(?:date|datetime|naive_datetime|utc_datetime|epoch_datetime)\z/;
        my $expression =
          eval { Selecto::Expression->on( $operand, $filter->{value} ) };
        Selecto::Error->throw( 'invalid_api_query', "$@" ) unless $expression;
        return
          defined( $self->explorer_timezone )
          ? Selecto::Expression->new( 'on', @{ $expression->arguments },
            $self->explorer_timezone )
          : $expression;
    }
    if ( $operator eq 'date_shortcut' ) {
        Selecto::Error->throw( 'invalid_api_query',
            'date_shortcut requires a temporal field' )
          unless ( $definition->{type} // '' ) =~
          /\A(?:date|datetime|naive_datetime|utc_datetime|epoch_datetime)\z/;
        my $shortcut =
          _required_string( $filter->{value}, 'date shortcut value' );
        Selecto::Error->throw(
            'invalid_api_query',
            'Date shortcut is not available',
            { value => $shortcut }
        ) unless Selecto::DateShortcut->valid($shortcut);

        # Keep absolute instant periods intact until the adapter can reuse
        # on's gap/fold boundaries with this read's already pinned clock.
        return Selecto::Expression->date_shortcut( $operand, $shortcut )
          if ( $definition->{type} // '' ) =~
          /\A(?:utc_datetime|epoch_datetime)\z/
          && Selecto::DateShortcut->terms($shortcut)->{kind} eq 'range';
        my $shortcut_expr =
          Selecto::DateShortcut->expression( $operand, $shortcut,
            $self->today );
        $shortcut_expr->{_domain_authored} = 1 if blessed($shortcut_expr);
        return $shortcut_expr;
    }
    Selecto::Error->throw( 'invalid_api_query',
        "Unsupported filter operator $operator" )
      unless $operator =~ /\A(?:eq|ne|gt|gte|lt|lte)\z/;
    return Selecto::Expression->can($operator)->(
        'Selecto::Expression', $operand,
        _literal_value( $filter->{value}, 'filter value' ),
    );
}

sub _literal_value ( $value, $label ) {
    return $value ? 1 : 0 if blessed($value) && JSON::PP::is_bool($value);
    Selecto::Error->throw( 'invalid_api_query', "$label must be a JSON scalar" )
      if !defined($value) || ref($value);
    return $value;
}

sub _public_field_definition ( $domain, $field ) {
    my $definition = $domain->resolve($field);
    Selecto::Error->throw(
        'field_not_public',
        'Field is an internal domain dependency',
        { field => "$field" },
    ) unless $domain->field_is_public($field);
    return $definition;
}

sub _writable_field_definition ( $domain, $field ) {
    my $definition = $domain->resolve($field);
    return $definition if $domain->field_is_public($field);
    my $meta = $domain->_field_metadata_view($field);
    return $definition
      if ref($meta) eq 'HASH'
      && (
           ( JSON::PP::is_bool( $meta->{write_only} ) && ${ $meta->{write_only} } )
        || ( !ref( $meta->{write_only} ) && $meta->{write_only} )
      );
    Selecto::Error->throw(
        'field_not_public',
        'Field is an internal domain dependency',
        { field => "$field" },
    );
}

# A query that names, or reaches through the query library, an existing field
# the domain withholds is refused as hidden_field (403 through Selecto::API,
# as in the other runtimes). An unknown field still fails in resolve first.
sub _visible_field_definition ( $domain, $field, $role = undef ) {
    my $definition = $domain->resolve($field);
    _throw_hidden_field($field) unless $domain->field_is_public($field);
    if ( defined $role ) {
        my %flags = (
            filter =>
              [qw(filterable filterable? query_filterable query_filterable?)],
            sort  => [qw(sortable sortable?)],
            group => [qw(groupable groupable?)]
        );
        my $metadata = $domain->_field_metadata_view($field);
        my ($flag) = grep { exists $metadata->{$_} } @{ $flags{$role} // [] };
        Selecto::Error->throw( 'invalid_field', 'Field is unavailable.' )
          if defined($flag) && !$metadata->{$flag}
          || ( $role eq 'select' || $role eq 'group' )
          && !Selecto::API::ColumnLimits::selectable($metadata);
    }
    return $definition;
}

# A caller's filter uses only the comparators that the column lists.
sub _assert_comparable ( $self, $domain, $field, $operator ) {
    return if $self->{_host_fields};
    Selecto::Error->throw( 'invalid_field',
        'Filter operator is unavailable for this field.' )
      unless Selecto::API::ColumnLimits::comparable(
        $domain->_field_metadata_view($field), $operator );
    return;
}

# The same for each comparison of a portable filter. $prefix is the path of the
# exists that holds it.
sub _assert_ast_comparable ( $self, $domain, $node, $prefix = '' ) {
    my ( $kind, $args ) = ( $node->kind, $node->arguments );
    if ( $kind eq 'and' || $kind eq 'or' ) {
        $self->_assert_ast_comparable( $domain, $_, $prefix )
          for @{ $args->[0] };
    }
    elsif ( $kind eq 'not' ) {
        $self->_assert_ast_comparable( $domain, $args->[0], $prefix );
    }
    elsif ( $kind eq 'exists' ) {
        $self->_assert_ast_comparable( $domain, $args->[1],
            "$prefix$args->[0]." )
          if @$args == 2;
    }
    else {
        $self->_assert_comparable( $domain, "$prefix$_", $kind )
          for Selecto::Expression->field_references($node);
    }
    return;
}

sub _throw_hidden_field ($field) {
    Selecto::Error->throw(
        'hidden_field',
        'Field is not exposed.',
        { field => "$field" }
    );
}

sub _object ( $value, $label ) {
    Selecto::Error->throw( 'invalid_api_query', "$label must be an object" )
      unless ref($value) eq 'HASH';
    return $value;
}

sub _reject_unknown ( $value, $allowed, $label ) {
    my %allowed = map       { $_ => 1 } @$allowed;
    my @unknown = sort grep { !$allowed{$_} } keys %$value;
    Selecto::Error->throw(
        'invalid_api_query',
        "$label contains unsupported properties",
        { properties => \@unknown },
    ) if @unknown;
}

sub _required_string ( $value, $label ) {
    Selecto::Error->throw( 'invalid_api_query',
        "$label must be a non-empty string",
    ) if !defined($value) || ref($value) || "$value" eq '';
    return "$value";
}

sub _selection_options ($self) {
    return {
        aggregates            => $self->aggregate_selections,
        explorer              => $self->explorer_extensions,
        handler               => $self,
        groups                => $self->{_group_aliases},
        allow_internal_select => $self->{_allow_internal_select},
        any_field             => $self->_selects_any_field,
        host_columns          => $self->{_host_columns},
    };
}

# A host sets _host_fields on a handler that is given fields of the host's
# choice alone. The Explorer and the SPA set it too: they ask their own
# catalogue what a caller may use, and add fields of their own.
sub _selects_any_field ($self) {
    return $self->{_host_fields} ? 1 : 0;
}

sub _assert_selectable ( $domain, $field, $result_name, $options ) {
    return
      if $options->{any_field}
      || ( $options->{host_columns} // {} )->{$result_name};
    _visible_field_definition( $domain, $field, 'select' );
    return;
}

my %AGGREGATE_KIND = map { ( $_ => 1 ) }
  qw(count count_field count_distinct sum avg min max
  sum_zero true_count false_count true_percentage ratio_of_sums);

sub _is_aggregate_expression ($expression) {
    return
         blessed($expression)
      && $expression->isa('Selecto::Expression')
      && $AGGREGATE_KIND{ $expression->kind } ? 1 : 0;
}

sub _api_selections ( $domain, $value, $maximum, $limits, $adapter,
    $options = {} )
{
    my $adapter_name = $adapter->name;
    Selecto::Error->throw( 'invalid_api_query', 'select must be an array' )
      unless ref($value) eq 'ARRAY';
    Selecto::Error->throw( 'invalid_api_query', 'select must not be empty' )
      unless @$value;
    my ( @expressions, @subtables, %column_names, @hidden );
    my $field_count = 0;
    for my $entry (@$value) {
        if ( ref($entry) ne 'ARRAY' ) {
            my $selection =
              $options->{explorer}
              && ref($entry) eq 'HASH' && exists( $entry->{group} )
              ? _api_group_selection( $entry, $options )
              : $options->{aggregates}
              && ref($entry) eq 'HASH' && exists( $entry->{aggregate} )
              ? _api_aggregate_entry( $domain, $entry, 'select entry',
                \@hidden, $options )
              : _api_selection_entry( $domain, $entry, 'select entry',
                \@hidden, $options );
            $field_count++;
            next unless $selection;
            Selecto::Error->throw(
                'invalid_api_query',
'select entries produce duplicate result column names; provide distinct aliases',
                { column => $selection->{result_name} },
            ) if $column_names{ $selection->{result_name} }++;
            push @expressions, $selection->{flat_expression};
            next;
        }
        Selecto::Error->throw( 'invalid_api_query',
            'subtable selection must not be empty' )
          unless @$entry;
        Selecto::Error->throw( 'unsupported_feature',
            'bounded API collections require a certified dialect' )
          unless $adapter_name eq 'postgresql'
          || $adapter_name eq 'sqlite'
          || $adapter->supports('bounded_related_collections');
        my ( @fields, %nested_names, $association );
        for my $nested_entry (@$entry) {
            Selecto::Error->throw( 'invalid_api_query',
                'subtable selections cannot contain another array',
            ) if ref($nested_entry) eq 'ARRAY';
            my $selection =
              _api_selection_entry( $domain, $nested_entry,
                'subtable select entry',
                \@hidden, $options );
            $field_count++;
            next unless $selection;
            my $definition = $selection->{definition};
            Selecto::Error->throw(
                'invalid_api_query',
                'subtable fields must belong to a direct to-many association',
                { field => $selection->{field} },
              )
              unless $definition->{association}
              && @{ $definition->{associations} } == 1
              && $definition->{association}->cardinality eq 'many';
            $association //= $definition->{association_path};
            Selecto::Error->throw(
                'invalid_api_query',
                'all fields in a subtable must belong to the same association',
                { association => $association, field => $selection->{field} },
            ) unless $definition->{association_path} eq $association;
            Selecto::Error->throw(
                'invalid_api_query',
'subtable fields produce duplicate names; provide distinct aliases',
                { column => $selection->{result_name} },
            ) if $nested_names{ $selection->{result_name} }++;
            push @fields, {
                key        => $selection->{result_name},
                expression => $selection->{expression},

               # JSON decoders turn numeric literals into inexact native floats.
               # Preserve the database's decimal text before JSON aggregation.
                (
                    $definition->{type} =~
                      /\A(?:decimal|numeric|number|float|double|real)\z/i
                    ? ( stringify => 1 )
                    : ()
                ),
            };
        }
        next unless defined $association;    # every field in it is hidden
        Selecto::Error->throw(
            'invalid_api_query',
            'a subtable association collides with another result column',
            { column => $association },
        ) if $column_names{$association}++;
        my $related = $domain->resolve_association($association)->{association};
        my @primary_keys = $related->_target_primary_keys;

        # The key only orders the bounded collection and is never returned, so
        # an internal key serves this internal use.
        Selecto::Error->throw( 'invalid_api_query',
            'bounded collection requires a target primary key' )
          unless @primary_keys;
        my $child_limit = $limits->get('max_collection_rows');
        push @subtables,
          {
            limit   => $child_limit,
            column  => $association,
            columns => [ map { $_->{key} } @fields ],
          };
        my $coll_expr = Selecto::Expression->related_collection(
            $association, \@fields,
            limit    => $child_limit + 1,
            order_by => [ map { [ $_, 'asc' ] } @primary_keys ],
        )->as($association);
        $coll_expr->{_internal_order_by} = 1;
        push @expressions, $coll_expr;
    }
    Selecto::Error->throw( 'invalid_api_query', 'Too many select entries' )
      if $field_count > $maximum;

    # As in the reference handler, every other selection error (an unknown
    # field, an invalid entry) takes precedence over a hidden field.
    _throw_hidden_field( $hidden[0] ) if @hidden;
    return {
        expressions => \@expressions,
        subtables   => \@subtables,
    };
}

# aggregate_selections: {aggregate => count|count_distinct|sum|avg|min|max,
# field => ..., alias => ...}. Only count may omit the field (COUNT(*)); the
# alias is required, so a summary column is always named by the caller.
my %AGGREGATE_FUNCTION = (
    count          => 'count_field',
    count_distinct => 'count_distinct',
    sum            => 'sum',
    avg            => 'avg',
    min            => 'min',
    max            => 'max',
);

# explorer_extensions: {group => alias} selects an object group entry.
sub _api_group_selection ( $entry, $options ) {
    _reject_unknown( $entry, ['group'], 'select entry' );
    my $alias = _required_string( $entry->{group}, 'select group' );
    my $expression =
      ref( $options->{groups} ) eq 'HASH' ? $options->{groups}{$alias} : undef;
    Selecto::Error->throw(
        'invalid_api_query',
        'select group names no group_by entry',
        { group => $alias }
    ) unless $expression;
    return {
        result_name     => $alias,
        expression      => $expression,
        flat_expression => $expression->as($alias)
    };
}

my %EXPLORER_AGGREGATE =
  map { ( $_ => 1 ) } qw(true_count false_count true_percentage count_where);

sub _api_aggregate_entry ( $domain, $entry, $label, $hidden, $options = {} ) {
    _reject_unknown(
        $entry,
        [
            qw(aggregate field alias),
            ( $options->{explorer} ? qw(ignore_nulls where) : () )
        ],
        $label
    );
    my $function = _required_string( $entry->{aggregate}, "$label aggregate" );
    Selecto::Error->throw(
        'invalid_api_query',
        'select aggregate is not available',
        { aggregate => $function }
      )
      unless $AGGREGATE_FUNCTION{$function}
      || ( $options->{explorer} && $EXPLORER_AGGREGATE{$function} );
    Selecto::Error->throw( 'invalid_api_query',
        'ignore_nulls is only available as auto on sum' )
      if exists( $entry->{ignore_nulls} )
      && ( $function ne 'sum'
        || !defined( $entry->{ignore_nulls} )
        || ref( $entry->{ignore_nulls} )
        || $entry->{ignore_nulls} ne 'auto' );
    Selecto::Error->throw( 'invalid_api_query',
        'where is only available on count_where' )
      if exists( $entry->{where} )
      xor $function eq 'count_where';
    my $alias = _required_string( $entry->{alias}, "$label alias" );
    Selecto::Error->throw(
        'invalid_api_query',
        'select alias must be a valid identifier',
        { alias => $alias }
    ) unless Selecto::Identifier::valid($alias);
    if ( !exists $entry->{field} ) {
        Selecto::Error->throw(
            'invalid_api_query',
            "$label aggregate requires a field",
            { aggregate => $function }
        ) unless $function eq 'count';
        my $expression = Selecto::Expression->count;
        return {
            result_name     => $alias,
            expression      => $expression,
            flat_expression => $expression->as($alias)
        };
    }
    my $field      = _required_string( $entry->{field}, "$label field" );
    my $definition = $domain->resolve($field);
    unless ( $domain->field_is_public($field) ) {
        my $meta = $domain->_field_metadata_view($field);
        my $host_cap =
             ref( $options->{host_columns} ) eq 'HASH'
          && $options->{host_columns}{$field}
          && !$domain->field_is_authored_hidden($field);
        unless (
            $host_cap
            || (
                   ref( $options->{allow_internal_select} ) eq 'HASH'
                && $options->{allow_internal_select}{$field}
                && !(
                    ref($meta) eq 'HASH'
                    && ( $meta->{hidden} || $meta->{redacted} )
                )
            )
          )
        {
            push @$hidden, $field;
            return undef;
        }
    }
    Selecto::Error->throw( 'invalid_field',
        'Aggregate is unavailable for this field.' )
      unless $options->{any_field}
      || Selecto::API::ColumnLimits::aggregatable(
        $domain->_field_metadata_view($field), $function );

    # A to-many path would multiply the root rows each aggregate summarises.
    my $grain_definition = $definition;
    if ( $options->{handler}
        && defined( my $path = $options->{handler}->explorer_retarget ) )
    {
        require Selecto::Retarget;
        Selecto::Error->throw( 'invalid_api_query',
            'aggregate field is outside the target' )
          unless index( $field, "$path." ) == 0;
        my $target = Selecto::Retarget->target( $domain, $path );
        $grain_definition =
          Selecto::Retarget->relation_domain( $domain, $target )
          ->resolve( substr( $field, length($path) + 1 ) );
    }
    Selecto::Error->throw(
        'invalid_api_query',
        'aggregate fields cannot cross a to-many association',
        { field => $field }
      )
      if grep { $_->cardinality eq 'many' }
      @{ $grain_definition->{associations} // [] };
    Selecto::Error->throw(
        'invalid_api_query',
        "$function requires a numeric field",
        { field => $field, aggregate => $function }
      )
      if ( $function eq 'sum' || $function eq 'avg' )
      && ( $definition->{type} // '' ) !~
/\A(?:integer|bigint|smallint|decimal|numeric|number|float|double|real)\z/i;
    Selecto::Error->throw(
        'invalid_api_query',
        "$function requires a boolean field",
        { field => $field, aggregate => $function }
      )
      if $function =~ /\A(?:true_count|false_count|true_percentage)\z/
      && ( $definition->{type} // '' ) ne 'boolean';
    my $expression;
    if ( $function eq 'count_where' ) {

        # COUNT of a CASE that is 1 when every bound holds: nulls count in none.
        $expression = Selecto::Expression->count_field(
            Selecto::Expression->value(
                [
                    'case',
                    [
                        _range_condition( $field, $entry->{where} ),
                        [ 'literal', 1, 'integer' ]
                    ]
                ],
                (
                    $options->{handler}
                    ? ( limits => $options->{handler}->limits )
                    : ()
                )
            )
        );
    }
    else {
        my $method =
          exists( $entry->{ignore_nulls} )
          ? 'sum_zero'
          : $AGGREGATE_FUNCTION{$function} // $function;
        $expression =
          Selecto::Expression->$method( Selecto::Expression->field($field) );
    }
    return {
        field           => $field,
        definition      => $definition,
        result_name     => $alias,
        expression      => $expression,
        flat_expression => $expression->as($alias),
    };
}

sub _api_selection_entry ( $domain, $entry, $label, $hidden, $options = {} ) {
    my ( $field, $alias, $format );
    if ( ref($entry) eq 'HASH' ) {
        _reject_unknown( $entry, [qw(field alias format)], $label );
        $field = _required_string( $entry->{field}, "$label field" );
        if ( exists $entry->{alias} ) {
            $alias = _required_string( $entry->{alias}, "$label alias" );
            Selecto::Error->throw(
                'invalid_api_query',
                'select alias must be a valid identifier',
                { alias => $alias },
            ) unless Selecto::Identifier::valid($alias);
        }
        if ( exists $entry->{format} ) {
            $format = _required_string( $entry->{format}, "$label format" );
            Selecto::Error->throw(
                'invalid_api_query',
                'select format is not available',
                { format => $format },
            ) unless Selecto::DateFormat::valid($format);
        }
    }
    else {
        $field = _required_string( $entry, $label );
    }
    my $definition = $domain->resolve($field);

    # Nothing about a hidden field (its type, its association) is checked or
    # reported; the caller refuses it once the other entries are validated.
    unless ( $domain->field_is_public($field) ) {
        my $meta = $domain->_field_metadata_view($field);
        my $host_cap =
             ref( $options->{host_columns} ) eq 'HASH'
          && $options->{host_columns}{$field}
          && !$domain->field_is_authored_hidden($field);
        unless (
            $host_cap
            || (
                   ref( $options->{allow_internal_select} ) eq 'HASH'
                && $options->{allow_internal_select}{$field}
                && !(
                    ref($meta) eq 'HASH'
                    && ( $meta->{hidden} || $meta->{redacted} )
                )
            )
          )
        {
            push @$hidden, $field;
            return undef;
        }
    }
    Selecto::Error->throw(
        'invalid_api_query',
        'select format requires a date or time field',
        { field => $field, format => $format },
    ) if defined($format) && $definition->{type} !~ /(?:date|time)/i;
    my $result_name =
      defined($alias) ? $alias : Selecto::Identifier::result_name($field);
    _assert_selectable( $domain, $field, $result_name, $options );
    my $expression = Selecto::Expression->field($field);
    if ( defined($format) && $options->{explorer} && $options->{handler} ) {

        # Explorer formats convert instants to the explorer zone.
        $expression =
          $options->{handler}->_formatted_field( $definition, $field, $format );
    }
    elsif ( defined $format ) {
        $expression = Selecto::Expression->epoch_datetime($expression)
          if $definition->{type} eq 'epoch_datetime';
        $expression =
          Selecto::Expression->datetime_format( $expression, $format );
    }
    return {
        field           => $field,
        definition      => $definition,
        result_name     => $result_name,
        expression      => $expression,
        flat_expression => defined($alias)
          || defined($format) ? $expression->as($result_name) : $expression,
    };
}

sub _shape_result_rows ( $result, $subtables, $row_format, $limits ) {
    _check_result_cells( $result, $limits );
    my $total_children = 0;
    my %subtable       = map { $_->{column} => $_ } @$subtables;
    for my $index ( 0 .. $#{ $result->{columns} } ) {
        my $specification = $subtable{ $result->{columns}[$index] };
        next unless $specification;
        for my $row ( @{ $result->{rows} } ) {
            Selecto::Error->throw( 'invalid_api_host',
                'Selecto adapter returned an invalid row',
            ) unless ref($row) eq 'ARRAY';
            my $decoded = $row->[$index];
            my $ok      = ref($decoded) eq 'ARRAY';
            $ok =
                 defined($decoded)
              && !ref($decoded)
              && eval {
                $decoded = Cpanel::JSON::XS->new->max_depth(
                    $limits->get('max_response_depth') )->decode($decoded);
                1;
              }
              unless $ok;
            Selecto::Error->throw(
                'invalid_api_host',
                'Selecto adapter returned an invalid related collection',
                { column => $result->{columns}[$index] },
              )
              unless $ok
              && ref($decoded) eq 'ARRAY'
              && !grep { ref($_) ne 'HASH' } @$decoded;
            Selecto::Error->throw(
                'related_collection_limit_exceeded',
'related collection exceeds its per-parent limit; use a separately paged child query',
                { maximum => $specification->{limit} }
            ) if @$decoded > $specification->{limit};
            $total_children += @$decoded;
            $limits->check_count(
                'max_total_collection_rows', $total_children,
                'api_result_limit_exceeded', 'related collection rows'
            );
            Selecto::OperationBudget->new(
                limits => $limits,
                code   => 'api_result_limit_exceeded'
            )->check_tree(
                $decoded,
                label       => 'decoded collection',
                bytes_limit => 'max_response_bytes'
            );
            $decoded = _collection_json_value($decoded);
            $row->[$index] = $row_format eq 'objects' ? $decoded : [
                map {
                    my $record = $_;
                    [ map { $record->{$_} } @{ $specification->{columns} } ]
                } @$decoded
            ];
        }
    }
    return if $row_format eq 'arrays';
    my @columns = @{ $result->{columns} };
    $result->{rows} = [
        map {
            my $row = $_;
            Selecto::Error->throw( 'invalid_api_host',
                'Selecto adapter returned an invalid row',
            ) unless ref($row) eq 'ARRAY' && @$row == @columns;
            my %record;
            @record{@columns} = @$row;
            \%record;
        } @{ $result->{rows} }
    ];
}

# The adapter result's traversal limits, then each cell's bytes and their
# running total. A single pass (_tree_within with the rows) returns when every
# limit holds: each compares a total that only grows, so its final value
# decides it. Otherwise the checks run one by one and raise the same error as
# before.
sub _check_result_cells ( $result, $limits ) {
    return
         if ref($result) eq 'HASH'
      && ref( $result->{rows} ) eq 'ARRAY'
      && Selecto::API::ResponsePolicy::_tree_within( $result, $limits,
        $result->{rows} );
    return _check_result_cells_exact( $result, $limits );
}

sub _check_result_cells_exact ( $result, $limits ) {
    Selecto::OperationBudget->new(
        limits => $limits,
        code   => 'api_result_limit_exceeded'
    )->check_tree(
        $result,
        label       => 'adapter result',
        bytes_limit => 'max_response_bytes'
    );
    my $total_bytes = 0;
    for my $row ( @{ $result->{rows} } ) {
        for my $value (@$row) {
            $total_bytes +=
              ref($value)
              ? Selecto::API::ResponsePolicy->check_json( $value, $limits )
              : $limits->check_bytes(
                'max_response_bytes',        $value,
                'api_result_limit_exceeded', 'result cell'
              );
            $limits->check_count(
                'max_response_bytes',        $total_bytes,
                'api_result_limit_exceeded', 'result bytes'
            );
        }
    }
    return;
}

sub _collection_json_value ($value) {
    return [ map { _collection_json_value($_) } @$value ]
      if ref($value) eq 'ARRAY';
    return { map { $_ => _collection_json_value( $value->{$_} ) } keys %$value }
      if ref($value) eq 'HASH';
    return $value unless defined($value) && !ref($value);

    # Preserve strings and safe numeric JSON types. Comparing decimal digits
    # avoids routing exact 64-bit IDs through floating-point arithmetic.
    my $wire = Cpanel::JSON::XS->new->allow_nonref(1)->encode($value);
    if ( $wire =~ /\A-?([0-9]+)\z/ ) {
        my $digits = $1;
        return substr( $wire, 0 )
          if length($digits) > 16
          || ( length($digits) == 16 && $digits gt '9007199254740991' );
    }
    return $value;
}

sub _string_array ( $value, $label, $maximum, $required = 0 ) {
    Selecto::Error->throw( 'invalid_api_query', "$label must be an array" )
      unless ref($value) eq 'ARRAY';
    Selecto::Error->throw( 'invalid_api_query', "$label must not be empty" )
      if $required && !@$value;
    Selecto::Error->throw( 'invalid_api_query', "Too many $label entries" )
      if @$value > $maximum;
    my %seen;
    return grep { !$seen{$_}++ }
      map { _required_string( $_, "$label entry" ) } @$value;
}

sub _bounded_integer ( $value, $label, $minimum, $maximum ) {
    Selecto::Error->throw( 'invalid_api_query', "$label must be an integer" )
      unless defined($value) && !ref($value) && "$value" =~ /\A\d+\z/;
    my $integer = int($value);
    Selecto::Error->throw( 'invalid_api_query', "$label is below its minimum" )
      if $integer < $minimum;
    Selecto::Error->throw( 'invalid_api_query', "$label exceeds its maximum" )
      if defined($maximum) && $integer > $maximum;
    return $integer;
}

# Loaded here and not by the operation that needs them first: see Selecto::Engine.
require Selecto::API::NestedInsert;

1;

__END__

=head1 NAME

Selecto::API::EngineHandler - governed query and write handler for the canonical API

=head1 SYNOPSIS

  use Selecto::API::EngineHandler;

  my $handler = Selecto::API::EngineHandler->new(
      default_limit => 100,
      max_limit     => 1000,
      max_offset    => 100_000,
  );

  # $engine is built per request from trusted context (tenant, required predicate).
  my $data = $handler->query($engine, {
      select   => ['id', 'name', {field => 'created_on', alias => 'month', format => 'month'}],
      filters  => [{field => 'stock', op => 'gte', value => 1}],
      order_by => [{field => 'name', direction => 'asc'}],
      limit    => 50,
  });
  # {columns => [...], rows => [[...]], returned => 3, limit => 50, offset => 0,
  #  row_format => 'arrays', subtables => {}, query_library => {...}}

  my $written = $handler->write($engine, {
      operation      => 'update',
      assignments    => {status => 'closed'},
      filters        => [{field => 'id', op => 'eq', value => 17}],
      expected_count => 1,
      returning      => ['id', 'status'],
  });

=head1 DESCRIPTION

The handler turns canonical API request bodies into governed engine calls.
It does not construct engines, authenticate users, choose tenants or modify
domains: the host supplies an engine whose domain already carries every
required scope and restriction, and the handler validates every field,
operator and query-library name against that engine's domain.

Only public fields are accepted. Columns marked C<internal> or C<hidden> and fields
listed in C<redact_fields> cannot be selected, filtered or ordered by a
query (C<hidden_field>, details C<field>), nor assigned or returned by a
write (C<field_not_public>), at any association depth. Query-library names
are no exception: a projection or view that selects such a field, or an
ordering that sorts by one, fails the same way. Segments are the exception:
they give safe access to withheld fields, so a requested segment (or a view's
segment) may filter on one with the values its definition fixes. A segment
that compares a withheld field with a caller parameter fails with
C<hidden_field>, since the parameter could probe the value. A field that does not exist fails first
(C<unknown_field>); within C<select>, every other selection error is
reported before a hidden field. Through L<Selecto::API>, C<hidden_field>
answers 403 (see L<Selecto::API/error_status>). A
C<components.filter_choices> conditional filter whose fields are not all
public accepts only its declared choice values and no null test
(C<field_not_public>). Trusted
host code, the domain's required predicate and C<required_order_by> can
still use withheld fields directly through the engine.

Both entry points fail with C<missing_tenant_scope> when the domain has a
tenant field but the engine has no tenant boundary, and C<query> also when a
domain without one reaches a relation that has a tenant field; see
L<Selecto::Engine/assert_tenant_boundary>. Through L<Selecto::API> it
answers 403, as in the other runtimes.

=head1 CONSTRUCTOR

=head2 new

All limits are optional non-negative integers:

  max_fields        100      selections, projections and returning fields
  max_filters       20
  max_filter_values 100      values in one in/not_in filter
  max_orders        10
  max_segments      20
  max_limit         1000
  default_limit     100      must not exceed max_limit
  max_offset        100_000  deep offsets scan and discard earlier rows
  max_write_count   1000     largest expected_count

Throws C<invalid_api_handler> for invalid limits.

Three trusted extensions are off by default, and L<Selecto::API> never enables
them; explorer hosts such as L<Selecto::API::Spa> and L<Selecto::API::Explorer>
construct their own handler with them:

=over 4

=item filter_groups

C<filters> entries may also be C<< {any => [...]} >> or C<< {all => [...]} >>
groups of filters and further groups (non-empty, at most C<max_filter_depth>
levels, default 4). Every leaf filter counts against C<max_filters> and is
validated exactly like a top-level filter.

=item aggregate_selections

C<select> entries may also be
C<< {aggregate => $function, field => $path, alias => $name} >> with
C<count>, C<count_distinct>, C<sum>, C<avg>, C<min> or C<max>. The alias is
required; only C<count> may omit the field (C<COUNT(*)>); C<sum> and C<avg>
need a numeric field; the field is governed like any selection and may not
cross a to-many association. Aggregates are exempt from the C<group_by>
rule; without C<group_by>, every selection must be an aggregate and the query
cannot be ordered. Such a summary is one row and is not paged in SQL (SQL
Server pages only ordered queries); C<limit> and C<offset> apply to that row.

A grouped query may also ask for subtotal rows with one of C<rollup> (true),
C<cube> (true) or C<grouping_sets> (a list of sets, each a list of positions
in C<group_by>, with C<[]> for the grand total). The adapter runs them, so one
without the C<rollup>, C<cube> or C<grouping_sets> capability refuses with
C<unsupported_feature>. The result gains a last column, C<grouping>: a bit
mask, first group highest, with 1 for each group the row leaves out, so a
detail row is 0. A selection may not itself be named C<grouping>.

=item explorer_retarget, explorer_cell

Trusted canonical Explorer configuration, never accepted from query bodies.
C<explorer_retarget> reroots admitted output intent after root filters/segments
are applied. C<explorer_cell> restricts a governed group expression to chosen
values or its NULL-safe complement for a pivot cell. The canonical host admits
published targets and field roles before constructing either configuration.

=item explorer_extensions

Used by L<Selecto::API::Explorer>. Aggregate entries also accept
C<true_count>, C<false_count> and C<true_percentage> (boolean fields),
C<< ignore_nulls => 'auto' >> on C<sum> (nulls count as 0) and C<count_where>
(C<< where => [[op, value], ...] >>: the rows whose field meets every bound).
C<group_by> entries may be objects with an C<alias> and one of C<format> (a
L<Selecto::DateFormat>), C<< ranges => [{where, label}, ...] >> (first match,
else C<Other>) or C<step> with C<kind> C<numeric> or C<year>; C<select> takes
C<< {group => $alias} >> for them. Filter leaves may be
C<< {field, format, op => 'eq'|'is_null', value} >>. Every C<order_by> entry sorts
nulls first ascending and last descending, whatever the database. With the trusted C<today>
(an ISO date) C<date_shortcut> binds literal bounds; with
C<explorer_timezone>, instants are formatted, grouped and shortcut in that
zone.

=back

C<versioner> is an optional trusted callback that publishes the virtual,
read-only C<aggregate_version> field:

  versioner => sub {
      my ($engine, $primary_keys) = @_;
      return {map { ($_ => version_of($_)) } @$primary_keys};
  },

It receives the primary keys of the rows a query returned and answers an
opaque version string for each one it can see; the host decides what a
version covers (a change timestamp, a content hash). Versions require a
public primary key.

Without a C<versioner>, C<writes.row_revision> publishes the same virtual
C<aggregate_version> using the token from the query's existing SELECT, with
no version lookup. Resources return it automatically. A host versioner takes
precedence and keeps its previous opt-in behavior. Its aggregate token may
intentionally differ from C<row_revision>; writes check only the latter, and
C<If-Match> is refused under a versioner.

=head1 METHODS

=head2 query

  my $data = $handler->query($engine, \%body);
  my $data = $handler->query($engine, \%body, export_scalars => 1);

With C<< export_scalars => 1 >> the rows hold the engine's canonical export
scalars (see L<Selecto::Engine/all>): use it when the result will be
exported as CSV, TSV or XLSX so decimals keep their column scale. Without
it, a selected C<boolean> field is JSON true or false (or null), whatever
the driver returns for it.

Body keys:

=over 4

=item C<select>, C<projection> or C<view>

Exactly one. C<select> is an array of field paths or
C<< {field => ..., alias => ..., format => ...} >> objects, where C<format>
is an allowlisted date/time format (see L<Selecto::DateFormat>). A nested
array groups fields of one direct to-many association into a subtable: the
root row is returned once, and the association's rows are returned in a
column named after the association:

  select => ['id', ['lines.sku', {field => 'lines.shipped_on', alias => 'day', format => 'day'}]]

C<projection> names one or more query-library projections; C<view> names a
query-library view (its segments and ordering apply too). A view without a
projection uses C<default_selected>. Domain
C<required_selected> fields are always included.

=item C<segments>, C<parameters>

Query-library segments to apply and their typed parameters.

=item C<filters>

An array of C<< {field, op, value} >> objects, ANDed together. Operators:

C<eq>, C<ne>, C<gt>, C<gte>, C<lt>, C<lte>, C<between> (with C<value> and
C<end>), C<in>, C<not_in>, C<is_null>, C<not_null>, C<starts_with>,
C<text_contains>, C<ends_with> and their C<_ci> forms (text fields only), and
C<on> (absolute local calendar periods; see L<Selecto::Expression/on>),
C<date_shortcut> (temporal fields; values such as C<this_month>, see
L<Selecto::DateShortcut>). Values are JSON scalars and are always bound.

The filters array also accepts portable AST entries, including
C<['exists', 'orders', ['gt', 'total', 500]]>. Inner fields resolve relative
to the path target; hidden fields and wholly withheld associations are refused
with C<invalid_query>. Inner predicates share the normal filter count/depth
limits. The object form has no C<op: exists> shorthand.

=item C<order_by> and C<ordering>

Explicit C<order_by> entries (C<< {field, direction} >>) precede a named
C<ordering>, followed by the ordering of the view.

Filtering and ordering respect explicit C<filterable: false> and
C<sortable: false> metadata, including fields reached through named
segments, orderings and views. Such uses fail with C<invalid_field> (422).
So does an output that names a field with C<selectable: false> or
C<detail_selectable: false>: in C<select>, a projection or a view, or in the
C<fields> of a resource. An aggregate of the field (C<count>, C<min>, C<max>,
C<sum> or C<avg>) is allowed, and so is a column that the domain adds with
C<required_selected>. An aggregate fails so if the column has
C<aggregatable: false>, or C<aggregate_functions> without it, and a filter if
the column has C<comparators> without its operator. The filters of a write
respect C<filterable: false> and C<comparators> in the same way. Segments of
the domain may use any operator. See "Limits of a column" in
F<docs/http-api.md>.

=item C<group_by>

A nonempty array of public field names bounded by C<max_fields>. Explicit
C<groupable: false> refuses grouping with C<invalid_field> (422); internal
or redacted fields fail with C<hidden_field> (403). All selected and ordered
fields must be grouped, or the handler refuses the request before execution.

=item C<limit>, C<offset>

Bounded by C<max_limit> and C<max_offset>; C<limit> defaults to
C<default_limit>.

=item C<as_of>

ISO date, timestamp or symbolic token overriding now for this read; see
L<Selecto::Query/as_of> for validation and timezone semantics. Applied to the
immutable query before execution, including named views and projections.
Symbolic tokens use the trusted handler C<today> when supplied, otherwise
the connection's sampled C<CURRENT_DATE> when its zone is the default, otherwise the host's current instant in the effective zone. The
response echoes the original value at C<data.meta.as_of> and adds
C<data.meta.as_of_date> for a token. Overrides a
trusted handler C<today> for date shortcuts. Writes keep their real clock.

=item C<timezone>

An IANA zone name for date/time interpretation.

=item C<row_format>

C<arrays> (default) or C<objects>, applied to root rows and subtable rows
alike.

=back

The result has C<columns>, C<rows>, C<returned>, C<limit>, C<offset>, C<has_more>,
C<row_format>, C<subtables> (per association, its C<columns>, C<limit> and
C<complete: true>) and
C<query_library> (the applied definitions).

C<has_more> is observed by fetching one additional matching row; that row is
removed before response shaping. A zero-sized page executes no database read
and returns C<has_more: false>. Hosts should publish a deterministic ordering
with a unique tie-breaker when paging.

=head2 write

  my $data = $handler->write($engine, \%body);   # Selecto::Write::Result->to_hash
  my $data = $handler->write($engine, \%body, $params);

Validates the body with L</write_command> and executes it through the
engine. An insert with owned child rows (see L</OWNED NESTED INSERTS>) runs
as one graph and answers exactly as an insert of its root row: the
C<affected_rows> count is the root row's (1), and C<values> holds only the
requested C<returning> fields of the root row. Child rows are not returned.

=head2 write_command

  my $command = $handler->write_command($engine, \%body);
  my $command = $handler->write_command($engine, \%body, $params);

Normalizes a write body into a L<Selecto::Write::Command> without executing
it, for hosts that compose their own transaction. The command must still be
executed through a governed engine. An insert with owned child rows returns a
L<Selecto::Write::Graph> instead, for L<Selecto::Engine/execute_graph>.

For conditional HTTP writes, forward the second C<Selecto::API> callback
argument as C<$params>. Its optional C<if_match> key contains one raw strong
quoted tag. This is accepted only for update/delete when the domain declares
C<writes.row_revision> and no host C<versioner> supplies the ETag. Otherwise
it is C<if_match_not_supported>. Wildcard, weak, repeated/multiple or malformed
tags are C<invalid_if_match>; a different body token is
C<row_revision_mismatch>. These errors map to HTTP 422. The header token
becomes the command's ordinary C<row_revision> metadata. Stale tokens map to
HTTP 412 C<stale_revision>; required omission maps to HTTP 428
C<row_revision_required>. Existing body-only calls remain valid.

Body keys:

=over 4

=item C<operation>

C<insert>, C<update>, C<upsert> or C<delete>; must be enabled in the
domain's C<writes.operations>. A domain whose source is read-only
(C<source.readonly> is the JSON boolean true) refuses all four before any
SQL: code C<invalid_api_write> (HTTP 422), message
C<Domain source is read-only.>, no details. A body this handler refuses
earlier (malformed, a host-bound field assigned, an operation that is not
enabled) keeps that answer. The read-only answer comes before the tenant
answers (C<missing_tenant_scope> without a tenant scope, C<tenant_mismatch>
for a body naming another tenant) and every check the core makes, as in the
Elixir and Go runtimes. Through L<Selecto::API/request> without
C<debug_sql>, the public body carries the code C<invalid_api_write> and the
API's generic message; the message above is on the typed error, and is
published only with C<debug_sql>. The core refuses the same writes too (see
L<Selecto::Engine/execute_write>), so a host that bypasses this handler
cannot write into a read-only source either.

=item C<assignments>

Public root fields to values. Required fields are enforced for inserts and
upserts (C<missing_required_write_fields>); deletes take none. Values are
JSON scalars: an object or array on a field is C<invalid_api_write>. On an
insert, an admitted relationship's name may also appear here with an array of
new child rows (L</OWNED NESTED INSERTS>).

=item C<filters> (write)

Required for updates and deletes, rejected otherwise. Root fields only, with
C<eq>, C<ne>, C<gt>, C<gte>, C<lt>, C<lte>, C<in>, C<is_null> and
C<not_null>. The engine's required predicate is always added, by the engine
when the command is governed (see L<Selecto::Engine/REQUIRED PREDICATES>);
the returned command does not carry it, so it is never applied twice.

=item C<expected_count>

Default 1, bounded by C<max_write_count>. The count must fall within the
operation's authored C<expected_cardinality> grant (C<"many">,
C<["exactly", n]>, C<["at_most", n]>, C<["at_least", n]> or
C<["between", min, max]>). An operation without that grant permits exactly
one row: C<bulk> is still required for counts above 1 on updates and
deletes, but C<bulk> alone never admits them. Inserts and upserts always
expect one row. A count outside the grant is refused with
C<invalid_api_write> before anything executes.

=item C<returning>

Root field list, permitted only within the operation's authored
C<returning> grant: a field list, or C<true>/C<"all"> for every field.
Without a grant (or with C<false>, C<"none"> or an empty list) no fields may
be returned, and any requested field is refused with C<invalid_api_write>
before anything executes. An empty list requests nothing.

=item C<conflict_target>, C<upsert_update_fields>

Root field lists. Upserts require both and are refused on domains
with a required predicate (C<query_enforcement_unsupported_operation>).

=item C<row_revision>

The row's opaque revision token for update/delete. Required when the domain's
C<writes.row_revision.required> is true. A supplied C<If-Match> parameter must
agree with it; omission of both is allowed only for optional revisions.

=back

On a domain whose required predicate reads an association field every write
is refused with C<query_rule_unsupported_field> (details C<relation> and
C<fields>), and inserts must satisfy a root-field required predicate
(C<query_rule_violation>). Like the other write refusals these are client
errors: return them through L<Selecto::API> as C<['error', {...}]>, which
responds 422 with the error code (403 for C<missing_tenant_scope>) unless
you set another status.

A rolled-back write reports C<cardinality_mismatch> with the expected count
only.

=head2 with_versioner

  my $versioned = $handler->with_versioner(sub { ... });

A copy of the handler with C<versioner> set; the original is unchanged.

=head2 choice_membership_resolver

A callback of the host, given to C<new>, that accepts or refuses a written value of a
field with a C<choice_source>. Without one such a write is refused. See "Fields with a
choice source" in F<docs/http-api.md>.

=head2 resource

  my $data = $handler->resource($engine, {id => 7, fields => 'name,status'});

One resource by primary key, for L<Selecto::API>'s C<getResource> route. It
returns the primary key and up to 50 requested public scalar or to-one fields.
C<aggregate_version> is returned automatically from C<writes.row_revision>
when no host versioner is configured, using the same SELECT. A host
versioner's value is returned only when requested. Without either source,
requesting it is C<invalid_api_query>. A withheld field is C<hidden_field>, a to-many one C<invalid_api_query>
and a missing row C<resource_not_found>.

C<date_format> selects how every temporal field is returned:

=over 4

=item C<iso8601> (the default)

C<utc_datetime> and C<epoch_datetime> fields are UTC instants,
C<YYYY-MM-DDTHH:MM:SSZ>; C<naive_datetime> fields are their wall time,
C<YYYY-MM-DDTHH:MM:SS>, without a zone; C<date> fields are C<YYYY-MM-DD>.
Fractional seconds are dropped. This is the output from before the
parameter existed.

=item C<rfc3339_millis>

C<YYYY-MM-DDTHH:MM:SS.sssZ> in UTC, milliseconds truncated.

=item C<epoch_seconds>, C<epoch_milliseconds>

Integers: whole seconds or milliseconds since 1970-01-01T00:00:00Z, rounded
down (towards negative infinity).

=back

The resource route has no time zone parameter, so the instant formats are
always UTC. A C<naive_datetime> is read as UTC wall time, and a C<date> as
midnight UTC that day, for every format but C<iso8601>. A null field is null
in every format. The format is compiled into the SQL (see
L<Selecto::Expression/datetime_format>). Any other value, an empty one or a
repeated one is C<invalid_api_query> with C<< {parameter => 'date_format'} >>.
There is no C<raw> format: API responses carry canonical JSON, and a
driver's own timestamp text differs between runtimes and session settings.
C<< Selecto::API::EngineHandler->resource_date_formats >> lists the values.

Queries may select C<aggregate_version> (optionally C<< {field =>
'aggregate_version', alias => NAME} >>) when a versioner is configured or the
domain declares C<writes.row_revision>. Row-derived versions require
individual root rows; grouped results cannot publish them.

=head2 describe_openapi

  $handler->describe_openapi($api);

Adds this handler's request schemas and limits to a L<Selecto::API>
object's OpenAPI document. Each admitted relationship
(L</OWNED NESTED INSERTS>) appears under C<SelectoWrite>'s C<assignments>
C<properties>: an array with C<minItems> and C<maxItems>, whose items are
objects of the child's insertable public fields (C<required> lists the
child's required ones), with C<x-selecto-operations> C<["insert"]>. A
relationship that is not admitted is left out of this write schema; this
handler hides it nowhere else. With a versioner or C<writes.row_revision> it also
lists the read-only C<aggregate_version> column in the published domain.
Row-derived versions also appear in OpenAPI's field list, with the
C<If-Match> header and the 412/428 write responses documented.

=head2 describe_write_property

  $handler->describe_write_property($api, vehicles => {
      type => 'array', items => {'$ref' => '#/components/schemas/Vehicle'},
  }, operations => ['insert'], examples => {insert => [{vin => '1HGCM82633A004352'}]},
     description => 'The order\'s vehicles.');

Publishes a host write handler's own request property on the C<SelectoWrite>
schema, after L</describe_openapi>, for a handler that accepts more than the
governed request (such as a consignment's vehicles). It never changes what
this handler accepts: the host's write handler validates the property.
C<operations> becomes C<x-selecto-operations> (the operations that take it)
C<examples> becomes C<x-selecto-examples> (an example value per
operation), and C<choices>, a list of C<< {label, value} >> examples of the
property's alternative forms, becomes C<x-selecto-example-choices>, and
C<replaces>, the root fields the property gives instead (such as an origin
for C<orig_id>), becomes C<x-selecto-replaces>; the API console offers the
property with them, and does not require a replaced field while the property
is given. A governed
property name (C<operation>, C<assignments>, C<filters>, C<expected_count>,
C<returning>, C<conflict_target>, C<upsert_update_fields>, C<relationships>), any other property the API already put on the schema, and a C<replaces> field the domain
withholds (it would be published) are refused with C<invalid_api_host>.

=head1 OWNED NESTED INSERTS

  $handler->write($engine, {operation => 'insert', assignments => {
      reference => 'WO-1',
      steps => [{position => 1, note => 'inspect'}, {position => 2}],
  }});

An insert may create owned child rows with its root row, in one transaction:
the relationship's name goes inside C<assignments> with an array of objects,
one per new row. The core nested write (L<Selecto::Write::NestedGraph>)
compiles root and children and the engine governs and runs every row; if any
row fails, nothing is written. The server sets each child's parent key and
its tenant (from the trusted context). One level only.

A relationship is admitted when C<writes.relationships.NAME> declares all of:
C<writable> (or C<enabled>); C<ownership> C<owned> or C<composition>;
C<cardinality> C<many>; create permission (C<allowed_ops> with C<insert>, or
C<< write => {create => true} >>); a child C<domain> whose own C<writes.fields>
include an insertable public field and whose C<writes.operations.insert> is
enabled; and a C<max_items> (C<min_items> is optional; C<required> means at
least one). A child with a tenant column must also let the trusted context
bind it: C<writes.scope.tenant> on that one column, with C<trusted_context>
in C<satisfied_by> (the default). A scalar insert into a child that declares
a tenant field without such a scope is always refused, so that relationship
is not admitted and no child row is ever written with a NULL tenant.
A child whose source is read-only (C<source.readonly> is true) is not
admitted either, as a scalar insert into it is refused; a read-only root
refuses the whole insert with the scalar answer. The root insert must be enabled, the name
must not be a root field, and the relationship must not be
C<host_persisted>, declare a C<client_identity>, or declare only
C<write.modes> other than C<append_only> and C<full_set>. Any other name is
answered by the write handler exactly as an unknown field
(C<unknown_field>), whether or not the domain declares it, and the published
write schema (L</describe_openapi>) does not list it. That is all the hiding
there is: the relationship stays in the domain itself and in anything else
that exposes the domain. A relationship
named like a root field is never admitted: the key stays that field, with
the scalar answers it always had, with or without children in the request.
Several relationships may declare the same child table and key (for
example narrower views of one table); each child row is governed by the
relationship it was sent under.

Whatever the domain says, a request carries at most 8 relationships, 100
rows per relationship and 20 fields per row (a lower C<max_items> wins).
Child values are JSON scalars under the same byte limits as root values, and
a child C<date> field takes C<YYYY-MM-DD> or null as at the root. These are
the API's ceilings, published as C<maxItems> and C<maxProperties>; they do
not promise that every request within them fits. On SQLite the core also
bounds the whole compiled graph (10000 lowered nodes and 131072 bytes) and
refuses with C<invalid_graph> (HTTP 422, C<details.maximum>) before anything
is written: 100 rows of 20 fields exceed it, and so can 100 rows of 10 fields
for a wide child with a declared reference, or 100 rows of one 500-character
text field. PostgreSQL has no such bound here.

Each refusal carries C<details.issue>, which L<Selecto::API> publishes. The
issue names below are the same in every Selecto runtime; the code and status
are this library's own. Unless noted the code is C<invalid_api_write> (HTTP
422). One more issue name, C<nested_rule_storage_unsupported> (see
L</"Limits: rows the core cannot govern">), is specific to the Perl runtime:
only this library's core makes that refusal, and no shared certification
case compares it.

=over 4

=item C<nested_operation_not_insert>

A relationship on C<upsert> or C<delete>, or on C<update> when it does not
admit L<deltas|/"OWNED NESTED UPDATE DELTAS">.

=item C<nested_member_unsupported>

C<filters>, C<returning>, C<conflict_target>, C<upsert_update_fields>,
C<row_revision>, C<If-Match>, or an C<expected_count> other than 1, with a
relationship. C<details.field> names it. The answer is the root's
C<{operation, affected_rows}> only.

=item C<nested_items_not_array>

The relationship's value is not an array (an object of operations included).

=item C<nested_item_not_object>

A row that is not an object (C<details.index> is the row).

=item C<nested_value_not_scalar>

An object or array as a child field's value.

=item C<nested_depth_exceeded>

A row names a relationship of the child domain, or carries an object or
array under a key that is not a child field (a second level of nesting).

=item C<nested_items_below_minimum>, C<nested_items_above_maximum>

Fewer rows than C<min_items>, or more than the declared C<max_items>
(C<details.minimum>, C<details.maximum>). An insert that leaves out a
relationship with a C<min_items> (or C<required>) gets
C<nested_items_below_minimum> too, after every root check.

=item C<nested_api_ceiling_exceeded>

More than 100 rows in one relationship, more than 20 fields in one row, or
more than 8 relationships (C<details.maximum>). These ceilings hold whatever
the domain declares and are checked before the declared bounds.

=item C<nested_parent_key_supplied>, C<nested_tenant_field_supplied>,
C<nested_identity_supplied>, C<nested_server_managed_field>,
C<nested_host_bound_field>

A row names the child's parent key, a tenant column (its own or the root's),
its primary key or C<identity_fields>, a C<server_managed> field, or a
host-bound field. The server sets the parent key, tenant and host-bound
fields; a nested insert only creates rows.

=item C<nested_operation_marker>

A key starting with C<$>. Rows carry values only.

=item C<nested_child_field_unknown>

Any other key that is not a public child column (unknown, internal, hidden
or redacted get the same answer).

=item C<nested_child_field_not_writable>

A public child column that is not insertable. The code is
C<operation_forbidden> (HTTP 403).

=item C<nested_missing_required_write_fields>

A row without a field its domain requires on insert. The code is
C<missing_required_write_fields>, as for the root row; C<details.fields>
lists them.

=item C<foreign_key_tenant_scope_undeclared>

On a tenant-scoped write (an engine tenant, a required predicate, or a
tenant column on the root or a child), an assigned root or child field that
the domain identifies as a reference (a C<writes.constraints.foreign_keys>
entry or the owner key of a direct to-one association) without a
C<references.tenant_field>. The core then checks every reference against the
trusted tenant in the same statement. A column the domain does not declare
as a reference cannot be recognised and is not checked.

=back

An admitted tenant-scoped child on an engine without a trusted tenant gets
the scalar answer, C<missing_tenant_scope> (HTTP 403), with C<details.field>
naming the relationship. A reference to another tenant's row is C<cardinality_mismatch>,
as for a scalar insert. A database constraint broken by any row rolls back
the whole insert and answers as the same failure on a scalar insert:
C<database_check_violation>, C<database_not_null_violation> and
C<database_foreign_key_violation> are HTTP 422, and
C<database_unique_violation> keeps its scalar status (also 422).

For scalar and nested writes alike, such a refusal names no table, relation
or constraint: C<details> holds the C<constraint> kind (C<check>, C<unique>,
C<not_null> or C<foreign_key>) and a C<field> or C<fields> only when each is
a declared public field of the domain that owns the failing row: the root
domain, or the child domain of the relationship the row was sent under. A
column a domain does not declare, or declares internal or hidden, is never
named. The owning domain is the one whose table is the table the database
reports, compared as a whole name. When the database does not say which
table failed (a unique key on SQLite, MySQL, MariaDB or DuckDB), a name is
given only if every domain the insert wrote declares it public.

On PostgreSQL the SQLSTATE decides the kind whenever the driver reports one,
and a state outside class 23 is never a constraint kind; only without a
SQLSTATE is the start of the server's primary message read. A foreign key
declared C<RESTRICT> that still references a deleted row, or a row whose key
was changed, answers as any other foreign key does
(C<database_foreign_key_violation>, HTTP 422, C<details> holding only
C<< constraint => 'foreign_key' >>), whether the server reports it as
C<23001> (PostgreSQL 18) or as C<23503> (older servers). A unique key's
fields are read from the server's first C<DETAIL> line only: a plain or
quoted column name is named, and a key on an expression names nothing.
PostgreSQL names fields only for a violation that the server places in a
table and that the written statement raised itself. One raised inside a
trigger or a function (the server gives it a C<CONTEXT>), or with no table
(a trigger's own C<RAISE>), keeps its kind and names nothing. So does one
the server reports under another table's name: a partition of the written
table, or the base table of a written view. A domain's
table is a plain name that the connection's C<search_path> resolves, so the
schema the server reports cannot be compared here: a rewrite rule or an
updatable view that forwards the write to a table of the same name in
another schema raises no C<CONTEXT> and is taken for the written table.

On SQLite the kind is read from the fixed start of SQLite's own message,
which carries no written value. On MySQL and MariaDB the error number
decides the kind, and the unique key is the name that ends the server's
message (the duplicate value is printed before it). On DuckDB, where only a
unique violation is classified, the kind is read from the fixed start of
DuckDB's message, as plain text or as the JSON object C<SET errors_as_json>
produces. DuckDB quotes the key's values after its field names, so the
fields are named only for a key of one field, the domain's primary key or
a unique key the domain declares (C<writes.unique_keys>). A declared key's
name is never sent.

The message is fixed text: C<A value conflicts with an existing record.>,
C<A database validation constraint was not satisfied.>, C<A referenced
record does not exist or is not available.>, and for a missing value
C<Required field NAME was not provided.> or, when the field is not named,
C<A required database field was not provided.> L<Selecto::API> replaces the
message with its generic one in an ordinary response and keeps the kind and
the names in C<details>.

=head2 Limits: rows the core cannot govern

Every admitted relationship has a C<max_items>, so it is a collection rule,
and the core runs every row of a nested insert (root and children) through
its stored-rule path. That path type-checks only the fields that govern a
row. Any other field is stored as a scalar insert into the same domain
stores it, whatever its declared type (C<utc_datetime>, C<naive_datetime>,
C<float>, C<json>, C<uuid> included), its physical column type, or a
host-bound C<created_at> or C<modified_at> stamp. A value the database
coerces is stored coerced, and a value PostgreSQL cannot convert gets the
database's answer (C<query_error>), as for the scalar insert. A nested insert
still refuses these rows, which a scalar insert into the same domain
accepts:

=over 4

=item * a row whose own domain has data rules for insert at the input stage
only: every assigned field of that row is checked. With candidate,
transaction or evidence rules a scalar insert is checked in the same way;

=item * a row below an ancestor (its parent or any row above that) whose
rules read a relationship or a whole row rather than only that ancestor's
own fields: every assigned field of that row is checked;

=item * the fields the collection checks read: the ownership key bound from
the parent, the relationship's C<identity_fields> (by default the primary
key) and C<unique_by> fields, and the C<parent_key> (by default the primary
key) of each relationship of the row's own domain. They are refused in three
cases:

=over 4

=item * declared other than C<integer>, C<decimal>, C<string>, C<text>,
C<boolean> or C<date>;

=item * stored in a column whose physical type is not the plain counterpart
of the declared type: on PostgreSQL an enum or C<CHAR(n)> declared
C<string>, C<DOUBLE PRECISION> declared C<decimal>, C<INTEGER> declared
C<string>; on SQLite C<REAL> declared C<decimal> and C<INTEGER> declared
C<string>;

=item * sent as a value the scalar insert coerces: C<1.5>, C<" 7 "> or
C<"seven"> for an integer, C<"yes"> for a boolean, C<"NaN"> for a decimal;

=back

=item * on PostgreSQL, a table the core cannot protect while it reads the
rows. The root table counts for every nested insert, even one that sends an
empty list; a child table counts only when rows are sent to it. The insert
is refused when that table:

=over 4

=item * has any trigger;

=item * has a generated column;

=item * is partitioned, inherits from another table or is inherited from;

=item * has a rewrite rule;

=item * is not a plain table: a view, updatable or not, as the root's or a
child's source;

=item * cannot be locked by the connection's role. The core takes
C<SHARE ROW EXCLUSIVE> on each table, which needs C<UPDATE>, C<DELETE>,
C<TRUNCATE> or C<MAINTAIN> on it; a role with only C<SELECT> and C<INSERT>
is refused.

=back

A foreign key that references the root or a child table with C<CASCADE>,
C<SET NULL> or C<SET DEFAULT> (C<ON DELETE> or C<ON UPDATE>), such as the
child's own key to the root, does not refuse a nested insert: PostgreSQL runs
those actions only when a referenced row is deleted or its key is updated,
and a nested insert only inserts. The same holds for a core graph
(L<Selecto::Engine/execute_graph>) whose every node is an insert and that has
no owned sets. Otherwise a table so referenced is still refused, on
PostgreSQL, whenever the graph is checked at all, which is when any node has
stored rules or any relationship has a collection bound (C<max_items>,
C<unique_by> and the like), and the graph has any other node (update, upsert,
delete, or a read anchor with stored rules) or an owned set. Every node of
such a graph is checked against its storage, whether or not its own domain
has rules, and the first node on such a table answers
C<required_data_rule_pending> (reason C<storage>; from
L<Selecto::Engine/execute_graph> the details name the C<graph_node>);
nothing is written. A read anchor without stored rules is not projected and
not refused for this. A scalar or batch insert under candidate, transaction
or evidence rules is refused on such a table too. That refusal is kept for
scope in 0.6.0, not because the insert is unsafe: a statement that only
inserts fires no referential action, and a nested insert of the same row
with an empty child list is accepted.

On SQLite a trigger or a generated column refuses the scalar insert as well.

=back

Where a row is checked in full (the first two cases), it is checked after
its normalizers, as before. Only rows inserted from the request are
narrowed. Core graph nodes that update, upsert or delete are checked in full
as before, because their candidates merge stored rows.

The answer is C<required_data_rule_pending> (HTTP 422) with
C<details.issue> C<nested_rule_storage_unsupported> (a name specific to the
Perl runtime), C<details.field> naming
the relationship and C<details.index> the row (both absent for the root
row), and C<details.fields> the row's fields that caused it when the core
names them and each is a declared public field of that row's domain. Nothing
is written.

On SQLite a nested insert, even one that sends an empty list, is also
refused when the child's key column has another type affinity than the
parent key it holds (C<TEXT> for an C<INTEGER> key), or no declared type.
The answer is C<ownership_storage_not_evaluable> (HTTP 422): the core cannot
prove which stored rows the parent owns. Scalar inserts into either table
are accepted.

=head1 OWNED NESTED UPDATE DELTAS

  $handler->write($engine, {
      operation => 'update',
      filters   => [{field => 'id', op => 'eq', value => 42}],
      assignments => {
          status => 'dispatched',                       # optional
          steps  => {
              create => [{position => 3}],
              update => [{id => 101, note => 'done'}],
              delete => [{id => 102}],
          },
      },
  }, {if_match => '"3"'});

An update may change a root row's owned child rows in the same transaction.
Each relationship takes an object of explicit C<create>, C<update> and
C<delete> arrays. Rows it does not name are never touched, so a bare array is
always refused. The answer is C<< {operation => 'update', affected_rows => 1} >>.

With no root field in C<assignments> the root row is only located: its
filters, tenant and row revision (C<row_revision> or C<If-Match>, with the
usual 428 and 412) are enforced, it is not written, its C<UPDATE> triggers do
not fire, and root fields required on update are not asked for.

A relationship is admitted for deltas under the conditions above, with these
differences: the root's C<update> must be enabled; C<update> or C<delete>
must be allowed both by the relationship (C<allowed_ops>, or C<write>) and by
the child's C<writes.operations>; every identity field must be a public child
column; C<parent_key> must be the root's primary key; it must not declare
C<conflict>; and declared C<write.modes> must include C<delta>. One that
allows only C<insert> keeps answering C<nested_operation_not_insert>.

C<filters> are required. C<expected_count> other than 1, C<returning>,
C<conflict_target> and C<upsert_update_fields> are
C<nested_member_unsupported>. The three arrays together hold from one item to
C<max_items> (at most 100). C<create> items follow the insert rules above. An
C<update> item has the whole identity and at least one updatable field; a
C<delete> item has the identity only. The refusals of the insert section
apply, C<details.operation> naming the array and C<details.index> the item in
it, and these are added:

=over 4

=item C<nested_delta_not_object>, C<nested_delta_unknown_op>, C<nested_delta_empty>

The value is not an object, has another key, or names no item.

=item C<nested_delta_op_not_allowed>

The relationship or its child does not allow the operation
(C<write_operation_not_enabled>, HTTP 403).

=item C<nested_identity_missing>, C<nested_duplicate_identity>

An item leaves out an identity field or gives null, or two items name one row.

=item C<nested_update_empty>, C<nested_delete_extra_fields>

An update item changes nothing, or a delete item has other fields.

=back

A child row of another parent or tenant refuses the whole request as one that
does not exist does, with the same code, message and details, and nothing is
written: C<ambiguous_candidate_identity> where the relationship or the child has
rules that read the stored row, else C<cardinality_mismatch> (HTTP 422). The final
collection must satisfy C<min_items>, C<max_items> and C<unique_by>.

On PostgreSQL 17 and later two or more child changes of one relationship run
as one C<MERGE> when every row has a form for it. A row that assigns a
declared foreign key under a tenant, for one, runs in ordered statements.

The storage limits described for inserts hold for every updated or deleted
child row in full: a child table with triggers or with incoming C<CASCADE> or
C<SET> keys, or an updated child field whose type is not integer, decimal,
string, text, boolean or date, is refused with C<required_data_rule_pending>.
On PostgreSQL the root table of a delta may have ordinary triggers when its
domain has no C<rules>: after the writes, and before the transaction ends,
the root's key and its bounded collections are checked again. A deferrable
trigger is refused, and on SQLite so is any trigger on a root that is
written.

=head1 ERRORS

C<invalid_api_query>, C<invalid_api_write>, C<hidden_field>,
C<field_not_public>, C<missing_tenant_scope>, C<resource_not_found>, plus any engine or
query-library error.

=head1 EFFECTIVE READ TIMEZONE

C<default_timezone> is a trusted constructor option, never a request member.
A read uses the request timezone, then this default, then the connection's
session zone (UTC for SQLite and UTC-only hosts). Non-IANA session zones fall
back to UTC. PostgreSQL and DuckDB sample zone and C<CURRENT_DATE> once after
C<db_context> setup. Sampling failures fail the read. The zone applies to all
calendar operations and is echoed as C<meta.timezone>, including JSON exports.
A configured trusted clock still pins today in the effective zone; otherwise
a connection-default read uses its sampled date. Explicit and host-default
zones without a trusted clock use the host's current instant in that zone.

=head1 SEE ALSO

L<Selecto>, L<Selecto::API>, L<Selecto::Engine>, L<Selecto::QueryLibrary>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>


=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
