use strict;
use warnings;
use Test::More;
use JSON::PP ();
use Selecto::Domain;
use Selecto::Domain::DSL;
use Selecto::Expression;

# 1. Parse canonical Domain v3 document (inline `to`, owned child, shared table, hidden col, annotations)
my $v3_doc = {
    schema_version => 3,
    name => 'orders',
    label => 'Orders',
    source => {
        source_table => 'sales.orders',
        primary_key => 'id',
        rows => { tenant => 'tenant_id' },
        columns => {
            id => {
                type => 'bigint',
            },
            tenant_id => {
                type => 'bigint',
            },
            customer_id => {
                type => 'bigint',
                write => [ 'insert', 'update' ],
                required => JSON::PP::true,
            },
            status => {
                type => 'string',
                write => [ 'insert', 'update' ],
                transitions => { open => ['closed'] },
                rules => [ { one_of => [ 'open', 'closed' ] } ],
            },
            margin => {
                type => 'decimal',
                hidden => JSON::PP::true,
            },
        },
        associations => {
            customer => {
                on          => { customer_id => 'id' },
                cardinality => 'one',
                join        => 'left',
                to          => {
                    source_table => 'customers',
                    primary_key  => 'id',
                    rows         => { tenant => 'tenant_id' },
                    columns      => {
                        id        => { type => 'bigint' },
                        tenant_id => { type => 'bigint' },
                        name      => { type => 'string' },
                    },
                },
            },
            lines => {
                to => {
                    source_table => 'order_lines',
                    primary_key  => 'id',
                    rows         => 'owned',
                    columns      => {
                        id         => { type => 'bigint' },
                        order_id   => { type => 'bigint' },
                        product_id => { type => 'bigint', write => ['insert'], required => JSON::PP::true },
                        quantity   => { type => 'integer', write => [ 'insert', 'update' ] },
                    },
                    associations => {
                        product => {
                            on          => { product_id => 'id' },
                            cardinality => 'one',
                            join        => 'left',
                            to          => {
                                source_table => 'products',
                                primary_key  => 'id',
                                rows         => 'shared',
                                columns      => {
                                    id   => { type => 'bigint' },
                                    name => { type => 'string' },
                                },
                            },
                        },
                    },
                },
                on => { id => 'order_id' },
                join => 'left',
                cardinality => 'many',
                owned => JSON::PP::true,
                write => [ 'insert', 'update' ],
            },
        },
    },
    default_selected => [ 'id', 'status', 'customer.name' ],
    writes => {
        insert => {},
        update => {},
    },
    actions => {
        close_order => {
            targets => { max => 1 },
            if      => [ [ 'eq', 'status', 'open' ] ],
            inputs  => {
                note => { type => 'string', rules => [ { nonblank => JSON::PP::true } ] },
            },
            update => { status => 'closed' },
        },
    },
    annotations => {
        explorer => {
            components => { query_params => JSON::PP::true },
        },
        custom_tool => { note => 'preserved, excluded from fingerprint' },
    },
};

my $domain = Selecto::Domain->parse($v3_doc);
isa_ok( $domain, 'Selecto::Domain' );
is( $domain->schema_version, 3, 'schema_version is 3' );
is_deeply( $domain->schema_diagnostics, [], 'no deprecation diagnostics' );
is( $domain->name, 'orders', 'domain name' );
is( $domain->table, 'sales.orders', 'dotted schema.table accepted' );
is( $domain->tenant_field, 'tenant_id', 'tenant_field derived from rows.tenant' );
is( $domain->tenant_required, 0, 'tenant_required defaults off (enforced via tenant_field)' );
is_deeply( $domain->scopes, { tenant => 'tenant_id' }, 'scopes hash' );
is( $domain->all_tenants, 0, 'not all_tenants' );
is( $domain->is_shared, 0, 'not shared' );
ok( !$domain->field_is_public('margin'), 'hidden column is not public' );
ok( $domain->field_is_public('status'), 'normal column is public' );
ok( $domain->field_is_public('customer.name'), 'inline to association field resolves and is public' );
is( $domain->resolve('lines.product.name')->{type}, 'string', 'nested inline association resolves' );
is( $domain->annotations->{custom_tool}{note}, 'preserved, excluded from fingerprint', 'annotations preserved' );
is( $domain->as_document->{annotations}{custom_tool}{note}, 'preserved, excluded from fingerprint', 'as_document keeps annotations' );

# Fingerprint excludes annotations
my $v3_no_ann = { %$v3_doc };
delete $v3_no_ann->{annotations};
my $d2 = Selecto::Domain->parse($v3_no_ann);
is( $domain->fingerprint, $d2->fingerprint, 'fingerprint excludes annotations' );
like( $domain->fingerprint, qr/\A[0-9a-f]{64}\z/, 'fingerprint is 64 lowercase hex chars' );

# Rules lowered from column & action inputs
ok( $domain->rules, 'rules lowered into Selecto::DataRules' );
ok( exists $domain->rules->{bindings}{'status.one_of'}, 'column rule lowered' );
ok( exists $domain->rules->{bindings}{'close_order.note.nonblank'}, 'action input rule lowered' );

# 2. Reject v1 and v2 documents cleanly (no legacy compatibility!)
eval {
    Selecto::Domain->parse({
        schema_version => 1,
        name           => 'old',
        source         => {
            source_table => 'old',
            primary_key  => 'id',
            fields       => ['id'],
            columns      => { id => { type => 'integer' } },
        },
    });
};
ok( $@, 'v1 document refused' );

eval {
    Selecto::Domain->parse({
        schema_version => 2,
        name           => 'old2',
        source         => {
            source_table => 'old2',
            primary_key  => 'id',
            fields       => ['id'],
            columns      => { id => { type => 'integer' } },
        },
    });
};
ok( $@, 'v2 document refused' );

# 3. Reject unknown keys & unknown extensions
eval {
    Selecto::Domain->parse({ %$v3_doc, unknown_extra_key => 1 });
};
my $err = $@;
ok( $err && $err->code eq 'unknown_domain_key', 'unknown top-level key throws unknown_domain_key' );

eval {
    Selecto::Domain->parse({ %$v3_doc, extensions => { mystery_ext => {} } });
};
$err = $@;
ok( $err && $err->code eq 'unsupported_feature', 'unknown extension throws unsupported_feature' );

# 4. Domain->new requires explicit `rows` ("Silence is a question")
eval {
    Selecto::Domain->new(
        name   => 'items',
        table  => 'items',
        fields => { id => 'bigint', name => 'string' },
    );
};
$err = $@;
ok( $err && $err->code eq 'invalid_domain' && $err->details->{reason} eq 'rows_missing',
    'Domain->new refuses missing rows' );

my $shared = Selecto::Domain->new(
    name   => 'countries',
    table  => 'countries',
    rows   => 'shared',
    fields => { code => 'string', name => 'string' },
    primary_key => 'code',
);
is( $shared->is_shared, 1, 'Domain->new shared works' );
is( $shared->tenant_required, 0, 'shared domain does not require tenant' );

# 5. Overlay compose & check
my ( $composed, $diag ) = $domain->compose(
    Selecto::Domain::DSL->define(sub {
        my ($d) = @_;
        $d->label('Sales Orders')
          ->required_filters( [ 'ne', 'status', 'cancelled' ] );
    })
);
is( $composed->label, 'Sales Orders', 'overlay updates label' );
ok( $composed->required_predicate, 'overlay adds required_filters' );

my $check = Selecto::Domain->check( $v3_doc, check_explorer => 1 );
ok( $check->{valid}, 'Selecto::Domain->check passes valid v3 + explorer' );
is( $check->{fingerprint}, $domain->fingerprint, 'check fingerprint matches loaded domain' );

# 6. Expression v3 AST support (not_in, date_shortcut, context, this, leading _)
my $e1 = Selecto::Expression->from_filter_ast( [ 'not_in', '_code', [ 'a', 'b' ] ] );
is( $e1->kind, 'not_in', 'from_filter_ast parses not_in with leading _' );

my $e2 = Selecto::Expression->from_filter_ast( [ 'date_shortcut', 'created_at', 'last_30_days' ] );
is( $e2->kind, 'date_shortcut', 'from_filter_ast parses date_shortcut' );

my $e3 = Selecto::Expression->from_filter_ast( [ 'eq', 'owner_id', [ 'context', 'actor_id' ] ] );
is( $e3->arguments->[1]->kind, 'context', 'from_filter_ast parses context ref' );

my $e4 = Selecto::Expression->from_filter_ast( [ 'gte', 'valid_from', [ 'this', 'ordered_on' ] ] );
is( $e4->arguments->[1]->kind, 'this', 'from_filter_ast parses this ref' );

subtest 'column descriptions and action eligibility' => sub {
    my $doc = {
        schema_version => 3,
        name => 'jobs',
        source => {
            source_table => 'jobs', primary_key => 'id', rows => 'shared',
            columns => {
                id => { type => 'integer' },
                eligible => { type => 'boolean' },
                name => { type => 'string', description => "Job\nname" },
            },
        },
        actions => {
            dispatch => {
                form => { offer_if => 'eligible' },
                targets => { min => 1, max => 1 },
                update => { name => 'dispatched' },
            },
        },
    };
    ok( Selecto::Domain->parse($doc), 'boolean condition and multiline description load' );
    for my $description ( " \n\x{2003}", "a\tb", "a\rb", "\x7f" ) {
        local $doc->{source}{columns}{name}{description} = $description;
        my $result = Selecto::Domain->check($doc);
        is $result->{errors}[0]{code}, 'invalid_domain', 'refuse blank text or disallowed controls';
        is $result->{errors}[0]{pointer}, '/source/columns/name/description', 'point to the description';
        ok !eval { Selecto::Domain->parse($doc); 1 }, 'loader refuses the same description';
    }
    $doc->{actions}{dispatch}{form}{offer_if} = 'name';
    my $result = Selecto::Domain->check($doc);
    is $result->{errors}[0]{pointer}, '/actions/dispatch/form/offer_if', 'identify the non-boolean condition';
    ok !eval { Selecto::Domain->parse($doc); 1 }, 'text cannot determine action eligibility';
};

subtest 'Explorer checks record editors separately from loading' => sub {
    my $settings = {
        editors => { order => { fields => ['status'], actions => ['close_order'] } },
        detail_actions => { edit => {
            name => 'Edit', type => 'record_editor', required_fields => ['id'],
            payload => { editor => 'order', title => 'Order {{ id }}' },
        } },
    };
    my $doc = { %$v3_doc, annotations => {explorer => $settings} };
    my $detail = $settings->{detail_actions}{edit};
    my $check = sub { Selecto::Domain::V3::Check->check_explorer($doc) };
    is_deeply $check->(), [], 'editor action with requested target and title loads';
    my $refused = sub {
        my ($pointer) = @_;
        ok( Selecto::Domain->parse($doc), 'the domain remains usable without Explorer' );
        is $check->()->[0]{pointer}, "/annotations/explorer/$pointer", 'Explorer points to the invalid setting';
    };
    {
        local $settings->{editors}{order}{fields} = ['status', {field => 'status'}];
        $refused->('editors/order/fields/1');
    }
    {
        local $doc->{actions}{close_order} = {
            targets => {max => 5}, host => {command => 'orders.close', counts_as => 'update'},
            groups => {max => 2, inputs => {note => {type => 'string'}}},
        };
        $refused->('editors/order/actions/0');
    }
    {
        local $detail->{required_fields} = ['status'];
        local $detail->{payload}{title} = 'Edit';
        $refused->('detail_actions/edit/required_fields');
    }
    {
        local $detail->{payload}{url_template} = '/orders';
        $refused->('detail_actions/edit/payload/url_template');
    }
    for my $title ('Order {{status}}', 'Order {{id}') {
        local $detail->{payload}{title} = $title;
        $refused->('detail_actions/edit/payload/title');
    }
    is_deeply $check->(), [], 'restored editor remains valid';
};

done_testing;
