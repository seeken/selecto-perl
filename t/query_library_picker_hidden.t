use 5.034;
use strict;
use warnings;
use Test::More;
use DBI      ();
use JSON::PP ();
use Selecto;
use Selecto::Domain;
use Selecto::Domain::Overlay;
use Selecto::Engine;
use Selecto::QueryLibrary;

sub orders_v3 {
    return {
        schema_version => 3,
        name           => 'Orders',
        source         => {
            source_table => 'orders',
            rows         => 'shared',
            primary_key  => 'id',
            columns      => {
                id       => { type => 'integer' },
                status   => { type => 'string' },
                late     => { type => 'boolean' },
                option_1 => { type => 'string' },
                option_2 => { type => 'string' },
                option_3 => { type => 'string' },
            },
        },
        query_library => {
            segments => {
                open => {
                    label   => 'Open orders',
                    filters => [ [ 'eq', 'status', 'open' ] ],
                },
                late => {
                    label   => 'Late orders',
                    filters => [ [ 'eq', 'late', JSON::PP::true ] ],
                },
                option_1_unset => {
                    label         => 'Option 1 unassigned',
                    filters       => [ [ 'is_null', 'option_1' ] ],
                    picker_hidden => JSON::PP::true,
                },
                option_2_unset => {
                    label         => 'Option 2 unassigned',
                    filters       => [ [ 'is_null', 'option_2' ] ],
                    picker_hidden => JSON::PP::true,
                },
                option_3_unset => {
                    label         => 'Option 3 unassigned',
                    filters       => [ [ 'is_null', 'option_3' ] ],
                    picker_hidden => JSON::PP::true,
                },
            },
            projections => {
                compact => {
                    fields        => [ 'id', 'status' ],
                    picker_hidden => JSON::PP::true,
                },
            },
            orderings => {
                by_id => {
                    order_by      => [ [ 'id', 'asc' ] ],
                    picker_hidden => JSON::PP::true,
                },
            },
            views => {
                unassigned_opt3 => {
                    label         => 'Missing option 3',
                    segments      => ['option_3_unset'],
                    projection    => 'compact',
                    ordering      => 'by_id',
                    picker_hidden => JSON::PP::true,
                },
            },
        },
    };
}

my $domain = Selecto::Domain->parse( orders_v3() );
isa_ok( $domain, 'Selecto::Domain', 'domain with picker_hidden query_library entries parses' );
my $segs = Selecto::QueryLibrary->definitions( $domain, 'segments' );
ok( !$segs->{open}{picker_hidden},          'open is visible in picker' );
ok( $segs->{option_3_unset}{picker_hidden}, 'option_3_unset is picker_hidden' );

# Overlay adding picker_hidden to an existing base segment is accepted
my $overlaid = Selecto::Domain::Overlay->compose(
    orders_v3(),
    {
        query_library => {
            segments => {
                late => { picker_hidden => JSON::PP::true },
            },
        },
    }
);
isa_ok( $overlaid, 'Selecto::Domain', 'overlay adding picker_hidden to base segment is accepted' );
ok( Selecto::QueryLibrary->definitions( $overlaid, 'segments' )->{late}{picker_hidden},
    'base segment late is now picker_hidden after overlay' );

# Overlay putting picker_hidden on an unknown segment is refused
my $bad_ok = eval {
    Selecto::Domain::Overlay->compose(
        orders_v3(),
        {
            query_library => {
                segments => {
                    no_such_segment => { picker_hidden => JSON::PP::true },
                },
            },
        }
    );
    1;
};
ok( !$bad_ok, 'overlay setting picker_hidden on unknown segment is refused' );

# Non-boolean picker_hidden is refused
my $bad_type_doc = orders_v3();
$bad_type_doc->{query_library}{segments}{open}{picker_hidden} = 'yes';
ok( !eval { Selecto::Domain->parse($bad_type_doc); 1 }, 'non-boolean picker_hidden is refused' );

# Hidden segment still applies cleanly in live SQLite query execution
my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1 } );
$dbh->do('CREATE TABLE orders (id INTEGER PRIMARY KEY, status TEXT, late INTEGER, option_1 TEXT, option_2 TEXT, option_3 TEXT)');
$dbh->do(q{INSERT INTO orders VALUES (1, 'open', 0, 'A', 'B', NULL), (2, 'open', 1, 'A', 'B', 'C'), (3, 'closed', 0, NULL, 'B', NULL)});

my $engine = Selecto::Engine->new(
    domain  => $domain,
    adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ),
);
my $q = Selecto::QueryLibrary->apply_segment( $domain, $engine->query->select('id')->order_by('id'), 'option_3_unset' );
is_deeply( $engine->all($q)->{rows}, [ [1], [3] ], 'picker_hidden segment applies by id' );

done_testing;
