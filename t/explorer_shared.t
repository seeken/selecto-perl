use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use JSON::PP ();
use Selecto;
use Selecto::API::Explorer ();
use Selecto::Domain ();
use Selecto::Engine ();
use Selecto::Expression ();

# The Explorer leads from a tenant's table to shared tables, never back. Servers in
# other languages run the same cases. This one has no choices of segments.

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

my $json = JSON::PP->new->utf8->canonical->allow_nonref;
my ($cases, $further) = map {
    open my $file, '<', "t/fixtures/$_.json" or die $!;
    $json->decode(do { local $/; <$file> });
} qw(explorer_shared_cases explorer_shared_path_cases);

my @backends = (['sqlite', sub {
    return DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
}]);
my $url = $ENV{SELECTO_PERL_TEST_POSTGRES_URL};
my ($user, $password, $host, $port, $db) = defined($url) ? $url =~ m{\Apostgres(?:ql)?://([^:@/]+)(?::([^@/]*))?\@([^:/]+):(\d+)/([^?]+)} : ();
push @backends, ['postgresql', sub {
    return DBI->connect("dbi:Pg:dbname=$db;host=$host;port=$port", $user, $password // '',
        {RaiseError => 1, PrintError => 0, AutoCommit => 1});
}] if $db && eval { require DBD::Pg; 1 };

my $explorer = Selecto::API::Explorer->new(base_path => '/x', id => 'items', publication => 'p',
    clock => '2026-12-23T00:00:00Z', default_timezone => 'UTC');

for my $run (map { my $backend = $_; map { [$backend, $_] } $cases, $further } @backends) {
    my ($backend, $cases) = @$run;
    my ($name, $connect) = @$backend;
    my $dbh = $connect->();
    for my $table (sort keys %{$cases->{tables}}) {
        $dbh->do("CREATE TEMP TABLE $table ($cases->{tables}{$table})");
        for my $row (@{$cases->{rows}{$table}}) {
            $dbh->do("INSERT INTO $table VALUES (" . join(',', map { /\A[0-9]+\z/ ? $_ : "'$_'" } @$row) . ')');
        }
    }
    my $adapter = Selecto->adapter($name => (dbh => $dbh, temporary_relations => 1));
    for my $item (@{$cases->{domains}}) {
        my $whole = Selecto::Domain->parse($item->{domain});

        # A tenant's source without a tenant on the engine needs a limit of the host.
        for my $scope ({tenant => 7}, undef) {
            my $about  = "$name: $item->{name}, " . ($scope ? 'tenant 7' : 'no tenant');
            my $domain = $scope || $item->{open} ? $whole
              : $whole->with_required_predicate(Selecto::Expression->eq(tenant_id => 7));
            my $engine = Selecto::Engine->new(domain => $domain, adapter => $adapter, $scope ? (scope => $scope) : ());
            my $features = $explorer->features($engine);
            is_deeply [sort map { $_->{path} } @{$features->{fields}}], $item->{listed}, "$about: fields";
            is_deeply [map { $_->{path} } @{$features->{retargets}}], $item->{retargets}, "$about: retargets";
            is_deeply [map { $_->{name} } @{$features->{query_library}{segments}}], $item->{segments}, "$about: segments";
            for my $case (grep { !$_->{query}{segment_choices} } @{$item->{cases}}) {
                my $response = $explorer->request($engine, {method => 'POST', path => '/x/explorer-query',
                    content_type => 'application/json',
                    body => {format => 'selecto.explorer-query', format_version => 1, query => $case->{query}}});
                my $body  = $json->decode($response->{body});
                my $label = "$about: " . $json->encode($case->{query});
                if (my $refused = $case->{refused}) {
                    is_deeply [$response->{status}, $body->{error}{code}], $refused, $label;
                }
                else {
                    my $rows = sub { [sort map { $json->encode($_) } @{$_[0] // []}] };
                    is_deeply $rows->($body->{data}{rows}), $rows->($case->{rows}), $label or diag $response->{body};
                }
            }
        }
    }
}

# The query handler adds the default of a picker group.
subtest 'a withheld default' => sub {
    my %document = %{$cases->{domains}[0]{domain}};
    $document{query_library} = {%{$document{query_library}}, segment_picker_groups => {kind => {label => 'Kind',
        default => 'dear', choices => [map { +{segment => $_, label => $_} } qw(named dear)]}}};
    my $dbh    = $backends[0][1]->();
    my $engine = Selecto::Engine->new(domain => Selecto::Domain->parse(\%document),
        adapter => Selecto->adapter(sqlite => (dbh => $dbh)), scope => {tenant => 7});
    my $response = $explorer->request($engine, {method => 'POST', path => '/x/explorer-query', content_type => 'application/json',
        body => {format => 'selecto.explorer-query', format_version => 1, query => {select => ['id']}}});
    is $response->{status}, 403, 'is refused';
};

done_testing;
