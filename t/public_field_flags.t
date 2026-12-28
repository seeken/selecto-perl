use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use JSON::PP ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::API::EngineHandler ();

# selectable: false keeps a field out of the output of a public query, and
# filterable: false out of the filters of a public write.
my $NO = JSON::PP::false;
my $YES = JSON::PP::true;
my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', undef, undef, {RaiseError => 1, PrintError => 0});
$dbh->do('CREATE TABLE staff (id integer primary key, name text, team_id integer, pay integer, note text)');
$dbh->do('CREATE TABLE teams (id integer primary key, budget integer)');
$dbh->do('CREATE TABLE badges (id integer primary key, staff_id integer, code text)');
$dbh->do(q{INSERT INTO staff VALUES (1, 'Ann', 1, 500, 'a'), (2, 'Bo', 1, 700, 'b')});
$dbh->do('INSERT INTO teams VALUES (1, 9000)');
$dbh->do(q{INSERT INTO badges VALUES (1, 1, 'X1')});

sub raw {
    return {
        schema_version => 3,
        name => 'Staff',
        source => {
            source_table => 'staff',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id name team_id pay note)],
            columns => {
                id => {
                    type => 'integer',
                },
                name => {
                    type => 'string',
                },
                team_id => {
                    type => 'integer',
                },
                pay => {
                    type => 'integer',
                    selectable => $NO,
                    filterable => $NO,
                },
                note => {
                    type => 'string',
                    write => ['update'],
                },
            },
            associations => {
                team => {
                    to => 'teams',
                    on => { team_id => 'id' },
                    join => 'left',
                    cardinality => 'one',
                },
                badges => {
                    to => 'badges',
                    on => { id => 'staff_id' },
                    join => 'left',
                    cardinality => 'many',
                },
            },
        },
        schemas => {
            teams => {
                source_table => 'teams',
                rows => 'shared',
                primary_key => 'id',
                field_order => [qw(id budget)],
                columns => {
                    id => {
                        type => 'integer',
                    },
                    budget => {
                        type => 'integer',
                        selectable => $NO,
                    },
                },
            },
            badges => {
                source_table => 'badges',
                rows => 'shared',
                primary_key => 'id',
                field_order => [qw(id staff_id code)],
                columns => {
                    id => {
                        type => 'integer',
                    },
                    staff_id => {
                        type => 'integer',
                    },
                    code => {
                        type => 'string',
                        selectable => $NO,
                    },
                },
            },
        },
        writes => {update => {}, delete => {}},
        @_,
    };
}
sub engine { return Selecto::Engine->new(domain => Selecto::Domain->parse(raw(@_)), adapter => Selecto->adapter('sqlite', dbh => $dbh)) }
sub code_of { my ($code) = @_; return 'ok' if eval { $code->(); 1 }; return blessed($@) && $@->can('code') ? $@->code : "$@" }
my $engine  = engine();
my $handler = Selecto::API::EngineHandler->new(aggregate_selections => 1, filter_groups => 1);

my %selects = (
    'a field'             => {select => ['id', 'pay']},
    'an alias'            => {select => [{field => 'pay', alias => 'p'}]},
    'a related field'     => {select => ['id', 'team.budget']},
    'a collection'        => {select => ['id', ['badges.id', 'badges.code']]},
    'a group'             => {select => ['pay'], group_by => ['pay']},
);
is code_of(sub { $handler->query($engine, $selects{$_}) }), 'invalid_field', "$_ is refused" for sort keys %selects;
ok !eval { Selecto::Domain->parse(raw(query_library => {projections => {pay => {fields => [qw(id pay)]}}, views => {pay => {projection => 'pay'}}})); 1 },
    'a projection naming a non-selectable field is refused at parse time';
is $@->details->{reason}, 'field_not_selectable', 'with field_not_selectable';
is code_of(sub { $handler->resource($engine, {id => 1, fields => ['pay']}) }), 'invalid_field', 'a field of a resource is refused';
my %aggregates = (count => 2, min => 500, max => 700, sum => 1200, avg => 600);
is $handler->query($engine, {select => [{aggregate => $_, field => 'pay', alias => 'n'}]})->{rows}[0][0] + 0, $aggregates{$_},
    "$_ of the field is allowed" for sort keys %aggregates;
is_deeply $handler->query($engine, {select => ['id'], order_by => [{field => 'pay', direction => 'desc'}]})->{rows}, [[2], [1]],
    'the field may still order the rows';
is code_of(sub { $engine->all($engine->query->select('id', 'pay')) }), 'invalid_query', 'the strict core refuses non-selectable fields for host reads too';
ok !eval { Selecto::Domain->parse(raw(required_selected => ['pay'])); 1 },
    'required_selected naming a non-selectable field is refused at parse time';
is $@->details->{reason}, 'field_not_selectable', 'with field_not_selectable';

my $write = sub { my ($filters, %more) = @_;
    return $handler->write($engine, {operation => 'update', assignments => {note => 'z'}, filters => $filters, expected_count => 1, %more}) };
is code_of(sub { $write->([{field => 'id', op => 'eq', value => 1}, {field => 'pay', op => 'gt', value => 100}]) }), 'invalid_field',
    'a filter of an update is refused';
is code_of(sub { $handler->write($engine, {operation => 'delete', filters => [{field => 'pay', op => 'gt', value => 100}], expected_count => 2}) }),
    'invalid_field', 'a filter of a delete is refused';
is code_of(sub { $write->([{field => 'pay', op => 'is_null'}]) }), 'invalid_field', 'a null test too';
is_deeply $dbh->selectall_arrayref('SELECT id, note FROM staff ORDER BY id'), [[1, 'a'], [2, 'b']], 'nothing was written';
is code_of(sub { $write->([{field => 'id', op => 'eq', value => 1}]) }), 'ok', 'another filter writes as before';

done_testing;
