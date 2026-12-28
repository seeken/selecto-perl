use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use JSON::PP ();
use Selecto;
use Selecto::Engine;
use Selecto::PostgreSQL;
plan skip_all => 'disposable PostgreSQL required' unless $ENV{SELECTO_PERL_TEST_POSTGRES_URL};
unless (eval { require Selecto::Certification; 1 }) {
    my $error = $@;
    die $error unless $error =~ /\ACan't locate Selecto\/Certification\.pm in \@INC/;
    plan skip_all => 'Selecto::Certification is not installed';
}
my ($dsn,$user,$password)=Selecto::Certification::_connection_parts($ENV{SELECTO_PERL_TEST_POSTGRES_URL});
my $db=DBI->connect($dsn,$user,$password,{RaiseError=>1,PrintError=>0});
my $table='selecto_pg_rule_scalar_'.$$;
$db->do("CREATE TABLE $table(id BIGINT PRIMARY KEY,amount NUMERIC(5,2),active BOOLEAN,label TEXT)");
my $domain=Selecto::Domain->parse({
    schema_version => 3,
    name => 'Protected_scalar_rules',
    label => 'Protected scalar rules',
    source => {
        source_table => $table,
        rows => 'shared',
        primary_key => 'id',
        field_order => [qw(id amount active label)],
        columns => {
            id => {
                type => 'integer',
                write => ['insert'],
            },
            amount => {
                type => 'decimal',
                write => ['insert', 'update'],
                rules => [{gt => 0}, {lte => '1.24'}],
            },
            active => {
                type => 'boolean',
                write => ['insert'],
                rules => [{type => 'boolean'}],
            },
            label => {
                type => 'string',
                write => ['insert'],
                normalize => ['trim', 'uppercase'],
                rules => [{pattern => '[A-Z]+'}],
            },
        },
    },
    writes => {
        insert => {},
        update => {},
    },
});
my $engine=Selecto::Engine->new(domain=>$domain,adapter=>Selecto::PostgreSQL->new(dbh=>$db));
sub command { Selecto::Write::Command->new(operation=>'insert',relation=>$table,assignments=>{id=>$_[0],amount=>$_[1],active=>JSON::PP::true,label=>' ab '}) }
sub code { my ($work)=@_;return 'ok' if eval {$work->();1};die $@ unless ref($@) && $@->can('code');$@->code }
is(code(sub {$engine->execute_write(command(1,'1.244'))}),'ok','candidate uses actual fixed-scale PostgreSQL projection');
is_deeply($db->selectall_arrayref("SELECT amount::text,active::integer,label FROM $table"),[['1.24',1,'AB']],'stored scalars and normalized text match');
is(code(sub {$engine->execute_write(command(2,'1.245'))}),'data_rule_failed','rounding across the bound rejects');
is($db->selectrow_array("SELECT count(*) FROM $table"),1,'rejection preserves storage');
$db->begin_work;
$db->do('SET TRANSACTION ISOLATION LEVEL REPEATABLE READ');
$db->selectrow_array("SELECT count(*) FROM $table");
is(code(sub {$engine->execute_write(command(4,'1.20'))}),'required_data_rule_pending','old outer snapshots refuse fresh candidate authority');
ok(!$db->{AutoCommit},'refusal preserves the caller transaction');
$db->rollback;
$db->do("CREATE FUNCTION ${table}_trigger() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN NEW.amount := -1; RETURN NEW; END'");
$db->do("CREATE TRIGGER change_amount BEFORE INSERT ON $table FOR EACH ROW EXECUTE FUNCTION ${table}_trigger()");
is(code(sub {$engine->execute_write(command(3,'1.20'))}),'required_data_rule_pending','transforming trigger refuses before DML');
is($db->selectrow_array("SELECT count(*) FROM $table"),1,'trigger refusal preserves storage');
$db->do("DROP TABLE $table");$db->do("DROP FUNCTION ${table}_trigger()");$db->disconnect;
done_testing;
