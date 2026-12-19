"""Headless bootstrap and staged-file publication regressions (A17/A18)."""
import errno
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation

install_test_isolation()
from app import core, task_files

assert_runtime_isolated()


class HotkeySelectionTest(unittest.TestCase):
    def test_platform_hotkey(self):
        for platform in ('win32', 'darwin'):
            with self.subTest(platform=platform):
                subprocess.run([sys.executable, '-c', """
import sys
from unittest.mock import patch
from apple.shared.test_isolation import install_test_isolation, assert_runtime_isolated
install_test_isolation()
from apple.macos import bootstrap, mac_native
from app import gui, hotkey
assert_runtime_isolated()
original = hotkey.GlobalHotkey
with patch.object(sys, 'platform', sys.argv[1]):
    bootstrap.install_gui_adapters()
assert gui.GlobalHotkey is hotkey.GlobalHotkey
if sys.argv[1] == 'darwin':
    assert gui.GlobalHotkey is not original
    with patch.object(mac_native, 'HotKey') as native:
        key = gui.GlobalHotkey(None)
        assert key.register('Cmd+Shift+1')
        native.return_value.register.assert_called_once_with('Cmd+Shift+1')
else:
    assert gui.GlobalHotkey is original
""", platform], check=True)


@unittest.skipIf(os.name == 'nt', 'Windows uses exclusive rename')
class StagedPublishTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.enterContext(patch.object(task_files, '_rename_exclusive', side_effect=OSError(errno.ENOTSUP, 'flag')))

    def test_interrupted_copy(self):
        source, dest = self.root / 'temp', self.root / 'clip.mp4'
        source.write_bytes(b'video')
        with patch('os.link', side_effect=OSError(errno.EPERM, 'no links')), patch(
                'os.fsync', side_effect=OSError(errno.EIO, 'interrupted')), self.assertRaises(OSError):
            task_files._move_new(source, dest)
        self.assertEqual(source.read_bytes(), b'video')

    def test_audio_without_links(self):
        target = self.root / 'clip.m4a'
        target.write_bytes(b'personal')
        for code in (errno.EPERM, errno.ENOTSUP):
            src = self.root / 'temp'
            src.write_bytes(b'audio')
            with patch('os.link', side_effect=OSError(code, 'no links')):
                result = core.DownloadManager._publish_audio(str(src), str(target))
            self.assertEqual(Path(result).read_bytes(), b'audio')
            self.assertEqual(target.read_bytes(), b'personal')

    def test_sidecar_collision_without_links(self):
        files = task_files.TaskFiles(str(self.root))
        video = Path(files.temp(str(self.root / 'clip.mp4')))
        sub = video.with_suffix('.srt')
        for path in (video, sub):
            path.write_bytes(path.suffix.encode())
            files.remember(str(path))
        task = SimpleNamespace(filepath=str(video), attachments={str(sub): 'sub'}, burned_path='', danmaku_xml='')
        move = task_files._move_new
        foreign = self.root / sub.name

        def race(src, dst):
            if Path(dst) == foreign:
                foreign.write_bytes(b'personal')
            return move(src, dst)

        with patch('os.link', side_effect=OSError(errno.ENOTSUP, 'no links')), patch.object(
                task_files, '_move_new', race):
            files.publish(task, str(video))
        self.assertEqual(foreign.read_bytes(), b'personal')
        self.assertFalse((self.root / video.name).exists())
        for ext in ('.mp4', '.srt'):
            self.assertEqual((self.root / ('clip (2)' + ext)).read_bytes(), ext.encode())
