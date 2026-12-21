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

    def test_checkout_login_is_never_probed_in_parent_or_children(self):
        with tempfile.TemporaryDirectory(dir=BOX) as checkout:
            # A synthetic frozen executable makes config.ROOT point at a
            # disposable checkout. A metadata probe alone fails this test.
            sentinel = Path(checkout, 'cookies', 'bilibili.txt')
            sentinel.parent.mkdir()
            sentinel.write_text('private-sentinel', encoding='utf-8')
            guard = f"""
import os, sys
from pathlib import Path
sys.frozen = True
sys.executable = {str(Path(checkout, 'fixture'))!r}
protected = {str(sentinel.parent)!r}
def trap(path):
    if isinstance(path, (str, bytes, os.PathLike)) and os.path.abspath(os.fsdecode(path)).startswith(protected):
        os._exit(91)
def wrap(fn):
    def checked(path, *args, **kwargs):
        trap(path)
        return fn(path, *args, **kwargs)
    return checked
os.stat = wrap(os.stat)
os.lstat = wrap(os.lstat)
def audit(event, args):
    if event in ('open', 'os.remove', 'os.rename', 'os.listdir') and args:
        trap(args[0])
sys.addaudithook(audit)
"""
            probe = f"""
from app import bilibili, config
assert config.ROOT == {checkout!r}
assert not bilibili.is_logged_in()
bilibili.load_cookies()
"""
            with tempfile.TemporaryDirectory(dir=BOX) as fixture:
                data = Path(fixture, 'VideoDownloader')
                data.mkdir()
                (data / 'config.json').write_text('{}', encoding='utf-8')
                for bootstrap in ('from tools.testkit import sandbox; sandbox()\n',
                                  iso.child_code(''), iso.child_code('', fixture)):
                    with self.subTest(bootstrap=bootstrap):
                        self.child('-c', guard + bootstrap + probe)
            self.assertEqual(sentinel.read_text(encoding='utf-8'), 'private-sentinel')

    def test_no_private_metadata_lookups(self):
        self.child('-c', """
import os
from pathlib import Path
from contextlib import ExitStack
from unittest.mock import patch
from tempfile import TemporaryDirectory
home = Path(os.environ['HOME'])
library = home / 'Library'
import pwd
account_library = Path(pwd.getpwuid(os.getuid()).pw_dir, 'Library')
store = library / 'Application Support' / 'VideoDownloader'
store.parent.mkdir(parents=True)
os.environ['LD_TEST_ISOLATION_ROOT'] = str(store)
with TemporaryDirectory(dir=home) as relocated, TemporaryDirectory(dir=home) as safe:
    alias = home / 'into-library'
    alias.symlink_to(store)
    store.symlink_to(relocated)
    def guard(fn):
        def checked(path, *args, **kwargs):
            if not isinstance(path, int):
                name = os.path.abspath(os.fsdecode(path))
                if (name.startswith((str(library), str(account_library))) or
                        name.startswith('/outside-temp') or name.startswith(str(alias) + '/') or
                        (name == str(alias) and fn is not original_lstat)):
                    raise AssertionError('unexpected metadata lookup')
            return fn(path, *args, **kwargs)
        return checked
    original_lstat = os.lstat
    with ExitStack() as stack:
        for module, name in ((os, 'lstat'), (os, 'stat'), (os.path, 'realpath')):
            stack.enter_context(patch.object(module, name, guard(getattr(module, name))))
        from apple.shared import test_isolation as iso
        for path in (store, store / 'missing', alias, alias / 'missing', '/outside-temp'):
            try:
                iso.install_test_isolation(base_dir=path)
            except iso.TestIsolationError:
                continue
            raise AssertionError('unsafe parent accepted')
        root = iso.install_test_isolation(enable_qt=False)
        iso.assert_runtime_isolated()
        assert Path(root).parent == Path(iso._temp_parent())
        assert iso.assert_isolated_path(safe) == safe
        with patch.dict(os.environ, APPDATA=str(store)):
            try:
                iso.assert_runtime_isolated()
            except iso.TestIsolationError:
                pass
            else:
                raise AssertionError('unsafe APPDATA accepted')
    alias.unlink()
    store.unlink()
store.parent.rmdir()
library.rmdir()
""")

    def test_generic_selftest_does_not_lock_launch_or_connect(self):
        stub = """
import os, runpy, sys
def guard(event, args):
    if event in ('socket.connect', 'socket.getaddrinfo', 'subprocess.Popen'):
        os._exit(92)
    if event == 'import' and args[0] in ('app.single_instance', 'app.gui'):
        os._exit(93)
sys.addaudithook(guard)
sys.argv = ['main.py', '--selftest'] + sys.argv[1:]
runpy.run_path('main.py', run_name='__main__')
"""
        self.assertIn('Fixture 1/1 passed', self.child('-c', stub))
        with tempfile.TemporaryDirectory(dir=BOX) as folder:
            report = Path(folder, 'report.txt')
            self.child('-c', stub, str(report), 'https://example.invalid/private-sentinel')
            text = report.read_text(encoding='utf-8')
            self.assertIn('URL 1: recognized (offline)', text)
            self.assertIn('browser: disabled', text)
            self.assertNotIn('private-sentinel', text)
            self.child('-c', stub, str(report), expected=1)
            self.assertEqual(report.read_text(encoding='utf-8'), text)
            alias = Path(folder, 'link')
            alias.symlink_to(report)
            self.child('-c', stub, str(alias), expected=1)
            self.child('main.py', 'private-sentinel', '--selftest', expected=2)

    def test_smoke_child_cannot_activate_windows_owner(self):
        # Exercise the actual child setup, stopping at runpy before any window.
        output = self.child('-c', """
import ctypes, runpy, sys
from unittest.mock import Mock, patch
sys.path.insert(0, 'tools')
from test_gui_smoke import START
from app import single_instance
shell = Mock()
shell.shell32.SHGetFolderPathW.side_effect = OSError('redirected profile')
kernel = Mock()
def check(*args, **kwargs):
    with patch.object(sys, 'platform', 'win32'), patch.object(ctypes, 'windll', shell, create=True), \\
            patch.object(ctypes, 'WinDLL', kernel, create=True):
        assert single_instance.default_name() == 'VideoDownloader.App'
        instance = single_instance.SingleInstance()
        assert instance.primary and not instance.activation_requested()
        instance.close()
        shell.shell32.SHGetFolderPathW.assert_called_once()
        shell.user32.AllowSetForegroundWindow.assert_not_called()
        kernel.assert_not_called()
        kernel.return_value.SetEvent.assert_not_called()
    print('instance isolated')
runpy.run_path = check
exec(START, {})
""")
        self.assertIn('instance isolated', output)

    def test_report_and_screenshots_refuse_login_paths_and_existing_files(self):
        from app import config
        from main import _write_report
        with tempfile.TemporaryDirectory(dir=BOX) as folder:
            checkout = Path(folder, 'checkout')
            login = checkout / 'cookies' / 'bilibili.txt'
            login.parent.mkdir(parents=True, mode=0o700)
            with patch.object(config, 'ROOT', str(checkout)):
                for exists in (False, True):
                    if exists:
                        login.touch(mode=0o600)
                    with self.assertRaises(iso.TestIsolationError):
                        _write_report(str(login), ['unsafe'])
                    self.assertEqual(login.exists(), exists)
                self.assertEqual(login.read_bytes(), b'')
                with self.assertRaises(iso.TestIsolationError):
                    iso.output_path(checkout / 'shots')
            shots = Path(folder, 'shots')
            shots.mkdir(mode=0o700)
            predictable = shots / '001-window.png'
            predictable.symlink_to(login)
            with self.assertRaises(iso.TestIsolationError):
                iso.create_output(predictable)
            self.assertEqual(login.read_bytes(), b'')
            predictable.unlink()
            with iso.create_output(predictable) as stream:
                stream.write(b'fixture')
            with self.assertRaises(FileExistsError):
                iso.create_output(predictable)
            self.assertEqual(predictable.read_bytes(), b'fixture')
            with self.assertRaises(iso.TestIsolationError):
                _write_report(str(shots / 'other.txt'), ['unsafe'])

    def test_smoke_screenshots_use_new_directory_and_exclusive_files(self):
        with tempfile.TemporaryDirectory(dir=BOX) as folder:
            self.child('-c', """
import os, sys
from pathlib import Path
from unittest.mock import Mock
sys.path.insert(0, 'tools')
os.environ['VD_SHOTS'] = sys.argv[1]
import guikit as kit
from apple.shared.test_isolation import TestIsolationError
shots = Path(kit.SHOTS)
assert shots.parent == Path(sys.argv[1]) and not list(shots.iterdir())
window = Mock()
window.grab.return_value.isNull.return_value = False
def save(buffer, fmt):
    assert fmt == 'PNG'
    return buffer.write(b'fixture') == 7
window.grab.return_value.save.side_effect = save
kit.words = kit.loose = lambda _: []
kit.look(window, 'safe', now=True)
assert (shots / '001-safe.png').read_bytes() == b'fixture'
target = shots / 'sentinel'
target.write_bytes(b'unchanged')
(shots / '002-linked.png').symlink_to(target)
try:
    kit.look(window, 'linked', now=True)
except TestIsolationError:
    pass
else:
    raise AssertionError('accepted screenshot link')
assert target.read_bytes() == b'unchanged'
""", folder)

    def test_telegram_uses_shared_guest_probe_without_legacy_import(self):
        from apple.macos import bootstrap
        from tools import tg_live, tg_rpc
        # Simulate #81 with the old module unavailable. Stop at engine
        # discovery so even the accepted guest case cannot create a window.
        with patch.dict(sys.modules, {'apple.macos.tests.host_browser': None}), \
                patch.object(bootstrap, 'is_virtual_mac', create=True) as probe, \
                patch.object(tg_rpc, 'engine_path', side_effect=FileNotFoundError) as engine:
            probe.return_value = False
            with self.assertRaises(RuntimeError):
                tg_live.telegram(str(BOX), True)
            engine.assert_not_called()
            probe.return_value = True
            with self.assertRaises(FileNotFoundError):
                tg_live.telegram(str(BOX), True)
            engine.assert_called_once()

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
        for cmd in (('tools/tg_live.py',), ('tools/tg_rpc.py',), ('tools/check_links.py',)):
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
