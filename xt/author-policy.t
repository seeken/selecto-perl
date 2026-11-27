use 5.034;
use strict;
use warnings;
use Test::More;
use Digest::SHA qw(sha256_hex);
use File::Copy  qw(copy);
use File::Path  qw(make_path);
use File::Temp  qw(tempdir);
use JSON::PP    ();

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

# An approved scalar sentinel is tied to its exact source and location. New
# production findings must fail until a maintainer reviews the changed source.
make_path( "$directory/script", "$directory/xt", "$directory/lib" );
copy( 'script/author-check', "$directory/script/author-check" )
  or die "copy author-check: $!";
my $module      = "$directory/lib/Example.pm";
my $declaration = <<'PERL';
package Example;
use strict;
use warnings;
sub absent { return undef; }
1;
PERL
my $formatted;
Perl::Tidy::perltidy(
    argv        => '-npro',
    source      => \$declaration,
    destination => \$formatted
) == 0 or die 'format scalar fixture';
open my $module_handle, '>:raw', $module or die "write $module: $!";
print {$module_handle} $formatted;
close $module_handle or die "close $module: $!";
my $critic   = Perl::Critic->new( -profile => '', -severity => 5 );
my @findings = $critic->critique($module);
is scalar @findings, 1, 'fixture has one raw default critic finding';
my $site    = join ':', $findings[0]->line_number, $findings[0]->column_number;
my $reviews = {
    'lib/Example.pm' => {
        sha256 => sha256_hex($formatted),
        reason => 'Reviewed fixture scalar sentinel',
        sites  => [$site],
    },
};
my $manifest      = "$directory/xt/scalar-undef-reviewed.json";
my $write_reviews = sub {
    open my $approved, '>:raw', $manifest or die "write $manifest: $!";
    print {$approved} JSON::PP->new->encode($reviews);
    close $approved or die "close $manifest: $!";
};
my $check_scalar = sub {
    open my $run, '-|', $^X, "$directory/script/author-check", '--report',
      $report, $module
      or die "start scalar check: $!";
    my $diagnostic = do { local $/; <$run> };
    close $run;
    my $exit = $? >> 8;
    open my $saved, '<', $report or die "read $report: $!";
    my $observed = JSON::PP->new->decode( do { local $/; <$saved> } );
    close $saved or die "close $report: $!";
    return ( $exit, $observed );
};
$write_reviews->();
my ( $exit, $scalar_result ) = $check_scalar->();
is $exit, 0, 'exact audited scalar site passes';
is $scalar_result->{critic_violation_count}, 1,
  'audited raw finding remains visible';
is $scalar_result->{reviewed_violation_count}, 1,
  'only the recorded site is reviewed';

$reviews->{'lib/Example.pm'}{sites} = ['999:1'];
$write_reviews->();
( $exit, $scalar_result ) = $check_scalar->();
is $exit, 1, 'same source with an unreviewed location fails';
is $scalar_result->{effective_violation_count}, 1,
  'unreviewed location remains effective';

$reviews->{'lib/Example.pm'}{sites} = [$site];
$write_reviews->();
open $module_handle, '>>:raw', $module or die "append $module: $!";
print {$module_handle} "\nsub added { return undef; }\n";
close $module_handle or die "close $module: $!";
( $exit, $scalar_result ) = $check_scalar->();
is $exit, 1, 'changed production source requires a fresh review';
is $scalar_result->{critic_violation_count}, 2,
  'new production finding remains in raw counts';
is $scalar_result->{reviewed_violation_count}, 0,
  'old source approval cannot exempt changed source';
is $scalar_result->{effective_violation_count}, 2,
  'both changed-source sites require review';
done_testing;
