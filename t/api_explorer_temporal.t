use 5.034;
use strict;
use warnings;
use Test::More;
use DBI;
use JSON::PP ();
use Mojo::URL ();
use Selecto;
use Selecto::API::Explorer;

my $json = JSON::PP->new->canonical->utf8;
sub pivot {
    my ($field, %options) = @_;
    return {select => ['area', $field, {aggregate => 'count', alias => 'n'}],
        group_by => ['area', $field], pivot => {column => $field, %options}};
}

sub exercise {
    my ($backend, $dbh) = @_;
    my ($wall, $instant) = $backend eq 'postgresql' ? ('TIMESTAMP', 'TIMESTAMPTZ') : ('TEXT', 'TEXT');
    $dbh->do("CREATE TEMP TABLE temporal_items (id INTEGER, area TEXT, wall $wall, instant $instant)");
    $dbh->do('INSERT INTO temporal_items VALUES (?,?,?,?)', undef, @$_) for
        [1, 'A', '2026-06-01 12:30:45', '2026-06-01T12:30:45Z'],
        [2, 'A', '2026-06-01 12:30:45', '2026-06-01T12:30:45Z'],
        [3, 'B', '2026-06-02 13:00:00', '2026-06-02T13:00:00Z'];
    my $domain = Selecto::Domain->parse({
        schema_version => 3,
        domain_version => '1',
        name => 'Temporal_items',
        label => 'Temporal items',
        source => {
            source_table => 'temporal_items',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id area wall instant)],
            columns => {
                id => {
                    type => 'integer',
                },
                area => {
                    type => 'string',
                },
                wall => {
                    type => 'naive_datetime',
                },
                instant => {
                    type => 'utc_datetime',
                },
            },
        },
    });
    my $engine = Selecto::Engine->new(domain => $domain,
        adapter => Selecto->adapter($backend => dbh => $dbh));
    my $host = Selecto::API::Explorer->new(base_path => '/temporal', id => 'temporal',
        publication => 'temporal-v1', clock => '2026-06-01T00:00:00Z');
    my $post = sub {
        my ($query) = @_;
        my $response = $host->request($engine, {method => 'POST', path => '/temporal/explorer-query',
            content_type => 'application/json', body => {format => 'selecto.explorer-query',
                format_version => 1, query => $query}});
        return ($response->{status}, $json->decode($response->{body}));
    };

    subtest 'chosen naive datetime matches canonical observed identity' => sub {
        for my $value ('2026-06-01T12:30:45', '2026-06-01 12:30:45', '2026-06-01T12:30:45.123456789') {
            my ($status, $body) = $post->(pivot('wall', values => [$value]));
            is $status, 200, 'chosen datetime accepted';
            is_deeply $body->{data}{rows}, [['A', 2, 2]],
                'chosen cell contains matching rows, with selected-scope totals';
            is $body->{data}{columns}[1]{pivot}{value}, '2026-06-01 12:30:45',
                'existing chosen-value metadata spelling and second precision retained';
            ($status, $body) = $post->(pivot('wall', values => [$value], other => JSON::PP::true));
            is_deeply $body->{data}{rows}, [['A', 2, undef, 2], ['B', undef, 1, 1]],
                'Other excludes the chosen timestamp and retains the complement';
        }
    };

    subtest 'typed temporal values reject impossible times before execution' => sub {
        for my $field (qw(wall instant)) {
            for my $text ('2026-06-01T24:00:00', '2026-06-01T12:60:00',
                '2026-06-01T12:30:60', '2016-12-31T23:59:60', '2026-02-30T12:00:00') {
                my $bad = $text . ($field eq 'instant' ? 'Z' : '');
                for my $option (qw(values value_order)) {
                    my ($status, $body) = $post->(pivot($field, $option => [$bad]));
                    is "$status " . ($body->{error}{code} // ''), '422 invalid_query', "$field $option refuses $bad";
                }
                my ($status, $body) = $post->({select => ['id'], filters => [{field => $field, op => 'eq', value => $bad}]});
                is "$status " . ($body->{error}{code} // ''), '422 invalid_query', "$field filter refuses $bad";
            }
        }
        for my $pair ([wall => '2024-02-29T23:59:59.123456789'], [instant => '2024-02-29T23:59:59.123456789+01:30']) {
            my ($status) = $post->(pivot($pair->[0], values => [$pair->[1]]));
            is $status, 200, 'valid leap day, final second, and nine-digit fraction accepted';
        }
        my ($status, $body) = $post->(pivot('wall', values => ['2026-06-01T12:30:45', '2026-06-01 12:30:45.1']));
        is "$status $body->{error}{code}", '422 invalid_query', 'canonical temporal duplicates refused';
    };

    subtest 'authored temporal ordering shares observed wire identity' => sub {
        my ($status, $body) = $post->(pivot('wall', value_order => ['2026-06-02 13:00:00']));
        is $status, 200;
        is_deeply [map { $_->{pivot}{value} }
            grep { $_->{pivot} && !$_->{pivot}{total} } @{$body->{data}{columns}}],
            ['2026-06-02T13:00:00', '2026-06-01T12:30:45'],
            'authored SQL spelling ranks canonical observed values';
        ($status, $body) = $post->(pivot('instant', values => ['2026-06-01T14:00:45.1+01:30']));
        is $status, 200;
        is_deeply $body->{data}{rows}, [['A', 2, 2]], 'equivalent UTC offsets retain second-precision matching';
    };

    subtest 'OpenAPI describes accepted null Top-N default' => sub {
        my $response = $host->request($engine, {method => 'GET', path => '/temporal/openapi.json'});
        is $response->{status}, 200, 'OpenAPI available' or diag $response->{body};
        my $schema = $json->decode($response->{body});
        my $query = $schema->{paths}{'/temporal/explorer-query'}{post}{requestBody}{content}{'application/json'}{schema}{properties}{query}{properties};
        is_deeply $query->{pivot}{properties}{top}{properties}{order}{enum}, ['rank', 'natural', undef];
        my ($status, $body) = $post->(pivot('instant', top => {limit => 1, measure => 'n', order => undef}));
        is $status, 200;
        is_deeply $body->{data}{rows}, [['A', 2, 2]], 'null retains rank default';
    };
    $dbh->disconnect;
}

subtest 'SQLite temporal pivots' => sub {
    plan skip_all => 'DBD::SQLite required' unless eval { require DBD::SQLite; 1 };
    exercise('sqlite', DBI->connect('dbi:SQLite:dbname=:memory:', undef, undef,
        {RaiseError => 1, PrintError => 0}));
};
subtest 'PostgreSQL temporal pivots' => sub {
    my $url = $ENV{SELECTO_PERL_TEST_POSTGRES_URL};
    plan skip_all => 'owned PostgreSQL test URL not configured' unless $url;
    plan skip_all => 'DBD::Pg required' unless eval { require DBD::Pg; 1 };
    my $parsed = Mojo::URL->new($url);
    exercise('postgresql', DBI->connect('dbi:Pg:host=' . $parsed->host . ';port=' . $parsed->port . ';dbname=' . substr($parsed->path, 1),
        $parsed->username, $parsed->password, {RaiseError => 1, PrintError => 0}));
};
done_testing;
