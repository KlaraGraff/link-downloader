# Upstream Patch Registry (`PATCHES.md`)

Machine-checked counterpart: [patches.json](patches.json), enforced by [check_upstream_boundary.py](check_upstream_boundary.py).

Any modification to files that exist on `upstream/main` **must** be registered here. All Apple-specific code belongs under `apple/` or `ios/`.

## Registered Patches (Target 17 Upstream Files)

| ID | Category | Upstream Files | Budget (lines) | Conflict Risk | Upstream PR Status | Removal Condition |
| :-: | :-: | --- | ---: | :-: | :-: | --- |
| **P01** | `b_upstream_pr` | `app/config.py`, `app/danmaku.py`, `app/gif.py`, `app/library_ui.py`, `tools/test_core_offline.py` | 55 | low | prepared locally (`upstream-prs/`) | Merged upstream |
| **P02** | `b_upstream_pr` | `pan/internal/provider/telegram/telegram.go`, `pan/internal/provider/torrent/torrent.go` | 6 | low | prepared locally (`upstream-prs/`) | Merged upstream (`pan/` → 0 diff) |
| **P03** | `b_upstream_pr` | `.github/workflows/r2-release.yml` | 5 | low | prepared locally (`upstream-prs/`) | Merged upstream |
| **P04** | `b_upstream_pr` | `app/core.py`, `app/pan.py`, `app/runtime_update.py`, `app/theme.py` | 50 | medium | prepared locally (`upstream-prs/`) | Hooks merged upstream |
| **P05** | `b_upstream_pr` | `app/browser.py` | 35 | medium | prepared locally (`upstream-prs/`) | Hook merged upstream |
| **P06** | `c_local_only` | `README.md` | 10 | low | none (fork notice) | Permanent |
| **P07** | `c_local_only` | `app/gui.py` | 75 | high | none (PySide6 macOS UI) | Stage 2 native SwiftUI macOS |
| **P08** | `c_local_only` | `app/titlebar.py` | 45 | low | none (PySide6 macOS UI) | Stage 2 native SwiftUI macOS |
| **P09** | `c_local_only` | `app/settings_dialog.py` | 35 | medium | none (PySide6 macOS UI) | Stage 2 native SwiftUI macOS |

### Optional Stability Refactor (Not Applied Locally)

- **P10** (`pan/cmd/pan-engine/main.go`): Prepared as a standalone patch in `apple/patches/upstream-prs/` to extract `Run(dataDir, downloadDir, appVersion string, in io.Reader, out io.Writer) error` so `ios/PanBridge/prepare_pan.py` no longer needs text-anchor patching. Kept at 0 diff locally until accepted upstream.
