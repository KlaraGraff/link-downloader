"""Saved downloads survive a new device number for the same volume (restart, external drive plugged in again)."""
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation

install_test_isolation()
from app import core, task_files, task_store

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

    def make(self):
        info = {'id': 'v', 'title': 'a', 'webpage_url': 'https://example.invalid/v'}
        option = core.QualityOption('HD', 'HD', 'v', 'video', streams=[('v', 1)])
        task = core.DownloadTask(core.ParsedVideo(url=info['webpage_url'], info=info, title='a', platform='', duration=1,
                                                  uploader='', options=[option]), option, str(self.disk))
        task.status = core.PAUSED
        return task

    def renumber(self):
        def lstat(path, *args, **kwargs):
            s = REAL(path, *args, **kwargs)
            fields = {k: getattr(s, k) for k in ('st_mode', 'st_ino', 'st_size', 'st_mtime_ns')}
            return type('Stat', (), {**fields, 'st_dev': s.st_dev + 1})()
        # Only this module compares identities; the rest of the process keeps the real calls.
        self.enterContext(patch.object(task_files, 'os', _Os(lstat)))

    def reopen(self):
        task_store.save([self.task])
        return task_store.load()[0]

    def test_resume_after_restart(self):
        task_store.save([self.task])
        self.renumber()
        files = task_store.load()[0].files
        self.assertEqual(files.temp(self.target), str(self.folder / 'a.mp4'))

    def test_cancel_after_restart_removes_own_files(self):
        task_store.save([self.task])
        self.renumber()
        task_store.load()[0].files.cleanup()
        self.assertFalse(self.folder.exists())

    def test_plugged_in_again_while_running(self):
        self.renumber()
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


if __name__ == '__main__':
    unittest.main()
