# Upstream Patch Registry (`PATCHES.md`)

Machine-checked counterpart: [patches.json](patches.json), enforced by [check_upstream_boundary.py](check_upstream_boundary.py).

Any modification to files that exist in the synced upstream tag (`base_ref` in `patches.json`, now `v2.9.2`; bump it with each sync) **must** be registered here. New files outside `apple/` / `ios/` must be listed under a patch too. All Apple-specific code belongs under `apple/` or `ios/`.

## Registered Patches (53 Upstream Files + 6 added, base v2.9.2)

| ID | Category | Upstream Files | Budget (lines) | Conflict Risk | Upstream PR Status | Removal Condition |
| :-: | :-: | --- | ---: | :-: | :-: | --- |
| **P01** | `b_upstream_pr` | `app/core/manager.py`, `app/core/options.py`, `app/danmaku.py`, `app/gif.py`, `app/library_ui.py`, `tools/testkit.py`, `tools/offline/media.py`, `tools/offline/updates.py` | 120 | low | prepared locally (`upstream-prs/`) | Merged upstream |
| **P02** | `b_upstream_pr` | `pan/internal/provider/telegram/telegram.go`, `pan/internal/provider/torrent/torrent.go` | 6 | low | prepared locally (`upstream-prs/`) | Merged upstream (`pan/` → 0 diff) |
| **P03** | `b_upstream_pr` | `.github/workflows/r2-release.yml` | 5 | low | prepared locally (`upstream-prs/`) | Merged upstream |
| **P04** | `b_upstream_pr` | `app/core/errors.py`, `app/pan.py`, `app/runtime_update.py`, `app/theme.py` | 52 | medium | prepared locally (`upstream-prs/`) | Hooks merged upstream |
| **P05** | `b_upstream_pr` | `app/browser.py` | 38 | medium | prepared locally (`upstream-prs/`) | Hook merged upstream |
| **P06** | `c_local_only` | `README.md` | 10 | low | none (fork notice) | Permanent |
| **P07** | `c_local_only` | `app/gui.py`, `app/sidebar.py`, `app/update_mixin.py` | 140 | high | none (PySide6 macOS UI) | Stage 2 native SwiftUI macOS |
| **P08** | `c_local_only` | `app/titlebar.py` | 42 | low | none (PySide6 macOS UI) | Stage 2 native SwiftUI macOS |
| **P09** | `c_local_only` | `app/settings_dialog.py` | 22 | medium | none (PySide6 macOS UI) | Stage 2 native SwiftUI macOS |
| **P11** | `c_local_only` | `tools/test_app_update.py`, `tools/test_consistency.py`, `tools/offline/__init__.py` | 33 | low | none (test isolation guard) | Upstream adopts equivalent isolation |
| **P12** | `b_upstream_pr` | `pan/internal/fsutil/rename_other.go`, new `rename_darwin.go` + `rename_darwin_test.go` | 550 | low | not prepared yet | Merged upstream |
| **P13** | `b_upstream_pr` | `app/page_sniff.py`, `app/sniffer.py`, `tools/offline/login.py` | 200 | medium | not prepared yet (upstream PR candidate: platform-neutral sniff fixes) | Merged upstream |
| **P14** | `b_upstream_pr` | new `app/danmaku_seg.py`, `android/app/src/main/python/bridge_extras.py`, `android/app/build.gradle.kts`, `tools/offline/render.py`, new `tools/offline/fixtures/bili_dm_seg.b64` | 530 | low | not prepared yet (upstream PR candidate: full Bilibili danmaku via seg.so) | Merged upstream |
| **P15** | `b_upstream_pr` | `app/config.py`, `tools/test_gui_smoke.py` | 100 | low | upstream PR candidate (A03, publish only complete desktop imports) | Merged upstream |
| **P16** | `b_upstream_pr` | `app/core/gallery.py`, `tools/test_audit_281.py` | 190 | low | upstream PR candidate (A02 desktop gallery collisions) | Merged upstream |
| **P17** | `b_upstream_pr` | `android/app/src/main/python/bridge_download.py` | 12 | low | upstream PR candidate for media identity checks on URL refresh | Merged upstream |
| **P18** | `b_upstream_pr` | `app/task_events.py`, `tools/guikit.py`, `tools/offline/tasks.py` | 195 | low | desktop restore batching (manager index in P01, GUI wiring in P07) | Merged upstream |
| **P19** | `b_upstream_pr` | `app/task_store.py`, `tools/offline/boundaries.py` | 115 | low | desktop task snapshot batching | Merged upstream |
| **P20** | `c_local_only` | `.github/workflows/ci.yml` | 21 | low | none (CoreKit PR job, #51, and P25 offscreen tests) | Equivalent Apple-owned workflow |
| **P21** | `b_upstream_pr` | `pan/internal/queue/transfer_test.go` | 18 | low | upstream PR candidate (Windows transfer lifecycle test, #52) | Merged upstream |
| **P22** | `b_upstream_pr` | `app/fastdl.py`, `app/clip.py`, `android/app/src/main/python/bridge_clip.py` | 65 | low | upstream PR candidate for strict iOS range validation | Merged upstream |
| **P23** | `b_upstream_pr` | `pan/internal/queue/manager.go`, `pan/internal/queue/manager_test.go`, `pan/internal/queue/types.go`, new `pan/internal/queue/system_pause_test.go` | 310 | low | system-owned mobile pauses (A14) | Merged upstream |
| **P24** | `c_local_only` | new `app/task_cards.py`, `app/pan_ui.py`, `app/task_views.py`, `app/widgets.py` | 195 | medium | macOS opt-in `LD_DEFER_TASK_CARDS=1` (GUI wiring in P07, event dispatch in P18) | Native macOS task list or upstream equivalent |
| **P25** | `c_local_only` | new `app/task_viewport.py` | 205 | medium | macOS viewport behind P24 flag (integration in P07 and P24) | Native macOS list or upstream equivalent |
| **P24** | `c_local_only` | new `app/task_cards.py`, `app/pan_ui.py`, `app/task_views.py`, `app/widgets.py` | 185 | medium | macOS opt-in `LD_DEFER_TASK_CARDS=1` (GUI wiring in P07, event dispatch in P18) | Native macOS task list or upstream equivalent |
| **P26** | `b_upstream_pr` | `app/task_files.py`, `pan/internal/fsutil/publish_other.go`, `pan/internal/queue/manager.go` | 160 | low | A18 exclusive publication on unsupported volumes | Merged upstream |
| **P23** | `b_upstream_pr` | `pan/internal/queue/manager.go`, `pan/internal/queue/manager_test.go`, `pan/internal/queue/types.go`, new `pan/internal/queue/system_pause_test.go` | 315 | low | system-owned mobile pauses (A14) | Merged upstream |
| **P24** | `c_local_only` | new `app/task_cards.py`, `app/pan_ui.py`, `app/task_views.py`, `app/widgets.py` | 185 | medium | macOS opt-in `LD_DEFER_TASK_CARDS=1` (GUI wiring in P07, event dispatch in P18) | Native macOS task list or upstream equivalent |
| **P23** | `b_upstream_pr` | `pan/internal/queue/manager.go`, `pan/internal/queue/manager_test.go`, `pan/internal/queue/types.go`, new `pan/internal/queue/system_pause_test.go` | 325 | low | system-owned mobile pauses (A14) | Merged upstream |
| **P24** | `c_local_only` | new `app/task_cards.py`, `app/pan_ui.py`, `app/task_views.py`, `app/widgets.py` | 185 | medium | macOS opt-in `LD_DEFER_TASK_CARDS=1` (GUI wiring in P07, event dispatch in P18) | Native macOS task list or upstream equivalent |
| **P25** | `b_upstream_pr` | `pan/internal/engine/types.go`, `pan/internal/provider/torrent/workfiles.go`, `pan/internal/queue/torrent_files.go`, `pan/internal/queue/torrent_legacy_test.go` | 130 | low | A18 verified torrent identities | Merged upstream |

### P16 notes

The desktop manager reserves a name before starting gallery workers, checks post identity and file signatures on resume, and publishes exclusively even on explicit retries. P01 includes the manager changes because the checker assigns each file to one patch. The offline race probe lives in `apple/macos/tests/test_gallery_collision.py`.

### P15 notes

- The checker assigns each file to one patch. P15 includes the existing P01 executable suffix in `app/config.py`. Return that file to P01 if the import fix lands first.

### P14 notes

- The desktop call site (~12 lines in `app/core/manager.py`, `_download_extras`) is counted under P01, because the checker maps each file to one patch; P01's budget went from 60 to 75 for it.
- P14 grew from 420 to 530 with the #36 review fixes (lossless merge, fallbacks, sanitized logs); most of it is tests.
- `apple/shared/python_core_manifest.json` lists `danmaku_seg.py` next to the Android `syncPythonCore` entry so iOS bundles it.

### Optional Stability Refactor (Not Applied Locally)

- **P10** (`pan/cmd/pan-engine/main.go`): Prepared as a standalone patch in `apple/patches/upstream-prs/` to extract `Run(dataDir, downloadDir, appVersion string, in io.Reader, out io.Writer) error` so `ios/PanBridge/prepare_pan.py` no longer needs text-anchor patching. Kept at 0 diff locally until accepted upstream.

### Upstream v2.9 layout notes

- Upstream split `app/core.py` into `app/core/`: P01 `_EXE` lives in `core/options.py` and `core/manager.py`, P04 `DESKTOP` in `core/errors.py`.
- Upstream split `app/gui.py`: the sidebar margins and collapsed width (P07) are in `app/sidebar.py`, the `.app` relaunch in `app/update_mixin.py`. The macOS quit handling (`_QuitFilter`, `os._exit(0)` after `_shutdown()` for a system quit) stays in `app/gui.py`.
- `apple/macos/bootstrap.py` patches `APP_VERSION` in `app/update_mixin.py` and `reveal_in_explorer` in every module listed in `REVEAL_MODULES`; `apple/macos/tests/test_mac_port_contracts.py` fails if upstream binds either name somewhere new.
