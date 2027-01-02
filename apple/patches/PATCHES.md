# Upstream Patch Registry (`PATCHES.md`)

Machine-checked counterpart: [patches.json](patches.json), enforced by [check_upstream_boundary.py](check_upstream_boundary.py).

Any modification to files that exist in the synced upstream tag (`base_ref` in `patches.json`, now `v2.9.9.3`; bump it with each sync) **must** be registered here. New files outside `apple/` / `ios/` must be listed under a patch too. All Apple-specific code belongs under `apple/` or `ios/`.

## Registered Patches (base v2.9.9.3)

| ID | Category | Upstream Files | Budget (lines) | Conflict Risk | Upstream PR Status | Removal Condition |
| :-: | :-: | --- | ---: | :-: | :-: | --- |
| **P01** | `b_upstream_pr` | `app/core/manager.py`, `tools/testkit.py`, `tools/offline/media.py` | 285 | low | prepared locally (`upstream-prs/`) | Merged upstream |
| **P02** | `b_upstream_pr` | `pan/internal/provider/torrent/torrent.go` | 14 | low | prepared locally (`upstream-prs/`) | Merged upstream (`pan/` → 0 diff) |
| **P04** | `b_upstream_pr` | `app/core/errors.py`, `app/runtime_update.py`, `app/theme.py`, `tools/offline/errors.py` | 52 | medium | prepared locally (`upstream-prs/`) | Hooks merged upstream |
| **P05** | `b_upstream_pr` | `app/browser.py` | 39 | medium | prepared locally, plus `launch_allowed` for plain and CDP launches | Hook merged upstream |
| **P06** | `c_local_only` | `README.md`, `使用文档/English.md` | 10 | low | none (fork notice) | Permanent |
| **P07** | `c_local_only` | `app/gui.py`, `app/sidebar.py`, `app/update_mixin.py` | 200 | high | none (PySide6 macOS UI, including seven lines of P28 window state in `app/gui.py`) optional task Play and shutdown hooks, and one line that drops late pool work during quit | Stage 2 native SwiftUI macOS |
| **P08** | `c_local_only` | `app/titlebar.py` | 42 | low | none (PySide6 macOS UI) | Stage 2 native SwiftUI macOS |
| **P09** | `c_local_only` | `app/settings_dialog.py`, `app/ai_assistant.py` | 50 | medium | none (PySide6 macOS UI); note beside the kernel switch | Stage 2 native SwiftUI macOS |
| **P11** | `c_local_only` | `tools/test_app_update.py`, `tools/test_consistency.py`, `tools/offline/__init__.py`, `tools/agent_tests/gui_fixture.py` | 40 | low | none (test isolation guard) | Upstream adopts equivalent isolation |
| **P12** | `b_upstream_pr` | `pan/internal/fsutil/rename_other.go`, new `rename_darwin.go` + `rename_darwin_test.go` | 1020 | low | not prepared yet | Merged upstream |
| **P13** | `b_upstream_pr` | `app/page_sniff.py`, `app/sniffer.py`, `tools/offline/login.py` | 200 | medium | not prepared yet (upstream PR candidate: platform-neutral sniff fixes) | Merged upstream |
| **P14** | `b_upstream_pr` | new `app/danmaku_seg.py`, `android/app/src/main/python/bridge_extras.py`, `android/app/build.gradle.kts`, `tools/offline/render.py`, new `tools/offline/fixtures/bili_dm_seg.b64` | 530 | low | not prepared yet (upstream PR candidate: full Bilibili danmaku via seg.so) | Merged upstream |
| **P15** | `b_upstream_pr` | `app/config.py`, `app/legacy_data.py`, `tools/test_gui_smoke.py` | 150 | low | upstream PR candidate (new numbers for an imported history, refuse an unreadable one) | Merged upstream |
| **P16** | `b_upstream_pr` | `app/core/gallery.py`, `app/core/tasks.py`, `tools/offline/pixiv_works.py` | 190 | low | upstream PR candidate (A02 desktop gallery collisions) | Merged upstream |
| **P17** | `b_upstream_pr` | `android/app/src/main/python/bridge_download.py` | 16 | low | upstream PR candidate for media identity checks on URL refresh | Merged upstream |
| **P18** | `b_upstream_pr` | `app/task_events.py`, `tools/guikit.py`, `tools/offline/tasks.py` | 330 | low | desktop restore batching (manager index in P01, GUI wiring in P07) | Merged upstream |
| **P19** | `b_upstream_pr` | `app/task_store.py`, `tools/offline/boundaries.py` | 180 | low | desktop task snapshot batching, estimated sizes in saved lists; test for P38 | Merged upstream |
| **P20** | `c_local_only` | `.github/workflows/ci.yml` | 4 | low | none (P25 offscreen test) | Equivalent Apple-owned workflow |
| **P22** | `b_upstream_pr` | `app/fastdl.py`, `app/clip.py`, `android/app/src/main/python/bridge_clip.py` | 110 | low | upstream PR candidate for strict iOS range validation and clips whose clock does not start at zero | Merged upstream |
| **P23** | `b_upstream_pr` | `pan/internal/queue/manager.go`, `pan/internal/queue/manager_test.go`, `pan/internal/queue/types.go`, new `pan/internal/queue/system_pause_test.go` | 385 | low | system-owned mobile pauses (A14, plus A18 publication retries) | Merged upstream |
| **P24** | `c_local_only` | new `app/task_cards.py`, `app/pan_ui.py`, `app/task_views.py`, `app/widgets.py`, `app/results_page.py` | 260 | medium | on by default on macOS, `LD_DEFER_TASK_CARDS=0` restores the old list (GUI wiring in P07, event dispatch in P18) | Native macOS task list or upstream equivalent |
| **P25** | `c_local_only` | new `app/task_viewport.py` | 280 | medium | macOS viewport, on by default with P24 (integration in P07 and P24) | Native macOS list or upstream equivalent |
| **P26** | `b_upstream_pr` | `app/task_files.py`, `app/fastfd.py`, `app/ffdl.py`, `app/ffprog.py`, `app/fragfix.py`, `pan/internal/fsutil/publish_other.go` | 770 | low | A18 exclusive publication on unsupported volumes, plus saved file identities that follow a renumbered volume and finished files flushed before their final name and moves undone after a disk error and temporary files found again after a kill and pieces paused at their very end fetched again (start and stop hooks in P01, exit wait in P19) | Merged upstream |
| **P27** | `b_upstream_pr` | `pan/internal/engine/types.go`, `pan/internal/provider/torrent/workfiles.go`, `pan/internal/queue/torrent_files.go`, `pan/internal/queue/torrent_legacy_test.go` | 130 | low | A18 verified torrent identities | Merged upstream |
| **P28** | `c_local_only` | `app/history.py`, `app/history_page.py`, `app/history_rows.py`, new `app/history_bounded.py`, new `tools/test_history_bounded.py` | 3320 | medium | outline on the current row while picking by keyboard, records that leave the filter dropped from the list and from batch re-parse, older pages and the scroll place (a point in the sort order) kept across a refresh and a click on the selected filter, the current row kept on its record or cleared when that is gone, records that join the loaded part shown in their place, the old list's centred column and pixel scrolling, no gap when a page loads during a refresh, large-cover view, check-box batch picking and empty states in the bounded list, double-click on trash removes one record, right-click keeps multi-selection, one history delegate, background refresh focus regression on Mac, upload-safe hover, Mac click focus, scope and ID checks for pending clicks, hover hit-area regressions, shared row descriptions and actions, scope-safe paging, hover controls, click activation, copy confirmation, focused-list ⌘R reveal, live cloud state and same-fixture paint, tooltip, accessibility and menu comparisons for the bounded list, on by default on macOS with `LD_BOUNDED_HISTORY=0` to restore the old one (window state in P07), plus the optional history Play hook and #102 scope-switch paging guard | Native macOS history list or equivalent upstream support |
| **P30** | `c_local_only` | `main.py`, `tools/check_links.py`, `tools/tg_live.py`, `tools/tg_rpc.py`, `tools/test_kernel.py` | 715 | medium | none (isolated diagnostics and child fixtures) | Equivalent offline defaults and isolation upstream |
| **P31** | `c_local_only` | `pan/cmd/pandl-check/main.go`, `pan/cmd/pandl-cli/debug.go`, `pan/cmd/pandl-cli/debug_baidu_dl.go`, `pan/cmd/pandl-cli/debug_hash.go`, `pan/cmd/pandl-cli/debug_quark.go`, `pan/cmd/pandl-cli/debug_resolve.go`, `pan/cmd/pandl-cli/main.go`, `pan/cmd/pandl-cli/main_test.go`, `pan/cmd/speedtest/main.go`, `pan/internal/core/realnet_test.go`, `pan/internal/provider/torrent/realnet_test.go`, `pan/internal/queue/child_test.go`, `pan/internal/queue/crash_test.go`, `pan/internal/queue/persist_test.go`, `pan/internal/queue/single_file_test.go`, `pan/internal/queue/single_hardexit_test.go` | 709 | medium | none (Go fixture diagnostics, temporary outputs and one-use child markers) | Equivalent upstream isolation |
| **P32** | `b_upstream_pr` | `pan/internal/engine/download_test.go` | 37 | low | candidate (#95 uses `testing/synctest` virtual time to prevent timing flakes on slow CI runners) | Upstream removes the wall-clock dependency from `TestRateLimit` |
| **P33** | `c_local_only` | `perf-report/history-results.md`, `perf-report/history_probe.py` | 260 | low | merged #67 first-page History regression measurement and reproducible disposable-fixture probe | Replaced by a current matched History performance report |
| **P34** | `b_upstream_pr` | new `pan/internal/provider/torrent/listen.go` + `listen_test.go`, `collision_test.go`, `swarm_test.go`, `torrent_test.go` in the same folder | 120 | low | not prepared yet (start the BT client on a UDP-usable port; call site in P02) | Merged upstream or fixed in the torrent library |
| **P35** | `c_local_only` | new `app/task_keys.py`, `app/ui.py` | 290 | low | Tab focus, focus ring and icon button names for macOS Downloads cards (wiring in P07, P24 and P25) | Native macOS Downloads list or equivalent upstream keyboard support |
| **P36** | `b_upstream_pr` | `requirements.txt`, `constraints.txt`, `notices/windows.txt`, `notices/manifest.json` | 140 | medium | not prepared yet (PySide6 6.12.1 fixes widget ownership, PYSIDE-3479; regression test counted in P15) | Upstream pins PySide6 6.12.1 or later |
| **P37** | `b_upstream_pr` | `pan/internal/engine/download.go`, new `pan/internal/fsutil/appledouble.go`, `pan/internal/provider/torrent/writers.go`, `pan/internal/queue/files.go`, `pan/internal/queue/files_unix.go`, `pan/internal/queue/files_windows.go`, `pan/internal/queue/removal.go`, `pan/internal/queue/single_file.go`, new `pan/internal/queue/volume_darwin.go`, new `pan/internal/queue/volume_other.go`, new `pan/internal/queue/volume_test.go` | 720 | low | not prepared yet (saved file IDs follow a renumbered volume, unclear files start over, ExFAT placeholder numbers; call site in P23) | Merged upstream |
| **P38** | `b_upstream_pr` | `app/bili_lists.py`, `app/collection.py`, `app/core/parser.py`, `app/fsutil.py` | 80 | low | not prepared yet (half emoji dropped from site text, plus file names compared in one Unicode form; calls counted in P01 and P28); profile collections beyond the first 20 | Merged upstream |
| **P39** | `b_upstream_pr` | `app/render_files.py` | 40 | low | not prepared yet (own GIF and danmaku output recognized on ExFAT and FAT; one more line in P26) | Merged upstream |
| **P40** | `b_upstream_pr` | `app/core_update.py`, `tools/offline/updates.py` | 190 | low | none (stop the startup update check from breaking the yt-dlp preload, keep a restored kernel, one kernel update at a time; call sites in P07 and P09) | Merged upstream |
| **P41** | `b_upstream_pr` | `tools/offline/ffmpeg.py`, `tools/offline/fast.py`, `tools/offline/stall.py`, `tools/offline/comments.py` | 120 | low | not prepared yet (offline section and timing tests on macOS and Linux; the fix is in P26) | Merged upstream |
| **P42** | `b_upstream_pr` | `app/core/session.py`, `app/core/redaction.py`, `app/kept_results.py`, `tools/offline/verify.py` | 30 | low | not prepared yet (the chosen cookies.txt is only read, macOS account name masked in logs) | Merged upstream |
| **P43** | `b_upstream_pr` | `app/core/extractors_api.py`, `app/extractors.py` | 12 | low | not prepared yet (pasted playlists read up to 1000 entries) | Merged upstream |
| **P44** | `b_upstream_pr` | `pan/internal/queue/load.go`, new `pan/internal/queue/torrent_pause_kill_test.go`, new `pan/internal/engine/wrong_answer_test.go` | 560 | low | not prepared yet (torrent progress after a kill, wrong answers from a download server; the other lines are in P23, P27 and P37) | Merged upstream |
| **P45** | `b_upstream_pr` | `app/comments.py` | 34 | low | not prepared yet (comments read before an error are kept, half emoji dropped, expired Bilibili login reported) | Merged upstream |
| **P46** | `b_upstream_pr` | `app/gdrive.py` | 15 | low | not prepared yet (queued Drive uploads and uploaded marks follow a renumbered volume) | Merged upstream |
| **P47** | `b_upstream_pr` | new `pan/internal/queue/journal.go`, new `pan/internal/queue/journal_test.go` | 570 | low | not prepared yet (changed Pan tasks are appended to a journal instead of rewriting a long list; calls in P23 and P44) | Merged upstream |
| **P48** | `b_upstream_pr` | `tools/agent_tests/test_mcp.py` | 25 | low | not prepared yet (AI assistant tests wait for Windows to let go of a stopped process's database) | Merged upstream |
| **P49** | `b_upstream_pr` | `app/gallery_compress.py`, `app/motion_export.py` | 16 | low | not prepared yet (extracted clips on ExFAT, compressed pictures never overwrite) | Merged upstream |

### P30 notes

The generic entry point dispatches selftest before loading overrides or acquiring an instance lock. Existing report arguments use offline recognition. P01 counts the shared testkit bootstrap, P15 counts GUI child isolation, P18 counts offscreen guards and P28 counts the bounded-history bootstrap.

### P16 notes

The desktop manager reserves a name before starting gallery workers, checks post identity and file signatures on resume, and publishes exclusively even on explicit retries. P01 includes the manager changes because the checker assigns each file to one patch. The offline race probe lives in `apple/macos/tests/test_gallery_collision.py`.

### P15 notes

- Since v2.9.9.3 upstream's `app/legacy_data.py` copies, checks and applies an import. `apple/macos/main_mac.py` calls it before the window opens, as upstream's `main.py` does.
- The checker assigns each file to one patch. P15 includes the existing P01 executable suffix in `app/config.py`.

### P14 notes

- The desktop call site (~12 lines in `app/core/manager.py`, `_download_extras`) is counted under P01, because the checker maps each file to one patch; P01's budget went from 60 to 75 for it.
- P14 grew from 420 to 530 with the #36 review fixes (lossless merge, fallbacks, sanitized logs); most of it is tests.
- `apple/shared/python_core_manifest.json` lists `danmaku_seg.py` next to the Android `syncPythonCore` entry so iOS bundles it.

### Optional Stability Refactor (Not Applied Locally)

- **P10** (`pan/cmd/pan-engine/main.go`): Prepared as a standalone patch in `apple/patches/upstream-prs/` to extract `Run(dataDir, downloadDir, appVersion string, in io.Reader, out io.Writer) error` so `ios/PanBridge/prepare_pan.py` no longer needs text-anchor patching. Kept at 0 diff locally until accepted upstream.

### Upstream v2.9 layout notes

- Upstream split `app/core.py` into `app/core/`: P04 `DESKTOP` in `core/errors.py`.
- P07 and P28 expose Play first on eligible task and download menus only on macOS with `LD_MAC_PLAYER=1`. Verify both menus and shutdown with `python -B -m unittest apple.macos.tests.test_player_actions`.
- The downloads, log (P07) and history (P28) pages use the 24 px side margin of the results page, so content stays in place when switching pages in a narrow window. `PageTest.test_pages_share_one_column` in `tools/test_gui_smoke.py` (counted in P15) checks it.
- Upstream split `app/gui.py`: the sidebar margins and collapsed width (P07) are in `app/sidebar.py`, the `.app` relaunch in `app/update_mixin.py`. The macOS quit handling (`_QuitFilter`, `os._exit(0)` after `_shutdown()` for a system quit) stays in `app/gui.py`.
- `apple/macos/bootstrap.py` patches `APP_VERSION` in `app/update_mixin.py` and `reveal_in_explorer` in every module listed in `REVEAL_MODULES`; `apple/macos/tests/test_mac_port_contracts.py` fails if upstream binds either name somewhere new.
- v2.9.8 took over the executable names outside the task manager (P01), the iOS device label (P02), the R2 workflow guard (P03) and the transfer lifecycle test (P21). P29 is gone because the base version now matches.
- v2.9.9.3: the iOS bridge keeps its own Live Photo pairing (`_ios_join_motion`) and drops upstream's note about pairs it could not merge. macOS cannot read the title of another app's window without a permission, so the human check window is followed only by being open or closed (`app/browser.py`, P05).
- The upstream AI assistant (`link_agent/`) needs a Windows helper. `app/ai_assistant.py` offers a stand-in elsewhere (P09, wiring in P07), and the Mac package leaves the helper out.
