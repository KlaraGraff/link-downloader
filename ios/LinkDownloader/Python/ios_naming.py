"""Facts for the file name builder on iOS. The rules themselves are in CoreKit (FileNaming.swift)."""

from __future__ import annotations

from typing import Any


def naming_facts(args: dict[str, Any]) -> dict[str, str]:
    """What a file name can contain besides the title and quality. `episode` is the number the episode picker
    gave this card; a single link gets the number of its own collection, as on Android."""
    import parse_results  # type: ignore[import-not-found]
    from app import collection

    key = str(args.get("key") or "")
    info, _ = parse_results.video(key)
    if not info:
        return {}
    return {
        **parse_results.file_info(info),
        "episode": collection.current_episode(info, parse_results.collection(key), str(args.get("episode") or "")) or "",
    }
