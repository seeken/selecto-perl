use lib 't/lib';
use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Selecto::Domain;
use Selecto::DuckDB;
use Selecto::Engine;
use Selecto::Expression;
use Selecto::PostgreSQL;
use Selecto::SQLite;
use TestPostgreSQL;

# A quote shows the setting of its customer for one group, and the table holds
# several such settings. unique_by checks writes and chooses nothing on a read;
# a derived table with per, order_by and limit 1 leaves one row for each key.
my $x = 'Selecto::Expression';

sub contract {
    my ( $order_by, $plain ) = @_;
    my $setting = {
        to          => $plain ? 'customer_settings' : 'current_settings',
        cardinality => $plain ? 'many'              : 'one',
        join        => 'left',
        where       => [ [ 'eq', 'group_id', 4 ] ],
    };
    my %columns = (
        id        => { type => 'integer' },
        client_id => { type => 'integer' },
        group_id  => { type => 'integer' },
        terms     => { type => 'string' },
    );
    return {
        schema_version => 3,
        name           => 'quotes',
        source         => {
            source_table => 'quotes',
            rows         => 'shared',
            primary_key  => 'id',
            columns      => {
                id          => { type => 'integer' },
                customer_id => { type => 'integer' },
                amount      => { type => 'integer' },
            },
            associations => {
                customer => {
                    to => 'customers', cardinality => 'one', join => 'left', on => { customer_id => 'client_id' },
                },
                setting => { %$setting, on => { customer_id => 'client_id' } },
            },
        },
        schemas => {
            customers => {
                source_table => 'customers',
                rows         => 'shared',
                primary_key  => 'client_id',
                columns      => {
                    client_id => { type => 'integer' },
                    name      => { type => 'string' },
                },
                associations => { setting => { %$setting, on => { client_id => 'client_id' } } },
            },
            customer_settings => {
                source_table => 'customer_settings',
                rows         => 'shared',
                primary_key  => 'id',
                columns      => { %columns, priority => { type => 'integer' } },
            },
            (
                $plain ? () : (
                    current_settings => {
                        primary_key => [ 'client_id', 'group_id' ],
                        columns     => \%columns,
                        query       => {
                            from     => 'customer_settings',
                            select   => [qw(id client_id group_id terms)],
                            per      => [ 'client_id', 'group_id' ],
                            order_by => $order_by,
                            limit    => 1,
                        },
                    }
                )
            ),
        },
    };
}

my $by_priority = [ [ 'priority', 'desc' ], [ 'id', 'asc' ] ];

sub values_of {
    my ($rows) = @_;
    return [ map { [ map { defined($_) && /\A-?[0-9]+(?:\.0+)?\z/ ? 0 + $_ : $_ } @$_ ] } @$rows ];
}

my %connect = (
    sqlite => sub {
        return DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } );
    },
    postgresql => sub { return TestPostgreSQL->connect },
    duckdb     => sub {
        return DBI->connect( 'dbi:DuckDB:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } );
    },
);
my %missing = (
    ( TestPostgreSQL->configured ? () : ( postgresql => 'SELECTO_PERL_TEST_POSTGRES_URL is not set' ) ),
    ( eval { require DBD::DuckDB; 1 } ? () : ( duckdb => 'DBD::DuckDB is not installed' ) ),
);
my %adapter = ( sqlite => 'Selecto::SQLite', postgresql => 'Selecto::PostgreSQL', duckdb => 'Selecto::DuckDB' );

for my $backend (qw(sqlite postgresql duckdb)) {
    subtest $backend => sub {
        plan skip_all => $missing{$backend} if $missing{$backend};
        my $dbh = $connect{$backend}->();
        $dbh->do($_) for (
            'CREATE TEMP TABLE quotes (id INTEGER, customer_id INTEGER, amount INTEGER)',
            'CREATE TEMP TABLE customers (client_id INTEGER, name TEXT)',
            'CREATE TEMP TABLE customer_settings (id INTEGER, client_id INTEGER, group_id INTEGER, priority INTEGER, terms TEXT)',
            'INSERT INTO quotes VALUES (1, 1, 100), (2, 1, 50), (3, 2, 25), (4, 3, 10), (5, 4, 5), (6, NULL, 1)',
            q{INSERT INTO customers VALUES (1, 'Ash'), (2, 'Birch'), (3, 'Cedar'), (4, 'Dogwood')},
            # Customer 1 has three settings for group 4, two of them of the same
            # priority. Customer 3 has one for another group only, customer 4 none.
            q{INSERT INTO customer_settings VALUES
                (13, 1, 4, 5, 'net 90'), (11, 1, 4, 1, 'net 30'), (12, 1, 4, 5, 'net 60'),
                (14, 1, 9, 9, 'cash'), (15, 2, 4, 1, 'net 10'), (16, 3, 9, 1, 'cash')},
        );
        my $engine_for = sub {
            return Selecto::Engine->new(
                domain  => Selecto::Domain->parse( contract(@_), strict => 1 ),
                adapter => $adapter{$backend}->new( dbh => $dbh, temporary_relations => 1 ),
            );
        };
        my $rows = sub {
            my ( $engine, $query ) = @_;
            my $result = eval { $engine->all($query) };
            diag $@ unless $result;
            return $result ? values_of( $result->{rows} ) : undef;
        };

        my $plain = $engine_for->( undef, 1 );
        is_deeply $rows->(
            $plain, $plain->query->select( $x->count, $x->count_field('setting.id'), $x->sum('amount') )
          ),
          [ [ 10, 7, 491 ] ], 'a plain join repeats quotes and inflates their sum';

        my $engine = $engine_for->($by_priority);
        for my $path (qw(setting customer.setting)) {
            is_deeply $rows->( $engine, $engine->query->select( 'id', "$path.id", "$path.terms" )->order_by('id') ),
              [
                [ 1, 12, 'net 60' ], [ 2, 12, 'net 60' ], [ 3, 15, 'net 10' ],
                [ 4, undef, undef ], [ 5, undef, undef ], [ 6, undef, undef ],
              ],
              "$path: each quote once, with the first setting in the declared order";
            is_deeply $rows->(
                $engine, $engine->query->select( $x->count, $x->count_field("$path.id"), $x->sum('amount') )
              ),
              [ [ 6, 3, 191 ] ], "$path: the count and the sum are those of the quotes";
            my @pages = map {
                $rows->(
                    $engine,
                    $engine->query->select( 'id', "$path.id" )->order_by('id')->limit(2)->offset( 2 * $_ )
                )
            } 0 .. 3;
            is_deeply \@pages,
              [ [ [ 1, 12 ], [ 2, 12 ] ], [ [ 3, 15 ], [ 4, undef ] ], [ [ 5, undef ], [ 6, undef ] ], [] ],
              "$path: pages neither repeat nor lose a quote";
        }
        is_deeply $rows->( $engine, $engine->query->select( 'id', 'setting.id' )->where( $x->eq( 'setting.terms', 'net 60' ) )->order_by('id') ),
          [ [ 1, 12 ], [ 2, 12 ] ], 'a filter sees the chosen setting';
        is_deeply $rows->( $engine, $engine->query->select('id')->where( $x->eq( 'setting.terms', 'net 90' ) ) ),
          [], 'and not one that was passed over';

        for my $case (
            [ 'the other direction', [ [ 'priority', 'asc' ],  [ 'id', 'asc' ] ],  11 ],
            [ 'the tie-breaker',     [ [ 'priority', 'desc' ], [ 'id', 'desc' ] ], 13 ],
          )
        {
            my ( $name, $order_by, $chosen ) = @$case;
            my $other = $engine_for->($order_by);
            is_deeply $rows->( $other, $other->query->select('setting.id')->where( $x->eq( 'id', 1 ) ) ),
              [ [$chosen] ], "$name decides";
        }
        $dbh->disconnect;
    };
}

# Without limit 1 two rows could have the key, and the checker says so.
{
    my $document = contract($by_priority);
    $document->{schemas}{current_settings}{query}{limit} = 2;
    my $codes = [ map { $_->{code} } @{ Selecto::Domain::V3::Check->check_raw($document) } ];
    is_deeply $codes, ['derived_key_not_unique'], 'a derived table that may repeat its key is refused';
}

done_testing;
