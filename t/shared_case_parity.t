use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use Storable qw(dclone);
use Selecto;
use Selecto::SQLite;
use Selecto::PostgreSQL;
use Selecto::Action::Graph;
use Selecto::Write::Operation;
use lib 't/lib';
use TestSavedViews;
open my $fh,'<','t/fixtures/shared_case_parity_inputs_v1.json' or die $!;
my $f=JSON::PP->new->decode(do{local $/;<$fh>});
sub attempt {my($work)=@_;my $ok=eval{$work->();1};my $e=$@;die $e if !$ok && !ref($e);return $ok ? '' : $e->code}
sub command {my($e,$p)=@_;Selecto::Write::Command->new(operation=>$p->{operation},relation=>$e->domain->table,assignments=>$p->{assignments},metadata=>{map {($_=>$p->{$_})} qw(conflict_target upsert_update_fields)})}
sub engine {my($db,$kind,$raw)=@_;$raw=dclone($raw);$raw->{name}//='Synthetic parity';Selecto::Engine->new(domain=>Selecto::Domain->parse($raw),limits=>Selecto::Limits->new(max_value_bytes=>16384),adapter=>Selecto->adapter($kind=>(dbh=>$db)))}
subtest 'DR004 error diagnostics never take an authored validation message' => sub {
 my $r=Selecto::DataRules->parse($f->{DR004}{contract});
 for my $p(@{$f->{DR004}{cases}}) {next unless $p->{id}=~/resource/;my %request=%$p;delete $request{id};my $out=$r->evaluate(%request);
  for my $o(grep {$_->{disposition} eq 'error'} @{$out->{outcomes}}) {is $o->{message},'rule evaluation exceeds its finite resource budget','stable evaluation_limit diagnostic';}}
};
for my $b(TestSavedViews->backends) {
 my($kind,$connect)=@$b;
 subtest "$kind governed shared cases"=>sub {
  my $db=$connect->();
  $db->do('CREATE TABLE parity_flat(id INTEGER PRIMARY KEY,tenant_id INTEGER,name TEXT,secret TEXT)');
  $db->do(q{INSERT INTO parity_flat VALUES(1,7,'a',NULL)});
  my $raw=dclone($f->{DW038}{domain});$raw->{source}{source_table}='parity_flat';my $e=engine($db,$kind,$raw);
  is attempt(sub{$e->execute_write(command($e,$f->{DW038}{probes}[$_]))}),'missing_required_write_fields',"DW038 probe $_ requires both branches" for 0,1;
  is attempt(sub{$e->execute_write(command($e,$f->{DW038}{probes}[2]))}),'','DW038 supplied control';
  $raw=dclone($f->{DW039}{domain});$raw->{source}{source_table}='parity_flat';$e=engine($db,$kind,$raw);
  is attempt(sub{$e->execute_write(command($e,$f->{DW039}{probes}[0]))}),'row_revision_upsert_unsupported','DW039 revision cannot be bypassed by upsert';
  $raw=dclone($f->{DW040}{domain});$raw->{source}{source_table}='parity_flat';$e=engine($db,$kind,$raw);
  is attempt(sub{$e->execute_action($e->plan_action({action=>'put',inputs=>{}}))}),'','DW040 default mask preserves immutable field';
  $db->do('DROP TABLE parity_flat');
  $raw=dclone($f->{DRW004}{domain});$raw->{source}{source_table}='parity_action';
  $db->do('CREATE TABLE parity_action(id INTEGER PRIMARY KEY,quantity INTEGER,reference TEXT)');$db->do(q{INSERT INTO parity_action VALUES(1,1,'stored')});$e=engine($db,$kind,$raw);
  is attempt(sub{$e->plan_action({action=>'change',target=>1,inputs=>$f->{DRW004}{invalid_inputs}})}),'data_rule_failed','DRW004 unconditional execution case enforces input';
  is attempt(sub{$e->execute_action($e->plan_action({action=>'change',target=>1,inputs=>$f->{DRW004}{valid_inputs}}))}),'','DRW004 protected execution control';
  is scalar($db->selectrow_array('SELECT quantity FROM parity_action')),2,'DRW004 persists selected case';$db->do('DROP TABLE parity_action');
  $raw=dclone($f->{DRW002}{flat_domain});$raw->{source}{source_table}='parity_text';
  $db->do('CREATE TABLE parity_text(id INTEGER PRIMARY KEY,quantity INTEGER,notes TEXT)');$e=engine($db,$kind,$raw);
  is attempt(sub{$e->execute_write(Selecto::Write::Command->new(operation=>'insert',relation=>'parity_text',assignments=>$f->{DRW002}{flat_values}))}),'','DRW002 accepts text alias in native scalar storage';
  is scalar($db->selectrow_array('SELECT length(notes) FROM parity_text')),4097,'DRW002 unrelated long text stored';$db->do('DROP TABLE parity_text');
  $raw=dclone($f->{DRW005}{domain});$raw->{source}{source_table}='parity_orders';$raw->{writes}{relationships}{items}{domain}{source}{source_table}='parity_items';
  $db->do('CREATE TABLE parity_orders(id INTEGER PRIMARY KEY,reference TEXT)');$db->do('CREATE TABLE parity_items(id INTEGER PRIMARY KEY,order_id INTEGER,quantity INTEGER)');
  $db->do(q{INSERT INTO parity_orders VALUES(42,'initial')});$db->do('INSERT INTO parity_items VALUES(11,42,1)');$e=engine($db,$kind,$raw);
  my $g=Selecto::Write::Graph->new(nodes=>[{id=>'root',command=>Selecto::Write::Command->new(operation=>'update',relation=>'parity_orders',predicate=>Selecto::Expression->eq('id',42),assignments=>{reference=>'preview'})}]);
  is attempt(sub{Selecto::Action::Graph->preview($e,$g)}),'required_data_rule_pending','DRW005 preview cannot grant protected authority';
  is scalar($db->selectrow_array('SELECT reference FROM parity_orders')),'initial','DRW005 preview preserved storage';
  my $missing=Selecto::Write::Graph->new(nodes=>[@{$g->nodes},{id=>'missing',command=>Selecto::Write::Command->new(operation=>'update',relation=>'parity_items',predicate=>Selecto::Expression->eq('id',999),assignments=>{quantity=>2}),bindings=>[{from=>'root',key=>'id',field=>'order_id'}]}]);
  is attempt(sub{$e->execute_graph($missing)}),'ambiguous_candidate_identity','DRW002 missing child identity is a structured candidate refusal';
  $db->do('DROP TABLE parity_items');$db->do('DROP TABLE parity_orders');
  my $generated=$f->{DW041};$raw=dclone($generated->{domain});$raw->{source}{source_table}='parity_parents';$raw->{writes}{relationships}{children}{domain}{source}{source_table}='parity_children';
  # MySQL and MariaDB cannot index TEXT without a length, and number new rows by a table option.
  my $family=$kind eq 'mysql' || $kind eq 'mariadb';
  my $pk=$kind eq 'sqlite' ? 'INTEGER PRIMARY KEY' : $family ? 'INTEGER AUTO_INCREMENT PRIMARY KEY' : 'INTEGER GENERATED BY DEFAULT AS IDENTITY (START WITH 100) PRIMARY KEY';
  my($key,$from)=$family ? ('VARCHAR(190)',' AUTO_INCREMENT=100') : ('TEXT','');
  $db->do("CREATE TABLE parity_parents(id $pk,label $key UNIQUE)$from");$db->do("CREATE TABLE parity_children(id $pk,parent_id INTEGER REFERENCES parity_parents(id),note $key,UNIQUE(parent_id,note))$from");
  $db->do('INSERT INTO parity_parents VALUES(?,?)',undef,@$_) for @{$generated->{dataset}{parents}};
  $db->do('INSERT INTO parity_children VALUES(?,?,?)',undef,@$_) for @{$generated->{dataset}{children}};
  $e=engine($db,$kind,$raw);
  my $probe=$generated->{probes}[0];my $parent=command($e,$probe->{parent});
  my $childspec=$probe->{children}[0];my $child=Selecto::Write::Command->new(operation=>'upsert',relation=>'parity_children',assignments=>$childspec->{assignments},metadata=>{map {$_=>$childspec->{$_}} qw(conflict_target upsert_update_fields)});
  my $gen=Selecto::Write::Graph->new(nodes=>[{id=>'root',command=>$parent},{id=>'child',command=>$child,bindings=>[{from=>'root',key=>'id',field=>'parent_id'}]}]);
  # MySQL and MariaDB refuse a child upsert bound to its parent, and the
  # graph stores no child.
  is attempt(sub{$e->execute_graph($gen)}),$family ? 'unsupported_scope_predicate' : '',$family ? 'DW041 bound child upsert is refused' : 'DW041 generated owner scopes a new child upsert';
  is scalar($db->selectrow_array(q{SELECT count(*) FROM parity_children WHERE parent_id=100 AND note='new'})),$family ? 0 : 1,$family ? 'DW041 refusal stores no child' : 'DW041 actual generated identity binds child';
  $db->do('DROP TABLE parity_children');$db->do('DROP TABLE parity_parents');$db->disconnect;
 };
}
done_testing;
