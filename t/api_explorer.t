use 5.034;
use strict;
use warnings;
use Test::More;
use DBI;
use JSON::PP ();
use Selecto;
use Selecto::API::Explorer;

plan skip_all => 'DBD::SQLite is required' unless eval { require DBD::SQLite; 1 };

my $json = JSON::PP->new->utf8->canonical;
my ($t, $f) = (JSON::PP::true, JSON::PP::false);
my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', undef, undef, {RaiseError => 1, PrintError => 0, sqlite_unicode => 1});
$dbh->do('CREATE TABLE ex_tasks (id INTEGER PRIMARY KEY, team_id INTEGER, owner_id INTEGER, title TEXT, state TEXT,
    hours NUMERIC, points INTEGER, done INTEGER, due_on TEXT, started_at TEXT, logged_at TEXT, note TEXT)');
$dbh->do('CREATE TABLE ex_owners (id INTEGER PRIMARY KEY, name TEXT)');
$dbh->do('CREATE TABLE ex_steps (id INTEGER PRIMARY KEY, task_id INTEGER, label TEXT)');
my @tasks = (
    [1, 3, 1, 'Alpha plan', 'open', '1.50', 2, 1, '2026-05-01', '2026-05-01 08:00:00', '2026-05-01T15:00:00Z', 'n1'],
    [2, 3, 1, 'beta 10%', 'open', '2.25', 5, 0, '2026-05-09', '2026-05-09 23:30:00', '2026-05-10T05:30:00Z', 'n2'],
    [3, 3, 2, 'Gamma_x', 'done', undef, 8, 1, '2026-04-20', '2026-04-20 12:00:00', '2026-04-20T18:00:00Z', 'n3'],
    [4, 3, undef, 'alpha review', 'done', '4.00', 1, undef, '2025-12-30', '2025-12-30 07:00:00', '2025-12-30T14:00:00Z', 'n4'],
    [5, 4, 1, 'other team', 'open', '9.00', 3, 1, '2026-05-09', '2026-05-09 10:00:00', '2026-05-09T16:00:00Z', 'n5'],
);
$dbh->do('INSERT INTO ex_tasks VALUES (?,?,?,?,?,?,?,?,?,?,?,?)', undef, @$_) for @tasks;
$dbh->do('INSERT INTO ex_owners VALUES (?,?)', undef, @$_) for [1, 'Ada'], [2, 'Bo'];
$dbh->do('INSERT INTO ex_steps VALUES (?,?,?)', undef, @$_) for [1, 1, 's1'], [2, 1, 's2'], [3, 3, 's3'];

my $domain = Selecto::Domain->parse({
    schema_version => 3,
    domain_version => '1.0.0',
    name => 'Explorer_tasks',
    label => 'Explorer tasks',
    source => {
        source_table => 'ex_tasks',
        primary_key => 'id',
        rows => { tenant => 'team_id' },
        field_order => [qw(id team_id owner_id title state hours points done due_on started_at logged_at note)],
        columns => {
            id => {
                type => 'integer',
                nullable => $f,
            },
            team_id => {
                type => 'integer',
                hidden => JSON::PP::true,
            },
            owner_id => {
                type => 'integer',
                hidden => JSON::PP::true,
            },
            title => {
                type => 'string',
                nullable => $f,
                groupable => $f,
            },
            state => {
                type => 'string',
                nullable => $f,
            },
            hours => {
                type => 'decimal',
            },
            points => {
                type => 'integer',
                nullable => $f,
            },
            done => {
                type => 'boolean',
            },
            due_on => {
                type => 'date',
                nullable => $f,
            },
            started_at => {
                type => 'naive_datetime',
                nullable => $f,
            },
            logged_at => {
                type => 'utc_datetime',
                nullable => $f,
            },
            note => {
                type => 'string',
                hidden => JSON::PP::true,
            },
        },
        associations => {
            owner => {
                to => 'owner',
                on => { owner_id => 'id' },
                join => 'left',
                cardinality => 'one',
            },
            steps => {
                to => 'steps',
                on => { id => 'task_id' },
                join => 'left',
                cardinality => 'many',
            },
        },
    },
    schemas => {
        owner => {
            source_table => 'ex_owners',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id name)],
            columns => {
                id => {
                    type => 'integer',
                    nullable => $f,
                },
                name => {
                    type => 'string',
                    nullable => $f,
                },
            },
        },
        steps => {
            source_table => 'ex_steps',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id task_id label)],
            columns => {
                id => {
                    type => 'integer',
                    nullable => $f,
                },
                task_id => {
                    type => 'integer',
                    hidden => JSON::PP::true,
                },
                label => {
                    type => 'string',
                    nullable => $f,
                },
            },
        },
    },
    query_library => {segments => {open => {filters => [['eq', 'state', 'open']]}}},
}, strict => 1);
my $adapter = Selecto->adapter(sqlite => (dbh => $dbh));
my $engine = Selecto::Engine->new(domain => $domain, adapter => $adapter, scope => {tenant => 3});
my $unscoped = Selecto::Engine->new(domain => $domain, adapter => $adapter);
my %host = (base_path => '/x/tasks', id => 'tasks', publication => 'pub-1', clock => '2026-05-10T02:00:00Z',
    default_limit => 3, count_exact => 1, collection_limit => 2,
    limits => {max_limit => 10, max_offset => 5, max_select => 6, max_filters => 4, max_filter_depth => 2,
        max_filter_values => 3, max_orders => 2, max_group_by => 2, max_aggregates => 4, max_groups => 8,
        max_result_cells => 12, max_buckets => 3, max_export_rows => 4, max_count_rows => 3});
my $explorer = Selecto::API::Explorer->new(%host);

my $features = $json->decode($explorer->request($engine, {method => 'GET', path => '/x/tasks/explorer-features'})->{body});
sub post {
    my ($query, %options) = @_;
    my $response = $explorer->request($options{engine} // $engine, {method => 'POST', path => '/x/tasks/explorer-query',
        content_type => $options{content_type} // 'application/json', accept => $options{accept},
        body => $options{body} // {format => 'selecto.explorer-query', format_version => 1,
            domain => {fingerprint => $features->{domain}{fingerprint}},
            features => {revision => $features->{revision}}, request_id => 'r1', query => $query}});
    my $body = ($response->{content_type} // '') =~ m{json} ? $json->decode($response->{body}) : $response->{body};
    return ($response->{status}, $body, $response);
}
sub rows { my ($status, $body) = post(@_); return $status == 200 ? $body->{data}{rows} : "$status $body->{error}{code}" }
sub refusal { my ($status, $body) = post(@_); return "$status " . ($body->{error}{code} // '') }

subtest 'features document' => sub {
    is $features->{format}, 'selecto.explorer-features';
    is $features->{domain}{fingerprint}, $domain->fingerprint;
    is_deeply [map { $_->{id} } @{$features->{fields}}],
        [qw(done due_on hours id logged_at points started_at state title owner.id owner.name steps.id steps.label)],
        'public fields: root, to-one, then to-many; withheld fields absent';
    my %field = map { ($_->{id} => $_) } @{$features->{fields}};
    is_deeply $field{done}{aggregates}, [qw(count count_distinct true_count false_count true_percentage)];
    is_deeply $field{title}{buckets}, [], 'groupable: false disables buckets';
    is $field{title}{groupable}, $f;
    is $field{'owner.name'}{nullable}, $t, 'to-one fields are nullable';
    is $field{'steps.label'}{collection}, 'steps';
    is $field{'steps.label'}{sortable}, $f;
    is $features->{supports}{timezones}, 'utc', 'SQLite converts instants only to UTC';
    is_deeply $features->{collections}, [{id => 'steps', path => 'steps', label => 'steps', limit => 2}];
    is_deeply $features->{query_library}{segments}, [{name => 'open', parameters => []}];
    like $features->{revision}, qr/\Asha256:[0-9a-f]{64}\z/;
    my $again = $json->decode($explorer->request($engine, {method => 'GET', path => '/x/tasks/explorer-features'})->{body});
    is $again->{revision}, $features->{revision}, 'revision is stable';
    my $restricted = Selecto::API::Explorer->new(%host, supports => {rollup => 0});
    isnt $json->decode($restricted->request($engine, {method => 'GET', path => '/x/tasks/explorer-features'})->{body})->{revision},
        $features->{revision}, 'revision changes with supports';
};

subtest 'manifest' => sub {
    my $manifest = $json->decode($explorer->request($engine, {method => 'GET', path => '/x/tasks'})->{body});
    is_deeply $manifest->{profiles}, ['remote_query.v1', 'remote_query.explorer.v1', 'remote_lookup.v1'];
    is_deeply [map { "$_->{method} $_->{path}" } grep { $_->{operation_id} =~ /Explorer/ } @{$manifest->{routes}}],
        ['GET /x/tasks/explorer-features', 'POST /x/tasks/explorer-query'];
};

subtest 'detail' => sub {
    my ($status, $body) = post({select => ['id', 'owner.name', ['steps.label']], order_by => [{field => 'id'}], limit => 2});
    is $status, 200;
    is_deeply $body->{data}{rows}, [[1, 'Ada', [['s1'], ['s2']]], [2, 'Ada', []]];
    is_deeply $body->{data}{page}, {limit => 2, offset => 0, has_more => $t};
    is_deeply $body->{data}{subtables}, {steps => {columns => ['steps.label'], limit => 2, complete => $t}};
    is $body->{meta}{request_id}, 'r1';
    is_deeply rows({select => ['id', {field => 'hours', alias => 'h'}], filters => [{field => 'hours', op => 'gte', value => '2'}],
        row_format => 'objects'}), [{id => 2, h => '2.25'}, {id => 4, h => '4'}], 'objects, decimal strings, team scope';
    is_deeply rows({select => ['id'], filters => [{any => [{field => 'state', op => 'eq', value => 'done'},
        {all => [{field => 'done', op => 'eq', value => $t}, {field => 'points', op => 'lt', value => 3}]}]}]}),
        [[1], [3], [4]], 'nested any/all';
    is_deeply rows({select => ['id'], filters => [{field => 'due_on', op => 'date_shortcut', value => 'today'}]}),
        [], 'today from the trusted clock (UTC)';
    is_deeply rows({select => ['id'], filters => [{field => 'due_on', op => 'date_shortcut', value => 'today'}],
        timezone => 'America/Denver'}), [[2]], 'today in the request zone';
    is_deeply rows({select => ['id'], segments => ['open']}), [[1], [2]], 'segment';
    is_deeply rows({select => ['id', {field => 'started_at', alias => 'd', format => 'day'}], filters => [{field => 'id', op => 'eq', value => 2}]}),
        [[2, '2026-05-09']], 'formatted selection';
    is refusal({select => ['id'], filters => [{field => 'logged_at', op => 'date_shortcut', value => 'today'}],
        timezone => 'America/Denver'}), '501 operation_unsupported', 'a UTC-only host refuses converting instants';
    is_deeply rows({select => ['id'], filters => [{field => 'logged_at', op => 'date_shortcut', value => 'today'}]}),
        [[2]], 'instant shortcuts in UTC';
    my ($count_status, $count) = post({select => ['id'], filters => [{field => 'state', op => 'eq', value => 'open'}], count => 'exact', limit => 1});
    is $count->{data}{total_count}, 2, 'bounded exact count';
    is refusal({select => ['id'], count => 'exact'}), '422 count_unavailable', 'count above max_count_rows';
};

subtest 'text operators' => sub {
    is_deeply rows({select => ['id'], filters => [{field => 'title', op => 'starts_with', value => 'alpha'}]}), [[4]],
        'starts_with is case-sensitive on SQLite';
    is_deeply rows({select => ['id'], filters => [{field => 'title', op => 'starts_with_ci', value => 'alpha'}]}), [[1], [4]];
    is_deeply rows({select => ['id'], filters => [{field => 'title', op => 'text_contains', value => '%'}]}), [[2]];
    is_deeply rows({select => ['id'], filters => [{field => 'title', op => 'text_contains', value => '_'}]}), [[3]];
    is_deeply rows({select => ['id'], filters => [{field => 'title', op => 'ends_with', value => 'Plan'}]}), [];
    is_deeply rows({select => ['id'], filters => [{field => 'title', op => 'ends_with_ci', value => 'PLAN'}]}), [[1]];
};

subtest 'aggregates and groups' => sub {
    is_deeply rows({select => [{aggregate => 'count', alias => 'n'}, {aggregate => 'sum', field => 'hours', alias => 's'},
        {aggregate => 'true_percentage', field => 'done', alias => 'p'}]}), [[4, '7.75', '66.6666666666667']], 'summary';
    is_deeply rows({group_by => ['state'], select => ['state', {aggregate => 'sum', field => 'hours', alias => 'h', ignore_nulls => 'auto'},
        {aggregate => 'true_count', field => 'done', alias => 'y'}]}), [['done', '4', 1], ['open', '3.75', 1]], 'grouped';
    is_deeply rows({group_by => [{field => 'due_on', alias => 'm', format => 'month'}], select => [{group => 'm'},
        {aggregate => 'count', alias => 'n'}], order_by => [{field => 'n', direction => 'desc'}]}),
        [['2026-05', 2], ['2025-12', 1], ['2026-04', 1]], 'formatted groups ordered by an aggregate, then the key';
    is_deeply rows({group_by => [{field => 'points', alias => 'b', buckets => {kind => 'numeric', ranges => [{max => 2, label => 'low'},
        {min => 5, label => 'high'}]}}], select => [{group => 'b'}, {aggregate => 'count', alias => 'n'}]}),
        [['low', 2], ['high', 2]], 'range buckets in range order';
    is_deeply rows({group_by => [{field => 'due_on', alias => 'b', buckets => {kind => 'elapsed_days', ranges => [{max => 0, label => 'today'},
        {min => 1, label => 'past'}]}}], select => [{group => 'b'}, {aggregate => 'count', alias => 'n'}], timezone => 'America/Denver'}),
        [['today', 1], ['past', 3]], 'elapsed days from the trusted clock';
    is_deeply rows({group_by => [{field => 'points', alias => 'b', buckets => {kind => 'numeric', step => 4}}],
        select => [{group => 'b'}, {aggregate => 'count', alias => 'n'}]}), [['0-3', 2], ['4-7', 1], ['8-11', 1]], 'steps';
    is_deeply rows({select => [{aggregate => 'bucket_count', field => 'points', alias => 'c',
        buckets => {kind => 'numeric', ranges => [{max => 4, label => 'a'}, {min => 2, label => 'b'}]}}]}), [[2, 3]], 'bucket_count';
    my ($status, $body) = post({group_by => ['state', 'done'], select => ['state', 'done', {aggregate => 'count', alias => 'n'}],
        rollup => $t, limit => 10});
    is_deeply $body->{data}{rows}, [['done', undef, 1], ['done', $t, 1], ['done', undef, 2], ['open', $f, 1], ['open', $t, 1],
        ['open', undef, 2], [undef, undef, 4]], 'rollup in group-path order';
    is_deeply [map { $_->{kind} } @{$body->{data}{row_meta}}], [qw(detail detail subtotal detail detail subtotal total)];
    is_deeply $body->{data}{row_meta}[0]{drilldown}, {column => 'done',
        filters => [{field => 'state', op => 'eq', value => 'done'}, {field => 'done', op => 'is_null'}]};
    is_deeply rows({select => ['id'], filters => $body->{data}{row_meta}[0]{drilldown}{filters}}), [[4]], 'drilldown';

    # The host allows 8 grouped rows; the open tasks alone make a 6-row cube.
    my %all = (group_by => ['state', 'done'], select => ['state', 'done', {aggregate => 'count', alias => 'n'}], limit => 10);
    my %grouped = (%all, filters => [{field => 'state', op => 'eq', value => 'open'}]);
    my ($cube_status, $cube) = post({%grouped, cube => $t});
    diag explain $cube unless $cube_status == 200;
    is_deeply $cube->{data}{rows}, [['open', $f, 1], ['open', $t, 1], ['open', undef, 2],
        [undef, $f, 1], [undef, $t, 1], [undef, undef, 2]],
        'cube: every combination, rows holding an earlier group first';
    is_deeply [map { join ',', $_->{kind}, @{$_->{groups}} } @{$cube->{data}{row_meta}}],
        ['detail,state,done', 'detail,state,done', 'subtotal,state', 'subtotal,done', 'subtotal,done', 'total'],
        'cube rows name the groups they hold';
    is_deeply $cube->{data}{row_meta}[3]{drilldown}, {column => 'done', filters => [{field => 'done', op => 'eq', value => $f}]},
        'a row without the first group drills down on what it holds';
    ok !exists($body->{data}{row_meta}[0]{groups}), 'rollup row_meta is unchanged';
    is refusal({%all, cube => $t}), '422 result_limit_exceeded', 'cube rows count toward max_groups';

    my (undef, $sets) = post({%grouped, grouping_sets => [[1], [0], []]});
    is_deeply $sets->{data}{rows}, [['open', undef, 2], [undef, $f, 1], [undef, $t, 1], [undef, undef, 2]], 'named grouping sets';
    is_deeply [map { $_->{kind} } @{$sets->{data}{row_meta}}], [qw(subtotal subtotal subtotal total)];
    is_deeply rows({%all, grouping_sets => [[0, 1], [0], []]}), rows({%all, rollup => $t}), 'prefix sets equal the rollup';
    is_deeply rows({%all, grouping_sets => [[1, 0]]}), rows({%all}), 'one full set equals plain grouping';
    is_deeply rows({group_by => ['state'], select => ['state', {aggregate => 'count', alias => 'n'}], cube => $t}),
        rows({group_by => ['state'], select => ['state', {aggregate => 'count', alias => 'n'}], rollup => $t}),
        'a one-group cube equals its rollup';
    # The host allows 12 cells: one detail row makes a 4-row, 3-column cube.
    my (undef, $cube_grid) = post({%all, cube => $t, complete => $t, filters => [
        {field => 'state', op => 'eq', value => 'open'}, {field => 'done', op => 'eq', value => $t}]});
    is_deeply $cube_grid->{data}{rows}, [['open', $t, 1], ['open', undef, 1], [undef, $t, 1], [undef, undef, 1]],
        'a complete grid may carry its cube totals';
    is refusal({%grouped, cube => $t, complete => $t}), '422 result_limit_exceeded', 'and its totals count toward max_result_cells';
    my (undef, $paged_cube) = post({%grouped, cube => $t, limit => 2, offset => 3});
    is_deeply $paged_cube->{data}{rows}, [[undef, $f, 1], [undef, $t, 1]], 'cube rows are paged together';

    for my $bad (
        [{%grouped, cube => $t, rollup => $t}, 'cube with rollup'],
        [{%grouped, cube => $t, grouping_sets => [[0], [1]]}, 'cube with grouping_sets'],
        [{%grouped, cube => $t, order_by => [{field => 'state'}]}, 'cube with an ordering'],
        [{%grouped, grouping_sets => []}, 'no sets'],
        [{%grouped, grouping_sets => [[0]]}, 'a group in no set'],
        [{%grouped, grouping_sets => [[0, 1], [1, 0]]}, 'the same set twice'],
        [{%grouped, grouping_sets => [[0, 0], [1]]}, 'a group twice in a set'],
        [{%grouped, grouping_sets => [[0, 2], [1]]}, 'a position that does not exist'],
        [{%grouped, grouping_sets => [['state'], [1]]}, 'a name instead of a position'],
        [{%grouped, grouping_sets => [[0], [1]], complete => $t}, 'a complete grid of named sets'],
        [{%grouped, rollup => $t, complete => $t}, 'a complete grid of a rollup'],
        [{select => ['id'], cube => $t}, 'cube without groups'],
        [{select => ['id'], grouping_sets => [[0]]}, 'grouping_sets without groups'],
    ) {
        is refusal($bad->[0]), '422 invalid_query', "refused: $bad->[1]";
    }
    my ($grid_status, $grid) = post({group_by => ['state', 'done'], select => ['state', 'done', {aggregate => 'count', alias => 'n'}],
        complete => $t, limit => 4});
    is $grid->{data}{complete}, $t;
    is refusal({group_by => ['state', 'done'], select => ['state', 'done', {aggregate => 'count', alias => 'n'}], complete => $t, limit => 3}),
        '422 result_limit_exceeded', 'complete overflow';
};

subtest 'export' => sub {
    my (undef, $plain, $response) = post({select => ['id'], limit => 1}, accept => 'text/csv');
    is $response->{content_type}, 'application/json; charset=utf-8', 'Accept applies only to exports';
    is $plain->{data}{format}, 'selecto.explorer-query-result';
    my ($status, $body, $export) = post({select => ['id', 'title', 'done'], order_by => [{field => 'id'}],
        export => {all_rows => $t, shape => 'rows'}}, accept => 'text/csv');
    is $status, 200;
    is $export->{content_type}, 'text/csv; charset=utf-8';
    is $export->{body}, "id,title,done\r\n1,Alpha plan,true\r\n2,beta 10%,false\r\n3,Gamma_x,true\r\n4,alpha review,\r\n";
    my (undef, undef, $rows_json) = post({select => ['id', 'title', 'done'], order_by => [{field => 'id'}],
        export => {all_rows => $t, shape => 'rows'}}, accept => 'application/json');
    my $fp = $domain->fingerprint;
    is $rows_json->{body},
        '{"data":{"columns":["id","title","done"],"domain":{"fingerprint":"' . $fp . '"},"features":{"revision":"'
        . $features->{revision}
        . '"},"format":"selecto.explorer-query-result","format_version":1,"rows":[[1,"Alpha plan",true],[2,"beta 10%",false],[3,"Gamma_x",true],[4,"alpha review",null]]},"meta":{"request_id":"r1","timezone":"UTC"},"ok":true}',
        'row JSON export carries publication members and request_id';
    my (undef, $no_req_id) = post({select => ['id'], order_by => [{field => 'id'}],
        export => {all_rows => $t, shape => 'rows'}}, accept => 'application/json',
        body => {format => 'selecto.explorer-query', format_version => 1,
            query => {select => ['id'], order_by => [{field => 'id'}],
                export => {all_rows => $t, shape => 'rows'}}});
    is $no_req_id->{data}{format}, 'selecto.explorer-query-result', 'row JSON export without request_id keeps format';
    is $no_req_id->{data}{format_version}, 1, 'row JSON export without request_id keeps format_version';
    is_deeply $no_req_id->{data}{domain}, {fingerprint => $fp}, 'row JSON export without request_id keeps domain fingerprint';
    is_deeply $no_req_id->{data}{features}, {revision => $features->{revision}}, 'row JSON export without request_id keeps features revision';
    is_deeply $no_req_id->{meta}, {timezone => 'UTC'}, 'row JSON export omits request_id when absent';
    my (undef, undef, $grid) = post({group_by => ['state', 'done'], select => ['state', 'done', {aggregate => 'count', alias => 'n'}],
        export => {all_rows => $t, shape => 'grid'}}, accept => 'application/json');
    is $grid->{body},
        '{"data":{"columns":["state","","false","true"],"domain":{"fingerprint":"' . $fp . '"},"features":{"revision":"'
        . $features->{revision}
        . '"},"format":"selecto.explorer-query-result","format_version":1,"rows":[["done",1,null,1],["open",null,1,1]]},"meta":{"request_id":"r1","timezone":"UTC"},"ok":true}',
        'grid JSON export carries publication members and request_id';
    is refusal({select => ['id'], export => {all_rows => $t}}, accept => 'application/pdf'), '406 response_format_not_acceptable';
};

subtest 'export guard' => sub {
    my $query = {select => ['id'], order_by => [{field => 'id'}], export => {all_rows => $t, shape => 'rows'}};
    my $send = sub {
        my ($host, $q, %options) = @_;
        my $response = $host->request($options{engine} // $engine, {method => 'POST', path => '/x/tasks/explorer-query',
            content_type => exists($options{content_type}) ? $options{content_type} : 'application/json',
            accept => exists($options{accept}) ? $options{accept} : 'text/csv',
            body => $options{body} // {format => 'selecto.explorer-query', format_version => 1,
                domain => {fingerprint => $features->{domain}{fingerprint}}, request_id => 'r1', query => $q}});
        my $code = ($response->{content_type} // '') =~ m{json} ? ($json->decode($response->{body})->{error}{code} // '') : '';
        return "$response->{status} $code" =~ s/ \z//r;
    };
    my @calls;
    my $guarded = Selecto::API::Explorer->new(%host, export_guard => sub {
        my ($format, $run) = @_;
        my $response = $run->();
        push @calls, [$format, $response->{status}];
        return $response;
    });
    is $send->($guarded, $query), '200', 'a guard that runs returns the file';
    is_deeply \@calls, [['csv', 200]], 'the guard sees the format and the outcome';
    my $guarded_json = $guarded->request($engine, {method => 'POST', path => '/x/tasks/explorer-query',
        content_type => 'application/json', accept => 'application/json',
        body => {format => 'selecto.explorer-query', format_version => 1,
            domain => {fingerprint => $features->{domain}{fingerprint}},
            features => {revision => $features->{revision}}, request_id => 'guarded-json', query => $query}});
    is $guarded_json->{status}, 200, 'guarded JSON export succeeds';
    is $guarded_json->{body},
        '{"data":{"columns":["id"],"domain":{"fingerprint":"' . $domain->fingerprint . '"},"features":{"revision":"'
        . $features->{revision}
        . '"},"format":"selecto.explorer-query-result","format_version":1,"rows":[[1],[2],[3],[4]]},"meta":{"request_id":"guarded-json","timezone":"UTC"},"ok":true}',
        'guarded JSON export retains publication members and request_id';
    @calls = ();
    is $send->($guarded, {select => ['id'], export => {all_rows => $t}}, engine => $unscoped), '403 missing_tenant_scope';
    is $send->($guarded, $query, content_type => undef), '415 unsupported_media_type';
    is $send->($guarded, $query, body => {format => 'selecto.explorer-query', format_version => 1,
        domain => {fingerprint => 'sha256:old'}, query => $query}), '409 stale_domain_fingerprint';
    is $send->($guarded, {select => ['note'], export => {all_rows => $t}}), '403 hidden_field';
    is $send->($guarded, {select => ['id'], export => {all_rows => $t}}, accept => 'application/pdf'), '406 response_format_not_acceptable';
    is_deeply \@calls, [], 'refusals come before the guard';
    my $limited = Selecto::API::Explorer->new(%host, limits => {%{$host{limits}}, max_export_rows => 2},
        export_guard => sub { my ($format, $run) = @_; my $r = $run->(); push @calls, [$format, $r->{status}]; $r });
    is $send->($limited, $query), '422 export_limit_exceeded', 'the export refusal is the response';
    is_deeply \@calls, [['csv', 422]], 'the guard sees the refusal';
    my $busy = Selecto::API::Explorer->new(%host, export_guard => sub { undef });
    is $send->($busy, $query), '429 export_busy', 'a guard that does not run refuses busy';
    is $send->($busy, {select => ['note'], export => {all_rows => $t}}), '403 hidden_field', 'validation before busy';
    is $send->($busy, {select => ['id'], limit => 1}, accept => undef), '200', 'non-export queries skip the guard';
    my $none = Selecto::API::Explorer->new(%host, supports => {export => []}, export_guard => sub { die 'not reached' });
    is $send->($none, $query), '501 operation_unsupported', 'no formats: 501 before the guard';
    is $send->($none, {select => ['note'], export => {all_rows => $t}}), '501 operation_unsupported', '501 before the field pre-pass';
    my $json_only = Selecto::API::Explorer->new(%host, supports => {export => ['json']}, export_guard => sub { die 'not reached' });
    is $send->($json_only, $query), '501 operation_unsupported', 'an unlisted format: 501 before the guard';
    ok !eval { Selecto::API::Explorer->new(%host, export_guard => 'x'); 1 }, 'export_guard must be code';
};

subtest 'refusal order' => sub {
    is refusal({select => ['id']}, body => []), '400 malformed_request';
    is refusal({select => ['id']}, content_type => 'text/plain'), '415 unsupported_media_type';
    is refusal(undef, content_type => 'text/plain', body => []), '415 unsupported_media_type', 'media type before envelope';
    is refusal({select => ['id']}, content_type => 'application/json; charset=utf-8') =~ s/ //r, '200', 'charset is allowed';
    is_deeply rows({select => ['id', 'hours'], order_by => [{field => 'hours', direction => 'asc'}]}),
        [[3, undef], [1, '1.5'], [2, '2.25']], 'detail nulls first ascending';
    is_deeply rows({select => ['id', 'done'], order_by => [{field => 'done', direction => 'desc'}], limit => 4}),
        [[1, $t], [3, $t], [2, $f], [4, undef]], 'detail nulls last descending';
    my (undef, $paged) = post({group_by => ['state', 'done'], select => ['state', 'done', {aggregate => 'count', alias => 'n'}],
        rollup => $t, limit => 2, offset => 2});
    is_deeply [map { $_->{kind} } @{$paged->{data}{row_meta}}], [qw(subtotal detail)], 'rollup rows are paged together';
    is $paged->{data}{page}{has_more}, $t;
    is refusal(undef, body => {format => 'selecto.explorer-query', format_version => 1, domain => {fingerprint => 'sha256:old'},
        query => {select => ['id']}}), '409 stale_domain_fingerprint';
    is refusal(undef, body => {format => 'selecto.explorer-query', format_version => 1,
        domain => {fingerprint => $features->{domain}{fingerprint}}, features => {revision => 'sha256:old'},
        query => {select => ['id']}}), '409 stale_explorer_features';
    is refusal({select => ['note']}, engine => $unscoped), '403 missing_tenant_scope', 'tenant scope before fields';
    is refusal({select => ['id', 'note', 'id'], limit => 99}), '403 hidden_field', 'withheld before shape';
    is refusal({select => ['id'], filters => [{any => [{field => 'state', op => 'eq', value => 'x'},
        {field => 'note', op => 'eq', value => 'n1'}]}]}), '403 hidden_field', 'withheld inside any';
    is refusal({select => ['id', ['steps.task_id']]}), '403 hidden_field', 'withheld child';
    is refusal({select => ['id', 'missing']}), '422 invalid_field';
    is refusal({group_by => ['title'], select => ['title']}), '422 invalid_field', 'groupable: false';
    my $bad_doc = Selecto::Domain::V3::Decode->copy($domain->{v3_document});
    $bad_doc->{query_library}{segments}{noted} = {
        parameters => {n => {type => 'string', required => $t}},
        filters => [['eq', 'note', ['param', 'n']]],
    };
    my $load_err = eval { Selecto::Domain->parse($bad_doc, strict => 1); undef } // $@;
    is $load_err && $load_err->details->{reason}, 'hidden_field_used',
        'v3 refuses a parameterized segment probing a hidden field at load time';
    is refusal({select => ['id', 'id']}), '422 invalid_query', 'duplicate column';
    is refusal({select => ['id'], limit => 11}), '422 invalid_query';
    is refusal({select => ['id'], having => []}), '422 invalid_query', 'closed query members';
    is refusal({select => ['state', {aggregate => 'count', alias => 'n'}]}), '422 invalid_query', 'ungrouped selection';
    is refusal({group_by => ['state'], select => ['state'], rollup => $t, order_by => [{field => 'state'}]}), '422 invalid_query';
    my $restricted = Selecto::API::Explorer->new(%host, count_exact => 0, supports => {buckets => 0});
    my $rfeatures = $json->decode($restricted->request($engine, {method => 'GET', path => '/x/tasks/explorer-features'})->{body});
    for my $query ({select => ['id'], count => 'exact'}, {group_by => [{field => 'points', alias => 'b',
        buckets => {kind => 'numeric', step => 2}}], select => [{group => 'b'}]}) {
        my $response = $restricted->request($engine, {method => 'POST', path => '/x/tasks/explorer-query',
            content_type => 'application/json', body => {format => 'selecto.explorer-query', format_version => 1,
                domain => {fingerprint => $rfeatures->{domain}{fingerprint}}, query => $query}});
        is $response->{status}, 501, 'unadvertised supports refuse with 501';
    }
    ok !exists $rfeatures->{limits}{max_count_rows}, 'max_count_rows only with count_exact';
};

subtest 'other routes reach remote_query.v1' => sub {
    my $response = $explorer->request($engine, {method => 'POST', path => '/x/tasks/query', content_type => 'application/json',
        body => {format => 'selecto.remote-query', format_version => 1, domain => {fingerprint => $engine->domain->fingerprint},
            query => {select => ['id'], limit => 1}}});
    is $response->{status}, 200;
    is $explorer->request($engine, {method => 'GET', path => '/x/tasks/nope'})->{status}, 404;
};

done_testing;
