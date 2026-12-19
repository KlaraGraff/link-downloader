"""Isolate the loops from gui.py without importing Qt on the host."""
import tempfile
import time
import tracemalloc
import json
from fixtures import isolate, seed

with tempfile.TemporaryDirectory(dir="/tmp", prefix="ld-perf-") as tmp:
    root = isolate(tmp)
    from app import core, task_store, config, fsutil

    for n in (1000, 10000):
        db, tasks = seed(n)
        db.conn.close()
        print("n", n)
        for _ in range(3):
            restored = []
            start = time.perf_counter()
            for task in tasks:
                restored.append(task)
                assert task in restored
                assert not any(t.status in (core.QUEUED, core.RUNNING, core.MERGING) for t in restored)
            mid = time.perf_counter()
            index = {task.id: task for task in tasks}
            for task in tasks:
                assert index[task.id] is task
            assert not any(t.status in (core.QUEUED, core.RUNNING, core.MERGING) for t in tasks)
            print("membership+check_ms %.3f indexed+single_check_ms %.3f" %
                  ((mid-start)*1000, (time.perf_counter()-mid)*1000))
        items = task_store._snapshot(tasks)
        for single in (False, True):
            tracemalloc.start()
            if single:
                with fsutil.atomic_writer(task_store.PATH, unique=True) as writer:
                    writer.write(json.dumps(items, ensure_ascii=False, default=str))
            else:
                config.write_json(task_store.PATH, items, default=str)
            print("single_write", single, "incremental_peak_bytes", tracemalloc.get_traced_memory()[1])
            tracemalloc.stop()
