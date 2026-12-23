use 5.034;
use strict;
use warnings;
use FindBin ();
use Test::More;
use Selecto;
use Selecto::Domain;
use Selecto::Engine;
use Selecto::Expression;
use Selecto::Query;
use Selecto::Write;

# Runs every before/after in docs/migration.md of the sections on tenants: each
# "before" is refused, each "after" returns what the "before" returned in 0.5 (or,
# under "Writes under a limit that names no tenant", writes the tenant's row).
# SQLite has no lateral joins, so that one needs PostgreSQL; the others run on both.

my $page = "$FindBin::Bin/../docs/migration.md";
open my $in, '<:encoding(UTF-8)', $page or plan skip_all => 'docs/migration.md is not in this distribution';
my $text = do { local $/; <$in> };
my ($section) = $text =~ /^## Nested queries name their tenant\n(.*?)(?=^## |\z)/ms
  or BAIL_OUT('the section is missing');
my ($limited) = $text =~ /^## A limited domain declares its tenant\n(.*?)(?=^## |\z)/ms
  or BAIL_OUT('the section on limited domains is missing');
my ($finder) = $limited =~ /```perl\n(sub tenant_relations .*?)```/s;
my ($writes) = $text =~ /^## Writes under a limit that names no tenant\n(.*?)(?=^## |\z)/ms
  or BAIL_OUT('the section on writes is missing');
our $public;
my @written;
( $public, @written ) = $writes =~ /```perl\n(.*?)\# before\n(.*?)\# after\n(.*?)```/s;
is( scalar(@written), 2, 'the writes have a before and an after' );
my @limited;
push @limited, [ $1, $2, $3 ] while $limited =~ /^### ([^\n]+)\n(?:(?!^###|```).)*```perl\n\# before\n(.*?)\# after\n(.*?)```/msg;
is( scalar(@limited), 3, 'and so has every case of a limited domain' );
my ($bind) = $section =~ /```perl\n(my \$orders7 = .*?)```/s;
my @cases;
push @cases, [ $1, $2, $3 ] while $section =~ /^### ([^\n]+)\n(?:(?!^###|```).)*```perl\n\# before\n(.*?)\# after\n(.*?)```/msg;
my $headings = () = $section =~ /^### /mg;
is( scalar(@cases), $headings, 'every heading has a before and an after' );

my $sums_by_customer = [ [ 1, 15 ], [ 3, undef ] ];
my %expected = (
    'A nested domain that has a predicate' => [ [ 1, 10 ], [ 3, undef ] ],
    'with_recursive_cte'                => [ [ 1, 5 ], [ 1, 10 ], [ 3, undef ] ],
    "The engine's own domain"           => [ [ 1, 1 ], [ 3, 3 ] ],
    'A root without a tenant field'     => [ [ 1, 15 ] ],
    'retarget, then subquery_join'      => [ [ 1, 15 ], [ 2, 15 ] ],
    'Another part of the statement has the tenant' => [ [ 1, 15 ] ],
);

sub relation {
    my ( $table, $fields, %options ) = @_;
    return { source_table => $table, primary_key => 'id', fields => $fields,
        columns => { map { ( $_ => { type => 'integer' } ) } @$fields }, associations => {}, %options };
}

my @backends;
push @backends, [ sqlite => 'dbi:SQLite:dbname=:memory:' ] if eval { require DBI; require DBD::SQLite; 1 };
if ( $ENV{SELECTO_PERL_TEST_POSTGRES_URL} && eval { require DBD::Pg; require Selecto::Certification; 1 } ) {
    push @backends, [ postgresql => Selecto::Certification::_connection_parts( $ENV{SELECTO_PERL_TEST_POSTGRES_URL}, 'postgresql' ) ];
}
for my $backend (@backends) {
    my ( $kind, @connection ) = @$backend;
    my $dbh = DBI->connect( @connection[ 0 .. 2 ], { RaiseError => 1, PrintError => 0, PrintWarn => 0, AutoCommit => 1 } );
    $dbh->do("DROP TABLE IF EXISTS $_") for qw(mnt_customers mnt_orders mnt_regions);
    $dbh->do($_)
      for 'CREATE TABLE mnt_customers (id INTEGER PRIMARY KEY, v INTEGER, tenant_id INTEGER)',
      'CREATE TABLE mnt_orders (id INTEGER PRIMARY KEY, customer_id INTEGER, parent_id INTEGER, total INTEGER, tenant_id INTEGER)',
      'CREATE TABLE mnt_regions (id INTEGER PRIMARY KEY)',
      'INSERT INTO mnt_customers VALUES (1, 1, 7), (2, 2, 8), (3, 3, 7)',
      'INSERT INTO mnt_orders VALUES (1, 1, NULL, 10, 7), (2, 1, 1, 5, 7), (3, 1, NULL, 1000, 8), (4, 2, 3, 500, 8)',
      'INSERT INTO mnt_regions VALUES (1)';

    my @order_fields = qw(id customer_id parent_id total tenant_id);
    my $order        = relation( mnt_orders => \@order_fields, tenant_field => 'tenant_id' );
    my $parse        = sub {
        my ( $name, $source, %more ) = @_;
        return Selecto::Domain->parse( { schema_version => 1, name => $name, source => $source, schemas => {}, joins => {}, %more } );
    };
    my $adapter   = Selecto->adapter( $kind => ( dbh => $dbh ) );
    my $tenant    = 7;
    my $orders    = $parse->( orders => $order );
    my $customers = $parse->( customers => relation( mnt_customers => [qw(id v tenant_id)], tenant_field => 'tenant_id',
            associations => { orders => { queryable => 'order', owner_key => 'id', related_key => 'customer_id' } } ),
        schemas => { order => $order }, joins => { orders => { type => 'left' } } );
    my $engine        = Selecto::Engine->new( domain => $customers, adapter => $adapter )->with_tenant($tenant);
    my $orders_engine = Selecto::Engine->new( domain => $orders,    adapter => $adapter );
    my $regions       = Selecto::Engine->new( domain => $parse->( regions => relation( mnt_regions => ['id'] ) ), adapter => $adapter, scope => { tenant => $tenant } );
    my $directory     = Selecto::Engine->new( domain => $regions->domain, adapter => $adapter );

    my $sum           = Selecto::Query->new->select( Selecto::Expression->sum('total')->as('v') );
    my $sums          = Selecto::Query->new->select( 'customer_id', Selecto::Expression->sum('total')->as('v') )->group_by('customer_id');
    my $step          = Selecto::Query->new->select( 'id', 'customer_id', Selecto::Expression->field('total')->as('v'), 'parent_id' );
    my $roots         = $step->where( Selecto::Expression->is_null('parent_id') );
    my $children      = $step;
    my $parent        = { owner_key => 'parent_id', related_key => 'id', type => 'inner' };
    my $by_customer   = { owner_key => 'id', related_key => 'customer_id', type => 'left' };
    my $by_id         = { owner_key => 'id', related_key => 'id', type => 'left' };
    my $same_customer = [ { left => 'id', right => 'customer_id' } ];
    my $customer_of_order = [ { left => 'customer_id', right => 'customer_id' } ];
    my $none = $engine->query->select( 'id', 'id' )->where( Selecto::Expression->eq( 'id', 0 ) );

    for my $case (@cases) {
        my ( $name, $before, $after ) = @$case;
        next if $name eq 'lateral_join' && $kind eq 'sqlite';
        my $reader =
            $name eq 'A root without a tenant field'                ? $regions
          : $name eq 'Another part of the statement has the tenant' ? $directory
          :                                                           $engine;
        my $read   = sub {
            my ($code) = @_;

            # The examples are this distribution's own documentation.
            my $query = eval "$bind $code; \$query" // return undef;
            $query = $query->select( 'id', 't.v' ) unless @{ $query->selections };
            my $rows = eval { $reader->all($query)->{rows} } // return undef;
            $_->[0] = defined( $_->[0] ) ? $_->[0] + 0 : undef for @$rows;
            return [ sort { $a->[0] <=> $b->[0] || ( $a->[1] // 0 ) <=> ( $b->[1] // 0 ) } @$rows ];
        };
        my $refused = $read->($before);
        my $error   = $@;
        my $code    = ref($error) ? $error->code : $error || 'returned rows';
        if ( $name eq 'A nested query on more than the tenant' ) {
            is( $code, 'mixed_tenant_scopes', "$kind: before, $name" );
        }
        elsif ( $name eq 'A limit that is not eq or in' ) {
            is( $code, 'missing_tenant_scope', "$kind: before, $name" );
            like( ref($error) ? $error->message : $error, qr/limit tenant_id with eq or in/, 'the error names the fix' );
        }
        else {
            is( $code, 'missing_tenant_scope', "$kind: before, $name" );
            my ($call) = $before =~ /(with_recursive_cte|with_cte|subquery_join|lateral_join)/;
            like( ref($error) ? $error->message : $error, qr/\A$call t: .*domain (?:orders|customers) .*tenant field tenant_id.*with_required_predicate/,
                'the error names the call, the domain, its tenant field and the fix' );
        }
        my $want = $expected{$name} // $sums_by_customer;
        my $rows = $read->($after);
        is_deeply( $rows, $want, "$kind: after, $name" ) or diag ref($@) ? $@->message : $@;
    }

    # "A limited domain declares its tenant".
    $dbh->do("ALTER TABLE mnt_customers ADD COLUMN status VARCHAR(10) DEFAULT 'active'");
    my $person = $customers->contract;
    $person->{name} = 'people';
    delete $person->{source}{tenant_field};
    push @{ $person->{source}{fields} }, 'status';
    $person->{source}{columns}{status} = { type => 'string' };
    my $people     = Selecto::Domain->parse($person);
    my $engine_for = sub { return Selecto::Engine->new( adapter => $adapter, domain => @_ ) };
    my $link    = sub { return ( associations => { $_[0] => { queryable => $_[1], owner_key => 'id', related_key => $_[2] } } ) };
    my $region  = sub { my ( $name, $associations, %more ) = @_; return $parse->( $name => relation( mnt_regions => ['id'], @$associations ), %more ) };
    my $depots  = $region->( 'depots', [] );
    my $routes  = $region->( routes => [ $link->( orders => 'order', 'id' ) ], schemas => { order => $order }, joins => { orders => { type => 'left' } } );
    my $totals  = Selecto::Query->new->select( 'id', Selecto::Expression->field('orders.total')->as('v') );
    for my $case (@limited) {
        my ( $name, $before, $after ) = @$case;
        my $read = sub {
            my ( $on, $query ) = eval "my \$query; { $_[0]; (\$engine, \$query) }" or return "$@";
            $query = $query ? $query->select( 'id', 't.v' )
              : $on->query->select( 'orders.id', 'orders.total' )->where( Selecto::Expression->not_null('orders.id') )->order_by('orders.id');
            my $rows = eval { $on->all($query)->{rows} };
            return $rows ? [ map { [ map { $_ + 0 } @$_ ] } @$rows ] : $@->code;
        };
        is( $read->($before), 'missing_tenant_scope', "$kind: before, $name" );
        is_deeply( $read->($after), [ [ 1, 10 ], $name =~ /nested/ ? () : [ 2, 5 ] ], "$kind: after, $name" );
    }

    # The search prints what is refused: on a root of regions, with an unjoined
    # relation, one past a shared one, limits of the host and a member.
    my $one     = Selecto::Expression->eq( 'id', 1 );
    my $bare    = $region->( 'bare', [] );
    my $near    = $region->( near => [ $link->( orders => 'order', 'id' ) ], schemas => { order => $order } );
    my $beyond  = $region->( beyond => [ $link->( home => 'region', 'id' ) ], joins => { home => { type => 'left' } },
        schemas => { region => relation( mnt_regions => ['id'], $link->( orders => 'order', 'id' ) ), order => $order } );
    my $member  = $region->( member => [], schemas => { order => $order }, query_members => { ctes => { sums => { source => 'order',
        query => { select => ['id'] }, join => { owner_key => 'id', related_key => 'id', type => 'left' } } } } );
    my $written = $parse->( written => relation( mnt_orders => \@order_fields, $link->( customers => 'customer', 'id' ) ),
        schemas => { customer => relation( mnt_customers => [qw(id v tenant_id)], tenant_field => 'tenant_id' ) },
        writes => { operations => { update => { enabled => 1 } }, fields => { total => { updatable => 1 } }, scope => { tenant => { field => 'tenant_id' } } } );
    for my $case (
        [ 'a joined relation', $people, 'orders', "people: orders\n" ], [ 'one that is not joined', $near, 'orders', "near: orders\n" ],
        [ 'one past a shared relation', $beyond, 'home.orders', "beyond: home.orders\n" ], [ 'a member', $member, undef, "member: member sums\n" ],
        [ 'no tenant-scoped relation', $bare, undef, '' ], [ 'a declared tenant field', $customers, 'orders', '' ],
        [ 'the write scope as the only tenant', $written, 'customers', '' ],
      )
    {
        my ( $label, $domain, $path, $want ) = @$case;
        my $limited = $domain->with_required_predicate($one);
        my %on      = (
            'a predicate' => [ $engine_for->($limited), $want ], 'a filter' => [ $engine_for->($domain)->require_tenant_filter( id => 1 ), $want ],
            'no limit' => [ $engine_for->($domain), '' ], 'a tenant' => [ $engine_for->( $limited, scope => { tenant => 7 } ), '' ],
        );
        for my $by ( sort keys %on ) {
            my ( $engine, $prints ) = @{ $on{$by} };
            my $printed = '';
            open my $out, '>', \$printed or die $!;
            my $screen = select $out;
            my $ran    = eval "no warnings 'redefine'; $finder; 1";
            select $screen;
            diag $@ unless $ran;
            is( $printed, $prints, "$kind: the search, $label under $by" );
            my $query = $domain == $member ? eval { $engine->query->with_member('sums')->select( 'id', 'sums.id' ) } : $engine->query->select('id');
            $query = $query->where( Selecto::Expression->exists($path) ) if $query && defined $path;
            my $read = eval { $engine->all($query); 1 };
            my $exception = $domain == $written && $by eq 'a filter';
            is( $read ? 'ok' : $@->code, $prints || $exception ? 'missing_tenant_scope' : 'ok', "$kind: and the read is as it says" );
        }
    }

    # "Writes under a limit that names no tenant": every write of its table.
    $dbh->do("DROP TABLE IF EXISTS $_") for qw(mnt_tickets mnt_notes);
    $dbh->do('CREATE TABLE mnt_tickets (id INTEGER PRIMARY KEY, customer_id INTEGER, v INTEGER, public INTEGER, tenant_id INTEGER)');
    $dbh->do('CREATE TABLE mnt_notes (id INTEGER PRIMARY KEY, ticket_id INTEGER, v INTEGER, tenant_id INTEGER)');
    my $writable = sub {
        return ( operations => { map { ( $_ => { enabled => 1 } ) } qw(insert update delete) },
            fields => { map { ( $_ => { insertable => 1, updatable => 1 } ) } @_ } );
    };
    my @ticket = qw(id customer_id v public tenant_id);
    my @note   = qw(id ticket_id v tenant_id);
    my $ticket = sub {
        my ( $owned, $to ) = @_;
        my $notes = { schema_version => 1, name => 'notes', source => relation( mnt_notes => \@note, tenant_field => 'tenant_id' ),
            schemas => {}, joins => {}, writes => { $writable->(@note) } };
        return $parse->( tickets => relation( mnt_tickets => \@ticket, tenant_field => 'tenant_id',
                $to ? ( associations => { customer => { queryable => 'customer', owner_key => 'customer_id', related_key => 'id', cardinality => 'one' } } ) : () ),
            schemas => { customer => relation( mnt_customers => [qw(id v tenant_id)], $to && $to eq 'undeclared' ? () : ( tenant_field => 'tenant_id' ) ) },
            writes => { $writable->(@ticket), relationships => { notes => { writable => 1, parent_key => 'id', child_key => 'ticket_id',
                    allowed_ops => [qw(insert update delete)], domain => $notes,
                    $owned ? ( ownership => 'owned', strategy => 'sync', identity_fields => ['id'], delete_missing => 1 ) : () } } } );
    };
    my $command = sub { my ( $table, $operation, $values, $id ) = @_;
        return Selecto::Write::Command->new( relation => "mnt_$table", operation => $operation, expected_count => 1,
            $values ? ( assignments => $values ) : (), $id ? ( predicate => Selecto::Expression->eq( 'id', $id ) ) : () ) };
    my $change = $command->( tickets => update => { v => 2 }, 1 );
    my $graph  = sub { my ( $root, $child, %more ) = @_;
        return Selecto::Write::Graph->new( %more, nodes => [ { id => 'ticket', command => $root },
                { id => 'note', command => $child, bindings => [ { from => 'ticket', key => 'id', field => 'ticket_id' } ] } ] ) };
    my $new   = { id => 20, v => 1, tenant_id => 7 };
    my $other = { id => 20, v => 1, tenant_id => 8 };
    my @write = (
        [ 'a child insert', missing_tenant_scope => 'ok', $graph->( $change, $command->( notes => insert => $new ) ) ],
        [ 'a child update', missing_tenant_scope => 'ok', $graph->( $change, $command->( notes => update => { v => 5 }, 10 ) ) ],
        [ 'a child delete', missing_tenant_scope => 'ok', $graph->( $change, $command->( notes => delete => undef, 10 ) ) ],
        [ 'a child with a new root', missing_tenant_scope => 'ok',
            $graph->( $command->( tickets => insert => { id => 5, v => 1, public => 0, tenant_id => 7 } ), $command->( notes => insert => $new ) ) ],
        [ 'an owned set', missing_tenant_scope => 'ok', $graph->( $change, $command->( notes => update => { v => 5 }, 10 ),
                owned_sets => [ { parent => 'ticket', relationship => 'notes', nodes => ['note'], delete_missing => 1 } ] ), 1 ],
        [ 'a child of another tenant', missing_tenant_scope => 'tenant_mismatch', $graph->( $change, $command->( notes => insert => $other ) ) ],
        [ 'a reference', missing_tenant_scope => 'ok', $command->( tickets => update => { customer_id => 1 }, 1 ), 0, 'declared' ],
        [ 'a reference to a relation without a tenant field', invalid_domain => 'invalid_domain', $command->( tickets => update => { customer_id => 1 }, 1 ), 0, 'undeclared' ],
        [ 'the root alone', ok => 'ok', $change ],
    );
    my $write = sub {
        my ( $code, $tickets, $asked ) = @_;
        %{ $dbh->{CachedKids} // {} } = ();
        $dbh->do("DELETE FROM $_") for qw(mnt_tickets mnt_notes);
        $dbh->do('INSERT INTO mnt_tickets VALUES (1, NULL, 1, 0, 7), (2, NULL, 1, 1, 8)');
        $dbh->do('INSERT INTO mnt_notes VALUES (10, 1, 1, 7), (11, 1, 1, 8)');
        my $on = eval "$public; $code; \$engine" or return "$@";
        my $ran = eval { $asked->isa('Selecto::Write::Graph') ? $on->execute_graph($asked) : $on->execute_write($asked); 1 };
        is( $dbh->selectrow_array('SELECT count(*) FROM mnt_notes WHERE tenant_id = 8 AND v = 1'), 1, "$kind: no other tenant's row changes" );
        return $ran ? 'ok' : ref($@) ? $@->code : "$@";
    };
    for my $case (@write) {
        my ( $label, $refused, $fixed, $asked, $owned, $to ) = @$case;
        my $tickets = $ticket->( $owned, $to );
        is( $write->( $written[0], $tickets, $asked ), $refused, "$kind: before, $label" );
        is( $write->( $written[1], $tickets, $asked ), $fixed,   "$kind: after, $label" );
    }
    my $or_null = $public =~ s/eq\('public', 1\)/is_null('tenant_id')/r;
    {
        local $public = $or_null;
        my $asked = $graph->( $change, $command->( notes => insert => { id => 20, v => 1 } ) );
        is( $write->( $written[0], $ticket->(), $asked ), 'query_rule_not_evaluable', "$kind: before, a child insert without its tenant field" );
        like( $@->message, qr/sets no tenant_id.*give the engine the tenant/, "$kind: the message mentions the tenant" );
        is( $write->( $written[1], $ticket->(), $asked ), 'ok', "$kind: after, a child insert without its tenant field" );
    }
    $dbh->do("DROP TABLE $_") for qw(mnt_customers mnt_orders mnt_regions mnt_tickets mnt_notes);
}
done_testing;
