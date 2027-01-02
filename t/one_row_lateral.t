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

# A to-one association that leads to a derived table with per, order_by and
# limit 1 (see one_row_per_owner.t). PostgreSQL looks for the one row of each
# owner with a lateral join where that gives the same rows as the window over the
# whole table, and every other shape keeps the window.
my $x       = 'Selecto::Expression';
my %integer = ( type => 'integer' );
my %string  = ( type => 'string' );

# What differs from the plain case: keys of the association, of the derived table
# and of its query, and the tenant.
sub contract {
    my (%change) = @_;
    my $rows     = $change{tenant} ? { tenant => 'tenant_id' } : 'shared';
    my %tenant   = $change{tenant} ? ( tenant_id => {%integer} ) : ();
    my %columns  = (
        %tenant,
        id        => {%integer},
        client_id => {%integer},
        group_id  => {%integer},
        terms     => {%string},
    );
    my $document = {
        schema_version => 3,
        name           => 'quotes',
        tenants        => $change{tenants},
        source         => {
            source_table => 'quotes',
            rows         => $rows,
            primary_key  => 'id',
            columns      => { %tenant, map { $_ => {%integer} } qw(id customer_id wanted amount) },
            associations => {
                customer => {
                    to => 'customers', cardinality => 'one', join => 'left', on => { customer_id => 'client_id' },
                },
                setting => {
                    to          => 'current_settings',
                    cardinality => 'one',
                    join        => 'left',
                    on          => { customer_id => 'client_id' },
                    where       => [ [ 'eq', 'group_id', 4 ] ],
                    %{ $change{association} // {} },
                },
            },
        },
        schemas => {
            customers => {
                source_table => 'customers',
                rows         => 'shared',
                primary_key  => 'client_id',
                columns      => { client_id => {%integer}, name => {%string} },
            },
            groups => {
                source_table => 'setting_groups',
                rows         => 'shared',
                primary_key  => 'id',
                columns      => { id => {%integer}, title => {%string} },
            },
            customer_settings => {
                source_table => 'customer_settings',
                rows         => $rows,
                primary_key  => 'id',
                columns      => {
                    %columns,
                    priority => {%integer},
                    urgency  => { %integer, computed => { kind => 'expression', expression =>
                        [ 'subtract', [ 'literal', 10 ], [ 'field', 'priority' ] ] } },
                },
            },
            current_settings => {
                primary_key => [ ( $change{tenant} ? 'tenant_id' : () ), 'client_id', 'group_id' ],
                columns     => \%columns,
                query       => {
                    from     => 'customer_settings',
                    select   => [ sort keys %columns ],
                    per      => [ ( $change{tenant} ? 'tenant_id' : () ), 'client_id', 'group_id' ],
                    order_by => [ [ 'priority', 'desc' ], [ 'id', 'asc' ] ],
                    limit    => 1,
                    %{ $change{query} // {} },
                },
                %{ $change{derived} // {} },
            },
            %{ $change{schemas} // {} },
        },
    };

    # undef takes a key away.
    for my $part ( $document, $document->{source}{associations}{setting}, $document->{schemas}{current_settings}{query} ) {
        delete $part->{$_} for grep { !defined $part->{$_} } keys %$part;
    }
    return $document;
}

my @tables = (
    'CREATE TEMP TABLE quotes (id INTEGER, tenant_id INTEGER, customer_id INTEGER, wanted INTEGER, amount INTEGER)',
    'CREATE TEMP TABLE customers (client_id INTEGER, name TEXT)',
    'CREATE TEMP TABLE setting_groups (id INTEGER, title TEXT)',
    'CREATE TEMP TABLE customer_settings (id INTEGER, tenant_id INTEGER, client_id INTEGER, group_id INTEGER, priority INTEGER, terms TEXT)',
    # Tenants 1 and 2 share the customers, which are rows of a shared table.
    'INSERT INTO quotes VALUES (1, 1, 1, 4, 100), (2, 1, 1, 9, 50), (3, 1, 2, 4, 25), (4, 1, 3, 9, 10), (5, 1, 4, 4, 5),
        (6, 1, NULL, 4, 1), (7, 2, 1, 4, 7), (8, 2, 2, 4, 8)',
    q{INSERT INTO customers VALUES (1, 'Ash'), (2, 'Birch'), (3, 'Cedar'), (4, 'Dogwood')},
    q{INSERT INTO setting_groups VALUES (4, 'Terms'), (9, 'Cash')},
    q{INSERT INTO customer_settings VALUES
        (13, 1, 1, 4, 5, 'net 90'), (11, 1, 1, 4, 1, 'net 30'), (12, 1, 1, 4, 5, 'net 60'),
        (14, 1, 1, 9, 9, 'cash'), (15, 1, 2, 4, 1, 'net 10'), (16, 1, 3, 9, 1, 'cash'),
        (21, 2, 1, 4, 7, 'two'), (22, 2, 2, 4, NULL, 'none'), (23, 2, 2, 4, 3, 'three')},
);

sub plain_values {
    my ($rows) = @_;
    return [ map { [ map { defined($_) && /\A-?[0-9]+(?:\.0+)?\z/ ? 0 + $_ : $_ } @$_ ] } @$rows ];
}

my %connect = (
    sqlite     => sub { return DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } ) },
    postgresql => sub { return TestPostgreSQL->connect },
    duckdb     => sub { return DBI->connect( 'dbi:DuckDB:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } ) },
);
my %missing = (
    ( TestPostgreSQL->configured ? () : ( postgresql => 1 ) ),
    ( eval { require DBD::DuckDB; 1 } ? () : ( duckdb => 1 ) ),
);
my %adapter = ( sqlite => 'Selecto::SQLite', postgresql => 'Selecto::PostgreSQL', duckdb => 'Selecto::DuckDB' );
my %dbh;
for my $backend ( grep { !$missing{$_} } sort keys %connect ) {
    $dbh{$backend} = $connect{$backend}->();
    $dbh{$backend}->do($_) for @tables;
}

sub engine {
    my ( $backend, $document, @options ) = @_;
    return Selecto::Engine->new(
        domain  => Selecto::Domain->parse( $document, strict => 1 ),
        adapter => $adapter{$backend}->new( dbh => $dbh{$backend}, temporary_relations => 1 ),
        @options,
    );
}

# The SQL for PostgreSQL needs no server, only a handle that is never used.
sub postgresql_sql {
    my ( $document, $build, @options ) = @_;
    my $engine = Selecto::Engine->new(
        domain  => Selecto::Domain->parse( $document, strict => 1 ),
        adapter => Selecto::PostgreSQL->new( dbh => bless( {}, 'NoDatabase' ) ), @options,
    );
    return $engine->compile( $build->($engine) )->sql;
}

my $choice = sub { $_[0]->query->select( 'id', 'setting.id', 'setting.terms' )->order_by('id') };
my %asks   = (
    rows   => $choice,
    count  => sub { $_[0]->query->select( $x->count, $x->count_field('setting.id'), $x->sum('amount') ) },
    filter => sub { $choice->( $_[0] )->where( $x->eq( 'setting.terms', 'net 60' ) ) },
    passed => sub { $choice->( $_[0] )->where( $x->eq( 'setting.terms', 'net 90' ) ) },
    absent => sub { $choice->( $_[0] )->where( $x->is_null('setting.id') ) },
    order  => sub { $_[0]->query->select( 'id', 'setting.terms' )->order_by( 'setting.terms', 'desc_nulls_last' )->order_by('id') },
    groups => sub { $_[0]->query->select( 'setting.terms', $x->count )->where( $x->not_null('setting.id') )
            ->group_by('setting.terms')->order_by('setting.terms') },
    page   => sub { $choice->( $_[0] )->limit(2)->offset(2) },
    exists => sub { $choice->( $_[0] )->where( $x->exists( 'setting', $x->eq( 'terms', 'net 60' ) ) ) },
);

# Each shape: the form for PostgreSQL, and the setting chosen for each quote.
my $unmatched = [ [ 4, undef ], [ 5, undef ], [ 6, undef ] ];
my $by_id     = [ [ 'id', 'asc' ] ];
my @shapes = (
    [ 'the plain case', 'lateral', { query => { order_by => $by_id } },
        [ [ 1, 11 ], [ 2, 11 ], [ 3, 15 ], @$unmatched, [ 7, 11 ], [ 8, 15 ] ] ],
    [ 'several keys in the order', 'lateral', { query => { order_by => [ [ 'priority', 'desc_nulls_last' ], [ 'id', 'asc' ] ] } },
        [ [ 1, 21 ], [ 2, 21 ], [ 3, 23 ], @$unmatched, [ 7, 21 ], [ 8, 23 ] ] ],
    [ 'an inner join', 'lateral', { association => { join => 'inner' }, query => { order_by => $by_id } },
        [ [ 1, 11 ], [ 2, 11 ], [ 3, 15 ], [ 7, 11 ], [ 8, 15 ] ] ],
    [ 'a where of the query', 'lateral', { query => { order_by => $by_id, where => [ [ 'gt', 'priority', 1 ] ] } },
        [ [ 1, 12 ], [ 2, 12 ], [ 3, 23 ], @$unmatched, [ 7, 12 ], [ 8, 23 ] ] ],
    [ 'an order by a computed column', 'lateral', { query => { order_by => [ [ 'urgency', 'asc_nulls_last' ], [ 'id', 'asc' ] ] } },
        [ [ 1, 21 ], [ 2, 21 ], [ 3, 23 ], @$unmatched, [ 7, 21 ], [ 8, 23 ] ] ],
    [ 'a key that the owner names', 'lateral',
        { association => { on => { customer_id => 'client_id', wanted => 'group_id' }, where => undef }, query => { order_by => $by_id } },
        [ [ 1, 11 ], [ 2, 14 ], [ 3, 15 ], [ 4, 16 ], [ 5, undef ], [ 6, undef ], [ 7, 11 ], [ 8, 15 ] ] ],
    [ 'a key that where compares with the owner', 'lateral',
        { association => { where => [ [ 'eq', 'group_id', [ 'this', 'wanted' ] ] ] }, query => { order_by => $by_id } },
        [ [ 1, 11 ], [ 2, 14 ], [ 3, 15 ], [ 4, 16 ], [ 5, undef ], [ 6, undef ], [ 7, 11 ], [ 8, 15 ] ] ],
    [ 'a key that the query itself fixes', 'lateral',
        { association => { where => undef }, query => { order_by => $by_id, where => [ [ 'eq', 'group_id', 9 ] ] } },
        [ [ 1, 14 ], [ 2, 14 ], [ 3, undef ], [ 4, 16 ], [ 5, undef ], [ 6, undef ], [ 7, 14 ], [ 8, undef ] ] ],

    # A condition on a column that is not in per asks about the chosen row. Setting
    # 12 would pass it, but 11 comes first.
    [ 'a condition on the chosen row', 'lateral',
        { association => { where => [ [ 'eq', 'group_id', 4 ], [ 'eq', 'terms', 'net 60' ] ] }, query => { order_by => $by_id } },
        [ map { [ $_, undef ] } 1 .. 8 ] ],
    [ 'a group that is not in per', 'lateral',
        {
            query   => { per => ['client_id'], order_by => [ [ 'priority', 'desc_nulls_last' ], [ 'id', 'asc' ] ] },
            derived => { primary_key => 'client_id' },
        },
        [ [ 1, undef ], [ 2, undef ], [ 3, 23 ], @$unmatched, [ 7, undef ], [ 8, 23 ] ] ],
    [ 'another comparison with per', 'window', { association => { where => [ [ 'lt', 'group_id', 5 ] ] }, query => { order_by => $by_id } },
        [ [ 1, 11 ], [ 2, 11 ], [ 3, 15 ], @$unmatched, [ 7, 11 ], [ 8, 15 ] ] ],
    [ 'one of several groups', 'window', { association => { where => [ [ 'in', 'group_id', [4] ] ] }, query => { order_by => $by_id } },
        [ [ 1, 11 ], [ 2, 11 ], [ 3, 15 ], @$unmatched, [ 7, 11 ], [ 8, 15 ] ] ],
    [ 'a table that is derived itself', 'window',
        {
            query   => { from => 'late_settings', order_by => $by_id },
            schemas => {
                late_settings => {
                    primary_key => 'id',
                    columns     => { id => {%integer}, client_id => {%integer}, group_id => {%integer}, terms => {%string} },
                    query       => {
                        from => 'customer_settings', select => [qw(id client_id group_id terms)], where => [ [ 'gt', 'id', 11 ] ],
                    },
                },
            },
        },
        [ [ 1, 12 ], [ 2, 12 ], [ 3, 15 ], @$unmatched, [ 7, 12 ], [ 8, 15 ] ] ],
    [ 'a join below the chosen row', 'lateral',
        {
            query   => { order_by => $by_id },
            derived => { associations => { group => { to => 'groups', cardinality => 'one', join => 'inner', on => { group_id => 'id' } } } },
        },
        [ [ 1, 11 ], [ 2, 11 ], [ 3, 15 ], @$unmatched, [ 7, 11 ], [ 8, 15 ] ] ],
);

for my $shape (@shapes) {
    my ( $name, $form, $change, $chosen ) = @$shape;
    subtest $name => sub {
        my $document = contract(%$change);
        my $sql      = postgresql_sql( $document, $choice );
        if ( $form eq 'lateral' ) {
            like $sql,   qr/JOIN LATERAL \(SELECT .* LIMIT 1\) AS j_setting ON /, 'PostgreSQL looks for one row';
            unlike $sql, qr/ROW_NUMBER|WITH /,                                    'and numbers none';
        }
        else {
            like $sql,   qr/\AWITH .*ROW_NUMBER/, 'PostgreSQL numbers the rows';
            unlike $sql, qr/LATERAL/,             'and has no lateral join';
        }
        my %asked = %asks;
        $asked{below} = sub { $_[0]->query->select( 'id', 'setting.id', 'setting.group.title' )->order_by('id') }
          if $change->{derived}{associations};
        my %answers;
        for my $backend ( sort keys %dbh ) {
            my $engine = engine( $backend, $document );
            for my $form ( $backend eq 'postgresql' ? ( 'lateral', 'window' ) : 'window' ) {
                no warnings 'redefine';
                local *Selecto::PostgreSQL::_reads_one_row = sub { $form eq 'lateral' };
                for my $ask ( sort keys %asked ) {
                    my $result = eval { $engine->all( $asked{$ask}->($engine) ) };
                    diag "$backend, $form, $ask: $@" unless $result;
                    $answers{$ask}{"$backend $form"} = $result && plain_values( $result->{rows} );
                }
            }
        }
        is_deeply [ map { [ @$_[ 0, 1 ] ] } @{ $answers{rows}{'sqlite window'} } ], $chosen, 'the chosen settings';
        for my $ask ( sort keys %answers ) {
            my $expected = $answers{$ask}{'sqlite window'};
            is_deeply $answers{$ask}{$_}, $expected, "$ask: $_" for sort keys %{ $answers{$ask} };
        }
    };
}

# The place of each condition, and the shapes whose rows are not single rows of
# the table.
{
    my ($inside) = postgresql_sql( contract(), $choice ) =~ /LATERAL \((.*?) LIMIT 1\) AS j_setting ON TRUE/;
    like $inside, qr/s0\.customer_id = __drv_base\.client_id AND __drv_base\.group_id = \$1/,
      'the key and the group of the association stand inside';
    my $after = postgresql_sql(
        contract( association => { where => [ [ 'eq', 'group_id', 4 ], [ 'eq', 'terms', 'net 60' ] ] } ), $choice );
    like $after, qr/LIMIT 1\) AS j_setting ON j_setting\.terms = \$2/, 'a condition on the chosen row stands outside';
}
for my $case (
    [ 'group_by', { per => undef, order_by => undef, limit => undef, group_by => [ 'client_id', 'group_id' ] } ],
    [ 'group_by with per', { order_by => [ [ 'id', 'asc' ] ], group_by => [ 'client_id', 'group_id' ] } ],
  )
{
    my ( $name, $query ) = @$case;
    my $document = contract( query => {
        %$query,
        select => [ 'client_id', 'group_id', { aggregate => 'max', field => 'id', as => 'id' },
            { aggregate => 'max', field => 'terms', as => 'terms' } ],
    } );
    my $sql = postgresql_sql( $document, $choice );
    like $sql,   qr/\AWITH current_settings AS \(.*GROUP BY/, "$name: the query stays in front";
    unlike $sql, qr/LATERAL/,                                 "$name: no lateral join";
}
{
    my $document = contract( association => { join => 'right' } );
    my $sql      = postgresql_sql( $document, $choice );
    like $sql,   qr/ROW_NUMBER/, 'a right join keeps rows without an owner, so it needs the whole table';
    unlike $sql, qr/LATERAL/,    'and no lateral join';
}

# Tenants 1 and 2 have settings for the same customers. Each sees its own, and a
# domain of all tenants gives each quote the setting of its own tenant.
my %tenants = ( tenant => 1, query => { order_by => [ [ 'id', 'desc' ] ] } );
my @own     = ( [ 1, 13 ], [ 2, 13 ], [ 3, 15 ], @$unmatched );
my @other   = ( [ 7, 21 ], [ 8, 23 ] );
my $chosen  = sub { $_[0]->query->select( 'id', 'setting.id' )->order_by('id') };
for my $case ( [ 'tenant 1', \@own, 1 ], [ 'tenant 2', \@other, 2 ], [ 'all tenants', [ @own, @other ] ] ) {
    my ( $name, $expected, $tenant ) = @$case;
    my $document = contract( %tenants, defined $tenant ? () : ( tenants => 'all' ) );
    my @scope    = defined $tenant ? ( scope => { tenant => $tenant } ) : ();
    like postgresql_sql( $document, $chosen, @scope ),
      qr/LATERAL \(.* WHERE .*(?:s0\.tenant_id = __drv_base\.tenant_id|__drv_base\.tenant_id = \$\d).* LIMIT 1\) AS j_setting ON .*s0\.tenant_id = j_setting\.tenant_id/,
      "$name: the tenant is compared inside and in ON";
    for my $backend ( sort keys %dbh ) {
        my $engine = engine( $backend, $document, @scope );
        my $result = eval { $engine->all( $chosen->($engine) ) };
        diag $@ unless $result;
        is_deeply $result && plain_values( $result->{rows} ), $expected, "$name: $backend";
    }
}

# A tenant that is not in per: the window keeps the newest setting of any tenant
# and the pair in ON then refuses it. The lateral join may not do otherwise.
{
    my $loose = contract( tenant => 1, tenants => 'all',
        query   => { per => [ 'client_id', 'group_id' ], order_by => [ [ 'id', 'desc' ] ] },
        derived => { primary_key => [ 'client_id', 'group_id' ] } );
    for my $backend ( sort keys %dbh ) {
        my $engine = engine( $backend, $loose );
        my $result = eval { $engine->all( $chosen->($engine) ) };
        diag $@ unless $result;
        is_deeply $result && plain_values( $result->{rows} ),
          [ ( map { [ $_, undef ] } 1 .. 6 ), @other ], "no tenant in per: $backend";
    }
}

done_testing;
