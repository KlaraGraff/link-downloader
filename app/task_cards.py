"""任务状态跟随下载队列。下载卡片和解析页进度行可以分别延迟到页面显示时创建。"""
import os


def defer_hidden(mac):
    return mac and os.environ.get('LD_DEFER_TASK_CARDS') == '1'


class TaskCards:
    def __init__(self, host, make_view, valid, *, defer):
        self.host = host
        self.make_view = make_view
        self.valid = valid
        self.defer = defer
        self.pending = {}  # 按首次通知顺序；网盘批次也在同一布局的最上方插入
        self.lines = {}

    def visible_page(self):
        h = self.host
        if self.defer and h.page == 'parse' and h.fresh:
            return None
        return h.page if h.isVisible() and not h.isMinimized() else None

    def pan_added(self, batch_id):
        if self.pending:
            self.pending[('pan', batch_id)] = None

    def pan_removed(self, batch_id):
        self.pending.pop(('pan', batch_id), None)

    def mount(self, task, index):
        h = self.host
        view = self.make_view(h, task, compact=False)
        h.task_list.insertWidget(index, view)
        h.task_views[task.id] = view

    def add_line(self, task, row):
        h = self.host
        if self.defer and self.visible_page() != 'parse':
            self.lines[task.id] = task
            return
        self.lines.pop(task.id, None)
        if row.card is None or not self.valid(row.card):
            return
        line = self.make_view(h, task, compact=True)
        row.card.tasks.addWidget(line)
        h.task_lines[task.id] = line

    def update(self, task):
        h = self.host
        page = self.visible_page()
        tid = task.id
        if page == 'tasks' and self.pending:
            self.flush()  # 从最小化恢复后，定时器触发前可能先收到新任务
        if tid not in h.task_views and tid not in self.pending:
            h.tasks_empty.hide()
            if self.defer and page != 'tasks':
                self.pending[tid] = task
            else:
                self.mount(task, 0)
            token = h.task_row.get(tid)
            if token in h.rows and tid not in h.task_lines:
                self.add_line(task, h.rows[token])
        for views, name in ((h.task_views, 'tasks'), (h.task_lines, 'parse')):
            view = views.get(tid)
            if view is not None:
                if not self.valid(view):
                    views.pop(tid, None)
                elif page == name:
                    view.refresh()
                else:
                    h._stale_views.add((name, tid))

    def flush(self):
        h = self.host
        page = self.visible_page()
        if page == 'tasks':
            # 从最新的开始，跳过已经插入的网盘卡片，避免反复在布局头部插入。
            index = 0
            for task in reversed(self.pending.values()):
                if task is None:
                    index += 1
                elif h.manager.contains(task):
                    if task.id not in h.task_views:
                        self.mount(task, index)
                    index += 1
            self.pending.clear()
            views = h.task_views
        elif page == 'parse':
            for tid, task in list(self.lines.items()):
                row = h.rows.get(h.task_row.get(tid))
                if row is not None and h.manager.contains(task) and tid not in h.task_lines:
                    self.add_line(task, row)
            self.lines.clear()
            views = h.task_lines
        else:
            return
        for key in [k for k in h._stale_views if k[0] == page]:
            h._stale_views.discard(key)
            view = views.get(key[1])
            if view is not None and self.valid(view):
                view.refresh()

    def remove(self, task):
        h = self.host
        tid = task.id
        self.pending.pop(tid, None)
        self.lines.pop(tid, None)
        h.task_row.pop(tid, None)
        for views, name in ((h.task_views, 'tasks'), (h.task_lines, 'parse')):
            h._stale_views.discard((name, tid))
            view = views.pop(tid, None)
            if view is not None and self.valid(view):
                view.setParent(None)
                view.deleteLater()
        h.tasks_empty.setVisible(not (h.manager.tasks or h.pan_views))
