#!/usr/bin/env python3
"""Disposable Linux build identity; invoked by the reviewed job through sudo."""
import argparse
import os
from pathlib import Path
import pwd
import shutil
import stat
import subprocess
import tempfile
import time


def install_command(perl, prefix, mirror, files):
    # --from replaces all mirrors and selects mirror-only resolution. Archive
    # URIs preserve CPAN distribution identities, so cpanm deduplicates seeds
    # already reached through the index; plain file paths lose that identity.
    return [perl, '-x', str(Path(perl).with_name('cpanm')), '--notest', '--from',
            mirror.as_uri(), '--local-lib-contained', str(prefix),
            *[Path(file).as_uri() for file in files]]


def stop_user(user):
    # Real and effective uid, including descendants that called setsid().
    # Repeat the kill sweep while processes remain, so a racing fork loop
    # cannot survive the first snapshot. Bound retries and fail closed.
    for _ in range(50):
        for option in ('-u', '-U'):
            result = subprocess.run(['pkill', '-KILL', option, user], check=False)
            if result.returncode not in (0, 1):
                raise RuntimeError('cannot terminate dependency builders')
        statuses = [subprocess.run(['pgrep', option, user], stdout=subprocess.DEVNULL,
                                   check=False).returncode for option in ('-u', '-U')]
        if statuses == [1, 1]:
            return
        if any(code not in (0, 1) for code in statuses):
            break
        time.sleep(0.1)
    raise RuntimeError('dependency builders remain; checkout forbidden')


def publish(source, destination):
    # Never follow a builder-created link as root, or publish an escaping link.
    for path in source.rglob('*'):
        mode = path.lstat().st_mode
        if not (stat.S_ISREG(mode) or stat.S_ISDIR(mode) or stat.S_ISLNK(mode)):
            raise ValueError('installed dependency has a special file')
        if path.is_symlink() and (path.readlink().is_absolute()
                                  or not path.resolve().is_relative_to(source.resolve())):
            raise ValueError('installed dependency has an escaping symlink')
    for path in source.iterdir():
        target = destination / path.name
        if target.exists() or target.is_symlink():
            raise ValueError('dependency output already exists')
        if path.is_dir() and not path.is_symlink():
            shutil.copytree(path, target, symlinks=True)
        else:
            shutil.copy2(path, target, follow_symlinks=False)
    for entry in source.iterdir():
        target = destination / entry.name
        for path in [target, *target.rglob('*')] if target.is_dir() else [target]:
            os.chown(path, 0, 0, follow_symlinks=False)
            if not path.is_symlink():
                path.chmod(path.stat().st_mode & ~0o6022)


def check_boundary(user, perl):
    # Fail closed if the guest changes its credential/device permissions.
    for path, access in [('/run/selecto-ci/creds', '-r'),
                         ('/run/selecto-ci/creds', '-x'),
                         ('/run/selecto-ci/creds/token', '-r'),
                         ('/dev/disk/by-id/virtio-selecto-ci-job', '-r')]:
        if not Path(path).exists():
            raise ValueError('expected guest credential boundary absent')
        subprocess.run(['sudo', '-n', '-u', user, '--', 'test', '!', access, path], check=True)

    # The SDK may live under a runner home that the build uid cannot traverse.
    # Check actual execution too: test -x alone misses a broken interpreter.
    try:
        subprocess.run(['sudo', '-n', '-u', user, '--', 'test', '-x', perl], check=True)
        subprocess.run(['sudo', '-n', '-u', user, '--', perl, '-e', 'exit 0'],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except subprocess.CalledProcessError as error:
        raise RuntimeError('dependency build user cannot execute mise Perl; '
                           'make the SDK path traversable and executable') from error


def build(perl, prefix, mirror, seeds):
    if os.geteuid() != 0 or not Path('/proc').is_dir():
        raise ValueError('build identity requires root in the disposable Linux guest')
    user = 'selecto-cpan-' + str(os.getpid())
    with tempfile.TemporaryDirectory(prefix='selecto-cpan-', dir='/tmp') as temporary:
        work = Path(temporary)
        work.chmod(0o755)
        subprocess.run(['useradd', '--system', '--user-group', '--no-create-home',
                        '--shell', '/usr/sbin/nologin', user], check=True)
        try:
            uid = pwd.getpwnam(user).pw_uid
            check_boundary(user, perl)
            local = work / 'mirror'
            shutil.copytree(mirror, local)
            local.chmod(0o755)
            output, home, tmp = work / 'installed', work / 'home', work / 'tmp'
            for path in (output, home, tmp):
                path.mkdir(mode=0o700)
                os.chown(path, uid, pwd.getpwnam(user).pw_gid)
            files = []
            for seed in seeds:
                relative = seed.relative_to(mirror)
                files.append(str(local / relative))
            env = {'PATH': str(Path(perl).parent) + ':/usr/bin:/bin',
                   'HOME': str(home), 'LANG': 'C.UTF-8', 'TMPDIR': str(tmp),
                   'PERL_CPANM_HOME': str(home / 'cpanm')}
            command = ['sudo', '-n', '-u', user, '--', 'setpriv', '--no-new-privs',
                       'env', '-i', *[key + '=' + value for key, value in env.items()],
                       *install_command(perl, output, local, files)]
            try:
                result = subprocess.run(command, cwd=home, check=False)
            finally:
                stop_user(user)
            if result.returncode:
                return result.returncode
            publish(output, prefix)
            return 0
        finally:
            # Also covers setup errors. No checkout follows a cleanup failure.
            stop_user(user)
            subprocess.run(['userdel', user], check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--perl', required=True)
    parser.add_argument('--prefix', type=Path, required=True)
    parser.add_argument('--mirror', type=Path, required=True)
    parser.add_argument('seeds', nargs='+', type=Path)
    args = parser.parse_args()
    return build(args.perl, args.prefix, args.mirror, args.seeds)


if __name__ == '__main__':
    raise SystemExit(main())
