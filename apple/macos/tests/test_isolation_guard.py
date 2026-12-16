"""Tests proving the Python test-isolation guard redirects all data roots and fails fast on real paths."""

from __future__ import annotations

import importlib.util
import os
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
if ROOT not in sys.path:
    sys.path.insert(0, ROOT)

from apple.shared import test_isolation as iso  # noqa: E402

_ISO_ROOT = iso.install_test_isolation(prefix="ld-guard-test-")

from app import bilibili, config, core, pan, site_login  # noqa: E402
from apple.macos import wording  # noqa: E402


class TestIsolationGuardTests(unittest.TestCase):
    def test_runtime_is_isolated_under_temp_root(self) -> None:
        iso.assert_runtime_isolated(check_loaded_modules=True)

        real_homes = iso.real_home_dirs()
        self.assertTrue(real_homes, "real_home_dirs() must capture host home before HOME override")

        for path in (
            os.environ["APPDATA"],
            os.environ["LOCALAPPDATA"],
            os.environ["HOME"],
            os.environ["USERPROFILE"],
            os.environ["XDG_CONFIG_HOME"],
            os.environ["XDG_DATA_HOME"],
            os.environ["XDG_CACHE_HOME"],
            config.DATA,
            config.CONFIG_PATH,
            config.PENDING,
            config.DEFAULT_DOWNLOAD_DIR,
            bilibili.DATA_DIR,
            pan.OLD_PANDL_DIR,
            core.COOKIE_DIR,
            site_login.COOKIE_DIR,
            wording.data_base(),
        ):
            resolved = os.path.realpath(path)
            self.assertEqual(
                os.path.commonpath([resolved, _ISO_ROOT]),
                _ISO_ROOT,
                f"Expected isolated path under {_ISO_ROOT!r}, got {resolved!r}",
            )

        if sys.platform == "darwin":
            from apple.macos import mac_native

            self.assertNotEqual(mac_native._SERVICE, "LinkDownloader")
            iso.assert_runtime_isolated(check_loaded_modules=True)

    @unittest.skipUnless(importlib.util.find_spec("PySide6") is not None, "PySide6 not installed")
    def test_qt_standard_paths_test_mode_enabled(self) -> None:
        from PySide6.QtCore import QStandardPaths

        self.assertTrue(QStandardPaths.isTestModeEnabled())

    def test_guard_fires_on_forbidden_real_user_paths(self) -> None:
        real_home = iso.real_home_dirs()[0]
        forbidden_cases = [
            real_home,
            os.path.join(real_home, "Library", "Application Support"),
            os.path.join(real_home, "Library", "Application Support", "VideoDownloader"),
            os.path.join(real_home, "Library", "Application Support", "VideoDownloader", "history.db"),
            os.path.join(real_home, "Library", "Application Support", "LinkDownloader"),
            os.path.join(real_home, "Library", "Application Support", "PanDL"),
            os.path.join(real_home, "Library", "Preferences"),
            os.path.join(real_home, "Library", "Preferences", "io.github.linkdownloader.mac.plist"),
            os.path.join(real_home, "Library", "Containers", "io.github.linkdownloader.mac", "Data"),
            os.path.join(real_home, "Library", "Group Containers", "group.io.github.klaragraff.linkdownloader"),
            os.path.join(real_home, "AppData", "Roaming"),
            os.path.join(real_home, "AppData", "Local"),
            os.path.join(real_home, "AppData", "Roaming", "VideoDownloader"),
            os.path.join(real_home, "AppData", "Roaming", "LinkDownloader"),
            os.path.join(real_home, "AppData", "Roaming", "PanDL"),
            os.path.join(real_home, "VideoDownloader"),
            os.path.join(real_home, "VideoDownloader", "config.json"),
            os.path.join(real_home, "PanDL"),
            os.path.join(real_home, ".config"),
            os.path.join(real_home, ".config", "VideoDownloader"),
            os.path.join(real_home, ".config", "LinkDownloader"),
            os.path.join(real_home, ".config", "PanDL"),
            os.path.join(real_home, "Downloads", "链接解析下载器"),
            "",
            None,
        ]
        for bad in forbidden_cases:
            with self.subTest(path=bad):
                with self.assertRaises(iso.TestIsolationError):
                    iso.assert_isolated_path(bad, label="test candidate")

    def test_guard_fires_on_symlink_escaping_to_real_data(self) -> None:
        real_home = iso.real_home_dirs()[0]
        target = os.path.join(real_home, "Library", "Application Support", "VideoDownloader")
        with tempfile.TemporaryDirectory(dir=_ISO_ROOT) as td:
            link = os.path.join(td, "sneaky-link")
            os.symlink(target, link)
            with self.assertRaises(iso.TestIsolationError):
                iso.assert_isolated_path(link, label="symlinked data dir")

    def test_guard_allows_temp_paths_with_app_names(self) -> None:
        real_home = iso.real_home_dirs()[0]
        with tempfile.TemporaryDirectory(dir=_ISO_ROOT) as td:
            for ok_path in (
                os.path.join(td, "VideoDownloader"),
                os.path.join(td, "Library", "Application Support", "VideoDownloader"),
                os.path.join(td, "Library", "Preferences", "io.github.linkdownloader.mac.plist"),
                os.path.join(td, ".config", "LinkDownloader"),
                # Windows runners put %TEMP% under %USERPROFILE%\AppData\Local\Temp
                os.path.join(real_home, "AppData", "Local", "Temp", "vd-test-123", "appdata", "VideoDownloader"),
                os.path.join(real_home, "AppData", "Local", "Temp", "vd-test-123", "home", "Downloads", "链接解析下载器"),
            ):
                resolved = iso.assert_isolated_path(ok_path, label="temp candidate")
                self.assertTrue(resolved)

    def test_runtime_guard_fires_on_unisolated_env_and_module_state(self) -> None:
        real_home = iso.real_home_dirs()[0]

        with mock.patch.dict(os.environ, {"APPDATA": os.path.join(real_home, "Library", "Application Support")}):
            with self.assertRaises(iso.TestIsolationError):
                iso.assert_runtime_isolated(check_loaded_modules=False)

        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("APPDATA", None)
            with self.assertRaises(iso.TestIsolationError):
                iso.assert_runtime_isolated(check_loaded_modules=False)

        with mock.patch.dict(os.environ, {"HOME": real_home}):
            with self.assertRaises(iso.TestIsolationError):
                iso.assert_runtime_isolated(check_loaded_modules=False)

        with mock.patch.dict(os.environ, {"USERPROFILE": real_home}):
            with self.assertRaises(iso.TestIsolationError):
                iso.assert_runtime_isolated(check_loaded_modules=False)

        with mock.patch.dict(os.environ, {"LOCALAPPDATA": os.path.join(real_home, "AppData", "Local")}):
            with self.assertRaises(iso.TestIsolationError):
                iso.assert_runtime_isolated(check_loaded_modules=False)

        with mock.patch.dict(os.environ, {"XDG_CONFIG_HOME": os.path.join(real_home, ".config")}):
            with self.assertRaises(iso.TestIsolationError):
                iso.assert_runtime_isolated(check_loaded_modules=False)

        with mock.patch.object(config, "DATA", os.path.join(real_home, "VideoDownloader")):
            with self.assertRaises(iso.TestIsolationError):
                iso.assert_runtime_isolated(check_loaded_modules=True)

        with self.assertRaises(iso.TestIsolationError):
            iso.assert_keychain_service_isolated("LinkDownloader")

        if sys.platform == "darwin":
            from apple.macos import mac_native

            with mock.patch.object(mac_native, "_SERVICE", "LinkDownloader"):
                with self.assertRaises(iso.TestIsolationError):
                    iso.assert_runtime_isolated(check_loaded_modules=True)

    def test_subprocess_guard_catches_import_before_isolation(self) -> None:
        """Importing app.config before install_test_isolation() must fail the guard immediately."""
        real_home = iso.real_home_dirs()[0]
        env = {k: v for k, v in os.environ.items() if k not in ("APPDATA", "LD_TEST_ISOLATION_ROOT")}
        # Point HOME at a fresh temp dir so this probe never touches real ~/VideoDownloader on disk,
        # while passing real_home to assert_runtime_isolated via mock to prove the guard catches it.
        with tempfile.TemporaryDirectory(dir=_ISO_ROOT) as fake_real:
            env["HOME"] = fake_real
            code = (
                "import sys\n"
                f"sys.path.insert(0, {ROOT!r})\n"
                "from app import config\n"
                "from apple.shared import test_isolation as iso\n"
                f"iso.assert_runtime_isolated(check_loaded_modules=True, extra_real_homes=({fake_real!r}, {real_home!r}))\n"
            )
            proc = subprocess.run([sys.executable, "-c", code], env=env, capture_output=True, text=True)
            self.assertNotEqual(proc.returncode, 0, "Expected guard to fail when app.config imported unisolated")
            self.assertIn("TestIsolationError", proc.stderr)

    def test_ios_bridge_test_keeps_app_config_isolated_in_clean_env(self) -> None:
        """Importing test_ios_bridge in a clean env without APPDATA must isolate app.config.DATA."""
        env = {k: v for k, v in os.environ.items() if k not in ("APPDATA", "LD_TEST_ISOLATION_ROOT")}
        env["HOME"] = iso.real_home_dirs()[0]
        code = (
            "import os, sys\n"
            f"sys.path.insert(0, {os.path.join(ROOT, 'ios', 'LinkDownloader', 'Python')!r})\n"
            "import test_ios_bridge\n"
            "test_ios_bridge.ios_bridge._ensure_bridge()._settings()\n"
            "from app import config\n"
            "from apple.shared.test_isolation import assert_runtime_isolated\n"
            "assert_runtime_isolated(check_loaded_modules=True)\n"
            "print(config.DATA)\n"
        )
        proc = subprocess.run([sys.executable, "-c", code], env=env, capture_output=True, text=True, check=True)
        resolved = os.path.realpath(proc.stdout.strip().splitlines()[-1])
        self.assertFalse(resolved.startswith(os.path.join(iso.real_home_dirs()[0], "VideoDownloader")))


if __name__ == "__main__":
    unittest.main(verbosity=2)
