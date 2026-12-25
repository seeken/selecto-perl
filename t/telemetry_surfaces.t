use 5.034;
use strict;
use warnings;
use Test::More;
use Storable qw(dclone);
use lib 't/lib';
use TestSelecto;
use Selecto;
use Selecto::Telemetry;
use Selecto::API;
use Selecto::API::Explorer;
use Selecto::API::EngineHandler;
plan skip_all => 'optional SQLite absent'
  unless eval { require DBD::SQLite; 1 };
my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', undef, undef,
    { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
$dbh->do('CREATE TABLE sample (id INTEGER PRIMARY KEY, name TEXT)');
$dbh->do(
q{INSERT INTO sample VALUES (1,'private-row'),(2,'private-row'),(3,'private-row')}
);
my $domain = TestSelecto::writable_domain(
    name   => 'sample',
    table  => 'sample',
    fields => { id => 'integer', name => 'string' },
    bulk   => 1
);
$domain = Selecto::Domain->parse(
    {
        %{ $domain->contract },
        domain_version     => '1.0.0',
        domain_fingerprint => $domain->fingerprint
    },
    strict => 1
);
my @r;
my $t = Selecto::Telemetry->new(
    capture_query_text => 1,
    observer           => sub { push @r, $_[0]->to_hash }
);
my $e = Selecto::Engine->new(
    domain    => $domain,
    adapter   => Selecto->adapter( sqlite => dbh => $dbh ),
    telemetry => $t
);
my $q = $e->query->select('id')->where( Selecto::Expression->eq( 'id', 1 ) );
$e->all($q);
my @exec = grep {
         $_->{record_type} eq 'span'
      && $_->{state} eq 'ended'
      && $_->{role} eq 'execute'
} @r;
ok( exists( $exec[0]{attributes}{'db.query.text'} ),
    'opted-in narrow native compiler proof emits placeholder SQL' );
unlike(
    exists( $exec[0]{attributes}{'db.query.text'} )
    ? $exec[0]{attributes}{'db.query.text'}
    : '',
    qr/private-row/,
    'text excludes values'
);
@r = ();
$e->all( $q->limit(1) );
@exec = grep {
         $_->{record_type} eq 'span'
      && $_->{state} eq 'ended'
      && $_->{role} eq 'execute'
} @r;
ok( !exists( $exec[0]{attributes}{'db.query.text'} ),
    'unproven caller limit text omitted' );
@r = ();
my $command = Selecto::Write::Command->new(
    operation      => 'update',
    relation       => 'sample',
    assignments    => { name => 'private-change' },
    predicate      => Selecto::Expression->eq( 'id', 1 ),
    expected_count => 1
);
$e->execute_write($command);
my @writes = grep {
         $_->{record_type} eq 'span'
      && $_->{state} eq 'ended'
      && $_->{role} eq 'write_execute'
} @r;
is( $writes[0]{attributes}{'selecto.write.result'},
    'committed', 'native owned transaction proves commit' );
ok(
    !grep( $_->{record_type} eq 'metric' && $_->{name} eq 'selecto.rows', @r ),
    'affected rows never become read rows'
);
@r = ();
my $api     = Selecto::API->new( domain => $domain, telemetry => $t );
my $handler = Selecto::API::EngineHandler->new;
my $request = {
    method  => 'POST',
    path    => '/api/v1/selecto/query',
    scheme  => 'https',
    headers =>
      { traceparent => '00-' . ( '1' x 32 ) . '-' . ( '2' x 16 ) . '-01' },
    body => { select => ['id'], limit => 2 }
};
my $response = $api->request( $request,
    { query => sub { [ 'ok', $handler->query( $e, $_[0] ) ] } } );
is( $response->{status}, 200, 'instrumented API read succeeds' );
my @ops = grep {
         $_->{record_type} eq 'span'
      && $_->{state} eq 'ended'
      && $_->{role} eq 'operation'
} @r;
is( scalar @ops,                         1, 'API reuses one operation' );
is( $ops[0]{attributes}{'selecto.rows'}, 2, 'API excludes lookahead row' );
is(
    $ops[0]{attributes}{'selecto.bytes'},
    length( $response->{body} ),
    'encoded body accounting excludes framing'
);
my @http = grep {
         $_->{record_type} eq 'span'
      && $_->{state} eq 'ended'
      && $_->{role} eq 'http_server'
} @r;
is( $http[0]{trace_id}, '1' x 32, 'API extracts HTTP trace' );
is( $http[0]{attributes}{'http.route'},
    '/api/v1/selecto/query', 'bounded route template' );
is( $ops[0]{attributes}{'selecto.surface'}, 'api', 'API surface inherited' );
@r = ();
my $explorer = Selecto::API::Explorer->new(
    telemetry   => $t,
    id          => 'sample',
    label       => 'Sample',
    publication => 'synthetic',
    clock       => '2026-12-01T00:00:00Z'
);
my $bad = $explorer->request(
    $e,
    {
        method => 'POST',
        path   => '/api/v1/selecto/explorer-query',
        body   => { unexpected => 1 }
    }
);
@ops = grep {
         $_->{record_type} eq 'span'
      && $_->{state} eq 'ended'
      && $_->{role} eq 'operation'
} @r;
is( scalar @ops, 1, 'Explorer validation refusal gets operation' );
is( $ops[0]{attributes}{'selecto.surface'}, 'explorer', 'Explorer surface' );
is( $ops[0]{attributes}{'selecto.outcome'},
    'rejected', 'Explorer refusal bounded' );
@r = ();
my $conflict = Selecto::Write::Command->new(
    operation      => 'update',
    relation       => 'sample',
    assignments    => { name => 'private-conflict' },
    predicate      => Selecto::Expression->eq( 'id', 1 ),
    expected_count => 2
);
eval { $e->execute_write($conflict) };
my @refused = grep {
         $_->{record_type} eq 'span'
      && $_->{state} eq 'ended'
      && $_->{role} eq 'write_execute'
} @r;
is( $refused[0]{attributes}{'selecto.write.result'},
    'rejected',
    'rolled-back cardinality refusal uses legal rejected lifecycle' );
is( $refused[0]{attributes}{'selecto.outcome'},
    'rejected', 'conflict outcome remains rejected' );
done_testing;
