"""Headless bounded-history coverage using a disposable SQLite fixture."""
import itertools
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

from PySide6.QtCore import QEvent, QObject, QPoint, QPointF, QRect, Qt
from PySide6.QtGui import QAccessible, QEnterEvent, QHelpEvent, QImage, QMouseEvent, QPainter, QShortcut, QWheelEvent
from PySide6.QtTest import QTest
from PySide6.QtWidgets import QApplication, QListView, QMainWindow, QHBoxLayout, QLabel, QStyleOptionViewItem, QToolTip, QVBoxLayout

from app import gdrive
from app.cloud_ui import CloudMixin, _CloudSignals
from app.history import History, PAN, VIDEO
from app.history_rows import HistoryRow, ParseRow
from app.ui import PlatformTag
from app.widgets import ElidedLabel
from app.history_bounded import HistoryDelegate, HistoryModel, enabled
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


class RecordingMenu:
    def __init__(self):
        self.items = []

    def addAction(self, *args):
        name = args[1] if len(args) > 1 else args[0]
        item = {'kind': 'action', 'name': name, 'enabled': True}
        self.items.append(item)
        return SimpleNamespace(setEnabled=lambda value: item.update(enabled=value))

    def addMenu(self, _icon, name):
        child = RecordingMenu()
        self.items.append({'kind': 'menu', 'name': name, 'items': child.items})
        return child

    def addSeparator(self):
        self.items.append({'kind': 'separator'})

    def exec(self, _pos):
        pass

    def snapshot(self):
        return [(item['kind'], item.get('name'), item.get('enabled'),
                 item.get('items')) for item in self.items]


def action_snapshot(actions):
    return [(tip, button.isEnabled(), button.toolTip(), button.accessibleName())
            for tip, button in actions.buttons.items()]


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
        self.hist_targets, self.hist_selected = {}, set()
        self._hist_bounded_cursor = None
        self._hist_bounded_has_more = False
        self._hist_bounded_loading = False
        self.page, self.applied, self.jobs = 'history', [], []
        self.notifications = []
        self.library_covers = None
        self._cloud_sig = _CloudSignals()
        self._cloud_rec_views = {}
        self.cloud = None
        self.thumbs = SimpleNamespace(raw_data=lambda _url: None, _download=lambda *_args: b'')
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

    def _empty_state(self, title, sub):
        w = clear_widget(); w.setObjectName('emptyState'); layout = QVBoxLayout(w)
        w.texts = (title, sub)
        for text in w.texts: layout.addWidget(QLabel(text))
        return w
    def _page_header(self, title, right_widgets=(), sub=None):
        w = clear_widget(); layout = QVBoxLayout(w); row = QHBoxLayout()
        row.addWidget(QLabel(title)); row.addStretch(1)
        for widget in right_widgets: row.addWidget(widget)
        layout.addLayout(row)
        if sub is not None: layout.addWidget(sub)
        return w
    def _bg(self, work, done=None, what=''):
        self.jobs.append((work, done))
    def notify(self, *args): self.notifications.append(args)
    def _submit_text(self, text, callback, preserve=False): self.submitted = text
    def _reparse_record(self, row): self.context_row = row
    def _reparse_url(self, url, renew=False): self.context_url = url
    def _parse_menu(self, row, pos): self.context_row = row
    def _open_recent(self, row): os.startfile(row['filepath'])
    def reveal(self, path, inside=False): pass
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
                         f'<qt>New &lt;name&gt;<br>{url}/share<br>点击解析</qt>', 'New <name>',
                         '网盘分享  ·  3 项  ·  「收藏」分区  ·  2 分钟前', '网盘分享  ·  3 项  ·  「收藏」分区  ·  2 分钟前'))
        self.assertEqual(parses[1], RowSnapshot('未知', url, '视频  ·  01:13  ·  2 分钟前',
                         f'\n{url}\n点击解析', url, '视频  ·  01:13  ·  2 分钟前', '视频  ·  01:13  ·  2 分钟前'))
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

    def test_same_fixture_actions_activation_shortcut_scope_and_menus(self):
        from apple.macos.adapters import player

        self.addCleanup(QAccessible.setActive, QAccessible.isActive())
        QAccessible.setActive(True)
        db = History(os.path.join(self.tmp.name, 'actions.db'))
        self.addCleanup(db.conn.close)
        existing = os.path.join(self.tmp.name, 'actions.mp4')
        with open(existing, 'wb') as f:
            f.write(b'fixture')
        missing = existing + '.missing'
        db.add_record('existing', 'Existing video', 'Site', '', 'https://example.test/video', '1080p', existing, 12)
        db.add_record('missing', 'Missing video', 'Site', '', 'https://example.test/missing', '720p', missing, 0)
        parse_id = db.add_parse(PAN, 'share', 'Cloud share', 'PAN', '', 'https://example.test/share', '1 项')
        section_id = db.create_section('收藏', kind=PAN)
        db.move_parses([parse_id], section_id)

        class PlayerHarness(HistoryHarness):
            pass

        pages = []
        cloud = SimpleNamespace(uploaded_info=lambda _path: False, group_state=lambda _group: None)
        with patch.object(sys, 'platform', 'darwin'), patch.dict(os.environ, {'LD_MAC_PLAYER': '1'}):
            player.install(PlayerHarness)
            for flag in ('0', '1'):
                os.environ['LD_BOUNDED_HISTORY'] = flag
                page = PlayerHarness(db)
                self.addCleanup(page.close)
                page.cloud = cloud
                page.resize(900, 700)
                page.show()
                pages.append(page)
            legacy, bounded = pages

            for page in pages:
                page.hist_mode = 'downloads'
                self._load_first_page(page)

            def download_widgets(page, path):
                if page.hist_bounded_view is not None:
                    index = next(page.hist_bounded_model.index(i, 0)
                                 for i, row in enumerate(page.hist_bounded_model.rows) if row['filepath'] == path)
                    page.hist_bounded_view.show_actions_for(index)
                    return page.hist_bounded_view, index, page.hist_bounded_view._action_widget
                row = next(page.hist_list.itemAt(i).widget() for i in range(page.hist_list.count())
                           if isinstance(page.hist_list.itemAt(i).widget(), HistoryRow) and
                           page.hist_list.itemAt(i).widget().h['filepath'] == path)
                return row, None, row.ops

            legacy_existing, _, legacy_existing_actions = download_widgets(legacy, existing)
            bounded_existing, existing_index, bounded_existing_actions = download_widgets(bounded, existing)
            self.assertEqual(action_snapshot(legacy_existing_actions), action_snapshot(bounded_existing_actions))
            self.assertTrue(legacy_existing_actions.buttons['打开'].isEnabled())
            legacy_missing, _, legacy_missing_actions = download_widgets(legacy, missing)
            bounded_missing, _, bounded_missing_actions = download_widgets(bounded, missing)
            self.assertEqual(action_snapshot(legacy_missing_actions), action_snapshot(bounded_missing_actions))
            for label_text in ('打开', '打开所在文件夹'):
                self.assertFalse(legacy_missing_actions.buttons[label_text].isEnabled())
                self.assertFalse(bounded_missing_actions.buttons[label_text].isEnabled())

            # Exercise the actual hover route for the bounded viewport and the legacy row.
            legacy.hide()
            bounded.show()
            self.app.processEvents()
            view = bounded.hist_bounded_view
            view.hide_actions()
            actions = None
            for dx in range(4):
                # Offscreen windows overlap. Deliver each move to this viewport explicitly.
                pos = view.visualRect(existing_index).center() + QPoint(dx, 0)
                event = QMouseEvent(QEvent.MouseMove, QPointF(pos), QPointF(view.viewport().mapToGlobal(pos)),
                                    Qt.NoButton, Qt.NoButton, Qt.NoModifier)
                QApplication.sendEvent(view.viewport(), event)
                self.app.processEvents()
                self.assertTrue(view._action_strip.isVisible())
                if actions is None:
                    actions = view._action_widget
                self.assertIs(view._action_widget, actions)
                self._assert_hit_areas(view, existing_index)
            open_button = actions.buttons['打开']
            self.assertEqual(open_button.toolTip(), '打开')
            QTest.mouseMove(open_button, open_button.rect().center())
            QTest.qWait(150)
            self.assertTrue(bounded.hist_bounded_view._action_strip.isVisible())
            legacy.show()
            bounded.hide()
            self.app.processEvents()
            legacy_existing.setFocus()
            legacy_existing.enterEvent(QEnterEvent(QPointF(1, 1), QPointF(1, 1), QPointF(1, 1)))
            self.assertTrue(legacy_existing.ops.isVisible())

            # Single click reparses both parse rows and copying confirms the action.
            for page in pages:
                page.hist_mode = 'parses'
                self._load_first_page(page)
            legacy_parse = next(legacy.hist_list.itemAt(i).widget() for i in range(legacy.hist_list.count())
                                if isinstance(legacy.hist_list.itemAt(i).widget(), ParseRow))
            bounded_parse_index = bounded.hist_bounded_model.index(0, 0)
            bounded.hist_bounded_view.show_actions_for(bounded_parse_index)
            self.assertEqual(action_snapshot(legacy_parse.ops), action_snapshot(bounded.hist_bounded_view._action_widget))
            legacy_copy = legacy_parse.ops.buttons['复制链接']
            QTest.mouseClick(legacy_copy, Qt.MouseButton.LeftButton, pos=legacy_copy.rect().center())
            self.assertEqual(QApplication.clipboard().text(), 'https://example.test/share')
            self.assertEqual(legacy.notifications[-1][0], '已复制链接')
            bounded_copy = bounded.hist_bounded_view._action_widget.buttons['复制链接']
            QTest.mouseClick(bounded_copy, Qt.MouseButton.LeftButton, pos=bounded_copy.rect().center())
            self.assertEqual(QApplication.clipboard().text(), 'https://example.test/share')
            self.assertEqual(bounded.notifications[-1][0], '已复制链接')
            legacy.context_row = None
            QTest.mouseClick(legacy_parse, Qt.MouseButton.LeftButton, pos=legacy_parse.rect().center())
            self.assertEqual(legacy.context_row['id'], parse_id)
            bounded.context_row = None
            QTest.mouseClick(bounded.hist_bounded_view.viewport(), Qt.MouseButton.LeftButton,
                             pos=bounded.hist_bounded_view.visualRect(bounded_parse_index).center())
            self.assertEqual(bounded.context_row['id'], parse_id)

            # Downloads open on double click. Action availability uses the same missing-file state.
            for page in pages:
                page.hist_mode = 'downloads'
                self._load_first_page(page)
            legacy_existing, _, _ = download_widgets(legacy, existing)
            bounded_existing, existing_index, _ = download_widgets(bounded, existing)
            with patch('app.history_rows.os.startfile', create=True) as open_file:
                QTest.mouseDClick(legacy_existing, Qt.MouseButton.LeftButton, pos=legacy_existing.rect().center())
                QTest.mouseClick(bounded.hist_bounded_view.viewport(), Qt.MouseButton.LeftButton,
                                 pos=bounded.hist_bounded_view.visualRect(existing_index).center())
                QTest.mouseDClick(bounded.hist_bounded_view.viewport(), Qt.MouseButton.LeftButton,
                                  pos=bounded.hist_bounded_view.visualRect(existing_index).center())
                self.assertEqual(open_file.call_count, 2)
                self.assertEqual(open_file.call_args.args[0], existing)

            for page in pages:
                shortcut, = page.findChildren(QShortcut)
                target = page.hist_bounded_view if page.hist_bounded_view is not None else page.hist_scroll
                self.assertIs(shortcut.parent(), target)
                self.assertEqual(shortcut.context(), Qt.ShortcutContext.WidgetWithChildrenShortcut)
            with patch.object(HistoryHarness, 'reveal') as reveal:
                legacy_existing.setFocus()
                legacy._reveal_history_download()
                self.assertEqual(reveal.call_args.args[0], existing)
                bounded.hist_bounded_view.setCurrentIndex(existing_index)
                bounded.hist_bounded_view.selectionModel().select(
                    existing_index, bounded.hist_bounded_view.selectionModel().SelectionFlag.Select |
                    bounded.hist_bounded_view.selectionModel().SelectionFlag.Rows)
                bounded._reveal_history_download()
                self.assertEqual(reveal.call_count, 2)

            # The real menu builders are compared with Play enabled and comments available.
            for page in pages:
                page.cloud_record_menu = lambda menu, _row: menu.addAction(None, '云盘操作')
            menus = []
            with patch('app.history_page.ui.popup_menu', side_effect=lambda *_args: menus.append(RecordingMenu()) or menus[-1]), \
                    patch('app.history_page.comments.supported', return_value=True):
                for page in pages:
                    page.hist_mode = 'downloads'
                    self._load_first_page(page)
                    download_row = (next(row for row in page.hist_bounded_model.rows if row.get('filepath') == existing)
                                    if page.hist_bounded_view is not None else
                                    next(page.hist_list.itemAt(i).widget().h for i in range(page.hist_list.count())
                                         if isinstance(page.hist_list.itemAt(i).widget(), HistoryRow) and
                                         page.hist_list.itemAt(i).widget().h['filepath'] == existing))
                    page._item_menu(download_row, QPoint())
                    page.hist_mode = 'parses'
                    self._load_first_page(page)
                    parse_row = (next(row for row in page.hist_bounded_model.rows if row.get('kind') == PAN)
                                 if page.hist_bounded_view is not None else
                                 next(page.hist_list.itemAt(i).widget().rec for i in range(page.hist_list.count())
                                      if isinstance(page.hist_list.itemAt(i).widget(), ParseRow)))
                    HistoryPage._parse_menu(page, parse_row, QPoint())
                    self.assertEqual(len(menus), 2 * (pages.index(page) + 1))
            self.assertEqual(menus[0].snapshot(), menus[2].snapshot())
            self.assertEqual(menus[1].snapshot(), menus[3].snapshot())
            self.assertEqual([item[1] for item in menus[0].snapshot()[:2]], ['播放', '打开'])
            self.assertIn('抓取评论…', [item[1] for item in menus[0].snapshot()])
            self.assertIn('移至分区', [item[1] for item in menus[1].snapshot()])

            # The comparison must notice a rendered mismatch, even when both models still have the same row IDs.
            legacy.hist_mode = bounded.hist_mode = 'parses'
            expected_render = legacy.snapshot()
            self.assertEqual(expected_render, bounded.snapshot())
            bounded_row = bounded.hist_bounded_model.rows[0]
            description = bounded_row['_description']
            bounded_row['_description'] = description._replace(secondary=description.secondary + ' altered')
            self.assertNotEqual(expected_render, bounded.snapshot())
            bounded_row['_description'] = description

    def _assert_hit_areas(self, view, index):
        for button in view._action_widget.buttons.values():
            rect = button.rect().translated(button.mapTo(view.viewport(), QPoint()))
            self.assertEqual((rect.width(), rect.height()), (30, 30))
            self.assertTrue(view.visualRect(index).contains(rect), (rect, view.visualRect(index)))
            for point in (rect.topLeft(), rect.center(), rect.bottomRight()):
                self.assertIs(view.viewport().childAt(point), button)

    def test_upload_ticks_preserve_hover_and_held_click(self):
        os.environ['LD_BOUNDED_HISTORY'] = '1'
        page = HistoryHarness(self.db)
        self.addCleanup(page.close)
        states = {}
        page.cloud = SimpleNamespace(uploaded_info=lambda path: False, group_state=states.get)
        page.hist_mode = 'downloads'
        page.resize(900, 700)
        page.show()
        self._load_first_page(page)
        view, model = page.hist_bounded_view, page.hist_bounded_model
        index = model.index(0, 0)
        row = model.rows[0]
        group = f"rec:{row['id']}"
        view.show_actions_for(index)
        actions = view._action_widget

        def tick(percent):
            states[group] = (gdrive.RUNNING, percent, 100, 0, 1, '')
            page._cloud_sig.changed.emit({'group': group})
            model._timer.stop()
            model._flush_cloud()
            work, done = page.jobs[-1]
            done(work())
            self.assertEqual(model.rows[0]['_progress'], f'{percent}%')
            self.assertIs(view._action_widget, actions)
            self.assertTrue(view._action_strip.isVisible())

        tick(10)
        button = actions.buttons['重新解析']
        QTest.mousePress(button, Qt.LeftButton)
        tick(20)
        QTest.mouseRelease(button, Qt.LeftButton)
        self.assertEqual(page.context_url, row['url'])
        for change in ({'exists': not row['exists']}, {'id': row['id'] + 1}):
            view.show_actions_for(index)
            old = view._action_widget.buttons['重新解析']
            page.context_url = None
            QTest.mousePress(old, Qt.LeftButton)
            model.rows[0].update(change)
            model.dataChanged.emit(index, index)
            self.assertTrue(view._action_strip.isHidden())
            QTest.mouseRelease(old, Qt.LeftButton)
            old.clicked.emit()
            self.assertIsNone(page.context_url)

    def test_same_parse_replacement_keeps_delete_target(self):
        os.environ['LD_BOUNDED_HISTORY'] = '1'
        page = HistoryHarness(self.db)
        self.addCleanup(page.close)
        page.resize(900, 700)
        page.show()
        self._load_first_page(page)
        view, model = page.hist_bounded_view, page.hist_bounded_model
        index = model.index(0, 0)
        view.show_actions_for(index)
        trash = view._action_widget.buttons['删除这条记录']
        with patch.object(page, '_delete_parse') as delete, patch.object(page, '_reparse_record') as reparse:
            QTest.mousePress(trash, Qt.LeftButton)
            model.rows[0] = dict(model.rows[0])
            model.dataChanged.emit(index, index)
            QTest.mouseRelease(trash, Qt.LeftButton)
            delete.assert_called_once_with(model.rows[0])
            reparse.assert_not_called()

    def _hover_legacy_row(self, page):
        row = page.hist_list.itemAt(0).widget()
        QApplication.sendEvent(row, QEnterEvent(QPointF(1, 1), QPointF(1, 1), QPointF(1, 1)))
        self.app.processEvents()
        return row

    def _click_at(self, widget, pos, at, press=QEvent.MouseButtonPress, hold=0):
        """Click with an explicit input time; QTest spaces its own clicks out past the double-click interval."""
        for kind, held, when in ((press, Qt.LeftButton, at), (QEvent.MouseButtonRelease, Qt.NoButton, at + hold)):
            event = QMouseEvent(kind, QPointF(pos), QPointF(widget.mapToGlobal(pos)),
                                Qt.LeftButton, held, Qt.NoModifier)
            event.setTimestamp(when)
            QApplication.sendEvent(widget, event)

    def _click_under(self, page, area, pos, at, hold=0):
        """Move 1 px and click whatever widget is now under the pointer."""
        # sendEvent, not QTest.mouseMove: Qt drops a move to where the pointer already is.
        point = QPointF(pos + QPoint(1, 0))
        QApplication.sendEvent(area, QMouseEvent(QEvent.MouseMove, point, QPointF(area.mapToGlobal(pos)),
                                                 Qt.NoButton, Qt.NoButton, Qt.NoModifier))
        self.app.processEvents()
        if page.hist_bounded_view is None:
            self._hover_legacy_row(page)
        target = area.childAt(pos + QPoint(1, 0)) or area
        self._click_at(target, target.mapFrom(area, pos + QPoint(1, 0)), at, hold=hold)

    def _finish_jobs(self, page):
        while page.jobs:
            work, done = page.jobs.pop(0)
            done(work())
        self.app.processEvents()

    def _double_click_trash(self, mode, bounded, move=True, show_more=False):
        if bounded:
            os.environ['LD_BOUNDED_HISTORY'] = '1'
        else:
            os.environ['LD_BOUNDED_HISTORY'] = '0'
        page = HistoryHarness(self.db)
        self.addCleanup(page.close)
        page.rows = {}
        page.cloud = SimpleNamespace(uploaded_info=lambda path: False, group_state=lambda group: None)
        page.cloud_uploaded = lambda path: False
        page.cloud_watch_record = lambda *args: None
        page.hist_mode = mode
        followed = []
        page._reparse_record = page._reparse_url = followed.append
        self.enterContext(patch('app.history_page.os.startfile', create=True, side_effect=followed.append))
        self.enterContext(patch('app.history_page.os.path.exists', return_value=True))
        page.resize(900, 700)
        page.show()
        page._refresh_history(reset=True)
        self._finish_jobs(page)
        if show_more:
            page._more_history()
            self._finish_jobs(page)
            self.assertEqual(sum(isinstance(page.hist_list.itemAt(i).widget(), (HistoryRow, ParseRow))
                                 for i in range(page.hist_list.count())), 450)

        def trash_under_first_row():
            self.app.processEvents()          # settle first-show layout before hovering
            if bounded:
                view = page.hist_bounded_view
                view.show_actions_for(view.model().index(0, 0))
                self.app.processEvents()
                area, buttons = view.viewport(), view._action_widget.buttons
            else:
                row = self._hover_legacy_row(page)
                area, buttons = page.hist_scroll.viewport(), row.ops.buttons
            button = next(b for tip, b in buttons.items() if tip.startswith('删除'))
            return area, button, button.mapTo(area, button.rect().center())

        def count():
            return self.db.count(kind=VIDEO) if mode == 'downloads' else self.db.parse_count()

        before = count()
        area, button, pos = trash_under_first_row()
        interval = QApplication.doubleClickInterval()
        self._click_at(button, button.rect().center(), 10000)
        self._finish_jobs(page)
        # Rebuilding a long legacy list can hold the second click back past the interval.
        QTest.qWait(interval + 50)
        second, hold = 10000 + interval - 10, 110      # just a double-click to Qt, though released past the interval
        if move:
            self._click_under(page, area, pos, second, hold)
        else:
            target = area.childAt(pos) or area          # no hover, so this is the row itself
            at = target.mapFrom(area, pos)
            self._click_at(target, at, second, hold=hold)
            self._click_at(target, at, second, QEvent.MouseButtonDblClick, hold)
        self._finish_jobs(page)
        self.assertEqual(count(), before - 1)
        self.assertEqual(followed, [], 'the second click must not act on the next row')

        # A later, separate click on the same spot still deletes.
        _, button, _ = trash_under_first_row()
        self._click_at(button, button.rect().center(), 10000 + interval + 50)
        self._finish_jobs(page)
        self.assertEqual(count(), before - 2)
        page.close()

    def test_double_click_on_trash_deletes_one_record(self):
        for bounded in (True, False):
            for mode in ('parses', 'downloads'):
                for move in (True, False):
                    with self.subTest(bounded=bounded, mode=mode, move=move):
                        self._double_click_trash(mode, bounded, move)

    def test_a_real_double_click_on_trash_does_not_open_the_next_row(self):
        # Through the window, so Qt itself turns the second click into a double-click: the list view forwards
        # it to mousePressEvent as a new press with no timestamp.
        os.environ['LD_BOUNDED_HISTORY'] = '1'
        page = HistoryHarness(self.db)
        self.addCleanup(page.close)
        followed, activated = [], []
        page._reparse_record = followed.append
        page.rows = {}
        page.resize(900, 700)
        page.show()
        self._load_first_page(page)
        view = page.hist_bounded_view
        view.doubleClicked.connect(activated.append)

        def click(pos, double=False):
            send = QTest.mouseDClick if double else QTest.mouseClick
            send(page.windowHandle(), Qt.LeftButton, Qt.NoModifier, pos)
            self._finish_jobs(page)

        view.show_actions_for(view.model().index(0, 0))
        self.app.processEvents()
        button = next(b for tip, b in view._action_widget.buttons.items() if tip.startswith('删除'))
        spot = button.mapTo(page, button.rect().center())
        before = self.db.parse_count()
        click(spot, double=True)
        self.assertEqual((self.db.parse_count(), followed), (before - 1, []))

        # A pause later the same spot deletes again, and a double-click elsewhere on a row works as before.
        QTest.qWait(1000)
        view.show_actions_for(view.model().index(0, 0))
        self.app.processEvents()
        click(spot)
        self.assertEqual((self.db.parse_count(), followed), (before - 2, []))
        second = view.model().rows[1]['id']
        row = view.visualRect(view.model().index(1, 0))
        QTest.qWait(1000)
        activated.clear()
        click(view.viewport().mapTo(page, QPoint(row.left() + 60, row.center().y())), double=True)
        self.assertEqual([r['id'] for r in followed][:1], [second])
        self.assertEqual(len(activated), 1)

    def test_double_click_on_trash_in_a_long_legacy_list(self):
        for mode in ('parses', 'downloads'):
            with self.subTest(mode=mode):
                self._double_click_trash(mode, False, show_more=True)

    def test_right_click_keeps_multi_selection(self):
        os.environ['LD_BOUNDED_HISTORY'] = '1'
        page = HistoryHarness(self.db)
        self.addCleanup(page.close)
        page.resize(900, 700)
        page.show()
        self._load_first_page(page)
        view = page.hist_bounded_view
        page._pick_history(True)

        def centre(row):
            return view.visualRect(view.model().index(row, 0)).center()

        QTest.mouseClick(view.viewport(), Qt.LeftButton, pos=centre(0))
        QTest.mouseClick(view.viewport(), Qt.LeftButton, Qt.ControlModifier, centre(1))
        picked = set(page.hist_selected)
        self.assertEqual(len(picked), 2)
        for row in (3, 0):
            QTest.mousePress(view.viewport(), Qt.RightButton, pos=centre(row))
            QTest.mouseMove(view.viewport(), centre(row + 1))
            QTest.mouseRelease(view.viewport(), Qt.RightButton, pos=centre(row + 1))
            self.assertEqual(page.hist_selected, picked)
        self.assertEqual({i.data(Qt.ItemDataRole.UserRole)['id'] for i in view.selectionModel().selectedRows()},
                         picked)

    def _picking_page(self):
        os.environ['LD_BOUNDED_HISTORY'] = '1'
        page = HistoryHarness(self.db)
        self.addCleanup(page.close)
        page.resize(900, 700)
        page.show()
        page.rows = {}
        self._load_first_page(page)
        return page

    def _picked_urls(self, page):
        page.submitted = ''
        page._send_history()
        return page.submitted.splitlines()

    def test_rows_clicked_before_picking_are_not_picked(self):
        page = self._picking_page()
        view, model = page.hist_bounded_view, page.hist_bounded_model
        view.setCurrentIndex(model.index(0, 0))          # what a click or a right-click leaves behind
        page._pick_history(True)
        self.assertEqual((page.hist_selected, page.hist_send.text()), (set(), '全部解析'))      # nothing picked: the button means all
        QTest.mouseClick(view.viewport(), Qt.LeftButton, pos=view.visualRect(model.index(2, 0)).center())
        self.assertEqual(self._picked_urls(page), [model.rows[2]['url']])

    def test_click_toggles_and_drag_does_not_sweep_rows(self):
        page = self._picking_page()
        page._pick_history(True)
        view, model = page.hist_bounded_view, page.hist_bounded_model

        def centre(row):
            return view.visualRect(model.index(row, 0)).center()

        QTest.mouseClick(view.viewport(), Qt.LeftButton, pos=centre(0))
        QTest.mouseClick(view.viewport(), Qt.LeftButton, pos=centre(1))
        self.assertEqual(page.hist_selected, {model.rows[0]['id'], model.rows[1]['id']})
        QTest.mouseClick(view.viewport(), Qt.LeftButton, pos=centre(0))
        self.assertEqual(page.hist_selected, {model.rows[1]['id']})
        QTest.mousePress(view.viewport(), Qt.LeftButton, pos=centre(3))
        for row in (4, 5):
            move = QMouseEvent(QEvent.MouseMove, QPointF(centre(row)), QPointF(view.viewport().mapToGlobal(centre(row))),
                               Qt.NoButton, Qt.LeftButton, Qt.NoModifier)
            QApplication.sendEvent(view.viewport(), move)
        QTest.mouseRelease(view.viewport(), Qt.LeftButton, pos=centre(5))
        self.assertEqual(page.hist_selected, {model.rows[1]['id'], model.rows[3]['id']})

    def test_removing_the_current_row_picks_nothing_else(self):
        page = self._picking_page()
        page._pick_history(True)
        view, model = page.hist_bounded_view, page.hist_bounded_model
        QTest.mouseClick(view.viewport(), Qt.LeftButton, pos=view.visualRect(model.index(2, 0)).center())
        self.assertEqual(view.currentIndex().row(), 2)
        page._delete_parse(model.rows[2])
        self.assertEqual((view.selectionModel().selectedRows(), page.hist_selected), ([], set()))
        self.assertEqual(page.hist_send.text(), '全部解析')

    def test_refresh_keeps_picks_from_older_pages(self):
        page = self._picking_page()
        page._pick_history(True)
        model = page.hist_bounded_model
        self._load_next_page(page)
        older = model.rows[200]
        page._reselect_history({older['id']})
        page._pick_count()
        self.db.add_parse('video', 'brand-new', 'Added meanwhile', 'test', '', 'https://example.test/new', '')
        self._load_first_page(page, reset=False)
        self.assertEqual(model.rows[0]['url'], 'https://example.test/new')
        self.assertEqual(page.hist_selected, {older['id']})
        self.assertEqual(self._picked_urls(page), [older['url']])

    def test_next_page_keeps_picks_on_rows_that_moved(self):
        page = self._picking_page()
        page._pick_history(True)
        model = page.hist_bounded_model
        moved = model.rows[20]
        page._reselect_history({moved['id']})
        page._pick_count()
        with self.db._lock:
            self.db.conn.execute('UPDATE parses SET ts=ts+1000 WHERE id=?', (moved['id'],))
            self.db.conn.commit()
        self._load_next_page(page)
        self.assertEqual(model.rows[0]['id'], moved['id'])
        self.assertEqual(self._picked_urls(page), [moved['url']])

    def test_records_moved_or_renamed_away_leave_the_list_and_the_picks(self):
        for mode in ('parses', 'downloads'):
            with self.subTest(mode=mode):
                kind = PAN if mode == 'parses' else VIDEO
                table, move = (('parses', self.db.move_parses) if mode == 'parses' else ('downloads', self.db.move))
                here, there = self.db.create_section('here', kind=kind), self.db.create_section('there', kind=kind)
                with self.db._lock:
                    self.db.conn.execute(f'UPDATE {table} SET kind=?', (kind,))
                    self.db.conn.commit()
                move([row[0] for row in self.db.conn.execute(f'SELECT id FROM {table}').fetchall()], here)
                os.environ['LD_BOUNDED_HISTORY'] = '1'
                page = HistoryHarness(self.db)
                self.addCleanup(page.close)
                page.hist_mode, page.hist_section = mode, here
                self._load_first_page(page)
                self._load_next_page(page)
                model = page.hist_bounded_model
                ids = [row['id'] for row in model.rows]
                self.assertEqual(len(ids), 300)
                if mode == 'parses':
                    page._pick_history(True)
                    page._reselect_history({ids[3], ids[4], ids[200], ids[201]})
                    page._pick_count()
                # One from the first page and one from an older page, then the refresh the move triggers.
                move([ids[3], ids[200]], there)
                self._load_first_page(page, reset=False)
                self.assertFalse({ids[3], ids[200]} & {row['id'] for row in model.rows})
                if mode == 'parses':
                    self.assertEqual(page.hist_selected, {ids[4], ids[201]})
                    self.assertEqual(page.hist_send.text(), '解析（2）')
                    # The next page read drops them too.
                    move([ids[201]], there)
                    self._load_next_page(page)
                    self.assertEqual(page.hist_selected, {ids[4]})
                    self.assertEqual(len(self._picked_urls(page)), 1)

    def test_renamed_out_of_the_search_leaves_the_picks(self):
        page = self._picking_page()
        page.hist_search.setText('History row')
        self._load_first_page(page)
        page._pick_history(True)
        first, second = page.hist_bounded_model.rows[:2]
        page._reselect_history({first['id'], second['id']})
        page._pick_count()
        self.db.rename_parse(first['id'], 'Elsewhere')
        with self.db._lock:
            self.db.conn.execute("UPDATE parses SET title='x', url='x' WHERE id=?", (first['id'],))
            self.db.conn.commit()
        self._load_first_page(page, reset=False)
        self.assertEqual(self._picked_urls(page), [second['url']])

    def test_picking_outlines_the_current_row_for_the_keyboard_only(self):
        page = self._picking_page()
        page._pick_history(True)
        view, model = page.hist_bounded_view, page.hist_bounded_model
        page.activateWindow()

        def outline(row):
            rect = view.visualRect(model.index(row, 0))
            return view.viewport().grab().toImage().pixelColor(rect.center().x(), rect.top() + 1)

        plain = outline(5)
        QTest.mouseClick(view.viewport(), Qt.LeftButton, pos=view.visualRect(model.index(1, 0)).center())
        view.setFocus()
        self.assertEqual(outline(1), outline(5))        # a mouse click looks as it did in the old list
        picked = set(page.hist_selected)
        QTest.keyClick(view, Qt.Key_Down)
        self.app.processEvents()
        self.assertEqual(view.currentIndex().row(), 2)
        self.assertNotEqual(outline(2), plain)
        self.assertEqual(page.hist_selected, picked)    # moving alone picks nothing

    def test_current_row_from_an_older_page_survives_a_refresh(self):
        page = self._picking_page()
        page._pick_history(True)
        self._load_next_page(page)
        model, view = page.hist_bounded_model, page.hist_bounded_view
        page._reselect_history({model.rows[0]['id']})
        page._pick_count()
        current = model.rows[200]['id']
        view.setCurrentIndex(model.index(200, 0))
        self.db.add_parse('video', 'brand-new', 'Added meanwhile', 'test', '', 'https://example.test/new', '')
        self._load_first_page(page, reset=False)
        self.assertEqual(model.rows[view.currentIndex().row()]['id'], current)

    def test_list_sits_in_the_old_list_column(self):
        for width in (700, 720, 900, 927, 1400):
            columns = []
            for flag in ('0', '1'):
                os.environ['LD_BOUNDED_HISTORY'] = flag
                page = HistoryHarness(self.db)
                self.addCleanup(page.close)
                page.resize(width, 600)
                page.show()
                self._load_first_page(page)
                QTest.qWait(50)
                if flag == '1':
                    target = page.hist_bounded_view.viewport()
                else:
                    target = page.hist_list.itemAt(0).widget()
                columns.append((target.mapTo(page, QPoint()).x(), target.width()))
            with self.subTest(width=width):
                self.assertEqual(columns[0], columns[1])

    def test_a_short_scroll_does_not_load_the_next_page(self):
        page = self._picking_page()
        page.jobs.clear()
        bar = page.hist_bounded_view.verticalScrollBar()
        bar.setValue(200)
        self.assertEqual(page.jobs, [])
        bar.setValue(bar.maximum())
        self.assertEqual(len(page.jobs), 1)

    def test_a_record_moved_before_the_refresh_lands_is_not_sent(self):
        page = self._picking_page()
        page._pick_history(True)
        model = page.hist_bounded_model
        first, second = model.rows[:2]
        page._reselect_history({first['id'], second['id']})
        page._pick_count()
        with self.db._lock:
            self.db.conn.execute("UPDATE parses SET title='x', url='x' WHERE id=?", (first['id'],))
            self.db.conn.commit()
        page.hist_search.blockSignals(True)
        page.hist_search.setText('History row')
        page.hist_search.blockSignals(False)
        page.hist_scope = page._history_scope()
        self.assertEqual(self._picked_urls(page), [second['url']])     # no refresh ran

    def test_the_wheel_scrolls_beside_the_column(self):
        page = self._picking_page()
        page.resize(1400, 700)
        self.app.processEvents()
        view = page.hist_bounded_view
        self.assertGreater(view.viewport().x(), 100)
        at = QPointF(20, 100)
        wheel = QWheelEvent(at, view.mapToGlobal(at), QPoint(0, -120), QPoint(0, -120), Qt.NoButton,
                            Qt.NoModifier, Qt.ScrollPhase.NoScrollPhase, False)
        QApplication.sendEvent(view, wheel)
        self.assertGreater(view.verticalScrollBar().value(), 0)

    def test_a_wheel_the_list_cannot_use_stops_there(self):
        page = self._picking_page()
        page.resize(1400, 700)
        self.app.processEvents()
        view, bar, seen = page.hist_bounded_view, page.hist_bounded_view.verticalScrollBar(), []
        real = view.wheelEvent

        def wheel(e):
            seen.append(e)
            self.assertLess(len(seen), 5, 'the scroll bar handed the wheel back to the view')
            real(e)

        view.wheelEvent = wheel
        in_row = view.viewport().mapTo(page, QPoint(100, 100))
        for start, delta in ((0, QPoint(0, 120)), (bar.maximum(), QPoint(0, -120)), (500, QPoint(120, 0))):
            for pos in (view.mapTo(page, QPoint(20, 100)), in_row):
                with self.subTest(start=start, delta=delta, pos=pos):
                    bar.setValue(start)
                    seen.clear()
                    # Through the window system, so an ignored wheel climbs to the parent like a real one.
                    QTest.wheelEvent(page.windowHandle(), QPointF(pos), delta)
                    self.app.processEvents()
                    self.assertEqual(bar.value(), start)
                    self.assertIn(len(seen), (1, 2))        # from the row, then once more from the view

    def test_a_refresh_rereads_picked_rows_on_older_pages(self):
        page = self._picking_page()
        page._pick_history(True)
        self._load_next_page(page)
        model = page.hist_bounded_model
        row_id = model.rows[200]['id']
        page._reselect_history({row_id})
        page._pick_count()
        self.db.rename_parse(row_id, 'New name')
        self._load_first_page(page, reset=False)
        self.assertEqual(model.index(200, 0).data(), 'New name')
        self.assertEqual(page.hist_selected, {row_id})
        # A page asked for before the refresh lands must not bring the old name back.
        page.jobs.clear()
        self.db.rename_parse(row_id, 'Newer name')
        page._refresh_history()
        page._load_more_bounded_history()
        for done, result in [(done, work()) for work, done in page.jobs]:
            done(result)
        self.assertEqual((model.rowCount(), model.index(200, 0).data()), (450, 'Newer name'))

    def test_next_page_asked_for_during_a_refresh_leaves_no_gap(self):
        page = self._picking_page()
        self._load_next_page(page)
        self.app.processEvents()
        page.jobs.clear()
        page._refresh_history()
        bar = page.hist_bounded_view.verticalScrollBar()
        bar.setValue(bar.maximum())                 # asks for the next page
        self.assertEqual(len(page.jobs), 2)
        for done, result in [(done, work()) for work, done in page.jobs]:   # one worker, so results land in order
            done(result)
            self.app.processEvents()
        self.assertEqual([row['id'] for row in page.hist_bounded_model.rows],
                         [row['id'] for row in self.db.parses(limit=450)])

    def test_next_page_is_asked_for_again_when_a_refresh_overtakes_it(self):
        for refresh_first in (True, False):
            with self.subTest(refresh_first=refresh_first):
                page = self._picking_page()
                self.app.processEvents()
                page.jobs.clear()
                bar = page.hist_bounded_view.verticalScrollBar()
                self.db.delete_parse(page.hist_bounded_model.rows[-1]['id'])    # the refresh ends at another row
                if refresh_first:
                    page._refresh_history()
                bar.setValue(bar.maximum())
                if not refresh_first:
                    page._refresh_history()
                results = [(done, work()) for work, done in page.jobs]
                self.assertEqual(len(results), 2)
                page.jobs.clear()
                for done, result in results:
                    done(result)
                    self.app.processEvents()
                while page.jobs:                    # at the bottom no scroll would ask again
                    work, done = page.jobs.pop(0)
                    done(work())
                ids = [row['id'] for row in page.hist_bounded_model.rows]
                self.assertGreaterEqual(len(ids), 299)
                self.assertEqual(ids, [row['id'] for row in self.db.parses(limit=len(ids))])

    def test_the_column_stays_put_when_the_scroll_bar_appears(self):
        page = self._picking_page()
        view = page.hist_bounded_view
        place = (view.viewport().x(), view.viewport().width())
        with self.db._lock:
            self.db.conn.execute('DELETE FROM parses WHERE id > 3')
            self.db.conn.commit()
        self._load_first_page(page)
        QTest.qWait(50)
        self.assertEqual(view.model().rowCount(), 3)
        self.assertFalse(view.verticalScrollBar().isVisible())
        self.assertEqual((view.viewport().x(), view.viewport().width()), place)

    def test_grid_view_matches_the_old_list(self):
        from app.library_ui import VideoCard, VideoGrid
        pages = []
        for flag in ('0', '1'):
            os.environ['LD_BOUNDED_HISTORY'] = flag
            page = HistoryHarness(self.db)
            self.addCleanup(page.close)
            page.settings.library_view = 'grid'
            page.hist_mode = 'downloads'
            page.resize(900, 700)
            page.show()
            self._load_first_page(page)
            pages.append(page)
        cards = [[(c.rec['id'], c.title, c.bits, c.exists) for c in p.findChild(VideoGrid).findChildren(VideoCard)]
                 for p in pages]
        self.assertEqual(len(cards[0]), 150)
        self.assertEqual(cards[0], cards[1])
        bounded = pages[1]
        self.assertEqual((bounded.hist_scroll.isVisible(), bounded.hist_bounded_view.isVisible()), (True, False))
        self.assertFalse(bounded.hist_view.isHidden())
        bounded.settings.library_view = 'list'
        self._load_first_page(bounded)
        self.assertEqual((bounded.hist_scroll.isVisible(), bounded.hist_bounded_view.isVisible()), (False, True))
        self.assertEqual(bounded.hist_bounded_model.rowCount(), 150)
        QApplication.sendPostedEvents(None, QEvent.DeferredDelete)
        self.assertIsNone(bounded.findChild(VideoGrid))
        bounded.settings.library_view = 'grid'
        bounded.hist_mode = 'parses'                  # parse records have no covers
        self._load_first_page(bounded)
        self.assertTrue(bounded.hist_bounded_view.isVisible())

    def test_empty_states_match_the_old_list(self):
        db = History(os.path.join(self.tmp.name, 'empty.db'))
        self.addCleanup(db.conn.close)
        pages = []
        for flag in ('0', '1'):
            os.environ['LD_BOUNDED_HISTORY'] = flag
            page = HistoryHarness(db)
            self.addCleanup(page.close)
            page.show()
            pages.append(page)

        def texts(page):
            return [w.texts for i in range(page.hist_list.count())
                    if (w := page.hist_list.itemAt(i).widget()) and w.objectName() == 'emptyState']

        for mode, search in (('parses', ''), ('downloads', ''), ('parses', 'nothing'), ('downloads', 'nothing')):
            with self.subTest(mode=mode, search=search):
                for page in pages:
                    page.hist_mode = mode
                    page.hist_search.setText(search)
                    self._load_first_page(page)
                self.assertEqual(len(texts(pages[0])), 1)
                self.assertEqual(texts(pages[0]), texts(pages[1]))
                self.assertTrue(pages[1].hist_scroll.isVisible())
                self.assertFalse(pages[1].hist_bounded_view.isVisible())
        bounded = pages[1]
        db.add_parse('video', 'one', 'One', 'test', '', 'https://example.test/one', '')
        bounded.hist_mode = 'parses'
        bounded.hist_search.setText('')
        self._load_first_page(bounded)
        self.assertTrue(bounded.hist_bounded_view.isVisible())
        self.assertFalse(bounded.hist_scroll.isVisible())
        self.assertEqual(texts(bounded), [])

    def test_mode_switches_keep_one_delegate(self):
        os.environ['LD_BOUNDED_HISTORY'] = '1'
        page = HistoryHarness(self.db)
        self.addCleanup(page.close)
        for mode in ('downloads', 'parses', 'downloads', 'parses'):
            page.hist_mode = mode
            self._load_first_page(page)
        QApplication.sendPostedEvents(None, QEvent.DeferredDelete)
        self.assertEqual(len(page.hist_bounded_view.findChildren(HistoryDelegate)), 1)

    def test_legacy_download_focus_and_reveal(self):
        os.environ['LD_BOUNDED_HISTORY'] = '0'
        for mac in (True, False):
            with self.subTest(mac=mac), patch('app.history_page.MAC', mac), \
                    patch.object(HistoryHarness, 'reveal') as reveal:
                db = History(os.path.join(self.tmp.name, f'focus-{mac}.db'))
                self.addCleanup(db.conn.close)
                for name in ('A', 'B'):
                    path = os.path.join(self.tmp.name, name)
                    with open(path, 'wb') as f:
                        f.write(b'fixture')
                    db.add_record(name, name, 'Site', '', 'u/' + name, '', path, 7)
                page = HistoryHarness(db)
                self.addCleanup(page.close)
                page.rows = {}
                page.hist_mode = 'downloads'
                page.resize(900, 700)
                page.show()
                page.activateWindow()
                self._load_first_page(page)
                page.hist_search.setFocus()
                self._load_first_page(page)
                self.assertIs(QApplication.focusWidget(), page.hist_search)
                row = page.hist_list.itemAt(0).widget()
                self.assertEqual(row.focusPolicy(), Qt.ClickFocus if mac else Qt.NoFocus)
                QTest.mouseClick(page.windowHandle(), Qt.LeftButton, Qt.NoModifier, row.mapTo(page, QPoint(200, 30)))
                self.assertIs(QApplication.focusWidget(), row if mac else page.hist_scroll)
                QTest.keyClick(QApplication.focusWidget(), Qt.Key_R, Qt.ControlModifier)
                if mac:
                    reveal.assert_called_once_with(row.h['filepath'])
                else:
                    reveal.assert_not_called()
                self._load_first_page(page)
                self.assertIs(QApplication.focusWidget(), page.hist_scroll)
                row = page.hist_list.itemAt(0).widget()
                row.ops.show()
                self.app.processEvents()
                trash = row.ops.buttons['删除这条记录（不删文件）']
                QTest.mouseClick(page.windowHandle(), Qt.LeftButton, Qt.NoModifier, trash.mapTo(page, trash.rect().center()))
                work, done = page.jobs[-1]
                done(work())
                self.app.processEvents()
                self.assertEqual(db.count(), 1)
                self.assertIs(QApplication.focusWidget(), page.hist_scroll)
                if mac:
                    row = page.hist_list.itemAt(0).widget()
                    QTest.mouseClick(page.windowHandle(), Qt.LeftButton, Qt.NoModifier, row.mapTo(page, QPoint(200, 30)))
                    self.view.activateWindow()
                    self.app.processEvents()
                    self.assertFalse(page.isActiveWindow())
                    self.assertIs(page.focusWidget(), row)
                    self._load_first_page(page)
                    self.assertFalse(page.isActiveWindow())
                    page.activateWindow()
                    self.app.processEvents()
                    self.assertIs(QApplication.focusWidget(), page.hist_scroll)
                page.close()

    def test_pending_filter_and_cross_table_reveal(self):
        os.environ['LD_BOUNDED_HISTORY'] = '1'
        page = HistoryHarness(self.db)
        self.addCleanup(page.close)
        page.hist_mode = 'downloads'
        page.resize(900, 700)
        page.show()
        page.activateWindow()
        self._load_first_page(page)
        view, model = page.hist_bounded_view, page.hist_bounded_model
        index = model.index(0, 0)
        key = model.rows[0]['id']
        model.rows[0]['filepath'] = os.path.join(self.tmp.name, 'history.db')
        view.setFocus()
        view.setCurrentIndex(index)
        page._remove_bounded_history_id(key, 'parses')
        self.assertEqual(model.rows[0]['id'], key)
        with patch.object(HistoryHarness, 'reveal') as reveal:
            QTest.keyClick(view, Qt.Key_R, Qt.ControlModifier)
            reveal.assert_called_once_with(model.rows[0]['filepath'])
            reveal.reset_mock()
            page.hist_section = 42
            view.show_actions_for(index)
            self.assertTrue(view._action_strip.isHidden())
            QTest.keyClick(view, Qt.Key_R, Qt.ControlModifier)
            page.hist_section = None
            for mode in ('parses', 'downloads'):
                page.hist_mode = mode
                page._refresh_history()
                QTest.keyClick(view, Qt.Key_R, Qt.ControlModifier)
                work, done = page.jobs[-1]
                done(work())
                self.assertFalse(view.selectionModel().selectedRows())
                if mode == 'downloads':
                    model.rows[0]['filepath'] = os.path.join(self.tmp.name, 'history.db')
                QTest.keyClick(view, Qt.Key_R, Qt.ControlModifier)
            reveal.assert_not_called()

    def test_hover_refresh_and_pending_scope_switch(self):
        os.environ['LD_BOUNDED_HISTORY'] = '1'
        db = History(os.path.join(self.tmp.name, 'hover.db'))
        self.addCleanup(db.conn.close)
        page = HistoryHarness(db)
        self.addCleanup(page.close)
        page.resize(900, 700)
        page.show()
        view, model = page.hist_bounded_view, page.hist_bounded_model
        calls = []
        page._delete_history = lambda key: calls.append(('delete download', key))
        page._delete_parse = lambda row: calls.append(('delete parse', row['id']))
        page._item_menu = lambda row, pos: calls.append(('download menu', row['id']))
        page._parse_menu = lambda row, pos: calls.append(('parse menu', row['id']))
        page._reparse_record = lambda row, renew=False: calls.append(('parse', row['id']))
        page._reparse_url = lambda url, renew=False: calls.append(('url', url))
        self.enterContext(patch('app.history_rows.os.startfile', create=True,
                                side_effect=lambda path: calls.append(('open', path))))
        self.enterContext(patch.object(HistoryHarness, 'reveal',
                                side_effect=lambda path: calls.append(('reveal', path))))
        self.enterContext(patch('app.history_rows.copy_parse_link',
                                side_effect=lambda win, row: calls.append(('copy', row['id']))))

        def seed(name):
            path = os.path.join(self.tmp.name, name + '.mp4')
            with open(path, 'wb') as f:
                f.write(b'fixture')
            url = 'https://example.test/' + name
            key = db.add_record(name, name, 'Site', '', url, '720p', path, 7)
            self.assertEqual(key, db.add_parse(VIDEO, name, name, 'Site', '', url + '/parse', ''))
            return key, url, path

        def hover():
            index = model.index(0, 0)
            view.show_actions_for(index)
            self.app.processEvents()
            self._assert_hit_areas(view, index)
            return list(view._action_widget.buttons.values())

        def exercise(expected):
            calls.clear()
            for button in hover():
                QTest.mouseClick(button, Qt.LeftButton, pos=button.rect().center())
            self.assertEqual(calls, expected)
            calls.clear()

        seed('C')
        page.hist_mode = 'downloads'
        self._load_first_page(page)
        stale = hover()
        QTest.mousePress(stale[-2], Qt.LeftButton)
        key, url, path = seed('D')
        page._refresh_history()
        work, done = page.jobs[-1]
        done(work())
        self.assertTrue(view._action_strip.isHidden())
        QTest.mouseRelease(stale[-2], Qt.LeftButton)
        for button in stale:
            button.clicked.emit()
        self.assertEqual(calls, [])
        view.scrollToTop()
        self.app.processEvents()
        downloads = [('open', path), ('reveal', path), ('url', url), ('delete download', key), ('download menu', key)]
        parses = [('parse', key), ('copy', key), ('delete parse', key), ('parse menu', key)]
        exercise(downloads)

        for mode, expected in [('parses', parses), ('downloads', downloads)]:
            stale = hover()
            index = model.index(0, 0)
            pos = view.visualRect(index).center()
            page.hist_mode = mode
            page._refresh_history()
            work, done = page.jobs[-1]
            self.assertTrue(view._action_strip.isHidden())
            view.show_actions_for(index)
            self.assertTrue(view._action_strip.isHidden())
            page._bounded_history_menu(pos)
            QTest.mouseClick(view.viewport(), Qt.LeftButton, pos=pos)
            QTest.mouseDClick(view.viewport(), Qt.LeftButton, pos=pos)
            done(work())
            for button in stale:
                button.clicked.emit()
            self.assertEqual(calls, [])
            exercise(expected)
            if mode == 'parses':
                page._pick_history(True)
                page._bounded_history_menu(pos)
                self.assertEqual(calls, [])
                page._pick_history(False)
                self.app.processEvents()        # the row of picking buttons goes away and the list moves up

        # Negative control: silently replace the target without any model notification.
        stale = hover()
        model.rows[0], model.rows[1] = model.rows[1], model.rows[0]
        for button in stale:
            button.click()
        self.assertEqual(calls, [])
        model.beginResetModel()
        model.endResetModel()
        self.assertTrue(view._action_strip.isHidden())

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

    @patch.object(HistoryHarness, 'reveal')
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
        page.hist_scope = page._history_scope()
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
        self.assertEqual(page.hist_send.text(), '解析（2）')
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

    def _load_first_page(self, page, reset=True):
        page._refresh_history(reset=reset)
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

    def test_a_refresh_keeps_older_pages_and_the_scroll_place(self):
        os.environ['LD_BOUNDED_HISTORY'] = '1'
        for i in range(1000, 1300):
            self.db.add_record(f'key:{i}', f'History row {i}', 'test', '', '', '', 'fixture', 1)
        for mode in ('parses', 'downloads'):
            with self.subTest(mode=mode):
                page = HistoryHarness(self.db)
                self.addCleanup(page.close)
                page.cloud = SimpleNamespace(uploaded_info=lambda path: False, group_state=lambda group: None)
                page.hist_mode = mode
                page.resize(900, 700)
                page.show()
                self._load_first_page(page)
                self._load_next_page(page)
                view, model = page.hist_bounded_view, page.hist_bounded_model
                view.scrollTo(model.index(220, 0), QListView.ScrollHint.PositionAtTop)
                self.app.processEvents()
                page.jobs.clear()
                count, top = model.rowCount(), page._bounded_anchor()
                delete = self.db.delete if mode == 'downloads' else self.db.delete_parse
                delete(model.rows[250]['id'])
                self._load_first_page(page, reset=False)
                self.assertEqual((model.rowCount(), page._bounded_anchor()), (count - 1, top))
                self.assertTrue(all('_description' in row for row in model.rows))

    def test_records_that_join_the_loaded_part_appear_in_their_place(self):
        # Moved into the section, renamed to match the search, or a whole page of new ones: by refresh and by paging.
        os.environ['LD_BOUNDED_HISTORY'] = '1'
        cloud = SimpleNamespace(uploaded_info=lambda path: False, group_state=lambda group: None)
        for mode, by_paging in itertools.product(('parses', 'downloads'), (False, True)):
            downloads = mode == 'downloads'
            read = self.db.recent if downloads else self.db.parses
            move = self.db.move if downloads else self.db.move_parses
            rename = self.db.rename if downloads else self.db.rename_parse
            section = self.db.create_section(f'S {mode} {by_paging}', kind='video' if downloads else PAN)
            every = [row['id'] for row in read(limit=1000)]
            move(every[::2], section)
            for change in ('move', 'search', 'new'):
                with self.subTest(mode=mode, by_paging=by_paging, change=change):
                    page = HistoryHarness(self.db)
                    self.addCleanup(page.close)
                    page.cloud, page.hist_mode = cloud, mode
                    page.hist_section = section if change == 'move' else None
                    if change == 'search':
                        page.hist_search.setText('History')
                        with self.db._lock:
                            self.db.conn.execute(f"UPDATE {mode} SET title='x', custom_title='' WHERE id=?", (every[201],))
                            self.db.conn.commit()
                    page.resize(900, 700)
                    page.show()
                    self._load_first_page(page)
                    self._load_next_page(page)
                    view, model = page.hist_bounded_view, page.hist_bounded_model
                    self.assertEqual(model.rowCount(), 300)
                    view.scrollTo(model.index(250, 0), QListView.ScrollHint.PositionAtTop)
                    self.app.processEvents()
                    page.jobs.clear()
                    top = page._bounded_anchor()
                    if change == 'move':
                        joined = every[401:421:2]
                        move(joined, section)
                    elif change == 'search':
                        joined = [every[201]]
                        rename(every[201], 'History again')
                    else:
                        for i in range(200):
                            if downloads:
                                self.db.add_record(f'n{by_paging}:{i}', 'New', 'test', '', '', '', 'fixture', 1)
                            else:
                                self.db.add_parse('video', f'n{by_paging}:{i}', 'New', 'test', '', '', 'fixture')
                        joined = [row['id'] for row in read(limit=200)]
                    if by_paging:
                        self._load_next_page(page)
                    else:
                        self._load_first_page(page, reset=False)
                    ids = [row['id'] for row in model.rows]
                    self.assertEqual(len(ids), 300 + len(joined) + 150 * by_paging)
                    self.assertLessEqual(set(joined), set(ids))
                    self.assertEqual(ids, [row['id'] for row in read(
                        page.hist_search.text(), len(ids), section=page.hist_section)])
                    self.assertEqual(page._bounded_anchor(), top)
                    self.assertTrue(all('_description' in row for row in model.rows))

    def test_a_new_record_shows_when_the_list_is_at_the_top(self):
        page = self._picking_page()
        self.db.add_parse('video', 'brand-new', 'Added meanwhile', 'test', '', 'https://example.test/new', '')
        self._load_first_page(page, reset=False)
        view = page.hist_bounded_view
        self.assertEqual(view.indexAt(QPoint(100, 10)).data(), 'Added meanwhile')

    def test_a_record_parsed_again_does_not_move_the_list(self):
        for at_top in (False, True):
            with self.subTest(at_top=at_top):
                page = self._picking_page()
                self._load_next_page(page)
                view, model = page.hist_bounded_view, page.hist_bounded_model
                view.setCurrentIndex(model.index(30, 0))
                view.verticalScrollBar().setValue(0 if at_top else 200 * 63 + 20)
                self.app.processEvents()
                again = model.rows[60 if at_top else 200]       # the first visible row, or one below the current row
                places = page._bounded_anchor()
                self.db.add_parse('video', again['pkey'], again['title'], 'test', '', again['url'], '')
                self._load_first_page(page, reset=False)
                self.assertEqual(model.rows[0]['id'], again['id'])
                if at_top:
                    self.assertEqual(view.verticalScrollBar().value(), 0)
                else:
                    self.assertEqual(places[0][0], page._sort_key(again))
                    self.assertIn(places[1], page._bounded_anchor())

    def test_the_place_survives_when_every_visible_row_leaves_it(self):
        for change, start in itertools.product(('parse again', 'delete', 'next page'), (170, 200)):
            with self.subTest(change=change, start=start):
                page = self._picking_page()
                self._load_next_page(page)
                view, model = page.hist_bounded_view, page.hist_bounded_model
                view.verticalScrollBar().setValue(start * 63 + 20)
                self.app.processEvents()
                places = page._bounded_anchor()
                gone = model.rows[start:start + len(places)]
                older = model.rows[start + len(places)]
                self.assertEqual([key for key, _top in places], [page._sort_key(row) for row in gone])
                view.setCurrentIndex(model.index(start + 2, 0))
                page.jobs.clear()
                for row in gone:
                    if change == 'parse again':
                        self.db.add_parse('video', row['pkey'], row['title'], 'test', '', row['url'], '')
                    else:
                        self.db.delete_parse(row['id'])
                if change == 'next page':
                    self._load_next_page(page)
                else:
                    self._load_first_page(page, reset=False)
                self.assertEqual(page._bounded_anchor()[0], (page._sort_key(older), places[0][1]))

    def test_the_list_stays_at_its_end_when_nothing_older_is_left(self):
        page = self._picking_page()
        while page._hist_bounded_has_more:
            self._load_next_page(page)
        view, model = page.hist_bounded_view, page.hist_bounded_model
        bar = view.verticalScrollBar()
        bar.setValue(bar.maximum())
        self.app.processEvents()
        for row in model.rows[-len(page._bounded_anchor()):]:
            self.db.add_parse('video', row['pkey'], row['title'], 'test', '', row['url'], '')
        self._load_first_page(page, reset=False)
        self.assertGreater(bar.value(), 0)
        self.assertEqual(bar.value(), bar.maximum())

    def test_another_list_starts_at_its_top(self):
        for change in ({'hist_mode': 'downloads'}, {'hist_kind': VIDEO}):
            with self.subTest(change=change):
                page = self._picking_page()
                self._load_next_page(page)
                page.hist_bounded_view.verticalScrollBar().setValue(200 * 63)
                self.app.processEvents()
                for name, value in change.items():
                    setattr(page, name, value)
                self._load_first_page(page)
                self.assertEqual(page.hist_bounded_view.verticalScrollBar().value(), 0)

    def _place_page(self, mode, pages=1):
        os.environ['LD_BOUNDED_HISTORY'] = '1'
        page = HistoryHarness(self.db)
        self.addCleanup(page.close)
        page.cloud = SimpleNamespace(uploaded_info=lambda path: False, group_state=lambda group: None)
        page.hist_mode = mode
        page.resize(900, 700)
        page.show()
        self._load_first_page(page)
        for _ in range(pages):
            self._load_next_page(page)
        page.jobs.clear()
        return page

    def _touch(self, mode, row_id, ts):
        with self.db._lock:
            self.db.conn.execute(f'UPDATE {mode} SET ts=? WHERE id=?', (ts, row_id))
            self.db.conn.commit()

    def _revealed(self, page):
        """The ID of the record that Command-R acts on."""
        for row in page.hist_bounded_model.rows:
            row['filepath'] = f'/fixture/{row["id"]}'
        with patch('app.history_page.os.path.exists', return_value=True), \
                patch.object(HistoryHarness, 'reveal') as reveal:
            page._reveal_history_download()
        return int(reveal.call_args.args[0].rsplit('/', 1)[1]) if reveal.called else None

    def _current_id(self, page):
        return (page.hist_bounded_view.currentIndex().data(Qt.ItemDataRole.UserRole) or {}).get('id')

    def test_current_row_keeps_its_record_when_rows_join_on_both_sides(self):
        for mode, land, selected in itertools.product(('parses', 'downloads'), ('page', 'refresh', 'refresh, page'),
                                                      (True, False)):
            with self.subTest(mode=mode, land=land, selected=selected):
                page = self._place_page(mode)
                view, model = page.hist_bounded_view, page.hist_bounded_model
                current = model.rows[100]
                older = (self.db.recent if mode == 'downloads' else self.db.parses)(limit=1000)[-2:]
                view.setCurrentIndex(model.index(100, 0))
                if not selected:
                    view.clearSelection()
                self._touch(mode, older[0]['id'], model.rows[50]['ts'])
                self._touch(mode, older[1]['id'], model.rows[150]['ts'])
                if 'refresh' in land:
                    self._load_first_page(page, reset=False)
                if 'page' in land:
                    self._load_next_page(page)
                self.assertEqual(self._current_id(page), current['id'])
                self.assertEqual(self._revealed(page), current['id'] if selected and mode == 'downloads' else None)

    def test_no_current_row_when_its_record_is_gone(self):
        for mode, change, land in itertools.product(('parses', 'downloads'), ('delete', 'move'),
                                                    ('page', 'refresh', 'button')):
            if (change, land) == ('move', 'button'):
                continue
            with self.subTest(mode=mode, change=change, land=land):
                downloads = mode == 'downloads'
                page = self._place_page(mode)
                view, model = page.hist_bounded_view, page.hist_bounded_model
                if change == 'move':
                    move = self.db.move if downloads else self.db.move_parses
                    kind = VIDEO if downloads else PAN
                    here, there = (self.db.create_section(f'{name} {mode} {land}', kind=kind) for name in 'ab')
                    move([row['id'] for row in model.rows], here)
                    page.hist_section = here
                    self._load_first_page(page)
                    page._hist_bounded_has_more = True
                gone = model.rows[100]['id']
                view.setCurrentIndex(model.index(100, 0))
                if change == 'move':
                    move([gone], there)
                else:
                    (self.db.delete if downloads else self.db.delete_parse)(gone)
                if land == 'button':
                    page._remove_bounded_history_id(gone, mode)
                elif land == 'page':
                    self._load_next_page(page)
                else:
                    self._load_first_page(page, reset=False)
                self.assertNotIn(gone, [row['id'] for row in model.rows])
                self.assertFalse(view.currentIndex().isValid())
                self.assertFalse(view.selectionModel().hasSelection())
                self.assertIsNone(self._revealed(page))

    def test_next_page_keeps_picks_and_the_current_row_apart(self):
        for deleted in (False, True):
            with self.subTest(deleted=deleted):
                page = self._place_page('parses')
                view, model = page.hist_bounded_view, page.hist_bounded_model
                page._pick_history(True)
                picks = {model.rows[i]['id'] for i in (20, 120)}
                page._reselect_history(picks)
                current = model.rows[100]['id']
                view.setCurrentIndex(model.index(100, 0))
                older = self.db.parses(limit=1000)[-2:]
                self._touch('parses', older[0]['id'], model.rows[50]['ts'])
                self._touch('parses', older[1]['id'], model.rows[150]['ts'])
                if deleted:
                    self.db.delete_parse(current)
                self._load_next_page(page)
                self.assertEqual(self._current_id(page), None if deleted else current)
                self.assertEqual(page.hist_selected, picks)

    def _click_filter(self, page, mode):
        if mode == 'downloads':
            HistoryPage._show_downloads_here(page)
        else:
            HistoryPage._filter_kind(page, None)

    def test_clicking_the_selected_filter_moves_nothing(self):
        for mode, picking, loading in (('parses', False, False), ('parses', True, False), ('parses', False, True),
                                       ('downloads', False, False), ('downloads', False, True)):
            with self.subTest(mode=mode, picking=picking, loading=loading):
                page = self._place_page(mode, pages=2)
                view, model = page.hist_bounded_view, page.hist_bounded_model
                page._pick_history(picking)
                view.setCurrentIndex(model.index(390, 0))
                picks = {model.rows[i]['id'] for i in (10, 395)} if picking else set()
                if picking:
                    page._reselect_history(picks)
                view.scrollTo(model.index(400, 0), QListView.ScrollHint.PositionAtTop)
                self.app.processEvents()
                page.jobs.clear()
                ids, place, current = [row['id'] for row in model.rows], page._bounded_anchor(), self._current_id(page)
                if loading:
                    page._load_more_bounded_history()
                self._click_filter(page, mode)
                self.assertEqual(len(page.jobs), 1 + loading)
                for done, result in [(done, work()) for work, done in page.jobs]:
                    done(result)
                    self.app.processEvents()
                self.assertEqual([row['id'] for row in model.rows], ids)
                self.assertEqual((page._bounded_anchor(), self._current_id(page)), (place, current))
                self.assertEqual((page.hist_picking, page.hist_selected), (picking, picks))
                other = 'parses' if mode == 'downloads' else 'downloads'
                self._click_filter(page, other)
                self._finish_jobs(page)
                self.assertEqual((view.verticalScrollBar().value(), model.rowCount()), (0, 150))
                self.assertFalse(view.currentIndex().isValid())

    def test_clicking_the_selected_filter_on_an_empty_list(self):
        self.db.clear()
        self.db.clear_parses()
        for mode in ('parses', 'downloads'):
            with self.subTest(mode=mode):
                page = self._place_page(mode, pages=0)
                self._click_filter(page, mode)
                self._finish_jobs(page)
                self.assertEqual(page.hist_bounded_model.rowCount(), 0)
                self.assertIsNone(self._revealed(page))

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
        self.assertEqual(page.hist_send.text(), '解析（2）')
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

    def test_on_by_default_on_macos_and_opt_in_elsewhere(self):
        self.assertTrue(enabled(True))
        self.assertFalse(enabled(False))
        os.environ['LD_BOUNDED_HISTORY'] = '1'
        self.assertTrue(enabled(True))
        self.assertTrue(enabled(False))
        os.environ['LD_BOUNDED_HISTORY'] = '0'
        self.assertFalse(enabled(True))
        self.assertFalse(enabled(False))

    def test_page_default_and_switch_back_to_the_old_list(self):
        for mac, flag, bounded in ((True, None, True), (True, '0', False), (False, None, False), (False, '0', False)):
            with self.subTest(mac=mac, flag=flag), patch('app.history_page.MAC', mac), patch.dict(os.environ):
                os.environ.pop('LD_BOUNDED_HISTORY', None)
                if flag is not None:
                    os.environ['LD_BOUNDED_HISTORY'] = flag
                page = HistoryHarness(self.db)
                self.addCleanup(page.close)
                self.assertEqual(page.hist_bounded_view is not None, bounded)
                self.assertEqual(page.hist_scroll.isHidden(), bounded)


if __name__ == '__main__':
    unittest.main()
