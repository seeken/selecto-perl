use 5.034;
use strict;
use warnings;
use Test::More;
use Selecto::Telemetry;
use JSON::PP     ();
use Selecto::Telemetry::SQLProof;
use Selecto::Engine;
use Selecto::PostgreSQL;
use lib 't/lib';
use TestSelecto;
use Scalar::Util qw(refaddr);

my @records;
my $t = Selecto::Telemetry->new(
    observer => sub {
        my ($r) = @_;
        isa_ok($r, 'Selecto::Telemetry::Record');
        push @records, $r;
        my $hash = $r->to_hash;
        $hash->{name} = 'changed';
        $hash->{attributes}{'selecto.surface'} = 'changed';
        push @{ $hash->{events} }, {};
        my $attrs = $r->attributes;
        $attrs->{'selecto.surface'} = 'changed again';
        is($r->attribute('selecto.surface'), 'library', 'getter copy is detached');
        my $direct = $r->();
        $direct->{name} = 'changed via coderef';
        isnt($r->name, 'changed via coderef', 'coderef also returns a detached copy');
        die "observer failed\n";
    }
);
is( $t->run( cache_lookup => {}, sub { $_[0]->cache('hit'); 42 } ),
    42, 'throwing observer leaves caller result intact' );
my @spans = grep { $_->record_type eq 'span' } @records;
is( scalar @spans, 2, 'start and stop delivered despite observer failures' );
is( $spans[0]->state, 'open', 'retained start stays open' );
is( scalar @{ $spans[0]->events }, 0, 'retained start does not gain later events' );
is( $spans[1]->events->[0]{attributes}{'selecto.cache.result'}, 'hit', 'nested stop attributes unchanged' );
my $events = $spans[1]->events;
$events->[0]{measurements}{count} = 99;
is( $spans[1]->events->[0]{measurements}{count}, 1, 'nested event getter returns a fresh copy' );
ok(!defined Selecto::Telemetry->current, 'context restored after observer failures');

# Each record mutator must detach when a previous version was retained, even
# when mutation is reentrant from inside the observer itself.
my @mutations = (
    [domain => sub { $_[0]->domain('synthetic', 'sha256:' . 'a' x 64) }],
    [shape => sub { $_[0]->shape('aggregate') }],
    [database => sub { $_[0]->database('postgresql', 'SELECT') }],
    [fail => sub { $_[0]->fail(outcome => 'timeout', budget_exhausted => 1) }],
    [delivered => sub { $_[0]->delivered(2, 3) }],
    [cache => sub { $_[0]->cache('hit') }],
    [write_result => sub { $_[0]->write_result('execute', 'committed') }],
    [http_status => sub { $_[0]->http_status(503) }],
    [rpc_error => sub { $_[0]->rpc_error(-32602) }],
    [finish => sub { $_[0]->finish }],
);
for my $mutation (@mutations) {
    subtest $mutation->[0] => sub {
        my ($span, $first, $before);
        my $hook = Selecto::Telemetry->new(observer => sub {
            my ($r, $phase) = @_;
            return unless $phase eq 'start';
            $first = $r;
            $before = $r->to_hash;
            $mutation->[1]->($span);
            is_deeply($r->to_hash, $before, 'reentrant mutation preserves snapshot');
        });
        $span = $hook->start('operation');
        $span->publish;
        $mutation->[1]->($span);
        is_deeply($first->to_hash, $before, 'later mutation preserves snapshot');
        my $copy = $first->to_hash;
        $copy->{attributes} = {};
        is_deeply($first->to_hash, $before, 'second consumer sees intact snapshot');
    };
}

# SQL proof enrichment and ambient-context links also detach nested data.
my $query_engine = Selecto::Engine->new(domain => TestSelecto::writable_domain(name => 'sample', table => 'sample', fields => {id => 'integer'}),
    adapter => Selecto::PostgreSQL->new(dbh => TestSelecto::DBH->new));
my $query = $query_engine->query->select('id');
my $proof = Selecto::Telemetry::SQLProof->compile($query_engine->domain, $query,
    $query_engine->compile($query));
my @query_records;
my $query_hook = Selecto::Telemetry->new(capture_query_text => 1, observer => sub {push @query_records, $_[0]});
$query_hook->run(execute => {}, sub { $_[0]->query_text($proof) });
ok(!defined $query_records[0]->attribute('db.query.text'), 'retained start has no later SQL proof');
is($query_records[1]->attribute('db.query.text'), $proof->text, 'terminal contains admitted SQL proof');
my @link_records;
my $link_hook = Selecto::Telemetry->new(observer => sub {push @link_records, $_[0]});
Selecto::Telemetry->with_context({trace_id => 'a' x 32, span_id => 'b' x 16, flags => '01'}, sub {
    $link_hook->run(mcp_tool_call => {parent => {trace_id => 'c' x 32, span_id => 'd' x 16, flags => '01'}}, sub {});
});
my $links = $link_records[0]->links;
$links->[0]{trace_id} = 'changed';
is($link_records[0]->links->[0]{trace_id}, 'a' x 32, 'link accessor copies nested data');

# No retention must leave no ownership cycle or stale snapshot guard.
my $discard = Selecto::Telemetry->new(observer => sub {});
my $unretained = $discard->start('operation');
my $original = $unretained->{record};
$unretained->publish;
ok(!$unretained->{snapshot_guard}, 'discarded snapshot releases weak guard');
$unretained->shape('detail');
is(refaddr($unretained->{record}), refaddr($original), 'unobserved version needs no copy');

# Fill the entropy cache before forking: child must discard inherited bytes.
Selecto::Telemetry->id(16);
pipe( my $reader, my $writer ) or die 'pipe failed';
my $pid = fork;
die 'fork failed' unless defined $pid;
if ( !$pid ) {
    close $reader;
    print {$writer} Selecto::Telemetry->id(16);
    close $writer;
    require POSIX;
    POSIX::_exit(0);
}
close $writer;
my $parent_id = Selecto::Telemetry->id(16);
my $child_id  = do { local $/; <$reader> };
close $reader;
waitpid( $pid, 0 );
is( $?, 0, 'child generated entropy successfully' );
like( $child_id, qr/\A[0-9a-f]{32}\z/, 'child ID has the required shape' );
isnt( $child_id, $parent_id, 'fork does not reuse cached entropy' );
my %ids;
$ids{ Selecto::Telemetry->id(16) }++ for 1 .. 1000;
is( scalar keys %ids, 1000, 'IDs stay distinct across entropy refills' );

my @boolean_records;
my $budget = Selecto::Telemetry->new(observer => sub {
    my ($r) = @_;
    return unless defined $r->attribute('selecto.budget.exhausted');
    push @boolean_records, $r;
    my $b = $r->attribute('selecto.budget.exhausted');
    $$b = 0;
    my $a = $r->attributes;
    ${$a->{'selecto.budget.exhausted'}} = 0;
});
$budget->operation({}, sub {
    $_[0]->fail(outcome => 'timeout', type => 'timeout', budget_exhausted => 1);
    42;
});
is(scalar @boolean_records, 2, 'boolean appears in terminal span and metric');
ok($boolean_records[0]->attribute('selecto.budget.exhausted')
 && $boolean_records[1]->attribute('selecto.budget.exhausted'), 'boolean getter copies cannot change records');
ok(JSON::PP::true, 'JSON boolean singleton remains unchanged');
done_testing;
