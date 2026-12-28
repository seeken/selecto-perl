use lib 't/lib';
use TestSelecto;
use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use JSON::PP ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::API ();
use Selecto::API::EngineHandler ();

# Regression coverage for the 2026-09-24 security review of the query and
# write governance boundary.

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

package Capture::PG {
    use parent -norequire, 'Selecto::PostgreSQL';
    sub execute_query { my ($s, $st) = @_; $s->{last} = $st; return {columns => $st->columns, rows => []} }
}
package main;
require Selecto::PostgreSQL;
@Capture::PG::ISA = ('Selecto::PostgreSQL');

my $handler = Selecto::API::EngineHandler->new;

subtest 'internal columns stay private at every association depth' => sub {
    my $domain = Selecto::Domain->parse({
        schema_version => 3,
        name => 'People',
        source => {
            %{relation('people', id => 'integer', name => 'string', tenant_id => 'integer')},
            associations => {
                orders => {
                    to => 'order',
                    on => { id => 'person_id' },
                    join => 'left',
                    cardinality => 'many',
                },
            },
            rows => 'shared',
        },
        schemas => {
            order => {
                %{relation('orders', id => 'integer', person_id => 'integer', customer_id => 'integer',
                    secret_note => {type => 'string', hidden => JSON::PP::true})},
                associations => {
                    customer => {
                        to => 'customer',
                        on => { customer_id => 'id' },
                        join => 'left',
                        cardinality => 'one',
                    },
                },
                rows => 'shared',
            },
            customer => relation('customers', id => 'integer', name => 'string', ssn => {type => 'string', hidden => JSON::PP::true}),
        },
    });
    ok(!$domain->field_is_public('orders.secret_note'), 'two-segment internal column is private');
    ok(!$domain->field_is_public('orders.customer.ssn'), 'three-segment internal column is private');
    ok($domain->field_is_public('orders.customer.name'), 'three-segment public column stays public');
    my $engine = Selecto::Engine->new(
        domain => $domain->with_required_predicate(Selecto::Expression->eq('tenant_id', 7)),
        adapter => Capture::PG->new(dbh => TestSelecto::DBH->new),
    );
    is(code_of(sub { $handler->query($engine, {select => ['id', 'orders.customer.ssn']}) }),
        'hidden_field', 'API select refuses the deep internal column');
    is(code_of(sub { $handler->query($engine, {select => ['id'],
        filters => [{field => 'orders.customer.ssn', op => 'eq', value => 'x'}]}) }),
        'hidden_field', 'API filter refuses the deep internal column');
    is(code_of(sub { $handler->query($engine, {select => ['id'], order_by => [{field => 'orders.customer.ssn'}]}) }),
        'hidden_field', 'API order_by refuses the deep internal column');
    is(code_of(sub { $handler->query($engine, {select => ['id', 'orders.customer.name']}) }),
        'ok', 'deep public columns remain queryable');
};

subtest 'hidden columns and hidden_paths withhold columns from untrusted surfaces' => sub {
    my $domain = Selecto::Domain->parse({
        schema_version => 3,
        name => 'People',
        source => {
            %{relation('people', id => 'integer', ssn => {type => 'string', hidden => JSON::PP::true},
                dob => {type => 'string', hidden => JSON::PP::true}, name => 'string', team_id => 'integer')},
            associations => {
                team => {
                    to => 'team',
                    on => { team_id => 'id' },
                    join => 'left',
                    cardinality => 'one',
                },
            },
            rows => 'shared',
        },
        schemas => {
            team => {
                %{relation('teams', id => 'integer', budget => 'decimal', name => 'string')},
                rows => 'shared',
            },
        },
        hidden_paths => ['team.budget'],
    });
    ok(!$domain->field_is_public('ssn'), 'source hidden column is private');
    ok(!$domain->field_is_public('dob'), 'second source hidden column is private');
    ok(!$domain->field_is_public('team.budget'), 'hidden_paths entry is private');
    ok($domain->field_is_public('team.name'), 'unhidden schema column stays public');
    ok($domain->field_metadata('ssn')->{redacted}, 'metadata records the hidden column');
    my $engine = Selecto::Engine->new(domain => $domain, adapter => Capture::PG->new(dbh => TestSelecto::DBH->new));
    is(code_of(sub { $handler->query($engine, {select => ['id', 'ssn']}) }), 'hidden_field', 'API select refuses hidden field');
    is(code_of(sub { $handler->query($engine, {select => ['id'], filters => [{field => 'team.budget', op => 'gt', value => 1}]}) }),
        'hidden_field', 'API filter refuses hidden association field');
};

subtest 'related collection keys must be identifier paths' => sub {
    for my $key ("a\\", "a'b", ')) FROM secrets --', 'a b', '1abc') {
        is(code_of(sub {
            Selecto::Expression->related_collection('lines', [{key => $key, expression => Selecto::Expression->field('lines.sku')}]);
        }), 'invalid_query', "key rejected: $key");
    }
    is(code_of(sub {
        Selecto::Expression->related_collection('lines', [{key => 'line.sku_code', expression => Selecto::Expression->field('lines.sku')}]);
    }), 'ok', 'identifier path keys are accepted');
};

subtest 'API query offset is bounded' => sub {
    my $domain = Selecto::Domain->parse({
        schema_version => 3,
        name => 'People',
        source => relation('people', id => 'integer'),
    });
    my $engine = Selecto::Engine->new(domain => $domain, adapter => Capture::PG->new(dbh => TestSelecto::DBH->new));
    is(code_of(sub { $handler->query($engine, {select => ['id'], offset => 100_000}) }), 'ok', 'offset at the cap is accepted');
    is(code_of(sub { $handler->query($engine, {select => ['id'], offset => 100_001}) }), 'invalid_api_query', 'offset past the cap is refused');
    is(code_of(sub { $handler->query($engine, {select => ['id'], offset => '1000000000000000'}) }), 'invalid_api_query', 'huge offset is refused');
    my $tight = Selecto::API::EngineHandler->new(max_offset => 10);
    is(code_of(sub { $tight->query($engine, {select => ['id'], offset => 11}) }), 'invalid_api_query', 'max_offset is configurable');
};

sub work_order_domain {
    my (%o) = @_;
    return Selecto::Domain->parse({
        schema_version => 3,
        name => 'Work_Orders',
        label => 'Work Orders',
        domain_version => '1',
        ( $o{all_tenants} ? ( tenants => 'all' ) : () ),
        source => {
            %{relation('work_orders',
                id => {type => 'integer', write => ['insert']},
                site_id => 'integer',
                title => {type => 'string', write => ['insert', 'update']},
                state => {type => 'string', write => ['insert', 'update']})},
            rows => $o{shared} ? 'shared' : { tenant => 'site_id' },
        },
        ( $o{all_tenants} ? () : ( writes => {
            insert => {},
            update => { bulk => JSON::PP::true },
            upsert => { conflict_targets => [ $o{shared} ? ['id'] : ['site_id', 'id'] ] },
            delete => {},
        } ) ),
    });
}

sub work_order_dbh {
    my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    $dbh->do('CREATE TABLE work_orders (id integer primary key, site_id integer not null, title text not null, state text)');
    $dbh->do(q{INSERT INTO work_orders VALUES (1, 10, 'mine', 'done'), (2, 20, 'theirs', 'done'), (3, 10, 'mine too', 'done')});
    return $dbh;
}

SKIP: {
    skip 'DBD::SQLite is not installed', 5 unless eval { require DBD::SQLite; 1 };

    subtest 'public surfaces require a tenant boundary, not any host predicate' => sub {
        my $dbh = work_order_dbh();
        my $adapter = Selecto->adapter(sqlite => (dbh => $dbh));
        my $E = 'Selecto::Expression';
        my $engine_for = sub {
            my ($predicate, %args) = @_;
            my $domain = work_order_domain(scoped => $args{scoped});
            $domain = $domain->with_required_predicate($predicate) if defined $predicate;
            return Selecto::Engine->new(domain => $domain, adapter => $adapter,
                ($args{tenant} ? (scope => {tenant => $args{tenant}}) : ()));
        };
        my $update = sub {
            my ($engine, $id) = @_;
            return code_of(sub { $handler->write($engine, {operation => 'update', assignments => {title => 'x'},
                filters => [{field => 'id', op => 'eq', value => $id}]}) });
        };
        my $read = sub { my ($engine) = @_; code_of(sub { $handler->query($engine, {select => ['id']}) }) };

        my %boundary = (
            'a status predicate' => [$E->eq('state', 'done'), 'missing_tenant_scope'],
            'an id predicate' => [$E->eq('id', 2), 'missing_tenant_scope'],
            'an OR with the tenant' => [$E->any($E->eq('site_id', 10), $E->eq('id', 2)), 'missing_tenant_scope'],
            'a negated tenant' => [$E->not($E->eq('site_id', 20)), 'missing_tenant_scope'],
            'a tenant equality' => [$E->eq('site_id', 10), 'ok'],
            'a tenant IN list' => [$E->in('site_id', [10]), 'ok'],
            'a tenant equality beneath AND' => [$E->all($E->eq('state', 'done'), $E->eq('site_id', 10)), 'ok'],
        );
        for my $name (sort keys %boundary) {
            my ($predicate, $expected) = @{$boundary{$name}};
            is($read->($engine_for->($predicate)), $expected, "API query under $name: $expected");
            # In Domain v3, source.rows = { tenant => 'site_id' } always enforces
            # writes.scope.tenant via trusted context (never read predicate alone).
            is($update->($engine_for->($predicate), 1), 'missing_tenant_scope',
                "API write under $name without trusted engine scope is refused");
        }
        is($update->($engine_for->($E->eq('site_id', 10), tenant => 10), 1), 'ok',
            'API write with matching trusted engine tenant and predicate succeeds');
        is($dbh->selectrow_array('SELECT title FROM work_orders WHERE id = 2'), 'theirs',
            'no refused write touched the other tenant');

        # In Domain v3, source.rows = { tenant => 'site_id' } automatically
        # enforces write tenant scope from trusted context.
        is($read->($engine_for->(undef, tenant => 10)), 'ok', 'an engine tenant is a read boundary');
        is($update->($engine_for->(undef, tenant => 10), 1), 'ok',
            'an engine tenant on a tenanted v3 domain is a write boundary');
        is(code_of(sub { $handler->write($engine_for->($E->eq('site_id', 10), tenant => 10), {operation => 'upsert',
            assignments => {id => 1, title => 'x'}, conflict_target => ['site_id', 'id'], upsert_update_fields => ['title']}) }),
            'query_enforcement_unsupported_operation', 'upsert stays refused under a tenant predicate');
    };

    subtest 'an engine tenant scopes reads as well as writes' => sub {
        my $dbh = work_order_dbh();
        my $adapter = Selecto->adapter(sqlite => (dbh => $dbh));
        my $site_ids = sub { [sort map { $_->[1] } @{$_[0]->{rows}}] };
        my $engine = Selecto::Engine->new(domain => work_order_domain(scoped => 1),
            adapter => $adapter, scope => {tenant => 10});
        is_deeply($site_ids->($engine->all($engine->query->select('id', 'site_id'))), [10, 10],
            'engine->all returns only the trusted tenant');
        is_deeply($site_ids->($handler->query($engine, {select => ['id', 'site_id']})), [10, 10],
            'the API query handler returns only the trusted tenant');
        like($engine->compile($engine->query->select('id'))->sql, qr/site_id/,
            'compiled SQL carries the tenant condition');

        my $same = Selecto::Engine->new(adapter => $adapter, scope => {tenant => 10},
            domain => work_order_domain()->with_required_predicate(Selecto::Expression->eq('site_id', 10)));
        is_deeply($site_ids->($same->all($same->query->select('id', 'site_id'))), [10, 10],
            'a required predicate naming the same tenant still reads');
        my $other = Selecto::Engine->new(adapter => $adapter, scope => {tenant => 10},
            domain => work_order_domain()->with_required_predicate(Selecto::Expression->eq('site_id', 20)));
        is(code_of(sub { $other->all($other->query->select('id')) }), 'tenant_mismatch',
            'a required predicate naming another tenant is refused, not read as empty');
        my $outside = Selecto::Engine->new(adapter => $adapter, scope => {tenant => 10},
            domain => work_order_domain()->with_required_predicate(Selecto::Expression->in('site_id', [20, 30])));
        is(code_of(sub { $outside->all($outside->query->select('id')) }), 'tenant_mismatch',
            'an in-list that excludes the engine tenant is refused');

        my $unscoped_all = Selecto::Engine->new(domain => work_order_domain(all_tenants => 1), adapter => $adapter);
        is(scalar @{$unscoped_all->all($unscoped_all->query->select('id'))->{rows}}, 3,
            'a tenants => all domain without scope spans tenants');
        my $unscoped = Selecto::Engine->new(domain => work_order_domain(), adapter => $adapter);
        is(code_of(sub { $handler->query($unscoped, {select => ['id']}) }), 'missing_tenant_scope',
            'the API query handler refuses a tenanted domain with no tenant boundary');
        my $rescoped = $unscoped->with_scope(tenant => 20);
        is_deeply($site_ids->($rescoped->all($rescoped->query->select('id', 'site_id'))), [20],
            'with_scope applies the new tenant to reads');
        is(scalar @{$unscoped_all->all($unscoped_all->query->select('id'))->{rows}}, 3,
            'with_scope leaves the original engine unchanged');
    };

    subtest 'engine writes honor the domain required predicate' => sub {
        my $dbh = work_order_dbh();
        my $domain = work_order_domain()->with_required_predicate(Selecto::Expression->eq('site_id', 10));
        my $engine = Selecto::Engine->new(domain => $domain, adapter => Selecto->adapter(sqlite => (dbh => $dbh)), scope => {tenant => 10});
        my $update = sub {
            my ($id) = @_;
            return Selecto::Write::Command->new(operation => 'update', relation => 'work_orders',
                assignments => {title => 'changed'}, predicate => Selecto::Expression->eq('id', $id));
        };
        is(code_of(sub { $engine->execute_write($update->(2)) }), 'cardinality_mismatch', 'row outside the predicate is not updated');
        is($dbh->selectrow_array('SELECT title FROM work_orders WHERE id = 2'), 'theirs', 'other site row is intact');
        is(code_of(sub { $engine->execute_write($update->(1)) }), 'ok', 'row inside the predicate is updated');
        is(code_of(sub { $engine->execute_write(Selecto::Write::Command->new(operation => 'delete', relation => 'work_orders',
            predicate => Selecto::Expression->eq('id', 2))) }), 'cardinality_mismatch', 'delete outside the predicate fails');
        is(code_of(sub { $engine->execute_write(Selecto::Write::Command->new(operation => 'upsert', relation => 'work_orders',
            assignments => {id => 2, title => 'x', site_id => 10},
            metadata => {conflict_target => ['site_id', 'id'], upsert_update_fields => ['title']})) }),
            'query_enforcement_unsupported_operation', 'upsert is refused under a required predicate');

        # Without a tenant_field the required predicate still guards writes:
        # every required predicate is a write guard, deliberately beyond the
        # shared protocol's earlier read-scope-only rule.
        my $guarded = work_order_domain(shared => 1)
            ->with_required_predicate(Selecto::Expression->eq('site_id', 10));
        my $plain = Selecto::Engine->new(domain => $guarded, adapter => Selecto->adapter(sqlite => (dbh => $dbh)));
        is(code_of(sub { $plain->execute_write($update->(2)) }), 'cardinality_mismatch',
            'a required predicate without tenant_field also guards writes');
        is($dbh->selectrow_array('SELECT title FROM work_orders WHERE id = 2'), 'theirs', 'other site row is still intact');
        is(code_of(sub { $plain->execute_write($update->(3)) }), 'ok', 'a row inside it is still writable');
    };

    subtest 'API writes accept an engine-held tenant scope' => sub {
        my $dbh = work_order_dbh();
        my $engine = Selecto::Engine->new(domain => work_order_domain(scoped => 1),
            adapter => Selecto->adapter(sqlite => (dbh => $dbh)), scope => {tenant => 10});
        is(code_of(sub { $handler->write($engine, {operation => 'update', assignments => {title => 'api'},
            filters => [{field => 'id', op => 'eq', value => 1}]}) }), 'ok', 'engine-scoped write is accepted');
        is(code_of(sub { $handler->write($engine, {operation => 'update', assignments => {title => 'api'},
            filters => [{field => 'id', op => 'eq', value => 2}]}) }), 'cardinality_mismatch', 'other tenant row is not matched');
        my $unscoped = Selecto::Engine->new(domain => work_order_domain(scoped => 1),
            adapter => Selecto->adapter(sqlite => (dbh => $dbh)));
        is(code_of(sub { $handler->write($unscoped, {operation => 'update', assignments => {title => 'api'},
            filters => [{field => 'id', op => 'eq', value => 1}]}) }), 'missing_tenant_scope', 'an engine without a tenant still fails closed');
    };

    subtest 'API cardinality errors do not report matched row counts' => sub {
        my $dbh = work_order_dbh();
        my $engine = Selecto::Engine->new(domain => work_order_domain(scoped => 1),
            adapter => Selecto->adapter(sqlite => (dbh => $dbh)), scope => {tenant => 10});
        my $api = Selecto::API->new(domain => $engine->domain);
        my $write = sub {
            my ($body) = @_;
            my $out;
            return eval { $out = $handler->write($engine, $body); 1 } ? ['ok', $out]
                : ['error', {code => $@->code, message => $@->message, details => $@->details, status => 422}];
        };
        my $response = $api->request({method => 'POST', path => '/api/v1/selecto/write',
            body => {operation => 'update', assignments => {title => 'x'},
                filters => [{field => 'state', op => 'eq', value => 'done'}], expected_count => 1}},
            {write => $write});
        my $body = JSON::PP->new->decode($response->{body});
        is($body->{error}{code}, 'cardinality_mismatch', 'mismatch is reported');
        ok(!exists $body->{error}{details}{actual}, 'actual row count is withheld');
        is($body->{error}{details}{expected}, 1, 'expected count is still reported');
    };
}

done_testing;
