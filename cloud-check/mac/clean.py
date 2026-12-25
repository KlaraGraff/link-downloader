"""C3, D1 and D3 on a clean disposable Mac."""
from lib import *

new, version = sys.argv[1], sys.argv[2]
print("DMG:", Path(new).name, sh("shasum", "-a", "256", new).stdout.split()[0])
info, signed = install(new)
report("C3 bundle ID", info["CFBundleIdentifier"] == "io.github.linkdownloader.mac", info["CFBundleIdentifier"])
report("C3 no LDTestName", "LDTestName" not in info, [info.get("CFBundleName"), info.get("CFBundleDisplayName"), info.get("CFBundleShortVersionString")])
report("C3 codesign --verify --deep --strict", signed)
folder = media()
report("test video has no sound", all(s[0] == "video" for s in probe(folder / "full.mp4")["streams"]), probe(folder / "full.mp4"))
report("D1 no app data before the first start", not DATA.exists())

pid, _ = start()
report("D1 app opens", bool(pid), pid)
time.sleep(4)
shot("first-start")
ok, texts = ui({"do": "click", "text": "跳过", "kind": "button", "optional": True, "timeout": 5}, {"do": "sleep", "timeout": 1},
               {"do": "tree"}, {"do": "texts"}, name="first")
print("first page:", texts)
ok, texts = ui({"do": "click", "text": "下载", "id": "NavItem"}, {"do": "wait", "text": "还没有下载任务"},
               {"do": "click", "text": "历史记录", "id": "NavItem"}, {"do": "wait", "text": "还没有解析记录"},
               {"do": "click", "text": "已下载的视频", "op": "BEGINSWITH"}, {"do": "sleep", "timeout": 1},
               {"do": "click", "text": "搜索", "id": "NavItem"}, {"do": "sleep", "timeout": 1}, {"do": "tree"}, {"do": "key", "text": "esc"},
               {"do": "click", "text": "解析新链接", "id": "NavItem"}, {"do": "sleep", "timeout": 1}, name="pages")
report("D1 main pages open", ok)
names = ["常规", "字体", "下载", "字幕与弹幕", "通知", "网络与登录", "解析内核", "谷歌云盘", "新手帮助", "关于"]
steps = [{"do": "key", "text": ",", "mods": ["cmd"]}, {"do": "sleep", "timeout": 1}]
for n in names:
    # "下载" is also in the sidebar behind the panel: take the last one
    steps += [{"do": "click", "text": n, "id": "NavItem", "index": 1 if n == "下载" else 0}, {"do": "sleep", "timeout": .7}]
ok, texts = ui(*steps, {"do": "texts"}, {"do": "tree"}, name="settings")
shot("about")
report("D1 all settings pages open", ok)
report("D1 About shows the version", any(version in t for t in texts), [t for t in texts if "2.9" in t][:4])
ui({"do": "key", "text": "esc"}, name="close")

# a download, start to end
paste(URL + "clip.mp4")
ok, _ = ui(*parse_steps(), DOWNLOAD, name="parse")
if not ok:
    ui({"do": "tree"}, {"do": "texts"}, name="parse-failed")
save = downloads()
print("download folder:", save)
file = wait_for(lambda: next(iter(p for p in save.rglob("*.mp4") if not p.name.startswith(".") and ".vd-" not in str(p) and p.stat().st_size), None) if save.is_dir() else None, 60)
time.sleep(3)
shot("downloaded")
print("windows:", windows())
print("system prompt:", sh("osascript", "-e", 'tell application "System Events" to tell process "UserNotificationCenter" to get {value of static texts, name of buttons} of window 1', timeout=30))
want, got = probe(folder / "clip.mp4"), probe(file) if file else None
report("D1 file is complete", want == got, f"{got}, original {want}")
ok, texts = ui(TASKS, {"do": "wait", "text": "已完成", "kind": "text", "op": "BEGINSWITH", "timeout": 20}, {"do": "texts"}, name="done")
report("D1 task ends as done", ok, texts[-12:])
ok, _ = ui({"do": "sleep", "timeout": 1}, {"do": "menu", "text": "clip", "kind": "text", "op": "BEGINSWITH", "index": 0}, {"do": "item", "text": "播放"}, {"do": "sleep", "timeout": 3}, name="play")
shot("player")
print("player process:", sh("pgrep", "-fl", "LinkPlayer").stdout, windows())
player = sh("pgrep", "-fl", "LinkPlayer").stdout.strip()
moving, _ = ui({"do": "moving"}, app_id=str(APP / "Contents/Helpers/LinkPlayer.app"), name="moving")
report("D1 LinkPlayer plays from the right-click menu", ok and bool(player) and moving, f"menu {ok}, process {bool(player)}, picture moves {moving}")
secs = quit_app()
report("D1 Cmd+Q ends the process within 15 s", secs is not None, f"{secs} s after the key step returned")
report("D1 player is gone too", wait_for(lambda: not sh("pgrep", "-f", "LinkPlayer").stdout, 8))
time.sleep(4)
report("D1 no crash report", not crashes(), crashes())

# D3: kill while an HLS video downloads
before = tree(save)
ctl(rate=300000)        # about 40 MB: 2 minutes
paste(URL + "long.m3u8")
pid, _ = start()
time.sleep(3)
ok, _ = ui(*parse_steps(), DOWNLOAD, name="d3-start")
report("D3 download started", ok)
parts = wait_for(lambda: [n for n in tree(save) if ".vd-" in n and "-Frag" in n][:3], 40)
time.sleep(6)
state = tasks()
pid = main_pid()
os.kill(pid, signal.SIGKILL)
time.sleep(1)
for p in pids():
    os.kill(p, signal.SIGKILL)
left = tree(save)
report("D3 killed while pieces were on disk", bool(parts) and bool(state), f"{len(left)} entries, {len(state)} saved tasks, e.g. {parts}")
pid, _ = start()
time.sleep(4)
shot("after-kill")
ok, texts = ui({"do": "texts"}, {**TASKS}, {"do": "sleep", "timeout": 1}, {"do": "texts"}, {"do": "tree"}, name="after-kill")
print("texts:", texts)
report("D3 reopened, no damaged message", bool(pid) and ok and not any("损坏" in t for t in texts) and not broken(), broken())
ok, _ = ui({"do": "click", "text": "取消", "kind": "button", "op": "BEGINSWITH"}, {"do": "sleep", "timeout": 3}, {"do": "texts"}, name="cancel")
clean = wait_for(lambda: tree(save) == before, 10)
report("D3 cancel leaves no .vd- folder", ok and not [n for n in tree(save) if ".vd-" in n], f"folder as before: {clean}; {tree(save)}")

# D3: pause and continue
paste(URL + "long.m3u8")
ok, _ = ui(*parse_steps(), DOWNLOAD, name="d3-again")
wait_for(lambda: len([n for n in tree(save) if ".vd-" in n and "-Frag" in n]) > 5, 60)
time.sleep(5)
ok1, _ = ui({**TASKS}, {"do": "click", "text": "暂停", "kind": "button", "op": "BEGINSWITH"},
            {"do": "wait", "text": "已暂停", "kind": "text", "op": "BEGINSWITH", "timeout": 15}, {"do": "texts"}, name="pause")
shot("paused")
ctl(rate=1e9)
ok2, _ = ui({"do": "click", "text": "继续", "kind": "button", "op": "BEGINSWITH"}, {"do": "wait", "text": "已完成", "kind": "text", "op": "BEGINSWITH", "timeout": 90}, name="continue")
ok3, texts = ui({"do": "texts"}, name="finished")
shot("continued")
report("D3 paused and continued", ok and ok1 and ok2, f"start {ok}, pause {ok1}, continue and done {ok2}")
long = next(iter(p for p in save.rglob("long*.mp4")), None)
want, got = probe(folder / "full.mp4"), probe(long) if long else None
report("D3 full length", bool(got) and abs(want["duration"] - got["duration"]) < .2 and want["streams"] == got["streams"], f"{got}, original {want}")
report("D3 no 已跳过 note", ok3 and not any("已跳过" in t for t in texts), [t for t in texts if "跳过" in t])
report("D3 no .vd- folder after the finished download", not [n for n in tree(save) if ".vd-" in n], tree(save))
secs = quit_app()
report("D3 quit", secs is not None, secs)
time.sleep(4)
report("no crash report at the end", not crashes(), crashes())
log = (DATA / "logs/app.log").read_text(encoding="utf-8", errors="replace")
print("ERROR/Traceback lines:", [l for l in log.splitlines() if re.search("ERROR|Traceback", l)][:20])
finish()
