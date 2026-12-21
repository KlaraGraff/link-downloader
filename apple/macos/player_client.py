"""Lazy parent side of LinkPlayer v1. No application hooks at import time."""

import json
import os
from pathlib import Path
import subprocess
import sys
import threading
import time
from contextlib import suppress

from apple.macos import player_target

_LIMIT = 16 * 1024
_MAX_ID = (1 << 53) - 1
_TICK = 0.05
_ERRORS = ('invalidRequest', 'noMovie', 'unplayable', 'playbackFailed')


def _executable():
    if getattr(sys, 'frozen', False):
        return Path(sys.executable).parent.parent / 'Helpers/LinkPlayer.app/Contents/MacOS/LinkPlayer'
    return Path(__file__).resolve().parent / 'Player/.build/release/LinkPlayer'


def _launch():
    return subprocess.Popen(
        [str(_executable())], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL, bufsize=0, shell=False,
    )


def _activate(pid):
    from AppKit import NSApplication, NSRunningApplication

    app = NSRunningApplication.runningApplicationWithProcessIdentifier_(pid)
    if (app and not app.isTerminated() and app.executableURL()
            and app.executableURL().path() == str(_executable())
            and app.bundleIdentifier() == 'io.github.linkdownloader.mac.player'):
        NSApplication.sharedApplication().yieldActivationToApplication_(app)
        app.activateWithOptions_(0)


def _frame(kind, number, target=None):
    data = dict(v=1, type=kind, id=number)
    if target:
        path = target.videoPath
        if not path.startswith('/') or path.startswith('//') or path.endswith('/') or '\0' in path:
            raise ValueError
        data.update(videoPath=path, burned=target.burned)
        if target.xmlPath is not None:
            video = Path(path)
            expected = video.parent / '弹幕数据' / video.with_suffix('.xml').name
            if target.burned or target.xmlPath != str(expected):
                raise ValueError
            data['xmlPath'] = target.xmlPath
    line = json.dumps(data, ensure_ascii=False).encode()
    if len(line) > _LIMIT:
        raise ValueError
    return line + b'\n'


def _event(line):
    obj = json.loads(line.decode('utf-8'))
    if not isinstance(obj, dict) or type(obj.get('v')) is not int or obj['v'] != 1:
        raise ValueError
    kind, number = obj.get('type'), obj.get('id')
    if type(number) is not int or not 0 <= number <= _MAX_ID:
        raise ValueError
    if kind == 'state' and obj.get('state') in ('playing', 'paused', 'ended'):
        return number, obj['state']
    if kind == 'error' and obj.get('code') in _ERRORS:
        return number, obj['code']
    if kind in ('ready', 'opened', 'requestQuit', 'closed'):
        return number, kind
    raise ValueError


class _Session:
    """Single-owner, unbuffered, nonblocking pipes. At most one read per tick."""

    def __init__(self, proc, now):
        self.proc = proc
        self.number = 0
        self.ready = False
        self.deadline = now + 5
        self.input = bytearray()
        self.output = b''
        self.last = None

    def read(self):
        chunk = self.proc.stdout.read(_LIMIT + 1)
        if chunk == b'':
            raise EOFError
        if chunk:
            self.input.extend(chunk)
        while b'\n' in self.input:
            line, _, self.input = self.input.partition(b'\n')
            if len(line) > _LIMIT:
                raise ValueError
            yield _event(line)
        if len(self.input) > _LIMIT:
            raise ValueError

    def write(self):
        if self.output:
            count = self.proc.stdin.write(self.output)
            if count:
                self.output = self.output[count:]

    def close(self):
        # EOF also closes the helper if a short write prevented a complete close.
        with suppress(OSError):
            if self.ready and not self.output:
                self.proc.stdin.write(_frame('close', self.number % _MAX_ID + 1))
        for pipe in (self.proc.stdin, self.proc.stdout):
            with suppress(OSError):
                pipe.close()
        try:
            self.proc.wait(timeout=1)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()


class PlayerClient:
    """Pass bridge.ui_call.emit and a callback taking one path-free status.

    Status is opened, playing, paused, ended, requestQuit, closed, a v1 error
    code, missing (resolution failed) or unavailable (transport failed).
    Only the adapter installs this client and decides how to present errors.
    """

    def __init__(self, ui_call, on_status, *, launch=_launch, clock=time.monotonic,
                 activate=_activate):
        self._post = ui_call
        self._status = on_status
        self._launch = launch
        self._clock = clock
        self._activate = activate
        self._cv = threading.Condition()
        self._selection = self._epoch = 0
        self._active_id = None
        self._lookup = self._pending = self._session = None
        self._resolving = self._running = False

    def play(self, snapshot):
        """Submit an immutable task/history snapshot. Newest click wins."""
        with self._cv:
            self._selection = self._selection % _MAX_ID + 1
            self._pending = None
            self._lookup = self._selection, snapshot
            if not self._resolving:
                self._resolving = True
                threading.Thread(target=self._resolve, daemon=True).start()

    def stop(self):
        with self._cv:
            self._epoch += 1
            self._active_id = None
            self._selection = self._selection % _MAX_ID + 1
            self._lookup = self._pending = None
            self._cv.notify()

    def _resolve(self):
        while True:
            with self._cv:
                if self._lookup is None:
                    self._resolving = False
                    self._cv.notify_all()
                    return
                number, snapshot = self._lookup
                self._lookup = None
            try:
                target = player_target.resolve(snapshot)
                frame = _frame('open', number, target) if target else None
            except (OSError, ValueError, TypeError):
                frame = None
            if not frame:
                self._notify(number, 'missing')
                continue
            with self._cv:
                if self._selection == number:
                    self._pending = number, frame
                    if not self._running:
                        self._running = True
                        threading.Thread(target=self._run, daemon=True).start()
                    self._cv.notify()

    def _notify(self, number, status, session=None):
        def deliver():
            with self._cv:
                if session is None:
                    if number != self._selection:
                        return
                elif number != self._active_id:
                    return
                elif session is not self._session and status not in ('closed', 'unavailable'):
                    return
            if status == 'opened':
                self._activate(session.proc.pid)
            self._status(status)

        with suppress(RuntimeError):  # Qt bridge already destroyed at shutdown
            self._post(deliver)

    def _run(self):
        while True:
            with self._cv:
                if not self._pending:
                    self._running = False
                    self._cv.notify_all()
                    return
                epoch = self._epoch
                self._active_id = None
                number, frame = self._pending
                self._pending = None
            session = None
            try:
                session = _Session(self._launch(), self._clock())
                with self._cv:
                    self._session = session
                for pipe in (session.proc.stdin, session.proc.stdout):
                    os.set_blocking(pipe.fileno(), False)
                self._serve(session, epoch, number, frame)
            except (OSError, EOFError, ValueError, RecursionError):
                if session and session.number:
                    self._notify(session.number, 'unavailable', session)
                else:
                    self._notify(number, 'unavailable')
            finally:
                with self._cv:
                    self._session = None
                if session:
                    session.close()

    def _serve(self, session, epoch, number, frame):
        opening = None
        while True:
            with self._cv:
                if epoch != self._epoch:
                    return
            if session.deadline and self._clock() >= session.deadline:
                raise TimeoutError
            latest_state = None
            for reply, status in session.read():
                if not session.ready:
                    if (reply, status) != (0, 'ready'):
                        raise ValueError
                    session.ready = True
                elif status == 'ready' or not reply:
                    raise ValueError
                elif status == 'closed':
                    if opening and reply != session.number:
                        # A user close crossed a newer open in the pipes. The
                        # old process will exit without handling that click.
                        with self._cv:
                            if session.number == self._selection:
                                self._pending = session.number, opening
                    else:
                        self._notify(reply, status, session)
                    return
                elif reply == session.number:
                    if status in ('playing', 'paused', 'ended'):
                        latest_state = status
                        continue
                    if status == 'opened' or status in _ERRORS:
                        if status == 'opened' and not session.deadline:
                            continue
                        session.deadline = None
                        opening = latest_state = None
                    self._notify(reply, status, session)
            if latest_state and session.last != latest_state:
                session.last = latest_state
                self._notify(session.number, latest_state, session)
            if session.ready and not session.output:
                with self._cv:
                    if epoch != self._epoch:
                        return
                    if self._pending:
                        number, frame = self._pending
                        self._pending = None
                    if frame and number == self._selection:
                        # Swift rechecks inode/mtime and only focuses an unchanged
                        # movie. A path-only focus would miss atomic replacements.
                        opening = frame if session.number else None
                        # Only a submitted open changes routing. A newer lookup
                        # may still fail while this window continues playing.
                        self._active_id = number
                        session.number, session.output = number, frame
                        session.last = frame = None
                        session.deadline = self._clock() + 15
            session.write()
            with self._cv:
                self._cv.wait_for(lambda: epoch != self._epoch, timeout=_TICK)
