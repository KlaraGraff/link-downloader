"""Saved downloads survive a new device number for the same volume (restart, external drive plugged in again)."""
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation

install_test_isolation()
from app import config, core, task_files, task_store

assert_runtime_isolated()

REAL = os.lstat


@unittest.skipIf(os.name == 'nt', 'Windows volume serial numbers do not change')
class VolumeRenumberTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.disk = Path(os.path.realpath(temp.name)) / 'disk'
        self.disk.mkdir()
        self.enterContext(patch.object(task_store, 'PATH', os.path.join(temp.name, 'tasks.json')))
        self.target = str(self.disk / 'a.mp4')
        self.task = self.make()
        self.folder = Path(self.task.files.temp(self.target)).parent
        self.part = self.folder / 'a.mp4.part'
        self.part.write_bytes(b'x' * 1000)
        self.task.files.collect()
        self.task.files.sync()

    def make(self):
        info = {'id': 'v', 'title': 'a', 'webpage_url': 'https://example.invalid/v'}
        option = core.QualityOption('HD', 'HD', 'v', 'video', streams=[('v', 1)])
        task = core.DownloadTask(core.ParsedVideo(url=info['webpage_url'], info=info, title='a', platform='', duration=1,
                                                  uploader='', options=[option]), option, str(self.disk))
        task.status = core.PAUSED
        return task

    def renumber(self, by=1):
        def lstat(path, *args, **kwargs):
            s = REAL(path, *args, **kwargs)
            fields = {k: getattr(s, k) for k in ('st_mode', 'st_ino', 'st_size', 'st_mtime_ns')}
            return type('Stat', (), {**fields, 'st_dev': s.st_dev + by})()
        # Only this module compares identities; the rest of the process keeps the real calls.
        self.enterContext(patch.object(task_files, 'os', _Os(lstat)))

    def reopen(self):
        task_store.save([self.task])
        return task_store.load()[0]

    def test_cancel_after_the_drive_came_back_while_running(self):
        self.renumber()
        self.task.files.cleanup()
        self.assertFalse(self.folder.exists())

    def test_attribute_files_of_exfat(self):
        # macOS keeps extended attributes in "._name" there. They belong to the recorded file, nothing else does.
        double = b'\x00\x05\x16\x07' + b'\0' * 100
        shadow = self.folder / '._a.mp4.part'
        shadow.write_bytes(double)
        self.assertEqual(self.reopen().files.temp(self.target), str(self.folder / 'a.mp4'))
        for name, data in (('._a.mp4.part', b'someone else'), ('._other', double)):
            with self.subTest(name=name, data=data[:4]):
                (self.folder / name).write_bytes(data)
                files = self.reopen().files
                self.assertNotEqual(files.temp(self.target), str(self.folder / 'a.mp4'))
                files.cleanup()
                self.assertEqual((self.folder / name).read_bytes(), data)
                (self.folder / name).unlink()
                shadow.write_bytes(double)
                self.part.write_bytes(b'x' * 1000)
                self.task.files.remember(str(self.part))
                self.task.files.sync()
        self.task.files.cleanup()
        self.assertFalse(self.folder.exists())

    def test_attribute_file_of_a_replaced_file_is_kept(self):
        shadow = self.folder / '._a.mp4.part'
        shadow.write_bytes(b'\x00\x05\x16\x07')
        self.part.write_bytes(b'someone else')
        self.task.files.cleanup()
        self.assertTrue(shadow.exists() and self.part.exists())

    def test_attribute_files_that_were_there_before_are_kept(self):
        picture, shadow = self.folder.parent / 'a.jpg', self.folder.parent / '._a.jpg'
        shadow.write_bytes(b'\x00\x05\x16\x07')
        picture.write_bytes(b'x')
        self.task.files.remember(str(picture))
        (self.folder / '._other').write_bytes(b'\x00\x05\x16\x07')
        # The rmdir of macOS deletes every "._" file when nothing else is left in the folder.
        with patch('os.rmdir', side_effect=AssertionError('removes files of others')):
            self.task.files.cleanup()
        self.assertEqual((picture.exists(), shadow.exists(), (self.folder / '._other').exists()), (False, True, True))

    def test_unflushed_files_start_over_but_are_cleaned(self):
        # Unplugged without ejecting: size and time can be right while the content never reached the disk.
        with patch.object(task_files, '_sync', side_effect=OSError(5, 'gone')):
            self.task.files._synced = {}
            self.task.files.sync()
        for by in (1, 1, 0):            # still refused after another restart, and when the first number comes back
            task_store.save([self.task])
            self.renumber(by)
            self.task = task_store.load()[0]
            self.assertNotEqual(Path(self.task.files.temp(self.target)).parent, self.folder)
        self.task.files.cleanup()
        self.assertFalse(self.folder.exists())

    def test_tasks_from_older_versions(self):
        old = self.task.files.dump()
        del old['synced']
        for by in (0, 1):
            self.renumber(by)
            files = task_files.TaskFiles(str(self.disk))
            files.restore(old)
            self.assertEqual(Path(files.temp(self.target)).parent == self.folder, not by)
        files.cleanup()
        self.assertFalse(self.folder.exists())

    def test_only_a_stopped_task_is_flushed(self):
        calls = []
        self.enterContext(patch.object(task_files, '_sync', calls.append))
        manager = core.DownloadManager(lambda: None, lambda *_: None, lambda *_: None)
        self.enterContext(patch.object(manager, '_schedule'))

        def stop(task, how):
            task._stop = how
            manager._stopped(task)
        for end, status, count in ((lambda t: stop(t, 'pause'), core.PAUSED, 1),
                                   (lambda t: manager._fail_task(t, error='', error_raw=''), core.FAILED, 1),
                                   (lambda t: stop(t, 'cancel'), core.CANCELED, 0),
                                   (lambda t: manager._transition(t, core.DONE), core.DONE, 0)):
            calls.clear()
            self.task.files._synced = {}
            self.task.status, self.task._stop, self.task._slot = core.RUNNING, None, False
            self.task._settled.clear()
            with patch.object(manager, '_download', end):
                manager._worker(self.task)
            self.assertEqual((self.task.status, len(calls), self.task._settled.is_set()), (status, count, True))

    def test_continue_while_the_drive_is_missing_keeps_progress(self):
        task_store.save([self.task])
        away = self.disk.with_name('away')
        manager = core.DownloadManager(lambda: None, lambda *_: None, lambda *_: None)
        self.enterContext(patch.object(manager, '_schedule'))

        def fail(task):
            task.files.rebind()
            raise FileNotFoundError(2, 'gone')
        self.enterContext(patch.object(manager, '_download', fail))
        self.disk.rename(away)
        reopened = task_store.load()[0]     # the app opened without the drive; the other one kept running
        for task in (self.task, reopened):
            for _ in range(2):
                task.status, task._slot = core.RUNNING, False
                manager._worker(task)
                self.assertEqual(task.status, core.FAILED)
        task_store.save([reopened])
        reopened = task_store.load()[0]
        away.rename(self.disk)
        self.renumber()
        for task in (self.task, reopened):
            task.files.rebind()
            self.assertEqual(task.files.temp(self.target), str(self.folder / 'a.mp4'))

    def test_files_in_use_again_need_a_new_flush(self):
        # Volumes with whole-second times can give the rewritten file the same size and time.
        stamp = os.stat(self.part)
        self.task.files.temp(self.target)
        self.assertEqual(self.task.files.dump()['synced'], {})
        self.part.write_bytes(b'y' * 1000)
        os.utime(self.part, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
        calls = []
        with patch.object(task_files, '_sync', calls.append):
            self.task.files.collect()
            self.task.files.sync()
        self.assertEqual(calls, [str(self.part)])
        self.task.files.reopen(str(self.part), [])      # the same for a finished file that is processed again
        self.assertEqual(self.task.files.dump()['synced'], {})

    def test_lost_progress_file_starts_over(self):
        # Without its .vdstate a preallocated .part looks complete, and would be reported as done.
        state = Path(str(self.part) + '.vdstate')
        state.write_text('{}')
        self.task.files.stream(str(self.folder / 'a.mp4'))
        self.task.files.collect()
        self.task.files.sync()
        task_store.save([self.task])
        state.unlink()
        self.renumber()
        self.task = task_store.load()[0]
        self.task.files.sync()          # stopped again before anything was read
        for task in (self.task, self.reopen()):
            self.assertNotEqual(Path(task.files.temp(self.target)).parent, self.folder)
        self.task.files.cleanup()
        self.assertFalse(self.folder.exists())

    def test_resume_or_cancel_after_restart(self):
        task_store.save([self.task])
        self.renumber()
        files = task_store.load()[0].files
        self.assertEqual(files.temp(self.target), str(self.folder / 'a.mp4'))
        files.cleanup()
        self.assertFalse(self.folder.exists())

    def test_list_saved_while_a_retry_starts(self):
        # The folder of the last attempt must not make the save claim unflushed files under the new number.
        manager = core.DownloadManager(config.Settings, lambda *_: None, lambda *_: None)
        for by, reused in ((1, True), (2, False)):      # flushed by setUp, then in use again without a flush
            self.renumber(by)
            self.task.status = core.RUNNING
            with patch.object(core, 'site_cookies_fresh', lambda *_: task_store.save([self.task])), \
                    patch.object(core, 'new_ydl', side_effect=OSError('stop here')):
                manager._download(self.task)
            self.assertEqual(self.task.status, core.FAILED)
            self.assertEqual(self.task.files.temp(self.target) == str(self.folder / 'a.mp4'), reused)
        self.task.files.cleanup()
        self.assertFalse(self.folder.exists())

    def test_changed_file_is_never_claimed(self):
        task_store.save([self.task])
        self.part.write_bytes(b'someone else')
        self.renumber()
        for files in (task_store.load()[0].files, self.task.files):
            self.assertNotEqual(files.temp(self.target), str(self.folder / 'a.mp4'))
            files.cleanup()
            self.assertEqual(self.part.read_bytes(), b'someone else')

    def test_replaced_file_with_another_number_is_kept(self):
        task_store.save([self.task])
        stamp = os.stat(self.part)
        other = self.folder / 'other'
        other.write_bytes(b'y' * 1000)
        os.utime(other, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
        os.replace(other, self.part)
        self.renumber()
        task_store.load()[0].files.cleanup()
        self.assertEqual(self.part.read_bytes(), b'y' * 1000)

    def test_missing_drive_keeps_progress(self):
        task_store.save([self.task])
        away = self.disk.with_name('away')
        self.disk.rename(away)
        self.task = task_store.load()[0]
        self.task = self.reopen()       # the app saves the list again right after starting
        self.task.files.cleanup()
        away.rename(self.disk)
        self.assertTrue(self.part.exists())
        self.renumber()
        self.task.files.rebind()
        self.assertEqual(self.task.files.temp(self.target), str(self.folder / 'a.mp4'))

    def test_finished_outputs_and_damaged_records(self):
        done = self.disk / 'done.mp4'
        done.write_bytes(b'done')
        saved = {'path': str(done), 'stamp': task_files.signature(str(done))}
        self.renumber()
        now = task_files.signature(str(done))
        self.assertNotEqual(now, saved['stamp'])
        self.assertEqual(task_files.output_paths([saved], ''), [(str(done), now)])
        for bad in ('text', 5, [1], [1, now[1]], {'a': 1}, [1, now[1], 0, now[3]]):
            self.assertEqual(task_files.output_paths([dict(saved, stamp=bad)], ''), [])

    def test_finished_cloud_drive_files(self):
        done = self.disk / 'pan.bin'
        done.write_bytes(b'pan')
        dev, ino, size, modified = task_files.signature(str(done))
        file = {'relative': '', 'id': f'{dev:x}:{ino:x}', 'size': size, 'modified': modified}
        self.renumber()

        def paths(**changes):
            return [p for p, _ in task_files.batch_paths(
                [{'status': 'completed', 'filePath': str(done), 'outputs': [dict(file, **changes)]}])]
        self.assertEqual(paths(), [str(done)])
        for changes in ({'id': f'{dev:x}:{ino + 1:x}'}, {'id': None}, {'size': size + 1}, {'modified': modified + 1}):
            self.assertEqual(paths(**changes), [])

    def test_damaged_saved_identities(self):
        good = self.task.files.dump()
        for bad in (None, 5, 'text', [], [1], [None, None]):
            data = json.loads(json.dumps(good))
            data['dirs'][str(self.folder)][1] = bad
            files = task_files.TaskFiles(str(self.disk))
            files.restore(data)
            self.assertEqual(files.dump()['dirs'], {})


class _Os:
    """The os module with another lstat."""
    def __init__(self, lstat):
        self.lstat = lstat

    def __getattr__(self, name):
        return getattr(os, name)
