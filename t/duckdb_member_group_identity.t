use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Engine;
use Selecto::Domain;
use Selecto::Expression;

# DuckDB: derived tables joined to their root by a text identity key (the
# tenant, or a column the host's required predicate compares) group and
# correlate by bytes, as PostgreSQL does, under a NOCASE column or
# default_collation 'nocase': rows of 'T1' are never merged into the root's
# 't1' group or correlated with it.
my $x = 'Selecto::Expression';
plan skip_all => 'DBD::DuckDB is not installed' unless eval { require DBD::DuckDB; 1 };
my @backends = (['duckdb', sub { DBI->connect('dbi:DuckDB:dbname=:memory:','','',{RaiseError=>1,PrintError=>0,AutoCommit=>1}) }, 'VARCHAR COLLATE NOCASE'],
  ['duckdb-defaultnocase', sub { my $d = DBI->connect('dbi:DuckDB:dbname=:memory:','','',{RaiseError=>1,PrintError=>0,AutoCommit=>1}); $d->do("SET default_collation='nocase'"); $d }, 'VARCHAR'],
  ['duckdb-plain', sub { DBI->connect('dbi:DuckDB:dbname=:memory:','','',{RaiseError=>1,PrintError=>0,AutoCommit=>1}) }, 'VARCHAR']);

sub relation {
    my ($table, %columns) = @_;
    return {
        source_table => $table,
        rows => 'shared',
        primary_key => 'id',
        field_order => [sort keys %columns],
        columns => {
            map { ($_ => {type => $columns{$_}}) } keys %columns,
        },
    };
}

for my $backend (@backends) {
    my ($label0, $connect, $ctype) = @$backend; my $name = 'duckdb';
    my $dbh = $connect->();
    $dbh->do("DROP TABLE IF EXISTS $_") for qw(selecto_mg_root selecto_mg_mem);
    $dbh->do('CREATE TABLE selecto_mg_root (id INT PRIMARY KEY, org_key VARCHAR)');
    $dbh->do("CREATE TABLE selecto_mg_mem (id INT PRIMARY KEY, parent_id INT NULL, org_key $ctype, amount INT)");
    $dbh->do(q{INSERT INTO selecto_mg_root VALUES (1, 't1')});
    my $insert = $dbh->prepare('INSERT INTO selecto_mg_mem VALUES (?, NULL, ?, ?)');
    $insert->execute(@$_) for [1, 't1', 1], [2, 'T1', 10], [3, 't1 ', 100], [4, "t\x{131}", 1000];
    for my $bound (['engine tenant', 1], ['required predicate', 0], ['ordinary join', 0]) {
        my ($label, $tenant) = @$bound;
        my $source = relation('selecto_mg_root', id => 'integer', org_key => 'string');
        $source->{rows} = {tenant => 'org_key'} if $tenant;
        my %schemas = (
            mem => relation('selecto_mg_mem', id => 'integer', parent_id => 'integer', org_key => 'string', amount => 'integer'),
            tree => {
                primary_key => 'id',
                columns => {id => {type => 'integer'}, parent_id => {type => 'integer'}, org_key => {type => 'string'}},
                query => {from => 'mem', select => [qw(id parent_id org_key)], where => [['is_null', 'parent_id']],
                    repeat => {on => {id => 'parent_id'}, select => [qw(id parent_id org_key)], max_depth => 10}},
            },
        );
        for my $name (qw(tot atot vtot)) {
            my $aliased = $name ne 'tot';
            my $value = ['field', 'org_key'];
            $value = ['coalesce', $value, ['literal', 'x']] if $name eq 'vtot';
            $schemas{$name} = {
                primary_key => 'org_key',
                columns => {org_key => {type => 'string'}, ($aliased ? (k => {type => 'string'}) : ()), total => {type => 'integer'}},
                query => {from => 'mem', group_by => ['org_key'], select => [
                    'org_key', ($aliased ? {as => 'k', value => $value} : ()),
                    {as => 'total', aggregate => 'sum', field => 'amount'},
                ]},
            };
        }
        for my $name (qw(tot atot vtot tree)) {
            $source->{associations}{$name} = {to => $name, join => 'left',
                on => {org_key => $name =~ /^[av]tot$/ ? 'k' : 'org_key'},
                cardinality => $name eq 'tree' ? 'many' : 'one'};
        }
        my $domain = Selecto::Domain->parse({
            schema_version => 3, name => 'MemberGroups', source => $source, schemas => \%schemas,
        });
        $domain = $domain->with_required_predicate($x->eq('org_key', 't1')) if $label eq 'required predicate';
        my $engine = Selecto::Engine->new(adapter => Selecto->adapter($name => (dbh => $dbh)), domain => $domain,
            ($tenant ? (scope => {tenant => 't1'}) : ()));
        my $values = sub {
            my ($member, $column) = @_;
            my $rows = eval { $engine->all($engine->query->select('id', "$member.$column"))->{rows} };
            return blessed($@) ? 'ERR ' . $@->code : defined($@) && $@ ne '' ? "died: $@" : join(',', sort map { $_->[1] // 'null' } @$rows);
        };
        if ($label eq 'ordinary join') {
            my $expected = $label0 eq 'duckdb-plain' ? '1' : '11';
            is($values->('tot', 'total'), $expected, "$label0: ordinary grouping keeps its collation");
            next;
        }
        is($values->('tot', 'total'), '1', "$label0 $label: a grouped CTE member sums only the exact key");
        is($values->('tot', 'org_key'), 't1', "$label0 $label: only the exact group key joins");
        is($values->('atot', 'total'), '1', "$label0 $label: an aliased joined key groups exactly");
        is($values->('vtot', 'total'), '1', "$label0 $label: a value expression over the joined key groups exactly");
        is($values->('tree', 'id'), '1', "$label0 $label: a recursive member joins only the exact key");
    }
    $dbh->do("DROP TABLE IF EXISTS $_") for qw(selecto_mg_root selecto_mg_mem);
}

done_testing;
