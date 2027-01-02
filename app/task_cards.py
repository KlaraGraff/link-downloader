"""任务状态跟随下载队列。下载卡片和解析页进度行可以分别延迟到页面显示时创建。"""
import logging
import os
from typing import NamedTuple


class TagSettings(NamedTuple):
    save_subs: bool
    sub_langs: str
    save_danmaku: bool
    burn_danmaku: bool


def defer_hidden(mac):
    """macOS 默认打开，LD_DEFER_TASK_CARDS=0 退回一次建好全部卡片的旧列表；其他系统一直用旧列表。"""
    return mac and os.environ.get('LD_DEFER_TASK_CARDS') != '0'


class TaskCards:
    def __init__(self, host, make_view, valid, *, defer):
        self.host = host
        self.make_view = make_view
        self.valid = valid
        self.defer = defer
        self.viewport = None
        self.keys = None  # Tab 焦点（只有 macOS 有，见 task_keys）
        self.pending = {}  # 按首次通知顺序；网盘批次也在同一布局的最上方插入
        self.lines = {}
        self.tags = {}
        self.needs_flush = False

    def visible_page(self):
        h = self.host
        if self.defer and h.page == 'parse' and h.fresh:
            return None
        return h.page if h.isVisible() and not h.isMinimized() else None

    def pan_added(self, batch_id):
        if self.keys:
            self.keys.adopt(self.host.pan_views[batch_id])
        if self.viewport:
            self.viewport.add(('pan', batch_id), None)
        elif self.pending:
            self.pending[('pan', batch_id)] = None

    def pan_removed(self, batch_id):
        if self.keys:
            self.keys.leaving(('pan', batch_id))
        if self.viewport:
            self.viewport.remove(('pan', batch_id))
        self.pending.pop(('pan', batch_id), None)

    def new_view(self, task, compact):
        extra = {'tag_settings': self.tags.get(task.id)} if self.defer else {}
        view = self.make_view(self.host, task, compact=compact, **extra)
        if self.keys and not compact:
            self.keys.adopt(view)
        return view

    def mount(self, task, index):
        h = self.host
        view = self.new_view(task, compact=False)
        h.task_list.insertWidget(index, view)
        h.task_views[task.id] = view

    def cover_urls(self):
        """下载页还要用的封面。延迟创建时，没有卡片的任务也算，滚回去才不用重新读取。"""
        h = self.host
        if not self.defer:
            return [view.cover_url for view in h.task_views.values() if self.valid(view)]
        from .widgets import cover_url
        return [cover_url(task.video.info) for task in h.manager.tasks]

    def add_line(self, task, row):
        h = self.host
        if self.defer and self.visible_page() != 'parse':
            self.lines[task.id] = task
            return
        self.lines.pop(task.id, None)
        if row.card is None or not self.valid(row.card):
            return
        line = self.new_view(task, compact=True)
        row.card.tasks.insertWidget(0, line)
        h.task_lines[task.id] = line

    def ensure(self, task):
        h = self.host
        tid = task.id
        if self.defer:
            if self.needs_flush and self.visible_page() == 'tasks':
                self.flush()  # 从最小化恢复后，定时器触发前可能先收到新任务
            if tid in self.pending or tid in self.tags:
                return
        if tid in h.task_views:
            return
        if self.defer:
            s = h.settings
            self.tags[tid] = TagSettings(s.save_subs, s.sub_langs, s.save_danmaku, s.burn_danmaku)
        if self.viewport:
            self.viewport.add(tid, task)
        elif self.defer and self.visible_page() != 'tasks':
            self.pending[tid] = task
            self.needs_flush = True
        else:
            self.mount(task, 0)
            if self.pending:  # 为重试失败行保留新卡片的位置
                self.pending[tid] = task
        h.tasks_empty.hide()
        h.task_scroll.stop_scroll()     # 新加的任务在最上面，回到顶部才看得到
        h.task_scroll.verticalScrollBar().setValue(0)
        token = h.task_row.get(tid)
        if token in h.rows and tid not in h.task_lines:
            self.add_line(task, h.rows[token])

    def refresh(self, task):
        h = self.host
        page = self.visible_page()
        tid = task.id
        for views, name in ((h.task_views, 'tasks'), (h.task_lines, 'parse')):
            view = views.get(tid)
            if view is not None:
                if not self.valid(view):
                    views.pop(tid, None)
                elif page == name and not self.viewport:
                    view.refresh()
                else:
                    h._stale_views.add((name, tid))
                    if page == name:
                        self.viewport.request_frame()

    def flush(self):
        h = self.host
        page = self.visible_page()
        if page == 'tasks':
            if self.viewport:
                self.refresh_stale(page)  # 先刷新：文字变了行高会变，再一起排位置
                self.viewport.render()
            # 从最新的开始，跳过已经插入的网盘卡片，避免反复在布局头部插入。
            self.needs_flush = False
            failed = False
            index = 0
            for task in reversed(self.pending.values()):
                if task is None:
                    index += 1
                elif h.manager.contains(task):
                    if task.id not in h.task_views:
                        try:
                            self.mount(task, index)
                        except Exception as exc:
                            # 单行出错不阻塞其余任务；下次进页面时按原顺序重试。
                            logging.getLogger(__name__).warning('任务 %s 卡片加载失败：%s', task.id, type(exc).__name__)
                            failed = True
                            continue
                    index += 1
            if not failed:
                self.pending.clear()
        elif page == 'parse':
            for tid, task in list(self.lines.items()):
                row = h.rows.get(h.task_row.get(tid))
                if row is not None and h.manager.contains(task) and tid not in h.task_lines:
                    self.add_line(task, row)
            self.lines.clear()
        else:
            return
        self.refresh_stale(page)

    def refresh_stale(self, page):
        h = self.host
        views = h.task_views if page == 'tasks' else h.task_lines
        for key in [k for k in h._stale_views if k[0] == page]:
            h._stale_views.discard(key)
            view = views.get(key[1])
            if view is not None and self.valid(view):
                view.refresh()

    def remove(self, task):
        h = self.host
        tid = task.id
        if self.keys:
            self.keys.leaving(tid)
        self.pending.pop(tid, None)
        self.lines.pop(tid, None)
        self.tags.pop(tid, None)
        if self.viewport:
            self.viewport.remove(tid)
        h.task_row.pop(tid, None)
        for views, name in ((h.task_views, 'tasks'), (h.task_lines, 'parse')):
            h._stale_views.discard((name, tid))
            view = views.pop(tid, None)
            if view is not None and self.valid(view):
                view.setParent(None)
                view.deleteLater()
        h.tasks_empty.setVisible(not (h.manager.tasks or h.pan_views))
