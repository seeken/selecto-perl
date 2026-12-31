use 5.034;
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use TestSelecto;
use Selecto;
use Selecto::Domain;
use Selecto::DuckDB;
use Selecto::Engine;
use Selecto::Expression;
use Selecto::Query;

# A range on a tenant column binds its value only where the statement reads it.
my $E = 'Selecto::Expression';

sub domain {
    my ($type) = @_;
    return Selecto::Domain->parse({
        schema_version => 3,
        name => 'Ranges',
        tenants => 'all', # The range spans several tenants in this read-only report.
        source => {
            source_table => 'selecto_duck_range',
            primary_key => 'id',
            field_order => [qw(id tenant_id note)],
            columns => {
                id => {
                    type => 'integer',
                },
                tenant_id => {
                    type => $type,
                },
                note => {
                    type => 'string',
                },
            },
            rows => { tenant => 'tenant_id' },
        },
    });
}
my $query = Selecto::Query->new->select($E->field('id'))->order_by($E->field('id'));
my @ranges = (
    [gt      => sub { $E->gt('tenant_id', 10) }, '11,12'],
    [gte     => sub { $E->gte('tenant_id', 11) }, '11,12'],
    [lt      => sub { $E->lt('tenant_id', 11) }, '10'],
    [lte     => sub { $E->lte('tenant_id', 11) }, '10,11'],
    [between => sub { $E->between('tenant_id', 11, 12) }, '11,12'],
);

subtest 'every bound value has its placeholder' => sub {
    for my $type (qw(integer bigint string decimal date)) {
        for my $range (@ranges) {
            my $statement = Selecto::DuckDB->new(dbh => TestSelecto::DBH->new)->compile(
                domain($type)->with_required_predicate($range->[1]->()),
                $query->where($E->eq('note', 'n')));
            my %used = map { $_ => 1 } $statement->sql =~ /\$(\d+)/g;
            is_deeply [sort { $a <=> $b } keys %used], [1 .. @{ $statement->params }],
                "$type $range->[0]";
        }
    }
};

subtest 'rows' => sub {
    plan skip_all => 'DBD::DuckDB is not installed' unless eval { require DBD::DuckDB; 1 };
    my $dbh = DBI->connect('dbi:DuckDB:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    $dbh->do('CREATE TABLE selecto_duck_range (id INTEGER, tenant_id INTEGER, note VARCHAR)');
    $dbh->do("INSERT INTO selecto_duck_range VALUES ($_, $_, 'n')") for 10, 11, 12;
    for my $range (@ranges) {
        my $rows = eval {
            Selecto::Engine->new(domain => domain('integer')->with_required_predicate($range->[1]->()),
                adapter => Selecto::DuckDB->new(dbh => $dbh))
              ->execute($query->where($E->eq('note', 'n')))->{rows};
        };
        is $rows ? join(',', map { $_->[0] } @$rows) : "refused: $@", $range->[2], $range->[0];

        # The same range as a caller's own filter, compiled once and then reused.
        my $engine = Selecto::Engine->new(domain => domain('integer'), adapter => Selecto::DuckDB->new(dbh => $dbh));
        for my $time (1, 2) {
            my $read = eval { $engine->execute($query->where($range->[1]->()))->{rows} };
            is $read ? join(',', map { $_->[0] } @$read) : "refused: $@", $range->[2], "$range->[0], caller, $time";
        }
    }
    my $matched = eval {
        Selecto::Engine->new(domain => domain('integer')->with_required_predicate($E->starts_with('tenant_id', '1')),
            adapter => Selecto::DuckDB->new(dbh => $dbh))->execute($query);
        1;
    };
    ok !$matched, 'a prefix on an integer tenant is refused';
    is $@->code, 'query_rule_not_evaluable', 'with its own code';
};

done_testing;
