"""Offline desktop gallery publication and resume tests (audit A02)."""
import errno
import io
import json
import os
import tempfile
import threading
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest.mock import patch

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation

install_test_isolation()
from app import config, core
from app.history import History
from yt_dlp import YoutubeDL

assert_runtime_isolated()


class GalleryCollisionTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        self.manager = core.DownloadManager(config.Settings, lambda *_: None, lambda *_: None)
        self.history = History(':memory:')         # knows which post each name belongs to, as in the app
        self.addCleanup(self.history.conn.close)
        self.manager.places, self.manager.placed = self.history.places, self.history.placed
        self.requests = []
        self.creating = threading.Lock()
        self.before_read = lambda _: None

        def open_offline(ydl, req):
            name = req.url.rsplit('/', 1)[-1]
            self.requests.append(name)
            self.before_read(name)
            response = io.BytesIO(b'\xff\xd8\xff' + name.encode())
            response.headers = {'Content-Type': 'image/jpeg'}
            return response

        self.enterContext(patch.object(YoutubeDL, 'urlopen', open_offline))
        self.enterContext(patch.multiple(core, site_cookies_fresh=lambda *_: None, base_options=lambda *_: {},
                                         new_ydl=lambda *_: YoutubeDL({'quiet': True, 'cachedir': False}, auto_init=False)))

    def post(self, who, count=1, pick=None, overwrite=False):
        url = 'https://example.invalid/' + who
        info = dict(id=who, title='Shared', extractor_key='Fixture', webpage_url=url,
                    vd_gallery=[dict(url=url + str(i), ext='png') for i in range(1, count + 1)])
        options = core.gallery_options(info)
        video = core.ParsedVideo(url, info, 'Shared', 'Fixture', 0, '', options)
        with self.creating:         # the app creates tasks on the main thread only
            task = core.DownloadTask(video, options[0], str(self.folder))
        task.pick = pick
        task.overwrite = overwrite
        task.status = core.RUNNING
        self.manager._register(task)
        self.manager._download_gallery(task)
        self.assertIn(task.status, (core.DONE, core.EXISTS), task.error)
        self.history.add(task)
        self.manager.remove(task)
        return task

    def test_concurrent_single_images(self):
        both = threading.Barrier(2, timeout=5)
        first = threading.Event()

        def wait(name):
            both.wait()
            if name == 'B1':
                self.assertTrue(first.wait(6))

        def run(who):
            task = self.post(who)
            if who == 'A':
                first.set()
            return Path(task.filepath)

        self.before_read = wait
        with ThreadPoolExecutor(2) as pool:
            a, b = pool.map(run, 'AB')
        self.assertNotEqual(a, b)
        self.assertEqual([p.read_bytes()[-2:] for p in (a, b)], [b'A1', b'B1'])

    def test_partial_selection_and_resume(self):
        both = threading.Barrier(2, timeout=5)
        self.before_read = lambda _: both.wait()
        with ThreadPoolExecutor(2) as pool:
            a, b = pool.map(lambda who: self.post(who, 3, (2,)), 'AB')
        self.assertNotEqual(Path(a.filepath).parent, Path(b.filepath).parent)
        self.before_read = lambda _: None
        again = self.post('A', 3, (1, 2))
        self.assertEqual(Path(again.filepath), Path(a.filepath).parent)
        self.assertCountEqual(self.requests, ['A2', 'B2', 'A1'])
        self.assertEqual(Path(a.filepath).read_bytes()[-2:], b'A2')
        self.assertEqual(Path(b.filepath).read_bytes()[-2:], b'B2')

    def test_sequential_posts_and_unowned_file(self):
        foreign = self.folder / 'Shared [图文].jpg'
        foreign.write_bytes(b'personal')
        a, b = self.post('A'), self.post('B')
        self.assertEqual(foreign.read_bytes(), b'personal')
        self.assertEqual(Path(a.filepath).read_bytes()[-2:], b'A1')
        self.assertEqual(Path(b.filepath).read_bytes()[-2:], b'B1')
        Path(a.filepath).write_bytes(b'edited')
        again = self.post('A')                      # already there, whatever was done to it since
        self.assertEqual((again.status, again.filepath), (core.EXISTS, a.filepath))
        self.assertEqual(Path(a.filepath).read_bytes(), b'edited')

    def test_late_sniffed_collision(self):
        foreign = self.folder / 'Shared [图文].jpg'
        self.before_read = lambda _: foreign.write_bytes(b'personal')
        task = self.post('A')
        self.assertEqual(foreign.read_bytes(), b'personal')
        self.assertEqual(Path(task.filepath).read_bytes()[-2:], b'A1')
        self.assertEqual(self.post('A').filepath, task.filepath)
        self.assertEqual(self.requests, ['A1'])
        self.before_read = lambda _: None
        again = self.post('A', overwrite=True)
        self.assertEqual(again.filepath, task.filepath)      # downloading again replaces the post's own picture
        self.assertEqual(self.requests, ['A1', 'A1'])
        self.assertEqual(self.post('A').filepath, again.filepath)
        self.assertEqual(foreign.read_bytes(), b'personal')
        self.assertEqual(Path(again.filepath).read_bytes()[-2:], b'A1')

    def test_numbered_file_replaced_during_retry(self):
        foreign = self.folder / 'Shared [图文].jpg'
        self.before_read = lambda _: foreign.write_bytes(b'personal')
        numbered = Path(self.post('A').filepath)
        self.before_read = lambda _: numbered.write_bytes(b'edited')
        again = self.post('A', overwrite=True)
        self.assertEqual(foreign.read_bytes(), b'personal')
        self.assertEqual(numbered.read_bytes(), b'edited')
        self.assertEqual(Path(again.filepath).read_bytes()[-2:], b'A1')

    @unittest.skipIf(os.name == 'nt', 'Windows uses exclusive rename')
    def test_no_hard_links(self):
        with patch('os.link', side_effect=OSError(errno.ENOTSUP, 'no hard links')):
            a = self.post('A')
            foreign = self.folder / 'Shared [图文] (2).jpg'
            self.before_read = lambda _: foreign.write_bytes(b'personal')
            b = self.post('B')
        self.assertEqual(foreign.read_bytes(), b'personal')
        self.assertEqual(Path(a.filepath).read_bytes()[-2:], b'A1')
        self.assertEqual(Path(b.filepath).read_bytes()[-2:], b'B1')
        self.assertEqual(len(list(self.folder.iterdir())), 3)

    def test_explicit_overwrite_keeps_other_post(self):
        a, b = self.post('A'), self.post('B')
        again = self.post('B', overwrite=True)
        self.assertEqual(self.requests, ['A1', 'B1', 'B1'])
        self.assertEqual(again.filepath, b.filepath)
        self.assertEqual(Path(again.filepath).read_bytes()[-2:], b'B1')
        self.assertEqual(Path(b.filepath).read_bytes()[-2:], b'B1')
        self.assertEqual(Path(a.filepath).read_bytes()[-2:], b'A1')

    def test_failed_copy_verification_preserves_source(self):
        from app.task_files import _copy_new
        src, dest = self.folder / 'source.part', self.folder / 'image.jpg'
        src.write_bytes(b'original')
        with patch('shutil.copyfileobj', side_effect=lambda _, dst: dst.write(b'corrupt!')):
            with self.assertRaises(OSError):
                _copy_new(src, dest)
        self.assertEqual(src.read_bytes(), b'original')
        self.assertFalse(dest.exists())

    def test_collision_at_publication(self):
        from app import task_files
        target, move = self.folder / 'Shared [图文].jpg', task_files._move_new

        def intervene(src, dest):
            if Path(dest) == target and not target.exists():
                target.write_bytes(b'personal')
            return move(src, dest)

        with patch.object(task_files, '_move_new', intervene):
            task = self.post('A')
        self.assertEqual(target.read_bytes(), b'personal')
        self.assertEqual(Path(task.filepath).read_bytes()[-2:], b'A1')

    def test_file_that_appears_while_its_picture_waits(self):
        count = 12         # two-digit names
        last = 'Shared_12.jpg'
        held = []

        def appear(name):
            if name == 'A1' and not held:
                held.append(name)
                for path in list(self.folder.iterdir()):
                    if path.is_dir():
                        (path / last).write_bytes(b'personal')

        self.enterContext(patch.object(self.manager, 'GALLERY_WORKERS', 1))
        self.before_read = appear
        task = self.post('A', count)
        folder = Path(task.filepath)
        self.assertEqual((folder / last).read_bytes(), b'personal')
        self.assertEqual(sum(p.read_bytes().endswith(f'A{count}'.encode()) for p in folder.iterdir()), 1)

        # The same during an explicit re-download: a picture edited while it waits stays
        held.clear()
        edited = folder / 'Shared_02.jpg'
        self.before_read = lambda name: name == 'A1' and edited.write_bytes(b'edited')
        self.post('A', count, overwrite=True)
        self.assertEqual(edited.read_bytes(), b'edited')
        self.assertEqual((folder / 'Shared_01.jpg').read_bytes()[-2:], b'A1')

    def test_second_run_of_a_redownload_keeps_what_appeared(self):
        from app import task_store
        for restart in (False, True):
            with self.subTest(restart=restart):
                who = 'R' if restart else 'S'
                self.before_read = lambda _: None
                folder = Path(self.post(who, 12).filepath)
                names = {n: folder / f'Shared_{n:02d}.jpg' for n in (1, 2, 11, 12)}
                names[12].unlink()
                self.requests.clear()

                def interrupted(name):
                    if name == who + '1':
                        names[12].write_bytes(b'personal')
                        names[2].write_bytes(b'edited')
                    if name == who + '11':
                        raise OSError('offline')

                self.before_read = interrupted
                url = 'https://example.invalid/' + who
                info = dict(id=who, title='Shared', extractor_key='Fixture', webpage_url=url,
                            vd_gallery=[dict(url=url + str(i), ext='png') for i in range(1, 13)])
                video = core.ParsedVideo(url, info, 'Shared', 'Fixture', 0, '', core.gallery_options(info))
                task = core.DownloadTask(video, video.options[0], str(self.folder))
                task.overwrite, task.status = True, core.RUNNING
                self.manager._register(task)
                with patch.object(self.manager, 'GALLERY_WORKERS', 1):
                    self.manager._download_gallery(task)
                self.assertEqual(task.status, core.FAILED)
                if restart:
                    self.manager.remove(task)
                    path = self.folder / 'tasks.json'
                    path.write_text(json.dumps(task_store._snapshot([task])), encoding='utf-8')
                    with patch.object(task_store, 'PATH', str(path)):
                        task = task_store.load()[0]
                    path.unlink()
                    self.manager._register(task)
                self.before_read = lambda _: None
                done = len(self.requests)
                task.status = core.RUNNING
                self.manager._download_gallery(task)
                self.assertEqual(task.status, core.DONE, task.error)
                self.assertEqual(self.requests[done:], [who + '11'])       # the rest was already downloaded again
                self.assertEqual(names[12].read_bytes(), b'personal')
                self.assertEqual(names[2].read_bytes(), b'edited')
                self.assertEqual(len(task.outputs), 12)
                self.assertEqual(sum(p.read_bytes() == b'\xff\xd8\xff' + f'{who}12'.encode() for p in folder.iterdir()), 1)
                self.manager.remove(task)

    def test_saved_before_the_list_of_old_pictures_replaces_nothing(self):
        from app import task_store
        info = dict(id='Q', title='Shared', extractor_key='Fixture', webpage_url='https://example.invalid/Q',
                    vd_gallery=[dict(url='https://example.invalid/Q1', ext='png')])
        video = core.ParsedVideo(info['webpage_url'], info, 'Shared', 'Fixture', 0, '', core.gallery_options(info))
        task = core.DownloadTask(video, video.options[0], str(self.folder))
        task.overwrite = True
        for status, want in ((core.QUEUED, None), (core.RUNNING, {})):
            task.status = status
            path = self.folder / 'tasks.json'
            path.write_text(json.dumps(task_store._snapshot([task])), encoding='utf-8')
            with patch.object(task_store, 'PATH', str(path)):
                self.assertEqual(task_store.load()[0].gallery_old, want)

    def test_failed_copy_keeps_in_place_edit(self):
        from app.task_files import _copy_new
        src, dest = self.folder / 'source.part', self.folder / 'image.jpg'
        src.write_bytes(b'original')
        def edit(_):
            if dest.exists():
                dest.write_bytes(b'personal')
                raise OSError(errno.EIO, 'flush failed')

        with patch('shutil.copyfileobj', side_effect=OSError(errno.EIO, 'copy failed')), self.assertRaises(OSError):
            _copy_new(src, dest)
        self.assertEqual(src.read_bytes(), b'original')
        self.assertFalse(dest.exists())

    @unittest.skipIf(os.name == 'nt', 'Windows uses exclusive rename')
    def test_failed_copy_keeps_intervening_replacement(self):
        from app.task_files import _copy_new
        src, dest = self.folder / 'source.part', self.folder / 'image.jpg'
        src.write_bytes(b'original')

        def replace(_):
            if not dest.exists():
                return
            dest.unlink()
            dest.write_bytes(b'personal')

        dest.write_bytes(b'personal')
        with patch('shutil.copyfileobj', side_effect=OSError(errno.EIO, 'copy failed')), self.assertRaises(OSError):
            _copy_new(src, dest)
        self.assertEqual(src.read_bytes(), b'original')
        self.assertEqual(dest.read_bytes(), b'personal')
