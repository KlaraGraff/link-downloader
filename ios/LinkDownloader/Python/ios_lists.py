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


def _fn_collection_more(args: dict[str, Any]) -> Any:
    """One more page: {entries, posts}. Nothing is kept until the app says that it still wants the page."""
    return json.loads(_bridge().collection_more(
        str(args.get("key") or ""), str(args.get("source") or ""), json.dumps(args.get("cursor") or {}),
        "\n".join(str(row) for row in args.get("seen") or ())))


def _fn_accept_sources(args: dict[str, Any]) -> Any:
    return {"sources": json.loads(_bridge().accept_sources(
        str(args.get("key") or ""), str(args.get("source") or ""), json.dumps(args.get("items") or [])))}


def _fn_accept_series_page(args: dict[str, Any]) -> Any:
    return {"accepted": bool(_bridge().accept_series_page(
        str(args.get("key") or ""), str(args.get("source") or ""), args.get("previous"), json.dumps(args.get("page") or {})))}


DISPATCH = {
    "fanqie_shelf": _fn_fanqie_shelf,
    "fanqie_shelf_current": _fn_fanqie_shelf_current,
    "collection_more": _fn_collection_more,
    "accept_sources": _fn_accept_sources,
    "accept_series_page": _fn_accept_series_page,
    "douyin_favorites": lambda _args: json.loads(_bridge().douyin_favorites()),
    "verify_douyin_favorites": lambda args: json.loads(_bridge().verify_douyin_favorites(str(args.get("key") or ""))),
    "human_check_done": lambda args: json.loads(_bridge().verified(
        str(args.get("site") or ""), json.dumps(args.get("cookies") or {}), str(args.get("page") or ""))),
    "import_ks_catalog": lambda args: json.loads(_bridge().import_ks_catalog(str(args.get("text") or ""))),
}
