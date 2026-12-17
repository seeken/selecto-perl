#!/usr/bin/env bash
set -euo pipefail
actual_threads=$(perl -MConfig -e 'print($Config{usethreads} // "undef")')
echo "Perl: $(perl -MConfig -e 'print "$Config{version} $Config{archname} usethreads=", ($Config{usethreads} // "undef")')"
if [[ "$actual_threads" != "${EXPECT_USETHREADS:?}" ]]; then
 echo "expected usethreads=$EXPECT_USETHREADS, got $actual_threads" >&2
 exit 1
fi
# The perl image ships cpanm; CI egress does not allow cpanmin.us.
cp "$(command -v cpanm)" /tmp/cpanm
mkdir /tmp/work
tar -C /source --exclude=.git --exclude=blib --exclude=Makefile --exclude=Makefile.old --exclude=MYMETA.json --exclude=MYMETA.yml --exclude=Selecto.c --exclude=Selecto.o --exclude=Selecto.bs --exclude=pm_to_blib --exclude=single-backend-evidence -cf - . | tar -C /tmp/work -xf -
cd /tmp/work
perl /tmp/cpanm --quiet --mirror https://cpan.metacpan.org --notest --local-lib-contained /tmp/local --installdeps .
perl /tmp/cpanm --quiet --mirror https://cpan.metacpan.org --notest --local-lib-contained /tmp/local DBD::SQLite Excel::Writer::XLSX
export PERL5LIB=/tmp/local/lib/perl5
perl Makefile.PL
xs_ccflags="$(perl -MConfig -e 'print $Config{ccflags}') -Werror=implicit-function-declaration -Werror=incompatible-pointer-types"
make "CCFLAGS=$xs_ccflags"
avail=$(perl -Mblib -MSelecto::XS -e 'print Selecto::XS->available')
echo "Selecto::XS->available=$avail"
[[ "$avail" == "1" ]]
HARNESS_OPTIONS=j4 make test
HARNESS_OPTIONS=j4 SELECTO_PERL_NO_XS=1 make test
