use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use JSON::PP ();
use Selecto;

# Join types right and full. RIGHT and FULL keep the target's unmatched rows:
# the target's own restrictions (association where, tenant bounds) filter it
# before the join, the adapter must have the join, and bridges cannot use one.

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

{
    package Local::NoFullJoin;
    our @ISA = ('Selecto::SQLite');
    sub supports { my ($self, $feature) = @_; return 0 if $feature eq 'full_join'; return $self->SUPER::supports($feature) }
}

sub domain {
    my (%opts) = @_;
    my $rows = $opts{shared} ? 'shared' : { tenant => 'tenant_id' };
    return {
        schema_version => 3,
        name           => 'Orders',
        source         => {
            source_table => 'oj_orders',
            primary_key  => 'id',
            field_order  => [qw(id customer_id tenant_id)],
            rows         => $rows,
            columns      => {
                id          => { type => 'integer' },
                customer_id => { type => 'integer' },
                tenant_id   => { type => 'integer' },
            },
            associations => {
                customer => {
                    to          => 'customers',
                    on          => { customer_id => 'id' },
                    join        => $opts{type} // 'left',
                    cardinality => 'one',
                    where       => [ [ 'eq', 'active', 1 ] ],
                },
            },
        },
        schemas => {
            customers => {
                source_table => 'oj_customers',
                primary_key  => 'id',
                field_order  => [qw(id name active tenant_id)],
                rows         => $rows,
                columns      => {
                    id        => { type => 'integer' },
                    name      => { type => 'string' },
                    active    => { type => 'integer' },
                    tenant_id => { type => 'integer' },
                },
            },
        },
    };
}
sub caught { my ($run) = @_; return eval { $run->(); 1 } ? undef : $@ }

my @backends = (['sqlite', sub { DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0}) }]);
my $url = $ENV{SELECTO_PERL_TEST_POSTGRES_URL};
my ($user, $host, $port, $db) = defined($url) ? $url =~ m{\Apostgres(?:ql)?://([^:@/]+)\@([^:/]+):(\d+)/([^?]+)} : ();
push @backends, ['postgresql', sub {
    my $dbh = DBI->connect("dbi:Pg:dbname=$db;host=$host;port=$port", $user, '', {RaiseError => 1, PrintError => 0});
    $dbh->do('SET client_min_messages TO warning');
    return $dbh;
}] if $db && eval { require DBD::Pg; 1 };

for my $backend (@backends) {
    my ($name, $connect) = @$backend;
    subtest "$name rows" => sub {
        my $dbh = $connect->();
        $dbh->do($_) for 'DROP TABLE IF EXISTS oj_orders', 'DROP TABLE IF EXISTS oj_customers',
            'CREATE TABLE oj_orders (id INTEGER PRIMARY KEY, customer_id INTEGER, tenant_id INTEGER)',
            'CREATE TABLE oj_customers (id INTEGER PRIMARY KEY, name TEXT, active INTEGER, tenant_id INTEGER)',
            'INSERT INTO oj_orders VALUES (1, 1, 7), (2, 2, 7), (3, NULL, 7), (4, 9, 7), (5, 1, 8)',
            q{INSERT INTO oj_customers VALUES (1, 'ann', 1, 7), (2, 'bob', 0, 7), (3, 'cy', 1, 7), (4, 'di', 0, 7), (5, 'eve', 1, 8)};
        my $adapter = Selecto->adapter($name => (default_timezone => 'UTC', dbh => $dbh));
        my %tenant = (
            left  => [[1, 'ann'], [2, undef], [3, undef], [4, undef]],
            inner => [[1, 'ann']],
            right => [[undef, 'cy'], [1, 'ann']],
            full  => [[undef, 'cy'], [1, 'ann'], [2, undef], [3, undef], [4, undef]],
        );
        my %open = (
            left  => [[1, 'ann'], [2, undef], [3, undef], [4, undef], [5, 'ann']],
            inner => [[1, 'ann'], [5, 'ann']],
            right => [[undef, 'cy'], [undef, 'eve'], [1, 'ann'], [5, 'ann']],
            full  => [[undef, 'cy'], [undef, 'eve'], [1, 'ann'], [2, undef], [3, undef], [4, undef], [5, 'ann']],
        );
        my $rows = sub {
            my ($engine) = @_;
            return [sort { ($a->[0] // -1) <=> ($b->[0] // -1) || ($a->[1] // '') cmp ($b->[1] // '') }
                map { [defined($_->[0]) ? 0 + $_->[0] : undef, $_->[1]] }
                @{$engine->all($engine->query->select('id', 'customer.name'))->{rows}}];
        };
        for my $type (qw(left inner right full)) {
            my $engine = Selecto::Engine->new(domain => Selecto::Domain->parse(domain(type => $type)),
                adapter => $adapter)->with_tenant(7);
            is_deeply($rows->($engine), $tenant{$type}, "$type join under a tenant");
            my $open = Selecto::Engine->new(domain => Selecto::Domain->parse(domain(type => $type, shared => 1)), adapter => $adapter);
            is_deeply($rows->($open), $open{$type}, "$type join without a tenant: inactive customers never appear");
        }
        # The name of the preserving edge sorts before the mandatory one.
        # The two active customers therefore survive even when no order does.
        for my $type (qw(right full)) {
            my $doc = domain(type => $type);
            $doc->{source}{associations}{required} = {
                to => 'customers', on => { customer_id => 'id' }, join => 'inner',
                cardinality => 'one', where => [ [ 'eq', 'active', 0 ] ],
            };
            my $engine = Selecto::Engine->new(domain => Selecto::Domain->parse($doc),
                adapter => $adapter)->with_tenant(7);
            my $result = $engine->all($engine->query->select('id', 'customer.name', 'required.name'))->{rows};
            my @sorted = sort { ($a->[1] // '') cmp ($b->[1] // '') } @$result;
            my @expected = ([undef, 'ann', undef], [undef, 'cy', undef]);
            unshift @expected, [2, undef, 'bob'] if $type eq 'full';
            is_deeply(\@sorted, \@expected, "$type preserves targets even when the inner path sorts last");
        }

        my $two = domain(type => 'right');
        $two->{source}{associations}{second} = {
            to => 'customers', on => { customer_id => 'id' }, join => 'right',
            cardinality => 'one', where => [ [ 'eq', 'active', 0 ] ],
        };
        my $both = Selecto::Engine->new(domain => Selecto::Domain->parse($two),
            adapter => $adapter)->with_tenant(7);
        my $unmatched = $both->all($both->query->select('id', 'customer.name', 'second.name'))->{rows};
        is_deeply([sort map { join '/', map { $_ // '-' } @$_ } @$unmatched],
            [qw(-/-/bob -/-/di -/ann/- -/cy/-)], 'right siblings preserve their own unmatched rows');

        my $scoped = domain(type => 'full');
        $scoped->{source}{rows}{site} = 'id';
        $scoped->{schemas}{customers}{rows}{site} = 'id';
        my $site = Selecto::Engine->new(domain => Selecto::Domain->parse($scoped),
            adapter => $adapter, scope => {tenant => 7, site => 1});
        is_deeply($rows->($site), [[1, 'ann']], 'unmatched rows of other sites remain outside the caller scope');
        $dbh->do($_) for 'DROP TABLE oj_orders', 'DROP TABLE oj_customers';
    };
}

my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0});
$dbh->do('CREATE TABLE oj_orders (id INTEGER PRIMARY KEY, customer_id INTEGER, tenant_id INTEGER)');
$dbh->do('CREATE TABLE oj_customers (id INTEGER PRIMARY KEY, name TEXT, active INTEGER, tenant_id INTEGER)');

subtest 'an adapter without the join refuses before SQL' => sub {
    my $statements = 0;
    my $count = sub { $statements++; return };
    my $adapter = bless {%{Selecto->adapter(sqlite => (default_timezone => 'UTC', dbh => $dbh))}}, 'Local::NoFullJoin';
    my $engine = Selecto::Engine->new(domain => Selecto::Domain->parse(domain(type => 'full')), adapter => $adapter)
        ->with_tenant(7);
    local $dbh->{Callbacks} = {prepare => $count, prepare_cached => $count, do => $count};
    my $error = caught(sub { $engine->all($engine->query->select('id', 'customer.name')) });
    is($error && $error->code, 'unsupported_feature', 'FULL JOIN refuses');
    is($statements, 0, 'no statement reached the driver');
    my $right = Selecto::Engine->new(domain => Selecto::Domain->parse(domain(type => 'right')), adapter => $adapter)
        ->with_tenant(7);
    ok(!caught(sub { $right->all($right->query->select('id', 'customer.name')) }), 'RIGHT JOIN still runs');
};

subtest 'domain refusals' => sub {
    my $through = domain(type => 'right');
    delete $through->{source}{associations}{customer}{on};
    $through->{source}{associations}{customer}{through} = {
        schema => 'links',
        from   => { id => 'order_id' },
        to     => { customer_id => 'id' },
    };
    $through->{schemas}{links} = {
        source_table => 'oj_links',
        primary_key  => 'id',
        field_order  => [qw(id order_id customer_id tenant_id)],
        rows         => { tenant => 'tenant_id' },
        columns      => {
            map { ($_ => {type => 'integer'}) } qw(id order_id customer_id tenant_id),
        },
    };
    delete $through->{source}{associations}{customer}{where};
    is(caught(sub { Selecto::Domain->parse($through) })->code, 'invalid_domain', 'a right join through a bridge refuses');
    my $legacy = domain(type => 'full');
    $legacy->{source}{associations}{customer}{join_strategy} = 'lateral_lookup';
    is(caught(sub { Selecto::Domain->parse($legacy) })->code, 'unknown_domain_key', 'v3 refuses join_strategy');
    is(caught(sub { Selecto::Domain->parse(domain(type => 'cross')) })->code, 'invalid_domain', 'other join types still refuse');
};

subtest 'document and runtime contract keep join type' => sub {
    my $parsed = Selecto::Domain->parse(domain(type => 'full'));
    is($parsed->as_document->{source}{associations}{customer}{join}, 'full', 'as_document keeps join type');
    is($parsed->as_contract->{joins}{customer}{type}, 'full', 'as_contract keeps compiled join type');
};

done_testing;
