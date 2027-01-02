"""Host tests for `ios_lists.py`, with made-up shelves and no network."""

from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO_ROOT / "ios" / "LinkDownloader" / "Python"))
sys.path.insert(0, str(REPO_ROOT / "android" / "app" / "src" / "main" / "python"))
sys.path.insert(0, str(REPO_ROOT))

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation  # noqa: E402

install_test_isolation(prefix="ld-ios-lists-test-")

import ios_bridge  # noqa: E402
from app import collection, douyin_lists, douyin_posts, fanqie  # noqa: E402


class FanqieShelfTests(unittest.TestCase):
    def setUp(self) -> None:
        assert_runtime_isolated()
        for name in ("_settings", "_core"):  # the saved logins' folder is never read: fanqie itself is replaced
            patch = mock.patch.object(ios_bridge._ensure_bridge(), name, mock.MagicMock(COOKIE_DIR="no-such-folder"))
            patch.start()
            self.addCleanup(patch.stop)

    def call(self, name: str, **args):
        reply = json.loads(ios_bridge.dispatch(name, json.dumps(args)))
        self.assertTrue(reply["ok"], reply)
        return reply["data"]

    def test_shelf_passes_the_books_and_the_refresh_flag_on(self):
        shelf = {"account": "a1", "skipped": 2, "books": [
            {"title": "书", "url": "https://fanqienovel.com/page/1", "group": "", "cover": ""}]}
        for refresh in (False, True):
            with mock.patch.object(fanqie, "bookshelf", return_value=shelf) as read:
                self.assertEqual(self.call("fanqie_shelf", refresh=refresh), shelf)
            self.assertIs(read.call_args.kwargs["refresh"], refresh)

    def test_a_missing_login_and_a_human_check_ask_for_different_things(self):
        check = fanqie.FanqieError("要验证")
        check.verify_page = "https://fanqienovel.com/bookshelf"
        for error, login, verify in ((fanqie.LoginRequired("要登录"), True, False), (check, False, True)):
            with mock.patch.object(fanqie, "bookshelf", side_effect=error):
                got = self.call("fanqie_shelf")
            self.assertEqual((got["error"], got["login"], got["verify"]), (str(error), login, verify))

    def test_other_failures_do_not_show_internal_text(self):
        with mock.patch.object(fanqie, "bookshelf", side_effect=OSError("secret path")):
            self.assertEqual(self.call("fanqie_shelf"), {"error": "没有读到番茄书架，请检查网络后重试"})

    def test_current_compares_the_account_with_the_saved_login(self):
        with mock.patch.object(fanqie, "shelf_current", side_effect=lambda account, **_: account == "a1"):
            self.assertEqual(self.call("fanqie_shelf_current", account="a1"), {"current": True})
            self.assertEqual(self.call("fanqie_shelf_current", account="b2"), {"current": False})
            self.assertEqual(self.call("fanqie_shelf_current"), {"current": False})


class EpisodeListTests(unittest.TestCase):
    def setUp(self) -> None:
        assert_runtime_isolated()
        import parse_results

        source = {"key": "ksseries:1", "kind": "短剧", "title": "剧", "label": "短剧 · 剧", "count": 3}
        self.col = {"kind": "短剧", "title": "剧", "platform": "快手", "ks_series": {"id": "1"}, "source": source["key"],
                    "sources": [source], "entries": [{"url": "u1", "title": "1"}], "posts": {"next": 2, "session": "s"}}
        self.key = parse_results.remember(col=self.col)
        self.addCleanup(parse_results.release_result, self.key)

    def call(self, name: str, **args):
        reply = json.loads(ios_bridge.dispatch(name, json.dumps(args)))
        self.assertTrue(reply["ok"], reply)
        return reply["data"]

    def test_a_page_is_read_with_python_s_own_cursor_and_kept_only_once(self):
        page = {"entries": [{"url": "u2", "title": "2"}], "posts": {"next": 3, "session": "s", "total": 3}}
        with mock.patch.object(collection, "post_page", return_value=(page["entries"], page["posts"])) as read:
            got = self.call("collection_more", key=self.key, source="ksseries:1", cursor=self.col["posts"], seen=["u1"])
        self.assertEqual(got, page)
        self.assertEqual(read.call_args.args[1:], ({"next": 2, "session": "s"}, {"u1"}))
        args = dict(key=self.key, source="ksseries:1", previous=2, page=page)
        self.assertEqual(self.call("accept_series_page", **args), {"accepted": True})
        self.assertEqual(self.call("accept_series_page", **args), {"accepted": False})
        self.assertEqual(self.call("accept_sources", key=self.key, source="ksseries:1", items=[]), {"sources": []})

    def test_favourites_and_the_catalog_file_answer_with_a_message(self):
        with mock.patch.object(douyin_lists, "mine", side_effect=douyin_lists.LoginRequired("要登录")):
            self.assertEqual(self.call("douyin_favorites"), {"error": "要登录", "login_changed": True})
        self.assertTrue(self.call("verify_douyin_favorites", key=self.key)["login_changed"])
        with mock.patch.object(ios_bridge._ensure_bridge(), "_core") as core:
            for taken, answer in ((0, {"error"}), (2, set())):
                core.verified.return_value = taken
                got = self.call("human_check_done", site="kuaishou.com", cookies={"kuaishou.com": {"did": "1"}}, page="p")
                self.assertEqual(set(got), answer)
        self.assertIn("error", self.call("import_ks_catalog", text="not a list"))


class PostsPagesTests(unittest.TestCase):
    def test_the_bridge_can_open_read_check_and_close_a_page(self):
        calls, replies = [], {"posts.open": {"ok": True}, "posts.read": {"text": '{"block":"login"}'}, "posts.verify": {"ok": True}}

        def host(kind, payload):
            calls.append((kind, json.loads(payload)))
            return json.dumps(replies.get(kind, {}))

        ios_bridge._set_host_call_for_test(host)
        self.addCleanup(ios_bridge._set_host_call_for_test, None)
        pages = douyin_posts.phone = ios_bridge._Pages()
        self.addCleanup(setattr, douyin_posts, "phone", None)
        page = douyin_posts._Page("k", "u1", (), url="https://www.douyin.com/user/u1", observer="watch()")
        self.assertEqual(calls[0], ("posts.open", {
            "key": "k", "url": "https://www.douyin.com/user/u1", "observer": "watch()", "login": ""}))
        self.assertEqual(page.poll("take()"), {"block": "login"})
        self.assertTrue(pages.verifyFavoriteLogin("k"))
        page.close()
        self.assertEqual(calls[-1], ("posts.close", {"key": "k"}))
        replies.clear()  # the app has no page for this key
        self.assertEqual(pages.readPosts("k", "take()"), "")
        self.assertFalse(pages.verifyFavoriteLogin("k"))
        with self.assertRaises(RuntimeError):
            douyin_posts._Page("k", "u1", ())


if __name__ == "__main__":
    unittest.main()
