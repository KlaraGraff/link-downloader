"""A queued cloud upload survives a new device number for the same volume (restart, external drive plugged in again)."""
import os
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import Mock, patch

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation

install_test_isolation()
from app import gdrive, secure_store

assert_runtime_isolated()

REAL = os.lstat


@unittest.skipIf(os.name == 'nt', 'Windows volume serial numbers do not change')
class CloudRenumberTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        for name in ('QUEUE_PATH', 'UPLOADED_PATH'):
            self.enterContext(patch.object(gdrive, name, os.path.join(temp.name, name + '.json')))
        # Other modules install the Mac adapters for good, and the isolated keychain has no key for the saved queue.
        self.enterContext(patch.object(secure_store, '_backend', (lambda data: data[::-1],) * 2))
        self.trashed = []
        self.enterContext(patch.object(gdrive, 'to_recycle_bin', self.trashed.append))
        self.path = os.path.join(temp.name, 'a.mp4')
        with open(self.path, 'wb') as f:
            f.write(os.urandom(100_000))
        self.drive = Mock(auth=SimpleNamespace(logged_in=True, email='a@example.invalid'))
        self.drive.find_same.return_value = None
        self.drive.start_upload.return_value = 'session'
        self.drive.upload.return_value = 'uploaded'
        self.uploader().add(self.path, ['x'], group='task:1', keep_local=False)

    def uploader(self):
        up = gdrive.Uploader(self.drive, workers=0)
        self.addCleanup(up.flush)
        return up

    def renumber(self, **changed):
        def lstat(path, *args, **kwargs):
            s = REAL(path, *args, **kwargs)
            fields = {k: getattr(s, k) for k in ('st_mode', 'st_ino', 'st_size', 'st_mtime_ns')}
            fields |= {k: fields[k] + by for k, by in changed.items()}
            return SimpleNamespace(**fields, st_dev=s.st_dev + 1)
        self.enterContext(patch.object(gdrive.os, 'lstat', lstat))

    def edit_outside_the_samples(self):
        """Same file number, size and time; the quick check reads only the start, the middle and the end."""
        s = os.stat(self.path)
        with open(self.path, 'r+b') as f:
            f.seek(20_000)
            f.write(b'other')
        os.utime(self.path, ns=(s.st_atime_ns, s.st_mtime_ns))

    def refused(self):
        up = self.uploader()
        with self.assertRaises(gdrive.DriveError):
            up._run(*up.jobs.values())
        self.drive.upload.assert_not_called()
        self.assertEqual(self.trashed, [])

    def test_upload_goes_on_after_a_restart(self):
        self.renumber()
        up = self.uploader()            # the app is opened again
        job, = up.jobs.values()
        up._run(job)
        self.assertEqual((job['state'], self.trashed), (gdrive.DONE, [self.path]))
        self.assertTrue(up.uploaded_info(self.path))

    def test_uploaded_file_is_still_known(self):
        up = self.uploader()
        up._run(*up.jobs.values())
        self.renumber()
        up = self.uploader()
        self.assertTrue(up.uploaded_info(self.path))
        self.assertIsNone(up.add(self.path, ['x']))

    def test_any_other_difference_is_refused(self):
        for field in ('st_ino', 'st_size', 'st_mtime_ns'):
            with self.subTest(field):
                self.renumber(**{field: 1})
                self.refused()

    def test_other_content_is_refused(self):
        s = os.stat(self.path)
        with open(self.path, 'r+b') as f:
            f.write(b'other')
        os.utime(self.path, ns=(s.st_atime_ns, s.st_mtime_ns))
        self.renumber()
        self.refused()

    def test_half_uploaded_file_is_compared_in_full(self):
        """The first part is in the cloud already: the rest must come from the same file, or nothing is trashed."""
        up = self.uploader()
        self.drive.upload.side_effect = InterruptedError
        with self.assertRaises(InterruptedError):
            up._run(*up.jobs.values())
        up._persist()
        up.flush()
        self.drive.upload.reset_mock(side_effect=True)
        self.edit_outside_the_samples()
        self.renumber()
        self.refused()


if __name__ == '__main__':
    unittest.main()
