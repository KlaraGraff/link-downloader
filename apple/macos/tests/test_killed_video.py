"""The app is killed during a video download. What it left in its hidden folder is found again; files of others stay."""
import http.server
import json
import os
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation

install_test_isolation()
from app import config, core, task_events, task_files, task_store

assert_runtime_isolated()

CHILD = '''
import sys, threading, time
from apple.shared.test_isolation import install_test_isolation
install_test_isolation()
from app import config, core, task_store
root, url, kind, task_store.PATH = sys.argv[1:]
manager = core.DownloadManager(config.Settings, lambda task: None, lambda *_: None)
fmt = {'format_id': 'v', 'ext': 'mp4', 'vcodec': 'h264', 'acodec': 'aac',
       **({'url': url + 'i.m3u8', 'protocol': 'm3u8_native'} if kind == 'hls' else {'url': url + 'v.mp4', 'protocol': 'http'})}
info = {'id': 'v', 'title': 'a', 'webpage_url': url, 'extractor': 'x', 'extractor_key': 'X', 'formats': [fmt]}
option = core.QualityOption('HD', 'HD', 'v', 'video', streams=[('v', 1)])
manager.add(core.DownloadTask(core.ParsedVideo(url, info, 'a', '', 60.0, '', [option]), option, root))
while not manager.tasks[0].files.unsaved:       # the list is saved once, before most of the files exist
    time.sleep(.01)
task_store.save(manager.tasks)
print('saved', flush=True)
time.sleep(60)
'''


class _Slow(http.server.BaseHTTPRequestHandler):
    """Two of twelve pieces are quick, the others never end. The same for a plain file."""
    def log_message(self, *_):
        pass

    def do_GET(self):
        name, size, quick = self.path.strip('/'), 200_000, True
        if name == 'i.m3u8':
            body = b'#EXTM3U\n#EXT-X-TARGETDURATION:5\n' + b''.join(b'#EXTINF:5,\ns%d.ts\n' % i for i in range(12)) + b'#EXT-X-ENDLIST\n'
        else:
            body = b'G' * (size if name.endswith('.ts') else 20_000_000)
            quick = name in ('s0.ts', 's1.ts')
        span = self.headers.get('Range', '').removeprefix('bytes=').split('-')
        first, last = (int(span[0]), int(span[1] or len(body) - 1)) if len(span) == 2 else (0, len(body) - 1)
        self.send_response(206 if len(span) == 2 else 200)
        if len(span) == 2:
            self.send_header('Content-Range', f'bytes {first}-{last}/{len(body)}')
        self.send_header('ETag', '"x"')
        self.send_header('Content-Length', str(last + 1 - first))
        self.end_headers()
        body = body[first:last + 1]
        try:
            self.wfile.write(body if quick or len(body) < 100 else body[:100_000])
            self.wfile.flush()
            if not quick and len(body) >= 100:
                time.sleep(20)
        except OSError:
            pass


@unittest.skipIf(os.name == 'nt', 'uses SIGKILL and POSIX renames')
class KilledVideoTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.base = Path(os.path.realpath(temp.name))
        self.root = self.base / 'save'
        self.root.mkdir()
        self.target = str(self.root / 'a.mp4')

    def start(self):
        files = task_files.TaskFiles(str(self.root))
        return files, Path(files.temp(self.target))

    def write(self, files, path, content=b'half'):
        """Like the downloader: say which file comes next, then write it."""
        files.mine(str(path))
        with open(path, 'wb') as f:
            f.write(content)
        return path

    def killed(self, saved):
        files = task_files.TaskFiles(str(self.root))
        files.restore(json.loads(json.dumps(saved)))
        return files

    def names(self):
        return sorted(p.name for p in self.root.rglob('*') if p.is_file())

    def download(self):
        """Killed while pieces 9 and 10 load and ffmpeg merges. The list was saved after the first file."""
        files, video = self.start()
        part = self.write(files, video.with_name('a.mp4.part'), b'')
        saved = files.dump()
        self.write(files, video.with_name('a.mp4.part-Frag9.part')).rename(video.with_name('a.mp4.part-Frag9'))
        self.write(files, video.with_name('a.mp4.part-Frag10.part'))
        with open(part, 'ab') as f:
            f.write(b'pieces')
        part.rename(video)
        self.write(files, video.with_name('a.temp.mp4'), b'merged')
        return saved, video

    def test_real_kill(self):
        server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), _Slow)
        server.daemon_threads = True
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        for kind, wanted in (('hls', '-Frag10.part'), ('direct', '.part.vdstate')):
            with self.subTest(kind=kind):
                tasks = str(self.base / f'{kind}.json')
                with subprocess.Popen([sys.executable, '-B', '-c', CHILD, str(self.root), f'http://127.0.0.1:{server.server_port}/',
                                       kind, tasks], stdout=subprocess.PIPE, text=True) as app:
                    try:
                        self.assertEqual(app.stdout.readline(), 'saved\n')
                        end = time.monotonic() + 20
                        while not any(n.endswith(wanted) for n in self.names()) and time.monotonic() < end:
                            time.sleep(.02)
                        time.sleep(1.2)     # the progress file is replaced once per second
                    finally:
                        app.send_signal(signal.SIGKILL)
                left = self.names()
                self.assertTrue(any(n.endswith(wanted) for n in left), left)
                with patch.object(task_store, 'PATH', tasks):
                    task, = task_store.load()
                core.DownloadManager(config.Settings, lambda *_: None, lambda *_: None).cancel(task)
                self.assertEqual(list(self.root.iterdir()), [], left)

    def test_found_again(self):
        saved, video = self.download()
        self.assertEqual(len(self.names()), 5)
        files = self.killed(saved)
        again = Path(files.temp(self.target))
        self.assertNotEqual(again.parent, video.parent)     # nobody knows if they are complete: never continued
        self.killed(files.dump()).cleanup()                 # a second restart still knows them
        self.assertEqual(list(self.root.iterdir()), [])

    def test_files_of_others_stay(self):
        def replace(video):
            piece = video.with_name('a.mp4.part-Frag10.part')
            piece.rename(piece.with_name('old'))        # keeps the number in use, so the new file gets another one
            piece.write_bytes(b'other')
            piece.with_name('old').unlink()

        def add(video):
            video.with_name('a.mp4.part-Frag11.part').write_bytes(b'other')     # a name we would use, but did not
            (self.root / 'a.mp4').write_bytes(b'other')

        def list_replaced(video):
            book = video.with_name(task_files._BOOK)
            text = book.read_bytes()
            book.rename(book.with_name('old'))
            book.write_bytes(text)
            book.with_name('old').unlink()

        def state(video):
            video.with_name('a.mp4.part.vdstate').write_text(json.dumps({'version': 1, 'total': 6, 'segments': []}))
        for change, stay in ((replace, ['a.mp4.part-Frag10.part']), (add, ['a.mp4', 'a.mp4.part-Frag11.part']),
                             (state, ['a.mp4.part.vdstate']),
                             (list_replaced, ['.vd-files', 'a.mp4', 'a.mp4.part-Frag10.part', 'a.mp4.part-Frag9', 'a.temp.mp4'])):
            with self.subTest(change=change.__name__):
                saved, video = self.download()
                change(video)
                self.killed(saved).cleanup()
                self.assertEqual(self.names(), stay)
                for path in sorted(self.root.rglob('*'), reverse=True):
                    path.unlink() if path.is_file() else path.rmdir()

    def test_list_names_nothing_outside_and_survives_half_a_line(self):
        saved, video = self.download()
        outside = self.root / 'mine.mp4'
        outside.write_bytes(b'x')
        number, born = task_files._born(outside)
        with open(video.with_name(task_files._BOOK), 'ab') as f:
            for name in ('../mine.mp4', str(outside), 5, None):
                f.write(json.dumps([name, number, born]).encode() + b'\n')
            f.write(b'[]\n{}\n7\n\xff\n["a.mp4", ')
        self.killed(saved).cleanup()
        self.assertEqual(self.names(), ['mine.mp4'])

    def test_progress_file(self):
        def state(total):
            return json.dumps({'version': 1, 'resource': ['X', 'v', 'v'], 'etag': '', 'digest': None, 'total': total,
                               'segments': [[0, 9, 4]]}).encode()
        for total, stay in ((9, []), (8, ['a.mp4.part.vdstate'])):
            with self.subTest(total=total):
                files, video = self.start()
                self.write(files, video.with_name('a.mp4.part'), b'123456789')
                video.with_name('a.mp4.part.vdstate').write_bytes(state(total))
                self.killed({**files.dump(), 'files': {}}).cleanup()
                self.assertEqual(self.names(), stay)

    def test_pause_keeps_its_rules(self):
        for edited in (False, True):
            with self.subTest(edited=edited):
                files, video = self.start()
                part = self.write(files, video.with_name('a.mp4.part'))
                files.collect()
                files.sync()
                if edited:
                    part.write_bytes(b'edited by the user')
                files = self.killed(files.dump())
                self.assertEqual(files.temp(self.target) == str(video), not edited)     # resumed with its parts
                files.cleanup()
                self.assertEqual(self.names(), ['a.mp4.part'] if edited else [])

    def test_drive_connected_later(self):
        saved, _ = self.download()
        away = self.root.with_name('away')
        self.root.rename(away)
        files = self.killed(saved)
        saved = files.dump()
        away.rename(self.root)
        for files in (files, self.killed(saved)):
            files.rebind()
            self.assertEqual(files.dump()['open'], [])
        files.cleanup()
        self.assertEqual(list(self.root.iterdir()), [])

    def test_volume_without_lasting_numbers(self):
        # ExFAT, FAT: an empty file has another number than later, so only the creation time counts.
        real = task_files._born
        with patch.object(task_files, '_born', lambda p: [-1 - len(Path(p).read_bytes()), real(p)[0]]):
            saved, _ = self.download()
            self.assertTrue(all(number is None for number, _ in saved['books'].values()))
            self.killed(saved).cleanup()
        self.assertEqual(list(self.root.iterdir()), [])

    def test_new_folder_is_saved_soon(self):
        files, video = self.start()
        task, host = Mock(files=files, status=core.RUNNING, id=1), Mock(_prev_status={1: core.RUNNING})
        for due in (0, 1, 1):
            task_events.update(host, task)
            self.assertEqual(host._tasks_save_timer.start.call_count, due)
            self.write(files, video.with_name(f'a.mp4.part-Frag{due}.part'))


if __name__ == '__main__':
    unittest.main()
