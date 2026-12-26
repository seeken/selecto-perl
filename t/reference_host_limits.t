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
use lib 't/lib';
use RefusedOnLoad ();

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

sub source {
    my ( $table, $tenant_field, @fields ) = @_;
    return {
        source_table => "rhl_$table", primary_key => 'id', fields => \@fields,
        columns      => { map { ( $_ => { type => 'integer' } ) } @fields },
        associations => {},
        defined $tenant_field ? ( tenant_field => $tenant_field ) : (),
    };
}

# How the writing table refers to contacts: an association, or that and a
# declared foreign key.
sub domain {
    my ( $table, $tenants, $how, %also ) = @_;
    my @fields = ( 'id', $table eq 'orders' ? () : 'order_id', qw(tenant_id site_id contact_id val) );
    my $source = source( $table, $tenants->[0], @fields );
    $source->{associations} = { contact => { queryable => 'contact', owner_key => 'contact_id', related_key => 'id', @{ $also{pair} // [] } } };
    return {
        schema_version => 1, name => "Table $table", joins => {}, source => $source,
        schemas => { contact => source( 'contacts', 'tenant_id', qw(id tenant_id), $also{site} // () ) },
        writes  => {
            operations => { map { ( $_ => { enabled => $yes } ) } qw(insert update) },
            fields     => { map { ( $_ => { insertable => $yes, updatable => $yes } ) } @fields },
            $tenants->[1] ? ( scope => { tenant => { field => $tenants->[1] } } ) : (),
            $how eq 'a foreign key' ? ( constraints => { foreign_keys => { contact_id => { references => { relation => 'rhl_contacts', field => 'id' } } } } ) : (),
            $also{relationships} ? ( relationships => $also{relationships} ) : (),
        },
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
my @CASES = (
    [ 'two limits of the domain',           'site_id',   { required => $E->all( $E->in( 'site_id', [ 1, 2 ] ), $tenant2 ) }, [ 2, 4 ] ],
    [ 'limits that share no tenant',        'site_id',   { required => $E->all( $site1, $tenant2 ) }, 'missing_tenant_scope' ],
    [ 'a bound tenant beside a limit',      'site_id',   { required => $tenant2, tenant => 1 }, 'missing_tenant_scope' ],
    [ 'the command, after the domain',      'tenant_id', { required => $either, scope => $tenant2 }, [ 2, 4 ] ],
    [ 'the domain, after the command',      'tenant_id', { required => $tenant2, scope => $either }, [ 2, 4 ] ],
    [ 'the command alone',                  'tenant_id', { scope => $tenant2 }, [ 2, 4 ] ],
    [ 'a guard from a limited engine',      'tenant_id', { required => $either, scope => $either, guard => $tenant2 }, [ 2, 4 ] ],
    [ 'a guard, nothing else',              undef,       { guard => $tenant2 }, [ 2, 4 ] ],
    [ 'the filter of a guarding query',     'tenant_id', { required => $either, scope => $either, filter => $tenant2 }, [ 2, 4 ] ],
    [ 'a root without a tenant',            undef,       { required => $tenant2 }, [ 2, 4 ] ],
    [ 'the same, limited by the command',   undef,       { scope => $tenant2 }, [ 2, 4 ] ],
    [ 'a limit that is not eq or in',       undef,       { required => $E->ne( 'tenant_id', 1 ) }, 'missing_tenant_scope' ],
    [ 'the same beside the trusted tenant', 'tenant_id', { scope => $E->ne( 'tenant_id', 1 ), tenant => 2 }, [ 2, 4 ] ],
    [ 'a tenant as text',                   'tenant_id', { update => 1, required => $E->in( 'tenant_id', [ '1', '02' ] ), scope => $tenant2 }, [ 2, 4 ] ],
    [ 'no limit',                           'tenant_id', {}, [ 2, 4 ] ],
    [ 'a limit on something else',          undef,       { required => $E->lt( 'val', 9 ) }, [ 1, 2, 3, 4 ] ],
);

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
            my $domain = RefusedOnLoad::parse( defined $document->{source}{tenant_field} ? undef : 'shared_to_tenant', $document );
            $domain = $domain->with_required_predicate( $limits->{required} ) if $limits->{required};
            return Selecto::Engine->new( adapter => $adapter, domain => $domain, $limits->{tenant} ? ( scope => { tenant => $limits->{tenant} } ) : () );
        };
        my $check = sub {
            my ( $name, $document, $limits, $may, %also ) = @_;
            my $with   = $engine->( $document, $limits );
            my $guards = $limits->{guard} && $engine->( $document, { required => $limits->{guard} } );
            my $guard  = $guards ? $guards->query->where( $E->gte( 'id', 0 ) ) : $limits->{filter} ? $with->query->where( $limits->{filter} ) : undef;
            my %wanted = ref($may) ? map { ( $_ => 1 ) } @$may : ();
            for my $operation ( $also{line} || $guard || $limits->{update} ? 'update' : qw(update insert) ) {
                my @wrong;
                for my $contact ( sort keys %CONTACTS ) {
                    $fill->( $also{order_site} // 1 );
                    my $table  = $also{part} ? 'parts' : $also{line} ? 'lines' : 'orders';
                    my $values = $operation eq 'update' ? { contact_id => $contact }
                      : { id => 9, tenant_id => $limits->{tenant} // 2, site_id => $also{order_site} // $limits->{tenant} // 1, contact_id => $contact, val => 0 };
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
            $check->( $name, domain( 'orders', [$tenant_field], 'an association' ), $limits, $may );
            $check->( "$name, in a batch", domain( 'orders', [$tenant_field], 'an association' ), $limits, $may, batch => 1 ) if $limits->{scope} && !$limits->{guard} && !$limits->{filter};
            next if !$limits->{required} || !$tenant_field || !ref($may);
            $check->( "$name, a foreign key", domain( 'orders', [$tenant_field], 'a foreign key' ), $limits, $may );

            # A line of the order, with the tenant column of the order.
            my $lines = { writable => $yes, ownership => 'owned', parent_key => 'id', child_key => 'order_id', allowed_ops => ['update'],
                domain => domain( 'lines', [$tenant_field], 'an association' ) };
            $check->( "$name, a line", domain( 'orders', [$tenant_field], 'an association', relationships => { lines => $lines } ), $limits, $may, line => 1 )
              unless $tenant_field eq 'site_id';
        }

        # The line's own command is narrower than the order.
        my $lines = { writable => $yes, ownership => 'owned', parent_key => 'id', child_key => 'order_id', allowed_ops => ['update'],
            domain => domain( 'lines', ['tenant_id'], 'an association' ) };
        $check->( "the line's command", domain( 'orders', ['tenant_id'], 'an association', relationships => { lines => $lines } ),
            { required => $either }, [ 2, 4 ], line => 1, line_scope => $tenant2 );

        # It holds the references of what is below the line too.
        $lines->{domain} = domain( 'lines', ['tenant_id'], 'an association', relationships => {
            parts => { %$lines, domain => domain( 'parts', ['tenant_id'], 'an association' ) } } );
        $check->( "the line's command, a part below it", domain( 'orders', ['tenant_id'], 'an association', relationships => { lines => $lines } ),
            { required => $either }, [ 2, 4 ], line => 1, part => 1, line_scope => $tenant2 );

        # A root with two tenant columns: the engine's tenant is of the first only,
        # and the contact has both.
        my $both = domain( 'orders', [qw(tenant_id site_id)], 'an association', site => 'site_id' );
        $check->( 'two tenant columns, a limit on the second', $both, { tenant => 2, required => $E->eq( 'site_id', 2 ) }, [4], order_site => 2 );
        $check->( 'two tenant columns, a limit of the command', $both,
            { tenant => 2, required => $E->in( 'site_id', [ 1, 2 ] ), scope => $site1 }, [2], order_site => 1 );
        $drop->();
        $dbh->disconnect;
    };
}

done_testing;
