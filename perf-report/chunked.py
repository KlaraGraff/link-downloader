"""Time and trace memory in separate passes. No change to app serialization."""
from fixtures import seed, isolate
import json
from pathlib import Path
import statistics
import tempfile
import time
import tracemalloc


def bounded(items, batch):
    with fsutil.atomic_writer(task_store.PATH, unique=True) as out:
        out.write("[")
        for i in range(0, len(items), batch):
            if i:
                out.write(", ")
            out.write(json.dumps(items[i:i+batch], ensure_ascii=False, default=str)[1:-1])
        out.write("]")


with tempfile.TemporaryDirectory(dir="/tmp", prefix="ld-perf-") as tmp:
    isolate(tmp)
    from app import config, fsutil, task_store
    db, tasks = seed(10000)
    db.conn.close()
    items = task_store._snapshot(tasks)
    path = Path(task_store.PATH)
    config.write_json(path, items, default=str)
    baseline = path.read_bytes()
    for batch in (32, 128, 512):
        elapsed = []
        for trial in range(5):
            t = time.perf_counter()
            bounded(items, batch)
            elapsed.append(round((time.perf_counter()-t)*1000, 2))
            assert baseline == path.read_bytes()
        tracemalloc.start()
        bounded(items, batch)
        peak = tracemalloc.get_traced_memory()[1]
        tracemalloc.stop()
        print("batch", batch, "median_ms", statistics.median(elapsed), elapsed,
              "peak_bytes", peak, "identical_bytes", len(baseline))
