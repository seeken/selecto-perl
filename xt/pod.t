use 5.034;
use strict;
use warnings;
use Test::More;

# Author test: run with `prove -l xt` before a release.
eval {
    require Test::Pod;
    Test::Pod->VERSION('1.52');
    Test::Pod->import;
    1;
} or plan skip_all => 'Test::Pod 1.52 required';
my @pod_files = all_pod_files( grep { -d } qw(lib bin) );
plan tests => @pod_files + 2;
pod_file_ok($_) for @pod_files;

open my $domain_handle, '<', 'lib/Selecto/Domain.pm'
  or die "read lib/Selecto/Domain.pm: $!\n";
my $domain_source = do { local $/; <$domain_handle> };
close $domain_handle or die "close lib/Selecto/Domain.pm: $!\n";
my ( undef, $domain_pod ) = split /\n__END__\n/, $domain_source, 2;
unlike $domain_pod, qr/C<_writes_view>/,
  'the public Domain POD does not advertise its private shared reader';
like $domain_pod, qr/Copies of contract sections: C<writes>/,
  'the public Domain POD retains the detached writes accessor';
