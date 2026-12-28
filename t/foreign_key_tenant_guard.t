use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use JSON::PP ();
use Scalar::Util qw(blessed);
use Time::HiRes ();
use lib 't/lib';
use TestSelecto;
use Selecto;
use Selecto::API::EngineHandler ();

# TW-05: on a tenant-scoped write, a foreign key (`refers_to`) or the owner key
# of a to-one association may only reference a parent row of the trusted tenant.
# The guard is part of the write statement, and a refused write is
# indistinguishable from one naming a parent that does not exist.

my $E = 'Selecto::Expression';
my $W = 'Selecto::Write::Expression';

sub code_of {
    my ($code) = @_;
    return 'ok' if eval { $code->(); 1 };
    my $e = $@;
    return blessed($e) && $e->isa('Selecto::Error') ? $e->code : "died: $e";
}

sub relation {
    my ($table, %cols) = @_;
    return {
        source_table => $table,
        rows         => 'shared',
        primary_key  => 'id',
        field_order  => [sort keys %cols],
        columns      => {
            map { ($_ => ref($cols{$_}) ? $cols{$_} : {type => $cols{$_}}) } keys %cols,
        },
    };
}

# $o{customer}:
#   association - a to-one association whose target schema has rows => { tenant => 'site_id' }
#   refers_to   - column refers_to => 'customer'
sub contract {
    my ($tables, %o) = @_;
    my $customer = $o{customer} // 'association';
    my $shared   = $o{shared} ? 1 : 0;
    my $rows     = $shared ? 'shared' : { tenant => 'site_id' };
    my %associations = (
        country => { to => 'country', on => { country_id => 'id' }, join => 'left', cardinality => 'one' },
        notes   => {
            to => 'notes', on => { id => 'order_id' }, join => 'left', cardinality => 'many',
            owned => JSON::PP::true, write => ['insert'],
        },
        ($customer eq 'association' ? (
            customer => { to => 'customer', on => { customer_id => 'id' }, join => 'left', cardinality => 'one' },
        ) : ()),
    );
    my %order_cols = (
        id          => { type => 'integer', write => ['insert'] },
        site_id     => { type => 'integer', ( $shared ? ( write => [qw(insert update)] ) : () ) },
        code        => { type => 'string',  write => [qw(insert update)] },
        title       => { type => 'string',  write => [qw(insert update)] },
        customer_id => { type => 'integer', write => [qw(insert update)], ( $customer eq 'refers_to' ? ( refers_to => 'customer' ) : () ) },
        country_id  => { type => 'integer', write => [qw(insert update)] },
        parent_id   => { type => 'integer', write => [qw(insert update)], refers_to => 'source' },
    );
    my %note_cols = (
        id          => { type => 'integer', write => ['insert'] },
        site_id     => { type => 'integer', ( $shared ? ( write => [qw(insert update)] ) : () ) },
        order_id    => { type => 'integer' },
        customer_id => { type => 'integer', write => ['insert'], refers_to => 'customer' },
        body        => { type => 'string',  write => ['insert'] },
    );
    return {
        schema_version => 3,
        name           => 'Orders',
        domain_version => '1',
        source         => {
            source_table => $tables->{orders},
            rows         => $rows,
            primary_key  => 'id',
            field_order  => [sort keys %order_cols],
            columns      => \%order_cols,
            associations => \%associations,
        },
        schemas => {
            customer => {
                %{relation($tables->{customers}, id => 'integer', site_id => 'integer', name => 'string')},
                rows => $rows,
            },
            country => relation($tables->{countries}, id => 'integer', name => 'string'),
            notes   => {
                source_table => $tables->{notes},
                rows         => $rows,
                primary_key  => 'id',
                field_order  => [sort keys %note_cols],
                columns      => \%note_cols,
            },
        },
        writes => {
            insert => {},
            update => { bulk => JSON::PP::true },
            upsert => { conflict_targets => [ $shared ? ['code'] : [qw(site_id code)] ] },
        },
    };
}

my @backends = (['sqlite', sub {
    my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    $dbh->do('PRAGMA foreign_keys = ON');
    return $dbh;
}, 1]);
if (my $url = $ENV{SELECTO_PERL_TEST_POSTGRES_URL}) {
    require Selecto::Certification;
    push @backends, ['postgresql', sub {
        my ($dsn, $user, $password) = Selecto::Certification::_connection_parts($url);
        my $dbh = DBI->connect($dsn, $user, $password, {RaiseError => 1, PrintError => 0, AutoCommit => 1});
        $dbh->do('SET client_min_messages TO warning');
        return $dbh;
    }, 1] if eval { require DBD::Pg; 1 };
}

for my $backend (@backends) {
    my ($name, $connect, $foreign_keys) = @$backend;
    subtest "TW-05 on $name" => sub {
        my $dbh = $connect->();
        my $suffix = $$ . '_' . int(Time::HiRes::time() * 1000) % 1_000_000;
        my %tables = map { ($_ => "selecto_fk_${_}_$suffix") } qw(customers countries orders notes);
        my $fk = sub { $foreign_keys ? " REFERENCES $_[0](id)" : '' };
        $dbh->do("CREATE TABLE $tables{customers} (id integer primary key, site_id integer not null, name varchar(40) not null)");
        $dbh->do("CREATE TABLE $tables{countries} (id integer primary key, name varchar(40) not null)");
        $dbh->do("CREATE TABLE $tables{orders} (id integer primary key, site_id integer not null, code varchar(20) not null,
            title varchar(40), customer_id integer" . $fk->($tables{customers}) . ', country_id integer'
            . $fk->($tables{countries}) . ', parent_id integer' . $fk->($tables{orders}) . ', UNIQUE (site_id, code))');
        $dbh->do("CREATE TABLE $tables{notes} (id integer primary key, site_id integer not null,
            order_id integer not null" . $fk->($tables{orders}) . ', customer_id integer'
            . $fk->($tables{customers}) . ', body varchar(40) not null)');
        $dbh->do("INSERT INTO $tables{customers} VALUES (1, 10, 'Ours'), (2, 20, 'Theirs'), (3, 11, 'Sister')");
        $dbh->do("INSERT INTO $tables{countries} VALUES (1, 'NL')");
        $dbh->do("INSERT INTO $tables{orders} (id, site_id, code, title, customer_id) VALUES (1, 10, 'A', 'mine', 1), (2, 20, 'A', 'theirs', 2)");
        my $baseline = [[1, 10, 'A', 'mine', 1, undef, undef], [2, 20, 'A', 'theirs', 2, undef, undef]];
        my $adapter = Selecto->adapter($name => (dbh => $dbh));
        my $rows = sub { $dbh->selectall_arrayref("SELECT id, site_id, code, title, customer_id, country_id, parent_id
            FROM $tables{orders} ORDER BY id") };
        my $reset = sub {
            $dbh->do("DELETE FROM $tables{notes}");
            $dbh->do("DELETE FROM $tables{orders} WHERE id > 2");
            $dbh->do("UPDATE $tables{orders} SET title = CASE WHEN id = 1 THEN 'mine' ELSE 'theirs' END,
                customer_id = id, country_id = NULL, parent_id = NULL");
        };
        my $scoped = sub {
            my (%o) = @_;
            return Selecto::Engine->new(
                domain  => Selecto::Domain->parse(contract(\%tables, %o)),
                adapter => $adapter,
                scope   => {tenant => 10},
            );
        };
        my $insert = sub {
            my ($engine, %assignments) = @_;
            return code_of(sub { $engine->execute_write(Selecto::Write::Command->new(
                operation => 'insert', relation => $tables{orders},
                assignments => {id => 3, code => 'B', title => 'new', %assignments})) });
        };
        my $update = sub {
            my ($engine, $id, %assignments) = @_;
            return code_of(sub { $engine->execute_write(Selecto::Write::Command->new(
                operation => 'update', relation => $tables{orders}, assignments => \%assignments,
                predicate => $E->eq('id', $id))) });
        };

        for my $declared (qw(association refers_to)) {
            my $engine = $scoped->(customer => $declared);
            is($insert->($engine, customer_id => 2), 'cardinality_mismatch',
                "$declared: an insert may not reference another tenant's customer");
            is($insert->($engine, customer_id => 99), 'cardinality_mismatch',
                "$declared: a missing customer is refused the same way");
            is($update->($engine, 1, customer_id => 2), 'cardinality_mismatch',
                "$declared: an update may not repoint a row at another tenant's customer");
            is_deeply($rows->(), $baseline, "$declared: no row changed");
            is($insert->($engine, customer_id => 1), 'ok', "$declared: the tenant's own customer is accepted");
            is($update->($engine, 1, customer_id => undef), 'ok', "$declared: a null reference needs no parent");
            $reset->();
        }

        my $engine = $scoped->();
        my $upsert = sub {
            my (%assignments) = @_;
            return code_of(sub { $engine->execute_write(Selecto::Write::Command->new(
                operation => 'upsert', relation => $tables{orders}, assignments => {title => 'up', %assignments},
                metadata => {conflict_target => [qw(site_id code)], upsert_update_fields => [qw(title customer_id)]})) });
        };
        is($upsert->(id => 3, code => 'B', customer_id => 2), 'cardinality_mismatch',
            "an upsert insert may not reference another tenant's customer");
        is($upsert->(id => 1, code => 'A', customer_id => 2), 'cardinality_mismatch',
            "an upsert update may not repoint a row at another tenant's customer");
        is_deeply($rows->(), $baseline, 'no upsert changed a row');
        is($upsert->(id => 1, code => 'A', customer_id => 1), 'ok', "an upsert naming the tenant's customer applies");
        $reset->();

        my $bulk = code_of(sub { $engine->execute_write(Selecto::Write::Command->new(
            operation => 'update', relation => $tables{orders}, assignments => {customer_id => 2},
            predicate => $E->eq('code', 'A'), expected_count => undef)) });
        is($bulk, 'cardinality_mismatch', 'a broad guarded update is refused by the foreign-key guard');
        is_deeply($rows->(), $baseline, 'the bulk update changed nothing');

        my $batch = sub {
            my (@parents) = @_;
            my $id = 4;
            return code_of(sub { $engine->execute_batch(Selecto::Write::Batch->new(
                Selecto::Write::Command->new(operation => 'insert', relation => $tables{orders},
                    assignments => {id => 3, code => 'B', title => 'parent'}),
                map { Selecto::Write::Command->new(operation => 'insert', relation => $tables{orders},
                    assignments => {id => $id, code => 'C' . $id++, title => 'child', parent_id => $_}) } @parents,
            )) });
        };
        is($batch->(3), 'ok', 'a batch child may reference a parent the batch created for the tenant');
        $reset->();
        is($batch->(3, 2), 'cardinality_mismatch', "a batch child may not reference another tenant's order");
        is_deeply($rows->(), $baseline, 'the refused batch inserted nothing');

        my $graph = sub {
            my ($customer) = @_;
            return code_of(sub { $engine->execute_graph(Selecto::Write::Graph->new(nodes => [
                {id => 'order', command => Selecto::Write::Command->new(operation => 'insert',
                    relation => $tables{orders}, assignments => {id => 3, code => 'G', title => 'graph'})},
                {id => 'note', command => Selecto::Write::Command->new(operation => 'insert',
                    relation => $tables{notes}, assignments => {id => 1, body => 'n', customer_id => $customer}),
                    bindings => [{field => 'order_id', from => 'order', key => 'id'}]},
            ])) });
        };
        is($graph->(2), 'cardinality_mismatch', "a graph child may not reference another tenant's customer");
        is_deeply($rows->(), $baseline, 'the refused graph inserted nothing');
        is($graph->(1), 'ok', 'a graph child binds to the order the graph created and names its own customer');
        is_deeply($dbh->selectall_arrayref("SELECT id, site_id, order_id, customer_id FROM $tables{notes}"),
            [[1, 10, 3, 1]], 'the child row belongs to the tenant and its new order');
        $reset->();

        is($insert->($engine, country_id => 1), 'ok', 'a shared lookup is not tenant-guarded');
        $reset->();
        is($insert->($engine, country_id => 77), 'cardinality_mismatch', 'but its row has to exist');
        $reset->();

        is($update->($engine, 1, customer_id => $W->field('parent_id')), 'invalid_write',
            'a computed reference cannot be guarded and is refused');

        my $handler = Selecto::API::EngineHandler->new;
        is(code_of(sub { $handler->write($scoped->(), {operation => 'insert',
            assignments => {id => 3, code => 'B', title => 'x', customer_id => 2}}) }), 'cardinality_mismatch',
            'the API write handler is guarded');
        is_deeply($rows->(), $baseline, 'nothing changed');
        $dbh->do("DROP TABLE $tables{$_}") for qw(notes orders countries customers);
    };
}

subtest 'TW-05 guard SQL shapes' => sub {
    my %tables = (customers => 'customers', countries => 'countries', orders => 'orders', notes => 'notes');
    my $domain = Selecto::Domain->parse(contract(\%tables));
    my $shape = sub {
        my ($name, $command) = @_;
        my $engine = Selecto::Engine->new(domain => $domain, adapter => Selecto->adapter($name => (dbh => TestSelecto::DBH->new)),
            scope => {tenant => 10});
        return $engine->preview_write($command);
    };
    my $insert = Selecto::Write::Command->new(operation => 'insert', relation => 'orders',
        assignments => {id => 3, code => 'B', customer_id => 2});
    my $update = Selecto::Write::Command->new(operation => 'update', relation => 'orders',
        assignments => {customer_id => 2}, predicate => $E->eq('id', 1));
    my $upsert = Selecto::Write::Command->new(operation => 'upsert', relation => 'orders',
        assignments => {id => 3, code => 'B', customer_id => 2},
        metadata => {conflict_target => [qw(site_id code)], upsert_update_fields => ['customer_id']});

    my $pg = $shape->(postgresql => $insert);
    like($pg->{sql}, qr/\AINSERT INTO orders \(.*\) SELECT \$1, \$2, \$3, \$4 WHERE EXISTS \(SELECT 1 FROM customers AS selecto_fk_parent WHERE selecto_fk_parent\.id = \$5 AND selecto_fk_parent\.site_id = \$6\)\z/,
        'PostgreSQL inserts through a guarded SELECT');
    is_deeply([@{$pg->{params}}[4, 5]], [2, 10], 'the reference and the tenant are bound');
    like($shape->(postgresql => $update)->{sql}, qr/WHERE .* AND EXISTS \(SELECT 1 FROM customers AS selecto_fk_parent(?![\w"\$])/,
        'PostgreSQL guards an update in its WHERE');
    like($shape->(postgresql => $upsert)->{sql}, qr/SELECT .* WHERE EXISTS \(.*\) ON CONFLICT \(site_id, code\) DO UPDATE/,
        'PostgreSQL guards the upsert source row');
    like($shape->(sqlite => $upsert)->{sql}, qr/SELECT .* WHERE EXISTS \(.*\) ON CONFLICT/, 'SQLite guards the upsert source row');
    my %lock = (mysql => 'FOR SHARE', mariadb => 'LOCK IN SHARE MODE');
    for my $name (qw(mysql mariadb)) {
        like($shape->($name => $insert)->{sql}, qr/SELECT \?, \?, \?, \? FROM DUAL WHERE EXISTS \(SELECT 1 FROM \(SELECT 1 FROM `customers` AS `selecto_fk_parent` WHERE `selecto_fk_parent`\.`id` = \? AND `selecto_fk_parent`\.`site_id` = \? LIMIT 1 $lock{$name}\) AS `selecto_fk_check`\)\z/,
            "$name inserts through a guarded SELECT FROM DUAL");
        like($shape->($name => $update)->{sql}, qr/AND EXISTS \(SELECT 1 FROM \(SELECT 1 FROM `customers`/,
            "$name guards an update through a derived table");
    }
    like($shape->(duckdb => $insert)->{sql}, qr/SELECT .* WHERE EXISTS \(SELECT 1 FROM customers AS selecto_fk_parent(?![\w"\$])/,
        'DuckDB inserts through a guarded SELECT');
    my $stripped = Selecto::Write::Command->new(operation => 'update', relation => 'orders',
        assignments => {customer_id => 2}, predicate => $E->eq('id', 1), foreign_key_guards => []);
    like($shape->(postgresql => $stripped)->{sql}, qr/EXISTS/, 'a caller cannot strip the guards');
    my $injected = Selecto::Write::Command->new(operation => 'update', relation => 'orders',
        assignments => {title => 'x'}, predicate => $E->eq('id', 1),
        foreign_key_guards => [{field => 'title', relation => 'secrets', target_field => 'id',
            tenant_field => 'site_id', value => 1, tenants => [1]}]);
    unlike($shape->(postgresql => $injected)->{sql}, qr/secrets/, 'nor inject its own');
};

done_testing;
