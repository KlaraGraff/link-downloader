"""Paused when a piece (or a whole file) has all its data but not yet its final name. Nothing may be missing after the download goes on."""
import http.server
import os
import re
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation

install_test_isolation()
from yt_dlp.utils import DownloadError

from app import config, core, fastdl, fragfix, task_files

assert_runtime_isolated()
REPO = Path(__file__).resolve().parents[3]
HELD = 's4.ts'


class _Server(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, answer):
        super().__init__(('127.0.0.1', 0), _Handler)
        self.answer, self.log = answer, []
        self.files = {f's{i}.ts': bytes([65 + i]) * (150_000 + i) for i in range(8)} | {'v.mp4': os.urandom(3_000_000)}
        self.files['i.m3u8'] = (b'#EXTM3U\n#EXT-X-TARGETDURATION:5\n' + b''.join(b'#EXTINF:5,\ns%d.ts\n' % i for i in range(8))
                                + b'#EXT-X-ENDLIST\n')
        self.held = threading.Event()       # the last byte is still missing
        self.stop = threading.Event()       # the app was told to pause
        self.hold = True
        self.arm = False
        self.dead = self.page = False
        self.on_list = lambda: None
        self.url = f'http://127.0.0.1:{self.server_port}/'

    def handle_error(self, *_):
        pass


class _Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        srv, name, asked = self.server, self.path.strip('/'), self.headers.get('Range')
        body = b'' if srv.dead and name == HELD else srv.files[name]
        size, first, last = len(body), 0, len(body) - 1
        srv.log.append((name, asked))
        if name == 'i.m3u8':
            srv.on_list()
        if srv.page and name == HELD:
            self.send_response(200)
            self.end_headers()
            return self.wfile.write(b'<!DOCTYPE html><html>Log in to this Wi-Fi</html>')
        if asked:
            first, last = (int(x or size - 1) for x in re.fullmatch(r'bytes=(\d+)-(\d*)', asked).groups())
            last = min(last, size - 1)
            if first >= size and srv.answer == 416:
                return self.send_error(416)
        body = body[first:last + 1]
        self.send_response(206 if asked else 200)
        if asked:
            self.send_header('Content-Range', f'bytes {first}-{last}/{size}')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        try:
            if srv.hold and name == 'v.mp4' and last == size - 1 and len(body) > 1:
                srv.hold = False
                self.wfile.write(body[:-1])
                self.wfile.flush()
                srv.held.set()
                srv.stop.wait(10)
                body = body[-1:]
            self.wfile.write(body)
        except OSError:
            pass


class PieceEndTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(os.path.realpath(temp.name))
        # One read takes a whole piece: the progress report comes when all of it is written, just before it gets its name.
        options = core.base_options
        self.enterContext(patch.object(core, 'base_options', lambda *a: options(*a) | {'buffersize': 1 << 23, 'noresizebuffer': True, 'fixup': 'never'}))

    def serve(self, answer):
        server = _Server(answer)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.state, self.files = fragfix.FragState(), None
        self.root = Path(tempfile.mkdtemp(dir=self.root))
        return server

    def info(self, server, kind):
        fmt = {'format_id': 'v', 'ext': 'mp4', 'vcodec': 'h264', 'acodec': 'aac',
               **({'url': server.url + 'i.m3u8', 'protocol': 'm3u8_native'} if kind == 'hls' else
                  {'url': server.url + 'x.mpd', 'protocol': 'http_dash_segments',
                   'fragments': [{'url': f'{server.url}s{i}.ts'} for i in range(8)]} if kind == 'dash' else
                  {'url': server.url + 'v.mp4', 'protocol': 'http'})}
        return {'id': 'v', 'title': 'a', 'extractor': 'x', 'extractor_key': 'X', 'webpage_url': server.url, 'duration': 40, 'formats': [fmt]}

    def pressed(self, server):
        """Is it time to pause? As soon as the piece is complete, before it gets its name."""
        return server.stop.is_set() or server.arm and any(p.stat().st_size == len(server.files[HELD]) for p in self.root.rglob('*-Frag5.part'))

    def run_app(self, server, kind, connections=4):
        """The downloader with the options of the Mac app."""
        def hook(d):
            if self.pressed(server):
                raise core.yt().DownloadCancelled

        options = core.base_options(config.Settings(), core._Logger())
        options.update(outtmpl=str(self.root / 'a.mp4'), progress_hooks=[hook], continuedl=True, concurrent_fragment_downloads=3,
                       vd_connections=connections, vd_should_stop=server.stop.is_set, vd_made=self.files.mine, vd_frag=self.state,
                       format='v', socket_timeout=5)
        with core.new_ydl(options) as ydl:
            self.files.watch(ydl, SimpleNamespace(live=False))
            done = ydl.process_ie_result(self.info(server, kind), download=True)
        return Path(done['requested_downloads'][0]['filepath']).read_bytes()

    def run_iphone(self, server, kind, _connections=0):
        """The same through the iPhone app's bridge."""
        sys.path[:0] = [str(REPO / 'ios/LinkDownloader/Python'), str(REPO / 'android/app/src/main/python')]
        self.addCleanup(setattr, fastdl, 'STRICT_RANGES', fastdl.STRICT_RANGES)
        import ios_bridge
        bridge = ios_bridge._ensure_bridge()
        self.addCleanup(setattr, bridge, '_core', bridge._core)
        bridge._core = core
        info = self.info(server, kind)
        try:
            paths, _ = bridge._download_option(info, SimpleNamespace(streams=[('v', 0)], convert=''), str(self.root), SimpleNamespace(
                is_cancelled=lambda: self.pressed(server), on_progress=lambda *_: None, say=lambda *_: None), self.state)
        except sys.modules['bridge_download']._Cancelled:
            raise core.yt().DownloadCancelled from None
        return Path(paths[0]).read_bytes()

    def pause(self, server, run, kind, *more):
        """Pause while the last byte is on its way. Returns the leftover."""
        self.files = task_files.TaskFiles(str(self.root))

        def press():
            if server.held.wait(15):
                end = time.monotonic() + 5          # several connections: the file gets its full size first
                while more != (1,) and not any(p.stat().st_size == 3_000_000 for p in self.root.rglob('*.part')) and time.monotonic() < end:
                    time.sleep(.01)
                server.stop.set()

        server.arm = kind != 'direct'
        threading.Thread(target=press, daemon=True).start()
        with self.assertRaises(core.yt().DownloadCancelled):
            run(server, kind, *more)
        self.files.collect()
        self.files.sync()
        server.stop.clear()
        server.arm = False
        server.log.clear()
        name = 'v.mp4' if kind == 'direct' else HELD        # several connections may already have given the name
        left, = (p for p in self.root.rglob('*.mp4*') if p.stat().st_size == len(server.files[name]))
        return left

    def wanted(self, server):
        return b''.join(server.files[f's{i}.ts'] for i in range(8))

    def test_pieces(self):
        for run in (self.run_app, self.run_iphone):
            for kind in ('hls', 'dash'):
                for answer, shorter in ((416, 0), (206, 0), (416, 70_000)):
                    with self.subTest(run=run.__name__, kind=kind, answer=answer, shorter=shorter):
                        server = self.serve(answer)
                        left = self.pause(server, run, kind)
                        size = left.stat().st_size
                        server.files[HELD] = server.files[HELD][shorter:]
                        self.state.next_round()
                        self.assertTrue(run(server, kind) == self.wanted(server))
                        asked = [r for n, r in server.log if n == HELD]
                        self.assertEqual((asked[0], asked[-1]), (f'bytes={size}-', None))
                        self.assertEqual(self.state.note(40), '')
                        self.assertFalse(left.exists())

    def test_dead_piece_is_still_skipped(self):
        server = self.serve(416)
        left = self.pause(server, self.run_app, 'hls')
        server.dead = True
        self.state.next_round()
        with self.assertRaises(DownloadError):
            self.run_app(server, 'hls')
        self.assertTrue(self.state.can_skip())
        self.files.collect()
        self.files.sync()
        self.state.next_round()
        self.assertTrue(self.run_app(server, 'hls') == self.wanted(server).replace(server.files[HELD], b''))
        self.assertIn('已跳过', self.state.note(40))
        self.assertFalse(left.exists())

    def test_skipped_piece_is_always_reported(self):
        """The whole way in the app: the note is on the task and in the log."""
        report = core.DownloadManager._on_progress
        for answer in (416, 206):
            with self.subTest(answer=answer):
                server, log = self.serve(answer), []
                manager = core.DownloadManager(config.Settings, lambda *_: None, lambda level, text: log.append((level, text)))

                def progress(app, task, d):
                    if self.pressed(server):
                        app.pause(task)
                    report(app, task, d)

                def wait(status):
                    end = time.monotonic() + 40
                    while (task.status != status or not task._settled.is_set()) and time.monotonic() < end:
                        time.sleep(.02)
                    self.assertEqual(task.status, status, log)

                option = core.QualityOption('HD', 'HD', 'v', 'video', streams=[('v', 1)])
                task = core.DownloadTask(core.ParsedVideo(server.url, self.info(server, 'hls'), 'a', '', 40.0, '', [option]), option, str(self.root))
                server.arm = True
                with patch.object(core.DownloadManager, '_on_progress', progress):
                    manager.add(task)
                    wait('paused')
                    server.arm, server.dead = False, True
                    manager.resume(task)
                    wait('done')
                self.assertEqual(task.note, '有 1 小段视频（约 5 秒）一直下不下来，已跳过；想要完整的可以过会儿重新下载')
                self.assertTrue(any(level == 'warning' and task.note in text and '5' in text for level, text in log), log)
                self.assertTrue(Path(task.filepath).read_bytes() == self.wanted(server).replace(server.files[HELD], b''))

    def test_file_of_someone_else_is_kept(self):
        server = self.serve(416)
        left = self.pause(server, self.run_app, 'hls')

        def swap():
            other = self.root / 'other'         # written first, so it can't get the number of the old file
            other.write_bytes(b'mine' * 50_000)
            other.replace(left)

        server.on_list = swap
        self.state.next_round()
        with self.assertRaisesRegex(DownloadError, '被换过'):
            self.run_app(server, 'hls')
        self.files.collect()
        self.files.sync()
        self.assertEqual(left.read_bytes(), b'mine' * 50_000)
        server.on_list = lambda: None
        self.state.next_round()
        self.assertTrue(self.run_app(server, 'hls') == self.wanted(server))         # in a new folder
        self.assertEqual(left.read_bytes(), b'mine' * 50_000)
        self.files.collect()
        self.files.cleanup()
        self.assertEqual([p for p in self.root.rglob('*') if p.is_file() and p.parent == left.parent], [left])
        self.assertEqual(left.read_bytes(), b'mine' * 50_000)

    def test_own_piece_is_known_without_the_list(self):
        """The list can't be written, for example on a full disk. The piece is still ours when it is tried again."""
        files = task_files.TaskFiles(str(self.root))
        part = Path(files.temp(str(self.root / 'a.mp4')) + '.part-Frag5.part')
        self.assertTrue(files.mine(str(part.with_name('a.mp4.part'))))
        real = open

        def full(path, mode='r', *more, **kw):
            if mode == 'ab':
                raise OSError(28, 'No space left on device')
            return real(path, mode, *more, **kw)

        with patch.object(task_files, 'open', full, create=True):
            self.assertIsNone(files.mine(str(part), strict=True))
        part.write_bytes(b'half')
        self.assertTrue(files.mine(str(part), strict=True))
        files.collect()
        files.sync()
        files.cleanup()
        self.assertEqual(list(self.root.iterdir()), [])

    def test_login_page_keeps_half_a_piece(self):
        """iPhone, on a Wi-Fi that wants a login: the good half stays and the download goes on from there."""
        server = self.serve(416)
        left = self.pause(server, self.run_iphone, 'hls')
        os.truncate(left, 70_000)
        server.page = True
        self.state.next_round()
        with self.assertRaises(fastdl.DownloadFailed):
            self.run_iphone(server, 'hls')
        self.assertEqual(left.stat().st_size, 70_000)
        server.page = False
        server.log.clear()
        self.state.next_round()
        self.assertTrue(self.run_iphone(server, 'hls') == self.wanted(server))
        self.assertEqual([r for n, r in server.log if n == HELD], ['bytes=70000-'])

    def test_direct(self):
        """Not in pieces: with one connection and with several, the end of the file is known before more is asked for."""
        for run, connections in ((self.run_app, 1), (self.run_app, 4), (self.run_iphone, 0)):
            for answer in (416, 206):
                with self.subTest(run=run.__name__, connections=connections, answer=answer):
                    server = self.serve(answer)
                    self.pause(server, run, 'direct', connections)
                    self.assertTrue(run(server, 'direct', connections) == server.files['v.mp4'])
                    self.assertFalse(any(r and int(r[6:].split('-')[0]) >= 3_000_000 for _, r in server.log), server.log)


if __name__ == '__main__':
    unittest.main()
