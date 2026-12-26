use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Domain     ();
use Selecto::Engine     ();
use Selecto::Expression ();
use Selecto::Write      ();

# SQLite compares a NOCASE or RTRIM column by its collation, so tenants that
# differ in case or trailing spaces only are equal to it. A write reaches the
# rows of its own tenant and site only, as a read does.

plan skip_all => 'DBD::SQLite is not installed'
  unless eval { require DBD::SQLite; 1 };

my $E = 'Selecto::Expression';

# [name, declared column type, domain type, own tenant, the other one, another
# spelling of the own tenant]
my @columns = (
    [ 'NOCASE',             'TEXT COLLATE NOCASE',   'string',  'acme', 'ACME' ],
    [ 'RTRIM',              'TEXT COLLATE RTRIM',    'string',  'acme', 'acme  ' ],
    [ 'NOCASE, undeclared', 'TEXT COLLATE NOCASE',   'unknown', 'acme', 'ACME' ],
    [ 'integer',            'INTEGER',               'integer', 7,      8, '07' ],
    [ 'integer, undeclared', 'INTEGER',              'unknown', 7,      8, '07' ],
);

sub code {
    my ($work) = @_;
    return 'ok' if eval { $work->(); 1 };
    return blessed($@) && $@->isa('Selecto::Error') ? $@->code : "died: $@";
}

sub relation {
    my ( $table, $type, @fields ) = @_;
    return {
        source_table => $table,
        primary_key  => 'id',
        fields       => [@fields],
        columns      => {
            map {
                (
                    $_ => {
                        type => $_ =~ /\A(?:t|s)\z/ ? $type
                        : $_ eq 'code'             ? 'string'
                        :                            'integer'
                    }
                )
            } @fields
        },
        associations => {},
    };
}

sub writes {
    my (@fields) = @_;
    return (
        operations => {
            insert => { enabled => 1 },
            update => { enabled => 1, bulk => 1, expected_cardinality => 'many' },
            delete => { enabled => 1, bulk => 1, expected_cardinality => 'many' },
            upsert => { enabled => 1, conflict_targets => [ [ 't', 'code' ] ] },
        },
        fields => { map { ( $_ => { insertable => 1, updatable => 1 } ) } @fields },
    );
}

# kind site: the engine's tenant is in t, and s is the site of writes.scope.
sub domain {
    my ( $type, $kind ) = @_;
    my @scope =
      $kind eq 'site' ? ( scope => { tenant => { field => 's' } } ) : ();
    my $notes = {
        schema_version => 1,
        name           => 'Notes',
        source         => {
            %{ relation( 'notes', $type, qw(id item_id t s code qty) ) },
            tenant_field => 't'
        },
        schemas => {},
        joins   => {},
        writes  => { writes(qw(id item_id t s code qty)), @scope },
    };
    return Selecto::Domain->parse(
        {
            schema_version => 1,
            name           => 'Items',
            source         => {
                %{ relation( 'items', $type, qw(id t s code qty account_id) ) },
                tenant_field => 't'
            },
            schemas => { account => { %{ relation( 'accounts', $type, qw(id t) ) }, tenant_field => 't' } },
            joins   => {},
            writes  => {
                writes(qw(id t s code qty account_id)),
                @scope,
                constraints => {
                    foreign_keys => {
                        account_id => {
                            references => {
                                relation     => 'accounts',
                                field        => 'id',
                                tenant_field => 't'
                            }
                        }
                    }
                },
                relationships => {
                    notes => {
                        writable        => 1,
                        ownership       => 'owned',
                        strategy        => 'sync',
                        parent_key      => 'id',
                        child_key       => 'item_id',
                        identity_fields => ['id'],
                        allowed_ops     => [qw(insert update upsert delete)],
                        delete_missing  => 1,
                        domain          => $notes
                    }
                },
            },
        }
    );
}

sub database {
    my ( $column, $own, $other ) = @_;
    my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
        { RaiseError => 1, PrintError => 0 } );
    $dbh->do($_)
      for
      "CREATE TABLE items (id INTEGER PRIMARY KEY, t $column, s $column, code TEXT, qty INTEGER, account_id INTEGER, UNIQUE (t, code))",
"CREATE TABLE notes (id INTEGER PRIMARY KEY, item_id INTEGER NOT NULL REFERENCES items(id), t $column, s $column, code TEXT, qty INTEGER, UNIQUE (t, code))",
      "CREATE TABLE accounts (id INTEGER PRIMARY KEY, t $column)";
    my %insert = (
        items    => [ [ 1, $own, $own, 'a', 1, undef ], [ 2, $other, $other, 'b', 1, undef ] ],
        notes    => [ [ 11, 1, $own, $own, 'n', 1 ], [ 12, 1, $other, $other, 'm', 1 ] ],
        accounts => [ [ 21, $own ], [ 22, $other ] ],
    );
    for my $table ( sort keys %insert ) {
        for my $row ( @{ $insert{$table} } ) {
            $dbh->do( "INSERT INTO $table VALUES ("
                  . join( ', ', ('?') x @$row )
                  . ')', undef, @$row );
        }
    }
    return $dbh;
}

sub command {
    my ( $relation, $operation, $assignments, $where, %metadata ) = @_;
    return Selecto::Write::Command->new(
        relation    => $relation,
        operation   => $operation,
        assignments => $assignments // {},
        $where    ? ( predicate => $where )     : (),
        %metadata ? ( metadata  => \%metadata ) : (),

        # A write by key reaches one row, any other as many as it matches.
        $where && $where->kind ne 'eq' ? ( expected_count => undef ) : (),
    );
}

my @TARGET = ( conflict_target => [ 't', 'code' ], upsert_update_fields => ['qty'] );

# A graph under item 1 with one child, or an owned set of no notes.
sub graph {
    my (@child) = @_;
    return Selecto::Write::Graph->new(
        nodes => [
            { id => 'item', command => command( 'items', 'update', { qty => 5 }, $E->eq( 'id', 1 ) ) },
            map {
                {
                    id       => 'note',
                    command  => $_,
                    bindings => [ { from => 'item', key => 'id', field => 'item_id' } ]
                }
            } @child
        ],
        @child ? () : (
            owned_sets => [
                { parent => 'item', relationship => 'notes', nodes => [], delete_missing => 1 }
            ]
        ),
    );
}

# The rows of both tables, with the bytes of t told apart.
sub rows {
    my ($dbh) = @_;
    return [
        map {
            my $table = $_;
            map { join '|', $table, map { $_ // 'NULL' } @$_ } @{
                $dbh->selectall_arrayref(
                    "SELECT id, quote(t), quote(s), code, qty FROM $table ORDER BY id")
            }
        } qw(items notes)
    ];
}

for my $case (@columns) {
    my ( $name, $column, $type, $own, $other, $spelling ) = @$case;

    # A limit on the tenant alone, and the rows a write in it may reach.
    my %limit = (
        'engine tenant' => sub { ( scope => { tenant => $_[1] }, domain => $_[0] ) },
        'eq limit' => sub { ( domain => $_[0]->with_required_predicate( $E->eq( 't', $_[1] ) ) ) },
        'in limit' => sub { ( domain => $_[0]->with_required_predicate( $E->in( 't', [ $_[1] ] ) ) ) },
        'in limit of two' => sub {
            ( domain => $_[0]->with_required_predicate(
                $E->all( $E->in( 't', [ $_[1], 'zz' ] ), $E->ne( 't', $other ) ) ) );
        },
    );
    delete $limit{'in limit of two'} if $type eq 'integer';

    # The write, whether it succeeds for the own tenant's row.
    my %write = (
        'update by key' => [ 1, sub { command( 'items', 'update', { qty => 9 }, $E->eq( 'id', $_[0] ) ) } ],
        'update of all' => [ 1, sub { command( 'items', 'update', { qty => 9 }, $E->gt( 'id', 0 ) ) } ],
        'delete by key' => [ 1, sub { command( 'notes', 'delete', undef, $E->eq( 'id', $_[0] + 10 ) ) } ],
        'graph child update' => [ 1, sub { graph( command( 'notes', 'update', { qty => 9 }, $E->eq( 'id', $_[0] + 10 ) ) ) } ],
        'graph child delete' => [ 1, sub { graph( command( 'notes', 'delete', undef, $E->eq( 'id', $_[0] + 10 ) ) ) } ],
    );
    for my $limit ( sort keys %limit ) {
        subtest "$name, $limit" => sub {
            for my $tenant ( $own, defined $spelling ? $spelling : () ) {
                my $dbh    = database( $column, $own, $other );
                my $adapter = Selecto->adapter( sqlite => ( dbh => $dbh ) );
                my $engine = Selecto::Engine->new( adapter => $adapter,
                    $limit{$limit}->( domain( $type, 'tenant' ), $tenant ) );
                my $run = sub {
                    my ($write) = @_;
                    $dbh->begin_work;
                    my $code = code(
                        sub {
                            $write->isa('Selecto::Write::Graph')
                              ? $engine->execute_graph($write)
                              : $engine->execute_write($write);
                        }
                    );
                    my $rows = rows($dbh);
                    $dbh->rollback;
                    return ( $code, $rows );
                };
                my $before  = rows($dbh);
                my $foreign = sub {
                    [ grep { /\A(?:items\|2|notes\|12)\|/ } @{ $_[0] } ];
                };
                my $untouched = $foreign->($before);

                for my $label ( 'update by key', 'update of all', 'graph child update', 'graph child delete' ) {
                    my ( $code, $rows ) = $run->( $write{$label}[1]->(1) );
                    is( $code, 'ok', "tenant $tenant: $label of its own row" );
                    isnt( "@$rows", "@$before", '... changes it' );
                    is_deeply( $foreign->($rows), $untouched, '... and no row of the other tenant' );
                    next if $label eq 'update of all';
                    ( $code, $rows ) = $run->( $write{$label}[1]->(2) );
                    is_deeply( $foreign->($rows), $untouched, "tenant $tenant: $label leaves the other tenant's row" );
                }
                my ( $code, $rows ) = $run->( command( 'items', 'delete', undef, $E->eq( 'id', 2 ) ) );
                is_deeply( $rows, $before, "tenant $tenant: a delete leaves the other tenant's row" );
                ( $code, $rows ) = $run->( command( 'items', 'delete', undef, $E->gt( 'id', 1 ) ) );
                is( $code, 'ok', "tenant $tenant: a delete by a condition" );
                is_deeply( $rows, $before, '... leaves that row too' );
                ( $code, $rows ) = $run->( graph() );
                is( $code, 'ok', "tenant $tenant: an empty owned set" );
                is_deeply( [ grep { /\Anotes/ } @$rows ], [ grep { /\Anotes\|12/ } @$before ],
                    '... removes its own notes only' );

                ( $code, $rows ) = $run->( command( 'items', 'update', { account_id => 21 }, $E->eq( 'id', 1 ) ) );
                is( $code, $limit eq 'in limit of two' ? 'missing_tenant_scope' : 'ok',
                    "tenant $tenant: a reference to its own account" );
                ( $code, $rows ) = $run->( command( 'items', 'update', { account_id => 22 }, $E->eq( 'id', 1 ) ) );
                isnt( $code, 'ok', '... and none to an account of the other tenant' );

                # SQLite's guarded insert needs a declared type.
                next if $type eq 'unknown';
                ( $code, $rows ) = $run->( command( 'items', 'insert', { id => 3, t => $other, code => 'c' } ) );
                isnt( $code, 'ok', "tenant $tenant: no insert for the other tenant" );
                is_deeply( $rows, $before, '... stores none' );
                next if $tenant ne $own;
                ( $code, $rows ) = $run->( command( 'items', 'insert', { id => 3, t => $own, code => 'c' } ) );
                is( $code, 'ok', "tenant $tenant: an insert of its own" );
            }
        };
    }

    # A scoped upsert needs a declared type too.
    next if $type eq 'unknown';
    subtest "$name, upsert" => sub {
        my $dbh    = database( $column, $own, $other );
        my $engine = Selecto::Engine->new(
            adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ),
            domain  => domain( $type, 'tenant' ),
            scope   => { tenant => $own }
        );
        my $before = rows($dbh);
        my %values = ( t => $own, qty => 9 );
        is( code( sub { $engine->execute_write( command( 'items', 'upsert', { %values, code => 'a' }, undef, @TARGET ) ) } ),
            'ok', 'an upsert updates the row of its tenant' );
        is( ( $dbh->selectrow_array('SELECT qty FROM items WHERE id = 1') )[0], 9, '... with its value' );
        my $same = $type eq 'string';
        for my $case ( [1], [undef], [ undef, returning => ['id'] ] ) {
            my ( $count, %returning ) = @$case;
            my $upsert = Selecto::Write::Command->new(
                relation       => 'items',
                operation      => 'upsert',
                assignments    => { %values, code => 'b' },
                metadata       => { @TARGET, %returning },
                expected_count => $count
            );
            is( code( sub { $engine->execute_write($upsert) } ),
                $same ? 'cardinality_mismatch' : 'ok',
                $same ? 'one that conflicts with a row of the other tenant is refused'
                : 'the other tenant is no conflict' );
            like( $@, qr/the row belongs to another tenant/, '... by that name' ) if $same && !defined $count;
            is( ( $dbh->selectrow_array('SELECT qty FROM items WHERE id = 2') )[0], 1, '... and its row stays' );
        }

        # Under an engine tenant a graph refuses every upsert of a child.
        my $open = Selecto::Engine->new( adapter => $engine->adapter, domain => $engine->domain );
        my $code = code( sub {
            $open->execute_graph( graph( command( 'notes', 'upsert', { %values, code => 'm' }, undef, @TARGET ) ) );
        } );
        is( $code, $same ? 'cardinality_mismatch' : 'ok',
            'without an engine tenant, a graph child does not take its note either' );
        is( ( $dbh->selectrow_array('SELECT qty FROM notes WHERE id = 12') )[0], 1, '... which stays' );
    };
}

subtest 'a site is compared as the tenant is' => sub {
    my $dbh = database( 'TEXT COLLATE NOCASE', 'acme', 'ACME' );
    $dbh->do(q{UPDATE items SET t = 'acme'});
    my $engine = Selecto::Engine->new(
        adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ),
        domain  => domain( 'string', 'site' )->with_required_predicate( $E->eq( 's', 'acme' ) ),
        scope   => { tenant => 'acme' }
    );
    my $write = sub { my ($id) = @_; code( sub { $engine->execute_write( command( 'items', 'update', { qty => $id + 7 }, $E->eq( 'id', $id ) ) ) } ) };
    is( $write->(1), 'ok', 'an update inside the site' );
    $write->(2);
    is_deeply( $dbh->selectcol_arrayref('SELECT qty FROM items ORDER BY id'), [ 8, 1 ], 'and none in one of another spelling' );
};

subtest 'a preview reports each value once' => sub {
    my $engine = Selecto::Engine->new(
        adapter => Selecto->adapter( sqlite => ( dbh => database( 'TEXT COLLATE NOCASE', 'acme', 'ACME' ) ) ),
        domain  => domain( 'string', 'tenant' ),
        scope   => { tenant => 'acme' }
    );
    my $preview = $engine->preview_write( command( 'items', 'update', { qty => 2 }, $E->in( 't', [ 'acme', 'b' ] ) ) );
    is( scalar( grep { $_ eq 'b' } @{ $preview->{params} } ), 2, 'the tenant column is compared twice' );
    is_deeply( $preview->{logical_params}, [ 2, 'acme', 'b', 'acme' ], 'the logical parameters name each value once' );
};

subtest 'the index on the tenant stays in use' => sub {
    my $dbh = database( 'TEXT COLLATE NOCASE', 'acme', 'ACME' );
    $dbh->do('CREATE INDEX items_t ON items (t)');
    my $engine = Selecto::Engine->new(
        adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ),
        domain  => domain( 'string', 'tenant' ),
        scope   => { tenant => 'acme' }
    );
    for my $write (
        command( 'items', 'update', { qty => 2 }, $E->eq( 'qty', 1 ) ),
        command( 'items', 'delete', undef, $E->eq( 'qty', 1 ) )
      )
    {
        my $statement = $engine->preview_write($write);
        my $plan = $dbh->selectall_arrayref( "EXPLAIN QUERY PLAN $statement->{sql}", undef, @{ $statement->{params} } );
        like( $plan->[0][3], qr/\ASEARCH items USING INDEX \S+ \(t=\?/, $write->operation );
    }
};

done_testing;
