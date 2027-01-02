package Selecto::API;

use 5.034;
use utf8;
use Mojo::Base -base, -signatures;
use JSON::PP                      ();
use Cpanel::JSON::XS              ();
use Selecto::CanonicalJSON        ();
use Scalar::Util                  qw(blessed looks_like_number);
use Storable                      qw(dclone);
use Selecto::API::ResultFormatter ();
use Selecto::API::ResponsePolicy  ();
use Selecto::Limits               ();
use Selecto::Domain               ();
use Selecto::Domain::V3::Check    ();
use Selecto::Error                ();
use Selecto::Telemetry            ();
use Selecto::XS                   ();

our $CANONICAL_JSON       = 'selecto.canonical-json.v1';
our $DEFAULT_PATH         = '/api/v1/selecto';
our $JSON_CONTENT_TYPE    = 'application/json; charset=utf-8';
our $OPENAPI_CONTENT_TYPE = 'application/vnd.oai.openapi+json;version=3.1';

my $_JSON_SCALAR = Cpanel::JSON::XS->new->allow_nonref(1);

has [qw(domain base_path telemetry)];

# Built when first asked for: a query, write or resource request needs neither.
has manifest => sub ($self) {
    _manifest( $self->{_identity}, $self->base_path, $self->resources );
};
has openapi => sub ($self) {
    _openapi( $self->{_identity}, $self->base_path, $self->resources,
        _published_vocabulary( $self->{_source_domain}, $self->limits ) );
};
has limits         => sub { Selecto::Limits->new };
has debug_sql      => 0;
has publish_domain => 0;
has resources      => 0;

# Host values and the columns enforcing v3 row scopes are supplied by
# the engine. Describe the same fields as read-only on both API surfaces.
sub _read_only_fields ($domain) {
    my %fields = %{ $domain->_writes_view->{host_bound_fields} // {} };
    if ( $domain->schema_version == 3 ) {
        $fields{$_} = 1 for values %{ $domain->scopes };
    }
    return \%fields;
}

sub new ( $class, @args ) {
    my $self = $class->SUPER::new(@args);
    Selecto::Error->throw( 'invalid_api_host',
        'API limits must be a Selecto::Limits' )
      unless blessed( $self->limits ) && $self->limits->isa('Selecto::Limits');
    for my $name (qw(debug_sql publish_domain)) {
        my $option = $self->$name;
        Selecto::Error->throw( 'invalid_api_host',
            "$name must be a trusted boolean or callback" )
          unless ref($option) eq 'CODE'
          || ( !ref($option) && defined($option) && "$option" =~ /\A[01]\z/ );
    }
    Selecto::Error->throw( 'invalid_api_host', 'resources must be a boolean' )
      unless !ref( $self->resources )
      && defined( $self->resources )
      && "@{[$self->resources]}" =~ /\A[01]\z/;
    my $domain = $self->domain;
    Selecto::Error->throw(
        'canonical_api_requires_domain_contract',
        'canonical API hosting requires a canonical domain contract',
    ) unless blessed($domain) && $domain->isa('Selecto::Domain');
    my $contract = $domain->contract;
    Selecto::Error->throw(
        'canonical_api_requires_domain_contract',
        'canonical API hosting requires a canonical domain contract',
    ) unless defined $contract;

    my $base_path = _normalize_base_path( $self->base_path // $DEFAULT_PATH );
    $self->{_identity}      = _domain_identity( $contract, $domain );
    $self->{_source_domain} = $domain;
    canonical_json($contract);
    $self->domain($contract);
    my $bindings = _read_only_fields($domain);
    for my $field ( keys %$bindings ) {
        $contract->{source}{columns}{$field}{read_only} = JSON::PP::true;
    }
    $self->base_path($base_path);
    delete @{$self}{qw(manifest openapi)}; # (always generated, from the domain)
    return $self;
}

sub openapi_document ($self) { return $self->openapi; }

sub request ( $self, $request, $handlers = {} ) {
    my $t = $self->telemetry // Selecto::Telemetry->current_telemetry;
    return $self->_request_unobserved( $request, $handlers )
      unless $t && ref($request) eq 'HASH';
    require Selecto::Telemetry::HTTP;
    my $route = $self->_route( $request->{method}, $request->{path} );
    my $template =
      ref($route) eq 'ARRAY'
      ? $self->base_path . '/'
      . (
          $route->[0] eq 'resource' ? 'resources/{id}'
        : $route->[0] eq 'action'   ? 'actions/{action}'
        :                             $route->[0]
      )
      : $route eq 'domain'  ? $self->base_path . '/domain'
      : $route eq 'openapi' ? $self->base_path . '/openapi.json'
      :                       undef;
    return Selecto::Telemetry::HTTP->request(
        $t,
        {
            surface     => 'api',
            method      => $request->{method},
            scheme      => $request->{scheme},
            route       => $template,
            headers     => $request->{headers},
            server_span => $request->{telemetry_server_span},
            (
                ref($route) eq 'ARRAY'
                ? (
                    operation_kind => (
                          $route->[0] eq 'query'    ? 'execute'
                        : $route->[0] eq 'resource' ? 'execute'
                        : ref( $request->{body} ) eq 'HASH'
                          && ( $request->{body}{phase} // '' ) eq 'preview'
                        ? 'write_preview'
                        : 'write_execute'
                    )
                  )
                : ()
            )
        },
        sub { $self->_request_unobserved( $request, $handlers ) }
    );
}

sub _request_unobserved ( $self, $request, $handlers = {} ) {
    Selecto::Error->throw( 'invalid_request',
        'canonical API request must be an object' )
      unless ref($request) eq 'HASH';
    Selecto::Error->throw( 'invalid_handlers',
        'canonical API handlers must be an object' )
      unless ref($handlers) eq 'HASH';

    my $method = $request->{method};
    my $path   = $request->{path};
    my $body   = $request->{body};
    my $route  = $self->_route( $method, $path );
    if ( ref($route) eq 'ARRAY' && $route->[0] eq 'resource' ) {
        $route->[1]{fields} = $request->{fields} if defined $request->{fields};
        $route->[1]{date_format} = $request->{date_format}
          if defined $request->{date_format};
    }
    if ( $route eq 'domain' ) {
        return $self->_bounded_error_response( 403, 'domain_publication_denied',
            'Full domain publication is not enabled for this request' )
          unless $self->_permits( 'publish_domain', $request );
        return $self->_bounded_error_response( 422, 'api_result_limit_exceeded',
            'The response exceeds its resource limit' )
          unless eval {
            Selecto::API::ResponsePolicy->check_json( $self->domain,
                $self->limits );
            1;
          };
        return $self->_bounded_response(
            _response( 200, $self->domain, $JSON_CONTENT_TYPE ),
            $self->limits );
    }
    if ( $route eq 'openapi' ) {
        my $doc = eval { $self->openapi };
        if ( my $error = $@ ) {
            die $error unless blessed($error) && $error->isa('Selecto::Error')
              && $error->code eq 'api_result_limit_exceeded';
            return $self->_bounded_error_response( 422, $error->code,
                'The response exceeds its resource limit' );
        }
        my $response = _response( 200, $doc, $OPENAPI_CONTENT_TYPE );
        return $self->{_source_domain}->schema_version == 3
          ? $self->_bounded_response( $response, $self->limits )
          : $response;
    }
    return $self->_dispatch( $route->[0], $route->[1], $body, $request,
        $handlers )
      if ref($route) eq 'ARRAY';
    return $self->_bounded_error_response(
        404, 'route_not_found',
        'Canonical API route not found',
        { method => $method, path => $path },
    );
}

sub _permits ( $self, $name, $request ) {
    my $option = $self->$name;
    return $option ? 1 : 0 unless ref($option) eq 'CODE';
    my $granted = eval { $option->($request) };
    return
         !$@
      && defined($granted)
      && !ref($granted)
      && "$granted" eq '1' ? 1 : 0;
}

sub _route ( $self, $method, $path ) {
    my $base = $self->base_path;
    return 'domain'
      if defined($method)
      && defined($path)
      && $method eq 'GET'
      && $path eq "$base/domain";
    return 'openapi'
      if defined($method)
      && defined($path)
      && $method eq 'GET'
      && $path eq "$base/openapi.json";
    return [ 'query', {} ]
      if defined($method)
      && defined($path)
      && $method eq 'POST'
      && $path eq "$base/query";
    return [ 'write', {} ]
      if defined($method)
      && defined($path)
      && $method eq 'POST'
      && $path eq "$base/write";
    if (   $self->resources
        && defined($method)
        && defined($path)
        && $method eq 'GET'
        && index( $path, "$base/resources/" ) == 0 )
    {
        my $id = substr( $path, length("$base/resources/") );
        return [ 'resource', { id => $id } ]
          if $id ne '' && index( $id, '/' ) < 0;
    }
    my $prefix = "$base/actions/";
    if (   defined($method)
        && defined($path)
        && $method eq 'POST'
        && index( $path, $prefix ) == 0 )
    {
        my $action = substr( $path, length($prefix) );
        return [ 'action', { action => $action } ]
          if $action ne '' && index( $action, '/' ) < 0;
    }
    return 'not_found';
}

sub _dispatch ( $self, $operation, $params, $body, $request, $handlers ) {
    my $format;
    my $format_ok = eval {
        $format =
          Selecto::API::ResultFormatter->negotiate( $request->{response_format},
            $request->{accept}, );
        1;
    };
    unless ($format_ok) {
        my $error = $@;
        return $self->_bounded_error_response(
            blessed($error)
              && $error->isa('Selecto::Error')
              && $error->code eq 'response_format_not_acceptable' ? 406
            : blessed($error)
              && $error->isa('Selecto::Error')
              && $error->code eq 'missing_optional_feature' ? 501
            : 400,
            blessed($error) && $error->isa('Selecto::Error') ? $error->code
            : 'invalid_response_format',
            blessed($error) && $error->isa('Selecto::Error') ? $error->message
            : 'Response format is invalid',
            blessed($error)
              && $error->isa('Selecto::Error') ? $error->details : {},
        );
    }
    if ( $operation ne 'query' && $format ne 'json' ) {
        return $self->_bounded_error_response(
            406,
            'response_format_not_acceptable',
            'CSV, TSV, and XLSX responses are available only for queries',
            { operation => $operation, format => $format },
        );
    }
    my $download_filename;
    if ( defined $request->{download_filename}
        && "$request->{download_filename}" ne '' )
    {
        my $filename_ok = eval {
            $download_filename =
              _validate_download_filename( $request->{download_filename},
                $format, );
            1;
        };
        unless ($filename_ok) {
            my $error = $@;
            return $self->_bounded_error_response(
                400,
                blessed($error) && $error->isa('Selecto::Error') ? $error->code
                : 'invalid_response_filename',
                blessed($error)
                  && $error->isa('Selecto::Error') ? $error->message
                : 'Response filename is invalid',
                blessed($error)
                  && $error->isa('Selecto::Error') ? $error->details : {},
            );
        }
    }
    my $handler = $handlers->{$operation};
    return $self->_bounded_error_response(
        501, 'operation_not_implemented',
        'Canonical API operation is not implemented',
        { operation => $operation },
    ) unless ref($handler) eq 'CODE';

    if (   $operation eq 'query'
        && ref($body) eq 'HASH'
        && exists $body->{as_of} )
    {
        require Selecto::AsOf;
        my $valid = eval { Selecto::AsOf->validate( $body->{as_of} ); 1 };
        return $self->_bounded_error_response( 422, 'invalid_query',
'as_of must be a valid ISO date, timestamp, or supported symbolic token'
        ) unless $valid;
    }

    # Keep transport preconditions separate from the JSON write body. Hosts
    # forward these parameters to EngineHandler->write/write_command.
    if ( $operation eq 'write' && exists $request->{headers} ) {
        return $self->_bounded_error_response( 422, 'invalid_if_match',
            'Request headers must be an object' )
          unless ref( $request->{headers} ) eq 'HASH';
        my @names = grep { lc($_) eq 'if-match' } keys %{ $request->{headers} };
        return $self->_bounded_error_response( 422, 'invalid_if_match',
            'If-Match must occur once' )
          if @names > 1;
        $params->{if_match} = $request->{headers}{ $names[0] } if @names;
    }
    my $result;
    my $ok = eval { $result = $handler->( $body, $params ); 1 };
    return $self->_bounded_error_response(
        500, 'handler_failed',
        'Canonical API handler failed',
        { operation => $operation },
    ) unless $ok;

    return $self->_bounded_error_response( 500, 'invalid_handler_result',
        'Canonical API handler returned an invalid result',
      )
      unless ref($result) eq 'ARRAY'
      && @$result == 2
      && ( $result->[0] eq 'ok' || $result->[0] eq 'error' );

    if ( $result->[0] eq 'ok' ) {
        my $limits = Selecto::API::ResponsePolicy->limits_for( $result->[1],
            $self->limits );
        my $data;
        my $safe = eval {
            $data = Selecto::API::ResponsePolicy->public_data( $result->[1],
                $self->_permits( 'debug_sql', $request ), $limits );
            1;
        };
        return $self->_bounded_error_response( 422, 'api_result_limit_exceeded',
            'The response exceeds its resource limit' )
          unless $safe;
        return _query_success( $self, $data, $format, $download_filename,
            $limits )
          if $operation eq 'query';
        my $response = $self->_bounded_success( $data, $limits );

        # A resource's aggregate version doubles as its entity tag.
        $response->{headers}{etag} = qq{"$data->{aggregate_version}"}
          if $operation eq 'resource'
          && $response->{status} == 200
          && ref($data) eq 'HASH'
          && defined( $data->{aggregate_version} )
          && !ref( $data->{aggregate_version} )
          && $data->{aggregate_version} =~ /\A[\x21\x23-\x7e]+\z/;
        return $response;
    }
    my $error = $result->[1];
    return $self->_bounded_error_response( 500, 'invalid_handler_result',
        'Canonical API handler returned an invalid result',
    ) unless ref($error) eq 'HASH';

    my $debug   = $self->_permits( 'debug_sql', $request );
    my $details = eval {
        Selecto::API::ResponsePolicy->error_details( $error->{details}, $debug,
            $self->limits );
    } // {};
    my $code = _error_string( $error, 'code', 'operation_rejected' );
    $code = 'operation_rejected' unless $code =~ /\A[a-z][a-z0-9_]{0,127}\z/;

    # A required postcondition can fail in the adapter or in the engine.
    # Keep the checking phase, trigger and matched counts private.
    my $raw_details = ref( $error->{details} ) eq 'HASH' ? $error->{details} : {};
    if (   !$debug
        && $operation eq 'write'
        && @{ $self->domain->{required_filters} // [] } )
    {
        if (   $code eq 'write_scope_violation'
            || $code eq 'query_rule_violation'
            && ( $raw_details->{truth_value} // '' ) eq 'false_or_unknown'
            || $code eq 'required_data_rule_pending'
            && ( $raw_details->{reason} // '' ) eq 'trigger' )
        {
            $code    = 'write_scope_violation';
            $details = {};
        }
    }
    if (   $code eq 'action_refused'
        && defined( $raw_details->{reason} )
        && !ref( $raw_details->{reason} ) )
    {
        $details->{reason} = "$raw_details->{reason}";
    }
    my $status = _error_integer(
        $error, 'status', error_status( $code, $error->{details} )
    );
    if (   $code eq 'cardinality_mismatch'
        && $status == 422
        && $raw_details->{db_omitted}
        && exists( $raw_details->{retryable} )
        && JSON::PP::is_bool( $raw_details->{retryable} )
        && !${ $raw_details->{retryable} } )
    {
        $details->{retryable} = JSON::PP::false;
    }

    # The same answer from every host: a 422 or 503 of its own would invite the
    # client to correct or repeat a write that may have been saved.
    return $self->_bounded_error_response(
        error_status($code),
        $code,
'The connection was lost while the write was being saved. It may have been saved.',
        { transaction_state => 'unknown' },
    ) if $code eq 'transaction_outcome_unknown';
    return $self->_bounded_error_response(
        $status,
        $code,
        ( $debug || $code eq 'action_refused' )
        ? _error_string(
            $error, 'message', 'Canonical API operation rejected'
          )
        : 'Canonical API operation rejected',
        $details,
    );
}

# Details and message have independent admission. Never substitute a different
# refusal code when either exceeds a host's response budget. As with the existing
# emergency refusal, a minimal envelope may exceed an impossibly small budget.
sub _bounded_error_response ( $self, $status, $code, $message, $details = {} ) {
    my $error    = { code  => $code,  details => $details, message => '' };
    my $envelope = { error => $error, ok => JSON::PP::false };
    my $fits     = sub {
        return eval {
            Selecto::API::ResponsePolicy->check_json( $envelope,
                $self->limits );
            1;
        };
    };
    $error->{details} = {} unless $fits->();
    $error->{message} = $message;
    $error->{message} = 'Canonical API operation rejected' unless $fits->();
    $error->{message} = ''                                 unless $fits->();
    return _error_response( $status, $code, $error->{message},
        $error->{details} );
}

sub _bounded_success ( $self, $data, $limits ) {
    return $self->_bounded_error_response( 422, 'api_result_limit_exceeded',
        'The response exceeds its resource limit' )
      unless eval {
        Selecto::API::ResponsePolicy->check_json(
            { data => $data, ok => JSON::PP::true }, $limits );
        1;
      };
    return $self->_bounded_response( _success($data), $limits );
}

sub _bounded_response ( $self, $response, $limits ) {
    return $self->_bounded_error_response( 422, 'api_result_limit_exceeded',
        'The response exceeds its resource limit' )
      if length( $response->{body} ) > $limits->get('max_response_bytes');
    return $response;
}

sub _query_success (
    $self, $data, $format,
    $download_filename = undef,
    $limits = undef
  )
{
    $limits //= $self->limits;
    my $response;
    if ( $format eq 'json' ) {
        $response = $self->_bounded_success( $data, $limits );
    }
    else {
        my $body;
        my $ok = eval {
            $body =
              Selecto::API::ResultFormatter->encode_result( $format, $data,
                limits => $limits );
            1;
        };
        unless ($ok) {
            my $error = $@;
            return $self->_bounded_error_response( 422,
                'api_result_limit_exceeded',
                'The response exceeds its resource limit' )
              if blessed($error)
              && $error->isa('Selecto::Error')
              && $error->code eq 'api_result_limit_exceeded';
            return $self->_bounded_error_response(
                500,
                'response_encoding_failed',
'The query succeeded but its requested response could not be encoded',
            );
        }
        my $specification =
          Selecto::API::ResultFormatter->specification($format);
        my $filename = $download_filename
          // _download_filename( $self->domain->{name},
            $specification->{extension} );
        $response = {
            status  => 200,
            headers => {
                'content-disposition' => qq{attachment; filename="$filename"},
                'content-length'      => '' . length($body),
                'content-type'        => $specification->{content_type},
                'x-content-type-options' => 'nosniff',
            },
            body => $body,
        };
    }
    $response->{headers}{vary} = 'Accept';
    return $self->_bounded_response( $response, $limits );
}

sub _validate_download_filename ( $filename, $format ) {
    Selecto::Error->throw(
        'invalid_response_filename',
        'download filename is available only for CSV, TSV, and XLSX responses',
        { format => $format },
    ) if $format eq 'json';
    my $extension =
      Selecto::API::ResultFormatter->specification($format)->{extension};
    Selecto::Error->throw(
        'invalid_response_filename',
        "download filename must be a safe filename ending in .$extension",
        { expected_extension => ".$extension" },
      )
      if ref($filename)
      || length("$filename") > 160
      || "$filename" !~ /\A[A-Za-z0-9][A-Za-z0-9._ ()-]*\.\Q$extension\E\z/i
      || "$filename" =~ /\.\./;
    return "$filename";
}

sub _download_filename ( $name, $extension ) {
    $name = lc( $name // 'selecto' );
    $name =~ s/[^a-z0-9]+/-/g;
    $name =~ s/\A-+|-+\z//g;
    $name = 'selecto' unless length $name;
    return "$name-query.$extension";
}

# The HTTP status for a handler error that names none: a query naming a hidden
# (internal or redacted) field, a request without a trusted tenant scope and
# an operation the domain forbids (operation_forbidden, as from the nested
# insert of a child field that is not insertable) are forbidden, as in the
# other runtimes; a tenant-scoped MySQL/MariaDB upsert
# (unsupported_scope_predicate) is 501; a misconfigured connection
# (invalid_connection) is 500, and so is a write whose COMMIT got no answer
# (transaction_outcome_unknown); every other refusal is 422.
my %FORBIDDEN_CODES =
  map { $_ => 1 } qw(hidden_field missing_tenant_scope operation_forbidden);

# A tenant-scoped upsert on MySQL or MariaDB is refused (ON DUPLICATE KEY UPDATE matches any
# unique key): the backend cannot do it, so it is 501 in every runtime, not a 422 request error.
#
# A child delta operation the relationship does not allow is forbidden (403),
# though a scalar operation the domain does not enable stays 422: the issue in
# the error's details tells them apart.
sub error_status ( $code, $details = undef ) {
    return 403
      if defined($code)
      && !ref($code)
      && $code eq 'write_operation_not_enabled'
      && ref($details) eq 'HASH'
      && !ref( $details->{issue} )
      && ( $details->{issue} // '' ) eq 'nested_delta_op_not_allowed';
    return 412 if defined($code) && !ref($code) && $code eq 'stale_revision';
    return 428
      if defined($code)
      && !ref($code)
      && $code =~ /\A(?:row_revision|expected_version)_required\z/;
    return 404
      if defined($code) && !ref($code) && $code eq 'resource_not_found';
    return 504
      if defined($code) && !ref($code) && $code eq 'query_timeout';
    return 501
      if defined($code)
      && !ref($code)
      && ( $code eq 'unsupported_scope_predicate'
        || $code eq 'missing_optional_feature' );

# A deadlock victim or lock-wait timeout is retryable server state, not a bad request.
    return 503
      if defined($code)
      && !ref($code)
      && ( $code eq 'database_deadlock_detected'
        || $code eq 'database_lock_timeout' );

    # A connection whose session breaks the adapter's contract is host
    # misconfiguration, not a bad request.
    return 500
      if defined($code) && !ref($code) && $code eq 'invalid_connection';

    # Never 503: that status invites a retry, and the write may have been saved.
    return 500
      if defined($code)
      && !ref($code)
      && $code eq 'transaction_outcome_unknown';
    return defined($code) && !ref($code) && $FORBIDDEN_CODES{$code} ? 403 : 422;
}

sub canonical_json ($value) {

    # The check below refuses non-canonical values; a value it cannot refuse
    # (_canonical_values_ok) is not walked twice.
    _validate_canonical_value( $value, '$' )
      unless Selecto::API::ResponsePolicy::_canonical_values_ok($value);
    my $bytes = Selecto::CanonicalJSON->encode_utf8($value);
    # Canonical JSON v1 orders object keys by Unicode scalar value. The XS
    # encoder compares surrogate pairs before high BMP keys. Preserve the
    # reference ordering only for a supplementary character in a key.
    # Scalar encoding, including every value, stays with the same codec.
    return $bytes unless $bytes =~ /[\xf0-\xf4]/ && _supplementary_key($value);
    return _scalar_key_order($value);
}

sub _supplementary_key ($value) {
    if ( ref($value) eq 'HASH' ) {
        for my $key ( keys %$value ) {
            return 1 if $key =~ /[^\x{0}-\x{ffff}]/ || _supplementary_key( $value->{$key} );
        }
    }
    elsif ( ref($value) eq 'ARRAY' ) {
        for my $item (@$value) {
            return 1 if _supplementary_key($item);
        }
    }
    return 0;
}

sub _scalar_key_order ($value) {
    if ( ref($value) eq 'HASH' ) {
        return '{' . join( ',', map {
            Selecto::CanonicalJSON->encode_utf8("$_") . ':' . _scalar_key_order( $value->{$_} )
        } sort keys %$value ) . '}';
    }
    return '[' . join( ',', map { _scalar_key_order($_) } @$value ) . ']'
      if ref($value) eq 'ARRAY';
    return Selecto::CanonicalJSON->encode_utf8($value);
}

sub _validate_canonical_value ( $value, $path ) {
    return unless defined $value;

    # XS fast path: walk the entire tree in C, detecting bare NV floats
    # without JSON encoding. Returns 1 (valid), 0 (exotic shape, fall through
    # to Perl), or -1 (bare float detected — Perl finds the exact path).
    if ( $path eq '$' && Selecto::XS::available() ) {
        my $rc = Selecto::XS::validate_canonical_value($value);
        return if $rc == 1;
        if ( $rc == -1 && !ref($value) ) {
            Selecto::Error->throw(
                'non_canonical_value',
                'floats are outside Selecto Canonical JSON v1',
                { path => $path },
            );
        }
    }

    if ( blessed($value) ) {
        return if JSON::PP::is_bool($value);
        Selecto::Error->throw(
            'non_canonical_value',
            'blessed values are outside Selecto Canonical JSON v1',
            { path => $path, type => ref($value) },
        );
    }
    if ( ref($value) eq 'HASH' ) {
        for my $key ( keys %$value ) {
            _validate_canonical_value( $value->{$key}, "$path\[$key\]" );
        }
        return;
    }
    if ( ref($value) eq 'ARRAY' ) {
        for my $index ( 0 .. $#$value ) {
            _validate_canonical_value( $value->[$index], "$path\[$index\]" );
        }
        return;
    }
    Selecto::Error->throw(
        'non_canonical_value',
        'references are outside Selecto Canonical JSON v1',
        { path => $path, type => ref($value) },
    ) if ref($value);

    # Perl scalars can be numeric-looking strings while still carrying an
    # intentional JSON string type (notably exact NUMERIC/DECIMAL values from
    # DBI adapters). Use JSON::PP's scalar typing decision before rejecting a
    # native non-integer number from Canonical JSON v1.
    # IMPORTANT: encode FIRST — stringification sets SVp_POK, which changes
    # how Cpanel::JSON::XS encodes the value.
    my $encoded_scalar = $_JSON_SCALAR->encode($value);
    if (   $encoded_scalar !~ /\A"/
        && looks_like_number($value)
        && "$value" !~ /\A-?(?:0|[1-9][0-9]*)\z/ )
    {
        Selecto::Error->throw(
            'non_canonical_value',
            'floats are outside Selecto Canonical JSON v1',
            { path => $path },
        );
    }
    return;
}

sub _success ( $data, $status = 200 ) {
    return _response( $status, { data => $data, ok => JSON::PP::true },
        $JSON_CONTENT_TYPE );
}

sub _error_response ( $status, $code, $message, $details = {} ) {

    # The affected-row count of a rolled-back write tells a client how many
    # rows matched a predicate it could not otherwise run, so it stays
    # server-side.
    if (   $code eq 'cardinality_mismatch'
        && ref($details) eq 'HASH'
        && exists $details->{actual} )
    {
        $details = {%$details};
        delete $details->{actual};
    }
    return _response(
        $status,
        {
            error =>
              { code => $code, details => $details, message => $message },
            ok => JSON::PP::false,
        },
        $JSON_CONTENT_TYPE
    );
}

sub _response ( $status, $value, $content_type ) {
    my $body;
    my $ok = eval { $body = canonical_json($value); 1 };
    unless ($ok) {
        $status       = 500;
        $content_type = $JSON_CONTENT_TYPE;
        $body =
            '{"error":{"code":"non_canonical_value","details":{},'
          . '"message":"Response contains a value outside Selecto Canonical JSON v1"},'
          . '"ok":false}';
    }
    return {
        status  => $status,
        headers => {
            'content-length' => '' . length($body),
            'content-type'   => $content_type,
        },
        body => $body,
    };
}

sub _domain_identity ( $domain, $domain_obj = undef ) {
    my $annotations =
      ref( $domain->{annotations} ) eq 'HASH' ? $domain->{annotations} : {};
    my $fingerprint = $domain->{domain_fingerprint} // (
        defined($domain_obj)
          && $domain_obj->can('fingerprint')
        ? $domain_obj->fingerprint
        : undef
    );
    my $version = $domain->{domain_version} // $annotations->{domain_version}
      // $annotations->{version} // '1.0.0';
    my $identity = {
        fingerprint    => $fingerprint,
        name           => $domain->{name},
        schema_version => $domain->{schema_version},
        version        => $version,
    };
    Selecto::Error->throw(
        'canonical_api_requires_domain_identity',
        'canonical API hosting requires complete domain identity',
      )
      unless defined( $identity->{fingerprint} )
      && !ref( $identity->{fingerprint} )
      && $identity->{fingerprint} ne ''
      && defined( $identity->{name} )
      && !ref( $identity->{name} )
      && $identity->{name} ne ''
      && defined( $identity->{schema_version} )
      && !ref( $identity->{schema_version} )
      && "$identity->{schema_version}" =~ /\A[1-9][0-9]*\z/
      && defined( $identity->{version} )
      && !ref( $identity->{version} )
      && $identity->{version} ne '';
    $identity->{schema_version} = int( $identity->{schema_version} );
    return $identity;
}

sub _normalize_base_path ($path) {
    Selecto::Error->throw( 'invalid_canonical_api_path',
        'canonical API path must be a string' )
      if !defined($path) || ref($path);
    $path =~ s{/+\z}{};
    Selecto::Error->throw( 'invalid_canonical_api_path',
        'canonical API path is invalid' )
      if $path eq ''
      || index( $path, '/' ) != 0
      || index( $path, '?' ) >= 0
      || index( $path, '#' ) >= 0
      || index( $path, '//' ) >= 0;
    return $path;
}

sub _routes ( $base_path, $resources = 0 ) {
    return [
        {
            method       => 'GET',
            operation_id => 'getDomain',
            path         => "$base_path/domain"
        },
        {
            method       => 'GET',
            operation_id => 'getOpenApi',
            path         => "$base_path/openapi.json"
        },
        {
            method       => 'POST',
            operation_id => 'queryDomain',
            path         => "$base_path/query"
        },
        {
            method       => 'POST',
            operation_id => 'writeDomain',
            path         => "$base_path/write"
        },
        {
            method       => 'POST',
            operation_id => 'executeAction',
            path         => "$base_path/actions/{action}",
        },
        (
            $resources
            ? {
                method       => 'GET',
                operation_id => 'getResource',
                path         => "$base_path/resources/{id}"
              }
            : ()
        ),
    ];
}

sub _manifest ( $identity, $base_path, $resources = 0 ) {
    return {
        canonical_json => $CANONICAL_JSON,
        domain         => $identity,
        format         => 'selecto.canonical-domain-api',
        format_version => 1,
        routes         => _routes( $base_path, $resources ),
    };
}

sub _openapi (
    $identity, $base_path,
    $resources = 0,
    $published = { fields => [] }
  )
{
    my %paths;
    for my $route ( @{ _routes( $base_path, $resources ) } ) {
        my $operation = {
            operationId => $route->{operation_id},
            responses   => {
                200 => {
                    description =>
                      _response_description( $route->{operation_id} )
                },
            },
        };
        if ( $route->{operation_id} eq 'executeAction' ) {
            $operation->{parameters} = [
                {
                    in       => 'path',
                    name     => 'action',
                    required => JSON::PP::true,
                    schema   => { type => 'string' },
                }
            ];
        }
        if ( $route->{operation_id} eq 'getResource' ) {
            $operation->{summary}    = 'Read one resource by primary key';
            $operation->{parameters} = [
                {
                    in       => 'path',
                    name     => 'id',
                    required => JSON::PP::true,
                    schema   => { type => 'string' }
                },
                {
                    in          => 'query',
                    name        => 'fields',
                    required    => JSON::PP::false,
                    description =>
'Comma-separated public scalar or to-one field paths. The primary '
                      . 'key is always returned. Request aggregate_version, when the domain '
                      . 'publishes it, for the resource version and its ETag. Temporal fields '
                      . 'are returned in the date_format.',
                    style   => 'form',
                    explode => JSON::PP::false,
                    schema  =>
                      { type => 'array', items => { type => 'string' } },
                },
                {
                    in          => 'query',
                    name        => 'date_format',
                    required    => JSON::PP::false,
                    description =>
'Format of every temporal field, in UTC. iso8601 (default): '
                      . 'YYYY-MM-DDTHH:MM:SSZ for instants, YYYY-MM-DDTHH:MM:SS for naive '
                      . 'datetimes, YYYY-MM-DD for dates. rfc3339_millis: '
                      . 'YYYY-MM-DDTHH:MM:SS.sssZ. epoch_seconds, epoch_milliseconds: integers '
                      . 'since 1970-01-01T00:00:00Z, rounded down. Except under iso8601, a naive '
                      . 'datetime is read as UTC and a date as midnight UTC. Null stays null.',
                    schema => {
                        type => 'string',
                        enum => [
                            qw(iso8601 rfc3339_millis epoch_seconds epoch_milliseconds)
                        ],
                        default => 'iso8601'
                    },
                },
            ];
            $operation->{responses}{200}{headers} = {
                ETag => {
                    description => 'The aggregate version, when requested',
                    schema      => { type => 'string' }
                },
            };
            $operation->{responses}{404} =
              { description => 'Resource unavailable' };
        }
        if ( $route->{operation_id} eq 'queryDomain' ) {
            $operation->{parameters} =
              Selecto::API::ResultFormatter->openapi_parameters;
            $operation->{responses}{200}{content} =
              Selecto::API::ResultFormatter->openapi_content;
        }
        $paths{ $route->{path} } = { lc( $route->{method} ) => $operation };
    }
    return {
        info => { title => $identity->{name}, version => $identity->{version} },
        jsonSchemaDialect => 'https://json-schema.org/draft/2020-12/schema',
        openapi           => '3.1.0',
        paths             => \%paths,
        'x-selecto'       => {
            canonicalJson       => $CANONICAL_JSON,
            domainFingerprint   => $identity->{fingerprint},
            domainSchemaVersion => $identity->{schema_version},
            domainVersion       => $identity->{version},
            %$published,
        },
    };
}

# A path may use an association only once. The checker resolves the
# declaration behind each path, including inline and path-local tables.
# Traverse breadth first to preserve the existing root and one-hop order.
sub _further_fields ( $domain, $limits, $paths, $types ) {
    return unless $domain->schema_version == 3 && keys %{ $domain->associations };
    my $state = Selecto::Domain::V3::Check->_new_state( $domain->as_document );
    $state->_read();
    my $budget = $limits->get('max_response_nodes');
    my $bytes = $limits->get('max_response_bytes');
    my @queue = ( [ 'source', '' ] );
    while ( my $item = shift @queue ) {
        my ( $id, $prefix ) = @$item;
        my $edges = $state->{tables}{$id}{associations} // {};
        for my $name ( sort keys %$edges ) {
            next if $edges->{$name}{hidden};
            my $path = $prefix eq '' ? $name : "$prefix.$name";
            Selecto::Error->throw( 'api_result_limit_exceeded', 'too many association paths to publish' )
              if --$budget < 0 || ( $bytes -= length($path) ) < 0;
            my $next = $state->_reach( 'source', $path );
            next if $next eq '';
            push @queue, [ $next, $path ];
            next if $prefix eq '';
            my $relation = $domain->resolve_association($path)->{association};
            my $fields = $relation->fields;
            for my $field ( sort keys %$fields ) {
                my $full = "$path.$field";
                next unless $domain->field_is_public($full);
                Selecto::Error->throw( 'api_result_limit_exceeded', 'too many fields to publish' )
                  if --$budget < 0 || ( $bytes -= length($full) ) < 0;
                push @$paths, $full;
                $types->{$full} = $fields->{$field};
            }
        }
    }
}

# Internal and redacted fields are never listed.
sub _public_fields ( $domain, $limits ) {
    my $read_only = _read_only_fields($domain);
    my $fields = $domain->fields;
    my $associations = $domain->associations;
    my %types = %$fields;
    my @paths = sort keys %$fields;
    for my $name ( sort keys %$associations ) {
        next if $domain->schema_version == 3 && $associations->{$name}->hidden;
        my $columns = $associations->{$name}->fields;
        for my $field ( sort keys %$columns ) {
            push @paths, "$name.$field";
            $types{"$name.$field"} = $columns->{$field};
        }
    }
    _further_fields( $domain, $limits, \@paths, \%types );
    my @described;
    for my $path ( grep { $domain->field_is_public($_) } @paths ) {
        my $metadata = $domain->field_metadata($path);
        my $type = $types{$path};
        my $unit        = $domain->field_unit($path);
        my $description = $domain->field_description($path);
        my $synonyms    = $domain->field_synonyms($path);
        push @described,
          {
            path => $path,
            type => "$type",
            (
                exists $read_only->{$path} ? ( read_only => JSON::PP::true ) : ()
            ),
            (
                defined( $metadata->{label} )
                  && !ref( $metadata->{label} )
                ? ( label => "$metadata->{label}" )
                : ()
            ),
            ( defined($description) ? ( description => $description ) : () ),
            ( @$synonyms            ? ( synonyms    => $synonyms )    : () ),
            (
                ref($unit) eq 'HASH' && ( $unit->{kind} // '' ) ne 'scalar'
                ? ( unit => dclone($unit) )
                : ()
            ),
          };
    }
    return \@described;
}

# What x-selecto publishes about the domain's vocabulary: the public fields,
# then associations (root associations that declare synonyms, by name) and the
# domain's own synonyms, each only when declared, so a domain without
# synonyms publishes exactly what it did before.
sub _published_vocabulary ( $domain, $limits ) {
    my $associations = $domain->associations;
    my @associations =
      map  { { name => $_, synonyms => $domain->association_synonyms($_) } }
      grep { @{ $domain->association_synonyms($_) } }
      grep { $domain->schema_version != 3 || !$associations->{$_}->hidden }
      sort keys %$associations;
    my $synonyms = $domain->synonyms;
    return {
        fields => _public_fields( $domain, $limits ),
        ( @associations ? ( associations => \@associations ) : () ),
        ( @$synonyms    ? ( synonyms     => $synonyms )      : () ),
    };
}

sub _response_description ($operation_id) {
    return 'Canonical domain' if $operation_id eq 'getDomain';
    return 'OpenAPI document' if $operation_id eq 'getOpenApi';
    return 'Resource'         if $operation_id eq 'getResource';
    return 'Canonical response';
}

sub _error_integer ( $value, $key, $default ) {
    my $candidate = $value->{$key};
    return $default
      if !defined($candidate)
      || ref($candidate)
      || "$candidate" !~ /\A[1-9][0-9]*\z/;
    return int($candidate);
}

sub _error_string ( $value, $key, $default ) {
    my $candidate = $value->{$key};
    return
         defined($candidate)
      && !ref($candidate)
      && $candidate ne '' ? "$candidate" : $default;
}

# Loaded here and not by the operation that needs them first: see Selecto::Engine.
require Selecto::Telemetry::HTTP;

1;

__END__

=head1 NAME

Selecto::API - HTTP-neutral host for the canonical Selecto API

=head1 SYNOPSIS

  use Selecto::API;
  use Selecto::API::EngineHandler;

  my $api = Selecto::API->new(domain => $domain, base_path => '/api/v1/orders');
  my $handler = Selecto::API::EngineHandler->new;
  $handler->describe_openapi($api);

  # In your framework's route for "$base_path/*":
  my $response = $api->request(
      {
          method            => $request_method,          # 'GET' or 'POST'
          path              => $request_path,
          body              => $decoded_json_body,        # hash or undef
          headers           => $request_headers,          # optional hash
          accept            => $accept_header,            # optional
          response_format   => $query_param_format,       # optional: json csv tsv xlsx
          download_filename => $query_param_filename,     # optional
      },
      {
          query => sub { my ($body) = @_; ... return ['ok', $data] },
          write => sub { my ($body, $params) = @_; ... return ['ok', $data] },
          action => sub { my ($body, $params) = @_; ... },  # $params->{action}
      },
  );
  # $response = {status => 200, headers => {...}, body => $bytes}

=head1 DESCRIPTION

C<Selecto::API> implements the routing, content negotiation and byte-stable
encoding of the canonical Selecto HTTP contract without depending on any web
framework. It is a pure function from a request hash to a response hash;
your framework supplies the method, path and decoded body and sends back the
status, headers and body it returns.

The object never touches a database. Query and write work is delegated to
the handler callbacks you pass to L</request>, normally thin wrappers around
L<Selecto::API::EngineHandler> using an engine built from the authenticated
request.

=head1 ROUTES

Relative to C<base_path> (default C</api/v1/selecto>):

  GET  /domain          the canonical domain contract (JSON)
  GET  /openapi.json    the OpenAPI 3.1 document
  POST /query           handlers->{query}
  POST /write           handlers->{write}
  POST /actions/NAME    handlers->{action}, with {action => NAME}
  GET  /resources/ID    handlers->{resource}, with {id => ID, fields => ...,
                        date_format => ...}
                        (only when constructed with resources => 1)

Unknown routes return 404 C<route_not_found>; a route without a handler
returns 501 C<operation_not_implemented>.

=head1 METHODS

=head2 new

  my $api = Selecto::API->new(domain => $domain, base_path => '/api/v1/orders');

C<domain> must be a canonical L<Selecto::Domain> whose contract includes
C<name>, C<schema_version>, C<domain_version> and C<domain_fingerprint>
(C<canonical_api_requires_domain_contract>,
C<canonical_api_requires_domain_identity>). After construction C<domain>
holds the contract hash, and C<manifest> and C<openapi> hold the generated
documents.

C<< resources => 1 >> adds the C<getResource> route, C<GET .../resources/{id}>.
Pass the request's C<fields> query parameter (a comma-separated string or an
array) as C<fields>, and its C<date_format> query parameter as C<date_format>,
in L</request>; the handler receives them with the C<id>. C<date_format>
(C<iso8601>, the default, C<rfc3339_millis>, C<epoch_seconds> or
C<epoch_milliseconds>) formats every temporal field in UTC; see
L<Selecto::API::EngineHandler/resource>.
L<Selecto::API::EngineHandler/resource> implements the handler. When the
resource's data has a scalar C<aggregate_version>, the response carries it,
quoted, as its C<ETag>.

For conditional writes, supply C<< headers => {'If-Match' => $raw_tag} >>
in the request (omit the entry when absent). The write callback receives it
as C<< $params->{if_match} >>; forward C<$params> as the third argument to
C<< $handler->write($engine, $body, $params) >> or C<write_command>.
Header names are case-insensitive; repeated names are C<invalid_if_match>.
The handler accepts one strong quoted row revision only when no host
versioner overrides the ETag. See L<Selecto::API::EngineHandler/write_command>.

=head2 request

  my $response = $api->request(\%request, \%handlers);

Routes the request and returns C<< {status => ..., headers => {...}, body => $bytes} >>.
The body is UTF-8 encoded bytes; C<content-length> is exact.

A handler returns C<['ok', $data]> or C<['error', \%error]>, where
C<%error> may contain C<status> (default L</error_status> of the code: 403
for C<hidden_field>, C<missing_tenant_scope> and C<operation_forbidden>, 404 for C<resource_not_found>,
412 for C<stale_revision>, 428 for C<row_revision_required> and C<expected_version_required>, 501 for
C<unsupported_scope_predicate> (a tenant-scoped MySQL/MariaDB upsert), otherwise 422), C<code>,
C<message> and C<details>.
C<transaction_outcome_unknown> (the connection was lost at C<COMMIT>, so the write
may have been saved) is always a 500 with a fixed message and the details
C<< {"transaction_state": "unknown"} >>, whatever the handler gives.
If a handler dies, the response is a 500 C<handler_failed> without the
exception text, so convert expected L<Selecto::Error>s into
C<['error', ...]> yourself:

  use Scalar::Util qw(blessed);

  my $guard = sub {
      my ($code) = @_;
      my $data;
      my $ok = eval { $data = $code->(); 1 };
      my $e = $@;
      return ['ok', $data] if $ok;
      die $e unless blessed($e) && $e->isa('Selecto::Error');
      return ['error', {status => Selecto::API::error_status($e->code, $e->details), code => $e->code,
          message => $e->message, details => $e->details}];
  };

Successful JSON responses are C<< {"ok": true, "data": ...} >> and errors
C<< {"ok": false, "error": {"code", "message", "details"}} >>, encoded as
canonical JSON (sorted keys, fixed escaping). Canonical JSON has no floating
point numbers: exact decimals must be strings, and a float anywhere in a
handler result produces a 500 C<non_canonical_value>.

=head2 Read clock

A C<POST /query> body may contain C<< as_of => '2026-03-15' >> (or an ISO
timestamp). The router validates it; L<Selecto::API::EngineHandler/query>
applies it to the query and echoes it at C<data.meta.as_of>. See
L<Selecto::Query/as_of> for accepted forms and date/timezone semantics.
The five symbolic tokens listed there resolve once against the trusted host
clock in the query timezone (UTC by default). Token reads echo the original
token and resolved calendar date at C<data.meta.as_of> and C<data.meta.as_of_date>.
It changes relative reads only; write timestamps retain the real clock.
Custom query callbacks must apply this field themselves, normally through
C<EngineHandler>. No metadata field is added when the setting is absent.

=head2 Response formats

Query responses default to JSON. Pass the C<Accept> header as C<accept>, or
an explicit C<?format=> value as C<response_format> (which wins), to get
C<csv>, C<tsv> or C<xlsx>. CSV and TSV start with a header row, end every
row with CRLF and encode nested values as canonical JSON cells. A cell that
starts with a tab, CR or LF, or with C<=>, C<+>, C<-> or C<@> after any
leading whitespace, gets a leading C<'>; a cell is quoted when it contains
the separator, a quote, a tab, CR, LF or any non-ASCII character (never for
a space alone). These are the certified C<api_export_rules>. For decimals at
their column scale, have the query handler pass C<< export_scalars => 1 >> to
L<Selecto::API::EngineHandler/query>. XLSX writes text as strings, never
formulas. Other routes answer only JSON (406
C<response_format_not_acceptable>). C<download_filename> must be a safe
basename of at most 160 characters ending in the format's extension.

=head2 openapi_document, manifest

The generated OpenAPI document and the API manifest (domain identity and
route list), built from the domain the first time each is asked for, so a
request that serves neither (a query, write or resource) does not pay for
them. A host that adds to them changes the copy this object then keeps. The document's C<x-selecto.fields> lists the public fields a query
may name, including v3 association paths that use each association at most once. Each entry has C<path> and
C<type>, and the column's C<label>, C<description>, C<synonyms> and C<unit>
when it has them. Internal and redacted fields are never listed, so a governed
domain publishes only what its caller may use. Two more keys appear only when
declared: C<x-selecto.associations> lists C<{name, synonyms}> for each root
association that declares synonyms, by name, and C<x-selecto.synonyms> holds
the domain's own synonyms. Hidden v3 associations and all fields behind
them are omitted.

A v3 host bounds path expansion by C<max_response_nodes> and
C<max_response_bytes>. Direct C<openapi> or C<openapi_document> calls throw
C<api_result_limit_exceeded> when expansion exceeds that budget. The HTTP
OpenAPI route responds with 422 for that refusal or when the encoded v3
document exceeds C<max_response_bytes>. No partial document is served.

=head2 error_status

  my $status = Selecto::API::error_status($code, $details);

A function (not a method) that returns the HTTP status for a refusal code:
403 for C<hidden_field> (a query names a field the domain withholds) and
C<missing_tenant_scope> (the engine has no trusted tenant boundary for a
C<tenant_field> domain) and C<operation_forbidden> (the domain forbids what
the request asks, such as a nested child field that is not insertable), 404 for C<resource_not_found>, 412 for C<stale_revision>,
428 for C<row_revision_required> and C<expected_version_required>, 500 for C<invalid_connection> and
C<transaction_outcome_unknown>, 501 for
C<unsupported_scope_predicate>, 503 for C<database_deadlock_detected> or
C<database_lock_timeout>, and 422 for other codes. C<$details>, the error's
own details, is optional; with it, C<write_operation_not_enabled> is 403 when
C<< $details->{issue} >> is C<nested_delta_op_not_allowed> (a child delta
operation that the relationship does not allow) and 422 otherwise. L</request>
uses this function, with the details, when a handler error has no C<status>.

=head2 canonical_json

  my $bytes = Selecto::API::canonical_json($value);

A function (not a method) that encodes a value as Selecto Canonical JSON v1
bytes, throwing C<non_canonical_value> for floats and other values it cannot
represent exactly.

=head2 Host privacy and resource policy

C<debug_sql> and C<publish_domain> default to C<0>. Each accepts a trusted
C<0>/C<1> flag or a callback receiving the host request and returning exactly
C<1> to authorize it. Request parameters do not modify either setting. Callback
exceptions deny access. Default responses omit diagnostic SQL and parameter
metadata and suppress arbitrary handler-error messages and causes. Business rows
and returning values are application data and must not contain host diagnostics.

C<GET .../domain> requires publication authorization and then returns the full
canonical contract. C<limits> accepts a trusted L<Selecto::Limits>; all successful
representations obey C<max_response_bytes>, and XLSX generation additionally
reserves C<max_response_temp_bytes>. Small constant error envelopes may exceed
an unusually tiny successful-response limit.

=head1 SEE ALSO

L<Selecto>, L<Selecto::API::EngineHandler>, L<Selecto::API::ResultFormatter>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
