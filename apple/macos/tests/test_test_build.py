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
        (self.contents / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": "io.github.linkdownloader.mac", "CFBundleShortVersionString": "2.9.3",
            "CFBundleName": "链接解析下载器", "CFBundleDisplayName": "链接解析下载器"}))

    def mark(self):
        return subprocess.run([sys.executable, ROOT / "apple/ci/name_test_build.py", self.contents.parent, "3"],
                              capture_output=True, encoding="utf-8")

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
        result = self.mark()
        self.assertEqual((result.returncode, result.stdout.strip()), (0, NAME), result.stderr)
        info = plistlib.loads((self.contents / "Info.plist").read_bytes())
        self.assertEqual({info[key] for key in ("CFBundleName", "CFBundleDisplayName", "LDTestName")}, {NAME})
        self.assertEqual(info["CFBundleIdentifier"], "io.github.linkdownloader.mac.test")
        self.assertEqual(plistlib.loads(self.player.read_bytes())["CFBundleIdentifier"],
                         "io.github.linkdownloader.mac.test.player")
        languages = list(self.contents.glob("Resources/*.lproj/InfoPlist.strings"))
        self.assertEqual(len(languages), 3)
        for strings in languages:
            self.assertEqual(strings.read_text(encoding="utf-8").count(f'"{NAME}"'), 2)
        self.assertNotEqual(self.mark().returncode, 0, "a second run must not add another suffix")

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
