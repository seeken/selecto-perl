use strict;
use warnings;
use Test::More;
use JSON::PP     ();
use Scalar::Util qw(blessed);
use lib 't/lib';
use TestDatabases ();
use Selecto;
use Selecto::Domain           ();
use Selecto::Engine           ();
use Selecto::Expression       ();
use Selecto::Write            ();
use Selecto::Write::Operation ();

# A write changes the rows of its root and of the tables that the root owns. Order 1
# is tenant 1's and order 2 is tenant 2's. All tenants share the tags. Both orders
# have tag 100, which order 1 used first, each by its own row in the link table.
my $E   = 'Selecto::Expression';
my $yes = JSON::PP::true;
my @TABLES = qw(orders tags order_tags lines);

sub domain {
    my ( $table, $children ) = @_;
    my $tenant = $table ne 'tags';
    my @fields = ( 'id', 'order_id', $tenant ? 'tenant_id' : (), 'label' );
    return {
        schema_version => 1, name => $table, schemas => {}, joins => {},
        source => {
            source_table => "sr_$table", primary_key => 'id', fields => \@fields,
            columns      => { map { ( $_ => { type => $_ eq 'label' ? 'string' : 'integer' } ) } @fields },
            associations => {}, $tenant ? ( tenant_field => 'tenant_id' ) : (),
        },
        writes => {
            operations => { map { ( $_ => { enabled => $yes } ) } qw(insert update delete) },
            fields     => { map { ( $_ => { insertable => $yes, updatable => $yes } ) } @fields },
            scope      => $tenant ? { tenant => { field => 'tenant_id', required => $yes, satisfied_by => ['trusted_context'] } } : { shared => $yes },
            relationships => $children // {},
        },
    };
}

# An order with the relationship "children". The older form lists allowed_ops, the
# newer one has a write map.
sub orders {
    my ( $ownership, $table, $form ) = @_;
    my $link = $ownership =~ /\A(?:shared|join)_/;
    return domain( 'orders', { children => {
        parent_key => 'id', child_key => 'order_id', cardinality => 'many', identity_fields => ['id'],
        ownership  => $ownership, domain => domain($table),
        $form eq 'older'
        ? ( writable => $yes, allowed_ops => [qw(insert update delete)] )
        : $link ? ( write => { modes => ['link_delta'], link => $yes, unlink => $yes } )
        :         ( write => { modes => ['delta'], create => $yes, update => $yes, delete => $yes } ),
    } } );
}

sub child {
    my ( $table, $operation, $id ) = @_;
    return Selecto::Write::Graph->new( nodes => [
        { id => 'order', command => Selecto::Write::Command->new(
            operation => 'update', relation => 'sr_orders', assignments => { label => 'new' }, predicate => $E->eq( 'id', 1 ), expected_count => 1 ) },
        { id => 'child', bindings => [ { from => 'order', key => 'id', field => 'order_id' } ],
            command => Selecto::Write::Command->new(
                operation => $operation, relation => "sr_$table", expected_count => 1,
                assignments => { $operation eq 'insert' ? ( id => $id ) : (), $operation eq 'delete' ? () : ( label => 'new' ) },
                $operation eq 'insert' ? () : ( predicate => $E->eq( 'id', $id ) ) ) },
    ] );
}

sub code_of {
    my ($run) = @_;
    return 'stored' if eval { $run->(); 1 };
    my $error = $@;
    return blessed($error) && $error->isa('Selecto::Error') ? $error->code : "died: $error";
}

for my $kind (TestDatabases::names()) {
    subtest $kind => sub {
        my $dbh = TestDatabases::connect_to($kind);
        my $drop = sub { $dbh->do("DROP TABLE IF EXISTS sr_$_") for @TABLES };
        my $fill = sub {
            $drop->();
            $dbh->do("CREATE TABLE sr_$_ (id INTEGER PRIMARY KEY, order_id INTEGER, tenant_id INTEGER, label VARCHAR(20))") for @TABLES;
            $dbh->do(q{INSERT INTO sr_orders VALUES (1, NULL, 1, 'old'), (2, NULL, 2, 'old')});
            $dbh->do(q{INSERT INTO sr_tags VALUES (100, 1, NULL, 'old')});
            $dbh->do("INSERT INTO sr_$_ VALUES (100, 1, 1, 'old'), (200, 2, 2, 'old')") for qw(order_tags lines);
        };
        my $stored = sub {
            return { map { ( $_ => $dbh->selectall_arrayref("SELECT id, label FROM sr_$_ ORDER BY id") ) } @TABLES };
        };
        my $adapter = Selecto->adapter( $kind => ( dbh => $dbh ) );
        my $engine  = sub {
            my ( $domain, $tenant ) = @_;
            return Selecto::Engine->new( adapter => $adapter, domain => Selecto::Domain->parse($domain),
                $tenant ? ( scope => { tenant => $tenant }, write_context => { tenant_id => $tenant } ) : () );
        };
        $fill->();
        my $before = $stored->();
        my $sent   = 0;
        my $count  = sub { $dbh->sqlite_trace( $_[0] ? sub { $sent++ } : undef ) if $kind eq 'sqlite' };
        my $refused = sub {
            my ( $name, $run, $right ) = @_;
            $sent = 0;
            $count->(1);
            my $code = code_of($run);
            $count->(0);
            is( $code, $right // 'write_operation_not_enabled', $name );
            is( $sent, 0, "$name: no statement" );
            is_deeply( $stored->(), $before, "$name: no change" ) or $fill->();
        };

        for my $form (qw(older newer)) {
            for my $case ( [ shared_association => qw(insert update delete) ], [ shared_reference => qw(insert update delete) ], [ join_association => 'update' ], [ join_only => 'update' ] ) {
                my ( $ownership, @operations ) = @$case;
                for my $table (qw(tags order_tags)) {
                    my $domain = orders( $ownership, $table, $form );
                    for my $operation (@operations) {
                        my $graph = child( $table, $operation, $operation eq 'insert' ? 101 : 100 );
                        for my $tenant ( 1, 0 ) {
                            $refused->( "$form $ownership, $operation of $table" . ( $tenant ? '' : ', no tenant' ),
                                sub { $engine->( $domain, $tenant )->execute_graph($graph) },
                                # Tags are no link table: such a domain does not load.
                                $table eq 'tags' && $ownership =~ /\Ajoin/ ? 'invalid_relationship_ownership'
                                : $tenant ? () : 'missing_tenant_scope' );
                        }
                    }
                }
            }
        }

        # The same rows by a nested write.
        for my $ownership (qw(shared_association shared_reference)) {
            for my $form (qw(older newer)) {
                my $domain = orders( $ownership, 'tags', $form );
                for my $change ( { mode => 'link_delta', unlink => [ { id => 100 } ] }, { mode => 'link_delta', link => [ { id => 101, label => 'new' } ] } ) {
                    $refused->( "nested $form $ownership, " . join( ' ', grep { $_ ne 'mode' } keys %$change ), sub {
                        my $compiled = Selecto::Write::Operation->new($domain)->update( { label => 'new', children => $change } )->filter( [ 'id', 1 ] )
                          ->compile( context => { tenant_id => 1 } );
                        $engine->( $domain, 1 )->execute_graph( $compiled->{command} );
                    } );
                }
            }
        }

        # Link rows are added and removed, owned rows written, for one tenant only.
        for my $form (qw(older newer)) {
            for my $case ( [ join_association => 'order_tags' ], [ join_only => 'order_tags' ], [ owned => 'lines' ], [ composition => 'lines' ] ) {
                my ( $ownership, $table ) = @$case;
                my $run = sub {
                    my $graph = child( $table, @_ );
                    return code_of( sub { $engine->( orders( $ownership, $table, $form ), 1 )->execute_graph($graph) } );
                };
                my $name = "$form $ownership";
                $fill->();
                if ( $kind eq 'duckdb' ) {
                    # The adapter cannot do it for a tenant.
                    is( $run->(@$_), 'write_capability_missing', "$name: @$_ is refused" )
                      for [ delete => 200 ], [ delete => 100 ], [ insert => 101 ];
                    is_deeply( $stored->(), $before, "$name: nothing is stored" );
                    next;
                }
                is( $run->( delete => 200 ), 'cardinality_mismatch', "$name: a row of the other tenant is not found" );
                is_deeply( $stored->(), $before, "$name: and stays" );
                my %after = ( %$before, orders => [ [ 1, 'new' ], [ 2, 'old' ] ] );
                is( $run->( delete => 100 ), 'stored', "$name: own row removed" );
                is_deeply( $stored->(), { %after, $table => [ [ 200, 'old' ] ] }, "$name: only that row" );
                is( $run->( insert => 101 ), 'stored', "$name: own row added" );
                is_deeply( $stored->(), { %after, $table => [ [ 101, 'new' ], [ 200, 'old' ] ] }, "$name: only that row added" );
                next if $table ne 'lines';
                is( $run->( update => 101 ), 'stored', "$name: own row updated" );
            }
        }
        $drop->();
        $dbh->disconnect;
    };
}

done_testing;
