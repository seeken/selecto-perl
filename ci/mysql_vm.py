"""Own loopback-only MySQL and MariaDB services for the full disposable VM job."""
from contextlib import ExitStack
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import time


IMAGES = {
    'mysql': 'docker.io/library/mysql:8.4@sha256:a81d043930e51745522bd5c430961cf8286f0a23f0a9a2a6e0108f7ea71b0902',
    'mariadb': 'docker.io/library/mariadb:11.4@sha256:1292844148b311e4ed4300022a996d39083f415a963e970cf47cad1b3b18e3a6',
}


def docker(*args, env=None, stdin=None, timeout=30):
    return subprocess.run(['docker', *args], env=env, input=stdin, capture_output=True,
                          check=True, text=True, timeout=timeout).stdout.strip()


def service(stack, name, image):
    password, plain = secrets.token_hex(24), secrets.token_hex(24)
    cid = docker('run', '-d', '--publish', '127.0.0.1::3306',
                 '--memory', '1g', '--memory-swap', '1g',
                 '--tmpfs', '/var/lib/mysql:rw,size=640m',
                 '--tmpfs', '/var/run/mysqld:rw,size=32m', '--tmpfs', '/tmp:rw,size=64m',
                 '-e', 'MYSQL_ROOT_PASSWORD', '-e', 'MYSQL_ROOT_HOST=%',
                 '-e', 'MYSQL_DATABASE=selecto_test', image, '--skip-log-bin',
                 env={**os.environ, 'MYSQL_ROOT_PASSWORD': password}, timeout=300)
    if not re.fullmatch('[0-9a-f]{64}', cid):
        raise RuntimeError('unexpected database container ID')
    stack.callback(docker, 'rm', '-f', cid)
    endpoint = docker('port', cid, '3306/tcp')
    if not re.fullmatch(r'127\.0\.0\.1:[0-9]+', endpoint):
        raise RuntimeError('database port must be loopback only')
    if docker('exec', cid, 'stat', '-f', '-c', '%T', '/var/lib/mysql') != 'tmpfs':
        raise RuntimeError('database storage must use tmpfs')
    # Only the final server accepts TCP. Verify an authenticated query and
    # the engine version, not just readiness of the setup socket.
    client = ['exec', '-i', cid, 'sh', '-ec',
              'export MYSQL_PWD="$MYSQL_ROOT_PASSWORD"; exec "$1" --protocol=tcp '
              '-h127.0.0.1 -uroot --batch --skip-column-names selecto_test', 'sh', name]
    for _ in range(120):
        try:
            version = docker(*client, stdin='SELECT VERSION();\n', timeout=5)
            break
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
            time.sleep(1)
    else:
        raise RuntimeError(f'{name} did not become ready')
    pattern = r'8\.4\.\d+' if name == 'mysql' else r'11\.4\.\d+-MariaDB'
    if not re.match(pattern, version):
        raise RuntimeError('unexpected database version')
    docker(*client, stdin=f"CREATE USER 'plain'@'%' IDENTIFIED BY '{plain}';\n"
           "GRANT ALL ON selecto_test.* TO 'plain'@'%';\n")
    if name == 'mysql':
        # First authenticate over TLS. MySQL's caching_sha2_password needs
        # a secure first exchange even for clients without an RSA key.
        ready = docker('exec', '-i', cid, 'sh', '-ec',
                       'read -r MYSQL_PWD; export MYSQL_PWD; exec mysql --protocol=tcp '
                       '--ssl-mode=REQUIRED -h127.0.0.1 -uplain --batch --skip-column-names '
                       'selecto_test -e "SELECT 1"', stdin=plain + '\n')
        if ready != '1':
            raise RuntimeError('plain MySQL login failed')
    key = 'SELECTO_PERL_TEST_' + name.upper()
    return ({key + '_URL': f'{name}://root:{password}@{endpoint}/selecto_test',
             key + '_PLAIN_URL': f'{name}://plain:{plain}@{endpoint}/selecto_test'},
            {'image': image, 'version': version, 'storage': 'tmpfs'})


PREFLIGHT = r'''use strict; use warnings;
use DBI;
use DBD::MariaDB 1.24 ();
use Selecto::Certification ();
for my $backend (qw(mysql mariadb)) {
    my $base = 'SELECTO_PERL_TEST_' . uc($backend);
    for my $suffix (qw(_URL _PLAIN_URL)) {
        my @args = Selecto::Certification::_connection_parts($ENV{$base . $suffix}, $backend);
        my $dbh = DBI->connect(@args, {RaiseError => 0, PrintError => 0})
            or die "failed database role preflight for $backend$suffix\n";
        my ($account, $db) = $dbh->selectrow_array('SELECT CURRENT_USER(), DATABASE()');
        my $role = $suffix eq '_URL' ? 'root' : 'plain';
        die "wrong database role for $backend$suffix\n"
            unless ($account // '') =~ /^\Q$role\E\@/ && ($db // '') eq 'selecto_test';
        $dbh->disconnect;
    }
}
'''


def run_full(flags):
    if os.environ.get('SELECTO_CI_RUNNER_KIND') != 'vm' or os.environ.get('SELECTO_TEST_TIER', 'full') != 'full':
        raise RuntimeError('full SQL services require a disposable VM')
    evidence = Path(os.environ['SELECTO_CI_EVIDENCE_DIR'])
    with ExitStack() as stack:
        env = os.environ.copy()
        servers = {}
        for name, image in IMAGES.items():
            urls, servers[name] = service(stack, name, image)
            env.update(urls)
        # Fail before TAP can turn a missing optional driver into a skip.
        subprocess.run(['script/with-local-deps', 'perl', '-Ilib', '-e', PREFLIGHT], env=env, check=True)
        (evidence / 'mysql.json').write_text(json.dumps(servers, indent=2) + '\n')
        for stage, command in [('unit', ['prove', '-lrv', 't']),
                               ('distribution-test', ['make', 'CCFLAGS=' + flags, 'test', 'TEST_VERBOSE=1'])]:
            subprocess.run([sys.executable, '-B', 'ci/run.py', stage, '--', 'script/with-local-deps',
                            *command], env=env, check=True)


if __name__ == '__main__':
    run_full(sys.argv[1])
