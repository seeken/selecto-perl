use lib 't/lib';
use TestSelecto;
use 5.034;
use strict;
use warnings;

use Test::More;
use JSON::PP ();
use Selecto::API ();
use Selecto::API::EngineHandler ();
use Selecto::Domain ();
use Selecto::Engine ();
use Selecto::Expression ();
use Selecto::Write ();

{
    package TestAPIEngineHandler::Adapter;
    use Mojo::Base 'Selecto::PostgreSQL', -signatures;

    sub execute_query ($self, $statement) {
        $self->{last_statement} = $statement;
        return {
            columns => $statement->columns,
            rows => [[map {
                $_ eq 'id' ? 7
                    : $_ eq 'lines'
                        ? ($self->{nested_payload}
                            // '[{"lines.sku":"ABC","line_day":"2026-09-11"}]')
                        : "value:$_"
            } @{$statement->columns}]],
        };
    }

    sub execute_write ($self, $command, $authorization = undef) {
        $self->{last_write} = $self->preview_write($command);
        return Selecto::Write::Result->new(
            operation => $command->operation,
            affected_rows => $command->expected_count,
            values => {id => 7},
        );
    }
}

my $domain = Selecto::Domain->parse({
    schema_version => 3,
    domain_version => '1.0.0',
    name => 'API_Engine_Handler_Test',
    label => 'API Engine Handler Test',
    source => {
        source_table => 'records',
        rows => 'shared',
        primary_key => 'id',
        field_order => [qw(id name status occurred_at occurred_on tenant_id)],
        columns => {
            id => {
                type => 'integer',
            },
            name => {
                type => 'string',
                write => ['insert', 'update'],
                required => JSON::PP::true,
            },
            status => {
                type => 'string',
                write => ['insert', 'update'],
            },
            occurred_at => {
                type => 'epoch_datetime',
            },
            occurred_on => {
                type => 'date',
                write => ['insert', 'update'],
            },
            tenant_id => {
                type => 'integer',
                hidden => JSON::PP::true,
                write => ['insert'],
            },
        },
        associations => {
            lines => {
                to => 'record_lines',
                on => { id => 'record_id' },
                join => 'left',
                cardinality => 'many',
            },
        },
    },
    schemas => {
        record_lines => {
            source_table => 'record_lines',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id record_id sku occurred_at price weight)],
            columns => {
                id => {
                    type => 'integer',
                },
                record_id => {
                    type => 'integer',
                },
                sku => {
                    type => 'string',
                },
                occurred_at => {
                    type => 'epoch_datetime',
                },
                price => {
                    type => 'decimal',
                },
                weight => {
                    type => 'decimal',
                },
            },
        },
    },
    writes => {
        insert => {},
        upsert => {
            conflict_targets => [['id']],
        },
        update => {
            bulk => JSON::PP::true,
            expected_cardinality => 'many',
            returning => ['id'],
        },
        delete => {},
    },
    query_library => {
        segments => {
            active => {filters => [['eq', 'status', 'A']]},
        },
        projections => {
            directory => {fields => [qw(id name status)]},
        },
        orderings => {
            by_name => {order_by => [['name', 'asc'], ['id', 'asc']]},
        },
        views => {
            active_directory => {
                segments => ['active'],
                projection => 'directory',
                ordering => 'by_name',
            },
        },
    },
}, strict => 1)->with_required_predicate(
    Selecto::Expression->eq('tenant_id', 41),
);

my $adapter = TestAPIEngineHandler::Adapter->new(
    dbh => TestSelecto::DBH->new,
);
my $engine = Selecto::Engine->new(domain => $domain, adapter => $adapter);
my $handler = Selecto::API::EngineHandler->new(
    max_fields => 4,
    max_filters => 3,
    max_filter_values => 4,
    max_orders => 2,
    max_segments => 2,
    max_limit => 50,
    default_limit => 12,
);

my $conditional_domain = Selecto::Domain->parse({
    schema_version => 3,
    name => 'Conditional_filter_API',
    label => 'Conditional filter API',
    source => {
        source_table => 'quoted_items',
        rows => 'shared',
        primary_key => 'id',
        field_order => [qw(id customer_id quote_choice customer_choice)],
        columns => {
            id => {
                type => 'integer',
            },
            customer_id => {
                type => 'integer',
            },
            quote_choice => {
                type => 'integer',
                hidden => JSON::PP::true,
            },
            customer_choice => {
                type => 'integer',
                hidden => JSON::PP::true,
            },
        },
    },
    annotations => {
        explorer => {
            components => {filter_choices => {effective_choice => {
                label => 'Effective choice', choices => [
                    {value => 14, label => 'Private'}, {value => 15, label => 'Corporate'},
                ],
                conditional => {
                    when_field => 'customer_id', present_field => 'customer_choice',
                    absent_field => 'quote_choice',
                },
            }}},
        },
    },
}, strict => 1);
my $conditional_adapter = TestAPIEngineHandler::Adapter->new(
    dbh => TestSelecto::DBH->new,
);
my $conditional_engine = Selecto::Engine->new(
    domain => $conditional_domain, adapter => $conditional_adapter,
);
my $conditional_result = $handler->query($conditional_engine, {
    select => ['id'], filters => [
        {field => 'effective_choice', op => 'in', value => ['14', '15']},
    ],
});
is_deeply $conditional_result->{columns}, ['id'],
    'API accepts a governed conditional choice filter';
like $conditional_adapter->{last_statement}->sql,
    qr/(?<![\w"\$])customer_id IS NOT NULL.*(?<![\w"\$])customer_choice IN.*(?<![\w"\$])customer_id IS NULL.*(?<![\w"\$])quote_choice IN/s,
    'API filters the customer side only when a Customer ID exists';
is_deeply $conditional_adapter->{last_statement}->params,
    ['14', '15', '14', '15'],
    'conditional API filter binds its selected IDs in both branches';

my $write_result = $handler->write($engine, {
    operation => 'update',
    assignments => {status => 'closed'},
    filters => [{field => 'id', op => 'eq', value => 7}],
    expected_count => 1,
    returning => ['id'],
});
is_deeply $write_result, {
    operation => 'update', affected_rows => 1, values => {id => 7},
}, 'API writes return the canonical write result';
like $adapter->{last_write}{sql}, qr/UPDATE records SET status = \$1/,
    'API assignments compile through the governed write engine';
like $adapter->{last_write}{sql}, qr/(?<![\w"\$])id = \$2/,
    'API write filters are compiled as bound root-field predicates';
like $adapter->{last_write}{sql}, qr/(?<![\w"\$])tenant_id = \$3/,
    'API writes retain the trusted domain scope';
is_deeply $adapter->{last_write}{params}, ['closed', 7, 41],
    'API write values and scope remain bound parameters';

my $prepared_command = $handler->write_command($engine, {
    operation => 'update',
    assignments => {status => 'prepared'},
    filters => [{field => 'id', op => 'eq', value => 7}],
});
isa_ok $prepared_command, 'Selecto::Write::Command',
    'hosts can prepare a normalized API command for an application transaction';
is $prepared_command->assignments->{status}, 'prepared',
    'prepared API commands preserve normalized assignments';

my $required_error = eval {
    $handler->write($engine, {
        operation => 'insert', assignments => {status => 'missing name'},
    });
    undef;
} // $@;
is $required_error->code, 'missing_required_write_fields',
    'API inserts reject omitted contract-required fields before SQL compilation';
is $required_error->message, 'insert is missing required fields: name',
    'the required-field error names the omitted input';
is_deeply $required_error->details, {
    operation => 'insert', fields => ['name'], missing_fields => ['name'],
}, 'the required-field error exposes machine-readable omitted fields';

$required_error = eval {
    $handler->write($engine, {operation => 'insert', assignments => {}});
    undef;
} // $@;
is $required_error->code, 'missing_required_write_fields',
    'an empty insert still reports its specific required fields';
is_deeply $required_error->details->{missing_fields}, ['name'],
    'empty-insert errors retain the omitted field list';

$required_error = eval {
    $handler->write($engine, {
        operation => 'insert', assignments => {name => "  \t"},
    });
    undef;
} // $@;
is $required_error->code, 'missing_required_write_fields',
    'blank required insert strings are treated as missing';
is_deeply $required_error->details->{missing_fields}, ['name'],
    'blank required fields are identified in machine-readable details';

my $engine_required_error = eval {
    $engine->preview_write(Selecto::Write::Command->new(
        operation => 'insert', relation => 'records', assignments => {status => 'direct'},
    ));
    undef;
} // $@;
is $engine_required_error->code, 'missing_required_write_fields',
    'the engine enforces required fields outside the HTTP handler too';

$engine_required_error = eval {
    $engine->preview_write(Selecto::Write::Command->new(
        operation => 'insert', relation => 'records', assignments => {name => '   '},
    ));
    undef;
} // $@;
is $engine_required_error->code, 'missing_required_write_fields',
    'the engine also rejects blank required strings outside the HTTP handler';

my $date_error = eval {
    $handler->write_command($engine, {
        operation => 'insert', assignments => {name => 'dated', occurred_on => ''},
    });
    undef;
} // $@;
is $date_error->code, 'invalid_api_write',
    'empty strings are rejected for date assignments before database execution';
is $date_error->message,
    'assignment occurred_on must be an ISO date (YYYY-MM-DD) or null',
    'date assignment errors identify the field and accepted representation';
is_deeply $date_error->details, {
    field => 'occurred_on', type => 'date', expected => 'YYYY-MM-DD or null',
}, 'date assignment errors include machine-readable field details';

my $scope_error = eval {
    $handler->write($engine, {
        operation => 'upsert', assignments => {name => 'candidate'},
        conflict_target => ['name'], upsert_update_fields => ['name'],
    });
    undef;
} // $@;
is $scope_error->code, 'query_enforcement_unsupported_operation',
    'scoped upsert cannot mutate an unchecked conflicting row';

my $write_error = eval {
    $handler->write($engine, {
        operation => 'update', assignments => {status => 'closed'},
    });
    undef;
} // $@;
is $write_error->code, 'invalid_api_write',
    'update API writes require an explicit caller filter';

$write_error = eval {
    $handler->write($engine, {
        operation => 'delete',
        filters => [{field => 'id', op => 'eq', value => 7}],
        expected_count => 2,
    });
    undef;
} // $@;
is $write_error->code, 'invalid_api_write',
    'non-bulk write operations cannot opt into a larger cardinality';

$write_error = eval {
    $handler->write($engine, {
        operation => 'update', assignments => {name => 'unsafe'},
        filters => [{field => 'lines.sku', op => 'eq', value => 'ABC'}],
    });
    undef;
} // $@;
is $write_error->code, 'invalid_api_write',
    'API write predicates cannot cross relationships';

my $result = $handler->query($engine, {
    select => [qw(id name)],
    filters => [
        {field => 'status', op => 'in', value => [qw(A P)]},
        {
            field => 'occurred_at', op => 'between',
            value => '2026-01-01', end => '2026-02-01',
        },
    ],
    order_by => [{field => 'name', direction => 'DESC'}],
    limit => 20,
    offset => 5,
});

is_deeply $result->{columns}, [qw(id name)],
    'handler returns adapter columns';
is $result->{returned}, 1, 'handler reports the returned row count';
is $result->{limit}, 20, 'handler reports the effective limit';
is $result->{offset}, 5, 'handler reports the effective offset';
like $adapter->{last_statement}->sql, qr/(?<![\w"\$.])s0\.tenant_id = \$1/,
    'the engine required predicate survives API query construction';
like $adapter->{last_statement}->sql,
    qr/(?<![\w"\$.])s0\.occurred_at BETWEEN CAST\(EXTRACT\(EPOCH FROM \(CAST\(\$4 AS TIMESTAMP\) AT TIME ZONE \$5\)\) AS BIGINT\) AND CAST\(EXTRACT\(EPOCH FROM \(CAST\(\$6 AS TIMESTAMP\) AT TIME ZONE \$7\)\) AS BIGINT\)/,
    'epoch datetime filters convert bound timestamps to epochs';
like $adapter->{last_statement}->sql, qr/ORDER BY s0\."name" DESC/,
    'explicit ordering is compiled through the engine';
is_deeply $adapter->{last_statement}->params,
    [41, qw(A P), '2026-01-01', 'UTC', '2026-02-01', 'UTC'],
    'all predicate values remain bound parameters';

$result = $handler->query($engine, {
    select => [
        'id', [
            'lines.sku',
            {field => 'lines.occurred_at', format => 'day', alias => 'line_day'},
        ],
    ],
});
is_deeply $result->{columns}, [qw(id lines)],
    'a sub-array returns its to-many fields as one nested collection';
is_deeply $result->{rows}, [[
    7, [['ABC', '2026-09-11']],
]], 'array row format is applied to the root and its related collection';
is_deeply $result->{subtables}, {
    lines => {columns => ['lines.sku', 'line_day'], limit => 100, complete => JSON::PP::true},
}, 'array-form subtables publish their ordered child columns';
like $adapter->{last_statement}->sql,
    qr/JSON_BUILD_OBJECT\('lines\.sku', c_lines\.sku, 'line_day', TO_CHAR\(\(TO_TIMESTAMP\(c_lines\.occurred_at\) AT TIME ZONE \$1\), 'YYYY-MM-DD'\)\)/,
    'nested fields retain full path names, aliases, and governed formats';
unlike $adapter->{last_statement}->sql, qr/JOIN record_lines(?![\w"\$])/,
    'an explicit subtable does not multiply root rows';

{
    # An internal child key only orders the bounded collection, an internal use.
    my $contract = Selecto::Domain::V3::Decode->copy($domain->{v3_document});
    $contract->{schemas}{record_lines}{columns}{id}{hidden} = JSON::PP::true;
    my $internal_key_engine = Selecto::Engine->new(
        domain => Selecto::Domain->parse($contract, strict => 1), adapter => $adapter,
    );
    my $internal_key_result = $handler->query($internal_key_engine, {
        select => ['id', ['lines.sku']],
    });
    is_deeply $internal_key_result->{subtables}{lines}{columns}, ['lines.sku'],
        'a subtable whose child key is internal still runs';
    like $adapter->{last_statement}->sql, qr/ORDER BY c_lines\.id ASC/,
        'the internal child key orders the bounded collection';
    unlike $adapter->{last_statement}->sql, qr/'lines\.id'/,
        'the internal child key is not returned';
}

$result = $handler->query($engine, {
    select => ['id', 'lines.sku'],
});
is_deeply $result->{columns}, ['id', 'lines.sku'],
    'an ordinary to-many field remains in the flat result';
like $adapter->{last_statement}->sql, qr/LEFT JOIN record_lines AS j_lines(?![\w"\$])/,
    'a flat to-many selection uses the governed relationship join';

$result = $handler->query($engine, {
    select => ['id', [
        'lines.sku',
        {field => 'lines.occurred_at', format => 'day', alias => 'line_day'},
    ]],
    row_format => 'objects',
});
is_deeply $result->{rows}, [{
    id => 7,
    lines => [{'lines.sku' => 'ABC', line_day => '2026-09-11'}],
}], 'object row format is applied to the root and its related collection';
is $result->{row_format}, 'objects', 'the response reports its effective row format';

{
    local $adapter->{nested_payload} =
        '[{"lines.price":"12345678901234567890.123456789",'
        . '"lines.weight":"0.00000000000000000001"}]';
    $result = $handler->query($engine, {
        select => ['id', ['lines.price', 'lines.weight']],
        row_format => 'objects',
    });
    is_deeply $result->{rows}[0]{lines}, [{
        'lines.price' => '12345678901234567890.123456789',
        'lines.weight' => '0.00000000000000000001',
    }], 'nested decimals retain their exact text, including high precision';
    like $adapter->{last_statement}->sql,
        qr/JSON_BUILD_OBJECT\('lines\.price', CAST\(c_lines\.price AS TEXT\), 'lines\.weight', CAST\(c_lines\.weight AS TEXT\)\)/,
        'nested decimal values are cast to text before database JSON aggregation';
    my $json = eval { Selecto::API::canonical_json($result) };
    ok !$@ && defined($json), 'nested decimal query result meets canonical JSON rules';
}

my $subtable_error = eval {
    $handler->query($engine, {select => ['id', ['lines.sku', 'name']]});
    undef;
} // $@;
is $subtable_error->code, 'invalid_api_query',
    'subtables reject fields outside their one direct to-many association';

$result = $handler->query($engine, {
    select => [
        {field => 'occurred_at', format => 'month'},
        {field => 'occurred_at', format => 'day', alias => 'occurred_day'},
    ],
});
is_deeply $result->{columns}, [qw(occurred_at occurred_day)],
    'formatted API fields use a path name by default and accept an explicit alias';
like $adapter->{last_statement}->sql,
    qr/TO_CHAR\(\(TO_TIMESTAMP\(s0\.occurred_at\) AT TIME ZONE \$1\), 'YYYY-MM'\) AS occurred_at(?![\w"\$])/,
    'epoch datetime API fields use the governed temporal formatter';

$result = $handler->query($engine, {
    select => [{field => 'occurred_at', format => 'iso8601'}],
});
like $adapter->{last_statement}->sql,
    qr/TO_CHAR\(\(TO_TIMESTAMP\(s0\.occurred_at\) AT TIME ZONE 'UTC'\), 'YYYY-MM-DD"T"HH24:MI:SS'\) \|\| 'Z'/,
    'the API gives epoch fields an RFC 3339 UTC representation';

my $format_error = eval {
    $handler->query($engine, {
        select => [{field => 'name', format => 'month'}],
    });
    undef;
} // $@;
is $format_error->code, 'invalid_api_query',
    'API formats cannot be applied to non-temporal fields';

$format_error = eval {
    $handler->query($engine, {
        select => [{field => 'occurred_at', format => q{YYYY'); DROP TABLE records; --}}],
    });
    undef;
} // $@;
is $format_error->code, 'invalid_api_query',
    'API formats are selected from the governed catalog';

$result = $handler->query($engine, {
    select => [{field => 'occurred_at', format => 'month'}],
    filters => [{field => 'occurred_at', op => 'gte', value => '2026-09-01T00:00:00'}],
    timezone => 'America/New_York',
});
is_deeply $result->{columns}, ['occurred_at'],
    'a timezone-aware formatted selection keeps its stable result name';
like $adapter->{last_statement}->sql,
    qr/TO_CHAR\(\(TO_TIMESTAMP\(s0\.occurred_at\) AT TIME ZONE \$1\), 'YYYY-MM'\)/,
    'the requested timezone governs formatted epoch fields';
like $adapter->{last_statement}->sql,
    qr/(?<![\w"\$.])s0\.occurred_at >= CAST\(EXTRACT\(EPOCH FROM \(CAST\(\$3 AS TIMESTAMP\) AT TIME ZONE \$4\)\) AS BIGINT\)/,
    'the requested timezone also governs temporal filters';
is_deeply $adapter->{last_statement}->params,
    ['America/New_York', 41, '2026-09-01T00:00:00', 'America/New_York'],
    'timezone names and filter values remain bound parameters';

my $timezone_error = eval {
    $handler->query($engine, {
        select => ['id'], timezone => 'Not/A_Real_Zone',
    });
    undef;
} // $@;
is $timezone_error->code, 'invalid_api_query',
    'unknown IANA timezone names fail during API validation';

$handler->query($engine, {
    select => ['id'],
    filters => [{field => 'occurred_at', op => 'date_shortcut', value => 'this_week'}],
});
like $adapter->{last_statement}->sql,
    qr/(?<![\w"\$.])s0\.occurred_at >= \$2.*(?<![\w"\$.])s0\.occurred_at < \$3/,
    'shortcuts compare in the sampled zone with bound calendar dates';
is_deeply $adapter->{last_statement}->params, [41, 1773619200, 1774224000],
    'the connection date and zone own the whole shortcut';
$handler->query($engine, {select => ['id'], filters => [
    {field => 'occurred_at', op => 'date_shortcut', value => 'ytd_all_years'}]});
is_deeply $adapter->{last_statement}->params, [41, 'UTC', '01-01', 'UTC', '03-16'],
    'all-years shortcuts use the same sampled calendar date';

my $shortcut_error = eval {
    $handler->query($engine, {
        select => ['id'],
        filters => [{field => 'occurred_at', op => 'date_shortcut', value => 'forever'}],
    });
    undef;
} // $@;
is $shortcut_error->code, 'invalid_api_query',
    'unknown semantic date shortcuts fail closed';

$shortcut_error = eval {
    $handler->query($engine, {
        select => ['id'],
        filters => [{field => 'status', op => 'date_shortcut', value => 'this_week'}],
    });
    undef;
} // $@;
is $shortcut_error->code, 'invalid_api_query',
    'date shortcuts cannot be applied to non-temporal fields';

$result = $handler->query($engine, {view => 'active_directory'});
is_deeply $result->{columns}, [qw(id name status)],
    'a view applies its named projection';
is_deeply $result->{query_library}, {
    segments => ['active'],
    projections => ['directory'],
    projection => 'directory',
    ordering => 'by_name',
    views => ['active_directory'],
}, 'the response reports every applied query-library component';
like $adapter->{last_statement}->sql, qr/(?<![\w"\$.])s0\.status = \$2/,
    'a view applies its segment after the required predicate';

$result = $handler->query($engine, {
    projection => ['directory'],
    segments => ['active', 'active'],
    limit => 0,
});
is_deeply $result->{query_library}{segments}, ['active'],
    'duplicate requested segments are applied once';
is $result->{limit}, 0, 'a caller may explicitly request a zero-row result';

my $error = eval {
    $handler->query($engine, {select => ['tenant_id']});
    undef;
} // $@;
is $error->code, 'hidden_field',
    'internal domain dependencies cannot be selected through the handler';
is_deeply $error->details, {field => 'tenant_id'}, 'the refusal names the hidden field';

$error = eval {
    $handler->query($engine, {
        select => ['id'], filters => [
            {field => 'status', op => 'in', value => [qw(A B C D E)]},
        ],
    });
    undef;
} // $@;
is $error->code, 'invalid_api_query', 'configured filter-value limits are enforced';
like $error->message, qr/Too many in filter values/,
    'limit errors identify the rejected query shape';

$error = eval {
    $handler->query($engine, {select => ['id'], surprise => 1});
    undef;
} // $@;
is_deeply $error->details, {properties => ['surprise']},
    'unknown request properties fail closed with stable details';

$error = eval {
    Selecto::API::EngineHandler->new(max_limit => 5, default_limit => 6);
    undef;
} // $@;
is $error->code, 'invalid_api_handler',
    'an inconsistent handler limit configuration is rejected';
$error = eval {
    Selecto::API::EngineHandler->new(max_write_count => 0);
    undef;
} // $@;
is $error->code, 'invalid_api_handler',
    'write cardinality configuration must allow at least one row';

my $api = Selecto::API->new(domain => $domain, base_path => '/api/v1/records');
is $handler->describe_openapi($api), $api,
    'OpenAPI decoration returns the same API object';
my $schema = $api->openapi_document->{components}{schemas}{SelectoQuery};
is_deeply $api->openapi_document->{components}{schemas}{SelectoSubtableMetadata}{required},
    [qw(columns limit complete)], 'OpenAPI response advertises bounded complete subtable metadata';
ok $api->openapi_document->{components}{schemas}{SelectoSubtableMetadata}{properties}{complete}{const},
    'OpenAPI completeness is true for successful responses';
is_deeply $api->openapi_document->{paths}{'/api/v1/records/query'}{post}{responses}{200}{content}{'application/json'}{schema},
    {'$ref' => '#/components/schemas/SelectoQueryResponse'}, 'OpenAPI query response uses the metadata schema';
for my $op (qw(starts_with starts_with_ci text_contains text_contains_ci ends_with ends_with_ci)) {
    ok grep({ $_ eq $op } @{$api->openapi_document->{components}{schemas}{SelectoFilter}{properties}{op}{enum}}),
        "OpenAPI advertises $op query filters";
    ok !grep({ $_ eq $op } @{$api->openapi_document->{components}{schemas}{SelectoWriteFilter}{properties}{op}{enum}}),
        "query text matching does not broaden write filters";
}
is $schema->{properties}{select}{maxItems}, 4,
    'OpenAPI field limits come from handler configuration';
is_deeply $schema->{properties}{select}{items}{oneOf}[1],
    {'$ref' => '#/components/schemas/SelectoSelection'},
    'OpenAPI select entries advertise explicit field aliases';
is_deeply $schema->{properties}{select}{items}{oneOf}[2],
    {'$ref' => '#/components/schemas/SelectoSubtableSelection'},
    'OpenAPI select entries advertise explicit subtable arrays';
is_deeply $api->openapi_document->{components}{schemas}{SelectoSelection}{required},
    ['field'],
    'OpenAPI selection objects require a field while alias and format stay optional';
my @formats = @{$api->openapi_document->{components}{schemas}{SelectoSelection}{properties}{format}{enum}};
ok grep($_ eq 'iso8601', @formats),
    'OpenAPI advertises the standard API date format';
ok grep($_ eq 'day_of_week', @formats),
    'OpenAPI advertises day names';
ok grep($_ eq 'day_of_week_num', @formats),
    'OpenAPI advertises ISO day numbers separately';
for my $format (qw(
    rfc3339_millis epoch_seconds epoch_milliseconds iso_week iso_week_date
    day_of_year timezone_offset
)) {
    ok grep($_ eq $format, @formats),
        "OpenAPI advertises the $format format";
}
is $schema->{properties}{filters}{maxItems}, 3,
    'OpenAPI filter limits come from handler configuration';
is $schema->{properties}{limit}{maximum}, 50,
    'OpenAPI result limits come from handler configuration';
is $schema->{properties}{limit}{default}, 12,
    'OpenAPI default result limit comes from handler configuration';
is $schema->{properties}{timezone}{example}, 'America/New_York',
    'OpenAPI advertises the query timezone contract';
is_deeply $schema->{properties}{row_format}{enum}, [qw(arrays objects)],
    'OpenAPI advertises both consistent row representations';
ok !exists($schema->{properties}{'no-normal'}),
    'the superseded no-normal flag is not part of the API contract';
my $filter_schema = $api->openapi_document->{components}{schemas}{SelectoFilter};
ok grep($_ eq 'date_shortcut', @{$filter_schema->{properties}{op}{enum}}),
    'OpenAPI advertises semantic date-shortcut filters';
is $filter_schema->{'x-selecto-date-shortcuts'}[3]{id}, 'this_week',
    'OpenAPI publishes the shared date-shortcut catalog';
my $write_schema = $api->openapi_document->{components}{schemas}{SelectoWrite};
is_deeply $write_schema->{properties}{operation}{enum}, [qw(insert update upsert delete)],
    'OpenAPI publishes the portable governed write operations';
is $write_schema->{properties}{expected_count}{maximum}, 1000,
    'OpenAPI publishes the bounded write cardinality';
is_deeply $api->openapi_document->{paths}{'/api/v1/records/write'}{post}{requestBody}
    {content}{'application/json'}{schema},
    {'$ref' => '#/components/schemas/SelectoWrite'},
    'OpenAPI binds the write endpoint to the governed write request schema';
{
    my $copy = Selecto::API->new(
        domain => $domain, base_path => "/api/v1/host-properties",
    );
    my $describer = Selecto::API::EngineHandler->new;
    ok !eval { $describer->describe_write_property($copy, rush => {type => 'boolean'}); 1 },
        'a host write property needs the described write schema';
    $describer->describe_openapi($copy);
    $describer->describe_write_property($copy, rush => {type => 'boolean'},
        operations => [qw(insert update)], examples => {insert => JSON::PP::true},
        description => 'Rush the order.');
    is_deeply $copy->openapi_document->{components}{schemas}{SelectoWrite}{properties}{rush},
        {type => 'boolean', description => 'Rush the order.',
            'x-selecto-operations' => [qw(insert update)], 'x-selecto-examples' => {insert => JSON::PP::true}},
        'a host write property publishes its operations and examples for consoles';
    $describer->describe_write_property($copy, origin => {type => 'string'},
        choices => [{label => 'Your own company', value => 'consignor'}, {label => 'By key', value => {key => 'LOT7'}}]);
    is_deeply $copy->openapi_document->{components}{schemas}{SelectoWrite}{properties}{origin}{'x-selecto-example-choices'},
        [{label => 'Your own company', value => 'consignor'}, {label => 'By key', value => {key => 'LOT7'}}],
        'and labelled examples of its alternative forms';
    my ($field) = sort keys %{$copy->domain->{source}{columns}};
    $describer->describe_write_property($copy, origin => {type => 'string'}, replaces => [$field]);
    is_deeply $copy->openapi_document->{components}{schemas}{SelectoWrite}{properties}{origin}{'x-selecto-replaces'},
        [$field], 'and the root fields it is given instead of';
    for my $bad (
        [assignments => {type => 'object'}],
        ['two words' => {type => 'string'}],
        [vehicles => {type => 'array'}, operations => ['select']],
        [vehicles => {type => 'array'}, examples => {query => []}],
        [origin => {type => 'string'}, choices => [{label => '', value => 'x'}]],
        [origin => {type => 'string'}, choices => [{label => 'No value'}]],
        [origin => {type => 'string'}, replaces => ['no_such_field']],
        [origin => {type => 'string'}, replaces => []],
        [origin => {type => 'string'}, replaces => ['tenant_id']],
    ) {
        my ($name, $schema, @options) = @$bad;
        my $error = eval { $describer->describe_write_property($copy, $name, $schema, @options); 1 } ? undef : $@;
        is eval { $error->code }, 'invalid_api_host', "write property $name refused: @options";
    }
    is_deeply $copy->openapi_document->{components}{schemas}{SelectoWrite}{properties}{origin}{'x-selecto-replaces'},
        [$field], 'a refused withheld field is never published';
    my $properties = $copy->openapi_document->{components}{schemas}{SelectoWrite}{properties};
    $properties->{api_owned} = {type => 'string'};   # as a later governed property would be
    my $error = eval { $describer->describe_write_property($copy, api_owned => {type => 'object'}); 1 } ? undef : $@;
    is eval { $error->code }, 'invalid_api_host', 'a property the API put on the write schema is never replaced';
    is_deeply $properties->{api_owned}, {type => 'string'}, 'and keeps the API description';
}
is_deeply
    $api->openapi_document->{paths}{'/api/v1/records/query'}{post}{parameters}[0]{schema}{enum},
    [qw(json csv tsv), (Selecto::API::ResultFormatter->capabilities->{xlsx} ? 'xlsx' : ())],
    'OpenAPI advertises installed query response formats';
is
    $api->openapi_document->{paths}{'/api/v1/records/query'}{post}{parameters}[1]{name},
    'filename',
    'OpenAPI advertises the optional response download filename';
like
    $api->openapi_document->{paths}{'/api/v1/records/query'}{post}{parameters}[1]{description},
    qr/matching extension is required/,
    'OpenAPI documents the required filename extension';
is_deeply [sort keys %{
    $api->openapi_document->{paths}{'/api/v1/records/query'}{post}{responses}{200}{content}
}], [sort(qw(application/json text/csv text/tab-separated-values),
    (Selecto::API::ResultFormatter->capabilities->{xlsx}
        ? 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' : ()))],
    'OpenAPI publishes the installed response media types';
ok !exists($api->openapi_document->{security}),
    'generic OpenAPI decoration does not invent host authentication';

done_testing;
