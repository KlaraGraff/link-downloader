"""macOS version metadata derived from upstream app/__init__.py and apple/version.json."""

from __future__ import annotations

import json
import pathlib
import sys

from app import APP_VERSION

_VERSION_JSON = pathlib.Path(__file__).resolve().parent.parent / "version.json"


def _load_meta() -> dict:
    try:
        return json.loads(_VERSION_JSON.read_text(encoding="utf-8"))
    except OSError:
        # When frozen inside PyInstaller bundle, version.json sits under _MEIPASS/apple/version.json
        base = pathlib.Path(getattr(sys, "_MEIPASS", ""))
        candidate = base / "apple" / "version.json"
        if candidate.is_file():
            return json.loads(candidate.read_text(encoding="utf-8"))
        return {}


_META = _load_meta()
APPLE_RELEASE: int = int(_META.get("apple_release", _META.get("mac_release", 1)))
MAC_RELEASE: int = APPLE_RELEASE  # legacy alias
FORK_REPO: str = str(_META.get("fork_repo") or "KlaraGraff/link-downloader")
UPSTREAM_REPO: str = str(_META.get("upstream_repo") or "MoyerZhang-Claude/link-downloader")
DISPLAY_VERSION: str = f"{APP_VERSION}-apple.{APPLE_RELEASE}" if sys.platform == "darwin" else APP_VERSION
