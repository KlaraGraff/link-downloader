"""After the built-in kernel was restored, the background check only tells about a new one."""
import os
import sys
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import Mock, patch

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation

install_test_isolation()
from app import core_update, runtime_update, update_mixin

assert_runtime_isolated()


class CoreHoldTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        mark = os.path.join(temp.name, 'hold')
        self.enterContext(patch.multiple(core_update, HOLD_MARK=mark, bundled_version=lambda: '1.0',
                                         current_version=lambda: '1.0', latest_version=lambda **_: ('2.0', 'url')))
        self.enterContext(patch.object(runtime_update, 'check_update', return_value=None))
        self.enterContext(patch.object(sys, 'frozen', True, create=True))
        self.enterContext(patch.object(update_mixin.threading, 'Thread',
                                       lambda target, daemon: SimpleNamespace(start=target)))
        self.update = self.enterContext(patch.object(core_update, 'update_frozen', return_value=('1.0', '2.0', True)))
        self.mark = mark

    def check(self):
        win = SimpleNamespace(settings=SimpleNamespace(auto_core_update=True, core_channel='stable', proxy=''), bridge=Mock())
        update_mixin.UpdateMixin._check_core_update(win)
        return win.bridge

    def test_automatic_download(self):
        self.check().core_ready.emit.assert_called_once_with('2.0')

    def test_only_told_after_restore(self):
        with open(self.mark, 'w', encoding='utf-8') as f:
            f.write('1.0')
        self.check().core_update.emit.assert_called_once_with('2.0', '1.0')
        self.update.assert_not_called()

    def test_restore_during_the_download(self):
        self.update.side_effect = core_update.Restored('2.0')
        bridge = self.check()
        bridge.core_update.emit.assert_called_once_with('2.0', '1.0')
        bridge.core_latest.emit.assert_not_called()


if __name__ == '__main__':
    unittest.main()
