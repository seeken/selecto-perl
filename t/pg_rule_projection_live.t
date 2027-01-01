use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP     ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::API::EngineHandler ();
use Selecto::Domain             ();
use Selecto::Engine             ();
use Selecto::PostgreSQL         ();
use Selecto::Write              ();
use lib 't/lib';
use TestPostgreSQL ();

# PostgreSQL: the rule projection (one CAST SELECT over the row's checked
# storage). Part 1: the storage a check granted is used only by the one
# projection of the same admission that asks for it. The adapter's own
# methods, called the way a host could (check in one transaction, project in
# a later one after the table changed), lock and check again every time.
# Part 2: a boolean read through the projection is a JSON boolean again.
# Synthetic data. A required PostgreSQL control in ci/verify.

plan skip_all => 'API PostgreSQL database is not configured'
  unless TestPostgreSQL->configured;
TestPostgreSQL->isolate_database;
my $dbh = TestPostgreSQL->connect;
$dbh->do('SET client_min_messages = warning');
my $adapter = Selecto::PostgreSQL->new( dbh => $dbh );
my $T       = JSON::PP::true;

my @log;
my $logging = 0;
my $record  = sub { push @log, $_[1] if $logging; return };
$dbh->{Callbacks} = { do => $record, prepare => $record, prepare_cached => $record };

sub answer {
    my ($run) = @_;
    my $value = eval { $run->() };
    return $value if defined $value;
    my $error = $@;
    return blessed($error) && $error->can('code') ? $error->code : "died: $error";
}

# Runs $code in one transaction with that search_path; commits unless it died.
sub tx {
    my ( $path, $code ) = @_;
    $dbh->begin_work;
    $dbh->do("SET LOCAL search_path TO $path, public");
    my $value = eval { $code->() };
    my $error = $@;
    if ( !$dbh->{AutoCommit} ) { $error ? $dbh->rollback : $dbh->commit }
    die $error if $error;
    return $value;
}

# --- part 1: the checked storage is not kept for a later projection ----

sub reset_schema {
    $dbh->do($_) for 'DROP SCHEMA IF EXISTS pck_a CASCADE', 'DROP SCHEMA IF EXISTS pck_b CASCADE',
      'CREATE SCHEMA pck_a', 'CREATE SCHEMA pck_b',
      'CREATE TABLE pck_a.c6 (id SERIAL PRIMARY KEY, amount NUMERIC(10,2))',
      'CREATE TABLE pck_b.c6 (id SERIAL PRIMARY KEY, amount NUMERIC(10,2))',
      'CREATE TABLE pck_a.c7 (id SERIAL PRIMARY KEY, amount NUMERIC(10,0))',
      q{CREATE FUNCTION pck_b.trg() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RETURN NEW; END'};
    return;
}

my $c6 = Selecto::Write::Command->new( operation => 'insert', relation => 'c6', assignments => { amount => '1.25' } );
my $c7 = Selecto::Write::Command->new( operation => 'insert', relation => 'c7', assignments => { amount => '1.25' } );

# The projected amount (or the error code), and whether this call took the
# table lock and asked the safety question itself.
sub project {
    my ( $run ) = @_;
    @log     = ();
    $logging = 1;
    my $value = answer( sub { my $row = $run->(); $row->{amount} } );
    $logging = 0;
    return { value => $value, locked => scalar( grep { /LOCK TABLE/ } @log ),
        asked => scalar( grep { /pg_trigger/ } @log ) };
}

sub direct { my ($types) = @_; return sub { $adapter->rule_project_subject( $c6, { amount => '1.25' }, $types ) } }

# change => the search_path the projection then runs under, and its answer.
my %changes = (
    'a column type changed after the check' => [ sub { $dbh->do('ALTER TABLE pck_a.c6 ALTER amount TYPE NUMERIC(10,0)') },
        'pck_a', '1' ],
    'a trigger added after the check' => [ sub {
        $dbh->do('CREATE TRIGGER t BEFORE INSERT ON pck_a.c6 FOR EACH ROW EXECUTE FUNCTION pck_b.trg()') },
        'pck_a', 'required_data_rule_pending' ],
    'another search_path, whose table has a trigger' => [ sub {
        $dbh->do('CREATE TRIGGER t BEFORE INSERT ON pck_b.c6 FOR EACH ROW EXECUTE FUNCTION pck_b.trg()') },
        'pck_b', 'required_data_rule_pending' ],
    'the table replaced by a view' => [ sub {
        $dbh->do('DROP TABLE pck_a.c6');
        $dbh->do('CREATE VIEW pck_a.c6 AS SELECT 1 AS id, CAST(1 AS INTEGER) AS amount') },
        'pck_a', 'required_data_rule_pending' ],
    'no change (control)' => [ sub { }, 'pck_a', '1.25' ],
);

for my $how ( 'committed', 'rolled back', 'followed by a re-check in a later transaction' ) {
    for my $label ( sort keys %changes ) {
        my ( $change, $path, $want ) = @{ $changes{$label} };
        subtest "checked, $how; $label" => sub {
            reset_schema();
            my $types = { amount => 'decimal' };
            is( answer( sub { tx( pck_a => sub {
                $adapter->rule_candidate_storage( $c6, $types );
                if ( $how eq 'rolled back' ) { $dbh->rollback; $dbh->begin_work }
                'ok' } ) } ), 'ok', 'the check' );
            $change->();
            answer( sub { tx( $path => sub { $adapter->rule_candidate_storage( $c6, $types ); 'ok' } ) } )
              if $how =~ /re-check/;
            my $same  = tx( $path => sub { project( direct($types) ) } );
            my $fresh = tx( $path => sub { project( direct( { amount => 'decimal' } ) ) } );
            is( $same->{value}, $want, 'the same types hash: the answer of the storage as it is now' );
            is( $fresh->{value}, $want, 'a fresh types hash: the same answer' );
            is( $same->{locked}, 1, 'the projection locks the table in its own transaction' );
            is( $same->{asked}, 1, 'and asks the safety question again' );
        };
    }
}

subtest 'the internal option still keeps an entry to one projection of the same unit' => sub {
    my %keep = ( _reuse_checked => 1 );
    my $types;
    my $check = sub { $adapter->rule_candidate_storage( $c6, $types, %keep ) };
    my $kept  = sub { my ( $command, $on ) = @_; sub {
        ( $on // $adapter )->rule_project_subject( $command, { amount => '1.25' }, $types, %keep ) } };

    reset_schema();
    $types = { amount => 'decimal' };
    my ( $first, $second ) = @{ tx( pck_a => sub { $check->(); [ project( $kept->($c6) ), project( $kept->($c6) ) ] } ) };
    is_deeply( [ @$first{qw(value locked asked)} ], [ '1.25', 0, 0 ], 'used by the projection that asks for it' );
    is_deeply( [ @$second{qw(value locked asked)} ], [ '1.25', 1, 1 ], 'once: the next one checks again' );

    reset_schema();
    $types = { amount => 'decimal' };
    my $direct = tx( pck_a => sub { $check->(); project( direct($types) ) } );
    is_deeply( [ @$direct{qw(locked asked)} ], [ 1, 1 ], 'a projection that does not ask checks again' );

    reset_schema();
    $types = { amount => 'decimal' };
    my $unkept = tx( pck_a => sub {
        $adapter->rule_candidate_storage( $c6, $types );
        project( $kept->($c6) ) } );
    is_deeply( [ @$unkept{qw(locked asked)} ], [ 1, 1 ], 'a check that was not asked to keep its storage keeps none' );

    reset_schema();
    $types = { amount => 'decimal' };
    my $again = tx( pck_a => sub { [ project( $kept->($c6) ), project( $kept->($c6) ) ] } );
    is_deeply( [ map { @$_{qw(locked asked)} } @$again ], [ 1, 1, 1, 1 ],
        'a projection that had to check keeps nothing for the next one' );

    reset_schema();
    $types = { amount => 'decimal' };
    tx( pck_a => $check );
    $dbh->do('ALTER TABLE pck_a.c6 ALTER amount TYPE NUMERIC(10,0)');
    $dbh->do('SET search_path TO pck_a, public');
    my $outside = project( $kept->($c6) );
    $dbh->do('RESET search_path');
    is( $outside->{value}, 'required_data_rule_pending', 'not used outside a transaction' );

    reset_schema();
    $types = { amount => 'decimal' };
    my $other = Selecto::PostgreSQL->new( dbh => TestPostgreSQL->connect );
    tx( pck_a => $check );
    $dbh->do('ALTER TABLE pck_a.c6 ALTER amount TYPE NUMERIC(10,0)');
    $other->dbh->begin_work;
    $other->dbh->do('SET LOCAL search_path TO pck_a, public');
    is( answer( sub { $kept->( $c6, $other )->()->{amount} } ), '1', 'not used by another adapter' );
    $other->dbh->rollback;
    $other->dbh->disconnect;

    reset_schema();
    $types = { amount => 'decimal' };
    is( tx( pck_a => sub { $check->(); project( $kept->($c7) ) } )->{value}, '1', 'not used for another relation' );

    reset_schema();
    $types = { amount => 'decimal' };
    $dbh->do('CREATE TABLE pck_a.c6_ref (id SERIAL PRIMARY KEY, c6 INTEGER REFERENCES pck_a.c6(id) ON DELETE CASCADE)');
    is( tx( pck_a => sub {
        $adapter->rule_candidate_storage( $c6, $types, %keep, insert_only => 1 );
        project( sub { $adapter->rule_project_subject( $c6, { amount => '1.25' }, $types, %keep ) } ) } )->{value},
        'required_data_rule_pending', 'an insert-only check is not used by a projection that is not insert-only' );

    reset_schema();
    $types = { amount => 'decimal' };
    my $failed = tx( pck_a => sub {
        $check->();
        $dbh->do('CREATE TRIGGER t BEFORE INSERT ON pck_a.c6 FOR EACH ROW EXECUTE FUNCTION pck_b.trg()');
        my $recheck = answer( sub { $check->(); 'ok' } );
        $dbh->do('DROP TRIGGER t ON pck_a.c6');
        $dbh->do('ALTER TABLE pck_a.c6 ALTER amount TYPE NUMERIC(10,0)');
        [ $recheck, project( $kept->($c6) ) ] } );
    is( $failed->[0], 'required_data_rule_pending', 'a re-check that fails' );
    is_deeply( [ @{ $failed->[1] }{qw(value locked)} ], [ '1', 1 ], 'leaves no entry behind' );
};

$dbh->do($_) for 'DROP SCHEMA IF EXISTS pck_a CASCADE', 'DROP SCHEMA IF EXISTS pck_b CASCADE';

# --- part 2: a boolean read through the projection ---------------------

$dbh->do('CREATE TEMP TABLE b6_p (id SERIAL PRIMARY KEY, title TEXT)');
$dbh->do('CREATE TEMP TABLE b6_c (id SERIAL PRIMARY KEY, parent_id INTEGER, flag BOOLEAN)');
my $temp = Selecto::PostgreSQL->new( temporary_relations => 1, dbh => $dbh );

my $child_rules = {
    schema      => 'selecto.data_rules.v1',
    normalizers => {},
    definitions => { set => { version => 1, test => { op => 'value.eq', value => $T } } },
    bindings    => { set => { subject => { scope => 'candidate', path => ['flag'] }, rule => { id => 'set', version => 1 } } },
};
my $child = {
    schema_version => 3,
    domain_version => '1.0.0',
    name           => 'C',
    source         => {
        source_table => 'b6_c',
        rows         => 'shared',
        primary_key  => 'id',
        field_order  => [qw(flag id parent_id)],
        columns      => {
            id        => { type => 'integer' },
            parent_id => { type => 'integer', write => ['insert'] },
            flag      => { type => 'boolean', write => ['insert'] },
        },
        rules => $child_rules,
    },
    writes => { insert => {} },
};
my $parent = {
    schema_version => 3,
    domain_version => '1.0.0',
    name           => 'P',
    source         => {
        source_table => 'b6_p',
        rows         => 'shared',
        primary_key  => 'id',
        field_order  => [qw(id title)],
        columns      => {
            id    => { type => 'integer' },
            title => { type => 'string', write => ['insert'] },
        },
        associations => {
            kids => {
                to          => 'kids_tbl',
                on          => { id => 'parent_id' },
                join        => 'left',
                cardinality => 'many',
                owned       => $T,
                write       => ['insert'],
                max_items   => 9,
            },
        },
    },
    schemas => {
        kids_tbl => {
            source_table => 'b6_c',
            rows         => 'shared',
            primary_key  => 'id',
            field_order  => [qw(flag id parent_id)],
            columns      => {
                id        => { type => 'integer' },
                parent_id => { type => 'integer' },
                flag      => { type => 'boolean', write => ['insert'] },
            },
            rules => $child_rules,
        },
    },
    writes => { insert => { returning => ['id'] } },
};
my $child_engine  = Selecto::Engine->new( domain => Selecto::Domain->parse($child),  adapter => $temp );
my $parent_engine = Selecto::Engine->new( domain => Selecto::Domain->parse($parent), adapter => $temp );
my $handler = Selecto::API::EngineHandler->new;

sub stored {
    my ($run) = @_;
    my $answer = eval { $run->(); 1 } ? 'accepted' : blessed($@) && $@->can('code') ? $@->code : "died: $@";
    my @flags = map { $_->[0] } @{ $dbh->selectall_arrayref('SELECT flag FROM b6_c') };
    $dbh->do('DELETE FROM b6_c');
    $dbh->do('DELETE FROM b6_p');
    return [ $answer, \@flags ];
}

for my $case ( [ true => $T, [ 'accepted', [1] ] ], [ false => JSON::PP::false, [ 'data_rule_failed', [] ] ] ) {
    my ( $label, $flag, $want ) = @$case;
    is_deeply( stored( sub { $child_engine->execute_write( Selecto::Write::Command->new(
        operation => 'insert', relation => 'b6_c', assignments => { flag => $flag } ) ) } ),
        $want, "flag $label: a scalar insert" );
    is_deeply( stored( sub { $parent_engine->execute_graph( Selecto::Write::Graph->new( nodes => [
        { id => 'p', command => Selecto::Write::Command->new( operation => 'insert', relation => 'b6_p',
            assignments => { title => 'p' }, metadata => { returning => ['id'] } ) },
        { id => 'c', command => Selecto::Write::Command->new( operation => 'insert', relation => 'b6_c',
            assignments => { flag => $flag } ), bindings => [ { field => 'parent_id', from => 'p', key => 'id' } ] },
    ] ) ) } ), $want, "flag $label: a core graph child" );
    is_deeply( stored( sub { $handler->write( $parent_engine,
        { operation => 'insert', assignments => { title => 'p', kids => [ { flag => $flag } ] } } ) } ),
        $want, "flag $label: a nested child through the handler" );
}

$dbh->disconnect;
done_testing;
