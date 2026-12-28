use 5.034;
use strict;
use warnings;
use utf8;
use Test::More;
use JSON::PP ();
use Selecto::API ();
use Selecto::Domain ();

# Column descriptions: plain text for people choosing or reading a field,
# validated with the domain and published by the API for public fields only.

sub contract {
    my (%column) = @_;
    return {
        schema_version => 3,
        name           => 'Orders',
        domain_version => '1',
        source         => {
            source_table => 'orders',
            rows         => 'shared',
            primary_key  => 'id',
            field_order  => [qw(id total secret customer_id)],
            columns      => {
                id => { type => 'integer' },
                total => {
                    type        => 'decimal',
                    label       => 'Total',
                    description => "What the customer pays.\nTaxes included.",
                    unit        => { kind => 'currency', code => 'USD' },
                    %column,
                },
                secret => {
                    type        => 'string',
                    hidden      => JSON::PP::true,
                    description => 'Never shown.',
                },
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
                field_order  => [qw(id name)],
                columns      => {
                    id   => { type => 'integer' },
                    name => { type => 'string', description => 'The trading name.' },
                },
            },
        },
        annotations => {
            explorer => {
                components => {
                    filter_choices => {
                        total => {
                            label       => 'Size',
                            description => 'Order size bands.',
                            choices     => [ { value => '1', label => 'Small' } ],
                        },
                    },
                },
            },
        },
    };
}

my $domain = Selecto::Domain->parse( contract(), strict => 1 );
is $domain->field_description('total'), "What the customer pays.\nTaxes included.", 'a root column';
is $domain->field_description('customer.name'), 'The trading name.', 'an associated schema\'s column';
is $domain->field_description('id'), undef, 'none without one';
is $domain->components->{filter_choices}{total}{description}, 'Order size bands.', 'a filter choice';

for my $bad ( [ undef, 'undefined' ], [ '', 'empty' ], [ [1], 'a reference' ], [ 5, 'a number' ], [ 'x' x 65537, 'too long' ] ) {
    my ( $value, $name ) = @$bad;
    ok !eval { Selecto::Domain->parse( contract( description => $value ), strict => 1 ); 1 },
        "a column description that is $name is refused";
}
ok eval { Selecto::Domain->parse( contract( description => 'x' x 1000 ), strict => 1 ); 1 }, '1000 characters are allowed';
ok eval { Selecto::Domain->parse( contract( description => "\x{1F600}" x 1000 ), strict => 1 ); 1 },
    '1000 unicode code points are allowed';

my $fields  = Selecto::API->new( domain => $domain )->openapi_document->{'x-selecto'}{fields};
my %by_path = map { $_->{path} => $_ } @$fields;
is_deeply $by_path{total}, {
    path        => 'total',
    type        => 'decimal',
    label       => 'Total',
    description => "What the customer pays.\nTaxes included.",
    unit        => { kind => 'currency', code => 'USD' },
}, 'the API publishes a field\'s label, description and unit';
is_deeply $by_path{'customer.name'}, { path => 'customer.name', type => 'string', description => 'The trading name.' },
    'and associated fields';
is_deeply $by_path{id}, { path => 'id', type => 'integer' }, 'a field without them is listed plainly';
ok !$by_path{secret}, 'hidden fields are not listed';

my $hidden = contract();
$hidden->{source}{columns}{total}{hidden} = JSON::PP::true;
my $hidden_fields = Selecto::API->new( domain => Selecto::Domain->parse( $hidden, strict => 1 ) )
    ->openapi_document->{'x-selecto'}{fields};
ok !( grep { $_->{path} eq 'total' } @$hidden_fields ), 'nor newly hidden ones';

done_testing;
