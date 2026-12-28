use 5.034;
use strict;
use warnings;
use Test::More;
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Domain::DSL ();
use Selecto::Domain::Overlay ();
use Selecto::Domain::Registry ();

# Every supported way of obtaining a domain keeps its canonical writes
# contract, so the engine governs registry, overlay, and derived domains
# exactly as it governs a parsed one.

sub code_of {
    my ($code) = @_;
    return eval { $code->(); 'ok' } // do {
        my $error = $@;
        blessed($error) && $error->isa('Selecto::Error') ? $error->code : die $error;
    };
}

my $contract = {
    schema_version => 3,
    name => 'Orders',
    source => {
        source_table => 'orders',
        primary_key => 'id',
        rows => { tenant => 'site_id' },
        field_order => [qw(id site_id title)],
        columns => {
            id => {
                type => 'integer',
            },
            site_id => {
                type => 'integer',
            },
            title => {
                type => 'string',
                write => ['update'],
            },
        },
    },
    writes => {
        update => {},
    },
};
my $adapter = Selecto->adapter(postgresql => (dbh => bless {}, 'Offline::Handle'));
my $update = Selecto::Write::Command->new(
    operation => 'update', relation => 'orders', assignments => {title => 'x'},
    predicate => Selecto::Expression->eq('id', 1),
);
my $governed = sub {
    my ($domain) = @_;
    my $engine = Selecto::Engine->new(domain => $domain, adapter => $adapter, scope => {tenant => 7});
    return $engine->preview_write($update)->{sql};
};

my $parsed = Selecto::Domain->parse($contract);
like($governed->($parsed), qr/(?<![\w"\$])site_id = \$\d/, 'a parsed domain enforces its write contract');

my $registry = Selecto::Domain::Registry->new(name => 'test');
$registry->register(orders => $contract);
my $resolved = $registry->resolve('orders');
is_deeply($resolved->writes, $parsed->writes, 'a registry keeps the writes section');
is_deeply($resolved->write_tenant_scope, $parsed->write_tenant_scope, 'a registry keeps the tenant scope');
like($governed->($resolved), qr/(?<![\w"\$])site_id = \$\d/, 'a registry domain enforces its write contract');

my $without_scope = {
    %$contract,
    source => { %{$contract->{source}}, rows => 'shared' },
};
eval {
    Selecto::Domain::Overlay->compose(
        Selecto::Domain->parse($without_scope),
        Selecto::Domain::DSL->define(sub { $_[0]->rows({tenant => 'site_id'}) }),
    );
};
like($@, qr/shared|overlay/, 'Domain v3 refuses an overlay changing source.rows from shared');

my $composed = Selecto::Domain::Overlay->compose(
    $parsed,
    Selecto::Domain::DSL->define(sub { $_[0]->description('overlaid orders') }),
);
is($composed->write_tenant_scope->{field}, 'site_id', 'an overlay preserves the tenant scope');
like($governed->($composed), qr/(?<![\w"\$])site_id = \$\d/, 'an overlay-composed domain enforces it');
is_deeply($composed->writes->{fields}, $parsed->writes->{fields}, 'an overlay keeps existing write grants');

my $derived = $parsed->with_required_predicate(Selecto::Expression->eq('site_id', 7));
is_deeply($derived->write_tenant_scope, $parsed->write_tenant_scope, 'derived domains keep the tenant scope');
like($governed->($derived), qr/(?<![\w"\$])site_id = \$\d/, 'derived domains enforce the write contract');

my $legacy = Selecto::Domain->new(
    name => 'Orders',
    rows => 'shared',
    table => 'orders',
    fields => {id => 'integer', site_id => 'integer', title => 'string'},
);
my $legacy_registry = Selecto::Domain::Registry->new(name => 'legacy');
$legacy_registry->register(orders => $legacy);
is(code_of(sub { $governed->($legacy_registry->resolve('orders')) }), 'write_policy_missing',
    'a registered domain without a canonical contract has no write policy and is denied');

done_testing;
