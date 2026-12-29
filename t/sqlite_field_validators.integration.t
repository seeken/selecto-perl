use 5.034;
use strict;
use warnings;
use utf8;
use Test::More;
use JSON::PP ();
use Selecto;
use Selecto::SQLite;

BEGIN {
    eval { require DBI; require DBD::SQLite; 1 }
      or plan skip_all => 'DBD::SQLite is optional';
}

sub failure {
    my ($work) = @_;
    return undef if eval { $work->(); 1 };
    die "untyped failure: $@" unless ref($@) eq 'Selecto::Error';
    return $@;
}

sub document {
    return {
        schema_version => 3,
        name => 'Field_alias_reference',
        label => 'Field alias reference',
        source => {
            source_table => 'items',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id quantity name other)],
            columns => {
                id => {
                    type => 'integer',
                    write => ['insert'],
                },
                quantity => {
                    type => 'integer',
                    write => ['insert', 'update'],
                },
                name => {
                    type => 'string',
                    write => ['insert', 'update'],
                },
                other => {
                    type => 'string',
                    write => ['insert', 'update'],
                },
            },
        },
        writes => {
            insert => {},
            update => {},
            delete => {},
        },
    };
}
my $db = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
    { RaiseError => 1, PrintError => 0, AutoCommit => 1, sqlite_unicode => 1 }
);
$db->do('PRAGMA temp_store=MEMORY');
$db->do(
'CREATE TABLE items(id INTEGER PRIMARY KEY,quantity INTEGER,name TEXT,other TEXT)'
);
$db->do(q{INSERT INTO items VALUES(1,3,'ABC','before')});
my $adapter = Selecto::SQLite->new( dbh => $db );
my $engine  = sub {
    Selecto::Engine->new(
        domain  => Selecto::Domain->parse( $_[0] ),
        adapter => $adapter
    );
};
my @hooks;
$db->sqlite_update_hook( sub { push @hooks, [@_] } );

sub update {
    Selecto::Write::Command->new(
        operation      => 'update',
        relation       => 'items',
        assignments    => $_[0],
        predicate      => Selecto::Expression->eq( 'id', 1 ),
        expected_count => 1
    );
}
for my $case (
    [ 'number',    'quantity', [ { gt => 0 }, { lt => 5 } ],                  3,         0 ],
    [ 'length',    'name',     [ { length => { min => 2, max => 3 } } ],      'éx',      'x' ],
    [ 'pattern',   'name',     [ { pattern => '[A-Z]+' } ],                   'ABC',     'A1' ],
    [ 'one_of',    'name',     [ { one_of => [ 'a', 'b' ] } ],                'a',       'c' ],
    [ 'not_one_of','name',     [ { not_one_of => ['blocked'] } ],             'allowed', 'blocked' ],
  )
{
    my ( $kind, $field, $rules, $good, $bad ) = @$case;
    my $raw = document();
    $raw->{source}{columns}{$field}{rules} = $rules;
    my $e = $engine->($raw);
    is( failure( sub { $e->execute_write( update( { $field => $good } ) ) } ),
        undef, "$kind field rule admits actual native candidate" );
    is( $db->selectrow_array("SELECT $field FROM items WHERE id=1"),
        $good, "$kind stores accepted candidate" );
    my $before = $db->selectall_arrayref('SELECT * FROM items');
    @hooks = ();
    my $err =
      failure( sub { $e->execute_write( update( { $field => $bad } ) ) } );
    is( $err ? $err->code : 'ok',
        'data_rule_failed', "$kind field rule rejects invalid candidate" );
    is( scalar @hooks, 0, "$kind failure reaches no business mutation" );
    is_deeply( $db->selectall_arrayref('SELECT * FROM items'),
        $before, "$kind rejection preserves complete row" );
}
subtest 'field rules check written fields on update and leave untouched fields alone' =>
  sub {
    $db->do('UPDATE items SET quantity=0 WHERE id=1');
    my $raw = document();
    $raw->{source}{columns}{quantity}{rules} = [ { gt => 0 } ];
    my $e = $engine->($raw);
    @hooks = ();
    my $err = failure(
        sub { $e->execute_write( update( { other => 'unrelated change' } ) ) } );
    is( $err ? $err->code : 'ok',
        'ok',
        'unchanged invalid quantity does not block unrelated update' );
    is( $db->selectrow_array('SELECT other FROM items'),
        'unrelated change', 'unrelated update commits' );
    @hooks = ();
    my $bad = failure(
        sub { $e->execute_write( update( { quantity => 0, other => 'must not change' } ) ) } );
    is( $bad ? $bad->code : 'ok',
        'data_rule_failed',
        'writing invalid quantity is refused' );
    is( scalar @hooks, 0, 'no partial mutation' );
    is(
        failure(
            sub {
                $e->execute_write(
                    update( { quantity => 2, other => 'repaired' } ) );
            }
        ),
        undef,
        'one update can repair the candidate'
    );
    is( $db->selectrow_array('SELECT other FROM items'),
        'repaired', 'repair physically commits' );
  };
subtest
  'unsupported field rules refuse at domain load regardless of assigned fields' =>
  sub {
    for my $bad (
        { unknown       => 1 },
        { confirmation  => 1 },
        { required_if   => 1 },
        { compare       => 1 },
        { validate_with => 1 },
        { acceptance    => 1 },
      )
    {
        my $raw = document();
        $raw->{source}{columns}{name}{rules} = [$bad];
        @hooks = ();
        my $err = failure( sub { $engine->($raw) } );
        ok( $err, 'unsupported field rule rejects at load' );
        is( scalar @hooks, 0, 'load performs no business DML' );
    }
    my $raw = document();
    $raw->{source}{columns}{quantity}{rules} =
      [ { gt => JSON::PP->new->decode('1.25') } ];
    my $err = failure( sub { $engine->($raw) } );
    ok( $err, 'floating rule operand refuses at load' );
  };
subtest 'field normalization and multiple checks share one pipeline' => sub {
    my $raw = document();
    $raw->{source}{columns}{name}{normalize} = [ 'trim', 'uppercase' ];
    $raw->{source}{columns}{name}{rules} =
      [ { pattern => '[A-Z]+' }, { length => { min => 2, max => 3 } } ];
    my $e = $engine->($raw);
    is( failure( sub { $e->execute_write( update( { name => ' ab ' } ) ) } ),
        undef, 'field-local pipeline runs before both tests' );
    is( $db->selectrow_array('SELECT name FROM items'),
        'AB', 'normalized value physically stores' );
    @hooks = ();
    my $err =
      failure( sub { $e->execute_write( update( { name => ' a1 ' } ) ) } );
    is( $err ? $err->code : 'ok',
        'data_rule_failed', 'invalid normalized candidate refuses' );
    is( scalar @hooks, 0, 'invalid candidate never mutates' );
    is( $err->details->{outcomes}[0]{path}[0],
        'name', 'full failure envelope reaches native admission' );
};
subtest 'raw and configured action planning use field-local input rules' =>
  sub {
    my $raw = document();
    $raw->{actions}{rename} = {
        inputs => {
            name => {
                type      => 'string',
                normalize => [ 'trim', 'uppercase' ],
                rules     => [ { pattern => '[A-Z]{2,3}' } ]
            }
        },
        update => { name => [ 'input', 'name' ] },
    };
    my $parsed = Selecto::Domain->parse($raw);
    for my $input ( $parsed ) {
        my $plan = Selecto::Action->plan( $input,
            { action => 'rename', target => 1, inputs => { name => ' xy ' } } );
        is( $plan->changes->{name},
            'XY', 'action template receives fully normalized input' );
        my $err = failure(
            sub {
                Selecto::Action->plan(
                    $input,
                    {
                        action => 'rename',
                        target => 1,
                        inputs => { name => 'x1' }
                    }
                );
            }
        );
        is( $err ? $err->code : 'ok',
            'data_rule_failed',
            'action input failure refuses before command dispatch' );
    }
  };
is( $db->selectrow_array('PRAGMA temp_store'), 2, 'TEMP remains memory' );
ok(
    !scalar(
        grep { length( $_->[2] ) }
          @{ $db->selectall_arrayref('PRAGMA database_list') }
    ),
    'all SQLite storage remains memory'
);
$db->sqlite_update_hook(undef);
$db->disconnect;
done_testing;
