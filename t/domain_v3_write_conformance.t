use 5.034;
use strict;
use warnings;
use FindBin;
use File::Spec;
use Test::More;
use DBI          ();
use JSON::PP     ();
use Scalar::Util qw(blessed);
use Selecto::API::EngineHandler ();
use Selecto::Domain             ();
use Selecto::Domain::V3::Decode ();
use Selecto::Engine             ();
use Selecto::RowRevision        ();
use Selecto::SQLite             ();

# The shared cases about what a write, an action and a command of the host give.
# An answer of this library has no `rows`, `below` or `advice`, so these
# are not compared, and a refusal has the code of this library. A case that it does
# not pass stands below with the reason, and is refused.
my $STORED_RULES = 'SQLite cannot hold an upsert to all the rules of this table';
my %REFUSED = (
    (
        map { ( $_ => $STORED_RULES ) } qw(
          write:upsert_new
          write:upsert_there
          write:upsert_narrowed
          write:upsert_fill_same
          write:act_upsert_new
          write:act_upsert_there
          write:preview_new
        )
    ),
    (
        map { ( $_ => 'an action takes no groups' ) } qw(
          host:groups
          host:preview_groups
        )
    ),
    (
        map {
            ( $_ => 'the API does not offer rows below that a where may withhold' )
        } qw(
          limits:below_list_passes_withheld
          limits:below_list_passes_another
          limits:below_list_deletes
        )
    ),
    'limits:record_with_remarks' => 'an upsert writes no rows below',
    'limits:put_new'             =>
      'the transitions of a row that a command may have changed are not known',
    'host:checked' =>
      'an action has no place for the values that the host has checked',
    (
        map { ( $_ => 'the API gives a new row below its key, and a request cannot name one' ) } qw(
          write:lines_new
          write:lines_changes
          write:deep_new
          write:deep_new_line
        )
    ),
    (
        map { ( $_ => 'the API takes changes of rows below, and no full list' ) } qw(
          write:lines_full
          write:lines_none
          write:deep_full
          write:deep_not_named
          write:revision_below_left_out
        )
    ),
    (
        map { ( $_ => 'the API writes one level of rows below' ) } qw(
          write:deep_changes
          write:deep_full_in_changes
          write:deep_empty
          write:deep_each_line
          write:deep_no_left_out
        )
    ),
    (
        map { ( $_ => 'rows below that need rows below them are not offered by the API' ) } qw(
          write:deep_min_items
        )
    ),
    (
        map { ( $_ => 'an upsert writes no rows below' ) } qw(
          write:deep_upsert
          write:upsert_lines
        )
    ),
    (
        map { ( $_ => 'a row below has no revision in a request' ) } qw(
          write:revision_below
        )
    ),
    (
        map { ( $_ => 'an action takes the revision of one target' ) } qw(
          write:act_revisions
        )
    ),
    (
        map { ( $_ => 'where the rows below have rules, a list of them names rows that are there' ) } qw(
          write:act
          write:act_revision
          write:act_deep
        )
    ),
    (
        map { ( $_ => 'rules of rows below are not looked at in a preview' ) } qw(
          write:preview_lines
          write:preview_deep
        )
    ),
    (
        map { ( $_ => 'an action has no record of a retry_key' ) } qw(
          write:retry_yes
          host:command_again
          write:retry_preview
        )
    ),
);

# The codes that this library has for a refusal of remote_write.v1, where the engine
# or an action gives it and no route of the API.
my %SAME = (
    action_confirmation_required => ['action_needs_confirmation'],
    database_foreign_key_violation => ['cardinality_mismatch'],
    field_not_public               => ['unknown_field'],
    if_match_not_supported         => ['invalid_row_revision'],
    missing_required_write_fields  => ['missing_action_input'],
    operation_forbidden            =>
      [qw(action_capability_denied owned_children_prevent_delete)],
    transition_not_declared => ['invalid_action_transition'],
    invalid_api_write       => [
        qw(action_case_mismatch action_scope_mismatch cardinality_mismatch
          invalid_action_input invalid_action_intent invalid_value
          query_rule_violation unknown_action_input write_scope_violation)
    ],
);

# Refused too, but for another reason than the case has.
my %OTHERWISE = (
    (
        map { ( $_ => 'the guard of the stored row refuses it, which does not say why' ) } qw(
          write:fill_filled
          write:upsert_fill_other
        )
    ),
    (
        map { ( $_ => 'the rules of the rows are asked before the filters are compared' ) } qw(
          write:too_many_rows
        )
    ),
    (
        map { ( $_ => 'the rows below are looked up before they are changed' ) } qw(
          write:line_of_another
          write:act_target_as_number
        )
    ),
    (
        map { ( $_ => 'the API does not offer rows below that need rows, or may be withheld' ) } qw(
          write:lines_no_full_list
          write:deep_min_items_none
          write:deep_way_closed
          limits:agent_of_another_below
          limits:below_withheld_changed
          limits:below_withheld_deleted
          limits:below_of_another_changed
          limits:below_new_withheld
          limits:below_becomes_withheld
        )
    ),
    (
        map { ( $_ => 'the API refuses a new row below that names a row without a tenant' ) } qw(
          write:lines_too_many
          write:line_same_product
          write:line_rule
          write:line_rule_in_list
        )
    ),
    (
        map { ( $_ => 'the API knows no such member of a row below' ) } qw(
          write:line_names_owner
          write:revision_below_stale
          write:revision_below_delete_stale
        )
    ),
    (
        map { ( $_ => 'the API writes one level of rows below' ) } qw(
          write:deep_same_code
          write:deep_too_many
          write:deep_of_other_line
          write:deep_of_another
          write:deep_line_not_there
          write:deep_missing
          write:deep_rule
          write:deep_names_owner
          write:deep_all_or_nothing
        )
    ),
    (
        map { ( $_ => 'an action takes the revision of one target' ) } qw(
          write:act_revisions_stale
        )
    ),
    (
        map { ( $_ => 'the request is compared with the action before the domain asks for a right' ) } qw(
          write:act_unknown
          write:act_not_theirs
          write:act_two_targets
        )
    ),
    (
        map { ( $_ => 'rules of rows below are not looked at in a preview' ) } qw(
          write:preview_if
        )
    ),
    (
        map { ( $_ => 'an action takes no groups' ) } qw(
          host:group_input_missing
          host:group_rule
        )
    ),
    (
        map { ( $_ => 'an action has no place for the values that the host has checked' ) } qw(
          host:checked_other
          host:checked_exactly
          host:checked_nothing
        )
    ),
    (
        map { ( $_ => 'the transitions of a row that a command may have changed are not known' ) } qw(
          limits:put_elsewhere
          limits:put_outside
          limits:put_agent_of_another
        )
    ),
);

# A case that this library has no way to ask.
my %NOT_ASKED = (
    (
        map { ( $_ => 'a caller who only reads is a matter of the host' ) } qw(
          write:only_reads
          write:act_only_reads
          write:retry_no_longer
        )
    ),
    (
        map { ( $_ => 'so is the largest number of rows of a caller' ) } qw(
          write:more_than_allowed
          write:more_than_allowed_below
        )
    ),
    (
        map { ( $_ => 'so are the columns of a caller' ) } qw(
          write:revision_not_readable
          write:retry_no_longer_seen
          write:which_not_named
        )
    ),
    (
        map { ( $_ => 'the host keeps the record of each yes that has served' ) } qw(
          write:yes_used
        )
    ),
);

my $JSON = JSON::PP->new->canonical->allow_nonref;
my $copy = sub { Selecto::Domain::V3::Decode->copy( $_[0] ) };

sub fixture {
    my ($name) = @_;
    my $path =
      File::Spec->catfile( $FindBin::Bin, 'fixtures', 'write', "$name.cases.json" );
    open my $fh, '<:raw', $path or die "cannot read $path: $!";
    local $/;
    return Selecto::Domain::V3::Decode->decode(<$fh>);
}

# The tables with every column of the rows, and the keys that the domain says.
sub database {
    my ($doc) = @_;
    my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
        { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
    my %table = ( orders => $doc->{domain}{source}, %{ $doc->{domain}{schemas} } );
    my %name  = map { ( $_ => $table{$_}{source_table} ) } keys %table;
    for my $id ( sort keys %table ) {
        my $columns = $table{$id}{columns};
        my %type    = map {
            my $type = ( $columns->{$_} // {} )->{type} // '';
            (   $_ => $_ eq 'id'                          ? 'INTEGER PRIMARY KEY'
                : $type =~ /\A(?:bigint|integer|boolean)\z/ ? 'INTEGER'
                : $type eq 'decimal'                        ? 'NUMERIC'
                :                                             'TEXT' );
        } keys %$columns, map { keys %$_ } @{ $doc->{rows}{$id} // [] };
        $dbh->do( "CREATE TABLE $name{$id} ("
              . join( ', ', map { "\"$_\" $type{$_}" } sort keys %type )
              . ( $id eq 'orders' ? ', UNIQUE (tenant_id, number)' : '' )
              . ')' );
        put( $dbh, $name{$id}, $_ ) for @{ $doc->{rows}{$id} // [] };
    }
    $dbh->do( 'CREATE TABLE retry_keys (scope_key TEXT, retry_key TEXT,'
          . ' request_hash TEXT, response_json TEXT, UNIQUE (scope_key, retry_key))' );
    return ( $dbh, \%name );
}

sub plain {
    my ($value) = @_;
    return JSON::PP::is_bool($value) ? ( $value ? 1 : 0 )
      : ref($value)                  ? $JSON->encode($value)
      :                                $value;
}

sub put {
    my ( $dbh, $table, $row ) = @_;
    my @columns = sort keys %$row;
    $dbh->do(
        "INSERT INTO $table ("
          . join( ', ', map { "\"$_\"" } @columns )
          . ') VALUES ('
          . join( ', ', ('?') x @columns ) . ')',
        {},
        map { plain( $row->{$_} ) } @columns
    );
}

sub change {
    my ( $dbh, $table, $id, $set ) = @_;
    for my $column ( sort keys %$set ) {
        $dbh->do( "UPDATE $table SET \"$column\" = ? WHERE id = ?",
            {}, plain( $set->{$column} ), $id );
    }
}

sub stored {
    my ( $dbh, $name ) = @_;
    return {
        map {
            ( $_ => $dbh->selectall_arrayref("SELECT * FROM $_ ORDER BY id") )
        } sort values %$name
    };
}

# What the code of the host does in these cases.
sub command_of {
    my ( $doc, $case, $dbh ) = @_;
    my $value = sub {
        my ( $raw, $ask ) = @_;
        return $raw unless ref($raw) eq 'ARRAY';
        return $raw->[0] eq 'input'
          ? $ask->{inputs}{ $raw->[1] }
          : $ask->{scope}{ $raw->[1] };
    };
    return sub {
        my ( $tx, $ask ) = @_;
        my $does = $case->{command} // $doc->{commands}{ $ask->{host}{command} }
          // Selecto::Error->throw( 'unsupported_feature',
            'this host has no such command' );
        for my $target ( @{ $ask->{targets} } ) {
            my %set = map { ( $_ => $value->( $does->{set}{$_}, $ask ) ) }
              keys %{ $does->{set} // {} };
            change( $dbh, 'orders', $target->{id}, \%set );
        }
        my %answer;
        if ( $does->{insert} ) {
            my %row = map { ( $_ => $value->( $does->{insert}{$_}, $ask ) ) }
              keys %{ $does->{insert} };
            put( $dbh, 'orders', \%row );
            $answer{rows} = [ { id => $row{id} } ];
        }
        $answer{result} = { map { ( $_ => $value->( $does->{result}{$_}, $ask ) ) }
              keys %{ $does->{result} } }
          if $does->{result};
        $answer{refuse} = $does->{refuse} if exists $does->{refuse};
        return \%answer;
    };
}

# The stream stands in no table of the domain. What is compared is the version that
# the caller has seen.
sub events_of {
    my ($doc) = @_;
    return sub {
        my ( $tx, $ask ) = @_;
        my ($stream) = grep {
                 $_->{tenant} == $ask->{scope}{tenant}
              && $_->{aggregate} eq $ask->{stream}{aggregate}
              && $_->{stream} eq $ask->{stream}{id}
        } @{ $doc->{streams} };
        my $last = $stream ? $stream->{version} : 0;
        Selecto::Error->throw( 'stale_revision', 'the stream has other events' )
          unless $last == $ask->{expected_version};
        my $sku = $ask->{inputs}{sku};
        return { refuse => 'not_available' } if $sku eq 'gone';
        return { events => [] } if $sku eq 'same';
        return {
            events => [
                {
                    event => 'substitution_proposed',
                    data  => {
                        sku => $sku,
                        by  => $tx->{context}{user},
                        ( $sku eq 'wrong' ? ( why => 'x' ) : () ),
                    },
                }
            ]
        };
    };
}

# An action takes no groups here. One group is the same as the targets and the inputs
# of the action itself, so what such a case says of its command is asked that way.
sub without_groups {
    my ( $doc, $case ) = @_;
    my $one = sub {
        my ($request) = @_;
        my $groups = $request->{groups};
        return $request
          unless ref($groups) eq 'ARRAY' && @$groups == 1 && !$request->{targets};
        my %rest = %$request;
        delete $rest{groups};
        return { %{ $groups->[0] }, %rest };
    };
    my ($action) = $case->{to} =~ m{\Aactions/(\w+)\z} or return ( $doc, $case );
    my $declared = $doc->{domain}{actions}{$action} // {};
    my $request  = $one->( $case->{request} // {} );
    return ( $doc, $case )
      if !$declared->{groups} || $request == $case->{request};
    $doc  = $copy->($doc);
    $case = { %$case, request => $request };
    $case->{first} = { request => $one->( $case->{first}{request} ) }
      if $case->{first};
    $declared = $doc->{domain}{actions}{$action};
    $declared->{inputs} =
      { %{ $declared->{inputs} }, %{ delete( $declared->{groups} )->{inputs} } };
    return ( $doc, $case );
}

# What is said in another way here: the database gives the key of a new row below,
# which the API does not take.
sub as_here {
    my ($case) = @_;
    my $request = $copy->( $case->{request} // {} );
    my $values  = $request->{assignments};
    if ( $case->{error} && ref($values) eq 'HASH' ) {
        my $lists = $request->{operation} eq 'insert' ? $values : {};
        delete $_->{id} for map { ref($_) eq 'ARRAY' ? grep { ref } @$_ : () }
          values(%$lists), map { ref($_) eq 'HASH' ? $_->{create} : () } values %$values;
    }
    return { %$case, request => $request };
}

# The same tables with rules that only the values of a request have to keep, which
# SQLite can hold an upsert to.
sub with_input_rules {
    my ($doc) = @_;
    $doc = $copy->($doc);
    for my $column ( values %{ $doc->{domain}{source}{columns} } ) {
        $_->{stage} = 'input' for @{ $column->{rules} // [] };
    }
    return $doc;
}

sub run_case {
    my ( $file, $doc, $case, $more ) = @_;
    my $id = "$file:$case->{id}" . ( $more // '' );
    ( $doc, $case ) = without_groups( $copy->($doc), as_here($case) );
    my ( $dbh, $name ) = database($doc);
    my $raw = $copy->( $doc->{domain} );

    # Here an update of several rows says how many it may be.
    $raw->{writes}{update}{expected_cardinality} = [ 'at_most', 100 ];
    my $domain = Selecto::Domain->parse($raw);
    my $handler =
      Selecto::API::EngineHandler->new( retry_key_table => 'retry_keys' );
    my $engine = sub {
        my $caller = $doc->{callers}{ $_[0] };
        return Selecto::Engine->new(
            domain => $domain->with_capabilities( $caller->{capabilities} // [] ),
            adapter => Selecto::SQLite->new( dbh => $dbh ),
            ( $caller->{tenant} ? ( scope => { tenant => $caller->{tenant} } ) : () ),
            context         => { user => $caller->{user} },
            command_handler => command_of( $doc, $case, $dbh ),
            event_handler   => events_of($doc),
        );
    };
    my $revision = sub {
        my ( $of, $caller ) = @_;
        return $handler->query(
            $engine->( $caller // $case->{caller} ),
            {
                select  => [ 'id', 'aggregate_version' ],
                filters => [ { field => 'id', op => 'eq', value => $of->{id} } ],
            }
        )->{rows}[0][1];
    };
    my $then = sub {
        my ($rows) = @_;
        for my $table ( sort keys %{ $rows // {} } ) {
            change( $dbh, $name->{$table}, $_->{id}, $_ ) for @{ $rows->{$table} };
        }
    };
    my $ask = sub {
        my ( $caller, $request, $params, $yes ) = @_;
        my $with = $engine->($caller);
        return $handler->write( $with, $copy->($request), $params )
          if $case->{to} eq 'write';
        my ( undef, $action, $preview ) = split m{/}, $case->{to};
        my %intent = ( %{ $copy->($request) }, action => $action );
        my $returning = delete $intent{returning};
        my $targets   = delete $intent{targets};
        $targets = [ map { ref($_) eq 'HASH' && keys(%$_) == 1 ? $_->{id} : $_ } @$targets ]
          if $targets;
        $intent{target} =
          @$targets == 1 ? $targets->[0] : { ids => $targets }
          if $targets;
        my $needed = $domain->actions->{$action}{capability};
        my %has    = map { ( $_ => 1 ) }
          @{ $doc->{callers}{$caller}{capabilities} // [] };
        my %options = (
            resolver => sub {
                return !defined($needed) || $has{$needed} ? 'enabled' : 'disabled';
            },
        );
        my $plan = $with->plan_action( \%intent );
        return $with->preview_action( $plan, %options,
            ( $yes ? ( review => 1 ) : () ) )
          if $preview || $yes;
        $options{confirmed} = $params->{confirmed} if $params->{confirmed};
        $options{returning} = $returning
          if $returning
          && $plan->operation !~ /\A(?:host|events)\z/
          && !keys %{ $plan->collection_patches // {} };
        my $answer = $with->execute_action( $plan, %options );
        my $result = $answer->{result};
        if ( blessed($result) && $result->isa('Selecto::Write::Graph::Result') ) {
            my $root = $result->root->to_hash;
            delete $root->{values} unless $returning;
            $result = $root;
        }
        return {
            %{ blessed($result) ? $result->to_hash : $result },
            (
                exists $answer->{confirmed_by}
                ? ( confirmed_by => $answer->{confirmed_by} )
                : ()
            ),
        };
    };

    my $request = $copy->( $case->{request} // {} );
    my ( %params, @later );
    if ( my $seen = $case->{revision} ) {
        my $text = $revision->( $seen->{of}, $seen->{by} );
        if ( ( $seen->{in} // '' ) eq 'header' ) {
            $params{if_match} = "\"$text\"";
        }
        else { $request->{row_revision} = $text }
        change( $dbh, 'orders', $seen->{of}{id}, $seen->{then} ) if $seen->{then};
    }
    for my $seen ( @{ $case->{revisions} // [] } ) {
        my $table = $seen->{in};
        my $spec  = (
            $table eq 'orders'
            ? $doc->{domain}{source}
            : $doc->{domain}{schemas}{$table}
        );
        my $row = $dbh->selectrow_hashref(
            "SELECT * FROM $name->{$table} WHERE id = ?", {}, $seen->{of}{id} );
        my @columns = @{ $spec->{row_revision}{columns} };
        my $place   = $request;
        $place = ref($place) eq 'ARRAY' ? $place->[$_] : $place->{$_}
          for @{ $seen->{at} };
        $place->{row_revision} = Selecto::RowRevision->token(
            $spec->{row_revision},
            [ @$row{@columns} ],
            [ map { $spec->{columns}{$_}{type} } @columns ]
        );
        push @later, sub { change( $dbh, $name->{$table}, $row->{id}, $seen->{then} ) }
          if $seen->{then};
    }
    $_->() for @later;
    $params{if_match} = $case->{if_match} if exists $case->{if_match};
    my $yes;
    if ( $yes = $case->{yes} ) {
        my $shown = eval {
            $ask->(
                $case->{caller}, $yes->{of} // $yes->{to} // $request,
                {}, 1
            );
        };
        $params{confirmed} = { by => $yes->{by}, token => $shown->{review}{token} };
        $then->( $yes->{then} );
    }
    if ( my $first = $case->{first} ) {
        eval {
            $ask->(
                $first->{caller}  // $case->{caller},
                $first->{request} // $request, {%params}
            );
        };
        $then->( $first->{then} );
    }

    my $before = stored( $dbh, $name );
    my $answer = eval { $ask->( $case->{caller}, $request, \%params ) };
    my $error  = $@;
    if ( $case->{error} || $REFUSED{$id} ) {
        my $why = $REFUSED{$id} // $case->{why};
        is( ref($error), 'Selecto::Error', "$id is refused: $why" )
          or diag( $error || $JSON->encode($answer) );
        is_deeply( stored( $dbh, $name ), $before, "$id stores nothing" );
        return if $REFUSED{$id} || ref($error) ne 'Selecto::Error';
        my $code = $error->code;
        my $as   = $case->{error};
        my $same = grep { $code eq $_ } $as, @{ $SAME{$as} // [] };
        is( $same ? 1 : 0, $OTHERWISE{$id} ? 0 : 1,
            "$id: $as" . ( $OTHERWISE{$id} ? " ($OTHERWISE{$id})" : '' ) )
          or diag( "$code: " . $error->message );
        return;
    }
    is( $error, '', "$id succeeds" ) or return;
    my $data = $case->{data} // {};
    if ( ( $case->{to} // '' ) =~ m{/preview\z} ) {
        is_deeply( stored( $dbh, $name ), $before, "$id stores nothing" );
        return;
    }
    is( $answer->{affected_rows}, $data->{affected_rows}, "$id: affected rows" );
    for my $value ( values %{ $answer->{values} // {} } ) {
        $value = $JSON->decode($value) if ( $value // '' ) =~ /\A\{/;
    }
    is_deeply( $answer->{values}, $data->{values}, "$id: values" )
      if exists $answer->{values};
    is( !!$answer->{repeated}, !!$data->{repeated}, "$id: repeated" );
    is( !!$answer->{created}, !!$data->{created}, "$id: created" )
      if $case->{to} eq 'write';
    is( $answer->{confirmed_by}, $data->{confirmed_by}, "$id: confirmed by" );
    is_deeply( $answer->{outcome}{result}, $data->{result}, "$id: result" )
      if $data->{result};
    for my $table ( sort keys %{ $case->{after} // {} } ) {
        for my $row ( @{ $case->{after}{$table} } ) {
            my $is = $dbh->selectrow_hashref(
                "SELECT * FROM $name->{$table} WHERE id = ?",
                {}, $row->{id} );
            is_deeply(
                $is && { map { ( $_ => $is->{$_} ) } keys %$row },
                { map { ( $_ => plain( $row->{$_} ) ) } keys %$row },
                "$id: $table $row->{id} is stored"
            );
        }
    }
    for my $table ( sort keys %{ $case->{gone} // {} } ) {
        my ($left) = $dbh->selectrow_array( "SELECT COUNT(*) FROM $name->{$table}"
              . " WHERE id IN (@{[ join ', ', @{ $case->{gone}{$table} } ]})" );
        is( $left, 0, "$id: $table are gone" );
    }
    return;
}

my %known;
for my $file (qw(write host limits)) {
    my $doc = fixture($file);
    for my $case ( @{ $doc->{cases} } ) {
        my $id = "$file:$case->{id}";
        $known{$id} = 1;
        next if $NOT_ASKED{$id};
        run_case( $file, $doc, $case );
        run_case( $file, with_input_rules($doc), $case, ' with rules of input' )
          if ( $REFUSED{$id} // '' ) eq $STORED_RULES;
    }
}
is_deeply(
    [ grep { !$known{$_} } sort keys %REFUSED, keys %OTHERWISE,
        keys %NOT_ASKED ],
    [], 'every case that is listed is there'
);

done_testing;
