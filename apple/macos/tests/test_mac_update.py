"""Tests for Apple fork update checking (`apple/shared/app_update_apple.py` and macOS adapter)."""

from __future__ import annotations

import importlib.util
import json
import os
import pathlib
import plistlib
import subprocess
import sys
import tempfile
import textwrap
import types
import unittest
from unittest import mock

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
if ROOT not in sys.path:
    sys.path.insert(0, ROOT)

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation  # noqa: E402

install_test_isolation(prefix="ld-mac-update-test-")

from app import app_update  # noqa: E402
from apple.release import update_altstore_source  # noqa: E402
from apple.shared import app_update_apple, core_policy  # noqa: E402

assert_runtime_isolated()


def combined_release(ver="2.8.1", rel=3, **extra):
    tag = f"v{ver}-apple.{rel}"
    dmg_name = f"LinkDownloader-{ver}-mac.{rel}-macos-arm64.dmg"
    ipa_name = f"LinkDownloader-{ver}-ios.{rel}-unsigned.ipa"
    base = {
        "tag_name": tag,
        "html_url": f"https://github.com/KlaraGraff/link-downloader/releases/tag/{tag}",
        "published_at": "2026-12-16T00:00:00Z",
        "body": (
            "## 更新内容\n"
            "### 新功能\n"
            "- [Apple 版] macOS 与 iOS 合并发布\n"
            "- [Mac 版] 公证安装包\n"
            "- [iOS 版] 侧载未签名 IPA\n"
            "- [Windows] 仅 Windows\n"
        ),
        "assets": [
            {
                "name": dmg_name,
                "browser_download_url": f"https://github.com/KlaraGraff/link-downloader/releases/download/{tag}/{dmg_name}",
                "size": 120_000_000,
                "digest": "sha256:" + "ab" * 32,
            },
            {
                "name": ipa_name,
                "browser_download_url": f"https://github.com/KlaraGraff/link-downloader/releases/download/{tag}/{ipa_name}",
                "size": 46_000_000,
                "digest": "sha256:" + "cd" * 32,
            },
        ],
    }
    base.update(extra)
    return base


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

    def test_default_current_version_uses_apple_release(self):
        with mock.patch.object(app_update_apple, "APP_VERSION", "2.8.1"), \
                mock.patch.object(app_update_apple, "APPLE_RELEASE", 3):
            self.assertEqual(app_update_apple.current_version("macos"), "2.8.1-apple.3")
            self.assertEqual(app_update_apple.current_version("ios"), "2.8.1-apple.3")
            self.assertEqual(app_update_apple.current_version("windows"), "2.8.1")
            self.assertIsNone(app_update_apple.parse_release(combined_release("2.8.1", 3), "macos"))
            self.assertIsNone(app_update_apple.parse_release(combined_release("2.8.1", 3), "ios"))
            self.assertIsNone(app_update_apple.parse_release(mac_release("v2.8.1-mac.2", "2.8.1-mac.2"), "macos"))
            rel_mac = app_update_apple.parse_release(combined_release("2.8.1", 4), "macos")
            self.assertIsNotNone(rel_mac)
            self.assertEqual(rel_mac["version"], "2.8.1-apple.4")
            self.assertEqual(rel_mac["name"], "LinkDownloader-2.8.1-mac.4-macos-arm64.dmg")
            self.assertEqual(rel_mac["mirror"], "")
            rel_ios = app_update_apple.parse_release(combined_release("2.8.1", 4), "ios")
            self.assertIsNotNone(rel_ios)
            self.assertEqual(rel_ios["version"], "2.8.1-apple.4")
            self.assertEqual(rel_ios["name"], "LinkDownloader-2.8.1-ios.4-unsigned.ipa")

    def test_combined_release_upgrades_legacy_macos_and_ios_clients(self):
        rel = combined_release("2.8.1", 3)

        # Installed 2.8.1-mac.2 (and v2.8.1-mac.2) sees combined v2.8.1-apple.3 DMG
        for old_mac in ("2.8.1-mac.2", "v2.8.1-mac.2", "2.8.1-mac.1", "2.8.1"):
            got = app_update_apple.parse_release(rel, "macos", current=old_mac)
            self.assertIsNotNone(got, old_mac)
            self.assertEqual(got["version"], "2.8.1-apple.3")
            self.assertEqual(got["name"], "LinkDownloader-2.8.1-mac.3-macos-arm64.dmg")
            self.assertEqual(got["digest"], "ab" * 32)

        # Installed ios 2.8.1 / ios-v2.8.1 / 2.8.1-ios.1 sees combined v2.8.1-apple.3 IPA
        for old_ios in ("2.8.1", "ios-v2.8.1", "2.8.1-ios.1", "2.8.1-ios.2"):
            got = app_update_apple.parse_release(rel, "ios", current=old_ios)
            self.assertIsNotNone(got, old_ios)
            self.assertEqual(got["version"], "2.8.1-apple.3")
            self.assertEqual(got["name"], "LinkDownloader-2.8.1-ios.3-unsigned.ipa")
            self.assertEqual(got["digest"], "cd" * 32)

        # Already on 2.8.1-apple.3 -> no update for either platform
        self.assertIsNone(app_update_apple.parse_release(rel, "macos", current="2.8.1-apple.3"))
        self.assertIsNone(app_update_apple.parse_release(rel, "ios", current="2.8.1-apple.3"))
        self.assertIsNone(app_update_apple.parse_release(rel, "macos", current="v2.8.1-apple.3"))
        self.assertIsNone(app_update_apple.parse_release(rel, "ios", current="v2.8.1-apple.3"))

        # New checker also still accepts -apple.N asset names if encountered
        alt_rel = combined_release(
            "2.8.1",
            4,
            assets=[
                {
                    "name": "LinkDownloader-2.8.1-apple.4-macos-arm64.dmg",
                    "browser_download_url": "https://example.invalid/apple4.dmg",
                    "size": 100,
                },
                {
                    "name": "LinkDownloader-2.8.1-apple.4-ios-unsigned.ipa",
                    "browser_download_url": "https://example.invalid/apple4.ipa",
                    "size": 100,
                },
            ],
        )
        self.assertEqual(app_update_apple.parse_release(alt_rel, "macos", "2.8.1-apple.3")["version"], "2.8.1-apple.4")
        self.assertEqual(app_update_apple.parse_release(alt_rel, "ios", "2.8.1-apple.3")["version"], "2.8.1-apple.4")

        # Version ordering across old & new schemes
        self.assertGreater(app_update_apple.norm_version("2.8.1-apple.3"), app_update_apple.norm_version("2.8.1-mac.2"))
        self.assertGreater(app_update_apple.norm_version("2.8.1-apple.3"), app_update_apple.norm_version("ios-v2.8.1"))
        self.assertGreater(app_update_apple.norm_version("2.8.1-apple.10"), app_update_apple.norm_version("2.8.1-apple.3"))
        self.assertGreater(app_update_apple.norm_version("2.8.2-apple.4"), app_update_apple.norm_version("2.8.1-apple.10"))
        self.assertGreater(app_update_apple.norm_version("2.8.2-apple.1"), app_update_apple.norm_version("2.8.1-apple.3"))

    def test_shipped_92760cb_checker_offers_v281_apple3_to_both_platforms(self):
        """Run the actual shipped checker from commit 92760cb (v2.8.1-mac.2 / ios-v2.8.1)
        against a simulated v2.8.1-apple.3 combined release and verify both platforms get offered the update.
        """
        proc = subprocess.run(
            ["git", "show", "92760cb:apple/shared/app_update_apple.py"],
            cwd=ROOT,
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode != 0:
            self.skipTest("commit 92760cb not present in shallow git history")

        old_mod = types.ModuleType("_shipped_92760cb_app_update_apple")
        old_mod.__file__ = os.path.join(ROOT, "apple", "shared", "app_update_apple.py")
        exec(compile(proc.stdout, "92760cb:apple/shared/app_update_apple.py", "exec"), old_mod.__dict__)

        rel = combined_release("2.8.1", 3)

        # Exact shipped v2.8.1-mac.2 state: APP_VERSION='2.8.1', MAC_RELEASE=2
        old_mod.APP_VERSION = "2.8.1"
        old_mod.MAC_RELEASE = 2
        self.assertEqual(old_mod.current_version("macos"), "2.8.1-mac.2")
        mac_update = old_mod.parse_release(rel, "macos")
        self.assertIsNotNone(mac_update, "shipped v2.8.1-mac.2 must be offered v2.8.1-apple.3 DMG")
        self.assertEqual(mac_update["version"], "2.8.1-mac.3")
        self.assertEqual(mac_update["name"], "LinkDownloader-2.8.1-mac.3-macos-arm64.dmg")
        self.assertTrue(
            mac_update["download"].endswith("/releases/download/v2.8.1-apple.3/LinkDownloader-2.8.1-mac.3-macos-arm64.dmg")
        )

        # Exact shipped ios-v2.8.1 state: current='2.8.1'
        self.assertEqual(old_mod.current_version("ios"), "2.8.1")
        ios_update = old_mod.parse_release(rel, "ios", current="2.8.1")
        self.assertIsNotNone(ios_update, "shipped ios-v2.8.1 must be offered v2.8.1-apple.3 IPA")
        self.assertEqual(ios_update["version"], "2.8.1-ios.3")
        self.assertEqual(ios_update["name"], "LinkDownloader-2.8.1-ios.3-unsigned.ipa")
        self.assertTrue(
            ios_update["download"].endswith("/releases/download/v2.8.1-apple.3/LinkDownloader-2.8.1-ios.3-unsigned.ipa")
        )

    def test_legacy_ios_ver_ios_unsigned_ipa_matches_directly(self):
        rel = app_update_apple.parse_release(
            ios_release(tag="ios-v2.8.2", asset_name="LinkDownloader-2.8.2-ios-unsigned.ipa"),
            "ios",
            current="2.8.1",
        )
        self.assertIsNotNone(rel)
        self.assertEqual(rel["version"], "2.8.2")
        self.assertEqual(rel["name"], "LinkDownloader-2.8.2-ios-unsigned.ipa")

        # Also check macOS fallback DMG when asset filename uses non-standard suffix
        mac_fb = app_update_apple.parse_release(
            {
                "tag_name": "v2.8.2-apple.4",
                "html_url": "https://github.com/KlaraGraff/link-downloader/releases/tag/v2.8.2-apple.4",
                "published_at": "2026-12-20T00:00:00Z",
                "body": "",
                "assets": [
                    {
                        "name": "LinkDownloader-custom-macos-arm64.dmg",
                        "browser_download_url": "https://example.invalid/custom.dmg",
                        "size": 100,
                    }
                ],
            },
            "macos",
            current="2.8.1-apple.3",
        )
        self.assertIsNotNone(mac_fb)
        self.assertEqual(mac_fb["version"], "2.8.2-apple.4")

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

        # Discovery may have installed the Mac adapter, which redirects "windows"
        # to macOS. Exercise the original upstream checker without resetting it globally.
        upstream = importlib.util.module_from_spec(app_update.__spec__)
        app_update.__spec__.loader.exec_module(upstream)
        with mock.patch.object(app_update_apple, "app_update", upstream), \
                mock.patch.object(upstream, "_opener", return_value=_FakeOpener(win_release(), seen)):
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

    def test_notes_show_only_lines_of_the_own_platform(self):
        body = (
            "## 更新内容\n"
            "### Mac 和 iOS 都有\n"
            "- [Mac 版] one\n"
            "  more of one\n"
            "- [iOS 版] two\n"
            "  more of two\n"
            "\n"
            "  last of two\n"
            "- three\n"
            "  more of three\n"
            "### Mac 版修复\n"
            "- four\n"
            "### iOS 版修复\n"
            "- five\n"
            "  more of five\n"
        )
        both = "Mac 和 iOS 都有"
        self.assertEqual(app_update_apple.parse_notes(body, "macos"), [
            {"title": both, "items": ["one more of one", "three more of three"]},
            {"title": "Mac 版修复", "items": ["four"]},
        ])
        self.assertEqual(app_update_apple.parse_notes(body, "ios"), [
            {"title": both, "items": ["two more of two last of two", "three more of three"]},
            {"title": "iOS 版修复", "items": ["five more of five"]},
        ])

    def test_notes_platform_tags_macos_and_ios(self):
        body = (
            "## 更新内容\n"
            "### 新功能\n"
            "- 通用功能\n"
            "- [Apple 版] 双端合并发布\n"
            "- [Mac 版] 苹果芯片支持\n"
            "- [macOS] 钥匙串加密\n"
            "- [Mac] 原生标题栏\n"
            "- [iOS] 后台下载\n"
            "- [Windows] 仅 Windows\n"
            "- [安卓版] 仅安卓\n"
        )
        self.assertEqual(
            app_update_apple.parse_notes(body, "macos"),
            [{"title": "新功能", "items": ["通用功能", "双端合并发布", "苹果芯片支持", "钥匙串加密", "原生标题栏"]}],
        )
        self.assertEqual(
            app_update_apple.parse_notes(body, "ios"),
            [{"title": "新功能", "items": ["通用功能", "双端合并发布", "后台下载"]}],
        )

    def test_altstore_source_preserves_legacy_281_and_adds_combined_entry(self):
        source_path = pathlib.Path(ROOT) / "ios" / "altstore-source.json"
        original = json.loads(source_path.read_text(encoding="utf-8"))
        # Current committed file must keep the live ios-v2.8.1 entry valid
        live_versions = original["apps"][0]["versions"]
        self.assertGreaterEqual(len(live_versions), 1)
        self.assertEqual(live_versions[-1]["version"], "2.8.1")
        self.assertEqual(
            live_versions[-1]["downloadURL"],
            "https://github.com/KlaraGraff/link-downloader/releases/download/ios-v2.8.1/LinkDownloader-2.8.1-ios-unsigned.ipa",
        )

        # Updating for v2.8.1-apple.3 prepends the combined URL and keeps ios-v2.8.1 valid
        updated = update_altstore_source.update_source_dict(
            original,
            version="2.8.1",
            apple_release=3,
            size=46_123_456,
            repo="KlaraGraff/link-downloader",
            date_str="2026-12-16",
        )
        versions = updated["apps"][0]["versions"]
        self.assertEqual(len(versions), len(live_versions) + 1)
        self.assertEqual(versions[0]["version"], "2.8.1")
        self.assertEqual(versions[0]["buildVersion"], "3")
        self.assertEqual(versions[0]["size"], 46_123_456)
        self.assertEqual(
            versions[0]["downloadURL"],
            "https://github.com/KlaraGraff/link-downloader/releases/download/v2.8.1-apple.3/LinkDownloader-2.8.1-ios.3-unsigned.ipa",
        )
        self.assertEqual(versions[1]["downloadURL"], live_versions[0]["downloadURL"])

        # Re-running for the same (2.8.1, 3) updates in place without duplicating
        updated_again = update_altstore_source.update_source_dict(
            updated,
            version="2.8.1",
            apple_release=3,
            size=47_000_000,
            repo="KlaraGraff/link-downloader",
            date_str="2026-12-17",
        )
        self.assertEqual(len(updated_again["apps"][0]["versions"]), len(versions))
        self.assertEqual(updated_again["apps"][0]["versions"][0]["size"], 47_000_000)

        # news[0].url must remain strictly ASCII percent-encoded without double-encoding
        expected_news_url = (
            "https://github.com/KlaraGraff/link-downloader/blob/apple/"
            "%E4%BD%BF%E7%94%A8%E6%96%87%E6%A1%A3/iOS%E7%89%88%E8%AF%B4%E6%98%8E.md"
        )
        self.assertEqual(original["news"][0]["url"], expected_news_url)
        self.assertTrue(original["news"][0]["url"].isascii())
        self.assertEqual(updated["news"][0]["url"], expected_news_url)
        self.assertEqual(updated_again["news"][0]["url"], expected_news_url)

        # Raw non-ASCII news URL is percent-encoded by update_source_dict
        unencoded = json.loads(json.dumps(original))
        unencoded["news"][0]["url"] = "https://github.com/KlaraGraff/link-downloader/blob/apple/使用文档/iOS版说明.md"
        reencoded = update_altstore_source.update_source_dict(
            unencoded,
            version="2.8.1",
            apple_release=3,
            size=46_123_456,
            repo="KlaraGraff/link-downloader",
            date_str="2026-12-16",
        )
        self.assertEqual(reencoded["news"][0]["url"], expected_news_url)

    def test_tag_and_altstore_keep_release_separate_from_build(self):
        workflow = (pathlib.Path(ROOT) / ".github/workflows/mac-build.yml").read_text()
        # Exercise the real tag validator offline, without creating a tag or running the build.
        validator = textwrap.dedent(workflow.split("<<'PY'\n", 1)[1].split("\n          PY", 1)[0])
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            for folder in ("app", "apple", "ios"):
                (root / folder).mkdir()
            (root / "app/__init__.py").write_text("APP_VERSION = '2.9.3'\n")
            meta = root / "apple/version.json"
            meta.write_text(json.dumps({"apple_release": 1, "ios_build": 7}))

            def validate(tag, build):
                (root / "ios/project.yml").write_text(
                    f'MARKETING_VERSION: "2.9.3"\nCURRENT_PROJECT_VERSION: "{build}"\n')
                return subprocess.run([sys.executable, "-c", validator], cwd=root,
                                      env=dict(os.environ, GITHUB_REF_NAME=tag), text=True, capture_output=True)

            valid = validate("v2.9.3-apple.1", 7)
            self.assertEqual(valid.returncode, 0, valid.stderr)
            outputs = dict(line.split("=", 1) for line in valid.stdout.splitlines())
            self.assertEqual(outputs["apple_release"], "1")
            self.assertEqual(outputs["ipa"], "LinkDownloader-2.9.3-ios.1-unsigned.ipa")
            self.assertEqual(outputs["dmg"], "LinkDownloader-2.9.3-mac.1-macos-arm64.dmg")
            self.assertNotEqual(validate("v2.9.3-apple.7", 7).returncode, 0)
            self.assertNotEqual(validate("v2.9.3-apple.1", 1).returncode, 0)
            self.assertIn("apple_release: ${{ steps.tag.outputs.apple_release }}", workflow)
            self.assertIn('--apple-release "${{ needs.validate.outputs.apple_release }}"', workflow)

            plist = root / "Info.plist"
            plist.write_bytes(plistlib.dumps({"CFBundleVersion": "7", "CFBundleShortVersionString": "2.9.3"}))
            feed = root / "source.json"
            for extra in ([], ["--apple-release", outputs["apple_release"]]):
                feed.write_text('{"apps":[{"versions":[]}]}')
                update_altstore_source.main(["--source", str(feed), "--version-json", str(meta),
                                             "--plist", str(plist), "--size", "123", *extra])
                entry = json.loads(feed.read_text())["apps"][0]["versions"][0]
                self.assertEqual(entry["buildVersion"], "7")
                self.assertTrue(entry["downloadURL"].endswith("/v2.9.3-apple.1/" + outputs["ipa"]))

    def test_make_release_dry_run_and_filename_validation(self):
        script = pathlib.Path(ROOT) / "apple" / "release" / "make_release.sh"
        ver, rel, _repo = update_altstore_source.read_apple_meta()
        with tempfile.TemporaryDirectory() as td:
            td_path = pathlib.Path(td)
            dmg = td_path / f"LinkDownloader-{ver}-mac.{rel}-macos-arm64.dmg"
            ipa = td_path / f"LinkDownloader-{ver}-ios.{rel}-unsigned.ipa"
            dmg.write_bytes(b"fake-dmg-payload")
            ipa.write_bytes(b"fake-ipa-payload")

            env = dict(os.environ, ARCH="arm64")
            proc = subprocess.run(
                ["bash", str(script), "--dmg", str(dmg), "--ipa", str(ipa), "--dry-run"],
                cwd=ROOT,
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn(f"v{ver}-apple.{rel}", proc.stdout)
            self.assertIn("--draft", proc.stdout)
            self.assertIn(dmg.name, proc.stdout)
            self.assertIn(ipa.name, proc.stdout)

            # Wrong filename must be rejected
            bad_ipa = td_path / "LinkDownloader-unsigned.ipa"
            bad_ipa.write_bytes(b"bad-name")
            bad_proc = subprocess.run(
                ["bash", str(script), "--dmg", str(dmg), "--ipa", str(bad_ipa), "--dry-run"],
                cwd=ROOT,
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(bad_proc.returncode, 0)

    def test_core_policy_blocks_updates_in_testflight_and_mas(self):
        self.assertTrue(core_policy.allows_core_update("direct"))
        self.assertTrue(core_policy.allows_core_update("sideload"))
        self.assertFalse(core_policy.allows_core_update("testflight"))
        self.assertFalse(core_policy.allows_app_update_check("testflight"))
        self.assertFalse(core_policy.allows_core_update("mas"))
        self.assertFalse(core_policy.allows_runtime_update("mas"))

    def test_mac_adapter_routes_desktop_to_fork_and_android_to_upstream(self):
        from apple.macos.adapters import app_update as app_update_adapter

        saved = (
            app_update.REPO,
            app_update.RELEASES_PAGE,
            app_update._API,
            app_update.check,
            app_update.parse_release,
            app_update.parse_notes,
            app_update_adapter._installed,
        )
        android_rel = {
            "tag_name": "v9.9.9",
            "html_url": "https://github.com/MoyerZhang-Claude/link-downloader/releases/tag/v9.9.9",
            "published_at": "2026-12-16T00:00:00Z",
            "body": "### 修复\n- [安卓版] 测试修复\n",
            "assets": [
                {
                    "name": "LinkDownloader-9.9.9-android.apk",
                    "browser_download_url": "https://example.invalid/LinkDownloader-9.9.9-android.apk",
                    "size": 30_000_000,
                    "digest": "sha256:" + "ef" * 32,
                }
            ],
        }
        try:
            app_update_adapter._installed = False
            app_update_adapter.install(gui=False)

            self.assertEqual(app_update._API, app_update_apple.api_url_for("android"))

            seen: list[str] = []
            with mock.patch.object(app_update_apple, "_opener", return_value=_FakeOpener(mac_release(), seen)):
                mrel = app_update.check("windows", current="2.8.1-mac.1")
                mrel_direct = app_update.check("macos", current="2.8.1-mac.1")
            self.assertEqual(mrel["version"], "2.8.1-mac.2")
            self.assertEqual(mrel_direct["version"], "2.8.1-mac.2")

            with mock.patch.object(app_update, "_opener", return_value=_FakeOpener(android_rel, seen)):
                arel = app_update.check("android", current="2.4.1")
            self.assertEqual(arel["version"], "9.9.9")

            self.assertEqual(
                seen,
                [
                    "https://api.github.com/repos/KlaraGraff/link-downloader/releases/latest",
                    "https://api.github.com/repos/KlaraGraff/link-downloader/releases/latest",
                    "https://api.github.com/repos/MoyerZhang-Claude/link-downloader/releases/latest",
                ],
            )
        finally:
            (
                app_update.REPO,
                app_update.RELEASES_PAGE,
                app_update._API,
                app_update.check,
                app_update.parse_release,
                app_update.parse_notes,
                app_update_adapter._installed,
            ) = saved


if __name__ == "__main__":
    unittest.main(verbosity=2)
