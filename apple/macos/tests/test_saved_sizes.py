"""Estimated sizes (HLS, DASH) are not whole numbers. A saved list with them is not damaged and keeps its progress."""
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation

install_test_isolation()
from app import config, core, task_store

assert_runtime_isolated()


class SavedSizesTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.path = self.root / 'tasks.json'
        self.enterContext(patch.object(task_store, 'PATH', str(self.path)))
        option = core.QualityOption('HD', 'HD', 'v', 'video', streams=[('v', 1)])
        info = {'id': 'v', 'title': 'a', 'webpage_url': 'https://example.invalid/v', 'formats': [{'format_id': 'v'}]}
        self.task = core.DownloadTask(core.ParsedVideo(info['webpage_url'], info, 'a', '', 60.0, '', [option]), option, str(self.root))
        self.task.status = core.RUNNING

    def load(self):
        task, = task_store.load()
        return task.downloaded, task.total, len(list(self.root.glob('tasks.json.broken*')))

    def test_estimate_is_saved_as_a_whole_number(self):
        manager = core.DownloadManager(config.Settings, lambda *_: None, lambda *_: None)
        for done in (10, 10.5, 10.5):
            manager._on_progress(self.task, {'status': 'downloading', 'downloaded_bytes': done, 'total_bytes_estimate': 100.5,
                                             'info_dict': {'format_id': 'v'}})
        self.assertAlmostEqual(self.task.progress, 10.5 / 100)      # the estimate is a whole number from the start
        task_store.save([self.task])
        saved, = json.loads(self.path.read_text())
        self.assertEqual([type(saved[k]) for k in ('downloaded', 'total')], [int, int])
        self.assertEqual(self.load(), (10, 100, 0))

    def test_older_lists(self):
        task_store.save([self.task])
        saved, = json.loads(self.path.read_text())
        for values, wanted in (((10.5, 100.5), (10, 100, 0)), ((10.0, 1e30), (10, 0, 1)), ((-0.5, float('nan')), (0, 0, 1)),
                               (('10', True), (0, 0, 1))):
            with self.subTest(values=values):
                saved['downloaded'], saved['total'] = values
                self.path.write_text(json.dumps([saved]))
                self.assertEqual(self.load(), wanted)
                for copy in self.root.glob('tasks.json.broken*'):
                    copy.unlink()


if __name__ == '__main__':
    unittest.main()
