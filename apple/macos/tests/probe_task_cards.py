"""PR #44 headless controls extended through the production restore callback.

From the repository root with the perf-report ref fetched:
    T=$(mktemp -d /tmp/ld-perf-XXXXXXXX)
    git show perf-report:perf-report/fixtures.py > "$T/fixtures.py"
    PYTHONPATH="$PWD:$T" python -B apple/macos/tests/probe_task_cards.py "$T"

No Qt. Card/layout stand-ins count the work requested, excluding actual widget cost.
"""
import gc
import os
import statistics
import sys
import time
from pathlib import Path
from types import SimpleNamespace as NS

from fixtures import isolate, seed

root = isolate(sys.argv[1])
from app import config, core, task_events, task_store
from app.task_cards import TaskCards, defer_hidden

assert Path(config.DATA).resolve().parent == root


def trial(n, enabled):
    os.environ['LD_DEFER_TASK_CARDS'] = str(int(enabled))
    layout = []
    h = NS(page='parse', settings=config.Settings(), fresh=False, task_views={}, task_lines={}, task_row={}, rows={}, _prev_status={},
           _stale_views=set(), isVisible=lambda: True, isMinimized=lambda: False,
           task_list=NS(insertWidget=layout.insert), tasks_empty=NS(hide=lambda: None),
           _on_status_changed=None)
    h.manager = core.DownloadManager(config.Settings, lambda t: task_events.update(h, t), None)
    h._task_cards = TaskCards(h, lambda _, task, compact, **kw: NS(task=task), lambda _: True, defer=defer_hidden(True))
    h._save_tasks = lambda wait: task_store._snapshot(h.manager.tasks)
    h._check_all_done = lambda: any(t.status in (core.QUEUED, core.RUNNING, core.MERGING) for t in h.manager.tasks)
    gc.collect()
    start = time.perf_counter()
    tasks = task_store.load()
    loaded = time.perf_counter()
    task_events.restore_batch(h, tasks, None)
    end = time.perf_counter()
    assert len(h.manager.tasks) == n
    assert len(layout) == len(h.task_views) == (0 if enabled else n)
    return (end - start) * 1000, (end - loaded) * 1000


for count in (1000, 10000):
    db, tasks = seed(count)
    db.conn.close()
    assert task_store.save(tasks) == count
    del tasks
    samples = {False: [], True: []}
    for i in range(6):
        for flag in (bool(i % 2), not bool(i % 2)):
            samples[flag].append(trial(count, flag))
    for flag, values in samples.items():
        total, batch = map(statistics.median, zip(*values))
        print(count, 'defer', flag, 'cards', 0 if flag else count,
              'median_ms', round(total, 2), 'batch_ms', round(batch, 2), flush=True)
