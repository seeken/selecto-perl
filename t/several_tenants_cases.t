use 5.034;
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use JSON::PP     ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Domain     ();
use Selecto::Engine     ();
use Selecto::Expression ();
use Selecto::Write      ();
use TenantSpellings     ();
use TestDatabases       ();

# A host that limits a write to several tenants and gives its engine none
# (t/fixtures/several_tenants_cases.json). A row refers only to rows of its own tenant, and
# a refused write changes nothing.

my $E    = 'Selecto::Expression';
my $json = JSON::PP->new->utf8->canonical;
my ( $all, %types, @tables );

sub spell {
    my ($spelling) = @_;
    $all    = TenantSpellings->cases( several_tenants_cases => $spelling );
    %types  = %{ $all->{column_types} };
    @tables = sort keys %types;
    return;
}
sub columns { return sort keys %{ $types{ $_[0] } }; }

sub create {
    my ( $dbh, $kind ) = @_;
    $dbh->do('CREATE SEQUENCE IF NOT EXISTS st_ids START 1000') if $kind eq 'duckdb';
    for my $table (@tables) {
        $dbh->do("DROP TABLE IF EXISTS $table");

        # An INTEGER PRIMARY KEY of SQLite is in no other key.
        my $columns = join ', ', map {
            "$_ " . ( $types{$table}{$_} eq 'generated' ? $all->{generated}{$kind} : $_ eq 'id' ? 'INT NOT NULL' : TenantSpellings->column_type( $kind, $types{$table}{$_} ) )
        } columns($table);
        $dbh->do( "CREATE TABLE $table ($columns, PRIMARY KEY (id)" . ( $types{$table}{tenant_id} ? ', UNIQUE (tenant_id, id)' : '' ) . ')' );
    }
    return;
}

sub fill {
    my ($dbh) = @_;
    for my $table (@tables) {
        my $rows = join ', ', map {
            my $row = $_;
            '(' . join( ', ', map { TenantSpellings->literal( $row->{$_} ) } columns($table) ) . ')'
        } @{ $all->{rows}{$table} };
        $dbh->do("DELETE FROM $table");
        $dbh->do( "INSERT INTO $table (" . join( ', ', columns($table) ) . ") VALUES $rows" );
    }
    return;
}

sub contents {
    my ($dbh) = @_;
    return join "\n", map {
        my $table = $_;
        map { join '|', $table, map { $_ // 'NULL' } @$_ }
          @{ $dbh->selectall_arrayref( 'SELECT ' . join( ', ', columns($table) ) . " FROM $table ORDER BY id" ) }
    } @tables;
}

# The conditions of the host.
sub limit {
    my ($case) = @_;
    my $either = $case->{limit}{or};
    my %ids    = %{ $either || $case->{limit} };
    my @limits = map {
        my $column = $_;
        $either ? $E->any( map { $E->eq( $column => $_ ) } @{ $ids{$column} } ) : $E->in( $column => $ids{$column} )
    } sort keys %ids;
    return @limits == 1 ? $limits[0] : $E->all(@limits);
}

sub domain {
    my ($case) = @_;
    my $contract = $json->decode( $json->encode( $all->{domains}{ $case->{domain} } ) );
    my $walk;
    $walk = sub {
        my ($document) = @_;
        $document->{domain_version} = '1';
        for my $edge ( values %{ $document->{writes}{relationships} // {} } ) {
            @{$edge}{qw(strategy delete_missing)} = ( 'sync', JSON::PP::true ) if $case->{write}{sync};
            $walk->( $edge->{domain} );
        }
    };
    $walk->($contract);
    return Selecto::Domain->parse($contract);
}

sub command {
    my ( $table, $write ) = @_;
    my $op = $write->{op};
    return Selecto::Write::Command->new(
        operation   => $op,
        relation    => $table,
        assignments => $write->{set},
        $op eq 'update'
        ? ( predicate => $E->in( id => $write->{ids} ), expected_count => $write->{rows} ? undef : scalar @{ $write->{ids} } )
        : ( expected_count => 1 ),
        $op eq 'upsert' ? ( metadata => { conflict_target => $write->{conflict}, upsert_update_fields => $write->{update} } ) : (),
    );
}

sub graph {
    my ($write) = @_;
    my ( @nodes, @sets, $add );
    my %key = ( orders => 'order_id', lines => 'line_id' );
    $add = sub {
        my ( $name, $row, $above, $from ) = @_;
        my $id = 'n' . @nodes;
        push @nodes,
          {
            id => $id,
            ( $above ? ( bindings => [ { field => $key{$above}, from => $from, key => 'id' } ] ) : () ),
            command => command( "st_$name", { op => $row->{op}, ids => [ $row->{id} ], set => { %{ $row->{set} }, $row->{op} eq 'insert' ? ( id => $row->{id} ) : () } } ),
          };
        for my $below ( sort keys %{ $row->{nodes} // {} } ) {
            my @ids = map { $add->( $below, $_, $name, $id ) } @{ $row->{nodes}{$below} };
            push @sets, { parent => $id, relationship => $below, nodes => \@ids, delete_missing => 1 } if $write->{sync};
        }
        return $id;
    };
    $add->( 'orders', $write->{graph} );
    return Selecto::Write::Graph->new( nodes => \@nodes, ( @sets ? ( owned_sets => \@sets ) : () ) );
}

sub run {
    my ( $dbh, $kind, $case ) = @_;
    my ( $write, $domain, $limit ) = ( $case->{write}, domain($case), limit($case) );
    $domain = $domain->with_required_predicate($limit) if %{ $case->{limit} };
    my $engine = Selecto::Engine->new(
        domain  => $domain,
        adapter => Selecto->adapter( $kind => dbh => $dbh ),
        ( defined $case->{engine} ? ( scope => { tenant => $case->{engine} } ) : () )
    );
    return $engine->execute_batch( Selecto::Write::Batch->new( map { command( $domain->table, $_ ) } @{ $write->{batch} } ) )
      if $write->{batch};
    return $engine->execute_action( $engine->plan_action( { map { ( $_ => $write->{$_} ) } qw(action target inputs) } ), resolver => sub { 'enabled' } )
      if $write->{action};
    return $engine->execute_graph( graph($write) ) if $write->{graph};
    return $engine->execute_write( command( $domain->table, $write ) );
}

# A write waits for a transaction that holds the row which it refers to, and so holds that
# row until its own commit. The databases with row locks that ask for no more than SELECT.
sub check_held {
    my ($kind) = @_;
    spell('integer');
    my ( $dbh, $other ) = map { TestDatabases::connect_to($kind) } 1 .. 2;
    create( $dbh, $kind );
    fill($dbh);
    my $before = contents($dbh);
    $dbh->do('SET SESSION innodb_lock_wait_timeout = 1');
    for my $case ( grep { $all->{held}{ $_->{id} } } @{ $all->{cases} } ) {
        my ( $table, $id ) = @{ $all->{held}{ $case->{id} } };
        $other->begin_work;
        $other->selectall_arrayref("SELECT id FROM $table WHERE id = $id FOR UPDATE");
        my $ok = eval { run( $dbh, $kind, $case ); 1 };
        $other->rollback;
        ok !$ok && contents($dbh) eq $before, "$case->{id} waits for the row that it refers to";
        ok eval { run( $dbh, $kind, $case ); 1 }, "$case->{id} is stored after that" or diag $@;
        fill($dbh);
    }
    $dbh->do("DROP TABLE $_") for @tables;
    $_->disconnect for $dbh, $other;
    return;
}

my @databases = TestDatabases->names;
plan skip_all => 'no database driver is installed' unless @databases;
for my $kind (@databases) {
    for my $spelling ( TenantSpellings->names ) {
        subtest "$kind $spelling" => sub { check( $kind, $spelling ) };
    }
}

for my $kind ( grep { /mysql|mariadb/ } @databases ) {
    subtest "$kind holds the rows that a write refers to" => sub { check_held($kind) };
}

sub check {
    my ( $kind, $spelling ) = @_;
    spell($spelling);
    my $dbh = TestDatabases::connect_to($kind);
    $dbh->do('CREATE EXTENSION IF NOT EXISTS citext') if $kind eq 'postgresql';
    create( $dbh, $kind );
    my $before;
    # A schema has no required_filters here.
    for my $case ( grep { !$_->{needs} } @{ $all->{cases} } ) {
        fill($dbh);
        $before //= contents($dbh);
        my $ok   = eval { run( $dbh, $kind, $case ); 1 };
        my $code = $ok ? 'stored' : blessed($@) && $@->isa('Selecto::Error') ? $@->code : "died: $@";
        diag sprintf 'OUT %s %s %s "%s"', $kind, $spelling, $case->{id}, $ok ? '' : $code if $ENV{TENANT_CODES};
        my $right = $code eq TenantSpellings->wanted( $case, $kind, $spelling );
        $right &&= index( $@->message, $case->{says} ) >= 0
          if $case->{says} && $code eq ( $case->{code} // 'cardinality_mismatch' );
        $right &&= !TenantSpellings->leaks( $dbh, $kind, @{ $all->{leaks} } ) && ( $ok || contents($dbh) eq $before );
        ok $right, "$case->{id}: $code";
    }
    $dbh->do("DROP TABLE $_") for @tables;
    $dbh->disconnect;
    return;
}

done_testing;
