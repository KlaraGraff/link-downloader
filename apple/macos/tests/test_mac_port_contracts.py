"""Contracts for the macOS port that upstream refactors can silently break (upstream v2.9 split gui.py).

- Every upstream module that shows APP_VERSION gets the Apple display version.
- Every upstream module that binds `reveal_in_explorer` by name gets the Finder reveal (upstream's version
  runs `explorer /select`, which raises FileNotFoundError on macOS).
- The merged quit flow: upstream `_shutdown()` does the shutdown work, and on macOS a system quit
  (Cmd+Q, Dock "Quit", logout) ends with `os._exit(0)` only after that work, while other quits leave the
  event loop with `QApplication.exit(0)`.
"""

from __future__ import annotations

import ast
import os
import pathlib
import sys
import tempfile
import unittest
from unittest import mock

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
if ROOT not in sys.path:
    sys.path.insert(0, ROOT)

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation  # noqa: E402

install_test_isolation(prefix="ld-mac-port-test-")
os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

from apple.macos import bootstrap  # noqa: E402

APP_DIR = pathlib.Path(ROOT) / "app"
# Modules that import APP_VERSION but must keep the upstream value: app_update compares against the
# upstream release feed through the adapter's `current=` argument; pan passes it to pan-engine; bilibili sends it
# to the site as its name, the same one as upstream.
_UPSTREAM_VERSION_OK = {"app.app_update", "app.pan", "app.bilibili"}


def _module_level_imports(name: str) -> dict[str, set[str]]:
    """{module: names imported at module level from the package} for every app/*.py importing `name`."""
    found: dict[str, set[str]] = {}
    for path in sorted(APP_DIR.rglob("*.py")):
        tree = ast.parse(path.read_text(encoding="utf-8"))
        for node in tree.body:
            if isinstance(node, ast.ImportFrom) and any(a.name == name for a in node.names):
                mod = "app." + ".".join(path.relative_to(APP_DIR).with_suffix("").parts)
                found.setdefault(mod.removesuffix(".__init__"), set()).add(node.module or "")
    return found


@unittest.skipUnless(sys.platform == "darwin", "macOS only")
class MacPortContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        bootstrap.install_gui_adapters()
        assert_runtime_isolated()

    def setUp(self):
        assert_runtime_isolated()

    def task_host(self):
        from types import MethodType
        from app import config, core, gui, task_store

        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.enterContext(mock.patch.object(task_store, 'PATH', os.path.join(directory.name, 'tasks.json')))
        host = self._window(system_quit=False)
        host.tray = mock.Mock()
        host._tasks_registered = False
        host.isActiveWindow.return_value = host.isVisible.return_value = False
        host._prev_status, host.task_views, host.task_lines = {}, {}, {}
        host.task_row, host.rows, host._stale_views = {}, {}, set()
        host.settings = config.Settings()
        host.settings.notify_done = True
        for name in ('_tray_message', '_restore_tasks', '_save_tasks', '_on_status_changed', '_on_task_updated'):
            setattr(host, name, MethodType(getattr(gui.MainWindow, name), host))
        self.enterContext(mock.patch.object(gui, 'TaskView', return_value=None))
        host._task_cards = gui.TaskCards(host, gui.TaskView, gui.shiboken6.isValid, defer=False)
        host.bridge = gui.Bridge()
        host.bridge.task_updated.connect(host._on_task_updated)
        host.manager = core.DownloadManager(lambda: host.settings, host.bridge.task_updated.emit, None)
        return host

    @staticmethod
    def download(status):
        from app import config, core

        url = 'https://example.invalid/clip.mp4'
        info = dict(id='1', title='clip', webpage_url=url, extractor_key='Generic', duration=10,
                    formats=[dict(format_id='v', ext='mp4', height=720, vcodec='avc1', acodec='none', url=url)])
        video = core.Parser._make(url, info, config.Settings())
        task = core.DownloadTask(video, video.options[0], config.DATA)
        task.status, task.error = status, 'offline'
        return task

    def test_inactive_restore_then_quit_keeps_failed_and_paused(self):
        from app import core, gui, task_store

        host = self.task_host()
        expected = [core.FAILED, core.PAUSED]
        self.assertEqual(task_store.save([self.download(s) for s in expected]), 2)
        try:
            host._restore_tasks()
        finally:
            with mock.patch.object(task_store, 'save', wraps=task_store.save) as save:
                self._run_shutdown(host, real_save=True)
                save.assert_called_once_with(host.manager.tasks)
            self.assertEqual([t.status for t in task_store.load()], expected)
        host.tray.showMessage.assert_called_once_with('下载失败', 'clip\noffline', gui.QSystemTrayIcon.Warning, 5000)
        host._check_all_done.assert_called_once_with()

    def test_inactive_live_failure_warns_and_checks_completion(self):
        from app import core, gui

        host = self.task_host()
        task = self.download(core.RUNNING)
        host.manager.restore(task)
        task.status = core.FAILED
        host.manager.on_update(task)
        host.tray.showMessage.assert_called_once_with('下载失败', 'clip\noffline', gui.QSystemTrayIcon.Warning, 5000)
        host._check_all_done.assert_called_once_with()

    def test_quit_before_restore_preserves_unread_queue(self):
        from app import core, task_store

        host = self.task_host()
        host._system_quit = True
        self.assertEqual(task_store.save([self.download(core.PAUSED) for _ in range(2)]), 2)
        with mock.patch.object(task_store, 'save_async') as deferred:
            host._save_tasks(wait=False)
            self._run_shutdown(host, real_save=True)
            self.assertEqual(len(task_store.load()), 2)
            deferred.assert_not_called()

    def test_partial_registration_does_not_enable_saves(self):
        from app import core, task_store

        host = self.task_host()
        task_store.save([self.download(core.PAUSED) for _ in range(2)])
        task = self.download(core.PAUSED)
        with mock.patch.object(task_store, 'load', return_value=[task, task]), self.assertRaises(ValueError):
            host._restore_tasks()
        host._save_tasks()
        self.assertEqual(len(task_store.load()), 2)

    def test_empty_restore_enables_saving_and_clearing(self):
        from app import core, task_store

        host = self.task_host()
        host._restore_tasks()
        task = self.download(core.PAUSED)
        host.manager.restore(task)
        host._save_tasks()
        self.assertEqual(len(task_store.load()), 1)
        host.manager.remove(task)
        host._save_tasks()
        self.assertEqual(task_store.load(), [])

    def test_live_mount_error_still_saves_warns_and_checks(self):
        from app import core, gui, task_store

        host = self.task_host()
        host._restore_tasks()
        task = self.download(core.RUNNING)
        task.video.info['thumbnails'] = [None]
        gui.TaskView.side_effect = AttributeError('invalid thumbnail')
        with mock.patch.object(sys, 'excepthook'):
            host.manager.restore(task)
            task.status = core.FAILED
            host.manager.on_update(task)
        self.assertEqual(host._tasks_save_timer.start.call_count, 2)
        host.tray.showMessage.assert_called_once()
        host._check_all_done.assert_called_once_with()
        host._save_tasks()
        self.assertEqual([t.status for t in task_store.load()], [core.FAILED])

    def test_reentrant_resume_does_not_repeat_live_warning(self):
        from app import core, gui, task_store

        host = self.task_host()
        task_store.save([self.download(core.FAILED), self.download(core.PAUSED)])
        host._pan_counts.return_value = {'paused': 0}
        host.manager._schedule = mock.Mock()

        def resume_during_warning(*args):
            if host.tray.showMessage.call_count == 1:
                gui.MainWindow._resume_all(host)
                later = host.manager.tasks[1]
                later.status, later.error = core.FAILED, 'live failure'
                host.manager.on_update(later)

        host.tray.showMessage.side_effect = resume_during_warning
        host._restore_tasks()
        host._save_tasks()
        self.assertEqual([c.args[1] for c in host.tray.showMessage.call_args_list],
                         ['clip\noffline', 'clip\nlive failure'])

    def test_restore_survives_ui_errors_and_reentrant_save(self):
        from app import core, task_store

        host = self.task_host()
        expected = [core.FAILED, core.PAUSED]
        self.assertEqual(task_store.save([self.download(s) for s in expected]), 2)
        snapshots = []

        def broken_view(task):
            host._save_tasks()
            snapshots.append([t.status for t in task_store.load()])
            raise RuntimeError('view failed')

        host.manager.on_update = broken_view
        host.tray.showMessage.side_effect = RuntimeError('tray failed')
        with self.assertLogs('app.task_events', level='WARNING'):
            host._restore_tasks()
        self.assertEqual(snapshots, [expected, expected])
        host._check_all_done.assert_called_once_with()
        host.tray.showMessage.assert_called_once()
        host._save_tasks()
        self.assertEqual([t.status for t in task_store.load()], expected)

    def test_every_module_showing_app_version_gets_display_version(self):
        import importlib

        from apple.macos.version import DISPLAY_VERSION

        users = set(_module_level_imports("APP_VERSION")) - {"app"} - _UPSTREAM_VERSION_OK
        self.assertIn("app.update_mixin", users)          # upstream v2.9 moved the update prompts here
        for mod in sorted(users):
            with self.subTest(module=mod):
                self.assertEqual(importlib.import_module(mod).APP_VERSION, DISPLAY_VERSION)

    def test_every_module_binding_reveal_in_explorer_uses_finder(self):
        import importlib

        from apple.macos.adapters.pan_ui import mac_reveal

        binders = set(_module_level_imports("reveal_in_explorer")) | {"app.ui_kit"}
        self.assertIn("app.gui", binders)                 # history and task pages call the window's reveal()
        self.assertEqual(binders, set(bootstrap.REVEAL_MODULES))
        for mod in sorted(binders):
            with self.subTest(module=mod):
                self.assertIs(importlib.import_module(mod).reveal_in_explorer, mac_reveal)

    def test_reveal_from_history_selects_file_in_finder(self):
        import tempfile

        from app import gui, ui_kit
        from apple.macos.adapters import pan_ui as pan_ui_adapter

        with tempfile.NamedTemporaryFile(suffix=".mp4", dir=os.environ["HOME"]) as fh, \
                mock.patch.object(pan_ui_adapter, "select_file") as select_file, \
                mock.patch.object(ui_kit.subprocess, "Popen") as popen:
            gui.reveal_in_explorer(fh.name)
            select_file.assert_called_once_with(fh.name)
            popen.assert_not_called()

    # ----------------------------------------------------------------------------------- quit flow
    def _window(self, system_quit):
        win = mock.MagicMock()
        win._shutting_down = False
        win._guard_exit = True
        win._restart_pending = False
        win._system_quit = system_quit
        win.tray = None
        win.cloud = None
        win.library_covers = None
        win.saveGeometry.return_value.toBase64.return_value = b"geom"
        return win

    def _run_shutdown(self, win, timer=None, *, real_save=False):
        from app import gui

        timer = timer or mock.MagicMock()
        order = []
        if not real_save:
            win._save_tasks.side_effect = lambda: order.append("save_tasks")
        win._save_settings.side_effect = lambda: order.append("save_settings")
        win.pan.stop.side_effect = lambda: order.append("pan_stop")
        qapp = mock.MagicMock()
        browser_mods = {n: mock.MagicMock() for n in ("app.browser", "app.webpage")}
        with mock.patch.object(gui.os, "_exit", side_effect=lambda code: order.append(("os._exit", code))), \
                mock.patch.object(gui.logging, "shutdown"), \
                mock.patch.object(gui.QApplication, "instance", return_value=qapp), \
                mock.patch.object(gui.threading, "Timer", timer), \
                mock.patch.dict(sys.modules, browser_mods):
            gui.MainWindow._shutdown(win)
        return order, qapp

    def test_system_quit_exits_process_after_shutdown_work(self):
        from app import gui

        self.assertTrue(gui.MAC)
        win = self._window(system_quit=True)
        order, qapp = self._run_shutdown(win)
        self.assertEqual(order[-1], ("os._exit", 0))
        self.assertIn("save_tasks", order)
        self.assertIn("save_settings", order)
        self.assertIn("pan_stop", order)
        win.manager.pause_for_exit.assert_called_once()
        qapp.quit.assert_not_called()          # quit() hands control to Cocoa's exit() mid-finalisation

    def test_menu_quit_leaves_event_loop_without_cocoa_exit(self):
        win = self._window(system_quit=False)
        order, qapp = self._run_shutdown(win)
        self.assertNotIn(("os._exit", 0), order)
        qapp.exit.assert_called_once_with(0)
        qapp.quit.assert_not_called()

    def test_shutdown_arms_exit_deadline_first(self):
        # Without a deadline a menu quit can hang in Python finalisation on a running worker thread, and a
        # system quit whose shutdown work raised could never end the process.
        from app import gui

        for system_quit in (True, False):
            with self.subTest(system_quit=system_quit):
                timer = mock.MagicMock()
                win = self._window(system_quit)
                win.saveGeometry.side_effect = lambda: self.assertTrue(timer.return_value.start.called) or mock.DEFAULT
                win.saveGeometry.return_value.toBase64.return_value = b"geom"
                self._run_shutdown(win, timer)
                timer.assert_called_once_with(9, mock.ANY, args=(0,))          # os._exit (patched in _run_shutdown)
                self.assertTrue(timer.return_value.daemon)
                timer.return_value.start.assert_called_once()
        with mock.patch.object(gui.threading, "Timer") as timer:
            gui._arm_exit_timeout()
        timer.assert_called_once_with(9, os._exit, args=(0,))

    def test_quit_after_failed_shutdown_ends_process(self):
        # _shutdown() raised during a system quit: close() returned with _shutting_down set. The next
        # Cmd+Q / logout must end the process instead of being cancelled again.
        from PySide6.QtCore import QEvent
        from PySide6.QtWidgets import QApplication

        from app import gui

        app = QApplication.instance() or QApplication([])
        win = mock.MagicMock()
        win._shutting_down = True
        flt = gui._QuitFilter.__new__(gui._QuitFilter)
        flt.win = win
        with mock.patch.object(gui.os, "_exit", side_effect=SystemExit) as exit_:
            with self.assertRaises(SystemExit):
                flt.eventFilter(app, QEvent(QEvent.Quit))
        exit_.assert_called_once_with(0)
        win.close.assert_not_called()

    def test_shutdown_runs_once(self):
        win = self._window(system_quit=True)
        win._shutting_down = True
        order, _qapp = self._run_shutdown(win)
        self.assertEqual(order, [])

    def test_quit_event_closes_window_as_system_quit(self):
        from PySide6.QtCore import QEvent
        from PySide6.QtWidgets import QApplication

        from app import gui

        app = QApplication.instance() or QApplication([])

        class _Win(gui.QObject):
            def __init__(self):
                super().__init__()
                self._really_quit = self._system_quit = False
                self.seen = []

            def close(self):
                self.seen.append((self._really_quit, self._system_quit))

        win = _Win()
        flt = gui._QuitFilter(win)
        ev = QEvent(QEvent.Quit)
        # Returned from close(): the user cancelled the "tasks still running" prompt -> tell the system not to quit.
        self.assertTrue(flt.eventFilter(app, ev))
        self.assertEqual(win.seen, [(True, True)])
        self.assertFalse(win._system_quit)
        self.assertFalse(ev.isAccepted())
        self.assertFalse(flt.eventFilter(app, QEvent(QEvent.Close)))

    def test_run_installs_quit_filter_with_upstream_shutdown_hooks(self):
        import inspect

        from app import gui

        src = inspect.getsource(gui.run)
        for needle in ("_QuitFilter(win)", "installEventFilter", "win._guard_exit = True",
                       "commitDataRequest.connect", "aboutToQuit.connect(win._shutdown)"):
            self.assertIn(needle, src)
        self.assertLess(src.index("installEventFilter"), src.index("win.show()"))


if __name__ == "__main__":
    unittest.main(verbosity=2)
