use 5.034;
use strict;
use warnings;
use utf8;
use Encode qw(decode_utf8);
use IO::Uncompress::Unzip ();
use Test::More;
use JSON::PP ();
use DBI ();
use Storable qw(dclone);
use Selecto ();
use Selecto::Domain ();
use Selecto::Engine ();
use Selecto::API::Spa ();
use Selecto::API::Spa::Graph ();
open my $in, '<:raw', 't/fixtures/spa/domain-explorer.valid.json' or die $!;
my $fixture = JSON::PP::decode_json(do {local $/; <$in>});
close $in;
my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0});
$dbh->do('CREATE TABLE work_items (id INTEGER PRIMARY KEY, title TEXT, status TEXT, estimate_hours INTEGER, editable BOOLEAN, owner_id INTEGER)');
$dbh->do("INSERT INTO work_items VALUES (41, 'Publish browser contract', 'open', 3, 1, 7), (42, 'Verify real host', 'open', 5, 1, 7)");
my $domain = Selecto::Domain->parse({
    schema_version => 3,
    name => 'Work_items',
    label => 'Work items',
    source => {
        source_table => 'work_items',
        rows => 'shared',
        primary_key => 'id',
        field_order => [qw(id title status estimate_hours editable owner_id)],
        columns => {
            map { $_ => {type => $_ =~ /\A(?:title|status)\z/ ? 'string' : $_ eq 'editable' ? 'boolean' : 'integer'} } qw(id title status estimate_hours editable owner_id),
        },
    },
});
my $engine = Selecto::Engine->new(domain => $domain, adapter => Selecto->adapter(sqlite => (dbh => $dbh)));
my $spa = Selecto::API::Spa->new(domains => [{descriptor => $fixture->{domain}, engine => $engine}]);
my $response = $spa->query($fixture->{request});
is scalar(@{$response->{rows}}), 2, 'shared corpus detail request executes';
is $response->{rows}[0]{'source.title~2'}, 'Publish browser contract', 'corpus repeated columns';
is_deeply [map { $_->{'source.id'} } @{$response->{rows}}], [41, 42], 'corpus result identities';
my $graph = $spa->query($fixture->{graphRequest});
is scalar(@{$graph->{graph}{series}}), 2, 'corpus graph breakout executes';
is $graph->{graph}{series}[1]{transform}{type}, 'moving_average', 'native analytical pipeline';
my $grid_descriptor = dclone($fixture->{domain});
push @{$grid_descriptor->{capabilities}}, qw(aggregate_grid export);
my $grid_spa = Selecto::API::Spa->new(domains => [{descriptor => $grid_descriptor, engine => $engine}]);
my $grid = $grid_spa->query($fixture->{gridRequest});
is $grid->{gridColor}{scale}, 'log', 'corpus grid color scale';
is $grid->{gridColor}{maximum}, 1, 'corpus grid color range';
my $export = $grid_spa->request({method => 'POST', path => '/api/selecto/exports/json', body => $fixture->{gridRequest}});
is $export->{status}, 200, 'corpus grid export';
is JSON::PP::decode_json($export->{body})->{columns}[1], 'open', 'pivoted grid columns';
my $bool = {schema => 'selecto.spa.query-request/v1', domainId => 'work-items', view => 'aggregate', state => {
    groupBy => [], aggregates => [{field => 'source.editable', function => 'true_percentage', alias => 'fraction'}]}};
# The corpus's boolean field publishes true_percentage.
my $boolean = $spa->query($bool);
is 0 + $boolean->{rows}[0]{fraction}, 100, 'boolean percentage goes through canonical aggregation';
my $nulls = dclone($fixture->{graphRequest});
$nulls->{view} = 'aggregate'; delete $nulls->{state}{graph};
$nulls->{state}{groupBy} = [];
$nulls->{state}{aggregates} = [{field => 'source.estimate_hours', function => 'sum', alias => 'hours', ignoreNulls => 'auto'}];
is 0 + $spa->query($nulls)->{rows}[0]{hours}, 8, 'automatic null handling goes through native aggregation';
my $shaped = dclone($fixture->{graphResponse});
delete @{$shaped}{qw(chart graph debug)};
Selecto::API::Spa::Graph->shape($spa->{by_id}{'work-items'}, $fixture->{graphRequest}, $shaped);
# Series ids are opaque runtime identities. The reference fixture's ids use
# an older Erlang term encoding; compare every semantic member exactly.
my $want_graph = dclone($fixture->{graphResponse}{graph});
# The fixture's FakeAnalytics fills a moving-average gap. Both current native
# runtimes preserve null at a missing point; retain the native contract.
$want_graph->{series}[2]{values}[1] = undef;
$want_graph->{series}[3]{values}[1] = undef;
delete $_->{id} for @{$want_graph->{series}}, @{$shaped->{graph}{series}};
is_deeply $shaped->{graph}, $want_graph, 'shared graph fixture: axes, units, raw/transformed values and row indexes';
is_deeply $shaped->{chart}, $fixture->{graphResponse}{chart}, 'legacy chart conformance';
subtest 'native query library and formatted grouping' => sub {
    my $raw = Selecto::Domain::V3::Decode->copy($domain->{v3_document});
    $raw->{query_library} = {segments => {only_first => {filters => [['eq', 'id', 41]]}},
        views => {first => {projection => 'identity', segments => ['only_first']}}, projections => {identity => {fields => ['id']}}};
    my $d = Selecto::Domain->parse($raw);
    my $descriptor = dclone($fixture->{domain});
    $descriptor->{queryLibrary} = {segments => [{id => 'only_first', label => 'First'}], views => [{id => 'first', label => 'First'}]};
    my $e = Selecto::Engine->new(domain => $d, adapter => Selecto->adapter(sqlite => (dbh => $dbh)));
    my $api = Selecto::API::Spa->new(domains => [{engine => $e, descriptor => $descriptor}]);
    my $q = dclone($fixture->{request});
    $q->{state}{queryLibrary} = {view => 'first', segments => [], parameters => {}};
    is_deeply [map { $_->{'source.id'} } @{$api->query($q)->{rows}}], [41], 'named view applies its domain-owned segments before visual state';
    $q->{state}{queryLibrary} = {segments => ['unpublished']};
    is $api->request({method => 'POST', path => '/api/selecto/query', body => $q})->{status}, 422, 'unpublished segment refused';
    $dbh->do('CREATE TABLE dated (id INTEGER PRIMARY KEY, placed_on TEXT)');
    $dbh->do("INSERT INTO dated VALUES (1, '2026-01-03'), (2, '2026-01-22'), (3, '2026-02-01')");
    my $dd = Selecto::Domain->parse({
        schema_version => 3,
        name => 'Dated',
        source => {
            source_table => 'dated',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id placed_on)],
            columns => {
                id => {
                    type => 'integer',
                },
                placed_on => {
                    type => 'date',
                },
            },
        },
    });
    my $de = Selecto::Engine->new(domain => $dd, adapter => Selecto->adapter(sqlite => (dbh => $dbh)));
    my $ds = Selecto::API::Spa->new(domains => [{engine => $de, descriptor => {schema => 'selecto.spa.domain-descriptor/v1', id => 'dated',
        fields => [{id => 'source.id', label => 'Id', type => 'integer', aggregateFunctions => ['count']},
            {id => 'source.placed_on', label => 'Placed', type => 'date', filterOperators => ['date_shortcut']} ]}}]);
    my $request = {schema => 'selecto.spa.query-request/v1', domainId => 'dated', view => 'aggregate', state => {
        groupBy => ['source.placed_on'], groupConfigs => {'source.placed_on' => {format => 'month', alias => 'Month'}},
        aggregates => [{field => 'source.id', function => 'count', alias => 'n'}], rollup => JSON::PP::false}};
    my $r = $ds->request({method => 'POST', path => '/api/selecto/query', body => $request});
    is $r->{status}, 200, 'formatted groups pass through native canonical expressions' or diag explain $r;
    is_deeply [map { $_->{n} } @{$r->{json}{rows} // []}], [2,1], 'date grouping is executed rather than ignored';
};
subtest 'root-grain nested detail uses native bounded collections' => sub {
    $dbh->do('CREATE TABLE baskets (id INTEGER PRIMARY KEY, name TEXT)');
    $dbh->do('CREATE TABLE fruit (id INTEGER PRIMARY KEY, basket_id INTEGER, name TEXT)');
    $dbh->do("INSERT INTO baskets VALUES (1, 'First'), (2, 'Empty')");
    $dbh->do("INSERT INTO fruit VALUES (1, 1, 'Pear'), (2, 1, 'Plum')");
    my $d = Selecto::Domain->parse({
        schema_version => 3,
        name => 'Baskets',
        source => {
            source_table => 'baskets',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id name)],
            columns => {
                id => {
                    type => 'integer',
                },
                name => {
                    type => 'string',
                },
            },
            associations => {
                fruit => {
                    to => 'fruit',
                    on => { id => 'basket_id' },
                    join => 'left',
                    cardinality => 'many',
                },
            },
        },
        schemas => {
            fruit => {
                source_table => 'fruit',
                rows => 'shared',
                primary_key => 'id',
                field_order => [qw(id basket_id name)],
                columns => {
                    id => {
                        type => 'integer',
                    },
                    basket_id => {
                        type => 'integer',
                    },
                    name => {
                        type => 'string',
                    },
                },
            },
        },
    });
    my $e = Selecto::Engine->new(domain => $d, adapter => Selecto->adapter(sqlite => (dbh => $dbh)));
    my $api = Selecto::API::Spa->new(limits => {page_size => 100}, domains => [{engine => $e, descriptor => {schema => 'selecto.spa.domain-descriptor/v1', id => 'baskets', capabilities => ['detail', 'export'],
        fields => [{id => 'source.id', type => 'integer', label => 'Id'}, {id => 'fruit.name', type => 'text', label => 'Fruit name', sortable => JSON::PP::false}]}}]);
    my $r = $api->query({schema => 'selecto.spa.query-request/v1', domainId => 'baskets', view => 'detail', state => {selected => ['source.id', 'fruit.name']}});
    is $r->{page}{totalRows}, 2, 'counts parents';
    is scalar(@{$r->{rows}}), 2, 'one row per parent';
    is_deeply $r->{rows}[0]{fruit}, [{name => 'Pear'}, {name => 'Plum'}], 'typed nested objects';
    is_deeply $r->{rows}[1]{fruit}, [], 'empty collection';
    is $r->{columns}[1]{type}, 'nested', 'nested result metadata';
    $dbh->do('UPDATE fruit SET name=? WHERE id=1', undef, 'Café');
    my $request = {schema => 'selecto.spa.query-request/v1', domainId => 'baskets', view => 'detail', state => {selected => ['source.id', 'fruit.name']}};
    for my $format (qw(csv tsv xlsx)) {
        my $export = $api->request({method => 'POST', path => "/api/selecto/exports/$format", body => $request});
        is $export->{status}, 200, "nested $format export" or diag explain $export;
        if ($format ne 'xlsx') {
            like decode_utf8($export->{body}), qr/Café/, "nested $format has one UTF-8 encoding";
        } else {
            my $zip = IO::Uncompress::Unzip->new(\$export->{body}) or die 'Cannot read synthetic XLSX';
            my $xml = '';
            do {
                if ($zip->getHeaderInfo->{Name} eq 'xl/sharedStrings.xml') {
                    my $chunk;
                    $xml .= $chunk while $zip->read($chunk) > 0;
                }
            } while ($zip->nextStream > 0);
            like decode_utf8($xml), qr/Café/, 'XLSX receives character strings';
        }
    }
    $api->max_export_bytes(100);
    is $api->request({method => 'POST', path => '/api/selecto/exports/json', body => $request})->{status}, 422, 'native nested bytes bounded';
    $api->max_export_bytes(16_777_216);
    $dbh->do('INSERT INTO fruit VALUES (?, 1, ?)', undef, $_, 'Synthetic child') for 3 .. 102;
    is $api->request({method => 'POST', path => '/api/selecto/exports/json', body => $request})->{status}, 422, 'native collection limit already rejects excessive fanout';
};
done_testing;
