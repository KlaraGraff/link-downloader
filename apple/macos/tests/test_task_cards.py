"""Headless download events. No QApplication, network or native notifications."""
import os
import unittest
from threading import Thread
from types import SimpleNamespace as NS
from unittest.mock import Mock, patch

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation

install_test_isolation()
from app import config, core, task_events, task_store
from app.task_cards import TaskCards, defer_hidden

assert_runtime_isolated()


class TaskCardsTest(unittest.TestCase):
    def setUp(self):
        self.layout = []
        # This host represents a running window after startup registration.
        self.h = h = NS(page='history', fresh=False, task_views={}, task_lines={}, task_row={}, rows={}, pan_views={},
                        isVisible=Mock(return_value=True), isMinimized=Mock(return_value=False),
                        task_list=NS(insertWidget=self.layout.insert), tasks_empty=Mock(), task_scroll=Mock(),
                        _tasks_registered=True, _stale_views=set(), _prev_status={}, _dropping=set(), _tasks_save_timer=Mock(),
                        _check_all_done=Mock(), _first_time_hint=Mock(), _tray_message=Mock(),
                        isActiveWindow=lambda: False, settings=config.Settings(notify_done=True), _batch_done=0, _follow=Mock(),
                        history=Mock(), _bg=lambda work, *_: work(), _download_recorded=Mock())
        h._on_status_changed = lambda task, prev: task_events.on_status_changed(h, task, prev, 'warning')
        h.manager = core.DownloadManager(config.Settings, lambda t: task_events.update(h, t), None)
        self.factory = Mock(side_effect=lambda _, task, compact, **kw: Mock(task=task, compact=compact, **kw))
        self.cards = h._task_cards = TaskCards(h, self.factory, lambda v: True, defer=True)

    def task(self):
        url = 'https://example.invalid/clip.mp4'
        info = dict(id='1', title='clip', webpage_url=url, extractor_key='Generic', duration=10,
                    formats=[dict(format_id='v', ext='mp4', height=720, vcodec='avc1', acodec='none', url=url)])
        video = core.Parser._make(url, info, config.Settings())
        t = core.DownloadTask(video, video.options[0], config.DATA)
        t.status = core.PAUSED
        return t

    def test_default_deferred_on_mac_only_and_explicit_opt_out(self):
        with patch.dict(os.environ):
            os.environ.pop('LD_DEFER_TASK_CARDS', None)
            self.assertTrue(defer_hidden(True))
            self.assertFalse(defer_hidden(False))
            os.environ['LD_DEFER_TASK_CARDS'] = '1'
            self.assertTrue(defer_hidden(True))
            self.assertFalse(defer_hidden(False))
            os.environ['LD_DEFER_TASK_CARDS'] = 'yes'
            self.assertTrue(defer_hidden(True))
            self.assertFalse(defer_hidden(False))
            os.environ['LD_DEFER_TASK_CARDS'] = '0'
            self.assertFalse(defer_hidden(True))
            self.assertFalse(defer_hidden(False))

    def test_eager_opt_out_mounts_hidden_views(self):
        with patch.dict(os.environ, LD_DEFER_TASK_CARDS='0'):
            self.cards.defer = defer_hidden(True)
        h, t = self.h, self.task()
        h.task_row[t.id] = 1
        h.rows[1] = NS(card=Mock())
        h.manager.restore(t)
        self.assertIs(h.task_views[t.id].task, t)
        self.assertTrue(h.task_lines[t.id].compact)
        h.page = 'tasks'
        self.cards.flush()
        h.task_views[t.id].refresh.assert_called_once()
        h.task_lines[t.id].refresh.assert_not_called()
        task_events.remove(h, t)
        self.assertFalse(h._stale_views)
        self.assertFalse(h.task_lines or h.task_views)
        h.tasks_empty.setVisible.assert_called_once_with(True)

    def test_worker_progress_success_and_exception_without_views(self):
        h = self.h
        done, failed = self.task(), self.task()
        progress = []

        def download(t):
            t.progress = 0.6
            h.manager.on_update(t)
            progress.append((h._prev_status[t.id], t.progress, self.factory.call_count))
            if t is failed:
                raise RuntimeError('fixture failure')
            h.manager._transition(t, core.DONE, filepath='finished.mp4', progress=1)

        h.manager._download = download
        threads = []

        def worker(**kwargs):
            threads.append(Thread(**kwargs))
            return threads[-1]

        with patch('app.core.manager.threading.Thread', worker), self.assertLogs(core._task_log, 'ERROR'):
            for task in (done, failed):
                task.status = core.QUEUED
                h.manager.add(task)
                threads[-1].join(timeout=5)
                self.assertFalse(threads[-1].is_alive())
                h.manager.on_update(task)
        self.assertEqual(progress, [(core.RUNNING, 0.6, 0)] * 2)
        self.assertEqual((done.status, failed.status), (core.DONE, core.FAILED))
        self.assertIn('fixture failure', failed.error_raw)
        self.factory.assert_not_called()
        self.assertEqual(h._tasks_save_timer.start.call_count, 6)
        self.assertEqual(h._check_all_done.call_count, 2)
        h.history.add.assert_called_once_with(done)
        h._first_time_hint.assert_called_once_with(done)
        self.assertEqual(h._batch_done, 1)
        self.assertEqual([c.args[0] for c in h._tray_message.call_args_list], ['下载完成', '下载失败'])
        self.assertIn(failed.error, h._tray_message.call_args.args[1])
        self.assertEqual(task_store.save(h.manager.tasks), 1)
        saved, = task_store.load()
        self.assertEqual((saved.status, saved.error), (core.FAILED, failed.error))

    def test_remove_reuse_and_delayed_signal(self):
        h, old, new = self.h, self.task(), self.task()
        new.id = old.id
        h.manager.restore(old)
        task_events.remove(h, old)
        h.manager.restore(new)
        old.status = core.FAILED
        h.manager.on_update(old)
        h._tray_message.assert_not_called()
        h.page = 'tasks'
        self.cards.flush()
        self.assertEqual(len(self.layout), 1)
        self.assertIs(self.layout[0].task, new)
        self.assertEqual(h._prev_status[new.id], core.PAUSED)

    def test_hidden_lines_and_minimized_window(self):
        h, t = self.h, self.task()
        h.page = 'parse'
        h.isMinimized.return_value = True
        h.task_row[t.id] = 1
        h.rows[1] = NS(card=Mock())
        h.manager.restore(t)
        self.cards.flush()
        self.factory.assert_not_called()
        h.isMinimized.return_value = False
        h.fresh = True
        self.cards.flush()
        self.factory.assert_not_called()
        h.fresh = False
        self.cards.flush()
        self.assertTrue(h.task_lines[t.id].compact)
        self.assertFalse(h.task_views)
        h.page = 'tasks'
        self.cards.flush()
        self.assertEqual(self.factory.call_count, 2)
        self.assertIs(h.task_views[t.id].task, t)

    def test_eager_update_order(self):
        h, t = self.h, self.task()
        self.cards.defer = False
        h.page = 'parse'
        h.task_row[t.id] = 1
        h.rows[1] = NS(card=Mock())
        events = []
        h.task_list.insertWidget = lambda *_: events.append('insert')
        h.tasks_empty.hide.side_effect = lambda: events.append(('hide', t.id in h.task_views))
        h.rows[1].card.tasks.insertWidget.side_effect = lambda *_: events.append('compact')
        h._tasks_save_timer.start.side_effect = lambda: events.append(('save', t.id in h.task_lines))
        line = Mock()
        line.refresh.side_effect = lambda: events.append('refresh')
        self.factory.side_effect = [Mock(), line]
        h.manager.restore(t)
        self.assertEqual(events, ['insert', ('hide', True), 'compact', ('save', True), 'refresh'])

    def test_deferred_tag_keeps_initial_settings(self):
        h, t = self.h, self.task()
        h.page = 'parse'
        h.settings.save_subs = t.save_subs = True
        h.task_row[t.id] = 1
        h.rows[1] = NS(card=Mock())
        h.manager.restore(t)
        h.settings.save_subs = False
        h.page = 'tasks'
        self.cards.flush()
        self.assertTrue(h.task_views[t.id].tag_settings.save_subs)
        self.assertEqual(h.task_views[t.id].tag_settings, h.task_lines[t.id].tag_settings)
        task_events.remove(h, t)
        self.assertNotIn(t.id, self.cards.tags)

    def test_saved_null_thumbnail_uses_placeholder_or_valid_sibling(self):
        from app.widgets import cover_url

        t = self.task()
        t.video.info['thumbnails'] = [None]
        self.assertEqual(task_store.save([t]), 1)
        restored, = task_store.load()
        self.assertEqual(cover_url(restored.video.info), '')
        url = 'https://example.invalid/cover'
        self.assertEqual(cover_url({'thumbnails': [{'url': url}, None]}), url)

    def test_failed_mount_keeps_siblings_and_new_tasks_in_order(self):
        h = self.h
        a, b, c, d = [self.task() for _ in range(4)]
        b.status = core.FAILED
        for task in (a, b, c):
            h.manager.restore(task)
        h.page = 'tasks'
        self.factory.side_effect = [Mock(task=c), RuntimeError('mount'), Mock(task=a), Mock(task=d), Mock(task=b)]
        with self.assertLogs('app.task_cards', 'WARNING'):
            self.cards.flush()
        h.manager.on_update(a)
        h.manager.restore(d)
        self.assertEqual([v.task for v in self.layout], [d, c, a])
        self.cards.flush()
        self.assertEqual([v.task for v in self.layout], [d, c, b, a])
        h._tray_message.assert_called_once()

    def test_mixed_order_before_show_timer(self):
        h = self.h
        a, b, c = self.task(), self.task(), self.task()
        h.manager.restore(a)
        self.layout.insert(0, 'pan')
        self.cards.pan_added(1)
        h.manager.restore(b)
        self.cards.pan_added(2)
        self.cards.pan_removed(2)
        a.progress = 0.8
        h.manager.on_update(a)
        h.page = 'tasks'
        h.manager.restore(c)
        self.cards.flush()
        self.assertEqual(self.layout, [h.task_views[c.id], h.task_views[b.id], 'pan', h.task_views[a.id]])
        self.assertEqual(h.task_views[a.id].task.progress, 0.8)
        self.assertEqual(self.factory.call_count, 3)
