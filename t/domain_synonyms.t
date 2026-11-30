use 5.034;
use strict;
use warnings;
use utf8;
use Test::More;
use Storable qw(dclone);
use Selecto::API ();
use Selecto::Domain ();

# Synonyms (certification profile domain_synonyms): other words for fields,
# root associations and the domain, validated so each word names one thing,
# resolved to public fields only, and published by the API.

my $base = {
    schema_version => 2,
    name           => 'Orders',
    domain_version => '1',
    synonyms       => [ 'Sales', 'Purchases' ],
    source         => {
        source_table  => 'orders',
        primary_key   => 'id',
        redact_fields => [],
        columns       => {
            id    => { type => 'integer' },
            total => {
                type        => 'decimal',
                label       => 'Total',
                description => 'What the customer pays.',
                synonyms    => [ 'Revenue', 'order value', 'Café takings' ],
            },
            secret => {
                type     => 'string',
                internal => JSON::PP::true,
                synonyms => ['Hidden code']
            },
            placed_on           => { type => 'date', synonyms => ['Order date'] },
            customer_id         => { type => 'integer' },
            billing_customer_id => { type => 'integer' },
        },
        associations => {
            customer => {
                queryable   => 'customers',
                field       => 'customer',
                owner_key   => 'customer_id',
                related_key => 'id',
                cardinality => 'one',
                synonyms    => [ 'Client', 'Buyer' ],
            },
            billing_customer => {
                queryable   => 'customers',
                field       => 'billing_customer',
                owner_key   => 'billing_customer_id',
                related_key => 'id',
                cardinality => 'one',
            },
        },
    },
    schemas => {
        customers => {
            source_table => 'customers',
            primary_key  => 'id',
            columns      => {
                id     => { type => 'integer' },
                name   => { type => 'string', synonyms => ['Trading name'] },
                region => { type => 'string' },
            },
        },
    },
    joins => {},
};

sub with {
    my ( $path, $value ) = @_;
    my $domain = dclone($base);
    my $node   = $domain;
    $node = $node->{$_} for @$path;
    if   ( defined $value ) { $node->{synonyms} = $value }
    else                    { delete $node->{synonyms} }
    return $domain;
}

sub accepted {
    my ($document) = @_;
    return eval { Selecto::Domain->parse( $document, strict => 1 ); 1 } ? 1 : 0;
}

my $domain = Selecto::Domain->parse( dclone($base), strict => 1 );

is_deeply $domain->field_synonyms('total'),
  [ 'Revenue', 'order value', 'Café takings' ], 'a root column, in authored order';
is_deeply $domain->field_synonyms('customer.name'), ['Trading name'],
  'a related column through one association';
is_deeply $domain->field_synonyms('billing_customer.name'), ['Trading name'],
  'and through the other';
is_deeply $domain->field_synonyms('id'), [], 'none without any';
is_deeply $domain->association_synonyms('customer'), [ 'Client', 'Buyer' ],
  'a root association';
is_deeply $domain->association_synonyms('billing_customer'), [], 'or none';
is_deeply $domain->synonyms, [ 'Sales', 'Purchases' ], 'the domain itself';

my $column = [qw(source columns total)];
my $region = [qw(schemas customers columns region)];
my $billed = [qw(source associations billing_customer)];
my %cases  = (
    'a single synonym'                    => [ 1, $column, ['Gross'] ],
    'twenty synonyms'                     => [ 1, $column, [ map {"Term $_"} 1 .. 20 ] ],
    'twenty-one synonyms'                 => [ 0, $column, [ map {"Term $_"} 1 .. 21 ] ],
    '100 code points'                     => [ 1, $column, [ "\x{1F600}" x 100 ] ],
    '101 code points'                     => [ 0, $column, [ "\x{1F600}" x 101 ] ],
    'a no-break space'                    => [ 1, $column, ["Gross\x{a0}sales"] ],
    'an empty list'                       => [ 0, $column, [] ],
    'a string'                            => [ 0, $column, 'Revenue' ],
    'a number entry'                      => [ 0, $column, [5] ],
    'an empty entry'                      => [ 0, $column, [''] ],
    'a leading space'                     => [ 0, $column, [' Gross'] ],
    'a trailing space'                    => [ 0, $column, ['Gross '] ],
    'two spaces in a row'                 => [ 0, $column, ['Gross  sales'] ],
    'a line feed'                         => [ 0, $column, ["Gross\nsales"] ],
    'a repeat that differs in ASCII case' => [ 0, $column, [ 'Gross', 'GROSS' ] ],
    'its own name'                        => [ 0, $column, ['Total'] ],
    'an association name'                 => [ 0, $column, ['customer'] ],
    'a one-hop path'                      => [ 0, $column, ['Customer.Region'] ],
    'a related bare column name'          => [ 1, $column, ['region'] ],
    'a synonym another column has'        => [ 0, $region, ['REVENUE'] ],
    'an internal column\'s synonym'       => [ 0, $region, ['hidden code'] ],
    'an association\'s synonym'           => [ 0, $region, ['client'] ],
    'a non-ASCII case variant'            => [ 1, $region, ['CAFÉ TAKINGS'] ],
    'an ASCII case variant'               => [ 0, $region, ['Café Takings'] ],
    'a fresh association synonym'         => [ 1, $billed, ['Payer'] ],
    'a field synonym on an association'   => [ 0, $billed, ['order date'] ],
    'the domain repeating a field word'   => [ 1, [], ['Revenue'] ],
    'the domain repeating its name'       => [ 0, [], ['orders'] ],
);
for my $name ( sort keys %cases ) {
    my ( $expected, $path, $value ) = @{ $cases{$name} };
    is accepted( with( $path, $value ) ), $expected,
      ( $expected ? 'accepts ' : 'refuses ' ) . $name;
}

my $nested = dclone($base);
$nested->{schemas}{regions} = {
    source_table => 'regions',
    primary_key  => 'code',
    columns      => { code => { type => 'string' }, title => { type => 'string' } },
};
$nested->{schemas}{customers}{associations} = {
    home_region => {
        queryable   => 'regions',
        field       => 'home_region',
        owner_key   => 'region',
        related_key => 'code',
        cardinality => 'one',
    },
};
is accepted( dclone($nested) ), 1, 'a two-hop association without synonyms is valid';
$nested->{schemas}{customers}{associations}{home_region}{synonyms} = ['Area'];
is accepted($nested), 0, 'but synonyms there are refused';
ok !eval {
    Selecto::Domain->parse( with( $column, ['Gross  sales'] ), strict => 0 );
    1;
}, 'the rule holds in a non-strict parse too';

sub resolved {
    my ( $domain, $term ) = @_;
    return [ map { $_->{path} // "($_->{name})" } @{ $domain->resolve_term($term) } ];
}
is_deeply resolved( $domain, 'ORDER VALUE' ), ['total'], 'a synonym, any ASCII case';
is_deeply resolved( $domain, 'CAFÉ TAKINGS' ), [], 'but non-ASCII case is exact';
is_deeply resolved( $domain, 'Customer.Name' ), ['customer.name'], 'a path';
is_deeply resolved( $domain, 'trading name' ),
  [ 'billing_customer.name', 'customer.name' ],
  'every association path that reaches a related column';
is_deeply resolved( $domain, 'client' ), ['(customer)'], 'an association';
is_deeply resolved( $domain, 'hidden code' ), [], 'never an internal field';
is_deeply resolved( $domain, 'name' ), [], 'nor a bare related name';
is_deeply resolved( $domain, 'Order  value' ), [], 'terms are not normalized';
is_deeply resolved( $domain, 'sales' ), [], 'the domain\'s words are not fields';

my $hidden = dclone($base);
$hidden->{source}{redact_fields}       = ['total'];
$hidden->{schemas}{customers}{redact_fields} = ['name'];
$hidden = Selecto::Domain->parse( $hidden, strict => 1 );
is_deeply resolved( $hidden, 'revenue' ),      [], 'a redacted field never matches';
is_deeply resolved( $hidden, 'trading name' ), [], 'nor a redacted related field';

my $published = Selecto::API->new( domain => $domain )->openapi_document->{'x-selecto'};
my %by_path   = map { $_->{path} => $_ } @{ $published->{fields} };
is_deeply $by_path{total},
  {
    path        => 'total',
    type        => 'decimal',
    label       => 'Total',
    description => 'What the customer pays.',
    synonyms    => [ 'Revenue', 'order value', 'Café takings' ]
  },
  'the API publishes a field\'s synonyms';
is_deeply $published->{associations},
  [ { name => 'customer', synonyms => [ 'Client', 'Buyer' ] } ],
  'and associations that declare them';
is_deeply $published->{synonyms}, [ 'Sales', 'Purchases' ], 'and the domain\'s';

my $plain = dclone($base);
delete $plain->{synonyms};
delete $plain->{source}{associations}{customer}{synonyms};
my $plain_published = Selecto::API->new(
    domain => Selecto::Domain->parse( $plain, strict => 1 ) )
  ->openapi_document->{'x-selecto'};
ok !exists $plain_published->{associations}, 'no associations key without any';
ok !exists $plain_published->{synonyms},     'no synonyms key without any';

done_testing;
