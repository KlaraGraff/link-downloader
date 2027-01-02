"""A disk error while finished files leave the hidden folder: nothing stays hidden, a retry finishes, no second copy."""
import errno
import itertools
import os
import shutil
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation

install_test_isolation()
from app import config, core, task_files, task_store

assert_runtime_isolated()

LINK, UNLINK, RENAME, SYNC, LSTAT = os.link, os.unlink, os.rename, task_files._sync, os.lstat
MOVE = task_files._move_reserved


class Drive:
    """A volume that breaks at one step. Without links it moves over a placeholder, like ExFAT."""

    def __init__(self, root, links, fault):
        self.root, self.links, self.fault, self.broken, self.shift = root, links, fault, False, 0

    def __getattr__(self, name):
        return getattr(os, name)

    def fail(self):
        raise OSError(errno.EIO, 'bad disk')

    def visible(self, path):
        return Path(path).parent == self.root

    def sync(self, path):
        if self.fault in ('gone', 'delete', 'folder') and os.path.isdir(path) or self.fault == 'write' \
                or self.fault == 'companion' and path.endswith('.srt'):
            self.broken = True
            self.fail()
        SYNC(path)

    def link(self, a, b):
        if not self.links:
            raise OSError(errno.ENOTSUP, 'no links')
        if self.broken and self.fault == 'gone':
            self.fail()
        LINK(a, b)

    def unlink(self, path):
        if self.broken and (self.fault in ('gone', 'name') or self.fault == 'delete' and self.visible(path)):
            self.fail()
        if self.fault == 'source' and not self.visible(path) and any(p.is_file() for p in self.root.iterdir()):
            self.fail()
        UNLINK(path)

    remove = unlink

    def rename(self, a, b):
        if self.fault == 'name' and self.visible(b):
            self.broken = True
        if self.broken and self.fault in ('gone', 'name'):
            self.fail()
        RENAME(a, b)

    def _stat(self, s):
        fields = {k: getattr(s, k) for k in ('st_mode', 'st_ino', 'st_size', 'st_mtime_ns')}
        return type('Stat', (), {**fields, 'st_dev': s.st_dev + self.shift})()

    def lstat(self, path):
        return self._stat(LSTAT(path))

    def stat(self, path):
        return self._stat(os.stat(path))

    def fstat(self, handle):
        return self._stat(os.fstat(handle))


@unittest.skipIf(os.name == 'nt', 'Windows renames in one step')
class FinishMoveTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.base = Path(os.path.realpath(temp.name))
        self.enterContext(patch.object(task_store, 'PATH', str(self.base / 'tasks.json')))
        self.manager = core.DownloadManager(config.Settings, lambda *_: None, lambda *_: None)

    def start(self, links, fault, audio):
        """A download whose last step is running: a finished audio file, or a video with a subtitle."""
        self.root = Path(tempfile.mkdtemp(dir=self.base))
        self.drive = Drive(self.root, links is True, fault)
        for p in (patch.object(task_files, 'os', self.drive), patch.object(task_files, '_sync', self.drive.sync),
                  # macOS renames with a system call that Linux lacks; both then link or copy here.
                  patch.object(task_files, '_rename_exclusive', side_effect=OSError(errno.ENOTSUP, 'none')),
                  patch.object(task_files, '_move_reserved', MOVE if links != 'copy' else lambda *_: None)):
            p.start()
            self.addCleanup(p.stop)
        info = {'id': 'v', 'title': 'a', 'webpage_url': 'https://example.invalid/v'}
        option = core.QualityOption('HD', 'HD', 'v', 'audio' if audio else 'video', streams=[('v', 1)],
                                    convert='m4a' if audio else '')
        task = core.DownloadTask(core.ParsedVideo(url=info['webpage_url'], info=info, title='a', platform='', duration=1,
                                                  uploader='', options=[option]), option, str(self.root))
        self.names = {'a.m4a': b'sound'} if audio else {'a.mp4': b'video', 'a.srt': b'words'}
        first, *others = self.names
        task.status = core.RUNNING
        task._expected_name = str(self.root / first)
        task.filepath = task.files.temp(task._expected_name)
        folder = Path(task.filepath).parent
        task.attachments = {str(folder / name): 'subtitle' for name in others}
        for name, content in self.names.items():
            (folder / name).write_bytes(content)
            task.files.remember(str(folder / name))
        self.manager._checkpoint(task, 'publish')
        self.manager._download(task)
        return task

    def files(self):
        return {str(p.relative_to(self.root)): p.read_bytes() for p in self.root.rglob('*') if p.is_file()}

    def repair(self):
        self.drive.fault, self.drive.broken = '', False

    def cases(self):
        for links, faults in ((True, ('source',)), (False, ('name',)), ('copy', ('source', 'name'))):     # a move has no source to delete
            for fault in ('folder', 'gone', 'delete', *faults):
                for audio in (True, False):
                    yield links, fault, audio

    def test_retry(self):
        for links, fault, audio in self.cases():
            for restart in ('', 'restart', 'new device number'):
                with self.subTest(links=links, fault=fault, audio=audio, restart=restart):
                    task = self.start(links, fault, audio)
                    self.assertEqual((task.status, 'bad disk' in task.error_raw), (core.FAILED, True))
                    self.assertFalse(task.outputs)
                    self.repair()
                    if restart:
                        task_store.save([task])
                        self.drive.shift = int(restart != 'restart')
                        task, = task_store.load()
                        self.assertEqual(task.status, core.FAILED)
                        self.assertNotIn('原文件', task.error)
                    task.status = core.RUNNING
                    self.manager._download(task)
                    self.assertEqual(task.status, core.DONE, task.error_raw)
                    self.assertEqual(self.files(), self.names)      # its own name, nothing hidden, no second copy
                    self.assertFalse(list(self.root.glob('.vd-*')))
                    self.assertEqual(task.filepath, task._expected_name)

    def test_cancel(self):
        for links, fault, audio in self.cases():
            with self.subTest(links=links, fault=fault, audio=audio):
                task = self.start(links, fault, audio)
                self.repair()
                self.manager.cancel(task)
                self.assertEqual(task.status, core.CANCELED)
                self.assertFalse(list(self.root.glob('.vd-*')))
                # What could not be taken back stays, whole and visible. An empty file never does.
                left = {} if fault in ('folder', 'source', 'name') or not links and fault == 'delete' else self.names
                self.assertEqual({k: v for k, v in self.files().items() if left.get(k) != v}, {})
                self.assertEqual(bool(self.files()), bool(left))

    def test_replaced_file_is_left_alone(self):
        for links, fault in ((True, 'delete'), (False, 'gone'), ('copy', 'delete')):
            with self.subTest(links=links):
                task = self.start(links, fault, True)
                self.repair()
                final = self.root / 'a.m4a'
                final.unlink()
                final.write_bytes(b'someone else')
                if not links:       # the only copy was the replaced one: an empty placeholder is not a finished file
                    self.assert_downloads_again(task)
                    self.assertEqual(self.files(), {'a.m4a': b'someone else'})
                    continue
                task.status = core.RUNNING
                self.manager._download(task)
                self.assertEqual(task.status, core.DONE, task.error_raw)
                self.assertEqual(self.files(), {'a.m4a': b'someone else', 'a (2).m4a': b'sound'})

    def test_drive_pulled_before_the_file_was_written(self):
        for audio, damage, shift, restart in itertools.product(
                (True, False), ('', 'missing', 'cut', 'no folder'), (0, 1), (True, False)):
            if not damage and not shift:
                continue        # the same drive and the same file: only the last step is left
            with self.subTest(audio=audio, damage=damage, shift=shift, restart=restart):
                task = self.start(True, 'write', audio)
                self.assertEqual(task.status, core.FAILED)
                path = Path(task.filepath)
                if damage == 'missing':
                    path.unlink()
                elif damage == 'cut':
                    os.truncate(path, 0)
                elif damage:
                    shutil.rmtree(path.parent)
                if restart:
                    task_store.save([task])
                self.repair()
                self.drive.shift = shift
                if restart:
                    task, = task_store.load()
                self.assert_downloads_again(task)
                # An unsure file stays until the new download is complete, and cancel removes it.
                self.assertEqual({v for v in self.files().values() if v} - {b'words'},
                                 set() if damage else {b'sound' if audio else b'video'})
                self.manager.cancel(task)
                self.assertFalse([k for k, v in self.files().items() if v])

    def assert_downloads_again(self, task):
        task.status, task.refresh_source = core.RUNNING, False
        with patch.object(core, 'new_ydl', side_effect=RuntimeError('downloads again')):
            self.manager._download(task)
        self.assertIn('downloads again', task.error_raw)

    def test_unsure_companion_does_not_cost_the_video(self):
        # Finishes from the disk alone, so it makes no difference whether the source is gone.
        for missing, kind, restart in itertools.product((True, False), ('subtitle', 'cover'), (True, False)):
            with self.subTest(missing=missing, kind=kind, restart=restart):
                task = self.start(True, 'companion', False)
                self.assertEqual(task.status, core.FAILED)
                companion, = task.recovery['attachments']
                task.recovery['attachments'][companion] = kind
                if missing:
                    os.unlink(companion)
                task_store.save([task])
                self.repair()
                self.drive.shift = 1
                if restart:
                    task, = task_store.load()
                task.status = core.RUNNING
                with patch.object(core, 'new_ydl', side_effect=AssertionError('downloads again')):
                    self.manager._download(task)
                self.assertEqual((task.status, self.files()), (core.DONE, {'a.mp4': b'video'}), task.error_raw)
                self.assertIn('没有保留', task.note)
                self.assertFalse(list(self.root.glob('.vd-*')))

    def test_disk_that_still_fails_loses_nothing(self):
        for fault, audio in itertools.product(('write', 'folder'), (True, False)):
            with self.subTest(fault=fault, audio=audio):
                task = self.start(True, fault, audio)
                self.repair()
                real = self.drive.lstat

                def lstat(path):
                    if '.vd-' in str(path):
                        self.drive.fail()
                    return real(path)
                self.drive.lstat = lstat
                task.status = core.RUNNING
                self.manager._download(task)
                self.assertEqual((task.status, bool(task.recovery)), (core.FAILED, True))
                self.drive.lstat = real
                task.status = core.RUNNING
                self.manager._download(task)
                self.assertEqual((task.status, self.files()), (core.DONE, self.names))

    def test_edited_subtitle_does_not_cost_the_video(self):
        task = self.start(True, 'write', False)     # never confirmed as written, as on Windows
        self.repair()
        Path(next(iter(task.attachments))).write_bytes(b'edited')
        task.status = core.RUNNING
        self.manager._download(task)
        self.assertEqual((task.status, sorted(self.files().values())), (core.FAILED, [b'edited', b'video']))

    def test_replaced_video_on_windows(self):
        # Nothing can be confirmed as written there, so a change does not mean that the drive went away.
        task = self.start(True, 'write', False)
        self.repair()
        Path(task.filepath).write_bytes(b'edited')
        self.drive.name, task.status = 'nt', core.RUNNING
        self.manager._download(task)
        self.assertEqual((task.status, bool(task.recovery)), (core.FAILED, True))
        self.assertIn('已变动', task.error_raw)

    def test_audio_that_was_removed_by_hand(self):
        for fault in ('folder', 'gone'):        # kept in the hidden folder, or left at its final place
            with self.subTest(fault=fault):
                task = self.start(True, fault, True)
                self.repair()
                for p in self.root.rglob('*.m4a'):
                    p.unlink()
                self.assert_downloads_again(task)
                self.manager.cancel(task)
                self.assertFalse(list(self.root.glob('.vd-*')))

    def test_changed_video_is_not_replaced(self):
        task = self.start(True, 'folder', False)
        self.repair()
        Path(task.filepath).write_bytes(b'edited')
        task.status = core.RUNNING
        self.manager._download(task)
        self.assertEqual(task.status, core.FAILED)
        self.assertIn('已变动', task.error_raw)
        self.assertIn(b'edited', self.files().values())

    def test_unreadable_subtitle_is_not_dropped(self):
        task = self.start(True, 'folder', False)
        subtitle, = task.attachments
        self.repair()
        real = self.drive.lstat

        def lstat(path):
            if path == subtitle and self.drive.fault == 'read':
                self.drive.fail()
            return real(path)
        self.drive.lstat, self.drive.fault = lstat, 'read'
        with self.assertRaises(OSError):
            task.files.publish(task, task.filepath)
        self.repair()
        task.files.publish(task, task.filepath)
        self.assertEqual(self.files(), self.names)

    def test_extracted_audio_survives_an_older_folder_of_the_same_name(self):
        files = task_files.TaskFiles(str(self.base))
        for i in range(2):
            path = Path(files.temp(str(self.base / 'a.m4a')))
            path.write_bytes(b'%d' % i)
            files.remember(str(path))
            files._dirs[str(path.parent)][0] += '' if i else ' '      # not reused, as after a changed half file
        for entry in files._dirs.values():
            entry[0] = entry[0].strip()
        files.cleanup(keep=str(path.parent))
        self.assertEqual([p.read_bytes() for p in self.base.glob('.vd-*/*')], [b'1'])

    def test_drive_still_away_at_the_first_retry(self):
        task = self.start(True, 'gone', True)
        away = self.root.with_name('away')
        self.root.rename(away)
        task.status = core.RUNNING
        with patch.object(self.drive, 'makedirs', side_effect=PermissionError(errno.EACCES, '/Volumes'), create=True), \
                self.assertRaises(PermissionError):        # macOS lets nobody create the missing drive's folder
            self.manager._download(task)
        self.assertTrue(task.recovery)
        away.rename(self.root)
        self.repair()
        task.status = core.RUNNING
        self.manager._download(task)
        self.assertEqual((task.status, self.files()), (core.DONE, self.names))


if __name__ == '__main__':
    unittest.main()
