"""Exercise Downloads offscreen. Set LD_VIEWPORT_10K=1 for the large release probe."""
import os
import tempfile
import unittest
from unittest.mock import Mock, patch

os.environ['QT_QPA_PLATFORM'] = 'offscreen'

from apple.macos.tests import test_task_cards as fixtures


class ViewportTest(unittest.TestCase):
    def setUp(self):
        from PySide6.QtWidgets import QApplication, QVBoxLayout, QWidget
        from app.task_views import TaskView
        from apple.shared.test_isolation import assert_runtime_isolated
        from shiboken6 import isValid
        from app.task_viewport import TaskViewport
        from app.ui_kit import centered, scroll_area

        self.app = QApplication.instance() or QApplication([])
        self.assertEqual(self.app.platformName(), 'offscreen')
        assert_runtime_isolated()
        self.fixture = fixtures.TaskCardsTest()
        self.fixture.setUp()
        h = self.h = self.fixture.h
        h.thumbs = Mock(get=Mock(return_value=None))
        h.cloud = None
        h._task_menu = Mock()
        h._task_primary = Mock()
        h._task_secondary = Mock()
        col = QWidget()
        layout = h.task_list = QVBoxLayout(col)
        layout.setContentsMargins(0, 4, 0, 24)
        layout.setSpacing(10)
        h.tasks_empty = QWidget()
        layout.addWidget(h.tasks_empty)
        layout.addStretch()
        self.area = scroll_area(centered(col))
        self.area.resize(840, 540)
        self.area.show()
        self.area.activateWindow()
        self.addCleanup(self.dispose)
        self.cards = h._task_cards
        self.cards.make_view = TaskView
        self.cards.valid = isValid
        self.vp = self.cards.viewport = TaskViewport(self.cards, self.area)
        self.bar = self.area.verticalScrollBar()
        count = 64
        if self._testMethodName == 'test_release_rows':
            count = 10000 if os.environ.get('LD_VIEWPORT_10K') == '1' else 1000
        from app import task_store
        with tempfile.TemporaryDirectory() as root, patch.object(task_store, 'PATH', os.path.join(root, 'tasks.json')):
            self.assertEqual(task_store.save([self.fixture.task() for _ in range(count)]), count)
            self.tasks = task_store.load()
        self.assertEqual(len(self.tasks), count)
        for i, task in enumerate(self.tasks):
            task.video.title = f'Row {i}'
            h.manager.restore(task)
        self.assertFalse(h.task_views)
        h.page = 'tasks'
        self.cards.flush()
        self.settle()

    def dispose(self):
        from shiboken6 import isValid
        if isValid(self.area):
            self.area.close()
            self.area.deleteLater()
            self.settle()

    def settle(self):
        from PySide6.QtCore import QEvent
        for _ in range(8):
            self.app.processEvents()
            self.app.sendPostedEvents(None, QEvent.DeferredDelete)

    def test_reuse_selection_and_actions(self):
        from PySide6.QtCore import Qt, QPoint
        from PySide6.QtWidgets import QApplication
        h = self.h
        task = self.tasks[-2]
        view = h.task_views[task.id]
        self.bar.setValue(250)
        self.settle()
        self.assertIs(view, h.task_views[task.id])
        view.name.setTextInteractionFlags(Qt.TextSelectableByKeyboard)
        view.name.setFocus()
        view.name.setSelection(0, 3)
        self.bar.setValue(self.bar.maximum())
        self.settle()
        self.assertIs(view, h.task_views[task.id])
        self.assertIs(QApplication.focusWidget(), view.name)
        self.assertEqual(view.name.selectedText(), 'Row')
        self.assertLess(len(h.task_views), 16)
        last = h.task_views[self.tasks[0].id]
        self.assertEqual(last.name.accessibleName(), 'Row 0')
        last.customContextMenuRequested.emit(QPoint())
        self.assertIs(h._task_menu.call_args.args[0], self.tasks[0])
        last.b1.click()
        h._task_primary.assert_called_once_with(self.tasks[0])
        self.bar.setValue(0)
        self.settle()
        self.assertIs(view, h.task_views[task.id])

    def test_insert_remove_and_mixed_order(self):
        from PySide6.QtWidgets import QWidget
        from app import task_events
        h = self.h
        self.bar.setValue(self.bar.maximum() // 2)
        self.settle()
        key = self.vp.keys[self.vp.row_at(self.bar.value())]
        view = h.task_views[key]
        y = view.y() - self.bar.value()
        pan = h.pan_views[1] = QWidget()
        pan.setFixedHeight(150)
        h.task_list.insertWidget(0, pan)
        self.cards.pan_added(1)
        new = self.fixture.task()
        h.manager.restore(new)
        self.settle()
        self.assertEqual(self.vp.keys[:2], [new.id, ('pan', 1)])
        self.assertEqual(view.y() - self.bar.value(), y)
        task_events.remove(h, new)
        self.cards.pan_removed(1)
        h.pan_views.pop(1).setParent(None)
        self.settle()
        self.assertEqual(view.y() - self.bar.value(), y)
        self.assertIs(h.task_views[key], view)
        task_events.remove(h, view.task)
        self.settle()
        self.assertNotIn(key, h.task_views)
        self.assertNotIn(key, self.vp.keys)
        self.assertTrue(any(v.y() <= self.bar.value() + 10 < v.y() + v.height() for v in h.task_views.values()))

    def test_hidden_status_and_wrapped_error(self):
        from app import core
        h = self.h
        task = self.tasks[0]
        task.error = 'failure ' * 70
        task.status = core.FAILED
        h.manager.on_update(task)
        self.bar.setValue(self.bar.maximum())
        self.settle()
        view = h.task_views[task.id]
        self.assertIn(task.error, view.status.text())
        self.assertGreater(view.height(), self.vp.estimate)
        for state in (core.CANCELED, core.DONE):
            task.status = state
            h.manager.on_update(task)
            self.settle()
            self.assertEqual(view.status.text(), core.STATUS_TEXT[state])
            self.assertFalse(view.status.wordWrap())

    def test_mount_failure_retries_without_reordering(self):
        factory = self.cards.make_view
        failed = self.tasks[2]
        attempts = []

        def flaky(host, task, **kw):
            if task is failed:
                attempts.append(task)
                if len(attempts) == 1:
                    raise RuntimeError('transient')
            return factory(host, task, **kw)

        self.cards.make_view = flaky
        with self.assertLogs('app.task_viewport', 'WARNING'):
            self.bar.setValue(self.bar.maximum())
            self.settle()
        self.assertEqual(attempts, [failed, failed])
        self.assertFalse(self.vp.failures)
        views = self.h.task_views
        self.assertLess(views[failed.id].y(), views[self.tasks[1].id].y())

    def test_persistent_failure_is_bounded_and_removal_cancels_retry(self):
        from app import task_events
        self.cards.make_view = Mock(side_effect=RuntimeError('mount'))
        self.bar.setValue(self.bar.maximum())
        removed = self.tasks[0]
        with self.assertLogs('app.task_viewport', 'WARNING'):
            self.vp.render()
            self.assertTrue(self.vp.timer.isActive())
            task_events.remove(self.h, removed)
            self.settle()
        self.assertNotIn(removed.id, self.vp.failures)
        self.assertEqual(sum(call.args[1] is removed for call in self.cards.make_view.call_args_list), 1)
        self.assertEqual(set(self.vp.failures.values()), {1 + self.vp.RETRIES})
        self.assertFalse(self.vp.timer.isActive())

    def test_scroll_and_progress_share_one_pending_frame(self):
        from app import core
        task = self.tasks[-2]
        view = self.h.task_views[task.id]
        task.status = core.RUNNING
        with patch.object(view, 'refresh', wraps=view.refresh) as refresh, \
                patch.object(self.vp, 'update_rows', wraps=self.vp.update_rows) as update:
            for i in range(1, 81):
                task.progress = i / 100
                self.h.manager.on_update(task)
                self.bar.setValue(i * 2)
            refresh.assert_not_called()
            update.assert_not_called()
            self.assertTrue(self.vp.timer.isActive())
            self.app.processEvents()
            update.assert_called_once()
            self.settle()
            refresh.assert_called_once()
        self.assertEqual(view.status.text(), '80%')
        self.assertEqual(self.bar.value(), 160)
        self.assertFalse(self.vp.timer.isActive())

    def test_offscreen_progress_is_current_when_mounted(self):
        from app import core
        task = self.tasks[0]
        task.status = core.RUNNING
        for i in range(1, 74):
            task.progress = i / 100
            self.h.manager.on_update(task)
        self.assertNotIn(task.id, self.h.task_views)
        self.assertFalse(self.vp.timer.isActive())
        self.bar.setValue(self.bar.maximum())
        self.settle()
        self.assertEqual(self.h.task_views[task.id].status.text(), '73%')

    def test_quit_with_pending_work(self):
        from shiboken6 import isValid
        view = self.h.task_views[self.tasks[-1].id]
        timer = self.vp.timer
        with patch.object(view, 'refresh') as refresh:
            self.h.manager.on_update(view.task)
            self.bar.setValue(self.bar.maximum())
            self.assertTrue(timer.isActive())
            self.h._shutting_down = True
            self.settle()
            refresh.assert_not_called()
            self.assertFalse(timer.isActive())
        self.dispose()
        for obj in (timer, view, self.vp):
            self.assertFalse(isValid(obj))

    def test_release_rows(self):
        from app.task_views import TaskView
        from shiboken6 import isValid
        initial = list(self.h.task_views.values())
        for i in range(1, 21):
            self.bar.setValue(self.bar.maximum() * i // 20)
            self.settle()
            mounted = self.area.findChildren(TaskView)
            self.assertLess(len(mounted), 18)
            self.assertEqual(set(mounted), set(self.h.task_views.values()))
            top = self.bar.value()
            bottom = top + self.area.viewport().height()
            ordered = sorted(mounted, key=lambda v: v.y())
            self.assertLessEqual(ordered[0].y(), top)
            self.assertGreaterEqual(ordered[-1].geometry().bottom() + 1, bottom - 24)
            for a, b in zip(ordered, ordered[1:]):
                self.assertEqual(b.y() - a.y() - a.height(), self.h.task_list.spacing())
        self.assertFalse(any(isValid(v) for v in initial))
        self.assertIn(self.tasks[0].id, self.h.task_views)
