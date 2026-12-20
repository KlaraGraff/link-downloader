"""Run inside the PR #44 Tart guest only, as perf-report/mac.py beside its fixtures.py.
Stage per perf-report/REPRODUCE.md. In the same guest, run with each flag value:
    COUNTS=1000,10000 LD_DEFER_TASK_CARDS=0 ./py/bin/python3.13 -Bu perf-report/mac.py
"""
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
    for n in map(int, os.environ["COUNTS"].split(",")):
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="ld-perf-") as folder:
            args = [sys.executable, "-u", "-B", script, folder, str(n)]
            subprocess.run(args + ["seed"], check=True)
            start = clock()
            subprocess.run(args + [str(start)], timeout=180, check=True)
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
    show = win.show

    def shown(w):
        show(w)
        QTimer.singleShot(0, lambda: ready(w))

    def ready(w):
        if not w._tasks_registered or not w.windowHandle().isExposed():
            QTimer.singleShot(5, lambda: ready(w))
            return
        w.repaint()
        print("rows", n, "usable_ms", ms(start), "cards", len(w.task_views))
        QTimer.singleShot(2500, lambda: idle(w))

    def rss():
        return int(subprocess.check_output(["ps", "-o", "rss=", "-p", str(os.getpid())]))

    def idle(w):
        print("idle_KiB", rss())
        t = clock()
        w._go("tasks")
        w.repaint()
        print("tasks_open_ms", ms(t), "cards", len(w.task_views))
        area = w.pages["tasks"].findChild(QScrollArea)
        QTimer.singleShot(1500, lambda: scroll(w, area))

    def scroll(w, area):
        bar = area.verticalScrollBar()
        print("downloads_idle_KiB", rss(), "max", bar.maximum(), "height", area.viewport().height())
        frames = []
        last = clock()
        timer = QTimer(w)
        timer.setTimerType(Qt.PreciseTimer)

        def tick():
            nonlocal last
            now = clock()
            frames.append((now - last) * 1000)
            last = now
            i = len(frames)
            bar.setValue(i * 90)
            area.viewport().repaint()
            if i == 100:
                timer.stop()
                print("fps", round(1000 * i / sum(frames), 2), "over33", sum(x > 33.33 for x in frames),
                      "max_ms", round(max(frames), 2), "end", bar.value(), "cards", len(w.task_views))
                QTimer.singleShot(300, lambda: quit_app(w))

        timer.timeout.connect(tick)
        timer.start(16)

    def quit_app(w):
        (root / "quit").write_text(str(clock()))
        w._quit()

    win.show = shown


bootstrap.install_gui_adapters = instrument
main_mac.main()
