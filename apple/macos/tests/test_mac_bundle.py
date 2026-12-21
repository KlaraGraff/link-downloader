"""The Mac .app carries the offline license notices that the About page reads (upstream bundles them for Windows).

`app/settings_dialog.py` reads `<_MEIPASS>/notices/<name>.txt` for a fixed list of names; in a PyInstaller .app
`_MEIPASS` is `Contents/Frameworks`. The static tests check that `build_mac.spec` bundles every name the About
page reads and that the repo texts match `notices/manifest.json`. The bundle test checks a built .app: set
LD_MAC_APP to its path, or it uses dist/链接解析下载器.app when present, and skips otherwise.
"""

from __future__ import annotations

import ast
import os
import pathlib
import plistlib
import re
import subprocess
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[3]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(ROOT / "tools"))

import notices  # noqa: E402

SPEC = ROOT / "apple" / "macos" / "build_mac.spec"


def _about_page_notice_names() -> list[str]:
    """Names in the `for name in (...)` loop of show_notices() in app/settings_dialog.py."""
    tree = ast.parse((ROOT / "app" / "settings_dialog.py").read_text(encoding="utf-8"))
    for node in ast.walk(tree):
        if isinstance(node, ast.FunctionDef) and node.name == "show_notices":
            src = ast.unparse(node)
            if "'notices'" not in src:
                continue
            for sub in ast.walk(node):
                if isinstance(sub, ast.For) and isinstance(sub.iter, ast.Tuple):
                    return [ast.literal_eval(e) for e in sub.iter.elts]
    raise AssertionError("show_notices() in app/settings_dialog.py no longer loops over a tuple of notice names")


def _spec_notice_names() -> list[str]:
    tree = ast.parse(SPEC.read_text(encoding="utf-8"))
    for node in tree.body:
        if isinstance(node, ast.Assign) and any(getattr(t, "id", None) == "NOTICE_FILES" for t in node.targets):
            return list(ast.literal_eval(node.value))
    raise AssertionError("build_mac.spec has no NOTICE_FILES")


def _built_app() -> pathlib.Path | None:
    path = os.environ.get("LD_MAC_APP")
    if path:
        return pathlib.Path(path)
    default = ROOT / "dist" / "链接解析下载器.app"
    return default if default.is_dir() else None


@unittest.skipUnless(sys.platform == "darwin", "macOS only")
class PlayerBundleTests(unittest.TestCase):
    def test_embedded_release_player(self):
        app = _built_app()
        if app is None:
            self.skipTest("no built .app")
        contents = app / "Contents/Helpers/LinkPlayer.app/Contents"
        binary = contents / "MacOS/LinkPlayer"
        self.assertEqual(binary.resolve(strict=True), app.resolve() / binary.relative_to(app))
        self.assertTrue(binary.is_file() and os.access(binary, os.X_OK))
        info = plistlib.loads((contents / "Info.plist").read_bytes())
        self.assertEqual(info, plistlib.loads((SPEC.parent / "Player/Info.plist").read_bytes()))
        self.assertEqual(info["CFBundleIdentifier"], "io.github.linkdownloader.mac.player")
        self.assertEqual(info["CFBundleExecutable"], binary.name)
        self.assertIs(info["LSUIElement"], True)
        self.assertEqual(info["LSMinimumSystemVersion"], "15.0")
        for key in ("CFBundleShortVersionString", "CFBundleVersion"):
            self.assertTrue(info[key])
        arch = os.uname().machine
        for executable in (binary, app / "Contents/MacOS/LinkDownloader"):
            self.assertEqual(subprocess.check_output(["lipo", "-archs", executable], text=True).strip(), arch)
        build = subprocess.check_output(["xcrun", "vtool", "-show-build", binary], text=True)
        self.assertRegex(build, re.compile(r"^\s*platform MACOS\s*$", re.M))
        self.assertRegex(build, re.compile(r"^\s*minos 15\.0(?:\.0)?\s*$", re.M))


class MacBundleNoticeTests(unittest.TestCase):
    def test_spec_bundles_every_notice_the_about_page_reads(self):
        names = _about_page_notice_names()
        self.assertTrue(names)
        self.assertEqual(sorted(_spec_notice_names()), sorted(names))
        spec = SPEC.read_text(encoding="utf-8")
        self.assertIn("(os.path.join(REPO, 'notices', name + '.txt'), 'notices') for name in NOTICE_FILES", spec)
        self.assertIn("notices.check_texts(", spec)

    def test_repo_notice_texts_match_manifest(self):
        notices.check_texts(ROOT / "notices")

    @unittest.skipUnless(sys.platform == "darwin", "macOS only")
    def test_built_app_contains_notices_where_about_page_reads_them(self):
        app = _built_app()
        if app is None:
            self.skipTest("no built .app (set LD_MAC_APP or run apple/macos/package.sh)")
        meipass = app / "Contents" / "Frameworks"
        self.assertTrue(meipass.is_dir(), meipass)
        for name in _about_page_notice_names():
            bundled = meipass / "notices" / (name + ".txt")
            self.assertTrue(bundled.is_file(), f"{bundled} missing")
            self.assertEqual(bundled.read_bytes(), (ROOT / "notices" / (name + ".txt")).read_bytes(), name)


if __name__ == "__main__":
    unittest.main()
