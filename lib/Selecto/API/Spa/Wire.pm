package Selecto::API::Spa::Wire;

use 5.034;
use Mojo::Base -base, -signatures;
use JSON::PP       ();
use Storable       qw(dclone);
use Scalar::Util   qw(blessed);
use Selecto::Error ();
use Encode         qw(encode_utf8);
use List::Util     qw(min max);
use Symbol         qw(gensym);
use Time::HiRes    qw(clock_gettime CLOCK_MONOTONIC);

my $JSON = JSON::PP->new->canonical->utf8;
my @FEATURES =
  qw(not_in field_choices picker_hidden true_percentage null_handling_auto api_console row_actions link_targets graph_series
  grid_colorize grid_export column_occurrences row_refresh);

sub refuse ( $class, $status, $code, $message, $details = undef ) {
    Selecto::Error->throw(
        'spa_wire',
        $message,
        {
            status => $status,
            code   => $code,
            (
                ref($details) eq 'HASH'
                  && keys %$details ? ( error_details => dclone($details) ) : ()
            ),
        }
    );
}

sub failure ( $class, $spa, $error ) {
    my ( $status, $code, $message, $error_details ) = (
        500, 'execution_error', 'The Selecto request could not be completed.',
        undef
    );
    if ( blessed($error) && $error->isa('Selecto::Error') ) {
        my $native = $error->code;
        if ( $native eq 'spa_wire' ) {
            ( $status, $code, $message, $error_details ) = (
                $error->details->{status}, $error->details->{code},
                $error->message,           $error->details->{error_details},
            );
        }
        elsif ( $native eq 'transaction_outcome_unknown' ) {

            # As the write route: never an answer that reads as "not saved".
            ( $status, $code, $message, $error_details ) = (
                500,
                $native,
'The connection was lost while the write was being saved. It may have been saved.',
                { transaction_state => 'unknown' }
            );
        }
        elsif ( $native eq 'action_needs_confirmation' ) {
            ( $status, $code, $message ) =
              ( 422, $native, 'A person has to confirm this action.' );
        }
        elsif ( $native eq 'action_confirmation_outdated' ) {
            ( $status, $code, $message ) = (
                409, $native,
'This action or one of its rows is not what was confirmed. Nothing was changed. Review it again.'
            );
        }
        elsif ( $native eq 'missing_tenant_scope' ) {
            ( $status, $code, $message ) =
              ( 403, $native, 'Trusted tenant scope is required.' );
        }
        elsif ( $native eq 'hidden_field' ) {
            ( $status, $code, $message ) =
              ( 403, 'hidden_field', 'Field is not exposed.' );
        }
        elsif ( $native eq 'query_timeout' ) {
            ( $status, $code, $message ) =
              ( 504, $native, 'The query took too long.' );
        }
        elsif ( $native eq 'invalid_spa_host' ) {

            # Keep the fixed 500 envelope for a broken host configuration.
        }
        elsif ( $native =~
            /\A(?:invalid_|unknown_|unsupported_|field_|filter_|api_)/ )
        {
            ( $status, $code, $message ) =
              ( 422, 'invalid_query', 'Unsupported or invalid query' );
        }
        elsif ( $native =~
            /\A(?:write_|action_|tenant_|host_bound|missing_host|ungoverned)/ )
        {
            ( $status, $code, $message ) =
              ( 403, 'forbidden', 'This operation is not permitted.' );
        }
        elsif ( $native =~ /\A(?:cardinality_mismatch|stale_revision)/ ) {
            ( $status, $code, $message ) = (
                409, 'record_changed',
'This record changed after you opened it. Reload the row and review the newer values.'
            );
        }
    }
    return {
        status => $status,
        json   => {
            schema => 'selecto.spa.error/v1',
            error  => {
                code    => $code,
                message => $message,
                issues  => [],
                (
                    ref($error_details) eq 'HASH' && keys %$error_details
                    ? ( details => dclone($error_details) )
                    : ()
                ),
            }
        }
    };
}

sub configure ( $class, $spa ) {
    for my $entry ( values %{ $spa->{by_id} } ) {
        next if $entry->{dynamic};
        $class->configure_entry( $spa, $entry );
    }
}

sub configure_entry ( $class, $spa, $entry ) {
    my $d = $entry->{descriptor};
    my %supported =
      map { ( $_ => 1 ) }
      ( @FEATURES,
        $spa->services ? @{ $spa->services->features($entry) } : () );
    $d->{protocolFeatures} = [
        grep { $supported{$_} }
          qw(not_in field_choices picker_hidden true_percentage null_handling_auto
          api_console row_actions link_targets saved_views_v2 graph_series grid_colorize grid_export column_occurrences localization
          action_presentation action_lookups canned_pages record_editor row_refresh query_options defer_count live_updates)
    ];
    for
      my $action ( @{ $d->{rowActions} // [] }, @{ $d->{detailActions} // [] } )
    {
        my $url = $action->{payload}{urlTemplate};
        Selecto::Error->throw( 'invalid_spa_host', 'Unsafe row-action URL' )
          if defined($url)
          && ( $url =~ m{\A//} || $url !~ m{\A(?:/(?!/)|https?://)}i );
    }
    for my $field ( @{ $d->{fields} } ) {
        my $url =
          ref( $field->{link} ) eq 'HASH' ? $field->{link}{urlTemplate} : undef;
        Selecto::Error->throw( 'invalid_spa_host', 'Unsafe field URL' )
          if defined($url)
          && ( $url =~ m{\A//} || $url !~ m{\A(?:/(?!/)|https?://)}i );
    }
    my %seen;
    $d->{protocolFeatures} =
      [ grep { !$seen{$_}++ } @{ $d->{protocolFeatures} } ];
    $d->{primaryKey} = $entry->{domain}->primary_key;
    require Selecto::API::Spa::Graph;
    Selecto::API::Spa::Graph->decorate($d);
    $d->{capabilities} //= [qw(detail aggregate graph)];
    if ( !$spa->services ) {
        $d->{capabilities} = [
            grep {
                $_ !~
                  /\A(?:saved_views|bulk_actions|record_editor|canned_pages)\z/
            } @{ $d->{capabilities} }
        ];
        delete @{$d}{qw(actions bulkActions recordEditors)};
    }
    $d->{exportFormats} = [
        qw(csv tsv json),
        eval { require Excel::Writer::XLSX; 1 } ? 'xlsx' : ()
      ]
      if grep { $_ eq 'export' } @{ $d->{capabilities} };
}

sub nested_detail ( $class, $spa, $entry, $run, $state, $orders, $page,
    $occurrences, $many )
{
    my $internal  = $state->{_internal_fields} // {};
    my $field_for = sub ($id) { $entry->{fields}{$id} // $internal->{$id} };
    my %nested    = map { ( $_ => 1 ) } map { @$_ } values %$many;
    my ( @select, @columns, %position, %seen );
    for my $o (@$occurrences) {
        next if $nested{ $o->{field} };
        my $f     = $field_for->( $o->{field} );
        my $n     = ++$seen{ $f->{id} };
        my $id    = $f->{id} . ( $n > 1 ? "~$n" : '' );
        my $alias = 'c' . scalar(@select);
        push @select, { field => $f->{selector}, alias => $alias };
        my $col_format = defined( $o->{format} ) ? $o->{format} : $f->{format};
        push @columns,
          {
            id    => $id,
            label => $o->{alias} // $f->{label},
            type  => $f->{type},
            ( defined($col_format) ? ( format => $col_format ) : () ),
            (
                ref( $f->{link} ) eq 'HASH' ? ( link => dclone( $f->{link} ) )
                : ()
            ),
            (
                ref( $f->{unit} ) eq 'HASH' ? ( unit => dclone( $f->{unit} ) )
                : ()
            ),
            $state->{_hidden}{ $f->{id} } ? ( hidden => JSON::PP::true ) : (),
            $n > 1 ? ( field => $f->{id}, occurrence => $n )             : ()
          };
        $position{$id} = $alias;
    }
    if ( !@select ) {
        push @select,
          { field => $entry->{domain}->primary_key, alias => 'root_identity' };
    }
    for my $path ( sort keys %$many ) {
        my @children;
        my @nested_fields;
        for my $id ( @{ $many->{$path} } ) {
            my $f   = $field_for->($id);
            my $key = $f->{selector} =~ s/\A[^.]+\.//r;
            push @children, { field => $f->{selector}, alias => $key };
            my $nested_format =
              (      ref( $state->{fieldConfigs} ) eq 'HASH'
                  && ref( $state->{fieldConfigs}{$id} ) eq 'HASH'
                  && defined( $state->{fieldConfigs}{$id}{format} ) )
              ? $state->{fieldConfigs}{$id}{format}
              : $f->{format};
            push @nested_fields,
              {
                id    => $id,
                key   => $key,
                label => $f->{label},
                type  => $f->{type},
                ( defined($nested_format) ? ( format => $nested_format ) : () ),
                (
                    ref( $f->{link} ) eq 'HASH'
                    ? ( link => dclone( $f->{link} ) )
                    : ()
                ),
                $state->{_hidden}{$id} ? ( hidden => JSON::PP::true ) : ()
              };
        }
        push @select, \@children;
        push @columns,
          {
            id           => $path,
            label        => $path,
            type         => 'nested',
            nestedFields => \@nested_fields
          };
    }
    my $result = $spa->_run(
        $run,
        {
            select     => \@select,
            row_format => 'objects',
            order_by   => [
                (
                    map {
                        +{
                            field => $entry->{fields}{ $_->{field} }{selector},
                            direction => $_->{direction} // 'asc'
                        }
                    } @$orders
                ),
                { field => $entry->{domain}->primary_key, direction => 'asc' }
            ],
            limit  => $page->{size},
            offset => ( $page->{number} - 1 ) * $page->{size}
        },
        'data'
    );
    my ( $total, $count_deferred );
    if ( $run->{defer_count} ) {
        if ( $result->{has_more} ) {
            $count_deferred = 1;
        }
        else {
            $total = ( $page->{number} - 1 ) * $page->{size} +
              scalar( @{ $result->{rows} } );
        }
    }
    else {
      # An inner join leaves rows out, so the total needs the joins of the page.
        local $run->{joined} = [
            ( map { $_->{field} } grep { ref($_) eq 'HASH' } @select ),
            map { $entry->{fields}{ $_->{field} }{selector} } @$orders
        ];
        $total = $spa->_run(
            $run,
            {
                select => [
                    {
                        aggregate => 'count_distinct',
                        field     => $entry->{domain}->primary_key,
                        alias     => 'total'
                    }
                ],
                limit => 1
            },
            'count'
        )->{rows}[0][0];
    }
    my @rows = map {
        my $r = $_;
        +{
            map {
                my $c = $_;
                $c->{id} => $c->{type} eq 'nested'
                  ? [
                    map {
                        my $child = $_;
                        +{
                            map {
                                $_->{key} => Selecto::API::Spa->wire_value(
                                    $child->{ $_->{key} },
                                    $_->{type} )
                            } @{ $c->{nestedFields} }
                        }
                    } @{ $r->{ $c->{id} } // [] }
                  ]
                  : Selecto::API::Spa->wire_value(
                    $r->{ $position{ $c->{id} } },
                    $c->{type}
                  )
            } @columns
        }
    } @{ $result->{rows} };
    return {
        schema  => 'selecto.spa.query-response/v1',
        columns => \@columns,
        rows    => \@rows,
        page    => {
            %$page,
            (
                $count_deferred
                ? (
                    hasMore       => JSON::PP::true,
                    countDeferred => JSON::PP::true
                  )
                : ( totalRows => 0 + ( $total // 0 ) )
            )
        }
    };
}

sub library ( $class, $entry, $state ) {
    my $selection = $state->{queryLibrary};
    return {} unless defined($selection);
    $class->refuse( 422, 'invalid_query',
        'Query library selection is invalid.' )
      unless ref($selection) eq 'HASH'
      && (!exists( $selection->{segments} )
        || ref( $selection->{segments} ) eq 'ARRAY' )
      && (!exists( $selection->{parameters} )
        || ref( $selection->{parameters} ) eq 'HASH' );
    my $published = $entry->{descriptor}{queryLibrary} // {};
    my @segments  = @{ $selection->{segments} // [] };
    my %segments  = map { ( $_->{id} => 1 ) } @{ $published->{segments} // [] };
    $class->refuse( 422, 'invalid_query', 'Unknown query-library segment.' )
      if grep { !defined($_) || ref($_) || !$segments{$_} } @segments;
    if ( defined( my $view = $selection->{view} ) ) {
        my ($definition) =
          grep { $_->{id} eq $view } @{ $published->{views} // [] };
        $class->refuse( 422, 'invalid_query', 'Unknown query-library view.' )
          unless $definition;
        require Selecto::QueryLibrary;
        push @segments,
          @{ Selecto::QueryLibrary->view_segments( $entry->{domain}, $view ) };
    }
    my %seen;
    return {
        segments   => [ grep { !$seen{$_}++ } @segments ],
        parameters => $selection->{parameters} // {}
    };
}

# An Explorer keeps one state for its list, aggregate and graph views and
# sends all of it, whichever view is open. The grid belongs to the aggregate
# view; the list and the graph leave the flag alone. validate_state refuses
# a flag that is not a boolean before anything asks.
sub grid ( $class, $view, $state ) {
    return $view eq 'aggregate' && $state->{aggregateGrid} ? 1 : 0;
}

sub validate_state ( $class, $spa, $entry, $body ) {
    my $s = $body->{state};
    return unless ref($s) eq 'HASH';
    for my $key (
        qw(aggregateGrid aggregateGridColorize rollup preventDenormalization))
    {
        $class->refuse( 422, 'invalid_query', 'Expected a boolean.' )
          if exists( $s->{$key} ) && !JSON::PP::is_bool( $s->{$key} );
    }
    $class->refuse( 422, 'invalid_query', 'Unsupported grid color scale.' )
      if exists( $s->{aggregateGridColorScale} )
      && ( ref( $s->{aggregateGridColorScale} )
        || ( $s->{aggregateGridColorScale} // '' ) !~ /\A(?:linear|log)\z/ );
    $class->refuse( 422, 'invalid_query', 'Unsupported export shape.' )
      if exists( $body->{exportShape} )
      && ( ref( $body->{exportShape} )
        || ( $body->{exportShape} // '' ) !~ /\A(?:rows|grid)\z/ );

    # Only the aggregate view shows the grid, so only there does it have to fit.
    my $grid = $class->grid( $body->{view}, $s );
    if ($grid) {
        $class->refuse( 422, 'invalid_query',
            'Aggregate grids require two groups and one measure without rollup.'
          )
          unless ref( $s->{groupBy} ) eq 'ARRAY'
          && @{ $s->{groupBy} } == 2
          && ref( $s->{aggregates} ) eq 'ARRAY'
          && @{ $s->{aggregates} } == 1
          && !$s->{rollup}
          && grep { $_ eq 'aggregate_grid' }
          @{ $entry->{descriptor}{capabilities} };
    }

    # The colors need the flag beside them in the state, whichever view is
    # open. A grid-shaped export needs the grid itself.
    $class->refuse( 422, 'invalid_query',
        'A bounded aggregate grid is required.' )
      if ( $s->{aggregateGridColorize} && !$s->{aggregateGrid} )
      || ( ( $body->{exportShape} // '' ) eq 'grid' && !$grid );
    for
      my $a ( @{ ref( $s->{aggregates} ) eq 'ARRAY' ? $s->{aggregates} : [] } )
    {
        next unless ref($a) eq 'HASH' && exists( $a->{ignoreNulls} );
        $class->refuse( 422, 'invalid_query', 'Invalid null handling.' )
          unless ( $a->{function} // '' ) eq 'sum'
          && ( JSON::PP::is_bool( $a->{ignoreNulls} )
            || !ref( $a->{ignoreNulls} )
            && ( $a->{ignoreNulls} // '' ) eq 'auto' );
    }
    for my $key (qw(fieldConfigs groupConfigs)) {
        $class->refuse( 422, 'invalid_query', 'Invalid field configuration.' )
          if exists( $s->{$key} ) && ref( $s->{$key} ) ne 'HASH';
        for my $id ( keys %{ $s->{$key} // {} } ) {
            my $config = $s->{$key}{$id};
            $class->refuse( 422, 'invalid_query',
                'Invalid field configuration.' )
              unless $entry->{fields}{$id} && ref($config) eq 'HASH';
            $class->refuse( 422, 'invalid_query',
                'Unsupported field configuration.' )
              if grep { $_ ne 'alias' && $_ ne 'format' } keys %$config;
            $class->refuse( 422, 'invalid_query', 'Invalid field label.' )
              if exists( $config->{alias} )
              && !$spa->_valid_label( $config->{alias} );
        }
    }
    if ( exists( $s->{graph} ) && defined( $s->{graph} ) ) {
        require Selecto::API::Spa::Graph;
        Selecto::API::Spa::Graph->validate( $s,
            $spa->limits->{max_graph_series},
            $entry->{descriptor} );
    }
}

sub color ( $class, $body, $response ) {
    return
      unless $class->grid( $body->{view}, $body->{state} )
      && $body->{state}{aggregateGridColorize};
    my $column = $response->{columns}[-1]{id};
    my @values = map { 0 + $_->{$column} }
      grep { defined( $_->{$column} ) } @{ $response->{rows} };
    my @positive = grep { $_ > 0 } @values;
    $response->{gridColor} = {
        scale           => $body->{state}{aggregateGridColorScale} // 'linear',
        measure         => $column,
        minimum         => @values   ? min(@values)   : undef,
        maximum         => @values   ? max(@values)   : undef,
        minimumPositive => @positive ? min(@positive) : undef
    };
}

sub pivot ( $class, $body, $response ) {
    my ( $first, $second ) = @{ $body->{state}{groupBy} };
    my ( @left, @top, %left, %top, %cells );
    my $measure = $response->{columns}[-1];
    for my $r ( @{ $response->{rows} } ) {
        my ( $a, $b ) = map { $JSON->encode( $r->{$_} ) } ( $first, $second );
        push @left, [ $a, $r->{$first} ]  unless $left{$a}++;
        push @top,  [ $b, $r->{$second} ] unless $top{$b}++;
        $cells{$a}{$b} = $r->{ $measure->{id} };
    }
    $class->refuse( 422, 'result_limit_exceeded',
        'Grid axis product exceeds the limit.' )
      if @left * @top > 10000;
    my @columns = (
        { %{ $response->{columns}[0] }, type => 'text' },
        map {
            +{
                id    => "grid:$_",
                label => defined( $top[$_][1] ) ? "$top[$_][1]" : '[NULL]',
                type  => $measure->{type}
            }
        } 0 .. $#top
    );
    my @rows = map {
        my ( $key, $label ) = @$_;
        +{
            $first => $label,
            map { ( "grid:$_" => $cells{$key}{ $top[$_][0] } ) } 0 .. $#top
        }
    } @left;
    return { %$response, columns => \@columns, rows => \@rows };
}

sub _domain_wire_type ($domain_type) {
    my $t = lc( $domain_type // 'string' );
    return 'integer' if $t =~ /\A(?:integer|int|smallint|bigint|id)\z/;
    return 'decimal' if $t =~ /\A(?:decimal|numeric|number)\z/;
    return 'float'   if $t =~ /\A(?:float|double|real)\z/;
    return 'boolean' if $t =~ /\A(?:bool|boolean)\z/;
    return 'date'    if $t eq 'date';
    return 'time'    if $t eq 'time';
    return 'datetime'
      if $t =~
/\A(?:utc_datetime|naive_datetime|epoch_datetime|datetime|timestamp|timestamptz)\z/;
    return 'uuid' if $t eq 'uuid';
    return 'json' if $t =~ /\A(?:json|jsonb)\z/;
    return 'text';
}

sub _resolve_internal_link_target ( $entry, $target_id, $owner_id ) {
    return
      unless defined($target_id) && !ref($target_id) && length($target_id);
    my $domain   = $entry->{domain} or return;
    my $selector = $target_id =~ s/\Asource\.//r;
    my $resolved = eval { $domain->resolve($selector) };
    return unless $resolved;
    my $meta = $domain->field_metadata($selector);
    return
      if ref($meta) eq 'HASH' && ( $meta->{hidden} || $meta->{redacted} );
    my @assocs = @{ $resolved->{associations} // [] };

    if ( grep { $_->cardinality eq 'many' } @assocs ) {
        return unless @assocs == 1;
        my $owner_field = $entry->{fields}{$owner_id};
        return unless $owner_field;
        my $owner_resolved =
          eval { $domain->resolve( $owner_field->{selector} ) };
        my @owner_assocs =
          $owner_resolved ? @{ $owner_resolved->{associations} // [] } : ();
        return
          unless @owner_assocs == 1
          && ( $owner_resolved->{association_path} // '' ) eq
          ( $resolved->{association_path} // '' );
    }
    return {
        id         => $target_id,
        selector   => $selector,
        label      => $target_id,
        type       => _domain_wire_type( $resolved->{type} ),
        selectable => JSON::PP::true,
    };
}

sub prepare_detail ( $class, $spa, $entry, $state ) {
    return unless ref($state) eq 'HASH' && ref( $state->{selected} ) eq 'ARRAY';
    delete $state->{_hidden};
    delete $state->{_internal_fields};
    my $action_id = $state->{rowClickAction}
      // $entry->{descriptor}{defaults}{rowClickAction} // '__default_modal__';
    $class->refuse( 422, 'invalid_query', 'Invalid row action.' )
      if ref($action_id);
    my @requirements;
    if ( $action_id ne '' && $action_id ne '__default_modal__' ) {
        my ($action) = grep { $_->{id} eq $action_id } (
            @{ $entry->{descriptor}{rowActions}    // [] },
            @{ $entry->{descriptor}{detailActions} // [] }
        );
        $class->refuse( 422, 'invalid_query',
            "Unknown row action '$action_id'." )
          unless $action;
        push @requirements,
          map { +{ id => $_, kind => 'row_action', owner => $action_id } }
          @{ $action->{requiredFields} // [] };
    }
    for my $action ( @{ $entry->{descriptor}{actions} // [] } ) {
        if ( ref( $action->{selection} ) eq 'HASH' ) {
            my $aid = $action->{id} // 'action';
            for my $req_id (
                (
                    grep { defined }
                    @{ $action->{selection} }{qw(targetField eligibilityField)}
                ),
                (
                    map { $_->{field} }
                      @{ $action->{selection}{rowDetails} // [] }
                ),
              )
            {
                push @requirements,
                  { id => $req_id, kind => 'action', owner => $aid };
            }
        }
    }
    for my $id ( @{ $state->{selected} } ) {
        my $field = $entry->{fields}{$id};
        if (   $field
            && ref( $field->{link} ) eq 'HASH'
            && defined( $field->{link}{targetField} ) )
        {
            push @requirements,
              {
                id    => $field->{link}{targetField},
                kind  => 'link',
                owner => $id
              };
        }
    }
    my %selected = map { ( $_ => 1 ) } @{ $state->{selected} };
    for my $req (@requirements) {
        my $id = $req->{id};
        if ( !$entry->{fields}{$id} ) {
            if (
                $req->{kind} eq 'link'
                && ( my $internal =
                    _resolve_internal_link_target( $entry, $id, $req->{owner} )
                )
              )
            {
                $state->{_internal_fields}{$id} = $internal;
            }
            else {
                my $msg =
                  $req->{kind} eq 'link'
                  ? "Link on '$req->{owner}' requires unavailable field '$id'."
                  : $req->{kind} eq 'action'
                  ? "Action '$req->{owner}' requires unavailable field '$id'."
                  : "Row action '$req->{owner}' requires unavailable field '$id'.";
                $class->refuse( 422, 'invalid_query', $msg );
            }
        }
        next if $selected{$id}++;
        push @{ $state->{selected} }, $id;
        push @{ $state->{columns} }, { field => $id }
          if ref( $state->{columns} ) eq 'ARRAY';
        $state->{_hidden}{$id} = 1;
    }
}

sub field_id ( $class, $entry, $selector ) {
    return undef unless defined($selector) && !ref($selector);
    my ($field) =
      grep { $_->{selector} eq $selector } values %{ $entry->{fields} };
    return $field ? $field->{id} : undef;
}

sub primary_key ( $class, $entry ) {
    my $key = $entry->{domain}->primary_key;
    return $class->field_id( $entry, $key );
}

sub engine ( $class, $entry, $context ) {
    my $engine =
      ref( $entry->{engine} ) eq 'CODE'
      ? $entry->{engine}->($context)
      : $entry->{engine};
    Selecto::Error->throw( 'invalid_spa_host',
        'Engine factory returned a different domain' )
      unless blessed($engine)
      && $engine->isa('Selecto::Engine')
      && $engine->domain->fingerprint eq $entry->{domain}->fingerprint;
    return $engine->assert_tenant_boundary( access => 'read' );
}

sub entry ( $class, $spa, $id, $context = undef ) {
    return $spa->resolve_entry( $id, $context );
}

sub authorize ( $class, $spa, $context, $domain_id, $operation ) {
    return 1
      unless ref($context) eq 'HASH'
      && ref( $context->{_spa_authorize} ) eq 'CODE';
    my $ok = $context->{_spa_authorize}
      ->( $context->{controller}, $domain_id, $operation );
    $class->refuse( 403, 'forbidden', 'This operation is not permitted.' )
      unless $ok;
    return 1;
}

# Check every field-bearing location before compilation, including saved states.
# A descriptor may narrow the domain, but it never grants access to a secret.
sub validate_fields ( $class, $spa, $entry, $body ) {
    return unless ref($body) eq 'HASH';
    my @ids;
    my $s = $body->{state};
    if ( ref($s) eq 'HASH' ) {
        for my $key (qw(selected groupBy)) {
            push @ids, @{ $s->{$key} } if ref( $s->{$key} ) eq 'ARRAY';
        }
        for my $key (qw(columns aggregates orderBy)) {
            push @ids,
              map { ref($_) eq 'HASH' ? $_->{field} : () } @{ $s->{$key} }
              if ref( $s->{$key} ) eq 'ARRAY';
        }
        push @ids, keys %{ $s->{$_} }
          for grep { ref( $s->{$_} ) eq 'HASH' } qw(fieldConfigs groupConfigs);
        if ( ref( $s->{graph} ) eq 'HASH' ) {
            for my $key (qw(seriesGroup series colorBy patternBy)) {
                push @ids, $s->{graph}{$key}
                  if exists( $s->{graph}{$key} )
                  && defined( $s->{graph}{$key} )
                  && !ref( $s->{graph}{$key} );
            }
        }
    }
    my $walk;
    $walk = sub ( $group, $depth ) {
        $class->refuse(
            422, 'filter_depth_exceeded',
            'Filter nesting exceeds the limit.',
            { limit => 0 + $spa->limits->{filter_depth} }
        ) if $depth > $spa->limits->{filter_depth};
        return unless ref($group) eq 'HASH';
        if ( ref( $group->{items} ) eq 'ARRAY' ) {
            $walk->(
                $_,
                $depth + ( ref($_) eq 'HASH' && exists( $_->{items} ) ? 1 : 0 )
            ) for @{ $group->{items} };
        }
        else { push @ids, $group->{field} }
    };
    $walk->( $body->{filters}, 0 );
    for my $id (@ids) {
        next unless defined($id) && !ref($id) && !$entry->{fields}{$id};
        my $selector = $id =~ s/\Asource\.//r;
        if ( eval { $entry->{domain}->resolve($selector); 1 }
            && !$entry->{domain}->field_is_public($selector) )
        {
            $class->refuse( 403, 'hidden_field', 'Field is not exposed.' );
        }
    }
}

sub dispatch ( $class, $spa, $request ) {
    my ( $method, $path, $context ) = @{$request}{qw(method path context)};
    my $base   = $spa->base_path;
    my $params = $request->{params} // {};
    if ( $method eq 'GET' && $path eq "$base/domains" ) {
        my @allowed_ids = grep {
            !(     ref($context) eq 'HASH'
                && ref( $context->{_spa_authorize} ) eq 'CODE' )
            || $context->{_spa_authorize}
              ->( $context->{controller}, $_, 'read' )
        } @{ $spa->domain_ids };
        return {
            status => 200,
            json   => $spa->services
            ? $spa->services->descriptors( $spa, $context, \@allowed_ids )
            : [ map { $spa->descriptor( $_, $context ) } @allowed_ids ],
        };
    }
    if ( $method eq 'GET' && $path =~ m{\A\Q$base\E/domains/([^/]+)\z} ) {
        my $id = $1;
        $class->authorize( $spa, $context, $id, 'read' );
        my $raw = $spa->{by_id}{$id};
        if (   $raw
            && $spa->services
            && $spa->services->can('prepare_descriptor_context') )
        {
            $context =
              $spa->services->prepare_descriptor_context( $spa, $raw, $params,
                $context );
        }
        my $entry = $class->entry( $spa, $id, $context );
        return {
            status => 200,
            json   => $spa->services
            ? $spa->services->descriptor( $spa, $entry, $context )
            : $spa->descriptor( $id, $context )
        };
    }
    my $body = $request->{body};
    if ( $method eq 'POST' && $path eq "$base/query" ) {
        my $id = ref($body) eq 'HASH' ? $body->{domainId} : undef;
        $class->authorize( $spa, $context, $id, 'read' )
          if defined $id && !ref($id);
        $class->entry( $spa, $id, $context )
          if ref($body) eq 'HASH'
          && !($spa->services
            && $spa->services->can('prepare_query_context') );
        return { status => 200, json => $spa->query( $body, $context ) };
    }
    if ( $method eq 'POST' && $path eq "$base/query/count" ) {
        my $id = ref($body) eq 'HASH' ? $body->{domainId} : undef;
        $class->authorize( $spa, $context, $id, 'read' )
          if defined $id && !ref($id);
        $class->entry( $spa, $id, $context )
          if ref($body) eq 'HASH'
          && !($spa->services
            && $spa->services->can('prepare_query_context') );
        return { status => 200, json => $spa->count( $body, $context ) };
    }
    if ( $method eq 'POST' && $path =~ m{\A\Q$base\E/exports/([^/]+)\z} ) {
        my $id = ref($body) eq 'HASH' ? $body->{domainId} : undef;
        $class->authorize( $spa, $context, $id, 'export' )
          if defined $id && !ref($id);
        return $class->export( $spa, $body, $1, $context );
    }
    if ( $method eq 'POST' && $path eq "$base/rows/refresh" ) {
        my $id = ref($body) eq 'HASH'
          && ref( $body->{query} ) eq 'HASH' ? $body->{query}{domainId} : undef;
        $class->authorize( $spa, $context, $id, 'read' )
          if defined $id && !ref($id);
        return {
            status => 200,
            json   => $class->refresh( $spa, $body, $context )
        };
    }
    return $spa->services->request( $spa, $request ) if $spa->services;
    return undef;
}

sub refresh ( $class, $spa, $body, $context ) {
    $class->refuse( 422, 'invalid_row_refresh',
        'Row refresh request is invalid.' )
      unless ref($body) eq 'HASH'
      && ( $body->{schema} // '' ) eq 'selecto.spa.row-refresh-request/v1'
      && ref( $body->{query} ) eq 'HASH'
      && ( $body->{query}{view} // '' ) eq 'detail'
      && ref( $body->{rowIds} ) eq 'ARRAY'
      && @{ $body->{rowIds} } >= 1
      && @{ $body->{rowIds} } <= 100;
    my $query = dclone( $body->{query} );
    my $entry = $class->entry( $spa, $query->{domainId}, $context );
    my $pk    = $class->primary_key($entry);
    $class->refuse( 422, 'invalid_row_refresh',
        'A public primary key is required.' )
      unless $pk;
    my ( %seen, @ids );
    for my $id ( @{ $body->{rowIds} } ) {
        $class->refuse( 422, 'invalid_row_refresh', 'Invalid row identity.' )
          if !defined($id) || ref($id) || length("$id") > 200;
        push @ids, $spa->_scalar( $entry->{fields}{$pk}, $id )
          unless $seen{"$id"}++;
    }

    # Validate the submitted query first; adding the primary key must not repair
    # an invalid client state or omit a forbidden field.
    $spa->_query( $query, $context, { validate_only => 1 } );
    my $ids_filter =
      { field => $entry->{fields}{$pk}{selector}, op => 'in', value => \@ids };
    my $selected = $query->{state}{selected};
    push @$selected, $pk unless grep { $_ eq $pk } @$selected;
    if ( ref( $query->{state}{columns} ) eq 'ARRAY'
        && !grep { $_->{field} eq $pk } @{ $query->{state}{columns} } )
    {
        push @{ $query->{state}{columns} }, { field => $pk };
    }
    $query->{page} = { number => 1, size => scalar @ids };
    local $spa->{limits} = {
        %{ $spa->limits },
        selected  => $spa->limits->{selected} + 1,
        columns   => $spa->limits->{columns} + 1,
        page_size => max( $spa->limits->{page_size}, scalar @ids )
    };

    # Reconstruct the handler and its native limits together, retaining the
    # engine's independent ceilings. The PK predicate is trusted canonical
    # intent, never a client filter requiring a descriptor operator grant.
    require Selecto::Limits;
    my $handler = $spa->{handler};
    my $values  = max( $handler->max_filter_values, scalar @ids );
    local $spa->{handler} = Selecto::API::EngineHandler->new(
        %$handler,
        max_fields        => $handler->max_fields + 1,
        max_filters       => $handler->max_filters + 1,
        max_filter_values => $values,
        max_limit         => max( $handler->max_limit, scalar @ids ),
        limits            => Selecto::Limits->new(
            %{ $handler->limits },
            max_fields        => $handler->max_fields + 1,
            max_filter_values => $values
        )
    );
    local $entry->{fields}{$pk} =
      { %{ $entry->{fields}{$pk} }, selectable => JSON::PP::true };
    my $response =
      $spa->_query( $query, $context, { filters => [$ids_filter] } );
    my %found = map { ( $_->{$pk} => 1 ) } @{ $response->{rows} };
    my $probe = dclone($query);
    $probe->{state} = { selected => [$pk] };
    delete $probe->{filters};
    my $visible =
      $spa->_query( $probe, $context, { filters => [$ids_filter] } );
    my %visible = map { ( $_->{$pk} => 1 ) } @{ $visible->{rows} };
    return {
        schema     => 'selecto.spa.row-refresh/v1',
        domainId   => $entry->{descriptor}{id},
        primaryKey => $pk,
        columns    => $response->{columns},
        rows       => $response->{rows},
        tombstones => [
            map {
                +{
                    rowId  => $_,
                    reason => $visible{"$_"} ? 'filtered_out' : 'unavailable'
                }
            } grep { !$found{"$_"} } @ids
        ]
    };
}

sub export ( $class, $spa, $body, $format, $context ) {
    $class->refuse( 400, 'unsupported_export_format',
        'Export format must be one of: xlsx, csv, tsv, json.' )
      unless $format =~ /\A(?:csv|tsv|json|xlsx)\z/;
    $class->refuse( 422, 'invalid_query', 'Query request is invalid.' )
      unless ref($body) eq 'HASH';
    my $raw_entry = $spa->{by_id}{ $body->{domainId} // '' };
    if (   $raw_entry
        && $spa->services
        && $spa->services->can('prepare_query_context') )
    {
        $context =
          $spa->services->prepare_query_context( $spa, $raw_entry, $body,
            $context );
    }
    my $entry = $class->entry( $spa, $body->{domainId}, $context );
    my $policy =
      ( $spa->services && $spa->services->can('export_policy') )
      ? $spa->services->export_policy( $spa, $entry, $context )
      : {};
    my $descriptor =
        $spa->services
      ? $spa->services->descriptor( $spa, $entry, $context )
      : $entry->{descriptor};
    if ( my $authorize = $entry->{spec}{export_authorizer} ) {
        $class->refuse( 403, 'export_not_allowed', 'Export is not permitted.' )
          unless $authorize->($context);
    }
    if ( exists( $policy->{allowed} ) && !$policy->{allowed} ) {
        $class->refuse( 403, 'export_not_allowed', 'Export is not permitted.' );
    }
    $class->refuse( 501, 'export_not_supported',
        'Domain does not advertise full-result export support.' )
      unless grep { $_ eq 'export' } @{ $descriptor->{capabilities} // [] };
    my $max_rows =
      defined( $entry->{spec}{max_export_rows} )
      ? $entry->{spec}{max_export_rows}
      : defined( $policy->{max_export_rows} )
      ? min( $policy->{max_export_rows}, $spa->max_export_rows )
      : $spa->max_export_rows;
    my $max_bytes =
      defined( $entry->{spec}{max_export_bytes} )
      ? $entry->{spec}{max_export_bytes}
      : defined( $policy->{max_export_bytes} )
      ? min( $policy->{max_export_bytes}, $spa->max_export_bytes )
      : $spa->max_export_bytes;
    my $max_seconds = $policy->{max_export_seconds}
      // $entry->{spec}{max_export_seconds};
    my $lease =
      ( $spa->services && $spa->services->can('acquire_export_lease') )
      ? $spa->services->acquire_export_lease( $spa, $entry, $context )
      : undef;
    my $started    = clock_gettime(CLOCK_MONOTONIC);
    my $check_time = sub {
        $class->refuse( 422, 'export_limit_exceeded',
            'Export exceeded its time limit.' )
          if defined($max_seconds)
          && ( clock_gettime(CLOCK_MONOTONIC) - $started ) >= $max_seconds;
    };
    my $out = eval {
        my $handler = $spa->{handler};
        local $spa->{handler} = Selecto::API::EngineHandler->new(
            %$handler,
            bounded_results             => 1,
            collection_parent_lookahead => 1,
            collection_json_budget      => $max_bytes,
            limits                      => $handler->limits->tightened(
                max_response_bytes    => $max_bytes,
                max_result_cell_bytes => $max_bytes,
                max_total_cells       => 100_000
            )
        );
        my $q = dclone($body);
        $q->{page} =
          { number => 1, size => min( $spa->limits->{page_size}, 100 ) };
        my ( $response, @rows, $cells, $materialized_bytes );
        my $fetch = sub {
            $check_time->();
            my $r = eval { $spa->query( $q, $context ) };
            if ( my $error = $@ ) {
                $class->refuse( 422, 'export_limit_exceeded',
                    'Export is too large. Add filters.' )
                  if blessed($error)
                  && $error->isa('Selecto::Error')
                  && $error->code =~
                  /(?:limit_exceeded|result_limit|response_limit)/;
                die $error;
            }
            return $r;
        };
        ( $cells, $materialized_bytes ) = ( 0, 0 );
        my $account = sub ($v) {
            my @pending = ($v);
            while (@pending) {
                my $item = pop @pending;
                if    ( ref($item) eq 'HASH' )  { push @pending, values %$item }
                elsif ( ref($item) eq 'ARRAY' ) { push @pending, @$item }
                else                            { ++$cells }
                $class->refuse( 422, 'export_limit_exceeded',
                    'Export exceeds the materialized cell limit.' )
                  if $cells > 100_000;
            }
        };
        while (1) {
            my $next = $fetch->();
            $response //= $next;
            $class->refuse( 422, 'export_limit_exceeded',
                'Export is too large. Add filters.' )
              if $next->{page}{totalRows} > $max_rows;
            for my $r ( @{ $next->{rows} } ) {
                $check_time->();
                $account->($r);
                $materialized_bytes += length( $JSON->encode($r) );
                $class->refuse( 422, 'export_limit_exceeded',
                    'Export exceeds the byte limit.' )
                  if $materialized_bytes > $max_bytes;
                push @rows, $r;
                $class->refuse( 422, 'export_limit_exceeded',
                    'Export is too large. Add filters.' )
                  if @rows > $max_rows;
            }
            last if @rows >= $response->{page}{totalRows};
            $class->refuse( 422, 'export_limit_exceeded',
                'Export changed during execution. Retry with filters.' )
              unless @{ $next->{rows} };
            ++$q->{page}{number};
        }
        if ( ( $body->{exportShape} // '' ) eq 'grid' ) {
            $response->{rows} = \@rows;
            $response         = $class->pivot( $body, $response );
            @rows             = @{ $response->{rows} };
            $cells            = 0;
            $account->($_) for @rows;
        }
        my @columns = grep { !$_->{hidden} } @{ $response->{columns} };
        my ( %used, @headers );
        for my $c (@columns) {
            my $label = $c->{label} // '';
            my $n     = ++$used{$label};
            push @headers, $n == 1 ? $label : "$label ($n)";
        }
        my ( $bytes, $type );
        if ( $format eq 'json' ) {
            $bytes = '';
            my $append = sub ($chunk) {
                $class->refuse( 422, 'export_limit_exceeded',
                    'Export exceeds the byte limit.' )
                  if length($bytes) + length($chunk) > $max_bytes;
                $bytes .= $chunk;
            };
            $append->( '{"scope":"all","columns":'
                  . $JSON->encode( \@headers )
                  . ',"rows":[' );
            for my $i ( 0 .. $#rows ) {
                my $r = $rows[$i];
                $append->(
                    ( $i ? ',' : '' )
                    . $JSON->encode(
                        {
                            map { $headers[$_] => $r->{ $columns[$_]{id} } }
                              0 .. $#columns
                        }
                    )
                );
            }
            $append->( '],"rowCount":' . scalar(@rows) . "}\n" );
            $type = 'application/json; charset=utf-8';
        }
        elsif ( $format eq 'xlsx' ) {
            $class->refuse( 501, 'export_not_supported',
                'XLSX encoder is not installed.' )
              unless eval { require Excel::Writer::XLSX; 1 };
            my $buffer = { bytes => '', maximum => $max_bytes };
            my $fh     = gensym;
            tie *$fh, 'Selecto::API::Spa::Wire::Buffer', $buffer;
            my $book  = Excel::Writer::XLSX->new($fh);
            my $sheet = $book->add_worksheet('Selecto');
            $sheet->write_string( 0, $_, $headers[$_] ) for 0 .. $#columns;
            for my $r ( 0 .. $#rows ) {
                for my $c ( 0 .. $#columns ) {
                    my $v = $rows[$r]{ $columns[$c]{id} };
                    next unless defined $v;
                    $v = JSON::PP->new->canonical->encode($v) if ref($v);
                    $class->refuse( 422, 'export_limit_exceeded',
                        'An XLSX cell exceeds the limit.' )
                      if length($v) > 32_767;
                    $sheet->write_string( $r + 1, $c, "$v" );
                }
            }
            $book->close;
            $bytes = $buffer->{bytes};
            close $fh;
            $type =
'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';
        }
        else {
            my $sep  = $format eq 'csv' ? ',' : "\t";
            my $cell = sub ($v) {
                $v = '' unless defined $v;
                $v = JSON::PP->new->canonical->encode($v) if ref($v);
                $v = "'$v" if "$v" =~ /\A(?:[\t\r\n]|\s*[=+\-@])/;
                $v =~ s/"/""/g;
                return $v =~ /["\t\r\n\x{80}-\x{10ffff}]/
                  || index( $v, $sep ) >= 0 ? '"' . $v . '"' : $v;
            };
            $bytes = '';
            my $append = sub ($line) {
                my $chunk = encode_utf8( $line . "\r\n" );
                $class->refuse( 422, 'export_limit_exceeded',
                    'Export exceeds the byte limit.' )
                  if length($bytes) + length($chunk) > $max_bytes;
                $bytes .= $chunk;
            };
            $append->( join( $sep, map { $cell->($_) } @headers ) );
            for my $r (@rows) {
                $append->(
                    join( $sep, map { $cell->( $r->{ $_->{id} } ) } @columns )
                );
            }
            $type =
              $format eq 'csv'
              ? 'text/csv; charset=utf-8'
              : 'text/tab-separated-values; charset=utf-8';
        }
        $class->refuse( 422, 'export_limit_exceeded',
            'Export exceeds the byte limit.' )
          if length($bytes) > $max_bytes;
        my $name = $body->{domainId} =~ s/[^a-zA-Z0-9_-]/_/gr;
        return {
            status  => 200,
            body    => $bytes,
            headers => {
                'Content-Type'        => $type,
                'Content-Disposition' =>
                  qq{attachment; filename="$name-export.$format"}
            }
        };
    };
    my $err = $@;
    eval { $lease->release } if $lease && $lease->can('release');
    die $err                 if $err;
    return $out;
}

# Excel::Writer::XLSX spools its ZIP to a temporary file, then prints chunks
# to this external handle. Refuse before a chunk can grow the output buffer.
{

    package Selecto::API::Spa::Wire::Buffer;
    sub TIEHANDLE ( $class, $state ) { return bless $state, $class }

    sub PRINT ( $self, @chunks ) {
        for my $chunk (@chunks) {
            Selecto::API::Spa::Wire->refuse( 422, 'export_limit_exceeded',
                'Export exceeds the byte limit.' )
              if length( $self->{bytes} ) + length($chunk) > $self->{maximum};
            $self->{bytes} .= $chunk;
        }
        return 1;
    }
    sub CLOSE ($self) { return 1 }
}

1;

=head1 NAME

Selecto::API::Spa::Wire - internal HTTP-neutral SPA protocol operations

=head1 DESCRIPTION

Implements descriptor decoration, governed refresh and bounded materialized
exports for L<Selecto::API::Spa>. Hosts use that public API. Native bounded
query consumption protects database transfer; export budgets additionally count
nested scalar cells, accumulated materialization and final encoded bytes.

=cut
