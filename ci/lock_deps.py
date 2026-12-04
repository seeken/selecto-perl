#!/usr/bin/env python3
"""Refresh the CPAN closure using MetaCPAN metadata; never execute downloaded code."""
import argparse
import json
import difflib
import sys
from pathlib import Path
import subprocess
import urllib.parse
import urllib.request

from deps import URL, download, profile

API = 'https://fastapi.metacpan.org/v1/'


def api(path):
    with urllib.request.urlopen(API + path, timeout=120) as response:
        return json.load(response)


def accepts(module, requirement, version):
    program = '''use CPAN::Meta::Requirements;
my ($m, $r, $v) = @ARGV; my $req = CPAN::Meta::Requirements->new;
$req->add_string_requirement($m, $r || 0);
exit($req->accepts_module($m, $v) ? 0 : 1);'''
    return subprocess.run(['perl', '-e', program, module, str(requirement), str(version)],
                          check=False).returncode == 0


def core_modules():
    program = '''use Module::CoreList; use JSON::PP;
die "requires Perl 5.40.2" unless $^V eq v5.40.2;
print encode_json($Module::CoreList::version{5.040002});'''
    core = json.loads(subprocess.check_output(['perl', '-e', program], text=True))
    return {**{m: v or '0' for m, v in core.items()}, 'perl': '5.040002'}


def release(url):
    if not URL.fullmatch(url):
        raise ValueError('unexpected CPAN URL')
    author, archive = url.split('/')[-2:]
    name = archive
    for suffix in ('.tar.gz', '.tar.bz2', '.tar.xz', '.tgz', '.zip'):
        if name.endswith(suffix):
            name = name[:-len(suffix)]
            break
    result = api('release/' + author + '/' + name)
    return result.get('release', result)


def provides(meta):
    result = {m: str(v.get('version') or '0')
              for m, v in meta['metadata'].get('provides', {}).items()}
    if not result:
        query = urllib.parse.urlencode({'q': f"author:{meta['author']} AND release:{meta['name']}",
                                        'size': 5000, '_source': 'module'})
        for hit in api('file/_search?' + query)['hits']['hits']:
            for module in hit['_source'].get('module', []):
                if module['name'] in meta['provides']:
                    result[module['name']] = str(module.get('version') or '0')
    return result


def generate(seeds, cache):
    core, locked, modules, pending = core_modules(), {}, {}, []
    entry_modules = set()

    def add(url, expected=None):
        meta = release(url)
        name = meta['distribution']
        if name == 'perl':
            raise ValueError('dependency requires a different Perl toolchain')
        if name in locked:
            if locked[name]['url'] != url:
                raise ValueError('conflicting distribution versions: ' + name)
            return
        digest = meta['checksum_sha256']
        if expected and digest != expected:
            raise ValueError('seed hash differs from MetaCPAN')
        download([(digest, url)], cache)
        item = {'distribution': name, 'version': str(meta['version']), 'sha256': digest,
                'url': url, 'provides': provides(meta), 'requires': [
                    {'module': d['module'], 'version': str(d['version'] or '0'), 'phase': d['phase']}
                    for d in meta['dependency'] if d['relationship'] == 'requires'
                    and d['phase'] in ('configure', 'build', 'runtime')]}
        item['dynamic_config'] = bool(meta['metadata'].get('dynamic_config', True))
        if item['dynamic_config']:
            print('REVIEW dynamic_config:', name, file=sys.stderr, flush=True)
        item['requires'].sort(key=lambda d: (d['phase'], d['module'], d['version']))
        if meta.get('main_module'):
            entry_modules.add(meta['main_module'])
        locked[name] = item
        for module, version in item['provides'].items():
            if module in modules:
                raise ValueError('duplicate provider: ' + module)
            modules[module] = version
        pending.extend(item['requires'])
        print('Locked', name, item['version'], flush=True)

    for digest, url in seeds:
        add(url, digest)
    index = 0
    while index < len(pending):
        dep = pending[index]
        index += 1
        module, constraint = dep['module'], dep['version']
        if module in modules:
            if not accepts(module, constraint, modules[module]):
                raise ValueError('locked version cannot satisfy ' + str(dep))
            continue
        if module in core and accepts(module, constraint, core[module]):
            continue
        resolved = api('module/' + urllib.parse.quote(module, safe=':'))
        add(resolved['download_url'])
        if module not in modules or not accepts(module, constraint, modules[module]):
            raise ValueError('cannot satisfy ' + str(dep))
    # Index entry points and dependency providers, rather than every namespace
    # shipped by these distributions. Dynamic additions still fail closed.
    needed = entry_modules | {d['module'] for d in pending}
    for item in locked.values():
        item['provides'] = {m: v for m, v in item['provides'].items() if m in needed}
    return {'schema': 'selecto.cpan.lock.v1', 'perl': '5.40.2',
            'phases': ['configure', 'build', 'runtime'],
            'seeds': [{'sha256': digest, 'url': url} for digest, url in seeds],
            'distributions': sorted(locked.values(), key=lambda d: d['distribution'])}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--seeds', type=Path, default=Path('ci/deps.txt'))
    parser.add_argument('--output', type=Path, default=Path('ci/deps.lock.json'))
    parser.add_argument('--cache', type=Path, required=True)
    parser.add_argument('--check', action='store_true', help='regenerate and compare without writing the lock')
    args = parser.parse_args()
    lock = generate(profile(args.seeds), args.cache)
    content = json.dumps(lock, indent=2, sort_keys=True) + '\n'
    if args.check:
        existing = args.output.read_text()
        if existing != content:
            sys.stdout.writelines(difflib.unified_diff(existing.splitlines(keepends=True),
                content.splitlines(keepends=True), fromfile=str(args.output), tofile='regenerated'))
            return 1
    else:
        args.output.write_text(content)
    print(len(lock['distributions']), 'distributions')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
