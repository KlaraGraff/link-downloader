"""Host tests for `ios_naming.py`: run `python3 ios/LinkDownloader/Python/test_ios_naming.py`."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]
for folder in ("ios/LinkDownloader/Python", "android/app/src/main/python", ""):
    sys.path.insert(0, str(REPO_ROOT / folder))

from apple.shared.test_isolation import install_test_isolation  # noqa: E402

install_test_isolation(prefix="ld-ios-naming-test-")

import ios_naming  # noqa: E402
import parse_results  # noqa: E402


class NamingFactsTests(unittest.TestCase):
    def facts(self, info, col=None, episode=""):
        key = parse_results.remember((info, []), col)
        try:
            return ios_naming.naming_facts({"key": key, "episode": episode})
        finally:
            parse_results.release_result(key)

    def test_author_work_id_and_date(self):
        facts = self.facts({"id": "BV1", "creator": "小林", "upload_date": "20260820"})
        self.assertEqual(facts, {"author": "小林", "workId": "BV1", "published": "20260820", "episode": ""})

    def test_an_address_is_no_work_id(self):
        self.assertEqual(self.facts({"id": "https://example.invalid/a"})["workId"], "")

    def test_picked_number_wins_over_the_collection_position(self):
        col = {"kind": "合集", "current": 1, "entries": [{"url": "a"}, {"url": "b"}]}
        self.assertEqual(self.facts({"id": "b"}, col)["episode"], "第02集")
        self.assertEqual(self.facts({"id": "b"}, col, "第07集 P02")["episode"], "第07集 P02")

    def test_a_lost_result_gives_no_facts(self):
        self.assertEqual(ios_naming.naming_facts({"key": "parse:gone"}), {})


if __name__ == "__main__":
    unittest.main()
