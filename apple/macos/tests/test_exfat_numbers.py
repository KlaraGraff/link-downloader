"""macOS 的 ExFAT、FAT 盘：空文件只有临时编号，写进数据、清空重写后会换。转 GIF、压制弹幕和复制成品都不能因此认不出自己的文件。"""
import contextlib
import errno
import os
import stat
import tempfile
import unittest
from types import SimpleNamespace
from unittest import mock

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation

install_test_isolation()
from app import render_files, task_files

assert_runtime_isolated()

FIELDS = ('st_mode', 'st_ino', 'st_dev', 'st_nlink', 'st_uid', 'st_gid', 'st_size', 'st_atime', 'st_mtime', 'st_ctime',
          'st_mtime_ns', 'st_atime_ns')


rewritten = {}      # 清空重写过几次：每次换一个新编号


def placeholder(real):
    def call(*args, **kwargs):
        s = real(*args, **kwargs)
        if not stat.S_ISREG(s.st_mode):
            return s
        number = s.st_ino + rewritten.get(s.st_ino, 0) * 2 ** 40 if s.st_size else 2 ** 64 - 3
        return SimpleNamespace(**dict({k: getattr(s, k) for k in FIELDS}, st_ino=number))
    return call


@unittest.skipIf(os.name == 'nt', 'Windows 的文件编号不变')
class ExfatNumbersTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.addCleanup(rewritten.clear)
        self.dir = os.path.realpath(tmp.name)
        for name in ('fstat', 'lstat'):
            patch = mock.patch.object(os, name, placeholder(getattr(os, name)))
            patch.start()
            self.addCleanup(patch.stop)

    def write(self, path, data):
        with open(path, 'wb') as f:
            f.write(data)
        number = os.stat(path).st_ino
        rewritten[number] = rewritten.get(number, 0) + 1

    @contextlib.contextmanager
    def full_disk(self):
        """文件只能写到 100 字节。数据先留在缓冲里，写盘和关闭时都会报错，和盘满一样。"""
        import resource
        soft, hard = resource.getrlimit(resource.RLIMIT_FSIZE)
        resource.setrlimit(resource.RLIMIT_FSIZE, (100, hard))
        try:
            yield
        finally:
            resource.setrlimit(resource.RLIMIT_FSIZE, (soft, hard))

    def render(self):
        dst = os.path.join(self.dir, 'out.gif')
        work = render_files.work_dir(dst, 'vd_gif_')
        return dst, work, render_files.RenderFiles(work, dst)

    def test_render_and_publish(self):
        dst, work, files = self.render()
        path = files.reserve('out.gif')
        for data in (b'first', b'second'):      # 转 GIF 会反复清空重写
            files.check(path)
            self.write(path, data)
            files.check(path)
        files.publish(path)
        files.close()
        with open(dst, 'rb') as f:
            self.assertEqual(f.read(), b'second')
        self.assertEqual(os.listdir(self.dir), ['out.gif'])

    def test_saved_cover_and_extracted_clip(self):
        from app import motion_export, motion_video, widgets
        self.assertEqual(os.path.basename(widgets.save_cover_bytes(b'\xff\xd8\xffcover', self.dir, '封面图')), '封面图 [封面].jpg')
        with mock.patch.object(motion_video, 'extract', lambda _source, out: out.write(b'clip') and 'mp4'):
            self.assertEqual(motion_export._save('/x/照片.jpg', self.dir), '照片.mp4')

        def broken(_source, out):
            out.write(b'half')
            raise ValueError('broken')
        with mock.patch.object(motion_video, 'extract', broken), self.assertRaises(ValueError):
            motion_export._save('/x/坏的.jpg', self.dir)
        self.assertEqual(sorted(os.listdir(self.dir)), ['封面图 [封面].jpg', '照片.mp4'])

    def test_cancelled_render_leaves_nothing(self):
        _, work, files = self.render()
        self.write(files.reserve('out.gif'), b'half')
        files.close()
        self.assertEqual(os.listdir(self.dir), [])

    def test_replaced_file_is_kept(self):
        dst, work, files = self.render()
        path = files.reserve('out.gif')
        self.write(path, b'ours')
        os.rename(path, path + '.ours')
        self.write(path, b'someone')
        with self.assertRaises(OSError):
            files.publish(path)
        files.close()
        with open(path, 'rb') as f:
            self.assertEqual(f.read(), b'someone')
        self.assertFalse(os.path.exists(dst))

    def test_fallback_folder(self):
        dst = os.path.join(self.dir, 'out.gif')
        with tempfile.TemporaryDirectory(prefix='vd_fallback_') as work:
            files = render_files.RenderFiles(work, dst)
            self.write(files.reserve('a'), b'data')
            files.publish(os.path.join(work, 'a'))
            files.close()
        self.assertEqual(os.listdir(self.dir), ['out.gif'])

    def test_failed_copy_leaves_nothing(self):
        """盘满时复制到一半，隐藏的半个文件要删掉。"""
        src = os.path.join(self.dir, 'src')
        self.write(src, b'data')

        def full(_, out):
            out.write(b'da')
            out.flush()
            raise OSError(errno.ENOSPC, 'full')
        with mock.patch.object(task_files.shutil, 'copyfileobj', full), self.assertRaises(OSError):
            task_files._copy_new(src, os.path.join(self.dir, 'dst'))
        self.assertEqual(os.listdir(self.dir), ['src'])

    def test_full_disk_on_close_leaves_nothing(self):
        src = os.path.join(self.dir, 'src')
        self.write(src, b'x' * 3000)
        with self.full_disk(), self.assertRaises(OSError) as raised:
            task_files._copy_new(src, os.path.join(self.dir, 'dst'))
        self.assertEqual(raised.exception.errno, errno.EFBIG)
        self.assertEqual(os.listdir(self.dir), ['src'])
        os.remove(src)
        with tempfile.TemporaryDirectory(prefix='vd_fallback_') as work:
            files = render_files.RenderFiles(work, os.path.join(self.dir, 'out.gif'))
            path = files.reserve('a')
            self.write(path, b'x' * 3000)
            with self.full_disk(), self.assertRaises(OSError) as raised:
                files.publish(path)
            files.close()
        self.assertEqual(raised.exception.errno, errno.EFBIG)
        self.assertEqual(os.listdir(self.dir), [])

    def test_failed_close_keeps_the_result(self):
        """硬盘已经拔掉时关不上文件，不能把已经放好的成品说成失败。"""
        dst, work, files = self.render()
        path = files.reserve('out.gif')
        self.write(path, b'data')
        files.publish(path)
        real = files.handles[path]
        files.handles[path] = mock.Mock(fileno=real.fileno, close=mock.Mock(side_effect=OSError(errno.EIO, 'gone')))
        files.close()
        real.close()
        self.assertEqual(os.listdir(self.dir), ['out.gif'])


if __name__ == '__main__':
    unittest.main()
