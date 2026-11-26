use 5.034;
use strict;
use warnings;
use Test::More;
use Scalar::Util qw(blessed);
use JSON::PP ();
use Selecto::Error ();
use Selecto::Domain ();
use Selecto::API ();
use Selecto::API::ResultFormatter ();

my $installed = Selecto::API::ResultFormatter->capabilities;
ok $installed->{json} && $installed->{csv} && $installed->{tsv}, 'core representations are always available';
$installed->{csv} = 0;
ok(Selecto::API::ResultFormatter->capabilities->{csv}, 'capabilities are detached');

# A loader refusal exercises an omitted module even when the author has XLSX
# installed. The fresh-distribution gate separately runs with no Excel tree in
# its dependency path. No process-global switch is added to production code.
{
    local %INC = %INC;
    delete $INC{'Excel/Writer/XLSX.pm'};
    local @INC = (sub {
        die "optional XLSX module omitted for this test\n" if $_[1] eq 'Excel/Writer/XLSX.pm';
        return;
    }, @INC);
    ok !Selecto::API::ResultFormatter->capabilities->{xlsx}, 'unavailable XLSX is advertised as absent';
    is_deeply [map { $_->{id} } @{Selecto::API::ResultFormatter->formats}], [qw(json csv tsv)],
        'unavailable XLSX is excluded from format descriptors';
    is_deeply(Selecto::API::ResultFormatter->openapi_parameters->[0]{schema}{enum}, [qw(json csv tsv)],
        'OpenAPI advertises only installed formats');
    ok !exists(Selecto::API::ResultFormatter->openapi_content->{
        'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'}),
        'OpenAPI does not claim an unavailable binary response';
    my $result = {columns => ['label'], rows => [['Synthetic']]};
    is(Selecto::API::ResultFormatter->encode_result('csv', $result), "label\r\nSynthetic\r\n",
        'CSV export works without XLSX');
    is(Selecto::API::ResultFormatter->encode_result('tsv', $result), "label\r\nSynthetic\r\n",
        'TSV export works without XLSX');
    for my $attempt (
        sub { Selecto::API::ResultFormatter->encode_result('xlsx', $result) },
        sub { Selecto::API::ResultFormatter->negotiate('xlsx') },
        sub { Selecto::API::ResultFormatter->negotiate('excel') },
    ) {
        my $error = eval { $attempt->(); 1 } ? undef : $@;
        ok blessed($error) && $error->isa('Selecto::Error'), 'missing feature fails with a blessed Selecto error';
        is $error->code, Selecto::Error::MISSING_OPTIONAL_FEATURE(), 'missing feature has a stable code';
        is_deeply $error->details,
            {feature => 'xlsx', module => 'Excel::Writer::XLSX', minimum_version => '1.10'},
            'missing feature explains what to install';
    }
    my $domain = Selecto::Domain->parse({schema_version => 1, domain_version => '1.0.0',
        domain_fingerprint => 'sha256:optional-xlsx', name => 'Optional export',
        source => {source_table => 'records', primary_key => 'id', fields => ['id'],
            columns => {id => {type => 'integer'}}, associations => {}}, schemas => {}, joins => {}});
    my $api = Selecto::API->new(domain => $domain);
    my $ran = 0;
    my $response = $api->request({method => 'POST', path => '/api/v1/selecto/query', body => {},
        response_format => 'xlsx'}, {query => sub { ++$ran; return ['ok', $result] }});
    is $response->{status}, 501, 'API reports an unavailable optional feature';
    is(JSON::PP->new->decode($response->{body})->{error}{code}, 'missing_optional_feature',
        'API preserves the typed feature refusal');
    is $ran, 0, 'missing optional export is rejected before executing a query';
}

done_testing;
