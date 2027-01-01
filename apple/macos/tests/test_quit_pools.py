"""Work handed to a background pool after quit is dropped instead of raising, and finished downloads reach the history.

A timer or queued signal that was already pending when the window quit still runs, and
`ThreadPoolExecutor.submit` raises after `shutdown()`. Offline; no real app data.
"""
import os
import unittest
from concurrent.futures import ThreadPoolExecutor
from types import SimpleNamespace
from unittest import mock

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation

install_test_isolation()
os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
from app import core, gui

assert_runtime_isolated()


class QuitPoolsTest(unittest.TestCase):
    def test_late_work_is_dropped_by_every_pool_shutdown_closes(self):
        pools = [ThreadPoolExecutor(1) for _ in range(6)]
        for pool in pools:
            self.addCleanup(pool.shutdown)
        win = mock.MagicMock()
        win._shutting_down = win._guard_exit = win._restart_pending = win._system_quit = False
        win.tray = win.cloud = None
        win.saveGeometry.return_value.toBase64.return_value = b""
        (win.parser.pool, win.parser.slow, win._io, win.thumbs.pool,
         win.gallery_images.pool, win.library_covers.pool) = pools

        with mock.patch.object(gui.QApplication, "instance"):
            gui.MainWindow._shutdown(win)

        ran = []
        for pool in pools:
            pool.submit(ran.append, 1)
        # The path the sidebar timer takes.
        gui.MainWindow._bg(win, lambda: ran.append(1))
        for pool in pools:
            pool.shutdown()
        self.assertEqual(ran, [])
        win._save_tasks.assert_called_once_with()
        win._save_settings.assert_called_once_with()

    def test_downloads_that_finish_during_quit_reach_the_history(self):
        def task(status, **more):
            return SimpleNamespace(status=status, filepath="/x/a.mp4", **more)
        late, broken = task(core.RUNNING, recorded=60), task(core.EXISTS)       # recorded: seconds of a live stream
        tasks = [broken, late, task(core.DONE, in_history=True), task(core.PAUSED), SimpleNamespace(status=core.DONE, filepath="")]
        win = mock.MagicMock()
        win._shutting_down = win._guard_exit = win._restart_pending = win._system_quit = False
        win.tray = win.cloud = None
        win.saveGeometry.return_value.toBase64.return_value = b""
        win.manager.tasks = tasks
        win._save_tasks.side_effect = lambda: setattr(late, "status", core.DONE)       # it waits for the download threads
        added = []

        def add(t):
            if t is broken:
                raise OSError("disk")
            added.append(t)
        win.history.add = add
        with mock.patch.object(gui.QApplication, "instance"):
            gui.MainWindow._shutdown(win)
        self.assertEqual(added, [late])
        self.assertEqual((late.in_history, late.recorded), (True, 60))


if __name__ == "__main__":
    unittest.main(verbosity=2)
