# P05: Add pluggable platform backend hook in `app/browser.py`

## Proposed PR Title
`refactor(browser): add optional platform backend hook for non-Windows desktop ports`

## Description
`app/browser.py` currently mixes platform-agnostic Chromium/CDP logic with Windows-specific discovery (`winreg`), process inspection (PowerShell `Win32_Process`), and termination (`taskkill`).

This patch adds an optional `set_platform_backend(backend)` hook and routes termination through `_kill_pid(pid, force=False)`. When no backend is registered (`_platform is None`, the default), Windows behavior is 100% identical to upstream. Downstream ports can register a backend object implementing `installed()`, `kill_pid(pid, force=False)`, `profile_processes(profile_dir)`, `on_open_plain()`, and `plain_open(main_pids)` without modifying `app/browser.py`.
