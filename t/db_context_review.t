use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use JSON::PP ();
use File::Temp qw(tempfile);
use Selecto;
use Selecto::BoundedQuery;
use lib 't/lib';
use TestSelecto;

sub code (&) {
    my ($work) = @_;
    return '' if eval { $work->(); 1 };
    my $error = $@;
    return ref($error) && $error->isa('Selecto::Error') ? $error->code : "$error";
}
sub memory { DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError=>1, PrintError=>0}) }
my $statement = Selecto::Statement->new(sql => 'SELECT 1 AS id', params => [], columns => ['id']);

subtest '#3 direct unsupported entry points refuse before database I/O' => sub {
    for my $backend (qw(sqlite mysql mariadb duckdb)) {
        my $dbh = memory();
        for my $required (0, 1) {
            my $a = Selecto->adapter($backend => dbh => $dbh, db_context => $required ? 'required' : 'optional');
            for my $method (qw(execute_query stream_query)) {
                my @sql;
                $dbh->sqlite_trace(sub { push @sql, $_[0] });
                my @io;
                my $select = DBI::db->can('selectrow_array');
                my $prepare = DBI::db->can('prepare');
                my $do = DBI::db->can('do');
                no warnings 'redefine';
                local *DBI::db::selectrow_array = sub { push @io, 'select'; $select->(@_) };
                local *DBI::db::prepare = sub { push @io, 'prepare'; $prepare->(@_) };
                local *DBI::db::do = sub { push @io, 'do'; $do->(@_) };
                my $result = code {
                    my $r = $a->$method($statement, $required ? () : (db_context => {role=>'app_user'}));
                    $r->close if Scalar::Util::blessed($r) && $r->can('close');
                };
                $dbh->sqlite_trace(undef);
                is($result, $required ? 'db_context_required' : 'unsupported_feature', "$backend $method mode $required");
                is_deeply(\@sql, [], 'no SQL sent');
                is_deeply(\@io, [], 'no DBI command attempted');
            }
        }
    }
};

subtest '#9 empty settings are empty on unsupported adapters' => sub {
    for my $backend (qw(sqlite mysql mariadb duckdb)) {
        my $a = Selecto->adapter($backend => dbh => memory(), db_context => 'required');
        is(code { $a->with_db_context({settings=>{}}, sub { die 'ran' }) }, 'db_context_required', $backend);
    }
};

subtest '#10 optional undef configuration and context members' => sub {
    my $dbh = memory();
    is(code { Selecto->adapter(postgresql => dbh=>$dbh, tenant_binding=>undef) }, '', 'unset optional binding');
    my $a = Selecto->adapter(postgresql => dbh=>$dbh, allowed_settings=>['app.']);
    is(code { $a->with_db_context({role=>undef,settings=>{'app.x'=>'7'}}, sub {}) }, '', 'undef role is absent like undef settings');
    my $b = Selecto->adapter(postgresql => dbh=>$dbh, allowed_settings=>['request.jwt.claims'],
      tenant_binding=>{setting=>'request.jwt.claims',path=>'tenant.id'});
    my $ctx = {settings=>{'request.jwt.claims'=>'{"tenant":{"id":"7"}}'}};
    $@ = 'outer exception';
    Selecto::DBContext->bind_tenant($b,$ctx,7);
    is($@, 'outer exception', 'JSON binding preserves caller exception');
};

my $url = $ENV{SELECTO_PERL_TEST_POSTGRES_URL};
SKIP: {
    skip 'RAM PostgreSQL not configured', 10 unless $url;
    require Selecto::Certification;
    my ($dsn,$user,$pass) = Selecto::Certification::_connection_parts($url);
    my $connect = sub { DBI->connect($dsn,$user,$pass,{RaiseError=>1,PrintError=>0,pg_enable_utf8=>1}) };
    my $dbh = $connect->();
    $dbh->do(q{DO $$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='selecto_review_user') THEN CREATE ROLE selecto_review_user; END IF; END $$});
    $dbh->do('DROP TABLE IF EXISTS selecto_review_items');
    $dbh->do('CREATE TABLE selecto_review_items(id integer PRIMARY KEY, tenant_id integer, name text)');
    $dbh->do(q{INSERT INTO selecto_review_items VALUES(1,7,'a'),(2,8,'b')});
    $dbh->do('ALTER TABLE selecto_review_items ENABLE ROW LEVEL SECURITY');
    $dbh->do(q{CREATE POLICY tenant ON selecto_review_items USING (tenant_id::text=current_setting('app.tenantId',true))});
    $dbh->do('GRANT SELECT, UPDATE ON selecto_review_items TO selecto_review_user');
    my $domain = TestSelecto::writable_domain(name=>'Review',table=>'selecto_review_items',fields=>{id=>'integer',tenant_id=>'integer',name=>'string'});
    my $ctx = {role=>'selecto_review_user',settings=>{'app.tenantId'=>'7'}};
    my $other = {%$ctx,settings=>{'app.tenantId'=>'8'}};
    my $make = sub {
        my (%extra) = @_;
        Selecto::Engine->new(domain=>$domain,adapter=>Selecto->adapter(postgresql=>dbh=>$dbh,
          allowed_roles=>['selecto_review_user'],allowed_settings=>['app.'],%extra));
    };
    my $e = $make->();
    my $q = $e->query->select('id')->order_by('id');

    subtest '#1 handler transactions verify rather than set context' => sub {
        my $installed;
        my $handler = sub {
            my ($work) = @_;
            $dbh->begin_work;
            $dbh->do(q{SELECT set_config('role','selecto_review_user',true),set_config('app.tenantId',?,true)},undef,$installed) if defined $installed;
            my $result;
            my $ok = eval { $result=$work->(); 1 };
            my $error=$@;
            $dbh->rollback;
            die $error unless $ok;
            return $result;
        };
        my $he = $make->(transaction_handler=>$handler,db_context=>'required');
        is(code { $he->transaction(sub { 1 },db_context=>$ctx) },'db_context_mismatch','unconfigured handler refused');
        $installed='8';
        is(code { $he->write->update->assignments(name=>'changed')->filter(['id',2])->execute(db_context=>$ctx) },'db_context_mismatch','mismatching handler write refused');
        $installed='7';
        is($he->transaction(sub { my ($tx)=@_; $tx->all($q)->{rows}[0][0] },db_context=>$ctx),1,'matching handler callback reads confined rows');
        is($he->write->update->assignments(name=>'changed')->filter(['id',1])->execute(db_context=>$ctx)->affected_rows,1,'matching handler write accepted');
        is($dbh->selectrow_array('SELECT name FROM selecto_review_items WHERE id=1'),'a','handler owns rollback');
    };

    subtest '#2 GUC case folding cannot bypass tenant binding' => sub {
        $dbh->begin_work;
        $dbh->do(q{SELECT set_config('app.tenantId','7',true),set_config('app.tenantid','8',true)});
        is_deeply($dbh->selectrow_arrayref(q{SELECT current_setting('app.tenantId'),current_setting('APP.TENANTID')}),['8','8'],'PostgreSQL names are case insensitive');
        $dbh->rollback;
        my $be=$make->(tenant_binding=>{setting=>'app.tenantId'})->with_scope(tenant=>7);
        my $leaked;
        my $duplicate=code { $leaked=$be->all($be->query->select('id')->order_by('id'),db_context=>{%$ctx,settings=>{'app.tenantId'=>'7','app.tenantid'=>'8'}})->{rows} };
        is($duplicate,'invalid_db_context','case duplicate refused');
        diag('duplicate setting rows: '.JSON::PP->new->encode($leaked)) unless $duplicate;
        is(code { is_deeply($be->all($be->query->select('id')->order_by('id'),db_context=>{%$ctx,settings=>{'APP.TENANTID'=>'7'}})->{rows},[[1]],'case variant binding and allow prefix work') },'','case variant read accepted');
        is(code { my $exact=$make->(allowed_settings=>['APP.TENANTID'],tenant_binding=>{setting=>'app.tenantid'})->with_scope(tenant=>7);
        is_deeply($exact->all($exact->query->select('id'),db_context=>$ctx)->{rows},[[1]],'exact allow name and binding are case insensitive') },'','case variant configuration accepted');
    };

    subtest '#4 unchecked handles and nested reads cannot ignore context' => sub {
        my $foreign=Selecto->adapter(postgresql=>dbh=>memory(),allowed_roles=>['selecto_review_user']);
        for my $method (qw(execute_query stream_query)) {
            is(code { $foreign->$method($statement,db_context=>{role=>'selecto_review_user'}) },'unsupported_feature',"$method refuses unchecked driver");
        }
        my $original=Selecto::PostgreSQL->can('_execute_raw');
        my ($nested,$seen);
        {
            no warnings 'redefine';
            local *Selecto::PostgreSQL::_execute_raw=sub {
                my ($a,@args)=@_;
                unless ($nested) {
                    $nested=1;
                    $seen=code { $e->all($q,db_context=>$other) };
                    $nested=0;
                }
                return $original->($a,@args);
            };
            is_deeply($e->all($q,db_context=>$ctx)->{rows},[[1]],'outer read remains confined');
        }
        is($seen,'db_context_mismatch','nested different context refused');
    };

    subtest '#5 role safety cache follows the handle' => sub {
        my $ce=$make->();
        $ce->all($q,db_context=>$ctx);
        my $second=$connect->();
        $dbh->do('ALTER ROLE selecto_review_user BYPASSRLS');
        $ce->adapter->dbh($second);
        my $error=code { $ce->all($q,db_context=>$ctx) };
        $dbh->do('ALTER ROLE selecto_review_user NOBYPASSRLS');
        is($error,'db_context_role_refused','replacement handle checks role catalog again');
        $second->disconnect;
    };

    subtest '#6 context supports dollar-only placeholders' => sub {
        local $dbh->{pg_placeholder_dollaronly}=1;
        is(code { is_deeply($e->all($q,db_context=>$ctx)->{rows},[[1]],'dollar-only read confined') },'','admission accepts native placeholders');
    };

    subtest '#7 previews extract context and bind engine tenant' => sub {
        my $raw = Selecto::Domain::dclone($domain->as_document);
        $raw->{source}{rows} = { tenant => 'tenant_id' };
        delete $raw->{source}{columns}{tenant_id}{write};
        $raw->{source}{rules} = {
            schema      => 'selecto.data_rules.v1',
            definitions => { nonblank => { version => 1, test => { op => 'text.nonblank' } } },
            normalizers => {},
            bindings    => { name => { subject => { scope => 'candidate', path => ['name'] }, operations => ['update'], rule => { id => 'nonblank', version => 1 } } },
        };
        $raw->{actions} = { rename => { update => { name => 'preview' } } };
        my $pe=Selecto::Engine->new(domain=>Selecto::Domain->parse($raw,strict=>1),adapter=>$make->(db_context=>'required',tenant_binding=>{setting=>'app.tenantId'})->adapter)->with_scope(tenant=>7);
        my $command=Selecto::Write::Command->new(operation=>'update',relation=>'selecto_review_items',assignments=>{name=>'preview'},predicate=>Selecto::Expression->eq('id',1));
        is(code { $pe->preview_write($command,db_context=>$ctx) },'','direct stored-rule preview');
        is(code { $pe->write->update->assignments(name=>'preview')->filter(['id',1])->preview(db_context=>$ctx) },'','builder stored-rule preview');
        my $plan=$pe->plan_action({action=>'rename',target=>1});
        is(code { $pe->preview_action($plan,db_context=>$ctx) },'','action preview');
        is($dbh->selectrow_array('SELECT name FROM selecto_review_items WHERE id=1'),'a','previews do not mutate');
    };

    subtest '#8 direct bounded stream checks tenant before BEGIN' => sub {
        my $a=$make->(tenant_binding=>{setting=>'app.tenantId'})->adapter;
        my $stmt=$e->compile($q);
        my $original=DBI::db->can('begin_work');
        my $begins=0;
        my ($trace,$path)=tempfile(UNLINK=>1);
        $dbh->pg_server_trace($trace);
        {
            no warnings 'redefine';
            local *DBI::db::begin_work=sub { ++$begins; $original->(@_) };
            is(code { $a->stream_query($stmt,bounded=>1,db_context=>$ctx) },'db_context_tenant_mismatch','binding refuses direct stream');
        }
        $dbh->pg_server_untrace;
        close $trace;
        open my $read,'<',$path or die $!;
        my $wire=do { local $/; <$read> };
        close $read;
        my @commands=$wire =~ /\tF\t\d+\t(?:Query|Parse)\t([^\n]*)/g;
        is($begins,0,'no transaction opened');
        is(scalar(@commands),0,'no PostgreSQL command before tenant refusal');
        diag('pre-refusal wire commands: '.join(', ',@commands)) if @commands;
    };

    subtest '#10 last option wins without early validation' => sub {
        my $re=$make->(db_context=>'required');
        is(code { is_deeply($re->all($q,db_context=>undef,db_context=>$ctx)->{rows},[[1]],'read uses last context') },'','read accepts override');
        is(code { $re->write->update->assignments(name=>'a')->filter(['id',1])->execute(db_context=>undef,db_context=>$ctx) },'','builder accepts override');
        my @warnings;
        {
            local $SIG{__WARN__}=sub {push @warnings,@_};
            code { $re->all($q,undef,1,db_context=>$ctx) };
            code { $re->write->update->assignments(name=>'a')->filter(['id',1])->preview(undef,1,db_context=>$ctx) };
        }
        is_deeply([grep {/uninitialized/} @warnings],[],'undefined option keys do not warn');
        @warnings=();
        {
            local $SIG{__WARN__}=sub {push @warnings,@_};
            $dbh->do("SET client_encoding TO 'LATIN1'");
            code { $e->all($q,db_context=>$ctx) };
            $dbh->do("SET client_encoding TO 'UTF8'");
        }
        is_deeply([grep {/no transaction/} @warnings],[],'pre-BEGIN failure does not warn on rollback');
    };

    subtest '#11 bounded operation reports role without settings' => sub {
        my (@records, @audits);
        my $t=Selecto::Telemetry->new(observer=>sub {push @records,$_[0]->to_hash},audit=>sub {push @audits,$_[0]});
        local $e->{telemetry_audit}={actor_ref=>'synthetic-actor',audit_id=>'bounded-review',occurred_at=>'2026-12-01T00:00:00Z'};
        $t->operation({operation_kind=>'execute'},sub {
            my ($op)=@_;
            $op->domain($domain->name,$domain->fingerprint);
            $op->validated({shape=>'detail'},$e->{telemetry_audit});
            Selecto::BoundedQuery->all($e,$q,db_context=>$ctx);
        });
        ok(scalar(grep { ($_->{attributes}{'selecto.db_context.role'}//'') eq $ctx->{role} } @records),'active bounded operation records role');
        is(exists($audits[0]{db_context_role}) ? $audits[0]{db_context_role} : undef,$ctx->{role},'bounded read audit records role');
        unlike(JSON::PP->new->encode([\@records,\@audits]),qr/app\.tenantId/,'setting omitted');
    };
    $dbh->do('DROP TABLE selecto_review_items');
    $dbh->disconnect;
}
done_testing;
