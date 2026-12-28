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

# Orders have a tenant; their owned lines and the marks of a line have no tenant
# column (rows => 'owned'). A line or mark refers to a vendor: vendor 1 is of
# tenant 7, vendor 2 of tenant 8. It never gets vendor 2, whether declared by
# association or refers_to. Countries are shared by all tenants.
#
# A memo belongs to a customer or to a vendor by one key, and its type says which.
# Synthetic data only.

my $YES  = JSON::PP::true;
my $MISS = 'cardinality_mismatch';

# DuckDB takes no graph and no write from an engine with a tenant.
my @backends = grep { $_ ne 'duckdb' } TestParentType->backends;
plan skip_all => 'no database driver is installed' unless @backends;

my @VARIANTS = (
    [ 'an association, declared', { mode => 'assoc',  target => 'vendor'  }, 'stored', $MISS ],
    [ 'a key, declared',          { mode => 'refers', target => 'vendor'  }, 'stored', $MISS ],
    [ 'a key to a shared table',  { mode => 'refers', target => 'country' }, 'stored', 'stored' ],
);

sub relation {
    my ( $table, $fields, $rows, %opts ) = @_;
    my $owner_col = delete $opts{owner_col};
    my $tcol      = ref($rows) eq 'HASH' ? $rows->{tenant} : undef;
    my $refers    = delete $opts{refers_to} // {};
    my %cols;
    for my $f (@$fields) {
        my %col = ( type => ( $f =~ /\A(?:note|kind|parent_type)\z/ ? 'string' : 'integer' ) );
        if ( defined($tcol) && $f eq $tcol ) {
            # scope col: no write
        }
        elsif ( defined($owner_col) && $f eq $owner_col ) {
            # owner key: no write
        }
        elsif ( $f eq 'id' ) {
            $col{write} = ['insert'];
        }
        else {
            $col{write} = [ 'insert', 'update' ];
        }
        $col{refers_to} = $refers->{$f} if exists $refers->{$f};
        $cols{$f} = \%col;
    }
    return {
        source_table => $table,
        primary_key  => 'id',
        ( defined($rows) ? ( rows => $rows ) : () ),
        field_order  => $fields,
        columns      => \%cols,
        %opts,
    };
}

sub orders {
    my ( $deep, %o ) = @_;
    my $mode   = $o{mode}   // 'assoc';
    my $target = $o{target} // 'vendor';
    my $schemas = {
        vendor  => relation( 'tc_vendors',   [qw(id tenant_id kind)], { tenant => 'tenant_id' } ),
        country => relation( 'tc_countries', [qw(id kind)],           'shared' ),
    };
    my %ref_opts = $mode eq 'refers'
      ? ( refers_to => { vendor_id => $target } )
      : ( associations => { vendor => { to => $target, on => { vendor_id => 'id' }, join => 'left', cardinality => 'one' } } );
    if ($deep) {
        $schemas->{marks} = relation( 'tc_marks', [qw(id line_id vendor_id note)], 'owned', owner_col => 'line_id', %ref_opts );
        $schemas->{lines} = relation(
            'tc_lines', [qw(id order_id vendor_id note)], 'owned', owner_col => 'order_id',
            associations => {
                marks => {
                    to          => 'marks',
                    on          => { id => 'line_id' },
                    join        => 'left',
                    cardinality => 'many',
                    owned       => $YES,
                    write       => [qw(insert update)],
                    identity    => ['id'],
                },
            },
        );
    }
    else {
        $schemas->{lines} = relation( 'tc_lines', [qw(id order_id vendor_id note)], 'owned', owner_col => 'order_id', %ref_opts );
    }
    return {
        schema_version => 3,
        domain_version => '1',
        name           => 'tc_orders',
        source         => relation(
            'tc_orders', [qw(id tenant_id note)], { tenant => 'tenant_id' },
            associations => {
                lines => {
                    to          => 'lines',
                    on          => { id => 'order_id' },
                    join        => 'left',
                    cardinality => 'many',
                    owned       => $YES,
                    write       => [qw(insert update)],
                    identity    => ['id'],
                },
            },
        ),
        schemas => $schemas,
        writes  => {
            insert => { returning => ['id'] },
            update => { returning => ['id'] },
        },
    };
}

sub memos {
    my $cond = [ [ 'eq', 'kind', [ 'this', 'parent_type' ] ] ];
    return {
        schema_version => 3,
        domain_version => '1',
        name           => 'tc_memos',
        source         => relation(
            'tc_memos', [qw(id tenant_id parent_id parent_type)], { tenant => 'tenant_id' },
            associations => {
                customer => { to => 'customer', on => { parent_id => 'id' }, join => 'left', cardinality => 'one', where => $cond },
                vendor   => { to => 'vendor',   on => { parent_id => 'id' }, join => 'left', cardinality => 'one', where => $cond },
            },
        ),
        schemas => {
            customer => relation( 'tc_customers', [qw(id tenant_id kind)], { tenant => 'tenant_id' } ),
            vendor   => relation( 'tc_vendors',   [qw(id tenant_id kind)], { tenant => 'tenant_id' } ),
        },
        writes => {
            insert => {},
            update => {},
        },
    };
}

# Static Domain v3 checks that replace v1/v2 undeclared/conflict runtime checks.
subtest 'Domain v3 load-time tenancy checks' => sub {
    my $undeclared = orders( 0, mode => 'assoc', target => 'vendor' );
    delete $undeclared->{schemas}{vendor}{rows};
    eval { Selecto::Domain->parse($undeclared) };
    my $err = $@;
    is( blessed($err) ? $err->code : "died: $err", 'invalid_domain', 'undeclared vendor rows refused on load' );
    is( blessed($err) ? $err->details->{reason} : '', 'rows_undeclared', 'refusal reason is rows_undeclared' );

    my $conflict = orders( 0, mode => 'assoc', target => 'vendor' );
    $conflict->{schemas}{vendor_shared} = relation( 'tc_vendors', [qw(id tenant_id kind)], 'shared' );
    eval { Selecto::Domain->parse($conflict) };
    $err = $@;
    is( blessed($err) ? $err->code : "died: $err", 'invalid_domain', 'conflicting rows for tc_vendors refused on load' );
    is( blessed($err) ? $err->details->{reason} : '', 'rows_disagree', 'refusal reason is rows_disagree' );
};

my %COLUMNS = (
    tc_vendors   => 'tenant_id integer, kind varchar(20)',
    tc_customers => 'tenant_id integer, kind varchar(20)',
    tc_countries => 'kind varchar(20)',
    tc_orders    => 'tenant_id integer, note varchar(20)',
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

    my $update = sub {
        my ( $contract, $id, $set, $tenant ) = ( @_, 7 );
        for my $table ( sort keys %ROWS ) {
            $dbh->do("DELETE FROM $table");
            $dbh->do("INSERT INTO $table VALUES $ROWS{$table}");
        }
        my $domain = Selecto::Domain->parse($contract);
        my $engine = Selecto::Engine->new( domain => $domain, adapter => $adapter );
        $engine = $engine->with_tenant($tenant) if $tenant;
        return 'stored' if eval {
            my $command = Selecto::Write::Operation->new( $domain->as_document )->update($set)->filter( [ id => $id ] )
              ->expected_cardinality( [ exactly => 1 ] )->compile( context => $engine->write_context, storage_backend => $adapter->name )->{command};
            $command->isa('Selecto::Write::Graph') ? $engine->execute_graph($command) : $engine->execute_write($command);
            1;
        };
        my $error = $@;
        return "died: $error" unless blessed($error) && $error->isa('Selecto::Error');
        return $error->code eq 'invalid_domain' ? ( $error->details->{reason} // $error->details->{code} // $error->code ) : $error->code;
    };

    for my $variant (@VARIANTS) {
        my ( $name, $o, @expected ) = @$variant;
        for my $deep ( 0, 1 ) {
            for my $operation (qw(create update)) {
                for my $vendor ( 1, 2 ) {
                    my $change = { $operation => [ { id => $operation eq 'create' ? 2 : 1, vendor_id => $vendor } ] };
                    my $label  = "$kind: $name, " . ( $deep ? 'a mark' : 'a line' ) . ", $operation of vendor $vendor";
                    my $set = { note => 'x', lines => $deep ? { update => [ { id => 1, note => 'x', marks => $change } ] } : $change };
                    is $update->( orders( $deep, %$o ), 1, $set ), $expected[ $vendor - 1 ], $label;
                    is_deeply $dbh->selectcol_arrayref( 'SELECT vendor_id FROM tc_lines WHERE vendor_id IS NOT NULL'
                          . ' UNION ALL SELECT vendor_id FROM tc_marks WHERE vendor_id IS NOT NULL' ),
                      $expected[ $vendor - 1 ] eq 'stored' ? [$vendor] : [], '(what is stored)';
                }
            }
        }
    }
    for my $memo ( 1 .. 3 ) {
        my @expected = ( 'stored', $MISS, $MISS );
        is $update->( memos(), $memo, { parent_type => 'vendor' } ), $expected[ $memo - 1 ], "$kind: polymorphic memo $memo";
        is_deeply $dbh->selectcol_arrayref(q{SELECT id FROM tc_memos WHERE parent_type = 'vendor'}),
          $expected[ $memo - 1 ] eq 'stored' ? [$memo] : [], '(what is stored)';
    }
    $dbh->do("DROP TABLE $_") for sort keys %COLUMNS;
}

done_testing;
