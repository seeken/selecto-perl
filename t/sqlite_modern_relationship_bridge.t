use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use Selecto;
use Selecto::Write::Operation ();
plan skip_all=>'DBD::SQLite is optional' unless eval{require DBI;require DBD::SQLite;1};

sub copy {Selecto::Domain::QueryContract->copy_declaration({value=>$_[0]})->{value}}
sub code {
    my ($work)=@_;return 'ok' if eval{$work->();1};
    return ref($@) eq 'Selecto::Error' ? $@->code : "untyped: $@";
}
sub domain {
    my ($table,$fields)=@_;
    return {
        schema_version => 3,
        name => $table,
        source => {
            source_table => $table,
            primary_key => 'id',
            field_order => $fields,
            rows => { tenant => 'tenant_id' },
            columns => {
                map {
                    $_ => {
                        type => $_ eq 'name' || $_ eq 'tenant_id' ? 'string' : 'integer',
                        ( $_ eq 'id' ? ( write => ['insert'] ) : $_ eq 'name' ? ( write => ['insert', 'update'] ) : () ),
                    }
                } @$fields,
            },
        },
        writes => {
            insert => { returning => 'all' },
            update => { returning => 'all' },
            delete => {},
        },
    };
}
sub composition {
    my ($mode)=@_;my $parent=domain('parents',[qw(id tenant_id name)]);
    my $child=domain('children',[qw(id tenant_id parent_id name)]);
    $parent->{source}{associations}{children}={
        to => $child->{source}, on => { id => 'parent_id' }, join => 'left', cardinality => 'many',
        owned => JSON::PP::true,
        write => $mode eq 'append_only' ? ['insert'] : [qw(insert update delete)],
        identity => ['id'],
        ($mode eq 'full_set' ? (left_out => 'delete') : ()),
    };
    return $parent;
}
my $db=DBI->connect('dbi:SQLite:dbname=:memory:','','',{RaiseError=>1,PrintError=>0,AutoCommit=>1});
$db->do('PRAGMA temp_store=MEMORY');$db->do('PRAGMA foreign_keys=OFF');
$db->do('CREATE TABLE parents(id INTEGER PRIMARY KEY,tenant_id TEXT NOT NULL,name TEXT)');
$db->do('CREATE TABLE children(id INTEGER PRIMARY KEY,tenant_id TEXT NOT NULL,parent_id INTEGER NOT NULL,name TEXT)');
$db->do('CREATE TABLE targets(id INTEGER PRIMARY KEY,name TEXT)');
$db->do('CREATE TABLE memberships(id INTEGER PRIMARY KEY,tenant_id TEXT NOT NULL,parent_id INTEGER NOT NULL,target_id INTEGER)');
$db->do("INSERT INTO targets VALUES(42,'protected target')");
my $adapter=Selecto->adapter(sqlite=>dbh=>$db);
sub engine {Selecto::Engine->new(domain=>Selecto::Domain->parse($_[0]),adapter=>$adapter,write_context=>{tenant_id=>'A'})}
sub compile {$_[0]->compile(context=>{tenant_id=>'A'})}
sub run {my($raw,$operation)=@_;engine($raw)->execute_graph(compile($operation)->{command})}
my (@sql,@auth,@hooks);
$db->sqlite_trace(sub{push@sql,$_[0]});$db->sqlite_set_authorizer(sub{push@auth,[@_];0});$db->sqlite_update_hook(sub{push@hooks,[@_]});
my $zero=sub {
    my($label,$expected,$work)=@_;@sql=();@auth=();@hooks=();
    is(code($work),$expected,$label);is(scalar@sql,0,"$label: no SQL execution");
    is(scalar@auth,0,"$label: no native prepare authority calls");is(scalar@hooks,0,"$label: no physical update hooks");
};
my $delta=composition('delta');
is(code(sub{run($delta,Selecto::Write::Operation->new($delta)->insert({name=>'parent',children=>{create=>[{name=>'first'},{name=>'second'}]}}))}),
    'ok','modern-only composition delta creates real parent and children');
is_deeply($db->selectall_arrayref('SELECT id,tenant_id,parent_id,name FROM children ORDER BY id'),
    [[1,'A',1,'first'],[2,'A',1,'second']],'actual generated bindings and host tenant are stored');
my $string_grant=copy($delta);$string_grant->{source}{associations}{children}{owned}='1';
my $new_child=compile(Selecto::Write::Operation->new($delta)->update({name=>'bad string grant',children=>{create=>[{name=>'blocked'}]}})->filter(['id',1]))->{command};
$zero->('authored string is not a native Boolean grant','invalid_domain',sub{engine($string_grant)->execute_graph($new_child)});
is(code(sub{run($delta,Selecto::Write::Operation->new($delta)->update({name=>'delta',children=>{
    create=>[{name=>'third'}],update=>[{id=>1,name=>'changed'}],delete=>[{id=>2}]}})->filter(['id',1]))}),
    'ok','modern-only delta executes declared create, update and delete');
is_deeply($db->selectall_arrayref('SELECT id,parent_id,name FROM children ORDER BY id'),[[1,1,'changed'],[3,1,'third']],
    'delta actual rows match requested mutations');
$db->do("INSERT INTO parents VALUES(2,'B','other parent')");$db->do("INSERT INTO children VALUES(20,'B',2,'other child')");
my $full=composition('full_set');
is(code(sub{run($full,Selecto::Write::Operation->new($full)->update({name=>'full',children=>[{id=>1,name=>'kept'}]})->filter(['id',1]))}),
    'ok','modern-only full_set omission derives actual owned cleanup');
is_deeply($db->selectall_arrayref('SELECT id,tenant_id,parent_id,name FROM children ORDER BY id'),[[1,'A',1,'kept'],[20,'B',2,'other child']],
    'full-set cleanup removes only omitted rows of the actual returned parent');
my $empty=compile(Selecto::Write::Operation->new($full)->update({name=>'empty',children=>[]})->filter(['id',1]))->{command};
my $no_delete=copy($full);$no_delete->{source}{associations}{children}{write}=[qw(insert update)];delete $no_delete->{source}{associations}{children}{left_out};
my $denied=engine($no_delete);
$zero->('compiled graph cannot invent an omitted delete grant','write_operation_not_enabled',sub{$denied->execute_graph($empty)});
is(code(sub{engine($full)->execute_graph($empty)}),'ok','modern-only empty full_set performs actual cleanup');
is_deeply($db->selectall_arrayref('SELECT id,tenant_id,parent_id,name FROM children ORDER BY id'),[[20,'B',2,'other child']],
    'empty full_set retains other tenant and parent rows');
is(code(sub{run($full,Selecto::Write::Operation->new($full)->insert({name=>'full insert',children=>[{name=>'new full'}]}))}),
    'ok','full_set root insertion does not require update-only omission cleanup');
my $incomplete=compile(Selecto::Write::Operation->new($full)->update({name=>'incomplete',children=>[{id=>21,name=>'kept'}]})->filter(['id',3]))->{command};
my $without_set=Selecto::Write::Graph->new(nodes=>$incomplete->nodes,metadata=>{mode=>'full_set',delete_missing=>1});
$zero->('informational mode cannot replace actual full-set cleanup','invalid_write_graph',sub{engine($full)->execute_graph($without_set)});
my $append=composition('append_only');
my $forged=Selecto::Write::Graph->new(nodes=>[
    {id=>'root',command=>Selecto::Write::Command->new(operation=>'update',relation=>'parents',assignments=>{name=>'fake'},predicate=>Selecto::Expression->eq('id',3))},
    {id=>'child',command=>Selecto::Write::Command->new(operation=>'update',relation=>'children',assignments=>{name=>'fake'},predicate=>Selecto::Expression->eq('id',21),
        metadata=>{nested_graph=>{mutation_mode=>'delta',semantic_operation=>'update'}}),bindings=>[{field=>'parent_id',from=>'root',key=>'id'}]}]);
$zero->('forged delta metadata cannot grant update under append_only','write_operation_not_enabled',sub{engine($append)->execute_graph($forged)});

my $link=domain('parents',[qw(id tenant_id name)]);
$link->{schemas}{targets}={
    source_table => 'targets', primary_key => 'id', rows => 'shared',
    columns => { id => { type => 'integer' }, name => { type => 'string' } },
};
$link->{source}{associations}{memberships}={
    to => {
        source_table => 'memberships', primary_key => 'id', rows => { tenant => 'tenant_id' },
        field_order => [qw(id tenant_id parent_id target_id)],
        columns => {
            id => { type => 'integer', write => ['insert'] },
            tenant_id => { type => 'string' },
            parent_id => { type => 'integer' },
            target_id => { type => 'integer', write => ['insert'], refers_to => 'targets' },
        },
    },
    on => { id => 'parent_id' }, join => 'left', cardinality => 'many',
    owned => JSON::PP::true, write => ['insert', 'delete'], identity => ['id'],
};
is(code(sub{run($link,Selecto::Write::Operation->new($link)->update({name=>'linked',memberships=>{create=>[{id=>101,target_id=>42}]}})->filter(['id',1]))}),
    'ok','owned membership insert creates an actual membership row');
is_deeply($db->selectall_arrayref('SELECT * FROM memberships'),[[101,'A',1,42]],'membership relation has exact generated ownership');
is_deeply($db->selectall_arrayref('SELECT * FROM targets'),[[42,'protected target']],'link does not mutate shared target');
my $unlink=compile(Selecto::Write::Operation->new($link)->update({name=>'unlinked',memberships=>{delete=>[{id=>101}]}})->filter(['id',1]))->{command};
my $no_unlink=copy($link);$no_unlink->{source}{associations}{memberships}{write}=['insert'];
$zero->('compiled delete cannot invent a host delete grant','write_operation_not_enabled',sub{engine($no_unlink)->execute_graph($unlink)});
is(code(sub{engine($link)->execute_graph($unlink)}),'ok','owned membership delete removes actual membership');
is_deeply($db->selectall_arrayref('SELECT * FROM memberships'),[],'unlink removes only the membership row');
is_deeply($db->selectall_arrayref('SELECT * FROM targets'),[[42,'protected target']],'unlink preserves shared target');
my $before=$db->selectall_arrayref('SELECT * FROM parents ORDER BY id');
isnt(code(sub{run($link,Selecto::Write::Operation->new($link)->update({name=>'missing target',memberships=>{create=>[{id=>102,target_id=>999}]}})->filter(['id',1]))}),
    'ok','link requires an actual target even with physical foreign keys disabled');
is_deeply($db->selectall_arrayref('SELECT * FROM parents ORDER BY id'),$before,'missing target rolls back real root prefix');
is_deeply($db->selectall_arrayref('SELECT * FROM memberships'),[],'missing target stores no orphan membership');
my $wrong_table=Selecto::Write::Graph->new(nodes=>[
    {id=>'root',command=>Selecto::Write::Command->new(operation=>'update',relation=>'parents',assignments=>{name=>'bad'},predicate=>Selecto::Expression->eq('id',1))},
    {id=>'child',command=>Selecto::Write::Command->new(operation=>'insert',relation=>'targets',assignments=>{id=>99,name=>'bad'}),bindings=>[{field=>'parent_id',from=>'root',key=>'id'}]}]);
$zero->('graph child cannot retarget an unrelated table','write_relation_mismatch',sub{engine($delta)->execute_graph($wrong_table)});
is($db->selectrow_array('PRAGMA temp_store'),2,'TEMP stays in memory');
is_deeply([grep{length($_->[2])}@{$db->selectall_arrayref('PRAGMA database_list')}],[],'main and all schemas are memory only');
$db->sqlite_trace(undef);$db->sqlite_set_authorizer(undef);$db->sqlite_update_hook(undef);$db->disconnect;
done_testing;
