import json
import queue
import subprocess
import sys
import threading
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[3]))
from apple.macos import player_client as client
from apple.macos.player_target import PlayTarget


def event(kind, number=0, **fields):
    return json.dumps(dict(v=1, id=number, type=kind, **fields)).encode() + b'\n'


class Pipe:
    def __init__(self):
        self.incoming = queue.Queue()
        self.read_started = threading.Event()
        self.lines = queue.Queue()
        self.buffer = b''
        self.limit = 20000
        self.broken = False
        self.closed = False

    def fileno(self):
        return -1

    def read(self, size):
        self.read_started.set()
        try:
            data = self.incoming.get_nowait()
        except queue.Empty:
            return None
        assert len(data) <= size
        return data

    def write(self, data):
        assert threading.current_thread() is not threading.main_thread()
        if self.broken:
            raise BrokenPipeError
        part = data[:self.limit]
        self.buffer += part
        if self.buffer.endswith(b'\n'):
            self.lines.put(json.loads(self.buffer))
            self.buffer = b''
        return len(part) or None

    def close(self):
        self.closed = True


class Process:
    def __init__(self, pid):
        self.pid = pid
        self.stdin = Pipe()
        self.stdout = Pipe()
        self.reaped = threading.Event()
        self.stuck = self.killed = False

    def send(self, *chunks):
        for chunk in chunks:
            self.stdout.incoming.put(chunk)

    def request(self):
        return self.stdin.lines.get(timeout=2)

    def wait(self, timeout=None):
        assert threading.current_thread() is not threading.main_thread()
        if self.stuck and not self.killed:
            raise subprocess.TimeoutExpired('helper', timeout)
        self.reaped.set()

    def kill(self):
        self.killed = True


class ClientTests(unittest.TestCase):
    def setUp(self):
        self.now = 0
        self.launched = queue.Queue()
        self.ui = queue.Queue()
        self.statuses = []
        self.activated = []
        self.children = []
        self.resolve = Mock(side_effect=self.target)
        self.patch(client.player_target, 'resolve', self.resolve)
        self.patch(client.os, 'set_blocking', Mock())
        self.patch(client, '_TICK', 0.002)
        self.client = client.PlayerClient(
            self.ui.put, self.statuses.append, launch=self.launch,
            clock=lambda: self.now, activate=self.activated.append,
        )
        self.addCleanup(self.shutdown)

    def patch(self, module, name, value):
        patcher = patch.object(module, name, value)
        patcher.start()
        self.addCleanup(patcher.stop)

    def shutdown(self):
        self.client.stop()
        with self.client._cv:
            self.assertTrue(self.client._cv.wait_for(
                lambda: not self.client._running and not self.client._resolving, timeout=2))
        for proc in self.children:
            self.assertTrue(proc.reaped.is_set())
            self.assertTrue(proc.stdin.closed and proc.stdout.closed)

    def launch(self):
        self.assertIsNot(threading.current_thread(), threading.main_thread())
        proc = Process(len(self.children) + 10)
        self.children.append(proc)
        self.launched.put(proc)
        return proc

    def target(self, path):
        self.assertIsNot(threading.current_thread(), threading.main_thread())
        return PlayTarget(path, None, False)

    def start(self, path='/a.mp4', ready=True):
        self.client.play(path)
        proc = self.launched.get(timeout=2)
        if ready:
            proc.send(event('ready'))
            self.assertEqual(proc.request()['videoPath'], path)
        return proc

    def deliver(self, expected):
        self.ui.get(timeout=2)()
        self.assertEqual(self.statuses[-1], expected)

    def test_lazy_handshake_fragmented_reads_short_writes_and_private_paths(self):
        self.assertFalse(self.children)
        path = '/影片 "a"\n.mp4'
        xml = '/弹幕数据/影片 "a"\n.xml'
        self.resolve.side_effect = lambda _: PlayTarget(path, xml, False)
        proc = self.start(path, ready=False)
        self.assertTrue(proc.stdin.lines.empty())
        proc.stdin.limit = 13
        line = event('ready')
        proc.send(line[:5], line[5:])
        self.assertEqual(proc.request(), dict(type='open', v=1, id=1, videoPath=path,
                                              xmlPath=xml, burned=False))
        proc.send(event('opened', 1) + event('state', 1, state='playing'))
        self.deliver('opened')
        self.deliver('playing')
        self.assertEqual(self.activated, [proc.pid])

    def test_repeat_focus_revalidates_identity_switch_reuses_and_filters_old_results(self):
        proc = self.start()
        proc.send(event('opened', 1))
        delayed = self.ui.get(timeout=2)
        self.client.play('/a.mp4')
        self.assertEqual(proc.request()['id'], 2)
        delayed()
        self.assertFalse(self.activated)
        proc.send(event('opened', 2))
        self.deliver('opened')
        self.client.play('/b.mp4')
        self.assertEqual(proc.request()['videoPath'], '/b.mp4')
        proc.send(event('error', 2, code='unplayable') + event('opened', 3)
                  + event('state', 3, state='paused') * 2 + event('requestQuit', 3))
        for status in ('opened', 'requestQuit', 'paused'):
            self.deliver(status)
        proc.send(event('requestQuit', 3))
        self.deliver('requestQuit')  # The first quit could have been cancelled.
        self.assertEqual(self.activated, [proc.pid, proc.pid])
        self.assertEqual(self.children, [proc])

    def test_missing_selection_preserves_active_window_events_until_close(self):
        proc = self.start()
        proc.send(event('opened', 1))
        self.deliver('opened')
        self.resolve.side_effect = lambda _: None
        self.client.play('/deleted.mp4')
        self.deliver('missing')
        self.assertTrue(proc.stdin.lines.empty())
        proc.send(event('state', 1, state='paused'))
        self.deliver('paused')
        for _ in range(2):  # Cancel the first quit and try again.
            proc.send(event('requestQuit', 1))
            self.deliver('requestQuit')
        proc.send(event('error', 1, code='playbackFailed'))
        self.deliver('playbackFailed')
        proc.send(event('closed', 1))
        self.assertTrue(proc.reaped.wait(2))
        self.deliver('closed')
        self.assertEqual(self.statuses, ['opened', 'missing', 'paused', 'requestQuit',
                                         'requestQuit', 'playbackFailed', 'closed'])
        self.assertEqual(self.children, [proc])

    def test_superseded_lookup_does_not_redirect_active_callbacks(self):
        proc = self.start()
        proc.send(event('opened', 1))
        self.deliver('opened')
        entered = threading.Event()
        release = threading.Event()
        self.addCleanup(release.set)

        def resolve(path):
            if path == '/slow.mp4':
                entered.set()
                self.assertTrue(release.wait(2))
                return self.target(path)
            return None

        self.resolve.side_effect = resolve
        self.client.play('/slow.mp4')
        self.assertTrue(entered.wait(2))
        proc.send(event('requestQuit', 1))
        queued = self.ui.get(timeout=2)
        self.client.play('/deleted.mp4')
        release.set()
        self.deliver('missing')
        queued()
        self.assertEqual(self.statuses, ['opened', 'missing', 'requestQuit'])
        self.assertTrue(proc.stdin.lines.empty())
        proc.send(b'')
        self.assertTrue(proc.reaped.wait(2))
        self.deliver('unavailable')

    def test_close_crossing_a_switch_replays_only_the_new_click(self):
        old = self.start()
        self.client.play('/next.mp4')
        pending = old.request()
        old.send(event('closed', 1))
        new = self.launched.get(timeout=2)
        self.assertTrue(old.reaped.is_set())
        new.send(event('ready'))
        self.assertEqual(new.request(), pending)
        new.send(event('opened', 2))
        self.deliver('opened')
        self.assertEqual(self.activated, [new.pid])

    def test_coalesces_states_in_a_single_read(self):
        proc = self.start()
        proc.send(event('opened', 1) + (event('state', 1, state='playing')
                                       + event('state', 1, state='paused')) * 100)
        self.deliver('opened')
        self.deliver('paused')
        self.assertTrue(self.ui.empty())

    def test_stop_during_blocked_resolution_and_fast_reopen(self):
        proc = self.start()
        entered = threading.Event()
        release = threading.Event()
        self.addCleanup(release.set)

        def blocked(path):
            entered.set()
            self.assertTrue(release.wait(2))
            return self.target(path)

        self.resolve.side_effect = blocked
        self.client.play('/late.mp4')
        self.assertTrue(entered.wait(2))
        self.client.stop()
        self.client.stop()
        self.client.play('/new.mp4')
        self.assertEqual(proc.request()['type'], 'close')
        self.assertTrue(proc.reaped.wait(2))
        release.set()
        new = self.launched.get(timeout=2)
        new.send(event('ready'))
        self.assertEqual(new.request()['videoPath'], '/new.mp4')

    def test_stop_invalidates_queued_callbacks_and_reopens_after_reap(self):
        old = self.start()
        old.send(event('opened', 1))
        callback = self.ui.get(timeout=2)
        old.stuck = True
        self.client.stop()
        new = self.start('/new.mp4')
        callback()
        self.assertFalse(self.activated or self.statuses)
        self.assertTrue(old.killed and old.reaped.is_set())
        self.assertNotEqual(new.pid, old.pid)

    def test_startup_and_open_deadlines_include_stalled_writer(self):
        proc = self.start(ready=False)
        self.assertTrue(proc.stdout.read_started.wait(2))
        self.now += 6
        self.deliver('unavailable')
        self.assertTrue(proc.reaped.wait(2))
        proc = self.start()
        self.now += 16
        self.deliver('unavailable')
        self.assertTrue(proc.reaped.wait(2))
        proc = self.start(ready=False)
        proc.stdin.limit = 0
        attempted = threading.Event()
        proc.stdin.write = lambda _: attempted.set()
        proc.send(event('ready'))
        self.assertTrue(attempted.wait(2))
        self.now += 16
        self.deliver('unavailable')

    def test_disconnect_bad_frames_and_restart(self):
        for data in (b'', b'\xff\n', b'[]\n', b'x' * 16385, event('opened', True),
                     event('state', 1, state='/private'), event('error', 1, code='secret'),
                     event('ready'), b'{"v":2,"type":"opened","id":1}\n'):
            with self.subTest(data=data[:40]):
                proc = self.start()
                proc.send(data)
                self.deliver('unavailable')
                self.assertTrue(proc.reaped.wait(2))

    def test_broken_pipe_and_missing_executable(self):
        proc = self.start(ready=False)
        proc.stdin.broken = True
        proc.send(event('ready'))
        self.deliver('unavailable')
        self.client._launch = Mock(side_effect=FileNotFoundError)
        self.client.play('/a.mp4')
        self.deliver('unavailable')

    def test_error_window_close_then_relaunch(self):
        proc = self.start()
        proc.send(event('error', 1, code='unplayable'))
        self.deliver('unplayable')
        proc.send(event('closed', 1))
        self.deliver('closed')
        self.assertTrue(proc.reaped.wait(2))
        self.start()

    def test_invalid_target_does_not_launch(self):
        self.resolve.side_effect = [None, PlayTarget('https://host/a.mp4', None, False),
                                    PlayTarget('/a.mp4', '/wrong.xml', False),
                                    PlayTarget('/a.mp4', '/弹幕数据/a.xml', True),
                                    PlayTarget('/' + 'x' * 16384, None, False)]
        for _ in range(5):
            self.client.play('snapshot')
            self.deliver('missing')
        self.assertFalse(self.children)

    def test_frozen_launch_has_only_fixed_executable_in_argv(self):
        with patch.object(sys, 'frozen', True, create=True), \
                patch.object(sys, 'executable', '/App Name/Contents/MacOS/App'), \
                patch.object(subprocess, 'Popen') as popen:
            client._launch()
        popen.assert_called_once_with(
            ['/App Name/Contents/Helpers/LinkPlayer.app/Contents/MacOS/LinkPlayer'],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            bufsize=0, shell=False)

    def test_activation_requires_matching_running_bundle_and_executable(self):
        kit = Mock()
        lookup = kit.NSRunningApplication.runningApplicationWithProcessIdentifier_
        child = lookup.return_value
        parent = kit.NSApplication.sharedApplication.return_value
        child.isTerminated.return_value = False
        child.bundleIdentifier.return_value = 'io.github.linkdownloader.mac.player'
        child.executableURL.return_value.path.return_value = '/other/LinkPlayer'
        with patch.dict(sys.modules, AppKit=kit), patch.object(client, '_executable',
                                                             return_value=Path('/test/LinkPlayer')):
            client._activate(13)
            child.executableURL.return_value.path.return_value = '/test/LinkPlayer'
            child.bundleIdentifier.return_value = 'unrelated'
            client._activate(13)
            child.bundleIdentifier.return_value = 'io.github.linkdownloader.mac.player'
            child.isTerminated.return_value = True
            client._activate(13)
            parent.yieldActivationToApplication_.assert_not_called()
            child.activateWithOptions_.assert_not_called()
            child.isTerminated.return_value = False
            client._activate(13)
        lookup.assert_called_with(13)
        parent.yieldActivationToApplication_.assert_called_once_with(child)
        child.activateWithOptions_.assert_called_once_with(0)
