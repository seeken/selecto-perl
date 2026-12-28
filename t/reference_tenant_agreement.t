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

# In Domain v3, every schema declares whose rows it holds (rows), and two
# schemas describing the same physical table cannot disagree on rows
# (rows_disagree). A column's refers_to and an association on the same key
# cannot duplicate or contradict each other, while a filtered lookup on a
# non-PK column beside a guarded association keeps the association's tenant
# guard intact.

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
    my $tcol = ref($rows) eq 'HASH' ? $rows->{tenant} : undef;
    my %cols;
    for my $f (@fields) {
        my %col = (type => ($f eq 'name' ? 'string' : 'integer'));
        if (defined($tcol) && $f eq $tcol) {
            # scope col: no write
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
        rows         => $rows,
        primary_key  => 'id',
        field_order  => [@fields],
        columns      => \%cols,
    };
}

sub contract {
    my ($t, %o) = @_;
    my %schemas = (
        customer      => relation($t->{customers},      { tenant => 'tenant_id' }, qw(id tenant_id site_id region_id name)),
        site_customer => relation($t->{site_customers}, { tenant => 'site_id' },   qw(id tenant_id site_id name)),
        person        => relation($t->{customers},      $o{person_rows} // { tenant => 'tenant_id' }, qw(id tenant_id site_id region_id name)),
    );
    my %associations = map {
        my ($name, $schema, %options) = @$_;
        my $rk = delete($options{related_key}) // 'id';
        ($name => {
            to          => $schema,
            on          => { customer_id => $rk },
            join        => 'left',
            cardinality => delete($options{cardinality}) // 'one',
            %options,
        });
    } @{$o{association} // []};
    my $source = relation($t->{orders}, { tenant => 'tenant_id' }, qw(id tenant_id site_id customer_id));
    $source->{associations} = \%associations if %associations;
    $source->{columns}{customer_id}{refers_to} = $o{refers_to} if $o{refers_to};
    return {
        schema_version => 3,
        name           => 'Orders',
        domain_version => '1',
        source         => $source,
        schemas        => \%schemas,
        writes         => {
            insert => {},
        },
    };
}

for my $backend (@backends) {
    my ($name, $connect) = @$backend;
    subtest "reference agreement on $name" => sub {
        my $dbh = $connect->();
        my $suffix = $$ . '_' . int(rand(1_000_000));
        my %t = map { ($_ => "selecto_ra_${_}_$suffix") } qw(orders customers site_customers);
        $dbh->do("CREATE TABLE $t{orders} (id integer primary key, tenant_id integer, site_id integer, customer_id integer)");
        $dbh->do("CREATE TABLE $t{customers} (id integer primary key, tenant_id integer, site_id integer, region_id integer, name varchar(20))");
        $dbh->do("CREATE TABLE $t{site_customers} (id integer primary key, tenant_id integer, site_id integer, name varchar(20))");
        # Customer 50 belongs to tenant 5 (site 1); 51 to tenant 1 (site 5);
        # 22 to tenant 2 in region 1.
        $dbh->do("INSERT INTO $t{customers} VALUES (50, 5, 1, 9, 'theirs'), (51, 1, 5, 1, 'ours'), (22, 2, 9, 1, 'regional')");
        $dbh->do("INSERT INTO $t{site_customers} VALUES (50, 1, 1, 'site one'), (51, 1, 5, 'site five')");
        my $adapter = Selecto->adapter($name => (dbh => $dbh));
        my $orders = sub { $dbh->selectall_arrayref("SELECT id, customer_id FROM $t{orders} ORDER BY id") };
        my $engine = sub {
            my (%o) = @_;
            my $domain = Selecto::Domain->parse(contract(\%t, %o));
            return Selecto::Engine->new(adapter => $adapter, domain => $domain, scope => {tenant => 1});
        };
        my $insert = sub {
            my ($engine, $id, $customer, %extra) = @_;
            return code_of(sub { $engine->execute_write(Selecto::Write::Command->new(operation => 'insert',
                relation => $t{orders}, assignments => {id => $id, customer_id => $customer, %extra})) });
        };

        # Two schemas for the same physical table cannot disagree on rows (tenant column or shared).
        for my $bad_case (
            ['calling a tenanted table shared', 'shared'],
            ['naming a different tenant column for the same table', { tenant => 'region_id' }],
        ) {
            my ($label, $rows) = @$bad_case;
            my $err = error_of(sub { Selecto::Domain->parse(contract(\%t, person_rows => $rows)) });
            is($err && $err->code, 'invalid_domain', "$label is refused on load");
            is($err && $err->details->{reason}, 'rows_disagree', "$label: refusal reason is rows_disagree");
        }

        # Duplicate refers_to + association to the same target on one column is refused on load.
        my $dup = error_of(sub { Selecto::Domain->parse(contract(\%t, refers_to => 'customer', association => [[customer => 'customer']])) });
        is($dup && $dup->code, 'invalid_domain', 'refers_to duplicating an association is refused on load');
        is($dup && $dup->details->{reason}, 'reference_declared_twice', 'refusal reason is reference_declared_twice');

        # A refers_to guard refuses another tenant's customer and admits the tenant's own.
        my $by_ref = $engine->(refers_to => 'customer');
        is($insert->($by_ref, 1, 50), 'cardinality_mismatch', "refers_to refuses another tenant's customer");
        is($insert->($by_ref, 1, 22), 'cardinality_mismatch', "refers_to refuses regional other-tenant customer");
        is_deeply($orders->(), [], 'the refused references wrote nothing');
        is($insert->($by_ref, 1, 51), 'ok', "refers_to admits the tenant's own customer");
        is_deeply($orders->(), [[1, 51]], 'the own-tenant order was written');
        $dbh->do("DELETE FROM $t{orders}");

        # An association guard refuses another tenant's customer and admits the tenant's own.
        my $by_assoc = $engine->(association => [[customer => 'customer']]);
        is($insert->($by_assoc, 1, 50), 'cardinality_mismatch', "an association refuses another tenant's customer");
        is_deeply($orders->(), [], 'the refused reference wrote nothing');
        is($insert->($by_assoc, 1, 51), 'ok', "an association admits the tenant's own customer");
        is_deeply($orders->(), [[1, 51]], 'the own-tenant order was written');
        $dbh->do("DELETE FROM $t{orders}");

        # A filtered lookup on a non-PK column beside a guarded association does
        # not drop the association's tenant guard.
        my $lookup = $engine->(association => [
            [customer => 'customer'],
            [site_lookup => 'site_customer', related_key => 'site_id', cardinality => 'one', where => [['eq', 'name', 'site five']]],
        ]);
        is($insert->($lookup, 1, 50), 'cardinality_mismatch',
            "beside a filtered lookup, the association still refuses another tenant's customer");
        is($insert->($lookup, 1, 51), 'ok', "and admits the tenant's own");
        is_deeply($orders->(), [[1, 51]], 'only the own-tenant order was written');
        $dbh->do("DELETE FROM $t{orders}");

        $dbh->do("DROP TABLE $_") for values %t;
        $dbh->disconnect;
    };
}

done_testing;
