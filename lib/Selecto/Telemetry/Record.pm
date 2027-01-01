package Selecto::Telemetry::Record;
use 5.034;
use strict;
use warnings;
use Storable     qw(dclone);
use Scalar::Util qw(weaken);

# A blessed closure encapsulates the record. Every referenced return value is
# detached; even invoking the coderef directly cannot expose private storage.
sub _snapshot {
    my ( $class, $record, $owner ) = @_;
    return $owner->{snapshot_guard} if ref($owner) && $owner->{snapshot_guard};
    $record = dclone($record) unless $owner;
    my $self = bless sub {
        my ( $key, $attribute ) = @_;
        my $v =
            !defined($key)      ? $record
          : $key eq 'attribute' ? $record->{attributes}{$attribute}
          :                       $record->{$key};
        return ref($v) ? dclone($v) : $v;
    }, $class;
    if ( ref($owner) ) {
        $owner->{snapshot_guard} = $self;
        weaken( $owner->{snapshot_guard} );
    }
    return $self;
}
sub to_hash                 { $_[0]->() }
sub record_type             { $_[0]->('record_type') }
sub role                    { $_[0]->('role') }
sub name                    { $_[0]->('name') }
sub kind                    { $_[0]->('kind') }
sub trace_id                { $_[0]->('trace_id') }
sub span_id                 { $_[0]->('span_id') }
sub parent_span_id          { $_[0]->('parent_span_id') }
sub state                   { $_[0]->('state') }
sub status                  { $_[0]->('status') }
sub start_time_unix_seconds { $_[0]->('start_time_unix_seconds') }
sub duration_seconds        { $_[0]->('duration_seconds') }
sub instrument              { $_[0]->('instrument') }
sub unit                    { $_[0]->('unit') }
sub value                   { $_[0]->('value') }
sub attributes              { $_[0]->('attributes') }
sub events                  { $_[0]->('events') }
sub links                   { $_[0]->('links') }
sub attribute               { $_[0]->( 'attribute', $_[1] ) }
1;
