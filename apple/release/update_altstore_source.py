#!/usr/bin/env python3
"""Update ios/altstore-source.json for a combined Apple GitHub Release.

Prepends (or updates in-place) a version entry pointing at:
  https://github.com/<fork_repo>/releases/download/v<ver>-apple.<N>/LinkDownloader-<ver>-ios.<N>-unsigned.ipa

Existing historical version entries (such as the initial ios-v2.8.1 release)
are preserved untouched so installed AltStore / SideStore users retain valid
version history.
"""

from __future__ import annotations

import argparse
import datetime
import json
import pathlib
import plistlib
import re
import sys
from typing import Any
from urllib.parse import quote, urlsplit, urlunsplit

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent.parent
DEFAULT_SOURCE = REPO_ROOT / "ios" / "altstore-source.json"
DEFAULT_VERSION_JSON = REPO_ROOT / "apple" / "version.json"
DEFAULT_APP_INIT = REPO_ROOT / "app" / "__init__.py"


def read_apple_meta(
    version_json: pathlib.Path = DEFAULT_VERSION_JSON,
    app_init: pathlib.Path = DEFAULT_APP_INIT,
) -> tuple[str, int, str]:
    """Return (app_version, apple_release, fork_repo)."""
    meta = json.loads(version_json.read_text(encoding="utf-8"))
    apple_release = int(meta.get("apple_release", meta.get("mac_release", 1)))
    fork_repo = str(meta.get("fork_repo") or "KlaraGraff/link-downloader")
    app_ver = ""
    if app_init.is_file():
        m = re.search(r"^APP_VERSION\s*=\s*['\"]([^'\"]+)['\"]", app_init.read_text(encoding="utf-8"), re.M)
        if m:
            app_ver = m.group(1)
    return app_ver, apple_release, fork_repo


def combined_tag(version: str, apple_release: int) -> str:
    return f"v{version}-apple.{apple_release}"


def combined_ipa_name(version: str, apple_release: int) -> str:
    return f"LinkDownloader-{version}-ios.{apple_release}-unsigned.ipa"


def combined_ipa_url(repo: str, version: str, apple_release: int) -> str:
    tag = combined_tag(version, apple_release)
    name = combined_ipa_name(version, apple_release)
    return f"https://github.com/{repo}/releases/download/{tag}/{name}"


def percent_encode_url(url: str) -> str:
    """Percent-encode non-ASCII characters in URL path/query/fragment without double-encoding."""
    parts = urlsplit(url)
    path = quote(parts.path, safe="/:@!$&'()*+,;=-._~%")
    query = quote(parts.query, safe="=&/:@!$'()*+,;?-._~%")
    fragment = quote(parts.fragment, safe="/:@!$&'()*+,;=?-._~%")
    return urlunsplit((parts.scheme, parts.netloc, path, query, fragment))


def update_source_dict(
    data: dict[str, Any],
    *,
    version: str,
    apple_release: int,
    size: int,
    repo: str = "KlaraGraff/link-downloader",
    min_os: str = "17.0",
    display_name: str | None = None,
    bundle_id: str | None = None,
    date_str: str | None = None,
    notes: str | None = None,
    ios_build: str | None = None,
) -> dict[str, Any]:
    """Return an updated copy of the AltStore source dict, preserving older versions."""
    result = json.loads(json.dumps(data))
    apps = result.get("apps") or []
    if not apps:
        raise ValueError("altstore-source.json has no entries under 'apps'")

    app = apps[0]
    if display_name:
        app["name"] = display_name
    if bundle_id:
        app["bundleIdentifier"] = bundle_id
        if result.get("featuredApps"):
            result["featuredApps"][0] = bundle_id

    build_version = ios_build or str(apple_release)
    url = combined_ipa_url(repo, version, apple_release)
    release_date = date_str or datetime.date.today().isoformat()

    versions: list[dict[str, Any]] = list(app.get("versions") or [])
    existing_idx: int | None = None
    for idx, entry in enumerate(versions):
        if (
            str(entry.get("version") or "") == version
            and str(entry.get("buildVersion") or "") == build_version
        ) or str(entry.get("downloadURL") or "") == url:
            existing_idx = idx
            break

    default_desc = (
        f"Apple 合并发布 {combined_tag(version, apple_release)}（与 macOS 同步发布，未签名侧载 IPA）。"
    )
    if existing_idx is not None:
        entry = dict(versions.pop(existing_idx))
        entry["version"] = version
        entry["buildVersion"] = build_version
        entry["date"] = release_date
        if notes is not None:
            entry["localizedDescription"] = notes
        elif not entry.get("localizedDescription"):
            entry["localizedDescription"] = default_desc
        entry["downloadURL"] = url
        entry["size"] = int(size)
        entry["minOSVersion"] = min_os
    else:
        entry = {
            "version": version,
            "buildVersion": build_version,
            "date": release_date,
            "localizedDescription": notes if notes is not None else default_desc,
            "downloadURL": url,
            "size": int(size),
            "minOSVersion": min_os,
        }

    versions.insert(0, entry)
    app["versions"] = versions
    for news_item in result.get("news") or []:
        if isinstance(news_item, dict) and isinstance(news_item.get("url"), str) and news_item["url"]:
            news_item["url"] = percent_encode_url(news_item["url"])
    return result


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Update ios/altstore-source.json for a combined Apple release.")
    ap.add_argument("--source", type=pathlib.Path, default=DEFAULT_SOURCE, help="Path to altstore-source.json")
    ap.add_argument("--version-json", type=pathlib.Path, default=DEFAULT_VERSION_JSON, help="Path to apple/version.json")
    ap.add_argument("--plist", type=pathlib.Path, default=None, help="Optional built Info.plist to read bundle metadata")
    ap.add_argument("--version", default=None, help="Override CFBundleShortVersionString (e.g. 2.8.1)")
    ap.add_argument("--apple-release", type=int, default=None, help="Override Apple release number for the tag and asset")
    ap.add_argument("--repo", default=None, help="GitHub repo (owner/name)")
    ap.add_argument("--size", type=int, required=True, help="IPA size in bytes")
    ap.add_argument("--min-os", default=None, help="Minimum iOS version (default from plist or 17.0)")
    ap.add_argument("--name", default=None, help="Override app display name")
    ap.add_argument("--bundle-id", default=None, help="Override bundle identifier")
    ap.add_argument("--date", default=None, help="Release date YYYY-MM-DD (default: today)")
    ap.add_argument("--notes", default=None, help="Optional localizedDescription for this version entry")
    args = ap.parse_args(argv)

    default_ver, default_rel, default_repo = read_apple_meta(args.version_json)
    plist_info: dict[str, Any] = {}
    if args.plist is not None:
        with args.plist.open("rb") as fh:
            plist_info = plistlib.load(fh)
        dist = str(plist_info.get("LDDistribution") or "")
        if dist and dist != "sideload":
            sys.exit(f"Error: expected sideload Info.plist LDDistribution, got {dist!r}")

    version = str(args.version or plist_info.get("CFBundleShortVersionString") or default_ver)
    if not version:
        sys.exit("Error: unable to determine app version")

    if args.apple_release is not None:
        apple_release = args.apple_release
    elif plist_info.get("CFBundleVersion") and str(plist_info["CFBundleVersion"]).isdigit():
        apple_release = int(plist_info["CFBundleVersion"])
    else:
        apple_release = default_rel

    repo = args.repo or default_repo
    min_os = str(args.min_os or plist_info.get("MinimumOSVersion") or "17.0")
    display_name = args.name or (str(plist_info.get("CFBundleDisplayName")) if plist_info.get("CFBundleDisplayName") else None)
    bundle_id = args.bundle_id or (str(plist_info.get("CFBundleIdentifier")) if plist_info.get("CFBundleIdentifier") else None)

    data = json.loads(args.source.read_text(encoding="utf-8"))
    updated = update_source_dict(
        data,
        version=version,
        apple_release=apple_release,
        size=args.size,
        repo=repo,
        min_os=min_os,
        display_name=display_name,
        bundle_id=bundle_id,
        date_str=args.date,
        notes=args.notes,
        ios_build=plist_info.get("CFBundleVersion"),
    )
    args.source.write_text(json.dumps(updated, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

    top = updated["apps"][0]["versions"][0]
    print(
        f"Updated {args.source}: version={top['version']} ({top['buildVersion']}) "
        f"minOS={top['minOSVersion']} size={top['size']} url={top['downloadURL']} "
        f"(total versions={len(updated['apps'][0]['versions'])})"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
