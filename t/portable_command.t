use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use Selecto::Write::Operation;
use Selecto::Write::PortableCommand;

sub domain {
    my (%opts) = @_;
    my $with_context_fk = exists $opts{context_fk} ? $opts{context_fk} : 1;
    return {
        schema_version => 3,
        name           => 'items',
        source         => {
            source_table => 'items',
            primary_key  => 'id',
            rows         => { tenant => 'tenant_id' },
            field_order  => [qw(id tenant_id account_id name quantity)],
            columns      => {
                id         => { type => 'integer' },
                tenant_id  => { type => 'string' },
                account_id => {
                    type      => 'integer',
                    refers_to => 'accounts',
                    ( $with_context_fk
                        ? ( value_from => { context => 'account_id', on => ['insert'] } )
                        : ( write => [qw(insert update)] ) ),
                },
                name     => { type => 'string', write => [qw(insert update)], required => JSON::PP::true },
                quantity => { type => 'integer', write => [qw(insert update)] },
            },
        },
        schemas => {
            accounts => {
                source_table => 'accounts',
                primary_key  => 'id',
                rows         => { tenant => 'tenant_id' },
                field_order  => [qw(id tenant_id)],
                columns      => {
                    id        => { type => 'integer' },
                    tenant_id => { type => 'string' },
                },
            },
        },
        writes => {
            insert => { returning => 'all' },
            update => { returning => 'all' },
            delete => { returning => 'all' },
            upsert => { returning => 'all', conflict_targets => [ [qw(tenant_id name)] ] },
        },
    };
}
sub operation { Selecto::Write::Operation->new(domain(@_))->with_tenant({tenant_id => 'tenant-a'}) }
sub compile { $_[0]->compile(context => {account_id => 42}) }
sub refuses {
    my ($code, $work, $label) = @_;
    my $ok = eval {$work->();1};my$error=$@;
    ok !$ok && ref($error) eq 'Selecto::Error', $label;
    is ref($error) ? $error->details->{code} // $error->code : 'untyped', $code, 'typed boundary reason';
    return $error;
}

for my $type (qw(insert update upsert delete)) {
    my $op = operation( $type eq 'upsert' ? ( context_fk => 0 ) : () )
      ->operation($type, $type eq 'delete' ? {} : {name => 'item', quantity => 2, ($type eq 'upsert' ? (account_id => 42) : ())});
    $op = $op->filter(['id',7]) if $type eq 'update' || $type eq 'delete';
    $op = $op->conflict_target([qw(tenant_id name)]) if $type eq 'upsert';
    my $compiled = compile($op);
    isa_ok $compiled->{command}, 'Selecto::Write::Command', "adapter-neutral $type command";
    is $compiled->{command}->relation, 'items', 'relation comes from authored domain';
    is_deeply $compiled->{command}->metadata->{expected_cardinality}, ['exactly',1], 'exact cardinality preserved';
    is_deeply $compiled->{command}->metadata->{returning}, [qw(account_id id name quantity tenant_id)], 'all returning resolves actual root fields';
    is $compiled->{context}{tenant_id}, 'tenant-a', 'canonical tenant accompanies the command';
    if ($type eq 'insert' || $type eq 'upsert') {
        is_deeply $compiled->{command}->assignments,
            {name => 'item', quantity => 2, account_id => 42, tenant_id => 'tenant-a'}, 'trusted fills materialize in actual command';
        is_deeply $compiled->{command}->metadata->{foreign_key_guards},
            [{field => 'account_id', relation => 'accounts', target_field => 'id', tenant_field => 'tenant_id'}],
            'structural foreign-key guard preserved';
        is $compiled->{command}->foreign_key_guards->[0]{value}, 42, 'native guard binds the actual reference';
    } else {
        ok defined($compiled->{command}->predicate), 'target predicate retained';
    }
}
refuses('duplicate_assignment_identifier',sub {compile(operation()->insert([[{'$atom'=>'name'},'one'],['name','two']]))},'mixed assignment identifiers refuse');
refuses('duplicate_filter_identifier',sub {compile(operation()->update({name=>'x'})->filters([[{'$atom'=>'id'},1],['id',2]]))},'mixed filter identifiers refuse');
refuses('duplicate_returning_identifier',sub {compile(operation()->update({name=>'x'})->filter(['id',1])->returning([{'$atom'=>'id'},'id']))},'mixed returning identifiers refuse');
refuses('undeclared_write_identifier',sub {compile(operation()->update({name=>'x'})->filter(['secret',1]))},'read-unknown field cannot target a write');
refuses('undeclared_write_identifier',sub {compile(operation()->update({name=>'x'})->filter(['id',1])->returning(['secret']))},'undeclared returning field refuses');
refuses('expected_cardinality_policy_violation',sub {compile(operation()->update({name=>'x'})->filter(['id',1])->expected_cardinality('many'))},'caller cannot widen exact domain policy');
refuses('tenant_mismatch',sub {compile(operation()->insert({name=>'x',tenant_id=>'tenant-b'}))},'payload cannot replace trusted tenant');
refuses('foreign_key_source_mismatch',sub {compile(operation()->insert({name=>'x',account_id=>7}))},'payload cannot replace trusted context-bound field');
isa_ok compile(operation()->upsert({name=>'x'})->conflict_target([qw(tenant_id name)]))->{command}, 'Selecto::Write::Command', 'upsert with context-bound FK compiles cleanly';
refuses('query_enforcement_unsupported_operation',sub {compile(operation(context_fk => 0)->upsert({name=>'x',account_id=>42})->conflict_target([qw(tenant_id name)])->filter(['quantity',2]))},'upsert refuses a filter its conflict branch cannot enforce');
refuses('invalid_predicate',sub {compile(operation()->update({name=>'x'})->filter(['id','in',[]]))},'empty IN refuses before any adapter exists');
my $missing=refuses('missing_required_write_fields',sub {Selecto::Write::Operation->new(domain(context_fk => 0))->insert({})->compile},'required authored field has precise priority even without tenant');
is_deeply $missing->details->{fields}, ['name'], 'required field diagnostic identifies authored omission';
my $range=compile(operation()->update({quantity=>3})->filters([['id','gte',1],['id','lte',7]]));
isa_ok $range->{command}, 'Selecto::Write::Command', 'repeated same-spelling range filters remain valid';
my $pairs=compile(operation()->insert([[{'$atom'=>'name'},'pair'],['quantity',4]]));
is $pairs->{command}->assignments->{name}, 'pair', 'single atom marker lowers to a native identifier';

my $raw=domain();my$attrs={name=>'initial'};
my $sealed=Selecto::Write::Operation->new($raw)->insert($attrs)->with_tenant({tenant_id=>'tenant-a'});
$raw->{source}{source_table}='other';$attrs->{name}='changed';
my $first=compile($sealed);$first->{context}{account_id}=7;
is compile($sealed)->{command}->assignments->{name},'initial','builder owns independent authored input';
is compile($sealed)->{context}{account_id},42,'compiled context copies are independent';
my $normalized=Selecto::Write::Operation->new({schema_version=>'1',domain=>domain(),query=>{},projection=>{}})
    ->insert({name=>'normalized'})->with_tenant({tenant_id=>'tenant-a'});
is compile($normalized)->{command}->relation,'items','normalized domain wrapper uses its canonical domain';
eval {Selecto::Write::Operation->new({schema_version=>'1',domain=>domain(),query=>{},projection=>{},unused=>sub{}})};
isa_ok $@,'Selecto::Error','complete wrapper is admitted before canonical extraction';

my $guarded_domain=domain();
$guarded_domain->{required_filters}=[['gte','quantity',2], ['not_in','name',['blocked','hidden']]];
my $guarded=Selecto::Write::Operation->new($guarded_domain)->with_tenant({tenant_id=>'tenant-a'});
my $guarded_insert=compile($guarded->insert({name=>'allowed',quantity=>2}));
ok defined($guarded_insert->{command}->scope_predicate),'domain query guard is retained on the actual native command';
for my $candidate ({name=>'blocked',quantity=>2}, {name=>'allowed',quantity=>1}) {
    my $deferred_guard = compile($guarded->insert($candidate));
    ok defined($deferred_guard->{command}->scope_predicate), 'an undecided candidate keeps its guard for the storage check';
    is $deferred_guard->{command}->metadata->{field_types}{name}, 'string', 'with its declared field types';
}
refuses('query_rule_not_evaluable',sub {compile($guarded->insert({name=>'allowed'}))},'missing candidate fields cannot silently bypass query guard');
{
    my $gd = domain(context_fk => 0);
    $gd->{required_filters} = [['gte','quantity',2], ['not_in','name',['blocked','hidden']]];
    my $upsert = compile(Selecto::Write::Operation->new($gd)->with_tenant({tenant_id=>'tenant-a'})->upsert({name=>'allowed',quantity=>2,account_id=>42})->conflict_target([qw(tenant_id name)]));
    isa_ok $upsert->{command}, 'Selecto::Write::Command', 'upsert under required_filters, which the engine asks of the stored row';
}
my $null_domain=domain();$null_domain->{required_filters}=[['is_null','quantity']];
isa_ok compile(Selecto::Write::Operation->new($null_domain)->with_tenant({tenant_id=>'tenant-a'})->insert({name=>'null',quantity=>undef}))->{command},'Selecto::Write::Command','null query guard admits an explicit SQL NULL';
my $range_domain=domain();$range_domain->{required_filters}=[['gte','quantity',2],['lte','quantity',4]];
isa_ok compile(Selecto::Write::Operation->new($range_domain)->with_tenant({tenant_id=>'tenant-a'})->insert({name=>'range',quantity=>3}))->{command},'Selecto::Write::Command','range query guard lowers both bounds';
my $unknown_domain=domain();$unknown_domain->{required_filters}=[['eq','account.secret',1]];
refuses('invalid_domain',sub {compile(Selecto::Write::Operation->new($unknown_domain)->with_tenant({tenant_id=>'tenant-a'})->insert({name=>'x'}))},'undeclared association in required_filters refuses at load boundary');
my $deferred=$guarded->insert({name=>'blocked',quantity=>2})->compile(context=>{account_id=>42},storage_backend=>'sqlite');
ok defined($deferred->{command}->scope_predicate),'SQLite candidate guard survives deferred physical admission';
is_deeply $deferred->{command}->metadata->{required_capabilities},['insert','typed_insert_admission'],'SQLite insert announces actual typed admission requirement';
my $ordinary=operation()->insert({name=>'ordinary',quantity=>1})->filter(['quantity',2]);
isa_ok compile($ordinary)->{command},'Selecto::Write::Command','ordinary insert filter retains adapter-neutral highest semantics';
ok defined($ordinary->compile(context=>{account_id=>42},storage_backend=>'sqlite')->{command}->predicate),'SQLite insert explicitly retains authored candidate filters';

my $literal_domain=domain();$literal_domain->{required_filters}=[['eq','name','not_null']];
my $literal_op=Selecto::Write::Operation->new($literal_domain)->with_tenant({tenant_id=>'tenant-a'});
isa_ok compile($literal_op->insert({name=>'not_null'}))->{command},'Selecto::Write::Command','literal null-operator spelling remains an equality value';
ok defined(compile($literal_op->insert({name=>'other'}))->{command}->scope_predicate),
    'literal not_null stays an equality value for the deferred storage check';

my $collision_domain=domain();
push @{$collision_domain->{source}{field_order}},'is_null';
$collision_domain->{source}{columns}{is_null}={type=>'string', write=>['insert']};
$collision_domain->{required_filters}=[['eq','is_null','sentinel']];
isa_ok compile(Selecto::Write::Operation->new($collision_domain)->with_tenant({tenant_id=>'tenant-a'})->insert({name=>'collision',is_null=>'sentinel'}))->{command},'Selecto::Write::Command','declared field named is_null remains a field in a v3 eq filter';

done_testing;
