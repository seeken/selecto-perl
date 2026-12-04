# Beep CI

The complete verifier runs on disposable Beep VM guests only for a `main` push
or a manual dispatch of `main`, and checks out the event's immutable commit SHA.
No workflow accepts pull-request events. `ci/test_workflow_policy.py` checks
these restrictions and the dependency/checkout ordering.

The actual runtime is Perl 5.40.2, relocatable SDK 5.40.2.1, with Mise 2026.10.3
and Python 3.14.3. Core Perl modules, cpanm and native build tools are part of the
pinned SDK/runner baseline; CPAN distributions are locked separately.

## Locked CPAN preparation

`ci/deps.txt` selects exact top-level archive URLs and hashes.
`ci/deps.lock.json` contains every non-core distribution needed to configure,
build and install them, including transitive runtime dependencies, exact
versions, module providers and SHA-256 hashes. Dependencies' own test suites are
not installed or run (`--notest`); the library's complete tests run afterward.
Optional database drivers outside `ci/beep.json` remain outside this CI profile.

`ci/verify` installs this closure into `SELECTO_CI_CPAN_DIR` **before** sibling
checkout. It refuses a workspace already containing a declared sibling.
`ci/deps.py` downloads and checks every archive before invoking any builder. It
creates a fresh local CPAN mirror containing only those archives and providers,
then invokes cpanm with `--from file:///...` (mirror-only resolution). An absent
or incompatible dependency fails; no online resolver or fallback mirror is
configured. Runner-supplied cpanm options and external Perl module paths are
removed from the installer environment. Archive hashes and the lock digest are
recorded in `cpan-archives.json`. The later `Makefile.PL`, `required.py` and
`diagnostics.py` only configure this library or check installed prerequisites;
they do not install CPAN code. A new sibling prerequisite must first be added
to the reviewed lock; prerequisite checks otherwise fail.

To refresh, in a workspace without credentials or private sibling sources:

```sh
# Select the exact SDK bin directory, including on hosts with another Mise Perl.
sdk_perl=$(mise which perl --tool perl@5.40.2.1)
export PATH="$(dirname "$sdk_perl"):$PATH"
python3 -B ci/lock_deps.py --cache /path/to/scratch/lock-cache
```

Update `ci/deps.txt` first when changing top-level versions. The generator uses
MetaCPAN release/provider metadata and Perl 5.40.2's core module list, resolves
required configure/build/runtime dependencies, downloads the archives, and
checks their SHA-256 against MetaCPAN without executing build scripts. Review
the generated diff, including constraints and providers. Then run the Python
CI tests and install into a **fresh** scratch CPAN directory with `ci/deps.py`.
Dynamic configure requirements or platform-specific requirements missing from
metadata fail against the local mirror; add the corresponding exact archive
to `ci/deps.txt`, regenerate, and repeat. Verify on Linux Beep as well as any
local platform before accepting a refresh. Never fall back to an online install.

## Checkout and the Beep isolation boundary

`ci/beep.json` declares sibling sources and paths. The certification runner
follows the latest `main` at CI time to break the mutual SHA-pin cycle; its
resolved commit is recorded and checked throughout that job. Other sibling
references remain immutable commits. Private references use only the
job-scoped, read-only token file through Git's credential pipe.

`ci/sources.py checkout` removes `/run/selecto-ci/creds/token` in a `finally`
block on success or failure. If the file is a read-only mount or cannot be
removed, checkout fails and the verifier stops before later stages. This
removes the verifier's file access; it does not revoke a token or remove copies
held by other processes. The credential is never placed in the environment or
persistent Git configuration by this verifier.

**Runner work remains:** repository ordering cannot prove that Beep has kept
the token file inaccessible during dependency builds. If Beep mounts it for the
whole job, even locked build code can read it. Nor does ordering stop a build
process from persisting until private sources arrive. Beep must prepare the
locked CPAN tree in a separate credential-free guest/process boundary, terminate
all builders, and hand an immutable dependency tree to a fresh verification
guest. Mount the scoped token only for checkout, then revoke/unmount it before
source execution (or supply a removable one-shot token file owned by the
verifier). Private sources must not be present in dependency preparation.
These runner/mount changes are outside this repository; they are not implemented
by the workflow. A Linux VM run must confirm the mount lifecycle and native XS
builds. A shared writable cache is not an isolation boundary.

The protected workflow runs mandatory PostgreSQL controls and distribution
tests using synthetic fixtures. Artifacts contain bounded stage statuses, TAP
counts/skips and source/runtime identities. Optional backends are not certified
by this workflow. No production database is used.
