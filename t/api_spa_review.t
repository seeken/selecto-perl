use 5.034;
use strict;
use warnings;
use utf8;
use Test::More;
use DBI ();
use JSON::PP ();
use Storable qw(dclone);
use Encode qw(decode_utf8);
use Selecto ();
use Selecto::Domain ();
use Selecto::Engine ();
use Selecto::API::Spa ();
my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, sqlite_unicode => 1});
$dbh->do('CREATE TABLE samples (id INTEGER PRIMARY KEY, label TEXT)');
$dbh->do('INSERT INTO samples VALUES (?, ?)', undef, $_, "row $_") for 1 .. 6;
my $domain = Selecto::Domain->parse({
    schema_version => 3,
    name => 'Samples',
    source => {
        source_table => 'samples',
        rows => 'shared',
        primary_key => 'id',
        field_order => [qw(id label)],
        columns => {
            id => {
                type => 'integer',
            },
            label => {
                type => 'string',
            },
        },
    },
});
my $engine = Selecto::Engine->new(domain => $domain, adapter => Selecto->adapter(sqlite => (dbh => $dbh)));
my $descriptor = {schema => 'selecto.spa.domain-descriptor/v1', id => 'samples', capabilities => [qw(detail export)], fields => [
    {id => 'source.id', label => 'Id', type => 'integer', filterable => JSON::PP::false},
    {id => 'source.label', label => 'Label', type => 'text', filterOperators => ['equals']}]};
sub api { Selecto::API::Spa->new(domains => [{engine => $engine, descriptor => $descriptor}], @_) }
my $spa = api();
my $q = {schema => 'selecto.spa.query-request/v1', domainId => 'samples', view => 'detail', state => {selected => ['source.label']}};
sub export_result { my ($s, $format, $body) = @_; $s->request({method => 'POST', path => "/api/selecto/exports/$format", body => $body // $q}) }
subtest '5 byte and materialized cell bounds stop export consumption' => sub {
    my $s = api(max_export_bytes => 80, limits => {page_size => 1});
    $dbh->do('UPDATE samples SET label=?', undef, 'x' x 100);
    my $queries = 0;
    my $native = \&Selecto::API::Spa::query;
    {
        no warnings 'redefine';
        local *Selecto::API::Spa::query = sub { ++$queries; $native->(@_) };
        is export_result($s, 'csv')->{status}, 422, 'wide export refused';
    }
    is $queries, 1, 'byte overflow halts before another page';
    $dbh->do('UPDATE samples SET label=? WHERE id=?', undef, "row $_", $_) for 1 .. 6;
    for my $name (qw(max_export_rows max_export_bytes)) {
        ok !eval { api($name => 0); 1 }, "$name constructor rejects zero";
        ok !eval { api($name => undef); 1 }, "$name constructor rejects explicit null";
        ok !eval { $s->$name(-1); 1 }, "$name setter rejects negative";
    }
    $dbh->do('CREATE TABLE containers (id INTEGER PRIMARY KEY)');
    $dbh->do('CREATE TABLE pieces (id INTEGER PRIMARY KEY, container_id INTEGER, label TEXT)');
    $dbh->do('CREATE INDEX pieces_owner ON pieces(container_id)');
    $dbh->begin_work;
    my $parent = $dbh->prepare('INSERT INTO containers VALUES (?)');
    my $child = $dbh->prepare('INSERT INTO pieces VALUES (?, ?, ?)');
    for my $id (1 .. 1000) {
        $parent->execute($id);
        $child->execute(($id - 1) * 100 + $_, $id, 'piece') for 1 .. 100;
    }
    $dbh->commit;
    my $d = Selecto::Domain->parse({
        schema_version => 3,
        name => 'Containers',
        source => {
            source_table => 'containers',
            rows => 'shared',
            primary_key => 'id',
            field_order => ['id'],
            columns => {
                id => {
                    type => 'integer',
                },
            },
            associations => {
                pieces => {
                    to => 'pieces',
                    on => { id => 'container_id' },
                    join => 'left',
                    cardinality => 'many',
                },
            },
        },
        schemas => {
            pieces => {
                source_table => 'pieces',
                rows => 'shared',
                primary_key => 'id',
                field_order => [qw(id container_id label)],
                columns => {
                    id => {
                        type => 'integer',
                    },
                    container_id => {
                        type => 'integer',
                    },
                    label => {
                        type => 'string',
                    },
                },
            },
        },
    });
    my $e = Selecto::Engine->new(domain => $d, adapter => Selecto->adapter(sqlite => (dbh => $dbh)));
    my $a = Selecto::API::Spa->new(limits => {page_size => 100}, domains => [{engine => $e, descriptor => {schema => 'selecto.spa.domain-descriptor/v1', id => 'samples', capabilities => [qw(detail export)],
        fields => [{id => 'source.id', type => 'integer', label => 'Id'}, {id => 'pieces.label', type => 'text', label => 'Piece'}]}}]);
    my $r = export_result($a, 'json', {%$q, state => {selected => ['source.id', 'pieces.label']}});
    is $r->{status}, 422, '1000 roots with 100 children each exceed materialized scalar cell cap';
    is $r->{json}{error}{code}, 'export_limit_exceeded', 'nested cell budget has canonical refusal';

};
subtest '6 and 12 canonical delimited cells and export names' => sub {
    my @values = ("\tcalc", "\rfoo", "\nfoo", ' =1', 'Café', 'plain');
    $dbh->do('UPDATE samples SET label=? WHERE id=?', undef, $values[$_-1], $_) for 1 .. 6;
    my $r = export_result($spa, 'csv');
    is $r->{headers}{'Content-Disposition'}, 'attachment; filename="samples-export.csv"', 'reference filename';
    is decode_utf8($r->{body}), "Label\r\n\"'\tcalc\"\r\n\"'\rfoo\"\r\n\"'\nfoo\"\r\n' =1\r\n\"Café\"\r\nplain\r\n", 'formula guard and minimal canonical quoting';
    my $repeated = dclone($q);
    $repeated->{state}{columns} = [{field => 'source.label'}, {field => 'source.label'}];
    like export_result($spa, 'csv', $repeated)->{body}, qr/\ALabel,Label \(2\)\r\n/, 'CSV labels deduplicate';
    like export_result($spa, 'tsv', $repeated)->{body}, qr/\ALabel\tLabel \(2\)\r\n/, 'TSV labels deduplicate';
    is export_result(api(max_export_bytes => 1000), 'xlsx')->{status}, 422, 'XLSX refuses during bounded output copy';
};
subtest '9 refresh validates without reads and injects internal PK outside client filters' => sub {
    my $s = api(limits => {selected => 1, columns => 1, filter_rules => 1, filter_depth => 1, group_by => 1, aggregates => 1, in_values => 1, page_size => 1});
    my $query = dclone($q);
    $query->{page} = {number => 1, size => 1};
    $query->{state}{columns} = [{field => 'source.label'}];
    $query->{filters} = {conjunction => 'and', items => [{conjunction => 'and', items => [{field => 'source.label', operator => 'equals', value => 'plain'}]}]};
    is $s->request({method => 'POST', path => '/api/selecto/query', body => $query})->{status}, 200, 'original is valid at limits';
    my $reads = 0;
    my $native = \&Selecto::Engine::all;
    my $r;
    {
        no warnings 'redefine';
        local *Selecto::Engine::all = sub { ++$reads; $native->(@_) };
        $r = $s->request({method => 'POST', path => '/api/selecto/rows/refresh', body => {schema => 'selecto.spa.row-refresh-request/v1', query => $query, rowIds => [5, 6]}});
    }
    is $r->{status}, 200, 'valid query refreshes at every limit, PK non-filterable' or diag explain $r;
    is $reads, 4, 'two scoped result queries, no initial validation SQL';
    is $r->{json}{rows}[0]{'source.id'}, 6, 'identity added internally';
    $query->{state}{selected} = [qw(source.id source.label)];
    is $s->request({method => 'POST', path => '/api/selecto/rows/refresh', body => {schema => 'selecto.spa.row-refresh-request/v1', query => $query, rowIds => [5, 6]}})->{status}, 422, 'internal allowance cannot repair invalid client selection';
};
subtest '12 misconfiguration and export authorization' => sub {
    my $s = Selecto::API::Spa->new(domains => [{descriptor => $descriptor, domain => $domain, engine => sub { undef }}]);
    my $r = $s->request({method => 'POST', path => '/api/selecto/query', body => $q});
    is $r->{status}, 500, 'invalid host is server failure';
    is $r->{json}{error}{code}, 'execution_error', 'static error envelope';
    $s = Selecto::API::Spa->new(domains => [{descriptor => $descriptor, engine => $engine, export_authorizer => sub { 0 }}]);
    is export_result($s, 'csv')->{json}{error}{code}, 'export_not_allowed', 'canonical export denial';
};
subtest '13 limits remain valid and cannot desynchronize compiled handler' => sub {
    my $s = api();
    ok !eval { $s->limits({selected => 0}); 1 }, 'invalid mutation refused';
    ok !eval { $s->limits({selected => 1}); 1 }, 'post-construction limits replacement refused';
    my $copy = $s->limits;
    $copy->{selected} = 0;
    is $s->limits->{selected}, 5, 'returned limits are defensive copy';
};
done_testing;
