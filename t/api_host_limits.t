use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use JSON::PP ();
use Selecto ();
use Selecto::API::EngineHandler ();
use Selecto::API::Explorer ();
use Selecto::API::Spa ();
use Selecto::Domain ();
use Selecto::Engine ();
use Selecto::Expression ();

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

# An answer shows what the caller sent and what the domain publishes. It never shows a
# condition, a column or a value of the host's own limits.

my ($limit, $tenant) = ('secret-7781', 77810077);
my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
$dbh->do($_) for (
    'CREATE TABLE items (id INTEGER PRIMARY KEY, tenant_id INTEGER, vault TEXT, title TEXT)',
    "INSERT INTO items VALUES (1, $tenant, '$limit', 'Pen'), (2, 8, '$limit', 'Cup'), (3, $tenant, 'other', 'Hat')",
);
my $true = JSON::PP::true();
my $domain = Selecto::Domain->parse({
    schema_version => 3,
    name => 'Items',
    source => {
        source_table => 'items',
        primary_key => 'id',
        rows => { tenant => 'tenant_id' },
        field_order => [qw(id tenant_id vault title)],
        columns => {
            id => {
                type => 'integer',
            },
            tenant_id => {
                type => 'integer',
                hidden => JSON::PP::true,
            },
            vault => {
                type => 'string',
                hidden => JSON::PP::true,
            },
            title => {
                type => 'string',
                write => ['update'],
            },
        },
    },
    writes => {
        update => {
            returning => 'all',
        },
    },
})->with_required_predicate(Selecto::Expression->eq(vault => $limit));
my $engine = Selecto::Engine->new(domain => $domain, adapter => Selecto->adapter(sqlite => (dbh => $dbh)),
    scope => {tenant => $tenant});

my $json = JSON::PP->new->canonical->allow_blessed->convert_blessed->allow_nonref;
sub private {
    my ($name, $answer) = @_;
    my $text = ref($answer) ? $json->encode($answer) : $answer;
    unlike $text, qr/\Q$limit\E|vault|$tenant/, "$name shows no limit of the host";
}

my $explorer = Selecto::API::Explorer->new(id => 'items', publication => 'test', clock => '2026-12-01T00:00:00Z');
private(features => $explorer->features($engine));
my $filters = [{field => 'title', op => 'eq', value => 'Pen'}];
my $prepared = $explorer->prepare($engine, {format => 'selecto.explorer-query', format_version => 1,
    query => {select => [qw(id title)], filters => $filters}});
is_deeply $prepared->{normalized_request}{query}{filters}, $filters, 'the normalized query has the filters of the caller';
private('the normalized query' => $prepared->{normalized_request});
my $rows = $explorer->execute_prepared($prepared)->{body};
like $rows, qr/Pen/, 'the row is read';
private('the Explorer' => $rows);

my $handler = Selecto::API::EngineHandler->new;
my $answer = $handler->query($engine, {select => [qw(id title)]});
like $json->encode($answer), qr/Pen/, 'the row is read';
private('the query route' => $answer);

sub update { return {operation => 'update', assignments => {title => 'Ink'}, returning => [qw(id title)],
    filters => [{field => 'id', op => 'eq', value => $_[0]}]} }
private('the write route' => $handler->write($engine, update(1)));
my $refused = eval { $handler->write($engine, update(3)); undef } // $@;
ok $refused, 'a row outside of the limit is not written';
private('the refusal' => ref($refused) && $refused->can('message')
    ? {code => $refused->code, message => $refused->message, details => $refused->details} : "$refused");

my @operators = qw(equals not_equals);
my %field = (selectable => $true, sortable => $true, groupable => $true, filterOperators => [@operators]);
my $spa = Selecto::API::Spa->new(domains => [{engine => $engine, descriptor => {
    schema => 'selecto.spa.domain-descriptor/v1', schemaVersion => 1, id => 'items', name => 'Items',
    source => 'items', primaryKey => 'id',
    fields => [{id => 'source.id', label => 'Id', type => 'integer', %field},
        {id => 'source.title', label => 'Title', type => 'text', %field}],
}}]);
private('the descriptor' => $spa->descriptor('items'));
my $page = $spa->request({method => 'POST', path => '/api/selecto/query', body => {schema => 'selecto.spa.query-request/v1', domainId => 'items', view => 'detail',
    state => {selected => ['source.id', 'source.title']},
    filters => {conjunction => 'and', items => [{field => 'source.title', operator => 'equals', value => 'Ink'}]},
    page => {number => 1, size => 30}}})->{json};
like $json->encode($page), qr/Ink/, 'the row is read';
private('the query of the single-page application' => $page);

done_testing;
