use 5.034;
use strict;
use warnings;
use Test::More;
use Scalar::Util qw(refaddr);
use Storable ();
use Selecto;
use lib 't/lib';
use TestSelecto;

# A parse works out each relation's canonical fields once and reuses them.
# Every caller still gets its own copy: nothing that one step or one copy
# changes may show up in another.

sub relation {
    my ( $table, $columns, %extra ) = @_;
    return {
        source_table => $table,
        primary_key  => 'id',
        fields       => [ sort keys %$columns ],
        columns      => { map { ( $_ => { type => $columns->{$_} } ) } keys %$columns },
        associations => {},
        %extra,
    };
}

sub contract {
    return {
        schema_version => 1,
        name           => 'Events',
        source         => relation(
            'events',
            { id => 'integer', name => 'string' },
            associations => {
                attendees        => { queryable => 'attendee', owner_key => 'id', related_key => 'event_id' },
                active_attendees => {
                    queryable   => 'attendee', owner_key => 'id', related_key => 'event_id',
                    where       => { active => 1 }
                },
            },
        ),
        schemas => {
            attendee => relation(
                'attendees',
                { id => 'integer', event_id => 'integer', name => 'string', active => 'boolean' },
                associations => {
                    orders => { queryable => 'order', owner_key => 'id', related_key => 'attendee_id' },
                },
            ),
            order => relation( 'orders', { id => 'integer', attendee_id => 'integer', total => 'decimal' } ),
        },
        joins => {
            attendees        => { type => 'left' },
            active_attendees => { type => 'left' },
        },
    };
}

subtest 'each call gets its own copy' => sub {
    my $relation = contract()->{schemas}{attendee};
    local $Selecto::Domain::FIELDS = {};
    my $first  = Selecto::Domain::_canonical_fields($relation);
    my $second = Selecto::Domain::_canonical_fields($relation);
    is_deeply $second, $first, 'the same fields';
    isnt refaddr($second), refaddr($first), 'in a different hash';
    $first->{name} = 'integer';
    delete $second->{active};
    is_deeply Selecto::Domain::_canonical_fields($relation),
      { id => 'integer', event_id => 'integer', name => 'string', active => 'boolean' },
      'changing one copy changes no later one';
};

subtest 'only within a parse, and never while a check collects' => sub {
    my $relation = contract()->{schemas}{attendee};
    local $Selecto::Domain::FIELDS;
    Selecto::Domain::_canonical_fields($relation);
    $relation->{columns}{name}{type} = 'integer';
    is Selecto::Domain::_canonical_fields($relation)->{name}, 'integer', 'outside a parse nothing is remembered';
    my $document = contract();
    $document->{schemas}{attendee}{fields} = [ 'id', 'event_id', 'name', 'active', 'missing' ];
    $document->{schemas}{order}{fields}    = [ 'id', 'attendee_id', 'total', 'gone' ];
    my $report = Selecto::Domain->check($document);
    my @missing = map { join '.', @{ $_->{path} } } grep { $_->{path}[-1] =~ /\A(?:missing|gone)\z/ } @{ $report->{errors} };
    is_deeply [ sort @missing ], [ 'schemas.attendee.columns.missing', 'schemas.order.columns.gone' ],
      'a check still reports each relation';
};

subtest 'parsed structures share nothing through the fields' => sub {
    my $document = contract();
    my $before   = Storable::dclone($document);
    my $domain   = Selecto::Domain->parse($document);
    is_deeply $document, $before, 'the document is left as it was';

    my %fields = map { ( $_ => $domain->associations->{$_}->fields ) } qw(attendees active_attendees);
    is_deeply $fields{attendees}, $fields{active_attendees}, 'two associations to one schema read the same fields';

    my $copy = Selecto::Domain::dclone($domain);
    $copy->{associations}{attendees}{fields}{name} = 'integer';
    is $copy->{associations}{active_attendees}{fields}{name}, 'string', 'an editable copy keeps the two apart';
    is $domain->associations->{attendees}->fields->{name}, 'string', 'and the domain is unchanged';
    isnt refaddr( $copy->{associations}{attendees}{fields} ), refaddr( $copy->{associations}{active_attendees}{fields} ),
      'the two associations hold different field hashes';

    my $contract = $domain->contract;
    $contract->{schemas}{attendee}{columns}{name}{type} = 'integer';
    is $domain->contract->{schemas}{attendee}{columns}{name}{type}, 'string', 'an edited contract copy leaves the domain';
    is $domain->contract_view->{schemas}{attendee}{columns}{name}{type}, 'string', 'and its view';

    my $again = Selecto::Domain->parse( $domain->contract );
    is_deeply $again->associations->{active_attendees}->fields, $fields{active_attendees}, 'a parse of the contract reads the same fields';

    my $engine = Selecto::Engine->new( domain => $domain, adapter => Selecto->adapter( postgresql => dbh => TestSelecto::DBH->new ) );
    my $sql = $engine->compile( $engine->query->retarget('attendees')->select('name') )->sql;
    like $sql, qr/attendees/, 'a retarget compiles';
    is $domain->associations->{attendees}->fields->{name}, 'string', 'and leaves the fields as they were';
};

done_testing;
