"""Headless bounded-history coverage using a disposable SQLite fixture."""
import os
import sys
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from inspect import getclosurevars
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from apple.shared.test_isolation import install_test_isolation, require_offscreen

_ISO_ROOT = install_test_isolation()

from PySide6.QtCore import QObject, Qt
from PySide6.QtGui import QAccessible
from PySide6.QtWidgets import QApplication, QListView, QMainWindow, QHBoxLayout, QLabel, QVBoxLayout

from app.history import History
from app.history_bounded import HistoryModel, enabled
from app.history_page import HistoryPage
from app.ui_kit import clear_widget


class HistoryHarness(QMainWindow, HistoryPage):
    def __init__(self, history):
        super().__init__()
        self.settings = SimpleNamespace(library_view='list')
        self.history = history
        self.hist_mode, self.hist_kind, self.hist_section = 'parses', None, None
        self.hist_scope, self.hist_picking, self.hist_submitting = None, False, False
        self.hist_rows, self.sections, self._hist_limit, self._hist_gen = [], {}, 150, 0
        self._hist_bounded_cursor = None
        self._hist_bounded_has_more = False
        self._hist_bounded_loading = False
        self.page, self.applied, self.jobs = 'history', [], []
        self.library_covers = None
        self.page_widget = self._build_history_page()
        self.setCentralWidget(self.page_widget)
    def _page_header(self, title, right_widgets=(), sub=None):
        w = clear_widget(); layout = QVBoxLayout(w); row = QHBoxLayout()
        row.addWidget(QLabel(title)); row.addStretch(1)
        for widget in right_widgets: row.addWidget(widget)
        layout.addLayout(row)
        if sub is not None: layout.addWidget(sub)
        return w
    def _bg(self, work, done=None, what=''):
        self.jobs.append((work, done))
    def notify(self, *_args): pass
    def _submit_text(self, text, callback, preserve=False): self.submitted = text
    def _reparse_record(self, row): self.context_row = row
    def _parse_menu(self, row, pos): self.context_row = row
    def _filter_kind(self, *_args): pass
    def _show_downloads_here(self): pass
    def _filter_history(self, *_args): pass
    def _set_library_view(self, *_args): pass
    def _refresh_sidebar(self): pass
    def _nav_push(self): pass
    def _clear_layout(self, layout):
        while layout.count():
            item = layout.takeAt(0)
            if item.widget(): item.widget().deleteLater()


class BoundedHistoryTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = QApplication.instance() or QApplication([])
        require_offscreen(cls.app)

    def setUp(self):
        self.enterContext(patch('app.history_page.MAC', True))
        self.enterContext(patch.dict(os.environ))
        os.environ.pop('LD_BOUNDED_HISTORY', None)
        self.tmp = tempfile.TemporaryDirectory(dir=_ISO_ROOT, prefix='link-history-')
        self.db = History(os.path.join(self.tmp.name, 'history.db'))
        for i in range(1000):
            self.db.add_record(f'key:{i}', f'History row {i}', 'test', 'author', f'https://example.test/{i}', '1080p', 'fixture', 1)
            self.db.add_parse('video', f'parse:{i}', f'History row {i}', 'test', 'author', f'https://example.test/{i}', 'fixture')
        self.rows = self.db.recent(limit=1000)
        self.model = HistoryModel()
        self.model.set_rows(self.rows)
        self.view = QListView()
        self.view.setModel(self.model)
        self.view.setUniformItemSizes(True)
        self.view.resize(700, 400)
        self.view.show()
        self.app.processEvents()
        self.addCleanup(self.view.close)
        self.addCleanup(self.tmp.cleanup)
        self.addCleanup(self.db.conn.close)

    def test_native_list_item_name_follows_record_changes(self):
        interface = QAccessible.queryAccessibleInterface(self.view)
        self.assertEqual(interface.role(), QAccessible.Role.List)
        self.model.set_rows([dict(id=1, title='视频'), dict(id=2, url='https://example.test')])
        for i, title in enumerate(('视频', 'https://example.test')):
            item = interface.child(i)
            self.assertEqual(item.role(), QAccessible.Role.ListItem)
            self.assertEqual(item.text(QAccessible.Text.Name), title)
            self.assertEqual(self.model.index(i, 0).data(), title)
        self.model.set_rows([dict(id=1, title='重命名'), dict(id=2, filepath='/tmp/video.mp4')])
        self.assertEqual(interface.child(0).text(QAccessible.Text.Name), '重命名')
        self.assertEqual(interface.child(1).text(QAccessible.Text.Name), 'video.mp4')

    @patch('app.history_page.reveal_in_explorer')
    def test_reveal_only_selected_existing_download(self, reveal):
        # Reveal behavior is part of the bounded-list opt-in path.
        os.environ['LD_BOUNDED_HISTORY'] = '1'
        page = HistoryHarness(self.db)
        self.addCleanup(page.close)
        path = os.path.join(self.tmp.name, 'history.db')
        page.hist_bounded_model.set_rows([dict(id=1, filepath=path), dict(id=2, filepath=path + '.missing')])
        view = page.hist_bounded_view
        view.setCurrentIndex(view.model().index(0, 0))
        page._reveal_bounded_download()  # Parse history.
        page.hist_mode = 'downloads'
        view.clearSelection()
        page._reveal_bounded_download()
        view.setCurrentIndex(view.model().index(1, 0))
        page._reveal_bounded_download()
        reveal.assert_not_called()
        view.setCurrentIndex(view.model().index(0, 0))
        page._reveal_bounded_download()
        reveal.assert_called_once_with(path)

    def test_flag_on_page_search_accessibility_context_and_batch(self):
        # Exercise the bounded list only when explicitly opted in. This protects its accessible rows, context menu, search, and batch selection.
        os.environ['LD_BOUNDED_HISTORY'] = '1'
        page = HistoryHarness(self.db)
        self.addCleanup(page.close)
        self.assertIsInstance(page.hist_bounded_view, QListView)
        page._refresh_history()
        work, done = page.jobs[-1]
        done(work())
        self.app.processEvents()
        self.assertGreater(page.hist_bounded_model.rowCount(), 1)
        accessible = page.hist_bounded_model.index(0, 0).data(Qt.ItemDataRole.AccessibleTextRole)
        self.assertTrue(accessible.startswith('History row'))
        page.resize(800, 700); page.show(); self.app.processEvents()
        page.hist_bounded_view.setCurrentIndex(page.hist_bounded_model.index(0, 0))
        page._bounded_history_menu(page.hist_bounded_view.visualRect(page.hist_bounded_model.index(0, 0)).center())
        self.assertEqual(page.context_row['id'], page.hist_bounded_model.rows[0]['id'])
        page._search_changed()
        page.hist_search.setText('History row 7')
        page._refresh_history()
        work, done = page.jobs[-1]
        done(work())
        self.assertTrue(all('History row 7' in row['title'] for row in page.hist_bounded_model.rows))
        page.hist_scope = page._history_scope()
        page._pick_history(True)
        selection = page.hist_bounded_view.selectionModel()
        selection.select(page.hist_bounded_model.index(0, 0), selection.SelectionFlag.Select | selection.SelectionFlag.Rows)
        selection.select(page.hist_bounded_model.index(1, 0), selection.SelectionFlag.Select | selection.SelectionFlag.Rows)
        page._pick_count()
        self.assertEqual(page.hist_send.text(), '重新解析（2）')
        page._send_history()
        self.assertIn('https://example.test/', page.submitted)

    def test_row_identity_across_scroll(self):
        ident = self.model.index(0, 0).data(Qt.ItemDataRole.UserRole)['id']
        self.view.verticalScrollBar().setValue(self.view.verticalScrollBar().maximum())
        self.app.processEvents()
        self.assertEqual(ident, self.model.index(0, 0).data(Qt.ItemDataRole.UserRole)['id'])
        self.assertTrue(self.view.indexAt(self.view.viewport().rect().center()).isValid())

    def test_diff_uses_targeted_signals(self):
        resets, inserts, removes, changed = [], [], [], []
        self.model.modelReset.connect(lambda: resets.append(True))
        self.model.rowsInserted.connect(lambda *_: inserts.append(True))
        self.model.rowsRemoved.connect(lambda *_: removes.append(True))
        self.model.dataChanged.connect(lambda *_: changed.append(True))
        same = [dict(row) for row in self.rows]
        self.model.set_rows(same)
        self.assertFalse(resets)
        self.assertFalse(inserts or removes)
        self.assertFalse(changed)
        changed_row = dict(same[4], title='renamed')
        same[4] = changed_row
        self.model.set_rows(same)
        self.assertEqual(len(changed), 1)
        self.assertFalse(resets)
        self.model.set_rows(same[1:])
        self.assertEqual(len(removes), 1)
        self.assertFalse(resets)

    def test_selection_and_focus_survive_filter(self):
        ident = self.rows[400]['id']
        self.view.setCurrentIndex(self.model.index(400, 0))
        self.view.setFocus()
        filtered = [row for row in self.rows if row['id'] == ident or row['id'] < 3]
        self.model.set_rows(filtered)
        retained = next(i for i, row in enumerate(filtered) if row['id'] == ident)
        self.view.setCurrentIndex(self.model.index(retained, 0))
        self.assertIs(QApplication.focusWidget(), self.view)
        self.assertEqual(self.view.currentIndex().data(Qt.ItemDataRole.UserRole)['id'], ident)

    def _load_first_page(self, page):
        page._refresh_history(reset=True)
        work, done = page.jobs[-1]
        done(work())
        self.app.processEvents()

    def _load_next_page(self, page):
        page._load_more_bounded_history()
        work, done = page.jobs[-1]
        done(work())
        self.app.processEvents()

    def test_insert_at_top_during_paging_keeps_complete_unique_ids(self):
        # Paging and selection exercise the opt-in bounded list.
        os.environ["LD_BOUNDED_HISTORY"] = "1"
        page = HistoryHarness(self.db)
        self.addCleanup(page.close)
        self._load_first_page(page)
        anchor = page.hist_bounded_model.rows[40]['id']
        page.hist_bounded_view.setCurrentIndex(page.hist_bounded_model.index(40, 0))
        self.db.add_parse('new-top', 'Inserted at top', 'test', 'author', 'https://example.test/top', 'fixture')
        self._load_next_page(page)
        ids = [row['id'] for row in page.hist_bounded_model.rows]
        self.assertEqual(len(ids), len(set(ids)))
        self.assertIn(anchor, ids)
        self.assertIn(self.db.parses(limit=1)[0]['id'], ids)
        visible = page.hist_bounded_view.currentIndex().data(Qt.ItemDataRole.UserRole)
        self.assertEqual(visible['id'], anchor)

    def test_delete_during_paging_uses_database_cursor(self):
        # Paging and selection exercise the opt-in bounded list.
        os.environ["LD_BOUNDED_HISTORY"] = "1"
        page = HistoryHarness(self.db)
        self.addCleanup(page.close)
        self._load_first_page(page)
        deleted = self.db.parses(limit=151)[-1]['id']
        self.db.delete_parse(deleted)
        self._load_next_page(page)
        ids = [row['id'] for row in page.hist_bounded_model.rows]
        self.assertNotIn(deleted, ids)
        self.assertEqual(len(ids), len(set(ids)))

    def test_delete_loaded_row_before_next_page_is_removed(self):
        # Paging and selection exercise the opt-in bounded list.
        os.environ["LD_BOUNDED_HISTORY"] = "1"
        page = HistoryHarness(self.db)
        self.addCleanup(page.close)
        self._load_first_page(page)
        deleted = page.hist_bounded_model.rows[20]['id']
        self.db.delete_parse(deleted)
        self._load_next_page(page)
        self.assertNotIn(deleted, [row['id'] for row in page.hist_bounded_model.rows])

    def test_delete_loaded_row_after_next_page_is_removed_directly(self):
        # Paging and selection exercise the opt-in bounded list.
        os.environ["LD_BOUNDED_HISTORY"] = "1"
        page = HistoryHarness(self.db)
        self.addCleanup(page.close)
        self._load_first_page(page)
        self._load_next_page(page)
        deleted = page.hist_bounded_model.rows[170]
        self.db.delete_parse(deleted['id'])
        page._remove_bounded_history_id(deleted['id'])
        self.assertNotIn(deleted['id'], [row['id'] for row in page.hist_bounded_model.rows])

    def test_stale_next_page_is_dropped_after_search(self):
        # Paging and selection exercise the opt-in bounded list.
        os.environ["LD_BOUNDED_HISTORY"] = "1"
        page = HistoryHarness(self.db)
        self.addCleanup(page.close)
        self._load_first_page(page)
        page._load_more_bounded_history()
        old_work, old_done = page.jobs[-1]
        page.hist_search.setText('row 7')
        page._refresh_history(reset=True)
        new_work, new_done = page.jobs[-1]
        new_done(new_work())
        current_ids = [row['id'] for row in page.hist_bounded_model.rows]
        old_done(old_work())
        self.assertEqual(current_ids, [row['id'] for row in page.hist_bounded_model.rows])

    def test_next_page_worker_uses_plain_snapshot_only(self):
        # Paging and selection exercise the opt-in bounded list.
        os.environ["LD_BOUNDED_HISTORY"] = "1"
        page = HistoryHarness(self.db)
        self.addCleanup(page.close)
        self._load_first_page(page)
        page._load_more_bounded_history()
        work, done = page.jobs[-1]
        snapshot = getclosurevars(work).nonlocals
        for value in snapshot.values():
            self.assertNotIsInstance(value, QObject)
        expected = frozenset(row['id'] for row in page.hist_bounded_model.rows)
        self.assertIsInstance(snapshot['loaded_ids'], frozenset)
        self.assertEqual(snapshot['loaded_ids'], expected)
        with ThreadPoolExecutor(max_workers=1) as pool:
            result = pool.submit(work).result(timeout=10)
        self.assertEqual(result[4], expected)
        self.assertEqual(page.hist_bounded_model.rowCount(), 150)
        done(result)
        self.assertEqual(page.hist_bounded_model.rowCount(), 300)

    def test_selection_and_send_across_loaded_pages(self):
        # Paging and selection exercise the opt-in bounded list.
        os.environ["LD_BOUNDED_HISTORY"] = "1"
        page = HistoryHarness(self.db)
        self.addCleanup(page.close)
        self._load_first_page(page)
        page.hist_scope = page._history_scope()
        page._pick_history(True)
        selection = page.hist_bounded_view.selectionModel()
        selection.select(page.hist_bounded_model.index(2, 0), selection.SelectionFlag.Select | selection.SelectionFlag.Rows)
        self._load_next_page(page)
        selection.select(page.hist_bounded_model.index(152, 0), selection.SelectionFlag.Select | selection.SelectionFlag.Rows)
        page._pick_count()
        self.assertEqual(page.hist_send.text(), '重新解析（2）')
        page._send_history()
        self.assertEqual(len(page.submitted.splitlines()), 2)

    def test_equal_timestamp_cursor_has_no_duplicates_or_gaps(self):
        rows = self.db.parses(limit=20)
        stamp = rows[0]['ts']
        with self.db._lock:
            self.db.conn.execute('UPDATE parses SET ts=? WHERE id IN (%s)' % ','.join('?' * len(rows)),
                                 [stamp, *[row['id'] for row in rows]])
            self.db.conn.commit()
        first = self.db.parses(limit=7)
        second = self.db.parses(limit=13, cursor=(first[-1]['ts'], first[-1]['id']))
        ids = [row['id'] for row in first + second]
        self.assertEqual(len(ids), len(set(ids)))
        self.assertEqual(set(ids), {row['id'] for row in rows})

    def test_refresh_generation_guard_calls_page_callback(self):
        class Harness:
            _refresh_history = HistoryPage._refresh_history
            _history_scope = lambda self: ('parses', None, None, self.search)
            _pick_history = lambda self, _active: None
            _nav_push = lambda self: None
            _apply_history = lambda self, result: self.applied.append(result)
            page = 'parse'
            hist_scope = None
            hist_mode, hist_kind, hist_section = 'parses', None, None
            _hist_limit = 150
            _hist_gen = 0
            history = None
            def __init__(self):
                from PySide6.QtWidgets import QLineEdit
                self.hist_search = QLineEdit()
                self.search = ''
                self.jobs, self.applied = [], []
            def _bg(self, work, done, _what):
                self.jobs.append((work, done))
        h = Harness()
        h.history = self.db
        h._refresh_history()
        old_work, old_done = h.jobs[-1]
        h.search = 'new'; h.hist_search.setText('new')
        h._refresh_history()
        new_work, new_done = h.jobs[-1]
        new_done(new_work())
        old_done(old_work())
        self.assertEqual(len(h.applied), 1)
        self.assertEqual(h.applied[0]['search'], 'new')

    def test_delete_while_scrolled(self):
        self.view.verticalScrollBar().setValue(self.view.verticalScrollBar().maximum())
        deleted = self.rows[-1]['id']
        self.model.set_rows([row for row in self.rows if row['id'] != deleted])
        self.app.processEvents()
        self.assertNotIn(deleted, [self.model.index(i, 0).data(Qt.ItemDataRole.UserRole)['id'] for i in range(self.model.rowCount())])
        self.assertLessEqual(self.view.verticalScrollBar().value(), self.view.verticalScrollBar().maximum())

    def test_default_uses_legacy_list_and_flag_enables_bounded_on_all_platforms(self):
        # Default coverage stays on the feature-complete legacy list; explicit opt-in is platform-independent.
        self.assertFalse(enabled(True))
        self.assertFalse(enabled(False))
        os.environ['LD_BOUNDED_HISTORY'] = '1'
        self.assertTrue(enabled(True))
        self.assertTrue(enabled(False))
        for value in ('0', 'false', 'off', ''):
            os.environ['LD_BOUNDED_HISTORY'] = value
            self.assertFalse(enabled(True))

    def test_default_and_flag_off_use_legacy_list(self):
        # Exercise both unset and explicit zero through the page UI to protect the legacy list default.
        for flag in (None, '0'):
            if flag is None:
                os.environ.pop('LD_BOUNDED_HISTORY', None)
            else:
                os.environ['LD_BOUNDED_HISTORY'] = flag
            self.assertFalse(enabled(True))
            page = HistoryHarness(self.db)
            self.addCleanup(page.close)
            self.assertIsNone(page.hist_bounded_view)
            self.assertFalse(page.hist_scroll.isHidden())


if __name__ == '__main__':
    unittest.main()
