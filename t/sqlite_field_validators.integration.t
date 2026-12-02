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
        name   => 'Field alias reference',
        source => {
            source_table => 'items',
            primary_key  => 'id',
            fields       => [qw(id quantity name other)],
            columns      => {
                id       => { type => 'integer' },
                quantity => { type => 'integer' },
                name     => { type => 'string' },
                other    => { type => 'string' }
            },
            associations => {}
        },
        schemas => {},
        writes  => {
            operations => {
                map { $_ => { enabled => JSON::PP::true } }
                  qw(insert update delete)
            },
            fields => {
                map {
                    $_ => {
                        insertable => JSON::PP::true,
                        updatable  => JSON::PP::true
                    }
                } qw(id quantity name other)
            }
        }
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
    [
        'number', 'quantity',
        [ [ 'number', [ [ 'greater_than', 0 ], [ 'less_than', 5 ] ] ] ],
        3, 0
    ],
    [
        'length', 'name', [ [ 'length', [ [ 'min', 2 ], [ 'max', 3 ] ] ] ],
        'éx',     'x'
    ],
    [
        'format', 'name', [ [ 'format', { source => '[A-Z]+', opts => '' } ] ],
        'ABC',    'A1'
    ],
    [ 'inclusion', 'name', [ [ 'inclusion', [ 'a', 'b' ] ] ], 'a', 'c' ],
    [
        'exclusion',                      'name',
        [ [ 'exclusion', ['blocked'] ] ], 'allowed',
        'blocked'
    ],
  )
{
    my ( $kind, $field, $validators, $good, $bad ) = @$case;
    my $raw = document();
    $raw->{writes}{fields}{$field}{validators} = $validators;
    my $e = $engine->($raw);
    is( failure( sub { $e->execute_write( update( { $field => $good } ) ) } ),
        undef, "$kind alias admits actual native candidate" );
    is( $db->selectrow_array("SELECT $field FROM items WHERE id=1"),
        $good, "$kind stores accepted candidate" );
    my $before = $db->selectall_arrayref('SELECT * FROM items');
    @hooks = ();
    my $err =
      failure( sub { $e->execute_write( update( { $field => $bad } ) ) } );
    is( $err ? $err->code : 'ok',
        'data_rule_failed', "$kind alias rejects invalid candidate" );
    is( scalar @hooks, 0, "$kind failure reaches no business mutation" );
    is_deeply( $db->selectall_arrayref('SELECT * FROM items'),
        $before, "$kind rejection preserves complete row" );
    ok(
        !exists( $e->domain->writes->{fields}{$field}{validators} ),
        "$kind alias is removed from effective write metadata"
    );
    is(
        $e->domain->rules->explain->[0]{origin},
        'validator alias',
        "$kind origin remains visible"
    );
}
subtest 'aliases enforce complete candidate invariants on unchanged fields' =>
  sub {
    $db->do('UPDATE items SET quantity=0 WHERE id=1');
    my $raw = document();
    $raw->{writes}{fields}{quantity}{validators} =
      [ [ 'number', [ [ 'greater_than', 0 ] ] ] ];
    my $e = $engine->($raw);
    @hooks = ();
    my $err = failure(
        sub { $e->execute_write( update( { other => 'must not change' } ) ) } );
    is( $err ? $err->code : 'ok',
        'data_rule_failed',
        'unchanged invalid quantity blocks unrelated update' );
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
  'unsupported aliases refuse at domain load regardless of assigned fields' =>
  sub {
    for my $bad (
        [ 'unknown',       {} ],
        [ 'confirmation',  {} ],
        [ 'required_if',   {} ],
        [ 'compare',       {} ],
        [ 'validate_with', {} ],
        [ 'acceptance',    {} ]
      )
    {
        my $raw = document();
        $raw->{writes}{fields}{name}{validators} = [$bad];
        @hooks = ();
        my $err = failure( sub { $engine->($raw) } );
        is( $err ? $err->code : 'ok',
            'invalid_field_rules', 'unsupported alias rejects at load' );
        like( "$err", qr/use /, 'refusal names a replacement' );
        is( scalar @hooks, 0, 'load performs no business DML' );
    }
    my $raw = document();
    $raw->{writes}{fields}{quantity}{validators} =
      [ [ 'number', [ [ 'greater_than', JSON::PP->new->decode('1.0') ] ] ] ];
    my $err = failure( sub { $engine->($raw) } );
    is( $err ? $err->code : 'ok',
        'invalid_data_rules_contract',
        'floating alias operand refuses at load' );
  };
subtest 'field normalization and multiple checks share one pipeline' => sub {
    my $raw = document();
    $raw->{writes}{fields}{name}{normalize} = [ 'trim', 'uppercase' ];
    $raw->{writes}{fields}{name}{rules} =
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
        type   => 'detail_action',
        inputs => {
            name => {
                type      => 'string',
                normalize => [ 'trim', 'uppercase' ],
                rules     => [ { pattern => '[A-Z]{2,3}' } ]
            }
        },
        execution => {
            kind      => 'updato',
            operation => 'update',
            set       => { name => [ 'input', 'name' ] }
        }
    };
    for my $input ( $raw, Selecto::Domain->parse($raw) ) {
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
