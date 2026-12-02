package Selecto::Telemetry::Record;
use 5.034;
use strict;
use warnings;
use Storable qw(dclone);
use Scalar::Util qw(weaken);
# A blessed closure encapsulates the record. Every referenced return value is
# detached; even invoking the coderef directly cannot expose private storage.
sub _snapshot {
    my ($class, $record, $owner) = @_;
    return $owner->{snapshot_guard} if ref($owner) && $owner->{snapshot_guard};
    $record = dclone($record) unless $owner;
    my $self = bless sub {
        my ($key, $attribute) = @_;
        my $v = !defined($key) ? $record
          : $key eq 'attribute' ? $record->{attributes}{$attribute}
          : $record->{$key};
        return ref($v) ? dclone($v) : $v;
    }, $class;
    if (ref($owner)) {
        $owner->{snapshot_guard} = $self;
        weaken($owner->{snapshot_guard});
    }
    return $self;
}
sub to_hash { $_[0]->() }
for my $key (qw(record_type role name kind trace_id span_id parent_span_id state status start_time_unix_seconds duration_seconds instrument unit value attributes events links)) {
    no strict 'refs';
    *{$key} = sub { $_[0]->($key) };
}
sub attribute { $_[0]->('attribute',$_[1]) }
1;
