"""Measure the macOS History page with disposable SQLite fixtures.

Usage inside the macOS VM:
  python -Bu perf-report/history_probe.py <data-dir> <count> <flag>

The data directory is required to be below /tmp.  The probe prints one JSON
object containing first-open, search, scroll, jank, and RSS measurements.
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import time
from pathlib import Path


def fail(message: str) -> None:
    raise SystemExit(message)


def prepare(data: Path, count: int) -> None:
    resolved = str(data.resolve())
    if not (resolved.startswith("/tmp/") or resolved.startswith("/private/tmp/")):
        fail("history probe data must be below /tmp")
    data.mkdir(parents=True, exist_ok=True)
    os.environ["APPDATA"] = str(data)
    os.environ.setdefault("HOME", "/tmp/ld-history-home")
    from app.history import History, VIDEO

    (data / "VideoDownloader").mkdir(parents=True, exist_ok=True)
    db = History(str(data / "VideoDownloader" / "history.db"))
    db.conn.executemany(
        "INSERT INTO parses (kind,pkey,title,platform,uploader,url,info,count,size,ts,section_id) "
        "VALUES (?,?,?,?,?,?,?,?,?,?,?)",
        ((VIDEO, f"fixture:{i}", f"History fixture {i:05d}", "YouTube", "Fixture", f"https://example.invalid/{i}",
          "", 0, 0, float(count - i), None) for i in range(count)),
    )
    db.conn.commit()
    db.conn.close()
    (data / "VideoDownloader" / "config.json").write_text(
        '{"tour_shown": true, "check_app_update": false, "check_core_update": false}\n',
        encoding="utf-8",
    )


def rss_kib() -> int:
    return int(subprocess.check_output(["ps", "-o", "rss=", "-p", str(os.getpid())]).strip())


def run(data: Path, count: int, flag: int) -> None:
    os.environ["APPDATA"] = str(data)
    os.environ["LD_BOUNDED_HISTORY"] = str(flag)
    from apple.macos import bootstrap, main_mac, mac_native
    mac_native._key = os.urandom(32)
    mac_native._keychain_api = object()
    bootstrap.install_gui_adapters()
    from PySide6.QtCore import QTimer, Qt
    from PySide6.QtWidgets import QListView, QScrollArea
    from app import gui

    started = time.perf_counter()
    original_show = gui.MainWindow.show

    def show(window):
        original_show(window)
        QTimer.singleShot(0, lambda: start_measurement(window))

    def start_measurement(window):
        # Offscreen Qt windows do not become exposed.  The event loop is ready
        # after show() returns, so starting here also exercises the headless
        # startup path instead of polling an impossible window state.
        window.hist_mode = "parses"
        window.hist_kind = gui.VIDEO
        window._go("history")
        open_start = time.perf_counter()
        deadline = open_start + 15
        QTimer.singleShot(20, lambda: wait_open(window, open_start, deadline))

    def wait_open(window, open_start, deadline):
        view = getattr(window, "hist_bounded_view", None)
        rows = len(getattr(getattr(window, "hist_bounded_model", None), "rows", [])) if view else len(getattr(window, "hist_rows", []))
        if rows == 0:
            if time.perf_counter() >= deadline:
                fail("history page produced no rows before timeout")
            QTimer.singleShot(20, lambda: wait_open(window, open_start, deadline))
            return
        open_ms = (time.perf_counter() - open_start) * 1000
        search_start = time.perf_counter()
        window.hist_search.setText("fixture 09999")
        QTimer.singleShot(250, lambda: finish_search(window, search_start, open_ms))

    def finish_search(window, search_start, open_ms):
        search_ms = (time.perf_counter() - search_start) * 1000
        window.hist_search.clear()
        QTimer.singleShot(250, lambda: measure_scroll(window, open_ms, search_ms))

    def measure_scroll(window, open_ms, search_ms):
        view = getattr(window, "hist_bounded_view", None)
        area = view or window.hist_scroll
        bar = area.verticalScrollBar()
        frames = []
        last = time.perf_counter()
        timer = QTimer(window)
        timer.setTimerType(Qt.TimerType.PreciseTimer)

        def tick():
            nonlocal last
            now = time.perf_counter()
            frames.append((now - last) * 1000)
            last = now
            bar.setValue(round(bar.maximum() * len(frames) / 120))
            area.viewport().repaint()
            if len(frames) == 120:
                timer.stop()
                out = {
                    "count": count, "flag": flag, "first_open_ms": round(open_ms, 2),
                    "search_ms": round(search_ms, 2), "scroll_fps": round(1000 * len(frames) / sum(frames), 2),
                    "frames_over_33ms": sum(v > 33.33 for v in frames), "worst_frame_ms": round(max(frames), 2),
                    "idle_rss_kib": rss_kib(), "rows_loaded": len(getattr(getattr(window, "hist_bounded_model", None), "rows", [])),
                }
                print(json.dumps(out, sort_keys=True), flush=True)
                QTimer.singleShot(100, lambda: quit_app(window))

        timer.timeout.connect(tick)
        timer.start(16)

    def quit_app(window):
        window._quit()

    gui.MainWindow.show = show
    main_mac.main()


if __name__ == "__main__":
    if len(sys.argv) != 4:
        fail("usage: history_probe.py DATA_DIR COUNT FLAG")
    folder, count_arg, flag_arg = Path(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3])
    if flag_arg not in (0, 1) or count_arg not in (1000, 10000):
        fail("count must be 1000 or 10000 and flag must be 0 or 1")
    prepare(folder, count_arg)
    run(folder, count_arg, flag_arg)
