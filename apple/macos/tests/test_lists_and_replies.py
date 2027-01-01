"""Long lists, one of several videos after a restart, login pages instead of media, slashes in quality names."""
import http.server
import os
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest.mock import patch

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation

install_test_isolation()
from yt_dlp.extractor.youtube import YoutubeTabIE

from app import config, core, extractors, fastdl, task_files, task_store

assert_runtime_isolated()

MEDIA = b'\0\0\0\x18ftypmp42\0\0\0\0mp42isom' + bytes(range(256)) * 1200
JPG = b'\xff\xd8\xff\xe0' + bytes(range(256)) * 40
PAGES = (b'<!-- Hotel Wi-Fi -->\n<!DOCTYPE html><html><body>' + b'Please log in. ' * 100,
         b'<?xml version="1.0"?>\n<!DOCTYPE html PUBLIC "x"><html><body>' + b'Please log in. ' * 100,
         '<!-- 登录 -->'.encode() + '请先登录'.encode() * 100, b'{"code":-1,"trace":"' + b'x' * 1100 + b'"}',
         b'<!-- Wi-Fi --><!DOCTYPE html><html><body><svg></svg>' + b'Please log in. ' * 100, b'[{"error":"' + b'x' * 1100 + b'"}]')


class ListsAndRepliesTest(unittest.TestCase):
    def setUp(self):
        self.pages = pages = {}

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_args):
                pass

            def do_GET(self):
                kind, data = pages.get(self.path, ('text/plain', None))
                self.send_response(404 if data is None else 200)
                self.send_header('Content-Type', kind)
                self.send_header('Content-Length', str(len(data or b'')))
                self.end_headers()
                try:
                    self.wfile.write(data or b'')
                except OSError:
                    pass
        server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.base = f'http://127.0.0.1:{server.server_port}'
        self.settings = config.Settings()
        self.settings.save_subs = self.settings.embed_cover = False
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)

    def parse(self, url):
        found = []
        core.Parser(lambda: self.settings, lambda *_: None)._run(
            url, lambda _url, video: found.append(video), lambda *why: self.fail(why), lambda _url, col: found.extend(col['entries']))
        return found

    def manager(self):
        return core.DownloadManager(lambda: self.settings, lambda _task: None, lambda *_: None)

    def finish(self, task, start):
        start(task)
        end = time.monotonic() + 30
        while time.monotonic() < end and not (task.status in (core.DONE, core.FAILED) and task._settled.is_set()):
            time.sleep(0.02)
        return task.status

    def test_a_pasted_playlist_is_not_cut_at_200(self):
        def mix(_self, url, *_a, query=None, **_k):
            if url.endswith('/detail/'):
                return {'mix_info': {'mix_name': 'M'}}
            start, end = query['cursor'], min(query['cursor'] + 20, 300)
            return {'aweme_list': [{'aweme_id': str(7000 + i), 'desc': 'e'} for i in range(start, end)], 'cursor': end, 'has_more': end < 300}

        def tab(ie, _url):
            return ie.playlist_result([ie.url_result(f'https://www.youtube.com/watch?v={i:011d}', 'Youtube', f'{i:011d}', 't')
                                       for i in range(300)], 'PL', 'P')
        with patch.object(extractors.DouyinMixIE, '_download_json', mix), patch.object(extractors.time, 'sleep'), \
                patch.object(YoutubeTabIE, '_real_extract', tab), patch.object(core, 'ensure_js_runtime'):
            for url, count in (('https://www.iesdouyin.com/share/mix/detail/123/', 300),
                               (f'https://www.youtube.com/playlist?list=PL{"a" * 32}', 300),
                               ('https://www.youtube.com/@someone/videos', 200)):       # the latest videos, as the help says
                with self.subTest(url):
                    self.assertEqual(len(self.parse(url)), count)

    def several(self, *ids):
        return {'_type': 'playlist', 'id': 'post', 'entries': [
            {'id': i, 'title': 'Two', 'extractor': 'test', 'extractor_key': 'Test', 'webpage_url': f'{self.base}/page', 'ext': 'mp4',
             'formats': [{'format_id': 'v', 'url': f'{self.base}/{i}.mp4', 'ext': 'mp4', 'protocol': 'http', 'vcodec': 'h264', 'acodec': 'aac'}]}
            for i in ids]}

    def retried(self, before, after):
        """The second video fails, the app restarts, the page is parsed anew."""
        with patch.object(core, 'extract', lambda *_a, **_k: self.several(*before)):
            second = self.parse(self.base + '/page')[1]
            task = core.DownloadTask(second, second.options[0], str(self.folder))
            self.assertEqual(self.finish(task, self.manager().add), core.FAILED)
        task_store.save([task])
        self.addCleanup(task_store.save, [])
        self.pages.update({f'/{i}.mp4': ('video/mp4', MEDIA + str(i).encode()) for i in after})
        task, = task_store.load()
        manager = self.manager()
        manager.register_restored(task)
        with patch.object(core, 'extract', lambda *_a, **_k: self.several(*after)):
            self.finish(task, manager.resume)
        return task

    def test_one_of_several_videos_is_found_again_after_a_restart(self):
        task = self.retried(['111', '222'], ['333', '222', '111'])
        self.assertEqual(task.status, core.DONE, task.error)
        self.assertEqual(Path(task.filepath).read_bytes(), MEDIA + b'222')

    def test_another_video_is_never_taken_instead(self):
        for before, after in ((['111', '222'], ['111', '333']), (['page-1', 'page-2'], ['page-1', 'page-2'])):
            with self.subTest(before=before):
                self.pages.clear()
                self.assertEqual(self.retried(before, after).status, core.FAILED)
        self.assertEqual(list(self.folder.glob('*.mp4')), [])

    def test_replies_are_told_from_media(self):
        for page in PAGES:
            self.assertTrue(fastdl.is_reply(page[:1024]), page[:30])
        for head in (MEDIA[:1024], b'<a' + b'\xff' * 1022, b'a' * 1024, b'<', b'<?xml version="1.0"?>\n<MPD xmlns="x">' + b' ' * 1100,
                     b'<svg xmlns="http://www.w3.org/2000/svg"></svg>'):
            self.assertFalse(fastdl.is_reply(head[:1024]), head[:30])

    def test_a_login_page_is_not_a_finished_video(self):
        self.pages['/a.mp4'] = 'video/mp4', MEDIA
        video, = self.parse(self.base + '/a.mp4')
        self.pages['/a.mp4'] = 'text/html', PAGES[0]
        manager, task = self.manager(), core.DownloadTask(video, video.options[0], str(self.folder))
        manager.REPARSE_IDLE = 0
        with patch.object(core, '_retry_sleep', lambda _n: 0):
            self.assertEqual(self.finish(task, manager.add), core.FAILED)
        self.assertEqual(list(self.folder.glob('*.mp4')), [])

    def test_an_error_text_is_not_a_picture(self):
        self.pages.update({'/1.jpg': ('image/jpeg', JPG), '/2.jpg': ('text/plain', b'server busy')})
        info = {'id': 'g', 'title': 'Post', 'extractor_key': 'Test', 'webpage_url': self.base,
                'vd_gallery': [{'url': f'{self.base}/{n}.jpg', 'ext': 'jpg'} for n in (1, 2)]}
        video = core.ParsedVideo(self.base, info, 'Post', 'x', 0, '', core.build_options(info))
        manager, task = self.manager(), core.DownloadTask(video, video.options[0], str(self.folder))
        self.assertEqual(self.finish(task, manager.add), core.FAILED)
        self.assertEqual([p.name for p in self.folder.rglob('*.jpg')], ['Post_01.jpg'])
        self.pages['/2.jpg'] = 'image/jpeg', JPG
        self.assertEqual(self.finish(task, manager.resume), core.DONE)

    def test_a_slash_in_a_quality_name_makes_no_folder(self):
        for name in ('HD/2', 'x/../../../other', r'a\b'):
            option = core.QualityOption('x', name, 'x', 'video')
            task = core.DownloadTask(core.ParsedVideo('x', {'id': '1'}, 'T', 'x', 0, '', [option]), option, str(self.folder))
            self.assertEqual(os.path.dirname(task_files.output_template(task, self.settings, core._now_name)), str(self.folder))


if __name__ == '__main__':
    unittest.main()
