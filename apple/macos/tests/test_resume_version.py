"""Resuming without an ETag: an unchanged Last-Modified means samples are enough, anything else is compared in full."""
import io
import json
import os
import random
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from app import fastdl

MB = fastdl.MB
OLD = 'Tue, 01 Dec 2026 10:00:00 GMT'
NEW = 'Wed, 02 Dec 2026 10:00:00 GMT'
NOW = 'Sat, 02 Jan 2027 10:00:00 GMT'
SIZE, HAVE = 4 * MB, 3 * MB


@unittest.skipIf(os.name == 'nt', 'Windows cannot confirm a flush, so it always compares in full')
class ResumeVersionTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.part = Path(tmp.name) / 'video.part'
        self.state = Path(str(self.part) + '.vdstate')
        self.data = random.Random(1).randbytes(SIZE)
        self.asked = []

    def run_once(self, data, headers, stop_at=None, resource=('site', '1', '2'), later=None, url='https://a.invalid/v', **kw):
        """later(number of the request) -> headers that replace the usual ones."""
        self.asked = []

        def serve(_url, sent):
            a, b = map(int, sent['Range'].split('=')[1].split('-'))
            self.asked.append((a, b))
            r = io.BytesIO(data[a:b + 1])
            r.status = 206
            r.headers = {'Content-Range': f'bytes {a}-{b}/{SIZE}', 'Date': NOW,
                         **((later and later(len(self.asked))) or headers)}
            return r

        dl = fastdl.FastDownloader([url], {}, str(self.part), serve, connections=1, max_request=MB // 2,
                                   state_path=str(self.state), adopt_partial=True, resource=resource,
                                   is_cancelled=lambda: stop_at is not None and dl.done >= stop_at, **kw)
        try:
            dl.run()
        except fastdl.Cancelled:
            pass
        return dl

    def resume(self, first, second, data=None, **kw):
        self.run_once(self.data, first, stop_at=HAVE)
        have = fastdl.saved_progress(str(self.part), str(self.state))[0]
        self.assertGreaterEqual(have, HAVE)
        self.assertLess(have, SIZE)
        data = self.data if data is None else data
        dl = self.run_once(data, second, **kw)
        self.assertEqual(self.part.read_bytes(), data)
        again = sum(b - a + 1 for a, b in self.asked) - dl.fetched       # what was read only to compare
        return dl, again, have

    def test_same_version_reads_only_samples(self):
        dl, again, have = self.resume({'Last-Modified': OLD}, {'Last-Modified': OLD}, url='https://b.invalid/v?sig=new')
        self.assertEqual(dl.fetched, SIZE - have)
        self.assertLess(again, 256 * 1024)

    def test_version_survives_a_second_pause(self):
        self.run_once(self.data, {'Last-Modified': OLD}, stop_at=MB)
        dl, again, have = self.resume({'Last-Modified': OLD}, {'Last-Modified': OLD})
        self.assertLess(again, 256 * 1024)

    def test_unsure_versions_are_compared_in_full(self):
        for name, first, second in [
                ('none', {}, {}),
                ('only now', {}, {'Last-Modified': OLD}),
                ('only before', {'Last-Modified': OLD}, {}),
                ('other time', {'Last-Modified': OLD}, {'Last-Modified': NEW}),
                ('just changed', {'Last-Modified': NOW}, {'Last-Modified': NOW}),
                ('no clock', {'Last-Modified': OLD, 'Date': ''}, {'Last-Modified': OLD, 'Date': ''}),
                ('fixed date', {'Last-Modified': 'Thu, 01 Jan 1970 00:00:00 GMT'}, {'Last-Modified': 'Thu, 01 Jan 1970 00:00:00 GMT'}),
                ('not a date', {'Last-Modified': 'soon'}, {'Last-Modified': 'soon'}),
                ('weak tag changed', {'Last-Modified': OLD, 'ETag': 'W/"1"'}, {'Last-Modified': OLD, 'ETag': 'W/"2"'})]:
            with self.subTest(name):
                self.part.unlink(missing_ok=True)
                self.state.unlink(missing_ok=True)
                dl, again, have = self.resume(first, second)
                self.assertEqual(dl.fetched, SIZE - have)
                self.assertGreaterEqual(again, have)

    def test_changed_file_is_never_joined(self):
        other = random.Random(2).randbytes(SIZE)
        late = self.data[:MB + 7] + other[MB + 7:]
        for name, second, data in [('new time', NEW, other), ('new time, same start', NEW, late),
                                   ('same time', OLD, other), ('same time, same start', OLD, late)]:
            with self.subTest(name):
                self.part.unlink(missing_ok=True)
                self.state.unlink(missing_ok=True)
                dl, _, _ = self.resume({'Last-Modified': OLD}, {'Last-Modified': second}, data)
                self.assertEqual(dl.fetched, SIZE)

    def test_part_from_another_version_forgets_the_mark(self):
        """One piece came from a server that names another version: the next resume compares everything."""
        self.run_once(self.data, {'Last-Modified': OLD}, stop_at=HAVE,
                      later=lambda n: {'Last-Modified': NEW} if n == 3 else None)
        self.assertNotIn('version_mark', json.loads(self.state.read_text()))
        self.run_once(self.data, {'Last-Modified': OLD})
        self.assertGreaterEqual(sum(b - a + 1 for a, b in self.asked), SIZE)
        self.assertEqual(self.part.read_bytes(), self.data)

    def test_version_changing_during_the_samples(self):
        # only a spot between the samples differs
        other = self.data[:MB] + b'X' * 1000 + self.data[MB + 1000:]
        dl, _, _ = self.resume({'Last-Modified': OLD}, {'Last-Modified': OLD}, other,
                               later=lambda n: {'Last-Modified': NEW} if n > 2 else None)
        self.assertEqual(dl.fetched, SIZE)

    def test_mark_is_saved_only_after_a_clean_stop(self):
        """Killed while downloading, or the disk cannot confirm the data: no mark, so everything is compared."""
        seen = []
        real = fastdl.fsutil.write_json

        def note(path, data):
            seen.append('version_mark' in data)
            real(path, data)
        with mock.patch.object(fastdl.fsutil, 'write_json', note):
            self.run_once(self.data, {'Last-Modified': OLD}, stop_at=HAVE)
        self.assertGreater(len(seen), 1)
        self.assertEqual(seen, [False] * (len(seen) - 1) + [True])
        with mock.patch.object(fastdl, 'flush', return_value=False):
            dl, again, have = self.resume({'Last-Modified': OLD}, {'Last-Modified': OLD})
        self.assertGreaterEqual(again, have)

    def test_phones_and_installers_never_use_the_mark(self):
        for kw in ({'bind_part': True}, {'restored': True}, {'expected_digest': 'x'}, {'resource': None}):
            with self.subTest(kw):
                dl = fastdl.FastDownloader(['https://a.invalid/v'], {}, str(self.part), None, **{'resource': ('site', '1', '2'), **kw})
                dl.version = [OLD, '']
                self.assertFalse(dl._marks_version())

    def test_strong_tag_works_as_before(self):
        dl, again, _ = self.resume({'Last-Modified': OLD, 'ETag': '"1"'}, {'Last-Modified': OLD, 'ETag': '"1"'})
        self.assertLess(again, 2048)      # only the probe and the web page check

    def test_other_video(self):
        self.run_once(self.data, {'Last-Modified': OLD}, stop_at=HAVE)
        dl = self.run_once(self.data, {'Last-Modified': OLD}, resource=('site', '1', '3'))
        self.assertEqual(dl.fetched, SIZE)


if __name__ == '__main__':
    unittest.main()
