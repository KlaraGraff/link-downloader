"""HFS+ and exFAT list accented and Korean names in another Unicode form (NFD) than the one they were written with."""
import os
import tempfile
import unicodedata
import unittest
from unittest.mock import patch

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation

install_test_isolation()
from app import core, fsutil, task_files, task_store

assert_runtime_isolated()
NAME = unicodedata.normalize('NFC', 'Café が 한글')


def nfd(name):
    return unicodedata.normalize('NFD', name)


class UnicodeNamesTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.disk = os.path.join(os.path.realpath(temp.name), 'disk')
        os.mkdir(self.disk)
        self.enterContext(patch.object(task_store, 'PATH', os.path.join(temp.name, 'tasks.json')))
        self.target = os.path.join(self.disk, NAME + '.mp4')
        real = os.listdir
        # Such a disk lists NFD and opens both forms; here only the listing has to differ.
        self.enterContext(patch('os.listdir', lambda *a: [nfd(n) for n in real(*a)]))
        lstat = os.lstat
        self.enterContext(patch('os.lstat', lambda p, *a, **k: lstat(
            unicodedata.normalize('NFC', p) if isinstance(p, str) else p, *a, **k)))
        info = {'id': 'v', 'title': 'a', 'webpage_url': 'https://example.invalid/v'}
        option = core.QualityOption('HD', 'HD', 'v', 'video', streams=[('v', 1)])
        self.task = core.DownloadTask(core.ParsedVideo(url=info['webpage_url'], info=info, title='a', platform='', duration=1,
                                                       uploader='', options=[option]), option, self.disk)
        self.task.status = core.PAUSED
        self.temp = self.task.files.temp(self.target)
        self.written = [self.temp + x for x in ('.part', '.part-Frag3', '.part-Frag3.part', '.ytdl')]
        for path in self.written:
            with open(path, 'wb') as f:
                f.write(b'x' * 10)
        self.task.files.collect()
        self.task.files.sync()

    def test_unfinished_files_are_recorded_under_our_spelling(self):
        self.assertEqual(sorted(self.task.files.dump()['files']), sorted(self.written))

    def test_resume_after_restart(self):
        task_store.save([self.task])
        self.assertEqual(task_store.load()[0].files.temp(self.target), self.temp)

    def test_cancel_leaves_nothing(self):
        self.task.files.cleanup()
        self.assertEqual(os.listdir(self.disk), [])

    def test_replaced_file_is_still_refused(self):
        with open(self.temp + '.part', 'wb') as f:
            f.write(b'someone else')
        task_store.save([self.task])
        self.assertNotEqual(task_store.load()[0].files.temp(self.target), self.temp)
        self.task.files.cleanup()
        self.assertTrue(os.path.exists(self.temp + '.part'))

    def test_subtitles_are_found_under_our_spelling(self):
        base = os.path.join(self.disk, NAME)
        for name in ('.zh.srt', '.zh-TW.srt', ' 2.zh.srt'):
            with open(base + name, 'wb'):
                pass
        self.assertEqual(fsutil.starting_with(base + '.zh.'), [base + '.zh.srt'])
        self.assertEqual(fsutil.starting_with(os.path.join(self.disk, 'gone', 'a.')), [])


if __name__ == '__main__':
    unittest.main()
