use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Selecto;
use Selecto::Domain;
use Selecto::Engine;
use Selecto::Expression;

# BM25 weighs a word by the rows of the whole table that have it, so a rank tells one
# tenant what the others wrote. The search itself is limited to the tenant.
my $x = 'Selecto::Expression';

sub engine {
    my ( $tenant, $others ) = @_;
    my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
        { RaiseError => 1, PrintError => 0, sqlite_unicode => 1 } );
    my $adapter = Selecto->adapter( sqlite => ( dbh => $dbh ) );
    plan skip_all => 'connected SQLite lacks FTS5' unless $adapter->supports('text_search');
    $dbh->do('CREATE TABLE notes (id INTEGER PRIMARY KEY, tenant_id INTEGER, body TEXT)');
    $dbh->do(q{CREATE VIRTUAL TABLE notes_fts USING fts5(body, content='notes', content_rowid='id')});
    my @rows = ( [ 1, 7, 'merger plan' ], [ 2, 7, 'lunch plan' ],
        map { [ 10 + $_, 8, $others ? 'merger' : 'x' ] } 1 .. 20 );
    $dbh->do( 'INSERT INTO notes VALUES (?, ?, ?)', undef, @$_ ) for @rows;
    $dbh->do(q{INSERT INTO notes_fts(notes_fts) VALUES('rebuild')});
    return Selecto::Engine->new(
        domain => Selecto::Domain->parse( {
            schema_version => 3,
            name => 'Notes',
            source => {
                source_table => 'notes',
                primary_key => 'id',
                rows => ($tenant ? { tenant => 'tenant_id' } : 'shared'),
                field_order => [qw(id tenant_id body)],
                columns => {
                    id => {
                        type => 'integer',
                    },
                    tenant_id => {
                        type => 'integer',
                    },
                    body => {
                        type => 'string',
                    },
                },
                fts5_index => { table => 'notes_fts', key => 'id' },
            },
        } ),
        adapter => $adapter,
        ( $tenant ? ( scope => { tenant => 7 } ) : () )
    );
}

sub answer {
    my ( $engine, $query ) = @_;
    my $rows = eval { $engine->all($query)->{rows} };
    my $error = $@;
    return $rows // ( ref($error) ? $error->code : $error );
}

for my $others ( 0, 1 ) {
    my $engine = engine( 1, $others );
    my $found  = $x->text_search( ['body'], 'merger' );
    is_deeply answer( $engine, $engine->query->select('id')->where($found) ), [ [1] ],
        'the search finds the rows of the tenant';
    my $rank = $x->text_rank( ['body'], 'merger' );
    is answer( $engine, $engine->query->select( 'id', $rank )->where($found) ),
        'unsupported_feature', 'a selected rank is refused';
    is answer( $engine, $engine->query->select('id')->where($found)->order_by( $rank, 'desc' ) ),
        'unsupported_feature', 'so is an order by rank';
}

my $shared = engine( 0, 1 );
is scalar @{ answer( $shared, $shared->query->select( 'id', $x->text_rank( ['body'], 'merger' ) )
            ->where( $x->text_search( ['body'], 'merger' ) ) ) },
    21, 'a table without a tenant has ranks';

done_testing;
