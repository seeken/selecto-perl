use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Scalar::Util qw(blessed);
use lib 't/lib';
use Selecto;
use Selecto::BoundedQuery ();
use Selecto::Domain ();
use Selecto::Engine ();
use Selecto::Expression;
use TestPostgreSQL ();
use TestSelecto;

# A JSON, map or array column of a child is the value itself in a collection,
# also on a database that keeps it as text.
my $E = 'Selecto::Expression';
my %TYPES = (
    doc   => { type => 'json' },
    docb  => { type => 'json' },
    attrs => { type => 'json' },
    obj   => { type => 'json' },
    tags  => { type => 'array', items => 'string' },
    codes => { type => 'array', items => 'string' },
);
my @FIELDS = sort keys %TYPES;
my $domain = Selecto::Domain->parse({
    schema_version => 3,
    name => 'Parents',
    source => {
        source_table => 'sm_parents',
        rows => 'shared',
        primary_key => 'id',
        field_order => ['id'],
        columns => {
            id => {
                type => 'integer',
            },
        },
        associations => {
            children => {
                to => 'children',
                on => { id => 'parent_id' },
                join => 'left',
                cardinality => 'many',
            },
        },
    },
    schemas => {
        children => {
            source_table => 'sm_children',
            rows => 'shared',
            primary_key => 'id',
            field_order => ['id', 'parent_id', 'label', @FIELDS],
            columns => {
                (map { ($_ => {type => 'integer'}) } qw(id parent_id)),
                label => {
                    type => 'string',
                },
                map { ($_ => $TYPES{$_}) } @FIELDS,
            },
        },
    },
});

my @backends = ([sqlite => sub {
    return DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
}, 'TEXT']) x !!eval { require DBD::SQLite; 1 };
push @backends, [postgresql => sub { TestPostgreSQL->connect }, undef] if TestPostgreSQL->configured;

my $object = {a => [1, {b => undef}], t => 'x'};
my %want = (doc => $object, docb => $object, attrs => $object, obj => $object, tags => ['x', 'y'], codes => ['x', 'y']);
for my $backend (@backends) {
    my ($name, $connect, $text) = @$backend;
    subtest $name => sub {
        my $dbh = $connect->();
        $dbh->do('CREATE TEMPORARY TABLE sm_parents (id integer PRIMARY KEY)');
        $dbh->do('INSERT INTO sm_parents VALUES (1), (2)');
        $dbh->do('CREATE TEMPORARY TABLE sm_children (id integer PRIMARY KEY, parent_id integer, label text, '
            . join(', ', map { "$_ " . ($text // ($_ eq 'doc' ? 'json' : /tags|codes/ ? 'text[]' : 'jsonb')) } @FIELDS) . ')');
        my $json = '{"a":[1,{"b":null}],"t":"x"}';
        my $list = $text ? '["x","y"]' : '{x,y}';
        my $insert = "INSERT INTO sm_children (id, parent_id, label, " . join(', ', @FIELDS) . ') VALUES (?, 1, ?, ' . join(', ', ('?') x @FIELDS) . ')';
        $dbh->do($insert, undef, 10, '{"not":"read"}', map { /tags|codes/ ? $list : $json } @FIELDS);
        $dbh->do($insert, undef, 11, 'null', (undef) x @FIELDS);
        my $engine = Selecto::Engine->new(domain => $domain, adapter => Selecto->adapter($name => (dbh => $dbh)));
        my $where = $E->eq(id => 1);
        my $cell = sub { $engine->all($engine->query->select($_[0]->as('c'))->where($where))->{rows}[0][0] };

        my @records = ({label => '{"not":"read"}', %want}, {label => 'null', map { ($_ => undef) } @FIELDS});
        my $collection = $E->related_collection('children', ['label', @FIELDS], order_by => [[id => 'asc']]);
        is_deeply $cell->($collection), \@records, 'a collection';
        is_deeply $cell->($E->related_collection('children', ['label', @FIELDS], order_by => [[id => 'asc']], limit => 1)),
            [$records[0]], 'a limited one';
        is_deeply $cell->($E->related_rows('children', ['label', @FIELDS], order_by => [[id => 'asc']])), \@records, 'related rows';
        is_deeply $cell->($E->related_values('children', $_, order_by => [[id => 'asc']])), [$want{$_}, undef], "the values of $_" for @FIELDS;
        for ([], [collection_json_budget => 65536]) {
            my $bounded = Selecto::BoundedQuery->all($engine, $engine->query->select($collection->as('c'))->where($where), max_rows => 5, @$_);
            is_deeply $bounded->{rows}[0][0], \@records, 'a bounded read' . (@$_ ? ' with a byte budget' : '');
        }
        my $strings = $cell->($E->related_collection('children', [{key => 'tags', expression => $E->field('children.tags'), stringify => 1}],
            order_by => [[id => 'asc']]));
        is $strings->[0]{tags}, $list, 'a stringified member stays the text';

        return unless $text;
        for my $field (@FIELDS) {
            $dbh->do("UPDATE sm_children SET $field = 'plain words' WHERE id = 11");
            my $error = eval { $cell->($E->related_collection('children', [$field])); 1 } ? undef : $@;
            is((blessed($error) && $error->isa('Selecto::Error') ? $error->code : $error // 'none'), 'query_error', "$field: text that is not JSON fails the read");
            $dbh->do("UPDATE sm_children SET $field = NULL WHERE id = 11");
        }
    };
}

# DuckDB has no ordered collection. A column may be text, or have a type.
subtest duckdb => sub {
    plan skip_all => 'DBD::DuckDB is not installed' unless eval { require DBD::DuckDB; 1 };
    my %own = (doc => 'JSON', docb => 'JSON', attrs => 'STRUCT(a INTEGER[], t VARCHAR)', obj => 'MAP(VARCHAR, INTEGER)', tags => 'VARCHAR[]', codes => 'JSON[]');
    my %value = (doc => q{'{"a":[1,{"b":null}],"t":"x"}'}, docb => q{'{"a":[1,{"b":null}],"t":"x"}'}, attrs => q{{'a': [1, 2], 't': 'x'}},
        obj => q{MAP {'k': 1}}, tags => q{['x', '["y"]']}, codes => q{['{"a":1}']});
    my %own_want = (doc => $object, docb => $object, attrs => {a => [1, 2], t => 'x'}, obj => {k => 1}, tags => ['x', '["y"]'], codes => [{a => 1}]);
    for my $text (1, 0) {
        my $dbh = DBI->connect('dbi:DuckDB:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
        $dbh->do($_) for 'CREATE TABLE sm_parents (id integer)', 'INSERT INTO sm_parents VALUES (1), (2)',
            'CREATE TABLE sm_children (id integer, parent_id integer, label text, ' . join(', ', map { "$_ " . ($text ? 'VARCHAR' : $own{$_}) } @FIELDS) . ')',
            q{INSERT INTO sm_children VALUES (10, 1, '{"not":"read"}', } . join(', ', map { !$text ? $value{$_} : /tags|codes/ ? q{'["x","y"]'} : q{'{"a":[1,{"b":null}],"t":"x"}'} } @FIELDS) . ')',
            q{INSERT INTO sm_children VALUES (11, 2, 'null', } . join(', ', ('NULL') x @FIELDS) . ')';
        my $engine = Selecto::Engine->new(domain => $domain, adapter => Selecto->adapter(duckdb => (dbh => $dbh)));
        my $cell = sub { $engine->all($engine->query->select($_[0]->as('c'))->where($E->eq(id => $_[1])))->{rows}[0][0] };
        my $kept = $text ? 'as text' : 'in its own type';
        my %expected = $text ? %want : %own_want;
        is_deeply $cell->($E->related_collection('children', ['label', @FIELDS]), 1), [{label => '{"not":"read"}', %expected}], "a collection of values kept $kept";
        is_deeply $cell->($E->related_collection('children', ['label', @FIELDS]), 2), [{label => 'null', map { ($_ => undef) } @FIELDS}], "of nulls kept $kept";
        next unless $text;
        for my $field (@FIELDS) {
            $dbh->do("UPDATE sm_children SET $field = 'plain words' WHERE id = 11");
            my $error = eval { $cell->($E->related_collection('children', [$field]), 2); 1 } ? undef : $@;
            is((blessed($error) && $error->isa('Selecto::Error') ? $error->code : $error // 'none'), 'query_error', "$field: text that is not JSON fails the read");
            $dbh->do("UPDATE sm_children SET $field = NULL WHERE id = 11");
        }
    }
};

subtest 'compiled SQL' => sub {
    my $sql = sub {
        my ($name, @fields) = @_;
        my $adapter = Selecto->adapter($name => (dbh => TestSelecto::DBH->new));
        return $adapter->compile($domain, Selecto::Query->new->select($E->related_collection('children', [@fields])->as('c')))->sql;
    };
    for my $field (@FIELDS) {
        like $sql->(mariadb => $field), qr/'$field', JSON_EXTRACT\([^()]*`$field`, '\$'\)/, "mariadb: $field is read as JSON";
        unlike $sql->($_ => $field), qr/JSON_EXTRACT/, "$_: $field is a value already" for qw(mysql postgresql);
    }
    unlike $sql->(mariadb => 'label'), qr/JSON_EXTRACT/, 'mariadb: a string is not';
};
done_testing;
