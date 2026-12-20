"""Bounded native history list used by the opt-in macOS performance flag."""
import os

from PySide6.QtCore import QAbstractListModel, QModelIndex, QSize, Qt
from PySide6.QtGui import QFontMetrics
from PySide6.QtWidgets import QStyle, QStyledItemDelegate

from . import core


def enabled():
    return os.environ.get('LD_BOUNDED_HISTORY') == '1'


class HistoryModel(QAbstractListModel):
    def __init__(self, parent=None):
        super().__init__(parent)
        self.rows = []

    def set_rows(self, rows):
        self.beginResetModel()
        self.rows = list(rows)
        self.endResetModel()

    def rowCount(self, parent=QModelIndex()):
        return 0 if parent.isValid() else len(self.rows)

    def data(self, index, role=Qt.ItemDataRole.DisplayRole):
        if not index.isValid() or not 0 <= index.row() < len(self.rows):
            return None
        row = self.rows[index.row()]
        if role in (Qt.ItemDataRole.DisplayRole, Qt.ItemDataRole.UserRole):
            return row
        if role == Qt.ItemDataRole.AccessibleTextRole:
            return row.get('title') or row.get('url') or ''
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
        title = row.get('title') or row.get('url') or ''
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
