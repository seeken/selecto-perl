use 5.034;
use strict;
use warnings;

use DBI;
use JSON::PP ();
use Test::More;

use Selecto;
use Selecto::Domain;
use Selecto::Engine;
use Selecto::Lookup;

my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {
    RaiseError => 1,
    AutoCommit => 1,
});

$dbh->do('CREATE TABLE sites (id INTEGER PRIMARY KEY, name TEXT NOT NULL, code TEXT NOT NULL, city TEXT NOT NULL, active INTEGER NOT NULL)');
$dbh->do('CREATE TABLE site_group (id INTEGER PRIMARY KEY, name TEXT NOT NULL)');
$dbh->do('CREATE TABLE site_group_member (site_id INTEGER NOT NULL, group_id INTEGER NOT NULL)');
$dbh->do('CREATE TABLE orders (id INTEGER PRIMARY KEY, ship_from_id INTEGER, ship_to_id INTEGER, hidden_site_id INTEGER, restricted_site_id INTEGER)');

$dbh->do("INSERT INTO site_group (id, name) VALUES (1, 'West'), (2, 'Central'), (3, 'Restricted')");
$dbh->do("INSERT INTO sites (id, name, code, city, active) VALUES
    (1, 'North Hub', 'NH', 'Denver', 1),
    (2, 'South Hub', 'SH', 'Austin', 1),
    (3, 'East Hub',  'EH', 'Boston', 0)");
$dbh->do("INSERT INTO site_group_member (site_id, group_id) VALUES (1, 1), (2, 2), (3, 3)");
$dbh->do("INSERT INTO orders (id, ship_from_id, ship_to_id, hidden_site_id, restricted_site_id) VALUES (10, 1, 2, 1, 1)");

my $site_choices = Selecto::Domain->parse({
    schema_version => 3,
    name           => 'site_choices',
    source         => {
        source_table => 'sites',
        rows         => 'shared',
        primary_key  => 'id',
        label_field  => 'name',
        lookup       => {
            search => ['name', 'code'],
            show   => ['code', 'city'],
        },
        columns => {
            id     => { type => 'integer' },
            name   => { type => 'string' },
            code   => { type => 'string' },
            city   => { type => 'string' },
            active => { type => 'boolean' },
        },
        associations => {
            memberships => {
                to          => 'site_group_member',
                cardinality => 'many',
                join        => 'left',
                on          => { id => 'site_id' },
            },
        },
    },
    schemas => {
        site_group_member => {
            source_table => 'site_group_member',
            rows         => 'shared',
            primary_key  => ['site_id', 'group_id'],
            columns      => {
                site_id  => { type => 'integer' },
                group_id => { type => 'integer' },
            },
            associations => {
                site_group => {
                    to          => 'site_group',
                    cardinality => 'one',
                    join        => 'left',
                    on          => { group_id => 'id' },
                },
            },
        },
        site_group => {
            source_table => 'site_group',
            rows         => 'shared',
            primary_key  => 'id',
            label_field  => 'name',
            columns      => {
                id   => { type => 'integer' },
                name => { type => 'string' },
            },
        },
    },
});

my $orders_domain = Selecto::Domain->parse({
    schema_version => 3,
    name           => 'orders',
    capabilities   => { ops_admin => { operations => ['read'] } },
    writes         => { update => {} },
    source         => {
        source_table => 'orders',
        rows         => 'shared',
        primary_key  => 'id',
        columns      => {
            id           => { type => 'integer' },
            ship_from_id => {
                type      => 'integer',
                write     => ['update'],
                refers_to => { schema => 'sites', where => [['eq', 'active', JSON::PP::true]] },
            },
            ship_to_id => {
                type      => 'integer',
                refers_to => 'sites',
            },
            hidden_site_id => {
                type      => 'integer',
                hidden    => JSON::PP::true,
                refers_to => 'sites',
            },
            restricted_site_id => {
                type       => 'integer',
                capability => 'ops_admin',
                refers_to  => 'sites',
            },
        },
    },
    schemas => {
        sites => {
            source_table => 'sites',
            rows         => 'shared',
            primary_key  => 'id',
            label_field  => 'name',
            lookup       => { domain => 'site_choices' },
            columns      => {
                id     => { type => 'integer' },
                name   => { type => 'string' },
                code   => { type => 'string' },
                city   => { type => 'string' },
                active => { type => 'boolean' },
            },
        },
    },
});

my $engine = Selecto::Engine->new(domain => $orders_domain, adapter => Selecto->adapter(sqlite => dbh => $dbh));

my %host_callers = (
    domains => [$site_choices],
    others  => {
        site_choices => {
            filters => [['exists', 'memberships', ['in', 'group_id', [1, 2]]]],
        },
    },
);

# 1. Filter mode allows both writable ship_from_id and read-only ship_to_id
my $desc_from = Selecto::Lookup->describe($engine, { column => 'ship_from_id' }, %host_callers, for_filter => 1);
ok(ref($desc_from) eq 'HASH' && $desc_from->{lookup}{search}, 'describe(for_filter) opens ship_from_id');
is($desc_from->{lookup}{domain}, 'site_choices', 'describe reports lookup.domain');

my $desc_to_filter = Selecto::Lookup->describe($engine, { column => 'ship_to_id' }, %host_callers, for_filter => 1);
ok(ref($desc_to_filter) eq 'HASH' && $desc_to_filter->{lookup}{search}, 'describe(for_filter) opens non-writable ship_to_id');

my $desc_to_write = Selecto::Lookup->describe($engine, { column => 'ship_to_id' }, %host_callers);
is($desc_to_write, undef, 'describe(write mode) does not open non-writable ship_to_id');

# 2. Execute filter lookup returns only sites in groups 1 and 2 with show columns
my $res = Selecto::Lookup->execute($engine, {
    format         => 'selecto.lookup',
    format_version => 1,
    for            => { column => 'ship_from_id' },
    search         => 'Hub',
    limit          => 10,
}, %host_callers, for_filter => 1);

my @keys = map { $_->{key} } @{$res->{rows}};
is_deeply(\@keys, [1, 2], 'lookup.domain host filter returns sites in groups 1 and 2 only');
is($res->{rows}[0]{label}, 'North Hub', 'first result label');
is_deeply($res->{rows}[0]{show}, { code => 'NH', city => 'Denver' }, 'show columns returned');

# 3. Non-writable ship_to_id succeeds with for_filter => 1, refused without it
my $res_to = Selecto::Lookup->execute($engine, {
    format         => 'selecto.lookup',
    format_version => 1,
    for            => { column => 'ship_to_id' },
    search         => 'Hub',
    limit          => 10,
}, %host_callers, for_filter => 1);
is_deeply([map { $_->{key} } @{$res_to->{rows}}], [1, 2], 'ship_to_id filter lookup returns groups 1 and 2');

eval {
    Selecto::Lookup->execute($engine, {
        format         => 'selecto.lookup',
        format_version => 1,
        for            => { column => 'ship_to_id' },
        search         => 'Hub',
    }, %host_callers);
};
my $err = $@;
ok(ref($err) && $err->isa('Selecto::Error') && $err->code eq 'operation_forbidden',
    'ship_to_id refused without for_filter');

# 4. Missing host caller context for site_choices closes describe and refuses execute
is(Selecto::Lookup->describe($engine, { column => 'ship_from_id' }, for_filter => 1), undef,
    'describe returns undef without host caller context for lookup.domain');
eval {
    Selecto::Lookup->execute($engine, {
        format         => 'selecto.lookup',
        format_version => 1,
        for            => { column => 'ship_from_id' },
        search         => 'Hub',
    }, for_filter => 1);
};
$err = $@;
ok(ref($err) && $err->isa('Selecto::Error') && $err->code eq 'operation_forbidden',
    'execute refused without host caller context for lookup.domain');

# 5. Hidden column and capability-gated column are refused
is(Selecto::Lookup->describe($engine, { column => 'hidden_site_id' }, %host_callers, for_filter => 1), undef,
    'hidden column not offered');
eval {
    Selecto::Lookup->execute($engine, {
        format         => 'selecto.lookup',
        format_version => 1,
        for            => { column => 'hidden_site_id' },
        search         => 'Hub',
    }, %host_callers, for_filter => 1);
};
$err = $@;
ok(ref($err) && $err->isa('Selecto::Error') && $err->code eq 'operation_forbidden',
    'hidden column lookup refused');

is(Selecto::Lookup->describe($engine, { column => 'restricted_site_id' }, %host_callers, for_filter => 1), undef,
    'capability-gated column not offered without capability');
ok(Selecto::Lookup->describe($engine, { column => 'restricted_site_id' }, %host_callers, capabilities => ['ops_admin'], for_filter => 1),
    'capability-gated column offered when capability granted');

done_testing;
