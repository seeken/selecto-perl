use 5.034;
use strict;
use warnings;
use utf8;
use Test::More;
use B        ();
use DBI      ();
use JSON::PP ();
use Selecto;
use Selecto::Domain;
use Selecto::BoundedQuery;
use Selecto::Engine;
use Selecto::Expression;

# Engine reads return a related collection as an array reference of hash
# references on every adapter, typed as top-level columns of the same declared
# type: integers as numbers, decimals as their exact text, booleans as 1 or 0,
# nested collections decoded too, an empty collection as []. SQLite always
# runs; PostgreSQL, MySQL, MariaDB and DuckDB run when configured.

my $x = 'Selecto::Expression';
my @backends = ( [ sqlite => sub {
    DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
        { RaiseError => 1, PrintError => 0, AutoCommit => 1, sqlite_unicode => 1 } );
} ] );
if ( my $url = $ENV{SELECTO_PERL_TEST_POSTGRES_URL} ) {
    push @backends, [ postgresql => sub {
        require Selecto::Certification;
        my ( $dsn, $user, $password ) = Selecto::Certification::_connection_parts($url);
        my $dbh = DBI->connect( $dsn, $user, $password,
            { RaiseError => 1, PrintError => 0, AutoCommit => 1, pg_enable_utf8 => 1 } );
        $dbh->do('SET client_min_messages TO warning');
        return $dbh;
    } ] if eval { require DBD::Pg; 1 };
}
for my $spec ( [ mysql => 'SELECTO_PERL_TEST_MYSQL_URL' ],
    [ mariadb => 'SELECTO_PERL_TEST_MARIADB_URL' ] )
{
    my ( $kind, $env ) = @$spec;
    my $url = $ENV{$env};
    next unless defined($url) && length($url)
      && eval { require DBD::MariaDB; require Selecto::Certification; 1 };
    push @backends, [ $kind => sub {
        my ( $dsn, $user, $password ) =
          Selecto::Certification::_connection_parts( $url, $kind );
        my $dbh = DBI->connect( $dsn, $user, $password,
            { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
        $dbh->do(q{SET time_zone = '+00:00'});
        return $dbh;
    } ];
}
push @backends, [ duckdb => sub {
    DBI->connect( 'dbi:DuckDB:dbname=:memory:', '', '',
        { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
} ] if eval { require DBD::DuckDB; 1 };

my %DECIMAL = (
    sqlite     => 'NUMERIC',
    postgresql => 'NUMERIC(18,2)',
    mysql      => 'DECIMAL(18,2)',
    mariadb    => 'DECIMAL(18,2)',
    duckdb     => 'DECIMAL(18,2)',
);
my %BOOLEAN = ( sqlite => 'INTEGER' );

my $domain = Selecto::Domain->new(
    name => 'Collection_values',
    label => 'Collection values',
    table => 'cv_parents',
    rows => 'shared',
    fields => { id => 'integer', name => 'string' },
    associations => {
        children => {
            table => 'cv_children',
            fields => {
                id => 'integer', parent_id => 'integer', label => 'string',
                qty => 'integer', price => 'decimal', active => 'boolean',
            },
            owner_key => 'id',
            related_key => 'parent_id',
            cardinality => 'many',
            associations => {
                details => {
                    table => 'cv_details',
                    fields => { id => 'integer', child_id => 'integer', note => 'string' },
                    owner_key => 'id',
                    related_key => 'child_id',
                    cardinality => 'many',
                    rows => 'shared',
                },
            },
            rows => 'shared',
        },
    },
);

sub integer_value {
    my ($value) = @_;
    my $flags = B::svref_2object( \$value )->FLAGS;
    return !ref($value) && ( $flags & B::SVf_IOK ) && !( $flags & B::SVf_POK );
}

sub string_value {
    my ($value) = @_;
    my $flags = B::svref_2object( \$value )->FLAGS;
    return !ref($value) && ( $flags & B::SVf_POK )
      && !( $flags & ( B::SVf_IOK | B::SVf_NOK ) );
}

sub collection_query {
    my ($engine) = @_;
    return $engine->query->select(
        'id',
        $x->related_collection(
            'children',
            [ 'id', 'label', 'qty', 'price', 'active',
                { key => 'details',
                  expression => $x->related_collection( 'children.details', ['note'] ) } ],
            ( $engine->adapter->supports('ordered_related_collections')
                  || $engine->adapter->name eq 'postgresql'
                ? ( order_by => [ [ 'id', 'asc' ] ] )
                : () ),
        )->as('children'),
    )->order_by('id');
}

for my $backend (@backends) {
    my ( $name, $connect ) = @$backend;
    subtest $name => sub {
        my $dbh = $connect->();
        $dbh->do("DROP TABLE IF EXISTS $_") for qw(cv_details cv_children cv_parents);
        $dbh->do('CREATE TABLE cv_parents (id INTEGER PRIMARY KEY, name VARCHAR(40))');
        $dbh->do( 'CREATE TABLE cv_children (id INTEGER PRIMARY KEY, parent_id INTEGER, '
              . "label VARCHAR(40), qty INTEGER, price $DECIMAL{$name}, active "
              . ( $BOOLEAN{$name} // 'BOOLEAN' ) . ')' );
        $dbh->do('CREATE TABLE cv_details (id INTEGER PRIMARY KEY, child_id INTEGER, note VARCHAR(40))');
        $dbh->do(q{INSERT INTO cv_parents VALUES (1, 'one'), (2, 'none')});
        my $true  = $name eq 'sqlite' ? 1 : 'TRUE';
        my $false = $name eq 'sqlite' ? 0 : 'FALSE';
        $dbh->do( q{INSERT INTO cv_children VALUES }
              . qq{(10, 1, 'crate', 2, 12.50, $true), }
              . qq{(11, 1, 'strap', 10, 0.10, $false), }
              . qq{(12, 1, 'ü-label', 1, NULL, NULL)} );
        $dbh->do(q{INSERT INTO cv_details VALUES (100, 10, 'fragile')});

        my $engine = Selecto::Engine->new(
            domain  => $domain,
            adapter => Selecto->adapter( $name => ( dbh => $dbh ) ),
        );
        my $expected = [
            [ 1, [
                { id => 10, label => 'crate', qty => 2, price => '12.5', active => 1,
                  details => [ { note => 'fragile' } ] },
                { id => 11, label => 'strap', qty => 10, price => '0.1', active => 0,
                  details => [] },
                { id => 12, label => "\x{fc}-label", qty => 1, price => undef, active => undef,
                  details => [] },
            ] ],
            [ 2, [] ],
        ];
        my @canonical = $name eq 'postgresql' ? ( canonical_values => 1 ) : ();
        my $result = $engine->all( collection_query($engine), @canonical );
        my @rows = map { [ $_->[0], [ sort { $a->{id} <=> $b->{id} } @{ $_->[1] } ] ] }
          @{ $result->{rows} };
        is_deeply \@rows, $expected, 'collections decode to arrays of hashes';
        my $crate = $rows[0][1][0];
        ok integer_value( $crate->{qty} ), 'child integer is a Perl number';
        ok integer_value( $crate->{id} ),  'child key is a Perl number';
        ok string_value( $crate->{price} ), 'child decimal is a string, never a float';
        ok string_value( $crate->{label} ), 'child text is a string';
        is ref( $rows[1][1] ), 'ARRAY', 'an empty collection is an empty array';

        if ( $engine->adapter->supports('stream') ) {
            my $stream = $engine->stream( collection_query($engine), @canonical );
            my @streamed;
            while ( my $row = $stream->next ) {
                push @streamed, [ $row->[0], [ sort { $a->{id} <=> $b->{id} } @{ $row->[1] } ] ];
            }
            is_deeply \@streamed, $expected, 'streamed rows decode collections too';
        }

        if ( $engine->adapter->can('bounded_result_statement')
            && ( $name eq 'postgresql'
                || $engine->adapter->supports('bounded_related_collections') ) )
        {
            my $flat = $engine->query->select(
                'id',
                $x->related_collection( 'children', [ 'id', 'label', 'qty', 'price', 'active' ],
                    order_by => [ [ 'id', 'asc' ] ] )->as('children'),
            )->order_by('id');
            my $bounded = Selecto::BoundedQuery->all( $engine, $flat, @canonical );
            my $want = [ map {
                [ $_->[0], [ map { my %c = %$_; delete $c{details}; \%c } @{ $_->[1] } ] ]
            } @$expected ];
            is_deeply $bounded->{rows}, $want, 'bounded reads type collections the same way';
            ok integer_value( $bounded->{rows}[0][1][0]{qty} ), 'bounded child integer is a number';
        }

        my $text = $engine->all( collection_query($engine), collection_json => 1 );
        ok !ref( $text->{rows}[0][1] ) && $text->{rows}[0][1] =~ /\A\s*\[/,
          'collection_json => 1 keeps the database JSON text';
        if ( $name eq 'sqlite' ) {
            my ( $crate, $strap, $label ) =
              sort { $a->{id} <=> $b->{id} } @{ JSON::PP->new->decode( $text->{rows}[0][1] ) };
            ok JSON::PP::is_bool( $crate->{active} ) && $crate->{active}, 'the JSON text has a true';
            ok JSON::PP::is_bool( $strap->{active} ) && !$strap->{active}, 'the JSON text has a false';
            is $label->{active}, undef, 'the JSON text has a null, not the text null';
            my $flags = $engine->query->select( 'id',
                $x->related_values( 'children', 'active',
                    order_by => [ [ 'id', 'asc' ] ] )->as('flags') )->order_by('id');
            is_deeply $engine->all($flags)->{rows}, [ [ 1, [ 1, 0, undef ] ], [ 2, [] ] ],
              'a list of boolean values keeps false and null';
        }

        if ( $name ne 'sqlite' ) {
            $dbh->do(q{UPDATE cv_children SET price = 1234567890123456.78 WHERE id = 10});
            my $wide = $engine->all( collection_query($engine), @canonical );
            my ($child) = grep { $_->{id} == 10 } @{ $wide->{rows}[0][1] };
            is $child->{price}, '1234567890123456.78', 'a wide decimal keeps every digit';
        }

        if ( $name eq 'postgresql' ) {
            my $raw = $engine->all( collection_query($engine) );
            my ($child) = grep { $_->{id} == 11 } @{ $raw->{rows}[0][1] };
            is $child->{price}, '0.10', 'driver values keep the decimal scale, as top-level decimals do';
            my $export = $engine->all( collection_query($engine), export_scalars => 1 );
            ($child) = grep { $_->{id} == 10 } @{ $export->{rows}[0][1] };
            ok JSON::PP::is_bool( $child->{active} ) && $child->{active},
              'export scalars keep JSON booleans';
            ($child) = grep { $_->{id} == 11 } @{ $export->{rows}[0][1] };
            is $child->{price}, '0.10', 'export scalars keep the decimal scale';
        }
        $dbh->do("DROP TABLE IF EXISTS $_") for qw(cv_details cv_children cv_parents);
    };
}

subtest 'aggregates and unknown expressions are left alone' => sub {
    my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
        { RaiseError => 1, PrintError => 0, AutoCommit => 1, sqlite_unicode => 1 } );
    $dbh->do('CREATE TABLE cv_parents (id INTEGER PRIMARY KEY, name TEXT)');
    $dbh->do('CREATE TABLE cv_children (id INTEGER PRIMARY KEY, parent_id INTEGER, label TEXT, qty INTEGER, price NUMERIC, active INTEGER)');
    $dbh->do('CREATE TABLE cv_details (id INTEGER PRIMARY KEY, child_id INTEGER, note TEXT)');
    $dbh->do(q{INSERT INTO cv_parents VALUES (1, 'one')});
    $dbh->do(q{INSERT INTO cv_children VALUES (10, 1, 'crate', 2, 12.5, 1), (11, 1, 'strap', 3, 1, 0)});
    my $engine = Selecto::Engine->new( domain => $domain,
        adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ) );
    my $rows = $engine->all( $engine->query->select( 'id',
        $x->related_collection( 'children', ['qty'], aggregate => 'sum' )->as('total'),
        $x->related_collection( 'children',
            [ { key => 'trimmed', expression => $x->trim('children.label') } ] )->as('labels'),
    ) )->{rows};
    is $rows->[0][1], 5, 'a related aggregate stays a scalar';
    is_deeply [ sort map { $_->{trimmed} } @{ $rows->[0][2] } ], [ 'crate', 'strap' ],
      'computed child expressions keep their decoded JSON value';

    my $labels = sub {
        $x->related_collection( 'children', ['label'] )->as('labels');
    };
    my $union = $engine->query->select( 'id', $labels->() )
      ->union( $engine->query->select( 'id', $labels->() ) );
    my $set = $engine->all($union)->{rows};
    is_deeply [ sort map { $_->{label} } @{ $set->[0][1] } ], [ 'crate', 'strap' ],
      'set operations decode collections their operands select alike';
    my $mixed = $engine->query->select( 'id', $labels->() )
      ->union( $engine->query->select( 'id', 'name' ) );
    ok !ref( $engine->all($mixed)->{rows}[0][1] ),
      'a column that is not a collection in every operand stays as returned';
};

subtest 'JSON text a driver returns as UTF-8 bytes' => sub {

    # Without sqlite_unicode, DBD::SQLite binds and returns UTF-8 bytes.
    my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
        { RaiseError => 1, PrintError => 0, AutoCommit => 1, sqlite_unicode => 0 } );
    $dbh->do('CREATE TABLE cv_parents (id INTEGER PRIMARY KEY, name TEXT)');
    $dbh->do('CREATE TABLE cv_children (id INTEGER PRIMARY KEY, parent_id INTEGER, label TEXT, qty INTEGER, price NUMERIC, active INTEGER)');
    $dbh->do(q{INSERT INTO cv_parents VALUES (1, 'one')});
    my $label = "\x{fc}-label \x{1F4E6}";
    $dbh->do( 'INSERT INTO cv_children VALUES (10, 1, ?, 2, 1, 1)', undef,
        do { my $bytes = $label; utf8::encode($bytes); $bytes } );
    my $engine = Selecto::Engine->new( domain => $domain,
        adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ) );
    my $rows = $engine->all( $engine->query->select( 'id',
        $x->related_collection( 'children', ['label'] )->as('labels') ) )->{rows};
    is_deeply $rows->[0][1], [ { label => $label } ], 'child strings are characters';
};

done_testing;
