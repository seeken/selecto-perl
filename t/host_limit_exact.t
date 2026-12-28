use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::CannedPage ();
use Selecto::Domain     ();
use Selecto::Engine     ();
use Selecto::Expression ();
use Selecto::Write      ();

# A limit that the host installs (required_filters, with_required_predicate, the
# required filters of a write context) compares text exactly under eq, ne and in,
# on any column and at any depth. A caller's own filter follows the collation.

my $E = 'Selecto::Expression';
my @backends;
push @backends, map { [ sqlite => @$_ ] }
  [ 'NOCASE',             'TEXT COLLATE NOCASE', 'string',  'MAIN' ],
  [ 'RTRIM',              'TEXT COLLATE RTRIM',  'string',  'main  ' ],
  [ 'NOCASE, undeclared', 'TEXT COLLATE NOCASE', 'unknown', 'MAIN' ]
  if eval { require DBD::SQLite; 1 };
for my $server ( [ mysql => 'SELECTO_PERL_TEST_MYSQL_URL' ],
    [ mariadb => 'SELECTO_PERL_TEST_MARIADB_URL' ] )
{
    my ( $kind, $variable ) = @$server;
    next unless $ENV{$variable} && eval { require DBD::MariaDB; 1 };
    push @backends,
      [ $kind, 'declared', 'VARCHAR(20)', 'string', 'MAIN' ],
      [ $kind, 'undeclared', 'VARCHAR(20)', 'unknown', 'MAIN' ];
}
plan skip_all => 'no SQLite, MySQL or MariaDB driver' unless @backends;

my @TABLES = qw(hle_lines hle_items hle_customers);

sub connection {
    my ($kind) = @_;
    return DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
        { RaiseError => 1, PrintError => 0 } )
      if $kind eq 'sqlite';
    require Selecto::Certification;
    my $dbh = DBI->connect(
        Selecto::Certification::_connection_parts(
            $ENV{ 'SELECTO_PERL_TEST_' . uc($kind) . '_URL' }, $kind
        ),
        { RaiseError => 1, PrintError => 0, mariadb_client_found_rows => 1 }
    );
    $dbh->do(q{SET time_zone = '+00:00'});
    return $dbh;
}

# Items 1 to 4: the site itself, its other spelling, another site, none. Each
# has the customer of its number, and one line that repeats its site.
sub database {
    my ( $kind, $column, $other ) = @_;
    my $dbh = connection($kind);
    $dbh->do("DROP TABLE IF EXISTS $_") for @TABLES;
    $dbh->do($_)
      for
"CREATE TABLE hle_customers (id INTEGER PRIMARY KEY, region $column)",
"CREATE TABLE hle_items (id INTEGER PRIMARY KEY, site $column, area $column, qty INTEGER, customer_id INTEGER)",
"CREATE TABLE hle_lines (id INTEGER PRIMARY KEY, item_id INTEGER NOT NULL, site $column, qty INTEGER)";
    my $id = 0;
    for my $site ( 'main', $other, 'else', undef ) {
        ++$id;
        $dbh->do( 'INSERT INTO hle_customers VALUES (?, ?)', undef, $id, $site );
        $dbh->do( 'INSERT INTO hle_items VALUES (?, ?, ?, ?, ?)',
            undef, $id, $site, 'main', $id, $id );
        $dbh->do( 'INSERT INTO hle_lines VALUES (?, ?, ?, ?)',
            undef, 10 + $id, $id, $site, 5 );
    }
    return $dbh;
}

sub relation {
    my ( $table, $text, %columns ) = @_;
    return {
        source_table => $table,
        rows => 'shared',
        primary_key => 'id',
        field_order => [ 'id', sort keys %columns ],
        columns => {
            id => {
                type => 'integer',
                write => ['insert'],
            },
            map { ( $_ => ref $columns{$_} ? $columns{$_}
                    : { type => $columns{$_} || $text, write => [qw(insert update)] } ) } keys %columns,
        },
    };
}

sub writes {
    return (
        writes => {
            insert => {},
            update => { bulk => JSON::PP::true, expected_cardinality => 'many' },
            delete => { bulk => JSON::PP::true, expected_cardinality => 'many' },
        }
    );
}

sub document {
    my ( $kind, $text, %top ) = @_;
    my $items = relation(
        'hle_items', $text,
        site        => undef,
        area        => undef,
        qty         => 'integer',
        customer_id => 'integer',
        $text eq 'string'
        ? (
            here => {
                type     => 'boolean',
                computed => { kind => 'predicate', expression => [ 'eq', 'site', 'main' ] }
            },
            kept => {
                type     => 'string',
                computed => {
                    kind       => 'expression',
                    expression => [ 'coalesce', [ 'field', 'site' ], [ 'literal', 'none' ] ]
                }
            }
          )
        : (),
        $kind eq 'sqlite' && $text eq 'string'
        ? (
            lines_qty => {
                type     => 'integer',
                computed => {
                    kind        => 'association_aggregate',
                    association => 'lines',
                    function    => 'sum',
                    field       => 'qty',
                    where       => [ [ 'eq', 'site', 'main' ] ]
                }
            }
          )
        : (),
    );
    $items->{associations} = {
        customer => { to => 'customers', on => { customer_id => 'id' }, join => 'left', cardinality => 'one' },
        lines => {
            to          => 'lines',
            on          => { id => 'item_id' },
            join        => 'left',
            cardinality => 'many',
        },
    };
    return {
        schema_version => 3,
        name => 'Items',
        source => $items,
        schemas => {
            customers => relation( 'hle_customers', $text, region => undef ),
            lines => relation( 'hle_lines', $text, site => undef, item_id => 'integer', qty => 'integer' ),
        },
        writes(),
        %top,
    };
}

sub code {
    my ($work) = @_;
    return 'ok' if eval { $work->(); 1 };
    return blessed($@) && $@->isa('Selecto::Error') ? $@->code : "died: $@";
}

sub ids {
    my ( $engine, @where ) = @_;
    my $query = $engine->query->select('id')->order_by('id');
    $query = $query->where(@where) if @where;
    my $rows = eval { $engine->all($query)->{rows} } // return "failed: $@";
    return join ',', map { $_->[0] } @$rows;
}

for my $backend (@backends) {
    my ( $kind, $label, $column, $text, $other ) = @$backend;

    subtest "$kind, $label" => sub {
        my $dbh     = database( $kind, $column, $other );
        my $adapter = Selecto->adapter( $kind => ( dbh => $dbh ) );
        my $domain  = Selecto::Domain->parse( document( $kind, $text ) );
        my $engine  = sub {
            my ( $limit, @options ) = @_;
            return Selecto::Engine->new(
                adapter => $adapter,
                domain  => $limit ? $domain->with_required_predicate($limit) : $domain,
                @options
            );
        };

        my $lines = sub {
            my ($function) = @_;
            return $E->$function( 'lines', 'qty', filters => [ [ site => 'main' ] ] );
        };
        my $mine = $E->eq( 'site', 'main' );
        for my $case (
            [ 'eq', $mine, '1' ],
            [ 'in, one value',  $E->in( 'site', ['main'] ),          '1' ],
            [ 'in, two values', $E->in( 'site', [ 'main', 'else' ] ), '1,3' ],
            $kind eq 'sqlite'
            ? [ 'in, with undef', $E->in( 'site', [ 'main', undef ] ), '1' ]
            : (),
            [ 'ne',     $E->ne( 'site', 'main' ), '2,3' ],
            [ 'not eq', $E->not($mine), '2,3' ],
            [ 'not in', $E->not( $E->in( 'site', [ 'main', 'else' ] ) ), '2' ],
            [ 'not ne', $E->not( $E->ne( 'site', 'main' ) ), '1' ],
            [ 'or', $E->any( $mine, $E->eq( 'qty', 3 ) ), '1,3' ],
            [ 'and in an or', $E->any( $E->all( $mine, $E->gt( 'qty', 0 ) ), $E->eq( 'qty', 9 ) ), '1' ],
            [ 'two fields', $E->eq( 'site', $E->field('area') ), '1' ],
            [ 'two fields, ne', $E->ne( 'area', $E->field('site') ), '2,3' ],
            [ 'a joined field',     $E->eq( 'customer.region', 'main' ), '1' ],
            [ 'a joined field, in', $E->in( 'customer.region', ['main'] ), '1' ],
            [ 'a joined field, ne', $E->ne( 'customer.region', 'main' ), '2,3' ],
            [ 'exists', $E->exists( 'customer', $E->eq( 'region', 'main' ) ), '1' ],
            [ 'exists, in', $E->exists( 'customer', $E->in( 'region', ['main'] ) ), '1' ],
            [ 'exists, ne', $E->exists( 'customer', $E->ne( 'region', 'main' ) ), '2,3' ],
            [ 'not exists', $E->not( $E->exists( 'lines', $E->eq( 'site', 'main' ) ) ), '2,3,4' ],
            $text eq 'string'
            ? (
                [ 'a computed predicate', $E->eq( 'here', 1 ), '1' ],
                [ 'a computed value', $E->eq( 'kept', 'main' ), '1' ],
                [ 'a cast', $E->eq( $E->cast( 'site', 'string' ), 'main' ), '1' ],
              )
            : (),
            [ 'a case', $E->eq( $E->case( [ $mine, $E->literal(1) ], else => $E->literal(0) ), 1 ), '1' ],
            [ 'two trims', $E->eq( $E->trim('site'), $E->trim('area') ), $other =~ /\s/ ? '1,2' : '1' ],
            [ 'a trim', $E->eq( $E->trim('site'), 'main' ), $other =~ /\s/ ? '1,2' : '1' ],
            $kind eq 'sqlite'
            ? ()
            : [ 'a range of a trim', $E->starts_with_ci( $E->trim('site'), 'ma' ), '1,2' ],
            [ 'related_count', $E->gt( $lines->('related_count'), 0 ), '1' ],
            [ 'related_count, eq', $E->eq( $lines->('related_count'), 0 ), '2,3,4' ],
            [ 'related_sum', $E->gt( $lines->('related_sum'), 0 ), '1' ],
            $kind eq 'sqlite' && $text eq 'string'
            ? [ 'an association aggregate', $E->gt( 'lines_qty', 0 ), '1' ]
            : (),
            [ 'a number', $E->eq( 'qty', 2 ), '2' ],
            [ 'no value', $E->is_null('site'), '4' ],
          )
        {
            my ( $name, $limit, $expected ) = @$case;
            is ids( $engine->($limit) ), $expected, "a limit with $name";
        }

        # Not a limit: the caller's own filters, also on a limited domain.
        my $free = $engine->();
        is ids( $free, $mine ), '1,2', 'a filter of the caller';
        is ids( $free, $E->gt( $lines->('related_count'), 0 ) ), '1,2', '... in a related_count';
        is ids( $free, $E->exists( 'customer', $E->eq( 'region', 'main' ) ) ), '1,2', '... in an exists';
        is ids( $engine->( $E->lte( 'qty', 3 ) ), $mine ), '1,2', '... beside a limit';

        if ( $text eq 'string' ) {
            my $required = Selecto::Domain->parse(
                document( $kind, $text, required_filters => [ [ 'eq', 'site', 'main' ] ] ) );
            is ids( Selecto::Engine->new( adapter => $adapter, domain => $required ) ), '1',
              'required_filters of the domain';
        }

        my $limited = $domain->with_required_predicate($mine);
        my $cte = $free->query->with_cte(
            'mine', $limited, Selecto::Query->new->select('id'),
            columns => ['id'],
            join    => { type => 'left', owner_key => 'id', related_key => 'id' }
        );
        is_deeply $free->all( $cte->select( 'id', 'mine.id' )->order_by('id') )->{rows},
          [ [ 1, 1 ], [ 2, undef ], [ 3, undef ], [ 4, undef ] ],
          'the domain of a CTE';

        # The scope of a canned page is the host's as well.
        my $listed = $free->query->select('id')->order_by('id');
        for my $scope ( [ 'request scope', undef, $mine ], [ 'dataset', $mine, undef ] ) {
            my ( $name, $dataset, $request ) = @$scope;
            my $page = Selecto::CannedPage->new(
                id      => 'items',
                domain  => $domain,
                dataset => {
                    query => $dataset ? $free->query->where($dataset) : $free->query,
                    entity_key => ['id']
                },
                views => [ { id => 'list', kind => 'detail', query => $listed } ],
                initial_state => { view => 'list', filters => {} }
            );
            my $result = $page->run( $free, { view => 'list', page => 1, limit => 25 }, $request );
            is_deeply [ $result->{total}, $result->{rows} ], [ 1, [ [1] ] ],
              "the $name of a canned page";
        }
    };

    subtest "$kind, $label: writes" => sub {
        my $domain = Selecto::Domain->parse( document( $kind, $text ) );
        my $mine   = $E->eq( 'site', 'main' );
        my @limits = (
            [ 'with_required_predicate', domain => $domain->with_required_predicate($mine) ],
            [ 'in an or', domain => $domain->with_required_predicate(
                $E->any( $mine, $E->eq( 'qty', 9 ) ) ) ],
            [ 'in', domain => $domain->with_required_predicate( $E->in( 'site', ['main'] ) ) ],
            ( $text eq 'string'
              ? [ 'required_filters', domain => Selecto::Domain->parse(
                  document( $kind, $text, required_filters => [ [ 'eq', 'site', 'main' ] ] ) ) ]
              : () ),
            [ 'of a write context', domain => $domain,
                write_context => { required_filters => [ [ site => 'main' ] ] } ],
        );
        if ( $text eq 'unknown' ) {
            is code( sub { Selecto::Domain->parse( document( $kind, $text, required_filters => [ [ 'eq', 'site', 'main' ] ] ) ) } ),
              'invalid_domain', 'Domain v3 refuses unknown-typed column in required_filters';
        }
        for my $case (@limits) {
            my ( $name, %options ) = @$case;
            my $dbh    = database( $kind, $column, $other );
            my $engine = Selecto::Engine->new(
                adapter => Selecto->adapter( $kind => ( dbh => $dbh ) ), %options );
            my $write = sub {
                my ( $operation, $assignments, $where ) = @_;
                return $engine->execute_write(
                    Selecto::Write::Command->new(
                        relation    => 'hle_items',
                        operation   => $operation,
                        assignments => $assignments,
                        $where ? ( predicate => $where, expected_count => undef ) : (),
                    )
                );
            };
            my $all    = $E->gt( 'id', 0 );
            my $stored = sub {
                return join ',', @{ $dbh->selectcol_arrayref(
                    'SELECT id FROM hle_items WHERE ' . $_[0] . ' ORDER BY id' ) };
            };
            my $one = $write->( update => { qty => 70 }, $all );
            is $one->affected_rows, 1, "$name: update";
            is $stored->('qty = 70'), '1', '... the rows of the limit only';
            # An insert is admitted for a column of a known type only.
            my $known = $text eq 'string';
            is code( sub { $write->( insert => { id => 20, site => $other, qty => 1 } ) } ),
              $known ? 'query_rule_violation' : 'query_rule_unsupported_predicate', '... an insert of another spelling is refused';
            is code( sub { $write->( insert => { id => 21, site => 'main', qty => 1 } ) } ),
              'ok', '... an insert within the limit is not' if $known;
            is $write->( delete => {}, $all )->affected_rows, $known ? 2 : 1, '... delete';
            is $stored->('id > 0'), '2,3,4', '... the rows of the limit only';
        }

        my $dbh    = database( $kind, $column, $other );
        my $engine = Selecto::Engine->new( domain => $domain,
            adapter => Selecto->adapter( $kind => ( dbh => $dbh ) ) );
        is $engine->execute_write(
            Selecto::Write::Command->new(
                relation       => 'hle_items',
                operation      => 'update',
                assignments    => { qty => 70 },
                predicate      => $mine,
                expected_count => undef
            )
        )->affected_rows, 2, 'a filter of the caller follows the collation';
        $dbh->do("DROP TABLE IF EXISTS $_") for @TABLES;
    };
}

# A graph's key comparisons are no limit: a child whose foreign key spells its
# parent's key differently is still that parent's, as SQLite's own foreign key
# has it. A limit of the child's domain holds for the child rows.
subtest 'SQLite: keys in another spelling, and limits of a graph child' => sub {
    plan skip_all => 'DBD::SQLite is not installed'
      unless grep { $_->[0] eq 'sqlite' } @backends;
    my %string = ( type => 'string' );
    my $run = sub {
        my ( $filters, @child ) = @_;
        my $dbh = connection('sqlite');
        $dbh->do($_)
          for 'CREATE TABLE hle_items (code TEXT COLLATE NOCASE PRIMARY KEY, qty INTEGER)',
'CREATE TABLE hle_lines (id INTEGER PRIMARY KEY, code TEXT COLLATE NOCASE REFERENCES hle_items (code), site TEXT COLLATE NOCASE, qty INTEGER)',
          q{INSERT INTO hle_items VALUES ('Abc', 1)},
          q{INSERT INTO hle_lines VALUES (1, 'abc', 'MAIN', 1), (2, 'abc', 'main', 1)};
        my $items = {
            schema_version => 3,
            name => 'Items',
            source => {
                source_table => 'hle_items',
                rows => 'shared',
                primary_key => 'code',
                field_order => [ 'code', 'qty' ],
                columns => {
                    code => {
                        %string,
                        write => ['insert'],
                    },
                    qty => {
                        type => 'integer',
                        write => [qw(insert update)],
                    },
                },
                associations => {
                    lines => {
                        to          => 'lines',
                        on          => { code => 'code' },
                        join        => 'left',
                        cardinality => 'many',
                        owned       => JSON::PP::true,
                        write       => [qw(insert update delete)],
                        left_out    => 'delete',
                        ( @$filters ? ( where => $filters ) : () ),
                    },
                },
            },
            schemas => {
                lines => {
                    source_table => 'hle_lines',
                    rows         => 'shared',
                    primary_key  => 'id',
                    field_order  => [qw(id code site qty)],
                    columns      => {
                        id   => { type => 'integer', write => ['insert'] },
                        code => { type => 'string' },
                        site => { type => 'string',  write => [qw(insert update)] },
                        qty  => { type => 'integer', write => [qw(insert update)] },
                    },
                },
            },
            writes => {
                insert => {},
                update => { bulk => JSON::PP::true, expected_cardinality => 'many' },
                delete => { bulk => JSON::PP::true, expected_cardinality => 'many' },
                upsert => { conflict_targets => [ ['code'] ] },
            },
        };
        my $engine = Selecto::Engine->new(
            adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ),
            domain  => Selecto::Domain->parse($items)
        );
        return $engine unless @child;
        my ($id) = @child;
        my $graph = Selecto::Write::Graph->new(
            nodes => [
                {
                    id      => 'item',
                    command => Selecto::Write::Command->new(
                        relation    => 'hle_items',
                        operation   => 'update',
                        assignments => { qty => 5 },
                        predicate   => $E->eq( 'code', 'ABC' )
                    )
                },
                $id
                ? {
                    id      => 'line',
                    command => Selecto::Write::Command->new(
                        relation    => 'hle_lines',
                        operation   => 'update',
                        assignments => { qty => 9 },
                        predicate   => $E->eq( 'id', $id )
                    ),
                    bindings => [ { from => 'item', key => 'code', field => 'code' } ]
                  }
                : ()
            ],
            $id ? () : (
                owned_sets => [
                    { parent => 'item', relationship => 'lines', nodes => [], delete_missing => 1 }
                ]
            )
        );
        my $code = code( sub { $engine->execute_graph($graph) } );
        return join ' ', $code, map { join '|', @$_ }
          @{ $dbh->selectall_arrayref('SELECT id, qty FROM hle_lines ORDER BY id') };
    };
    is $run->( [], 1 ), 'ok 1|9 2|1', 'a child under a key in another spelling';
    is $run->( [], 0 ), 'ok',         '... and an owned set of them';
    my $limit = [ [ 'eq', 'site', 'main' ] ];
    is $run->( $limit, 1 ), 'cardinality_mismatch 1|1 2|1', 'a child outside the limit';
    is $run->( $limit, 2 ), 'ok 1|1 2|9', '... and one within it';
    is $run->( $limit, 0 ), 'ok 1|1', '... and an owned set';

    # A graph that only reads its root, under the filter of a write context.
    my $anchored = $run->( [] );
    my $dbh      = $anchored->adapter->dbh;
    $dbh->do('CREATE TABLE hle_customers (id INTEGER PRIMARY KEY, region TEXT COLLATE NOCASE)');
    $dbh->do(q{INSERT INTO hle_customers VALUES (1, 'main'), (2, 'MAIN')});
    my $customers = Selecto::Domain->parse(
        {
            schema_version => 3,
            name => 'Customers',
            source => relation( 'hle_customers', 'string', region => undef ),
            writes(),
        }
    );
    $anchored = Selecto::Engine->new(
        adapter       => $anchored->adapter,
        domain        => $customers,
        write_context => { required_filters => [ [ region => 'main' ] ] }
    );
    my $read = sub {
        my ($id) = @_;
        return code(
            sub {
                $anchored->execute_graph(
                    Selecto::Write::Graph->new(
                        nodes => [
                            {
                                id             => 'customer',
                                reference_only => 1,
                                command        => Selecto::Write::Command->new(
                                    relation    => 'hle_customers',
                                    operation   => 'update',
                                    assignments => {},
                                    predicate   => $E->eq( 'id', $id )
                                )
                            }
                        ]
                    )
                );
            }
        );
    };
    is $read->(1), 'ok', 'a graph reads a root within the limit';
    is $read->(2), 'cardinality_mismatch', '... and none outside it';

    # The rows that rules see, also when the same filter of a caller was compiled
    # (and its statement cached) before.
    require Selecto::WriteRules;
    my $filter = $E->eq( 'region', 'main' );
    my $free   = Selecto::Engine->new(
        adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ),
        domain  => $customers
    );
    for my $trusted ( undef, [$filter], undef ) {
        is scalar @{ Selecto::WriteRules->rows( $free, $filter, 5, trusted => $trusted ) },
          $trusted ? 1 : 2, $trusted ? '... under a limit' : 'rules under a filter of the caller';
    }
    my ($stored) = Selecto::WriteRules->candidate(
        $run->( [] ),
        Selecto::Write::Command->new(
            relation    => 'hle_items',
            operation   => 'upsert',
            assignments => { code => 'ABC', qty => 2 },
            metadata    => { conflict_target => ['code'], upsert_update_fields => ['qty'] }
        )
    );
    is $stored->{code}, 'Abc', 'rules see the row that an upsert conflicts with';
};

# The comparison with the collated value is still sent, so an index serves it.
subtest 'SQLite uses the index of a limited column' => sub {
    plan skip_all => 'DBD::SQLite is not installed'
      unless grep { $_->[0] eq 'sqlite' } @backends;
    my $dbh = database( 'sqlite', 'TEXT COLLATE NOCASE', 'MAIN' );
    $dbh->do('CREATE INDEX hle_items_site ON hle_items (site)');
    my $domain = Selecto::Domain->parse( document( 'sqlite', 'string' ) );
    for my $limit ( $E->eq( 'site', 'main' ), $E->in( 'site', [ 'main', 'else' ] ) ) {
        my $engine = Selecto::Engine->new(
            adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ),
            domain  => $domain->with_required_predicate($limit)
        );
        my $statement = $engine->compile( $engine->query->select('id') );
        my $plan = $dbh->selectall_arrayref( 'EXPLAIN QUERY PLAN ' . $statement->sql,
            undef, @{ $statement->params } );
        like $plan->[0][3], qr/SEARCH .* INDEX hle_items_site \(site=\?\)/, $limit->kind;
    }
};

done_testing;
