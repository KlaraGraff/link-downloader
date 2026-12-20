"""Test doubles for host services used by the Mac adapters."""

import os
import subprocess
from contextlib import contextmanager
from types import SimpleNamespace
from unittest import mock


@contextmanager
def fake_caffeinate():
    from apple.macos import mac_native

    proc = mock.Mock(spec=subprocess.Popen)
    proc.poll.return_value = None
    proc.terminate.side_effect = lambda: setattr(proc.poll, 'return_value', 0)
    commands = SimpleNamespace(**vars(subprocess))
    commands.Popen = mock.Mock(return_value=proc)
    with mock.patch.object(mac_native, 'subprocess', commands):
        yield proc
        commands.Popen.assert_called_once_with(
            ['/usr/bin/caffeinate', '-i', '-w', str(os.getpid())],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )


@contextmanager
def browser_children():
    """Opt-in browser tests discover only the Popen handles they own."""
    from app import browser

    children = []

    def launch(args, **kwargs):
        # Python's Security denial cannot protect an external Chromium process.
        # Insert the switch before the URL for plain, CDP and headless launches.
        if '--use-mock-keychain' not in args:
            args = [args[0], '--use-mock-keychain', *args[1:]]
        proc = subprocess.Popen(args, **kwargs)
        children.append(proc)
        return proc

    def discover(profile):
        return [(proc.pid, True) for proc in children
                if f'--user-data-dir={profile}' in proc.args and proc.poll() is None]

    commands = SimpleNamespace(**vars(subprocess))
    commands.Popen = launch
    with mock.patch.object(browser, 'subprocess', commands), \
            mock.patch.object(browser._platform, 'profile_processes', discover):
        yield
