"""Upstream contract tests: verify all adapted upstream symbols, signatures, and runtime hooks.

Fails fast when an upstream upgrade changes a function signature that Apple adapters depend on.
"""

from __future__ import annotations

import inspect
import json
import os
import sys
import tempfile
import time
import unittest
from unittest import mock

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
if ROOT not in sys.path:
    sys.path.insert(0, ROOT)

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation  # noqa: E402

install_test_isolation(prefix="ld-contracts-test-")

from apple.macos import bootstrap  # noqa: E402

if sys.platform == "darwin":
    bootstrap.install_core_adapters()

assert_runtime_isolated()


class UpstreamContractTests(unittest.TestCase):
    def setUp(self):
        assert_runtime_isolated()

    def test_core_upstream_signatures(self):
        from app import app_update, core, danmaku, gdrive, help_guide, logsafe, proc_job, runtime_update, secure_store

        self.assertEqual(list(inspect.signature(secure_store.set_backend).parameters), ["protect_fn", "unprotect_fn"])
        self.assertEqual(list(inspect.signature(gdrive.to_recycle_bin).parameters), ["path"])
        self.assertEqual(list(inspect.signature(logsafe.redact).parameters), ["text"])
        self.assertEqual(list(inspect.signature(help_guide._text).parameters), ["e", "platform"])
        self.assertEqual(list(inspect.signature(help_guide.items).parameters), ["entries", "platform"])
        self.assertEqual(list(inspect.signature(help_guide.groups).parameters), ["platform"])
        self.assertIn("platform", inspect.signature(app_update.check).parameters)
        self.assertIn("platform", inspect.signature(app_update.parse_release).parameters)
        self.assertIn("platform", inspect.signature(app_update.parse_notes).parameters)
        self.assertTrue(callable(proc_job.install))
        self.assertTrue(callable(proc_job.stay_awake))
        self.assertTrue(callable(proc_job.detached))
        self.assertTrue(callable(danmaku.to_ass))
        self.assertTrue(callable(runtime_update.install))
        self.assertTrue(callable(core.ffmpeg_dir))

    def test_gui_upstream_signatures(self):
        from app import gui, hotkey, pan, single_instance, ui_kit, update_ui

        self.assertIn("instance", inspect.signature(gui.run).parameters)
        self.assertEqual(list(inspect.signature(gui.setup_app).parameters), ["argv"])
        self.assertIn("seq", inspect.signature(hotkey.parse).parameters)
        self.assertTrue(hasattr(hotkey, "GlobalHotkey"))
        self.assertEqual(list(inspect.signature(ui_kit.reveal_in_explorer).parameters), ["path", "inside"])
        self.assertTrue(hasattr(update_ui, "APP_VERSION"))
        self.assertTrue(hasattr(single_instance, "SingleInstance"))
        self.assertTrue(callable(pan.engine_path))

    def test_mac_instance_has_every_upstream_method(self):
        # The window polls the instance several times a second; a missing method fails on every poll.
        from app.single_instance import SingleInstance
        from apple.macos.adapters.single_instance import MacSingleInstance

        wanted = {n for n, f in vars(SingleInstance).items() if callable(f) and not n.startswith("_")}
        self.assertLessEqual(wanted, set(vars(MacSingleInstance)))
        self.assertFalse(MacSingleInstance.ai_requested(None))

    @unittest.skipUnless(sys.platform == "darwin", "macOS only")
    def test_zero_arg_stay_awake_auto_releases(self):
        from app import proc_job
        from apple.macos import mac_native
        from apple.macos.adapters import proc_job as pj_adapter
        from apple.macos.tests.native_fakes import fake_caffeinate

        proc = self.enterContext(fake_caffeinate())
        try:
            pj_adapter.stay_awake(idle_timeout=0.35)
            self.assertIsNotNone(mac_native._awake)
            # Zero-arg call via upstream proc_job.stay_awake() must also work
            proc_job.stay_awake()
            self.assertIsNotNone(mac_native._awake)
            # Short idle timeout auto-releases without blocking caller
            pj_adapter.stay_awake(idle_timeout=0.25)
            time.sleep(0.45)
            self.assertIsNone(mac_native._awake)
            proc.terminate.assert_called_once_with()
        finally:
            proc_job.stay_awake(False)

    def test_human_check_window_is_followed_without_reading_titles(self):
        from app import browser

        backend, rows = mock.Mock(), [(7, True), (8, False)]
        with mock.patch.object(browser, "_platform", backend), mock.patch.object(browser, "profile_processes", lambda *_: rows):
            backend.plain_open.return_value = True
            self.assertEqual(browser.plain_titles(), ([""], [7]))
            backend.plain_open.return_value = False     # the window was closed, the browser itself keeps running
            self.assertEqual(browser.plain_titles([7]), ([], [7]))
            rows.clear()
            self.assertEqual(browser.plain_titles([7]), ([], []))

    def test_human_check_text_asks_to_close_the_window(self):
        from unittest.mock import patch

        from apple.macos import wording

        text = "做完以后窗口会自己收起来，接着往下走。没有弹出验证、网页能正常看的，或者做完了窗口还在：关掉那个 Chrome 窗口"
        with patch.object(wording, "MAC", True):
            self.assertTrue(wording.needs_wording(text))
            self.assertEqual(wording.wording(text), "做完以后，关掉那个 Chrome 窗口")
        with open(os.path.join(ROOT, "app", "login_ui.py"), encoding="utf-8") as f:
            self.assertIn("做完以后窗口会自己收起来，接着往下走。没有弹出验证、网页能正常看的，或者做完了窗口还在：", f.read())

    @unittest.skipUnless(sys.platform == "darwin", "macOS only")
    def test_qt_wording_polish_filter_offscreen(self):
        os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
        from PySide6.QtCore import QEvent
        from PySide6.QtWidgets import QApplication, QLabel, QLineEdit
        from apple.macos.wording import install_qt_wording_filter

        app = QApplication.instance() or QApplication([])
        install_qt_wording_filter(app)

        lbl = QLabel(r"登录信息只保存在本机（%APPDATA%\VideoDownloader），关闭窗口时缩小到托盘。")
        lbl.setToolTip("搜索下载记录和分区（Ctrl+K）")
        app.sendEvent(lbl, QEvent(QEvent.Polish))
        self.assertIn("~/Library/Application Support/VideoDownloader", lbl.text())
        self.assertNotIn("托盘", lbl.text())
        self.assertIn("⌘K", lbl.toolTip())

        edit = QLineEdit()
        edit.setPlaceholderText("例如 Ctrl+Alt+D")
        app.sendEvent(edit, QEvent(QEvent.Polish))
        self.assertEqual(edit.placeholderText(), "例如 Ctrl+Option+D")

    @unittest.skipUnless(sys.platform == "darwin", "macOS only")
    def test_danmaku_default_font_uses_pingfang(self):
        from app import danmaku

        ass = danmaku.to_ass([(1.0, 1, 25, 0xFFFFFF, "测试")])
        self.assertIn("PingFang SC", ass)

    @unittest.skipUnless(sys.platform == "darwin", "macOS only")
    def test_os_startfile_polyfilled(self):
        self.assertTrue(hasattr(os, "startfile"))
        self.assertTrue(callable(os.startfile))

    @unittest.skipUnless(sys.platform == "darwin", "macOS only")
    def test_browser_backend_and_runtime_hooks_installed(self):
        from app import browser, runtime_update
        from apple.macos.adapters import browser as adapter

        self.assertIsNotNone(browser._platform)
        self.assertIsInstance(browser._platform, adapter.MacBrowserBackend)
        self.assertTrue(callable(browser.set_platform_backend))
        from apple.macos.tests.native_fakes import browser_children

        with mock.patch.object(adapter, "subprocess") as commands:
            self.assertEqual(browser._platform.profile_processes(browser.PROFILE_DIR), [])
            commands.run.assert_not_called()
        with browser_children(), mock.patch.object(adapter, "subprocess") as commands:
            self.assertEqual(browser.installed(), [])
            self.assertEqual(browser.profile_processes(), [])
            commands.run.assert_not_called()

        # Exercise production parsing separately against synthetic command lines.
        exe = "/fixtures/Browser"
        profile = f"--user-data-dir={browser.PROFILE_DIR}"
        rows = f"11 {exe} {profile}\n12 {exe} {profile} --type=renderer\n13 {exe} {profile}-page-1\n"
        with mock.patch.object(browser._platform, "installed", return_value=[("Chrome", exe)]):
            processes = browser._platform._parse_processes(browser.PROFILE_DIR, rows)
        self.assertIsInstance(processes, list)
        self.assertEqual(processes, [(11, True), (12, False)])
        self.assertIn("apple-darwin", runtime_update._asset_name())
        self.assertTrue(runtime_update.supported())

    @unittest.skipUnless(sys.platform == "darwin", "macOS only")
    def test_gui_adapters_apply_theme_pan_and_version(self):
        os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
        from app import gui, pan, settings_dialog, theme, update_ui
        from apple.macos.version import DISPLAY_VERSION, FORK_REPO

        bootstrap.install_gui_adapters()
        self.assertEqual(theme.DEFAULT_SANS, "PingFang SC")
        self.assertEqual(theme.MONO, "Menlo")
        self.assertEqual(theme.DEFAULT_LATIN, "Helvetica Neue")
        self.assertTrue(callable(pan.extra_env))
        self.assertEqual(gui.APP_VERSION, DISPLAY_VERSION)
        self.assertEqual(gui.GITHUB_URL, f"https://github.com/{FORK_REPO}")
        self.assertEqual(settings_dialog.APP_VERSION, DISPLAY_VERSION)
        self.assertEqual(update_ui.APP_VERSION, DISPLAY_VERSION)

    @unittest.skipUnless(sys.platform == "darwin", "macOS only")
    def test_about_page_terms_disclaimer_offscreen(self):
        os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
        from PySide6.QtCore import QUrl
        from PySide6.QtWidgets import QApplication, QPushButton, QVBoxLayout, QWidget
        from app import settings_dialog, theme
        from apple.macos.adapters import about_terms
        from apple.macos.version import FORK_REPO

        app = QApplication.instance() or QApplication([])
        theme.apply(app, "light")
        bootstrap.install_gui_adapters()

        class _StubPanel:
            _section = settings_dialog.SettingsPanel._section
            _row = settings_dialog.SettingsPanel._row
            _toggle = lambda self, _key: QWidget()  # noqa: E731
            _check_app = lambda self: None  # noqa: E731
            _import_legacy = lambda self: None  # noqa: E731
            show_page = lambda self, _key: None  # noqa: E731
            win = type("_W", (), {"notify": lambda *a, **k: None})()

        container = QWidget()
        lay = QVBoxLayout(container)
        panel = _StubPanel()
        settings_dialog.SettingsPanel._page_about(panel, lay)

        github_btns = [b for b in container.findChildren(QPushButton) if b.text() == "GitHub 项目主页"]
        self.assertEqual(len(github_btns), 1)
        with mock.patch.object(settings_dialog.QDesktopServices, "openUrl") as mock_open:
            github_btns[0].click()
        mock_open.assert_called_once_with(QUrl(f"https://github.com/{FORK_REPO}"))

        self.assertTrue(hasattr(panel, "about_terms_summary"))
        self.assertTrue(hasattr(panel, "about_terms_link"))
        summary_text = panel.about_terms_summary.text()
        self.assertIn("合法个人用途", summary_text)
        self.assertIn("DRM", summary_text)
        self.assertIn("自行承担", summary_text)
        self.assertIn("现状", summary_text)
        self.assertEqual(panel.about_terms_link.text(), "完整的使用条款与免责声明")

        md = about_terms.load_terms_markdown()
        self.assertIn("# Apple 版（macOS / iOS）使用条款与免责声明", md)
        self.assertIn("https://github.com/KlaraGraff/link-downloader/blob/apple/LICENSE", md)

        host = QWidget()
        host.resize(800, 600)
        dlg = about_terms.build_terms_dialog(host, md)
        self.assertIsNotNone(dlg)
        self.assertIn("合理使用范围", dlg.terms_viewer.toPlainText())

    @unittest.skipUnless(sys.platform == "darwin", "macOS only")
    def test_core_adapters_keep_android_update_check_on_upstream_api(self):
        from app import app_update
        from apple.shared import app_update_apple

        expected_upstream_api = app_update_apple.api_url_for("android")
        self.assertEqual(app_update._API, expected_upstream_api)

        payload = {
            "tag_name": "v2.9.0",
            "html_url": "https://github.com/MoyerZhang-Claude/link-downloader/releases/tag/v2.9.0",
            "published_at": "2026-12-16T00:00:00Z",
            "body": "### 修复\n- [安卓版] 测试修复\n",
            "assets": [
                {
                    "name": "LinkDownloader-2.9.0-android.apk",
                    "browser_download_url": "https://example.invalid/LinkDownloader-2.9.0-android.apk",
                    "size": 30_000_000,
                    "digest": "sha256:" + "ab" * 32,
                }
            ],
        }
        seen: list[str] = []

        class _Resp:
            def read(self):
                return json.dumps(payload).encode("utf-8")

            def __enter__(self):
                return self

            def __exit__(self, *a):
                return False

        class _FakeOpener:
            def open(self, req, timeout=10):
                seen.append(req.full_url)
                return _Resp()

        with mock.patch.object(app_update, "_opener", return_value=_FakeOpener()):
            rel = app_update.check("android", current="2.8.1")

        self.assertEqual(seen, [expected_upstream_api])
        self.assertIsNotNone(rel)
        self.assertEqual(rel["version"], "2.9.0")


if __name__ == "__main__":
    unittest.main(verbosity=2)
