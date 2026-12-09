#!/usr/bin/env bash
set -euo pipefail
apt-get update -qq
apt-get install -y --no-install-recommends build-essential ca-certificates libmariadb-dev libpq-dev libssl-dev pkg-config >/dev/null
# The perl image ships cpanm; CI egress does not allow cpanmin.us.
cp "$(command -v cpanm)" /tmp/cpanm
mkdir /tmp/work
tar -C /source --exclude=.git --exclude=single-backend-evidence -cf - . | tar -C /tmp/work -xf -
cd /tmp/work
perl /tmp/cpanm --quiet --mirror https://cpan.metacpan.org --notest --local-lib-contained /tmp/local --installdeps .
perl /tmp/cpanm --quiet --mirror https://cpan.metacpan.org --notest --local-lib-contained /tmp/local 'DBD::MariaDB@1.24' 'DBD::Pg~>=3.21.2' 'DBD::SQLite@1.76'
# lib/ here holds only the URL reader the tests ask Selecto::Certification
# for; the certification runner itself is a separate, private checkout.
export PERL5LIB=/tmp/local/lib/perl5:/source/ci/live-mysql/lib
# Every test file that names either server, or the saved-view backends, which
# include them. Some build the URL variable's name, so its literal name is not
# enough to find them. known-failures.txt lists files that fail on these
# servers today; they are left out until they are fixed.
mapfile -t files < <({ grep -l -i -E 'mysql|mariadb' t/*.t; grep -l 'TestSavedViews' t/*.t; } | sort -u \
 | grep -v -F -x -f <(grep -v '^#' /source/ci/live-mysql/known-failures.txt))
echo "live MySQL and MariaDB test files: ${#files[@]}"
[[ ${#files[@]} -gt 0 ]]
status=0
prove -lv "${files[@]}" > /tmp/live.log 2>&1 || status=$?
grep -E -A6 '^\s*not ok|^\s*#\s+Failed test' /tmp/live.log | head -200 || true
sed -n '/^Test Summary Report/,$p' /tmp/live.log
tail -3 /tmp/live.log
perl /source/ci/live-mysql/check.pl /tmp/live.log
exit "$status"
