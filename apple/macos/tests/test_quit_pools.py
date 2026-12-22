"""Work handed to a background pool after quit is dropped instead of raising.

A timer or queued signal that was already pending when the window quit still runs, and
`ThreadPoolExecutor.submit` raises after `shutdown()`. Offline; no real app data.
"""
import os
import unittest
from concurrent.futures import ThreadPoolExecutor
from unittest import mock

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation

install_test_isolation()
os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
from app import gui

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


if __name__ == "__main__":
    unittest.main(verbosity=2)
