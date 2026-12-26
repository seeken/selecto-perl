use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use JSON::PP ();
use Selecto;
use Selecto::API::EngineHandler;
use Selecto::API::Explorer;
use Selecto::API::Spa;
use Selecto::BoundedQuery;
use Selecto::Telemetry;
use lib 't/lib';
use TestPostgreSQL;
use TestReadClock;

# Host code that Selecto calls during a read (a member builder, a telemetry
# observer) may run reads of its own on the same adapter. Each must answer as
# it does on its own, and must not change the read around it.

my $x    = 'Selecto::Expression';
my $json = JSON::PP->new->canonical->allow_nonref->allow_blessed->convert_blessed;

for my $backend (qw(postgresql duckdb)) {
    subtest $backend => sub {
        plan skip_all => 'SELECTO_PERL_TEST_POSTGRES_URL is not configured'
          if $backend eq 'postgresql' && !TestPostgreSQL->configured;
        plan skip_all => 'DBD::DuckDB unavailable'
          if $backend eq 'duckdb' && !eval {require DBD::DuckDB; 1};
        my $postgresql = $backend eq 'postgresql';
        my $db = TestReadClock::connect($backend);
        TestReadClock::setup($db);
        $db->do("SET TIME ZONE 'Asia/Tokyo'");
        $db->do('UPDATE pf_clock SET day = CURRENT_DATE WHERE id = 4');
        my $role = "clock_nested_reader_$$";
        $db->do($_) for $postgresql ? ("CREATE ROLE $role", "GRANT SELECT ON pf_clock TO $role") : ();
        my %context = (role => $role, settings => {TimeZone => 'America/New_York'});

        # What the host code called at $where runs, and the answers it got.
        my ($e, $where, @nested, %got);
        my $host = sub {
            my ($here, $engine) = @_;
            return if ($where // '') ne $here;
            my $resume = $where;
            $where = undef;
            push @{$got{$_->[0]}}, eval {$_->[1]->($engine)} // "error: $@" for @nested;
            $where = $resume;
            return;
        };
        my $build    = sub {$host->(builder => $_[0]); $_[0]->query->select('id')};
        my $contract = $json->decode($json->encode(TestReadClock::domain()->contract));
        $contract->{$_->[0]} = $_->[1] for ['domain_version', '1'], ['domain_fingerprint', 'sha256:nested'], ['query_members', {
            ctes       => {map {($_ => {query => {kind => 'declared_callback'}, join => {owner_key => 'id', related_key => 'id', type => 'inner'}})} qw(built around)},
            subqueries => {derived => {query => {kind => 'declared_callback'}, type => 'inner', on => [{left => 'id', right => 'id'}]}}}];
        $e = Selecto::Engine->new(domain => Selecto::Domain->parse($contract),
            adapter => Selecto->adapter($backend => dbh => $db, temporary_relations => 1,
                ($postgresql ? (allowed_roles => [$role], allowed_settings => ['TimeZone']) : ())),
            telemetry => Selecto::Telemetry->new(observer => sub {$host->(observer => $e)}),
            member_builders => {'ctes:built' => $build, 'subqueries:derived' => $build,
                'ctes:around' => sub {$_[0]->query->select('id')->with_member('built')}});

        my $today = $x->date_shortcut('day', 'today');
        my $one   = $x->eq('id', 1);
        my $rows  = sub {$json->encode($_[0]{rows})};
        my $drain = sub {
            my ($stream) = @_;
            my @rows;
            while (my $row = $stream->next) {push @rows, $row}
            $stream->close;
            return $json->encode(\@rows);
        };

        # The read with its own zone comes first: a clock shared with the read
        # around it would be filled by it.
        my @reads = (
            ['own zone'  => sub {$rows->($_[0]->all($_[0]->query->select('instant')->where($one)->use_timezone('America/Denver')))}],
            [instant     => sub {$rows->($_[0]->all($_[0]->query->select('instant')->where($one)))}],
            [dated       => sub {$rows->($_[0]->all($_[0]->query->select('id')->where($today)))}],
            [age         => sub {$rows->($_[0]->all($_[0]->query->select('age')->where($one)))}],
            ['own as_of' => sub {$rows->($_[0]->all($_[0]->query->select('age')->where($one)->as_of('2026-03-16')))}],
            [streamed    => sub {$drain->($_[0]->stream($_[0]->query->select('id', 'instant')->where($today)))}],
            [compiled    => sub {
                my $statement = $_[0]->compile($_[0]->query->select('id', 'instant')->where($today));
                return $json->encode($db->selectall_arrayref($statement->sql, undef, @{$statement->params}));
            }],
            [clock       => sub {$json->encode($_[0]->adapter->read_clock)}],
            ($postgresql ? [bounded => sub {
                $rows->(Selecto::BoundedQuery->all($_[0], $_[0]->query->select('id', 'instant')->where($today)->limit(9)))}] : ()),
        );
        my $alone = {map {$_->[0] => $_->[1]->($e)} @reads};
        is $alone->{dated}, '[[4]]', 'today, on its own';
        like $alone->{instant}, qr/2026-03-15[ T]14:30/, 'the session zone, on its own';
        like $alone->{'own zone'}, qr/2026-03-14[ T]23:30/, 'another zone, on its own';
        my $in_context = $postgresql && $e->adapter->with_db_context(\%context, sub {
            return {map {$_->[0] => $_->[1]->($e)} @reads};
        });
        like $in_context->{instant}, qr/2026-03-15 01:30/, 'the context zone, on its own' if $postgresql;

        my $check = sub {
            my ($label, $here, $run, $expected_reads) = @_;
            $expected_reads //= $alone;
            $where = undef;
            my $expected = $run->();
            ($where, %got) = ($here);
            @nested = @reads;
            my $result = $run->();
            $where = undef;
            my %wrong;
            for my $name (map {$_->[0]} @reads) {
                my @wrong = grep {$_ ne $expected_reads->{$name}} @{$got{$name} // ['never ran']};
                $wrong{$name} = [$expected_reads->{$name}, @wrong] if @wrong;
            }
            diag "$label: ", $json->encode(\%wrong) if %wrong;
            is_deeply \%wrong, {}, "$label: reads in the $here answer as on their own";
            is $result, $expected, "$label: and leave the read around them alone";
        };

        my $q     = sub {$e->query->select(@_)};
        my %outer = (
            plain      => $q->('id')->order_by('id'),
            instant    => $q->('id', 'instant')->order_by('id'),
            'own zone' => $q->('id', 'instant')->order_by('id')->use_timezone('America/Denver'),
            dated      => $q->('id')->where($today),
            as_of      => $q->('id', 'age')->where($one)->as_of('2026-03-20'),
        );
        my @derived = ('derived', group => 'subqueries');
        my %place   = (
            'the read'   => sub {$_[0]->with_member('built')},
            'another member' => sub {$_[0]->with_member('around')},
            'a subquery' => sub {$_[0]->subquery_join('child', $e->domain, $q->('id')->with_member('built'), on => [{left => 'id', right => 'id'}])},
            'a CTE'      => sub {$_[0]->with_cte('child', $e->domain, $q->('id')->with_member(@derived), join => {owner_key => 'id', related_key => 'id'})},
        );
        my $operand = $q->('id')->union_all($q->('id')->where($today)->with_member(@derived));
        my %mode = (
            compile => [sub {
                my $statement = $e->compile($_[0], driver_values => 1);
                return $json->encode([$statement->sql, $statement->params]) =~ s/selecto_\w*\d+/name/gr;
            }],
            all    => [sub {$rows->($e->all($_[0]))}],
            stream => [sub {$drain->($e->stream($_[0]))}],
            ($postgresql ? (
                'bounded stream'     => [sub {$drain->($e->stream($_[0], bounded => 1))}],
                'all, in a context'  => [sub {$rows->($e->all($_[0], db_context => \%context))}, $in_context],
                'bounded, in a context' => [sub {$drain->($e->stream($_[0], bounded => 1, db_context => \%context))}, $in_context],
            ) : ()),
        );
        for my $mode (sort keys %mode) {
            my ($run, $expected) = @{$mode{$mode}};
            for my $outer (sort keys %outer) {
                for my $place (sort keys %place) {
                    my $query = $place{$place}->($outer{$outer});
                    $check->("$mode, $outer, member of $place", 'builder', sub {$run->($query)}, $expected);
                }
            }
            $check->("$mode, member of a set operand", 'builder', sub {$run->($operand)}, $expected);
        }

        # Observers also run while a handler has set the clock of its request.
        my %handled = (
            all     => sub {$rows->($e->all($outer{'own zone'}))},
            handler => sub {$json->encode(Selecto::API::EngineHandler->new->query($e, {select => ['id', 'instant'], order_by => [{field => 'id'}]}))},
            'handler with a zone' => sub {$json->encode(Selecto::API::EngineHandler->new(today => '2026-03-15T03:30:00Z')
                  ->query($e, {select => ['id', 'instant'], order_by => [{field => 'id'}], timezone => 'America/Denver'}))},
            Explorer => sub {
                Selecto::API::Explorer->new(base_path => '/clock', id => 'clock', publication => 'clock', clock => '2026-03-15T03:30:00Z')
                  ->request($e, {method => 'POST', path => '/clock/explorer-query', content_type => 'application/json',
                    body => {format => 'selecto.explorer-query', format_version => 1, query => {select => ['id', 'instant'], order_by => [{field => 'id'}]}}})->{body};
            },
            SPA => sub {
                $json->encode(Selecto::API::Spa->new(today => '2026-03-15T03:30:00Z', domains => [{engine => $e,
                    descriptor => {schema => 'selecto.spa.domain-descriptor/v1', id => 'clock',
                        fields => [{id => 'source.id', label => 'Id', type => 'integer', selectable => JSON::PP::true}]}}])
                  ->query({schema => 'selecto.spa.query-request/v1', domainId => 'clock', view => 'detail',
                    state => {selected => ['source.id']}, page => {number => 1, size => 9}}));
            },
            ($postgresql ? (
                'bounded query' => sub {$rows->(Selecto::BoundedQuery->all($e, $outer{instant}->limit(9)))},
                'row lock'      => sub {$rows->($e->all($outer{instant}->for_share))},
            ) : ()),
        );
        $check->($_, 'observer', $handled{$_}) for sort keys %handled;
        if ($postgresql) {
            for my $name ('bounded query', 'handler', 'Explorer', 'SPA') {
                $check->("$name, in a context", 'observer',
                    sub {$e->adapter->with_db_context(\%context, $handled{$name})}, $in_context);
            }
            $db->do("DROP OWNED BY $role");
            $db->do("DROP ROLE $role");
        }
    };
}
# Host code that compiles on the adapter directly keeps the tenant scope of the
# engine whose read called it, as it does outside the clock changes: here the
# root has no tenant field and the joined peer does.
subtest 'an adapter compile in a member builder keeps the engine tenant' => sub {
    my $db = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0});
    $db->do('CREATE TABLE host_peers (id INTEGER PRIMARY KEY, tenant_id INTEGER, peer_id INTEGER)');
    $db->do('INSERT INTO host_peers VALUES (1, 7, 2), (2, 8, 1), (3, 7, 1)');
    my $source = sub {
        {source_table => 'host_peers', primary_key => 'id', fields => [qw(id tenant_id peer_id)],
         columns => {map {($_ => {type => 'integer'})} qw(id tenant_id peer_id)}, @_};
    };
    my $domain = Selecto::Domain->parse({schema_version => 1, name => 'HostPeers',
        joins => {peer => {type => 'left'}},
        schemas => {peer => $source->(associations => {}, tenant_field => 'tenant_id')},
        source => $source->(associations => {peer => {queryable => 'peer', owner_key => 'peer_id', related_key => 'id'}}, tenant_field => 'tenant_id'),
        query_members => {ctes => {o => {query => {kind => 'declared_callback'},
            join => {owner_key => 'id', related_key => 'id', type => 'inner'}}}}});
    my $adapter = Selecto->adapter(sqlite => dbh => $db);
    my %seen;
    my $engine = Selecto::Engine->new(domain => $domain, adapter => $adapter, scope => {tenant => 7},
        member_builders => {'ctes:o' => sub {
            my ($scoped) = @_;
            my $query = $scoped->query->select('id', 'peer.id', 'peer.tenant_id')->order_by('id');
            my $statement = $adapter->compile($scoped->read_domain, $query);
            $seen{params} = $statement->params;
            $seen{rows} = [$db->selectall_array($statement->sql, undef, @{$statement->params})];
            return $scoped->query->select('id');
        }});
    is_deeply $engine->all($engine->query->select('id')->with_member('o'))->{rows}, [[1], [3]], 'the outer read';
    is_deeply $seen{params}, [7], 'the tenant is bound, and the peer has the tenant of its row';
    is_deeply $seen{rows}, [[1, undef, undef], [3, 1, 7]], 'and no other tenant\'s peer is joined';
};

done_testing;
