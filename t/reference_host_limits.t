use strict;
use warnings;
use Test::More;
use DBI;
use JSON::PP     ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Domain     ();
use Selecto::Engine     ();
use Selecto::Expression ();
use Selecto::Write      ();

# An order, or a line below it, names a contact. The contact's tenant lies within
# every limit of the host on the contact's tenant column: in the required
# predicate, in the scope of the command and in the limits of a guarding query's
# engine. The filter of the query itself is no limit.
my $E   = 'Selecto::Expression';
my $yes = JSON::PP::true;

# id => [tenant, site]. Contact 3 has no tenant.
my %CONTACTS = ( 1 => [ 1, 1 ], 2 => [ 2, 1 ], 3 => [ undef, 1 ], 4 => [ 2, 2 ] );

sub connect_to {
    my ($kind) = @_;
    return DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } )
      if $kind eq 'sqlite';
    my $postgres = $kind eq 'postgresql';
    my $url = $ENV{ 'SELECTO_PERL_TEST_' . ( $postgres ? 'POSTGRES' : uc $kind ) . '_URL' } or return;
    require Selecto::Certification;
    my $dbh = DBI->connect(
        Selecto::Certification::_connection_parts( $url, $postgres ? () : $kind ),
        { RaiseError => 1, PrintError => 0, $postgres ? () : ( mariadb_client_found_rows => 1 ) }
    );
    $dbh->do( $postgres ? 'SET client_min_messages TO warning' : q{SET time_zone = '+00:00'} );
    return $dbh;
}

sub table_spec {
    my ( $table, $rows, $writable, $owner_col, @fields ) = @_;
    my %scope_cols = ref($rows) eq 'HASH' ? map { ( $_ => 1 ) } values %$rows : ();
    my %cols;
    for my $f (@fields) {
        my %c = ( type => 'integer' );
        if ( $writable && !$scope_cols{$f} && ( !defined($owner_col) || $f ne $owner_col ) ) {
            $c{write} = $f eq 'id' ? ['insert'] : [ 'insert', 'update' ];
        }
        $cols{$f} = \%c;
    }
    return {
        source_table => "rhl_$table",
        primary_key  => 'id',
        rows         => $rows,
        field_order  => \@fields,
        columns      => \%cols,
    };
}

# How the writing table refers to contacts: an association, or refers_to.
sub domain {
    my ( $tenants, $how, %also ) = @_;
    my $rows = defined( $tenants->[0] )
      ? {
          tenant => $tenants->[0],
          ( defined( $tenants->[1] ) ? ( site => $tenants->[1] ) : () ),
        }
      : 'shared';
    my @order_fields = qw(id tenant_id site_id contact_id val);
    my $source       = table_spec( 'orders', $rows, 1, undef, @order_fields );
    if ( $how eq 'a foreign key' ) {
        $source->{columns}{contact_id}{refers_to} = 'contact';
    }
    else {
        $source->{associations} = {
            contact => { to => 'contact', on => { contact_id => 'id' }, join => 'left', cardinality => 'one' },
        };
    }

    my $contact_rows = {
        tenant => 'tenant_id',
        ( $also{site} ? ( site => $also{site} ) : () ),
    };
    my %schemas = (
        contact => table_spec( 'contacts', $contact_rows, 0, undef, qw(id tenant_id), $also{site} // () ),
    );

    if ( $also{line} ) {
        my @line_fields = qw(id order_id tenant_id site_id contact_id val);
        my $lines = table_spec( 'lines', $rows, 1, 'order_id', @line_fields );
        $lines->{associations} = {
            contact => { to => 'contact', on => { contact_id => 'id' }, join => 'left', cardinality => 'one' },
        };
        if ( $also{part} ) {
            my $parts = table_spec( 'parts', $rows, 1, 'order_id', @line_fields );
            $parts->{associations} = {
                contact => { to => 'contact', on => { contact_id => 'id' }, join => 'left', cardinality => 'one' },
            };
            $lines->{associations}{parts} = {
                to          => 'parts',
                on          => { id => 'order_id' },
                join        => 'left',
                cardinality => 'many',
                owned       => $yes,
                write       => ['update'],
            };
            $schemas{parts} = $parts;
        }
        $source->{associations}{lines} = {
            to          => 'lines',
            on          => { id => 'order_id' },
            join        => 'left',
            cardinality => 'many',
            owned       => $yes,
            write       => ['update'],
        };
        $schemas{lines} = $lines;
    }

    return {
        schema_version => 3,
        name           => 'Table_orders',
        source         => $source,
        schemas        => \%schemas,
        writes         => { insert => {}, update => {} },
    };
}

sub command {
    my ( $table, $operation, $assignments, $scope ) = @_;
    return Selecto::Write::Command->new(
        operation => $operation, relation => "rhl_$table", assignments => $assignments, expected_count => 1,
        $operation eq 'update' ? ( predicate => $E->eq( 'id', 1 ) ) : (), scope_predicate => $scope
    );
}

sub outcome {
    my ($run) = @_;
    return 'stored' if eval { $run->(); 1 };
    my $error = $@;
    return blessed($error) && $error->isa('Selecto::Error') ? $error->code : "died: $error";
}

my $tenant2 = $E->eq( 'tenant_id', 2 );
my $either  = $E->in( 'tenant_id', [ 1, 2 ] );
my $site1   = $E->eq( 'site_id', 1 );

# name => [the root's tenant_field, limits, contacts that may be named, or the
# code of the refusal]
# Domain v3 pairs scopes by role name (`rows.tenant` on orders pairs with
# `rows.tenant` on contacts even when their column names differ: site_id vs tenant_id).
my @CASES = (
    [ 'two limits of the domain',           'site_id',   { required => $E->all( $E->in( 'site_id', [ 1, 2 ] ), $tenant2 ), tenant => 1 }, [1] ],
    [ 'limits that share no tenant',        'site_id',   { required => $E->all( $site1, $tenant2 ), tenant => 1 }, [1] ],
    [ 'a bound tenant beside a limit',      'site_id',   { required => $tenant2, tenant => 1 }, [1] ],
    [ 'the command, after the domain',      'tenant_id', { required => $either, scope => $tenant2, tenant => 2 }, [ 2, 4 ] ],
    [ 'the domain, after the command',      'tenant_id', { required => $tenant2, scope => $either, tenant => 2 }, 'tenant_mismatch' ],
    [ 'the command alone',                  'tenant_id', { scope => $tenant2, tenant => 2 }, [ 2, 4 ] ],
    [ 'a guard from a limited engine',      'tenant_id', { required => $either, guard => $tenant2, tenant => 2 }, [ 2, 4 ] ],
    [ 'the filter of a guarding query',     'tenant_id', { required => $either, filter => $tenant2, tenant => 2 }, [ 2, 4 ] ],
    [ 'the same beside the trusted tenant', 'tenant_id', { scope => $E->ne( 'tenant_id', 1 ), tenant => 2 }, 'tenant_mismatch' ],
    [ 'a tenant as text',                   'tenant_id', { update => 1, required => $E->in( 'tenant_id', [ '1', '02' ] ), scope => $tenant2, tenant => 2 }, 'tenant_mismatch' ],
    [ 'trusted tenant alone',               'tenant_id', { tenant => 2 }, [ 2, 4 ] ],
);

# Domain v3 refuses a shared root associating to tenant-scoped contacts at parse time.
ok !eval { Selecto::Domain->parse( domain( [undef], 'an association' ) ); 1 },
    'shared root associating to tenant-scoped contact is refused at parse time';
is $@->details->{reason}, 'shared_to_tenant', 'with reason shared_to_tenant';

for my $kind (qw(sqlite postgresql mysql mariadb)) {
    subtest $kind => sub {
        my $dbh  = connect_to($kind) or plan skip_all => "no $kind URL";
        my $drop = sub { $dbh->do("DROP TABLE IF EXISTS rhl_$_") for qw(contacts orders lines parts) };
        $drop->();
        $dbh->do('CREATE TABLE rhl_contacts (id INTEGER PRIMARY KEY, tenant_id INTEGER, site_id INTEGER)');
        $dbh->do("CREATE TABLE rhl_$_ (id INTEGER PRIMARY KEY, order_id INTEGER, tenant_id INTEGER, site_id INTEGER, contact_id INTEGER, val INTEGER)") for qw(orders lines parts);
        $dbh->do( 'INSERT INTO rhl_contacts VALUES (?, ?, ?)', undef, $_, @{ $CONTACTS{$_} } ) for sort keys %CONTACTS;
        my $fill = sub {
            $dbh->do("DELETE FROM rhl_$_") for qw(orders lines parts);
            $dbh->do( 'INSERT INTO rhl_orders VALUES (1, NULL, 2, ?, NULL, 0)', undef, $_[0] );
            $dbh->do( "INSERT INTO rhl_$_ VALUES (1, 1, 2, ?, NULL, 0)", undef, $_[0] ) for qw(lines parts);
        };
        my $adapter = Selecto->adapter( $kind => ( dbh => $dbh ) );
        my $engine  = sub {
            my ( $document, $limits ) = @_;
            my $domain = Selecto::Domain->parse($document);
            $domain = $domain->with_required_predicate( $limits->{required} ) if $limits->{required};
            my %scope;
            $scope{tenant} = $limits->{tenant} if defined $limits->{tenant};
            $scope{site}   = $limits->{site}   if defined $limits->{site};
            return Selecto::Engine->new( adapter => $adapter, domain => $domain, %scope ? ( scope => \%scope ) : () );
        };
        my $check = sub {
            my ( $name, $document, $limits, $may, %also ) = @_;
            my $with   = $engine->( $document, $limits );
            my $guards = $limits->{guard} && $engine->( $document, { required => $limits->{guard}, tenant => $limits->{tenant} } );
            my $guard  = $guards ? $guards->query->where( $E->gte( 'id', 0 ) ) : $limits->{filter} ? $with->query->where( $limits->{filter} ) : undef;
            my %wanted = ref($may) ? map { ( $_ => 1 ) } @$may : ();
            for my $operation ( $also{line} || $guard || $limits->{update} ? 'update' : qw(update insert) ) {
                my @wrong;
                for my $contact ( sort keys %CONTACTS ) {
                    $fill->( $also{order_site} // 1 );
                    my $table  = $also{part} ? 'parts' : $also{line} ? 'lines' : 'orders';
                    my $has_site_scope = ref( $document->{source}{rows} ) eq 'HASH' && exists $document->{source}{rows}{site};
                    my $values = $operation eq 'update' ? { contact_id => $contact }
                      : {
                          id => 9, contact_id => $contact, val => 0,
                          ( $document->{source}{rows}{tenant} eq 'site_id' ? ( tenant_id => 2 )
                            : $has_site_scope ? ()
                            : ( site_id => $also{order_site} // 1 ) ),
                        };
                    my $code = outcome( sub {
                        my $write = sub {
                            my ($command) = @_;
                            return $guard ? $with->enforce_query( $command, $guard ) : $command;
                        };
                        my $order = $write->( command( 'orders', $operation, $values, $limits->{scope} ) );
                        return $with->execute_batch( Selecto::Write::Batch->new( $order, command( 'orders', 'update', { val => 2 }, $limits->{scope} ) ) ) if $also{batch};
                        return $with->execute_write($order) unless $also{line};
                        $with->execute_graph( Selecto::Write::Graph->new( nodes => [
                            { id => 'order', command => $write->( command( 'orders', 'update', { val => 1 }, $limits->{scope} ) ) },
                            { id => 'line', command => command( 'lines', 'update', $also{part} ? { val => 1 } : $values, $also{line_scope} ), bindings => [ { from => 'order', key => 'id', field => 'order_id' } ] },
                            $also{part} ? { id => 'part', command => command( 'parts', 'update', $values ), bindings => [ { from => 'line', key => 'id', field => 'order_id' } ] } : (),
                        ] ) );
                    } );
                    my $right = !ref($may) ? $may : $wanted{$contact} ? 'stored' : 'cardinality_mismatch';
                    my ($kept) = $dbh->selectrow_array( "SELECT COUNT(*) FROM rhl_$table WHERE contact_id = ?", undef, $contact );
                    push @wrong, "contact $contact: $code, right: $right" if $code ne $right || $kept != ( $right eq 'stored' );
                }
                ok( !@wrong, "$name: $operation" ) or diag join "\n", @wrong;
            }
        };
        for my $case (@CASES) {
            my ( $name, $tenant_field, $limits, $may ) = @$case;
            $check->( $name, domain( [$tenant_field], 'an association' ), $limits, $may );
            $check->( "$name, in a batch", domain( [$tenant_field], 'an association' ), $limits, $may, batch => 1 ) if $limits->{scope} && !$limits->{guard} && !$limits->{filter};
            next if !$limits->{required} || !$tenant_field || !ref($may);
            $check->( "$name, a foreign key", domain( [$tenant_field], 'a foreign key' ), $limits, $may );

            $check->( "$name, a line", domain( [$tenant_field], 'an association', line => 1 ), $limits, $may, line => 1 )
              unless $tenant_field eq 'site_id';
        }

        # The line's own command is narrower than the order.
        $check->( "the line's command", domain( ['tenant_id'], 'an association', line => 1 ),
            { required => $either, tenant => 2 }, [ 2, 4 ], line => 1, line_scope => $tenant2 );

        # It holds the references of what is below the line too.
        $check->( "the line's command, a part below it", domain( ['tenant_id'], 'an association', line => 1, part => 1 ),
            { required => $either, tenant => 2 }, [ 2, 4 ], line => 1, part => 1, line_scope => $tenant2 );

        # A root with two scope columns: tenant and site, and the contact has both.
        my $both = domain( [qw(tenant_id site_id)], 'an association', site => 'site_id' );
        $check->( 'two scope columns, a limit on the second', $both, { tenant => 2, site => 2, required => $E->eq( 'site_id', 2 ) }, [4], order_site => 2 );
        $check->( 'two scope columns, a limit of the command', $both,
            { tenant => 2, site => 1, required => $E->in( 'site_id', [ 1, 2 ] ), scope => $site1 }, [2], order_site => 1 );
        $drop->();
        $dbh->disconnect;
    };
}

done_testing;
