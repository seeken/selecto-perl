use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Engine ();
use Selecto::Expression ();
use Selecto::Write ();

# A non-tenant scope condition (here region_id via association where) relates
# rows within a tenant. It must never replace the target's declared tenant
# guard, which would admit another tenant's row from the same region. In
# Domain v3, omitting rows is refused on load (rows_undeclared), and declaring
# a non-tenant scope without tenant is refused on load (scope_without_tenant).

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

my @backends = (['sqlite', sub {
    return DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
}]);
if (my $url = $ENV{SELECTO_PERL_TEST_POSTGRES_URL}) {
    push @backends, ['postgresql', sub {
        my ($dsn, $user, $password) = Selecto::Certification::_connection_parts($url);
        my $dbh = DBI->connect($dsn, $user, $password, {RaiseError => 1, PrintError => 0, AutoCommit => 1});
        $dbh->do('SET client_min_messages TO warning');
        return $dbh;
    }] if eval { require DBD::Pg; require Selecto::Certification; 1 };
}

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
sub relation {
    my ($table, $rows, @fields) = @_;
    my %scope_cols = ref($rows) eq 'HASH' ? map { ($_ => 1) } values %$rows : ();
    my %cols;
    for my $f (@fields) {
        my %col = (type => 'integer');
        if ($scope_cols{$f}) {
            # scope column: no write
        }
        elsif ($f eq 'id') {
            $col{write} = ['insert'];
        }
        else {
            $col{write} = ['insert', 'update'];
        }
        $cols{$f} = \%col;
    }
    return {
        source_table => $table,
        (defined($rows) ? (rows => $rows) : ()),
        primary_key => 'id',
        field_order => [@fields],
        columns => \%cols,
    };
}

sub contract {
    my ($t, %o) = @_;
    my $customer_rows = exists $o{customer_rows} ? $o{customer_rows} : { tenant => 'tenant_id' };
    return {
        schema_version => 3,
        name => 'Orders',
        domain_version => '1',
        source => {
            %{relation($t->{orders}, { tenant => 'tenant_id' }, qw(id tenant_id site_id region_id customer_id))},
            associations => {
                customer => {
                    to => 'customer',
                    on => { customer_id => 'id' },
                    join => 'left',
                    cardinality => 'one',
                    where => [ [ 'eq', 'region_id', [ 'this', 'region_id' ] ] ],
                },
            },
        },
        schemas => {
            customer => relation($t->{customers}, $customer_rows, qw(id tenant_id region_id)),
        },
        writes => {
            insert => {},
        },
    };
}

for my $backend (@backends) {
    my ($name, $connect) = @$backend;
    subtest "non-tenant scope keys on $name" => sub {
        my $dbh = $connect->();
        my $suffix = $$ . '_' . int(rand(1_000_000));
        my %t = map { ($_ => "selecto_sk_${_}_$suffix") } qw(orders customers);
        $dbh->do("CREATE TABLE $t{orders} (id integer primary key, tenant_id integer, site_id integer, region_id integer, customer_id integer)");
        $dbh->do("CREATE TABLE $t{customers} (id integer primary key, tenant_id integer, region_id integer)");
        # Customer 60 belongs to tenant 2 in region 1; 61 to tenant 1 in region 1.
        $dbh->do("INSERT INTO $t{customers} VALUES (60, 2, 1), (61, 1, 1)");
        my $adapter = Selecto->adapter($name => (dbh => $dbh));
        my $orders = sub { $dbh->selectall_arrayref("SELECT id, customer_id FROM $t{orders} ORDER BY id") };
        my $engine = sub {
            my (%o) = @_;
            my $domain = Selecto::Domain->parse(contract(\%t, %o));
            return Selecto::Engine->new(adapter => $adapter, scope => {tenant => 1}, domain => $domain);
        };
        my $insert = sub {
            my ($engine, $id, $customer) = @_;
            return code_of(sub { $engine->execute_write(Selecto::Write::Command->new(operation => 'insert',
                relation => $t{orders}, assignments => {id => $id, region_id => 1, customer_id => $customer})) });
        };

        # Omitting rows on customer is refused on load (rows_undeclared).
        my $undeclared = error_of(sub { Selecto::Domain->parse(contract(\%t, customer_rows => undef)) });
        is($undeclared && $undeclared->code, 'invalid_domain', 'undeclared customer rows refused on load');
        is($undeclared && $undeclared->details->{reason}, 'rows_undeclared', 'refusal reason is rows_undeclared');

        # Naming a non-tenant scope (region) without tenant is refused on load (scope_without_tenant).
        my $no_tenant = error_of(sub { Selecto::Domain->parse(contract(\%t, customer_rows => { region => 'region_id' })) });
        is($no_tenant && $no_tenant->code, 'invalid_domain', 'scope without tenant refused on load');
        is($no_tenant && $no_tenant->details->{reason}, 'scope_without_tenant', 'refusal reason is scope_without_tenant');

        # The target declares tenant_id: the guard holds to tenant_id even with region_id pairing.
        my $declared = $engine->();
        is($insert->($declared, 1, 60), 'cardinality_mismatch', "another tenant's customer in the same region is refused");
        is_deeply($orders->(), [], 'the refused reference wrote nothing');
        is($insert->($declared, 1, 61), 'ok', "the tenant's own customer is accepted");
        is_deeply($orders->(), [[1, 61]], 'the own-tenant order was written');
        $dbh->do("DELETE FROM $t{orders}");

        $dbh->do("DROP TABLE $_") for values %t;
        $dbh->disconnect;
    };
}

done_testing;
