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
use Selecto::API::Explorer ();
use Selecto;
use lib 't/lib';
use TestSelecto;

my $installed = Selecto::API::ResultFormatter->capabilities;
ok $installed->{json} && $installed->{csv} && $installed->{tsv}, 'core representations are always available';
$installed->{csv} = 0;
ok(Selecto::API::ResultFormatter->capabilities->{csv}, 'capabilities are detached');

my $domain = Selecto::Domain->parse({
    schema_version => 3,
    domain_version => '1.0.0',
    name => 'Optional_export',
    label => 'Optional export',
    source => {
        source_table => 'records',
        rows => 'shared',
        primary_key => 'id',
        field_order => ['id'],
        columns => {
            id => {
                type => 'integer',
            },
        },
    },
});
my $engine = Selecto::Engine->new(domain => $domain,
    adapter => Selecto->adapter(postgresql => dbh => TestSelecto::DBH->new));
my %host = (base_path => '/optional', id => 'optional', publication => 'pub-1',
    clock => '2026-05-10T02:00:00Z');
my $explorer = Selecto::API::Explorer->new(%host);

sub explorer_formats {
    my ($explorer, $expected, $label) = @_;
    my $features = $explorer->request($engine, {method => 'GET', path => '/optional/explorer-features'});
    is $features->{status}, 200, "$label features are available";
    is_deeply(JSON::PP->new->decode($features->{body})->{supports}{export}, $expected,
        "$label features list only available permitted formats");
    my $openapi = $explorer->request($engine, {method => 'GET', path => '/optional/openapi.json'});
    is $openapi->{status}, 200, "$label OpenAPI is available";
    is_deeply(JSON::PP->new->decode($openapi->{body})->{'x-selecto-explorer-supports'}{export}, $expected,
        "$label OpenAPI lists only available permitted formats");
}

explorer_formats($explorer, $installed->{xlsx} ? [qw(csv tsv json xlsx)] : [qw(csv tsv json)],
    'installed dependencies');
explorer_formats(Selecto::API::Explorer->new(%host, supports => {export => ['csv']}), ['csv'],
    'host restriction');

sub formatter_filenames {
    my ($xlsx, $label) = @_;
    subtest "$label filename metadata" => sub {
        my ($filename) = grep { $_->{name} eq 'filename' }
            @{Selecto::API::ResultFormatter->openapi_parameters};
        my $pattern = $filename->{schema}{pattern};
        is $pattern, $xlsx
            ? '^[A-Za-z0-9][A-Za-z0-9._ ()-]*\\.(csv|tsv|xlsx)$'
            : '^[A-Za-z0-9][A-Za-z0-9._ ()-]*\\.(csv|tsv)$',
            'filename extensions follow available downloads';
        is $filename->{description}, 'Safe download filename for '
            . ($xlsx ? 'CSV, TSV, or XLSX' : 'CSV or TSV')
            . '; the matching extension is required.',
            'filename description follows available downloads';
        like 'records.csv', qr/$pattern/, 'CSV filename is advertised';
        like 'records.tsv', qr/$pattern/, 'TSV filename is advertised';
        is scalar('records.xlsx' =~ /$pattern/), $xlsx ? 1 : '',
            'XLSX filename is advertised only when available';
        unlike 'records.json', qr/$pattern/, 'JSON is not a download filename format';
        unlike '../records.csv', qr/$pattern/, 'unsafe filename remains excluded';
        done_testing;
    };
}

formatter_filenames($installed->{xlsx}, 'installed dependencies');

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
    formatter_filenames(0, 'omitted XLSX');
    ok !exists(Selecto::API::ResultFormatter->openapi_content->{
        'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'}),
        'OpenAPI does not claim an unavailable binary response';
    explorer_formats($explorer, [qw(csv tsv json)], 'omitted XLSX');
    explorer_formats(Selecto::API::Explorer->new(%host, supports => {export => [qw(xlsx csv)]}), ['csv'],
        'host cannot enable omitted XLSX');
    explorer_formats(Selecto::API::Explorer->new(%host, supports => {export => ['xlsx']}), [],
        'host permits only omitted XLSX');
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
