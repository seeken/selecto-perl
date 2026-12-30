use 5.034;
use strict;
use warnings;
use Test::More;
use FindBin      ();
use lib "$FindBin::Bin/lib";
use JSON::PP     ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Domain     ();
use Selecto::Engine     ();
use Selecto::Expression ();
use Selecto::Query      ();
use Selecto::Write      ();
use TestDatabases       ();

# Tenants whose names the collation of the column takes for one are different tenants, in
# every part of a statement that a tenant limits. The cases are the same in every runtime.
my $E   = 'Selecto::Expression';
my $yes = JSON::PP::true;
my $cases = do {
    open my $file, '<:raw', "$FindBin::Bin/fixtures/tenant_bytes_cases.json" or die $!;
    local $/;
    JSON::PP->new->utf8->decode(<$file>);
};

sub table {
    my ( $declared, $name, %more ) = @_;
    my %type = ( id => 'integer', tenant_id => $declared, %more );
    return {
        source_table => $name,
        primary_key => 'id',
        rows => { tenant => 'tenant_id' },
        field_order => [ sort keys %type ],
        columns => {
            map {
                ( $_ => {
                    type => $type{$_},
                    ( $_ eq 'id' ? ( write => ['insert'] )
                      : $_ eq 'tenant_id' ? ()
                      : ( write => [qw(insert update)] ) ),
                } )
            } keys %type,
        },
    };
}

sub writes_of {
    return (
        insert => {},
        upsert => { conflict_targets => [ [qw(tenant_id code)] ] },
        update => { bulk => $yes, expected_cardinality => 'many' },
        delete => { bulk => $yes, expected_cardinality => 'many' },
    );
}

sub orders {
    my ( $declared, $all ) = @_;
    my $lines  = table( $declared, 'tb_lines',  order_id    => 'integer', qty  => 'integer' );
    delete $lines->{columns}{order_id}{write};
    my $source = table( $declared, 'tb_orders', customer_id => 'integer', code => 'string', qty => 'integer' );
    $source->{associations} = {
        customer => { to => 'customers', on => { customer_id => 'id' }, join => 'left', cardinality => 'one' },
        lines    => {
            to => 'lines', on => { id => 'order_id' }, join => 'left', cardinality => 'many',
            owned => $yes, write => [qw(insert update delete)], left_out => 'delete',
        },
    };
    return Selecto::Domain->parse( {
        schema_version => 3,
        name => 'orders',
        source => $source,
        schemas => {
            customers => table( $declared, 'tb_customers', name => 'string' ),
            lines => $lines,
        },
        $all ? ( tenants => 'all' ) : ( writes => { writes_of() } ),
    } );
}

# The hosts that limit a statement to tenant "a", by the kind of limit, and by @more.
sub engines {
    my ( $domain, $adapter, $t, @more ) = @_;

    # A limit that names no tenant holds in a report over all of them, which writes nothing.
    my %report = ( %{ $domain->as_document }, tenants => 'all' );
    delete $report{writes};
    my $report = Selecto::Domain->parse( \%report );
    my $on = sub { my ( $domain, $limit ) = @_;
        Selecto::Engine->new( domain => $domain->with_required_predicate( $E->all( $limit, @more ) ), adapter => $adapter ) };
    my $required = sub { $on->( $domain, @_ ) };
    my $open     = sub { ( $on->( $report, @_ ), $on->( $domain, @_ ) ) };
    $domain = $domain->with_required_predicate(@more) if @more;
    return (
        [ "the engine's tenant", Selecto::Engine->new( domain => $domain, adapter => $adapter, scope => { tenant => $t->{a} } ) ],
        [ 'a required tenant',   $required->( $E->eq( tenant_id => $t->{a} ) ) ],
        [ 'a required list',     $required->( $E->in( tenant_id => [ $t->{a}, 'b' ] ) ) ],
        [ 'none of the others',  $open->( $E->not( $E->in( tenant_id => [ @$t{qw(b c)} ] ) ) ) ],
        [ 'not one, not the other', $open->( $E->all( $E->ne( tenant_id => $t->{b} ), $E->not( $E->eq( tenant_id => $t->{c} ) ) ) ) ],
    );
}

my %READS = (
    'orders'                         => sub { $_[0]->select('id') },
    'order of its own id'            => sub { $_[0]->select('id')->where( $E->eq( id => 1 ) ) },
    'order 2'                        => sub { $_[0]->select('id')->where( $E->eq( id => 2 ) ) },
    'count'                          => sub { $_[0]->select( $E->count->as('n') ) },
    'customer of each order'         => sub { $_[0]->select( 'id', 'customer.name' ) },
    'orders with a customer'         => sub { $_[0]->select('id')->where( $E->exists( 'customer', $E->ne( name => '' ) ) ) },
    'orders whose customer is upper' => sub { $_[0]->select('id')->where( $E->exists( 'customer', $E->eq( name => 'upper' ) ) ) },
    'orders without a customer'      => sub { $_[0]->select('id')->where( $E->not( $E->exists('customer') ) ) },
    'lines of order 1' => sub {
        $_[0]->select( $E->related_rows( 'lines', ['id'] )->as('lines') )->where( $E->eq( id => 1 ) );
    },
    'customers of the orders' => sub { $_[0]->where( $E->gt( id => 0 ) )->retarget('customer')->select('id') },
);

# The rows of an answer: the value of a row of one, and the ids of a collection.
sub values_of {
    my ($rows) = @_;
    my $json = JSON::PP->new->canonical->allow_nonref;
    my $plain;
    $plain = sub { ref $_[0] eq 'ARRAY' ? [ map { $plain->($_) } @{ $_[0] } ] : !defined $_[0] ? undef : $_[0] =~ /\A\d+\z/ ? 0 + $_[0] : $_[0] };
    return [ sort map { $json->encode( $plain->($_) ) } map {
        my $row = $_;
        my $of  = ref $row eq 'HASH' ? $row : undef;
        my @cells = $of ? map { $of->{$_} } sort { $a eq 'id' ? -1 : $b eq 'id' ? 1 : $a cmp $b } keys %$of : @$row;
        my $only = $cells[0];
        $only = $json->utf8(0)->decode($only) if @cells == 1 && defined $only && !ref $only && $only =~ /\A\[/;
        @cells > 1 ? \@cells : ref $only eq 'ARRAY' ? map { ref $_ eq 'HASH' ? $_->{id} : ref $_ eq 'ARRAY' ? $_->[0] : $_ } @$only : $only;
    } @$rows ];
}

my $BEFORE = '20:1:1 1:1:11 4:4:12 5:5:13';

sub command {
    my ( $table, $operation, $predicate, $set, $many ) = @_;
    return Selecto::Write::Command->new(
        operation => $operation, relation => $table, predicate => $predicate, expected_count => $many ? undef : 1,
        assignments => $operation eq 'update' ? $set // { qty => 9 } : {} );
}

# What the tenant's rows are afterwards: $BEFORE is a refusal, and undef leaves it open.
sub writes {
    my ($tenant) = @_;
    my $flat   = sub { my @of = @_; return sub { $_[0]->execute_write( command(@of) ) } };
    my $nested = sub {
        my ( $sync, @lines ) = @_;
        return sub {
            my $n = 0;
            $_[0]->execute_graph( Selecto::Write::Graph->new(
                nodes => [ { id => 'order', command => command( 'tb_orders', 'update', $E->eq( id => 1 ), { qty => 1 } ) },
                    map { { id => 'line' . $n++, command => $_, bindings => [ { from => 'order', key => 'id', field => 'order_id' } ] } } @lines ],
                $sync ? ( owned_sets => [ { parent => 'order', relationship => 'lines', nodes => [], delete_missing => 1 } ] ) : () ) );
        };
    };
    my $any = $E->gt( id => 0 );
    my $of  = sub { $E->eq( id => $_[0] ) };
    return (
        [ 'an update of all', $flat->( 'tb_orders', 'update', $any, undef, 1 ), '20:1:1 1:9:11 4:9:12 5:9:13' ],
        # Domain v3 (below_of_other_tenant): order 1 holds another tenant's owned line, so deleting it is refused.
        [ 'a delete of all',  $flat->( 'tb_orders', 'delete', $any, undef, 1 ), $BEFORE ],
        [ 'an update of another',    $flat->( 'tb_orders', 'update', $of->(2) ), $BEFORE ],
        [ 'a delete of another',     $flat->( 'tb_orders', 'delete', $of->(3) ), $BEFORE ],
        [ 'the customer of another', $flat->( 'tb_orders', 'update', $of->(1), { customer_id => 12 } ), $BEFORE ],
        [ 'the customer of a third', $flat->( 'tb_orders', 'update', $of->(1), { customer_id => 13 } ), $BEFORE ],
        [ 'a save with the code of another', sub {
            $_[0]->execute_write( Selecto::Write::Command->new( operation => 'upsert', relation => 'tb_orders',
                assignments => { id => 9, tenant_id => $tenant, code => 'y', customer_id => 11, qty => 9 },
                metadata    => { conflict_target => [qw(tenant_id code)], upsert_update_fields => ['qty'] } ) );
        } ],
        [ 'an own line',                 $nested->( 0, command( 'tb_lines', 'update', $of->(20) ) ) ],
        [ 'a line of another',           $nested->( 0, command( 'tb_lines', 'update', $of->(21) ) ), $BEFORE ],
        [ 'a line of another is deleted', $nested->( 0, command( 'tb_lines', 'delete', $of->(22) ) ), $BEFORE ],
        [ 'two lines, one of another',   $nested->( 0, map { command( 'tb_lines', 'update', $of->($_) ) } 20, 21 ), $BEFORE ],
        [ 'a full set of no lines',      $nested->(1) ],
    );
}

for my $kind ( TestDatabases::names() ) {
    subtest $kind => sub {
        my $dbh     = TestDatabases::connect_to($kind);
        my $adapter = Selecto->adapter( $kind => ( dbh => $dbh ) );

        # The writes only on PostgreSQL, where a read follows the collation.
        my $reads = $kind ne 'postgresql';
        my $fill    = sub {
            my ( $type, $tenants ) = @_;
            for my $sql ( @{ $cases->{drop} }, @{ $cases->{tables} } ) {
                my $text = $sql =~ s/\{tenant\}/$type/gr;
                $text =~ s/\{$_\}/'$tenants->{$_}'/g for keys %$tenants;
                $dbh->do($text);
            }
            $dbh->do('CREATE UNIQUE INDEX tb_code ON tb_orders (tenant_id, code)');
        };
        my $stored = sub {
            my ( @own, @others );
            for ( [ tb_lines => 'order_id' ], [ tb_orders => 'customer_id' ] ) {
                for my $row ( @{ $dbh->selectall_arrayref("SELECT id, qty, $_->[1] FROM $_->[0] ORDER BY id") } ) {
                    push @{ $row->[0] =~ /\A(?:2|3|6|21|22)\z/ ? \@others : \@own }, join ':', @$row;
                }
            }
            return ( "@own", "@others" );
        };
        for my $column ( @{ $cases->{columns}{$kind} } ) {
            my $tenants = $column->{tenants} // $cases->{tenants};
            $dbh->do($_) for @{ $cases->{drop} }, @{ $column->{setup} // [] };
            $fill->( $column->{type}, $tenants );

            # Whether PostgreSQL finds the tenant of order 1 equal to another. What it finds
            # equal to a tenant that is left out is left out with it.
            my $folds = $kind eq 'postgresql' && $dbh->selectrow_array(
                'SELECT 1 FROM tb_orders WHERE id = 1 AND (tenant_id = ? OR tenant_id = ?)', undef, @$tenants{qw(b c)} );
            for my $declared (qw(string)) {
                for my $case ( engines( orders($declared), $adapter, $tenants ) ) {
                    my ( $limit, $engine, $writer ) = @$case;
                    $writer //= $engine;
                    my @wrong;
                    $fill->( $column->{type}, $tenants );

                    # Such a limit names no tenant that other rows could have.
                    my $open = $limit =~ /\Ano/;
                    if ( $open && $folds ) {
                        my $rows   = $reads ? $engine->all( Selecto::Query->new->select('id') )->{rows} : [];
                        my @before = $stored->();
                        eval { $writer->execute_write( command( 'tb_orders', 'delete', $E->gt( id => 0 ), undef, 1 ) ) };
                        is_deeply [ $rows, $stored->() ], [ [], @before ], "$column->{name}, declared $declared, limited by $limit: nothing";
                        next;
                    }
                    for my $name ( $reads ? sort keys %READS : () ) {
                        my $rows = eval { $engine->all( $READS{$name}->( Selecto::Query->new ) )->{rows} };
                        my $error = $@;
                        if ( !$rows ) {
                            next if $open && $name eq 'customers of the orders';

                            # DuckDB refuses to compare a tenant in a column that holds no text.
                            next if $kind eq 'duckdb' && $column->{name} =~ /\Aenum/ && blessed($error) && $error->isa('Selecto::Error');
                            push @wrong, "$name: $error";
                            next;
                        }
                        my $json  = JSON::PP->new->canonical->allow_nonref;
                        my $found = join ' ', @{ values_of($rows) };
                        my $right = join ' ', sort map { $json->encode($_) } @{ $cases->{reads}{$name} };
                        push @wrong, "$name: $found, right: $right" if $found ne $right;
                    }
                    # Another tenant's customer does not count below a NOT of the host either.
                    if ($reads) {
                        my ($without) = grep { $_->[0] eq $limit }
                          engines( orders($declared), $adapter, $tenants, $E->not( $E->exists('customer') ) );
                        my $rows  = eval { $without->[1]->all( Selecto::Query->new->select('id') )->{rows} };
                        my $found = $rows ? join( ' ', @{ values_of($rows) } ) : "$@";
                        push @wrong, "the host leaves out orders with a customer: $found"
                          if $found ne '4 5' && !( !$rows && $kind eq 'duckdb' && $column->{name} =~ /\Aenum/ );
                    }
                    for my $write ( writes( $tenants->{a} ) ) {
                        my ( $name, $run, $want ) = @$write;
                        $fill->( $column->{type}, $tenants );
                        my ( undef, $theirs ) = $stored->();
                        my $error = eval { $run->($writer); 1 } ? undef : "$@";
                        my ( $now, $others ) = $stored->();
                        my $said = "$name: " . ( $error // 'done' );
                        push @wrong, "$said, the others' rows are $others" if $others ne $theirs;
                        next unless defined $want;
                        push @wrong, "$said, no refusal" if $want eq $BEFORE && !defined $error;

                        # In Domain v3, tenanted writes always require trusted engine scope;
                        # predicate-only engines are read-only for tenanted tables.
                        my $read_only_pred = $limit ne "the engine's tenant";
                        my $right = ( $open || $read_only_pred || $kind eq 'duckdb' ) && defined $error ? $BEFORE : $want;
                        push @wrong, "$said, the rows are $now" if $now ne $right;
                    }
                    ok !@wrong, "$column->{name}, declared $declared, limited by $limit" or diag join "\n", @wrong;
                }
            }

            # A limit of the host admits neither a row that only the collation finds equal, nor
            # under a negation one that it finds equal.
            if ( $kind eq 'postgresql' ) {
                $fill->( $column->{type}, $tenants );
                my $own = $tenants->{a};
                my $ids = sub {
                    my ($where) = @_;
                    return $dbh->selectcol_arrayref( "SELECT id FROM tb_orders WHERE $where ORDER BY id", undef, ($own) x ( $where =~ tr/?// ) );
                };
                my $is     = $E->eq( tenant_id => $own );
                my $in     = $E->in( tenant_id => [ $own, $own ] );
                my $not    = $ids->('NOT (tenant_id = ?)');
                my @limits = (
                    [ 'eq',           $is, [ 1, 4, 5 ] ],
                    [ 'in',           $in, [ 1, 4, 5 ] ],
                    [ 'not not eq',   $E->not( $E->not($is) ), [ 1, 4, 5 ] ],
                    [ 'ne',           $E->ne( tenant_id => $own ), $not ],
                    [ 'not eq',       $E->not($is), $not ],
                    [ 'not in',       $E->not($in), $not ],
                    [ 'not (eq and)', $E->not( $E->all( $is, $E->gt( id => 1 ) ) ), $ids->('NOT (tenant_id = ? AND id > 1)') ],
                    [ 'not (in or)',  $E->not( $E->any( $in, $E->eq( id => 2 ) ) ), $ids->('NOT (tenant_id = ? OR id = 2)') ],
                    [ 'not (ne and)', $E->not( $E->all( $E->ne( tenant_id => $own ), $E->gt( id => 0 ) ) ), [ 1, 4, 5 ] ],
                );
                my @related = (
                    [ 'exists eq',     $E->exists( 'customer', $is ), [ 1, 6 ] ],
                    [ 'not exists eq', $E->not( $E->exists( 'customer', $is ) ),
                        $ids->('NOT EXISTS (SELECT 1 FROM tb_customers c WHERE c.id = customer_id AND c.tenant_id = ?)') ],
                    [ 'not exists ne', $E->not( $E->exists( 'customer', $E->ne( tenant_id => $own ) ) ), [ 1, 6 ] ],
                );
                for my $declared (qw(string)) {
                    for my $tenant ( 0, 1 ) {
                        my $orders = table( $declared, 'tb_orders', customer_id => 'integer', qty => 'integer' );
                        my $customers = table( $declared, 'tb_customers' );
                        if ( !$tenant ) {
                            $_->{rows} = 'shared' for $orders, $customers;
                            $orders->{associations} = {
                                customer => { to => 'customers', on => { customer_id => 'id' }, join => 'left', cardinality => 'one' } };
                        }
                        my $domain = Selecto::Domain->parse( {
                            schema_version => 3,
                            name => 'orders',
                            source => $orders,
                            ( !$tenant ? ( schemas => { customers => $customers } ) : () ),
                            writes => { update => { bulk => $yes, expected_cardinality => 'many' } },
                        } );
                        for my $case ( @limits, $tenant ? () : @related ) {
                            my ( $label, $limit, $want ) = @$case;
                            my $name = "$column->{name}, declared $declared, " . ( $tenant ? 'a tenant' : 'text' ) . ", $label";
                            $dbh->do('UPDATE tb_orders SET qty = 1');
                            my $engine = Selecto::Engine->new( adapter => $adapter, domain => $domain->with_required_predicate($limit) );
                            my $done = eval { $engine->execute_write( command( 'tb_orders', 'update', $E->gt( id => 0 ), undef, 1 ) ); 1 };

                            # A write takes no limit over related rows. In Domain v3, a tenanted table
                            # without trusted engine tenant scope is read-only for writes.
                            my $changed = ( $tenant || $label =~ /exists/ ) ? [] : $want;
                            is_deeply $dbh->selectcol_arrayref('SELECT id FROM tb_orders WHERE qty = 9 ORDER BY id'), $changed, "$name: update"
                              or diag $@;
                        }
                    }
                }
            }

            # A NULL in a list equals nothing: it does not let in what the list finds
            # under the collation only. Such a list may be refused.
            for my $limit ( @{ $cases->{lists}{limits} } ) {
                next if $kind eq 'duckdb' && $column->{name} =~ /\Aenum/;
                $fill->( $column->{type}, $tenants );
                my @values = map { defined $_ ? $tenants->{ s/[{}]//gr } : undef } @{ $limit->{in} };
                my $list   = $E->in( tenant_id => \@values );
                my ( $engine, $writer ) = map { Selecto::Engine->new( adapter => $adapter,
                    domain => orders( 'string', $_ )->with_required_predicate( $limit->{not} ? $E->not($list) : $list ) ) } $limit->{not}, 0;
                my $may    = grep { !defined } @values;
                my $want   = $limit->{not} && $folds ? [] : $limit->{rows};
                my $name   = "$column->{name}, $limit->{name}";
                my $rows   = $reads && eval { $engine->all( Selecto::Query->new->select('id') )->{rows} };
                if ( !$reads ) { }
                elsif ($rows) { is_deeply values_of($rows), [ sort @$want ], $name }
                else       { ok $may, "$name: refused" or diag $@ }
                my $done = eval { $writer->execute_write( command( 'tb_orders', 'update', $E->gt( id => 0 ), undef, 1 ) ); 1 };
                my $error = $@;
                is_deeply $dbh->selectcol_arrayref('SELECT id FROM tb_orders WHERE qty = 9 ORDER BY id'), [], "$name: predicate-only tenanted update refuses"
                  or diag $error;
                ok !$done, "$name: the update requires engine tenant scope";
            }
            $dbh->do($_) for @{ $cases->{drop} }, @{ $column->{reset} // [] };
        }

        if ( my $type = $cases->{uuid}{types}{$kind} ) {
            my $other = '0b1c2d3e-0000-4000-8000-00000000000b';
            $fill->( $type, { a => $cases->{uuid}{stored}, b => $other, c => $other } );
            for my $declared (qw(string uuid)) {
                for my $given ( @{ $cases->{uuid}{given} } ) {
                    for my $case ( ( engines( orders($declared), $adapter, { a => $given, b => $other, c => $other } ) )[ 0, 1 ] ) {
                        my $rows = eval { $case->[1]->all( Selecto::Query->new->select('id') )->{rows} };
                        my $name = "a uuid declared $declared is one tenant, $given, limited by $case->[0]";
                        if ( $kind eq 'duckdb' && !$rows ) { ok blessed($@) && $@->isa('Selecto::Error'), "$name: refused"; next }
                        is_deeply values_of( $rows // [] ), [qw(1 4 5)], $name or diag $@;
                    }
                }
            }
            $dbh->do($_) for @{ $cases->{drop} };
        }
    };
}
done_testing;
