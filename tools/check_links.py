"""Offline link fixture by default. Use --live with test links on stdin for stream probes."""
import os
import sys
import threading
from types import SimpleNamespace

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, ROOT)
PROBE_BYTES = 64 * 1024


def diagnostic(run, args, *, login=False):
    """CLI only. Silence native code, worker threads and late shutdown logs too."""
    # Windowed Python builds may have no attached console.
    with os.fdopen(os.dup(sys.stdout.fileno()), 'w', encoding='utf-8') as report:
        with open(os.devnull, 'w', encoding='utf-8') as sink:
            for stream in (sys.stdout, sys.stderr):
                os.dup2(sink.fileno(), stream.fileno())
        if args not in ([], ['--live']) and not (login and args == ['--live', '--login']):
            print('Invalid arguments. Use --live and stdin for live tests.', file=report)
            return 2
        try:
            from apple.shared.test_isolation import install_test_isolation
            root = install_test_isolation(enable_qt=False)
            passed, total = run(root, bool(args))
            if type(passed) is not int or type(total) is not int:
                raise ValueError
            print('Live' if args else 'Fixture', f'{passed}/{total} passed', file=report)
            return 0 if passed == total and total else 1
        except Exception:  # noqa: BLE001 - exceptions can contain private inputs
            print('Diagnostic failed', file=report)
            return 1


def parse(parser, url):
    done = threading.Event()
    result = []

    def finish(value):
        result.append(value)
        done.set()

    parser.submit(url, lambda _, video: finish(video), lambda *_: finish(None),
                  lambda _, collection: finish(True), probe=False)
    return result[0] if done.wait(120) else None


def probe_stream(ydl, info, fid):
    from yt_dlp.networking import Request
    f = next((x for x in info.get('formats') or [] if x.get('format_id') == fid), None) or info
    headers = dict(f.get('http_headers') or info.get('http_headers') or {})
    playlist = (f.get('protocol') or '').startswith('m3u8')
    url = f.get('url')
    if f.get('fragments'):
        frag = f['fragments'][0]
        url = frag.get('url') or (f.get('fragment_base_url') or '') + (frag.get('path') or '')
    if not url:
        return False
    if not playlist:
        headers['Range'] = f'bytes=0-{PROBE_BYTES - 1}'
    try:
        with ydl.urlopen(Request(url, headers=headers)) as response:
            data = response.read(PROBE_BYTES)
    except Exception:  # noqa: BLE001
        return False
    return b'#EXTM3U' in data[:200] if playlist else bool(data)


def check_links(root, live):
    from app import browser, core
    from app.config import Settings

    if not live:
        from io import BytesIO
        fixture = 'https://example.invalid/fixture.mp4'
        ydl = SimpleNamespace(urlopen=lambda request: BytesIO(b'fixture'))
        return int(core.extract_urls(fixture) == [fixture] and probe_stream(ydl, {'url': fixture}, None)), 1

    from app import pan     # needs PySide6, which the offline check must not require
    urls = [u for u in core.extract_urls(sys.stdin.read()) if not pan.is_pan_url(u)]
    browser.available = lambda: False
    browser.installed = lambda: []
    settings = Settings()
    core.preload()
    parser = core.Parser(lambda: settings, lambda *_: None, workers=4)
    ydl = core.new_ydl(core.base_options(settings, core._Logger()))
    passed = 0
    for url in urls:
        video = parse(parser, url)
        if video is True or (video and video.options and video.options[0].streams and
                             all(probe_stream(ydl, video.info, fid) for fid, _ in video.options[0].streams)):
            passed += 1
    return passed, len(urls)


if __name__ == '__main__':
    sys.exit(diagnostic(check_links, sys.argv[1:]))
