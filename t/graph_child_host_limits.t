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
# and grandchildren too, wherever it says so: the engine's tenant, the domain's
# required predicate, the scope of the root's command, or the limits of the
# query that guards it. Order 1 of tenant 8 holds line 11 of tenant 7, and
# line 10 holds part 101 of tenant 7.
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

# The tenant column of the orders, and those of lines and parts.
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

# True while the rows of tenant 7 are as they were, and no others are its.
sub foreign_kept {
    my ( $dbh, $column ) = @_;
    return join( ' ', map { join ':', @$_ } map {
        @{ $dbh->selectall_arrayref("SELECT id, sku FROM gchl_$_ WHERE $column = 7 ORDER BY id") }
    } qw(lines parts) ) eq '11:foreign 101:foreign';
}

sub writes {
    my ( $fields, %relationships ) = @_;
    return {
        operations    => { map { $_ => { enabled => $yes } } qw(insert update delete upsert) },
        fields        => { map { $_ => { insertable => $yes, updatable => $yes } } @$fields },
        relationships => \%relationships,
        unique_keys   => { primary => ['id'] },
    };
}

sub source {
    my ( $table, $tenant_field, @fields ) = @_;
    return {
        source_table => "gchl_$table",
        primary_key  => 'id',
        defined $tenant_field ? ( tenant_field => $tenant_field ) : (),
        fields       => [@fields],
        columns      => { map { $_ => { type => $_ eq 'sku' ? 'string' : 'integer' } } @fields },
        associations => {},
    };
}

sub owned {
    my ( $domain, $key ) = @_;
    return {
        writable => $yes, cardinality => 'many', ownership => 'owned', strategy => 'sync',
        delete_missing => $yes, parent_key => 'id', child_key => $key, identity_fields => ['id'],
        allowed_ops => [qw(insert update delete upsert)], domain => $domain,
    };
}

sub orders {
    my ( $root, $root_field, $child_field, @child ) = @_;
    return orders_of( [ $child_field, @child ], @_ );
}

# As above, with lines that declare $line->[0] as their tenant and have the
# columns in the rest of it.
sub orders_of {
    my ( $line, $root, $root_field, $child_field, @child ) = @_;
    my ( $line_field, @line ) = @$line;
    my @lines = ( qw(id order_id sku), @line );
    my @parts = ( qw(id line_id sku),  @child );
    my $parts = {
        schema_version => 1, name => 'Parts', schemas => {}, joins => {},
        source => source( 'parts', $child_field, @parts ), writes => writes( \@parts ),
    };
    my $lines = {
        schema_version => 1, name => 'Lines', schemas => {}, joins => {},
        source => source( 'lines', $line_field, @lines ),
        writes => writes( \@lines, parts => owned( $parts, 'line_id' ) ),
    };
    my @orders = ( 'id', $root, 'total' );
    return Selecto::Domain->parse(
        {
            schema_version => 1, name => 'Orders', schemas => {}, joins => {},
            source => source( 'orders', $root_field, @orders ),
            writes => writes( \@orders, lines => owned( $lines, 'order_id' ) ),
        }
    );
}

# $domain with writes.scope.tenant on each child.
sub scoped {
    my ( $domain, $column ) = @_;
    my $contract = $domain->as_contract;
    my $lines    = $contract->{writes}{relationships}{lines}{domain};
    for my $child ( $lines, $lines->{writes}{relationships}{parts}{domain} ) {
        $child->{source}{tenant_field} //= $column;
        $child->{writes}{scope} = { tenant => { field => $column } };
    }
    return Selecto::Domain->parse($contract);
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
    return { id => $id, command => $command,
        bindings => [ { from => $parent, key => 'id', field => $parent eq 'order' ? 'order_id' : 'line_id' } ] };
}

# What each graph does, for a child tenant column: nodes and owned sets.
my $line_10 = sub { child( 'line', 'order', command( 'lines', 'update', { sku => 'own' }, 10 ) ) };
my %reaches = (
    'an update'           => sub { child( 'line', 'order', command( 'lines', 'update', { sku => 'x' }, 11 ) ) },
    'a delete'            => sub { child( 'line', 'order', command( 'lines', 'delete', {}, 11 ) ) },
    'an insert'           => sub { child( 'line', 'order', command( 'lines', 'insert', { id => 20, sku => 'new', map { $_ => 7 } @_ } ) ) },
    'an upsert'           => sub { child( 'line', 'order', command( 'lines', 'upsert', { id => 11, sku => 'x', map { $_ => 7 } @_ }, undef, conflict_target => ['id'], upsert_update_fields => ['sku'] ) ) },
    'a move'              => sub { child( 'line', 'order', command( 'lines', 'update', { map { $_ => 7 } @_ }, 10 ) ) },
    "a grandchild's update" => sub { ( $line_10->(), child( 'part', 'line', command( 'parts', 'update', { sku => 'x' }, 101 ) ) ) },
    "a grandchild's insert" => sub { ( $line_10->(), child( 'part', 'line', command( 'parts', 'insert', { id => 200, sku => 'new', map { $_ => 7 } @_ } ) ) ) },
);
my %keeps = (
    'an empty sync' => [ sub { () }, { parent => 'order', relationship => 'lines', nodes => [], delete_missing => 1 } ],
    "a grandchild's empty sync" => [ $line_10, { parent => 'line', relationship => 'parts', nodes => [], delete_missing => 1 } ],
);
my %own = (
    'an update' => sub { $line_10->() },
    'a delete'  => sub { ( child( 'line', 'order', command( 'lines', 'delete', {}, 10 ) ) ) },
    'an insert' => sub { child( 'line', 'order', command( 'lines', 'insert', { id => 20, sku => 'new', map { $_ => 8 } @_ } ) ) },
);

# Order 1, read by an engine that is limited to $limit.
sub limited_query {
    my ( $adapter, $domain, $limit ) = @_;
    return Selecto::Engine->new( adapter => $adapter, domain => $domain->with_required_predicate($limit) )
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
                    my $engine = Selecto::Engine->new( adapter => $adapter, domain => $domain,
                        defined $tenant ? ( scope => { tenant => $tenant } ) : () );
                    my $order = command( 'orders', 'update', { total => 11 }, 1 );
                    $order = $order->with_scope_predicate($scope) if $scope;
                    $order = $engine->enforce_query( $order, $query->($domain) ) if $query;
                    $engine->execute_graph(
                        Selecto::Write::Graph->new(
                            nodes => [ { id => 'order', command => $order }, @$nodes ],
                            $set ? ( owned_sets => [$set] ) : ()
                        )
                    );
                }
            );
        };

        # MySQL and MariaDB have no owned sets: no graph removes rows there.
        my %syncs = $kind =~ /\Am/ ? () : %keeps;

        # The host's limit, wherever it is said, as [domain, scope, tenant, query].
        my $ways = sub {
            my ( $domain, $limit ) = @_;
            return (
                'the required predicate' => [ $domain->with_required_predicate($limit) ],
                "the command's scope"    => [ $domain, $limit ],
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
                is( $write->( $setup, [ $nodes->(@$child) ], $set ), 'done', "$name: $graph is done" );
                ok( foreign_kept( $dbh, $column ), "$name: $graph leaves the rows of another tenant" );
                my $table = $graph =~ /grand/ ? 'parts' : 'lines';
                is( $dbh->selectrow_array("SELECT COUNT(*) FROM gchl_$table WHERE $column = 8"),
                    0, "$name: $graph removes the tenant's own" );
            }
            for my $graph ( sort keys %own ) {
                fill( $dbh, @$child );
                is( $write->( $setup, [ $own{$graph}->(@$child) ] ), 'done', "$name: $graph of the tenant's own is done" );
                ok( foreign_kept( $dbh, $column ), "$name: $graph of its own leaves the others" );
            }
        };
        my $refused = sub {
            my ( $name, $setup, $column, $child ) = @_;
            my %graphs = (
                ( map { $_ => [ $reaches{$_} ] } keys %reaches ),
                ( map { ( "$_ of its own" => [ $own{$_} ] ) } keys %own ), %keeps
            );
            for my $graph ( sort keys %graphs ) {
                my ( $nodes, $set ) = @{ $graphs{$graph} };
                fill( $dbh, @$child );
                is( $write->( $setup, [ $nodes->(@$child) ], $set ), 'missing_tenant_scope', "$name: $graph is refused" );
                ok( foreign_kept( $dbh, $column ), "$name: $graph changes nothing" );
            }
        };

        # Root and child name their tenant alike, or the child only has the column.
        create( $dbh, qw(t t) );
        for my $declared ( 't', undef ) {
            my $domain = orders( 't', 't', $declared, 't' );
            my $child  = defined $declared ? 'a declared child' : 'an undeclared child';
            my %ways   = ( 'the engine' => [ $domain, undef, 8 ] );
            for my $limit ( [ 'eq', $E->eq( 't', 8 ) ], [ 'in', $E->in( 't', [ 8, 9 ] ) ], [ 'ne', $E->ne( 't', 7 ) ] ) {
                my %way = $ways->( $domain, $limit->[1] );
                $ways{"$_, $limit->[0]"} = $way{$_} for keys %way;
            }
            # Two limits of one column: the children get what both admit.
            for my $limit (
                [ 'in and ne', $E->in( 't', [ 7, 8 ] ), $E->ne( 't', 7 ) ],
                [ 'wide and narrow', $E->in( 't', [ 7, 8, 9 ] ), $E->in( 't', [ 8, 9 ] ) ],
                [ 'narrow and wide', $E->eq( 't', 8 ), $E->in( 't', [ 7, 8 ] ) ],
                [ 'in and a range',  $E->in( 't', [ 7, 8 ] ), $E->gt( 't', 7 ) ],
              )
            {
                my ( $name, @both ) = @$limit;
                my %way = $ways->( $domain, $E->all(@both) );
                $ways{"$_, $name"} = $way{$_} for keys %way;
                $ways{"predicate and scope, $name"} = [ $domain->with_required_predicate( $both[0] ), $both[1] ];
            }
            $ways{'a query with two limits'} = [
                $domain, $E->in( 't', [ 7, 8, 9 ] ), undef,
                sub { limited_query( $adapter, $_[0], $E->all( $E->in( 't', [ 7, 8 ] ), $E->ne( 't', 7 ) ) ) }
            ];
            $ways{'a bound query'} = [ $domain, $E->in( 't', [ 7, 8 ] ), undef,
                sub {
                    Selecto::Engine->new( adapter => $adapter, domain => $_[0], scope => { tenant => 8 } )
                      ->query->where( $E->eq( 'id', 1 ) );
                } ] if defined $declared;
            $ways{'scope and query'} = [
                $domain, $E->in( 't', [ 7, 8 ] ), undef,
                sub { limited_query( $adapter, $_[0], $E->eq( 't', 8 ) ) }
            ];
            $limited->( "$child, $_", $ways{$_}, 't', ['t'] ) for sort keys %ways;
        }

        # Lines that know of no tenant, above parts that have one.
        my $below = orders_of( [undef], 't', 't', 't', 't' );
        my $in    = $E->in( 't', [ 7, 8 ] );
        my %below = (
            'the engine'               => [ $below, undef, 8 ],
            'the engine and a limit'   => [ $below->with_required_predicate( $E->eq( 't', 8 ) ), undef, 8 ],
            'the engine, a wide limit' => [ $below->with_required_predicate($in), undef, 8 ],
            'the engine, a wide scope' => [ $below, $in, 8 ],
            $ways->( $below, $E->eq( 't', 8 ) ),
        );
        for my $way ( sort keys %below ) {
            my $name = "parts below lines without a tenant, $way";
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

        # A limit that cannot be told of a child, and one that says nothing of it.
        my $domain = orders( 't', 't', 't', 't' );
        my %mixed  = $ways->( $domain, $E->any( $E->eq( 't', 8 ), $E->gt( 'total', 5 ) ) );
        $refused->( "a limit with another column, $_", $mixed{$_}, 't', ['t'] ) for sort keys %mixed;
        my %describes = ( 'no limit' => [$domain], $ways->( $domain, $E->gt( 'total', 5 ) ) );
        for my $way ( sort keys %describes ) {
            my $name = "no tenant named, $way";
            fill( $dbh, 't' );
            is( $write->( $describes{$way}, [ $reaches{'an update'}->() ] ), 'cardinality_mismatch', "$name: an update leaves the line of another tenant than the order's" );
            is( $write->( $describes{$way}, [ $line_10->() ] ), 'done', "$name: an update reaches the order's own line" );
            next unless %syncs;
            is( $write->( $describes{$way}, [], $keeps{'an empty sync'}[1] ), 'done', "$name: a sync is done" );
            is_deeply( $dbh->selectcol_arrayref('SELECT id FROM gchl_lines'), [11], "$name: it leaves the other tenant's line" );
        }

        # Two orders in one graph, each limited by its own command.
        for my $case ( [ 12, 9, 'done' ], [ 13, 8, 'cardinality_mismatch' ] ) {
            my ( $id, $tenant, $expected ) = @$case;
            fill( $dbh, 't' );
            $dbh->do('INSERT INTO gchl_orders VALUES (2, 9, 10)');
            $dbh->do( "INSERT INTO gchl_lines VALUES ($id, 2, 'own', $tenant)");
            my $second = command( 'orders', 'update', { total => 12 }, 2 )->with_scope_predicate( $E->eq( 't', 9 ) );
            is(
                $write->(
                    [ $domain, $E->eq( 't', 8 ) ],
                    [
                        $line_10->(),
                        { id => 'second', command => $second, bindings => [] },
                        { %{ child( 'other', 'order', command( 'lines', 'update', { sku => 'x' }, $id ) ) },
                            bindings => [ { from => 'second', key => 'id', field => 'order_id' } ] },
                    ]
                ),
                $expected, "two orders: a line of tenant $tenant under the order of tenant 9"
            );
        }

        # The host limits a column that only the child declares as its tenant.
        for my $root ( undef, 'id' ) {
            my $of   = orders( 't', $root, 't', 't' );
            my $name = defined $root ? 'the root declares another tenant' : 'the root declares no tenant';
            for my $limit ( [ 'eq', $E->eq( 't', 8 ) ], [ 'ne', $E->ne( 't', 7 ) ], [ 'or', $E->any( $E->eq( 't', 8 ), $E->gt( 'total', 5 ) ) ] ) {
                my %way = $ways->( $of, $limit->[1] );
                $refused->( "$name, $_, $limit->[0]", $way{$_}, 't', ['t'] ) for sort keys %way;
            }
            $refused->( "$name, the engine", [ $of, undef, 8 ], 't', ['t'] ) unless defined $root;
        }

        # Nor does the root's own tenant say it, unless it lies within that limit.
        create( $dbh, qw(org t) );
        $dbh->do('ALTER TABLE gchl_orders ADD COLUMN t INTEGER');
        my $two = orders( 'org', 'org', 't', 't' );
        {
            my $contract = $two->as_contract;
            $contract->{source}{columns}{t} = { type => 'integer' };
            push @{ $contract->{source}{fields} }, 't';
            $two = Selecto::Domain->parse($contract);
        }
        my $within   = sub {
            my ( $name, $setup, $expected ) = @_;
            fill( $dbh, 't' );
            $dbh->do('UPDATE gchl_orders SET t = 8');
            my @sync = %syncs ? ( [], $keeps{'an empty sync'}[1] ) : [ $reaches{'an update'}->('t') ];
            my $code = $write->( $setup, @sync );
            is( $code, %syncs || $expected ne 'done' ? $expected : 'cardinality_mismatch', $name );
            ok( foreign_kept( $dbh, 't' ), "$name: the rows of another tenant stay" );
        };
        for my $case (
            [ 'org in (7, 8), t = 8',  $E->in( 'org', [ 7, 8 ] ), $E->eq( 't', 8 ),        'missing_tenant_scope' ],
            [ 'org = 8, t = 8',        $E->eq( 'org', 8 ),        $E->eq( 't', 8 ),        'done' ],
            [ 'org = 8, t in (8, 9)',  $E->eq( 'org', 8 ),        $E->in( 't', [ 8, 9 ] ), 'done' ],
            [ 'org = 8, t <> 7',       $E->eq( 'org', 8 ),        $E->ne( 't', 7 ),        'missing_tenant_scope' ],
            [ 'org = 8, t > 7',        $E->eq( 'org', 8 ),        $E->gt( 't', 7 ),        'missing_tenant_scope' ],
            [ 'org <> 7, t = 8',       $E->ne( 'org', 7 ),        $E->eq( 't', 8 ),        'missing_tenant_scope' ],
          )
        {
            my ( $name, $org, $t, $expected ) = @$case;
            my %way = $ways->( $two, $E->all( $org, $t ) );
            $within->( "$name, $_", $way{$_}, $expected ) for sort keys %way;
        }
        $within->( 'bound 8, t = 8', [ $two, $E->eq( 't', 8 ), 8 ], 'done' );
        $within->( 'bound 8, t = 9 or 8', [ $two, $E->any( $E->eq( 't', 8 ), $E->eq( 't', 9 ) ), 8 ], 'missing_tenant_scope' );
        $within->( 'bound 8, t is set', [ $two, $E->not_null('t'), 8 ], 'missing_tenant_scope' );

        # The tenant of a query that guards a root without a tenant_field.
        create( $dbh, qw(t t) );
        my $loose = orders( 't', undef, 't', 't' );
        my $bound = sub {
            Selecto::Engine->new( adapter => $adapter, domain => $_[0], scope => { tenant => 8 } )
              ->query->where( $E->eq( 'id', 1 ) );
        };
        $refused->( 'a query of a bound engine', [ $loose, undef, undef, $bound ], 't', ['t'] );
        $refused->( 'a query of the same bound engine', [ $loose, undef, 8, $bound ], 't', ['t'] );

        # Other names: the declared tenant of the root is that of the child.
        create( $dbh, qw(org t) );
        my $other = orders( 'org', 'org', 't', 't' );
        my %other = ( 'the engine' => [ $other, undef, 8 ] );
        for my $limit ( [ 'eq', $E->eq( 'org', 8 ) ], [ 'in', $E->in( 'org', [ 8, 9 ] ) ], [ 'ne', $E->ne( 'org', 7 ) ] ) {
            my %way = $ways->( $other, $limit->[1] );
            $other{"$_, $limit->[0]"} = $way{$_} for keys %way;
        }
        $limited->( "other names, $_", $other{$_}, 't', ['t'] ) for sort keys %other;

        # Children with writes.scope.tenant: what earlier versions held as well.
        my $scoped = scoped( $other, 't' );
        $limited->( 'children with a scope, the engine', [ $scoped, undef, 8 ], 't', ['t'] );
        my %unbound = $ways->( $scoped, $E->eq( 'org', 8 ) );
        $refused->( "children with a scope, $_", $unbound{$_}, 't', ['t'] ) for sort keys %unbound;

        # A child with the root's column and a tenant of its own name is limited on
        # its own: the root's column is an ordinary one there.
        create( $dbh, qw(org org site) );
        my $both = orders( 'org', 'org', 'site', qw(org site) );
        my $listed = sub {
            my %way = $ways->( $_[0], $E->in( 'org', [ 8, 9 ] ) );
            return map { ( "$_, a list" => $way{$_} ) } keys %way;
        };
        my %both = ( 'the engine' => [ $both, undef, 8 ], $ways->( $both, $E->eq( 'org', 8 ) ), $listed->($both) );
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
                    is( $write->( $both{$way}, [ child( 'line', 'order', command( 'lines', 'delete', {}, 10 ) ) ] ), 'done', "$label: deleted" );
                    next;
                }
                is( $write->( $both{$way}, [ $line_10->() ] ), 'cardinality_mismatch', "$label: not updated" );
                is( $write->( $both{$way}, [ child( 'line', 'order', command( 'lines', 'delete', {}, 10 ) ) ] ), 'cardinality_mismatch', "$label: not deleted" );
                my %new = ( id => 20, sku => 'new', org => 8, site => 8, $column => 3 );
                is( $write->( $both{$way}, [ child( 'line', 'order', command( 'lines', 'insert', \%new ) ) ] ), 'tenant_mismatch', "$label: not inserted" );
                is( $write->( $both{$way}, [], $keeps{'an empty sync'}[1] ), 'done', "$label: a sync is done" ) if %syncs;
                is_deeply( $dbh->selectall_arrayref('SELECT * FROM gchl_lines ORDER BY id'), $stored, "$label: the lines are as before" );
            }
        }

        # Root and child pin a second column with writes.scope.tenant. A limit of
        # one command or guard on it lets no write store a value there, so
        # none can name another tenant beside it. Only the host's pin does.
        create( $dbh, qw(t t s) );
        $dbh->do('ALTER TABLE gchl_orders ADD COLUMN s INTEGER');
        my %pinned_writes = (
            'an insert for another tenant' => command( 'lines', 'insert', { id => 20, sku => 'new', t => 7, s => 5 } ),
            'an insert'                    => command( 'lines', 'insert', { id => 20, sku => 'new', t => 8, s => 5 } ),
            'a move'                       => command( 'lines', 'update', { t => 7, s => 5 }, 10 ),
        );
        for my $declared ( undef, 't' ) {
            my $contract = orders( 't', 't', $declared, qw(t s) )->as_contract;
            push @{ $contract->{source}{fields} }, 's';
            $contract->{source}{columns}{s} = { type => 'integer' };
            my $lines = $contract->{writes}{relationships}{lines}{domain};
            $lines->{source}{tenant_field} //= 's';
            $_->{writes}{scope} = { tenant => { field => 's' } } for $contract, $lines;
            my $pinned = Selecto::Domain->parse($contract);
            my $s      = $E->eq( 's', 5 );
            my %pins   = (
                'the command' => [ $pinned, $s, 8 ],
                'a guard'     => [ $pinned, undef, 8, sub {
                    Selecto::Engine->new( adapter => $adapter, domain => $_[0]->with_required_predicate($s), scope => { tenant => 8 } )
                      ->query->where( $E->eq( 'id', 1 ) );
                } ],
            );
            for my $way ( sort keys %pins ) {
                for my $graph ( sort keys %pinned_writes ) {
                    fill( $dbh, qw(t s) );
                    $dbh->do('UPDATE gchl_orders SET s = 5');
                    $dbh->do('UPDATE gchl_lines SET s = 5');
                    my $name = 'a pinned column, ' . ( $declared ? 'declared child' : 'child' ) . ", $way: $graph";
                    is( $write->( $pins{$way}, [ child( 'line', 'order', $pinned_writes{$graph} ) ] ),
                        $declared && $graph ne 'an insert' ? 'tenant_mismatch' : 'missing_tenant_scope', $name );
                    is( $dbh->selectrow_array('SELECT COUNT(*) FROM gchl_lines'), 2, "$name stores nothing" );
                }
            }
            # The rows that are there are held to the limit, whoever says it.
            for my $way ( sort keys %pins ) {
                next unless %syncs;
                fill( $dbh, qw(t s) );
                $dbh->do('UPDATE gchl_orders SET s = 5');
                $dbh->do('UPDATE gchl_lines SET t = 8, s = id - 5');
                is( $write->( $pins{$way}, [], $keeps{'an empty sync'}[1] ), 'done', "a pinned column, $way: a sync is done" );
                is_deeply( $dbh->selectcol_arrayref('SELECT id FROM gchl_lines'), [11], "a pinned column, $way: it leaves the rows outside" );
            }
            fill( $dbh, qw(t s) );
            $dbh->do('UPDATE gchl_orders SET s = 5');
            is( $write->( [ $pinned->with_required_predicate($s), undef, 8 ],
                    [ child( 'line', 'order', $pinned_writes{'an insert'} ) ] ), 'done', 'the host pins it' );
        }

        # The statement of docs/migration.md that finds children of another tenant.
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
