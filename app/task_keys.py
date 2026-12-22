"""Tab focus for the macOS Downloads cards: visual order, loading on demand, a focus ring."""
import shiboken6
from PySide6.QtCore import QEvent, QObject, Qt, QTimer
from PySide6.QtGui import QPainter, QPen
from PySide6.QtWidgets import QAbstractButton, QApplication, QWidget

from .theme import c
from .ui import Overlay


class FocusRing(QWidget):
    """Sits on the card, so it moves with the card. Only one exists at a time."""

    def __init__(self, card, target):
        super().__init__(card)
        self.card, self.target = card, target
        self.setAttribute(Qt.WA_TransparentForMouseEvents)
        moving = target
        while moving is not card:       # a row or note inside the card can move and take the button along
            moving.installEventFilter(self)
            moving = moving.parentWidget()
        self.follow()
        self.show()
        self.raise_()

    def follow(self):
        if not shiboken6.isValid(self.target):
            self.hide()
            return
        pos = self.target.mapTo(self.card, self.target.rect().topLeft())
        self.setGeometry(self.target.rect().translated(pos).adjusted(-1, -1, 1, 1))

    def eventFilter(self, obj, event):
        if event.type() in (QEvent.Move, QEvent.Resize):
            self.follow()
        elif obj is self.target and event.type() in (QEvent.FocusIn, QEvent.FocusOut):
            self.setVisible(event.type() == QEvent.FocusIn)
        return False

    def paintEvent(self, event):
        p = QPainter(self)
        p.setRenderHint(QPainter.Antialiasing)
        p.setPen(QPen(c('accent'), 2))
        p.drawRoundedRect(self.rect().adjusted(1, 1, -1, -1), 8, 8)


class TaskKeys(QObject):
    TRIES = 20      # rows that cannot be loaded before giving up on one key press

    def __init__(self, cards, area):
        super().__init__(area)
        self.cards, self.host, self.area = cards, cards.host, area
        self.ring = None
        self.lost = None
        QApplication.instance().focusChanged.connect(self.focus_changed)

    # Rows in the order shown, top first. A key may have no loaded card.
    def order(self):
        if self.cards.viewport:
            return list(reversed(self.cards.viewport.rows))
        h, layout = self.host, self.host.task_list
        keys = {view: key for key, view in h.task_views.items()}
        keys.update({view: ('pan', key) for key, view in h.pan_views.items()})
        shown = (layout.itemAt(i).widget() for i in range(layout.count()))
        return [keys[w] for w in shown if w in keys]

    def view(self, key):
        h = self.host
        return h.pan_views.get(key[1]) if isinstance(key, tuple) else h.task_views.get(key)

    def key_of(self, widget):
        """The row that holds widget, if any."""
        while widget is not None and widget is not self.area:
            for views, pan in ((self.host.task_views, False), (self.host.pan_views, True)):
                for key, view in views.items():
                    if view is widget:
                        return ('pan', key) if pan else key
            widget = widget.parentWidget()
        return None

    def adopt(self, view):
        buttons = view.findChildren(QAbstractButton)
        for b in buttons:
            if b.focusPolicy() == Qt.NoFocus:
                b.setFocusPolicy(Qt.TabFocus)   # a mouse click still leaves the focus alone
        return buttons

    @staticmethod
    def usable(view, buttons):
        return [b for b in buttons if b.isEnabled() and b.isVisibleTo(view)]

    def focus(self, view, button):
        if self.ring is not None and shiboken6.isValid(self.ring):
            self.ring.hide()
            self.ring.deleteLater()
        self.ring = FocusRing(view, button)
        button.destroyed.connect(self.button_gone)
        # "Pause" alone does not say which task. A new tooltip resets the name.
        what = button.toolTip() or button.text()
        button.setAccessibleName(f'{what}，{view.name.accessibleName()}')
        button.setFocus(Qt.TabFocusReason)
        self.area.ensureWidgetVisible(button)

    def button_gone(self):
        QTimer.singleShot(0, self, self.stay_on_card)

    def stay_on_card(self):
        """The focused button was deleted, but not its card: a note was closed, for example."""
        ring = self.ring
        if (ring is None or not shiboken6.isValid(ring) or shiboken6.isValid(ring.target)
                or not self.area.isVisible() or self.area.window().focusWidget() is not None):
            return
        buttons = self.usable(ring.card, self.adopt(ring.card))
        if buttons:
            self.focus(ring.card, buttons[-1])

    def enter(self, keys, forward, slot=None):
        """Focus the first usable button in the first of these rows that can be loaded."""
        for key in keys[:self.TRIES]:
            view = self.view(key)
            if view is None and self.cards.viewport:
                view = self.cards.viewport.mount(key)
            if view is None:
                continue
            buttons = self.usable(view, self.adopt(view))
            if buttons:
                at = min(slot, len(buttons) - 1) if slot is not None else 0 if forward else -1
                self.focus(view, buttons[at])
                return True
        return False

    def step(self, forward, default):
        """Handle one Tab or Shift+Tab. default() is Qt's own handling, for the rest of the window."""
        window = self.area.window()
        # Off in System Settings > Keyboard > Keyboard navigation: Tab skips buttons everywhere.
        if (not self.area.isVisible()
                or QApplication.styleHints().tabFocusBehavior() != Qt.TabFocusAllControls):
            return default()
        now = window.focusWidget()
        key = self.key_of(now)
        if key is not None:
            view = self.view(key)
            buttons = self.adopt(view)
            if now in buttons:
                i = buttons.index(now)
                rest = self.usable(view, buttons[i + 1:] if forward else buttons[:i])
                if not rest and not self.usable(view, [now]):
                    # Not a key press: Qt moves on because this button goes away. Stay on the card.
                    rest = self.usable(view, buttons)
                    forward = False
                if rest:
                    self.focus(view, rest[0 if forward else -1])
                    return True
            keys = self.order()
            i = keys.index(key) if key in keys else 0
            if self.enter(keys[i + 1:] if forward else keys[:i][::-1], forward):
                return True
            self.area.setFocus()    # past the end: go on from where the list sits in the page
        return self.outside(window, forward, default)

    def outside(self, window, forward, default):
        """Let Qt move, with the whole list as one stop: the scroll area. Qt's order for the
        buttons is the order they were made in. Don't follow nextInFocusChain() here instead:
        PySide ties the widgets it returns together, and they become invalid later."""
        inside = [(b, b.focusPolicy()) for b in self.host.task_list.parentWidget().findChildren(QAbstractButton)]
        for b, _ in inside:
            b.setFocusPolicy(Qt.NoFocus)
        try:
            moved = default()
            if moved and window.focusWidget() is self.area:
                keys = self.order()
                covered = any(o.isVisible() for o in window.findChildren(Overlay))
                if keys and covered:
                    moved = default()
        finally:
            for b, policy in inside:
                b.setFocusPolicy(policy)
        if moved and window.focusWidget() is self.area and keys and not covered:
            self.enter(keys if forward else keys[::-1], forward)
        return moved

    def remember(self, key, button, skip):
        """Keep the place in the list: this row (or the one after it, with skip), then those above."""
        view, keys = self.view(key), self.order()
        buttons = self.usable(view, self.adopt(view))
        i = keys.index(key) if key in keys else 0
        self.lost = keys[i + skip:], keys[:i][::-1], buttons.index(button) if button in buttons else 0

    def leaving(self, key):
        """A row is about to go. If it has the focus, hand that to the row that takes its place."""
        view = self.view(key)
        now = self.area.window().focusWidget()
        if view is None or now is None or not view.isAncestorOf(now) or not self.area.isVisible():
            return
        self.remember(key, now, 1)
        now.clearFocus()
        QTimer.singleShot(0, self, self.recover)

    def recover(self):
        # Later, because many rows can go at once and must not each load a neighbour.
        lost, self.lost = self.lost, None
        if lost is None or not self.area.isVisible() or self.area.window().focusWidget() is not None:
            return
        left = set(self.order())
        below, above, slot = lost
        for keys in (below, above):
            if self.enter([k for k in keys if k in left], True, slot):
                return

    def focus_changed(self, old, new):
        """A question opened from a card takes the focus. Give it back when the question closes."""
        key = self.key_of(old) if old is not None and new is not None else None
        panel = new
        while panel is not None and not isinstance(panel, Overlay):
            panel = panel.parentWidget()
        if key is not None and panel is not None:
            self.remember(key, old, 0)
            panel.installEventFilter(self)

    def eventFilter(self, obj, event):
        if event.type() == QEvent.Hide and isinstance(obj, Overlay):
            obj.removeEventFilter(self)
            QTimer.singleShot(0, self, self.panel_closed)
        return False

    def panel_closed(self):
        window = self.area.window()
        if any(o.isVisible() for o in window.findChildren(Overlay)):
            return
        now = window.focusWidget()
        if self.lost and now is not None and self.area.isVisible():
            now.clearFocus()        # Qt put it wherever its own order led
        self.recover()
