"""Exercise the observer's real launcher without the developer tool manager."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parent.parent


class LocalDepsTests(unittest.TestCase):
    def test_perl_and_prove_work_without_mise(self):
        perl = shutil.which('perl')
        self.assertIsNotNone(perl)
        with tempfile.TemporaryDirectory(prefix='perl-launcher-') as directory:
            tools = Path(directory)
            for name, source in [('perl', perl), ('dirname', shutil.which('dirname'))]:
                (tools / name).symlink_to(source)
            # The prove path is adjacent to the selected Perl executable.
            (tools / 'prove').symlink_to(Path(perl).with_name('prove'))
            env = {**os.environ, 'PATH': directory}
            result = subprocess.run([str(ROOT / 'script/with-local-deps'), 'perl',
                                     '-e', 'print "observer ready"'],
                                    env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout, 'observer ready')
            fixture = tools / 'observer.t'
            fixture.write_text('use Test::More tests => 1; ok 1, "observer starts";\n')
            result = subprocess.run([str(ROOT / 'script/with-local-deps'), 'prove', str(fixture)],
                                    env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn('Result: PASS', result.stdout)


if __name__ == '__main__':
    unittest.main()
