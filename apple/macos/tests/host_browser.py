"""Opt in to real browser launches only inside a Mac guest with its normal home."""

import os
import subprocess
import sys
import unittest


def _mac_guest():
    if sys.platform != 'darwin':
        return False
    try:
        model, guest = subprocess.check_output(
            ['/usr/sbin/sysctl', '-n', 'hw.model', 'kern.hv_vmm_present'], text=True, timeout=5
        ).splitlines()
    except (OSError, ValueError, subprocess.SubprocessError):
        return False
    return model.startswith('VirtualMac') and guest == '1'


class HostBrowserTests:
    def __init__(self):
        # Capture the caller's HOME before install_test_isolation redirects it.
        self.home = os.environ.get('HOME')

    def require(self, add_cleanup, isolation_root):
        if os.environ.get('LD_HOST_BROWSER_TESTS') != '1':
            raise unittest.SkipTest('Real browser tests require LD_HOST_BROWSER_TESTS=1')

        try:
            import pwd
            real_home = os.path.realpath(pwd.getpwuid(os.getuid()).pw_dir)
        except (ImportError, KeyError, OSError):
            raise unittest.SkipTest('Cannot verify the account home for browser tests')

        fixed_home = os.environ.get('CFFIXED_USER_HOME', real_home)
        for key, path in [('HOME', self.home), ('CFFIXED_USER_HOME', fixed_home)]:
            if not path or not os.path.isabs(path) or os.path.realpath(path) != real_home:
                raise unittest.SkipTest(f'{key} must match the account home to avoid Keychain prompts')

        # Undo only our own HOME redirect for the opted-in test. APPDATA and
        # the browser profiles stay isolated. Never repair a caller's fake HOME.
        if os.environ.get('HOME') != os.path.join(isolation_root, 'home'):
            raise unittest.SkipTest('HOME changed after test isolation was installed')
        if not _mac_guest():
            raise unittest.SkipTest('Real browser tests require a disposable virtual Mac')
        add_cleanup(os.environ.__setitem__, 'HOME', os.environ['HOME'])
        os.environ['HOME'] = self.home

        # Scope the successful guest probe to this test, including CDP restarts.
        from apple.macos.adapters.browser import _backend

        add_cleanup(setattr, _backend, 'guest_home', _backend.guest_home)
        _backend.guest_home = self.home
