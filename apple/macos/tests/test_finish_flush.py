"""A finished file is written to the disk before it gets its final name, and its folder before the task is done."""
import errno
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation

install_test_isolation()
from app import config, core, task_files, task_store
from app.core import gallery

assert_runtime_isolated()


class _Full:
    def __init__(self, file):
        self.file = file

    def __getattr__(self, name):
        return getattr(self.file, name)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.file.close()

    def write(self, _):
        raise OSError(errno.ENOSPC, 'full')


@unittest.skipIf(os.name == 'nt', 'Windows keeps its behavior')
class FinishFlushTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(os.path.realpath(temp.name)) / 'save'
        self.root.mkdir()
        self.final = self.root / 'a.mp4'
        self.manager = core.DownloadManager(config.Settings, lambda *_: None, lambda *_: None)
        self.seen, self.errors = [], {}
        self.enterContext(patch.object(task_files, '_sync', self.sync))
        # macOS renames with a system call that Linux lacks; both then use hard links here.
        self.enterContext(patch.object(task_files, '_rename_exclusive', side_effect=OSError(errno.ENOTSUP, 'none')))

    def sync(self, path):
        """Note what is flushed and which visible files exist at that moment."""
        path = Path(path)
        self.seen.append(({self.root: 'folder', self.root.parent: 'above'}.get(path, path.name),
                          sorted(p.name for p in self.root.iterdir() if p.is_file())))
        if code := self.errors.get('folder' if path.is_dir() else 'file'):
            raise OSError(code, os.strerror(code))

    def make(self, live=False):
        info = {'id': 'v', 'title': 'a', 'webpage_url': 'https://example.invalid/v', 'is_live': live}
        option = core.QualityOption('HD', 'HD', 'v', 'video', streams=[('v', 1)])
        task = core.DownloadTask(core.ParsedVideo(url=info['webpage_url'], info=info, title='a', platform='', duration=1,
                                                  uploader='', options=[option]), option, str(self.root))
        task.status = core.RUNNING
        return task

    def staged(self):
        """A task whose video and subtitle are ready in its hidden folder."""
        task = self.make()
        task.filepath = task.files.temp(str(self.final))
        subtitle = task.filepath[:-3] + 'srt'
        task.attachments = {subtitle: 'subtitle'}
        for path in (task.filepath, subtitle):
            Path(path).write_bytes(b'x' * 1000)
            task.files.finished(path)
        return task

    def test_video(self):
        task = self.staged()
        task.files.publish(task, task.filepath)
        self.assertEqual(self.seen, [('a.mp4', []), ('a.srt', []), ('folder', ['a.mp4', 'a.srt']), ('above', ['a.mp4', 'a.srt'])])

    def test_new_subfolders(self):
        self.final = self.root / 'site' / 'author' / 'a.mp4'
        task = self.staged()
        task.files.publish(task, task.filepath)
        self.assertEqual([name for name, _ in self.seen], ['a.mp4', 'a.srt', 'author', 'site', 'folder', 'above'])

    def test_a_failed_write_is_not_published(self):
        for kind in ('file', 'folder'):
            for code in (errno.EIO, errno.ENXIO):
                with self.subTest(kind=kind, code=code):
                    self.errors = {kind: code}
                    task = self.staged()
                    with self.assertRaises(OSError):
                        task.files.publish(task, task.filepath)
                    self.assertFalse(self.final.exists())
                    self.assertEqual(Path(task.filepath).read_bytes(), b'x' * 1000)
                    self.errors = {}
                    task.files.publish(task, task.filepath)     # a retry only has to finish this step
                    self.assertEqual(self.final.read_bytes(), b'x' * 1000)
                    for path in (task.filepath, *task.attachments):
                        os.remove(path)

    def test_second_file_fails(self):
        task = self.staged()
        subtitle, = task.attachments
        real = self.sync

        def sync(path):
            if str(path) == subtitle:
                raise OSError(errno.EIO, 'bad disk')
            real(path)
        with patch.object(task_files, '_sync', sync), self.assertRaises(OSError):
            task.files.publish(task, task.filepath)
        self.assertEqual([os.path.exists(p) for p in (self.final, task.filepath, subtitle)], [False, True, True])
        self.assertEqual(self.seen, [('a.mp4', [])])

    def test_volumes_that_cannot_flush_work_as_before(self):
        self.errors = {'file': errno.ENOTSUP, 'folder': errno.EINVAL}
        task = self.staged()
        task.files.publish(task, task.filepath)
        self.assertTrue(self.final.exists())

    def test_half_audio_of_a_pause_is_made_again(self):
        task = self.make()
        task._expected_name = str(self.root / 'a.m4a')
        source = self.root / 'v.mp4'
        source.write_bytes(b'video')
        made = []

        def ffmpeg(command, should_stop):
            self.assertIn('-y', command)        # with -n, an existing file is left as it is, without an error
            made.append(command[-1])
            Path(made[-1]).write_bytes(b'half' if len(made) == 1 else b'whole')
            if len(made) == 1:
                task._stop = 'pause'
                raise InterruptedError()
        with patch('app.ffmpeg_runner.run_ffmpeg', ffmpeg), patch.object(task.files, 'output', return_value=True):
            with self.assertRaises(InterruptedError):
                self.manager._extract_audio(task, str(source))
            task._stop = ''
            task.files.collect()
            task.files._active.clear()
            self.assertEqual(Path(self.manager._extract_audio(task, str(source))).read_bytes(), b'whole')
        self.assertEqual(made[0], made[1])

    def killed(self, content, change=None):
        """The app dies while or after ffmpeg writes the audio. Its saved list is from before ffmpeg started."""
        self.enterContext(patch.object(task_store, 'PATH', str(self.root.parent / 'tasks.json')))
        task = self.make()
        task._expected_name = str(self.root / 'a.m4a')
        path = Path(task.files.prepare(task._expected_name))
        task_store.save([task])
        with open(path, 'wb') as f:     # in place, like ffmpeg -y
            f.write(content)
        if change:
            change(path)
        task, = task_store.load()
        task.status = core.RUNNING
        return task, path

    def test_audio_of_a_killed_app_is_found_again(self):
        for content in (b'half', b'the whole audio'):
            with self.subTest(content=content):
                task, path = self.killed(content)
                self.assertEqual(task.files.prepare(task._expected_name), str(path))     # used again, not a second one
                task.files.cleanup()
                self.assertEqual(list(self.root.iterdir()), [])
                task, path = self.killed(content)
                self.manager.cancel(task)
                task.files.cleanup()
                self.assertEqual(list(self.root.iterdir()), [])

    def test_file_of_someone_else_in_the_hidden_folder_is_kept(self):
        def replace(path):
            path.rename(path.with_name('old'))      # keeps the number in use, so the new file gets another one
            path.write_bytes(b'someone else')
            path.with_name('old').unlink()

        def add(path):
            path.with_name('mine.txt').write_bytes(b'someone else')
        for change, running in ((replace, False), (replace, True), (add, False)):
            with self.subTest(change=change.__name__, running=running):
                if running:     # replaced during the download; every save of the list looks into the folder
                    task = self.make()
                    path = Path(task.files.prepare(str(self.root / 'a.m4a')))
                    task._expected_name = str(self.root / 'a.m4a')
                    change(path)
                    task.files.collect()
                    task.files._active.clear()      # the next attempt
                else:
                    task, path = self.killed(b'half', change)
                self.assertNotEqual(task.files.prepare(task._expected_name), str(path))
                task.files.cleanup()
                self.assertEqual([p.read_bytes() for p in self.root.rglob('*') if p.is_file()], [b'someone else'])
                for p in list(self.root.rglob('*'))[::-1]:
                    p.unlink() if p.is_file() else p.rmdir()

    def test_creation_time_decides_where_the_system_has_one(self):
        # ExFAT gives a file another number when it is emptied; a deleted file's number can be used again.
        for number, after, ours in ((-1, [2, 5.5], True), (-1, [2, 6.5], False), (None, [2, 5.5], False),
                                    (None, [None, 6.5], False), (None, [None, 5.5], True)):
            def born(path, first=[True]):
                real = os.lstat(path).st_ino
                if first.pop() if first else False:
                    return [number or real, 5.5]
                return [after[0] or real, after[1]]
            with self.subTest(number=number, after=after), patch.object(task_files, '_born',
                                                                        lambda p, f=[True], b=born: b(p, f)):
                task, path = self.killed(b'half')
                self.assertEqual(task.files.dump()['files'].get(str(path)) == task_files.signature(path), ours)

    def test_full_disk_leaves_no_unknown_file(self):
        files = self.make().files
        with patch.object(task_files, 'open', lambda *a, **k: _Full(open(*a, **k)), create=True), self.assertRaises(OSError):
            files.prepare(str(self.root / 'a.m4a'))
        files.cleanup()
        self.assertEqual(list(self.root.iterdir()), [])

    def test_audio_replaced_while_it_is_written(self):
        files = self.make().files
        path = Path(files.prepare(str(self.root / 'a.m4a')))
        path.rename(path.with_name('old'))
        path.write_bytes(b'someone else')
        files.written(str(path))
        with self.assertRaises(OSError):
            files.check(str(path))      # publish asks the same
        files.cleanup()
        self.assertEqual(path.read_bytes(), b'someone else')

    def test_drive_gone_while_the_audio_is_written(self):
        files = self.make().files
        path = Path(files.prepare(str(self.root / 'a.m4a')))
        path.write_bytes(b'half')
        away = self.root.with_name('away')
        self.root.rename(away)
        files.written(str(path))
        away.rename(self.root)
        files.cleanup()
        self.assertEqual(list(self.root.iterdir()), [])

    def test_finished_audio_is_no_longer_taken_back(self):
        task, path = self.killed(b'whole')
        task.files.prepare(task._expected_name)
        task.files.written(str(path))
        path.write_bytes(b'edited')
        task.files.rebind()
        task.files.cleanup()
        self.assertEqual(path.read_bytes(), b'edited')

    def test_pictures(self):
        info = {'id': 'g', 'title': 'post', 'webpage_url': 'https://example.invalid/g'}
        option = core.QualityOption('all', 'all', 'gallery', 'gallery')
        for code, status in ((0, core.DONE), (errno.EIO, core.FAILED)):
            task = core.DownloadTask(core.ParsedVideo(info['webpage_url'], info, 'post', '', 0, '', [option]), option,
                                     str(self.root / str(code)))
            task.status = core.RUNNING
            self.errors = {'folder': code}

            def fetch(ydl, urls, headers, path, on_bytes, stop):
                on_bytes(1)
                Path(path + '.part').write_bytes(b'x')
                return 1, gallery._publish(path + '.part', path, stop, None)
            jobs = [(1, ['u'], {}, 'jpg', False), (2, ['u'], {}, 'jpg', False)]
            self.seen.clear()
            with patch.object(core, 'gallery_files', return_value=jobs), patch.object(core, 'fetch_file', fetch), \
                    patch.object(core, 'site_cookies_fresh'):
                self.manager._download_gallery(task)
            self.assertEqual(task.status, status, task.error_raw)
            self.assertEqual(self.seen[2][0], os.path.basename(task._expected_name))     # after both pictures
        files = sorted(p.name for p in Path(task._expected_name).iterdir())
        self.errors, task.status = {}, core.RUNNING         # the retry keeps both and only repeats the last step
        self.seen.clear()
        with patch.object(core, 'gallery_files', return_value=jobs), patch.object(core, 'site_cookies_fresh'), \
                patch.object(core, 'fetch_file', side_effect=AssertionError('downloaded again')):
            self.manager._download_gallery(task)
        self.assertEqual((task.status, len(task.outputs), [name for name, _ in self.seen]),
                         (core.EXISTS, 2, [os.path.basename(task._expected_name), '0' if not code else str(code), 'folder']))
        self.assertEqual(sorted(p.name for p in Path(task._expected_name).iterdir()), files)

    def test_recording(self):
        for errors, status, seen in (({}, core.DONE, ['a.mp4', 'folder', 'above']), ({'file': errno.EIO}, core.FAILED, ['a.mp4']),
                                     ({'folder': errno.EIO}, core.FAILED, ['a.mp4', 'folder'])):
            self.seen.clear()
            self.errors = errors
            task = self.make(live=True)
            self.final.write_bytes(b'live')
            task.filepath = str(self.final)
            task.files._live = {str(self.final)}
            task.files.collect()
            self.manager._finish(task)
            self.assertEqual((task.status, [name for name, _ in self.seen][:len(seen)]), (status, seen))
            if status == core.FAILED:       # neither cancel nor a cancelled second recording may delete it
                self.manager.cancel(task)
                self.assertEqual(self.final.read_bytes(), b'live')
