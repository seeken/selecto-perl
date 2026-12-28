use 5.034;
use strict;
use warnings;
use utf8;
use Test::More;
use DBI;
use Selecto;
use Selecto::BoundedQuery;
use Selecto::Limits;

sub scalar_domain {
    Selecto::Domain->new(
    name => 'Bounded_rows',
    label => 'Bounded rows',
    table => 'bounded_rows',
    rows => 'shared',
    primary_key => 'id',
    fields => {id=>'integer',label=>'string'},
);
}
sub engine { Selecto::Engine->new(domain=>$_[1],adapter=>Selecto->adapter($_[0]=>temporary_relations=>1,dbh=>$_[2])) }
sub assert_rejected {
    my ($callback,$label)=@_;
    my $ok=eval {$callback->();1};my $error=$@;
    ok !$ok,$label;
    isa_ok $error,'Selecto::Error';
    return $error;
}

subtest 'SQLite transfer guard and cumulative consumption' => sub {
    plan skip_all=>'DBD::SQLite unavailable' unless eval {require DBD::SQLite;1};
    my $dbh=DBI->connect('dbi:SQLite:dbname=:memory:','','',{RaiseError=>1,PrintError=>0,sqlite_unicode=>1});
    $dbh->do('CREATE TABLE bounded_rows (id integer primary key,label text)');
    $dbh->do('INSERT INTO bounded_rows VALUES (?,?)',undef,1,'abcd');
    $dbh->do('INSERT INTO bounded_rows VALUES (?,?)',undef,2,'abcde');
    my $engine=engine('sqlite',scalar_domain(),$dbh);
    my $limits=Selecto::Limits->new(max_result_cell_bytes=>4,max_response_bytes=>100);
    my $one=$engine->query->select('label')->where(Selecto::Expression->eq('id',1));
    is_deeply(Selecto::BoundedQuery->all($engine,$one,limits=>$limits)->{rows},[['abcd']],'exact raw cell byte boundary succeeds');
    assert_rejected(sub{Selecto::BoundedQuery->all($engine,$engine->query->select('label'),limits=>$limits)},'oversized cell rejected');
    # Spy on native decode: the oversized payload never crosses the SQL guard.
    my @decoded;
    {
        no warnings 'redefine';
        local *Selecto::SQLite::_decode=sub{push @decoded,$_[1];return $_[1]};
        eval {Selecto::BoundedQuery->all($engine,$engine->query->select('label'),limits=>$limits)};
    }
    ok !(grep {defined($_)&&$_ eq 'abcde'} @decoded),'oversized bytes are suppressed before native decode';
    assert_rejected(sub{Selecto::BoundedQuery->all($engine,$engine->query->select('label'),max_rows=>1)},'row cap plus one is detected, not silently truncated');
    assert_rejected(sub{Selecto::BoundedQuery->all($engine,$engine->query->select('label'),
        limits=>Selecto::Limits->new(max_result_cell_bytes=>8,max_response_bytes=>8))},'cumulative cell bytes exceed whole result');
    is_deeply(Selecto::BoundedQuery->all($engine,$one)->{rows},[['abcd']],'database reusable after rejected transfer');
    my $calls=0;
    $dbh->sqlite_create_function('bounded_volatile',0,sub{++$calls == 1 ? 'abcd' : 'x'x100});
    my $volatile=Selecto::Statement->new(sql=>'SELECT bounded_volatile() AS label',
        columns=>['label'],params=>[],adapter_name=>'sqlite');
    is_deeply(Selecto::BoundedQuery->execute($engine,$volatile,limits=>$limits)->{rows},[['abcd']],
        'volatile value fenced before transfer guard');
    is $calls,1,'size guard and emitted cell share one evaluation';
    assert_rejected(sub{Selecto::BoundedQuery->all($engine,$engine->query->limit(1))},
        'empty selection has no implicit unbounded projection');
    my $cycle=[];push @$cycle,$cycle;
    assert_rejected(sub{Selecto::BoundedQuery->validate_result({columns=>['x'],rows=>[[$cycle]]},Selecto::Limits->new)},'cyclic cached result refused before serialization');
    assert_rejected(sub{Selecto::BoundedQuery->validate_result(
        {columns=>['children'],rows=>[[[{a=>1,b=>2}]]]},Selecto::Limits->new(max_total_cells=>3))},
        'child field cells count against total cell ceiling');
    $dbh->disconnect;
};

sub relation {
    my($table,$columns,%extra)=@_;
    return {
        source_table => $table,
        rows => 'shared',
        primary_key => 'id',
        field_order => [sort keys %$columns],
        columns => {
            map{$_=>{type=>$columns->{$_}}}keys %$columns,
        },
        %extra,
    };
}

subtest 'bounded reads require the same trusted tenant boundary as the canonical API' => sub {
    plan skip_all => 'DBD::SQLite unavailable' unless eval { require DBD::SQLite; 1 };
    my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0});
    $dbh->do('CREATE TABLE scoped_rows (id INTEGER, tenant_id INTEGER, label TEXT)');
    $dbh->do(q{INSERT INTO scoped_rows VALUES (1, 10, 'mine'), (2, 20, 'foreign')});
    my $domain = Selecto::Domain->parse({
        schema_version => 3,
        name => 'Scoped_rows',
        label => 'Scoped rows',
        source => {
            %{relation('scoped_rows', {id => 'integer', tenant_id => 'integer', label => 'string'})},
            rows => { tenant => 'tenant_id' },
        },
    });
    my $adapter = Selecto->adapter(sqlite => dbh => $dbh);
    my $unscoped = Selecto::Engine->new(domain => $domain, adapter => $adapter);
    my $query = $unscoped->query->select('label');
    my $error = assert_rejected(sub { Selecto::BoundedQuery->all($unscoped, $query) },
        'native UI cannot execute an unscoped tenant domain');
    is $error->code, 'missing_tenant_scope', 'same central authority error';
    my $scoped = Selecto::Engine->new(domain => $domain, adapter => $adapter, scope => {tenant => 10});
    my $statement = $scoped->compile($scoped->query->select('label'));
    $error = assert_rejected(sub { Selecto::BoundedQuery->execute($unscoped, $statement) },
        'a previously compiled statement cannot bypass read authority');
    is $error->code, 'missing_tenant_scope', 'execution rechecks the boundary';
    is_deeply(Selecto::BoundedQuery->all($scoped, $scoped->query->select('label'))->{rows}, [['mine']],
        'trusted engine context scopes bounded reads');
    my $required = Selecto::Engine->new(adapter => $adapter,
        domain => $domain->with_required_predicate(Selecto::Expression->eq('tenant_id', 20)));
    is_deeply(Selecto::BoundedQuery->all($required, $required->query->select('label'))->{rows}, [['foreign']],
        'an explicit trusted host predicate retains its authored contract');
    $dbh->disconnect;
};
sub child_domain {
    Selecto::Domain->parse({
        schema_version => 3,
        name => 'Bounded_parents',
        label => 'Bounded parents',
        source => relation('bounded_parents',{id=>'integer',tenant=>'integer'},
            associations=>{children=>{to=>'child',on=>{id=>'parent_id'},join=>'left',cardinality=>'many'}}),
        schemas => {
            child => relation('bounded_children',{id=>'integer',parent_id=>'integer',label=>'string'}),
        },
    });
}
subtest 'PostgreSQL per-parent bounded aggregation and transfer' => sub {
    my $url=$ENV{SELECTO_PERL_TEST_POSTGRES_URL};
    plan skip_all=>'SELECTO_PERL_TEST_POSTGRES_URL not configured' unless $url;
    plan skip_all=>'DBD::Pg unavailable' unless eval{require DBD::Pg;1};
    my($user,$host,$port,$db)=$url=~m{\Apostgres(?:ql)?://([^:@/]+)\@([^:/]+):(\d+)/([^?]+)};
    plan skip_all=>'simple disposable PostgreSQL URL required' unless $db;
    my $dbh=DBI->connect("dbi:Pg:dbname=$db;host=$host;port=$port",$user,'',{RaiseError=>1,PrintError=>0,pg_enable_utf8=>1});
    $dbh->do('CREATE TEMP TABLE bounded_parents(id integer primary key,tenant integer)');
    $dbh->do('CREATE TEMP TABLE bounded_children(id integer primary key,parent_id integer,label text)');
    $dbh->do('INSERT INTO bounded_parents VALUES (1,1),(2,2)');
    $dbh->do('INSERT INTO bounded_children VALUES (?,?,?)',undef,@$_)
        for [1,1,'Café'],[2,1,'second'],[3,2,'other tenant'];
    my $domain=child_domain()->with_required_predicate(Selecto::Expression->eq('tenant',1));
    my $engine=engine('postgresql',$domain,$dbh);
    my $query=$engine->query->select('id',Selecto::Expression->related_collection('children',['label'])->as('children'))->order_by('id');
    my $limits=Selecto::Limits->new(max_collection_rows=>2,max_total_collection_rows=>3);
    my $hidden=$engine->query->select(Selecto::Expression->window('count',[
        Selecto::Expression->related_collection('children',['label'])])->as('hidden'));
    my $hidden_error=assert_rejected(sub{Selecto::BoundedQuery->prepare($engine,$hidden)},
        'nested collection concealed inside another expression refuses bounded execution');
    is $hidden_error->code,'unsupported_feature','hidden collection profile refuses before compile or execution';
    my $prepared=Selecto::BoundedQuery->prepare($engine,$query,limits=>$limits);
    like $prepared->{statement}->sql,qr/LIMIT 3/,'cap plus one applied before JSON aggregation';
    my $ordered=$engine->query->select(Selecto::Expression->related_collection('children',['label'],
        order_by=>[['label','desc']])->as('children'));
    my $ordered_sql=Selecto::BoundedQuery->prepare($engine,$ordered,limits=>$limits)->{statement}->sql;
    like $ordered_sql,qr/ORDER BY [^;]*"label" DESC, [^;]*(?<![\w"\$])id ASC/,'authored child ordering gains stable primary key tie-breaker';

    my $rows=Selecto::BoundedQuery->execute($engine,$prepared)->{rows};
    is_deeply $rows,[[1,[{label=>'Café'},{label=>'second'}]]],'bounded children preserve order and required tenant predicate';
    $dbh->do('INSERT INTO bounded_children VALUES (4,1,?)',undef,'third');
    assert_rejected(sub{Selecto::BoundedQuery->all($engine,$query,limits=>$limits)},'extra child rejects complete response');
    $dbh->do('DELETE FROM bounded_children WHERE id=4');
    $dbh->do('UPDATE bounded_children SET label=? WHERE id=1',undef,'x'x100);
    assert_rejected(sub{Selecto::BoundedQuery->all($engine,$query,limits=>Selecto::Limits->new(max_result_cell_bytes=>64))},'large nested JSON suppressed before driver consumption');
    is $dbh->selectrow_array('SELECT 1'),1,'PG transaction usable after child/transfer failures';

    # Batched fetching: min(max_rows + 1, 100) rows per round trip, with the
    # row cap and the transfer guard still enforced row by row.
    $dbh->do('CREATE TEMP TABLE bounded_page(id integer primary key,label text,amount numeric(10,2))');
    $dbh->do(q{INSERT INTO bounded_page SELECT n,'row'||n,n/4.0 FROM generate_series(1,250) n});
    my $page_engine=Selecto::Engine->new(domain=>Selecto::Domain->new(
    name => 'Page',
    rows => 'shared',
    table => 'bounded_page',
    fields => {id=>'integer',label=>'string',amount=>'decimal'},
),adapter=>Selecto->adapter(postgresql=>(temporary_relations => 1,dbh=>$dbh)));
    my $page=$page_engine->query->select('id','label','amount')->order_by('id');
    my @fetch_sizes;
    my @direct_rows;
    {
        no warnings 'redefine';
        my $original=\&Selecto::PostgreSQL::stream_query;
        local *Selecto::PostgreSQL::stream_query=sub { my($self,$statement,%options)=@_; push @fetch_sizes,$options{fetch_size}; return $original->(@_) };
        my $execute=\&Selecto::PostgreSQL::execute_query;
        local *Selecto::PostgreSQL::execute_query=sub {
            my ($self,$statement)=@_;
            push @direct_rows, $statement->sql if $statement->sql =~ /selecto_transfer_overflow/;
            return $execute->(@_);
        };
        is_deeply(Selecto::BoundedQuery->all($page_engine,$page,max_rows=>1000)->{rows},$page_engine->all($page)->{rows},
            'batched bounded rows equal ordinary execution, in order, across fetches');
        is_deeply(Selecto::BoundedQuery->all($page_engine,$page->limit(50),max_rows=>50)->{rows},$page_engine->all($page->limit(50))->{rows},
            'a page smaller than a batch is one fetch');
        assert_rejected(sub{Selecto::BoundedQuery->all($page_engine,$page,max_rows=>120)},'row cap still detected inside a batch');
        $dbh->do('UPDATE bounded_page SET label=? WHERE id=150',undef,'x'x200);
        assert_rejected(sub{Selecto::BoundedQuery->all($page_engine,$page,max_rows=>1000,limits=>Selecto::Limits->new(max_result_cell_bytes=>64))},
            'transfer guard still rejects an oversized cell inside a batch');
    }
    is_deeply(\@fetch_sizes,[100,100,100],'larger bounded reads stream in batches of 100');
    is scalar(@direct_rows),1,'small page executes directly inside the read clock transaction';
    like $direct_rows[0],qr/LIMIT 51/,'direct page retains its cap plus one transfer guard';
    is $dbh->selectrow_array('SELECT 1'),1,'PG handle usable after batched bounded reads';
    my $sqlite=engine('sqlite',child_domain(),DBI->connect('dbi:SQLite:dbname=:memory:','','',{RaiseError=>1,PrintError=>0}));
    my $downgrade=assert_rejected(sub{Selecto::BoundedQuery->prepare($sqlite,$query)},
        'a query configured under a tenant predicate cannot run on an engine without it');
    is $downgrade->code,'mixed_tenant_scopes','dropping the required tenant predicate is refused';
    my $sqlite_query=$sqlite->query->select('id',Selecto::Expression->related_collection('children',['label'])->as('children'))->order_by('id');
    my $sqlite_prepared=Selecto::BoundedQuery->prepare($sqlite,$sqlite_query);
    ok @{$sqlite_prepared->{collections}},'SQLite supports bounded nested collection planning';
    like $sqlite_prepared->{statement}->sql,qr/LIMIT \d+/,'SQLite collection planning applies a finite child limit';
    $dbh->disconnect;
};

done_testing;
