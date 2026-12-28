use 5.034;
use strict;
use warnings;
use Test::More;
use DBI;
use JSON::PP;
use Selecto;
use Selecto::API::Explorer;
my $dbh=DBI->connect('dbi:SQLite:dbname=:memory:',undef,undef,{RaiseError=>1,PrintError=>0});
$dbh->do('CREATE TABLE plan_items (id INTEGER, label TEXT, secret TEXT)');
$dbh->do("INSERT INTO plan_items VALUES (1,'one','private')");
my $domain=Selecto::Domain->parse({
    schema_version => 3,
    name => 'Synthetic_planning',
    label => 'Synthetic planning',
    source => {
        source_table => 'plan_items',
        rows => 'shared',
        primary_key => 'id',
        field_order => [qw(id label secret)],
        columns => {
            id => {
                type => 'integer',
            },
            label => {
                type => 'string',
            },
            secret => {
                type => 'string',
                hidden => JSON::PP::true,
            },
        },
    },
    query_library => {segments=>{private_leaf=>{filters=>[['eq','secret','private']]},indirect=>{segment_groups=>[{operator=>'or',segments=>['private_leaf']}]}}},
});
my $engine=Selecto::Engine->new(domain=>$domain,adapter=>Selecto->adapter(sqlite=>dbh=>$dbh));
my $x=Selecto::API::Explorer->new(id=>'items',publication=>'synthetic',clock=>'2026-12-01T00:00:00Z',
    field_policy=>{id=>{selectable=>1,filterable=>1,sortable=>1,groupable=>1}});
is_deeply $x->features($engine)->{query_library}{segments},[],'indirect private segment groups are withheld';
my $request={format=>'selecto.explorer-query',format_version=>1,query=>{select=>['id']}};
my $prepared;
{
    no warnings qw(redefine once);
    local *Selecto::SQLite::execute_query=sub {die 'prepare must not execute'};
    local *Selecto::SQLite::stream_query=sub {die 'prepare must not stream'};
    $prepared=$x->prepare($engine,$request);
}
is $prepared->{normalized_request}{query}{offset},0,'materialized default';
is $prepared->{normalized_request}{features}{revision},$x->features($engine)->{revision},'current authorized binding';
is_deeply [map {$_->{id}} @{$x->features($engine)->{fields}}],['id'],'features narrow grants';
is_deeply $x->features($engine)->{default}{select},['id'],'defaults contain only allowed fields';
my $direct=$x->execute_prepared($prepared);
my $http=$x->request($engine,{method=>'POST',path=>'/api/v1/selecto/explorer-query',content_type=>'application/json',body=>$request});
is $direct->{body},$http->{body},'transport-neutral execution preserves exact HTTP response bytes';
my $error=eval {$x->prepare($engine,{%$request,query=>{select=>['label']}});1} ? undef : $@;
my $mapped=JSON::PP->new->decode($x->error_response($error)->{body});
is $mapped->{error}{code},'hidden_field','planner enforces same grants as discovery';
my $native=Selecto::Error->new(code=>'invalid_api_query',message=>'private',details=>{path=>'query.filters[0].value',sql=>'private'});
$mapped=JSON::PP->new->decode($x->error_response($native)->{body});
is_deeply $mapped->{error}{details},{path=>'query.filters[0].value'},'only safe diagnostic path is preserved';
done_testing;
