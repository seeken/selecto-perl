use 5.034;
use strict;
use warnings;
use Test::More;
use Scalar::Util qw(blessed);
use Selecto;

# An ordinary load stops at the first error; a check reports every finding.
# Validation stages run without the findings collector on an ordinary load,
# so these pin down, for domains with two or three faults each, which error
# a load raises (its class, code, message and details) and which findings a
# check reports, in order. The expectations were recorded before that change.

sub relation {
    my ($table, $columns, %extra) = @_;
    return {source_table => $table, primary_key => 'id', fields => [sort keys %$columns],
        columns => {map { ($_ => ref $columns->{$_} ? $columns->{$_} : {type => $columns->{$_}}) } keys %$columns},
        associations => {}, %extra};
}
sub base {
    return {schema_version => 1, name => 'Events',
        source => relation('events', {id => 'integer', name => 'string', tags => {type => 'array', items => 'string'},
                seen => {type => 'utc_datetime', storage => 'naive_utc'}},
            associations => {attendees => {queryable => 'attendee', owner_key => 'id', related_key => 'event_id'}}),
        schemas => {attendee => relation('attendees', {id => 'integer', event_id => 'integer', label => 'string'}),
            order => relation('orders', {id => 'integer', total => 'decimal'})},
        joins => {attendees => {type => 'left'}}};
}
my %fault = (
    items_on_string   => sub { $_[0]{source}{columns}{name}{items} = 'string' },
    items_unknown     => sub { $_[0]{source}{columns}{tags}{items} = 'blob' },
    storage_wrong     => sub { $_[0]{source}{columns}{name}{storage} = 'naive_utc' },
    storage_value     => sub { $_[0]{source}{columns}{seen}{storage} = 'local' },
    missing_column    => sub { push @{ $_[0]{schemas}{attendee}{fields} }, 'missing' },
    field_not_string  => sub { push @{ $_[0]{schemas}{order}{fields} }, {} },
    type_ref          => sub { $_[0]{schemas}{order}{columns}{total}{type} = ['decimal'] },
    text_case_bad     => sub { $_[0]{source}{columns}{name}{text_case} = 'title' },
    text_case_number  => sub { $_[0]{schemas}{order}{columns}{total}{text_case} = 'upper' },
    unknown_key       => sub { $_[0]{surprise} = 1 },
    components_bad    => sub { $_[0]{components} = [] },
    source_no_fields  => sub { $_[0]{source}{fields} = [] },
    join_unknown      => sub { $_[0]{joins}{nowhere} = {type => 'left'} },
    description_bad   => sub { $_[0]{source}{columns}{name}{description} = {} },
);
my @cases = (
    [
        ['items_on_string', 'storage_wrong'],
        {class => 'Selecto::Error', code => 'invalid_domain', details => {field => 'name'}, message => 'source column name declares items but is not an array'},
        ['source.columns.name.items', 'source.columns.name.storage'],
    ],
    [
        ['field_not_string', 'missing_column'],
        {class => 'Selecto::Error', code => 'invalid_domain', details => {}, message => 'missing column missing'},
        ['schemas.attendee.columns.missing', 'schemas.order.fields.2'],
    ],
    [
        ['text_case_number', 'type_ref'],
        {class => 'Selecto::Error', code => 'invalid_domain', details => {}, message => 'column total type must be a non-null scalar'},
        ['schemas.order.columns.total'],
    ],
    [
        ['items_unknown', 'storage_value', 'text_case_bad'],
        {class => 'Selecto::Error', code => 'invalid_domain', details => {field => 'tags'}, message => 'source column tags items must be one of boolean, date, decimal, integer, string, uuid'},
        ['source.columns.name', 'source.columns.seen.storage', 'source.columns.tags.items'],
    ],
    [
        ['field_not_string', 'missing_column', 'type_ref'],
        {class => 'Selecto::Error', code => 'invalid_domain', details => {}, message => 'missing column missing'},
        ['schemas.attendee.columns.missing', 'schemas.order.columns.total', 'schemas.order.fields.2'],
    ],
    [
        ['components_bad', 'unknown_key'],
        {class => 'Selecto::Error', code => 'unknown_domain_key', details => {keys => ['surprise'], path => ['surprise']}, message => 'unknown keys in domain'},
        ['components', 'surprise'],
    ],
    [
        ['description_bad', 'text_case_bad'],
        {class => 'Selecto::Error', code => 'invalid_domain', details => {field => 'name'}, message => 'column text_case must be uppercase or lowercase'},
        ['source.columns.name'],
    ],
    [
        ['join_unknown', 'missing_column'],
        {class => 'Selecto::Error', code => 'invalid_domain', details => {}, message => 'missing column missing'},
        ['schemas.attendee.columns.missing'],
    ],
    [
        ['items_on_string', 'source_no_fields'],
        {class => 'Selecto::Error', code => 'invalid_domain', details => {field => 'name'}, message => 'source column name declares items but is not an array'},
        ['', 'source.columns.name.items'],
    ],
);

for my $case (@cases) {
    my ( $faults, $first, $paths ) = @$case;
    my $document = sub { my $doc = base(); $fault{$_}->($doc) for @$faults; $doc };
    my $label = join ' + ', @$faults;
    my $error = eval { Selecto::Domain->parse( $document->() ); undef } // $@;
    is_deeply blessed($error)
      ? { class => ref($error), code => $error->code, message => $error->message, details => $error->details }
      : { died => "$error" }, $first, "$label: a load raises the first error";
    my $report = Selecto::Domain->check( $document->() );
    is_deeply [ map { join '.', @{ $_->{path} } } @{ $report->{errors} } ], $paths, "$label: a check reports every finding";
}

# The finding path is built only for a check, so an ordinary construction no
# longer reads field_path (a private argument) and an odd one is not an error.
for my $field_path ( 'bogus', {}, \'s' ) {
    my $label = ref($field_path) || $field_path;
    my %args  = ( name => 'X', table => 't', field_path => $field_path );
    ok eval { Selecto::Domain->new( %args, fields => { id => 'integer' } ) }, "field_path $label: a domain builds";
    my $error = eval { Selecto::Domain->new( %args, fields => { id => 'integer', 'Bad Name' => 'string' } ); undef } // $@;
    is_deeply blessed($error) ? [ ref($error), $error->code ] : ["$error"], [ 'Selecto::Error', 'invalid_identifier' ],
      "field_path $label: a bad field raises the normal error";
}

done_testing;
