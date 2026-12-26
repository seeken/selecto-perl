use 5.034;
use strict;
use warnings;
use Test::More;
use DBI                     ();
use JSON::PP                ();
use Scalar::Util            qw(blessed);
use lib 't/lib';
use RefusedOnLoad           ();
use Selecto;
use Selecto::Expression     ();
use Selecto::Write          ();
use Selecto::Write::Operation ();

BEGIN { eval { require DBD::SQLite; 1 } or plan skip_all => 'DBD::SQLite is not installed' }

# A bound that is not a whole number is an unknown limit: the domain does not load. Behind
# that, no write goes through the relationship and none creates a parent whose rows it counts.
# A nested write that is compiled from the domain names the domain instead of the graph.

my $JSON = JSON::PP->new->canonical->allow_nonref;

sub table {
    my ( $name, %more ) = @_;
    my %on = ( insertable => JSON::PP::true(), updatable => JSON::PP::true() );
    return {
        schema_version => 1, name => $name, schemas => {}, joins => {},
        source => { source_table => $name, primary_key => 'id', fields => [qw(id parent_id note)],
            columns => { id => { type => 'integer' }, parent_id => { type => 'integer' }, note => { type => 'string' } } },
        writes => { operations => { map { ( $_ => { enabled => JSON::PP::true() } ) } qw(insert update delete) },
            fields => { map { ( $_ => {%on} ) } qw(id parent_id note) }, %more },
    };
}

sub document {
    my ($settings) = @_;
    return table( 'parents', relationships => { children => {
        writable => JSON::PP::true(), cardinality => 'many', ownership => 'owned', allowed_ops => [qw(insert update delete)],
        parent_key => 'id', child_key => 'parent_id', strategy => 'sync', delete_missing => JSON::PP::true(), identity_fields => ['id'],
        domain => table('children'), %$settings } } );
}

sub database {
    my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } );
    $dbh->do($_) for 'CREATE TABLE parents (id INTEGER PRIMARY KEY, parent_id INTEGER, note TEXT)',
      'CREATE TABLE children (id INTEGER PRIMARY KEY, parent_id INTEGER, note TEXT)',
      q{INSERT INTO parents VALUES (1, NULL, 'old')}, q{INSERT INTO children VALUES (10, 1, 'a'), (11, 1, 'b')};
    return $dbh;
}

sub nested {
    my ( $engine, $kind, $set ) = @_;
    my $operation = Selecto::Write::Operation->new( $engine->domain->as_contract )->$kind($set);
    $operation = $operation->filter( [ id => 1 ] ) if $kind eq 'update';
    my $command = $operation->compile( context => $engine->write_context, storage_backend => 'sqlite' )->{command};
    return $command->isa('Selecto::Write::Graph') ? $engine->execute_graph($command) : $engine->execute_write($command);
}

sub graph {
    my ( $engine, $root ) = @_;
    return $engine->execute_graph( Selecto::Write::Graph->new( nodes => [
        { id => 'root', command => $root },
        map { { id => "child$_", command => Selecto::Write::Command->new( operation => 'insert', relation => 'children', assignments => { id => $_, note => 'n' } ),
            bindings => [ { field => 'parent_id', from => 'root', key => 'id' } ] } } 12 .. 14 ] ) );
}

my @unkeyed = map { { note => 'n' } } 1 .. 3;
my $create = sub { Selecto::Write::Command->new( operation => 'insert', relation => 'parents', assignments => { id => 2, note => 'new' } ) };
my $change = sub { Selecto::Write::Command->new( operation => 'update', relation => 'parents', assignments => { note => 'new' }, predicate => Selecto::Expression->eq( id => 1 ), expected_cardinality => [ exactly => 1 ] ) };
my %WAYS   = (
    nested        => sub { nested( $_[0], insert => { id => 2, children => \@unkeyed } ) },
    sync          => sub { nested( $_[0], update => { note => 'new', children => \@unkeyed } ) },
    graph         => sub { graph( $_[0], $create->() ) },
    'graph added' => sub { graph( $_[0], $change->() ) },
    flat          => sub { $_[0]->execute_write( $create->() ) },
    batch         => sub { $_[0]->execute_batch( Selecto::Write::Batch->new( $create->() ) ) },
);

for my $key (qw(min_items max_items max_rows max_mutations)) {
    for my $place (qw(relationship write)) {
        next if $key eq ( $place eq 'write' ? 'max_rows' : 'max_mutations' );    # each has one place
        for my $bound ( '"two"', 'null', '2.5', 'true', '[2]', '-1' ) {
            my $settings = $JSON->decode( $place eq 'write' ? qq({"write": {"$key": $bound}}) : qq({"$key": $bound}) );
            for my $way ( sort keys %WAYS ) {
                next if $key =~ /\Amax_[rm]/ && $way =~ /\A(?:flat|batch)\z/;    # these count the rows of a nested write
                my $label  = "$key in $place $bound, $way";
                my $domain = eval { RefusedOnLoad::any( $JSON->encode( document($settings) ) ) };
                if ( !$domain ) {
                    is blessed($@) ? $@->code : $@, 'invalid_field_rules', "$label: does not load";
                    next;
                }
                my $dbh    = database();
                my $before = $dbh->selectrow_array('SELECT total_changes()');
                my $engine = Selecto::Engine->new( domain => $domain, adapter => Selecto->adapter( 'sqlite', dbh => $dbh ) );
                my $done   = eval { $WAYS{$way}->($engine); 1 };
                my $error  = $@;
                like $done ? 'stored' : blessed($error) ? $error->code : $error, qr/\Ainvalid_(?:graph|domain)\z/, $label;
                is $dbh->selectrow_array('SELECT total_changes()'), $before, "$label: nothing changes";
            }
        }
    }
}

# A readable bound counts, in a graph that the host builds too. The new parent gets three
# rows, the stored one has two: what is added to those is not counted, so it is refused.
for my $case (
    [ max_items => 3, 1, 0 ], [ max_items => 2, 0, 0 ], [ min_items => 3, 1, 1 ], [ min_items => 4, 0, 1 ], [ min_items => 6, 0, 0 ],
    [ max_rows  => 3, 1, 0 ], [ max_rows => 2, 0, 0 ], [ max_mutations => 3, 1, 1 ], [ max_mutations => 2, 0, 0 ]
  )
{
    my ( $key, $bound, %stored ) = ( @$case[ 0, 1 ], nested => $case->[2], graph => $case->[2], 'graph added' => $case->[3] );
    for my $way ( sort keys %stored ) {
        my $dbh    = database();
        my $flags  = { $key => $bound };
        my $domain = document( $key eq 'max_mutations' ? { write => $flags } : $flags );
        my $engine = Selecto::Engine->new( domain => Selecto::Domain->parse( $JSON->encode($domain) ), adapter => Selecto->adapter( 'sqlite', dbh => $dbh ) );
        my $done   = eval { $WAYS{$way}->($engine); 1 };
        is $done ? 'stored' : blessed($@) ? $@->code : $@, $stored{$way} ? 'stored' : 'invalid_graph', "$key $bound, $way" or diag( blessed($@) ? $@->message : $@ );
    }
}
done_testing;
