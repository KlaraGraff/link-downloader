"""D2: data made by the public v2.9.3-apple.3, then opened with the new app."""
from lib import *

old, new = sys.argv[1], sys.argv[2]
PW = "ci"       # a new keychain only for this disposable Mac, so that the prompt can be answered
kc = str(Path.home() / "Library/Keychains/cloudcheck.keychain-db")
for a in (["create-keychain", "-p", PW, kc], ["set-keychain-settings", kc], ["unlock-keychain", "-p", PW, kc],
          ["list-keychains", "-d", "user", "-s", kc], ["default-keychain", "-d", "user", "-s", kc]):
    subprocess.check_call(["security", *a])
_, signed = install(old)
report("D2 public apple.3 installed", signed)
folder = media()
save = TMP / "downloads"
save.mkdir()


def settings(**kw):
    d = config() if (DATA / "config.json").exists() else {}
    d.update(kw)
    DATA.mkdir(parents=True, exist_ok=True)
    (DATA / "config.json").write_text(json.dumps(d, ensure_ascii=False), encoding="utf-8")


settings(tour_shown=True, download_dir=str(save), check_core_update=False, auto_core_update=False, check_app_update=False, tray_hint_shown=True, library_view="list")
(DATA / "cookies").mkdir()
(DATA / "cookies/example.txt").write_text("# Netscape HTTP Cookie File\n.example.com\tTRUE\t/\tTRUE\t2000000000\tsid\tsynthetic\n")


def prompt():
    return [w for w in windows() if w[0] == "SecurityAgent"]


def answer(button):
    """macOS can ask more than once. Go on until no prompt has been open for 6 seconds."""
    how = []
    for _ in range(5):
        how.append(answer_one(button))
        if not wait_for(prompt, 6):
            return how
    return how + ["STILL OPEN"]


def answer_one(button):
    names = {"Allow": ("Allow", "允许"), "Always Allow": ("Always Allow", "始终允许")}[button]
    script = f'''tell application "System Events"
tell process "SecurityAgent"
set frontmost to true
delay 0.5
keystroke "{PW}"
delay 0.5
repeat with n in {{"{names[0]}", "{names[1]}"}}
if exists button n of window 1 then
click button n of window 1
return "clicked " & n
end if
end repeat
return "no button: " & (name of every button of window 1 as string)
end tell
end tell'''
    p = sh("osascript", "-e", script, timeout=60)
    print("   osascript:", p.stdout.strip(), p.stderr.strip(), flush=True)
    if wait_for(lambda: not prompt(), 5):
        return "osascript"
    ui({"do": "type", "text": PW}, {"do": "click", "text": names[0], "kind": "button"}, app_id="com.apple.SecurityAgent", activate=False, name="keychain")
    return "XCUITest" if wait_for(lambda: not prompt(), 5) else "not answered"


pid, _ = start()
report("D2 apple.3 opens", bool(pid))
time.sleep(5)
print("prompt at the first apple.3 start:", prompt())
report("D2 login data encrypted with a Keychain key", (DATA / "cookies/example.bin").exists(), tree(DATA / "cookies"))
paste(URL + "clip.mp4")
ok1, _ = ui(*parse_steps(), DOWNLOAD, {"do": "sleep", "timeout": 5}, name="old-done")
wait_for(lambda: list(save.glob("clip*.mp4")), 40)
paste(URL + "bad.mp4")
ok2, _ = ui(*parse_steps(), {**DOWNLOAD, "do": "wait"}, name="old-bad-parse")
ctl(gone="bad.mp4")
ok2b, _ = ui(DOWNLOAD, {"do": "sleep", "timeout": 6}, name="old-bad")
ctl(gone="", rate=300000)
paste(URL + "long.m3u8")
ok3, _ = ui(*parse_steps(), DOWNLOAD, {"do": "sleep", "timeout": 12}, {**TASKS}, {"do": "click", "text": "暂停", "kind": "button", "op": "BEGINSWITH"},
            {"do": "wait", "text": "已暂停", "kind": "text", "op": "BEGINSWITH", "timeout": 15}, {"do": "texts"}, name="old-paused")
ok4, texts = ui({"do": "texts"}, {"do": "tree"}, name="old-list")
shot("apple3-tasks")
print("apple.3 list:", texts)
ctl(rate=1e9)
report("D2 tasks made with apple.3", ok1 and ok2 and ok2b and ok3, f"done {ok1}, failed {ok2 and ok2b}, paused {ok3}")
report("D2 apple.3 quits", quit_app() is not None)


def saved():
    return [(t.get("status"), (t.get("video") or {}).get("title")) for t in tasks()], rows()


def grep(what):
    found = []
    for p in sorted((DATA / "logs").glob("app.log*")):
        found += [f"{p.name}: {l}" for l in p.read_text(encoding="utf-8", errors="replace").splitlines() if re.search(what, l)]
    return found


def away(name):
    target = TMP / "old-logs" / name
    target.mkdir(parents=True)
    for p in (DATA / "logs").glob("app.log*"):
        shutil.move(p, target / p.name)


def held_starts(label, tries=3):
    """Freeze the app just after its window appears (yt-dlp is loading) until the 8-second update check is due, then let both run."""
    hits, froze = [], 0
    for n in range(tries):
        subprocess.check_call(["open", "-a", str(APP)])
        pid = wait_for(main_pid, 30, .02)
        began = time.monotonic()
        wait_for(lambda: has_window(pid) or prompt(), 40, .02)
        time.sleep(n * .12)
        try:
            os.kill(pid, signal.SIGSTOP)
            froze += 1
            time.sleep(max(9.5, 0))
            os.kill(pid, signal.SIGCONT)
        except ProcessLookupError:
            pass
        if prompt():
            print("   prompt during a held start:", answer("Allow"))
        time.sleep(14)
        now = grep("_DeadlockError|deadlock detected")
        hits.append(len(now))
        print(f"   {label} held start {n}: window after {time.monotonic() - began:.1f} s in total, deadlock lines so far {len(now)}", flush=True)
        if quit_app() is None:
            print("   did not quit by itself")
    return froze, hits


settings(check_core_update=True, auto_core_update=False)
away("apple3-first")
froze, hits = held_starts("apple.3")
provoked = bool(hits and hits[-1])
print("apple.3 lines:", grep("_DeadlockError|deadlock detected")[:5])
report("D2 apple.3 shows _DeadlockError when held (the old bug can be provoked here)", None, f"{provoked}: {froze} held starts, lines after each {hits}")
base = saved()
report("D2 data before the update", None, base)
away("apple3-held")
shutil.copytree(DATA, TMP / "data-before")
seen_broken = broken()

info, signed = install(new)
report("D2 new app over the old one", signed, info.get("CFBundleShortVersionString"))
prompts = []
for n in range(5):
    pid, began = start()
    found = wait_for(prompt, 15)
    held = 0
    if found:
        shot(f"keychain-{n}")
        time.sleep(20)
        held = 20
        how = answer("Always Allow" if n == 4 else "Allow")
        prompts.append((n + 1, held, how))
        print("   prompt answered:", how, flush=True)
    time.sleep(60)
    still = prompt()
    stack = sh("sample", pid, "2", timeout=60).stdout
    main = stack[stack.find("Call graph"):][:2500]
    if still or "SecItemCopyMatching" in stack:
        shot(f"prompt-open-{n}")
        print("   prompt still open:", still, "main thread:", main)
    left = quit_app()
    report(f"D2 start {n + 1} of 5", bool(pid) and left is not None, f"prompt {bool(found)}, still open before quitting {bool(still)}, quit {left}")
report("D2 starts with a Keychain prompt", None, f"{len(prompts)} of 5: {prompts}")
print(sh("ls", "-l", DATA / "logs").stdout)
report("D2 no _DeadlockError in 5 normal starts", not grep("_DeadlockError|deadlock detected"), grep("_DeadlockError|deadlock detected")[:3])
report("D2 same tasks and history rows after 5 starts", saved() == base, saved())
report("D2 nothing called broken", broken() == seen_broken, broken())

froze, hits = held_starts("new")
report("D2 no _DeadlockError when held like apple.3", not hits[-1], f"{froze} held starts, lines {hits}; provoked in apple.3: {provoked}")
report("D2 same tasks and history rows after held starts", saved() == base, saved())
print("ERROR/Traceback lines:", grep("ERROR|Traceback")[:40])

pid, _ = start()
time.sleep(3)
if prompt():
    print(answer("Always Allow"))
ok, texts = ui({"do": "texts"}, {**TASKS}, {"do": "sleep", "timeout": 1}, {"do": "texts"}, {"do": "tree"}, name="new-list")
shot("new-tasks")
print("new list:", texts)
report("D2 no damaged message", ok and not any("损坏" in t for t in texts))
ok, texts = ui({"do": "click", "text": "继续", "kind": "button", "op": "BEGINSWITH"}, {"do": "wait", "text": "已完成", "kind": "text", "op": "BEGINSWITH", "timeout": 90}, {"do": "texts"}, name="new-continue")
long = next(iter(save.rglob("long*.mp4")), None)
want, got = probe(folder / "full.mp4"), probe(long) if long else None
report("D2 paused task from apple.3 goes on and is complete", ok and bool(got) and abs(want["duration"] - got["duration"]) < .2, f"{got}, original {want}; {texts[-10:]}")
ok, texts = ui({"do": "click", "text": "历史记录", "id": "NavItem"}, {"do": "click", "text": "已下载的视频", "op": "BEGINSWITH"}, {"do": "sleep", "timeout": 1},
               {"do": "tree"}, {"do": "menu", "text": "clip", "notId": "NavItem"}, {"do": "item", "text": "播放"}, {"do": "sleep", "timeout": 3}, name="new-history")
shot("new-history-play")
print("player process:", sh("pgrep", "-fl", "LinkPlayer").stdout, windows())
moving, _ = ui({"do": "moving"}, app_id=str(APP / "Contents/Helpers/LinkPlayer.app"), name="moving")
report("D2 finished video from apple.3 opens", ok and moving, f"menu {ok}, picture moves {moving}")
paste(URL + "clip.mp4")
ok, _ = ui(*parse_steps(), {**DOWNLOAD, "do": "wait"}, name="new-parse")
report("D2 a local link parses", ok)
report("D2 quit", quit_app() is not None)
time.sleep(4)
report("D2 no crash report", not crashes(), crashes())
finish()
