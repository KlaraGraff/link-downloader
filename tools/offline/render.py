"""弹幕、动图和动态照片。"""
import base64
import contextlib
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import types
import unittest
from unittest import mock
from testkit import PROGRAMS, needs, needs_program, BRIDGE
from app import core
from . import _TMP


@needs('yt_dlp')
class XGifTest(unittest.TestCase):
    """X 的动图（2-10）：默认存成 GIF；普通视频不能出现任何 GIF 选项；修好让安卓不认文件的那处错误"""

    @staticmethod
    def tweet(url):
        return {'id': '1', 'title': '标题', 'extractor_key': 'Twitter', 'formats': [{'format_id': 'http', 'url': url, 'ext': 'mp4', 'protocol': 'https'}],
                'thumbnails': [{'id': 'small', 'width': 100, 'height': 80}, {'id': 'orig', 'width': 498, 'height': 280}]}

    class _IE:
        asked = []

        def _request_webpage(self, req, *_a, **_k):
            self.asked.append((req.method, req.url))
            return type('R', (), {'headers': {'Content-Length': '34790'}})()

    def test_only_gifs_are_marked(self):
        from app import extractors
        gif = self.tweet('https://video.twimg.com/tweet_video/AbC.mp4')
        video = self.tweet('https://video.twimg.com/ext_tw_video/1/pu/vid/avc1/720x1280/x.mp4')
        photos = {'id': '1', 'vd_gallery': [{}], 'formats': [{'url': 'https://pbs.twimg.com/media/x.jpg', 'ext': 'jpg'}]}
        r = extractors._mark_tweet_gifs(self._IE(), {'_type': 'playlist', 'entries': iter([gif, video, photos])}, '1')
        self.assertEqual([bool(e.get('vd_gif')) for e in r['entries']], [True, False, False])
        self.assertEqual(self._IE.asked, [('HEAD', 'https://video.twimg.com/tweet_video/AbC.mp4')])     # 只有动图多问一次大小
        o = core.build_options(gif)
        self.assertEqual([(x.kind, x.convert, x.limit) for x in o], [('image', 'gif', 1_000_000), ('image', 'gif', 0), ('video', '', 0)])
        self.assertIn('498×280 · 34 KB', o[2].label)
        self.assertEqual(core.short_summary(gif, o), 'GIF 动图')
        o = core.build_options(video)
        self.assertFalse([x.label for x in o if 'GIF' in x.label or x.convert == 'gif'])

    @staticmethod
    def _media(kind, mid):
        """推文接口里的一个媒体：动图是 animated_gif，只有一条 tweet_video 的 MP4；视频是 video"""
        folder = 'tweet_video' if kind == 'animated_gif' else 'ext_tw_video/1/pu/vid/avc1/720x1280'
        return {'type': kind, 'id_str': mid, 'media_url_https': f'https://pbs.twimg.com/tweet_video_thumb/{mid}.jpg',
                'original_info': {'width': 420, 'height': 420}, 'sizes': {'small': {'w': 100, 'h': 100}},
                'video_info': {'variants': [{'bitrate': 0, 'content_type': 'video/mp4', 'url': f'https://video.twimg.com/{folder}/{mid}.mp4'}]}}

    def _extract(self, media, url, quoted=None):
        """用真的 TwitterIE 和补丁解析，接口换成给定的推文数据，不联网"""
        import yt_dlp
        from yt_dlp.extractor.twitter import TwitterIE
        from app import extractors
        extractors._patch_twitter()
        status = {'full_text': '动图 https://t.co/abc', 'user': {'name': '甲', 'screen_name': 'jia'}, 'extended_entities': {'media': media}}
        if quoted:
            status['quoted_status'] = {'extended_entities': {'media': quoted}}
        ie = TwitterIE(yt_dlp.YoutubeDL({'quiet': True, 'no_warnings': True, 'noplaylist': True}))
        ie._call_graphql_api = lambda *_a, **_k: {}
        ie._graphql_to_legacy = lambda _raw, _twid: status
        ie._request_webpage = lambda *_a, **_k: type('R', (), {'headers': {'Content-Length': '34790'}})()
        return ie._real_extract(url)

    def test_share_link_that_points_at_a_gif(self):
        """X 手机端分享动图，链接结尾是「/video/1?…」。yt-dlp 只认真正的视频，报 Media #1 is not a video"""
        from yt_dlp.utils import ExtractorError
        gif, video = self._media, lambda mid: self._media('video', mid)
        base = 'https://x.com/jia/status/2000000000000000001'
        plain = self._extract([gif('animated_gif', '11')], base)
        r = self._extract([gif('animated_gif', '11')], base + '/video/1?a=jpq&s=19')
        self.assertEqual((r.get('_type'), r['id'], r.get('vd_gif'), [f['url'] for f in r['formats']]),
                         (None, '11', True, ['https://video.twimg.com/tweet_video/11.mp4']))
        self.assertEqual({k: r[k] for k in ('id', 'title', 'display_id', 'vd_gif')}, {k: plain[k] for k in ('id', 'title', 'display_id', 'vd_gif')})
        self.assertEqual(r['formats'][0].get('filesize'), 34790)
        # 一条推文几个动图：链接指的是第几个就给第几个，和视频一样；不带编号的还是整条都给
        many = [gif('animated_gif', str(n)) for n in (11, 12, 13)]
        r = self._extract(many, base + '/video/2?s=19')
        self.assertEqual((r.get('_type'), r['id'], r.get('vd_gif'), r['title']), (None, '12', True, '甲 - 动图 #2'))
        whole = self._extract(many, base)
        self.assertEqual((whole['_type'], [e['id'] for e in whole['entries']]), ('playlist', ['11', '12', '13']))
        # 图片排在前面时，编号按全部媒体数：第 2 个是动图
        photo = {'type': 'photo', 'id_str': '9', 'media_url_https': 'https://pbs.twimg.com/media/9.jpg'}
        r = self._extract([photo, gif('animated_gif', '11')], base + '/video/2')
        self.assertEqual((r.get('_type'), r['id'], r.get('vd_gif')), (None, '11', True))
        # 本条没有媒体、动图在引用的推文里
        r = self._extract([], base + '/video/1', quoted=[gif('animated_gif', '21')])
        self.assertEqual((r['id'], r.get('vd_gif')), ('21', True))
        # 用户名正好叫 video 也不认错
        r = self._extract([gif('animated_gif', '11')], 'https://x.com/video/status/2000000000000000001/video/1')
        self.assertEqual((r['id'], r.get('vd_gif')), ('11', True))
        # 原来就对的不变：指向真视频的只给那一个；编号超出的、指向图片的照旧报错
        mixed = [video('31'), gif('animated_gif', '32')]
        r = self._extract(mixed, base + '/video/1')
        self.assertEqual((r.get('_type'), r['id'], bool(r.get('vd_gif'))), (None, '31', False))
        r = self._extract(mixed, base + '/video/2')
        self.assertEqual((r.get('_type'), r['id'], r.get('vd_gif')), (None, '32', True))
        with self.assertRaisesRegex(ExtractorError, 'Video #5 is unavailable'):
            self._extract(many, base + '/video/5')
        with self.assertRaisesRegex(ExtractorError, 'Media #1 is not a video'):
            self._extract([photo, video('31')], base + '/video/1')

    def test_phone_options(self):
        sys.path.insert(0, BRIDGE)
        import android_bridge as b
        from app import extractors
        gif = extractors._mark_tweet_gifs(self._IE(), self.tweet('https://video.twimg.com/tweet_video/AbC.mp4'), '1')
        saved, b._core = b._core, core
        try:
            self.assertEqual([o.convert for o in b._phone_options(gif)[1]], ['gif', 'gif', ''])
        finally:
            b._core = saved

    @needs_program('ffmpeg')
    def test_fix_ctts(self):
        from app import extractors
        ff = PROGRAMS['ffmpeg']
        path = os.path.join(_TMP, 'x.mp4')
        subprocess.run([ff, '-v', 'error', '-y', '-f', 'lavfi', '-i', 'testsrc=size=160x120:rate=10:duration=2', '-pix_fmt', 'yuv420p',
                        '-c:v', 'libx264', '-bf', '2', path], check=True)
        with open(path, 'rb') as f:
            good = f.read()
        i = good.index(b'ctts') + 4
        self.assertEqual(good[i:i + 4], b'\0\0\0\0')
        self.assertEqual(extractors.fix_mp4_ctts(path), 0)          # 没毛病的文件不动
        with open(path, 'wb') as f:
            f.write(good[:i] + b'\0\0\0\1' + good[i + 4:])
        self.assertEqual(extractors.fix_mp4_ctts(path), 1)
        with open(path, 'rb') as f:
            self.assertEqual(f.read(), good)                         # 改回来以后和原来一个字节都不差
        neg = good[:i] + b'\0\0\0\1' + good[i + 4:i + 12] + b'\xff\xff\xff\xf6' + good[i + 16:]     # 有负的偏移：必须是版本 1
        with open(path, 'wb') as f:
            f.write(neg)
        extractors.fix_mp4_ctts(path)
        with open(path, 'rb') as f:
            self.assertEqual(f.read()[i:i + 4], b'\1\0\0\0')
        with open(path, 'wb') as f:                                  # 不是 MP4：不动、不报错
            f.write(b'<html>not found</html>')
        self.assertEqual(extractors.fix_mp4_ctts(path), 0)

    @needs_program('ffmpeg')
    def test_make_gif(self):
        from app import gif, proc_job, task_files
        ff = PROGRAMS['ffmpeg']
        src, dst = os.path.join(_TMP, 'g.mp4'), os.path.join(_TMP, 'g.gif')
        subprocess.run([ff, '-v', 'error', '-y', '-f', 'lavfi', '-i', 'mandelbrot=size=320x240:rate=24', '-t', '2', '-pix_fmt', 'yuv420p', src],
                       check=True)
        w, h, size, text = gif.make(ff, src, dst, 0)
        self.assertEqual((w, h, size, text), (320, 240, os.path.getsize(dst), ''))
        self.assertGreater(size, 1_000_000)
        w, h, small, text = gif.make(ff, src, dst, 300_000, original=task_files.signature(dst))
        self.assertLessEqual(small, 300_000)
        self.assertEqual(small, os.path.getsize(dst))
        self.assertIn(f'从 320×240 缩小到 {w}×{h}', text)
        self.assertIn('ChatGPT', text)
        self.assertEqual(gif.note(498, 280, 10, 480, 270, 10), '')   # 没差多少就不提醒
        with self.assertRaises(InterruptedError):                    # 中途点取消：马上停（用一条自己不会结束的命令来试）
            proc_job.run_ffmpeg([ff, '-v', 'error', '-f', 'lavfi', '-i', 'testsrc=size=320x240:rate=24', '-f', 'null', '-'], _TMP, lambda: True)


@needs('yt_dlp')
class BiliOpusTest(unittest.TestCase):
    """B站 图文（动态里的图片、专栏）：yt-dlp 只认动态里的视频，图文报 No valid video URL found"""

    @staticmethod
    def _page(top=(), body=(), title='标题', words='第一段', *, extra=(), web_title='网页标题', opus_id=''):
        pic = lambda u, live='': {'url': u, 'width': 1984, 'height': 1184, 'size': 2318.8, 'live_url': live}
        paragraphs = [{'para_type': 1, 'text': {'nodes': [{'type': 'TEXT_NODE_TYPE_WORD', 'word': {'words': words}}]}, 'pic': None}]
        paragraphs += [{'para_type': 2, 'text': None, 'pic': {'pics': [pic(*([u] if isinstance(u, str) else u))], 'style': 2}} for u in body]
        paragraphs.extend(extra)
        modules = [{'module_type': 'MODULE_TYPE_TOP', 'module_top': {'display': {'type': 1, 'album': {'pics': [pic(u) for u in top]}, 'video': None}}},
                   {'module_type': 'MODULE_TYPE_TITLE', 'module_title': {'text': title} if title else None},
                   {'module_type': 'MODULE_TYPE_AUTHOR', 'module_author': {'name': '甲', 'mid': 123, 'pub_ts': '1716177905'}},
                   {'module_type': 'MODULE_TYPE_CONTENT', 'module_content': {'paragraphs': paragraphs}},
                   {'module_type': 'MODULE_TYPE_STAT', 'module_stat': {'like': {'count': 364}, 'comment': {'count': 6}}}]
        state = {'detail': {'id_str': opus_id, 'basic': {'title': f'{web_title} - 哔哩哔哩'}, 'modules': modules}}
        return '<html><script>window.__INITIAL_STATE__=' + json.dumps(state, ensure_ascii=False) + ';(function(){})();</script></html>'

    def _extract(self, url, webpage, landed=None, video=None):
        """用真的解析器，网页换成给定的内容，不联网。返回（结果，问过哪个网页）"""
        import yt_dlp
        from yt_dlp.utils import ExtractorError
        from app import extractors
        asked = []

        def fetch(page, *_a, **_k):
            asked.append(page)
            return webpage, type('R', (), {'url': landed or page})()

        class Dynamic:
            def extract(self, u):
                asked.append(u)
                if video is None:
                    raise ExtractorError('No valid video URL found', expected=True)
                return video

        ydl = yt_dlp.YoutubeDL({'quiet': True, 'no_warnings': True}, auto_init=False)
        ydl.get_info_extractor = lambda key: Dynamic()
        ie = extractors.BilibiliOpusIE(ydl)
        ie._download_webpage_handle = fetch
        return ie._real_extract(url), asked

    def test_article_with_pictures(self):
        a, b, c = ('https://i0.hdslb.com/bfs/article/%s.png' % x for x in 'abc')
        # 顶上的大图是正文头两张再出现一次，地址写法还不一样（http、带缩小参数）：只算一张，按正文的先后
        page = self._page(top=[a, 'http://i0.hdslb.com/bfs/article/b.png@1192w.webp'], body=[a, b, (c, '//i0.hdslb.com/bfs/live/c.mp4')])
        r, asked = self._extract('https://m.bilibili.com/opus/900000000000000004?spm_id_from=333', page)
        self.assertEqual(asked, ['https://www.bilibili.com/opus/900000000000000004'])
        self.assertEqual([i['url'] for i in r['vd_gallery']], [a, b, c])
        self.assertEqual([(i['ext'], i['width'], i['height'], i['thumb']) for i in r['vd_gallery'][:1]], [('png', 1984, 1184, a + '@480w.webp')])
        self.assertEqual([i.get('live') for i in r['vd_gallery']], [None, None, {'url': 'https://i0.hdslb.com/bfs/live/c.mp4', 'ext': 'mp4'}])
        self.assertEqual(r['vd_gallery'][0]['http_headers']['Referer'], 'https://www.bilibili.com/')
        self.assertEqual((r['id'], r['title'], r['uploader'], r['uploader_id'], r['timestamp'], r['like_count'], r['description'], r['webpage_url']),
                         ('900000000000000004', '标题', '甲', '123', 1716177905, 364, '第一段', 'https://www.bilibili.com/opus/900000000000000004'))
        self.assertEqual([(o.kind, o.label) for o in core.build_options(r)][:1], [('gallery', '全部 3 张图片 + 1 段实况视频 · PNG')])
        self.assertEqual(core.platform_name({'extractor_key': 'BilibiliOpus'}), 'B站')

    def test_other_addresses(self):
        from app import extractors
        a = 'https://i0.hdslb.com/bfs/new_dyn/a.jpg'
        # 动态里直接发的图：只有顶上那一组，没有标题，用正文当标题
        r, asked = self._extract('https://t.bilibili.com/900000000000000004', self._page(top=[a], title='', words='今天\n 的图'))
        self.assertEqual((asked, [i['url'] for i in r['vd_gallery']], r['title']),
                         (['https://www.bilibili.com/opus/900000000000000004'], [a], '网页标题'))
        # 旧的专栏地址：网页会跳到 opus，编号从跳到的地址里取
        r, asked = self._extract('https://www.bilibili.com/read/cv30000003?from=x', self._page(body=[a]),
                                 landed='https://www.bilibili.com/opus/900000000000000004')
        self.assertEqual((asked, r['id'], r['webpage_url']), (['https://www.bilibili.com/read/cv30000003/'], '900000000000000004',
                                                              'https://www.bilibili.com/opus/900000000000000004'))
        suitable = extractors.BilibiliOpusIE.suitable
        self.assertTrue(all(suitable(u) for u in ('https://www.bilibili.com/opus/1', 'https://bilibili.com/opus/1', 'https://m.bilibili.com/dynamic/1',
                                                   'https://www.bilibili.com/read/mobile/1', 'https://www.bilibili.com/read/mobile?id=1')))
        self.assertFalse(any(suitable(u) for u in ('https://www.bilibili.com/video/BV1GJ411x7h7', 'https://space.bilibili.com/1/dynamic',
                                                    'https://live.bilibili.com/1', 'https://www.bilibili.com/read/home')))

    def test_full_text_from_the_post_instead_of_its_preview(self):
        # 主页只给几句话和一张封面，选中后读原帖。保留空行、提及、链接原文和图片顺序。
        extra = [{'text': {'nodes': []}},
                 {'heading': {'nodes': [{'word': {'words': '详情'}}]}},
                 {'text': {'nodes': [{'rich': {'text': '@乙 ', 'orig_text': ''}},
                                     {'rich': {'text': '网页链接', 'orig_text': 'https://example.com/news'}}]}},
                 {'list': {'items': [{'nodes': [{'word': {'words': '公式'}}, {'formula': {'latex_content': 'a+b'}}]},
                                     {'nodes': [{'word': {'words': '示例'}}]}]}},
                 {'code': {'content': 'a = 1\nb = 2'}}]
        page = self._page(top=['https://i0.hdslb.com/bfs/a.jpg'], body=['https://i0.hdslb.com/bfs/b.jpg'],
                          title='', web_title='甲的动态', extra=extra, opus_id='231')
        r, _ = self._extract('https://www.bilibili.com/opus/231', page)
        self.assertEqual(r['description'], '第一段\n\n详情\n@乙 https://example.com/news\n公式a+b\n示例\na = 1\nb = 2')
        self.assertTrue(r['title'].startswith('第一段 详情'))
        self.assertEqual(len(r['vd_gallery']), 2)
        self.assertEqual([j[0] for j in core.gallery_files(r, pick=[2])], [2])

    def test_wrong_post_is_not_downloaded(self):
        from yt_dlp.utils import ExtractorError
        with self.assertRaisesRegex(ExtractorError, '图文编号'):
            self._extract('https://www.bilibili.com/opus/231',
                          self._page(top=['https://i0.hdslb.com/bfs/a.jpg'], opus_id='232'))

    def test_posts_without_pictures(self):
        from yt_dlp.utils import ExtractorError
        shell = '<html><title>动态-哔哩哔哩</title></html>'          # 带视频的动态：这个网页里没有数据
        video = {'_type': 'url', 'url': 'https://www.bilibili.com/video/BV1TAmBYVEJr'}
        r, asked = self._extract('https://www.bilibili.com/opus/900000000000000002', shell, video=video)
        self.assertEqual((r, asked[1:]), (video, ['https://t.bilibili.com/900000000000000002']))       # 交回内核原来的解析器
        for url, page in (('https://t.bilibili.com/900000000000000002', shell),
                          ('https://www.bilibili.com/opus/900000000000000002', self._page()),            # 纯文字
                          ('https://www.bilibili.com/read/cv1', shell)):
            with self.assertRaises(ExtractorError) as e:
                self._extract(url, page)
            self.assertIn('没有找到图片或视频', str(e.exception))


class DanmakuAreaTest(unittest.TestCase):
    """弹幕显示范围（#37）：滚动、顶部弹幕不超出选的范围，底部弹幕从最下面往上排、行数一样多；两端用同一套规则"""
    # 滚动 1、底部 4、顶部 5、逆向 6：每种在同一时刻来一大堆，都能把轨道占满
    XML = '<i>' + ''.join(f'<d p="{mode * 20}.0,{mode},25,16777215,0,0,0,0">弹幕{mode}-{i}</d>' for mode in (1, 4, 5, 6) for i in range(60)) + '</i>'

    @staticmethod
    def boxes(ass):
        """ASS 里每条弹幕：(种类, 上边, 下边)"""
        for m in re.finditer(r'\\(?:move\((-?)\d+,(\d+),|an(8|2)\\pos\(\d+,(\d+)\))', ass):
            y = int(m[2] or m[4])
            kind = {'8': 'top', '2': 'bottom'}.get(m[3]) or ('rscroll' if m[1] else 'scroll')
            yield (kind, y - 46, y) if kind == 'bottom' else (kind, y, y + 46)

    @staticmethod
    def rows(h, area):
        """每种弹幕有几行。默认的 3/4 只管滚动弹幕，顶部、底部的不限（2.8.0 和更早就是这样）；选得更小才一起限制"""
        n = int(h * area / 100 // 52)
        fixed = n if area < 75 else h // 52
        return {'scroll': n, 'rscroll': n, 'top': fixed, 'bottom': fixed}

    def test_rows_stay_inside(self):
        from app import danmaku
        from app.config import DANMAKU_AREAS
        items = danmaku.parse_xml(self.XML)
        for w, h in ((1920, 1080), (1080, 1920)):
            for area in DANMAKU_AREAS:
                with self.subTest(size=(w, h), area=area):
                    ass = danmaku.to_ass(items, w, h, area=area)
                    seen = {}
                    for kind, top, bottom in self.boxes(ass):
                        seen.setdefault(kind, []).append((top, bottom))
                    self.assertEqual({k: len(set(v)) for k, v in seen.items()}, self.rows(h, area))     # 范围里都用上了
                    limit = h * area / 100
                    self.assertLessEqual(max(b for k in ('scroll', 'rscroll') for _, b in seen[k]), limit)
                    if area != 75:
                        self.assertLessEqual(max(b for _, b in seen['top']), limit)
                        self.assertGreaterEqual(min(t for t, _ in seen['bottom']), h - limit)
                    self.assertEqual(max(b for _, b in seen['bottom']), h)          # 底部弹幕还贴着最下面

    def test_default_is_three_quarters(self):
        from app import danmaku
        items = danmaku.parse_xml(self.XML)
        self.assertEqual(danmaku.to_ass(items), danmaku.to_ass(items, area=75))
        self.assertNotEqual(danmaku.to_ass(items), danmaku.to_ass(items, area=50))

    def test_phone_layout_same_rows(self):
        from app import danmaku
        for area in (10, 50, 75, 100):
            lay = danmaku.layout(self.XML, 1280, 720, area)
            rows = {}
            for _, kind, _, _, _, row, _ in lay['items']:
                rows.setdefault(kind, set()).add(row)
            want = self.rows(1080, area)
            self.assertEqual(rows, {i: set(range(want[k])) for i, k in enumerate(('scroll', 'rscroll', 'top', 'bottom'))})
        small = danmaku.layout(self.XML, 1920, 1080, 1)['items']
        self.assertEqual({row for *_, row, _ in small}, {0})           # 再小也留一行

    def test_file_and_setting(self):
        from app import config, core, danmaku
        folder = tempfile.mkdtemp(dir=_TMP)
        path = config.CONFIG_PATH
        config.CONFIG_PATH = os.path.join(folder, 'settings.json')
        self.addCleanup(setattr, config, 'CONFIG_PATH', path)
        self.assertEqual(config.Settings.load().danmaku_area, danmaku.AREA)
        for saved, want in ((10, 10), (100, 100), (33, 75), ('半屏', 75), (None, 75)):
            with open(config.CONFIG_PATH, 'w', encoding='utf-8') as f:
                json.dump({'danmaku_area': saved}, f, ensure_ascii=False)
            self.assertEqual(config.Settings.load().danmaku_area, want)

        # 下载的时候真的按设置来
        base = os.path.join(folder, '片')

        class Ydl:
            def __enter__(self):
                return self

            def __exit__(self, *a):
                pass

            def process_ie_result(self, info, download):
                with open(base + '.danmaku.xml', 'w', encoding='utf-8') as f:
                    f.write(DanmakuAreaTest.XML)
        s = config.Settings(save_danmaku=True, burn_danmaku=False, save_subs=False, danmaku_area=25)
        dl = core.DownloadManager(lambda: s, lambda t: None, lambda *a: None)
        info = {'subtitles': {'danmaku': [{}]}, 'formats': [{'format_id': '80', 'width': 1920, 'height': 1080}]}
        from app.task_files import TaskFiles
        task = types.SimpleNamespace(id=1, video=types.SimpleNamespace(info=info), filepath=base + '.mp4', section=None, files=TaskFiles(folder),
                                     save_subs=False, save_danmaku=True, danmaku_xml='', extras=[], attachments={}, recovery={}, stage='', status='', _stop=None,
                                     option=types.SimpleNamespace(kind='video', format='80', streams=[('80', '')]))
        with mock.patch.object(core, 'new_ydl', lambda opts: Ydl()), mock.patch.object(core, 'fix_hls_subs', lambda y, i, *a: i):
            core.DownloadManager._download_extras(dl, task, None)
        self.assertEqual(task.attachments, {base + '.danmaku.ass': 'danmaku'})
        with open(base + '.danmaku.ass', encoding='utf-8-sig') as f:
            self.assertLessEqual(max(b for k, _, b in self.boxes(f.read()) if k != 'bottom'), 270)

        # 手机版也是
        sys.path.insert(0, BRIDGE)
        import android_bridge as b
        base = os.path.join(folder, 'dm')
        option = core.QualityOption('1080p', '1080p', '80', 'video', res=1080, streams=[('80', 0)])
        with mock.patch.object(b, '_core', core), mock.patch.dict(b._infos, {'dm': (info, [option])}), mock.patch.object(core, 'new_ydl', lambda opts: Ydl()):
            r = json.loads(b.danmaku_prepare('dm', 0, folder, area=25))
        with open(r['layout'], encoding='utf-8') as f:
            self.assertEqual({row for *_, row, _ in json.load(f)['items']}, set(range(5)))


@needs('yt_dlp')
class DanmakuSegmentTest(unittest.TestCase):
    """B站完整弹幕：旧 XML 接口有条数上限，改用 protobuf 分段接口取全，写回同一种 XML；接口失败时保留旧 XML"""
    FIXTURE = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'fixtures', 'bili_dm_seg.b64')  # 真实一段里的 32 条（base64）
    CID = '44556552012'
    INFO = {'duration': 400, 'webpage_url': 'https://www.bilibili.com/video/BV1kcUvzuEuW',
            'subtitles': {'danmaku': [{'ext': 'xml', 'url': f'https://comment.bilibili.com/{CID}.xml'}]},
            'formats': [{'format_id': '80', 'width': 1920, 'height': 1080}]}
    # 旧接口：一条和分段接口重复（同一个弹幕 id），一条只有旧接口有
    LEGACY = ('<?xml version="1.0" encoding="UTF-8"?><i><maxlimit>500</maxlimit>'
              '<d p="7.71500,1,25,16777215,1797590322,0,81da9c94,2269111106662865152,11">真快啊，又一年了</d>'
              '<d p="1.50000,4,25,255,1797590000,0,abcd,1,10">只在旧接口</d></i>')

    def setUp(self):
        from app import danmaku_seg
        self.seg = danmaku_seg
        with open(self.FIXTURE, 'rb') as f:
            self.data = base64.b64decode(f.read())
        self.folder = tempfile.mkdtemp(dir=_TMP)

    def ydl(self, fail=None, legacy=True, base=None, on_url=None):
        test, asked = self, []

        class Ydl:
            def __enter__(self):
                return self

            def __exit__(self, *a):
                pass

            def process_ie_result(self, info, download):
                if legacy:
                    with open(base + '.danmaku.xml', 'w', encoding='utf-8') as f:
                        f.write(test.LEGACY)

            def urlopen(self, req):
                asked.append(req)
                if on_url:
                    on_url()
                if fail:
                    raise fail
                return io.BytesIO(test.data if req.url.endswith('segment_index=1') else b'')
        return Ydl(), asked

    def test_decode_recorded_segment(self):
        elems = self.seg.parse_segment(self.data)
        self.assertEqual(len(elems), 32)
        self.assertEqual(elems[0], {'id': 2269111106662865152, 'progress': 7715, 'mode': 1, 'fontsize': 25, 'color': 16777215,
                                    'midHash': '81da9c94', 'content': '真快啊，又一年了', 'ctime': 1797590322, 'weight': 11,
                                    'idStr': '2269111106662865152'})
        self.assertEqual({e['mode'] for e in elems}, {1, 4, 5})

    def test_decoder_edges(self):
        # 负数 varint（10 字节补码）、fixed32/fixed64 跳过、外层未知字段忽略；数据截断时报错，不会死循环
        elem = b'\x10' + b'\xff' * 9 + b'\x01' + b'\x3a\x02hi' + b'\x45\x00\x00\x00\x00' + b'\x49' + b'\x00' * 8
        data = b'\x0a' + bytes([len(elem)]) + elem + b'\x10\x01' + b'\x22\x00'
        self.assertEqual(self.seg.parse_segment(data), [{'progress': -1, 'content': 'hi'}])
        for bad in (b'\x0a\x05ab', b'\x08\xff', b'\x0b', b'\x0d\x01', b'\x09\x00\x00'):   # 定长字段不完整也要报错
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                self.seg.parse_segment(bad)

    def test_xml_round_trip(self):
        from app import danmaku
        elems = self.seg.parse_segment(self.data) + [{'id': 9, 'progress': 1000, 'mode': 1, 'fontsize': 25, 'color': 0xFF0000,
                                                      'content': 'a<b & "c"\x01', 'midHash': 'x'}]
        data, count = self.seg.to_xml(elems + elems[:3], self.CID)    # 重复的段只留一份
        self.assertEqual(count, 33)
        items = danmaku.parse_xml(data)
        self.assertEqual(len(items), 33)
        self.assertIn((1.0, 1, 25, 0xFF0000, 'a<b & "c"'), items)
        self.assertIn((7.715, 1, 25, 16777215, '真快啊，又一年了'), items)
        self.assertEqual([t for t, *_ in items], sorted(t for t, *_ in items))
        p = re.search(rb'<d p="([^"]*)">\xe7\x9c\x9f', data).group(1).decode().split(',')
        self.assertEqual(p, ['7.71500', '1', '25', '16777215', '1797590322', '0', '81da9c94', '2269111106662865152', '11'])
        self.assertTrue(danmaku.layout(data, 1920, 1080, 75)['items'])

    def test_fetch_and_merge(self):
        ydl, asked = self.ydl()
        fetched = self.seg.fetch(ydl, self.INFO)
        self.assertEqual([r.url.rsplit('=', 1)[1] for r in asked], ['1', '2'])        # 400 秒 = 2 段
        self.assertIn(f'oid={self.CID}', asked[0].url)
        self.assertEqual(asked[0].headers['Referer'], self.INFO['webpage_url'])
        path = os.path.join(self.folder, 'a.xml')
        with open(path, 'w', encoding='utf-8') as f:
            f.write(self.LEGACY)
        self.assertEqual(self.seg.write(path, fetched), 33)
        from app import danmaku
        with open(path, 'rb') as f:
            texts = [i[4] for i in danmaku.parse_xml(f.read())]
        self.assertEqual(texts.count('真快啊，又一年了'), 1)
        self.assertIn('只在旧接口', texts)
        self.assertEqual([n for n in os.listdir(self.folder)], ['a.xml'])

    def test_not_bilibili_or_failed(self):
        ydl, asked = self.ydl()
        for info in ({'subtitles': {'danmaku': [{'url': 'http://127.0.0.1/dm.xml'}]}}, {'subtitles': {'danmaku': [1]}}, {}):
            self.assertIsNone(self.seg.fetch(ydl, info))
        self.assertEqual(asked, [])
        logged = []
        ydl, asked = self.ydl(fail=ConnectionError('reset'))
        self.assertIsNone(self.seg.fetch(ydl, self.INFO, lambda *a: logged.append(a)))
        self.assertIn('ConnectionError', logged[0][1])

    def test_merge_keeps_every_legacy_row(self):
        """旧 XML 的写法不限（单引号、多余空白、没有 id）；没有 id 的分段弹幕也各算一条；同一时间保持原顺序"""
        from app import danmaku
        legacy = ("<?xml version='1.0' encoding='UTF-8'?>\n<i>\n  <d p='2.0,1,25,0,0,0,h,11,1'>单引号</d>\n"
                  '  <d  p="1.0,1,25,0,0,0,h,,1" >没有id一</d><d p="1.0,1,25,0,0,0,h,,1">没有id二</d>\n'
                  '  <d p="3.0,1,25,0,0,0,h,12,1">原来的</d></i>').encode()
        self.assertEqual(len(danmaku.parse_xml(legacy)), 4)
        seg = [{'progress': 1000, 'content': '分段无id一'}, {'progress': 1000, 'content': '分段无id二'},
               {'idStr': '12', 'progress': 3000, 'content': '分段同id'}]
        data, count = self.seg.to_xml(seg, self.CID, legacy)
        self.assertEqual(count, 6)
        self.assertEqual([i[4] for i in danmaku.parse_xml(data)],
                         ['没有id一', '没有id二', '分段无id一', '分段无id二', '单引号', '分段同id'])

    def test_write_failure_keeps_original(self):
        path = os.path.join(self.folder, 'a.xml')
        fetched = (self.CID, self.seg.parse_segment(self.data))
        for original, patch in ((self.LEGACY, mock.patch.object(self.seg.os, 'replace', side_effect=OSError('disk full'))),
                                ('<i><d p="1,1,25,0,0,0,h,1,1">坏的', contextlib.nullcontext())):
            with self.subTest(original=original[:10]):
                with open(path, 'w', encoding='utf-8') as f:
                    f.write(original)
                logged = []
                with patch:
                    self.assertEqual(self.seg.write(path, fetched, lambda *a: logged.append(a)), 0)
                with open(path, encoding='utf-8') as f:
                    self.assertEqual(f.read(), original)
                self.assertIn('保留旧接口', logged[0][1])
                self.assertEqual(os.listdir(self.folder), ['a.xml'])

    def test_logs_hide_secrets(self):
        """异常文字里的 Cookie、签名网址不能进日志：两种日志都只记类型和状态码"""
        secret = 'SECRET-SESSDATA-123'
        err = OSError(f'Cookie: SESSDATA={secret} https://api.bilibili.com/x?w_rid={secret}')
        err.status = 412
        logged = []
        self.assertIsNone(self.seg.fetch(self.ydl(fail=err)[0], self.INFO, lambda *a: logged.append(a)))
        with self.assertLogs('app.danmaku_seg', 'WARNING') as cm:
            self.assertIsNone(self.seg.fetch(self.ydl(fail=err)[0], self.INFO))
            with mock.patch.object(self.seg.os, 'replace', side_effect=OSError(secret)):
                self.seg.write(os.path.join(self.folder, 'b.xml'), (self.CID, self.seg.parse_segment(self.data)))
        text = repr(logged) + repr(cm.output)
        self.assertNotIn(secret, text)
        self.assertIn('OSError HTTP 412', text)

    def run_manager(self, ydl, base):
        from app import config
        from app.task_files import TaskFiles
        s = config.Settings(save_danmaku=True, burn_danmaku=False, save_subs=False)
        logs = []
        dl = core.DownloadManager(lambda: s, lambda t: None, lambda *a: None)
        dl.log = lambda level, msg: logs.append(msg)
        task = types.SimpleNamespace(id=1, video=types.SimpleNamespace(info=self.INFO), filepath=base + '.mp4', section=None,
                                     files=TaskFiles(self.folder), save_subs=False, save_danmaku=True, danmaku_xml='', extras=[],
                                     attachments={}, recovery={}, stage='', status='', _stop=None,
                                     option=types.SimpleNamespace(kind='video', format='80', streams=[('80', '')]))
        with mock.patch.object(core, 'new_ydl', lambda opts: ydl), mock.patch.object(core, 'fix_hls_subs', lambda y, i, *a: i):
            core.DownloadManager._download_extras(dl, task, None)
        with open(task.danmaku_xml, 'rb') as f:
            return len(re.findall(rb'<d p=', f.read())), logs

    def test_desktop_and_phone(self):
        """电脑版存的「弹幕数据」XML 和手机版 danmaku_prepare 的 XML 都是合并后的全部弹幕；分段接口失败就用旧 XML"""
        base = os.path.join(self.folder, 'v')
        self.assertEqual(self.run_manager(self.ydl(base=base)[0], base)[0], 33)
        base = os.path.join(self.folder, 'w')
        count, logs = self.run_manager(self.ydl(fail=TimeoutError('timed out'), base=base)[0], base)
        self.assertEqual(count, 2)
        self.assertTrue(any('改用旧接口' in m and 'TimeoutError' in m for m in logs))
        base = os.path.join(self.folder, 'x')       # 旧 XML 没下到：只用分段接口的
        self.assertEqual(self.run_manager(self.ydl(legacy=False, base=base)[0], base)[0], 32)
        base = os.path.join(self.folder, 'y')       # 合并失败：旧 XML 照样转成 ASS
        with mock.patch.object(self.seg, 'to_xml', side_effect=OSError('disk full')):
            self.assertEqual(self.run_manager(self.ydl(base=base)[0], base)[0], 2)
        self.assertTrue(os.path.exists(base + '.danmaku.ass'))

        sys.path.insert(0, BRIDGE)
        import android_bridge as b
        option = core.QualityOption('1080p', '1080p', '80', 'video', res=1080, streams=[('80', 0)])
        for fail, legacy, want in ((None, True, 33), (OSError('x'), True, 2), (None, False, 32)):
            with self.subTest(fail=fail, legacy=legacy):
                folder = tempfile.mkdtemp(dir=_TMP)
                ydl, _ = self.ydl(fail=fail, legacy=legacy, base=os.path.join(folder, 'dm'))
                with mock.patch.object(b, '_core', core), mock.patch.dict(b._infos, {'dm': (self.INFO, [option])}), \
                        mock.patch.object(core, 'new_ydl', lambda opts: ydl):
                    r = json.loads(b.danmaku_prepare('dm', 0, folder))
                with open(r['xml'], 'rb') as f:
                    self.assertEqual(len(re.findall(rb'<d p=', f.read())), want)

        # 分段接口用完了附件的等待时间：退回旧 XML 照样排版；用户停止才报「已停止」
        import bridge_extras
        from app import fastdl
        clock = [0.0]
        for cancel, want in ((False, 2), (True, None)):
            with self.subTest(cancel=cancel):
                folder = tempfile.mkdtemp(dir=_TMP)

                def expire():
                    clock[0] += 1000
                    flags['cancel'] = cancel
                    raise fastdl.Cancelled()        # 和真实的 urlopen 一样：到时间就停
                flags = {'cancel': False}
                cb = types.SimpleNamespace(is_cancelled=lambda: flags['cancel'], on_progress=lambda *a: None)
                ydl, _ = self.ydl(base=os.path.join(folder, 'dm'), on_url=expire)
                with mock.patch.object(b, '_core', core), mock.patch.dict(b._infos, {'dm': (self.INFO, [option])}), \
                        mock.patch.object(core, 'new_ydl', lambda opts: ydl), \
                        mock.patch.object(bridge_extras.time, 'monotonic', lambda: clock[0]):
                    r = json.loads(b.danmaku_prepare('dm', 0, folder, callback=cb))
                if want is None:
                    self.assertEqual(r.get('error'), '弹幕下载已停止')
                else:
                    self.assertEqual(r.get('count'), want, r)


@needs('PySide6')
class DanmakuHintTest(unittest.TestCase):
    """B站 默认下成弹幕版、不留原视频：要写明会下成什么、在哪改（#32：有人以为只能下弹幕版）"""
    @classmethod
    def setUpClass(cls):
        os.environ.setdefault('QT_QPA_PLATFORM', 'offscreen')
        from PySide6.QtWidgets import QApplication
        cls.app = QApplication.instance() or QApplication([])

    def setUp(self):
        from app.config import Settings
        self.s = Settings()
        self.changed = []
        self.win = types.SimpleNamespace(settings=self.s, setting_changed=self.changed.append, notify=lambda *_: None,
                                         _on_task_updated=lambda _t: None)

    @staticmethod
    def task(**k):
        return types.SimpleNamespace(**{'hint': '', 'extras': [], 'filepath': 'a.mp4', 'burned_path': '', 'subs_embedded': False, **k})

    def test_tag(self):
        from app import gui
        info, video = {'subtitles': {'danmaku': [1]}}, types.SimpleNamespace(kind='video')
        for keep, burn, save, text, tip in ((False, True, True, '弹幕版', '不另外留原视频'), (True, True, True, '弹幕版', '原视频也会留下'),
                                            (True, False, True, '弹幕', '.danmaku.ass'), (True, True, False, '有弹幕', '没有弹幕的原视频')):
            with self.subTest(keep=keep, burn=burn, save=save):
                self.s.keep_original, self.s.burn_danmaku, self.s.save_danmaku = keep, burn, save
                self.assertEqual(gui.danmaku_tag(self.s)[0], text)
                self.assertIn(tip, gui.danmaku_tag(self.s)[1])
                self.assertEqual(gui.will_burn(self.s, info, video), text == '弹幕版')
        self.s.save_danmaku = True
        self.assertFalse(gui.will_burn(self.s, {'subtitles': {}}, video))
        self.assertFalse(gui.will_burn(self.s, info, types.SimpleNamespace(kind='audio')))

    def test_off_by_default_for_new_users_only(self):
        """新安装的默认下没有弹幕的原视频；老用户（设置存过）不变，不能升级以后突然换了一种"""
        from app import config
        path = config.CONFIG_PATH
        config.CONFIG_PATH = os.path.join(tempfile.mkdtemp(dir=_TMP), 'settings.json')
        self.addCleanup(setattr, config, 'CONFIG_PATH', path)
        self.assertFalse(config.Settings.load().save_danmaku)
        for old in (True, False):
            with open(config.CONFIG_PATH, 'w', encoding='utf-8') as f:
                json.dump({'save_danmaku': old}, f)
            self.assertIs(config.Settings.load().save_danmaku, old)

    def test_said_once(self):
        from app import gui
        burned = dict(extras=['zh-Hans', 'danmaku', 'burned'], filepath='a [弹幕版].mp4', burned_path='a [弹幕版].mp4')
        said = []
        for k in (dict(extras=['歌词']), dict(extras=['danmaku', 'burned'], burned_path='a [弹幕版].mp4'), burned, burned, burned):
            t = self.task(**k)
            gui.MainWindow._first_time_hint(self.win, t)
            said.append(t.hint)
        self.assertEqual(said, ['', '', 'burned', 'subs', ''])      # 原视频也留着的不用说；一次只说一件
        self.assertEqual(self.changed, ['burn_hint_shown', 'sub_hint_shown'])

    def test_buttons(self):
        import shiboken6

        from app import gui
        for i, key, value in ((0, 'save_danmaku', False), (1, 'keep_original', True), (2, '', None)):
            with self.subTest(button=i):
                self.changed.clear()
                t = self.task(hint='burned')
                hint = gui.TaskHint(self.win, t)
                self.addCleanup(shiboken6.delete, hint)
                hint.buttons[i].click()
                self.assertEqual(t.hint, '')
                self.assertEqual(self.changed, [key] if key else [])
                if key:
                    self.assertIs(getattr(self.s, key), value)


@needs('PySide6')
class MotionPhotoTest(unittest.TestCase):
    """照片 + 视频合成动态照片：照片还能正常打开，视频一个字节不差地接在后面，各家相册的标记都在"""
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.dir, True)
        self.jpg, self.mp4 = os.path.join(self.dir, 'a.jpg'), os.path.join(self.dir, 'a.mp4')
        from PySide6.QtGui import QImage
        img = QImage(64, 48, QImage.Format_RGB32)
        img.fill(0xff3366cc)
        self.assertTrue(img.save(self.jpg, 'JPG'))
        self.video = b'\0\0\0\x18ftypmp42\0\0\0\0mp42isom' + os.urandom(3000)
        with open(self.mp4, 'wb') as f:
            f.write(self.video)

    @staticmethod
    def read(path):
        with open(path, 'rb') as f:
            return f.read()

    def test_join(self):
        from PySide6.QtGui import QImage

        from app import motion_photo
        dest = os.path.join(self.dir, 'a' + motion_photo.SUFFIX)
        motion_photo.join(self.jpg, self.mp4, dest)
        data = self.read(dest)
        self.assertTrue(data.endswith(self.video))
        photo = data[:-len(self.video)]
        self.assertTrue(photo.endswith(b'\xff\xd9'))
        img = QImage(dest)
        self.assertEqual((img.width(), img.height()), (64, 48))
        self.assertEqual(img.pixel(20, 20), QImage(self.jpg).pixel(20, 20))
        self.assertIn(f'Item:Semantic="MotionPhoto" Item:Length="{len(self.video)}"'.encode(), photo)
        for mark in (b'MicroVideo', b'OpCamera', b'Oplus', b'MPF\0'):       # 别家的标记不能混着写：一加的相册看到小米的就不认了
            self.assertNotIn(mark, photo)
        # 再合一次（原图已经带着这些标记）：不会越叠越多，旋转方向照旧
        turned = os.path.join(self.dir, 'turned.jpg')
        with open(turned, 'wb') as f:
            f.write(b'\xff\xd8' + motion_photo._segment(0xe1, motion_photo._exif(6, 'oplus')) + motion_photo._segment(0xe2, motion_photo._mpf(1))
                    + motion_photo._segment(0xe2, b'ICC_PROFILE\0abc') + self.read(self.jpg)[2:])
        for style in ('google', 'oplus', 'xiaomi', 'huawei'):
            with self.subTest(style=style):
                motion_photo.join(turned, self.mp4, dest, style=style)
                segs, _ = motion_photo._segments(self.read(dest))
                self.assertEqual(motion_photo._orientation(next(b for _, b in segs if b.startswith(b'Exif'))), 6)
                self.assertEqual(sum(b.startswith(b'Exif') for _, b in segs), 1)
                self.assertEqual(sum(b.startswith(b'MPF') for _, b in segs), style == 'oplus')
                self.assertTrue(any(b.startswith(b'ICC_PROFILE') for _, b in segs))

    def test_photo_is_webp(self):
        """网站给的照片是 WebP（或者 JPEG 的地址没连上、用了备用的 WebP）：先转成 JPEG 再合成；转不了才分开存两个文件"""
        sys.path.insert(0, BRIDGE)
        import android_bridge as b
        jobs = [(1, [], {}, 'jpg', False), (1, [], {}, 'mp4', True), (2, [], {}, 'jpg', False)]
        names = ('x_01.webp', 'x_01.mp4', 'x_02.webp')

        def files():
            out = [os.path.join(self.dir, n) for n in names]
            for p, body in zip(out, (b'RIFF\0\0\0\0WEBPVP8 ', self.video, b'RIFF\0\0\0\0WEBPVP8 ')):
                with open(p, 'wb') as f:
                    f.write(body)
            return out

        def convert(path):
            shutil.copy(self.jpg, path + '.jpg')
            return path + '.jpg'
        with mock.patch.object(b, '_as_jpeg', convert):
            got = b._join_motion(jobs, files())
        self.assertEqual([os.path.basename(p) for p in got], ['x_01.MP.jpg', 'x_02.webp'])       # 第 2 张没有实况视频，原样留着
        self.assertTrue(self.read(got[0]).endswith(self.video))
        self.assertEqual(sorted(os.listdir(self.dir)), ['a.jpg', 'a.mp4', 'x_01.MP.jpg', 'x_02.webp'])   # 中间文件没有留下来
        os.remove(got[0])
        with contextlib.redirect_stdout(io.StringIO()):
            got = b._join_motion(jobs, files())             # 电脑上没有系统的解码：和转不了时一样
        self.assertEqual([os.path.basename(p) for p in got], list(names))
        self.assertEqual(sorted(os.listdir(self.dir)), sorted(['a.jpg', 'a.mp4', *names]))

    def mp4_with_moov(self, moov_first=True, turn=False):
        """有目录的 MP4（只有用得到的几个盒子）：返回 (内容, 画面数据)"""
        import struct

        def box(name, *parts):
            body = b''.join(parts)
            return struct.pack('>I4s', len(body) + 8, name) + body
        frames = os.urandom(500)

        def moov(at):
            matrix = (0, 65536, 0, -65536, 0, 0, 0, 0, 1 << 30) if turn else (65536, 0, 0, 0, 65536, 0, 0, 0, 1 << 30)
            tkhd = box(b'tkhd', bytes(40), struct.pack('>9i', *matrix), struct.pack('>II', 1080 << 16, 1920 << 16))
            stco = box(b'stco', bytes(4), struct.pack('>III', 2, at, at + 200))
            return box(b'moov', box(b'trak', tkhd, box(b'mdia', box(b'minf', box(b'stbl', stco)))))
        ftyp = box(b'ftyp', b'mp42\0\0\0\0mp42isom')
        n = len(moov(0)) if moov_first else 0
        data = ftyp + (moov(len(ftyp) + n + 8) if moov_first else b'') + box(b'mdat', frames)
        return data if moov_first else data + moov(len(ftyp) + 8), frames

    def test_oneplus(self):
        """一加 / OPPO：真机（ColorOS 17）确认能动的写法。视频的目录里加了 lpex，画面的位置要跟着改"""
        import struct

        from app import motion_photo
        dest = os.path.join(self.dir, 'op' + motion_photo.SUFFIX)
        for first in (True, False):
            for turn in (False, True):
                with self.subTest(moov_first=first, turn=turn):
                    video, frames = self.mp4_with_moov(first, turn)
                    with open(self.mp4, 'wb') as f:
                        f.write(video)
                    motion_photo.join(self.jpg, self.mp4, dest, style='oplus')
                    data = self.read(dest)
                    at = data.index(b'ftypmp42') - 4
                    photo, got = data[:at], data[at:]
                    self.assertTrue(photo.endswith(b'\xff\xd9'))
                    for mark in (f'Item:Semantic="MotionPhoto" Item:Length="{len(got)}"', f'OpCamera:VideoLength="{len(got)}"',
                                 'OpCamera:MotionPhotoOwner="oplus"', 'OpCamera:OLivePhotoVersion="2"',
                                 'OpCamera:MotionPhotoFeatureFlag="1"', 'Oplus_8388608'):
                        self.assertIn(mark.encode(), photo)
                    self.assertNotIn(b'MicroVideo', photo)
                    mpf = next(b for _, b in motion_photo._segments(photo)[0] if b.startswith(b'MPF'))
                    self.assertEqual(struct.unpack('>I', mpf[-12:-8])[0], len(photo))
                    names = [b[0] for b in motion_photo._boxes(got, 0, len(got))]
                    self.assertEqual(names, [b'ftyp', b'moov', b'mdat'] if first else [b'ftyp', b'mdat', b'moov'])
                    moov = next(b for b in motion_photo._boxes(got, 0, len(got)) if b[0] == b'moov')
                    self.assertEqual([b[0] for b in motion_photo._boxes(got, moov[2], moov[3])], [b'trak', b'lpex'])
                    self.assertIn(b'"videoOrientation":%d,"videoSize":[1080,1920]' % (90 if turn else 0), got)
                    p = got.index(b'stco') + 12
                    a, b = struct.unpack('>II', got[p:p + 8])
                    self.assertEqual((got[a:a + 200], got[b:b + 300]), (frames[:200], frames[200:]))
        # 结构看不懂的视频：只按谷歌规范写（一加的相册也认），视频原样
        with open(self.mp4, 'wb') as f:
            f.write(self.video)
        motion_photo.join(self.jpg, self.mp4, dest, style='oplus')
        data = self.read(dest)
        self.assertTrue(data.endswith(self.video))
        self.assertNotIn(b'OpCamera', data)
        self.assertIn(b'Oplus_8388608', data)

    def test_other_brands(self):
        from app import motion_photo
        dest = os.path.join(self.dir, 'x' + motion_photo.SUFFIX)
        self.assertEqual([motion_photo.style_for(b) for b in ('OnePlus', 'OPPO', 'realme', 'Xiaomi', 'HONOR', 'HUAWEI', 'vivo', 'Google', '', None)],
                         ['oplus'] * 3 + ['xiaomi', 'huawei', 'huawei'] + ['google'] * 4)
        motion_photo.join(self.jpg, self.mp4, dest, style='xiaomi')
        data = self.read(dest)
        self.assertTrue(data.endswith(self.video))
        self.assertIn(f'GCamera:MicroVideoOffset="{len(self.video)}"'.encode(), data)
        motion_photo.join(self.jpg, self.mp4, dest, style='huawei')
        data = self.read(dest)
        n = len(self.video)
        self.assertEqual(data[-60:], b'v3_f0'.ljust(20) + b'0:0'.ljust(20) + f'LIVE_{n + 20}'.encode().ljust(20))
        self.assertEqual(data[-60 - n:-60], self.video)
        self.assertIn(f'Item:Semantic="MotionPhoto" Item:Length="{n + 60}"'.encode(), data)

    def test_refuse(self):
        from app import motion_photo
        with self.assertRaises(ValueError):
            motion_photo.join(self.mp4, self.mp4, os.path.join(self.dir, 'x.jpg'))
        with self.assertRaises(ValueError):
            motion_photo.join(self.jpg, self.jpg, os.path.join(self.dir, 'x.jpg'))


class GalleryPickTest(unittest.TestCase):
    """图文帖只下勾选的几张（1-5）：序号不变、单独一张也放进文件夹"""

    def _info(self, n, live=()):
        imgs = [{'url': f'https://img.example.com/{i}.jpg', 'ext': 'jpg', 'thumb': f'https://img.example.com/{i}_s.webp',
                 **({'live': {'url': f'https://v.example.com/{i}.mp4', 'ext': 'mp4'}} if i in live else {})}
                for i in range(1, n + 1)]
        return {'id': 'g1', 'title': '图文标题', 'vd_gallery': imgs, 'extractor_key': 'Test', 'webpage_url': 'https://e/g1'}

    def test_files_follow_pick(self):
        info = self._info(12, live=(3,))
        self.assertEqual([j[0] for j in core.gallery_files(info, True, (2, 3, 11))], [2, 3, 3, 11])
        self.assertEqual([j[0] for j in core.gallery_files(info, False, (2, 3, 11))], [2, 3, 11])
        self.assertEqual(len(core.gallery_files(info, True)), 13)
        items = core.gallery_items(info)
        self.assertEqual(items[2]['i'], 3)
        self.assertTrue(items[2]['live'])
        self.assertEqual(items[0]['thumb'], 'https://img.example.com/1_s.webp')

    def test_label_follows_pick(self):
        """选了 2 张，清晰度框就不能还写「全部 12 张图片」"""
        info = self._info(12, live=(3, 4))
        live, only = (o.label for o in core.gallery_options(info)[:2])
        self.assertEqual(live, '全部 12 张图片 + 2 段实况视频 · JPG')
        self.assertEqual(core.picked_label(live, info, None), live)
        self.assertEqual(core.picked_label(live, info, (2, 3)), '所选 2 张图片 + 1 段实况视频 · JPG')
        self.assertEqual(core.picked_label(live, info, (1, 2)), '所选 2 张图片（都没有实况视频） · JPG')
        self.assertEqual(core.picked_label(only, info, (2, 3)), '所选 2 张图片（不要实况视频） · JPG')

    @needs('yt_dlp')
    def test_paths_keep_numbers_and_folder(self):
        info = self._info(12)
        with core.new_ydl({'quiet': True}) as ydl:
            tmpl = os.path.join(_TMP, '%(title)s [%(id)s].%(ext)s')
            jobs = core.gallery_files(info, True, (7,))
            paths, target = core.gallery_paths(ydl, info, info['title'], tmpl, jobs)
            self.assertEqual(os.path.basename(paths[0]), '图文标题_07.jpg')       # 只选一张也放进文件夹、保留序号
            self.assertTrue(os.path.isdir(target) or target.endswith('[g1]'))
            one = self._info(1)
            paths, target = core.gallery_paths(ydl, one, one['title'], tmpl, core.gallery_files(one, True))
            self.assertEqual(paths, [target])                                   # 帖子本来只有一张：一个文件
            self.assertTrue(paths[0].endswith('.jpg'))
