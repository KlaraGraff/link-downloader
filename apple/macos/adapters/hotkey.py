"""macOS adapter for upstream `app/hotkey.py` using Carbon RegisterEventHotKey."""

from __future__ import annotations

from apple.macos import mac_native

_installed = False


def install() -> None:
    global _installed
    if _installed:
        return
    from PySide6.QtCore import QObject, Signal
    from app import gui, hotkey

    class MacGlobalHotkey(QObject):
        activated = Signal()

        def __init__(self, app, parent=None):
            super().__init__(parent)
            self.current = ""
            self._mac = mac_native.HotKey(self.activated.emit)

        def register(self, seq):
            self.unregister()
            if seq and self._mac.register(seq):
                self.current = seq
                return True
            return False

        def unregister(self):
            self._mac.unregister()
            self.current = ""

    hotkey.parse = mac_native.parse_hotkey
    hotkey.GlobalHotkey = gui.GlobalHotkey = MacGlobalHotkey
    _installed = True
