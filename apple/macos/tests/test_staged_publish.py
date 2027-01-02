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

    def copy_only(self):
        return patch.object(task_files, '_move_reserved', return_value=None)

    def no_links(self):
        return patch('os.link', side_effect=OSError(errno.ENOTSUP, 'no links'))

    def test_moves_without_a_copy(self):
        dest = self.root / 'clip.m4a'
        task, publish = self.publish_audio(b'audio', dest)
        before, reads = os.stat(task.filepath), []
        real = task_files._content_hash
        with self.no_links(), patch('shutil.copyfileobj', side_effect=AssertionError('copied')), patch.object(
                task_files, '_content_hash', lambda p: reads.append(p) or real(p)):
            self.assertEqual(publish(), str(dest))
        self.assertTrue(os.path.samestat(before, os.stat(dest)))
        self.assertEqual(len(reads), 2)
        self.assertEqual(dest.read_bytes(), b'audio')
        self.assertEqual(list(self.root.iterdir()), [dest])

    def test_move_keeps_late_and_apple_double_files(self):
        source, dest = self.root / 'stage', self.root / 'movie.mp4'
        source.write_bytes(b'data')

        def late(*_):
            dest.write_bytes(b'personal')
            raise OSError(errno.ENOTSUP, 'no links')
        with patch('os.link', late), self.assertRaises(FileExistsError):
            task_files._move_new(str(source), str(dest))
        self.assertEqual((source.read_bytes(), dest.read_bytes()), (b'data', b'personal'))
        other, dest = self.root / '._new.mp4', self.root / 'new.mp4'
        other.write_bytes(b'personal')
        before = os.stat(source)
        with self.no_links():
            task_files._move_new(str(source), str(dest))
        self.assertEqual((other.read_bytes(), dest.read_bytes()), (b'personal', b'data'))
        self.assertFalse(os.path.samestat(before, os.stat(dest)))

    def test_failed_move_is_copied(self):
        source, dest, rename = self.root / 'stage', self.root / 'movie.mp4', os.rename
        source.write_bytes(b'data')

        def first(a, b):
            if str(a) == str(source):
                raise OSError(errno.EINVAL, 'rename')
            rename(a, b)
        with self.no_links(), patch('os.rename', first):
            task_files._move_new(str(source), str(dest))
        self.assertEqual(dest.read_bytes(), b'data')
        self.assertEqual(list(self.root.iterdir()), [dest])

    def test_disk_lost_right_after_the_move_is_undone_on_retry(self):
        dest = self.root / 'clip.m4a'
        task, publish = self.publish_audio(b'audio', dest)
        source, real = task.filepath, os.path.samestat
        with self.no_links():
            with patch('os.path.samestat', side_effect=OSError(errno.EIO, 'gone')), self.assertRaises(OSError):
                publish()
            self.assertEqual(Path(source).read_bytes(), b'audio')
            self.assertFalse(dest.exists())
            self.assertIs(os.path.samestat, real)
            self.assertEqual(publish(), str(dest))
        self.assertEqual(dest.read_bytes(), b'audio')

    def publish_audio(self, content, target):
        files = task_files.TaskFiles(str(self.root))
        path = Path(files.temp(str(target)))
        path.write_bytes(content)
        files.remember(str(path))
        task = SimpleNamespace(filepath=str(path), attachments={}, burned_path='', danmaku_xml='')
        return task, lambda: files.publish(task, str(path)) or task.filepath

    def test_interrupted_copy(self):
        source, dest = self.root / 'temp', self.root / 'clip.mp4'
        source.write_bytes(b'video')
        with patch('os.link', side_effect=OSError(errno.EPERM, 'no links')), self.copy_only(), patch(
                'os.fsync', side_effect=OSError(errno.EIO, 'interrupted')), self.assertRaises(OSError):
            task_files._move_new(source, dest)
        self.assertEqual(source.read_bytes(), b'video')

    def test_killed_writer_never_creates_partial_final(self):
        source, dest = self.root / 'temp', self.root / 'killed.mp4'
        source.write_bytes(b'complete')
        def killed(reader, writer):
            writer.write(reader.read(3))
            raise OSError(errno.EIO, 'writer killed')
        with patch('shutil.copyfileobj', side_effect=killed), self.assertRaises(OSError):
            task_files._copy_new(str(source), str(dest))
        self.assertFalse(dest.exists())
        self.assertEqual(source.read_bytes(), b'complete')

    def test_audio_without_links(self):
        target = self.root / 'clip.m4a'
        target.write_bytes(b'personal')
        for code in (errno.EPERM, errno.ENOTSUP):
            with patch('os.link', side_effect=OSError(code, 'no links')):
                result = self.publish_audio(b'audio', target)[1]()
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

        def race(src, dst, *args):
            if Path(dst) == foreign:
                foreign.write_bytes(b'personal')
            return move(src, dst, *args)

        with patch('os.link', side_effect=OSError(errno.ENOTSUP, 'no links')), patch.object(
                task_files, '_move_new', race):
            files.publish(task, str(video))
        self.assertEqual(foreign.read_bytes(), b'personal')
        self.assertFalse((self.root / video.name).exists())
        for ext in ('.mp4', '.srt'):
            self.assertEqual((self.root / ('clip (2)' + ext)).read_bytes(), ext.encode())

    def test_audio_retry_after_short_copy(self):
        dst = self.root / 'clip.m4a'
        task, publish = self.publish_audio(b'audio', dst)
        src = Path(task.filepath)

        def short_copy(reader, writer):
            writer.write(reader.read(2))
            raise OSError(errno.ENOSPC, 'full')

        with patch('os.link', side_effect=OSError(errno.ENOTSUP, 'unsupported')), self.copy_only():
            for _ in range(2):
                with patch('shutil.copyfileobj', short_copy), self.assertRaises(OSError):
                    publish()
                self.assertEqual(src.read_bytes(), b'audio')
                self.assertFalse(dst.exists())
            self.assertEqual(publish(), str(dst))
        self.assertEqual(dst.read_bytes(), b'audio')
        self.assertEqual(list(self.root.iterdir()), [dst])

    def test_rollback_replacement_survives_cleanup(self):
        files = task_files.TaskFiles(str(self.root))
        final = self.root / 'movie.mp4'
        video = Path(files.temp(str(final)))
        sub = video.with_suffix('.srt')
        for path in (video, sub):
            path.write_bytes(b'data')
            files.remember(str(path))
        task = SimpleNamespace(filepath=str(video), attachments={str(sub): 'sub'}, burned_path='', danmaku_xml='')

        def race(src, dst):
            if Path(dst) == self.root / sub.name:
                Path(dst).write_bytes(b'foreign')
            if Path(src) == final:
                final.rename(self.root / 'saved')
                final.write_bytes(b'personal')
            if Path(dst).name == 'movie (2).mp4':
                raise OSError(errno.ENOSPC, 'full')
            raise OSError(errno.ENOTSUP, 'unsupported')

        with patch('os.link', race), self.assertRaises(OSError):
            files.publish(task, str(video))
        files.cleanup()
        self.assertEqual(final.read_bytes(), b'personal')

    def test_forward_replacement_is_not_adopted(self):
        source, dest = self.root / 'stage', self.root / 'movie.mp4'
        source.write_bytes(b'data')
        expected = (task_files.signature(str(source)), task_files._content_hash(str(source)))
        original = task_files._move_new

        def replace(src, target, identity=None):
            if Path(src) == source:
                source.rename(self.root / 'saved')
                source.write_bytes(b'personal')
            return original(src, target, identity)

        with patch.object(task_files, '_move_new', replace), self.assertRaises(OSError):
            task_files._move_new(str(source), str(dest), expected)
        self.assertEqual(source.read_bytes(), b'personal')
        self.assertFalse(dest.exists())

    def test_same_size_timestamp_edit_is_not_owned(self):
        source, dest = self.root / 'stage', self.root / 'movie.mp4'
        source.write_bytes(b'data')
        expected = (task_files.signature(str(source)), task_files._content_hash(str(source)))
        source.write_bytes(b'mine')
        os.utime(source, ns=(expected[0][3], expected[0][3]))
        with self.assertRaises(OSError):
            task_files._move_new(str(source), str(dest), expected)
        self.assertEqual(source.read_bytes(), b'mine')
        self.assertFalse(dest.exists())

    def test_late_destination_wins_without_exclusive_rename(self):
        link, rename = os.link, os.rename
        for code in (0, errno.EXDEV, errno.ENOTSUP, errno.EPERM):
            dst = self.root / f'clip{code}.m4a'
            task, publish = self.publish_audio(b'owned', dst)
            src = Path(task.filepath)

            def race(source, target, op=link):
                if Path(source) == src:
                    raise OSError(errno.ENOTSUP, 'force staging')
                if Path(target) == dst:
                    dst.write_bytes(b'personal')
                if code and op == link:
                    raise OSError(code, 'no links')
                return op(source, target)

            with patch('os.link', race), patch('os.rename', lambda a, b: race(a, b, rename)):
                result = publish()
            self.assertEqual(dst.read_bytes(), b'personal')
            self.assertEqual(Path(result), self.root / f'clip{code} (2).m4a')
            self.assertEqual(Path(result).read_bytes(), b'owned')
            self.assertFalse(src.exists())
            self.assertFalse(list(self.root.glob('.vd-*')))
