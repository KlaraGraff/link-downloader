"""Pass the path to a locally built pan-engine. Uses synthetic paused tasks only."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
from fixtures import isolate

exe = Path(sys.argv[1]).resolve(strict=True)
for n in (0, 1000, 10000):
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="ld-perf-") as tmp:
        root = isolate(tmp)
        os.environ["PAN_ENGINE_KEY"] = os.urandom(32).hex()
        items = [dict(id=str(i), name=f"fixture-{i}.mp4", provider="fixture",
                      saveDir=str(root), status="paused", source={"id": "fixture"}) for i in range(n)]
        (root / "tasks.json").write_text(json.dumps({"tasks": items}))
        for trial in range(5):
            t = time.perf_counter()
            with subprocess.Popen([exe, "-data", root, "-download", root], stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE) as proc:
                assert json.loads(proc.stdout.readline())["event"] == "ready"
                ready = time.perf_counter()
                proc.stdin.write(b'{"id":1,"method":"listTasks"}\n')
                proc.stdin.flush()
                line = proc.stdout.readline()
                received = time.perf_counter()
                result = json.loads(line)["result"]
                assert len(result) == n, type(result)
                parsed = time.perf_counter()
                proc.communicate(timeout=10)
                assert proc.returncode == 0
                print("rows", n, "ready_ms %.2f rpc_ms %.2f python_decode_ms %.2f exit_ms %.2f bytes %d" %
                      ((ready-t)*1000, (received-ready)*1000, (parsed-received)*1000,
                       (time.perf_counter()-parsed)*1000, len(line)))
