use 5.034;
use strict;
use warnings;
use FindBin ();
use lib "$FindBin::Bin/lib";
use Test::More;
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Domain              ();
use Selecto::Engine              ();
use Selecto::Expression          ();
use Selecto::Write               ();
use Selecto::Write::ParentTenant ();
use TestDatabases                ();

# Orders and their lines declare one or two tenant columns, by several names. The lines
# are held to the row of their order by the only column of both, or by those of one name.
# Where neither says which column of the order is that of the lines, no line is written.
# Synthetic data only.

my $E = 'Selecto::Expression';

sub document {
    my ( $table, $columns, $scoped, %more ) = @_;

    # With a plus, the table has the column but does not declare it.
    my $tenants = [ grep { !/\A\+/ } @$columns ];
    my @fields  = ( qw(id order_id qty), map { s/\A\+//r } grep { $_ ne 'id' } @$columns );
    return { schema_version => 1, name => $table, joins => {}, schemas => {},
        source => { source_table => $table, primary_key => 'id', tenant_field => $tenants->[0], fields => \@fields,
            columns => { map { ( $_ => { type => 'integer' } ) } @fields }, associations => {} },
        writes => { operations => { map { ( $_ => { enabled => 1 } ) } qw(insert update delete) },
            fields => { map { ( $_ => { insertable => 1, updatable => 1 } ) } @fields },
            ( $scoped || @$tenants > 1 ? ( scope => { tenant => { field => $tenants->[-1] } } ) : () ), %more } };
}

sub orders {
    my ( $above, $below, $sync, $associated, $scoped, @rules ) = @_;
    my $lines  = document( 'gpc_lines', $below, $scoped );
    my $orders = document( 'gpc_orders', $above, $scoped, relationships => { lines => {
        writable => 1, ownership => 'owned', cardinality => 'many', table => 'gpc_lines', parent_key => 'id', child_key => 'order_id',
        identity_fields => ['id'], allowed_ops => [qw(insert update delete)],
        ( $sync ? ( strategy => 'sync', delete_missing => 1 ) : () ), @rules, domain => $lines } } );
    if ($associated) {
        $orders->{schemas} = { lines => $lines->{source} };
        $orders->{source}{associations}{lines} = { queryable => 'lines', owner_key => 'id', related_key => 'order_id', cardinality => 'many' };
    }
    return Selecto::Domain->parse($orders);
}

for my $name ( TestDatabases::names() ) {
    my $dbh     = TestDatabases::connect_to($name);
    my $adapter = Selecto->adapter( $name => ( dbh => $dbh ) );
    my $clear   = sub { $dbh->do("DROP TABLE IF EXISTS $_") for qw(gpc_lines gpc_orders) };
    for my $shape (
        [ ['org'], ['org'], 1 ], [ ['org'], ['tenant_id'], 1 ], [ ['org'], [qw(org site_id)], 1 ],
        [ [qw(org site_id)], ['org'], 1 ], [ [qw(org site_id)], [qw(org region)], 1 ],
        [ ['org'], [qw(tenant_id site_id)], 0 ], [ [qw(tenant_id site_id)], ['org'], 0 ], [ [qw(tenant_id site_id)], [qw(org region)], 0 ],
      )
    {
        my ( $above, $below, $known ) = @$shape;
        for my $try ( map { my $host = $_; map { [ $host, $_ & 1, $_ & 2 ] } 0 .. 3 } 'nothing', 'a list', 'a tenant' ) {
            my ( $host, $associated, $scoped ) = @$try;
            for my $write ( 'a change', 'a new line', 'a full set' ) {
                $clear->();
                my $typed  = sub { join ', ', map { "$_ integer" } @{ $_[0] } };
                my $values = sub { join ', ', map { $_[1] } @{ $_[0] } };
                $dbh->do($_)
                  for "CREATE TABLE gpc_orders (id integer PRIMARY KEY, order_id integer, qty integer, ${\ $typed->($above) })",
                  "CREATE TABLE gpc_lines (id integer PRIMARY KEY, order_id integer, qty integer, ${\ $typed->($below) })",
                  "INSERT INTO gpc_orders VALUES (1, NULL, 1, ${\ $values->( $above, 7 ) })",
                  "INSERT INTO gpc_lines VALUES (10, 1, 1, ${\ $values->( $below, 7 ) }), (18, 1, 1, ${\ $values->( $below, 8 ) })";
                my $stored = sub { join ' ', map { join ':', @$_ } @{ $dbh->selectall_arrayref("SELECT id, qty FROM gpc_lines $_[0] ORDER BY id") } };
                my ( $before, $theirs ) = map { $stored->($_) } '', 'WHERE id <> 10';
                my $sync = $write eq 'a full set';
                my $code = eval {
                    my $domain = orders( $above, $below, $sync, $associated, $scoped );
                    my @listed = $host eq 'nothing' ? () : $host eq 'a list' ? @$above : @$above[ 1 .. $#$above ];
                    $domain = $domain->with_required_predicate( $E->all( map { $E->in( $_ => 7, 8 ) } @listed ) ) if @listed;
                    my $engine = Selecto::Engine->new( domain => $domain, adapter => $adapter,
                        ( $host eq 'a tenant' ? ( scope => { tenant => 7 } ) : () ) );
                    my @lines = $sync ? () : { id => 'line', bindings => [ { field => 'order_id', from => 'order', key => 'id' } ],
                        command => Selecto::Write::Command->new( relation => 'gpc_lines', expected_count => 1, $write eq 'a change'
                            ? ( operation => 'update', assignments => { qty => 9 }, predicate => $E->eq( id => 18 ) )
                            : ( operation => 'insert', assignments => { id => 12, qty => 9, map { ( $_ => 8 ) } @$below } ) ) };
                    $engine->execute_graph( Selecto::Write::Graph->new(
                        nodes => [ { id => 'order', command => Selecto::Write::Command->new( relation => 'gpc_orders', operation => 'update',
                            expected_count => 1, assignments => { qty => 9 }, predicate => $E->eq( id => 1 ) ) }, @lines ],
                        ( $sync ? ( owned_sets => [ { parent => 'order', relationship => 'lines', nodes => [], delete_missing => 1 } ] ) : () ) ) );
                    'stored';
                } // ( blessed($@) && $@->isa('Selecto::Error') ? $@->code : "died: $@" );
                my $label = "$name, @$above over @$below, the host gives $host, association " . ( $associated ? 1 : 0 ) . ', scope ' . ( $scoped ? 1 : 0 ) . ", $write";
                diag "$label: $code " . ( ref $@ ? $@->message : '' ) if $ENV{WHY};
                is $stored->('WHERE id <> 10'), $theirs, "$label: the other tenant keeps its lines ($code)";

                # The engine's own tenant holds the first column of both.
                next if $known || $host eq 'a tenant' && $code eq 'stored';
                is $stored->(''), $before, "$label: nothing is written";
                isnt $code, 'stored', "$label: is refused";
                unlike $code, qr/\Adied/, "$label: a documented code";
            }
        }
    }

    # Lines that declare site_id are held on that. The org that they also store is an
    # ordinary column: lines 10, 11 and 13 are of tenant 7.
    for my $try ( map { my $host = $_; map { [ $host, @$_ ] } [ 0, 0 ], [ 1, 1 ] } 'nothing', 'a list', 'a tenant', "the command's scope" ) {
        my ( $host, $associated, $scoped ) = @$try;
        my $run = sub {
            my ( $rules, $sync, @lines ) = @_;
            $clear->();
            $dbh->do($_)
              for 'CREATE TABLE gpc_orders (id integer PRIMARY KEY, order_id integer, qty integer, org integer)',
              'CREATE TABLE gpc_lines (id integer PRIMARY KEY, order_id integer, qty integer, site_id integer, org integer)',
              'INSERT INTO gpc_orders VALUES (1, NULL, 1, 7)',
              'INSERT INTO gpc_lines VALUES (10, 1, 1, 7, 7), (11, 1, 2, 7, 8), (12, 1, 3, 8, 7), (13, 1, 4, 7, NULL), (14, 1, 5, NULL, 7)';
            return eval {
                my $domain = orders( ['org'], [qw(site_id +org)], $sync, $associated, $scoped, @$rules );
                $domain = $domain->with_required_predicate( $E->in( org => 7, 8 ) ) if $host eq 'a list';
                my $engine = Selecto::Engine->new( domain => $domain, adapter => $adapter, ( $host eq 'a tenant' ? ( scope => { tenant => 7 } ) : () ) );
                my @nodes = map {
                    my ( $operation, $id, %set ) = @$_;
                    { id => "line_$id", bindings => [ { field => 'order_id', from => 'order', key => 'id' } ],
                        command => Selecto::Write::Command->new( relation => 'gpc_lines', operation => $operation, expected_count => 1,
                            assignments => { ( $operation eq 'insert' ? ( id => $id ) : () ), %set }, ( $operation eq 'insert' ? () : ( predicate => $E->eq( id => $id ) ) ) ) }
                } @lines;
                $engine->execute_graph( Selecto::Write::Graph->new(
                    nodes => [ { id => 'order', command => Selecto::Write::Command->new( relation => 'gpc_orders', operation => 'update', expected_count => 1,
                        assignments => { qty => 9 }, predicate => $E->eq( id => 1 ),
                        ( $host eq "the command's scope" ? ( scope_predicate => $E->eq( org => 7 ) ) : () ) ) }, @nodes ],
                    ( $sync ? ( owned_sets => [ { parent => 'order', relationship => 'lines', nodes => [], delete_missing => 1 } ] ) : () ) ) );
                'stored';
            } // ( blessed($@) && $@->isa('Selecto::Error') ? $@->code : "died: $@" );
        };
        my $lines = sub { join ' ', map { join ':', @$_ } @{ $dbh->selectall_arrayref('SELECT id, qty FROM gpc_lines ORDER BY id') } };
        my $all   = '10:1 11:2 12:3 13:4 14:5';
        my $label = "$name, site_id and a stored org, the host gives $host, association $associated";
        my $own   = $run->( [], 0, [ update => 10, qty => 9 ] );

        # Lines with writes.scope.tenant need a tenant of the engine.
        my $refused = $scoped && $host ne 'a tenant' ? 'missing_tenant_scope' : 'stored';
        like $own, $name eq 'duckdb' && $host ne 'nothing' ? qr/\A(?:$refused|write_capability_missing)\z/ : qr/\A$refused\z/, "$label: the order's own line";
        for my $id ( 11, 13 ) {
            is $run->( [], 0, [ update => $id, qty => 9 ] ), $own, "$label: line $id, of another org, is the order's";
            is $lines->(), $own eq 'stored' ? $all =~ s/$id:\d/$id:9/r : $all, "$label: only line $id is changed";
        }
        for my $id ( 12, 14 ) {
            for my $line ( [ update => $id, qty => 9 ], [ delete => $id ] ) {
                isnt $run->( [], 0, $line ), 'stored', "$label: $line->[0] of line $id is refused";
                is $lines->(), $all, "$label: $line->[0] of line $id leaves the lines";
            }
        }
        isnt $run->( [], 0, [ insert => 20, qty => 9, org => 7, site_id => 8 ] ), 'stored', "$label: a new line of another site is refused";
        is $lines->(), $all, "$label: a new line of another site is not stored";
        is $run->( [], 0, [ insert => 20, qty => 9, org => 8, site_id => 7 ] ), $own, "$label: a new line may name another org";
        is $lines->(), $own eq 'stored' ? "$all 20:9" : $all, "$label: it is stored";
        if ( $own eq 'stored' ) {
            is $run->( [], 0, [ insert => 20, qty => 9, org => 7 ] ), $host eq 'a tenant' ? 'stored' : 'missing_tenant_scope', "$label: a new line that names no site";
            is $dbh->selectrow_array('SELECT max(site_id) FROM gpc_lines WHERE id = 20'), $host eq 'a tenant' ? 7 : undef, "$label: it has the order's";
        }
        my $sync = $run->( [], 1 );
        is $lines->(), $sync eq 'stored' ? '12:3 14:5' : $all, "$label: a full set ($sync)";

        # A rule that reads the stored lines counts lines 10, 11 and 13 only.
        next if $own ne 'stored';
        my @new = ( insert => 20, org => 7, site_id => 7 );
        for my $rule ( [ 'max_items 4', [ max_items => 4 ], qty => 9 ], [ 'unique_by', [ unique_by => [ ['qty'] ] ], qty => 3 ] ) {
            my ( $what, $rules, %set ) = @$rule;
            my $code = $run->( $rules, 0, [ @new, %set ] );
            like $code, $name =~ /\A(?:sqlite|postgresql)\z/ ? qr/\Astored\z/ : qr/\A(?:stored|write_capability_missing|query_rule_not_evaluable|write_returning_missing|required_data_rule_pending)\z/, "$label: $what does not see the other lines";
        }
        isnt $run->( [ max_items => 3 ], 0, [ @new, qty => 9 ] ), 'stored', "$label: max_items 3 sees the order's lines";
        isnt $run->( [ unique_by => [ ['qty'] ] ], 0, [ @new, qty => 1 ] ), 'stored', "$label: unique_by sees the order's line";
    }
    $clear->();
}

my $pairs = sub {
    my ( $above, $below, $root ) = @_;
    my ( $top, $parent, $child ) = map { Selecto::Domain->parse( document( 'gpc_rows', $_ ) ) } $root // $above, $above, $below;
    return eval { join ' ', map { "$_->{key}=$_->{field}" } Selecto::Write::ParentTenant->pairs( $top, $parent, $child ) } // $@->code;
};
is $pairs->( ['org'], ['tenant_id'] ), 'org=tenant_id', 'one column of each';
is $pairs->( ['org'], [qw(org site_id)] ), 'org=org', 'the site is the own column of the lines';
is $pairs->( [qw(org site_id)], [qw(org region)] ), 'org=org', 'one name in both';
is $pairs->( ['org'], [qw(site_id +org)] ), 'org=site_id', 'the org beside a declared site is an ordinary column';
is $pairs->( ['id'], ['account_id'] ), 'id=account_id', 'the own key of the line is no tenant';
is $pairs->( ['org'], [qw(tenant_id site_id)] ), 'invalid_domain', 'one over two';
is $pairs->( ['org'], [qw(tenant_id site_id +org)] ), 'invalid_domain', 'one over two, and the org is stored';
is $pairs->( [qw(tenant_id site_id)], ['org'] ), 'invalid_domain', 'two over one';
is $pairs->( [qw(tenant_id site_id)], [qw(org region)] ), 'invalid_domain', 'two over two';
is $pairs->( ['tenant_id'], ['site_id'], [qw(tenant_id site_id)] ), 'invalid_domain', 'the tenant over the site';
done_testing;
