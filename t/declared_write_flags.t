use 5.034;
use strict;
use warnings;
use Test::More;
use Scalar::Util qw(blessed);
use JSON::PP ();
use DBI;
use Selecto;
use Selecto::API::EngineHandler;
use lib 't/lib';
use TestPostgreSQL;

# Domain v3 replaces legacy required_on/forbidden_on masks with per-column `write`,
# `required`, `value_from`, and `fill` (write-once). Verify invalid `write` values
# fail at load time and all valid column write constraints hold across every path.
for my $bad_write ( 'typo', 'delete', [ 'insert', 'delete' ], [ 'update', 'fill' ] ) {
    my $raw = {
        schema_version => 3,
        name => 'InvalidWriteMask',
        source => {
            source_table => 'items',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id name)],
            columns => {
                id   => { type => 'integer', write => ['insert'] },
                name => { type => 'string',  write => $bad_write },
            },
        },
        writes => { insert => {} },
    };
    my $ok = eval { Selecto::Domain->parse($raw); 1 };
    ok !$ok, 'invalid column write declaration is refused at domain load';
}

for my $backend ( 'sqlite', TestPostgreSQL->configured ? ('postgresql') : () ) {
    subtest $backend => sub {
        my $db = $backend eq 'sqlite'
          ? DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } )
          : TestPostgreSQL->connect;
        $db->do('DROP TABLE IF EXISTS flag_rows');
        $db->do('CREATE TABLE flag_rows(id INTEGER PRIMARY KEY, name TEXT, note TEXT)');
        my $adapter = Selecto->adapter( $backend => ( dbh => $db ) );

        my %cases = (
            immutable      => { name => { type => 'string', write => ['insert'] } },
            server_managed => { name => { type => 'string', value_from => { context => 'actor', on => ['insert'] } } },
            write_once     => { name => { type => 'string', write => [ 'insert', 'fill' ] } },
            required_null  => { name => { type => 'string', write => [ 'insert', 'update' ], required => JSON::PP::true } },
        );

        for my $flag ( sort keys %cases ) {
            my $raw = {
                schema_version => 3,
                name => 'Flags',
                source => {
                    source_table => 'flag_rows',
                    rows => 'shared',
                    primary_key => 'id',
                    field_order => [qw(id name note)],
                    columns => {
                        id   => { type => 'integer', write => ['insert'] },
                        note => { type => 'string',  write => [ 'insert', 'update' ] },
                        %{ $cases{$flag} },
                    },
                },
                writes => {
                    insert => {},
                    update => {},
                    delete => {},
                    upsert => { conflict_targets => [ ['id'] ] },
                },
                actions => {
                    change => {
                        targets => { min => 1, max => 1 },
                        update  => { name => 'changed' },
                    },
                },
            };
            # In v3, an action setting a required column to ["null"] is refused at load time.
            if ( $flag eq 'required_null' ) {
                my $bad_action = {
                    %$raw,
                    actions => {
                        change => {
                            targets => { min => 1, max => 1 },
                            update  => { name => ['null'] },
                        },
                    },
                };
                ok !eval { Selecto::Domain->parse($bad_action); 1 }, 'action setting required column to null refused at domain load';
            }
            my $engine = Selecto::Engine->new(
                domain        => Selecto::Domain->parse($raw),
                adapter       => $adapter,
                write_context => { actor => 'system' },
            );
            my $values  = $flag eq 'required_null' ? { id => 2, note => 'new' } : { name => 'changed' };
            my $op      = $flag eq 'required_null' ? 'insert' : 'update';
            my $command = Selecto::Write::Command->new(
                operation   => $op,
                relation    => 'flag_rows',
                assignments => $values,
                ( $op eq 'update' ? ( predicate => Selecto::Expression->eq( 'id', 1 ) ) : () ),
            );
            my %paths = (
                execute       => sub { $engine->execute_write($command) },
                preview       => sub { $engine->preview_write($command) },
                batch         => sub { $engine->execute_batch( Selecto::Write::Batch->new($command) ) },
                graph         => sub { $engine->execute_graph( Selecto::Write::Graph->new( nodes => [ { id => 'root', command => $command } ] ) ) },
                draft         => sub {
                    my $b = $engine->write->$op->assignments($values);
                    $b = $b->filter( [ 'id', 1 ] ) if $op eq 'update';
                    $b->execute;
                },
                draft_preview => sub {
                    my $b = $engine->write->$op->assignments($values);
                    $b = $b->filter( [ 'id', 1 ] ) if $op eq 'update';
                    $b->preview;
                },
                api           => sub {
                    Selecto::API::EngineHandler->new->write(
                        $engine,
                        {
                            operation   => $op,
                            assignments => $values,
                            ( $op eq 'update' ? ( filters => [ { field => 'id', op => 'eq', value => 1 } ] ) : () ),
                        }
                    );
                },
            );
            # In v3, an action opens its own write for plain columns (immutable),
            # while write_once / server_managed remain enforced (and required_null is refused at load time above).
            if ( $flag ne 'immutable' && $flag ne 'required_null' ) {
                $paths{action}         = sub { $engine->write->action('change')->target(1)->execute };
                $paths{action_preview} = sub { $engine->write->action('change')->target(1)->preview };
            }
            for my $path ( sort keys %paths ) {
                $db->do('DELETE FROM flag_rows');
                $db->do(q{INSERT INTO flag_rows VALUES(1,'stored','original')});
                my $ok    = eval { $paths{$path}->(); 1 };
                my $error = $@;
                if ( $flag eq 'write_once' && $path =~ /preview/ ) {
                    ok $ok, "$flag $path compiles atomic guard";
                }
                else {
                    my $want =
                        $flag eq 'required_null'  ? 'missing_required_write_fields'
                      : $flag eq 'write_once'     ? 'cardinality_mismatch'
                      : $flag eq 'server_managed' ? 'host_bound_field'
                      :                             'write_field_not_writable';
                    is blessed($error) && $error->isa('Selecto::Error') ? $error->code : $ok ? 'accepted' : "$error",
                      $want, "$flag $path";
                }
                is_deeply $db->selectrow_arrayref('SELECT name,note FROM flag_rows'),
                  [ 'stored', 'original' ], "$flag $path preserves state";
            }
        }
        $db->do('DROP TABLE flag_rows');
        $db->disconnect;
    };
}
done_testing;
