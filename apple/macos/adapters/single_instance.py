"""macOS single-instance adapter passed directly to `app.gui.run(instance)`."""

from __future__ import annotations

from apple.macos.mac_native import InstanceLock


class MacSingleInstance:
    """Drop-in replacement for `app.single_instance.SingleInstance` on macOS."""

    def __init__(self, name=None):
        self._lock = InstanceLock()
        self.primary = self._lock.primary

    def activation_requested(self) -> bool:
        return self._lock.activation_requested()

    def ai_requested(self) -> bool:
        return False  # the AI assistant helper exists for Windows only

    def close(self) -> None:
        self._lock.close()
