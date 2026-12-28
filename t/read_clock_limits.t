use 5.034;
use strict;
use warnings;
use DBI ();
use Test::More;
use Selecto;
use Selecto::Limits;
use lib 't/lib';
use TestPostgreSQL;

# A read compiles first without a clock. What that costs, and whether the
# statement is kept, must not move the limits of a caller's read.

my $x = 'Selecto::Expression';

sub domain {
    my ( $count, @chain ) = @_;
    my @fields = ( 'id', map { "c$_" } 1 .. $count );
    my %schemas = (
        listed => {
            values      => [ map { { vid => $_ } } 1 .. 40 ],
            primary_key => 'vid',
            field_order => ['vid'],
            columns     => { vid => { type => 'integer' } },
        },
    );
    my %assocs = (
        listed => {
            to          => 'listed',
            on          => { id => 'vid' },
            join        => 'left',
            cardinality => 'one',
        },
    );
    my $prev = 'source';
    for my $name (@chain) {
        $schemas{$name} = {
            query       => { from => $prev, select => ['id'] },
            primary_key => 'id',
            field_order => ['id'],
            columns     => { id => { type => 'integer' } },
        };
        $assocs{$name} = {
            to          => $name,
            on          => { id => 'id' },
            join        => 'inner',
            cardinality => 'one',
        };
        $prev = $name;
    }
    return Selecto::Domain->parse( {
        schema_version => 3,
        name           => 'Limits',
        source         => {
            source_table => 'pf_limits',
            rows         => 'shared',
            primary_key  => 'id',
            field_order  => \@fields,
            columns      => {
                map { ( $_ => { type => 'integer' } ) } @fields,
            },
            associations => \%assocs,
        },
        schemas => \%schemas,
    } );
}

my $small = domain( 5, qw(inner outer) );

my %queries = (
    plain                                 => sub { $_[0]->query->select( 'id', 'c1' ) },
    'a filter tree'                       => sub { $_[0]->query->select('id')->where( $x->any( $x->eq( 'id', 1 ), $x->all( $x->eq( 'c1', 2 ), $x->not( $x->eq( 'c2', 3 ) ) ) ) ) },
    'a derived table inside a derived table' => sub { $_[0]->query->select( 'id', 'outer.id' ) },
    'values in both operands'             => sub {
        my $read = $_[0]->query->select( 'id', 'listed.vid' );
        $read->union_all( $_[0]->query->select( 'id', 'listed.vid' ) );
    },
);

# MySQL and MariaDB only compile here, for a server of this version.
package TestReadClock::Version {
    sub selectrow_array { return $_[1] =~ /\ASET STATEMENT / ? '11.4.5-MariaDB' : '8.4.5' }
}

sub connection {
    my ($backend) = @_;
    return bless { AutoCommit => 1 }, 'TestReadClock::Version' if $backend =~ /\A(?:mysql|mariadb)\z/;
    return TestPostgreSQL->connect if $backend eq 'postgresql';
    my $driver = $backend eq 'duckdb' ? 'DuckDB' : 'SQLite';
    return DBI->connect( "dbi:$driver:dbname=:memory:", '', '', { RaiseError => 1, PrintError => 0 } );
}

sub adapter {
    my ( $backend, $db ) = @_;
    return Selecto->adapter( $backend => dbh => $db, $backend =~ /\A(?:postgresql|duckdb)\z/ ? ( temporary_relations => 1 ) : () );
}

sub engine {
    my ( $adapter, %limits ) = @_;
    return Selecto::Engine->new(
        domain  => $small,
        adapter => $adapter,
        limits  => Selecto::Limits->new(%limits),
    );
}

# Find the exact minimal limit value for a query on a given adapter/zone by
# binary search, and verify that limit compiles while limit-1 is refused, and
# that changing the zone only shifts max_state_bytes by the zone-name length.
sub minimal_limit {
    my ( $adapter, $query_fn, $limit, $hi ) = @_;
    my $lo = 1;
    while ( $lo < $hi ) {
        my $mid = int( ( $lo + $hi ) / 2 );
        my $e   = engine( $adapter, $limit => $mid );
        if ( eval { $e->compile( $query_fn->($e) ); 1 } ) {
            $hi = $mid;
        }
        else {
            $lo = $mid + 1;
        }
    }
    return $lo;
}

for my $backend (qw(sqlite postgresql duckdb mysql mariadb)) {
    subtest $backend => sub {
        plan skip_all => 'SELECTO_PERL_TEST_POSTGRES_URL is not configured'
          if $backend eq 'postgresql' && !TestPostgreSQL->configured;
        plan skip_all => 'DBD::DuckDB unavailable'
          if $backend eq 'duckdb' && !eval { require DBD::DuckDB; 1 };
        my $db      = connection($backend);
        my $adapter = adapter( $backend, $db );
        my $zoned   = $backend =~ /\A(?:postgresql|duckdb)\z/;

        my ($longest) = grep { eval { $db->do("SET TIME ZONE '$_'"); 1 } }
          'America/Argentina/ComodRivadavia', 'America/North_Dakota/New_Salem' if $zoned;
        die "$backend knows neither long zone name\n" if $zoned && !defined $longest;

        $db->do("SET TIME ZONE 'UTC'") if $zoned;
        my %baseline;
        for my $name ( sort keys %queries ) {
            my $nodes = minimal_limit( $adapter, $queries{$name}, 'max_expression_nodes', 2000 );
            my $depth = minimal_limit( $adapter, $queries{$name}, 'max_expression_depth', 100 );
            my $bytes = minimal_limit( $adapter, $queries{$name}, 'max_state_bytes',      10000 ) - length('UTC');
            $baseline{$name} = [ $nodes, $depth, $bytes ];
        }

        for my $zone ( 'UTC', $zoned ? ( 'America/Denver', $longest ) : () ) {
            $db->do("SET TIME ZONE '$zone'") if $zoned;
            for my $name ( sort keys %queries ) {
                my ( $nodes, $depth, $bytes ) = @{ $baseline{$name} };
                my %edge = (
                    max_expression_nodes => $nodes,
                    max_expression_depth => $depth,
                    max_state_bytes      => $bytes + length($zone),
                );
                for my $limit ( sort keys %edge ) {
                    my ( $at, $below ) = map {
                        my $e = engine( $adapter, $limit => $_ );
                        eval { $e->compile( $queries{$name}->($e) ); 1 }
                          ? 'compiles'
                          : ref($@) ? $@->code . ': ' . $@->message : $@;
                    } $edge{$limit}, $edge{$limit} - 1;
                    is $at, 'compiles', "$zone, $name: $limit $edge{$limit} is enough";
                    like $below, qr/\Ainvalid_query: .* exceeds its resource limit\z/, 'and one less is refused';
                }
            }
        }
        return unless ref($db) eq 'DBI::db';

        # A long chain of derived tables over a wide domain, under the default limits.
        $db->do( 'CREATE TEMP TABLE pf_limits (id INTEGER PRIMARY KEY, ' . join( ', ', map { "c$_ INTEGER" } 1 .. 200 ) . ')' );
        $db->do('INSERT INTO pf_limits (id) VALUES (1)');
        my $chain = Selecto::Engine->new(
            domain  => domain( 200, map { "m$_" } 1 .. 10 ),
            adapter => $adapter,
        );
        is_deeply eval { $chain->all( $chain->query->select( 'id', 'm10.id' ) )->{rows} } // "$@",
          [ [ 1, 1 ] ],
          'ten chained derived tables over 200 columns fit the default limits';
        $db->disconnect;
    };
}
done_testing;
