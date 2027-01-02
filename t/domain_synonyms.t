use 5.034;
use strict;
use warnings;
use utf8;
use Test::More;
use Storable qw(dclone);
use Selecto::API ();
use Selecto::Domain ();
use Selecto::Limits ();

# Synonyms (certification profile domain_synonyms): other words for fields,
# root associations and the domain, validated so each word names one thing,
# resolved to public fields only, and published by the API.

my $base = {
    schema_version => 3,
    name => 'Orders',
    domain_version => '1',
    synonyms => [ 'Sales', 'Purchases' ],
    source => {
        source_table => 'orders',
        rows => 'shared',
        primary_key => 'id',
        columns => {
            id => {
                type => 'integer',
            },
            total => {
                type => 'decimal',
                label => 'Total',
                description => 'What the customer pays.',
                synonyms => [ 'Revenue', 'order value', 'Café takings' ],
            },
            secret => {
                type => 'string',
                hidden => JSON::PP::true,
                synonyms => ['Hidden code'],
            },
            placed_on => {
                type => 'date',
                synonyms => ['Order date'],
            },
            customer_id => {
                type => 'integer',
            },
            billing_customer_id => {
                type => 'integer',
            },
        },
        associations => {
            customer => {
                to => 'customers',
                on => { customer_id => 'id' },
                join => 'left',
                cardinality => 'one',
                synonyms => [ 'Client', 'Buyer' ],
            },
            billing_customer => {
                to => 'customers',
                on => { billing_customer_id => 'id' },
                join => 'left',
                cardinality => 'one',
            },
        },
    },
    schemas => {
        customers => {
            source_table => 'customers',
            rows => 'shared',
            primary_key => 'id',
            columns => {
                id => {
                    type => 'integer',
                },
                name => {
                    type => 'string',
                    synonyms => ['Trading name'],
                },
                region => {
                    type => 'string',
                },
            },
        },
    },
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
    'a single synonym'     => [ 1, $column, ['Gross'] ],
    'twenty synonyms'      => [ 1, $column, [ map {"Term $_"} 1 .. 20 ] ],
    'twenty-one synonyms'  => [ 0, $column, [ map {"Term $_"} 1 .. 21 ] ],
    '100 code points'      => [ 1, $column, [ "\x{1F600}" x 100 ] ],
    '101 code points'      => [ 0, $column, [ "\x{1F600}" x 101 ] ],
    'a no-break space'     => [ 1, $column, ["Gross\x{a0}sales"] ],
    'an empty list'        => [ 0, $column, [] ],
    'a string'             => [ 0, $column, 'Revenue' ],
    'a number entry'       => [ 0, $column, [5] ],
    'an empty entry'       => [ 0, $column, [''] ],
    'a duplicate entry'    => [ 0, $column, [ 'Gross', 'Gross' ] ],
    'a fresh association synonym' => [ 1, $billed, ['Payer'] ],
    'the domain repeating a field word' => [ 1, [], ['Revenue'] ],
);
for my $name ( sort keys %cases ) {
    my ( $expected, $path, $value ) = @{ $cases{$name} };
    is accepted( with( $path, $value ) ), $expected,
      ( $expected ? 'accepts ' : 'refuses ' ) . $name;
}

my $nested = dclone($base);
$nested->{schemas}{regions} = {
    source_table => 'regions',
    rows => 'shared',
    primary_key => 'code',
    columns => {
        code => {
            type => 'string',
        },
        title => {
            type => 'string',
        },
    },
};
$nested->{schemas}{customers}{associations} = {
    home_region => {
        to          => 'regions',
        on          => { region => 'code' },
        join        => 'left',
        cardinality => 'one',
    },
};
is accepted( dclone($nested) ), 1, 'a two-hop association without synonyms is valid';
subtest 'publish the public columns of longer paths' => sub {
    my $publish = sub {
        my $domain = Selecto::Domain->parse($_[0], strict => 1);
        my $doc = Selecto::API->new(domain => $domain)->openapi_document;
        return { map { $_->{path} => $_ } @{$doc->{'x-selecto'}{fields}} };
    };
    my $tree = dclone($nested);
    $tree->{schemas}{regions}{columns}{title}{description} = 'Area title';
    $tree->{schemas}{regions}{columns}{title}{synonyms} = ['Territory'];
    my $all = $publish->($tree);
    for my $path (qw(customer.home_region.title billing_customer.home_region.title)) {
        is_deeply $all->{$path}, {path => $path, type => 'string', description => 'Area title', synonyms => ['Territory']},
            'the same column is visible under both paths';
    }
    {
        local $tree->{schemas}{customers}{associations}{home_region}{hidden} = JSON::PP::true;
        ok !(grep { /home_region/ } keys %{$publish->($tree)}), 'hidden intermediate association suppresses descendants';
    }
    {
        local $tree->{schemas}{regions}{columns}{title}{hidden} = JSON::PP::true;
        my $hidden = $publish->($tree);
        ok !exists $hidden->{'customer.home_region.title'} && exists $hidden->{'customer.home_region.code'},
            'a hidden leaf does not hide its public sibling';
    }
    $tree->{schemas}{regions}{associations}{nearby} = {
        to => 'regions', on => {code => 'code'}, join => 'left', cardinality => 'one',
    };
    {
        local $tree->{source}{associations}{customer}{hidden} = JSON::PP::true;
        my $domain = Selecto::Domain->parse($tree, strict => 1);
        my $vocab = Selecto::API->new(domain => $domain)->openapi_document->{'x-selecto'};
        ok !(grep { $_->{path} =~ /^customer\./ } @{$vocab->{fields}}), 'a hidden first hop closes all fields behind it';
        ok !(grep { $_->{name} eq 'customer' } @{$vocab->{associations} // []}), 'a hidden association has no public synonym entry';
        ok scalar(grep { $_->{path} eq 'billing_customer.home_region.title' } @{$vocab->{fields}}),
          'hiding one association leaves the other path available';
    }
    my $limit = Selecto::Limits->new(max_response_nodes => 2);
    my $near = Selecto::API->new(domain => Selecto::Domain->parse($base), limits => $limit);
    ok $near->openapi_document->{'x-selecto'}{fields}, 'the original two associations fit the path budget';
    my $limited = Selecto::API->new(
        domain => Selecto::Domain->parse($tree), base_path => '/api',
        limits => $limit,
    );
    eval { $limited->openapi_document };
    my $error = $@;
    is $error->code, 'api_result_limit_exceeded', 'longer paths exhaust the same budget before HTTP serialization';
    my $refused = $limited->request({method => 'GET', path => '/api/openapi.json'});
    is $refused->{status}, 422, 'excessive expansion refuses the whole document';
    like $refused->{body}, qr/api_result_limit_exceeded/, 'bounded response on path limit';
    my $cycle = $publish->($tree);
    ok exists $cycle->{'customer.home_region.nearby.code'}, 'one use of a recursive association';
    ok !(grep { /nearby\.nearby/ } keys %$cycle), 'a path cannot take the same association twice';
};

$nested->{schemas}{customers}{associations}{home_region}{synonyms} = ['Area'];
is accepted($nested), 1, 'v3 related associations carry validated synonyms';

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
$hidden->{source}{columns}{total}{hidden}            = JSON::PP::true;
$hidden->{schemas}{customers}{columns}{name}{hidden} = JSON::PP::true;
$hidden = Selecto::Domain->parse( $hidden, strict => 1 );
is_deeply resolved( $hidden, 'revenue' ),      [], 'a hidden field never matches';
is_deeply resolved( $hidden, 'trading name' ), [], 'nor a hidden related field';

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
