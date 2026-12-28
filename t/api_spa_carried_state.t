use 5.034;
use strict;
use warnings;
use feature qw(signatures);
no warnings qw(experimental::signatures);

use Test::More;
use DBI ();
use JSON::PP ();
use Scalar::Util qw(blessed);
use Selecto ();
use Selecto::API::Spa ();
use Selecto::Domain ();
use Selecto::Engine ();

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

# An Explorer keeps one state for its list, aggregate and graph views and
# sends all of it, whichever view is open. These tests send the grid flag the
# aggregate view leaves behind to the other views, on every route that checks
# a state, over an independently authored in-memory bakery.

# A warning anywhere under these requests is a failure, and it stops the
# request that raised it.
$SIG{__WARN__} = sub ($warning) { fail "no warning: $warning"; die $warning };

my $domain = Selecto::Domain->parse({
    schema_version => 3,
    domain_version => '1.0.0',
    name => 'Bakery',
    source => {
        source_table => 'loaves',
        rows => 'shared',
        primary_key => 'id',
        field_order => [qw(id name kind shelf stock)],
        columns => {
            id => {
                type => 'integer',
            },
            name => {
                type => 'string',
            },
            kind => {
                type => 'string',
            },
            shelf => {
                type => 'string',
            },
            stock => {
                type => 'integer',
            },
        },
    },
});
my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
$dbh->do($_) for (
    'CREATE TABLE loaves (id INTEGER PRIMARY KEY, name TEXT NOT NULL, kind TEXT, shelf TEXT, stock INTEGER)',
    "INSERT INTO loaves VALUES (1, 'Rye', 'bread', 'top', 4), (2, 'Baguette', 'bread', 'top', 6), (3, 'Sourdough', 'bread', 'low', 3),"
        . " (4, 'Brioche', 'bun', 'top', 8), (5, 'Bagel', 'bun', 'low', 12), (6, 'Scone', 'cake', 'low', 5), (7, 'Muffin', 'cake', 'low', 9)",
);
my $engine = Selecto::Engine->new(domain => $domain, adapter => Selecto->adapter(sqlite => (dbh => $dbh)));

sub field ($id, $label, $type) {
    return {id => $id, label => $label, type => $type, selectable => JSON::PP::true, sortable => JSON::PP::true,
        groupable => JSON::PP::true, aggregatable => JSON::PP::true, filterOperators => ['equals'],
        aggregateFunctions => $type eq 'integer' ? [qw(count sum min max)] : [qw(count)]};
}
sub host ($capabilities, %options) {
    return Selecto::API::Spa->new(%options, domains => [{engine => $engine, descriptor => {
        schema => 'selecto.spa.domain-descriptor/v1', schemaVersion => 1, id => 'loaves', name => 'Bakery',
        source => 'loaves', primaryKey => 'id', capabilities => $capabilities,
        fields => [field('source.id', 'Id', 'integer'), field('source.name', 'Name', 'text'), field('source.kind', 'Kind', 'text'),
            field('source.shelf', 'Shelf', 'text'), field('source.stock', 'Stock', 'integer')]}}]);
}
my $spa = host([qw(detail aggregate graph export aggregate_grid)]);
# A host that does not advertise bounded grids.
my $plain = host([qw(detail aggregate graph export)]);

my ($true, $false) = (JSON::PP::true, JSON::PP::false);
my @views = qw(detail aggregate graph);
my @grid_keys = qw(aggregateGrid aggregateGridColorize aggregateGridColorScale);

# What an Explorer sends once the aggregate view has shown its grid.
my %gridded = (selected => ['source.id', 'source.name'], groupBy => ['source.kind', 'source.shelf'], rollup => $false,
    aggregates => [{field => 'source.stock', function => 'sum', alias => 'stock'}],
    aggregateGrid => $true, aggregateGridColorize => $true, aggregateGridColorScale => 'log');
# The same state before the grid was switched on.
my %ungridded = %gridded;
delete @ungridded{@grid_keys};

sub ask ($view, $state, %extra) {
    return {schema => 'selecto.spa.query-request/v1', domainId => 'loaves', view => $view, state => $state,
        filters => {conjunction => 'and', items => []}, page => {number => 1, size => 30}, %extra};
}
sub post ($body, $api = $spa) { return $api->request({method => 'POST', path => '/api/selecto/query', body => $body}) }
sub export ($body, $api = $spa) {
    my $response = $api->request({method => 'POST', path => '/api/selecto/exports/json', body => $body});
    $response->{json} //= JSON::PP::decode_json($response->{body});
    return $response;
}
# A saved-view service checks a state by running it for one row through the
# public query method, which throws instead of answering.
sub check ($body, $api = $spa) {
    my %request = %$body{qw(schema domainId view state filters)};
    return {status => 200} if eval { $api->query({%request, page => {number => 1, size => 1}}); 1 };
    my $error = $@;
    die $error unless blessed($error) && $error->isa('Selecto::Error');
    return {status => $error->details->{status}, json => {error => {code => $error->details->{code}, message => $error->message}}};
}
my %route = (query => \&post, export => \&export, 'saved-view check' => \&check);

sub accepted ($body, $name, $api = $spa) {
    for my $via (sort keys %route) {
        my $response = $route{$via}->($body, $api);
        is $response->{status}, 200, "$name, $via" or diag explain $response->{json};
    }
}
# Two answers are the same when their JSON text is. Decoded structures alone
# would call 3 and "3" equal. The text is taken first, before a comparison
# can leave a string beside a number.
my $JSON = JSON::PP->new->canonical;
sub same ($got, $want, $name) {
    my ($got_text, $want_text) = map { $JSON->encode($_) } $got, $want;
    is_deeply $got, $want, $name;
    is $got_text, $want_text, "$name, as JSON text";
}
sub refused ($body, $message, $name, $api = $spa, @via) {
    for my $via (@via ? @via : sort keys %route) {
        my $response = $route{$via}->($body, $api);
        is_deeply [$response->{status}, @{$response->{json}{error}}{qw(code message)}], [422, 'invalid_query', $message], "$name, $via"
            or diag explain $response->{json};
    }
}

subtest 'the list and the graph leave the grid flag alone' => sub {
    accepted(ask($_, \%gridded), "$_ view with the grid flag") for @views;

    # The flag changes nothing outside the aggregate view: the same columns,
    # the same rows and the same page, with or without it.
    for my $view (qw(detail graph)) {
        for my $page ({number => 1, size => 30}, {number => 2, size => 2}, {number => 9, size => 2}) {
            same post(ask($view, \%gridded, page => $page)), post(ask($view, \%ungridded, page => $page)),
                "$view page $page->{number} of $page->{size} is the same with the flag";
        }
        my ($with, $without) = (export(ask($view, \%gridded)), export(ask($view, \%ungridded)));
        same $with, $without, "$view export is the same with the flag";
        is $with->{body}, $without->{body}, "$view export is the same with the flag, byte for byte";
    }

    my $list = post(ask('detail', \%gridded, page => {number => 2, size => 2}))->{json};
    is_deeply [map { $_->{id} } @{$list->{columns}}], ['source.id', 'source.name'], 'the list shows its own columns';
    is_deeply $list->{rows}, [{'source.id' => 3, 'source.name' => 'Sourdough'}, {'source.id' => 4, 'source.name' => 'Brioche'}],
        'the list returns its own page';
    is_deeply $list->{page}, {number => 2, size => 2, totalRows => 7}, 'the list counts its rows';
    ok !exists $list->{$_}, "the list has no $_" for qw(gridColor rowMeta graph chart);

    my $graph = post(ask('graph', \%gridded, page => {number => 2, size => 2}))->{json};
    is_deeply [map { [@$_{qw(source.kind source.shelf stock)}] } @{$graph->{rows}}], [['bun', 'low', 12], ['bun', 'top', 8]],
        'the graph returns its own page';
    is_deeply $graph->{page}, {number => 2, size => 2, totalRows => 5}, 'the graph counts its groups';
    ok $graph->{graph}, 'the graph is still a graph';
    ok !exists $graph->{gridColor}, 'the graph has no gridColor';

    # A grid has two groups, one measure and no rollup. The other views run
    # whatever the rest of the state says.
    my %loose = (%gridded, groupBy => ['source.kind'], rollup => $true, aggregates => [
        {field => 'source.stock', function => 'sum', alias => 'stock'}, {field => 'source.id', function => 'count', alias => 'loaves'}]);
    my %loose_plain = %loose;
    delete @loose_plain{@grid_keys};
    for my $view (qw(detail graph)) {
        accepted(ask($view, \%loose), "$view view with the flag and a state no grid fits");
        same post(ask($view, \%loose, page => {number => 1, size => 2})), post(ask($view, \%loose_plain, page => {number => 1, size => 2})),
            "$view page is the same with the flag and a state no grid fits";
    }
    is_deeply post(ask('graph', \%loose, page => {number => 1, size => 2}))->{json}{rows},
        [{'source.kind' => 'bread', stock => 13, loaves => 3}, {'source.kind' => 'bun', stock => 20, loaves => 2}],
        'a graph with one group and the flag pages its groups';

    # The capability is the aggregate view's concern too.
    for my $view (qw(detail graph)) {
        accepted(ask($view, \%gridded), "$view view with the flag on a host without bounded grids", $plain);
        same post(ask($view, \%gridded, page => {number => 1, size => 2}), $plain)->{json},
            post(ask($view, \%ungridded, page => {number => 1, size => 2}))->{json}, "$view page is the same on that host";
    }

    # A grid bounds the product of its two axes: three kinds on two shelves
    # make six cells. The graph has five groups and no grid to bound.
    my $tight = host([qw(detail aggregate graph export aggregate_grid)], limits => {groups => 5});
    my $over  = post(ask('aggregate', \%gridded), $tight);
    is_deeply [$over->{status}, $over->{json}{error}{code}], [422, 'grid_limit_exceeded'], 'a grid over the axis limit is refused in the aggregate view';
    my $graphed = post(ask('graph', \%gridded), $tight);
    is $graphed->{status}, 200, 'a graph with the flag is not held to the grid axis limit' or diag explain $graphed->{json};
    is scalar @{$graphed->{json}{rows} // []}, 5, 'and returns its five groups';
    same $graphed, post(ask('graph', \%ungridded), $tight), 'graph at the group limit is the same with the flag';

    # Row refresh re-runs a list, so it takes the list's state as sent.
    my $refresh = $spa->request({method => 'POST', path => '/api/selecto/rows/refresh', body => {
        schema => 'selecto.spa.row-refresh-request/v1', query => ask('detail', \%gridded), rowIds => [5, 99]}});
    is $refresh->{status}, 200, 'row refresh of a list with the grid flag' or diag explain $refresh->{json};
    is_deeply $refresh->{json}{rows}, [{'source.id' => 5, 'source.name' => 'Bagel'}], 'refreshes the row';
};

subtest 'the aggregate view still shows the grid' => sub {
    my $grid = post(ask('aggregate', \%gridded, page => {number => 1, size => 1}))->{json};
    is_deeply [map { [@$_{qw(source.kind source.shelf stock)}] } @{$grid->{rows}}],
        [['bread', 'low', 3], ['bread', 'top', 10], ['bun', 'low', 12], ['bun', 'top', 8], ['cake', 'low', 14]],
        'the grid returns every cell, whatever the page';
    is_deeply $grid->{gridColor}, {scale => 'log', measure => 'stock', minimum => 3, maximum => 14, minimumPositive => 3},
        'with its color range';

    my $rows = post(ask('aggregate', \%ungridded, page => {number => 1, size => 1}))->{json};
    is scalar @{$rows->{rows}}, 1, 'without the flag the aggregate view pages';
    ok !exists $rows->{gridColor}, 'and has no gridColor';

    my $pivot = export(ask('aggregate', \%gridded, exportShape => 'grid'));
    is $pivot->{status}, 200, 'the aggregate view exports its grid' or diag explain $pivot->{json};
    is_deeply $pivot->{json}{columns}, ['Kind', 'low', 'top'], 'pivoted on the second group';
    is_deeply $pivot->{json}{rows}, [{Kind => 'bread', low => 3, top => 10}, {Kind => 'bun', low => 12, top => 8},
        {Kind => 'cake', low => 14, top => undef}], 'one row per first group';
    is export(ask('aggregate', \%gridded, exportShape => 'rows'))->{json}{rowCount}, 5, 'or as rows';

    # This host reads an absent rollup as off; docs/spa-wire.md says so.
    my %unsaid = %gridded;
    delete $unsaid{rollup};
    is scalar @{post(ask('aggregate', \%unsaid))->{json}{rows} // []}, 5, 'a grid with no rollup member is accepted';
};

subtest 'exports page a list or a graph that carries the flag' => sub {
    # Two rows a page, so an export has to walk several pages.
    my $small = host([qw(detail aggregate graph export aggregate_grid)], limits => {page_size => 2});
    my $list = export(ask('detail', \%gridded, page => {number => 1, size => 2}), $small);
    is $list->{status}, 200, 'list export' or diag explain $list->{json};
    is_deeply $list->{json}{columns}, ['Id', 'Name'], 'list export columns';
    is_deeply [map { $_->{Id} } @{$list->{json}{rows}}], [1 .. 7], 'list export has every row once';
    my $graph = export(ask('graph', \%gridded, page => {number => 1, size => 2}), $small);
    is $graph->{status}, 200, 'graph export' or diag explain $graph->{json};
    is_deeply [map { $_->{stock} } @{$graph->{json}{rows}}], [3, 10, 12, 8, 14], 'graph export has every group once';
};

subtest 'what was refused is still refused' => sub {
    my $needs_grid = 'A bounded aggregate grid is required.';
    my $unfit      = 'Aggregate grids require two groups and one measure without rollup.';

    # Only the aggregate view has a grid to export. A saved view stores no
    # export shape, so these go to the two routes that take one.
    my @shaped = qw(query export);
    refused(ask($_, \%gridded, exportShape => 'grid'), $needs_grid, "a grid export of the $_ view", $spa, @shaped) for qw(detail graph);
    refused(ask('aggregate', \%ungridded, exportShape => 'grid'), $needs_grid, 'a grid export of an aggregate view without the flag',
        $spa, @shaped);

    for my $view (@views) {
        # The colors need the flag beside them, whichever view is open.
        refused(ask($view, {%ungridded, aggregateGridColorize => $true}), $needs_grid, "$view view, colors without the flag");
        refused(ask($view, {%gridded, aggregateGrid => $false}), $needs_grid, "$view view, colors with the flag off");
        refused(ask($view, {%gridded, aggregateGrid => $_->[0]}), 'Expected a boolean.', "$view view, the flag as $_->[1]")
            for ['yes', 'a string'], [1, 'a number'];
        refused(ask($view, {%gridded, aggregateGridColorize => 'yes'}), 'Expected a boolean.', "$view view, the colors as a string");
        refused(ask($view, {%gridded, aggregateGridColorScale => 'sqrt'}), 'Unsupported grid color scale.', "$view view, an unknown color scale");
        refused(ask($view, {%gridded, aggregateGridColorScale => undef}), 'Unsupported grid color scale.', "$view view, a null color scale");
        refused(ask($view, \%gridded, exportShape => $_->[0]), 'Unsupported export shape.', "$view view, $_->[1] export shape", $spa, @shaped)
            for ['cube', 'an unknown'], [undef, 'a null'];
    }

    # In its own view the grid still has to fit.
    my $sum   = $gridded{aggregates}[0];
    my $count = {field => 'source.id', function => 'count', alias => 'loaves'};
    refused(ask('aggregate', {%gridded, %{$_->[0]}}), $unfit, "aggregate view, a grid with $_->[1]") for
        [{groupBy => ['source.kind']}, 'one group'],
        [{groupBy => ['source.kind', 'source.shelf', 'source.name']}, 'three groups'],
        [{aggregates => [$sum, $count]}, 'two measures'],
        [{aggregates => []}, 'no measure'],
        [{rollup => $true}, 'rollup on'];
    refused(ask('aggregate', \%gridded), $unfit, 'aggregate view, a grid on a host without bounded grids', $plain);
};

done_testing;
