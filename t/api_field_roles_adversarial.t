use lib 't/lib';
use TestSelecto;
use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use Storable qw(dclone);
use Selecto;
use Selecto::API::EngineHandler;

{
    package AdversarialFieldRoles::Adapter;
    use Mojo::Base 'Selecto::PostgreSQL', -signatures;
    sub execute_query ($self, $statement) {
        $self->{executions}++;
        $self->{last_sql} = $statement->sql;
        return {columns => $statement->columns,
            rows => $self->{rows} // [[map {$_ eq 'id' ? 1 : 'public'} @{$statement->columns}]]};
    }
}

my $domain = Selecto::Domain->parse({
    schema_version => 3,
    domain_version => '1.0.0',
    name => 'Adversarial_field_roles',
    label => 'Adversarial field roles',
    source => {
        source_table => 'records',
        rows => 'shared',
        primary_key => 'id',
        field_order => [qw(id name)],
        columns => {
            id => {
                type => 'integer',
            },
            name => {
                type => 'string',
                filterable => JSON::PP::false,
                sortable => JSON::PP::false,
                groupable => JSON::PP::false,
            },
        },
    },
    query_library => {
        projections => {public => {fields => [qw(id name)]}},
        segments => {name_probe => {filters => [['eq', 'name', 'private']]},
            name_guess => {parameters => {guess => {type => 'string'}}, filters => [['eq', 'name', ['param', 'guess']]]}},
        orderings => {name_probe => {order_by => [['name', 'asc']]}},
        views => {name_probe => {projection => 'public', ordering => 'name_probe'}},
    },
}, strict => 1);
my $adapter = AdversarialFieldRoles::Adapter->new(dbh => TestSelecto::DBH->new);
my $engine = Selecto::Engine->new(domain => $domain, adapter => $adapter);
my $handler = Selecto::API::EngineHandler->new;
for my $probe (
    ['filter', {select => ['id'], filters => [{field => 'name', op => 'eq', value => 'private'}]}],
    ['sort', {select => ['id'], order_by => [{field => 'name'}]}],
    ['group', {select => ['name'], group_by => ['name']}],
    ['named ordering', {select => ['id'], ordering => 'name_probe'}],
    ['named view', {view => 'name_probe'}],
) {
    my ($label, $intent) = @$probe;
    my $ok = eval {$handler->query($engine, $intent); 1};
    my $error = $@;
    ok !$ok, "$label cannot bypass disabled field role";
    is ref($error) && $error->can('code') ? $error->code : undef, 'invalid_field',
        "$label fails with the stable public field refusal";
}
is $adapter->{executions} // 0, 0, 'disabled-role refusals happen before database execution';
# A segment's fixed filters are the domain's own, so they may use a field the
# caller cannot filter on; a caller parameter compared with it may not.
ok eval {$handler->query($engine, {select => ['id'], segments => ['name_probe']}); 1},
    'a fixed named segment filters on a field the caller cannot filter on';
my $guess = eval {$handler->query($engine, {select => ['id'], segments => ['name_guess'],
    parameters => {guess => 'private'}}); 1};
my $guess_error = $@;
ok !$guess, 'a segment parameter cannot bypass the disabled field role';
is ref($guess_error) && $guess_error->can('code') ? $guess_error->code : undef, 'invalid_field',
    'and fails with the stable public field refusal';
my $result = $handler->query($engine, {select => [qw(id name)]});
is_deeply $result->{rows}, [[1, 'public']], 'disabled filtering and sorting still allow public selection';
$result = $handler->query($engine, {select => ['id'], group_by => ['id'], order_by => [{field => 'id'}]});
is_deeply $result->{rows}, [[1]], 'public groupable field remains available';
like $adapter->{last_sql}, qr/GROUP BY .*(?<![\w"\$])id(?![\w"\$])/, 'public grouping compiles a real group operation';
my $ok = eval {$handler->query($engine, {select => [qw(id name)], group_by => ['id']}); 1};
ok !$ok, 'a nongrouped selection is rejected before a database error';
is ref($@) ? $@->code : undef, 'invalid_api_query', 'invalid grouped projection has a stable refusal';
my $api = Selecto::API->new(domain => $domain);
$handler->describe_openapi($api);
is $api->openapi_document->{components}{schemas}{SelectoQuery}{properties}{group_by}{minItems}, 1,
    'OpenAPI publishes bounded grouping';
$adapter->{rows} = [[1], [2], [3]];
$result = $handler->query($engine, {select => ['id'], order_by => [{field => 'id'}], limit => 2});
is_deeply $result->{rows}, [[1], [2]], 'the extra pagination row is withheld';
is $result->{returned}, 2, 'returned count excludes the extra row';
ok $result->{has_more}, 'has_more is based on an observed additional row';
like $adapter->{last_sql}, qr/LIMIT 3\b/, 'the native query fetches one bounded extra row';
$adapter->{rows} = [[4]];
$result = $handler->query($engine, {select => ['id'], order_by => [{field => 'id'}], limit => 2, offset => 3});
ok !$result->{has_more}, 'a final partial page has no further matching row';
my $executions = $adapter->{executions};
$result = $handler->query($engine, {select => ['id'], limit => 0});
is_deeply $result->{rows}, [], 'zero-sized page returns no rows';
ok !$result->{has_more}, 'zero-sized page reports no observed continuation';
is $adapter->{executions}, $executions, 'zero-sized page avoids database execution';
my $hidden_doc = Selecto::Domain::V3::Decode->copy($domain->{v3_document});
$hidden_doc->{source}{columns}{name}{hidden} = JSON::PP::true;
my $load_err = eval { Selecto::Domain->parse($hidden_doc, strict => 1); undef } // $@;
is ref($load_err) && $load_err->can('code') ? $load_err->code : undef, 'invalid_domain',
    'v3 refuses query_library projections/orderings/parameterized segments referencing a hidden field at load time';
is $load_err->details->{reason}, 'hidden_field_used', 'load-time refusal reports hidden_field_used';

$hidden_doc->{query_library} = {
    segments => {name_probe => {filters => [['eq', 'name', 'private']]}},
};
my $hidden_domain = Selecto::Domain->parse($hidden_doc, strict => 1);
ok !$hidden_domain->field_is_public('name'), 'an explicit hidden marker withholds a field';
my $hidden_engine = Selecto::Engine->new(domain => $hidden_domain, adapter => $adapter);
for my $intent (
    {select => ['name']},
    {select => ['id'], filters => [{field => 'name', op => 'eq', value => 'private'}]},
    {select => ['id'], order_by => [{field => 'name'}]},
    {select => ['name'], group_by => ['name']},
) {
    my $accepted = eval {$handler->query($hidden_engine, $intent); 1};
    my $error = $@;
    ok !$accepted, 'hidden marker refuses public query role';
    is ref($error) ? $error->code : undef, 'hidden_field', 'hidden marker uses the public secrecy code';
}
ok eval {$handler->query($hidden_engine, {select => ['id'], segments => ['name_probe']}); 1},
    'a fixed named segment filters on a hidden field';
done_testing;
