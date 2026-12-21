"""Exercise the actual shared menu builders without creating a Qt application."""

import itertools
import os
from pathlib import Path
import queue
import sys
import tempfile
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation

ROOT = install_test_isolation(prefix="ld-player-actions-")

from apple.macos import player_client, player_target  # noqa: E402
from apple.macos.adapters import player  # noqa: E402
from app import gui, history_bounded, task_cards  # noqa: E402

assert_runtime_isolated()


class Menu:
    def __init__(self):
        self.items = []

    def addAction(self, icon, name, callback):
        action = SimpleNamespace(name=name, trigger=callback, setEnabled=Mock())
        self.items.append(action)
        return action

    def addMenu(self, icon, name):
        self.addAction(icon, name, None)
        return Menu()

    def addSeparator(self):
        self.addAction(None, "-", None)

    def exec(self, pos):
        pass

    def names(self):
        return [item.name for item in self.items]


class Window:
    _task_menu = gui.MainWindow._task_menu
    _item_menu = gui.MainWindow._item_menu
    cloud = history = None

    def __init__(self):
        self.bridge = Mock()
        self._open_file = Mock()
        self.cloud_task_menu = Mock()
        self.cloud_record_menu = Mock()
        self.notify = Mock()
        self._quit = Mock()


class PlayerActionsTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch.dict(os.environ))
        self.enterContext(patch.object(sys, "platform", "darwin"))
        self.enterContext(patch.object(gui.icons, "icon"))
        self.open = self.enterContext(patch.object(os, "startfile", create=True))
        self.real_client = player_client.PlayerClient
        self.factory = self.enterContext(patch.object(player_client, "PlayerClient"))
        self.client = self.factory.return_value
        os.environ.pop("LD_MAC_PLAYER", None)
        folder = self.enterContext(tempfile.TemporaryDirectory(dir=ROOT))
        path = Path(folder) / "sample.mp4"
        path.write_bytes(b"sample")
        self.path = str(path)
        self.task = SimpleNamespace(status="done", filepath=self.path, error_raw="", burned_path="",
                                    option=SimpleNamespace(kind="video", convert=""), danmaku_xml="sidecar")
        self.history = dict(kind="video", filepath=self.path, count=0, quality="高清", url="")

    def window(self):
        class TestWindow(Window):
            pass

        player.install(TestWindow)
        player.install(TestWindow)
        return TestWindow()

    def menus(self, window):
        task, history = Menu(), Menu()
        with patch.object(gui.ui, "popup_menu", side_effect=[task, history]):
            window._task_menu(self.task, None)
            window._item_menu(self.history, None)
        return task, history

    def test_shared_menus_preserve_external_open_and_use_one_lazy_client(self):
        original = self.menus(Window())
        for deferred, bounded in itertools.product((False, True), repeat=2):
            with self.subTest(deferred=deferred, bounded=bounded):
                for key, value in (("LD_DEFER_TASK_CARDS", deferred), ("LD_BOUNDED_HISTORY", bounded)):
                    os.environ.pop(key, None)
                    if value:
                        os.environ[key] = "1"
                self.assertEqual(task_cards.defer_hidden(True), deferred)
                self.assertEqual(history_bounded.enabled(), bounded)
                self.factory.reset_mock()
                window = self.window()
                menus = self.menus(window)
                self.factory.assert_not_called()
                for menu, prior in zip(menus, original):
                    self.assertEqual(menu.names(), ["播放", *prior.names()])
                    menu.items[1].trigger()
                    menu.items[0].trigger()
                window._open_file.assert_called_once_with(self.task)
                self.open.assert_called_with(self.path)
                self.factory.assert_called_once_with(window.bridge.ui_call.emit, self.factory.call_args.args[1])
                self.assertEqual(self.client.play.call_count, 2)
                window._stop_player()
                window._stop_player()
                self.client.stop.assert_called_once_with()

    def test_default_zero_and_non_mac_gate_player_hooks(self):
        original = self.menus(Window())
        cases = (("darwin", None, True), ("darwin", "0", False), ("darwin", "1", True), ("darwin", "yes", True),
                 ("linux", None, False), ("linux", "1", False))
        for platform, flag, enabled in cases:
            with self.subTest(platform=platform, flag=flag), patch.object(sys, "platform", platform):
                os.environ.pop("LD_MAC_PLAYER", None)
                if flag:
                    os.environ["LD_MAC_PLAYER"] = flag
                with patch.object(player_target, "candidate") as candidate:
                    window = self.window()
                    self.assertEqual(hasattr(window, "_add_play_action"), enabled)
                    self.assertEqual(hasattr(window, "_stop_player"), enabled)
                    expected = [["播放", *menu.names()] for menu in original] if enabled else [m.names() for m in original]
                    self.assertEqual([m.names() for m in self.menus(window)], expected)
                    if enabled:
                        self.assertEqual(candidate.call_count, 2)
                    else:
                        candidate.assert_not_called()
        self.factory.assert_not_called()

    def test_snapshot_survives_record_reuse(self):
        self.task.status = "exists"
        self.task.burned_path = "burned.mp4"
        self.history["quality"] = "高清 弹幕版"
        menus = self.menus(self.window())
        self.task.option.kind = "audio"
        self.task.filepath = ""
        self.history.clear()
        for menu in menus:
            menu.items[0].trigger()
        task, history = (call.args[0] for call in self.client.play.call_args_list)
        self.assertEqual(player_target.candidate(task), (self.path, False))
        self.assertEqual((task.burned_path, task.danmaku_xml), ("burned.mp4", "sidecar"))
        self.assertEqual(player_target.candidate(history), (self.path, True))

    def test_ineligible_and_missing_history(self):
        for field, value in (("kind", "pan"), ("count", 2), ("missing", True)):
            with patch.dict(self.history, {field: value}):
                self.assertNotIn("播放", self.menus(self.window())[1].names())
        self.task.option.convert = "gif"
        Path(self.path).unlink()
        task, history = self.menus(self.window())
        for menu in task, history:
            self.assertNotIn("播放", menu.names())
        history.items[0].setEnabled.assert_called_once_with(False)
        self.factory.assert_not_called()

    def test_deleted_after_menu_lookup_runs_off_main_thread(self):
        window = self.window()
        callbacks = queue.Queue()
        self.factory.side_effect = self.real_client
        window.bridge.ui_call.emit = callbacks.put
        threads = []
        resolve = player_target.resolve

        def lookup(snapshot):
            threads.append(threading.current_thread())
            return resolve(snapshot)

        with patch.object(player_target, "resolve", lookup):
            menu = self.menus(window)[1]
            self.assertEqual(threads, [])
            Path(self.path).unlink()
            menu.items[0].trigger()
            callbacks.get(timeout=3)()
            window._stop_player()
        self.assertEqual(len(threads), 1)
        self.assertIsNot(threads[0], threading.main_thread())
        window.notify.assert_called_once()
        self.open.assert_not_called()

    def test_unavailable_player_names_both_open_actions(self):
        window = self.window()
        task, history = self.menus(window)
        history.items[0].trigger()
        status = self.factory.call_args.args[1]
        status("unavailable")
        message = window.notify.call_args.args[0]
        self.assertIn(f"任务列表中选择「{task.items[1].name}」", message)
        self.assertIn(f"历史记录中选择「{history.items[1].name}」", message)

    def test_status_routes_quit_and_errors_without_external_launch(self):
        window = self.window()
        self.menus(window)[0].items[0].trigger()
        status = self.factory.call_args.args[1]
        status("playing")
        window.notify.assert_not_called()
        status("requestQuit")
        window._quit.assert_called_once_with()
        for error in ("unavailable", "unplayable", "invalidRequest", "noMovie", "playbackFailed"):
            status(error)
            self.assertIn("打开文件", window.notify.call_args.args[0])
        self.open.assert_not_called()
