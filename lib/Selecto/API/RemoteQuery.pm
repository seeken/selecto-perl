package Selecto::API::RemoteQuery;

use Mojo::Base -base, -signatures;
use JSON::PP                     ();
use Cpanel::JSON::XS             ();
use Scalar::Util                 qw(blessed refaddr);
use Math::BigInt                 ();
use Selecto::ExactMath           ();
use Selecto::API                 ();
use Selecto::API::EngineHandler  ();
use Selecto::API::ResponsePolicy ();
use Selecto::CanonicalJSON       ();
use Selecto::Error               ();
use Selecto::PathAliases         ();
use Selecto::Identifier          ();
use Selecto::Limits              ();
use Selecto::QueryLibrary        ();
use Selecto::XS                  ();

my $SCALAR_JSON    = Cpanel::JSON::XS->new->allow_nonref(1);
my $CANONICAL_JSON = Cpanel::JSON::XS->new->canonical(1)->allow_nonref(1);
my @MONTH_DAYS     = ( 0, 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 );

# HTTP-neutral adapter: the host authenticates the request and supplies a fresh
# trusted engine. HTML/HTMX and this adapter share Selecto::BoundedQuery; neither
# a fingerprint nor any client-supplied value grants tenant authority.
has base_path       => '/api/v1/selecto';
has publish_domain  => 0;
has limits          => sub { Selecto::Limits->new };
has max_limit       => 1000;
has default_limit   => 100;
has field_encodings => sub { {} };
has 'default_timezone';
has 'today';

sub new ( $class, @args ) {
    my $self = $class->SUPER::new(@args);
    _reject('internal_failure')
      unless ref( $self->field_encodings ) eq 'HASH'
      && !grep { !defined($_) || ref($_) || $_ ne 'decimal-string' }
      values %{ $self->field_encodings };
    $self->{handler} = Selecto::API::EngineHandler->new(
        limits           => $self->limits,
        max_limit        => $self->max_limit,
        default_limit    => $self->default_limit,
        bounded_results  => 1,
        default_timezone => $self->default_timezone,
        today            => $self->today,
    );
    $self->{query_handler} = Selecto::API::EngineHandler->new(
        limits           => $self->limits,
        max_limit        => $self->max_limit,
        default_limit    => $self->default_limit,
        bounded_results  => 1,
        default_timezone => $self->default_timezone,
        today            => $self->today,
        max_orders       => $self->{handler}->max_orders +
          $self->{handler}->max_fields,
    );
    _reject('internal_failure')
      unless $self->max_limit >= 1 && $self->default_limit >= 1;
    return $self;
}

sub request ( $self, $engine, $request ) {
    my $response;
    my $ok = eval {
        _reject('internal_failure')
          unless blessed($engine) && $engine->isa('Selecto::Engine');
        _reject('malformed_request') unless ref($request) eq 'HASH';
        my $make_api = sub {
            my $api = Selecto::API->new(
                domain         => $engine->domain,
                base_path      => $self->base_path,
                limits         => $self->limits->intersect( $engine->limits ),
                publish_domain => $self->publish_domain
            );

          # API owns a detached contract copy. Host-only write relationships are
          # not remote read capabilities, even when full publication is enabled.
            my $writes = $api->domain->{writes};
            if (   ref($writes) eq 'HASH'
                && ref( $writes->{relationships} ) eq 'HASH' )
            {
                my $relationships = $writes->{relationships};
                delete $relationships->{$_}
                  for grep { $relationships->{$_}{host_persisted} }
                  keys %$relationships;
            }
            return $api;
        };
        my ( $method, $path ) = @{$request}{qw(method path)};
        if (   defined($method)
            && defined($path)
            && $method eq 'GET'
            && ( $path eq $self->base_path || $path eq $self->base_path . '/' )
          )
        {
            my $api = $make_api->();
            $response = _response(
                200,
                {
                    %{ $api->manifest },
                    profiles => ['remote_query.v1'],
                    routes   => [
                        grep {
                            $_->{operation_id} =~
                              /\A(?:getDomain|getOpenApi|queryDomain)\z/
                        } @{ $api->manifest->{routes} }
                    ],
                    query_capabilities => {
                        optional_domain_pin  => JSON::PP::true,
                        explicit_root_select => JSON::PP::true,
                        filters              => [
                            qw(eq ne gt gte lt lte is_null is_not_null date_shortcut on)
                        ],
                        nested            => JSON::PP::false,
                        aggregates        => JSON::PP::false,
                        recursive_filters => JSON::PP::false
                    }
                }
            );
        }
        elsif (defined($method)
            && defined($path)
            && $method eq 'POST'
            && $path eq $self->base_path . '/query' )
        {
            Selecto::Error->throw(
                'canonical_api_requires_domain_contract',
                'canonical API hosting requires a canonical domain contract',
            ) unless defined $engine->domain->_contract_view;
            my $type = $request->{content_type} // '';
            _reject('unsupported_media_type')
              unless !ref($type)
              && $type =~ m{\Aapplication/json(?:\s*;[^\r\n]*)?\z}i;
            $response =
              _response( 200, $self->query( $engine, $request->{body} ) );
        }
        elsif (defined($method)
            && defined($path)
            && $method eq 'GET'
            && $path eq $self->base_path . '/openapi.json' )
        {
            my $api      = $make_api->();
            my $document = $api->openapi_document;
            $document->{paths}{ $self->base_path . '/query' }{post}{requestBody}
              = {
                required => JSON::PP::true,
                content  => {
                    'application/json' => { schema => $self->_request_schema }
                }
              };
            $response = Selecto::API::_response( 200, $document,
                $Selecto::API::OPENAPI_CONTENT_TYPE );
        }
        else {
            $response = $make_api->()->request($request);
        }
        1;
    };
    return $response if $ok;
    my $error = $@;
    my $code  = blessed($error)
      && $error->isa('Selecto::Error') ? $error->code : 'internal_failure';
    my %map = (
        field_not_public                 => 'hidden_field',
        unknown_field                    => 'invalid_field',
        invalid_field                    => 'invalid_field',
        invalid_api_query                => 'invalid_query',
        invalid_query                    => 'invalid_query',
        invalid_query_library            => 'invalid_query',
        unknown_query_library_definition => 'invalid_query',
        query_library_cycle              => 'invalid_query',
        unsupported_feature              => 'operation_unsupported',
        tenant_scope_required            => 'operation_forbidden',
        missing_tenant_scope             => 'operation_forbidden',
        tenant_mismatch                  => 'operation_forbidden',
        query_rule_not_evaluable         => 'invalid_query',
        query_timeout                    => 'query_timeout',
        result_limit_exceeded            => 'invalid_query',
        api_result_limit_exceeded        => 'invalid_query'
    );
    $code = $map{$code} // $code;
    my %status = (
        malformed_request            => 400,
        unsupported_protocol_version => 400,
        unsupported_media_type       => 415,
        stale_domain_fingerprint     => 409,
        hidden_field                 => 403,
        operation_forbidden          => 403,
        invalid_field                => 422,
        invalid_query                => 422,
        operation_unsupported        => 501,
        query_timeout                => 504
    );
    $code = 'internal_failure' unless exists( $status{$code} );
    my $body = {
        ok    => JSON::PP::false,
        error => {
            code    => $code,
            message => 'Query request could not be completed.',
            details => {}
        }
    };
    my $id =
      ref($request) eq 'HASH' && ref( $request->{body} ) eq 'HASH'
      ? $request->{body}{request_id}
      : undef;
    $body->{meta} = { request_id => $id } if _request_id($id);
    return _response( $status{$code} // 500, $body );
}

sub _request_schema ($self) {
    my $field     = { type => 'string', minLength => 1 };
    my $selection = {
        oneOf => [
            $field,
            {
                type                 => 'object',
                additionalProperties => JSON::PP::false,
                required             => ['field'],
                properties           => {
                    field => $field,
                    alias => {
                        type    => 'string',
                        pattern => '^[A-Za-z_][A-Za-z0-9_]*$'
                    }
                }
            }
        ]
    };
    my $query = {
        type                 => 'object',
        additionalProperties => JSON::PP::false,
        oneOf => [ map { { required => [$_] } } qw(select projection view) ],
        not   => { required => [qw(ordering order_by)] },
        properties => {
            select => {
                type     => 'array',
                minItems => 1,
                maxItems => $self->{handler}->max_fields,
                items    => $selection
            },
            projection => {
                oneOf => [
                    $field,
                    {
                        type        => 'array',
                        minItems    => 1,
                        maxItems    => $self->{handler}->max_fields,
                        uniqueItems => JSON::PP::true,
                        items       => $field
                    }
                ]
            },
            view       => $field,
            ordering   => $field,
            parameters => { type => 'object' },
            segments   => {
                type     => 'array',
                maxItems => $self->{handler}->max_segments,
                items    => {
                    oneOf => [
                        $field,
                        {
                            type                 => 'object',
                            additionalProperties => JSON::PP::false,
                            required             => ['name'],
                            properties           => {
                                name       => $field,
                                parameters => { type => 'object' }
                            }
                        }
                    ]
                }
            },
            group_by => {
                type        => 'array',
                maxItems    => $self->{handler}->max_fields,
                uniqueItems => JSON::PP::true,
                items       => $field
            },
            filters => {
                type     => 'array',
                maxItems => $self->{handler}->max_filters,
                items    => {
                    type                 => 'object',
                    additionalProperties => JSON::PP::false,
                    required             => [qw(field op)],
                    properties           => {
                        field => $field,
                        op    => {
                            enum => [
                                qw(eq ne gt gte lt lte is_null is_not_null date_shortcut on)
                            ]
                        },
                        value => {}
                    },
                    allOf => [
                        {
                            if => {
                                properties => {
                                    op => { enum => [qw(is_null is_not_null)] }
                                },
                                required => ['op']
                            },
                            then => { not      => { required => ['value'] } },
                            else => { required => ['value'] }
                        },
                        {
                            if => {
                                properties => { op => { const => 'on' } },
                                required   => ['op']
                            },
                            then => {
                                properties => {
                                    value => {
                                        type    => 'string',
                                        pattern =>
'^[0-9]{4}(-[0-9]{2}(-[0-9]{2}([T ][0-9]{2}(:[0-9]{2})?)?)?)?$'
                                    }
                                },
                                required => ['value']
                            }
                        }

                    ]
                }
            },
            order_by => {
                type     => 'array',
                maxItems => $self->{handler}->max_orders,
                items    => {
                    type                 => 'object',
                    additionalProperties => JSON::PP::false,
                    required             => ['field'],
                    properties           => {
                        field     => $field,
                        direction => {
                            type    => 'string',
                            pattern => '^(?:[aA][sS][cC]|[dD][eE][sS][cC])$'
                        }
                    }
                }
            },
            limit =>
              { type => 'integer', minimum => 1, maximum => $self->max_limit },
            offset => {
                type    => 'integer',
                minimum => 0,
                maximum => $self->{handler}->max_offset
            },
            timezone     => $field,
            as_of        => Selecto::API::EngineHandler->_as_of_schema,
            row_format   => { enum => [qw(arrays objects)] },
            row_revision => { type => 'boolean' }
        }
    };
    return {
        type                 => 'object',
        additionalProperties => JSON::PP::false,
        required             => [qw(format format_version query)],
        properties           => {
            format         => { const => 'selecto.remote-query' },
            format_version => { const => 1 },
            domain         => {
                type                 => 'object',
                additionalProperties => JSON::PP::false,
                description          =>
'Optional domain pin; a supplied fingerprint must match the current domain.',
                required   => ['fingerprint'],
                properties =>
                  { fingerprint => { type => 'string', minLength => 1 } }
            },
            request_id =>
              { type => 'string', minLength => 1, maxLength => 128 },
            query => $query
        }
    };
}

sub query ( $self, $engine, $body ) {
    _object( $body, [qw(format format_version domain query request_id)],
        'malformed_request' );
    _reject('malformed_request')
      unless ( $body->{format} // '' ) eq 'selecto.remote-query';
    _reject('unsupported_protocol_version')
      unless _integer( $body->{format_version} )
      && $body->{format_version} == 1;
    if ( exists $body->{domain} ) {
        _object( $body->{domain}, ['fingerprint'], 'malformed_request' );
        my $pin = $body->{domain}{fingerprint};
        _reject('malformed_request')
          unless defined($pin)
          && !ref($pin)
          && length($pin)
          && $SCALAR_JSON->encode($pin) =~ /\A"/;
    }
    _reject('malformed_request')
      if exists( $body->{request_id} ) && !_request_id( $body->{request_id} );
    _reject('stale_domain_fingerprint')
      if exists( $body->{domain} )
      && $body->{domain}{fingerprint} ne $engine->domain->fingerprint;
    my $contract = $engine->domain->_contract_view // {};

    # The scalar wire subset cannot faithfully describe mandatory extra output,
    # grouping or order. Refuse before SQL rather than discard domain policy or
    # discover a different result shape after execution.
    _reject('operation_unsupported')
      if grep { @{ $contract->{$_} // [] } }
      qw(required_selected required_group_by required_order_by);
    my $query = $body->{query};
    _object(
        $query,
        [
            qw(select projection view segments parameters filters ordering order_by
              group_by limit offset timezone as_of row_format row_revision)
        ],
        'invalid_query'
    );

    _reject('invalid_query')
      unless ( grep { exists $query->{$_} } qw(select projection view) ) == 1;
    _reject('invalid_query')
      if exists( $query->{ordering} ) && exists( $query->{order_by} );

    # Work on a request-local copy; never alter the caller's envelope.
    $query = {
        %{ Selecto::PathAliases->body(
                $engine->domain, $query, $self->limits
            )
        }
    };
    my $name = sub ($value) {
        _reject('invalid_query')
          unless defined($value)
          && !ref($value)
          && length($value)
          && $SCALAR_JSON->encode($value) =~ /\A"/;
        return $value;
    };
    my $projection = $query->{projection};
    my $ordering =
      exists( $query->{ordering} ) ? $name->( $query->{ordering} ) : undef;
    if ( exists $query->{view} ) {
        my $view = Selecto::QueryLibrary->definition( $engine->domain, 'views',
            $name->( $query->{view} ) );
        $projection = $view->{projection};
        $ordering   = $view->{ordering}
          unless defined($ordering) || exists( $query->{order_by} );
    }
    my $selections = $query->{select};
    if ( exists( $query->{projection} ) || exists( $query->{view} ) ) {
        my @names = ref($projection) eq 'ARRAY' ? @$projection : ($projection);
        _reject('invalid_query')
          unless @names && @names <= $self->{handler}->max_fields;
        my %seen;
        for (@names) { $name->($_); _reject('invalid_query') if $seen{$_}++; }
        $selections =
          Selecto::QueryLibrary->projection_fields( $engine->domain, \@names,
            $self->limits, scalar_only => 1 );
    }
    _reject('invalid_query')
      unless ref($selections) eq 'ARRAY'
      && @$selections
      && @$selections <= $self->{handler}->max_fields;
    my $parameters = exists( $query->{parameters} ) ? $query->{parameters} : {};
    _reject('invalid_query') unless ref($parameters) eq 'HASH';
    $parameters = {%$parameters};
    my $segments = exists( $query->{segments} ) ? $query->{segments} : [];
    _reject('invalid_query')
      unless ref($segments) eq 'ARRAY'
      && @$segments <= $self->{handler}->max_segments;
    my @segments;

    for my $segment (@$segments) {
        if ( ref($segment) eq 'HASH' ) {
            _object( $segment, [qw(name parameters)], 'invalid_query' );
            push @segments, $name->( $segment->{name} );
            if ( exists $segment->{parameters} ) {
                _reject('invalid_query')
                  unless ref( $segment->{parameters} ) eq 'HASH';
                my $specs = Selecto::QueryLibrary->parameter_specs(
                    $engine->domain,
                    segments => [ $segment->{name} ],
                    limits   => $self->limits
                );
                for my $key ( keys %{ $segment->{parameters} } ) {
                    _reject('invalid_query') unless exists $specs->{$key};
                    _reject('invalid_query')
                      if exists( $parameters->{$key} )
                      && $CANONICAL_JSON->encode( $parameters->{$key} ) ne
                      $CANONICAL_JSON->encode( $segment->{parameters}{$key} );
                    $parameters->{$key} = $segment->{parameters}{$key};
                }
            }
        }
        else { push @segments, $name->($segment); }
    }
    $query->{segments}   = \@segments;
    $query->{parameters} = $parameters;
    if ( defined $ordering ) {
        $query->{order_by} = [
            map { { field => $_->[0], direction => $_->[1] } }
              @{ Selecto::QueryLibrary->ordering_entries( $engine->domain,
                    $ordering )
              }
        ];
    }
    delete $query->{ordering};
    my $groups = exists( $query->{group_by} ) ? $query->{group_by} : [];
    _reject('invalid_query')
      unless ref($groups) eq 'ARRAY'
      && @$groups <= $self->{handler}->max_fields;
    my %groups;
    for (@$groups) { $name->($_); _reject('invalid_query') if $groups{$_}++; }

    # Empty grouping is equivalent to omission in v1.
    delete $query->{group_by} unless @$groups;
    my $limits = $self->limits->intersect( $engine->limits );
    Selecto::API::ResponsePolicy->check_json( $body, $limits );
    my $limit =
      exists( $query->{limit} ) ? $query->{limit} : $self->default_limit;
    my $offset = exists( $query->{offset} ) ? $query->{offset} : 0;
    _reject('invalid_query')
      unless _integer($limit)
      && $limit >= 1
      && $limit <= $self->max_limit
      && _integer($offset)
      && $offset <= $self->{handler}->max_offset;
    my $row_format =
      exists( $query->{row_format} ) ? $query->{row_format} : 'arrays';
    _reject('invalid_query')
      unless defined($row_format)
      && !ref($row_format)
      && $row_format =~ /\A(?:arrays|objects)\z/;
    my $want_row_revision = 0;

    if ( exists $query->{row_revision} ) {
        _reject('invalid_query')
          unless JSON::PP::is_bool( $query->{row_revision} );
        $want_row_revision = $query->{row_revision} ? 1 : 0;
        delete $query->{row_revision};
    }
    if ($want_row_revision) {
        _reject('invalid_query') if @$groups;
        _reject('operation_unsupported')
          unless ( $engine->domain->_writes_view // {} )->{row_revision};
    }
    my ( @columns, %ids );

    for my $selection (@$selections) {
        _reject('operation_unsupported') if ref($selection) eq 'ARRAY';
        my ( $field, $alias );
        if ( ref($selection) eq 'HASH' ) {
            _object( $selection, [qw(field alias format)], 'invalid_query' );
            _reject('operation_unsupported') if exists $selection->{format};
            _reject('invalid_query')
              if exists( $selection->{alias} )
              && !defined( $selection->{alias} );
            ( $field, $alias ) = @{$selection}{qw(field alias)};
        }
        else { $field = $selection; }
        _reject('invalid_query')
          unless defined($field) && !ref($field) && length($field);
        _reject('invalid_query') if @$groups && !$groups{$field};
        my $definition = $engine->domain->resolve($field);
        _reject('hidden_field') unless $engine->domain->field_is_public($field);
        my $id =
          defined($alias) ? $alias : Selecto::Identifier::result_name($field);
        _reject('invalid_query')
          unless !ref($id) && Selecto::Identifier::valid($id) && !$ids{$id}++;
        my $type = $definition->{type};
        $type = 'string'  if $type eq 'text';
        $type = 'decimal' if $type eq 'numeric';
        _reject('operation_unsupported')
          unless $type =~ /\A(?:integer|decimal|string|boolean|date)\z/;
        my $encoding =
            $type eq 'decimal'                       ? 'decimal-string'
          : $type eq 'integer' || $type eq 'boolean' ? 'json'
          :                                            'string';
        $encoding = 'decimal-string'
          if $type eq 'integer' && exists $self->field_encodings->{$field};
        my $metadata = $engine->domain->_field_metadata_view($field);
        push @columns,
          {
            id       => $id,
            field    => $field,
            label    => $id,
            type     => $type,
            encoding => $encoding,
            nullable => exists( $metadata->{nullable} )
              && !$metadata->{nullable} ? JSON::PP::false : JSON::PP::true
          };
    }
    my @filters;
    _reject('invalid_query')
      if exists( $query->{filters} ) && ref( $query->{filters} ) ne 'ARRAY';
    for my $filter ( @{ $query->{filters} // [] } ) {
        _object( $filter, [qw(field op value end)], 'invalid_query' );
        my $op = $filter->{op};
        _reject('invalid_query') unless defined($op) && !ref($op);
        _reject('operation_unsupported')
          unless $op =~
          /\A(?:eq|ne|gt|gte|lt|lte|is_null|is_not_null|date_shortcut|on)\z/;
        _reject('invalid_query')
          if exists( $filter->{end} )
          || (
            $op =~ /null\z/
            ? exists( $filter->{value} )
            : !exists( $filter->{value} )
          );
        push @filters,
          { %$filter, op => $op eq 'is_not_null' ? 'not_null' : $op };
    }

    # The shared handler establishes has_more with one bounded lookahead row.
    my $handler =
      refaddr($limits) == refaddr( $self->limits )
      ? $self->{query_handler}
      : Selecto::API::EngineHandler->new(
        limits           => $limits,
        bounded_results  => 1,
        default_timezone => $self->default_timezone,
        today            => $self->today,
        max_limit        => $self->max_limit,
        default_limit    => $self->default_limit,
        max_orders       => $self->{handler}->max_orders +
          $self->{handler}->max_fields
      );
    _reject('invalid_query')
      if exists( $query->{order_by} ) && ref( $query->{order_by} ) ne 'ARRAY';
    my @orders = @{ $query->{order_by} // [] };
    _reject('invalid_query') if @orders > $self->{handler}->max_orders;
    my $key = $engine->domain->primary_key;
    _reject('operation_unsupported')
      unless defined($key) && $engine->domain->field_is_public($key);

    # Stable pages use the root key for detail and the complete group tuple
    # for grouped rows. Never add an ungrouped root key to grouped SQL.
    for my $order (@orders) {
        _object( $order, [qw(field direction)], 'invalid_query' );
        _reject('invalid_query')
          if exists( $order->{direction} ) && !defined( $order->{direction} );
        _reject('invalid_query')
          if @$groups && !$groups{ $order->{field} // '' };
    }
    for my $field ( @$groups ? @$groups : ($key) ) {
        push @orders, { field => $field, direction => 'asc' } unless grep {
                 defined( $_->{field} )
              && !ref( $_->{field} )
              && $_->{field} eq $field
        } @orders;
    }
    my $result = $handler->query(
        $engine,
        {
            %$query,
            filters    => \@filters,
            order_by   => \@orders,
            row_format => 'arrays',
            limit      => $limit,
            offset     => $offset
        },
        _skip_response_check => 1
    );
    _reject('internal_failure')
      unless @{ $result->{columns} } == @columns
      && !grep { $result->{columns}[$_] ne $columns[$_]{id} } 0 .. $#columns;
    my @rows = @{ $result->{rows} };
    my $more = $result->{has_more};
    unless (
        Selecto::XS::available()
        && Selecto::XS::normalize_remote_rows(
            \@rows, \@columns, JSON::PP::true, JSON::PP::false
        )
      )
    {
        for my $i ( 0 .. $#columns ) {
            my $column = $columns[$i];
            if (
                $column->{type} eq 'integer' && grep {
                    defined( $_->[$i] ) && _exceeds_js_safe_integer( $_->[$i] )
                } @rows
              )
            {
                $column->{encoding} = 'decimal-string';
            }
            for my $row (@rows) { $row->[$i] = _scalar( $row->[$i], $column ); }
        }
    }
    if ($want_row_revision) {
        _reject('invalid_query') if $ids{row_revision}++;
        _reject('internal_failure')
          if @rows
          && ( ref( $result->{row_revisions} ) ne 'ARRAY'
            || @{ $result->{row_revisions} } != @rows );
        push @columns,
          {
            id       => 'row_revision',
            field    => 'row_revision',
            label    => 'row_revision',
            type     => 'string',
            encoding => 'string',
            nullable => JSON::PP::false
          };
        for my $idx ( 0 .. $#rows ) {
            my $rev = $result->{row_revisions}[$idx];
            _reject('internal_failure') unless defined($rev) && !ref($rev);
            push @{ $rows[$idx] }, "$rev";
        }
    }
    if ( $row_format eq 'objects' ) {
        @rows = map {
            my %row;
            @row{ map { $_->{id} } @columns } = @$_;
            \%row
        } @rows;
    }
    my $answer = {
        ok   => JSON::PP::true,
        data => {
            format         => 'selecto.remote-query-result',
            format_version => 1,
            domain         => { fingerprint => $engine->domain->fingerprint },
            columns        => \@columns,
            rows           => \@rows,
            row_count      => scalar(@rows),
            row_format     => $row_format,
            page           => {
                limit    => 0 + $limit,
                offset   => 0 + $offset,
                has_more => $more ? JSON::PP::true : JSON::PP::false
            },
        }
    };
    $answer->{meta} = { request_id => $body->{request_id} }
      if exists $body->{request_id};
    $answer->{meta}{timezone} = $result->{meta}{timezone};
    $answer->{meta}{as_of}    = $result->{meta}{as_of}
      if exists $result->{meta}{as_of};
    $answer->{meta}{as_of_date} = $result->{meta}{as_of_date}
      if exists $result->{meta}{as_of_date};
    Selecto::API::ResponsePolicy->check_json( $answer, $limits );
    return $answer;
}

sub explorer_metadata ( $self, $engine, %options ) {
    my ( $id, $publication, $fields ) = @options{qw(id publication fields)};
    _reject('internal_failure')
      unless defined($id)
      && !ref($id)
      && length($id)
      && defined($publication)
      && !ref($publication)
      && length($publication)
      && ref($fields) eq 'ARRAY'
      && @$fields;
    my @fields;
    for my $field (@$fields) {
        _reject('hidden_field') unless $engine->domain->field_is_public($field);
        my $definition = $engine->domain->resolve($field);
        my $metadata   = $engine->domain->_field_metadata_view($field);
        my $type       = $definition->{type};
        $type = 'string'  if $type eq 'text';
        $type = 'decimal' if $type eq 'numeric';
        _reject('operation_unsupported')
          unless $type =~ /\A(?:integer|decimal|string|boolean|date)\z/;
        push @fields,
          {
            id       => 'source.' . $field,
            path     => $field,
            label    => $metadata->{label} // $field,
            type     => $type,
            encoding => $type eq 'decimal'
              || exists( $self->field_encodings->{$field} ) ? 'decimal-string'
            : $type eq 'integer' || $type eq 'boolean' ? 'json'
            : 'string',
            nullable => exists( $metadata->{nullable} )
              && !$metadata->{nullable} ? JSON::PP::false : JSON::PP::true
          };
    }
    return {
        format         => 'selecto.explorer-metadata',
        format_version => 1,
        domain         => {
            id          => $id,
            fingerprint => $engine->domain->fingerprint,
            publication => $publication
        },
        label          => $options{label} // $id,
        fields         => \@fields,
        default_select => [ map { $_->{id} } @fields ],
        query          => {
            profile   => 'remote_query.v1',
            operators =>
              [qw(eq ne gt gte lt lte is_null is_not_null date_shortcut on)],
            limits => {
                max_limit   => 0 + $self->max_limit,
                max_offset  => 0 + $self->{handler}->max_offset,
                max_filters => 0 + $self->{handler}->max_filters
            },
            supports => {
                detail            => JSON::PP::true,
                nested            => JSON::PP::false,
                recursive_filters => JSON::PP::false,
                aggregates        => JSON::PP::false
            }
        },
        services => {}
    };
}

sub _scalar ( $value, $column ) {
    unless ( defined $value ) {
        _reject('internal_failure') unless $column->{nullable};
        return undef;
    }
    _reject('internal_failure') if ref($value) && !JSON::PP::is_bool($value);
    my $type = $column->{type};
    if ( $type eq 'integer' ) {
        _reject('internal_failure')
          unless !ref($value) && "$value" =~ /\A-?(?:0|[1-9][0-9]*)\z/;
        return "$value" if $column->{encoding} eq 'decimal-string';
        return 0 + $value;
    }
    if ( $type eq 'decimal' ) {
        _reject('internal_failure')
          unless !ref($value)
          && "$value" =~ /\A-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?\z/;
        return "$value";
    }
    if ( $type eq 'boolean' ) {
        return $value ? JSON::PP::true : JSON::PP::false
          if JSON::PP::is_bool($value);
        _reject('internal_failure') unless "$value" =~ /\A[01]\z/;
        return $value ? JSON::PP::true : JSON::PP::false;
    }
    if ( $type eq 'date' ) {
        _reject('internal_failure')
          unless "$value" =~ /\A([0-9]{4})-([0-9]{2})-([0-9]{2})\z/
          && _valid_gregorian_date( 0 + $1, 0 + $2, 0 + $3 );
    }
    return "$value";
}

sub _exceeds_js_safe_integer ($value) {
    my $text   = "$value";
    my $digits = index( $text, '-' ) == 0 ? substr( $text, 1 ) : $text;
    if ( $digits =~ /\A(?:0|[1-9][0-9]*)\z/ ) {
        my $len = length($digits);
        return 0 if $len < 16;
        return 1 if $len > 16;
        return $digits gt '9007199254740991' ? 1 : 0;
    }
    return Selecto::ExactMath::run(
        sub { Math::BigInt->new($text)->babs->bcmp('9007199254740991') } ) > 0
      ? 1
      : 0;
}

sub _valid_gregorian_date ( $y, $m, $d ) {
    return 0 if $m < 1 || $m > 12 || $d < 1;
    my $max = $MONTH_DAYS[$m];
    $max = 29
      if $m == 2 && ( $y % 4 == 0 && ( $y % 100 != 0 || $y % 400 == 0 ) );
    return $d <= $max ? 1 : 0;
}

sub _integer ($value) {
    return 0 if !defined($value) || ref($value);
    return $SCALAR_JSON->encode($value) =~ /\A(?:0|[1-9][0-9]*)\z/;
}

sub _request_id ($value) {
    return
         defined($value)
      && !ref($value)
      && length($value) >= 1
      && length($value) <= 128;
}

sub _object ( $value, $allowed, $code ) {
    _reject($code) unless ref($value) eq 'HASH';
    my %allowed = map { $_ => 1 } @$allowed;
    _reject($code) if grep { !$allowed{$_} } keys %$value;
}

sub _reject ($code) {
    Selecto::Error->throw( $code, 'Query request could not be completed.' );
}

sub _response ( $status, $body ) {
    return {
        status       => $status,
        content_type => 'application/json; charset=utf-8',
        body         => Selecto::CanonicalJSON->encode_utf8($body)
    };
}

1;

=head1 NAME

Selecto::API::RemoteQuery - bounded scalar query transport with optional domain pins

=head1 AS-OF READS

Set C<query.as_of> to an ISO date, timestamp or one of the five symbolic
tokens (L<Selecto::Query/as_of>). Tokens resolve once against a configured trusted
clock, otherwise the sampled connection date when the connection supplies the zone.
The shared engine handler applies the clock to all relative expressions in
this read. C<on> admits absolute temporal period strings (year, month, day, hour or
minute; C<T> or space separator), using half-open bounds in the effective read timezone for UTC/epoch fields.
SQLite and UTC-only hosts default to UTC; DuckDB and PostgreSQL use their
session zones when no request or host default is supplied.
Date fields admit year/month/day only; wall-clock datetime fields are not
converted. With an explicit zone, missing hours match nothing; repeated hours
and minutes include both occurrences. Invalid values or
non-temporal fields are C<invalid_query>. C<query.as_of> does not move these
periods. See L<Selecto::Expression/on>.
C<date_shortcut> filters are admitted for temporal fields, with a
shortcut identifier such as C<today> or C<last_7_days> as C<value>.
Successful responses echo the original input at C<meta.as_of>, alongside
C<meta.as_of_date> for a symbolic token (its resolved C<YYYY-MM-DD>) and
C<meta.request_id> when present. Invalid clocks return HTTP 422
C<invalid_query>. The setting has no effect on writes.

C<query.as_of> is part of the shared protocol's C<remote_query.v1> request
schema, which checks its shape; this handler also
rejects impossible dates, times and offsets.
Backend capabilities are unchanged; bounded remote reads require a backend
that implements bounded result execution.

=head1 DESCRIPTION

Hosts authenticate requests before calling C<request($engine, $request)> with
a fresh trusted engine. The request has C<method>, C<path>, C<content_type> and
decoded C<body>. Root scalar selections, flat comparisons/null predicates,
governed query-library modes, scalar grouping, ordering and positive offset
pages use the same bounded native execution as
HTMX explorers. Unsupported richer wire intent is refused before execution.
Full domain publication is disabled by default. The existing bare API remains
available for its existing clients. No profile certification is implied.

=head2 Grouped pages

Stable offset pages order by the complete group tuple. Every grouped field must
therefore be both groupable and sortable; a nonsortable tuple returns HTTP 422
C<invalid_field>. This is the bounded scalar profile's pagination requirement.

=head2 Named reads

Choose exactly one of C<select>, C<projection> or C<view>. Named definitions
resolve only through the supplied engine's domain query library. Projections
accept a name or a non-empty distinct list of names. Views retain their segments
and default ordering; an explicit order overrides the view's default.
C<segments> accepts names or C<< {name, parameters} >> objects. Parameter maps
share the native query-library namespace; conflicting supplied values are
rejected. Field roles, hidden fields and trusted scope are enforced by the
native handler. Grouped selections and orders must name grouped fields.

=head2 Optional domain pin

Pinning protects against a field retaining its id while changing meaning. Use
C<domain =E<gt> {fingerprint =E<gt> ...}> for integrations that must never run
against a changed contract. Pinning is off unless the caller sends C<domain>;
omission runs against the current domain. When supplied, C<domain> must contain
exactly one C<fingerprint>, a non-empty string. Invalid pins are
C<malformed_request>; a different fingerprint is C<409 stale_domain_fingerprint>.
Responses still return the current fingerprint. Field publication and role
checks always apply.

The canonical manifest advertises C<query_capabilities.optional_domain_pin>.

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

=cut
