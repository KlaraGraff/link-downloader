"""Helpers for the release checks on a disposable GitHub-hosted Mac. Refuses to run anywhere else."""
import glob, json, os, plistlib, re, shutil, signal, sqlite3, subprocess, sys, time, urllib.request
from pathlib import Path

if os.environ.get("GITHUB_ACTIONS") != "true" or os.environ.get("RUNNER_ENVIRONMENT") != "github-hosted" or sys.platform != "darwin":
    raise SystemExit("Only for a GitHub-hosted Mac")
TMP, HERE = Path(os.environ["RUNNER_TEMP"]), Path(__file__).parent
OUT = TMP / "out"
OUT.mkdir(exist_ok=True)
APP = Path("/Applications/链接解析下载器.app")
DATA = Path.home() / "Library/Application Support/VideoDownloader"
REPORTS = Path.home() / "Library/Logs/DiagnosticReports"
URL = "http://127.0.0.1:18929/"
results = []


def report(name, ok, note=""):
    word = {True: "PASS", False: "FAIL", None: "INFO"}[ok]
    results.append((word, name, str(note)))
    print(f"### {word} {name}: {note}", flush=True)


def finish():
    explain_crashes()
    print("\n===== SUMMARY =====")
    for r in results:
        print(" | ".join(r))
    (OUT / "summary.txt").write_text("\n".join(" | ".join(r) for r in results), encoding="utf-8")
    sys.exit(any(r[0] == "FAIL" for r in results))


def sh(*args, **kw):
    return subprocess.run([str(a) for a in args], capture_output=True, text=True, **kw)


def ctl(**kw):
    urllib.request.urlopen(URL + "ctl?" + "&".join(f"{k}={v}" for k, v in kw.items())).read()


shots = 0
def shot(name):
    global shots
    shots += 1
    sh("screencapture", "-x", OUT / f"{shots:02d}-{name}.png")


def dismiss():
    """macOS asks whether Python (the test server) may use the local network; that window covers the app."""
    for _ in range(3):
        if not any(w[0] == "UserNotificationCenter" and w[2] == "8" for w in windows()):
            return
        p = sh("osascript", "-e", """tell application "System Events" to tell process "UserNotificationCenter"
set t to value of static texts of window 1
click button 1 of window 1
return t
end tell""", timeout=30)
        print("   system window closed:", p.stdout.strip(), p.stderr.strip(), flush=True)
        time.sleep(1)


def ui(*steps, app_id="", activate=True, name="ui"):
    """Returns (worked, texts). Prints what each step did."""
    dismiss()
    env = {**os.environ, "TEST_RUNNER_STEPS": json.dumps(steps, ensure_ascii=False), "TEST_RUNNER_APP_ID": app_id}
    if not activate:
        env["TEST_RUNNER_NO_ACTIVATE"] = "1"
    run = glob.glob(str(TMP / "dd/Build/Products/*.xctestrun"))[0]
    p = subprocess.run(["xcodebuild", "test-without-building", "-xctestrun", run, "-destination", "platform=macOS,arch=arm64"],
                       env=env, capture_output=True, text=True, errors="replace", timeout=600)
    lines = re.findall(r"LDX\|(.*)", p.stdout)
    texts = [l[5:] for l in lines if l.startswith("TEXT ")]
    for l in lines:
        if l.startswith("TREE "):
            if "DONE" not in lines:
                print("   tree:\n" + "\n".join(x for x in l.replace("\\n", "\n").split("\n") if re.search("clip|播放|Menu|打开|HistoryList|Row|Window", x))[:6000])
            (OUT / f"tree-{name}-{int(time.time())}.txt").write_text(l[5:].replace("\\n", "\n"), encoding="utf-8")
        elif not l.startswith("TEXT "):
            print("   ui", l, flush=True)
    if "DONE" not in lines and not any(l.startswith("FAIL") for l in lines):
        print(p.stdout[-3000:], p.stderr[-1500:], flush=True)
    if "DONE" not in lines:
        shot(f"failed-{name}")
    return "DONE" in lines, texts


def windows():
    return [l.split("|") for l in sh(TMP / "windows").stdout.splitlines()]


def pids():
    return [int(p) for p in sh("pgrep", "-f", str(APP / "Contents/MacOS/LinkDownloader")).stdout.split()]


def main_pid():
    """The oldest process of the app that owns the main program (helpers are children)."""
    found = pids()
    return min(found) if found else None


def wait_for(check, seconds, step=.25):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        value = check()
        if value:
            return value
        time.sleep(step)
    return check()


def has_window(pid):
    return any(int(w[1]) == pid and w[2] == "0" and min(map(float, w[3].split("x"))) > 300 for w in windows())


def start():
    began = time.time()
    subprocess.check_call(["open", "-a", str(APP)])
    pid = wait_for(main_pid, 30)
    ok = bool(pid) and wait_for(lambda: has_window(pid), 60)
    if not ok:
        shot("no-window")
        print("windows:", windows(), flush=True)
    return pid if ok else None, began


def quit_app(name="Cmd+Q"):
    pid = main_pid()
    if not pid:
        report(f"{name}: app was running", False)
        return None
    done, _ = ui({"do": "key", "text": "q", "mods": ["cmd"]}, name="quit")
    began = time.monotonic()      # the key was sent up to a few seconds earlier; pids are checked right after
    gone = wait_for(lambda: not pids(), 15)
    left = round(time.monotonic() - began, 1)
    if not gone:
        shot("still-running")
        for p in pids():
            os.kill(p, signal.SIGKILL)
    return left if done and gone else None


def crashes():
    return sorted(p.name for p in REPORTS.glob("*") if p.name.startswith(("LinkDownloader", "LinkPlayer"))) if REPORTS.is_dir() else []


def explain_crashes():
    """The crashed thread of every report, and a copy for the artifact."""
    for p in sorted(REPORTS.glob("Link*.ips")) if REPORTS.is_dir() else []:
        shutil.copy(p, OUT / p.name)
        try:
            d = json.loads(p.read_text(encoding="utf-8").split("\n", 1)[1])
            images = d["usedImages"]
            print(f"--- {p.name} {d.get('exception')} {d.get('termination')} {d.get('asi')} {d.get('procLaunch')} {d.get('captureTime')}")
            t = d["threads"][d["faultingThread"]]
            print("thread", t.get("name"), t.get("queue"))
            for f in t["frames"][:45]:
                print("   ", images[f["imageIndex"]].get("name"), f.get("symbol"), f.get("symbolLocation"), f.get("imageOffset"))
        except Exception as e:
            print(p.name, repr(e))


def install(dmg):
    mount = TMP / f"mount-{time.time_ns()}"
    mount.mkdir()
    subprocess.check_call(["hdiutil", "attach", str(dmg), "-nobrowse", "-readonly", "-quiet", "-mountpoint", str(mount)])
    print("in the DMG:", sorted(p.name for p in mount.iterdir()), flush=True)
    if APP.exists():
        shutil.rmtree(APP)
    subprocess.check_call(["ditto", str(mount / APP.name), str(APP)])
    subprocess.call(["hdiutil", "detach", str(mount), "-force", "-quiet"])
    subprocess.call(["/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister", "-f", str(APP)])
    info = plistlib.loads((APP / "Contents/Info.plist").read_bytes())
    print({k: v for k, v in info.items() if re.search("Identifier|Name|Version", k)}, flush=True)
    sign = sh("codesign", "--verify", "--deep", "--strict", APP)
    print(sh("codesign", "-dv", APP).stderr, flush=True)
    return info, sign.returncode == 0


def tool(name):
    return next(str(p) for p in APP.rglob(name) if p.is_file() and os.access(p, os.X_OK))


def media():
    folder = TMP / "media"
    folder.mkdir(exist_ok=True)
    ff = tool("ffmpeg")
    make = [ff, "-nostdin", "-v", "error", "-y"]
    for name, secs in (("clip", 30), ("full", 300)):
        for enc in ("libx264", "h264_videotoolbox"):
            if not subprocess.call([*make, "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=25", "-t", str(secs), "-an", "-c:v", enc,
                                    "-pix_fmt", "yuv420p", "-b:v", "1M", "-g", "50", str(folder / f"{name}.mp4")]):
                break
    shutil.copy(folder / "clip.mp4", folder / "bad.mp4")
    subprocess.check_call([*make, "-i", str(folder / "full.mp4"), "-c", "copy", "-hls_time", "2", "-hls_list_size", "0",
                           "-hls_segment_filename", str(folder / "s%03d.ts"), str(folder / "long.m3u8")])
    subprocess.Popen([sys.executable, str(HERE / "server.py"), str(folder)])
    wait_for(lambda: not subprocess.call(["curl", "-fsS", "-o", "/dev/null", URL + "long.m3u8"], stderr=subprocess.DEVNULL), 10)
    return folder


def probe(path):
    out = sh(tool("ffprobe"), "-v", "error", "-count_packets", "-show_entries", "stream=codec_type,nb_read_packets:format=duration", "-of", "json", path)
    d = json.loads(out.stdout or "{}")
    return {"duration": round(float(d.get("format", {}).get("duration", 0)), 2),
            "streams": [(s["codec_type"], s.get("nb_read_packets")) for s in d.get("streams", [])]}


def paste(text):
    subprocess.run(["pbcopy"], input=text, text=True, check=True)


def parse_steps(page="parse"):
    """Paste a link (already on the pasteboard) into the box on the first page and send it."""
    return [{"do": "key", "text": "l", "mods": ["cmd"]}, {"do": "sleep", "timeout": 1},
            {"do": "key", "text": "v", "mods": ["cmd"]}, {"do": "sleep", "timeout": 1}, {"do": "key", "text": "return"}]


DOWNLOAD = {"do": "click", "text": "下载", "kind": "button", "notId": "NavItem", "timeout": 40}
TASKS = {"do": "click", "text": "下载", "id": "NavItem"}


def config():
    return json.loads((DATA / "config.json").read_text(encoding="utf-8"))


def downloads():
    return Path(config().get("download_dir") or Path.home() / "Downloads/链接解析下载器")


def tree(folder):
    return sorted(str(p.relative_to(folder)) for p in folder.rglob("*")) if folder.is_dir() else []


def tasks():
    try:
        d = json.loads((DATA / "tasks.json").read_text(encoding="utf-8"))
    except FileNotFoundError:
        return []
    return d if isinstance(d, list) else d.get("tasks", d)


def rows():
    copy = TMP / f"db-{time.time_ns()}"
    copy.mkdir()
    for p in DATA.glob("history.db*"):
        shutil.copy(p, copy / p.name)
    db = sqlite3.connect(copy / "history.db")
    return {t: db.execute(f"SELECT COUNT(*) FROM {t}").fetchone()[0] for t in ("downloads", "parses")}


def broken():
    return [n for n in tree(DATA) if "broken" in n.lower()]
