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
use Selecto::Write::Context ();

# A context-sourced foreign key (`value_from => { context => 'person_id' }` +
# `refers_to => 'person'`) is paired with the tenant scope just like an input
# foreign key.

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

sub error_of {
    my ($code) = @_;
    return undef if eval { $code->(); 1 };
    return $@;
}
sub code_of {
    my $error = error_of(@_);
    return 'ok' unless defined $error;
    return blessed($error) && $error->isa('Selecto::Error') ? $error->code : "died: $error";
}

sub contract {
    my ($t, %o) = @_;
    return {
        schema_version => 3,
        name           => 'Orders',
        domain_version => '1',
        source         => {
            source_table => $t->{orders},
            rows         => { tenant => 'tenant_id' },
            primary_key  => 'id',
            field_order  => [qw(id tenant_id site_id person_id)],
            columns      => {
                id        => { type => 'integer', write => ['insert'] },
                tenant_id => { type => 'integer' },
                site_id   => { type => 'integer', write => ['insert'] },
                person_id => {
                    type       => 'integer',
                    value_from => { context => 'person_id', on => ['insert'] },
                    ( $o{refers_to} ? ( refers_to => 'person' ) : () ),
                },
            },
            ( $o{association} ? (
                associations => {
                    person => {
                        to          => 'person',
                        on          => { person_id => 'id' },
                        join        => 'left',
                        cardinality => 'one',
                    },
                },
            ) : () ),
        },
        schemas => {
            person => {
                source_table => $o{people_table} // $t->{people},
                rows         => ( defined($o{people_tenant}) ? { tenant => $o{people_tenant} } : 'shared' ),
                primary_key  => 'id',
                field_order  => [qw(id tenant_id org_id)],
                columns      => {
                    id        => { type => 'integer' },
                    tenant_id => { type => 'integer' },
                    org_id    => { type => 'integer' },
                },
            },
        },
        writes => {
            insert => {},
        },
    };
}

sub engine_for {
    my ($adapter, $t, $person, %o) = @_;
    my $domain = Selecto::Domain->parse(contract($t, %o))->with_required_predicate(Selecto::Expression->eq('site_id', 7));
    return Selecto::Engine->new(domain => $domain, adapter => $adapter, scope => {tenant => 1},
        write_context => {person_id => $person});
}

for my $backend (@backends) {
    my ($name, $connect) = @$backend;
    subtest "context-sourced foreign keys on $name" => sub {
        my $dbh = $connect->();
        my $adapter = Selecto->adapter($name => (dbh => $dbh));
        my $suffix = $$ . '_' . int(rand(1_000_000));
        my %t = map { ($_ => "selecto_ctxfk_${_}_$suffix") } qw(orders people);
        $dbh->do("CREATE TABLE $t{orders} (id integer primary key, tenant_id integer, site_id integer, person_id integer)");
        $dbh->do("CREATE TABLE $t{people} (id integer primary key, tenant_id integer, org_id integer)");
        # 51 belongs to tenant 1; 57 is tagged with the site value 7; 52 to tenant 2.
        $dbh->do("INSERT INTO $t{people} VALUES (51, 1, 1), (57, 7, 7), (52, 2, 2)");
        my $id = 0;
        my $insert = sub {
            my ($person, %o) = @_;
            my $engine = engine_for($adapter, \%t, $person, %o);
            return code_of(sub { $engine->execute_write(Selecto::Write::Command->new(operation => 'insert',
                relation => $t{orders}, assignments => {id => ++$id, site_id => 7}, expected_count => 1)) });
        };
        my $stored = sub { [map { $_->[0] } @{$dbh->selectall_arrayref("SELECT person_id FROM $t{orders} ORDER BY id")}] };

        for my $case (
            ['refers_to tenanted person', refers_to => 1, people_tenant => 'tenant_id'],
            ['association to tenanted person', association => 1, people_tenant => 'tenant_id'],
        ) {
            my ($label, %o) = @$case;
            $dbh->do("DELETE FROM $t{orders}");
            is($insert->(57, %o), 'cardinality_mismatch', "$label: a person tagged with the site value is refused");
            is($insert->(52, %o), 'cardinality_mismatch', "$label: another tenant's person is refused");
            is_deeply($stored->(), [], "$label: nothing was written");
            is($insert->(51, %o), 'ok', "$label: the tenant's own person is accepted");
            is_deeply($stored->(), [51], "$label: and written");
        }

        # Shared person target checks existence only.
        $dbh->do("DELETE FROM $t{orders}");
        is($insert->(52, refers_to => 1), 'ok', 'a shared target is checked for existence only');
        is($insert->(999, refers_to => 1), 'cardinality_mismatch', 'and a missing person is still refused');

        # Portable guard description on compiled runtime contract.
        my $domain = Selecto::Domain->parse(contract(\%t, refers_to => 1, people_tenant => 'tenant_id'));
        my $compiled = $domain->as_contract;
        my $guards = Selecto::Write::Context->foreign_key_guards(
            {schemas => $compiled->{schemas}},
            {source => $compiled->{source}, scope => $compiled->{writes}{scope}, constraints => $compiled->{writes}{constraints}},
            {person_id => 51}, 'insert', {tenant_id => 1, person_id => 51}
        );
        is(scalar(@$guards), 1, 'the portable path describes one guard');
        is_deeply([map { [$_->{tenant_field}, $_->{tenants}] } @$guards], [['tenant_id', [1]]],
            'the portable guard pairs the context tenant with tenant_id');
        $dbh->do("DROP TABLE $t{$_}") for qw(orders people);
    };
}

done_testing;
