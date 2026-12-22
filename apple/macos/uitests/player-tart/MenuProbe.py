"""Disposable Tart guest only. Exercise real Qt menus without launching external viewers."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
from unittest.mock import patch


def require_guest():
    def value(key):
        return subprocess.check_output(["/usr/sbin/sysctl", "-n", key], text=True).strip()

    if (sys.platform != "darwin" or not value("hw.model").startswith("VirtualMac")
            or value("kern.hv_vmm_present") != "1" or not __debug__):
        raise SystemExit("Needs a disposable virtual Mac and assertions")


def probe(root):
    os.environ["APPDATA"] = str(root)
    directory = root / "VideoDownloader"
    directory.mkdir()
    (directory / "config.json").write_text(json.dumps({
        "tour_shown": True, "download_dir": str(root), "library_view": "list", "tray_hint_shown": True,
    }))
    from apple.macos import bootstrap, player_client
    from apple.macos.adapters import player

    bootstrap.install_gui_adapters()
    from PySide6.QtCore import QEventLoop, QPoint, Qt, QTimer
    from PySide6.QtTest import QTest
    from app import core, gui, library_ui

    app = gui.setup_app(["MenuProbe"])
    app.setQuitOnLastWindowClosed(False)
    # A tree without ffmpeg/ would open a modal warning at startup; the menu checks need no ffmpeg.
    with patch.object(gui, "ffmpeg_dir", lambda: str(root)):
        win = gui.MainWindow(None)
    win.show()

    def pump(ms=200):
        loop = QEventLoop()
        QTimer.singleShot(ms, loop.quit)
        loop.exec()

    pump(700)
    enabled = os.getenv("LD_MAC_PLAYER") != "0"
    source = Path("/private/tmp/link-player-fixture/A.v2 中文 (2).mp4")

    def movie(name):
        return str(shutil.copyfile(source, root / f"{name}.mp4"))

    video = core.ParsedVideo("https://example.invalid/test", {}, "Fixture", "YouTube", 29, "", [])
    option = core.QualityOption("540p", "540p", "best", "video")
    record = dict(id=1, kind="video", url=video.url, title=video.title, platform=video.platform,
                  quality="540p", size=100, ts=time.time(), filepath=movie("history"), exists=True)
    point = QPoint(10, 10)
    opened = []
    captured = []

    def menu(show, original=None, trigger=None):
        labels = []

        def inspect():
            popup = app.activePopupWidget()
            if popup:
                popup.close()
                actions = popup.actions()
                labels.extend(action.text() for action in actions)
                if trigger in labels:
                    actions[labels.index(trigger)].trigger()

        QTimer.singleShot(100, inspect)
        show()
        assert labels and labels.count("播放") == int(enabled and bool(original)), labels
        if original:
            assert labels[:1 + enabled] == (["播放"] if enabled else []) + [original], labels

    def check(show, original, expected):
        before = len(captured)
        menu(show, original, "播放" if enabled else original)
        if enabled:
            assert len(captured) == before + 1 and captured[-1].filepath == expected
        else:
            assert opened.pop() == expected

    with patch.object(os, "startfile", opened.append), patch.object(
        player, "_play", lambda window, snapshot: captured.append(snapshot)
    ):
        win._go("tasks")
        for index in range(36):
            task = core.DownloadTask(video, option, str(root))
            task.status, task.filepath = core.DONE, movie(f"task-{index}")
            win.manager.register_restored(task, win._prev_status)
            win._task_cards.ensure(task)
        pump()
        viewport = win._task_cards.viewport
        assert bool(viewport) == (os.getenv("LD_DEFER_TASK_CARDS") != "0")  # on by default on macOS
        if viewport:
            viewport.bar.setValue(viewport.bar.maximum())
            pump(400)
            assert task.id not in win.task_views
            viewport.bar.setValue(0)
            pump(400)
        task_path = task.filepath
        check(lambda: win.task_views[task.id].customContextMenuRequested.emit(point), "打开文件", task_path)
        win._task_primary(task)
        assert opened.pop() == task_path
        task.status = core.EXISTS
        compact = gui.TaskView(win, task, compact=True)
        compact_path = movie("compact")
        compact.task.filepath = compact_path
        check(lambda: compact.customContextMenuRequested.emit(point), "打开文件", compact_path)
        row = gui.HistoryRow(win, record)
        record_path = record["filepath"]
        check(lambda: row.customContextMenuRequested.emit(point), "打开", record_path)
        check(lambda: row.ops.layout().itemAt(4).widget().click(), "打开", record_path)
        card_record = dict(record, filepath=movie("cover"))
        card = library_ui.VideoCard(win, library_ui.LibraryCovers(win.thumbs, win), card_record, {}, [])
        card_path = card_record["filepath"]
        check(lambda: card.customContextMenuRequested.emit(point), "打开", card_path)
        check(card.more.click, "打开", card_path)
        menu(lambda: win._item_menu(dict(record, kind="pan"), point))
        menu(lambda: win._item_menu(dict(record, filepath=str(root / "absent.mp4")), point))
        for kind in ("video", "pan"):
            menu(lambda: win._parse_menu(dict(record, kind=kind), point))
        if win.hist_bounded_view is not None:  # on by default on macOS
            win._show_downloads()
            pump(600)
            view = win.hist_bounded_view
            model = win.hist_bounded_model
            model.set_rows([dict(record, id=i, filepath=movie(f"bounded-{i}")) for i in range(2, 102)])
            bounded_path = movie("appended")
            model.append_rows([dict(record, filepath=bounded_path)])
            last = model.index(100, 0)
            view.scrollTo(last)
            check(lambda: win._bounded_history_menu(view.visualRect(last).center()), "打开", bounded_path)
            assert view.currentIndex() == last
            # A real double-click: the app opens a row only if the press landed on it.
            centre = view.visualRect(last).center()
            QTest.mouseClick(view.viewport(), Qt.MouseButton.LeftButton, pos=centre)
            QTest.mouseDClick(view.viewport(), Qt.MouseButton.LeftButton, pos=centre)
            assert opened == [bounded_path], opened
            opened.clear()
    if enabled:
        messages = []
        with patch.object(player_client, "_executable", lambda: root / "absent"), patch.object(
            win, "notify", lambda text, level: messages.append(text)
        ):
            menu(lambda: win._item_menu(record, point), "打开", "播放")
            pump(1200)
            assert "播放器不可用，请在任务列表中选择「打开文件」，或在历史记录中选择「打开」" in messages, messages
            win._stop_player()
    else:
        assert not hasattr(win, "_player_client")
    win._quit()
    print("PASS", enabled, bool(viewport), os.getenv("LD_BOUNDED_HISTORY"), len(captured), flush=True)


if __name__ == "__main__":
    require_guest()
    with tempfile.TemporaryDirectory() as folder:
        probe(Path(folder))
