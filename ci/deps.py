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
import sys
import tempfile
import urllib.request

from build_user import install_command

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


def lockfile(path, supplemental=None):
    lock = json.loads(path.read_text())
    if supplemental is not None:
        extra = json.loads(supplemental.read_text())
        if any(extra.get(key) != lock.get(key) for key in ('schema', 'perl', 'phases')):
            raise ValueError('incompatible supplemental lock')
        # Validate one closure including the already locked DBI provider.
        # The usual duplicate provider and distribution checks apply across both.
        lock['distributions'].extend(extra['distributions'])
        lock['seeds'].extend(extra['seeds'])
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


def installer_environment(prefix):
    # Explicit inputs only: no PERLLIB, make/compiler hooks, loader variables,
    # credentials, or options inherited from the surrounding job.
    env = {key: os.environ[key] for key in ('PATH', 'LANG', 'SDKROOT') if key in os.environ}
    for key, path in {'HOME': prefix / 'home', 'TMPDIR': prefix / 'tmp',
                      'PERL_CPANM_HOME': prefix / 'cpanm'}.items():
        path.mkdir(parents=True, exist_ok=True)
        env[key] = str(path)
    return env


def validate_lock(lock, seeds, perl, env):
    indexed = {(item['sha256'], item['url']) for item in lock['distributions']}
    declared = {(item['sha256'], item['url']) for item in lock.get('seeds', [])}
    if set(seeds) != declared or not set(seeds).issubset(indexed):
        raise ValueError('dependency seeds drifted from lock; regenerate it')
    # Check constraints as well as provider presence, against the exact SDK core.
    program = r'''use Module::CoreList; use CPAN::Meta::Requirements; use JSON::PP;
die "requires Perl 5.40.2" unless $^V eq v5.40.2;
local $/; my $lock = decode_json(<STDIN>);
my %versions = (%{$Module::CoreList::version{5.040002}}, perl => '5.040002');
for my $dist (@{$lock->{distributions}}) {
    @versions{keys %{$dist->{provides}}} = values %{$dist->{provides}};
}
for my $dist (@{$lock->{distributions}}) {
    for my $dep (@{$dist->{requires}}) {
        my ($module, $constraint) = @{$dep}{qw(module version)};
        my $req = CPAN::Meta::Requirements->new;
        $req->add_string_requirement($module, $constraint || 0);
        die "incomplete or incompatible locked requirement: $module\n"
            unless exists $versions{$module}
            && $req->accepts_module($module, $versions{$module} // 0);
    }
}
'''
    result = subprocess.run([perl, '-e', program], input=json.dumps(lock),
                            text=True, capture_output=True, env=env)
    if result.returncode:
        raise ValueError('CPAN lock closure invalid: ' + result.stderr.strip())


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
    parser.add_argument('--seeds', type=Path, default=Path('ci/deps.txt'))
    parser.add_argument('--unprivileged', action='store_true')
    parser.add_argument('--mysql', action='store_true')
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
    supplemental = ROOT / 'ci/mysql-deps.lock.json' if args.mysql else None
    lock, items = lockfile(args.lock, supplemental)
    seeds = profile(args.seeds)
    if args.mysql:
        seeds.extend(profile(ROOT / 'ci/mysql-deps.txt'))
    env = installer_environment(prefix)
    perl = shutil.which('perl')
    if not perl:
        raise ValueError('selected Perl executable unavailable')
    validate_lock(lock, seeds, perl, env)
    files, proof = download(items, prefix / 'archives')
    report = {'locked_archives': proof, 'resolution': 'locked local mirror only',
              'lock_sha256': hashlib.sha256(args.lock.read_bytes()).hexdigest()}
    if supplemental:
        report['mysql_lock_sha256'] = hashlib.sha256(supplemental.read_bytes()).hexdigest()
    if os.environ.get('SELECTO_CI_EVIDENCE_DIR'):
        evidence = Path(os.environ['SELECTO_CI_EVIDENCE_DIR'])
        evidence.mkdir(parents=True, exist_ok=True)
        (evidence / 'cpan-archives.json').write_text(json.dumps(report, indent=2) + '\n')
    if args.download_only:
        print(json.dumps(report))
        return 0
    # Fresh mirror contents cannot retain archives removed from a refreshed lock.
    with tempfile.TemporaryDirectory(prefix='locked-mirror-', dir=prefix) as temporary:
        mirror = Path(temporary)
        local_mirror(lock, files, mirror)
        seed_urls = {url for _, url in seeds}
        seed_files = [str(mirror / 'authors/id' / item['url'].split('/authors/id/', 1)[1])
                      for item in lock['distributions'] if item['url'] in seed_urls]
        if args.unprivileged:
            command = ['sudo', '-n', sys.executable, '-I', '-B', str(ROOT / 'ci/build_user.py'),
                       '--perl', perl, '--prefix', str(prefix), '--mirror', str(mirror), *seed_files]
        elif os.environ.get('SELECTO_CI_RUNNER_KIND') == 'vm':
            raise ValueError('guest dependency builds require the unprivileged identity')
        else:
            command = install_command(perl, prefix, mirror, seed_files)
        return subprocess.run(command, env=env).returncode


if __name__ == '__main__':
    raise SystemExit(main())
