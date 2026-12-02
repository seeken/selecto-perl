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

for my $mask (qw(required_on forbidden_on)) {
    for my $op ('typo','delete') {
        my $raw={name=>'InvalidMask',source=>{source_table=>'items',primary_key=>'id',fields=>['id'],columns=>{id=>{type=>'integer'}},associations=>{}},schemas=>{},writes=>{operations=>{insert=>{enabled=>JSON::PP::true}},fields=>{id=>{insertable=>JSON::PP::true,$mask=>[$op]}}}};
        my $ok=eval {Selecto::Domain->parse($raw);1};
        ok !$ok,"$mask rejects $op at ordinary domain load";
    }
}

for my $backend ('sqlite', TestPostgreSQL->configured ? ('postgresql') : ()) {
    subtest $backend => sub {
        my $db = $backend eq 'sqlite' ? DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError=>1,PrintError=>0}) : TestPostgreSQL->connect;
        $db->do('DROP TABLE IF EXISTS flag_rows');
        $db->do('CREATE TABLE flag_rows(id INTEGER PRIMARY KEY, name TEXT, note TEXT)');
        my $adapter = Selecto->adapter($backend => (dbh=>$db));
        for my $flag (qw(immutable server_managed forbidden_on required_on write_once)) {
            my $raw = {name=>'Flags',source=>{source_table=>'flag_rows',primary_key=>'id',fields=>[qw(id name note)],columns=>{id=>{type=>'integer'},name=>{type=>'string'},note=>{type=>'string'}},associations=>{}},schemas=>{},
                writes=>{operations=>{map {$_=>{enabled=>JSON::PP::true,($_ eq 'upsert' ? (conflict_targets=>[['id']]) : ())}} qw(insert update delete upsert)},fields=>{id=>{insertable=>JSON::PP::true},name=>{insertable=>JSON::PP::true,updatable=>JSON::PP::true,$flag=>($flag =~ /_on$/ ? ['update'] : JSON::PP::true)},note=>{insertable=>JSON::PP::true,updatable=>JSON::PP::true}}},
                actions=>{change=>{type=>'row_action',scope=>'row',execution=>{kind=>'updato',operation=>'update',set=>{$flag eq 'required_on' ? (note=>'changed') : (name=>'changed')}}}}};
            my $engine = Selecto::Engine->new(domain=>Selecto::Domain->parse($raw),adapter=>$adapter);
            my $values = $flag eq 'required_on' ? {note=>'changed'} : {name=>'changed'};
            my $command = Selecto::Write::Command->new(operation=>'update',relation=>'flag_rows',assignments=>$values,predicate=>Selecto::Expression->eq('id',1));
            my %paths = (
                execute=>sub {$engine->execute_write($command)},
                preview=>sub {$engine->preview_write($command)},
                batch=>sub {$engine->execute_batch(Selecto::Write::Batch->new($command))},
                graph=>sub {$engine->execute_graph(Selecto::Write::Graph->new(nodes=>[{id=>'root',command=>$command}]))},
                draft=>sub {$engine->write->update->assignments($values)->filter(['id',1])->execute},
                draft_preview=>sub {$engine->write->update->assignments($values)->filter(['id',1])->preview},
                api=>sub {Selecto::API::EngineHandler->new->write($engine,{operation=>'update',assignments=>$values,filters=>[{field=>'id',op=>'eq',value=>1}]})},
                action=>sub {$engine->write->action('change')->target(1)->execute},
                action_preview=>sub {$engine->write->action('change')->target(1)->preview},
            );
            for my $path (sort keys %paths) {
                $db->do('DELETE FROM flag_rows');$db->do(q{INSERT INTO flag_rows VALUES(1,'stored','original')});
                my $ok=eval {$paths{$path}->();1};my $error=$@; diag($error->message) if blessed($error) && $error->isa('Selecto::Error') && $error->code eq 'required_data_rule_pending';
                if ($flag eq 'write_once' && $path =~ /preview/) {
                    ok $ok, "$flag $path compiles atomic guard";
                } else {
                    my $want=$flag eq 'required_on' ? 'missing_required_write_fields' : $flag eq 'write_once' ? 'cardinality_mismatch' : 'write_field_not_writable';
                    is blessed($error) && $error->isa('Selecto::Error') ? $error->code : $ok ? 'accepted' : "$error", $want,"$flag $path";
                }
                is_deeply $db->selectrow_arrayref('SELECT name,note FROM flag_rows'),['stored','original'],"$flag $path preserves state";
            }
        }
        $db->do('DROP TABLE flag_rows'); $db->disconnect;
    };
}
done_testing;
