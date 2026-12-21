"""Guarded Mac unittest discovery: python -m apple.macos.tests.test_host_safety --suite."""

from contextlib import ExitStack
import importlib.util
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock


TESTS = Path(__file__).resolve().parent
ROOT = TESTS.parents[2]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from apple.macos.tests import host_guard  # noqa: E402


def run_suite():
    with host_guard.guarded_children() as env:
        subprocess.run([sys.executable, '-m', 'unittest', 'discover', '-v', '-s', str(TESTS)],
                       cwd=ROOT, env=env, check=True, timeout=180)


@unittest.skipUnless(sys.platform == 'darwin', 'macOS only')
class HostSafetyTests(unittest.TestCase):
    def test_all_mac_tests_avoid_host_services(self):
        # Re-enter discovery once, including imports, test bodies and cleanups.
        # The guarded interpreter already runs every test, so don't recurse.
        if not host_guard.installed:
            run_suite()

    def test_caught_child_denial_fails_parent(self):
        # Emit a synthetic audit event without loading any library. The child
        # swallows the exception and succeeds, but the parent must still fail.
        code = """
import sys
try:
    sys.audit('ctypes.dlopen', '/fixture/Security')
except AssertionError:
    pass
else:
    raise RuntimeError('Missing startup guard')
"""
        with self.assertRaisesRegex(AssertionError, "zero host calls.*Security"):
            with host_guard.guarded_children() as env:
                subprocess.run([sys.executable, '-c', code], env=env, check=True)

    def test_ignored_shell_denial_fails_parent(self):
        with self.assertRaisesRegex(AssertionError, "zero host calls.*caffeinate"):
            with host_guard.guarded_children() as env:
                shim = Path(env['PATH'].split(os.pathsep)[0]) / 'caffeinate'
                # Invoke only our temporary script. No system executable lookup.
                result = subprocess.run(['/bin/sh', str(shim)], env=env, capture_output=True)
                self.assertEqual(result.returncode, 97)

    def test_mac_adapter_before_gui_smoke(self):
        # Verify quiet startup and exercise the fake Carbon adapter explicitly.
        code = """
import unittest
suite = unittest.defaultTestLoader.loadTestsFromNames([
    'apple.macos.tests.test_upstream_contracts.UpstreamContractTests.test_gui_adapters_apply_theme_pan_and_version',
    'test_gui_smoke.SnapshotTextTest',
])
result = unittest.TextTestRunner().run(suite)
if not result.wasSuccessful():
    raise SystemExit(1)
from test_gui_smoke import WIN
from apple.macos import mac_native
from PySide6.QtWidgets import QApplication
from unittest.mock import Mock
if QApplication.platformName() != 'offscreen':
    raise SystemExit('Expected offscreen Qt')
for handler in (mac_native.activate, QApplication.beep, WIN._tray_message):
    if not isinstance(handler, Mock):
        raise SystemExit('Native effect was not stubbed')
if WIN.hotkey.current or WIN.settings.notify_sound or WIN.settings.notify_done:
    raise SystemExit('Quiet settings ignored')
WIN.hotkey.register('Ctrl+Alt+D')
mac_native.ctypes.CDLL.return_value.RegisterEventHotKey.assert_called()
"""
        with host_guard.guarded_children() as env:
            subprocess.run([sys.executable, '-c', code], cwd=ROOT, env=env, check=True, timeout=60)

    @unittest.skipUnless(importlib.util.find_spec('pytest'), 'pytest not installed')
    def test_mixed_pytest_collection(self):
        with host_guard.guarded_children() as env:
            env['PYTEST_DISABLE_PLUGIN_AUTOLOAD'] = '1'
            subprocess.run([
                sys.executable, '-m', 'pytest', '-q', '-p', 'no:cacheprovider',
                'apple/macos/tests/test_upstream_contracts.py::UpstreamContractTests::'
                'test_gui_adapters_apply_theme_pan_and_version',
                'tools/test_gui_smoke.py::SnapshotTextTest',
            ], cwd=ROOT, env=env, check=True, timeout=60)

    def test_keychain_denied_by_default(self):
        from apple.shared import test_isolation as iso

        iso.install_test_isolation()
        from apple.macos import mac_native

        self.assertIsInstance(mac_native._keychain_api, iso._DeniedSecurity)
        for flag in ('', '1'):
            with self.subTest(flag=flag), mock.patch.dict(os.environ, LD_HOST_BROWSER_TESTS=flag), \
                    mock.patch.object(mac_native, '_key', None):
                with self.assertRaises(iso.TestIsolationError):
                    mac_native.master_key()
                with self.assertRaises(iso.TestIsolationError):
                    mac_native.forget_key()

    def test_browser_opt_in_requires_guest_and_mock_keychain(self):
        import pwd
        from types import SimpleNamespace
        from apple.macos.tests import host_browser
        from apple.macos.tests.native_fakes import browser_children
        from apple.shared.test_isolation import install_test_isolation

        root = install_test_isolation()
        from apple.macos import bootstrap
        bootstrap.install_core_adapters()
        from app import browser

        with ExitStack() as stack:
            guest = stack.enter_context(tempfile.TemporaryDirectory(dir=root))
            stack.enter_context(mock.patch.dict(os.environ, LD_HOST_BROWSER_TESTS='1', CFFIXED_USER_HOME=guest))
            stack.enter_context(mock.patch.object(pwd, 'getpwuid', return_value=SimpleNamespace(pw_dir=guest)))
            with mock.patch.dict(os.environ, HOME=guest):
                guard = host_browser.HostBrowserTests()
            for output in ('Mac16,1\n0', 'VirtualMac2,1\n0', 'Mac16,1\n1', ''):
                with mock.patch.object(subprocess, 'check_output', return_value=output):
                    with self.assertRaisesRegex(unittest.SkipTest, 'virtual Mac'):
                        guard.require(stack.callback, root)
            with mock.patch.object(subprocess, 'check_output', return_value='VirtualMac2,1\n1'):
                guard.require(stack.callback, root)
            launcher = stack.enter_context(mock.patch.object(subprocess, 'Popen'))
            stack.enter_context(browser_children())
            stack.enter_context(mock.patch.object(browser, 'find_browser', return_value=('fixture', 'Chrome')))
            stack.enter_context(mock.patch.object(browser, '_make_profile', return_value=guest))
            stack.enter_context(mock.patch.object(browser.Browser, '_wait_ws', return_value='fixture'))
            stack.enter_context(mock.patch.object(browser, 'Cdp'))
            browser.open_plain('about:blank')
            browser.Browser(headless=False)
            browser.Browser(headless=True)
            self.assertEqual(launcher.call_count, 3)
            for call in launcher.call_args_list:
                self.assertEqual(call.args[0].count('--use-mock-keychain'), 1)

    def test_browser_discovery_tracks_only_owned_live_handles(self):
        from apple.shared.test_isolation import install_test_isolation

        install_test_isolation()
        from apple.macos import bootstrap
        from apple.macos.tests.native_fakes import browser_children

        bootstrap.install_core_adapters()
        from app import browser

        args = ['fixture', f'--user-data-dir={browser.PROFILE_DIR}']
        child = mock.Mock(args=args, pid=123)
        child.poll.return_value = None
        with mock.patch.object(subprocess, 'Popen', return_value=child), browser_children():
            self.assertEqual(browser.profile_processes(), [])
            browser.subprocess.Popen(args)
            self.assertEqual(browser.profile_processes(), [(123, True)])
            self.assertEqual(browser._platform.profile_processes('/unrelated'), [])
            child.poll.return_value = 0
            self.assertEqual(browser.profile_processes(), [])


if __name__ == '__main__':
    if sys.argv[1:] == ['--suite']:
        run_suite()
    else:
        unittest.main()
