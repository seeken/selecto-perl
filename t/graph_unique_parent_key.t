use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use JSON::PP ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Engine ();
use Selecto::Expression ();
use Selecto::Write ();

# In Domain v3, an owned child association MUST bind on the parent's whole primary key
# (`owned_key_not_primary` refused at load time otherwise), and under a tenant-bounded
# root an owned child cannot declare `rows => 'shared'` (`ownership_contradiction`).
# Binding on the parent's primary key (`id`) with `rows => 'owned'` or `{ tenant => 'tenant_id' }`
# loads cleanly and keeps writes confined to the caller's tenant.

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

my $T = JSON::PP::true;

my @backends = (['sqlite', sub {
    return DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
}]);
my $url = $ENV{SELECTO_PERL_TEST_POSTGRES_URL};
my ($user, $host, $port, $db) = defined($url) ? $url =~ m{\Apostgres(?:ql)?://([^:@/]+)\@([^:/]+):(\d+)/([^?]+)} : ();
push @backends, ['postgresql', sub {
    my $dbh = DBI->connect("dbi:Pg:dbname=$db;host=$host;port=$port", $user, '',
        {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    $dbh->do('SET client_min_messages TO warning');
    return $dbh;
}] if $db && eval { require DBD::Pg; 1 };

sub error_of {
    my ($code) = @_;
    return undef if eval { $code->(); 1 };
    return $@;
}

sub orders_doc {
    my ($t, %o) = @_;
    my $parent_key = $o{parent_key} // 'code';
    my $child_key  = $o{child_key}  // 'item_code';
    my $parts_rows = $o{parts_rows} // 'owned';

    my %parts_cols = (
        id => { type => 'integer' },
        $child_key => { type => $o{code_type} // 'string' },
        note => { type => 'string', write => ['update'] },
        ( ref($parts_rows) eq 'HASH' ? ( tenant_id => { type => 'integer' } ) : () ),
    );

    my %items_cols = (
        id       => { type => 'integer' },
        order_id => { type => 'integer' },
        code     => { type => 'string' },
        status   => { type => 'string', write => ['update'] },
    );

    return {
        schema_version => 3,
        name => 'Orders',
        source => {
            source_table => $t->{orders},
            primary_key  => 'id',
            rows         => { tenant => 'tenant_id' },
            field_order  => [qw(id tenant_id title)],
            columns      => {
                id        => { type => 'integer' },
                tenant_id => { type => 'integer' },
                title     => { type => 'string', write => ['update'] },
            },
            associations => {
                items => {
                    to          => 'items',
                    on          => { id => 'order_id' },
                    join        => 'left',
                    cardinality => 'many',
                    owned       => $T,
                    write       => ['update'],
                },
            },
        },
        schemas => {
            items => {
                source_table => $t->{items},
                primary_key  => 'id',
                rows         => 'owned',
                field_order  => [qw(id order_id code status)],
                columns      => \%items_cols,
                ( $o{unique_code} ? ( unique_keys => { by_code => ['code'] } ) : () ),
                associations => {
                    parts => {
                        to          => 'parts',
                        on          => { $parent_key => $child_key },
                        join        => 'left',
                        cardinality => 'many',
                        owned       => $T,
                        write       => ['update'],
                    },
                },
            },
            parts => {
                source_table => $t->{parts},
                primary_key  => 'id',
                rows         => $parts_rows,
                field_order  => [ sort keys %parts_cols ],
                columns      => \%parts_cols,
            },
        },
        writes => {
            update => {},
        },
    };
}

for my $backend (@backends) {
    my ($name, $connect) = @$backend;
    subtest "unique graph parent keys on $name" => sub {
        my $dbh = $connect->();
        my $suffix = $$ . '_' . int(rand(1_000_000));
        my %t = map { ($_ => "selecto_upk_${_}_$suffix") } qw(orders items parts);
        $dbh->do("CREATE TABLE $t{orders} (id integer primary key, tenant_id integer, title text)");
        $dbh->do("CREATE TABLE $t{items} (id integer primary key, order_id integer, tenant_id integer, code text, status text)");
        $dbh->do("CREATE TABLE $t{parts} (id integer primary key, item_id integer, item_code text, tenant_id integer, note text)");
        $dbh->do("INSERT INTO $t{orders} VALUES (1, 7, 'mine'), (2, 8, 'theirs')");
        $dbh->do("INSERT INTO $t{items} VALUES (11, 1, 7, 'X', 'new'), (21, 2, 8, 'X', 'new')");
        $dbh->do("INSERT INTO $t{parts} VALUES (80, 11, 'X', 7, 'my part'), (90, 21, 'X', 8, 'their part')");
        my $adapter = Selecto->adapter($name => (dbh => $dbh));
        my $part = sub { my ($id) = @_; ($dbh->selectrow_array("SELECT note FROM $t{parts} WHERE id = $id"))[0] };

        # 1. Non-primary parent key is refused at load time even with unique_keys on code.
        for my $case (['a non-unique code', 0], ['a code with unique_keys', 1]) {
            my ($label, $uk) = @$case;
            my $err = error_of(sub {
                Selecto::Domain->parse(orders_doc(\%t, parent_key => 'code', child_key => 'item_code', unique_code => $uk));
            });
            is($err && blessed($err) && $err->code, 'invalid_domain', "$label parent_key is refused at load time");
            like($err && $err->message, qr/\bowned_key_not_primary\b/, "$label: reports owned_key_not_primary");
        }

        # 2. Owned grandchild with rows => 'shared' under tenant hierarchy is refused at load time.
        my $shared_err = error_of(sub {
            Selecto::Domain->parse(orders_doc(\%t, parent_key => 'id', child_key => 'item_id', code_type => 'integer', parts_rows => 'shared'));
        });
        is($shared_err && blessed($shared_err) && $shared_err->code, 'invalid_domain',
            'owned grandchild with rows => shared is refused at load time');
        like($shared_err && $shared_err->message, qr/\bownership_contradiction\b/,
            'reports ownership_contradiction');

        # 3. Binding on parent primary key (`id`) with `rows => 'owned'` or `{ tenant => 'tenant_id' }` loads and confines writes.
        for my $rows_spec (['owned', 'owned'], ['tenant-scoped', { tenant => 'tenant_id' }]) {
            my ($label, $spec) = @$rows_spec;
            my $dom = Selecto::Domain->parse(orders_doc(\%t, parent_key => 'id', child_key => 'item_id', code_type => 'integer', parts_rows => $spec));
            my $engine = Selecto::Engine->new(domain => $dom, adapter => $adapter, scope => { tenant => 7 });

            # Attempt to update tenant 8's part through tenant 7's item fails closed.
            my $cross_graph = Selecto::Write::Graph->new(nodes => [
                {id => 'order', command => Selecto::Write::Command->new(operation => 'update', relation => $t{orders},
                    assignments => {title => 'touched'}, predicate => Selecto::Expression->eq('id', 1), expected_count => 1)},
                {id => 'item', command => Selecto::Write::Command->new(operation => 'update', relation => $t{items},
                    assignments => {status => 'seen'}, predicate => Selecto::Expression->eq('id', 11), expected_count => 1),
                    bindings => [{field => 'order_id', from => 'order', key => 'id'}]},
                {id => 'part', command => Selecto::Write::Command->new(operation => 'update', relation => $t{parts},
                    assignments => {note => 'pwned'}, predicate => Selecto::Expression->eq('id', 90), expected_count => 1),
                    bindings => [{field => 'item_id', from => 'item', key => 'id'}]},
            ]);
            my $err = error_of(sub { $engine->execute_graph($cross_graph) });
            ok(defined($err) && blessed($err), "$label: cross-tenant grandchild update is refused");
            is($part->(90), 'their part', "$label: tenant 8's part is untouched");

            # Updating tenant 7's own part succeeds.
            my $own_graph = Selecto::Write::Graph->new(nodes => [
                {id => 'order', command => Selecto::Write::Command->new(operation => 'update', relation => $t{orders},
                    assignments => {title => 'touched'}, predicate => Selecto::Expression->eq('id', 1), expected_count => 1)},
                {id => 'item', command => Selecto::Write::Command->new(operation => 'update', relation => $t{items},
                    assignments => {status => 'seen'}, predicate => Selecto::Expression->eq('id', 11), expected_count => 1),
                    bindings => [{field => 'order_id', from => 'order', key => 'id'}]},
                {id => 'part', command => Selecto::Write::Command->new(operation => 'update', relation => $t{parts},
                    assignments => {note => "updated-$label"}, predicate => Selecto::Expression->eq('id', 80), expected_count => 1),
                    bindings => [{field => 'item_id', from => 'item', key => 'id'}]},
            ]);
            is(error_of(sub { $engine->execute_graph($own_graph) }), undef, "$label: own grandchild update succeeds");
            is($part->(80), "updated-$label", "$label: own part updated");
            is($part->(90), 'their part', "$label: tenant 8's part still untouched");
        }

        $dbh->do("DROP TABLE $t{$_}") for qw(parts items orders);
    };
}

done_testing;
