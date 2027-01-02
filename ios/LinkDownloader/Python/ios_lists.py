"""Bookshelf and list calls for the iPhone app. `ios_bridge.DISPATCH` takes over the entries of `DISPATCH` below."""

from __future__ import annotations

import json
from typing import Any


def _bridge() -> Any:
    import ios_bridge  # at call time: ios_bridge imports this module

    return ios_bridge._ensure_bridge()


class PostsPages:
    """The web pages that lists are read from. The app keeps them open by key, as Android's PageFetcher does."""

    @staticmethod
    def _call(kind: str, **payload: str) -> dict[str, Any]:
        import ios_bridge

        return ios_bridge._host_call(f"posts.{kind}", payload)

    def openPosts(self, key: str, url: str, observer: str, login: str) -> bool:
        return self._call("open", key=key, url=url, observer=observer, login=login).get("ok") is True

    def readPosts(self, key: str, script: str) -> str:
        return str(self._call("read", key=key, script=script).get("text") or "")

    def verifyFavoriteLogin(self, key: str) -> bool:
        return self._call("verify", key=key).get("ok") is True

    def closePosts(self, key: str) -> None:
        self._call("close", key=key)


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
