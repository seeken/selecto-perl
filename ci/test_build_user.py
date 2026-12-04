#!/usr/bin/env python3
"""Dry-run Linux privilege orchestration without creating a user on this host."""
from pathlib import Path
from types import SimpleNamespace
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import build_user


class BuildIdentityTests(unittest.TestCase):
    def test_guest_boundary_requires_inaccessible_creds_and_disk(self):
        with patch.object(Path, 'exists', return_value=True), \
                patch.object(build_user.subprocess, 'run') as run:
            build_user.check_boundary('synthetic-builder')
            self.assertEqual([call.args[0] for call in run.call_args_list], [
                ['sudo', '-n', '-u', 'synthetic-builder', '--', 'test', '!', access, path]
                for path, access in [('/run/selecto-ci/creds', '-r'),
                                     ('/run/selecto-ci/creds', '-x'),
                                     ('/run/selecto-ci/creds/token', '-r'),
                                     ('/dev/disk/by-id/virtio-selecto-ci-job', '-r')]])
        with patch.object(Path, 'exists', return_value=False), self.assertRaises(ValueError):
            build_user.check_boundary('synthetic-builder')
        with patch.object(Path, 'exists', return_value=True), \
                patch.object(build_user.subprocess, 'run', side_effect=subprocess.CalledProcessError(1, 'test')), \
                self.assertRaises(subprocess.CalledProcessError):
            build_user.check_boundary('synthetic-builder')

    def test_build_is_unprivileged_and_users_are_reaped_before_publish(self):
        for status in (0, 1):
            with self.subTest(status=status), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                mirror = root / 'mirror'; mirror.mkdir()
                seed = mirror / 'seed.tar.gz'; seed.write_bytes(b'synthetic')
                events = []

                def run(command, **kwargs):
                    events.append(command)
                    if 'setpriv' in command:
                        # The source mirror is a 0700 TemporaryDirectory in CI.
                        # Its copy must be traversable by the new build uid.
                        from urllib.parse import urlparse
                        local = Path(urlparse(command[command.index('--from') + 1]).path)
                        self.assertEqual(local.stat().st_mode & 0o777, 0o755)
                    return SimpleNamespace(returncode=status if 'setpriv' in command else 0)

                with patch.object(build_user.os, 'geteuid', return_value=0), \
                        patch.object(Path, 'is_dir', return_value=True), \
                        patch.object(build_user.pwd, 'getpwnam', return_value=SimpleNamespace(pw_uid=12345, pw_gid=12345)), \
                        patch.object(build_user.os, 'chown'), \
                        patch.object(build_user, 'check_boundary', side_effect=lambda user: events.append('boundary')), \
                        patch.object(build_user, 'stop_user', side_effect=lambda user: events.append('stop')), \
                        patch.object(build_user, 'publish', side_effect=lambda *args: events.append('publish')), \
                        patch.object(build_user.subprocess, 'run', side_effect=run):
                    self.assertEqual(build_user.build('/sdk/perl', root / 'prefix', mirror, [seed]), status)
                command = next(event for event in events if isinstance(event, list) and 'setpriv' in event)
                user = events[0][-1]
                self.assertEqual(events[0], ['useradd', '--system', '--user-group', '--no-create-home',
                                             '--shell', '/usr/sbin/nologin', user])
                self.assertEqual(command[:9], ['sudo', '-n', '-u', user, '--', 'setpriv',
                                               '--no-new-privs', 'env', '-i'])
                self.assertTrue(any(value.startswith('HOME=/tmp/selecto-cpan-') for value in command))
                self.assertNotIn('SELECTO_CI_EVIDENCE_DIR', ' '.join(command))
                self.assertEqual(events[-2:], ['stop', ['userdel', user]])
                if status == 0:
                    self.assertLess(events.index('stop'), events.index('publish'))
                else:
                    self.assertNotIn('publish', events)

    def test_cleanup_failure_prevents_publication(self):
        with tempfile.TemporaryDirectory() as temporary:
            mirror = Path(temporary)
            with patch.object(build_user.os, 'geteuid', return_value=0), \
                    patch.object(Path, 'is_dir', return_value=True), \
                    patch.object(build_user.pwd, 'getpwnam', return_value=SimpleNamespace(pw_uid=12345, pw_gid=12345)), \
                    patch.object(build_user.os, 'chown'), patch.object(build_user, 'check_boundary'), \
                    patch.object(build_user.subprocess, 'run', return_value=SimpleNamespace(returncode=0)), \
                    patch.object(build_user, 'stop_user', side_effect=RuntimeError('builders remain')), \
                    patch.object(build_user, 'publish') as publish:
                with self.assertRaisesRegex(RuntimeError, 'builders remain'):
                    build_user.build('/sdk/perl', mirror / 'prefix', mirror, [])
                publish.assert_not_called()

    def test_cleanup_checks_both_uids_and_fails_closed(self):
        with patch.object(build_user.subprocess, 'run', return_value=SimpleNamespace(returncode=1)) as run:
            build_user.stop_user('synthetic')
            self.assertEqual([call.args[0] for call in run.call_args_list], [
                ['pkill', '-KILL', '-u', 'synthetic'], ['pkill', '-KILL', '-U', 'synthetic'],
                ['pgrep', '-u', 'synthetic'], ['pgrep', '-U', 'synthetic']])
        with patch.object(build_user.subprocess, 'run', return_value=SimpleNamespace(returncode=0)), \
                patch.object(build_user.time, 'sleep'), self.assertRaises(RuntimeError):
            build_user.stop_user('synthetic')

    def test_publication_owns_only_output_and_removes_group_and_other_writes(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source = root / 'installed'; (source / 'lib').mkdir(parents=True)
            (source / 'lib/Example.pm').write_text('synthetic')
            (source / 'lib/Example.pm').chmod(0o666)
            prefix = root / 'prefix'; (prefix / 'archives').mkdir(parents=True)
            with patch.object(build_user.os, 'chown') as chown:
                build_user.publish(source, prefix)
            self.assertEqual((prefix / 'lib/Example.pm').read_text(), 'synthetic')
            self.assertEqual((prefix / 'lib/Example.pm').stat().st_mode & 0o777, 0o644)
            self.assertEqual({call.args[0] for call in chown.call_args_list},
                             {prefix / 'lib', prefix / 'lib/Example.pm'})

    def test_publication_rejects_builder_links_to_private_paths(self):
        with tempfile.TemporaryDirectory() as temporary:
            source = Path(temporary) / 'installed'; source.mkdir()
            (source / 'leak').symlink_to('/run/selecto-ci/creds/token')
            with self.assertRaisesRegex(ValueError, 'escaping symlink'):
                build_user.publish(source, Path(temporary) / 'prefix')


if __name__ == '__main__':
    unittest.main()
