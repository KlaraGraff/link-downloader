"""Keep a test build apart from the installed app: own data, download folder and defaults.

apple/ci/name_test_build.py marks the bundle of a test build with LDTestName. A release and a run from source
have no mark, so nothing here applies to them.
"""

from __future__ import annotations

from functools import lru_cache
import os
from pathlib import Path
import plistlib
import sys

FOLDER = "链接解析下载器 测试版"      # in Application Support and in Downloads


@lru_cache(maxsize=1)
def active() -> bool:
    if not getattr(sys, "frozen", False):
        return False
    try:
        info = plistlib.loads((Path(sys.executable).parent.parent / "Info.plist").read_bytes())
    except FileNotFoundError:
        return False
    return "LDTestName" in info


def data_base() -> str:
    """The parent of the VideoDownloader data folder. The keychain key and the instance lock follow it."""
    support = os.path.join(os.path.expanduser("~"), "Library", "Application Support")
    return os.path.join(support, FOLDER) if active() else support


def setting_defaults() -> list[tuple]:
    """Fields for bootstrap's Settings class. The global shortcut stays with the installed app."""
    if not active():
        return []
    downloads = os.path.join(os.path.expanduser("~"), "Downloads", FOLDER)
    return [("download_dir", str, downloads), ("hotkey", str, ""), ("check_app_update", bool, False)]


def player_id() -> str:
    return "io.github.linkdownloader.mac.test.player" if active() else "io.github.linkdownloader.mac.player"
