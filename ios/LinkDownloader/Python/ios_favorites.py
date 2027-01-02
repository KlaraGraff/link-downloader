"""Favourites for the iPhone app. Storage and its rules are upstream's `app/favorites.py`, shared with Windows and Android.

`favorites(args)` takes the upstream request (`op` and its fields). `check` differs: it lists the cards on screen as
`{"url", "sheet", "source"}`, and the answer holds one `[link, saved]` pair for each, in the same order. `link` is the
address to keep, empty when the card must not be kept. `saved` is the address already kept for it, or empty.
"""

from __future__ import annotations

import json
import re
from typing import Any
from urllib.parse import parse_qs, unquote, urlsplit

_BILI_FOLDER = re.compile(r"/(?:medialist/(?:detail|play)/|list/)ml(\d+)", re.I)


def _only_mine(url: str, sheet: str, source: str) -> bool:
    """Whether a list card shows something only its owner can see. `source` is the list chosen on that card."""
    import parse_results
    from app import pixiv_lists, result_store

    col = parse_results.collection(sheet)
    if not col or col.get("private"):
        return True
    source = source or str(col.get("source") or "")
    hidden = {s.get("key") for s in col.get("sources") or () if result_store.secret(s)}
    if source in hidden or source == "watchlater" or pixiv_lists.is_private_tab(source.partition(":")[2].partition(":")[2]):
        return True
    parts = urlsplit(url)
    found = _BILI_FOLDER.match(unquote(parts.path))
    folder = found[1] if found else parse_qs(parts.query).get("fid", [""])[0]
    return bool(folder) and f"fav:{folder}" in hidden


def _link(card: dict[str, Any]) -> str:
    from app.favorites import favorite_url

    url = favorite_url(str(card.get("url") or "").strip())
    sheet = str(card.get("sheet") or "")
    return "" if url and sheet and _only_mine(url, sheet, str(card.get("source") or "")) else url


def favorites(args: dict[str, Any]) -> dict[str, Any]:
    import android_bridge

    request = dict(args)
    cards = request.pop("check", None)
    links = [_link(card) for card in cards or ()]
    if cards is not None:
        request["check"] = [link for link in links if link]
    reply = json.loads(android_bridge.favorites(json.dumps(request)))
    if "checked" in reply:
        reply["checked"] = [[link, reply["checked"].get(link, "")] for link in links]
    return reply
