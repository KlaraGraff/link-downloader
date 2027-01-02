"""Picture options of the iPhone app: smaller copies, and the files behind a Live Photo."""

from __future__ import annotations

from collections.abc import Callable
from typing import Any


def install(bridge_download: Any, host_call: Callable[[str, dict[str, Any]], dict[str, Any]]) -> None:
    """Lets the shared gallery download shrink pictures with ImageIO in place of Android's decoder."""
    if hasattr(bridge_download._compact_image, "shared"):
        return
    shared = bridge_download._compact_image

    def encode(src: str, dest: str, _jpeg: bool, compact: bool) -> bool:
        return compact and bool(host_call("picture.encode", {"src": src, "dest": dest}).get("ok"))

    def compact_image(path: str, *, jpeg: bool = False, compact: bool = True) -> str:
        # ImageIO reads WebP but cannot write it, so every smaller copy here is a JPEG.
        return shared(path, jpeg=True, compact=compact)

    compact_image.shared = shared  # type: ignore[attr-defined]
    bridge_download._encode_image = encode
    bridge_download._compact_image = compact_image


def pair_up(jobs: list, files: list, keep_image: bool, keep_video: bool) -> tuple[list, list, list]:
    """(kept, pairs, standalone): `kept` and `standalone` hold (item number, path), `pairs` the Live Photos.

    A photo or clip inside a Live Photo is also saved by itself only when the user asked for it."""
    kept = [(job[0], path) for job, path in zip(jobs, files) if path]
    photos = {job[0]: path for job, path in zip(jobs, files) if path and not job[4]}
    clips = {job[0]: path for job, path in zip(jobs, files) if path and job[4] and job[0] in photos}
    pairs = [{"photo": photos[n], "video": clip} for n, clip in clips.items()]
    hidden = set() if keep_image else {photos[n] for n in clips}
    hidden |= set() if keep_video else set(clips.values())
    return kept, pairs, [(n, path) for n, path in kept if path not in hidden]


def renamed(kept: list, after: list[str], pairs: list[dict[str, str]], files: list[str]) -> tuple[list, list]:
    """The pairs and single files under their final names: shrinking a picture replaces it after the pairs are made.

    Each pair also gets its item number."""
    names = dict(zip((path for _n, path in kept), after)) if len(kept) == len(after) else {}
    number = {path: n for n, path in kept}
    return ([{"photo": names.get(pair["photo"], pair["photo"]), "video": pair["video"], "number": number[pair["photo"]]}
             for pair in pairs], [names.get(path, path) for path in files])
