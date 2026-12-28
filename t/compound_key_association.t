use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Scalar::Util qw(blessed);
use lib 't/lib';
use Selecto;
use Selecto::API::EngineHandler ();
use Selecto::Domain ();
use Selecto::Engine ();
use Selecto::Expression;
use TestPostgreSQL ();

# An association may lead to a table whose primary key is several columns. It
# is joined on its related key, as any other; the whole key orders its rows.
plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };
my $E = 'Selecto::Expression';

sub contract {
    my (%o) = @_;
    return {
        schema_version => 3,
        name => 'Orders',
        source => {
            source_table => 'ck_orders',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id name)],
            columns => {
                id => {
                    type => 'integer',
                },
                name => {
                    type => 'string',
                },
            },
            associations => {
                lines => {
                    to => 'lines',
                    on => { id => 'order_id' },
                    join => 'left',
                    cardinality => 'many',
                },
            },
        },
        schemas => {
            lines => {
                source_table => 'ck_lines',
                rows => 'shared',
                primary_key => $o{key} // [qw(order_id line_no)],
                field_order => [qw(order_id line_no sku)],
                columns => {
                    order_id => {
                        type => 'integer',
                    },
                    line_no => {
                        type => 'integer',
                    },
                    sku => {
                        type => 'string',
                    },
                },
            },
        },
    };
}

sub code_of {
    my ($code) = @_;
    return 'ok' if eval { $code->(); 1 };
    return blessed($@) && $@->isa('Selecto::Error') ? $@->code : "died: $@";
}

subtest 'the domain' => sub {
    my $domain = Selecto::Domain->parse( contract() );
    my $lines  = $domain->resolve_association('lines')->{association};
    is $lines->cardinality, 'many', 'explicit to-many cardinality';
    my $key = $lines->target_primary_key;
    is_deeply $key, [qw(order_id line_no)], 'the key in its order';
    push @$key, 'sku';
    is_deeply $lines->target_primary_key, [qw(order_id line_no)], 'as a copy';
    is_deeply( Selecto::Domain->parse( $domain->as_document )->resolve_association('lines')->{association}->target_primary_key,
        [qw(order_id line_no)], 'also in the exported document' );
    is_deeply( Selecto::Domain->parse( contract( key => 'line_no' ) )->resolve_association('lines')->{association}->target_primary_key,
        'line_no', 'a single field key' );
    is code_of( sub { Selecto::Domain->parse( contract( key => $_ ) ) } ), 'invalid_domain', "refused: " . ( join( ',', @$_ ) || 'none' )
      for [], ['line_no'], [qw(order_id order_id)], [qw(order_id nothing)];
};

my @backends = ( [ sqlite => sub {
    return DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
} ] );
push @backends, [ postgresql => sub { TestPostgreSQL->connect } ] if TestPostgreSQL->configured;

for my $backend (@backends) {
    my ( $name, $connect ) = @$backend;
    subtest $name => sub {
        my $dbh = $connect->();
        $dbh->do($_) for 'CREATE TEMPORARY TABLE ck_orders (id integer PRIMARY KEY, name text)',
          'CREATE TEMPORARY TABLE ck_lines (order_id integer, line_no integer, sku text, PRIMARY KEY (order_id, line_no))',
          q{INSERT INTO ck_orders VALUES (1, 'one'), (2, 'two'), (3, 'none')},
          q{INSERT INTO ck_lines VALUES (1, 3, 'c'), (1, 1, 'a'), (1, 2, 'a'), (2, 1, 'b')};
        my $engine = Selecto::Engine->new( domain => Selecto::Domain->parse( contract() ),
            adapter => Selecto->adapter( $name => ( dbh => $dbh ) ) );
        my $rows = sub { $engine->all( $_[0] )->{rows} };

        is_deeply $rows->( $engine->query->select( 'id', 'lines.line_no', 'lines.sku' )->order_by('id')->order_by('lines.line_no') ),
          [ [ 1, 1, 'a' ], [ 1, 2, 'a' ], [ 1, 3, 'c' ], [ 2, 1, 'b' ], [ 3, undef, undef ] ], 'joined';
        is_deeply $rows->( $engine->query->select('id')->where( $E->eq( 'lines.sku', 'b' ) ) ), [ [2] ], 'filtered';
        is_deeply $rows->( $engine->query->select( 'id', $E->related_collection( 'lines', ['line_no'] )->as('lines') )->order_by('id') ),
          [ [ 1, [ map { { line_no => $_ } } 1 .. 3 ] ], [ 2, [ { line_no => 1 } ] ], [ 3, [] ] ], 'a collection in the order of the key';
        is_deeply $rows->( $engine->query->select( 'id', $E->related_collection( 'lines', [ 'sku', 'line_no' ],
            order_by => [ [ sku => 'desc' ] ], limit => 2 )->as('lines') )->where( $E->eq( id => 1 ) ) ),
          [ [ 1, [ { sku => 'c', line_no => 3 }, { sku => 'a', line_no => 1 } ] ] ], 'a limited one, equal values in the order of the key';

        my $document = Selecto::API::EngineHandler->new->query( $engine,
            { select => [ 'id', [ 'lines.sku', 'lines.line_no' ] ], order_by => [ { field => 'id' } ], row_format => 'objects' } );
        is_deeply [ map { [ map { $_->{'lines.line_no'} } @{ $_->{lines} } ] } @{ $document->{rows} } ], [ [ 1, 2, 3 ], [1], [] ],
          'a subtable of the API in the order of the key';
        is code_of( sub { $engine->all( $engine->query->select('name')->retarget('lines') ) } ), 'invalid_query',
          'a retarget needs a key of one field';
    };
}
done_testing;
