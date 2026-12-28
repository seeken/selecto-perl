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
use Selecto::Query ();
use lib 't/lib';

# every hop pairs tenant columns by name in a two-column domain
# (source.tenant_field tenant_id, writes.scope.tenant site_id), not only the
# root hop. Nested hops and the domains a retarget rebuilds at its target
# had lost the root's write scope and paired positionally: an accounts hop
# (tenant_id) paired accounts.tenant_id = lines.site_id and a lines hop
# (site_id) paired lines.site_id = notes.tenant_id, so a tenant 7 read
# returned site 7's lines and tenant 5's notes. A hop now pairs only a
# tenant column of the same name on a hop chained to the root; a tenant_id
# relation reached otherwise is bound to the engine tenant (or the root's
# admitted set), and a site_id relation reached otherwise is refused with
# missing_tenant_scope. A retarget target carries each root conjunct only
# onto its same-named column.
#
# And an untenanted retarget hop (retarget to a shared bin) under a required
# predicate such as tenant_id IN (7, 8), with no engine tenant, carries the
# root's admitted set onto later tenant joins, collections and inline
# sources; before, they read every tenant.

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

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

my $x = 'Selecto::Expression';

sub code_of {
    my ($code) = @_;
    return 'ok' if eval { $code->(); 1 };
    my $error = $@;
    return blessed($error) && $error->isa('Selecto::Error') ? $error->code : "died: $error";
}
sub relation {
    my ($table, %types) = @_;
    return {
        source_table => $table,
        rows => 'shared',
        primary_key => 'id',
        field_order => [sort keys %types],
        columns => {
            map { ($_ => {type => $types{$_}}) } keys %types,
        },
    };
}
sub values_of {
    my ($rows, $index) = @_;
    my %seen = map { defined($_->[$index]) ? ($_->[$index] => 1) : () } @$rows;
    return [sort keys %seen];
}
sub collected {
    my ($rows, $field) = @_;
    return [sort map { my $c = $_->[1]; $c = JSON::PP::decode_json($c) unless ref $c; map { $_->{$field} } @$c } @$rows];
}

sub two_column {
    my ($t, %o) = @_;
    return {
        schema_version => 3,
        name => 'Orders',
        source => {
            %{relation($t->{orders}, id => 'integer', tenant_id => 'integer', site_id => 'integer', account_id => 'integer')},
            rows => { tenant => 'tenant_id', site => 'site_id' },
            associations => {
                account => {
                    to => 'account',
                    on => { account_id => 'id' },
                    join => 'left',
                    cardinality => 'one',
                },
                lines => {
                    to => 'line',
                    on => { id => 'order_id' },
                    join => 'left',
                    cardinality => 'many',
                },
            },
        },
        schemas => {
            account => {
                %{relation($t->{accounts}, id => 'integer', tenant_id => 'integer', name => 'string')},
                rows => { tenant => 'tenant_id' },
                associations => {
                    lines => {
                        to => 'line',
                        on => { id => 'account_id' },
                        join => 'left',
                        cardinality => 'many',
                    },
                },
            },
            line => {
                %{relation($t->{lines}, id => 'integer', order_id => 'integer', account_id => 'integer', tenant_id => 'integer', site_id => 'integer', code => 'string')},
                rows => { tenant => 'tenant_id', site => 'site_id' },
                associations => {
                    parts => {
                        to => 'part',
                        on => { id => 'line_id' },
                        join => 'left',
                        cardinality => 'many',
                    },
                    notes => {
                        to => 'note',
                        on => { id => 'line_id' },
                        join => 'left',
                        cardinality => 'many',
                    },
                },
            },
            part => {
                %{relation($t->{parts}, id => 'integer', line_id => 'integer', tenant_id => 'integer', site_id => 'integer', code => 'string')},
                rows => { tenant => 'tenant_id', site => 'site_id' },
            },
            note => {
                %{relation($t->{notes}, id => 'integer', line_id => 'integer', tenant_id => 'integer', body => 'string')},
                rows => { tenant => 'tenant_id' },
            },
        },
        writes => {
            update => {},
        },
        ($o{required} ? (required_filters => $o{required}) : ()),
    };
}

sub shared_hop {
    my ($t, %o) = @_;
    return {
        schema_version => 3,
        name => 'Customers',
        source => {
            %{relation($t->{customers}, id => 'integer', tenant_id => 'integer', bin_id => 'integer')},
            rows => { tenant => 'tenant_id' },
            associations => {
                bin => {
                    to => 'bin',
                    on => { bin_id => 'id' },
                    join => 'left',
                    cardinality => 'one',
                },
            },
        },
        schemas => {
            bin => {
                %{relation($t->{bins}, id => 'integer', label => 'string')},
                associations => {
                    notes => {
                        to => 'note',
                        on => { id => 'bin_id' },
                        join => 'left',
                        cardinality => 'many',
                    },
                },
                rows => 'shared',
            },
            note => {
                %{relation($t->{bin_notes}, id => 'integer', bin_id => 'integer', tenant_id => 'integer', body => 'string')},
                rows => { tenant => 'tenant_id' },
            },
        },
        ($o{required} ? (required_filters => $o{required}) : ()),
    };
}

for my $backend (@backends) {
    my ($name, $connect) = @$backend;
    subtest "every retarget hop pairs by name on $name" => sub {
        my $dbh = $connect->();
        my $adapter = Selecto->adapter($name => (dbh => $dbh));
        my $suffix = $$ . '_' . int(rand(1_000_000));
        my %t = map { ($_ => "selecto_l41b_${_}_$suffix") } qw(orders accounts lines parts notes customers bins bin_notes);
        $dbh->do("CREATE TABLE $t{orders} (id integer primary key, tenant_id integer, site_id integer, account_id integer)");
        $dbh->do("CREATE TABLE $t{accounts} (id integer primary key, tenant_id integer, name text)");
        $dbh->do("CREATE TABLE $t{lines} (id integer primary key, order_id integer, account_id integer, tenant_id integer, site_id integer, code text)");
        $dbh->do("CREATE TABLE $t{parts} (id integer primary key, line_id integer, tenant_id integer, site_id integer, code text)");
        $dbh->do("CREATE TABLE $t{notes} (id integer primary key, line_id integer, tenant_id integer, body text)");
        # Tenant 7's order 1 is at site 5. Line 2 and part 2 are at site 7
        # (tenant 8's); note 3 belongs to tenant 5, the site's number.
        $dbh->do("INSERT INTO $t{orders} VALUES (1, 7, 5, 1), (2, 8, 7, 2)");
        $dbh->do("INSERT INTO $t{accounts} VALUES (1, 7, 'account 7'), (2, 8, 'account 8')");
        $dbh->do("INSERT INTO $t{lines} VALUES (1, 1, 1, 7, 5, 'site 5 line'), (2, 1, 1, 7, 7, 'site 7 line')");
        $dbh->do("INSERT INTO $t{parts} VALUES (1, 1, 7, 5, 'site 5 part'), (2, 1, 7, 7, 'site 7 part')");
        $dbh->do("INSERT INTO $t{notes} VALUES (1, 1, 7, 'tenant 7 note'), (2, 1, 8, 'tenant 8 note'), (3, 1, 5, 'tenant 5 note')");

        for my $case (
            ['engine tenant 7, site 5', tenant => 7, site => 5],
            ['engine tenant 7, site 5, required tenant_id IN (7, 8)', tenant => 7, site => 5, required => [['in', 'tenant_id', [7, 8]]]],
        ) {
            my ($label, %o) = @$case;
            my $e = Selecto::Engine->new(domain => Selecto::Domain->parse(two_column(\%t, %o)), adapter => $adapter,
                scope => {tenant => $o{tenant}, site => $o{site}});
            # A refusal reads as its error code, so every check runs.
            my $read = sub {
                my ($q, $i) = @_;
                my $values;
                my $code = code_of(sub { $values = values_of($e->all($q)->{rows}, $i // 0) });
                return $code eq 'ok' ? $values : [$code];
            };
            my $collect = sub {
                my ($q) = @_;
                my $values;
                my $code = code_of(sub { $values = collected($e->all($q)->{rows}, 'body') });
                return $code eq 'ok' ? $values : [$code];
            };
            # Chained by name: root -> lines (site_id) -> parts (site_id).
            is_deeply($read->($e->query->select('lines.parts.code')), ['site 5 part'], "$label: a site_id hop under a site_id hop pairs by name");
            is_deeply($read->($e->query->retarget('lines.parts')->select('code')), ['site 5 part'], "$label: retarget lines.parts");
            is_deeply($read->($e->query->retarget('lines')->select('id', 'parts.code'), 1), ['site 5 part'],
                "$label: retarget lines, then parts.code");
            # A tenant_id relation under a site_id hop is bound to the engine
            # tenant, never paired lines.site_id = notes.tenant_id.
            is_deeply($read->($e->query->select('lines.notes.body')), ['tenant 7 note'], "$label: a tenant_id hop under a site_id hop");
            is_deeply($read->($e->query->retarget('lines.notes')->select('body')), ['tenant 7 note'], "$label: retarget lines.notes");
            is_deeply($read->($e->query->retarget('lines')->select('id', 'notes.body'), 1), ['tenant 7 note'],
                "$label: retarget lines, then notes.body");
            is_deeply($collect->($e->query->retarget('lines')->select('id', $x->related_collection('notes', ['body'])->as('n'))),
                ['tenant 7 note'], "$label: retarget lines, then a notes collection");
            # A site_id relation under a tenant_id hop has no by-name chain (unless site scope is bound).
            is_deeply($read->($e->query->retarget('account')->select('name')), ['account 7'],
                "$label: a tenant_id target carries only the tenant_id bound");
        }
        my $site = Selecto::Engine->new(domain => Selecto::Domain->parse(two_column(\%t, required => [['eq', 'site_id', 5]])),
            adapter => $adapter, scope => {tenant => 7, site => 5});
        is_deeply(values_of($site->all($site->query->retarget('account')->select('name'))->{rows}, 0), ['account 7'],
            'a site_id conjunct is never carried onto a tenant_id target');
        is_deeply(values_of($site->all($site->query->retarget('lines')->select('code'))->{rows}, 0), ['site 5 line'],
            'a site_id target carries the site_id conjunct by name');

        # Shared hop (customers -> shared bin -> tenanted notes) is refused at Domain v3 load time.
        is(code_of(sub { Selecto::Domain->parse(shared_hop(\%t, required => [['eq', 'tenant_id', 7]])) }),
            'invalid_domain', 'shared_to_tenant hop refuses at Domain v3 load time');

        $dbh->do("DROP TABLE IF EXISTS $t{$_}") for sort keys %t;
    };
}

done_testing;
