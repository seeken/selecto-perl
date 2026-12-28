use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use Selecto;
use Selecto::Domain::DSL;

sub base_contract {
    return {
        schema_version => 3,
        domain_version => '1.0.0',
        name           => 'Orders',
        source         => {
            source_table => 'orders',
            rows         => 'shared',
            primary_key  => 'id',
            columns      => {
                id             => { type => 'integer' },
                status         => { type => 'string' },
                total          => { type => 'decimal' },
                owner_id       => { type => 'integer' },
                internal_notes => { type => 'string', hidden => JSON::PP::true },
                audit_secret   => { type => 'string' },
            },
            associations => {
                owner => {
                    to          => 'people',
                    on          => { owner_id => 'id' },
                    cardinality => 'one',
                    join        => 'left',
                },
            },
        },
        schemas => {
            people => {
                source_table => 'people',
                rows         => 'shared',
                primary_key  => 'id',
                columns      => {
                    id    => { type => 'integer' },
                    email => { type => 'string' },
                    phone => { type => 'string' },
                },
            },
        },
        filters => {
            status => { field => 'status', label => 'Status' },
        },
        capabilities => {
            export => { operations => ['read'] },
        },
        hidden_paths => ['owner.phone'],
        annotations  => { custom => { base => JSON::PP::true } },
    };
}

my $overlay_one = Selecto::Domain::DSL->define( sub {
    my ($dsl) = @_;
    $dsl
        ->source_column( total => { label => 'Total' } )
        ->source_column( audit_secret => { hidden => JSON::PP::true } )
        ->filter( status => { field => 'status', label => 'Order Status' } )
        ->query_segment( open => { filters => [ [ 'eq', 'status', 'open' ] ] } )
        ->query_view( open_orders => { segments => ['open'] } )
        ->explorer_component( query_params => JSON::PP::true )
        ->annotation( extra => { added => JSON::PP::true } );
} );

my $overlay_two = Selecto::Domain::DSL->new
    ->source_column( total => { format => 'currency' } )
    ->default_selected(qw(id status))
    ->hidden_paths( 'owner.phone', 'owner.email' );

my $base = base_contract();
my ( $domain, $diagnostics ) = Selecto::Domain->compose( $base, $overlay_one, $overlay_two );
isa_ok( $domain, 'Selecto::Domain', 'composition returns a validated domain' );
my $doc = $domain->as_document;
is_deeply(
    $doc->{source}{columns}{total},
    { type => 'decimal', label => 'Total', format => 'currency' },
    'ordered overlays deep-merge nested source column metadata',
);
ok( !$domain->field_is_public('internal_notes'), 'base hidden column stays hidden' );
ok( !$domain->field_is_public('owner.phone'),    'base hidden_path stays hidden' );
ok( !$domain->field_is_public('owner.email'),    'overlay hidden_path is hidden' );
ok( !$domain->field_is_public('audit_secret'),   'overlay hidden column is hidden' );
is_deeply( $doc->{default_selected}, [qw(id status)], 'overlay sets default_selected' );
is( $doc->{filters}{status}{field}, 'status',       'filter field preserved' );
is( $doc->{filters}{status}{label}, 'Order Status', 'filter override applied' );
is_deeply(
    $doc->{query_library}{views}{open_orders},
    { segments => ['open'] },
    'query-library DSL builds named definitions',
);
ok( $domain->components->{query_params}, 'explorer component survives composition' );
is( $diagnostics->{overlay_count}, 2, 'diagnostics report the applied overlay count' );
is_deeply( base_contract(), $base, 'composition does not mutate the authored base contract' );

my $simple = Selecto::Domain->new(
    name   => 'People',
    rows   => 'shared',
    table  => 'people',
    fields => { id => 'integer', team_id => 'integer' },
    associations => {
        team => {
            table       => 'teams',
            rows        => 'shared',
            fields      => { id => 'integer', name => 'string', region_id => 'integer' },
            owner_key   => 'team_id',
            related_key => 'id',
            associations => {
                region => {
                    table       => 'regions',
                    rows        => 'shared',
                    fields      => { id => 'integer', name => 'string' },
                    owner_key   => 'region_id',
                    related_key => 'id',
                },
            },
        },
    },
);
my $simple_composed = $simple->compose(
    Selecto::Domain::DSL->define( sub {
        $_[0]->source_column( id => { label => 'Person ID' } );
    } ),
);
is( $simple_composed->as_document->{source}{columns}{id}{label}, 'Person ID',
    'constructor domains compose cleanly' );
is( $simple_composed->resolve('team.name')->{type}, 'string',
    'constructor-domain associations survive composition' );
is( $simple_composed->resolve('team.region.name')->{type}, 'string',
    'nested constructor-domain relationships survive composition' );

my ( $merged_contract, $merged_diagnostics ) = Selecto::Domain::Overlay->merge_contracts(
    base_contract(),
    { default_selected => ['id'] },
);
is_deeply( $merged_contract->{default_selected}, ['id'], 'contract-only composition is available' );
is( $merged_diagnostics->{overlay_count}, 1, 'contract-only composition returns diagnostics' );

my $error;
eval { Selecto::Domain->compose( base_contract(), 'not-an-overlay' ); 1 } or $error = $@;
isa_ok( $error, 'Selecto::Error', 'invalid overlay shape is typed' );

eval { Selecto::Domain->compose( base_contract(), { writes => [] } ); 1 } or $error = $@;
isa_ok( $error, 'Selecto::Error', 'malformed overlay section is refused' );

eval {
    Selecto::Domain->compose( base_contract(), {
        source => { columns => { internal_notes => { hidden => undef } } },
    } );
    1;
} or $error = $@;
isa_ok( $error, 'Selecto::Error', 'overlay cannot weaken base hidden column' );
is( $error->code, 'overlay_changes_base', 'refuses weakening with overlay_changes_base' );

eval {
    Selecto::Domain->compose( base_contract(), {
        query_library => { views => { missing => { segments => ['undeclared'] } } },
    } );
    1;
} or $error = $@;
isa_ok( $error, 'Selecto::Error', 'composition refuses unresolved named query definitions' );

done_testing;
