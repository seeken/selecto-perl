use 5.034;
use strict;
use warnings;
use Test::More;
use DBI          ();
use JSON::PP     ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::BoundedQuery ();
use Selecto::Domain;
use Selecto::Engine;
use Selecto::Expression;
use Selecto::Limits;

# The portable cases of docs/query-features.md: one data set, one set of
# expected rows, every database. An adapter that cannot give the answer
# refuses with unsupported_feature. SQLite and DuckDB run in memory;
# PostgreSQL, MySQL and MariaDB run when configured.

my $E = 'Selecto::Expression';
my @backends;
push @backends, [ sqlite => sub {
    DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
        { RaiseError => 1, PrintError => 0, AutoCommit => 1, sqlite_unicode => 1 } );
} ] if eval { require DBD::SQLite; 1 };
push @backends, [ duckdb => sub {
    my $dbh = DBI->connect( 'dbi:DuckDB:dbname=:memory:', '', '',
        { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
    $dbh->do(q{SET TimeZone = 'UTC'});
    return $dbh;
} ] if eval { require DBD::DuckDB; 1 };
for my $spec ( [ postgresql => 'SELECTO_PERL_TEST_POSTGRES_URL', 'DBD::Pg' ],
    [ mysql => 'SELECTO_PERL_TEST_MYSQL_URL',     'DBD::MariaDB' ],
    [ mariadb => 'SELECTO_PERL_TEST_MARIADB_URL', 'DBD::MariaDB' ] )
{
    my ( $kind, $env, $driver ) = @$spec;
    my $url = $ENV{$env};
    next unless defined($url) && length($url)
      && eval "require $driver; require Selecto::Certification; 1";
    push @backends, [ $kind => sub {
        my ( $dsn, $user, $password ) =
          Selecto::Certification::_connection_parts( $url, $kind );
        my $dbh = DBI->connect( $dsn, $user, $password,
            { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
        $dbh->do( $kind eq 'postgresql'
            ? q{SET client_min_messages TO warning; SET TIME ZONE 'UTC'}
            : q{SET time_zone = '+00:00'} );
        return $dbh;
    } ];
}
plan skip_all => 'no database driver is installed' unless @backends;

my %type = (
    sqlite     => { instant => 'TEXT',        json => 'TEXT' },
    duckdb     => { instant => 'TIMESTAMPTZ', json => 'JSON' },
    postgresql => { instant => 'TIMESTAMPTZ', json => 'JSONB' },
    mysql      => { instant => 'DATETIME(6)', json => 'JSON' },
    mariadb    => { instant => 'DATETIME(6)', json => 'JSON' },
);
my @LINES = map { [ split /\|/, $_ ] } split /\n/, <<'ROWS';
1|1|a|10.50|3
2|1|b|2.25|1
3|1|a|7.00|2
4|2|c|1.00|5
ROWS

sub load {
    my ( $kind, $dbh ) = @_;
    my $t = $type{$kind};
    $dbh->do("DROP TABLE IF EXISTS $_")
      for qw(qf_lines qf_orders qf_archive qf_docs qf_empty qf_codes);
    $dbh->do($_)
      for (
        "CREATE TABLE qf_orders (id INTEGER, code VARCHAR(20), status VARCHAR(20), total DECIMAL(12,2), placed $t->{instant}, local_at TIMESTAMP NULL, day DATE)",
        "CREATE TABLE qf_archive (ref INTEGER, label VARCHAR(20), amount DECIMAL(12,2), placed $t->{instant})",
        'CREATE TABLE qf_lines (id INTEGER, order_id INTEGER, sku VARCHAR(20), price DECIMAL(12,2), qty INTEGER)',
        "CREATE TABLE qf_docs (id INTEGER, doc $t->{json})",
        'CREATE TABLE qf_empty (n DECIMAL(12,2))',
        'CREATE TABLE qf_codes (id INTEGER, line_id INTEGER, sku INTEGER)',
        'INSERT INTO qf_codes VALUES (1, 1, 100), (2, 3, 200)',
      );
    my $zone = $kind eq 'postgresql' || $kind eq 'duckdb' ? '+00' : '';
    my $row  = sub {
        my ( $table, @values ) = @_;
        $dbh->do( "INSERT INTO $table VALUES ("
              . join( ', ', map { defined($_) ? $dbh->quote($_) : 'NULL' } @values ) . ')' );
    };
    $row->( qf_orders => @$_ )
      for (
        [ 1, 'A', 'open',   10, "2026-01-05 10:15:42$zone", '2026-01-05 10:15:42', '2026-01-05' ],
        [ 2, 'B', 'open',   20, "2026-01-11 23:59:59$zone", '2026-01-11 23:59:59', '2026-01-11' ],
        [ 3, 'C', 'closed', 30, "2026-01-12 00:00:00$zone", '2026-01-12 00:00:00', '2026-01-12' ],
        [ 4, 'D', 'closed', undef, "2026-05-31 12:00:00$zone", '2026-05-31 12:00:00', '2026-05-31' ],
        [ 5, 'E', 'lost',   50, undef, undef, undef ],
      );
    $row->( qf_archive => @$_ )
      for ( [ 1, 'A', 10, "2025-01-01 00:00:00$zone" ], [ 1, 'A', 10, "2025-01-01 00:00:00$zone" ],
        [ 8, 'H', 80, "2025-06-01 00:00:00$zone" ], [ 9, undef, undef, undef ] );
    $row->( qf_lines => @$_ ) for @LINES;
    $row->( qf_docs => @$_ )
      for (
        [ 1, '{"a": {"b": 1}}' ],   [ 2, '{"a": {"b": null}}' ], [ 3, '{"a": {}}' ],
        [ 4, '{"a": [7, [8]]}' ],   [ 5, '{"a": {"0": 7}}' ],    [ 6, '{"a": 5}' ],
        [ 7, 'null' ],              [ 8, undef ],                [ 9, '{"z": false}' ],
      );
    return;
}

my %line = ( id => 'integer', order_id => 'integer', sku => 'string', price => 'decimal', qty => 'integer' );
my %domain = (
    orders => Selecto::Domain->new(
    name => 'orders',
    rows => 'shared',
    table => 'qf_orders',
    primary_key => 'id',
    fields => { id => 'integer', code => 'string', status => 'string', total => 'decimal',
            placed => 'utc_datetime', local_at => 'naive_datetime', day => 'date' },
    associations => {
        lines => {
            table => 'qf_lines',
            fields => \%line,
            owner_key => 'id',
            related_key => 'order_id',
            cardinality => 'many',
            rows => 'shared',
        },
    },
),
    archive => Selecto::Domain->new(
    name => 'archive',
    rows => 'shared',
    table => 'qf_archive',
    fields => { ref => 'integer', label => 'string', amount => 'decimal', placed => 'utc_datetime' },
),
    lines => Selecto::Domain->new(
    name => 'lines',
    rows => 'shared',
    table => 'qf_lines',
    primary_key => 'id',
    fields => \%line,
),

    # Its sku is a number; the sku of its line is text.
    codes => Selecto::Domain->new(
    name => 'codes',
    rows => 'shared',
    table => 'qf_codes',
    primary_key => 'id',
    fields => { id => 'integer', line_id => 'integer', sku => 'integer' },
    associations => {
        line => {
            table => 'qf_lines',
            fields => \%line,
            owner_key => 'line_id',
            related_key => 'id',
            cardinality => 'one',
            rows => 'shared',
        },
    },
),
    docs  => Selecto::Domain->new(
    name => 'docs',
    rows => 'shared',
    table => 'qf_docs',
    fields => { id => 'integer', doc => 'json' },
),
    empty => Selecto::Domain->new(
    name => 'empty',
    rows => 'shared',
    table => 'qf_empty',
    fields => { n => 'decimal' },
),
);

# Values as one portable text: exact numbers without trailing zeros, doubles to
# ten digits, timestamps without zone or fraction.
sub text {
    my ($value) = @_;
    return 'NULL' unless defined $value;
    return '[' . join( ',', map { text($_) } @$value ) . ']' if ref($value) eq 'ARRAY';
    $value = "$value";
    return $value =~ s/T/ /r =~ s/(:\d\d)(?:\.0+)?(?:Z|\+00(?::?00)?)?\z/$1/r
      if $value =~ /\A\d{4}-\d\d-\d\d[T ]/;
    return sprintf( '%.10g', $value ) if $value =~ /\A-?\d+(?:\.\d+)?(?:e[-+]?\d+)?\z/i;
    return $value;
}

# Named zones, on the databases that have them: Denver leaves daylight time on
# 2026-11-01 at 08:00 UTC, so its 01:00 hour runs twice and its day has 25.
sub zones {
    my ( $kind, $dbh, $adapter ) = @_;
    $dbh->do("CREATE TEMP TABLE qf_zones (id INTEGER, moment TIMESTAMPTZ, epoch BIGINT)");
    my %at = ( 1 => '2026-11-01 07:30:00', 2 => '2026-11-01 08:30:00', 3 => '2026-11-02 06:59:59', 4 => '2026-11-02 07:00:00' );
    $dbh->do("INSERT INTO qf_zones VALUES ($_, '$at{$_}+00', CAST(EXTRACT(EPOCH FROM TIMESTAMPTZ '$at{$_}+00') AS BIGINT))")
      for sort keys %at;
    my $zones = Selecto::Domain->new(
    name => 'zones',
    rows => 'shared',
    table => 'qf_zones',
    fields => { id => 'integer', moment => 'utc_datetime', epoch => 'epoch_datetime' },
);
    my $engine = Selecto::Engine->new( domain => $zones, adapter => $adapter );
    my $starts = sub {
        my ( $value, $query ) = @_;
        return join ' ', map { text( $_->[0] ) }
          @{ $engine->all( ( $query // $engine->query )->select( $value->as('v') )->order_by('id') )->{rows} };
    };
    my @denver = ( timezone => 'America/Denver' );
    for my $field (qw(moment epoch)) {
        is( $starts->( $E->date_trunc( 'hour', $field, @denver ) ),
            '2026-11-01 07:00:00 2026-11-01 08:00:00 2026-11-02 06:00:00 2026-11-02 07:00:00',
            "$field: the two passes of a repeated hour stay apart" );
        is( $starts->( $E->date_trunc( 'day', $field, @denver ) ),
            '2026-11-01 06:00:00 2026-11-01 06:00:00 2026-11-01 06:00:00 2026-11-02 07:00:00',
            "$field: days start at local midnight on both sides of the change" );
        is( $starts->( $E->date_trunc( 'month', $field, timezone => 'Asia/Tokyo' ) ),
            '2026-10-31 15:00:00 2026-10-31 15:00:00 2026-10-31 15:00:00 2026-10-31 15:00:00', "$field: Tokyo months" );
    }
    my $day = $E->date_trunc( 'day', 'moment', @denver );
    for my $bound ( '2026-11-01', '2026-11-01 00:00:00', '2026-11-01T06:00:00Z' ) {
        is( scalar @{ $engine->all( $engine->query->select('id')->where( $E->eq( $day, $bound ) ) )->{rows} }, 3,
            "$bound is read in the zone of the truncation" );
    }
    is_deeply( [ map { $_->[1] } @{ $engine->all( $engine->query->select( $day->as('d'), $E->count->as('n') )
                  ->group_by($day)->order_by($day) )->{rows} } ], [ 3, 1 ], 'groups by local day' );
    for my $group ( [ 'ROLLUP', sub { $_[0]->group_by_rollup($day) } ], [ 'CUBE', sub { $_[0]->group_by_cube($day) } ],
        [ 'GROUPING SETS', sub { $_[0]->group_by_grouping_sets( [$day], [] ) } ] )
    {
        my ( $name, $by ) = @$group;
        my $counts = sub { join ' ', sort { $a <=> $b } map { $_->[-1] } @{ $engine->all( $_[0] )->{rows} } };
        is( $counts->( $by->( $engine->query->select( $day->as('d'), $E->count->as('n') ) ) ), '1 3 4', "$name by local day" );
        my $hidden = eval { $counts->( $by->( $engine->query->select( $E->count->as('n') ) ) ) } // $@->code;
        is( $hidden, $name eq 'GROUPING SETS' ? 'unsupported_feature' : '1 3 4',
            "$name by a day that is not selected works or is refused" );
        is( $counts->( $by->( $engine->query->select( $day->as('d'), $E->grouping($day)->as('g'), $E->count->as('n') ) )->order_by($day) ),
            '1 3 4', "$name by local day, marked and ordered" );
    }
    $dbh->do(q{SET TIME ZONE 'America/Denver'});
    is( scalar @{ $engine->all( $engine->query->select('id')
              ->where( $E->eq( $E->date_trunc( 'day', 'moment' ), '2026-11-01' ) ) )->{rows} }, 3,
        'without a zone, the session zone truncates' );
    is( scalar @{ $engine->all( $engine->query->select('id')->where( $E->compare_any( 'eq', 'epoch', $zones,
                  $engine->query->select('epoch')->where( $E->eq( 'id', 2 ) ) ) ) )->{rows} }, 1, 'epochs compare as instants' );
    is( scalar @{ $engine->all( $engine->query->select('id')->where( $E->compare_any( 'eq', 'moment', $zones,
                  $engine->query->select('epoch') ) ) )->{rows} }, 4, 'and so do an instant and an epoch' );
    $dbh->do(q{SET TIME ZONE 'UTC'});
    $dbh->do('DROP TABLE qf_zones');
    return;
}

for my $backend (@backends) {
    my ( $kind, $connect ) = @$backend;
    subtest $kind => sub {
        my $dbh = $connect->();
        load( $kind, $dbh );
        my $adapter = Selecto->adapter( $kind => ( dbh => $dbh ) );
        my %engine  = map {
            $_ => Selecto::Engine->new( domain => $domain{$_}, adapter => $adapter )
        } keys %domain;
        my $from = sub {
            my ( $name, @select ) = @_;
            return $engine{$name}->query->select(@select);
        };
        my $run = sub {
            my ( $name, $query ) = @_;
            return join ' ', map { join '|', map { text($_) } @$_ }
              @{ $engine{$name}->all($query)->{rows} };
        };

        # case(name, domain, sub { query }, expected, adapters that refuse)
        my $case = sub {
            my ( $label, $name, $build, $expected, @refuses ) = @_;
            my $got = eval { $run->( $name, $build->() ) };
            my $error = $@;
            if ( grep { $_ eq $kind } @refuses ) {
                is( blessed($error) ? $error->code : $error // "rows: $got",
                    'unsupported_feature', "$label is refused" );
                return;
            }
            is( $got, $expected, $label )
              or diag blessed($error) ? $error->code . ': ' . $error->message : $error;
        };

        my $orders  = $from->( orders => qw(id code) );
        my @archive = ( $domain{archive}, $from->( archive => qw(ref label) ) );
        $case->( 'union', orders => sub { $orders->union(@archive)->order_by('id') },
            '1|A 2|B 3|C 4|D 5|E 8|H 9|NULL' );
        $case->( 'union all', orders => sub { $orders->union_all(@archive)->order_by('id')->limit(4) },
            '1|A 1|A 1|A 2|B' );
        $case->( 'callback operand', orders => sub {
                $orders->union( sub { $from->( archive => qw(ref label) ) }, all => 1 )
                  ->order_by( 'id', 'desc' )->limit(2)->offset(1) }, '8|H 5|E' );
        $case->( 'intersect', orders => sub { $orders->intersect(@archive) }, '1|A' );
        $case->( 'except', orders => sub { $orders->except(@archive)->order_by('id')->limit(2) }, '2|B 3|C' );
        $case->( 'intersect all keeps the smaller count', archive => sub {
                $from->( archive => qw(ref label) )->intersect(
                    $domain{archive}, $from->( archive => qw(ref label) ), all => 1 )->order_by('ref') },
            '1|A 1|A 8|H 9|NULL', 'sqlite' );
        $case->( 'except all subtracts counts', archive => sub {
                $from->( archive => qw(ref label) )->except( $domain{orders}, $orders, all => 1 )->order_by('ref') },
            '1|A 8|H 9|NULL', 'sqlite' );
        $case->( 'nested operand keeps its grouping', orders => sub {
                $orders->except( $domain{orders}, $orders->except(@archive) )->order_by('id') }, '1|A' );

        # A one-argument operand with a CTE of its own.
        my $with = sub {
            my ($above) = @_;
            return $from->( orders => qw(id code) )->with_cte( 'big', $domain{orders},
                $from->( orders => qw(id total) )->where( $E->gt( 'total', $above ) ),
                join => { owner_key => 'id', related_key => 'id', type => 'inner' } );
        };
        $case->( 'one argument, a CTE on the right', orders => sub {
                $orders->where( $E->eq( 'id', 1 ) )->union( $with->(25) )->order_by('id') }, '1|A 3|C 5|E' );
        $case->( 'one argument, a CTE on both sides', orders => sub {
                $with->(45)->union_all( $with->(25) )->order_by('id') }, '3|C 5|E 5|E' );
        $case->( 'one argument, except', orders => sub { $orders->except( $with->(15) )->order_by('id') }, '1|A 4|D' );


        # A CTE named like a table that only another operand reads. Its columns
        # are the table's, so reading the CTE instead would not be an error.
        my $named = $from->( orders => 'id' )->with_cte( 'qf_archive', $domain{orders},
            $from->( orders => $E->field('id')->as('ref'), $E->field('code')->as('label') )->where( $E->eq( 'id', 5 ) ),
            columns => [qw(ref label)], join => { owner_key => 'id', related_key => 'ref', type => 'inner' } );
        my $read_archive = $from->( archive => qw(ref label) )->where( $E->eq( 'ref', 8 ) );
        my $through = sub { $from->( orders => 'a.ref' )->where( $E->eq( 'id', 1 ) ) };
        my %reads = (
            'an operand of its own domain' => [ $domain{archive}, $from->( archive => 'ref' )->where( $E->eq( 'ref', 8 ) ) ],
            'a subquery join' => [ $through->()->subquery_join( 'a', $domain{archive}, $read_archive, on => [ { left => 'id', right => 'ref' } ], type => 'left' ) ],
            'a CTE' => [ $through->()->with_cte( 'a', $domain{archive}, $read_archive, join => { owner_key => 'id', related_key => 'ref', type => 'left' } ) ],
        );
        for my $reader ( sort keys %reads ) {
            $case->( "a CTE does not replace the table of $reader", orders => sub {
                    $named->union_all( @{ $reads{$reader} } ) }, $reader =~ /operand/ ? '5 8' : '5 NULL' );
        }
        $case->( 'a CTE does not replace the table of a quantified subquery', orders => sub {
                $named->union_all( $from->( orders => 'id' )->where( $E->compare_any( 'eq', 'id', $domain{archive},
                            $from->( archive => 'ref' )->where( $E->eq( 'ref', 1 ) ) ) ) ) }, '5 1', 'sqlite' );

        # The types of a retargeted operand are those of its target.
        my $skus = sub { $engine{codes}->query->retarget('line')->select(qw(id sku)) };
        my $line = sub { $from->( lines => qw(id sku) )->where( $E->eq( 'id', $_[0] ) ) };
        $case->( 'a retargeted first operand', codes => sub {
                $skus->()->union( $domain{lines}, $line->(2) )->order_by('id') }, '1|a 2|b 3|a' );
        $case->( 'a retargeted second operand', lines => sub {
                $line->(2)->union( $domain{codes}, $skus->() )->order_by('id') }, '1|a 2|b 3|a' );
        my $wrong = eval { $run->( codes => $skus->()->union( $domain{codes}, $from->( codes => qw(id sku) ) ) ); 1 };
        is( !$wrong && $@->code, 'invalid_query', 'its target type is checked' );
        $case->( 'a retargeted quantified subquery', lines => sub {
                $from->( lines => 'id' )->where( $E->compare_any( 'eq', 'sku', $domain{codes},
                    $engine{codes}->query->retarget('line')->select('sku') ) )->order_by('id') }, '1 3', 'sqlite' );
        $case->( 'left to right', orders => sub {
                $orders->union(@archive)->except(@archive)->order_by('id')->limit(1) }, '2|B' );
        $case->( 'operand parameters keep their order', orders => sub {
                $orders->where( $E->eq( 'code', 'B' ) )->union( $domain{archive},
                    $from->( archive => qw(ref label) )->where( $E->eq( 'label', 'H' ) ) )
                  ->union( $orders->where( $E->eq( 'code', 'D' ) ) )->order_by('id') },
            '2|B 4|D 8|H' );
        $case->( 'set operation in a CTE', orders => sub {
                $from->( orders => $E->field('both.id')->as('id'), $E->field('both.code')->as('name') )
                  ->with_cte( 'both', $domain{orders}, $orders->union(@archive),
                    join => { owner_key => 'id', related_key => 'id', type => 'inner' } )
                  ->order_by('id')->limit(2) }, '1|A 2|B' );

        my @no_trunc = ('sqlite');
        for my $unit (
            [ second  => '2026-01-05 10:15:42' ], [ minute => '2026-01-05 10:15:00' ],
            [ hour    => '2026-01-05 10:00:00' ], [ day    => '2026-01-05 00:00:00' ],
            [ week    => '2026-01-05 00:00:00' ], [ month  => '2026-01-01 00:00:00' ],
            [ quarter => '2026-01-01 00:00:00' ], [ year   => '2026-01-01 00:00:00' ] )
        {
            my ( $name, $start ) = @$unit;
            $case->( "date_trunc $name", orders => sub {
                    $from->( orders => $E->date_trunc( $name, 'placed' )->as('a'),
                        $E->date_trunc( $name, 'local_at' )->as('b') )->where( $E->eq( 'id', 1 ) ) },
                "$start|$start", @no_trunc );
        }
        $case->( 'weeks start on Monday', orders => sub {
                $from->( orders => 'id', $E->date_trunc( 'week', 'placed' )->as('a'),
                    $E->date_trunc( 'week', 'day' )->as('b') )->order_by('id') },
            join( ' ', '1|2026-01-05 00:00:00|2026-01-05 00:00:00', '2|2026-01-05 00:00:00|2026-01-05 00:00:00',
                '3|2026-01-12 00:00:00|2026-01-12 00:00:00', '4|2026-05-25 00:00:00|2026-05-25 00:00:00',
                '5|NULL|NULL' ), @no_trunc );
        $case->( 'quarters', orders => sub {
                $from->( orders => $E->date_trunc( 'quarter', 'day' )->as('a') )->where( $E->eq( 'id', 4 ) ) },
            '2026-04-01 00:00:00', @no_trunc );
        my $month = $E->date_trunc( 'month', 'placed' );
        $case->( 'group, order and filter by date_trunc', orders => sub {
                $from->( orders => $month->as('m'), $E->count->as('n') )
                  ->where( $E->gte( $month, '2026-01-01' ) )->group_by($month)->order_by( $month, 'desc' ) },
            '2026-05-01 00:00:00|1 2026-01-01 00:00:00|3', @no_trunc );
        $case->( 'date_trunc in a list', orders => sub {
                $from->( orders => 'id' )->where( $E->in( $E->date_trunc( 'day', 'placed' ),
                    [ '2026-01-12', '2026-01-05 00:00:00' ] ) )->order_by('id') }, '1 3', @no_trunc );
        $case->( 'date_trunc between', orders => sub {
                $from->( orders => 'id' )->where( $E->between( $E->date_trunc( 'month', 'local_at' ),
                    '2026-02-01', '2026-12-01' ) ) }, '4', @no_trunc );
        $case->( 'date_trunc against its own field', orders => sub {
                $from->( orders => 'id' )->where( $E->eq( $E->date_trunc( 'day', 'placed' ),
                        $E->field('placed') ) ) },
            '3', @no_trunc );

        $case->( 'statistics', orders => sub {
                $from->( orders => 'status', map { $E->$_('total')->as($_) } qw(stddev stddev_pop variance var_pop) )
                  ->group_by('status')->order_by('status') },
            'closed|NULL|0|NULL|0 lost|NULL|0|NULL|0 open|7.071067812|5|50|25', 'sqlite' );
        $case->( 'statistics keep small variances', empty => sub {
                $dbh->do('INSERT INTO qf_empty VALUES (0.01), (0.02)');
                $from->( empty => $E->var_samp('n')->as('a'), $E->stddev_pop('n')->as('b') ) },
            '5e-05|0.005', 'sqlite' );
        $dbh->do('DELETE FROM qf_empty');
        $case->( 'statistics of no rows', empty => sub {
                $from->( empty => map { $E->$_('n')->as($_) } qw(stddev_samp stddev_pop var_samp var_pop) ) },
            'NULL|NULL|NULL|NULL', 'sqlite' );
        $case->( 'statistics over a window', orders => sub {
                $from->( orders => 'id', $E->window( 'variance', ['total'], partition_by => ['status'] )->as('v') )
                  ->where( $E->eq( 'status', 'open' ) )->order_by('id') }, '1|50 2|50', 'sqlite' );

        my $quantified = sub {
            my ( $label, $compare, $expected ) = @_;
            $case->( $label, orders => sub { $from->( orders => 'id' )->where( $compare->() )->order_by('id') },
                $expected, 'sqlite' );
        };
        my $amounts = $from->( archive => 'amount' );
        my $known   = $amounts->where( $E->not_null('amount') );
        $quantified->( 'greater than all', sub { $E->compare_all( 'gt', 'total', $domain{archive},
                $known->where( $E->eq( 'ref', 1 ) ) ) }, '2 3 5' );
        $quantified->( 'less than any', sub { $E->compare_any( 'lt', 'total', $domain{archive}, $known ) }, '1 2 3 5' );
        $quantified->( 'equal to any', sub { $E->compare_any( 'eq', 'total', $domain{archive}, $known ) }, '1' );
        $quantified->( 'different from all', sub { $E->compare_all( 'ne', 'total', $domain{archive}, $known ) }, '2 3 5' );
        $quantified->( 'a NULL in the subquery makes ALL unknown',
            sub { $E->compare_all( 'ne', 'total', $domain{archive}, $amounts ) }, '' );
        $quantified->( 'ANY skips a NULL', sub { $E->compare_any( 'eq', 'total', $domain{archive}, $amounts ) }, '1' );
        $quantified->( 'ALL of no rows is true', sub { $E->compare_all( 'gt', 'total', $domain{empty},
                $from->( empty => 'n' ) ) }, '1 2 3 4 5' );
        $quantified->( 'ANY of no rows is false', sub { $E->compare_any( 'gt', 'total', $domain{empty},
                $from->( empty => 'n' ) ) }, '' );
        $quantified->( 'the negation of ANY', sub { $E->not( $E->compare_any( 'eq', 'total', $domain{archive}, $known ) ) },
            '2 3 5' );
        $quantified->( 'a limited subquery with parameters around it', sub {
                $E->all( $E->in( 'status', [qw(open closed)] ), $E->compare_any( 'lte', 'total', $domain{archive},
                        $known->where( $E->gt( 'amount', 5 ) )->order_by( 'amount', 'asc' )->limit(1) ),
                    $E->ne( 'code', 'Z' ) ) }, '1' );
        $quantified->( 'an aggregate subquery', sub { $E->compare_any( 'eq', 'id', $domain{archive},
                $from->( archive => $E->max('ref') )->where( $E->lt( 'ref', 5 ) ) ) }, '1' );
        $quantified->( 'instants', sub { $E->compare_all( 'gt', 'placed', $domain{archive},
                $from->( archive => 'placed' )->where( $E->not_null('placed') ) ) }, '1 2 3 4' );

        my @no_json = $adapter->supports('json_exists') ? () : ($kind);
        my $exists  = sub {
            my ( $label, $path, $expected ) = @_;
            $case->( "json_exists $label", docs => sub {
                    $from->( docs => 'id' )->where( $E->json_exists( 'doc', $path ) )->order_by('id') },
                $expected, @no_json );
        };
        $exists->( 'finds a value and a JSON null', [qw(a b)], '1 2' );
        $exists->( 'finds any kind of value',       ['a'],     '1 2 3 4 5 6' );
        $exists->( 'reads a number as index or key', [qw(a 0)], '4 5' );
        $exists->( 'nested indexes',                [qw(a 1 0)], '4' );
        $exists->( 'past the end of an array',      [qw(a 2)],   '' );
        $case->( 'json_exists negated', docs => sub {
                $from->( docs => 'id' )->where( $E->not( $E->json_exists( 'doc', [qw(a b)] ) ),
                )->order_by('id') }, '3 4 5 6 7 8 9', @no_json );
        is( eval { $engine{docs}->compile( $from->( docs => 'id' )
                  ->where( $E->json_exists( 'doc', [ 1 .. 5 ] ) ) ); 1 } ? 'ok' : $@->code,
            $kind eq 'postgresql' ? 'ok' : 'unsupported_feature', 'json_exists with five numeric segments' )
          unless @no_json;
        $case->( 'json_exists with json_text', docs => sub {
                $from->( docs => 'id', $E->json_text( 'doc', [qw(a b)] )->as('b') )
                  ->where( $E->json_exists( 'doc', [qw(a b)] ) )->order_by('id') }, '1|1 2|NULL', @no_json );

        # Text stays the text it is, and beside numbers is a number. Order 4 has
        # no total, and archive row 9 no label.
        my $first = sub {
            my ( $value, $name, $key, $id ) = @_;
            my $rows = eval { $engine{$name}->all( $from->( $name => $value->as('v') )->where( $E->eq( $key, $id ) ) )->{rows} };
            return $rows ? $rows->[0][0] : $@->code;
        };
        my $text = sub { $E->literal("$_[0]") };
        my $id   = $E->gt( 'id', 0 );
        for my $like ( '00701', '701', '+5', '1.50', '1e3', '-0', ' 7' ) {
            my %same = (
                case            => $E->case( [ $id, $text->($like) ] ),
                'case and else' => $E->case( [ $E->lt( 'id', 0 ), 'code' ], else => $text->($like) ),
                cast            => $E->cast( $text->($like), 'string' ),
                coalesce        => $E->coalesce( $text->($like), $text->('008') ),
                'nested'        => $E->coalesce( $E->nullif( 'code', $text->('D') ), $E->case( [ $id, $text->($like) ] ) ),
                'concat'        => $E->coalesce( $E->case( [ $id, $text->($like) ] ), 'code' ),
            );
            is( $first->( $same{$_}, 'orders', 'id', 4 ), $like, "$_ keeps the text '$like'" ) for sort keys %same;
            is( $first->( $E->coalesce( 'label', $text->($like) ), 'archive', 'ref', 9 ), $like, "coalesce of a field keeps it" );
        }
        for my $read (
            [ 'a decimal field',     $E->coalesce( 'total', $text->('007') ),                                  7 ],
            [ 'and an exponent',     $E->coalesce( 'total', $text->('1.5e2') ),                                150 ],
            [ 'an integer field',    $E->case( [ $E->lt( 'id', 0 ), 'id' ], else => $text->('007') ),          7 ],
            [ 'a case in coalesce',  $E->coalesce( 'total', $E->case( [ $id, $text->('007') ] ) ),              7 ],
            [ 'arithmetic',          $E->add( 'id', $text->('1') ),                                            5 ],
            [ 'another number',      $E->coalesce( $E->nullif( 'id', $E->literal(4) ), $E->literal(3.5) ),      3.5 ],
            [ 'an integer cast',     $E->add( $E->cast( $text->('007'), 'integer' ), $E->literal(1) ),          8 ],
          )
        {
            my ( $beside, $value, $want ) = @$read;
            cmp_ok( $first->( $value, 'orders', 'id', 4 ), '==', $want, "text is a number beside $beside" );
        }
        is( $first->( $E->coalesce( 'total', $text->('none') ), 'orders', 'id', 4 ), 'invalid_value_expression', 'text that is no number is refused there' );
        is( $first->( $E->coalesce( 'label', $E->literal(7) ), 'archive', 'ref', 9 ), 'invalid_value_expression', 'and so is a number beside text' );
        is( $first->( $E->coalesce( 'label', [ 'literal', 7, 'string' ] ), 'archive', 'ref', 9 ), '7', 'whose type can be given' );
        is( $first->( $E->value( [ 'case', [ [ 'gt', 'id', 0 ], [ 'literal', '00701' ] ] ] ), 'orders', 'id', 4 ), '701', 'the AST of value reads digits as a number' );

        my @no_lateral = $adapter->supports('lateral_join') ? () : ($kind);
        my $counted    = sub { $from->( archive => $E->count->as('n') )->where( $E->eq( 'ref', shift ) ) };
        for my $type (qw(left inner cross)) {
            $case->( "uncorrelated lateral, $type", orders => sub {
                    $from->( orders => 'id', $E->field('a.n')->as('n') )
                      ->lateral_join( 'a', $domain{archive}, $counted->(1), type => $type )
                      ->where( $E->lt( 'id', 3 ) )->order_by('id') }, '1|2 2|2', @no_lateral );
        }
        for my $join ( [ left => '1|NULL 2|NULL' ], [ inner => '' ], [ cross => '' ] ) {
            $case->( "uncorrelated lateral without rows, $join->[0]", orders => sub {
                    $from->( orders => 'id', $E->field('a.ref')->as('ref') )
                      ->lateral_join( 'a', $domain{archive},
                        $from->( archive => 'ref' )->where( $E->eq( 'ref', 99 ) ), type => $join->[0] )
                      ->where( $E->lt( 'id', 3 ) )->order_by('id') }, $join->[1], @no_lateral );
        }
        $case->( 'uncorrelated lateral of a set operation', orders => sub {
                $from->( orders => 'id', $E->field('a.n')->as('n') )->lateral_join( 'a', $domain{orders},
                    $from->( orders => 'id' )->where( $E->eq( 'id', 5 ) )
                      ->union( $domain{archive}, $from->( archive => 'ref' )->where( $E->eq( 'ref', 8 ) ) ),
                    columns => ['n'] )->where( $E->eq( 'id', 2 ) )->order_by('a.n') }, '2|5 2|8', @no_lateral );

        my @no_order = $kind eq 'postgresql' || $adapter->supports('ordered_related_collections') ? () : ($kind);
        my $values   = sub {
            my ( $label, $build, $expected, @refuses ) = @_;
            $case->( "related_values $label", orders => sub {
                    $from->( orders => 'id', $build->()->as('v') )->where( $E->lt( 'id', 4 ) )->order_by('id') },
                $expected, @refuses );
        };
        my $by_id = [ [ 'id', 'asc' ] ];
        $values->( 'of strings', sub { $E->related_values( 'lines', 'sku', order_by => $by_id ) },
            '1|[a,b,a] 2|[c] 3|[]', @no_order );
        $values->( 'of decimals', sub { $E->related_values( 'lines', 'price', order_by => [ [ 'price', 'desc' ] ] ) },
            '1|[10.5,7,2.25] 2|[1] 3|[]', @no_order );
        $values->( 'with a limit and filter', sub { $E->related_values( 'lines', 'qty',
                filters => [ [ 'sku', 'a' ] ], order_by => $by_id, limit => 1 ) }, '1|[3] 2|[] 3|[]', @no_order );
        $values->( 'without an order', sub { $E->related_values( 'lines', 'qty', filters => [ [ 'sku', 'b' ] ] ) },
            '1|[1] 2|[] 3|[]' );
        my $rows = $engine{orders}->all( $from->( orders =>
              $E->related_values( 'lines', 'price', filters => [ [ 'id', 1 ] ] )->as('v') )
              ->where( $E->eq( 'id', 1 ) ) )->{rows};
        is( $rows->[0][0][0], $kind eq 'postgresql' ? '10.50' : '10.5',
            'a decimal is the text a collection gives it' );

        $case->( 'typed helpers', orders => sub {
                $from->( orders => 'id',
                    $E->coalesce( 'total', $E->literal(0) )->as('a'),
                    $E->nullif( 'code', $E->literal('A') )->as('b'),
                    $E->case( [ $E->eq( 'status', 'open' ), $E->literal('yes') ], else => $E->literal('no') )->as('c'),
                    $E->cast( 'id', 'string' )->as('d'),
                    $E->add( $E->multiply( 'id', $E->literal(2) ), $E->literal(1) )->as('e') )
                  ->where( $E->in( 'id', [ 1, 4 ] ) )->order_by('id') },
            '1|10|NULL|yes|1|3 4|0|D|no|4|9' );

        $case->( 'nullif with NULL is the value itself', orders => sub {
                $from->( orders => $E->nullif( 'code', $E->literal(undef) )->as('v') )->where( $E->lt( 'id', 3 ) )->order_by('id') }, 'A B' );

        if ( $adapter->can('bounded_result_statement')
            && ( $kind eq 'postgresql' || $adapter->supports('bounded_related_collections') ) )
        {
            my $read = $from->( orders => 'id', $E->related_values( 'lines', 'price' )->as('v') )
              ->where( $E->lt( 'id', 4 ) )->order_by('id');
            is( join( ' ', map { join '|', map { text($_) } @$_ }
                    @{ Selecto::BoundedQuery->all( $engine{orders}, $read, max_rows => 10 )->{rows} } ),
                '1|[10.5,2.25,7] 2|[1] 3|[]', 'related_values in a bounded read' );
            my $small = $engine{orders}->with_limits( Selecto::Limits->new( max_collection_rows => 2 ) );
            is( eval { Selecto::BoundedQuery->all( $small, $read, max_rows => 10 ); 1 } ? 'ok' : $@->code,
                'result_limit_exceeded', 'and its row cap' );
            my $any = $from->( orders => 'id' )
              ->where( $E->compare_any( 'eq', 'id', $domain{archive}, $from->( archive => 'ref' ) ) );
            is( eval { Selecto::BoundedQuery->all( $engine{orders}, $any, max_rows => 10 ); 1 } ? 'ok' : $@->message,
                'quantified subqueries are unavailable for bounded results', 'a bounded read refuses a quantified subquery' );
        }

        zones( $kind, $dbh, $adapter ) if $kind eq 'postgresql' || $kind eq 'duckdb';
        is( eval { $engine{orders}->compile( $from->( orders =>
                      $E->date_trunc( 'day', 'placed', timezone => 'America/Denver' )->as('d') ) ); 1 }
            ? 'ok' : $@->code, 'unsupported_feature', 'another zone than UTC is refused' )
          if $kind eq 'mysql' || $kind eq 'mariadb';

        $dbh->do("DROP TABLE $_") for qw(qf_lines qf_orders qf_archive qf_docs qf_empty qf_codes);
        $dbh->disconnect;
    };
}

done_testing;
