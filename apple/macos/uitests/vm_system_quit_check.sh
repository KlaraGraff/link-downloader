#!/bin/bash
# System quit checks for the installed Mac app. Run INSIDE a Tart VM with a logged-in GUI session (not on the host).
#
#   vm_system_quit_check.sh logout   kAEQuitApplication with keyAEQuitReason = kAELogOut, what loginwindow sends
#                                    every app at logout. Qt then emits commitDataRequest (-> MainWindow._shutdown)
#                                    before its own Quit event (-> _QuitFilter).
#   vm_system_quit_check.sh dock     plain kAEQuitApplication, what the Dock menu "Quit" sends (-> _QuitFilter).
#
# The sandboxed XCUITest runner cannot send Apple Events, and the Dock menu is not in its AX tree, so this script
# sends the event with osascript: launch the app with a temp APPDATA, delete config.json, quit, and check that the
# app exits within 15 s, wrote config.json again with the window geometry, and left no crash report.
# Exit 0 = pass. Uses only a mktemp data dir; refuses any other.
set -euo pipefail
MODE=${1:-logout}
case "$MODE" in
    logout) EVENT='«event aevtquit» given «class why?»:«constant ****logo»' ;;
    dock) EVENT='«event aevtquit»' ;;
    *) echo "usage: $0 logout|dock"; exit 2 ;;
esac
APP="/Applications/链接解析下载器.app"
EXE="$APP/Contents/MacOS/LinkDownloader"
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/ld-logout.XXXXXX")
case "$ROOT" in "${TMPDIR:-/tmp}"/ld-logout.*) ;; *) echo "FAIL: data dir $ROOT is not under the temp folder"; exit 2 ;; esac
DATA="$ROOT/appdata/VideoDownloader"
mkdir -p "$DATA" "$ROOT/downloads"
printf '{"tour_shown": true, "download_dir": "%s"}\n' "$ROOT/downloads" > "$DATA/config.json"
trap 'pkill -f "$EXE" 2>/dev/null || true; rm -rf "$ROOT"' EXIT

pgrep -f "$EXE" >/dev/null && { echo "FAIL: the app is already running"; exit 2; }
START=$(date +%s)
touch "$ROOT/start"
open -n -g --env "APPDATA=$ROOT/appdata" "$APP"
for _ in $(seq 60); do
    [ -f "$DATA/logs/app.log" ] && pgrep -f "$EXE" >/dev/null && break
    sleep 0.5
done
pgrep -f "$EXE" >/dev/null || { echo "FAIL: app did not start"; exit 1; }
sleep 4                                   # let the main window and the tray finish starting
rm -f "$DATA/config.json"

osascript -e "tell application id \"io.github.linkdownloader.mac\" to $EVENT" >/dev/null 2>"$ROOT/osascript.err" &
for _ in $(seq 30); do
    pgrep -f "$EXE" >/dev/null || break
    sleep 0.5
done
if pgrep -f "$EXE" >/dev/null; then
    echo "FAIL: app still running 15 s after the $MODE quit event"; cat "$ROOT/osascript.err"; exit 1
fi
echo "ok: app exited after the $MODE quit event ($(( $(date +%s) - START )) s since launch)"
wait || true
[ -s "$ROOT/osascript.err" ] && { echo "osascript said:"; cat "$ROOT/osascript.err"; }

python3 - "$DATA/config.json" <<'PY' || exit 1
import json, sys
try:
    geometry = json.load(open(sys.argv[1], encoding="utf-8")).get("window_geometry")
except OSError:
    sys.exit("FAIL: config.json was not written again during the quit")
if not geometry:
    sys.exit("FAIL: window_geometry missing from config.json")
print("ok: settings saved on the way out")
PY
sleep 3
CRASH=$(find "$HOME/Library/Logs/DiagnosticReports" -name 'LinkDownloader*' -newer "$ROOT/start" 2>/dev/null || true)
[ -z "$CRASH" ] || { echo "FAIL: crash report(s): $CRASH"; exit 1; }
echo "ok: no crash report"
tail -5 "$DATA/logs/app.log" || true
echo "PASS $MODE quit"
