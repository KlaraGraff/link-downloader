"""Bounded native history list enabled by explicit opt-in on all platforms."""
import os

from PySide6.QtCore import QAbstractListModel, QModelIndex, QSize, Qt
from PySide6.QtGui import QFontMetrics
from PySide6.QtWidgets import QStyle, QStyledItemDelegate

from . import core


def enabled(mac=None):
    return os.environ.get('LD_BOUNDED_HISTORY') == '1'


class HistoryModel(QAbstractListModel):
    def __init__(self, parent=None):
        super().__init__(parent)
        self.rows = []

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

    def merge_head(self, rows):
        """Merge a freshly read head while retaining already loaded tail rows."""
        head = list(rows)
        ids = {row.get('id') for row in head}
        merged = head + [row for row in self.rows if row.get('id') not in ids]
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
        if role in (Qt.ItemDataRole.DisplayRole, Qt.ItemDataRole.AccessibleTextRole):
            return row.get('title') or row.get('url') or os.path.basename(row.get('filepath') or '') or '历史记录'
        return None


class HistoryDelegate(QStyledItemDelegate):
    def __init__(self, downloads, parent=None):
        super().__init__(parent)
        self.downloads = downloads

    def sizeHint(self, option, index):
        return QSize(0, 62)

    def paint(self, painter, option, index):
        row = index.data(Qt.ItemDataRole.UserRole) or {}
        painter.save()
        if option.state & QStyle.StateFlag.State_Selected:
            painter.fillRect(option.rect, option.palette.highlight())
        elif option.state & QStyle.StateFlag.State_MouseOver:
            painter.fillRect(option.rect, option.palette.alternateBase())
        title = index.data(Qt.ItemDataRole.DisplayRole)
        bits = [row.get('platform', '')]
        if self.downloads:
            quality = (row.get('quality') or '').replace('] [', ' · ')
            bits += [quality, core.fmt_size(row['size']) if row.get('size') else '']
            if not row.get('exists', True):
                bits.append('文件已不在原位置')
        elif row.get('info'):
            bits.append(row['info'])
        left = option.rect.left() + 12
        width = max(1, option.rect.width() - 24)
        metrics = QFontMetrics(painter.font())
        painter.setPen(option.palette.text().color())
        painter.drawText(left, option.rect.top() + 27, metrics.elidedText(title, Qt.TextElideMode.ElideRight, width))
        painter.setPen(option.palette.placeholderText().color())
        painter.drawText(left, option.rect.top() + 48,
                         metrics.elidedText('  ·  '.join(x for x in bits if x), Qt.TextElideMode.ElideRight, width))
        painter.restore()
