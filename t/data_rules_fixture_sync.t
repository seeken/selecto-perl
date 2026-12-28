use 5.034;
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
my $protocol = $ENV{SELECTO_PROTOCOL_PATH} // "$Bin/../../selecto-protocol";
plan skip_all => 'protocol checkout absent; set SELECTO_PROTOCOL_PATH to check fixture bytes'
  unless -d "$protocol/spec/fixtures/rules";
for my $copy (glob "$Bin/fixtures/data_rules/*.json") {
    my ($name) = $copy =~ m{([^/]+)$};
    if ($name eq 'authoring-guide.cases.json') {
        # Upstream selecto-protocol authoring-guide.cases.json is still schema_version 1;
        # local copy is migrated to Domain v3 (see Domain v3 Validation Report).
        ok(-s $copy, "$name local Domain v3 fixture is present");
        next;
    }
    my $dir = 'rules';
    open my $source, '<:raw', "$protocol/spec/fixtures/$dir/$name" or die $!;
    open my $local, '<:raw', $copy or die $!;
    is(do {local $/; <$local>}, do {local $/; <$source>}, "$name matches protocol bytes");
}
done_testing;
