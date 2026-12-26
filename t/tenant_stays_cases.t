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
use Selecto::API::EngineHandler ();

# Writes that give a stored row its tenant (t/fixtures/tenant_stays_cases.json).
# A row keeps the tenant that it has, and a refused write changes nothing.

my $E    = 'Selecto::Expression';
my $json = JSON::PP->new->utf8->canonical;
my ( $all, %types, @tables );

sub spell {
    my ($spelling) = @_;
    $all    = TenantSpellings->cases( tenant_stays_cases => $spelling );
    %types  = %{ $all->{column_types} };
    @tables = sort keys %types;
    return;
}
sub columns { return sort keys %{ $types{ $_[0] } }; }

sub create {
    my ( $dbh, $kind ) = @_;
    for my $table (@tables) {
        $dbh->do("DROP TABLE IF EXISTS $table");

        # An INTEGER PRIMARY KEY of SQLite is in no other key.
        my $columns = join ', ', map {
            "$_ " . ( $_ eq 'id' ? 'INT NOT NULL' : TenantSpellings->column_type( $kind, $types{$table}{$_} ) )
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
    my %ids    = %{ $case->{limit} } or return;
    my @limits = map { $E->in( $_ => $ids{$_} ) } sort keys %ids;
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
        assignments => {
            map { ( $_ => ref( $write->{set}{$_} ) ? Selecto::Write::Expression->field( $write->{set}{$_}{field} ) : $write->{set}{$_} ) }
              keys %{ $write->{set} }
        },
        $op eq 'update'
        ? ( predicate => $E->all( $E->in( id => $write->{ids} ), map { $E->eq( $_ => $write->{where}{$_} ) } sort keys %{ $write->{where} // {} } ), expected_count => $write->{rows} ? undef : scalar @{ $write->{ids} } )
        : ( expected_count => 1 ),
        $op eq 'upsert' ? ( metadata => { conflict_target => $write->{conflict}, upsert_update_fields => $write->{update} } ) : (),
    );
}

sub graph {
    my ($write) = @_;
    my ( @nodes, $add );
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
            $add->( $below, $_, $name, $id ) for @{ $row->{nodes}{$below} };
        }
        return $id;
    };
    $add->( 'orders', $write->{graph} );
    return Selecto::Write::Graph->new( nodes => \@nodes );
}

sub run {
    my ( $dbh, $kind, $case ) = @_;
    my ( $write, $domain, $limit ) = ( $case->{write}, domain($case), limit($case) );
    $domain = $domain->with_required_predicate($limit) if $limit;
    my $engine = Selecto::Engine->new(
        domain  => $domain,
        adapter => Selecto->adapter( $kind => dbh => $dbh ),
        ( defined $case->{engine} ? ( scope => { tenant => $case->{engine} } ) : () )
    );
    return $engine->execute_batch( Selecto::Write::Batch->new( map { command( $domain->table, $_ ) } @{ $write->{batch} } ) )
      if $write->{batch};
    return $engine->execute_action( $engine->plan_action( { map { ( $_ => $write->{$_} ) } qw(action target inputs) } ), resolver => sub { 'enabled' } )
      if $write->{action};
    return Selecto::API::EngineHandler->new->write( $engine, $write->{api} ) if $write->{api};
    return $engine->execute_graph( graph($write) ) if $write->{graph};
    return $engine->execute_write( command( $domain->table, $write ) );
}

my @databases = TestDatabases->names;
plan skip_all => 'no database driver is installed' unless @databases;
for my $kind (@databases) {
    for my $spelling ( TenantSpellings->names ) {
        subtest "$kind $spelling" => sub { check( $kind, $spelling ) };
    }
}

sub check {
    my ( $kind, $spelling ) = @_;
    spell($spelling);
    my $dbh = TestDatabases::connect_to($kind);
    $dbh->do('CREATE EXTENSION IF NOT EXISTS citext') if $kind eq 'postgresql';
    create( $dbh, $kind );
    my $before;
    for my $case ( @{ $all->{cases} } ) {
        fill($dbh);
        $before //= contents($dbh);
        my $ok   = eval { run( $dbh, $kind, $case ); 1 };
        my $code = $ok ? 'stored' : blessed($@) && $@->isa('Selecto::Error') ? $@->code : "died: $@";
        diag sprintf 'OUT %s %s %s "%s"', $kind, $spelling, $case->{id}, $ok ? '' : $code if $ENV{TENANT_CODES};
        my $right = $code eq TenantSpellings->wanted( $case, $kind, $spelling );
        $right &&= "$@" =~ /its own SQL, or with a domain that does not declare the tenant/
          if $code eq 'cardinality_mismatch';
        $right &&= !TenantSpellings->leaks( $dbh, $kind, @{ $all->{leaks} } ) && ( $ok || contents($dbh) eq $before );
        ok $right, "$case->{id}: $code";
    }

    # A column of type uuid has one spelling, and CHAR(36) keeps each. The UUID of MariaDB
    # is compared by its text.
    if ( $spelling eq 'uuid' ) {
        my ($same) = grep { $_->{id} eq 'free-none-same-update' } @{ $all->{cases} };
        $same->{write}{set}{tenant_id} = uc $same->{write}{set}{tenant_id};
        fill($dbh);
        my $code = eval { run( $dbh, $kind, $same ); 1 } ? 'stored' : blessed($@) ? $@->code : $@;
        is $code, TenantSpellings->native_uuid($kind) && $kind ne 'mariadb' ? 'stored' : 'cardinality_mismatch', 'a uuid in capitals';
    }
    $dbh->do("DROP TABLE $_") for @tables;
    $dbh->disconnect;
    return;
}

done_testing;
