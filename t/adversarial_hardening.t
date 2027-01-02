use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Scalar::Util qw(blessed);
use lib 't/lib';
use TestSelecto;
use Selecto;
use Selecto::CannedPage ();
use Selecto::API::EngineHandler ();

# Regression coverage for the 2026-10-01 adversarial survey. Subtest names
# carry the catalog IDs from selecto-adversarial-api-and-backend-test-scenarios.

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

my $E = 'Selecto::Expression';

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
        rows => 'shared',
        primary_key => 'id',
        field_order => [sort keys %cols],
        columns => {
            map { ($_ => (ref $cols{$_} ? $cols{$_} : {type => $cols{$_}})) } keys %cols,
        },
    };
}

# A host-written engine decorator: it answers domain and all by delegation
# but is not a Selecto::Engine.
package AdvTest::DelegatingEngine {
    sub new { my ($class, $inner) = @_; return bless {inner => $inner}, $class }
    sub domain { $_[0]{inner}->domain }
    sub query { $_[0]{inner}->query }
    sub all { my ($self, $query) = @_; return $self->{inner}->all($query) }
}
package AdvTest::BoundaryDelegatingEngine {
    our @ISA = ('AdvTest::DelegatingEngine');
    sub assert_tenant_boundary { my ($self, %args) = @_; $self->{inner}->assert_tenant_boundary(%args); $self }
}
package main;

sub work_order_domain {
    return Selecto::Domain->parse({
        schema_version => 3,
        name => 'Work_Orders',
        label => 'Work Orders',
        domain_version => '1',
        source => {
            %{relation('work_orders', id => 'integer', site_id => 'integer', title => 'string',
            state => 'string')},
            rows => { tenant => 'site_id' },
        },
    });
}

sub work_order_dbh {
    my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    $dbh->do('CREATE TABLE work_orders (id integer primary key, site_id integer not null, title text not null, state text)');
    $dbh->do(q{INSERT INTO work_orders VALUES (1, 10, 'mine', 'done'), (2, 20, 'theirs', 'done'), (3, 10, 'mine too', 'done')});
    return $dbh;
}

subtest 'S14/TR-04: canned pages require the tenant boundary from every engine' => sub {
    my $dbh = work_order_dbh();
    my $adapter = Selecto->adapter(sqlite => (dbh => $dbh));
    my $domain = work_order_domain();
    my $unscoped = Selecto::Engine->new(domain => $domain, adapter => $adapter);
    my $page = Selecto::CannedPage->new(
        id => 'work_orders', domain => $domain,
        dataset => {query => $unscoped->query, entity_key => ['id']},
        views => [{id => 'list', kind => 'detail', query => $unscoped->query->select('id', 'title')->order_by('id')}],
        controls => [{id => 'state', kind => 'facet', field => 'state'}],
    );

    is(code_of(sub { $page->run($unscoped, {}) }), 'missing_tenant_scope',
        'a Selecto::Engine without a tenant is refused');
    my $result;
    is(code_of(sub { $result = $page->run(AdvTest::DelegatingEngine->new($unscoped), {}) }),
        'missing_tenant_scope', 'a delegating engine that cannot assert the boundary is refused');
    ok(!$result, 'no rows reached the caller through the delegating engine');
    is(code_of(sub { $page->run(AdvTest::BoundaryDelegatingEngine->new($unscoped), {}) }),
        'missing_tenant_scope', 'a delegating engine is held to the boundary it asserts');

    my $scoped = Selecto::Engine->new(domain => $domain, adapter => $adapter, scope => {tenant => 10});
    my $rows = $page->run(AdvTest::BoundaryDelegatingEngine->new($scoped), {})->{rows};
    is_deeply($rows, [[1, 'mine'], [3, 'mine too']], 'a scoped engine behind a boundary-aware decorator reads its tenant');
    is_deeply($page->run($unscoped, {}, $E->eq('site_id', 10))->{rows}, [[1, 'mine'], [3, 'mine too']],
        'a host tenant predicate is still a read boundary');
    is(code_of(sub { $page->run($unscoped, {}, $E->ne('site_id', 20)) }), 'missing_tenant_scope',
        'a host predicate that names no tenant is none');

    my $plain_doc = $domain->as_document;
    $plain_doc->{source}{rows} = 'shared';
    my $plain = Selecto::Domain->parse($plain_doc);
    my $plain_engine = Selecto::Engine->new(domain => $plain, adapter => $adapter);
    my $plain_page = Selecto::CannedPage->new(
        id => 'work_orders', domain => $plain,
        dataset => {query => $plain_engine->query, entity_key => ['id']},
        views => [{id => 'list', kind => 'detail', query => $plain_engine->query->select('id')->order_by('id')}],
    );
    is(scalar @{$plain_page->run(AdvTest::DelegatingEngine->new($plain_engine), {})->{rows}}, 3,
        'a domain without tenant_field still runs through a decorator');
};

sub action_engine {
    my ($dbh, %scope) = @_;
    my $domain = Selecto::Domain->parse({
        schema_version => 3,
        name => 'Work_Orders',
        label => 'Work Orders',
        domain_version => '1',
        source => {
            %{relation('work_orders', id => 'integer', site_id => 'integer', title => 'string',
            state => {type => 'string', write => ['update']}, ($scope{other_domain} ? (priority => 'integer') : ()))},
            rows => { tenant => 'site_id' },
        },
        writes => {
            update => {},
        },
        actions => {
            archive => {
                capability => 'work_orders.archive',
                targets => { min => 1, max => 1 },
                update => {state => 'archived'},
                if => [ ['eq', 'state', 'done'] ],
            },
        },
        capabilities => {'work_orders.archive' => {operations => ['action', 'update'], action => 'archive'}},
    });
    return Selecto::Engine->new(domain => $domain, adapter => Selecto->adapter(sqlite => (dbh => $dbh)),
        scope => {tenant => $scope{tenant} // 10});
}

subtest 'S22/AC-02/AC-04: action grants expire by default and a mismatched use revokes them' => sub {
    my $dbh = work_order_dbh();
    my $engine = action_engine($dbh);
    my $alice = {actor => {id => 'alice'}};
    my $resolver = sub { 'enabled' };
    my $plan = $engine->plan_action({action => 'archive', target => 1});
    my $now = Time::HiRes::time();
    my $at = sub {
        my ($offset, $code) = @_;
        no warnings 'redefine';
        local *Time::HiRes::time = sub { $now + $offset };
        return $code->();
    };
    my $grant = $at->(0, sub { $engine->grant_action($plan, phase => 'preview', resolver => $resolver,
        context => $alice) });
    is($at->(3600, sub { code_of(sub { $engine->preview_action($plan, grant => $grant, context => $alice) }) }),
        'action_grant_invalid', 'a grant issued without expires_in expires within the hour');
    my $fresh = $at->(0, sub { $engine->grant_action($plan, phase => 'preview', resolver => $resolver,
        context => $alice) });
    is($at->(299, sub { code_of(sub { $engine->preview_action($plan, grant => $fresh, context => $alice) }) }),
        'ok', 'the default lifetime covers a confirmation step');
    my $stale = $at->(0, sub { $engine->grant_action($plan, phase => 'preview', resolver => $resolver,
        context => $alice) });
    is($at->(301, sub { code_of(sub { $engine->preview_action($plan, grant => $stale, context => $alice) }) }),
        'action_grant_invalid', 'the default lifetime is five minutes');
    is(code_of(sub { $engine->grant_action($plan, resolver => $resolver, context => $alice,
        expires_in => 86_400) }), 'invalid_action_grant', 'a grant cannot outlive the one-hour ceiling');
    is(code_of(sub { $engine->grant_action($plan, resolver => $resolver, context => $alice,
        expires_in => 3600) }), 'ok', 'a grant may live for the full hour when the host asks');

    # Every binding mismatch revokes the grant, the domain included.
    my $probe = $engine->grant_action($plan, phase => 'execute', resolver => $resolver, context => $alice);
    my $other_domain = action_engine($dbh, other_domain => 1);
    is(code_of(sub { $other_domain->execute_action($plan, grant => $probe, context => $alice) }),
        'action_grant_mismatch', 'a grant is bound to its domain');
    is(code_of(sub { $engine->execute_action($plan, grant => $probe, context => $alice) }),
        'action_grant_invalid', 'a grant presented to another domain is revoked');
    is($dbh->selectrow_array('SELECT state FROM work_orders WHERE id = 1'), 'done', 'no revoked grant wrote');
};

subtest 'PE :123/FV-03: library orderings cannot read internal fields, nor segment parameters probe them; choice filters keep to their choices' => sub {
    my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    $dbh->do('CREATE TABLE accounts (id integer primary key, name text, backup_code integer, secret_code integer, vip integer)');
    $dbh->do(q{INSERT INTO accounts VALUES (1, 'a', 10, 300, 1), (2, 'b', 20, 100, NULL), (3, 'c', 30, 200, 1)});
    my $base_doc = sub {
        return {
            schema_version => 3,
            name => 'Accounts',
            domain_version => '1',
            source => {
                %{relation('accounts', id => 'integer', name => 'string', backup_code => 'integer',
                secret_code => {type => 'integer', hidden => JSON::PP::true}, vip => {type => 'integer', hidden => JSON::PP::true})},
                rows => 'shared',
            },
            annotations => { explorer => { components => {filter_choices => {
                either_code => {label => 'Code', choices => [{value => '10', label => '10'}],
                    conditional => {when_field => 'vip', present_field => 'backup_code', absent_field => 'backup_code'}},
                code_or_backup => {label => 'Code', choices => [{value => '100', label => '100'}],
                    conditional => {when_field => 'name', present_field => 'secret_code', absent_field => 'backup_code'}},
            }}}},
            query_library => {
                orderings => {
                    by_name => {order_by => [['name', 'asc']]},
                },
                segments => {
                    vip_only => {filters => [['not_null', 'vip']]},
                    secret_reference => {filters => [['gt', 'backup_code', ['field', 'secret_code']]]},
                    named => {filters => [['not_null', 'name']]},
                },
                projections => {listing => {fields => ['id']}},
                views => {
                    vip_listing => {projection => 'listing', segments => ['vip_only']},
                },
            },
        };
    };
    # Domain v3 refuses orderings and parameterized segments touching hidden fields at parse time.
    {
        my $bad_ord = $base_doc->();
        $bad_ord->{query_library}{orderings}{by_secret} = {order_by => [['secret_code', 'asc']]};
        is(code_of(sub { Selecto::Domain->parse($bad_ord) }), 'invalid_domain',
            'Domain v3 refuses a named ordering on a hidden field at parse time');
        my $bad_seg = $base_doc->();
        $bad_seg->{query_library}{segments}{secret_at_least} = {
            parameters => {min => {type => 'integer'}},
            filters => [['gte', 'secret_code', ['param', 'min']]],
        };
        is(code_of(sub { Selecto::Domain->parse($bad_seg) }), 'invalid_domain',
            'Domain v3 refuses a parameterized segment on a hidden field at parse time');
    }
    my $domain = Selecto::Domain->parse($base_doc->());
    my $engine = Selecto::Engine->new(domain => $domain, adapter => Selecto->adapter(sqlite => (dbh => $dbh)));
    my $handler = Selecto::API::EngineHandler->new;
    my $ids = sub { my $out = $handler->query($engine, {select => ['id'], %{$_[0]}}); [map { $_->[0] } @{$out->{rows}}] };
    my %refused = (
        'an undeclared value on a conditional filter switching on an internal field' =>
            {filters => [{field => 'either_code', op => 'eq', value => 20}]},
        'an undeclared value on a conditional filter reading an internal field' =>
            {filters => [{field => 'code_or_backup', op => 'eq', value => 300}]},
        'an undeclared value among declared ones' =>
            {filters => [{field => 'code_or_backup', op => 'in', value => [100, 300]}]},
        'a null test on a conditional filter reading an internal field' =>
            {filters => [{field => 'code_or_backup', op => 'not_null'}]},
    );
    for my $name (sort keys %refused) {
        my %body = (select => ['id'], %{$refused{$name}});
        delete $body{select} unless defined $body{select};
        # A conditional filter names a public choice field; only reading the
        # internal fields behind it outside its declared choices is refused.
        my $code = $name =~ /conditional filter|among declared/ ? 'field_not_public' : 'hidden_field';
        is(code_of(sub { $handler->query($engine, \%body) }), $code, "$name is refused");
    }
    is_deeply($ids->({ordering => 'by_name'}), [1, 2, 3], 'a named ordering on public fields still applies');
    is_deeply($ids->({segments => ['named'], order_by => [{field => 'id'}]}), [1, 2, 3],
        'a segment on public fields still applies');
    # Segments give safe access to internal fields: the domain fixes their values.
    is_deeply($ids->({segments => ['vip_only'], order_by => [{field => 'id'}]}), [1, 3],
        'a fixed segment filters on an internal field');
    is_deeply([map { $_->{id} } @{$handler->query($engine, {view => 'vip_listing', row_format => 'objects',
        order_by => [{field => 'id'}]})->{rows}}], [1, 3], 'and so does a view\'s segment');
    is_deeply($ids->({segments => ['secret_reference']}), [],
        'a fixed segment may compare a public field with an internal one');
    is_deeply($ids->({filters => [{field => 'code_or_backup', op => 'in', value => [100]}]}), [2],
        'a declared choice still filters through an internal field');
    is_deeply($ids->({filters => [{field => 'either_code', op => 'eq', value => '10'}]}), [1],
        'a declared choice still switches on an internal field');
    is(code_of(sub { $handler->query($engine, {select => ['id'], order_by => [{field => 'secret_code'}]}) }),
        'hidden_field', 'a direct order_by on the internal field stays refused');
};

sub order_domain {
    my (%o) = @_;
    return Selecto::Domain->parse({
        schema_version => 3,
        name => 'Orders',
        domain_version => '1',
        source => {
            %{relation('orders',
                id => {type => 'integer', write => ['insert']},
                site_id => $o{shared} ? {type => 'integer', write => ['insert', 'update']} : 'integer',
                code => {type => 'string', write => ['insert']},
                title => {type => 'string', write => ['insert', 'update']},
                customer_id => {type => 'integer', write => ['insert', 'update']})},
            rows => $o{shared} ? 'shared' : { tenant => 'site_id' },
            associations => {
                customer => {
                    to => 'customer',
                    on => { customer_id => 'id' },
                    join => 'left',
                    cardinality => 'one',
                },
            },
        },
        schemas => {
            customer => {
                %{relation('customers', id => 'integer', site_id => 'integer', name => 'string')},
                rows => $o{shared} ? 'shared' : { tenant => 'site_id' },
            },
        },
        writes => {
            insert => {},
            update => {},
            upsert => {
                conflict_targets => [ $o{shared} ? [qw(site_id code)] : [qw(site_id code)] ],
            },
        },
    });
}

sub order_dbh {
    my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    $dbh->do('PRAGMA foreign_keys = ON');
    $dbh->do('CREATE TABLE customers (id integer primary key, site_id integer not null, name text not null)');
    $dbh->do('CREATE TABLE orders (id integer primary key, site_id integer not null, code text not null, title text,
        customer_id integer references customers(id), UNIQUE (site_id, code))');
    $dbh->do(q{INSERT INTO customers VALUES (1, 10, 'Ours'), (2, 20, 'Theirs')});
    $dbh->do(q{INSERT INTO orders VALUES (1, 10, 'A', 'mine', 1), (2, 20, 'A', 'theirs', 2)});
    return $dbh;
}

sub order_rows { $_[0]->selectall_arrayref('SELECT id, site_id, code, title, customer_id FROM orders ORDER BY id') }

my $handler = Selecto::API::EngineHandler->new;

subtest 'TW-05 (S3 analog): a tenant write may not reference another tenant\'s parent row' => sub {
    my $dbh = order_dbh();
    my $engine = Selecto::Engine->new(domain => order_domain(), adapter => Selecto->adapter(sqlite => (dbh => $dbh)),
        scope => {tenant => 10});
    # The association is the only declaration: no writes.constraints.
    is(code_of(sub { $handler->write($engine, {operation => 'insert',
        assignments => {id => 3, code => 'B', title => 'x', customer_id => 2}}) }), 'cardinality_mismatch',
        "an insert may not reference another tenant's parent");
    is(code_of(sub { $handler->write($engine, {operation => 'update', assignments => {customer_id => 2},
        filters => [{field => 'id', op => 'eq', value => 1}]}) }), 'cardinality_mismatch',
        "an update may not repoint a row at another tenant's parent");
    is_deeply(order_rows($dbh), [[1, 10, 'A', 'mine', 1], [2, 20, 'A', 'theirs', 2]], 'no row changed');
    is_deeply($handler->query($engine, {select => ['id', 'customer.name'], order_by => [{field => 'id'}]})->{rows},
        [[1, 'Ours']], "another tenant's parent is never read through the association");
};

subtest 'TW-05: association scope keys keep a foreign-key match inside the tenant' => sub {
    my $dbh = order_dbh();
    $dbh->do(q{UPDATE orders SET customer_id = 2 WHERE id = 1});
    my $engine = Selecto::Engine->new(domain => order_domain(scope_keys => 1),
        adapter => Selecto->adapter(sqlite => (dbh => $dbh)), scope => {tenant => 10});
    is_deeply($handler->query($engine, {select => ['id', 'customer.name']})->{rows}, [[1, undef]],
        "a cross-tenant reference reads as no parent, not as the other tenant's row");
};

subtest 'TW-04/BD-07 (S9 analog): scoped upserts stay inside the tenant' => sub {
    my $dbh = order_dbh();
    my $engine = Selecto::Engine->new(domain => order_domain(), adapter => Selecto->adapter(sqlite => (dbh => $dbh)),
        scope => {tenant => 10});
    my $upsert = sub { my (%assignments) = @_; code_of(sub { $handler->write($engine, {operation => 'upsert',
        assignments => \%assignments, conflict_target => [qw(site_id code)], upsert_update_fields => ['title']}) }) };
    isnt($upsert->(id => 2, code => 'Z', title => 'stolen'), 'ok',
        "a primary-key collision with another tenant's row is not resolved as a conflict");
    is($upsert->(id => 9, code => 'A', title => 'upserted'), 'ok', 'a conflict on the tenant target updates our row');
    is(code_of(sub { $handler->write($engine, {operation => 'upsert', assignments => {id => 9, code => 'A', title => 'x'},
        conflict_target => ['code'], upsert_update_fields => ['title']}) }), 'ok',
        'the tenant may be left out of the conflict target');
    is_deeply(order_rows($dbh), [[1, 10, 'A', 'x', 1], [2, 20, 'A', 'theirs', 2]],
        "another tenant's row is untouched");

    # A form gives the key of a row as text.
    my $save = sub { my ($id) = @_; code_of(sub { $handler->write($engine, {operation => 'update',
        assignments => {title => 'saved'}, filters => [{field => 'id', op => 'eq', value => $id}]}) }) };
    is($save->('1'), 'ok', 'a whole number as text names our row');
    isnt($save->('2'), 'ok', "and never another tenant's");
    is($save->($_), 'invalid_api_write', "'$_' is no whole number") for '1.5', '1 or 1=1', '', '01';
    is_deeply(order_rows($dbh), [[1, 10, 'A', 'saved', 1], [2, 20, 'A', 'theirs', 2]], 'so only ours is saved');

    # MySQL resolves ON DUPLICATE KEY on every unique key and has no WHERE
    # for its update, so a scoped upsert is refused outright.
    for my $name (qw(mysql mariadb)) {
        my $scoped = Selecto::Engine->new(domain => order_domain(),
            adapter => Selecto->adapter($name => (dbh => TestSelecto::DBH->new)), scope => {tenant => 10});
        is(code_of(sub { $handler->write($scoped, {operation => 'upsert', assignments => {id => 2, code => 'Z', title => 'x'},
            conflict_target => [qw(site_id code)], upsert_update_fields => ['title']}) }), 'unsupported_scope_predicate',
            "$name refuses a tenant-scoped upsert");
    }
};

# The scopes that a caller leaves out of a conflict target are added to it. That MUST NOT
# make a key that holds over all tenants one of this tenant.
subtest 'an upsert by a key that other tenants and sites have too changes no row of theirs' => sub {
    my $make = sub {
        my ($scopes, @keys) = @_;
        my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
        $dbh->do('CREATE TABLE parts (id integer primary key, tenant_id integer, site_id integer, code text, title text'
            . join('', map {", UNIQUE ($_)"} @keys) . ')');
        $dbh->do(q{INSERT INTO parts VALUES (1, 10, 1, 'A', 'ours'), (2, 20, 1, 'T', 'theirs'), (3, 10, 2, 'S', 'site 2')});
        my $domain = Selecto::Domain->parse({
            schema_version => 3, name => 'parts',
            source => {
                source_table => 'parts', primary_key => 'id', rows => $scopes,
                columns => {
                    id => {type => 'integer', write => ['insert']}, tenant_id => {type => 'integer'},
                    site_id => {type => 'integer'}, code => {type => 'string', write => ['insert']},
                    title => {type => 'string', write => ['insert', 'update']},
                },
            },
            writes => {upsert => {conflict_targets => [['code'], ['id']]}},
            actions => {put => {inputs => {code => {required => JSON::PP::true()}},
                upsert => {code => ['input', 'code'], title => 'put'}, conflict_target => ['code']}},
        });
        my $engine = Selecto::Engine->new(domain => $domain, adapter => Selecto->adapter(sqlite => (dbh => $dbh)),
            scope => {tenant => 10, ($scopes->{site} ? (site => 1) : ())});
        my $put = sub { my ($target, %row) = @_; code_of(sub { $handler->write($engine, {operation => 'upsert',
            assignments => {title => 'put', %row}, conflict_target => $target}) }) };
        my $act = sub { my ($code) = @_; code_of(sub {
            $engine->execute_action($engine->plan_action({action => 'put', inputs => {code => $code}})) }) };
        my $rows = sub { join ' ', map {"$_->[0]=$_->[1]"} @{$dbh->selectall_arrayref('SELECT code, title FROM parts ORDER BY id')} };
        is_deeply($domain->contract->{writes}{operations}{upsert}{conflict_targets}, [['code'], ['id']],
            'the domain publishes the conflict targets that it declares, and no others');
        return ($put, $act, $rows);
    };
    my $before = 'A=ours T=theirs S=site 2';
    my %tenant = (tenant => 'tenant_id');

    my ($put, $act, $rows) = $make->({%tenant}, 'code', 'tenant_id, code');
    is($put->(['code'], code => 'T'), 'database_unique_violation', 'a code that is unique over all tenants: as every insert');
    is($act->('T'), 'database_unique_violation', 'an action too');
    is($rows->(), $before, 'nothing has changed');
    is($put->(['code'], code => 'A'), 'ok', 'our own row with that code is changed');
    is($rows->(), 'A=put T=theirs S=site 2', 'and no other');

    ($put, $act, $rows) = $make->({%tenant}, 'code');
    isnt($put->(['code'], code => 'T'), 'ok', 'without a key of the tenant in the database it is refused');
    isnt($act->('T'), 'ok', 'for an action too');
    is($rows->(), $before, 'nothing has changed');
    for my $id (2, 99) {
        is($put->(['id'], id => $id, code => 'X'), 'tenant_scope_conflict_target',
            'a primary key without the tenant is no target of a tenant, whether the row is there or not');
    }
    is($put->(['code', 'code'], code => 'A'), 'invalid_api_write', 'a field twice');
    is($rows->(), $before, 'nothing has changed');

    ($put, $act, $rows) = $make->({%tenant, site => 'site_id'}, 'tenant_id, code', 'tenant_id, site_id, code');
    is($put->(['code'], code => 'S'), 'database_unique_violation', 'the row of another site has the code');
    is($put->(['tenant_id', 'code'], code => 'S'), 'database_unique_violation', 'also where the target names the tenant');
    is($act->('S'), 'database_unique_violation', 'an action too');
    is($rows->(), $before, 'nothing has changed');
    is($act->('A'), 'ok', 'our own row is changed');
    is($rows->(), 'A=put T=theirs S=site 2', 'and no other');

    ($put, $act, $rows) = $make->({%tenant, site => 'site_id'}, 'tenant_id, site_id, code');
    is($put->(['code'], code => 'S'), 'ok', 'where each site has its own codes, a new row is made');
    is($rows->(), "$before S=put", 'beside the one of the other site');
};

subtest 'TW-02 (S2 analog): an update cannot move a row to another tenant' => sub {
    my $dbh = order_dbh();
    my $adapter = Selecto->adapter(sqlite => (dbh => $dbh));
    my $move = sub { my ($engine, $value) = @_; code_of(sub { $handler->write($engine, {operation => 'update',
        assignments => {site_id => $value}, filters => [{field => 'id', op => 'eq', value => 1}]}) }) };
    my $scoped = Selecto::Engine->new(domain => order_domain(), adapter => $adapter, scope => {tenant => 10});
    is($move->($scoped, 30), 'tenant_mismatch', 'writes.scope.tenant refuses a tenant SET to another tenant');
    is($move->($scoped, 10), 'write_field_not_writable', 'Domain v3 forbids writing the tenant column on update');
    is(code_of(sub { $scoped->execute_write(Selecto::Write::Command->new(operation => 'update', relation => 'orders',
        assignments => {site_id => 30}, predicate => Selecto::Expression->eq('id', 1))) }), 'tenant_mismatch',
        'the engine refuses it outside the API handler too');

    my $guarded = Selecto::Engine->new(adapter => $adapter,
        domain => order_domain(shared => 1)->with_required_predicate($E->eq('site_id', 10)));
    is($move->($guarded, 30), 'query_rule_violation', 'a required predicate on a shared table prevents cross-scope updates');
    is($move->($guarded, 10), 'ok', 'a required predicate accepts the value it permits');
    is_deeply(order_rows($dbh), [[1, 10, 'A', 'mine', 1], [2, 20, 'A', 'theirs', 2]],
        'no row reached a tenant outside its boundary');
};

subtest 'PE #11/DOS-03: filter and normalized expression depth are bounded' => sub {
    my $engine = Selecto::Engine->new(domain => order_domain(),
        adapter => Selecto->adapter(sqlite => (dbh => order_dbh())), scope => {tenant => 10});
    my $nested = sub { my ($depth) = @_; my $ast = ['eq', 'id', 1]; $ast = ['not', $ast] for 1 .. $depth; $ast };
    is(code_of(sub { $engine->write_command(operation => 'update', assignments => {title => 'x'},
        filter => $nested->(12)) }), 'ok', 'an ordinary nested filter compiles within all structural budgets');
    is(code_of(sub { $engine->write_command(operation => 'update', assignments => {title => 'x'},
        filter => $nested->(65)) }), 'invalid_query', 'a filter beyond the outer nesting ceiling is refused');
    is(code_of(sub { Selecto::Expression->from_filter_ast(['and', [['or', [$nested->(64)]]]]) }), 'invalid_query',
        'and/or levels count toward the cap');
    is(code_of(sub { Selecto::Expression->from_filter_ast($nested->(20_000)) }), 'invalid_query',
        'a very deep filter fails fast');
};

subtest 'PE #11/DOS-03: programmatic expressions are bounded before compilation' => sub {
    require Time::HiRes;
    # Programmatic constructors now share finite structural admission. Keep the
    # compiler regression on admitted shapes, and assert huge shapes refuse.
    local $SIG{__WARN__} = sub { warn @_ unless $_[0] =~ /Deep recursion/ };
    my $engine = Selecto::Engine->new(domain => order_domain(shared => 1),
        adapter => Selecto->adapter(postgresql => (dbh => TestSelecto::DBH->new)));
    my $chain = sub { my ($depth, $id) = @_; my $x = $E->eq('id', $id); $x = $E->not($x) for 1 .. $depth; $x };
    my $seconds = sub {
        my ($predicate, $grouped) = @_;
        my $query = $grouped
            ? $engine->query->select('title', $E->count_field('id')->as('n'))->group_by('title')->where($predicate)
            : $engine->query->select('id')->where($predicate);
        my $started = Time::HiRes::time();
        $engine->compile($query);
        return Time::HiRes::time() - $started;
    };
    is(code_of(sub { $E->all([map { $E->eq('id', $_) } 1 .. 5_000]) }),
        'invalid_query', 'a 5,000-term programmatic AND refuses before compile');
    is(code_of(sub { $chain->(7_500, 1) }),
        'invalid_query', 'a 7,500-deep chain refuses during construction');
    my $flat = $E->all([map { $E->eq('id', $_) } 1 .. 100]);
    my $deep = $chain->(12, 1);
    my $capped = $E->all([map { $chain->(10, $_) } 1 .. 20]);
    for my $grouped (0, 1) {
        my $mode = $grouped ? 'grouped' : 'ungrouped';
        my $flat_seconds = $seconds->($flat, $grouped);
        my $deep_seconds = $seconds->($deep, $grouped);
        ok($flat_seconds < 1.5, sprintf('a 100-term AND compiles %s in %.3fs', $mode, $flat_seconds));
        ok($deep_seconds < 1.5, sprintf('a 12-deep chain compiles %s in %.3fs', $mode, $deep_seconds));
        ok($deep_seconds < 4 * $flat_seconds + 0.25,
            "depth costs no more per node than breadth ($mode)");
        my $capped_seconds = $seconds->($capped, $grouped);
        ok($capped_seconds < 1.5, sprintf('20 terms 10 deep compile %s in %.3fs', $mode, $capped_seconds));
    }
    my $sql = $engine->compile($engine->query->select('title', $E->count_field('id')->as('n'))->group_by('title')
        ->where($E->all([$chain->(3, 1), $E->eq('title', 'x')])))->sql;
    like($sql, qr/NOT \(NOT \(NOT \(.*(?<![\w"\$])id = \$1\)\)\).*(?<![\w"\$])title = \$2.*GROUP BY/s,
        'a grouped compile still renders every node');
};

done_testing;
