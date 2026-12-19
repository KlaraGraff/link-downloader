"""Run with the project's Python 3.13 from the repository root."""
import os
import sys
import tempfile
import time
from fixtures import isolate, seed

clock = time.perf_counter
if len(sys.argv) == 2:
    root = isolate(sys.argv[1])
    start = clock()
    from apple.macos import bootstrap
    bootstrap.install_core_adapters()
    from app import core
    mid = clock()
    core.preload()
    print("adapters+core_ms %.2f preload_ms %.2f" % ((mid-start)*1e3, (clock()-mid)*1e3))
    sys.exit()

import cProfile
import json
import http.server
import pstats
import resource
import socket
import statistics
import subprocess
import threading
import urllib.request
from pathlib import Path


def bench(name, fn, n=5, cpu=False):
    samples = []
    for _ in range(n):
        child = resource.getrusage(resource.RUSAGE_CHILDREN)
        start_cpu = time.process_time()
        start = clock()
        result = fn()
        samples.append(round((clock()-start)*1e3, 3))
        if cpu:
            usage = resource.getrusage(resource.RUSAGE_CHILDREN)
            print("self_cpu_ms %.2f self_peak_MiB %.1f child_cpu_ms %.2f child_peak_MiB %.1f" %
                  ((time.process_time()-start_cpu)*1e3, resource.getrusage(0).ru_maxrss/2**20,
                   (usage.ru_utime+usage.ru_stime-child.ru_utime-child.ru_stime)*1e3,
                   usage.ru_maxrss/2**20))
    print(name, "median_ms", statistics.median(samples), samples)
    return result


def profile(fn):
    pr = cProfile.Profile()
    pr.runcall(fn)
    pstats.Stats(pr).strip_dirs().sort_stats("cumulative").print_stats(15)


class Media(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        assert self.path == "/fixture.mp4"
        start, end = 0, len(data)-1
        if "Range" in self.headers:
            a, b = self.headers["Range"].split("=")[1].split("-")
            start, end = int(a), min(int(b or end), end)
            self.send_response(206)
            self.send_header("Content-Range", f"bytes {start}-{end}/{len(data)}")
        else:
            self.send_response(200)
        self.send_header("Content-Type", "video/mp4")
        self.send_header("Content-Length", str(end-start+1))
        self.end_headers()
        try:
            self.wfile.write(data[start:end+1])
        except (ConnectionError, BrokenPipeError):
            pass

    def log_message(self, *args):
        pass


with tempfile.TemporaryDirectory(prefix="ld-perf-", dir="/tmp") as tmp:
    script = str(Path(__file__).resolve())
    root = isolate(tmp)
    print(sys.version)
    bench("fresh Python through exit", lambda: subprocess.run([sys.executable, script, tmp], check=True))
    from apple.macos import bootstrap
    bootstrap.install_core_adapters()
    from app import config, core, fastdl, ffmpeg_runner, task_store, history
    assert Path(config.DATA).resolve().parent == root
    core.preload()
    subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=640x360:r=30",
                    "-t", "6", "-an", "-c:v", "libx264", "-preset", "ultrafast", "fixture.mp4"], check=True)
    data = Path("fixture.mp4").read_bytes()
    print("media bytes", len(data))
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Media)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    url = f"http://127.0.0.1:{server.server_port}/fixture.mp4"
    connect = socket.socket.connect

    def local(sock, addr):
        if addr != server.server_address:
            raise RuntimeError("only local fixture allowed")
        return connect(sock, addr)

    socket.socket.connect = local
    parser = core.Parser(config.Settings, lambda *a: None)

    def parse():
        output = []
        parser._run(url, lambda _, v: output.append(v), lambda *args: print(args), None)
        assert len(output) == 1 and output[0].options

    bench("first parse", parse, 1)
    bench("warm parse", parse, 7)
    profile(parse)
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

    def download():
        Path("out.mp4").unlink(missing_ok=True)
        fastdl.download([url], {}, "out.mp4",
                        lambda u, h: opener.open(urllib.request.Request(u, headers=h)))

    bench("loopback fastdl", download, cpu=True)
    assert Path("out.mp4").read_bytes() == data
    server.shutdown()
    server.server_close()
    Path("concat.txt").write_text("file out.mp4\nfile out.mp4\n")
    bench("ffmpeg concat copy", lambda: ffmpeg_runner.run_ffmpeg(
        ["/usr/bin/time", "-l", "-o", "fftime", "ffmpeg", "-v", "error", "-y", "-f", "concat", "-i", "concat.txt", "-an",
         "-c:v", "copy", "-movflags", "+faststart", "merged.mp4"]), cpu=True)
    print("last ffmpeg", next(line.strip() for line in Path("fftime").read_text().splitlines() if "maximum resident" in line))

    for n in (1000, 10000):
        print("rows", n)
        db, tasks = seed(n)
        bench("open history", lambda: history.History().conn.close())
        bench("recent 100", lambda: db.recent(limit=100))
        bench("search one", lambda: db.recent(search="00042", limit=100))
        assert len(db.recent(search="00042")) == 1
        db.conn.execute("DELETE FROM downloads")
        db.conn.commit()
        db.conn.close()
        bench("first snapshot", lambda: task_store._snapshot(tasks), 1)
        items = bench("cached snapshot", lambda: task_store._snapshot(tasks))
        bench("JSON write", lambda: config.write_json(task_store.PATH, items, default=str))
        raw = Path(task_store.PATH).read_bytes()
        print("task bytes", len(raw))
        from app import fsutil

        def single_write():
            with fsutil.atomic_writer(task_store.PATH, unique=True) as writer:
                writer.write(json.dumps(items, ensure_ascii=False, default=str))

        bench("comparison single write", single_write)
        assert Path(task_store.PATH).read_bytes() == raw
        bench("file write no JSON", lambda: Path("copy").write_bytes(raw))
        bench("file read no JSON", lambda: Path(task_store.PATH).read_bytes())
        bench("JSON read", lambda: config.read_json(task_store.PATH, list))
        bench("save", lambda: task_store.save(tasks))
        assert len(bench("load tasks", task_store.load)) == n
        if n == 10000:
            profile(lambda: task_store.save(tasks))
            profile(task_store.load)
