"""Host tests for `ios_favorites.py`. Run: python ios/LinkDownloader/Python/test_ios_favorites.py"""

from __future__ import annotations

import contextlib
import os
import sqlite3
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO_ROOT / "ios" / "LinkDownloader" / "Python"))
sys.path.insert(0, str(REPO_ROOT / "android" / "app" / "src" / "main" / "python"))
sys.path.insert(0, str(REPO_ROOT))

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation  # noqa: E402

install_test_isolation(prefix="ld-ios-favorites-test-")

import android_bridge  # noqa: E402
import parse_results  # noqa: E402
from ios_favorites import favorites  # noqa: E402

URL = "https://example.org/watch/1"
OTHER = "https://example.org/watch/2"
MAGNET = "magnet:?xt=urn:btih:" + "a" * 40


class FavoritesTests(unittest.TestCase):
    def setUp(self) -> None:
        assert_runtime_isolated()
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = folder.name
        self.open()

    def open(self) -> None:
        from app.favorites import Favorites
        from app.parse_cache import ParseCache

        android_bridge._parsed = ParseCache(os.path.join(self.folder, "parsed.db"), lambda: 0)
        Favorites(os.path.join(self.folder, "favorites.db"), android_bridge._parsed)
        android_bridge._keep_parsed = None
        android_bridge.set_keep_parsed(0)

    def checked(self, url, sheet="", source=""):
        [pair] = favorites({"op": "check", "check": [{"url": url, "sheet": sheet, "source": source}]})["checked"]
        return pair

    def add(self, url=URL, title="标题"):
        return favorites({"op": "add", "url": url, "title": title, "platform": "B站", "uploader": "Alice"})

    def test_check_answers_every_card_in_order(self):
        self.add()
        cards = [{"url": OTHER}, {"url": "file:///local"}, {"url": URL + "?utm_source=x"}, {"url": URL}]
        reply = favorites({"op": "check", "check": cards})
        self.assertEqual(reply["checked"], [[OTHER, ""], ["", ""], [URL + "?utm_source=x", URL], [URL, URL]])
        self.assertNotIn("items", reply)
        self.assertEqual(favorites({"op": "check", "check": []}), {"checked": []})

    def test_an_edit_also_answers_the_cards(self):
        reply = favorites({"op": "add", "url": URL, "title": "标题", "check": [{"url": URL}]})
        self.assertEqual(reply["checked"], [[URL, URL]])
        self.assertEqual(reply["items"][0]["title"], "标题")
        reply = favorites({"op": "remove", "url": URL, "check": [{"url": URL}]})
        self.assertEqual((reply["checked"], reply["items"]), ([[URL, ""]], []))

    def test_private_details_are_cut_or_refused(self):
        self.assertEqual(self.checked(MAGNET + "&tr=https%3A%2F%2Ftracker.invalid%2Fkey")[0], MAGNET)
        for bad in ("https://t.me/+invite", "tg://saved", "https://user:pw@demo.org/", "https://www.bilibili.com/watchlater/"):
            self.assertEqual(self.checked(bad), ["", ""], bad)

    def sheet(self, **col):
        key = parse_results.remember(col=col)
        self.addCleanup(parse_results.release_result, key)
        return key

    def test_lists_only_the_owner_sees_get_no_star(self):
        space = "https://space.bilibili.com/3"
        sources = [{"key": "up:3", "kind": "投稿视频"}, {"key": "fav:5", "kind": "收藏夹", "private": True},
                   {"key": "fav:6", "kind": "收藏夹", "private": False}, {"key": "watchlater", "kind": "稍后再看"}]
        key = self.sheet(source="up:3", sources=sources)
        for source, shown in (("", True), ("up:3", True), ("fav:6", True), ("fav:5", False), ("watchlater", False)):
            self.assertEqual(bool(self.checked(space, key, source)[0]), shown, source)
        for path, shown in (("/favlist?fid=5", False), ("/favlist?fid=6", True)):
            self.assertEqual(bool(self.checked(space + path, key)[0]), shown, path)
        self.assertEqual(self.checked("https://www.bilibili.com/list/ml5", key)[0], "")
        self.assertEqual(self.checked(space, self.sheet(source="fav:5", sources=sources))[0], "")
        self.assertEqual(self.checked(space, self.sheet(private=True))[0], "")
        pixiv = self.sheet(source="pixiv:1:works", sources=[])
        for tab, shown in (("works", True), ("novels:bookmarks", True), ("private", False), ("novels:private", False)):
            self.assertEqual(bool(self.checked("https://www.pixiv.net/users/1", pixiv, "pixiv:1:" + tab)[0]), shown, tab)
        self.assertEqual(self.checked(space, "parse:gone")[0], "")

    def test_favourites_survive_a_restart_and_deleting_their_folder(self):
        self.add()
        self.add(OTHER)
        folder = favorites({"op": "create", "name": "音乐", "urls": [URL]})["folders"][0]["id"]
        self.open()
        self.assertEqual(self.checked(URL), [URL, URL])
        reply = favorites({"op": "delete", "folder": folder})
        self.assertEqual({(x["url"], x["folder"]) for x in reply["items"]}, {(URL, 0), (OTHER, 0)})
        reply = favorites({"op": "remove", "urls": [OTHER]})
        self.assertEqual([x["url"] for x in reply["items"]], [URL])

    def test_kept_results_can_be_deleted_after_a_restart(self):
        """Needs the index read at start: `init` in ios_bridge calls set_keep_parsed."""
        info = {"id": "1", "title": "x", "webpage_url": URL, "formats": [{"url": "https://cdn.example.org/1"}]}

        def rows():
            with contextlib.closing(sqlite3.connect(os.path.join(self.folder, "parsed.db"))) as db:
                return db.execute("SELECT count(*) FROM works").fetchone()[0]

        for op in ("remove", "clear"):
            self.add()
            self.assertTrue(android_bridge._parsed.put(URL, [(info, [])]))
            self.open()
            self.assertEqual(rows(), 1)
            self.assertGreater(favorites({"op": "list"})["bytes"], 0)
            favorites({"op": op, "url": URL})
            self.assertEqual(rows(), 0, op)

    def test_a_damaged_file_gives_an_error_and_is_kept(self):
        path = os.path.join(self.folder, "favorites.db")
        Path(path).write_bytes(b"not a database" * 100)
        self.open()
        self.assertIn("error", self.add())
        self.assertIn("error", favorites({"op": "list"}))
        self.assertTrue(Path(path).read_bytes().startswith(b"not a database"))


if __name__ == "__main__":
    unittest.main()
