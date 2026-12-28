use 5.034;
use strict;
use warnings;
use Test::More;
use DBI;
use JSON::PP ();
use Selecto;
use Selecto::API::Explorer;
use Selecto::Limits;

plan skip_all => 'DBD::SQLite unavailable' unless eval { require DBD::SQLite; 1 };
my $json = JSON::PP->new->utf8->canonical;
my $db = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError=>1, PrintError=>0});
$db->do('CREATE TABLE export_rows (id INTEGER PRIMARY KEY, x TEXT, y TEXT)');
$db->do('INSERT INTO export_rows VALUES (?,?,?)', undef, $_, "x$_", "y$_") for 1..24;
my $domain = Selecto::Domain->new(
    name => 'Export_rows',
    label => 'Export rows',
    table => 'export_rows',
    rows => 'shared',
    primary_key => 'id',
    fields => {id=>'integer', x=>'string', y=>'string'},
);
my $engine = Selecto::Engine->new(domain=>$domain, adapter=>Selecto->adapter(sqlite=>dbh=>$db));
sub explorer {
    Selecto::API::Explorer->new(base_path=>'/bounded', id=>'bounded', publication=>'test',
        clock=>'2026-12-03T12:00:00Z', @_);
}
sub export_request {
    my ($host, $shape, $accept, $select, $groups, $read_engine) = @_;
    $read_engine //= $engine;
    my $features = $json->decode($host->request($read_engine, {method=>'GET', path=>'/bounded/explorer-features'})->{body});
    return $host->request($read_engine, {method=>'POST', path=>'/bounded/explorer-query',
        content_type=>'application/json', accept=>$accept,
        body=>{format=>'selecto.explorer-query', format_version=>1,
            domain=>{fingerprint=>$features->{domain}{fingerprint}}, features=>{revision=>$features->{revision}},
            query=>{select=>$select, (@$groups ? (group_by=>$groups) : ()),
                export=>{all_rows=>JSON::PP::true, shape=>$shape}}}});
}
my @formats = ('application/json', 'text/csv', 'text/tab-separated-values');
push @formats, 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'
    if eval { require Excel::Writer::XLSX; 1 };
subtest 'acf_b3780a274de976e50e7d68df481d63c1: public sparse grid admission' => sub {
    for my $format (@formats) {
        my $small = explorer(limits=>{max_result_cells=>50});
        my $r = export_request($small, 'grid', $format, ['x','y',{aggregate=>'count',alias=>'n'}], ['x','y']);
        is $r->{status}, 422, "$format refuses 24 sparse groups expanding to 600 cells";
        is((($r->{content_type} // '') =~ /json/ ? $json->decode($r->{body})->{error}{code} : undef),
            'export_limit_exceeded', 'explicit export refusal');
        my $exact = explorer(limits=>{max_result_cells=>600});
        is export_request($exact, 'grid', $format, ['x','y',{aggregate=>'count',alias=>'n'}], ['x','y'])->{status},
            200, "$format accepts exact expanded cell boundary";
        my $over = explorer(limits=>{max_result_cells=>599});
        is export_request($over, 'grid', $format, ['x','y',{aggregate=>'count',alias=>'n'}], ['x','y'])->{status},
            422, "$format refuses one cell over";
        my $rows = explorer(limits=>{max_result_cells=>47});
        is export_request($rows, 'rows', $format, ['id','x'], [])->{status}, 200, "$format row exports ignore grid cell ceiling";
        my $grouped = explorer(limits=>{max_result_cells=>71});
        is export_request($grouped, 'rows', $format, ['x','y',{aggregate=>'count',alias=>'n'}], ['x','y'])->{status},
            200, "$format grouped row exports ignore grid cell ceiling";
        my $row_cap = explorer(limits=>{max_export_rows=>23});
        is export_request($row_cap, 'grid', $format, ['x','y',{aggregate=>'count',alias=>'n'}], ['x','y'])->{status},
            422, "$format expanded rows obey export cap";
    }
};
subtest 'engine budget is retained through grid shaping' => sub {
    my $tight = $engine->with_limits(Selecto::Limits->new(max_total_cells=>599));
    my $r = export_request(explorer(), 'grid', 'application/json',
        ['x','y',{aggregate=>'count',alias=>'n'}], ['x','y'], $tight);
    is $r->{status}, 422, 'tighter engine cell budget cannot be lost at export';
};
subtest 'JSON envelope exact byte and preallocation node admission' => sub {
    # Isolate export encoding from the handler's independently bounded response.
    my $plan = {zone=>'UTC', export=>{shape=>'grid'}, groups=>[{id=>'x',index=>0,type=>'string',kind=>'field'},{id=>'y',index=>1,type=>'string',kind=>'field'}],
        columns=>[{id=>'x',role=>'group'},{id=>'y',role=>'group'},{id=>'n',role=>'aggregate'}]};
    my $result = {rows=>[], merged=>[map {{keys=>["x$_", "y$_"],aggregates=>{n=>1}}} 1..4]};
    my $ordinary = explorer()->_export_response($plan, $result, 'json');
    my $bytes = length($ordinary->{body});
    is explorer(engine_limits=>Selecto::Limits->new(max_response_bytes=>$bytes))
        ->_export_response($plan, $result, 'json')->{body}, $ordinary->{body}, 'exact encoded bytes accepted';
    my $ok = eval { explorer(engine_limits=>Selecto::Limits->new(max_response_bytes=>$bytes-1))
        ->_export_response($plan, $result, 'json'); 1 };
    ok !$ok, 'one encoded byte over refused';
    is ref($@) && $@->code, 'api_result_limit_exceeded', 'JSON response policy refuses';
    # Direct call envelope 9 (root, ok, data, columns, rows, format,
    # format_version, meta, timezone) + 5 column leaves + 4 row arrays + 20 cells = 38 nodes.
    is explorer(engine_limits=>Selecto::Limits->new(max_response_nodes=>38))
        ->_export_response($plan, $result, 'json')->{status}, 200, 'exact expanded nodes accepted';
    $ok = eval { explorer(engine_limits=>Selecto::Limits->new(max_response_nodes=>37))
        ->_export_response($plan, $result, 'json'); 1 };
    ok !$ok, 'expanded matrix admitted against nodes before allocation';
    is ref($@) && $@->code, 'export_limit_exceeded', 'dimension admission refuses';
    # Envelope 14 (adds domain/{fingerprint}, features/{revision}, meta.request_id)
    # + 5 column leaves + 4 row arrays + 20 cells = 43 nodes.
    my $context = {engine => $engine, features => {revision => 'sha256:test-rev'}};
    my $req = {body => {request_id => 'r1'}};
    is explorer(engine_limits=>Selecto::Limits->new(max_response_nodes=>43))
        ->_export_response($plan, $result, 'json', undef, $context, $req)->{status},
        200, 'publication JSON export accepts exact envelope node ceiling';
    $ok = eval { explorer(engine_limits=>Selecto::Limits->new(max_response_nodes=>42))
        ->_export_response($plan, $result, 'json', undef, $context, $req); 1 };
    ok !$ok, 'publication JSON export refuses one node over ceiling';
    is ref($@) && $@->code, 'export_limit_exceeded',
        'publication JSON export refuses during dimension admission';
    for my $format (grep { $_ ne 'json' } qw(json csv tsv xlsx)) {
        next if $format eq 'xlsx' && !Selecto::API::ResultFormatter->capabilities->{xlsx};
        for my $shape ('rows', 'grid') {
            my $export_plan = {%$plan, export=>{shape=>$shape}};
            my $export_result = {%$result, rows=>[map {['x', 'y', 1]} 1..4]};
            # Non-JSON tree is {columns, rows}: grid 3+5+4+20=32,
            # rows 3+3+4+12=22. Both last two valid nodes must be admitted.
            my $nodes = $shape eq 'grid' ? 32 : 22;
            for my $ceiling ($nodes, $nodes+1) {
                is explorer(engine_limits=>Selecto::Limits->new(max_response_nodes=>$ceiling))
                    ->_export_response($export_plan, $export_result, $format)->{status},
                    200, "$format $shape accepts node ceiling $ceiling";
            }
            my $accepted = eval { explorer(engine_limits=>Selecto::Limits->new(max_response_nodes=>$nodes-1))
                ->_export_response($export_plan, $export_result, $format); 1 };
            ok !$accepted, "$format $shape refuses one node over";
            is ref($@) && $@->code, 'export_limit_exceeded', 'dimension admission refuses';
        }
    }
    $ok = eval { explorer(engine_limits=>Selecto::Limits->new(max_total_cells=>19))
        ->_export_response($plan, $result, 'csv'); 1 };
    ok !$ok, 'shared total cell budget also bounds expansion';
};
subtest 'hash de-duplication and early sparse-grid admission' => sub {
    my $plan = {zone=>'UTC', export=>{shape=>'grid'}, groups=>[
        {id=>'x',index=>0,type=>'string',kind=>'field'},
        {id=>'y',index=>1,type=>'string',kind=>'field'}],
        columns=>[{id=>'x',role=>'group'},{id=>'y',role=>'group'},{id=>'n',role=>'aggregate'}]};
    my $result = {rows=>[], merged=>[map {{keys=>["x$_", "y$_"],aggregates=>{n=>1}}} 1..40]};
    my $compare = \&Selecto::API::Explorer::_compare_key;
    my $comparisons = 0;
    no warnings 'redefine';
    local *Selecto::API::Explorer::_compare_key = sub { $comparisons++; $compare->(@_) };
    my $response = explorer()->_export_response($plan, $result, 'json');
    is $response->{status}, 200, 'distinct diagonal grid admitted';
    cmp_ok $comparisons, '<', 400, 'key comparisons are for sorting, not quadratic de-duplication';
    my $data = $json->decode($response->{body})->{data};
    is scalar(@{$data->{columns}}), 41, 'one column per distinct second key';
    push @{$result->{merged}}, {keys=>['x1', 'y1'], aggregates=>{n=>2}};
    my $duplicate = $json->decode(explorer()->_export_response($plan, $result, 'json')->{body})->{data};
    is scalar(@{$duplicate->{columns}}), 41, 'repeated second key adds no column';
    is $duplicate->{rows}[0][1], 2, 'duplicate cell uses the last aggregate';
    $comparisons = 0;
    my $ok = eval { explorer(limits=>{max_result_cells=>50})->_export_response($plan, $result, 'json'); 1 };
    ok !$ok, 'sparse counts refuse dense overflow';
    is ref($@) && $@->code, 'export_limit_exceeded', 'explicit grid admission error';
    is $comparisons, 0, 'refusal precedes all key comparisons';
};
subtest 'default row exports reach the advertised row limit' => sub {
    $db->do('INSERT INTO export_rows VALUES (?,?,?)', undef, $_, "x$_", "y$_") for 25..6000;
    # XLSX's independent temporary-byte reservation also limits large exports.
    # Exercise the default row contract in the non-spooling formats.
    for my $format (grep { $_ !~ /spreadsheetml/ } @formats) {
        my $response = export_request(explorer(), 'rows', $format, ['id','x'], []);
        is $response->{status}, 200, "$format accepts 6000 rows by two columns with default limits"
            or diag $response->{body};
        if ($format eq 'application/json') {
            is scalar(@{$json->decode($response->{body})->{data}{rows}}), 6000, 'all rows exported';
        }
        is export_request(explorer(limits=>{max_export_rows=>5999}), 'rows', $format, ['id','x'], [])->{status},
            422, "$format still enforces the row ceiling";
        my $tight = $engine->with_limits(Selecto::Limits->new(max_total_cells=>11999));
        is export_request(explorer(), 'rows', $format, ['id','x'], [], $tight)->{status},
            422, "$format still enforces the engine cell budget";
    }
};
done_testing;
