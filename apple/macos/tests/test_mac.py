"""macOS 移植部分的测试（只在 macOS 上跑）：.venv/bin/python apple/macos/tests/test_mac.py
数据目录指到临时文件夹，钥匙串只用内存替身。"""
import ctypes
import os
import shlex
import shutil
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

if sys.platform != 'darwin':
    sys.exit('只能在 macOS 上运行')
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
if ROOT not in sys.path:
    sys.path.insert(0, ROOT)

from apple.macos.tests.host_browser import HostBrowserTests  # noqa: E402
from apple.macos.tests.native_fakes import browser_children, fake_caffeinate  # noqa: E402
from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation  # noqa: E402

_HOST_BROWSER = HostBrowserTests()
_ISO_ROOT = install_test_isolation(prefix='ld-mac-test-')
_tmp = tempfile.TemporaryDirectory(dir=_ISO_ROOT)

from apple.macos import bootstrap  # noqa: E402
bootstrap.install_core_adapters()

from app import browser, danmaku, gdrive, help_guide, logsafe, proc_job, secure_store  # noqa: E402
from app.config import DATA, ffmpeg_dir  # noqa: E402
from apple.macos import mac_native as mac, wording as osutil  # noqa: E402

assert_runtime_isolated()


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


def wait_for(cond, timeout):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if cond():
            return True
        time.sleep(0.2)
    return cond()


class _FakeSecurity:
    """In-memory Security.framework stand-in so test_encrypt never touches the real login Keychain."""

    kSecClass = 'class'
    kSecClassGenericPassword = 'genp'
    kSecAttrService = 'svce'
    kSecAttrAccount = 'acct'
    kSecAttrLabel = 'labl'
    kSecReturnData = 'r_Data'
    kSecValueData = 'v_Data'

    def __init__(self):
        self.items = {}

    def _id(self, query):
        return (query[self.kSecClass], query[self.kSecAttrService], query[self.kSecAttrAccount])

    def SecItemCopyMatching(self, query, _out):
        key = self._id(query)
        if key not in self.items:
            return mac._NOT_FOUND, None
        return 0, self.items[key]

    def SecItemAdd(self, query, _out):
        key = self._id(query)
        if key in self.items:
            return -25299, None     # errSecDuplicateItem
        self.items[key] = bytes(query[self.kSecValueData])
        return 0, None

    def SecItemDelete(self, query):
        key = self._id(query)
        if key not in self.items:
            return mac._NOT_FOUND
        del self.items[key]
        return 0


class _FakeTrashFileManager:
    """Temp-dir NSFileManager stand-in so test_trash never moves files into real ~/.Trash."""

    def __init__(self, trash_dir):
        self.trash_dir = trash_dir
        self.trashed = []

    def trashItemAtURL_resultingItemURL_error_(self, url, _out_url, _out_err):
        from Foundation import NSURL
        src = url.path()
        if not os.path.exists(src):
            return False, None, OSError('missing')
        os.makedirs(self.trash_dir, exist_ok=True)
        dst = os.path.join(self.trash_dir, os.path.basename(src))
        shutil.move(src, dst)
        self.trashed.append((src, dst))
        return True, NSURL.fileURLWithPath_(dst), None


class SelfTestCliTests(unittest.TestCase):
    def run_cli(self, *args, guest=False):
        code = r"""
import os, runpy, sys
from contextlib import ExitStack
from pathlib import Path
from unittest import mock
from apple.macos.tests.host_browser import synthetic_account

inherited = os.environ['APPDATA']
roots = set()

class CheckImports:
    def find_spec(self, fullname, *args):
        if fullname in ('apple.macos.adapters.single_instance', 'app.gui', 'Security'):
            raise AssertionError(fullname)
        if fullname.startswith('app.') or fullname in ('apple.macos.bootstrap', 'apple.macos.mac_native'):
            root = Path(os.environ['APPDATA'])
            assert str(root) != inherited and root.parent == Path('/private/tmp')
            assert root.is_dir() and root.stat().st_mode & 0o077 == 0
            roots.add(root)

sys.meta_path.insert(0, CheckImports())
sys.frozen = True
guest = sys.argv.pop(1) == 'True'
sys.argv[0] = 'apple/macos/main_mac.py'
with ExitStack() as stack:
    attempts = synthetic_account(stack)
    stack.enter_context(mock.patch('subprocess.Popen', side_effect=AssertionError('unexpected launch')))
    stack.enter_context(mock.patch('subprocess.check_output', return_value='Mac16,1\n0'))
    stack.enter_context(mock.patch('socket.socket.connect', side_effect=AssertionError('unexpected network')))
    if guest:
        main = runpy.run_path(sys.argv[0])['main']
        diagnostics = main.__globals__['_diagnostics']
        def stubbed(urls):
            from app import core
            from apple.macos import bootstrap
            with mock.patch.object(bootstrap, 'is_virtual_mac', return_value=True), mock.patch.object(core, 'Parser') as parser:
                def submit(url, ok, err, expand):
                    ok(url, mock.Mock(options=[1], title='private'))
                parser.return_value.submit.side_effect = submit
                report = diagnostics(urls)
                parser.return_value.submit.assert_called_once()
                return report
        main.__globals__['_diagnostics'] = stubbed
        main()
    else:
        try:
            runpy.run_path(sys.argv[0], run_name='__main__')
        except SystemExit as exc:
            if exc.__context__:
                raise exc.__context__
            raise
    assert not attempts, attempts
assert len(roots) == 1 and not roots.pop().exists()
"""
        result = subprocess.run([sys.executable, '-c', code, str(guest), '--selftest', *args],
                                cwd=ROOT, capture_output=True, text=True, timeout=45)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.strip()

    def test_offline_cli_isolates_before_import_and_skips_lock(self):
        self.assertEqual(self.run_cli(), 'offline self-test passed')

    def report_path(self):
        from pathlib import Path
        from uuid import uuid4

        return Path('/private/tmp') / f'ld-report-{uuid4().hex}.txt'

    def test_report_cli_with_and_without_urls(self):
        for guest, urls in [(False, []), (False, ['https://example.invalid/private']),
                            (True, ['https://example.invalid/private'])]:
            path = self.report_path()
            self.run_cli(str(path), *urls, guest=guest)
            self.addCleanup(path.unlink)
            self.assertEqual(path.stat().st_mode & 0o077, 0)
            report = path.read_text()
            self.assertIn('secure store: ok', report)
            self.assertNotIn('private', report)
            if urls:
                self.assertIn('OK (1 options)' if guest else 'URL 1: recognized', report)

    def test_report_does_not_overwrite_or_follow_links(self):
        from apple.macos.main_mac import _write_report

        target = self.report_path()
        target.touch(mode=0o600, exist_ok=False)
        self.addCleanup(target.unlink)
        link = self.report_path()
        link.symlink_to(target)
        self.addCleanup(link.unlink)
        for content in ('', 'keep'):
            target.write_text(content)
            for path in (target, link):
                with self.assertRaises(FileExistsError):
                    _write_report(str(path), ['changed'])
            self.assertEqual(target.read_text(), content)

    def test_report_refuses_relocated_profile_before_creation(self):
        from pathlib import Path
        from apple.macos import main_mac

        with tempfile.TemporaryDirectory(dir='/private/tmp') as directory:
            profile = Path(directory) / 'VideoDownloader'
            profile.mkdir()
            target = profile / 'config.json'
            with mock.patch.dict(os.environ, APPDATA=directory), \
                    mock.patch.object(sys, 'argv', ['fixture', '--selftest', str(target)]), \
                    mock.patch.object(tempfile, 'TemporaryDirectory') as create, \
                    mock.patch.object(os, 'open') as open_file:
                with self.assertRaises(SystemExit) as error:
                    main_mac.main()
                self.assertIsInstance(error.exception.__context__, ValueError)
                create.assert_not_called()
                open_file.assert_not_called()
            self.assertFalse(target.exists())


class BrowserGuardTests(unittest.TestCase):
    def test_launch_guard_precedes_discovery_and_cdp(self):
        with mock.patch.object(browser, 'find_browser', return_value=('fixture', 'Chrome')) as find, \
                mock.patch.object(browser, 'Cdp') as cdp, mock.patch.object(subprocess, 'Popen') as launch:
            with self.assertRaises(browser.BrowserError):
                browser.open_plain('about:blank')
            with self.assertRaises(browser.BrowserError):
                browser.Browser(headless=True)
            find.assert_not_called()
            cdp.assert_not_called()
            launch.assert_not_called()

    def test_browser_opt_in_and_home_checks(self):
        import pwd
        real = pwd.getpwuid(os.getuid()).pw_dir
        isolated = os.environ['HOME']
        for flag, home, fixed, reason in [
            ('true', real, real, 'LD_HOST_BROWSER_TESTS'),
            ('1', isolated, real, 'HOME'),
            ('1', real, isolated, 'CFFIXED_USER_HOME'),
        ]:
            with self.subTest(reason=reason), mock.patch.dict(
                os.environ, LD_HOST_BROWSER_TESTS=flag, HOME=home, CFFIXED_USER_HOME=fixed
            ):
                guard = HostBrowserTests()
                os.environ['HOME'] = isolated
                with self.assertRaisesRegex(unittest.SkipTest, reason):
                    guard.require(self.addCleanup, _ISO_ROOT)


class Mac(unittest.TestCase):
    def setUp(self):
        assert_runtime_isolated()

    @classmethod
    def tearDownClass(cls):
        _tmp.cleanup()

    def test_ssl_certs(self):
        """没配 SSL_CERT_FILE 时指到 certifi 根证书且默认 SSLContext 能加载出 CA；已配好的不覆盖"""
        prev = os.environ.get('SSL_CERT_FILE')
        try:
            os.environ.pop('SSL_CERT_FILE', None)
            ca = mac.ensure_ssl_certs()
            self.assertTrue(ca)
            self.assertEqual(os.environ.get('SSL_CERT_FILE'), ca)
            self.assertTrue(os.path.isfile(ca))
            self.assertGreater(ssl.create_default_context().cert_store_stats()['x509_ca'], 0)
            os.environ['SSL_CERT_FILE'] = '/custom/ca.pem'
            self.assertEqual(mac.ensure_ssl_certs(), '/custom/ca.pem')
            self.assertEqual(os.environ['SSL_CERT_FILE'], '/custom/ca.pem')
        finally:
            if prev is None:
                os.environ.pop('SSL_CERT_FILE', None)
            else:
                os.environ['SSL_CERT_FILE'] = prev

    def test_encrypt(self):
        self.assertNotEqual(mac._SERVICE, 'LinkDownloader')         # 测试不能用正式的密钥
        fake_sec = _FakeSecurity()
        prev_api, prev_key = mac._keychain_api, mac._key
        mac._keychain_api = fake_sec
        mac._key = None
        try:
            blob = secure_store.protect('登录信息'.encode())
            self.assertTrue(blob.startswith(secure_store.MAGIC))
            self.assertNotIn('登录'.encode(), blob)
            self.assertEqual(secure_store.unprotect(blob).decode(), '登录信息')
            with self.assertRaises(ValueError):
                secure_store.unprotect(blob[:-1] + bytes([blob[-1] ^ 1]))
            key = mac.master_key()
            self.assertEqual(len(fake_sec.items), 1)
            mac._key = None                 # 重新从假钥匙串读，还是同一把
            self.assertEqual(mac.master_key(), key)
            self.assertEqual(len(mac.engine_key()), 64)
            self.assertNotEqual(mac.engine_key(), key.hex())
            self.assertEqual(mac.forget_key(), 0)
            self.assertEqual(fake_sec.items, {})
        finally:
            mac._keychain_api = prev_api
            mac._key = prev_key

    def test_hotkey(self):
        self.assertEqual(mac.parse_hotkey('Ctrl+Alt+D'), (2, 0x1800))
        self.assertEqual(mac.parse_hotkey('Cmd+Shift+1'), (18, 0x300))
        for bad in ('D', 'Shift+D', 'Foo+D', 'Ctrl+', ''):
            self.assertIsNone(mac.parse_hotkey(bad), bad)
        carbon = mock.Mock()
        carbon.InstallEventHandler.return_value = 0

        def register(code, modifiers, key_id, target, options, out):
            ctypes.cast(out, ctypes.POINTER(ctypes.c_void_p))[0] = 42
            return 0

        carbon.RegisterEventHotKey.side_effect = register
        with mock.patch.object(mac.ctypes, 'CDLL', return_value=carbon):
            h = mac.HotKey(lambda: None)
        self.assertTrue(h.register('Ctrl+Alt+Shift+F11'))
        carbon.RegisterEventHotKey.assert_called_once_with(
            103, 0x1a00, mock.ANY, carbon.GetEventDispatcherTarget.return_value, 0, mock.ANY)
        h.unregister()
        carbon.UnregisterEventHotKey.assert_called_once()
        self.assertEqual(carbon.UnregisterEventHotKey.call_args.args[0].value, 42)

    def test_watchdog(self):
        """软件被强制结束时，它启动的子进程也要结束；用 detached() 启动的留下"""
        # Keep the watchdog's PID/name check, but query only the child's name
        # via libproc so even the shell watchdog never invokes ps in this test.
        name_query = shlex.join([sys.executable, '-c', (
            'import ctypes, sys; name = ctypes.create_string_buffer(256); '
            'ctypes.CDLL("/usr/lib/libproc.dylib").proc_name(int(sys.argv[1]), name, len(name)); '
            'print(name.value.decode())')])
        watch = mac._WATCH.replace('ps -ww -o comm= -p', name_query)
        self.assertNotIn('ps ', watch)
        code = ('import subprocess, sys, time\nfrom apple.shared.test_isolation import install_test_isolation\n'
                f'install_test_isolation(base_dir={_ISO_ROOT!r}, enable_qt=False)\n'
                'from apple.macos import bootstrap, mac_native\n'
                f'mac_native._WATCH = {watch!r}\nbootstrap.install_core_adapters()\n'
                'from app import proc_job\nproc_job.install()\n'
                'a = subprocess.Popen(["/bin/sleep", "60"])\n'
                'with proc_job.detached():\n    b = subprocess.Popen(["/bin/sleep", "61"])\n'
                'print(a.pid, b.pid, flush=True)\ntime.sleep(60)')
        p = subprocess.Popen([sys.executable, '-c', code], cwd=ROOT, stdout=subprocess.PIPE, text=True)
        a, b = map(int, p.stdout.readline().split())
        try:
            self.assertTrue(alive(a) and alive(b))
            p.kill()
            p.wait()
            self.assertTrue(wait_for(lambda: not alive(a), 8))
            self.assertTrue(alive(b))
        finally:
            p.stdout.close()
            os.kill(b, 9)

    def test_instance(self):
        one = mac.InstanceLock()
        self.assertTrue(one.primary)
        self.assertFalse(one.activation_requested())
        two = mac.InstanceLock()
        self.assertFalse(two.primary)
        self.assertTrue(one.activation_requested())
        self.assertFalse(one.activation_requested())
        two.close()
        one.close()
        three = mac.InstanceLock()
        self.assertTrue(three.primary)
        three.close()

    def test_stay_awake(self):
        """只启一个模拟 caffeinate，重复调用不重建；停止时不阻塞调用线程且后台回收进程"""
        proc = self.enterContext(fake_caffeinate())
        waited = threading.Event()
        reapers = []

        def record_wait(timeout):
            reapers.append(threading.current_thread())
            waited.set()
            return 0

        proc.wait.side_effect = record_wait
        try:
            mac.stay_awake(True)
            first = mac._awake
            self.assertIsNotNone(first)
            self.assertIs(first, proc)
            self.assertIsNone(first.poll())
            mac.stay_awake(True)
            self.assertIs(mac._awake, first)
            t0 = time.monotonic()
            mac.stay_awake(False)
            self.assertLess(time.monotonic() - t0, 0.5)
            self.assertIsNone(mac._awake)
            self.assertTrue(waited.wait(5))
            self.assertIsNotNone(first.poll())
            self.assertIsNot(reapers[0], threading.current_thread())
            mac.stay_awake(False)
            first.terminate.assert_called_once_with()
            first.wait.assert_called_once_with(timeout=5)
        finally:
            mac.stay_awake(False)

    def test_wording(self):
        for title, text in [e for _g, es in help_guide.groups('pc') for e in es]:
            if title.startswith('Windows'):
                continue
            for word in ('资源管理器', '托盘', 'APPDATA', '当前 Windows', 'PotPlayer', 'Ctrl+V'):
                self.assertNotIn(word, text, title)
        self.assertIn('PikPak 的回收站', osutil.wording('放进 PikPak 的回收站'))
        self.assertNotIn('someone', logsafe.redact('open /Users/someone/Downloads/a.mp4: failed'))

    def test_trash(self):
        fake_trash_dir = os.path.join(_tmp.name, 'fake-trash')
        fake_fm = _FakeTrashFileManager(fake_trash_dir)
        prev_fm = mac._trash_file_manager
        mac._trash_file_manager = fake_fm
        try:
            path = os.path.join(DATA, '链接解析下载器-测试文件.txt')
            os.makedirs(DATA, exist_ok=True)
            open(path, 'w').close()
            self.assertTrue(gdrive.to_recycle_bin(path))
            self.assertFalse(os.path.exists(path))
            self.assertEqual(len(fake_fm.trashed), 1)
            self.assertTrue(os.path.isfile(os.path.join(fake_trash_dir, os.path.basename(path))))
            self.assertFalse(gdrive.to_recycle_bin(path))
        finally:
            mac._trash_file_manager = prev_fm

    @unittest.skipUnless(ffmpeg_dir(), '没有 ffmpeg')
    def test_danmaku(self):
        """弹幕版要用 ffmpeg 的 ass 滤镜（Homebrew 默认的 ffmpeg 没有）"""
        ff = os.path.join(ffmpeg_dir(), 'ffmpeg')
        src, ass, out = (os.path.join(_tmp.name, n) for n in ('a.mp4', 'a.ass', 'b.mp4'))
        subprocess.run([ff, '-v', 'error', '-y', '-f', 'lavfi', '-i', 'color=black:s=640x360:d=2', src], check=True)
        head = ('[Script Info]\nPlayResX: 640\nPlayResY: 360\n[V4+ Styles]\nFormat: Name, Fontname, Fontsize, PrimaryColour\n'
                f'Style: D,{danmaku.DEFAULT_FONT},60,&H00FFFFFF\n[Events]\nFormat: Start, End, Style, Text\n')
        with open(ass, 'w', encoding='utf-8') as f:
            f.write(head + 'Dialogue: 0:00:00.00,0:00:02.00,D,弹幕测试\n')
        danmaku.burn(ff, src, ass, out, fps=30, duration=2)
        luma = subprocess.run([ff, '-v', 'error', '-ss', '1', '-i', out, '-frames:v', '1', '-f', 'rawvideo', '-pix_fmt', 'gray', '-'],
                              capture_output=True, check=True).stdout
        self.assertGreater(sum(v > 200 for v in luma), 1000)        # 黑底上真的画出了白字

    def test_browser_window(self):
        """最小化算开着；关掉窗口以后浏览器还在运行，也要看得出来"""
        _HOST_BROWSER.require(self.addCleanup, _ISO_ROOT)
        self.enterContext(browser_children())
        if not browser.available():
            self.skipTest('没有 Edge / Chrome / Brave')
        browser._plain_seen.clear()
        b = browser.Browser(headless=False)
        try:
            self.assertTrue(wait_for(lambda: browser.plain_open() and browser._plain_seen, 20), '没看到浏览器窗口')
            tab = b.pages()[0]['targetId']
            win = b.cdp.call('Browser.getWindowForTarget', {'targetId': tab})['windowId']
            b.cdp.call('Browser.setWindowBounds', {'windowId': win, 'bounds': {'windowState': 'minimized'}})
            time.sleep(2)
            self.assertTrue(browser.plain_open())
            b.cdp.call('Target.closeTarget', {'targetId': tab})
            self.assertTrue(wait_for(lambda: not browser.plain_open(), 5))
            self.assertIsNone(b.proc.poll())
        finally:
            b.close()

    def test_browser(self):
        """登录用的浏览器：窗口开着、关掉窗口（浏览器还在运行）、正常关闭、无界面读 Cookie"""
        _HOST_BROWSER.require(self.addCleanup, _ISO_ROOT)
        self.enterContext(browser_children())
        if not browser.available():
            self.skipTest('没有 Edge / Chrome / Brave')
        proc_job.install()
        browser.open_plain('about:blank')
        try:
            self.assertTrue(browser.plain_open())
            self.assertTrue(wait_for(lambda: browser.plain_open() and browser._plain_seen, 20), '没看到浏览器窗口')
        finally:
            browser.close_plain()
        self.assertEqual(browser.profile_processes(), [])
        self.assertFalse(browser.plain_open())
        self.assertIsInstance(browser.read_cookies(), list)
        self.assertEqual(browser.profile_processes(), [])


if __name__ == '__main__':
    unittest.main(verbosity=2)
