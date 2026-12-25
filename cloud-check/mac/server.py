"""Local media server with Range, a speed limit and a switch that makes a file disappear.
/ctl?rate=<bytes per second>&gone=<name>"""
import http.server, os, re, sys, threading, time, urllib.parse
root, lock, state = sys.argv[1], threading.Lock(), {"rate": 1e9, "gone": "", "due": 0.0}

class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *_): pass
    def do_HEAD(self): self.serve(False)
    def do_GET(self): self.serve(True)
    def serve(self, body):
        url = urllib.parse.urlsplit(self.path)
        if url.path == "/ctl":
            q = dict(urllib.parse.parse_qsl(url.query, keep_blank_values=True))
            state.update({"rate": float(q.get("rate", state["rate"])), "gone": q.get("gone", state["gone"])})
            self.send_response(200); self.send_header("Content-Length", "0"); self.end_headers(); return
        name = os.path.basename(url.path)
        path = os.path.join(root, name)
        if name == state["gone"] or not os.path.isfile(path):
            self.send_response(404); self.send_header("Content-Length", "0"); self.end_headers(); return
        size = os.path.getsize(path)
        first, last = 0, size - 1
        span = re.match(r"bytes=(\d+)-(\d*)", self.headers.get("Range") or "")
        if span:
            first, last = int(span[1]), min(int(span[2] or last), last)
            if first >= size:
                self.send_response(416); self.send_header("Content-Range", f"bytes */{size}"); self.send_header("Content-Length", "0"); self.end_headers(); return
        self.send_response(206 if span else 200)
        if span: self.send_header("Content-Range", f"bytes {first}-{last}/{size}")
        kind = {".mp4": "video/mp4", ".m3u8": "application/vnd.apple.mpegurl", ".ts": "video/mp2t"}.get(os.path.splitext(name)[1], "application/octet-stream")
        self.send_header("Content-Type", kind); self.send_header("Accept-Ranges", "bytes"); self.send_header("ETag", '"x"')
        self.send_header("Content-Length", str(last - first + 1)); self.end_headers()
        if not body: return
        try:
            with open(path, "rb") as f:
                f.seek(first); left = last - first + 1
                while left:
                    data = f.read(min(16384, left)); left -= len(data)
                    with lock:
                        due = max(time.monotonic(), state["due"]); state["due"] = due + len(data) / state["rate"]
                    time.sleep(max(0, due - time.monotonic()))
                    self.wfile.write(data)
        except OSError: pass

class S(http.server.ThreadingHTTPServer):
    daemon_threads, request_queue_size = True, 64
    def handle_error(self, *_): pass
S(("127.0.0.1", 18929), H).serve_forever()
