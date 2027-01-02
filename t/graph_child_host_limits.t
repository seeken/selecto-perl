use strict;
use warnings;
use Test::More;
use DBI;
use FindBin      ();
use JSON::PP     ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Domain     ();
use Selecto::Engine     ();
use Selecto::Expression ();
use Selecto::Write      ();

# A host that limits the root of a write graph to a tenant limits its children
# and grandchildren too (both `rows => { tenant => ... }` and `rows => 'owned'`).
# Order 1 of tenant 8 holds line 11 of tenant 7, and line 10 holds part 101 of tenant 7.

my $E   = 'Selecto::Expression';
my $yes = JSON::PP::true;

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

sub drop {
    my ($dbh) = @_;
    $dbh->do("DROP TABLE IF EXISTS gchl_$_") for qw(parts lines orders);
    return;
}

my $tenant_column;

sub create {
    my ( $dbh, $root, @child ) = @_;
    $tenant_column = $root;
    drop($dbh);
    my $of = join ', ', map { "$_ INTEGER" } @child;
    $dbh->do("CREATE TABLE gchl_orders (id INTEGER PRIMARY KEY, $root INTEGER, total INTEGER)");
    $dbh->do("CREATE TABLE gchl_lines (id INTEGER PRIMARY KEY, order_id INTEGER, sku VARCHAR(20), $of)");
    $dbh->do("CREATE TABLE gchl_parts (id INTEGER PRIMARY KEY, line_id INTEGER, sku VARCHAR(20), $of)");
    return;
}

sub fill {
    my ( $dbh, @child ) = @_;
    $dbh->do("DELETE FROM gchl_$_") for qw(parts lines orders);
    $dbh->do("INSERT INTO gchl_orders (id, $tenant_column, total) VALUES (1, 8, 10)");
    my $holders = join ', ', ('?') x ( 3 + @child );
    for my $row ( [ lines => 10, 1, 'own', 8 ], [ lines => 11, 1, 'foreign', 7 ],
        [ parts => 100, 10, 'own', 8 ], [ parts => 101, 10, 'foreign', 7 ] )
    {
        my ( $table, $id, $parent, $sku, $tenant ) = @$row;
        $dbh->do( "INSERT INTO gchl_$table VALUES ($holders)", undef, $id, $parent, $sku, ($tenant) x @child );
    }
    return;
}

sub foreign_kept {
    my ( $dbh, $column ) = @_;
    return join( ' ', map { join ':', @$_ } map {
        @{ $dbh->selectall_arrayref("SELECT id, sku FROM gchl_$_ WHERE $column = 7 ORDER BY id") }
    } qw(lines parts) ) eq '11:foreign 101:foreign';
}

# The line 10 has a part of another tenant below it, so it stays. Without that part it goes.
sub goes_without_foreign_part {
    my ( $dbh, $column, $write, $label ) = @_;
    is( $write->(), 'owned_children_prevent_delete', "$label: a part of another tenant keeps the line" );
    ok( foreign_kept( $dbh, $column ) && $dbh->selectrow_array('SELECT COUNT(*) FROM gchl_lines') == 2, "$label: nothing is deleted" );
    $dbh->do('DELETE FROM gchl_parts WHERE id = 101');
    is( $write->(), 'done', "$label is done" );
    is_deeply( $dbh->selectcol_arrayref('SELECT id FROM gchl_lines'), [11], "$label: only its own line is gone" );
    is( $dbh->selectrow_array('SELECT COUNT(*) FROM gchl_parts'), 0, "$label: with the part below it" );
    return;
}

sub table_spec {
    my ( $table, $rows, $owner_key, $fields, $associations ) = @_;
    my %scope_cols = ref($rows) eq 'HASH' ? map { ( $_ => 1 ) } values %$rows : ();
    return {
        source_table => "gchl_$table",
        primary_key  => 'id',
        rows         => $rows,
        field_order  => [@$fields],
        columns      => {
            map {
                my %col = ( type => $_ eq 'sku' ? 'string' : 'integer' );
                if ( $_ eq 'id' ) {
                    $col{write} = ['insert'];
                }
                elsif ( !$scope_cols{$_} && ( !defined($owner_key) || $_ ne $owner_key ) ) {
                    $col{write} = [qw(insert update)];
                }
                ( $_ => \%col );
            } @$fields,
        },
        ( $associations && %$associations ? ( associations => $associations ) : () ),
    };
}

sub orders_of {
    my ( $line, $root, $root_field, $child_field, @child ) = @_;
    my ( $line_field, @line ) = @$line;
    my @lines = ( qw(id order_id sku), @line );
    my @parts = ( qw(id line_id sku),  @child );
    my @orders = ( 'id', $root, 'total' );

    my $parts_rows = defined $child_field ? { tenant => $child_field } : 'owned';
    my $lines_rows = defined $line_field  ? { tenant => $line_field }  : 'owned';

    return Selecto::Domain->parse( {
        schema_version => 3,
        name           => 'Orders',
        source         => table_spec(
            'orders', { tenant => $root_field }, undef, \@orders,
            {
                lines => {
                    to          => 'lines',
                    on          => { id => 'order_id' },
                    join        => 'left',
                    cardinality => 'many',
                    owned       => $yes,
                    write       => [qw(insert update delete)],
                    left_out    => 'delete',
                },
            },
        ),
        schemas => {
            lines => table_spec(
                'lines', $lines_rows, 'order_id', \@lines,
                {
                    parts => {
                        to          => 'parts',
                        on          => { id => 'line_id' },
                        join        => 'left',
                        cardinality => 'many',
                        owned       => $yes,
                        write       => [qw(insert update delete)],
                        left_out    => 'delete',
                    },
                },
            ),
            parts => table_spec( 'parts', $parts_rows, 'line_id', \@parts, {} ),
        },
        writes => {
            insert => {},
            update => {},
            delete => {},
        },
    } );
}

sub orders {
    my ( $root, $root_field, $child_field, @child ) = @_;
    return orders_of( [ $child_field, @child ], @_ );
}

sub command {
    my ( $table, $operation, $assignments, $id, %metadata ) = @_;
    return Selecto::Write::Command->new(
        operation      => $operation,
        relation       => "gchl_$table",
        assignments    => $assignments,
        expected_count => 1,
        defined $id ? ( predicate => $E->eq( 'id', $id ) ) : (),
        metadata       => \%metadata,
    );
}

sub child {
    my ( $id, $parent, $command ) = @_;
    return {
        id       => $id,
        command  => $command,
        bindings => [ { from => $parent, key => 'id', field => $parent eq 'order' ? 'order_id' : 'line_id' } ],
    };
}

my $line_10 = sub { child( 'line', 'order', command( 'lines', 'update', { sku => 'own' }, 10 ) ) };
my %reaches = (
    'an update'             => sub { child( 'line', 'order', command( 'lines', 'update', { sku => 'x' }, 11 ) ) },
    'a delete'              => sub { child( 'line', 'order', command( 'lines', 'delete', {}, 11 ) ) },
    'an insert'             => sub { child( 'line', 'order', command( 'lines', 'insert', { id => 20, sku => 'new', map { $_ => 7 } @_ } ) ) },
    'an upsert'             => sub { child( 'line', 'order', command( 'lines', 'upsert', { id => 11, sku => 'x', map { $_ => 7 } @_ }, undef, conflict_target => ['id'], upsert_update_fields => ['sku'] ) ) },
    'a move'                => sub { child( 'line', 'order', command( 'lines', 'update', { map { $_ => 7 } @_ }, 10 ) ) },
    "a grandchild's update" => sub { ( $line_10->(), child( 'part', 'line', command( 'parts', 'update', { sku => 'x' }, 101 ) ) ) },
    "a grandchild's insert" => sub { ( $line_10->(), child( 'part', 'line', command( 'parts', 'insert', { id => 200, sku => 'new', map { $_ => 7 } @_ } ) ) ) },
);
my %keeps = (
    'an empty sync'             => [ sub { () }, { parent => 'order', relationship => 'lines', nodes => [], delete_missing => 1 } ],
    "a grandchild's empty sync" => [ $line_10, { parent => 'line', relationship => 'parts', nodes => [], delete_missing => 1 } ],
);
my %own = (
    'an update' => sub { $line_10->() },
    'a delete'  => sub { ( child( 'line', 'order', command( 'lines', 'delete', {}, 10 ) ) ) },
    'an insert' => sub { child( 'line', 'order', command( 'lines', 'insert', { id => 20, sku => 'new', map { $_ => 8 } @_ } ) ) },
);

sub limited_query {
    my ( $adapter, $domain, $limit ) = @_;
    return Selecto::Engine->new( adapter => $adapter, domain => $domain->with_required_predicate($limit), scope => { tenant => 8 } )
      ->query->where( $E->eq( 'id', 1 ) );
}

sub documented_sql {
    open my $page, '<:encoding(UTF-8)', "$FindBin::Bin/../docs/migration.md" or return;
    my ($sql) = do { local $/; <$page> } =~ /^## Children of a write graph follow.*?```sql\n(.*?);\n```/ms
      or BAIL_OUT('the statement is missing');
    return $sql =~ s/\border_lines\b/gchl_lines/r =~ s/\borders\b/gchl_orders/r;
}

sub code_of {
    my ($run) = @_;
    return 'done' if eval { $run->(); 1 };
    my $error = $@;
    return blessed($error) && $error->isa('Selecto::Error') ? $error->code : "died: $error";
}

for my $kind (qw(sqlite postgresql mysql mariadb)) {
    subtest $kind => sub {
        my $dbh     = connect_to($kind) or plan skip_all => "no $kind URL";
        my $adapter = Selecto->adapter( $kind => ( dbh => $dbh ) );

        my $write = sub {
            my ( $setup, $nodes, $set ) = @_;
            my ( $domain, $scope, $tenant, $query ) = @$setup;
            return code_of(
                sub {
                    my $engine = Selecto::Engine->new(
                        adapter => $adapter,
                        domain  => $domain,
                        defined $tenant ? ( scope => { tenant => $tenant } ) : (),
                    );
                    my $order = command( 'orders', 'update', { total => 11 }, 1 );
                    $order = $order->with_scope_predicate($scope) if $scope;
                    $order = $engine->enforce_query( $order, $query->($domain) ) if $query;
                    $engine->execute_graph(
                        Selecto::Write::Graph->new(
                            nodes => [ { id => 'order', command => $order }, @$nodes ],
                            $set ? ( owned_sets => [$set] ) : (),
                        )
                    );
                }
            );
        };

        my %syncs = $kind =~ /\Am/ ? () : %keeps;

        # Always supply trusted engine scope => 8 alongside required predicate / command scope in Domain v3.
        # Note: a command scope_predicate on the tenant column must agree with engine scope (8); wider
        # predicates (`in [8,9]`, `ne 7`) are tested via `with_required_predicate`.
        my $ways = sub {
            my ( $domain, $limit, $allow_cmd_scope ) = @_;
            return (
                'the required predicate' => [ $domain->with_required_predicate($limit), undef, 8 ],
                ( $allow_cmd_scope ? ( "the command's scope" => [ $domain, $limit, 8 ] ) : () ),
            );
        };

        my $limited = sub {
            my ( $name, $setup, $column, $child ) = @_;
            for my $graph ( sort keys %reaches ) {
                fill( $dbh, @$child );
                my $code = $write->( $setup, [ $reaches{$graph}->(@$child) ] );
                ok( $code ne 'done' && $code !~ /\Adied/ && foreign_kept( $dbh, $column ),
                    "$name: $graph of another tenant is refused" )
                  or diag $code;
            }
            for my $graph ( sort keys %syncs ) {
                my ( $nodes, $set ) = @{ $syncs{$graph} };
                fill( $dbh, @$child );
                if ( $graph eq 'an empty sync' ) {
                    goes_without_foreign_part( $dbh, $column, sub { $write->( $setup, [], $set ) }, "$name: $graph" );
                    next;
                }
                is( $write->( $setup, [ $nodes->(@$child) ], $set ), 'done', "$name: $graph is done" );
                ok( foreign_kept( $dbh, $column ), "$name: $graph leaves the rows of another tenant" );
                is( $dbh->selectrow_array("SELECT COUNT(*) FROM gchl_parts WHERE $column = 8"),
                    0, "$name: $graph removes the tenant's own" );
            }
            for my $graph ( sort keys %own ) {
                fill( $dbh, @$child );
                if ( $graph eq 'a delete' ) {
                    goes_without_foreign_part( $dbh, $column, sub { $write->( $setup, [ $own{$graph}->(@$child) ] ) }, "$name: $graph of the tenant's own" );
                    next;
                }
                is( $write->( $setup, [ $own{$graph}->(@$child) ] ), 'done', "$name: $graph of the tenant's own is done" );
                ok( foreign_kept( $dbh, $column ), "$name: $graph of its own leaves the others" );
            }
        };

        # 1. Root and child declare tenant `t` alike.
        create( $dbh, qw(t t) );
        {
            my $domain = orders( 't', 't', 't', 't' );
            my %ways   = ( 'the engine' => [ $domain, undef, 8 ] );
            for my $limit ( [ 'eq', $E->eq( 't', 8 ), 1 ], [ 'in', $E->in( 't', [ 8, 9 ] ), 0 ], [ 'ne', $E->ne( 't', 7 ), 0 ] ) {
                my %way = $ways->( $domain, $limit->[1], $limit->[2] );
                $ways{"$_, $limit->[0]"} = $way{$_} for keys %way;
            }
            for my $limit (
                [ 'in and ne',       $E->in( 't', [ 7, 8 ] ),    $E->ne( 't', 7 ) ],
                [ 'wide and narrow', $E->in( 't', [ 7, 8, 9 ] ), $E->in( 't', [ 8, 9 ] ) ],
                [ 'narrow and wide', $E->eq( 't', 8 ),           $E->in( 't', [ 7, 8 ] ) ],
                [ 'in and a range',  $E->in( 't', [ 7, 8 ] ),    $E->gt( 't', 7 ) ],
              )
            {
                my ( $name, @both ) = @$limit;
                my %way = $ways->( $domain, $E->all(@both), 0 );
                $ways{"$_, $name"} = $way{$_} for keys %way;
            }
            $ways{'a query with two limits'} = [
                $domain, undef, 8,
                sub { limited_query( $adapter, $_[0], $E->all( $E->in( 't', [ 7, 8 ] ), $E->ne( 't', 7 ) ) ) }
            ];
            $ways{'a bound query'} = [
                $domain, undef, 8,
                sub {
                    Selecto::Engine->new( adapter => $adapter, domain => $_[0], scope => { tenant => 8 } )
                      ->query->where( $E->eq( 'id', 1 ) );
                }
            ];
            $ways{'scope and query'} = [
                $domain, $E->eq( 't', 8 ), 8,
                sub { limited_query( $adapter, $_[0], $E->eq( 't', 8 ) ) }
            ];
            $limited->( "declared child, $_", $ways{$_}, 't', ['t'] ) for sort keys %ways;

            # Without a trusted engine tenant scope, Domain v3 refuses tenant-scoped writes.
            fill( $dbh, 't' );
            is( $write->( [$domain], [ $line_10->() ] ), 'missing_tenant_scope', 'no engine tenant refuses graph write' );
            ok( foreign_kept( $dbh, 't' ), 'no engine tenant leaves foreign rows intact' );
        }

        # 2. Lines with `rows => 'owned'` (no tenant column), above parts that have `rows => { tenant => 't' }`.
        my $below = orders_of( [undef], 't', 't', 't', 't' );
        my $in    = $E->in( 't', [ 7, 8 ] );
        my %below = (
            'the engine'               => [ $below, undef, 8 ],
            'the engine and a limit'   => [ $below->with_required_predicate( $E->eq( 't', 8 ) ), undef, 8 ],
            'the engine, a wide limit' => [ $below->with_required_predicate($in), undef, 8 ],
            $ways->( $below, $E->eq( 't', 8 ), 1 ),
        );
        for my $way ( sort keys %below ) {
            my $name = "parts below owned lines, $way";
            for my $graph ( grep { /grandchild/ } sort keys %reaches ) {
                fill( $dbh, 't' );
                my $code = $write->( $below{$way}, [ $reaches{$graph}->('t') ] );
                ok( $code =~ /\A(?:cardinality|tenant)_mismatch\z/ && foreign_kept( $dbh, 't' ),
                    "$name: $graph of another tenant is refused" )
                  or diag $code;
            }
            fill( $dbh, 't' );
            my $part = child( 'part', 'line', command( 'parts', 'update', { sku => 'x' }, 100 ) );
            is( $write->( $below{$way}, [ $line_10->(), $part ] ), 'done', "$name: an update of its own is done" );
            my ( $nodes, $set ) = @{ $syncs{"a grandchild's empty sync"} // next };
            fill( $dbh, 't' );
            is( $write->( $below{$way}, [ $nodes->() ], $set ), 'done', "$name: an empty sync is done" );
            ok( foreign_kept( $dbh, 't' ), "$name: an empty sync leaves the rows of another tenant" );
        }

        # 3. Other names: root declares `org`, children declare `t`.
        create( $dbh, qw(org t) );
        my $other = orders( 'org', 'org', 't', 't' );
        my %other = ( 'the engine' => [ $other, undef, 8 ] );
        for my $limit ( [ 'eq', $E->eq( 'org', 8 ), 1 ], [ 'in', $E->in( 'org', [ 8, 9 ] ), 0 ], [ 'ne', $E->ne( 'org', 7 ), 0 ] ) {
            my %way = $ways->( $other, $limit->[1], $limit->[2] );
            $other{"$_, $limit->[0]"} = $way{$_} for keys %way;
        }
        $limited->( "other names, $_", $other{$_}, 't', ['t'] ) for sort keys %other;

        # 4. A child with the root's column and a tenant of its own name (`site`) is limited on `site`.
        create( $dbh, qw(org org site) );
        my $both = orders( 'org', 'org', 'site', qw(org site) );
        my $listed = sub {
            my %way = $ways->( $_[0], $E->in( 'org', [ 8, 9 ] ), 0 );
            return map { ( "$_, a list" => $way{$_} ) } keys %way;
        };
        my %both = ( 'the engine' => [ $both, undef, 8 ], $ways->( $both, $E->eq( 'org', 8 ), 1 ), $listed->($both) );
        for my $way ( sort keys %both ) {
            fill( $dbh, qw(org site) );
            is( $write->( $both{$way}, [ $line_10->() ] ), 'done', "both columns, $way: its own line is updated" );
            is( $write->( $both{$way}, [ $reaches{'an update'}->() ] ), 'cardinality_mismatch', "both columns, $way: another tenant's is not" );
            for my $column (qw(org site)) {
                fill( $dbh, qw(org site) );
                $dbh->do("UPDATE gchl_lines SET $column = 3");
                my $stored = $dbh->selectall_arrayref('SELECT * FROM gchl_lines ORDER BY id');
                my $label  = "both columns, $way, $column of another tenant";
                if ( $column eq 'org' ) {
                    is( $write->( $both{$way}, [ $line_10->() ] ), 'done', "$label: updated" );
                    my %new = ( id => 20, sku => 'new', org => 3, site => 8 );
                    is( $write->( $both{$way}, [ child( 'line', 'order', command( 'lines', 'insert', \%new ) ) ] ), 'done', "$label: inserted" );
                    $dbh->do('DELETE FROM gchl_parts WHERE id = 101');
                    is( $write->( $both{$way}, [ child( 'line', 'order', command( 'lines', 'delete', {}, 10 ) ) ] ), 'done', "$label: deleted" );
                    next;
                }
                is( $write->( $both{$way}, [ $line_10->() ] ), 'cardinality_mismatch', "$label: not updated" );
                is( $write->( $both{$way}, [ child( 'line', 'order', command( 'lines', 'delete', {}, 10 ) ) ] ), 'cardinality_mismatch', "$label: not deleted" );
                my %new = ( id => 20, sku => 'new', org => 8, site => 3 );
                is( $write->( $both{$way}, [ child( 'line', 'order', command( 'lines', 'insert', \%new ) ) ] ), 'tenant_mismatch', "$label: not inserted" );
                is( $write->( $both{$way}, [], $keeps{'an empty sync'}[1] ), 'done', "$label: a sync is done" ) if %syncs;
                is_deeply( $dbh->selectall_arrayref('SELECT * FROM gchl_lines ORDER BY id'), $stored, "$label: the lines are as before" );
            }
        }

        # 5. The statement of docs/migration.md that finds children of another tenant.
        if ( defined( my $find = documented_sql() ) ) {
            create( $dbh, qw(tenant_id tenant_id) );
            fill( $dbh, 'tenant_id' );
            $dbh->do(q{INSERT INTO gchl_lines VALUES (12, 1, 'none', NULL)});
            is_deeply( [ sort { $a <=> $b } @{ $dbh->selectcol_arrayref($find) } ], [ 11, 12 ], 'the documented statement finds them' );
        }
        drop($dbh);
        $dbh->disconnect;
    };
}

done_testing;
