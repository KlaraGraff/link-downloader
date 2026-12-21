"""Headless bounded-history coverage using a disposable SQLite fixture."""
import os
import sys
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from inspect import getclosurevars
from types import SimpleNamespace
from typing import NamedTuple
from unittest.mock import patch

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from apple.shared.test_isolation import install_test_isolation, require_offscreen

_ISO_ROOT = install_test_isolation()

from PySide6.QtCore import QEvent, QObject, QPoint, QRect, Qt
from PySide6.QtGui import QAccessible, QHelpEvent, QImage, QPainter
from PySide6.QtWidgets import QApplication, QListView, QMainWindow, QHBoxLayout, QLabel, QStyleOptionViewItem, QToolTip, QVBoxLayout

from app import gdrive
from app.cloud_ui import CloudMixin, _CloudSignals
from app.history import History, PAN, VIDEO
from app.history_rows import HistoryRow, ParseRow
from app.ui import PlatformTag
from app.widgets import ElidedLabel
from app.history_bounded import HistoryModel, enabled
from app.history_page import HistoryPage
from app.ui_kit import clear_widget


class RowSnapshot(NamedTuple):
    platform: str
    title: str
    secondary: str
    tooltip: str
    accessible_name: str
    accessible_description: str
    secondary_tooltip: str


class RecordingPainter(QPainter):
    """Render into an offscreen image and record the text sent to each region."""
    def drawText(self, rect, flags, text):
        region = 'tag' if rect.left() < 100 else 'title' if rect.center().y() < 31 else 'secondary'
        self.labels[region] = text
        return super().drawText(rect, flags, text)


def delegate_snapshot(view, index, item):
    delegate = view.itemDelegateForIndex(index)
    option = QStyleOptionViewItem()
    option.rect = QRect(0, 62, 1600, 62)
    image = QImage(1600, 124, QImage.Format_ARGB32)
    painter = RecordingPainter(image)
    painter.labels = {}
    try:
        delegate.paint(painter, option, index)
    finally:
        painter.end()

    def tooltip(y):
        pos = option.rect.topLeft() + QPoint(130, y)
        event = QHelpEvent(QEvent.ToolTip, pos, view.viewport().mapToGlobal(pos))
        with patch.object(QToolTip, 'showText') as show:
            if not delegate.helpEvent(event, view, option, index):
                raise AssertionError(f'Unhandled tooltip at {pos}')
            show.assert_called_once()
            return show.call_args.args[1]

    labels = painter.labels
    return RowSnapshot(labels['tag'], labels['title'], labels['secondary'], tooltip(18),
                       item.text(QAccessible.Text.Name), item.text(QAccessible.Text.Description), tooltip(43))


class HistoryHarness(QMainWindow, HistoryPage, CloudMixin):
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
        self._cloud_sig = _CloudSignals()
        self._cloud_rec_views = {}
        self.cloud = None
        self.page_widget = self._build_history_page()
        self.setCentralWidget(self.page_widget)

    def snapshot(self):
        rows = []
        if self.hist_bounded_view is not None:
            view = self.hist_bounded_view
            interface = QAccessible.queryAccessibleInterface(view)
            for i in range(view.model().rowCount()):
                index = view.model().index(i, 0)
                item = interface.child(i)
                rows.append(delegate_snapshot(view, index, item))
        else:
            for i in range(self.hist_list.count()):
                row = self.hist_list.itemAt(i).widget()
                if isinstance(row, (HistoryRow, ParseRow)):
                    title = row.findChild(ElidedLabel, 'rowLabel')
                    meta = row.findChild(ElidedLabel, 'meta')
                    rows.append(RowSnapshot(row.findChild(PlatformTag).name, title._full, meta._full,
                                            title.toolTip(), title.accessibleName(), meta.accessibleName(), meta.toolTip()))
        return rows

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

    def test_same_fixture_labels_tooltips_and_accessibility(self):
        # Qt only invalidates cached accessible children during row moves when active.
        self.addCleanup(QAccessible.setActive, QAccessible.isActive())
        QAccessible.setActive(True)
        db = History(os.path.join(self.tmp.name, 'parity.db'))
        self.addCleanup(db.conn.close)
        existing = os.path.join(self.tmp.name, 'example.mp4')
        with open(existing, 'wb') as f:
            f.write(b'fixture')
        missing = existing + '.missing'
        uploaded = existing + '.uploaded'
        states = {}
        files = {uploaded}
        cloud = SimpleNamespace(uploaded_info=files.__contains__, group_state=states.get)
        url = 'https://example.test/clip'
        db.add_parse(VIDEO, 'empty', '', '', '', '')
        db.add_record('empty', '', '', '', '', '', existing + '.untitled', 0)
        db.add_parse(VIDEO, 'clip', '', '', '', url, '01:13')
        share = db.add_parse(PAN, 'share', 'Original', 'PAN', '', url + '/share', '3 项')
        db.move_parses([share], db.create_section('收藏', kind=PAN))
        db.rename_parse(share, 'New <name>')
        for i, path in enumerate((missing, uploaded, existing, existing + '.failed')):
            rid = db.add_record(str(i), 'Original', 'Site', '', url, 'HD] [60', path, 2048)
            db.rename(rid, f'Renamed {i}')
            if i == 2:
                active = rid
                states[f'rec:{rid}'] = (gdrive.RUNNING, 42, 100, 0, 1, '')
            if i == 3:
                states[f'rec:{rid}'] = (gdrive.FAILED, 0, 100, 0, 1, 'error')
        # Keep relative times and ordering identical across the two renders.
        self.enterContext(patch('app.fmt.time.time', return_value=1700000000))
        for table in ('downloads', 'parses'):
            db.conn.execute(f'UPDATE {table} SET ts=1699999875 + id')
        db.conn.commit()
        pages = []
        for flag in ('0', '1'):
            os.environ['LD_BOUNDED_HISTORY'] = flag
            page = HistoryHarness(db)
            self.addCleanup(page.close)
            page.cloud = cloud
            page.resize(800, 700)
            page.show()
            pages.append(page)
        legacy, bounded = pages

        def compare(mode):
            for page in pages:
                page.hist_mode = mode
                self._load_first_page(page)
            self.assertEqual(legacy.snapshot(), bounded.snapshot())
            return bounded.snapshot()

        parses = compare('parses')
        self.assertEqual(parses[0], RowSnapshot('PAN', 'New <name>', '网盘分享  ·  3 项  ·  「收藏」分区  ·  2 分钟前',
                         f'<qt>New &lt;name&gt;<br>{url}/share<br>点击重新解析</qt>', 'New <name>',
                         '网盘分享  ·  3 项  ·  「收藏」分区  ·  2 分钟前', '网盘分享  ·  3 项  ·  「收藏」分区  ·  2 分钟前'))
        self.assertEqual(parses[1], RowSnapshot('未知', url, '视频  ·  01:13  ·  2 分钟前',
                         f'\n{url}\n点击重新解析', url, '视频  ·  01:13  ·  2 分钟前', '视频  ·  01:13  ·  2 分钟前'))
        downloads = compare('downloads')
        base = 'HD · 60  ·  2 KB  ·  2 分钟前  ·  '
        for blank in (parses[-1], downloads[-1]):
            self.assertEqual((blank.title, blank.accessible_name), ('', ''))
        self.assertEqual([r.secondary for r in downloads[:-1]], [base + tail for tail in (
            '文件已不在原位置  ·  云盘上传失败', '云盘 42%', '本地已删除  ·  已传到云盘', '文件已不在原位置')])
        self.assertEqual(downloads[1].tooltip, f'Renamed 2\n{existing}')
        self.assertEqual(downloads[3].tooltip, f'Renamed 0\n{missing}\n（文件已被移动或删除）')
        model = bounded.hist_bounded_model
        changed = []
        model.dataChanged.connect(lambda first, last: changed.append((first.row(), last.row())))
        group = f'rec:{active}'
        for state, expected in ((gdrive.QUEUED, '云盘等待上传'), (gdrive.FAILED, '云盘上传失败'),
                                (gdrive.DONE, '已传到云盘')):
            states[group] = (state, 0, 100, 0, 1, '')
            if state == gdrive.DONE:
                files.add(existing)
            legacy._cloud_refresh_rec(active)
            for _ in range(3):
                bounded._cloud_sig.changed.emit({'group': group})
            self.assertTrue(model._timer.isActive())
            model._timer.stop()
            model._flush_cloud()
            work, done = bounded.jobs[-1]
            with ThreadPoolExecutor(max_workers=1) as pool:
                done(pool.submit(work).result(timeout=10))
            self.assertEqual(legacy.snapshot(), bounded.snapshot())
            self.assertEqual(bounded.snapshot()[1].secondary, base + expected)
        self.assertEqual(changed, [(1, 1)] * 3)

        # A completion or retry can race a slow file probe on a different row.
        bounded._refresh_history()
        work, done = bounded.jobs[-1]
        snapshot = work()
        states[group] = (gdrive.RUNNING, 75, 100, 0, 1, '')
        bounded._cloud_sig.changed.emit({'group': group})
        done(snapshot)
        self.assertTrue(model._timer.isActive())
        model._timer.stop()
        model._flush_cloud()
        work, done = bounded.jobs[-1]
        done(work())
        self.assertEqual(bounded.snapshot()[1].secondary, base + '云盘 75%')

    def test_download_metadata_survives_paging_head_refresh(self):
        os.environ['LD_BOUNDED_HISTORY'] = '1'
        page = HistoryHarness(self.db)
        self.addCleanup(page.close)
        page.hist_mode = 'downloads'
        self._load_first_page(page)
        self._load_next_page(page)
        for i in (0, 149, 150, 299):
            index = page.hist_bounded_model.index(i, 0)
            self.assertIn('文件已不在原位置', index.data(Qt.AccessibleDescriptionRole))
            self.assertIn('（文件已被移动或删除）', index.data(Qt.ToolTipRole))

    def test_retained_download_rechecked_on_page_three_and_return(self):
        os.environ['LD_BOUNDED_HISTORY'] = '1'
        page = HistoryHarness(self.db)
        self.addCleanup(page.close)
        page.hist_mode = 'downloads'
        page.resize(800, 500)
        page.show()
        path = os.path.join(self.tmp.name, 'retained.mp4')
        with open(path, 'wb') as f:
            f.write(b'test')
        self.db.conn.execute('UPDATE downloads SET ts=?, filepath=? WHERE id=?',
                             (1700000000, path, self.rows[200]['id']))
        self.db.conn.execute('UPDATE downloads SET ts=?', (1700000000,))
        self.db.conn.commit()
        clock = self.enterContext(patch('app.fmt.time.time', return_value=1700000000))
        self._load_first_page(page)
        self._load_next_page(page)
        model = page.hist_bounded_model
        index = model.index(200, 0)
        self.assertTrue(index.data(Qt.UserRole)['exists'])
        self.assertIn('刚刚', index.data(Qt.AccessibleDescriptionRole))
        os.remove(path)
        clock.return_value += 130

        def run_background():
            work, done = page.jobs[-1]
            with ThreadPoolExecutor(max_workers=1) as pool:
                result = pool.submit(work).result(timeout=10)
            with patch('app.history_bounded.os.path.exists', side_effect=AssertionError('UI probe')):
                done(result)

        page._load_more_bounded_history()
        run_background()
        self.assertEqual(model.rowCount(), 450)
        self.assertIn('2 分钟前  ·  文件已不在原位置', index.data(Qt.AccessibleDescriptionRole))
        self.assertIn('（文件已被移动或删除）', index.data(Qt.ToolTipRole))

        clock.return_value += 120
        page.cloud = SimpleNamespace(uploaded_info=lambda p: p == path, group_state=lambda group: None)
        page.hist_bounded_view.scrollTo(index, QListView.PositionAtTop)
        self.assertTrue(model._visible_timer.isActive())
        model._visible_timer.stop()
        model._refresh_visible()
        run_background()
        self.assertIn('4 分钟前  ·  本地已删除  ·  已传到云盘', index.data(Qt.AccessibleDescriptionRole))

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

    def test_scroll_during_download_switch_and_retry_after_read_error(self):
        os.environ['LD_BOUNDED_HISTORY'] = '1'
        self.db.conn.execute('DELETE FROM parses WHERE id > 181')
        self.db.conn.execute('DELETE FROM downloads WHERE id > 400')
        self.db.conn.commit()
        page = HistoryHarness(self.db)
        self.addCleanup(page.close)
        self._load_first_page(page)
        page.hist_mode = 'downloads'
        page._refresh_history(reset=True)
        work, done = page.jobs[-1]
        queued = len(page.jobs)
        bar = page.hist_bounded_view.verticalScrollBar()
        page._bounded_history_scrolled(bar.maximum())
        self.assertEqual(len(page.jobs), queued)
        self.assertFalse(page._hist_bounded_loading)
        done(work())
        self.assertEqual(page.hist_bounded_model.rowCount(), 150)
        cursor = page._hist_bounded_cursor

        with patch.object(self.db, 'recent', side_effect=OSError('read failed')), self.assertLogs('app', 'WARNING'):
            self._load_next_page(page)
        self.assertFalse(page._hist_bounded_loading)
        self.assertEqual(page._hist_bounded_cursor, cursor)
        page._bounded_history_scrolled(bar.maximum())
        work, done = page.jobs[-1]
        done(work())
        self.assertEqual(page.hist_bounded_model.rowCount(), 300)
        self._load_next_page(page)
        self.assertEqual(page.hist_bounded_model.rows[-1]['id'], self.db.recent(limit=400)[-1]['id'])
        self.assertEqual(page.hist_bounded_model.rowCount(), 400)
        self.assertFalse(page._hist_bounded_has_more)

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
