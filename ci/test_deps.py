#!/usr/bin/env python3
"""Exercise lock admission, archive integrity and the restricted installer boundary."""
import gzip
import io
import shutil
import hashlib
import json
import os
from pathlib import Path
import tempfile
import unittest
from urllib.parse import urlparse
from unittest.mock import patch

import deps

ROOT = Path(__file__).resolve().parent.parent


class LockedDependencyTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve() / 'selecto-perl'
        self.root.mkdir()
        # Never inherit the real job evidence path, even when main is mocked.
        self.environment = patch.dict(os.environ, {
            'SELECTO_CI_EVIDENCE_DIR': str(self.root / 'evidence'),
            'SELECTO_CI_RUNNER_KIND': 'unit-test'})
        self.environment.start()
        self.addCleanup(self.environment.stop)
        self.lock = json.loads((ROOT / 'ci/deps.lock.json').read_text())
        (self.root / 'ci').mkdir()
        (self.root / 'ci/beep.json').write_text(json.dumps({'sources': [
            {'repository': 'seeken/synthetic-sibling'}]}))

    def test_lock_rejects_unversioned_unhashed_or_duplicate_distributions(self):
        for field, value in [('version', '*'), ('sha256', 'bad'),
                             ('url', 'https://example.invalid/Other-1.tar.gz')]:
            with self.subTest(field=field):
                lock = json.loads(json.dumps(self.lock))
                lock['distributions'][0][field] = value
                path = self.root / 'lock.json'
                path.write_text(json.dumps(lock))
                with self.assertRaises(ValueError):
                    deps.lockfile(path)
        self.lock['distributions'].append(self.lock['distributions'][0])
        path.write_text(json.dumps(self.lock))
        with self.assertRaises(ValueError):
            deps.lockfile(path)

    def test_main_refuses_seed_drift_before_downloading(self):
        with patch.dict(os.environ, {'SELECTO_CI_CPAN_DIR': str(self.root / 'cpan')}), \
                patch('sys.argv', ['deps.py']), patch.object(deps, 'ROOT', self.root), \
                patch.object(deps, 'profile', return_value=[('0' * 64, 'synthetic')]), \
                patch.object(deps, 'download') as download:
            with self.assertRaisesRegex(ValueError, 'seeds drifted'):
                deps.main()
            download.assert_not_called()

    def test_hash_mismatch_aborts_before_installation(self):
        body = b'synthetic archive'
        url = 'https://cpan.metacpan.org/authors/id/A/AB/ABC/Example-1.tar.gz'
        digest = hashlib.sha256(body).hexdigest()
        archive = self.root / digest / 'Example-1.tar.gz'
        archive.parent.mkdir()
        archive.write_bytes(body)
        files, proof = deps.download([(digest, url)], self.root)
        self.assertEqual(files, [str(archive)])
        self.assertEqual(proof[0]['bytes'], len(body))
        archive.write_bytes(b'changed')
        with self.assertRaisesRegex(ValueError, 'SHA256 mismatch'):
            deps.download([(digest, url)], self.root)

    def test_mirror_contains_only_locked_providers_and_archives(self):
        files = []
        for index, item in enumerate(self.lock['distributions']):
            file = self.root / str(index)
            file.write_bytes(b'synthetic archive')
            files.append(str(file))
        mirror = self.root / 'mirror'
        deps.local_mirror(self.lock, files, mirror)
        content = gzip.decompress((mirror / 'modules/02packages.details.txt.gz').read_bytes()).decode()
        entries = content.split('\n\n', 1)[1].splitlines()
        expected = {f"{m} {v} {item['url'].split('/authors/id/', 1)[1]}"
                    for item in self.lock['distributions'] for m, v in item['provides'].items()}
        self.assertEqual(set(entries), expected)
        self.assertEqual(len(list((mirror / 'authors').rglob('*.gz'))) +
                         len(list((mirror / 'authors').rglob('*.tgz'))), len(files))
        self.assertNotIn('Unlisted::Dependency', content)

    def test_preexisting_sibling_or_cpan_tree_blocks_builders(self):
        for existing in (self.root.parent / 'synthetic-sibling', self.root / 'cpan/lib'):
            with self.subTest(existing=existing):
                existing.mkdir(parents=True)
                try:
                    with patch.dict(os.environ, {'SELECTO_CI_CPAN_DIR': str(self.root / 'cpan')}), \
                            patch('sys.argv', ['deps.py']), \
                            patch.object(deps, 'ROOT', self.root), \
                            patch.object(deps, 'download') as download:
                        with self.assertRaises(ValueError):
                            deps.main()
                        download.assert_not_called()
                finally:
                    existing.rmdir()

    def test_guest_cannot_use_runner_identity_for_builds(self):
        item = self.lock['distributions'][0]
        for arguments in ([], ['--unprivileged']):
            prefix = self.root / ('isolated' if arguments else 'runner')
            with self.subTest(arguments=arguments), \
                    patch.dict(os.environ, {'SELECTO_CI_CPAN_DIR': str(prefix), 'SELECTO_CI_RUNNER_KIND': 'vm'}), \
                    patch('sys.argv', ['deps.py', *arguments]), patch.object(deps, 'ROOT', self.root), \
                    patch.object(deps, 'profile', return_value=[(item['sha256'], item['url'])]), \
                    patch.object(deps, 'validate_lock'), patch.object(deps, 'download', return_value=([], [])), \
                    patch.object(deps, 'local_mirror'), patch.object(deps.subprocess, 'run') as run:
                if arguments:
                    run.return_value.returncode = 0
                    self.assertEqual(deps.main(), 0)
                    command = run.call_args.args[0]
                    self.assertEqual(command[:2], ['sudo', '-n'])
                    self.assertIn('-I', command)
                    self.assertIn(str(self.root / 'ci/build_user.py'), command)
                else:
                    with self.assertRaisesRegex(ValueError, 'unprivileged identity'):
                        deps.main()
                    run.assert_not_called()

    def test_installer_cannot_receive_external_options_or_module_paths(self):
        prefix = self.root / 'cpan'
        files = []
        for index in range(len(self.lock['distributions'])):
            archive = self.root / ('Example-' + str(index) + '.tar.gz')
            archive.write_bytes(b'fixture')
            files.append(str(archive))
        item = self.lock['distributions'][0]
        # Exercise the full lock, but only one seed is an explicit build target.
        lock = self.lock
        with patch.dict(os.environ, {'SELECTO_CI_CPAN_DIR': str(prefix),
                                     'PERL_CPANM_OPT': '--mirror https://example.invalid',
                                     'PERL5LIB': '/untrusted', 'PERL5OPT': '-MUntrusted',
                                     'PERLLIB': '/untrusted', 'PERL5DB': 'untrusted',
                                     'MAKEFLAGS': '-f untrusted', 'CC': 'untrusted',
                                     'LD_PRELOAD': '/untrusted', 'SECRET_TOKEN': 'synthetic'}), \
                patch('sys.argv', ['deps.py']), \
                patch.object(deps, 'ROOT', self.root), \
                patch.object(deps, 'lockfile', return_value=(lock, [])), \
                patch.object(deps, 'download', return_value=(files, [])), \
                patch.object(deps, 'profile', return_value=[(item['sha256'], item['url'])]), \
                patch.object(deps, 'validate_lock'), \
                patch.object(deps.subprocess, 'run') as run:
            run.return_value.returncode = 0
            self.assertEqual(deps.main(), 0)
            command = run.call_args.args[0]
            env = run.call_args.kwargs['env']
            self.assertTrue(command[command.index('--from') + 1].startswith('file:///'))
            self.assertNotIn('PERL_CPANM_OPT', env)
            self.assertNotIn('PERL5LIB', env)
            self.assertNotIn('PERL5OPT', env)
            self.assertEqual(set(env) - {'PATH', 'LANG', 'SDKROOT'},
                             {'HOME', 'TMPDIR', 'PERL_CPANM_HOME'})
            self.assertEqual(env['PERL_CPANM_HOME'], str(prefix / 'cpanm'))
            self.assertEqual(command[8:], [(Path(urlparse(command[5]).path) / 'authors/id' /
                item['url'].split('/authors/id/', 1)[1]).as_uri()])


class LockClosureTests(unittest.TestCase):
    def test_committed_seeds_and_every_requirement_agree_with_sdk_core(self):
        lock, _ = deps.lockfile(ROOT / 'ci/deps.lock.json')
        seeds = deps.profile(ROOT / 'ci/deps.txt')
        deps.validate_lock(lock, seeds, shutil.which('perl'), {})

    def test_seed_and_requirement_drift_fail_before_download_or_build(self):
        lock, _ = deps.lockfile(ROOT / 'ci/deps.lock.json')
        with self.assertRaisesRegex(ValueError, 'seeds drifted'):
            deps.validate_lock(lock, [('0' * 64, 'synthetic')], shutil.which('perl'), {})
        for module, version in [('Missing::Synthetic::Dependency', '0'), ('strict', '9999')]:
            changed = json.loads(json.dumps(lock))
            changed['distributions'][0]['requires'].append(
                {'module': module, 'version': version, 'phase': 'configure'})
            with self.subTest(module=module), self.assertRaisesRegex(ValueError, 'closure invalid'):
                deps.validate_lock(changed, deps.profile(ROOT / 'ci/deps.txt'), shutil.which('perl'), {})


class EvidenceGuardTests(unittest.TestCase):
    def test_dependency_test_suite_preserves_real_evidence(self):
        with tempfile.TemporaryDirectory() as temporary:
            evidence = Path(temporary) / 'cpan-archives.json'
            content = '{"locked_archives":["REAL synthetic sentinel"]}\n'
            evidence.write_text(content)
            with patch.dict(os.environ, {'SELECTO_CI_EVIDENCE_DIR': temporary}):
                result = unittest.TextTestRunner(stream=io.StringIO()).run(
                    unittest.defaultTestLoader.loadTestsFromTestCase(LockedDependencyTests))
            self.assertTrue(result.wasSuccessful(), result.errors or result.failures)
            self.assertEqual(evidence.read_text(), content)


if __name__ == '__main__':
    unittest.main()
