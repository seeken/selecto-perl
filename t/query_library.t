use lib 't/lib';
use TestSelecto;
use 5.034;
use strict;
use warnings;
use JSON::PP ();
use Test::More;
use Selecto;
use Selecto::PostgreSQL ();

my $domain = Selecto::Domain->parse({
    schema_version => 3,
    domain_version => '1.0.0',
    name => 'Projects',
    source => {
        source_table => 'projects',
        rows => 'shared',
        primary_key => 'id',
        field_order => [qw(id name status priority enabled)],
        columns => {
            id => {
                type => 'integer',
            },
            name => {
                type => 'string',
            },
            status => {
                type => 'string',
            },
            priority => {
                type => 'integer',
            },
            enabled => {
                type => 'boolean',
            },
        },
    },
    query_library => {
        segment_picker_groups => {
            activity => {
                label => 'Active project',
                choices => [
                    {segment => 'active', label => 'Yes'},
                    {segment => 'inactive', label => 'No'},
                ],
            },
        },
        segments => {
            active => {filters => [['eq', 'status', 'active']]},
            inactive => {filters => [['eq', 'status', 'inactive']]},
            matching_fields => {filters => [['eq', 'id', ['field', 'priority']]]},
            priority_at_least => {
                filters => [['gte', 'priority', ['param', 'minimum']]],
                parameters => {minimum => {type => 'integer'}},
            },
            active_priority => {
                segment_groups => [{operator => 'and', segments => [qw(active priority_at_least)]}],
            },
            unconstrained => {},
            active_or_all => {
                segment_groups => [{operator => 'or', segments => [qw(active unconstrained)]}],
            },
            status_code => {
                filters => [['eq', 'status', ['param', 'code']]],
                parameters => {code => {type => 'string'}},
            },
            status_list => {
                filters => [['in', 'status', ['param', 'codes']]],
                parameters => {codes => {type => 'array'}},
            },
            name_prefix => {
                filters => [['starts_with', 'name', ['param', 'value']]],
                parameters => {value => {type => 'string'}},
            },
            enabled_exact => {
                filters => [['eq', 'enabled', ['param', 'value']]],
                parameters => {value => {type => 'boolean'}},
            },
            conflicting_minimum => {
                filters => [['gte', 'priority', ['param', 'minimum']]],
                parameters => {minimum => {type => 'float'}},
            },
        },
        projections => {
            identity => {fields => [qw(id name)]},
            summary => {projections => ['identity'], fields => [qw(status priority)]},
        },
        orderings => {
            priority => {order_by => [['priority', 'desc'], ['id', 'asc']]},
        },
        views => {
            active_projects => {
                segments => ['active_priority'], projection => 'summary', ordering => 'priority',
                label => 'Active projects',
            },
            direct_active_projects => {
                segments => [qw(active priority_at_least)],
                projection => 'summary',
            },
        },
    },
}, strict => 1);

is_deeply [sort keys %{$domain->query_library->{views}}],
    [qw(active_projects direct_active_projects)],
    'strict domains retain the portable query library';
my $with_default = $domain->as_document;
my $minimum = $with_default->{query_library}{segments}{priority_at_least}{parameters}{minimum};
ok !exists $minimum->{required}, 'the authored parameter omits the derived flag';
ok $domain->query_library->{segments}{priority_at_least}{parameters}{minimum}{required},
    'a parameter without a default is required';
$minimum->{default} = 0;
is_deeply(Selecto::Domain->parse($with_default)->query_library->{segments}{priority_at_least}{parameters}{minimum},
    {type => 'integer', default => 0, required => JSON::PP::false},
    'a zero default makes the parameter optional');

is_deeply(Selecto::QueryLibrary->segment_picker_groups($domain), [{
    id => 'activity', label => 'Active project', description => '', off_label => 'Off',
    choices => [
        {segment => 'active', label => 'Yes'},
        {segment => 'inactive', label => 'No'},
    ],
}], 'domain picker groups describe mutually exclusive choices with an implicit Off');
my $invalid_group_contract = $domain->as_document;
$invalid_group_contract->{query_library}{segment_picker_groups}{activity}{choices}[1]{segment} = 'missing';
ok !eval { Selecto::Domain->parse($invalid_group_contract, strict => 1); 1 },
    'strict domain validation rejects picker groups with missing segment IDs';
is $@->details->{reason}, 'query_library_not_found',
    'picker group missing segment reports query_library_not_found';

my $adapter = Selecto::PostgreSQL->new(dbh => TestSelecto::DBH->new);
my $engine = Selecto::Engine->new(domain => $domain, adapter => $adapter);
eval { $engine->apply_segments($engine->query, [qw(active inactive)]) };
like "$@", qr/Active project allows only one choice/,
    'the core query contract rejects conflicting segment-group choices';
my $active_query = $engine->apply_segment($engine->query, 'active');
eval { $engine->apply_segment($active_query, 'inactive') };
like "$@", qr/Active project allows only one choice/,
    'a later API segment cannot contradict an already applied group choice';
my $query = $engine->apply_view($engine->query, 'active_projects', {minimum => '3'});
my $statement = $engine->compile($query);

like $statement->sql, qr/SELECT s0\.id, s0\."name", s0\.status, s0\.priority(?![\w"\$])/,
    'named projections compose into governed selections';
like $statement->sql, qr/\(s0\.status = \$1\) AND \(s0\.priority >= \$2\)/,
    'named segments compose into a bound predicate';
like $statement->sql, qr/ORDER BY s0\.priority DESC, s0\.id ASC/,
    'view applies its named ordering';
my $prior = $engine->query->select('id')->order_by('status')->order_by('priority', 'asc');
my $layered = $engine->apply_ordering($prior, 'priority');
like $engine->compile($layered)->sql, qr/ORDER BY s0\.status ASC, s0\.priority ASC, s0\.id ASC/,
    'prior order wins a duplicate field and the named order breaks remaining ties';
is scalar @{$prior->orders}, 2, 'applying an ordering leaves the original query unchanged';
is_deeply $statement->params, ['active', 3], 'segment values remain bound parameters';
is_deeply $query->applied_query_library, {
    segments => [qw(active priority_at_least active_priority)],
    projections => [qw(identity summary)], projection => 'summary',
    ordering => 'priority', views => ['active_projects'],
}, 'query-library provenance records composed definitions';

eval { $engine->apply_view($engine->query, 'active_projects', {minimum => 'nope'}) };
like "$@", qr/must be integer/, 'typed segment parameters fail before SQL compilation';

my $direct = $engine->apply_view(
    $engine->query, 'direct_active_projects', {minimum => '4'},
);
is_deeply $engine->compile($direct)->params, ['active', 4],
    'view parameters are partitioned across multiple direct segments';

my $combined = $engine->apply_segments(
    $engine->query->select('id'), [qw(active priority_at_least)], {minimum => '5'},
);
is_deeply $engine->compile($combined)->params, ['active', 5],
    'multiple segments share one validated parameter set';
is_deeply $combined->applied_query_library->{segments}, [qw(active priority_at_least)],
    'combined segment application records stable provenance';

eval {
    $engine->apply_segments(
        $engine->query,
        [qw(priority_at_least conflicting_minimum)],
        {minimum => '5'},
    );
};
like "$@", qr/conflicting segment parameter minimum/,
    'combined segments reject conflicting shared parameter definitions';

my $unconstrained_or = $engine->apply_segment(
    $engine->query->select('id'), 'active_or_all',
);
unlike $engine->compile($unconstrained_or)->sql, qr/\bWHERE\b/,
    'OR with an unconstrained segment correctly leaves the query unconstrained';
is_deeply $unconstrained_or->applied_query_library->{segments},
    [qw(active unconstrained active_or_all)],
    'an unconstrained OR still records every applied definition';

my $custom_typed = $engine->apply_segment(
    $engine->query->select('id'), 'status_code', {code => 'review'},
);
is_deeply $engine->compile($custom_typed)->params, ['review'],
    'application-specific parameter types pass through as portable bound values';

my $matching_fields = $engine->apply_segment(
    $engine->query->select('id'), 'matching_fields',
);
my $matching_fields_statement = $engine->compile($matching_fields);
like $matching_fields_statement->sql, qr/(?<![\w"\$.])s0\.id = s0\.priority(?![\w"\$])/,
    'segment filters may compare two declared fields without treating the right side as a literal';
is_deeply $matching_fields_statement->params, [],
    'field-to-field segment comparisons do not create bound values';

my $status_list = $engine->apply_segment(
    $engine->query->select('id'), 'status_list', {codes => [qw(active review)]},
);
my $status_list_statement = $engine->compile($status_list);
like $status_list_statement->sql, qr/(?<![\w"\$.])s0\.status IN \(\$1, \$2\)/,
    'in expands a list query-library parameter into a governed membership filter';
is_deeply $status_list_statement->params, [qw(active review)],
    'in binds each member independently';

my $empty_prefix = $engine->apply_segment(
    $engine->query->select('id'), 'name_prefix', {value => ''},
);
like $engine->compile($empty_prefix)->sql, qr/(?<![\w"\$.])s0\."name" LIKE \$1 ESCAPE '!'/,
    'empty prefix keeps the governed string predicate';
is_deeply $engine->compile($empty_prefix)->params, ['%'],
    'empty prefix matches all non-null names';
my $literal_prefix = $engine->apply_segment(
    $engine->query->select('id'), 'name_prefix', {value => 'A%_!\\'},
);
is_deeply $engine->compile($literal_prefix)->params, ['A!%!_!!\\%'],
    'prefix wildcard characters are escaped before binding';

for my $case ([JSON::PP::true(), 1], [JSON::PP::false(), 0]) {
    my $filtered = $engine->apply_segment(
        $engine->query->select('id'), 'enabled_exact', {value => $case->[0]},
    );
    is_deeply $engine->compile($filtered)->params, [$case->[1]],
        'a template JSON boolean becomes one bound native boolean parameter';
}

eval {
    $engine->apply_segment(
        $engine->query->select('id'), 'enabled_exact', {value => {}},
    );
};
like "$@", qr/must be boolean/, 'arbitrary references remain invalid boolean parameters';

done_testing;
