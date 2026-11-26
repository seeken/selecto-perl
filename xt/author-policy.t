use 5.034;
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP   ();

eval { require Perl::Tidy; require Perl::Critic; 1 }
  or plan skip_all => 'Perl::Tidy and Perl::Critic required for author checks';

my $directory = tempdir( CLEANUP => 1 );
my $source    = "$directory/signatures.pl";
my $report    = "$directory/report.json";
open my $handle, '>', $source or die "write $source: $!";
print {$handle} <<'PERL';
use 5.034;
use strict;
use warnings;
use Mojo::Base -base, -signatures;
sub add ($left, $right) { return $left + $right; }
no feature 'signatures';
sub legacy ($$) { return $_[0] + $_[1]; }
PERL
close $handle or die "close $source: $!";
open my $output, '-|', $^X, 'script/author-check', '--report', $report, $source
  or die "start author-check: $!";
my $diagnostics = do { local $/; <$output> };
close $output;
is( $? >> 8, 1, 'real prototype fails the author gate' );
open my $json, '<', $report or die "read $report: $!";
my $result = JSON::PP->new->decode( do { local $/; <$json> } );
close $json or die "close $report: $!";
is( $result->{critic_violation_count},
    2, 'raw default counts retain both PPI findings' );
is( $result->{reviewed_violation_count},
    1, 'only the named native signature is explained' );
is( $result->{effective_violation_count},
    1, 'real prototype remains an effective finding' );
is( $result->{reviewed_violations}[0]{reason},
    'native_signatures', 'signature explanation is explicit' );
done_testing;
