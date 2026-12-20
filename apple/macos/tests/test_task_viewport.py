"""Exercise the real Downloads layout only in the disposable GUI guest."""
import os
import unittest
from unittest.mock import Mock

from apple.macos.tests import test_task_cards as fixtures


@unittest.skipUnless(os.environ.get('LD_VM_VIEWPORT_TEST') == '1', 'Requires the GUI test VM')
class ViewportTest(unittest.TestCase):
    def setUp(self):
        from PySide6.QtWidgets import QApplication, QVBoxLayout, QWidget
        from app import gui
        from app.task_viewport import TaskViewport
        from app.ui_kit import centered, scroll_area

        self.app = QApplication.instance() or QApplication([])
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
        self.addCleanup(self.area.close)
        self.cards = h._task_cards
        self.cards.make_view = gui.TaskView
        self.vp = self.cards.viewport = TaskViewport(self.cards, self.area)
        self.bar = self.area.verticalScrollBar()
        self.tasks = [self.fixture.task() for _ in range(300)]
        for i, task in enumerate(self.tasks):
            task.video.title = f'Row {i}'
            h.manager.restore(task)
        self.assertFalse(h.task_views)
        h.page = 'tasks'
        self.cards.flush()
        self.settle()

    def settle(self):
        for _ in range(8):
            self.app.processEvents()

    def test_reuse_selection_and_actions(self):
        from PySide6.QtCore import Qt, QPoint
        from PySide6.QtWidgets import QApplication
        h = self.h
        task = self.tasks[-2]
        view = h.task_views[task.id]
        self.bar.setValue(250)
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
        from app.task_views import TaskView
        self.cards.make_view = Mock(side_effect=RuntimeError('mount'))
        with self.assertLogs('app.task_viewport', 'WARNING'):
            self.bar.setValue(self.bar.maximum())
        self.cards.make_view = TaskView
        self.cards.flush()
        self.settle()
        self.assertIn(self.tasks[0].id, self.h.task_views)
