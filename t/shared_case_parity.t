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
sub engine {
    my ( $db, $kind, $raw, %extra ) = @_;
    $raw = dclone($raw);
    $raw->{name} //= 'synthetic_parity';
    return Selecto::Engine->new(
        domain  => Selecto::Domain->parse($raw),
        limits  => Selecto::Limits->new( max_value_bytes => 16384 ),
        adapter => Selecto->adapter( $kind => ( dbh => $db ) ),
        %extra,
    );
}
sub parity_flat_v3 {
    my (%o) = @_;
    my $T = JSON::PP::true;
    return {
        schema_version => 3,
        name           => 'shared_json_writes',
        source         => {
            source_table => 'parity_flat',
            primary_key  => 'id',
            rows         => 'shared',
            field_order  => [qw(id tenant_id name secret)],
            columns      => {
                id        => { type => 'integer', write => ['insert'] },
                tenant_id => { type => 'integer', write => $o{tenant_write} // ['insert', 'update'] },
                name      => {
                    type     => 'string',
                    nullable => $T,
                    write    => $o{name_write} // ['insert', 'update'],
                    ( $o{name_required} ? ( required => $T ) : () ),
                },
                secret => { type => 'string', hidden => $T },
            },
            ( $o{row_revision} ? ( row_revision => $o{row_revision} ) : () ),
        },
        writes => {
            insert => {},
            update => { bulk => $T },
            delete => { bulk => $T },
            upsert => { conflict_targets => [ ['id'] ] },
        },
        ( $o{actions} ? ( actions => $o{actions} ) : () ),
    };
}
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
  my $raw = parity_flat_v3( name_required => 1 );
  my $e=engine($db,$kind,$raw);
  is attempt(sub{$e->execute_write(command($e,$f->{DW038}{probes}[0]))}),'missing_required_write_fields',"DW038 probe 0 requires required insert field";
  is attempt(sub{$e->execute_write(command($e,$f->{DW038}{probes}[2]))}),'','DW038 supplied control';
  $raw = parity_flat_v3( row_revision => { columns => ['name'], required => JSON::PP::true } );
  $e=engine($db,$kind,$raw);
  is attempt(sub{$e->execute_write(command($e,$f->{DW039}{probes}[0]))}),'row_revision_upsert_unsupported','DW039 revision cannot be bypassed by upsert';
  $raw = parity_flat_v3(
      name_write => ['insert'],
      actions    => {
          put => {
              conflict_target => ['id'],
              upsert          => { id => 1, name => 'ignored', tenant_id => 7 },
          },
      },
  );
  $e=engine($db,$kind,$raw);
  is attempt(sub{$e->execute_action($e->plan_action({action=>'put',inputs=>{}}))}),'','DW040 default mask preserves immutable field';
  $db->do('DROP TABLE parity_flat');
  $raw = {
      schema_version => 3,
      name           => 'synthetic_rule_review',
      source         => {
          source_table => 'parity_action',
          primary_key  => 'id',
          rows         => 'shared',
          field_order  => [qw(id quantity reference)],
          columns      => {
              id        => { type => 'integer' },
              quantity  => { type => 'integer', write => ['update'] },
              reference => { type => 'string', write => ['update'], rules => [ { nonblank => JSON::PP::true, stage => 'transaction' } ] },
          },
      },
      writes  => { update => {} },
      actions => {
          change => {
              inputs => { reason => { type => 'string', rules => [ { nonblank => JSON::PP::true } ] } },
              update => { quantity => 2 },
          },
      },
  };
  $db->do('CREATE TABLE parity_action(id INTEGER PRIMARY KEY,quantity INTEGER,reference TEXT)');$db->do(q{INSERT INTO parity_action VALUES(1,1,'stored')});$e=engine($db,$kind,$raw);
  is attempt(sub{$e->plan_action({action=>'change',target=>1,inputs=>$f->{DRW004}{invalid_inputs}})}),'data_rule_failed','DRW004 unconditional execution case enforces input';
  is attempt(sub{$e->execute_action($e->plan_action({action=>'change',target=>1,inputs=>$f->{DRW004}{valid_inputs}}))}),'','DRW004 protected execution control';
  is scalar($db->selectrow_array('SELECT quantity FROM parity_action')),2,'DRW004 persists selected case';$db->do('DROP TABLE parity_action');
  $raw = {
      schema_version => 3,
      name           => 'parity_text',
      source         => {
          source_table => 'parity_text',
          primary_key  => 'id',
          rows         => 'shared',
          field_order  => [qw(id quantity notes)],
          columns      => {
              id       => { type => 'integer', write => ['insert'] },
              quantity => { type => 'integer', write => [ 'insert', 'update' ] },
              notes    => { type => 'string',  write => [ 'insert', 'update' ] },
          },
          rules => dclone( $f->{DRW002}{flat_domain}{rules} ),
      },
      writes => { insert => {}, update => {} },
  };
  $db->do('CREATE TABLE parity_text(id INTEGER PRIMARY KEY,quantity INTEGER,notes TEXT)');$e=engine($db,$kind,$raw);
  is attempt(sub{$e->execute_write(Selecto::Write::Command->new(operation=>'insert',relation=>'parity_text',assignments=>$f->{DRW002}{flat_values}))}),'','DRW002 accepts text alias in native scalar storage';
  is scalar($db->selectrow_array('SELECT length(notes) FROM parity_text')),4097,'DRW002 unrelated long text stored';$db->do('DROP TABLE parity_text');
  $raw = {
      schema_version => 3,
      name           => 'synthetic_rule_review_orders',
      source         => {
          source_table => 'parity_orders',
          primary_key  => 'id',
          rows         => 'shared',
          field_order  => [qw(id reference)],
          columns      => {
              id        => { type => 'integer', write => ['insert'] },
              reference => { type => 'string',  write => [ 'insert', 'update' ] },
          },
          associations => {
              items => {
                  to          => 'items',
                  on          => { id => 'order_id' },
                  join        => 'left',
                  cardinality => 'many',
                  owned       => JSON::PP::true,
                  write       => [qw(insert update)],
                  min_items   => 1,
                  max_items   => 3,
              },
          },
      },
      schemas => {
          items => {
              source_table => 'parity_items',
              primary_key  => 'id',
              rows         => 'shared',
              field_order  => [qw(id order_id quantity)],
              columns      => {
                  id       => { type => 'integer', write => ['insert'] },
                  order_id => { type => 'integer' },
                  quantity => { type => 'integer', write => [ 'insert', 'update' ] },
              },
          },
      },
      writes => { insert => {}, update => {} },
  };
  $db->do('CREATE TABLE parity_orders(id INTEGER PRIMARY KEY,reference TEXT)');$db->do('CREATE TABLE parity_items(id INTEGER PRIMARY KEY,order_id INTEGER,quantity INTEGER)');
  $db->do(q{INSERT INTO parity_orders VALUES(42,'initial')});$db->do('INSERT INTO parity_items VALUES(11,42,1)');$e=engine($db,$kind,$raw);
  my $g=Selecto::Write::Graph->new(nodes=>[{id=>'root',command=>Selecto::Write::Command->new(operation=>'update',relation=>'parity_orders',predicate=>Selecto::Expression->eq('id',42),assignments=>{reference=>'preview'})}]);
  is attempt(sub{Selecto::Action::Graph->preview($e,$g)}),'required_data_rule_pending','DRW005 preview cannot grant protected authority';
  is scalar($db->selectrow_array('SELECT reference FROM parity_orders')),'initial','DRW005 preview preserved storage';
  my $missing=Selecto::Write::Graph->new(nodes=>[@{$g->nodes},{id=>'missing',command=>Selecto::Write::Command->new(operation=>'update',relation=>'parity_items',predicate=>Selecto::Expression->eq('id',999),assignments=>{quantity=>2}),bindings=>[{from=>'root',key=>'id',field=>'order_id'}]}]);
  is attempt(sub{$e->execute_graph($missing)}),'ambiguous_candidate_identity','DRW002 missing child identity is a structured candidate refusal';
  if ($kind eq 'mysql' || $kind eq 'mariadb') {
    $db->do('INSERT INTO parity_orders VALUES(43, \'other\')');
    $db->do('INSERT INTO parity_items VALUES(12, 43, 3)');
    my $update_child = sub {
      my ($id) = @_;
      return Selecto::Write::Graph->new(nodes => [@{$g->nodes}, {
      id => 'existing', bindings => [{from => 'root', key => 'id', field => 'order_id'}],
      command => Selecto::Write::Command->new(operation => 'update', relation => 'parity_items',
        predicate => Selecto::Expression->eq('id',$id), assignments => {quantity => 2}),
      }]);
    };
    is attempt(sub { $e->execute_graph($update_child->(12)) }), 'ambiguous_candidate_identity',
      'a child of another parent cannot resolve here';
    is attempt(sub { $e->execute_graph($update_child->(11)) }), 'required_data_rule_pending',
      'a matching child cannot establish complete collection membership';
    is_deeply $db->selectcol_arrayref('SELECT reference FROM parity_orders ORDER BY id'), ['initial', 'other'], 'all refusals preserve both parents';
    is_deeply $db->selectcol_arrayref('SELECT quantity FROM parity_items ORDER BY id'), [1, 3], 'all refusals preserve both children';
  }
  $db->do('DROP TABLE parity_items');$db->do('DROP TABLE parity_orders');
  my $generated=$f->{DW041};
  $raw = {
      schema_version => 3,
      name           => 'graph_parents',
      source         => {
          source_table => 'parity_parents',
          primary_key  => 'id',
          rows         => 'shared',
          field_order  => [qw(id label)],
          columns      => {
              id    => { type => 'integer', write => ['insert'] },
              label => { type => 'string',  write => [ 'insert', 'update' ] },
          },
          associations => {
              children => {
                  to          => 'children',
                  on          => { id => 'parent_id' },
                  join        => 'left',
                  cardinality => 'many',
                  owned       => JSON::PP::true,
                  write       => [qw(insert update delete)],
                  unique_by   => [ [qw(parent_id note)] ],
              },
          },
      },
      schemas => {
          children => {
              source_table => 'parity_children',
              primary_key  => 'id',
              rows         => 'shared',
              unique_keys  => { parent_note => [qw(parent_id note)] },
              field_order  => [qw(id parent_id note)],
              columns      => {
                  id        => { type => 'integer', write => ['insert'] },
                  parent_id => { type => 'integer' },
                  note      => { type => 'string',  write => [ 'insert', 'update' ] },
              },
          },
      },
      writes => {
          insert => {},
          update => {},
          delete => {},
          upsert => { conflict_targets => [ ['label'] ] },
      },
  };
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
