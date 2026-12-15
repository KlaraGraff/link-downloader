"""Distribution compliance policy for Apple platforms (App Review 2.5.2).

Variants:
- direct (macOS default): GitHub/website DMG — online core_update, runtime_update, and app update check allowed.
- sideload (iOS default): AltStore / SideStore / self-signed IPA — online core_update and fork app update check allowed.
- testflight (iOS App Store Connect / TestFlight): online core_update, runtime_update, and sideload app update check disabled.
- mas (macOS App Store, reserved): same restrictions as testflight.
"""

from __future__ import annotations

import os
import sys

RESTRICTED_DISTRIBUTIONS = frozenset({"testflight", "mas"})
KNOWN_DISTRIBUTIONS = frozenset({"direct", "sideload", "testflight", "mas"})


def distribution() -> str:
    """Resolve active distribution variant from environment."""
    if os.environ.get("LD_DISABLE_CORE_UPDATE") == "1":
        raw = (os.environ.get("LD_DISTRIBUTION") or "").strip().lower()
        return raw if raw in RESTRICTED_DISTRIBUTIONS else "testflight"
    raw = (os.environ.get("LD_DISTRIBUTION") or "").strip().lower()
    if raw in KNOWN_DISTRIBUTIONS:
        return raw
    return "direct" if sys.platform == "darwin" else "sideload"


def allows_core_update(dist: str | None = None) -> bool:
    """Whether online yt-dlp / yt-dlp-ejs override download & loading is permitted."""
    if os.environ.get("LD_DISABLE_CORE_UPDATE") == "1":
        return False
    resolved = (dist or distribution()).strip().lower()
    return resolved not in RESTRICTED_DISTRIBUTIONS


def allows_runtime_update(dist: str | None = None) -> bool:
    """Whether downloading external JS runtimes (Deno) is permitted."""
    return allows_core_update(dist)


def allows_app_update_check(dist: str | None = None) -> bool:
    """Whether in-app fork release check is shown/enabled (hidden in TestFlight / MAS)."""
    return allows_core_update(dist)


def enforce_core_update_disabled(core_update_module) -> bool:
    """No-op core_update.install_override when policy forbids dynamic code updates.

    Returns True if core_update was disabled.
    """
    if allows_core_update():
        return False
    core_update_module.install_override = lambda: False
    return True
