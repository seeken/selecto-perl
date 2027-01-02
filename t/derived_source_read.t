use lib 't/lib';
use 5.034;
use strict;
use warnings;
use Test::More;
use Selecto;
use Selecto::Domain;
use Selecto::Engine;
use Selecto::Expression;
use TestDatabases;

# An exists, a related collection and an association aggregate may be all that
# reads a derived or a VALUES table. The query must define it for them, just as
# for a join.
my $x       = 'Selecto::Expression';
my %integer = ( type => 'integer' );
my %string  = ( type => 'string' );
my $domain  = {
    schema_version => 3,
    name           => 'orders',
    source         => {
        source_table => 'derived_read_orders',
        rows         => 'shared',
        primary_key  => 'id',
        columns      => {
            id   => {%integer},
            kind => {%integer},
            most => { %integer, computed => { kind => 'association_aggregate', association => 'top', function => 'max', field => 'size' } },
        },
        associations => {
            kind_name => { to => 'kinds',       cardinality => 'one',  join => 'left', on => { kind => 'code' } },
            top       => { to => 'top_lines',   cardinality => 'many', join => 'left', on => { id   => 'order_id' } },
            total     => { to => 'line_totals', cardinality => 'one',  join => 'left', on => { id   => 'order_id' } },
        },
    },
    schemas => {
        lines => {
            source_table => 'derived_read_lines',
            rows         => 'shared',
            primary_key  => 'id',
            columns      => { map { $_ => {%integer} } qw(id order_id size) },
        },
        top_lines => {
            primary_key => 'id',
            columns     => { map { $_ => {%integer} } qw(id order_id size) },
            query       => {
                from     => 'lines', select => [qw(id order_id size)], where => [ [ 'lt', 'size', 100 ] ],
                per      => ['order_id'], order_by => [ [ 'size', 'desc' ], [ 'id', 'asc' ] ], limit => 1,
            },
        },
        line_totals => {
            primary_key => 'order_id',
            columns     => { order_id => {%integer}, lines => {%integer} },
            query       => {
                from => 'lines', select => [ 'order_id', { aggregate => 'count', as => 'lines' } ], group_by => ['order_id'],
            },
        },
        kinds => {
            primary_key => 'code',
            columns     => { code => {%integer}, label => {%string} },
            values      => [ { code => 1, label => 'Alpha' }, { code => 3, label => 'Gamma' } ],
        },
    },
};
my %asks = (
    'exists over a query' => [
        sub { $_[0]->select('id')->where( $x->exists( 'top', $x->gt( 'size', 6 ) ) ) }, [ [2] ] ],
    'exists over groups' => [
        sub { $_[0]->select('id')->where( $x->exists( 'total', $x->gt( 'lines', 1 ) ) ) }, [ [1] ] ],
    'exists over values' => [
        sub { $_[0]->select('id')->where( $x->exists( 'kind_name', $x->eq( 'label', 'Alpha' ) ) ) }, [ [1], [3] ] ],
    'not exists' => [
        sub { $_[0]->select('id')->where( $x->not( $x->exists('total') ) ) }, [ [3] ] ],
    'several at once' => [
        sub { $_[0]->select( 'id', 'total.lines' )->where( $x->exists('top') )->where( $x->exists('kind_name') ) }, [ [ 1, 3 ] ] ],
    'a collection' => [
        sub { $_[0]->select( 'id', $x->related_collection( 'top', ['size'] )->as('top') ) },
        [ [ 1, [ { size => 6 } ] ], [ 2, [ { size => 7 } ] ], [ 3, [] ] ] ],
    'an aggregate' => [ sub { $_[0]->select( 'id', 'most' ) }, [ [ 1, 6 ], [ 2, 7 ], [ 3, undef ] ] ],
);

for my $name ( TestDatabases::names() ) {
    subtest $name => sub {
        my $dbh = TestDatabases::connect_to($name);
        my @drop = map { "DROP TABLE IF EXISTS derived_read_$_" } qw(orders lines);
        $dbh->do($_) for (
            @drop,
            'CREATE TABLE derived_read_orders (id INTEGER, kind INTEGER)',
            'CREATE TABLE derived_read_lines (id INTEGER, order_id INTEGER, size INTEGER)',
            'INSERT INTO derived_read_orders VALUES (1, 1), (2, 2), (3, 1)',
            'INSERT INTO derived_read_lines VALUES (1, 1, 5), (2, 1, 6), (3, 2, 7), (4, 1, 100)',
        );
        my $engine = Selecto::Engine->new(
            domain  => Selecto::Domain->parse( $domain, strict => 1 ),
            adapter => Selecto->adapter( $name => ( dbh => $dbh ) ),
        );
        for my $ask ( sort keys %asks ) {
            # MySQL and MariaDB have no association_aggregate.
            next if $ask eq 'an aggregate' && $name =~ /\Am/;
            my ( $build, $expected ) = @{ $asks{$ask} };
            my $result = eval { $engine->all( $build->( $engine->query )->order_by('id') ) };
            diag "$ask: $@" unless $result;
            my $rows = $result && [ map { [ map { defined && !ref && /\A[0-9]+\z/ ? 0 + $_ : $_ } @$_ ] } @{ $result->{rows} } ];
            is_deeply $rows, $expected, $ask;
        }
        $dbh->do($_) for @drop;
        $dbh->disconnect;
    };
}

done_testing;
