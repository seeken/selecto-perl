use 5.034;
use strict;
use warnings;
use feature qw(signatures);
no warnings qw(experimental::signatures);

use Test::More;
use DBI ();
use JSON::PP ();
use Selecto ();
use Selecto::API::Spa ();
use Selecto::Domain ();
use Selecto::Engine ();
use Selecto::PostgreSQL ();
use Selecto::SQLite ();
use lib 't/lib';
use TestPostgreSQL ();
use TestSelecto;

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

{
    package SpySQLiteAdapter;
    use Mojo::Base 'Selecto::SQLite', -signatures;
    has query_log => sub { [] };
    sub execute_query ( $self, $statement, @rest ) {
        push @{ $self->query_log }, $statement->sql;
        return $self->SUPER::execute_query( $statement, @rest );
    }
    sub reset_log ($self) { $self->query_log( [] ) }
}

{
    # Subclass of Selecto::PostgreSQL that compiles real PostgreSQL SQL
    # (GROUP BY ROLLUP (...) + GROUPING (...)) and executes the equivalent
    # query against a local SQLite engine so native single-query ROLLUP
    # behavior is verified even without an external PostgreSQL server.
    package SpyPostgreSQLAdapter;
    use Mojo::Base 'Selecto::PostgreSQL', -signatures;
    has query_log     => sub { [] };
    has sqlite_engine => undef;
    has last_query    => undef;

    sub supports ( $self, $feature ) {
        return 1 if "$feature" eq 'canonical_values';
        return $self->SUPER::supports($feature);
    }

    sub compile ( $self, $domain, $query, %options ) {
        $self->last_query($query);
        return $self->SUPER::compile( $domain, $query, %options );
    }

    sub execute_query ( $self, $statement, %options ) {
        push @{ $self->query_log }, $statement->sql;
        my $q = $self->last_query;
        return $self->sqlite_engine->all( $q, %options );
    }

    sub reset_log ($self) { $self->query_log( [] ) }
    BEGIN { $INC{'SpyPostgreSQLAdapter.pm'} = __FILE__ }
}

{
    # Same PostgreSQL SQL compiler, but opting into native ROLLUP for
    # all-additive requests so tests can compare additive vs native paths.
    package SpyNativeRollupAdapter;
    use Mojo::Base 'SpyPostgreSQLAdapter', -signatures;
    sub prefers_additive_rollup ($self) { return 0; }
}

my $domain = Selecto::Domain->parse({
    schema_version => 3,
    domain_version => '1.0.0',
    name => 'Sales',
    source => {
        source_table => 'sales',
        rows => 'shared',
        primary_key => 'id',
        field_order => [qw(id region category subcategory qty amount price active occurred_on tag)],
        columns => {
            id => {
                type => 'integer',
            },
            region => {
                type => 'string',
            },
            category => {
                type => 'string',
            },
            subcategory => {
                type => 'string',
            },
            qty => {
                type => 'integer',
            },
            amount => {
                type => 'decimal',
            },
            price => {
                type => 'integer',
            },
            active => {
                type => 'boolean',
                value_tones => [ { value => JSON::PP::false, tone => 'warning' } ],
            },
            occurred_on => {
                type => 'date',
            },
            tag => {
                type => 'string',
            },
        },
    },
});

my $dbh = DBI->connect(
    'dbi:SQLite:dbname=:memory:',
    '', '',
    { RaiseError => 1, PrintError => 0, AutoCommit => 1 }
);
$dbh->do(<<'SQL');
CREATE TABLE sales (
    id INTEGER PRIMARY KEY,
    region TEXT,
    category TEXT,
    subcategory TEXT,
    qty INTEGER,
    amount NUMERIC,
    price INTEGER,
    active INTEGER,
    occurred_on TEXT,
    tag TEXT
)
SQL

# Includes:
# - real NULL keys at multiple levels (region NULL, category NULL, both NULL)
# - decimal values chosen to expose IEEE-754 drift (0.10 + 0.20 = 0.3, not 0.30000000000000004)
# - NULL numeric values (for sum / sum+ignoreNulls / min / max / count parity)
# - overlapping tag values across groups (for count_distinct non-additivity)
# - unequal group sizes (for avg non-additivity)
my @seed_rows = (
    [ 1,  'East', 'Books', 'Fiction',    2, '0.10', 10, 1, '2025-01-10', 'promo' ],
    [ 2,  'East', 'Books', 'NonFiction', 4, '0.20', 30, 0, '2025-01-20', 'promo' ],
    [ 3,  'East', 'Music', 'Jazz',       1, '1.50', undef, 1, '2025-02-05', 'vip' ],
    [ 4,  'West', 'Books', 'Fiction',    3, '2.25', 20, 1, '2025-02-15', 'promo' ],
    [ 5,  'West', undef,   'Misc',       5, '3.00', 40, 0, '2025-02-20', 'vip' ],
    [ 6,  undef,  'Books', 'Fiction',    6, '4.00', 50, 1, '2025-01-05', 'clearance' ],
    [ 7,  undef,  undef,   'Other',      7, undef,  undef, 0, '2025-02-25', 'promo' ],
    [ 8,  'West', 'Music', 'Rock',       2, '0.70', 15, 1, '2025-01-12', 'vip' ],
);
$dbh->do(
    'INSERT INTO sales VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
    undef, @$_
) for @seed_rows;

my @ops = qw(equals not_equals greater_than less_than in is_null is_not_null);
sub field_spec ( $id, $label, $type, @aggs ) {
    return {
        id                 => $id,
        label              => $label,
        type               => $type,
        selectable         => JSON::PP::true,
        sortable           => JSON::PP::true,
        groupable          => JSON::PP::true,
        aggregatable       => JSON::PP::true,
        filterOperators    => [@ops],
        aggregateFunctions => \@aggs,
    };
}

my $descriptor = {
    schema        => 'selecto.spa.domain-descriptor/v1',
    schemaVersion => 1,
    id            => 'sales',
    name          => 'Sales',
    source        => 'sales',
    primaryKey    => 'id',
    fields        => [
        field_spec( 'source.id',          'ID',          'integer', qw(count count_distinct sum avg min max) ),
        field_spec( 'source.region',      'Region',      'text',    qw(count count_distinct min max) ),
        field_spec( 'source.category',    'Category',    'text',    qw(count count_distinct min max) ),
        field_spec( 'source.subcategory', 'Subcategory', 'text',    qw(count count_distinct min max) ),
        field_spec( 'source.qty',         'Qty',         'integer', qw(count count_distinct sum avg min max) ),
        field_spec( 'source.amount',      'Amount',      'decimal', qw(count count_distinct sum avg min max) ),
        field_spec( 'source.price',       'Price',       'integer', qw(count count_distinct sum avg min max) ),
        field_spec( 'source.active',      'Active',      'boolean', qw(count true_count false_count true_percentage) ),
        field_spec( 'source.occurred_on', 'Date',        'date',    qw(count min max) ),
        field_spec( 'source.tag',         'Tag',         'text',    qw(count count_distinct min max) ),
    ],
};

my $sqlite_spy = SpySQLiteAdapter->new( dbh => $dbh );
my $sqlite_engine = Selecto::Engine->new( domain => $domain, adapter => $sqlite_spy );
my $sqlite_spa = Selecto::API::Spa->new(
    domains => [ { descriptor => $descriptor, engine => $sqlite_engine } ],
    limits  => { aggregates => 12 },
);

my $pg_spy = SpyPostgreSQLAdapter->new(
    dbh           => TestSelecto::DBH->new,
    sqlite_engine => Selecto::Engine->new(
        domain  => $domain,
        adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ),
    ),
);
my $pg_engine = Selecto::Engine->new( domain => $domain, adapter => $pg_spy );
my $pg_spa = Selecto::API::Spa->new(
    domains => [ { descriptor => $descriptor, engine => $pg_engine } ],
    limits  => { aggregates => 12 },
);

my $native_spy = SpyNativeRollupAdapter->new(
    dbh           => TestSelecto::DBH->new,
    sqlite_engine => Selecto::Engine->new(
        domain  => $domain,
        adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ),
    ),
);
my $native_engine = Selecto::Engine->new( domain => $domain, adapter => $native_spy );
my $native_spa = Selecto::API::Spa->new(
    domains => [ { descriptor => $descriptor, engine => $native_engine } ],
    limits  => { aggregates => 12 },
);

sub req ( $state, %extra ) {
    return {
        schema   => 'selecto.spa.query-request/v1',
        domainId => 'sales',
        view     => 'aggregate',
        state    => $state,
        filters  => { conjunction => 'and', items => [] },
        page     => { number => 1, size => 100 },
        %extra,
    };
}

sub post ( $spa, $body ) {
    return $spa->request( { method => 'POST', path => '/api/selecto/query', body => $body } );
}

subtest 'field tones and paginated ancestor measures' => sub {
    my ($active) = grep { $_->{id} eq 'source.active' } @{ $sqlite_spa->descriptor('sales')->{fields} };
    is_deeply $active->{metadata}{valueTones}, [ { value => JSON::PP::false, tone => 'warning' } ],
      'boolean tone is published with its original value';
    my $state = {
        groupBy => [ qw(source.region source.category source.subcategory) ],
        rollup => JSON::PP::true,
        aggregates => [ { field => 'source.qty', function => 'sum', alias => 'qty_sum' } ],
    };
    for my $api ( $sqlite_spa, $native_spa ) {
        my $full = post( $api, req($state) )->{json};
        my $rows = $full->{rows};
        my ($first) = grep { ( $rows->[$_]{'source.region'} // '' ) eq 'East' } 0 .. $#$rows;
        my $page = post( $api, req( $state, page => { number => $first + 1, size => 1 } ) )->{json};
        is_deeply $page->{rows}, [ $rows->[$first] ], 'one data row';
        is $page->{page}{totalRows}, scalar @$rows, 'page counts unchanged';
        is_deeply [ map { [ $_->{rollupLevel}, $_->{row}{qty_sum} ] } @{ $page->{rollupAncestors} } ],
          [ [ 2, 6 ], [ 1, 7 ] ], 'full Books and East totals on a split page';
        ok !exists $full->{rollupAncestors}, 'no duplicate measures on a complete page';
    }
};

subtest 'value tones keep typed false and zero through JSON' => sub {
    my $tone_domain = Selecto::Domain->parse({
        schema_version => 3,
        domain_version => '1.0.0',
        name           => 'Tones',
        source         => {
            source_table => 'tones',
            rows         => 'shared',
            primary_key  => 'id',
            field_order  => [qw(id active score code plain)],
            columns      => {
                id     => { type => 'integer' },
                active => {
                    type        => 'boolean',
                    value_tones => [
                        { value => JSON::PP::false, tone => 'warning' },
                        { value => JSON::PP::true,  tone => 'success' },
                    ],
                },
                score => {
                    type        => 'integer',
                    value_tones => [
                        { value => 0, tone => 'danger' },
                        { value => 5, tone => 'info' },
                    ],
                },
                code => {
                    type        => 'string',
                    value_tones => [ { value => '0', tone => 'neutral' }, { value => '', tone => 'info' } ],
                },
                plain => { type => 'string' },
            },
        },
    });
    my $spa = Selecto::API::Spa->new(
        domains => [ {
            descriptor => {
                schema        => 'selecto.spa.domain-descriptor/v1',
                schemaVersion => 1,
                id            => 'tones',
                name          => 'Tones',
                source        => 'tones',
                primaryKey    => 'id',
                fields        => [
                    field_spec( 'source.id',     'ID',     'integer', 'count' ),
                    field_spec( 'source.active', 'Active', 'boolean', 'count' ),
                    { %{ field_spec( 'source.score', 'Score', 'integer', 'count' ) }, metadata => { hint => 'kept' } },
                    field_spec( 'source.code',   'Code',   'text',    'count' ),
                    field_spec( 'source.plain',  'Plain',  'text',    'count' ),
                ],
            },
            engine => Selecto::Engine->new(
                domain => $tone_domain, adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ) ),
        } ],
    );

    # Compare the encoded bytes: is_deeply alone cannot tell false, 0 and "0" apart.
    my $json = JSON::PP->new->canonical;
    my $tones = sub ($published) {
        return { map { $_->{id} => $json->encode( $_->{metadata}{valueTones} ) }
              grep { $_->{metadata} && $_->{metadata}{valueTones} } @{ $published->{fields} } };
    };
    my $expected = {
        'source.active' => '[{"tone":"warning","value":false},{"tone":"success","value":true}]',
        'source.score'  => '[{"tone":"danger","value":0},{"tone":"info","value":5}]',
        'source.code'   => '[{"tone":"neutral","value":"0"},{"tone":"info","value":""}]',
    };
    is_deeply $tones->( $spa->descriptor('tones') ), $expected, 'descriptor keeps JSON types and declared order';
    my $wire = $json->decode( $json->encode( $spa->descriptor('tones') ) );
    is_deeply $tones->($wire), $expected, 'types survive a JSON round trip of the descriptor';
    my ($score) = grep { $_->{id} eq 'source.score' } @{ $wire->{fields} };
    is $score->{metadata}{hint}, 'kept', 'host metadata stays beside the tones';
};

# Every page of a three-level rollup, against totals worked out here from the
# fixture rows alone. Nothing expected is read from another API response.
subtest 'ancestors of every page equal independently calculated full groups' => sub {
    $dbh->do('CREATE TABLE paged_sales AS SELECT * FROM sales WHERE 0');

    # region, category, subcategory, qty, cents, active, tag. Groups are uneven;
    # NULL occurs at each level beside '' and '0', which are different keys.
    my @fixture = (
        [ undef,  undef,   undef,     3,     10,    0, 'keep' ],
        [ undef,  undef,   'Loose',   0,     20,    1, 'drop' ],
        [ undef,  'Books', 'Fiction', 7,     30,    0, 'keep' ],
        [ '',     '0',     'Odd',     2,     125,   1, 'keep' ],
        [ '',     undef,   'Odd',     4,     5,     0, 'drop' ],
        [ 'East', 'Books', undef,     1,     10,    1, 'keep' ],
        [ 'East', 'Books', 'Fiction', 2,     20,    0, 'drop' ],
        [ 'East', 'Books', 'Fiction', 9,     70,    1, 'keep' ],
        [ 'East', 'Books', 'Poetry',  5,     1,     0, 'drop' ],
        [ 'East', 'Books', 'Travel',  undef, undef, 0, 'keep' ],
        [ 'East', 'Games', 'Board',   0,     0,     0, 'drop' ],
        [ 'East', 'Music', 'Jazz',    6,     333,   1, 'keep' ],
        [ 'East', 'Music', 'Rock',    -6,    -333,  1, 'keep' ],
        [ 'West', undef,   'Misc',    8,     275,   0, 'keep' ],
        [ 'West', 'Books', 'Fiction', 11,    40,    1, 'drop' ],
        [ 'Zone', 'Toys',  'Blocks',  undef, undef, 1, 'drop' ],
    );
    my %column = ( region => 0, category => 1, subcategory => 2, qty => 3, active => 5 );
    my $fill = sub ($handle) {
        my $id = 0;
        $handle->do(
            'INSERT INTO paged_sales (id, region, category, subcategory, qty, amount, active, tag)'
              . ' VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
            undef, ++$id, @$_[ 0 .. 3 ], ( defined $_->[4] ? sprintf( '%.2f', $_->[4] / 100 ) : undef ), @$_[ 5, 6 ]
        ) for @fixture;
    };
    $fill->($dbh);

    my $source = Selecto::Domain->parse({
        schema_version => 3,
        domain_version => '1.0.0',
        name           => 'PagedSales',
        source         => {
            source_table => 'paged_sales',
            rows         => 'shared',
            primary_key  => 'id',
            field_order  => [qw(id region category subcategory qty amount active tag)],
            columns      => {
                id       => { type => 'integer' },
                qty      => { type => 'integer' },
                amount   => { type => 'decimal' },
                active   => { type => 'boolean' },
                map { $_ => { type => 'string' } } qw(region category subcategory tag),
            },
        },
    });
    my $sqlite = sub { Selecto->adapter( sqlite => ( dbh => $dbh ) ) };
    my $simulated = sub ($class) {
        return $class->new(
            dbh           => TestSelecto::DBH->new,
            sqlite_engine => Selecto::Engine->new( domain => $source, adapter => $sqlite->() ),
        );
    };
    my %paged_descriptor = (
        %$descriptor,
        fields => [ grep { $_->{id} !~ /\.(?:price|occurred_on)\z/ } @{ $descriptor->{fields} } ],
    );
    my $spa_for = sub ($adapter) {
        return Selecto::API::Spa->new(
            domains => [ {
                descriptor => \%paged_descriptor,
                engine     => Selecto::Engine->new( domain => $source, adapter => $adapter ),
            } ],
        );
    };

    my $show    = sub ($value) { defined $value ? "<$value>" : 'NULL' };
    my $address = sub (@keys) { join '/', scalar(@keys), map { $show->($_) } @keys };
    my $cents   = sub ($value) { defined $value ? sprintf( '%.0f', $value * 100 ) : undef };
    my @measures = (
        { field => 'source.id',     function => 'count', alias => 'n' },
        { field => 'source.qty',    function => 'sum',   alias => 'qty' },
        { field => 'source.qty',    function => 'count', alias => 'qty_n' },
        { field => 'source.amount', function => 'sum',   alias => 'amount' },
        { field => 'source.qty',    function => 'min',   alias => 'low' },
        { field => 'source.qty',    function => 'max',   alias => 'high' },
    );
    my @distinct = ( { field => 'source.tag', function => 'count_distinct', alias => 'tags' } );

    # Full totals of one group, by its leading keys.
    my $total = sub ( $rows, $groups, @keys ) {
        my $want    = $address->(@keys);
        my @members = grep {
            my $row = $_;
            $address->( map { $row->[ $column{ $groups->[$_] } ] } 0 .. $#keys ) eq $want
        } @$rows;
        my ( %sum, %tags );
        my @qty = sort { $a <=> $b } grep { defined } map { $_->[3] } @members;
        for my $row (@members) {
            $sum{qty}    += $row->[3] if defined $row->[3];
            $sum{amount} += $row->[4] if defined $row->[4];
            $tags{ $row->[6] } = 1;
        }
        return {
            n    => scalar(@members), qty_n => scalar(@qty),
            qty  => $sum{qty},        amount => $sum{amount},
            low  => $qty[0],          high   => $qty[-1],
            tags => scalar( keys %tags ),
        };
    };
    my $measured = sub ( $row, $with_tags ) {
        return { ( map { $_ => $row->{$_} } qw(n qty qty_n low high) ),
            amount => $cents->( $row->{amount} ), ( $with_tags ? ( tags => $row->{tags} ) : () ) };
    };

    my @paths = (
        [ 'SQLite additive',               $sqlite->(),                            [@measures] ],
        [ 'SQLite per-level fallback',     $sqlite->(),                            [ @measures, @distinct ] ],
        [ 'simulated PostgreSQL additive', $simulated->('SpyPostgreSQLAdapter'),   [@measures] ],
        [ 'simulated native ROLLUP',       $simulated->('SpyNativeRollupAdapter'), [ @measures, @distinct ] ],
    );
    my $live_dbh;
    if ( TestPostgreSQL->configured && eval { require DBD::Pg; 1 } ) {
        $live_dbh = TestPostgreSQL->connect;
        $live_dbh->do(<<'SQL');
CREATE TEMPORARY TABLE paged_sales (
    id INTEGER PRIMARY KEY, region TEXT, category TEXT, subcategory TEXT,
    qty INTEGER, amount NUMERIC(10, 2), active BOOLEAN, tag TEXT
)
SQL
        $fill->($live_dbh);
        my $live = sub { Selecto->adapter( postgresql => ( dbh => $live_dbh ) ) };
        push @paths,
          [ 'live PostgreSQL additive',      $live->(), [@measures] ],
          [ 'live PostgreSQL native ROLLUP', $live->(), [ @measures, @distinct ] ];
    }
    else {
        diag 'live PostgreSQL paging not run: SELECTO_PERL_TEST_POSTGRES_URL is not configured';
    }
    my @groupings = ( [qw(region category subcategory)], [qw(active qty region)] );
    my @subsets = (
        [ 'all rows', sub ($row) { 1 }, [] ],
        [
            'filtered', sub ($row) { $row->[6] eq 'keep' },
            [ { field => 'source.tag', operator => 'equals', value => 'keep' } ]
        ],
    );

    for my $path (@paths) {
        my ( $label, $adapter, $aggregates ) = @$path;
        my $spa       = $spa_for->($adapter);
        my $with_tags = @$aggregates > @measures;
        for my $groups (@groupings) {
            my @fields = map { "source.$_" } @$groups;
            for my $subset (@subsets) {
                my ( $subset_name, $keep, $items ) = @$subset;
                my @rows = grep { $keep->($_) } @fixture;

                # One row per distinct prefix at each level, and the grand total.
                my %prefix;
                for my $row (@rows) {
                    my @keys = map { $row->[ $column{$_} ] } @$groups;
                    $prefix{ $address->( @keys[ 0 .. $_ - 1 ] ) } = 1 for 0 .. 3;
                }
                my $count = keys %prefix;
                my ( @wrong, $split, $closed );
                for my $size ( 1 .. 5, 7, $count ) {
                    my %visible;
                    for my $number ( 1 .. int( ( $count + $size - 1 ) / $size ) ) {
                        my $at  = "size $size page $number";
                        my $res = post( $spa, req(
                            { groupBy => \@fields, rollup => JSON::PP::true, aggregates => $aggregates },
                            filters => { conjunction => 'and', items => $items },
                            page    => { number => $number, size => $size },
                        ) );
                        if ( $res->{status} != 200 ) { push @wrong, "$at: status $res->{status}"; next }
                        my $json = $res->{json};
                        push @wrong, "$at: totalRows $json->{page}{totalRows}, not $count"
                          if $json->{page}{totalRows} != $count;

                        my ( @page, %on_page );
                        for my $i ( 0 .. $#{ $json->{rows} } ) {
                            my $level = $json->{rowMeta}[$i]{rollupLevel};
                            my @keys  = map { $json->{rows}[$i]{$_} } @fields[ 0 .. $level - 1 ];
                            push @page, [ $level, \@keys, $json->{rows}[$i] ];
                            $on_page{ $address->(@keys) } = 1;
                            $visible{ $address->(@keys) }++;
                        }

                        # A subtotal follows its members, so every group around
                        # the last row that is not that row closes on a later page.
                        my ( $last_level, $last_keys ) = @{ $page[-1] };
                        my @want = map { [ $_, [ @$last_keys[ 0 .. $_ - 1 ] ] ] } reverse 1 .. $last_level - 1;
                        my @got  = map {
                            my $entry = $_;
                            [ $entry->{rollupLevel},
                                [ map { $entry->{row}{$_} } @fields[ 0 .. $entry->{rollupLevel} - 1 ] ], $entry->{row} ]
                        } @{ $json->{rollupAncestors} // [] };
                        $split++  if @want;
                        $closed++ if @want && grep { $_->[0] == 1 || $_->[0] == 2 } @page;

                        my $names = sub (@list) { join ' ', map { $address->( @{ $_->[1] } ) } @list };
                        push @wrong, "$at: ancestors [@{[ $names->(@got) ]}], not [@{[ $names->(@want) ]}]"
                          if $names->(@got) ne $names->(@want);
                        push @wrong, "$at: rollupAncestors is present but empty"
                          if !@want && exists $json->{rollupAncestors};
                        push @wrong, "$at: ancestor $_ is also a row of the page"
                          for grep { $on_page{$_} } map { $address->( @{ $_->[1] } ) } @got;
                        for my $entry ( @page, @got ) {
                            my ( $level, $keys, $row ) = @$entry;
                            my $expected = $total->( \@rows, $groups, @$keys );
                            my $actual   = $measured->( $row, $with_tags );
                            for my $name ( sort keys %$actual ) {
                                push @wrong, "$at: @{[ $address->(@$keys) ]} $name is "
                                  . $show->( $actual->{$name} ) . ', not ' . $show->( $expected->{$name} )
                                  if $show->( $actual->{$name} ) ne $show->( $expected->{$name} );
                            }
                            push @wrong, "$at: @{[ $address->(@$keys) ]} shows a key below its level"
                              if grep { defined $row->{$_} } @fields[ $level .. $#fields ];
                        }
                    }
                    push @wrong, "size $size: pages do not show every row exactly once"
                      if join( "\n", sort keys %visible ) ne join( "\n", sort keys %prefix )
                      || grep { $_ != 1 } values %visible;
                }
                my $name = "$label, @$groups, $subset_name";
                ok !@wrong, "$name: ancestors and rows equal the full groups"
                  or diag join "\n", @wrong[ 0 .. ( $#wrong < 9 ? $#wrong : 9 ) ];
                ok $split && $closed, "$name: covers split pages, also with a subtotal on the page";
            }
        }
    }
    $live_dbh->disconnect if $live_dbh;
};

subtest 'SQLite additive in-memory rollup runs in 1 query with exact parity' => sub {
    my $state = {
        groupBy    => [ 'source.region', 'source.category' ],
        rollup     => JSON::PP::true,
        aggregates => [
            { field => 'source.id',     function => 'count',       alias => 'n' },
            { field => 'source.qty',    function => 'sum',         alias => 'qty_sum' },
            { field => 'source.amount', function => 'sum',         alias => 'amt_sum' },
            { field => 'source.price',  function => 'sum',         alias => 'price_sum' },
            { field => 'source.price',  function => 'sum',         alias => 'price_sum_nz', ignoreNulls => JSON::PP::true },
            { field => 'source.qty',    function => 'min',         alias => 'qty_min' },
            { field => 'source.qty',    function => 'max',         alias => 'qty_max' },
            { field => 'source.active', function => 'true_count',  alias => 'active_t' },
            { field => 'source.active', function => 'false_count', alias => 'active_f' },
        ],
    };

    $sqlite_spy->reset_log;
    my $sqlite_res = post( $sqlite_spa, req($state) );
    is $sqlite_res->{status}, 200, 'SQLite additive 2-level rollup succeeds';
    is scalar( @{ $sqlite_spy->query_log } ), 1, 'SQLite additive 2-level rollup executes exactly 1 query';

    $pg_spy->reset_log;
    my $pg_res = post( $pg_spa, req($state) );
    is $pg_res->{status}, 200, 'PostgreSQL additive 2-level rollup succeeds';
    is scalar( @{ $pg_spy->query_log } ), 1, 'PostgreSQL additive 2-level rollup executes exactly 1 query';
    like $pg_spy->query_log->[0], qr/GROUP BY /, 'PostgreSQL emits plain GROUP BY for all-additive rollup';
    unlike $pg_spy->query_log->[0], qr/ROLLUP/i, 'PostgreSQL avoids GROUP BY ROLLUP for all-additive rollup';
    unlike $pg_spy->query_log->[0], qr/GROUPING\(/i, 'PostgreSQL omits GROUPING() on additive path';

    $native_spy->reset_log;
    my $native_res = post( $native_spa, req($state) );
    is $native_res->{status}, 200, 'Native-preferring 2-level rollup succeeds';
    is scalar( @{ $native_spy->query_log } ), 1, 'Native-preferring 2-level rollup executes exactly 1 query';
    like $native_spy->query_log->[0], qr/GROUP BY ROLLUP \(/, 'Native-preferring adapter emits native GROUP BY ROLLUP';
    like $native_spy->query_log->[0], qr/GROUPING\(/, 'Native-preferring adapter emits GROUPING() marker';
    unlike $native_spy->query_log->[0], qr/UNION ALL/, 'Native-preferring adapter does not emulate rollup with UNION ALL';

    # Exact parity between SQLite additive, PostgreSQL additive, and native ROLLUP.
    is_deeply $sqlite_res->{json}, $pg_res->{json},
        'SQLite additive rollup and PostgreSQL additive rollup produce identical response payloads';
    is_deeply $pg_res->{json}, $native_res->{json},
        'PostgreSQL additive rollup and native GROUP BY ROLLUP produce identical response payloads';

    my $rows = $sqlite_res->{json}{rows};
    my $meta = $sqlite_res->{json}{rowMeta};

    # Verify exact decimal sum without IEEE-754 float drift:
    # East/Books = 0.10 + 0.20 = 0.3; East/Music = 1.50; East subtotal = 1.8
    my ($east_books) = grep {
        defined( $_->{'source.region'} ) && $_->{'source.region'} eq 'East'
          && defined( $_->{'source.category'} ) && $_->{'source.category'} eq 'Books'
    } @$rows;
    is $east_books->{amt_sum}, '0.3', 'decimal sum of 0.10 + 0.20 has no float drift';
    is $east_books->{qty_sum}, 6, 'integer sum stays integer';

    my ($east_sub_idx) = grep {
        $meta->[$_]{rollupLevel} == 1
          && defined( $rows->[$_]{'source.region'} )
          && $rows->[$_]{'source.region'} eq 'East'
    } 0 .. $#$rows;
    ok defined($east_sub_idx), 'found East subtotal row';
    is $rows->[$east_sub_idx]{amt_sum}, '1.8', 'East subtotal decimal sum is exact (0.3 + 1.5 = 1.8)';
    is $rows->[$east_sub_idx]{qty_sum}, 7, 'East subtotal integer sum is 7';
    is $rows->[$east_sub_idx]{price_sum}, 40, 'East subtotal sum ignores NULL price';
    is $rows->[$east_sub_idx]{price_sum_nz}, 40, 'East subtotal sum with ignoreNulls is 40';
    is $rows->[$east_sub_idx]{qty_min}, 1, 'East subtotal min is 1';
    is $rows->[$east_sub_idx]{qty_max}, 4, 'East subtotal max is 4';
    is $rows->[$east_sub_idx]{active_t}, 2, 'East subtotal true_count is 2';
    is $rows->[$east_sub_idx]{active_f}, 1, 'East subtotal false_count is 1';
    is_deeply $meta->[$east_sub_idx], {
        rollupLevel => 1,
        rollupKind  => 'subtotal',
        drilldowns  => [ {
            columnId    => 'source.region',
            constraints => [ { field => 'source.region', operator => 'equals', value => 'East' } ],
        } ],
    }, 'East subtotal rowMeta matches exact contract';

    # Real NULL group keys vs subtotal NULL vs grand total:
    # For region=NULL:
    #   index 0: detail (NULL, NULL)  level=2
    #   index 1: detail (NULL, Books) level=2
    #   index 2: subtotal (NULL, undef) level=1
    is $meta->[0]{rollupLevel}, 2, 'real (NULL, NULL) detail row has level 2';
    is $meta->[0]{rollupKind}, 'detail', 'real (NULL, NULL) detail row is detail';
    is $rows->[0]{'source.region'}, undef, 'real (NULL, NULL) region is undef';
    is $rows->[0]{'source.category'}, undef, 'real (NULL, NULL) category is undef';
    is $rows->[0]{n}, 1, 'real (NULL, NULL) detail count is 1';
    is $rows->[0]{price_sum}, undef, 'all-NULL group sum is undef';
    is $rows->[0]{price_sum_nz}, 0, 'all-NULL group sum with ignoreNulls is 0';

    is $meta->[1]{rollupLevel}, 2, 'real (NULL, Books) detail row has level 2';
    is $rows->[1]{'source.region'}, undef, 'real (NULL, Books) region is undef';
    is $rows->[1]{'source.category'}, 'Books', 'real (NULL, Books) category is Books';

    is $meta->[2]{rollupLevel}, 1, 'NULL-region subtotal has level 1';
    is $meta->[2]{rollupKind}, 'subtotal', 'NULL-region subtotal is subtotal';
    is $rows->[2]{'source.region'}, undef, 'NULL-region subtotal region is undef';
    is $rows->[2]{'source.category'}, undef, 'NULL-region subtotal category is undef';
    is $rows->[2]{n}, 2, 'NULL-region subtotal combines both NULL-region groups';
    is $rows->[2]{qty_sum}, 13, 'NULL-region subtotal qty_sum is 6 + 7 = 13';
    is $rows->[2]{amt_sum}, '4', 'NULL-region subtotal decimal sum skips NULL detail sum';
    is_deeply $meta->[2]{drilldowns}, [ {
        columnId    => 'source.region',
        constraints => [ { field => 'source.region', operator => 'is_null' } ],
    } ], 'NULL-region subtotal uses an executable null predicate';

    # Replay the constraints as the explorer does, including a NULL child.
    for my $index ( 0, 1, 2 ) {
        my $constraints = $meta->[$index]{drilldowns}[0]{constraints};
        my $detail = post( $sqlite_spa, req(
            { selected => [qw(source.region source.category)] },
            view    => 'detail',
            filters => { conjunction => 'and', items => $constraints },
        ) );
        is $detail->{status}, 200, "drilldown from NULL group $index succeeds";
        is $detail->{json}{page}{totalRows}, $rows->[$index]{n}, "drilldown $index matches the group count";
    }

    # Grand total is last
    is $meta->[-1]{rollupLevel}, 0, 'grand total is last with level 0';
    is $meta->[-1]{rollupKind}, 'total', 'grand total kind is total';
    is_deeply $meta->[-1]{drilldowns}, [], 'grand total has empty drilldowns';
    is $rows->[-1]{n}, 8, 'grand total count is 8';
    is $rows->[-1]{qty_sum}, 30, 'grand total qty_sum is 30';
    is $rows->[-1]{amt_sum}, '11.75', 'grand total decimal sum is exact 11.75';
    is $rows->[-1]{active_t}, 5, 'grand total true_count is 5';
    is $rows->[-1]{active_f}, 3, 'grand total false_count is 3';
};

subtest '3-level rollup and groups-only rollup both execute in 1 query' => sub {
    my $state3 = {
        groupBy    => [ 'source.region', 'source.category', 'source.subcategory' ],
        rollup     => JSON::PP::true,
        aggregates => [
            { field => 'source.id',  function => 'count', alias => 'n' },
            { field => 'source.qty', function => 'sum',   alias => 'q' },
        ],
    };
    $sqlite_spy->reset_log;
    my $s3 = post( $sqlite_spa, req($state3) );
    is $s3->{status}, 200, 'SQLite 3-level rollup succeeds';
    is scalar( @{ $sqlite_spy->query_log } ), 1, 'SQLite 3-level additive rollup uses 1 query (not 4)';

    $pg_spy->reset_log;
    my $p3 = post( $pg_spa, req($state3) );
    is $p3->{status}, 200, 'PG 3-level rollup succeeds';
    is scalar( @{ $pg_spy->query_log } ), 1, 'PG 3-level additive rollup uses 1 query';
    unlike $pg_spy->query_log->[0], qr/ROLLUP/i, 'PG 3-level all-additive rollup omits ROLLUP';
    $native_spy->reset_log;
    my $n3 = post( $native_spa, req($state3) );
    is $n3->{status}, 200, 'Native 3-level rollup succeeds';
    like $native_spy->query_log->[0], qr/GROUP BY ROLLUP \(/, 'Native 3-level rollup uses GROUP BY ROLLUP';
    is_deeply $s3->{json}, $p3->{json}, '3-level rollup exact parity between SQLite and PG additive';
    is_deeply $p3->{json}, $n3->{json}, '3-level rollup exact parity between PG additive and native ROLLUP';

    my $groups_only = {
        groupBy    => [ 'source.region', 'source.category' ],
        rollup     => JSON::PP::true,
        aggregates => [],
    };
    $sqlite_spy->reset_log;
    my $sg = post( $sqlite_spa, req($groups_only) );
    is $sg->{status}, 200, 'SQLite groups-only rollup succeeds';
    is scalar( @{ $sqlite_spy->query_log } ), 1, 'SQLite groups-only rollup uses 1 query';

    $pg_spy->reset_log;
    my $pg = post( $pg_spa, req($groups_only) );
    is $pg->{status}, 200, 'PG groups-only rollup succeeds';
    is scalar( @{ $pg_spy->query_log } ), 1, 'PG groups-only rollup uses 1 query';
    unlike $pg_spy->query_log->[0], qr/ROLLUP/i, 'PG groups-only rollup omits ROLLUP';
    $native_spy->reset_log;
    my $ng = post( $native_spa, req($groups_only) );
    is_deeply $sg->{json}, $pg->{json}, 'groups-only rollup exact parity (SQLite vs PG)';
    is_deeply $pg->{json}, $ng->{json}, 'groups-only rollup exact parity (PG vs native)';
};

subtest 'non-additive aggregates: PG stays 1 query, SQLite falls back cleanly with exact results' => sub {
    my $state = {
        groupBy    => [ 'source.region', 'source.category' ],
        rollup     => JSON::PP::true,
        aggregates => [
            { field => 'source.id',     function => 'count',           alias => 'n' },
            { field => 'source.qty',    function => 'avg',             alias => 'qty_avg' },
            { field => 'source.tag',    function => 'count_distinct',  alias => 'distinct_tags' },
            { field => 'source.active', function => 'true_percentage', alias => 'active_pct' },
        ],
    };

    $sqlite_spy->reset_log;
    my $sqlite_res = post( $sqlite_spa, req($state) );
    is $sqlite_res->{status}, 200, 'SQLite non-additive rollup succeeds';
    is scalar( @{ $sqlite_spy->query_log } ), 3,
        'SQLite falls back to N+1 queries (3 for 2 groups) when non-additive aggregates are requested';

    $pg_spy->reset_log;
    my $pg_res = post( $pg_spa, req($state) );
    is $pg_res->{status}, 200, 'PG non-additive rollup succeeds';
    is scalar( @{ $pg_spy->query_log } ), 1,
        'PG native ROLLUP still executes in 1 query for avg, count_distinct, and true_percentage';
    like $pg_spy->query_log->[0], qr/GROUP BY ROLLUP \(/,
        'PG still emits native GROUP BY ROLLUP for non-additive aggregates';

    is_deeply $sqlite_res->{json}, $pg_res->{json},
        'SQLite fallback and PG native single-query ROLLUP match exactly for non-additive aggregates';

    # Grand total distinct tags across all rows is 3 (promo, vip, clearance)
    is $pg_res->{json}{rows}[-1]{distinct_tags}, 3, 'grand total count_distinct is 3 (not sum of group distincts)';
    is $pg_res->{json}{rows}[-1]{qty_avg} + 0, 3.75, 'grand total weighted avg is 30/8 = 3.75';
    is $pg_res->{json}{rows}[-1]{active_pct} + 0, 62.5, 'grand total true_percentage is 5/8 = 62.5';
};

subtest 'empty result set rollup' => sub {
    my $empty_filter = {
        conjunction => 'and',
        items       => [ { field => 'source.id', operator => 'equals', value => -999 } ],
    };
    my $state = {
        groupBy    => [ 'source.region', 'source.category' ],
        rollup     => JSON::PP::true,
        aggregates => [
            { field => 'source.id',     function => 'count',      alias => 'n' },
            { field => 'source.qty',    function => 'sum',        alias => 'qty_sum' },
            { field => 'source.price',  function => 'sum',        alias => 'price_nz', ignoreNulls => JSON::PP::true },
            { field => 'source.qty',    function => 'min',        alias => 'qty_min' },
            { field => 'source.qty',    function => 'max',        alias => 'qty_max' },
            { field => 'source.active', function => 'true_count', alias => 'active_t' },
        ],
    };

    $sqlite_spy->reset_log;
    my $s_empty = post( $sqlite_spa, req( $state, filters => $empty_filter ) );
    is $s_empty->{status}, 200, 'SQLite empty rollup succeeds';
    is scalar( @{ $sqlite_spy->query_log } ), 1, 'SQLite empty additive rollup runs 1 query';

    $pg_spy->reset_log;
    my $p_empty = post( $pg_spa, req( $state, filters => $empty_filter ) );
    is $p_empty->{status}, 200, 'PG empty rollup succeeds';
    is scalar( @{ $pg_spy->query_log } ), 1, 'PG empty rollup runs 1 query';

    is_deeply $s_empty->{json}{rows}, [ {
        'source.region'   => undef,
        'source.category' => undef,
        n                 => 0,
        qty_sum           => undef,
        price_nz          => undef,
        qty_min           => undef,
        qty_max           => undef,
        active_t          => 0,
    } ], 'empty rollup emits 1 grand-total row with 0 counts and undef sum/min/max';
    is_deeply $s_empty->{json}{rowMeta}, [
        { rollupLevel => 0, rollupKind => 'total', drilldowns => [] }
    ], 'empty rollup rowMeta is level 0 total';
    is_deeply $s_empty->{json}, $p_empty->{json}, 'empty rollup exact parity between SQLite and PG';

    # Also empty rollup with non-additive aggregates
    my $nonadd_state = {
        groupBy    => [ 'source.region' ],
        rollup     => JSON::PP::true,
        aggregates => [
            { field => 'source.id',  function => 'count_distinct', alias => 'dn' },
            { field => 'source.qty', function => 'avg',            alias => 'a' },
        ],
    };
    my $s_na = post( $sqlite_spa, req( $nonadd_state, filters => $empty_filter ) );
    my $p_na = post( $pg_spa,     req( $nonadd_state, filters => $empty_filter ) );
    is_deeply $s_na->{json}, $p_na->{json}, 'empty non-additive rollup exact parity';
    is_deeply $p_na->{json}{rows}, [ { 'source.region' => undef, dn => 0, a => undef } ],
        'empty non-additive rollup returns 0 for count_distinct and undef for avg';
};

subtest 'formatted groupConfigs with rollup' => sub {
    my $state = {
        groupBy      => [ 'source.occurred_on', 'source.region' ],
        groupConfigs => { 'source.occurred_on' => { format => 'month' } },
        rollup       => JSON::PP::true,
        aggregates   => [
            { field => 'source.id',  function => 'count', alias => 'n' },
            { field => 'source.qty', function => 'sum',   alias => 'q' },
        ],
    };

    $sqlite_spy->reset_log;
    my $s_fmt = post( $sqlite_spa, req($state) );
    is $s_fmt->{status}, 200, 'SQLite formatted-group rollup succeeds';
    is scalar( @{ $sqlite_spy->query_log } ), 1, 'SQLite formatted-group additive rollup runs 1 query';

    $pg_spy->reset_log;
    my $p_fmt = post( $pg_spa, req($state) );
    is $p_fmt->{status}, 200, 'PG formatted-group rollup succeeds';
    is scalar( @{ $pg_spy->query_log } ), 1, 'PG formatted-group additive rollup runs 1 query';
    unlike $pg_spy->query_log->[0], qr/ROLLUP/i, 'PG prefers plain GROUP BY for formatted all-additive rollup';

    $native_spy->reset_log;
    my $n_fmt = post( $native_spa, req($state) );
    is $n_fmt->{status}, 200, 'Native formatted-group rollup succeeds';
    is scalar( @{ $native_spy->query_log } ), 1, 'Native formatted-group rollup runs 1 query';
    like $native_spy->query_log->[0], qr/GROUP BY ROLLUP \(/, 'Native-preferring adapter uses native ROLLUP for formatted group';
    is_deeply $s_fmt->{json}, $p_fmt->{json}, 'formatted-group rollup exact parity (SQLite vs PG)';
    is_deeply $p_fmt->{json}, $n_fmt->{json}, 'formatted-group rollup exact parity (PG vs native)';
    is $p_fmt->{json}{rows}[-1]{n}, 8, 'formatted-group grand total count is 8';
    is $p_fmt->{json}{rows}[-1]{q}, 30, 'formatted-group grand total qty sum is 30';
};

subtest 'Too many groups refusal across all paths' => sub {
    # Full 2-level rollup on (region, category) has:
    # 7 detail groups + 3 subtotals + 1 grand total = 11 rows total.
    my $state = {
        groupBy    => [ 'source.region', 'source.category' ],
        rollup     => JSON::PP::true,
        aggregates => [ { field => 'source.id', function => 'count', alias => 'n' } ],
    };

    # Limit = 11 -> succeeds on all paths (SQLite, PG additive, Native ROLLUP)
    for my $pair (
        [ 'SQLite', $sqlite_engine, $sqlite_spy ],
        [ 'PG',     $pg_engine,     $pg_spy ],
        [ 'Native', $native_engine, $native_spy ],
      )
    {
        my ( $label, $eng, $spy ) = @$pair;
        my $spa_exact = Selecto::API::Spa->new(
            domains => [ { descriptor => $descriptor, engine => $eng } ],
            limits  => { groups => 11 },
        );
        $spy->reset_log;
        my $ok_res = post( $spa_exact, req($state) );
        is $ok_res->{status}, 200, "$label: exact limit (11) succeeds";
        is $ok_res->{json}{page}{totalRows}, 11, "$label: returns all 11 rollup rows";
        is scalar( @{ $spy->query_log } ), 1, "$label: exact limit executes 1 query";

        # Limit = 10 -> detail rows (7) fit, but total rollup rows (11) exceed 10 -> 422!
        my $spa_tight = Selecto::API::Spa->new(
            domains => [ { descriptor => $descriptor, engine => $eng } ],
            limits  => { groups => 10 },
        );
        $spy->reset_log;
        my $tight_res = post( $spa_tight, req($state) );
        is $tight_res->{status}, 422, "$label: limit 10 refuses 11 rollup rows with 422";
        is $tight_res->{json}{error}{code}, 'too_many_groups', "$label: error code is too_many_groups";
        is $tight_res->{json}{error}{details}{limit}, 10, "$label: error details names limit 10";
        is scalar( @{ $spy->query_log } ), 1, "$label: refusal still runs at most 1 query";

        # Limit = 5 -> detail rows (7) already exceed 5 -> 422!
        my $spa_small = Selecto::API::Spa->new(
            domains => [ { descriptor => $descriptor, engine => $eng } ],
            limits  => { groups => 5 },
        );
        $spy->reset_log;
        my $small_res = post( $spa_small, req($state) );
        is $small_res->{status}, 422, "$label: limit 5 refuses 7 detail groups with 422";
        is $small_res->{json}{error}{code}, 'too_many_groups', "$label: detail overflow code is too_many_groups";
        is $small_res->{json}{error}{details}{limit}, 5, "$label: detail overflow details names limit 5";
        is scalar( @{ $spy->query_log } ), 1, "$label: detail overflow runs 1 query";
    }
};

subtest 'field literally named grouping falls back cleanly on native ROLLUP adapter' => sub {
    my $g_domain = Selecto::Domain->parse({
        schema_version => 3,
        domain_version => '1.0.0',
        name => 'Items',
        source => {
            source_table => 'g_items',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id grouping qty)],
            columns => {
                id => {
                    type => 'integer',
                },
                grouping => {
                    type => 'string',
                },
                qty => {
                    type => 'integer',
                },
            },
        },
    });
    $dbh->do('CREATE TABLE g_items (id INTEGER PRIMARY KEY, grouping TEXT, qty INTEGER)');
    $dbh->do("INSERT INTO g_items VALUES (1, 'A', 10), (2, 'B', 20)");
    my $g_desc = {
        schema        => 'selecto.spa.domain-descriptor/v1',
        schemaVersion => 1,
        id            => 'g_items',
        name          => 'Items',
        source        => 'g_items',
        primaryKey    => 'id',
        fields        => [
            field_spec( 'source.id',       'ID',       'integer', qw(count sum) ),
            field_spec( 'source.grouping', 'Grouping', 'text',    qw(count) ),
            field_spec( 'source.qty',      'Qty',      'integer', qw(count sum) ),
        ],
    };
    my $g_pg_spy = SpyPostgreSQLAdapter->new(
        dbh           => TestSelecto::DBH->new,
        sqlite_engine => Selecto::Engine->new(
            domain  => $g_domain,
            adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ),
        ),
    );
    my $g_spa = Selecto::API::Spa->new(
        domains => [ {
            descriptor => $g_desc,
            engine     => Selecto::Engine->new( domain => $g_domain, adapter => $g_pg_spy ),
        } ],
    );
    my $res = $g_spa->request({
        method => 'POST',
        path   => '/api/selecto/query',
        body   => {
            schema   => 'selecto.spa.query-request/v1',
            domainId => 'g_items',
            view     => 'aggregate',
            state    => {
                groupBy    => ['source.grouping'],
                rollup     => JSON::PP::true,
                aggregates => [ { field => 'source.qty', function => 'sum', alias => 'total_qty' } ],
            },
            filters => { conjunction => 'and', items => [] },
            page    => { number => 1, size => 30 },
        },
    });
    is $res->{status}, 200, 'field named grouping succeeds without EngineHandler marker collision';
    is scalar( @{ $g_pg_spy->query_log } ), 1, 'falls back to 1-query additive in-memory rollup';
    is_deeply $res->{json}{rows}, [
        { 'source.grouping' => 'A',   total_qty => 10 },
        { 'source.grouping' => 'B',   total_qty => 20 },
        { 'source.grouping' => undef, total_qty => 30 },
    ], 'exact rows when group column is literally named grouping';
};

subtest 'live PostgreSQL single-query ROLLUP' => sub {
    plan skip_all => 'SELECTO_PERL_TEST_POSTGRES_URL not configured'
      unless TestPostgreSQL->configured && eval { require DBD::Pg; 1 };

    my $pg_dbh = TestPostgreSQL->connect;
    my $schema = 'selecto_spa_rollup_' . $$ . '_' . int( rand(1_000_000) );
    $pg_dbh->do(qq{CREATE SCHEMA "$schema"});
    $pg_dbh->do(qq{SET search_path TO "$schema"});

    my $cleanup = eval {
        $pg_dbh->do(<<'SQL');
CREATE TABLE sales (
    id INTEGER PRIMARY KEY,
    region TEXT,
    category TEXT,
    subcategory TEXT,
    qty INTEGER,
    amount NUMERIC(10, 2),
    price INTEGER,
    active BOOLEAN,
    occurred_on DATE,
    tag TEXT
)
SQL
        for my $r (@seed_rows) {
            my @vals = @$r;
            $vals[7] = $vals[7] ? 't' : 'f';
            $pg_dbh->do(
                'INSERT INTO sales VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
                undef, @vals
            );
        }

        my $live_pg_log = [];
        {
            package LiveSpyPGAdapter;
            use Mojo::Base 'Selecto::PostgreSQL', -signatures;
            has query_log => sub { [] };
            sub supports ( $self, $feature ) {
                return 1 if "$feature" eq 'canonical_values';
                return $self->SUPER::supports($feature);
            }
            sub execute_query ( $self, $statement, @rest ) {
                push @{ $self->query_log }, $statement->sql;
                return $self->SUPER::execute_query( $statement, @rest );
            }
        }

        my $live_adapter = LiveSpyPGAdapter->new( dbh => $pg_dbh, query_log => $live_pg_log );
        my $live_engine  = Selecto::Engine->new( domain => $domain, adapter => $live_adapter );
        my $live_spa     = Selecto::API::Spa->new(
            domains => [ { descriptor => $descriptor, engine => $live_engine } ],
        );

        # 1. Mixed additive + non-additive 2-level rollup on live PG -> 1 query!
        @$live_pg_log = ();
        my $live_res = post( $live_spa, req({
            groupBy    => [ 'source.region', 'source.category' ],
            rollup     => JSON::PP::true,
            aggregates => [
                { field => 'source.id',     function => 'count',           alias => 'n' },
                { field => 'source.qty',    function => 'sum',             alias => 'qty_sum' },
                { field => 'source.amount', function => 'sum',             alias => 'amt_sum' },
                { field => 'source.qty',    function => 'avg',             alias => 'qty_avg' },
                { field => 'source.tag',    function => 'count_distinct',  alias => 'distinct_tags' },
                { field => 'source.active', function => 'true_percentage', alias => 'active_pct' },
            ],
        }) );
        is $live_res->{status}, 200, 'live PG 2-level mixed rollup succeeds';
        is scalar(@$live_pg_log), 1, 'live PG executes exactly 1 query';
        like $live_pg_log->[0], qr/GROUP BY ROLLUP \(/, 'live PG SQL uses GROUP BY ROLLUP';
        is $live_res->{json}{rows}[0]{'source.region'}, undef, 'live PG real (NULL, NULL) detail first';
        is $live_res->{json}{rowMeta}[0]{rollupLevel}, 2, 'live PG real (NULL, NULL) detail has level 2';
        is $live_res->{json}{rowMeta}[2]{rollupLevel}, 1, 'live PG NULL-region subtotal has level 1';
        is $live_res->{json}{rowMeta}[-1]{rollupLevel}, 0, 'live PG grand total has level 0';
        is $live_res->{json}{rows}[-1]{n}, 8, 'live PG grand total count = 8';
        is $live_res->{json}{rows}[-1]{qty_sum}, 30, 'live PG grand total qty_sum = 30';
        is $live_res->{json}{rows}[-1]{amt_sum} + 0, 11.75, 'live PG grand total amt_sum = 11.75';
        is $live_res->{json}{rows}[-1]{distinct_tags}, 3, 'live PG grand total count_distinct = 3';

        # 2. Formatted groupConfigs with rollup on live PG -> 1 query!
        @$live_pg_log = ();
        my $fmt_res = post( $live_spa, req({
            groupBy      => [ 'source.occurred_on', 'source.region' ],
            groupConfigs => { 'source.occurred_on' => { format => 'month' } },
            rollup       => JSON::PP::true,
            aggregates   => [
                { field => 'source.id',  function => 'count', alias => 'n' },
                { field => 'source.qty', function => 'sum',   alias => 'q' },
            ],
        }) );
        is $fmt_res->{status}, 200, 'live PG formatted-group rollup succeeds';
        is scalar(@$live_pg_log), 1, 'live PG formatted-group rollup executes 1 query';
        unlike $live_pg_log->[0], qr/ROLLUP/i, 'live PG formatted all-additive rollup runs plain GROUP BY';
        is $fmt_res->{json}{rows}[-1]{n}, 8, 'live PG formatted-group grand total = 8';
        is $fmt_res->{json}{rows}[-1]{q}, 30, 'live PG formatted-group qty sum = 30';

        # 3. Empty result rollup on live PG -> 1 query, 1 total row!
        @$live_pg_log = ();
        my $empty_res = post( $live_spa, req(
            {
                groupBy    => [ 'source.region', 'source.category' ],
                rollup     => JSON::PP::true,
                aggregates => [
                    { field => 'source.id',  function => 'count', alias => 'n' },
                    { field => 'source.qty', function => 'sum',   alias => 'q' },
                ],
            },
            filters => {
                conjunction => 'and',
                items       => [ { field => 'source.id', operator => 'equals', value => -999 } ],
            },
        ) );
        is $empty_res->{status}, 200, 'live PG empty rollup succeeds';
        is scalar(@$live_pg_log), 1, 'live PG empty rollup runs 1 query';
        unlike $live_pg_log->[0], qr/ROLLUP/i, 'live PG empty all-additive rollup runs plain GROUP BY';
        is_deeply $empty_res->{json}{rows}, [ {
            'source.region'   => undef,
            'source.category' => undef,
            n                 => 0,
            q                 => undef,
        } ], 'live PG empty rollup returns 1 grand total row';
        1;
    };
    my $err = $@;
    eval { $pg_dbh->do(qq{DROP SCHEMA IF EXISTS "$schema" CASCADE}) };
    $pg_dbh->disconnect;
    die $err unless $cleanup;
};

done_testing;
