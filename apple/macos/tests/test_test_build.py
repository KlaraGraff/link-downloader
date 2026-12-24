"""A test build has its own name, IDs, data and download folder; a release and a source run have none of that."""

import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]
NAME = "链接解析下载器 测试版 2.9.3 (3)"


class TestBuildTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.contents = self.root / "App.app/Contents"
        self.player = self.contents / "Helpers/LinkPlayer.app/Contents/Info.plist"
        self.player.parent.mkdir(parents=True)
        (self.contents / "MacOS").mkdir()
        shutil.copytree(ROOT / "apple/macos/resources", self.contents / "Resources")
        shutil.copy(ROOT / "apple/macos/Player/Info.plist", self.player)
        self.bundle = self.spec("")

    def spec(self, test_name):
        """Run build_mac.spec with stand-ins for PyInstaller, and write the Info.plist it asks for."""
        repo = self.root / "repo"
        (repo / "app").mkdir(parents=True, exist_ok=True)
        (repo / "app/__init__.py").write_text("APP_VERSION = '2.9.3'")
        modules = {name: mock.MagicMock() for name in (
            "yt_dlp", "yt_dlp.version", "PyInstaller", "PyInstaller.utils", "PyInstaller.utils.hooks", "notices")}
        modules["yt_dlp"].version.__version__ = "1"
        modules["PyInstaller.utils.hooks"].collect_submodules.return_value = []
        modules["PyInstaller.utils.hooks"].collect_data_files.return_value = []
        tools = {name: mock.MagicMock() for name in ("Analysis", "PYZ", "EXE", "COLLECT", "BUNDLE")}
        path = ROOT / "apple/macos/build_mac.spec"
        with mock.patch.dict(sys.modules, modules), mock.patch.object(sys, "path", list(sys.path)), \
                mock.patch.dict(os.environ, LD_TEST_NAME=test_name):
            exec(compile(path.read_text(encoding="utf-8"), path, "exec"),
                 {"SPECPATH": str(repo / "apple/macos"), **tools})
        bundle = tools["BUNDLE"].call_args.kwargs
        (self.contents / "Info.plist").write_bytes(plistlib.dumps(
            {"CFBundleIdentifier": bundle["bundle_identifier"], **bundle["info_plist"]}))
        return bundle

    def mark(self):
        self.bundle = self.spec(NAME)
        subprocess.run([sys.executable, ROOT / "apple/ci/name_test_build.py", self.contents.parent], check=True)

    def probe(self, frozen=True, **env):
        """What the packaged app would use. Runs with a temporary home and never opens a window."""
        code = textwrap.dedent("""
            import json, os, sys
            import unittest.mock as mock
            sys.platform = 'darwin'
            if sys.argv[1]:
                sys.frozen, sys.executable = True, sys.argv[1]
            from apple.macos import test_build
            from apple.macos.wording import data_base
            with mock.patch.dict(sys.modules, {'apple.macos.mac_native': mock.Mock()}):
                import apple.macos
                apple.macos.mac_native = sys.modules['apple.macos.mac_native']
                from apple.macos import bootstrap
                bootstrap.prepare_environment()
            print(json.dumps([os.environ['APPDATA'], data_base(), dict((n, v) for n, _, v in
                  test_build.setting_defaults()), test_build.player_id()]))
        """)
        exe = str(self.contents / "MacOS/LinkDownloader") if frozen else ""
        base = {key: value for key, value in os.environ.items() if key != "APPDATA"}
        result = subprocess.run([sys.executable, "-c", code, exe], cwd=ROOT, capture_output=True, encoding="utf-8",
                                env={**base, "HOME": str(self.root), "PYTHONPATH": str(ROOT), **env})
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def test_name_and_ids(self):
        self.assertEqual((self.bundle["name"], self.bundle["bundle_identifier"]),
                         ("链接解析下载器.app", "io.github.linkdownloader.mac"))
        self.assertEqual(self.bundle["info_plist"]["CFBundleName"], "链接解析下载器")
        self.assertNotIn("LDTestName", self.bundle["info_plist"])
        self.mark()
        self.assertEqual(self.bundle["name"], NAME + ".app")
        info = plistlib.loads((self.contents / "Info.plist").read_bytes())
        self.assertEqual({info[key] for key in ("CFBundleName", "CFBundleDisplayName", "LDTestName")}, {NAME})
        self.assertEqual(info["CFBundleIdentifier"], "io.github.linkdownloader.mac.test")
        self.assertEqual(plistlib.loads(self.player.read_bytes())["CFBundleIdentifier"],
                         "io.github.linkdownloader.mac.test.player")
        languages = list(self.contents.glob("Resources/*.lproj/InfoPlist.strings"))
        self.assertEqual(len(languages), 3)
        for strings in languages:
            self.assertEqual(strings.read_text(encoding="utf-8").count(f'"{NAME}"'), 2)

    def test_only_a_test_build_has_its_own_folders(self):
        support = str(self.root / "Library/Application Support")
        plain = [support, support, {}, "io.github.linkdownloader.mac.player"]
        self.assertEqual(self.probe(frozen=False), plain)
        self.assertEqual(self.probe(), plain)
        self.mark()
        own = support + "/链接解析下载器 测试版"
        for env in ({}, {"APPDATA": ""}):
            data, base, settings, player = self.probe(**env)
            self.assertEqual((data, base), (own, own))
            self.assertEqual(settings, {"download_dir": str(self.root / "Downloads/链接解析下载器 测试版"),
                                        "hotkey": "", "check_app_update": False})
            self.assertEqual(player, "io.github.linkdownloader.mac.test.player")
        self.assertEqual(self.probe(APPDATA="/elsewhere")[:2], ["/elsewhere", "/elsewhere"])


if __name__ == "__main__":
    unittest.main()
