"""Headless Instruments target for isolated save/load samples."""
import tempfile
from fixtures import isolate, seed

with tempfile.TemporaryDirectory(dir="/tmp", prefix="ld-perf-") as tmp:
    root = isolate(tmp)
    from app import task_store
    db, tasks = seed(10000)
    for _ in range(12):
        assert task_store.save(tasks) == 10000
        assert len(task_store.load()) == 10000
    db.conn.close()
