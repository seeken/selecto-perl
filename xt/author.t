use 5.034;
use strict;
use warnings;
use Test::More;

eval { require Perl::Tidy; require Perl::Critic; 1 }
  or plan skip_all => 'Perl::Tidy and Perl::Critic required for author checks';
is( system( $^X, 'script/author-check' ),
    0, 'default formatting and severity-5 critic gate' );
done_testing;
