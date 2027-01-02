"""An export keeps the comments that were read: after an error half way, and with half an emoji in a text."""
import json
import os
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import patch

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation

install_test_isolation()
from yt_dlp.extractor.youtube import YoutubeIE
from yt_dlp.networking.exceptions import TransportError
from yt_dlp.utils import ExtractorError

from app import bilibili, comments, config, core

assert_runtime_isolated()

WBI = {'img_url': f'https://i0.hdslb.com/{"a" * 32}.png', 'sub_url': f'https://i0.hdslb.com/{"b" * 32}.png'}


def bili_site(title='t', text='x', login=True, total=5000):
    """Three pages of 20 comments. login: what the site says about the saved login."""
    turn = []

    def get(url, **_):
        if url.endswith('/nav'):
            data = {'isLogin': login, 'wbi_img': WBI}
        elif url.endswith('/view'):
            data = {'aid': 1, 'bvid': 'BV1xx411c7mD', 'title': title, 'owner': {'mid': 9, 'name': 'u'}, 'stat': {'reply': total}}
        else:
            turn.append(1)
            data = {'cursor': {'is_end': len(turn) == 3, 'all_count': total, 'pagination_reply': {'next_offset': str(len(turn))}},
                    'replies': [{'rpid': len(turn) * 100 + i, 'mid': 1, 'member': {'uname': 'n'}, 'content': {'message': text}, 'ctime': 1}
                                for i in range(20)]}
        body = json.dumps({'code': 0 if login or not url.endswith('/nav') else -101, 'data': data})
        return SimpleNamespace(status_code=200, json=lambda: json.loads(body))
    return SimpleNamespace(get=get, cookies=[SimpleNamespace(name='buvid3')], headers={})


def youtube_video(self, _url):
    return {'id': 'abcdefghijk', 'title': 'T', 'formats': [{'format_id': 'v', 'url': 'http://127.0.0.1:9/v.mp4', 'ext': 'mp4'}],
            '__post_extractor': self.extract_comments(None, None, None, None)}


class KeptCommentsTest(unittest.TestCase):
    def options(self, *formats):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        return comments.Options(max_main=0, sub_mode='none', avatars=False, images=False, formats=formats, out_root=temp.name)

    def youtube(self, count, error):
        def pages(*_a, **_k):
            yield from ({'id': f'c{i}', 'text': 't', 'author': 'a', 'parent': 'root'} for i in range(count))
            if error:
                raise error
        with patch.object(YoutubeIE, '_real_extract', youtube_video), patch.object(YoutubeIE, '_get_comments', pages), \
                patch.object(core, 'ensure_js_runtime'):
            return comments.Fetcher(self.options('csv'), settings=config.Settings()).fetch('https://youtu.be/abcdefghijk')

    def test_youtube_error_keeps_what_was_read(self):
        lost = ExtractorError('Unable to download API page', cause=TransportError('timed out'))
        result = self.youtube(500, lost)
        self.assertEqual(result.n_main, 500)
        self.assertEqual(result.stopped, core.friendly_error(lost)[0])
        self.assertTrue(os.path.getsize(result.files['csv']))
        with self.assertRaises(comments.CommentError):
            self.youtube(0, lost)
        with self.assertRaises(comments.CommentError) as off:
            self.youtube(0, YoutubeIE.CommentsDisabled())
        self.assertTrue(off.exception.fatal)

    def test_youtube_stop_and_end_are_told_apart(self):
        self.assertEqual(self.youtube(5, KeyboardInterrupt()).stopped, '已停止')
        self.assertEqual(self.youtube(5, None).stopped, '')

    def bili(self, site, *formats, **options):
        with patch.object(bilibili, '_session_with_cookies', lambda: site), patch.object(bilibili, 'is_logged_in', lambda: True), \
                patch.object(comments.fastdl, 'use_proxy'), patch.object(comments.Fetcher, '_pause'):
            opts = self.options(*formats)
            vars(opts).update(options)
            return comments.Fetcher(opts).fetch('https://www.bilibili.com/video/BV1xx411c7mD')

    def test_half_emoji_does_not_lose_the_comments(self):
        result = self.bili(bili_site('猫\ud83d', '好\ud83d 😀'), 'html', 'xlsx', 'csv')
        self.assertEqual(result.n_main, 60)
        self.assertTrue(all(os.path.getsize(p) for p in result.files.values()))
        self.assertEqual(result.comments[0]['text'], '好 😀')

    def test_expired_bilibili_login_is_not_complete(self):
        expired = self.bili(bili_site(login=False), 'csv')
        self.assertEqual((expired.n_main, expired.need_login), (60, True))
        self.assertIn('过期', expired.stopped)
        self.assertTrue(os.path.getsize(expired.files['csv']))
        for got in (self.bili(bili_site(), 'csv'), self.bili(bili_site(login=False, total=60), 'csv'),
                    self.bili(bili_site(login=False), 'csv', max_main=30)):       # logged in; all there is; all that was asked for
            self.assertEqual((got.stopped, got.need_login), ('', False))


if __name__ == '__main__':
    unittest.main()
