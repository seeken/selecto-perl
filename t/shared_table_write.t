use 5.034;
use strict;
use warnings;
use Test::More;
use Cpanel::JSON::XS ();
use DBI              ();
use Scalar::Util     qw(blessed);
use Selecto;
use Selecto::Domain ();
use Selecto::Engine ();
use Selecto::Write  ();
use Selecto::Write::Operation ();

# "tenant_field": false on a table is enough for a row that refers to it: the reference
# need not say it again. Every runtime has these cases.

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

open my $in, '<:raw', 't/fixtures/shared_table_write_cases.json' or die $!;
my $shared = Cpanel::JSON::XS->new->utf8->decode( do { local $/; scalar <$in> } );

for my $case ( @{ $shared->{cases} } ) {
    my ( $name, $write ) = @{$case}{qw(id write)};
    my $domain = eval { Selecto::Domain->parse( $case->{document} ) };
    if ( $case->{expect} eq 'does not load' ) {
        ok blessed($@) && $@->isa('Selecto::Error') && $@->code eq $case->{code}, $name or diag $@;
        next;
    }
    ok $domain, "$name: loads" or diag $@;
    my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } );
    $dbh->do($_)
      for 'CREATE TABLE products (id INTEGER PRIMARY KEY, code INTEGER)', 'INSERT INTO products VALUES (2, 1)',
      'CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, product_id INTEGER)',
      'CREATE TABLE lines (id INTEGER PRIMARY KEY, order_id INTEGER, product_id INTEGER)',
      $write->{id} ? 'INSERT INTO orders VALUES (1, 7, NULL)' : ();
    my $engine = Selecto::Engine->new( domain => $domain, adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ) )
      ->with_tenant( $shared->{tenant} );
    my $set = { %{ $write->{assignments} } };
    $set->{ $write->{child}{relationship} } = { create => [ $write->{child}{assignments} ] } if $write->{child};
    my $taken = eval {
        my $operation = Selecto::Write::Operation->new( $domain->as_contract );
        $operation = $write->{id} ? $operation->update($set)->filter( [ id => $write->{id} ] )->expected_cardinality( [ exactly => 1 ] ) : $operation->insert($set);
        my $command = $operation->compile( context => $engine->write_context, storage_backend => 'sqlite' )->{command};
        $command->isa('Selecto::Write::Graph') ? $engine->execute_graph($command) : $engine->execute_write($command);
        1;
    };
    my $error = $@;
    if ( $case->{expect} eq 'taken' ) { ok $taken, "$name: taken" or diag $error }
    else {
        ok !$taken && blessed($error) && $error->isa('Selecto::Error') && $error->details->{code} eq 'foreign_key_tenant_scope_undeclared', "$name: refused"
          or diag $error;
    }
    is $dbh->selectrow_array('SELECT (SELECT count(*) FROM orders WHERE product_id = 2) + (SELECT count(*) FROM lines WHERE product_id = 2)'),
      $case->{expect} eq 'taken' ? 1 : 0, "$name: what is stored";
}

done_testing;
