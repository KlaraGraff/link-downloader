"""A clip from a fragmented MP4 is cut at the time the user chose, also when the media clock does not start at zero."""
import functools
import http.server
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import types
import unittest
from unittest import mock

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation

install_test_isolation()
from app import clip, config, core

assert_runtime_isolated()
sys.path.insert(0, os.path.join(os.path.dirname(__file__), *['..'] * 3, 'android', 'app', 'src', 'main', 'python'))
import android_bridge as bridge


class Quiet(http.server.SimpleHTTPRequestHandler):
    asked, missing = [], ''

    def log_message(self, *_a):
        pass

    def do_GET(self):
        self.asked.append(self.path)
        if self.missing and self.path.endswith(self.missing):
            return self.send_error(404)
        super().do_GET()


def move_clock(folder, seconds):
    """Add `seconds` to the time of every piece (tfdt), as on sites that don't count from zero."""
    with open(os.path.join(folder, 'init.mp4'), 'rb') as f:
        head = f.read()
    at = head.index(b'mdhd') + 4
    scale = struct.unpack_from('>I', head, at + (20 if head[at] else 12))[0]
    for name in os.listdir(folder):
        if name.endswith('.m4s'):
            with open(os.path.join(folder, name), 'r+b') as f:
                data = f.read()
                at = data.index(b'tfdt') + 4
                kind = '>Q' if data[at] else '>I'
                f.seek(at + 4)
                f.write(struct.pack(kind, struct.unpack_from(kind, data, at + 4)[0] + round(seconds * scale)))


@unittest.skipUnless(shutil.which('ffmpeg'), 'needs ffmpeg')
class ClipOffsetTest(unittest.TestCase):
    def setUp(self):
        core.yt()
        for name, value in (('_core', core), ('_settings', config.Settings)):
            self.enterContext(mock.patch.object(bridge, name, value))

    def prepare(self, clock, start, end, dash=False, late=0.0):
        """12 s of video and sound in pieces of 3 s, whose clock starts at `clock`, the sound `late` seconds later. Returns for both streams
        the offset that the app uses and the real one."""
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        formats = []
        srv = http.server.ThreadingHTTPServer(('127.0.0.1', 0), functools.partial(Quiet, directory=root.name))
        self.addCleanup(srv.server_close)
        self.addCleanup(srv.shutdown)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        for name, source, codec in (('v', 'testsrc=size=160x120:rate=25:duration=12', ['-c:v', 'libx264', '-bf', '0', '-g', '25', '-pix_fmt', 'yuv420p']),
                                    ('a', 'sine=duration=12', ['-c:a', 'aac'])):
            folder = os.path.join(root.name, name)
            os.mkdir(folder)
            subprocess.run(['ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', source, *codec, '-f', 'hls', '-hls_time', '3',
                            '-hls_list_size', '0', '-hls_segment_type', 'fmp4', 'v.m3u8'], check=True, cwd=folder)
            move_clock(folder, clock + late * (name == 'a'))
            url = f'http://127.0.0.1:{srv.server_address[1]}/{name}/'
            f = {'format_id': name, 'url': url + 'v.m3u8', 'protocol': 'm3u8_native', 'ext': 'mp4',
                 'vcodec': 'none' if name == 'a' else 'avc1', 'acodec': 'aac' if name == 'a' else 'none'}
            if dash:
                with open(os.path.join(folder, 'v.m3u8'), encoding='utf-8') as text:
                    lengths = re.findall(r'#EXTINF:([\d.]+)', text.read())
                f.update(protocol='http_dash_segments', fragments=[{'url': url + 'init.mp4'}, *({'url': f'{url}v{i}.m4s', 'duration': float(d)}
                                                                                             for i, d in enumerate(lengths))])
            formats.append(f)
        out = os.path.join(root.name, 'out')
        bridge._infos['clip'] = ({'id': 'v', 'title': 'v', 'webpage_url': '', 'duration': 12, 'formats': formats},
                                 [core.QualityOption('720p', '720p', 'v', 'video', streams=[('v', 0), ('a', 0)])])
        self.addCleanup(bridge._infos.pop, 'clip', None)
        callback = types.SimpleNamespace(on_progress=lambda *a: None, on_retry=lambda *a: None, is_cancelled=lambda: False)
        Quiet.asked.clear()
        answer = json.loads(bridge.clip_prepare('clip', 0, start, end, out, callback))
        self.assertIsNone(answer.get('error'), answer)
        return [(s['offset'], clip.mp4_start(s['path']) - clock) for s in answer['streams']]

    def test_clock_that_starts_late(self):
        for dash in (False, True):
            for clock in (1.5, 20):
                for start in (7, 1):
                    with self.subTest(dash=dash, clock=clock, start=start):
                        for offset, real in self.prepare(clock, start, start + 1, dash):
                            self.assertAlmostEqual(offset, real, delta=0.05)

    def test_normal_clock_asks_for_nothing_more(self):
        for offset, real in self.prepare(0, 7, 8):
            self.assertAlmostEqual(offset, real, delta=0.05)
        self.assertEqual([p for p in Quiet.asked if p.endswith('v0.m4s')], [])

    def test_clip_is_kept_without_the_first_piece(self):
        with mock.patch.object(Quiet, 'missing', 'v0.m4s'):
            for offset, real in self.prepare(0.5, 7, 8):
                self.assertAlmostEqual(offset, real + 0.5, delta=0.05)      # the clock is unknown: as before

    def test_sound_that_starts_a_little_late(self):
        """From the very start, no stream may begin after the clip: the iPhone app refuses that."""
        self.assertEqual([offset for offset, _ in self.prepare(1.5, 0, 1, late=0.08)], [0, 0])
        (_, _), (offset, _) = self.prepare(1.5, 1, 2, late=0.08)            # elsewhere the sound keeps its place
        self.assertAlmostEqual(offset, 0.08, delta=0.03)


if __name__ == '__main__':
    unittest.main()
