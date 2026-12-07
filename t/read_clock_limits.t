use 5.034;
use strict;
use warnings;
use DBI ();
use Test::More;
use Selecto;
use Selecto::Limits;
use lib 't/lib';
use TestPostgreSQL;

# A read compiles first without a clock. What that costs, and whether the
# statement is kept, must not move the limits of a caller's read. The numbers
# are those of the release before reads could do without the clock's sample.
# Reads without a zone that a member builder runs itself are charged less, as
# they already were when the outer read was only compiled, so a builder may
# now run more of them before the outer read is refused; never fewer.

my $x    = 'Selecto::Expression';
my %join = (join => {owner_key => 'id', related_key => 'id', type => 'inner'});

sub domain {
    my ($count, @members) = @_;
    my @fields = ('id', map {"c$_"} 1 .. $count);
    return Selecto::Domain->parse({schema_version => 1, name => 'Limits', schemas => {}, joins => {},
        source => {source_table => 'pf_limits', primary_key => 'id', fields => \@fields, associations => {},
            columns => {map {($_ => {type => 'integer'})} @fields}},
        query_members => {
            ctes   => {map {($_ => {query => {kind => 'declared_callback'}, %join})} @members},
            values => {listed => {rows => [map {[$_]} 1 .. 40], columns => ['vid'], join => {owner_key => 'id', related_key => 'vid'}}}}});
}

my $small    = domain(5, qw(inner outer retries));
my %builders = (
    'ctes:inner'   => sub {$_[0]->query->select('id')},
    'ctes:outer'   => sub {$_[0]->query->select('id')->with_member('inner')},
    'ctes:retries' => sub {
        my ($engine) = @_;
        for (1 .. 20) {eval {$engine->compile($engine->query->select('id', 'missing'))}}
        return $engine->query->select('id');
    });

my %queries = (
    plain                       => sub {$_[0]->query->select('id', 'c1')},
    'a filter tree'             => sub {$_[0]->query->select('id')->where($x->any($x->eq('id', 1), $x->all($x->eq('c1', 2), $x->not($x->eq('c2', 3)))))},
    'a member inside a member'  => sub {$_[0]->query->select('id')->with_member('outer')},
    'values in both operands'   => sub {my $read = $_[0]->query->select('id')->with_member('listed'); $read->union_all($_[0]->query->select('id')->with_member('listed'))},
    'a builder that catches refusals' => sub {$_[0]->query->select('id')->with_member('retries')},
);

# The least each query needs: nodes, depth, and bytes without the zone's name.
my %least = (
    plain                             => [38,  4,  341],
    'a filter tree'                   => [88,  13, 646],
    'a member inside a member'        => [253, 10, 1660],
    'values in both operands'         => [162, 7,  783],
    'a builder that catches refusals' => [249, 10, 1657],
);

# MySQL and MariaDB only compile here, for a server of this version.
package TestReadClock::Version {
    sub selectrow_array {return $_[1] =~ /\ASET STATEMENT / ? '11.4.5-MariaDB' : '8.4.5'}
}

sub connection {
    my ($backend) = @_;
    return bless {AutoCommit => 1}, 'TestReadClock::Version' if $backend =~ /\A(?:mysql|mariadb)\z/;
    return TestPostgreSQL->connect if $backend eq 'postgresql';
    my $driver = $backend eq 'duckdb' ? 'DuckDB' : 'SQLite';
    return DBI->connect("dbi:$driver:dbname=:memory:", '', '', {RaiseError => 1, PrintError => 0});
}

sub adapter {
    my ($backend, $db) = @_;
    return Selecto->adapter($backend => dbh => $db, $backend =~ /\A(?:postgresql|duckdb)\z/ ? (temporary_relations => 1) : ());
}

sub engine {
    my ($adapter, %limits) = @_;
    return Selecto::Engine->new(domain => $small, adapter => $adapter, member_builders => \%builders,
        limits => Selecto::Limits->new(%limits));
}

for my $backend (qw(sqlite postgresql duckdb mysql mariadb)) {
    subtest $backend => sub {
        plan skip_all => 'SELECTO_PERL_TEST_POSTGRES_URL is not configured'
          if $backend eq 'postgresql' && !TestPostgreSQL->configured;
        plan skip_all => 'DBD::DuckDB unavailable'
          if $backend eq 'duckdb' && !eval {require DBD::DuckDB; 1};
        my $db      = connection($backend);
        my $adapter = adapter($backend, $db);
        my $zoned   = $backend =~ /\A(?:postgresql|duckdb)\z/;

        # The session's zone becomes part of the query. These are the shortest
        # name, a usual one and the longest this server knows: a server on the
        # system's zone files may lack the old 32-character name.
        my ($longest) = grep {eval {$db->do("SET TIME ZONE '$_'"); 1}}
          'America/Argentina/ComodRivadavia', 'America/North_Dakota/New_Salem' if $zoned;
        die "$backend knows neither long zone name\n" if $zoned && !defined $longest;
        for my $zone ('UTC', $zoned ? ('America/Denver', $longest) : ()) {
            $db->do("SET TIME ZONE '$zone'") if $zoned;
            for my $name (sort keys %queries) {
                my ($nodes, $depth, $bytes) = @{$least{$name}};
                my %edge = (max_expression_nodes => $nodes, max_expression_depth => $depth, max_state_bytes => $bytes + length $zone);
                for my $limit (sort keys %edge) {
                    my ($at, $below) = map {
                        my $engine = engine($adapter, $limit => $_);
                        eval {$engine->compile($queries{$name}->($engine)); 1} ? 'compiles' : ref($@) ? $@->code . ': ' . $@->message : $@;
                    } $edge{$limit}, $edge{$limit} - 1;
                    is $at, 'compiles', "$zone, $name: $limit $edge{$limit} is enough";
                    like $below, qr/\Ainvalid_query: .* exceeds its resource limit\z/, 'and one less is refused';
                }
            }
        }
        return unless ref($db) eq 'DBI::db';

        # A long chain of members over a wide domain, under the default limits.
        $db->do('CREATE TEMP TABLE pf_limits (id INTEGER PRIMARY KEY, ' . join(', ', map {"c$_ INTEGER"} 1 .. 200) . ')');
        $db->do('INSERT INTO pf_limits (id) VALUES (1)');
        my $chain = Selecto::Engine->new(domain => domain(200, map {"m$_"} 1 .. 10), adapter => $adapter,
            member_builders => {map {
                my $below = $_ - 1;
                ("ctes:m$_" => sub {my $read = $_[0]->query->select('id'); $below ? $read->with_member("m$below") : $read});
            } 1 .. 10});
        is_deeply eval {$chain->all($chain->query->select('id')->with_member('m10'))->{rows}} // "$@", [[1]],
          'ten members over 200 columns fit the default limits';
        $db->disconnect;
    };
}
done_testing;
