use lib 't/lib';
use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use JSON::PP ();
use Selecto::Domain;
use Selecto::DuckDB;
use Selecto::Engine;
use Selecto::Expression;
use Selecto::PostgreSQL;
use Selecto::SQLite;
use TestPostgreSQL;

# A derived table reads the computed columns of the table in from like its
# stored ones, in every place that names a column. No database stores them, so
# the derived table has to work them out below its own query.
my $x = 'Selecto::Expression';

my %int    = ( type => 'integer' );
my %string = ( type => 'string' );

# Each entry is a derived table over orders (or the one named in from), and the
# association that leads to it from the customer.
my %derived = (
    best => {
        query => {
            from => 'orders', select => [qw(tenant_id id customer_id total)],
            per  => ['customer_id'], order_by => [ [ 'total', 'desc' ], [ 'id', 'asc' ] ], limit => 1,
        },
        key => ['customer_id'], columns => { id => {%int}, customer_id => {%int}, total => {%int} },
    },
    best_unselected => {
        query => {
            from => 'orders', select => [qw(tenant_id id customer_id)],
            per  => ['customer_id'], order_by => [ [ 'total', 'desc' ], [ 'id', 'asc' ] ], limit => 1,
        },
        key => ['customer_id'], columns => { id => {%int}, customer_id => {%int} },
    },
    best_of_size => {
        query => {
            from => 'orders', select => [qw(tenant_id id customer_id size)],
            per  => [ 'customer_id', 'size' ], order_by => [ [ 'id', 'asc' ] ], limit => 1,
        },
        key => [ 'customer_id', 'size' ], many => 1,
        columns => { id => {%int}, customer_id => {%int}, size => {%string} },
    },
    sums => {
        query => {
            from     => 'orders',
            select   => [
                'tenant_id', 'customer_id',
                { aggregate => 'sum', field => 'total', as => 'pieces' },
                { aggregate => 'count_distinct', field => 'size', as => 'sizes' },
            ],
            where    => [ [ 'gte', 'total', 15 ] ],
            group_by => [ 'tenant_id', 'customer_id' ],
        },
        key => ['customer_id'], columns => { customer_id => {%int}, pieces => {%int}, sizes => {%int} },
    },
    by_size => {
        query => {
            from     => 'orders',
            select   => [ 'tenant_id', 'customer_id', 'size', { aggregate => 'count', as => 'orders' } ],
            group_by => [ 'tenant_id', 'customer_id', 'size' ],
        },
        key => [ 'customer_id', 'size' ], many => 1,
        columns => { customer_id => {%int}, size => {%string}, orders => {%int} },
    },
    top_two => {
        query => {
            from => 'orders', select => [qw(tenant_id id customer_id)],
            order_by => [ [ 'total', 'desc' ], [ 'id', 'asc' ] ], limit => 2,
        },
        key => ['id'], many => 1, columns => { id => {%int}, customer_id => {%int} },
    },
    top_sum => {
        query => {
            from     => 'orders',
            select   => [ 'tenant_id', 'customer_id', { aggregate => 'sum', field => 'total', as => 'pieces' } ],
            group_by => [ 'tenant_id', 'customer_id' ],
            order_by => [ [ 'pieces', 'desc' ] ], limit => 1,
        },
        key => ['customer_id'], columns => { customer_id => {%int}, pieces => {%int} },
    },
    worked_out => {
        query => {
            from   => 'orders',
            select => [
                'tenant_id', 'id', 'customer_id', 'large',
                { value => [ 'add', [ 'field', 'twice' ], [ 'literal', 1 ] ], as => 'odd' },
                { value => [ 'case', [ [ 'gt', 'total', 25 ], [ 'literal', 'high' ] ], [ 'else', [ 'literal', 'low' ] ] ], as => 'level' },
            ],
        },
        key => ['id'], many => 1,
        columns => {
            id => {%int}, customer_id => {%int}, large => { type => 'boolean' }, odd => {%int}, level => {%string},
        },
    },
    chain => {
        query => {
            from   => 'orders',
            select => [ 'tenant_id', 'id', 'customer_id', { value => [ 'field', 'total' ], as => 'running' } ],
            where  => [ [ 'is_null', 'parent_id' ] ],
            repeat => {
                on     => { id => 'parent_id' },
                select => [
                    'tenant_id', 'id', 'customer_id',
                    { value => [ 'add', [ 'previous', 'running' ], [ 'field', 'total' ] ], as => 'running' },
                ],
                where     => [ [ 'gt', 'total', 5 ] ],
                max_depth => 5,
            },
        },
        key => ['id'], many => 1, columns => { id => {%int}, customer_id => {%int}, running => {%int} },
    },
    sums_of_best => {
        query => {
            from     => 'best', select => [ 'tenant_id', 'customer_id', { aggregate => 'max', field => 'half', as => 'half' } ],
            group_by => [ 'tenant_id', 'customer_id' ],
        },
        key => ['customer_id'], columns => { customer_id => {%int}, half => {%int} },
    },
    places => {
        entries => { from => 'orders', field => 'tags', value => 'tag', position => 'place' },
        key     => [ 'id', 'place' ], many => 1,
        columns => { id => {%int}, customer_id => {%int}, total => {%int}, tag => {%string}, place => {%int} },
    },
);
$derived{best}{more} = {
    half => { type => 'integer', computed => { kind => 'expression', expression => [ 'subtract', [ 'field', 'total' ], [ 'literal', 10 ] ] } },
};

sub contract {
    my ( $use, %more ) = @_;
    my %use = map { $_ => 1 } @$use;
    $use{best} = 1 if $use{sums_of_best};
    my ( %schemas, %associations );
    for my $name ( sort keys %use ) {
        my $one = $derived{$name} // $more{$name};
        $schemas{$name} = {
            primary_key => @{ $one->{key} } == 1 ? $one->{key}[0] : $one->{key},
            columns     => { tenant_id => {%int}, %{ $one->{columns} }, %{ $one->{more} // {} } },
            ( map { $_ => $one->{$_} } grep { $one->{$_} } qw(query entries) ),
        };
        $associations{$name} = {
            to => $name, join => 'left', cardinality => $one->{many} ? 'many' : 'one', on => { id => 'customer_id' },
        };
    }
    return {
        schema_version => 3,
        name           => 'customers',
        source         => {
            source_table => 'customers',
            rows         => { tenant => 'tenant_id' },
            primary_key  => 'id',
            columns      => { tenant_id => {%int}, id => {%int}, name => {%string} },
            associations => \%associations,
        },
        schemas => {
            orders => {
                source_table => 'orders',
                rows         => { tenant => 'tenant_id' },
                primary_key  => 'id',
                columns      => {
                    ( map { $_ => {%int} } qw(tenant_id id customer_id parent_id price pieces) ),
                    tags  => { type => 'array', items => 'string' },
                    total => {
                        type     => 'integer',
                        computed => {
                            kind       => 'expression',
                            expression => [ 'multiply', [ 'field', 'price' ], [ 'coalesce', [ 'field', 'pieces' ], [ 'literal', 1 ] ] ],
                        },
                    },
                    twice => {
                        type     => 'integer',
                        computed => { kind => 'expression', expression => [ 'multiply', [ 'field', 'total' ], [ 'literal', 2 ] ] },
                    },
                    size => {
                        type     => 'string',
                        computed => {
                            kind    => 'bucket', field => 'total',
                            buckets => [ { label => 'small', max => 20 }, { label => 'big', min => 21 } ],
                        },
                    },
                    large => { type => 'boolean', computed => { kind => 'predicate', expression => [ 'gt', 'total', 25 ] } },
                    %{ $more{columns} // {} },
                },
                %{ $more{orders} // {} },
            },
            %schemas,
            %{ $more{schemas} // {} },
        },
    };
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
my %list    = (
    sqlite     => sub { return q{'["} . join( '","', @_ ) . q{"]'} },
    postgresql => sub { return "'{" . join( ',', @_ ) . "}'" },
    duckdb     => sub { return q{['} . join( q{','}, @_ ) . q{']} },
);

# What tenant 1 sees; tenant 2 has the same ids for its own rows.
my @cases = (
    [ best => [qw(id total)], [ [ 1, 3, 40 ], [ 2, 4, 30 ], [ 3, undef, undef ] ] ],
    [ best_unselected => [qw(id)], [ [ 1, 3 ], [ 2, 4 ], [ 3, undef ] ] ],
    [ best_of_size => [qw(size id)], [ [ 1, 'big', 3 ], [ 1, 'small', 1 ], [ 2, 'big', 4 ], [ 3, undef, undef ] ] ],
    [ sums => [qw(pieces sizes)], [ [ 1, 60, 2 ], [ 2, 30, 1 ], [ 3, undef, undef ] ] ],
    [ by_size => [qw(size orders)], [ [ 1, 'big', 1 ], [ 1, 'small', 2 ], [ 2, 'big', 1 ], [ 3, undef, undef ] ] ],
    [ top_two => [qw(id)], [ [ 1, 3 ], [ 2, 4 ], [ 3, undef ] ] ],
    [ top_sum => [qw(pieces)], [ [ 1, 70 ], [ 2, undef ], [ 3, undef ] ] ],
    [ worked_out => [qw(id odd level)], [ [ 1, 1, 21, 'low' ], [ 1, 2, 41, 'low' ], [ 1, 3, 81, 'high' ], [ 2, 4, 61, 'high' ], [ 3, undef, undef, undef ] ] ],
    [ chain => [qw(id running)], [ [ 1, 1, 10 ], [ 1, 2, 30 ], [ 1, 3, 70 ], [ 2, 4, 30 ], [ 3, undef, undef ] ] ],
    [ sums_of_best => [qw(half)], [ [ 1, 30 ], [ 2, 20 ], [ 3, undef ] ] ],
    [ places => [qw(id tag total)], [ [ 1, 1, 'a', 10 ], [ 1, 1, 'b', 10 ], [ 1, 2, 'a', 20 ], [ 1, 3, 'c', 40 ], [ 2, 4, 'a', 30 ], [ 3, undef, undef, undef ] ] ],
);

for my $backend (qw(sqlite postgresql duckdb)) {
    subtest $backend => sub {
        plan skip_all => $missing{$backend} if $missing{$backend};
        my $dbh  = $connect{$backend}->();
        my $tags = $list{$backend};
        my $type = $backend eq 'sqlite' ? 'TEXT' : 'TEXT[]';
        $dbh->do($_) for (
            'CREATE TEMP TABLE customers (tenant_id INTEGER, id INTEGER, name TEXT)',
            "CREATE TEMP TABLE orders (tenant_id INTEGER, id INTEGER, customer_id INTEGER, parent_id INTEGER, price INTEGER, pieces INTEGER, tags $type)",
            q{INSERT INTO customers VALUES (1, 1, 'Ash'), (1, 2, 'Birch'), (1, 3, 'Cedar'), (2, 1, 'Dogwood'), (2, 2, 'Elm')},
            'INSERT INTO orders VALUES '
              . join( ', ',
                '(1, 1, 1, NULL, 10, NULL, ' . $tags->(qw(a b)) . ')',
                '(1, 2, 1, 1,    10, 2,    ' . $tags->('a') . ')',
                '(1, 3, 1, 2,    5,  8,    ' . $tags->('c') . ')',
                '(1, 4, 2, NULL, 30, 1,    ' . $tags->('a') . ')',
                '(2, 1, 1, NULL, 900, 1,   ' . $tags->('z') . ')',
                '(2, 5, 1, 1,    800, 2,   ' . $tags->('z') . ')',
                '(2, 6, 2, NULL, 700, 3,   ' . $tags->('z') . ')' ),
        );
        my $engine_for = sub {
            my ( $tenant, @contract ) = @_;
            return Selecto::Engine->new(
                domain  => Selecto::Domain->parse( contract(@contract), strict => 1 ),
                adapter => $adapter{$backend}->new( dbh => $dbh, temporary_relations => 1 ),
                ( defined $tenant ? ( scope => { tenant => $tenant } ) : () ),
            );
        };
        for my $case (@cases) {
            my ( $name, $fields, $expected ) = @$case;
            my @fields = ( 'id', map { "$name.$_" } @$fields );
            my $rows = eval {
                my $engine = $engine_for->( 1, [$name] );
                $engine->all( $engine->query->select(@fields) )->{rows};
            };
            diag "$name: $@" unless $rows;
            $rows = [ sort { "@{[map { $_ // '' } @$a]}" cmp "@{[map { $_ // '' } @$b]}" }
                  map { [ map { defined($_) && /\A-?[0-9]+(?:\.0+)?\z/ ? 0 + $_ : $_ } @$_ ] } @{ $rows // [] } ];
            is_deeply $rows, $expected, $name or diag explain $rows;
        }
        # A host that reads for every tenant groups and cuts off for each of
        # them, and no tenant's rows are counted among another's.
        my $seen = sub {
            my ( $engine, @fields ) = @_;
            my $result = eval { $engine->all( $engine->query->select(@fields) ) };
            return $@->code . ': ' . $@->message if ref $@;
            die $@ if $@;
            return [ sort map { join '/', map { defined($_) ? $_ =~ s/[.]0+\z//r : '-' } @$_ } @{ $result->{rows} } ];
        };
        is_deeply $seen->( $engine_for->( 2, [ 'best', 'sums' ] ), qw(id best.id best.total sums.pieces) ),
          [ '1/5/1600/2500', '2/6/2100/2100' ], 'the other tenant sees its own rows';

        # A yes or no column in the where of an association.
        my %large = ( to => 'orders', join => 'left', cardinality => 'many', on => { id => 'customer_id' } );
        for my $wanted ( JSON::PP::true, JSON::PP::false ) {
            my $domain = contract( [] );
            $domain->{source}{associations}{picked} = { %large, where => [ [ 'eq', 'large', $wanted ] ] };
            my $engine = Selecto::Engine->new(
                domain  => Selecto::Domain->parse( $domain, strict => 1 ),
                adapter => $adapter{$backend}->new( dbh => $dbh, temporary_relations => 1 ), scope => { tenant => 1 },
            );
            is_deeply $seen->( $engine, qw(id picked.id) ), $wanted ? [ '1/3', '2/4', '3/-' ] : [ '1/1', '1/2', '2/-', '3/-' ],
              'an association may ask for ' . ( $wanted ? 'yes' : 'no' );
        }

        # The table in from is the starting table, whose required filter names a
        # computed column and holds before the rows are counted.
        {
            my $domain = contract(
                ['tally'],
                tally => {
                    query => {
                        from     => 'source',
                        select   => [ 'tenant_id', 'everyone', { aggregate => 'count', as => 'customers' } ],
                        group_by => [ 'tenant_id', 'everyone' ],
                    },
                    key => ['everyone'], columns => { everyone => {%int}, customers => {%int} },
                }
            );
            my $source = $domain->{source};
            $source->{columns}{everyone} = {
                type     => 'integer',
                computed => {
                    kind       => 'expression',
                    expression => [ 'add', [ 'subtract', [ 'field', 'id' ], [ 'field', 'id' ] ], [ 'literal', 1 ] ],
                },
            };
            $source->{columns}{shown} = {
                type     => 'string',
                computed => { kind => 'expression', expression => [ 'coalesce', [ 'field', 'name' ], [ 'literal', '-' ] ] },
            };
            $source->{associations}{tally}{on} = { id => 'everyone' };
            $domain->{required_filters} = [ [ 'ne', 'shown', 'Birch' ] ];
            my $engine = Selecto::Engine->new(
                domain  => Selecto::Domain->parse( $domain, strict => 1 ),
                adapter => $adapter{$backend}->new( dbh => $dbh, temporary_relations => 1 ), scope => { tenant => 1 },
            );
            is_deeply $seen->( $engine, qw(id tally.customers) ), [ '1/2', '3/-' ],
              'the required filters of the starting table hold inside';
        }

        $dbh->disconnect;
    };
}

# What a derived table cannot work out from the row itself is refused.
{
    my $dbh  = $connect{sqlite}->();
    my %lines = ( lines => { to => 'lines', join => 'left', cardinality => 'many', on => { id => 'order_id' } } );
    my %more = (
        orders  => { associations => {%lines} },
        schemas => {
            lines => {
                source_table => 'lines', rows => { tenant => 'tenant_id' }, primary_key => 'id',
                columns      => { map { $_ => {%int} } qw(tenant_id id order_id) },
            },
        },
        columns => {
            line_count => { type => 'integer', computed => { kind => 'association_aggregate', association => 'lines', function => 'count', field => 'id' } },
            next_count => { type => 'integer', computed => { kind => 'expression', expression => [ 'add', [ 'field', 'line_count' ], [ 'literal', 1 ] ] } },
        },
    );
    for my $column (qw(line_count next_count)) {
        my $engine = Selecto::Engine->new(
            domain => Selecto::Domain->parse(
                contract(
                    ['counted'], %more,
                    counted => {
                        query => { from => 'orders', select => [ 'tenant_id', 'id', 'customer_id', $column ] },
                        key   => ['id'], many => 1, columns => { id => {%int}, customer_id => {%int}, $column => {%int} },
                    }
                ),
                strict => 1
            ),
            adapter => Selecto::SQLite->new( dbh => $dbh ), scope => { tenant => 1 },
        );
        eval { $engine->compile( $engine->query->select( 'id', "counted.$column" ) ) };
        is ref($@) ? $@->code : $@, 'unsupported_feature', "$column needs another table";
    }
    $dbh->disconnect;
}

done_testing;
