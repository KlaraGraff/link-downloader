# Player acceptance in Tart

Run only in a fresh disposable macOS guest with a logged-in desktop, no personal
accounts, no running downloader or player, and clean player defaults. Keep the
browser test opt-in unset. Run one clone at a time under
`MAC_CI_VM_MAX=1 mac-ci-turn --vm --vm-name link-player10`. Stop and delete it
before 30 minutes, including on failure. Split longer sessions across clones.
Keep all screenshots, xcresults, paths, process IDs and raw logs inside the VM.

## Preparation

From the repository root in the guest, use the existing Mac build environment
(Python 3.13 with the project dependencies, Go, Xcode, XcodeGen, arm64 FFmpeg
with drawtext, VideoToolbox and ffprobe). Use a disposable tree because
package.sh clears build and dist. Use a guest with XCTest automation enabled.
An alternative is to generate the project in an isolated copy of uitests on
the build machine and copy that tree into the guest. Never run the tests there
on the build machine.

```bash
set -eu
[[ $(sysctl -n hw.model) == VirtualMac* && $(sysctl -n kern.hv_vmm_present) == 1 ]]
unset LD_HOST_BROWSER_TESTS LD_MAC_PLAYER LD_BOUNDED_HISTORY LD_DEFER_TASK_CARDS
export APPDATA="$(mktemp -d)"
export PY="$PWD/.venv/bin/python"
suite=apple/macos/uitests/player-tart
bash "$suite/make_fixture.sh"
LD_RELEASE_BUILD=1 bash apple/macos/package.sh
target=/Applications/链接解析下载器.app
[[ ! -e "$target" && ! -L "$target" ]]
ditto dist/链接解析下载器.app "$target"
codesign --verify --deep --strict "$target"
```

The five playable clips are 29 seconds long, video-only and finite. The invalid
container is plain text. Use only these synthetic files. The dense XML has
1,160 weight-one comments, including top, bottom and reverse directions.

## Qt action checks

Use separate processes because the adapter is installed at startup. The probe
uses temporary APPDATA, a real MainWindow, synthetic completed tasks and
QTimer to inspect active menus. It captures Play snapshots and external opens
in process. The missing-helper case uses the real client with an absent
executable path. The source tree can warn about an unbuilt pan engine. The
probe suppresses the startup warning about a missing ffmpeg/ folder, so it
needs only the fixture clip from make_fixture.sh.

```bash
export PYTHONPATH="$PWD"
probe() { "$PY" -B "$suite/MenuProbe.py"; }
probe
LD_MAC_PLAYER=0 probe
export LD_MAC_PLAYER=1
probe
LD_DEFER_TASK_CARDS=0 probe
LD_BOUNDED_HISTORY=0 probe
LD_DEFER_TASK_CARDS=0 LD_BOUNDED_HISTORY=0 probe
```

Require six PASS lines. Only 0 disables Play. Every task and history row uses
a separate copy of a verified silent clip. Check the captured path against
the clicked row, including the appended row. The enabled runs cover tasks,
scroll remount with deferred cards, rows, covers, More, appended bounded
history selection and parse/cloud/missing-file negatives.

## Packaged app

In a separate guest terminal serve only the freshly generated directory with
`"$PY" -B -m http.server 18929 --bind 127.0.0.1 --directory /private/tmp/link-player-fixture`.
Stop that server when the checks finish. In the first terminal run

```bash
cd "$suite"
xcodegen generate
xcodebuild test -project PlayerTart.xcodeproj -scheme PlayerTart \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$(mktemp -d)" \
  -only-testing:PlayerTart/PlayerChecks
```

Require two passes and no skips. Both leave LD_MAC_PLAYER unset. Each inherits the disposable
guest and SQLite ownership checks, and verifies the foreground helper before
sending input. History replaces the placeholder with real media and XML. The
task starts paused, downloads over loopback and must match the served bytes.
A short Control-drag opens the Qt context menu. Click the AX item's center
relative to the row because direct menu-item clicks wait for AXMenuOpened,
which Qt omits. Never launch or terminate an application by bundle ID.

## Additional release checks

These need separate observation or a temporary instrumented Release copy in
the guest. Do not add probes to the shipping product. Measure 240 display-link
intervals with comments enabled and disabled on the same clip. Record median,
p95, maximum and main-thread OverlayView.tick durations separately. Verify
no recurring ticks while paused, hidden or disabled. Compare active indices
with visibleIndices at the paused media time after seeks in both directions,
2× playback, resize, full screen and switching aspect ratio. Check black bars,
orientation, waiting, toolbar accessibility, Reduce Motion, all settings,
filter-to-empty recovery, shortcut focus, saved visibility, malformed XML,
burned video with matching XML, bad video and missing helper.

Repeat 20 switches and 20 independent closes. Sample resident memory,
observer and layer counts, and verify no orphan on close, crash recovery,
parent loss and confirmed quit. Tray close and cancelled quit must preserve
playback. Record any unverified cases separately. Guest timing only compares
the two configurations. It cannot establish physical display performance.

In a temporary guest Release copy, check full screen with both landscape and
portrait clips. At 2×, infer the media time from a moving layer’s horizontal
position using its sprite origins one media second apart. Compare that time
with AVPlayer.currentTime(). Sample active plus pooled layers and sprite
counts throughout a long dense clip. Delay a loopback media response and
observe waiting and recovery via timeControlStatus KVO. Check display-link
teardown and restart without calling refresh manually.
