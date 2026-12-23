"""Every state change around the flush of a stopping download: pause, cancel, retry, quit, remove, several tasks at once."""
import os
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest.mock import MagicMock, patch

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation

install_test_isolation()
from app import config, core, task_files, task_store

assert_runtime_isolated()


class StopFlushTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = os.path.realpath(temp.name)
        self.enterContext(patch.object(task_store, 'PATH', os.path.join(self.root, 'tasks.json')))
        self.settings = config.Settings()
        self.settings.max_concurrent = 1
        self.shown = []
        self.manager = core.DownloadManager(lambda: self.settings, lambda t: self.shown.append(t.status), lambda *_: None)
        self.enterContext(patch.object(self.manager, '_download', self.download))
        self.flushing, self.flushed = threading.Event(), threading.Event()
        self.addCleanup(self.flushed.set)
        self.enterContext(patch.object(task_files, '_sync', self.flush))
        self.error = False
        self.most = self.active = 0

    def flush(self, path):
        self.flushing.set()
        self.flushed.wait(10)

    def download(self, task):
        """What the real one does around a stop, with a file instead of a network."""
        self.active += 1
        self.most = max(self.most, self.active)
        part = task.files.temp(os.path.join(self.root, f'{task.id}.mp4')) + '.part'
        Path(part).write_bytes(b'x' * 1000)
        task.files.collect()
        try:
            if self.error:
                self.manager._fail_task(task, error='broken', error_raw='broken')
                return
            self.until(lambda: task._stop)
            if self.manager._stopped(task):
                self.manager._cleanup_partial(task)
        finally:
            self.active -= 1

    def until(self, test, seconds=8):
        end = time.monotonic() + seconds
        while not test():
            self.assertLess(time.monotonic(), end, 'timed out')
            time.sleep(0.005)

    def make(self):
        info = {'id': 'v', 'title': 'a', 'webpage_url': 'https://example.invalid/v'}
        option = core.QualityOption('HD', 'HD', 'v', 'video', streams=[('v', 1)])
        return core.DownloadTask(core.ParsedVideo(url=info['webpage_url'], info=info, title='a', platform='', duration=1,
                                                  uploader='', options=[option]), option, self.root)

    def start(self):
        task = self.make()
        self.manager.add(task)
        self.until(lambda: task.files.dump()['files'])
        return task

    def stopping(self, error=False):
        """A task whose flush is running and does not end by itself."""
        self.error = error
        self.flushing.clear()
        task = self.start()
        if not error:
            self.manager.pause(task)
        self.assertTrue(self.flushing.wait(8))
        self.error = False
        return task

    def settle(self, *tasks):
        self.flushed.set()
        for task in tasks:
            self.assertTrue(task._settled.wait(8))

    def folders(self):
        return [n for n in os.listdir(self.root) if n.startswith('.vd-')]

    def test_cancel_and_retry_keep_the_count(self):
        for error in (False, True):
            with self.subTest(error=error):
                self.flushed.clear()
                task = self.stopping(error)
                self.manager.cancel(task)
                self.manager.resume(task)       # too early: the first worker still holds the slot
                self.settle(task)
                self.assertEqual((task.status, self.manager._running, self.folders()), (core.CANCELED, 0, []))
                self.manager.resume(task)
                self.until(lambda: task.files.dump()['files'])
                self.assertEqual(self.manager._running, 1)
                self.manager.cancel(task)
                self.settle(task)
                self.assertEqual((self.manager._running, self.most), (0, 1))

    def test_not_shown_as_stopped_before_the_flush_is_done(self):
        # "Continue" is ignored until the worker has ended, so the card must not offer it yet.
        for error, status in ((False, core.PAUSED), (True, core.FAILED)):
            with self.subTest(status=status):
                self.flushed.clear()
                task = self.stopping(error)
                self.assertEqual(task.status, core.RUNNING)
                self.assertFalse(self.manager.remove(task))
                self.settle(task)
                self.assertEqual((task.status, self.shown[-1]), (status, status))
                self.assertTrue(self.manager.remove(task))
                self.assertEqual(self.manager._running, 0)

    def test_quit_waits_for_the_flush(self):
        for error in (False, True):
            with self.subTest(error=error):
                self.flushed.clear()
                task = self.stopping(error)
                timer = threading.Timer(0.3, self.flushed.set)
                timer.start()
                self.addCleanup(timer.join)
                self.manager.pause_for_exit()
                task_store.save([task])
                files = task_store.load()[0].files.dump()
                self.assertTrue(files['files'])
                self.assertEqual(files['synced'], files['files'])
                self.settle(task)

    def test_quit_after_cancel_forgets_the_task(self):
        task = self.stopping()
        self.manager.cancel(task)
        timer = threading.Timer(0.3, self.flushed.set)
        timer.start()
        self.addCleanup(timer.join)
        self.manager.pause_for_exit()
        self.assertEqual(task_store.save([task]), 0)

    def test_cancel_between_the_new_status_and_the_end_of_the_worker(self):
        self.flushed.set()
        reached, go = threading.Event(), threading.Event()
        self.addCleanup(go.set)
        real = self.manager._download

        def download(task):
            real(task)
            reached.set()
            go.wait(8)
        with patch.object(self.manager, '_download', download):
            task = self.start()
            self.manager.pause(task)
            self.assertTrue(reached.wait(8))
            self.manager.cancel(task)
            self.manager.resume(task)
            go.set()
            self.until(lambda: task._settled.is_set() and not self.active)
        self.assertEqual((task.status, self.manager._running, self.folders()), (core.CANCELED, 0, []))

    def test_several_tasks_at_once(self):
        self.settings.max_concurrent = 3
        tasks = [self.stopping() for _ in range(3)]
        waiting = self.make()
        self.manager.add(waiting)
        self.assertEqual(waiting.status, core.QUEUED)
        self.manager.cancel(tasks[0])
        self.manager.pause(tasks[1])
        for task in tasks:
            self.manager.resume(task)
        self.settle(*tasks)
        self.until(lambda: waiting.files.dump()['files'])
        self.assertEqual([t.status for t in tasks], [core.CANCELED, core.PAUSED, core.PAUSED])
        self.assertEqual((self.manager._running, self.most), (1, 3))
        self.manager.cancel(waiting)
        self.settle(waiting)
        self.assertEqual(self.manager._running, 0)

    def test_cancel_a_waiting_task_at_once(self):
        self.flushed.set()
        again = self.start()
        self.manager.pause(again)
        self.settle(again)
        busy, fresh = self.start(), self.make()     # the only slot is taken
        self.manager.add(fresh)
        self.manager.resume(again)
        for task in (fresh, again):
            self.assertEqual(task.status, core.QUEUED)
            self.manager.cancel(task)
            self.assertEqual((task.status, task._settled.is_set(), self.shown[-1]), (core.CANCELED, True, core.CANCELED))
        self.assertEqual((self.manager._running, len(self.folders())), (1, 1))
        self.manager.cancel(busy)
        self.settle(busy)

    def test_closing_to_the_tray_does_not_wait(self):
        from app import gui
        window = MagicMock(_shutting_down=False, _really_quit=False)
        gui.MainWindow.closeEvent(window, MagicMock())
        window._save_tasks.assert_called_once_with(wait=False)
