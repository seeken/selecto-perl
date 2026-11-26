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
all_pod_files_ok( all_pod_files( grep { -d } qw(lib bin) ) );
