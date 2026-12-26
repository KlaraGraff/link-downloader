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
while not manager.tasks[0].files.dump()['books']:       # the list is saved once, before most of the files exist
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
            self.assertIn('a.temp.mp4', map(os.path.basename, files.dump()['files']))
        files.cleanup()
        self.assertEqual(files.dump()['open'], [])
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
        task, host = Mock(files=files, status=core.RUNNING, id=1), Mock(_prev_status={1: core.RUNNING}, _dropping=set())
        for due, name in ((1, 'a.mp4.part'), (2, 'a.mp4.part-Frag1.part'), (2, 'a.mp4.part-Frag2.part')):
            task_events.update(host, task)      # the folder, then its list, then nothing new
            self.assertEqual(host._tasks_save_timer.start.call_count, due)
            self.write(files, video.with_name(name))
        files.sync()
        files.watch(Mock(), Mock(live=False))
        files.temp(self.target)                 # goes on after a pause; connecting can take longer than the timer
        task_events.update(host, task)
        self.assertEqual(host._tasks_save_timer.start.call_count, 3)

    def test_paused_then_killed(self):
        files, video = self.start()
        self.write(files, video.with_name('a.mp4.part'))
        files.collect()
        files.sync()
        files = self.killed(files.dump())
        files.watch(Mock(), Mock(live=False))
        self.assertEqual(files.temp(self.target), str(video))
        saved = files.dump()
        self.write(files, video.with_name('a.mp4.part'), b'more')
        self.write(files, video.with_name('a.mp4.part-Frag3.part'))
        self.killed(saved).cleanup()
        self.assertEqual(list(self.root.iterdir()), [])

    def test_empty_files(self):
        # ExFAT gives an empty file another number after reconnecting, so a pause must not leave one of ours.
        files, video = self.start()
        self.write(files, video.with_name('a.mp4.part'))
        self.write(files, video.with_name('a.mp4.part-Frag3.part'), b'')
        files.collect()
        self.assertEqual(len(files.dump()['files']), 2)     # saving the list while it runs removes nothing
        files.sync()
        self.assertEqual(self.names(), ['.vd-files', 'a.mp4.part'])
        self.assertEqual(self.killed(files.dump()).temp(self.target), str(video))
        # Killed instead: it is recognised again after each reconnect.
        saved, video = self.download()
        empty = video.with_name('a.temp.mp4')
        empty.write_bytes(b'')
        files = self.killed(saved)
        files._files[str(empty)][1] += 1
        files.cleanup()
        self.assertFalse(video.parent.exists())

    def dl(self, files):
        class Ydl:
            params = {}

            def get_output_path(self, kind='', name=None):
                return name

            def dl(self, name, info):
                return name
        ydl = Ydl()
        files.watch(ydl, Mock(live=False))
        name = ydl.get_output_path('', self.target)
        ydl.dl(name, {'protocol': 'https'})
        return Path(name)

    def test_list_of_an_older_version(self):
        files, video = self.start()
        part = video.with_name('a.mp4.part')
        part.write_bytes(b'half')
        video.with_name('a.mp4.part.vdstate').write_text('{}')
        files.collect()
        files.sync()
        files = self.killed({k: v for k, v in files.dump().items() if k not in ('books', 'open')})
        with patch('app.fastfd.can_resume', return_value=True):
            self.assertEqual(self.dl(files), video)
        saved = files.dump()
        part.write_bytes(b'more')
        video.with_name('a.mp4.part.vdstate').unlink()
        self.killed(saved).cleanup()
        self.assertEqual(list(self.root.iterdir()), [])

    def test_converted_file(self):
        """ffmpeg writes a.mp3 without a temporary name. Killed, or failed and then cancelled."""
        from yt_dlp import YoutubeDL
        from yt_dlp.postprocessor.ffmpeg import FFmpegPostProcessor, FFmpegPostProcessorError
        from app import ffprog
        ffprog.install()
        def run(command, **_):
            Path(command[-1].removeprefix('file:')).write_bytes(content)
            return '', 'bad', 1
        for killed, content in ((True, b'half'), (False, b'half'), (False, b'')):
            with self.subTest(killed=killed, content=content):
                files, video = self.start()
                source = self.write(files, video)
                saved = files.dump()
                pp = FFmpegPostProcessor(YoutubeDL({'vd_made': files.mine, 'quiet': True}))
                with patch.object(FFmpegPostProcessor, 'check_version'), \
                        patch('yt_dlp.postprocessor.ffmpeg.Popen.run', side_effect=run), \
                        patch.object(FFmpegPostProcessor, 'basename', 'ffmpeg'), \
                        patch.object(FFmpegPostProcessor, 'executable', 'ffmpeg'), self.assertRaises(FFmpegPostProcessorError):
                    pp.real_run_ffmpeg([(str(source), [])], [(str(video.with_suffix('.mp3')), [])])
                self.assertIn('a.mp3', self.names())
                if killed:
                    files = self.killed(saved)
                else:
                    files.collect()
                    files.sync()
                    self.assertEqual('a.mp3' in self.names(), bool(content))
                    files = self.killed(files.dump())
                    files.watch(Mock(), Mock(live=False))
                    # yt-dlp would take a half a.mp3 for a finished one. Without it, the source is used again.
                    self.assertEqual(files.temp(self.target) == str(video), not content)
                files.cleanup()
                self.assertEqual(list(self.root.iterdir()), [])

    def test_converted_file_is_handed_over(self):
        """The list is saved during the conversion; then the cover is put in, which replaces the file."""
        files, video = self.start()
        audio = self.write(files, video.with_suffix('.mp3'))
        files.collect()
        audio.write_bytes(b'whole')
        files.collect()
        self.write(files, video.with_name('a.temp.mp3'), b'with cover').replace(audio)
        files.collect()
        files.finished(str(audio))
        files.sync()
        self.assertTrue(files.check(str(audio)))
        audio.write_bytes(b'edited by the user')
        files.sync()
        files.cleanup()
        self.assertEqual(self.names(), ['a.mp3'])

    def test_failure_after_the_folder_is_gone(self):
        files, video = self.start()
        part = self.write(files, video.with_name('a.mp4.part'), b'')
        files.collect()         # saved while the file was still empty
        part.write_bytes(b'x')
        part.rename(video)
        files.collect()
        files.cleanup(active=True)
        self.assertEqual(list(self.root.iterdir()), [])
        files.sync()
        files.cleanup()

    def test_cancel_while_converting(self):
        files, video = self.start()
        self.write(files, video.with_name('a.flac'))
        files.cleanup()         # cancelled while running: no stop before it
        self.assertEqual(list(self.root.iterdir()), [])

    def test_emptied_folder(self):
        saved, video = self.download()
        for path in video.parent.iterdir():
            path.unlink()
        files = self.killed(saved)
        files.cleanup()
        files.cleanup()
        self.assertEqual((list(self.root.iterdir()), files.dump()['open'], files.dump()['books']), ([], [], {}))


if __name__ == '__main__':
    unittest.main()
