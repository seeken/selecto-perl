#!/usr/bin/env perl
use 5.034;
use strict;
use warnings;

# Reads the verbose prove log of the live MySQL and MariaDB test files. The
# run fails when a test fails, when a test is skipped for want of either
# server, its driver or a connection URL, or when too few tests named for
# either server pass, so a suite that skips cannot pass.
my %floor = (mysql => 900, mariadb => 900);
my $missing = qr/(?:MYSQL|MARIADB)\w*_URL|DBD::MariaDB|Selecto::Certification|test database/;

my $path = shift // die "usage: check.pl LOG\n";
open my $log, '<', $path or die "$path: $!\n";
my (%passed, @skipped, $failed, $result);
while (my $line = <$log>) {
    chomp $line;
    if ($line =~ /\A\s*(?:ok \d+\s*)?(?:1\.\.0\s*)?# skip\s*(.*)\z/i) {
        my $reason = $1;
        push @skipped, $reason if $reason =~ $missing;
        next;
    }
    ++$failed if $line =~ /\A\s*not ok\b/ && $line !~ /# TODO/;
    if ($line =~ /\A\s*ok \d+/) {
        ++$passed{all};
        ++$passed{mysql}   if $line =~ /mysql/i;
        ++$passed{mariadb} if $line =~ /mariadb/i;
    }
    $result = $1 if $line =~ /\AResult: (\w+)/;
}
my %seen;
@skipped = grep { !$seen{$_}++ } @skipped;
printf "{\"pass\":%d,\"fail\":%d,\"mysql\":%d,\"mariadb\":%d,\"result\":\"%s\",\"skipped\":%d}\n",
    $passed{all} // 0, $failed // 0, $passed{mysql} // 0, $passed{mariadb} // 0, $result // 'none', scalar @skipped;
print "skipped: $_\n" for @skipped;
my $bad = ($result // '') ne 'PASS' || $failed || @skipped
    || ($passed{mysql} // 0) < $floor{mysql} || ($passed{mariadb} // 0) < $floor{mariadb};
print "live MySQL and MariaDB check failed\n" if $bad;
exit($bad ? 1 : 0);
