use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use Scalar::Util qw(blessed);
use Selecto;

my $domain = Selecto::Domain->parse({
    schema_version => 3,
    name => 'Work_Items',
    label => 'Work Items',
    source => {
        source_table => 'work_items',
        rows => 'shared',
        primary_key => 'id',
        field_order => [qw(id state)],
        columns => {
            id => {
                type => 'integer',
            },
            state => {
                type => 'string',
                write => ['update'],
            },
        },
    },
    writes => {
        update => {
            bulk => JSON::PP::true,
        },
    },
    actions => {
        archive => {
            capability => 'work_items.archive',
            targets => { min => 1, max => 1 },
            update => { state => 'archived' },
            if => [ ['eq', 'state', 'done'] ],
        },
        bulk_archive => {
            capability => 'work_items.bulk_archive',
            targets => { min => 1, max => 1000 },
            update => { state => 'archived' },
        },
    },
    capabilities => {
        'work_items.archive' => { operations => ['action', 'update'], action => 'archive' },
        'work_items.bulk_archive' => { operations => ['action', 'update'], action => 'bulk_archive' },
    },
}, strict => 1);

my $plan = Selecto::Action->plan($domain, { action => 'archive', target => 7 });
isa_ok($plan, 'Selecto::Action::Plan');
is($plan->operation, 'update', 'action is confined to its declared operation');
is_deeply($plan->changes, { state => 'archived' }, 'action changes remain declared');
is_deeply($plan->filters, [['id', 7], ['state', 'done']], 'row target and transition precondition are explicit');
is_deeply($plan->expected_cardinality, ['exactly', 1], 'row action has exact cardinality');

subtest 'action and transition guards share only identical constraints' => sub {
    my $doc = $domain->as_document;
    $doc->{source}{columns}{state}{transitions} = { done => ['archived'], archived => [] };
    my $parsed = Selecto::Domain->parse($doc, strict => 1);
    my $row = Selecto::Action->plan($parsed, {action => 'archive', target => 7});
    my $filters = [['id', 7], ['state', 'done']];
    is_deeply($row->filters, $filters, 'the same guard appears once');
    is_deeply($row->preconditions, [{field => 'state', comparator => 'eq', value => 'done'}],
        'one precondition explains the guard');
    is_deeply($row->transition, {field => 'state', from => ['done'], to => 'archived'},
        'the transition retains its provenance');
    for my $phase (qw(preview execute)) {
        is_deeply(Selecto::Action->capability_request($row, $phase)->{filters}, $filters,
            "$phase observes the same guard once");
    }

    my $bulk = Selecto::Action->plan($parsed, {action => 'bulk_archive', target => {ids => [2, 3]}});
    is_deeply($bulk->filters, [['id', 'in', [2, 3]], ['state', 'done']],
        'a transition without an explicit condition still restricts bulk writes');

    $doc->{actions}{archive}{if} = [['ne', 'state', 'archived']];
    my $distinct = Selecto::Action->plan(Selecto::Domain->parse($doc), {action => 'archive', target => 7});
    is_deeply($distinct->filters, $filters, 'the transition still restricts the source state');
    is_deeply($distinct->v3_if_filters, [['ne', 'state', 'archived']],
        'a different comparison on the same column remains conjunctive');
    is(scalar @{$distinct->preconditions}, 2, 'both distinct preconditions survive');

    $doc->{source}{columns}{state}{transitions}{pending} = ['archived'];
    $doc->{actions}{archive}{if} = [['eq', 'state', 'pending']];
    my $multiple = Selecto::Action->plan(Selecto::Domain->parse($doc), {action => 'archive', target => 7});
    is_deeply($multiple->filters, [['id', 7], ['state', 'pending'], ['state', 'in', ['done', 'pending']]],
        'a multi-origin transition remains distinct from an equality');

    $doc->{actions}{archive}{if} = [['in', 'state', ['done', 'pending']]];
    my $same_set = Selecto::Action->plan(Selecto::Domain->parse($doc), {action => 'archive', target => 7});
    is_deeply($same_set->filters, [['id', 7], ['state', 'in', ['done', 'pending']]],
        'the transition filter remains visible to capability checks');
    is_deeply($same_set->v3_if_filters, [], 'the same IN predicate is not executed twice');
    is(scalar @{$same_set->preconditions}, 1, 'one IN precondition');
};

my $request = Selecto::Action->capability_request($plan, 'preview');
is($request->{phase}, 'preview', 'capability request is phase-bound');
is($request->{capability}, 'work_items.archive', 'declared capability reaches policy request');

my $decision = Selecto::Action->authorize($plan, 'execute', resolver => sub { return 'enabled' });
is_deeply($decision, { status => 'enabled', capability => 'work_items.archive' }, 'enabled policy permits the phase');

my $error;
eval { Selecto::Action->authorize($plan, 'execute') };
$error = $@;
ok(blessed($error) && $error->isa('Selecto::Error'), 'missing resolver fails with a stable error');
is($error->code, 'missing_capability_resolver', 'missing resolver fails closed');
is($error->details->{status}, 'hidden', 'missing policy hides the action');

eval { Selecto::Action->authorize($plan, 'preview', resolver => sub { return 'disabled' }) };
$error = $@;
is($error->code, 'action_capability_denied', 'disabled policy fails closed');

eval { Selecto::Action->plan($domain, { action => 'archive' }) };
$error = $@;
is($error->code, 'action_scope_mismatch', 'row action requires a concrete target');

eval { Selecto::Action->plan($domain, { action => 'archive', target => 7, inputs => { state => 'open' } }) };
$error = $@;
is($error->code, 'unknown_action_input', 'undeclared action inputs fail closed');

my $bulk = Selecto::Action->plan(
    $domain,
    { action => 'bulk_archive', target => { ids => ['2', '3'] } },
);
is_deeply($bulk->target, { ids => [2, 3] }, 'bulk target ids normalize at the public plan boundary');
is_deeply($bulk->filters, [['id', 'in', [2, 3]]], 'bulk filter uses the same normalized ids');
is_deeply($bulk->expected_cardinality, ['exactly', 2], 'bulk plan preserves exact selection cardinality');

eval {
    Selecto::Action->plan(
        $domain,
        { action => 'bulk_archive', target => { ids => [2, 2] } },
    );
};
$error = $@;
is($error->code, 'invalid_action_target', 'duplicate bulk targets fail closed');

my $bounded_target_doc = $domain->as_document;
$bounded_target_doc->{actions}{bulk_archive}{targets} = {
    min => 1, max => 2,
};
my $bounded_target_domain = Selecto::Domain->parse($bounded_target_doc, strict => 1);
eval {
    Selecto::Action->plan(
        $bounded_target_domain,
        { action => 'bulk_archive', target => { ids => [2, 3, 4] } },
    );
};
$error = $@;
is($error->code, 'action_cardinality_mismatch',
    'action planning enforces the domain maximum target cardinality');
is_deeply($error->details, {maximum => 2, actual => 3},
    'cardinality errors report the configured maximum and actual rows');

my $variant_doc = $domain->as_document;
$variant_doc->{source}{field_order} = [qw(
    id state documents_complete checked_in_at medical_form_received follow_up_note priority
)];
$variant_doc->{source}{columns} = {
    id => { type => 'integer' },
    state => { type => 'string', write => ['update'] },
    documents_complete => { type => 'boolean', write => ['update'] },
    checked_in_at => { type => 'utc_datetime', write => ['update'] },
    medical_form_received => { type => 'boolean', write => ['update'] },
    follow_up_note => { type => 'string', write => ['update'] },
    priority => { type => 'integer', write => ['update'] },
};
$variant_doc->{actions}{check_in_camper} = {
    targets => { min => 1, max => 1 },
    if => [ ['eq', 'state', 'done'] ],
    inputs => {
        checked_in_at => { type => 'utc_datetime', default => '2026-01-01T00:00:00Z' },
        documents_complete => { type => 'boolean', required => JSON::PP::true },
        follow_up_note => { type => 'string' },
    },
    cases => [
        {
            when => { documents_complete => JSON::PP::true },
            update => { state => 'archived', checked_in_at => ['input', 'checked_in_at'] },
        },
        {
            when => { documents_complete => JSON::PP::false },
            update => {
                state => 'archived',
                medical_form_received => JSON::PP::false,
                follow_up_note => ['input', 'follow_up_note'],
            },
        },
    ],
};
$variant_doc->{actions}{archive_by_case} = {
    targets => { min => 1, max => 1 },
    if => [ ['eq', 'state', 'done'] ],
    inputs => {
        reason => { type => 'string', required => JSON::PP::true },
        urgent => { type => 'boolean', required => JSON::PP::true },
    },
    cases => [
        { when => { urgent => JSON::PP::true },  update => { state => 'archived', priority => 99 } },
        { when => { urgent => JSON::PP::false }, update => { state => 'archived' } },
    ],
};
my $variant_domain = Selecto::Domain->parse($variant_doc, strict => 1);

my $standard = Selecto::Action->plan($variant_domain, {
    action => 'check_in_camper', target => 42, inputs => { documents_complete => 'true' },
});
is($standard->execution_case, 'case_0', 'normalized boolean selects the first case');
is_deeply(
    $standard->inputs,
    { checked_in_at => '2026-01-01T00:00:00Z', documents_complete => JSON::PP::true },
    'planner materializes defaults and normalized inputs',
);
is_deeply(
    $standard->changes,
    { checked_in_at => '2026-01-01T00:00:00Z', state => 'archived' },
    'input references resolve inside case changes',
);

my $missing = Selecto::Action->plan($variant_domain, {
    action => 'check_in_camper', target => 42,
    inputs => {
        documents_complete => JSON::PP::false,
        follow_up_note => 'Guardian will bring the waiver.',
    },
});
is($missing->execution_case, 'case_1', 'false discriminator selects the second case');
is_deeply(
    $missing->changes,
    { state => 'archived', medical_form_received => JSON::PP::false, follow_up_note => 'Guardian will bring the waiver.' },
    'selected case resolves its governed assignments',
);

my $urgent = Selecto::Action->plan($variant_domain, {
    action => 'archive_by_case', target => 7, inputs => { reason => 'certification', urgent => 'true' },
});
my $ordinary = Selecto::Action->plan($variant_domain, {
    action => 'archive_by_case', target => 7, inputs => { reason => 'certification', urgent => 'false' },
});
is($urgent->execution_case, 'case_0', 'urgent execution case is explicit in the public plan');
is_deeply($urgent->changes, { state => 'archived', priority => 99 }, 'urgent case adds governed priority');
is_deeply($ordinary->changes, { state => 'archived' }, 'ordinary case keeps its narrower governed assignment');

eval {
    Selecto::Action->plan($variant_domain, {
        action => 'check_in_camper', target => 42, inputs => { documents_complete => 'not-a-boolean' },
    });
};
$error = $@;
is(blessed($error) && $error->can('code') ? $error->code : 'none', 'invalid_action_input', 'invalid discriminators fail closed before case selection');

my $guarded_doc = $domain->as_document;
$guarded_doc->{actions}{archive}{if} = [
    ['eq', 'state', 'done'], ['lte', 'id', 9], ['in', 'id', [7, 8]],
];
my $guarded_domain = Selecto::Domain->parse($guarded_doc, strict => 1);
my $guarded = Selecto::Action->plan($guarded_domain, {action => 'archive', target => 7});
is_deeply($guarded->filters, [['id', 7], ['state', 'done']], 'simple equality if-guards fold into filters');
is_deeply(
    $guarded->v3_if_filters,
    [['lte', 'id', 9], ['in', 'id', [7, 8]]],
    'non-equality if-guards are preserved in v3_if_filters',
);
$guarded_doc->{actions}{archive}{if} = [];
is(scalar @{$guarded_domain->as_document->{actions}{archive}{if}}, 3, 'domain retains an independent copy of if-guards');

for my $comparator (qw(eq ne gt gte lt lte in)) {
    my $doc = $domain->as_document;
    $doc->{actions}{bulk_archive}{if} = [[$comparator, 'id', $comparator eq 'in' ? [2, 3] : 2]];
    my $plan = Selecto::Action->plan(Selecto::Domain->parse($doc), {action => 'bulk_archive', target => {ids => [2, 3]}});
    is_deeply($plan->expected_cardinality, ['exactly', 2], "$comparator keeps exact bulk cardinality");
    ok(
        ($comparator eq 'eq' && scalar(@{$plan->filters}) == 2)
        || ($comparator ne 'eq' && scalar(@{$plan->v3_if_filters // []}) == 1),
        "$comparator guard is retained on the plan",
    );
}

for my $attempt (
    [{}, 'invalid_domain'],
    [[42], 'invalid_domain'],
    [[['eq', '', 1]], 'invalid_domain'],
    [[['eq', 'missing', 1]], 'invalid_domain'],
    [[['like', 'state', '%']], 'invalid_domain'],
    [[['in', 'id', []]], 'invalid_domain'],
    [[['in', 'id', 7]], 'invalid_domain'],
) {
    my $doc = $domain->as_document;
    $doc->{actions}{archive}{if} = $attempt->[0];
    eval { Selecto::Domain->parse($doc, strict => 1) };
    my $error = $@;
    ok(blessed($error) && $error->isa('Selecto::Error'), 'malformed v3 if-guard is rejected at load time');
    is($error->code, $attempt->[1], 'rejection is explicit');
}

for my $operation (qw(insert upsert delete)) {
    my $doc = $domain->as_document;
    $doc->{source}{columns}{id}{write} = ['insert'];
    $doc->{source}{columns}{state}{write} = ['insert', 'update'];
    $doc->{writes}{$operation} = $operation eq 'upsert' ? { conflict_targets => [['id']] } : {};
    delete $doc->{actions}{archive};
    delete $doc->{capabilities}{'work_items.archive'};
    $doc->{actions}{archive} = {
        ($operation eq 'delete'
            ? (targets => { min => 1, max => 1 }, delete => JSON::PP::true)
            : $operation eq 'upsert'
              ? (conflict_target => ['id'], upsert => { id => 7, state => 'archived' })
              : (insert => { id => 7, state => 'archived' })),
        if => [['eq', 'state', 'done']],
    };
    my $plan;
    eval {
        my $d = Selecto::Domain->parse($doc, strict => 1);
        $plan = Selecto::Action->plan($d, {action => 'archive', ($operation eq 'delete' ? (target => 7) : ())});
    };
    my $error = $@;
    if ($operation eq 'delete') {
        is_deeply($plan->filters, [['id', 7], ['state', 'done']], 'delete keeps v3 if-guard');
    }
    else {
        ok(blessed($error) && $error->isa('Selecto::Error') && $error->code eq 'invalid_domain',
            "$operation rejects if-guard at load time in Domain v3");
    }
}

done_testing;
