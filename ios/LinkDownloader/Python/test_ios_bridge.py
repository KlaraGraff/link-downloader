"""Host Python 3 unit tests for `ios_bridge.py` (WO-01):
- Whitelist dispatch & error envelopes
- `_Progress` 0.25 s throttling, immediate stage-change flush, local Event cancel
- `_Caps` VP9 filtering & tuple caching
- `_ios_join_motion` Live Photo pairing (mixed + all-live galleries)
- `handoff_export` / `handoff_import` over real `fastdl.py` `.part.vdstate` files
- `VDS1` encryption round-trip through `app/secure_store.py` + `_Crypto` proxy
"""

from __future__ import annotations

import base64
import json
import os
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from types import SimpleNamespace

REPO_ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO_ROOT / "ios" / "LinkDownloader" / "Python"))
sys.path.insert(0, str(REPO_ROOT / "android" / "app" / "src" / "main" / "python"))
sys.path.insert(0, str(REPO_ROOT))

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation  # noqa: E402

install_test_isolation(prefix="ld-ios-bridge-test-")

import ios_bridge  # noqa: E402


class IosBridgeUnitTests(unittest.TestCase):
    def setUp(self) -> None:
        assert_runtime_isolated()

    def tearDown(self) -> None:
        ios_bridge._set_host_call_for_test(None)
        assert_runtime_isolated()

    def test_dispatch_rejects_unknown_function(self) -> None:
        raw = ios_bridge.dispatch("not_in_whitelist", "{}")
        env = json.loads(raw)
        self.assertFalse(env["ok"])
        self.assertEqual(env["code"], "unknown_function")

    def test_progress_throttling_stage_change_and_local_cancel(self) -> None:
        calls: list[tuple[str, dict]] = []

        def fake_host(kind: str, payload: str) -> str:
            calls.append((kind, json.loads(payload)))
            return '{"ok":true}'

        ios_bridge._set_host_call_for_test(fake_host)
        cancel_ev = threading.Event()
        prog = ios_bridge._Progress("task-1", cancel_ev)

        self.assertFalse(prog.is_cancelled())
        prog.on_progress(100, 1000, 50, "视频 1/2")
        # Same stage within 0.25 s must be throttled.
        prog.on_progress(200, 1000, 50, "视频 1/2")
        self.assertEqual(len(calls), 1)

        # Stage change must flush immediately without waiting 0.25 s.
        prog.on_progress(500, 1000, 80, "音频 2/2")
        self.assertEqual(len(calls), 2)
        self.assertEqual(calls[-1][1]["stage"], "音频 2/2")

        # After 0.26 s, same stage emits again.
        time.sleep(0.26)
        prog.on_progress(800, 1000, 90, "音频 2/2")
        self.assertEqual(len(calls), 3)

        cancel_ev.set()
        self.assertTrue(prog.is_cancelled())

    def test_caps_always_excludes_vp9_and_caches_results(self) -> None:
        calls: list[dict] = []

        def fake_host(kind: str, payload: str) -> str:
            self.assertEqual(kind, "caps.container_for")
            d = json.loads(payload)
            calls.append(d)
            return json.dumps({"container": "mp4" if d["codec"] == "av1" else ""})

        ios_bridge._set_host_call_for_test(fake_host)
        caps = ios_bridge._Caps()

        # VP9 must short-circuit locally without even calling host.
        self.assertEqual(caps.container_for("vp9", 3840, 2160, 60, False), "")
        self.assertEqual(len(calls), 0)

        # AV1 queries host once and caches.
        self.assertEqual(caps.container_for("av1", 1920, 1080, 30, False), "mp4")
        self.assertEqual(caps.container_for("av1", 1920, 1080, 30.2, False), "mp4")
        self.assertEqual(len(calls), 1)

    def test_ios_join_motion_pairs_live_photos_without_empty_files(self) -> None:
        jobs = [
            (1, ["u1"], {}, "jpg", False),
            (1, ["v1"], {}, "mp4", True),
            (2, ["u2"], {}, "jpg", False),
        ]
        files = ["/work/img_01.jpg", "/work/img_01.mp4", "/work/img_02.jpg"]

        returned = ios_bridge._ios_join_motion(jobs, files)
        # Non-empty return keeps android_bridge.download's `files[0]` safe.
        self.assertEqual(returned, files)
        self.assertEqual(
            ios_bridge._tls.live_pairs,
            [{"photo": "/work/img_01.jpg", "video": "/work/img_01.mp4"}],
        )
        self.assertEqual(ios_bridge._tls.standalone_files, ["/work/img_02.jpg"])

    def test_handoff_export_and_import_partial_and_complete(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            part_path = os.path.join(tmp, "BV1test.137.mp4.part")
            state_path = part_path + ".vdstate"
            final_path = os.path.join(tmp, "BV1test.137.mp4")

            # Prepare a 1000-byte sparse `.part` file and `.vdstate` with two unfinished segments.
            with open(part_path, "wb") as fh:
                fh.truncate(1000)
            with open(state_path, "w", encoding="utf-8") as fh:
                json.dump(
                    {
                        "total": 1000,
                        "segments": [
                            [0, 500, 100],   # remaining [100, 500)
                            [500, 1000, 0],  # remaining [500, 1000)
                        ],
                    },
                    fh,
                )

            # Export via dispatch
            exp_env = json.loads(
                ios_bridge.dispatch(
                    "handoff_export",
                    json.dumps({"task_id": "t-handoff", "work_dir": tmp}),
                )
            )
            self.assertTrue(exp_env["ok"])
            payload = exp_env["data"]
            self.assertTrue(payload["supportsBackgroundHandoff"])
            self.assertEqual(len(payload["streams"]), 1)
            stream = payload["streams"][0]
            self.assertEqual(stream["totalBytes"], 1000)
            self.assertEqual(
                stream["remainingRanges"],
                [
                    {"streamIndex": 0, "startOffset": 100, "endOffset": 500},
                    {"streamIndex": 0, "startOffset": 500, "endOffset": 1000},
                ],
            )

            # Partial import: middle split of [100, 500) -> leaves [100, 200) and [300, 500) plus [500, 1000) = [300, 1000)
            imp1_env = json.loads(
                ios_bridge.dispatch(
                    "handoff_import",
                    json.dumps(
                        {
                            "task_id": "t-handoff",
                            "done_ranges": [
                                {"partFilePath": part_path, "startOffset": 200, "endOffset": 300}
                            ],
                        }
                    ),
                )
            )
            self.assertTrue(imp1_env["ok"])
            self.assertEqual(imp1_env["data"]["completedFiles"], [])
            self.assertEqual(imp1_env["data"]["remainingBytes"], 800)
            self.assertTrue(os.path.exists(state_path))
            with open(state_path, encoding="utf-8") as fh:
                st1 = json.load(fh)
            self.assertEqual(st1["segments"], [[100, 200, 0], [300, 1000, 0]])

            # Complete remaining ranges -> deletes .vdstate and atomically renames .part -> final file.
            imp2_env = json.loads(
                ios_bridge.dispatch(
                    "handoff_import",
                    json.dumps(
                        {
                            "task_id": "t-handoff",
                            "done_ranges": [
                                {"partFilePath": part_path, "startOffset": 100, "endOffset": 200},
                                {"partFilePath": part_path, "startOffset": 300, "endOffset": 1000},
                            ],
                        }
                    ),
                )
            )
            self.assertTrue(imp2_env["ok"])
            self.assertEqual(imp2_env["data"]["remainingBytes"], 0)
            self.assertEqual(imp2_env["data"]["completedFiles"], [final_path])
            self.assertFalse(os.path.exists(state_path))
            self.assertFalse(os.path.exists(part_path))
            self.assertTrue(os.path.exists(final_path))

    def test_handoff_export_rejects_hls_streams(self) -> None:
        ab = ios_bridge._ensure_bridge()
        key = "TestHLS:123"
        hls_fmt = {"format_id": "hls-1", "url": "https://cdn.example/master.m3u8", "protocol": "m3u8_native"}
        opt = SimpleNamespace(kind="video", streams=[("hls-1", 0)])
        with ab._lock:
            ab._infos[key] = ({"id": "123", "formats": [hls_fmt]}, [opt])
        try:
            with tempfile.TemporaryDirectory() as tmp:
                res = ios_bridge.handoff_export("t-hls", work_dir=tmp, key=key, index=0)
                self.assertFalse(res["supportsBackgroundHandoff"])
                self.assertEqual(res["streams"], [])
        finally:
            with ab._lock:
                ab._infos.pop(key, None)

    def test_secure_store_vds1_roundtrip_via_crypto_proxy(self) -> None:
        from app import secure_store

        # Deterministic XOR stand-in for Swift AES-GCM callback in host Python test.
        def fake_host(kind: str, payload: str) -> str:
            raw = base64.b64decode(json.loads(payload)["b64"])
            transformed = bytes(b ^ 0x5A for b in raw)
            return json.dumps({"ok": True, "b64": base64.b64encode(transformed).decode("ascii")})

        ios_bridge._set_host_call_for_test(fake_host)
        crypto = ios_bridge._Crypto()
        old_backend = secure_store._backend
        try:
            secure_store.set_backend(
                lambda data: base64.b64decode(crypto.encrypt(base64.b64encode(data).decode("ascii"))),
                lambda blob: base64.b64decode(crypto.decrypt(base64.b64encode(blob).decode("ascii"))),
            )
            with tempfile.TemporaryDirectory() as tmp:
                bin_path = os.path.join(tmp, "youtube.com.bin")
                secret = b"SESSDATA=ios_roundtrip_ok"
                secure_store.write(bin_path, secret)
                with open(bin_path, "rb") as fh:
                    raw_disk = fh.read()
                self.assertTrue(raw_disk.startswith(b"VDS1"))
                self.assertNotIn(secret, raw_disk)
                self.assertEqual(secure_store.read(bin_path), secret)
        finally:
            secure_store._backend = old_backend

    def test_testflight_env_disables_online_core_update(self) -> None:
        prev = os.environ.get("LD_DISABLE_CORE_UPDATE")
        os.environ["LD_DISABLE_CORE_UPDATE"] = "1"
        try:
            for fn in ("core_latest", "core_update", "core_reset"):
                raw = ios_bridge.dispatch(fn, json.dumps({"channel": "stable"}))
                env = json.loads(raw)
                self.assertTrue(env["ok"])
                self.assertFalse(env["data"]["ok"])
                self.assertIn("已禁用", env["data"]["error"])
            raw = ios_bridge.dispatch("app_check", json.dumps({"current": "2.8.1"}))
            env = json.loads(raw)
            self.assertTrue(env["ok"])
            self.assertFalse(env["data"]["ok"])
            self.assertIn("已禁用", env["data"]["error"])
        finally:
            if prev is None:
                os.environ.pop("LD_DISABLE_CORE_UPDATE", None)
            else:
                os.environ["LD_DISABLE_CORE_UPDATE"] = prev

    def test_app_check_uses_fork_ios_releases_in_sideload_mode(self) -> None:
        from unittest import mock
        from apple.shared import app_update_apple

        prev = os.environ.pop("LD_DISABLE_CORE_UPDATE", None)
        fake_rel = {
            "version": "2.8.1-apple.4",
            "page": "https://github.com/KlaraGraff/link-downloader/releases/tag/v2.8.1-apple.4",
            "download": "https://github.com/KlaraGraff/link-downloader/releases/download/v2.8.1-apple.4/LinkDownloader-2.8.1-ios.4-unsigned.ipa",
            "notes": "### 新功能\n- iOS 测试",
            "sections": [{"title": "新功能", "items": ["iOS 测试"]}],
            "published": "2026-12-16T00:00:00Z",
            "size": 12345,
            "digest": "",
            "name": "LinkDownloader-2.8.1-ios.4-unsigned.ipa",
            "mirror": "",
            "mirror_zip": "",
        }
        try:
            # Bare APP_VERSION from Info.plist resolves to combined apple_release suffix
            with mock.patch.object(app_update_apple, "check", return_value=fake_rel) as m_check:
                raw = ios_bridge.dispatch("app_check", json.dumps({"current": app_update_apple.APP_VERSION}))
            m_check.assert_called_once_with("ios", current=app_update_apple.current_version("ios"))
            env = json.loads(raw)
            self.assertTrue(env["ok"])
            self.assertTrue(env["data"]["ok"])
            self.assertEqual(env["data"]["version"], "2.8.1-apple.4")
            self.assertIn("KlaraGraff/link-downloader", env["data"]["page"])

            # Explicit older or suffixed version is forwarded untouched
            with mock.patch.object(app_update_apple, "check", return_value=fake_rel) as m_check2:
                ios_bridge.dispatch("app_check", json.dumps({"current": "2.8.0"}))
            m_check2.assert_called_once_with("ios", current="2.8.0")
        finally:
            if prev is not None:
                os.environ["LD_DISABLE_CORE_UPDATE"] = prev

    def test_set_proxy_updates_env_and_android_bridge_settings(self) -> None:
        keys = ("HTTP_PROXY", "HTTPS_PROXY", "http_proxy", "https_proxy", "ALL_PROXY", "all_proxy")
        saved = {k: os.environ.get(k) for k in keys}
        prev_proxy = ios_bridge._current_proxy
        try:
            raw = ios_bridge.dispatch("set_proxy", json.dumps({"proxy": "socks5://127.0.0.1:1080"}))
            env = json.loads(raw)
            self.assertTrue(env["ok"])
            self.assertEqual(env["data"]["proxy"], "socks5://127.0.0.1:1080")
            for k in keys:
                self.assertEqual(os.environ.get(k), "socks5://127.0.0.1:1080")
            self.assertEqual(ios_bridge._ensure_bridge()._settings().proxy, "socks5://127.0.0.1:1080")

            raw_clear = ios_bridge.dispatch("set_proxy", json.dumps({"proxy": ""}))
            env_clear = json.loads(raw_clear)
            self.assertTrue(env_clear["ok"])
            self.assertEqual(env_clear["data"]["proxy"], "")
            for k in keys:
                self.assertNotIn(k, os.environ)
            self.assertEqual(ios_bridge._ensure_bridge()._settings().proxy, "")
        finally:
            ios_bridge._current_proxy = prev_proxy
            for k, v in saved.items():
                if v is None:
                    os.environ.pop(k, None)
                else:
                    os.environ[k] = v

    def test_help_json_returns_ios_specific_content_without_android_wording(self) -> None:
        raw = ios_bridge.dispatch("help_json", "{}")
        env = json.loads(raw)
        self.assertTrue(env["ok"])
        data = env["data"]
        self.assertTrue(data["tour"])
        self.assertEqual([g[0] for g in data["groups"]], ["最常遇到的问题", "用法", "其它问题"])

        all_entries = list(data["tour"])
        for _group_name, entries in data["groups"]:
            all_entries.extend(entries)
        self.assertGreaterEqual(len(all_entries), 20)

        full_text = "\n".join(f"{t}\n{b}" for t, b in all_entries)
        for ios_term in ("照片", "文件", "Share Sheet", "保存到相册", "后台", "代理", "实况照片"):
            self.assertIn(ios_term, full_text, f"Missing expected iOS term: {ios_term}")

        forbidden_android_terms = (
            "安卓",
            "Android",
            "电池优化",
            "自启动",
            "后台高耗电",
            "动态照片",
            "下载/链接解析下载器",
            "Download",
            "文件管理",
            "MX Player",
            "狐猴浏览器",
            "Lemur",
            "纯血鸿蒙",
            "HarmonyOS",
            ".apk",
            "谷歌云盘",
            "Google Drive",
            "未知来源",
            "未知应用",
            "通知栏",
            "vivo",
            "OPPO",
            "小米",
            "华为",
            "荣耀",
        )
        for bad in forbidden_android_terms:
            self.assertNotIn(bad, full_text, f"Found Android-specific wording in iOS help: {bad}")

        # Explain deep-link titles must remain intact.
        from app import help_guide

        titles = {t for t, _ in all_entries}
        for key in ("FAIL", "LOGIN", "PROXY", "X_VIDEO", "CANT", "YT_BOT", "CHANNELS", "BILI"):
            self.assertIn(getattr(help_guide, key), titles)


if __name__ == "__main__":
    unittest.main()
