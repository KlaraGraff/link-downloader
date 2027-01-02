"""历史页和侧边栏的下载记录与解析记录。"""
import os
from typing import NamedTuple
import shiboken6
from PySide6.QtCore import QPoint, QRect, QRectF, Qt
from PySide6.QtGui import QGuiApplication, QPainter
from PySide6.QtWidgets import QApplication, QCheckBox, QHBoxLayout, QVBoxLayout, QWidget
from . import core
from .history import PAN
from .theme import c
from .ui import IconButton, PlatformTag
from .widgets import ElidedLabel
from .fmt import fmt_ago
from .ui_kit import clear_widget


class RowDescription(NamedTuple):
    platform: str
    title: str
    tooltip: str
    secondary: str

    def metadata(self, uploaded=False, progress=''):
        status = '已传到云盘' if uploaded else ''
        if progress:
            status = (f'云盘 {progress}' if progress[0].isdigit() else
                      '云盘上传失败' if progress == '失败' else '云盘等待上传')
        return '  ·  '.join(filter(None, (self.secondary, status)))


def describe_download(h, exists, in_cloud):
    tooltip = f'{h["title"]}\n{h["filepath"]}' + ('' if exists else '\n（文件已被移动或删除）')
    bits = [(h['quality'] or '').replace('] [', ' · '), core.fmt_size(h['size']) if h['size'] else '',
            fmt_ago(h['ts'])]
    if not exists:
        bits.append('本地已删除' if in_cloud else '文件已不在原位置')
    return RowDescription(h['platform'] or '未知', h['title'] or h['url'], tooltip, '  ·  '.join(filter(None, bits)))


def describe_parse(rec, sections):
    sec = sections.get(rec['section_id']) if rec.get('section_id') else None
    bits = ['网盘分享' if rec['kind'] == PAN else '视频', rec['info'] or '',
            f'「{sec["name"]}」分区' if sec and not sec['builtin'] else '', fmt_ago(rec['ts'])]
    return RowDescription(rec['platform'] or '未知', rec['title'] or rec['url'],
                          f'{rec["title"]}\n{rec["url"]}\n点击解析', '  ·  '.join(filter(None, bits)))


def copy_parse_link(win, rec):
    QGuiApplication.clipboard().setText(rec['url'])
    win.notify('已复制链接')


def row_action_specs(win, row, downloads):
    """Return the shared History row actions for the legacy and bounded lists."""
    if downloads:
        exists = row.get('exists') if 'exists' in row else bool(row['filepath']) and os.path.exists(row['filepath'])
        return (
            ('play_circle', '打开', lambda row: win._open_recent(row), exists),
            ('folder', '打开所在文件夹', lambda row: win.reveal(row['filepath']), exists),
            ('refresh', '重新解析', lambda row: win._reparse_url(row['url'], renew=True), True),
            ('trash', '删除这条记录（不删文件）', lambda row: win._delete_history(row['id']), True),
            ('more', '详细信息、重命名、移至分区…', None, True),
        )
    return (
        ('refresh', '重新解析', lambda row: win._reparse_record(row, renew=True), True),
        ('copy', '复制链接', lambda row: copy_parse_link(win, row), True),
        ('trash', '删除这条记录', lambda row: win._delete_parse(row), True),
        ('more', '重命名、移至分区…', None, True),
    )


_last_delete = None        # (window, spot around the clicked trash button, input time in ms)


def repeats_delete(win, pos, at):
    """Whether a click at global pos is the second half of a double-click on a trash button."""
    if _last_delete is None:
        return False
    # Input time, not handling time: rebuilding a long list can hold the second click back past the interval.
    owner, spot, deleted_at = _last_delete
    return owner is win and spot.contains(pos) and 0 <= at - deleted_at < QApplication.doubleClickInterval()


class RowActionButton(IconButton):
    """Remembers when the click behind clicked() was pressed; None for the keyboard and accessibility."""
    clicked_at = pressed_at = None

    def mousePressEvent(self, e):
        self.pressed_at = e.timestamp()         # Qt measures a double-click from press to press
        super().mousePressEvent(e)

    def mouseReleaseEvent(self, e):
        self.clicked_at = e.timestamp() if self.pressed_at is None else self.pressed_at
        super().mouseReleaseEvent(e)
        if shiboken6.isValid(self):
            self.clicked_at = None


def build_row_actions(win, row, downloads, parent=None, resolve=None):
    actions = clear_widget()
    if parent is not None:
        actions.setParent(parent)
    layout = QHBoxLayout(actions)
    layout.setContentsMargins(0, 0, 0, 0)
    layout.setSpacing(2)
    buttons = {}

    def invoke(button, slot):
        global _last_delete
        target = resolve() if resolve else row
        # A deleted row's neighbour slides under the pointer with its own buttons.
        at = button.clicked_at
        if target is None or (at is not None and repeats_delete(win, button.mapToGlobal(button.rect().center()), at)):
            return
        if slot:
            # Read the position first: the slot may tear the button down.
            margin = QApplication.startDragDistance()
            spot = QRect(button.mapToGlobal(QPoint()), button.size()).adjusted(-margin, -margin, margin, margin)
            slot(target)
            if at is not None and button.accessibleName().startswith('删除'):
                _last_delete = (win, spot, at)
        else:
            menu = win._item_menu if downloads else win._parse_menu
            menu(target, button.mapToGlobal(QPoint(0, button.height() + 4)))

    for icon, tip, slot, enabled in row_action_specs(win, row, downloads):
        button = RowActionButton(icon, tip, size=30, icon_size=17)
        button.setAccessibleName(tip)
        button.setObjectName('historyRowAction')
        button.clicked.connect(lambda _=False, b=button, action=slot: invoke(b, action))
        button.setEnabled(enabled)
        buttons[tip] = button
        layout.addWidget(button)
    actions.buttons = buttons
    return actions


class HistoryRow(QWidget):
    """历史记录里的一行：平台、标题、清晰度 · 大小 · 时间；悬停时出现操作按钮。"""

    def __init__(self, win, h):
        super().__init__()
        self.win, self.h = win, h
        self.rec = h
        self.setAttribute(Qt.WA_Hover)
        self.setFixedHeight(62)
        # 文件还在不在：历史页是后台线程查好放在 h['exists'] 里的（下载目录在机械盘 / 移动硬盘 / 网络位置时查起来慢）
        exists = h['exists'] if 'exists' in h else (bool(h['filepath']) and os.path.exists(h['filepath']))
        in_cloud = win.cloud_uploaded(h['filepath'])
        desc = describe_download(h, exists, in_cloud)
        lay = QHBoxLayout(self)
        self.pick = QCheckBox()
        self.pick.setAccessibleName('选择下载记录 ' + (h['title'] or h['url'] or ''))
        self.pick.hide()
        lay.addWidget(self.pick)
        lay.setContentsMargins(12, 8, 10, 8)
        lay.setSpacing(12)
        tag_box = clear_widget()
        tag_box.setFixedWidth(92)
        tl = QHBoxLayout(tag_box)
        tl.setContentsMargins(0, 0, 0, 0)
        tl.addWidget(PlatformTag(desc.platform))
        tl.addStretch(1)
        lay.addWidget(tag_box, 0, Qt.AlignVCenter)
        col = QVBoxLayout()
        col.setSpacing(2)
        title = ElidedLabel(desc.title, 'rowLabel')
        title.set_full_text(desc.title, desc.tooltip)
        if not exists:
            title.setStyleSheet(f'color: {c("text3").name()};')
        col.addWidget(title)
        meta = ElidedLabel(desc.metadata(in_cloud), 'meta')
        col.addWidget(meta)
        win.cloud_watch_record(h['id'], meta, lambda t: meta.set_full_text(
            desc.metadata(not t and win.cloud_uploaded(h['filepath']), t)))
        lay.addLayout(col, 1)
        self.ops = build_row_actions(win, h, True)
        self.setContextMenuPolicy(Qt.CustomContextMenu)
        self.customContextMenuRequested.connect(lambda pos: self.pick.isHidden() and win._item_menu(h, self.mapToGlobal(pos)))
        self.ops.setVisible(False)
        lay.addWidget(self.ops)
        self.exists = exists

    def enterEvent(self, e):
        self.ops.setVisible(self.pick.isHidden())
        super().enterEvent(e)

    def leaveEvent(self, e):
        self.ops.setVisible(False)
        super().leaveEvent(e)

    def mouseReleaseEvent(self, e):
        if not self.pick.isHidden() and e.button() == Qt.LeftButton and self.rect().contains(e.position().toPoint()):
            self.pick.click()

    def mouseDoubleClickEvent(self, e):
        if (self.pick.isHidden() and self.exists
                and not repeats_delete(self.win, e.globalPosition().toPoint(), e.timestamp())):
            self.win._open_recent(self.h)

    def paintEvent(self, e):
        if self.underMouse():
            p = QPainter(self)
            p.setRenderHint(QPainter.Antialiasing)
            p.setPen(Qt.NoPen)
            p.setBrush(c('hover'))
            p.drawRoundedRect(QRectF(self.rect()), 10, 10)


class ParseRow(QWidget):
    """历史记录（解析记录）里的一行：平台、标题、信息 · 时间。点一下再解析，悬停时出现操作按钮。"""

    def __init__(self, win, rec):
        super().__init__()
        self.win, self.rec, self.pressed_at = win, rec, 0
        self.setAttribute(Qt.WA_Hover)
        self.setCursor(Qt.PointingHandCursor)
        self.setFixedHeight(62)
        desc = describe_parse(rec, win.sections)
        self.pick = QCheckBox()
        self.pick.setAccessibleName('选择解析记录 ' + desc.title)
        self.pick.hide()
        lay = QHBoxLayout(self)
        lay.addWidget(self.pick)
        lay.setContentsMargins(12, 8, 10, 8)
        lay.setSpacing(12)
        tag_box = clear_widget()
        tag_box.setFixedWidth(92)
        tl = QHBoxLayout(tag_box)
        tl.setContentsMargins(0, 0, 0, 0)
        tl.addWidget(PlatformTag(desc.platform))
        tl.addStretch(1)
        lay.addWidget(tag_box, 0, Qt.AlignVCenter)
        col = QVBoxLayout()
        col.setSpacing(2)
        title = ElidedLabel(desc.title, 'rowLabel')
        title.set_full_text(desc.title, desc.tooltip)
        col.addWidget(title)
        col.addWidget(ElidedLabel(desc.secondary, 'meta'))
        lay.addLayout(col, 1)
        self.ops = build_row_actions(win, rec, False)
        self.setContextMenuPolicy(Qt.CustomContextMenu)
        self.customContextMenuRequested.connect(lambda pos: self.pick.isHidden() and win._parse_menu(rec, self.mapToGlobal(pos)))
        self.ops.setVisible(False)
        lay.addWidget(self.ops)

    def enterEvent(self, e):
        self.ops.setVisible(self.pick.isHidden())
        super().enterEvent(e)

    def leaveEvent(self, e):
        self.ops.setVisible(False)
        super().leaveEvent(e)

    def mousePressEvent(self, e):
        self.pressed_at = e.timestamp()
        super().mousePressEvent(e)

    def mouseReleaseEvent(self, e):
        if (e.button() == Qt.LeftButton and self.rect().contains(e.position().toPoint())
                and not repeats_delete(self.win, e.globalPosition().toPoint(), self.pressed_at)):
            if not self.pick.isHidden():
                self.pick.click()
            else:
                self.win._reparse_record(self.rec)

    def paintEvent(self, e):
        if self.underMouse():
            p = QPainter(self)
            p.setRenderHint(QPainter.Antialiasing)
            p.setPen(Qt.NoPen)
            p.setBrush(c('hover'))
            p.drawRoundedRect(QRectF(self.rect()), 10, 10)
