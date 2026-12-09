Run `bash ci/live-mysql/run` from a checkout. It starts MySQL 8.4, MariaDB 11.4 and PostgreSQL 17 (for the tests that compare answers with it) in containers with their data on tmpfs, on a private network and internal port 55990, adds a plain application role to each MySQL-family server, then installs the distribution's dependencies in a fresh Perl container and runs every test file that names either server or uses the saved-view backends (some files build the URL variable's name, so its literal name does not find them all). The run fails when a test fails, and also when a test is skipped for want of a server, its driver or a URL, or too few tests named for either server pass (`check.pl`), so a skipped suite cannot pass.

`known-failures.txt` lists test files that fail on these servers today. They are left out of the run; remove a line when its file passes. The exit trap removes the containers and the network. No credentials or external database URLs are accepted.

The tests ask `Selecto::Certification` only for the function that turns a database URL into DBI connect arguments. The certification runner is a separate private checkout that this job does not have, so `lib/Selecto/Certification.pm` here provides that one function.

The main `CI` workflow sets neither URL, so these tests are skipped there. This job is the only one that runs them.
