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
    my $dir = $name eq 'authoring-guide.cases.json' ? 'data-rules' : 'rules';
    open my $source, '<:raw', "$protocol/spec/fixtures/$dir/$name" or die $!;
    open my $local, '<:raw', $copy or die $!;
    is(do {local $/; <$local>}, do {local $/; <$source>}, "$name matches protocol bytes");
}
done_testing;
