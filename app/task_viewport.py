"""Keep the native Downloads scroll area and replace unmounted runs with spacers."""
from bisect import bisect_right
import heapq
import logging

from PySide6.QtCore import QAbstractAnimation, QCoreApplication, QEvent, QObject, QTimer
from PySide6.QtWidgets import QLabel


class TaskViewport(QObject):
    BUFFER = 3
    RETRIES = 2
    BATCH = 4  # cards loaded per frame while a screen reader is on

    def __init__(self, cards, area):
        super().__init__(area)
        self.cards = cards
        self.host = cards.host
        self.area = area
        self.bar = area.verticalScrollBar()
        self.layout = self.host.task_list
        self.column = self.layout.parentWidget()
        self.rows = {}  # oldest first, including interleaved netdisk batches
        self.keys = []
        self.index = {}
        self.offsets = [0]
        self.heights = {}
        self.estimate = 112
        self.measured = False
        self.dirty = False
        self.busy = False
        self.failures = {}  # key -> attempts in this visible range
        self.assistive = None  # callable: is VoiceOver on?
        self.watch = QTimer(self)
        self.watch.timeout.connect(self.check_assistive)
        self.everything = False
        self.timer = QTimer(self)
        self.timer.setSingleShot(True)
        self.timer.timeout.connect(self.drain)
        self.bar.valueChanged.connect(self.schedule)
        self.column.installEventFilter(self)
        area.viewport().installEventFilter(self)

    def eventFilter(self, obj, event):
        if event.type() in (QEvent.Resize, QEvent.LayoutRequest, QEvent.Show):
            if obj is self.column and event.type() == QEvent.LayoutRequest and not getattr(self.host, '_shutting_down', False):
                # A mounted row was removed, added or resized. Correct the position before
                # the scroll range follows: a cut-off value stops the wheel and loses the anchor.
                self.render()
            self.schedule()
        return False

    def watch_assistive(self, is_on):
        # A screen reader only finds cards that exist, so it gets all of them, as in the plain list.
        self.assistive = is_on
        self.everything = is_on()
        self.watch.start(3000)

    def check_assistive(self):
        if self.cards.visible_page() == 'tasks' and self.assistive() != self.everything:
            self.everything = not self.everything
            self.request_frame()

    def mount(self, key):
        """Scroll to a row, so that its card is loaded. None if that fails."""
        self.render()
        if key not in self.index:
            return None
        top, end = self.offsets[self.index[key]], self.offsets[self.index[key] + 1]
        height = self.area.viewport().height()
        if top < self.bar.value():
            self.bar.setValue(top)
        elif end > self.bar.value() + height:
            self.bar.setValue(end - height)
        self.render()
        return self.host.task_views.get(key)

    def schedule(self):
        if self.cards.visible_page() == 'tasks':
            self.request_frame()

    def request_frame(self):
        # Never restart an active timer: continuous input must not starve it.
        if not self.timer.isActive() and not getattr(self.host, '_shutting_down', False):
            self.timer.start(0)

    def drain(self):
        if getattr(self.host, '_shutting_down', False):
            return
        page = self.cards.visible_page()
        if page in ('tasks', 'parse'):
            self.cards.refresh_stale(page)  # first: a new text can change row heights
        if page == 'tasks':
            self.render()

    def add(self, key, task):
        self.rows[key] = task
        self.dirty = True
        self.schedule()

    def remove(self, key):
        self.failures.pop(key, None)
        self.rows.pop(key, None)
        self.heights.pop(key, None)
        self.dirty = True
        self.schedule()

    def reindex(self):
        self.keys = list(reversed(self.rows))
        self.index = {key: i for i, key in enumerate(self.keys)}
        spacing = self.layout.spacing()
        self.offsets = [self.layout.contentsMargins().top()]
        for key in self.keys:
            self.offsets.append(self.offsets[-1] + self.heights.get(key, self.estimate) + spacing)
        self.dirty = False

    def row_at(self, pos):
        return max(0, bisect_right(self.offsets, pos) - 1)

    def wanted(self, pos):
        first = max(0, self.row_at(pos) - self.BUFFER)
        last = self.row_at(pos + self.area.viewport().height()) + self.BUFFER + 1
        near = self.keys[first:last]
        if not self.everything:
            return near
        views = self.host.task_views
        have = {*near, *views, *self.failures}
        rest = [k for k in self.keys if k not in have and self.rows[k] is not None
                and self.host.manager.contains(self.rows[k])]
        if len(rest) > self.BATCH:
            self.request_frame()
        rest = heapq.nsmallest(self.BATCH, rest, key=lambda k: abs(self.index[k] - first))
        return near + [k for k in (*views, *self.failures) if k in self.index and k not in near] + rest

    @staticmethod
    def pinned(view):
        # Keep the actual widget (and its child focus/selection) across a jump.
        for child in (view.window().focusWidget(), view.mouseGrabber()):
            if child is view or (child and view.isAncestorOf(child)):
                return True
        return any(label.hasSelectedText() for label in view.findChildren(QLabel))

    def reconcile(self, wanted):
        views = self.host.task_views
        keep = set(wanted)
        for key in self.failures.keys() - keep:
            del self.failures[key]
        changed = False
        for key, view in list(views.items()):
            if key not in keep and not self.pinned(view):
                del views[key]
                self.host._stale_views.discard(('tasks', key))
                view.hide()
                view.deleteLater()
                changed = True
        for key in wanted:
            task = self.rows[key]
            if task is None or key in views:
                continue
            attempts = self.failures.get(key, 0)
            if attempts > self.RETRIES or not self.host.manager.contains(task):
                continue
            try:
                view = self.cards.new_view(task, compact=False)
            except Exception as exc:
                self.failures[key] = attempts + 1
                if attempts < self.RETRIES:
                    self.request_frame()
                logging.getLogger(__name__).warning('任务 %s 卡片加载失败：%s', key, type(exc).__name__)
                continue
            self.failures.pop(key, None)
            view.setParent(self.column)
            view.show()
            views[key] = view
            changed = True
        return changed

    def arrange(self, mounted):
        # Leave the empty-state widget and trailing stretch in place. Qt adds
        # spacing between widgets, even with a spacer between them.
        while self.layout.count() > 2:
            self.layout.takeAt(0)
        slot = cursor = 0
        for key in sorted(mounted, key=self.index.__getitem__):
            i = self.index[key]
            if i > cursor:
                self.layout.insertSpacing(slot, self.offsets[i] - self.offsets[cursor])
                slot += 1
            self.layout.insertWidget(slot, mounted[key])
            mounted[key].show()  # a new netdisk row is shown later and would take no space yet
            slot += 1
            cursor = i + 1
        if cursor < len(self.keys):
            self.layout.insertSpacing(slot, self.offsets[-1] - self.offsets[cursor])
        self.layout.activate()
        self.area.widget().layout().activate()
        # Resize the content now. Otherwise one frame shows the new scroll position
        # with the old rows, and the old range can cut that position short.
        QCoreApplication.sendEvent(self.area, QEvent(QEvent.LayoutRequest))

    def place(self, mounted, old, pos):
        # Rows above the viewport changed size: keep the visible rows still and
        # let a running wheel animation or thumb drag continue from there.
        area, handle = self.area, self.area.overlay
        lo, hi = self.bar.minimum(), self.bar.maximum()
        grab = handle._drag
        if grab and hi > lo:
            span = max(1.0, handle._track()[1] - handle._thumb()[1])
            grab_y = grab[0] + (old - grab[1]) * span / (hi - lo)
        area._moving = True  # these scroll changes must not cancel the animation
        try:
            self.arrange(mounted)
            self.bar.setValue(pos)
        finally:
            area._moving = False
        now = self.bar.value()
        if grab and hi > lo:
            handle._drag = (grab_y, now)
        anim = area._anim
        if now != old and anim.state() == QAbstractAnimation.Running:
            anim.blockSignals(True)
            anim.setStartValue(anim.startValue() + now - old)
            anim.setEndValue(anim.endValue() + now - old)
            anim.blockSignals(False)
            area._target += now - old

    def render(self):
        if self.busy or self.cards.visible_page() != 'tasks':
            return
        self.timer.stop()
        self.busy = True
        try:
            self.update_rows()
        finally:
            self.busy = False

    def update_rows(self):
        old = pos = self.bar.value()
        row = self.row_at(pos)
        # The top row may just have been removed: hold the next one that is left.
        while row < len(self.keys) and self.keys[row] not in self.rows:
            row += 1
        anchor = self.keys[row] if pos and row < len(self.keys) else None
        delta = pos - self.offsets[row]
        rebuild = self.dirty
        if rebuild:
            self.reindex()
            if anchor in self.index:
                pos = self.offsets[self.index[anchor]] + delta
        bottom = self.layout.contentsMargins().bottom() - self.layout.spacing()
        pos = min(pos, max(0, self.offsets[-1] + bottom - self.area.viewport().height()))
        if self.reconcile(self.wanted(pos)):
            rebuild = True
        mounted = dict(self.host.task_views)
        mounted.update({('pan', k): v for k, v in self.host.pan_views.items()})
        for key, view in mounted.items():
            height = view.heightForWidth(self.column.width()) if view.hasHeightForWidth() else view.sizeHint().height()
            height = max(height, view.minimumSizeHint().height(), view.minimumHeight())
            if (not self.measured and key in self.host.task_views and not view.status.wordWrap()
                    and not view.hint and view.note.isHidden()):
                self.measured = True
                self.estimate = height
                self.dirty = True
            if height != self.heights.get(key, self.estimate):
                self.heights[key] = height
                self.dirty = True
        if self.dirty:
            self.reindex()
            rebuild = True
            if anchor in self.index:
                pos = self.offsets[self.index[anchor]] + delta
        if rebuild:
            self.place(mounted, old, pos)
