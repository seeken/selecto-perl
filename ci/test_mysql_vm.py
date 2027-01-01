"""Check full-tier admission, service ownership, exact gates and cleanup."""
from contextlib import ExitStack
import json
import os
import shutil
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import deps
import mysql_vm


ROOT = Path(__file__).resolve().parent.parent


class MySQLVMTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        env = patch.dict(os.environ, {
            'SELECTO_CI_RUNNER_KIND': 'vm', 'SELECTO_TEST_TIER': 'full',
            'SELECTO_CI_EVIDENCE_DIR': temp.name,
        })
        env.start()
        self.addCleanup(env.stop)
        self.ids = []
        self.removed = []

    def fake_docker(self, *args, **kwargs):
        if args[0] == 'run':
            self.assertRegex(kwargs['env']['MYSQL_ROOT_PASSWORD'], r'^[0-9a-f]{48}$')
            self.assertNotIn('--rm', args)
            self.assertIn('127.0.0.1::3306', args)
            self.assertIn('/var/lib/mysql:rw,size=640m', args)
            self.assertRegex(args[-2], r'@sha256:[0-9a-f]{64}$')
            self.ids.append(str(len(self.ids) + 1) * 64)
            return self.ids[-1]
        if args[0] == 'rm':
            self.assertEqual(args[1], '-f')
            self.removed.append(args[-1])
            return ''
        if args[0] == 'port':
            return '127.0.0.1:' + str(52000 + len(self.ids))
        if 'stat' in args:
            return 'tmpfs'
        if 'SELECT 1' in args[-1]:
            self.assertIn('--ssl-mode=REQUIRED', args[-1])
            self.assertIn('-uplain', args[-1])
            self.assertRegex(kwargs['stdin'], r'^[0-9a-f]{48}\n$')
            return '1'
        if kwargs['stdin'].startswith('SELECT'):
            return '8.4.1' if args[-1] == 'mysql' else '11.4.1-MariaDB'
        self.assertIn('GRANT ALL ON selecto_test.*', kwargs['stdin'])
        self.assertNotIn('ON *.*', kwargs['stdin'])
        return ''

    def test_only_full_vm_can_provision(self):
        for kind, tier in [('local', 'full'), ('vm', 'fast'), ('vm', 'unknown')]:
            with patch.dict(os.environ, {'SELECTO_CI_RUNNER_KIND': kind, 'SELECTO_TEST_TIER': tier}), \
                    patch.object(mysql_vm, 'docker') as docker:
                with self.assertRaises(RuntimeError):
                    mysql_vm.run_full('flags')
                docker.assert_not_called()

    def test_both_existing_stages_keep_their_gates(self):
        with patch.object(mysql_vm, 'docker', self.fake_docker), patch('subprocess.run') as run:
            mysql_vm.run_full('strict flags')
        stage = [sys.executable, '-B', 'ci/run.py']
        self.assertEqual([call.args[0] for call in run.call_args_list], [
            ['script/with-local-deps', 'perl', '-Ilib', '-e', mysql_vm.PREFLIGHT],
            stage + ['unit', '--', 'script/with-local-deps', 'prove', '-lrv', 't'],
            stage + ['distribution-test', '--', 'script/with-local-deps',
                     'make', 'CCFLAGS=strict flags', 'test', 'TEST_VERBOSE=1'],
        ])
        for call in run.call_args_list:
            self.assertTrue(call.kwargs['check'])
            for name in ('MYSQL', 'MARIADB'):
                for suffix, role in (('_URL', 'root'), ('_PLAIN_URL', 'plain')):
                    url = call.kwargs['env']['SELECTO_PERL_TEST_' + name + suffix]
                    self.assertRegex(url, '^' + name.lower() + '://' + role + r':[0-9a-f]{48}@127\.0\.0\.1:52\d{3}/selecto_test$')
        self.assertEqual(self.removed, self.ids[::-1])
        report = (self.folder / 'mysql.json').read_text()
        self.assertEqual(set(json.loads(report)), {'mysql', 'mariadb'})
        self.assertNotIn('://', report)

    def test_failed_preflight_or_suite_is_not_a_pass(self):
        for pos in range(3):
            self.ids.clear()
            self.removed.clear()
            error = subprocess.CalledProcessError(1, ['failure'])
            with patch.object(mysql_vm, 'docker', self.fake_docker), \
                    patch('subprocess.run', side_effect=[None] * pos + [error]) as run:
                with self.assertRaises(subprocess.CalledProcessError):
                    mysql_vm.run_full('flags')
                self.assertEqual(run.call_count, pos + 1)
                self.assertEqual(self.removed, self.ids[::-1])

    def test_invalid_endpoint_storage_or_version_aborts_and_cleans_up(self):
        for bad in (['0.0.0.0:42000'], ['127.0.0.1:42000', 'ext4'], ['127.0.0.1:42000', 'tmpfs', '8.0.1']):
            cid = '1' * 64
            with patch.object(mysql_vm, 'docker', side_effect=[cid, *bad, '']) as docker, \
                    self.assertRaises(RuntimeError), ExitStack() as stack:
                mysql_vm.service(stack, 'mysql', mysql_vm.IMAGES['mysql'])
            docker.assert_called_with('rm', '-f', cid)

    def test_plain_mysql_login_is_required(self):
        cid = '1' * 64
        answers = [cid, '127.0.0.1:42000', 'tmpfs', '8.4.13', '', '0', '']
        with patch.object(mysql_vm, 'docker', side_effect=answers) as docker, \
                self.assertRaisesRegex(RuntimeError, 'plain MySQL login'), ExitStack() as stack:
            mysql_vm.service(stack, 'mysql', mysql_vm.IMAGES['mysql'])
        docker.assert_called_with('rm', '-f', cid)

    def test_driver_lock_adds_no_second_dbi_and_is_full_only(self):
        ci = ROOT / 'ci'
        base, _ = deps.lockfile(ci / 'deps.lock.json')
        full, _ = deps.lockfile(ci / 'deps.lock.json', ci / 'mysql-deps.lock.json')
        names = lambda lock: {d['distribution'] for d in lock['distributions']}
        self.assertNotIn('DBD-MariaDB', names(base))
        self.assertEqual(names(full) - names(base), {'DBD-MariaDB', 'Devel-CheckLib'})
        seeds = deps.profile(ci / 'deps.txt') + deps.profile(ci / 'mysql-deps.txt')
        deps.validate_lock(full, seeds, shutil.which('perl'), {})
        with self.assertRaisesRegex(ValueError, 'duplicate'):
            deps.lockfile(ci / 'deps.lock.json', ci / 'deps.lock.json')
        self.assertIn('if [ "${SELECTO_TEST_TIER:-full}" = full ]; then\n  set -- --mysql',
                      (ci / 'deps').read_text())
