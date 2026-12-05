# CI verification

The complete verifier runs on disposable CI VM guests only for a `main` push
or a manual dispatch of `main`, and checks out the event's immutable commit SHA.
No workflow accepts pull-request events. `ci/test_workflow_policy.py` checks
these restrictions and the dependency/checkout ordering.

The actual runtime is Perl 5.40.2, relocatable SDK 5.40.2.1, with Mise 2026.10.3
and Python 3.14.3. Core Perl modules, cpanm and native build tools are part of the
pinned SDK/runner baseline; CPAN distributions are locked separately.

The workflow installs mise SDKs under `/opt/hostedtoolcache/mise`, prepared
runner-owned with mode 0755 before mise-action runs. The CPAN build uid can
execute Perl there while `/home/runner` retains its private permissions.
Dependency-stage reports include only exact, source-authored boundary failure
messages; arbitrary builder stderr remains private.

## Locked CPAN preparation

`ci/deps.txt` selects exact top-level archive URLs and hashes.
`ci/deps.lock.json` contains every non-core distribution needed to configure,
build and install them, including transitive runtime dependencies, exact
versions, module providers, dynamic-configuration flags and SHA-256 hashes.
It also records the exact seed set; installation fails if the seeds drift or
any configure/build/runtime requirement is absent or version-incompatible with
the locked providers and Perl 5.40.2 core modules. Dependencies' own test suites are
not installed or run (`--notest`); the library's complete tests run afterward.
The optional OpenTelemetry bridge is exercised against the locked real API/SDK
with an in-memory processor. The protocol fixture and native components
checkouts are pinned in `ci/beep.json`. Components are required for the native Explorer parity tests;
`required.py` loads both components modules before the suite and diagnostics
check their paths against the declared checkout. Their CPAN prerequisites are
already in the reviewed dependency lock. The components repository must also
be enrolled in the runner's sibling credential scope and GitHub App access.
Optional database drivers outside the CI dependency manifest
remain outside this CI profile (including `DBD::DuckDB unavailable` from
the read-clock test); temporal tests name the missing driver or URL
so the existing backend-specific skip policy does not mask missing PostgreSQL
or SQLite coverage.

`ci/verify` installs this closure into `SELECTO_CI_CPAN_DIR` **before** sibling
checkout. It refuses a workspace already containing a declared sibling.
`ci/deps.py` downloads and checks every archive before invoking any builder. It
creates a fresh local CPAN mirror containing only those archives and providers,
then invokes cpanm with `--from file:///...` (mirror-only resolution). Only
seed archives are explicit arguments, expressed as local `file://` URLs so
cpanm retains distribution identities and builds each distribution once.
Transitive archives are reached through the generated index. An absent
or incompatible dependency fails; no online resolver or fallback mirror is
configured. The installer environment is allowlisted: PATH, LANG, a fresh HOME and TMPDIR,
and PERL_CPANM_HOME; local macOS verification also admits SDKROOT. Perl paths,
compiler/make hooks, loader variables, credentials and cpanm options from the
job environment are not passed to the installer. Archive hashes and the lock digest are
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
# Regenerate and diff without overwriting the committed lock:
python3 -B ci/lock_deps.py --check --cache /path/to/scratch/lock-cache
```

Update `ci/deps.txt` first when changing top-level versions. The generator uses
MetaCPAN release/provider metadata and Perl 5.40.2's core module list, resolves
required configure/build/runtime dependencies, downloads the archives, and
checks their SHA-256 against MetaCPAN without executing build scripts. Review
the generated diff, including constraints, providers and each `dynamic_config`
flag. Dynamic distributions (including unknown metadata treated conservatively
as dynamic) also produce an explicit review warning. Transitive resolution uses
current MetaCPAN metadata, so `--check` detects drift at the time it runs; it is
not an offline historical resolver. Then run the Python
CI tests and install into a **fresh** scratch CPAN directory with `ci/deps.py`.
Dynamic configure requirements or platform-specific requirements missing from
metadata fail against the local mirror; add the corresponding exact archive
to `ci/deps.txt`, regenerate, and repeat. Verify on Linux CI as well as any
local platform before accepting a refresh. Never fall back to an online install.

## Checkout and the CI isolation boundary

the CI dependency manifest declares sibling sources and paths. The certification runner
follows the latest `main` at CI time to break the mutual SHA-pin cycle; its
resolved commit is recorded and checked throughout that job. Other sibling
references remain immutable commits. Private references use only the
job-scoped, read-only token file through Git's credential pipe.

`ci/sources.py checkout` removes `/run/selecto-ci/creds/token` in a `finally`
block on success or failure. If the file is a read-only mount or cannot be
removed, checkout fails and the verifier stops before later stages. The unlink
removes that pathname; it neither revokes the token nor removes
other copies. The credential is never placed in the environment or persistent
Git configuration by this verifier.

`ci/deps` requires the disposable Linux guest path. The reviewed job uses its
existing sudo permission to run `ci/build_user.py`, which creates a fresh system
user with its own group, no login shell and no sudo grants. It verifies that
this uid cannot read/traverse the credentials directory, read the token, or
read the virtio job disk. It also verifies that the uid can execute the mise
Perl SDK, then runs the locked installer with `env -i` and
`setpriv --no-new-privs`. Only a copy of the locked mirror, a fresh build HOME,
temporary directory and install prefix are supplied. Builders never run as
`runner`. The workflow's own `sudo apt-get` preparation still runs as `runner`.

Before dependency preparation returns, the root supervisor kills **every**
process with the builder's real or effective uid (including processes that
called `setsid`), repeating the uid sweep up to 50 times. It asserts none
remain and copies the installed output into
root-owned directories with setuid/setgid and group/other writes disabled. It
refuses special files (including FIFOs) and escaping symlinks, removes the
throwaway user, and fails closed on cleanup errors. No
checkout follows a failed dependency stage. Separately, `ci/run.py` kills each
stage's process group on success, failure, timeout, output limit or an exception;
this covers descendants that remain in that group. The uid sweep is the build
boundary for descendants that leave it. Local macOS `ci/deps.py` verification
uses the same lock, mirror, environment allowlist and seed arguments without
creating a Linux user. Unit tests dry-run the Linux supervisor; they do not prove
the real guest permissions, sudo policy, uid cleanup or Linux XS builds.

The throwaway uid isolates build-time code only. Installed modules are later
loaded and executed by tests and tools as `runner`, which has passwordless sudo
and access to the attached job disk. Publication does not sandbox that later
module execution.

**Runner work remains:** `selecto-ci/images/vm/selecto-ci-guest` extracts the job
tar from `/dev/disk/by-id/virtio-selecto-ci-job`, then leaves that read-only disk
attached. The token remains in that tar even after the extracted token pathname
is unlinked. `images/vm/user-data.tmpl` gives `runner` passwordless
`ALL=(ALL) NOPASSWD:ALL` sudo, so later code running as `runner` can still read
the disk as root and recover the token. The build uid cannot do that; the
verifier's `runner` uid remains root-capable. The pathname unlink is therefore
not a credential boundary for source execution.

To close this residual gap, change the runner to detach/remove the job disk
after extraction and expose a removable one-shot checkout credential with no
other guest-readable copies, then revoke/remove it before source execution.
Alternatively, use a separate credential-free dependency guest, a checkout
service that never gives the verification guest the token/job tar, and an
unprivileged verification job without passwordless sudo after native
prerequisite setup. Dropping sudo alone is insufficient while the extracted
token remains runner-owned. These runner changes are outside this repository
and are not implemented here. A Linux CI VM run must still confirm the new
uid boundary, cleanup, permission checks and native XS/DBD builds. A shared
writable cache is not an isolation boundary.

The protected workflow runs mandatory PostgreSQL controls and distribution
tests using synthetic fixtures. Artifacts contain bounded stage statuses, TAP
counts/skips and source/runtime identities. Optional backends are not certified
by this workflow. No production database is used.
