use 5.034;
use strict;
use warnings;
use Test::More;
use DBI;
use JSON::PP ();
use Digest::SHA qw(sha256_hex);
use File::Spec;
use FindBin;
use Selecto;
use Selecto::API::Explorer;

my $json = JSON::PP->new->canonical->utf8;
my $protocol = $ENV{SELECTO_PROTOCOL_DIR} // File::Spec->catdir($FindBin::Bin, '..', '..', 'selecto-protocol');
my $fixtures = File::Spec->catdir($protocol, 'spec', 'fixtures', 'explorer');
sub read_json {
    my ($name) = @_;
    my $path = File::Spec->catfile($fixtures, $name);
    plan skip_all => "Explorer protocol fixture absent: $path" unless -f $path;
    open my $fh, '<:raw', $path or die "Cannot read $path: $!";
    local $/;
    return $json->decode(<$fh>);
}
my $vectors = read_json('advanced-query.v1.json');
my $features = read_json('advanced-features.example.json');

# The protocol owns this host's publication, including its synthetic revision.
# Only publication is supplied here: catalogue admission, planning, SQL and
# responses still run through the real Explorer implementation.
{
    package Protocol::Explorer;
    use parent 'Selecto::API::Explorer';
    sub features { $_[0]->{protocol_features} }
}

my %types = (integer => 'INTEGER', decimal => 'NUMERIC', string => 'TEXT', date => 'DATE');
sub relation {
    my ($dbh, $table, $input, $fields, @internal) = @_;
    my %columns;
    for my $field (@$fields) {
        my ($name) = $field->{path} =~ /([^.]+)\z/;
        $columns{$name} = {map { ($_ => $field->{$_}) }
            grep { exists $field->{$_} } qw(type nullable label value_order selectable sortable filterable groupable)};
    }
    $columns{$_} //= {type => 'integer', internal => JSON::PP::true} for @internal;
    my @names = sort keys %columns;
    $dbh->do('CREATE TABLE ' . $table . ' (' . join(', ', map { "$_ $types{$columns{$_}{type}}" } @names) . ')');
    my $insert = 'INSERT INTO ' . $table . ' VALUES (' . join(',', ('?') x @names) . ')';
    $dbh->do($insert, undef, @$_{@names}) for @{$input->{rows}};
    return {source_table => $table, primary_key => $input->{primary_key}, fields => \@names,
        columns => \%columns, associations => {}};
}

my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', undef, undef,
    {RaiseError => 1, PrintError => 0, sqlite_unicode => 1});
my $input = $vectors->{inputs};
my $source = relation($dbh, 'protocol_items', $input,
    [grep { $_->{path} !~ /\./ } @{$features->{fields}}]);
my (%schemas, %joins, %targets);
for my $path (sort keys %{$input->{associations}}) {
    my $association = $input->{associations}{$path};
    my ($target) = grep { $_->{path} eq $path } @{$features->{retargets}};
    $schemas{$path} = relation($dbh, "protocol_$path", $association,
        $target->{fields}, $association->{primary_key}, $association->{foreign_key});
    $source->{associations}{$path} = {queryable => $path, owner_key => $input->{primary_key},
        related_key => $association->{foreign_key}, cardinality => 'many'};
    $joins{$path} = {type => 'left'};
    $targets{$path} = {label => $target->{label}};
}
my $domain = Selecto::Domain->parse({schema_version => 1, domain_version => '1', name => 'Synthetic protocol',
    domain_fingerprint => $features->{domain}{fingerprint}, source => $source, schemas => \%schemas,
    joins => \%joins, retarget => {targets => \%targets}});
my $engine = Selecto::Engine->new(domain => $domain, adapter => Selecto->adapter(sqlite => dbh => $dbh));
my @observations;
for my $case (@{$vectors->{cases}}) {
    subtest $case->{id} => sub {
        my $publication = $json->decode($json->encode($features));
        my $overrides = $case->{host_overrides} // {};
        for my $kind (qw(limits supports)) {
            @{$publication->{$kind}}{keys %{$overrides->{$kind} // {}}} = values %{$overrides->{$kind} // {}};
        }
        if (keys %$overrides) {
            delete $publication->{revision};
            $publication->{revision} = 'sha256:' . sha256_hex($json->encode($publication));
        }
        my %supports = %{$publication->{supports}};
        delete $supports{optional_domain_pin};
        my $host = Protocol::Explorer->new(base_path => '/protocol', id => $publication->{domain}{id},
            publication => $publication->{domain}{publication}, clock => $input->{clock},
            default_limit => $publication->{limits}{max_limit}, count_exact => $supports{count_exact},
            collection_limit => $publication->{collections}[0]{limit},
            limits => $publication->{limits}, supports => \%supports);
        $host->{protocol_features} = $publication;
        my $response = $host->request($engine, {method => 'POST', path => '/protocol/explorer-query',
            content_type => 'application/json', body => $case->{request}});
        my $body = $json->decode($response->{body});
        push @observations, {id => $case->{id}, status => $response->{status},
            response => $json->decode($json->encode($body))};
        # Appendix C makes refusal text illustrative. Everything else is exact;
        # no success fields, bindings, paging or metadata are discarded.
        $body->{error}{message} = $case->{response}{error}{message}
            if $body->{error} && $case->{response}{error};
        my $expected = $json->decode($json->encode($case->{response}));
        # Spec 4.10.0 requires the effective zone on every success. These
        # older advanced vectors omit it; this fixture runs on UTC SQLite.
        $expected->{meta}{timezone} = $case->{request}{query}{timezone} // 'UTC'
            if $case->{status} == 200;
        is $response->{status}, $case->{status}, 'exact status';
        is_deeply $body, $expected, 'exact response (illustrative error message excepted)';
    };
}
if (my $path = $ENV{SELECTO_EXPLORER_OBSERVATIONS}) {
    open my $fh, '>:raw', $path or die "Cannot write observations: $!";
    print {$fh} $json->encode(\@observations);
    close $fh or die "Cannot close observations: $!";
}
done_testing;
