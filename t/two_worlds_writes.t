use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP     ();
use Scalar::Util qw(blessed);
use lib 't/lib';
use InstantOracle ();
use TwoWorlds     ();
use Selecto;
use Selecto::API::EngineHandler ();
use Selecto::Engine             ();
use Selecto::Expression         ();
use Selecto::Write              ();
use Selecto::Write::Multi       ();
use Selecto::Write::Operation   ();

# One random write of tenant 7 runs on databases that differ only in the rows of
# other tenants. The answer and the rows of tenant 7 afterwards have to be the same
# in all of them, and the rows of the others stay as they were. This is
# t/two_worlds.t for writes.
#
# In "tenants that number their own rows" the keys of two tenants overlap and the
# tenant is a part of every key. Where a key counts for all tenants, the database
# itself refuses a key that another tenant has: such inserts are not asked.
#
# SELECTO_TWO_WORLDS_CASES runs more writes in each scenario, _SEED others, and
# _SCENARIO those whose name matches.

my $E    = 'Selecto::Expression';
my $T    = JSON::PP::true;
my $json = JSON::PP->new->utf8->canonical->allow_nonref->allow_blessed->convert_blessed;
my $seed = $ENV{SELECTO_TWO_WORLDS_SEED} // 20261223;
my $only = $ENV{SELECTO_TWO_WORLDS_SCENARIO};
my $told = $ENV{SELECTO_TWO_WORLDS_REPORT};
sub pick   { return TwoWorlds::pick(@_) }
sub chance { return TwoWorlds::chance(@_) }

# Products and orders have a tenant, and so have the lines of an order; buyers
# belong to all tenants.
my %COLUMNS = (
    products => { id => 'integer', tenant_id => 'integer', name => 'string' },
    buyers   => { id => 'integer', name => 'string' },
    orders   => { id => 'integer', tenant_id => 'integer', product_id => 'integer', buyer_id => 'integer', total => 'integer', kind => 'string' },
    lines    => { id => 'integer', tenant_id => 'integer', order_id => 'integer', product_id => 'integer', body => 'string' },
);
my %ORDER = map { ( $_ => [ sort keys %{ $COLUMNS{$_} } ] ) } keys %COLUMNS;

sub relation {
    my ( $table, %rest ) = @_;
    return { source_table => "tww_$table", primary_key => 'id', fields => $ORDER{$table}, associations => {},
        columns => { map { ( $_ => { type => $COLUMNS{$table}{$_} } ) } @{ $ORDER{$table} } }, ( $COLUMNS{$table}{tenant_id} ? ( tenant_field => 'tenant_id' ) : () ), %rest };
}

sub writes {
    my ( $table, %rest ) = @_;
    return {
        operations => {
            insert => { enabled => $T, returning => 'all' },
            upsert => { enabled => $T, returning => 'all', conflict_targets => [ [ 'tenant_id', 'id' ] ] },
            map { ( $_ => { enabled => $T, bulk => $T, returning => 'all', expected_cardinality => 'many' } ) } qw(update delete)
        },
        fields => { map { ( $_ => { insertable => $T, $_ eq 'id' ? () : ( updatable => $T ) } ) } @{ $ORDER{$table} } },
        ( $table eq 'orders' ? ( transitions => { kind => { open => ['closed'], closed => ['closed'] } } ) : () ),
        scope       => { tenant => { field => 'tenant_id', required => $T, satisfied_by => ['trusted_context'] } },
        constraints => { foreign_keys => { product_id => { source => 'input', references => { relation => 'tww_products', field => 'id', tenant_field => 'tenant_id' } } } }, %rest,
    };
}

my $to = sub { my ( $table, $key, %rest ) = @_; return { queryable => $table, owner_key => $key, related_key => 'id', cardinality => 'one', %rest } };

# %o: own (each tenant numbers its rows), plain (the lines are no owned set), field
# (only the relations name the tenant, not the write settings).
sub contract {
    my ( $root, %o ) = @_;
    my @pair = $o{own} ? ( source_scope_key => 'tenant_id', target_scope_key => 'tenant_id' ) : ();
    my %root = ( schema_version => 1, name => $root, joins => {} );
    my $lines = {
        %root, name => 'lines', schemas => { products => relation('products') },
        source => relation( 'lines', associations => { product => $to->( products => 'product_id', @pair ) } ), writes => writes('lines'),
    };
    delete $lines->{writes}{scope} if $o{field};
    return $lines if $root eq 'lines';
    my $contract = {
        %root, schemas => { products => relation('products'), buyers => relation('buyers'), lines => relation('lines') },
        source => relation( 'orders', associations => {
            product => $to->( products => 'product_id', @pair ), buyer => $to->( buyers => 'buyer_id' ),
            lines   => { queryable => 'lines', owner_key => 'id', related_key => 'order_id', cardinality => 'many' },
        } ),
        joins  => { map { ( $_ => { type => 'left' } ) } qw(product buyer lines) },
        writes => writes( 'orders', relationships => { lines => {
            writable => $T, enabled => $T, cardinality => 'many', parent_key => 'id', child_key => 'order_id', allowed_ops => [qw(insert update delete)], max_items => 5, identity_fields => ['id'], domain => $lines,
            ( $o{plain} ? ( ownership => 'join' ) : ( ownership => 'owned', strategy => 'sync', delete_missing => $T ) ),
        } } ),
        actions => {
            close => { type => 'transition', scope => 'row', transition => { field => 'kind', from => 'open', to => 'closed' }, execution => { kind => 'updato', operation => 'update', set => { kind => 'closed' } } },
            close_all => { type => 'bulk_action', scope => 'bulk', execution => { kind => 'updato', operation => 'update', set => { kind => 'closed' } } },
        },
    };
    delete $contract->{writes}{scope} if $o{field};
    return $contract;
}

# --- Rows.

sub world {
    my ( $n, $own ) = @_;
    my $rows = {
        products => [ map { { id => $_, tenant_id => 7, name => "product $_" } } 1 .. 3 ],
        buyers   => [ map { { id => $_, name => "buyer $_" } } 1 .. 3 ],
        orders   => [ map { { id => $_, tenant_id => 7, product_id => 1 + $_ % 3, buyer_id => 1 + $_ % 3, total => 10 * $_, kind => $_ % 3 ? 'open' : 'closed' } } 1 .. 5 ],
        lines    => [ map { { id => $_, tenant_id => 7, order_id => 1 + $_ % 4, product_id => 1 + $_ % 3, body => "line $_" } } 1 .. 6 ],
    };
    return $rows unless $n;
    my @ids  = $own ? ( 1 .. 8 ) : ( 50 .. 57 );
    my $some = sub { return grep { chance(70) } @ids };
    my $any  = sub { return $own ? 1 + TwoWorlds::below(8) : pick( 1 .. 3, 50 .. 57 ) };
    push @{ $rows->{products} }, map { { id => $_, tenant_id => 8, name => 'secret' } } $some->();
    push @{ $rows->{orders} },   map { { id => $_, tenant_id => 8, product_id => $any->(), buyer_id => pick( 1 .. 3 ), total => 1 + TwoWorlds::below(99), kind => pick(qw(open closed)) } } $some->();
    push @{ $rows->{lines} },    map { { id => $_, tenant_id => 8, order_id => $any->(), product_id => $any->(), body => 'secret' } } $some->();
    return $rows;
}

# The database gives a line of a nested insert its key: the same one in every world.
sub create {
    my ( $dbh, $kind, $own ) = @_;
    my $temporary = $kind =~ /\A(?:mysql|mariadb|sqlite)\z/ ? '' : 'TEMPORARY ';
    for my $table ( sort keys %COLUMNS ) {
        $dbh->do("DROP TABLE IF EXISTS tww_$table");
        my $key = $own && $table ne 'buyers' ? 'tenant_id, id' : 'id';
        my $columns = join ', ', map {
            "$_ " . ( $table eq 'lines' && $_ eq 'id' ? 'INT DEFAULT 900' : $COLUMNS{$table}{$_} eq 'integer' ? 'INTEGER' : 'VARCHAR(40)' ) . ( $_ =~ /\A(?:id|tenant_id)\z/ ? ' NOT NULL' : '' )
        } @{ $ORDER{$table} };
        $dbh->do( "CREATE ${temporary}TABLE tww_$table ($columns, PRIMARY KEY ($key)" . ( $key eq 'id' && $table ne 'buyers' ? ', UNIQUE (tenant_id, id)' : '' ) . ')' );
    }
    return;
}

sub fill {
    my ( $dbh, $rows ) = @_;
    for my $table ( sort keys %COLUMNS ) {
        $dbh->do("DELETE FROM tww_$table");
        my $put = $dbh->prepare_cached( "INSERT INTO tww_$table (" . join( ', ', @{ $ORDER{$table} } ) . ') VALUES (' . join( ', ', ('?') x @{ $ORDER{$table} } ) . ')' );
        $put->execute( @{$_}{ @{ $ORDER{$table} } } ) for @{ $rows->{$table} };
    }
    return;
}

# The rows of tenant 7 and those of the others, as text.
sub stored {
    my ($dbh) = @_;
    my ( @ours, @theirs );
    for my $table ( sort keys %COLUMNS ) {
        my $at = ( grep { $ORDER{$table}[$_] eq 'tenant_id' } 0 .. $#{ $ORDER{$table} } )[0];
        for my $row ( @{ $dbh->selectall_arrayref( "SELECT " . join( ', ', @{ $ORDER{$table} } ) . " FROM tww_$table" ) } ) {
            my $text = "$table " . join ':', map { $_ // '-' } @$row;
            push @{ defined $at && ( $row->[$at] // '' ) ne '7' ? \@theirs : \@ours }, $text;
        }
    }
    return ( join( "\n", sort @ours ), join( "\n", sort @theirs ) );
}

# --- Writes, as plain data.

my @TENANT = ( 7, 7, 8, undef );
sub id      { return pick( ( 1 .. 5 ) x 6, 6, 8, 50 .. 53 ) }
sub new_id  { return 900 + TwoWorlds::below(20) }
# A reference to buyers is refused: a write cannot be told that all tenants share them.
sub changes {
    my ( $table, $insert ) = @_;
    my %value = (
        product_id => sub { pick( ( 1 .. 3 ) x 4, 6, 50, 51, undef ) }, buyer_id => sub { pick( 1, 2, 9, undef ) }, order_id => sub { id() },
        total => sub { TwoWorlds::below(100) }, kind => sub { pick( $insert ? qw(open closed) : qw(closed closed closed open) ) }, body => sub { pick(qw(x y)) }, tenant_id => sub { pick(@TENANT) },
    );
    my @names = grep { $value{$_} && chance( $_ eq 'tenant_id' ? 6 : $_ eq 'buyer_id' ? 3 : $insert ? 70 : 40 ) } @{ $ORDER{$table} };
    @names = ( $table eq 'orders' ? 'total' : 'body' ) unless @names;
    return { map { ( $_ => $value{$_}->() ) } @names };
}

sub filter {
    my ( $table, $deep ) = @_;
    my $roll = TwoWorlds::below(12);
    return [ 'eq', 'id', id() ] if $roll < 5;
    return [ 'in', 'id', [ map { id() } 1 .. 3 ] ] if $roll < 7;
    return [ pick(qw(gt lte ne)), 'id', id() ] if $roll == 7;
    return [ 'eq', 'tenant_id', pick( 7, 8 ) ] if $roll == 8;
    return [ pick(qw(eq ne)), 'product_id', pick( 1, 2, 50, 51 ) ] if $roll == 9;
    return [ 'or', [ filter( $table, 0 ), filter( $table, 0 ) ] ] if $roll == 10 || !$deep || $table eq 'lines' || chance(80);

    # A condition on another table is refused in a write: a few keep that so.
    return pick( [ 'exists', 'lines' ], [ 'not', [ 'exists', 'lines', [ 'eq', 'body', 'secret' ] ] ], [ 'eq', 'product.name', 'secret' ] );
}

sub plain_write {
    my ( $table, $o, $wire ) = @_;
    my $operation = pick(qw(insert update update update delete delete upsert));
    my %w = ( operation => $operation, table => $table );
    $w{set} = { %{ changes( $table, $operation ne 'update' ) }, $operation eq 'update' ? () : ( id => $operation eq 'upsert' && $o->{own} ? pick( 1 .. 5, new_id() ) : new_id() ) } unless $operation eq 'delete';
    if ( $operation =~ /update|delete/ ) {
        $w{where} = filter( $table, 1 );
        $w{where} = filter( $table, 1 ) while $wire && $w{where}[0] =~ /\A(?:or|not|exists)\z/;
        $w{count} = $w{where}[0] eq 'eq' && $w{where}[1] eq 'id' ? 1 : chance(80) ? undef : pick( 1, 2 );
    }
    $w{target} = [ 'tenant_id', 'id' ] if $operation eq 'upsert';
    $w{returning} = [ 'id', pick(qw(tenant_id product_id)) ] if chance(40);
    return \%w;
}

my @WAYS = qw(command command body body body nested batch multi graph graph sync guarded guarded action actions);

sub request {
    my ( $way, $o ) = @_;
    my %q = ( way => $way );
    if ( $way =~ /\A(?:command|body)\z/ ) { $q{write} = plain_write( 'orders', $o, $way eq 'body' ) }
    elsif ( $way eq 'nested' ) {
        $q{write} = { operation => 'insert', table => 'orders', set => { %{ changes( 'orders', 1 ) }, id => new_id() }, children => [ map { changes( 'lines', 1 ) } 1 .. pick( 1, 1, 1, 2 ) ] };
        for my $child ( @{ $q{write}{children} } ) { delete $child->{order_id}; $child->{body} //= 'x' }
    }
    elsif ( $way =~ /\A(?:batch|multi)\z/ ) { $q{writes} = [ map { plain_write( $way eq 'multi' ? pick(qw(orders lines)) : 'orders', $o, $way eq 'multi' ) } 1, 2 ] }
    elsif ( $way =~ /\A(?:graph|sync)\z/ ) {
        $q{root} = pick( ( 1 .. 4 ) x 5, 5, 6, 50, 51 );
        my $n    = new_id();
        my @own  = grep { 1 + $_ % 4 == $q{root} } 1 .. 6;    # the lines of the order, as world() makes them
        my %used;
        my @operations = $way eq 'sync' ? qw(insert update update) : qw(insert update update delete);
        $q{children} = [ map {
            my $operation = pick(@operations);
            my %set = %{ changes( 'lines', $operation eq 'insert' ) };
            delete $set{order_id} unless chance(3);
            $set{body} = 'x' unless %set;
            my $id = $operation eq 'insert' ? $n + $_ : @own && chance(85) ? pick(@own) : pick( 1 .. 6, 8, 50 .. 53 );
            $used{$id}++ ? () :
            { operation => $operation, id => $id, $operation eq 'delete' ? () : ( set => \%set ) }
        } 1 .. pick( 1, 2 ) ];
    }
    elsif ( $way eq 'guarded' ) {
        $q{write} = plain_write( 'orders', $o );
        $q{write} = { operation => 'update', table => 'orders', set => { total => 1 }, where => filter( 'orders', 0 ), count => undef } if $q{write}{operation} =~ /insert|upsert/;
        $q{write}{count} = undef;
        $q{query} = filter( 'orders', 1 );
    }
    elsif ( $way eq 'action' ) { $q{target} = id() }
    else                       { my %seen; $q{target} = { ids => [ grep { !$seen{$_}++ } map { id() } 1 .. pick( 1, 2, 3 ) ] } }
    return \%q;
}

sub predicate { return $E->from_filter_ast( $_[0] ) }

sub command {
    my ($w) = @_;
    return Selecto::Write::Command->new(
        operation => $w->{operation}, relation => "tww_$w->{table}", ( $w->{set} ? ( assignments => $w->{set} ) : () ),
        ( $w->{where} ? ( predicate => predicate( $w->{where} ) ) : () ), expected_count => exists $w->{count} ? $w->{count} : 1,
        metadata => { ( $w->{returning} ? ( returning => $w->{returning} ) : () ), ( $w->{operation} eq 'upsert' ? ( conflict_target => $w->{target}, upsert_update_fields => [ grep { !/\A(?:id|tenant_id)\z/ } sort keys %{ $w->{set} } ] ) : () ) },
    );
}

sub perform {
    my ( $engine, $kind, $q, $o ) = @_;
    my $way = $q->{way};
    my $w   = $q->{write};
    return $engine->execute_write( command($w) ) if $way eq 'command';
    if ( $way =~ /\A(?:body|nested)\z/ ) {
        my %body = ( operation => $w->{operation} );
        $body{assignments} = { %{ $w->{set} }, ( $w->{children} ? ( lines => $w->{children} ) : () ) } if $w->{set};
        @{ $body{filters}[0] }{qw(op field value)} = @{ $w->{where} } if $w->{where};
        $body{expected_count} = $w->{count} if defined $w->{count};
        $body{returning} = $w->{returning} if $w->{returning};
        @body{qw(conflict_target upsert_update_fields)} = ( $w->{target}, [ grep { !/\A(?:id|tenant_id)\z/ } sort keys %{ $w->{set} } ] ) if $w->{operation} eq 'upsert';
        return Selecto::API::EngineHandler->new->write( $engine, \%body );
    }
    return $engine->execute_batch( Selecto::Write::Batch->new( map { command($_) } @{ $q->{writes} } ) ) if $way eq 'batch';
    if ( $way eq 'multi' ) {
        my $multi = Selecto::Write::Multi->new;
        my $n     = 0;
        for my $w ( @{ $q->{writes} } ) {
            my $operation = Selecto::Write::Operation->new( contract( $w->{table}, %$o ) );
            $operation = $w->{operation} eq 'delete' ? $operation->delete : $operation->can( $w->{operation} )->( $operation, $w->{set} );
            $operation = $operation->filter( [ $w->{where}[1], $w->{where}[0] eq 'ne' ? 'neq' : $w->{where}[0], $w->{where}[2] ] ) if $w->{where};
            $operation = $operation->conflict_target( $w->{target} ) if $w->{operation} eq 'upsert';
            $multi = $multi->append( 'op' . ++$n, $operation );
        }
        return $multi->run( $engine, storage_backend => $kind );
    }
    if ( $way =~ /\A(?:graph|sync)\z/ ) {
        my $n     = 0;
        my @nodes = map { my $child = $_; { id => 'line' . ++$n, bindings => [ { from => 'root', key => 'id', field => 'order_id' } ],
            command => command( { operation => $child->{operation}, table => 'lines', ( $child->{set} ? ( set => { %{ $child->{set} }, $child->{operation} eq 'insert' ? ( id => $child->{id} ) : () } ) : () ), $child->{operation} eq 'insert' ? () : ( where => [ 'eq', 'id', $child->{id} ] ) } ) } } @{ $q->{children} };
        return $engine->execute_graph( Selecto::Write::Graph->new(
            nodes => [ { id => 'root', command => command( { operation => 'update', table => 'orders', set => { total => 5 }, where => [ 'eq', 'id', $q->{root} ] } ) }, @nodes ],
            $way eq 'sync' ? ( owned_sets => [ { parent => 'root', relationship => 'lines', nodes => [ map { $_->{id} } @nodes ], delete_missing => $T } ] ) : (),
        ) );
    }
    return $engine->execute_write( $engine->enforce_query( command($w), $engine->query->where( predicate( $q->{query} ) ) ) ) if $way eq 'guarded';
    return $engine->execute_action( $engine->plan_action( { action => $way eq 'action' ? 'close' : 'close_all', target => $q->{target}, inputs => {} } ), resolver => sub { 'enabled' }, context => { actor => 1 } );
}

sub plain {
    my ($value) = @_;
    return plain( $value->to_hash ) if blessed($value) && $value->can('to_hash');
    return [ map { plain($_) } @$value ] if ref($value) eq 'ARRAY';
    return $value if blessed $value;
    return { map { ( $_ => plain( $value->{$_} ) ) } keys %$value } if ref($value) eq 'HASH';
    return $value;
}

sub answer {
    my ( $engine, $kind, $q, $o ) = @_;
    my $text = eval { $json->encode( [ plain( perform( $engine, $kind, $q, $o ) ) ] ) };
    return $text if defined $text;
    my $error = $@;
    return 'refused ' . ( blessed($error) && $error->isa('Selecto::Error') ? $json->encode( [ $error->code, $error->message, plain( $error->details ) ] ) : "died: $error" );
}

my $seven = sub { return Selecto::Engine->new( domain => $_[1], adapter => $_[0], scope => { tenant => 7 } ) };
my @SCENARIOS = (
    { name => 'an engine with a tenant', engine => $seven },
    { name => 'tenants that number their own rows', engine => $seven, own => 1, ways => [ grep { !/graph|sync|nested/ } @WAYS ] },
    { name => 'lines that are no owned set', engine => $seven, plain => 1, ways => [ grep { !/sync|nested/ } @WAYS ] },
    { name => 'a tenant that only the relations name', engine => $seven, field => 1, ways => [ grep { !/body|nested|guarded/ } @WAYS ] },
    { name => 'a required predicate', field => 1, ways => [qw(command command command command batch batch action actions)], engine => sub { return Selecto::Engine->new( domain => $_[1]->with_required_predicate( $E->eq( 'tenant_id', 7 ) ), adapter => $_[0] ) } },
    { name => 'with_tenant', engine => sub { return Selecto::Engine->new( domain => $_[1], adapter => $_[0] )->with_tenant(7) } },
);

for my $kind ( split ' ', $ENV{SELECTO_TWO_WORLDS_BACKENDS} // 'sqlite postgresql duckdb mysql mariadb' ) {
    my $cases = $ENV{SELECTO_TWO_WORLDS_CASES} // ( $kind eq 'sqlite' ? 60 : 15 );
    my $dbh   = InstantOracle::connect_to($kind) or next;
    my ( $answered, $all ) = ( 0, 0 );
    for my $scenario (@SCENARIOS) {
        next if defined $only && $scenario->{name} !~ /$only/;
        TwoWorlds::seed($seed);
        create( $dbh, $kind, $scenario->{own} );
        my $adapter = Selecto->adapter( $kind => ( dbh => $dbh, temporary_relations => $kind =~ /\A(?:postgresql|duckdb)\z/ ? 1 : 0 ) );
        my $domain  = Selecto::Domain->parse( contract( 'orders', %$scenario ) );
        my @worlds  = map { world( $_, $scenario->{own} ) } 0 .. 2;
        my ( @differ, @changed, %why, %yes );
        for my $n ( 1 .. $cases ) {
            my @ways = @{ $scenario->{ways} // \@WAYS };
            my $q    = request( $ways[ $n % @ways ], $scenario );
            my ( @answers, @after );
            for my $rows (@worlds) {
                fill( $dbh, $rows );
                my ( undef, $before ) = stored($dbh);
                push @answers, answer( $scenario->{engine}->( $adapter, $domain ), $kind, $q, $scenario );
                my ( $ours, $theirs ) = stored($dbh);
                push @after, $ours;
                push @changed, [ $q, $answers[-1], "before\n$before", "after\n$theirs" ] if $theirs ne $before;
            }
            push @differ, [ $q, map { "$answers[$_]\n$after[$_]" } 0 .. $#answers ] if grep { $answers[$_] ne $answers[0] || $after[$_] ne $after[0] } 1 .. $#answers;
            if ( $answers[0] =~ /\Arefused/ ) { my $kept = $why{ "$q->{way} " . substr $answers[0], 0, 200 } //= [ 0, $q ]; $kept->[0]++ }
            else                              { $answered++; $yes{ $q->{way} }++ }
            $all++;
        }
        my $show = sub { return map { my ( $q, @texts ) = @$_; $json->encode($q) . "\n" . join "\n", map { substr $_, 0, 900 } @texts } @_[ 0 .. ( $#_ > 2 ? 2 : $#_ ) ] };
        ok !@differ, "$kind, $scenario->{name}: the same answer and the same rows of tenant 7 in every world (seed $seed)" or diag scalar(@differ) . " of $cases", $show->(@differ);
        ok !@changed, "$kind, $scenario->{name}: no row of another tenant is changed" or diag scalar(@changed) . " of $cases", $show->(@changed);
        next unless $told;
        diag "$scenario->{name}: accepted " . join ' ', map { "$_ $yes{$_}" } sort keys %yes;
        diag sprintf '  %3d %s   %s', $why{$_}[0], $_, substr $json->encode( $why{$_}[1] ), 0, 200 for sort { $why{$b}[0] <=> $why{$a}[0] } keys %why;
    }

    # MySQL and MariaDB have no upsert under a scope, no owned sets, and no rules over children.
    cmp_ok $answered, '>', $all / ( $kind =~ /\A(?:mysql|mariadb)\z/ ? 4 : 2 ), "$kind: enough writes are accepted ($answered of $all)" if $all && $kind ne 'duckdb';
    if ( $kind =~ /\A(?:mysql|mariadb)\z/ ) { $dbh->do("DROP TABLE tww_$_") for sort keys %COLUMNS }
    $dbh->disconnect;
}

done_testing;
