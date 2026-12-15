"""macOS platform backend for upstream `app/browser.py`.

Moves all macOS-specific `/Applications` discovery, `/bin/ps` process listing,
`os.kill` termination, and Quartz `CGWindowListCopyWindowInfo` window tracking out of
upstream `app/browser.py`.
"""

from __future__ import annotations

import os
import signal
import subprocess

from apple.macos import mac_native

_MAC_APPS = (
    ("Edge", "Microsoft Edge"),
    ("Chrome", "Google Chrome"),
    ("Brave", "Brave Browser"),
)

_installed = False


class MacBrowserBackend:
    """Platform backend implementing the `app.browser.set_platform_backend` protocol."""

    def __init__(self) -> None:
        self.plain_seen: set[int] = set()

    def installed(self) -> list[tuple[str, str]]:
        found = (
            (name, os.path.join(root, f"{app}.app", "Contents", "MacOS", app))
            for name, app in _MAC_APPS
            for root in ("/Applications", os.path.expanduser("~/Applications"))
        )
        return list({name: (name, path) for name, path in reversed(list(found)) if os.path.isfile(path)}.values())[::-1]

    def kill_pid(self, pid: int, force: bool = False) -> None:
        try:
            os.kill(pid, signal.SIGKILL if force else signal.SIGTERM)
        except OSError:
            pass

    def profile_processes(self, profile_dir: str) -> list[tuple[int, bool]]:
        try:
            out = subprocess.run(
                ["/bin/ps", "-axww", "-o", "pid=,command="],
                capture_output=True,
                text=True,
                errors="replace",
                timeout=20,
            ).stdout
        except (OSError, subprocess.SubprocessError):
            return []
        mains = tuple(path + " " for _name, path in self.installed())
        rows: list[tuple[int, bool]] = []
        for line in out.split("\n"):
            pid, _, cmd = line.strip().partition(" ")
            if pid.isdigit() and f"--user-data-dir={profile_dir}" in cmd and f"{profile_dir}-page-" not in cmd:
                rows.append((int(pid), cmd.startswith(mains) and "--type=" not in cmd))
        return rows

    def on_open_plain(self) -> None:
        self.plain_seen.clear()

    def plain_open(self, main_pids: list[int]) -> bool:
        if not main_pids:
            return False
        every: set[int] = set()
        for pid in main_pids:
            shown, ids = mac_native.windows(pid)
            self.plain_seen.update(shown)
            every |= ids
        return not self.plain_seen or bool(self.plain_seen & every)


_backend = MacBrowserBackend()


def install() -> None:
    global _installed
    if _installed:
        return
    from app import browser

    browser.set_platform_backend(_backend)
    # Keep `_plain_seen` attribute alias for compatibility with existing test_mac.py checks.
    browser._plain_seen = _backend.plain_seen
    _installed = True
