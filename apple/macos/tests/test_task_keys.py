"""Tab focus and screen reader loading in Downloads, offscreen, for the plain and the windowed list."""
import unittest
from unittest.mock import Mock, patch

from apple.macos.tests import test_task_viewport as fixtures


class TaskKeysTest(unittest.TestCase):
    def build(self, windowed=True):
        from PySide6.QtWidgets import QPushButton, QVBoxLayout, QWidget
        from app.task_keys import TaskKeys

        class Page(QWidget):
            keys = None

            def focusNextPrevChild(self, forward):
                def default():
                    return super(Page, self).focusNextPrevChild(forward)
                return self.keys.step(forward, default) if self.keys else default()

        f = self.f = fixtures.ViewportTest()
        f._testMethodName = 'keys'
        f.setUp()
        self.addCleanup(f.doCleanups)
        self.h, self.cards, self.vp, self.bar = f.h, f.cards, f.vp, f.bar
        self.page = Page()
        layout = QVBoxLayout(self.page)
        self.before, self.after = QPushButton('before'), QPushButton('after')
        for w in (self.before, f.area, self.after):
            layout.addWidget(w)
        self.page.resize(840, 600)
        self.page.show()
        self.page.activateWindow()
        self.addCleanup(self.page.close)
        self.keys = self.page.keys = self.cards.keys = TaskKeys(self.cards, f.area)
        if not windowed:
            self.vp.timer.stop()
            self.cards.viewport, self.cards.defer = None, False
            self.vp.schedule = self.vp.request_frame = self.vp.render = Mock()
            for view in self.h.task_views.values():
                view.setParent(None)
                view.deleteLater()
            self.h.task_views.clear()
            while self.h.task_list.count() > 2:
                self.h.task_list.takeAt(0)
            for task in f.tasks:
                self.cards.ensure(task)
        f.settle()
        self.order = [t.id for t in reversed(f.tasks)]

    def tab(self, back=False):
        from PySide6.QtCore import Qt
        from PySide6.QtTest import QTest
        QTest.keyClick(self.page.focusWidget() or self.page, Qt.Key_Backtab if back else Qt.Key_Tab)
        self.f.settle()
        return self.page.focusWidget()

    def seen(self, w):
        top = w.mapTo(self.f.area.viewport(), w.rect().topLeft()).y()
        return 0 <= top and top + w.height() <= self.f.area.viewport().height()

    def walk(self):
        self.before.setFocus()
        for back in (False, True):
            for key in reversed(self.order) if back else self.order:
                for name in ('b3', 'b2', 'b1') if back else ('b1', 'b2', 'b3'):
                    w = self.tab(back)
                    self.assertIs(w, getattr(self.h.task_views[key], name))
                    self.assertTrue(self.seen(w))
            self.assertIs(self.tab(back), self.before if back else self.after)
            self.assertFalse(self.keys.ring.isVisible())
        self.after.setFocus()
        self.assertIs(self.tab(), self.before)      # the list does not trap the focus

    def test_windowed_list_reaches_every_row_both_ways(self):
        self.build()
        self.walk()
        self.assertLess(len(self.h.task_views), 20)

    def test_plain_list_follows_the_order_on_screen(self):
        self.build(windowed=False)
        self.assertEqual(len(self.h.task_views), len(self.order))
        self.walk()

    def test_focus_after_scrolling_away_continues_from_the_same_row(self):
        self.build()
        self.before.setFocus()
        self.tab()
        self.bar.setValue(self.bar.maximum())
        self.f.settle()
        self.tab(), self.tab()
        self.assertIs(self.tab(), self.h.task_views[self.order[1]].b1)

    def test_ring_name_and_mouse(self):
        from PySide6.QtCore import Qt
        from PySide6.QtTest import QTest
        self.build()
        view = self.h.task_views[self.order[0]]
        QTest.mouseClick(view.b1, Qt.LeftButton)
        self.assertIsNone(self.keys.ring)
        self.assertIsNot(self.page.focusWidget(), view.b1)
        self.before.setFocus()
        self.assertIs(self.tab(), view.b1)
        self.assertTrue(self.keys.ring.isVisible())
        self.assertTrue(self.keys.ring.geometry().contains(view.b1.geometry()))
        self.assertEqual(view.b1.accessibleName(), f'{view.b1.toolTip()}，{view.name.accessibleName()}')
        view.b1.set_icon('pause', '暂停')
        self.assertEqual(view.b1.accessibleName(), '暂停')
        self.h._task_primary.reset_mock()
        QTest.keyClick(view.b1, Qt.Key_Space)
        self.h._task_primary.assert_called_once_with(view.task)

    def test_removed_rows_hand_the_focus_on(self):
        from app import task_events
        for windowed in (True, False):
            with self.subTest(windowed=windowed):
                self.build(windowed)
                by_id = {t.id: t for t in self.f.tasks}
                self.before.setFocus()
                self.tab(), self.tab()
                made = self.cards.make_view = Mock(side_effect=self.cards.make_view)
                for key in self.order[:-2]:     # all in one go: no card is loaded just to pass the focus along
                    task_events.remove(self.h, by_id[key])
                self.assertEqual(made.call_count, 0)
                self.f.settle()
                self.assertIs(self.page.focusWidget(), self.h.task_views[self.order[-2]].b2)
                task_events.remove(self.h, by_id[self.order[-1]])
                self.f.settle()
                self.assertIs(self.page.focusWidget(), self.h.task_views[self.order[-2]].b2)
                task_events.remove(self.h, by_id[self.order[-2]])
                self.f.settle()
                self.assertFalse(self.h.task_views)

    def test_note_that_goes_away_leaves_the_focus_on_its_card(self):
        from PySide6.QtCore import Qt
        from PySide6.QtTest import QTest
        from app import core
        for windowed in (True, False):
            with self.subTest(windowed=windowed):
                self.build(windowed)
                self.h._on_task_updated = lambda task: self.h.manager.on_update(task)
                task = self.f.tasks[-1]
                task.status, task.hint = core.DONE, 'subs'
                self.h.manager.on_update(task)
                self.f.settle()
                view = self.h.task_views[task.id]
                self.before.setFocus()
                for _ in range(5):
                    w = self.tab()
                self.assertIs(w, view.hint.buttons[1])
                QTest.keyClick(w, Qt.Key_Space)
                self.f.settle()
                self.assertIsNone(view.hint)
                self.assertIs(self.page.focusWidget(), view.b3)
                self.assertTrue(self.keys.ring.isVisible())
                self.assertIs(self.tab(), self.h.task_views[self.order[1]].b1)

    def test_ring_follows_a_button_whose_parent_moves(self):
        from PySide6.QtWidgets import QPushButton, QWidget
        self.build()
        view = self.h.task_views[self.order[0]]
        row = QWidget(view)
        button = QPushButton('retry', row)
        row.show()
        self.keys.focus(view, button)
        row.move(40, 30)
        self.f.settle()
        self.assertTrue(self.keys.ring.geometry().contains(button.geometry().translated(40, 30)))

    def test_question_gives_the_focus_back(self):
        from app import task_events
        from app.ui import Overlay
        self.build()
        self.before.setFocus()
        self.tab(), self.tab()
        view = self.h.task_views[self.order[0]]
        for removed in (False, True):       # cancelled; confirmed, and the row goes later or before it closes
            panel = Overlay(self.page)
            panel.open()
            self.f.settle()
            self.assertIs(self.page.focusWidget(), panel)
            if removed:
                task_events.remove(self.h, view.task)
            panel.close_panel()
            panel.deleteLater()
            self.f.settle()
            self.assertIs(self.page.focusWidget(), self.h.task_views[self.order[removed]].b2)
        task_events.remove(self.h, self.f.tasks[-2])
        self.f.settle()
        self.assertIs(self.page.focusWidget(), self.h.task_views[self.order[2]].b2)

    def test_removal_leaves_other_focus_alone(self):
        from app import task_events
        self.build()
        self.after.setFocus()
        task_events.remove(self.h, self.f.tasks[-1])
        self.f.settle()
        self.assertIs(self.page.focusWidget(), self.after)

    def test_rows_that_cannot_load_are_skipped(self):
        self.build()
        real, bad = self.cards.make_view, self.order[20:22]

        def flaky(host, task, **kw):
            if task.id in bad:
                raise RuntimeError('mount')
            return real(host, task, **kw)

        self.cards.make_view = flaky
        self.before.setFocus()
        with self.assertLogs('app.task_viewport', 'WARNING'):
            for _ in range(3 * 20 + 1):
                w = self.tab()
        self.assertIs(w, self.h.task_views[self.order[22]].b1)

    def test_keyboard_navigation_off_and_open_panel(self):
        from PySide6.QtCore import Qt
        from app.ui import Overlay
        self.build()
        self.before.setFocus()
        with patch('app.task_keys.QApplication') as app:
            app.styleHints.return_value.tabFocusBehavior.return_value = Qt.TabFocusTextControls
            default = Mock(return_value=False)
            self.assertFalse(self.keys.step(True, default))
            default.assert_called_once_with()
        with patch.object(Overlay, 'isVisible', return_value=True):
            panel = Overlay(self.page)
            self.assertIsNone(self.keys.key_of(self.tab()))
            panel.deleteLater()
            self.f.settle()

    def test_screen_reader_gets_every_card(self):
        self.build()
        on = Mock(return_value=False)
        self.vp.watch_assistive(on)
        self.f.settle()
        self.assertLess(len(self.h.task_views), 20)
        self.bar.setValue(self.bar.maximum() // 2)
        self.f.settle()
        top = self.vp.keys[self.vp.row_at(self.bar.value())]
        y = self.h.task_views[top].y() - self.bar.value()
        on.return_value = True
        self.vp.check_assistive()
        mounted = []
        while self.vp.timer.isActive():
            self.vp.drain()
            mounted.append(len(self.h.task_views))
        self.assertEqual(len(self.h.task_views), len(self.order))
        self.assertLessEqual(max(b - a for a, b in zip(mounted, mounted[1:])), self.vp.BATCH)
        self.assertEqual(self.h.task_views[top].y() - self.bar.value(), y)
        on.return_value = False
        self.vp.check_assistive()
        self.f.settle()
        self.assertLess(len(self.h.task_views), 20)

    def test_screen_reader_does_not_retry_broken_rows_forever(self):
        self.build()
        self.cards.make_view = Mock(side_effect=RuntimeError('mount'))
        with self.assertLogs('app.task_viewport', 'WARNING'):
            self.vp.watch_assistive(lambda: True)
            self.vp.request_frame()
            for _ in range(200):
                if not self.vp.timer.isActive():
                    break
                self.vp.drain()
        self.assertFalse(self.vp.timer.isActive())
        self.assertEqual(set(self.vp.failures.values()), {1 + self.vp.RETRIES})


if __name__ == '__main__':
    unittest.main()
