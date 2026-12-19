# Upstream Patch Registry (`PATCHES.md`)

Machine-checked counterpart: [patches.json](patches.json), enforced by [check_upstream_boundary.py](check_upstream_boundary.py).

Any modification to files that exist in the synced upstream tag (`base_ref` in `patches.json`, now `v2.9.2`; bump it with each sync) **must** be registered here. New files outside `apple/` / `ios/` must be listed under a patch too. All Apple-specific code belongs under `apple/` or `ios/`.

## Registered Patches (26 Upstream Files + 2 added, base v2.9.2)

| ID | Category | Upstream Files | Budget (lines) | Conflict Risk | Upstream PR Status | Removal Condition |
| :-: | :-: | --- | ---: | :-: | :-: | --- |
| **P01** | `b_upstream_pr` | `app/config.py`, `app/core/manager.py`, `app/core/options.py`, `app/danmaku.py`, `app/gif.py`, `app/library_ui.py`, `tools/testkit.py`, `tools/offline/media.py`, `tools/offline/updates.py` | 60 | low | prepared locally (`upstream-prs/`) | Merged upstream |
| **P02** | `b_upstream_pr` | `pan/internal/provider/telegram/telegram.go`, `pan/internal/provider/torrent/torrent.go` | 6 | low | prepared locally (`upstream-prs/`) | Merged upstream (`pan/` → 0 diff) |
| **P03** | `b_upstream_pr` | `.github/workflows/r2-release.yml` | 5 | low | prepared locally (`upstream-prs/`) | Merged upstream |
| **P04** | `b_upstream_pr` | `app/core/errors.py`, `app/pan.py`, `app/runtime_update.py`, `app/theme.py` | 52 | medium | prepared locally (`upstream-prs/`) | Hooks merged upstream |
| **P05** | `b_upstream_pr` | `app/browser.py` | 38 | medium | prepared locally (`upstream-prs/`) | Hook merged upstream |
| **P06** | `c_local_only` | `README.md` | 10 | low | none (fork notice) | Permanent |
| **P07** | `c_local_only` | `app/gui.py`, `app/sidebar.py`, `app/update_mixin.py` | 65 | high | none (PySide6 macOS UI) | Stage 2 native SwiftUI macOS |
| **P08** | `c_local_only` | `app/titlebar.py` | 42 | low | none (PySide6 macOS UI) | Stage 2 native SwiftUI macOS |
| **P09** | `c_local_only` | `app/settings_dialog.py` | 22 | medium | none (PySide6 macOS UI) | Stage 2 native SwiftUI macOS |
| **P11** | `c_local_only` | `tools/test_app_update.py`, `tools/offline/__init__.py` | 16 | low | none (test isolation guard) | Upstream adopts equivalent isolation |
| **P12** | `b_upstream_pr` | `pan/internal/fsutil/rename_other.go`, new `rename_darwin.go` + `rename_darwin_test.go` | 110 | low | not prepared yet | Merged upstream |
| **P13** | `b_upstream_pr` | `app/page_sniff.py`, `app/sniffer.py`, `tools/offline/login.py` | 200 | medium | not prepared yet (upstream PR candidate: platform-neutral sniff fixes) | Merged upstream |

### Optional Stability Refactor (Not Applied Locally)

- **P10** (`pan/cmd/pan-engine/main.go`): Prepared as a standalone patch in `apple/patches/upstream-prs/` to extract `Run(dataDir, downloadDir, appVersion string, in io.Reader, out io.Writer) error` so `ios/PanBridge/prepare_pan.py` no longer needs text-anchor patching. Kept at 0 diff locally until accepted upstream.

### Upstream v2.9 layout notes

- Upstream split `app/core.py` into `app/core/`: P01 `_EXE` lives in `core/options.py` and `core/manager.py`, P04 `DESKTOP` in `core/errors.py`.
- Upstream split `app/gui.py`: the sidebar margins and collapsed width (P07) are in `app/sidebar.py`, the `.app` relaunch in `app/update_mixin.py`. The macOS quit handling (`_QuitFilter`, `os._exit(0)` after `_shutdown()` for a system quit) stays in `app/gui.py`.
- `apple/macos/bootstrap.py` patches `APP_VERSION` in `app/update_mixin.py` and `reveal_in_explorer` in every module listed in `REVEAL_MODULES`; `apple/macos/tests/test_mac_port_contracts.py` fails if upstream binds either name somewhere new.
