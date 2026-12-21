"""Mac-only danmaku settings and the corresponding desktop hints."""

import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, patch

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation

ROOT = install_test_isolation(prefix="ld-danmaku-")

from apple.macos import bootstrap, wording  # noqa: E402

bootstrap.install_core_adapters()

from app import config, help_guide  # noqa: E402

assert_runtime_isolated()


class DanmakuDefaultsTests(unittest.TestCase):
    def test_shared_settings_unchanged(self):
        shared = config.Settings.__base__()
        self.assertIs(shared.save_danmaku, False)
        self.assertIs(shared.burn_danmaku, True)

    def test_fresh_and_saved_settings(self):
        cases = [
            (None, True, False),
            ({"save_danmaku": False}, False, False),
            ({"burn_danmaku": True}, True, True),
            ({"save_danmaku": False, "burn_danmaku": True}, False, True),
        ]
        for data, save, burn in cases:
            with self.subTest(data=data), tempfile.TemporaryDirectory(dir=ROOT) as directory:
                path = Path(directory) / "settings.json"
                if data is not None:
                    path.write_text(json.dumps(data))
                with patch.object(config, "CONFIG_PATH", str(path)):
                    settings = config.Settings.load()
                self.assertIs(settings.save_danmaku, save)
                self.assertIs(settings.burn_danmaku, burn)
                if data is None:
                    self.assertFalse(path.exists())
                else:
                    self.assertEqual(path.read_text(), json.dumps(data))

    def test_help_and_faq(self):
        usage = dict(help_guide.items(help_guide.USAGE, "pc"))["字幕、弹幕、封面"]
        self.assertIn("默认下载**原视频和单独的 .danmaku.ass 弹幕文件**", usage)
        self.assertIn("想把弹幕画进视频，或调整弹幕显示范围", usage)
        title = "B站 视频带不带弹幕，在哪里改？"
        faq = dict(help_guide.items(help_guide.FAQ, "pc"))[title]
        self.assertIn("Mac 默认下载原视频和单独的 .danmaku.ass", faq)
        self.assertIn("内置播放器读取同名 XML", faq)
        self.assertIn("打开「生成『弹幕版』视频」", faq)
        self.assertIn("弹幕版和原视频都要：再打开", faq)
        self.assertIn("外部播放器（如 IINA、VLC）加载 .danmaku.ass", faq)
        original = next(item for item in help_guide.FAQ if item["t"] == title)
        self.assertEqual(dict(help_guide.items(help_guide.FAQ, "phone"))[title], original["phone"])

    def test_settings_descriptions_and_live_tips(self):
        bootstrap.install_gui_adapters()
        from app import gui, results_page, settings_dialog

        settings = config.Settings()
        panel = Mock(s=settings)
        with patch.object(settings_dialog, "Combo"):
            settings_dialog.SettingsPanel._page_danmaku(panel, None)
        hints = {call.args[1]: wording.wording(call.args[2]) for call in panel._row.call_args_list}
        self.assertIn("默认开启", hints["下载弹幕"])
        self.assertIn("默认关闭", hints["生成「弹幕版」视频"])
        for module in (gui, results_page):
            label, tip = module.danmaku_tag(settings)
            self.assertEqual(label, "弹幕")
            for text in (tip, module.danmaku_chip_tip(settings)):
                self.assertIn(".danmaku.ass", text)
                self.assertIn("内置播放器读取同名 XML", text)
                self.assertIn("外部播放器（如 IINA、VLC）加载该 .danmaku.ass 文件", text)
            self.assertEqual(module.danmaku_tag(config.Settings(burn_danmaku=True))[0], "弹幕版")
            self.assertEqual(module.danmaku_tag(config.Settings(save_danmaku=False))[0], "有弹幕")
