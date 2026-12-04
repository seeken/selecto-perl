#!/usr/bin/env python3
"""Exercise lock admission, archive integrity and the restricted installer boundary."""
import gzip
import hashlib
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import deps

ROOT = Path(__file__).resolve().parent.parent


class LockedDependencyTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve() / 'selecto-perl'
        self.root.mkdir()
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

    def test_installer_cannot_receive_external_options_or_module_paths(self):
        prefix = self.root / 'cpan'
        archive = self.root / 'Example.tar.gz'
        archive.write_bytes(b'fixture')
        item = self.lock['distributions'][0]
        # Exercise main through command execution with a single synthetic archive.
        lock = {**self.lock, 'distributions': [item]}
        with patch.dict(os.environ, {'SELECTO_CI_CPAN_DIR': str(prefix),
                                     'PERL_CPANM_OPT': '--mirror https://example.invalid',
                                     'PERL5LIB': '/untrusted', 'PERL5OPT': '-MUntrusted'}), \
                patch('sys.argv', ['deps.py']), \
                patch.object(deps, 'ROOT', self.root), \
                patch.object(deps, 'lockfile', return_value=(lock, [])), \
                patch.object(deps, 'download', return_value=([str(archive)], [])), \
                patch.object(deps.subprocess, 'check_output', return_value='v5.40.2'), \
                patch.object(deps.subprocess, 'run') as run:
            run.return_value.returncode = 0
            self.assertEqual(deps.main(), 0)
            command = run.call_args.args[0]
            env = run.call_args.kwargs['env']
            self.assertTrue(command[command.index('--from') + 1].startswith('file:///'))
            self.assertNotIn('PERL_CPANM_OPT', env)
            self.assertNotIn('PERL5LIB', env)
            self.assertNotIn('PERL5OPT', env)
            self.assertEqual(env['PERL_CPANM_HOME'], str(prefix / 'cpanm'))


if __name__ == '__main__':
    unittest.main()
