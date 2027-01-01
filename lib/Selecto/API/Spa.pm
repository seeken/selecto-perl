package Selecto::API::Spa;

use 5.034;
use strict;
use warnings;

use Mojo::Base -base, -signatures;
use B                           ();
use JSON::PP                    ();
use List::Util                  qw(max min);
use Math::BigFloat              ();
use Math::BigInt                ();
use Scalar::Util                qw(blessed);
use Selecto::API::ColumnLimits  ();
use Selecto::API::EngineHandler ();
use Selecto::Error              ();
use Selecto::ExactMath          ();
use Selecto::ReadScope          ();
use Selecto::API::Spa::Wire     ();
use Storable                    qw(dclone);
use Time::HiRes                 qw(clock_gettime CLOCK_MONOTONIC);

# The Selecto SPA explorer protocol (selecto.spa.*/v1) over the canonical
# API's query handler: this module validates explorer requests against the
# host's descriptor, translates them into canonical query bodies and shapes
# the canonical results into explorer responses. Field validation, filter
# translation, selection and execution are the canonical handler's.

our $QUERY_REQUEST  = 'selecto.spa.query-request/v1';
our $QUERY_RESPONSE = 'selecto.spa.query-response/v1';
our $ERROR          = 'selecto.spa.error/v1';
our $DESCRIPTOR     = 'selecto.spa.domain-descriptor/v1';

# Request limits; the defaults are the builder explorer contract's.
my %DEFAULT_LIMITS = (
    selected         => 5,
    columns          => 20,
    alias            => 80,
    order_by         => 6,
    group_by         => 3,
    aggregates       => 8,
    filter_rules     => 50,
    filter_depth     => 3,
    in_values        => 100,
    text             => 255,
    page_number      => 10_000,
    page_size        => 500,
    groups           => 1000,
    max_graph_series => 12,
);
my %FORMATS = map { $_ => 1 }
  qw(number plain percent date_short date_medium date_long
  datetime_short datetime_medium time_short time_medium yes_no);
my %FUNCTION_LABEL = (
    count           => 'Count',
    count_distinct  => 'Distinct count',
    sum             => 'Sum',
    avg             => 'Average',
    min             => 'Min',
    max             => 'Max',
    true_count      => 'True count',
    false_count     => 'False count',
    true_percentage => 'True percentage'
);
my %ADDITIVE_AGGREGATE =
  map { $_ => 1 } qw(count sum min max true_count false_count);
my %COUNT_AGGREGATE =
  map { $_ => 1 } qw(count count_distinct true_count false_count);

# Explorer operator => canonical filter operator.
my %OPERATOR = (
    equals                => 'eq',
    not_equals            => 'ne',
    greater_than          => 'gt',
    greater_than_or_equal => 'gte',
    less_than             => 'lt',
    less_than_or_equal    => 'lte',
    between               => 'between',
    in                    => 'in',
    not_in                => 'not_in',
    contains              => 'text_contains',
    contains_ci           => 'text_contains_ci',
    starts_with           => 'starts_with',
    starts_with_ci        => 'starts_with_ci',
    ends_with             => 'ends_with',
    ends_with_ci          => 'ends_with_ci',
    on                    => 'on',
    is_null               => 'is_null',
    is_not_null           => 'not_null',
    date_shortcut         => 'date_shortcut',
);
my %NUMERIC = map { $_ => 1 } qw(integer decimal number float);

has 'domains';
has 'default_timezone';
has 'today';
has 'services';

sub _export_limit ( $self, $name, $default, @value ) {
    if (@value) {
        _host_error("$name must be a positive bounded integer")
          unless defined( $value[0] )
          && !ref( $value[0] )
          && $value[0] =~ /\A[1-9][0-9]{0,8}\z/;
        $self->{$name} = $value[0];
        return $self;
    }
    return exists( $self->{$name} ) ? $self->{$name} : $default;
}

sub max_export_rows ( $self, @value ) {
    $self->_export_limit( 'max_export_rows', 10_000, @value );
}

sub max_export_bytes ( $self, @value ) {
    $self->_export_limit( 'max_export_bytes', 16_777_216, @value );
}

sub max_cached_domains ( $self, @value ) {
    if (@value) {
        _host_error('max_cached_domains must be an integer between 1 and 1024')
          unless defined( $value[0] )
          && !ref( $value[0] )
          && $value[0] =~ /\A[1-9][0-9]{0,3}\z/
          && $value[0] <= 1024;
        $self->{max_cached_domains} = 0 + $value[0];
        return $self;
    }
    return
      exists( $self->{max_cached_domains} ) ? $self->{max_cached_domains} : 64;
}
has base_path           => '/api/selecto';
has unavailable_message => 'The database is unavailable';

# Limits and the compiled handler form one configuration. Rebuild the API to
# change them; callers receive a copy so nested mutation cannot bypass admission.
sub limits ( $self, @value ) {
    if (@value) {
        _host_error('limits are fixed after construction') if $self->{handler};
        _host_error('limits must be a hash') unless ref( $value[0] ) eq 'HASH';
        $self->{limits} = dclone( $value[0] );
        return $self;
    }
    _host_error('limits must be a hash')
      if exists( $self->{limits} ) && ref( $self->{limits} ) ne 'HASH';
    return dclone( $self->{limits} // {} );
}

sub new ( $class, @args ) {
    my $self = $class->SUPER::new(@args);
    $self->max_export_rows( $self->max_export_rows );
    $self->max_export_bytes( $self->max_export_bytes );
    $self->max_cached_domains( $self->max_cached_domains );
    _host_error('limits must be a hash') unless ref( $self->limits ) eq 'HASH';
    my %limits = ( %DEFAULT_LIMITS, %{ $self->limits } );
    for my $name ( keys %limits ) {
        _host_error("unknown limit $name") unless exists $DEFAULT_LIMITS{$name};
        _host_error("limit $name must be a positive integer")
          unless defined( $limits{$name} )
          && !ref( $limits{$name} )
          && $limits{$name} =~ /\A[1-9][0-9]*\z/;
    }
    $self->limits( \%limits );
    my $domains = $self->domains;
    _host_error('domains must be a non-empty array')
      unless ref($domains) eq 'ARRAY' && @$domains;
    my ( %by_id, @domain_order );
    $self->{_fp_cache}       = {};
    $self->{_fp_cache_order} = [];
    for my $entry (@$domains) {
        _host_error('each domain needs a descriptor and an engine')
          unless ref($entry) eq 'HASH';
        my $is_resolve     = ref( $entry->{resolve} ) eq 'CODE';
        my $has_engine_obj = blessed( $entry->{engine} )
          && $entry->{engine}->isa('Selecto::Engine');
        my $has_engine_cb = ref( $entry->{engine} ) eq 'CODE';
        my $has_config =
          blessed( $entry->{config} ) && $entry->{config}->can('id');
        my $has_static_domain = $has_engine_obj
          || ( blessed( $entry->{domain} )
            && $entry->{domain}->isa('Selecto::Domain') );
        my $is_dynamic = $is_resolve
          || (
            !$has_static_domain
            && (
                $has_engine_cb
                || (   $has_config
                    && $self->services
                    && $self->services->can('resolve_domain') )
            )
          );

        if ($is_dynamic) {
            my $id =
              defined( $entry->{id} )
              && !ref( $entry->{id} ) ? $entry->{id}
              : ref( $entry->{descriptor} ) eq 'HASH'
              && _is_string( $entry->{descriptor}{id} )
              ? $entry->{descriptor}{id}
              : $has_config ? $entry->{config}->id
              :               undef;
            _host_error('a dynamic domain entry needs an id')
              unless _is_string($id) && length($id);
            _host_error("duplicate domain $id") if $by_id{$id};
            my $spec = { %$entry, id => $id };
            $spec->{descriptor} = dclone( $entry->{descriptor} )
              if ref( $entry->{descriptor} ) eq 'HASH';
            $by_id{$id} = {
                id         => $id,
                dynamic    => 1,
                spec       => $spec,
                resolve    => $entry->{resolve},
                engine     => $entry->{engine},
                descriptor => $spec->{descriptor},
            };
            push @domain_order, $id;
            next;
        }

        _host_error('each domain needs a descriptor and an engine')
          unless ref( $entry->{descriptor} ) eq 'HASH'
          && ( $has_engine_cb || $has_engine_obj );
        my $descriptor = dclone( $entry->{descriptor} );
        $entry = { %$entry, descriptor => $descriptor };
        _host_error('descriptor must be a selecto.spa domain descriptor')
          unless ( $descriptor->{schema} // '' ) eq $DESCRIPTOR
          && _is_string( $descriptor->{id} )
          && ref( $descriptor->{fields} ) eq 'ARRAY';
        _host_error("duplicate domain $descriptor->{id}")
          if $by_id{ $descriptor->{id} };
        my $domain =
          $has_engine_obj ? $entry->{engine}->domain : $entry->{domain};
        _host_error('an engine factory needs its domain')
          unless blessed($domain) && $domain->isa('Selecto::Domain');
        my $compiled = $self->_compile_entry( $entry, $domain, $descriptor );
        $compiled->{engine} = $entry->{engine};
        $by_id{ $descriptor->{id} } = $compiled;
        push @domain_order, $descriptor->{id};
    }
    $self->{by_id}        = \%by_id;
    $self->{domain_order} = \@domain_order;
    my $limits = $self->limits;
    $self->{handler} = Selecto::API::EngineHandler->new(
        default_timezone     => $self->default_timezone,
        today                => $self->today,
        filter_groups        => 1,
        aggregate_selections => 1,
        explorer_extensions  => 1,
        _host_fields         => 1,
        max_filters          => $limits->{filter_rules},
        max_filter_values    => $limits->{in_values},
        max_filter_depth     => $limits->{filter_depth} + 1,
        max_orders           => $limits->{order_by} + 1,
        max_fields           => max(
            $limits->{selected}, $limits->{columns},
            $limits->{group_by} + $limits->{aggregates}
        ),
        max_limit     => max( $limits->{page_size}, $limits->{groups} ),
        default_limit => $limits->{page_size},
        max_offset    => ( $limits->{page_number} - 1 ) * $limits->{page_size},
    );
    Selecto::API::Spa::Wire->configure($self);
    return $self;
}

sub _compile_entry ( $self, $spec, $domain, $descriptor ) {
    $descriptor = dclone($descriptor);
    _host_error('descriptor must be a selecto.spa domain descriptor')
      unless ref($descriptor) eq 'HASH'
      && ( $descriptor->{schema} // '' ) eq $DESCRIPTOR
      && _is_string( $descriptor->{id} )
      && ref( $descriptor->{fields} ) eq 'ARRAY';
    my %fields;
    for my $field ( @{ $descriptor->{fields} } ) {
        _host_error('descriptor fields need an id and a type')
          unless ref($field) eq 'HASH'
          && _is_string( $field->{id} )
          && _is_string( $field->{type} );
        my $selector = _selector($field);

        # Advertising a field is not authority to read it: the canonical
        # handler refuses internal fields, and so does the descriptor.
        _host_error(
            "descriptor field $field->{id} is not a public domain field")
          unless eval { $domain->resolve($selector); 1 }
          && $domain->field_is_public($selector);
        my $metadata = $domain->_field_metadata_view($selector);
        if ( ref( $metadata->{value_tones} ) eq 'ARRAY' ) {
            $field->{metadata}{valueTones} = dclone( $metadata->{value_tones} );
        }
        $field->{selectable} = JSON::PP::false
          unless Selecto::API::ColumnLimits::selectable($metadata);
        for my $list (
            [ filterOperators => \&Selecto::API::ColumnLimits::comparable ],
            [
                aggregateFunctions => \&Selecto::API::ColumnLimits::aggregatable
            ]
          )
        {
            my ( $key, $permits ) = @$list;
            $field->{$key} =
              [ grep { $permits->( $metadata, $_ ) } @{ $field->{$key} } ]
              if ref( $field->{$key} ) eq 'ARRAY';
        }
        $field->{aggregatable} = JSON::PP::false
          if $field->{aggregatable} && !@{ $field->{aggregateFunctions} // [] };
        $fields{ $field->{id} } = { %$field, selector => $selector };
    }
    my $compiled = {
        spec        => $spec,
        domain      => $domain,
        descriptor  => $descriptor,
        fields      => \%fields,
        primary_key => $domain->primary_key,
    };
    Selecto::API::Spa::Wire->configure_entry( $self, $compiled );
    return $compiled;
}

sub domain_ids ($self) {
    return [ @{ $self->{domain_order} // [] } ];
}

sub resolve_entry ( $self, $id, $context = undef ) {
    Selecto::API::Spa::Wire->refuse( 404, 'domain_not_found',
        'Domain not found.' )
      unless _is_string($id) && $self->{by_id}{$id};
    my $entry = $self->{by_id}{$id};
    return $entry unless $entry->{dynamic};

    my $opt_key =
      ref($context) eq 'HASH' && ref( $context->{query_options} ) eq 'HASH'
      ? JSON::PP->new->canonical->utf8->encode( $context->{query_options} )
      : '';
    my $req_key = "$id\0$opt_key";
    if (   ref($context) eq 'HASH'
        && ref( $context->{_spa_resolved} ) eq 'HASH'
        && $context->{_spa_resolved}{$req_key} )
    {
        return $context->{_spa_resolved}{$req_key};
    }

    my ( $engine, $domain, $custom_desc );
    if ( $entry->{resolve} ) {
        my $res = $entry->{resolve}->( $context, $self );
        if ( blessed($res) && $res->isa('Selecto::Engine') ) {
            ( $engine, $domain ) = ( $res, $res->domain );
        }
        elsif ( ref($res) eq 'HASH' ) {
            $engine = $res->{engine};
            $domain = $res->{domain} // (
                blessed($engine)
                  && $engine->isa('Selecto::Engine')
                ? $engine->domain
                : undef
            );
            $custom_desc = $res->{descriptor};
        }
        else {
            _host_error(
'resolve callback must return a Selecto::Engine or {domain, engine}'
            );
        }
    }
    elsif ( $entry->{engine} ) {
        $engine = $entry->{engine}->($context);
        $domain = blessed($engine)
          && $engine->isa('Selecto::Engine') ? $engine->domain : undef;
    }
    elsif ( $self->services && $self->services->can('resolve_domain') ) {
        my $res = $self->services->resolve_domain( $self, $entry, $context );
        if ( blessed($res) && $res->isa('Selecto::Engine') ) {
            ( $engine, $domain ) = ( $res, $res->domain );
        }
        elsif ( ref($res) eq 'HASH' ) {
            $engine = $res->{engine};
            $domain = $res->{domain} // (
                blessed($engine)
                  && $engine->isa('Selecto::Engine')
                ? $engine->domain
                : undef
            );
            $custom_desc = $res->{descriptor};
        }
    }

    _host_error('engine factory returned a different domain')
      unless blessed($engine)
      && $engine->isa('Selecto::Engine')
      && blessed($domain)
      && $domain->isa('Selecto::Domain')
      && $engine->domain->fingerprint eq $domain->fingerprint;

    my $fp_key = "$id\0" . $domain->fingerprint;
    my $cached;
    if (
          !defined($custom_desc)
        && ref( $entry->{descriptor} ) ne 'CODE'
        && !(
               $self->services
            && $self->services->can('descriptor_cache_bypass')
            && $self->services->descriptor_cache_bypass( $entry, $context )
        )
      )
    {
        $cached = $self->{_fp_cache}{$fp_key};
    }
    if ( !$cached ) {
        my $desc =
          defined($custom_desc) ? $custom_desc
          : ref( $entry->{descriptor} ) eq 'CODE'
          ? $entry->{descriptor}->( $domain, $context, $entry->{spec} )
          : ref( $entry->{descriptor} ) eq 'HASH' ? $entry->{descriptor}
          : ( $self->services && $self->services->can('build_descriptor') )
          ? $self->services->build_descriptor( $self, $entry, $domain,
            $context )
          : undef;
        _host_error("dynamic domain $id produced no descriptor")
          unless ref($desc) eq 'HASH';
        $desc = { %$desc, id => $id } unless defined $desc->{id};
        _host_error("dynamic domain $id descriptor id mismatch")
          unless ( $desc->{id} // '' ) eq $id;
        my $compiled = $self->_compile_entry( $entry->{spec}, $domain, $desc );
        if ( !defined($custom_desc) && ref( $entry->{descriptor} ) ne 'CODE' ) {
            my $max = $self->max_cached_domains;
            if ( !exists( $self->{_fp_cache}{$fp_key} )
                && @{ $self->{_fp_cache_order} } >= $max )
            {
                my $evict = shift @{ $self->{_fp_cache_order} };
                delete $self->{_fp_cache}{$evict};
            }
            push @{ $self->{_fp_cache_order} }, $fp_key
              unless exists $self->{_fp_cache}{$fp_key};
            $self->{_fp_cache}{$fp_key} = $compiled;
        }
        $cached = $compiled;
    }

    my $resolved = {
        %$cached,
        spec    => $entry->{spec},
        engine  => $engine,
        dynamic => 1,
    };
    $context->{_spa_resolved}{$req_key} = $resolved if ref($context) eq 'HASH';
    return $resolved;
}

sub descriptors ( $self, $context = undef ) {
    return [
        map { dclone( $self->resolve_entry( $_, $context )->{descriptor} ) }
          @{ $self->{domain_order} } ];
}

sub descriptor ( $self, $id, $context = undef ) {
    return undef unless _is_string($id) && $self->{by_id}{$id};
    my $entry = $self->resolve_entry( $id, $context );
    return $entry ? dclone( $entry->{descriptor} ) : undef;
}

# {method, path, body, context} => {status, json}. context is passed to an
# engine factory.
sub request ( $self, $request ) {
    my $response =
      eval { Selecto::API::Spa::Wire->dispatch( $self, $request ) };
    return $response if $response;
    my $error = $@;
    return Selecto::API::Spa::Wire->failure( $self, $error ) if $error;
    return { status => 404, json => _error( 'not_found', 'Not found.' ) };
}

sub query ( $self, $body, $context = undef ) {
    return $self->_query( $body, $context, {} );
}

sub count ( $self, $body, $context = undef ) {
    return $self->_query( $body, $context, { count_only => 1 } );
}

# Trusted internal planning options never come from a wire request.
sub _query ( $self, $body, $context, $options ) {
    _invalid('Unsupported query')
      unless _is_hash($body)
      && _is_string( $body->{schema} )
      && $body->{schema} eq $QUERY_REQUEST
      && _is_string( $body->{domainId} )
      && $self->{by_id}{ $body->{domainId} }
      && _is_string( $body->{view} )
      && $body->{view} =~ /\A(?:detail|aggregate|graph)\z/;
    my $raw_entry = $self->{by_id}{ $body->{domainId} };
    if ( ref( $body->{state} ) eq 'HASH'
        && exists( $body->{state}{queryOptions} ) )
    {
        _invalid('Invalid query options')
          unless ref( $body->{state}{queryOptions} ) eq 'HASH';
    }
    if ( $self->services && $self->services->can('prepare_query_context') ) {
        $context =
          $self->services->prepare_query_context( $self, $raw_entry, $body,
            $context );
    }
    my $domain = $self->resolve_entry( $body->{domainId}, $context );
    if ( $self->services ) {
        my $overlaid = $self->services->descriptor( $self, $domain, $context );
        my %fields   = %{ $domain->{fields} };
        for my $f ( @{ $overlaid->{fields} // [] } ) {
            next
              unless ref($f) eq 'HASH'
              && defined( $f->{id} )
              && exists( $fields{ $f->{id} } );
            $fields{ $f->{id} } = {
                %{ $fields{ $f->{id} } },
                %$f, selector => $fields{ $f->{id} }{selector}
            };
        }
        $domain = { %$domain, descriptor => $overlaid, fields => \%fields };
    }
    Selecto::API::Spa::Wire->validate_fields( $self, $domain, $body );
    my $limits = $self->limits;
    my $state =
      ref( $body->{state} ) eq 'HASH'
      ? dclone( $body->{state} )
      : $body->{state};
    _invalid('Invalid state') unless _is_hash($state);
    Selecto::API::Spa::Wire->validate_state( $self, $domain, $body );
    my $filter =
      defined( $body->{filters} )
      ? $self->_group( $domain, $body->{filters}, 0, \( my $rules = 0 ) )
      : undef;
    Selecto::API::Spa::Wire->prepare_detail( $self, $domain, $state )
      if $body->{view} eq 'detail';
    my $page = $body->{page} // { number => 1, size => 30 };
    _invalid('Invalid page') unless _is_hash($page);
    my ( $number, $size ) = ( $page->{number} // 1, $page->{size} // 30 );
    _invalid('Invalid page')
      unless _is_integer($number)
      && $number >= 1
      && _is_integer($size)
      && $size >= 1;
    Selecto::API::Spa::Wire->refuse(
        422,
        'page_limit_exceeded',
        'Page number cannot exceed '
          . _format_count( $limits->{page_number} ) . '.',
        { limit => 0 + $limits->{page_number} },
    ) if $number > $limits->{page_number};
    Selecto::API::Spa::Wire->refuse(
        422,
        'page_limit_exceeded',
        'Page size cannot exceed '
          . _format_count( $limits->{page_size} )
          . ' rows.',
        { limit => 0 + $limits->{page_size} },
    ) if $size > $limits->{page_size};
    Selecto::API::Spa::Wire->refuse(
        422, 'page_limit_exceeded',
        'Page offset exceeds the limit.',
        { limit => 100_000 },
    ) if ( $number - 1 ) * $size > 100_000;
    my $orders = $state->{orderBy} // [];
    _invalid('Invalid order') unless ref($orders) eq 'ARRAY';
    Selecto::API::Spa::Wire->refuse(
        422,
        'too_many_sorts',
        'You can sort by at most '
          . _format_count( $limits->{order_by} )
          . ' fields.',
        { limit => 0 + $limits->{order_by}, count => scalar(@$orders) },
    ) if @$orders > $limits->{order_by};
    _invalid('Invalid order')
      if grep {
             !_is_hash($_)
          || !_is_string( $_->{direction} // 'asc' )
          || ( $_->{direction} // 'asc' ) !~ /\A(?:asc|desc)\z/
      } @$orders;
    my $engine = $options->{clock_engine} // (
        ref( $domain->{engine} ) eq 'CODE'
        ? $domain->{engine}->($context)
        : $domain->{engine}
    );
    _host_error('engine factory returned a different domain')
      unless blessed($engine)
      && $engine->isa('Selecto::Engine')
      && $engine->domain->fingerprint eq $domain->{domain}->fingerprint;
    $engine = $engine->assert_tenant_boundary( access => 'read' );
    if (  !$options->{validate_only}
        && $engine->adapter->can('_bounded_clock_scope_needed')
        && $engine->adapter->_bounded_clock_scope_needed )
    {
        {
            local $Selecto::ReadScope::READ =
              Selecto::ReadScope::frame( $engine->adapter );
            local $engine->adapter->{_selecto_clock_preflight} = 1;
            $self->_query( $body, $context,
                { %$options, clock_engine => $engine, validate_only => 1 } );
        }
        return $engine->adapter->_guarded_read(
            Selecto::Statement->new(
                sql          => 'SELECT 1',
                params       => [],
                columns      => [],
                adapter_name => $engine->adapter->name
            ),
            sub {
                $self->_query( $body, $context,
                    { %$options, clock_engine => $engine } );
            }
        );
    }
    local $Selecto::ReadScope::READ =
      Selecto::ReadScope::frame( $engine->adapter );
    my $presentation =
      ref( $body->{presentation} ) eq 'HASH' ? $body->{presentation} : {};
    my $req_timezone =
      defined( $presentation->{timezone} )
      ? $presentation->{timezone}
      : ( $domain->{descriptor}{asOf}{defaultTimezone} // undef );
    my $req_as_of =
        defined( $presentation->{asOf} ) ? $presentation->{asOf}
      : defined( $state->{asOf} )        ? $state->{asOf}
      :                                    undef;
    _invalid('Invalid timezone')
      if defined($req_timezone) && !_is_string($req_timezone);
    _invalid('Invalid asOf') if defined($req_as_of) && !_is_string($req_as_of);
    local $engine->adapter->{_selecto_read_clock} =
      $engine->adapter->read_clock(
        default_timezone => $req_timezone // $self->default_timezone,
        today            => $self->today
      );
    my $library     = Selecto::API::Spa::Wire->library( $domain, $state );
    my $capture_sql = !$options->{validate_only}
      && (
        ( $self->services && $self->services->can('show_sql_allowed') )
        ? $self->services->show_sql_allowed( $self, $domain, $context )
        : ( $domain->{spec}{show_sql} ? 1 : 0 )
      );
    my $defer_count =
         !$options->{count_only}
      && !$options->{validate_only}
      && exists( $body->{deferCount} )
      && _is_true( $body->{deferCount} ) ? 1 : 0;
    my $started = $capture_sql ? clock_gettime(CLOCK_MONOTONIC) : undef;
    my $run     = {
        engine  => $engine,
        filters =>
          [ ( $filter ? $filter : () ), @{ $options->{filters} // [] } ],
        library       => $library,
        validate_only => $options->{validate_only},
        capture_sql   => $capture_sql,
        debug         => ( $capture_sql ? {} : undef ),
        defer_count   => $defer_count,
        count_only    => $options->{count_only} ? 1 : 0,
        ( defined($req_timezone) ? ( timezone => $req_timezone ) : () ),
        ( defined($req_as_of)    ? ( as_of    => $req_as_of )    : () )
    };
    my $page_info = { number => 0 + $number, size => 0 + $size };

    if ( $options->{count_only} ) {
        Selecto::API::Spa::Wire->refuse( 422, 'unsupported_deferred_count',
            'Deferred count is only supported for detail queries.',
        ) unless $body->{view} eq 'detail';
        return $self->_detail_count( $domain, $run, $state, $started );
    }
    my $result =
        $body->{view} eq 'detail'
      ? $self->_detail( $domain, $run, $state, $orders, $page_info )
      : $self->_aggregate( $domain, $run, $body->{view}, $state, $orders,
        $page_info );
    if ( $body->{view} eq 'graph' ) {
        require Selecto::API::Spa::Graph;
        Selecto::API::Spa::Graph->shape( $domain, $body, $result,
            $limits->{max_graph_series} );
    }
    Selecto::API::Spa::Wire->color( $body, $result );
    if (   $capture_sql
        && ref( $run->{debug} ) eq 'HASH'
        && keys %{ $run->{debug} } )
    {
        my $elapsed_ms = sprintf( '%.2f',
            ( clock_gettime(CLOCK_MONOTONIC) - $started ) * 1000 ) + 0;
        $result->{debug} = {
            %{ $run->{debug} },
            timings  => { totalMs => $elapsed_ms },
            rowCount => scalar( @{ $result->{rows} // [] } ),
        };
    }
    if (  !$options->{validate_only}
        && $self->services
        && $self->services->can('results_note') )
    {
        my $note =
          $self->services->results_note( $self, $domain, $body, $result,
            $context );
        $result->{resultsNote} = "$note"
          if defined($note) && !ref($note) && length("$note");
    }
    return $result;
}

sub _detail_count ( $self, $domain, $run, $state, $started ) {
    my $fields   = $domain->{fields};
    my $internal = $state->{_internal_fields} // {};
    my $selected = $state->{selected};
    my $nest     = !exists( $state->{preventDenormalization} )
      || $state->{preventDenormalization};
    my ( $is_nested, @joined ) = (0);
    for my $entry (
        (
            map { [ $_, 'selectable' ] }
            ref($selected) eq 'ARRAY' ? @$selected : ()
        ),
        map { [ $_->{field}, 'sortable' ] } @{ $state->{orderBy} // [] }
      )
    {
        my ( $id, $role ) = @$entry;
        my $f =
          _is_string($id) ? ( $fields->{$id} // $internal->{$id} ) : undef;
        next unless $f;
        if (
               $nest
            && $role eq 'selectable'
            && grep { $_->cardinality eq 'many' } @{
                $domain->{domain}->resolve( $f->{selector} )->{associations}
                  // []
            }
          )
        {
            $is_nested = 1;
        }
        elsif ( $internal->{$id} || _allows( $f, $role ) ) {
            push @joined, $f->{selector};
        }
    }

    # An inner join leaves rows out, so the total needs the joins of the page.
    local $run->{joined} = \@joined;
    my $count_res = $self->_run(
        $run,
        {
            select => [
                $is_nested
                ? {
                    aggregate => 'count_distinct',
                    field     => $domain->{primary_key},
                    alias     => 'total'
                  }
                : { aggregate => 'count', alias => 'total' }
            ],
            limit => 1,
        },
        'count',
    );
    my $total = 0 + ( $count_res->{rows}[0][0] // 0 );
    my %out   = (
        schema    => 'selecto.spa.query-count/v1',
        totalRows => $total,
    );
    if (   $run->{capture_sql}
        && ref( $run->{debug} ) eq 'HASH'
        && keys %{ $run->{debug} } )
    {
        my $elapsed_ms = sprintf( '%.2f',
            ( clock_gettime(CLOCK_MONOTONIC) - $started ) * 1000 ) + 0;
        $out{debug} =
          { %{ $run->{debug} }, timings => { totalMs => $elapsed_ms } };
    }
    return \%out;
}

sub _detail ( $self, $domain, $run, $state, $orders, $page ) {
    my ( $fields, $limits ) = ( $domain->{fields}, $self->limits );
    my $internal = $state->{_internal_fields} // {};
    my $known    = sub ($id) { _is_string($id) && $fields->{$id} };
    my $known_select =
      sub ($id) { _is_string($id) && ( $fields->{$id} || $internal->{$id} ) };
    my $field_for    = sub ($id) { $fields->{$id} // $internal->{$id} };
    my $hidden_count = scalar( keys %{ $state->{_hidden} // {} } );
    my $selected     = $state->{selected};
    my %seen;
    _invalid('Invalid selection')
      unless ref($selected) eq 'ARRAY' && @$selected >= 1;
    Selecto::API::Spa::Wire->refuse(
        422,
        'too_many_columns',
        'You can select at most '
          . _format_count( $limits->{selected} )
          . ' columns.',
        { limit => 0 + $limits->{selected} },
    ) if @$selected > $limits->{selected} + $hidden_count;
    _invalid('Invalid selection')
      if grep {
             !$known_select->($_)
          || !_allows( $field_for->($_), 'selectable' )
          || $seen{$_}++
      } @$selected;
    my @occurrences = map { +{ field => $_ } } @$selected;
    if (  !defined( $state->{columns} )
        && ref( $state->{fieldConfigs} ) eq 'HASH' )
    {
        @occurrences =
          map { +{ field => $_, %{ $state->{fieldConfigs}{$_} // {} } } }
          @$selected;
    }
    if ( defined $state->{columns} ) {
        my $columns = $state->{columns};
        _invalid('Invalid columns')
          unless ref($columns) eq 'ARRAY' && @$columns >= 1;
        Selecto::API::Spa::Wire->refuse(
            422,
            'too_many_columns',
            'You can display at most '
              . _format_count( $limits->{columns} )
              . ' columns.',
            { limit => 0 + $limits->{columns} },
        ) if @$columns > $limits->{columns} + $hidden_count;
        for my $column (@$columns) {
            _invalid('Invalid column')
              unless _is_hash($column)
              && $known_select->( $column->{field} )
              && ( !defined( $column->{alias} )
                || $self->_valid_label( $column->{alias} ) )
              && (
                !defined( $column->{format} )
                || ( _is_string( $column->{format} )
                    && $FORMATS{ $column->{format} } )
              );
        }
        my %first;
        my @distinct = grep { !$first{$_}++ } map { $_->{field} } @$columns;
        _invalid('Columns must list the selected fields')
          unless @distinct == @$selected
          && !grep { $distinct[$_] ne $selected->[$_] } 0 .. $#distinct;
        @occurrences = @$columns;
    }
    for my $column (@occurrences) {
        _invalid('Invalid column')
          unless _is_hash($column)
          && ( !exists( $column->{alias} )
            || $self->_valid_label( $column->{alias} ) )
          && ( !exists( $column->{format} )
            || _is_string( $column->{format} )
            && $FORMATS{ $column->{format} } );
    }
    for my $order (@$orders) {
        my $ord_field = $order->{field};
        _invalid('Invalid order') unless $known->($ord_field);
        my $f       = $fields->{$ord_field};
        my $is_many = ( ref( $f->{relationship} ) eq 'HASH'
              && ( $f->{relationship}{cardinality} // '' ) eq 'many' ) ? 1 : 0;
        if ( !$is_many ) {
            my $resolved =
              eval { $domain->{domain}->resolve( $f->{selector} ) };
            $is_many = 1
              if $resolved && grep { $_->cardinality eq 'many' }
              @{ $resolved->{associations} // [] };
        }
        Selecto::API::Spa::Wire->refuse( 422, 'invalid_query',
            "To-many field '$ord_field' cannot be used in orderBy." )
          if $is_many;
        _invalid('Invalid order') unless _allows( $f, 'sortable' );
    }
    if ( keys %$internal ) {
        $run = {
            %$run,
            allow_internal_select =>
              { map { $_->{selector} => 1 } values %$internal },
        };
    }
    if ( !exists( $state->{preventDenormalization} )
        || $state->{preventDenormalization} )
    {
        my %many;
        for my $id (@$selected) {
            my $resolved =
              $domain->{domain}->resolve( $field_for->($id)->{selector} );
            my @associations = @{ $resolved->{associations} // [] };
            if ( grep { $_->cardinality eq 'many' } @associations ) {
                Selecto::API::Spa::Wire->refuse(
                    422,
                    'unsupported_nested_detail',
'Nested detail currently requires a direct to-many relationship.',
                ) unless @associations == 1;
                my ($path) = split /\./, $field_for->($id)->{selector};
                push @{ $many{$path} }, $id;
            }
        }
        return Selecto::API::Spa::Wire->nested_detail( $self, $domain, $run,
            $state, $orders, $page, \@occurrences, \%many )
          if keys %many;
    }
    my @order_by = map {
        +{
            field     => $fields->{ $_->{field} }{selector},
            direction => $_->{direction} // 'asc'
        }
    } @$orders;

    # A unique tie-breaker keeps pages stable.
    push @order_by, { field => $domain->{primary_key}, direction => 'asc' }
      if defined( $domain->{primary_key} )
      && !grep { $_->{field} eq $domain->{primary_key} } @order_by;
    my $result = $self->_run(
        $run,
        {
            select => [
                map {
                    +{
                        field => $field_for->( $selected->[$_] )->{selector},
                        alias => "c$_"
                    }
                } 0 .. $#$selected
            ],
            order_by => \@order_by,
            limit    => $page->{size},
            offset   => ( $page->{number} - 1 ) * $page->{size},
        },
        'data',
    );
    my $has_more = $result->{has_more} ? 1 : 0;
    my ( $total, $count_deferred );
    if ( $run->{defer_count} ) {
        if ($has_more) {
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
            ( map { $field_for->($_)->{selector} } @$selected ),
            map { $_->{field} } @order_by
        ];
        $total = $self->_run(
            $run,
            {
                select => [ { aggregate => 'count', alias => 'total' } ],
                limit  => 1
            },
            'count',
        )->{rows}[0][0];
    }
    my ( %count, @columns );
    for my $occurrence (@occurrences) {
        my $field = $field_for->( $occurrence->{field} );
        my $n     = ++$count{ $field->{id} };
        my $alias = _is_string( $occurrence->{alias} )
          && $occurrence->{alias} =~ /\S/ ? $occurrence->{alias} : undef;
        my $format =
          defined( $occurrence->{format} )
          ? $occurrence->{format}
          : $field->{format};
        push @columns,
          {
            id    => $n == 1 ? $field->{id} : "$field->{id}~$n",
            label => $alias // $field->{label},
            type  => $field->{type},
            (
                defined($format)
                ? ( format => $format )
                : ()
            ),
            ( $n > 1 ? ( field => $field->{id}, occurrence => $n ) : () )
          };
    }
    for my $column (@columns) {
        my $field = $field_for->( $column->{field} // $column->{id} );
        $column->{$_} = dclone( $field->{$_} )
          for grep { ref( $field->{$_} ) } qw(link unit);
        $column->{hidden} = JSON::PP::true
          if $state->{_hidden}{ $column->{field} // $column->{id} };
    }
    my %position = map { $selected->[$_] => $_ } 0 .. $#$selected;
    my @rows     = map {
        my $row = $_;
        +{
            map {
                $columns[$_]{id} =>
                  _wire( $row->[ $position{ $occurrences[$_]{field} } ],
                    $columns[$_]{type} )
            } 0 .. $#columns
        }
    } @{ $result->{rows} };
    return {
        schema  => $QUERY_RESPONSE,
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
            ),
        }
    };
}

sub _aggregate ( $self, $domain, $run, $view, $state, $orders, $page ) {
    my ( $fields, $limits ) = ( $domain->{fields}, $self->limits );
    my $known    = sub ($id) { _is_string($id) && $fields->{$id} };
    my $group_by = $state->{groupBy} // [];
    my %seen;
    _invalid('Invalid groups') unless ref($group_by) eq 'ARRAY';
    Selecto::API::Spa::Wire->refuse(
        422,
        'too_many_group_by_fields',
        'You can group by at most '
          . _format_count( $limits->{group_by} )
          . ' fields.',
        { limit => 0 + $limits->{group_by}, count => scalar(@$group_by) },
    ) if @$group_by > $limits->{group_by};
    _invalid('Invalid groups')
      if grep {
        !$known->($_) || !_allows( $fields->{$_}, 'groupable' ) || $seen{$_}++
      } @$group_by;
    my $requested = $state->{aggregates} // [];
    _invalid('Invalid aggregates') unless ref($requested) eq 'ARRAY';
    Selecto::API::Spa::Wire->refuse(
        422,
        'too_many_aggregates',
        'You can include at most '
          . _format_count( $limits->{aggregates} )
          . ' measures.',
        { limit => 0 + $limits->{aggregates}, count => scalar(@$requested) },
    ) if @$requested > $limits->{aggregates};
    my @aggregates = map {
        my $item = $_;
        _invalid('Invalid aggregate')
          unless _is_hash($item)
          && $known->( $item->{field} )
          && _is_string( $item->{function} )
          && $FUNCTION_LABEL{ $item->{function} }
          && grep { $_ eq $item->{function} }
          @{ $fields->{ $item->{field} }{aggregateFunctions} // [] };
        my $explicit = defined( $item->{alias} )
          && !( _is_string( $item->{alias} ) && $item->{alias} eq '' );
        _invalid('Invalid alias')
          if $explicit && !$self->_valid_label( $item->{alias} );
        my $field = $fields->{ $item->{field} };
        +{
            id => $explicit ? $item->{alias}
            : "$item->{function}_" . ( $item->{field} =~ s/\./_/r ),
            label => $explicit ? $item->{alias}
            : "$FUNCTION_LABEL{$item->{function}} of $field->{label}",
            field    => $field,
            function => $item->{function},
            (
                exists( $item->{ignoreNulls} )
                ? ( ignore_nulls => $item->{ignoreNulls} )
                : ()
            ),
            type => $item->{function} =~ /\A(?:avg|true_percentage)\z/
            ? 'decimal'
            : $item->{function} =~ /\A(?:count|true_count|false_count)/
            ? 'integer'
            : $field->{type}
        };
    } @$requested;
    my %ids;
    _invalid('Duplicate aggregate alias')
      if grep { $ids{ $_->{id} }++ || $fields->{ $_->{id} } } @aggregates;
    _invalid('Choose a group or an aggregate') unless @$group_by || @aggregates;

    # Explorers carry the Detail sort into these views. Match a group field,
    # an aggregate id/alias, or an underlying sortable measure field (resolved
    # to its matching aggregate column); ignore unrelated Detail sorts.
    my %group_set = map { $_ => 1 } @$group_by;
    my @sorts;
    for my $order (@$orders) {
        my $f = $order->{field};
        next unless _is_string($f);
        if ( $group_set{$f} || $ids{$f} ) {
            push @sorts, $order;
        }
        elsif ( my ($matched) = grep { $_->{field}{id} eq $f } @aggregates ) {
            _invalid('Invalid order')
              unless $known->($f) && _allows( $fields->{$f}, 'sortable' );
            push @sorts, { %$order, field => $matched->{id} };
        }
    }
    my %types = (
        (
            map {
                $_ => $state->{groupConfigs}{$_}{format}
                  ? 'text'
                  : $fields->{$_}{type}
            } @$group_by
        ),
        ( map { $_->{id} => $_->{type} } @aggregates )
    );

    # Only the aggregate view shows the grid. A graph that carries the flag
    # in the shared state pages its groups as usual.
    my $grid = Selecto::API::Spa::Wire->grid( $view, $state );
    my $rollup =
         $view eq 'aggregate'
      && _is_true( $state->{rollup} )
      && !$grid
      && @$group_by;

    my @all_groups = map { $fields->{$_}{selector} } @$group_by;
    my ( @all_group_definitions, @all_group_selections );
    my $has_formatted_group = 0;
    for my $i ( 0 .. $#all_groups ) {
        my $config = $state->{groupConfigs}{ $group_by->[$i] } // {};
        _invalid('Invalid group configuration') unless _is_hash($config);
        if ( defined( $config->{format} ) && $config->{format} ne '' ) {
            $has_formatted_group = 1;
            push @all_group_definitions,
              {
                field  => $all_groups[$i],
                alias  => "g$i",
                format => $config->{format}
              };
            push @all_group_selections, { group => "g$i" };
        }
        else {
            push @all_group_definitions, $all_groups[$i];
            push @all_group_selections,
              { field => $all_groups[$i], alias => "g$i" };
        }
    }
    my @agg_selections = map {
        +{
            aggregate => $aggregates[$_]{function},
            field     => $aggregates[$_]{field}{selector},
            alias     => "a$_",
            (
                exists( $aggregates[$_]{ignore_nulls} )
                  && $aggregates[$_]{ignore_nulls}
                ? ( ignore_nulls => 'auto' )
                : ()
            )
        }
    } 0 .. $#aggregates;

    my $adapter = $run->{engine}->adapter;
    my $all_additive =
      !grep { !$ADDITIVE_AGGREGATE{ $_->{function} } } @aggregates;
    my $can_native = $rollup
      && _can_native_rollup( $adapter, $group_by, \@all_groups,
        $has_formatted_group );
    my $prefers_additive = _prefers_additive_rollup($adapter);

    my @merged;
    if ( $rollup && $all_additive && ( $prefers_additive || !$can_native ) ) {

        # Additive in-memory rollup: 1 plain detail-level GROUP BY query,
        # deriving every subtotal prefix and grand total in memory. Preferred
        # over native ROLLUP when the adapter answers true to
        # prefers_additive_rollup (the default, including PostgreSQL, which
        # does not parallelise grouping sets) and used as the 1-query fallback
        # when native ROLLUP is unavailable.
        my $n      = scalar @$group_by;
        my $result = $self->_run(
            $run,
            {
                select   => [ @all_group_selections, @agg_selections ],
                group_by => \@all_group_definitions,
                limit    => $limits->{groups},
            }
        );
        _too_many_groups( $limits->{groups} )
          if $result->{has_more}
          || @{ $result->{rows} } > $limits->{groups};
        my @detail;
        for my $row ( @{ $result->{rows} } ) {
            my %out;
            $out{ $group_by->[$_] } =
              _wire( $row->[$_], $types{ $group_by->[$_] } )
              for 0 .. $n - 1;
            $out{ $aggregates[$_]{id} } =
              _wire( $row->[ $n + $_ ], $aggregates[$_]{type} )
              for 0 .. $#aggregates;
            push @detail, { row => \%out, level => $n };
        }
        if ( !@detail ) {
            push @merged,
              {
                row   => _empty_rollup_total( $group_by, \@aggregates ),
                level => 0
              }
              unless $run->{validate_only};
        }
        else {
            @merged = @detail;
            my $key_json = JSON::PP->new->canonical;
            my $prev     = \@detail;
            for my $level ( reverse 0 .. $n - 1 ) {
                my ( %buckets, @order );
                for my $item (@$prev) {
                    my $src = $item->{row};
                    my $key =
                      $level == 0
                      ? ''
                      : $key_json->encode(
                        [ map { $src->{ $group_by->[$_] } } 0 .. $level - 1 ] );
                    my $bucket = $buckets{$key};
                    if ( !$bucket ) {
                        my %out;
                        $out{ $group_by->[$_] } =
                          $_ < $level ? $src->{ $group_by->[$_] } : undef
                          for 0 .. $n - 1;
                        $bucket = {
                            row   => \%out,
                            level => $level,
                            acc   => [
                                map { _agg_init( $_, $src->{ $_->{id} } ) }
                                  @aggregates
                            ],
                        };
                        $buckets{$key} = $bucket;
                        push @order, $bucket;
                        _too_many_groups( $limits->{groups} )
                          if @merged + @order > $limits->{groups};
                    }
                    else {
                        for my $ai ( 0 .. $#aggregates ) {
                            $bucket->{acc}[$ai] = _agg_combine(
                                $aggregates[$ai],
                                $bucket->{acc}[$ai],
                                $src->{ $aggregates[$ai]{id} },
                            );
                        }
                    }
                }
                my @level_rows;
                for my $bucket (@order) {
                    my $out = $bucket->{row};
                    for my $ai ( 0 .. $#aggregates ) {
                        $out->{ $aggregates[$ai]{id} } =
                          _agg_finish( $aggregates[$ai], $bucket->{acc}[$ai] );
                    }
                    push @level_rows, { row => $out, level => $level };
                }
                push @merged, @level_rows;
                $prev = \@level_rows;
            }
        }
    }
    elsif ( $rollup && $can_native ) {

        # Native single-query GROUP BY ROLLUP(...) with GROUPING(...) bitmask:
        # used for rollups with non-additive aggregates (avg, count_distinct,
        # true_percentage) and for all-additive rollups on adapters whose
        # prefers_additive_rollup returns false (such as DuckDB).
        my $n             = scalar @$group_by;
        my %mask_to_level = map { ( ( 1 << ( $n - $_ ) ) - 1 ) => $_ } 0 .. $n;
        my $result        = $self->_run(
            $run,
            {
                select   => [ @all_group_selections, @agg_selections ],
                group_by => \@all_group_definitions,
                rollup   => JSON::PP::true,
                limit    => $limits->{groups},
            }
        );
        _too_many_groups( $limits->{groups},
            ( !$result->{has_more} ? scalar( @{ $result->{rows} } ) : undef ) )
          if $result->{has_more}
          || @{ $result->{rows} } > $limits->{groups};
        my $grouping_idx = $n + @aggregates;
        for my $row ( @{ $result->{rows} } ) {
            my $mask  = 0 + ( $row->[$grouping_idx] // 0 );
            my $level = $mask_to_level{$mask};
            _host_error("Unexpected rollup grouping mask $mask")
              unless defined $level;
            my %out;
            $out{ $group_by->[$_] } =
              $_ < $level
              ? _wire( $row->[$_], $types{ $group_by->[$_] } )
              : undef
              for 0 .. $n - 1;
            $out{ $aggregates[$_]{id} } =
              _wire( $row->[ $n + $_ ], $aggregates[$_]{type} )
              for 0 .. $#aggregates;
            push @merged, { row => \%out, level => $level };
        }
        if ( !@merged && !$run->{validate_only} ) {
            push @merged,
              {
                row   => _empty_rollup_total( $group_by, \@aggregates ),
                level => 0
              };
        }
    }
    else {

        # Plain grouped/totals query, or fallback per-level rollup when native
        # ROLLUP is unavailable and a non-additive aggregate is requested.
        my @levels =
          $rollup ? ( ( reverse 1 .. @$group_by ), 0 ) : ( scalar @$group_by );

      # Every level totals the same rows, so each keeps the joins of all groups.
        local $run->{joined} = \@all_groups;
        for my $level (@levels) {
            my @group_definitions =
              $level ? @all_group_definitions[ 0 .. $level - 1 ] : ();
            my @group_selections =
              $level ? @all_group_selections[ 0 .. $level - 1 ] : ();
            my @select = ( @group_selections, @agg_selections );

            # A grand total with no aggregates selects nothing: one empty row.
            my $result = @select
              ? $self->_run(
                $run,
                {
                    select => \@select,
                    limit  => $limits->{groups},
                    (
                        @group_definitions
                        ? (
                            group_by => \@group_definitions,

                          # Sort the bounded complete result below, including
                          # computed group expressions that are not field paths.
                          )
                        : ()
                    )
                }
              )
              : { rows => [ [] ], has_more => 0 };
            if (   $result->{has_more}
                || @merged + @{ $result->{rows} } > $limits->{groups} )
            {
                my $exact =
                  ( !$result->{has_more} && $level == $levels[-1] )
                  ? @merged + @{ $result->{rows} }
                  : undef;
                _too_many_groups( $limits->{groups}, $exact );
            }
            for my $row ( @{ $result->{rows} } ) {
                my %out;
                $out{ $group_by->[$_] } =
                  $_ < $level
                  ? _wire( $row->[$_], $types{ $group_by->[$_] } )
                  : undef
                  for 0 .. $#$group_by;
                $out{ $aggregates[$_]{id} } =
                  _wire( $row->[ $level + $_ ], $aggregates[$_]{type} )
                  for 0 .. $#aggregates;
                push @merged, { row => \%out, level => $level };
            }
        }
    }
    @merged = sort {
        my $c = 0;
        if ( !$rollup ) {
            for my $o (@sorts) {
                $c = _compare(
                    $a->{row}{ $o->{field} },
                    $b->{row}{ $o->{field} },
                    $types{ $o->{field} }
                );
                if ($c) {
                    $c = -$c if ( $o->{direction} // 'asc' ) eq 'desc';
                    last;
                }
            }
        }
        for my $i ( 0 .. $#$group_by ) {
            last if $c;
            my ( $ra, $rb ) =
              ( $i < $a->{level} ? 0 : 1, $i < $b->{level} ? 0 : 1 );
            $c = $ra <=> $rb || _compare(
                $a->{row}{ $group_by->[$i] },
                $b->{row}{ $group_by->[$i] },
                $types{ $group_by->[$i] }
            );
        }
        $c;
    } @merged;
    if ($grid) {
        my ( %left, %right );
        for my $item (@merged) {
            $left{ JSON::PP->new->canonical->encode(
                    $item->{row}{ $group_by->[0] }
                )
            } = 1;
            $right{ JSON::PP->new->canonical->encode(
                    $item->{row}{ $group_by->[1] }
                )
            } = 1;
        }
        my $grid_limits =
          ref( $domain->{descriptor}{gridLimits} ) eq 'HASH'
          ? $domain->{descriptor}{gridLimits}
          : {};
        if ( defined( $grid_limits->{maxColumns} )
            && keys(%right) > $grid_limits->{maxColumns} )
        {
            Selecto::API::Spa::Wire->refuse(
                422,
                'grid_limit_exceeded',
                'Grid exceeds the maximum column count ('
                  . _format_count( $grid_limits->{maxColumns} ) . ').',
                {
                    limit   => 0 + $grid_limits->{maxColumns},
                    columns => scalar( keys %right )
                },
            );
        }
        my $max_cells =
          defined( $grid_limits->{maxResultCells} )
          ? min( $grid_limits->{maxResultCells}, $limits->{groups} )
          : $limits->{groups};
        if ( keys(%left) * keys(%right) > $max_cells ) {
            Selecto::API::Spa::Wire->refuse(
                422,
                'grid_limit_exceeded',
                'Grid exceeds the maximum cell count ('
                  . _format_count($max_cells)
                  . '). Add a filter, or group by fewer fields.',
                {
                    limit => 0 + $max_cells,
                    cells => keys(%left) * keys(%right)
                },
            );
        }
    }
    my ( $number, $size ) = @$page{qw(number size)};
    my @page_items =
        $grid
      ? @merged
      : grep { defined }
      @merged[ ( $number - 1 ) *
      $size .. min( $number * $size, scalar @merged ) - 1 ];

    # Each drop in depth after the page closes an ancestor of the last
    # visible row. Reuse the complete measures without consuming page slots.
    my @ancestors;
    if ( $rollup && @page_items ) {
        my $depth = $page_items[-1]{level};
        for ( my $i = $number * $size ; $depth > 1 && $i < @merged ; $i++ ) {
            my $item = $merged[$i];
            next if $item->{level} >= $depth;
            last unless $item->{level};
            $depth = $item->{level};
            push @ancestors, { rollupLevel => $depth, row => $item->{row} };
        }
    }
    my @columns = (
        (
            map {
                my $gf = $state->{groupConfigs}{$_}{format};
                my $col_format =
                  ( defined($gf) && length($gf) )
                  ? undef
                  : $fields->{$_}{format};
                +{
                    id    => $_,
                    label => $state->{groupConfigs}{$_}{alias}
                      // $fields->{$_}{label},
                    type => $types{$_},
                    ( defined($col_format) ? ( format => $col_format ) : () ),
                }
            } @$group_by
        ),
        (
            map {
                my $item = $_;
                +{ map { $_ => $item->{$_} } qw(id label type) }
            } @aggregates
        )
    );
    my @row_meta = map {
        my ( $row, $level ) = @$_{qw(row level)};
        $level == 0
          ? { rollupLevel => 0, rollupKind => 'total', drilldowns => [] }
          : {
            rollupLevel => $level,
            rollupKind  => $level < @$group_by ? 'subtotal' : 'detail',
            drilldowns  => [
                {
                    columnId    => $group_by->[ $level - 1 ],
                    constraints => [
                        map {
                            defined $row->{$_}
                              ? {
                                field    => $_,
                                operator => 'equals',
                                value    => $row->{$_}
                              }
                              : { field => $_, operator => 'is_null' }
                        } @$group_by[ 0 .. $level - 1 ]
                    ]
                }
            ]
          };
    } @page_items;
    return {
        schema  => $QUERY_RESPONSE,
        columns => \@columns,
        rows    => [ map { $_->{row} } @page_items ],
        ( @$group_by ? ( rowMeta         => \@row_meta )  : () ),
        ( @ancestors ? ( rollupAncestors => \@ancestors ) : () ),
        page => { %$page, totalRows => scalar @merged }
    };
}

sub _run ( $self, $run, $body, $role = 'data' ) {
    my $res = $self->{handler}->query(
        $run->{engine},
        {
            %$body,
            $run->{validate_only} ? ( limit => 0 ) : (),
            %{ $run->{library} // {} },
            (
                defined( $run->{timezone} ) ? ( timezone => $run->{timezone} )
                : ()
            ),
            ( defined( $run->{as_of} ) ? ( as_of   => $run->{as_of} )   : () ),
            ( @{ $run->{filters} }     ? ( filters => $run->{filters} ) : () )
        },
        ( $run->{capture_sql} ? ( include_sql => 1 ) : () ),
        (
            $run->{allow_internal_select}
            ? ( allow_internal_select => $run->{allow_internal_select} )
            : ()
        ),
        ( $run->{joined} ? ( _joined => $run->{joined} ) : () ),
    );
    if ( $run->{capture_sql} && ref( $res->{_sql} ) eq 'HASH' ) {
        if ( $role eq 'count' ) {
            $run->{debug}{countSql}    = $res->{_sql}{sql};
            $run->{debug}{countParams} = $res->{_sql}{params};
        }
        else {
            $run->{debug}{sql}    = $res->{_sql}{sql};
            $run->{debug}{params} = $res->{_sql}{params};
        }
    }
    return $res;
}

# An explorer filter group as one canonical filter (an any/all group or a
# single filter), or undef for an empty group.
sub _group ( $self, $domain, $group, $depth, $rules ) {
    _invalid('Invalid filters')
      unless _is_hash($group)
      && $depth <= $self->limits->{filter_depth}
      && ref( $group->{items} ) eq 'ARRAY';
    my $conjunction = $group->{conjunction} // 'and';
    _invalid('Invalid filters')
      unless _is_string($conjunction) && $conjunction =~ /\A(?:and|or)\z/;
    my @parts = grep { defined } map {
        _is_hash($_)
          && exists $_->{items}
          ? $self->_group( $domain, $_, $depth + 1, $rules )
          : $self->_rule( $domain, $_, $rules )
    } @{ $group->{items} };
    return undef unless @parts;
    return $parts[0] if @parts == 1;
    return { ( $conjunction eq 'and' ? 'all' : 'any' ) => \@parts };
}

sub _rule ( $self, $domain, $item, $rules ) {
    my $limits = $self->limits;
    _invalid('Invalid filter') unless _is_hash($item);
    Selecto::API::Spa::Wire->refuse(
        422,
        'too_many_filters',
        'Queries can have at most '
          . _format_count( $limits->{filter_rules} )
          . ' filter rules.',
        { limit => 0 + $limits->{filter_rules} },
    ) if ++$$rules > $limits->{filter_rules};
    _invalid('Invalid filter')
      unless _is_string( $item->{field} )
      && $domain->{fields}{ $item->{field} };
    my $field    = $domain->{fields}{ $item->{field} };
    my $operator = $item->{operator};
    _invalid('Unsupported filter')
      unless _is_string($operator)
      && $OPERATOR{$operator}
      && _allows( $field, 'filterable' )
      && grep { $_ eq $operator } @{ $field->{filterOperators} // [] };
    my %filter = ( field => $field->{selector}, op => $OPERATOR{$operator} );

    if ( $operator eq 'in' || $operator eq 'not_in' ) {
        _invalid('Invalid filter value')
          unless ref( $item->{value} ) eq 'ARRAY'
          && @{ $item->{value} } >= 1;
        Selecto::API::Spa::Wire->refuse(
            422,
            'too_many_filter_values',
            'A filter list can have at most '
              . _format_count( $limits->{in_values} )
              . ' values.',
            {
                limit => 0 + $limits->{in_values},
                count => scalar( @{ $item->{value} } )
            },
        ) if @{ $item->{value} } > $limits->{in_values};
        $filter{value} =
          [ map { $self->_scalar( $field, $_ ) } @{ $item->{value} } ];
    }
    elsif ( $operator eq 'between' ) {
        @filter{qw(value end)} =
          map { $self->_scalar( $field, $_ ) } @{$item}{qw(value valueTo)};
    }
    elsif ( $operator ne 'is_null' && $operator ne 'is_not_null' ) {
        $filter{value} = $self->_scalar( $field, $item->{value} );
    }
    return \%filter;
}

# A filter value of the field's type. Integer fields also accept decimal
# digit strings, as explorer inputs send them.
sub _scalar ( $self, $field, $value ) {
    if ( $field->{type} eq 'integer' ) {
        return 0 + $value
          if _is_string($value) && $value =~ /\A-?[0-9]{1,15}\z/;
        _invalid('Invalid filter value') unless _is_integer($value);
        return $value;
    }
    if ( $NUMERIC{ $field->{type} } ) {
        return 0 + $value
          if _is_string($value)
          && $value =~ /\A-?[0-9]{1,15}(?:\.[0-9]{1,15})?\z/;
        _invalid('Invalid filter value')
          unless defined($value) && !ref($value) && !_is_string($value);
        return $value;
    }
    if ( $field->{type} eq 'boolean' ) {
        _invalid('Invalid filter value') unless JSON::PP::is_bool($value);
        return $value ? JSON::PP::true : JSON::PP::false;
    }
    _invalid('Invalid filter value') unless _is_string($value);
    Selecto::API::Spa::Wire->refuse(
        422,
        'filter_value_too_long',
        'Filter text cannot exceed '
          . _format_count( $self->limits->{text} )
          . ' characters.',
        { limit => 0 + $self->limits->{text} },
    ) if _text_length($value) > $self->limits->{text};
    return $value;
}

sub _valid_label ( $self, $value ) {
    return
         _is_string($value)
      && _text_length($value) <= $self->limits->{alias}
      && $value !~ /[\x00-\x1f\x7f]/;
}

# A descriptor field's domain path: metadata.selectoSelector when present,
# otherwise its id with the explorer's source. prefix removed.
sub _selector ($field) {
    my $metadata =
      ref( $field->{metadata} ) eq 'HASH' ? $field->{metadata} : {};
    return _is_string( $metadata->{selectoSelector} )
      ? $metadata->{selectoSelector}
      : $field->{id} =~ s/\Asource\.//r;
}

# Capabilities default to allowed when a descriptor leaves them out.
sub _allows ( $field, $capability ) {
    return !exists( $field->{$capability} ) || $field->{$capability} ? 1 : 0;
}

# Drivers return counts, sums and averages as numbers or numeric strings;
# emit JSON numbers for numeric columns and JSON strings for text.
sub wire_value ( $class, $value, $type ) { return _wire( $value, $type ) }

sub _wire ( $value, $type ) {
    return undef unless defined $value;
    return "$value" if $type eq 'decimal';
    return "$value"
      if $type eq 'integer'
      && "$value" =~ /\A-?[0-9]+\z/
      && abs($value) > 9_007_199_254_740_991;
    return 0 + $value                                if $NUMERIC{$type};
    return $value ? JSON::PP::true : JSON::PP::false if $type eq 'boolean';
    return "$value";
}

# Nulls first, numbers numerically, text by code point.
sub _compare ( $x, $y, $type ) {
    return defined($x) ? 1 : defined($y) ? -1 : 0
      unless defined($x) && defined($y);
    return $NUMERIC{$type} ? $x <=> $y : $x cmp $y;
}

sub _prefers_additive_rollup ($adapter) {
    return $adapter->prefers_additive_rollup ? 1 : 0
      if $adapter && $adapter->can('prefers_additive_rollup');
    return 1;
}

sub _can_native_rollup ( $adapter, $group_by, $groups, $has_formatted_group ) {
    return 0
      unless $adapter
      && $adapter->can('supports')
      && $adapter->supports('rollup');
    return 0 if $adapter->can('_emulates_rollup') && $adapter->_emulates_rollup;
    return 0 if @$group_by > 31;
    return 0 if grep { $_ eq 'grouping' } @$groups;
    return 0
      if $has_formatted_group
      && !($adapter->can('_reuses_parameter_identity')
        && $adapter->_reuses_parameter_identity );
    return 1;
}

sub _empty_rollup_total ( $group_by, $aggregates ) {
    my %out = map { $_ => undef } @$group_by;
    for my $agg (@$aggregates) {
        $out{ $agg->{id} } = $COUNT_AGGREGATE{ $agg->{function} } ? 0 : undef;
    }
    return \%out;
}

sub _agg_init ( $agg, $value ) {
    return defined($value) ? $value : 0 if $COUNT_AGGREGATE{ $agg->{function} };
    return $value;
}

sub _agg_combine ( $agg, $acc, $value ) {
    my $fn = $agg->{function};
    if ( $COUNT_AGGREGATE{$fn} ) {
        return $acc unless defined $value;
        return _exact_add( $acc, $value, 'integer' );
    }
    return $acc   unless defined $value;
    return $value unless defined $acc;
    return _exact_add( $acc, $value, $agg->{type} ) if $fn eq 'sum';
    my $cmp = _compare_exact( $value, $acc, $agg->{type} );
    return $fn eq 'min'
      ? ( $cmp < 0 ? $value : $acc )
      : ( $cmp > 0 ? $value : $acc );
}

sub _agg_finish ( $agg, $acc ) {
    return $acc
      unless $agg->{function} eq 'sum' || $COUNT_AGGREGATE{ $agg->{function} };
    return _wire( $acc, $agg->{type} );
}

sub _exact_add ( $x, $y, $type ) {
    if ( $type eq 'integer' ) {
        if ( "$x" =~ /\A-?[0-9]{1,14}\z/ && "$y" =~ /\A-?[0-9]{1,14}\z/ ) {
            return $x + $y;
        }
        return Selecto::ExactMath::run(
            sub {
                Math::BigInt->new("$x")->badd( Math::BigInt->new("$y") )->bstr;
            }
        );
    }
    if (   "$x" =~ /\A-?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?\z/
        && "$y" =~
        /\A-?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?\z/ )
    {
        return Selecto::ExactMath::run(
            sub {
                Math::BigFloat->new("$x")
                  ->badd( Math::BigFloat->new("$y") )
                  ->bstr;
            }
        );
    }
    return $x + $y;
}

sub _compare_exact ( $x, $y, $type ) {
    return defined($x) ? 1 : defined($y) ? -1 : 0
      unless defined($x) && defined($y);
    return ( $x ? 1 : 0 ) <=> ( $y ? 1 : 0 ) if $type eq 'boolean';
    if ( $NUMERIC{$type} ) {
        if (
            $type eq 'decimal'
            || (
                $type eq 'integer'
                && (   "$x" !~ /\A-?[0-9]{1,15}\z/
                    || "$y" !~ /\A-?[0-9]{1,15}\z/ )
            )
          )
        {
            return Selecto::ExactMath::run(
                sub {
                    Math::BigFloat->new("$x")
                      ->bcmp( Math::BigFloat->new("$y") );
                }
            );
        }
        return $x <=> $y;
    }
    return $x cmp $y;
}

sub _error ( $code, $message ) {
    return {
        schema => $ERROR,
        error  => { code => $code, message => $message, issues => [] }
    };
}

sub _format_count ($n) {
    my $s = '' . ( 0 + $n );
    1 while $s =~ s/\A(-?\d+)(\d{3})/$1,$2/;
    return $s;
}

sub _too_many_groups ( $limit, $found = undef ) {
    my $formatted_limit = _format_count($limit);
    my $message =
      defined($found)
      ? 'This summary has '
      . _format_count($found)
      . " groups, which exceeds the limit of $formatted_limit. Add a filter, or group by fewer fields."
      : "This summary has more than $formatted_limit groups. Add a filter, or group by fewer fields.";
    my %details = ( limit => 0 + $limit );
    $details{groups} = 0 + $found if defined($found);
    Selecto::API::Spa::Wire->refuse( 422, 'too_many_groups', $message,
        \%details );
}

sub _invalid ($message) {
    Selecto::Error->throw( 'invalid_spa_query', $message );
}

sub _host_error ($message) {
    Selecto::Error->throw( 'invalid_spa_host', $message );
}
sub _is_hash ($value) { return ref($value) eq 'HASH' }

# JSON strings decode as Perl strings and JSON numbers as numbers; tell them
# apart by the scalar's flags before anything stringifies it.
sub _is_string ($value) {
    return
         defined($value)
      && !ref($value)
      && ( B::svref_2object( \$value )->FLAGS & B::SVf_POK );
}

sub _is_integer ($value) {
    return
         defined($value)
      && !ref($value)
      && !_is_string($value)
      && $value == int($value)
      && abs($value) <= 9_007_199_254_740_991;
}
sub _is_true ($value) { return JSON::PP::is_bool($value) && $value }

# Lengths count UTF-16 code units, as JavaScript clients do.
sub _text_length ($value) {
    return length($value) + ( $value =~ tr/\x{10000}-\x{10FFFF}// );
}

# Loaded here and not by the operation that needs them first: see Selecto::Engine.
require Selecto::API::Spa::Graph;

1;

__END__

=head1 NAME

Selecto::API::Spa - the Selecto SPA explorer protocol over the canonical query handler

=head1 SYNOPSIS

  my $spa = Selecto::API::Spa->new(
      domains => [{descriptor => $descriptor, engine => $engine}],
  );
  # In a web route: {status, json}
  my $response = $spa->request({method => 'POST', path => '/api/selecto/query', body => $json});

=head1 DESCRIPTION

Serves the C<selecto.spa.*/v1> protocol that the Selecto SPA explorers (Vue,
React, Svelte, Angular) speak: domain descriptors, and Detail, Aggregate (with
rollup and the aggregate grid) and Graph queries with nested AND/OR filters,
repeated Detail columns and paging.

The module owns only the protocol: it validates each request against the
host's descriptor (fields, their advertised capabilities, operators and
aggregate functions, labels, formats and the limits below), translates it into
canonical query bodies and shapes the results. Every query runs through
Trusted C<default_timezone> and C<today> options follow the same effective-zone
and read-clock rules as EngineHandler. One request reuses its snapshot for
rows, counts and auxiliary queries.

L<Selecto::API::EngineHandler>, the canonical API's handler, with its
C<filter_groups> and C<aggregate_selections> extensions enabled: field
visibility, filter translation (including conditional choice filters), tenant
boundaries, response limits and execution are the canonical API's.

Aggregate rollups choose between three execution paths:

=over 4

=item *

B<Additive in-memory rollup (1 plain C<GROUP BY> query)>: runs when every
requested aggregate is additive (C<count>, C<sum>, C<min>, C<max>,
C<true_count>, C<false_count>) and either the adapter answers true to
C<prefers_additive_rollup> (the default, including L<Selecto::PostgreSQL>,
because PostgreSQL does not parallelise grouping sets) or native C<ROLLUP> is
unavailable. Subtotals and the grand total are folded in memory with exact
arithmetic.

=item *

B<Native single-query C<GROUP BY ROLLUP(...)>>: runs when the adapter supports
native C<ROLLUP> and either a non-additive aggregate (such as C<avg>,
C<count_distinct>, or C<true_percentage>) is requested or the adapter's
C<prefers_additive_rollup> returns false (such as L<Selecto::DuckDB>).

=item *

B<Per-level fallback>: runs one bounded C<GROUP BY> per prefix level only when
native C<ROLLUP> is unavailable and a non-additive aggregate is requested.

=back

When a page ends inside a group, C<rollupAncestors> carries the full
subtotals that fall on later pages, deepest first. Each entry has a
C<rollupLevel> and a C<row>. These entries do not affect C<rows>,
C<rowMeta> or C<page.totalRows>.

=head1 CONSTRUCTOR

=head2 new

=over 4

=item domains

An array of C<< {descriptor => \%descriptor, engine => $engine} >>. The
descriptor is a trusted C<selecto.spa.domain-descriptor/v1> document.
Each field's domain path is its C<metadata.selectoSelector>, or its id
without a leading C<source.>, and must be a public field of the engine's
domain. The descriptor exposes a column's C<value_tones> as
C<metadata.valueTones>, retaining the typed values and their declared order.
C<engine> may be a callback receiving the request's C<context>; it
then needs C<< domain => $domain >> too.

=item max_export_rows, max_export_bytes

Positive bounded integers (defaults 10,000 rows and 16,777,216 bytes), validated
both at construction and on assignment. Exports also cap materialized scalar
cells at 100,000, including nested values. Native bounded query consumption
protects transfer; accumulated materialization and encoded output have separate
byte checks. Materialization may conservatively refuse an export whose final
compressed or delimited representation would fit.

=item limits

Limits are fixed after construction; the accessor returns a defensive copy.
Rebuild the API to change them. Overrides for the request limits: C<selected> (5), C<columns> (20), C<alias>
(80), C<order_by> (6), C<group_by> (3), C<aggregates> (8), C<filter_rules>
(50), C<filter_depth> (3), C<in_values> (100), C<text> (255), C<page_number>
(10000), C<page_size> (500), C<groups> (1000) and C<max_graph_series> (12).

=item base_path

Route prefix, default C</api/selecto>.

=item unavailable_message

Deprecated compatibility setting. Execution failures use a redacted SPA error envelope.

=item services

An optional transport-neutral workflow service supplied by the Components package.

=item max_export_rows, max_export_bytes

Bounded materialized export caps (defaults 10,000 rows and 16 MiB).

=back

=head1 METHODS

=head2 request

  my $response = $spa->request({method => ..., path => ..., body => ..., context => ...});

Routes C<GET base/domains>, C<GET base/domains/:id>, C<POST base/query>,
C<POST base/exports/:format> and C<POST base/rows/refresh>. Optional C<services>
add governed workflows from L<Selecto::Components::Spa>.
Returns C<< {status => ..., json => ...} >>, or C<body> bytes and C<headers>
for a download. Invalid queries return structured 422 responses; hidden fields
and missing tenant scope return 403; execution failures return a redacted 500;
an unknown route returns 404. See F<docs/spa-wire.md> for caps and feature scope.

=head2 query

  my $response = $spa->query($request_body, $context);

Runs one C<selecto.spa.query-request/v1> and returns its
C<selecto.spa.query-response/v1>, or throws a L<Selecto::Error>
(C<invalid_spa_query> for protocol errors).

=head2 descriptors, descriptor

The configured descriptors, or one by id.

=head1 SEE ALSO

L<Selecto::API::EngineHandler>, L<Selecto::API>.

=cut
