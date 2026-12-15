# Prepared Upstream PR Patches (Not Sent)

These standalone, platform-neutral patches are generated against `upstream/main` (`55027f1`, `v2.8.1`).
Per Q4, **no PRs have been opened and nothing has been pushed to upstream**. Each patch applies cleanly with `git apply --check` against `upstream/main` and introduces zero Apple-specific dependencies or maintenance burden.

| Patch | README | Target Files | Purpose |
| --- | --- | --- | --- |
| [P01-cross-platform-exe-suffix.patch](P01-cross-platform-exe-suffix.patch) | [README](P01-cross-platform-exe-suffix.README.md) | `app/config.py`, `app/danmaku.py`, `app/gif.py`, `app/library_ui.py`, `tools/test_core_offline.py` | Use `'.exe' if os.name == 'nt' else ''` for ffmpeg/ffprobe and expose `DANMAKU_FONT` constant |
| [P02-pan-ios-runtime-goos.patch](P02-pan-ios-runtime-goos.patch) | [README](P02-pan-ios-runtime-goos.README.md) | `pan/internal/provider/telegram/telegram.go`, `pan/internal/provider/torrent/torrent.go` | Add `runtime.GOOS == "ios"` alongside existing `android`/`darwin` cases |
| [P03-r2-release-fork-guard.patch](P03-r2-release-fork-guard.patch) | [README](P03-r2-release-fork-guard.README.md) | `.github/workflows/r2-release.yml` | Guard R2 upload job by `github.repository` so GPL forks do not fail releases |
| [P04-platform-neutral-hooks.patch](P04-platform-neutral-hooks.patch) | [README](P04-platform-neutral-hooks.README.md) | `app/core.py`, `app/pan.py`, `app/runtime_update.py`, `app/theme.py` | Small platform-neutral hooks & constants (zero platform-specific logic) |
| [P05-browser-platform-backend-hook.patch](P05-browser-platform-backend-hook.patch) | [README](P05-browser-platform-backend-hook.README.md) | `app/browser.py` | Pluggable `set_platform_backend` / `_kill_pid` hook preserving Windows default |
| [P10-pan-engine-run-entrypoint.patch](P10-pan-engine-run-entrypoint.patch) | [README](P10-pan-engine-run-entrypoint.README.md) | `pan/cmd/pan-engine/main.go` | Extract `Run(dataDir, downloadDir, appVersion, stdin, stdout) error` from `main()` |
