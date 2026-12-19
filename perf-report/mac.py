"""Run only inside a headless Tart guest. See mac.sh for staging."""
import os
import sys
import subprocess
import tempfile
import time
from pathlib import Path
from fixtures import isolate, seed

if not Path("/Volumes/My Shared Files/ldperf/perf-report/mac.py").is_file():
    sys.exit("Requires the Tart fixture mount")
clock = time.monotonic
script = str(Path(__file__).resolve())
if len(sys.argv) == 1:
    for n in (0, 0, 0, 0, 1000, 10000):
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="ld-perf-") as folder:
            args = [sys.executable, "-u", "-B", script, folder, str(n)]
            subprocess.run(args + ["seed"], check=True)
            start = clock()
            result = subprocess.run(args + [str(start)], timeout=180, check=True)
            end = clock()
            stamp = float((Path(folder) / "quit").read_text())
            print("quit_to_exit_ms", round((end-stamp)*1000, 2), flush=True)
    sys.exit()

root = isolate(sys.argv[1])
n = int(sys.argv[2])
if sys.argv[3] == "seed":
    from app import config, task_store
    db, tasks = seed(n)
    config.Settings(tour_shown=True, check_app_update=False, check_core_update=False).save()
    if tasks:
        assert task_store.save(tasks) == n
    sys.exit()

start = float(sys.argv[3])
from apple.macos import main_mac, bootstrap, mac_native
mac_native._key = os.urandom(32)
mac_native._keychain_api = object()  # fail closed even if a code path invalidates the in-memory key
install = bootstrap.install_gui_adapters


def ms(since):
    return round(1000*(clock()-since), 2)


def instrument():
    install()
    from app import gui
    from PySide6.QtWidgets import QScrollArea
    from PySide6.QtCore import Qt, QTimer
    win = gui.MainWindow
    show, restore, apply = win.show, win._restore_tasks, win._apply_history
    original = gui.TaskView
    check = win._check_all_done
    row_cost = 0
    check_cost = 0
    state = {}

    def row(*args, **kw):
        nonlocal row_cost
        t = clock()
        v = original(*args, **kw)
        row_cost += clock()-t
        return v

    def restored(w):
        t = clock()
        restore(w)
        print("restore_ms", ms(t), "rows", len(w.task_views), "constructor_ms", round(row_cost*1000, 2),
              "all_done_ms", round(check_cost*1000, 2))

    def checked(w):
        nonlocal check_cost
        t = clock()
        check(w)
        check_cost += clock()-t

    def shown(w):
        show(w)
        print("rows", n, "show_ms", ms(start))
        QTimer.singleShot(0, lambda: ready(w))

    def ready(w):
        if len(w.task_views) != n or not w.windowHandle().isExposed():
            QTimer.singleShot(5, lambda: ready(w))
            return
        w.repaint()
        print("usable_ms", ms(start))
        QTimer.singleShot(2500, lambda: idle(w))

    def idle(w):
        print("idle_KiB", int(subprocess.check_output(["ps", "-o", "rss=", "-p", str(os.getpid())])))
        if not n:
            quit_app(w)
            return
        state["begin"] = clock()
        w._show_downloads()

    def applied(w, m):
        t = clock()
        apply(w, m)
        print("history_apply_ms", ms(t), "matches_capped", len(m["recs"]))
        QTimer.singleShot(0, lambda: measured(w, m["search"], m["limit"]))

    def measured(w, search, limit):
        w.repaint()
        print("search_ms" if search else "history_to_paint_ms", ms(state["begin"]), "limit", limit)
        if not search and limit == 150:
            scroll(w, w.hist_scroll, lambda: more(w))
        elif not search and limit < 750:
            more(w)
        elif not search:
            find(w)
        else:
            t = clock()
            w._go("tasks")
            w.repaint()
            print("tasks_open_ms", ms(t))
            QTimer.singleShot(250, lambda: scroll(w, w.pages["tasks"].findChild(QScrollArea), lambda: quit_app(w)))

    def more(w):
        state["begin"] = clock()
        w._more_history()

    def find(w):
        state["begin"] = clock()
        w.hist_search.setText("00042")

    def scroll(w, area, done):
        bar = area.verticalScrollBar()
        frames = []
        last = clock()
        timer = QTimer(w)
        timer.setTimerType(Qt.PreciseTimer)

        def tick():
            nonlocal last
            now = clock()
            frames.append(round((now-last)*1000, 2))
            last = now
            bar.setValue(len(frames)*90)
            area.viewport().repaint()
            if len(frames) == 100:
                timer.stop()
                print(w.page, "scroll_max", bar.maximum(), "end", bar.value(), "interval_ms", frames)
                QTimer.singleShot(100, done)
        timer.timeout.connect(tick)
        timer.start(16)

    def quit_app(w):
        (root / "quit").write_text(str(clock()))
        w._quit()

    gui.TaskView = row
    win._check_all_done = checked
    win.show, win._restore_tasks, win._apply_history = shown, restored, applied


bootstrap.install_gui_adapters = instrument
main_mac.main()
