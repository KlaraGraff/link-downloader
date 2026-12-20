"""macOS 无头浏览器端到端嗅探夹具测试（纯本地 HTTP 服务器，不联网、不碰真实用户目录）。"""

from __future__ import annotations

import atexit
import glob
import http.server
import importlib.util
import os
import shutil
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
if _ROOT not in sys.path:
    sys.path.insert(0, _ROOT)


def _headless_shell():  # 在换掉 HOME 之前找
    """Playwright 自带的 chromium_headless_shell（VD_TEST_CHROMIUM 可指定）。不用 /Applications 里的浏览器，免得影响正在用的 Chrome。"""
    path = os.environ.get('VD_TEST_CHROMIUM')
    if path:
        return path if os.path.isfile(path) else ''
    found = sorted(glob.glob(os.path.expanduser(
        '~/Library/Caches/ms-playwright/chromium_headless_shell-*/chrome-headless-shell-*/chrome-headless-shell')))
    return found[-1] if found else ''


_SHELL = _headless_shell()
_TMP = tempfile.mkdtemp(prefix='vd-headless-sniff-test-')
atexit.register(shutil.rmtree, _TMP, True)

from apple.macos.tests.host_browser import HostBrowserTests  # noqa: E402
from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation  # noqa: E402

_HOST_BROWSER = HostBrowserTests()
_ISO_ROOT = install_test_isolation(base_dir=_TMP, enable_qt=False)

from app import browser, page_sniff  # noqa: E402

assert_runtime_isolated()


class PageSniffHeadlessFixtureTest(unittest.TestCase):
    """用无头 Chromium（Playwright 的 chromium_headless_shell）验证动态嗅探早退、超时与候选排序。"""

    M3U8 = '#EXTM3U\n#EXT-X-VERSION:3\n#EXTINF:12.0,\nseg0.ts\n#EXT-X-ENDLIST\n'

    @classmethod
    def setUpClass(cls):
        _HOST_BROWSER.require(cls.addClassCleanup, _ISO_ROOT)
        if not importlib.util.find_spec('websockets'):
            raise unittest.SkipTest('无头浏览器测试需要安装 websockets')
        shell = _SHELL
        if not shell:
            raise unittest.SkipTest('无头浏览器测试需要 Playwright 的 chromium_headless_shell（或设置 VD_TEST_CHROMIUM）')
        if sys.platform == 'darwin':
            from apple.macos.adapters import browser as mac_browser

            mac_browser.install()
        patch = mock.patch.object(browser, 'installed', lambda: [('Chrome', shell)])
        patch.start()
        cls.addClassCleanup(patch.stop)
        if not browser.available():
            raise unittest.SkipTest('当前平台没有浏览器后端')

    def _sniff_headless(self, url, **kwargs):
        orig_cls = browser.Browser
        profile_dir = tempfile.mkdtemp(dir=_TMP, prefix='prof-')
        self.addCleanup(shutil.rmtree, profile_dir, True)

        class _TestBrowser(orig_cls):
            def __init__(self, *a, profile='', extra=(), **kw):
                if sys.platform == 'darwin' and '--use-mock-keychain' not in extra:
                    extra = (*extra, '--use-mock-keychain')
                super().__init__(*a, profile=profile or profile_dir, extra=extra, **kw)

        with mock.patch.object(browser, 'Browser', _TestBrowser):
            return page_sniff.sniff_dynamic(url, **kwargs)

    def setUp(self):
        m3u8 = self.M3U8.encode('utf-8')
        tiny = b'\x00' * 3558
        medium = b'\x00' * 65536
        large_size = 2_000_000

        class H(http.server.BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def _send(self, code, ctype, body=b'', content_length=None, content_range=None):
                self.send_response(code)
                self.send_header('Content-Type', ctype)
                self.send_header('Accept-Ranges', 'bytes')
                if content_range:
                    self.send_header('Content-Range', content_range)
                self.send_header('Content-Length', str(len(body) if content_length is None else content_length))
                self.end_headers()
                if self.command == 'GET' and body:
                    try:
                        self.wfile.write(body)
                    except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError):
                        pass

            def do_HEAD(self):
                self.do_GET()

            def do_GET(self):
                p = self.path.split('?', 1)[0]
                if p == '/placeholder-then-hls':
                    html_doc = (
                        '<!doctype html><html><head><title>PlaceholderThenHLS</title></head><body>'
                        '<video muted autoplay src="/assets/javascript/empty2.mp4"></video>'
                        '<script>'
                        'setTimeout(() => { fetch("/stream/chunklist.m3u8?token=abc"); }, 2200);'
                        '</script></body></html>'
                    ).encode('utf-8')
                    self._send(200, 'text/html; charset=utf-8', html_doc)
                elif p == '/js-only-hls':
                    html_doc = (
                        '<!doctype html><html><head><title>JSOnlyHLS</title></head><body>'
                        '<div id="root"></div><script>'
                        'setTimeout(() => { const x = new XMLHttpRequest(); x.open("GET", "/stream/ep.m3u8?id=7"); x.send(); }, 900);'
                        '</script></body></html>'
                    ).encode('utf-8')
                    self._send(200, 'text/html; charset=utf-8', html_doc)
                elif p == '/large-mp4':
                    html_doc = (
                        '<!doctype html><html><head><title>LargeMP4</title></head><body>'
                        '<video muted autoplay src="/media/movie.mp4"></video></body></html>'
                    ).encode('utf-8')
                    self._send(200, 'text/html; charset=utf-8', html_doc)
                elif p == '/timeout-weak':
                    html_doc = (
                        '<!doctype html><html><head><title>WeakOnly</title></head><body>'
                        '<video muted autoplay src="/assets/javascript/empty2.mp4"></video>'
                        '<video muted autoplay src="/media/clip.mp4"></video></body></html>'
                    ).encode('utf-8')
                    self._send(200, 'text/html; charset=utf-8', html_doc)
                elif p in ('/stream/chunklist.m3u8', '/stream/ep.m3u8'):
                    self._send(200, 'application/vnd.apple.mpegurl', m3u8)
                elif p == '/assets/javascript/empty2.mp4':
                    self._send(200, 'video/mp4', tiny)
                elif p == '/media/clip.mp4':
                    self._send(200, 'video/mp4', medium)
                elif p == '/media/movie.mp4':
                    if self.headers.get('Range'):
                        self._send(206, 'video/mp4', b'\x00' * 1024, content_length=1024,
                                   content_range=f'bytes 0-1023/{large_size}')
                    else:
                        self._send(200, 'video/mp4', b'\x00' * 4096 if self.command == 'GET' else b'',
                                   content_length=large_size)
                else:
                    self._send(404, 'text/plain', b'not found')

        self.srv = http.server.ThreadingHTTPServer(('127.0.0.1', 0), H)
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()
        self.addCleanup(lambda: (self.srv.shutdown(), self.srv.server_close()))
        self.base = f'http://127.0.0.1:{self.srv.server_address[1]}'

    def test_headless_placeholder_then_delayed_hls(self):
        sn, _ = self._sniff_headless(f'{self.base}/placeholder-then-hls', max_wait=16, quiet=1.5)
        ranked = page_sniff.ordered(sn.resources)
        self.assertTrue(ranked)
        self.assertEqual(ranked[0].kind, 'hls')
        self.assertIn('/stream/chunklist.m3u8?token=abc', ranked[0].url)
        self.assertTrue(all(r.small for r in ranked[1:]))

    def test_headless_js_only_hls(self):
        sn, _ = self._sniff_headless(f'{self.base}/js-only-hls', max_wait=14, quiet=1.5)
        ranked = page_sniff.ordered(sn.resources)
        self.assertTrue(ranked)
        self.assertEqual(ranked[0].kind, 'hls')
        self.assertIn('/stream/ep.m3u8?id=7', ranked[0].url)

    def test_headless_large_mp4_early_exit(self):
        t0 = time.monotonic()
        sn, _ = self._sniff_headless(f'{self.base}/large-mp4', max_wait=16, quiet=1.5)
        elapsed = time.monotonic() - t0
        ranked = page_sniff.ordered(sn.resources)
        self.assertTrue(ranked)
        self.assertEqual(ranked[0].kind, 'file')
        self.assertIn('/media/movie.mp4', ranked[0].url)
        self.assertGreaterEqual(ranked[0].size, 1_500_000)
        self.assertLess(elapsed, 13.0)

    def test_headless_timeout_returns_best_weak_candidate(self):
        t0 = time.monotonic()
        sn, _ = self._sniff_headless(f'{self.base}/timeout-weak', max_wait=5.0, quiet=1.0)
        elapsed = time.monotonic() - t0
        self.assertGreaterEqual(elapsed, 4.8)
        urls = ' '.join(r.url for r in sn.resources)
        self.assertIn('/media/clip.mp4', urls)
        self.assertIn('/assets/javascript/empty2.mp4', urls)
        self.assertFalse(page_sniff.has_main(sn.resources))         # 只有小文件和占位：等满 max_wait


if __name__ == '__main__':
    unittest.main()
