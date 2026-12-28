use 5.034;
use strict;
use warnings;
use utf8;
use feature qw(signatures);
no warnings qw(experimental::signatures);

use Test::More;
use DBI ();
use JSON::PP ();
use Selecto ();
use Selecto::API::Spa ();
use Selecto::API::Spa::Graph ();
use Selecto::Domain ();
use Selecto::Engine ();

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

$SIG{__WARN__} = sub ($warning) { fail "no warning: $warning"; die $warning };

my $domain = Selecto::Domain->parse({
    schema_version => 3,
    domain_version => '1.0.0',
    name => 'Benchmarks',
    source => {
        source_table => 'runtimes',
        rows => 'shared',
        primary_key => 'id',
        field_order => [qw(id name group_name is_pure pattern_flag accent_hex workers p50_us p95_us unsortable_score internal_note)],
        columns => {
            id => {
                type => 'integer',
            },
            name => {
                type => 'string',
            },
            group_name => {
                type => 'string',
            },
            is_pure => {
                type => 'boolean',
            },
            pattern_flag => {
                type => 'string',
            },
            accent_hex => {
                type => 'string',
            },
            workers => {
                type => 'integer',
            },
            p50_us => {
                type => 'float',
            },
            p95_us => {
                type => 'float',
            },
            unsortable_score => {
                type => 'float',
            },
            internal_note => {
                type => 'string',
                hidden => JSON::PP::true,
            },
        },
    },
});

my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
$dbh->do(
    'CREATE TABLE runtimes (id INTEGER PRIMARY KEY, name TEXT, group_name TEXT, is_pure INTEGER, '
        . 'pattern_flag TEXT, accent_hex TEXT, workers INTEGER, p50_us REAL, p95_us REAL, '
        . 'unsortable_score REAL, internal_note TEXT)'
);
$dbh->do(
    "INSERT INTO runtimes VALUES "
        . "(1, 'Rust', 'compiled', 0, 'false', '#3b82f6', 4, 9.5, 18.0, 1.0, 'secret'),"
        . "(2, 'Zig', 'compiled', 0, '0', '#10b981', 4, 45.2, 80.5, 2.0, 'secret'),"
        . "(3, 'Go', 'managed', 1, 'true', 'not-a-hex', 4, 120.0, 240.0, 3.0, 'secret'),"
        . "(4, 'Perl', 'scripting', 1, '1', NULL, 4, 500.5, 1400.0, 4.0, 'secret'),"
        . "(5, 'Mystery', 'other', 0, NULL, '#abcdef', 4, 250.0, 600.0, 5.0, 'secret')"
);

my $engine = Selecto::Engine->new(domain => $domain, adapter => Selecto->adapter(sqlite => (dbh => $dbh)));

sub field ($id, $label, $type, %extra) {
    return {
        id                 => $id,
        label              => $label,
        type               => $type,
        selectable         => JSON::PP::true,
        sortable           => JSON::PP::true,
        groupable          => JSON::PP::true,
        aggregatable       => JSON::PP::true,
        filterOperators    => [qw(equals not_equals in not_in)],
        aggregateFunctions => $type =~ /\A(?:integer|float)\z/
          ? [qw(count count_distinct sum avg min max)]
          : [qw(count count_distinct min max)],
        %extra,
    };
}

my $descriptor = {
    schema        => 'selecto.spa.domain-descriptor/v1',
    schemaVersion => 1,
    id            => 'runtimes',
    name          => 'Benchmarks',
    source        => 'runtimes',
    primaryKey    => 'id',
    capabilities  => [qw(detail aggregate graph)],
    fields        => [
        field('source.id',               'Id',          'integer'),
        field('source.name',             'Runtime',     'text'),
        field('source.group_name',       'Group',       'text'),
        field('source.is_pure',          'Pure',        'boolean'),
        field('source.pattern_flag',     'Pattern',     'text'),
        field('source.accent_hex',       'Accent',      'text'),
        field('source.workers',          'Workers',     'integer'),
        field('source.p50_us',           'p50 (µs)',    'float'),
        field('source.p95_us',           'p95 (µs)',    'float'),
        field('source.unsortable_score', 'Score',       'float', sortable => JSON::PP::false),
    ],
};

my $spa = Selecto::API::Spa->new(domains => [{descriptor => $descriptor, engine => $engine}]);
my ($true, $false) = (JSON::PP::true, JSON::PP::false);
my $JSON = JSON::PP->new->canonical->utf8;

sub ask ($view, $state, %extra) {
    return {
        schema   => 'selecto.spa.query-request/v1',
        domainId => 'runtimes',
        view     => $view,
        state    => $state,
        filters  => {conjunction => 'and', items => []},
        page     => {number => 1, size => 30},
        %extra,
    };
}

sub post ($body, $api = $spa) {
    return $api->request({method => 'POST', path => '/api/selecto/query', body => $body});
}

subtest 'v1 backward compatibility omits additive graph keys' => sub {
    my $res = post(ask('graph', {
        groupBy    => ['source.name'],
        aggregates => [{field => 'source.p50_us', function => 'min', alias => 'p50'}],
        graph      => {chartType => 'bar'},
    }));
    is $res->{status}, 200, 'plain v1 graph succeeds';
    my $g = $res->{json}{graph};
    is $g->{chartType}, 'bar', 'chartType preserved';
    for my $key (qw(valueScale xScale showValues relativeMultiplier colorBy patternBy pointColors pointPatterns referenceLines)) {
        ok !exists $g->{$key}, "plain v1 response omits $key";
    }
};

subtest 'horizontal_bar + tail + log + styling groups + referenceLines + measure-field orderBy' => sub {
    my $res = post(ask('graph', {
        groupBy    => ['source.name', 'source.group_name', 'source.is_pure'],
        aggregates => [
            {field => 'source.p50_us', function => 'min', alias => 'p50 (µs)'},
            {field => 'source.p95_us', function => 'max', alias => 'p95 (µs)'},
        ],
        orderBy => [{field => 'source.p50_us', direction => 'asc'}],
        graph   => {
            chartType          => 'horizontal_bar',
            valueScale         => 'log',
            xScale             => 'linear',
            showValues         => $true,
            relativeMultiplier => 'min',
            colorBy            => 'source.group_name',
            patternBy          => 'source.is_pure',
            colorPalette       => {
                compiled  => '#3b82f6',
                managed   => '#22c55e',
                scripting => '#f97316',
            },
            referenceLines => [
                {value => 1000, label => '1 ms SLA', color => '#f59e0b', axis => 'left'},
            ],
            measures => [
                {chartType => 'bar'},
                {chartType => 'tail'},
            ],
        },
    }));
    is $res->{status}, 200, 'full v1.x graph request succeeds' or diag explain $res;
    my $g = $res->{json}{graph};
    is $g->{chartType}, 'horizontal_bar', 'chartType echoed';
    is $g->{valueScale}, 'log', 'valueScale echoed';
    is $g->{xScale}, 'linear', 'xScale echoed';
    ok JSON::PP::is_bool($g->{showValues}) && $g->{showValues}, 'showValues echoed as JSON boolean true';
    is $g->{relativeMultiplier}, 'min', 'relativeMultiplier echoed';
    is $g->{colorBy}, 'source.group_name', 'colorBy echoed';
    is $g->{patternBy}, 'source.is_pure', 'patternBy echoed';
    is_deeply $g->{labelFields}, ['source.name'], 'styling groups excluded from labelFields';
    is_deeply $g->{labels}, [qw(Rust Zig Go Mystery Perl)], 'numeric float sort by underlying measure field and clean labels';
    is_deeply $g->{pointColors}, ['#3b82f6', '#3b82f6', '#22c55e', undef, '#f97316'], 'pointColors aligned 1:1 with labels';
    is_deeply $g->{pointPatterns}, [undef, undef, 'hatch', undef, 'hatch'], 'pointPatterns aligned 1:1 with labels';
    is_deeply $g->{referenceLines}, [{value => 1000, label => '1 ms SLA', color => '#f59e0b', axis => 'left'}], 'referenceLines echoed';
    is $g->{series}[0]{chartType}, 'bar', 'primary measure chartType';
    is $g->{series}[1]{chartType}, 'tail', 'tail whisker measure chartType';
    is_deeply $g->{series}[0]{values}, [9.5, 45.2, 120, 250, 500.5], 'float series values aligned with sorted labels';
    like $JSON->encode($g->{referenceLines}), qr/"value":1000/, 'referenceLine value encodes as JSON number';
    like $JSON->encode($g->{series}[0]{values}), qr/\[9\.5,45\.2,120,250,500\.5\]/, 'float values encode as JSON numbers';
};

subtest 'dumbbell chart, xScale log, showValues false, relativeMultiplier max/null' => sub {
    my $res = post(ask('graph', {
        groupBy    => ['source.name'],
        aggregates => [
            {field => 'source.p50_us', function => 'min', alias => 'p50'},
            {field => 'source.p95_us', function => 'max', alias => 'p95'},
        ],
        graph => {
            chartType          => 'dumbbell',
            valueScale         => 'linear',
            xScale             => 'log',
            showValues         => $false,
            relativeMultiplier => undef,
            referenceLines     => [],
        },
    }));
    is $res->{status}, 200, 'dumbbell with null relativeMultiplier and false showValues succeeds' or diag explain $res;
    my $g = $res->{json}{graph};
    is $g->{chartType}, 'dumbbell', 'dumbbell chartType echoed';
    is $g->{xScale}, 'log', 'xScale log echoed';
    ok exists($g->{showValues}) && JSON::PP::is_bool($g->{showValues}) && !$g->{showValues}, 'showValues false preserved';
    ok !exists($g->{relativeMultiplier}), 'null relativeMultiplier omitted from response';
    is_deeply $g->{referenceLines}, [], 'empty referenceLines array preserved';

    my $max_res = post(ask('graph', {
        groupBy    => ['source.name'],
        aggregates => [{field => 'source.p50_us', function => 'min', alias => 'p50'}],
        graph      => {chartType => 'dumbbell', relativeMultiplier => 'max'},
    }));
    is $max_res->{status}, 200, 'relativeMultiplier max succeeds';
    is $max_res->{json}{graph}{relativeMultiplier}, 'max', 'relativeMultiplier max echoed';
};

subtest 'direct #RRGGBB colorBy, sole-group label retention, and patternBy truthy values' => sub {
    my $direct = post(ask('graph', {
        groupBy    => ['source.name', 'source.accent_hex', 'source.pattern_flag'],
        aggregates => [{field => 'source.p50_us', function => 'min', alias => 'p50'}],
        orderBy    => [{field => 'source.p50_us', direction => 'asc'}],
        graph      => {
            colorBy   => 'source.accent_hex',
            patternBy => 'source.pattern_flag',
        },
    }));
    is $direct->{status}, 200, 'direct hex colorBy and string patternBy succeed' or diag explain $direct;
    is_deeply $direct->{json}{graph}{labelFields}, ['source.name'], 'both styling groups excluded when another axis group exists';
    is_deeply $direct->{json}{graph}{pointColors}, ['#3b82f6', '#10b981', undef, '#abcdef', undef],
        'direct #RRGGBB values pass through, non-hex and null become null';
    is_deeply $direct->{json}{graph}{pointPatterns}, [undef, undef, 'hatch', undef, 'hatch'],
        'patternBy maps "true" and "1" to hatch and "false"/"0"/null to null';

    my $sole = post(ask('graph', {
        groupBy    => ['source.group_name'],
        aggregates => [{field => 'source.id', function => 'count', alias => 'n'}],
        graph      => {
            colorBy      => 'source.group_name',
            colorPalette => {compiled => '#3b82f6', managed => '#22c55e'},
        },
    }));
    is $sole->{status}, 200, 'sole styling group succeeds';
    is_deeply $sole->{json}{graph}{labelFields}, ['source.group_name'], 'sole styling group retained in labelFields';
    is_deeply $sole->{json}{graph}{labels}, [qw(compiled managed other scripting)], 'sole styling group retained in labels';
    is_deeply $sole->{json}{graph}{pointColors}, ['#3b82f6', '#22c55e', undef, undef], 'sole styling group still emits pointColors';

    my $bool_palette = post(ask('graph', {
        groupBy    => ['source.name', 'source.is_pure'],
        aggregates => [{field => 'source.p50_us', function => 'min', alias => 'p50'}],
        orderBy    => [{field => 'source.p50_us', direction => 'asc'}],
        graph      => {
            colorBy      => 'source.is_pure',
            colorPalette => {true => '#22c55e', false => '#64748b'},
        },
    }));
    is $bool_palette->{status}, 200, 'boolean colorBy maps via true/false palette keys';
    is_deeply $bool_palette->{json}{graph}{pointColors}, ['#64748b', '#64748b', '#22c55e', '#64748b', '#22c55e'],
        'boolean colorBy resolves true/false keys';
};

subtest 'validation refusals and carried state across views' => sub {
    my %base = (
        selected   => ['source.name'],
        groupBy    => ['source.name', 'source.group_name'],
        aggregates => [{field => 'source.p50_us', function => 'min', alias => 'p50'}],
    );
    my @bad_graphs = (
        [{chartType => 'radar'}, 'unsupported chartType'],
        [{measures => [{chartType => 'whisker'}]}, 'unsupported measure chartType'],
        [{valueScale => 'sqrt'}, 'invalid valueScale'],
        [{valueScale => undef}, 'null valueScale'],
        [{xScale => 'log2'}, 'invalid xScale'],
        [{showValues => 'true'}, 'string showValues'],
        [{showValues => 1}, 'numeric showValues'],
        [{relativeMultiplier => 'avg'}, 'invalid relativeMultiplier'],
        [{colorBy => 'source.is_pure'}, 'colorBy not in groupBy'],
        [{patternBy => 'source.is_pure'}, 'patternBy not in groupBy'],
        [{seriesGroup => 'source.group_name', colorBy => 'source.group_name'}, 'colorBy equal to seriesGroup'],
        [{seriesGroup => 'source.group_name', patternBy => 'source.group_name'}, 'patternBy equal to seriesGroup'],
        [{colorPalette => 'bad'}, 'non-object colorPalette'],
        [{colorPalette => {compiled => 'red'}}, 'non-hex colorPalette value'],
        [{colorPalette => {compiled => '#fff'}}, 'short hex colorPalette value'],
        [{colorPalette => {('a' x 81) => '#112233'}}, 'colorPalette key > 80 chars'],
        [{colorPalette => {map { ("k$_" => '#112233') } 1 .. 65}}, 'colorPalette > 64 entries'],
        [{referenceLines => 'bad'}, 'non-array referenceLines'],
        [{referenceLines => [map { +{value => $_} } 1 .. 9]}, 'referenceLines > 8 entries'],
        [{referenceLines => [{value => '1000'}]}, 'string referenceLine value'],
        [{referenceLines => [{label => 'missing value'}]}, 'missing referenceLine value'],
        [{referenceLines => [{value => 9**9**9}]}, 'infinite referenceLine value'],
        [{referenceLines => [{value => 1000, axis => 'top'}]}, 'invalid referenceLine axis'],
        [{referenceLines => [{value => 1000, extra => 1}]}, 'unknown referenceLine key'],
        [{referenceLines => [{value => 1000, label => ('x' x 129)}]}, 'referenceLine label > 128 chars'],
        [{referenceLines => [{value => 1000, color => ('#' . ('a' x 64))}]}, 'referenceLine color > 64 chars'],
    );
    for my $case (@bad_graphs) {
        my ($graph, $label) = @$case;
        my $res = post(ask('graph', {%base, graph => $graph}));
        is $res->{status}, 422, "graph view refuses $label";
        is $res->{json}{error}{code}, 'invalid_query', "$label returns invalid_query";
    }

    # Hidden field referenced by colorBy or patternBy must be 403 hidden_field.
    for my $key (qw(colorBy patternBy)) {
        my $res = post(ask('graph', {%base, graph => {$key => 'source.internal_note'}}));
        is $res->{status}, 403, "$key naming hidden field returns 403";
        is $res->{json}{error}{code}, 'hidden_field', "$key returns hidden_field";
    }

    # Carried state on detail and aggregate views validates state.graph too.
    my $valid_graph = {
        chartType          => 'dumbbell',
        valueScale         => 'log',
        showValues         => $true,
        relativeMultiplier => 'min',
        colorBy            => 'source.group_name',
        referenceLines     => [{value => 100, label => 'target'}],
    };
    for my $view (qw(detail aggregate)) {
        is post(ask($view, {%base, graph => $valid_graph}))->{status}, 200, "valid carried state.graph accepted on $view";
        is post(ask($view, {%base, graph => {valueScale => 'sqrt'}}))->{status}, 422, "invalid carried state.graph refused on $view";
    }
};

subtest 'configurable max_graph_series limit' => sub {
    # Insert enough distinct series values to test the default 12-series ceiling and overrides.
    my $sdbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    $sdbh->do('CREATE TABLE scaling (id INTEGER PRIMARY KEY, workers INTEGER, runtime TEXT, throughput REAL)');
    my $id = 1;
    for my $r (1 .. 16) {
        for my $w (1, 4) {
            $sdbh->do('INSERT INTO scaling VALUES (?, ?, ?, ?)', undef, $id++, $w, sprintf('rt_%02d', $r), $r * $w * 10.5);
        }
    }
    my $sdomain = Selecto::Domain->parse({
        schema_version => 3,
        domain_version => '1.0.0',
        name => 'Scaling',
        source => {
            source_table => 'scaling',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id workers runtime throughput)],
            columns => {
                id => {
                    type => 'integer',
                },
                workers => {
                    type => 'integer',
                },
                runtime => {
                    type => 'string',
                },
                throughput => {
                    type => 'float',
                },
            },
        },
    });
    my $sengine = Selecto::Engine->new(domain => $sdomain, adapter => Selecto->adapter(sqlite => (dbh => $sdbh)));
    my $sdesc = {
        schema        => 'selecto.spa.domain-descriptor/v1',
        schemaVersion => 1,
        id            => 'scaling',
        name          => 'Scaling',
        source        => 'scaling',
        primaryKey    => 'id',
        capabilities  => [qw(detail aggregate graph)],
        fields        => [
            field('source.id',         'Id',         'integer'),
            field('source.workers',    'Workers',    'integer'),
            field('source.runtime',    'Runtime',    'text'),
            field('source.throughput', 'Throughput', 'float'),
        ],
    };

    my $req = {
        schema   => 'selecto.spa.query-request/v1',
        domainId => 'scaling',
        view     => 'graph',
        state    => {
            groupBy    => ['source.workers', 'source.runtime'],
            aggregates => [{field => 'source.throughput', function => 'max', alias => 'ops'}],
            graph      => {chartType => 'line', seriesGroup => 'source.runtime', xScale => 'log'},
        },
        filters => {conjunction => 'and', items => []},
        page    => {number => 1, size => 100},
    };

    my $default_spa = Selecto::API::Spa->new(domains => [{descriptor => $sdesc, engine => $sengine}]);
    is $default_spa->limits->{max_graph_series}, 12, 'default max_graph_series is 12';
    is post($req, $default_spa)->{status}, 422, '16 series refused under default 12-series limit';

    my $wide_spa = Selecto::API::Spa->new(
        domains => [{descriptor => $sdesc, engine => $sengine}],
        limits  => {max_graph_series => 20},
    );
    my $ok = post($req, $wide_spa);
    is $ok->{status}, 200, '16 series accepted when max_graph_series is 20' or diag explain $ok;
    is scalar(@{$ok->{json}{graph}{series}}), 16, 'all 16 series emitted';
    is $ok->{json}{graph}{xScale}, 'log', 'xScale log echoed on scaling curve';

    my $narrow_spa = Selecto::API::Spa->new(
        domains => [{descriptor => $sdesc, engine => $sengine}],
        limits  => {max_graph_series => 15},
    );
    is post($req, $narrow_spa)->{status}, 422, '16 series refused when max_graph_series is 15';

    eval { Selecto::API::Spa->new(domains => [{descriptor => $sdesc, engine => $sengine}], limits => {max_graph_series => 0}) };
    is $@->code, 'invalid_spa_host', 'zero max_graph_series rejected at construction';
};

subtest 'grouped/graph orderBy resolves underlying sortable measure fields' => sub {
    my $agg_desc = post(ask('aggregate', {
        groupBy    => ['source.name'],
        rollup     => $false,
        aggregates => [{field => 'source.p50_us', function => 'min', alias => 'p50 (µs)'}],
        orderBy    => [{field => 'source.p50_us', direction => 'desc'}, {field => 'source.id', direction => 'asc'}],
    }));
    is $agg_desc->{status}, 200, 'aggregate view resolves underlying measure field orderBy';
    is_deeply [map { $_->{'source.name'} } @{$agg_desc->{json}{rows}}], [qw(Perl Mystery Go Zig Rust)],
        'aggregate rows sorted descending numerically by resolved measure column, ignoring unrelated detail sort';

    # Group column takes precedence when field appears in both groupBy and aggregates.
    my $group_first = post(ask('aggregate', {
        groupBy    => ['source.group_name'],
        rollup     => $false,
        aggregates => [{field => 'source.group_name', function => 'count', alias => 'n'}],
        orderBy    => [{field => 'source.group_name', direction => 'desc'}],
    }));
    is $group_first->{status}, 200, 'group column orderBy succeeds when also aggregated';
    is_deeply [map { $_->{'source.group_name'} } @{$group_first->{json}{rows}}], [qw(scripting other managed compiled)],
        'group column takes precedence over aggregate on same field';

    # Non-sortable underlying measure field is refused.
    my $unsortable = post(ask('graph', {
        groupBy    => ['source.name'],
        aggregates => [{field => 'source.unsortable_score', function => 'max', alias => 'best_score'}],
        orderBy    => [{field => 'source.unsortable_score', direction => 'desc'}],
    }));
    is $unsortable->{status}, 422, 'unsortable underlying measure field refused in orderBy';
};

done_testing;
