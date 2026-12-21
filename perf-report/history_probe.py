"""Measure the macOS History page with disposable SQLite fixtures.

Usage from the repository root in a macOS VM:
  PYTHONPATH=. QT_QPA_PLATFORM=offscreen python -Bu perf-report/history_probe.py --compare
Single sample:
  PYTHONPATH=. QT_QPA_PLATFORM=offscreen python -Bu perf-report/history_probe.py <data-dir> <count> <flag>

Use a fresh directory below /tmp. Comparison prints JSON lines for five
alternating pairs of fresh processes, then median/min/max by flag.
"""
from __future__ import annotations

import faulthandler
import json
import os
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path


def fail(message: str) -> None:
    raise SystemExit(message)


def prepare(data: Path, count: int) -> None:
    resolved = str(data.resolve())
    if not (resolved.startswith("/tmp/") or resolved.startswith("/private/tmp/")):
        fail("history probe data must be below /tmp")
    data.mkdir(parents=True, exist_ok=True)
    if any(data.iterdir()):
        fail("use an empty history probe directory")
    os.environ["APPDATA"] = str(data)
    os.environ["HOME"] = str(data)
    from app.config import DATA
    if Path(DATA).resolve() != data.resolve() / "VideoDownloader":
        fail("unexpected application data directory")
    print(f"Verified DATA={DATA}", file=sys.stderr)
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
    # The offscreen Qt backend has no NSWindow.  Calling the production title
    # visibility bridge from MainWindow.showEvent would dereference an invalid
    # native handle, so keep this headless probe away from AppKit only.
    if os.environ.get("QT_QPA_PLATFORM") == "offscreen":
        mac_native.hide_title = lambda _window: None
    bootstrap.install_gui_adapters()
    from PySide6.QtCore import QTimer, Qt
    from app import gui

    started = time.perf_counter()
    original_show = gui.MainWindow.show

    def show(window):
        original_show(window)
        QTimer.singleShot(0, lambda: start_measurement(window))

    def rows(window):
        model = window.hist_bounded_model
        return model.rows if model is not None else [row.rec for row in window.hist_rows]

    def when_ready(window, expected, callback):
        records = rows(window)
        if window.hist_scope != window._history_scope() or not records or records[0]["pkey"] != expected:
            QTimer.singleShot(5, lambda: when_ready(window, expected, callback))
            return
        area = window.hist_bounded_view or window.hist_scroll
        area.viewport().repaint()
        callback()

    def check_page(window):
        if [row["pkey"] for row in rows(window)] != [f"fixture:{i}" for i in range(150)]:
            fail("expected the same first 150 records in both views")

    def start_measurement(window):
        if (window.hist_bounded_view is not None) != bool(flag):
            fail("unexpected History view")
        # Keep both views on their first page. The legacy Show more button
        # stays untouched and the bounded view must not prefetch on scroll.
        if flag:
            bar = window.hist_bounded_view.verticalScrollBar()
            bar.valueChanged.disconnect(window._bounded_history_scrolled)
        window.hist_mode = "parses"
        window.hist_kind = gui.VIDEO
        open_start = time.perf_counter()
        startup_ms = (open_start - started) * 1000
        window._go("history")

        def search():
            open_ms = (time.perf_counter() - open_start) * 1000
            check_page(window)
            search_start = time.perf_counter()
            window.hist_search.setText(f"fixture {count - 1:05d}")

            def clear():
                search_ms = (time.perf_counter() - search_start) * 1000
                if len(rows(window)) != 1:
                    fail("expected one search match")
                window.hist_search.clear()
                # Let Qt finish layout after the search result is replaced.
                def restored():
                    QTimer.singleShot(0, lambda: measure_scroll(window, open_ms, search_ms, startup_ms))

                when_ready(window, "fixture:0", restored)

            when_ready(window, f"fixture:{count - 1}", clear)

        when_ready(window, "fixture:0", search)

    def measure_scroll(window, open_ms, search_ms, startup_ms):
        check_page(window)
        idle_rss = rss_kib()
        view = getattr(window, "hist_bounded_view", None)
        area = view or window.hist_scroll
        bar = area.verticalScrollBar()
        if bar.maximum() <= 0:
            fail("History viewport is not scrollable")
        frames = []
        timer = QTimer(window)
        timer.setTimerType(Qt.TimerType.PreciseTimer)

        def advance():
            bar.setValue(round(bar.maximum() * (len(frames) + 1) / 120))
            area.viewport().repaint()

        def tick():
            nonlocal last
            now = time.perf_counter()
            frames.append((now - last) * 1000)
            last = now
            if len(frames) == 120:
                timer.stop()
                check_page(window)
                if bar.value() != bar.maximum():
                    fail("scroll did not reach the bottom of the page")
                out = {
                    "count": count, "flag": flag, "first_open_ms": round(open_ms, 2),
                    "startup_ms": round(startup_ms, 2),
                    "search_ms": round(search_ms, 2), "scroll_fps": round(1000 * len(frames) / sum(frames), 2),
                    "frames_over_33ms": sum(v > 33.33 for v in frames), "worst_frame_ms": round(max(frames), 2),
                    "idle_rss_kib": idle_rss, "rows_loaded": len(rows(window)),
                }
                print(json.dumps(out, sort_keys=True), flush=True)
                QTimer.singleShot(100, lambda: quit_app(window))
                return
            advance()

        timer.timeout.connect(tick)
        last = time.perf_counter()
        timer.start(16)
        advance()

    def quit_app(window):
        window._quit()

    gui.MainWindow.show = show
    main_mac.main()


def compare() -> None:
    samples = {0: [], 1: []}
    for pair in range(5):
        for flag in ((0, 1) if pair % 2 == 0 else (1, 0)):
            with tempfile.TemporaryDirectory(dir="/tmp") as folder:
                output = subprocess.check_output(
                    [sys.executable, "-Bu", __file__, folder, "10000", str(flag)],
                    text=True, timeout=60,
                )
            sample = json.loads(output)
            print(json.dumps(sample), flush=True)
            samples[flag].append(sample)
    for flag, runs in samples.items():
        summary = {}
        for key in runs[0].keys() - {"count", "flag"}:
            values = [run[key] for run in runs]
            summary[key] = dict(median=statistics.median(values), min=min(values), max=max(values))
        print(json.dumps({"flag": flag, "summary": summary}, sort_keys=True))


if __name__ == "__main__":
    from apple.macos.bootstrap import is_virtual_mac

    if not is_virtual_mac() or os.environ.get("QT_QPA_PLATFORM") != "offscreen":
        fail("run in a macOS VM with QT_QPA_PLATFORM=offscreen")
    if sys.argv[1:] == ["--compare"]:
        compare()
        sys.exit(0)
    if len(sys.argv) != 4:
        fail("usage: history_probe.py DATA_DIR COUNT FLAG")
    folder, count_arg, flag_arg = Path(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3])
    if flag_arg not in (0, 1) or count_arg not in (1000, 10000):
        fail("count must be 1000 or 10000 and flag must be 0 or 1")
    prepare(folder, count_arg)
    faulthandler.dump_traceback_later(45, exit=True)
    run(folder, count_arg, flag_arg)
