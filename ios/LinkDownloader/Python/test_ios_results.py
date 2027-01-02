"""Host tests for `ios_results.py`: the parse flow of the Home page, through the bridge."""

from __future__ import annotations

import json
import shutil
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parents[3]
for folder in ("ios/LinkDownloader/Python", "android/app/src/main/python", "."):
    sys.path.insert(0, str(REPO_ROOT / folder))

from apple.shared.test_isolation import install_test_isolation  # noqa: E402

install_test_isolation(prefix="ld-ios-results-test-")

import ios_bridge  # noqa: E402

DOUYIN = [f"https://v.douyin.com/{n}/" for n in range(8)]


def call(op, **args):
    got = json.loads(ios_bridge.dispatch("results", json.dumps({"op": op, **args})))
    assert got["ok"], got
    return got["data"]


def setUpModule():
    root = tempfile.mkdtemp(prefix="ld-ios-results-")
    unittest.addModuleCleanup(shutil.rmtree, root, ignore_errors=True)
    got = json.loads(ios_bridge.dispatch("init", json.dumps({"files_dir": f"{root}/files", "cache_dir": f"{root}/cache"})))
    assert got["ok"], got


class ParseFlowTests(unittest.TestCase):
    def test_many_links_of_one_site_wait_in_its_line(self):
        places = call("plan", urls=[*DOUYIN, "https://example.org/a"])["places"]
        self.assertEqual(places[0][:3], ["douyin.com", 8, "douyin.com"])
        self.assertEqual(places[-1][:2], ["", 0])
        call("try_now", urls=DOUYIN, resuming=DOUYIN)
        self.assertEqual(call("turn", url=DOUYIN[0], site="douyin.com", many=8, busy=0)["wait"], 0)
        self.assertGreater(call("turn", url=DOUYIN[1], site="douyin.com", many=8, busy=0)["wait"], 0)
        self.assertEqual(call("turn", url=DOUYIN[1], site="douyin.com", many=8, busy=1)["wait"], 1)
        call("moved")
        self.assertEqual(call("at_hand", urls=DOUYIN)["urls"], [])

    def test_the_answer_of_a_check_stays_in_memory(self):
        from app import human_check
        self.addCleanup(human_check.drop)
        page = "https://www.douyin.com/video/1"
        start = call("verify_start", site="douyin.com", url=DOUYIN[0], page=page)
        self.assertEqual(start["page"], page)
        self.assertIn("yes", start["look"])
        self.assertIn("error", call("verified", site="douyin.com", page=page, cookies={}))
        self.assertEqual(call("verified", site="douyin.com", page=page, cookies={"douyin.com": {"ttwid": "1"}}), {})
        self.assertTrue(human_check.verified("douyin.com"))

    def test_a_cancelled_parse_ends_while_the_site_is_still_silent(self):
        ab = ios_bridge._ensure_bridge()
        seen, silent = {}, threading.Event()
        self.addCleanup(silent.set)

        def parse(url, probe, note, _playlet, _pick, more):
            from app import fastdl, pacing
            seen.update(more=more)
            threading.Timer(.1, ios_bridge.dispatch, ("cancel_parse", '{"card_id": "c#1"}')).start()
            try:
                with pacing.parsing(note.stopped):
                    pacing.request(lambda: silent.wait(20))
            except fastdl.Cancelled:
                return '{"error": "已停止"}'
            return "{}"
        with mock.patch.object(ab, "parse", parse):
            got = json.loads(ios_bridge.dispatch("parse", json.dumps({"url": DOUYIN[0], "card_id": "c#1", "more": True})))
        self.assertEqual(got["data"], {"error": "已停止"})
        self.assertTrue(seen["more"])


if __name__ == "__main__":
    unittest.main()
