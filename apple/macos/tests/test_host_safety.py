"""Guarded Mac unittest discovery: python -m apple.macos.tests.test_host_safety --suite."""

import os
from pathlib import Path
import subprocess
import sys
import unittest
from unittest import mock


TESTS = Path(__file__).resolve().parent
ROOT = TESTS.parents[2]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))


@unittest.skipUnless(sys.platform == 'darwin', 'macOS only')
class HostSafetyTests(unittest.TestCase):
    def test_all_mac_fixtures_avoid_host_services(self):
        # Use a fresh interpreter so imports are covered and class cleanups
        # (including deletion of test_mac's temporary files) run independently.
        subprocess.run([sys.executable, str(Path(__file__).resolve()), '--fixtures'],
                       cwd=ROOT, check=True, timeout=120)

    def test_keychain_denied_by_default(self):
        from apple.shared import test_isolation as iso

        iso.install_test_isolation()
        from apple.macos import mac_native

        self.assertIsInstance(mac_native._keychain_api, iso._DeniedSecurity)
        with mock.patch.object(mac_native, '_key', None):
            with self.assertRaises(iso.TestIsolationError):
                mac_native.master_key()
            with self.assertRaises(iso.TestIsolationError):
                mac_native.forget_key()


def guard_host_services():
    """Deny at the native boundary and record even attempts swallowed by adapters."""
    attempts = []

    def deny(service):
        attempts.append(service)
        raise AssertionError(f'Unexpected host access: {service}')

    def audit(event, args):
        if event == 'import' and args[0].split('.')[0] == 'Security':
            deny('Security')
        if event == 'ctypes.dlopen' and args[0]:
            library = os.path.basename(os.fsdecode(args[0]))
            if library in ('Security', 'Carbon'):
                deny(library)
        if event == 'ctypes.dlsym' and args[1] == 'RegisterEventHotKey':
            deny('RegisterEventHotKey')
        if event in ('subprocess.Popen', 'os.posix_spawn', 'os.exec'):
            program = os.path.basename(os.fsdecode(args[0]))
            if program in ('ps', 'pgrep', 'caffeinate', 'security', 'open', 'Google Chrome',
                           'Microsoft Edge', 'Brave Browser', 'chrome-headless-shell'):
                deny(program)

    sys.addaudithook(audit)
    try:
        import psutil
    except ModuleNotFoundError:
        pass
    else:
        # Also covers process_iter(attrs=['cmdline']) via Process.as_dict.
        psutil.Process.cmdline = lambda self: deny('psutil.cmdline')
    return attempts


def guarded_run(fixtures_only):
    attempts = guard_host_services()
    os.environ.pop('LD_HOST_BROWSER_TESTS', None)
    os.environ['QT_QPA_PLATFORM'] = 'offscreen'
    loader = unittest.TestLoader()
    suite = loader.discover(str(TESTS))
    if loader.errors:
        raise AssertionError(loader.errors)
    if fixtures_only:
        # Keep unittest's normal module, class, instance and cleanup plumbing.
        # Exercise the risky bodies too, without recursively running this test.
        def stub_bodies(tests):
            for test in tests:
                if isinstance(test, unittest.TestSuite):
                    stub_bodies(test)
                elif test._testMethodName not in {
                    'test_hotkey', 'test_stay_awake', 'test_zero_arg_stay_awake_auto_releases',
                    'test_browser_backend_and_runtime_hooks_installed',
                }:
                    setattr(test, test._testMethodName, lambda: None)

        stub_bodies(suite)
    result = unittest.TextTestRunner(verbosity=1 if fixtures_only else 2).run(suite)
    if attempts:
        raise AssertionError(f'Expected zero host calls, got {attempts}')
    return result.wasSuccessful() and result.testsRun > 0


if __name__ == '__main__':
    if sys.argv[1:] in (['--fixtures'], ['--suite']):
        sys.exit(0 if guarded_run(sys.argv[1] == '--fixtures') else 1)
    unittest.main()
