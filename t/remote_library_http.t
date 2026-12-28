use 5.034;
use strict;
use warnings;
use Test::More;
use Test::Mojo;
use Mojolicious;
use Mojo::File qw(path);
use JSON::PP   qw(decode_json);
use Storable qw(dclone);
use DBI;
use Selecto;
use Selecto::API::RemoteQuery;
use lib 't/lib';
use TestPostgreSQL;

my $cases = decode_json( path('t/fixtures/remote_library_http.json')->slurp );
my $contract =
  decode_json( path('t/fixtures/remote_library_domain.json')->slurp );
my $picker_contract = dclone($contract);
$picker_contract->{query_library}{segment_picker_groups} = {
    region => { label => 'Region', default => 'north', choices => [
      {segment => 'north', label => 'North'}, {segment => 'south', label => 'South'}
    ] }
};
for my $backend (qw(sqlite postgresql)) {
    subtest "real HTTP library reads on $backend" => sub {
        plan skip_all => 'PostgreSQL test URL not configured'
          if $backend eq 'postgresql' && !TestPostgreSQL->configured;
        my $dbh =
          $backend eq 'postgresql'
          ? TestPostgreSQL->connect
          : DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
            { RaiseError => 1, PrintError => 0 } );
        $dbh->do(
'CREATE TEMP TABLE remote_library_items(id INTEGER, tenant_id INTEGER, name TEXT, region TEXT, day DATE, secret TEXT, no_filter TEXT, no_sort TEXT, no_group TEXT)'
        );
        $dbh->do(
q{INSERT INTO remote_library_items VALUES(1,1,'Alpha','North','2026-03-14','hidden','x','x','x'),(2,1,'Beta','North','2026-03-15','hidden','x','x','x'),(3,1,'Gamma','South','2026-03-14','hidden','x','x','x'),(4,2,'Other','West','2026-03-14','hidden','x','x','x')}
        );
        my $domain = Selecto::Domain->parse( $contract, strict => 1 );
        my $adapter =
          Selecto->adapter( $backend => dbh => $dbh, temporary_relations => 1 );
        my $engine = Selecto::Engine->new(
            domain  => $domain,
            adapter => $adapter,
            scope   => { tenant => 1 }
        );
        my $host = Selecto::API::RemoteQuery->new(
            base_path      => '/api/items',
            publish_domain => 1
        );
        my $app = Mojolicious->new;
        $app->log->level('error');
        $app->routes->any('/*request_path')->to(
            cb => sub {
                my ($c) = @_;
                my $r = $host->request(
                    $engine,
                    {
                        method       => $c->req->method,
                        path         => $c->req->url->path->to_string,
                        content_type => $c->req->headers->content_type,
                        body         => $c->req->json
                    }
                );
                $c->res->headers->content_type( $r->{content_type}
                      // 'application/json' );
                $c->render( status => $r->{status}, data => $r->{body} );
            }
        );

        # Test::Mojo's embedded daemon binds a loopback TCP listener; every
        # request below traverses HTTP parsing, JSON encoding and native DB I/O.
        my $t    = Test::Mojo->new($app);
        my $post = sub {
            my ($query) = @_;
            $t->post_ok(
                '/api/items/query' => json => {
                    format         => 'selecto.remote-query',
                    format_version => 1,
                    query          => $query
                }
            );
            return $t->tx->res->json;
        };
        for my $c (@$cases) {
            subtest $c->{name} => sub {
                my $current = dclone($c->{picker} ? $picker_contract : $contract);
                $engine = Selecto::Engine->new(domain => Selecto::Domain->parse($current, strict => 1), adapter => $adapter, scope => {tenant => 1});
                my $r = $post->( $c->{query} );
                $t->status_is( $c->{status} );
                is_deeply $r->{data}{rows}, $c->{rows}, 'native governed rows'
                  if exists $c->{rows};
                is $r->{meta}{as_of}, $c->{as_of}, 'read clock echoed'
                  if exists $c->{as_of};
                if ( $c->{status} >= 400 ) {
                    ok defined($c->{code}), 'negative fixture declares a code';
                    is $r->{error}{code}, $c->{code}, 'wire error code';
                    is_deeply $r->{error}{details}, {}, 'safe refusal';
                    unlike $t->tx->res->body, qr/SELECT /, 'no SQL disclosure';
                }
            };
        }
        subtest 'v3 refuses query_library projections referencing hidden fields at load time' => sub {
            my $bad = dclone($contract);
            $bad->{query_library}{projections}{private} = { fields => ['secret'] };
            my $err = eval { Selecto::Domain->parse( $bad, strict => 1 ); undef } // $@;
            is $err && $err->code, 'invalid_domain', 'hidden projection refused at load time';
            is $err && $err->details->{reason}, 'hidden_field_used', 'reports hidden_field_used';
        };
        subtest 'trusted scope cannot be replaced by named intent' => sub {
            $engine = Selecto::Engine->new(
                domain  => $domain,
                adapter => $adapter,
                scope   => { tenant => 2 }
            );
            is_deeply $post->( { projection => 'identity' } )->{data}{rows},
              [ [ 4, 'Other' ] ], 'fresh host scope applies';
            $engine =
              Selecto::Engine->new( domain => $domain, adapter => $adapter );
            my $denied = $post->( { projection => 'identity' } );
            $t->status_is(403);
            is $denied->{error}{code}, 'operation_forbidden', 'scope refusal code';
        };
        subtest 'discovery publishes admitted flat grammar' => sub {
            $engine = Selecto::Engine->new(
                domain  => $domain,
                adapter => $adapter,
                scope   => { tenant => 1 }
            );
            $t->get_ok('/api/items/openapi.json')->status_is(200);
            my $body = $t->tx->res->body;
            my $q = $t->tx->res->json->{paths}{'/api/items/query'}{post}{requestBody}{content}{'application/json'}{schema}{properties}{query};
            is_deeply $q->{not}, {required => ['ordering', 'order_by']}, 'exclusive ordering schema';
            my $clock = $q->{properties}{as_of}{anyOf}[0];
            is $clock->{maxLength}, 45, 'clock bound';
            like '2026-03-14T12:00:00.123456789+01:00', qr/$clock->{pattern}/, 'clock grammar';
            is_deeply $q->{properties}{as_of}{anyOf}[1],
                {type => 'string', enum => Selecto::AsOf->tokens}, 'symbolic clock advertisement';
            my $rules = $q->{properties}{filters}{items}{allOf};
            is_deeply $rules->[0], {if => {properties => {op => {enum => ['is_null','is_not_null']}}, required => ['op']}, then => {not => {required => ['value']}}, else => {required => ['value']}}, 'filter value presence schema';
            my $period = $rules->[1]{then}{properties}{value};
            like '2026-03-14 12:00', qr/$period->{pattern}/, 'period grammar';
            unlike '2026-03-14T12:00:00', qr/$period->{pattern}/, 'period forbids seconds';
            like $body, qr/"$_"/, "published $_"
              for
              qw(projection view segments parameters ordering group_by as_of on);
        };
        undef $t;
        undef $app;
        $dbh->disconnect;
    };
}
done_testing;
