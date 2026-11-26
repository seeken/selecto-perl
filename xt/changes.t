use 5.034;
use strict;
use warnings;
use Test::More;

# Author test: the Changes file must have an entry for the version being released.
eval {
    require Test::CPAN::Changes;
    Test::CPAN::Changes->VERSION('0.4');
    Test::CPAN::Changes->import;
    1;
} or plan skip_all => 'Test::CPAN::Changes required';
changes_file_ok('Changes');
done_testing;
