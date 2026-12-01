use 5.034;
use strict;
use warnings;
use Test::More;
use Storable qw(dclone);
use JSON::PP ();
use lib 't/lib';
use TestSelecto;
use Selecto::Engine;
use Selecto::PostgreSQL;
use Selecto::Telemetry;
use Selecto::Telemetry::Projection;
my ( @records, @audit );
my $t = Selecto::Telemetry->new(
    observer => sub { push @records, dclone( $_[0] ) },
    audit    => sub { push @audit,   dclone( $_[0] ) }
);
my $parent = Selecto::Telemetry->extract(
    {
        traceparent => '00-' . ( '1' x 32 ) . '-' . ( '2' x 16 ) . '-00',
        tracestate  => 'a=b'
    }
);
ok( $parent, 'valid remote context' );
is( $parent->{flags}, '00', 'unsampled honored' );

for my $v (
    'ff-' . ( '1' x 32 ) . '-' . ( '2' x 16 ) . '-01',
    '00-' . ( '0' x 32 ) . '-' . ( '2' x 16 ) . '-01',
    '00-' . ( '1' x 32 ) . '-' . ( '2' x 16 ) . '-01-extra',
    ['duplicate']
  )
{
    ok( !Selecto::Telemetry->extract( { traceparent => $v } ),
        'invalid context ignored' );
}
my $future = Selecto::Telemetry->extract(
    {
            traceparent => '01-'
          . ( '1' x 32 ) . '-'
          . ( '2' x 16 )
          . '-01-extension'
    }
);
ok( $future, 'future version extension accepted' );
my $badstate = Selecto::Telemetry->extract(
    {
        traceparent => '00-' . ( '1' x 32 ) . '-' . ( '2' x 16 ) . '-01',
        tracestate  => 'a=1,a=2'
    }
);
ok(
    $badstate && !exists( $badstate->{tracestate} ),
    'invalid state dropped without losing parent'
);
my $sentinel = {%$parent};
Selecto::Telemetry->with_context(
    $parent,
    sub {
        my $r = $t->operation(
            {},
            sub {
                my ($op) = @_;
                my $map = {};
                Selecto::Telemetry->inject_mcp($map);
                is(
                    $map->{_meta}{traceparent},
                    '00-' . ( '1' x 32 ) . '-' . $op->{record}{span_id} . '-00',
                    'outbound active context'
                );
                $op->delivered( 1, undef );
                42;
            }
        );
        is( $r, 42, 'return preserved' );
        is_deeply( Selecto::Telemetry->current,
            $sentinel, 'scope restored after success' );
        eval {
            $t->operation( {}, sub { die "private error\n" } );
        };
        is( $@, "private error\n", 'exception preserved' );
        is_deeply( Selecto::Telemetry->current,
            $sentinel, 'scope restored after exception' );
    }
);
ok( !defined Selecto::Telemetry->current, 'outer context restored' );
ok(
    !grep( $_->{record_type} eq 'span', @records ),
    'unsampled exports metrics independently'
);
my $mutations = 0;
my $immutable = Selecto::Telemetry->new(
    observer => sub {
        my ($r) = @_;
        for my $try (
            sub { $r->{attributes}{'selecto.surface'} = 'bad' },
            sub { push @{ $r->{events} }, {} },
            sub { $r->{name} = 'bad' }
          )
        {
            eval { $try->() };
            $mutations++ if $@;
        }
    }
);
$immutable->operation( {}, sub { 7 } );
is( $mutations, 9, 'start/end/metric snapshots reject nested mutation' );
my $throwing =
  Selecto::Telemetry->new( observer => sub { die 'observer failure' } );
is( $throwing->operation( {}, sub { 99 } ), 99, 'observer failures isolated' );
@records = ();
my $dbh = TestSelecto::DBH->new(
    { rows => [ [ 1, 'sample' ] ], types => [qw(int4 text)] } );
my $domain = TestSelecto::people_domain();
my $engine = Selecto::Engine->new(
    domain          => $domain,
    adapter         => Selecto::PostgreSQL->new( dbh => $dbh ),
    telemetry       => $t,
    telemetry_audit => {
        actor_ref   => 'opaque-actor',
        audit_id    => 'audit-1',
        occurred_at => '2026-12-01T00:00:00Z'
    }
);
my $q = $engine->query->select( 'id', 'name' )
  ->where( Selecto::Expression->eq( 'id', 'private-parameter' ) );
my $result = $engine->all($q);
is_deeply(
    $result->{rows},
    [ [ 1, 'sample' ] ],
    'instrumented engine result preserved'
);
my @ended =
  grep { $_->{record_type} eq 'span' && $_->{state} eq 'ended' } @records;
is_deeply(
    [ map { $_->{role} } @ended ],
    [qw(compile execute transform operation)],
    'real engine stages end in order'
);
is( $ended[-1]{attributes}{'selecto.rows'}, 1, 'delivered rows counted' );
is( scalar @audit, 1, 'one independent audit attempt' );
is_deeply(
    $audit[0]{validated_intent}{filters},
    [ { field => 'id', operator => 'eq' } ],
    'audit records field and operator without operands'
);
unlike(
    JSON::PP->new->encode( \@records ),
    qr/private-parameter|opaque-actor|sample"/,
    'no values or actor reach telemetry'
);
@records = ();
eval { $engine->all( { invalid => 1 } ) };
ok( $@, 'validation failure preserved' );
@ended =
  grep { $_->{record_type} eq 'span' && $_->{state} eq 'ended' } @records;
is_deeply( [ map { $_->{role} } @ended ],
    ['operation'], 'no compile span for validation refusal' );
is( $ended[0]{attributes}{'error.type'},
    'internal', 'unclassified runtime exception stays bounded' );
@records = ();
@audit   = ();
push @{ $dbh->{specs} },
  { rows => [ [ 1, 'sample' ] ], types => [qw(int4 text)] };
my $stream   = $engine->stream($q);
my $open_ctx = Selecto::Telemetry->current;
ok( !defined $open_ctx, 'stream handle restores context' );
is_deeply( $stream->next, [ 1, 'sample' ], 'stream delivers row' );
$stream->close;
@ended = grep {
         $_->{record_type} eq 'span'
      && $_->{state} eq 'ended'
      && $_->{role} eq 'stream'
} @records;
is( scalar @ended, 1, 'one stream terminal' );
is( $ended[0]{attributes}{'selecto.stream.result'},
    'cancelled', 'explicit close cancels' );
is( $audit[0]{rows}, 1, 'partial stream audit counts delivered rows' );
my $bound;
$t->operation(
    {},
    sub {
        my $current = Selecto::Telemetry->current;
        $bound = Selecto::Telemetry->bind(
            sub {
                is_deeply( Selecto::Telemetry->current,
                    $current, 'bound callback retains captured context' );
            }
        );
    }
);
$bound->();
ok( !defined Selecto::Telemetry->current, 'bound callback restores caller' );
my @phases;
my $lifecycle = Selecto::Telemetry->new(
    observer => sub { push @phases, $_[1] if $_[0]{record_type} eq 'span' } );
eval {
    $lifecycle->operation( {}, sub { die "original failure\n" } );
};
is_deeply( \@phases, [qw(start exception)],
    'lifecycle distinguishes raised failure from returned failure' );
@phases = ();
$lifecycle->operation(
    {},
    sub {
        $_[0]->fail( outcome => 'error', type => 'query', category => 'query' );
        return { error => 1 };
    }
);
is_deeply( \@phases, [qw(start stop)], 'returned errors terminate with stop' );
@records = ();
@audit   = ();
push @{ $dbh->{specs} },
  { rows => [ [ 1, 'sample' ] ], types => [qw(int4 text)] };
{ my $abandoned = $engine->stream($q); $abandoned->next; }
ok(
    !grep( $_->{record_type} eq 'span'
          && $_->{role} eq 'stream'
          && $_->{state} eq 'ended',
        @records ),
    'destructor does not invent abandoned stream terminal'
);
is( scalar(@audit), 0, 'abandonment does not invent read audit' );
my $aggregate = Selecto::Telemetry::Projection->query( $domain,
    $engine->query->select( Selecto::Expression->true_count('active') ) );
is( $aggregate->{shape}, 'aggregate', 'boolean aggregate has aggregate shape' );
is_deeply(
    $aggregate->{aggregates},
    [ { function => 'other', field => 'active' } ],
    'nonportable aggregate function uses bounded other'
);
my $count_projection = Selecto::Telemetry::Projection->query( $domain,
    $engine->query->select( Selecto::Expression->count ) );
is_deeply(
    $count_projection->{aggregates},
    [ { function => 'count', field => '*' } ],
    'compiler-owned count wildcard is value-free'
);
my $negated = Selecto::Telemetry::Projection->query(
    $domain,
    $engine->query->select('id')->where(
        Selecto::Expression->not(
            Selecto::Expression->eq( 'id', 'private-operand' )
        )
    )
);
is_deeply(
    $negated->{filters},
    [ { field => 'id', operator => 'eq' } ],
    'negated filter preserves field/operator without operand'
);
done_testing;
