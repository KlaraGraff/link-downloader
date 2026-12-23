"""Half an emoji in a title must not block saving, the history or the file name."""
import json
import os
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import patch

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation

install_test_isolation()
from app import bili_lists, collection, config, core, history, task_store
from app.core.parser import Parser
from app.fsutil import clean_text

assert_runtime_isolated()

BROKEN = '猫\ud83d 视频 😀'


class BrokenTextTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = temp.name

    def task(self, title):
        info = {'id': 'v', 'title': title, 'webpage_url': 'https://example.invalid/v'}
        option = core.QualityOption('HD', 'HD', 'v', 'video', streams=[('v', 1)])
        task = core.DownloadTask(core.ParsedVideo(url=info['webpage_url'], info=info, title=title, platform='', duration=1,
                                                  uploader='', options=[option]), option, self.folder)
        task.status = core.PAUSED
        return task

    def test_clean_text(self):
        self.assertEqual(clean_text(BROKEN), '猫 视频 😀')
        self.assertEqual(clean_text('\ud83d\ude00\udc00'), '😀')
        same = {'a': ['x', ('y', 1, None)], 2: True}
        self.assertEqual(clean_text(same), same)
        self.assertEqual(clean_text({'k\ud83d': [BROKEN]}), {'k': ['猫 视频 😀']})

    def test_parsed_video_can_name_a_file(self):
        info = {'id': 'v', 'title': BROKEN, 'uploader': 'u\ude00', 'webpage_url': 'https://example.invalid/v',
                'formats': [{'format_id': 'v', 'url': 'https://example.invalid/v.mp4', 'ext': 'mp4', 'height': 720}]}
        video = Parser._make(info['webpage_url'], info, config.Settings())
        self.assertEqual((video.title, video.uploader, video.info['title']), ('猫 视频 😀', 'u', '猫 视频 😀'))
        with open(os.path.join(self.folder, video.title), 'x'):
            pass

    def test_lists(self):
        entry = {'_type': 'url', 'url': 'https://www.douyin.com/video/7', 'id': '7', 'title': BROKEN, 'episode_number': 1}
        info = {'_type': 'playlist', 'vd_kind': '短剧', 'title': BROKEN, 'uploader': 'u\ude00', 'entries': [entry]}
        lists = []
        with patch.object(core, 'extract', return_value=info):
            Parser(config.Settings, lambda *_: None)._run('https://example.invalid/list', None, lambda *a: self.fail(a),
                                                          lambda url, col: lists.append(col))
        self.assertEqual((lists[0]['title'], lists[0]['uploader']), ('猫 视频 😀', 'u'))
        video = {'id': '7', 'title': '新的'}
        self.assertTrue(collection.apply_playlet(video, lists[0]['entries'][0]['playlet']))
        self.assertEqual(video['title'], '第01集 猫 视频 😀')
        reply = SimpleNamespace(status_code=200, json=lambda: {'code': 0, 'data': {'title': BROKEN}})
        session = SimpleNamespace(get=lambda *a, **k: reply)
        self.assertEqual(bili_lists._get(session, '/x', {}), {'title': '猫 视频 😀'})

    def test_whole_list_is_saved(self):
        self.enterContext(patch.object(task_store, 'PATH', os.path.join(self.folder, 'tasks.json')))
        titles = ['好的', BROKEN, *map(str, range(200))]
        self.assertEqual(task_store.save([self.task(t) for t in titles]), len(titles))
        self.assertEqual([t.video.title for t in task_store.load()], titles)
        with open(task_store.PATH, encoding='utf-8') as f:
            json.load(f)

    def test_failed_history_write_keeps_old_record(self):
        path = os.path.join(self.folder, 'history.db')
        store = history.History(path)
        self.addCleanup(lambda: store.conn.close())
        add = lambda key, title: store.add_record(key, title, '网页', '', 'u', 'HD', '/x', 1)
        add('same', '旧的')
        with self.assertRaises(UnicodeEncodeError):
            add('same', BROKEN)
        with self.assertRaises(UnicodeEncodeError):
            store.add_parse('video', 'k', BROKEN, '', '', 'u')
        self.assertFalse(store.conn.in_transaction)
        add('other', '别的')
        store.conn.close()
        store = history.History(path)
        self.assertEqual({r['title'] for r in store.recent()}, {'旧的', '别的'})


if __name__ == '__main__':
    unittest.main()
