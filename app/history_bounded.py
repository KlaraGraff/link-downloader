"""Bounded native history list: on by default on macOS, explicit opt-in elsewhere."""
import os

from PySide6.QtCore import (QAbstractListModel, QEvent, QItemSelectionModel, QMargins, QModelIndex, QRectF, QSize, Qt,
                            QTimer)
from PySide6.QtGui import QColor, QFontMetrics, QPainter, QPen
from PySide6.QtWidgets import (QAbstractItemView, QFrame, QHBoxLayout, QListView, QStyle, QStyledItemDelegate,
                               QToolTip, QWidget)

from . import icons
from .cloud_ui import CloudMixin
from .history_rows import build_row_actions, describe_download, describe_parse, repeats_delete
from .theme import PLATFORM_COLORS, P, c
from .ui import plain_tip, px_font
from .ui_kit import COLUMN


DESCRIPTION = Qt.ItemDataRole.UserRole + 1


class HistoryCloud(CloudMixin):
    """Use the same cloud queries without passing the Qt window to the worker."""
    def __init__(self, cloud):
        self.cloud = cloud


def prepare_rows(cloud, rows, downloads, sections):
    """Run on the history I/O worker, including for the refreshed paging head."""
    for row in rows:
        if downloads:
            path = row['filepath']
            row['exists'] = bool(path) and os.path.exists(path)
            row['_uploaded'] = cloud.cloud_uploaded(path)
            row['_progress'] = cloud._cloud_rec_text(row['id'])
            row['_description'] = describe_download(row, row['exists'], row['_uploaded'])
        else:
            row['_description'] = describe_parse(row, sections)


def enabled(mac=False):
    """LD_BOUNDED_HISTORY=0 brings back the old list on macOS; other systems need =1."""
    value = os.environ.get('LD_BOUNDED_HISTORY')
    return value != '0' if mac else value == '1'


class HistoryModel(QAbstractListModel):
    def __init__(self, parent=None):
        super().__init__(parent)
        self.rows = []

    def watch_cloud(self, win):
        self._win = win
        self._pending = set()
        self._during_query = None
        self._visible_timer = QTimer(self)
        self._visible_timer.setSingleShot(True)
        self._visible_timer.timeout.connect(self._refresh_visible)
        win.hist_bounded_view.verticalScrollBar().valueChanged.connect(self._schedule_visible)
        self._timer = QTimer(self)
        self._timer.setSingleShot(True)
        self._timer.timeout.connect(self._flush_cloud)
        win._cloud_sig.changed.connect(self._cloud_changed)

    def _schedule_visible(self):
        self._visible_timer.start(120)

    def _refresh_visible(self):
        """Recheck older pages on return without rescanning the entire history."""
        view = self._win.hist_bounded_view
        if not view.isVisible() or self._win.hist_scope != self._win._history_scope():
            return
        first = view.indexAt(view.viewport().rect().topLeft()).row()
        if first < 0:
            return
        count = view.viewport().height() // max(1, view.sizeHintForRow(first)) + 2
        original = self.rows[first:first + count]
        copies = [dict(row) for row in original]
        cloud = HistoryCloud(self._win.cloud)
        downloads = self._win.hist_mode == 'downloads'
        sections = {key: dict(sec) for key, sec in self._win.sections.items()}

        def work():
            prepare_rows(cloud, copies, downloads, sections)
            return copies

        def done(rows):
            for i, (old, new) in enumerate(zip(original, rows), first):
                if i < len(self.rows) and self.rows[i] is old and old != new:
                    self.rows[i] = new
                    self.dataChanged.emit(self.index(i, 0), self.index(i, 0))

        self._win._bg(work, done, '更新可见历史记录')

    def begin_query(self, downloads):
        # An upload may finish after its row was read but before the page arrives.
        self._during_query = set() if downloads else None
        return HistoryCloud(self._win.cloud)

    def end_query(self):
        if self._during_query:
            self._pending.update(self._during_query)
            self._timer.start(100)
        self._during_query = None

    def _cloud_changed(self, job):
        kind, _, key = job.get('group', '').partition(':')
        if kind == 'rec' and key.isdigit() and self._win.hist_mode == 'downloads':
            if self._during_query is not None:
                self._during_query.add(int(key))
            self._pending.add(int(key))
            if not self._timer.isActive():
                self._timer.start(100)

    def _flush_cloud(self):
        pending, self._pending = self._pending, set()
        targets = [(row['id'], row['filepath']) for row in self.rows
                   if row.get('id') in pending and '_progress' in row]
        if not targets:
            return
        cloud = HistoryCloud(self._win.cloud)

        def work():
            changes = {}
            for key, path in targets:
                text = cloud._cloud_rec_text(key)
                changes[key] = (path, text, None if text else cloud.cloud_uploaded(path))
            return changes

        def done(changes):
            for i, row in enumerate(self.rows):
                change = changes.get(row['id'])
                if not change or '_progress' not in row or row.get('filepath') != change[0]:
                    continue
                _, text, uploaded = change
                if uploaded is None:
                    uploaded = row['_uploaded']
                if (text, uploaded) != (row['_progress'], row['_uploaded']):
                    row['_progress'], row['_uploaded'] = text, uploaded
                    self.dataChanged.emit(self.index(i, 0), self.index(i, 0))

        self._win._bg(work, done, '更新云盘进度')

    def set_rows(self, rows):
        rows = list(rows)
        old_ids = [row.get('id') for row in self.rows]
        new_ids = [row.get('id') for row in rows]
        if old_ids == new_ids:
            changed = [i for i, (old, new) in enumerate(zip(self.rows, rows)) if old != new]
            self.rows = rows
            for i in changed:
                self.dataChanged.emit(self.index(i, 0), self.index(i, 0))

            return
        # Keep an unchanged prefix and suffix stable. Only the changed middle is
        # removed/inserted, preserving view selection and scroll where possible.
        prefix = 0
        while prefix < min(len(old_ids), len(new_ids)) and old_ids[prefix] == new_ids[prefix]:
            prefix += 1
        suffix = 0
        while (suffix < len(old_ids) - prefix and suffix < len(new_ids) - prefix and
               old_ids[-1 - suffix] == new_ids[-1 - suffix]):
            suffix += 1
        old_end, new_end = len(old_ids) - suffix, len(new_ids) - suffix
        if old_end > prefix:
            self.beginRemoveRows(QModelIndex(), prefix, old_end - 1)
            del self.rows[prefix:old_end]
            self.endRemoveRows()
        if new_end > prefix:
            self.beginInsertRows(QModelIndex(), prefix, new_end - 1)
            self.rows[prefix:prefix] = rows[prefix:new_end]
            self.endInsertRows()
        for i in range(prefix):
            if self.rows[i] != rows[i]:
                self.rows[i] = rows[i]
                self.dataChanged.emit(self.index(i, 0), self.index(i, 0))
        for offset in range(suffix):
            i = len(self.rows) - suffix + offset
            if self.rows[i] != rows[i]:
                self.rows[i] = rows[i]
                self.dataChanged.emit(self.index(i, 0), self.index(i, 0))

    def append_rows(self, rows):
        """Append a cursor page, ignoring rows already present by stable ID."""
        have = {row.get('id') for row in self.rows}
        rows = [row for row in rows if row.get('id') not in have]
        if not rows:
            return 0
        first = len(self.rows)
        self.beginInsertRows(QModelIndex(), first, first + len(rows) - 1)
        self.rows.extend(rows)
        self.endInsertRows()
        return len(rows)

    def merge_head(self, rows, retained=()):
        """Merge a freshly read head while retaining already loaded tail rows."""
        head = list(rows)
        ids = {row.get('id') for row in head}
        refreshed = {row['id']: row for row in retained}
        merged = head + [refreshed.get(row['id'], row) for row in self.rows if row['id'] not in ids]
        self.set_rows(merged)

    def remove_ids(self, row_ids):
        """Remove deleted records using row notifications instead of a reset."""
        remove = set(row_ids)
        indexes = [i for i, row in enumerate(self.rows) if row.get('id') in remove]
        groups = []
        for index in indexes:
            if groups and index == groups[-1][1] + 1:
                groups[-1][1] = index
            else:
                groups.append([index, index])
        for start, end in reversed(groups):
            self.beginRemoveRows(QModelIndex(), start, end)
            del self.rows[start:end + 1]
            self.endRemoveRows()

    def rowCount(self, parent=QModelIndex()):
        return 0 if parent.isValid() else len(self.rows)

    def data(self, index, role=Qt.ItemDataRole.DisplayRole):
        if not index.isValid() or not 0 <= index.row() < len(self.rows):
            return None
        row = self.rows[index.row()]
        if role == Qt.ItemDataRole.UserRole:
            return row
        desc = row.get('_description')
        if role == DESCRIPTION:
            return desc
        if desc and role == Qt.ItemDataRole.ToolTipRole:
            return plain_tip(desc.tooltip)
        if desc and role == Qt.ItemDataRole.AccessibleDescriptionRole:
            return desc.metadata(row.get('_uploaded'), row.get('_progress'))
        if role in (Qt.ItemDataRole.DisplayRole, Qt.ItemDataRole.AccessibleTextRole):
            if desc:
                return desc.title or ''
            title = row.get('title') or row.get('url')
            return title or os.path.basename(row.get('filepath') or '') or '历史记录'
        return None


class HistoryListView(QListView):
    """Show one accessible row action strip over the currently hovered row."""
    def __init__(self, parent=None):
        super().__init__(parent)
        self._history_window = None
        self._pressed_key = None
        self._double_click_at = None
        self._action_key = None
        self._action_widget = None
        self._action_row = -1
        self._action_width = 0
        self.keyboard_focus = False
        self.setMouseTracking(True)
        self.viewport().setMouseTracking(True)
        self._action_strip = QWidget(self.viewport())
        self._action_strip.setObjectName('HistoryRowActions')
        self._action_layout = QHBoxLayout(self._action_strip)
        self._action_layout.setContentsMargins(4, 2, 4, 2)
        self._action_layout.setSpacing(0)
        self._action_strip.installEventFilter(self)
        self.viewport().installEventFilter(self)
        self._action_strip.hide()
        self._hide_timer = QTimer(self)
        self._hide_timer.setSingleShot(True)
        self._hide_timer.timeout.connect(self.hide_actions)
        self.verticalScrollBar().valueChanged.connect(self.hide_actions)
        # Look and scroll like the old list: no frame, page background, pixel steps.
        self.setFrameShape(QFrame.Shape.NoFrame)
        self.viewport().setAutoFillBackground(False)
        self.setVerticalScrollMode(QAbstractItemView.ScrollMode.ScrollPerPixel)
        self.verticalScrollBar().setSingleStep(24)

    def set_history_window(self, window):
        self._history_window = window
        model = self.model()
        for signal in (model.modelAboutToBeReset, model.rowsAboutToBeInserted,
                       model.rowsAboutToBeRemoved, model.rowsAboutToBeMoved, model.layoutAboutToBeChanged):
            signal.connect(self.invalidate_actions)
        model.dataChanged.connect(self._row_changed)

    @property
    def picking(self):
        return self._history_window is not None and self._history_window.hist_picking

    def selectionCommand(self, index, event=None):
        """While picking, only a click or a key on a row changes what is picked.

        Without an event Qt toggles a row that code makes current (setCurrentIndex).
        A drag would toggle every row it crosses.
        """
        if self.picking and (event is None or event.type() == QEvent.Type.MouseMove):
            return QItemSelectionModel.SelectionFlag.NoUpdate
        return super().selectionCommand(index, event)

    def invalidate_actions(self):
        self.hide_actions()
        self._pressed_key = None

    def _row_changed(self, first, last):
        if first.row() <= self._action_row <= last.row():
            index = self.model().index(self._action_row, 0)
            row = self.action_row(index)
            # Upload ticks change labels without changing the actions under a held press.
            if not row or self._key(index) != self._action_key or row.get('exists') != self._action_exists:
                self.hide_actions()

    def action_row(self, index):
        window = self._history_window
        if (window is None or window.hist_picking or window.hist_scope != window._history_scope()
                or not index.isValid() or index.model() is not self.model()):
            return None
        if not 0 <= index.row() < len(self.model().rows):
            return None
        row = self.model().rows[index.row()]
        if row and ('filepath' in row) == (window.hist_mode == 'downloads'):
            return row
        return None

    def _key(self, index):
        row = self.action_row(index)
        return (self._history_window.hist_scope, row['id']) if row else None

    def _keeps_picks(self, event):
        """A right-click during multi-selection must not replace the picked rows."""
        window = self._history_window
        return (window is not None and window.hist_picking and
                bool((event.button() | event.buttons()) & Qt.MouseButton.RightButton))

    def mouseMoveEvent(self, event):
        if not self._keeps_picks(event):
            super().mouseMoveEvent(event)

    def mouseReleaseEvent(self, event):
        if not self._keeps_picks(event):
            super().mouseReleaseEvent(event)

    def _set_keyboard_focus(self, on):
        """The current row is outlined while picking only when the keyboard is in use."""
        if on != self.keyboard_focus:
            self.keyboard_focus = on
            self.viewport().update()

    def keyPressEvent(self, event):
        self._set_keyboard_focus(True)
        super().keyPressEvent(event)

    def focusInEvent(self, event):
        if event.reason() in (Qt.FocusReason.TabFocusReason, Qt.FocusReason.BacktabFocusReason):
            self._set_keyboard_focus(True)
        super().focusInEvent(event)

    def mousePressEvent(self, event):
        self._set_keyboard_focus(False)
        if self._keeps_picks(event):
            return
        # Without pointer movement, the second half of a double-click on trash lands on the next row itself.
        at = event.timestamp() if self._double_click_at is None else self._double_click_at
        repeat = repeats_delete(self._history_window, event.globalPosition().toPoint(), at)
        self._pressed_key = None if repeat else self._key(self.indexAt(event.position().toPoint()))
        super().mousePressEvent(event)

    def mouseDoubleClickEvent(self, event):
        # Qt forwards this to mousePressEvent as a new press whose timestamp is 0.
        self._double_click_at = event.timestamp()
        try:
            super().mouseDoubleClickEvent(event)
        finally:
            self._double_click_at = None

    def pressed_row(self, index):
        if self._pressed_key is not None and self._pressed_key == self._key(index):
            return self.action_row(index)
        return None

    def _set_delegate_action_row(self, row, width=0):
        delegate = self.itemDelegate()
        if hasattr(delegate, 'action_row'):
            old = delegate.action_row
            delegate.action_row, delegate.action_width = row, width
            for index_row in {old, row}:
                if index_row >= 0:
                    index = self.model().index(index_row, 0)
                    self.viewport().update(self.visualRect(index))

    def show_actions_for(self, index):
        key = self._key(index)
        if key is None:
            self.hide_actions()
            return
        if key == self._action_key:
            self._hide_timer.stop()
            return
        self.hide_actions()
        self._action_key = key
        self._action_row = index.row()
        self._action_exists = self.action_row(index).get('exists')

        def resolve():
            # Identity also rejects a queued click after re-hovering the same ID.
            if self._action_key is key and self._key(index) == key:
                return self.action_row(index)
            return None

        downloads = self._history_window.hist_mode == 'downloads'
        self._action_widget = build_row_actions(self._history_window, self.action_row(index),
                                                downloads, self._action_strip, resolve)
        self._action_layout.addWidget(self._action_widget)
        self._action_widget.show()
        self._action_layout.activate()
        rect = self.visualRect(index)
        self._action_strip.adjustSize()
        self._action_strip.move(max(0, self.viewport().width() - self._action_strip.width() - 6),
                                rect.top() + (rect.height() - 1 - self._action_strip.height()) // 2)
        self._action_width = self._action_strip.width() + 6
        self._set_delegate_action_row(self._action_row, self._action_width)
        self._hide_timer.stop()
        self._action_strip.show()
        self._action_strip.raise_()

    def hide_actions(self):
        self._hide_timer.stop()
        if self._action_row >= 0:
            self._action_row = -1
            self._action_width = 0
            self._set_delegate_action_row(-1)
        self._action_key = None
        self._action_strip.hide()
        if self._action_widget is not None:
            self._action_widget.setEnabled(False)
            self._action_layout.removeWidget(self._action_widget)
            self._action_widget.hide()
            self._action_widget.deleteLater()
            self._action_widget = None

    def event(self, event):
        # Qt drops a wheel over the margins beside the column; the old list scrolls there too. wheelEvent picks the
        # scroll bar by direction. Its sendEvent never climbs back to this view, so this cannot recurse.
        if event.type() == QEvent.Type.Wheel:
            self.hide_actions()
            self.wheelEvent(event)
            return event.isAccepted()
        return super().event(event)

    def resizeEvent(self, event):
        self.hide_actions()
        super().resizeEvent(event)
        self._centre_column()

    def _centre_column(self):
        """The old list's column (32 px lane each side, then ui_kit.centered), scroll bar at the window edge."""
        width = min(COLUMN, max(1, round((self.width() - 64) * 100 / 102)))    # ui_kit.centered's 1:100:1
        left = max(0, (self.width() - width) // 2)
        bar = self.verticalScrollBar()
        right = max(0, self.width() - width - left - (bar.sizeHint().width() if bar.isVisible() else 0))
        margins = QMargins(left, 0, right, 0)
        if margins != self.viewportMargins():
            self.setViewportMargins(margins)

    def eventFilter(self, watched, event):
        if watched is self.viewport():
            if event.type() == event.Type.MouseMove:
                self.show_actions_for(self.indexAt(event.position().toPoint()))
            elif event.type() == event.Type.Leave:
                self._hide_timer.start(120)
            elif event.type() == event.Type.Wheel:
                self.hide_actions()
        elif watched is self._action_strip:
            if event.type() == event.Type.Enter:
                self._hide_timer.stop()
            elif event.type() == event.Type.Leave:
                self._hide_timer.start(120)
        return super().eventFilter(watched, event)


class HistoryDelegate(QStyledItemDelegate):
    def __init__(self, downloads, parent=None):
        super().__init__(parent)
        self.downloads = downloads
        self.action_row = -1
        self.action_width = 0

    def sizeHint(self, option, index):
        return QSize(0, 63)       # the old row and its separator

    def helpEvent(self, event, view, option, index):
        if event.type() == event.Type.ToolTip:
            if event.pos().y() >= option.rect.center().y():
                text = plain_tip(index.data(Qt.ItemDataRole.AccessibleDescriptionRole) or '')
            else:
                text = index.data(Qt.ItemDataRole.ToolTipRole)
            if text:
                QToolTip.showText(event.globalPos(), text, view.viewport())
                return True
        return super().helpEvent(event, view, option, index)

    def paint(self, painter, option, index):
        desc = index.data(DESCRIPTION)
        if not desc:
            return super().paint(painter, option, index)
        painter.save()
        painter.setClipRect(option.rect, Qt.ClipOperation.IntersectClip)
        selected = option.state & QStyle.StateFlag.State_Selected
        picking = getattr(self.parent(), 'picking', False)
        checked, selected = picking and selected, selected and not picking      # like the old list: a check box only
        painter.setRenderHint(QPainter.RenderHint.Antialiasing)
        row_rect = option.rect.adjusted(0, 0, 0, -1)
        if index.row() < index.model().rowCount() - 1:
            painter.fillRect(option.rect.x() + 12, option.rect.bottom(), option.rect.width() - 24, 1, c('border'))
        if selected or option.state & QStyle.StateFlag.State_MouseOver or index.row() == self.action_row:
            painter.setPen(Qt.NoPen)
            painter.setBrush(c('selected' if selected else 'hover'))
            painter.drawRoundedRect(QRectF(row_rect), 10, 10)
        if (picking and option.state & QStyle.StateFlag.State_HasFocus
                and getattr(self.parent(), 'keyboard_focus', False)):
            painter.setPen(QPen(c('text3'), 1.5))
            painter.setBrush(Qt.NoBrush)
            painter.drawRoundedRect(QRectF(row_rect).adjusted(1, 1, -1, -1), 9, 9)
        painter.translate(option.rect.topLeft())
        indent = 28 if picking else 0
        if picking:
            box = QRectF(12.5, 23.5, 15, 15)
            painter.setPen(Qt.NoPen if checked else QPen(c('border_focus'), 1))
            painter.setBrush(c('primary') if checked else c('field'))
            painter.drawRoundedRect(box, 4, 4)
            if checked:
                icons.paint(painter, 'check', box.adjusted(1, 1, -1, -1), c('on_primary'), 2.4)
            painter.translate(indent, 0)
        painter.setFont(px_font(12))
        tag_width = min(104, QFontMetrics(painter.font()).horizontalAdvance(desc.platform) + 26)
        painter.setPen(QPen(c('border_strong'), 1))
        painter.setBrush(Qt.NoBrush)
        painter.drawRoundedRect(QRectF(12.5, 20.5, tag_width - 1, 21), 10.5, 10.5)
        painter.setPen(Qt.NoPen)
        painter.setBrush(QColor(PLATFORM_COLORS.get(desc.platform, P['text3'])))
        painter.drawEllipse(QRectF(21, 28, 6, 6))

        def label(text, rect, color):
            if '\n' in text or '\r' in text:
                text = ' '.join(text.split())
            painter.setPen(c(color))
            metrics = QFontMetrics(painter.font())
            painter.drawText(rect, Qt.AlignLeft | Qt.AlignVCenter,
                             metrics.elidedText(text, Qt.ElideRight, int(rect.width())))

        label(desc.platform, QRectF(31, 20, tag_width - 22, 22), 'text2')
        reserved = self.action_width if index.row() == self.action_row else 0
        width = max(1, option.rect.width() - 126 - indent - reserved)
        label(index.data(Qt.ItemDataRole.AccessibleDescriptionRole), QRectF(116, 32, width, 22), 'text3')
        painter.setFont(px_font(14))
        missing = self.downloads and not index.data(Qt.ItemDataRole.UserRole).get('exists', True)
        label(index.data(), QRectF(116, 8, width, 22), 'text3' if missing else 'text')
        painter.restore()
