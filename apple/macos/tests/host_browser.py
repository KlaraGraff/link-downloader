"""Opt in to real browser launches only inside a Mac guest with its normal home."""

import os
import unittest


class HostBrowserTests:
    def __init__(self):
        # Capture the caller's HOME before install_test_isolation redirects it.
        self.home = os.environ.get('HOME')

    def verify_guest(self):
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

        from apple.macos.bootstrap import is_virtual_mac
        if not is_virtual_mac():
            raise unittest.SkipTest('Real browser tests require a disposable virtual Mac')

    def require(self, add_cleanup, isolation_root):
        self.verify_guest()
        # Undo only our own HOME redirect for the opted-in test. APPDATA and
        # the browser profiles stay isolated. Never repair a caller's fake HOME.
        if os.environ.get('HOME') != os.path.join(isolation_root, 'home'):
            raise unittest.SkipTest('HOME changed after test isolation was installed')
        add_cleanup(os.environ.__setitem__, 'HOME', os.environ['HOME'])
        os.environ['HOME'] = self.home

        # Scope the successful guest probe to this test, including CDP restarts.
        from apple.macos.adapters.browser import _backend

        add_cleanup(setattr, _backend, 'guest_home', _backend.guest_home)
        _backend.guest_home = self.home


def synthetic_account(stack):
    """Trap even metadata access below a fictional account's Library in a fresh interpreter."""
    import builtins
    import io
    import pwd
    from types import SimpleNamespace
    from unittest import mock

    home = '/Users/ld-fictional-account'
    stack.enter_context(mock.patch.dict(os.environ, HOME=home))
    stack.enter_context(mock.patch.object(pwd, 'getpwuid', return_value=SimpleNamespace(pw_dir=home)))
    private = tuple(home + '/Library/' + name for name in (
        'Application Support/VideoDownloader', 'Containers', 'Group Containers', 'Caches',
    ))
    attempts = []

    def guarded(function):
        def check(path, *args, **kwargs):
            if isinstance(path, (str, bytes, os.PathLike)) and os.fsdecode(path).startswith(private):
                attempts.append((function.__name__, path))
                raise AssertionError(attempts)
            return function(path, *args, **kwargs)
        return check

    for module, name in ((os, 'lstat'), (os, 'stat'), (os.path, 'realpath'), (os, 'open'),
                         (builtins, 'open'), (io, 'open'), (os, 'scandir'), (os, 'listdir')):
        stack.enter_context(mock.patch.object(module, name, guarded(getattr(module, name))))
    return attempts
