use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP     ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Domain::DSL ();

# An association may say that each child row belongs to the row of its parent:
# ownership => 'owned', or 'composition', which means the same. It is checked and
# kept. It changes no SQL and permits no write.

my %LINE = ( id => 'integer', order_id => 'integer', body => 'string' );
sub relation {
    my ( $table, $fields, %rest ) = @_;
    return { source_table => $table, primary_key => 'id', fields => [ sort keys %$fields ], columns => { map { ( $_ => { type => $fields->{$_} } ) } keys %$fields }, associations => {}, %rest };
}
sub many { my ( $to, $key, %rest ) = @_; return { queryable => $to, owner_key => 'id', related_key => $key, cardinality => 'many', %rest } }
sub contract {
    my (%o) = @_;
    return {
        schema_version => 1, name => 'Orders', domain_version => '1',
        source  => relation( orders => { id => 'integer', number => 'integer' }, associations => { lines => many( lines => 'order_id', %{ $o{lines} // {} } ) }, %{ $o{source} // {} } ),
        schemas => {
            lines => relation( lines => \%LINE, associations => { parts => many( parts => 'line_id', %{ $o{parts} // {} } ) } ),
            parts => relation( parts => { id => 'integer', line_id => 'integer' } ),
        },
        joins => { lines => { type => 'left', joins => { parts => { type => 'left' } } } },
        ( $o{relationship} ? ( writes => { relationships => { lines => $o{relationship} } } ) : () ),
    };
}
sub parsed { return Selecto::Domain->parse( contract(@_) ) }
sub refusal {
    my ($code) = @_;
    return 'nothing' if eval { $code->(); 1 };
    return $@ unless blessed($@) && $@->isa('Selecto::Error');
    return [ $@->code, $@->details->{path} ];
}
my @LINES = qw(source associations lines ownership);
my @PARTS = qw(schemas lines associations parts ownership);

for my $word (qw(owned composition)) {
    my $domain = parsed( lines => { ownership => $word }, parts => { ownership => $word } );
    is $domain->associations->{lines}->ownership, 'composition', "$word: the association says so";
    ok $domain->_owns_child('lines') && $domain->_owns_child('lines.parts'), "$word: at any depth";
    is $domain->as_contract->{source}{associations}{lines}{ownership}, $word, "$word: the contract keeps the word";
    my $again = Selecto::Domain->parse( $domain->contract_json );
    is $again->fingerprint, $domain->fingerprint, "$word: a round trip changes nothing";
    ok $again->_owns_child('lines.parts'), "$word: and it still says so";
}
is_deeply(
    ( map { $_->associations->{lines}->fingerprint_value } parsed( lines => { ownership => 'owned' } ) ),
    ( map { $_->associations->{lines}->fingerprint_value } parsed( lines => { ownership => 'composition' } ) ),
    'both words mean the same'
);
isnt parsed( lines => { ownership => 'owned' } )->fingerprint, parsed()->fingerprint, 'the fingerprint knows the word';
ok !exists $_->{ownership}, 'a domain without the word has none' for parsed()->associations->{lines}->fingerprint_value;
is parsed()->associations->{lines}->ownership, undef, 'and answers undef';

# Refused when the domain loads, at any depth, whether or not a join uses it.
my %WRONG = ( 'another word' => 'shared_association', 'an upper case word' => 'Owned', 'an empty word' => '', null => undef, 'a boolean' => JSON::PP::true, 'a number' => 1, 'a list' => ['owned'] );
for my $what ( sort keys %WRONG ) {
    is_deeply( refusal( sub { parsed( lines => { ownership => $WRONG{$what} } ) } ), [ 'invalid_domain', \@LINES ], "$what is refused" );
    is_deeply( refusal( sub { parsed( parts => { ownership => $WRONG{$what} } ) } ), [ 'invalid_domain', \@PARTS ], "$what is refused below" );
}
is_deeply( refusal( sub { parsed( lines => { ownership => 'owned', owner_key => 'number' } ) } ), [ 'invalid_domain', \@LINES ], 'an owner key that is not the primary key' );
is_deeply( refusal( sub { parsed( parts => { ownership => 'owned', owner_key => 'order_id' } ) } ), [ 'invalid_domain', \@PARTS ], 'nor below' );
is_deeply( refusal( sub { parsed( lines => { ownership => 'owned' }, source => { primary_key => [qw(id number)] } ) } ), [ 'invalid_domain', \@LINES ], 'a part of the primary key' );
is_deeply( refusal( sub { parsed( lines => { ownership => 'owned', through => { table => 'order_lines', owner_key => 'order_id', related_key => 'line_id' } } ) } ),
    [ 'invalid_domain', \@LINES ], 'a join table' );
{
    my $unused = contract( parts => { ownership => 'mine' } );
    $unused->{joins} = { lines => { type => 'left' } };
    is_deeply( refusal( sub { Selecto::Domain->parse($unused) } ), [ 'invalid_domain', \@PARTS ], 'an association that no join uses' );
}
ok !Selecto::Domain->check( contract( lines => { ownership => 'mine' } ) )->{valid}, 'the domain check finds it too';

# A primary key of several columns: the join has to match all of them, by the owner
# key and by the scope keys or the tenant column that both relations declare.
{
    my $load = sub {
        my ( $association, %o ) = @_;
        my $contract = contract( lines => { ownership => 'owned', %$association } );
        for my $relation ( $contract->{source}, $contract->{schemas}{lines} ) {
            for my $column (qw(tenant_id site_id)) { push @{ $relation->{fields} }, $column; $relation->{columns}{$column} = { type => 'integer' } }
        }
        $contract->{source}{primary_key}          = $o{key} // [qw(tenant_id id)];
        $contract->{source}{tenant_field}         = 'tenant_id' if $o{parent};
        $contract->{schemas}{lines}{tenant_field} = $o{child} if $o{child};
        $contract->{writes} = { scope => { tenant => { field => 'site_id' } } } if $o{family};
        return Selecto::Domain->parse($contract);
    };
    my @pair    = ( source_scope_key => 'tenant_id', target_scope_key => 'tenant_id' );
    my @site    = ( source_scope_key => 'site_id',   target_scope_key => 'site_id' );
    my $refused = [ 'invalid_domain', \@LINES ];
    my $unlike  = [ 'invalid_relationship_ownership', [ @LINES[ 0 .. 2 ] ] ];    # with a tenant, the paths are judged first
    my @both    = ( parent => 1, child => 'tenant_id' );
    ok $load->( {}, @both )->_owns_child('lines'), 'the tenant that both relations declare completes the key';
    ok $load->( {@pair} )->_owns_child('lines'), 'so do scope keys';
    ok $load->( {@site}, @both, key => [qw(tenant_id site_id id)] )->_owns_child('lines'), 'and both together';
    is_deeply( refusal( sub { $load->( {}, parent => 1 ) } ), $unlike, 'lines without a tenant do not name one order' );
    is_deeply( refusal( sub { $load->( {}, child => 'tenant_id' ) } ), [ 'shared_to_tenant', [ @LINES[ 0 .. 2 ] ] ], 'nor does an order that declares none' );
    is_deeply( refusal( sub { $load->( {@site} ) } ), $refused, 'nor scope keys of another column' );
    is_deeply( refusal( sub { $load->( {}, @both, key => [qw(tenant_id site_id id)] ) } ), $unlike, 'nor the tenant without the site' );
    is_deeply( refusal( sub { $load->( { owner_key => 'number' }, @both ) } ), $unlike, 'and the owner key is a column of it' );
    ok $load->( {}, parent => 1, family => 1, child => 'site_id', key => [qw(site_id id)] )->_owns_child('lines'), 'a tenant and a site: the column that the join compares';
    is_deeply( refusal( sub { $load->( {}, parent => 1, family => 1, child => 'site_id' ) } ), $unlike, 'counts, and no other' );
    my $sql = Selecto::Engine->new( domain => $load->( {}, @both ), adapter => Selecto->adapter( sqlite => ( dbh => bless( {}, 'NoDatabase' ) ) ) );
    like $sql->compile( $sql->query->select( 'id', 'lines.id' ) )->sql, qr{LEFT JOIN lines .*\btenant_id = \w+\.tenant_id}, 'the join does compare the tenant';
}

# With writes.relationships.
for my $case ( [ owned => 'owned' ], [ composition => 'owned' ], [ owned => 'composition' ] ) {
    my ( $association, $relationship ) = @$case;
    ok parsed( lines => { ownership => $association }, relationship => { ownership => $relationship } ), "$association beside $relationship";
}
for my $other (qw(shared_association shared_reference join_association join_only)) {
    is_deeply( refusal( sub { parsed( lines => { ownership => 'owned' }, relationship => { ownership => $other } ) } ), [ 'invalid_domain', \@LINES ], "owned beside $other is refused" );
    ok !parsed( relationship => { ownership => $other } )->_owns_child('lines'), "$other alone is not owned";
}
ok parsed( relationship => { ownership => $_ } )->_owns_child('lines'), "the relationship alone says $_" for qw(owned composition);
ok !parsed( relationship => { writable => JSON::PP::true } )->_owns_child('lines'), 'a writable relationship says nothing';
ok !parsed()->_owns_child('lines'), 'nor does silence';

# Below, the relationship stands in the nested domain.
my $nested = sub {
    my ( $word, %o ) = @_;
    return parsed( %o, relationship => { domain => { schema_version => 1, name => 'Lines', source => relation( lines => \%LINE, associations => { parts => many( parts => 'line_id' ) } ),
        schemas => { parts => relation( parts => { id => 'integer', line_id => 'integer' } ) }, joins => { parts => { type => 'left' } }, writes => { relationships => { parts => { ownership => $word } } } } } );
};
ok $nested->('owned')->_owns_child('lines.parts'), 'a relationship of a nested domain';
ok !$nested->('owned')->_owns_child('lines'), 'says it of its own child';
is_deeply( refusal( sub { $nested->( 'join_only', parts => { ownership => 'owned' } ) } ), [ 'invalid_domain', \@PARTS ], 'and may not differ from the association' );

# Perl builders.
my $built = Selecto::Domain->new(
    name => 'Orders', table => 'orders', fields => { id => 'integer', number => 'integer' }, primary_key => 'id',
    associations => { lines => { table => 'lines', fields => \%LINE, owner_key => 'id', related_key => 'order_id', cardinality => 'many', ownership => 'owned' } },
);
is $built->associations->{lines}->ownership, 'composition', 'Selecto::Domain->new takes the word';
is $built->as_contract->{source}{associations}{lines}{ownership}, 'composition', 'and writes it into a contract';
is refusal( sub { Selecto::Domain->new( name => 'Orders', table => 'orders', fields => { id => 'integer', number => 'integer' }, primary_key => 'id',
    associations => { lines => { table => 'lines', fields => \%LINE, owner_key => 'number', related_key => 'order_id', ownership => 'owned' } } ) } )->[0], 'invalid_domain', 'and checks the owner key';

done_testing;
