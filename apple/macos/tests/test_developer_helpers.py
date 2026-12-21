"""Cold-start checks for Python helpers. All account paths below are synthetic."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

from apple.shared import test_isolation as iso

ROOT = Path(__file__).resolve().parents[3]
BOX = Path(iso.install_test_isolation())


class DeveloperHelpers(unittest.TestCase):
    def child(self, *args, stdin='', expected=0):
        with tempfile.TemporaryDirectory(dir=BOX) as home:
            env = dict(os.environ, APPDATA=home, HOME=home, USERPROFILE=home, TMPDIR=home,
                       QT_QPA_PLATFORM='invalid-platform')
            env.pop('LD_TEST_ISOLATION_ROOT', None)
            result = subprocess.run([sys.executable, *args], cwd=ROOT, env=env, input=stdin,
                                    text=True, capture_output=True, timeout=30)
            self.assertEqual(result.returncode, expected, result.stderr)
            self.assertNotIn('private-sentinel', result.stdout + result.stderr)
            self.assertEqual(list(Path(home).iterdir()), [])
            return result.stdout

    def test_cold_start(self):
        for startup in ('from tools import testkit; testkit.sandbox()', 'import tools.test_history_bounded'):
            with self.subTest(startup=startup):
                self.child('-c', startup + """
import os
from apple.shared import test_isolation as iso
from app import bilibili, config
iso.assert_runtime_isolated()
assert os.environ['QT_QPA_PLATFORM'] == 'offscreen'
assert all(os.path.dirname(p) == config.DATA for p in bilibili._OLD_PATHS)
assert os.path.isfile(config.CONFIG_PATH)
""")

    def test_refuse_sandbox_before_writing(self):
        self.child('-c', """
import os
from pathlib import Path
from apple.shared import test_isolation as iso
home = Path(os.environ['HOME'])
data = home / 'Library' / 'Application Support' / 'VideoDownloader'
data.mkdir(parents=True)
link = home / 'alias'
link.symlink_to(data)
try:
    for path in (data, data / 'missing', link):
        try:
            iso.install_test_isolation(base_dir=path)
        except iso.TestIsolationError:
            continue
        raise AssertionError('accepted user data')
finally:
    link.unlink()
    data.rmdir()
    data.parent.rmdir()
    data.parent.parent.rmdir()
""")

    def test_refuse_stale_paths_and_native_platform(self):
        from app import config
        with patch.object(config, 'DATA', str(BOX.parent / 'another-store')):
            with self.assertRaises(iso.TestIsolationError):
                iso.install_test_isolation()
        native = Mock()
        native.platformName.return_value = 'cocoa'
        with self.assertRaises(iso.TestIsolationError):
            iso.require_offscreen(native)

    def test_offline_defaults_and_old_arguments(self):
        for cmd in (('tools/tg_live.py',), ('tools/tg_rpc.py',), ('tools/check_links.py',), ('main.py', '--selftest')):
            with self.subTest(cmd=cmd):
                output = self.child(*cmd, stdin='private-sentinel')
                self.assertRegex(output, r'^Fixture [1-9]\d*/[1-9]\d* passed\n$')
                self.child(*cmd, 'private-sentinel', expected=2)

    def test_diagnostics_suppress_native_output_and_errors(self):
        output = self.child('-c', """
from tools.check_links import diagnostic
import os, sys
def fail(root, live):
    assert live
    assert os.path.commonpath([root, os.environ['HOME']]) == root
    os.write(1, b'private-sentinel')
    os.write(2, b'private-sentinel')
    raise RuntimeError(sys.stdin.read())
sys.exit(diagnostic(fail, ['--live']))
""", stdin='private-sentinel', expected=1)
        self.assertEqual(output, 'Diagnostic failed\n')

    def test_rpc_filter(self):
        from tools.tg_rpc import requests_for_engine
        fixture = json.loads((ROOT / 'pan/protocol.json').read_text(encoding='utf-8'))
        examples = {m['request']['method']: m for m in fixture['methods'] if m['request']['method'].startswith('tg')}
        for method, params in (('saveSettings', {}), ('debugStacks', {}), ('tgDownload', {'SaveDir': 'elsewhere'})):
            with self.assertRaises(ValueError):
                list(requests_for_engine([[method, params]], examples, BOX))
        request, = requests_for_engine([['tgDownload', {'saveDir': 'elsewhere'}]], examples, BOX)
        self.assertEqual(request[1]['saveDir'], str(BOX))
