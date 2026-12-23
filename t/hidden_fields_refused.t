use 5.034;
use strict;
use warnings;
use Test::More;
use Storable qw(dclone);
use Selecto;

# hidden_fields is not a key of a domain: the key is redact_fields. Ignored, it
# would withhold nothing, so it is refused in every load. Other unknown keys
# are still let through by a load that is not strict.

sub relation {
    my ( $table, %more ) = @_;
    return {
        source_table => $table,
        primary_key  => 'id',
        fields       => [qw(id buyer_id email)],
        columns      => {
            id    => { type => 'integer' }, buyer_id => { type => 'integer' },
            email => { type => 'string' }
        },
        associations => {},
        %more,
    };
}

sub document {
    my ($change) = @_;
    my $doc = {
        schema_version => 1,
        name           => 'Orders',
        source         => relation(
            'orders',
            associations => {
                buyer => { queryable => 'customers', owner_key => 'buyer_id', related_key => 'id' }
            }
        ),
        schemas => { customers => relation('customers'), spare => relation('spare') },
        joins   => { buyer => { type => 'left' } },
    };
    $change->($doc) if $change;
    return $doc;
}

# The same domain in schema version 2.
sub document_2 {
    my ($change) = @_;
    my $doc = document();
    $doc->{schema_version} = 2;
    delete $_->{fields} for $doc->{source}, values %{ $doc->{schemas} };
    $change->($doc) if $change;
    return $doc;
}

sub refused_ok {
    my ( $work, $name, $last ) = @_;
    my $error = eval { $work->(); 1 } ? undef : $@;
    ok( ( ref($error) && $error->isa('Selecto::Error') ), "$name: refused" )
      or return diag( $error // 'it loads' );
    is $error->code, 'unknown_domain_key', "$name: as an unknown key";
    is_deeply $error->details->{keys}, ['hidden_fields'], "$name: the key is named";
    like $error->message, qr/redact_fields/, "$name: with the key to use";
    like $error->message, $last, "$name: and its place" if $last;
}

my @places = (
    [ 'top level', sub { $_[0]{hidden_fields} = ['buyer.email'] }, qr/in domain/, '/hidden_fields' ],
    [ 'source', sub { $_[0]{source}{hidden_fields} = ['email'] }, qr/in source/, '/source/hidden_fields' ],
    [ 'schema', sub { $_[0]{schemas}{customers}{hidden_fields} = ['email'] },
        qr/in schema customers/, '/schemas/customers/hidden_fields' ],
    [ 'schema that nothing joins', sub { $_[0]{schemas}{spare}{hidden_fields} = ['email'] },
        qr/in schema spare/, '/schemas/spare/hidden_fields' ],
    [ 'empty list', sub { $_[0]{source}{hidden_fields} = [] }, qr/in source/, '/source/hidden_fields' ],
);

for my $place (@places) {
    my ( $name, $change, $where, $pointer ) = @$place;
    for my $strict ( 1, 0 ) {
        refused_ok( sub { Selecto::Domain->parse( document($change), strict => $strict ) },
            "$name, strict $strict", $where );
    }
    my $check = Selecto::Domain->check( document($change) );
    is_deeply [ map { "$_->{code} $_->{pointer}" } @{ $check->{errors} } ],
      ["unknown_domain_key $pointer"], "$name: check reports it";
}

ok eval { Selecto::Domain->parse( document_2() ); 1 }, 'the schema version 2 document is valid'
  or diag $@;
for my $place (@places) {
    for my $strict ( 1, 0 ) {
        refused_ok( sub { Selecto::Domain->parse( document_2( $place->[1] ), strict => $strict ) },
            "schema version 2, $place->[0], strict $strict" );
    }
}

my %short = ( name => 'People', source => { table => 'people', fields => { id => 'integer', ssn => 'string' } } );
for my $strict ( 1, 0 ) {
    refused_ok( sub { Selecto::Domain->parse( { %short, hidden_fields => ['ssn'] }, strict => $strict ) },
        "short form, strict $strict", qr/in domain/ );
    refused_ok(
        sub {
            Selecto::Domain->parse( { %short, source => { %{ $short{source} }, hidden_fields => ['ssn'] } },
                strict => $strict );
        },
        "source of the short form, strict $strict", qr/in source/
    );
}
refused_ok( sub { Selecto::Domain->new( name => 'People', table => 'people', fields => { id => 'integer' }, hidden_fields => ['id'] ) },
    'Domain->new' );

for my $place ( @places[ 0 .. 2 ] ) {
    my $overlay = { source => {}, schemas => { customers => {} } };
    $place->[1]->($overlay);
    refused_ok( sub { Selecto::Domain->compose( document(), $overlay ) }, "overlay, $place->[0]" );
}

subtest 'a domain nested in a write relationship' => sub {
    my $doc = document(
        sub {
            $_[0]{writes} = {
                relationships => {
                    buyer => {
                        domain => {
                            schema_version => 1, name => 'Customers', source => relation('customers'),
                            schemas => {}, joins => {}, hidden_fields => ['email']
                        }
                    }
                }
            };
        }
    );
    refused_ok( sub { Selecto::Domain->parse( dclone($doc), strict => $_ ) }, "strict $_" ) for 1, 0;
};

subtest 'other unknown keys' => sub {
    my $doc = document(
        sub { $_[0]{note} = $_[0]{source}{note} = $_[0]{schemas}{customers}{note} = 'x' } );
    ok eval { Selecto::Domain->parse( dclone($doc), strict => 0 ); 1 },
      'are let through by a load that is not strict' or diag $@;
    ok !eval { Selecto::Domain->parse( dclone($doc) ); 1 }, 'and refused by a strict one';
    $doc->{source}{hidden_fields} = ['email'];
    delete @$doc{qw(note)};
    ok !eval { Selecto::Domain->parse( dclone($doc) ); 1 }, 'beside hidden_fields';
    is_deeply $@->details->{keys}, [qw(hidden_fields note)], 'a strict load names them all';
};

done_testing;
