#!/usr/bin/env python3
"""Keep pull-request code off the private-source beep runners."""
from pathlib import Path
import re
import ast
import unittest


ROOT = Path(__file__).resolve().parent.parent
WORKFLOWS = ROOT / '.github' / 'workflows'


def workflow_source(path):
    return '\n'.join(line.split('#', 1)[0] for line in path.read_text().splitlines())


class WorkflowPolicyTests(unittest.TestCase):
    def test_no_workflow_runs_pull_request_code(self):
        # Every job runs on beep, which holds private-source credentials, so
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

    def test_locked_install_precedes_checkout_and_all_source_execution(self):
        verify = (ROOT / 'ci/verify').read_text()
        stages = [line for line in verify.splitlines() if line.startswith('stage ')]
        self.assertEqual(stages[:2], ['stage dependencies ci/deps',
                                    'stage checkout python3 -B ci/sources.py checkout'])
        self.assertEqual(sum('ci/deps' in line for line in stages), 1)
        self.assertNotRegex('\n'.join(stages[2:]), r'cpanm|installdeps|lock_deps')
        self.assertIn('TOKEN.unlink(missing_ok=True)', (ROOT / 'ci/sources.py').read_text())

    def test_no_online_dependency_resolution_or_later_installer(self):
        import deps
        lock, _ = deps.lockfile(ROOT / 'ci/deps.lock.json')
        self.assertGreater(len(lock['distributions']), 11, 'transitive closure absent')
        mirror = Path('/synthetic/locked-mirror')
        command = deps.install_command('/sdk/perl', Path('/cpan'), mirror, ['/locked/archive'])
        self.assertEqual(command, ['/sdk/perl', '-x', '-S', 'cpanm', '--notest',
                                  '--from', mirror.as_uri(), '--local-lib-contained',
                                  '/cpan', '/locked/archive'])
        # Options from the runner must not append a public mirror after --from.
        installer = (ROOT / 'ci/deps.py').read_text()
        self.assertIn("key.startswith('PERL_CPANM_')", installer)
        for file in ('ci/required.py', 'ci/diagnostics.py', 'Makefile.PL'):
            source = (ROOT / file).read_text()
            self.assertNotRegex(source, r'cpanm|installdeps|CPAN::(?:Shell|HandleConfig)|auto_install')
        # Only the dependency stage and explicit refresh tool may invoke cpanm.
        for path in (ROOT / 'ci').glob('*.py'):
            if path.name in ('deps.py', 'lock_deps.py') or path.name.startswith('test_'):
                continue
            tree = ast.parse(path.read_text())
            strings = [node.value for node in ast.walk(tree)
                       if isinstance(node, ast.Constant) and isinstance(node.value, str)]
            self.assertFalse(any('cpanm' in value for value in strings), path.name)


if __name__ == '__main__':
    unittest.main()
