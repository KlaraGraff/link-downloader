# P01: Use platform-appropriate executable suffix for ffmpeg/ffprobe and expose `DANMAKU_FONT`

## Proposed PR Title
`chore: use '.exe' executable suffix only on Windows for ffmpeg/ffprobe and expose DANMAKU_FONT`

## Description
Several helper modules and offline tests currently hardcode `ffmpeg.exe` and `ffprobe.exe`, which causes POSIX environments (including the upstream `ubuntu-latest` CI runner) to skip ffmpeg-dependent tests and prevents downstream POSIX ports from locating bundled binaries without patching each call site.

This patch:
- Replaces hardcoded `'ffmpeg.exe'` / `'ffprobe.exe'` with `'.exe' if os.name == 'nt' else ''` in `app/config.py`, `app/danmaku.py`, `app/gif.py`, `app/library_ui.py`, and `tools/test_core_offline.py`.
- Extracts the default danmaku font `'Microsoft YaHei'` into a module-level constant `DANMAKU_FONT` in `app/danmaku.py` so callers can override it cleanly without modifying `to_ass()`.

Windows behavior is 100% unchanged. Pure Python stdlib only, zero new dependencies.
