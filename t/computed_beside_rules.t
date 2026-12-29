use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use Scalar::Util qw(blessed);
use lib 't/lib';
use TestDatabases ();
use Selecto;
use Selecto::Write ();

# A data rule judges the stored row. A computed column is no part of that row: beside
# a rule it changes nothing, and a rule that reads it cannot be judged.
my $true     = JSON::PP::true;
my %computed = (
    count => {type => 'integer', computed => {kind => 'association_aggregate', association => 'lines',
            function => 'count', field => 'id'}},
    expression => {type => 'integer', computed => {kind => 'expression', expression => [field => 'size']}},
    condition  => {type => 'boolean', computed => {kind => 'predicate', expression => ['eq', 'size', 1]}},
);

sub document {
    my ($kind, $condition) = @_;
    my %columns = (
        id        => { type => 'integer', write => ['insert'] },
        tenant_id => { type => 'integer' },
        kind      => { type => 'string',  write => [ 'insert', 'update' ] },
        name      => { type => 'string',  write => [ 'insert', 'update' ] },
        size      => { type => 'integer', write => ['insert'] },
        ($kind ? (calc => $computed{$kind}) : ()),
    );
    return {
        schema_version => 3,
        name => 'orders',
        domain_version => '1',
        source => {
            source_table => 'cr_orders',
            rows => { tenant => 'tenant_id' },
            primary_key => 'id',
            field_order => [sort keys %columns],
            columns => \%columns,
            associations => {
                lines => {
                    to => 'lines',
                    on => { id => 'order_id' },
                    join => 'left',
                    cardinality => 'many',
                },
            },
            rules => {schema => 'selecto.data_rules.v1', normalizers => {},
            definitions => {nonblank => {version => 1, test => {op => 'text.nonblank'}}},
            bindings    => {name => {subject => {scope => 'candidate', path => ['name']},
                    rule => {id => 'nonblank', version => 1}, condition => $condition}}},
        },
        schemas => {
            lines => {
                source_table => 'cr_lines',
                rows => { tenant => 'tenant_id' },
                primary_key => 'id',
                field_order => [qw(id tenant_id order_id)],
                columns => {
                    map { ($_ => {type => 'integer'}) } qw(id tenant_id order_id),
                },
            },
        },
        writes => {
            insert => {},
            update => {},
        },
    };
}

for my $database (TestDatabases::names()) {
    subtest $database => sub {
        my $dbh = TestDatabases::connect_to($database);
        $dbh->do("DROP TABLE IF EXISTS $_") for qw(cr_lines cr_orders);
        $dbh->do('CREATE TABLE cr_orders (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, kind VARCHAR(20), name VARCHAR(20), size INTEGER)');
        $dbh->do('CREATE TABLE cr_lines (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, order_id INTEGER)');
        my $adapter = Selecto->adapter($database => (dbh => $dbh));
        my $answers = sub {
            my ($kind, $condition) = @_;
            my $engine = Selecto::Engine->new(domain => Selecto::Domain->parse(document($kind, $condition)),
                adapter => $adapter, write_context => {tenant_id => 7});
            my @answers;
            for my $operation (qw(update insert)) {
                for my $name (' ', 'w') {
                    $dbh->do("DELETE FROM $_") for qw(cr_lines cr_orders);
                    $dbh->do("INSERT INTO cr_orders VALUES (1, 7, 'a', 'n', 1)");
                    $dbh->do('INSERT INTO cr_lines VALUES (1, 7, 1)');
                    my $command = Selecto::Write::Command->new(relation => 'cr_orders', operation => $operation,
                        $operation eq 'update'
                        ? (assignments => {name => $name}, predicate => Selecto::Expression->eq(id => 1), expected_count => 1)
                        : (assignments => {id => 2, tenant_id => 7, kind => 'a', size => 1, name => $name}));
                    my $ok    = eval { $engine->execute_write($command); 1 };
                    my $error = $@;
                    my ($stored) = $dbh->selectrow_array('SELECT COUNT(*) FROM cr_orders WHERE name = ?', undef, $name);
                    push @answers, ($ok ? 'stored' : blessed($error) && $error->can('code') ? $error->code : "$error") . " $stored";
                }
            }
            return \@answers;
        };
        # DuckDB refuses these writes with a computed column and without one.
        my ($update, $insert) = $database eq 'duckdb'
            ? ('write_capability_missing 0', 'query_rule_not_evaluable 0') : ('stored 1') x 2;
        my $kind_is_a = {op => 'path.test', path => ['kind'], test => {op => 'value.eq', value => 'a'}};
        for my $kind (undef, sort keys %computed) {
            my $label = $kind // 'no computed column';
            is_deeply($answers->($kind, $kind_is_a),
                ['data_rule_failed 0', $update, 'data_rule_failed 0', $insert], "beside: $label");
            next unless $kind;
            my $value = $kind eq 'condition' ? $true : 1;
            ok( !eval { Selecto::Domain->parse(document($kind, {op => 'path.test', path => ['calc'], test => {op => 'value.eq', value => $value}})); 1 },
                "the rule reads: $label refused at load" );
            is( blessed($@) && $@->can('code') ? $@->code : "$@", 'invalid_domain', "the rule reads: $label code" );
        }
        $dbh->disconnect;
    };
}

done_testing;
