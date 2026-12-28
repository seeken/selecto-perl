use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Write ();

# A data rule holds for the row as it is stored, also when it reads a field that the
# write does not give. Here quantity > 0 holds while note is "open", which is the
# default of the database.
my $true = JSON::PP::true;

my @backends;
push @backends, [sqlite => 'Selecto::SQLite', sub {
    return DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
}] if eval { require DBI; require DBD::SQLite; 1 };
push @backends, [duckdb => 'Selecto::DuckDB', sub {
    return DBI->connect('dbi:DuckDB:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
}] if eval { require DBI; require DBD::DuckDB; 1 };
for my $spec ([postgresql => 'Selecto::PostgreSQL', 'SELECTO_PERL_TEST_POSTGRES_URL', 'DBD::Pg'],
    [mysql => 'Selecto::MySQL', 'SELECTO_PERL_TEST_MYSQL_URL', 'DBD::MariaDB'],
    [mariadb => 'Selecto::MariaDB', 'SELECTO_PERL_TEST_MARIADB_URL', 'DBD::MariaDB'])
{
    my ($kind, $adapter, $env, $driver) = @$spec;
    my $url = $ENV{$env};
    next unless defined($url) && length($url) && eval "require DBI; require $driver; require Selecto::Certification; 1";
    push @backends, [$kind, $adapter, sub {
        my ($dsn, $user, $password) = Selecto::Certification::_connection_parts($url, $kind);
        my $dbh = DBI->connect($dsn, $user, $password, {RaiseError => 1, PrintError => 0, AutoCommit => 1});
        $dbh->do($kind eq 'postgresql' ? 'SET client_min_messages TO warning' : q{SET time_zone = '+00:00'});
        return $dbh;
    }];
}
plan skip_all => 'no database driver is installed' unless @backends;

sub rules {
    my ($operation, $enforcement) = @_;
    return {schema => 'selecto.data_rules.v1', normalizers => {},
        definitions => {positive => {version => 1, test => {op => 'number.gt', bound => '0'}}},
        bindings => {positive => {subject => {scope => 'candidate', path => ['quantity']}, operations => [$operation],
            enforcement => $enforcement // 'required', rule => {id => 'positive', version => 1},
            condition => {op => 'path.test', path => ['note'], test => {op => 'value.eq', value => 'open'}}}}};
}
sub table_spec {
    my ($name, $extra, $rules, $associations) = @_;
    my %type = (id => 'integer', tenant_id => 'integer', quantity => 'integer', note => 'string', %$extra);
    return {
        source_table => $name,
        primary_key => 'id',
        rows => { tenant => 'tenant_id' },
        field_order => [sort keys %type],
        columns => {
            map {
                ($_ => {
                    type => $type{$_},
                    ($_ eq 'tenant_id' || $_ eq 'order_id' ? () : $_ eq 'id' ? (write => ['insert']) : (write => ['insert', 'update'])),
                })
            } keys %type,
        },
        ($rules ? (rules => $rules) : ()),
        ($associations ? (associations => $associations) : ()),
    };
}
sub document {
    my ($orders, $lines) = @_;
    return {
        schema_version => 3,
        name => 'sr_orders',
        source => table_spec('sr_orders', {}, $orders, {
            lines => {
                to => table_spec('sr_lines', {order_id => 'integer'}, $lines),
                on => { id => 'order_id' },
                join => 'left',
                cardinality => 'many',
                owned => $true,
                write => [qw(insert update delete)],
                left_out => 'delete',
            },
        }),
        writes => {
            insert => {},
            update => {},
            delete => {},
        },
    };
}
sub command {
    my ($operation, $table, $values, $id) = @_;
    return Selecto::Write::Command->new(operation => $operation, relation => $table, assignments => $values,
        (defined($id) ? (predicate => Selecto::Expression->eq('id', $id), expected_count => 1) : ()));
}
sub graph {
    my ($sync, @lines) = @_;
    return Selecto::Write::Graph->new(
        nodes => [{id => 'root', command => command('update', 'sr_orders', {note => 'open'}, 1)},
            map { {id => "line-$_", command => $lines[$_], bindings => [{from => 'root', key => 'id', field => 'order_id'}]} } 0 .. $#lines],
        ($sync ? (owned_sets => [{parent => 'root', relationship => 'lines',
            nodes => [map { "line-$_" } 0 .. $#lines], delete_missing => $true}]) : ()));
}
sub answer {
    my ($work) = @_;
    return 'ok' if eval { $work->(); 1 };
    return blessed($@) && $@->isa('Selecto::Error') ? $@->code : "unexpected: $@";
}

for my $backend (@backends) {
    my ($name, $class, $connect) = @$backend;
    subtest $name => sub {
        eval "require $class; 1" or die $@;
        my $dbh     = $connect->();
        my $adapter = $class->new(dbh => $dbh);
        my $columns = "tenant_id INTEGER, quantity INTEGER DEFAULT 5, note VARCHAR(20) DEFAULT 'open'";
        my $run = sub {
            my ($quantity, $orders, $lines, $write) = @_;
            $dbh->do("DROP TABLE IF EXISTS $_") for qw(sr_lines sr_orders);
            $dbh->do("CREATE TABLE sr_orders (id INTEGER PRIMARY KEY, $columns)");
            $dbh->do("CREATE TABLE sr_lines (id INTEGER PRIMARY KEY, order_id INTEGER, $columns)");
            $dbh->do("INSERT INTO sr_orders VALUES (1, 7, $quantity, 'open')");
            $dbh->do("INSERT INTO sr_lines VALUES (10, 1, 7, $quantity, 'open'), (20, 1, 8, -5, 'open')");
            my $engine = Selecto::Engine->new(domain => Selecto::Domain->parse(document($orders, $lines)),
                adapter => $adapter, write_context => {tenant_id => 7}, scope => {tenant => 7});
            my $answer = answer(sub { ref($write) eq 'Selecto::Write::Graph' ? $engine->execute_graph($write)
                : ref($write) eq 'Selecto::Write::Batch' ? $engine->execute_batch($write) : $engine->execute_write($write) });
            my $rows = join ' ', map { join '/', $_->[0], $_->[1], $_->[2] // 'null' }
                map { @{$dbh->selectall_arrayref("SELECT id, quantity, note FROM $_ ORDER BY id")} } qw(sr_orders sr_lines);
            return ($answer, $rows);
        };
        my $syncs = $name =~ /\A(?:sqlite|postgresql)\z/;
        my @new  = (id => 2, tenant_id => 7);
        my @line = (id => 11, tenant_id => 7);
        for my $case (
            ['an update', 5, 'orders', 'update', command('update', 'sr_orders', {quantity => -1}, 1)],
            ['a delete', -5, 'orders', 'delete', command('delete', 'sr_orders', {}, 1)],
            ['an insert without the condition\'s field', 5, 'orders', 'insert', command('insert', 'sr_orders', {@new, quantity => -1})],
            ['an insert without the rule\'s field', -5, 'orders', 'insert', command('insert', 'sr_orders', {@new, note => 'open'})],
            ['an insert in a batch', 5, 'orders', 'insert', Selecto::Write::Batch->new(command('insert', 'sr_orders', {@new, quantity => -1}))],
            ['a nested update', 5, 'lines', 'update', graph(0, command('update', 'sr_lines', {quantity => -1}, 10))],
            ['a nested delete', -5, 'lines', 'delete', graph(0, command('delete', 'sr_lines', {}, 10))],
            ['a nested insert', 5, 'lines', 'insert', graph(0, command('insert', 'sr_lines', {@line, quantity => -1}))],
            ['a sync that deletes', -5, 'lines', 'delete', graph(1)],
        ) {
            my ($what, $quantity, $table, $operation, $write) = @$case;
            my @rules = map { $table eq $_ ? rules($operation) : undef } qw(orders lines);
            my ($answer, $rows) = $run->($quantity, @rules, $write);
            my $expected = $operation eq 'insert' ? 'required_data_rule_pending'
                : $what =~ /sync/ && !$syncs      ? 'write_capability_missing' : 'data_rule_failed';
            is($answer, $expected, "$what that the rule forbids is refused");
            is($rows, "1/$quantity/open 10/$quantity/open 20/-5/open", "$what: nothing is stored");
        }

        # DuckDB takes no insert under a tenant scope, and only SQLite and PostgreSQL sync.
        for my $case (
            ['an insert outside the condition', $name ne 'duckdb', rules('insert'), undef,
                command('insert', 'sr_orders', {@new, quantity => -1, note => 'closed'}), '1/5/open 2/-1/closed 10/5/open 20/-5/open'],
            ['a nested insert under a rule for updates', $name ne 'duckdb', undef, rules('update'),
                graph(0, command('insert', 'sr_lines', {@line, quantity => -1})), '1/5/open 10/5/open 11/-1/open 20/-5/open'],
            ['a sync under a rule for updates', $syncs, undef, rules('update'), graph(1), '1/5/open 20/-5/open'],
        ) {
            my ($what, $supported, $orders, $lines, $write, $after) = @$case;
            next unless $supported;
            my ($answer, $rows) = $run->(5, $orders, $lines, $write);
            is("$answer $rows", "ok $after", "$what is stored");
        }
        # Another connection changes the condition's field after the rule has read it.
        if ($name =~ /\A(?:postgresql|mysql|mariadb)\z/) {
            my $other = $connect->();
            $other->do($name eq 'postgresql' ? q{SET lock_timeout = '1s'} : 'SET innodb_lock_wait_timeout = 1');
            my $candidate = \&Selecto::WriteRules::candidate;
            my $changed;
            no warnings 'redefine';
            local *Selecto::WriteRules::candidate = sub {
                my @row = wantarray ? $candidate->(@_) : scalar $candidate->(@_);
                $changed //= eval { $other->do(q{UPDATE sr_orders SET note = 'open' WHERE id = 1}); 1 } ? 'changed' : 'had to wait';
                return wantarray ? @row : $row[0];
            };
            $run->(5, rules('update'), undef, command('update', 'sr_orders', {note => 'closed'}, 1));
            $changed = undef;
            my $engine = Selecto::Engine->new(domain => Selecto::Domain->parse(document(rules('update'), undef)),
                adapter => $adapter, write_context => {tenant_id => 7}, scope => {tenant => 7});
            is(answer(sub { $engine->execute_write(command('update', 'sr_orders', {quantity => -1}, 1)) }), 'ok', 'a closed row takes the quantity');
            is($changed, 'had to wait', 'no other connection opens it between the check and the write');
            is_deeply($dbh->selectall_arrayref('SELECT quantity, note FROM sr_orders'), [[-1, 'closed']], 'so the stored row keeps the rule');
            $other->disconnect;
        }
        $dbh->do("DROP TABLE IF EXISTS $_") for qw(sr_lines sr_orders);
        $dbh->disconnect;
    };
}

done_testing;
