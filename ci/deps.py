#!/usr/bin/env python3
"""Install only the authenticated CPAN closure, using a local-only mirror."""
import argparse
import gzip
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import urllib.request

URL = re.compile(r"https://cpan\.metacpan\.org/authors/id/[A-Z]/[A-Z]{2}/[A-Z0-9_-]+/[A-Za-z0-9._+-]+\.(?:tar\.gz|tgz|tar\.bz2|tar\.xz|zip)\Z")
SHA = re.compile(r"[0-9a-f]{64}\Z")
LIMIT = 64 * 1024 * 1024
ROOT = Path(__file__).resolve().parent.parent


def profile(path):
    result, seen = [], set()
    for line in path.read_text().splitlines():
        if not line.strip() or line.lstrip().startswith('#'):
            continue
        parts = line.split()
        if len(parts) != 2 or not SHA.fullmatch(parts[0]) or not URL.fullmatch(parts[1]):
            raise ValueError('dependency requires SHA256 and exact HTTPS CPAN author URL')
        digest, url = parts
        author = url.split('/authors/id/', 1)[1].split('/')
        if author[0] != author[2][0] or author[1] != author[2][:2] or url in seen:
            raise ValueError('invalid or duplicate CPAN author URL')
        seen.add(url)
        result.append((digest, url))
    if not result:
        raise ValueError('empty dependency profile')
    return result


class HTTPSOnly(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, request, fp, code, message, headers, new_url):
        if not URL.fullmatch(new_url):
            raise ValueError('CPAN archive redirect left the declared HTTPS mirror')
        return super().redirect_request(request, fp, code, message, headers, new_url)


def download(items, cache):
    files, proof = [], []
    opener = urllib.request.build_opener(HTTPSOnly())
    for expected, url in items:
        directory = cache / expected
        directory.mkdir(parents=True, exist_ok=True)
        target = directory / url.rsplit('/', 1)[1]
        if not target.exists():
            temporary = target.with_suffix(target.suffix + '.partial')
            digest, size = hashlib.sha256(), 0
            try:
                with opener.open(url, timeout=120) as response, temporary.open('wb') as output:
                    if not URL.fullmatch(response.url):
                        raise ValueError('CPAN archive left the declared HTTPS mirror')
                    while chunk := response.read(1024 * 1024):
                        size += len(chunk)
                        if size > LIMIT:
                            raise ValueError('CPAN archive exceeds bounded download size')
                        digest.update(chunk)
                        output.write(chunk)
                if digest.hexdigest() != expected:
                    raise ValueError('CPAN archive SHA256 mismatch')
                temporary.replace(target)
            finally:
                temporary.unlink(missing_ok=True)
        if target.stat().st_size > LIMIT or hashlib.sha256(target.read_bytes()).hexdigest() != expected:
            raise ValueError('CPAN archive cache SHA256 mismatch')
        files.append(str(target))
        proof.append({'url': url, 'sha256': expected, 'bytes': target.stat().st_size})
    return files, proof


def lockfile(path):
    lock = json.loads(path.read_text())
    if lock.get('schema') != 'selecto.cpan.lock.v1' or lock.get('perl') != '5.40.2':
        raise ValueError('unsupported CPAN lock')
    items, names, modules = [], set(), set()
    for item in lock['distributions']:
        name, version = item['distribution'], item['version']
        if not re.fullmatch(r'[A-Za-z0-9_-]+', name) or name in names:
            raise ValueError('invalid or duplicate locked distribution')
        if not re.fullmatch(r'[v0-9][0-9._]*', version):
            raise ValueError('invalid locked version')
        if not URL.fullmatch(item['url']) or not SHA.fullmatch(item['sha256']):
            raise ValueError('invalid locked archive')
        archive = item['url'].rsplit('/', 1)[1]
        if not archive.startswith(name + '-' + version + '.'):
            raise ValueError('archive does not identify the locked version')
        names.add(name)
        for module, module_version in item['provides'].items():
            if not re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]*(?:::[A-Za-z0-9_]+)*', module):
                raise ValueError('invalid locked module')
            if module in modules or not re.fullmatch(r'[v0-9][0-9._]*', module_version):
                raise ValueError('invalid or duplicate locked module version')
            modules.add(module)
        items.append((item['sha256'], item['url']))
    if not items:
        raise ValueError('empty CPAN lock')
    return lock, items


def install_command(perl, prefix, mirror, files):
    # --from replaces all mirrors AND selects mirror-only resolution. Unknown
    # modules fail against this generated local index; no public resolver exists.
    return [perl, '-x', '-S', 'cpanm', '--notest', '--from', mirror.as_uri(),
            '--local-lib-contained', str(prefix), *files]


def local_mirror(lock, files, directory):
    lines = []
    for item, file in zip(lock['distributions'], files):
        relative = item['url'].split('/authors/id/', 1)[1]
        target = directory / 'authors/id' / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(file, target)
        for module, version in sorted(item['provides'].items()):
            lines.append(f'{module} {version} {relative}')
    modules = directory / 'modules'
    modules.mkdir()
    index = 'File: 02packages.details.txt\nDescription: reviewed CPAN lock only\n\n'
    index += '\n'.join(sorted(lines)) + '\n'
    (modules / '02packages.details.txt.gz').write_bytes(gzip.compress(index.encode(), mtime=0))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--lock', type=Path, default=Path('ci/deps.lock.json'))
    parser.add_argument('--download-only', action='store_true')
    args = parser.parse_args()
    prefix = Path(os.environ['SELECTO_CI_CPAN_DIR']).resolve()
    # A reused workspace must not expose an earlier private checkout to builders.
    root = ROOT
    config = json.loads((root / 'ci/beep.json').read_text())
    for source in config['sources']:
        if (root.parent / source['repository'].split('/')[1]).exists():
            raise ValueError('dependencies require a workspace without sibling sources')
    if (prefix / 'lib').exists() or (prefix / 'bin').exists():
        raise ValueError('locked installation requires a fresh CPAN directory')
    prefix.mkdir(parents=True, exist_ok=True)
    lock, items = lockfile(args.lock)
    files, proof = download(items, prefix / 'archives')
    report = {'locked_archives': proof, 'resolution': 'locked local mirror only',
              'lock_sha256': hashlib.sha256(args.lock.read_bytes()).hexdigest()}
    if os.environ.get('SELECTO_CI_EVIDENCE_DIR'):
        evidence = Path(os.environ['SELECTO_CI_EVIDENCE_DIR'])
        evidence.mkdir(parents=True, exist_ok=True)
        (evidence / 'cpan-archives.json').write_text(json.dumps(report, indent=2) + '\n')
    if args.download_only:
        print(json.dumps(report))
        return 0
    perl = shutil.which('perl')
    if not perl:
        raise ValueError('selected Perl executable unavailable')
    actual = subprocess.check_output([perl, '-e', 'print $^V'], text=True, stderr=subprocess.DEVNULL)
    if actual != 'v5.40.2':
        raise ValueError('dependency installation requires selected Perl 5.40.2')
    env = os.environ.copy()
    for key in tuple(env):
        if key.startswith('PERL_CPANM_') or key in (
                'PERL5LIB', 'PERL5OPT', 'PERL_LOCAL_LIB_ROOT', 'PERL_MM_OPT', 'PERL_MB_OPT'):
            del env[key]
    env['PERL_CPANM_HOME'] = str(prefix / 'cpanm')
    # Fresh mirror contents cannot retain archives removed from a refreshed lock.
    with tempfile.TemporaryDirectory(prefix='locked-mirror-', dir=prefix) as temporary:
        mirror = Path(temporary)
        local_mirror(lock, files, mirror)
        return subprocess.run(install_command(perl, prefix, mirror, files), env=env).returncode


if __name__ == '__main__':
    raise SystemExit(main())
