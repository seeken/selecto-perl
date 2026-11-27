# Author checks

The release author gate uses Perl::Tidy **20260826** and Perl::Critic **1.156**.
Install the checkout's develop dependencies into a local library, then run:

```sh
cpanm -L local --installdeps --with-develop .
mise run author
script/with-local-deps perl script/author-check --report author-check.json
script/with-local-deps prove -lr xt
```

`script/author-check` checks maintained Perl files in `lib`, `bin`, `script` and
`xt`. It uses Perl::Tidy's default formatting and Perl::Critic's default severity
**5**, with ambient user/project profiles disabled so every author gets the
same checks. Pass files or directories as positional arguments for a focused
check. The complete gate reports the number of files needing formatting and the
number of critic violations, grouped by policy. `--report` writes the file and
line details as JSON. The JSON retains every raw default finding and its location. The gate also
reports effective findings after two reviewed decisions:

- PPI 1.291 presents Mojolicious-enabled native signatures as prototypes to Perl::Critic
  1.156. Only a subroutine parameter list containing a named variable is
  classified as a signature. Real Perl prototypes remain failures; the author
  policy test proves that distinction.
- Some production routines intentionally return a scalar `undef` for SQL NULL,
  absent optional metadata, failed conversions, compiler fallback or stream
  exhaustion. A bare `return` can remove elements in list or `map` context and
  change row shape. `xt/scalar-undef-reviewed.json` records each audited site's
  location and the SHA256 of its source file. Only those exact sites in that
  exact source receive a reviewed scalar-sentinel finding. New findings and
  changed files fail until reviewed; the policy test exercises both cases.
  Review the semantics before updating a file digest or adding a site; retain
  the explicit location list and rationale. `t/postgresql.t` covers positional
  NULL cells; stream tests cover exhaustion.

Two narrowly scoped `no strict 'refs'` statements in the PostgreSQL adapter
install version-gated and generated methods from trusted library names. Each
statement has a local critic annotation and an explanation; strict references
remain enabled outside those blocks.

Any formatting difference, tool error, version mismatch or effective critic
finding fails the gate. No whole-file or whole-rule critic exclusion is used.

These are author dependencies. Consumers do not need either tool to install or
use Selecto. `xt/author.t` skips when the author tools are absent; the explicit
`mise run author` release command requires both pinned tools and never treats
absence as success. The existing POD and Changes checks additionally use
`Test::Pod` and `Test::CPAN::Changes`.
