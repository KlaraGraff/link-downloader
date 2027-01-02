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
import subprocess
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
import parse_results  # noqa: E402  # upstream 2.9: parse store (_lock/_infos) lives here, not in android_bridge


class IosBridgeUnitTests(unittest.TestCase):
    def setUp(self) -> None:
        assert_runtime_isolated()

    def tearDown(self) -> None:
        ios_bridge._set_host_call_for_test(None)
        assert_runtime_isolated()

    def test_ios_range_rejects_missing_or_mismatched_bounds_before_read(self):
        from app import fastdl
        ios_bridge._ensure_bridge()
        for header in ("", "bytes 0-3/8", "bytes 4-6/8", "bytes 4-7/9", "bytes 4-7/*", "bytes 4-7/8 junk"):
            with self.subTest(header=header):
                response = SimpleNamespace(status=206, headers={"Content-Range": header},
                                           close=lambda: None, read=lambda _: self.fail("read invalid range"))
                dl = fastdl.FastDownloader(["url"], {}, "", lambda *_: response)
                dl.total = 8
                with self.assertRaises(fastdl.DownloadFailed):
                    dl._fetch(fastdl._Seg(4, 8), fastdl._Conn(0), "url", [])

    def test_clip_and_fallback_reject_wrong_range_before_read(self):
        from app import clip, fastdl
        ios_bridge._ensure_bridge()
        closed = []
        response = SimpleNamespace(status=206, headers={"Content-Range": "bytes 0-3/8"},
                                   close=lambda: closed.append(True), read=lambda _: self.fail("invalid read"))
        reader = clip.RangeReader(["url"], {}, lambda *_: response)
        with self.assertRaises(fastdl.DownloadFailed):
            reader._get("url", 4, 8)
        ydl = SimpleNamespace(urlopen=lambda _: response)
        ios_bridge._guard_fallback_ranges(ydl, {"url": "url", "filesize": 8})
        request = SimpleNamespace(url="url", headers={"Range": "bytes=4-7"})
        for status, header in [(206, "bytes 0-3/8"), (206, "bytes 4-7/9"), (200, ""), (206, "")]:
            response.status = status
            response.headers["Content-Range"] = header
            with self.assertRaises(fastdl.DownloadFailed):
                ydl.urlopen(request)
        self.assertEqual(len(closed), 5)
        response.status = 206
        response.headers["Content-Range"] = "bytes 4-7/8"
        self.assertEqual(ydl.urlopen(request).status, 206)

    def test_fast_and_clip_reject_oversized_body_with_and_without_length(self):
        import io
        from app import clip, fastdl
        ios_bridge._ensure_bridge()
        for length in (None, "8", "4"):
            def get(*_):
                r = io.BytesIO(b"ABCDWXYZ")
                r.status = 206
                r.headers = {"Content-Range": "bytes 4-7/8"}
                if length:
                    r.headers["Content-Length"] = length
                return r

            with self.subTest(length=length, path="clip"), self.assertRaises(fastdl.DownloadFailed):
                clip.RangeReader(["url"], {}, get)._get("url", 4, 8)
            with self.subTest(length=length, path="fast"):
                dl = fastdl.FastDownloader(["url"], {}, "", get)
                dl.total, dl.done = 8, 4
                worker = fastdl._Conn(0)
                worker.file = io.BytesIO(b"ABCD")
                with self.assertRaises(fastdl.DownloadFailed):
                    dl._fetch(fastdl._Seg(4, 8), worker, "url", 1)
                self.assertEqual((dl.done, worker.file.getvalue()), (4, b"ABCD"))

    def test_fast_download_checks_exact_size_but_allows_missing_length(self):
        import contextlib
        import io
        from unittest.mock import patch
        from app import fastdl
        ab = ios_bridge._ensure_bridge()
        for body, status, length, valid in [(b"ABCD", 200, True, False), (b"ABCD", 206, True, False),
                                            (b"ABCD", 200, False, False), (b"\x00\x00\x00\x08ftyp", 200, False, True)]:
            def get(url, headers):
                r = io.BytesIO(body)
                r.status, r.headers = status, {"Content-Type": "video/mp4"}
                if length:
                    r.headers["Content-Length"] = str(len(body))
                if status == 206:
                    r.headers["Content-Range"] = "bytes " + headers["Range"][6:] + "/4"
                return r

            core = SimpleNamespace(new_ydl=lambda *_: contextlib.nullcontext(None), ydl_opener=lambda _: get,
                                   _Logger=lambda: None, base_options=lambda *_: {})
            fmt = dict(url="https://example.invalid/v", format_id="18", ext="mp4", filesize=8)
            with self.subTest(status=status, length=length, body=body), tempfile.TemporaryDirectory() as tmp, \
                 patch.object(ab, "_core", core), patch.object(ab, "_settings", lambda: None):
                def run():
                    return ab._fast_download({"id": "v"}, fmt, "18", tmp, SimpleNamespace(is_cancelled=lambda: False),
                                             lambda *_: None, {}, lambda *_: None)
                if valid:
                    self.assertEqual(Path(run()[0]).read_bytes(), body)
                else:
                    with self.assertRaises((fastdl.DownloadFailed, fastdl.ChangedStream)):
                        run()
                    self.assertFalse((Path(tmp) / "v.18.mp4").exists())

    def _init_bridge(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        ios_bridge._set_host_call_for_test(lambda *_: "{}")
        ios_bridge._fn_init({"files_dir": tmp.name + "/files", "cache_dir": tmp.name + "/cache"})

    def test_init_survives_a_damaged_history(self):
        code = """
import contextlib, json, sqlite3, sys
from pathlib import Path
sys.path[:0] = json.loads(sys.argv[1])
import ios_bridge
files = Path(sys.argv[2]); files.mkdir()
db = files / "history.db"
before = b""
if sys.argv[3] == "damaged":
    db.write_bytes(b"not a database" * 100)
elif sys.argv[3] == "new":
    pass
elif sys.argv[3] == "damaged-later":  # found only after the upgrade of an old web key has taken the lock
    from app.history import History
    with contextlib.closing(History(str(db)).conn) as conn, conn:
        conn.execute("INSERT INTO downloads (vkey, url, title) VALUES ('Generic:1', 'https://a.example/1', 'T')")
        size = conn.execute("PRAGMA page_size").fetchone()[0]
        page = conn.execute("SELECT rootpage FROM sqlite_master WHERE name='idx_parse_key'").fetchone()[0]
    with db.open("r+b") as fh:
        fh.seek((page - 1) * size)
        fh.write(b"\\xff" * size)
else:
    db.mkdir()
if db.is_file():
    before = db.read_bytes()
ios_bridge._set_host_call_for_test(lambda *_: "{}")
try:
    ios_bridge._fn_init({"files_dir": str(files), "cache_dir": str(files) + "-cache"})
except sqlite3.OperationalError as exc:
    print(exc, file=sys.stderr)
    print("raised", db.is_dir(), len(list(files.glob("history.db.*"))))
else:
    kept = [p.read_bytes() == before for p in files.glob("history.db.broken-*") if p.name[-4:] not in ("-wal", "-shm")]
    print(json.loads(ios_bridge.dispatch("parse_counts", "{}"))["ok"], kept, (files / "history.db.lost-notice").exists())
"""
        for state, expected in (("damaged", "True [True] True"), ("damaged-later", "True [True] True"),
                                ("new", "True [] False"), ("unusable", "raised True 0")):
            with self.subTest(state=state), tempfile.TemporaryDirectory() as tmp:
                out = subprocess.run([sys.executable, "-X", "utf8", "-c", code, json.dumps(sys.path), tmp + "/files", state],
                                     capture_output=True, text=True, timeout=60)
                self.assertEqual(out.stdout.strip().splitlines()[-1:], [expected], out.stderr)

    def test_init_replaces_android_only_parts(self):
        self._init_bridge()
        from app import comments, douyin_comments, douyin_detail, douyin_posts, fragfix
        key, iv = bytes(range(16)), bytes(range(16, 32))
        plain = b"link downloader " * 3 + b"\x10" * 16  # yt-dlp's helper adds no padding to full blocks
        from yt_dlp.aes import aes_cbc_encrypt_bytes
        data = bytes(aes_cbc_encrypt_bytes(plain, key, iv))
        if fragfix.aes_cbc is None:
            self.assertNotEqual(sys.platform, "darwin")
        else:
            self.assertEqual(fragfix.aes_cbc(data, key, iv), plain)
            for bad in ((data[:-1], key, iv), (data, key[:-1], iv), (data, key, iv[:-1])):
                with self.assertRaises(ValueError):
                    fragfix.aes_cbc(*bad)
        with self.assertRaisesRegex(RuntimeError, "iPhone/iPad"):
            douyin_posts.first("uid", ())
        with self.assertRaisesRegex(comments.CommentError, "iPhone/iPad"):
            douyin_comments.fetch(None, "https://www.douyin.com/video/1")
        # The shared caller unpacks the answer, so check it through the caller as well.
        self.assertEqual(douyin_detail.higher("1", 1, 1080), ([], ""))
        from app import extractors
        ie = next(c for c in vars(extractors).values() if isinstance(c, type) and "_page_formats" in vars(c))()
        self.assertEqual(ie._page_formats("1", 1, 1080, (), None, {}, {}), ([], ""))

    def test_link_that_only_mentions_pixiv_is_parsed_as_usual(self):
        self._init_bridge()
        import bridge_parse
        self.assertIsNone(bridge_parse._pixiv_result("https://example.invalid/?u=pixiv.net", "", None))

    def test_options_this_app_cannot_carry_out_are_not_listed(self):
        self._init_bridge()
        ab = ios_bridge._ensure_bridge()
        url = "https://example.invalid/v.mp4"
        info = {"id": "1", "title": "t", "extractor_key": "Generic", "webpage_url": url, "duration": 10, "formats": [
            {"format_id": "v", "url": url, "ext": "mp4", "vcodec": "avc1.64001f", "acodec": "mp4a.40.2", "height": 720, "protocol": "https"}]}
        kinds = [o.convert for o in ab._phone_options(info)[1]]
        self.assertIn("m4a", kinds)
        self.assertNotIn("mp3", kinds)
        post = {"id": "2", "title": "p", "extractor_key": "KuaishouShare", "webpage_url": url, "vd_photo_movie": True, "duration": 5,
                "vd_gallery": [{"url": "https://example.invalid/1.jpg", "ext": "jpg"}],
                "formats": [{"format_id": "music", "url": "https://example.invalid/a.m4a", "ext": "m4a", "vcodec": "none",
                             "acodec": "mp4a.40.2", "protocol": "https"}]}
        options = ab._phone_options(post)[1]
        self.assertEqual((options[0].convert, options[0].kind), ("photo_movie", "video"))
        with parse_results._lock:
            parse_results._infos["TestPhotoMovie"] = (post, options)
        try:
            self.assertIn("不支持截取", ios_bridge._fn_clip_prepare({"key": "TestPhotoMovie", "index": 0})["error"])
            with tempfile.TemporaryDirectory() as tmp:
                plan = ios_bridge.handoff_export(task_id="t", work_dir=tmp, key="TestPhotoMovie", index=0)
            self.assertFalse(plan["supportsBackgroundHandoff"])
            self.assertIn("配乐照片", plan["reason"])
        finally:
            with parse_results._lock:
                parse_results._infos.pop("TestPhotoMovie", None)
        rows = {row["save"] + str(row["compressed"]) for row in ab._option_rows(post, options)}
        self.assertEqual(rows & {"图片False", "图片True"}, {"图片False", "图片True"})

    def test_live_photo_parts_are_also_saved_alone_when_asked(self):
        jobs = [(1, [], {}, "jpg", False), (1, [], {}, "mp4", True), (2, [], {}, "jpg", False)]
        files = ["1.jpg", "1.mp4", "2.jpg"]
        for image, video, alone in ((False, False, ["2.jpg"]), (True, False, ["1.jpg", "2.jpg"]),
                                    (False, True, ["1.mp4", "2.jpg"]), (True, True, files)):
            with self.subTest(image=image, video=video):
                numbers: list[int] = []
                self.assertEqual(ios_bridge._ios_join_motion(jobs, files, numbers, keep_image=image, keep_video=video), files)
                self.assertEqual(ios_bridge._tls.live_pairs, [{"photo": "1.jpg", "video": "1.mp4"}])
                self.assertEqual(ios_bridge._tls.standalone_files, alone)
                self.assertEqual(numbers, [1, 1, 2])

    def _save_gallery(self, fmt, encode, pick=""):
        """Runs the shared download and the app's own step after it; the network and ImageIO are stand-ins."""
        self._init_bridge()
        ab = ios_bridge._ensure_bridge()
        from unittest import mock

        from app import core
        site = "https://example.invalid/"
        info = {"id": "g", "title": "p", "extractor_key": "Generic", "formats": [], "vd_gallery": [
            {"url": site + "1.jpg", "ext": "jpg", "live": {"url": site + "1.mp4", "ext": "mp4"}},
            {"url": site + "2.jpg", "ext": "jpg"}]}
        options = [o for o in ab._phone_options(info)[1] if o.format == fmt]
        self.assertEqual(len(options), 1, fmt)

        def fetch(_ydl, urls, _headers, path, on_bytes, _stop):
            Path(path).write_bytes((b"\0\0\0\x18ftypmp42" if path.endswith("mp4") else b"\xff\xd8\xff") + b"x" * 900)
            return 900, path

        key = "TestSave:" + fmt
        with parse_results._lock:
            parse_results._infos[key] = (info, options)
        try:
            with tempfile.TemporaryDirectory() as tmp, mock.patch.object(core, "fetch_file", fetch), \
                    mock.patch.object(ios_bridge, "_ensure_jsc_registered"):
                ios_bridge._set_host_call_for_test(encode)
                res = ios_bridge._fn_download({"key": key, "index": 0, "out_dir": tmp, "pick": pick, "want_subs": False})
                self.assertNotIn("error", res)
                paths = res["files"] + [p[k] for p in res.get("live_pairs") or [] for k in ("photo", "video")]
                self.assertTrue(all(os.path.isfile(p) for p in paths), paths)
                return res, [os.path.relpath(p, tmp) for p in res["files"]], [
                    os.path.relpath(p["photo"], tmp) for p in res.get("live_pairs") or []]
        finally:
            ios_bridge._set_host_call_for_test(None)
            with parse_results._lock:
                parse_results._infos.pop(key, None)

    @staticmethod
    def _shrink(kind, raw):
        if kind != "picture.encode":
            return json.dumps({"ok": False})
        Path(json.loads(raw)["dest"]).write_bytes(b"\xff\xd8\xffsmall")
        return json.dumps({"ok": True})

    def test_smaller_copies_replace_the_photo_of_a_live_photo_too(self):
        res, files, photos = self._save_gallery("gallery+motion+compressed", self._shrink)
        self.assertEqual((files, photos), (["encoded/p_02.jpg"], ["encoded/p_01.jpg"]))
        self.assertEqual((res["numbers"], res["live_pairs"][0]["number"], res["note"]), ([2], 1, ""))
        res, files, photos = self._save_gallery("gallery+live+motion+compressed", self._shrink)
        self.assertEqual((files, photos), (["encoded/p_01.jpg", "p_01.mp4", "encoded/p_02.jpg"], ["encoded/p_01.jpg"]))
        self.assertEqual(res["numbers"], [1, 1, 2])

    def test_pictures_that_cannot_shrink_stay_original_and_say_so(self):
        res, files, photos = self._save_gallery("gallery+motion+compressed", lambda *_a: json.dumps({"ok": False}))
        self.assertEqual((files, photos), (["p_02.jpg"], ["p_01.jpg"]))
        self.assertIn("2 张图片保留原图", res["note"])

    def test_video_only_saves_no_picture(self):
        res, files, photos = self._save_gallery("gallery+video", self._shrink)
        self.assertEqual((files, photos, res["numbers"]), (["p_01.mp4"], [], [1]))

    def test_unsupported_links_get_a_plain_card(self):
        self._init_bridge()
        ab = ios_bridge._ensure_bridge()
        from unittest.mock import patch
        for url in ("https://www.pixiv.net/artworks/1", "https://drive.uc.cn/s/abcdef", "pan.xunlei.com/s/abcdefgh"):
            with self.subTest(url=url), patch.object(ab, "parse", side_effect=AssertionError("asked the core")):
                got = ios_bridge._fn_parse({"url": url})
                self.assertIn("iPhone/iPad 版还不支持", got["error"])
                self.assertEqual((got["act"], got["dead"]), ("", True))
        self.assertIsNone(ios_bridge._unsupported_link("https://example.com/?u=pixiv.net"))

    def test_page_watch_takes_the_bridge_arguments(self):
        self._init_bridge()
        ios_bridge._set_host_call_for_test(
            lambda kind, _payload: '{"title": "T", "hits": []}' if kind == "page.watch" else "{}")
        self.assertEqual(ios_bridge._ensure_bridge()._page_watch("https://example.com/", None)["title"], "T")

    def test_history_add_passes_every_saved_output(self):
        from unittest.mock import patch
        ab = ios_bridge._ensure_bridge()
        outputs = '[{"uri": "photos://1", "role": "image", "number": 1}]'
        with patch.object(ab, "history_add") as add:
            ios_bridge._fn_history_add({"key": "k", "index": 2, "uri": "photos://1", "size": 3, "outputs": outputs})
            ios_bridge._fn_history_add({"key": "k", "uri": "photos://1"})
        self.assertEqual([c.args for c in add.call_args_list],
                         [("k", 2, "photos://1", 3, "", outputs), ("k", 0, "photos://1", 0, "", "")])

    def test_history_outputs_keep_old_records_readable(self):
        from unittest.mock import patch
        from app.history import History
        ab = ios_bridge._ensure_bridge()
        outputs = [{"uri": "photos://1", "role": "image"}, {"uri": "photos://2", "role": "image"}]
        with tempfile.TemporaryDirectory() as folder:
            history = History(os.path.join(folder, "history.db"))
            with patch.object(ab, "_history", history):
                old = history.add_record("k1", "t", "X", "", "", "720P", "photos://0", 1, meta={"desc": "d"})
                new = history.add_record("k2", "t", "X", "", "", "720P", "photos://1", 1, count=2, meta={"outputs": outputs})
                self.assertEqual(ios_bridge._fn_history_outputs({"ids": [old, new, 999]}),
                                 [{"id": old, "outputs": None}, {"id": new, "outputs": outputs}, {"id": 999, "outputs": None}])
                # The address older versions read stays in its own column.
                self.assertEqual({r["id"]: r["filepath"] for r in ios_bridge._fn_history_list({})},
                                 {old: "photos://0", new: "photos://1"})
            history.conn.close()

    def test_history_details_returns_rows(self):
        from unittest.mock import patch
        ab = ios_bridge._ensure_bridge()
        for raw, want in (('{"rows": [["名称", "内容", ""]], "texts": []}', [["名称", "内容", ""]]), ("{}", [])):
            with patch.object(ab, "history_details", return_value=raw):
                self.assertEqual(ios_bridge._fn_history_details({"row_id": 1}), want)

    def test_clip_reader_checks_exact_size_on_first_request(self):
        import io
        from unittest.mock import patch
        from app import fastdl, clip
        ab = ios_bridge._ensure_bridge()

        def get(*_):
            r = io.BytesIO(b"ABCD")
            r.status, r.headers = 206, {"Content-Range": "bytes 0-3/4"}
            return r

        core = SimpleNamespace(new_ydl=lambda *_: None, ydl_opener=lambda _: get,
                               _Logger=lambda: None, base_options=lambda *_: {})
        fmt = dict(url="https://example.invalid/v", format_id="18", ext="mp4", filesize=8)
        with patch.object(ab, "_core", core), patch.object(ab, "_settings", lambda: None), \
             patch.object(clip.RangeReader, "TRIES", 1), self.assertRaises(fastdl.DownloadFailed):
            ab._clip_reader("k", None, {"formats": [fmt]}, fmt, SimpleNamespace(is_cancelled=lambda: False))

    def test_httpfd_requires_exact_body_even_without_content_length(self):
        import io
        from app import fastdl
        from yt_dlp import YoutubeDL
        from yt_dlp.downloader.http import HttpFD
        from yt_dlp.networking import Response
        ios_bridge._ensure_bridge()
        url = "https://example.invalid/v.mp4"
        fmt = dict(format_id="18", url=url, filesize=8, ext="mp4", protocol="https")
        for resume, body, length, valid in [(False, b"ABCD", True, False), (False, b"ABCD", False, False),
                                            (True, b"WX", True, False), (True, b"WX", False, False),
                                            (True, b"ABCDWXYZ", False, False), (True, b"WXYZ", False, True),
                                            (False, b"ABCDWXYZ", False, True)]:
            with self.subTest(resume=resume, body=body, length=length), tempfile.TemporaryDirectory() as tmp, \
                 YoutubeDL({"quiet": True, "cachedir": False}, auto_init=False) as ydl:
                path = Path(tmp) / "v.mp4"
                headers = {"Content-Length": str(len(body))} if length else {}
                if resume:
                    Path(str(path) + ".part").write_bytes(b"ABCD")
                    headers["Content-Range"] = "bytes 4-7/8"
                ydl.urlopen = lambda _: Response(io.BytesIO(body), url, headers, status=206 if resume else 200)
                ios_bridge._guard_fallback_ranges(ydl, fmt)
                fd = HttpFD(ydl, {"noprogress": True, "continuedl": True, "retries": 0})
                info = dict(fmt, http_headers={"Range": "bytes=0-7"} if valid and not resume else {})
                if valid:
                    fd.real_download(str(path), info)
                    self.assertEqual(path.read_bytes(), b"ABCDWXYZ")
                else:
                    with self.assertRaises(fastdl.DownloadFailed):
                        fd.real_download(str(path), info)
                    self.assertFalse(path.exists())

    def test_rejected_multiblock_httpfd_body_preserves_retry_and_handoff_offset(self):
        import io
        from app import fastdl
        from yt_dlp import YoutubeDL
        from yt_dlp.downloader.http import HttpFD
        from yt_dlp.networking import Response

        ab = ios_bridge._ensure_bridge()
        good = b"A" * 2048 + b"B" * 2048
        url = "https://example.invalid/file.mp4"
        fmt = dict(format_id="18", url=url, filesize=len(good), ext="mp4", protocol="https")
        info = {"formats": [fmt], "id": "demo"}
        key = parse_results.remember((info, [SimpleNamespace(kind="video", streams=[("18", len(good))])]))
        self.addCleanup(parse_results.release_result, key)
        for route in ("retry", "handoff"):
            with self.subTest(route=route), tempfile.TemporaryDirectory() as work:
                final = Path(ab._fast_path(info, fmt, "18", work))
                part = Path(str(final) + ".part")
                part.write_bytes(good[:2048])

                def fetch(valid):
                    def send(request):
                        self.assertEqual(request.headers["Range"], "bytes=2048-")
                        body = good[2048:] if valid else good
                        return Response(io.BytesIO(body), url, {"Content-Range": "bytes 2048-4095/4096"}, status=206)

                    with YoutubeDL({"quiet": True, "cachedir": False}, auto_init=False) as ydl:
                        ydl.urlopen = send
                        ios_bridge._guard_fallback_ranges(ydl, fmt)
                        fd = HttpFD(ydl, {"noprogress": True, "continuedl": True, "retries": 0, "buffersize": 1024})
                        fd.real_download(str(final), fmt.copy())

                with self.assertRaises(fastdl.DownloadFailed):
                    fetch(False)
                self.assertFalse(final.exists())
                self.assertEqual(part.stat().st_size, 2048)
                self.assertEqual(part.read_bytes(), good[:2048])
                if route == "retry":
                    fetch(True)
                else:
                    stream = ios_bridge.handoff_export("t", work, key, 0)["streams"][0]
                    gap, = stream["remainingRanges"]
                    self.assertEqual((gap["startOffset"], gap["endOffset"]), (2048, 4096))
                    with part.open("r+b") as output:
                        output.seek(gap["startOffset"])
                        output.write(good[gap["startOffset"]:])
                    ios_bridge.handoff_import("t", [dict(gap, partFilePath=str(part))])
                self.assertEqual(final.read_bytes(), good)

    def test_sized_response_spills_to_disk_and_closes_after_replay(self):
        import io
        from app import fastdl

        payload = b"abcd" * 200_000
        for body in (payload[:-1], payload + b"x", payload):
            with self.subTest(length=len(body)):
                source = io.BytesIO(body)
                response = ios_bridge._SizedResponse(source, len(payload))
                if body != payload:
                    with self.assertRaises(fastdl.DownloadFailed):
                        response.read(1024)
                else:
                    self.assertEqual(response.read(1024) + response.read(), payload)
                    self.assertEqual(response.read(1024), b"")
                    self.assertTrue(response._verified.closed)
                self.assertTrue(source.closed)

    def test_fallback_close_hook_releases_spill_after_destination_failure(self):
        import errno
        import io
        from yt_dlp import YoutubeDL

        payload = b"v" * (1024 * 1024)
        source = io.BytesIO(payload)
        response = SimpleNamespace(status=200, headers={}, read=source.read, close=source.close)
        ydl = YoutubeDL({"quiet": True, "cachedir": False}, auto_init=False)
        ydl.urlopen = lambda _: response
        ios_bridge._guard_fallback_ranges(ydl, {"url": "url", "filesize": len(payload)})
        request = SimpleNamespace(url="url", headers={})
        wrapped = ydl.urlopen(request)
        with self.assertRaises(OSError) as raised:
            wrapped.read(1024)
            raise OSError(errno.ENOSPC, "simulated full")
        self.assertEqual(raised.exception.errno, errno.ENOSPC)
        ydl.close()
        self.assertTrue(source.closed)

    def test_partial_reconciliation_preserves_if_match(self):
        ab = ios_bridge._ensure_bridge()
        fmt = dict(format_id="18", url="https://example.invalid/v", filesize=8, ext="mp4", protocol="https")
        info = {"formats": [fmt], "id": "v"}
        key = parse_results.remember((info, [SimpleNamespace(kind="video", streams=[("18", 8)])]))
        self.addCleanup(parse_results.release_result, key)
        with tempfile.TemporaryDirectory() as tmp:
            part = ab._fast_path(info, fmt, "18", tmp) + ".part"
            Path(part).write_bytes(b"ABCDxxxx")
            Path(part + ".vdstate").write_text(json.dumps(dict(total=8, segments=[[0, 8, 4]], etag='"first"')))
            for start in (4, 5, 6):
                stream = ios_bridge.handoff_export("t", tmp, key, 0)["streams"][0]
                self.assertEqual(stream["headers"].get("If-Match"), '"first"')
                ios_bridge.handoff_import("t", [dict(partFilePath=part, startOffset=start, endOffset=start+1)])

    def test_dispose_task_releases_resume_and_ranking_only_at_terminal_cleanup(self):
        ab = ios_bridge._ensure_bridge()
        baseline = (len(ab._halfway), len(ios_bridge._ranked_urls_cache))
        with tempfile.TemporaryDirectory() as tmp:
            for i in range(101):
                task = "dispose-" + str(i)
                work = os.path.join(tmp, task)
                ab._halfway[work] = (0, object())
                ios_bridge._record_ranked_urls(task, ["url"], ["url"])
                args = json.dumps({"task_id": task, "work_dir": work})
                ios_bridge.dispatch("cancel_task", args)
                self.assertIn(work, ab._halfway)
                self.assertIn(task, ios_bridge._ranked_task_order)
                ios_bridge.dispatch("dispose_task", args)
        self.assertEqual((len(ab._halfway), len(ios_bridge._ranked_urls_cache)), baseline)

    def test_parse_and_download_owners_return_to_baseline(self):
        from unittest.mock import patch
        stores = (parse_results._users, parse_results._infos, parse_results._cols,
                  ios_bridge._active_downloads, ios_bridge._task_cancels)
        baseline = list(map(len, stores))

        def download(key, index, directory, cb, *args):
            if index == 1:
                ios_bridge._fn_cancel_task({"task_id": key})
                return '{"cancelled":true}'
            return '{}' if index == 0 else '{"error":"expired"}'

        with patch.object(ios_bridge, "_bridge", SimpleNamespace(download=download)), \
             patch.object(ios_bridge, "_ensure_jsc_registered"), patch.object(ios_bridge, "_install_motion_patch"):
            for i in range(1001):
                key = parse_results.remember(({"title": str(i)}, []), {"title": str(i)})
                ios_bridge._fn_download({"key": key, "task_id": key, "index": i % 3})
                ios_bridge.dispatch("release_result", json.dumps({"key": ios_bridge._VIDEO_PREFIX + key}))
        self.assertEqual(list(map(len, stores)), baseline)

    def test_dispatch_rejects_unknown_function(self) -> None:
        raw = ios_bridge.dispatch("not_in_whitelist", "{}")
        env = json.loads(raw)
        self.assertFalse(env["ok"])
        self.assertEqual(env["code"], "unknown_function")

    def test_download_and_clip_reject_recycled_parse_handles(self) -> None:
        """Repeat the audit probe in three fresh interpreters, with only extraction and I/O stubbed."""
        import subprocess

        probe = """
import json, sys
from pathlib import Path
from types import SimpleNamespace
from test_ios_bridge import assert_runtime_isolated, ios_bridge
from app import config, core
import android_bridge as ab

assert_runtime_isolated()
label, work = sys.argv[1], Path(sys.argv[2])
ab._core = core
if label != "empty":
    url = "https://example.invalid/" + label
    info = dict(extractor_key="Fixture", id=label, title=label, webpage_url=url,
                formats=[dict(format_id="18", url=url + ".mp4", ext="mp4", width=640,
                              height=360, vcodec="avc1.4d401e", acodec="mp4a.40.2",
                              filesize=1024, protocol="https")])
    result = ab._video_result(info, url, config.Settings(), SimpleNamespace(locked_formats=""), probe=False)
    assert result["key"] == "parse:1"
    ab.parse = lambda *args: json.dumps(result)
    video = json.loads(ios_bridge.dispatch("parse", json.dumps({"url": url})))["data"]
    assert video["video_key"] == "Fixture:" + label

def transfer(info, opt, out_dir, *args, **kwargs):
    path = Path(out_dir) / "file.mp4"
    path.write_text(info["id"])
    return [str(path)], []
ab._download_option = transfer

if label == "A":
    request = dict(task_id="taskA", key=video["key"], index=0, out_dir=str(work), want_subs=False,
                   video_key=video["video_key"], title=video["title"], source_url=video["url"])
    (work / "request").write_text(json.dumps(request))
    live = json.loads(ios_bridge.dispatch("download", json.dumps(request)))
    assert live["data"]["title"] == "A" and (work / "file.mp4").read_text() == "A", live
    (work / "file.mp4").unlink()

    import parse_results
    _, options = parse_results.video("parse:1")
    audio_index = next(i for i, option in enumerate(options) if option.convert == "m4a")
    audio = json.loads(ios_bridge.dispatch("download", json.dumps(dict(request, index=audio_index))))
    assert audio["data"]["audioOnly"] and audio["data"]["extractAudio"], audio
    (work / "file.mp4").unlink()

    # A 403 triggers the real refresh path. The title and format ID stay the same.
    for new_id, new_url in (("B", url), ("A", url + "/other"), ("A", url)):
        fresh = dict(info, id=new_id, webpage_url=new_url,
                     formats=[dict(info["formats"][0], url=url + "-fresh.mp4")])
        core.extract = lambda *args, **kwargs: fresh
        attempts = []
        def expired_transfer(selected, *args, **kwargs):
            attempts.append(selected["formats"][0]["url"])
            if len(attempts) == 1:
                raise OSError("HTTP Error 403")
            return transfer(selected, *args, **kwargs)
        ab._download_option = expired_transfer
        response = json.loads(ios_bridge.dispatch("download", json.dumps(request)))
        if new_id == "A" and new_url == url:
            assert attempts == [url + ".mp4", url + "-fresh.mp4"] and response["ok"], response
            (work / "file.mp4").unlink()
        else:
            assert attempts == [url + ".mp4"], (attempts, response)
            assert response.get("code") == "key_error", response
            assert not (work / "file.mp4").exists()
else:
    request = json.loads((work / "request").read_text())
    keys = [request["key"], "parse:1"]
    if label == "B":
        keys.append(video["key"])  # Current generation, wrong media.
    for key in keys:
        for fn in ("download", "clip_prepare"):
            response = json.loads(ios_bridge.dispatch(fn, json.dumps(dict(request, key=key))))
            assert not (work / "file.mp4").exists(), response
            assert response.get("code") == "key_error", response
    if label == "B":
        for fn in ("download", "clip_prepare"):
            # Same generation and matching identity, but no longer a valid option.
            invalid = dict(request, key=video["key"], title=label, source_url=url,
                           video_key=video["video_key"], index=99)
            expired = json.loads(ios_bridge.dispatch(fn, json.dumps(invalid)))
            assert expired.get("code") == "key_error", expired
"""
        with tempfile.TemporaryDirectory() as work:
            for label in ("A", "empty", "B"):
                with self.subTest(label=label):
                    run = subprocess.run([sys.executable, "-c", probe, label, work],
                                         cwd=Path(__file__).parent, capture_output=True, text=True, timeout=30)
                    self.assertEqual(run.returncode, 0, run.stderr)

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

        numbers: list[int] = []
        returned = ios_bridge._ios_join_motion(jobs, files, numbers)
        # Non-empty return keeps the bridge's `files[0]` safe; numbers stay aligned with the returned files.
        self.assertEqual(returned, files)
        self.assertEqual(numbers, [1, 1, 2])
        self.assertEqual(
            ios_bridge._tls.live_pairs,
            [{"photo": "/work/img_01.jpg", "video": "/work/img_01.mp4"}],
        )
        self.assertEqual(ios_bridge._tls.standalone_files, ["/work/img_02.jpg"])

    def test_sync_python_bundle_imports_without_repo_paths(self) -> None:
        """Stage the app bundle's Python sources with the real `sync_python.sh` and import them in a clean
        interpreter whose sys.path holds only the staged src/ (as on device). Catches bridge modules or
        app/core/*.py, fsutil.py, task_files.py, ffprog.py missing from the bundle."""
        import subprocess

        import shutil

        # Use a disposable checkout layout with the production build path.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            script = root / "ios" / "Scripts" / "sync_python.sh"
            script.parent.mkdir(parents=True)
            shutil.copyfile(REPO_ROOT / "ios/Scripts/sync_python.sh", script)
            for rel in ("app", "android", "apple", "requirements.txt", "ios/LinkDownloader"):
                (root / rel).symlink_to(REPO_ROOT / rel)
            stage = str(root / "ios/Build/python")
            env = dict(os.environ, SYNC_PYTHON_STAGE_ROOT=stage)
            subprocess.run(["bash", str(script), "--sources-only"], check=True, env=env,
                           stdout=subprocess.DEVNULL, timeout=120)
            src = os.path.join(stage, "src")
            self.assertFalse(os.path.exists(os.path.join(src, "app", "core.py")))
            probe = (
                "import sys; sys.path.insert(0, sys.argv[1]);"
                "import android_bridge, ios_bridge, parse_results, bridge_download;"
                "import app.core, app.core.manager, app.core.tasks, app.fsutil, app.task_files, app.ffprog;"
                "bad = [m.__file__ for m in list(sys.modules.values())"
                "       if getattr(m, '__file__', None) and ('android_bridge' in m.__name__ or m.__name__.startswith(('app.', 'bridge_')))"
                "       and not m.__file__.startswith(sys.argv[1])];"
                "assert not bad, bad; print('ok')"
            )
            out = subprocess.run([sys.executable, "-I", "-c", probe, src], cwd=stage, env=env,
                                 capture_output=True, text=True, timeout=120)
            self.assertEqual(out.returncode, 0, out.stderr[-2000:])
            self.assertEqual(out.stdout.strip(), "ok")

    def test_sync_python_override_never_deletes_an_unstaged_src(self) -> None:
        """`sync_python.sh` rebuilds `<stage>/src` with `rm -rf`; with SYNC_PYTHON_STAGE_ROOT pointing at a
        directory it did not stage (or at `/`), it must stop instead of deleting."""
        import subprocess

        script = REPO_ROOT / "ios" / "Scripts" / "sync_python.sh"
        with tempfile.TemporaryDirectory() as stage:
            keep = Path(stage, "src", "keep.txt")
            keep.parent.mkdir()
            keep.write_text("x")
            for root in (stage, "/"):
                with self.subTest(root=root):
                    out = subprocess.run(["bash", str(script), "--sources-only"], capture_output=True, text=True,
                                         env=dict(os.environ, SYNC_PYTHON_STAGE_ROOT=root), timeout=60)
                    self.assertNotEqual(out.returncode, 0)
                    self.assertTrue(keep.exists())

    def test_motion_patch_targets_bridge_download_gallery_path(self) -> None:
        """Upstream 2.9 `bridge_download._download_gallery` calls its own module-level `_join_motion`; the iOS
        Live Photo override must replace that one, or galleries silently fall back to Motion Photo synthesis."""
        import bridge_download
        from unittest import mock

        ab = ios_bridge._ensure_bridge()
        ios_bridge._install_motion_patch()
        self.assertIs(bridge_download._join_motion, ios_bridge._ios_join_motion)

        jobs = [
            (1, ["https://img.example/1.jpg"], {}, "jpg", False),
            (1, ["https://img.example/1.mp4"], {}, "mp4", True),
            (2, ["https://img.example/2.jpg"], {}, "jpg", False),
        ]

        class _Ydl:
            def __enter__(self):
                return self

            def __exit__(self, *exc):
                return False

        def fetch_file(_ydl, _urls, _headers, path, on_bytes, _is_cancelled):
            with open(path, "wb") as fh:
                fh.write(b"x" * 8)
            on_bytes(8)
            return 8, path

        fake_core = SimpleNamespace(
            gallery_files=lambda _info, _live, _pick, _pref, **_k: jobs,
            new_ydl=lambda _opts: _Ydl(),
            base_options=lambda _s, _logger: {},
            _Logger=lambda: None,
            fetch_file=fetch_file,
            IMAGE_EXTS=("jpg", "webp"),
            VIDEO_EXTS=("mp4", "mov"),
            _Stopped=type("_Stopped", (Exception,), {}),
            friendly_error=lambda e, *_a: (f"{type(e).__name__}: {e}", ""),
        )
        opt = SimpleNamespace(kind="gallery", format="gallery+motion", tag="图集", streams=[], convert="", limit=0)
        key = "TestGallery:live"
        cb = SimpleNamespace(on_progress=lambda *_a: None, is_cancelled=lambda: False)
        with parse_results._lock:
            parse_results._infos[key] = ({"id": "g1", "title": "live", "vd_gallery": [{}, {}]}, [opt])
        try:
            with tempfile.TemporaryDirectory() as tmp, \
                    mock.patch.object(ab, "_core", fake_core), mock.patch.object(ab, "_settings", lambda: {}):
                ios_bridge._tls.live_pairs = None
                res = json.loads(ab.download(key, 0, tmp, cb, False, ""))
                self.assertNotIn("error", res)
                photo, video, other = (os.path.join(tmp, f"live_{n}") for n in ("01.jpg", "01.mp4", "02.jpg"))
                self.assertEqual(ios_bridge._tls.live_pairs, [{"photo": photo, "video": video}])
                self.assertEqual(ios_bridge._tls.standalone_files, [other])
                self.assertEqual(ios_bridge._tls.standalone_numbers, [2])
                self.assertEqual(res["files"], [photo, video, other])
                self.assertEqual(res["numbers"], [1, 1, 2])
                with mock.patch.object(ab, "download", lambda *_a: (ios_bridge._ios_join_motion(jobs, [photo, video, other]), json.dumps(
                        {"files": [photo, video, other], "note": "1 组实况无法安全合成动态照片，已分开保存图片和视频。字幕下载超时"}))[1]):
                    self.assertEqual(ios_bridge._fn_download({"key": key})["note"], "字幕下载超时")
                self.assertTrue(all(os.path.exists(p) for p in (photo, video, other)))
        finally:
            ios_bridge._tls.live_pairs = None
            with parse_results._lock:
                parse_results._infos.pop(key, None)

    def test_handoff_export_reads_parse_results_under_its_lock(self) -> None:
        """`handoff_export` must use the upstream 2.9 parse store (`parse_results._lock` / `_infos`)."""
        ios_bridge._ensure_bridge()
        key = "TestLock:1"
        hls_fmt = {"format_id": "hls-1", "url": "https://cdn.example/master.m3u8", "protocol": "m3u8_native"}
        opt = SimpleNamespace(kind="video", streams=[("hls-1", 0)])
        acquired: list[bool] = []
        real_lock = parse_results._lock

        class _RecordingLock:
            def __enter__(self):
                acquired.append(True)
                return real_lock.__enter__()

            def __exit__(self, *exc):
                return real_lock.__exit__(*exc)

        with real_lock:
            parse_results._infos[key] = ({"id": "1", "formats": [hls_fmt]}, [opt])
        parse_results._lock = _RecordingLock()
        try:
            with tempfile.TemporaryDirectory() as tmp:
                res = ios_bridge.handoff_export("t-lock", work_dir=tmp, key=key, index=0)
            self.assertTrue(acquired)
            # Found the parse result (HLS -> explicit refusal), instead of "no info" or AttributeError.
            self.assertFalse(res["supportsBackgroundHandoff"])
            self.assertNotEqual(res.get("reason"), "无效的清晰度索引")
        finally:
            parse_results._lock = real_lock
            with real_lock:
                parse_results._infos.pop(key, None)

    def test_handoff_export_never_hands_over_a_login(self) -> None:
        """iOS would send the same headers to every backup address and along every redirect."""
        ab = ios_bridge._ensure_bridge()
        from http.cookiejar import Cookie, CookieJar
        from unittest import mock
        jar = CookieJar()
        jar.set_cookie(Cookie(0, "session", "fake", None, False, ".site.example", True, True, "/", True, True, None, False, None, None, {}))
        core = SimpleNamespace(new_ydl=lambda _: SimpleNamespace(cookiejar=jar, close=lambda: None),
                               _Logger=lambda: None, base_options=lambda *_: {})
        key = "TestLogin:1"
        opt = SimpleNamespace(kind="video", tag="", convert="", limit=0, streams=[("v", 8)])
        own, other = "https://media.site.example/v", "https://cdn.other.example/v"
        self.addCleanup(lambda: parse_results._infos.pop(key, None))
        for urls, size, sent in (([own, other], 8, [other]), ([other, own], 0, [other]), ([other], 0, [other]),
                                 ([own], 8, []), ([own], 0, [])):
            fmt = {"format_id": "v", "url": urls[0], "url_candidates": urls, "protocol": "https", "ext": "mp4",
                   "filesize": size, "http_headers": {"Referer": "https://site.example/", "Cookie": "session=fake"}}
            with self.subTest(urls=urls, size=size), tempfile.TemporaryDirectory() as tmp, \
                 mock.patch.object(ab, "_core", core), mock.patch.object(ab, "_settings", lambda: None):
                with parse_results._lock:
                    parse_results._infos[key] = ({"id": "1", "formats": [fmt]}, [opt])
                res = ios_bridge.handoff_export("t-login", work_dir=tmp, key=key, index=0)
                self.assertEqual(res["supportsBackgroundHandoff"], bool(sent))
                self.assertEqual([s["urlCandidates"] for s in res["streams"]], [sent] if sent else [])
                self.assertNotIn("fake", json.dumps(res))

    def test_handoff_export_describes_the_result_for_a_later_launch(self) -> None:
        """The app merges and saves from `finish` when it was closed before the background download ended."""
        ios_bridge._ensure_bridge()
        key = "TestFinish:1"
        formats = [{"format_id": i, "url": "https://cdn.example/" + i, "protocol": "https", "ext": ext, "filesize": size}
                   for i, ext, size in (("v", "mp4", 8), ("a", "m4a", 4))]
        opt = SimpleNamespace(kind="video", tag="1080P", convert="", limit=0, streams=[("v", 8), ("a", 4)])
        info = {"id": "1", "title": "T", "extractor_key": "BiliBili", "formats": formats}
        try:
            for extractor in ("BiliBili", "Twitter"):
                with self.subTest(extractor=extractor), tempfile.TemporaryDirectory() as tmp:
                    with parse_results._lock:
                        parse_results._infos[key] = (dict(info, extractor_key=extractor), [opt])
                    Path(tmp, "1.a.m4a").write_bytes(b"done")  # finished before the handoff
                    res = ios_bridge.handoff_export("t-finish", work_dir=tmp, key=key, index=0)
                    self.assertEqual([s["streamIndex"] for s in res["streams"]], [0])
                    if extractor == "Twitter":  # its files still need a repair in Python
                        self.assertIsNone(res["finish"])
                        continue
                    self.assertEqual(res["finish"], {
                        "videoKey": "BiliBili:1", "title": "T", "tag": "1080P", "index": 0, "audioOnly": False,
                        "extractAudio": False, "gifMaxBytes": None,
                        "files": [{"name": "1.v.mp4", "size": 8}, {"name": "1.a.m4a", "size": 4}]})
        finally:
            with parse_results._lock:
                parse_results._infos.pop(key, None)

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
            self.assertEqual(stream["maxChunkBytes"], 0)
            self.assertFalse(stream["wholeFile"])
            self.assertEqual(stream["finalFilePath"], final_path)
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

    def _ios_fastdl(self, part_path: str, etag: str) -> object:
        """The foreground downloader exactly as `bridge_download._fast_download` builds it on iOS:
        no `.job-owner`, so `bind_part=False` and `resource=None`."""
        from app import fastdl

        fd = fastdl.FastDownloader(
            ["https://cdn.example.invalid/v.mp4"], {}, part_path, None,
            state_path=part_path + ".vdstate", resource=None, bind_part=False,
        )
        fd.total = 1000
        fd.etag = etag
        return fd

    def test_handoff_import_ios_unbound_resume_survives_etag_change(self) -> None:
        """After a handoff, a different ETag on the foreground probe (CDN node switch) must still resume
        from the saved segments via a sampled `_matches`, never restart the part from 0."""
        with tempfile.TemporaryDirectory() as tmp:
            part_path = os.path.join(tmp, "BV1test.137.mp4.part")
            state_path = part_path + ".vdstate"
            with open(part_path, "wb") as fh:
                fh.truncate(1000)
            # State as the iOS foreground fastdl writes it (2.9 v1 format with the old node's ETag).
            writer = self._ios_fastdl(part_path, '"etag-node-a"')
            written = writer.progress_data(1000, [[0, 500, 100], [500, 1000, 0]])
            self.assertEqual(written["etag"], '"etag-node-a"')
            with open(state_path, "w", encoding="utf-8") as fh:
                json.dump(written, fh)

            env = json.loads(ios_bridge.dispatch("handoff_import", json.dumps({
                "task_id": "t-ios",
                "done_ranges": [{"partFilePath": part_path, "startOffset": 200, "endOffset": 300}],
            })))
            self.assertTrue(env["ok"], env)
            with open(state_path, encoding="utf-8") as fh:
                st = json.load(fh)
            self.assertEqual(st, {"total": 1000, "segments": [[100, 200, 0], [300, 1000, 0]],
                                  "handoff_etag": '"etag-node-a"'})
            self.assertEqual([n for n in os.listdir(tmp) if n.endswith(".tmp")], [])

            sampled: list[list[tuple[int, int]]] = []

            def _sampled_ok(segs: list) -> bool:
                sampled.append([(x.pos(), x.end) for x in segs])
                return True

            reader = self._ios_fastdl(part_path, '"etag-node-b"')
            reader._matches = _sampled_ok
            segs = reader._load_state()
            self.assertIsNotNone(segs, "resume after handoff restarted from 0 on an ETag change")
            self.assertEqual([(x.pos(), x.end) for x in segs], [(100, 200), (300, 1000)])
            self.assertEqual(sampled, [[(100, 200), (300, 1000)]])

            # Why the etag is not carried over: with it, the same probe rejects the state (restart from 0).
            with open(state_path, "w", encoding="utf-8") as fh:
                json.dump(dict(st, etag='"etag-node-a"'), fh)
            reader2 = self._ios_fastdl(part_path, '"etag-node-b"')
            reader2._matches = _sampled_ok
            self.assertIsNone(reader2._load_state())

    def test_handoff_import_skips_corrupt_vdstate_per_part(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            parts = {name: os.path.join(tmp, name + ".mp4.part") for name in ("bad", "list", "good")}
            for path in parts.values():
                with open(path, "wb") as fh:
                    fh.truncate(1000)
            with open(parts["bad"] + ".vdstate", "w", encoding="utf-8") as fh:
                fh.write('{"total": 1000, "segm')  # truncated write
            with open(parts["list"] + ".vdstate", "w", encoding="utf-8") as fh:
                json.dump([1000, [[0, 1000, 0]]], fh)
            with open(parts["good"] + ".vdstate", "w", encoding="utf-8") as fh:
                json.dump({"total": 1000, "segments": [[0, 1000, 0]]}, fh)
            whole = os.path.join(tmp, "audio.m4a")
            with open(whole, "wb") as fh:
                fh.write(b"a" * 10)

            env = json.loads(ios_bridge.dispatch("handoff_import", json.dumps({
                "task_id": "t-corrupt",
                "done_ranges": [
                    {"partFilePath": p, "startOffset": 0, "endOffset": 400} for p in parts.values()
                ],
                "completed_whole_files": [whole],
            })))
            self.assertTrue(env["ok"], env)
            self.assertEqual(env["data"]["completedFiles"], [whole])
            self.assertEqual(env["data"]["remainingBytes"], 600)
            with open(parts["good"] + ".vdstate", encoding="utf-8") as fh:
                self.assertEqual(json.load(fh)["segments"], [[400, 1000, 0]])
            # The unreadable states are left untouched for fastdl to judge (it restarts those parts).
            with open(parts["bad"] + ".vdstate", encoding="utf-8") as fh:
                self.assertEqual(fh.read(), '{"total": 1000, "segm')

    def test_handoff_export_rejects_mixed_direct_video_and_hls_audio(self) -> None:
        ios_bridge._ensure_bridge()
        formats = [
            dict(format_id="video", protocol="https", url="https://example.invalid/v", filesize=8),
            dict(format_id="audio", protocol="m3u8_native", url="https://example.invalid/a.m3u8"),
        ]
        opt = SimpleNamespace(kind="video", streams=[("video", 8), ("audio", 8)])
        key = parse_results.remember(video=(dict(id="mixed", formats=formats), [opt]))
        try:
            with tempfile.TemporaryDirectory() as tmp:
                result = ios_bridge.handoff_export("mixed", tmp, key, 0)
                self.assertFalse(result["supportsBackgroundHandoff"])
                self.assertEqual(result["streams"], [])
        finally:
            with parse_results._lock:
                parse_results._infos.pop(key, None)

    def test_handoff_export_rejects_hls_streams(self) -> None:
        ab = ios_bridge._ensure_bridge()
        key = "TestHLS:123"
        hls_fmt = {"format_id": "hls-1", "url": "https://cdn.example/master.m3u8", "protocol": "m3u8_native"}
        opt = SimpleNamespace(kind="video", streams=[("hls-1", 0)])
        with parse_results._lock:
            parse_results._infos[key] = ({"id": "123", "formats": [hls_fmt]}, [opt])
        try:
            with tempfile.TemporaryDirectory() as tmp:
                res = ios_bridge.handoff_export("t-hls", work_dir=tmp, key=key, index=0)
                self.assertFalse(res["supportsBackgroundHandoff"])
                self.assertEqual(res["streams"], [])
        finally:
            with parse_results._lock:
                parse_results._infos.pop(key, None)

    def test_handoff_export_dual_stream_whole_file_audio_and_max_chunk_bytes(self) -> None:
        ab = ios_bridge._ensure_bridge()
        key = "TestBili:BV1dual"
        video_fmt = {
            "format_id": "80",
            "ext": "m4s",
            "url": "https://upos-cdn.example/video.m4s",
            "protocol": "https",
            "filesize_approx": 10000,
        }
        audio_fmt = {
            "format_id": "30280",
            "ext": "m4s",
            "url": "https://upos-cdn.example/audio.m4s",
            "protocol": "https",
            "filesize_approx": 2500,
        }
        yt_fmt = {
            "format_id": "137",
            "ext": "mp4",
            "url": "https://rr1.googlevideo.example/video.mp4",
            "protocol": "https",
            "filesize": 12_000_000,
            "downloader_options": {"http_chunk_size": 10 * 1024 * 1024},
        }
        unknown_fmt = {
            "format_id": "30216",
            "ext": "m4s",
            "url": "https://upos-cdn.example/audio_unknown.m4s",
            "protocol": "https",
        }
        opt = SimpleNamespace(
            kind="video",
            streams=[("80", 10000), ("30280", 2500), ("137", 12_000_000), ("30216", 0)],
        )
        info = {"id": "BV1dual", "formats": [video_fmt, audio_fmt, yt_fmt, unknown_fmt]}
        with parse_results._lock:
            parse_results._infos[key] = (info, [opt])
        try:
            with tempfile.TemporaryDirectory() as tmp:
                # Stream 0 (video): 10% downloaded in .part + .part.vdstate
                video_final = ab._fast_path(info, video_fmt, "80", tmp)
                video_part = video_final + ".part"
                video_state = video_part + ".vdstate"
                with open(video_part, "wb") as fh:
                    fh.truncate(10000)
                with open(video_state, "w", encoding="utf-8") as fh:
                    json.dump({"total": 10000, "segments": [[0, 10000, 1000]], "etag": '"original"'}, fh)

                res = ios_bridge.handoff_export("t-bili-dual", work_dir=tmp, key=key, index=0)
                self.assertTrue(res["supportsBackgroundHandoff"])
                self.assertEqual(len(res["streams"]), 4)

                # Stream 0: ranged video with .vdstate -> wholeFile=False, maxChunkBytes=0
                s0 = res["streams"][0]
                self.assertEqual(s0["headers"]["If-Match"], '"original"')
                self.assertEqual(s0["streamIndex"], 0)
                self.assertFalse(s0["wholeFile"])
                self.assertEqual(s0["maxChunkBytes"], 0)
                self.assertEqual(s0["finalFilePath"], video_final)
                self.assertEqual(
                    s0["remainingRanges"],
                    [{"streamIndex": 0, "startOffset": 1000, "endOffset": 10000}],
                )

                # Stream 1: unstarted audio with only filesize_approx -> wholeFile=True, endOffset=-1, maxChunkBytes=0
                audio_final = ab._fast_path(info, audio_fmt, "30280", tmp)
                s1 = res["streams"][1]
                self.assertEqual(s1["streamIndex"], 1)
                self.assertTrue(s1["wholeFile"])
                self.assertTrue(s1["approximateSize"])
                self.assertEqual(s1["maxChunkBytes"], 0)
                self.assertEqual(s1["finalFilePath"], audio_final)
                self.assertEqual(s1["totalBytes"], 2500)
                self.assertEqual(
                    s1["remainingRanges"],
                    [{"streamIndex": 1, "startOffset": 0, "endOffset": -1}],
                )

                # Stream 2: exact filesize + 10 MB http_chunk_size -> wholeFile=False, preserves 10 MB cap
                yt_final = ab._fast_path(info, yt_fmt, "137", tmp)
                s2 = res["streams"][2]
                self.assertEqual(s2["streamIndex"], 2)
                self.assertFalse(s2["wholeFile"])
                self.assertFalse(s2["approximateSize"])
                self.assertEqual(s2["maxChunkBytes"], 10 * 1024 * 1024)
                self.assertEqual(s2["finalFilePath"], yt_final)
                self.assertEqual(
                    s2["remainingRanges"],
                    [{"streamIndex": 2, "startOffset": 0, "endOffset": 12_000_000}],
                )
                self.assertTrue(os.path.exists(yt_final + ".part.vdstate"))

                # Stream 3: no filesize and no filesize_approx -> wholeFile=True, endOffset=-1, totalBytes=0
                s3 = res["streams"][3]
                self.assertTrue(s3["wholeFile"])
                self.assertEqual(s3["totalBytes"], 0)
                self.assertEqual(
                    s3["remainingRanges"],
                    [{"streamIndex": 3, "startOffset": 0, "endOffset": -1}],
                )
        finally:
            with parse_results._lock:
                parse_results._infos.pop(key, None)

    def test_handoff_import_completed_whole_files_and_backwards_compat(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            video_final = os.path.join(tmp, "BV1x.80.m4s")
            video_part = video_final + ".part"
            video_state = video_part + ".vdstate"
            with open(video_part, "wb") as fh:
                fh.write(b"v" * 2048)
            with open(video_state, "w", encoding="utf-8") as fh:
                json.dump({"total": 2048, "segments": [[0, 2048, 0]]}, fh)

            audio_final = os.path.join(tmp, "BV1x.30280.m4s")
            audio_part = audio_final + ".part"
            audio_state = audio_part + ".vdstate"
            audio_tmp = audio_state + ".tmp"
            with open(audio_final, "wb") as fh:
                fh.write(b"a" * 512)
            for leftover in (audio_part, audio_state, audio_tmp):
                with open(leftover, "wb") as fh:
                    fh.write(b"stale")

            empty_final = os.path.join(tmp, "empty.m4s")
            with open(empty_final, "wb") as fh:
                pass
            empty_part = empty_final + ".part"
            with open(empty_part, "wb") as fh:
                fh.write(b"keep")
            missing_final = os.path.join(tmp, "missing.m4s")

            env = json.loads(
                ios_bridge.dispatch(
                    "handoff_import",
                    json.dumps(
                        {
                            "task_id": "t-whole-import",
                            "done_ranges": [
                                {"partFilePath": video_part, "startOffset": 0, "endOffset": 2048}
                            ],
                            "completed_whole_files": [audio_final, empty_final, missing_final],
                        }
                    ),
                )
            )
            self.assertTrue(env["ok"])
            data = env["data"]
            self.assertEqual(data["remainingBytes"], 0)
            self.assertEqual(data["updatedFiles"], 2)
            self.assertEqual(data["completedFiles"], [video_final, audio_final])
            self.assertTrue(os.path.exists(video_final))
            self.assertFalse(os.path.exists(video_part))
            self.assertFalse(os.path.exists(video_state))
            self.assertTrue(os.path.exists(audio_final))
            self.assertFalse(os.path.exists(audio_part))
            self.assertFalse(os.path.exists(audio_state))
            self.assertFalse(os.path.exists(audio_tmp))
            # Invalid 0-byte file must NOT be credited or have its .part deleted.
            self.assertTrue(os.path.exists(empty_part))

            # Backwards-compatible direct 2-argument call without completed_whole_files.
            compat = ios_bridge.handoff_import("t-whole-import", [])
            self.assertEqual(compat["completedFiles"], [])
            self.assertEqual(compat["updatedFiles"], 0)

    def test_rank_urls_cache_orders_fastest_cdn_in_handoff_export(self) -> None:
        from app import fastdl

        ab = ios_bridge._ensure_bridge()
        ios_bridge._install_rank_urls_patch()
        task_id = "t-rank-cdn"
        key = "TestBili:BV1rank"
        pcdn_v = "https://pcdn.slow.example/video.m4s"
        official_v = "https://upos-official.fast.example/video.m4s"
        dead_v = "https://dead.fail.example/video.m4s"
        pcdn_a = "https://pcdn.slow.example/audio.m4s"
        official_a = "https://upos-official.fast.example/audio.m4s"
        dead_a = "https://dead.fail.example/audio.m4s"

        video_fmt = {
            "format_id": "80",
            "ext": "m4s",
            "url": pcdn_v,
            "url_candidates": [pcdn_v, official_v, dead_v],
            "protocol": "https",
            "filesize": 4096,
        }
        audio_fmt = {
            "format_id": "30280",
            "ext": "m4s",
            "url": pcdn_a,
            "url_candidates": [pcdn_a, dead_a, official_a],
            "protocol": "https",
            "filesize_approx": 1024,
        }
        opt = SimpleNamespace(kind="video", streams=[("80", 4096), ("30280", 1024)])
        info = {"id": "BV1rank", "formats": [video_fmt, audio_fmt]}

        class _FakeResp:
            def __init__(self, payload: bytes, delay: float) -> None:
                self._buf = payload
                self._pos = 0
                self._delay = delay

            def read(self, n: int = -1) -> bytes:
                if self._delay:
                    time.sleep(self._delay)
                    self._delay = 0.0
                if self._pos >= len(self._buf):
                    return b""
                chunk = self._buf[self._pos : self._pos + (len(self._buf) if n < 0 else n)]
                self._pos += len(chunk)
                return chunk

            def close(self) -> None:
                pass

        def fake_urlopen(url: str, _headers: dict) -> _FakeResp:
            if "dead.fail.example" in url:
                raise OSError("connection refused")
            if "upos-official.fast.example" in url:
                return _FakeResp(b"x" * 65536, delay=0.0)
            return _FakeResp(b"x" * 1024, delay=0.08)

        with parse_results._lock:
            parse_results._infos[key] = (info, [opt])
        try:
            ios_bridge._tls.download_task_id = task_id
            known: dict[str, float] = {}
            ranked_video = fastdl.rank_urls(
                [pcdn_v, official_v, dead_v],
                {},
                fake_urlopen,
                probe_bytes=65536,
                timeout=1.0,
                known=known,
            )
            ios_bridge._tls.download_task_id = ""
            self.assertEqual(ranked_video[0], official_v)
            self.assertEqual(ranked_video[-1], dead_v)

            with tempfile.TemporaryDirectory() as tmp:
                res = ios_bridge.handoff_export(task_id, work_dir=tmp, key=key, index=0)
                self.assertTrue(res["supportsBackgroundHandoff"])
                # Stream 0 uses exact cached ranking for video URLs.
                self.assertEqual(res["streams"][0]["urlCandidates"], [official_v, pcdn_v, dead_v])
                # Stream 1 (unstarted audio) reuses task's host speed ranking -> fastest official CDN first, dead last.
                self.assertEqual(res["streams"][1]["urlCandidates"], [official_a, pcdn_a, dead_a])

                # Different task_id must not receive t-rank-cdn's cached order.
                other = ios_bridge.handoff_export("t-other-task", work_dir=tmp, key=key, index=0)
                self.assertEqual(other["streams"][0]["urlCandidates"], [pcdn_v, official_v, dead_v])
        finally:
            ios_bridge._tls.download_task_id = ""
            ios_bridge._clear_ranked_urls(task_id)
            with parse_results._lock:
                parse_results._infos.pop(key, None)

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

    def test_app_check_forwards_build_and_platform_filtered_sections(self) -> None:
        from unittest import mock
        from apple.shared import app_update_apple

        prev = os.environ.pop("LD_DISABLE_CORE_UPDATE", None)
        combined_release = {
            "tag_name": "v2.8.1-apple.5",
            "html_url": "https://github.com/KlaraGraff/link-downloader/releases/tag/v2.8.1-apple.5",
            "published_at": "2026-12-16T10:30:00Z",
            "body": (
                "非官方 Apple 版。\n\n"
                "## 更新内容\n\n"
                "### 新功能\n"
                "- [Apple 版] 合并发布与统一版本号\n"
                "- [Mac 版] 仅 macOS 托盘优化\n"
                "- [iOS 版] 更新说明按平台过滤\n\n"
                "### 修复\n"
                "- 修复解析重试\n\n"
                "## 下载文件\n\n"
                "| 平台 | 文件名 | 大小（字节） | SHA-256 |\n"
                "| --- | --- | ---: | --- |\n"
                "| macOS | `LinkDownloader-2.8.1-mac.5-macos-arm64.dmg` | 100 | `deadbeef` |\n"
                "| iOS | `LinkDownloader-2.8.1-ios.5-unsigned.ipa` | 200 | `cafebabe` |\n"
            ),
            "assets": [
                {
                    "name": "LinkDownloader-2.8.1-mac.5-macos-arm64.dmg",
                    "browser_download_url": "https://example.com/mac.dmg",
                    "size": 100,
                },
                {
                    "name": "LinkDownloader-2.8.1-ios.5-unsigned.ipa",
                    "browser_download_url": "https://example.com/ios.ipa",
                    "size": 200,
                },
            ],
        }

        class _FakeResponse:
            def __init__(self, payload: dict) -> None:
                self._raw = json.dumps(payload).encode("utf-8")

            def read(self) -> bytes:
                return self._raw

            def __enter__(self) -> "_FakeResponse":
                return self

            def __exit__(self, *_exc: object) -> bool:
                return False

        class _FakeOpener:
            def open(self, _req: object, timeout: int = 10) -> _FakeResponse:
                return _FakeResponse(combined_release)

        try:
            with mock.patch.object(app_update_apple, "_opener", return_value=_FakeOpener()):
                # Running app build (4) is preferred over apple/version.json and detects .5 update
                raw = ios_bridge.dispatch("app_check", json.dumps({"current": "2.8.1", "build": "4"}))
                env = json.loads(raw)
                self.assertTrue(env["ok"])
                data = env["data"]
                self.assertTrue(data["ok"])
                self.assertEqual(data["version"], "2.8.1-apple.5")
                self.assertEqual(
                    data["sections"],
                    [
                        {"title": "新功能", "items": ["合并发布与统一版本号", "更新说明按平台过滤"]},
                        {"title": "修复", "items": ["修复解析重试"]},
                    ],
                )
                joined = json.dumps(data["sections"], ensure_ascii=False)
                self.assertNotIn("Mac 版", joined)
                self.assertNotIn("仅 macOS", joined)
                self.assertNotIn("SHA-256", joined)
                self.assertNotIn("cafebabe", joined)

                # Running app build (5) matches remote v2.8.1-apple.5 even if version.json is lower
                raw_same = ios_bridge.dispatch("app_check", json.dumps({"current": "2.8.1", "build": "5"}))
                env_same = json.loads(raw_same)
                self.assertTrue(env_same["ok"])
                self.assertTrue(env_same["data"]["ok"])
                self.assertEqual(env_same["data"]["version"], "")
                self.assertEqual(env_same["data"]["sections"], [])

            # Missing build falls back to apple/version.json
            with mock.patch.object(app_update_apple, "check", return_value=None) as m_fallback:
                ios_bridge.dispatch("app_check", json.dumps({"current": app_update_apple.APP_VERSION}))
            m_fallback.assert_called_once_with("ios", current=app_update_apple.current_version("ios"))

            self.assertEqual(
                ios_bridge._resolve_ios_current_version(
                    app_update_apple.APP_VERSION, str(app_update_apple.IOS_BUILD), app_update_apple
                ),
                app_update_apple.current_version("ios"),
            )

            # Explicit build overrides apple/version.json even when current == APP_VERSION
            with mock.patch.object(app_update_apple, "check", return_value=None) as m_override:
                ios_bridge.dispatch("app_check", json.dumps({"current": app_update_apple.APP_VERSION, "build": "99"}))
            m_override.assert_called_once_with("ios", current=f"{app_update_apple.APP_VERSION}-apple.99")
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



_BILI_TIERS = {
    # quality id: (label, height, fps, dynamic range, codecs offered)
    32: ("清晰 480P", 480, 30, "SDR", ("avc1.64001F", "hev1.1.6.L120.90", "av01.0.04M.08")),
    64: ("高清 720P", 720, 30, "SDR", ("avc1.64001F", "hev1.1.6.L120.90", "av01.0.05M.08")),
    80: ("高清 1080P", 1080, 30, "SDR", ("avc1.640032", "hev1.1.6.L120.90", "av01.0.08M.08")),
    112: ("高清 1080P+", 1080, 30, "SDR", ("avc1.640032", "hev1.1.6.L120.90", "av01.0.08M.08")),
    116: ("高清 1080P60", 1080, 60, "SDR", ("avc1.640032", "hev1.1.6.L120.90", "av01.0.09M.08")),
    120: ("超清 4K", 2160, 30, "SDR", ("hev1.1.6.L153.90", "av01.0.12M.08")),
    100: ("智能修复", 1080, 30, "SDR", ("av01.0.08M.08",)),
    125: ("真彩 HDR", 2160, 30, "HDR10", ("hev1.2.4.L153.90",)),
}


def _bili_info(signed_in: bool) -> dict:
    """Fixture modelled on yt-dlp's BiliBili extractor: one format per (tier, codec) plus DASH audio.
    Without a login cookie the playurl API stops at 1080P; with SESSDATA it returns the account's tiers."""
    tiers = [q for q in _BILI_TIERS if signed_in or q <= 80]
    formats = []
    for q in tiers:
        label, height, fps, dr, codecs = _BILI_TIERS[q]
        for i, vcodec in enumerate(codecs):
            formats.append({
                "format_id": f"{q}-{i}", "format": label, "quality": q, "ext": "mp4", "vcodec": vcodec,
                "acodec": "none", "width": height * 16 // 9, "height": height, "fps": fps,
                "dynamic_range": dr, "tbr": q * 30 - i * 100, "protocol": "https",
                "url": f"https://upos.example.invalid/{q}-{i}.m4s",
            })
    formats.append({"format_id": "30280", "ext": "m4a", "vcodec": "none", "acodec": "mp4a.40.2", "abr": 192,
                    "protocol": "https", "url": "https://upos.example.invalid/a.m4s"})
    return {"id": "BV1test", "title": "t", "extractor_key": "BiliBili", "duration": 60, "formats": formats}


class BilibiliFormatSelectionTests(unittest.TestCase):
    """D1/D2: best tier first when signed in; per tier AVC > HEVC, AV1 only with hardware decode."""

    def setUp(self) -> None:
        assert_runtime_isolated()
        from unittest import mock
        from app import core

        self.ab = ios_bridge._ensure_bridge()
        self.av1 = False

        def fake_host(kind: str, payload: str) -> str:
            d = json.loads(payload)
            codec = d["codec"]
            ok = codec in ("h264", "h265") or (codec == "av1" and self.av1)
            return json.dumps({"container": "mp4" if ok else ""})

        ios_bridge._set_host_call_for_test(fake_host)
        self.enterContext(mock.patch.multiple(self.ab, _core=core, _codec_pref="compat", _show_hdr=True,
                                              _media_caps=ios_bridge._Caps()))

    def tearDown(self) -> None:
        ios_bridge._set_host_call_for_test(None)
        assert_runtime_isolated()

    def videos(self, signed_in: bool) -> list[tuple[int, str]]:
        info, options = self.ab._phone_options(_bili_info(signed_in))
        fmts = {f["format_id"]: f for f in info["formats"]}
        return [(fmts[o.streams[0][0]]["quality"], self.ab._core.codec_family(fmts[o.streams[0][0]]["vcodec"]))
                for o in options if o.kind == "video"]

    def test_without_login_default_is_1080p_avc(self) -> None:
        self.assertEqual(self.videos(False), [(80, "h264"), (64, "h264"), (32, "h264")])

    def test_signed_in_default_is_highest_tier(self) -> None:
        got = self.videos(True)
        # First option is what the app selects by default: HDR, then 4K, 1080P60, 1080P+ ...
        self.assertEqual([q for q, _ in got], [125, 120, 116, 112, 80, 64, 32])
        self.assertEqual(dict(got)[120], "h265")         # 4K has no AVC: HEVC before AV1
        self.assertEqual(dict(got)[116], "h264")

    def test_av1_only_with_hardware_decode(self) -> None:
        self.assertNotIn(100, dict(self.videos(True)))   # AV1-only tier hidden without hardware AV1
        self.av1 = True
        self.ab._media_caps = ios_bridge._Caps()
        got = dict(self.videos(True))
        self.assertEqual(got[100], "av1")
        self.assertEqual(got[120], "h265")               # still prefers HEVC when both exist
        self.assertEqual(got[80], "h264")

    def test_hdr_hidden_when_setting_off(self) -> None:
        self.ab._show_hdr = False
        self.assertEqual(self.videos(True)[0][0], 120)

    def test_bilibili_login_cookie_reaches_extraction(self) -> None:
        from unittest import mock
        from app import bilibili, core

        sess = bilibili._make_cookie("SESSDATA", "x", 0)
        with mock.patch.object(bilibili, "load_cookies", return_value=[sess]), \
                mock.patch.object(core, "cookie_file_names", return_value=[]):
            self.assertIn(sess, core.folder_cookies())


class DescriptionWriterTests(unittest.TestCase):
    def setUp(self) -> None:
        assert_runtime_isolated()
        ios_bridge._ensure_bridge()

    def tearDown(self) -> None:
        assert_runtime_isolated()

    def test_text_has_metadata_and_description(self) -> None:
        text = ios_bridge.description_text({
            "title": "标题 A", "uploader": "UP 主", "webpage_url": "https://www.bilibili.com/video/BV1x",
            "upload_date": "20261201", "description": "第一行\n第二行",
        })
        self.assertEqual(text, "标题：标题 A\n作者：UP 主\n链接：https://www.bilibili.com/video/BV1x\n"
                               "发布日期：2026-12-01\n\n简介：\n第一行\n第二行\n")

    def test_text_falls_back_to_timestamp_and_skips_missing(self) -> None:
        text = ios_bridge.description_text({"description": "d", "timestamp": 1764547200})
        self.assertEqual(text, "发布日期：2025-12-01\n\n简介：\nd\n")

    def test_no_description_means_no_file(self) -> None:
        for desc in (None, "", "  ", "-"):
            self.assertEqual(ios_bridge.description_text({"title": "t", "description": desc}), "")
        self.assertEqual(ios_bridge.description_text(None), "")

    def test_dispatch_writes_utf8_file(self) -> None:
        key = "TestDesc:1"
        with parse_results._lock:
            parse_results._infos[key] = ({"title": "视频", "description": "简介 ✓"}, [])
        try:
            with tempfile.TemporaryDirectory() as tmp:
                env = json.loads(ios_bridge.dispatch("description", json.dumps({"key": key, "out_dir": tmp})))
                self.assertTrue(env["ok"])
                path = env["data"]["path"]
                self.assertEqual(os.path.dirname(path), tmp)
                self.assertEqual(Path(path).read_text(encoding="utf-8"), "标题：视频\n\n简介：\n简介 ✓\n")
                env = json.loads(ios_bridge.dispatch("description", json.dumps({"key": "missing", "out_dir": tmp})))
                self.assertIn("error", env["data"])
                self.assertEqual(os.listdir(tmp), ["description.txt"])
        finally:
            with parse_results._lock:
                parse_results._infos.pop(key, None)

class MotionVideoTests(unittest.TestCase):
    def test_clip_is_copied_out_and_the_photo_stays(self) -> None:
        from app import motion_photo

        def box(kind: bytes, data: bytes) -> bytes:
            return (len(data) + 8).to_bytes(4, "big") + kind + data

        track = box(b"trak", box(b"mdia", box(b"hdlr", bytes(8) + b"vide")))
        clip = box(b"ftyp", b"mp42isom") + box(b"moov", track) + box(b"mdat", b"frames")
        with tempfile.TemporaryDirectory() as tmp:
            photo, video, picked, out = (Path(tmp) / name for name in ("a.jpg", "a.mp4", "photo", "clip"))
            photo.write_bytes(b"\xff\xd8\xff\xdb\0\x02\xff\xd9")
            video.write_bytes(clip)
            motion_photo.join(str(photo), str(video), str(picked), style="xiaomi")
            before = picked.read_bytes()

            def run(source: Path) -> dict:
                args = json.dumps({"source": str(source), "destination": str(out)})
                return json.loads(ios_bridge.dispatch("extract_motion_video", args))

            self.assertEqual(run(picked), {"ok": True, "data": {"ext": "mp4"}})
            self.assertEqual(out.read_bytes(), clip)
            self.assertEqual(picked.read_bytes(), before)
            out.unlink()
            self.assertIn("实况视频", run(photo)["data"]["error"])
            self.assertFalse(out.exists())


if __name__ == "__main__":
    unittest.main()
