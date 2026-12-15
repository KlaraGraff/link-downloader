# P04: Add platform-neutral hooks and constants in core, pan, runtime_update, and theme

## Proposed PR Title
`refactor: add platform-neutral hooks and font/executable constants in core, pan, runtime_update, and theme`

## Description
Downstream GPL-3.0 desktop ports currently have to patch multiple lines inside `app/core.py`, `app/pan.py`, `app/runtime_update.py`, and `app/theme.py` just to inject custom environment variables, executable names, JS runtime asset names, or system fallback fonts.

This patch introduces minimal, platform-neutral hooks and constants with **zero** non-Windows business logic:
- `app/core.py`: module-level `DESKTOP = os.name == 'nt'` and `_EXE = '.exe' if os.name == 'nt' else ''`.
- `app/pan.py`: `_EXE` suffix and optional `_extra_env` callback (default `None`) passed to `subprocess.Popen(..., env=env)`.
- `app/runtime_update.py`: `_EXE` suffix, `os.chmod(tmp_exe, 0o755)`, and optional `_asset_resolver` / `_supported_check` hooks (default `None`, preserving Windows behavior).
- `app/theme.py`: module-level `DEFAULT_LATIN`, `DEFAULT_SANS`, and `MONO` constants defaulting to `'Segoe UI'`, `'Microsoft YaHei UI'`, and `'Consolas'`.

All defaults preserve existing Windows and Android behavior identically.
