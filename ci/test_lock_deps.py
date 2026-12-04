#!/usr/bin/env python3
"""Metadata refresh never runs archive code and check mode never writes."""
import contextlib
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import lock_deps


class RefreshTests(unittest.TestCase):
    def test_every_admitted_archive_suffix_has_the_same_release_name(self):
        for suffix in ('.tar.gz', '.tar.bz2', '.tar.xz', '.tgz', '.zip'):
            with self.subTest(suffix=suffix), patch.object(lock_deps, 'api', return_value={}) as api:
                lock_deps.release('https://cpan.metacpan.org/authors/id/A/AB/ABC/Example-1' + suffix)
                api.assert_called_once_with('release/ABC/Example-1')

    def test_dynamic_config_is_recorded_and_flagged(self):
        meta = {'distribution': 'Example', 'version': '1', 'checksum_sha256': '0' * 64,
                'metadata': {'dynamic_config': 1, 'provides': {'Example': {'version': '1'}}},
                'dependency': [], 'main_module': 'Example'}
        with patch.object(lock_deps, 'core_modules', return_value={}), \
                patch.object(lock_deps, 'release', return_value=meta), \
                patch.object(lock_deps, 'download'), contextlib.redirect_stderr(io.StringIO()) as warning, \
                contextlib.redirect_stdout(io.StringIO()):
            lock = lock_deps.generate([('0' * 64, 'synthetic')], Path('/unused'))
        self.assertTrue(lock['distributions'][0]['dynamic_config'])
        self.assertIn('REVIEW dynamic_config: Example', warning.getvalue())

    def test_check_detects_drift_and_preserves_existing_lock(self):
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary) / 'lock.json'
            lock = {'distributions': []}
            content = json.dumps(lock, indent=2, sort_keys=True) + '\n'
            for existing, status in [(content, 0), ('{"old":true}\n', 1)]:
                output.write_text(existing)
                with patch('sys.argv', ['lock_deps.py', '--check', '--output', str(output),
                                         '--cache', temporary]), \
                        patch.object(lock_deps, 'profile', return_value=[]), \
                        patch.object(lock_deps, 'generate', return_value=lock), \
                        contextlib.redirect_stdout(io.StringIO()) as report:
                    self.assertEqual(lock_deps.main(), status)
                self.assertEqual(output.read_text(), existing)
                if status:
                    self.assertIn('+++ regenerated', report.getvalue())


if __name__ == '__main__':
    unittest.main()
