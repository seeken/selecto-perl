package Selecto::API::Explorer;

use 5.034;
use utf8;
use Mojo::Base -base, -signatures;
use B                             ();
use DateTime                      ();
use DateTime::TimeZone            ();
use Digest::SHA                   qw(sha256_hex);
use JSON::PP                      ();
use List::Util                    qw(max);
use Math::BigFloat                ();
use Selecto::API::ColumnLimits    ();
use Selecto::ExactMath            ();
use Scalar::Util                  qw(blessed);
use Selecto::API                  ();
use Selecto::Telemetry            ();
use Selecto::API::EngineHandler   ();
use Selecto::API::RemoteQuery     ();
use Selecto::API::NestedDetail    ();
use Selecto::API::ResultFormatter ();
use Selecto::API::ResponsePolicy  ();
use Selecto::API::SharedPaths     ();
use Selecto::DateShortcut         ();
use Selecto::Error                ();
use Selecto::PathAliases          ();
use Selecto::ReadScope            ();
use Selecto::Identifier           ();
use Selecto::Limits               ();
use Selecto::QueryLibrary         ();
use Selecto::AsOf                 ();
use Selecto::Retarget             ();
use Selecto::TenantLimits         ();

# remote_query.explorer.v1 and selecto.explorer-features v1: an HTTP-neutral
# host for explorer queries. Every query runs through
# Selecto::API::EngineHandler with its explorer extensions, so tenant
# boundaries, field visibility, field roles and execution are the canonical
# handler's; this module owns the wire profile: envelopes, the features
# document, the refusal order, translation, grouped ordering, rollup,
# drilldowns, bounded counts and export.

our $PROFILE = 'remote_query.explorer.v1';
my @GROUP_FORMATS =
  qw(day day_hour week month quarter year month_of_year day_of_month day_of_week hour);
my %GROUP_FORMAT = map { ( $_ => 1 ) } @GROUP_FORMATS;
my @COMPARISONS  = qw(eq ne gt gte lt lte between in not_in is_null not_null);
my @TEXT_OPS =
  qw(starts_with starts_with_ci text_contains text_contains_ci ends_with ends_with_ci);
my %TEXT_OP  = map { ( $_ => 1 ) } @TEXT_OPS;
my %TEMPORAL = map { ( $_ => 1 ) } qw(date naive_datetime utc_datetime);
my %NUMERIC  = map { ( $_ => 1 ) } qw(integer bigint decimal float);

# How many associations a field may be away, and how many fields a list has
# before those of more than one association are left out.
my ( $DEPTH, $LISTED ) = ( 4, 1000 );
my @LIMIT_NAMES =
  qw(max_limit max_offset max_select max_filters max_filter_depth max_filter_values
  max_orders max_group_by max_aggregates max_groups max_result_cells max_buckets max_export_rows
  max_count_rows);
my %DEFAULT_LIMITS = (
    max_limit         => 100,
    max_offset        => 10_000,
    max_select        => 20,
    max_filters       => 20,
    max_filter_depth  => 3,
    max_filter_values => 100,
    max_orders        => 5,
    max_group_by      => 3,
    max_aggregates    => 10,
    max_groups        => 1000,
    max_result_cells  => 10_000,
    max_buckets       => 20,
    max_export_rows   => 10_000,
    max_count_rows    => 100_000
);
my @SUPPORT_FLAGS =
  qw(detail aggregate graph rollup cube grouping_sets grid nested recursive_filters group_formats
  buckets boolean_aggregates count_exact text_ops date_shortcuts as_of retarget pivot subtotal_position);
my @EXPORT_FORMATS = qw(csv tsv json xlsx);
my %AGGREGATES     = map { ( $_ => 1 ) }
  qw(count count_distinct sum avg min max true_count false_count
  true_percentage bucket_count);
my %ERROR_STATUS = (
    malformed_request              => 400,
    unsupported_protocol_version   => 400,
    unsupported_media_type         => 415,
    stale_domain_fingerprint       => 409,
    stale_explorer_features        => 409,
    operation_forbidden            => 403,
    missing_tenant_scope           => 403,
    operation_unsupported          => 501,
    hidden_field                   => 403,
    invalid_field                  => 422,
    invalid_parameter              => 422,
    invalid_query                  => 422,
    result_limit_exceeded          => 422,
    count_unavailable              => 422,
    export_limit_exceeded          => 422,
    response_format_not_acceptable => 406,
    export_busy                    => 429,
    query_timeout                  => 504
);
my %ERROR_CODE = (
    field_not_public                  => 'hidden_field',
    unknown_field                     => 'invalid_field',
    unknown_association               => 'invalid_field',
    invalid_api_query                 => 'invalid_query',
    invalid_query_library             => 'invalid_query',
    unknown_query_library_definition  => 'invalid_query',
    query_library_cycle               => 'invalid_query',
    invalid_value_expression          => 'invalid_query',
    query_rule_not_evaluable          => 'invalid_query',
    unsupported_feature               => 'operation_unsupported',
    tenant_scope_required             => 'missing_tenant_scope',
    tenant_mismatch                   => 'operation_forbidden',
    related_collection_limit_exceeded => 'result_limit_exceeded',
    api_result_limit_exceeded         => 'result_limit_exceeded'
);
my $ALIAS = qr/\A[A-Za-z_][A-Za-z0-9_]{0,62}\z/;
my $JSON  = JSON::PP->new->utf8->canonical;

has base_path => '/api/v1/selecto';
has [qw(id label publication clock telemetry)];
has default_limit    => 30;
has count_exact      => 0;
has limits           => sub { +{} };
has collection_limit => 20;
has supports         => sub { +{} };
has services         => sub { +{} };
has links            => sub { +{} };
has publish_domain   => 0;
has 'default_timezone';

# Explicit direct collection publication; ordinary explorer mounts are unchanged.
has nested_detail => undef;

# Optional host callback around an accepted export (after every refusal the
# profile orders before execution, including the export format's 406/501):
# $guard->($format, $run). $run->() executes the export and encodes it, and
# returns the response it produced, the file or the export's own refusal
# (422 export_limit_exceeded, 504, ...), so the guard sees the real outcome.
# The guard returns that response; returning anything else without running
# refuses with 429 export_busy. Without a guard, exports run as before.
has export_guard => undef;

# Trusted caller publication policy. Missing paths are withheld; roles only narrow.
has field_policy => undef;

# Trusted engine limits (Selecto::Limits) for the handler and the
# remote_query.v1 routes.
has engine_limits => sub { Selecto::Limits->new };

sub new ( $class, @args ) {
    my $self = $class->SUPER::new(@args);
    _host_error('base_path must be an absolute path')
      unless _string( $self->base_path )
      && $self->base_path =~ m{\A/[^?#]*\z}
      && $self->base_path !~ m{//};
    ( my $base = $self->base_path ) =~ s{/+\z}{};
    _host_error('base_path must be an absolute path') unless length $base;
    $self->base_path($base);
    _host_error("$_ must be a non-empty string")
      for grep { !_string( $self->$_ ) || $self->$_ eq '' } qw(id publication);
    $self->label( $self->id ) unless _string( $self->label );
    _host_error('clock must be an RFC 3339 instant')
      unless defined _instant_epoch( $self->clock );
    _host_error('default_timezone must be an IANA timezone name')
      if defined( $self->default_timezone )
      && ( !_string( $self->default_timezone )
        || !DateTime::TimeZone->is_valid_name( $self->default_timezone ) );
    _host_error('limits must be an object')
      unless ref( $self->limits ) eq 'HASH';
    my %limits = ( %DEFAULT_LIMITS, %{ $self->limits } );

    for my $name ( keys %limits ) {
        _host_error("unknown limit $name") unless exists $DEFAULT_LIMITS{$name};
        _host_error("limit $name must be a non-negative integer")
          unless defined( $limits{$name} )
          && !ref( $limits{$name} )
          && "$limits{$name}" =~ /\A[0-9]{1,9}\z/;
        $limits{$name} = 0 + $limits{$name};
    }
    _host_error("limit $_ must be positive")
      for grep { !$limits{$_} }
      qw(max_limit max_select max_filters max_filter_values max_groups max_buckets max_group_by max_aggregates);
    $self->limits( \%limits );
    for my $name (qw(default_limit collection_limit)) {
        _host_error("$name must be a positive integer")
          unless defined( $self->$name )
          && !ref( $self->$name )
          && $self->$name =~ /\A[1-9][0-9]{0,8}\z/;
    }
    _host_error('default_limit cannot exceed max_limit')
      if $self->default_limit > $limits{max_limit};
    _host_error('count_exact must be a boolean')
      unless !ref( $self->count_exact )
      || JSON::PP::is_bool( $self->count_exact );
    _host_error('supports must be an object')
      unless ref( $self->supports ) eq 'HASH';
    for my $name ( keys %{ $self->supports } ) {
        my $value = $self->supports->{$name};
        if ( $name eq 'export' ) {
            _host_error('supports.export must list export formats')
              unless ref($value) eq 'ARRAY' && !grep {
                my $format = $_;
                !_string($format) || !grep { $_ eq $format } @EXPORT_FORMATS
              } @$value;
        }
        elsif ( $name eq 'timezones' ) {
            _host_error('supports.timezones must be utc or iana')
              unless _string($value) && $value =~ /\A(?:utc|iana)\z/;
        }
        elsif ( $name eq 'as_of_tokens' ) {
            my %seen;
            _host_error('supports.as_of_tokens must list supported tokens')
              unless ref($value) eq 'ARRAY'
              && !grep { !Selecto::AsOf->is_token($_) || $seen{$_}++ } @$value;
        }
        else {
            _host_error("unknown supports flag $name")
              unless grep { $_ eq $name } @SUPPORT_FLAGS;
        }
    }
    _host_error('services must be an object')
      unless ref( $self->services ) eq 'HASH';
    _host_error('links must be an object') unless ref( $self->links ) eq 'HASH';
    _host_error('export_guard must be a code reference')
      if defined( $self->export_guard ) && ref( $self->export_guard ) ne 'CODE';
    _host_error('engine_limits must be a Selecto::Limits')
      unless blessed( $self->engine_limits )
      && $self->engine_limits->isa('Selecto::Limits');
    _host_error('nested_detail must be an object')
      if defined( $self->nested_detail )
      && ref( $self->nested_detail ) ne 'HASH';
    my $remote_class =
      $self->nested_detail
      ? 'Selecto::API::NestedDetail'
      : 'Selecto::API::RemoteQuery';
    $self->{remote} = $remote_class->new(
        (
            $self->nested_detail
            ? (
                %{ $self->nested_detail },
                id          => $self->id,
                publication => $self->publication
              )
            : ()
        ),
        base_path        => $base,
        default_timezone => $self->default_timezone,
        today            => DateTime->from_epoch(
            epoch     => _instant_epoch( $self->clock ),
            time_zone => 'UTC'
          )->iso8601
          . 'Z',
        publish_domain => $self->publish_domain,
        limits         => $self->engine_limits,
        max_limit      => $limits{max_limit},
        default_limit  => $self->default_limit
    );
    return $self;
}

# {method, path, content_type, accept, body (decoded JSON)} =>
# {status, content_type, headers, body (bytes)}.
sub request ( $self, $engine, $request ) {
    my $t = $self->telemetry
      // ( blessed($engine) ? $engine->{telemetry} : undef )
      // Selecto::Telemetry->current_telemetry;
    return $self->_request_unobserved( $engine, $request )
      unless $t && ref($request) eq 'HASH';
    require Selecto::Telemetry::HTTP;
    my $path     = $request->{path} // '';
    my $base     = $self->base_path;
    my $template = (
        grep { $path eq $_ } (
            $base,
            "$base/",
            map { "$base/$_" }
              qw(explorer-features openapi.json explorer-query)
        )
    )[0];
    return Selecto::Telemetry::HTTP->request(
        $t,
        {
            surface     => 'explorer',
            method      => $request->{method},
            scheme      => $request->{scheme},
            route       => $template,
            headers     => $request->{headers},
            server_span => $request->{telemetry_server_span},
            (
                $path eq "$base/explorer-query"
                ? ( operation_kind => 'execute' )
                : ()
            )
        },
        sub { $self->_request_unobserved( $engine, $request ) }
    );
}

sub _request_unobserved ( $self, $engine, $request ) {
    my $base = $self->base_path;
    my ( $method, $path ) =
      ref($request) eq 'HASH' ? @{$request}{qw(method path)} : ();
    $method //= '';
    $path   //= '';
    my $response = eval {
        _reject('internal_failure')
          unless blessed($engine) && $engine->isa('Selecto::Engine');
        if ( $method eq 'GET' && ( $path eq $base || $path eq "$base/" ) ) {
            $self->manifest_response($engine);
        }
        elsif ( $method eq 'GET' && $path eq "$base/explorer-features" ) {
            _json_response( 200, $self->features($engine) );
        }
        elsif ( $method eq 'GET' && $path eq "$base/openapi.json" ) {
            $self->_openapi_response( $engine, $request );
        }
        elsif ( $method eq 'POST' && $path eq "$base/explorer-query" ) {
            $self->_query_response( $engine, $request );
        }
        elsif ( $method eq 'POST' && $path eq "$base/lookup" ) {
            $self->_lookup_response( $engine, $request );
        }
        else {
            _normalize_response(
                $self->{remote}->request( $engine, $request ) );
        }
    };
    return $response if $response;
    return $self->_error_response( $@, $request );
}

# Extend the canonical OpenAPI document in this host only. Scalar /query and
# its schemas remain those of RemoteQuery; Explorer has a separate envelope.
sub _openapi_response ( $self, $engine, $request ) {
    my $response =
      _normalize_response( $self->{remote}->request( $engine, $request ) );
    return $response unless $response->{status} == 200;
    my $document = $JSON->decode( $response->{body} );
    my $supports = $self->_supports($engine);
    my $string   = { type => 'string' };
    my $scalar   = { type => [ 'string', 'number', 'boolean', 'null' ] };
    my $list     = sub ($items) { +{ type => 'array', items => $items } };
    my $object   = sub ( $properties, $required = [] ) {
        +{
            type                 => 'object',
            additionalProperties => JSON::PP::false,
            properties           => $properties,
            ( @$required ? ( required => $required ) : () )
        };
    };
    my $pivot = $object->(
        {
            column => $string,
            values => $list->($scalar),
            top    => $object->(
                {
                    limit => {
                        type    => 'integer',
                        minimum => 1,
                        maximum => $self->limits->{max_buckets}
                    },
                    measure => $string,
                    order   => {
                        enum        => [ 'rank', 'natural', undef ],
                        default     => 'rank',
                        description => 'Omission or null defaults to rank.'
                    }
                },
                [qw(limit measure)]
            ),
            other       => { type => 'boolean', default => JSON::PP::false },
            totals      => { type => 'boolean', default => JSON::PP::true },
            value_order => $list->($scalar)
        },
        ['column']
    );
    $pivot->{description} =
'column names a selected group; at least two groups and one measure. values and top are mutually exclusive. Other requires values or top. Rows group by the remaining axes. See docs/explorer-query.md.';
    my %properties = (
        select => $list->(
            { oneOf => [ $string, { type => 'object' }, { type => 'array' } ] }
        ),
        filters  => $list->( { type  => 'object' } ),
        group_by => $list->( { oneOf => [ $string, { type => 'object' } ] } ),
        order_by => $list->(
            $object->(
                { field => $string, direction => { enum => [qw(asc desc)] } },
                ['field']
            )
        ),
        segments   => $list->($string),
        parameters => { type => 'object' },
        timezone   => $string,
        row_format => { enum => [qw(arrays objects)] },
        count      => { enum => [qw(none exact)] },
        limit      => {
            type    => 'integer',
            minimum => 0,
            maximum => $self->limits->{max_limit}
        },
        offset => {
            type    => 'integer',
            minimum => 0,
            maximum => $self->limits->{max_offset}
        },
        ( map { ( $_ => { type => 'boolean' } ) } qw(rollup cube complete) ),
        grouping_sets =>
          $list->( $list->( { type => 'integer', minimum => 0 } ) ),
        export   => { type => [ 'object', 'null' ] },
        as_of    => $self->_as_of_schema($supports),
        retarget => {
            type => 'string',
            enum => [
                map { $_->{path} }
                  @{ $self->_retargets( $engine->domain, $supports ) }
            ],
            description =>
'Published retarget path. Output field ids stay root-relative under this path; filters and segments remain root context. Aggregate reads only.'
        },
        pivot             => $pivot,
        subtotal_position => {
            enum        => [qw(before after)],
            default     => 'after',
            description =>
'Requires rollup, cube or grouping_sets. before places each subtotal ahead of its children. before uses native NULL and declared value ordering; omission and after preserve legacy order. Explicit placement also permits order_by, applied before natural group order.'
        },
    );
    $properties{retarget} = JSON::PP::false
      unless @{ $properties{retarget}{enum} };
    $pivot->{properties}{values}{minItems}      = 1;
    $pivot->{properties}{values}{maxItems}      = $self->limits->{max_buckets};
    $pivot->{properties}{values}{uniqueItems}   = JSON::PP::true;
    $pivot->{properties}{value_order}{minItems} = 1;
    $pivot->{properties}{value_order}{maxItems} = 500;
    $pivot->{not}   = { required => [qw(values top)] };
    $properties{$_} = JSON::PP::false
      for grep { !$supports->{$_} } qw(as_of retarget pivot subtotal_position);
    my $envelope = $object->(
        {
            format         => { const => 'selecto.explorer-query' },
            format_version => { const => 1 },
            domain         => {
                %{
                    $object->(
                        { fingerprint => { type => 'string', minLength => 1 } },
                        ['fingerprint']
                    )
                },
                description =>
'Optional domain pin; a supplied fingerprint must match the current domain.'
            },
            features => {
                %{ $object->( { revision => $string } ) },
                description =>
                  'Optional features revision pin; checked only when sent.'
            },
            request_id => $string,
            query      => $object->( \%properties, ['select'] )
        },
        [qw(format format_version query)]
    );
    my $base = $self->base_path;
    $document->{paths}{"$base/explorer-features"}{get} = {
        operationId => 'getExplorerFeatures',
        responses   => {
            200 => {
                description =>
                  'Published fields, retarget catalogues, supports and revision'
            }
        }
    };
    $document->{paths}{"$base/explorer-query"}{post} = {
        operationId => 'queryExplorer',
        requestBody => {
            required => JSON::PP::true,
            content  => { 'application/json' => { schema => $envelope } }
        },
        responses => {
            200 => {
                description =>
'Typed Explorer rows, stable subtotal pages and optional pivot columns',
                content => {
                    'application/json' => {
                        schema => {
                            type       => 'object',
                            properties => {
                                meta => {
                                    type       => 'object',
                                    properties => {
                                        request_id => $string,
                                        timezone   => $string,
                                        as_of      => $string,
                                        as_of_date => {
                                            type   => 'string',
                                            format => 'date'
                                        }
                                    }
                                },
                                data => {
                                    type       => 'object',
                                    properties => {
                                        columns => $list->(
                                            {
                                                type       => 'object',
                                                properties => {
                                                    id       => $string,
                                                    type     => $string,
                                                    role     => $string,
                                                    encoding => $string,
                                                    pivot    => {
                                                        type       => 'object',
                                                        properties => {
                                                            column  => $string,
                                                            value   => $scalar,
                                                            measure => $string,
                                                            other   => { type =>
                                                                  'boolean' },
                                                            total => { type =>
                                                                  'boolean' }
                                                        }
                                                    }
                                                }
                                            }
                                        ),
                                        rows => $list->(
                                            {
                                                oneOf => [
                                                    { type => 'array' },
                                                    { type => 'object' }
                                                ]
                                            }
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            },
            (
                map { ( $_ => { description => 'Explorer profile refusal' } ) }
                  qw(400 403 409 415 422 501 504)
            )
        }
    };
    $document->{'x-selecto-explorer-supports'} =
      $self->features($engine)->{supports};
    return { %$response, body => $JSON->encode($document) };
}

sub validate_explorer_settings ( $self, $domain ) {
    require Selecto::Domain::V3::Check;
    my $errors =
      Selecto::Domain::V3::Check->check_explorer( $domain->as_document );
    Selecto::Error->throw(
        'invalid_domain',
"explorer settings invalid: $errors->[0]{code} at $errors->[0]{pointer}",
        {
            reason  => $errors->[0]{code},
            pointer => $errors->[0]{pointer},
            errors  => $errors
        }
    ) if @$errors;
    return 1;
}

sub _lookup_response ( $self, $engine, $request ) {
    my $ct = $request->{content_type} // '';
    if ( $ct !~ m{\Aapplication/json(?:\s*;|\z)}i ) {
        return _json_response(
            415,
            {
                ok    => JSON::PP::false,
                error => {
                    code    => 'unsupported_media_type',
                    message => 'Content-Type must be application/json'
                },
            }
        );
    }
    my $body = $request->{body};
    if ( defined($body) && !ref($body) ) {
        $body = eval { Selecto::Domain::V3::Decode->decode($body) };
        if ($@) {
            return _json_response(
                400,
                {
                    ok    => JSON::PP::false,
                    error => {
                        code    => 'malformed_request',
                        message => 'malformed JSON body'
                    },
                }
            );
        }
    }
    require Selecto::Lookup;
    my %caller_opts =
      ref( $request->{caller} ) eq 'HASH' ? %{ $request->{caller} } : ();
    if ( !exists $caller_opts{domains} ) {
        if ( defined $request->{domains} ) {
            $caller_opts{domains} = $request->{domains};
        }
        elsif ( defined $self->{domains} ) {
            $caller_opts{domains} = $self->{domains};
        }
    }
    my $data =
      eval { Selecto::Lookup->execute( $engine, $body, %caller_opts ) };
    if ( my $err = $@ ) {
        if ( blessed($err) && $err->isa('Selecto::Error') ) {
            my $status = $err->details->{status} // $ERROR_STATUS{ $err->code }
              // 400;
            my %details = %{ $err->details // {} };
            delete @details{qw(status http_status code)};
            return _json_response(
                $status,
                {
                    ok    => JSON::PP::false,
                    error => {
                        code    => $err->code,
                        message => $err->message,
                        ( keys(%details) ? ( details => \%details ) : () ),
                    },
                }
            );
        }
        die $err;
    }
    return _json_response( 200, { ok => JSON::PP::true, data => $data } );
}

sub manifest_response ( $self, $engine ) {
    my $response = _normalize_response( $self->{remote}
          ->request( $engine, { method => 'GET', path => $self->base_path } ) );
    return $response unless $response->{status} == 200;
    my $manifest = $JSON->decode( $response->{body} );
    $manifest->{profiles} =
      [ @{ $manifest->{profiles} // [] }, $PROFILE, 'remote_lookup.v1' ];
    my $base = $self->base_path;
    push @{ $manifest->{routes} },
      {
        method       => 'GET',
        operation_id => 'getExplorerFeatures',
        path         => "$base/explorer-features"
      },
      {
        method       => 'POST',
        operation_id => 'queryExplorer',
        path         => "$base/explorer-query"
      },
      {
        method       => 'POST',
        operation_id => 'lookupDomain',
        path         => "$base/lookup"
      };
    return _json_response( 200, $manifest );
}

# The selecto.explorer-features v1 document for this engine.
sub features ( $self, $engine ) {
    my $supports  = $self->_supports($engine);
    my $catalogue = $self->_catalogue( $engine->domain, $supports );
    my $domain    = $engine->domain;
    my $key       = $domain->primary_key;
    my %limits    = %{ $self->limits };
    delete $limits{max_count_rows} unless $supports->{count_exact};
    my $library =
      eval { Selecto::QueryLibrary->definitions( $domain, 'segments' ) } // {};
    $library = {
        map  { $_ => $library->{$_} }
        grep { !Selecto::API::SharedPaths->segment_leaves( $domain, $_ ) }
          keys %$library
    };

    if ( defined $self->field_policy ) {
        $library = {
            map  { $_ => $library->{$_} }
            grep { $self->_public_segment( $domain, $library, $_ ) }
              keys %$library
        };
    }
    my @segments = map {
        my $parameters =
             ref( $library->{$_} ) eq 'HASH'
          && ref( $library->{$_}{parameters} ) eq 'HASH'
          ? $library->{$_}{parameters}
          : {};
        {
            name       => $_,
            parameters => [
                map {
                    my $spec =
                      ref( $parameters->{$_} ) eq 'HASH'
                      ? $parameters->{$_}
                      : {};
                    {
                        name     => $_,
                        type     => $spec->{type} // 'string',
                        required => _bool( $spec->{required} )
                    };
                } sort keys %$parameters
            ]
        };
    } sort keys %$library;
    my $contract = $domain->contract // {};
    my @default  = grep {
        $catalogue->{by_path}{$_} && $catalogue->{by_path}{$_}{kind} ne 'many'
      } @{
        ref( $contract->{default_selected} ) eq 'ARRAY'
        ? $contract->{default_selected}
        : []
      };
    @default = ($key)
      if !@default
      && defined($key)
      && !ref($key)
      && $catalogue->{by_path}{$key};
    my $document = {
        format         => 'selecto.explorer-features',
        format_version => 1,
        profile        => $PROFILE,
        domain         => {
            id          => $self->id,
            fingerprint => _fingerprint($engine),
            publication => $self->publication
        },
        label       => $self->label,
        fields      => [ map { _public_field($_) } @{ $catalogue->{list} } ],
        collections => $catalogue->{collections},
        default     => {
            select     => \@default,
            order_by   => [],
            group_by   => [],
            aggregates => [],
            rollup     => JSON::PP::false,
            cube       => JSON::PP::false
        },
        query_library => { segments => \@segments },
        limits        => \%limits,
        supports      => {
            optional_domain_pin => JSON::PP::true,
            %$supports,
            map { ( $_ => _bool( $supports->{$_} ) ) } @SUPPORT_FLAGS
        },
        services => $self->services,
        links    => $self->links,
    };
    $document->{retargets} =
      $supports->{retarget} ? $self->_retargets( $domain, $supports ) : [];
    if ( !$domain->isa('Selecto::Domain::Publication')
        && $domain->can('as_document') && ref( $domain->as_document ) eq 'HASH' )
    {
        my $v3_doc = $domain->as_document;
        require Selecto::Domain::V3::Check;
        my $v3_state = Selecto::Domain::V3::Check->_new_state($v3_doc);
        $v3_state->_read();
        my $caps    = $engine->can('capabilities') ? $engine->capabilities : [];
        my %has_cap = map { $_ => 1 } @$caps;
        my @req_orders;
        for my $entry (
            @{
                ref( $v3_doc->{required_order_by} ) eq 'ARRAY'
                ? $v3_doc->{required_order_by}
                : []
            }
          )
        {
            next
              unless ref($entry) eq 'ARRAY'
              && @$entry == 2
              && !ref( $entry->[0] )
              && !ref( $entry->[1] );
            my ( $field, $raw_dir ) = @$entry;
            my $pub = $catalogue->{by_path}{$field};
            next unless $pub && ( $pub->{kind} // '' ) ne 'many';
            my $col = $v3_state->_resolve( 'source', $field );
            next if !$col || Selecto::Domain::V3::Check::_unread($col);
            if ( defined $col->{capability} && !$has_cap{ $col->{capability} } )
            {
                next;
            }
            my $dir = lc($raw_dir) =~ /\Adesc/ ? 'desc' : 'asc';
            push @req_orders, { field => $field, direction => $dir };
        }
        $document->{required_order_by} = \@req_orders;
    }
    $document->{revision} = 'sha256:' . sha256_hex( $JSON->encode($document) );
    return $document;
}

# A caller-filtered publication must not reveal segment names/parameters that
# refer to withheld fields. Inspect authored data only; never execute a segment.
sub _public_segment ( $self, $domain, $library, $name, $seen = undef ) {
    $seen //= {};
    return 0 if $seen->{$name}++ || !exists $library->{$name};
    my $visit;
    $visit = sub ($node) {
        return 1 unless ref($node);
        if ( ref($node) eq 'ARRAY' ) {
            if (   @$node > 1
                && !ref( $node->[0] )
                && !ref( $node->[1] )
                && defined( $node->[1] ) )
            {
                my $field = $node->[1];
                if ( eval { $domain->resolve($field); 1 } ) {
                    return 0
                      unless $domain->field_is_public($field)
                      && exists $self->field_policy->{$field};
                }
            }
            return !( grep { !$visit->($_) } @$node );
        }
        return !( grep { !$visit->($_) } values %$node )
          if ref($node) eq 'HASH';
        return 1;
    };
    my $spec = $library->{$name};
    return 0 unless $visit->($spec);
    my @children = (
        @{ $spec->{segments} // [] },
        map { @{ $_->{segments} // [] } } @{ $spec->{segment_groups} // [] }
    );
    for my $child (@children) {
        return 0
          unless $self->_public_segment( $domain, $library, $child, {%$seen} );
    }
    return 1;
}

sub _as_of_schema ( $self, $supports ) {
    my $schema = Selecto::API::EngineHandler->_as_of_schema;
    my $tokens = $supports->{as_of_tokens} // [];
    if (@$tokens) { $schema->{anyOf}[1]{enum} = [@$tokens] }
    else          { pop @{ $schema->{anyOf} } }
    return $schema;
}

sub _supports ( $self, $engine ) {
    my %supports = map { ( $_ => 1 ) } @SUPPORT_FLAGS;
    $supports{count_exact} = $self->count_exact ? 1 : 0;

    # Only adapters that convert instants to any zone advertise iana.
    $supports{timezones} = $engine->adapter->read_timezones;
    my $formats = Selecto::API::ResultFormatter->capabilities;
    $supports{export} = [ grep { $formats->{$_} } @EXPORT_FORMATS ];
    my $overrides = $self->supports;
    for my $name ( keys %$overrides ) {
        if ( $name eq 'export' ) {
            $supports{export} = [
                grep {
                    my $f = $_;
                    grep { $_ eq $f } @{ $overrides->{export} }
                } @{ $supports{export} }
            ];
        }
        elsif ( $name eq 'timezones' ) {
            $supports{timezones} = 'utc' if $overrides->{timezones} eq 'utc';
        }
        elsif ( $name ne 'as_of_tokens' ) {
            $supports{$name} = $overrides->{$name} ? 1 : 0;
        }
    }
    $supports{as_of_tokens} = [
        grep {
            my $token = $_;
            !exists( $overrides->{as_of_tokens} )
              || grep { $_ eq $token }
              @{ $overrides->{as_of_tokens} }
        } @{ Selecto::AsOf->tokens }
      ]
      if $supports{as_of};
    return \%supports;
}

# The public fields a query may name: those of the root and of its associations,
# and those that to-one associations reach from there, at most $DEPTH associations
# away. With a retarget, first those that to-one associations reach from the target,
# whose rows it reads. None leads from a table that all tenants share to a tenant's.
# $only gives the entries of these paths instead of the whole list.
sub _catalogue ( $self, $domain, $supports, $target = undef, $only = undef ) {
    my ( @root, @one, @many, %by_path, @collections );
    Selecto::Retarget->target( $domain, $target ) if defined $target;
    my @candidates =
      $only
      ? map { _reach( $domain, $_, $target ) } @$only
      : map { _reached( $domain, $_ ) } $target // (), '';
    for my $candidate (@candidates) {
        my ( $path, $kind, $association, $declared ) = @$candidate;
        next if $by_path{$path};
        next
          if $domain->_field_metadata_view($path)->{computed}
          && Selecto::API::SharedPaths->leaves( $domain, $path );
        next unless $domain->field_is_public($path);
        next
          if defined( $self->field_policy )
          && !exists( $self->field_policy->{$path} );
        my $type = _canonical_type($declared);
        next unless defined $type;
        my $metadata = $domain->field_metadata($path);
        my %role     = map {
            my $flag = $_;
            my ($key) = grep { exists $metadata->{$_} } ( $flag, "$flag?" );
            ( $flag => defined($key) ? ( $metadata->{$key} ? 1 : 0 ) : 1 );
        } qw(selectable sortable filterable groupable);
        $role{selectable} =
          Selecto::API::ColumnLimits::selectable($metadata) ? 1 : 0;
        if ( my $policy = ( $self->field_policy // {} )->{$path} ) {
            $role{$_} &&= $policy->{$_}
              for grep { exists $policy->{$_} } keys %role;
        }
        if ( $kind eq 'many' ) {

            # A to-many field is read only inside a collection selection: it
            # neither sorts, groups nor filters (a filter would multiply
            # root rows).
            @role{qw(sortable groupable filterable)} = ( 0, 0, 0 );
        }
        my $entry = {
            path        => $path,
            kind        => $kind,
            association => $association,
            type        => $type,
            label => _string( $metadata->{label} ) ? $metadata->{label} : $path,
            description => $domain->field_description($path),
            nullable    => $kind eq 'one'
            ? 1
            : exists( $metadata->{nullable} )
            ? ( $metadata->{nullable} ? 1 : 0 )
            : 1,
            %role,
        };
        $entry->{value_order} = $metadata->{value_order}
          if ref( $metadata->{value_order} ) eq 'ARRAY';
        $entry->{operators} =
          !$role{filterable}
          ? []
          : [
            @COMPARISONS,
            ( $type eq 'string' && $supports->{text_ops} ? @TEXT_OPS : () ),
            (
                     $TEMPORAL{$type}
                  && $supports->{date_shortcuts} ? ('date_shortcut') : ()
            )
          ];
        $entry->{operators} =
          [ grep { /\A(?:eq|ne|is_null|not_null)\z/ } @{ $entry->{operators} } ]
          if $type eq 'boolean';
        $entry->{aggregates} =
            $kind eq 'many'    ? []
          : $NUMERIC{$type}    ? [qw(count count_distinct sum avg min max)]
          : $type eq 'boolean' ? [
            qw(count count_distinct),
            (
                $supports->{boolean_aggregates}
                ? qw(true_count false_count true_percentage)
                : ()
            )
          ]
          : [qw(count count_distinct min max)];
        $entry->{metadata} = $metadata;
        $entry->{operators} =
          [ grep { Selecto::API::ColumnLimits::comparable( $metadata, $_ ) }
              @{ $entry->{operators} } ];
        $entry->{aggregates} =
          [ grep { Selecto::API::ColumnLimits::aggregatable( $metadata, $_ ) }
              @{ $entry->{aggregates} } ];

        if ( my $policy = ( $self->field_policy // {} )->{$path} ) {
            if ( exists $policy->{aggregates} ) {
                my %allowed = map { $_ => 1 } @{ $policy->{aggregates} };
                $entry->{aggregates} =
                  [ grep { $allowed{$_} } @{ $entry->{aggregates} } ];
            }
        }
        my $grouping = $role{groupable} && $kind ne 'many';
        $entry->{group_formats} =
             $grouping
          && $TEMPORAL{$type}
          && $supports->{group_formats} ? [@GROUP_FORMATS] : [];
        $entry->{buckets} =
           !$grouping || !$supports->{buckets} ? []
          : $NUMERIC{$type}                    ? ['numeric']
          : $TEMPORAL{$type} ? [qw(year elapsed_days relative_days)]
          :                    [];
        $entry->{date_shortcuts} =
             $TEMPORAL{$type}
          && $supports->{date_shortcuts}
          && Selecto::API::ColumnLimits::comparable( $metadata,
            'date_shortcut' )
          ? [ map { $_->{id} } @{ Selecto::DateShortcut->choices } ]
          : [];
        $entry->{collection} = $kind eq 'many' ? $association : undef;
        $by_path{$path} = $entry;
        push @{ $kind eq 'root' ? \@root : $kind eq 'one' ? \@one : \@many },
          $entry;
    }
    my %seen;
    for my $entry (@many) {
        next if $seen{ $entry->{association} }++;
        push @collections,
          {
            id    => $entry->{association},
            path  => $entry->{association},
            label => $entry->{association},
            limit => 0 + $self->collection_limit
          };
    }
    return {
        list        => [ @root, @one, @many ],
        by_path     => \%by_path,
        collections => \@collections
    };
}

# The fields that a catalogue lists from the root (an empty path) or a retarget's
# target, the nearest first, each as [path, root|one|many, association, type]. Those of
# more than one association are listed while the list has no more than $LISTED; a query
# may name the others too.
sub _reached ( $domain, $start ) {
    return
      if $start ne ''
      && Selecto::API::SharedPaths->relation_leaves( $domain, $start );
    my $schemas = ( $domain->contract_view // {} )->{schemas} // {};
    my $origin =
        $start eq ''
      ? $domain
      : $domain->resolve_association($start)->{association};
    my $prefix = $start eq '' ? '' : "$start.";
    my $fields = sub ( $relation, $kind, $association ) {
        my $types  = $relation->fields;
        my $prefix = defined $association ? "$association." : '';
        return map { [ "$prefix$_", $kind, $association, $types->{$_} ] }
          sort keys %$types;
    };
    my @listed = $fields->( $origin, 'root', $start eq '' ? undef : $start );
    my @near   = ( [ $prefix, $origin ] );
    for my $depth ( 1 .. $DEPTH ) {
        my @far;
        for my $from (@near) {
            my ( $prefix, $relation ) = @$from;
            my $schema =
              $relation == $domain
              ? undef
              : $schemas->{ $relation->queryable // '' };
            for my $name (
                sort keys %{
                    ( $schema // { associations => $relation->associations } )
                    ->{associations} // {}
                }
              )
            {
                # An association that the resolver refuses is not listed.
                my $association = eval {
                    $domain->resolve_association("$prefix$name")->{association};
                }
                  or next;
                next if $association->hidden;
                my $many = $association->cardinality eq 'many';
                next if $many && ( $depth > 1 || $start ne '' );
                next
                  if Selecto::API::SharedPaths->relation_leaves( $domain,
                    "$prefix$name" );
                my @fields = $fields->(
                    $association, $many ? 'many' : 'one',
                    "$prefix$name"
                );
                return @listed if $depth > 1 && @listed + @fields > $LISTED;
                push @listed, @fields;
                push @far,    [ "$prefix$name.", $association ] unless $many;
            }
        }
        @near = @far;
    }
    return @listed;
}

# One field, as _reached gives it, that need not be listed. Nothing if there is no such
# field, if it is too far away, if a to-many association leads to it that is not the
# first one, or if the path leads from a shared table to a tenant's.
sub _reach ( $domain, $path, $target ) {
    my $resolved = eval { $domain->resolve($path) } or return;
    my @steps    = @{ $resolved->{associations} };
    my $inside   = defined($target) && index( $path, "$target." ) == 0;
    splice @steps, 0, scalar( split /\./, $target ) if $inside;
    my $many = grep { $_->cardinality eq 'many' } @steps;
    return if @steps > $DEPTH || $many && ( $inside || @steps > 1 );
    return
      if @{ $resolved->{associations} }
      && (
        $domain->association_is_hidden( $resolved->{association_path} )
        || Selecto::API::SharedPaths->relation_leaves(
            $domain, $resolved->{association_path}
        )
      );
    return [
        $path,
        $many ? 'many' : @steps ? 'one' : 'root',
        $resolved->{association_path},
        $resolved->{type}
    ];
}

# Only explicitly published targets are remote capabilities, matching the
# native Rows of chooser. Target catalogues retain root-relative field ids.
sub _retargets ( $self, $domain, $supports ) {
    my $config  = $domain->retarget_config // {};
    my $targets = $config->{targets}       // {};
    return [
        grep { @{ $_->{fields} } } map {
            my $path = $_;
            $domain->association_is_hidden($path) ? () : do {
                my $catalogue = $self->_catalogue( $domain, $supports, $path );
                {
                    path   => $path,
                    label  => $targets->{$path}{label} // $path,
                    fields => [
                        map  { _public_field($_) }
                        grep { index( $_->{path}, "$path." ) == 0 }
                          @{ $catalogue->{list} }
                    ]
                };
            }
        } sort keys %$targets
    ];
}

sub _public_field ($entry) {
    return {
        id          => $entry->{path},
        path        => $entry->{path},
        label       => $entry->{label},
        type        => $entry->{type},
        encoding    => _encoding( $entry->{type} ),
        nullable    => _bool( $entry->{nullable} ),
        description => $entry->{description},
        (
            map { ( $_ => _bool( $entry->{$_} ) ) }
              qw(selectable sortable filterable groupable)
        ),
        (
            map { ( $_ => [ @{ $entry->{$_} } ] ) }
              qw(operators aggregates group_formats buckets date_shortcuts)
        ),
        collection => $entry->{collection},
        (
            $entry->{value_order}
            ? ( value_order => $entry->{value_order} )
            : ()
        ),
    };
}

# Transport-neutral admission and planning. No SQL is executed here. The
# prepared value is request-local and contains the trusted engine; never cache it.
sub prepare ( $self, $engine, $body ) {

    # Admission is connection-free. Resolve the execution clock only when the
    # host enters its read transaction (which may install db_context first).
    local $Selecto::ReadScope::READ =
      Selecto::ReadScope::frame( $engine->adapter );
    local $engine->adapter->{_selecto_clock_preflight} = 1;
    my $prepared = $self->_prepare(
        $engine,
        {
            body         => $body,
            content_type => 'application/json',
            accept       => 'application/json'
        }
    );

    # A validation clock is not a connection-default zone. Preserve omission
    # so a client cannot turn that placeholder into an explicit UTC request.
    delete $prepared->{normalized_request}{query}{timezone}
      if $prepared->{context}{supports}{timezones} eq 'iana'
      && !
      defined( $body->{query}{timezone} // $self->default_timezone
          // $engine->adapter->default_timezone );
    $prepared->{clock_deferred} = 1;
    $prepared->{clock_host}     = bless {%$self}, ref($self);
    return $prepared;
}

sub _query_response ( $self, $engine, $request, $deferred = 0 ) {
    if (   $engine->adapter->can('_bounded_clock_scope_needed')
        && $engine->adapter->_bounded_clock_scope_needed )
    {
        {
            local $Selecto::ReadScope::READ =
              Selecto::ReadScope::frame( $engine->adapter );
            local $engine->adapter->{_selecto_clock_preflight} = 1;
            $self->_prepare( $engine, $request );
        }
        return $engine->adapter->_guarded_read(
            Selecto::Statement->new(
                sql          => 'SELECT 1',
                params       => [],
                columns      => [],
                adapter_name => $engine->adapter->name
            ),
            sub { $self->_query_response( $engine, $request, $deferred ) }
        );
    }

    my $prepared = $self->_prepare( $engine, $request );
    return $deferred
      ? $self->_execute_prepared($prepared)
      : $self->execute_prepared($prepared);
}

sub _prepare ( $self, $engine, $request ) {
    my $body = $request->{body};

    # 1. Media type, before the body is read: application/json, with at most
    # a utf-8 charset parameter.
    my $type = $request->{content_type};
    _reject('unsupported_media_type')
      unless _string($type)
      && $type =~
      m{\A\s*application/json\s*(?:;\s*charset\s*=\s*"?utf-8"?\s*)?\z}i;

    # 2. Envelope.
    _reject('malformed_request') unless ref($body) eq 'HASH';
    my %envelope = map { ( $_ => 1 ) }
      qw(format format_version domain features request_id query);
    _reject('malformed_request') if grep { !$envelope{$_} } keys %$body;
    _reject('malformed_request')
      unless _string( $body->{format} )
      && $body->{format} eq 'selecto.explorer-query';
    _reject('malformed_request')
      if exists( $body->{domain} )
      && !(ref( $body->{domain} ) eq 'HASH'
        && keys( %{ $body->{domain} } ) == 1
        && _string( $body->{domain}{fingerprint} )
        && length( $body->{domain}{fingerprint} ) );
    _reject('malformed_request')
      if exists( $body->{features} )
      && !(
        ref( $body->{features} ) eq 'HASH' && !grep { $_ ne 'revision' }
        keys %{ $body->{features} }
      );
    _reject('malformed_request')
      if ref( $body->{features} ) eq 'HASH'
      && exists( $body->{features}{revision} )
      && !_string( $body->{features}{revision} );
    _reject('malformed_request')
      if exists( $body->{request_id} ) && !_request_id( $body->{request_id} );
    _reject('malformed_request') unless exists $body->{query};
    _reject('unsupported_protocol_version')
      unless _integer( $body->{format_version} )
      && $body->{format_version} == 1;

    # 3-4. Bindings.
    _reject('stale_domain_fingerprint')
      if exists( $body->{domain} )
      && $body->{domain}{fingerprint} ne _fingerprint($engine);
    my $features = $self->features($engine);
    _reject('stale_explorer_features')
      if ref( $body->{features} ) eq 'HASH'
      && exists( $body->{features}{revision} )
      && $body->{features}{revision} ne $features->{revision};

    # 5. Tenant scope.
    $engine = $engine->assert_tenant_boundary( access => 'read' );
    my $contract = $engine->domain->contract // {};
    _reject('operation_unsupported')
      if grep { @{ $contract->{$_} // [] } }
      qw(required_selected required_group_by);
    my $query = $body->{query};
    _reject('invalid_query') unless ref($query) eq 'HASH';
    $query =
      Selecto::PathAliases->body( $engine->domain, $query, $engine->limits );
    $body = { %$body, query => $query };
    my $context = {
        engine    => $engine,
        supports  => $self->_supports($engine),
        features  => $features,
        catalogue =>
          $self->_catalogue( $engine->domain, $self->_supports($engine) ),
        limits => $self->limits
    };

    # 6. Member supports, 7. the field pre-pass, 8. instant conversions on a
    # UTC-only host (they need the field types), then shape and limits.
    $self->_check_supports( $context, $query );
    if ( exists $query->{retarget} ) {
        my $path = $query->{retarget};
        _invalid() unless _string($path);
        _reject('operation_forbidden')
          unless grep { $_->{path} eq $path } @{ $features->{retargets} };
        $context->{retarget} = $path;
        $context->{catalogue} =
          $self->_catalogue( $engine->domain, $context->{supports}, $path );
    }
    $self->_field_prepass( $context, $query );
    $self->_check_conversions( $context, $query );
    if ( defined( $self->field_policy )
        && ref( $query->{segments} ) eq 'ARRAY' )
    {
        my %public =
          map { $_->{name} => 1 } @{ $features->{query_library}{segments} };
        _reject('invalid_query')
          if grep { !$public{$_} } @{ $query->{segments} };
    }
    my $plan = $self->_plan( $context, $query );
    $self->_assert_segments( $engine->domain, $plan );
    my $format;
    if ( $plan->{export} ) {
        $format = eval {
            Selecto::API::ResultFormatter->negotiate( undef,
                $request->{accept} );
        };
        _reject('response_format_not_acceptable') unless defined $format;
        _reject('operation_unsupported')
          unless grep { $_ eq $format } @{ $context->{supports}{export} };
    }

    # Resolve parameterized segments now, including unknown names and required
    # parameter errors. Applying a segment constructs intent and performs no IO.
    my $segmented = Selecto::QueryLibrary->apply_segments(
        $engine->domain,   $engine->query,
        $plan->{segments}, $plan->{parameters}
    );
    $self->_assert_reach( $engine, $plan );
    my $normalized = $JSON->decode( $JSON->encode($body) );
    my $q          = $normalized->{query};
    $q->{$_}       = $plan->{$_} for qw(limit offset row_format count);
    $q->{timezone} = $plan->{zone};
    $q->{$_}       = _bool( $plan->{$_} ) for qw(rollup cube complete);
    $q->{filters}    //= [];
    $q->{order_by}   //= [];
    $q->{segments}   //= [];
    $q->{parameters} //= {};
    $q->{export}     //= undef;
    $normalized->{domain}   = { fingerprint => _fingerprint($engine) };
    $normalized->{features} = { revision    => $features->{revision} };
    return {
        context            => $context,
        plan               => $plan,
        format             => $format,
        request            => $request,
        normalized_request => $normalized
    };
}

# No segment leads from a table that all tenants share to a tenant's, nor does the
# default of a picker group, which the query handler adds.
sub _assert_segments ( $self, $domain, $plan ) {
    my $library  = Selecto::QueryLibrary->definitions( $domain, 'segments' );
    my $resolved = eval {
        Selecto::QueryLibrary->resolve_segment_choices( $domain,
            $plan->{segments}, {},
            $plan->{mode} eq 'detail' ? 'detail' : 'aggregate' )->{segments};
    } // $plan->{segments};
    _reject('hidden_field')
      if grep {
        $library->{$_}
          && Selecto::API::SharedPaths->segment_leaves( $domain, $_ )
      } @$resolved;
    return;
}

# The compiler refuses what a public read may not reach without a tenant. A plan
# can take several statements, and an adapter can open its read before it
# compiles one, so the plan's own queries are compiled here, before any of them
# is sent. Any other refusal keeps its place in the execution.
sub _assert_reach ( $self, $engine, $plan ) {
    return
      unless $engine->_unbounded_read
      && %{ Selecto::TenantLimits->tenant_tables( $engine->domain ) };
    my $handler = bless { %{ $self->_handler($plan) } },
      'Selecto::API::Explorer::Admission';
    my %whole = ( %$plan, pivot => undef );
    my $run =
        $plan->{mode} eq 'grouped' ? '_execute_grouped'
      : $plan->{mode} eq 'summary' ? '_execute_summary'
      :                              '_execute_detail';
    return if eval { $self->$run( $handler, $engine, \%whole ); 1 };
    my $error = $@;
    die $error
      if blessed($error)
      && $error->isa('Selecto::Error')
      && $error->code eq 'missing_tenant_scope';
    return;
}

# Rebind a deferred clock inside execution; response bytes match HTTP. The
# trusted handler configuration is the snapshot admitted by prepare.
sub execute_prepared ( $self, $prepared ) {
    return $prepared->{clock_host}
      ->_query_response( $prepared->{context}{engine}, $prepared->{request}, 1 )
      if $prepared->{clock_deferred};
    return $self->_execute_prepared($prepared);
}

sub _execute_prepared ( $self, $prepared ) {
    my ( $context, $plan, $format, $request ) =
      @{$prepared}{qw(context plan format request)};
    my $engine   = $context->{engine};
    my $features = $context->{features};
    my $body     = $request->{body};
    return $self->_guarded_export( $context, $plan, $format, $request )
      if $plan->{export} && $self->export_guard;
    my $result = $self->_execute( $context, $plan );
    my $meta =
      exists( $body->{request_id} )
      ? { request_id => $body->{request_id} }
      : {};
    $meta->{timezone}   = $plan->{zone};
    $meta->{as_of}      = $plan->{as_of}      if exists $plan->{as_of};
    $meta->{as_of_date} = $plan->{as_of_date} if exists $plan->{as_of_date};
    return $self->_export_response( $plan, $result, $format,
        $self->engine_limits->intersect( $engine->limits ),
        $context, $request )
      if $plan->{export};
    my $data = {
        format         => 'selecto.explorer-query-result',
        format_version => 1,
        domain         => { fingerprint => _fingerprint($engine) },
        features       => { revision    => $features->{revision} },
        columns        => [ map { _public_column($_) } @{ $plan->{columns} } ],
        rows           => $result->{rows},
        row_count      => scalar( @{ $result->{rows} } ),
        row_format     => $plan->{row_format},
        subtables      => $result->{subtables} // {},
        page           => {
            limit    => 0 + $plan->{limit},
            offset   => 0 + $plan->{offset},
            has_more => _bool( $result->{has_more} )
        },
        (
            defined( $result->{total_count} )
            ? ( total_count => 0 + $result->{total_count} )
            : ()
        ),
        ( $result->{row_meta} ? ( row_meta => $result->{row_meta} ) : () ),
        ( $plan->{complete}   ? ( complete => JSON::PP::true )      : () ),
    };
    return _json_response(
        200,
        {
            ok   => JSON::PP::true,
            data => $data,
            ( keys(%$meta) ? ( meta => $meta ) : () )
        }
    );
}

# ---- supports (501) ----

sub _check_supports ( $self, $context, $query ) {
    my $supports = $context->{supports};
    my $unsupported =
      sub ($flag) { _reject('operation_unsupported') unless $supports->{$flag} };
    $unsupported->($_)
      for grep { exists $query->{$_} }
      qw(as_of retarget pivot subtotal_position);
    _invalid()
      if Selecto::AsOf->is_token( $query->{as_of} )
      && !grep { $_ eq $query->{as_of} } @{ $supports->{as_of_tokens} // [] };
    $unsupported->('count_exact')
      if _string( $query->{count} ) && $query->{count} eq 'exact';
    $unsupported->('rollup')
      if JSON::PP::is_bool( $query->{rollup} ) && $query->{rollup};
    $unsupported->('cube')
      if JSON::PP::is_bool( $query->{cube} ) && $query->{cube};
    $unsupported->('grouping_sets') if exists $query->{grouping_sets};
    $unsupported->('grid')
      if JSON::PP::is_bool( $query->{complete} ) && $query->{complete};
    my $select = ref( $query->{select} ) eq 'ARRAY'   ? $query->{select}   : [];
    my $groups = ref( $query->{group_by} ) eq 'ARRAY' ? $query->{group_by} : [];
    $unsupported->('aggregate')
      if exists( $query->{group_by} )
      || grep { ref($_) eq 'HASH' && exists $_->{aggregate} } @$select;

    for my $entry (@$select) {
        $unsupported->('nested') if ref($entry) eq 'ARRAY';
        next unless ref($entry) eq 'HASH';
        $unsupported->('group_formats')
          if exists( $entry->{format} ) && !exists( $entry->{aggregate} );
        my $aggregate =
          _string( $entry->{aggregate} ) ? $entry->{aggregate} : '';
        $unsupported->('boolean_aggregates')
          if $aggregate =~ /\A(?:true_count|false_count|true_percentage)\z/;
        $unsupported->('buckets') if $aggregate eq 'bucket_count';
    }
    for my $entry (@$groups) {
        next unless ref($entry) eq 'HASH';
        $unsupported->('group_formats') if exists $entry->{format};
        $unsupported->('buckets')       if exists $entry->{buckets};
    }
    my @nodes =
      ref( $query->{filters} ) eq 'ARRAY' ? @{ $query->{filters} } : ();
    while (@nodes) {
        my $node = shift @nodes;
        next unless ref($node) eq 'HASH';
        if ( _is_group($node) ) {
            $unsupported->('recursive_filters');
            push @nodes, @{ $node->{any} // $node->{all} }
              if ref( $node->{any} // $node->{all} ) eq 'ARRAY';
            next;
        }
        my $op = _string( $node->{op} ) ? $node->{op} : '';
        $unsupported->('text_ops')       if $TEXT_OP{$op};
        $unsupported->('date_shortcuts') if $op eq 'date_shortcut';
        $unsupported->('group_formats')  if exists $node->{format};
    }
    if ( ref( $query->{export} ) eq 'HASH' ) {
        _reject('operation_unsupported') unless @{ $supports->{export} };
    }
    return;
}

# ---- field pre-pass (unknown 422 invalid_field, withheld 403 hidden_field) ----

sub _field_prepass ( $self, $context, $query ) {
    my $catalogue = $context->{catalogue};
    my $domain    = $context->{engine}->domain;
    my $visit     = sub ($path) {
        return unless _string($path);
        return
          if $catalogue->{by_path}{$path} //=
          $self->_catalogue( $domain, $context->{supports},
            $context->{retarget}, [$path] )->{by_path}{$path};
        my $exists = eval { $domain->resolve($path); 1 };
        _reject(
            $exists && ( !$domain->field_is_public($path)
                || defined( $self->field_policy )
                && !exists( $self->field_policy->{$path} ) )
            ? 'hidden_field'
            : 'invalid_field'
        );
    };
    if ( ref( $query->{pivot} ) eq 'HASH' ) {

        # column names a group id; that group's own reference is visited below.
        my $column = $query->{pivot}{column};
        my $groups =
          ref( $query->{group_by} ) eq 'ARRAY' ? $query->{group_by} : [];
        $visit->($column) unless grep {
                 ref($_) eq 'HASH'
              && _string( $_->{alias} )
              && _string($column)
              && $_->{alias} eq $column
        } @$groups;
    }
    my %aliases;
    my $select = ref( $query->{select} ) eq 'ARRAY' ? $query->{select} : [];
    for my $entry (@$select) {
        if ( ref($entry) eq 'ARRAY' ) {
            $visit->( ref($_) eq 'HASH' ? $_->{field} : $_ ) for @$entry;
        }
        elsif ( ref($entry) eq 'HASH' ) {
            $visit->( $entry->{field} )     if exists $entry->{field};
            $aliases{ $entry->{alias} } = 1 if _string( $entry->{alias} );
            if (   _string( $entry->{alias} )
                && _string( $entry->{aggregate} )
                && $entry->{aggregate} eq 'bucket_count'
                && ref( $entry->{buckets} ) eq 'HASH'
                && ref( $entry->{buckets}{ranges} ) eq 'ARRAY' )
            {
                $aliases{"$entry->{alias}__bucket_$_"} = 1
                  for 1 .. @{ $entry->{buckets}{ranges} };
            }
        }
        else {
            $visit->($entry);
        }
    }
    my $groups = ref( $query->{group_by} ) eq 'ARRAY' ? $query->{group_by} : [];
    for my $entry (@$groups) {
        $visit->( ref($entry) eq 'HASH' ? $entry->{field} : $entry );
        $aliases{ $entry->{alias} } = 1
          if ref($entry) eq 'HASH' && _string( $entry->{alias} );
    }
    my @nodes =
      ref( $query->{filters} ) eq 'ARRAY' ? @{ $query->{filters} } : ();
    while (@nodes) {
        my $node = shift @nodes;
        next unless ref($node) eq 'HASH';
        if ( _is_group($node) ) {
            unshift @nodes, @{ $node->{any} // $node->{all} }
              if ref( $node->{any} // $node->{all} ) eq 'ARRAY';
            next;
        }
        $visit->( $node->{field} );
    }
    for my $order (
        ref( $query->{order_by} ) eq 'ARRAY' ? @{ $query->{order_by} } : () )
    {
        next unless ref($order) eq 'HASH' && _string( $order->{field} );
        $visit->( $order->{field} ) unless $aliases{ $order->{field} };
    }
    return;
}

# ---- instant conversions on a UTC-only host (501) ----

sub _check_conversions ( $self, $context, $query ) {
    return unless $context->{supports}{timezones} eq 'utc';
    my $zone =
      exists( $query->{timezone} )
      ? $query->{timezone}
      : ( $self->default_timezone // 'UTC' );
    return
         unless _string($zone)
      && $zone ne 'UTC'
      && DateTime::TimeZone->is_valid_name($zone);
    my $catalogue = $context->{catalogue}{by_path};
    my $instant   = sub ($path) {
        _string($path)
          && $catalogue->{$path}
          && $catalogue->{$path}{type} eq 'utc_datetime';
    };
    my $refuse =
      sub ($path) { _reject('operation_unsupported') if $instant->($path) };
    for my $entry (
        ref( $query->{select} ) eq 'ARRAY' ? @{ $query->{select} } : () )
    {
        next unless ref($entry) eq 'HASH';
        $refuse->( $entry->{field} )
          if exists( $entry->{format} ) && !exists( $entry->{aggregate} );
        $refuse->( $entry->{field} )
          if _string( $entry->{aggregate} )
          && $entry->{aggregate} eq 'bucket_count'
          && ref( $entry->{buckets} ) eq 'HASH'
          && ( $entry->{buckets}{kind} // '' ) ne 'numeric';
    }
    for my $entry (
        ref( $query->{group_by} ) eq 'ARRAY' ? @{ $query->{group_by} } : () )
    {
        next unless ref($entry) eq 'HASH';
        $refuse->( $entry->{field} )
          if exists( $entry->{format} )
          || ( ref( $entry->{buckets} ) eq 'HASH'
            && ( $entry->{buckets}{kind} // '' ) ne 'numeric' );
    }
    my @nodes =
      ref( $query->{filters} ) eq 'ARRAY' ? @{ $query->{filters} } : ();
    while (@nodes) {
        my $node = shift @nodes;
        next unless ref($node) eq 'HASH';
        if ( _is_group($node) ) {
            push @nodes, @{ $node->{any} // $node->{all} }
              if ref( $node->{any} // $node->{all} ) eq 'ARRAY';
            next;
        }
        $refuse->( $node->{field} )
          if exists( $node->{format} )
          || ( _string( $node->{op} ) && $node->{op} eq 'date_shortcut' );
    }
    return;
}

# ---- shape and limits (422) ----

sub _plan ( $self, $context, $query ) {
    my $limits    = $context->{limits};
    my $catalogue = $context->{catalogue}{by_path};
    my %members   = map { ( $_ => 1 ) }
      qw(select filters group_by order_by segments parameters limit offset
      timezone row_format rollup cube grouping_sets complete count export as_of retarget pivot subtotal_position);
    _invalid() if grep { !$members{$_} } keys %$query;
    my $zone = $query->{timezone} // $self->default_timezone;
    _invalid()
      if defined($zone)
      && ( !_string($zone) || !DateTime::TimeZone->is_valid_name($zone) );
    my $clock = $context->{engine}->adapter->read_clock(
        timezone  => $zone,
        timezones => $context->{supports}{timezones},
        today     => DateTime->from_epoch(
            epoch => $context->{engine}->adapter->{_selecto_clock_preflight}
            ? 946684800
            : _instant_epoch( $self->clock ),
            time_zone => 'UTC'
          )->iso8601
          . 'Z'
    );
    $zone = $clock->{timezone};
    my $today = $clock->{today};

    my $resolved_as_of;
    if ( exists $query->{as_of} ) {
        my $valid = eval { Selecto::AsOf->validate( $query->{as_of} ); 1 };
        _invalid() unless $valid;

        # Reuse the local day derived by the host's trusted instant parser.
        $resolved_as_of =
          Selecto::AsOf->resolve( $query->{as_of}, $zone, $today );
        $today = Selecto::AsOf->date( $resolved_as_of, $zone );
    }
    my $plan = {
        zone       => $zone,
        today      => $today,
        columns    => [],
        selections => [],
        groups     => [],
        utc_host   => $context->{supports}{timezones} eq 'utc',
        ( exists( $query->{as_of} ) ? ( as_of => $query->{as_of} ) : () ),
        (
            Selecto::AsOf->is_token( $query->{as_of} )
            ? ( as_of_date => $resolved_as_of )
            : ()
        ),
        (
            exists( $query->{retarget} ) ? ( retarget => $query->{retarget} )
            : ()
        )
    };
    my $boolean = sub ( $name, $default ) {
        return $default unless exists $query->{$name};
        _invalid()      unless JSON::PP::is_bool( $query->{$name} );
        return $query->{$name} ? 1 : 0;
    };
    $plan->{rollup}     = $boolean->( 'rollup',   0 );
    $plan->{cube}       = $boolean->( 'cube',     0 );
    $plan->{complete}   = $boolean->( 'complete', 0 );
    $plan->{row_format} = $query->{row_format} // 'arrays';
    _invalid()
      unless _string( $plan->{row_format} )
      && $plan->{row_format} =~ /\A(?:arrays|objects)\z/;
    $plan->{count} = $query->{count} // 'none';
    _invalid()
      unless _string( $plan->{count} )
      && $plan->{count} =~ /\A(?:none|exact)\z/;
    $plan->{limit} =
      exists( $query->{limit} ) ? $query->{limit} : $self->default_limit;
    _invalid()
      unless _integer( $plan->{limit} )
      && $plan->{limit} <= $limits->{max_limit};
    $plan->{offset} = exists( $query->{offset} ) ? $query->{offset} : 0;
    _invalid()
      unless _integer( $plan->{offset} )
      && $plan->{offset} <= $limits->{max_offset};
    $plan->{limit}  += 0;
    $plan->{offset} += 0;
    $plan->{paged} = 1 if exists( $query->{limit} ) || $plan->{offset};

    # Group entries.
    my %group_alias;
    if ( exists $query->{group_by} ) {
        my $groups = $query->{group_by};
        _invalid()
          unless ref($groups) eq 'ARRAY'
          && @$groups >= 1
          && @$groups <= $limits->{max_group_by};
        my %ids;
        for my $index ( 0 .. $#$groups ) {
            my $entry = $groups->[$index];
            my $group = { index => $index };
            if ( ref($entry) eq 'HASH' ) {
                _invalid()
                  if grep { !/\A(?:field|alias|format|buckets)\z/ }
                  keys %$entry;
                _invalid()
                  unless _string( $entry->{alias} )
                  && $entry->{alias} =~ $ALIAS;
                _invalid()
                  unless ( exists( $entry->{format} )
                    xor exists( $entry->{buckets} ) );
                @$group{qw(id path)} = ( $entry->{alias}, $entry->{field} );
                _invalid() unless _string( $group->{path} );
                my $field = $catalogue->{ $group->{path} };
                _invalid() if $field->{kind} eq 'many';
                _reject('invalid_field') unless $field->{groupable};

                if ( exists $entry->{format} ) {
                    _invalid()
                      unless _string( $entry->{format} )
                      && $GROUP_FORMAT{ $entry->{format} }
                      && $TEMPORAL{ $field->{type} };
                    @$group{qw(kind format)} = ( 'format', $entry->{format} );
                    $self->_instant_use( $plan, $field );
                }
                else {
                    $group->{kind} = 'bucket';
                    $group->{bucket} =
                      $self->_bucket_spec( $plan, $field, $entry->{buckets},
                        1 );
                }
                $group->{type} = 'string';
                $group_alias{ $group->{id} } = $group;
            }
            else {
                _invalid() unless _string($entry);
                my $field = $catalogue->{$entry};
                _invalid() if $field->{kind} eq 'many';
                _reject('invalid_field') unless $field->{groupable};
                @$group{qw(id path kind type)} =
                  ( $entry, $entry, 'plain', $field->{type} );
            }
            $group->{field} = $catalogue->{ $group->{path} };
            _invalid() if $ids{ $group->{id} }++;
            push @{ $plan->{groups} }, $group;
        }
    }
    my $grouped = @{ $plan->{groups} } ? 1 : 0;

    # Selections.
    my $select = $query->{select};
    _invalid()
      unless ref($select) eq 'ARRAY'
      && @$select >= 1
      && @$select <= $limits->{max_select};
    my (
        %column_ids,  %selected_groups, $aggregates,
        $collections, $plain_fields
    );
    my $add_column = sub ($column) {
        _invalid() if $column_ids{ $column->{id} }++;
        push @{ $plan->{columns} }, $column;
    };
    for my $entry (@$select) {
        if ( ref($entry) eq 'ARRAY' ) {
            $collections++;
            my $selection = $self->_collection_selection( $context, $entry );
            $add_column->(
                {
                    id       => $selection->{association},
                    label    => $selection->{association},
                    type     => 'collection',
                    role     => 'field',
                    field    => $selection->{association},
                    nullable => 0,
                    children => $selection->{children}
                }
            );
            push @{ $plan->{selections} }, $selection;
            next;
        }
        if ( ref($entry) eq 'HASH' && exists $entry->{group} ) {
            _invalid() if keys(%$entry) != 1 || !_string( $entry->{group} );
            my $group = $group_alias{ $entry->{group} };
            _invalid() unless $group;
            _invalid() if $selected_groups{ $group->{index} }++;
            $add_column->( _group_column( $group, $plan ) );
            push @{ $plan->{selections} }, { kind => 'group', group => $group };
            next;
        }
        if ( ref($entry) eq 'HASH' && exists $entry->{aggregate} ) {
            $aggregates++;
            my $selection =
              $self->_aggregate_selection( $context, $plan, $entry );
            $add_column->($_) for @{ $selection->{columns} };
            push @{ $plan->{selections} }, $selection;
            next;
        }
        my ( $path, $alias, $format );
        if ( ref($entry) eq 'HASH' ) {
            _invalid() if grep { !/\A(?:field|alias|format)\z/ } keys %$entry;
            ( $path, $alias, $format ) = @$entry{qw(field alias format)};
            _invalid()
              if exists( $entry->{alias} )
              && !( _string($alias) && $alias =~ $ALIAS );
            _invalid()
              if exists( $entry->{format} ) && !exists( $entry->{alias} );
        }
        else {
            $path = $entry;
        }
        _invalid() unless _string($path);
        my $field = $catalogue->{$path};
        _invalid() if $field->{kind} eq 'many';
        _reject('invalid_field')
          unless Selecto::API::ColumnLimits::selectable( $field->{metadata} );
        _invalid() unless $field->{selectable};
        if ( defined $format ) {
            _invalid()
              unless _string($format)
              && $GROUP_FORMAT{$format}
              && $TEMPORAL{ $field->{type} };
            $self->_instant_use( $plan, $field );
        }
        my $id = $alias // $path;
        if ($grouped) {

            # A grouped plain path, selected once.
            my ($group) = grep { $_->{kind} eq 'plain' && $_->{path} eq $path }
              @{ $plan->{groups} };
            _invalid() unless $group && !defined($alias) && !defined($format);
            _invalid() if $selected_groups{ $group->{index} }++;
            $add_column->( _group_column( $group, $plan ) );
            push @{ $plan->{selections} }, { kind => 'group', group => $group };
            next;
        }
        $plain_fields++;
        $add_column->(
            {
                id       => $id,
                label    => $alias // $field->{label},
                role     => 'field',
                field    => $path,
                type     => defined($format) ? 'string' : $field->{type},
                nullable => $field->{nullable},
                ( defined($format) ? ( format => $format ) : () )
            }
        );
        push @{ $plan->{selections} },
          {
            kind   => 'field',
            path   => $path,
            format => $format,
            field  => $field
          };
    }
    _invalid() if ( $aggregates // 0 ) > $limits->{max_aggregates};
    if ($grouped) {
        _invalid() unless keys(%selected_groups) == @{ $plan->{groups} };
        _invalid() if $collections;
        $plan->{mode} = 'grouped';
    }
    elsif ($aggregates) {
        _invalid() if $plain_fields || $collections;
        $plan->{mode} = 'summary';
    }
    else {
        $plan->{mode} = 'detail';
    }

    # Filters.
    my $filters = exists( $query->{filters} ) ? $query->{filters} : [];
    _invalid() unless ref($filters) eq 'ARRAY';
    my $leaves = 0;
    $plan->{filters} =
      [ map { $self->_filter_node( $context, $plan, $_, 0, \$leaves ) }
          @$filters ];

    # Segments and parameters (expanded and governed by the handler).
    my $segments = exists( $query->{segments} ) ? $query->{segments} : [];
    _invalid()
      unless ref($segments) eq 'ARRAY' && !grep { !_string($_) || !length }
      @$segments;
    $plan->{segments} = [@$segments];
    my $parameters = exists( $query->{parameters} ) ? $query->{parameters} : {};
    _invalid() unless ref($parameters) eq 'HASH';
    $plan->{parameters} = $parameters;

    # Ordering.
    my $orders = exists( $query->{order_by} ) ? $query->{order_by} : [];
    _invalid()
      unless ref($orders) eq 'ARRAY' && @$orders <= $limits->{max_orders};
    my %aggregate_columns = map { ( $_->{id} => $_ ) }
      grep { $_->{role} eq 'aggregate' } @{ $plan->{columns} };
    for my $order (@$orders) {
        _invalid()
          unless ref($order) eq 'HASH' && !grep { !/\A(?:field|direction)\z/ }
          keys %$order;
        my $direction =
          exists( $order->{direction} ) ? $order->{direction} : 'asc';
        _invalid()
          unless _string($direction) && $direction =~ /\A(?:asc|desc)\z/;
        my $id = $order->{field};
        _invalid() unless _string($id);
        if ( $plan->{mode} eq 'grouped' ) {
            my ($group) = grep { $_->{id} eq $id } @{ $plan->{groups} };
            if ($group) {
                _reject('invalid_field')
                  if $group->{kind} eq 'plain' && !$group->{field}{sortable};
                push @{ $plan->{orders} },
                  { group => $group, direction => $direction };
            }
            elsif ( $aggregate_columns{$id} ) {
                push @{ $plan->{orders} },
                  {
                    column    => $aggregate_columns{$id},
                    direction => $direction
                  };
            }
            else {
                _invalid();
            }
        }
        elsif ( $plan->{mode} eq 'detail' ) {
            my $field = $catalogue->{$id};
            _invalid()               unless $field && $field->{kind} ne 'many';
            _reject('invalid_field') unless $field->{sortable};
            push @{ $plan->{orders} }, { path => $id, direction => $direction };
        }
        else {
            _invalid();
        }
    }
    $plan->{orders} //= [];

    # QueryPolicy orders detail rows in SQL. Grouping sets are merged and
    # sorted here, so only plain group keys can carry a required direction.
    if ( $plan->{mode} eq 'grouped' ) {
        my %plain = map { $_->{path} => $_ }
          grep { $_->{kind} eq 'plain' } @{ $plan->{groups} };
        my @required;
        my $contract = $context->{engine}->domain->_contract_view // {};
        for my $entry ( @{ $contract->{required_order_by} // [] } ) {
            my $group = $plain{ $entry->[0] } or next;
            next if defined $group->{required_direction};
            $group->{required_direction} = $entry->[1];
            push @required, { group => $group, direction => $entry->[1] };
        }
        unshift @{ $plan->{orders} }, @required;
    }

    # Result-shape rules.
    # The grouping sets of the result, each a list of positions in group_by.
    # A rollup is every prefix, a cube every subset, and grouping_sets names
    # them. Caller ordering requires explicit subtotal placement.
    if ( exists $query->{grouping_sets} ) {
        my $sets = $query->{grouping_sets};
        my $count =
          $plan->{mode} eq 'grouped' ? scalar @{ $plan->{groups} } : 0;
        _invalid()
          unless $count
          && ref($sets) eq 'ARRAY'
          && @$sets
          && @$sets <= 2**$limits->{max_group_by};
        my ( %seen, %used, @checked );
        for my $set (@$sets) {
            my %members;
            _invalid() unless ref($set) eq 'ARRAY' && !grep {
                    !defined($_)
                  || ref($_)
                  || !/\A(?:0|[1-9][0-9]*)\z/
                  || $_ >= $count
                  || $members{$_}++
            } @$set;
            my @sorted = sort { $a <=> $b } map { 0 + $_ } @$set;
            _invalid() if $seen{ join ',', @sorted }++;
            $used{$_} = 1 for @sorted;
            push @checked, \@sorted;
        }
        _invalid() unless keys(%used) == $count;
        $plan->{grouping} = 'grouping_sets';
        $plan->{sets}     = \@checked;
    }
    _invalid()
      if 1 < grep { $_ } $plan->{rollup}, $plan->{cube},
      exists( $query->{grouping_sets} ) ? 1 : 0;
    if ( $plan->{rollup} || $plan->{cube} ) {
        _invalid() unless $plan->{mode} eq 'grouped';
        my $last = $#{ $plan->{groups} };
        $plan->{grouping} = $plan->{rollup} ? 'rollup' : 'cube';
        $plan->{sets} =
          $plan->{rollup}
          ? [ map { [ 0 .. $_ - 1 ] } reverse 0 .. $last + 1 ]
          : [
            map {
                my $mask = $_;
                [ grep { $mask & ( 1 << ( $last - $_ ) ) } 0 .. $last ]
            }
            sort {
                ( sprintf( '%b', $b ) =~ tr/1// )
                  <=> ( sprintf( '%b', $a ) =~ tr/1// )
                  || $b <=> $a
            } 0 .. 2**( $last + 1 ) - 1
          ];
    }
    _invalid()
      if $plan->{grouping} && @$orders && !exists $query->{subtotal_position};

    # A complete grid may carry cube totals; subtotal paths of a rollup or of
    # named sets do not form a grid.
    _invalid()
      if $plan->{complete}
      && ( $plan->{mode} ne 'grouped'
        || $plan->{offset}
        || ( $plan->{grouping} && $plan->{grouping} ne 'cube' ) );
    if ( exists( $query->{export} ) && defined( $query->{export} ) ) {
        my $export = $query->{export};
        _invalid()
          unless ref($export) eq 'HASH' && !grep { !/\A(?:all_rows|shape)\z/ }
          keys %$export;
        _invalid()
          unless JSON::PP::is_bool( $export->{all_rows} )
          && $export->{all_rows};
        my $shape = exists( $export->{shape} ) ? $export->{shape} : 'rows';
        _invalid() unless _string($shape) && $shape =~ /\A(?:rows|grid)\z/;
        if ( $shape eq 'grid' ) {
            my @measures =
              grep { $_->{role} eq 'aggregate' } @{ $plan->{columns} };
            _invalid()
              unless $plan->{mode} eq 'grouped'
              && @{ $plan->{groups} } == 2
              && @measures == 1
              && !$plan->{grouping}
              && @{ $plan->{columns} } == 3;
        }
        $plan->{export} = { shape => $shape };
    }
    if ( defined( my $path = $plan->{retarget} ) ) {
        _invalid() unless $plan->{mode} ne 'detail';
        _invalid() if grep {
            $_->{role} ne 'aggregate'
              && index( $_->{field} // '', "$path." ) != 0
              || defined( $_->{field} )
              && index( $_->{field}, "$path." ) != 0
        } @{ $plan->{columns} };
    }
    if ( exists $query->{subtotal_position} ) {
        _invalid()
          unless $plan->{grouping}
          && _string( $query->{subtotal_position} )
          && $query->{subtotal_position} =~ /\A(?:before|after)\z/;
        $plan->{subtotal_position} = $query->{subtotal_position};

        # Native one-axis subtotals put real NULL groups last; multiple axes
        # use NULL first. Only explicit placement changes the legacy order.
        $plan->{groups}[0]{native_order} = 1
          if @{ $plan->{groups} } == 1
          && $query->{subtotal_position} eq 'before';
        for my $group ( @{ $plan->{groups} } ) {
            my $order =
              $context->{engine}->domain->field_metadata( $group->{path} )
              ->{value_order};
            $group->{value_order} =
              [ map { defined($_) ? _wire( $_, $group->{type} ) : undef }
                  @$order ]
              if $query->{subtotal_position} eq 'before'
              && $group->{kind} eq 'plain'
              && ref($order) eq 'ARRAY'
              && @$order;
        }
    }
    $self->_pivot_plan( $context, $plan, $query->{pivot} )
      if exists $query->{pivot};
    return $plan;
}

# Pivot describes one selected grouping axis. Output rows are the ordinary
# summary of the other axes; cells are independent aggregates, never sums of
# aggregates (which would corrupt averages, distinct counts and percentages).
sub _pivot_plan ( $self, $context, $plan, $pivot ) {
    _invalid()
      unless ref($pivot) eq 'HASH'
      && !grep { !/\A(?:column|values|top|other|totals|value_order)\z/ }
      keys %$pivot;
    _invalid()
      unless $plan->{mode} eq 'grouped'
      && @{ $plan->{groups} } >= 2
      && !$plan->{complete};
    _invalid() if $plan->{export} && $plan->{export}{shape} ne 'rows';
    _invalid() unless _string( $pivot->{column} );
    my ($axis) = grep { $_->{id} eq $pivot->{column} } @{ $plan->{groups} };
    _invalid() unless $axis;
    _reject('invalid_field')
      unless $axis->{field}{selectable} && $axis->{field}{groupable};
    my @measures = grep { $_->{role} eq 'aggregate' } @{ $plan->{columns} };
    _invalid() unless @measures;
    _invalid()
      if grep { $_->{group} && $_->{group}{id} eq $axis->{id} }
      @{ $plan->{orders} };
    _invalid() if exists( $pivot->{values} ) && exists( $pivot->{top} );
    my %checked = ( axis => $axis, totals => 1, other => 0 );

    for my $flag (qw(totals other)) {
        next       unless exists $pivot->{$flag};
        _invalid() unless JSON::PP::is_bool( $pivot->{$flag} );
        $checked{$flag} = $pivot->{$flag} ? 1 : 0;
    }
    my $values = sub ( $list, $max ) {
        _invalid() unless ref($list) eq 'ARRAY' && @$list && @$list <= $max;
        my %seen;
        return [
            map {
                my $v =
                  defined($_)
                  ? _filter_value( { type => $axis->{type} }, $_ )
                  : undef;
                _invalid() if defined($v) && length("$v") > 1000;
                _invalid() if $seen{ _pivot_value_key( $axis, $v ) }++;
                $v;
            } @$list
        ];
    };
    $checked{values} =
      $values->( $pivot->{values}, $self->limits->{max_buckets} )
      if exists $pivot->{values};
    if ( exists $pivot->{top} ) {
        my $top = $pivot->{top};
        _invalid()
          unless ref($top) eq 'HASH' && !grep { !/\A(?:limit|measure|order)\z/ }
          keys %$top;
        _invalid()
          unless _integer( $top->{limit} )
          && $top->{limit} >= 1
          && $top->{limit} <= $self->limits->{max_buckets};
        _invalid()
          unless _string( $top->{measure} )
          && grep { $_->{id} eq $top->{measure} } @measures;
        my $order = $top->{order} // 'rank';
        _invalid() unless _string($order) && $order =~ /\A(?:rank|natural)\z/;
        $checked{top} = { %$top, order => $order };
    }
    _invalid() if $checked{other} && !$checked{values} && !$checked{top};
    my $declared = $context->{engine}->domain->field_metadata( $axis->{path} )
      ->{value_order};
    $axis->{value_order} = $values->( $pivot->{value_order}, 500 )
      if exists $pivot->{value_order};
    $axis->{value_order} //= $values->(
        [ map { defined($_) ? _wire( $_, $axis->{type} ) : undef } @$declared ],
        500
    ) if $axis->{kind} eq 'plain' && ref($declared) eq 'ARRAY' && @$declared;
    $axis->{native_order} = 1;
    $axis->{pivot_axis}   = 1;
    $plan->{pivot}        = \%checked;
}

# Copy a plan for a subset of its axes, preserving column identities while
# assigning compact internal group positions. Explicit sets are projected and
# deduplicated; rollup/cube sets are rebuilt over the row axes.
sub _axis_plan ( $plan, $kept ) {
    my @groups = map { +{ %{ $kept->[$_] }, index => $_ } } 0 .. $#$kept;
    $groups[0]{native_order} = 1
      if @groups == 1 && ( $plan->{subtotal_position} // '' ) eq 'before';
    my %groups = map { ( $_->{id} => $_ ) } @groups;
    my $out =
      { %$plan, groups => \@groups, row_format => 'arrays', orders => [] };
    $out->{joined_groups} //= $plan->{groups};
    delete @$out{qw(pivot sets)};
    $out->{columns} = [
        map {
            $_->{role} eq 'group'
              ? +{ %$_, group => $groups{ $_->{id} } }
              : +{%$_}
        }
        grep { $_->{role} ne 'group' || $groups{ $_->{id} } }
          @{ $plan->{columns} }
    ];
    $out->{selections} = [
        map {
            $_->{kind} eq 'group'
              ? +{ %$_, group => $groups{ $_->{group}{id} } }
              : $_
        }
        grep { $_->{kind} ne 'group' || $groups{ $_->{group}{id} } }
          @{ $plan->{selections} }
    ];
    $out->{orders} = [
        map { $_->{group} ? +{ %$_, group => $groups{ $_->{group}{id} } } : $_ }
        grep { !$_->{group} || $groups{ $_->{group}{id} } } @{ $plan->{orders} }
    ];
    if ( $plan->{sets} ) {
        if ( $plan->{grouping} eq 'rollup' ) {
            $out->{sets} =
              [ map { [ 0 .. $_ - 1 ] } reverse 0 .. scalar @groups ];
        }
        elsif ( $plan->{grouping} eq 'cube' ) {
            $out->{sets} = [
                map {
                    my $mask = $_;
                    [ grep { $mask & ( 1 << $_ ) } 0 .. $#groups ]
                } 0 .. 2**@groups - 1
            ];
        }
        else {
            my %position = map { ( $kept->[$_]{index} => $_ ) } 0 .. $#$kept;
            my %seen;
            $out->{sets} = [
                grep { !$seen{ join ',', @$_ }++ } map {
                    [ map { $position{$_} } grep { exists $position{$_} } @$_ ]
                } @{ $plan->{sets} }
            ];
        }
    }
    return $out;
}

sub _pivot_value_key ( $axis, $value ) {
    return 'null' unless defined $value;
    return Selecto::ExactMath->decimal_text($value)
      if $NUMERIC{ $axis->{type} };

    # SQL bindings and grouped wire values can spell the same timestamp
    # differently. Compare typed wire identity without changing either output.
    $value = _wire( $value, $axis->{type} ) if $TEMPORAL{ $axis->{type} };
    return $JSON->encode($value);
}

sub _execute_pivot ( $self, $handler, $engine, $plan ) {
    my $pivot    = $plan->{pivot};
    my $axis     = $pivot->{axis};
    my $row_plan = _axis_plan( $plan,
        [ grep { $_->{id} ne $axis->{id} } @{ $plan->{groups} } ] );
    my $axis_plan = _axis_plan( $plan, [$axis] );
    delete @$axis_plan{qw(sets grouping rollup cube export)};
    $axis_plan->{identified} = 1;
    @$axis_plan{qw(limit offset count orders)} =
      ( $self->limits->{max_groups}, 0, 'none', [] );
    my $axis_rows =
      $self->_execute_grouped( $handler, $engine, $axis_plan )->{merged};
    my @values;

    # Without values or a top, each observed key is a column: refuse too many
    # before any of them is sorted.
    _reject('result_limit_exceeded')
      if !$pivot->{values}
      && !$pivot->{top}
      && @$axis_rows + $pivot->{other} > $self->limits->{max_buckets};

    if ( $pivot->{values} ) {
        @values = @{ $pivot->{values} };
    }
    else {
        if ( my $top = $pivot->{top} ) {
            my ($measure) =
              grep { $_->{id} eq $top->{measure} } @{ $plan->{columns} };
            @$axis_rows = sort {

                # Top-N ties use natural key order, NULL last.
                my ( $x, $y ) = (
                    $a->{aggregates}{ $measure->{id} },
                    $b->{aggregates}{ $measure->{id} }
                );
                ( defined($y) <=> defined($x) )
                  || (
                       defined($x)
                    && defined($y)
                    ? _compare_value( $y, $x, $measure->{type} )
                    : 0
                  )
                  || _compare_key(
                    {
                        %$axis,
                        value_order => undef,
                        pivot_axis  => 0,
                        kind        => 'plain'
                    },
                    $a->{keys}[0],
                    $b->{keys}[0]
                  )
            } @$axis_rows;
            splice @$axis_rows, $top->{limit} if @$axis_rows > $top->{limit};
        }
        @values = map  { $_->{keys}[0] } @$axis_rows;
        @values = sort { _compare_key( $axis, $a, $b ) } @values
          unless $pivot->{top} && $pivot->{top}{order} eq 'rank';

        # Authored bucket layouts include empty columns.
        if (  !$pivot->{top}
            && $axis->{kind} eq 'bucket'
            && $axis->{bucket}{ranges} )
        {
            my %seen = map { ( $JSON->encode($_) => 1 ) } @values;
            push @values, map { $_->{label} }
              grep { !$seen{ $JSON->encode( $_->{label} ) } }
              @{ $axis->{bucket}{ranges} };
            @values = sort { _compare_key( $axis, $a, $b ) } @values;
        }
    }
    _reject('result_limit_exceeded')
      if @values + $pivot->{other} > $self->limits->{max_buckets};
    my @measures = grep { $_->{role} eq 'aggregate' } @{ $row_plan->{columns} };
    my @columns  = grep { $_->{role} eq 'group' } @{ $row_plan->{columns} };
    my %ids      = map  { ( $_->{id} => 1 ) } @columns;
    for my $i ( 0 .. @values - 1 + $pivot->{other} ) {
        my $other = $i == @values;
        my $value = $other ? undef   : $values[$i];
        my $label = $other ? 'Other' : defined($value) ? "$value" : '[NULL]';
        for my $m ( 0 .. $#measures ) {
            my $id = "__pivot_${i}_$m";
            $id .= '_' while $ids{$id}++;
            push @columns,
              {
                %{ $measures[$m] },
                id       => $id,
                label    => "$label · $measures[$m]{label}",
                nullable => 1,
                pivot    => {
                    column  => $axis->{id},
                    value   => $value,
                    other   => _bool($other),
                    measure => $measures[$m]{id}
                }
              };
        }
    }
    if ( $pivot->{totals} ) {
        for my $measure (@measures) {
            my $id = '__pivot_total_' . $measure->{id};
            $id .= '_' while $ids{$id}++;
            push @columns,
              {
                %$measure,
                id    => $id,
                label => "Total · $measure->{label}",
                pivot => {
                    column  => $axis->{id},
                    total   => JSON::PP::true,
                    measure => $measure->{id}
                }
              };
        }
    }

    # Bound the rendered shape before fetching per-value cells.
    my $row_handler = $handler;
    if ( ( $pivot->{values} || $pivot->{top} ) && !$pivot->{other} ) {
        $row_handler = bless {
            %$handler,
            explorer_cell =>
              { group => _group_entry($axis), values => \@values }
          },
          ref($handler);
    }
    $row_plan->{identified} = 1;
    my $page = $self->_execute_grouped( $row_handler, $engine, $row_plan );
    _reject('result_limit_exceeded')
      if @{ $page->{rows} } * @columns > $self->limits->{max_result_cells};
    my @lookups = map { {} } 0 .. @values - 1 + $pivot->{other};

   # One query for each set gives the cells of all columns: the database decides
   # which column a row belongs to, the first that has its value. It reads the
   # same rows as the page, so its groups have the same names.
    if ( @values && @measures && @{ $page->{merged} } ) {
        my $cell_plan = {
            %$row_plan,
            limit  => $self->limits->{max_groups},
            offset => 0,
            count  => 'none',
            cells  => { group => _group_entry($axis), values => \@values }
        };
        delete $cell_plan->{export};
        my $most = $self->limits->{max_groups} * ( @values + 1 ) + 1;
        my $cell_handler =
          bless { %$row_handler,
            max_limit => max( $row_handler->max_limit, $most ) },
          ref($row_handler);
        my $result =
          $self->_execute_grouped( $cell_handler, $engine, $cell_plan );
        for my $item ( @{ $result->{merged} } ) {
            next if $item->{cell} > $#lookups;
            $lookups[ $item->{cell} ]{ $item->{identity} } =
              $item->{aggregates};
        }
    }
    $plan->{columns} = \@columns;
    $plan->{groups}  = $row_plan->{groups};
    $page->{rows}    = [
        map {
            my $item   = $_;
            my @values = map { $item->{keys}[ $_->{group}{index} ] }
              grep { $_->{role} eq 'group' } @columns;
            for my $lookup (@lookups) {
                push @values,
                  map { ( $lookup->{ $item->{identity} } // {} )->{ $_->{id} } }
                  @measures;
            }
            push @values, map { $item->{aggregates}{ $_->{id} } } @measures
              if $pivot->{totals};
            $self->_shape_row( $plan, \@values );
        } @{ $page->{merged} }
    ];
    return $page;
}

sub _group_column ( $group, $plan ) {
    return {
        id    => $group->{id},
        label => $group->{kind} eq 'plain' ? $group->{field}{label}
        : $group->{id},
        role     => 'group',
        field    => $group->{path},
        type     => $group->{type},
        nullable => $plan->{rollup}
          || $plan->{cube}
          || $plan->{sets}
          || ( $group->{kind} ne 'bucket' && $group->{field}{nullable} ) ? 1
        : 0,
        ( $group->{kind} eq 'format' ? ( format => $group->{format} ) : () ),
        group => $group
    };
}

sub _collection_selection ( $self, $context, $entry ) {
    my $catalogue = $context->{catalogue}{by_path};
    _invalid() unless @$entry;
    my ( $association, @children, %ids );
    for my $child (@$entry) {
        my ( $path, $alias );
        if ( ref($child) eq 'HASH' ) {
            _invalid() if grep { !/\A(?:field|alias)\z/ } keys %$child;
            ( $path, $alias ) = @$child{qw(field alias)};
            _invalid()
              if exists( $child->{alias} )
              && !( _string($alias) && $alias =~ $ALIAS );
        }
        else {
            $path = $child;
        }
        _invalid() unless _string($path);
        my $field = $catalogue->{$path};
        _invalid() unless $field->{kind} eq 'many';
        _reject('invalid_field')
          unless Selecto::API::ColumnLimits::selectable( $field->{metadata} );
        _invalid() unless $field->{selectable};
        $association //= $field->{association};
        _invalid() unless $field->{association} eq $association;
        my $id = $alias // $path;
        _invalid() if $ids{$id}++;
        push @children, { id => $id, path => $path, type => $field->{type} };
    }
    return {
        kind        => 'collection',
        association => $association,
        children    => \@children
    };
}

sub _aggregate_selection ( $self, $context, $plan, $entry ) {
    my $catalogue = $context->{catalogue}{by_path};
    my $function  = $entry->{aggregate};
    _invalid() unless _string($function) && $AGGREGATES{$function};
    my @allowed = qw(aggregate field alias);
    push @allowed, 'ignore_nulls' if $function eq 'sum';
    push @allowed, 'buckets'      if $function eq 'bucket_count';
    my %allowed = map { ( $_ => 1 ) } @allowed;
    _invalid() if grep { !$allowed{$_} } keys %$entry;
    _invalid() unless _string( $entry->{alias} ) && $entry->{alias} =~ $ALIAS;
    my $alias = $entry->{alias};
    my $field;

    if ( exists $entry->{field} ) {
        _invalid() unless _string( $entry->{field} );
        $field = $catalogue->{ $entry->{field} };
        _invalid() if $field->{kind} eq 'many';
        _reject('invalid_field')
          unless Selecto::API::ColumnLimits::aggregatable( $field->{metadata},
            $function );
    }
    else {
        _invalid() unless $function eq 'count';
    }
    if ( $function eq 'bucket_count' ) {
        _invalid() unless $field;
        my $bucket = $self->_bucket_spec( $plan, $field, $entry->{buckets}, 0 );
        my @columns = map {
            {
                id        => "${alias}__bucket_" . ( $_ + 1 ),
                label     => $bucket->{ranges}[$_]{label},
                role      => 'aggregate',
                aggregate => 'bucket_count',
                field     => $field->{path},
                type      => 'integer',
                nullable  => 0,
                bucket    => $bucket->{ranges}[$_]{label}
            }
        } 0 .. $#{ $bucket->{ranges} };
        return {
            kind    => 'bucket_count',
            field   => $field,
            bucket  => $bucket,
            columns => \@columns
        };
    }
    if ($field) {
        _invalid() unless grep { $_ eq $function } @{ $field->{aggregates} };
    }
    my $auto = 0;
    if ( exists $entry->{ignore_nulls} ) {
        _invalid()
          unless _string( $entry->{ignore_nulls} )
          && $entry->{ignore_nulls} eq 'auto';
        $auto = 1;
    }
    my $type =
      $function =~ /\A(?:count|count_distinct|true_count|false_count)\z/
      ? 'integer'
      : $function =~ /\A(?:avg|true_percentage)\z/ ? 'decimal'
      :                                              $field->{type};
    my $nullable =
         $function =~ /\A(?:count|count_distinct|true_count|false_count)\z/
      || $auto ? 0 : 1;
    return {
        kind      => 'aggregate',
        aggregate => $function,
        field     => $field,
        auto      => $auto,
        columns   => [
            {
                id        => $alias,
                label     => $alias,
                role      => 'aggregate',
                aggregate => $function,
                ( $field ? ( field => $field->{path} ) : () ),
                type     => $type,
                nullable => $nullable
            }
        ]
    };
}

# A bucket spec (5.3), validated and resolved to ranges with literal bounds
# from the trusted clock in the request zone.
sub _bucket_spec ( $self, $plan, $field, $spec, $allow_step ) {
    my $limits = $self->limits;
    _invalid() unless ref($spec) eq 'HASH' && _string( $spec->{kind} );
    my $kind = $spec->{kind};
    _invalid()
      unless $kind =~ /\A(?:numeric|year|elapsed_days|relative_days)\z/;
    _invalid()
      unless $kind eq 'numeric'
      ? $NUMERIC{ $field->{type} }
      : $TEMPORAL{ $field->{type} };
    $self->_instant_use( $plan, $field ) unless $kind eq 'numeric';
    if ( exists $spec->{step} ) {
        _invalid()
          unless $allow_step && !exists( $spec->{ranges} ) && keys(%$spec) == 2;
        _invalid() unless $kind eq 'numeric' || $kind eq 'year';
        _invalid()
          unless _integer( $spec->{step} )
          && $spec->{step} >= 1
          && $spec->{step} <= 1_000_000_000;
        return { kind => $kind, step => 0 + $spec->{step} };
    }
    _invalid() if grep { !/\A(?:kind|ranges)\z/ } keys %$spec;
    my $ranges = $spec->{ranges};
    _invalid()
      unless ref($ranges) eq 'ARRAY'
      && @$ranges >= 1
      && @$ranges <= $limits->{max_buckets};
    my ( %labels, @resolved );
    for my $range (@$ranges) {
        _invalid()
          unless ref($range) eq 'HASH' && !grep { !/\A(?:min|max|label)\z/ }
          keys %$range;
        my ( $min, $max, $label ) = @$range{qw(min max label)};
        _invalid() unless defined($min) || defined($max);
        _invalid() if grep { defined($_) && !_json_integer($_) } $min, $max;
        _invalid() if defined($min) && defined($max) && $min > $max;
        _invalid()
          unless _string($label)
          && length($label) >= 1
          && length($label) <= 80
          && $label !~ /[\x00-\x1f\x7f-\x9f]/
          && $label ne 'Other'
          && !$labels{$label}++;
        push @resolved,
          {
            label => $label,
            min   => $min,
            max   => $max,
            where => $self->_range_bounds( $plan, $field, $kind, $min, $max )
          };
    }
    return { kind => $kind, ranges => \@resolved };
}

# [[operator, literal], ...] bounds for one inclusive range of a bucket kind.
sub _range_bounds ( $self, $plan, $field, $kind, $min, $max ) {
    if ( $kind eq 'numeric' ) {
        return [
            ( defined($min) ? ( [ 'gte', 0 + $min ] ) : () ),
            ( defined($max) ? ( [ 'lte', 0 + $max ] ) : () )
        ];
    }
    my ( $low, $high );  # day offsets or years, as inclusive bounds on the date
    my $instant = $field->{type} eq 'utc_datetime';
    my $day     = sub ($date) {
        $instant
          ? Selecto::DateShortcut->day_start_instant( $date, $plan->{zone} )
          : $date;
    };
    if ( $kind eq 'year' ) {
        my @bounds;
        push @bounds,
          $min <= 1 ? ()
          : $min > 9999
          ? ( [ 'gte', $day->('9999-12-31') ], [ 'lt', $day->('0001-01-01') ] )
          : ( [ 'gte', $day->( sprintf( '%04d-01-01', $min ) ) ] )
          if defined $min;
        push @bounds,
            $max >= 9999 ? ()
          : $max < 1     ? ( [ 'lt', $day->('0001-01-01') ] )
          : ( [ 'lt', $day->( sprintf( '%04d-01-01', $max + 1 ) ) ] )
          if defined $max;
        return @bounds ? \@bounds : [ [ 'gte', $day->('0001-01-01') ] ];
    }

    # elapsed_days: today - date in [min, max]; relative_days: date - today.
    my ( $from, $to ) =
      $kind eq 'elapsed_days'
      ? ( ( defined($max) ? -$max : undef ), ( defined($min) ? -$min : undef ) )
      : ( $min, $max );
    my @bounds;
    if ( defined $from ) {
        my $date = _offset_date( $plan->{today}, $from );
        push @bounds,
          !defined($date)
          ? (
            $from < 0
            ? ()
            : (
                [ 'gte', $day->('9999-12-31') ],
                [ 'lt',  $day->('0001-01-01') ]
            )
          )
          : ( [ 'gte', $day->($date) ] );
    }
    if ( defined $to ) {
        my $date = _offset_date( $plan->{today}, $to + 1 );
        push @bounds,
          !defined($date)
          ? ( $to > 0 ? () : ( [ 'lt', $day->('0001-01-01') ] ) )
          : ( [ 'lt', $day->($date) ] );
    }
    return @bounds ? \@bounds : [ [ 'gte', $day->('0001-01-01') ] ];
}

sub _offset_date ( $today, $days ) {
    return undef if abs($days) > 3_000_000;
    my ( $y, $m, $d ) = split /-/, $today;
    my $date =
      DateTime->new( year => $y, month => $m, day => $d, time_zone => 'UTC' )
      ->add( days => $days );
    return undef if $date->year < 1 || $date->year > 9999;
    return $date->ymd('-');
}

# An instant converted to a non-UTC zone needs supports.timezones "iana".
sub _instant_use ( $self, $plan, $field ) {
    _reject('operation_unsupported')
      if $field->{type} eq 'utc_datetime'
      && $plan->{utc_host}
      && $plan->{zone} ne 'UTC';
}

sub _filter_node ( $self, $context, $plan, $node, $depth, $leaves ) {
    _invalid() unless ref($node) eq 'HASH';
    _invalid() if ( $node->{op} // '' ) eq 'exists';
    if ( _is_group($node) ) {
        _invalid() if keys(%$node) != 1;
        my ($conjunction) = keys %$node;
        my $members = $node->{$conjunction};
        _invalid() unless ref($members) eq 'ARRAY' && @$members;
        _invalid() if $depth + 1 > $self->limits->{max_filter_depth};
        my @translated = map {
            $self->_filter_node( $context, $plan, $_, $depth + 1, $leaves )
        } @$members;
        return @translated == 1
          ? $translated[0]
          : { $conjunction => \@translated };
    }
    _invalid() if ++$$leaves > $self->limits->{max_filters};
    my $catalogue = $context->{catalogue}{by_path};
    _invalid() unless _string( $node->{field} ) && _string( $node->{op} );
    my $field = $catalogue->{ $node->{field} };
    _reject('invalid_field') unless $field->{filterable};
    my $op = $node->{op};
    _invalid()
      unless Selecto::API::ColumnLimits::comparable( $field->{metadata}, $op );

    if ( exists $node->{format} ) {
        _invalid() if grep { !/\A(?:field|format|op|value)\z/ } keys %$node;
        _invalid()
          unless _string( $node->{format} )
          && $GROUP_FORMAT{ $node->{format} }
          && $TEMPORAL{ $field->{type} };
        $self->_instant_use( $plan, $field );
        if ( $op eq 'is_null' ) {
            _invalid() if exists $node->{value};
            return {
                field  => $field->{path},
                format => $node->{format},
                op     => 'is_null'
            };
        }
        _invalid() unless $op eq 'eq' && _string( $node->{value} );
        return {
            field  => $field->{path},
            format => $node->{format},
            op     => 'eq',
            value  => $node->{value}
        };
    }
    _invalid() if grep     { !/\A(?:field|op|value|end)\z/ } keys %$node;
    _invalid() unless grep { $_ eq $op } @{ $field->{operators} };
    my %leaf = ( field => $field->{path}, op => $op );
    if ( $op eq 'is_null' || $op eq 'not_null' ) {
        _invalid() if exists( $node->{value} ) || exists( $node->{end} );
    }
    elsif ( $op eq 'in' || $op eq 'not_in' ) {
        _invalid() if exists $node->{end};
        my $values = $node->{value};
        _invalid()
          unless ref($values) eq 'ARRAY'
          && @$values >= 1
          && @$values <= $self->limits->{max_filter_values};
        $leaf{value} = [ map { _filter_value( $field, $_ ) } @$values ];
    }
    elsif ( $op eq 'between' ) {
        _invalid() unless exists( $node->{value} ) && exists( $node->{end} );
        $leaf{value} = _filter_value( $field, $node->{value} );
        $leaf{end}   = _filter_value( $field, $node->{end} );
    }
    elsif ( $TEXT_OP{$op} ) {
        _invalid() if exists $node->{end};
        _invalid() unless _string( $node->{value} );
        $leaf{value} = $node->{value};
    }
    elsif ( $op eq 'date_shortcut' ) {
        _invalid() if exists $node->{end};
        _invalid() unless Selecto::DateShortcut->valid( $node->{value} );
        $self->_instant_use( $plan, $field );
        $leaf{value} = $node->{value};
    }
    else {
        _invalid() if exists $node->{end};
        $leaf{value} = _filter_value( $field, $node->{value} );
    }
    return \%leaf;
}

# A JSON scalar of the field's type, as the handler binds it.
sub _filter_value ( $field, $value ) {
    my $type = $field->{type};
    if ( $type eq 'boolean' ) {
        _invalid() unless JSON::PP::is_bool($value);
        return $value ? JSON::PP::true : JSON::PP::false;
    }
    _invalid() if !defined($value) || ref($value);
    if ( $type eq 'integer' ) {
        _invalid() unless _json_integer($value);
        return 0 + $value;
    }
    if ( $type eq 'decimal' ) {
        return "$value"
          if _string($value) && $value =~ /\A-?[0-9]{1,30}(?:\.[0-9]{1,30})?\z/;
        _invalid() if _string($value);
        return 0 + $value;
    }
    _invalid() unless _string($value);
    if ( $type eq 'date' ) {
        _invalid() unless Selecto::DateShortcut->valid_date($value);
        return "$value";
    }
    if ( $type eq 'naive_datetime' ) {
        my ( $date, $time ) = $value =~
          /\A(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2}:\d{2})(?:\.\d{1,9})?\z/;
        _invalid()
          unless defined($date) && Selecto::DateShortcut->valid_date($date);
        my ( $hour, $minute, $second ) = split /:/, $time;
        _invalid() if $hour > 23 || $minute > 59 || $second > 59;
        return "$date $time";
    }
    if ( $type eq 'utc_datetime' ) {
        my $epoch = _instant_epoch($value);
        _invalid() unless defined $epoch;
        return DateTime->from_epoch( epoch => $epoch )
          ->strftime('%Y-%m-%dT%H:%M:%SZ');
    }
    return "$value";
}

# ---- execution ----

sub _handler ( $self, $plan ) {
    my $limits = $self->limits;
    my $rows   = max(
        $limits->{max_limit},
        $limits->{max_groups} + 1,
        $limits->{max_count_rows} + 1,
        $limits->{max_export_rows} + 1, 10_000
    );
    my $engine_limits = $self->engine_limits->tightened(
        max_collection_rows => 0 + $self->collection_limit );
    return Selecto::API::EngineHandler->new(
        filter_groups        => 1,
        aggregate_selections => 1,
        explorer_extensions  => 1,
        _host_fields         => 1,
        explorer_retarget    => $plan->{retarget},
        today                => $plan->{today},
        explorer_timezone    => $plan->{zone},
        limits               => $engine_limits,
        max_filters          => $limits->{max_filters},
        max_filter_values    => $limits->{max_filter_values},
        max_filter_depth     => $limits->{max_filter_depth},
        max_orders           => $limits->{max_orders} + 1,
        max_fields           => $limits->{max_select} * $limits->{max_buckets} +
          $limits->{max_group_by} + 1,
        max_limit     => $rows,
        default_limit => 1,
        max_offset    => $limits->{max_offset},
    );
}

sub _base_body ( $self, $plan, $extra_filters = [] ) {
    my @filters = ( @{ $plan->{filters} }, @$extra_filters );
    return (
        timezone => $plan->{zone},
        (
            exists( $plan->{as_of} )
            ? (
                as_of    => $plan->{as_of_date} // $plan->{as_of},
                timezone => $plan->{zone}
              )
            : ()
        ),
        ( @filters               ? ( filters  => \@filters )         : () ),
        ( @{ $plan->{segments} } ? ( segments => $plan->{segments} ) : () ),
        (
            keys( %{ $plan->{parameters} } )
              || @{ $plan->{segments} } ? ( parameters => $plan->{parameters} )
            : ()
        ),
    );
}

sub _execute ( $self, $context, $plan ) {
    local $Selecto::Telemetry::SCOPE = $Selecto::Telemetry::SCOPE;
    if ( $plan->{pivot} && Selecto::Telemetry->current_span ) {
        $Selecto::Telemetry::SCOPE =
          { %{ $Selecto::Telemetry::SCOPE // {} }, shape_override => 'pivot' };
        Selecto::Telemetry->validated_shape('pivot');
    }
    my $handler = $self->_handler($plan);
    my $engine  = $context->{engine};
    $self->_resolve_instant_steps( $handler, $engine, $plan );
    return $self->_execute_pivot( $handler, $engine, $plan ) if $plan->{pivot};
    return $self->_execute_grouped( $handler, $engine, $plan )
      if $plan->{mode} eq 'grouped';
    return $self->_execute_summary( $handler, $engine, $plan )
      if $plan->{mode} eq 'summary';
    return $self->_execute_detail( $handler, $engine, $plan );
}

sub _execute_detail ( $self, $handler, $engine, $plan ) {
    my $key = $engine->domain->primary_key;
    my ( @select, $index );
    for my $selection ( @{ $plan->{selections} } ) {
        $index++;
        if ( $selection->{kind} eq 'collection' ) {
            my $child = 0;
            push @select, [
                map {
                    {
                        field => $_->{path},
                        alias => 'k' . $child++,
                        (
                            $_->{type} eq 'utc_datetime'
                            ? ( format => 'iso8601' )
                            : ()
                        )
                    }
                } @{ $selection->{children} }
            ];
        }
        else {
            push @select,
              {
                field => $selection->{path},
                alias => "c$index",
                (
                    defined( $selection->{format} )
                    ? ( format => $selection->{format} )
                    : $plan->{columns}[ $index - 1 ]{type} eq 'utc_datetime'
                    ? ( format => 'iso8601' )
                    : ()
                )
              };
        }
    }
    my @orders = map { { field => $_->{path}, direction => $_->{direction} } }
      @{ $plan->{orders} };
    push @orders, { field => $key, direction => 'asc' }
      if defined($key) && !ref($key) && !grep { $_->{field} eq $key } @orders;
    my $export = $plan->{export};
    my $limit = $export ? $self->limits->{max_export_rows} + 1 : $plan->{limit};
    my $total;
    if ( $plan->{count} eq 'exact' && !$export ) {
        my $budget  = $self->limits->{max_count_rows};
        my $counted = $handler->query(
            $engine,
            {
                select => [ { field => $key, alias => 'k' } ],
                $self->_base_body($plan), limit => $budget + 1
            },
            _joined => [
                map { $_->{path} } (
                    grep { $_->{kind} ne 'collection' } @{ $plan->{selections} }
                ),
                @{ $plan->{orders} }
            ]
        );
        _reject('count_unavailable') if @{ $counted->{rows} } > $budget;
        $total = scalar @{ $counted->{rows} };
    }

    # A zero page still validates the query without reading rows.
    my $result = $handler->query(
        $engine,
        {
            select => \@select,
            $self->_base_body($plan),
            order_by => \@orders,
            limit    => $limit,
            ( $export ? () : ( offset => $plan->{offset} ) )
        }
    );
    _reject('export_limit_exceeded')
      if $export && @{ $result->{rows} } > $self->limits->{max_export_rows};
    my @rows = map { $self->_detail_row( $plan, $_ ) } @{ $result->{rows} };
    my %subtables = map {
        (
            $_->{id} => {
                columns  => [ map { $_->{id} } @{ $_->{children} } ],
                limit    => 0 + $self->collection_limit,
                complete => JSON::PP::true
            }
        )
    } grep { $_->{type} eq 'collection' } @{ $plan->{columns} };
    return {
        rows        => \@rows,
        has_more    => !$export && $result->{has_more} ? 1 : 0,
        subtables   => \%subtables,
        total_count => $total
    };
}

sub _detail_row ( $self, $plan, $raw ) {
    my @values;
    for my $index ( 0 .. $#{ $plan->{columns} } ) {
        my $column = $plan->{columns}[$index];
        my $value  = $raw->[$index];
        if ( $column->{type} eq 'collection' ) {
            my @children = map {
                my $child = $_;
                my @cells =
                  map { _wire( $child->[$_], $column->{children}[$_]{type} ) }
                  0 .. $#{ $column->{children} };
                $plan->{row_format} eq 'objects'
                  ? +{ map { ( $column->{children}[$_]{id} => $cells[$_] ) }
                      0 .. $#cells }
                  : \@cells;
            } @{ $value // [] };
            push @values, \@children;
        }
        else {
            push @values, _wire( $value, $column->{type}, $plan->{zone} );
        }
    }
    return $self->_shape_row( $plan, \@values );
}

sub _shape_row ( $self, $plan, $values ) {
    return $values unless $plan->{row_format} eq 'objects';
    return +{ map { ( $plan->{columns}[$_]{id} => $values->[$_] ) }
          0 .. $#{ $plan->{columns} } };
}

# Handler aggregate entries for the plan's aggregate selections, in column
# order, with their column ids.
sub _aggregate_entries ( $self, $plan ) {
    my @entries;
    my $index = 0;
    for my $selection (
        grep { $_->{kind} eq 'aggregate' || $_->{kind} eq 'bucket_count' }
        @{ $plan->{selections} } )
    {
        if ( $selection->{kind} eq 'bucket_count' ) {
            for my $range_index ( 0 .. $#{ $selection->{bucket}{ranges} } ) {
                my $range = $selection->{bucket}{ranges}[$range_index];
                push @entries,
                  [
                    $selection->{columns}[$range_index],
                    {
                        aggregate => 'count_where',
                        field     => $selection->{field}{path},
                        alias     => 'a' . $index++,
                        where     => $range->{where}
                    }
                  ];
            }
            next;
        }
        push @entries,
          [
            $selection->{columns}[0],
            {
                aggregate => $selection->{aggregate},
                (
                    $selection->{field}
                    ? ( field => $selection->{field}{path} )
                    : ()
                ),
                ( $selection->{auto} ? ( ignore_nulls => 'auto' ) : () ),
                alias => 'a' . $index++
            }
          ];
    }
    return \@entries;
}

sub _execute_summary ( $self, $handler, $engine, $plan ) {
    my $entries = $self->_aggregate_entries($plan);
    my $result  = $handler->query(
        $engine,
        {
            select => [ map { $_->[1] } @$entries ],
            $self->_base_body($plan), limit => 1
        }
    );
    my $raw    = $result->{rows}[0] // [];
    my %values = map {
        ( $entries->[$_][0]{id} =>
              _wire( $raw->[$_], $entries->[$_][0]{type} ) )
    } 0 .. $#$entries;
    my @all = (
        $self->_shape_row(
            $plan, [ map { $values{ $_->{id} } } @{ $plan->{columns} } ]
        )
    );
    my @rows = $plan->{export} ? @all : grep { defined }
      @all[ $plan->{offset} .. $plan->{offset} + $plan->{limit} - 1 ];
    return {
        rows     => \@rows,
        has_more => !$plan->{export}
          && @all > $plan->{offset} + $plan->{limit} ? 1 : 0,
        total_count => $plan->{count} eq 'exact' ? 1 : undef
    };
}

# Year steps over instants become ranges, one per non-empty step: the
# distinct years (in the request zone) of the matching rows, at most 9999,
# give the step starts, so a wide sparse span costs nothing.
sub _resolve_instant_steps ( $self, $handler, $engine, $plan ) {
    for my $group (
        grep {
                 $_->{kind} eq 'bucket'
              && $_->{bucket}{step}
              && $_->{bucket}{kind} eq 'year'
              && $_->{field}{type} eq 'utc_datetime'
        } @{ $plan->{groups} }
      )
    {
        my $path   = $group->{field}{path};
        my $result = $handler->query(
            $engine,
            {
                select   => [ { group => 'y' } ],
                group_by =>
                  [ { field => $path, alias => 'y', format => 'year' } ],
                $self->_base_body($plan), limit => 10_000
            }
        );
        my $step = $group->{bucket}{step};
        my %starts;
        for my $row ( @{ $result->{rows} } ) {
            next unless defined( $row->[0] ) && $row->[0] =~ /\A[0-9]{1,4}\z/;
            $starts{ _floor_div( 0 + $row->[0], $step ) * $step } = 1;
        }
        _reject('result_limit_exceeded')
          if keys(%starts) > $self->limits->{max_groups};
        my @ranges = map {
            {
                label => $_ . '-' . ( $_ + $step - 1 ),
                start => $_,
                where => $self->_range_bounds(
                    $plan, $group->{field}, 'year', $_, $_ + $step - 1
                )
            }
        } sort { $a <=> $b } keys %starts;
        @ranges = (
            {
                label => 'Other',
                start => 0,
                where => [ [ 'lt', '0001-01-01T00:00:00Z' ] ]
            }
        ) unless @ranges;
        $group->{bucket} = {
            kind          => 'year',
            step          => $step,
            ranges        => \@ranges,
            instant_steps => 1
        };
    }
}

sub _group_entry ($group) {
    return $group->{path}
      if $group->{kind} eq 'plain' && $group->{type} ne 'utc_datetime';
    return {
        field  => $group->{path},
        alias  => 'g' . $group->{index},
        format => 'iso8601'
      }
      if $group->{kind} eq 'plain';
    return {
        field  => $group->{path},
        alias  => 'g' . $group->{index},
        format => $group->{format}
      }
      if $group->{kind} eq 'format';
    my $bucket = $group->{bucket};
    return {
        field => $group->{path},
        alias => 'g' . $group->{index},
        step  => $bucket->{step},
        kind  => $bucket->{kind}
      }
      if $bucket->{step} && !$bucket->{ranges};
    return {
        field  => $group->{path},
        alias  => 'g' . $group->{index},
        ranges => [
            map { { where => $_->{where}, label => $_->{label} } }
              @{ $bucket->{ranges} }
        ]
    };
}

sub _execute_grouped ( $self, $handler, $engine, $plan ) {
    my @groups  = @{ $plan->{groups} };
    my $entries = $self->_aggregate_entries($plan);
    my $columns = $plan->{cells};

    # A pivot counts the groups of each of its columns, and of the other rows.
    my $max_groups = $self->limits->{max_groups} *
      ( $columns ? @{ $columns->{values} } + 1 : 1 );

  # One plain grouped query per grouping set, merged here, so every adapter
  # answers rollups, cubes and named sets alike.
  # Every set totals the same rows, so each query keeps the joins of all groups,
  # also of those that a pivot has set aside.
    my @joined =
      map { $_->{path} } @{ $plan->{joined_groups} // $plan->{groups} };
    my @sets = $plan->{sets} ? @{ $plan->{sets} } : ( [ 0 .. $#groups ] );

   # A column's collation may take several spellings of a text as equal, and a
   # query shows any of them. Here a group shows the least one, by its bytes, in
   # each query, and groups are matched by it. Pages need it for their order.
    my $identified = $plan->{identified} || $plan->{paged} || @sets > 1;
    my $padded     = $engine->adapter->name eq 'postgresql';
    my @merged;
    for my $set (@sets) {
        my $level    = scalar @$set;
        my @present  = @groups[@$set];
        my %position = map { ( $set->[$_] => $_ ) } 0 .. $#$set;
        my @spelled  = grep {
                 $identified
              && $groups[$_]{kind} eq 'plain'
              && $groups[$_]{type} eq 'string'
        } @$set;
        my @select = (
            (
                map {
                    $_->{kind} eq 'plain' && $_->{type} ne 'utc_datetime'
                      ? { field => $_->{path}, alias => 'g' . $_->{index} }
                      : { group => 'g' . $_->{index} }
                } @present
            ),
            map { $_->[1] } @$entries
        );
        my $rows;
        if ( !@select ) {
            $rows = [ [] ];
        }
        else {
            my $result = $handler->query(
                $engine,
                {
                    select => \@select,
                    $self->_base_body($plan),
                    (
                        @present
                        ? ( group_by => [ map { _group_entry($_) } @present ] )
                        : ()
                    ),
                    limit => $max_groups + 1
                },
                _joined  => \@joined,
                _spelled => [ map { $groups[$_]{path} } @spelled ],
                ( $columns ? ( _cells => $columns ) : () )
            );
            $rows = $result->{rows};
        }
        _reject('result_limit_exceeded') if @merged + @$rows > $max_groups;
        for my $raw (@$rows) {
            my @keys = map {
                exists( $position{$_} )
                  ? _wire( $raw->[ $position{$_} ],
                    $groups[$_]{type}, $plan->{zone} )
                  : undef
            } 0 .. $#groups;
            my %aggregates = map {
                ( $entries->[$_][0]{id} =>
                      _wire( $raw->[ $level + $_ ], $entries->[$_][0]{type} ) )
            } 0 .. $#$entries;
            my @names    = @$raw[ $level + @$entries .. $#$raw ];
            my @identity = @keys[@$set];
            for my $i ( 0 .. $#spelled ) {
                my $at = $spelled[$i];
                next unless defined $keys[$at];
                $identity[ $position{$at} ] = $names[$i];

                # PostgreSQL drops the padding of a CHAR when it casts it.
                $keys[$at] = $names[$i]
                  unless $padded && $keys[$at] =~ /\A\Q$names[$i]\E +\z/;
            }
            push @merged,
              {
                level      => $level,
                set        => $set,
                present    => \%position,
                identity   => $JSON->encode( [ $set, \@identity ] ),
                cell       => $columns ? 0 + $names[-1] : 0,
                keys       => \@keys,
                aggregates => \%aggregates
              };
        }
    }
    return $self->_execute_grouped( $handler, $engine,
        { %$plan, identified => 1 } )
      if !$identified
      && !$plan->{complete}
      && !$plan->{export}
      && @merged > $plan->{limit}
      && grep { $_->{kind} eq 'plain' && $_->{type} eq 'string' } @groups;
    my $total = grep { $_->{level} == @groups } @merged;
    if ( $plan->{count} eq 'exact' && !$plan->{export} ) {
        _reject('count_unavailable')
          if $total > $self->limits->{max_count_rows};
    }
    my $compare = sub ( $a, $b ) {
        my $c = 0;
        if (   $plan->{grouping}
            && @groups == 1
            && exists $plan->{subtotal_position} )
        {
            $c = $a->{level} <=> $b->{level};
            $c = -$c if $plan->{subtotal_position} eq 'after';
            return $c if $c;
        }
        if ( !$plan->{grouping} || exists $plan->{subtotal_position} ) {
            for my $order ( @{ $plan->{orders} } ) {
                if ( my $group = $order->{group} ) {
                    my $i = $group->{index};
                    $c = _compare_group( $group, $a->{keys}[$i], $b->{keys}[$i],
                        $order->{direction} );
                    return $c if $c;
                    next;
                }
                $c = _compare_value(
                    $a->{aggregates}{ $order->{column}{id} },
                    $b->{aggregates}{ $order->{column}{id} },
                    $order->{column}{type}
                );
                if ($c) { $c = -$c if $order->{direction} eq 'desc'; return $c }
            }
        }
        for my $group (@groups) {
            my $i = $group->{index};
            my ( $ra, $rb ) = (
                exists( $a->{present}{$i} ) ? 0 : 1,
                exists( $b->{present}{$i} ) ? 0 : 1
            );
            $c = (
                ( $plan->{subtotal_position} // 'after' ) eq 'before'
                ? $rb <=> $ra
                : $ra <=> $rb
              )
              || (
                $ra ? 0
                : _compare_group(
                    $group,         $a->{keys}[$i],
                    $b->{keys}[$i], $group->{required_direction} // 'asc'
                )
              );
            return $c if $c;
        }
        return 0;
    };
    @merged = sort { $compare->( $a, $b ) } @merged;
    my $cells = @merged * @{ $plan->{columns} };
    my @page;
    my $has_more = 0;
    if ( $plan->{export} ) {
        @page = @merged;
        _reject('export_limit_exceeded')
          if @page > $self->limits->{max_export_rows}
          && $plan->{export}{shape} eq 'rows';
    }
    elsif ( $plan->{complete} ) {
        _reject('result_limit_exceeded')
          if @merged > $plan->{limit}
          || $cells > $self->limits->{max_result_cells};
        @page = @merged;
    }
    else {
        @page = grep { defined }
          @merged[ $plan->{offset} .. $plan->{offset} + $plan->{limit} - 1 ];
        $has_more = @merged > $plan->{offset} + $plan->{limit} ? 1 : 0;
    }
    my @rows = map {
        my $item = $_;
        $self->_shape_row(
            $plan,
            [
                map {
                        $_->{role} eq 'group'
                      ? $item->{keys}[ $_->{group}{index} ]
                      : $item->{aggregates}{ $_->{id} }
                } @{ $plan->{columns} }
            ]
        );
    } @page;
    my @row_meta = map { _row_meta( $plan, $_ ) } @page;
    return {
        rows        => \@rows,
        has_more    => $has_more,
        row_meta    => \@row_meta,
        merged      => \@page,
        total_count => $plan->{count} eq 'exact' ? $total : undef
    };
}

sub _row_meta ( $plan, $item ) {
    my @groups = @{ $plan->{groups} };
    my $level  = $item->{level};
    return {
        level => 0,
        kind  => 'total',
        (
                 $plan->{grouping}
              && $plan->{grouping} ne 'rollup' ? ( groups => [] ) : ()
        ),
        drilldown => undef
      }
      if $level == 0;
    my $kind    = $level == @groups ? 'detail' : 'subtotal';
    my @present = @groups[ @{ $item->{set} } ];

    # A cube or a named set may keep a later group and drop an earlier one, so
    # its rows say which groups they hold.
    my @held =
      $plan->{grouping} && $plan->{grouping} ne 'rollup'
      ? ( groups => [ map { $_->{id} } @present ] )
      : ();
    my $drilldown;
    unless ( grep { $_->{kind} eq 'bucket' } @present ) {
        $drilldown = {
            column  => $present[-1]{id},
            filters => [
                map {
                    my $value = $item->{keys}[ $_->{index} ];
                    {
                        field => $_->{path},
                        (
                            $_->{kind} eq 'format' ? ( format => $_->{format} )
                            : ()
                        ),
                        (
                            defined($value)
                            ? (
                                op    => 'eq',
                                value => _copy_scalar( $value, $_->{type} )
                              )
                            : ( op => 'is_null' )
                        )
                    };
                } @present
            ]
        };
    }
    return { level => $level, kind => $kind, @held, drilldown => $drilldown };
}

sub _compare_group ( $group, $x, $y, $direction ) {
    if ( ( !defined($x) || !defined($y) )
        && $direction =~ /_nulls_(first|last)\z/ )
    {
        my $c = defined($x) <=> defined($y);
        return $1 eq 'first' ? $c : -$c;
    }
    my $c = _compare_key( $group, $x, $y );
    return $direction =~ /\Adesc/ ? -$c : $c;
}

# Grouped keys order by type: nulls first, numbers numerically, text by code
# point, booleans false first; bucket labels by range position (steps by
# their start), Other last.
sub _compare_key ( $group, $x, $y ) {
    if ( $group->{native_order} || $group->{value_order} ) {
        return defined($x) ? -1 : defined($y) ? 1 : 0
          unless defined($x) && defined($y);
        if ( my $values = $group->{value_order} ) {
            my $i = 0;
            my %rank =
              map { ( _pivot_value_key( $group, $_ ) => $i++ ) } @$values;
            my $c = ( $rank{ _pivot_value_key( $group, $x ) } // $i )
              <=> ( $rank{ _pivot_value_key( $group, $y ) } // $i );
            return $c if $c;
            return
                !length("$x") <=> !length("$y")
              || fc("$x")     cmp fc("$y")
              || "$x"         cmp "$y"
              if $group->{pivot_axis};
            return "$x" cmp "$y";
        }
    }
    if (   $group->{pivot_axis}
        && $group->{kind} eq 'plain'
        && $group->{type} eq 'string' )
    {
        return
            !length("$x") <=> !length("$y")
          || fc("$x")     cmp fc("$y")
          || "$x"         cmp "$y";
    }
    return _compare_value( $x, $y, $group->{type} )
      unless $group->{kind} eq 'bucket';
    return _bucket_rank( $group, $x ) <=> _bucket_rank( $group, $y );
}

sub _bucket_rank ( $group, $label ) {
    return 9**99 if !defined($label) || $label eq 'Other';
    my $bucket = $group->{bucket};
    if ( $bucket->{ranges} ) {
        for my $index ( 0 .. $#{ $bucket->{ranges} } ) {
            return $bucket->{instant_steps}
              ? $bucket->{ranges}[$index]{start}
              : $index
              if $bucket->{ranges}[$index]{label} eq $label;
        }
        return 9**98;
    }
    my ($start) = $label =~ /\A(-?[0-9]+)-/;
    return defined($start) ? 0 + $start : 9**98;
}

sub _compare_value ( $x, $y, $type ) {
    return defined($x) ? 1 : defined($y) ? -1 : 0
      unless defined($x) && defined($y);
    return ( $x ? 1 : 0 ) <=> ( $y ? 1 : 0 ) if $type eq 'boolean';
    if ( $NUMERIC{$type} ) {
        return Selecto::ExactMath::run(
            sub { Math::BigFloat->new("$x")->bcmp( Math::BigFloat->new("$y") ) }
        );
    }
    return "$x" cmp "$y";
}

# ---- export ----

# The accepted export run inside the host's export_guard.
sub _guarded_export ( $self, $context, $plan, $format, $request ) {
    my $run = sub {
        my $response = eval {
            $self->_export_response(
                $plan,
                $self->_execute( $context, $plan ),
                $format,
                $self->engine_limits->intersect( $context->{engine}->limits ),
                $context,
                $request
            );
        };
        return $response // $self->_error_response( $@, $request );
    };
    my $response = $self->export_guard->( $format, $run );
    _reject('export_busy')
      unless ref($response) eq 'HASH' && defined $response->{status};
    return $response;
}

sub _export_response (
    $self, $plan, $result, $format,
    $limits  = undef,
    $context = undef,
    $request = undef
  )
{
    $limits =
      $self->engine_limits->intersect( $limits // $self->engine_limits );
    my ( %meta, %publication );
    my $base_nodes = 3;
    if ( $format eq 'json' ) {
        my $body_in = ref($request) eq 'HASH' ? $request->{body} : undef;
        %meta = (
            (
                ref($body_in) eq 'HASH' && exists( $body_in->{request_id} )
                ? ( request_id => $body_in->{request_id} )
                : ()
            ),
            timezone => $plan->{zone},
            map { exists( $plan->{$_} ) ? ( $_ => $plan->{$_} ) : () }
              qw(as_of as_of_date)
        );
        %publication = (
            format         => 'selecto.explorer-query-result',
            format_version => 1,
            (
                ref($context) eq 'HASH' && blessed( $context->{engine} )
                ? ( domain =>
                      { fingerprint => _fingerprint( $context->{engine} ) } )
                : ()
            ),
            (
                ref($context) eq 'HASH' && ref( $context->{features} ) eq 'HASH'
                ? ( features => { revision => $context->{features}{revision} } )
                : ()
            ),
        );

       # Root, ok, data, columns, rows, format and format_version (7), plus
       # domain/{fingerprint} (+2), features/{revision} (+2) and meta (+1+keys).
        $base_nodes =
          7 + ( exists $publication{domain} ? 2 : 0 ) +
          ( exists $publication{features} ? 2                        : 0 ) +
          ( keys(%meta)                   ? 1 + scalar( keys %meta ) : 0 );
    }
    my ( $columns, $rows ) =
      ( [ map { $_->{id} } @{ $plan->{columns} } ], $result->{rows} );
    if ( $plan->{export}{shape} eq 'grid' ) {
        ( $columns, $rows ) =
          $self->_grid( $plan, $result, $limits, $format, $base_nodes );
    }
    else {
        $self->_admit_export_dimensions( scalar(@$rows), scalar(@$columns),
            $limits, $format, 0, $base_nodes );
        $rows =
          [ map { ref($_) eq 'HASH' ? [ my @r = @$_{@$columns} ] : $_ }
              @$rows ];
    }
    my $specification = Selecto::API::ResultFormatter->specification($format);
    my $body;
    if ( $format eq 'json' ) {
        my $envelope = {
            data => {
                %publication,
                columns => $columns,
                rows    => _numify_rows( $plan, $rows, $columns )
            },
            ok => JSON::PP::true,
            ( keys(%meta) ? ( meta => \%meta ) : () )
        };
        Selecto::API::ResponsePolicy->check_json( $envelope, $limits );
        $body = Selecto::API::canonical_json($envelope);
        $limits->check_bytes( 'max_response_bytes', $body,
            'api_result_limit_exceeded', 'encoded export bytes' );
    }
    else {
        $body = Selecto::API::ResultFormatter->encode_result(
            $format,
            {
                columns => $columns,
                rows    => _numify_rows( $plan, $rows, $columns )
            },
            limits => $limits
        );
    }
    my $filename = ( $self->id =~ s/[^A-Za-z0-9_.-]+/_/gr ) . '.'
      . $specification->{extension};
    return {
        status       => 200,
        content_type => $specification->{content_type},
        headers      => {
            'content-type'           => $specification->{content_type},
            'content-disposition'    => qq{attachment; filename="$filename"},
            'content-length'         => '' . length($body),
            'x-content-type-options' => 'nosniff'
        },
        body => $body
    };
}

# One row per first-key value, one column per second-key value (in group
# order), each cell the aggregate or null.
sub _admit_export_dimensions ( $self, $rows, $columns, $limits, $format, $grid,
    $base_nodes = undef )
{
    my $cells = $rows * $columns;
    _reject('export_limit_exceeded')
      if $rows > $self->limits->{max_export_rows}
      || ( $grid && $cells > $self->limits->{max_result_cells} );
    $limits->check_count( 'max_total_cells', $cells,
        'export_limit_exceeded', 'Export cells' );

    # JSON adds the result envelope and optional publication/meta members to
    # {columns, rows}. Nested cell contents are checked afterwards.
    $base_nodes //= $format eq 'json' ? 9 : 3;
    $limits->check_count( 'max_response_nodes',
        $base_nodes + $columns + $rows + $cells,
        'export_limit_exceeded', 'Export nodes' );
}

sub _grid ( $self, $plan, $result, $limits, $format, $base_nodes = undef ) {
    my ( $first, $second ) = @{ $plan->{groups} };
    my ($measure) = grep { $_->{role} eq 'aggregate' } @{ $plan->{columns} };
    my ( @firsts, %first_seen, @seconds, %second_seen, %cells );
    my $text = sub ($value) {
        !defined($value)              ? ''
          : JSON::PP::is_bool($value) ? ( $value ? 'true' : 'false' )
          :                             "$value";
    };
    for my $item ( @{ $result->{merged} } ) {
        my ( $x, $y ) = map { $item->{keys}[ $_->{index} ] } $first, $second;
        push @firsts, $x
          unless $first_seen{ $text->($x) . ( defined($x) ? 'v' : 'n' ) }++;
        push @seconds, $y
          unless $second_seen{ $text->($y) . ( defined($y) ? 'v' : 'n' ) }++;

        # Distinct counts only grow. Refuse before building the rest of the
        # sparse map, sorting keys, or allocating the dense matrix.
        $self->_admit_export_dimensions( scalar(@firsts), scalar(@seconds) + 1,
            $limits, $format, 1, $base_nodes );
        $cells{ $text->($x) . ( defined($x) ? 'v' : 'n' ) }
          { $text->($y) . ( defined($y)     ? 'v' : 'n' ) } =
          $item->{aggregates}{ $measure->{id} };
    }

    $self->_admit_export_dimensions( scalar(@firsts), scalar(@seconds) + 1,
        $limits, $format, 1, $base_nodes );
    @seconds = sort { _compare_key( $second, $a, $b ) } @seconds;
    my @columns = ( $first->{id}, map { $text->($_) } @seconds );
    my @rows    = map {
        my $x   = $_;
        my $row = $cells{ $text->($x) . ( defined($x) ? 'v' : 'n' ) };
        [
            $x,
            map { $row->{ $text->($_) . ( defined($_) ? 'v' : 'n' ) } }
              @seconds
        ];
    } @firsts;
    return ( \@columns, \@rows );
}

sub _numify_rows ( $plan, $rows, $columns ) {
    return $rows;
}

# ---- encoding ----

sub _public_column ($column) {
    return {
        id       => $column->{id},
        label    => $column->{label},
        type     => $column->{type},
        encoding => $column->{type} eq 'collection'
        ? 'json'
        : _encoding( $column->{type} ),
        nullable => _bool( $column->{nullable} ),
        role     => $column->{role},
        (
            map { defined( $column->{$_} ) ? ( $_ => $column->{$_} ) : () }
              qw(field aggregate format bucket pivot)
        )
    };
}

sub _canonical_type ($declared) {
    my $type = lc( $declared // '' );
    return 'string' if $type =~ /\A(?:string|text|varchar|char|citext|uuid)\z/;
    return 'integer'
      if $type =~ /\A(?:integer|int|bigint|smallint|serial|bigserial)\z/;
    return 'decimal'
      if $type =~ /\A(?:decimal|numeric|number|float|double|real)\z/;
    return 'boolean' if $type eq 'boolean';
    return 'date'    if $type eq 'date';
    return 'naive_datetime'
      if $type =~ /\A(?:naive_datetime|datetime|timestamp)\z/;
    return 'utc_datetime' if $type =~ /\A(?:utc_datetime|timestamptz)\z/;
    return undef;
}

sub _encoding ($type) {
    return 'decimal-string' if $type eq 'decimal';
    return 'json'           if $type eq 'integer' || $type eq 'boolean';
    return 'string';
}

# A database value as its canonical wire scalar.
sub _wire ( $value, $type, $timezone = undef ) {
    return undef unless defined $value;
    if ( $type eq 'integer' ) {
        my $text = "$value";
        $text =~ s/\.0+\z//;
        return $text
          if $text =~ /\A-?[0-9]+\z/
          && length( $text =~ s/-//r ) > 15
          && Selecto::ExactMath::run(
            sub { Math::BigInt->new($text)->babs->bcmp('9007199254740991') } )
          > 0;
        return 0 + $text;
    }
    if ( $type eq 'decimal' ) {
        my $text = "$value";
        $text = Selecto::ExactMath->decimal_text($text) if $text =~ /e/i;
        return $text;
    }
    if ( $type eq 'boolean' ) {
        return $value ? JSON::PP::true : JSON::PP::false
          if JSON::PP::is_bool($value);
        return $value =~ /\A(?:1|t|true)\z/i ? JSON::PP::true : JSON::PP::false;
    }
    my $text = "$value";
    if ( $type eq 'date' ) {
        $text = $1 if $text =~ /\A(\d{4}-\d{2}-\d{2})/;
        return $text;
    }
    if ( $type eq 'naive_datetime' ) {
        return "$1T$2"
          if $text =~ /\A(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2}:\d{2})/;
        return $text;
    }
    if ( $type eq 'utc_datetime' ) {

        # Database text: an offset of +HH, +HHMM or +HH:MM (PostgreSQL in the
        # session zone), Z, or none (UTC text).
        my ( $date, $time, $sign, $hours, $minutes ) = $text =~
/\A(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2}:\d{2})(?:\.\d+)?(?:Z|([+-])(\d{2})(?::?(\d{2}))?)?\z/i;
        return $text unless defined $date;
        my $epoch = _instant_epoch(
            "${date}T$time"
              . (
                defined($sign)
                ? sprintf( '%s%s:%s', $sign, $hours, $minutes // '00' )
                : 'Z'
              )
        );
        return
          defined($epoch)
          ? DateTime->from_epoch( epoch => $epoch )
          ->strftime('%Y-%m-%dT%H:%M:%SZ')
          : $text;
    }
    return $text;
}

# A fresh copy of a wire scalar (numbers stay JSON numbers).
sub _copy_scalar ( $value, $type ) {
    return $value if ref($value);
    return 0 + $value
      if $type eq 'integer' && $value =~ /\A-?[0-9]+\z/ && length($value) <= 15;
    return "$value";
}

# ---- envelopes and errors ----

sub error_response ( $self, $error, $body = undef ) {
    return $self->_error_response( $error, { body => $body } );
}

sub _error_response ( $self, $error, $request ) {
    my $code = blessed($error)
      && $error->isa('Selecto::Error') ? $error->code : 'internal_failure';
    warn 'Selecto::API::Explorer: '
      . (
        blessed($error)
          && $error->isa('Selecto::Error')
        ? $error->code . ': ' . $error->message
        : $error
      )
      . "\n"
      if $ENV{SELECTO_EXPLORER_DEBUG};
    $code = $ERROR_CODE{$code} // $code;
    $code = 'internal_failure' unless exists $ERROR_STATUS{$code};
    my $body = {
        ok    => JSON::PP::false,
        error => {
            code    => $code,
            message => 'Explorer request could not be completed.',
            details => {}
        }
    };
    if (   blessed($error)
        && $error->isa('Selecto::Error')
        && defined( $error->details->{path} )
        && !ref( $error->details->{path} ) )
    {
        $body->{error}{details}{path} = $error->details->{path};
    }
    my $id =
      ref($request) eq 'HASH' && ref( $request->{body} ) eq 'HASH'
      ? $request->{body}{request_id}
      : undef;
    $body->{meta} = { request_id => $id } if _request_id($id);
    return _json_response( $ERROR_STATUS{$code} // 500, $body );
}

sub _json_response ( $status, $value ) {
    my $body = $JSON->encode($value);
    my $type = 'application/json; charset=utf-8';
    return {
        status       => $status,
        content_type => $type,
        headers      =>
          { 'content-type' => $type, 'content-length' => '' . length($body) },
        body => $body
    };
}

sub _normalize_response ($response) {
    my $type = $response->{content_type}
      // ( $response->{headers} // {} )->{'content-type'};
    return {
        %$response,
        content_type => $type,
        headers => { %{ $response->{headers} // {} }, 'content-type' => $type }
    };
}

sub _fingerprint ($engine) {
    my $contract = $engine->domain->contract // {};
    return $contract->{domain_fingerprint} // $engine->domain->fingerprint;
}

sub _is_group ($node) {
    return
         ref($node) eq 'HASH'
      && ( exists( $node->{any} ) xor exists( $node->{all} ) )
      && !exists( $node->{field} ) ? 1 : 0;
}

sub _instant_epoch ($value) {
    return undef unless _string($value);
    my ( $y, $mo, $d, $h, $mi, $s, $fraction, $zone ) = $value =~
/\A(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(\.\d{1,9})?(Z|[+-]\d{2}:\d{2})\z/i;
    return undef unless defined $y;
    return undef if $h > 23 || $mi > 59 || $s > 59;
    my $instant = eval {
        DateTime->new(
            year      => $y,
            month     => $mo,
            day       => $d,
            hour      => $h,
            minute    => $mi,
            second    => $s,
            time_zone => uc($zone) eq 'Z' ? 'UTC' : $zone
        );
    };
    return $instant ? $instant->epoch : undef;
}

sub _floor_div ( $x, $y ) {
    my $q = int( $x / $y );
    $q-- if $q * $y > $x;
    return $q;
}
sub _bool ($value) { return $value ? JSON::PP::true : JSON::PP::false }

sub _string ($value) {
    return
         defined($value)
      && !ref($value)
      && ( B::svref_2object( \$value )->FLAGS & B::SVf_POK ) ? 1 : 0;
}

sub _json_integer ($value) {
    return
         defined($value)
      && !ref($value)
      && !_string($value)
      && $value =~ /\A-?[0-9]{1,15}\z/ ? 1 : 0;
}
sub _integer ($value) { return _json_integer($value) && $value >= 0 ? 1 : 0 }

sub _request_id ($value) {
    return
         _string($value)
      && length($value) >= 1
      && length($value) <= 128 ? 1 : 0;
}

sub _reject ($code) {
    Selecto::Error->throw( $code, 'Explorer request could not be completed.' );
}
sub _invalid () { _reject('invalid_query') }

sub _host_error ($message) {
    Selecto::Error->throw( 'invalid_api_host', $message );
}

# Compiles each query of a plan and answers none.
package Selecto::API::Explorer::Admission;
use Mojo::Base 'Selecto::API::EngineHandler', -signatures;

sub query ( $self, $engine, $body, %options ) {
    $self->_query( $engine, $body, %options, clock_preflight => 1 );
    return { columns => [], rows => [] };
}

1;

__END__

=head1 NAME

Selecto::API::Explorer - remote_query.explorer.v1 over the canonical query handler

=head1 SYNOPSIS

  my $explorer = Selecto::API::Explorer->new(
      base_path => '/api/v1/orders', id => 'orders', label => 'Orders',
      publication => $publication, clock => '2026-03-15T03:30:00Z',
      default_limit => 30, count_exact => 1, collection_limit => 20,
      limits => {max_limit => 100, max_groups => 1000},
  );
  # In a route, after authentication, with a fresh trusted engine:
  my $response = $explorer->request($engine, {method => 'POST',
      path => '/api/v1/orders/explorer-query', content_type => 'application/json',
      accept => 'application/json', body => $decoded_json});
  # {status, content_type, headers, body (bytes)}

=head1 DESCRIPTION

An HTTP-neutral host for the explorer wire profile
(C<docs/remote_query_explorer.md> in selecto_backend_certification):

No field, retarget or segment leads from a table that all tenants share to a
tenant's table, nor does either side of a join table, also for an engine with a
tenant. A source without a C<tenant_field> counts as shared.

=over 4

=item C<GET base_path>

The C<remote_query.v1> manifest of L<Selecto::API::RemoteQuery>, with
C<remote_query.explorer.v1> in C<profiles> and the C<getExplorerFeatures> and
C<queryExplorer> routes.

=item C<GET base_path/explorer-features>

The C<selecto.explorer-features> v1 document: the public fields a query may
name with their type-derived operators, aggregates, group formats, buckets
and date shortcuts, collections, limits, query-library segments and the
C<supports> flags. Its revision is C<sha256:> and the hex SHA-256 of its
canonical JSON without the revision.

=item C<POST base_path/explorer-query>

A C<selecto.explorer-query> v1 request. Refusals follow the profile's order,
all before SQL: media type (415, also for no Content-Type), envelope (400
C<malformed_request>, then C<unsupported_protocol_version>), domain
fingerprint and features revision (409), trusted tenant scope (403
C<missing_tenant_scope>), member C<supports> (501), the field pre-pass (403
C<hidden_field> or 422 C<invalid_field>, first reference first), a UTC-only
host's instant conversions (501), then shape and limits (422). Detail rows
sort nulls first ascending and last descending; rollup, cube and grouping-set
rows are paged together; step buckets are bounded only by C<max_groups>. Results carry typed columns,
C<row_meta> drilldowns for grouped rows, bounded exact counts and C<complete>
grids; C<export> returns CSV, TSV, JSON or XLSX of the whole result.

=back

Anything else is passed to L<Selecto::API::RemoteQuery>.

Every query runs through L<Selecto::API::EngineHandler> with
C<filter_groups>, C<aggregate_selections> and C<explorer_extensions>, the
trusted C<today> (the calendar date of C<clock> in the request's time zone)
and C<explorer_timezone>, so tenant boundaries, field visibility, roles and
execution are the canonical handler's. Grouped rows (at most C<max_groups>)
are ordered and paged here. A grouped query takes one of three members for
subtotal rows: C<rollup> (true) for each leading run of the groups, C<cube>
(true) for every combination, or C<grouping_sets>, a list of sets, each a list
of positions in C<group_by> with C<[]> for the grand total. Each grouping set
runs as one plain grouped query, so every adapter answers them. They cannot be
combined with each other; C<order_by> requires explicit C<subtotal_position>; all their rows count toward
C<max_groups>; and C<complete> accepts C<cube>, giving a grid its row, column
and grand totals, but not C<rollup> or C<grouping_sets>. In C<row_meta>, a
cube or grouping-set row has C<groups>, the ids of the group columns it
holds, because it may hold a later group without an earlier one; its
C<drilldown> filters on exactly those. The features document advertises
C<supports.cube> and C<supports.grouping_sets>. Range buckets are compiled with literal bounds from the trusted
clock, never the database's current time. PostgreSQL hosts advertise
C<supports.timezones> C<iana>; other adapters C<utc>, and refuse (501) a
request that would convert an instant to another zone.

=head2 Optional domain pin

Pinning protects against a field retaining its id while changing meaning. Use
C<domain =E<gt> {fingerprint =E<gt> ...}> for integrations that must never run
against a changed contract. Pinning is off unless the caller sends C<domain>;
omission runs against the current domain. When supplied, C<domain> must contain
exactly one C<fingerprint>, a non-empty string. Invalid pins are
C<malformed_request>; a different fingerprint is C<409 stale_domain_fingerprint>.
Responses still return the current fingerprint. Field publication and role
checks always apply.

C<features.revision> is also an optional pin, checked independently when sent.
Discovery advertises C<supports.optional_domain_pin> in explorer-features and
C<x-selecto-explorer-supports.optional_domain_pin> in OpenAPI. The canonical
manifest also carries C<query_capabilities.optional_domain_pin> for remote reads.

=head1 AGGREGATE COVERAGE

C<query.as_of> accepts the same validated date/timestamp or symbolic read clock as
L<Selecto::Query/as_of>, overrides the trusted clock for shortcuts and bucket
bounds, reaches every constituent query, and echoes the original value at
C<meta.as_of>. Tokens resolve once against the host's trusted C<clock> in the
query timezone, and also return C<meta.as_of_date>. C<supports.as_of_tokens>
lists the five accepted tokens whenever C<supports.as_of> is true.

C<query.retarget> names an explicitly published C<retarget.targets> path.
Output fields remain root-relative under that path; filters and segments stay
root context. The features document's C<retargets> lists target catalogues.
Aggregate retargets keep native tenant, identity, visibility and role checks.

C<query.pivot> is an object with C<column> (a selected group id), optional
C<values> or C<top> (C<limit>, C<measure>, C<order> rank/natural, omitted or null
defaults to rank), C<other>,
C<totals> and C<value_order>. Row axes form the ordinary paged summary; typed
value/measure columns carry C<pivot> metadata, followed by optional totals.
Empty cells are null. Cells and totals are independent underlying aggregates.
Temporal values use canonical wire identity independently of SQL binding
spelling. C<max_buckets> bounds value slots including Other, before multiplying
by measures; totals use no slots. C<max_result_cells> bounds page rows times
the expanded width, including row keys and totals (all rows for export).
Grid export admits the complete Cartesian dimensions against the export row,
cell and response node limits before allocating its dense rows. Every export
shape obeys these limits; JSON additionally admits the full envelope and exact
encoded bytes. The tighter host and engine resource policy wins.

C<query.subtotal_position> is C<before> or C<after> with rollup/cube/sets.
C<before> matches native subtotal order and NULL handling. Omission and C<after>
preserve legacy natural order. Explicit placement permits caller ordering;
remaining typed group keys make pages deterministic on a stable dataset.

Each member has its own C<supports> flag; disabled members return
C<operation_unsupported>. Features revisions include the new publication.
C<GET base_path/openapi.json> describes the envelope and pivot metadata.
See C<docs/explorer-query.md> for shapes, limits, errors and consumer adoption.

=head1 CONSTRUCTOR

C<base_path>, C<id>, C<publication> and C<clock> (an RFC 3339 instant) are
required. C<label>, C<default_limit>, C<count_exact>, C<collection_limit>,
C<limits> (the profile's fourteen limits), C<supports> (flag overrides and
C<export>), C<services>, C<links>, C<publish_domain> and C<engine_limits> (a
L<Selecto::Limits>) are optional. Invalid configuration throws
C<invalid_api_host>.

C<supports.export> lists the export formats; C<[]> refuses every export with
501 C<operation_unsupported> among the member C<supports> checks, and a format
the list omits is refused with 501 after the shape checks, before the query
runs. A host that grants export per actor passes that actor's formats here.
The published list also excludes formats whose optional dependencies are
unavailable; listing C<xlsx> cannot enable it without Excel::Writer::XLSX.

C<export_guard> is an optional code reference that wraps an accepted export,
for example to hold a concurrency slot and audit the result. It is called as
C<< $guard->($format, $run) >> after every refusal above, before the query
runs. C<< $run->() >> executes and encodes the export and returns the
response it produced: the file, or the export's own refusal such as 422
C<export_limit_exceeded>. The guard returns that response. Returning anything
else without calling C<$run> refuses with 429 C<export_busy>. Without a guard
an export runs exactly as before.

=head1 EFFECTIVE READ TIMEZONE

C<default_timezone> is a trusted constructor option, never a request member.
A read uses the request timezone, then this default, then the connection's
session zone (UTC for SQLite and UTC-only hosts). Non-IANA session zones fall
back to UTC. PostgreSQL and DuckDB sample zone and C<CURRENT_DATE> once after
C<db_context> setup. Sampling failures fail the read. The zone applies to all
calendar operations and is echoed as C<meta.timezone>, including JSON exports.
JSON exports also carry the result envelope's publication members
(C<data.format>, C<data.format_version>, C<data.domain.fingerprint>,
C<data.features.revision>) and echo C<meta.request_id> when supplied.
A configured trusted clock still pins today in the effective zone; otherwise
a connection-default read uses its sampled date. Explicit and host-default
zones without a trusted clock use the host's current instant in that zone.

=head1 SEE ALSO

L<Selecto::API::EngineHandler>, L<Selecto::API::RemoteQuery>, L<Selecto::API::Spa>

=cut
