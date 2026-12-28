use 5.034;
use strict;
use warnings;
use Test::More;
use DBI          ();
use JSON::PP     ();
use Scalar::Util qw(blessed);
use lib 't/lib';
use Selecto;
use Selecto::Domain           ();
use Selecto::Engine           ();
use Selecto::Expression       ();
use Selecto::Write            ();
use TestPostgreSQL            ();
use TestSavedViews            ();

# The limits of a write graph where the database takes part: a parent that
# another session changes meanwhile, a trigger that moves a row, and a child
# that is refused. Synthetic data only.

my $T = JSON::PP::true;
my $E = 'Selecto::Expression';

# %o: tenant (the child has a tenant column), min_items (a collection flag).
sub boards {
    my (%o) = @_;
    my %card_cols = (
        id       => { type => 'integer', write => ['insert'] },
        board_id => { type => 'integer' },
        label    => { type => 'string', write => [ 'insert', 'update' ] },
        ( $o{tenant} ? ( tenant_id => { type => 'integer' } ) : () ),
    );
    return Selecto::Domain->parse( {
        schema_version => 3,
        name => 'boards',
        source => {
            source_table => 'gl_boards',
            primary_key  => 'id',
            rows         => { tenant => 'tenant_id' },
            field_order  => [qw(id tenant_id title)],
            columns      => {
                id        => { type => 'integer', write => ['insert'] },
                tenant_id => { type => 'integer' },
                title     => { type => 'string',  write => [ 'insert', 'update' ] },
            },
            associations => {
                cards => {
                    to => {
                        source_table => 'gl_cards',
                        primary_key  => 'id',
                        rows         => $o{tenant} ? { tenant => 'tenant_id' } : 'owned',
                        field_order  => [ sort keys %card_cols ],
                        columns      => \%card_cols,
                    },
                    on          => { id => 'board_id' },
                    join        => 'left',
                    cardinality => 'many',
                    owned       => $T,
                    write       => [qw(insert update delete)],
                    ( $o{min_items} ? ( min_items => $o{min_items} ) : () ),
                },
            },
        },
        writes => {
            insert => { returning => 'all' },
            update => { returning => 'all' },
            delete => { returning => 'all' },
        },
    } );
}

sub card {
    my ( $id, $operation, $assignments, $predicate ) = @_;
    return { id => "card$id", bindings => [ { field => 'board_id', from => 'board', key => 'id' } ],
        command => Selecto::Write::Command->new( operation => $operation, relation => 'gl_cards', assignments => $assignments,
            expected_count => 1, ( $operation eq 'insert' ? () : ( predicate => $predicate // $E->eq( id => $id ) ) ) ) };
}

sub graph {
    my ( $anchor, @cards ) = @_;
    return Selecto::Write::Graph->new( nodes => [
        { id => 'board', ( $anchor ? ( reference_only => 1 ) : () ),
          command => Selecto::Write::Command->new( operation => 'update', relation => 'gl_boards',
              assignments => $anchor ? {} : { title => 'touched' }, predicate => $E->eq( id => 1 ), expected_count => 1,
              metadata => { returning => ['id'] } ) },
        @cards ] );
}

sub refusal {
    my ($work) = @_;
    return undef if eval { $work->(); 1 };
    my $e = $@;
    die $e unless blessed($e) && $e->isa('Selecto::Error');
    return { code => $e->code, message => $e->message, details => $e->details };
}

my @SETUP = (
    'CREATE TABLE gl_boards (id integer NOT NULL PRIMARY KEY, tenant_id integer NOT NULL, title varchar(40))',
    'CREATE TABLE gl_cards (id integer NOT NULL PRIMARY KEY, board_id integer NOT NULL, tenant_id integer, label varchar(40))',
    q{INSERT INTO gl_boards VALUES (1, 7, 'ours'), (2, 8, 'theirs')},
    q{INSERT INTO gl_cards VALUES (1, 1, 7, 'one'), (2, 1, 7, 'two'), (3, 2, 8, 'theirs')},
);

my @backends = TestSavedViews->backends;
push @backends, [ duckdb => sub {
    return DBI->connect( 'dbi:DuckDB:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
} ] if eval { require DBD::DuckDB; 1 };

for my $backend (@backends) {
    my ( $kind, $connect ) = @$backend;
    subtest "$kind: a child of another parent and one that is not there are one case" => sub {
        my $db    = $connect->();
        my $clear = sub { $db->do("DROP TABLE IF EXISTS $_") for qw(gl_cards gl_boards) };
        $clear->();
        $db->do($_) for @SETUP;
        my $engine = sub {
            return Selecto::Engine->new( domain => boards(@_), scope => { tenant => 7 },
                adapter => Selecto->adapter( $kind => ( dbh => $db ) ) );
        };
        for my $case ( [ 'no rules' => [] ], [ 'a collection flag' => [ min_items => 1 ] ] ) {
            my ( $name, $options ) = @$case;
            my $host = $engine->(@$options);
            for my $change ( [ update => { label => 'x' } ], [ delete => {} ] ) {
                my ( $operation, $assignments ) = @$change;
                my ( $foreign, $missing ) = map {
                    my $id = $_;
                    refusal( sub { $host->execute_graph( graph( 0, { %{ card( $id, $operation, $assignments ) }, id => 'card' } ) ) } );
                } 3, 99;
                ok $foreign, "$operation, $name: refused";
                is_deeply $foreign, $missing, "$operation, $name: with one answer";
            }
            my $guarded = refusal( sub { $host->execute_graph( graph( 0,
                card( 1, update => { label => 'x' }, $E->all( $E->eq( id => 1 ), $E->eq( label => 'other' ) ) ) ) ) } );

            # MySQL and MariaDB judge a stored rule after the write that this one stops. DuckDB
            # takes no update under a tenant.
            is $guarded->{code}, $kind eq 'duckdb' && !@$options ? 'write_capability_missing' : $kind =~ /\A(?:mysql|mariadb)\z/ && @$options ? 'required_data_rule_pending' : 'cardinality_mismatch',
              "$name: an own row that a condition refuses";
        }
        is $db->selectrow_array('SELECT COUNT(*) FROM gl_cards'), 3, 'nothing is deleted';
        $clear->();
        $db->disconnect;
    };
}

SKIP: {
    skip 'a disposable PostgreSQL is not configured', 3 unless TestPostgreSQL->configured;
    my $schema = "selecto_graph_limits_$$";
    my ( $db, $other ) = map { TestPostgreSQL->connect } 1, 2;
    $_->do('SET client_min_messages = warning') for $db, $other;
    $db->do("CREATE SCHEMA $schema");
    $_->do("SET search_path TO $schema") for $db, $other;
    $other->do(q{SET lock_timeout = '300ms'});
    my $reset = sub { $db->do("DROP TABLE IF EXISTS $_ CASCADE") for qw(gl_cards gl_boards); $db->do($_) for @SETUP };
    my $adapter = Selecto->adapter( postgresql => ( dbh => $db ) );
    my ($major) = $db->selectrow_array(q{SELECT current_setting('server_version_num')::int / 10000});

    subtest 'a parent that only its children change stays in its tenant until they are written' => sub {
        my $host = Selecto::Engine->new( domain => boards(), adapter => $adapter, scope => { tenant => 7 } );
        $reset->();
        my $moved;
        $db->{Callbacks} = { prepare => sub {
            return unless $_[1] =~ /\A(?:INSERT|UPDATE|MERGE)\b.*gl_cards/s && !defined $moved;
            $moved = eval { $other->do('UPDATE gl_boards SET tenant_id = 8 WHERE id = 1'); 1 } ? 1 : 0;
            return;
        } };
        my $refused = refusal( sub { $host->execute_graph( graph( 1, card( 9, insert => { id => 9, label => 'n' } ) ) ) } );
        delete $db->{Callbacks};
        ok !$refused, 'the child is written';
        is $moved, 0, 'another session cannot move the parent in between';
        is $db->selectrow_array('SELECT tenant_id FROM gl_boards WHERE id = 1'), 7, 'the parent is where it was';
        ok eval { $other->do('UPDATE gl_boards SET tenant_id = 8 WHERE id = 1'); 1 }, 'and can be moved afterwards';
    };

    subtest 'the row of another tenant is not waited for' => sub {
        my $host = Selecto::Engine->new( domain => boards(), adapter => $adapter, scope => { tenant => 7 } );
        $reset->();
        $db->do(q{SET lock_timeout = '300ms'});
        $other->begin_work;
        $other->do('UPDATE gl_cards SET label = label WHERE id = 3');
        my @answers = map {
            my $id = $_;
            refusal( sub { $host->execute_graph( graph( 0, { %{ card( $id, update => { label => 'x' } ) }, id => 'card' } ) ) } );
        } 3, 99;
        $other->rollback;
        $db->do('RESET lock_timeout');
        is $answers[0]{code}, 'cardinality_mismatch', 'it is refused while its owner holds it';
        is_deeply $answers[0], $answers[1], 'as a row that is not there';
    };

    subtest 'sibling rows that a trigger moves' => sub {
        my $host = Selecto::Engine->new( domain => boards( tenant => 1 ), adapter => $adapter, scope => { tenant => 7 } );
        for my $version ( 16, $major ) {
            for my $case (
                [ 'updates', 'UPDATE', card( 1, update => { label => 'a' } ), card( 2, update => { label => 'b' } ) ],
                [ 'inserts', 'INSERT', card( 8, insert => { id => 8, label => 'a' } ), card( 9, insert => { id => 9, label => 'b' } ) ],
              )
            {
                my ( $name, $event, @cards ) = @$case;
                $reset->();
                local $adapter->{pg_server_major} = $version;
                is refusal( sub { $host->execute_graph( graph( 0, @cards ) ) } ), undef, "PostgreSQL $version, $name: written without the trigger";
                $reset->();
                $db->do('CREATE OR REPLACE FUNCTION gl_move() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.tenant_id := 8; RETURN NEW; END $$');
                $db->do("CREATE TRIGGER gl_move BEFORE $event ON gl_cards FOR EACH ROW EXECUTE FUNCTION gl_move()");
                my $refused = refusal( sub { $host->execute_graph( graph( 0, @cards ) ) } );
                like $refused->{code} // 'written', qr/\Aquery_rule_(?:violation|not_evaluable)\z/, "PostgreSQL $version, $name: refused";
                is $db->selectrow_array('SELECT COUNT(*) FROM gl_cards WHERE board_id = 1 AND tenant_id = 8'), 0, "PostgreSQL $version, $name: no row leaves its tenant";
            }
            $reset->();
            local $adapter->{pg_server_major} = $version;
            is_deeply refusal( sub { $host->execute_graph( graph( 0, card( 1, update => { label => 'a' } ), card( 3, update => { label => 'b' } ) ) ) } ),
              { code => 'cardinality_mismatch', message => 'write affected an unexpected number of rows',
                details => { expected => 1, graph_node => 'card3' } }, "PostgreSQL $version: a row of another tenant is refused without a count";
        }
    };
    $db->do("DROP SCHEMA $schema CASCADE");
    $_->disconnect for $db, $other;
}

done_testing;
