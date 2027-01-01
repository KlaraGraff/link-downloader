"""Fork release checker for Apple platforms (combined macOS DMG + iOS IPA / AltStore).

Keeps upstream `app/app_update.py` completely untouched while checking
`KlaraGraff/link-downloader` combined Apple releases (`v*-apple.*`) as well as
legacy macOS (`v*-mac.*`) and iOS (`v*-ios.*` / `ios-v*`) releases.
"""

from __future__ import annotations

import json
import pathlib
import re
import sys
import urllib.request
from typing import Any

from app import APP_VERSION, app_update

_VERSION_JSON = pathlib.Path(__file__).resolve().parent.parent / "version.json"


def _load_meta() -> dict[str, Any]:
    try:
        return json.loads(_VERSION_JSON.read_text(encoding="utf-8"))
    except OSError:
        base = pathlib.Path(getattr(sys, "_MEIPASS", ""))
        candidate = base / "apple" / "version.json"
        if candidate.is_file():
            return json.loads(candidate.read_text(encoding="utf-8"))
        return {}


_META = _load_meta()
UPSTREAM_REPO = str(_META.get("upstream_repo") or "MoyerZhang-Claude/link-downloader")
FORK_REPO = str(_META.get("fork_repo") or "KlaraGraff/link-downloader")
APPLE_RELEASE = int(_META.get("apple_release", _META.get("mac_release", 1)))
MAC_RELEASE = APPLE_RELEASE  # legacy alias
IOS_BUILD = int(_META.get("ios_build", APPLE_RELEASE))  # legacy alias

APPLE_PLATFORMS = ("macos", "ios")

_ASSET = {
    "macos": re.compile(
        r"^LinkDownloader-(\d+(?:\.\d+)*(?:-(?:apple|mac)\.\d+)?)-macos-arm64\.dmg$",
        re.I,
    ),
    "ios": re.compile(
        r"^LinkDownloader-(\d+(?:\.\d+)*(?:-(?:apple|ios)\.\d+)?)(?:-ios)?(?:-unsigned)?\.ipa$",
        re.I,
    ),
}
_MAC_FALLBACK_DMG = re.compile(r"^LinkDownloader(?:-[A-Za-z0-9._-]+)?-macos-arm64\.dmg$", re.I)
_IOS_FALLBACK_IPA = re.compile(r"^LinkDownloader(?:-[A-Za-z0-9._-]+)?\.ipa$", re.I)

_PLATFORM_TAGS = {
    "windows": ("电脑版", "Windows", "PC", "桌面版"),
    "android": ("安卓版", "Android", "手机版"),
    "macos": ("Mac 版", "macOS", "Mac", "Apple 版", "Apple"),
    "ios": ("iOS 版", "iOS", "iPhone", "Apple 版", "Apple"),
}
_APPLE_SUFFIX = re.compile(r"-(?:apple|mac|ios)\.(\d+)\b", re.I)
_TAG_PREFIX = re.compile(r"^(?:ios-|mac-|apple-)?v", re.I)


def repo_for(platform: str | None = None) -> str:
    if platform in APPLE_PLATFORMS:
        return FORK_REPO
    if platform in ("windows", "android"):
        return UPSTREAM_REPO
    return FORK_REPO if sys.platform == "darwin" else UPSTREAM_REPO


def releases_page_for(platform: str | None = None) -> str:
    return f"https://github.com/{repo_for(platform)}/releases/latest"


def api_url_for(platform: str | None = None) -> str:
    return f"https://api.github.com/repos/{repo_for(platform)}/releases/latest"


def current_version(platform: str | None = None) -> str:
    if platform in APPLE_PLATFORMS or (platform is None and sys.platform == "darwin"):
        return f"{APP_VERSION}-apple.{APPLE_RELEASE}"
    return APP_VERSION


def norm_version(v: str | None) -> tuple[tuple[int, ...], int]:
    """Compare semantic base version plus optional -apple.N / -mac.N / -ios.N suffix."""
    s = v or ""
    m = _APPLE_SUFFIX.search(s)
    base = s[: m.start()] if m else s
    nums = tuple(int(x) for x in re.findall(r"\d+", base))
    return (nums, int(m.group(1)) if m else 0)


def parse_notes(body: str | None, platform: str) -> list[dict[str, Any]]:
    """Parse release notes sections with macOS / iOS platform tag filtering."""
    if platform not in APPLE_PLATFORMS:
        return app_update.parse_notes(body, platform)
    if not body:
        return []
    m = re.search(r"(?m)^##\s+更新内容\s*$", body)
    part = body[m.end():] if m else body
    nxt = re.search(r"(?m)^##\s+\S", part)
    if nxt:
        part = part[: nxt.start()]

    mine = {t.lower() for t in _PLATFORM_TAGS[platform]}
    others = {t.lower() for k, ts in _PLATFORM_TAGS.items() if k != platform for t in ts}
    groups: dict[str, list[str]] = {}
    cur = ""
    plain: list[str] = []

    def add_line(target: list[str], raw: str) -> bool:
        """False when the line is for another platform."""
        item = raw.strip()
        if not item:
            return True
        tm = re.match(r"^\[([^\]]+)\]\s*(.*)$", item)
        if tm:
            tag = tm.group(1).strip().lower()
            rest = tm.group(2).strip()
            if tag in mine:
                target.append(rest)
            elif tag in others:
                return False
            else:
                target.append(item)
        else:
            target.append(item)
        return True

    skip_section = skip_item = False
    for line in part.splitlines():
        hm = re.match(r"^###\s+(.+?)\s*$", line)
        if hm:
            cur = hm.group(1).strip()
            # "### Mac 版新功能" is for one platform only. "### Mac 和 iOS 都有" names both.
            low = cur.lower()
            skip_section = low.startswith(tuple(others)) and not any(t in low for t in mine)
            skip_item = False
            if not skip_section:
                groups.setdefault(cur, [])
            continue
        if skip_section:
            continue
        bm = re.match(r"^\s*[-*•]\s+(.*)$", line)
        if bm:
            skip_item = not add_line(groups[cur] if cur else plain, bm.group(1))
        elif line.strip():
            if skip_item and line[0].isspace():     # the rest of an item for another platform
                continue
            target = groups[cur] if cur else plain
            if target and re.match(r"^\s{2,}\S", line):
                target[-1] = target[-1] + " " + line.strip()
            elif not cur:
                skip_item = not add_line(plain, line)

    if groups:
        ordered = [g for g in app_update.GROUPS if g in groups and groups[g]]
        extra = [g for g in groups if g not in app_update.GROUPS and groups[g]]
        return [{"title": g, "items": groups[g]} for g in (*ordered, *extra)]
    return [{"title": "", "items": plain}] if plain else []


def _extract_tag_version(data: dict[str, Any]) -> str:
    raw = (data.get("tag_name") or "").strip()
    return _TAG_PREFIX.sub("", raw)


def parse_release(data: dict[str, Any], platform: str, current: str | None = None) -> dict[str, Any] | None:
    """Parse a GitHub Release API dict for `platform` and return update info if newer than `current`."""
    if platform not in APPLE_PLATFORMS:
        return app_update.parse_release(data, platform, current or APP_VERSION)

    if current is None:
        current = current_version(platform)
    rx = _ASSET[platform]
    tag = _extract_tag_version(data)
    best: str | None = None
    asset: dict[str, Any] | None = None

    for a in data.get("assets") or []:
        name = a.get("name") or ""
        m = rx.match(name)
        v: str | None = None
        if m:
            v = m.group(1)
            if tag and norm_version(tag)[0] == norm_version(v)[0]:
                if norm_version(tag) > norm_version(v) or (
                    norm_version(tag) == norm_version(v) and "-apple." in tag.lower()
                ):
                    v = tag
        elif platform == "macos" and _MAC_FALLBACK_DMG.match(name) and tag and norm_version(tag)[0]:
            v = tag
        elif platform == "ios" and _IOS_FALLBACK_IPA.match(name) and tag and norm_version(tag)[0]:
            v = tag
        if not v:
            continue
        if best is None or norm_version(v) > norm_version(best):
            best, asset = v, a

    if not asset or not best or norm_version(best) <= norm_version(current):
        return None

    digest = asset.get("digest") or ""
    body = data.get("body") or ""
    return {
        "version": best,
        "page": data.get("html_url") or releases_page_for(platform),
        "download": asset.get("browser_download_url") or "",
        "notes": body[:4000],
        "sections": parse_notes(body, platform),
        "published": data.get("published_at") or "",
        "size": int(asset.get("size") or 0),
        "digest": digest[7:].lower() if digest.startswith("sha256:") else "",
        "name": asset["name"],
        "mirror": "",
        "mirror_zip": "",
    }


def _opener(proxy: str = ""):
    return app_update._opener(proxy)


def check(platform: str, current: str | None = None, timeout: int = 10, proxy: str = "") -> dict[str, Any] | None:
    """Check GitHub Releases for `platform`. Uses KlaraGraff fork for macOS/iOS."""
    if platform not in APPLE_PLATFORMS:
        return app_update.check(platform, current or APP_VERSION, timeout=timeout, proxy=proxy)

    req = urllib.request.Request(
        api_url_for(platform),
        headers={
            "User-Agent": "LinkDownloader-update-check",
            "Accept": "application/vnd.github+json",
        },
    )
    with _opener(proxy).open(req, timeout=timeout) as r:
        data = json.load(r)
    if isinstance(data, list):
        best_rel = None
        for entry in data:
            if not isinstance(entry, dict) or entry.get("draft"):
                continue
            rel = parse_release(entry, platform, current)
            if rel and (best_rel is None or norm_version(rel["version"]) > norm_version(best_rel["version"])):
                best_rel = rel
        return best_rel
    return parse_release(data, platform, current)
