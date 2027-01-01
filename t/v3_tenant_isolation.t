use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP qw(decode_json);
use lib 't/lib';
use TestDatabases;
use Selecto;
use Selecto::Domain;
use Selecto::Engine;
use Selecto::Expression;
use Selecto::Write;

open my $fh, '<:raw', 't/fixtures/domain-v3/tenant-isolation.cases.json' or die $!;
my $cases  = decode_json( do { local $/; <$fh> } );
my $domain = Selecto::Domain->parse( $cases->{domain} );
for my $name ( TestDatabases::names() ) {
    my $dbh     = TestDatabases::connect_to($name);
    my $adapter = Selecto->adapter( $name => ( dbh => $dbh ) );
    my $table   = $name eq 'sqlite' ? 'TABLE' : 'TEMPORARY TABLE';
    $dbh->do("CREATE $table items(id INTEGER PRIMARY KEY, org_id INTEGER, site_no INTEGER, note INTEGER)");
    for my $who ( sort keys %{ $cases->{callers} } ) {
        my $scope  = $cases->{callers}{$who};
        my $engine = Selecto::Engine->new( domain => $domain, adapter => $adapter, scope => $scope );
        for my $op (qw(update delete insert)) {
            for my $row ( $op eq 'insert' ? $cases->{insert} : @{ $cases->{rows} } ) {
                my $label = "$name $who $op $row->{id}";
                $dbh->do('DELETE FROM items');
                my @expected = map { [ @{$_}{qw(id org_id site_no note)} ] } @{ $cases->{rows} };
                $dbh->do( 'INSERT INTO items VALUES (?,?,?,?)', undef, @$_ ) for @expected;
                my $cmd = Selecto::Write::Command->new(
                    operation => $op,
                    relation  => 'items',
                    (
                        $op eq 'insert'
                        ? ( assignments => $row )
                        : ( predicate => Selecto::Expression->eq( 'id', $row->{id} ) )
                    ),
                    ( $op eq 'update' ? ( assignments => { note => 1 } ) : () ),
                );
                my $ok    = eval { $engine->execute_write($cmd); 1 };
                my $error = $@;
                my $code  = $ok ? '' : ref($error) ? $error->code : "$error";

                if ( !defined $scope->{tenant} || !defined $scope->{site} ) {
                    is $code, 'missing_tenant_scope', $label;
                }
                elsif ( $name eq 'duckdb' && $op eq 'update' ) {
                    is $code, 'write_capability_missing', "$label cannot check the post-image";
                }
                elsif ( $name eq 'duckdb' && $op eq 'insert' ) {
                    is $code, 'query_rule_not_evaluable', "$label cannot verify stored values";
                }
                elsif ( $op eq 'insert' ) {
                    is $code, '', $label or diag "$error";
                    push @expected, [ $row->{id}, $scope->{tenant}, $scope->{site}, $row->{note} ];
                }
                elsif ( $row->{org_id} == $scope->{tenant} && $row->{site_no} == $scope->{site} ) {
                    is $code, '', $label or diag "$error";
                    if ( $op eq 'delete' ) {
                        @expected = grep { $_->[0] != $row->{id} } @expected;
                    }
                    else {
                        $_->[3] = 1 for grep { $_->[0] == $row->{id} } @expected;
                    }
                }
                else { is $code, 'cardinality_mismatch', $label }
                is_deeply $dbh->selectall_arrayref('SELECT id, org_id, site_no, note FROM items ORDER BY id'),
                  \@expected, "$label stored rows";
            }
        }
    }

    # A caller or the document can narrow the request, but only the
    # host can supply a site. Use delete so no post-image support is needed.
    my $site   = Selecto::Expression->eq( 'site_no', 10 );
    my $author = Selecto::Domain->parse(
        {
            %{ $cases->{domain} }, required_filters => [ [ 'eq', 'site_no', 10 ] ],
        }
    );
    for my $source ( 'caller', 'document', 'host', 'context' ) {
        $dbh->do('DELETE FROM items');
        $dbh->do('INSERT INTO items VALUES(1,7,10,0),(2,7,20,0)');
        my $trusted = $source eq 'host' || $source eq 'context';
        my $limited =
            $source eq 'host'     ? $domain->with_required_predicate($site)
          : $source eq 'document' ? $author
          :                         $domain;
        my $engine = Selecto::Engine->new(
            domain => $limited,
            (
                $source eq 'context' ? ( write_context => { required_filters => [ [ 'site_no', 10 ] ] } ) : ()
            ),
            adapter => $adapter,
            scope   => { tenant => 7 }
        );
        my $cmd = Selecto::Write::Command->new(
            operation => 'delete',
            relation  => 'items',
            predicate => $source eq 'caller' ? $site : Selecto::Expression->eq( 'id', 1 ),
        );
        my $ok    = eval { $engine->execute_write($cmd); 1 };
        my $error = $@;
        my $code  = $ok ? '' : ref($error) ? $error->code : "$error";
        is $code, $trusted ? '' : 'missing_tenant_scope', "$name site from $source";
        is_deeply $dbh->selectcol_arrayref('SELECT id FROM items ORDER BY id'),
          $trusted ? [2] : [ 1, 2 ], "$name stored rows with site from $source";
    }
    $dbh->disconnect;
}
done_testing;
