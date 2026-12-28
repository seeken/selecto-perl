use 5.034;
use strict;
use warnings;
use Test::More;
use DBI                     ();
use JSON::PP                ();
use Scalar::Util            qw(blessed);
use Selecto;
use Selecto::Expression     ();
use Selecto::Write          ();
use Selecto::Write::Operation ();

BEGIN { eval { require DBD::SQLite; 1 } or plan skip_all => 'DBD::SQLite is not installed' }

# A bound that is not a valid whole number is refused at domain parse time.
# Valid min_items, max_items, and max_changes bounds are enforced across
# nested operations and explicit write graphs.

my $JSON = JSON::PP->new->canonical->allow_nonref;

sub document {
    my ($settings) = @_;
    return {
        schema_version => 3,
        name           => 'parents',
        source         => {
            source_table => 'parents',
            rows         => 'shared',
            primary_key  => 'id',
            field_order  => [qw(id parent_id note)],
            columns      => {
                id        => { type => 'integer', write => ['insert'] },
                parent_id => { type => 'integer', write => [ 'insert', 'update' ] },
                note      => { type => 'string',  write => [ 'insert', 'update' ] },
            },
            associations => {
                children => {
                    to          => 'children',
                    on          => { id => 'parent_id' },
                    join        => 'left',
                    cardinality => 'many',
                    owned       => JSON::PP::true,
                    write       => [qw(insert update delete)],
                    left_out    => 'delete',
                    identity    => ['id'],
                    %$settings,
                },
            },
        },
        schemas => {
            children => {
                source_table => 'children',
                rows         => 'shared',
                primary_key  => 'id',
                field_order  => [qw(id parent_id note)],
                columns      => {
                    id        => { type => 'integer', write => ['insert'] },
                    parent_id => { type => 'integer' },
                    note      => { type => 'string',  write => [ 'insert', 'update' ] },
                },
            },
        },
        writes => {
            insert => { returning => ['id'] },
            update => { returning => ['id'] },
            delete => {},
        },
    };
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
    my $operation = Selecto::Write::Operation->new( $engine->domain->as_document )->$kind($set);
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
);

for my $key (qw(min_items max_items max_changes)) {
    for my $bound ( '"two"', 'null', '2.5', 'true', '[2]', '-1' ) {
        my $settings = $JSON->decode(qq({"$key": $bound}));
        my $label    = "$key $bound";
        my $domain   = eval { Selecto::Domain->parse( $JSON->encode( document($settings) ) ) };
        is( $domain ? 'loaded' : blessed($@) ? $@->code : "$@", 'invalid_domain', "$label: refused on load" );
    }
}

# A readable bound counts, in a graph that the host builds too. The new parent gets three
# rows, the stored one has two: what is added to those is not counted, so it is refused.
for my $case (
    [ max_items   => 3, 1, 0 ], [ max_items   => 2, 0, 0 ],
    [ min_items   => 3, 1, 1 ], [ min_items   => 4, 0, 1 ], [ min_items => 6, 0, 0 ],
    [ max_changes => 3, 1, 1 ], [ max_changes => 2, 0, 0 ],
  )
{
    my ( $key, $bound, %stored ) = ( @$case[ 0, 1 ], nested => $case->[2], graph => $case->[2], 'graph added' => $case->[3] );
    for my $way ( sort keys %stored ) {
        my $dbh    = database();
        my $domain = document( { $key => $bound } );
        my $engine = Selecto::Engine->new( domain => Selecto::Domain->parse( $JSON->encode($domain) ), adapter => Selecto->adapter( 'sqlite', dbh => $dbh ) );
        my $done   = eval { $WAYS{$way}->($engine); 1 };
        is $done ? 'stored' : blessed($@) ? $@->code : $@, $stored{$way} ? 'stored' : 'invalid_graph', "$key $bound, $way" or diag( blessed($@) ? $@->message : $@ );
    }
}
done_testing;
