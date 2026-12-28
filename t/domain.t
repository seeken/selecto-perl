use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use Scalar::Util qw(blessed);
use Storable qw(dclone);
use Selecto::Expression ();
use lib 't/lib';
use TestSelecto;

my $error;
eval {
    Selecto::Domain->parse(JSON::PP->new->encode({
        schema_version => 3,
        name           => 'People',
        source         => {
            source_table => 'people',
            primary_key  => 'id',
            rows         => 'shared',
            columns      => { id => { type => 'integer' } },
        },
        untrusted_never_intern => JSON::PP::true,
    }), strict => 1);
};
$error = $@;
ok(blessed($error) && $error->isa('Selecto::Error'), 'unknown key produces a stable error');
is($error->code, 'unknown_domain_key', 'unknown key fails closed');
is($error->details->{pointer}, '/untrusted_never_intern', 'error identifies rejected pointer');

my $domain = TestSelecto::orders_domain();
is($domain->resolve('id')->{type}, 'integer', 'resolves a root field');
is($domain->resolve('person.name')->{type}, 'string', 'resolves a joined field');
like($domain->fingerprint, qr/\A[0-9a-f]{64}\z/, 'domain is fingerprinted (64-hex RFC 8785)');

my $scoped = $domain->with_required_predicate(
    Selecto::Expression->in('person_id', [7, 11]),
);
is($domain->required_predicate, undef, 'scoping a domain does not mutate the shared domain');
isa_ok($scoped->required_predicate, 'Selecto::Expression');
isnt($scoped->fingerprint, $domain->fingerprint,
    'the mandatory visibility predicate participates in the scoped fingerprint');
is_deeply($scoped->contract, $domain->contract,
    'a scoped domain retains its canonical contract metadata');

my $tenant_domain = Selecto::Domain->new(
    name   => 'Role-scoped_orders',
    label  => 'Role-scoped orders',
    table  => 'orders',
    rows   => { tenant => 'shipper_id' },
    fields => { id => 'integer', shipper_id => 'integer', customer_id => 'integer' },
);
my $customer_tenant = $tenant_domain->with_tenant_field('customer_id');
is($tenant_domain->tenant_field, 'shipper_id',
    'deriving a tenant field does not mutate the shared domain');
is($customer_tenant->tenant_field, 'customer_id',
    'a trusted host can derive a role-specific tenant boundary');
isnt($customer_tenant->fingerprint, $tenant_domain->fingerprint,
    'the role-specific tenant boundary participates in the fingerprint');
is_deeply($customer_tenant->contract, $tenant_domain->contract,
    'a runtime tenant boundary retains canonical contract metadata');
eval { $tenant_domain->with_tenant_field('missing') };
like("$@", qr/tenant field must be a source field/,
    'a runtime tenant boundary must name a root source field');

my $case_domain = Selecto::Domain->parse({
    schema_version => 3,
    name           => 'Case_normalization',
    label          => 'Case normalization',
    source         => {
        source_table => 'case_values',
        rows         => 'shared',
        primary_key  => 'id',
        field_order  => [qw(id upper_code lower_code)],
        columns      => {
            id         => { type => 'integer' },
            upper_code => { type => 'string', text_case => 'uppercase' },
            lower_code => { type => 'string', text_case => 'lowercase' },
        },
    },
}, strict => 1);
is $case_domain->normalize_field_value('upper_code', 'co'), 'CO',
    'uppercase field metadata canonicalizes a scalar value';
is $case_domain->normalize_field_value('lower_code', 'US'), 'us',
    'lowercase field metadata canonicalizes a scalar value';

my $canonical_doc = {
    schema_version => 3,
    domain_version => '1.0.0',
    name           => 'Orders',
    source         => {
        source_table => 'orders',
        rows         => 'shared',
        primary_key  => 'id',
        field_order  => [ 'id', 'person_id' ],
        columns      => {
            id        => { type => 'integer' },
            person_id => { type => 'integer' },
        },
        associations => {
            person => {
                to          => 'people',
                on          => { person_id => 'id' },
                join        => 'inner',
                cardinality => 'one',
            },
        },
    },
    schemas => {
        people => {
            source_table => 'people',
            rows         => 'shared',
            primary_key  => 'id',
            field_order  => [ 'id', 'name' ],
            columns      => {
                id   => { type => 'integer' },
                name => { type => 'string' },
            },
        },
    },
    annotations => {
        explorer => {
            components => { query_params => JSON::PP::false },
        },
    },
};
my $canonical = Selecto::Domain->parse( JSON::PP->new->encode($canonical_doc), strict => 1 );
is($canonical->table, 'orders', 'canonical source table is parsed');
is($canonical->resolve('person.name')->{type}, 'string', 'canonical association fields resolve');
is($canonical->associations->{person}->join_type, 'inner', 'join metadata is applied');
is($canonical->associations->{person}->cardinality, 'one', 'cardinality one preserved');
is($canonical->components->{query_params}, 0, 'explorer component URL-state policy is retained');

my $deep = Selecto::Domain->parse({
    schema_version => 3,
    name           => 'Orders_with_regions',
    label          => 'Orders with regions',
    source         => {
        source_table => 'orders',
        rows         => 'shared',
        primary_key  => 'id',
        columns      => {
            id          => { type => 'integer' },
            customer_id => { type => 'integer' },
        },
        associations => {
            customer => {
                to          => 'customers',
                on          => { customer_id => 'id' },
                join        => 'left',
                cardinality => 'one',
            },
        },
    },
    schemas => {
        customers => {
            source_table => 'customers',
            rows         => 'shared',
            primary_key  => 'id',
            columns      => {
                id        => { type => 'integer' },
                region_id => { type => 'integer' },
                name      => { type => 'string' },
            },
            associations => {
                region => {
                    to          => 'regions',
                    on          => { region_id => 'id' },
                    join        => 'inner',
                    cardinality => 'one',
                },
            },
        },
        regions => {
            source_table => 'regions',
            rows         => 'shared',
            primary_key  => 'id',
            columns      => {
                id   => { type => 'integer' },
                name => { type => 'string' },
            },
        },
    },
}, strict => 1);
is($deep->resolve('customer.region.name')->{type}, 'string',
    'canonical fields resolve through more than one relationship');
is_deeply(
    [ map { $_->name } @{ $deep->resolve('customer.region.name')->{associations} } ],
    [qw(customer region)],
    'deep resolution retains the exact relationship lineage',
);
is($deep->resolve_association('customer.region')->{association}->join_type, 'inner',
    'nested association join type applies to the exact child association');

# Computed predicate & hidden column
my $pred_doc = dclone($canonical_doc);
delete $pred_doc->{source}{field_order};
$pred_doc->{source}{columns}{has_person} = {
    type     => 'boolean',
    computed => { kind => 'predicate', expression => [ 'exists', 'person' ] },
};
$pred_doc->{source}{columns}{is_ready} = {
    type     => 'boolean',
    hidden   => JSON::PP::true,
    computed => {
        kind       => 'predicate',
        expression => [ 'and', [ [ 'gt', 'id', 0 ], [ 'eq', 'has_person', JSON::PP::true ] ] ],
    },
};
my $predicate_computed = Selecto::Domain->parse($pred_doc, strict => 1);
is_deeply(
    $predicate_computed->field_metadata('is_ready')->{computed}{kind},
    'predicate',
    'canonical domains retain governed predicate computed fields',
);
ok !$predicate_computed->field_is_public('is_ready'),
    'SQL-computed eligibility fields may remain hidden from callers';

# Cyclic computed predicate fails closed
my $cyclic_doc = dclone($pred_doc);
$cyclic_doc->{source}{columns}{has_person}{computed} = {
    kind       => 'predicate',
    expression => [ 'eq', 'is_ready', JSON::PP::true ],
};
eval { Selecto::Domain->parse($cyclic_doc, strict => 1) };
$error = $@;
is($error->code, 'invalid_domain', 'computed predicate dependency cycles fail closed');

# Bad computed kind fails closed
my $bad_computed = dclone($pred_doc);
$bad_computed->{source}{columns}{has_person}{computed} = { kind => 'raw_sql', expression => '1=1' };
eval { Selecto::Domain->parse($bad_computed, strict => 1) };
$error = $@;
is($error->code, 'invalid_domain', 'arbitrary computed field kinds fail closed');

# Through association with bridge schema, where, and target_key_cast
my $through_doc = dclone($canonical_doc);
$through_doc->{schemas}{order_people} = {
    source_table => 'order_people',
    rows         => 'shared',
    primary_key  => 'id',
    columns      => {
        id        => { type => 'integer' },
        order_id  => { type => 'integer' },
        person_id => { type => 'integer' },
        type      => { type => 'string' },
    },
};
$through_doc->{schemas}{people}{columns}{userstatus} = { type => 'string' };
delete $through_doc->{schemas}{people}{field_order};
$through_doc->{source}{associations}{person} = {
    to          => 'people',
    cardinality => 'many',
    join        => 'left',
    where       => [ [ 'eq', 'userstatus', 'A' ] ],
    through     => {
        schema          => 'order_people',
        from            => { id => 'order_id' },
        to              => { person_id => 'id' },
        where           => [ [ 'eq', 'type', 'E' ] ],
        target_key_cast => 'string',
    },
};
my $through = Selecto::Domain->parse($through_doc, strict => 1);
is($through->associations->{person}->through->{table}, 'order_people',
    'canonical through association retains bridge table');
is($through->associations->{person}->through->{target_key_cast}, 'string',
    'canonical through association retains target_key_cast');
isnt($through->fingerprint, $canonical->fingerprint,
    'through metadata participates in the domain fingerprint');

# Association where cannot reference undeclared columns
my $bad_where = dclone($through_doc);
$bad_where->{source}{associations}{person}{where} = [ [ 'eq', 'password', 'secret' ] ];
eval { Selecto::Domain->parse($bad_where, strict => 1) };
$error = $@;
is($error->code, 'invalid_domain',
    'association predicates cannot reference fields outside the governed schema');

# Derived VALUES table
my $values_doc = dclone($canonical_doc);
delete $values_doc->{schemas}{people}{source_table};
delete $values_doc->{schemas}{people}{rows};
delete $values_doc->{schemas}{people}{field_order};
$values_doc->{schemas}{people}{values} = [
    { id => 1, name => 'Ada' },
    { id => 2, name => 'Grace' },
];
my $values_domain = Selecto::Domain->parse($values_doc, strict => 1);
is_deeply(
    $values_domain->associations->{person}->values,
    [ { id => 1, name => 'Ada' }, { id => 2, name => 'Grace' } ],
    'canonical values schemas retain their governed rows',
);

my $unicode_values_doc = dclone($values_doc);
$unicode_values_doc->{schemas}{people}{values} = [
    { id => 1, name => "Plateau d\x{2019}Essai" },
];
my $unicode_values_domain = Selecto::Domain->parse($unicode_values_doc, strict => 1);
like($unicode_values_domain->fingerprint, qr/\A[0-9a-f]{64}\z/,
    'Unicode values participate safely in the domain fingerprint');

# Cannot combine source_table and values
my $ambiguous_values = dclone($canonical_doc);
$ambiguous_values->{schemas}{people}{values} = [ { id => 1, name => 'Ada' } ];
eval { Selecto::Domain->parse($ambiguous_values, strict => 1) };
$error = $@;
is($error->code, 'invalid_domain',
    'a canonical schema cannot combine a table and inline values');

# Unknown field on resolve fails closed
eval { $canonical->resolve('person.secret') };
$error = $@;
is($error->code, 'unknown_field', 'fields outside the contract are rejected');

done_testing;
