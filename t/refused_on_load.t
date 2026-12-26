use 5.034;
use strict;
use warnings;
use Test::More;
use Cpanel::JSON::XS ();
use Scalar::Util     qw(blessed);
use Selecto;
use Selecto::Domain;
use Selecto::Domain::DSL;
use Selecto::Domain::Registry;
use Selecto::Domain::SchemaV2;
use Selecto::Engine;
use Selecto::Expression;
use Selecto::Query;

# A domain that could show the rows of one tenant to another does not load, in any way
# to load one, and every way gives the same code. The safe ones beside them load.

my $json = Cpanel::JSON::XS->new->utf8->canonical;

sub refusal {
    my ($code) = @_;
    return undef if eval { $code->(); 1 };
    my $error = $@;
    return $error if blessed($error) && $error->isa('Selecto::Error');
    die $error;
}

my ( $shared, @further ) = map {
    open my $in, '<:raw', "t/fixtures/$_.json" or die $!;
    local $/;
    $json->decode( scalar <$in> );
} qw(refused_on_load owner_key_compare_cases tenant_undeclared_cases);
my $cases = [ map { @{ $_->{cases} } } $shared, @further ];

my %WAYS = (
    'Perl data'    => sub { Selecto::Domain->parse( $_[0] ) },
    'JSON'         => sub { Selecto::Domain->parse( $json->encode( $_[0] ) ) },
    'not strict'   => sub { Selecto::Domain->parse( $_[0], strict => 0 ) },
    'compose'      => sub { Selecto::Domain->compose( $_[0], { name => 'Other' } ) },
    'an overlay'   => sub {
        my ($document) = @_;
        my $base = Selecto::Domain->parse( { schema_version => 1, name => 'Base', schemas => {}, joins => {},
            source => { %{ $document->{source} }, associations => {} } } );
        my $overlay = Selecto::Domain::DSL->define(
            sub {
                my ($dsl) = @_;
                $dsl->section( $_ => $document->{$_} )
                  for grep { exists $document->{$_} } qw(source schemas writes query_members);
            }
        );
        Selecto::Domain->compose( $base, $overlay );
    },
    'a registry' => sub { Selecto::Domain::Registry->new( name => 'app' )->register( test => $_[0] ) },
    'the check'  => sub {
        my ( $document, $case ) = @_;
        my $result = Selecto::Domain->check($document);
        return if $result->{valid};
        my $wanted  = join ' ', $case->{code} // '', @{ $case->{path} // [] };
        my ($first) = ( ( grep { join( ' ', $_->{code}, @{ $_->{path} } ) eq $wanted } @{ $result->{errors} } ), $result->{errors}[0] );
        Selecto::Error->throw( $first->{code}, $first->{message}, { path => $first->{path} } );
    },
);

for my $case (@$cases) {
    my $before = $json->encode( $case->{document} );
    for my $way ( sort keys %WAYS ) {

        # Perl data has no booleans of its own and may hold a number as text.
        next if $way ne 'JSON' && $case->{id} =~ /\A(?:a count that is a text|bulk that is a number|m\w+ .*\bis a text)\z/;
        # An overlay is written for version 1 and has some sections only.
        my $key = ( $case->{path} // [] )->[0] // '';
        next if $way eq 'an overlay' && ( $case->{document}{schema_version} == 2 || exists $case->{document}{$key} && $key !~ /\A(?:source|schemas|writes|query_members)\z/ );

        # Only a strict load refuses a key outside the write settings and join tables.
        next if $way eq 'not strict' && $case->{code} && $case->{code} eq 'unknown_domain_key'
          && $key ne 'writes' && !grep { /\A(?:through|hidden_fields)\z/ } @{ $case->{path} };
        my $error = refusal( sub { $WAYS{$way}->( $json->decode($before), $case ) } );
        if ( !$case->{code} ) {
            is $error, undef, "$case->{id}: loads by $way" or diag $error->message;
            next;
        }
        if ( $way eq 'a registry' ) {
            is $error && $error->code, 'invalid_registered_domain', "$case->{id}: refused by $way";
            is $error && $error->details->{reason}, $case->{code}, "$case->{id}: the reason by $way";
            next;
        }
        is $error && $error->code, $case->{code}, "$case->{id}: refused by $way";
        is_deeply $error && $error->details->{path}, $case->{path}, "$case->{id}: the path by $way";
    }
    Selecto::Domain->parse( $case->{document} ) unless $case->{code};
    is $json->encode( $case->{document} ), $before, "$case->{id}: the document is unchanged";
}

subtest 'schema version 2' => sub {
    my %seen;
    for my $case (@$cases) {

        # There, tenant is the one place for it; the write refuses a writes.scopes beside it.
        next if ( $case->{code} // '' ) eq 'conflicting_write_scope';

        # The rules of version 2 name a wrong tenant.field themselves.
        next if $case->{id} =~ /\Aa tenant column of the start that is /;

        # The migration reads the tenant of a write scope, and this is Perl data.
        next if ( $case->{path} // [] )->[-1] && $case->{path}[0] eq 'writes' && grep { $_ eq 'tenant' } @{ $case->{path} }[ 1 .. $#{ $case->{path} } - 1 ];
        next if $case->{id} =~ /\A(?:a count that is a text|bulk that is a number|m\w+ .*\bis a text)\z/;
        my $migrated = Selecto::Domain::SchemaV2->migrate( $json->decode( $json->encode( $case->{document} ) ) );
        next unless $migrated->{document};
        my $error = refusal( sub { Selecto::Domain->parse( $migrated->{document} ) } );
        is $error && $error->code, $case->{code}, "$case->{id}: version 2";
        $seen{ $case->{code} // 'loads' }++;
    }
    ok $seen{$_}, "$_ was tried" for qw(shared_to_tenant invalid_tenant_field invalid_relationship_ownership loads);
};

# One that Perl does not read still loads, and any other is refused.
subtest 'the known keys of the write settings are the same in every runtime' => sub {
    my %place = (
        writes      => [],
        scope       => ['scope'],
        tenant      => [qw(scope tenant)],
        operation   => [qw(operations update)],
        field       => [qw(fields parent_id)],
        relationship => [qw(relationships lines)],
        constraints => ['constraints'],
        foreign_key => [qw(constraints foreign_keys parent_id)],
        reference   => [qw(constraints foreign_keys parent_id references)],
    );
    my ($safe) = map { $_->{document} } grep { !$_->{code} } @$cases;
    for my $kind ( sort keys %place ) {
        my $writes = { map { ( $_ => undef ) } @{ $shared->{known_write_keys}{$kind} }, qw(unknown x-own) };
        $writes = { $_ => $writes } for reverse @{ $place{$kind} };
        my $result = Selecto::Domain->check( { %$safe, writes => $writes } );
        is_deeply [ map { $_->{path} } grep { $_->{code} eq 'unknown_domain_key' } @{ $result->{errors} } ],
          [ [ 'writes', @{ $place{$kind} }, 'unknown' ] ], $kind;
    }
};

subtest 'the message' => sub {
    my %of = map { ( $_->{id} => $_ ) } @$cases;
    my $error = refusal( sub { Selecto::Domain->parse( $of{'shared table in the middle of a path'}{document} ) } );
    is $error->message,
      'schemas.line.associations.item: path "lines.item" leads from shared table order_lines to tenant table items.'
      . ' Start from items, declare the tenant column of order_lines, or declare it owned if it belongs to its parent.'
      . ' Use tenant.field on a version 2 root, tenant_field on a schema, or "ownership": "owned" on a direct parent association.',
      'names the path, both tables and what to do';
    for (
        [ 'a join table that nothing describes', qr/^source\.associations\.tags\.through\.table: .*order_tags.*Add a schema for the join table/ ],
        [ 'a self join without the tenant column', qr/^schemas\.next\.tenant_field: .*disagree about the tenant column.*Declare the same tenant column/ ],
        [ 'a foreign key names the tenant of a described table', qr/^writes\.constraints\.foreign_keys\.parent_id\.references\.tenant_field: .*"tenant_field": "tenant_id" on every schema for buyers/ ],
        [ 'a write relationship without ownership', qr/^writes\.relationships\.lines: .*whose rows.*"ownership": "owned"/ ],
        [ 'a link relationship over a shared table', qr/shared by all tenants.*Describe the join table itself/ ],
        [ 'two write scopes that are equal', qr/Keep writes\.scope and remove writes\.scopes/ ],
      )
    {
        my ( $id, $text ) = @$_;
        like refusal( sub { Selecto::Domain->parse( $of{$id}{document} ) } )->message, $text, $id;
    }

    # Everything that is wrong at once, a path between tenants first.
    my $document = $json->decode( $json->encode( $of{'shared table in the middle of a path'}{document} ) );
    $document->{writes} = { scope => { tenant => { field => 'tenant_id' } }, scopes => {} };
    $error = refusal( sub { Selecto::Domain->parse($document) } );
    is_deeply [ map { $_->{code} } @{ $error->details->{errors} } ], [qw(shared_to_tenant conflicting_write_scope)],
      'the details name every fault';
};

subtest 'a domain that code gives' => sub {
    my $fields = { id => 'integer', parent_id => 'integer', tenant_id => 'integer' };
    my $edge   = sub { return { fields => $fields, owner_key => 'id', related_key => 'parent_id', @_ } };
    my $new    = sub {
        my ( $associations, @more ) = @_;
        return sub { Selecto::Domain->new( name => 'Test', table => 'products', fields => $fields, associations => $associations, @more ) };
    };
    my $orders = $edge->( table => 'orders', target_tenant_field => 'tenant_id' );
    my $error  = refusal( $new->( { orders => $orders } ) );
    is $error->code, 'shared_to_tenant', 'a shared start';
    is_deeply $error->details->{path}, [qw(associations orders)], 'by the names of new';
    is refusal( $new->( { orders => $orders }, tenant_field => 'tenant_id' ) ), undef, 'a tenant start';
    is refusal( $new->( { brands => $edge->( table => 'brands' ) } ) ), undef, 'shared tables only';

    $error = refusal( $new->( { brands => $edge->( table => 'brands', associations => { orders => $orders } ) }, tenant_field => 'tenant_id' ) );
    is_deeply $error->details->{path}, [qw(associations brands associations orders)], 'in the middle of a path';
    $error = refusal( $new->( { other => $edge->( table => 'Products' ) }, tenant_field => 'tenant_id' ) );
    is $error->code, 'invalid_tenant_field', 'a self join without the tenant column';
    is_deeply $error->details->{path}, [qw(associations other target_tenant_field)], 'says which side lacks it';
    is refusal( sub { Selecto::Domain->parse( { name => 'Test', source => { table => 'products', fields => $fields }, associations => { orders => $orders } } ) } )->code,
      'shared_to_tenant', 'the short form';
    my $found = Selecto::Domain->check( { name => 'Test', source => { table => 'products', fields => $fields }, associations => { orders => $orders } } );
    is $found->{errors}[0]{code}, 'shared_to_tenant', 'and its check';
};

subtest 'a tenant column that the host adds' => sub {
    my ($self) = map { $_->{document} } grep { $_->{id} eq 'a self join without the tenant column' } @$cases;
    my $document = $json->decode( $json->encode($self) );
    delete $document->{source}{tenant_field};
    my $domain = Selecto::Domain->parse($document);
    for my $again ( 1, 2 ) {
        my $error = refusal( sub { $domain->with_tenant_field('tenant_id') } );
        is $error && $error->code, 'invalid_tenant_field', "the other definition lacks it: $again";
    }
    $document->{schemas}{next}{source_table} = 'products';
    $domain = Selecto::Domain->parse($document);
    is refusal( sub { $domain->with_tenant_field('tenant_id') } ), undef, 'and a safe domain takes it';
};

subtest 'an engine takes a loaded domain only' => sub {
    my ($unsafe) = grep { $_->{code} } @$cases;
    ok refusal( sub { Selecto::Engine->new( domain => $unsafe->{document}, adapter => bless( {}, 'Selecto::SQLite' ) ) } ),
      'so the API, the Explorer and SPA have no other way in';
};

# Order 1 and line 1 and 2 belong to tenant 7, order 2 to tenant 8. Both sold product 5,
# and line 2 of tenant 7 names an item of tenant 8, which no read may show.
subtest 'rows of two tenants that share a product' => sub {
    plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; require DBI; 1 };
    my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } );
    $dbh->do($_) for
      'CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, product_id INTEGER, prior_id INTEGER)',
      'CREATE TABLE lines (id INTEGER PRIMARY KEY, order_id INTEGER, item_id INTEGER)',
      'CREATE TABLE items (id INTEGER PRIMARY KEY, tenant_id INTEGER, name TEXT)',
      'CREATE TABLE products (id INTEGER PRIMARY KEY, name TEXT)',
      'INSERT INTO orders VALUES (1, 7, 5, 2), (2, 8, 5, 1)',
      'INSERT INTO lines VALUES (1, 1, 1), (2, 1, 2), (3, 2, 2)',
      q{INSERT INTO items VALUES (1, 7, 'mine'), (2, 8, 'theirs')},
      q{INSERT INTO products VALUES (5, 'widget'), (6, 'unsold')};
    my $relation = sub {
        my ( $table, $columns, %more ) = @_;
        my %columns = map { ( $_ => { type => $_ eq 'name' ? 'string' : 'integer' } ) } @$columns;
        return { source_table => $table, primary_key => 'id', fields => $columns, columns => \%columns, associations => {}, %more };
    };
    my $orders = {
        schema_version => 1,
        name           => 'Orders',
        source         => $relation->(
            'orders', [qw(id tenant_id product_id prior_id)],
            tenant_field => 'tenant_id',
            associations => {
                product => { queryable => 'product', owner_key => 'product_id', related_key => 'id', cardinality => 'one' },
                prior   => { queryable => 'order', owner_key => 'prior_id', related_key => 'id', cardinality => 'one' },
                lines   => { queryable => 'line', owner_key => 'id', related_key => 'order_id', cardinality => 'many', ownership => 'owned' },
                items   => { queryable => 'item', owner_key => 'id', related_key => 'id', cardinality => 'many',
                    through => { table => 'lines', owner_key => 'order_id', related_key => 'item_id' } },
            }
        ),
        schemas => {
            product => $relation->( 'products', [qw(id name)] ),
            order   => $relation->( 'orders', [qw(id tenant_id)], tenant_field => 'tenant_id' ),
            line    => $relation->( 'lines', [qw(id order_id item_id)],
                associations => { item => { queryable => 'item', owner_key => 'item_id', related_key => 'id', cardinality => 'one' } } ),
            item => $relation->( 'items', [qw(id tenant_id name)], tenant_field => 'tenant_id' ),
        },
        joins => { product => { type => 'left' }, prior => { type => 'left' }, items => { type => 'inner' },
            lines => { type => 'left', joins => { item => { type => 'left' } } } },
    };
    my $domain = Selecto::Domain->parse($orders);
    my $first  = sub { return Selecto::Query->new->where( Selecto::Expression->eq( id => 1 ) ) };
    my %query  = (
        'a shared product'    => [ sub { $_[0]->select('product.name') }, [ ['widget'] ] ],
        'products ordered'    => [ sub { $_[0]->retarget('product')->select('name') }, [ ['widget'] ] ],
        'a self join'         => [ sub { $_[0]->select('prior.id') }, [ [undef] ] ],
        'items through lines' => [ sub { $_[0]->select('items.name') }, [ ['mine'] ] ],
        'items below lines'   => [ sub { $_[0]->select('lines.item.name')->order_by('lines.id') }, [ ['mine'], [undef] ] ],
        'items ordered'       => [ sub { $_[0]->retarget('items')->select('name') }, [ ['mine'] ] ],
        'lines ordered'       => [ sub { $_[0]->retarget('lines')->select('item.name')->order_by('id') }, [ ['mine'], [undef] ] ],
    );
    for my $scope ( { tenant => 7 }, undef ) {
        my $engine = Selecto::Engine->new( domain => $domain, adapter => Selecto->adapter( 'sqlite', dbh => $dbh ), ( $scope ? ( scope => $scope ) : () ) );
        for my $name ( sort keys %query ) {
            my ( $build, $want ) = @{ $query{$name} };
            my $rows = eval { $engine->all( $build->( $first->() ) )->{rows} } or diag "$name: $@";

            # Host code without a tenant reads below lines, which have no tenant column,
            # without comparing the tenants of the order and the item.
            local our $TODO = !$scope && $name =~ /\A(?:items below lines|lines ordered)\z/ ? 'the item is not compared with the order' : undef;
            is_deeply $rows, $want, $name . ( $scope ? ' with a tenant' : ' as host code without one' );
        }
    }
};

done_testing;
