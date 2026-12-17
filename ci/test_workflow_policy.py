#!/usr/bin/env python3
"""Keep pull-request code off runners with private-source credentials."""
from pathlib import Path
import re
import ast
import unittest


ROOT = Path(__file__).resolve().parent.parent
WORKFLOWS = ROOT / '.github' / 'workflows'


def workflow_source(path):
    return '\n'.join(line.split('#', 1)[0] for line in path.read_text().splitlines())


# Conservative source policy: scan all executable CI/script source recursively,
# plus every workflow, including commands outside stage declarations. Exceptions
# are exact reviewed lines, never entire helper scripts or directories.
INSTALLER = re.compile(r"(?<![A-Za-z0-9_$-])(?:cpanm|cpan|cpm)(?![A-Za-z0-9_.\\-])|Makefile\.PL|installdeps|CPAN::(?:Shell|HandleConfig)|auto_install|\bmake\s+install\b")
ALLOWED = {
    'ci/build_user.py': {
        "return [perl, '-x', str(Path(perl).with_name('cpanm')), '--notest', '--from',",
        "'PERL_CPANM_HOME': str(home / 'cpanm')}",
    },
    'ci/deps.py': {"'PERL_CPANM_HOME': prefix / 'cpanm'}.items():"},
    'ci/verify': {'stage distribution-configure script/with-local-deps perl Makefile.PL'},
    # This separate workflow installs in a disposable Docker consumer, without
    # the private sibling checkout. Changes to these commands require review.
    'ci/single-backend/consumer.sh': {
        'cp "$(command -v cpanm)" /tmp/cpanm',
        'perl /tmp/cpanm --mirror https://cpan.metacpan.org --notest --local-lib-contained /tmp/consumer --installdeps .',
        'perl /tmp/cpanm --mirror https://cpan.metacpan.org --notest --local-lib-contained /tmp/consumer .',
        'if [[ -n $driver ]]; then perl /tmp/cpanm --mirror https://cpan.metacpan.org --notest --local-lib-contained /tmp/consumer "$driver"; fi',
    },
    # The live MySQL and MariaDB job installs in a disposable Docker container
    # too, also without the private sibling checkout.
    'ci/live-mysql/tests.sh': {
        'cp "$(command -v cpanm)" /tmp/cpanm',
        'perl /tmp/cpanm --quiet --mirror https://cpan.metacpan.org --notest --local-lib-contained /tmp/local --installdeps .',
        "perl /tmp/cpanm --quiet --mirror https://cpan.metacpan.org --notest --local-lib-contained /tmp/local 'DBD::MariaDB@1.24' 'DBD::Pg~>=3.21.2' 'DBD::SQLite@1.76'",
    },
    # Threaded and non-threaded XS verification runs in disposable Perl Docker
    # containers without the private sibling checkout.
    'ci/xs-threading/test.sh': {
        'cp "$(command -v cpanm)" /tmp/cpanm',
        'perl /tmp/cpanm --quiet --mirror https://cpan.metacpan.org --notest --local-lib-contained /tmp/local --installdeps .',
        'perl /tmp/cpanm --quiet --mirror https://cpan.metacpan.org --notest --local-lib-contained /tmp/local DBD::SQLite Excel::Writer::XLSX',
        'perl Makefile.PL',
    },
    'Makefile.PL': set(),
    'script/verify-rules-package': {
        'perl Makefile.PL', 'perl Makefile.PL INSTALL_BASE="$stage/installed"',
    },
}



def test_installer_calls(path):
    # Test fixtures contain installer text. Inspect execution sinks, including
    # commands assigned to variables, instead of exempting executable tests.
    tree = ast.parse(path.read_text())
    assignments = {}
    for node in ast.walk(tree):
        if isinstance(node, ast.Assign):
            for target in node.targets:
                if isinstance(target, ast.Name):
                    assignments.setdefault(target.id, []).append(node.value)

    def strings(node, seen=frozenset()):
        if isinstance(node, ast.Constant) and isinstance(node.value, str):
            yield node.value
        elif isinstance(node, ast.Name) and node.id not in seen:
            for value in assignments.get(node.id, []):
                yield from strings(value, seen | {node.id})
        else:
            for child in ast.iter_child_nodes(node):
                yield from strings(child, seen)

    sinks = {'run', 'Popen', 'call', 'check_call', 'check_output', 'getoutput',
             'getstatusoutput', 'system', 'execl', 'execv', 'execvp', 'execvpe'}
    lines = path.read_text().splitlines()
    return [(node.lineno, lines[node.lineno - 1].strip()) for node in ast.walk(tree)
            if isinstance(node, ast.Call)
            and (node.func.attr if isinstance(node.func, ast.Attribute)
                 else node.func.id if isinstance(node.func, ast.Name) else '') in sinks
            and any(INSTALLER.search(value) for argument in node.args for value in strings(argument))]

def installer_violations(root):
    paths = [*sorted((root / 'ci').rglob('*')), *sorted((root / 'script').rglob('*')),
             *sorted((root / '.github/workflows').glob('*.y*ml')), root / 'Makefile.PL']
    violations = []
    for path in paths:
        if not path.is_file() or path.suffix in ('.json', '.txt', '.md', '.pyc'):
            continue
        relative = str(path.relative_to(root))
        if path.name.startswith('test_') and path.suffix == '.py':
            violations.extend((relative, number, text) for number, text in test_installer_calls(path))
            continue
        for number, line in enumerate(path.read_text().splitlines(), 1):
            text = line.strip()
            if text.startswith('#'):
                continue
            if INSTALLER.search(text) and text not in ALLOWED.get(relative, set()):
                violations.append((relative, number, text))
    return violations


class WorkflowPolicyTests(unittest.TestCase):
    def test_no_workflow_runs_pull_request_code(self):
        # Every job runs on a private CI runner, which holds private-source credentials, so
        # no workflow may run on pull requests: only reviewed main commits.
        workflows = sorted(WORKFLOWS.glob('*.y*ml'))
        self.assertTrue(workflows, 'no workflows found')
        for path in workflows:
            source = workflow_source(path)
            self.assertNotRegex(source, r'\bpull_request(?:_target)?\b',
                                f'{path.name} runs pull-request code')
            runner_lines = [line.strip() for line in source.splitlines()
                            if re.match(r'^\s*runs-on\s*:', line)]
            self.assertTrue(runner_lines, f'{path.name} has no explicit runner')
            for line in runner_lines:
                self.assertEqual(line, 'runs-on: [self-hosted, beep-vm]',
                                 f'{path.name} uses a runner other than beep-vm')
            jobs = len(runner_lines)
            self.assertEqual(source.count("if: github.ref == 'refs/heads/main'"), jobs,
                             f'{path.name} has a job not limited to main')

    def test_private_verifier_accepts_only_main_commits(self):
        source = workflow_source(WORKFLOWS / 'ci.yml')
        self.assertNotRegex(source, r'\bpull_request(?:_target)?\b')
        self.assertIn("if: github.ref == 'refs/heads/main'", source)
        self.assertIn('ref: ${{ github.sha }}', source)
        self.assertIn('runs-on: [self-hosted, beep-vm]', source)
        self.assertRegex(source, r'(?m)^\s*run: mise exec \S.* -- ci/verify\s*$')

    def test_sdk_is_shared_without_opening_the_runner_home(self):
        source = workflow_source(WORKFLOWS / 'ci.yml')
        self.assertIn('MISE_DATA_DIR: /opt/hostedtoolcache/mise', source)
        prepare = source.index('sudo install -d -m 0755')
        self.assertLess(prepare, source.index('uses: jdx/mise-action@'))
        self.assertNotRegex(source, r'chmod.*(?:/home/runner|\$HOME)')

    def test_locked_install_precedes_checkout_and_all_source_execution(self):
        verify = (ROOT / 'ci/verify').read_text()
        stages = [line for line in verify.splitlines() if line.startswith('stage ')]
        self.assertEqual(stages[:2], ['stage dependencies ci/deps',
                                    'stage checkout python3 -B ci/sources.py checkout'])
        self.assertEqual(sum('ci/deps' in line for line in verify.splitlines()), 1)
        after_install = verify.split('stage dependencies ci/deps', 1)[1]
        self.assertNotRegex(after_install, r'build_user|lock_deps|ci/deps')
        self.assertIn('ci/deps.py --unprivileged', (ROOT / 'ci/deps').read_text())
        workflow = workflow_source(WORKFLOWS / 'ci.yml')
        self.assertIn('sudo apt-get update', workflow)
        self.assertIn('sudo apt-get install --yes', workflow)
        self.assertNotRegex('\n'.join(stages[2:]), r'cpanm|installdeps|lock_deps')
        self.assertIn('TOKEN.unlink(missing_ok=True)', (ROOT / 'ci/sources.py').read_text())

    def test_no_online_dependency_resolution_or_later_installer(self):
        import deps
        lock, _ = deps.lockfile(ROOT / 'ci/deps.lock.json')
        self.assertGreater(len(lock['distributions']), 11, 'transitive closure absent')
        mirror = Path('/synthetic/locked-mirror')
        command = deps.install_command('/sdk/perl', Path('/cpan'), mirror, ['/locked/archive'])
        self.assertEqual(command, ['/sdk/perl', '-x', '/sdk/cpanm', '--notest',
                                  '--from', mirror.as_uri(), '--local-lib-contained',
                                  '/cpan', 'file:///locked/archive'])
        self.assertEqual(installer_violations(ROOT), [])

    def test_installer_scan_covers_non_stage_nested_and_workflow_commands(self):
        import tempfile
        import shutil
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            shutil.copytree(ROOT / 'ci', root / 'ci')
            shutil.copytree(WORKFLOWS, root / '.github/workflows')
            shutil.copytree(ROOT / 'script', root / 'script')
            for relative, command in [
                ('ci/verify', 'script/with-local-deps cpanm Unlisted'),
                ('ci/nested/helper.sh', 'perl /tmp/cpanm Unlisted'),
                ('ci/single-backend/consumer.sh', 'cpm install Unlisted'),
                ('ci/nested/helper.py', "subprocess.run(['cpm', 'install', 'Unlisted'])"),
                ('ci/nested/test_later.py', "command = ['cpanm', 'Unlisted']; subprocess.run(command)"),
                ('ci/postgres-vm', 'cpan Unlisted'),
                ('script/with-local-deps', 'perl Makefile.PL && make install'),
                ('.github/workflows/ci.yml', '      - run: cpm install Unlisted')]:
                path = root / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                with path.open('a') as output:
                    output.write('\n' + command + '\n')
                with self.subTest(path=relative):
                    self.assertTrue(any(file == relative and text == command.strip()
                                        for file, _, text in installer_violations(root)))


if __name__ == '__main__':
    unittest.main()
