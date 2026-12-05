#!/usr/bin/env python3
"""Safe CI failure identities never include assertions or connection data."""
import importlib.util
import json
from pathlib import Path
import unittest
import os
import subprocess
import sys
import tempfile
import time

spec = importlib.util.spec_from_file_location('ci_run', Path(__file__).with_name('run.py'))
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)

class FailureSummaryTests(unittest.TestCase):
    def test_optional_duckdb_skip_does_not_allow_missing_native_components(self):
        config = json.loads((Path(runner.__file__).parent / 'beep.json').read_text())
        for stage in ('unit', 'distribution-test'):
            with self.subTest(stage=stage), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                (root / 'ci').mkdir()
                (root / 'ci/beep.json').write_text(json.dumps(config))
                env = {**os.environ, 'SELECTO_CI_EVIDENCE_DIR': str(root / 'proof')}
                for reason, expected in [('DBD::DuckDB unavailable', 'passed'),
                                         ('native components not installed', 'required_coverage_skipped')]:
                    output = 'ok 1 # skip ' + reason + '\nFiles=365, Tests=17749\n'
                    result = subprocess.run([sys.executable, '-B', str(Path(runner.__file__)),
                                             stage, '--', sys.executable, '-c', 'print(' + repr(output) + ')'],
                                            cwd=root, env=env, capture_output=True, text=True)
                    report = json.loads((root / 'proof' / (stage + '.json')).read_text())
                    self.assertEqual(report['status'], expected)
                    self.assertEqual(result.returncode == 0, expected == 'passed')
                    self.assertTrue(report['require_no_skips'])

    def test_only_exact_boundary_messages_are_reported(self):
        message = runner.BUILD_CHECK_MESSAGES[0]
        output = ('RuntimeError: ' + message + '\n'
                  'RuntimeError: postgres://secret-user:secret-password@secret-host/db\n'
                  'ValueError: ' + message + ' secret-token-value\n')
        self.assertEqual(runner.build_check_failures(output), [message])
        self.assertEqual(runner.build_check_failures('RuntimeError: arbitrary builder output'), [])


    def test_failed_indexes_and_continuations(self):
        records = runner.failed_tap_files('''Test Summary Report
-------------------
t/guard.t (Wstat: 512 (exited 2) Tests: 20 Failed: 4)
  Failed tests: 2-3, 8
                11
  Non-zero exit status: 2
''')
        self.assertEqual(records, [{'file': 't/guard.t', 'wait_status': 512,
            'exit_status': 2, 'tests': 20, 'failed': 4,
            'failed_test_indexes': [2, 3, 8, 11], 'index_parse_status': 'reported'}])

    def test_no_assertions_or_sensitive_values(self):
        output = '''not ok 1 - secret-token-value
# got postgres://secret-user:secret-password@secret-host/db
Test Summary Report
t/guard.t (Wstat: 65280 (exited 255) Tests: 1 Failed: 0)
  Parse errors: secret-token-value
'''
        report = json.dumps(runner.failed_tap_files(output))
        self.assertNotIn('secret-', report)
        self.assertNotIn('postgres://', report)
        self.assertEqual(runner.failed_tap_files(output)[0]['failed_test_indexes'], [])

    def test_untrusted_paths_and_non_summary_text_are_ignored(self):
        output = '''t/before.t (Wstat: 512 (exited 2) Tests: 2 Failed: 1)
Test Summary Report
t/../secret.t (Wstat: 512 (exited 2) Tests: 2 Failed: 1)
t/secret?token.t (Wstat: 512 (exited 2) Tests: 2 Failed: 1)
'''
        self.assertEqual(runner.failed_tap_files(output), [])

    def test_large_and_invalid_ranges_are_bounded(self):
        prefix = 'Test Summary Report\nt/guard.t (Wstat: 512 (exited 2) Tests: 100000 Failed: 99999)\n'
        record = runner.failed_tap_files(prefix + '  Failed tests: 1-99999\n')[0]
        self.assertEqual(record['index_parse_status'], 'bounded')
        self.assertEqual(record['failed_test_indexes'], [])
        record = runner.failed_tap_files(prefix + '  Failed tests: 0-5\n')[0]
        self.assertEqual(record['index_parse_status'], 'malformed')


class StageProcessTests(unittest.TestCase):
    def test_descendants_are_killed_after_success_failure_timeout_and_output_limit(self):
        for mode in ('success', 'failure', 'timeout', 'output_limit'):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                (root / 'ci').mkdir()
                rule = {'timeout_seconds': 1 if mode == 'timeout' else 10}
                (root / 'ci/beep.json').write_text(json.dumps({'stages': {'probe': rule}}))
                marker = root / 'escaped'
                child = 'import pathlib,time; time.sleep(1.5); pathlib.Path(' + repr(str(marker)) + ').touch(); time.sleep(30)'
                program = ('import subprocess,sys,time; subprocess.Popen([sys.executable,"-c",'
                           + repr(child) + ']); ')
                if mode == 'failure':
                    program += 'sys.exit(2)'
                elif mode == 'timeout':
                    program += 'time.sleep(30)'
                elif mode == 'output_limit':
                    program += 'sys.stdout.write("x" * (21 * 1024 * 1024)); sys.stdout.flush(); time.sleep(30)'
                result = subprocess.run([sys.executable, '-B', str(Path(runner.__file__)), 'probe', '--',
                                         sys.executable, '-c', program], cwd=root,
                                        env={**os.environ, 'SELECTO_CI_EVIDENCE_DIR': str(root / 'proof')},
                                        capture_output=True, text=True, timeout=15)
                report = json.loads((root / 'proof/probe.json').read_text())
                self.assertEqual(report['status'], {'success': 'passed', 'failure': 'command_failed',
                    'timeout': 'timeout', 'output_limit': 'output_limit'}[mode])
                self.assertEqual(result.returncode == 0, mode == 'success')
                time.sleep(1.6)
                self.assertFalse(marker.exists(), 'stage descendant survived cleanup')

if __name__ == '__main__':
    unittest.main()
