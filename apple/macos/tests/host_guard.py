"""Native-access tripwires shared by guarded test interpreters and their children."""

from contextlib import contextmanager
import os
from pathlib import Path
import re
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[3]
_LOG = 'LD_TEST_HOST_DENIALS'
_BLOCKED = ('ps', 'pgrep', 'caffeinate', 'security', 'open')
installed = False


def install():
    """Run at Python startup, before importing test modules or adapters."""
    global installed
    log = Path(os.environ[_LOG])

    def deny(service):
        # Write before raising. A child may catch the failure or call os._exit.
        with log.open('a', encoding='utf-8') as stream:
            print(service, file=stream)
        raise AssertionError(f'Unexpected host access: {service}')

    def check_shell(command):
        match = re.search(r'(?:^|[\s/;|&($])(ps|pgrep|caffeinate|security)(?:$|[\s;|&)])', os.fsdecode(command))
        if match:
            deny(match.group(1))

    def audit(event, args):
        if event == 'import' and args[0].split('.')[0] == 'Security':
            deny('Security')
        if event == 'ctypes.dlopen' and args[0]:
            library = os.path.basename(os.fsdecode(args[0]))
            if library in ('Security', 'Carbon'):
                deny(library)
        if event == 'ctypes.dlsym' and args[1] == 'RegisterEventHotKey':
            deny('RegisterEventHotKey')
        if event == 'os.system':
            check_shell(args[0])
        if event in ('subprocess.Popen', 'os.posix_spawn', 'os.exec'):
            program = os.path.basename(os.fsdecode(args[0]))
            if program in _BLOCKED or program in ('Google Chrome', 'Microsoft Edge', 'Brave Browser',
                                                   'chrome-headless-shell'):
                deny(program)
            if program in ('sh', 'bash', 'zsh') and len(args[1]) > 2 and args[1][1] == '-c':
                check_shell(args[1][2])

    sys.addaudithook(audit)
    try:
        import psutil
    except ModuleNotFoundError:
        pass
    else:
        # Also covers process_iter(attrs=['cmdline']) via Process.as_dict.
        psutil.Process.cmdline = lambda self: deny('psutil.cmdline')
    installed = True


@contextmanager
def guarded_children():
    """Propagate the guard to Python and shell descendants, and check all denials."""
    with tempfile.TemporaryDirectory(prefix='ld-host-guard-') as directory:
        root = Path(directory)
        log = root / 'violations'
        log.touch()
        # Python otherwise prints and ignores most sitecustomize exceptions.
        (root / 'sitecustomize.py').write_text(
            'try:\n'
            '    from apple.macos.tests.host_guard import install\n'
            '    install()\n'
            'except BaseException as exc:\n'
            '    raise SystemExit("Failed to install test guard") from exc\n'
        )
        for name in _BLOCKED:
            shim = root / name
            shim.write_text(
                f'#!/bin/sh\necho "{name}" >> "${_LOG}"\necho "Blocked {name}" >&2\nexit 97\n'
            )
            shim.chmod(0o700)

        env = os.environ.copy()
        env.pop('LD_HOST_BROWSER_TESTS', None)
        env['QT_QPA_PLATFORM'] = 'offscreen'
        env[_LOG] = str(log)
        env['PATH'] = os.pathsep.join([directory, env['PATH']])
        env['PYTHONPATH'] = os.pathsep.join([directory, str(ROOT), str(ROOT / 'tools')])
        try:
            yield env
        finally:
            attempts = log.read_text().splitlines()
            if attempts:
                raise AssertionError(f'Expected zero host calls, got {attempts}')
