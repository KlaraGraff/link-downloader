"""Tests for Apple fork update checking (`apple/shared/app_update_apple.py` and macOS adapter)."""

from __future__ import annotations

import json
import os
import sys
import unittest
from unittest import mock

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
if ROOT not in sys.path:
    sys.path.insert(0, ROOT)

from app import app_update  # noqa: E402
from apple.shared import app_update_apple, core_policy  # noqa: E402


def mac_release(tag="v2.8.1-mac.2", asset_ver="2.8.1-mac.2", **extra):
    name = f"LinkDownloader-{asset_ver}-macos-arm64.dmg"
    base = {
        "tag_name": tag,
        "html_url": f"https://github.com/KlaraGraff/link-downloader/releases/tag/{tag}",
        "published_at": "2026-12-15T00:00:00Z",
        "body": "### 新功能\n- 通用功能\n- [Mac 版] 钥匙串与原生标题栏\n- [Windows] 仅 Windows\n",
        "assets": [
            {
                "name": name,
                "browser_download_url": f"https://github.com/KlaraGraff/link-downloader/releases/download/{tag}/{name}",
                "size": 120_000_000,
                "digest": "sha256:" + "ab" * 32,
            }
        ],
    }
    base.update(extra)
    return base


def ios_release(tag="v2.8.2-ios.1", asset_name="LinkDownloader-2.8.2-ios.1.ipa", **extra):
    base = {
        "tag_name": tag,
        "html_url": f"https://github.com/KlaraGraff/link-downloader/releases/tag/{tag}",
        "published_at": "2026-12-16T00:00:00Z",
        "body": "### 新功能\n- 通用\n- [iOS] 新增功能\n- [Windows] 仅 Windows\n",
        "assets": [
            {
                "name": asset_name,
                "browser_download_url": f"https://github.com/KlaraGraff/link-downloader/releases/download/{tag}/{asset_name}",
                "size": 48_000_000,
                "digest": "sha256:" + "cd" * 32,
            }
        ],
    }
    base.update(extra)
    return base


def win_release():
    return {
        "tag_name": "v9.9.9",
        "html_url": "https://github.com/MoyerZhang-Claude/link-downloader/releases/tag/v9.9.9",
        "published_at": "2026-12-15T00:00:00Z",
        "body": "### 修复\n- 修了一个问题\n",
        "assets": [
            {
                "name": "LinkDownloader-9.9.9-windows-setup.exe",
                "browser_download_url": "https://example.invalid/setup.exe",
                "size": 50_000_000,
                "digest": "sha256:" + "ef" * 32,
            }
        ],
    }


class _Resp:
    def __init__(self, payload):
        self._data = json.dumps(payload).encode("utf-8")

    def read(self):
        return self._data

    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False


class _FakeOpener:
    def __init__(self, payload, seen):
        self.payload = payload
        self.seen = seen

    def open(self, req, timeout=10):
        self.seen.append(req.full_url)
        return _Resp(self.payload)


class MacUpdateTests(unittest.TestCase):
    def test_macos_version_comparison_and_tag_fallback(self):
        self.assertEqual(
            app_update_apple.parse_release(mac_release("v2.8.1-mac.2", "2.8.1"), "macos", "2.8.1-mac.1")["version"],
            "2.8.1-mac.2",
        )
        self.assertEqual(
            app_update_apple.parse_release(mac_release("v2.8.1-mac.2", "2.8.1"), "macos", "v2.8.1-mac.1")["version"],
            "2.8.1-mac.2",
        )
        self.assertEqual(
            app_update_apple.parse_release(mac_release("v2.8.1-mac.10", "2.8.1"), "macos", "2.8.1-mac.2")["version"],
            "2.8.1-mac.10",
        )
        self.assertEqual(
            app_update_apple.parse_release(mac_release("v2.9.0-mac.1", "2.9.0"), "macos", "2.8.1-mac.1")["version"],
            "2.9.0-mac.1",
        )
        self.assertEqual(
            app_update_apple.parse_release(mac_release("v2.8.1-mac.1", "2.8.1"), "macos", "2.8.1")["version"],
            "2.8.1-mac.1",
        )
        self.assertIsNone(app_update_apple.parse_release(mac_release("v2.8.1-mac.1", "2.8.1"), "macos", "2.8.1-mac.1"))
        self.assertIsNone(app_update_apple.parse_release(mac_release("v2.8.1-mac.1", "2.8.1"), "macos", "2.8.1-mac.2"))
        self.assertIsNone(app_update_apple.parse_release(mac_release("v2.8.1-mac.2", "2.8.1"), "macos", "2.9.0-mac.1"))
        self.assertGreater(app_update_apple.norm_version("2.8.1-mac.1"), app_update_apple.norm_version("2.8-mac.2"))

    def test_macos_default_current_version_uses_mac_release(self):
        with mock.patch.object(app_update_apple, "APP_VERSION", "2.8.1"), \
                mock.patch.object(app_update_apple, "MAC_RELEASE", 1):
            self.assertEqual(app_update_apple.current_version("macos"), "2.8.1-mac.1")
            self.assertIsNone(app_update_apple.parse_release(mac_release("v2.8.1-mac.1", "2.8.1-mac.1"), "macos"))
            self.assertIsNone(app_update_apple.parse_release(mac_release("v2.8.1-mac.1", "2.8.1"), "macos"))
            rel = app_update_apple.parse_release(mac_release("v2.8.1-mac.2", "2.8.1-mac.2"), "macos")
            self.assertIsNotNone(rel)
            self.assertEqual(rel["version"], "2.8.1-mac.2")
            self.assertEqual(rel["name"], "LinkDownloader-2.8.1-mac.2-macos-arm64.dmg")
            self.assertEqual(rel["mirror"], "")

    def test_repo_routing_for_macos_ios_and_upstream(self):
        self.assertEqual(app_update_apple.repo_for("macos"), "KlaraGraff/link-downloader")
        self.assertEqual(app_update_apple.repo_for("ios"), "KlaraGraff/link-downloader")
        self.assertEqual(app_update_apple.repo_for("windows"), "MoyerZhang-Claude/link-downloader")
        self.assertEqual(app_update_apple.repo_for("android"), "MoyerZhang-Claude/link-downloader")

        self.assertEqual(
            app_update_apple.parse_release(mac_release(html_url=""), "macos", "2.8.1-mac.1")["page"],
            "https://github.com/KlaraGraff/link-downloader/releases/latest",
        )

        seen: list[str] = []
        with mock.patch.object(app_update_apple, "_opener", return_value=_FakeOpener(mac_release(), seen)):
            rel = app_update_apple.check("macos", current="2.8.1-mac.1")
        self.assertEqual(rel["version"], "2.8.1-mac.2")

        with mock.patch.object(app_update_apple, "_opener", return_value=_FakeOpener(ios_release(), seen)):
            irel = app_update_apple.check("ios", current="2.8.1")
        self.assertEqual(irel["version"], "2.8.2-ios.1")
        self.assertEqual(irel["name"], "LinkDownloader-2.8.2-ios.1.ipa")

        with mock.patch.object(app_update, "_opener", return_value=_FakeOpener(win_release(), seen)):
            wrel = app_update_apple.check("windows", current="2.4.1")
        self.assertEqual(wrel["version"], "9.9.9")

        self.assertEqual(
            seen,
            [
                "https://api.github.com/repos/KlaraGraff/link-downloader/releases/latest",
                "https://api.github.com/repos/KlaraGraff/link-downloader/releases/latest",
                "https://api.github.com/repos/MoyerZhang-Claude/link-downloader/releases/latest",
            ],
        )

    def test_ios_unsigned_ipa_uses_tag_version(self):
        rel = app_update_apple.parse_release(
            ios_release(tag="ios-v2.8.2", asset_name="LinkDownloader-unsigned.ipa"),
            "ios",
            current="2.8.1",
        )
        self.assertIsNotNone(rel)
        self.assertEqual(rel["version"], "2.8.2")
        self.assertEqual(rel["name"], "LinkDownloader-unsigned.ipa")

    def test_notes_platform_tags_macos_and_ios(self):
        body = (
            "## 更新内容\n"
            "### 新功能\n"
            "- 通用功能\n"
            "- [Mac 版] 苹果芯片支持\n"
            "- [macOS] 钥匙串加密\n"
            "- [Mac] 原生标题栏\n"
            "- [iOS] 后台下载\n"
            "- [Windows] 仅 Windows\n"
            "- [安卓版] 仅安卓\n"
        )
        self.assertEqual(
            app_update_apple.parse_notes(body, "macos"),
            [{"title": "新功能", "items": ["通用功能", "苹果芯片支持", "钥匙串加密", "原生标题栏"]}],
        )
        self.assertEqual(
            app_update_apple.parse_notes(body, "ios"),
            [{"title": "新功能", "items": ["通用功能", "后台下载"]}],
        )

    def test_core_policy_blocks_updates_in_testflight_and_mas(self):
        self.assertTrue(core_policy.allows_core_update("direct"))
        self.assertTrue(core_policy.allows_core_update("sideload"))
        self.assertFalse(core_policy.allows_core_update("testflight"))
        self.assertFalse(core_policy.allows_app_update_check("testflight"))
        self.assertFalse(core_policy.allows_core_update("mas"))
        self.assertFalse(core_policy.allows_runtime_update("mas"))


if __name__ == "__main__":
    unittest.main(verbosity=2)
