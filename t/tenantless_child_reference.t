use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP     ();
use Scalar::Util qw(blessed);
use lib 't/lib';
use Selecto;
use Selecto::Domain           ();
use Selecto::Engine           ();
use Selecto::Write            ();
use Selecto::Write::Operation ();
use TestParentType            ();
use RefusedOnLoad             ();

# Orders have a tenant; their lines and the marks of a line have no tenant column. A
# line or mark refers to a vendor: vendor 1 is of tenant 7, vendor 2 of tenant 8. It
# never gets vendor 2, whatever its domain says of the vendors or leaves out.
# Countries are shared by all tenants, and the domain says so.
#
# A memo belongs to a customer or to a vendor by one key, and its type says which.
# Synthetic data only.

my ( $YES, $NO ) = ( JSON::PP::true, JSON::PP::false );
my ( $UNDECLARED, $CONFLICT ) = qw(foreign_key_tenant_scope_undeclared foreign_key_tenant_field_conflict);
my $MISS = 'cardinality_mismatch';

# DuckDB takes no graph and no write from an engine with a tenant.
my @backends = grep { $_ ne 'duckdb' } TestParentType->backends;
plan skip_all => 'no database driver is installed' unless @backends;

# What the child's domain says of the vendors, and the answers for vendors 1 and 2.
# root: the root's domain declares their tenant; beside: another child's does.
my @VARIANTS = (
    [ 'an association, nobody says',         {},                       $UNDECLARED, $UNDECLARED ],
    [ 'an association, the root says',       { root => 1 },            $UNDECLARED, $UNDECLARED ],
    [ 'an association, another child says',  { beside => 1 },          $UNDECLARED, $UNDECLARED ],
    [ 'an association, declared',            { schema => 'tenant_id' }, 'stored',   $MISS ],
    [ 'a key, nobody says',                  { key => {} },            $UNDECLARED, $UNDECLARED ],
    [ 'a key, the root says',                { key => {}, root => 1 }, $UNDECLARED, $UNDECLARED ],
    [ 'a key, another child says',           { key => {}, beside => 1 }, $UNDECLARED, $UNDECLARED ],
    [ 'a key, declared',                     { key => { tenant_field => 'tenant_id' } }, 'stored', $MISS ],
    [ 'a key to a shared table',             { key => { relation => 'tc_countries', tenant_field => $NO } }, 'stored', 'stored' ],
    [ 'a key called shared, the root says',  { key => { tenant_field => $NO }, root => 1 }, $CONFLICT, $CONFLICT ],
    [ 'a key called shared, another child says',     { key => { tenant_field => $NO }, beside => 1 }, $CONFLICT, $CONFLICT ],
    [ 'a key by another name, another child says',   { key => { tenant_field => 'id' }, beside => 1 }, $CONFLICT, $CONFLICT ],
);

# The answers for a vendor of the tenant, one of another tenant and none at all.
my @TYPES = (
    [ 'both tables declared',             {},                'stored', $MISS, $MISS ],
    [ "the vendors' tenant undeclared",   { vendor => undef }, ($UNDECLARED) x 3 ],
    [ 'vendors without conditions',       { plain => 1 },    ($UNDECLARED) x 3 ],
);

sub relation {
    my ( $table, $fields, $tenant, %associations ) = @_;
    return { source_table => $table, primary_key => 'id', ( $tenant ? ( tenant_field => $tenant ) : () ), fields => $fields,
        columns => { map { ( $_ => { type => /\A(?:note|kind|parent_type)\z/ ? 'string' : 'integer' } ) } @$fields },
        associations => \%associations };
}

sub vendors { return relation( 'tc_vendors', [qw(id tenant_id kind)], $_[0] ) }

sub domain {
    my ( $source, $schemas, %writes ) = @_;
    return { schema_version => 1, domain_version => '1', name => $source->{source_table}, source => $source, schemas => $schemas, joins => {},
        writes => { version => 1, operations => { map { ( $_ => { enabled => $YES } ) } qw(insert update) },
            fields => { map { ( $_ => { insertable => $YES, updatable => $_ eq 'id' ? $NO : $YES } ) } @{ $source->{fields} } },
            ( $source->{tenant_field} ? ( scope => { tenant => { field => $source->{tenant_field}, required => $YES } } ) : () ),
            %writes } };
}

sub to_one {
    my ( $target, $key, @conditions ) = @_;
    return { queryable => $target, owner_key => $key, related_key => 'id', cardinality => 'one', ( @conditions ? ( conditions => \@conditions ) : () ) };
}

sub owned {
    my ( $key, $domain ) = @_;
    return { writable => $YES, ownership => 'owned', cardinality => 'many', table => $domain->{source}{source_table}, parent_key => 'id',
        child_key => $key, identity_fields => ['id'], allowed_ops => [qw(insert update)], write => { modes => ['delta'], omission => 'unchanged' },
        domain => $domain };
}

sub referring {
    my ( $table, $parent, %o ) = @_;
    my @fields = ( 'id', $parent, qw(vendor_id note) );
    return domain( relation( $table, \@fields, undef, vendor => to_one( 'vendor', 'vendor_id' ) ), { vendor => vendors( $o{schema} ) } ) unless $o{key};
    return domain( relation( $table, \@fields ), {}, constraints => { foreign_keys => { vendor_id => { source => 'input',
        references => { relation => 'tc_vendors', field => 'id', %{ $o{key} } } } } } );
}

sub orders {
    my ( $deep, %o ) = @_;
    my $lines = $deep
      ? domain( relation( 'tc_lines', [qw(id order_id vendor_id note)] ), {}, relationships => { marks => owned( 'line_id', referring( 'tc_marks', 'line_id', %o ) ) } )
      : referring( 'tc_lines', 'order_id', %o );
    my $notes = domain( relation( 'tc_notes', [qw(id order_id note)] ), { vendor => vendors('tenant_id') } );
    return domain( relation( 'tc_orders', [qw(id tenant_id note)], 'tenant_id' ), $o{root} ? { vendor => vendors('tenant_id') } : {},
        relationships => { lines => owned( 'order_id', $lines ), $o{beside} ? ( notes => owned( 'order_id', $notes ) ) : () } );
}

sub memos {
    my (%o) = @_;
    my $condition = { left => 'parent_type', op => 'eq', right => 'kind' };
    return domain( relation( 'tc_memos', [qw(id tenant_id parent_id parent_type)], 'tenant_id',
            customer => to_one( 'customer', 'parent_id', $condition ), vendor => to_one( 'vendor', 'parent_id', $o{plain} ? () : $condition ) ),
        { customer => relation( 'tc_customers', [qw(id tenant_id kind)], 'tenant_id' ), vendor => vendors( exists $o{vendor} ? $o{vendor} : 'tenant_id' ) } );
}

my %COLUMNS = (
    tc_vendors   => 'tenant_id integer, kind varchar(20)',
    tc_customers => 'tenant_id integer, kind varchar(20)',
    tc_countries => 'kind varchar(20)',
    tc_orders    => 'tenant_id integer, note varchar(20)',
    tc_notes     => 'order_id integer, note varchar(20)',
    tc_lines     => 'order_id integer, vendor_id integer, note varchar(20)',
    tc_marks     => 'line_id integer, vendor_id integer, note varchar(20)',
    tc_memos     => 'tenant_id integer, parent_id integer, parent_type varchar(20)',
);
my %ROWS = (
    tc_vendors   => "(1, 7, 'vendor'), (2, 8, 'vendor')",
    tc_customers => "(1, 7, 'customer'), (2, 7, 'customer'), (3, 7, 'customer')",
    tc_countries => "(1, 'a'), (2, 'b')",
    tc_orders    => "(1, 7, 'o')",
    tc_lines     => "(1, 1, NULL, 'l')",
    tc_marks     => "(1, 1, NULL, 'm')",
    tc_memos     => "(1, 7, 1, 'customer'), (2, 7, 2, 'customer'), (3, 7, 3, 'customer')",
);

for my $kind (@backends) {
    my $dbh     = TestParentType::connection($kind);
    my $adapter = Selecto->adapter( $kind => dbh => $dbh );
    for my $table ( sort keys %COLUMNS ) {
        $dbh->do("DROP TABLE IF EXISTS $table");
        $dbh->do("CREATE TABLE $table (id integer PRIMARY KEY, $COLUMNS{$table})");
    }

    # The answer to an update of row $id, on fresh rows: "stored" or the code. Without
    # $tenant the host gives none, to a domain that does not ask for one.
    my $update = sub {
        my ( $contract, $id, $set, $tenant ) = ( @_, 7 );
        for my $table ( sort keys %ROWS ) {
            $dbh->do("DELETE FROM $table");
            $dbh->do("INSERT INTO $table VALUES $ROWS{$table}");
        }
        delete $contract->{writes}{scope} unless $tenant;
        my $engine = Selecto::Engine->new( domain => RefusedOnLoad::any($contract), adapter => $adapter );
        $engine = $engine->with_tenant($tenant) if $tenant;
        return 'stored' if eval {
            my $command = Selecto::Write::Operation->new( $engine->domain->as_contract )->update($set)->filter( [ id => $id ] )
              ->expected_cardinality( [ exactly => 1 ] )->compile( context => $engine->write_context, storage_backend => $adapter->name )->{command};
            $command->isa('Selecto::Write::Graph') ? $engine->execute_graph($command) : $engine->execute_write($command);
            1;
        };
        my $error = $@;
        return "died: $error" unless blessed($error) && $error->isa('Selecto::Error');
        return $error->code eq 'invalid_domain' ? $error->details->{code} : $error->code;
    };

    for my $variant (@VARIANTS) {
        my ( $name, $o, @expected ) = @$variant;
        for my $deep ( 0, 1 ) {
            for my $operation (qw(create update)) {
                for my $vendor ( 1, 2 ) {
                    my $change = { $operation => [ { id => $operation eq 'create' ? 2 : 1, vendor_id => $vendor } ] };
                    my $label  = "$kind: $name, " . ( $deep ? 'a mark' : 'a line' ) . ", $operation of vendor $vendor";
                    my $set = { note => 'x', lines => $deep ? { update => [ { id => 1, note => 'x', marks => $change } ] } : $change };

                    # A key that names a tenant column needs a tenant before anything else.
                    my $alone = ref( $o->{key} ) && ( $o->{key}{tenant_field} // $NO ) ? 'missing_tenant_scope' : $expected[1];
                    is $update->( orders( $deep, %$o ), 1, $set, 0 ), $alone, "$label, by a host without a tenant" if $expected[1] !~ /\A(?:stored|$MISS)\z/;
                    is $update->( orders( $deep, %$o ), 1, $set ), $expected[ $vendor - 1 ], $label;
                    is_deeply $dbh->selectcol_arrayref( 'SELECT vendor_id FROM tc_lines WHERE vendor_id IS NOT NULL'
                          . ' UNION ALL SELECT vendor_id FROM tc_marks WHERE vendor_id IS NOT NULL' ),
                      $expected[ $vendor - 1 ] eq 'stored' ? [$vendor] : [], '(what is stored)';
                }
            }
        }
    }
    for my $type (@TYPES) {
        my ( $name, $o, @expected ) = @$type;
        for my $memo ( 1 .. 3 ) {
            is $update->( memos(%$o), $memo, { parent_type => 'vendor' }, 0 ), $expected[0], "$kind: a new type, $name, memo $memo, by a host without a tenant"
              if $expected[0] ne 'stored';
            is $update->( memos(%$o), $memo, { parent_type => 'vendor' } ), $expected[ $memo - 1 ], "$kind: a new type, $name, memo $memo";
            is_deeply $dbh->selectcol_arrayref(q{SELECT id FROM tc_memos WHERE parent_type = 'vendor'}),
              $expected[ $memo - 1 ] eq 'stored' ? [$memo] : [], '(what is stored)';
        }
    }
    $dbh->do("DROP TABLE $_") for sort keys %COLUMNS;
}

done_testing;
