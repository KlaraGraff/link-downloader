"""Bookshelf calls for the iPhone app. `ios_bridge.DISPATCH` takes over the entries of `DISPATCH` below."""

from __future__ import annotations

import json
from typing import Any


def _bridge() -> Any:
    import ios_bridge  # at call time: ios_bridge imports this module

    return ios_bridge._ensure_bridge()


def _fn_fanqie_shelf(args: dict[str, Any]) -> Any:
    """{account, books, skipped}, or {error, login, verify}."""
    return json.loads(_bridge().fanqie_shelf(bool(args.get("refresh"))))


def _fn_fanqie_shelf_current(args: dict[str, Any]) -> Any:
    """Is the login that the shelf was read with still the saved one?"""
    return {"current": bool(_bridge().fanqie_shelf_current(str(args.get("account") or "")))}


DISPATCH = {
    "fanqie_shelf": _fn_fanqie_shelf,
    "fanqie_shelf_current": _fn_fanqie_shelf_current,
}
