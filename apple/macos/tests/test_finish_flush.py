"""A finished file is written to the disk before it gets its final name, and its folder before the task is done."""
import errno
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation

install_test_isolation()
from app import config, core, task_files
from app.core import gallery

assert_runtime_isolated()


@unittest.skipIf(os.name == 'nt', 'Windows keeps its behavior')
class FinishFlushTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(os.path.realpath(temp.name))
        self.final = self.root / 'a.mp4'
        self.manager = core.DownloadManager(config.Settings, lambda *_: None, lambda *_: None)
        self.seen, self.errors = [], {}
        self.enterContext(patch.object(task_files, '_sync', self.sync))
        # macOS renames with a system call that Linux lacks; both then use hard links here.
        self.enterContext(patch.object(task_files, '_rename_exclusive', side_effect=OSError(errno.ENOTSUP, 'none')))

    def sync(self, path):
        """Note what is flushed and which visible files exist at that moment."""
        path = Path(path)
        self.seen.append((path.name if path != self.root else 'folder',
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
        self.assertEqual(self.seen, [('a.mp4', []), ('a.srt', ['a.mp4']), ('folder', ['a.mp4', 'a.srt'])])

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
            if self.final.exists():
                raise OSError(errno.EIO, 'bad disk')    # also while the video is moved back
            real(path)
        with patch.object(task_files, '_sync', sync), self.assertRaises(OSError):
            task.files.publish(task, task.filepath)
        self.assertEqual([os.path.exists(p) for p in (self.final, task.filepath, subtitle)], [False, True, True])

    def test_volumes_that_cannot_flush_work_as_before(self):
        self.errors = {'file': errno.ENOTSUP, 'folder': errno.EINVAL}
        task = self.staged()
        task.files.publish(task, task.filepath)
        self.assertTrue(self.final.exists())

    def test_audio(self):
        source = self.root / 'hidden' / 'a.m4a'
        source.parent.mkdir()
        source.write_bytes(b'x')
        core.DownloadManager._publish_audio(str(source), str(self.root / 'a.m4a'))
        self.assertEqual(self.seen, [('a.m4a', []), ('folder', ['a.m4a'])])
        os.rename(self.root / 'a.m4a', source)
        self.errors = {'folder': errno.EIO}
        with self.assertRaises(OSError):
            core.DownloadManager._publish_audio(str(source), str(self.root / 'a.m4a'))
        self.assertEqual((source.exists(), (self.root / 'a.m4a').exists()), (True, False))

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
                return 1, gallery._publish_new(path + '.part', path)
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
                         (core.EXISTS, 2, [os.path.basename(task._expected_name)]))
        self.assertEqual(sorted(p.name for p in Path(task._expected_name).iterdir()), files)

    def test_recording(self):
        for code, status in ((0, core.DONE), (errno.EIO, core.FAILED)):
            self.seen.clear()
            self.errors = {'file': code}
            task = self.make(live=True)
            self.final.write_bytes(b'live')
            task.filepath = str(self.final)
            self.manager._finish(task)
            self.assertEqual((task.status, self.seen[0][0]), (status, 'a.mp4'))
            self.assertEqual(self.final.read_bytes(), b'live')      # a recording is never deleted for this
        self.assertEqual(len(self.seen), 1)
